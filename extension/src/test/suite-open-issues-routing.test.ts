import * as assert from 'assert';
import { routeIssuesCategory } from '../suite/suite-commands';

// Regression: the router once handled only 2 of the 8 canonical categories.
// This table pins every canonical value so taxonomy and router cannot drift.
describe('routeIssuesCategory', () => {
  const dashboard = 'driftViewer.openDashboard';

  it('routes categories that have a dedicated view', () => {
    assert.strictEqual(routeIssuesCategory('performance').command, 'driftViewer.showIndexSuggestions');
    assert.strictEqual(routeIssuesCategory('data').command, 'driftViewer.showAnomalies');
    for (const c of ['drift', 'schema', 'other']) {
      const r = routeIssuesCategory(c);
      assert.strictEqual(r.command, 'driftViewer.openDriftHealth', c);
      assert.strictEqual(r.passthrough, false, c);
    }
  });

  it('sends sibling-only categories to the dashboard as logged passthroughs', () => {
    for (const c of ['security', 'crash', 'a11y', 'bogus']) {
      const r = routeIssuesCategory(c);
      assert.strictEqual(r.command, dashboard, c);
      assert.strictEqual(r.passthrough, true, c);
    }
  });

  it('opens the dashboard silently when no category is given', () => {
    const r = routeIssuesCategory(undefined);
    assert.strictEqual(r.command, dashboard);
    assert.strictEqual(r.passthrough, false);
  });
});
