# BUG: Lint clutter: unused code and style nitpicks in the extension

**Status: Open**

Severity: Low (cleanup)

Lint output as reported by the tool. None of these is a confirmed defect.

Lint command:

```bash
cd D:/src/saropa_drift_advisor/extension
npm run lint
```

Paths are relative to `extension/`.

## 1. Unused variables and imports (49)

Remove them in code. Greying them out in the editor is not enough.

- [ ] `src/comparator/compare-form-panel.ts:9` `TableItem`
- [ ] `src/dashboard/panel/widget-crud.ts:12` `findNextGridX`
- [ ] `src/dashboard/panel/widget-crud.ts:12` `findNextGridY`
- [ ] `src/dashboard/panel/widget-crud.ts:12` `generateId`
- [ ] `src/dashboard/widgets/data-widgets.ts:5` `DriftApiClient`
- [ ] `src/dashboard/widgets/monitoring-widgets.ts:5` `DriftApiClient`
- [ ] `src/dashboard/widgets/query-widgets.ts:5` `DriftApiClient`
- [ ] `src/debug/debug-vm-connect.ts:6` `vscode`
- [ ] `src/debug/log-capture-bridge.ts:67` `cfg`
- [ ] `src/diagnostics/codes/index.ts:9` `SQL_RESERVED_WORDS`
- [ ] `src/diagnostics/codes/index.ts:9` `isSnakeCase`
- [ ] `src/diagnostics/codes/index.ts:9` `isSqlReservedWord`
- [ ] `src/diagnostics/providers/schema-provider.ts:12` `IDartFileInfo`
- [ ] `src/engines/schema-intelligence.ts:14` `TableMetadata`
- [ ] `src/extension-activation-autocapture-recommender.ts:6` `DriftApiClient`
- [ ] `src/import/clipboard-import-html.ts:11` `ImportStrategy`
- [ ] `src/import/clipboard-import-html.ts:266` `table`
- [ ] `src/import/clipboard-import-panel.ts:18` `IColumnMapping`
- [ ] `src/import/clipboard-import-panel.ts:19` `IImportOptions`
- [ ] `src/import/clipboard-parser.ts:6` `ClipboardFormat`
- [ ] `src/import/import-executor.ts:22` `IConflictPreview`
- [ ] `src/import/import-executor.ts:25` `IRowError`
- [ ] `src/import/import-executor.ts:27` `IValidationResult`
- [ ] `src/import/import-fk-validator.ts:24` `mapping`
- [ ] `src/import/import-validator.ts:19` `TableMetadata`
- [ ] `src/import/import-validator.ts:22` `IColumnMapping`
- [ ] `src/narrator/data-narrator.ts:8` `TableMetadata`
- [ ] `src/rollback/rollback-generator.ts:19` `extractColumnName`
- [ ] `src/server-discovery-state-updater.ts:14` `BACKOFF_THRESHOLD`
- [ ] `src/tasks/health-check-runner.ts:3` `toGrade`
- [ ] `src/tasks/health-link-provider.ts:27` `link`
- [ ] `src/test/compliance-checker.test.ts:4` `makeDartTable`
- [ ] `src/test/diagnostic-manager-column-name-exclusions.test.ts:3` `vscode`
- [ ] `src/test/diagnostic-manager-exclusions.test.ts:3` `vscode`
- [ ] `src/test/diagnostic-manager-refresh.test.ts:3` `vscode`
- [ ] `src/test/diagnostic-manager.test.ts:3` `vscode`
- [ ] `src/test/health-check-runner.test.ts:57` `code`
- [ ] `src/test/health-check-runner.test.ts:69` `code`
- [ ] `src/test/health-check-runner.test.ts:83` `code`
- [ ] `src/test/health-check-runner.test.ts:102` `code`
- [ ] `src/test/import-test-helpers.ts:16` `inTransaction`
- [ ] `src/test/index-suggestions-panel.test.ts:9` `messageMock`
- [ ] `src/test/invariant-diagnostics.test.ts:6` `MockDiagnosticCollection`
- [ ] `src/test/invariant-diagnostics.test.ts:10` `workspace`
- [ ] `src/test/sampling-engine.test.ts:247` `result`
- [ ] `src/test/sql-notebook-panel.test.ts:11` `IQueryHistoryEntry`
- [ ] `src/test/widget-data-fetcher-batch.test.ts:4` `getDefaultWidgetConfig`
- [ ] `src/tree/drift-tree-children.ts:5` `TableMetadata`
- [ ] `src/workspace-setup/add-package.ts:196` `pubGetOk`

## 2. Style nitpicks (21)

### no-useless-escape (7)

- [ ] `src/migration-gen/schema-verifier-codegen.ts:41`
- [ ] `src/migration-gen/schema-verifier-codegen.ts:52` (x2)
- [ ] `src/test/raw-sql-parser.test.ts:141`
- [ ] `src/test/raw-sql-parser.test.ts:151`
- [ ] `src/test/raw-sql-parser.test.ts:178`
- [ ] `src/test/raw-sql-parser.test.ts:189`

### no-useless-spread (5)

- [ ] `src/editing/apply-order.ts:53`
- [ ] `src/test/tree-button-troubleshooting.test.ts:29`
- [ ] `src/test/tree-button-troubleshooting.test.ts:38`
- [ ] `src/test/vscode-mock-extras.ts:34`
- [ ] `src/test/vscode-mock-extras.ts:38`

### no-redundant-type-constituents (2)

- [ ] `src/editing/sqlite-cell-value.ts:86`
- [ ] `src/test/suite-diagnostics-mirror.test.ts:20`

### unbound-method (5)

- [ ] `src/debug/debug-commands-vm.ts:133`
- [ ] `src/debug/debug-commands-vm.ts:148`
- [ ] `src/debug/debug-commands-vm.ts:178`
- [ ] `src/mutation-stream/mutation-stream-view-row.ts:35`
- [ ] `src/terminal/drift-terminal-link-provider.ts:110`

### prefer-string-starts-ends-with (2)

- [ ] `src/query-builder/query-builder-core-parse.ts:99`
- [ ] `src/query-builder/query-builder-core-parse.ts:100`
