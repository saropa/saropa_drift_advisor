# -*- coding: utf-8 -*-
"""Unit tests for _stamp_changelog no-op detection.

When _stamp_changelog is called a second time with the same version (e.g.
extension target after Dart already stamped and committed), it must NOT
rewrite CHANGELOG.md — otherwise the file becomes dirty with no target
owning the commit.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import mock_open, patch, MagicMock
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from modules.checks_version import (
    _SAROPA_COM_SLUG,
    _mirror_to_extension_changelog,
    _saropa_com_anchor,
    _saropa_com_link,
    _stamp_changelog,
    _update_changelog_version,
)


def _make_config(changelog_path: str = "CHANGELOG.md") -> SimpleNamespace:
    return SimpleNamespace(changelog_path=changelog_path)


# A changelog that has already been stamped: no [Unreleased], just [2.17.6].
# Includes a summary line with the saropa.com link so _ensure_saropa_link is a
# no-op — this is what the file looks like after the first target stamps it.
_ALREADY_STAMPED = """\
# Changelog

---

## [2.17.6]

Minor fixes and improvements. [saropa.com](https://saropa.com/developers/saropa-drift-advisor/changelog/#v2-17-6)

### Added
- Something cool
"""


class TestStampChangelogNoop(unittest.TestCase):
    """_stamp_changelog must skip the file write when content is unchanged."""

    @patch("modules.checks_version.ok")
    def test_second_stamp_skips_write(self, mock_ok: MagicMock) -> None:
        """Calling _stamp_changelog on an already-stamped file must not write."""
        config = _make_config("/fake/CHANGELOG.md")

        # The read returns the already-stamped content.
        m = mock_open(read_data=_ALREADY_STAMPED)
        with patch("builtins.open", m):
            result = _stamp_changelog("2.17.6", config)

        self.assertTrue(result)
        # open() should only be called once for reading — no write call.
        # If the file were written, open() would be called a second time
        # with mode "w".
        for c in m.call_args_list:
            args = c[0] if c[0] else ()
            kwargs = c[1] if c[1] else {}
            # Ensure no write mode was used
            mode = args[1] if len(args) > 1 else kwargs.get("mode", "r")
            self.assertNotIn("w", mode, "File should not have been written")

        # Should log that it's already up-to-date
        ok_calls = [c[0][0] for c in mock_ok.call_args_list]
        up_to_date_msgs = [m for m in ok_calls if "up-to-date" in m]
        self.assertTrue(
            up_to_date_msgs,
            f"Expected 'up-to-date' message, got: {ok_calls}",
        )

    @patch("modules.checks_version.ok")
    def test_first_stamp_writes_file(self, mock_ok: MagicMock) -> None:
        """The first stamp (Unreleased → version) must actually write."""
        config = _make_config("/fake/CHANGELOG.md")

        # A fresh changelog with only [Unreleased], no [2.17.6] yet.
        fresh = """\
# Changelog

---

## [Unreleased]

### Added
- Something cool
"""
        m = mock_open(read_data=fresh)
        with patch("builtins.open", m):
            result = _stamp_changelog("2.17.6", config)

        self.assertTrue(result)
        # open() should be called twice: once for read, once for write.
        write_calls = [
            c for c in m.call_args_list
            if (len(c[0]) > 1 and "w" in c[0][1])
            or ("mode" in (c[1] or {}) and "w" in c[1]["mode"])
        ]
        self.assertEqual(len(write_calls), 1, "File should be written exactly once")


class TestUpdateChangelogVersion(unittest.TestCase):
    """_update_changelog_version must not create duplicate headings."""

    # Reproduces the bug: CHANGELOG has ## [3.0.0] - Unreleased and ## [2.19.0].
    # Renaming [2.19.0] → [3.0.0] would create a duplicate.
    _CHANGELOG_WITH_VERSIONED_UNRELEASED = """\
# Changelog

---

## [3.0.0] - Unreleased

### Fixed
- Stale data after server switch

---

## [2.19.0]

### Added
- Type badges on columns
"""

    @patch("modules.checks_version.ok")
    def test_skip_rename_when_new_version_already_exists(self, mock_ok: MagicMock) -> None:
        """Renaming [2.19.0] → [3.0.0] must be skipped when [3.0.0] already exists."""
        config = _make_config("/fake/CHANGELOG.md")

        m = mock_open(read_data=self._CHANGELOG_WITH_VERSIONED_UNRELEASED)
        with patch("builtins.open", m):
            result = _update_changelog_version("2.19.0", "3.0.0", config)

        self.assertTrue(result)

        # Must NOT have written the file — no "w" mode calls.
        for c in m.call_args_list:
            args = c[0] if c[0] else ()
            kwargs = c[1] if c[1] else {}
            mode = args[1] if len(args) > 1 else kwargs.get("mode", "r")
            self.assertNotIn("w", mode, "File should not have been written (would create duplicate)")

        # Should log that the version is already present.
        ok_calls = [c[0][0] for c in mock_ok.call_args_list]
        self.assertTrue(
            any("already present" in msg for msg in ok_calls),
            f"Expected 'already present' message, got: {ok_calls}",
        )

    @patch("modules.checks_version.fix")
    def test_rename_proceeds_when_no_conflict(self, mock_fix: MagicMock) -> None:
        """Renaming [2.19.0] → [2.20.0] should proceed when [2.20.0] does not exist."""
        config = _make_config("/fake/CHANGELOG.md")

        # Only has [2.19.0], no [2.20.0] anywhere.
        changelog = """\
# Changelog

---

## [2.19.0]

### Added
- Type badges on columns
"""
        m = mock_open(read_data=changelog)
        with patch("builtins.open", m):
            result = _update_changelog_version("2.19.0", "2.20.0", config)

        self.assertTrue(result)

        # Should have written the file.
        write_calls = [
            c for c in m.call_args_list
            if (len(c[0]) > 1 and "w" in c[0][1])
            or ("mode" in (c[1] or {}) and "w" in c[1]["mode"])
        ]
        self.assertEqual(len(write_calls), 1, "File should be written exactly once")


def _written_text(m: MagicMock) -> str:
    """Join everything written through a mock_open handle (helper for new tests)."""
    return "".join(c[0][0] for c in m().write.call_args_list)


class TestSaropaComLink(unittest.TestCase):
    """Stamping must emit a standalone saropa.com link on each version's summary line."""

    # Legacy link format: only used as test input to verify it gets stripped.
    _LOG ="[log](https://github.com/saropa/saropa_drift_advisor/blob/v4.5.1/CHANGELOG.md)"
    _SAROPA = "[saropa.com](https://saropa.com/developers/saropa-drift-advisor/changelog/#v4-5-1)"

    def test_anchor_format_dots_to_hyphens(self) -> None:
        """4.5.1 -> v4-5-1 (dots become hyphens, v prefix)."""
        self.assertEqual(_saropa_com_anchor("4.5.1"), "v4-5-1")
        self.assertEqual(_saropa_com_anchor("10.0.12"), "v10-0-12")

    def test_link_contains_package_slug(self) -> None:
        """The generated URL must carry the real package slug, not just the constant.

        Pins the literal "saropa-drift-advisor" so an accidental edit of
        _SAROPA_COM_SLUG (which would break every backlink) fails here.
        """
        self.assertEqual(_SAROPA_COM_SLUG, "saropa-drift-advisor")
        self.assertIn("/developers/saropa-drift-advisor/", _saropa_com_link("4.5.1"))

    def test_mirror_writes_extension_changelog_when_present(self) -> None:
        """Root changelog content is copied verbatim to extension/CHANGELOG.md.

        Guards the identical-changelogs invariant; also checks the mirror is
        skipped when the extension file does not exist.
        """
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            root = Path(d) / "CHANGELOG.md"
            ext = Path(d) / "extension" / "CHANGELOG.md"
            # No extension file yet: nothing is created.
            self.assertTrue(_mirror_to_extension_changelog(str(root), "x\n"))
            self.assertFalse(ext.exists())
            ext.parent.mkdir()
            ext.write_text("old", encoding="utf-8")
            self.assertTrue(_mirror_to_extension_changelog(str(root), "new\n"))
            self.assertEqual(ext.read_text(encoding="utf-8"), "new\n")

    @patch("modules.checks_version.ok")
    def test_stamp_appends_saropa_link(self, mock_ok: MagicMock) -> None:
        """A legacy [log]-only summary line is stripped and gains the saropa.com link."""
        config = _make_config("/fake/CHANGELOG.md")
        # Legacy input: the [log] link must not survive stamping.
        src = f"# Changelog\n\n## [Unreleased]\n\nSummary. {self._LOG}\n\n- item\n"
        m = mock_open(read_data=src)
        with patch("builtins.open", m):
            self.assertTrue(_stamp_changelog("4.5.1", config))
        written = _written_text(m)
        # Legacy [log] link must be stripped; only the saropa.com link remains
        self.assertNotIn("[log]", written)
        self.assertIn(self._SAROPA, written)

    @patch("modules.checks_version.ok")
    def test_stamp_strips_legacy_log_link(self, mock_ok: MagicMock) -> None:
        """A legacy line with both [log] and [saropa.com] must lose the [log] link."""
        config = _make_config("/fake/CHANGELOG.md")
        # Input: legacy format with both links
        src = f"# Changelog\n\n## [Unreleased]\n\nSummary. {self._LOG} · {self._SAROPA}\n\n- item\n"
        m = mock_open(read_data=src)
        with patch("builtins.open", m):
            self.assertTrue(_stamp_changelog("4.5.1", config))
        written = _written_text(m)
        # Legacy [log] link and separator must be stripped
        self.assertNotIn("[log]", written)
        self.assertNotIn(" · ", written)
        # Saropa.com link must remain
        self.assertIn(self._SAROPA, written)

    @patch("modules.checks_version.ok")
    def test_stamp_with_both_links_is_noop(self, mock_ok: MagicMock) -> None:
        """An already-stamped section with only the saropa.com link must not be rewritten."""
        config = _make_config("/fake/CHANGELOG.md")
        # New format (no legacy [log] link) is the true no-op case.
        src = f"# Changelog\n\n## [4.5.1]\n\nSummary. {self._SAROPA}\n"
        m = mock_open(read_data=src)
        with patch("builtins.open", m):
            self.assertTrue(_stamp_changelog("4.5.1", config))
        self.assertEqual(m().write.call_count, 0, "File should not be written")

    @patch("modules.checks_version.fix")
    def test_rename_repoints_saropa_anchor(self, mock_fix: MagicMock) -> None:
        """Renaming 4.5.1 -> 4.5.2 must update the saropa.com anchor too."""
        config = _make_config("/fake/CHANGELOG.md")
        # New format: only the standalone saropa.com link exists.
        src = f"# Changelog\n\n## [4.5.1]\n\nSummary. {self._SAROPA}\n"
        m = mock_open(read_data=src)
        with patch("builtins.open", m):
            self.assertTrue(_update_changelog_version("4.5.1", "4.5.2", config))
        self.assertIn("changelog/#v4-5-2)", _written_text(m))
        self.assertNotIn("#v4-5-1", _written_text(m))


if __name__ == "__main__":
    unittest.main()
