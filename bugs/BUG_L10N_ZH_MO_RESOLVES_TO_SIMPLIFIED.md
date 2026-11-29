# BUG (localization): zh-MO resolves to Simplified Chinese

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_zh_mo_resolves_to_simplified`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_zh_mo_resolves_to_simplified.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_zh_mo_resolves_to_simplified.md`)
- File: `lib/src/server/generation_handler.dart` (lines ~341-350); `assets/web/l10n.ts`; `extension/src/l10n/coverage-notice.ts` in `saropa_drift_advisor`
- Locales: `zh-tw`, `zh-cn` (input `zh-mo`)
- Severity: Low

## Summary

The three locale normalizers map `hant`, `-tw` and `-hk` to `zh-tw` and every other `zh` tag to `zh-cn`. Macau uses Traditional Chinese.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #24.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
