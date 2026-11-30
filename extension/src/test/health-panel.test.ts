/**
 * Tests for HealthPanel (create/show, reuse, copyReport).
 */

import * as assert from 'assert';
import * as sinon from 'sinon';
import { HealthPanel } from '../health/health-panel';
import { resetMocks, createdPanels, clipboardMock, MockMemento, commands } from './vscode-mock';
import { makeClient, makeHistoryStore } from './fixtures/health-test-fixtures';

describe('HealthPanel', () => {
  beforeEach(() => {
    resetMocks();
    (HealthPanel as any)._currentPanel = undefined;
  });

  afterEach(() => {
    sinon.restore();
  });

  it('should create a webview panel with health HTML', () => {
    const score = {
      overall: 87,
      grade: 'B+',
      metrics: [
        {
          name: 'Index Coverage',
          key: 'indexCoverage' as const,
          score: 100,
          grade: 'A+',
          weight: 0.25,
          summary: '0/0 FK columns indexed',
          details: [],
        },
      ],
      recommendations: [],
    };
    const client = makeClient();
    HealthPanel.createOrShow(score, client, makeHistoryStore(), new MockMemento());

    assert.strictEqual(createdPanels.length, 1);
    const html = createdPanels[0].webview.html;
    assert.ok(html.includes('Database Health Score'));
    assert.ok(html.includes('B+'));
    assert.ok(html.includes('87/100'));
  });

  it('should reuse existing panel on second call', () => {
    const score = { overall: 90, grade: 'A-', metrics: [], recommendations: [] };
    const client = makeClient();
    HealthPanel.createOrShow(score, client, makeHistoryStore(), new MockMemento());
    HealthPanel.createOrShow(score, client, makeHistoryStore(), new MockMemento());

    assert.strictEqual(createdPanels.length, 1);
  });

  it('should copy report on copyReport message', () => {
    const score = { overall: 85, grade: 'B', metrics: [], recommendations: [] };
    const client = makeClient();
    HealthPanel.createOrShow(score, client, makeHistoryStore(), new MockMemento());

    clipboardMock.reset();
    createdPanels[0].webview.simulateMessage({ command: 'copyReport' });
    assert.ok(clipboardMock.text.includes('"overall": 85'));
  });

  /** Opens a panel and returns it for message simulation. */
  function openPanel() {
    const score = { overall: 85, grade: 'B', metrics: [], recommendations: [] };
    HealthPanel.createOrShow(score, makeClient(), makeHistoryStore(), new MockMemento());
    return createdPanels[0];
  }

  /** Lets the async command guard settle. */
  const flush = () => new Promise((r) => setTimeout(r, 0));

  it('runs registered driftViewer.* commands from executeAction', async () => {
    const hits: unknown[][] = [];
    commands.registerCommand('driftViewer.testOk', (...a: unknown[]) => { hits.push(a); });
    openPanel().webview.simulateMessage({
      command: 'executeAction', actionCommand: 'driftViewer.testOk', args: { t: 1 },
    });
    await flush();
    assert.deepStrictEqual(hits, [[{ t: 1 }]]);
  });

  it('rejects non-driftViewer commands from executeAction and openCommand', async () => {
    const hits: string[] = [];
    commands.registerCommand('workbench.action.closeWindow', () => { hits.push('x'); });
    const panel = openPanel();
    panel.webview.simulateMessage({
      command: 'executeAction', actionCommand: 'workbench.action.closeWindow',
    });
    panel.webview.simulateMessage({ command: 'openCommand', id: 'workbench.action.closeWindow' });
    await flush();
    assert.deepStrictEqual(hits, []);
  });

  it('ignores unregistered driftViewer.* ids and non-string ids', async () => {
    const panel = openPanel();
    panel.webview.simulateMessage({ command: 'openCommand', id: 'driftViewer.nope' });
    panel.webview.simulateMessage({ command: 'openCommand', id: 42 });
    await flush();
  });
});
