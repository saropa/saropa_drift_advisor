# /api/dump test fails: stale mock does not match the paged column-projection SELECT

The `/api/dump` endpoint is not returning incomplete data. The test's mock query does not recognize the SQL the handler now issues. The handler writes every row the database returns.

## Symptom

Test: `export endpoints GET /api/dump returns schema plus INSERT statements`

Expected (test lines 603-606): body contains `CREATE TABLE items`, `INSERT INTO "items"`, `'first'` and `'second''s'`.

Actual: the last assertion (line 606) fails. The body is:

```
CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT);


-- Data dump
INSERT INTO "items" ("id", "name") VALUES (1, 'first');
```

Only row 1 is present. Reproduced with:

`dart test d:\src\saropa_drift_advisor\test\drift_debug_server_test.dart -n "GET /api/dump returns schema"`

## Location

- Test: `d:\src\saropa_drift_advisor\test\drift_debug_server_test.dart` lines 592-611 (failing assertion at 606).
- Mock (`mockQuery`, set in `setUp` of group `export endpoints`): same file, lines 414-472.
  - Two-row branch, line 436: `if (sql.contains('SELECT * FROM "items"'))` returns `{id:1,'first'}` and `{id:2,"second's"}` (lines 437-440).
  - Catch-all branch, lines 462-469: any `SELECT` without `INSERT` or `sqlite_master` returns only `{id:1,'first'}`.
- Handler: `d:\src\saropa_drift_advisor\lib\src\server\schema_handler.dart`.
  - `writeFullDump` starts at line 546.
  - `final selectList = projection.isEmpty ? '*' : projection.join(', ');` is at line 590.
  - The paged query is built at line 606: `'SELECT $selectList FROM $quotedTable LIMIT $pageLimit OFFSET $written'`.
  - `sendFullDump` is at line 667. It is routed from `d:\src\saropa_drift_advisor\lib\src\server\router.dart` lines 835-843.

## Root cause

Commit `d3296e46` ("fix: stream GET /api/dump in capped pages instead of materializing the whole database") rewrote the dump. Before it, the dump ran `SELECT * FROM "items"`. Now `writeFullDump` does this per table:

1. Runs `PRAGMA table_info("items")`. The mock returns columns `id` and `name`, so `projection` is non-empty.
2. Builds an explicit column list (lines 575-590). The query becomes `SELECT "id", "name" FROM "items" LIMIT 500 OFFSET 0`.

That SQL does not contain the substring `SELECT * FROM "items"`. The mock's two-row branch (line 436) is skipped. The query falls through to the catch-all `SELECT` branch (line 462), which returns only row 1.

The handler then writes that one row. It stops because `rows.length (1) < pageLimit (500)`. The `'second''s'` assertion fails.

The projection was added so BLOB columns can be replaced with `NULL AS "col"` in SQL (`BlobSafeSelect`, v4.1.17 OOM fix). `SELECT *` is only the fallback when `PRAGMA table_info` returns no columns (line 590). The test was never updated, so the failure predates any `setUp`/`tearDown` refactor.

## Suggested fix

Fix the test fixture. No handler change is needed.

- In `d:\src\saropa_drift_advisor\test\drift_debug_server_test.dart` line 436, match the paged projection instead of `SELECT *`.
  - For example: `sql.contains('FROM "items"') && sql.contains('LIMIT')`.
  - Or: `sql.contains('SELECT "id", "name" FROM "items"')`.
- Make the mock honor `LIMIT`/`OFFSET`, or at least return the 2 rows only for `OFFSET 0` and an empty list otherwise. A shape-agnostic mock then still passes if the page loop sees a full page.
- Add a regression assertion for the BLOB path (`NULL AS "col"` plus the `-- BLOB columns written as NULL` comment) so the projection stays covered.
- Check the same stale pattern in the mock at line 1328 (`SELECT * FROM "items"`, group starting at line 1315). Unverified whether any test there depends on it. The mock at line 333 also matches `SELECT * FROM "items"`; whether it passes is unverified.
