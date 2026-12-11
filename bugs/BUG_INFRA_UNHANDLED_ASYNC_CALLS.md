# BUG: Failures of some async calls in the extension can go unnoticed

**Status: Open**

Created: 2026-12-11
Component: Extension
File: multiple files under `extension/src/` (listed below)
Severity: Low (unverified; none of these is a confirmed bug)

---

## Summary

The linter reports 37 places where a promise is not awaited or handled (31 `no-floating-promises`), or is passed where no promise is expected (6 `no-misused-promises`). If such a call fails, the failure can go unnoticed. Each place should be checked and its failure handled, or deliberately ignored.

---

## Steps to Reproduce

```bash
cd extension
npm run lint
```

Look for `typescript(no-floating-promises)` and `typescript(no-misused-promises)` in the output.

---

## Findings

Paths are relative to `extension/`.

### typescript/no-floating-promises (31)

- [ ] `src/compare/compare-panel.ts:77` no-floating-promises
- [ ] `src/dashboard/dashboard-panel.ts:136` no-floating-promises
- [ ] `src/dashboard/dashboard-panel.ts:137` no-floating-promises
- [ ] `src/dashboard/dashboard-panel.ts:154` no-floating-promises
- [ ] `src/dashboard/dashboard-panel.ts:155` no-floating-promises
- [ ] `src/data-breakpoint/data-breakpoint-provider.ts:116` no-floating-promises
- [ ] `src/debug/debug-commands-vm.ts:81` no-floating-promises
- [ ] `src/diagnostics/diagnostic-manager.ts:261` no-floating-promises
- [ ] `src/diagnostics/diagnostic-manager.ts:273` no-floating-promises
- [ ] `src/editing/editing-commands.ts:89` no-floating-promises
- [ ] `src/editing/editing-commands.ts:102` no-floating-promises
- [ ] `src/extension-activation-event-wiring.ts:63` no-floating-promises
- [ ] `src/extension-activation-event-wiring.ts:225` no-floating-promises
- [ ] `src/extension-diagnostics.ts:125` no-floating-promises
- [ ] `src/panel.ts:60` no-floating-promises
- [ ] `src/panel.ts:66` no-floating-promises
- [ ] `src/panel.ts:138` no-floating-promises
- [ ] `src/panel.ts:161` no-floating-promises
- [ ] `src/query-cost/query-cost-panel.ts:124` no-floating-promises
- [ ] `src/query-cost/query-cost-panel.ts:128` no-floating-promises
- [ ] `src/schema-diff/schema-diff-panel.ts:100` no-floating-promises
- [ ] `src/snippets/snippet-library-panel.ts:51` no-floating-promises
- [ ] `src/snippets/snippet-library-panel.ts:83` no-floating-promises
- [ ] `src/tasks/health-check-runner.ts:19` no-floating-promises
- [ ] `src/test/drift-tree-provider-concurrency.test.ts:37` no-floating-promises
- [ ] `src/test/drift-tree-provider-concurrency.test.ts:64` no-floating-promises
- [ ] `src/test/drift-tree-provider-concurrency.test.ts:65` no-floating-promises
- [ ] `src/test/drift-tree-provider-concurrency.test.ts:66` no-floating-promises
- [ ] `src/test/drift-tree-provider-concurrency.test.ts:113` no-floating-promises
- [ ] `src/tree/tree-commands.ts:43` no-floating-promises
- [ ] `src/tree/tree-commands.ts:54` no-floating-promises

### typescript/no-misused-promises (6)

- [ ] `src/annotations/annotation-commands.ts:192` no-misused-promises
- [ ] `src/debug/performance-tree-provider.ts:70` no-misused-promises
- [ ] `src/er-diagram/er-diagram-commands.ts:27` no-misused-promises
- [ ] `src/generation-watcher.ts:137` no-misused-promises
- [ ] `src/schema-timeline/schema-tracker.ts:26` no-misused-promises
- [ ] `src/server-discovery-core.ts:255` no-misused-promises
