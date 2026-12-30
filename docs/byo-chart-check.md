# BYO Chart Check

The `helm-testgrid-matrix check` command runs your chart with custom values and runs executable test scripts to verify behavior. Use this command as a pre-staging CI gate to prove chart changes work before you deploy them.

## Inputs and outputs

**Inputs:**

- **Chart**: a local chart directory or OCI reference
- **Values files** (optional): one or more values files applied in order
- **Success manifest**: a YAML file that lists test scripts to run

**Outputs:**

- **Exit code**: 0 (all tests PASS), 1 (any test fails), or 2 (invalid input)
- **Result YAML**: per-test status and log paths
- **Test logs**: one file per test in the artifacts directory

## CLI usage

```bash
helm-testgrid-matrix check CHART \
  [-f/--values FILE]... \
  --success FILE \
  [--release NAME] \
  [--namespace NS] \
  [--k8s-version V] \
  [--keep-cluster] \
  [--reports-dir DIR]
```

**Options:**

- `CHART`: path to a local chart directory or an `oci://` reference
- `-f`, `--values FILE`: values file (you can pass this option multiple times; files are applied in order)
- `--success FILE`: path to the success manifest (required)
- `--release NAME`: Helm release name (default: chart name slug)
- `--namespace NS`: Kubernetes namespace (default: the release name)
- `--k8s-version V`: Kubernetes version for the kind cluster (default: from engine defaults)
- `--keep-cluster`: keep the kind cluster running after tests complete
- `--reports-dir DIR`: directory where test results are written (default: `reports/` in the current directory; keep it outside the chart directory, or `helm package` ships the reports)

## Success manifest reference (v1)

The success manifest is a YAML file with this structure:

```yaml
success:
  tests:
    test_name_1: ./path/to/script1.sh
    test_name_2: ./path/to/script2.sh
```

**Rules:**

- **Top level**: the file must have exactly one top-level key named `success`, which contains a `tests` map
- **Test names**: must match the regex `^[a-z0-9][a-z0-9_-]{0,62}$`
- **Script paths**: relative to the directory that contains the success manifest; absolute paths are allowed
- **Executability**: all referenced scripts must exist and be executable

**Example:**

```yaml
success:
  tests:
    http_root: ./scripts/http-root.sh
    replicas_ready: ./scripts/replicas-ready.sh
```

### Example for a chart made with `helm create`

This manifest and script passed in a live run on a chart made with `helm create myapp`. The script finds the Deployment by label, so it does not depend on the Deployment name.

```yaml
# success.yaml
success:
  tests:
    deploy_exists: ./scripts/http-root.sh
```

```bash
#!/bin/bash
# scripts/http-root.sh (make it executable: chmod +x)
kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" get deploy -l app.kubernetes.io/instance="$RELEASE" -o name | grep -q deployment
```

```bash
helm-testgrid-matrix check ./myapp --success success.yaml
```

If your script uses the Deployment name, note the naming rule. A chart from `helm create` names the Deployment `<release>` when the release name contains the chart name. The default release is `myapp`, so the Deployment is `myapp`, not `myapp-myapp`.

## Test script environment contract

Each test script runs with these environment variables set:

| Variable | Description |
|----------|-------------|
| `RELEASE` | Helm release name |
| `NAMESPACE` | Kubernetes namespace |
| `KUBECONFIG` | Path to the kubeconfig file for the test cluster. In a parallel profile run it is a private copy that holds only the test cluster's context, as the current context. It is removed when the run ends. |
| `KUBE_CONTEXT` | Kubernetes context name for the test cluster |
| `PROJECT_DIR` | Absolute path to the directory that contains the success manifest |
| `REPORT_DIR` | Directory where the test run results are written |
| `ARTIFACTS_DIR` | Directory where test artifacts (logs, manifests) are stored |
| `ASSERT_NAME` | Name of the current test |

**Script requirements:**

- Exit 0 for PASS, non-zero for FAIL
- Use `kubectl --context "$KUBE_CONTEXT"` for all kubectl commands
- Use `-n "$NAMESPACE"` for namespaced resources
- Bound your own waits (use `--timeout` with kubectl, bounded retry loops)
- Clean up resources you create (use `trap` for port-forwards and temporary files)

## Exit codes

- **0**: all tests passed
- **1**: any test failed or the result file is missing or cannot be parsed
- **2**: invalid input (bad arguments, missing files, schema validation failure) detected before any cluster work

## Checks that always run first

Before your test scripts run, the check command runs these built-in assertions:

1. `helm-status-deployed`: verifies the Helm release reached `deployed` status
2. `pods-ready`: waits for all pods to become ready

Your test scripts run also when a built-in check fails. The command then exits 1.

## Artifact locations

Test results are written to `<reports-dir>/byo-<release>-<timestamp>/`:

- `scenario.yaml`: the generated scenario that was run
- `scenario-byo-<release>-<timestamp>/result.yaml`: top-level `status:` and `asserts:` list
- `scenario-byo-<release>-<timestamp>/artifacts/logs/assert-<i>-<name>.log`: one log file per test

The `<timestamp>` in these names (`YYYYmmdd-HHMMSS`) is UTC. Directories that an
older version wrote can have a local time in the name.

The test script names or types become the `<name>` in the log filename.

## What v1 does not support

This version does not include:

- Per-test timeouts (each script must bound its own waits; use the CI job timeout as the last limit)
- JUnit XML output
- `--set` overrides (use a values file instead)
- Existing cluster reuse (the check command creates a fresh kind cluster for each run)

## GitHub Actions example

This job shows how to run the check command before a staging deploy:

```yaml
jobs:
  pre-staging-check:
    runs-on: ubuntu-latest
    env:
      ENGINE_REPO: yourorg/helm-testgrid-matrix
      # REQUIRED: a full engine commit SHA until releases ship
      # (see ci-integration.md "Wiring it up").
      ENGINE_REF:  REPLACE_WITH_ENGINE_COMMIT_SHA
    steps:
      - name: Checkout chart repo
        uses: actions/checkout@v4

      - name: Checkout helm-testgrid-matrix engine
        uses: actions/checkout@v4
        with:
          repository: ${{ env.ENGINE_REPO }}
          ref: ${{ env.ENGINE_REF }}
          path: testgrid-engine

      - name: Install kind
        run: |
          curl -fsSLo kind https://kind.sigs.k8s.io/dl/v0.27.0/kind-linux-amd64
          sudo install -m 0755 kind /usr/local/bin/kind

      - name: Install kubectl
        uses: azure/setup-kubectl@v4

      - name: Install Helm
        uses: azure/setup-helm@v4

      - name: Install yq
        run: |
          curl -fsSLo yq https://github.com/mikefarah/yq/releases/download/v4.54.1/yq_linux_amd64
          sudo install -m 0755 yq /usr/local/bin/yq

      - name: Install uv
        uses: astral-sh/setup-uv@v5

      - name: Install helm-testgrid-matrix CLI
        run: uv sync --project testgrid-engine/engine/testgrid

      - name: Run BYO chart check
        run: |
          uv run --project testgrid-engine/engine/testgrid helm-testgrid-matrix check \
            ./chart \
            -f ci/values-staging.yaml \
            --success ci/success.yaml \
            --reports-dir reports

      - name: Upload test reports
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: byo-check-reports
          path: reports/

  deploy-staging:
    needs: pre-staging-check
    runs-on: ubuntu-latest
    steps:
      # deploy steps here
```

## Example

See `examples/byo-chart/` for a complete working example with the sample product chart.
