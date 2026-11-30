# -*- coding: utf-8 -*-
"""Version validation and CHANGELOG management.

Handles version resolution, CHANGELOG stamping, and tag availability
checks. These are the most complex pre-publish validations; keeping
them separate from git/build checks improves readability.
"""

from __future__ import annotations

import os
import re
import sys
from typing import TYPE_CHECKING

from modules.constants import C, CHANGELOG_PATH, TAG_PREFIX
from modules.display import ask_yn, fail, fix, ok, warn

if TYPE_CHECKING:
    from modules.target_config import TargetConfig


# ── Helpers ───────────────────────────────────────────────


def _changelog_for(config: TargetConfig | None) -> str:
    """Return the CHANGELOG path for the given config (or legacy default)."""
    if config is not None:
        return config.changelog_path
    return CHANGELOG_PATH


def _tag_prefix_for(config: TargetConfig | None) -> str:
    """Return the tag prefix for the given config (or legacy default)."""
    if config is not None:
        return config.tag_prefix
    return TAG_PREFIX


def _parse_semver(version: str) -> tuple[int, ...]:
    """Parse a semver string into a tuple of ints for comparison."""
    return tuple(int(x) for x in version.split("."))


def _get_changelog_max_version(
    config: TargetConfig | None = None,
) -> str | None:
    """Return the highest versioned heading in CHANGELOG.md, or None."""
    changelog_path = _changelog_for(config)
    versions: list[str] = []
    try:
        with open(changelog_path, encoding="utf-8") as f:
            for line in f:
                m = re.match(r'^## \[(\d+\.\d+\.\d+)\]', line)
                if m:
                    versions.append(m.group(1))
    except OSError:
        return None
    if not versions:
        return None
    return max(versions, key=_parse_semver)


def _bump_version(version: str, level: str = "patch") -> str:
    """Bump a semver string by the given level (patch, minor, or major)."""
    major, minor, patch = version.split(".")
    if level == "major":
        return f"{int(major) + 1}.0.0"
    if level == "minor":
        return f"{major}.{int(minor) + 1}.0"
    return f"{major}.{minor}.{int(patch) + 1}"


def apply_bump(
    bump: str,
    config: TargetConfig | None = None,
) -> bool:
    """Apply a --bump (patch|minor|major) to the version file and CHANGELOG.

    Reads the current version, bumps it, writes it back, updates the
    CHANGELOG heading if present, and reports.
    Returns True on success.
    """
    from modules.target_config import EXTENSION, read_version
    cfg = config if config is not None else EXTENSION
    current = read_version(cfg)
    label = _version_file_label(cfg)
    if current == "unknown":
        fail(f"Could not read version from {label}")
        return False

    new_ver = _bump_version(current, bump)
    if not _write_version(new_ver, cfg):
        return False
    fix(f"{label}: {current} -> {C.WHITE}{new_ver}{C.RESET} ({bump} bump)")
    # Also update CHANGELOG heading if it has the old version
    if not _update_changelog_version(current, new_ver, cfg):
        return False
    return True


# ── User Prompts ──────────────────────────────────────────


def _ask_version(current: str, verb: str = "Publish as") -> str | None:
    """Prompt user to confirm or override the version. Returns version or None.

    The user can press Enter or type Y to accept the suggested version,
    type N to decline, or type a custom x.y.z version to override.
    Invalid input (bad format, unrecognised text) re-prompts instead of
    aborting, so a typo doesn't force the user to restart the pipeline.
    """
    if not sys.stdin.isatty():
        # Non-interactive (e.g. IDE terminal with no stdin): accept default
        return current

    prompt = (
        f"  {C.YELLOW}{verb} v{current}? "
        f"[Enter/n/x.y.z]: {C.RESET}"
    )
    while True:
        try:
            answer = input(prompt).strip()
        except (EOFError, KeyboardInterrupt):
            print()
            return None

        # Enter or explicit yes → accept the suggested version
        if not answer or answer.lower() in ("y", "yes"):
            return current

        # Explicit decline
        if answer.lower() in ("n", "no"):
            return None

        # Treat as a version string — validate x.y.z shape
        if re.match(r'^\d+\.\d+\.\d+$', answer):
            return answer

        # Anything else is invalid — warn and loop
        warn(f"Invalid input: {answer}  (enter a version like x.y.z, or n to cancel)")



def _offer_bump_and_apply(
    current: str,
    next_ver: str,
    fail_msg: str,
    config: TargetConfig | None = None,
) -> tuple[str, bool]:
    """Ask to update version; if accepted, write version file and CHANGELOG.

    The user can press Enter to accept the suggested version, type 'n' to
    decline, or type a custom x.y.z version to override.

    Uses "Use" wording because the suggested version comes from the CHANGELOG
    (written by the user), not from an auto-computed bump.

    Returns (version, ok).
    """
    confirmed = _ask_version(next_ver, verb="Use")
    if confirmed is None:
        fail(fail_msg)
        return current, False
    if not _write_version(confirmed, config):
        return current, False
    label = _version_file_label(config)
    fix(f"{label}: {current} -> {C.WHITE}{confirmed}{C.RESET}")
    # Also update CHANGELOG heading if it has the old version
    if not _update_changelog_version(current, confirmed, config):
        return current, False
    return confirmed, True


# ── Version File Write ────────────────────────────────────


def _version_file_label(config: TargetConfig | None) -> str:
    """Return a human-readable label for the version file."""
    if config is not None:
        return os.path.basename(config.version_file)
    return "package.json"


def _write_version(version: str, config: TargetConfig | None = None) -> bool:
    """Write *version* into the target's version file."""
    from modules.target_config import EXTENSION, write_version
    return write_version(config if config is not None else EXTENSION, version)


# ── CHANGELOG ─────────────────────────────────────────────


# Keywords that mean "changelog not yet published" (any triggers auto-bump when tag exists).
_UNPUBLISHED_HEADING_RE = re.compile(
    r'^##\s*\[(?:Unreleased|Unpublished|Undefined)\]', re.IGNORECASE | re.MULTILINE
)

# Versioned but explicitly unreleased: ## [0.4.0] - Unreleased
_VERSIONED_UNRELEASED_RE = re.compile(
    r'^##\s*\[\d+\.\d+\.\d+\]\s*-\s*Unreleased', re.IGNORECASE | re.MULTILINE
)

# First release heading: ## [x.y.z] (so we know where to insert [Unreleased])
_FIRST_RELEASE_HEADING_RE = re.compile(r'^##\s*\[\d+\.\d+\.\d+\]', re.MULTILINE)


def _changelog_has_unpublished_heading(
    config: TargetConfig | None = None,
) -> bool:
    """True if CHANGELOG has ## [Unreleased] or ## [x.y.z] - Unreleased."""
    changelog_path = _changelog_for(config)
    try:
        with open(changelog_path, encoding="utf-8") as f:
            for line in f:
                if _UNPUBLISHED_HEADING_RE.match(line):
                    return True
                if _VERSIONED_UNRELEASED_RE.match(line):
                    return True
    except OSError:
        pass
    return False


def _ensure_unreleased_section(
    config: TargetConfig | None = None,
) -> bool:
    """If CHANGELOG has no ## [Unreleased], insert it before the first ## [x.y.z] section."""
    if _changelog_has_unpublished_heading(config):
        return True
    changelog_path = _changelog_for(config)
    try:
        with open(changelog_path, encoding="utf-8") as f:
            content = f.read()
    except OSError:
        fail("Could not read CHANGELOG.md")
        return False
    match = _FIRST_RELEASE_HEADING_RE.search(content)
    if not match:
        fail("CHANGELOG.md has no ## [Unreleased] and no ## [x.y.z] release heading.")
        return False
    insert = "## [Unreleased]\n\n"
    new_content = content[: match.start()] + insert + content[match.start() :]
    try:
        with open(changelog_path, "w", encoding="utf-8") as f:
            f.write(new_content)
    except OSError:
        fail("Could not write CHANGELOG.md")
        return False
    fix("Added ## [Unreleased] to CHANGELOG.md")
    return True


def _check_no_duplicate_headings(
    config: TargetConfig | None = None,
) -> bool:
    """Fail if CHANGELOG has duplicate ## [x.y.z] headings.

    A previous automated edit may have created two sections with the same
    version (e.g. two ``## [2.10.2]``). The publish pipeline's
    ``_update_changelog_version`` replaces only the first occurrence, silently
    promoting the wrong section to the new version and shipping a mangled
    CHANGELOG to pub.dev / marketplace.
    """
    changelog_path = _changelog_for(config)
    seen: dict[str, int] = {}
    try:
        with open(changelog_path, encoding="utf-8") as f:
            for line_no, line in enumerate(f, 1):
                m = re.match(r'^## \[(\d+\.\d+\.\d+)\]', line)
                if m:
                    ver = m.group(1)
                    if ver in seen:
                        fail(
                            f"CHANGELOG has duplicate heading '## [{ver}]' "
                            f"(lines {seen[ver]} and {line_no}). "
                            "Merge or remove the duplicate before publishing."
                        )
                        return False
                    seen[ver] = line_no
    except OSError:
        pass
    return True


_LIST_ITEM_RE = re.compile(r'^[-*]|\d+\.')


def _unreleased_section_has_content(content: str) -> bool:
    """Check whether the [Unreleased] section has bullet-point content."""
    match = _UNPUBLISHED_HEADING_RE.search(content)
    if not match:
        match = _VERSIONED_UNRELEASED_RE.search(content)
    if not match:
        return False
    after = content[match.end():]
    for line in after.splitlines():
        stripped = line.strip()
        if stripped.startswith("## "):
            break
        if _LIST_ITEM_RE.match(stripped):
            return True
    return False


def _changelog_has_version(version: str, content: str) -> bool:
    """True if CHANGELOG already has a ## [version] heading."""
    pattern = re.compile(rf'^## \[{re.escape(version)}\]', re.MULTILINE)
    return bool(pattern.search(content))


# Slug of this package's page on saropa.com; hardcoded because the changelog
# format documents it as a fixed value.
_SAROPA_COM_SLUG = "saropa-drift-advisor"

# LEGACY, kept only for removal: matches the old per-release GitHub link, e.g.
# ``[log](https://github.com/.../blob/v4.5.1/CHANGELOG.md)``. The [log] link is
# no longer part of the format; _ensure_saropa_link strips any it finds.
_LOG_LINK_RE = re.compile(r'\[log\]\([^)]*\)')

# Matches an already-present saropa.com backlink, with or without a leading
# ` · ` separator (old two-link lines have it; the standalone format does not),
# so it can be re-pointed at a different version instead of duplicated.
# NOTE: matches `/changelog/#anchor` only (main changelog). Archive links use
# `/changelog/N.x/#anchor` and are NOT processed by _ensure_saropa_link — if
# that changes, widen the pattern to allow an optional `N.x/` path segment.
_SAROPA_LINK_RE = re.compile(
    r'(?: · )?\[saropa\.com\]\(https://saropa\.com/developers/'
    + re.escape(_SAROPA_COM_SLUG)
    + r'/changelog/#[^)]*\)'
)


def _saropa_com_anchor(version: str) -> str:
    """Return the saropa.com anchor for *version*: dots become hyphens, ``v`` prefix.

    Added with the per-release saropa.com backlink: 4.5.1 -> ``v4-5-1``.
    """
    return "v" + version.replace(".", "-")


def _saropa_com_link(version: str) -> str:
    """Return the ``[saropa.com](...)`` markdown link for *version*."""
    return (
        f"[saropa.com](https://saropa.com/developers/{_SAROPA_COM_SLUG}"
        f"/changelog/#{_saropa_com_anchor(version)})"
    )


def _ensure_saropa_link(content: str, version: str) -> str:
    """Ensure the ``## [version]`` section's summary line carries the saropa.com link.

    Removes any legacy ``[log](...)`` GitHub link and its ``·`` separator,
    then adds the ``[saropa.com](...)`` link at the end of the summary line,
    or re-points an existing one at *version* (e.g. after a version bump).
    The summary line is the first non-blank, non-heading line of the section.
    Sections without a summary line are left untouched. Idempotent.
    """
    # Locate the section body: from the version heading to the next `## [`.
    head = re.search(rf'^## \[{re.escape(version)}\][^\n]*\n', content, re.MULTILINE)
    if not head:
        return content
    nxt = re.search(r'^## \[', content[head.end():], re.MULTILINE)
    end = head.end() + nxt.start() if nxt else len(content)
    section = content[head.end():end]

    # Summary line = first line that is neither blank, a heading, nor a list item.
    # Excludes `- `, `* `, and `1. ` so bullets under a heading without a summary
    # paragraph are not mistaken for the summary line.
    summary_match = re.search(r'^(?!#{2,3}\s|[ \t]*$|[-*]\s|\d+\.\s)(.+)$', section, re.MULTILINE)
    if not summary_match:
        # No summary paragraph: nothing to attach a link to.
        return content

    line = summary_match.group(0)

    # Strip the legacy [log] link together with its trailing separator so no
    # orphaned ` · ` is left between the summary text and the saropa.com link.
    new_line = re.sub(_LOG_LINK_RE.pattern + r'(?:[ \t]*·[ \t]*)?', '', line)
    # Clean any leftover separator at either end, then collapse double spaces
    # introduced by the removal.
    new_line = re.sub(r'[ \t]*·[ \t]*$', '', new_line)
    new_line = re.sub(r'^[ \t]*·[ \t]*', '', new_line)
    new_line = re.sub(r'  +', ' ', new_line)

    new_link = _saropa_com_link(version)
    # Match the link alone (without its optional separator) so the surrounding
    # text keeps its own spacing; any old ` · ` prefix is dropped first.
    new_line = re.sub(r'[ \t]*·[ \t]*(?=\[saropa\.com\])', ' ', new_line)
    saropa_match = re.search(r'\[saropa\.com\]\([^)]*\)', new_line)
    if saropa_match:
        # Present (current or stale): re-point it, idempotent when current.
        new_line = (
            new_line[:saropa_match.start()] + new_link + new_line[saropa_match.end():]
        )
    else:
        # Absent: append at the end of the summary line.
        new_line = new_line.rstrip() + ' ' + new_link

    # A line that was only a legacy link leaves a leading space; trim it.
    new_line = new_line.strip()

    section = section[:summary_match.start()] + new_line + section[summary_match.end():]
    return content[:head.end()] + section + content[end:]


def _mirror_to_extension_changelog(changelog_path: str, content: str) -> bool:
    """Write *content* to ``extension/CHANGELOG.md`` next to *changelog_path*.

    The extension ships its own copy of the changelog and the two files must
    stay byte-identical; writing both from the same string in the same step
    prevents drift between the root and extension copies. Only mirrors when
    the extension file already exists, so layouts (and unit tests using fake
    paths) without one are unaffected. Returns False only on a write error.
    """
    ext_path = os.path.join(os.path.dirname(changelog_path), "extension", "CHANGELOG.md")
    if not os.path.isfile(ext_path):
        return True
    try:
        with open(ext_path, "w", encoding="utf-8") as f:
            f.write(content)
    except OSError:
        fail("Could not write extension/CHANGELOG.md")
        return False
    return True


def _update_changelog_version(
    old_version: str,
    new_version: str,
    config: TargetConfig | None = None,
) -> bool:
    """Update an existing CHANGELOG version heading from old_version to new_version.

    Used when bumping a version due to tag conflicts — the CHANGELOG already
    has a stamped heading that needs to be updated to match the new version.
    """
    changelog_path = _changelog_for(config)
    try:
        with open(changelog_path, encoding="utf-8") as f:
            content = f.read()
    except OSError:
        fail("Could not read CHANGELOG.md")
        return False

    old_heading = f'## [{old_version}]'
    new_heading = f'## [{new_version}]'

    if old_heading not in content:
        # No heading to update — might be [Unreleased] which will be stamped later.
        # Still mirror: a previous run may have renamed the main file but failed
        # on the extension copy.
        return _mirror_to_extension_changelog(changelog_path, content)

    if new_heading in content:
        # New version heading already exists (possibly as "## [x.y.z] - Unreleased").
        # Renaming old_heading would create a duplicate — skip.
        # Still mirror in case a prior run wrote the main file but not the copy.
        ok(f"CHANGELOG: [{new_version}] already present, keeping [{old_version}] as-is")
        return _mirror_to_extension_changelog(changelog_path, content)

    updated = content.replace(old_heading, new_heading, 1)
    # Re-point the section's saropa.com backlink at the new version so the
    # anchor does not keep the old version after the heading rename.
    updated = _ensure_saropa_link(updated, new_version)
    try:
        with open(changelog_path, "w", encoding="utf-8") as f:
            f.write(updated)
    except OSError:
        fail("Could not write CHANGELOG.md")
        return False

    # Keep extension/CHANGELOG.md identical to the root file after the rename.
    if not _mirror_to_extension_changelog(changelog_path, updated):
        return False

    fix(f"CHANGELOG: [{old_version}] -> [{new_version}]")
    return True


def _stamp_changelog(
    version: str,
    config: TargetConfig | None = None,
) -> bool:
    """Stamp the CHANGELOG unreleased heading with *version*.

    Handles three formats:
    1. ``## [x.y.z] - Unreleased`` → ``## [x.y.z]`` (remove suffix)
    2. ``## [Unreleased]`` + existing ``## [x.y.z]`` → merge content into [x.y.z]
    3. ``## [Unreleased]`` alone → ``## [x.y.z]``

    In all cases a fresh empty ``## [Unreleased]`` section is re-added above
    the stamped heading so the CHANGELOG is ready for future changes.

    Note: Empty changelog validation is done earlier in validate_version_changelog.
    """
    changelog_path = _changelog_for(config)
    try:
        with open(changelog_path, encoding="utf-8") as f:
            content = f.read()
    except OSError:
        fail("Could not read CHANGELOG.md")
        return False

    stamped_heading = f'## [{version}]'

    # Case 1: ## [x.y.z] - Unreleased → just strip the suffix
    versioned_unrel = re.compile(
        rf'^(##\s*\[{re.escape(version)}\])\s*-\s*Unreleased\b[^\n]*',
        re.IGNORECASE | re.MULTILINE,
    )
    updated, count = versioned_unrel.subn(stamped_heading, content, count=1)
    if count:
        ok(f"CHANGELOG: [{version}] - Unreleased -> [{version}]")
    elif _changelog_has_version(version, content):
        # Case 2: existing [version] heading, optionally with [Unreleased] above.
        # If [Unreleased] exists, merge its content into [version].
        # If not, the changelog is already stamped — nothing to do.
        unrel_match = _UNPUBLISHED_HEADING_RE.search(content)
        if not unrel_match:
            # Version heading exists with no [Unreleased] — already stamped.
            updated = content
            ok(f"CHANGELOG: [{version}] already present")
        else:
            # [Unreleased] exists above [version] — merge unreleased content
            # into the version section so it's not orphaned.
            ver_re = re.compile(
                rf'^##\s*\[{re.escape(version)}\]',
                re.MULTILINE,
            )
            ver_match = ver_re.search(content, unrel_match.end())
            if not ver_match:
                fail(f"Could not find '## [{version}]' after [Unreleased].")
                return False
            # Extract content between [Unreleased] heading and [version] heading,
            # stripping any trailing --- separator.
            between = content[unrel_match.end():ver_match.start()]
            unreleased_body = re.sub(r'\s*---\s*$', '', between).strip()
            # Find end of the [version] heading line
            ver_line_end = content.find('\n', ver_match.start())
            if ver_line_end == -1:
                ver_line_end = len(content)
            # Rebuild: before [Unreleased] + [version] heading + merged content + rest
            before = content[:unrel_match.start()].rstrip('\n')
            ver_heading = content[ver_match.start():ver_line_end]
            after_ver = content[ver_line_end:]
            parts = [before, '\n\n', ver_heading]
            if unreleased_body:
                parts.append(f'\n\n{unreleased_body}')
            parts.append(after_ver)
            updated = ''.join(parts)
            ok(f"CHANGELOG: merged [Unreleased] into existing [{version}]")
    else:
        # Case 3: [Unreleased] → [version]
        updated, count = _UNPUBLISHED_HEADING_RE.subn(stamped_heading, content, count=1)
        if count == 0:
            fail("Could not find '## [Unreleased]' (or [Unpublished]/[Undefined]) in CHANGELOG.md")
            return False
        ok(f"CHANGELOG: [Unreleased] -> [{version}]")

    # Clean up triple+ blank lines
    updated = re.sub(r'\n{3,}', '\n\n', updated)

    # Ensure the stamped release's summary line carries the saropa.com
    # link (standalone format; legacy [log] links are stripped). Idempotent, so a second stamp of the
    # same version still hits the no-op check below.
    updated = _ensure_saropa_link(updated, version)

    # Skip write when content is unchanged — avoids dirtying the working
    # tree on a second call with the same version (e.g. extension target
    # after Dart already committed the stamped changelog).
    if updated == content:
        ok(f"CHANGELOG already up-to-date for [{version}]")
        # Still mirror: a previous run may have written the main file but
        # failed on the extension copy, so the mirror needs a second chance.
        return _mirror_to_extension_changelog(changelog_path, updated)

    try:
        with open(changelog_path, "w", encoding="utf-8") as f:
            f.write(updated)
    except OSError:
        fail("Could not write CHANGELOG.md")
        return False

    # Main write succeeded: copy the same content to extension/CHANGELOG.md so
    # the two changelogs stay identical after stamping.
    return _mirror_to_extension_changelog(changelog_path, updated)


# ── Tag Availability ──────────────────────────────────────


def _is_tagged(version: str, config: TargetConfig | None = None) -> bool:
    """Check whether the version tag already exists (target-aware)."""
    from modules.git_ops import is_version_tagged
    prefix = _tag_prefix_for(config)
    return is_version_tagged(version, prefix)


def _ensure_untagged_version(
    version: str,
    config: TargetConfig | None = None,
) -> tuple[str, bool, bool]:
    """If the version is already tagged, offer to bump and confirm in one step.

    Keeps prompting until an available tag is found or the user declines.
    Updates both the version file AND the CHANGELOG heading when bumping.
    Returns (resolved_version, success, already_confirmed).

    When a tag conflict is resolved, the user has already confirmed the version
    via the combined prompt, so caller can skip separate confirmation.
    """
    prefix = _tag_prefix_for(config)
    label = _version_file_label(config)
    original = version
    had_conflict = False

    while _is_tagged(version, config):
        had_conflict = True
        next_ver = _bump_version(version)
        warn(f"Tag '{prefix}{version}' already exists.")

        # Combined prompt: resolve conflict + confirm in one question.
        # "Bump to" is correct here because next_ver is auto-computed
        # (patch increment), not a version the user wrote in CHANGELOG.
        confirmed = _ask_version(next_ver, verb="Bump to")
        if confirmed is None:
            fail("Version not confirmed.")
            return version, False, False
        version = confirmed

    if version != original:
        if not _write_version(version, config):
            return version, False, False
        fix(f"{label}: {original} -> {C.WHITE}{version}{C.RESET}")
        if not _update_changelog_version(original, version, config):
            return version, False, False

    ok(f"Tag '{prefix}{version}' is available")
    return version, True, had_conflict


# ── Main Validation ───────────────────────────────────────


def _resolve_tagged_stale(
    pkg_version: str,
    next_ver: str,
    _max_cl: str,
    config: TargetConfig | None,
) -> tuple[str, bool | None, bool]:
    """Handle stale version when tag already exists.

    Returns (version, result, user_already_chose_version).

    *user_already_chose_version* is True when the bump prompt succeeded, so the
    caller should not ask again with "Publish as vX?" (duplicate and error-prone).
    """
    prefix = _tag_prefix_for(config)
    warn(f"{prefix}{pkg_version} is already released (tag exists).")

    if _changelog_has_unpublished_heading(config):
        pkg_version, bump_ok = _offer_bump_and_apply(
            pkg_version, next_ver,
            "Version not confirmed.",
            config=config,
        )
        return pkg_version, (None if bump_ok else False), bump_ok

    # Already released: only sensible action is to bump to next version.
    pkg_version, bump_ok = _offer_bump_and_apply(
        pkg_version, next_ver,
        "Version not confirmed. Add changelog entries and re-run.",
        config=config,
    )
    return pkg_version, (None if bump_ok else False), bump_ok


def _resolve_stale_version(
    pkg_version: str,
    max_cl: str,
    config: TargetConfig | None,
) -> tuple[str, bool | None, bool]:
    """Handle version < CHANGELOG max.

    Returns (version, result, user_already_chose_version).

    Auto-syncs the version file to match the CHANGELOG when the tag is not taken;
    the CHANGELOG is the source of truth for the intended next version.

    *result* is True/False for early return, or None to continue.
    """
    if _is_tagged(pkg_version, config):
        return _resolve_tagged_stale(pkg_version, max_cl, max_cl, config)

    # Auto-sync: version file is behind the CHANGELOG
    label = _version_file_label(config)
    if not _write_version(max_cl, config):
        return pkg_version, False, False
    fix(f"{label}: {pkg_version} -> {C.WHITE}{max_cl}{C.RESET} (synced to CHANGELOG)")
    return max_cl, None, False


def _confirm_version(
    version: str,
    config: TargetConfig | None,
) -> tuple[str, bool]:
    """Prompt user to confirm or override the version. Returns (version, ok)."""
    prefix = _tag_prefix_for(config)
    label = _version_file_label(config)

    if os.environ.get("PUBLISH_YES"):
        confirmed = version
    else:
        confirmed = _ask_version(version)
    if confirmed is None:
        fail("Version not confirmed. Press Y or Enter to confirm, or run with --yes.")
        return version, False
    if confirmed != version:
        if _is_tagged(confirmed, config):
            fail(f"Tag '{prefix}{confirmed}' already exists.")
            return confirmed, False
        if not _write_version(confirmed, config):
            return confirmed, False
        fix(f"{label}: {version} -> {C.WHITE}{confirmed}{C.RESET}")
        version = confirmed
    return version, True


def validate_version_changelog(
    config: TargetConfig | None = None,
) -> tuple[str, bool]:
    """Validate version, resolve tag conflicts, confirm, and stamp CHANGELOG."""
    from modules.target_config import DART, EXTENSION, read_max_version, read_version, write_version

    cfg = config if config is not None else EXTENSION
    label = _version_file_label(cfg)

    # Fail fast if a previous edit left duplicate version headings in the
    # CHANGELOG — _update_changelog_version would silently promote the wrong
    # section and ship a mangled file to pub.dev / marketplace.
    if not _check_no_duplicate_headings(cfg):
        return "unknown", False

    # Extension: use max of pubspec, package.json, and CHANGELOG so a stale
    # package.json cannot override the canonical version; then sync both files.
    if cfg.name == "extension":
        pkg_version = read_max_version()
        if pkg_version == "unknown":
            fail("Could not read version from pubspec.yaml, package.json, or CHANGELOG.md")
            return pkg_version, False
        # Sync version files to the resolved max so they stay in sync.
        for target in (DART, EXTENSION):
            current = read_version(target)
            if current != pkg_version:
                if write_version(target, pkg_version):
                    fix(f"{_version_file_label(target)}: {current} -> {C.WHITE}{pkg_version}{C.RESET} (synced)")
    else:
        pkg_version = read_version(cfg)
        if pkg_version == "unknown":
            fail(f"Could not read version from {label}")
            return pkg_version, False

    max_cl = _get_changelog_max_version(config)
    # After a successful "Use vX?" we skip the redundant "Publish as vX?" prompt.
    bump_prompt_confirmed_version = False
    if max_cl and _parse_semver(pkg_version) < _parse_semver(max_cl):
        pkg_version, result, bump_prompt_confirmed_version = _resolve_stale_version(
            pkg_version, max_cl, config
        )
        if result is not None:
            return pkg_version, result

    needs_stamp = _changelog_has_unpublished_heading(config)
    changelog_path = _changelog_for(config)
    try:
        with open(changelog_path, encoding="utf-8") as f:
            cl_content = f.read()
    except OSError:
        cl_content = ""

    if not needs_stamp:
        if not _changelog_has_version(pkg_version, cl_content):
            if not _ensure_unreleased_section(config):
                return pkg_version, False
            needs_stamp = True
            # Re-read after adding [Unreleased]
            try:
                with open(changelog_path, encoding="utf-8") as f:
                    cl_content = f.read()
            except OSError:
                cl_content = ""
        else:
            ok(f"CHANGELOG: ## [{pkg_version}] is ready")

    # Check for empty changelog section BEFORE asking for version confirmation
    if needs_stamp and not _unreleased_section_has_content(cl_content):
        warn("CHANGELOG [Unreleased] section has no entries.")
        if not ask_yn("Continue with empty changelog section?", default=False):
            fail("Add changelog entries before publishing.")
            return pkg_version, False

    version, tag_ok, already_confirmed = _ensure_untagged_version(pkg_version, config)
    if not tag_ok:
        return version, False

    # Skip confirmation if user already confirmed during tag conflict resolution
    # or during bump-from-released-tag (single prompt for that version decision).
    if not (already_confirmed or bump_prompt_confirmed_version):
        version, confirmed = _confirm_version(version, config)
        if not confirmed:
            return version, False

    if needs_stamp and not _stamp_changelog(version, config):
        return version, False

    ok(f"Version {C.WHITE}{version}{C.RESET} validated")
    return version, True


def sync_package_json_to_pubspec() -> bool:
    """Sync pubspec.yaml and package.json to the max of pubspec, package.json, and CHANGELOG."""
    from modules.target_config import DART, EXTENSION, read_max_version, read_version, write_version
    target_ver = read_max_version()
    if target_ver == "unknown":
        fail("Could not read version from pubspec.yaml, package.json, or CHANGELOG.md")
        return False
    dart_ver = read_version(DART)
    ext_ver = read_version(EXTENSION)
    if dart_ver == target_ver and ext_ver == target_ver:
        ok(f"pubspec.yaml and package.json already at {target_ver}")
        return True
    if dart_ver != target_ver and write_version(DART, target_ver):
        fix(f"pubspec.yaml: {dart_ver} -> {C.WHITE}{target_ver}{C.RESET}")
    if ext_ver != target_ver and write_version(EXTENSION, target_ver):
        fix(f"package.json: {ext_ver} -> {C.WHITE}{target_ver}{C.RESET}")
    return True
