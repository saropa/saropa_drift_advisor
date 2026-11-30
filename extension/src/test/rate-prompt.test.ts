import * as assert from 'node:assert';

import { maybeShowRatePrompt } from '../rate-prompt';
import { dialogMock } from './vscode-mock-dialog';
import { messageMock } from './vscode-mock-message';
import { t } from '../l10n';

/** Minimal in-memory globalState stand-in; records the shown flag at message time. */
function fakeContext(seed: Record<string, boolean> = {}): { ctx: any; store: Map<string, unknown> } {
  const store = new Map<string, unknown>(Object.entries(seed));
  const ctx = {
    globalState: {
      get: <T>(k: string, d: T): T => (store.has(k) ? (store.get(k) as T) : d),
      update: async (k: string, v: unknown): Promise<void> => { store.set(k, v); },
    },
  };
  return { ctx, store };
}

describe('rate-prompt maybeShowRatePrompt', () => {
  beforeEach(() => {
    dialogMock.reset();
    messageMock.infos.length = 0;
  });

  it('does not show if already shown', async () => {
    const { ctx } = fakeContext({ 'driftViewer.rate.shown': true });
    await maybeShowRatePrompt(ctx);
    assert.strictEqual(messageMock.infos.length, 0);
  });

  it('does not show if legacy dismissed flag is set', async () => {
    const { ctx } = fakeContext({ 'driftViewer.rate.dismissed': true });
    await maybeShowRatePrompt(ctx);
    assert.strictEqual(messageMock.infos.length, 0);
  });

  it('sets the shown flag and shows the message once', async () => {
    const { ctx, store } = fakeContext();
    await maybeShowRatePrompt(ctx);
    assert.strictEqual(store.get('driftViewer.rate.shown'), true);
    assert.strictEqual(messageMock.infos.length, 1);
    assert.strictEqual(messageMock.infos[0], t('host.rate.message'));
    // A second activation must not show it again.
    await maybeShowRatePrompt(ctx);
    assert.strictEqual(messageMock.infos.length, 1);
  });

  it('shows the message text; button labels are the two store buttons', () => {
    // Message/buttons come from l10n; assert the spec text is what t() returns.
    assert.strictEqual(
      t('host.rate.message'),
      'Finding Saropa Drift helpful? A quick rating or review helps other developers find it, and it really motivates the people building it. Every one counts!',
    );
    assert.strictEqual(t('host.rate.marketplace'), 'Rate on Marketplace');
    assert.strictEqual(t('host.rate.openVsx'), 'Rate on Open VSX');
  });
});
