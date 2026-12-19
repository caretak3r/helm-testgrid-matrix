"""Run both bundled policy packs against one local Helm render, before cluster startup."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from collections.abc import Callable
from dataclasses import asdict
from datetime import UTC, datetime
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import NamedTuple

import yaml

from helm_testgrid_matrix.commands.check_cmd import _validate_values_files
from helm_testgrid_matrix.commands.init_cmd import _find_chart
from helm_testgrid_matrix.commands.project_resolve import find_project_dir, project_config
from testgrid.recommendations import (
    Recommendation,
    _make_rec_id,
    fence_untrusted,
    load_recommendations,
    save_recommendations,
)
from testgrid.render import render_recommendations

PACKS = Path(__file__).resolve().parents[4] / "policies"


class Violation(NamedTuple):
    engine: str
    policy: str
    rule: str
    kind: str
    namespace: str
    name: str
    message: str


def _kyverno(raw: bytes) -> list[Violation]:
    violations = []
    evaluated = False
    for report in yaml.safe_load_all(raw):
        if report["kind"] not in ("ClusterPolicyReport", "PolicyReport"):
            raise ValueError("unexpected report")
        if not isinstance(report["results"], list) or not report["results"]:
            raise ValueError("missing results")
        for row in report["results"]:
            if not all(isinstance(row[k], str) and row[k] for k in ("policy", "rule")):
                raise ValueError("missing policy or rule")
            status = row["result"]
            if status == "skip":
                continue
            if status not in ("pass", "fail", "warn"):
                raise ValueError("policy evaluation error")
            evaluated = True
            if status == "pass":
                continue
            if not isinstance(row["resources"], list) or not row["resources"]:
                raise ValueError("missing resource")
            for ref in row["resources"]:
                violations.append(
                    Violation(
                        "kyverno",
                        row["policy"],
                        row["rule"],
                        ref["kind"],
                        ref.get("namespace", ""),
                        ref["name"],
                        row["message"],
                    )
                )
    if not evaluated:
        raise ValueError("no evaluated rules")
    return violations


def _gator(raw: bytes) -> list[Violation]:
    rows = json.loads(raw)
    # Gator v3.17 marshals a nil result slice as JSON null on a clean scan.
    if rows is None:
        return []
    if not isinstance(rows, list):
        raise ValueError("expected a Gator result array")
    violations = []
    for row in rows:
        obj = row["violatingObject"]
        meta = obj["metadata"]
        # Never persist the whole object. It can contain confidential chart values.
        violations.append(
            Violation(
                "gator",
                row["constraint"]["metadata"]["name"],
                "",
                obj["kind"],
                meta.get("namespace", ""),
                meta["name"],
                row["msg"],
            )
        )
    return violations


def _run(args: list[str]) -> subprocess.CompletedProcess[bytes]:
    try:
        return subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
    except FileNotFoundError as exc:
        raise ValueError(f"{args[0]} not found on PATH") from exc
    except subprocess.TimeoutExpired as exc:
        raise ValueError(f"{args[0]} timed out") from exc


def _evaluate(args: list[str], parse: Callable[[bytes], list[Violation]]) -> list[Violation]:
    result = _run(args)
    try:
        rows = parse(result.stdout)
        for row in rows:
            if not all(isinstance(s, str) for s in row) or not all(
                (row.policy, row.kind, row.name, row.message)
            ):
                raise ValueError("incomplete violation")
        # Both tools can exit 1 on either a denial or an execution error.
        if result.returncode not in (0, 1) or (result.returncode and not rows):
            raise ValueError("no usable verdict")
    except (KeyError, TypeError, AttributeError, ValueError, yaml.YAMLError) as exc:
        raise ValueError(f"{args[0]} failed or returned an incomplete report") from exc
    return rows


def _scan(helm: list[str], profile: str) -> list[Violation]:
    result = _run(helm)
    if result.returncode or not result.stdout.strip():
        raise ValueError("helm template failed or produced no resources")
    kyverno, gatekeeper = PACKS / "kyverno", PACKS / "gatekeeper"
    pss = f"pss-{profile}.yaml"
    with TemporaryDirectory() as work:
        manifest = Path(work) / "rendered.yaml"
        manifest.write_bytes(result.stdout)
        violations = _evaluate(
            [
                "kyverno",
                "apply",
                str(kyverno / pss),
                str(kyverno / "best-practices"),
                "--resource",
                str(manifest),
                "--policy-report",
            ],
            _kyverno,
        )
        violations += _evaluate(
            [
                "gator",
                "test",
                "-f",
                str(gatekeeper / "templates"),
                "-f",
                str(gatekeeper / pss),
                "-f",
                str(gatekeeper / "best-practices.yaml"),
                "-f",
                str(manifest),
                "--output=json",
            ],
            _gator,
        )
    return sorted(set(violations))


def _publish(reports: Path, chart: str, scope: str, violations: list[Violation]) -> Path:
    now = datetime.now(UTC).isoformat()
    existing = load_recommendations(reports, strict=True)
    # The dashboard writer uses each ID as a directory name for its fix prompt.
    recs = {rec.id: rec for rec in existing}
    if len(recs) != len(existing) or any(not re.fullmatch(r"[a-zA-Z0-9_-]+", k) for k in recs):
        raise ValueError("invalid ID in recommendations")
    current: set[str] = set()
    for row in violations:
        rec_id = _make_rec_id(scope, json.dumps(row))
        current.add(rec_id)
        old = recs.get(rec_id)
        policy = row.policy + (f"/{row.rule}" if row.rule else "")
        resource = "/".join(filter(None, (row.kind, row.namespace, row.name)))
        title = f"{row.engine} · {policy} on {resource}"
        recs[rec_id] = Recommendation(
            id=rec_id,
            scenario_id=scope,
            category="policy-violation",
            severity="high",
            title=title,
            detail=f"{row.message}\nUpdate {chart} and rerun scan-policies with the same inputs.",
            affected_objects=[row.kind],
            run_refs=[],
            status=old.status if old and old.status != "fixed" else "open",
            dismissed_reason=old.dismissed_reason if old else "",
            created_at=old.created_at if old else now,
            updated_at=now,
            chart_path=chart,
            fix_prompt="Correct this chart policy violation. Recheck with scan-policies.\n"
            + fence_untrusted(f"{title}\n{row.message}"),
        )
    for rec in existing:
        if (
            rec.category == "policy-violation"
            and rec.scenario_id == scope
            and rec.id not in current
            and rec.status in ("open", "in_progress")
        ):
            rec.status, rec.updated_at = "fixed", now

    reports.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=reports) as stage:
        saved = save_recommendations(Path(stage), list(recs.values()))
        saved.replace(reports / saved.name)
    out = Path(os.environ.get("DASHBOARD_OUT") or reports / "dist")
    return render_recommendations(out, [asdict(r) for r in recs.values()], reports)


def scan_policies(
    project_dir: str | None,
    chart: str | None,
    profile: str,
    namespace: str,
    values: list[str] | None,
    reports_dir: str | None,
) -> int:
    """Return 0 for a clean scan, 1 for violations and 2 for an incomplete scan."""
    project = find_project_dir(project_dir) or Path.cwd()
    config = project_config(project)
    relative = _find_chart(project, chart or config.get("chart_dir"))
    files = _validate_values_files(values or [])
    reports = Path(reports_dir or os.getenv("REPORTS_DIR") or project / "chart-test/reports")
    try:
        if profile not in ("baseline", "restricted"):
            raise ValueError("--profile must be baseline or restricted")
        local = (project / relative).resolve()
        if not local.is_relative_to(project):
            raise ValueError("--chart must be inside the project")
        relative = str(local.relative_to(project))
        helm = ["helm", "template", "policy-scan", str(local), "--namespace", namespace]
        for path in files:
            helm.extend(["-f", path])
        violations = _scan(helm, profile)
        # The same values files can be edited to remediate a finding. Scope by path,
        # not contents, so a clean rescan can close it without affecting other inputs.
        inputs = [relative, namespace, *(os.path.relpath(p, project) for p in files)]
        scope = f"scan-policies:{profile}:{_make_rec_id(profile, json.dumps(inputs))}"
        page = _publish(reports, relative, scope, violations)
    except (OSError, ValueError) as exc:
        print(f"ERROR: scan-policies: {exc}", file=sys.stderr)
        return 2
    print(
        json.dumps(
            {
                "profile": profile,
                "chart_path": relative,
                "dashboard": str(page),
                "violations": [v._asdict() for v in violations],
            }
        )
    )
    return int(bool(violations))
