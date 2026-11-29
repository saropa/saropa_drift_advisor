# BUG (localization): sync empties every locale catalog when registry extraction returns nothing

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_sync_can_empty_catalogs`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_sync_can_empty_catalogs.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_sync_can_empty_catalogs.md`)
- File: `scripts/modules/l10n/extract.py` (lines ~75-79); `sync.py` (~76-81); `cli.py` (~200-202) in `saropa_drift_advisor`
- Locales: all 10
- Severity: High

## Summary

A missing registry directory or an empty glob yields `{}`. Every locale entry then counts as an orphan and is pruned. There is no minimum floor, and the menu runs `sync` before translating. An empty or sharply smaller source should abort.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #10.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
