#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Unified publish pipeline for saropa_drift_advisor.

Supports both the Dart package (pub.dev) and VS Code extension
(Marketplace / Open VSX) from a single entry point.

Usage:
    python scripts/publish.py                     # Interactive menu
    python scripts/publish.py all                 # Full pipeline (Dart + Extension)
    python scripts/publish.py dart                # Dart package only (pub.dev)
    python scripts/publish.py extension           # VS Code extension only (Marketplace)
    python scripts/publish.py analyze             # Full analysis without publishing
    python scripts/publish.py openvsx             # Republish existing .vsix to Open VSX
    python scripts/publish.py dart --bump minor   # Bump version before validation
    python scripts/publish.py --resume            # Retry publish from last checkpoint
    python scripts/publish.py analyze --ci        # Non-interactive (all prompts use defaults)
    python scripts/publish.py extension --openvsx-local  # Also upload to Open VSX from here (OVSX_PAT)

Open VSX is normally published by .github/workflows/publish-extension.yml (OIDC, no token)
after the ext-v tag push. CI only: --ci-build TAG [--ci-source DIR], --ci-openvsx VSIX.

Exit codes match the ExitCode enum in modules/constants.py.
"""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

# Ensure the scripts/ directory is on sys.path so `from modules ...` works
# regardless of which directory the script is invoked from.
# Without this, running `python d:\src\...\scripts\publish.py` from another
# directory would fail to locate the `modules` package sitting beside this file.
sys.path.insert(0, str(Path(__file__).resolve().parent))

# Ensure colorama is available so modules.constants can init it on Windows.
# colorama translates ANSI escape sequences into Win32 console calls, which
# is required for coloured output on the classic Windows terminal (cmd.exe).
# If the package is missing we install it silently before any module import
# that depends on it.
try:
    import colorama  # noqa: F401
except ImportError:
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "colorama", "-q"],
        check=False,
        capture_output=True,
    )

# Now that prerequisites are satisfied, import project modules.
# C provides colour/style constants (BOLD, CYAN, etc.), ExitCode is the
# canonical set of integer exit codes, and the two path constants point
# to the repository root and the VS Code extension sub-directory.
from modules.constants import C, CHECKPOINT_PATH, ExitCode, REPO_ROOT, EXTENSION_DIR
from modules.display import (
    ask_yn, close_publish_log, dim, heading, info, open_publish_log,
    set_ci_mode, show_logo, warn,
)

# Reusable cancellation message shown whenever the user aborts a publish.
MSG_PUBLISH_CANCELLED = "Publish cancelled by user."


# ── Checkpoint ──────────────────────────────────────────────
# After a successful analysis phase the pipeline writes a small JSON
# checkpoint so that a failed publish can be retried with ``--resume``
# without re-running every analysis step.


def _save_checkpoint(
    target: str,
    dart_version: str,
    ext_version: str,
    vsix_path: str | None,
    results: list[tuple[str, bool, float]],
    ext_lint_report: str | None,
) -> None:
    """Persist pipeline state to disk after a successful analysis phase.

    The checkpoint stores everything ``_run_publish`` needs so the user can
    retry with ``--resume`` if the publish leg fails (network timeout,
    expired token, etc.).
    """
    data = {
        "target": target,
        "dart_version": dart_version,
        "ext_version": ext_version,
        "vsix_path": vsix_path,
        "ext_lint_report": ext_lint_report,
        # results is a list of (name, passed, elapsed) tuples — store as-is.
        "results": results,
    }
    with open(CHECKPOINT_PATH, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
    info(f"Checkpoint saved → {os.path.basename(CHECKPOINT_PATH)}")


def _load_checkpoint() -> dict | None:
    """Load a previously saved checkpoint, or return None if missing/corrupt.

    Validates that the checkpoint file exists and contains the required
    keys.  Returns a dict with the same structure written by
    ``_save_checkpoint``, or None on any error.
    """
    if not os.path.isfile(CHECKPOINT_PATH):
        return None
    try:
        with open(CHECKPOINT_PATH, "r", encoding="utf-8") as fh:
            data = json.load(fh)

        # Sanity-check: all required keys must be present.
        required = {"target", "dart_version", "ext_version", "results"}
        if not required.issubset(data.keys()):
            warn("Checkpoint file is missing required fields — ignoring.")
            return None

        # Restore results tuples (JSON deserializes them as lists).
        data["results"] = [tuple(r) for r in data["results"]]
        return data
    except (json.JSONDecodeError, OSError) as exc:
        warn(f"Could not read checkpoint: {exc}")
        return None


def _delete_checkpoint() -> None:
    """Remove the checkpoint file after a successful publish."""
    try:
        os.remove(CHECKPOINT_PATH)
    except FileNotFoundError:
        pass


# ── CLI ──────────────────────────────────────────────────────

# Registry of boolean CLI flags.
# Each tuple is (flag-name, help-text).  They are added to argparse
# dynamically in `parse_args()` so new flags only require a single edit here.
_CLI_FLAGS = [
    ("--analyze-only", "Run analysis + build + package only. No publish."),
    ("--ci", "Non-interactive mode: all prompts use defaults, implies --yes --no-logo. "
             "Tokens (VSCE_PAT, OVSX_PAT) must be set via env vars."),
    ("--yes", "Accept version without prompting (CI mode)."),
    ("--skip-tests", "Skip test steps."),
    ("--skip-lint", "Skip saropa_lints scan step (extension pipeline)."),
    ("--skip-extensions", "Skip VS Code extension checks."),
    ("--skip-global-npm", "Skip global npm package checks."),
    ("--auto-install", "Auto-install .vsix without prompting (CI)."),
    ("--no-logo", "Suppress the Saropa ASCII art logo."),
    ("--resume", "Skip analysis and retry publish from the last checkpoint."),
    ("--openvsx-local", "Also publish to Open VSX from this machine with OVSX_PAT "
                        "(fallback; CI normally publishes it after the tag push)."),
]

# Map of target names to human-readable descriptions.
# Ordering matters: the interactive menu number (1-N) is derived from
# insertion order, so "all" is always option 1.
_TARGETS = {
    "all": "Full pipeline: Dart package + VS Code extension (pub.dev & Marketplace)",
    "dart": "Dart package only: validate, test, and publish to pub.dev",
    "extension": "VS Code extension only: compile, package, and publish to Marketplace",
    "analyze": "Analysis only: run all checks and packaging without publishing",
    "openvsx": "Open VSX republish: upload existing .vsix to Open VSX registry",
}

# Pre-computed list of target keys for index-based lookup in the interactive
# menu (e.g. user types "2" → _TARGET_KEYS[1] → "dart").
_TARGET_KEYS = list(_TARGETS.keys())


def _prompt_target() -> str:
    """Interactively ask the user which target to publish.

    Displays a numbered menu of all available targets and loops until the
    user provides a valid selection (by number or by name).  Ctrl-C / EOF
    triggers a clean exit with USER_CANCELLED.
    """
    print(f"\n  {C.BOLD}Which target do you want to build/publish?{C.RESET}\n")

    # Print each target as a numbered, colour-coded menu item.
    for i, (key, desc) in enumerate(_TARGETS.items(), 1):
        print(f"    {C.CYAN}{i}{C.RESET}) {C.WHITE}{key:10}{C.RESET} {dim(desc)}")
    print()

    # Prompt in a loop until we get a valid answer.
    while True:
        try:
            choice = input(f"  {C.YELLOW}Enter choice (1-{len(_TARGETS)}) [1]: {C.RESET}").strip()
        except (EOFError, KeyboardInterrupt):
            # User pressed Ctrl-C or stdin closed — exit gracefully.
            print()
            sys.exit(ExitCode.USER_CANCELLED)

        # Default to first target when the user just presses Enter.
        if not choice:
            return _TARGET_KEYS[0]

        # Accept a numeric index (1-based).
        if choice in {str(i) for i in range(1, len(_TARGETS) + 1)}:
            return _TARGET_KEYS[int(choice) - 1]

        # Also accept the target name directly (case-insensitive).
        if choice.lower() in _TARGET_KEYS:
            return choice.lower()

        # Invalid input — show an error hint and loop again.
        print(f"  {C.RED}Invalid choice. Please enter 1-{len(_TARGETS)} or a target name.{C.RESET}")


def parse_args() -> argparse.Namespace:
    """Parse command-line arguments and return a Namespace.

    If no positional `target` argument is supplied on the command line,
    the user is prompted interactively via `_prompt_target()`.
    """
    parser = argparse.ArgumentParser(
        description="Saropa Drift -- Unified Publish Pipeline",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )

    # Positional argument: target (optional — prompted if omitted).
    parser.add_argument(
        "target",
        nargs="?",
        choices=_TARGET_KEYS,
        default=None,
        help="Which target to build/publish (prompted if omitted).",
    )

    # Optional --bump flag to increment the version before validation.
    parser.add_argument(
        "--bump",
        choices=["patch", "minor", "major"],
        default=None,
        help="Bump version before validation (patch, minor, or major).",
    )

    # Dynamically register every boolean flag defined in _CLI_FLAGS.
    for flag, help_text in _CLI_FLAGS:
        parser.add_argument(flag, action="store_true", help=help_text)

    # CI-only modes used by the publish-extension workflow. Mutually exclusive: one run either
    # builds or uploads, never both, so each job keeps its own permissions.
    ci_group = parser.add_mutually_exclusive_group()
    ci_group.add_argument("--ci-build", metavar="TAG",
                          help="CI only: verify TAG against package.json and package the .vsix.")
    ci_group.add_argument("--ci-openvsx", metavar="VSIX",
                          help="CI only: publish VSIX to Open VSX with trusted publishing.")
    parser.add_argument("--ci-source", metavar="DIR", default=None,
                        help="CI only: checkout to package (with --ci-build).")

    args = parser.parse_args()

    # --ci-source alone would be ignored and a real release would start: refuse it.
    if args.ci_source is not None and args.ci_build is None:
        parser.error("--ci-source is only valid with --ci-build")
    # `is not None`, not truthiness: an empty TAG must still take the CI path and fail the
    # version check rather than fall through to the interactive release flow.
    args.ci_mode = args.ci_build is not None or args.ci_openvsx is not None
    if args.ci_mode:
        return args

    # --ci implies --yes and --no-logo, and activates the global CI_MODE
    # flag so every interactive helper in display.py returns defaults.
    if args.ci:
        set_ci_mode(True)
        args.yes = True
        args.no_logo = True
        # A target is mandatory in CI mode — there's no human to pick one.
        if args.target is None and not args.resume:
            parser.error("--ci requires an explicit target (e.g. 'dart', 'extension', 'all')")

    # Fall back to interactive prompt when no target was given.
    # --resume reads the target from the checkpoint file, so skip the prompt.
    if args.target is None and not args.resume:
        args.target = _prompt_target()

    return args


# ── Target Info ──────────────────────────────────────────────


def _read_banner_version(target: str) -> str:
    """Read the version to display in the startup banner.

    For extension-related targets the version is the *maximum* of the Dart
    and extension versions (they can drift apart during development).  For
    Dart-only targets we read the Dart pubspec version directly.
    """
    if target in ("extension", "openvsx"):
        # Extension targets: show the highest version across both packages
        # so the banner is never misleadingly low.
        from modules.target_config import read_max_version
        return read_max_version()

    # Dart or combined targets: read the Dart pubspec.yaml version.
    from modules.target_config import DART, read_version
    return read_version(DART)


def _print_target_info(target: str, version: str) -> None:
    """Print target label, version, and relevant directory paths after the logo.

    Gives the user a clear summary of what is about to run before any
    long-running steps begin.
    """
    # Human-friendly labels for each target key.
    labels = {
        "all": "Full Pipeline",
        "dart": "Dart Package",
        "extension": "VS Code Extension",
        "analyze": "Analysis Only",
        "openvsx": "Open VSX Republish",
    }
    print(f"\n  {C.BOLD}{labels[target]}{C.RESET}  {dim(f'v{version}')}")
    print(f"  Project root: {dim(REPO_ROOT)}")

    # Only show the extension directory when the pipeline will actually use it.
    if target in ("extension", "all", "openvsx", "analyze"):
        print(f"  Extension:    {dim(EXTENSION_DIR)}")


# ── Results ──────────────────────────────────────────────────


def _print_results(
    results: list[tuple[str, bool, float]],
    version: str,
    vsix_path: str | None = None,
    lint_report_path: str | None = None,
) -> str | None:
    """Save a timestamped report, print the step-timing chart, and return
    the path to the saved report file.

    Parameters
    ----------
    results : list of (step_name, passed, elapsed_seconds)
        Accumulated pipeline results from every step that has run so far.
    version : str
        The release version string (used in the report filename).
    vsix_path : str or None
        Path to the packaged .vsix file, if one was produced.
    lint_report_path : str or None
        When the extension pipeline ran saropa_lints, this is the path to
        the scan report.  It gets copied into the reports/ folder and
        referenced in the summary so the user can review lint findings.
    """
    from modules.report import save_report, print_timing, print_report_path

    # Persist the report to disk (reports/YYYYMMDD/...).
    report = save_report(
        results, version or "unknown", vsix_path, lint_report_path=lint_report_path
    )

    # Print a visual bar chart of elapsed time per step.
    print_timing(results)

    # Print the absolute path to the saved report so the user can find it.
    print_report_path(report)
    return report


# ── Exit Codes ───────────────────────────────────────────────

# Maps each pipeline step name to the most appropriate ExitCode when that
# step fails.  This keeps exit-code logic centralized rather than scattered
# across individual step functions.  When a step fails, `_exit_code_from_results`
# looks up the failing step name here to determine the process exit code.
_STEP_EXIT_CODES = {
    # ── Shared steps (used by both Dart and Extension pipelines) ──
    "git": ExitCode.PREREQUISITE_FAILED,
    "GitHub CLI": ExitCode.PREREQUISITE_FAILED,
    "Working tree": ExitCode.WORKING_TREE_DIRTY,
    "Remote sync": ExitCode.REMOTE_SYNC_FAILED,
    "Git commit & push": ExitCode.GIT_FAILED,
    "Git tag": ExitCode.GIT_FAILED,
    "GitHub release": ExitCode.RELEASE_FAILED,

    # ── Dart-specific steps ──
    "Dart SDK": ExitCode.PREREQUISITE_FAILED,
    "Flutter SDK": ExitCode.PREREQUISITE_FAILED,
    "Publish workflow": ExitCode.PREREQUISITE_FAILED,
    # Web asset steps run during Dart analysis; a failed install is a
    # dependency problem, the rest are quality gates.
    "npm ci": ExitCode.DEPENDENCY_FAILED,
    "Web assets sync": ExitCode.QUALITY_FAILED,
    "Web bundle sync": ExitCode.QUALITY_FAILED,
    "Web build manifest": ExitCode.QUALITY_FAILED,
    "Server constants version": ExitCode.QUALITY_FAILED,
    "API doc version": ExitCode.QUALITY_FAILED,
    "Dart format": ExitCode.QUALITY_FAILED,
    "Dart tests": ExitCode.TEST_FAILED,
    "Dart analysis": ExitCode.QUALITY_FAILED,
    "Dart docs": ExitCode.QUALITY_FAILED,
    "Dart dry-run": ExitCode.QUALITY_FAILED,
    "Dart version": ExitCode.VERSION_INVALID,
    "pub.dev publish": ExitCode.PUBLISH_FAILED,

    # ── Extension-specific steps ──
    "Node.js": ExitCode.PREREQUISITE_FAILED,
    "npm": ExitCode.PREREQUISITE_FAILED,
    "VS Code CLI": ExitCode.PREREQUISITE_FAILED,
    "vsce PAT": ExitCode.PREREQUISITE_FAILED,
    "Global npm pkgs": ExitCode.PREREQUISITE_FAILED,
    "VS Code extensions": ExitCode.PREREQUISITE_FAILED,
    "Dependencies": ExitCode.DEPENDENCY_FAILED,
    "VS Code API compatibility": ExitCode.DEPENDENCY_FAILED,
    "Compile": ExitCode.COMPILE_FAILED,
    "Tests": ExitCode.TEST_FAILED,
    "File line limits": ExitCode.QUALITY_FAILED,
    "Lint (saropa_lints)": ExitCode.QUALITY_FAILED,
    "Version validation": ExitCode.VERSION_INVALID,
    "Package": ExitCode.PACKAGE_FAILED,
    "Marketplace publish": ExitCode.PUBLISH_FAILED,
    "Open VSX publish": ExitCode.OPENVSX_FAILED,
    "Store propagation": ExitCode.STORE_VERSION_MISMATCH,
}


def _exit_code_from_results(
    results: list[tuple[str, bool, float]],
) -> int:
    """Derive an exit code from the pipeline results.

    Walks the results list in *reverse* order so that the most recently
    recorded failure determines the exit code.  This is intentional: if
    multiple steps fail, the last one is typically the most actionable
    (earlier failures may cascade).

    Falls back to a generic exit code of 1 if the failing step name is
    not in `_STEP_EXIT_CODES` (should not happen, but guards against
    new steps being added without a mapping).
    """
    for name, passed, _ in reversed(results):
        if not passed:
            return _STEP_EXIT_CODES.get(name, 1)
    # No failures found — should not reach here if called after a failure,
    # but return 1 as a safe fallback.
    return 1


# ── Main ─────────────────────────────────────────────────────


def _run_analysis(args, target, results):
    """Run per-target analysis phases (Dart, Extension, or both).

    Returns a 5-tuple:
        dart_version  – version string read from pubspec.yaml (or empty)
        ext_version   – version string read from package.json (or empty)
        vsix_path     – filesystem path to the packaged .vsix (or None)
        ok            – True if all analysis steps passed
        ext_lint_report – path to the saropa_lints scan report (or None)

    Each sub-pipeline is imported lazily to keep startup fast and to avoid
    importing extension modules when only the Dart target is selected.
    """
    dart_version = ""
    ext_version = ""
    vsix_path = None
    ext_lint_report = None

    # ── Dart analysis leg ──
    if target in ("dart", "all"):
        from modules.pipeline import run_dart_analysis

        dart_version, dart_ok = run_dart_analysis(args, results)
        if not dart_ok:
            # Bail early — no point running the extension leg if Dart failed.
            return dart_version, ext_version, vsix_path, False, None

    # ── Extension analysis leg ──
    if target in ("extension", "all"):
        from modules.pipeline import run_ext_analysis, package_and_install

        ext_args = args
        if target == "all":
            # When running the full "all" pipeline the Dart leg has already
            # prompted the user to confirm the release version and checked
            # the working tree / remote sync.  Duplicate prompts are confusing,
            # so we clone the args namespace and set flags to skip them in the
            # extension leg.
            import argparse as _argparse
            ext_args = _argparse.Namespace(**vars(args))
            ext_args.yes = True
            ext_args._skip_git_state = True

        # Run extension-specific analysis (compile, tests, lint, etc.).
        ext_version, ext_ok, ext_lint_report = run_ext_analysis(ext_args, results)
        if not ext_ok:
            return dart_version, ext_version, vsix_path, False, None

        # Package the extension into a .vsix and optionally install it
        # locally so the developer can smoke-test before publishing.
        vsix_path = package_and_install(args, results, ext_version)
        if not vsix_path:
            # Packaging failed — report and bail.
            return dart_version, ext_version, vsix_path, False, None

    return dart_version, ext_version, vsix_path, True, ext_lint_report


def _confirm_dart_publish(version: str) -> bool:
    """Show a summary of what a Dart-only publish will do and ask for
    explicit confirmation before proceeding.

    Returns True if the user accepts, False otherwise.
    """
    print(f"\n  {C.BOLD}{C.YELLOW}Dart Publish Summary{C.RESET}")
    print(f"  {'-' * 40}")
    print(f"  Version: {C.WHITE}v{version}{C.RESET}")
    print(f"  Tag:     {C.WHITE}v{version}{C.RESET}")

    # List every irreversible action so the user knows exactly what will happen.
    print(f"\n  {C.YELLOW}This will:{C.RESET}")
    print("    1. Commit and push to origin")
    print(f"    2. Create git tag v{version}")
    print("    3. Trigger GitHub Actions publish to pub.dev")
    print("    4. Create GitHub release")
    print(f"\n  {C.RED}These actions are irreversible.{C.RESET}")

    # Default to "yes" so a bare Enter proceeds with the publish.
    return ask_yn("Proceed with publish?", default=True)


def _confirm_full_publish(dart_version: str, ext_version: str) -> bool:
    """Show a combined summary for the 'all' target (Dart + Extension)
    and ask for explicit confirmation.

    This is the "big red button" prompt — it covers two registries and
    multiple git tags, so we display as much detail as possible.

    Returns True if the user accepts, False otherwise.
    """
    from modules.constants import MARKETPLACE_EXTENSION_ID, REPO_URL, TAG_PREFIX

    # Extension tags use a distinct prefix (e.g. "ext-v") to avoid
    # colliding with Dart package tags (plain "v").
    ext_tag = f"{TAG_PREFIX}{ext_version}"

    print(f"\n  {C.BOLD}{C.YELLOW}Full Publish Summary{C.RESET}")
    print(f"  {'-' * 40}")

    # Dart section of the summary.
    print(f"\n  {C.CYAN}Dart Package (pub.dev){C.RESET}")
    print(f"    Version: {C.WHITE}v{dart_version}{C.RESET}")
    print(f"    Tag:     {C.WHITE}v{dart_version}{C.RESET}")

    # Extension section of the summary.
    print(f"\n  {C.CYAN}VS Code Extension (Marketplace){C.RESET}")
    print(f"    Version: {C.WHITE}v{ext_version}{C.RESET}")
    print(f"    Tag:     {C.WHITE}{ext_tag}{C.RESET}")
    print(f"    ID:      {C.WHITE}{MARKETPLACE_EXTENSION_ID}{C.RESET}")

    # Exhaustive list of side-effects.
    print(f"\n  {C.YELLOW}This will:{C.RESET}")
    print("    1. Commit and push to origin")
    print(f"    2. Create git tags v{dart_version} + {ext_tag}")
    print("    3. Publish Dart package to pub.dev (via GitHub Actions)")
    print("    4. Publish extension to VS Code Marketplace + Open VSX")
    print("    5. Create GitHub releases for both")
    print(f"\n  {C.RED}These actions are irreversible.{C.RESET}")

    # Default to "yes" so a bare Enter proceeds with the publish.
    return ask_yn("Proceed with publish?", default=True)


def _run_publish(target, dart_version, ext_version, vsix_path, results, ext_lint_report=None):
    """Execute the actual publish steps for the selected target(s).

    This function is called only after analysis has passed and the user
    has been shown a confirmation prompt.  Each target branch imports its
    publish module lazily and runs the relevant steps.

    Returns an ExitCode integer on failure, or None on success.
    """
    heading("Publish Confirmation")

    # ── Confirmation gates ──
    # Each target has its own confirmation function because the summary
    # details differ (tags, registries, side-effects).
    if target == "all":
        if not _confirm_full_publish(dart_version, ext_version):
            info(MSG_PUBLISH_CANCELLED)
            return ExitCode.USER_CANCELLED
    elif target == "dart":
        if not _confirm_dart_publish(dart_version):
            info(MSG_PUBLISH_CANCELLED)
            return ExitCode.USER_CANCELLED
    elif target == "extension":
        # Extension uses its own confirmation dialog from the ext_publish
        # module because it includes Marketplace-specific details.
        from modules.ext_publish import confirm_publish
        if not confirm_publish(ext_version):
            info(MSG_PUBLISH_CANCELLED)
            return ExitCode.USER_CANCELLED

    # ── Dart publish ──
    if target in ("dart", "all"):
        from modules.dart_publish import run_dart_publish
        if not run_dart_publish(dart_version, results):
            # Dart publish failed — print report and return the mapped exit code.
            _print_results(results, dart_version)
            return _exit_code_from_results(results)

    # ── Extension publish ──
    if target in ("extension", "all"):
        from modules.ext_publish import run_ext_publish
        if not run_ext_publish(ext_version, vsix_path, results):
            # Extension publish failed — include lint report in the summary
            # so the user can review any quality findings alongside the failure.
            _print_results(results, ext_version, vsix_path, lint_report_path=ext_lint_report)
            return _exit_code_from_results(results)

    # All publish steps succeeded.
    return None


def main() -> int:
    """Top-level entry point for the publish pipeline.

    Orchestrates the overall flow:
        1. Show the Saropa ASCII art logo (unless suppressed with --no-logo).
        2. Open the publish log file (tee'd alongside console output).
        3. Run the inner pipeline (analysis → package → publish).
        4. Guarantee the log file is closed even if an exception occurs.

    Returns an integer exit code suitable for `sys.exit()`.
    """
    # The --no-logo and --ci flags are checked via sys.argv *before* argparse
    # runs so the logo can be suppressed before the argument parser fires.
    # --ci implies --no-logo to keep non-interactive output clean.
    # The --ci-* flags (workflow runs) also suppress the logo to keep the runner log clean.
    if ("--no-logo" not in sys.argv and "--ci" not in sys.argv
            and not any(a.startswith("--ci-") for a in sys.argv)):
        show_logo()

    # Open a log file that mirrors all console output for later review.
    open_publish_log()
    try:
        return _main_inner()
    finally:
        # Always close the log — even on unhandled exceptions — to flush
        # buffered output and release the file handle.
        close_publish_log()


def _run_openvsx_only() -> int:
    """Publish the most recently built .vsix to Open VSX without running
    the full analysis/build pipeline.

    This is a convenience shortcut for re-publishing to Open VSX after a
    Marketplace publish has already succeeded, e.g. when the Open VSX
    publish timed out or failed transiently.

    Returns an ExitCode integer.
    """
    import glob
    import os
    from modules.ext_prereqs import get_ovsx_pat
    from modules.ext_publish import publish_openvsx, _save_ovsx_pat_to_env

    # Find all .vsix files in the repo root (where step_package() now places
    # them) and fall back to extension/ for builds made before this change.
    from modules.constants import REPO_ROOT
    vsix_files = sorted(
        glob.glob(os.path.join(REPO_ROOT, "*.vsix"))
        + glob.glob(os.path.join(EXTENSION_DIR, "*.vsix")),
        key=os.path.getmtime,
    )

    if not vsix_files:
        from modules.display import fail
        fail(f"No .vsix found in {REPO_ROOT} or {EXTENSION_DIR}. Run 'extension' target first.")
        return ExitCode.PACKAGE_FAILED

    # Use the newest .vsix file (last after sort-by-mtime).
    vsix_path = vsix_files[-1]
    info(f"Using: {os.path.basename(vsix_path)}")

    # Attempt to retrieve the Open VSX Personal Access Token from the
    # environment or a cached .env file.
    pat = get_ovsx_pat()
    if not pat:
        from modules.display import CI_MODE
        if CI_MODE:
            # CI mode — tokens must be pre-set via env vars, no prompting.
            from modules.display import fail
            fail("CI mode: OVSX_PAT not set. Cannot publish to Open VSX.")
            return ExitCode.PREREQUISITE_FAILED

        # No cached token — prompt the user to paste one interactively.
        try:
            import getpass
            info(f"Token page: {C.WHITE}https://open-vsx.org/user-settings/tokens{C.RESET}")
            pat = (getpass.getpass(
                prompt="  Paste Open VSX token: ",
            ) or "").strip()

            if pat:
                # Cache the token for this session and persist it to .env
                # so subsequent runs don't need to prompt again.
                os.environ["OVSX_PAT"] = pat
                _save_ovsx_pat_to_env(pat)
        except (EOFError, KeyboardInterrupt):
            # User cancelled the token prompt.
            pat = ""

    if not pat:
        from modules.display import fail
        fail("No OVSX_PAT. Cannot publish to Open VSX.")
        return ExitCode.PREREQUISITE_FAILED

    # Publish the .vsix to Open VSX and return the appropriate exit code.
    if publish_openvsx(vsix_path):
        return ExitCode.SUCCESS
    return ExitCode.OPENVSX_FAILED


def _resume_from_checkpoint() -> int:
    """Load a checkpoint from a previous analysis run and jump to publish.

    Called when the user passes ``--resume``.  Prints a summary of the
    saved state so the user can confirm before proceeding.

    Returns an integer exit code.
    """
    from modules.display import fail

    checkpoint = _load_checkpoint()
    if checkpoint is None:
        fail("No valid checkpoint found. Run a full pipeline first.")
        return ExitCode.PREREQUISITE_FAILED

    target = checkpoint["target"]
    dart_ver = checkpoint["dart_version"]
    ext_ver = checkpoint["ext_version"]
    vsix_path = checkpoint.get("vsix_path")
    ext_lint_report = checkpoint.get("ext_lint_report")
    results = checkpoint["results"]

    # If the checkpoint references a .vsix that no longer exists on disk,
    # warn early rather than failing mid-publish.
    if vsix_path and not os.path.isfile(vsix_path):
        fail(f"Checkpoint references missing .vsix: {vsix_path}")
        _delete_checkpoint()
        return ExitCode.PACKAGE_FAILED

    # Show what we're resuming so the user can sanity-check.
    version = ext_ver or dart_ver
    print(f"\n  {C.BOLD}{C.CYAN}Resuming from checkpoint{C.RESET}")
    print(f"  Target:  {C.WHITE}{target}{C.RESET}")
    if dart_ver:
        print(f"  Dart:    {C.WHITE}v{dart_ver}{C.RESET}")
    if ext_ver:
        print(f"  Ext:     {C.WHITE}v{ext_ver}{C.RESET}")
    if vsix_path:
        print(f"  VSIX:    {dim(os.path.basename(vsix_path))}")

    # Count how many analysis steps passed previously.
    passed = sum(1 for _, ok, _ in results if ok)
    print(f"  Prior:   {C.GREEN}{passed} step(s) passed{C.RESET}")
    print()

    # Proceed directly to publish — skip the entire analysis phase.
    err = _run_publish(target, dart_ver, ext_ver, vsix_path, results, ext_lint_report)

    if err is None:
        # Publish succeeded — clean up the checkpoint file.
        _delete_checkpoint()
        return ExitCode.SUCCESS

    # Publish failed again — leave the checkpoint in place so the user
    # can fix the issue and retry with --resume once more.
    info("Checkpoint preserved — fix the issue and run --resume again.")
    return err


def _main_inner() -> int:
    """Core pipeline logic: parse args → analyse → package → publish.

    Separated from `main()` so that log open/close can wrap it in a
    try/finally without cluttering the control flow.

    Returns an integer exit code.
    """
    args = parse_args()

    # ── CI modes (workflow only) ──
    # Return before any release step: these must never commit, push, tag or release.
    if args.ci_mode:
        from modules.ci_release import ci_build, ci_openvsx
        if args.ci_build is not None:
            return ci_build(args.ci_build, args.ci_source)
        return ci_openvsx(args.ci_openvsx)

    # Remember the local Open VSX fallback for the publish steps (not passed through them).
    from modules.ci_release import set_openvsx_local
    set_openvsx_local(args.openvsx_local)

    # ── Resume from checkpoint ──
    # When --resume is passed, skip the entire analysis phase and jump
    # straight to publish using state saved from the last successful
    # analysis run.  This lets you retry a failed publish (network
    # timeout, expired token, etc.) without re-running every check.
    if args.resume:
        return _resume_from_checkpoint()

    target = args.target

    # Read the version for the banner.  For "openvsx" and "analyze" targets
    # we display the extension version since those targets ultimately
    # operate on the extension artefact.
    version = _read_banner_version(target if target not in ("openvsx", "analyze") else "extension")

    # Accumulator for step results: each entry is (step_name, passed, elapsed_seconds).
    # Passed down through the pipeline so every step can append its outcome.
    results: list[tuple[str, bool, float]] = []

    # Show the user what we're about to do.
    _print_target_info(target, version)

    # ── Open VSX shortcut ──
    # The "openvsx" target is a special case that bypasses the full pipeline
    # and simply uploads an already-built .vsix.
    if target == "openvsx":
        return _run_openvsx_only()

    # ── Analyze-only mode ──
    # The "analyze" target is syntactic sugar for running the full "all"
    # pipeline with --analyze-only, which skips the publish phase.
    if target == "analyze":
        args.analyze_only = True
        target = "all"

    # ── Analysis phase ──
    # Run all pre-publish checks (formatting, tests, compilation, etc.).
    dart_ver, ext_ver, vsix_path, ok, ext_lint_report = _run_analysis(args, target, results)
    if not ok:
        # At least one analysis step failed — print the report and exit
        # with the appropriate non-zero exit code.
        _print_results(results, ext_ver or dart_ver, vsix_path, lint_report_path=ext_lint_report)
        return _exit_code_from_results(results)

    # ── Analyze-only early exit ──
    # When --analyze-only is set, we stop after analysis and never publish.
    if args.analyze_only:
        report = _print_results(
            results, ext_ver or dart_ver, vsix_path, lint_report_path=ext_lint_report
        )
        # Offer to open the HTML report in the browser (extension targets only).
        if report and target in ("extension", "all"):
            from modules.ext_install import prompt_open_report
            prompt_open_report(report)
        return ExitCode.SUCCESS

    # ── Save checkpoint ──
    # Analysis passed — persist the pipeline state so the user can retry
    # the publish phase with ``--resume`` if it fails.
    _save_checkpoint(target, dart_ver, ext_ver, vsix_path, results, ext_lint_report)

    # ── Publish phase ──
    # Analysis passed and we're not in analyze-only mode, so proceed to
    # the actual publish.  _run_publish handles confirmation prompts and
    # returns None on success or an ExitCode on failure.
    err = _run_publish(target, dart_ver, ext_ver, vsix_path, results, ext_lint_report)

    if err is None:
        # Publish succeeded — remove the checkpoint so a stale checkpoint
        # doesn't confuse a future run.
        _delete_checkpoint()
        return ExitCode.SUCCESS
    return err


# ── Script entry point ───────────────────────────────────────
# When executed directly (not imported), run the pipeline and propagate
# the exit code to the OS so CI systems can detect failures.
if __name__ == "__main__":
    sys.exit(main())
