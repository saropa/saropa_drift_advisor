// Session handler extracted from _DriftDebugServerImpl.
// Handles collaborative debug session endpoints.

import 'dart:convert';
// ignore: avoid_platform_specific_imports — server-only HTTP handler
import 'dart:io';

// Relative import: same-package files must use relative paths, otherwise
// depend_on_referenced_packages flags the self-referential package URI.
import '../drift_debug_session.dart';

import 'server_constants.dart';
import 'server_context.dart';
import 'server_utils.dart';

/// Handles collaborative session API endpoints.
final class SessionHandler {
  /// Creates a [SessionHandler] with the given [ServerContext]
  /// and [DriftDebugSessionStore].
  SessionHandler(this._ctx, this._sessionStore);

  final ServerContext _ctx;
  final DriftDebugSessionStore _sessionStore;

  /// POST /api/session/share — create a shareable session.
  Future<void> handleSessionShare(HttpRequest request) async {
    final res = request.response;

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

      final result = _sessionStore.create(decoded);

      _ctx.setJsonHeaders(res);
      res.write(jsonEncode(result));
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }

  /// GET /api/session/{id} — retrieve a shared session by ID.
  Future<void> handleSessionGet(HttpResponse response, String sessionId) async {
    final res = response;
    final session = _sessionStore.get(sessionId);

    if (session == null) {
      res.statusCode = HttpStatus.notFound;
      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError: DriftDebugSessionStore.errorNotFound,
        }),
      );
      await res.close();

      return;
    }

    _ctx.setJsonHeaders(res);
    res.write(jsonEncode(session));
    await res.close();
  }

  /// POST /api/session/{id}/extend — extend session expiry.
  ///
  /// Resets the session's [DriftDebugSessionStore.keyExpiresAt] to
  /// `now + sessionExpiry`. Returns `{expiresAt}` on success, or 404
  /// if the session is not found or already expired.
  Future<void> handleSessionExtend(
    HttpRequest request,
    String sessionId,
  ) async {
    final res = request.response;

    try {
      // Drain the request body (may be empty for extend), with a size cap.
      final drained = await ServerUtils.readBodyBytes(
        request,
        maxBytes: ServerConstants.maxRequestBodyBytes,
      );
      if (drained == null) {
        await _ctx.sendPayloadTooLarge(res);
        return;
      }

      final newExpiresAt = _sessionStore.extend(sessionId);

      if (newExpiresAt == null) {
        res.statusCode = HttpStatus.notFound;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError: DriftDebugSessionStore.errorNotFound,
          }),
        );
        await res.close();

        return;
      }

      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{
          DriftDebugSessionStore.keyExpiresAt: newExpiresAt,
        }),
      );
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }

  /// POST /api/session/{id}/annotate — add an annotation.
  Future<void> handleSessionAnnotate(
    HttpRequest request,
    String sessionId,
  ) async {
    final res = request.response;

    try {
      final bytes = await ServerUtils.readBodyBytes(
        request,
        maxBytes: ServerConstants.maxRequestBodyBytes,
      );
      if (bytes == null) {
        await _ctx.sendPayloadTooLarge(res);
        return;
      }

      // Bug 003: reject unparseable JSON with 400 instead of silently falling
      // back to an empty map — a non-JSON body is a client error, not a valid
      // empty annotation.
      final body = ServerUtils.parseJsonMap(utf8.decode(bytes));
      if (body == null) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError: ServerConstants.errorInvalidJson,
          }),
        );
        await res.close();
        return;
      }

      final added = _sessionStore.annotate(
        sessionId,
        text: (body[DriftDebugSessionStore.keyText] as String?) ?? '',
        author:
            (body[DriftDebugSessionStore.keyAuthor] as String?) ?? 'anonymous',
      );

      if (!added) {
        res.statusCode = HttpStatus.notFound;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError: DriftDebugSessionStore.errorNotFound,
          }),
        );
        await res.close();

        return;
      }

      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, String>{DriftDebugSessionStore.keyStatus: 'added'}),
      );
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }
}
