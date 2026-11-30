/**
 * Captures INSERT/UPDATE/DELETE mutations triggered by the server's
 * [DriftDebugWriteQuery] callback and stores them in an in-memory ring buffer.
 *
 * The server currently exposes mutations only via the optional
 * `/api/mutations` endpoint, which is enabled when `writeQuery` is configured.
 *
 * **Long-poll idle path:** [MutationTracker.waitForAnyEvent] backs `GET /api/mutations`
 * when no events are queued yet. Elapsing the wait timeout without a mutation is
 * expected; do not emit high-volume [developer.log] on that path or the VM
 * service can be flooded when multiple clients long-poll.
 *
 * Note: this implementation is best-effort. It infers the affected table/type
 * and, for INSERT, captures the inserted row using `last_insert_rowid()`.
 * For UPDATE/DELETE it only captures before/after rows when a simple WHERE
 * clause can be extracted from the SQL.
 */
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'blob_safe_select.dart';
import 'server_constants.dart';
import 'server_typedefs.dart';
import 'server_utils.dart';

enum MutationType { insert, update, delete }

/// Row snapshots gathered around a single tracked DML write (for DVR / diagnostics).
///
/// Returned by [MutationTracker.captureFromWriteQuery] when the SQL was parsed as
/// INSERT/UPDATE/DELETE. `null` from that method means the statement was not
/// recognized as tracked DML (the write still executed).
final class MutationRowSnapshots {
  const MutationRowSnapshots({
    required this.beforeRows,
    required this.afterRows,
    this.truncated = false,
  });

  final List<Map<String, dynamic>>? beforeRows;
  final List<Map<String, dynamic>>? afterRows;

  /// True when a snapshot matched more than
  /// [ServerConstants.mutationCaptureMaxRows] rows and was clipped.
  final bool truncated;
}

final class MutationEvent {
  MutationEvent({
    required this.id,
    required this.type,
    required this.table,
    required this.sql,
    required this.timestamp,
    required this.beforeRows,
    required this.afterRows,
    this.truncated = false,
  });

  final int id;
  final MutationType type;
  final String table;
  final String sql;
  final DateTime timestamp;
  final List<Map<String, dynamic>>? beforeRows;
  final List<Map<String, dynamic>>? afterRows;

  /// True when before/after rows were clipped to the capture row cap, so the
  /// UI can say the snapshot is partial rather than imply it is complete.
  final bool truncated;

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type.name,
    'table': table,
    'before': beforeRows,
    'after': afterRows,
    'sql': sql,
    'timestamp': timestamp.toUtc().toIso8601String(),
    if (truncated) 'truncated': true,
  };
}

class MutationTracker {
  static const int maxEvents = 500;

  final List<MutationEvent> _events = [];

  /// Approximate bytes of row data retained in [_events]; kept in step with
  /// the list so the byte budget can be enforced without re-measuring.
  int _retainedBytes = 0;
  final Map<int, int> _eventBytes = {};
  final List<Completer<void>> _waiters = [];
  int _latestId = 0;

  int get latestId => _latestId;

  List<MutationEvent> eventsSince(int since) {
    if (_events.isEmpty) return const [];
    // Ids are monotonically increasing with evictions, so linear scan
    // is fine for 500-entry buffers.
    return _events.where((e) => e.id > since).toList(growable: false);
  }

  /// Waits until [timeout] elapses or a mutation is recorded (whichever comes first).
  ///
  /// A timeout is the normal outcome when `/api/mutations` long-polls and nothing
  /// changes; callers must not treat it as a failure. Completes normally in both cases.
  Future<void> waitForAnyEvent(Duration timeout) async {
    final completer = Completer<void>();
    _waiters.add(completer);

    try {
      // Use onTimeout instead of catching TimeoutException — idle long-poll
      // completion is the normal path, not an error. Logging every expected
      // timeout (e.g. every 30s per /api/mutations client) would flood the
      // VM service and stall the app.
      await completer.future.timeout(
        timeout,
        onTimeout: () {
          if (!completer.isCompleted) completer.complete();
        },
      );
    } finally {
      _waiters.remove(completer);
    }
  }

  /// Runs [originalWrite] with optional before/after row snapshots.
  ///
  /// Returns `null` when [sql] is not recognized as a tracked DML statement
  /// (write still runs). Otherwise returns the snapshot lists captured for
  /// that statement (either may be null when capture was not possible).
  Future<MutationRowSnapshots?> captureFromWriteQuery({
    required DriftDebugWriteQuery originalWrite,
    required DriftDebugQuery readQuery,
    required String sql,
  }) async {
    final parsed = _parseSqlForMutation(sql);
    if (parsed == null) {
      await originalWrite(sql);
      return null;
    }

    final type = parsed.type;
    final table = parsed.table;
    final whereClause = parsed.whereClause;

    List<Map<String, dynamic>>? beforeRows;
    List<Map<String, dynamic>>? afterRows;
    int? maxRowidBefore;
    // Set when any snapshot was clipped to the row cap.
    var truncated = false;

    try {
      if (type == MutationType.insert) {
        // Insert: remember the highest rowid BEFORE the write so the new row
        // can be found afterwards without last_insert_rowid(), which is
        // per-connection state and meaningless on a separate read connection.
        maxRowidBefore = await _maxRowid(readQuery: readQuery, table: table);
      } else {
        // Update/Delete: capture before/after when a simple WHERE can be
        // extracted. We best-effort this; when parsing fails, before/after
        // remain null.
        if (whereClause != null) {
          final before = await _captureByWhere(
            readQuery: readQuery,
            table: table,
            whereClause: whereClause,
          );
          beforeRows = before?.rows;
          truncated = truncated || (before?.truncated ?? false);
        }
      }

      // Execute the write statement (may throw).
      await originalWrite(sql);

      if (type == MutationType.insert) {
        // Capture the inserted row by rowid.
        afterRows = await _captureAfterInsert(
          readQuery: readQuery,
          table: table,
          maxRowidBefore: maxRowidBefore,
        );
      } else {
        if (whereClause != null) {
          final after = await _captureByWhere(
            readQuery: readQuery,
            table: table,
            whereClause: whereClause,
          );
          afterRows = after?.rows;
          truncated = truncated || (after?.truncated ?? false);
        }
      }
    } on Object catch (error, stack) {
      // Log best-effort capture failures so silent mutation losses are visible.
      developer.log(
        'Mutation capture failed for table "$table".',
        name: 'saropa_drift_advisor.mutation_tracker',
        error: error,
        stackTrace: stack,
      );
      // Don't prevent the caller from seeing writeQuery errors.
      // Still record the mutation so the UI can show what failed.
      _recordEvent(
        type: type,
        table: table,
        beforeRows: beforeRows,
        afterRows: afterRows,
        sql: sql,
        truncated: truncated,
      );
      rethrow;
    }

    _recordEvent(
      type: type,
      table: table,
      beforeRows: beforeRows,
      afterRows: afterRows,
      sql: sql,
      truncated: truncated,
    );
    return MutationRowSnapshots(
      beforeRows: beforeRows,
      afterRows: afterRows,
      truncated: truncated,
    );
  }

  /// Appends a [MutationEvent] built from the args, evicts oldest entries
  /// past [maxEvents] to bound memory, and signals any pending long-poll
  /// waiters so they wake on the new event.
  void _recordEvent({
    required MutationType type,
    required String table,
    required List<Map<String, dynamic>>? beforeRows,
    required List<Map<String, dynamic>>? afterRows,
    required String sql,
    bool truncated = false,
  }) {
    final id = ++_latestId;
    final event = MutationEvent(
      id: id,
      type: type,
      table: table,
      sql: sql,
      beforeRows: beforeRows,
      afterRows: afterRows,
      timestamp: DateTime.now(),
      truncated: truncated,
    );

    _events.add(event);
    final bytes = _estimateBytes(beforeRows) + _estimateBytes(afterRows);
    _eventBytes[id] = bytes;
    _retainedBytes += bytes;

    // Evict by entry count AND by byte budget: entry count alone let 500
    // events each hold large row sets. The newest event is always kept so a
    // single oversized mutation is still visible (it is already row-capped).
    while (_events.length > 1 &&
        (_events.length > maxEvents ||
            _retainedBytes > ServerConstants.mutationEventsMaxBytes)) {
      final evicted = _events.removeAt(0);
      _retainedBytes -= _eventBytes.remove(evicted.id) ?? 0;
    }

    // Notify all waiters that at least one event was added.
    for (final waiter in List<Completer<void>>.from(_waiters)) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _waiters.clear();
  }

  /// Approximate retained size of [rows] as its JSON length; 0 when null.
  /// Falls back to a per-row constant if a value cannot be JSON-encoded so
  /// the budget still grows with row count.
  static int _estimateBytes(List<Map<String, dynamic>>? rows) {
    if (rows == null || rows.isEmpty) return 0;
    try {
      return jsonEncode(rows, toEncodable: (o) => o.toString()).length;
    } on Object {
      return rows.length * 1024;
    }
  }

  static Future<_CapturedRows?> _captureByWhere({
    required DriftDebugQuery readQuery,
    required String table,
    required String whereClause,
  }) async {
    try {
      // BLOB-safe select: an UPDATE/DELETE's WHERE clause can match many
      // rows (e.g. an unconditional update), so this capture is not
      // guaranteed single-row. Without a BLOB-safe projection, capturing an
      // arbitrary WHERE match on a table with BLOB columns hits the same
      // OOM defect fixed in snapshot_handler.dart (see
      // plans/history/2026.09/20260902/005_infra_snapshot_capture_select_star_blob_oom.md). The row
      // cap mirrors ServerConstants.maxSqlResultRows used elsewhere.
      final selectList = await BlobSafeSelect.selectListForTable(
        readQuery,
        table,
      );
      final sql =
          'SELECT $selectList FROM ${ServerUtils.quoteIdent(table)} '
          'WHERE $whereClause LIMIT ${ServerConstants.mutationCaptureMaxRows + 1}';
      final rows = await readQuery(sql);
      // Read cap + 1 rows: the extra row proves more matched, so the
      // snapshot is clipped to the cap and flagged instead of silently
      // looking complete.
      if (rows.length > ServerConstants.mutationCaptureMaxRows) {
        return _CapturedRows(
          rows.sublist(0, ServerConstants.mutationCaptureMaxRows),
          truncated: true,
        );
      }
      return _CapturedRows(rows, truncated: false);
    } on Object catch (error, stack) {
      // Capture is optional; log and continue when snapshot reads fail.
      developer.log(
        'Failed to capture rows by WHERE clause for table "$table".',
        name: 'saropa_drift_advisor.mutation_tracker',
        error: error,
        stackTrace: stack,
      );
      return null;
    }
  }

  /// Highest rowid currently in [table] (0 when empty), or null when the
  /// lookup fails (e.g. WITHOUT ROWID table). Read-connection safe: it does
  /// not depend on per-connection state like last_insert_rowid().
  static Future<int?> _maxRowid({
    required DriftDebugQuery readQuery,
    required String table,
  }) async {
    try {
      final rows = await readQuery(
        'SELECT COALESCE(MAX(rowid), 0) AS m FROM ${ServerUtils.quoteIdent(table)}',
      );
      if (rows.isEmpty) return null;
      final v = rows.first.values.first;
      return v is int ? v : (v is num ? v.toInt() : null);
    } on Object catch (error, stack) {
      developer.log(
        'Failed to read max rowid for table "$table".',
        name: 'saropa_drift_advisor.mutation_tracker',
        error: error,
        stackTrace: stack,
      );
      return null;
    }
  }

  static Future<List<Map<String, dynamic>>?> _captureAfterInsert({
    required DriftDebugQuery readQuery,
    required String table,
    required int? maxRowidBefore,
  }) async {
    // Without a pre-insert baseline the new row cannot be identified
    // reliably; skip capture rather than return an unrelated row.
    if (maxRowidBefore == null) return null;
    try {
      // Capture a single row (best-effort). For multi-row inserts, this will
      // only reflect the last inserted row. `LIMIT 1` bounds this to one
      // row (last_insert_rowid() is avoided: it is per-connection state and
      // wrong when reads and writes use different connections), but a BLOB column on that
      // row can still be arbitrarily large, so project it BLOB-safe the same
      // as the WHERE-based capture above rather than assuming "one row" also
      // means "small".
      final selectList = await BlobSafeSelect.selectListForTable(
        readQuery,
        table,
      );
      final sql =
          'SELECT $selectList FROM ${ServerUtils.quoteIdent(table)} '
          'WHERE rowid > $maxRowidBefore ORDER BY rowid DESC LIMIT 1';
      return await readQuery(sql);
    } on Object catch (error, stack) {
      // Capture is optional; log and continue when post-insert lookup fails.
      developer.log(
        'Failed to capture inserted row for table "$table".',
        name: 'saropa_drift_advisor.mutation_tracker',
        error: error,
        stackTrace: stack,
      );
      return null;
    }
  }

  _ParsedMutation? _parseSqlForMutation(String rawSql) {
    // Use real regex escapes (\s, \w, \b): in a raw Dart string, `\\s` is
    // backslash + "s" (two literals), not whitespace — that broke matching.
    final sql = rawSql.trim().replaceAll(RegExp(r';\s*$'), '');

    final insertMatch = RegExp(
      r'insert\s+into\s+(?:(?:"([^"]+)")|(?:([A-Za-z_][\w$]*)))',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (insertMatch != null) {
      final table = _unescapeQuotedIdentifier(
        insertMatch.group(1) ?? insertMatch.group(2) ?? '',
      );
      if (table.isNotEmpty) {
        return _ParsedMutation(type: MutationType.insert, table: table);
      }
    }

    final updateMatch = RegExp(
      r'update\s+(?:(?:"([^"]+)")|(?:([A-Za-z_][\w$]*)))',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (updateMatch != null) {
      final table = _unescapeQuotedIdentifier(
        updateMatch.group(1) ?? updateMatch.group(2) ?? '',
      );
      if (table.isNotEmpty) {
        return _ParsedMutation(
          type: MutationType.update,
          table: table,
          whereClause: _extractWhereClause(sql),
        );
      }
    }

    final deleteMatch = RegExp(
      r'delete\s+from\s+(?:(?:"([^"]+)")|(?:([A-Za-z_][\w$]*)))',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (deleteMatch != null) {
      final table = _unescapeQuotedIdentifier(
        deleteMatch.group(1) ?? deleteMatch.group(2) ?? '',
      );
      if (table.isNotEmpty) {
        return _ParsedMutation(
          type: MutationType.delete,
          table: table,
          whereClause: _extractWhereClause(sql),
        );
      }
    }

    return null;
  }

  /// Extracts the WHERE clause body from [sql] (UPDATE / DELETE), stopping
  /// at RETURNING, end of statement, or trailing semicolon. Returns null
  /// when no WHERE is present so unconditional mutations can be detected.
  static String? _extractWhereClause(String sql) {
    final match = RegExp(
      r'\bWHERE\b\s+(.+?)\s*(?:\bRETURNING\b|$|;)',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (match == null) return null;
    final where = match.group(1)?.trim();
    if (where == null || where.isEmpty) return null;
    return where;
  }

  static String _unescapeQuotedIdentifier(String raw) {
    // Import escapes identifiers by doubling embedded quotes: "" -> "
    return raw.replaceAll('""', '"');
  }
}

/// Rows from a capped before/after read plus whether they were clipped.
final class _CapturedRows {
  const _CapturedRows(this.rows, {required this.truncated});

  final List<Map<String, dynamic>> rows;
  final bool truncated;
}

final class _ParsedMutation {
  const _ParsedMutation({
    required this.type,
    required this.table,
    this.whereClause,
  });

  final MutationType type;
  final String table;
  final String? whereClause;
}
