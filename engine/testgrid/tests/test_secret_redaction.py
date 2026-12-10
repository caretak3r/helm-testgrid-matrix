"""SEC-01: the dashboard never republishes Secret data from captured manifests.

Bundles captured before capture-time redaction still hold full Secret payloads
in ``artifacts/manifests/secrets.yaml``; the renderer must strip them from both
the dist copy and the inline codeblock on the run page.  All values are synthetic.
"""

from __future__ import annotations

from pathlib import Path

import pytest
import yaml

RUN_ID = "run-secret-redaction"
SCENARIO_ID = "sc-secret"

# Synthetic markers: none of these may appear anywhere in dist output.
LEAK_MARKERS = ("Zm9v", "synthetic-plain", "stringData", "last-applied-configuration")

SECRET_LIST = """\
apiVersion: v1
kind: List
items:
- apiVersion: v1
  kind: Secret
  type: Opaque
  metadata:
    name: synthetic-secret
    annotations:
      kubectl.kubernetes.io/last-applied-configuration: '{"data":{"password":"Zm9v"}}'
  data:
    password: Zm9v
  stringData:
    p: synthetic-plain
"""

DEPLOYMENTS = "kind: Deployment\nmetadata:\n  name: sample\n"


def _write_yaml(path: Path, data: object) -> None:
    path.write_text(yaml.dump(data), encoding="utf-8")


def _render(tmp_path: Path, secrets_yaml: str) -> tuple[Path, Path]:
    """Render a one-scenario run whose bundle holds *secrets_yaml*.

    Returns ``(source_artifacts_dir, dist_run_dir)``.
    """
    from testgrid.collect import collect_run
    from testgrid.render import render_run

    reports = tmp_path / "reports"
    run_dir = reports / RUN_ID
    agent_dir = run_dir / "agent-1"
    art = agent_dir / "artifacts"
    (art / "manifests").mkdir(parents=True)

    _write_yaml(run_dir / "run-meta.yaml", {"run_id": RUN_ID, "num_agents": 1})
    _write_yaml(
        run_dir / "scenarios-snapshot.yaml",
        {
            "scenarios": [
                {"id": SCENARIO_ID, "cluster": {"provider": "kind"}, "mechanisms": [], "tags": []}
            ]
        },
    )
    _write_yaml(
        agent_dir / "result.yaml",
        {
            "agent": 1,
            "results": [
                {"scenario_id": SCENARIO_ID, "status": "PASS", "duration_s": 1, "asserts": []}
            ],
        },
    )
    (art / "scenario.yaml").write_text(f"id: {SCENARIO_ID}\n", encoding="utf-8")
    (art / "manifests" / "secrets.yaml").write_text(secrets_yaml, encoding="utf-8")
    (art / "manifests" / "deployments.yaml").write_text(DEPLOYMENTS, encoding="utf-8")

    out = tmp_path / "dist"
    out.mkdir()
    render_run(collect_run(reports, RUN_ID), out)
    return art, out / RUN_ID


def _dist_secrets(dist_run: Path) -> Path:
    return dist_run / SCENARIO_ID / "artifacts" / "manifests" / "secrets.yaml"


def test_dist_secrets_copy_is_redacted(tmp_path: Path) -> None:
    _, dist_run = _render(tmp_path, SECRET_LIST)

    text = _dist_secrets(dist_run).read_text(encoding="utf-8")
    doc = yaml.safe_load(text)
    item = doc["items"][0]
    assert item["metadata"]["name"] == "synthetic-secret"
    assert item["type"] == "Opaque"
    assert "data" not in item
    for marker in LEAK_MARKERS:
        assert marker not in text, f"{marker!r} leaked into the dist secrets.yaml"


def test_run_page_embeds_redacted_secrets(tmp_path: Path) -> None:
    _, dist_run = _render(tmp_path, SECRET_LIST)

    html = (dist_run / "index.html").read_text(encoding="utf-8")
    # The secrets codeblock is embedded, so the negative checks below are meaningful.
    assert "synthetic-secret" in html
    for marker in LEAK_MARKERS:
        assert marker not in html, f"{marker!r} leaked into the run page"


def test_unparsable_secrets_withheld(tmp_path: Path) -> None:
    _, dist_run = _render(tmp_path, "{{not yaml\npassword: Zm9v\n")

    text = _dist_secrets(dist_run).read_text(encoding="utf-8")
    assert text.startswith("# redacted:")
    assert "Zm9v" not in text
    assert "Zm9v" not in (dist_run / "index.html").read_text(encoding="utf-8")


@pytest.mark.parametrize(
    "secrets_yaml",
    [
        "- kind: Secret\n  data:\n    password: Zm9v\n",
        "apiVersion: v1\nkind: List\nitems:\n- Zm9v\n",
        "kind: Secret\nmetadata:\n  name: bare\ndata:\n  password: Zm9v\n",
    ],
    ids=["top-level-list", "string-item", "bare-secret"],
)
def test_non_list_secrets_withheld(tmp_path: Path, secrets_yaml: str) -> None:
    # render_run must complete (no AttributeError/TypeError) and withhold content.
    _, dist_run = _render(tmp_path, secrets_yaml)

    text = _dist_secrets(dist_run).read_text(encoding="utf-8")
    assert text.startswith("# redacted:")
    assert "Zm9v" not in text
    assert "Zm9v" not in (dist_run / "index.html").read_text(encoding="utf-8")


def test_sibling_manifest_copied_byte_identical(tmp_path: Path) -> None:
    art, dist_run = _render(tmp_path, SECRET_LIST)

    dst = dist_run / SCENARIO_ID / "artifacts" / "manifests" / "deployments.yaml"
    assert dst.read_bytes() == (art / "manifests" / "deployments.yaml").read_bytes()
