"""Draft a v1 values map from declared defaults and literal Helm references."""

import re
import sys
from collections import defaultdict
from pathlib import Path

import yaml

_PODS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "ReplicaSet", "Pod")
_RBAC = ("Role", "RoleBinding", "ClusterRole", "ClusterRoleBinding")
# An intent needs a matching resource, an exact path suffix and a compatible default.
_RULES = {
    "ingress.enable": (("Ingress",), ("ingress.enabled",), "bool"),
    "ingress.className": (("Ingress",), ("ingress.className", "ingress.ingressClassName"), "str"),
    "networkPolicy.enable": (("NetworkPolicy",), ("networkPolicy.enabled",), "bool"),
    "rbac.create": (_RBAC, ("rbac.create",), "bool"),
    "pdb.enable": (
        ("PodDisruptionBudget",),
        ("pdb.enabled", "podDisruptionBudget.enabled"),
        "bool",
    ),
    "securityContext.pod": (_PODS, ("podSecurityContext",), "map"),
    "securityContext.container": (_PODS, ("securityContext", "containerSecurityContext"), "map"),
    "scheduling.nodeSelector": (_PODS, ("nodeSelector",), "map"),
    "probes.readiness": (_PODS, ("readinessProbe",), "map"),
}
_PATH = r"\$?\.Values\.([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)"
_REF = re.compile(rf"(?<![\w.]){_PATH}(?=[\s|)]|$)")
# A bool in an annotation, a negated condition or a comparison is not an enable switch.
_GATE = re.compile(rf"(?:if|with)\s+{_PATH}")
_BLOCK = re.compile(r"(?:if|with|range|define|block|else|end)\b")
_OPEN = re.compile(r"(?:if|with|range|define|block)\b")


def _references(chart: Path) -> dict[str, set[str]]:
    """Keep each reference with its own manifest, including disabled resources."""
    refs: dict[str, set[str]] = defaultdict(set)
    for file in (chart / "templates").rglob("*"):
        if file.suffix not in {".yaml", ".yml", ".tpl"} or not file.is_file():
            continue
        if not file.resolve().is_relative_to(chart):
            raise ValueError("template path escapes the chart")
        source = re.sub(r"{{-?\s*/\*.*?\*/\s*-?}}", "", file.read_text(), flags=re.S)
        # Helm runs an action inside a YAML comment, so a hidden block makes the gates unreadable.
        hidden = re.search(rf"(?m)(?:^|[ \t])#.*{{{{-?\s*{_BLOCK.pattern}", source)
        # A `#` inside an action string does not start a comment.
        source = re.sub(
            r"{{.*?}}|(?m:(?:^|[ \t])#[^\n]*$)",
            lambda m: m[0] if m[0].startswith("{{") else "",
            source,
            flags=re.S,
        )
        # An outer block can open in one document and close in a later one.
        open_blocks = 0
        found: list[tuple[str, str, bool]] = []
        for doc in re.split(r"(?m)^---[ \t]*$", source):
            actions = []
            for action in re.finditer(r"{{-?(.*?)-?}}", doc, flags=re.S):
                # A quoted example or a string passed to printf is not a reference.
                code = re.sub(r'"(?:\\.|[^"\\])*"|`[^`]*`', '""', action[1]).strip()
                actions.append((action.start(), code))
            outer = open_blocks
            for _, code in actions:
                open_blocks += bool(_OPEN.match(code)) - (code == "end")
            kind = re.search(r"""(?m)^kind:\s*["']?(\w+)["']?\s*$""", doc)
            if not kind:
                continue
            blocks = [a for a in actions if a[0] < kind.start() and _BLOCK.match(a[1])]
            # An enable switch counts only as the one direct gate before `kind:`.
            # Any else, end, outer block or and/or condition leaves the intent unresolved.
            gate = (
                blocks[0]
                if not outer and len(blocks) == 1 and _GATE.fullmatch(blocks[0][1])
                else None
            )
            for start, code in actions:
                for path in _REF.findall(code):
                    found.append((kind[1], path, (start, code) == gate))
        for kind_name, path, is_gate in found:
            # A file that does not close every block cannot be read; leave its gates out.
            if is_gate and (open_blocks or hidden):
                continue
            if is_gate or not path.endswith((".enabled", ".create")):
                refs[kind_name].add(path)
    return refs


def _declared(values: yaml.Node | None, path: str, tag: str) -> bool:
    # Walk only referenced keys. Do not interpolate defaults into output or diagnostics.
    for key in path.split("."):
        if not isinstance(values, yaml.MappingNode):
            return False
        matches = [v for k, v in values.value if k.value == key]
        if len(matches) != 1:
            return False
        values = matches[0]
    return values is not None and values.tag == f"tag:yaml.org,2002:{tag}"


def _review(choices: dict[str, list[str]], interactive: bool) -> dict[str, str]:
    if not choices:
        return {}
    print("Ambiguous mappings remain unsupported unless confirmed:", file=sys.stderr)
    for name, paths in choices.items():
        print(f"  {name}: {', '.join(paths)}", file=sys.stderr)
    if not interactive:
        return {}
    try:
        answer = input("Confirm mappings (space-separated intent=path, Enter to leave gaps): ")
    except EOFError:
        return {}
    selected: dict[str, str] = {}
    for pair in answer.split():
        name, _, path = pair.partition("=")
        if name in selected or path not in choices.get(name, []):
            raise ValueError("select at most one listed path per ambiguous intent")
        selected[name] = path
    return selected


def draft_values_map(chart: Path, *, interactive: bool = False) -> str:
    chart = chart.resolve()
    file = chart / "values.yaml"
    if not file.resolve().is_relative_to(chart):
        raise ValueError("values.yaml escapes the chart")
    try:
        values = yaml.compose(file.read_text(), Loader=yaml.SafeLoader) if file.exists() else None
        refs = _references(chart)
    except (OSError, UnicodeError, yaml.YAMLError) as exc:
        raise ValueError("cannot read chart values.yaml or templates") from exc
    if values is not None and not isinstance(values, yaml.MappingNode):
        raise ValueError("expected one mapping in values.yaml")

    candidates: dict[str, list[str]] = {}
    for name, (kinds, suffixes, tag) in _RULES.items():
        candidates[name] = sorted(
            {
                path
                for kind in kinds
                for path in refs.get(kind, set())
                if any(path == s or path.endswith("." + s) for s in suffixes)
                and _declared(values, path, tag)
            }
        )
    choices = {name: paths for name, paths in candidates.items() if len(paths) > 1}
    confirmed = _review(choices, interactive)
    intents: dict[str, dict[str, str | bool]] = {}
    unsupported = []
    for name, paths in candidates.items():
        kinds, suffixes, tag = _RULES[name]
        if len(paths) == 1 or name in confirmed:
            intents[name] = {"path": confirmed.get(name, paths[0])}
            if tag == "bool":
                intents[name]["value"] = True
            continue
        if paths:
            reason = "ambiguous paths: " + ", ".join(paths)
        elif not any(kind in refs for kind in kinds):
            reason = "no " + "/".join(kinds) + " template found"
        else:
            reason = "no matching " + " or ".join(suffixes) + " in values.yaml and templates"
        unsupported.append({"intent": name, "reason": reason})
    return yaml.safe_dump(
        {"schema_version": 1, "intents": intents, "unsupported": unsupported}, sort_keys=False
    )


if __name__ == "__main__":
    try:
        sys.stdout.write(draft_values_map(Path(sys.argv[1])))
    except ValueError as error:
        sys.exit(f"ERROR: {error}")
