/**
 * Singleton webview panel for Database Health Score dashboard.
 * Supports saving snapshots and comparing analysis history.
 */

import * as vscode from 'vscode';
import type { DriftApiClient } from '../api-client';
import type { IHealthScore } from './health-types';
import type { AnalysisHistoryStore } from '../analysis-history/analysis-history-store';
import { AnalysisComparePanel } from '../analysis-history/analysis-compare-panel';
import {
  renderHealthScore,
  summarizeHealthDiff,
} from '../analysis-history/analysis-renderers';
import { buildHealthHtml } from './health-html';
import { readAdvisorSession } from '../refactoring/refactoring-advisor-state';
import { HealthScorer } from './health-scorer';
import { secureWebviewHtml } from '../webview-csp';
import { webviewMessageHandler } from '../webview-message-handler';

/**
 * Command-id prefix this panel may run on a webview's request. The webview
 * renders database-derived text; the CSP stops injected <script> but NOT
 * injected data-* attributes (health-html's own click listener reads
 * dataset.actionCommand off whatever element was clicked). Without this
 * allow-list an escaping miss in a table name or finding message becomes
 * arbitrary command execution instead of an inert rendering bug.
 */
const HEALTH_COMMAND_PREFIX = 'driftViewer.';

/** Singleton panel showing the database health score dashboard. */
export class HealthPanel {
  private static _currentPanel: HealthPanel | undefined;
  private readonly _panel: vscode.WebviewPanel;
  private readonly _disposables: vscode.Disposable[] = [];
  private _score: IHealthScore;
  private readonly _client: DriftApiClient;
  private readonly _historyStore: AnalysisHistoryStore<IHealthScore>;

  static createOrShow(
    score: IHealthScore,
    client: DriftApiClient,
    historyStore: AnalysisHistoryStore<IHealthScore>,
    workspaceState: vscode.Memento,
  ): void {
    const column = vscode.ViewColumn.Beside;

    if (HealthPanel._currentPanel) {
      HealthPanel._currentPanel._update(score);
      HealthPanel._currentPanel._panel.reveal(column);
      return;
    }

    const panel = vscode.window.createWebviewPanel(
      'driftHealthScore',
      'Database Health Score',
      column,
      { enableScripts: true },
    );
    HealthPanel._currentPanel = new HealthPanel(panel, score, client, historyStore, workspaceState);
  }

  private readonly _workspaceState: vscode.Memento;

  private constructor(
    panel: vscode.WebviewPanel,
    score: IHealthScore,
    client: DriftApiClient,
    historyStore: AnalysisHistoryStore<IHealthScore>,
    workspaceState: vscode.Memento,
  ) {
    this._panel = panel;
    this._score = score;
    this._client = client;
    this._historyStore = historyStore;
    this._workspaceState = workspaceState;

    this._panel.onDidDispose(
      () => this._dispose(), null, this._disposables,
    );
    this._panel.webview.onDidReceiveMessage(
      // Wrapped so a failure in the now-async handler (refresh, clipboard)
      // shows an error toast instead of an unhandled rejection.
      webviewMessageHandler((msg) => this._handleMessage(msg), 'Health score'),
      null,
      this._disposables,
    );
    this._render();
  }

  private _update(score: IHealthScore): void {
    this._score = score;
    this._panel.title = 'Database Health Score';
    this._render();
  }

  private _render(): void {
    const advisor = readAdvisorSession(this._workspaceState);
    this._panel.webview.html = secureWebviewHtml(buildHealthHtml(
      this._score,
      this._historyStore.size,
      advisor,
    ));
  }

  // Async so refresh/clipboard promises are awaited and their rejections reach
  // webviewMessageHandler rather than being dropped.
  private async _handleMessage(
    msg: { command: string; id?: string; actionCommand?: string; args?: unknown },
  ): Promise<void> {
    switch (msg.command) {
      case 'refresh':
        await this._refresh();
        break;
      case 'openCommand':
        void this._runPanelCommand(msg.id);
        break;
      case 'copyReport':
        await vscode.env.clipboard.writeText(
          JSON.stringify(this._score, null, 2),
        );
        break;
      case 'executeAction':
        void this._runPanelCommand(msg.actionCommand, msg.args);
        break;
      case 'saveSnapshot': {
        const entry = this._historyStore.save(this._score);
        vscode.window.showInformationMessage(
          `Saved health score snapshot (${entry.label}).`,
        );
        this._render();
        break;
      }
      case 'compareHistory': {
        AnalysisComparePanel.show(
          'Health Score',
          this._historyStore.getAll(),
          this._score,
          renderHealthScore,
          summarizeHealthDiff,
        );
        break;
      }
    }
  }

  /**
   * Runs a command id requested by the webview only if it is a string under
   * the driftViewer. prefix AND actually registered (mirrors executeSuiteFix).
   * Rejections are logged so a legitimate new action that forgets the prefix
   * fails loudly in the console rather than silently doing nothing.
   * [args] arrives as JSON from the webview; it is omitted when absent so
   * commands never receive a spurious undefined argument.
   */
  private async _runPanelCommand(id: unknown, args?: unknown): Promise<void> {
    if (typeof id !== 'string' || !id.startsWith(HEALTH_COMMAND_PREFIX)) {
      console.warn(`[HealthPanel] Rejected webview command outside ${HEALTH_COMMAND_PREFIX}*:`, id);
      return;
    }
    const registered = await vscode.commands.getCommands(true);
    if (!registered.includes(id)) {
      console.warn(`[HealthPanel] Rejected unregistered webview command: ${id}`);
      return;
    }
    // undefined args must not become an explicit extra argument.
    if (args === undefined) {
      await vscode.commands.executeCommand(id);
    } else {
      await vscode.commands.executeCommand(id, args);
    }
  }

  private async _refresh(): Promise<void> {
    try {
      const scorer = new HealthScorer();
      const score = await scorer.compute(this._client, this._workspaceState);
      this._update(score);
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      vscode.window.showErrorMessage(`Health score refresh failed: ${msg}`);
    }
  }

  private _dispose(): void {
    HealthPanel._currentPanel = undefined;
    this._panel.dispose();
    for (const d of this._disposables) {
      d.dispose();
    }
  }
}
