/**
 * Panel shell-load tests: auth header, loopback gate, HTTP status handling.
 * Separate from panel.test.ts to keep that file from growing further.
 */
import * as assert from 'assert';
import * as sinon from 'sinon';
import * as vscode from 'vscode';
import { DriftViewerPanel } from '../panel';
import {
  latestPanel, setupPanelTest, settle, titledHtml, htmlResponse,
} from './panel.test-helpers';

describe('DriftViewerPanel shell load (auth + status)', () => {
  let fetchStub: ReturnType<typeof setupPanelTest>;
  let cfgStub: sinon.SinonStub | undefined;

  /** Makes `driftViewer.authToken` return the given token. */
  function setToken(token: string): void {
    cfgStub = sinon.stub(vscode.workspace, 'getConfiguration').returns({
      get: (_k: string, d?: unknown) => (_k === 'authToken' ? token : d),
      update: async () => { /* no-op */ },
    } as any);
  }

  /** Reads the Authorization header from the first fetch call, if any. */
  function sentAuth(): string | undefined {
    const init = fetchStub.firstCall.args[1] as { headers?: Record<string, string> };
    return init?.headers?.['Authorization'];
  }

  beforeEach(() => { fetchStub = setupPanelTest(); });
  afterEach(() => { cfgStub?.restore(); cfgStub = undefined; fetchStub.restore(); });

  it('sends the Bearer token to a loopback host', async () => {
    setToken('s3cret');
    fetchStub.resolves(htmlResponse(titledHtml));
    DriftViewerPanel.createOrShow('127.0.0.1', 8642);
    await settle();
    assert.strictEqual(sentAuth(), 'Bearer s3cret');
  });

  it('never sends the token to a non-loopback host', async () => {
    setToken('s3cret');
    fetchStub.resolves(htmlResponse(titledHtml));
    DriftViewerPanel.createOrShow('192.168.1.50', 8642);
    await settle();
    assert.strictEqual(sentAuth(), undefined);
  });

  it('shows the Retry page with an authToken hint on 401', async () => {
    fetchStub.resolves(new Response('{"error":"Unauthorized"}', { status: 401 }));
    DriftViewerPanel.createOrShow('127.0.0.1', 8642);
    await settle();
    const html = latestPanel().webview.html;
    assert.ok(html.includes('Cannot connect'), 'error page, not the 401 body');
    assert.ok(html.includes('driftViewer.authToken'), 'names the setting');
    assert.ok(html.includes('Retry'), 'has Retry button');
  });

  it('shows the Retry page with the status on a 500', async () => {
    fetchStub.resolves(new Response('boom', { status: 500 }));
    DriftViewerPanel.createOrShow('127.0.0.1', 8642);
    await settle();
    const html = latestPanel().webview.html;
    assert.ok(html.includes('HTTP 500'));
    assert.ok(!html.includes('driftViewer.authToken'));
  });
});
