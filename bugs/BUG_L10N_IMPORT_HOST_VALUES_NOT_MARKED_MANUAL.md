# BUG (localization): Hand-imported host translations get no manual provenance and are overwritten by the upgrade pass

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_import_host_values_not_marked_manual`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_import_host_values_not_marked_manual.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_import_host_values_not_marked_manual.md`)
- File: `scripts/modules/l10n/actions.py` (lines ~123-128); `scopes.py` (~57); `provenance.py` (~77) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

`import` records `manual` provenance for the web surface only. Hand-written host values stay untracked or keep an `nllb` record, so the low-quality upgrade replaces them with machine output. Every imported value should be protected.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #3.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
