# Suppress false-positive saropa_lints warnings in server code

Seven saropa_lints diagnostics fired on files under `lib/src/server/`. Investigation showed three `prefer_utc_for_storage` hits were false positives (each DateTime field is already constructed with `.toUtc()` at every call site) and four `avoid_platform_specific_imports` hits were correct-but-expected (server-only code that intentionally imports `dart:io`).

## Changes

### `prefer_utc_for_storage` suppressions (3 sites)

- `server_types.dart` — `Snapshot.toJson()` serializes `createdAt`, which is always `DateTime.now().toUtc()` (assigned in `snapshot_handler.dart:53`). Added `// ignore:` with provenance.
- `server_types.dart` — `QueryTiming.toJson()` serializes `at`, always UTC (assigned in `server_context.dart:810` and `host_statement_capture.dart:222`). Added `// ignore:` with provenance.
- `table_activity_tracker.dart` — `TableActivityEvent.toJson()` serializes `at`, always UTC (`now = DateTime.now().toUtc()` at line 194). Added `// ignore:` with provenance.

### `avoid_platform_specific_imports` suppressions (4 files)

- `server_utils.dart`, `session_handler.dart`, `snapshot_handler.dart`, `snapshot_store.dart` — all under `lib/src/server/`, server-only HTTP handlers and persistence that require `dart:io`. Format matches existing convention in `dvr_handler.dart`, `generation_handler.dart`, `mutation_handler.dart`, `rate_limiter.dart`.

## Cross-repo bug filed

False positive reported to `D:\src\saropa_lints\bugs\prefer_utc_for_storage_false_positive_already_utc_field.md`. Root cause: the rule cannot trace that an initializing formal's value is already UTC at the constructor call site. An existing related report (`prefer_utc_for_storage_false_positive_utc_field_serialization.md`) is at Fix Ready status with a proposed v5 fix using `assert(field.isUtc)`.
