"""Shared consumer-project resolution for commands that read or write chart-test/."""

from __future__ import annotations

import os
import sys
from pathlib import Path

PROJECT_MARKER = "helm-testgrid-matrix.yaml"


def resolve_project_dir(explicit: str | None = None) -> Path:
    """Return the consumer project directory.

    Order: *explicit* (``--project-dir``), the ``PROJECT_DIR`` env var, then the
    nearest directory at or above the current directory that holds
    ``helm-testgrid-matrix.yaml``. Exits with code 2 when none is found.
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

    print(
        f"ERROR: no {PROJECT_MARKER} found in {cwd} or its parent directories. "
        "Run 'helm-testgrid-matrix init' in your chart project, or pass --project-dir.",
        file=sys.stderr,
    )
    raise SystemExit(2)
