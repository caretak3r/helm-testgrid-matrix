"""Render a Run into static HTML + JSON.

Native `<details>` handles expansion. Inline scripts add filters and deep links.
One sibling stylesheet per output dir; no asset hashing yet.
"""

from __future__ import annotations

import dataclasses
import json
import logging
import re
import shlex
import shutil
from collections import Counter, defaultdict
from collections.abc import Mapping
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import jsonschema
import yaml
from jinja2 import Environment, PackageLoader, select_autoescape

from .catalog import NOT_YET_RUN, generate_catalog
from .collect import CLOUD_PROVIDERS, STATUS_RANK, Run, Scenario
from .profiles import load_profile_manifest
from .recommendations import latest_scenario_statuses, run_order
from .versions import (
    VersionRow,
    build_version_rows,
    load_engine_defaults,
    load_project_overrides,
    merge_configs,
    validate_config,
)

STATUS_CSS = {
    "PASS": "status-pass",
    "FAIL": "status-fail",
    "PARTIAL": "status-partial",
    "INCONCLUSIVE": "status-inconclusive",
    "INTERRUPTED": "status-interrupted",
    "SKIP": "status-skip",
    "UNTESTED": "status-untested",
    "NOT RUN": "status-not-run",
    "AUTHORED": "status-authored",
    "UNKNOWN": "status-unknown",
}

# Chart-test-swarm mechanism vocabulary. Free-form, but these are the
# categories the dashboard knows how to group.
MECHANISM_CATEGORIES = ["addon", "subchart", "mesh", "ingress", "customer", "cloud", "version"]


# ---------------------------------------------------------------------------
# Variant grouping (F2.2)
# ---------------------------------------------------------------------------

GROUPING_THRESHOLD = 3
"""Minimum number of scenarios sharing a (category, integration) before
they are collapsed under a single integration header row."""


@dataclass
class VariantGroup:
    """A group of scenarios that share the same ``(category, integration)``.

    Rendered as a collapsible ``<details>`` block with the integration as
    the header summary and each variant member as a row in a sub-table.
    """

    category: str
    """e.g. ``certificates``, ``ingress-controllers``, ``service-mesh``."""

    integration: str
    """e.g. ``cert-manager``, ``traefik``, ``istio-ingress-gateway``."""

    scenarios: list[Scenario] = field(default_factory=list)
    """The variant scenarios belonging to this group."""

    @property
    def key(self) -> str:
        """Stable identifier for the group, e.g. ``certificates:cert-manager``."""
        return f"{self.category}:{self.integration}"

    @property
    def anchor(self) -> str:
        """HTML-safe anchor id for the group."""
        return f"group--{self.category}--{self.integration}"

    @property
    def variant_count(self) -> int:
        return len(self.scenarios)

    @property
    def rolled_status(self) -> str:
        """Worst-of-set status using ``STATUS_RANK`` ordering."""
        if not self.scenarios:
            return "UNTESTED"
        return min(
            (s.status for s in self.scenarios),
            key=lambda st: STATUS_RANK.get(st, 99),
        )

    @property
    def status_counts(self) -> dict[str, int]:
        """Per-status count across all variant scenarios."""
        counts: dict[str, int] = {}
        for s in self.scenarios:
            counts[s.status] = counts.get(s.status, 0) + 1
        return counts

    @property
    def status_breakdown(self) -> str:
        """Human-readable breakdown, e.g. ``"1 FAIL / 2 PASS"``.

        Iterates ``STATUS_RANK`` keys in rank order so adding a new status
        to ``STATUS_RANK`` automatically surfaces in breakdown text.
        Any statuses present in counts but not in ``STATUS_RANK`` (e.g.
        ``UNKNOWN``) are appended at the end.
        """
        parts: list[str] = []
        seen: set[str] = set()
        for st in STATUS_RANK:
            cnt = self.status_counts.get(st, 0)
            if cnt > 0:
                parts.append(f"{cnt} {st}")
                seen.add(st)
        # Append any statuses not in STATUS_RANK (e.g. UNKNOWN).
        for st, cnt in sorted(self.status_counts.items()):
            if cnt > 0 and st not in seen:
                parts.append(f"{cnt} {st}")
        return " / ".join(parts) if parts else "0 UNTESTED"


def _primary_mechanism_key(mechanisms: list[str]) -> tuple[str, str] | None:
    """Extract the ``(category, integration)`` key from a scenario's
    mechanism list.

    Uses the first mechanism that has at least two colon-separated parts
    (``category:integration`` or ``category:integration:variant``).
    Returns ``None`` if no suitable mechanism is found.
    """
    for m in mechanisms:
        parts = m.split(":")
        if len(parts) >= 2:
            return parts[0], parts[1]
    return None


def build_variant_groups(run: Run) -> tuple[list[VariantGroup], list[Scenario]]:
    """Partition *run.scenarios* into integration groups and standalones.

    **Groups**: Scenarios that share a ``(category, integration)`` key AND
    have at least ``GROUPING_THRESHOLD`` members are collapsed into a
    ``VariantGroup``.

    **Standalone**: Every scenario NOT in a qualifying group — this includes
    scenarios with no mechanisms, scenarios whose group has fewer than the
    threshold, and scenarios whose mechanism key could not be determined.

    Returns ``(groups, standalone)``.
    """
    # Bucket by (category, integration) key.
    buckets: dict[tuple[str, str], list[Scenario]] = defaultdict(list)
    unkeyed: list[Scenario] = []

    for s in run.scenarios:
        key = _primary_mechanism_key(s.mechanisms)
        if key is None:
            unkeyed.append(s)
        else:
            buckets[key].append(s)

    groups: list[VariantGroup] = []
    standalone: list[Scenario] = []

    for (cat, integ), members in sorted(buckets.items()):
        if len(members) >= GROUPING_THRESHOLD:
            groups.append(VariantGroup(category=cat, integration=integ, scenarios=members))
        else:
            standalone.extend(members)

    standalone.extend(unkeyed)
    return groups, standalone


def status_class(status: str) -> str:
    return STATUS_CSS.get(status, "status-unknown")


def mechanism_category(m: str) -> str:
    return m.split(":", 1)[0] if ":" in m else "other"


def mechanisms_by_category(run: Run) -> dict[str, list[tuple[str, list[Scenario]]]]:
    idx = run.mechanism_index
    grouped: dict[str, list[tuple[str, list[Scenario]]]] = {}
    for cat in MECHANISM_CATEGORIES:
        items = [(m, ss) for m, ss in idx.items() if mechanism_category(m) == cat]
        if items:
            grouped[cat] = items
    # Anything else falls under "other"
    other = [(m, ss) for m, ss in idx.items() if mechanism_category(m) not in MECHANISM_CATEGORIES]
    if other:
        grouped["other"] = other
    return grouped


def rollup_status(scenarios: list[Scenario]) -> str:
    if not scenarios:
        return "UNTESTED"
    return min((s.status for s in scenarios), key=lambda st: STATUS_RANK.get(st, 99))


CLOUD_TOOLTIP = "authored, not run locally"


def _detail_text(value: object) -> str:
    """Show decoded assertion detail as plain text; the template escapes it."""
    if isinstance(value, str):
        return value
    return json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False, default=str)


def _make_env() -> Environment:
    env = Environment(
        loader=PackageLoader("testgrid", "templates"),
        autoescape=select_autoescape(["html", "j2"]),
        trim_blocks=True,
        lstrip_blocks=True,
    )
    env.globals.update(
        status_class=status_class,
        rollup_status=rollup_status,
        cloud_tooltip=CLOUD_TOOLTIP,
    )
    env.filters["basename"] = lambda p: Path(str(p)).name if p else ""
    env.filters["detail_text"] = _detail_text
    return env


def _write_if_changed(path: Path, text: str) -> None:
    """Write *text* to *path* unless the file already holds exactly that text."""
    if path.is_file() and path.read_text(encoding="utf-8") == text:
        return
    path.write_text(text, encoding="utf-8")


# Match a path root, not a component of e.g. reports/home/demo or /tmp/Users/demo.
# Serialized run notes may start a new line with a JSON escape before the path.
_HOME_DIR = re.compile(
    r"(?:(?<![\w./~-])|(?<=\\[nrt]))(?:(?:file|unix)://)?"
    r"/(?:Users|home)/(?:[\w.@+-]|\\u[0-9a-f]{4})+"
)


def _scrub_home_paths(text: str) -> str:
    """Keep the useful path below the home directory without exposing the account."""
    if "/Users/" not in text and "/home/" not in text:
        return text
    return _HOME_DIR.sub("~", text)


def _write_public_text(path: Path, text: str) -> None:
    """Scrub rendered pages and run data, leaving local CLI fix prompts intact."""
    _write_if_changed(path, _scrub_home_paths(text))


def _copy_assets(out_dir: Path) -> None:
    css_src = Path(__file__).parent / "templates" / "style.css"
    shutil.copy(css_src, out_dir / "style.css")


def _redact_secret_manifest(src: Path, dst: Path) -> None:
    """Copy a captured secrets.yaml with data/stringData stripped.

    Fail closed: anything but a mapping whose ``items`` is a list of mappings
    (unparsable YAML, a top-level list, a bare Secret, non-mapping items)
    produces a placeholder, never raw bytes.
    """
    try:
        doc = yaml.safe_load(src.read_text(encoding="utf-8"))
    except yaml.YAMLError:
        doc = None
    items = doc.get("items") if isinstance(doc, dict) else None
    if not isinstance(items, list) or not all(isinstance(item, dict) for item in items):
        _write_if_changed(
            dst,
            "# redacted: secrets.yaml could not be parsed; content withheld (SEC-01)\n",
        )
        return
    for item in items:
        item.pop("data", None)
        item.pop("stringData", None)
        annotations = (item.get("metadata") or {}).get("annotations") or {}
        annotations.pop("kubectl.kubernetes.io/last-applied-configuration", None)
    _write_if_changed(dst, yaml.safe_dump(doc, sort_keys=False))


def _copy_artifact_bundle(
    scenario_id: str,
    artifact_dir: Path,
    artifact_links: dict[str, Any],
    run_out_dir: Path,
) -> dict[str, Any]:
    """Copy artifact files from *artifact_dir* into the dist tree and return relative hrefs.

    For each key in *artifact_links* (which holds relative paths within the bundle,
    e.g. ``"scenario.yaml"`` or ``["fixtures/tls.crt"]``), this function:

    1. Copies the source file from ``artifact_dir/<rel_path>`` to
       ``run_out_dir/<scenario_id>/artifacts/<rel_path>`` (byte-identical via
       ``shutil.copy2``, except ``manifests/**/secrets.yaml``, which is written
       with Secret data stripped by ``_redact_secret_manifest``).
    2. Returns a new dict whose values are relative hrefs suitable for use in
       the rendered HTML, e.g. ``"<scenario_id>/artifacts/scenario.yaml"``.

    Relative hrefs are relative to ``run_out_dir/index.html`` — the run page that
    contains the scenario card.  They never begin with ``/``, ``file:``,
    ``http(s):``, or a host filesystem prefix.

    The original *artifact_dir* (under ``reports/``) is never modified.
    Parent directories under the dest tree are created as needed.
    Files are copied in deterministic (sorted) order for reproducible builds.
    """
    rel_hrefs: dict[str, Any] = {}
    scenario_art_dir = run_out_dir / scenario_id / "artifacts"

    if "scenario" in artifact_links:
        src = artifact_dir / artifact_links["scenario"]
        dst = scenario_art_dir / "scenario.yaml"
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(str(src), str(dst))
        rel_hrefs["scenario"] = f"{scenario_id}/artifacts/scenario.yaml"

    if "overrides" in artifact_links:
        src = artifact_dir / artifact_links["overrides"]
        dst = scenario_art_dir / "applied-overrides.yaml"
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(str(src), str(dst))
        rel_hrefs["overrides"] = f"{scenario_id}/artifacts/applied-overrides.yaml"

    if "fixtures" in artifact_links:
        fixture_hrefs: list[str] = []
        for rel_path in sorted(artifact_links["fixtures"]):
            src = artifact_dir / rel_path
            dst = scenario_art_dir / rel_path
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(str(src), str(dst))
            fixture_hrefs.append(f"{scenario_id}/artifacts/{rel_path}")
        rel_hrefs["fixtures"] = sorted(fixture_hrefs)

    if "manifests" in artifact_links:
        manifest_hrefs: list[str] = []
        for rel_path in sorted(artifact_links["manifests"]):
            src = artifact_dir / rel_path
            dst = scenario_art_dir / rel_path
            dst.parent.mkdir(parents=True, exist_ok=True)
            if Path(rel_path).name == "secrets.yaml":
                _redact_secret_manifest(src, dst)
            else:
                shutil.copy2(str(src), str(dst))
            manifest_hrefs.append(f"{scenario_id}/artifacts/{rel_path}")
        rel_hrefs["manifests"] = sorted(manifest_hrefs)

    return rel_hrefs


# ---------------------------------------------------------------------------
# Inline artifact / error codeblocks (embedded file content)
# ---------------------------------------------------------------------------

# Markers that anchor the "focused window" of a failing log.
_ERROR_MARKER_RE = re.compile(r"fail|error|fatal|panic|exit code|non-zero", re.IGNORECASE)
_FAILURE_LINE = re.compile(r"^[ \t]*(?:FAIL(?:ED)?|ERROR|FATAL|PANIC):[ \t]*(\S.*)", re.I | re.M)


@dataclass
class CodeBlock:
    """A single embedded, expandable codeblock rendered on the run page.

    ``content`` holds the (already capped) UTF-8 text to embed.  ``href`` is the
    relative dist path to the full copied file (``None`` for synthesized error
    text that has no backing file).
    """

    basename: str
    href: str | None
    content: str
    truncated: bool
    shown_lines: int
    total_lines: int
    bytes: int
    label: str = ""


@dataclass
class ArtifactBlocks:
    """Embedded codeblocks for a scenario's captured artifacts."""

    scenario: CodeBlock | None = None
    overrides: CodeBlock | None = None
    fixtures: list[CodeBlock] = field(default_factory=list)
    manifests: list[CodeBlock] = field(default_factory=list)
    has_fixtures: bool = False
    has_manifests: bool = False


@dataclass
class ErrorBlock:
    """One explanation and a focused log, with the report as a fallback."""

    cause: str
    check: str
    error_content: CodeBlock | None = None
    log_snippet: CodeBlock | None = None
    logged_notes: set[str] = field(default_factory=set)


@dataclass
class ScenarioBlocks:
    """Render-only blocks for one scenario record (not serialized to JSON)."""

    anchor: str
    artifacts: ArtifactBlocks | None = None
    error: ErrorBlock | None = None


def _cap_text(raw: str, max_lines: int = 200, max_bytes: int = 65536) -> tuple[str, bool]:
    """Cap *raw* by whichever of ``max_lines`` / ``max_bytes`` is hit first.

    Returns ``(text, truncated)``.
    """
    truncated = False
    encoded = raw.encode("utf-8")
    if len(encoded) > max_bytes:
        raw = encoded[:max_bytes].decode("utf-8", errors="replace")
        truncated = True
    lines = raw.splitlines()
    if len(lines) > max_lines:
        lines = lines[:max_lines]
        raw = "\n".join(lines)
        truncated = True
    return raw, truncated


def _read_capped_text(
    path: Path, max_lines: int = 200, max_bytes: int = 65536
) -> tuple[str, bool, int]:
    """Read *path* as UTF-8 (errors replaced) and cap it for inline embedding.

    Returns ``(text, truncated, total_lines)`` where ``total_lines`` is the line
    count of the *full* file.  On ``OSError`` returns ``("", False, 0)``.
    """
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ("", False, 0)
    total_lines = len(raw.splitlines())
    text, truncated = _cap_text(raw, max_lines, max_bytes)
    return text, truncated, total_lines


def _file_codeblock(scenario_id: str, artifact_dir: Path, rel: str) -> CodeBlock:
    """Build a :class:`CodeBlock` for a single artifact file.

    Content is read from ``artifact_dir/<rel>`` — the dist copy, so embedded text
    matches the published file — and the href points at that same copied file
    (``<scenario_id>/artifacts/<rel>``).
    """
    src = artifact_dir / rel
    content, truncated, total_lines = _read_capped_text(src)
    try:
        size = src.stat().st_size
    except OSError:
        size = 0
    return CodeBlock(
        basename=Path(rel).name,
        href=f"{scenario_id}/artifacts/{rel}",
        content=content,
        truncated=truncated,
        shown_lines=len(content.splitlines()) if content else 0,
        total_lines=total_lines,
        bytes=size,
    )


def _build_artifact_blocks(
    scenario_id: str, artifact_dir: Path, src_links: dict[str, Any]
) -> ArtifactBlocks:
    """Build embedded codeblocks for every captured artifact.

    *src_links* are the bundle-relative locators (as produced by
    ``_collect_artifact_links``) and *artifact_dir* is the scenario's dist
    artifacts dir, so this must be called AFTER ``_copy_artifact_bundle``: the
    embedded text is then the redacted copy, never a raw source (SEC-01).
    Files are read in sorted order for deterministic output.
    """
    ab = ArtifactBlocks()
    if "scenario" in src_links:
        ab.scenario = _file_codeblock(scenario_id, artifact_dir, src_links["scenario"])
    if "overrides" in src_links:
        ab.overrides = _file_codeblock(scenario_id, artifact_dir, src_links["overrides"])
    if "fixtures" in src_links:
        ab.has_fixtures = True
        ab.fixtures = [
            _file_codeblock(scenario_id, artifact_dir, rel) for rel in sorted(src_links["fixtures"])
        ]
    if "manifests" in src_links:
        ab.has_manifests = True
        ab.manifests = [
            _file_codeblock(scenario_id, artifact_dir, rel)
            for rel in sorted(src_links["manifests"])
        ]
    return ab


def _resolve_relevant_log(logs_dir: Path, fail_stage: str, asserts: list[Any]) -> Path | None:
    """Resolve the most relevant log file for a failing scenario.

    Resolution order:
      1. First FAIL assert -> ``assert-<idx>-<type>.log`` (then any
         ``assert-*-<type>.log``), else fall through to the stage log.
      2. ``<fail_stage>.log`` when *fail_stage* is set.
      3. An explicit failure in an assertion log if assertions are missing.
      4. The last-modified ``*.log`` under *logs_dir*.

    Returns ``None`` when nothing is resolvable.
    """
    if not logs_dir.is_dir():
        return None

    for idx, a in enumerate(asserts):
        if getattr(a, "status", "") == "FAIL":
            a_type = getattr(a, "type", "")
            exact = logs_dir / f"assert-{idx}-{a_type}.log"
            if exact.is_file():
                return exact
            glob_matches = sorted(logs_dir.glob(f"assert-*-{a_type}.log"))
            if glob_matches:
                return glob_matches[0]
            break  # fall through to stage / last-modified resolution

    if fail_stage:
        stage_log = logs_dir / f"{fail_stage}.log"
        if stage_log.is_file():
            return stage_log

    # Broken result files can leave the aggregate verdict but no assertions.
    # Check the evidence before falling back to e.g. a successful install log.
    if not asserts:
        for path in sorted(logs_dir.glob("assert-*.log")):
            if path.is_file() and _FAILURE_LINE.search(_extract_log_snippet(path)[0]):
                return path

    log_files = [p for p in logs_dir.glob("*.log") if p.is_file()]
    if log_files:
        return max(log_files, key=lambda p: (p.stat().st_mtime_ns, p.name))
    return None


def _extract_log_snippet(path: Path, before: int = 20, tail: int = 40) -> tuple[str, int]:
    """Extract a focused window from *path*.

    Anchors on the LAST line matching an error marker and shows ~*before* lines
    before it through end-of-file; if no marker is found, shows the last ~*tail*
    lines.  Returns ``(window_text, total_lines)``.
    """
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ("", 0)
    lines = raw.splitlines()
    if not lines:
        return ("", 0)
    last_marker: int | None = None
    for i, line in enumerate(lines):
        if _ERROR_MARKER_RE.search(line):
            last_marker = i
    window = lines[max(0, last_marker - before) :] if last_marker is not None else lines[-tail:]
    return ("\n".join(window), len(lines))


_NO_CAUSE = "No cause was recorded. Check the runner output."


def _failure_cause(message: str, notes: str, log: str) -> str:
    """Select one diagnostic line. Never promote a command or a PASS to a cause."""
    for text in (message, notes, log):
        matches: list[str] = _FAILURE_LINE.findall(text)
        if matches:
            return matches[-1].strip()
    if message.startswith("result.yaml had parse errors"):
        return "The run reported a failure, but the scenario result could not be parsed."
    for line in reversed((message or notes).splitlines()):
        line = line.strip()
        if line and not line.startswith(("exec:", "==>", "PASS:")):
            return line
    return _NO_CAUSE


def _build_error_block(scenario: Scenario, run_out_dir: Path) -> ErrorBlock:
    """Build the error content + focused log snippet for a FAIL scenario.

    The error text is sourced from ``scenario.fail_msg`` when present, otherwise
    from the concatenated notes of all FAIL asserts (with each assert ``type`` as
    a heading).  The resolved relevant log is copied into the dist tree so the
    snippet's "View full log" link is servable over HTTP.
    """
    if scenario.fail_msg:
        error_text = scenario.fail_msg
    else:
        parts = [
            f"{a.name or a.type}:\n{a.notes}"
            for a in scenario.asserts
            if a.status == "FAIL" and a.notes
        ]
        error_text = "\n\n".join(parts)

    error_content: CodeBlock | None = None
    if error_text:
        content, truncated = _cap_text(error_text)
        error_content = CodeBlock(
            basename="Recorded failure",
            href=None,
            content=content,
            truncated=truncated,
            shown_lines=len(content.splitlines()) if content else 0,
            total_lines=len(error_text.splitlines()),
            bytes=len(error_text.encode("utf-8")),
        )

    failed = next((a for a in scenario.asserts if a.status == "FAIL"), None)
    check = (failed.name or failed.type) if failed else scenario.fail_stage
    log_snippet: CodeBlock | None = None
    raw = ""
    window = ""
    if scenario.artifact_dir is not None:
        log_path = _resolve_relevant_log(
            scenario.artifact_dir / "logs", scenario.fail_stage, scenario.asserts
        )
        if log_path is not None and log_path.is_file():
            dst = run_out_dir / scenario.id / "artifacts" / "logs" / log_path.name
            dst.parent.mkdir(parents=True, exist_ok=True)
            # Preserve line endings and non-UTF-8 bytes in the downloadable log.
            raw = log_path.read_bytes().decode("utf-8", errors="surrogateescape")
            size = dst.write_bytes(_scrub_home_paths(raw).encode("utf-8", errors="surrogateescape"))
            dist_href = f"{scenario.id}/artifacts/logs/{log_path.name}"
            window, total_lines = _extract_log_snippet(dst)
            if not check and log_path.name.startswith("assert-") and _FAILURE_LINE.search(window):
                check = re.sub(r"^assert-\d+-", "", log_path.stem)
            content, truncated = _cap_text(window)
            log_snippet = CodeBlock(
                basename=log_path.name,
                href=dist_href,
                content=content,
                truncated=truncated,
                shown_lines=len(content.splitlines()) if content else 0,
                total_lines=total_lines,
                bytes=size,
                label="log snippet",
            )

    evidence = raw.replace("\r\n", "\n") if log_snippet else error_text
    cause = _failure_cause(scenario.fail_msg, failed.notes if failed else "", window)
    # The failure-causes list shows a stage or a failed check, so never say that no cause exists.
    if cause == _NO_CAUSE and failed:
        shown = log_snippet or error_content or failed.detail is not None
        cause = f"The {check} check failed." + (
            " See the evidence below." if shown else " It recorded no output."
        )
    elif scenario.fail_stage and (cause == _NO_CAUSE or cause.startswith("see ")):
        cause = f"The {scenario.fail_stage} stage failed. Check the stage log."
    return ErrorBlock(
        cause=cause,
        check=check,
        error_content=error_content,
        log_snippet=log_snippet,
        logged_notes={a.notes for a in scenario.asserts if a.notes and a.notes in evidence},
    )


def _load_run_versions(run: Run) -> dict[str, Any] | None:
    """Load the version snapshot of a run from its scenario ``versions.json`` artifacts.

    Scans scenarios in sorted order (same order as render_run). The result is
    the parsed contents of the first ``artifacts/versions.json`` found, so the
    preinstalls come from that file. Its ``k8s_server`` is replaced by every
    distinct ``k8s_server`` of the run's scenarios (sorted, comma-separated),
    because scenarios can run on clusters of different versions.
    Returns ``None`` when no scenario has a versions.json artifact — this
    is the normal case for legacy runs or agent-dispatched runs where the
    artifact bundle structure differs.

    Parameters
    ----------
    run:
        The run whose scenarios are scanned for a versions.json artifact.

    Returns
    -------
    dict or None
        Parsed JSON dict from the first artifact, or ``None`` if unavailable
        or malformed.
    """
    first: dict[str, Any] | None = None
    servers: set[str] = set()
    for s in sorted(run.scenarios, key=lambda s: s.id):
        if s.artifact_dir is None:
            continue
        versions_path = s.artifact_dir / "versions.json"
        if not versions_path.is_file():
            continue
        try:
            data: dict[str, Any] = json.loads(versions_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            continue
        if first is None:
            first = data
        server = data.get("k8s_server")
        if isinstance(server, str) and server:
            servers.add(server)
    if first is None:
        return None
    if servers:
        first = {**first, "k8s_server": ", ".join(sorted(servers))}
    return first


def _empty_scenario_columns(scenarios: list[Scenario]) -> list[str]:
    """Keep the same columns in the standalone table and all variant groups."""

    def has_text(value: str | None) -> bool:
        return value is not None and str(value).strip() not in ("", "—")

    populated = {
        "Cluster shape": any(
            has_text(s.cluster_provider) or any(map(has_text, s.cluster_addons)) for s in scenarios
        ),
        "Tags": any(has_text(tag) for s in scenarios for tag in s.tags),
        "Asserts": any(s.asserts_total for s in scenarios),
        "Agent": any(s.agent is not None for s in scenarios),
    }
    return [label for label, present in populated.items() if not present]


def render_run(run: Run, out_dir: Path) -> Path:
    env = _make_env()
    tpl = env.get_template("run.html.j2")
    run_dir = out_dir / run.run_id
    run_dir.mkdir(parents=True, exist_ok=True)

    # Deterministic ordering: sort scenarios lexicographically by id
    # before building variant groups and rendering.
    run.scenarios.sort(key=lambda s: s.id)
    # Re-sort variant group members for deterministic sub-table ordering.
    # Also sort standalone scenarios within the run (already done above).

    # Load versions.json from artifact dirs BEFORE _copy_artifact_bundle
    # replaces s.artifact_dir with relative hrefs.  The artifact_dir field
    # itself is not modified by _copy_artifact_bundle, so this is safe.
    run_versions = _load_run_versions(run)

    # M11: copy artifact files into dist tree and replace artifact_links with
    # relative hrefs (relative to run_dir/index.html).  Scenarios without an
    # artifact_dir (legacy runs or UNTESTED) are left with an empty dict.
    # Inline codeblocks (embedded file content) are built from the dist copies,
    # never the raw bundle, so they inherit secrets.yaml redaction.
    # The last occurrence owns the catalog fragment, matching latest_scenario_statuses.
    # Older snapshot rows must not share its detail target or overwrite its evidence.
    remaining = Counter(s.id for s in run.scenarios)
    reserved = set(remaining)
    blocks: dict[int, ScenarioBlocks] = {}
    for s in run.scenarios:
        remaining[s.id] -= 1
        anchor = s.id
        if remaining[s.id]:
            anchor = f"{s.id}--previous-{remaining[s.id]}"
            while anchor in reserved:
                anchor += "-"
            reserved.add(anchor)
        block = blocks[id(s)] = ScenarioBlocks(anchor=anchor)
        if s.artifact_dir is not None and s.artifact_links:
            src_links = s.artifact_links  # bundle-relative locators
            s.artifact_links = _copy_artifact_bundle(anchor, s.artifact_dir, src_links, run_dir)
            block.artifacts = _build_artifact_blocks(
                anchor, run_dir / anchor / "artifacts", src_links
            )
        if s.status == "FAIL":
            block.error = _build_error_block(dataclasses.replace(s, id=anchor), run_dir)

    groups, standalone = build_variant_groups(run)
    # Ensure variant group members are sorted lexicographically.
    for g in groups:
        g.scenarios.sort(key=lambda s: s.id)
    standalone.sort(key=lambda s: s.id)

    totals = run.status_counts
    html = tpl.render(
        run=run,
        start_time=run_order(run)[0],
        counts=sorted(totals.items(), key=lambda item: STATUS_RANK.get(item[0], 99)),
        run_versions=run_versions,
        mechanisms_by_category=mechanisms_by_category(run),
        variant_groups=groups,
        standalone_scenarios=standalone,
        hidden_columns=_empty_scenario_columns(run.scenarios),
        block_for=lambda scenario: blocks[id(scenario)],
        failures=[s for s in run.scenarios if s.status == "FAIL"],
        VariantGroup=VariantGroup,
        active_page="runs",
        base_path="../",
    )
    _write_public_text(run_dir / "index.html", html)
    _write_public_text(run_dir / "run.json", _run_to_json(run))
    _copy_assets(run_dir)
    return run_dir / "index.html"


def _result_counts(run: Run) -> dict[str, int]:
    """Keep the same segment and label order on Home and Run History."""
    totals = run.status_counts
    return {s: totals[s] for s in STATUS_CSS if s in totals}


def _render_history(runs: list[Run], out_dir: Path, page: str) -> Path:
    # Keep the optional ID sort case-sensitive regardless of browser locale.
    ids = sorted((run.run_id for run in runs), reverse=True)
    id_ranks = {run_id: rank for rank, run_id in enumerate(ids)}
    rows = []
    latest_failure = None
    statuses: set[str] = set()
    for recency, run in enumerate(sorted(runs, key=run_order, reverse=True)):
        stamp, run_id = run_order(run)
        counts = _result_counts(run)
        statuses.update(counts)
        if latest_failure is None and "FAIL" in counts:
            latest_failure = run_id
        rows.append(
            {
                "id": run_id,
                "suite": run.suite or "Unspecified",
                "time": stamp,
                "recency": recency,
                "id_rank": id_ranks[run_id],
                "counts": counts,
                "profile": run.cluster_profile,
                "addons": run.enabled_addons,
                "rank": min((STATUS_RANK.get(s, 99) for s in counts), default=100),
            }
        )

    out_dir.mkdir(parents=True, exist_ok=True)
    tpl = _make_env().get_template(f"{page}.html.j2")
    html = tpl.render(
        rows=rows,
        statuses=sorted(statuses, key=lambda s: STATUS_RANK.get(s, 99)),
        latest_failure=latest_failure,
        active_page="runs",
        base_path="",
    )
    out_path = out_dir / f"{page}.html"
    _write_public_text(out_path, html)
    _copy_assets(out_dir)
    return out_path


def render_index(runs: list[Run], out_dir: Path) -> Path:
    return _render_history(runs, out_dir, "index")


def render_runs(runs: list[Run], out_dir: Path) -> Path:
    """Render run history without overwriting the legacy index."""
    return _render_history(runs, out_dir, "runs")


@dataclass
class HomeSummary:
    """Summary metrics displayed on the home page landing cards.

    All fields have zero/default values so callers can supply only what
    is known and leave the rest at their defaults.
    """

    run_count: int = 0
    """Total number of runs available in the reports directory."""

    pass_rate_pct: float = 0.0
    """Scenario pass rate: PASS scenarios / all catalog scenarios (0–100).

    The numerator counts only scenarios with status ``PASS``.  The
    denominator includes authored-only (cloud) scenarios, which are never
    run and never PASS, so they only ever sit in the denominator.
    """

    open_rec_count: int = 0
    """Number of open recommendations in ``recommendations.json``."""

    fixed_rec_count: int = 0
    """Number of fixed recommendations in ``recommendations.json``."""

    version_status: str = "default"
    """Human-readable version config status.

    Typical values: ``"configured"`` (project versions.yaml present) or
    ``"default"`` (engine defaults only).
    """


def _catalog_failures(
    matrix: MatrixView | None, newest_first: list[Run], out_dir: Path
) -> list[tuple[str, str, bool]]:
    """Find each current failure's run, even outside the five visible columns."""
    failed = {e.scenario_id for e, status in matrix.rows if status == "FAIL"} if matrix else set()
    failures = []
    for run in newest_first:
        if not failed:
            break
        linked = (out_dir / run.run_id / "index.html").is_file()
        for scenario in run.scenarios:
            if scenario.id in failed:
                failed.remove(scenario.id)
                failures.append((scenario.id, run.run_id, linked))
    return failures


def render_home(
    summary: HomeSummary,
    out_dir: Path,
    *,
    runs: list[Run] | None = None,
    matrix: MatrixView | None = None,
) -> Path:
    """Render run health separately from the latest result per catalog scenario."""
    env = _make_env()
    tpl = env.get_template("home.html.j2")
    out_dir.mkdir(parents=True, exist_ok=True)
    ordered = sorted(runs or [], key=run_order, reverse=True)
    history = []
    for run in ordered[:5]:
        stamp, run_id = run_order(run)
        counts = _result_counts(run)
        # UNKNOWN is not ranked by the collector. Never turn a mixed run green.
        verdict = rollup_status(run.scenarios)
        if verdict == "PASS" and "UNKNOWN" in counts:
            verdict = "UNKNOWN"
        history.append(
            {
                "id": run_id,
                "linked": (out_dir / run_id / "index.html").is_file(),
                "time": stamp,
                "counts": counts,
                "verdict": verdict,
                "total": len(run.scenarios),
            }
        )
    html = tpl.render(
        matrix=matrix,
        history=history,
        failures=_catalog_failures(matrix, ordered, out_dir)[:4],
        run_count=summary.run_count,
        pass_rate_pct=summary.pass_rate_pct,
        open_rec_count=summary.open_rec_count,
        fixed_rec_count=summary.fixed_rec_count,
        version_status=summary.version_status,
        active_page="home",
        base_path="",
    )
    out_path = out_dir / "home.html"
    _write_public_text(out_path, html)
    _copy_assets(out_dir)
    return out_path


def _write_fix_prompt_files(
    reports_dir: Path,
    recommendations: list[dict[str, Any]],
) -> None:
    """Write ``.fix-prompt.json`` files for open/in_progress recommendations.

    For each recommendation with status ``"open"`` or ``"in_progress"``,
    a ``reports/fixes/<rec-id>/.fix-prompt.json`` file is created containing
    the recommendation ID, fix prompt text, scenario path, chart path, and
    creation timestamp.  These files are consumed by the
    ``helm-testgrid-matrix fix <rec-id>`` CLI command.

    Files for fixed or dismissed recommendations are NOT written (the fix
    has already been applied or the recommendation was explicitly dismissed).

    Parameters
    ----------
    reports_dir:
        Reports root directory (where ``fixes/`` subdirectory is created).
    recommendations:
        List of recommendation dicts.
    """
    from datetime import UTC, datetime

    fixes_dir = reports_dir / "fixes"
    now = datetime.now(UTC).isoformat()

    for rec in recommendations:
        status = rec.get("status", "open")
        if status not in ("open", "in_progress"):
            continue

        rec_id = rec.get("id", "")
        if not rec_id:
            continue

        fix_dir = fixes_dir / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)
        fix_file = fix_dir / ".fix-prompt.json"

        data: dict[str, Any] = {
            "recommendation_id": rec_id,
            "fix_prompt": rec.get("fix_prompt", ""),
            "scenario_path": rec.get("scenario_id", ""),
            "chart_path": rec.get("chart_path", "chart"),
            "created_at": now,
        }
        _write_if_changed(fix_file, json.dumps(data, indent=2, ensure_ascii=False))


def _recommendation_sections(items: list[dict[str, Any]]) -> list[list[dict[str, Any]]]:
    """Keep matching tags together in the order they first appear in the severity-sorted list."""
    sections: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    for rec in items:
        sections[rec.get("category", ""), rec.get("severity", "")].append(rec)
    return list(sections.values())


def render_recommendations(
    out_dir: Path,
    recommendations: list[dict[str, Any]] | None = None,
    reports_dir: Path | None = None,
) -> Path:
    """Render the recommendations page as ``recommendations.html``.

    Group recommendations by status, with urgent items first in each group.
    For open/in_progress recommendations, a ``.fix-prompt.json`` file
    is written to ``reports_dir/fixes/<rec-id>/`` (or ``out_dir/fixes/``
    when *reports_dir* is ``None``) for CLI consumption.

    Parameters
    ----------
    out_dir:
        Output directory for the rendered HTML and assets.
    recommendations:
        List of recommendation dicts (from ``recommendations.py``).  When
        ``None`` or empty, a placeholder message is shown.
    reports_dir:
        Reports root directory for writing ``fixes/`` subdirectories.
        When ``None``, *out_dir* is used as the reports root (useful for
        tests where both paths are the same temporary directory).
    """
    env = _make_env()
    tpl = env.get_template("recommendations.html.j2")
    out_dir.mkdir(parents=True, exist_ok=True)
    recs = recommendations or []
    groups: dict[str, list[dict[str, Any]]] = {
        state: [] for state in ("open", "in_progress", "fixed", "dismissed")
    }
    severity = {"high": 0, "medium": 1, "low": 2}
    for rec in sorted(recs, key=lambda r: severity.get(r.get("severity", ""), 3)):
        groups.setdefault(rec.get("status", "open"), []).append(rec)
    html = tpl.render(
        active_page="recommendations",
        base_path="",
        total=len(recs),
        groups=groups,
        sections_by_tags=_recommendation_sections,
        shell_quote=shlex.quote,
    )
    out_path = out_dir / "recommendations.html"
    _write_public_text(out_path, html)
    _copy_assets(out_dir)

    # Write .fix-prompt.json files for open/in_progress recommendations
    # so the CLI ``helm-testgrid-matrix fix <rec-id>`` can consume them.
    _write_fix_prompt_files(reports_dir or out_dir, recs)

    return out_path


def _dashboard_version_rows(
    merged_config: dict[str, Any] | None,
    project_overrides: dict[str, Any] | None,
    project_dir: Path | None,
) -> dict[str, list[VersionRow]]:
    """Read the installer pins separately from the five editable sections."""
    if project_overrides is None and project_dir is not None:
        project_overrides = load_project_overrides(project_dir)
    if merged_config is None:
        merged_config = merge_configs(load_engine_defaults(), project_overrides)
        # The cluster installer reads cni directly. Keep strict validation for
        # every other key, including unknown sections and misspelled overrides.
        validate_config({k: v for k, v in merged_config.items() if k != "cni"})

    rows = build_version_rows(merged_config, project_overrides)
    pins = merged_config.get("cni", {})
    if not isinstance(pins, dict):
        raise ValueError("Expected CNI settings to be a mapping")
    for name, pin in pins.items():
        if (
            not isinstance(name, str)
            or not isinstance(pin, dict)
            or not isinstance(pin.get("version"), str)
        ):
            raise ValueError("Expected a CNI provider with a version string")
        overridden = name in (project_overrides or {}).get("cni", {})
        source = "project-override" if overridden else "engine-default"
        rows.setdefault("cni", []).append(VersionRow("cni", name, pin["version"], source))
    return {key: values for key, values in rows.items() if values}


def render_versions(
    out_dir: Path,
    merged_config: dict[str, Any] | None = None,
    project_overrides: dict[str, Any] | None = None,
    project_dir: Path | None = None,
) -> Path:
    """Render the versions dashboard page as ``versions.html``.

    Displays the merged version config in tables per section, including
    any read-only CNI pins. Each row shows the component
    name, version, and source (engine-default vs project-override).
    Project overrides are rendered with a visually distinct CSS class.

    Parameters
    ----------
    out_dir:
        Output directory for the rendered HTML and assets.
    merged_config:
        The fully merged version config dict. When ``None``, load the engine
        defaults and apply the project's overrides.
    project_overrides:
        The raw project overrides dict (used for source labeling).  When
        ``None`` and *project_dir* is provided, overrides are loaded from
        ``<project_dir>/chart-test/versions.yaml``.
    project_dir:
        Root directory of the project (for loading overrides when
        *project_overrides* is not provided directly).
    """
    version_rows: dict[str, list[VersionRow]] = {}
    error = None
    try:
        version_rows = _dashboard_version_rows(merged_config, project_overrides, project_dir)
    except OSError:
        error = "The build could not read the version configuration."
    except (yaml.YAMLError, UnicodeError):
        error = "The build found invalid YAML in the version configuration."
    except (jsonschema.ValidationError, ValueError):
        error = "The build found invalid version settings."
    if error:
        # Parser messages can contain local paths or fragments of private YAML.
        logging.getLogger(__name__).warning("Versions unavailable. %s", error)

    env = _make_env()
    tpl = env.get_template("versions.html.j2")
    out_dir.mkdir(parents=True, exist_ok=True)
    html = tpl.render(
        active_page="versions",
        base_path="",
        version_rows=version_rows,
        version_error=error,
        has_project_overrides=any(
            row.source == "project-override" for rows in version_rows.values() for row in rows
        ),
    )
    out_path = out_dir / "versions.html"
    _write_public_text(out_path, html)
    _copy_assets(out_dir)
    return out_path


def render_profile(out_dir: Path, profiles_dir: Path | None = None) -> Path:
    """Render ``profile.html``: the preset and addon picker.

    The page embeds the manifests that ``cts_validate_profile`` reads, so its
    lists and conflict rules come from the same files as the CLI.
    """
    manifest: dict[str, Any] | None = None
    error = None
    try:
        loaded = load_profile_manifest(profiles_dir)
        if not loaded["presets"]:
            raise ValueError("no presets")
        manifest = loaded
    except OSError:
        error = "The build could not read the profile manifests."
    except (yaml.YAMLError, UnicodeError):
        error = "The build found invalid YAML in the profile manifests."
    except ValueError:
        error = "The build found invalid profile manifests."
    if error:
        logging.getLogger(__name__).warning("Run profile unavailable. %s", error)

    default_preset = next(iter(manifest["presets"])) if manifest else ""
    out_dir.mkdir(parents=True, exist_ok=True)
    html = (
        _make_env()
        .get_template("profile.html.j2")
        .render(
            active_page="profile",
            base_path="",
            manifest=manifest,
            error=error,
            default_preset=default_preset,
            default_members=manifest["presets"][default_preset] if manifest else [],
        )
    )
    out_path = out_dir / "profile.html"
    _write_public_text(out_path, html)
    if manifest:
        shutil.copy(Path(__file__).parent / "templates" / "profile-picker.js", out_dir)
    _copy_assets(out_dir)
    return out_path


# ---------------------------------------------------------------------------
# Support matrix (f12-5, VAL-CAT-008..011)
# ---------------------------------------------------------------------------

AUTHORED_ONLY_TIERS: frozenset[str] = frozenset({"authored-only"})
"""Tier values that indicate a scenario was authored but not run locally."""


@dataclass
class SupportMatrixEntry:
    """A single scenario row in the support-matrix view.

    Derived from the catalog and cross-referenced with run results.
    """

    scenario_id: str
    name: str
    category: str
    integration_key: str
    tier: str | None
    status: str
    scenario_href: str | None
    """Relative href to the scenario YAML in the dist tree, or None."""
    overrides_href: str | None
    """Relative href to the applied-overrides YAML in the dist tree, or None."""
    is_authored_only: bool
    """True when tier is authored-only or provider is a cloud platform."""

    @property
    def display_status(self) -> str:
        """Status to display in the matrix cell.

        Authored-only entries always display ``AUTHORED`` regardless of
        any stored status, per VAL-CAT-010.
        """
        if self.is_authored_only:
            return "AUTHORED"
        return self.status


def _resolve_scenario_status(
    scenario_id: str,
    runs: list[Run],
) -> str:
    """Find the latest run status for *scenario_id* across all runs.

    Returns ``"UNTESTED"`` when no run contains the scenario.
    """
    return latest_scenario_statuses(runs).get(scenario_id, "UNTESTED")


def _copy_catalog_scenario_yaml(
    scenarios_dir: Path,
    catalog_entry: dict[str, Any],
    catalog_dist_dir: Path,
) -> str:
    """Copy a scenario YAML from the scenarios tree into dist/catalog/.

    Returns the relative href (from the support-matrix page) to the
    copied file, e.g. ``catalog/certificates/cert-manager-self-signed.yaml``.
    """
    rel_path: str = str(catalog_entry["path"])
    src = scenarios_dir / rel_path
    if not src.is_file():
        return rel_path  # Graceful: href points at would-be location

    dst = catalog_dist_dir / rel_path
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(str(src), str(dst))
    return f"catalog/{rel_path}"


def _copy_catalog_overrides(
    reports_dir: Path | None,
    catalog_entry: dict[str, Any],
    catalog_dist_dir: Path,
) -> str | None:
    """Copy applied-overrides from the reports tree into dist/catalog/.

    Returns the relative href (from the support-matrix page) to the
    copied file, e.g. ``catalog/overrides/<scenario-id>.yaml``,
    or ``None`` when no overrides are available.
    """
    overrides_ref = catalog_entry.get("overrides")
    if overrides_ref is None or overrides_ref == NOT_YET_RUN or reports_dir is None:
        return None

    src = reports_dir / overrides_ref
    if not src.is_file():
        return None

    scenario_id = catalog_entry["id"]
    dst = catalog_dist_dir / "overrides" / f"{scenario_id}.yaml"
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(str(src), str(dst))
    return f"catalog/overrides/{scenario_id}.yaml"


def build_support_matrix(
    scenarios_dir: Path,
    reports_dir: Path | None,
    runs: list[Run],
    catalog_dist_dir: Path,
) -> dict[str, list[SupportMatrixEntry]]:
    """Build the support-matrix data structure from the catalog + runs.

    Copies scenario YAMLs and overrides into *catalog_dist_dir* so
    they can be served over HTTP.  Returns a mapping of
    ``category → [SupportMatrixEntry, ...]``, sorted lexicographically
    at every level.

    Authored-only entries (tier=authored-only or cloud provider) are
    marked ``is_authored_only=True`` so the template can display them
    with the AUTHORED badge and exclude them from run counts.
    """
    catalog_dist_dir.mkdir(parents=True, exist_ok=True)
    catalog = generate_catalog(scenarios_dir, reports_dir=reports_dir)
    latest = latest_scenario_statuses(runs)

    matrix: dict[str, list[SupportMatrixEntry]] = {}
    for category, integrations in catalog.items():
        entries: list[SupportMatrixEntry] = []
        for integration_key, scenario_entries in integrations.items():
            for entry in scenario_entries:
                scenario_id = entry["id"]
                tier = entry.get("tier")

                # Determine if this is an authored-only entry.
                # Tier takes priority; also check cluster provider for
                # backward-compat scenarios without the tier field.
                is_authored = tier in AUTHORED_ONLY_TIERS
                # If tier is not set, check if the scenario YAML itself
                # declares a cloud provider.
                if not is_authored:
                    scenario_src = scenarios_dir / entry["path"]
                    scenario_doc = _load_scenario_yaml(scenario_src)
                    if scenario_doc is not None:
                        provider = ""
                        cluster = scenario_doc.get("cluster")
                        if isinstance(cluster, dict):
                            provider = cluster.get("provider", "")
                        if provider in CLOUD_PROVIDERS:
                            is_authored = True

                # Resolve status from latest run.
                raw_status = latest.get(scenario_id, "UNTESTED")
                status = "AUTHORED" if is_authored else raw_status

                # Copy scenario YAML and overrides into dist tree.
                scenario_href = _copy_catalog_scenario_yaml(scenarios_dir, entry, catalog_dist_dir)
                overrides_href = _copy_catalog_overrides(reports_dir, entry, catalog_dist_dir)

                entries.append(
                    SupportMatrixEntry(
                        scenario_id=scenario_id,
                        name=entry.get("name", ""),
                        category=category,
                        integration_key=integration_key,
                        tier=tier,
                        status=status,
                        scenario_href=scenario_href,
                        overrides_href=overrides_href,
                        is_authored_only=is_authored,
                    )
                )
        # Sort entries lexicographically for determinism.
        entries.sort(key=lambda e: (e.integration_key, e.scenario_id))
        matrix[category] = entries

    # Sort categories lexicographically.
    return dict(sorted(matrix.items()))


def _load_scenario_yaml(path: Path) -> dict[str, Any] | None:
    """Load a scenario YAML, returning None on parse errors."""
    import yaml

    try:
        with path.open(encoding="utf-8") as f:
            doc = yaml.safe_load(f)
        if isinstance(doc, dict):
            return doc
    except (yaml.YAMLError, OSError):
        pass
    return None


def support_matrix_run_counts(
    entries: list[SupportMatrixEntry],
) -> dict[str, int]:
    """Compute run/pass/fail counts EXCLUDING authored-only entries.

    Per VAL-CAT-010, authored-only scenarios must not inflate the
    run/pass/fail tallies.
    """
    counts: dict[str, int] = {"run": 0, "PASS": 0, "FAIL": 0}
    for e in entries:
        if e.display_status == "AUTHORED":
            continue
        if e.status not in ("UNTESTED", "NOT RUN"):
            counts["run"] += 1
        if e.status in STATUS_RANK:
            counts[e.status] = counts.get(e.status, 0) + 1
    return counts


@dataclass(frozen=True)
class Coverage:
    supported: int
    declared: int

    @property
    def label(self) -> str:
        if not self.declared:
            return "n/a"
        return f"{self.supported}/{self.declared} ({self.supported / self.declared:.0%})"


@dataclass(frozen=True)
class VersionCoverage:
    label: str
    run_count: int
    coverage: Coverage


UNKNOWN_K8S = "unknown"


def k8s_label(run: Run) -> str:
    """The run's Kubernetes version as `vX.Y.Z`; `unknown` when run-meta has none.

    A run that spans several versions keeps its comma-joined text as one label.
    """
    version = run.k8s_version.strip()
    if not version:
        return UNKNOWN_K8S
    return f"v{version}" if version[0].isdigit() else version


def capability_coverage(entries: list[SupportMatrixEntry], statuses: Mapping[str, str]) -> Coverage:
    """Count supported capabilities over declared ones.

    A capability is a catalog ``category/integration`` pair. Every catalog
    entry declares it, including authored-only ones, which never count as
    verified. It is supported when its latest scenario results hold a PASS and
    no FAIL or PARTIAL. SKIP, UNTESTED, INCONCLUSIVE, INTERRUPTED, UNKNOWN and
    any other status are declared but not supported, and do not cancel a PASS.
    A capability that was judged IMPOSSIBLE at authoring has no scenario, so
    it is not declared. Scenario ``unsupported_intents`` do not change a verdict.
    """
    verdicts: dict[tuple[str, str], set[str]] = {}
    for e in entries:
        status = "AUTHORED" if e.is_authored_only else statuses.get(e.scenario_id, "UNTESTED")
        verdicts.setdefault((e.category, e.integration_key), set()).add(status)
    supported = sum("PASS" in v and not v & {"FAIL", "PARTIAL"} for v in verdicts.values())
    return Coverage(supported, len(verdicts))


@dataclass
class MatrixView:
    """The same latest verdicts and catalog denominator for Home and Matrix."""

    rows: list[tuple[SupportMatrixEntry, str]]
    statuses: Counter[str]
    run_count: int
    coverage: Coverage = Coverage(0, 0)
    by_version: list[VersionCoverage] = field(default_factory=list)

    @property
    def pass_rate_pct(self) -> float:
        return round(self.statuses["PASS"] / len(self.rows) * 100, 1) if self.rows else 0.0


def matrix_view(matrix: dict[str, list[SupportMatrixEntry]], runs: list[Run]) -> MatrixView:
    entries = [entry for group in matrix.values() for entry in group]
    reported = {scenario.id for run in runs for scenario in run.scenarios}
    by_label: dict[str, list[Run]] = {}
    for run in runs:
        by_label.setdefault(k8s_label(run), []).append(run)

    # Digit runs are capped so a huge number in run-meta cannot overflow int() and crash the build.
    def newest_first_key(v: str) -> tuple[bool, bool, list[int], str]:
        digits = re.findall(r"\d{1,9}", v)
        return (v == UNKNOWN_K8S, not digits, [-int(n) for n in digits], v)

    newest_first = sorted(by_label, key=newest_first_key)
    rows = [
        (
            entry,
            "NOT RUN"
            if entry.display_status == "UNTESTED" and entry.scenario_id not in reported
            else entry.display_status,
        )
        for entry in entries
    ]
    return MatrixView(
        rows,
        Counter(status for _, status in rows),
        support_matrix_run_counts(entries)["run"],
        capability_coverage(entries, latest_scenario_statuses(runs)),
        [
            VersionCoverage(
                label,
                len(by_label[label]),
                capability_coverage(entries, latest_scenario_statuses(by_label[label])),
            )
            for label in newest_first
        ],
    )


def render_support_matrix(
    scenarios_dir: Path,
    reports_dir: Path | None,
    runs: list[Run],
    out_dir: Path,
) -> Path:
    """Build and render a standalone support matrix."""
    matrix = build_support_matrix(scenarios_dir, reports_dir, runs, out_dir / "catalog")
    return render_matrix_page(matrix_view(matrix, runs), runs, out_dir)


def render_matrix_page(matrix: MatrixView | None, runs: list[Run], out_dir: Path) -> Path:
    """Render the shared catalog view. None means the directory was unavailable."""
    # Bound the width of the comparison, never the search for the latest result.
    ordered = sorted(runs, key=run_order, reverse=True)
    latest_failures = {
        sid: run_id for sid, run_id, linked in _catalog_failures(matrix, ordered, out_dir) if linked
    }
    history = []
    recent_failures: dict[str, int] = {}
    for index, run in enumerate(ordered[:5]):
        stamp, run_id = run_order(run)
        results = {s.id: s.status for s in run.scenarios}
        for sid, status in results.items():
            if status == "FAIL":
                recent_failures.setdefault(sid, index)
        history.append(
            {
                "id": run_id,
                "k8s": k8s_label(run),
                "time": stamp,
                "results": results,
                "linked": (out_dir / run_id / "index.html").is_file(),
            }
        )

    groups: dict[str, list[tuple[SupportMatrixEntry, str]]] = {
        "current": [],
        "historical": [],
        "other": [],
    }
    for row in matrix.rows if matrix else []:
        entry, status = row
        if status == "FAIL":
            groups["current"].append(row)
        elif not entry.is_authored_only and entry.scenario_id in recent_failures:
            groups["historical"].append(row)
        else:
            groups["other"].append(row)
    # Keep catalog order for ties within the same run.
    groups["historical"].sort(key=lambda row: recent_failures[row[0].scenario_id])

    env = _make_env()
    tpl = env.get_template("support_matrix.html.j2")
    html = tpl.render(
        matrix=matrix,
        groups=groups,
        history=history,
        legend_statuses=tuple(STATUS_CSS),
        latest_failures=latest_failures,
        run_count=len(runs),
        tiers=sorted({entry.tier for entry, _ in matrix.rows if entry.tier}) if matrix else [],
        active_page="matrix",
        base_path="",
    )
    out_path = out_dir / "support-matrix.html"
    _write_public_text(out_path, html)
    _copy_assets(out_dir)
    return out_path


def _run_to_json(run: Run) -> str:
    data = dataclasses.asdict(run)
    if not run.cluster_profile:
        # Runs without a profile keep the run.json they always had.
        del data["cluster_profile"], data["enabled_addons"]
    return json.dumps(data, indent=2, default=str)


# -----------------------------------------------------------------------------
# Getting Started page (f-gs-1, VAL-GS-001..008)
# -----------------------------------------------------------------------------


@dataclass
class PrereqStatus:
    """Status of a prerequisite tool.

    Represents whether a required tool is installed and provides
    an optional install hint for missing tools.
    """

    name: str
    """Tool name (e.g., 'kind', 'kubectl')."""

    installed: bool
    """True if the tool is available in PATH."""

    install_hint: str = ""
    """Optional installation command or hint for missing tools."""

    display_name: str = ""
    """Display label for the tool (e.g., 'Kubernetes (kind/k3d)').

    When empty, the raw name is used.
    """


# Install hints for missing tools
INSTALL_HINTS: dict[str, str] = {
    "kind": "brew install kind",
    "k3d": "brew install k3d",
    "kubectl": "brew install kubectl",
    "helm": "brew install helm",
    "yq": "brew install yq",
    "jq": "brew install jq",
    "uv": "curl -LsSf https://astral.sh/uv/install.sh | sh",
}

# Required tools for getting started
REQUIRED_TOOLS = ["kind", "k3d", "kubectl", "helm", "yq", "jq", "uv"]

# Display names for prerequisite tools (for combined/grouped labels)
TOOL_DISPLAY_NAMES: dict[str, str] = {
    "kind": "Kubernetes (kind/k3d)",
    "k3d": "Kubernetes (kind/k3d)",
    "kubectl": "kubectl",
    "helm": "helm",
    "yq": "yq",
    "jq": "jq",
    "uv": "uv",
}


def detect_prerequisites(
    tools: list[str] | None = None,
) -> dict[str, bool]:
    """Detect which prerequisite tools are installed.

    Uses shutil.which() to check if each tool is available in PATH.

    Parameters
    ----------
    tools:
        List of tool names to check. When None, uses REQUIRED_TOOLS.

    Returns
    -------
    dict mapping tool name -> bool (True if installed).

    Examples
    --------
    >>> prereqs = detect_prerequisites()
    >>> prereqs["kind"]
    True  # if kind is installed
    """
    import shutil

    tools = tools or REQUIRED_TOOLS
    return {tool: shutil.which(tool) is not None for tool in tools}


def check_cluster_status() -> bool:
    """Check if a helm-testgrid-matrix kind cluster is running.

    Runs ``kind get clusters`` and checks if any helm-testgrid-matrix-*
    cluster is present.

    Returns
    -------
    True if a helm-testgrid-matrix cluster is running, False otherwise.

    Examples
    --------
    >>> is_running = check_cluster_status()
    >>> is_running
    True  # if helm-testgrid-matrix-test cluster exists
    """
    import subprocess

    try:
        result = subprocess.run(
            ["kind", "get", "clusters"],
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            return False
        clusters = result.stdout.strip()
        if not clusters:
            return False
        # Check for helm-testgrid-matrix-* cluster names
        return any(
            line.strip().startswith("helm-testgrid-matrix-") for line in clusters.split("\n")
        )
    except (FileNotFoundError, subprocess.SubprocessError, OSError):
        return False


def render_getting_started(
    prereqs: dict[str, bool],
    cluster_running: bool,
    hints: dict[str, str] | None = None,
    out_dir: Path | None = None,
) -> Path:
    """Render the Getting Started page as ``getting-started.html``.

    Produces a page with:
    - Prerequisites section with tool detection results (checkmarks/X)
    - Cluster status section (running/not running)
    - 6-step numbered workflow with copy-able commands
    - Links to runs.html (Step 4) and recommendations.html (Step 5)

    Parameters
    ----------
    prereqs:
        Dict mapping tool name -> bool indicating installation status.
    cluster_running:
        True if a kind cluster is currently running.
    hints:
        Optional dict mapping tool name -> install hint string.
        When None, uses default INSTALL_HINTS.
    out_dir:
        Output directory for the rendered HTML. When None, uses
        the default dist directory.

    Returns
    -------
    Path to the written ``getting-started.html``.
    """
    env = _make_env()
    tpl = env.get_template("getting-started.html.j2")

    if out_dir is None:
        # Default to engine/testgrid/dist relative to this file
        out_dir = Path(__file__).resolve().parents[4] / "engine" / "testgrid" / "dist"

    out_dir.mkdir(parents=True, exist_ok=True)

    # Keep both provider checks, but show them under one Kubernetes requirement.
    hints = hints or INSTALL_HINTS
    groups: dict[str, list[PrereqStatus]] = {}
    for tool in REQUIRED_TOOLS:
        label = TOOL_DISPLAY_NAMES.get(tool, tool)
        groups.setdefault(label, []).append(
            PrereqStatus(
                name=tool,
                installed=prereqs.get(tool, False),
                install_hint=hints.get(tool, ""),
                display_name=label,
            )
        )

    html = tpl.render(
        prereq_groups=groups,
        cluster_running=cluster_running,
        active_page="getting-started",
        base_path="",
    )
    out_path = out_dir / "getting-started.html"
    _write_public_text(out_path, html)
    _copy_assets(out_dir)
    return out_path
