# BUG (localization): Interactive l10n menu starts machine translation of all 10 locales on Enter, EOF or Ctrl+C

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_menu_default_starts_translation`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_menu_default_starts_translation.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_menu_default_starts_translation.md`)
- File: `scripts/modules/l10n/cli.py` (lines ~76-90, ~176-207); `scripts/modules/display.py` (~244, ~287-291) in `saropa_drift_advisor`
- Locales: all 10
- Severity: Critical

## Summary

With translation work outstanding, the menu default is `3` (translate gaps, all locales) or `5` (upgrade). Enter, EOF and Ctrl+C return that default, and choices 3-6 call `run_translate_action(..., confirmed=True)`. A keystroke meant to accept nothing, or to cancel, starts a machine-translation run. The default and the EOF answer should be a non-translating choice, and a run should need an explicit typed confirmation.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #1.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
