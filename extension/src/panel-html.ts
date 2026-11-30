/**
 * Pure HTML builders for DriftViewerPanel.
 *
 * Split out of panel.ts to keep that file under the 300-line cap. Nothing here
 * touches `vscode` or panel state: every function takes plain inputs and
 * returns a string, so they are unit-testable without a webview.
 */
import { EditingBridge } from './editing/editing-bridge';
import { FilterBridge } from './filters/filter-bridge';
import { FkNavigator } from './navigation/fk-navigator';

/** Which optional bridge scripts and deep-link to inject into the shell HTML. */
export interface ShellHtmlOptions {
  /** Inject the editing bridge script (an EditingBridge is attached). */
  editing: boolean;
  /** Inject the FK navigation script (an FkNavigator is attached). */
  fk: boolean;
  /** Inject the filter script (a FilterBridge is attached). */
  filter: boolean;
  /** Table to deep-link to on load (plan 67 R5); omitted for the default view. */
  focusTable?: string;
}

/** Static HTML when connected via VM Service only (no HTTP server to load). */
export function vmOnlyFallbackHtml(): string {
  // Plain static markup: there is no server to fetch a shell from in this mode,
  // so the user is told what is unavailable and where to go instead.
  return `
      <html><body style="padding:2rem;font-family:system-ui;color:var(--vscode-foreground);max-width:42rem;">
        <h2>Connected via VM Service</h2>
        <p>You're connected to the Drift debug server through the Dart VM Service (debug session). The full web UI is not available in this mode.</p>
        <ul>
          <li>Use the <strong>Database</strong> tree in the sidebar for schema, tables, and running SQL.</li>
          <li><strong>Open in browser</strong> is only available when the app is reachable over HTTP (e.g. same network or port forward).</li>
        </ul>
      </body></html>`;
}

/** Splash shown immediately while the shell is fetched, so the panel is never blank. */
export function loadingHtml(baseUrl: string): string {
  return `
      <html><body style="padding:2rem;font-family:system-ui;color:var(--vscode-foreground,#ccc);">
        <h2>Loading Saropa Drift…</h2>
        <p>Connecting to <code>${baseUrl}</code></p>
      </body></html>`;
}

/**
 * Builds the "Cannot connect" page with a Retry button. Shared by the
 * network-failure path (no status) and the non-2xx path so both give the
 * user an escape hatch; 401/403 get a hint naming the auth setting because
 * the sidebar looks connected in that case and the cause is otherwise opaque.
 */
export function loadErrorHtml(baseUrl: string, status?: number): string {
  // Three cases: auth rejection (actionable setting hint), any other HTTP
  // status (report it), or no status at all (network error/timeout: no hint).
  const authHint = status === 401 || status === 403
    ? `<p>The server rejected the request (HTTP ${status}). The auth token is missing or wrong — check the <code>driftViewer.authToken</code> setting.</p>`
    : status !== undefined
      ? `<p>The server answered with HTTP ${status}.</p>`
      : '';
  return `
        <html><body style="padding:2rem;font-family:system-ui;">
          <h2>Cannot connect to Drift debug server</h2>
          <p>Expected server at <code>${baseUrl}</code></p>
          ${authHint}
          <p>Make sure your Flutter app is running with <code>DriftDebugServer.start()</code>.</p>
          <button onclick="(function(){
            const vscode = acquireVsCodeApi();
            vscode.postMessage({ command: 'retry' });
          })()">Retry</button>
        </body></html>`;
}

/**
 * Builds the Content-Security-Policy string for the webview shell.
 *
 * Allows the debug server plus jsDelivr / Google Fonts so the same HTML
 * shell works when /assets/web/* returns 404 (package root unavailable)
 * and onerror falls back to CDN; drift-enhanced.css is injected the same way.
 * `default-src 'none'` keeps everything not listed blocked.
 */
export function buildCsp(baseUrl: string): string {
  return [
    `default-src 'none'`,
    `connect-src ${baseUrl}`,
    `style-src 'unsafe-inline' ${baseUrl} https://cdn.jsdelivr.net https://fonts.googleapis.com`,
    `script-src 'unsafe-inline' ${baseUrl} https://cdn.jsdelivr.net`,
    `img-src ${baseUrl} data:`,
    `font-src ${baseUrl} data: https://fonts.gstatic.com`,
  ].join('; ');
}

/**
 * Turns the server's raw shell HTML into the webview document: injects
 * `<base>`, the CSP, the optional bridge scripts and the optional table
 * deep-link. Order matches the original inline code (base, then CSP, then
 * scripts) so behavior is unchanged.
 */
export function assembleShellHtml(
  rawHtml: string,
  baseUrl: string,
  opts: ShellHtmlOptions,
): string {
  let html = rawHtml;

  // Inject <base> so relative fetch('/api/...') calls resolve to server
  html = html.replace('<head>', `<head><base href="${baseUrl}/">`);

  // CSP goes right after <head> so it applies before any other markup loads.
  html = html.replace(
    '<head>',
    `<head><meta http-equiv="Content-Security-Policy" content="${buildCsp(baseUrl)}">`,
  );

  // Inject editing script only if a bridge is attached (otherwise nothing
  // would handle its messages).
  if (opts.editing) {
    html = html.replace('</body>', `<script>${EditingBridge.injectedScript()}</script></body>`);
  }

  // Inject FK navigation script only if a navigator is attached.
  if (opts.fk) {
    html = html.replace('</body>', `<script>${FkNavigator.injectedScript()}</script></body>`);
  }

  // Inject filter script only if a bridge is attached.
  if (opts.filter) {
    html = html.replace('</body>', `<script>${FilterBridge.injectedScript()}</script></body>`);
  }

  // Deep-link to a specific table when a sibling tool asked for one (plan 67
  // R5). Sets the fragment before the web app runs, so its existing
  // `#TableName` deep-link opens that table. Injected into <head> so it lands
  // before the app's bundle; harmless when the table is absent (the app's
  // own `tables.indexOf` guard simply ignores an unknown name).
  if (opts.focusTable) {
    html = html.replace('<head>', `<head>${focusTableHashScript(opts.focusTable)}`);
  }

  return html;
}

/**
 * Builds the inline script that sets the document fragment to [table], so the
 * loaded web app's existing `#TableName` deep-link (in bundle.js) opens that
 * table. Exported for tests.
 *
 * Defense in depth on the table name (untrusted: it can arrive from a sibling
 * tool's diagnostic): `encodeURIComponent` strips the characters that could end
 * the `<script>`/break the URL fragment (`<`, `>`, `/`, quotes all percent-
 * encode), and `JSON.stringify` then wraps the result as a safe JS string
 * literal. The web app decodes it back with `decodeURIComponent`.
 */
export function focusTableHashScript(table: string): string {
  const encoded = JSON.stringify(encodeURIComponent(table));
  return `<script>try{location.hash=${encoded};}catch(e){}</script>`;
}
