# Scenario schema reference

The canonical JSON Schema lives at `engine/templates/scenario.schema.json`
in the bundled engine (a copy of the original at
`engine/templates/scenario.schema.json` in the repo root).

See also `docs/scenario-authoring.md` in the canonical engine repo for
the human-readable walk-through with examples.

## Scenario packs (v2)

Use `capabilities` for integrations and `configurations` for chart settings.
Each list is optional. List the packs in the required order.

```yaml
id: secure-ingress
product: {chart: ./chart, release: app, namespace: app}
capabilities:
  - ref: certificates/cert-manager
  - ref: ingress-controllers/nginx
configurations:
  - ref: security-context/restricted
asserts: []
```

Each entry has one field, `ref`. Use `category/name`. Start each part with
a lowercase letter or digit. Use only lowercase letters, digits and hyphens.
The deprecated v1 strings `integration` and `capability` can appear together.
They correspond to `capabilities` and `configurations`, respectively.

Without pack references, include `cluster` and at least one assertion.
With a pack reference, you can omit `cluster` and use an empty `asserts`
list. The schema checks the references only for syntax. Use the scenario
sweep to validate the packs and check for duplicate Helm release names
in the same namespace. This check includes the product release.

With `--preinstall-only`, the installer applies `cluster.preinstall` first.
It then applies each pack's prerequisites in declaration order across
both lists. For a full run, supply the cluster, preinstalls, values and
assertions explicitly and remove the pack references.

## Provenance field (`generated_by`)

Scenarios produced by this skill MUST set:

```yaml
generated_by:
  by: helm-testgrid-matrix-skill
  integration: <name>              # e.g. cert-manager
  at: <ISO-8601 UTC>
  skill_version: "0.1.0"
```

The dashboard filters / tags scenarios by `generated_by.by` so
hand-authored scenarios and skill-generated ones can be distinguished.

## Lifecycle of a generated scenario

1. **Skill writes it** with `generated_by: { by: helm-testgrid-matrix-skill, … }`
2. **User edits it by hand** to refine / harden. As soon as a human edits
   it, drop the `generated_by` block (or set `by: hand-authored`). Don't
   pretend the LLM "owns" code the human has revised.
3. **User promotes it** by changing tags from `[nightly,
   customer-replica]` to include `pr-subset`. Skill doesn't auto-promote.
