# -*- coding: utf-8 -*-
"""Web viewer quality gates: TypeScript type-check and node:test suites.

The web viewer (assets/web/) is a third toolchain beside Dart and extension/.
Its ``typecheck:web`` and ``test:web`` npm scripts previously ran in no gate,
so viewer regressions and inert regression tests shipped silently. These steps
run both from the repo root (the workspace package.json) so a release cannot be
cut on a red viewer.
"""

from __future__ import annotations

from modules.constants import REPO_ROOT
from modules.display import fail, info, ok
from modules.utils import run


def _run_root_script(script: str) -> bool:
    """Run ``npm run <script>`` at the repo root; print output on failure."""
    info(f"Running npm run {script}...")
    result = run(["npm", "run", script], cwd=REPO_ROOT, check=False)
    if result.returncode != 0:
        fail(f"npm run {script} failed:")
        # tsc and node:test write diagnostics to stdout; show both streams.
        for stream in (result.stdout, result.stderr):
            if stream:
                print(stream.strip())
        return False
    ok(f"npm run {script} passed")
    return True


def step_web_typecheck() -> bool:
    """Type-check the whole web viewer (``npm run typecheck:web``)."""
    return _run_root_script("typecheck:web")


def step_web_tests() -> bool:
    """Run the web viewer node:test suites (``npm run test:web``)."""
    return _run_root_script("test:web")
