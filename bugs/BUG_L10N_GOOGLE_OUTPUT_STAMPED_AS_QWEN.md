# BUG (localization): Google fallback output is recorded as Qwen output and is never upgraded

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_google_output_stamped_as_qwen`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_google_output_stamped_as_qwen.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_google_output_stamped_as_qwen.md`)
- File: `scripts/modules/l10n/engines.py` (lines ~138, ~159-178); `actions.py` (~446); `provenance.py` (~47) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

When Qwen is selected and returns None for a string, the string goes to Google, but the locale label stays `qwen_2.5_7b_local`. That label is high quality, so the upgrade pass never re-translates it. Provenance should record the engine that produced each value.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #2.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
