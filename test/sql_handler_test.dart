// Unit tests for SqlHandler.explainSqlResult — specifically the
// index enrichment added alongside the EXPLAIN QUERY PLAN response.

import 'package:test/test.dart';

import 'package:saropa_drift_advisor/src/server/server_context.dart';
import 'package:saropa_drift_advisor/src/server/sql_handler.dart';

void main() {
  /// Creates a [SqlHandler] backed by a minimal [ServerContext].
  ///
  /// [internal] backs ServerContext.internalQuery, which index-metadata probes
  /// must use (not the instrumented caller query). Default simulates a host
  /// SQLite without table-valued PRAGMAs so the per-table fallback runs.
  SqlHandler makeHandler([
    Future<List<Map<String, dynamic>>> Function(String sql)? internal,
  ]) {
    final ctx = ServerContext(query: internal ?? (_) async => []);
    return SqlHandler(ctx);
  }

  group('explainSqlResult', () {
    test('returns indexes map keyed by tables in the explain plan', () async {
      // Mock query: EXPLAIN returns SCAN TABLE orders; PRAGMA queries
      // return one index on user_id.
      Future<List<Map<String, dynamic>>> mockQuery(String sql) async {
        // Simulate SQLite without pragma_* table-valued functions so the
        // per-table fallback path is exercised.
        if (sql.contains('pragma_index_list')) throw StateError('unsupported');
        if (sql.startsWith('EXPLAIN QUERY PLAN')) {
          return [
            <String, dynamic>{
              'id': 0,
              'parent': 0,
              'notused': 0,
              'detail': 'SCAN TABLE orders',
            },
          ];
        }
        if (sql == 'PRAGMA index_list("orders")') {
          return [
            <String, dynamic>{
              'seq': 0,
              'name': 'idx_orders_user_id',
              'unique': 0,
              'origin': 'c',
              'partial': 0,
            },
          ];
        }
        if (sql == 'PRAGMA index_info("idx_orders_user_id")') {
          return [
            <String, dynamic>{'seqno': 0, 'cid': 1, 'name': 'user_id'},
          ];
        }
        return [];
      }

      final handler = makeHandler(mockQuery);
      final result = await handler.explainSqlResult(
        mockQuery,
        'SELECT * FROM orders',
      );

      expect(result['rows'], isA<List<dynamic>>());
      expect(result['sql'], contains('EXPLAIN'));
      // Index enrichment: "orders" table has one index.
      final indexes = result['indexes'] as Map<String, dynamic>;
      expect(indexes, contains('orders'));
      final orderIndexes = indexes['orders'] as List<dynamic>;
      expect(orderIndexes, hasLength(1));
      final idx = orderIndexes[0] as Map<String, dynamic>;
      expect(idx['name'], 'idx_orders_user_id');
      expect(idx['columns'], ['user_id']);
      expect(idx['unique'], isFalse);
    });

    test('returns empty index list when table has no indexes', () async {
      Future<List<Map<String, dynamic>>> mockQuery(String sql) async {
        // Simulate SQLite without pragma_* table-valued functions so the
        // per-table fallback path is exercised.
        if (sql.contains('pragma_index_list')) throw StateError('unsupported');
        if (sql.startsWith('EXPLAIN QUERY PLAN')) {
          return [
            <String, dynamic>{
              'id': 0,
              'parent': 0,
              'notused': 0,
              'detail': 'SCAN TABLE logs',
            },
          ];
        }
        // No indexes on the logs table.
        if (sql.contains('PRAGMA index_list')) return [];
        return [];
      }

      final handler = makeHandler(mockQuery);
      final result = await handler.explainSqlResult(
        mockQuery,
        'SELECT * FROM logs',
      );

      final indexes = result['indexes'] as Map<String, dynamic>;
      expect(indexes, contains('logs'));
      expect(indexes['logs'], isEmpty);
    });

    test('returns indexes for multiple tables in a join', () async {
      Future<List<Map<String, dynamic>>> mockQuery(String sql) async {
        // Simulate SQLite without pragma_* table-valued functions so the
        // per-table fallback path is exercised.
        if (sql.contains('pragma_index_list')) throw StateError('unsupported');
        if (sql.startsWith('EXPLAIN QUERY PLAN')) {
          return [
            <String, dynamic>{
              'id': 0,
              'parent': 0,
              'notused': 0,
              'detail': 'SCAN TABLE users',
            },
            <String, dynamic>{
              'id': 1,
              'parent': 0,
              'notused': 0,
              'detail':
                  'SEARCH TABLE orders USING INDEX idx_orders_user_id (user_id=?)',
            },
          ];
        }
        if (sql == 'PRAGMA index_list("users")') return [];
        if (sql == 'PRAGMA index_list("orders")') {
          return [
            <String, dynamic>{
              'seq': 0,
              'name': 'idx_orders_user_id',
              'unique': 0,
            },
          ];
        }
        if (sql == 'PRAGMA index_info("idx_orders_user_id")') {
          return [
            <String, dynamic>{'seqno': 0, 'cid': 1, 'name': 'user_id'},
          ];
        }
        return [];
      }

      final handler = makeHandler(mockQuery);
      final result = await handler.explainSqlResult(
        mockQuery,
        'SELECT * FROM users JOIN orders ON users.id = orders.user_id',
      );

      final indexes = result['indexes'] as Map<String, dynamic>;
      // Both tables should appear in the index map.
      expect(indexes, contains('users'));
      expect(indexes, contains('orders'));
      expect(indexes['users'], isEmpty);
      expect((indexes['orders'] as List<dynamic>), hasLength(1));
    });

    test('batches index metadata into one internal query', () async {
      final seen = <String>[];
      Future<List<Map<String, dynamic>>> internal(String sql) async {
        seen.add(sql);
        return [
          <String, dynamic>{
            'tbl': 'orders',
            'idx': 'idx_a',
            'uniq': 1,
            'col': 'user_id',
          },
          <String, dynamic>{
            'tbl': 'orders',
            'idx': 'idx_a',
            'uniq': 1,
            'col': 'created',
          },
        ];
      }

      final handler = makeHandler(internal);
      final result = await handler.explainSqlResult(
        (sql) async => [
          <String, dynamic>{'detail': 'SCAN TABLE orders'},
        ],
        'SELECT * FROM orders',
      );
      // Exactly one metadata round-trip, no per-index PRAGMAs.
      expect(seen, hasLength(1));
      final idx = ((result['indexes'] as Map)['orders'] as List).single as Map;
      expect(idx['columns'], ['user_id', 'created']);
      expect(idx['unique'], isTrue);
    });

    test('returns error for empty SQL', () async {
      final handler = makeHandler();
      final result = await handler.explainSqlResult((_) async => [], '   ');
      expect(result, contains('error'));
    });

    test('returns error for non-read-only SQL', () async {
      final handler = makeHandler();
      final result = await handler.explainSqlResult(
        (_) async => [],
        'DROP TABLE users',
      );
      expect(result, contains('error'));
    });
  });
}
