// Unit tests for SchemaHandler — getDiagramData, getSchemaMetadataList,
// and getFullDumpSql.
//
// Tests the data-returning methods directly with mock query callbacks.

import 'package:saropa_drift_advisor/src/server/schema_handler.dart';
import 'package:saropa_drift_advisor/src/server/server_typedefs.dart';
import 'package:saropa_drift_advisor/src/server/server_types.dart';
import 'package:test/test.dart';

import 'helpers/test_helpers.dart';

void main() {
  // Regression tests for bug 012. SchemaHandler interpolated table names
  // straight into SQL as `"$tableName"`, so a name containing a double quote
  // closed the identifier early and the remainder was parsed as SQL. Table
  // names are attacker-influenced wherever the inspected database is not
  // fully trusted (a shared dev DB, an imported file, a synced schema).
  // ServerUtils.quoteIdent doubles embedded quotes, which neutralizes the
  // break-out. These tests assert on the SQL the handler actually emits, so
  // they fail if any call site regresses to raw interpolation.
  group('SchemaHandler identifier quoting (bug 012)', () {
    // A name whose payload would terminate the identifier and append a second
    // statement if it were interpolated unescaped.
    const hostileTable = 'ev"il';

    /// Returns a query callback that records every SQL string it receives
    /// into [captured] while serving just enough rows for the handler to
    /// traverse [hostileTable].
    DriftDebugQuery recordingQuery(List<String> captured) {
      return (String sql) async {
        captured.add(sql);

        if (sql.contains("type IN ('table','view')")) {
          return [
            {'name': hostileTable},
          ];
        }
        if (sql.contains('PRAGMA table_info')) {
          return [
            {'name': 'id', 'type': 'INTEGER', 'pk': 1},
          ];
        }

        return <Map<String, dynamic>>[];
      };
    }

    test('PRAGMA table_info escapes an embedded double quote', () async {
      final captured = <String>[];
      final handler = SchemaHandler(createTestContext());

      await handler.getDiagramData(recordingQuery(captured));

      final pragmas = captured
          .where((sql) => sql.contains('PRAGMA table_info'))
          .toList();
      expect(pragmas, isNotEmpty, reason: 'handler never read column info');
      // Doubled quote = escaped correctly.
      expect(pragmas.first, contains('PRAGMA table_info("ev""il")'));
    });

    test('no emitted statement contains an unescaped identifier', () async {
      final captured = <String>[];
      final handler = SchemaHandler(createTestContext());

      await handler.getDiagramData(recordingQuery(captured));

      for (final sql in captured) {
        // The pre-fix output embedded the name verbatim, producing the
        // sequence `"ev"il"` — a closed identifier followed by stray tokens.
        // The escaped form is `"ev""il"`, which never contains it.
        expect(
          sql,
          isNot(contains('"$hostileTable"')),
          reason: 'unescaped identifier reached SQL: $sql',
        );
      }
    });
  });

  group('SchemaHandler', () {
    // -------------------------------------------------------
    // getDiagramData
    // -------------------------------------------------------
    group('getDiagramData', () {
      test('returns tables with columns and PK booleans', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'users': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'name', 'type': 'TEXT', 'pk': 0},
            ],
          },
        );

        final data = await handler.getDiagramData(query);

        final tables = data['tables'] as List;
        expect(tables, hasLength(1));
        final table = tables.first as Map;
        expect(table['name'], 'users');

        final columns = table['columns'] as List;
        expect(columns, hasLength(2));

        // id column should have pk: true.
        final idCol =
            columns.firstWhere((c) => (c as Map)['name'] == 'id') as Map;
        expect(idCol['pk'], isTrue);

        // name column should have pk: false.
        final nameCol =
            columns.firstWhere((c) => (c as Map)['name'] == 'name') as Map;
        expect(nameCol['pk'], isFalse);
      });

      test('returns foreign key relationships', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'orders': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'user_id', 'type': 'INTEGER', 'pk': 0},
            ],
            'users': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
          tableForeignKeys: {
            'orders': [
              {'from': 'user_id', 'table': 'users', 'to': 'id'},
            ],
          },
        );

        final data = await handler.getDiagramData(query);
        final foreignKeys = data['foreignKeys'] as List;

        expect(foreignKeys, hasLength(1));
        final fk = foreignKeys.first as Map;
        expect(fk['fromTable'], 'orders');
        expect(fk['fromColumn'], 'user_id');
        expect(fk['toTable'], 'users');
        expect(fk['toColumn'], 'id');
      });

      test('table with no FKs returns empty foreignKeys', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'items': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'name', 'type': 'TEXT', 'pk': 0},
            ],
          },
        );

        final data = await handler.getDiagramData(query);
        final foreignKeys = data['foreignKeys'] as List;

        expect(foreignKeys, isEmpty);
      });

      test(
        'UUID-linked schema with no FKs surfaces soft edges for dashed render',
        () async {
          // contacts (owner) + contact_points + connections share
          // contactSaropaUUID and declare no SQLite FK — so foreignKeys is empty
          // and the two child→owner links must come through as soft edges.
          final ctx = createTestContext();
          final handler = SchemaHandler(ctx);
          final query = mockQueryWithTables(
            tableColumns: {
              'contacts': [
                {'name': 'id', 'type': 'INTEGER', 'pk': 1},
                {'name': 'contactSaropaUUID', 'type': 'TEXT', 'pk': 0},
              ],
              'contact_points': [
                {'name': 'id', 'type': 'INTEGER', 'pk': 1},
                {'name': 'contactSaropaUUID', 'type': 'TEXT', 'pk': 0},
              ],
              'connections': [
                {'name': 'id', 'type': 'INTEGER', 'pk': 1},
                {'name': 'contactSaropaUUID', 'type': 'TEXT', 'pk': 0},
              ],
            },
          );

          final data = await handler.getDiagramData(query);

          expect(data['foreignKeys'] as List, isEmpty);
          final soft = (data['softRelationships'] as List)
              .cast<Map<String, dynamic>>();
          expect(soft, hasLength(2));
          expect(soft.every((s) => s['toTable'] == 'contacts'), isTrue);
          expect(soft.every((s) => s['rule'] == 'shared_uuid'), isTrue);
          expect(
            soft.map((s) => s['fromTable']).toSet(),
            equals(<String>{'contact_points', 'connections'}),
          );
        },
      );

      test('declared FK is not duplicated as a soft edge', () async {
        // orders.user_id → users is a real FK; the noun_id inference would also
        // produce it, but it must be subtracted, leaving no soft edge.
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'orders': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'user_id', 'type': 'INTEGER', 'pk': 0},
            ],
            'users': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
          tableForeignKeys: {
            'orders': [
              {'from': 'user_id', 'table': 'users', 'to': 'id'},
            ],
          },
        );

        final data = await handler.getDiagramData(query);

        expect(data['foreignKeys'] as List, hasLength(1));
        expect(data['softRelationships'] as List, isEmpty);
      });

      test('a manifest covering an inferred edge removes it from soft', () async {
        final ctx = createTestContext(
          declaredRelationships: () => const <DeclaredRelationship>[
            DeclaredRelationship(
              fromTable: 'contact_points',
              fromColumn: 'contactSaropaUUID',
              toTable: 'contacts',
              toColumn: 'contactSaropaUUID',
            ),
          ],
        );
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'contacts': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'contactSaropaUUID', 'type': 'TEXT', 'pk': 0},
            ],
            'contact_points': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'contactSaropaUUID', 'type': 'TEXT', 'pk': 0},
            ],
            'connections': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'contactSaropaUUID', 'type': 'TEXT', 'pk': 0},
            ],
          },
        );

        final data = await handler.getDiagramData(query);
        final soft = (data['softRelationships'] as List)
            .cast<Map<String, dynamic>>();
        // Only connections remains; the manifested contact_points edge is gone.
        expect(soft, hasLength(1));
        expect(soft.single['fromTable'], 'connections');
      });

      test('empty database returns empty tables and foreignKeys', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        // No tables at all.
        final query = mockQueryWithTables(tableColumns: {});

        final data = await handler.getDiagramData(query);

        expect(data['tables'] as List, isEmpty);
        expect(data['foreignKeys'] as List, isEmpty);
      });

      test(
        'parses PRAGMA table_info with uppercase NAME/TYPE/PK keys',
        () async {
          // Some drivers return PRAGMA table_info with uppercase column names.
          final ctx = createTestContext();
          final handler = SchemaHandler(ctx);
          final query = (String sql) async {
            if (sql.contains("type IN ('table','view')") &&
                sql.contains('ORDER BY name')) {
              return [
                <String, dynamic>{'name': 'items'},
              ];
            }
            if (sql.contains('PRAGMA table_info')) {
              return [
                <String, dynamic>{
                  'cid': 0,
                  'NAME': 'id',
                  'TYPE': 'INTEGER',
                  'PK': 1,
                },
                <String, dynamic>{
                  'cid': 1,
                  'NAME': 'label',
                  'TYPE': 'TEXT',
                  'PK': 0,
                },
              ];
            }
            if (sql.contains('PRAGMA foreign_key_list')) {
              return <Map<String, dynamic>>[];
            }
            return <Map<String, dynamic>>[];
          };

          final data = await handler.getDiagramData(query);

          final tables = data['tables'] as List;
          expect(tables, hasLength(1));
          final columns = (tables.first as Map)['columns'] as List;
          expect(columns, hasLength(2));
          expect((columns[0] as Map)['name'], 'id');
          expect((columns[0] as Map)['type'], 'INTEGER');
          expect((columns[0] as Map)['pk'], isTrue);
          expect((columns[1] as Map)['name'], 'label');
          expect((columns[1] as Map)['type'], 'TEXT');
          expect((columns[1] as Map)['pk'], isFalse);
        },
      );

      test('FK query error is swallowed and tables still returned', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);

        // Custom query that throws on FK query but works for others.
        var callCount = 0;
        final query = (String sql) async {
          if (sql.contains("type IN ('table','view')") &&
              sql.contains('ORDER BY name')) {
            return [
              <String, dynamic>{'name': 'items'},
            ];
          }
          if (sql.contains('PRAGMA table_info')) {
            return [
              <String, dynamic>{
                'cid': 0,
                'name': 'id',
                'type': 'INTEGER',
                'notnull': 0,
                'dflt_value': null,
                'pk': 1,
              },
            ];
          }
          if (sql.contains('PRAGMA foreign_key_list')) {
            callCount++;
            throw Exception('Simulated FK query failure');
          }
          return <Map<String, dynamic>>[];
        };

        // Should not throw — error is swallowed.
        final data = await handler.getDiagramData(query);

        expect(data['tables'] as List, hasLength(1));
        expect(data['foreignKeys'] as List, isEmpty);
        // Verify the FK query was actually attempted.
        expect(callCount, 1);
      });
    });

    // -------------------------------------------------------
    // getViewsList — powers the Views screen (GitHub issue #32)
    // -------------------------------------------------------
    group('getViewsList', () {
      // Mock that answers the view-definitions query (type='view') and returns
      // empty for anything else, so the result is asserted in isolation.
      DriftDebugQuery viewsQuery(List<Map<String, dynamic>> rows) {
        return (String sql) async {
          if (sql.contains("type='view'") && sql.contains('ORDER BY name')) {
            return rows;
          }
          return <Map<String, dynamic>>[];
        };
      }

      test('returns view name + CREATE VIEW sql', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = viewsQuery([
          {
            'name': 'active_users',
            'sql': 'CREATE VIEW active_users AS SELECT 1',
          },
          {'name': 'recent', 'sql': 'CREATE VIEW recent AS SELECT 2'},
        ]);

        final views = await handler.getViewsList(query);

        expect(views, hasLength(2));
        expect(views.first['name'], 'active_users');
        expect(views.first['sql'], 'CREATE VIEW active_users AS SELECT 1');
      });

      test('coerces a null stored sql to empty string', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = viewsQuery([
          {'name': 'no_ddl', 'sql': null},
        ]);

        final views = await handler.getViewsList(query);

        expect(views, hasLength(1));
        expect(views.first['name'], 'no_ddl');
        expect(views.first['sql'], '');
      });

      test('should drop rows with empty name', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = viewsQuery([
          {'name': '', 'sql': 'CREATE VIEW x AS SELECT 1'},
          {'name': 'ok', 'sql': 'CREATE VIEW ok AS SELECT 1'},
        ]);

        final views = await handler.getViewsList(query);

        expect(views, hasLength(1));
        expect(views.first['name'], 'ok');
      });

      test('empty database returns no views', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);

        final views = await handler.getViewsList(viewsQuery([]));

        expect(views, isEmpty);
      });
    });

    // -------------------------------------------------------
    // getSchemaMetadataList
    // -------------------------------------------------------
    group('getSchemaMetadataList', () {
      test('returns table name, columns, and rowCount', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'items': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'title', 'type': 'TEXT', 'pk': 0},
            ],
          },
          tableCounts: {'items': 42},
        );

        final tables = await handler.getSchemaMetadataList(query);

        expect(tables, hasLength(1));
        final table = tables.first;
        expect(table['name'], 'items');
        expect(table['rowCount'], 42);

        final columns = table['columns'] as List;
        expect(columns, hasLength(2));

        // Verify PK is boolean.
        final idCol =
            columns.firstWhere((c) => (c as Map)['name'] == 'id') as Map;
        expect(idCol['pk'], isTrue);
      });

      test('enriches columns with driftType from a declared schema', () async {
        // The host declares Drift semantic types; the metadata endpoint joins
        // them onto the PRAGMA columns by name so the NL converter can detect
        // dates/bools exactly (Drift stores both as INTEGER).
        final ctx = createTestContext(
          declaredSchema: () => <DeclaredTable>[
            const DeclaredTable(
              name: 'events',
              columns: <DeclaredColumn>[
                DeclaredColumn(name: 'id', sqlType: 'INTEGER', isPk: true),
                DeclaredColumn(
                  name: 'starts_at',
                  sqlType: 'INTEGER',
                  driftType: 'dateTime',
                ),
                DeclaredColumn(
                  name: 'is_public',
                  sqlType: 'INTEGER',
                  driftType: 'bool',
                ),
              ],
            ),
          ],
        );
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'events': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'starts_at', 'type': 'INTEGER', 'pk': 0},
              {'name': 'is_public', 'type': 'INTEGER', 'pk': 0},
            ],
          },
          tableCounts: {'events': 3},
        );

        final tables = await handler.getSchemaMetadataList(query);
        final cols = tables.first['columns'] as List;
        Map<String, dynamic> col(String n) =>
            cols.firstWhere((c) => (c as Map)['name'] == n)
                as Map<String, dynamic>;

        expect(col('starts_at')['driftType'], 'dateTime');
        expect(col('is_public')['driftType'], 'bool');
        // No declared driftType for id → key absent, not null.
        expect(col('id').containsKey('driftType'), isFalse);
      });

      test('handles zero-row table', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'empty_table': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
          tableCounts: {'empty_table': 0},
        );

        final tables = await handler.getSchemaMetadataList(query);

        expect(tables.first['rowCount'], 0);
      });

      test('handles multiple tables', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'alpha': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
            'beta': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
          tableCounts: {'alpha': 10, 'beta': 20},
        );

        final tables = await handler.getSchemaMetadataList(query);

        expect(tables, hasLength(2));
        final names = tables.map((t) => t['name']).toSet();
        expect(names, containsAll(['alpha', 'beta']));
      });

      test('includeForeignKeys embeds fk-meta maps per table', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'orders': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'user_id', 'type': 'INTEGER', 'pk': 0},
            ],
          },
          tableCounts: {'orders': 3},
          tableForeignKeys: {
            'orders': [
              {
                'id': 0,
                'seq': 0,
                'table': 'users',
                'from': 'user_id',
                'to': 'id',
              },
            ],
          },
        );

        final tables = await handler.getSchemaMetadataList(
          query,
          includeForeignKeys: true,
        );

        expect(tables, hasLength(1));
        final fks = tables.first['foreignKeys'] as List<dynamic>;
        expect(fks, hasLength(1));
        final fk0 = fks.first as Map;
        expect(fk0['fromColumn'], 'user_id');
        expect(fk0['toTable'], 'users');
        expect(fk0['toColumn'], 'id');
      });

      // -----------------------------------------------------
      // Feature 78 — relationship-manifest fold into foreignKeys
      // -----------------------------------------------------
      test(
        'folds a relationship manifest into foreignKeys when no PRAGMA FKs',
        () async {
          // A host that links by convention declares no SQLite FKs; the
          // manifest is the authoritative source and must surface as the
          // per-table `foreignKeys` so the web wizard treats it as ground truth.
          final ctx = createTestContext(
            declaredRelationships: () => const <DeclaredRelationship>[
              DeclaredRelationship(
                fromTable: 'phones',
                fromColumn: 'contactUUID',
                toTable: 'contacts',
                toColumn: 'saropaUUID',
                label: 'contact → phones',
              ),
            ],
          );
          final handler = SchemaHandler(ctx);
          final query = mockQueryWithTables(
            tableColumns: {
              'phones': [
                {'name': 'id', 'type': 'INTEGER', 'pk': 1},
                {'name': 'contactUUID', 'type': 'TEXT', 'pk': 0},
              ],
              'contacts': [
                {'name': 'saropaUUID', 'type': 'TEXT', 'pk': 1},
              ],
            },
            tableCounts: {'phones': 2, 'contacts': 1},
          );

          final tables = await handler.getSchemaMetadataList(
            query,
            includeForeignKeys: true,
          );

          final phones = tables.firstWhere((t) => t['name'] == 'phones');
          final fks = phones['foreignKeys'] as List<dynamic>;
          expect(fks, hasLength(1));
          final fk = fks.first as Map;
          expect(fk['fromColumn'], 'contactUUID');
          expect(fk['toTable'], 'contacts');
          expect(fk['toColumn'], 'saropaUUID');
          // Optional label rides along (consumer: diagram / wizard chip text).
          expect(fk['label'], 'contact → phones');

          // A table the manifest doesn't mention has no foreign keys.
          final contacts = tables.firstWhere((t) => t['name'] == 'contacts');
          expect(contacts['foreignKeys'] as List<dynamic>, isEmpty);
        },
      );

      test('merges manifest + PRAGMA FKs, deduping by edge identity', () async {
        // A host may declare some SQLite FKs and manifest the rest. The same
        // edge from both sources must appear once; the manifest's version wins
        // (it carries the label) — resolved precedence for duplicate edges.
        final ctx = createTestContext(
          declaredRelationships: () => const <DeclaredRelationship>[
            // Duplicates the real PRAGMA FK below (same edge identity).
            DeclaredRelationship(
              fromTable: 'orders',
              fromColumn: 'user_id',
              toTable: 'users',
              toColumn: 'id',
              label: 'order → user',
            ),
            // A manifest-only soft edge with no SQLite FK behind it.
            DeclaredRelationship(
              fromTable: 'orders',
              fromColumn: 'coupon_code',
              toTable: 'coupons',
              toColumn: 'code',
            ),
          ],
        );
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'orders': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'user_id', 'type': 'INTEGER', 'pk': 0},
              {'name': 'coupon_code', 'type': 'TEXT', 'pk': 0},
            ],
          },
          tableCounts: {'orders': 3},
          tableForeignKeys: {
            'orders': [
              {
                'id': 0,
                'seq': 0,
                'table': 'users',
                'from': 'user_id',
                'to': 'id',
              },
            ],
          },
        );

        final tables = await handler.getSchemaMetadataList(
          query,
          includeForeignKeys: true,
        );

        final fks = tables.first['foreignKeys'] as List<dynamic>;
        // Two distinct edges: the deduped user_id→users.id and coupon→coupons.
        expect(fks, hasLength(2));

        final userEdge =
            fks.firstWhere((e) => (e as Map)['fromColumn'] == 'user_id') as Map;
        // Manifest wins on the duplicate edge → its label survives.
        expect(userEdge['toTable'], 'users');
        expect(userEdge['label'], 'order → user');

        final couponEdge =
            fks.firstWhere((e) => (e as Map)['fromColumn'] == 'coupon_code')
                as Map;
        expect(couponEdge['toTable'], 'coupons');
        expect(couponEdge['toColumn'], 'code');
      });
    });

    // -------------------------------------------------------
    // getFullDumpSql
    // -------------------------------------------------------
    group('getFullDumpSql', () {
      test('includes schema DDL at top', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'items': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
        );

        final sql = await handler.getFullDumpSql(query);

        // Schema DDL should be present at the top.
        expect(sql, contains('CREATE TABLE items'));
        expect(sql, contains('-- Data dump'));
      });

      test('includes INSERT statements for each row', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'items': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'title', 'type': 'TEXT', 'pk': 0},
            ],
          },
          tableData: {
            'items': [
              {'id': 1, 'title': 'Widget'},
              {'id': 2, 'title': 'Gadget'},
            ],
          },
        );

        final sql = await handler.getFullDumpSql(query);

        // INSERT must use quoted column names (SQLite identifier safety).
        expect(sql, contains('INSERT INTO "items"'));
        expect(sql, contains('"id"'));
        expect(sql, contains('"title"'));
        // Values must be present; string values single-quoted.
        expect(sql, contains('1'));
        expect(sql, contains("'Widget'"));
        expect(sql, contains("'Gadget'"));
        // Exact INSERT line shape: INSERT INTO "table" ("col1", "col2") VALUES (...).
        expect(
          sql,
          matches(
            RegExp(r'INSERT INTO "items"\s+\("id",\s*"title"\)\s*VALUES'),
          ),
        );
      });

      test('INSERT values escape single quotes in strings', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'items': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'title', 'type': 'TEXT', 'pk': 0},
            ],
          },
          tableData: {
            'items': [
              {'id': 1, 'title': "O'Brien"},
            ],
          },
        );

        final sql = await handler.getFullDumpSql(query);

        // Single quote in value must be escaped (doubled) for SQL.
        expect(sql, contains("'O''Brien'"));
      });

      test('table with no rows produces no INSERT statements', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'empty_table': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
          // No tableData for empty_table → SELECT * returns empty.
        );

        final sql = await handler.getFullDumpSql(query);

        // Should still have schema but no INSERT.
        expect(sql, contains('CREATE TABLE empty_table'));
        expect(sql, isNot(contains('INSERT INTO "empty_table"')));
      });

      test('handles multiple tables', () async {
        final ctx = createTestContext();
        final handler = SchemaHandler(ctx);
        final query = mockQueryWithTables(
          tableColumns: {
            'alpha': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
            'beta': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
            ],
          },
          tableData: {
            'alpha': [
              {'id': 1},
            ],
            'beta': [
              {'id': 2},
            ],
          },
        );

        final sql = await handler.getFullDumpSql(query);

        expect(sql, contains('INSERT INTO "alpha"'));
        expect(sql, contains('INSERT INTO "beta"'));
      });

      // Wraps the mock so SELECT honors LIMIT/OFFSET over [total] synthetic
      // rows, and COUNT(*) reports [total]; records every SELECT issued.
      Future<List<Map<String, dynamic>>> Function(String) pagedQuery(
        int total,
        List<String> selects, {
        String type = 'INTEGER',
      }) {
        final base = mockQueryWithTables(
          tableColumns: {
            'big': [
              {'name': 'id', 'type': 'INTEGER', 'pk': 1},
              {'name': 'data', 'type': type, 'pk': 0},
            ],
          },
        );
        return (String sql) async {
          if (sql.startsWith('SELECT COUNT(*)')) {
            return [
              <String, dynamic>{'c': total},
            ];
          }
          if (sql.startsWith('SELECT ') && sql.contains('FROM "big"')) {
            selects.add(sql);
            final m = RegExp(r'LIMIT (\d+) OFFSET (\d+)').firstMatch(sql)!;
            final limit = int.parse(m.group(1)!);
            final offset = int.parse(m.group(2)!);
            final end = (offset + limit) > total ? total : offset + limit;
            return [
              for (var i = offset; i < end; i++)
                <String, dynamic>{'id': i, 'data': i},
            ];
          }
          return base(sql);
        };
      }

      test('pages rows and caps per table with TRUNCATED marker', () async {
        final selects = <String>[];
        final handler = SchemaHandler(createTestContext());

        final sql = await handler.getFullDumpSql(
          pagedQuery(2000, selects),
          maxRowsPerTable: 1200,
        );

        // 1200 rows written across 500/500/200 pages; no page exceeds 500.
        expect(RegExp('INSERT INTO "big"').allMatches(sql).length, 1200);
        expect(selects.length, 3);
        expect(selects.last, contains('LIMIT 200 OFFSET 1000'));
        expect(sql, contains('-- TRUNCATED: big (2000 rows, 1200 written)'));
      });

      test('no TRUNCATED marker when the table fits under the cap', () async {
        final selects = <String>[];
        final handler = SchemaHandler(createTestContext());

        final sql = await handler.getFullDumpSql(pagedQuery(10, selects));

        expect(RegExp('INSERT INTO "big"').allMatches(sql).length, 10);
        expect(sql, isNot(contains('TRUNCATED')));
      });

      test(
        'BLOB columns are NULL by default and kept with includeBlobs',
        () async {
          final selects = <String>[];
          final handler = SchemaHandler(createTestContext());

          final off = await handler.getFullDumpSql(
            pagedQuery(1, selects, type: 'BLOB'),
          );
          expect(selects.single, contains('NULL AS "data"'));
          expect(off, contains('-- BLOB columns written as NULL'));

          final selectsOn = <String>[];
          await handler.getFullDumpSql(
            pagedQuery(1, selectsOn, type: 'BLOB'),
            includeBlobs: true,
          );
          expect(selectsOn.single, isNot(contains('NULL AS')));
        },
      );
    });
  });
}
