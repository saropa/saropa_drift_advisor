# BUG (localization): Extractor keeps only the first segment of a concatenated registry value

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_concatenated_registry_value_truncated`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_concatenated_registry_value_truncated.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_concatenated_registry_value_truncated.md`)
- File: `scripts/modules/l10n/extract.py` (line ~31); `extension/src/l10n/strings-panel-schema.ts` (~98-101) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

The bundle key for `panel.schema.timeline.empty.body` ends at "...when the database ". The runtime looks up the full sentence, finds no match and shows English. The extractor should join the concatenated literals or fail.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #8.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
