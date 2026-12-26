"""Focus targets must identify the component even when its table is scrolled."""

from pathlib import Path

from testgrid.render import render_versions


def test_version_controls_distinguish_the_same_key_in_different_sections(tmp_path: Path) -> None:
    config = {"kubernetes": {"kind": "1.31"}, "cli_tools": {"kind": "0.27"}}
    html = render_versions(tmp_path, merged_config=config).read_text()

    for section in ("Kubernetes", "CLI Tools"):
        for action in ("Edit version", "New version", "Save version", "Cancel edit"):
            assert html.count(f'aria-label="{action} for kind in {section}"') == 1
