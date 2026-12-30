"""Collect a single helm-testgrid-matrix run into the dashboard data model.

Reads:
  <reports>/<run-id>/run-meta.yaml             (run-level metadata)
  <reports>/<run-id>/scenarios-snapshot.yaml   (which scenarios were dispatched)
  <reports>/<run-id>/agent-*/result.yaml       (per-scenario results from each agent)

OR — for single-scenario runs (run-scenario.sh output):
  <reports>/scenario-<id>-<ts>/result.yaml

Emits a Run dataclass that render.py consumes. No HTML here.
"""

from __future__ import annotations

import glob
import os
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import yaml

# Cloud-platform scenarios that were authored but never run locally.
# A missing manifest is a packaging bug: let it fail loudly.
_PROVIDERS_MANIFEST = Path(__file__).parents[3] / "defaults" / "providers.yaml"
with _PROVIDERS_MANIFEST.open() as _fh:
    _providers: dict[str, Any] = yaml.safe_load(_fh)["providers"]
CLOUD_PROVIDERS = frozenset(
    name for name, spec in _providers.items() if spec.get("lifecycle") == "authored-only"
)

STATUS_RANK = {
    "FAIL": 0,
    "PARTIAL": 1,
    "UNTESTED": 2,
    "INCONCLUSIVE": 3,
    "INTERRUPTED": 4,
    "SKIP": 5,
    "AUTHORED": 6,
    "PASS": 7,
}

KNOWN_STATUSES = frozenset(STATUS_RANK.keys()) | {"UNKNOWN"}
"""The set of status strings the collector recognizes.

Any ``result.yaml`` whose ``status`` is not in this set is normalized to
``"UNKNOWN"`` and surfaced visibly in the dashboard rather than being
silently CSS-coerced to ``status-unknown``.
"""


@dataclass
class Assertion:
    type: str
    status: str
    name: str = ""
    notes: str = ""
    depth_level: str = ""
    detail: object = None  # The runner decodes ASSERTION_DETAIL into a native YAML value.


@dataclass(frozen=True)
class FailureCause:
    stage: str
    assert_type: str = ""
    depth_level: str = ""
    detail_json: object = None


@dataclass
class Scenario:
    id: str
    name: str = ""
    description: str = ""
    cluster_provider: str = ""
    cluster_addons: list[str] = field(default_factory=list)
    mechanisms: list[str] = field(default_factory=list)
    tags: list[str] = field(default_factory=list)
    labels: dict[str, str] = field(default_factory=dict)
    # Populated from agent results:
    status: str = "UNTESTED"
    asserts: list[Assertion] = field(default_factory=list)
    duration_s: float = 0.0
    agent: int | None = None
    log_dir: str = ""
    fail_stage: str = ""
    fail_msg: str = ""
    # F2.1 / M11: artifact links for the dashboard scenario card.
    # Keys: "scenario" (str), "overrides" (str), "fixtures" (list[str]),
    #       "manifests" (list[str]).
    # Values are RELATIVE paths within the artifact bundle (relative to
    # artifact_dir), e.g. "scenario.yaml", "fixtures/tls.crt".
    # Empty dict means no artifacts/ bundle exists.
    # After render.py processes these, they become relative hrefs for HTML.
    artifact_links: dict[str, Any] = field(default_factory=dict)
    # M11: absolute source path of the artifacts/ directory, set by collect_run().
    # Used by render.py to copy artifact files into the dist tree.
    # None when no artifacts/ bundle exists for this scenario.
    artifact_dir: Path | None = None
    # Requested intent -> reason recorded at preflight, independent of the current map.
    unsupported_intents: dict[str, str] = field(default_factory=dict)

    @property
    def rolled_status(self) -> str:
        return self.status

    @property
    def failure_causes(self) -> list[FailureCause]:
        """Keep each failed check's evidence together, including stage-only failures."""
        if self.status != "FAIL":
            return []
        # Ordinary assertion failures have no fail_stage in the runner's result.
        causes = [
            FailureCause(self.fail_stage or "assert", a.type, a.depth_level, a.detail)
            for a in self.asserts
            if a.status == "FAIL"
        ]
        return causes or [FailureCause(self.fail_stage or "unknown")]

    @property
    def asserts_passed(self) -> int:
        return sum(1 for a in self.asserts if a.status == "PASS")

    @property
    def asserts_total(self) -> int:
        return len(self.asserts)


@dataclass
class Run:
    run_id: str
    timestamp_utc: str = ""
    num_agents: int = 0
    project_name: str = ""
    chart_name: str = ""
    chart_version: str = ""
    suite: str = ""
    cluster_provider: str = ""
    k8s_version: str = ""
    cluster_profile: str = ""
    enabled_addons: list[str] = field(default_factory=list)
    scenarios: list[Scenario] = field(default_factory=list)

    @property
    def status_counts(self) -> dict[str, int]:
        counts: dict[str, int] = {}
        for s in self.scenarios:
            counts[s.status] = counts.get(s.status, 0) + 1
        return counts

    @property
    def mechanism_index(self) -> dict[str, list[Scenario]]:
        idx: dict[str, list[Scenario]] = {}
        for s in self.scenarios:
            for m in s.mechanisms:
                idx.setdefault(m, []).append(s)
        return dict(sorted(idx.items()))

    @property
    def tag_index(self) -> dict[str, list[Scenario]]:
        idx: dict[str, list[Scenario]] = {}
        for s in self.scenarios:
            for t in s.tags:
                idx.setdefault(t, []).append(s)
        return dict(sorted(idx.items()))


class OrphanRunError(Exception):
    """Raised when a run directory has no valid metadata (no snapshot, no agent results)."""

    def __init__(self, run_dir: Path) -> None:
        super().__init__(f"orphan run dir: {run_dir}")
        self.run_dir = run_dir


def _load_yaml(path: Path) -> Any:
    with path.open() as f:
        return yaml.safe_load(f)


def load_snapshot(run_dir: Path) -> list[Scenario]:
    """The snapshot lists every scenario dispatched in this run."""
    snap_path = run_dir / "scenarios-snapshot.yaml"
    if not snap_path.exists():
        return []
    try:
        doc = _load_yaml(snap_path) or {}
    except yaml.YAMLError as exc:
        print(f"warn: corrupt {snap_path} — {exc}", file=sys.stderr)
        return []
    scenarios: list[Scenario] = []
    for s in doc.get("scenarios", []) or []:
        cluster = s.get("cluster", {}) or {}
        addons = [
            p.get("release", p.get("chart", "")) for p in (cluster.get("preinstall", []) or [])
        ]
        scenarios.append(
            Scenario(
                id=s["id"],
                name=s.get("name", ""),
                description=s.get("description", ""),
                cluster_provider=cluster.get("provider", ""),
                cluster_addons=[a for a in addons if a],
                mechanisms=list(s.get("mechanisms", []) or []),
                tags=list(s.get("tags", []) or []),
                labels=dict(s.get("labels", {}) or {}),
            )
        )
    return scenarios


def load_run_meta(run_dir: Path) -> dict[str, Any]:
    meta_path = run_dir / "run-meta.yaml"
    if not meta_path.exists():
        return {}
    try:
        return _load_yaml(meta_path) or {}
    except yaml.YAMLError as exc:
        print(f"warn: corrupt {meta_path} — {exc}", file=sys.stderr)
        return {}


def _meta_text(value: object) -> str:
    """A run-meta value that is a scalar or a list (mixed providers or versions) as text."""
    if isinstance(value, list):
        return ", ".join(str(x) for x in value)
    return str(value or "")


def _meta_profile(value: object) -> str:
    """The profile name a run recorded; empty for runs without one."""
    return value if isinstance(value, str) else ""


def _meta_addons(value: object) -> list[str]:
    return [a for a in value if isinstance(a, str)] if isinstance(value, list) else []


def _normalize_status(raw: object, context: str) -> str:
    """Strip *raw* and return it if known, else warn and return ``UNKNOWN``."""
    status = str(raw).strip()
    if status in KNOWN_STATUSES:
        return status
    print(
        f"warn: unknown status '{status}' in {context} — normalizing to UNKNOWN",
        file=sys.stderr,
    )
    return "UNKNOWN"


def _unsupported_intents(entries: object) -> dict[str, str]:
    """Ignore malformed optional evidence without losing the scenario verdict."""
    gaps: dict[str, str] = {}
    if isinstance(entries, list):
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            intent, reason = entry.get("intent"), entry.get("reason")
            if isinstance(intent, str) and intent and isinstance(reason, str) and reason:
                gaps.setdefault(intent, reason)
    return gaps


def _scenario_from_result(doc: dict[str, Any], agent: int | None) -> Scenario:
    """Build a Scenario record from a single result.yaml document."""
    raw_status = _normalize_status(
        doc.get("status") or "UNTESTED",
        f"result.yaml (scenario_id={doc.get('scenario_id', '?')})",
    )
    asserts = [
        Assertion(
            type=a.get("type", ""),
            status=(a.get("status") or "UNKNOWN").strip(),
            name=str(a.get("name", "") or "").strip(),
            notes=(a.get("notes") or "").strip(),
            depth_level=str(a.get("depth_level", "") or "").strip(),
            detail=a.get("detail"),
        )
        for a in (doc.get("asserts") or [])
    ]
    return Scenario(
        id=doc.get("scenario_id", ""),
        status=raw_status,
        asserts=asserts,
        duration_s=float(doc.get("duration_s", 0) or 0),
        agent=agent,
        log_dir=str(doc.get("log_dir", "") or ""),
        fail_stage=str(doc.get("fail_stage", "") or ""),
        fail_msg=str(doc.get("fail_msg", "") or "").strip(),
        unsupported_intents=_unsupported_intents(doc.get("unsupported_intents")),
    )


def load_agent_results(run_dir: Path) -> list[Scenario]:
    """Flatten agent-*/result.yaml docs into Scenario records (results only,
    no scenario metadata — that comes from the snapshot)."""
    out: list[Scenario] = []
    for path in sorted(glob.glob(str(run_dir / "agent-*/result.yaml"))):
        agent_dir = os.path.basename(os.path.dirname(path))
        agent_suffix = agent_dir.replace("agent-", "")
        agent_n = int(agent_suffix) if agent_suffix.isdigit() else None
        try:
            doc = _load_yaml(Path(path)) or {}
        except yaml.YAMLError as exc:
            print(f"warn: skipping malformed {path}: {exc}", file=sys.stderr)
            continue
        # Two formats supported:
        #  A) single scenario doc (from run-scenario.sh)
        #  B) {agent: N, results: [docs...]} (from dispatched swarm)
        if "results" in doc:
            for r in doc["results"]:
                out.append(_scenario_from_result(r, doc.get("agent", agent_n)))
        elif "scenario_id" in doc:
            out.append(_scenario_from_result(doc, agent_n))
    return out


def load_scenario_results(run_dir: Path) -> list[tuple[Scenario, Path]]:
    """Discover scenario-*/result.yaml docs under *run_dir*.

    The curated-live dispatch writes per-scenario results as
    ``scenario-<id>-<ts>/result.yaml`` (run-scenario.sh output format).
    This function discovers those files and returns
    ``(Scenario, artifact_dir_path)`` tuples so the caller can also
    locate the per-scenario ``artifacts/`` bundle.

    For an unparseable result, use the directory ID to report UNKNOWN
    with the parse error. Warn and skip if the directory has no valid ID.

    Returns a list of ``(scenario, artifact_dir)`` tuples.  The
    ``artifact_dir`` may point to a non-existent path if the scenario
    had no artifacts/ bundle.
    """
    # Load the run summary for scenarios with no per-scenario file.
    fallback: dict[str, str] = {}
    top_result_path = run_dir / "result.yaml"
    if top_result_path.is_file():
        try:
            top_doc = _load_yaml(top_result_path) or {}
            for entry in top_doc.get("scenarios", []) or []:
                sid = entry.get("id", "")
                sst = entry.get("status", "")
                if sid and sst:
                    fallback[sid] = sst
        except yaml.YAMLError:
            pass

    out: list[tuple[Scenario, Path]] = []
    # A malformed file with a known ID also takes precedence over the summary.
    parsed_ids: set[str] = set()
    for path in sorted(glob.glob(str(run_dir / "scenario-*/result.yaml"))):
        scenario_dir = Path(path).parent
        artifact_dir = scenario_dir / "artifacts"
        try:
            doc = _load_yaml(Path(path)) or {}
        except yaml.YAMLError as exc:
            # Try to extract the scenario_id from the directory name.
            # Format: scenario-<id>-<timestamp>
            scenario_id = _extract_scenario_id_from_dir(scenario_dir.name)
            if scenario_id:
                out.append(
                    (
                        Scenario(
                            id=scenario_id,
                            status="UNKNOWN",
                            fail_msg=f"result.yaml unparseable: {exc}",
                        ),
                        artifact_dir,
                    )
                )
                parsed_ids.add(scenario_id)
            else:
                print(
                    f"warn: skipping malformed {path}: {exc}",
                    file=sys.stderr,
                )
            continue
        if "scenario_id" not in doc:
            continue
        scenario = _scenario_from_result(doc, agent=None)
        out.append((scenario, artifact_dir))
        parsed_ids.add(scenario.id)

    # Fill in any scenarios from the top-level fallback that weren't
    # found in per-scenario dirs (e.g. cloud-authored scenarios that
    # were never dispatched but still appear in the aggregate).
    for sid, sst in fallback.items():
        if sid not in parsed_ids:
            out.append(
                (
                    Scenario(
                        id=sid,
                        status=_normalize_status(sst, f"aggregate result.yaml (scenario_id={sid})"),
                        agent=None,
                    ),
                    run_dir / "artifacts",  # fallback, may not exist
                )
            )

    return out


def _extract_scenario_id_from_dir(dir_name: str) -> str:
    """Extract the scenario id from a ``scenario-<id>-<ts>`` directory name.

    The suffix is ``<YYYYMMDD>-<HHMMSS>`` with an optional ``-<n>`` collision
    counter appended by ``run-scenario.sh``. Names that do not match return ``""``.

    Example: ``scenario-ingress-controllers-contour-basic-httpproxy-20260602-235135``
    → ``ingress-controllers-contour-basic-httpproxy``
    """
    m = re.fullmatch(r"scenario-(.+)-\d{8}-\d{6}(?:-\d+)?", dir_name)
    return m.group(1) if m else ""


def _collect_artifact_links(artifact_dir: Path) -> dict[str, Any]:
    """Scan an ``artifacts/`` directory and return relative-path locators.

    Keys:
      - ``"scenario"``: relative path ``"scenario.yaml"`` (if the file exists)
      - ``"overrides"``: relative path ``"applied-overrides.yaml"`` (if the file exists)
      - ``"fixtures"``: list of relative paths to files under ``artifacts/fixtures/``
        (e.g. ``["fixtures/tls.crt"]``); always present when ``fixtures/`` dir exists,
        even if empty.
      - ``"manifests"``: list of relative paths to YAML files under ``artifacts/manifests/``
        (e.g. ``["manifests/deployment.yaml"]``); always present when ``manifests/`` dir
        exists, even if empty.

    All paths are relative to *artifact_dir* so they are portable across machines.
    Returns an empty dict if *artifact_dir* does not exist or is not a directory.
    """
    if not artifact_dir.is_dir():
        return {}

    links: dict[str, Any] = {}

    if (artifact_dir / "scenario.yaml").is_file():
        links["scenario"] = "scenario.yaml"

    if (artifact_dir / "applied-overrides.yaml").is_file():
        links["overrides"] = "applied-overrides.yaml"

    fixtures_dir = artifact_dir / "fixtures"
    if fixtures_dir.is_dir():
        # Relative to artifact_dir: "fixtures/<name>"
        fixture_files = sorted(
            str(p.relative_to(artifact_dir)) for p in fixtures_dir.iterdir() if p.is_file()
        )
        links["fixtures"] = fixture_files  # always present (empty list if no files)

    manifests_dir = artifact_dir / "manifests"
    if manifests_dir.is_dir():
        manifest_files: list[str] = []
        # Recursively collect all YAML files under manifests/, relative to artifact_dir
        for p in sorted(manifests_dir.rglob("*.yaml")):
            if p.is_file():
                manifest_files.append(str(p.relative_to(artifact_dir)))
        links["manifests"] = manifest_files  # always present (empty list if no files)

    return links


def _run_result_has_scenarios(result_path: Path) -> bool:
    """True if a run-level result.yaml exists and carries a non-empty
    ``scenarios:`` array.

    This is the summary-only run shape written by ``dispatch-swarm.sh``'s
    run-level result.yaml (``_write_run_result_yaml``) and preserved by
    evidence commits that keep only ``result.yaml`` + ``run-meta.yaml``.
    Its per-scenario statuses are recovered by ``load_scenario_results``'s
    fallback, so the run is renderable and must not be treated as orphaned.
    """
    if not result_path.is_file():
        return False
    try:
        doc = _load_yaml(result_path) or {}
    except yaml.YAMLError:
        return False
    return bool(doc.get("scenarios"))


def collect_run(reports_dir: Path, run_id: str) -> Run:
    run_dir = reports_dir / run_id
    if not run_dir.is_dir():
        raise FileNotFoundError(f"run dir not found: {run_dir}")

    # Detect orphaned run dirs: no scenarios-snapshot.yaml AND no
    # agent-*/result.yaml files AND no scenario-*/result.yaml files AND no
    # run-level result.yaml carrying a scenarios[] array. That last shape is
    # what summary-only evidence runs commit (e.g. a sealed regression run
    # keeps result.yaml + run-meta.yaml but not the full per-scenario tree);
    # load_scenario_results() reads those statuses from result.yaml's
    # scenarios[] fallback, so such a run is real data, not an orphan.
    has_snapshot = (run_dir / "scenarios-snapshot.yaml").exists()
    has_agent_results = any(run_dir.glob("agent-*/result.yaml"))
    has_scenario_results = any(run_dir.glob("scenario-*/result.yaml"))
    has_run_result_scenarios = _run_result_has_scenarios(run_dir / "result.yaml")
    if (
        not has_snapshot
        and not has_agent_results
        and not has_scenario_results
        and not has_run_result_scenarios
    ):
        print(
            f"warn: skipped orphaned run dir {run_dir.name}"
            f" (no snapshot, no agent/scenario/run results)",
            file=sys.stderr,
        )
        raise OrphanRunError(run_dir)

    scenarios = load_snapshot(run_dir)
    agent_results = load_agent_results(run_dir)
    scenario_results = load_scenario_results(run_dir)

    by_id = {s.id: s for s in scenarios}

    # Merge agent results into snapshot scenarios.
    for res in agent_results:
        if res.id in by_id:
            s = by_id[res.id]
            s.status = res.status
            s.asserts = res.asserts
            s.duration_s = res.duration_s
            s.agent = res.agent
            s.log_dir = res.log_dir
            s.fail_stage = res.fail_stage
            s.fail_msg = res.fail_msg
            s.unsupported_intents = res.unsupported_intents
        else:
            # Result without a snapshot entry — keep it; surfaces as orphan.
            scenarios.append(res)

    # Merge per-scenario results (from scenario-<id>-<ts>/result.yaml).
    # Also build a lookup: scenario_id → artifact_dir for per-scenario
    # artifact population below.
    scenario_artifact_dirs: dict[str, Path] = {}
    for res, art_dir in scenario_results:
        scenario_artifact_dirs[res.id] = art_dir
        if res.id in by_id:
            s = by_id[res.id]
            s.status = res.status
            s.asserts = res.asserts
            s.duration_s = res.duration_s
            s.log_dir = res.log_dir
            s.fail_stage = res.fail_stage
            s.fail_msg = res.fail_msg
            s.unsupported_intents = res.unsupported_intents
        else:
            scenarios.append(res)

    # F2.3: cloud-platform scenarios (gke, eks, aks) always display AUTHORED
    # because they were authored but never actually run locally.
    for s in scenarios:
        if s.cluster_provider in CLOUD_PROVIDERS:
            s.status = "AUTHORED"

    # M11: populate artifact dir and relative links per scenario.
    # Three resolution paths:
    #   1. Per-scenario artifact dirs from scenario-<id>-<ts>/artifacts/
    #   2. Per-agent artifact dirs from agent-<n>/artifacts/
    #   3. Run-level artifacts/ as fallback
    # Cache: agent_n → (source_artifact_dir_or_None, relative_links_dict)
    artifact_info_cache: dict[int | None, tuple[Path | None, dict[str, Any]]] = {}
    for s in scenarios:
        # First: check per-scenario artifact dir (from scenario-*/ directories)
        per_scenario_art_dir = scenario_artifact_dirs.get(s.id)
        if per_scenario_art_dir is not None and per_scenario_art_dir.is_dir():
            _links = _collect_artifact_links(per_scenario_art_dir)
            if _links:
                s.artifact_dir = per_scenario_art_dir
                s.artifact_links = _links
                continue

        # Second: check per-agent artifact dir
        agent = s.agent
        if agent not in artifact_info_cache:
            if agent is not None:
                _adir: Path = run_dir / f"agent-{agent}" / "artifacts"
            else:
                # UNTESTED / no agent assigned — try run-level artifacts as fallback
                _adir = run_dir / "artifacts"
            _links = _collect_artifact_links(_adir)
            # Store None for artifact_dir when no artifacts exist (avoids spurious copies)
            artifact_info_cache[agent] = (_adir if _links else None, _links)
        _src_dir, _rel_links = artifact_info_cache[agent]
        s.artifact_dir = _src_dir
        s.artifact_links = dict(_rel_links)  # defensive copy per scenario

    meta = load_run_meta(run_dir)
    project = meta.get("project", {}) or {}
    chart = meta.get("chart", {}) or {}
    return Run(
        run_id=str(meta.get("run_id", run_id)),
        timestamp_utc=str(meta.get("timestamp_utc", "") or ""),
        num_agents=int(meta.get("num_agents", 0) or 0),
        project_name=str(project.get("name", "") or ""),
        chart_name=str(chart.get("name", "") or ""),
        chart_version=str(chart.get("version", "") or ""),
        suite=str(meta.get("suite", "") or ""),
        cluster_provider=_meta_text(meta.get("cluster_provider")),
        k8s_version=_meta_text(meta.get("k8s_version")),
        cluster_profile=_meta_profile(meta.get("cluster_profile")),
        enabled_addons=_meta_addons(meta.get("enabled_addons")),
        scenarios=scenarios,
    )


def discover_integrations(integrations_dir: Path) -> dict[str, list[str]]:
    """Walk category subdirs under integrations_dir and return
    ``{category: [primer_stem, ...]}`` where primer_stem is the filename
    minus the ``.md`` suffix.

    Only files matching ``*.md`` inside *subdirectories* are discovered —
    stray ``.md`` files at the top level are ignored (post-F1.3 they
    should not exist).
    """
    if not integrations_dir.is_dir():
        return {}
    result: dict[str, list[str]] = {}
    for child in sorted(integrations_dir.iterdir()):
        if not child.is_dir():
            continue
        primers = sorted(p.stem for p in child.iterdir() if p.is_file() and p.suffix == ".md")
        if primers:
            result[child.name] = primers
    return result


def list_runs(reports_dir: Path) -> list[str]:
    """List valid run directories under *reports_dir*.

    Discovers ANY immediate child directory containing a valid
    ``run-meta.yaml`` (parseable YAML with a ``run_id``), regardless of
    directory-name prefix.  Runs are de-duplicated by their ``run_id``
    so that a real directory and a symlink pointing at it collapse to
    EXACTLY ONE entry.

    Tie-break (deterministic):
      1. Real directories are preferred over symlinks.
      2. Within the same kind (both real or both symlinks), the shorter
         directory name wins.
      3. If names have equal length, the lexicographically smaller name
         wins (by ``sorted()`` stability of ``iterdir()``).

    * ``run-test-*`` directories are ALWAYS excluded — they are stub
      artifacts left by the integration test suite.
    * Directories without a valid/parseable ``run-meta.yaml`` or
      without a ``run_id`` are silently skipped without error.
    * Symlinked directories are followed (``p.is_dir()`` resolves
      symlinks).
    """
    if not reports_dir.is_dir():
        return []

    # run_id -> (dir_name, is_symlink)
    deduped: dict[str, tuple[str, bool]] = {}

    for p in sorted(reports_dir.iterdir()):
        # Follow symlinks via p.is_dir()
        if not p.is_dir():
            continue

        # run-test-* stub directories are always excluded
        if p.name.startswith("run-test-"):
            continue

        # Require a valid run-meta.yaml with a non-empty run_id
        meta_path = p / "run-meta.yaml"
        if not meta_path.is_file():
            continue

        try:
            meta = _load_yaml(meta_path) or {}
        except yaml.YAMLError:
            # Corrupt YAML — skip without crashing
            continue

        run_id = str(meta.get("run_id", "") or "").strip()
        if not run_id:
            continue

        is_symlink = p.is_symlink()

        if run_id not in deduped:
            deduped[run_id] = (p.name, is_symlink)
            continue

        # De-duplicate: keep the best candidate per the tie-break policy
        existing_name, existing_is_symlink = deduped[run_id]

        # Prefer real dir over symlink
        if existing_is_symlink and not is_symlink:
            deduped[run_id] = (p.name, is_symlink)
        elif not existing_is_symlink and is_symlink:
            pass  # keep existing real dir
        else:
            # Both real or both symlinks — prefer shorter name
            if len(p.name) < len(existing_name):
                deduped[run_id] = (p.name, is_symlink)

    return sorted(name for name, _ in deduped.values())
