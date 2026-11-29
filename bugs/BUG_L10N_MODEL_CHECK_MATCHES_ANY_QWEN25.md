# BUG (localization): Model check reports ready for any model whose name contains qwen2.5

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_model_check_matches_any_qwen25`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_model_check_matches_any_qwen25.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_model_check_matches_any_qwen25.md`)
- File: `scripts/modules/l10n/qwen_engine.py` (`diagnose`, lines ~293-294) in `saropa_drift_advisor`
- Locales: all
- Severity: Medium

## Summary

Any installed tag containing `qwen2.5` counts as `qwen2.5:7b` being ready. With only another size or variant installed, requests for `qwen2.5:7b` fail, every string returns None and falls to Google (recorded as Qwen).

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #14.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
