#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Verify every routed /api/... path in ServerConstants is documented in doc/API.md.

Why: scripts/modules/target_config.py only syncs the version string inside
doc/API.md, so endpoints added to the router silently drift out of the
published HTTP contract. This gate extracts the routed path constants and the
documented `### METHOD /api/...` headings and fails on any routed path with
no documentation entry.

Usage:
    python scripts/check_api_doc_endpoint_parity.py
"""

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CONSTANTS = REPO / "lib" / "src" / "server" / "server_constants.dart"
API_DOC = REPO / "doc" / "API.md"

# Routed paths that are intentionally not headings of their own.
# Each entry needs a reason so the exemption list cannot rot silently.
EXEMPT = {
    # Documented inline inside another endpoint's section, not as a heading.
    "/api/dvr/pause": "documented inline in the DVR section",
    # Always-404 prefix: compare_handler.dart serves only /api/compare/report,
    # which is documented; there is no GET /api/compare/{id} endpoint.
    "/api/compare/": "prefix routes to /api/compare/report only",
}


def routed_paths() -> set[str]:
    """Return '/api/...' literals from ServerConstants (leading-slash forms only)."""
    text = CONSTANTS.read_text(encoding="utf-8")
    # Alt constants ('api/...') duplicate the slash forms, so match only '/api/'.
    return set(re.findall(r"'(/api/[a-z0-9/_-]*)'", text))


def _normalize(path: str) -> str:
    """Collapse {param} segments and a trailing slash so prefixes compare equal."""
    path = re.sub(r"\{[^}]*\}", "X", path)
    return path.rstrip("/") if path != "/api/" else path


def documented_paths() -> set[str]:
    """Return normalized paths from '### `METHOD /api/...`' headings."""
    text = API_DOC.read_text(encoding="utf-8")
    heads = re.findall(r"^###\s+`(?:GET|POST|PUT|DELETE|PATCH) (/api/[^`?]*)`", text, re.M)
    return {_normalize(h) for h in heads}


def main() -> int:
    for f in (CONSTANTS, API_DOC):
        if not f.is_file():
            print(f"ERROR: {f} not found", file=sys.stderr)
            return 1

    documented = documented_paths()
    missing = []
    for path in sorted(routed_paths()):
        if path in EXEMPT:
            continue
        norm = _normalize(path)
        # A prefix constant (e.g. /api/table/) is covered by any documented
        # parameterised form (e.g. /api/table/X, /api/table/X/count).
        if norm in documented or any(d.startswith(norm + "/") for d in documented):
            continue
        missing.append(path)

    if missing:
        print(f"Routed paths missing from doc/API.md ({len(missing)}):")
        for p in missing:
            print(f"  - {p}")
        return 1
    print(f"OK: all routed /api paths documented ({len(documented)} headings).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
