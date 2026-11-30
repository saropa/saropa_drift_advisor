/**
 * Single source of truth for the "slow query" threshold on the extension side.
 *
 * Canonical default is 100 ms: it matches the Dart server's own default
 * (`getPerformanceData({slowThresholdMs = 100})` in
 * lib/src/server/performance_handler.dart) and the web viewer's preference
 * default (assets/web/settings.ts). The `driftViewer.performance.slowThresholdMs`
 * setting default in package.json must stay equal to this value.
 */
import * as vscode from 'vscode';

/** Default slow-query threshold in ms; keep in sync with the server default. */
export const DEFAULT_SLOW_QUERY_THRESHOLD_MS = 100;

/**
 * Reads `driftViewer.performance.slowThresholdMs`, falling back to the
 * canonical default for missing, non-numeric, or non-positive values.
 * Non-positive values are rejected because the server would classify every
 * query as slow (or treat 0 as "unset" on the client), which is never intended.
 */
export function getSlowQueryThresholdMs(): number {
  const v = vscode.workspace
    .getConfiguration('driftViewer.performance')
    .get<number>('slowThresholdMs', DEFAULT_SLOW_QUERY_THRESHOLD_MS);
  return typeof v === 'number' && Number.isFinite(v) && v > 0
    ? v
    : DEFAULT_SLOW_QUERY_THRESHOLD_MS;
}
