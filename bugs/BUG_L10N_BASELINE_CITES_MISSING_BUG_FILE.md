# BUG (localization): Placeholder baseline cites a bugs/085 file that does not exist

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_baseline_cites_missing_bug_file`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_baseline_cites_missing_bug_file.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_baseline_cites_missing_bug_file.md`)
- File: `scripts/l10n_placeholder_baseline.json` (line 3) in `saropa_drift_advisor`
- Locales: all 10
- Severity: Low

## Summary

The baseline points readers at `bugs/085_web_viewer_l10n_placeholder_tokens_left_unrestored_in_seven_locales.md`. No tracked file has that name; the report is `bugs/BUG_WEB_VIEWER_L10N_PLACEHOLDER_TOKENS_LEFT_UNRESTORED_IN_SEVEN_LOCALES.md`.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #23.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
