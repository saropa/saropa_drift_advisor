/**
 * Singleton webview panel for Index Suggestions.
 * Replaces the old showQuickPick-based display with a full rich table.
 * Supports saving snapshots and comparing analysis history.
 */

import * as vscode from 'vscode';
import type { DriftApiClient } from '../api-client';
import type { IndexSuggestion } from '../api-types';
import type { AnalysisHistoryStore } from '../analysis-history/analysis-history-store';
import { AnalysisComparePanel } from '../analysis-history/analysis-compare-panel';
import {
  renderIndexSuggestions,
  summarizeIndexDiff,
} from '../analysis-history/analysis-renderers';
import { buildIndexSuggestionsHtml } from './index-suggestions-html';
import { buildSuiteSectionFor, executeSuiteFix } from '../suite/suite-notes-html';
import { secureWebviewHtml } from '../webview-csp';
import { webviewMessageHandler } from '../webview-message-handler';

/** Singleton panel showing index suggestions in a rich table. */
export class IndexSuggestionsPanel {
  private static _currentPanel: IndexSuggestionsPanel | undefined;
  private readonly _panel: vscode.WebviewPanel;
  private readonly _disposables: vscode.Disposable[] = [];
  private _suggestions: IndexSuggestion[];
  private _suiteSection = '';
  private readonly _client: DriftApiClient;
  private readonly _historyStore: AnalysisHistoryStore<IndexSuggestion[]>;

  static async createOrShow(
    suggestions: IndexSuggestion[],
    client: DriftApiClient,
    historyStore: AnalysisHistoryStore<IndexSuggestion[]>,
  ): Promise<void> {
    const column = vscode.ViewColumn.Active;
    // Related findings from the sibling tools for these tables (plan 67 R3).
    const suiteSection = await buildSuiteSectionFor({
      tables: suggestions.map((s) => s.table),
    });

    if (IndexSuggestionsPanel._currentPanel) {
      IndexSuggestionsPanel._currentPanel._update(suggestions, suiteSection);
      IndexSuggestionsPanel._currentPanel._panel.reveal(column);
      return;
    }

    const panel = vscode.window.createWebviewPanel(
      'driftIndexSuggestions',
      'Index Suggestions',
      column,
      { enableScripts: true },
    );
    IndexSuggestionsPanel._currentPanel =
      new IndexSuggestionsPanel(panel, suggestions, client, historyStore, suiteSection);
  }

  private constructor(
    panel: vscode.WebviewPanel,
    suggestions: IndexSuggestion[],
    client: DriftApiClient,
    historyStore: AnalysisHistoryStore<IndexSuggestion[]>,
    suiteSection: string,
  ) {
    this._panel = panel;
    this._suggestions = suggestions;
    this._client = client;
    this._historyStore = historyStore;
    this._suiteSection = suiteSection;

    this._panel.onDidDispose(
      () => this._dispose(), null, this._disposables,
    );
    this._panel.webview.onDidReceiveMessage(
      // Wrapped so a failed export write or clipboard copy shows an error
      // toast instead of an unhandled rejection that looks like success.
      webviewMessageHandler((msg) => this._handleMessage(msg), 'Index suggestions'),
      null,
      this._disposables,
    );
    this._render();
  }

  private _update(suggestions: IndexSuggestion[], suiteSection: string): void {
    this._suggestions = suggestions;
    this._suiteSection = suiteSection;
    this._render();
  }

  private _render(): void {
    this._panel.webview.html = secureWebviewHtml(buildIndexSuggestionsHtml(
      this._suggestions,
      this._historyStore.size,
      this._suiteSection,
    ));
  }

  private async _handleMessage(
    msg: {
      command: string;
      index?: number;
      indexes?: number[];
      fixCommand?: unknown;
      fixArgs?: unknown;
    },
  ): Promise<void> {
    switch (msg.command) {
      // Cross-tool deep-link (plan 67 R1); re-validated host-side before running.
      case 'suiteFix':
        await executeSuiteFix(msg);
        break;
      case 'copySingle': {
        if (msg.index !== undefined && this._suggestions[msg.index]) {
          await vscode.env.clipboard.writeText(this._suggestions[msg.index].sql);
          vscode.window.showInformationMessage('Copied CREATE INDEX SQL to clipboard.');
        }
        break;
      }
      case 'copySelected': {
        const indexes = msg.indexes ?? [];
        const sql = indexes
          .filter((i) => this._suggestions[i])
          .map((i) => this._suggestions[i].sql)
          .join('\n');
        if (sql) {
          await vscode.env.clipboard.writeText(sql);
          vscode.window.showInformationMessage(
            `Copied ${indexes.length} CREATE INDEX statement(s) to clipboard.`,
          );
        }
        break;
      }
      case 'copyAll': {
        const allSql = this._suggestions.map((s) => s.sql).join('\n');
        await vscode.env.clipboard.writeText(allSql);
        vscode.window.showInformationMessage(
          `Copied ${this._suggestions.length} CREATE INDEX statement(s) to clipboard.`,
        );
        break;
      }
      case 'exportAnalysis': {
        await this._exportAnalysis();
        break;
      }
      case 'createAll': {
        // Delegate to the existing createAllIndexes command
        vscode.commands.executeCommand(
          'driftViewer.createAllIndexes',
          { indexes: this._suggestions },
        );
        break;
      }
      case 'saveSnapshot': {
        const entry = this._historyStore.save(this._suggestions);
        vscode.window.showInformationMessage(
          `Saved index suggestions snapshot (${entry.label}).`,
        );
        // Re-render to update the history count badge
        this._render();
        break;
      }
      case 'compareHistory': {
        AnalysisComparePanel.show(
          'Index Suggestions',
          this._historyStore.getAll(),
          this._suggestions,
          renderIndexSuggestions,
          summarizeIndexDiff,
        );
        break;
      }
    }
  }

  /** Export the full analysis as JSON, CSV, or Markdown via quick-pick. */
  private async _exportAnalysis(): Promise<void> {
    const format = await vscode.window.showQuickPick(
      ['JSON', 'CSV', 'Markdown'],
      { placeHolder: 'Export format for index suggestions' },
    );
    if (!format) {
      return;
    }

    let text: string;
    if (format === 'JSON') {
      text = JSON.stringify(this._suggestions, null, 2);
    } else if (format === 'CSV') {
      // CSV header + rows
      const header = 'table,column,priority,reason,sql';
      const rows = this._suggestions.map((s) => {
        const csvEsc = (v: string) => {
          if (v.includes(',') || v.includes('"') || v.includes('\n')) {
            return '"' + v.replace(/"/g, '""') + '"';
          }
          return v;
        };
        return [s.table, s.column, s.priority, s.reason, s.sql]
          .map(csvEsc).join(',');
      });
      text = header + '\n' + rows.join('\n');
    } else {
      // Markdown table — escape backslashes (Markdown's own escape char, so
      // it must go first or it would combine with the escaped pipe below and
      // re-open the cell), pipes, and newlines to avoid breaking columns.
      const mdEsc = (v: string) =>
        v.replace(/\\/g, '\\\\').replace(/\|/g, '\\|').replace(/\r?\n/g, ' ');
      // Inside a backtick code span Markdown does not process backslash
      // escapes, so doubling a backslash there would render it doubled. GFM
      // still splits table cells on `|` before inline parsing, so pipes (and
      // newlines) must be escaped but backslashes left alone.
      const mdCodeEsc = (v: string) => v.replace(/\|/g, '\\|').replace(/\r?\n/g, ' ');
      const lines = [
        '| Table | Column | Priority | Reason | SQL |',
        '|-------|--------|----------|--------|-----|',
        ...this._suggestions.map((s) =>
          `| ${mdEsc(s.table)} | ${mdEsc(s.column)} | ${s.priority} | ${mdEsc(s.reason)} | \`${mdCodeEsc(s.sql)}\` |`,
        ),
      ];
      text = lines.join('\n');
    }

    const dest = await vscode.window.showQuickPick(
      ['Copy to clipboard', 'Save to file'],
      { placeHolder: 'Where to export?' },
    );
    if (!dest) {
      return;
    }

    if (dest === 'Copy to clipboard') {
      await vscode.env.clipboard.writeText(text);
      vscode.window.showInformationMessage(
        `Copied ${this._suggestions.length} index suggestion(s) as ${format}.`,
      );
    } else {
      const extMap: Record<string, string> = { JSON: 'json', CSV: 'csv', Markdown: 'md' };
      const uri = await vscode.window.showSaveDialog({
        defaultUri: vscode.Uri.file(`index-suggestions.${extMap[format]}`),
        filters: { [format]: [extMap[format]] },
      });
      if (uri) {
        await vscode.workspace.fs.writeFile(uri, Buffer.from(text, 'utf-8'));
        vscode.window.showInformationMessage(`Saved index suggestions to ${uri.fsPath}`);
      }
    }
  }

  private _dispose(): void {
    IndexSuggestionsPanel._currentPanel = undefined;
    this._panel.dispose();
    for (const d of this._disposables) {
      d.dispose();
    }
  }
}
