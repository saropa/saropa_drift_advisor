// Regression tests for the slow-query threshold plumbing: the extension must
// send ?slowThresholdMs= so the server and the setting agree on "slow".
import * as assert from 'assert';
import { httpPerformance } from '../api-client-http-analytics';
import { DEFAULT_SLOW_QUERY_THRESHOLD_MS, getSlowQueryThresholdMs } from '../slow-query-threshold';

describe('slow query threshold', () => {
  const realFetch = globalThis.fetch;
  let url = '';
  beforeEach(() => {
    globalThis.fetch = (async (u: unknown) => {
      url = String(u);
      return { ok: true, status: 200, json: async () => ({}) } as Response;
    }) as typeof fetch;
  });
  afterEach(() => { globalThis.fetch = realFetch; });

  it('appends slowThresholdMs when provided', async () => {
    await httpPerformance('http://h', {}, 2000);
    assert.ok(url.endsWith('/api/analytics/performance?slowThresholdMs=2000'), url);
  });

  it('omits the query string when not provided', async () => {
    await httpPerformance('http://h', {});
    assert.ok(url.endsWith('/api/analytics/performance'), url);
  });

  it('defaults to the canonical 100 ms', () => {
    assert.strictEqual(DEFAULT_SLOW_QUERY_THRESHOLD_MS, 100);
    assert.strictEqual(getSlowQueryThresholdMs(), 100);
  });
});
