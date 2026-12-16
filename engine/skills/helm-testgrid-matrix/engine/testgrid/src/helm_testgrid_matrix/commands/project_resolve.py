"""Shared consumer-project resolution for commands that read or write chart-test/."""

from __future__ import annotations

import os
import sys
from pathlib import Path

PROJECT_MARKER = "helm-testgrid-matrix.yaml"


def find_project_dir(explicit: str | None = None) -> Path | None:
    """Return the consumer project directory, or None when there is none.

    Order: *explicit* (``--project-dir``), the ``PROJECT_DIR`` env var, then the
    nearest directory at or above the current directory that holds
    ``helm-testgrid-matrix.yaml``.
    """
    if explicit:
        return Path(explicit).resolve()

    env_dir = os.environ.get("PROJECT_DIR")
    if env_dir:
        return Path(env_dir).resolve()

    cwd = Path.cwd().resolve()
    for candidate in (cwd, *cwd.parents):
        if (candidate / PROJECT_MARKER).is_file():
            return candidate
    return None


def resolve_project_dir(explicit: str | None = None) -> Path:
    """Like :func:`find_project_dir`, but exits with code 2 and an init hint when none is found."""
    found = find_project_dir(explicit)
    if found is not None:
        return found

    print(
        f"ERROR: no {PROJECT_MARKER} found in {Path.cwd().resolve()} or its parent directories. "
        "Run 'helm-testgrid-matrix init' in your chart project, or pass --project-dir.",
        file=sys.stderr,
    )
    raise SystemExit(2)
