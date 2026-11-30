/**
 * Tests for webviewMessageHandler: a rejected or throwing handler must surface
 * as an error toast (previously an unhandled rejection with no user outcome),
 * and a healthy handler must not toast.
 */

import * as assert from 'assert';
import { messageMock, resetMocks } from './vscode-mock';
import { webviewMessageHandler } from '../webview-message-handler';

/** Lets the wrapper's promise chain settle before asserting. */
const settle = () => new Promise<void>((r) => setTimeout(r, 0));

describe('webviewMessageHandler', () => {
  beforeEach(() => { resetMocks(); messageMock.reset(); });

  it('shows an error toast when an async handler rejects', async () => {
    webviewMessageHandler<string>(async () => {
      throw new Error('EPERM: operation not permitted');
    }, 'Index suggestions')('exportAnalysis');
    await settle();
    assert.deepStrictEqual(messageMock.errors, [
      'Index suggestions: EPERM: operation not permitted',
    ]);
  });

  it('shows an error toast when a sync handler throws', async () => {
    webviewMessageHandler<string>(() => {
      throw new Error('boom');
    }, 'Health score')('x');
    await settle();
    assert.deepStrictEqual(messageMock.errors, ['Health score: boom']);
  });

  it('does not toast when the handler succeeds', async () => {
    let got = '';
    webviewMessageHandler<string>(async (m) => { got = m; }, 'Panel')('ok');
    await settle();
    assert.strictEqual(got, 'ok');
    assert.strictEqual(messageMock.errors.length, 0);
  });
});
