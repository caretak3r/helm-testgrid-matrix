"""Offline init coverage for the WS2 values map."""

import json
from pathlib import Path

import jsonschema
import pytest
import yaml
from typer.testing import CliRunner

from helm_testgrid_matrix.commands.init_cmd import init_cmd
from helm_testgrid_matrix.main import app

SCHEMA = Path(__file__).resolve().parents[2] / "templates/values-map.schema.json"
MAP = "chart-test/values-map.yaml"


def _chart(project: Path, values: str, template: str) -> None:
    chart = project / "chart"
    (chart / "templates").mkdir(parents=True)
    (chart / "Chart.yaml").write_text("name: demo\nversion: 1.0.0\n")
    (chart / "values.yaml").write_text(values)
    (chart / "templates/app.yaml").write_text(template)


def _init(project: Path) -> str:
    result = CliRunner().invoke(app, ["init", "--project-dir", str(project)])
    assert result.exit_code == 0, result.output
    return result.output


def test_init_drafts_nested_paths_without_copying_values(tmp_path: Path) -> None:
    _chart(
        tmp_path,
        """web:
  ingress: {enabled: false, className: private-class}
  readinessProbe: {}
  podSecurityContext: {}
  containerSecurityContext: {}
  nodeSelector: {}
""",
        """{{- if $.Values.web.ingress.enabled }}
kind: Ingress
spec:
  ingressClassName: {{ .Values.web.ingress.className | quote }}
{{- end }}
---
kind: Deployment
spec:
  template:
    spec:
      nodeSelector: {{ toYaml .Values.web.nodeSelector }}
      securityContext: {{ toYaml .Values.web.podSecurityContext }}
      containers:
        - readinessProbe: {{ toYaml .Values.web.readinessProbe }}
          securityContext: {{ toYaml .Values.web.containerSecurityContext }}
""",
    )
    assert MAP in _init(tmp_path)
    text = (tmp_path / MAP).read_text()
    draft = yaml.safe_load(text)
    jsonschema.validate(draft, json.loads(SCHEMA.read_text()))
    assert "private-class" not in text
    assert draft["intents"] == {
        "ingress.enable": {"path": "web.ingress.enabled", "value": True},
        "ingress.className": {"path": "web.ingress.className"},
        "probes.readiness": {"path": "web.readinessProbe"},
        "securityContext.pod": {"path": "web.podSecurityContext"},
        "securityContext.container": {"path": "web.containerSecurityContext"},
        "scheduling.nodeSelector": {"path": "web.nodeSelector"},
    }
    gaps = {gap["intent"]: gap["reason"] for gap in draft["unsupported"]}
    assert "PodDisruptionBudget" in gaps["pdb.enable"]
    assert not gaps.keys() & draft["intents"].keys()


def test_init_requires_exact_path_type_and_template_evidence(tmp_path: Path) -> None:
    _chart(
        tmp_path,
        """ingress: {enabled: false, className: ""}
pdb: {enabled: false}
rbac: {create: "false"}
networkPolicy: {enabled: false}
""",
        """kind: Ingress
# {{ .Values.ingress.enabled }}
{{- /* {{ .Values.ingress.className }} */ -}}
name: {{ .Values.ingress.enabledExtra }}
key: {{ printf ".Values.ingress.className" }}
---
kind: Role
{{- if .Values.rbac.create }}{{ end }}
---
kind: ConfigMap
data:
  key: {{ .Values.networkPolicy.enabled }}
---
kind: PodDisruptionBudget
{{- if .Values.other.pdb.enabled }}{{ end }}
""",
    )
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"] == {}
    assert {gap["intent"] for gap in draft["unsupported"]} >= {
        "ingress.enable",
        "ingress.className",
        "networkPolicy.enable",
        "rbac.create",
        "pdb.enable",
    }


@pytest.mark.parametrize(
    "action",
    [
        "if not .Values.ingress.enabled",
        "if .Values.ingress.enabled | not",
        "if eq .Values.ingress.enabled false",
        ".Values.ingress.enabled | quote",
    ],
)
def test_boolean_references_must_enable_the_resource(tmp_path: Path, action: str) -> None:
    _chart(
        tmp_path,
        "ingress: {enabled: false}\n",
        "{{- " + action + " }}\nkind: Ingress\n{{- end }}\n",
    )
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert "ingress.enable" not in draft["intents"]
    assert "ingress.enable" in {gap["intent"] for gap in draft["unsupported"]}


_INGRESS = "kind: Ingress\n"
_INGRESS_VALUES = "ingress: {enabled: false}\ntls: false\nglobal: {enabled: false}\n"


@pytest.mark.parametrize(
    "template",
    [
        "{{- if and .Values.ingress.enabled (not .Values.tls) }}\n" + _INGRESS + "{{- end }}\n",
        '{{- if and .Values.ingress.enabled (eq .Values.tls "x") }}\n' + _INGRESS + "{{- end }}\n",
        "{{- if and .Values.ingress.enabled .Values.tls | not }}\n" + _INGRESS + "{{- end }}\n",
        "{{- if .Values.ingress.enabled }}\nx: y\n{{- else }}\n" + _INGRESS + "{{- end }}\n",
        "{{- if .Values.ingress.enabled }}\n{{- else }}\n" + _INGRESS + "{{- end }}\n",
        "{{- if .Values.ingress.enabled }}\n{{- else if .Values.tls }}\n"
        + _INGRESS
        + "{{- end }}\n",
        "{{- if .Values.ingress.enabled -}}\n{{- else -}}\n" + _INGRESS + "{{- end -}}\n",
        "{{- if .Values.global.enabled }}\n{{- if .Values.ingress.enabled }}\n"
        + _INGRESS
        + "{{- end }}\n{{- end }}\n",
        "{{- if .Values.ingress.enabled }}\n# helper\n{{- end }}\n" + _INGRESS,
        "{{- if .Values.global.enabled }}\nkind: Service\n---\n"
        "{{- if .Values.ingress.enabled }}\n" + _INGRESS + "{{- end }}\n{{- end }}\n",
        "# {{- if .Values.global.enabled }}\n{{- if .Values.ingress.enabled }}\n"
        + _INGRESS
        + "{{- end }}\n# {{- end }}\n",
        '{{- $s := "a #b" }}\n{{- if .Values.global.enabled }}\n'
        "{{- if .Values.ingress.enabled }}\n" + _INGRESS + '{{- end }}\n{{- $t := "c #d" }}\n'
        "{{- end }}\n",
        "{{- if .Values.ingress.enabled }}\n# {{- else }}\n" + _INGRESS + "{{- end }}\n",
    ],
    ids=[
        "and-not",
        "and-eq",
        "and-piped",
        "else",
        "empty-then",
        "else-if",
        "trimmed-else",
        "nested",
        "closed",
        "spans-documents",
        "comment-hides-outer-gate",
        "hash-in-action-string",
        "comment-hides-else",
    ],
)
def test_enable_switch_must_be_one_direct_gate(tmp_path: Path, template: str) -> None:
    _chart(tmp_path, _INGRESS_VALUES, template)
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert "ingress.enable" not in draft["intents"]
    reasons = {gap["intent"]: gap["reason"] for gap in draft["unsupported"]}
    assert reasons["ingress.enable"]


@pytest.mark.parametrize("gate", ["if", "with"])
def test_direct_gate_maps_the_enable_switch(tmp_path: Path, gate: str) -> None:
    _chart(
        tmp_path,
        _INGRESS_VALUES,
        "{{- " + gate + " .Values.ingress.enabled }}\nkind: Ingress\n{{- end }}\n",
    )
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"]["ingress.enable"] == {"path": "ingress.enabled", "value": True}


@pytest.mark.parametrize(
    "condition",
    [
        "and .Values.ingress.enabled .Values.tls",
        "and .Values.tls .Values.ingress.enabled",
        "or .Values.ingress.enabled .Values.tls",
        "or .Values.tls .Values.ingress.enabled",
        "and $.Values.ingress.enabled $.Values.tls",
    ],
    ids=["and", "and-second", "or", "or-second", "and-root"],
)
def test_and_or_gate_maps_every_operand_switch(tmp_path: Path, condition: str) -> None:
    _chart(
        tmp_path,
        _INGRESS_VALUES,
        "{{- if " + condition + " }}\n" + _INGRESS + "{{- end }}\n",
    )
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"]["ingress.enable"] == {"path": "ingress.enabled", "value": True}


def test_and_gate_of_the_sample_chart_maps_rbac_create(tmp_path: Path) -> None:
    _chart(
        tmp_path,
        "serviceAccount: {create: false}\nrbac: {create: false}\n",
        "{{- if and .Values.serviceAccount.create .Values.rbac.create }}\nkind: Role\n{{- end }}\n",
    )
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"]["rbac.create"] == {"path": "rbac.create", "value": True}


@pytest.mark.parametrize(
    "template",
    [
        "readinessProbe: {{- toYaml .Values.readinessProbe | nindent 12 }}\n",
        "{{- with .Values.readinessProbe }}\nreadinessProbe: {{- toYaml . }}\n{{- end }}\n",
        'readinessProbe: {{ include "x" (dict "p" .Values.readinessProbe "c" .) }}\n',
        "{{- range .Values.nodes }}\nreadinessProbe: {{ $.Values.readinessProbe }}\n{{- end }}\n",
    ],
    ids=["toYaml", "with", "dict-argument", "root-in-range"],
)
def test_probe_subtree_reference_inside_a_function_call_is_found(
    tmp_path: Path, template: str
) -> None:
    _chart(tmp_path, "readinessProbe: {}\nnodes: []\n", "kind: Deployment\n" + template)
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"]["probes.readiness"] == {"path": "readinessProbe"}


@pytest.mark.parametrize(
    "template",
    [
        '{{ printf "see .Values.readinessProbe now" }}\n',
        '{{ "x" | default "a .Values.readinessProbe b" }}\n',
        "{{ `raw .Values.readinessProbe text` }}\n",
        "{{/* .Values.readinessProbe */}}\n",
        "{{- /* toYaml .Values.readinessProbe */ -}}\n",
    ],
    ids=["printf-string", "default-string", "raw-string", "comment", "trimmed-comment"],
)
def test_string_and_comment_are_not_references(tmp_path: Path, template: str) -> None:
    _chart(tmp_path, "readinessProbe: {}\n", "kind: Deployment\n" + template)
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert "probes.readiness" not in draft["intents"]
    assert "probes.readiness" in {gap["intent"] for gap in draft["unsupported"]}


def test_comment_without_an_action_keeps_the_direct_gate(tmp_path: Path) -> None:
    _chart(
        tmp_path,
        _INGRESS_VALUES,
        "# note: enable the ingress\n{{- if .Values.ingress.enabled }}\n"
        + _INGRESS
        + "{{- end }}\n",
    )
    _init(tmp_path)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"]["ingress.enable"] == {"path": "ingress.enabled", "value": True}


def test_each_document_keeps_its_own_closed_gate(tmp_path: Path) -> None:
    _chart(
        tmp_path,
        _INGRESS_VALUES + "networkPolicy: {enabled: false}\n",
        "{{- if .Values.ingress.enabled }}\n" + _INGRESS + "{{- end }}\n---\n"
        "{{- if .Values.networkPolicy.enabled }}\nkind: NetworkPolicy\n{{- end }}\n",
    )
    _init(tmp_path)
    intents = yaml.safe_load((tmp_path / MAP).read_text())["intents"]
    assert intents["ingress.enable"] == {"path": "ingress.enabled", "value": True}
    assert intents["networkPolicy.enable"] == {"path": "networkPolicy.enabled", "value": True}


def _ambiguous(project: Path) -> None:
    _chart(
        project,
        "blue: &defaults {ingress: {enabled: false, className: ''}}\ngreen: *defaults\n",
        "---\n".join(
            "{{- if .Values.COLOR.ingress.enabled }}\nkind: Ingress\n"
            "spec:\n  ingressClassName: {{ .Values.COLOR.ingress.className }}\n"
            "{{- end }}\n".replace("COLOR", color)
            for color in ("green", "blue", "blue")
        ),
    )


def test_init_lists_ambiguities_once_and_keeps_reviewed_custom_map(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ambiguous(tmp_path)
    monkeypatch.setenv("CTS_NON_INTERACTIVE", "1")
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(
        "schema_version: 2\nvalues_map: config/my map.yaml\n"
    )
    output = _init(tmp_path)
    target = tmp_path / "config/my map.yaml"
    assert not (tmp_path / MAP).exists()
    draft = yaml.safe_load(target.read_text())
    assert draft["intents"] == {}
    gaps = {gap["intent"]: gap["reason"] for gap in draft["unsupported"]}
    for intent, key in [("ingress.enable", "enabled"), ("ingress.className", "className")]:
        choices = f"blue.ingress.{key}, green.ingress.{key}"
        assert choices in gaps[intent]
        assert output.count(choices) == 1
    target.write_text("# reviewed\nschema_version: 1\nintents: {}\n")
    assert "already initialized" in _init(tmp_path)
    assert target.read_text() == "# reviewed\nschema_version: 1\nintents: {}\n"


def test_interactive_review_accepts_only_explicit_selections_in_one_prompt(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ambiguous(tmp_path)
    monkeypatch.delenv("CTS_NON_INTERACTIVE", raising=False)
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    answers = iter(["ingress.enable=green.ingress.enabled"])
    monkeypatch.setattr("builtins.input", lambda prompt: next(answers))

    init_cmd(str(tmp_path), None)
    draft = yaml.safe_load((tmp_path / MAP).read_text())
    assert draft["intents"] == {"ingress.enable": {"path": "green.ingress.enabled", "value": True}}
    gaps = {gap["intent"] for gap in draft["unsupported"]}
    assert "ingress.enable" not in gaps
    assert "ingress.className" in gaps
    init_cmd(str(tmp_path), None)


@pytest.mark.parametrize(
    "answer",
    [
        "ingress.enable=unknown.ingress.enabled",
        "ingress.enable=green.ingress.enabled ingress.enable=blue.ingress.enabled",
    ],
)
def test_invalid_selection_stops_before_writing_any_files(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, answer: str
) -> None:
    _ambiguous(tmp_path)
    monkeypatch.delenv("CTS_NON_INTERACTIVE", raising=False)
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("builtins.input", lambda prompt: answer)
    with pytest.raises(SystemExit) as error:
        init_cmd(str(tmp_path), None)
    assert error.value.code == 2
    assert not (tmp_path / "chart-test").exists()


def test_init_rejects_a_values_map_that_would_replace_chart_defaults(tmp_path: Path) -> None:
    _chart(tmp_path, "", "kind: Ingress\n")
    defaults = tmp_path / "chart/values.yaml"
    defaults.unlink()
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(
        "schema_version: 2\nvalues_map: chart/values.yaml\n"
    )
    result = CliRunner().invoke(app, ["init", "--project-dir", str(tmp_path)])
    assert result.exit_code == 2 and "values_map" in result.output
    assert not defaults.exists()


@pytest.mark.parametrize("values", ["[private-value", "a: private-value\n---\nb: 1", "[]"])
def test_invalid_values_leave_no_partial_draft_or_disclosed_content(
    tmp_path: Path, values: str
) -> None:
    _chart(tmp_path, values, "kind: Ingress\n")
    result = CliRunner().invoke(app, ["init", "--project-dir", str(tmp_path)])
    assert result.exit_code == 2
    assert "values.yaml" in result.output and "private-value" not in result.output
    assert not (tmp_path / "chart-test").exists()
