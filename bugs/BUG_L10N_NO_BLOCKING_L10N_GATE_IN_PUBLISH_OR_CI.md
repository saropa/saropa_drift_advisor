# BUG (localization): No publish or CI step blocks on placeholder damage or any other localization defect

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_no_blocking_l10n_gate_in_publish_or_ci`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_no_blocking_l10n_gate_in_publish_or_ci.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_no_blocking_l10n_gate_in_publish_or_ci.md`)
- File: `.husky/pre-commit` (lines ~172-174); `.github/workflows/main.yaml`; `scripts/modules/pipeline.py` (~423-506); `scripts/modules/l10n_audit.py` (~157-176) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

Three audit findings with one cause: localization checks are not blocking gates.

- Audit #4 (high): `check_reference_parity.py` runs only from pre-commit, only when web SCSS or `assets/web/l10n/` files are staged. It reads web catalogs only, so host bundles are never gated. No workflow or publish script calls it.
- Audit #19 (medium): publish l10n checks never fail. The runtime audit is advisory inside a broad `except`, the manifest audit defaults to `ignore`, the parity gate holds a 330-entry baseline compared as a set, and missing keys are informational.
- Audit #20 (medium): CI runs Flutter analyze, format and test only: no `verify-nls`, no extension tests, no Python l10n tests.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #4, #19, #20.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
