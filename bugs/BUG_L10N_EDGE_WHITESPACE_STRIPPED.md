# BUG (localization): Local engines strip leading and trailing spaces and never restore them

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_edge_whitespace_stripped`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_edge_whitespace_stripped.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_edge_whitespace_stripped.md`)
- File: `scripts/modules/l10n/qwen_engine.py` (`QwenTranslator.translate`); `nllb_engine.py` (`NllbTranslator.translate`, line ~387) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

Both local engines `.strip()` the source and return the stripped result, so strings that carry joining spaces lose them. A recount of committed values found 31 distinct host values (audit counted 30) and 90 web values whose edge whitespace differs from English.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #9.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
