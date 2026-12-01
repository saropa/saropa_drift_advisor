# -*- coding: utf-8 -*-
"""Tests for the Open VSX CI path (modules.ci_release and its publish.py flags).

The workflow has never run on a runner, so these tests pin everything that can be checked
locally: argument validation, the tag check, that CI modes never reach the release flow, and
that the upload uses trusted publishing with no stored token.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import publish  # noqa: E402
from modules import ci_release  # noqa: E402
from modules.constants import PACKAGE_JSON_PATH, ExitCode  # noqa: E402


def _version() -> str:
    """The extension version in the real package.json (the tag must equal ext-v<this>)."""
    with open(PACKAGE_JSON_PATH, encoding="utf-8") as fh:
        return json.load(fh)["version"]


def _exit_of(argv: list[str]) -> int:
    """Run the pipeline entry with *argv*; returns its exit status (SystemExit code or return)."""
    # _main_inner, not main(): main() opens the publish log file in the repo.
    with mock.patch.object(sys, "argv", ["publish.py", *argv]), \
            contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
        try:
            return publish._main_inner()
        except SystemExit as stop:
            return int(stop.code)


class TestCiArguments(unittest.TestCase):
    """Argument validation: refused combinations must exit 2 before any work starts."""

    def test_ci_source_alone_is_refused(self) -> None:
        # Without --ci-build the directory would be ignored and a real release would start.
        self.assertEqual(_exit_of(["--ci-source", "x"]), 2)

    def test_ci_modes_are_exclusive(self) -> None:
        self.assertEqual(_exit_of(["--ci-build", "ext-v1.0.0", "--ci-openvsx", "x.vsix"]), 2)


class TestCiBuild(unittest.TestCase):
    """--ci-build: the tag must equal the tag form of the package.json version."""

    def test_empty_tag_fails_version_check(self) -> None:
        # An empty tag must take the CI path (is-not-None test) and fail, not start a release.
        self.assertEqual(_exit_of(["--ci-build", ""]), ExitCode.VERSION_INVALID)

    def test_mismatched_tag_fails_version_check(self) -> None:
        self.assertEqual(_exit_of(["--ci-build", "ext-v9.9.9"]), ExitCode.VERSION_INVALID)

    def test_package_tag_form_is_not_accepted(self) -> None:
        # "v<version>" is the pub.dev tag; the extension workflow must not accept it.
        self.assertEqual(_exit_of(["--ci-build", f"v{_version()}"]), ExitCode.VERSION_INVALID)

    def test_matching_tag_reaches_packaging(self) -> None:
        seen: list[tuple] = []
        with mock.patch.object(ci_release, "package_vsix",
                               lambda ext_dir, src: seen.append((ext_dir, src)) or "a.vsix"):
            status = _exit_of(["--ci-build", f"ext-v{_version()}"])
        self.assertEqual(status, ExitCode.SUCCESS)
        self.assertEqual(len(seen), 1)

    def test_missing_source_manifest_is_prerequisite_error(self) -> None:
        with tempfile.TemporaryDirectory() as empty:
            status = _exit_of(["--ci-build", f"ext-v{_version()}", "--ci-source", empty])
        self.assertEqual(status, ExitCode.PREREQUISITE_FAILED)

    def test_ci_build_never_enters_release_flow(self) -> None:
        # The release flow starts with the checkpoint/analysis steps; none may run.
        with mock.patch.object(publish, "_run_analysis") as analysis, \
                mock.patch.object(publish, "_run_publish") as release:
            _exit_of(["--ci-build", "ext-v9.9.9"])
        analysis.assert_not_called()
        release.assert_not_called()


class TestCiOpenvsx(unittest.TestCase):
    """--ci-openvsx: trusted publishing, never a stored token."""

    def test_missing_vsix_is_package_failure(self) -> None:
        self.assertEqual(_exit_of(["--ci-openvsx", "nope.vsix"]), ExitCode.PACKAGE_FAILED)

    def test_upload_uses_trusted_publishing_without_token(self) -> None:
        recorded: list[tuple] = []

        def fake_run(cmd, **kwargs):
            recorded.append((cmd, kwargs.get("env")))
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with tempfile.TemporaryDirectory() as tmp:
            vsix = Path(tmp) / "a.vsix"
            vsix.write_bytes(b"x")
            # A stored PAT in the environment must be removed, or it would override OIDC.
            with mock.patch.dict(os.environ, {"OVSX_PAT": "secret"}), \
                    mock.patch.object(ci_release, "run", fake_run):
                status = _exit_of(["--ci-openvsx", str(vsix)])
        cmd, env = recorded[0]
        self.assertEqual(status, ExitCode.SUCCESS)
        self.assertIn("--trusted-publishing", cmd)
        self.assertIn("--skip-duplicate", cmd)
        self.assertIn(ci_release.OVSX_PACKAGE, cmd)
        self.assertNotIn("OVSX_PAT", env)


class TestLocalOutputGuards(unittest.TestCase):
    """Local output folders must be excluded from the package and caught if they leak."""

    def test_forbidden_entries_flags_local_output(self) -> None:
        names = ["extension/out/extension.js", "extension/.saropa/x.json", "extension/reports/r.html"]
        self.assertEqual(ci_release.forbidden_entries(names),
                         ["extension/.saropa/x.json", "extension/reports/r.html"])

    def test_vscodeignore_covers_forbidden_folders(self) -> None:
        ignore = (Path(PACKAGE_JSON_PATH).parent / ".vscodeignore").read_text(encoding="utf-8").splitlines()
        for prefix in ci_release.FORBIDDEN_IN_VSIX:
            # "extension/.saropa/" -> ".saropa/**"
            self.assertIn(prefix.removeprefix("extension/") + "**", ignore, prefix)

    def test_workflow_tag_pattern_matches_extension_tag_scheme(self) -> None:
        # The trigger must be built from the same prefix publish.py tags with.
        wf = (Path(PACKAGE_JSON_PATH).parents[1] / ".github" / "workflows" / ci_release.CI_WORKFLOW)
        self.assertIn(f'"{ci_release.expected_tag("")}[0-9]+.[0-9]+.[0-9]+"', wf.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
