// Shared state + instance methods extracted from
// _DriftDebugServerImpl to reduce file size.
// See drift_debug_server_io.dart for usage.
//
// Static utility methods live in server_utils.dart.
// Callback typedefs live in server_typedefs.dart.

import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'server_constants.dart';
import 'mutation_tracker.dart';
import 'server_typedefs.dart';
import 'server_types.dart';
import 'server_utils.dart';
import 'snapshot_store.dart';
import 'table_activity_tracker.dart';
import '../query_recorder.dart';

// Re-export typedefs so handlers that import
// server_context.dart still see DriftDebugQuery etc.
export 'server_typedefs.dart';

/// Shared state and instance methods for the Drift
/// Debug Server.
///
/// Holds query callbacks, auth state, CORS config,
/// snapshot, generation tracking, and query timing
/// buffer. Static utility methods are in
/// [ServerUtils].
final class ServerContext {
  /// Creates a new [ServerContext] with the given
  /// query callback and optional configuration.
  ///
  /// The [query] callback is wrapped with timing
  /// instrumentation so all queries are recorded.
  // The capture kill-switch probe closes over `this.monitoringEnabled` (a
  // MUTABLE field), which an initializer list cannot reference — the body is
  // the only place this wiring can live.
  // ignore: saropa_lints/avoid_non_empty_constructor_bodies -- body needed: kill-switch probe closes over mutable monitoringEnabled
  ServerContext({
    required DriftDebugQuery query,
    DriftDebugQueryWithBindings? queryWithBindings,
    this.corsOrigin,
    this.onLog,
    this.onError,
    this.onClassifiedError,
    this.authToken,
    this.basicAuthUser,
    this.basicAuthPassword,
    this.getDatabaseBytes,
    this.queryCompare,
    this.writeQuery,
    this.mutationTracker,
    this.queryRecorder,
    this.changeDetectionMinInterval,
    this.declaredTableNames,
    this.declaredSchema,
    this.declaredRelationships,
    this.declaredSchemaVersion,
    this.staticTables = const <String>{},
    this.snapshotStorePath,
    this.loopbackOnly = true,
    this.monitoringEnabled = true,
    this.captureCallerFrames = false,
    this.sqlStatementTimeout = ServerConstants.sqlStatementTimeout,
    TableActivityTracker? tableActivity,
  }) : tableActivity = tableActivity ?? TableActivityTracker(),
       queryRaw = query,
       _queryExec =
           queryWithBindings ??
           ((
             String sql, {
             List<Object?>? positionalArgs,
             Map<String, Object?>? namedArgs,
           }) => query(sql)) {
    // Kill-switch precedence for host-statement capture (Feature 80 phase 2):
    // a late-bound probe, not a captured bool, because monitoringEnabled
    // flips at runtime via POST /api/monitoring. With this wired, disabling
    // monitoring force-disarms capture on the next reported statement and
    // refuses any re-arm attempt.
    this.tableActivity.monitoringEnabledProbe = () => monitoringEnabled;
  }

  /// The raw (unwrapped) query callback, before timing
  /// instrumentation.
  final DriftDebugQuery queryRaw;

  /// Effective executor: either [queryWithBindings] from the constructor or a
  /// thin wrapper around [queryRaw] that ignores binding arguments.
  final DriftDebugQueryWithBindings _queryExec;

  /// Instrumented query callback that wraps [queryRaw]
  /// with timing. Each call records duration, row count,
  /// and errors in [queryTimings].
  ///
  /// Returns the query result rows from [queryRaw]
  /// after recording timing information.
  Future<List<Map<String, dynamic>>> instrumentedQuery(String sql) =>
      timedQuery(sql, isInternal: false);

  /// Like [instrumentedQuery] but forwards optional DVR binding metadata from
  /// `/api/sql` (`args` / `namedArgs`) into the recorder without changing the
  /// SQL string passed to [queryRaw].
  Future<List<Map<String, dynamic>>> instrumentedQueryWithDvrMeta(
    String sql, {
    Map<String, Object?>? dvrDeclaredParams,
    bool dvrDeclaredParamsTruncated = false,
    bool dvrHasDeclaredBindings = false,
  }) => timedQuery(
    sql,
    isInternal: false,
    dvrDeclaredParams: dvrDeclaredParams,
    dvrDeclaredParamsTruncated: dvrDeclaredParamsTruncated,
    dvrHasDeclaredBindings: dvrHasDeclaredBindings,
  );

  /// Like [instrumentedQuery] but tags the timing record as internal.
  /// Used for extension-owned diagnostic probes (change-detection
  /// COUNT(*) queries, sqlite_master lookups, etc.) so they are
  /// excluded from user-facing slow-query diagnostics.
  Future<List<Map<String, dynamic>>> internalQuery(String sql) =>
      timedQuery(sql, isInternal: true);

  /// Wall-clock cap applied to a single POST /api/sql (and /explain)
  /// execution. Defaults to [ServerConstants.sqlStatementTimeout]; exposed as a
  /// field (not read straight from the constant) so handler tests can inject a
  /// short timeout and verify the hang-recovery path without a real 30s wait.
  final Duration sqlStatementTimeout;

  /// Whether the server bound to loopback (127.0.0.1) only. Reflects the
  /// `loopbackOnly` start option so GET /api/health can advertise the bind
  /// mode: a remote client (Saropa Lints) reads it to tell "up but
  /// loopback-only" from "absent" when a LAN-IP probe is refused. Defaults to
  /// true to match the secure start default.
  final bool loopbackOnly;

  /// Value for Access-Control-Allow-Origin header; null
  /// omits the header.
  final String? corsOrigin;

  /// Optional log callback (startup banner, info
  /// messages).
  final DriftDebugOnLog? onLog;

  /// Optional error callback (unclassified).
  final DriftDebugOnError? onError;

  /// Optional classified error callback. When set, [logError] calls this
  /// instead of [onError], passing the [DriftDebugErrorKind] so the host
  /// can distinguish user-input mistakes from server bugs.
  final DriftDebugOnClassifiedError? onClassifiedError;

  /// Optional Bearer token for auth; stored in memory and
  /// compared constant-time. Null = Bearer auth disabled.
  final String? authToken;

  /// HTTP Basic auth user (dev-tunnel use only).
  final String? basicAuthUser;

  /// HTTP Basic auth password (dev-tunnel use only).
  final String? basicAuthPassword;

  /// True when [basicAuthUser]/[basicAuthPassword] hold real credentials.
  /// The `DriftDebugServer.start()` validation accepts `''`/`''` as "neither
  /// set" (matching an empty [authToken], which IS normalized to null before
  /// reaching [ServerContext]) but does not itself null out the Basic
  /// fields — so a bare `!= null` check here would report Basic as
  /// configured while [AuthHandler.isAuthenticated]'s own `isNotEmpty` guard
  /// could never succeed, locking out every request. Matching that guard
  /// here keeps the two in agreement.
  ///
  /// Deliberately asymmetric — mirrors [AuthHandler.isAuthenticated] exactly:
  /// the username must be non-empty, but the password is only required to be
  /// non-null. A configured *empty* password (`basicAuthPassword: ''` with a
  /// real username) is a legitimate, if weak, dev-tunnel configuration —
  /// `isAuthenticated` lets a request with an empty Basic password through
  /// when that is genuinely what was configured, so this getter must agree
  /// that auth is configured in that case rather than treating it as absent.
  bool get _hasBasicAuth =>
      basicAuthUser != null &&
      basicAuthUser!.isNotEmpty &&
      basicAuthPassword != null;

  /// Whether the server requires credentials (Bearer or Basic) for
  /// non-health endpoints. Single source of truth for the auth-configured
  /// check shared by the router's auth gate and the health handler's
  /// payload-reduction decision — see
  /// BUG_INFRA_AUTH_TOKEN_BLOCKS_SIBLING_SERVER_DISCOVERY.
  bool get authConfigured => authToken != null || _hasBasicAuth;

  /// `'basic'` or `'bearer'` when [authConfigured], else null. Lets a client
  /// that already knows auth is required (from [authConfigured] /
  /// `authRequired` in a response body) pick the right `Authorization`
  /// scheme without guessing or parsing `WWW-Authenticate`. Basic takes
  /// precedence when both are configured, matching [wwwAuthenticateChallenge]
  /// and [AuthHandler]'s existing precedence.
  String? get authScheme {
    if (_hasBasicAuth) return 'basic';
    if (authToken != null) return 'bearer';
    return null;
  }

  /// `{authRequired: true, authScheme: ...}` when [authConfigured], else an
  /// empty map. Single source of truth for the `authRequired`/`authScheme`
  /// pair spread into `GET /api/health` and `GET /api/` response bodies, so
  /// both endpoints stay in lockstep as this pair evolves.
  Map<String, dynamic> get authStatusFields => authConfigured
      ? <String, dynamic>{
          ServerConstants.jsonKeyAuthRequired: true,
          ServerConstants.jsonKeyAuthScheme: authScheme,
        }
      : const <String, dynamic>{};

  /// The `WWW-Authenticate` challenge for this server's configured scheme.
  /// Single source of truth for [AuthHandler.sendUnauthorized] (401s) and
  /// the reduced, unauthenticated `GET /api/health` response (200s) so both
  /// paths challenge with the same scheme instead of drifting apart. Basic
  /// is preferred when both are configured, matching [AuthHandler]'s
  /// existing precedence. Only meaningful when [authConfigured] is true.
  String get wwwAuthenticateChallenge => _hasBasicAuth
      ? 'Basic realm="${ServerConstants.realmDriftDebug}"'
      : 'Bearer realm="${ServerConstants.realmDriftDebug}"';

  /// Optional callback that returns the raw SQLite
  /// database file bytes.
  final DriftDebugGetDatabaseBytes? getDatabaseBytes;

  /// Second query callback for DB diff (main query vs
  /// [queryCompare]).
  final DriftDebugQuery? queryCompare;

  /// Optional write-query callback for import endpoint;
  /// null = import disabled (501).
  final DriftDebugWriteQuery? writeQuery;

  /// Optional mutation tracker that captures semantic mutation events
  /// triggered via the configured [writeQuery] callback.
  final MutationTracker? mutationTracker;

  /// Optional Query Replay DVR recorder for timeline playback.
  final QueryRecorder? queryRecorder;

  /// Per-table activity aggregates + recent-event ring backing
  /// GET /api/activity (Feature 80 heartbeat screen). Always present (a
  /// default instance is created when none is injected) so feed points never
  /// need a null branch. Fed only from [timedQuery] (non-internal reads), the
  /// wrapped writeQuery path, and [checkDataChange] count diffs — the tracker
  /// itself never issues queries.
  final TableActivityTracker tableActivity;

  /// Names of the tables the app's Drift schema declares
  /// (Drift `GeneratedDatabase.allTables` → `actualTableName`).
  ///
  /// Used only by the orphan physical-table check
  /// ([OrphanTableDetector.getOrphanTablesResult]): physical tables not in
  /// this set (and not internal) are flagged as orphans. Null when the host
  /// did not supply it (the callback API, or a Drift db that does not expose
  /// `allTables`) — in that case the orphan check is report-only and yields
  /// no findings, since the advisor cannot otherwise tell an orphan from a
  /// legitimate table.
  final Set<String>? declaredTableNames;

  /// Optional callback returning the code-declared Drift schema (Feature 71).
  /// When null, GET /api/schema/declared reports the feature unavailable and the
  /// web tab stays empty — same opt-in posture as [declaredTableNames].
  final DeclaredSchemaCallback? declaredSchema;

  /// Optional callback returning the host-declared relationship manifest
  /// (Feature 78): the parent→child links the app knows from its Dart code but
  /// never expresses as SQLite foreign keys. Read as authoritative ground truth
  /// by GET /api/schema/relationships and merged into the metadata fold's
  /// `foreignKeys`. When null, GET /api/schema/relationships reports
  /// `available: false` and the wizard falls back to its column-name heuristic —
  /// same opt-in posture as [declaredSchema].
  final DeclaredRelationshipsCallback? declaredRelationships;

  /// The Drift database's declared `schemaVersion` getter value, duck-typed
  /// from the host object at startup. Compared against `PRAGMA user_version`
  /// to detect incomplete or skipped migrations. Null when the host is not a
  /// Drift `GeneratedDatabase` or the getter is inaccessible.
  final int? declaredSchemaVersion;

  /// Tables the host has declared to hold static/seed/bundled content, so the
  /// numeric-outlier scan (max-vs-mean 3σ) is suppressed on them: an outlier in
  /// immutable seed data can never indicate a defect, yet recurred as info-level
  /// noise in every export. Other anomaly kinds (NULL-in-NOT-NULL, orphan FKs)
  /// still run — a constraint violation is a real bug even in seed data. Empty
  /// by default (no suppression). See
  /// plans/history/2026.07/2026.07.24/BUG_EXPORT_PERF_SECTION_FALSE_POSITIVES.md (Finding 3).
  final Set<String> staticTables;

  /// In-memory snapshots (oldest first): each holds id, createdAt, optional
  /// label, and full table data per table. Capped at [maxSnapshots] with
  /// oldest-first eviction (mirrors the extension's rolling window) so a long
  /// debugging session cannot grow memory unbounded.
  final List<Snapshot> snapshots = <Snapshot>[];

  /// Maximum retained snapshots before the oldest is evicted on a new capture.
  static const int maxSnapshots = 20;

  /// Optional file path the snapshot list is mirrored to so it survives a
  /// SERVER restart (Feature 72 Phase 4). Null (the default) keeps the prior
  /// in-memory-only behavior — nothing is read or written. Host configuration,
  /// passed to `DriftDebugServer.start`; never user/network input.
  final String? snapshotStorePath;

  /// Serializes snapshot writes so two rapid mutations cannot interleave their
  /// file writes. Each [_persistSnapshots] appends to this chain.
  Future<void> _snapshotPersistChain = Future<void>.value();

  /// Tail of the write-serialization queue used by [runExclusiveWrite].
  Future<void> _writeChain = Future<void>.value();

  /// Runs [action] only after every previously queued write has finished.
  ///
  /// WHY: all write paths share ONE host SQLite connection, but Dart's
  /// HttpServer dispatches requests concurrently. Without serialization a
  /// batch's BEGIN IMMEDIATE ... COMMIT window could be interleaved by another
  /// request's BEGIN (throws "cannot start a transaction within a transaction")
  /// whose error-path ROLLBACK then discards the first request's work, or by a
  /// stray single write that gets swept into the batch's rollback. Chaining
  /// (same pattern as [_snapshotPersistChain]) guarantees one writer at a time.
  /// Not re-entrant: [action] must not call [runExclusiveWrite] itself.
  Future<T> runExclusiveWrite<T>(Future<T> Function() action) {
    final Future<void> previous = _writeChain;
    final Future<T> result = previous.then((_) => action());
    // Keep the chain alive after a failure: a failed write must not block
    // later writers, and its error is delivered to its own caller via [result].
    _writeChain = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Completes when all snapshot writes queued so far have finished. Lets a host
  /// await a durable on-disk state before shutting the process down, and gives
  /// tests a deterministic point to read the persisted file. Resolves
  /// immediately when persistence is disabled (the chain stays settled).
  Future<void> get snapshotPersistenceSettled => _snapshotPersistChain;

  /// Loads any persisted snapshots into [snapshots] at startup. No-op when no
  /// store path is configured. Honors [maxSnapshots] (keeps the newest) so a
  /// store written by an older, higher cap can't exceed the current limit.
  Future<void> loadPersistedSnapshots() async {
    final String? path = snapshotStorePath;
    if (path == null) return;
    final List<Snapshot> loaded = await SnapshotStore.load(
      path,
      onError: logError,
    );
    if (loaded.isEmpty) return;
    snapshots
      ..clear()
      ..addAll(
        loaded.length > maxSnapshots
            ? loaded.sublist(loaded.length - maxSnapshots)
            : loaded,
      );
  }

  /// Mirrors the current [snapshots] list to disk when a store path is set.
  /// Best-effort and non-blocking: chained so writes don't overlap, with every
  /// failure routed to [logError] rather than thrown (a disk problem must never
  /// break a capture/delete/rename). No-op when persistence is off.
  void _persistSnapshots() {
    final String? path = snapshotStorePath;
    if (path == null) return;
    // Snapshot the list now so a later mutation can't change what this write
    // serializes mid-flight.
    final List<Snapshot> current = List<Snapshot>.of(snapshots);
    _snapshotPersistChain = _snapshotPersistChain.then(
      (_) => SnapshotStore.save(path, current, onError: logError),
    );
  }

  /// The most recently captured snapshot, or null when none exist. Preserves
  /// the pre-multi-snapshot "current snapshot" semantics for GET /api/snapshot
  /// and the default (no-param) compare.
  Snapshot? get latestSnapshot => snapshots.isEmpty ? null : snapshots.last;

  /// Appends [snap], evicting the oldest when over [maxSnapshots].
  void addSnapshot(Snapshot snap) {
    snapshots.add(snap);
    while (snapshots.length > maxSnapshots) {
      snapshots.removeAt(0);
    }
    _persistSnapshots();
  }

  /// Returns the stored snapshot with [id], or null.
  Snapshot? snapshotById(String id) {
    for (final s in snapshots) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Removes the snapshot with [id]. Returns true when one was removed.
  bool removeSnapshot(String id) {
    final before = snapshots.length;
    snapshots.removeWhere((s) => s.id == id);
    final removed = snapshots.length != before;
    if (removed) _persistSnapshots();
    return removed;
  }

  /// Replaces the snapshot with [id] with [updated] (used for label rename).
  /// No-op when no snapshot matches [id].
  void replaceSnapshot(String id, Snapshot updated) {
    // Needs index for in-place list mutation via snapshots[i] = updated.
    // ignore: saropa_lints/prefer_asmap_over_indexed_iteration -- in-place list mutation
    for (var i = 0; i < snapshots.length; i++) {
      if (snapshots[i].id == id) {
        snapshots[i] = updated;
        _persistSnapshots();
        return;
      }
    }
  }

  /// Clears all stored snapshots.
  void clearSnapshots() {
    snapshots.clear();
    _persistSnapshots();
  }

  /// Monotonically incremented when table row counts
  /// change; used for live refresh and long-poll.
  int generation = 0;

  /// Fingerprint "table1:count1,table2:count2,..." to
  /// detect changes without storing full data.
  String? lastDataSignature;

  /// Guard to prevent concurrent change-check runs.
  bool isChangeCheckInProgress = false;

  /// Whether automatic change detection (generation
  /// bumping) is active. When false, [checkDataChange]
  /// is a no-op and no COUNT queries are issued,
  /// eliminating console spam from logStatements.
  /// Toggle at runtime via
  /// DriftDebugServer.setChangeDetection() or the
  /// POST /api/change-detection endpoint. Mutated only through
  /// [setChangeDetection] so the toggle has a single owner.
  bool changeDetectionEnabled = true;

  /// Global monitoring & logging kill switch. When false the server is
  /// deliberately dormant: [timedQuery] stops recording timings and DVR
  /// entries, [checkDataChange] issues no sweeps, and the router answers
  /// every data-inspection endpoint with a structured 403
  /// ([ServerConstants.errorMonitoringDisabled]) while /api/health and
  /// /api/monitoring stay live. Distinct from [changeDetectionEnabled]
  /// (a narrower log-spam toggle): the kill switch guarantees ZERO
  /// tracking overhead for privacy/performance-sensitive sessions.
  /// Seeded from the `monitoringEnabled` start parameter; mutated only
  /// through [setMonitoring] so the toggle has a single owner.
  bool monitoringEnabled;

  /// Optional hook invoked after [setMonitoring] flips the flag. The server
  /// impl assigns this to rewrite the discovery manifest so external tools
  /// see the current `monitoring: enabled|disabled` state without a restart.
  /// Best-effort: the callback itself must never throw into the toggle path.
  void Function(bool enabled)? onMonitoringChanged;

  /// Enables or disables all monitoring & logging at runtime. The single
  /// mutation point for [monitoringEnabled]; the public
  /// DriftDebugServer.setMonitoringEnabled() and the POST /api/monitoring
  /// endpoint both route through here. Fires [onMonitoringChanged] inside a
  /// guard so a manifest-rewrite failure cannot break the toggle itself.
  void setMonitoring(bool enabled) {
    monitoringEnabled = enabled;
    // Eager force-disarm of host-statement capture (Feature 80 phase 2). The
    // tracker's own probe check would disarm lazily on the NEXT reported
    // statement, but a kill/resume cycle with zero statements in between
    // would then let an armed capture silently survive the kill switch.
    // Disarming here makes "disabling monitoring force-disarms capture"
    // deterministic; monitoring toggles are rare, never a hot path.
    if (!enabled) {
      tableActivity.disarmCapture();
    }
    try {
      onMonitoringChanged?.call(enabled);
    } on Object catch (error, stack) {
      logError(error, stack);
    }
  }

  /// Cached table names from sqlite_master. Populated
  /// on first [checkDataChange] call; cleared by
  /// [invalidateTableNameCache].
  List<String>? _cachedTableNames;

  /// Cached row counts per table from the last
  /// [checkDataChange] run. Populated by
  /// [_buildDataSignature]; null before the first
  /// change-detection cycle completes. Cleared by
  /// [invalidateTableNameCache].
  Map<String, int>? _cachedTableCounts;

  /// Minimum interval between running the actual DB check (UNION ALL).
  /// When null, no throttling (every [checkDataChange] call runs the query).
  /// When set (e.g. [ServerConstants.changeDetectionMinInterval]), skips
  /// the query if the last check was more recent, reducing log spam.
  final Duration? changeDetectionMinInterval;

  /// UTC time of the last [checkDataChange] run that executed the
  /// row-count query. Used for throttling when [changeDetectionMinInterval]
  /// is non-null.
  DateTime? _lastChangeCheck;

  /// Returns the cached table names list, or null if
  /// not yet populated by [checkDataChange]. Allows
  /// handlers to validate table names without
  /// re-querying sqlite_master on every request.
  List<String>? get cachedTableNames => _cachedTableNames;

  /// Returns the most recent row counts from
  /// [checkDataChange], or null if no change-detection
  /// cycle has completed yet. Keyed by table name,
  /// values are row counts. Callers should fall back
  /// to a fresh query when this returns null.
  Map<String, int>? get cachedTableCounts => _cachedTableCounts;

  /// Clears the cached table name list and row counts
  /// so the next [checkDataChange] call re-queries
  /// sqlite_master. Call after operations that may
  /// change the schema (e.g., data import).
  void invalidateTableNameCache() {
    _cachedTableNames = null;
    _cachedTableCounts = null;
  }

  /// Enables or disables automatic change detection at runtime.
  /// The single mutation point for [changeDetectionEnabled]; the VM-service
  /// and HTTP toggles route through [Router] into here.
  void setChangeDetection(bool enabled) {
    changeDetectionEnabled = enabled;
  }

  /// UTC timestamp of the last request bearing a
  /// VS Code extension client header.
  DateTime? _lastExtensionSeen;

  /// Records that the VS Code extension sent a request.
  void markExtensionSeen() {
    _lastExtensionSeen = DateTime.now().toUtc();
  }

  /// Whether the extension has been seen within
  /// [ServerConstants.longPollTimeout].
  bool get isExtensionConnected {
    final last = _lastExtensionSeen;
    if (last == null) {
      return false;
    }
    return DateTime.now().toUtc().difference(last).inSeconds <
        ServerConstants.longPollTimeout.inSeconds;
  }

  /// Ring buffer of recent query timings for the
  /// performance monitor.
  ///
  /// A [ListQueue] (not a List) so eviction via `removeFirst()` is O(1);
  /// `List.removeAt(0)` shifted all [ServerConstants.maxQueryTimings] entries
  /// on every insert past the cap, on the per-query hot path.
  final ListQueue<QueryTiming> queryTimings = ListQueue<QueryTiming>();

  /// Opt-in caller attribution. False by default: capturing and parsing a
  /// stack trace per query is a CPU cost that profiles as the host app's, and
  /// the result is almost always null for server-originated queries.
  final bool captureCallerFrames;

  /// Max stack frames inspected when [captureCallerFrames] is on, bounding
  /// the regex work instead of sweeping the whole trace string.
  static const int _maxCallerFramesScanned = 10;

  // -------------------------------------------------
  // Instance methods (depend on state fields)
  // -------------------------------------------------

  /// Logs an info message via the [onLog] callback
  /// (if set).
  void log(String message) {
    final callback = onLog;

    if (callback != null) callback(message);
  }

  /// Logs an error via dart:developer and the error callback (if set).
  ///
  /// [kind] defaults to [DriftDebugErrorKind.server]. When
  /// [onClassifiedError] is set it receives the classification; otherwise
  /// the legacy [onError] callback fires without it.
  void logError(
    Object error,
    StackTrace stack, {
    DriftDebugErrorKind kind = DriftDebugErrorKind.server,
  }) {
    developer.log(
      error.toString(),
      name: 'DriftDebugServer',
      error: error,
      stackTrace: stack,
    );

    final classified = onClassifiedError;
    if (classified != null) {
      classified(error, stack, kind);
      return;
    }

    final callback = onError;
    if (callback != null) callback(error, stack);
  }

  /// Wraps a query call with timing instrumentation.
  ///
  /// Captures the caller's source location from the stack
  /// trace so runtime diagnostics can be pinned to the
  /// call site instead of the table definition file.
  ///
  /// Returns the query result rows after recording
  /// duration, row count, and any errors.
  Future<List<Map<String, dynamic>>> timedQuery(
    String sql, {
    bool isInternal = false,
    Map<String, Object?>? dvrDeclaredParams,
    bool dvrDeclaredParamsTruncated = false,
    bool dvrHasDeclaredBindings = false,
  }) async {
    // Declared execution bindings must be extracted BEFORE the kill-switch
    // branch below: a parameterized query executed while killed still needs
    // its positional/named args forwarded, or it runs with unbound
    // parameters (a hard failure or wrong results). Only the CAPTURE is
    // suppressed by the kill switch, never the execution semantics.
    List<Object?>? execPos;
    Map<String, Object?>? execNamed;
    if (dvrHasDeclaredBindings && dvrDeclaredParams != null) {
      final p = dvrDeclaredParams['positional'];
      if (p is List<dynamic>) {
        execPos = List<Object?>.from(p);
      }
      final n = dvrDeclaredParams['named'];
      if (n is Map) {
        execNamed = <String, Object?>{};
        for (final e in n.entries) {
          execNamed[e.key.toString()] = e.value as Object?;
        }
      }
    }

    // Kill switch: execute without ANY capture. No stack parse, no timing
    // record, no DVR entry — "disabled" must mean zero tracking overhead
    // and zero retained SQL, not just hidden results.
    if (!monitoringEnabled) {
      // return await preserves the async stack trace (prefer_return_await).
      return await _queryExec(
        sql,
        positionalArgs: execPos,
        namedArgs: execNamed,
      );
    }

    // Capture the stack before awaiting so we get the
    // actual call site, not the async continuation.
    // Gated by [captureCallerFrames] (default off): the capture + parse cost
    // was paid on every query for a value that is normally null.
    final caller = captureCallerFrames
        ? _parseCallerFrame(StackTrace.current)
        : null;

    final stopwatch = Stopwatch()..start();

    try {
      final result = await _queryExec(
        sql,
        positionalArgs: execPos,
        namedArgs: execNamed,
      );

      stopwatch.stop();
      recordTiming(
        sql: sql,
        durationMs: stopwatch.elapsedMilliseconds,
        rowCount: result.length,
        callerFile: caller?.$1,
        callerLine: caller?.$2,
        isInternal: isInternal,
      );

      // Record query playback metadata for DVR timelines (skip internal probes).
      if (!isInternal) {
        queryRecorder?.recordRead(
          sql: sql,
          startedAtUtc: DateTime.now().toUtc().subtract(stopwatch.elapsed),
          elapsed: stopwatch.elapsed,
          resultRowCount: result.length,
          declaredParams: dvrDeclaredParams,
          declaredParamsTruncated: dvrDeclaredParamsTruncated,
          hasDeclaredBindings: dvrHasDeclaredBindings,
        );

        // Feature 80: light the heartbeat board for advisor-driven reads.
        // MUST stay inside the !isInternal branch — internal probes (the
        // change-detection COUNT sweep, extension diagnostics, the heartbeat
        // screen's own polling) would otherwise make the board glow from
        // watching itself, the load-bearing exclusion of the whole feature.
        // Extraction is best-effort: unattributable SQL records nothing.
        for (final table in TableActivityTracker.extractTableNames(sql)) {
          tableActivity.recordRead(table);
        }
      }

      return result;
    } on Object catch (error) {
      stopwatch.stop();
      recordTiming(
        sql: sql,
        durationMs: stopwatch.elapsedMilliseconds,
        rowCount: 0,
        error: error.toString(),
        callerFile: caller?.$1,
        callerLine: caller?.$2,
        isInternal: isInternal,
      );
      rethrow;
    }
  }

  /// Parses the first _user-code_ frame from a [StackTrace],
  /// skipping frames inside this package's server directory
  /// and Dart/Flutter framework internals.
  ///
  /// Returns `(filePath, lineNumber)` or null when no
  /// usable frame is found. This is expected when all
  /// queries originate from the server's own handlers
  /// (router, cell-update, import, etc.) — in that case
  /// the diagnostic falls back to the table definition.
  ///
  /// The infrastructure is in place so that when user code
  /// queries flow through [recordTiming] (e.g. via a custom
  /// executor wrapper), the correct call site is captured.
  static (String, int)? _parseCallerFrame(StackTrace stack) {
    // Dart VM format: "#N  FunctionName (package:foo/bar.dart:42:10)"
    // or:             "#N  FunctionName (file:///path/bar.dart:42:10)"
    // Function-name part is `.+?` (not `\S+`): VM names such as
    // `main.<anonymous closure>` contain a space and never matched before,
    // silently dropping those frames.
    final framePattern = RegExp(r'#\d+\s+.+?\s+\((.+?):(\d+):\d+\)');

    // Only the first few lines are scanned: the user frame (if any) is near
    // the top, and stringifying + regexing the whole trace was the cost.
    final lines = stack.toString().split('\n');
    final head = lines
        .take(_maxCallerFramesScanned)
        .join('\n');

    for (final match in framePattern.allMatches(head)) {
      // Defensive `?? ''` over `!`: the regex's capture groups are
      // guaranteed non-null on a successful match today, but a future
      // pattern edit could silently turn these sites into crash points.
      // An empty string falls through the skip filters below and is
      // rejected by `int.tryParse`, so the fallback is safe.
      final file = match.group(1) ?? '';
      if (file.isEmpty) continue;

      // Skip this package's own server files — these are
      // internal handler frames (router, cell-update, etc.)
      // that the end user did not write and cannot edit.
      if (file.contains('saropa_drift_advisor/src/server/')) {
        continue;
      }

      // Skip Dart SDK and Flutter framework internals.
      if (file.startsWith('dart:') || file.startsWith('package:flutter/')) {
        continue;
      }

      final line = int.tryParse(match.group(2) ?? '');
      if (line == null) continue;

      return (file, line);
    }

    return null;
  }

  /// Appends a timing entry; evicts oldest when buffer
  /// exceeds [ServerConstants.maxQueryTimings].
  void recordTiming({
    required String sql,
    required int durationMs,
    required int rowCount,
    String? error,
    String? callerFile,
    int? callerLine,
    bool isInternal = false,
    bool appReported = false,
  }) {
    queryTimings.add(
      QueryTiming(
        sql: sql,
        durationMs: durationMs,
        rowCount: rowCount,
        error: error,
        callerFile: callerFile,
        callerLine: callerLine,
        isInternal: isInternal,
        appReported: appReported,
        at: DateTime.now().toUtc(),
      ),
    );

    if (queryTimings.length > ServerConstants.maxQueryTimings) {
      // O(1) eviction; see [queryTimings].
      queryTimings.removeFirst();
    }
  }

  /// Records a timing the HOST APPLICATION measured for one of its own Drift
  /// queries (Feature 61), so `performance.totalQueries` and the exported
  /// report finally reflect real app traffic instead of only advisor-issued
  /// queries. The app wires a Drift `QueryInterceptor` that times each query
  /// and calls [DriftDebugServer.reportAppQuery], which routes here.
  ///
  /// The timing is tagged `appReported` (→ `source: "app"`) and, unlike the
  /// server's own [timedQuery] path, NO stack frame is parsed — the interceptor
  /// runs inside Drift, not at the app's call site, so a frame would be
  /// meaningless and per-query `StackTrace.current` capture is a cost we refuse.
  ///
  /// [isWrite] feeds the table-activity board (reads glow, writes count toward
  /// the static-table candidate ranking in [AnomalyDetector]), making that
  /// ranking reliable now that the app's own writes are observable.
  ///
  /// Honors the kill switch: while monitoring is disabled nothing is recorded.
  void recordAppTiming({
    required String sql,
    required int durationMs,
    required int rowCount,
    bool isWrite = false,
    String? error,
  }) {
    if (!monitoringEnabled) {
      return;
    }
    recordTiming(
      sql: sql,
      durationMs: durationMs,
      rowCount: rowCount,
      error: error,
      appReported: true,
    );
    // Attribute the query to its tables so app writes light the heartbeat board
    // and drive the static-table candidate ranking. Best-effort: unattributable
    // SQL records nothing.
    for (final table in TableActivityTracker.extractTableNames(sql)) {
      if (isWrite) {
        tableActivity.recordWrite(table);
      } else {
        tableActivity.recordRead(table);
      }
    }
  }

  /// Sets Access-Control-Allow-Origin when a CORS
  /// origin was provided at start.
  void setCors(HttpResponse response) {
    final origin = corsOrigin;

    if (origin != null) {
      response.headers.set('Access-Control-Allow-Origin', origin);
      // Vary: Origin so an intermediary cache cannot serve one origin's
      // allowed response to a different origin.
      response.headers.set('Vary', 'Origin');
    }
  }

  /// Writes the CORS preflight headers (adds Allow-Methods/Headers/Max-Age
  /// on top of [setCors]). No-op when no corsOrigin is configured, which
  /// preserves the secure default of no CORS at all.
  void setPreflightHeaders(HttpResponse response) {
    if (corsOrigin == null) return;
    setCors(response);
    response.headers.set(
      'Access-Control-Allow-Methods',
      ServerConstants.corsAllowMethods,
    );
    response.headers.set(
      'Access-Control-Allow-Headers',
      ServerConstants.corsAllowHeaders,
    );
    response.headers.set(
      'Access-Control-Max-Age',
      ServerConstants.corsMaxAgeSeconds,
    );
  }

  /// Sets Content-Type to JSON and CORS. Used by all
  /// JSON API responses.
  void setJsonHeaders(HttpResponse response) {
    response.headers.contentType = ContentType.json;
    setCors(response);
  }

  /// Writes [body] as JSON, sets headers + optional [statusCode], and closes —
  /// guaranteeing a well-formed response even when [body] holds a value
  /// `jsonEncode` cannot encode directly.
  ///
  /// Encoding goes through [ServerUtils.jsonEncodeFallback] so a stray
  /// `DateTime` (or other non-primitive) in a query result can never make the
  /// encode throw after headers were committed — the failure mode that produced
  /// the "empty 200, no rows, no error" body reported by an external agent. The
  /// final `close()` is guarded because the socket can race away after headers
  /// are sent (client aborted the read); that is logged, not rethrown, so one
  /// hung/aborted client cannot escalate into an unhandled error.
  Future<void> writeJsonResponse(
    HttpResponse response,
    Object body, {
    int? statusCode,
  }) async {
    if (statusCode != null) {
      response.statusCode = statusCode;
    }
    setJsonHeaders(response);
    response.write(
      jsonEncode(body, toEncodable: ServerUtils.jsonEncodeFallback),
    );
    try {
      await response.close();
    } on Object catch (error, stack) {
      logError(error, stack);
    }
  }

  /// Sends a 500 JSON error response and closes the
  /// response.
  Future<void> sendErrorResponse(HttpResponse response, Object error) async {
    response.statusCode = HttpStatus.internalServerError;
    response.headers.contentType = ContentType.json;
    setCors(response);
    response.write(
      jsonEncode(<String, String>{
        ServerConstants.jsonKeyError: error.toString(),
      }),
    );
    await response.close();
  }

  /// Sends HTTP 413 (Payload Too Large) when a request body exceeds
  /// [ServerConstants.maxRequestBodyBytes]. Pairs with
  /// [ServerUtils.readBodyBytes], which returns null on overflow (audit H3).
  Future<void> sendPayloadTooLarge(HttpResponse response) async {
    response.statusCode = HttpStatus.requestEntityTooLarge;
    setJsonHeaders(response);
    response.write(
      jsonEncode(<String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorPayloadTooLarge,
      }),
    );
    await response.close();
  }

  /// Sends HTTP 415 (Unsupported Media Type) when a POST request's declared
  /// Content-Type mime type is not `application/json`. Pairs with
  /// [ServerUtils.hasJsonContentType], which each mutating JSON-body
  /// endpoint's router branch now checks before dispatching to its handler
  /// (bug 003) — a cross-origin `enctype="text/plain"` form POST is
  /// CORS-safelisted (no preflight) and can otherwise produce a body that
  /// decodes as valid JSON.
  Future<void> sendUnsupportedMediaType(HttpResponse response) async {
    response.statusCode = HttpStatus.unsupportedMediaType;
    setJsonHeaders(response);
    response.write(
      jsonEncode(<String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorUnsupportedMediaType,
      }),
    );
    await response.close();
  }

  /// Sets Content-Disposition (attachment) and
  /// Content-Type headers for file downloads.
  void setAttachmentHeaders(HttpResponse response, String filename) {
    response.headers.contentType = ContentType(
      ServerConstants.contentTypeTextPlain,
      'plain',
      charset: ServerConstants.charsetUtf8,
    );
    response.headers.set(
      ServerConstants.headerContentDisposition,
      'attachment; filename="$filename"',
    );
    setCors(response);
  }

  /// Runs a lightweight fingerprint of table row
  /// counts; bumps [generation] when it changes.
  ///
  /// When [changeDetectionEnabled] is false, returns
  /// immediately without issuing any queries.
  ///
  /// When [changeDetectionMinInterval] is set, skips the DB check if the last
  /// successful run was within that interval (reduces "Drift: Sent SELECT"
  /// log spam when the extension or web UI long-polls every 300ms).
  ///
  /// Uses cached table names and a single UNION ALL
  /// query to fetch all row counts in one round-trip,
  /// minimizing console spam when logStatements is
  /// enabled on the user's Drift database.
  Future<void> checkDataChange() async {
    // Kill switch: no background sweeps of any kind while monitoring is
    // disabled — abort before the sqlite_master lookup or the UNION ALL
    // COUNT query is even built (zero query traffic, zero allocation).
    if (!monitoringEnabled) {
      return;
    }

    // Skip entirely when change detection is off.
    if (!changeDetectionEnabled) {
      return;
    }

    if (isChangeCheckInProgress) {
      return;
    }

    // Throttle: skip the DB check if we ran one recently (reduces
    // "Drift: Sent SELECT" log spam when long-polling every 300ms).
    final minInterval = changeDetectionMinInterval;
    if (minInterval != null && minInterval.inMilliseconds > 0) {
      final now = DateTime.now().toUtc();
      final last = _lastChangeCheck;
      if (last != null && now.difference(last) < minInterval) {
        return;
      }
    }

    isChangeCheckInProgress = true;
    try {
      // Use cached table names if available; otherwise
      // query sqlite_master and cache the result.
      final tables =
          _cachedTableNames ?? await ServerUtils.getTableNames(internalQuery);

      // Cache for subsequent calls. Cleared by
      // invalidateTableNameCache() (e.g., after import).
      _cachedTableNames = tables;

      if (tables.isEmpty) {
        // No user tables to fingerprint.
        return;
      }

      // Build a single UNION ALL query to fetch all
      // table row counts in one round-trip instead of
      // N individual SELECT COUNT(*) queries.
      final signature = await _buildDataSignature(tables);

      if (lastDataSignature != null && lastDataSignature != signature) {
        generation++;
      }
      lastDataSignature = signature;

      // Record time so throttling can skip the next run if too soon.
      _lastChangeCheck = DateTime.now().toUtc();
    } on Object catch (error, stack) {
      logError(error, stack);
    } finally {
      isChangeCheckInProgress = false;
    }
  }

  /// Builds a fingerprint string
  /// "table1:count1,table2:count2,..." using a single
  /// UNION ALL query instead of N individual queries.
  ///
  /// Each SELECT returns the table name as a string
  /// literal and its COUNT(*). Single quotes in table
  /// names are escaped for the string literal; double
  /// quotes are escaped in the identifier context.
  Future<String> _buildDataSignature(List<String> tables) async {
    // Build UNION ALL: each arm returns the table name
    // as a literal string and its row count.
    // Example output:
    //   SELECT 'users' AS t, COUNT(*) AS c FROM "users"
    //   UNION ALL
    //   SELECT 'items' AS t, COUNT(*) AS c FROM "items"
    final parts = tables.map((t) {
      // Escape single quotes for the string literal
      // and double quotes for the identifier, so table
      // names containing either character produce valid SQL.
      final literal = t.replaceAll("'", "''");

      return "SELECT '$literal' AS t, COUNT(*) AS c "
          'FROM ${ServerUtils.quoteIdent(t)}';
    });
    final sql = parts.join(' UNION ALL ');

    final rows = ServerUtils.normalizeRows(await internalQuery(sql));

    // Map the result rows into a lookup by table name.
    final counts = <String, int>{};

    for (final row in rows) {
      final name = row['t'] as String? ?? '';
      final count = row[ServerConstants.jsonKeyCountColumn];

      counts[name] = count is int ? count : (count is num ? count.toInt() : 0);
    }

    // Feature 80: host-app writes are invisible to the server in phase 1, so
    // a moved row count between change-detection sweeps is the only signal.
    // Diff the previous cycle's counts against the new ones — zero extra
    // queries, the sweep above already ran. The first cycle (previous null)
    // is baseline-only, or every table would light up on startup. A table
    // that appears or disappears counts as changed (null != count). Kill
    // switch needs no check here: checkDataChange returns before the sweep
    // when monitoring is disabled, so this code never runs killed.
    final previousCounts = _cachedTableCounts;
    if (previousCounts != null) {
      for (final name in <String>{...previousCounts.keys, ...counts.keys}) {
        if (previousCounts[name] != counts[name]) {
          tableActivity.recordHostChange(name);
        }
      }
    }

    // Store the parsed counts so handlers can reuse
    // them (e.g., in the /api/tables response) without
    // re-running the UNION ALL query. Refreshed every
    // checkDataChange cycle.
    _cachedTableCounts = counts;

    // Build signature in sorted table order (tables
    // list is already sorted from getTableNames).
    return tables.map((t) => '$t:${counts[t] ?? 0}').join(',');
  }

  /// Validates that [tableName] exists in the
  /// allow-list (from sqlite_master). Sends 400 and
  /// returns false if unknown; otherwise returns true.
  ///
  /// Uses [_cachedTableNames] when available to avoid
  /// a redundant sqlite_master round-trip on every
  /// single-table endpoint call. Falls back to a fresh
  /// query when the cache is not yet populated.
  Future<bool> requireKnownTable({
    required HttpResponse response,
    required DriftDebugQuery queryFn,
    required String tableName,
  }) async {
    // Use cached table names (populated by
    // checkDataChange) to avoid an extra sqlite_master
    // query on every single-table endpoint call.
    final List<String> allowed =
        _cachedTableNames ?? await ServerUtils.getTableNames(queryFn);

    if (!allowed.contains(tableName)) {
      response.statusCode = HttpStatus.badRequest;
      setJsonHeaders(response);
      response.write(
        jsonEncode(<String, String>{
          ServerConstants.jsonKeyError:
              '${ServerConstants.errorUnknownTablePrefix}$tableName',
        }),
      );
      await response.close();

      return false;
    }

    return true;
  }

  @override
  String toString() => 'ServerContext(generation: $generation)';
}
