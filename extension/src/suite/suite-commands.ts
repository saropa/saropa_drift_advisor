/**
 * Saropa suite integration — stable public deep-link command ids
 * (plan 67 §3 / R5).
 *
 * These five command ids are the cross-tool contract that the sibling tools'
 * diagnostic `fix.command` entries target (Saropa Lints, Saropa Capture).
 * They MUST keep their ids and single-options-object argument shapes stable
 * across releases, independent of how the internal commands they delegate to
 * are renamed or re-implemented. That indirection is the whole point: wrapping
 * the internals (instead of publishing the internal ids) lets the internal
 * command surface evolve without breaking another extension's saved links.
 *
 * Every command takes one plain options object (never a tree `TableItem`), so
 * a JSON envelope can invoke it directly via `vscode.commands.executeCommand`.
 */
import * as vscode from 'vscode';
import type { DriftApiClient } from '../api-client';
import type { GenerationWatcher } from '../generation-watcher';
import { ExplainPanel } from '../explain/explain-panel';
import { DriftHealthPanel } from './drift-health-panel';
import { CommitTimelinePanel } from './commit-timeline-panel';

export function registerSuiteCommands(
  context: vscode.ExtensionContext,
  client: DriftApiClient,
  watcher?: GenerationWatcher,
): void {
  // openExplainForSql: explain a SPECIFIC query supplied by a sibling (a Log
  // Capture slow-query signal, a Lints finding) rather than whatever sits in
  // the active editor. It therefore cannot just delegate to
  // driftViewer.explainQuery, which reads the editor. With no `sql` it falls
  // back to that editor-reading command so a bare palette invocation still
  // does something useful.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.openExplainForSql',
      async (args?: { sql?: string; table?: string }) => {
        const sql = args?.sql?.trim();
        if (!sql) {
          return vscode.commands.executeCommand('driftViewer.explainQuery');
        }
        try {
          const [result, suggestions] = await vscode.window.withProgress(
            {
              location: vscode.ProgressLocation.Notification,
              title: 'Explaining query plan…',
            },
            () => Promise.all([client.explainSql(sql), client.indexSuggestions()]),
          );
          await ExplainPanel.createOrShow(sql, result, suggestions);
        } catch (err: unknown) {
          const msg = err instanceof Error ? err.message : String(err);
          void vscode.window.showErrorMessage(`Explain failed: ${msg}`);
        }
        return undefined;
      },
    ),
  );

  // openDriftHealth: the flagship cross-tool view (plan 67 R4) — joins Advisor's
  // live issues with the sibling tools' static findings and runtime signals per
  // table. No args; refreshes itself on open and on its Refresh button.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.openDriftHealth',
      () => DriftHealthPanel.createOrShow(client, watcher),
    ),
  );

  // openCommitTimeline: the cross-commit trend view (plan 67 R6 / §6) — finding
  // counts per commit over time, read from the accumulated history file. No
  // args; refreshes on open, on its Refresh button, and on generation ticks.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.openCommitTimeline',
      () => CommitTimelinePanel.createOrShow(watcher),
    ),
  );

  // openTable: open the live data view focused on the requested table.
  // driftViewer.viewTableData now reads the synthesized item's table name and
  // deep-links the web app to it (plan 67 R5), so a sibling "open table orders"
  // lands on that table's data, not the default view.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.openTable',
      (args?: { table?: string }) =>
        vscode.commands.executeCommand(
          'driftViewer.viewTableData',
          synthTableItem(args?.table),
        ),
    ),
  );

  // openSchemaForTable: surface the schema/relationships view focused on the
  // requested table. The ER diagram command accepts a `focusTable` and the panel
  // highlights/centers it, so a sibling "open schema for orders" lands on that
  // table. With no table it opens the full diagram.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.openSchemaForTable',
      (args?: { table?: string }) => {
        const table = args?.table?.trim();
        return vscode.commands.executeCommand(
          'driftViewer.showErDiagram',
          table ? { focusTable: table } : undefined,
        );
      },
    ),
  );

  // openIssues: open the runtime issues surface, routed to the closest
  // existing view for the requested shared-taxonomy category (plan 67 §2.1).
  // Routing lives in routeIssuesCategory so a test can pin all eight
  // canonical categories without registering the command.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.openIssues',
      (args?: { category?: string }) => {
        const route = routeIssuesCategory(args?.category);
        if (route.passthrough) {
          // Bug fix: unmapped categories used to fall to the dashboard with no
          // trace. Log them so a future taxonomy addition is visible.
          console.warn(
            `[Saropa Drift] openIssues: category "${args?.category ?? ''}" has no dedicated view; opening ${route.command}`,
          );
        }
        return vscode.commands.executeCommand(route.command);
      },
    ),
  );

  // goToDefinitionForTable: jump to the Drift `Table` class in Dart. The
  // internal command reads only `item.table.name`, so a minimal synthesized
  // item drives it without constructing a full tree TableItem.
  context.subscriptions.push(
    vscode.commands.registerCommand(
      'driftViewer.goToDefinitionForTable',
      (args?: { table?: string }) => {
        const table = args?.table?.trim();
        if (!table) {
          void vscode.window.showWarningMessage(
            'Go to Table Definition needs a table name (call with { table }).',
          );
          return undefined;
        }
        return vscode.commands.executeCommand(
          'driftViewer.goToDriftTableDefinition',
          synthTableItem(table),
        );
      },
    ),
  );
}

/**
 * Maps a shared-taxonomy category (plan 67 §2.1: drift | security |
 * performance | crash | schema | data | a11y | other) to the command that
 * opens the best matching view.
 *
 * Bug fix: only `performance` and `data` were mapped, so `drift` (the only
 * category Saropa Lints sends) and `schema` (which Advisor itself stamps on
 * orphan-table issues) silently landed on the dashboard. `drift`, `schema`
 * and `other` now open the Drift Health view, which lists the merged live
 * `/api/issues` findings. `security`, `crash` and `a11y` have no dedicated
 * Advisor view, so they fall back to the dashboard with `passthrough` set so
 * the caller can log it. Unknown/missing categories also pass through.
 */
export function routeIssuesCategory(
  category?: string,
): { command: string; passthrough: boolean } {
  switch (category) {
    case 'performance':
      return { command: 'driftViewer.showIndexSuggestions', passthrough: false };
    case 'data':
      return { command: 'driftViewer.showAnomalies', passthrough: false };
    case 'drift':
    case 'schema':
    case 'other':
      return { command: 'driftViewer.openDriftHealth', passthrough: false };
    default:
      // No category (palette invocation) is a deliberate dashboard open, not a
      // passthrough worth logging.
      return { command: 'driftViewer.openDashboard', passthrough: category !== undefined };
  }
}

/**
 * Minimal stand-in carrying only the `table.name` the delegate commands read.
 * Returns undefined when no table is given so the delegate falls back to its
 * own no-argument behavior (e.g. viewTableData opens the panel regardless).
 */
function synthTableItem(table?: string): { table: { name: string } } | undefined {
  const name = table?.trim();
  return name ? { table: { name } } : undefined;
}
