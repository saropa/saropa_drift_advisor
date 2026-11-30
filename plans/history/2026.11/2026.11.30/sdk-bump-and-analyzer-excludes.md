# SDK Bump and Analyzer Exclusion Alignment

The Dart SDK minimum in `pubspec.yaml` was 3.9.0, behind the 3.11.0 floor
required by saropa_lints 17. The VS Code `dart.analysisExcludedFolders` setting
was missing several folders that `analysis_options.yaml` already excluded,
causing the IDE analysis server to waste cycles on build artifacts and
non-Dart directories.

## Changes

- **pubspec.yaml**: SDK constraint raised from `>=3.9.0 <4.0.0` to
  `>=3.11.0 <4.0.0`.
- **.vscode/settings.json**: `dart.analysisExcludedFolders` expanded from 5
  entries (`bugs`, `docs`, `plans`, `reports`, `scripts`) to 11, adding
  `.claude/worktrees`, `.dart_tool`, `assets`, `build`, `doc`, and `web`.
  Comment added linking the setting to `analysis_options.yaml`.
- **CHANGELOG.md**: Two Internal bullets documenting both changes.

## Finish Report (2026-11-30)

**Scope:** Config/docs only (C). No runtime code, no tests, no l10n.

**Verification:** Code review (low) returned zero findings. Test audit found
one test (`version_sync_test.dart`) that reads `pubspec.yaml` — it checks the
`version:` field, not the SDK constraint, so it is unaffected.

**Risk:** Raising the SDK floor to 3.11.0 means contributors on Dart <3.11.0
can no longer build the project. This is intentional — saropa_lints 17 already
enforces this floor.
