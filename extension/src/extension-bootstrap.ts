/**
 * Connection bootstrap: creates and wires API client, discovery, watcher,
 * and server manager. Pushes all related subscriptions onto the extension context.
 * Used by extension.ts so activation stays under the file-line limit.
 */

import * as vscode from 'vscode';
import { DriftApiClient } from './api-client';
import { GenerationWatcher } from './generation-watcher';
import { ServerDiscovery } from './server-discovery';
import { ServerManager } from './server-manager';
import { hasFlutterOrDartDebugSession, tryAdbForwardAndRetry } from './android-forward';
import { AdbForwardSupervisor } from './adb-forward-supervisor';
import { removeHostManifest, writeHostManifest } from './host-discovery-manifest';
import { registerDeactivationTask } from './deactivation-tasks';
import { isDriftUiConnected } from './connection-ui-state';
import { workspaceUsesDrift } from './diagnostics/dart-file-parser';
import { getLogVerbosity, shouldLogConnectionLine } from './log-verbosity';
import { refreshDvrStatusBar } from './dvr/dvr-status-bar';
import { isLoopbackHost } from './shared-utils';

/** Delay before trying adb forward after a Flutter/Dart debug session starts (ms). */
const ADB_FORWARD_DELAY_MS = 5000;

/** Builds headers for discovery HTTP probes so they match [DriftApiClient] when Bearer auth is set. */
function discoveryAuthHeadersFromToken(
  token: string | undefined,
): Record<string, string> | undefined {
  if (!token || token.length === 0) return undefined;
  return { Authorization: `Bearer ${token}` };
}

export interface ExtensionBootstrapResult {
  client: DriftApiClient;
  watcher: GenerationWatcher;
  discovery: ServerDiscovery;
  serverManager: ServerManager;
  discoveryEnabled: boolean;
  extensionEnabled: boolean;
  cfg: vscode.WorkspaceConfiguration;
}

/**
 * Creates the connection layer (client, discovery, watcher, server manager),
 * wires auth and discovery listeners including adb forward on debug start,
 * and registers all related disposables. Call once from activate().
 * Watcher is not started here; extension.ts starts it when extensionEnabled.
 */
export function bootstrapExtension(
  context: vscode.ExtensionContext,
  connectionChannel: vscode.OutputChannel,
): ExtensionBootstrapResult {
  const cfg = vscode.workspace.getConfiguration('driftViewer');
  const extensionEnabled = cfg.get<boolean>('enabled', true) !== false;
  void vscode.commands.executeCommand('setContext', 'driftViewer.enabled', extensionEnabled);
  let logVerbosity = getLogVerbosity(cfg);

  const host = cfg.get<string>('host', '127.0.0.1') ?? '127.0.0.1';
  const port = cfg.get<number>('port', 8642) ?? 8642;

  const client = new DriftApiClient(host, port);
  const authToken = cfg.get<string>('authToken', '') ?? '';
  if (authToken) client.setAuthToken(authToken);

  // The auth token is only ever transmitted to a loopback host (enforced in
  // DriftApiClientBase._headers and below for discovery). Warn loudly when a
  // remote host is configured alongside a token so the user understands the
  // token is being withheld rather than silently sent off-box.
  // See plans/history/2026.06/2026.06.12/full-codebase-audit-2026.06.12.md H4.
  const hostIsLoopback = isLoopbackHost(host);
  if (authToken && !hostIsLoopback) {
    connectionChannel.appendLine(
      `[security] driftViewer.host is "${host}" (not loopback). The auth token ` +
        'will NOT be sent to it — sending Bearer credentials to a non-local host ' +
        'is blocked. Use a loopback host, or remove the token if a remote host is intended.',
    );
  }
  // Gate the discovery probes' Bearer header the same way as the client.
  const discoveryToken = hostIsLoopback ? (authToken || undefined) : undefined;

  const watcher = new GenerationWatcher(client);
  const lastKnownPorts = context.workspaceState.get<number[]>('driftViewer.lastKnownPorts', []);
  const discovery = new ServerDiscovery({
    host,
    portRangeStart: cfg.get<number>('discovery.portRangeStart', 8642) ?? 8642,
    portRangeEnd: cfg.get<number>('discovery.portRangeEnd', 8649) ?? 8649,
    additionalPorts: lastKnownPorts,
    authHeaders: discoveryAuthHeadersFromToken(discoveryToken),
  });

  context.subscriptions.push(
    vscode.workspace.onDidChangeConfiguration((e) => {
      const driftCfg = vscode.workspace.getConfiguration('driftViewer');
      if (
        e.affectsConfiguration('driftViewer.authToken') ||
        e.affectsConfiguration('driftViewer.host')
      ) {
        const token = driftCfg.get<string>('authToken', '') ?? '';
        const curHost = driftCfg.get<string>('host', '127.0.0.1') ?? '127.0.0.1';
        client.setAuthToken(token || undefined);
        // Re-gate discovery's Bearer header: withhold it whenever the (possibly
        // just-changed) host is not loopback. The client self-gates in _headers.
        const gatedToken = isLoopbackHost(curHost) ? (token || undefined) : undefined;
        discovery.setAuthHeaders(discoveryAuthHeadersFromToken(gatedToken));
      }
      if (e.affectsConfiguration('driftViewer.logVerbosity')) {
        logVerbosity = getLogVerbosity(driftCfg);
      }
    }),
  );
  // connectionChannel is created by activate() and passed in so it's available
  // for phase logging before bootstrap runs.
  const gatedConnectionLog = {
    appendLine: (msg: string): void => {
      if (shouldLogConnectionLine(msg, logVerbosity)) {
        connectionChannel.appendLine(msg);
      }
    },
  };
  discovery.setLog(gatedConnectionLog);
  watcher.setLog(gatedConnectionLog);

  const serverManager = new ServerManager(discovery, client, context.workspaceState);
  discovery.setOnAfterOpenUrlFromNotification((h, p) => {
    serverManager.ensureActiveForDiscoveredPort(h, p);
  });
  serverManager.setShowLog(() => connectionChannel.show());
  serverManager.setLog((msg) => {
    const line = `[${new Date().toISOString()}] ${msg}`;
    if (shouldLogConnectionLine(line, logVerbosity)) {
      connectionChannel.appendLine(line);
    }
  });
  const discoveryEnabled = cfg.get<boolean>('discovery.enabled', true) !== false;

  // Set isDriftProject context key so sidebar views stay hidden in non-Drift
  // workspaces. The key starts false and flips to true once the async check
  // confirms drift or saropa_drift_advisor in pubspec.yaml. VS Code
  // re-evaluates view `when` clauses reactively when the key changes.
  void vscode.commands.executeCommand('setContext', 'driftViewer.isDriftProject', false);
  void workspaceUsesDrift().then((isDrift) => {
    void vscode.commands.executeCommand('setContext', 'driftViewer.isDriftProject', isDrift);
  });

  if (!extensionEnabled) {
    serverManager.clearActive();
  } else if (discoveryEnabled) {
    // Only scan for Drift debug servers in workspaces that actually use Drift.
    // Without this gate, every VS Code workspace triggers port scanning and
    // stale "no longer responding" toasts even for non-Drift projects.
    void workspaceUsesDrift().then((isDrift) => {
      if (isDrift) discovery.start();
    });
  }
  context.subscriptions.push({ dispose: () => discovery.dispose() });
  context.subscriptions.push({ dispose: () => serverManager.dispose() });

  // Tracks the port last advertised in the host discovery manifest so we only
  // rewrite the file when the reachable server actually changes, not on every
  // scan that re-fires onDidChangeServers. -1 means "no manifest written".
  let lastManifestPort = -1;
  context.subscriptions.push(
    discovery.onDidChangeServers((servers) => {
      if (servers.length > 0) {
        // Backup sync: ensure sidebar context reflects active server (ServerManager listener
        // runs first, so activeServer is set by the time we run). Handles races where
        // the view evaluated before onDidChangeActive or the context update was missed.
        void vscode.commands.executeCommand(
          'setContext',
          'driftViewer.serverConnected',
          isDriftUiConnected(serverManager, client),
        );
        // Publish a HOST discovery manifest for the now-reachable server so an
        // external agent (CLI / curl / Claude Code) finds it by reading one
        // well-known file instead of port-scanning or running `adb forward` by
        // hand. The in-app manifest is written on the device and never reaches
        // the host in the device-hosted case — this closes that gap. Prefer the
        // configured port when it is among the live servers, else the first.
        const primary =
          servers.find((s) => s.port === client.port) ?? servers[0];
        if (primary.port !== lastManifestPort) {
          lastManifestPort = primary.port;
          // A live Flutter/Dart debug session means the app runs on a
          // device/emulator and the host reaches it only via adb forward; a
          // plain loopback hit (desktop app) is reached directly.
          const transport = hasFlutterOrDartDebugSession()
            ? 'adb-forward'
            : 'loopback';
          void writeHostManifest(
            primary.host,
            primary.port,
            transport,
            new Date().toISOString(),
            { log: (msg) => gatedConnectionLog.appendLine(msg) },
          );
        }
        return;
      }
      // No reachable server: drop our manifest so a later agent does not read a
      // stale host:port. Only our own (extension-stamped) manifest is removed.
      if (lastManifestPort !== -1) {
        lastManifestPort = -1;
        void removeHostManifest({ log: (msg) => gatedConnectionLog.appendLine(msg) });
      }
      if (!hasFlutterOrDartDebugSession()) return;
      void tryAdbForwardAndRetry(client.port, discovery, context.workspaceState);
    }),
  );
  // Remove the host manifest on deactivation so it does not outlive the session
  // and point an agent at a server that is no longer forwarded.
  // BUG fix: dispose() is synchronous, so the async unlink started there was
  // abandoned when the extension host tore down and the manifest survived.
  // The awaited path is the deactivate() task below; the dispose stays as a
  // best-effort fallback (removal is idempotent: a missing file is a no-op).
  registerDeactivationTask(() =>
    removeHostManifest({ log: (msg) => gatedConnectionLog.appendLine(msg) }),
  );
  context.subscriptions.push({
    dispose: () => {
      void removeHostManifest({ log: (msg) => gatedConnectionLog.appendLine(msg) });
    },
  });

  // adb-forward supervision (campaign candidate E): while a Dart/Flutter
  // debug session runs, watch `adb forward --list` for the expected entry and
  // re-establish it when it silently dies (device reconnect, adb restart,
  // editor crash mid-debug). The reactive empty-scan path below still covers
  // FIRST-time establishment; the supervisor covers the drop-after-working
  // case, which previously took up to scan-interval + 60 s throttle to heal.
  const adbSupervisor = new AdbForwardSupervisor({
    port: client.port,
    discovery,
    workspaceState: context.workspaceState,
    log: gatedConnectionLog,
  });
  context.subscriptions.push(adbSupervisor);
  // Late activation: a debug session may already be running when the
  // extension activates (the v1.6.1 "existing debug session detection" case).
  if (hasFlutterOrDartDebugSession()) adbSupervisor.start();
  context.subscriptions.push(
    vscode.debug.onDidTerminateDebugSession(() => {
      // Stop only when NO dart/flutter session remains — a multi-session
      // workspace (e.g. app + tests) keeps supervision while any one is live.
      if (!hasFlutterOrDartDebugSession()) adbSupervisor.stop();
    }),
  );

  // When a Flutter/Dart debug session starts on an emulator, the server inside
  // the app needs adb port-forwarding before the host can reach it. Wait a few
  // seconds for the server to boot, then try adb forward if no server found.
  // The timer handle is tracked so it can be cancelled on deactivation,
  // preventing a stale callback from restarting the disposed discovery loop.
  let adbForwardTimer: ReturnType<typeof setTimeout> | undefined;
  context.subscriptions.push(
    vscode.debug.onDidStartDebugSession((session) => {
      const t = session.type?.toLowerCase() ?? '';
      if (t !== 'dart' && t !== 'flutter') return;
      adbSupervisor.start();
      const autoRecord = vscode.workspace
        .getConfiguration('driftViewer')
        .get<boolean>('dvr.autoRecord', true) !== false;
      if (autoRecord) {
        void client
          .dvrStart()
          .then(() => {
            void refreshDvrStatusBar(client);
          })
          .catch(() => {
            /* DVR endpoint may not be available yet. */
          });
      }
      if (adbForwardTimer !== undefined) clearTimeout(adbForwardTimer);
      adbForwardTimer = setTimeout(() => {
        adbForwardTimer = undefined;
        if (discovery.servers.length === 0) {
          void tryAdbForwardAndRetry(client.port, discovery, context.workspaceState);
        }
      }, ADB_FORWARD_DELAY_MS);
    }),
  );
  context.subscriptions.push({
    dispose: () => {
      if (adbForwardTimer !== undefined) {
        clearTimeout(adbForwardTimer);
        adbForwardTimer = undefined;
      }
    },
  });

  return {
    client,
    watcher,
    discovery,
    serverManager,
    discoveryEnabled,
    extensionEnabled,
    cfg,
  };
}
