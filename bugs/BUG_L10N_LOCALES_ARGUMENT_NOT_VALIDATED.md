# BUG (localization): --locales on translate and import accepts any tag and creates new bundle files

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_locales_argument_not_validated`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_locales_argument_not_validated.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_locales_argument_not_validated.md`)
- File: `scripts/modules/l10n/cli.py` (lines ~37-41, ~213) in `saropa_drift_advisor`
- Locales: any
- Severity: Medium

## Summary

Only the interactive menu validates locale tags. The flag path accepts a typo and writes new `bundle.l10n.<tag>.json` and `web.<tag>.json` files, spending a translation run on it.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #21.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
