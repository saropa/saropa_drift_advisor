# BUG (localization): Qwen prompt names Traditional Chinese only by the code zh-tw; host values hold Simplified characters

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_traditional_chinese_not_named_to_model`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_traditional_chinese_not_named_to_model.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_traditional_chinese_not_named_to_model.md`)
- File: `scripts/modules/l10n/qwen_engine.py` (`_translate_via_ollama`, lines ~361-362); `l10n/bundle.l10n.zh-tw.json` in `saropa_drift_advisor`
- Locales: `zh-tw`
- Severity: Medium

## Summary

The prompt says only "language code 'zh-tw'", never Traditional Chinese or the script. The audit found at least 39 of 895 host values with Simplified-only characters; a recount with a probe set found 67. The project's open web report covers web catalogs only.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #13.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
