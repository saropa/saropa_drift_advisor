# BUG (localization): .pubignore does not exclude /l10n/, so host bundles and provenance ship to pub.dev

Filed by saropa_translate, the translation hub (ruling D35). The full report, its evidence and
its status live there; this file only points at it.

- Hub ID: `saropa_drift_advisor_pub_package_ships_host_bundles`
- Full report: https://github.com/saropa/saropa_translate/blob/main/bugs/saropa_drift_advisor_pub_package_ships_host_bundles.md
  (on the PC: `D:\src\saropa_translate\bugs\saropa_drift_advisor_pub_package_ships_host_bundles.md`)
- File: `.pubignore` in `saropa_drift_advisor`
- Locales: all
- Severity: Low

## Summary

11 host bundles and 10 provenance files under `l10n/` are VS Code extension data and are not used by the Dart package, but nothing excludes them from the published package.

Source: `reports/config_audit_2026-11-29.md` section 4 (saropa_drift_advisor), finding #22.

Status is kept only in the full report. When this is fixed here, add the fixing commit to the
full report so the hub can close it.
