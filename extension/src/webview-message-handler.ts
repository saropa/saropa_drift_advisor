/**
 * Shared wrapper for webview `onDidReceiveMessage` listeners.
 *
 * Kept in its own module (not webview-csp.ts) because webview-csp.ts is
 * vscode-free and unit-tested without the host; this helper needs
 * `vscode.window`.
 */

import * as vscode from 'vscode';

/**
 * Wraps a (possibly async) webview message handler so a failure becomes a
 * visible error toast instead of an unhandled promise rejection.
 *
 * Why: `onDidReceiveMessage` discards whatever the listener returns, so an
 * `async` handler that rejects (failed export write, contended clipboard)
 * previously produced no outcome at all — the user pressed a button and
 * nothing happened, which reads as success. Promise.resolve().then also
 * catches synchronous throws from a non-async handler.
 */
export function webviewMessageHandler<T>(
  handle: (msg: T) => void | Promise<void>,
  label: string,
): (msg: T) => void {
  /** Surfaces a failure to the user; shared by the sync and async paths. */
  const report = (err: unknown): void => {
    const m = err instanceof Error ? err.message : String(err);
    void vscode.window.showErrorMessage(`${label}: ${m}`);
  };
  return (msg) => {
    // Invoke synchronously (not via Promise.resolve().then) so the handler's
    // synchronous prefix still runs in the same tick as the message, exactly
    // as before wrapping; only the failure path changes.
    try {
      const result = handle(msg);
      if (result) {
        result.catch(report);
      }
    } catch (err: unknown) {
      report(err);
    }
  };
}
