// Request router extracted from _DriftDebugServerImpl._onRequest.
// Dispatches HTTP requests to the appropriate handler.
//
// Route matching is grouped by domain — each _route*
// method handles one handler's endpoints and returns
// true when matched. See onRequest() for dispatch order.

// All path == comparisons in this file match HTTP API route strings
// (case-sensitive per RFC 3986), not filesystem paths.
// ignore_for_file: avoid_case_sensitive_path_comparison

import 'dart:convert';
import 'dart:io';

// Relative import: this file is inside saropa_drift_advisor, so a
// self-referential package URI trips depend_on_referenced_packages.
import '../drift_debug_session.dart';

import 'analytics_handler.dart';
import 'auth_handler.dart';
import 'cell_update_handler.dart';
import 'edits_batch_handler.dart';
import 'compare_handler.dart';
import 'dvr_handler.dart';
import 'generation_handler.dart';
import 'import_handler.dart';
import 'index_batch_handler.dart';
import 'mutation_handler.dart';
import 'performance_handler.dart';
import 'rate_limiter.dart';
import 'report_handler.dart';
import 'schema_handler.dart';
import 'server_constants.dart';
import 'server_context.dart';
import 'server_utils.dart';
import 'session_handler.dart';
import 'snapshot_handler.dart';
import 'sql_handler.dart';
import 'table_handler.dart';

import '../query_recorder.dart';

/// Routes incoming HTTP requests to the appropriate handler.
final class Router {
  /// Creates a [Router] with the given [ServerContext] and
  /// [DriftDebugSessionStore].
  ///
  /// When [maxRequestsPerSecond] is non-null, per-IP rate limiting
  /// is enabled: requests exceeding the limit receive HTTP 429.
  /// The `/api/generation` (long-poll) and `/api/health` endpoints
  /// are exempt from rate limiting.
  Router(
    ServerContext ctx,
    DriftDebugSessionStore sessionStore, {
    int? maxRequestsPerSecond,
  }) : _ctx = ctx,
       _rateLimiter = maxRequestsPerSecond != null
           ? RateLimiter(maxRequestsPerSecond, ctx)
           : null,
       _auth = AuthHandler(ctx),
       _generation = GenerationHandler(ctx),
       _table = TableHandler(ctx),
       _sql = SqlHandler(ctx),
       _schema = SchemaHandler(ctx),
       _snapshot = SnapshotHandler(ctx),
       _compare = CompareHandler(ctx),
       _analytics = AnalyticsHandler(ctx),
       _report = ReportHandler(ctx, AnalyticsHandler(ctx)),
       _performance = PerformanceHandler(ctx),
       _session = SessionHandler(ctx, sessionStore),
       _import = ImportHandler(ctx),
       _cellUpdate = CellUpdateHandler(ctx),
       _editsBatch = EditsBatchHandler(ctx),
       _indexBatch = IndexBatchHandler(ctx),
       _mutations = MutationHandler(ctx),
       _dvr = DvrHandler(ctx, Router._queryRecorderOrThrow(ctx));

  final ServerContext _ctx;

  /// Per-IP rate limiter; null when rate limiting is disabled.
  final RateLimiter? _rateLimiter;

  final AuthHandler _auth;
  final GenerationHandler _generation;
  final TableHandler _table;
  final SqlHandler _sql;
  final SchemaHandler _schema;
  final SnapshotHandler _snapshot;
  final CompareHandler _compare;
  final AnalyticsHandler _analytics;
  final ReportHandler _report;
  final PerformanceHandler _performance;
  final SessionHandler _session;
  final ImportHandler _import;
  final CellUpdateHandler _cellUpdate;
  final EditsBatchHandler _editsBatch;
  final IndexBatchHandler _indexBatch;
  final MutationHandler _mutations;
  final DvrHandler _dvr;

  /// [ServerContext.queryRecorder] must be non-null: DVR HTTP routes read
  /// from the in-memory ring buffer. Production [DriftDebugServer] always
  /// supplies a [QueryRecorder]; tests that build a bare [Router] must set it.
  static QueryRecorder _queryRecorderOrThrow(ServerContext ctx) {
    final recorder = ctx.queryRecorder;
    if (recorder == null) {
      throw StateError(
        'Router requires ServerContext.queryRecorder (null — DVR cannot run).',
      );
    }
    return recorder;
  }

  /// Serving entry point: a crash-proof wrapper around [_dispatch].
  ///
  /// Every incoming connection is handled here. The whole dispatch — including
  /// the pre-dispatch auth, rate-limit, and favicon checks that sit OUTSIDE
  /// [_dispatch]'s own try/catch blocks — is wrapped so that no handler error
  /// can escape as an unhandled async error (which would surface on the
  /// HttpServer stream and could tear down the serving subscription) or leak an
  /// open response that wedges the connection. On any escaped error we log it
  /// and best-effort send a 500 + close, so one bad request never takes the
  /// server down for the next one. This is the structural backstop for the
  /// "all endpoints stop responding and never recover" wedge
  /// (plans/history/2026.06/2026.06.24/BUG_loopback_server_wedges_and_hard_to_discover_for_agents.md).
  Future<void> onRequest(HttpRequest request) async {
    try {
      await _dispatch(request);
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      // Best-effort recovery: send a JSON 500 and close. If the response was
      // already (partly) committed this itself throws — swallow that so the
      // failure stays contained to this one request.
      try {
        await _ctx.sendErrorResponse(request.response, error);
      } on Object catch (closeError, closeStack) {
        _ctx.logError(closeError, closeStack);
      }
    }
  }

  /// Main request handler: auth -> rate limit -> route by
  /// method and path.
  ///
  /// Route groups are dispatched in order — the first
  /// match wins. Each `_route*` method returns true when
  /// it matches and handles the request.
  Future<void> _dispatch(HttpRequest request) async {
    final res = request.response;
    final String path = request.uri.path;

    // Health is exempt from auth so unauthenticated probes (Saropa Lints
    // discovery) can distinguish "server present, auth required" from
    // "no server". The handler returns a reduced payload when the caller
    // is unauthenticated. Mirrors the existing rate-limit exemption.
    // Scoped to health only: other pre-query routes (e.g. the /api/ index)
    // still require auth when configured — discovery is health's specific
    // job, and widening the exemption was not needed to fix the reported bug.
    final bool isHealthPath =
        path == ServerConstants.pathApiHealth ||
        path == ServerConstants.pathApiHealthAlt;

    // When auth is configured, require it on every request except health.
    final bool authenticated =
        !_ctx.authConfigured || _auth.isAuthenticated(request);

    // A CORS preflight carries no credentials by design, so it must bypass
    // the auth gate or browsers could never reach an authenticated server.
    // Only exempt when corsOrigin is configured; otherwise OPTIONS stays 404.
    final bool isPreflight =
        request.method == ServerConstants.methodOptions &&
        _ctx.corsOrigin != null;

    if (!authenticated && !isHealthPath && !isPreflight) {
      await _auth.sendUnauthorized(res);

      return;
    }

    // Per-IP rate limiting: check before any handler work. Exempt the
    // long-poll generation endpoint (holds connections by design) and
    // the lightweight health probe so monitoring tools are never blocked.
    final limiter = _rateLimiter;
    if (limiter != null) {
      final bool isExempt =
          path == ServerConstants.pathApiGeneration ||
          path == ServerConstants.pathApiGenerationAlt ||
          path == ServerConstants.pathApiMutations ||
          path == ServerConstants.pathApiMutationsAlt ||
          path == ServerConstants.pathApiHealth ||
          path == ServerConstants.pathApiHealthAlt;

      if (!isExempt && limiter.shouldThrottle(request)) {
        await limiter.sendTooManyRequests(res);

        return;
      }
    }

    // Track VS Code extension client header.
    final driftClient = request.headers.value(
      ServerConstants.headerDriftClient,
    );
    if (driftClient == ServerConstants.clientVscode) {
      _ctx.markExtensionSeen();
    }

    // CORS preflight: answered after the rate limiter (so it cannot be used
    // to flood) but before route matching, which is method-gated and would
    // otherwise 404 the OPTIONS request and block every cross-origin POST.
    if (isPreflight) {
      _ctx.setPreflightHeaders(res);
      res.statusCode = HttpStatus.noContent;
      await res.close();

      return;
    }

    // Favicon: return 204 so the browser stops requesting /favicon.ico.
    // The HTML <head> already provides an inline SVG data-URI icon.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathFavicon ||
            path == ServerConstants.pathFaviconAlt)) {
      res.statusCode = HttpStatus.noContent;
      await res.close();

      return;
    }

    // Health, generation, and change-detection are checked
    // before the DB query so probes / live-refresh work.
    try {
      if (await _routePreQuery(request, res, path, authenticated)) return;
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);

      return;
    }

    // Global kill switch: every /api/* route past this point inspects or
    // mutates data, so a killed server answers them all with one structured
    // 403 instead of running any handler. Endpoints that survive the kill
    // (health, API index, the /api/generation long-poll — which issues no
    // queries while killed — web assets, change-detection, and the
    // /api/monitoring resume path itself) are dispatched earlier in
    // [_routePreQuery] and never reach this gate; /api/mutations carries
    // its own explicit kill check there because its buffer holds row data.
    // Root HTML and non-API paths stay served so a browser still loads the
    // viewer shell; its API calls then surface the structured 403 message.
    // ([pathApiIndex] is the literal '/api/', reused here as the prefix.)
    if (!_ctx.monitoringEnabled &&
        (path.startsWith(ServerConstants.pathApiIndex) ||
            path.startsWith(ServerConstants.pathApiIndexAlt))) {
      await _sendMonitoringDisabled(res);

      return;
    }

    final DriftDebugQuery query = _ctx.instrumentedQuery;

    try {
      // Root HTML UI (single route, kept inline).
      if (request.method == ServerConstants.methodGet &&
          (path == '/' || path.isEmpty)) {
        await _generation.sendHtml(res, request);

        return;
      }

      if (await _dispatchRoutes(request, res, path, query)) return;

      // No route matched — 404.
      res.statusCode = HttpStatus.notFound;
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }

  /// Tries each domain-specific route group in priority order and returns true
  /// as soon as one handles the request. The sequential loop avoids cascading
  /// `avoid_sequential_awaits` warnings while preserving first-match-wins
  /// dispatch. Add new route groups here — the loop is the single dispatch
  /// point so a new `_route*Api` method cannot be accidentally placed outside.
  Future<bool> _dispatchRoutes(
    HttpRequest req,
    HttpResponse res,
    String path,
    DriftDebugQuery query,
  ) async {
    for (final dispatch in <Future<bool> Function()>[
      () => _routeActivityApi(req, res, path),
      () => _routeTableApi(req, res, path, query),
      () => _routeSqlApi(req, path, query),
      () => _routeSchemaApi(req, res, path, query),
      () => _routeSnapshotApi(req, res, path, query),
      () => _routeCompareApi(req, res, path, query),
      () => _routeAnalyticsApi(req, res, path),
      () => _routeWriteApi(req, res, path),
      () => _routeSessionApi(req, res, path),
      () => _routePerformanceApi(req, res, path),
      () => _routeDvrApi(req, res, path),
      () => _routeHistoryApi(req, res, path),
    ]) {
      if (await dispatch()) return true;
    }
    return false;
  }

  /// Rejects a POST request whose declared Content-Type mime type is not
  /// `application/json`, sending 415 and returning true (request handled).
  /// Returns false when the Content-Type is acceptable, so the caller should
  /// proceed to its normal handler.
  ///
  /// Bug 003: `SqlHandler.parseSqlBody` was the only place this check
  /// existed, so a cross-origin HTML form with `enctype="text/plain"` (a
  /// CORS-safelisted content type — no preflight) could drive every other
  /// JSON-body-mutating endpoint. This helper is called from each affected
  /// route branch below (rather than from one blanket pre-dispatch gate)
  /// because several POST endpoints in this router — `/api/dvr/start`,
  /// `/api/dvr/stop`, `/api/dvr/pause`, `/api/session/{id}/extend` — never
  /// read a body and legitimate callers do not set Content-Type on those
  /// bodyless requests; gating every POST unconditionally would 415 them.
  Future<bool> _rejectNonJsonBody(
    HttpRequest request,
    HttpResponse response,
  ) async {
    if (ServerUtils.hasJsonContentType(request)) {
      return false;
    }
    await _ctx.sendUnsupportedMediaType(response);
    return true;
  }

  // -------- Pre-DB route group --------

  /// Routes health, generation, and change-detection
  /// endpoints. These do not require a DB query.
  Future<bool> _routePreQuery(
    HttpRequest request,
    HttpResponse response,
    String path,
    bool authenticated,
  ) async {
    // GET /api/health — lightweight health probe. Exempt from auth so
    // unauthenticated probes can detect the server and learn whether
    // credentials are needed. The handler returns a reduced payload
    // when the caller is unauthenticated and auth is configured.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiHealth ||
            path == ServerConstants.pathApiHealthAlt)) {
      await _generation.sendHealth(response, authenticated: authenticated);

      return true;
    }

    // GET /api/ (or /api) — self-describing API index for non-UI clients
    // (AI agents, CLI). Lets a discovered server explain its own read API in
    // one request instead of forcing the client to grep the web assets.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiIndex ||
            path == ServerConstants.pathApiIndexAlt ||
            path == ServerConstants.pathApiIndexBare ||
            path == ServerConstants.pathApiIndexBareAlt)) {
      await _generation.sendApiIndex(response);

      return true;
    }

    // GET /api/docs — full REST API reference as plain-text Markdown.
    // Pre-gate: no DB, no monitoring dependency; a killed or unconfigured
    // server still serves its own documentation.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiDocs ||
            path == ServerConstants.pathApiDocsAlt)) {
      await _generation.sendApiDocs(response);

      return true;
    }

    // GET /api/generation — long-poll for data changes.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiGeneration ||
            path == ServerConstants.pathApiGenerationAlt)) {
      await _generation.handleGeneration(request);

      return true;
    }

    // GET /api/mutations — long-poll for semantic mutation events.
    // Explicitly kill-gated even though it sits in the pre-gate group
    // (it is here for the rate-limit exemption): buffered events carry
    // full SQL plus before/after ROW DATA captured before the kill, so
    // serving them while killed would leak exactly the data the switch
    // exists to protect. Buffers are retained for resume, not readable.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiMutations ||
            path == ServerConstants.pathApiMutationsAlt)) {
      if (!_ctx.monitoringEnabled) {
        await _sendMonitoringDisabled(response);
        return true;
      }
      await _mutations.handleMutations(request);
      return true;
    }

    // GET /assets/web/style.css and /assets/web/bundle.js — local web UI assets.
    // (bundle.js is the esbuild output served here; app.js is only the
    // pre-bundle source input and is never itself a served route.)
    // These are served from the package to avoid hard dependency on CDN MIME
    // handling (and to support offline/local development).
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathWebStyle ||
            path == ServerConstants.pathWebStyleAlt)) {
      await _generation.sendWebStyle(response);
      return true;
    }
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathWebApp ||
            path == ServerConstants.pathWebAppAlt)) {
      await _generation.sendWebApp(response);
      return true;
    }

    // GET/POST /api/change-detection — toggle or query
    // the change-detection flag.
    if (path == ServerConstants.pathApiChangeDetection ||
        path == ServerConstants.pathApiChangeDetectionAlt) {
      if (request.method == ServerConstants.methodGet) {
        await _handleGetChangeDetection(response);

        return true;
      }
      if (request.method == ServerConstants.methodPost) {
        // Bug 003: reject a non-JSON body before it reaches the handler —
        // see [_rejectNonJsonBody].
        if (await _rejectNonJsonBody(request, response)) return true;
        await _handleSetChangeDetection(request);

        return true;
      }
    }

    // GET/POST /api/monitoring — query or flip the global monitoring &
    // logging kill switch. Routed pre-gate on purpose: this endpoint must
    // stay reachable while monitoring is disabled, or a killed server
    // could never be resumed over HTTP.
    if (path == ServerConstants.pathApiMonitoring ||
        path == ServerConstants.pathApiMonitoringAlt) {
      if (request.method == ServerConstants.methodGet) {
        await _handleGetMonitoring(response);

        return true;
      }
      if (request.method == ServerConstants.methodPost) {
        // Bug 003: reject a non-JSON body before it reaches the handler —
        // see [_rejectNonJsonBody].
        if (await _rejectNonJsonBody(request, response)) return true;
        await _handleSetMonitoring(request);

        return true;
      }
    }

    return false;
  }

  // -------- Activity route group --------

  /// Routes GET /api/activity — table-activity aggregates + recent events for
  /// the Heartbeat / Watch screen (Feature 80).
  ///
  /// Reads ONLY in-memory state ([ServerContext.tableActivity] plus the
  /// change-detection row-count cache) — it must never run
  /// instrumentedQuery/timedQuery, or the screen's ~750 ms polling would
  /// generate the very read activity it renders (a feedback loop that makes
  /// every board glow constantly). Dispatched AFTER the global kill-switch
  /// gate in [_dispatch], so a killed server answers it with the same
  /// structured 403 as every other data-inspection endpoint.
  Future<bool> _routeActivityApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiActivity ||
            path == ServerConstants.pathApiActivityAlt)) {
      // Malformed/absent ?since= degrades to 0 (full recent-event ring)
      // rather than a 400 — a poller recovering from a reset just resyncs.
      final since =
          int.tryParse(
            request.uri.queryParameters[ServerConstants.queryParamSince] ?? '',
          ) ??
          0;

      // Lease renewal (phase 2): the poll IS the liveness proof — a heartbeat
      // screen that stops polling stops renewing, and recordHostStatement
      // self-disarms once the lease window lapses. No-op while disarmed.
      _ctx.tableActivity.renewCaptureLease();

      // writeJsonResponse guarantees headers + close even when encoding
      // hits a non-primitive, honoring the "response always closed" rule.
      await _ctx.writeJsonResponse(
        response,
        _ctx.tableActivity.toJson(
          rowCounts: _ctx.cachedTableCounts,
          since: since,
        ),
      );

      return true;
    }

    // POST /api/activity/capture — arm/disarm host-statement capture
    // (Feature 80, phase 2). Dispatched after the global kill-switch gate, so
    // a killed server already answers the structured 403; armCapture()
    // additionally refuses while monitoring is disabled (belt and braces for
    // any future dispatch reordering).
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiActivityCapture ||
            path == ServerConstants.pathApiActivityCaptureAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody].
      if (await _rejectNonJsonBody(request, response)) return true;
      await _handleActivityCapture(request);

      return true;
    }

    // GET /api/activity/statements?table=X — the "statement tap" ring: the
    // last captured host statements for one table, newest first. Pure
    // in-memory read (no DB query), same self-exclusion guarantee as the
    // main activity endpoint.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiActivityStatements ||
            path == ServerConstants.pathApiActivityStatementsAlt)) {
      final table =
          request.uri.queryParameters[ServerConstants.queryParamTable];
      if (table == null || table.isEmpty) {
        response.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(response);
        response.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError:
                'Expected ?${ServerConstants.queryParamTable}=<name>',
          }),
        );
        await response.close();

        return true;
      }

      await _ctx.writeJsonResponse(response, <String, dynamic>{
        ServerConstants.jsonKeyTable: table,
        ServerConstants.jsonKeyCaptureArmed: _ctx.tableActivity.captureArmed,
        ServerConstants.jsonKeyStatements: <Map<String, dynamic>>[
          for (final s in _ctx.tableActivity.hostStatementsFor(table))
            s.toJson(),
        ],
      });

      return true;
    }

    return false;
  }

  /// Handles POST /api/activity/capture.
  /// Expects JSON body: {"enabled": true|false}.
  /// Returns {"captureArmed": true|false} — the RESULTING state, which is
  /// what the client toggle renders (arming can be refused, so echoing the
  /// request value would lie).
  Future<void> _handleActivityCapture(HttpRequest request) async {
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

      final decoded = ServerUtils.parseJsonMap(utf8.decode(bytes));
      final enabledValue = decoded?[ServerConstants.jsonKeyEnabled];
      if (enabledValue is! bool) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError:
                ServerConstants.errorExpectedEnabledBody,
          }),
        );
        await res.close();

        return;
      }

      if (enabledValue) {
        _ctx.tableActivity.armCapture();
      } else {
        _ctx.tableActivity.disarmCapture();
      }

      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, dynamic>{
          ServerConstants.jsonKeyCaptureArmed: _ctx.tableActivity.captureArmed,
        }),
      );
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }

  // -------- Table route group --------

  /// Routes GET /api/tables and GET /api/table/{name}/*
  /// endpoints for table listing and data retrieval.
  Future<bool> _routeTableApi(
    HttpRequest request,
    HttpResponse response,
    String path,
    DriftDebugQuery query,
  ) async {
    // GET /api/tables — list all table names.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiTables ||
            path == ServerConstants.pathApiTablesAlt)) {
      await _table.sendTableList(response, query);

      return true;
    }

    // GET /api/table/{tableName}[/count|/columns|/fk-meta]
    // — dynamic path parsing for table-specific data.
    if (request.method == ServerConstants.methodGet &&
        (path.startsWith(ServerConstants.pathApiTablePrefix) ||
            path.startsWith(ServerConstants.pathApiTablePrefixAlt))) {
      final String suffix = path.replaceFirst(RegExp(r'^/?api/table/'), '');

      if (suffix.endsWith(ServerConstants.pathSuffixCount)) {
        final String tableName = suffix.replaceFirst(RegExp(r'/count$'), '');

        await _table.sendTableCount(
          response: response,
          query: query,
          tableName: tableName,
        );

        return true;
      }
      if (suffix.endsWith(ServerConstants.pathSuffixColumns)) {
        final String tableName = suffix.replaceFirst(RegExp(r'/columns$'), '');

        await _table.sendTableColumns(
          response: response,
          query: query,
          tableName: tableName,
        );

        return true;
      }
      if (suffix.endsWith(ServerConstants.pathSuffixFkMeta)) {
        final String tableName = suffix.replaceFirst(RegExp(r'/fk-meta$'), '');

        await _table.sendTableFkMeta(
          response: response,
          query: query,
          tableName: tableName,
        );

        return true;
      }

      // Default: fetch table rows with limit/offset.
      final String tableName = suffix;
      final int limit = ServerUtils.parseLimit(
        request.uri.queryParameters[ServerConstants.queryParamLimit],
      );
      final int offset = ServerUtils.parseOffset(
        request.uri.queryParameters[ServerConstants.queryParamOffset],
      );

      await _table.sendTableData(
        response: response,
        query: query,
        tableName: tableName,
        limit: limit,
        offset: offset,
      );

      return true;
    }

    return false;
  }

  // -------- SQL route group --------

  /// Routes POST /api/sql and POST /api/sql/explain
  /// endpoints for read-only SQL execution.
  Future<bool> _routeSqlApi(
    HttpRequest request,
    String path,
    DriftDebugQuery query,
  ) async {
    // POST /api/sql/explain — explain query plan.
    // Checked before /api/sql so the longer path wins.
    // csrf-exempt: sql_handler validates Content-Type internally in _parseSqlRequest.
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiSqlExplain ||
            path == ServerConstants.pathApiSqlExplainAlt)) {
      await _sql.handleExplainSql(request, query);

      return true;
    }

    // POST /api/sql — execute read-only SQL.
    // csrf-exempt: sql_handler validates Content-Type internally in _parseSqlRequest.
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiSql ||
            path == ServerConstants.pathApiSqlAlt)) {
      await _sql.handleRunSql(request, query);

      return true;
    }

    return false;
  }

  // -------- Schema route group --------

  /// Sends minimal JSON (empty tables, optional foreignKeys) when
  /// change detection is disabled so schema endpoints avoid
  /// PRAGMA table_info and SELECT COUNT(*) and spamming the app log.
  Future<void> _sendEmptySchemaResponse(
    HttpResponse response, {
    required bool includeDiagram,
  }) async {
    _ctx.setJsonHeaders(response);
    final body = <String, dynamic>{
      ServerConstants.jsonKeyTables: <Map<String, dynamic>>[],
      ServerConstants.jsonKeyChangeDetection: false,
    };
    if (includeDiagram) {
      body[ServerConstants.jsonKeyForeignKeys] = <Map<String, dynamic>>[];
    }
    response.write(jsonEncode(body));
    await response.close();
  }

  /// Routes GET /api/schema/* and GET /api/dump|database
  /// endpoints for schema inspection and database export.
  Future<bool> _routeSchemaApi(
    HttpRequest request,
    HttpResponse response,
    String path,
    DriftDebugQuery query,
  ) async {
    if (request.method != ServerConstants.methodGet) return false;

    // GET /api/schema — raw schema DDL dump.
    if (path == ServerConstants.pathApiSchema ||
        path == ServerConstants.pathApiSchemaAlt) {
      await _schema.sendSchemaDump(response, query);

      return true;
    }

    // GET /api/views — structured list of views ({name, sql}) for the Views
    // screen. Independent of change detection: it reads sqlite_master directly
    // (no PRAGMA/COUNT spam), so the screen works even with detection off.
    if (path == ServerConstants.pathApiViews ||
        path == ServerConstants.pathApiViewsAlt) {
      await _schema.sendViews(response, query);

      return true;
    }

    // GET /api/schema/diagram — when change detection off, return
    // empty data to avoid PRAGMA table_info/foreign_key_list spam.
    if (path == ServerConstants.pathApiSchemaDiagram ||
        path == ServerConstants.pathApiSchemaDiagramAlt) {
      if (!_ctx.changeDetectionEnabled) {
        await _sendEmptySchemaResponse(response, includeDiagram: true);
        return true;
      }
      await _schema.sendSchemaDiagram(response, query);

      return true;
    }

    // GET /api/schema/declared — host-declared (code-side) Drift schema.
    // Independent of change detection: it reads the in-memory callback, issues
    // no DB queries, and is empty/available:false when no callback was supplied.
    if (path == ServerConstants.pathApiSchemaDeclared ||
        path == ServerConstants.pathApiSchemaDeclaredAlt) {
      await _schema.sendDeclaredSchema(response);

      return true;
    }

    // GET /api/schema/relationships — host-declared relationship manifest
    // (Feature 78). Like /declared, it reads an in-memory callback, issues no
    // DB queries, and is empty/available:false when no callback was supplied —
    // so it is independent of change detection.
    if (path == ServerConstants.pathApiSchemaRelationships ||
        path == ServerConstants.pathApiSchemaRelationshipsAlt) {
      await _schema.sendDeclaredRelationships(response);

      return true;
    }

    // GET /api/schema/metadata — when change detection off, return
    // empty tables to avoid PRAGMA table_info and COUNT(*) spam.
    if (path == ServerConstants.pathApiSchemaMetadata ||
        path == ServerConstants.pathApiSchemaMetadataAlt) {
      if (!_ctx.changeDetectionEnabled) {
        await _sendEmptySchemaResponse(response, includeDiagram: false);
        return true;
      }
      await _schema.sendSchemaMetadata(request, response, query);

      return true;
    }

    // GET /api/dump — full database content dump.
    if (path == ServerConstants.pathApiDump ||
        path == ServerConstants.pathApiDumpAlt) {
      // ?maxRows= lowers the per-table cap; ?blobs=true opts BLOBs back in.
      // Both are parsed in SchemaHandler.sendFullDump from the request URI.
      await _schema.sendFullDump(response, query, request.uri.queryParameters);

      return true;
    }

    // GET /api/database — raw SQLite file download.
    if (path == ServerConstants.pathApiDatabase ||
        path == ServerConstants.pathApiDatabaseAlt) {
      await _schema.sendDatabaseFile(response);

      return true;
    }

    // GET /api/report — self-contained portable HTML report download.
    if (path == ServerConstants.pathApiReport ||
        path == ServerConstants.pathApiReportAlt) {
      await _report.handle(request, response, query);

      return true;
    }

    return false;
  }

  // -------- Snapshot route group --------

  /// Routes /api/snapshot/* endpoints for snapshot
  /// create, get, compare, and delete operations.
  Future<bool> _routeSnapshotApi(
    HttpRequest request,
    HttpResponse response,
    String path,
    DriftDebugQuery query,
  ) async {
    // POST /api/snapshot — capture and append a new snapshot (optional label).
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiSnapshot ||
            path == ServerConstants.pathApiSnapshotAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody]. Every legitimate caller sends
      // Content-Type: application/json even for the empty-label case
      // (assets/web/bundle.js), so this cannot reject a real request.
      if (await _rejectNonJsonBody(request, response)) return true;
      await _snapshot.handleSnapshotCreate(request, response, query);

      return true;
    }

    // GET /api/snapshots — list all stored snapshots (checked before the
    // singular /api/snapshot routes; the trailing 's' makes them distinct).
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiSnapshots ||
            path == ServerConstants.pathApiSnapshotsAlt)) {
      await _snapshot.handleSnapshotList(response);

      return true;
    }

    // GET /api/snapshot — retrieve the most recent snapshot.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiSnapshot ||
            path == ServerConstants.pathApiSnapshotAlt)) {
      await _snapshot.handleSnapshotGet(response);

      return true;
    }

    // GET /api/snapshot/compare — diff one snapshot vs another (from/to params)
    // or vs the live database when `to` is omitted.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiSnapshotCompare ||
            path == ServerConstants.pathApiSnapshotCompareAlt)) {
      await _snapshot.handleSnapshotCompare(
        response: response,
        request: request,
        query: query,
      );

      return true;
    }

    // DELETE /api/snapshot — clear ALL snapshots (bare path, back-compat).
    if (request.method == ServerConstants.methodDelete &&
        (path == ServerConstants.pathApiSnapshot ||
            path == ServerConstants.pathApiSnapshotAlt)) {
      await _snapshot.handleSnapshotDelete(response);

      return true;
    }

    // DELETE/PUT /api/snapshot/{id} — per-snapshot delete / rename. Guarded so
    // the /compare sub-path never lands here (it is matched above for GET, but
    // a stray DELETE/PUT to it must not be treated as id="compare").
    if (path.startsWith(ServerConstants.pathApiSnapshotPrefix) ||
        path.startsWith(ServerConstants.pathApiSnapshotPrefixAlt)) {
      final id = path.startsWith(ServerConstants.pathApiSnapshotPrefix)
          ? path.substring(ServerConstants.pathApiSnapshotPrefix.length)
          : path.substring(ServerConstants.pathApiSnapshotPrefixAlt.length);
      if (id.isNotEmpty && id != 'compare') {
        if (request.method == ServerConstants.methodDelete) {
          await _snapshot.handleSnapshotDeleteOne(
            response,
            Uri.decodeComponent(id),
          );
          return true;
        }
        if (request.method == ServerConstants.methodPut) {
          await _snapshot.handleSnapshotRename(
            request,
            response,
            Uri.decodeComponent(id),
          );
          return true;
        }
      }
    }

    return false;
  }

  // -------- Compare route group --------

  /// Routes GET /api/compare/{id} and
  /// GET /api/migration/preview endpoints for database
  /// comparison and migration preview.
  Future<bool> _routeCompareApi(
    HttpRequest request,
    HttpResponse response,
    String path,
    DriftDebugQuery query,
  ) async {
    if (request.method != ServerConstants.methodGet) return false;

    // GET /api/compare/{id} — compare report for a
    // specific snapshot ID (dynamic path prefix match).
    if (path.startsWith(ServerConstants.pathApiComparePrefix) ||
        path.startsWith(ServerConstants.pathApiComparePrefixAlt)) {
      await _compare.handleCompareReport(
        response: response,
        request: request,
        query: query,
      );

      return true;
    }

    // GET /api/migration/preview — preview migration SQL.
    if (path == ServerConstants.pathApiMigrationPreview ||
        path == ServerConstants.pathApiMigrationPreviewAlt) {
      await _compare.handleMigrationPreview(response, query);

      return true;
    }

    return false;
  }

  // -------- Analytics route group --------

  /// Routes GET /api/index-suggestions,
  /// GET /api/analytics/anomalies, and
  /// GET /api/analytics/size endpoints for database
  /// analysis.
  ///
  /// Uses [ServerContext.queryRaw] instead of the
  /// instrumented callback so that analytics
  /// introspection queries (PRAGMA, COUNT, DISTINCT,
  /// etc.) are NOT recorded in [queryTimings] and do
  /// not appear as phantom slow queries in the
  /// performance panel.
  Future<bool> _routeAnalyticsApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    if (request.method != ServerConstants.methodGet) return false;

    // Use the raw (uninstrumented) query callback for
    // all analytics endpoints so their internal queries
    // do not pollute the performance timing buffer.
    final rawQuery = _ctx.queryRaw;

    // GET /api/index-suggestions — index optimization hints.
    if (path == ServerConstants.pathApiIndexSuggestions ||
        path == ServerConstants.pathApiIndexSuggestionsAlt) {
      await _analytics.handleIndexSuggestions(response, rawQuery);

      return true;
    }

    // GET /api/issues — merged index suggestions and anomalies
    // in a stable issue shape (for Saropa Lints and other consumers).
    if (path == ServerConstants.pathApiIssues ||
        path == ServerConstants.pathApiIssuesAlt) {
      await _analytics.handleIssues(request, response, rawQuery);

      return true;
    }

    // GET /api/analytics/anomalies — data quality scan.
    if (path == ServerConstants.pathApiAnalyticsAnomalies ||
        path == ServerConstants.pathApiAnalyticsAnomaliesAlt) {
      await _analytics.handleAnomalyDetection(response, rawQuery);

      return true;
    }

    // GET /api/analytics/size — storage metrics.
    if (path == ServerConstants.pathApiAnalyticsSize ||
        path == ServerConstants.pathApiAnalyticsSizeAlt) {
      await _analytics.handleSizeAnalytics(response, rawQuery);

      return true;
    }

    // GET /api/analytics/orphan-tables — physical tables absent from the
    // Drift schema (orphans left by prior migrations).
    if (path == ServerConstants.pathApiAnalyticsOrphanTables ||
        path == ServerConstants.pathApiAnalyticsOrphanTablesAlt) {
      await _analytics.handleOrphanTables(response, rawQuery);

      return true;
    }

    // GET /api/issues/soft-relationships — convention-linked tables (shared
    // *UUID / <noun>_id) that declare no SQLite FK or manifest (Feature 77).
    if (path == ServerConstants.pathApiIssuesSoftRelationships ||
        path == ServerConstants.pathApiIssuesSoftRelationshipsAlt) {
      await _analytics.handleSoftRelationships(response, rawQuery);

      return true;
    }

    return false;
  }

  // -------- Import + cell write route group --------

  /// Routes POST /api/import and POST /api/cell/update.
  Future<bool> _routeWriteApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiCellUpdate ||
            path == ServerConstants.pathApiCellUpdateAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody].
      if (await _rejectNonJsonBody(request, response)) return true;
      await _cellUpdate.handleCellUpdate(request);
      return true;
    }
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiEditsApply ||
            path == ServerConstants.pathApiEditsApplyAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody].
      if (await _rejectNonJsonBody(request, response)) return true;
      await _editsBatch.handleApplyBatch(request);
      return true;
    }
    // Preview validates only (no write), so it is routed here but does not
    // require writeQuery — read-only servers can still preview index SQL.
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiIndexesPreview ||
            path == ServerConstants.pathApiIndexesPreviewAlt)) {
      await _indexBatch.handlePreview(request);
      return true;
    }
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiIndexesApply ||
            path == ServerConstants.pathApiIndexesApplyAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody]. (The read-only /api/indexes/preview branch
      // above is deliberately NOT gated — it validates SQL but never writes,
      // and is out of scope for the bug's forgeable-write list.)
      if (await _rejectNonJsonBody(request, response)) return true;
      await _indexBatch.handleApply(request);
      return true;
    }
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiImport ||
            path == ServerConstants.pathApiImportAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody].
      if (await _rejectNonJsonBody(request, response)) return true;
      await _import.handleImport(request);

      return true;
    }

    return false;
  }

  // -------- Session route group --------

  /// Routes /api/session/* endpoints for session sharing,
  /// retrieval, extension, and annotation.
  Future<bool> _routeSessionApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    // POST /api/session/share — create a shareable session.
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiSessionShare ||
            path == ServerConstants.pathApiSessionShareAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody].
      if (await _rejectNonJsonBody(request, response)) return true;
      await _session.handleSessionShare(request);

      return true;
    }

    // Dynamic /api/session/{id}[/extend|/annotate] routes.
    if (path.startsWith(ServerConstants.pathApiSessionPrefix) ||
        path.startsWith(ServerConstants.pathApiSessionPrefixAlt)) {
      final suffix = path.startsWith(ServerConstants.pathApiSessionPrefix)
          ? path.substring(ServerConstants.pathApiSessionPrefix.length)
          : path.substring(ServerConstants.pathApiSessionPrefixAlt.length);

      // POST /api/session/{id}/extend — extend session expiry.
      // csrf-exempt: no meaningful body; session ID in URL is unpredictable.
      if (suffix.endsWith(ServerConstants.pathSuffixExtend) &&
          request.method == ServerConstants.methodPost) {
        final sessionId = suffix.replaceFirst(RegExp(r'/extend$'), '');

        await _session.handleSessionExtend(request, sessionId);

        return true;
      }

      // POST /api/session/{id}/annotate — add annotation.
      if (suffix.endsWith(ServerConstants.pathSuffixAnnotate) &&
          request.method == ServerConstants.methodPost) {
        // Bug 003: reject a non-JSON body before it reaches the handler — see
        // [_rejectNonJsonBody].
        if (await _rejectNonJsonBody(request, response)) return true;
        final sessionId = suffix.replaceFirst(RegExp(r'/annotate$'), '');

        await _session.handleSessionAnnotate(request, sessionId);

        return true;
      }

      // GET /api/session/{id} — retrieve session data.
      if (request.method == ServerConstants.methodGet) {
        await _session.handleSessionGet(response, suffix);

        return true;
      }
    }

    return false;
  }

  // -------- Performance route group --------

  /// Routes GET/DELETE /api/analytics/performance for
  /// query timing metrics.
  Future<bool> _routePerformanceApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    // GET /api/analytics/performance — retrieve timing data.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiAnalyticsPerformance ||
            path == ServerConstants.pathApiAnalyticsPerformanceAlt)) {
      await _performance.handlePerformanceAnalytics(
        response,
        requestUri: request.uri,
      );

      return true;
    }

    // DELETE /api/analytics/performance — clear timing data.
    if (request.method == ServerConstants.methodDelete &&
        (path == ServerConstants.pathApiAnalyticsPerformance ||
            path == ServerConstants.pathApiAnalyticsPerformanceAlt)) {
      await _performance.clearPerformanceData(response);

      return true;
    }

    return false;
  }

  // -------- History route group --------

  /// Routes `/api/dvr/*` endpoints for Query Replay DVR controls and data.
  Future<bool> _routeDvrApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiDvrStatus ||
            path == ServerConstants.pathApiDvrStatusAlt)) {
      await _dvr.handleStatus(response);
      return true;
    }
    // csrf-exempt: no request body; fire-and-forget toggle.
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiDvrStart ||
            path == ServerConstants.pathApiDvrStartAlt)) {
      await _dvr.handleStart(response);
      return true;
    }
    // csrf-exempt: no request body; fire-and-forget toggle.
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiDvrStop ||
            path == ServerConstants.pathApiDvrStopAlt ||
            path == ServerConstants.pathApiDvrPause ||
            path == ServerConstants.pathApiDvrPauseAlt)) {
      await _dvr.handleStopOrPause(response);
      return true;
    }
    if (request.method == ServerConstants.methodPost &&
        (path == ServerConstants.pathApiDvrConfig ||
            path == ServerConstants.pathApiDvrConfigAlt)) {
      // Bug 003: reject a non-JSON body before it reaches the handler — see
      // [_rejectNonJsonBody].
      if (await _rejectNonJsonBody(request, response)) return true;
      await _dvr.handleConfig(request, response);
      return true;
    }
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiDvrQueries ||
            path == ServerConstants.pathApiDvrQueriesAlt)) {
      await _dvr.handleQueries(request, response);
      return true;
    }
    if (request.method == ServerConstants.methodGet &&
        (path.startsWith(ServerConstants.pathApiDvrQueryPrefix) ||
            path.startsWith(ServerConstants.pathApiDvrQueryPrefixAlt))) {
      final suffix = path.startsWith(ServerConstants.pathApiDvrQueryPrefix)
          ? path.substring(ServerConstants.pathApiDvrQueryPrefix.length)
          : path.substring(ServerConstants.pathApiDvrQueryPrefixAlt.length);
      final parts = suffix.split('/');
      if (parts.length == 2) {
        final sessionId = parts.first;
        final id = int.tryParse(parts.last);
        if (id != null) {
          await _dvr.handleQuery(response, sessionId: sessionId, id: id);
          return true;
        }
      }
    }
    return false;
  }

  /// Routes GET/DELETE /api/history for the query execution
  /// history sidebar.
  Future<bool> _routeHistoryApi(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    // GET /api/history — retrieve full query history.
    if (request.method == ServerConstants.methodGet &&
        (path == ServerConstants.pathApiHistory ||
            path == ServerConstants.pathApiHistoryAlt)) {
      await _performance.handleHistory(response);

      return true;
    }

    // DELETE /api/history — clear query history.
    if (request.method == ServerConstants.methodDelete &&
        (path == ServerConstants.pathApiHistory ||
            path == ServerConstants.pathApiHistoryAlt)) {
      await _performance.handleClearHistory(response);

      return true;
    }

    return false;
  }

  // --- VM Service extension delegates (Plan 68) ---
  // Used by VmServiceBridge to serve ext.saropa.drift.* RPCs without HTTP.

  /// Returns schema metadata for VM service RPC getSchemaMetadata.
  ///
  /// [includeForeignKeys] mirrors GET `/api/schema/metadata?includeForeignKeys=1`.
  Future<List<Map<String, dynamic>>> getSchemaMetadataList({
    bool includeForeignKeys = false,
  }) => _schema.getSchemaMetadataList(
    _ctx.instrumentedQuery,
    includeForeignKeys: includeForeignKeys,
  );

  /// The Dart-declared `schemaVersion` from the host database object, or null.
  int? get declaredSchemaVersion => _ctx.declaredSchemaVersion;

  /// Queries `PRAGMA user_version` for the DB's stored schema version.
  /// Best-effort — returns null on any failure.
  Future<int?> getDbSchemaVersion() async {
    try {
      final rows = ServerUtils.normalizeRows(
        await _ctx.queryRaw('PRAGMA user_version'),
      );
      final v = rows.firstOrNull?['user_version'];
      return v is int ? v : null;
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      return null;
    }
  }

  /// Returns FK metadata for a table for VM service RPC getTableFkMeta.
  Future<List<Map<String, dynamic>>> getTableFkMetaList(String tableName) =>
      _table.getTableFkMetaList(
        query: _ctx.instrumentedQuery,
        tableName: tableName,
      );

  /// Runs read-only SQL for VM service RPC runSql.
  ///
  /// When [isInternal] is true the query is recorded as extension-owned
  /// (see [SqlHandler.runSqlResult]). Used when the VM service client
  /// sends the internal flag for diagnostic probes (null-count scans,
  /// health-metrics aggregates) — keeps those timings out of user-facing
  /// slow-query and perf-regression analysis.
  ///
  /// [sql] is the read-only statement to run (validated by the SQL handler).
  /// [dvrArgs] / [dvrNamedArgs] are optional positional / named bind values
  /// forwarded for DVR recording.
  ///
  /// Returns the same result map the HTTP `/api/sql` endpoint produces.
  Future<Map<String, dynamic>> runSqlResult(
    String sql, {
    bool isInternal = false,
    List<dynamic>? dvrArgs,
    Map<String, dynamic>? dvrNamedArgs,
  }) => _sql.runSqlResult(
    _ctx.instrumentedQuery,
    sql,
    isInternal: isInternal,
    dvrArgs: dvrArgs,
    dvrNamedArgs: dvrNamedArgs,
  );

  /// Applies validated pending-edit statements (same rules as POST /api/edits/apply).
  Future<void> applyEditsBatchStatements(List<String> statements) =>
      _editsBatch.runValidatedBatchStatements(statements);

  /// Health JSON for VM [ext.saropa.drift.getHealth] — aligns with GET /api/health shape.
  ///
  /// Returns the health payload map, serialized to JSON by the VM service.
  Map<String, dynamic> healthJsonForVmExtension() => <String, dynamic>{
    ServerConstants.jsonKeyOk: true,
    ServerConstants.jsonKeyExtensionConnected: true,
    ServerConstants.jsonKeyVersion: ServerConstants.packageVersion,
    // Mirror the HTTP health shape (plan 67 §2.3) so the VM-service path
    // advertises the same diagnostic-envelope version.
    ServerConstants.jsonKeySchemaVersion: ServerConstants.issuesSchemaVersion,
    ServerConstants.jsonKeyWriteEnabled: _ctx.writeQuery != null,
    ServerConstants.jsonKeyCompareEnabled: _ctx.queryCompare != null,
    // Kill-switch state, mirrored from the HTTP health payload so a
    // VM-service client can also tell "deliberately dormant" from "broken".
    ServerConstants.jsonKeyMonitoringEnabled: _ctx.monitoringEnabled,
    ServerConstants.jsonKeyCapabilities: _ctx.writeQuery != null
        ? <String>[
            ServerConstants.capabilityIssues,
            ServerConstants.capabilityCellUpdate,
            ServerConstants.capabilityEditsApply,
          ]
        : <String>[ServerConstants.capabilityIssues],
    // Mirror the HTTP health endpoint list so a VM-service client discovers the
    // same read API (E1).
    ServerConstants.jsonKeyEndpoints: ServerConstants.healthEndpoints,
  };

  /// Returns current generation for VM service RPC getGeneration.
  Future<int> getGeneration() => _generation.getCurrentGeneration();

  /// Returns performance data for VM service RPC getPerformance.
  Future<Map<String, dynamic>> getPerformanceData({int? slowThresholdMs}) =>
      slowThresholdMs == null
      ? _performance.getPerformanceData()
      : _performance.getPerformanceData(slowThresholdMs: slowThresholdMs);

  /// Clears performance timings for VM service RPC clearPerformance.
  void clearPerformance() => _performance.clearPerformance();

  /// Returns anomaly scan result for VM service RPC getAnomalies.
  ///
  /// Uses [ServerContext.queryRaw] so introspection
  /// queries are not recorded in [queryTimings].
  Future<Map<String, dynamic>> getAnomaliesResult() =>
      _analytics.getAnomaliesResult(_ctx.queryRaw);

  /// Returns orphan physical-table scan result for VM service RPC
  /// getOrphanTables. Same shape as GET /api/analytics/orphan-tables.
  ///
  /// Uses [ServerContext.queryRaw] so introspection
  /// queries are not recorded in [queryTimings].
  Future<Map<String, dynamic>> getOrphanTablesResult() =>
      _analytics.getOrphanTablesResult(_ctx.queryRaw);

  /// Returns explain plan for VM service RPC explainSql.
  Future<Map<String, dynamic>> explainSqlResult(String sql) =>
      _sql.explainSqlResult(_ctx.instrumentedQuery, sql);

  /// Returns index suggestions list for VM service RPC getIndexSuggestions.
  ///
  /// Uses [ServerContext.queryRaw] so introspection
  /// queries are not recorded in [queryTimings].
  Future<List<Map<String, dynamic>>> getIndexSuggestionsList() async {
    final result = await _analytics.getIndexSuggestionsList(_ctx.queryRaw);
    final list = result['suggestions'];
    return list is List<Map<String, dynamic>> ? list : <Map<String, dynamic>>[];
  }

  /// Returns merged issues list (index suggestions + anomalies) for VM
  /// service RPC getIssues. Same shape as GET /api/issues.
  /// On error, the returned map contains [ServerConstants.jsonKeyError].
  ///
  /// Uses [ServerContext.queryRaw] so introspection
  /// queries are not recorded in [queryTimings].
  Future<Map<String, dynamic>> getIssuesResult({String? sources}) =>
      _analytics.getIssuesList(_ctx.queryRaw, sources: sources);

  /// The current generation counter value, without
  /// triggering a change check. Used by VM service
  /// handlers when change detection is disabled.
  int get currentGeneration => _ctx.generation;

  /// Whether change detection is enabled (delegate for
  /// VM service and HTTP endpoints).
  bool get isChangeDetectionEnabled => _ctx.changeDetectionEnabled;

  /// Sets change detection enabled state (delegate for
  /// VM service and HTTP endpoints).
  void setChangeDetectionEnabled(bool enabled) {
    _ctx.setChangeDetection(enabled);
  }

  /// Whether the global monitoring & logging kill switch is off (true =
  /// monitoring active). Delegate for the public DriftDebugServer API.
  bool get isMonitoringEnabled => _ctx.monitoringEnabled;

  /// Flips the global monitoring & logging kill switch (delegate for the
  /// public DriftDebugServer API). Routes through the single mutation
  /// point so the discovery-manifest rewrite hook fires.
  void setMonitoringEnabled(bool enabled) {
    _ctx.setMonitoring(enabled);
  }

  // --- Change detection HTTP handlers ---

  /// Handles GET /api/change-detection.
  /// Returns {"changeDetection": true|false}.
  Future<void> _handleGetChangeDetection(HttpResponse response) async {
    final res = response;

    _ctx.setJsonHeaders(res);
    res.write(
      jsonEncode(<String, dynamic>{
        ServerConstants.jsonKeyChangeDetection: _ctx.changeDetectionEnabled,
      }),
    );
    await res.close();
  }

  // --- Monitoring kill-switch HTTP handlers ---

  /// Handles GET /api/monitoring.
  /// Returns {"monitoringEnabled": true|false}.
  Future<void> _handleGetMonitoring(HttpResponse response) async {
    final res = response;

    _ctx.setJsonHeaders(res);
    res.write(
      jsonEncode(<String, dynamic>{
        ServerConstants.jsonKeyMonitoringEnabled: _ctx.monitoringEnabled,
      }),
    );
    await res.close();
  }

  /// Handles POST /api/monitoring.
  /// Expects JSON body: {"enabled": true|false}.
  /// Returns {"monitoringEnabled": true|false}. Routes through
  /// [ServerContext.setMonitoring] (the single mutation point) so the
  /// discovery-manifest rewrite hook fires for HTTP toggles too.
  Future<void> _handleSetMonitoring(HttpRequest request) async {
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

      final enabledValue = decoded?[ServerConstants.jsonKeyEnabled];
      if (enabledValue is! bool) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError:
                ServerConstants.errorExpectedEnabledBody,
          }),
        );
        await res.close();

        return;
      }

      _ctx.setMonitoring(enabledValue);

      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, dynamic>{
          ServerConstants.jsonKeyMonitoringEnabled: enabledValue,
        }),
      );
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }

  /// Sends the structured 403 every data-inspection endpoint returns while
  /// the kill switch is engaged. A well-formed JSON error (never a dropped
  /// or hung connection) so clients keep their connection contracts.
  Future<void> _sendMonitoringDisabled(HttpResponse response) async {
    response.statusCode = HttpStatus.forbidden;
    _ctx.setJsonHeaders(response);
    response.write(
      jsonEncode(<String, String>{
        ServerConstants.jsonKeyError: ServerConstants.errorMonitoringDisabled,
      }),
    );
    await response.close();
  }

  /// Handles POST /api/change-detection.
  /// Expects JSON body: {"enabled": true|false}.
  /// Returns {"changeDetection": true|false}.
  Future<void> _handleSetChangeDetection(HttpRequest request) async {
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

      final enabledValue = decoded?[ServerConstants.jsonKeyEnabled];
      if (enabledValue is! bool) {
        res.statusCode = HttpStatus.badRequest;
        _ctx.setJsonHeaders(res);
        res.write(
          jsonEncode(<String, String>{
            ServerConstants.jsonKeyError:
                ServerConstants.errorExpectedEnabledBody,
          }),
        );
        await res.close();

        return;
      }

      final enabled = enabledValue;
      _ctx.setChangeDetection(enabled);

      _ctx.setJsonHeaders(res);
      res.write(
        jsonEncode(<String, dynamic>{
          ServerConstants.jsonKeyChangeDetection: enabled,
        }),
      );
      await res.close();
    } on Object catch (error, stack) {
      _ctx.logError(error, stack);
      await _ctx.sendErrorResponse(res, error);
    }
  }

  @override
  String toString() => 'Router()';
}
