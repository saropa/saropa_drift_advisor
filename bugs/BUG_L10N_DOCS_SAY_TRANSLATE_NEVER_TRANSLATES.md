# BUG (localization): Docs and help say translate performs no machine translation, but --confirm-translate calls the engines

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_docs_say_translate_never_translates`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_docs_say_translate_never_translates.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_docs_say_translate_never_translates.md`)
- File: `scripts/translate_l10n.py` (line ~24); `scripts/modules/l10n/cli.py` (~68); `actions.py` (~8-10 vs ~358) in `saropa_drift_advisor`
- Locales: all
- Severity: Medium

## Summary

Three places state that the translate pass never runs machine translation from this repository. With `--confirm-translate` and `--locales` it calls the real engines. An operator can start a run believing it is inert.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #12.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
