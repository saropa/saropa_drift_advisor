// SQL handler extracted from _DriftDebugServerImpl.
// Handles POST /api/sql and POST /api/sql/explain.
// Read-only validation lives in sql_validator.dart.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../dvr_bindings.dart';

import 'server_constants.dart';
import 'server_context.dart';
import 'server_utils.dart';
import 'server_types.dart';
import 'sql_error_enricher.dart';
import 'sql_validator.dart';

/// Handles SQL execution and explain plan endpoints.
final class SqlHandler {
  /// Creates a [SqlHandler] with the given [ServerContext].
  SqlHandler(this._ctx);

  final ServerContext _ctx;

  /// Runs read-only SQL and returns result map (for VM service RPC).
  /// Returns {@code {"rows": [...]}} on success or {@code {"error": "..."}} on failure.
  ///
  /// When [isInternal] is true, the query is routed through
  /// [ServerContext.internalQuery] instead of the supplied [query]
  /// callback so the recorded timing is stamped with `isInternal: true`.
  /// This is how extension-owned diagnostic probes avoid polluting
  /// slow-query and perf-regression analysis with their own overhead.
  Future<Map<String, dynamic>> runSqlResult(
    DriftDebugQuery query,
    String sql, {
    bool isInternal = false,
    List<dynamic>? dvrArgs,
    Map<String, dynamic>? dvrNamedArgs,
  }) async {
    if (sql.trim().isEmpty) {
      return <String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorMissingSql,
      };
    }
    if (!SqlValidator.isReadOnlySql(sql)) {
      return <String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorReadOnlyOnly,
      };
    }
    try {
      // Route through internalQuery so the timing record is stamped as
      // extension-owned. This is what prevents the detector from seeing
      // its own diagnostic scans as user-app regressions.
      //
      // The execution is bounded by [ServerConstants.sqlStatementTimeout]: a
      // query that hangs in the host DB layer otherwise keeps this handler
      // awaiting forever, holding its connection open — the suspected cause of
      // the all-endpoints wedge. On timeout we abandon the await (the underlying
      // query is not cancellable from here, but it no longer blocks the
      // response) and fall through to a JSON error, so the connection is freed
      // and /api/health keeps answering.
      final dynamic raw = isInternal
          ? await _ctx.internalQuery(sql).timeout(_ctx.sqlStatementTimeout)
          : await _runUserSqlWithOptionalDvr(
              query,
              sql,
              dvrArgs: dvrArgs,
              dvrNamedArgs: dvrNamedArgs,
            ).timeout(_ctx.sqlStatementTimeout);
      final List<Map<String, dynamic>> rows = ServerUtils.normalizeRows(raw);

      // Bound the response: a query matching more than [maxSqlResultRows] is
      // clipped and the envelope reports the true count + a truncated flag, so a
      // wide query degrades to a well-formed bounded body instead of an
      // unbounded stream that can exhaust memory or stall the socket.
      final int total = rows.length;
      if (total > ServerConstants.maxSqlResultRows) {
        return <String, dynamic>{
          ServerConstants.jsonKeyRows: rows.sublist(
            0,
            ServerConstants.maxSqlResultRows,
          ),
          ServerConstants.jsonKeyRowCount: total,
          ServerConstants.jsonKeyTruncated: true,
        };
      }
      return <String, dynamic>{ServerConstants.jsonKeyRows: rows};
    } on TimeoutException catch (error, stack) {
      // Statement timeout: log for the host, but return a calm JSON error the
      // client can act on rather than the raw exception text.
      _ctx.logError(error, stack, kind: DriftDebugErrorKind.userQuery);
      return <String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorSqlTimeout,
      };
    } on Object catch (error, stack) {
      return await _handleQueryError(error, stack, sql);
    }
  }

  /// Runs [sql] through the instrumented query path, attaching optional DVR
  /// binding metadata when `/api/sql` included `args` / `namedArgs`.
  Future<List<Map<String, dynamic>>> _runUserSqlWithOptionalDvr(
    DriftDebugQuery query,
    String sql, {
    List<dynamic>? dvrArgs,
    Map<String, dynamic>? dvrNamedArgs,
  }) {
    final built = dvrParamsFromDeclarations(
      positional: dvrArgs,
      named: dvrNamedArgs,
    );
    if (built != null) {
      return _ctx.instrumentedQueryWithDvrMeta(
        sql,
        dvrDeclaredParams: built.params,
        dvrDeclaredParamsTruncated: built.truncated,
        dvrHasDeclaredBindings: true,
      );
    }
    return query(sql);
  }

  /// Handles POST /api/sql: body {"sql": "SELECT ..."} (optionally
  /// {"sql": "...", "internal": true} — see [SqlRequestBody.fromJson]).
  /// Validates read-only; returns {"rows": [...]}.
  Future<void> handleRunSql(HttpRequest request, DriftDebugQuery query) async {
    final body = await _readAndValidateSqlBody(request);
    if (body == null) {
      return;
    }
    final res = request.response;
    final result = await runSqlResult(
      query,
      body.sql,
      isInternal: body.isInternal,
      dvrArgs: body.dvrArgs,
      dvrNamedArgs: body.dvrNamedArgs,
    );
    // Encode-safe write: a query result may carry a value (DateTime, etc.) that
    // jsonEncode cannot encode directly; writeJsonResponse routes through
    // ServerUtils.jsonEncodeFallback so the body is always well-formed rather
    // than throwing mid-encode and leaving an empty 200.
    await _ctx.writeJsonResponse(
      res,
      result,
      statusCode: result.containsKey(ServerConstants.jsonKeyError)
          ? HttpStatus.internalServerError
          : null,
    );
  }

  /// Returns explain result for VM service RPC (Plan 68).
  /// [sql] must be read-only. Returns {rows, sql, indexes} or {error}.
  ///
  /// The `indexes` key maps each table referenced in the query plan
  /// to its list of indexes (name, columns, unique). This lets the
  /// frontend report which indexes are applied vs potentially missing.
  Future<Map<String, dynamic>> explainSqlResult(
    DriftDebugQuery query,
    String sql,
  ) async {
    if (sql.trim().isEmpty) {
      return <String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorMissingSql,
      };
    }
    if (!SqlValidator.isReadOnlySql(sql)) {
      return <String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorReadOnlyOnly,
      };
    }
    try {
      final explainSql = 'EXPLAIN QUERY PLAN $sql';
      // Same statement-timeout guard as runSqlResult: a hung EXPLAIN must not
      // hold the connection open (the all-endpoints wedge).
      final dynamic raw = await query(
        explainSql,
      ).timeout(_ctx.sqlStatementTimeout);
      final rows = ServerUtils.normalizeRows(raw);

      // Extract table names from EXPLAIN detail rows
      // (e.g. "SCAN TABLE foo", "SEARCH TABLE bar USING INDEX ...").
      final tableNames = <String>{};
      final tablePattern = RegExp(
        r'\b(?:SCAN|SEARCH)\s+TABLE\s+(\S+)',
        caseSensitive: false,
      );
      for (final row in rows) {
        final detail = row['detail']?.toString() ?? '';
        for (final match in tablePattern.allMatches(detail)) {
          final name = match.group(1);
          if (name != null) tableNames.add(name);
        }
      }

      // Fetch index info for each referenced table so the frontend can show
      // applied vs missing indexes. See _loadIndexesForTables for why this
      // goes through internalQuery with a timeout and a single round-trip.
      final indexes = await _loadIndexesForTables(tableNames);

      return <String, dynamic>{
        ServerConstants.jsonKeyRows: rows,
        ServerConstants.jsonKeySql: explainSql,
        'indexes': indexes,
      };
    } on TimeoutException catch (error, stack) {
      _ctx.logError(error, stack, kind: DriftDebugErrorKind.userQuery);
      return <String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorSqlTimeout,
      };
    } on Object catch (error, stack) {
      return await _handleQueryError(error, stack, sql);
    }
  }

  /// Collects index metadata (name, columns, unique) for [tableNames].
  ///
  /// Bug fixed: this used to issue PRAGMA index_list per table plus
  /// PRAGMA index_info per index, serially, on the instrumented user path with
  /// no timeout. That was an N+1 sweep, could wedge the connection, and filled
  /// the query-timing ring with the advisor's own probes. Now: one
  /// table-valued-pragma query, routed through [ServerContext.internalQuery]
  /// (timings stamped internal) and bounded by the statement timeout. Hosts
  /// whose SQLite predates table-valued PRAGMA functions (< 3.16) fall back to
  /// the per-table loop, still internal and still timed out.
  Future<Map<String, List<Map<String, dynamic>>>> _loadIndexesForTables(
    Set<String> tableNames,
  ) async {
    // Seed every referenced table so unknown/aliased names still appear with
    // an empty list, matching the previous per-table behavior.
    final indexes = <String, List<Map<String, dynamic>>>{
      for (final t in tableNames) t: <Map<String, dynamic>>[],
    };
    if (tableNames.isEmpty) return indexes;

    try {
      final inList = tableNames
          .map((t) => "'${t.replaceAll("'", "''")}'")
          .join(', ');
      // LEFT JOIN on index_info keeps expression indexes (no named columns).
      final sql =
          'SELECT m.name AS tbl, il.name AS idx, il."unique" AS uniq, '
          'ii.name AS col '
          'FROM sqlite_master m '
          'JOIN pragma_index_list(m.name) il '
          'LEFT JOIN pragma_index_info(il.name) ii '
          "WHERE m.type = 'table' AND m.name IN ($inList) "
          'ORDER BY m.name, il.seq, ii.seqno';
      final rows = ServerUtils.normalizeRows(
        await _ctx.internalQuery(sql).timeout(_ctx.sqlStatementTimeout),
      );
      // Group rows by (table, index), preserving column order.
      final byKey = <String, Map<String, dynamic>>{};
      for (final r in rows) {
        final tbl = r['tbl']?.toString();
        final idx = r['idx']?.toString();
        if (tbl == null || idx == null) continue;
        final entry = byKey.putIfAbsent('$tbl $idx', () {
          final created = <String, dynamic>{
            'name': idx,
            'columns': <String>[],
            // Null-safe: read 'uniq' once into a local so the type check and
            // the comparison use the same promoted value instead of indexing
            // the JSON-like row map twice (a missing/NULL key must yield false).
            'unique': switch (r['uniq']) {
              final int u => u > 0,
              _ => false,
            },
          };
          indexes.putIfAbsent(tbl, () => <Map<String, dynamic>>[]).add(created);
          return created;
        });
        final col = r['col']?.toString() ?? '';
        // Null-safe: type-test instead of a hard cast so a missing or
        // wrongly-typed 'columns' entry is skipped rather than throwing.
        final columns = entry['columns'];
        if (col.isNotEmpty && columns is List<String>) columns.add(col);
      }
      return indexes;
    } on TimeoutException {
      // A timeout is a real hang signal; let the caller report it.
      rethrow;
    } on Object {
      // Older SQLite without pragma_* table-valued functions: fall through.
    }

    for (final tableName in tableNames) {
      final idxRows = ServerUtils.normalizeRows(
        await _ctx
            .internalQuery(
              'PRAGMA index_list(${ServerUtils.quoteIdent(tableName)})',
            )
            .timeout(_ctx.sqlStatementTimeout),
      );
      final tableIndexes = <Map<String, dynamic>>[];
      for (final idx in idxRows) {
        final idxName = idx['name']?.toString();
        final unique = idx['unique'];
        if (idxName == null) continue;
        final infoRows = ServerUtils.normalizeRows(
          await _ctx
              .internalQuery(
                'PRAGMA index_info(${ServerUtils.quoteIdent(idxName)})',
              )
              .timeout(_ctx.sqlStatementTimeout),
        );
        tableIndexes.add(<String, dynamic>{
          'name': idxName,
          'columns': infoRows
              .map((r) => r['name']?.toString() ?? '')
              .where((c) => c.isNotEmpty)
              .toList(),
          'unique': unique is int && unique > 0,
        });
      }
      indexes[tableName] = tableIndexes;
    }
    return indexes;
  }

  /// Handles POST /api/sql/explain: body {"sql": "SELECT ..."}.
  /// Prepends EXPLAIN QUERY PLAN; returns {"rows": [...], "sql": "...",
  /// "indexes": {tableName: [{name, columns, unique}]}}.
  Future<void> handleExplainSql(
    HttpRequest request,
    DriftDebugQuery query,
  ) async {
    final body = await _readAndValidateSqlBody(request);
    if (body == null) {
      return;
    }
    // The isInternal flag on the body is ignored: the EXPLAIN itself runs on
    // the instrumented user path, but the index-metadata probes it triggers
    // always run through internalQuery (see _loadIndexesForTables) so they
    // never count as user workload.
    final res = request.response;
    final result = await explainSqlResult(query, body.sql);
    await _ctx.writeJsonResponse(
      res,
      result,
      statusCode: result.containsKey(ServerConstants.jsonKeyError)
          ? HttpStatus.internalServerError
          : null,
    );
  }

  /// Validated POST /api/sql request body. Checks Content-Type then
  /// decodes and validates.
  ({SqlRequestBody? body, String? error}) parseSqlBody(
    HttpRequest request,
    String body,
  ) {
    final contentType = request.headers.contentType?.mimeType;
    if (contentType != 'application/json') {
      return (body: null, error: 'Content-Type must be application/json');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on Object catch (error, stack) {
      _ctx.logError(error, stack, kind: DriftDebugErrorKind.userQuery);
      return (body: null, error: ServerConstants.errorInvalidJson);
    }
    if (decoded is! Map<String, dynamic>) {
      return (body: null, error: ServerConstants.errorInvalidJson);
    }
    final rawSql = decoded[ServerConstants.jsonKeySql];
    if (rawSql is! String || rawSql.trim().isEmpty) {
      return (body: null, error: ServerConstants.errorMissingSql);
    }
    final bodyObj = SqlRequestBody.fromJson(decoded);
    if (bodyObj == null) {
      return (body: null, error: ServerConstants.errorMissingSql);
    }
    return (body: bodyObj, error: null);
  }

  /// Reads, parses, and validates a POST SQL request body. Returns the
  /// validated [SqlRequestBody] (sql + isInternal tag), or null if validation
  /// failed (error response already sent and closed).
  ///
  /// Returns the full body rather than just the sql string so callers can
  /// see the `internal` flag — needed to route extension-owned probes
  /// through [ServerContext.internalQuery] and keep their timings out of
  /// slow-query / perf-regression diagnostics.
  Future<SqlRequestBody?> _readAndValidateSqlBody(HttpRequest request) async {
    final res = request.response;
    String body;
    try {
      final bytes = await ServerUtils.readBodyBytes(
        request,
        maxBytes: ServerConstants.maxRequestBodyBytes,
      );
      if (bytes == null) {
        await _ctx.sendPayloadTooLarge(res);
        return null;
      }
      body = utf8.decode(bytes);
    } on Object catch (error, stack) {
      _ctx.logError(error, stack, kind: DriftDebugErrorKind.userQuery);
      res.statusCode = HttpStatus.badRequest;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError: ServerConstants.errorInvalidRequestBody,
        }),
      );
      await res.close();
      return null;
    }
    final result = parseSqlBody(request, body);
    final bodyObj = result.body;
    if (bodyObj == null) {
      res.statusCode = HttpStatus.badRequest;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError:
              result.error ?? ServerConstants.errorInvalidJson,
        }),
      );
      await res.close();
      return null;
    }
    final String sql = bodyObj.sql;
    if (!SqlValidator.isReadOnlySql(sql)) {
      res.statusCode = HttpStatus.badRequest;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError: ServerConstants.errorReadOnlyOnly,
        }),
      );
      await res.close();
      return null;
    }
    return bodyObj;
  }

  /// Handles query execution errors with reduced noise for
  /// expected "no such table/view" SQLite errors.
  ///
  /// These errors are common when the schema has changed since
  /// the last metadata fetch (e.g. a table was dropped or the
  /// connected app restarted with a different schema). A short
  /// warning is logged instead of the full stack trace.
  ///
  /// All other errors are logged with the full stack trace via
  /// [ServerContext.logError].
  Future<Map<String, String>> _handleQueryError(
    Object error,
    StackTrace stack,
    String sql,
  ) async {
    final rawMessage = error.toString();

    // A dropped/renamed table is expected after a schema change; log it quietly
    // and return the bare message — there is no column to suggest.
    if (rawMessage.contains('no such table') ||
        rawMessage.contains('no such view')) {
      _ctx.log('Query skipped (table/view not found): $sql');
      return <String, String>{ServerConstants.jsonKeyError: rawMessage};
    }

    _ctx.logError(error, stack, kind: DriftDebugErrorKind.userQuery);

    // Schema-mismatch failures (unknown column, or a reserved word misused as
    // an alias) are the common /api/sql mistakes the source-file checker
    // already explains for Dart code. Enrich the message with the nearest real
    // column + the table's actual columns so an interactive client gets the
    // same guidance instead of a bare SqliteException. Schema lookups run
    // through internalQuery so they stay out of slow-query diagnostics.
    var message = rawMessage;
    if (rawMessage.contains('no such column') ||
        rawMessage.contains('syntax error')) {
      message = await SqlErrorEnricher.enrich(
        message: rawMessage,
        sql: sql,
        query: _ctx.internalQuery,
        onError: _ctx.logError,
      );
    }

    return <String, String>{ServerConstants.jsonKeyError: message};
  }
}
