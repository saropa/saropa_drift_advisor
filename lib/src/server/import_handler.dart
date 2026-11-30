// Import handler extracted from _DriftDebugServerImpl.
// Handles POST /api/import for CSV, JSON, and SQL data import.

import 'dart:convert';
import 'dart:io';

// Relative import: this file lives inside saropa_drift_advisor, so a
// self-referential package URI would trip depend_on_referenced_packages
// (a package cannot list itself in pubspec dependencies).
import '../drift_debug_import.dart';

import 'server_constants.dart';
import 'server_context.dart';
import 'server_utils.dart';

/// Handles data import API endpoint.
///
/// Example:
/// ```dart
/// final handler = ImportHandler(ctx);
/// await handler.handleImport(request);
/// ```
final class ImportHandler {
  /// Creates an [ImportHandler] with the given [ServerContext].
  ImportHandler(this._ctx);

  final ServerContext _ctx;

  /// Handles POST /api/import: imports CSV, JSON, or SQL data.
  Future<void> handleImport(HttpRequest request) async {
    final res = request.response;

    if (_ctx.writeQuery == null) {
      res.statusCode = HttpStatus.notImplemented;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError:
              'Import not configured. Pass writeQuery to DriftDebugServer.start().',
        }),
      );
      await res.close();

      return;
    }

    try {
      final bytes = await ServerUtils.readBodyBytes(
        request,
        maxBytes: ServerConstants.maxRequestBodyBytes,
      );
      if (bytes == null) {
        await _ctx.sendPayloadTooLarge(res);
        return;
      }

      final body = utf8.decode(bytes);
      final decoded = ServerUtils.parseJsonMap(body);

      if (decoded == null) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError: 'Invalid JSON body',
          }),
        );
        await res.close();

        return;
      }

      final format = decoded['format'] as String?;
      final data = decoded['data'] as String?;
      final table = decoded['table'] as String?;

      if (format == null || data == null || table == null) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError:
                'Missing required fields: format, data, table',
          }),
        );
        await res.close();

        return;
      }

      // Optional column mapping for CSV: map from CSV header name to table column name.
      Map<String, String>? csvColumnMapping;
      final rawMapping = decoded['columnMapping'];
      if (rawMapping is Map) {
        csvColumnMapping = <String, String>{};
        for (final entry in rawMapping.entries) {
          final k = entry.key;
          final v = entry.value;
          if (k is String && v is String) {
            csvColumnMapping[k] = v;
          }
        }
      }

      // Validate table exists
      final tableNames = await ServerUtils.getTableNames(
        _ctx.instrumentedQuery,
      );

      if (!tableNames.contains(table)) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError: 'Table "$table" not found.',
          }),
        );
        await res.close();

        return;
      }

      const processor = DriftDebugImportProcessor();
      final writeQuery = _ctx.writeQuery!;
      final result = await processor.processImport(
        format: format,
        data: data,
        table: table,
        // Each import row write is serialized against batch transactions.
        writeQuery: (String sql) =>
            _ctx.runExclusiveWrite<void>(() => writeQuery(sql)),
        sqlLiteral: ServerUtils.sqlLiteral,
        csvColumnMapping: csvColumnMapping,
      );

      // Invalidate cached table names so checkDataChange
      // re-queries sqlite_master in case the import
      // changed the schema (e.g., new tables).
      _ctx.invalidateTableNameCache();

      // Bump generation so live-refresh picks up new rows.
      await _ctx.checkDataChange();

      _ctx.setJsonHeaders(res);
      res.write(jsonEncode(result.toJson()));
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      res.statusCode = HttpStatus.internalServerError;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError: error.toString(),
        }),
      );
    } finally {
      await res.close();
    }
  }
}
