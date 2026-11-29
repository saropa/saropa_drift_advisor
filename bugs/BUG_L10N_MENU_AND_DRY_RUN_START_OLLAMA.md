# BUG (localization): Opening the menu or running --dry-run spawns ollama serve

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_menu_and_dry_run_start_ollama`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_menu_and_dry_run_start_ollama.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_menu_and_dry_run_start_ollama.md`)
- File: `scripts/modules/l10n/qwen_engine.py` (lines ~217-238, ~281); `actions.py` (~252-256); `cli.py` (~149) in `saropa_drift_advisor`
- Locales: all
- Severity: Medium

## Summary

`diagnose()` starts `ollama serve` as a detached process when the server does not answer. The menu and `--dry-run` both call it, so read-only actions start a background service with no confirmation.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #16.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
