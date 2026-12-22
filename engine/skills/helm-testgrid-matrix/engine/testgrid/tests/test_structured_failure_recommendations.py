"""Classification from the runner's structured results, including legacy fallbacks."""

from pathlib import Path

import pytest
import yaml

from testgrid.collect import Assertion, Run, Scenario, collect_run
from testgrid.recommendations import classify_failure, generate_recommendations


@pytest.mark.parametrize("agent", [True, False])
def test_collect_failure_evidence_and_recommend(tmp_path: Path, agent: bool) -> None:
    root = tmp_path / "run"
    result_dir = root / ("agent-1" if agent else "scenario-edge-20261219-220000")
    result_dir.mkdir(parents=True)
    (root / "scenarios-snapshot.yaml").write_text("scenarios:\n  - id: edge\n")
    detail = {"reason": "gateway_api_crds_missing", "check": {"attempts": 2, "ready": False}}
    result = {
        "scenario_id": "edge",
        "status": "FAIL",
        # The runner omits fail_stage for ordinary assertion failures.
        "asserts": [
            {"type": "labels-present", "status": "PASS", "notes": ""},
            {"type": "rbac-effective", "status": "SKIP", "detail": {"reason": "object_absent"}},
            {
                "type": "gateway-routes-traffic",
                "status": "FAIL",
                "depth_level": "L3",
                "detail": detail,
                "notes": "unrelated text",
            },
        ],
    }
    (result_dir / "result.yaml").write_text(
        yaml.safe_dump({"results": [result]} if agent else result)
    )
    run = collect_run(tmp_path, "run")
    (rec,) = generate_recommendations([run])
    assert rec.category == "infrastructure"
    (cause,) = run.scenarios[0].failure_causes
    assert cause.stage == "assert"
    assert cause.assert_type == "gateway-routes-traffic"
    assert cause.depth_level == "L3"
    assert cause.detail_json == detail


@pytest.mark.parametrize("stage", ["cluster-up", "namespace-create", "namespace-cleanup"])
def test_infrastructure_stage_beats_scenario_name(stage: str) -> None:
    scenario = Scenario(id="gatekeeper-required-labels", status="FAIL", fail_stage=stage)
    (rec,) = generate_recommendations([Run(run_id="run", scenarios=[scenario])])
    assert rec.category == "infrastructure"
    assert rec.severity == "low"
    assert stage in rec.title
    (cause,) = scenario.failure_causes
    assert cause.stage == stage
    assert not cause.assert_type and not cause.depth_level and cause.detail_json is None


def test_preinstall_with_declared_addon_needs_no_keywords() -> None:
    s = Scenario(id="mesh", status="FAIL", fail_stage="preinstall", cluster_addons=["linkerd"])
    assert classify_failure(s) == "infrastructure"


def test_schema_failure_beats_keywords_in_report_path() -> None:
    s = Scenario(id="app", status="FAIL", fail_stage="schema-mismatch", fail_msg="see /proxy/log")
    (rec,) = generate_recommendations([Run(run_id="run", scenarios=[s])])
    assert rec.category == "chart-fix"
    assert "values.schema.json" in rec.fix_prompt


@pytest.mark.parametrize(
    ("atype", "reason", "category"),
    [
        ("gateway-routes-traffic", "gatewayclass_not_accepted", "infrastructure"),
        ("gateway-routes-traffic", "gateway_not_programmed", "infrastructure"),
        ("gateway-routes-traffic", "httproute_not_accepted", "chart-fix"),
        ("gateway-routes-traffic", "traffic_not_served", "chart-fix"),
        ("ingress-routes-traffic", "backend_unavailable", "chart-fix"),
        ("ingress-routes-traffic", "host_not_matched", "chart-fix"),
        ("ingress-routes-traffic", "http_status_mismatch", "chart-fix"),
        ("tls-cert-valid", "cert_expired", "chart-fix"),
        ("tls-cert-valid", "san_mismatch", "chart-fix"),
        ("custom", "object_absent", "gap-probe"),
        ("network-policy", "platform_capability_absent", "infrastructure"),
    ],
)
def test_exact_reason_beats_type_id_and_message(atype: str, reason: str, category: str) -> None:
    assertion = Assertion(atype, "FAIL", detail={"reason": reason})
    s = Scenario(id="edge", status="FAIL", fail_stage="assert", asserts=[assertion])
    if category != "gap-probe":
        s.id = "edge-contour-basic-httpproxy"
    if category != "infrastructure":
        s.fail_msg = "see /proxy/log"
    assert classify_failure(s) == category


@pytest.mark.parametrize(
    "atype",
    [
        "dns-config",
        "host-network",
        "hpa-present",
        "init-containers",
        "lifecycle-hooks",
        "pdb-present",
        "probes-present",
        "volume-mounts-present",
    ],
)
def test_chart_checks_beat_message_keywords(atype: str) -> None:
    a = Assertion(atype, "FAIL", depth_level="L1")
    s = Scenario(id="app", status="FAIL", fail_msg="proxy", asserts=[a])
    assert classify_failure(s) == "chart-fix"


def test_check_all_failed_assertions_before_legacy_gap_pattern() -> None:
    s = Scenario(
        id="gatekeeper-required-labels",
        status="FAIL",
        asserts=[
            Assertion("smoke-script", "FAIL"),
            Assertion("labels-present", "FAIL"),
        ],
    )
    assert classify_failure(s) == "chart-fix"
    (rec,) = generate_recommendations([Run(run_id="run", scenarios=[s])])
    assert "missing labels" in rec.title
    assert "**Failure type:** labels-present" in rec.fix_prompt


def test_matching_cause_drives_title_and_deduplication() -> None:
    edge = Assertion(
        "gateway-routes-traffic", "FAIL", detail={"reason": "gateway_api_crds_missing"}
    )
    labels = Assertion("labels-present", "FAIL")
    mixed = Scenario(id="app", status="FAIL", asserts=[labels, edge])
    single = Scenario(id="app", status="FAIL", asserts=[edge])
    cleanup = Scenario(id="app", status="FAIL", asserts=[labels], fail_stage="namespace-cleanup")
    recs = generate_recommendations(
        [Run(run_id="first", scenarios=[mixed]), Run(run_id="second", scenarios=[single, cleanup])]
    )
    gateway, namespace = recs
    assert gateway.run_refs == ["first", "second"]
    assert gateway.category == "infrastructure"
    assert "gateway-routes-traffic" in gateway.title
    assert "**Failure type:** gateway-routes-traffic" in gateway.fix_prompt
    assert namespace.run_refs == ["second"]
    assert "namespace-cleanup" in namespace.title


def test_structured_reason_beats_legacy_history_in_either_order() -> None:
    def attempt(run_id: str, reason: str | None) -> Run:
        detail = {"reason": reason} if reason else None
        check = Assertion("tls-cert-valid", "FAIL", detail=detail, notes=run_id)
        scenario = Scenario(id="tls", status="FAIL", fail_msg="see /proxy/log", asserts=[check])
        return Run(run_id=run_id, scenarios=[scenario])

    runs = [attempt("r1", None), attempt("r2", "san_mismatch"), attempt("r3", None)]
    for order in (runs, runs[::-1]):
        (rec,) = generate_recommendations(order)
        assert rec.category == "chart-fix"
        assert "r2" in rec.detail and "r2" in rec.fix_prompt
        assert rec.run_refs == ["r1", "r2", "r3"]


@pytest.mark.parametrize("field", ["violating_admitted", "compliant_denied"])
def test_admission_decision_requires_l3_policy_evidence(field: str) -> None:
    a = Assertion("policy-denies-violation", "FAIL", depth_level="L3", detail={field: True})
    s = Scenario(id="policy", status="FAIL", asserts=[a])
    assert classify_failure(s) == "infrastructure"
    a.depth_level = "L1"
    assert classify_failure(s) == "unclassified"
    a.depth_level = "L3"
    a.detail = {field: "false"}
    assert classify_failure(s) == "unclassified"
    a.type = "custom"
    a.detail = {field: True}
    assert classify_failure(s) == "unclassified"


@pytest.mark.parametrize("detail", [None, 2, ["cni"], "proxy", {"reason": []}, {"reason": "cni?"}])
def test_unrecognized_detail_is_not_keyword_scanned(detail: object) -> None:
    a = Assertion("custom", "FAIL", notes="calico", detail=detail)
    s = Scenario(id="custom", status="FAIL", asserts=[a])
    assert classify_failure(s) == "unclassified"
    s.fail_msg = "CNI unavailable"
    assert classify_failure(s) == "infrastructure"
