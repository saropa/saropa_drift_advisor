# -*- coding: utf-8 -*-
"""CI release path for the VS Code extension: build in one job, publish to Open VSX in another.

The Marketplace and the GitHub release are still done locally by scripts/publish.py. The tag
push it makes (``ext-vX.Y.Z``) starts .github/workflows/publish-extension.yml, which calls
``publish.py --ci-build`` (packaging, no OIDC) and then ``publish.py --ci-openvsx`` (upload with
Open VSX trusted publishing, no stored token). Kept out of publish.py and ext_publish.py to
respect the 300-line file cap.
"""

from __future__ import annotations

import glob
import json
import os
import shutil

from modules.constants import C, EXTENSION_DIR, REPO_ROOT, REPO_URL, TAG_PREFIX, ExitCode
from modules.display import fail, info, ok
from modules.utils import run

# The workflow file name. open-vsx.org's trusted-publisher registration names this file, so
# renaming it silently breaks tokenless publishing. Single source for the script and the docs.
CI_WORKFLOW = "publish-extension.yml"

# Pinned so a new ovsx release cannot change what the OIDC job executes. 1.4.0 is the first
# line that accepts --trusted-publishing.
OVSX_PACKAGE = "ovsx@1.4.0"

# Pinned for the same reason: the build job must be reproducible from the tag.
VSCE_PACKAGE = "@vscode/vsce@4.1.1"

# --skip-duplicate makes a retried workflow run (or a run after a local publish) succeed
# instead of failing on "version already exists".
OVSX_PUBLISH = ["npx", "--yes", OVSX_PACKAGE, "publish", "--skip-duplicate"]

# CI logs are the only record of a runner build, so the tail is printed on success as well.
CI_LOG_LINES = 200

# Seconds before an Open VSX upload is abandoned.
_UPLOAD_TIMEOUT_SECS = 300

# Archive prefixes that must never ship. vsce packages the working tree, not git, so local
# generated folders leak into a local build; a clean CI checkout never has them, which is why
# this guard also protects the local path. Mirrors extension/.vscodeignore.
FORBIDDEN_IN_VSIX = (
    "extension/.saropa/", "extension/reports/", "extension/.dart_tool/", "extension/.dev/",
    "extension/scripts/", "extension/src/", "extension/test/", "extension/node_modules/",
    "extension/.vscode/",
)

# Whether this local run should also upload to Open VSX with OVSX_PAT (the --openvsx-local
# fallback). Module state because run_ext_publish() is not handed the parsed arguments.
_openvsx_local = False


def set_openvsx_local(value: bool) -> None:
    """Record the --openvsx-local flag so the local publish flow can consult it later."""
    global _openvsx_local
    _openvsx_local = value


def openvsx_local() -> bool:
    """True when the local run must upload to Open VSX itself instead of leaving it to CI."""
    return _openvsx_local


def expected_tag(version: str) -> str:
    """The tag form publish.py creates for an extension version (single source: TAG_PREFIX)."""
    return f"{TAG_PREFIX}{version}"


def workflow_url(package_json: str | None = None) -> str:
    """Actions page of the workflow, so the operator can watch the run the tag push started."""
    repo = REPO_URL
    try:
        with open(package_json or os.path.join(EXTENSION_DIR, "package.json"), encoding="utf-8") as fh:
            raw = (json.load(fh).get("repository") or {}).get("url", "")
        # package.json often carries a git+...git form that is not a browsable URL.
        raw = raw.removeprefix("git+").removesuffix(".git")
        repo = raw or REPO_URL
    except (OSError, ValueError, AttributeError):
        # Unreadable manifest: the constant is still the right repository.
        pass
    return f"{repo}/actions/workflows/{CI_WORKFLOW}"


def tail(result, lines: int = CI_LOG_LINES) -> str:
    """Last *lines* lines of a command's combined output, for the CI log."""
    text = "\n".join(p for p in (getattr(result, "stdout", ""), getattr(result, "stderr", "")) if p)
    return "\n".join(text.splitlines()[-lines:])


def forbidden_entries(names) -> list[str]:
    """Archive entries under a forbidden prefix (local output that must not ship)."""
    return [n for n in names if n.startswith(FORBIDDEN_IN_VSIX)]


def _stage_sources(source_dir: str, ext_dir: str) -> bool:
    """Copy the files that are generated or mirrored into extension/ at package time.

    A clean checkout lacks them (they are gitignored): the l10n bundles live at the repo root,
    and CHANGELOG.md / ABOUT_SAROPA.md are mirrored from the root copies.
    """
    bundles = sorted(glob.glob(os.path.join(source_dir, "l10n", "bundle.l10n*.json")))
    if not bundles:
        fail(f"No host l10n bundles found in {os.path.join(source_dir, 'l10n')}")
        return False
    dest = os.path.join(ext_dir, "l10n")
    # Wipe first so a locale deleted at the source cannot linger in the package.
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    for src in bundles:
        shutil.copy2(src, dest)
    for name in ("CHANGELOG.md", "ABOUT_SAROPA.md"):
        shutil.copy2(os.path.join(source_dir, name), os.path.join(ext_dir, name))
    return True


def package_vsix(ext_dir: str, source_dir: str) -> str | None:
    """Stage, package and check the .vsix inside *ext_dir*; returns its path or None."""
    if not _stage_sources(source_dir, ext_dir):
        return None
    # A stale file would otherwise be picked up as the artifact.
    for stale in glob.glob(os.path.join(ext_dir, "*.vsix")):
        os.remove(stale)
    # vscode:prepublish runs the TypeScript compile and NLS checks as part of packaging.
    res = run(["npx", "--yes", VSCE_PACKAGE, "package", "--no-dependencies"], cwd=ext_dir)
    print(tail(res))
    if res.returncode != 0:
        fail("Packaging failed.")
        return None
    files = glob.glob(os.path.join(ext_dir, "*.vsix"))
    if not files:
        fail("No .vsix file found after packaging.")
        return None
    # Same required-file and forbidden-folder checks as the local flow.
    # Imported here: ext_publish imports this module, so a top-level import would be a cycle.
    from modules.ext_publish import _verify_vsix_contents
    return files[0] if _verify_vsix_contents(files[0]) else None


def ci_build(tag: str, source: str | None = None) -> int:
    """Verify *tag* against package.json, then package the .vsix. Returns an exit code.

    Runs in the job without OIDC. The tag is data from the environment and is only ever
    compared, never executed.
    """
    # realpath: runners hand out 8.3 short names, and path comparisons must agree with git.
    source_dir = os.path.realpath(source) if source is not None else REPO_ROOT
    ext_dir = os.path.join(source_dir, "extension")
    manifest = os.path.join(ext_dir, "package.json")
    if not os.path.isfile(manifest):
        fail(f"No extension/package.json under {source_dir}")
        return ExitCode.PREREQUISITE_FAILED
    with open(manifest, encoding="utf-8") as fh:
        version = str(json.load(fh).get("version", ""))
    # An empty or mismatched tag must stop here: publishing a version the tag does not name
    # would put the wrong build on the registry.
    if not tag or tag != expected_tag(version):
        fail(f"Tag '{tag}' does not match extension/package.json version {version} "
             f"(expected {expected_tag(version)})")
        return ExitCode.VERSION_INVALID
    info(f"Tag {tag} matches version {version}")
    vsix = package_vsix(ext_dir, source_dir)
    if vsix is None:
        return ExitCode.PACKAGE_FAILED
    ok(f"Packaged {os.path.basename(vsix)}")
    return ExitCode.SUCCESS


def ci_openvsx(vsix: str) -> int:
    """Upload *vsix* to Open VSX with trusted publishing. Returns an exit code."""
    if not os.path.isfile(vsix):
        fail(f"No such file: {vsix}")
        return ExitCode.PACKAGE_FAILED
    # A stored token takes precedence over OIDC inside ovsx, so remove it: the run must prove
    # the tokenless path works and never fall back to a long-lived secret.
    env = {k: v for k, v in os.environ.items() if k != "OVSX_PAT"}
    res = run([*OVSX_PUBLISH, "--trusted-publishing", str(vsix)], env=env, timeout=_UPLOAD_TIMEOUT_SECS)
    print(tail(res))
    if res.returncode != 0:
        fail("Open VSX publish failed.")
        return ExitCode.OPENVSX_FAILED
    ok("Open VSX publish finished")
    return ExitCode.SUCCESS


def print_workflow_hint() -> None:
    """After the tag push: where Open VSX publishing happens and where to watch it."""
    info(f"Open VSX is published by CI ({CI_WORKFLOW}) after the tag push.")
    info(f"Watch it: {C.WHITE}{workflow_url()}{C.RESET}")
    info("Fallback: rerun with --openvsx-local and OVSX_PAT set.")
