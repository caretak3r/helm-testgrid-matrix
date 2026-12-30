"""Run profile picker page, its JavaScript, and the profile badges on run pages."""

from __future__ import annotations

import itertools
import json
import re
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import pytest
import yaml

from testgrid.collect import Run, Scenario, collect_run
from testgrid.profiles import DEFAULT_PROFILES_DIR, load_profile_manifest
from testgrid.render import render_profile, render_run, render_runs

ENGINE = Path(__file__).resolve().parents[2]
HARNESS = Path(__file__).with_name("profile_picker_harness.js")
VALIDATOR = ENGINE / "scripts" / "lib" / "profile-validate.sh"

needs_node = pytest.mark.skipif(shutil.which("node") is None, reason="node is not installed")
needs_validator = pytest.mark.skipif(
    shutil.which("node") is None or shutil.which("yq") is None or shutil.which("jq") is None,
    reason="node, yq and jq are needed to compare with profile-validate.sh",
)


def manifest() -> dict[str, Any]:
    return load_profile_manifest()


def node(request: dict[str, Any]) -> Any:
    done = subprocess.run(
        ["node", str(HARNESS)],
        input=json.dumps(request),
        capture_output=True,
        text=True,
        timeout=60,
        check=True,
    )
    return json.loads(done.stdout)


def validate(profile: str, csv: str) -> tuple[bool, Any]:
    done = subprocess.run(
        ["bash", "-c", f'source "{VALIDATOR}"; cts_validate_profile "$1" "$2"', "_", profile, csv],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if done.returncode == 0:
        return True, json.loads(done.stdout)
    found = re.search(r"^jq: error \(at [^)]*\): (.*)$", done.stderr, re.M)
    assert found, done.stderr
    return False, found.group(1)


# ---------------------------------------------------------------------------
# JavaScript against the real validator
# ---------------------------------------------------------------------------


def _csv_cases(m: dict[str, Any]) -> list[str]:
    names = [*m["addons"], *m["cnis"], *m["istio_modes"]]
    return [
        "",
        *names,
        *(f"-{n}" for n in names),
        *(f"{a},{b}" for a, b in itertools.combinations(names, 2)),
        # The documented example, mode switches, and malformed lists.
        "-ingress-nginx,traefik,-kindnet,cilium",
        "-sidecar,ambient",
        "-istio",
        "-istio,sidecar",
        "istio",
        "+istio,+ambient",
        "ambient,sidecar",
        "+cilium,-kindnet",
        "-kindnet",
        "sidecar",
        ",",
        "kindnet,,istio",
        "+",
        "--istio",
        "nope",
    ]


@needs_validator
def test_js_matches_profile_validate_for_every_preset_and_pair() -> None:
    m = manifest()
    cases = [(p, csv) for p in [*m["presets"], "no-such-profile"] for csv in _csv_cases(m)]
    got = node({"mode": "resolve", "manifest": m, "cases": cases})
    with ThreadPoolExecutor(max_workers=8) as pool:
        want = list(pool.map(lambda c: validate(*c), cases))
    wrong = []
    for case, (ok, expected), js in zip(cases, want, got, strict=True):
        actual = js["plan"] if js["ok"] else js["error"]
        if ok != js["ok"] or expected != actual:
            wrong.append((case, expected, actual))
    assert not wrong, wrong[:5]
    # Guard against a vacuous comparison: both outcomes occur.
    assert any(ok for ok, _ in want) and any(not ok for ok, _ in want)


@needs_node
def test_every_conflict_pair_in_the_manifest_is_refused() -> None:
    m = manifest()
    pairs = [(c[0], c[1]) for c in m["conflicts"]]
    assert pairs
    cases = [("core", f"{a},{b}") for a, b in pairs]
    for (a, b), res in zip(
        pairs, node({"mode": "resolve", "manifest": m, "cases": cases}), strict=True
    ):
        assert not res["ok"], (a, b)
        assert res["error"] in {f"profile conflict: {a} + {b}", f"profile conflict: {b} + {a}"}


@needs_validator
def test_js_uses_the_manifest_it_is_given_not_a_built_in_list() -> None:
    m = manifest()
    m["addons"] = [*m["addons"], "newaddon"]
    m["conflicts"] = [*m["conflicts"], ["newaddon", "metallb"]]
    got = node(
        {
            "mode": "resolve",
            "manifest": m,
            "cases": [["core", "newaddon"], ["core", "newaddon,metallb"]],
        }
    )
    assert got[0]["ok"] and got[0]["plan"]["enabled_addons"][-1] == "newaddon"
    assert got[1] == {"ok": False, "error": "profile conflict: newaddon + metallb"}


@needs_node
def test_generated_csv_resolves_to_the_wanted_selection() -> None:
    m = manifest()
    wanted = {
        ("cni-cilium", ("cilium",)): "",
        ("core", ("kindnet", "cert-manager", "traefik")): "-ingress-nginx,+traefik",
        ("mesh-istio-sidecar", ("kindnet", "istio", "ambient")): "-sidecar,+ambient",
        ("vanilla", ("kindnet", "istio", "sidecar")): "+istio,+sidecar",
        ("mesh-istio-sidecar", ("kindnet", "sidecar")): "-istio,+sidecar",
    }
    got = node(
        {
            "mode": "roundtrip",
            "manifest": m,
            "cases": [[profile, list(names)] for profile, names in wanted],
        }
    )
    assert [g["csv"] for g in got] == list(wanted.values())
    # Dropping istio while keeping its mode must stay an error, as on the CLI.
    assert got[-1]["result"] == {"ok": False, "error": "sidecar requires istio"}
    for (profile, names), g in zip(list(wanted)[:-1], got[:-1], strict=True):
        assert g["result"]["ok"], (profile, g)
        assert set(g["result"]["selected"]) == set(names)


@needs_node
def test_command_uses_the_dispatch_swarm_flags() -> None:
    got = node(
        {
            "mode": "command",
            "cases": [
                ["core", "-ingress-nginx,+traefik", "examples/sample-product-chart", True],
                ["vanilla", "", "examples/sample-product-chart", False],
                ["core", "", "my chart's dir", True],
            ],
        }
    )
    base = "bash engine/scripts/dispatch-swarm.sh"
    assert got == [
        f"{base} examples/sample-product-chart --profile core"
        " --addons -ingress-nginx,+traefik --run",
        f"{base} examples/sample-product-chart --profile vanilla",
        f"{base} 'my chart'\\''s dir' --profile core --run",
    ]


@needs_node
def test_command_flags_exist_in_dispatch_swarm_help() -> None:
    usage = (ENGINE / "scripts" / "dispatch-swarm.sh").read_text(encoding="utf-8")
    flags = set(
        re.findall(r"--[a-z]+", node({"mode": "command", "cases": [["p", "a", "d", True]]})[0])
    )
    assert flags == {"--profile", "--addons", "--run"}
    for flag in flags:
        assert f"  {flag} " in usage


@needs_node
def test_shell_quote_round_trips_through_bash() -> None:
    samples = ["plain-name_1.0", "two words", "it's", "$(touch x)", "a;b", "", "`x`", "*", "é"]
    quoted = node({"mode": "quote", "cases": samples})
    for raw, q in zip(samples, quoted, strict=True):
        out = subprocess.run(
            ["bash", "-c", f"printf %s {q}"], capture_output=True, text=True, check=True
        ).stdout
        assert out == raw


def _steps(*steps: dict[str, Any]) -> list[dict[str, Any]]:
    return list(steps)


@needs_node
def test_page_logic_builds_command_and_guards_conflicts() -> None:
    res = node(
        {
            "mode": "dom",
            "manifest": manifest(),
            "steps": _steps(
                {"preset": "core"},
                {"toggle": "ingress-nginx", "on": False},
                {"toggle": "traefik", "on": True},
                {"copy": True},
                {"toggle": "kindnet", "on": False},
                {"toggle": "cilium", "on": True},
                {"toggle": "kindnet", "on": True},
                {"copy": True},
                {"toggle": "kindnet", "on": False},
                {"toggle": "istio", "on": True},
            ),
        }
    )
    steps = res["steps"]
    run = "bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart --profile core"
    swap_ingress = f"{run} --addons -ingress-nginx,+traefik --run"
    swap_cni = f"{run} --addons -kindnet,-ingress-nginx,+traefik,+cilium --run"
    assert steps[2]["command"] == swap_ingress
    assert steps[2]["status"] == "" and not steps[2]["copyDisabled"]
    assert steps[3]["copyStatus"] == "Command copied." and res["copied"] == [swap_ingress]
    assert steps[4]["status"] == "Cannot run this selection: select exactly one CNI"
    assert steps[5]["command"] == swap_cni
    # Both CNIs selected: message, notes on both boxes, no command, copy disabled.
    guard = steps[6]
    assert guard["status"] == "Cannot run this selection: profile conflict: cilium + kindnet"
    assert guard["command"] == "" and guard["copyDisabled"]
    assert set(guard["invalid"]) == {"cilium", "kindnet"}
    assert sorted(guard["notes"]) == ["Conflicts with cilium", "Conflicts with kindnet"]
    assert steps[7]["copyStatus"] == ""  # the disabled button copied nothing
    assert steps[8]["command"] == swap_cni and steps[8]["status"] == ""
    # Checking istio alone selects the CLI's default mode and shows it.
    assert "sidecar" in steps[9]["checked"] and steps[9]["plan"][2] == "sidecar"


@needs_node
def test_page_logic_never_writes_html_and_keeps_hostile_names_as_text() -> None:
    hostile = '<img src=x onerror="alert(1)">'
    m = manifest()
    m["addons"] = [*m["addons"], hostile]
    res = node(
        {
            "mode": "dom",
            "manifest": m,
            "steps": _steps({"preset": "core"}, {"toggle": hostile, "on": True}, {"dir": "a b"}),
        }
    )
    last = res["steps"][-1]
    assert hostile in last["plan"][3]
    assert last["command"].startswith("bash engine/scripts/dispatch-swarm.sh 'a b' --profile core")
    assert f"--addons '+{hostile}'" in last["command"]  # the CSV is one shell word


@needs_node
def test_run_flag_and_project_dir_change_only_the_command_tail() -> None:
    res = node(
        {
            "mode": "dom",
            "manifest": manifest(),
            "steps": _steps({"preset": "vanilla"}, {"run": False}, {"dir": "proj"}),
        }
    )
    assert (
        res["steps"][-1]["command"]
        == "bash engine/scripts/dispatch-swarm.sh proj --profile vanilla"
    )
    assert res["steps"][-1]["plan"] == ["vanilla", "kindnet", "none", "none"]


# ---------------------------------------------------------------------------
# Rendered page
# ---------------------------------------------------------------------------


def _profile_dir(tmp_path: Path, presets: dict[str, Any], matrix: dict[str, Any]) -> Path:
    d = tmp_path / "profiles"
    d.mkdir()
    (d / "presets.yaml").write_text(yaml.safe_dump(presets), encoding="utf-8")
    (d / "addons.yaml").write_text(yaml.safe_dump(matrix), encoding="utf-8")
    return d


def _embedded_text(html: str) -> str:
    found = re.search(
        r'<script type="application/json" id="profile-manifest">(.*?)</script>', html, re.S
    )
    assert found
    return found.group(1)


def _embedded(html: str) -> dict[str, Any]:
    return json.loads(_embedded_text(html))  # type: ignore[no-any-return]


def test_page_embeds_the_repo_manifests_and_every_control(tmp_path: Path) -> None:
    out = render_profile(tmp_path)
    html = out.read_text(encoding="utf-8")
    m = manifest()
    assert _embedded(html) == m
    assert (tmp_path / "profile-picker.js").is_file()
    for name in m["presets"]:
        assert f'name="preset" value="{name}"' in html
    for name in [*m["addons"], *m["cnis"], *m["istio_modes"]]:
        assert f'name="addon" value="{name}"' in html
    for a, b in m["conflicts"]:
        assert f"<code>{a}</code> and <code>{b}</code> cannot both be selected." in html
    assert "not declared" in html  # the manifests carry no footprint figures
    assert (
        'aria-live="polite"' in html and '<label class="profile-field" for="project-dir">' in html
    )


def test_page_lists_come_from_the_given_profile_dir(tmp_path: Path) -> None:
    d = _profile_dir(
        tmp_path,
        {"solo": ["kindnet"], "duo": ["kindnet", "zeta"]},
        {
            "addons": ["zeta", "omega"],
            "cnis": ["kindnet"],
            "istio_modes": [],
            "conflicts": [["zeta", "omega"]],
        },
    )
    html = render_profile(tmp_path / "out", d).read_text(encoding="utf-8")
    assert 'name="preset" value="duo"' in html and 'name="addon" value="omega"' in html
    assert "<code>zeta</code> and <code>omega</code> cannot both be selected." in html
    assert "traefik" not in html and "cilium" not in html


def test_page_escapes_manifest_text_in_html_and_in_the_embedded_json(tmp_path: Path) -> None:
    evil = "</script><script>alert(1)</script>"
    d = _profile_dir(
        tmp_path,
        {"p<b>": ["kindnet", evil]},
        {"addons": [evil], "cnis": ["kindnet"], "istio_modes": [], "conflicts": []},
    )
    html = render_profile(tmp_path / "out", d).read_text(encoding="utf-8")
    assert evil not in html and "<script>alert(1)" not in html and "<b>" not in html
    assert _embedded(html)["addons"] == [evil]
    # Nothing in the JSON text can open or close a tag inside the script element.
    assert not {"<", ">", "&"} & set(_embedded_text(html))


@pytest.mark.parametrize("broken", ["missing", "bad-yaml", "bad-shape", "no-presets"])
def test_page_degrades_when_manifests_are_unusable(tmp_path: Path, broken: str) -> None:
    d = _profile_dir(
        tmp_path,
        {} if broken == "no-presets" else {"vanilla": ["kindnet"]},
        {"addons": [], "cnis": ["kindnet"], "istio_modes": [], "conflicts": []},
    )
    if broken == "missing":
        (d / "presets.yaml").unlink()
    elif broken == "bad-yaml":
        (d / "presets.yaml").write_text("a: [\n", encoding="utf-8")
    elif broken == "bad-shape":
        (d / "addons.yaml").write_text("addons: nope\n", encoding="utf-8")
    html = render_profile(tmp_path / "out", d).read_text(encoding="utf-8")
    assert "Run profile unavailable" in html
    assert "profile-manifest" not in html and "profile-picker.js" not in html
    assert str(tmp_path) not in html  # parser messages never reach the page


def test_nav_links_the_profile_page_and_marks_it_active(tmp_path: Path) -> None:
    html = render_profile(tmp_path).read_text(encoding="utf-8")
    assert re.search(
        r'<a href="profile.html" class="nav-item nav-active"\s+aria-current="page"\s*>'
        r"Run profile</a>",
        html,
    )
    runs = render_runs([Run(run_id="r1")], tmp_path).read_text(encoding="utf-8")
    assert 'href="profile.html"' in runs
    run_page = render_run(Run(run_id="r1"), tmp_path).read_text(encoding="utf-8")
    assert 'href="../profile.html"' in run_page


def test_default_manifest_directory_is_the_engine_profiles_directory() -> None:
    assert DEFAULT_PROFILES_DIR == ENGINE / "profiles"


# ---------------------------------------------------------------------------
# Badges
# ---------------------------------------------------------------------------


def _run(profile: str = "", addons: list[str] | None = None) -> Run:
    return Run(
        run_id="r1",
        suite="pr-subset",
        cluster_profile=profile,
        enabled_addons=addons or [],
        scenarios=[Scenario(id="s1", name="s1", status="PASS")],
    )


def test_profile_run_shows_badges_on_run_and_runs_pages(tmp_path: Path) -> None:
    run = _run("core", ["cert-manager", "traefik"])
    run_html = render_run(run, tmp_path).read_text(encoding="utf-8")
    runs_html = render_runs([run], tmp_path).read_text(encoding="utf-8")
    for html in (run_html, runs_html):
        assert '<span class="badge-profile">profile: core</span>' in html
        assert '<span class="badge-addon" title="addon">cert-manager</span>' in html
        assert '<span class="badge-addon" title="addon">traefik</span>' in html
    assert '<p class="run-profile">' in run_html


def test_profile_without_addons_shows_only_the_profile_badge(tmp_path: Path) -> None:
    html = render_run(_run("vanilla"), tmp_path).read_text(encoding="utf-8")
    assert "profile: vanilla" in html and 'class="badge-addon"' not in html


def test_run_without_profile_renders_no_badge_and_keeps_its_run_json(tmp_path: Path) -> None:
    run = _run()
    run_html = render_run(run, tmp_path).read_text(encoding="utf-8")
    runs_html = render_runs([run], tmp_path).read_text(encoding="utf-8")
    for html in (run_html, runs_html):
        assert "profile-badges" not in html and "badge-profile" not in html
    data = json.loads((tmp_path / "r1" / "run.json").read_text(encoding="utf-8"))
    assert "cluster_profile" not in data and "enabled_addons" not in data


def test_profile_run_json_records_the_profile(tmp_path: Path) -> None:
    render_run(_run("core", ["traefik"]), tmp_path)
    data = json.loads((tmp_path / "r1" / "run.json").read_text(encoding="utf-8"))
    assert data["cluster_profile"] == "core" and data["enabled_addons"] == ["traefik"]


def test_badge_text_is_escaped(tmp_path: Path) -> None:
    run = _run("<i>core</i>", ['<img src=x onerror="alert(1)">'])
    for html in (
        render_run(run, tmp_path).read_text(encoding="utf-8"),
        render_runs([run], tmp_path).read_text(encoding="utf-8"),
    ):
        assert "<i>core" not in html and "<img src=x" not in html
        assert (
            "&lt;i&gt;core&lt;/i&gt;" in html
            and "&lt;img src=x onerror=&#34;alert(1)&#34;&gt;" in html
        )


@pytest.mark.parametrize(
    ("meta", "profile", "addons"),
    [
        ({"cluster_profile": "core", "enabled_addons": ["a", "b"]}, "core", ["a", "b"]),
        ({}, "", []),
        ({"cluster_profile": ["core"], "enabled_addons": "a"}, "", []),
        ({"cluster_profile": "core", "enabled_addons": ["a", 1, None, {"x": 1}]}, "core", ["a"]),
    ],
)
def test_collect_reads_profile_fields_from_run_meta(
    tmp_path: Path, meta: dict[str, Any], profile: str, addons: list[str]
) -> None:
    run_dir = tmp_path / "run-x"
    run_dir.mkdir()
    (run_dir / "run-meta.yaml").write_text(
        yaml.safe_dump({"run_id": "run-x", **meta}), encoding="utf-8"
    )
    (run_dir / "scenarios-snapshot.yaml").write_text("scenarios: []\n", encoding="utf-8")
    run = collect_run(tmp_path, "run-x")
    assert (run.cluster_profile, run.enabled_addons) == (profile, addons)
