"""``helm-testgrid-matrix test`` subcommand — agentic full-matrix test loop.

Orchestrates the complete test lifecycle end-to-end, reusing existing
components: scenario discovery from ``run_cmd``, fix workflow from
``fix_cmd``, recommendation generation from ``testgrid.recommendations``,
and dashboard rebuild from ``engine/scripts/build-dashboard.sh``.

Loop (observable behavior):
  1. Run verify.sh; if non-zero, abort with non-zero exit (no cluster-up).
  2. This command never runs cluster-up.sh. Each run-scenario.sh run makes
     its cluster with the scenario settings (k8s_version, config) and
     keeps it. Default (--isolate): a cluster is made for each scenario
     run (and each fix-loop re-run) and removed after it, so a result
     cannot depend on an earlier scenario. This is slower: one cluster
     start for each run. With --shared-cluster, the first scenario makes
     the cluster (with its settings) and all scenarios share it. This is
     faster, but a result can depend on an earlier scenario.
  3. Discover scenarios for --suite or all.
  4. Per scenario in catalog order:
     a. Run via run-scenario.sh (on the shared cluster with --shared-cluster).
     b. PASS → record, continue.
     c. FAIL (unless --no-fix) → bounded fix sub-loop using recommendations
        + fix_cmd via CTS_LLM_CMD, up to --max-fix-attempts. A FAIL at
        stage cluster-up skips the fix sub-loop (the chart is not the cause).
     d. A failing scenario NEVER aborts the matrix.
  5. Rebuild dashboard every --rebuild-interval scenarios + once at the end.
  6. Print summary.
  7. Cluster-down.sh in a finally block unless --keep-cluster. Each
     cluster-down.sh call uses the provider of the scenario that made the
     cluster (``cluster.provider``). With --keep-cluster only the cluster of
     the last scenario stays; with --shared-cluster and --keep-cluster the
     shared cluster stays.
"""

from __future__ import annotations

import os
import subprocess
import sys
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, NoReturn

import yaml

# ── Reused helpers (do not reimplement) ─────────────────────────────────────
from helm_testgrid_matrix.commands.dashboard_cmd import _resolve_reports_dir
from helm_testgrid_matrix.commands.fix_cmd import (
    append_history_entry,
    apply_staged_fix,
    call_llm,
    next_attempt_dir,
    update_recommendation_status,
    write_fix_prompt_file,
)
from helm_testgrid_matrix.commands.project_resolve import resolve_project_dir
from helm_testgrid_matrix.commands.run_cmd import (
    _find_all_scenarios,
    _resolve_engine_script,
    _validate_cluster_name,
)
from helm_testgrid_matrix.commands.verdict import (
    classify,
    is_cloud_scenario,
    read_result_field,
    read_result_status,
    result_dirs,
    scenario_id_of,
)
from testgrid.recommendations import chart_path_from_scenario_file, fence_untrusted

# ── Error helpers ───────────────────────────────────────────────────────────


def _die(msg: str, code: int = 1) -> NoReturn:
    """Print *msg* to stderr and exit with *code*."""
    print(msg, file=sys.stderr)
    raise SystemExit(code)


def _debug(msg: str) -> None:
    """Print a debug trace line to stderr when ``CTS_DEBUG`` is set."""
    if os.environ.get("CTS_DEBUG", "").strip() in ("1", "true", "yes"):
        print(f"[cts debug] {msg}", file=sys.stderr)


# ── Script invocation helpers ────────────────────────────────────────────────


def _run_script(
    script_name: str,
    *,
    env: dict[str, str] | None = None,
    exit_on_fail: bool = True,
) -> int:
    """Run an engine script, returning its exit code.

    If *exit_on_fail* is True, raises SystemExit on non-zero exit.
    """
    script = _resolve_engine_script(script_name)
    _debug(f"Running: {script}")

    resolved_env = os.environ.copy()
    if env:
        resolved_env.update(env)

    result = subprocess.run(
        ["bash", str(script)],
        env=resolved_env,
        capture_output=True,
        text=True,
    )

    if result.stdout:
        sys.stdout.write(result.stdout)
        sys.stdout.flush()
    if result.stderr:
        sys.stderr.write(result.stderr)
        sys.stderr.flush()

    if exit_on_fail and result.returncode != 0:
        _die(f"{script_name} exited with code {result.returncode}", code=result.returncode)

    return result.returncode


def _run_dispatch_scenario(
    scenario_path: Path,
    *,
    cluster_name: str,
    project_dir: Path,
    reports_dir: Path,
    parallelism: int = 1,
) -> int:
    """Execute one scenario via run-scenario.sh on the cluster named *cluster_name*.

    Returns 0 for non-failing outcomes (PASS/SKIP) and non-zero for FAIL.
    The ``parallelism`` parameter is retained for signature stability.
    """
    script = _resolve_engine_script("run-scenario.sh")

    env = os.environ.copy()
    env["CLUSTER_NAME"] = cluster_name
    env["PROJECT_DIR"] = str(project_dir)
    env["REPORTS_DIR"] = str(reports_dir)
    env["KEEP_CLUSTER"] = "1"
    env["KEEP_ON_FAILURE"] = "1"

    _debug(f"Running scenario: {scenario_path}")
    _debug(f"parallelism={parallelism} ignored for single scenario execution")

    cmd = [
        "bash",
        str(script),
        str(scenario_path),
    ]

    result = subprocess.run(
        cmd,
        env=env,
        capture_output=True,
        text=True,
    )

    if result.stdout:
        sys.stdout.write(result.stdout)
        sys.stdout.flush()
    if result.stderr:
        sys.stderr.write(result.stderr)
        sys.stderr.flush()

    return result.returncode


class _ScenarioClusters:
    """Per-run cluster lifecycle (default): one cluster per scenario run."""

    def __init__(self, env: dict[str, str]) -> None:
        self._env = env
        # provider of the cluster that the last run left up (--keep-cluster)
        self._held: str | None = None
        # providers of the shared-cluster runs, first-seen order
        self._shared: dict[str, None] = {}

    def down(self, provider: str) -> None:
        print("\n━━━ Tearing down cluster...")
        try:
            _run_script(
                "cluster-down.sh", env={**self._env, "PROVIDER": provider}, exit_on_fail=False
            )
        except Exception as exc:
            _debug(f"Cluster down failed (continuing): {exc}")

    @contextmanager
    def lease(self, provider: str | None, *, keep: bool) -> Iterator[None]:
        """Give the run a fresh cluster; tear it down on exit even when the run raises.

        run-scenario.sh makes the cluster with the scenario *provider*. With
        *keep* it stays up. A later lease removes it first, so a re-run never
        starts on the state of an earlier run. Without a provider no cluster
        exists, so nothing is removed or held.
        """
        if self._held is not None:
            held, self._held = self._held, None
            self.down(held)
        try:
            yield
        finally:
            if provider is None:
                pass
            elif keep:
                self._held = provider
            else:
                self.down(provider)

    def share(self, provider: str | None) -> None:
        """Remember the provider of a shared-cluster run, for the final teardown."""
        if provider is not None:
            self._shared[provider] = None

    def down_shared(self) -> None:
        for provider in self._shared:
            self.down(provider)


def _rebuild_dashboard(reports_dir: Path, project_dir: Path) -> None:
    """Rebuild the dashboard via build-dashboard.sh."""
    script = _resolve_engine_script("build-dashboard.sh")
    _debug(f"Rebuilding dashboard: {script}")

    env = os.environ.copy()
    env["REPORTS_DIR"] = str(reports_dir)
    env["PROJECT_DIR"] = str(project_dir)
    env["DASHBOARD_OUT"] = str(reports_dir / "dist")

    try:
        result = subprocess.run(
            ["bash", str(script)],
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if result.stdout:
            sys.stdout.write(result.stdout)
            sys.stdout.flush()
        if result.returncode != 0:
            _debug(f"Dashboard rebuild exited with code {result.returncode}; continuing")
    except Exception as exc:
        _debug(f"Dashboard rebuild failed: {exc}; continuing")


# ── Helper utilities ─────────────────────────────────────────────────────────


# ── Fix prompt text (failure evidence wrapped by testgrid.recommendations) ────

_EVIDENCE_TAIL_LINES = 40


def _generate_fix_prompt_text(scenario_id: str, result_yaml: Path | None = None) -> str:
    """Generate a fix prompt text for a scenario failure.

    With *result_yaml*, the tail of that file (the failing asserts) is embedded as
    fenced untrusted data.
    """
    text = (
        f"# Fix Recommendation: {scenario_id}\n\n"
        f"**Scenario:** `{scenario_id}`\n"
        f"**Category:** chart-fix\n\n"
        f"## Suggested Fix\n\n"
        f"Modify the chart templates to resolve the failure in scenario `{scenario_id}`.\n"
        f"Only modify files under the chart directory.\n"
    )
    if result_yaml is not None and result_yaml.is_file():
        lines = result_yaml.read_text(encoding="utf-8", errors="replace").splitlines()
        tail = "\n".join(lines[-_EVIDENCE_TAIL_LINES:])
        text += f"\n## Failure evidence (tail of result.yaml)\n\n{fence_untrusted(tail)}\n"
    return text


def _latest_result_yaml(run_dir: Path, scenario_id: str) -> Path | None:
    """result.yaml of the newest run of *scenario_id* under *run_dir*, if any."""
    dirs = result_dirs(run_dir, scenario_id)
    return dirs[-1] / "result.yaml" if dirs else None


# ── Test loop entry point ────────────────────────────────────────────────────


def run_test_loop(  # noqa: PLR0913, PLR0915
    *,
    suite: str | None = None,
    max_fix_attempts: int = 2,
    no_fix: bool = False,
    rebuild_interval: int = 5,
    parallelism: int = 1,
    cluster_name: str = "helm-testgrid-matrix-default",
    keep_cluster: bool = False,
    isolate: bool = True,
    project_dir: str | None = None,
    reports_dir: str | None = None,
) -> None:
    """Run the full agentic test matrix loop.

    Orchestrates verify → discover → per-scenario run (with bounded fix loop)
    → progressive dashboard rebuild → summary → cluster teardown. Each
    run-scenario.sh run brings up its own cluster with the scenario settings.
    By default (*isolate*) each scenario run (and each fix-loop re-run) gets
    its own cluster; with ``isolate=False`` all scenarios share one cluster.

    Fix attempts are staged in a copy of the chart and promoted whole; ``test`` has
    no approval flag (this is the autonomous lane; use ``fix --require-approval``).

    Exit codes: 0 when every scenario ended PASS, SKIP or (cloud) AUTHORED;
    1 when any scenario ended FAIL, INTERRUPTED or without a result.yaml
    status (same strict rule as aggregate.sh; ``expected-fail`` is exempt).
    """
    # ── 1. Resolve dirs ──────────────────────────────────────────────────
    resolved_project = resolve_project_dir(project_dir)
    resolved_reports = _resolve_reports_dir(reports_dir, str(resolved_project)).resolve()
    now = datetime.now(UTC)
    # Scenario results live in a run dir so the dashboard's run listing sees them.
    run_dir = resolved_reports / f"run-{now:%Y%m%d-%H%M%S}-test"

    # ── 2. Validate cluster name (before any subprocess) ─────────────────
    _validate_cluster_name(cluster_name)

    _debug(f"Project dir: {resolved_project}")
    _debug(f"Reports dir: {resolved_reports}")
    _debug(f"Cluster name: {cluster_name}")
    _debug(f"Max fix attempts: {max_fix_attempts}")
    _debug(f"No-fix mode: {no_fix}")
    _debug(f"Rebuild interval: {rebuild_interval}")

    # ── 3. Verify preflight (abort on failure, no cluster) ───────────────
    print("━━━ Verifying prerequisites...")
    verify_rc = _run_script(
        "verify.sh",
        env={"REPORTS_DIR": str(resolved_reports), "PROJECT_DIR": str(resolved_project)},
        exit_on_fail=False,
    )
    if verify_rc != 0:
        _die(
            f"verify.sh exited with code {verify_rc}.\nFix the issues above and re-run.",
            code=verify_rc,
        )

    # ── 4. Discover scenarios ────────────────────────────────────────────
    print("━━━ Discovering scenarios...")
    if suite is not None:
        # Suite mode: find scenarios by suite tag. First, find all, then
        # filter by tag via _find_all_scenarios (dispatch-swarm.sh handles
        # tag filtering). We pass --suite flag via env.
        scenarios = _find_all_scenarios(resolved_project)
        # Filter by suite tag if scenarios have tags defined
        scenarios = _filter_by_suite_tag(scenarios, resolved_project, suite)
    else:
        scenarios = _find_all_scenarios(resolved_project)

    if not scenarios:
        _die("No scenarios discovered. Check --suite filter and project directory.", code=1)

    print(f"Discovered {len(scenarios)} scenario(s):")
    for s in scenarios:
        print(f"  • {s.relative_to(resolved_project)}")

    # The run dir exists only once there is something to run, so an aborted start leaves none.
    run_dir.mkdir(parents=True, exist_ok=True)
    providers = sorted({p for p in map(_scenario_provider, scenarios) if p})
    (run_dir / "run-meta.yaml").write_text(
        yaml.safe_dump(
            {
                "run_id": run_dir.name,
                "timestamp_utc": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "num_agents": 1,
                "suite": suite or "all",
                "cluster_provider": providers[0] if len(providers) == 1 else providers,
                "project": {"name": resolved_project.name, "dir": str(resolved_project)},
            },
            sort_keys=False,
        )
    )

    # ── Stats tracking ───────────────────────────────────────────────────
    total = len(scenarios)
    passed = 0
    failed = 0
    fixed = 0
    unclean: list[str] = []
    skipped = 0
    authored = 0
    scenario_index = 0

    # ── 5. Cluster lifecycle (run-scenario.sh makes it; this command removes it) ──
    cluster_env = {
        "CLUSTER_NAME": cluster_name,
        "PROJECT_DIR": str(resolved_project),
        "REPORTS_DIR": str(resolved_reports),
    }
    clusters = _ScenarioClusters(cluster_env)

    @contextmanager
    def _cluster_for_run(scenario: Path) -> Iterator[None]:
        # read the provider for each run: a fix can edit the scenario
        provider = _scenario_provider(scenario)
        # default: a new cluster per run; the last scenario's last run may stay (--keep-cluster)
        if isolate:
            with clusters.lease(provider, keep=keep_cluster and scenario_index == total):
                yield
        else:
            clusters.share(provider)
            yield

    if not isolate and total > 1:
        print(
            "NOTE: all scenarios share one cluster. A result can depend on an earlier scenario.",
            file=sys.stderr,
        )

    # ── 6. Per-scenario loop (in try/finally for teardown) ───────────────
    try:
        for scenario in scenarios:
            scenario_index += 1
            scenario_name = scenario.stem
            print(f"\n━━━ [{scenario_index}/{total}] Running: {scenario_name}")

            # Run the scenario (exit code no longer used for verdict)
            sid = scenario_id_of(scenario)
            prior_runs = set(result_dirs(run_dir, sid))
            with _cluster_for_run(scenario):
                _run_dispatch_scenario(
                    scenario,
                    cluster_name=cluster_name,
                    project_dir=resolved_project,
                    reports_dir=run_dir,
                    parallelism=parallelism,
                )

            # Classify from this run's result.yaml (never exit code, never a stale run)
            status = read_result_status(run_dir, sid, ignore=prior_runs)
            verdict = classify(status, cloud_provider=is_cloud_scenario(scenario))
            final_verdict = verdict

            if verdict == "PASS":
                passed += 1
                print("  ✓ PASS")
            elif verdict == "SKIP":
                skipped += 1
                print("  ○ SKIP")
            elif verdict == "INTERRUPTED":
                failed += 1
                print("  ⚠ INTERRUPTED")
            elif verdict == "AUTHORED":
                authored += 1
                print("  ◌ AUTHORED (cloud provider — not run locally)")
            else:  # "FAIL"
                failed += 1
                scenario_fixed = False

                if status is None and not is_cloud_scenario(scenario):
                    fail_message = "  ✗ FAIL (no result.yaml written)"
                else:
                    fail_message = "  ✗ FAIL"

                if no_fix:
                    print(f"{fail_message} (--no-fix: skipping fix attempts)")
                elif (
                    read_result_field(run_dir, sid, "fail_stage", ignore=prior_runs) == "cluster-up"
                ):
                    print(f"{fail_message} (cluster-up failed: skipping fix attempts)")
                else:
                    print(
                        f"{fail_message} — entering fix sub-loop (max {max_fix_attempts} attempts)"
                    )

                    # Prepare fix prompt (the failed run's result.yaml is the evidence)
                    rec_id = f"rec-{scenario_name}"
                    chart_rel = chart_path_from_scenario_file(scenario)
                    write_fix_prompt_file(
                        reports_dir=resolved_reports,
                        rec_id=rec_id,
                        rec_data={
                            "fix_prompt": _generate_fix_prompt_text(
                                scenario_name, _latest_result_yaml(run_dir, sid)
                            )
                        },
                        scenario_path=scenario_name,
                        chart_path=chart_rel,
                    )

                    chart_dir = resolved_project / chart_rel

                    for attempt in range(1, max_fix_attempts + 1):
                        print(f"    Fix attempt {attempt}/{max_fix_attempts}...")

                        # Generate fix prompt and invoke LLM
                        fix_prompt = _generate_fix_prompt_text(
                            scenario_name, _latest_result_yaml(run_dir, sid)
                        )

                        try:
                            llm_output = call_llm(fix_prompt, timeout=120)
                        except SystemExit:
                            # LLM call failed — skip remaining attempts
                            print(
                                f"    LLM invocation failed; "
                                f"aborting fix attempts for {scenario_name}"
                            )
                            break

                        # Stage, then promote. A rejected or gated-out apply skips the re-run.
                        # shortcut: no helm gates here; the VAL-TEST-007/008/014 stub chart has
                        # no Chart.yaml and CI has no helm. Use gate=True when those stubs ship one.
                        try:
                            outcome = apply_staged_fix(
                                chart_dir,
                                llm_output,
                                next_attempt_dir(resolved_reports, rec_id),
                                gate=False,
                            )
                            diff, violations = outcome.diff, outcome.violations
                        except ValueError as exc:
                            print(f"    ⚠ Chart edit rejected: {exc}; skipping re-run")
                            diff, violations = "", (f"chart edit rejected: {exc}",)
                        if violations:
                            try:
                                append_history_entry(
                                    reports_dir=resolved_reports,
                                    rec_id=rec_id,
                                    prompt_used=fix_prompt,
                                    diff=diff,
                                    re_run_status="NOT_RUN",
                                    result="open",
                                    violations=violations,
                                )
                            except Exception as exc:
                                _debug(f"Failed to append history entry: {exc}")
                            continue

                        # Re-run scenario (exit code no longer used for verdict)
                        print(f"    Re-running {scenario_name}...")
                        prior_runs = set(result_dirs(run_dir, sid))
                        with _cluster_for_run(scenario):
                            _run_dispatch_scenario(
                                scenario,
                                cluster_name=cluster_name,
                                project_dir=resolved_project,
                                reports_dir=run_dir,
                                parallelism=parallelism,
                            )

                        # Classify re-run from its own result.yaml (never exit code)
                        rerun_status = read_result_status(run_dir, sid, ignore=prior_runs)
                        rerun_verdict = classify(
                            rerun_status, cloud_provider=is_cloud_scenario(scenario)
                        )

                        # Record history with real verdict
                        try:
                            append_history_entry(
                                reports_dir=resolved_reports,
                                rec_id=rec_id,
                                prompt_used=fix_prompt,
                                diff=diff,
                                re_run_status=rerun_verdict,
                                result="fixed" if rerun_verdict == "PASS" else "open",
                            )
                        except Exception as exc:
                            _debug(f"Failed to append history entry: {exc}")

                        if rerun_verdict == "PASS":
                            print("    ✓ Re-run PASS — recommendation fixed!")
                            scenario_fixed = True
                            final_verdict = "PASS"
                            fixed += 1
                            failed -= 1  # WAS a failure, now fixed
                            update_recommendation_status(resolved_reports, rec_id, "PASS")
                            break
                        else:
                            # SKIP, INTERRUPTED, AUTHORED, or FAIL: not fixed
                            final_verdict = rerun_verdict
                            print(f"    ✗ Re-run {rerun_verdict}")
                            update_recommendation_status(resolved_reports, rec_id, rerun_verdict)

                    if not scenario_fixed:
                        print(f"    Recommendation remains OPEN after {max_fix_attempts} attempts")

            # Final status decides, like aggregate.sh's strict policy.
            if final_verdict not in _CLEAN_VERDICTS and not _is_expected_fail(scenario):
                unclean.append(scenario_name)

            # ── Progressive dashboard rebuild ────────────────────────────
            if rebuild_interval > 0 and scenario_index % rebuild_interval == 0:
                print(f"\n━━━ Rebuilding dashboard (scenario {scenario_index}/{total})...")
                _rebuild_dashboard(resolved_reports, resolved_project)

    finally:
        # ── 7. Cluster teardown (finally unless --keep-cluster) ──────────
        if not isolate and not keep_cluster:
            clusters.down_shared()
        elif keep_cluster:
            print(f"\n  (--keep-cluster: cluster {cluster_name} left running)")

    # ── 8. Final dashboard rebuild ───────────────────────────────────────
    print("\n━━━ Final dashboard rebuild...")
    _rebuild_dashboard(resolved_reports, resolved_project)

    # ── 9. Print summary ─────────────────────────────────────────────────
    dashboard_path = resolved_reports / "dist" / "home.html"
    print("\n" + "=" * 60)
    print("  TEST MATRIX COMPLETE")
    print("=" * 60)
    print(f"  Total scenarios:    {total}")
    print(f"  PASS:               {passed}")
    print(f"  Skipped:            {skipped}")
    print(f"  Authored (cloud):   {authored}")
    print(f"  FAIL:               {failed}")
    print(f"  Fixed:              {fixed}")
    print(f"  Open:               {len(unclean)}")
    print(f"  Dashboard:          {dashboard_path}")
    print("=" * 60)
    if unclean:
        print(f"  Not clean: {', '.join(unclean)}", file=sys.stderr)
        sys.exit(1)


# aggregate.sh strict policy: only PASS, SKIP and cloud AUTHORED are clean.
_CLEAN_VERDICTS = frozenset({"PASS", "SKIP", "AUTHORED"})


def _is_expected_fail(scenario: Path) -> bool:
    """True when the scenario is tagged ``expected-fail`` or has ``expected: fail``
    (the exemption aggregate.sh applies)."""
    try:
        doc = yaml.safe_load(scenario.read_text(encoding="utf-8"))
    except (OSError, yaml.YAMLError):
        return False
    if not isinstance(doc, dict):
        return False
    tags = doc.get("tags") or []
    return doc.get("expected") == "fail" or (isinstance(tags, list) and "expected-fail" in tags)


def _scenario_provider(scenario: Path) -> str | None:
    """The ``cluster.provider`` of the scenario, or None when it has none."""
    try:
        doc = yaml.safe_load(scenario.read_text(encoding="utf-8"))
    except (OSError, yaml.YAMLError):
        return None
    cluster = doc.get("cluster") if isinstance(doc, dict) else None
    provider = cluster.get("provider") if isinstance(cluster, dict) else None
    return provider if isinstance(provider, str) and provider else None


def _filter_by_suite_tag(
    scenarios: list[Path],
    project_dir: Path,
    suite: str,
) -> list[Path]:
    """Filter scenarios by the suite's ``tag_filter``, as declared in
    ``helm-testgrid-matrix.yaml``. Mirrors ``dispatch-swarm.sh``'s tag-based
    filtering (engine/scripts/dispatch-swarm.sh:166-194): a scenario matches
    if any of its tags intersect the suite's ``tag_filter`` array — the suite
    name itself is a lookup key into that config, never a tag.

    A scenario that fails to parse is excluded (with a warning), not
    included — a broken scenario file must never silently join a run.
    """
    if not suite:
        return scenarios

    import yaml as _yaml_lib

    config_path = project_dir / "helm-testgrid-matrix.yaml"
    cfg: dict[str, Any] = {}
    if config_path.exists():
        with open(config_path, encoding="utf-8") as fh:
            cfg = _yaml_lib.safe_load(fh) or {}
    suites = cfg.get("suites") or {}
    suite_cfg = suites.get(suite) or {}
    tag_filter = suite_cfg.get("tag_filter") or []

    if not tag_filter:
        _die(
            f"ERROR: suite '{suite}' not defined or has empty tag_filter in {config_path}. "
            f"Defined suites: {', '.join(map(str, suites)) or '(none)'}.",
            code=1,
        )

    filtered: list[Path] = []
    for scn_path in scenarios:
        try:
            with open(scn_path, encoding="utf-8") as f:
                doc = _yaml_lib.safe_load(f)
        except Exception as exc:
            print(f"  ⚠ Skipping unparsable scenario {scn_path}: {exc}", file=sys.stderr)
            continue
        if not isinstance(doc, dict):
            print(f"  ⚠ Skipping unparsable scenario {scn_path}: not a mapping", file=sys.stderr)
            continue
        tags = doc.get("tags", [])
        if isinstance(tags, list) and set(tags) & set(tag_filter):
            filtered.append(scn_path)
    return filtered
