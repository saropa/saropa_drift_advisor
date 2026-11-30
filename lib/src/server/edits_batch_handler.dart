// Handles POST /api/edits/apply: run validated UPDATE/INSERT/DELETE statements
// in one SQLite transaction via [ServerContext.writeQuery].

import 'dart:convert';
import 'dart:io';

import 'server_constants.dart';
import 'server_context.dart';
import 'server_utils.dart';
import 'sql_validator.dart';

/// Structured failure metadata for one statement in a batch apply.
final class BatchApplyStatementError implements Exception {
  BatchApplyStatementError({
    required this.index,
    required this.statement,
    required this.cause,
  });

  final int index;
  final String statement;
  final Object cause;

  @override
  String toString() => 'Statement #$index failed during batch apply: $cause';
}

/// HTTP handler for VS Code extension batch application of pending data edits.
final class EditsBatchHandler {
  /// Creates a handler bound to [ctx].
  EditsBatchHandler(this._ctx);

  final ServerContext _ctx;

  /// Maximum statements per request (guards oversized bodies).
  static const int maxStatements = 500;

  /// Validates and runs [statements] in one transaction. Used by HTTP and VM RPC.
  ///
  /// Requires [ServerContext.writeQuery]. Throws [ArgumentError], [FormatException],
  /// or the underlying DB error. Calls [ServerContext.checkDataChange] after commit.
  Future<void> runValidatedBatchStatements(List<String> statements) async {
    final writeQuery = _ctx.writeQuery;
    if (writeQuery == null) {
      throw StateError(
        'Batch apply not configured. Pass writeQuery to DriftDebugServer.start().',
      );
    }
    if (statements.isEmpty) {
      throw ArgumentError.value(statements, 'statements', 'must be non-empty');
    }
    if (statements.length > maxStatements) {
      throw ArgumentError('Too many statements (max $maxStatements).');
    }
    for (final entry in statements.asMap().entries) {
      final rawStmt = entry.value;
      if (rawStmt.trim().isEmpty) {
        throw FormatException('Empty statement at index ${entry.key}');
      }
      if (!SqlValidator.isSingleDataMutationSql(rawStmt)) {
        throw FormatException(
          'Invalid data statement at index ${entry.key} (allowed: single UPDATE, '
          'INSERT INTO, or DELETE FROM).',
        );
      }
    }

    // Serialize the whole BEGIN..COMMIT window against every other write path
    // so concurrent requests cannot share or roll back each other's transaction.
    await _ctx.runExclusiveWrite<void>(
      () => _runTransaction(writeQuery, statements),
    );

    await _ctx.checkDataChange();
  }

  /// Executes BEGIN / [statements] / COMMIT, rolling back on failure. Caller
  /// must hold the write lock ([ServerContext.runExclusiveWrite]).
  Future<void> _runTransaction(
    DriftDebugWriteQuery writeQuery,
    List<String> statements,
  ) async {
    // True only once THIS request's BEGIN succeeded. ROLLBACK is emitted only
    // then, so a failed BEGIN can never roll back someone else's transaction.
    var opened = false;
    try {
      await writeQuery('BEGIN IMMEDIATE;');
      opened = true;
      for (final entry in statements.asMap().entries) {
        final rawStmt = entry.value;
        var s = rawStmt.trim();
        if (!s.endsWith(';')) {
          s = '$s;';
        }
        try {
          await writeQuery(s);
        } on Object catch (statementError, statementStack) {
          // Use as throw operand so the [Never] return is not treated as discarded.
          throw Error.throwWithStackTrace(
            BatchApplyStatementError(
              index: entry.key,
              statement: rawStmt,
              cause: statementError,
            ),
            statementStack,
          );
        }
      }
      await writeQuery('COMMIT;');
    } on Object catch (error, stack) {
      if (opened) {
        try {
          await writeQuery('ROLLBACK;');
        } on Object catch (rollbackError, rollbackStack) {
          // Rollback failures are non-fatal to caller semantics, but must be
          // logged to preserve observability of transaction cleanup issues.
          _ctx.logError(rollbackError, rollbackStack);
        }
      }
      // Surface and log the original transactional failure.
      _ctx.logError(error, stack);
      rethrow;
    }
  }

  /// POST body: `{ "statements": [ "UPDATE ...", ... ] }`.
  Future<void> handleApplyBatch(HttpRequest request) async {
    final res = request.response;
    final writeQuery = _ctx.writeQuery;

    if (writeQuery == null) {
      res.statusCode = HttpStatus.notImplemented;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError:
              'Batch apply not configured. Pass writeQuery to '
              'DriftDebugServer.start().',
        }),
      );
      await res.close();
      return;
    }

    late String body;
    try {
      final bytes = await ServerUtils.readBodyBytes(
        request,
        maxBytes: ServerConstants.maxRequestBodyBytes,
      );
      if (bytes == null) {
        await _ctx.sendPayloadTooLarge(res);
        return;
      }
      body = utf8.decode(bytes);
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _badRequest(res, ServerConstants.errorInvalidRequestBody);
      return;
    }

    final decoded = ServerUtils.parseJsonMap(body);
    if (decoded == null) {
      await _badRequest(res, ServerConstants.errorInvalidJson);
      return;
    }

    final rawList = decoded[ServerConstants.jsonKeyStatements];
    if (rawList is! List<dynamic>) {
      await _badRequest(
        res,
        'Body must include "${ServerConstants.jsonKeyStatements}" as a JSON array.',
      );
      return;
    }
    if (rawList.isEmpty) {
      await _badRequest(
        res,
        '"${ServerConstants.jsonKeyStatements}" must be a non-empty array.',
      );
      return;
    }
    if (rawList.length > maxStatements) {
      await _badRequest(res, 'Too many statements (max $maxStatements).');
      return;
    }

    final statements = <String>[];
    for (final item in rawList) {
      if (item is! String || item.trim().isEmpty) {
        await _badRequest(res, 'Each statement must be a non-empty string.');
        return;
      }
      statements.add(item);
    }

    try {
      await runValidatedBatchStatements(statements);
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      res.statusCode = HttpStatus.internalServerError;
      _ctx.setJsonHeaders(res);
      final errorPayload = <String, Object>{
        ServerConstants.jsonKeyError: error.toString(),
      };
      if (error is BatchApplyStatementError) {
        errorPayload[ServerConstants.jsonKeyFailedIndex] = error.index;
        errorPayload[ServerConstants.jsonKeyFailedStatement] = error.statement;
      }
      res.write(jsonEncode(errorPayload));
      await res.close();
      return;
    }

    res.statusCode = HttpStatus.ok;
    _ctx.setJsonHeaders(res);
    res.write(
      jsonEncode(<String, dynamic>{
        ServerConstants.jsonKeyOk: true,
        ServerConstants.jsonKeyCount: statements.length,
      }),
    );
    await res.close();
  }

  Future<void> _badRequest(HttpResponse res, String message) async {
    res.statusCode = HttpStatus.badRequest;
    _ctx.setJsonHeaders(res);
    res.write(
      jsonEncode(<String, String>{ServerConstants.jsonKeyError: message}),
    );
    await res.close();
  }
}
