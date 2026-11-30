// Stub implementation when dart:io is not available (e.g. web). The conditional export in
// drift_debug_server.dart selects this file on web and drift_debug_server_io.dart on VM.
// Typedefs are imported from the shared server_typedefs.dart file.

export 'server/server_typedefs.dart';

import 'server/server_types.dart';
import 'server/server_typedefs.dart';

/// Unsupported-error message when VM (dart:io) is not available.
const String _kUnsupportedMessage =
    'Drift debug server requires dart:io (VM). Not available on web.';

/// Debug-only HTTP server (stub when dart:io unavailable).
///
/// All methods throw or return placeholder values. Use the VM build
/// (drift_debug_server_io.dart) for real functionality.
///
/// On web, do not pass sensitive data (e.g. auth tokens) to [start]—parameters
/// are ignored and [start] only throws; no server is started.
mixin DriftDebugServer {
  /// Stub: always throws [UnsupportedError].
  ///
  /// Throws [UnsupportedError] because dart:io is not available on web.
  static Future<void> start({
    required Future<List<Map<String, dynamic>>> Function(String sql) query,
    Future<List<Map<String, dynamic>>> Function(
      String sql, {
      List<Object?>? positionalArgs,
      Map<String, Object?>? namedArgs,
    })?
    queryWithBindings,
    bool enabled = true,
    int port = 8642,
    bool loopbackOnly = true,
    String? corsOrigin,
    String? authToken,
    String? basicAuthUser,
    String? basicAuthPassword,
    Future<List<int>> Function()? getDatabaseBytes,
    Future<List<Map<String, dynamic>>> Function(String sql)? queryCompare,
    Future<void> Function(String sql)? writeQuery,
    Future<void> Function(
      String sql, {
      List<Object?>? positionalArgs,
      Map<String, Object?>? namedArgs,
    })?
    writeQueryWithBindings,
    void Function(String message)? onLog,
    void Function(Object error, StackTrace stack)? onError,
    void Function(Object error, StackTrace stack, DriftDebugErrorKind kind)?
    onClassifiedError,
    Duration? sessionDuration,
    int? maxRequestsPerSecond,
    Set<String>? declaredTableNames,
    DeclaredSchemaCallback? declaredSchema,
    DeclaredRelationshipsCallback? declaredRelationships,
    int? declaredSchemaVersion,
    List<String> staticTables = const <String>[],
    String? snapshotStorePath,
    String? discoveryDirectory,
    bool monitoringEnabled = true,
    bool captureCallerFrames = false,
  }) {
    throw UnsupportedError(_kUnsupportedMessage);
  }

  /// Stub: always returns null (server not running).
  static int? get port => null;

  /// Stub: always returns null (server not available
  /// on web).
  static bool? get changeDetectionEnabled => null;

  /// Stub: no-op (server not available on web).
  static void setChangeDetection(bool enabled) {}

  /// Stub: always returns null (server not available on web).
  static bool? get monitoringEnabled => null;

  /// Stub: no-op (server not available on web).
  static void setMonitoringEnabled(bool enabled) {}

  /// Stub: silent no-op — deliberately NOT a throw. This is a hot per-query
  /// hook the host may wire into drift's `logStatements`/`QueryInterceptor`
  /// unconditionally; throwing here would crash every query of a web build
  /// that shares that wiring, when the correct web behavior is simply
  /// "no capture" (the server never runs on web anyway).
  static void reportActivity(String sql) {}

  /// Stub: no-op. Same rationale as [reportActivity] — the app wires this into
  /// a per-query hook and calls it unconditionally; the server never runs on
  /// web, so the correct behavior is "no capture", not a throw.
  static void reportAppQuery({
    required String sql,
    required int durationMs,
    required int rowCount,
    bool isWrite = false,
    String? error,
  }) {}

  /// Stub: no-op.
  static Future<void> stop() => Future<void>.value();
}
