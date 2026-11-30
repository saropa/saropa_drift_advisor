/**
 * Singleton webview panel for Anomaly Detection results.
 * Replaces the old showQuickPick-based display with a filterable table.
 * Supports saving snapshots and comparing analysis history.
 */

import * as vscode from 'vscode';
import type { DriftApiClient } from '../api-client';
import type { Anomaly } from '../api-types';
import type { AnalysisHistoryStore } from '../analysis-history/analysis-history-store';
import { getSinglePkEditGuardReason } from '../editing/editing-commands';
import { TableItem } from '../tree/tree-items';
import { AnalysisComparePanel } from '../analysis-history/analysis-compare-panel';
import {
  renderAnomalies,
  summarizeAnomalyDiff,
} from '../analysis-history/analysis-renderers';
import { buildAnomaliesHtml } from './anomalies-html';
import { buildSuiteSectionFor, executeSuiteFix } from '../suite/suite-notes-html';
import { secureWebviewHtml } from '../webview-csp';
import { webviewMessageHandler } from '../webview-message-handler';

/** Builds the related-suite-findings section for a set of anomalies (plan 67 R3). */
function suiteSectionForAnomalies(anomalies: Anomaly[]): Promise<string> {
  const tables = anomalies
    .map((a) => a.table)
    .filter((t): t is string => typeof t === 'string' && t.length > 0);
  return buildSuiteSectionFor({ tables });
}

/** Singleton panel showing anomaly detection results. */
export class AnomaliesPanel {
  private static _currentPanel: AnomaliesPanel | undefined;
  private readonly _panel: vscode.WebviewPanel;
  private readonly _disposables: vscode.Disposable[] = [];
  private _anomalies: Anomaly[];
  private _suiteSection = '';
  private readonly _client: DriftApiClient;
  private readonly _historyStore: AnalysisHistoryStore<Anomaly[]>;

  static async createOrShow(
    anomalies: Anomaly[],
    client: DriftApiClient,
    historyStore: AnalysisHistoryStore<Anomaly[]>,
  ): Promise<void> {
    const column = vscode.ViewColumn.Active;
    const suiteSection = await suiteSectionForAnomalies(anomalies);

    if (AnomaliesPanel._currentPanel) {
      AnomaliesPanel._currentPanel._update(anomalies, suiteSection);
      AnomaliesPanel._currentPanel._panel.reveal(column);
      return;
    }

    const panel = vscode.window.createWebviewPanel(
      'driftAnomalies',
      'Anomaly Detection',
      column,
      { enableScripts: true },
    );
    AnomaliesPanel._currentPanel =
      new AnomaliesPanel(panel, anomalies, client, historyStore, suiteSection);
  }

  private constructor(
    panel: vscode.WebviewPanel,
    anomalies: Anomaly[],
    client: DriftApiClient,
    historyStore: AnalysisHistoryStore<Anomaly[]>,
    suiteSection: string,
  ) {
    this._panel = panel;
    this._anomalies = anomalies;
    this._client = client;
    this._historyStore = historyStore;
    this._suiteSection = suiteSection;

    this._panel.onDidDispose(
      () => this._dispose(), null, this._disposables,
    );
    this._panel.webview.onDidReceiveMessage(
      // Wrapped so a rejected async case (e.g. suiteFix) shows an error toast
      // instead of an unhandled rejection that looks like silent success.
      webviewMessageHandler((msg) => this._handleMessage(msg), 'Anomalies'),
      null,
      this._disposables,
    );
    this._render();
  }

  private _update(anomalies: Anomaly[], suiteSection: string): void {
    this._anomalies = anomalies;
    this._suiteSection = suiteSection;
    this._render();
  }

  private _render(): void {
    this._panel.webview.html = secureWebviewHtml(buildAnomaliesHtml(
      this._anomalies,
      this._historyStore.size,
      this._suiteSection,
    ));
  }

  private async _handleMessage(
    msg: { command: string; fixCommand?: unknown; fixArgs?: unknown },
  ): Promise<void> {
    switch (msg.command) {
      // Cross-tool deep-link (plan 67 R1); re-validated host-side before running.
      case 'suiteFix': {
        await executeSuiteFix(msg);
        break;
      }
      case 'refresh': {
        try {
          const anomalies = await this._client.anomalies();
          this._update(anomalies, await suiteSectionForAnomalies(anomalies));
        } catch (err: unknown) {
          const errMsg = err instanceof Error ? err.message : String(err);
          vscode.window.showErrorMessage(`Refresh failed: ${errMsg}`);
        }
        break;
      }
      case 'generateFixes': {
        // Delegate to the existing generateAnomalyFixes command with current anomalies
        vscode.commands.executeCommand(
          'driftViewer.generateAnomalyFixes',
          { anomalies: this._anomalies.filter((a) => a.severity === 'error') },
        );
        break;
      }
      case 'saveSnapshot': {
        const entry = this._historyStore.save(this._anomalies);
        vscode.window.showInformationMessage(
          `Saved anomaly detection snapshot (${entry.label}).`,
        );
        this._render();
        break;
      }
      case 'compareHistory': {
        AnalysisComparePanel.show(
          'Anomaly Detection',
          this._historyStore.getAll(),
          this._anomalies,
          renderAnomalies,
          summarizeAnomalyDiff,
        );
        break;
      }
      case 'openBulkEdit': {
        try {
          const tables = await this._client.schemaMetadata();
          if (tables.length === 0) {
            void vscode.window.showWarningMessage(
              'No tables returned from the server — cannot open bulk edit.',
            );
            break;
          }
          const pick = await vscode.window.showQuickPick(
            tables.map((t) => ({
              label: t.name,
              description: `${t.rowCount} row(s)`,
            })),
            {
              placeHolder:
                'Choose a table for bulk edit (requires exactly one primary key column)',
            },
          );
          if (!pick) break;
          const meta = tables.find((t) => t.name === pick.label);
          if (!meta) break;
          const item = new TableItem(meta);
          const guard = getSinglePkEditGuardReason(item);
          if (guard) {
            void vscode.window.showWarningMessage(guard);
            break;
          }
          await vscode.commands.executeCommand('driftViewer.editTableData', item);
        } catch (err: unknown) {
          const errMsg = err instanceof Error ? err.message : String(err);
          void vscode.window.showErrorMessage(`Bulk edit: ${errMsg}`);
        }
        break;
      }
    }
  }

  private _dispose(): void {
    AnomaliesPanel._currentPanel = undefined;
    this._panel.dispose();
    for (const d of this._disposables) {
      d.dispose();
    }
  }
}
