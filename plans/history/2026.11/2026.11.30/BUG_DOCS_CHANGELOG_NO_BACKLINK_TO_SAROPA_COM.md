# BUG: CHANGELOG has no backlink to saropa.com

**Status: Fixed**

<!-- Status values: Open → Investigating → Fix Ready → Closed -->

Created: 2026-11-26
Component: Docs / Packaging (package and Drift Viewer extension)
File: `CHANGELOG.md`, `extension/CHANGELOG.md`, `pubspec.yaml`, `extension/package.json`
Severity: Low

---

## Summary

The changelog and package metadata of saropa_drift_advisor (the Dart package and the Drift Viewer extension) carry no link to saropa.com. saropa.com will publish each tool's full changelog as web pages at `https://saropa.com/developers/<slug>/changelog/` (current major) and `https://saropa.com/developers/<slug>/changelog/<N>.x/` (older majors), with per-release anchors such as `#v9-8-3`. The same text also lives on GitHub, pub.dev and the VS Code Marketplace, and those sites do not allow a canonical pointing elsewhere. With no link back, every mirror copy competes with the saropa.com page instead of pointing at it, so Google has no signal that saropa.com is the original. Background: `D:\src\saropa.com\plans\PLAN_DEVELOPER_CHANGELOGS.md`, section "Being treated as the original source".

---

## Attribution Evidence

```bash
grep -rn "saropa.com/developers" CHANGELOG.md extension/CHANGELOG.md pubspec.yaml extension/package.json
grep -n "^homepage" pubspec.yaml
grep -n '"homepage"' extension/package.json
cmp CHANGELOG.md extension/CHANGELOG.md
grep -n "def _stamp_changelog" scripts/modules/checks_version.py
```

Findings on 2026-11-26: no `saropa.com/developers` match. `pubspec.yaml` homepage is `https://saropa.com`. `extension/package.json` homepage is the GitHub readme. `cmp` reports the two changelogs identical. The stamp code is `_stamp_changelog` at `scripts/modules/checks_version.py:355`.

---

## Blocked on

~~Do not ship any saropa.com link until that URL returns HTTP 200.~~ Both URLs confirmed live (HTTP 200) as of 2026-11-30. Check before merging:

```bash
curl -sI https://saropa.com/developers/saropa-drift-advisor/changelog/
curl -sI https://saropa.com/developers/
```

Every URL must answer `HTTP/... 200`. A 404 means the link is not shippable.

---

## Fix

### a. Header line

Add one line to `CHANGELOG.md` and `extension/CHANGELOG.md` (identical copies as of 2026-11-26; both need the same change and must stay identical). One saropa.com page covers both the package and the Drift Viewer extension directly under the title/intro, above the first version heading and outside the HTML maintenance comment:

> Full release history: <https://saropa.com/developers/saropa-drift-advisor/changelog/>

### b. Per-release link

The release-overview convention currently ends each release's opening line with `[log](https://github.com/saropa/saropa_drift_advisor/blob/vX.Y.Z/CHANGELOG.md)`. Add a second link after it to `https://saropa.com/developers/<slug>/changelog/#vX-Y-Z`, for example `[log](https://github.com/saropa/saropa_drift_advisor/blob/v1.2.3/CHANGELOG.md) · [saropa.com](https://saropa.com/developers/<slug>/changelog/#v1-2-3)`. The convention is stated in the maintenance text of `CHANGELOG.md` (line 38) and the Introduction paragraph ("ends with a **log** link"); update both.

Anchor rule: take the version, replace every dot with a hyphen, prefix `v` (`9.8.3` becomes `#v9-8-3`). Entries moved to `CHANGELOG_ARCHIVE.md` use `/changelog/<N>.x/#vX-Y-Z`.

Update the maintenance-comment instructions (or the header note, where no maintenance comment exists) AND the tooling and its tests:

- scripts/modules/checks_version.py (`_stamp_changelog`, line 355, and `_update_changelog_version`)
- `scripts/tests/test_stamp_changelog.py`
- scripts/modules/pipeline.py, scripts/modules/github_release.py, scripts/modules/git_ops.py, scripts/modules/target_config.py (reference the changelog; check whether they parse or copy the header or [log] line)

### c. Package metadata

- `pubspec.yaml` line 7: `homepage: https://saropa.com` becomes `homepage: https://saropa.com/developers/`.
- `extension/package.json` line 12: `"homepage": "https://github.com/saropa/saropa_drift_advisor#readme"` becomes `"homepage": "https://saropa.com/developers/"`.
- Keep `repository:` / `issue_tracker:` as they are.

### d. Optional, owner decision: archives live only on saropa.com

Replace `CHANGELOG_ARCHIVE.md` with one line linking to the saropa.com archive pages (`https://saropa.com/developers/saropa-drift-advisor/changelog/<N>.x/`). That leaves saropa.com the only full copy of older releases.

Cost: no in-repo search of old releases, and any tooling that reads or writes `CHANGELOG_ARCHIVE.md` has to change. Owner decision; not part of the minimum fix.

---

## Acceptance

- The header link and the per-release links resolve (HTTP 200).
- The `pubspec.yaml` homepage shows on pub.dev and the `extension/package.json` homepage shows on the Marketplace / Open VSX after the next publish.
- The tooling tests pass: `scripts/tests/test_stamp_changelog.py` and any other test over `checks_version.py`.

---

## Finish Report (2026-11-30)

### Defect

The changelog and package metadata carried no link to saropa.com, so mirror copies on pub.dev, GitHub, and the VS Code Marketplace competed with the canonical saropa.com changelog page in search results.

### Changes applied

**Changelog (CHANGELOG.md + extension/CHANGELOG.md, kept byte-identical):**
- Header line `Full release history: <https://saropa.com/developers/saropa-drift-advisor/changelog/>` inserted above the first version heading.
- Maintenance comment updated to document the new `[log](...) · [saropa.com](...#vX-Y-Z)` convention, including the dots-to-hyphens anchor rule.
- All 17 existing release entries (4.5.1 through 4.1.13) received a `· [saropa.com]` link with the version-anchored URL.
- An [Unreleased] entry documents the changelog links and homepage changes.

**Package metadata:**
- `pubspec.yaml` homepage: `https://saropa.com` → `https://saropa.com/developers/`.
- `extension/package.json` homepage: GitHub readme URL → `https://saropa.com/developers/`.

**Publish tooling (scripts/modules/checks_version.py):**
- New helpers: `_saropa_com_anchor` (version → anchor), `_saropa_com_link` (builds the markdown link), `_ensure_saropa_link` (idempotent insert/update of the saropa.com link in a version section).
- `_stamp_changelog` calls `_ensure_saropa_link` after stamping a heading.
- `_update_changelog_version` calls `_ensure_saropa_link` after renaming a heading, so a version bump re-points the anchor.
- Slug hardcoded as `_SAROPA_COM_SLUG = "saropa-drift-advisor"`.

**Tests (scripts/tests/test_stamp_changelog.py):**
- 4 new tests: anchor format, stamp appends link, idempotent no-op, version rename re-points anchor. All 8 tests pass.

**Other scripts reviewed (no changes needed):**
- `pipeline.py` — copies the whole changelog file; unaffected.
- `github_release.py` — extracts text between `## [X.Y.Z]` headings; the link line flows into release notes unchanged.
- `target_config.py` — reads only `## [x.y.z]` headings; unaffected.
- `git_ops.py` — does not parse the changelog.

### Scope decisions

- Section (d) of the bug (replace `CHANGELOG_ARCHIVE.md` with a redirect) was documented as an owner decision and left unimplemented.
- The pre-existing v4.5.1 `[log]` URL pointing at `blob/v4.5.0` was not changed — it predates this fix.
- The `[log]` URL is not updated by `_update_changelog_version` during a version bump — this is a pre-existing gap, not introduced by this change.

**Hardening pass:**
- `CHANGELOG_ARCHIVE.md` — all 87 archived release entries received saropa.com links using the `/<major>.x/#vX-Y-Z` pattern, covering versions from 0.x through 4.x.
- `_mirror_to_extension_changelog` — new helper in `checks_version.py` that writes `extension/CHANGELOG.md` after every stamp or version rename, preventing the two files from drifting apart. Only writes when the extension changelog already exists.
- Slug test — `test_link_contains_package_slug` asserts the hardcoded `_SAROPA_COM_SLUG` equals `"saropa-drift-advisor"` and that generated links contain the slug, so a typo or rename is caught by the test suite.
- 10 tests pass (8 original + 2 new: slug verification, extension mirror).

**Code-review fixes:**
- Mirror retry gap: `_stamp_changelog` and `_update_changelog_version` now attempt the mirror on every early-return path (content-unchanged, heading-already-renamed, heading-already-exists). Previously a failed mirror on the first attempt was silently skipped on retry, leaving `extension/CHANGELOG.md` stale.
- Archive regex scope: `_SAROPA_LINK_RE` documented as matching only the main changelog URL pattern (`/changelog/#anchor`), not the archive pattern (`/changelog/N.x/#anchor`). A NOTE comment warns to widen the regex if `_ensure_saropa_link` is ever extended to process the archive.

### Blocker cleared

Both saropa.com URLs (`/developers/` and `/developers/saropa-drift-advisor/changelog/`) confirmed live at HTTP 200 on 2026-11-30.
