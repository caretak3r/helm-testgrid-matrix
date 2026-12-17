"""``helm-testgrid-matrix doctor`` — run only the prerequisite check of ``test``."""

from __future__ import annotations

from helm_testgrid_matrix.commands.test_cmd import _run_script


def doctor_cmd() -> None:
    """Run verify.sh in tools-only mode; exit with its exit code.

    No project, no config file and no cluster are needed.
    """
    rc = _run_script("verify.sh", env={"VERIFY_TOOLS_ONLY": "1"}, exit_on_fail=False)
    raise SystemExit(rc)
