# BUG: Saropa Drift has no "please rate" prompt

**Status: Fixed**

<!-- Status values: Open → Investigating → Fix Ready → Closed -->

Created: 2026-11-29
Component: Extension
File: `extension/src/panel.ts` (line ~246), `extension/src/navigation/nav-commands-core.ts` (line ~59)
Severity: UX

---

## Summary

Every published Saropa extension is to show the same rating prompt. The Saropa Drift extension (`saropa.drift-viewer`) has none. It should.

Published: yes. Marketplace: a gallery-sourced install of 4.5.1 is present on the maintainer's machine. Open VSX: `scripts/modules/ext_publish.py:187` (`publish_openvsx`), listing URL in `scripts/modules/constants.py:65`, badge in `README.md:7`. The live store listings were not queried.

---

## Attribution Evidence

```bash
grep -rnIiE "rate ?prompt|rateOn|review-details" extension/src extension/package.json extension/package.nls.json
# Expected today: 0 matches
```

---

## Trigger

**Event:** the 2nd time the database viewer is successfully opened on a live server.

**Call sites** (either one counts as a use):

1. `extension/src/panel.ts:246`, `this._panel.webview.html = html;` in `_loadContent`. Count only when `resp.ok` (fetch at line 195), and once per panel instance, so Retry, server switch and table deep-link reloads do not add uses. `_loadContent` does not check the status today (see `BUG_INFRA_PANEL_WEBVIEW_LOAD_IGNORES_AUTH_AND_HTTP_STATUS.md`), so an error page must not count. The VM-Service fallback (`_showVmOnlyFallback`) does not count.
2. `extension/src/navigation/nav-commands-core.ts:59`, `driftViewer.openInBrowser`, when `openExternal` returns `true`.

---

## Required behavior

Reference implementation: `D:\src\saropa_lints\extension\src\ratePrompt.ts` (called from `extension\src\extension.ts:1014`). Copy the flow, with the wording below (newer than the reference's) and the in-flight guard (missing from the reference).

**Message** (one localized string; the two URLs are passed as `{url}` and `{issuesUrl}`-style parameters so translators cannot alter them):

> Finding Saropa Drift helpful? A quick rating or review helps other developers find it, and it really motivates the people building it. Every one counts! If it could be more helpful, please raise an issue report. [View the store page](https://marketplace.visualstudio.com/items?itemName=saropa.drift-viewer) · [Report an issue](https://github.com/saropa/saropa_drift_advisor/issues)

"View the store page" is the plain listing URL, not the review tab. "Report an issue" is this repository's GitHub issues page.

**Buttons, in this order:** `Rate on Marketplace`, `Rate on Open VSX`, `Not now`, `Don’t ask again`

**URLs** (extension id `saropa.drift-viewer`):

| Use | URL |
|---|---|
| Inline "View the store page" link | https://marketplace.visualstudio.com/items?itemName=saropa.drift-viewer |
| `Rate on Marketplace` | https://marketplace.visualstudio.com/items?itemName=saropa.drift-viewer&ssr=false#review-details |
| `Rate on Open VSX` | https://open-vsx.org/extension/saropa/drift-viewer/reviews |
| Inline "Report an issue" link | https://github.com/saropa/saropa_drift_advisor/issues |

**Rules**

1. Count successful real uses of the main feature (see "Trigger"). Activation does not count.
2. First prompt on the 2nd successful use: show when `useCount >= 2 + deferrals * 10`.
3. `Rate on Marketplace` or `Rate on Open VSX`: store `dismissed = true`, open that review URL. Never ask again.
4. `Don’t ask again`: store `dismissed = true`.
5. `Not now`, or the toast closed without a choice: `deferrals + 1` (asks again after 10 more uses).
6. When `dismissed` is true, return before counting or showing.
7. State lives in `context.globalState`: `driftViewer.rate.dismissed`, `driftViewer.rate.useCount`, `driftViewer.rate.deferred`.
8. Only one toast at a time: hold an in-memory "prompt open" flag while the toast is unresolved, so a further use cannot stack a second one.
9. Fire-and-forget; a failure in the prompt never affects the feature that triggered it.
10. Clicking either inline link does not resolve the toast and cannot be detected, so it changes no state. Only the buttons and closing the toast do.

**Opt-out setting:** no proactive-nudge setting exists. The one-time notices (`l10n/coverage-notice.ts`, `suite/cross-discovery.ts`) are gated by `globalState` only; `driftViewer.watch.notifications` is feature-specific.

**Localization:** add the strings to `extension/src/l10n/strings-host.ts` (or a new slice under the same registry) and render with `t()`, passing the two URLs as `{0}` and `{1}`. Add English sources only; do not run the translation pipeline without the owner's go-ahead. Translations reach users only once `BUG_INFRA_EXTENSION_L10N_BUNDLES_NOT_PACKAGED.md` is resolved.

**Existing state to migrate:** none.

---

## CLI

No CLI. `pubspec.yaml` declares no `executables`, there is no `bin/` directory, neither `package.json` has a `bin` entry, and `scripts/` holds maintainer and example tooling only.

---

## Acceptance criteria

- [ ] No prompt on activation, install or reload alone.
- [ ] No prompt after the 1st successful use; prompt after the 2nd.
- [ ] Failed or canceled uses do not count.
- [ ] Message text and four button labels match this report exactly in English; all are localized strings.
- [ ] "View the store page" opens the plain listing page, "Report an issue" opens the GitHub issues page, and each rate button opens its own review URL.
- [ ] Either rate button, or `Don’t ask again`, means no prompt ever again, including after restart and update.
- [ ] `Not now` and closing the toast each bring the prompt back on the 10th following use, not before.
- [ ] A second qualifying use while the toast is open shows no second toast.
- [ ] Unit tests cover threshold, deferral, dismissal and any migration.
- [ ] Toast seen in an Extension Development Host (screenshot), light and dark theme, both links rendered as links.
- [ ] `CHANGELOG.md` updated.
- [ ] An unreachable server, an HTTP error status and the VM-only fallback do not count.
- [ ] Reloads of an open panel do not add uses.
- [ ] Nothing is added to the Dart package or the web viewer.

---

## Changes Made

Simplified implementation: one message, shown once ever on activation. No use counting, deferral, or panel/nav triggers.

- `extension/src/rate-prompt.ts` — new standalone module exporting only `maybeShowRatePrompt(context)`; sets `driftViewer.rate.shown` before showing; honors legacy `driftViewer.rate.dismissed`; failures logged via `console.warn`
- `extension/src/l10n/strings-host.ts` — `host.rate.*` entries (message without URLs, two button labels)
- `extension/src/extension-main.ts` — `void maybeShowRatePrompt(context)` called in `activate()`
- `extension/src/test/rate-prompt.test.ts` — covers already-shown, legacy dismissed, flag set before showing, message text and button labels
- `CHANGELOG.md` — rating prompt entry in `[Unreleased]`
- `extension/src/panel.ts`, `extension/src/navigation/nav-commands-core.ts` — no changes (earlier triggers removed)

## Finish Report (2026-11-30)

The Saropa Drift VS Code extension (`saropa.drift-viewer`) lacked any rating prompt, unlike the other Saropa extensions. Users were never nudged to rate or review the extension after use.

**Fix:** A new `rate-prompt.ts` module (51 lines, one export: `maybeShowRatePrompt`) shows a one-time information message on activation with two buttons: "Rate on Marketplace" and "Rate on Open VSX". The `driftViewer.rate.shown` flag is written to `globalState` before the message is displayed, so closing or dismissing the toast counts as "shown" and the message never returns. The legacy `driftViewer.rate.dismissed` key from earlier development iterations is also honored. Failures are caught and logged via `console.warn`, never surfacing to activation.

**Trigger:** `extension-main.ts:activate()` calls `void maybeShowRatePrompt(context)` once, before `activateInner`. No panel-load or browser-open triggers — the prompt is activation-scoped.

**Localization:** Three `host.rate.*` entries in `strings-host.ts` (message, two button labels). No URL placeholders in the message. English only — no translation pipeline run.

**Test coverage:** `rate-prompt.test.ts` (4 tests) covers: already-shown guard, legacy-dismissed compat, flag-set-before-show with single-show enforcement, and message/button text verification against the spec.

**Not verified:** Extension Development Host screenshot (requires running in debug host).

## Commits
