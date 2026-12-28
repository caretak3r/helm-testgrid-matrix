"""htm test writes a project-relative dir label into run-meta.yaml, never an absolute path."""

import subprocess
from pathlib import Path

from helm_testgrid_matrix.commands.test_cmd import _project_label


def test_label_is_directory_name_outside_git(tmp_path: Path) -> None:
    proj = tmp_path / "leak-marker-XYZ" / "proj"
    proj.mkdir(parents=True)
    assert _project_label(proj) == "proj"


def test_label_is_path_below_git_top_level(tmp_path: Path) -> None:
    proj = tmp_path / "repo" / "sub" / "proj"
    proj.mkdir(parents=True)
    subprocess.run(["git", "init", "-q", str(tmp_path / "repo")], check=True)
    assert _project_label(proj) == "sub/proj"
    assert _project_label(tmp_path / "repo") == "."
