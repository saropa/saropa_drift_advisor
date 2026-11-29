# BUG (localization): OLLAMA_HOST is used verbatim as a URL

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_ollama_host_used_without_scheme`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_ollama_host_used_without_scheme.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_ollama_host_used_without_scheme.md`)
- File: `scripts/modules/l10n/qwen_engine.py` (`_ollama_base`, line ~76) in `saropa_drift_advisor`
- Locales: all
- Severity: Medium

## Summary

`OLLAMA_HOST` is commonly set as `host:port` or an address with no scheme. The value is used as a URL base unchanged, so requests fail and the pipeline falls back. A scheme should be added and a wildcard bind address mapped to localhost.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #15.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
