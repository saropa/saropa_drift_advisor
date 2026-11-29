# BUG (localization): Coverage notice reports 0% menus and states that the database viewer is fully localized

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_coverage_notice_claims_viewer_fully_localized`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_coverage_notice_claims_viewer_fully_localized.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_coverage_notice_claims_viewer_fully_localized.md`)
- File: `extension/src/l10n/nls-coverage-data.ts` (line ~15); `coverage-notice.ts` (~126, ~157); `strings-host.ts` (~54-55) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

`NLS_COVERAGE` is empty, so every translated display language reads 0%, and the notice tells the user the database viewer itself is fully localized while the web catalogs carry known damage. The notice should state only measured facts.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #7.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
