"""``helm-testgrid-matrix init`` — create the chart-test/ skeleton in a chart project."""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path

import yaml

from helm_testgrid_matrix.commands.pack_spec import list_packs, load_pack
from helm_testgrid_matrix.commands.project_resolve import project_config, scenario_output_dir
from helm_testgrid_matrix.commands.values_map import draft_values_map

CONFIG_TMPL = """\
# Project config for helm-testgrid-matrix. It tells the engine where the scenarios are.
# Keys are in docs/project-config.md in the engine repository.
schema_version: 2
project: {{ name: {name} }}
chart_dir: {chart}
registries: []
pull_secrets: []
dependencies: []
scenario_sources: []
values_map: chart-test/values-map.yaml
scenarios_dir: chart-test/scenarios
# A suite runs the scenarios whose tags include one of its tag_filter tags.
# Run one with: helm-testgrid-matrix test --suite <name>
suites:
  pr-subset:        {{ tag_filter: [pr-subset],        max_minutes: 15 }}
  nightly-full:     {{ tag_filter: [nightly] }}
  customer-replica: {{ tag_filter: [customer-replica] }}
"""

SCENARIO_TMPL = """\
# Scenario keys are in docs/scenario-authoring.md in the engine repository.
id: minimal
name: "Minimal install"
description: "Baseline: the chart installs and its pods become ready on a stock kind cluster."
cluster:
  provider: kind
  # Kubernetes version: chart-test/versions.yaml (kubernetes.kind), then the engine default.
  # Optional: k8s_version: <version>. It applies only when the run creates the cluster.
product:
  chart: {chart}
  release: {name}
  namespace: {name}
# Each entry is a check. At least one is required.
asserts:
  - {{ type: pods-ready, namespace: {name}, timeout: 5m }}
# Suites select scenarios by these tags.
tags: [pr-subset, nightly]
"""


def _fail(message: str) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(2)


def _dns_label(raw: object) -> str:
    label = re.sub(r"[^a-z0-9-]", "-", str(raw or "").lower()).strip("-")
    return label[:63].strip("-") or "chart"


def chart_dns_name(chart_dir: Path) -> str:
    """The name `init` gives the project: the DNS label of the ``Chart.yaml`` name."""
    chart_yaml = yaml.safe_load((chart_dir / "Chart.yaml").read_text()) or {}
    return _dns_label(chart_yaml.get("name") if isinstance(chart_yaml, dict) else None)


def _find_chart(project: Path, chart: str | None) -> str:
    candidates = [chart] if chart else [".", "chart"]
    for rel in candidates:
        if (project / rel / "Chart.yaml").is_file():
            return os.path.relpath(project / rel, project)
    if chart:
        _fail(f"no Chart.yaml found at {project / chart / 'Chart.yaml'}. Pass --chart PATH.")
    _fail(
        f"no Chart.yaml found at {project / 'Chart.yaml'} or "
        f"{project / 'chart' / 'Chart.yaml'}. Pass --chart PATH."
    )
    raise AssertionError  # unreachable: _fail exits


HELMIGNORE_ENTRIES = ("chart-test/", "helm-testgrid-matrix.yaml")


def _ensure_helmignore(project: Path) -> str | None:
    """Make .helmignore exclude init's files; return the line to print, or None if unchanged."""
    path = project / ".helmignore"
    existed = path.exists()
    text = path.read_text() if existed else ""
    have = {line.strip() for line in text.splitlines()}
    if have & {"chart-test", "/chart-test/"}:
        have.add("chart-test/")
    missing = [entry for entry in HELMIGNORE_ENTRIES if entry not in have]
    if not missing:
        return None
    sep = "" if not text or text.endswith("\n") else "\n"
    path.write_text(text + sep + "".join(f"{entry}\n" for entry in missing))
    if not existed:
        return "created .helmignore"
    return f"updated .helmignore (added {', '.join(missing)})"


# First line of a map that `init` drafted. A person removes it after the review.
DRAFT_MARKER = "# DRAFT: written by htm init, not reviewed. Delete this line after review."


def _is_marked_draft(values_map: Path) -> bool:
    try:
        return values_map.read_text().startswith(DRAFT_MARKER + "\n")
    except (OSError, UnicodeError):
        return False


def feasibility_report(project: Path, values_map: Path) -> list[str]:
    """One line per pack: `POSSIBLE <axis>/<ref>` or `IMPOSSIBLE <axis>/<ref> - <reasons>`.

    A pack is possible when every intent it requests has a values-map entry. The reasons
    come from the map's own `unsupported` list, which `draft_values_map` fills from the chart.
    """
    try:
        data = yaml.safe_load(values_map.read_text()) or {}
        mapped = data.get("intents") or {}
        gaps = {g["intent"]: g["reason"] for g in data.get("unsupported") or []}
    except (OSError, AttributeError, KeyError, TypeError, yaml.YAMLError):
        mapped, gaps = None, {}
    lines = []
    for axis, ref in list_packs(project):
        try:
            intents = load_pack(project, axis, ref, product_namespace="default").intents
        except ValueError as exc:
            lines.append(f"IMPOSSIBLE {axis}/{ref} - invalid pack: {exc}")
            continue
        reasons = []
        for intent in intents:
            if mapped is None:
                reasons.append(f"{intent}: values map unreadable")
            elif intent not in mapped:
                reasons.append(f"{intent}: {gaps.get(intent, 'not in the values map')}")
        verdict = "IMPOSSIBLE" if reasons else "POSSIBLE"
        lines.append(f"{verdict} {axis}/{ref}" + (f" - {'; '.join(reasons)}" if reasons else ""))
    return lines


def init_cmd(project_dir: str | None, chart: str | None) -> None:
    project = Path(project_dir or ".").resolve()
    config = project_config(project)
    chart_rel = _find_chart(project, chart or config.get("chart_dir"))
    if not (project / chart_rel).resolve().is_relative_to(project):
        _fail("chart_dir must be inside the project")
    name = json.dumps(chart_dns_name(project / chart_rel))
    chart_yaml = json.dumps(chart_rel)

    scenarios = scenario_output_dir(project, config)
    has_scenario = scenarios.is_dir() and any(scenarios.glob("*.y*ml"))
    files: list[tuple[Path, str]] = [
        (project / "helm-testgrid-matrix.yaml", CONFIG_TMPL.format(name=name, chart=chart_yaml)),
        (project / "chart-test" / ".gitignore", "reports/\n"),
    ]
    if not has_scenario:
        files.append(
            (scenarios / "minimal.yaml", SCENARIO_TMPL.format(chart=chart_yaml, name=name))
        )

    values_map = project / config.get("values_map", "chart-test/values-map.yaml")
    target = values_map.resolve()
    chart_path = (project / chart_rel).resolve()
    if not target.is_relative_to(project):
        _fail("values_map escapes project directory")
    if (
        target in {chart_path / "values.yaml", chart_path / ".helmignore"}
        or target.is_relative_to(chart_path / "templates")
        or any(target == path.resolve() for path, _ in files)
        or (values_map.is_symlink() and not values_map.exists())
        or values_map.is_dir()
    ):
        _fail("values_map must name a separate file")
    if not values_map.is_file():
        interactive = os.environ.get("CTS_NON_INTERACTIVE") != "1" and sys.stdin.isatty()
        try:
            draft = draft_values_map(chart_path, interactive=interactive)
        except ValueError as exc:
            _fail(str(exc))
        files.append((values_map, f"{DRAFT_MARKER}\n{draft}"))

    created: list[Path] = []
    for sub in ("fixtures", "assertions"):
        directory = project / "chart-test" / sub
        if not directory.is_dir():
            directory.mkdir(parents=True)
            created.append(directory)
    for path, content in files:
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("x") as output:
                output.write(content)
            created.append(path)

    # The one deliberate edit of an existing file: in the root layout Helm would pack
    # chart-test/ and the config into the release, so .helmignore must exclude them.
    helmignore = _ensure_helmignore(project) if chart_rel == "." else None

    if not created and not helmignore:
        print(f"Project already initialized in {project}. Nothing changed.")
    else:
        for path in created:
            print(f"+ {path.relative_to(project)}{'/' if path.is_dir() else ''}")
        if helmignore:
            print(helmignore)
        if values_map in created:
            print(f"Review the draft in {values_map.relative_to(project)} before using intents.")
    print("\nPack feasibility for this chart:")
    if values_map in created:
        kind = "draft values map (drafted this run, not reviewed)"
    elif _is_marked_draft(values_map):
        kind = "draft values map (written by an earlier init run, not reviewed)"
    else:
        kind = "reviewed values map"
    print(f"Source: {kind} {values_map.relative_to(project)}")
    for line in feasibility_report(project, values_map):
        print(line)
    if not created and not helmignore:
        return
    flag = f" --project-dir {shlex.quote(project_dir)}" if project_dir else ""
    # `run` only writes agent briefs; `test` is the command that executes scenarios.
    print(f"\nNext: htm test --suite pr-subset --no-fix{flag}")
