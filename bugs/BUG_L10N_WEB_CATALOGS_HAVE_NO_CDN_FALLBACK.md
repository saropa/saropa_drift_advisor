# BUG (localization): Web catalogs have no CDN fallback, so a host without a resolvable package root renders English

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_web_catalogs_have_no_cdn_fallback`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_web_catalogs_have_no_cdn_fallback.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_web_catalogs_have_no_cdn_fallback.md`)
- File: `lib/src/server/generation_handler.dart` (`_loadWebCatalog`, line ~374); `html_content.dart` (~85-99) in `saropa_drift_advisor`
- Locales: all 10
- Severity: Medium

## Summary

CSS and JS fall back to the CDN when the package root cannot be resolved. The locale catalog is read only from the local package root, so such a host (the code names Flutter iOS and Android) renders English.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #17.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
