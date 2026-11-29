# BUG (localization): An unreadable bundle loads as empty and translate or import writes over it

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_silent_empty_load_then_overwrite`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_silent_empty_load_then_overwrite.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_silent_empty_load_then_overwrite.md`)
- File: `scripts/modules/l10n/bundles.py` (lines ~82-90); `actions.py` (~119-121, ~378, ~464); `provenance.py` (`load_provenance`) in `saropa_drift_advisor`
- Locales: all 10
- Severity: Medium

## Summary

`load_json()` returns `{}` on a read or parse error with no message. `import` and `translate` then write the file back, so an unreadable bundle is replaced by only the new entries. Only a missing file should load as empty.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #11.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
