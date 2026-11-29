# BUG (localization): VS Code and Saropa Lints are not protected brand names and are lost in translations

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_vs_code_and_saropa_lints_not_protected`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_vs_code_and_saropa_lints_not_protected.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_vs_code_and_saropa_lints_not_protected.md`)
- File: `scripts/modules/l10n/brands.py` (`BRAND_TOKENS` ~line 55; `validate_brands` ~170) in `saropa_drift_advisor`
- Locales: all 10
- Severity: Medium

## Summary

Neither name is in `BRAND_TOKENS`. A recount of committed host and web values: "VS Code" lost in 5 of 30 translated pairs, "Saropa Lints" in 11 of 30. The audit also reports 24 host values lacking a brand that English has.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #18.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
