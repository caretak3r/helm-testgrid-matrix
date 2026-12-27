#!/usr/bin/env bats
# kind-exclusive-network.bats — the exclusive Docker network of a MetalLB cluster
# (bead helm-testgrid-matrix-kwj).
#
# cluster-up.sh creates a labelled bridge named after the cluster, cluster-down.sh
# removes only that bridge, and run-scenario.sh asks for it only when the scenario
# installs MetalLB. Hermetic: stubs for kind, docker, kubectl and helm; the docker
# stub keeps its networks in $NETS (one "name owner created-by subnet" row each).

setup() {
  bats_require_minimum_version 1.5.0
  command -v jq >/dev/null || skip "jq required"
  command -v yq >/dev/null || skip "yq required"
  SCRIPTS_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  BASH_CMD="$(command -v bash)"
  [ -x /opt/homebrew/bin/bash ] && BASH_CMD=/opt/homebrew/bin/bash

  BIN="$BATS_TEST_TMPDIR/bin"
  LOG="$BATS_TEST_TMPDIR/calls"
  NETS="$BATS_TEST_TMPDIR/nets"
  CLUSTERS="$BATS_TEST_TMPDIR/clusters"
  mkdir "$BIN"
  : > "$LOG"; : > "$NETS"; : > "$CLUSTERS"
  export LOG NETS CLUSTERS
  export CLUSTER_NAME=helm-testgrid-matrix-bats-net PROVIDER=kind K8S_VERSION=v1.30.0
  unset CTS_REQUIRE_FRESH CTS_NO_CONTEXT_RESTORE CTS_CNI KIND_CONFIG PROJECT_DIR \
    KIND_EXPERIMENTAL_DOCKER_NETWORK CTS_KIND_EXCLUSIVE_NETWORK CTS_PROFILE_NAMESPACE
  export KIND_CREATE_FAIL=0 NET_RM_FAIL=0 NEW_SUBNET=172.30.0.0/16

  for tool in jq dirname grep cat mv; do ln -s "$(command -v "$tool")" "$BIN/$tool"; done
  printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
  chmod +x "$BIN/sleep"

  cat > "$BIN/stub" <<'STUB'
#!/bin/bash
cmd="${0##*/} $*"
printf '%s\n' "$cmd" >> "$LOG"
case "$cmd" in
  "kind get clusters") cat "$CLUSTERS" ;;
  "kind create cluster "*)
    echo "kind net=${KIND_EXPERIMENTAL_DOCKER_NETWORK:-unset}" >> "$LOG"
    [ "$KIND_CREATE_FAIL" = 0 ] || exit 1
    echo "$CLUSTER_NAME" >> "$CLUSTERS" ;;
  "kind delete cluster --name "*)
    grep -vx -- "$4" "$CLUSTERS" > "$CLUSTERS.new" || true
    mv "$CLUSTERS.new" "$CLUSTERS" ;;
  "docker info"|"kubectl get nodes"|"kubectl config use-context "*) ;;
  "kubectl config current-context") echo original ;;
  "docker network inspect --format "*)
    name="${@: -1}"
    row=$(grep -E "^$name " "$NETS") || exit 1
    read -r _ owner by subnet <<< "$row"
    case "$4" in
      *IPAM*) echo "$subnet " ;;
      *) echo "${owner#-}/${by#-}" ;;
    esac ;;
  "docker network create "*)
    echo "${@: -1} ${4#*=} ${6#*=} $NEW_SUBNET" >> "$NETS" ;;
  "docker network rm "*)
    [ "$NET_RM_FAIL" = 0 ] || exit 1
    grep -vE "^$3 " "$NETS" > "$NETS.new" || true
    mv "$NETS.new" "$NETS" ;;
  *) echo "Unexpected call: $cmd" >&2; exit 99 ;;
esac
STUB
  chmod +x "$BIN/stub"
  for tool in kind docker kubectl; do ln -s stub "$BIN/$tool"; done
}

up()   { run env "PATH=$BIN" "$BASH_CMD" "$SCRIPTS_DIR/cluster-up.sh"; }
down() { run env "PATH=$BIN" "$BASH_CMD" "$SCRIPTS_DIR/cluster-down.sh"; }
net_calls() { grep -c '^docker network ' "$LOG" || true; }

# seed_net NAME OWNER CREATED_BY: "-" stands for an absent label.
seed_net() { echo "$1 $2 $3 172.31.0.0/16" >> "$NETS"; }

# ---- cluster-up.sh ----

@test "cluster-up: exclusive network is created with both labels before kind starts" {
  CTS_KIND_EXCLUSIVE_NETWORK=1 up
  [ "$status" -eq 0 ]
  [ "$(cat "$NETS")" = "$CLUSTER_NAME $CLUSTER_NAME engine 172.30.0.0/16" ]
  create_line=$(grep -n '^docker network create ' "$LOG" | cut -d: -f1)
  kind_line=$(grep -n '^kind create cluster ' "$LOG" | cut -d: -f1)
  [ "$create_line" -lt "$kind_line" ]
  grep -Fx "docker network create --label helm-testgrid-matrix.owner=$CLUSTER_NAME --label helm-testgrid-matrix.created-by=engine $CLUSTER_NAME" "$LOG"
  grep -Fx "kind net=$CLUSTER_NAME" "$LOG"
}

@test "cluster-up: a cluster that needs no exclusive network gets no network call" {
  up
  [ "$status" -eq 0 ]
  [ "$(net_calls)" -eq 0 ]
  grep -Fx 'kind net=unset' "$LOG"
}

@test "cluster-up: an existing cluster is reused without a network call" {
  echo "$CLUSTER_NAME" > "$CLUSTERS"
  CTS_KIND_EXCLUSIVE_NETWORK=1 up
  [ "$status" -eq 0 ]
  [ "$(net_calls)" -eq 0 ]
}

@test "cluster-up: a failed kind create removes the network it made" {
  KIND_CREATE_FAIL=1 CTS_KIND_EXCLUSIVE_NETWORK=1 up
  [ "$status" -ne 0 ]
  [ ! -s "$NETS" ]
  grep -Fx "docker network rm $CLUSTER_NAME" "$LOG"
}

@test "cluster-up: a same-named network without the owner label is refused and kept" {
  seed_net "$CLUSTER_NAME" - -
  CTS_KIND_EXCLUSIVE_NETWORK=1 up
  [ "$status" -ne 0 ]
  [[ "$output" == *"not owned by cluster"* ]]
  [ "$(wc -l < "$NETS")" -eq 1 ]
  run -1 grep '^kind create ' "$LOG"
  run -1 grep '^docker network rm ' "$LOG"
}

@test "cluster-up: a network the caller made with the owner label is used and kept after a failure" {
  seed_net "$CLUSTER_NAME" "$CLUSTER_NAME" -
  KIND_CREATE_FAIL=1 CTS_KIND_EXCLUSIVE_NETWORK=1 up
  [ "$status" -ne 0 ]
  run -1 grep '^docker network \(create\|rm\) ' "$LOG"
  [ "$(wc -l < "$NETS")" -eq 1 ]
}

@test "cluster-up: a subnet the probe cannot read is removed and fails the start" {
  NEW_SUBNET=192.168.16.0/20 CTS_KIND_EXCLUSIVE_NETWORK=1 up
  [ "$status" -ne 0 ]
  [[ "$output" == *"192.168.16.0/20"* ]]
  [ ! -s "$NETS" ]
  run -1 grep '^kind create ' "$LOG"
}

# ---- cluster-down.sh ----

@test "cluster-down: removes the engine-made network with its cluster" {
  echo "$CLUSTER_NAME" > "$CLUSTERS"
  seed_net "$CLUSTER_NAME" "$CLUSTER_NAME" engine
  down
  [ "$status" -eq 0 ]
  [ ! -s "$NETS" ]
  [ ! -s "$CLUSTERS" ]
}

@test "cluster-down: removes a leftover network when the cluster is already gone" {
  seed_net "$CLUSTER_NAME" "$CLUSTER_NAME" engine
  down
  [ "$status" -eq 0 ]
  [ ! -s "$NETS" ]
}

@test "cluster-down: removes no network that lacks this cluster's owner label or the engine label" {
  seed_net kind - -
  seed_net "$CLUSTER_NAME" - -
  seed_net helm-testgrid-matrix-other helm-testgrid-matrix-other engine
  down
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$NETS")" -eq 3 ]
  run -1 grep '^docker network rm ' "$LOG"

  : > "$LOG"
  : > "$NETS"
  seed_net "$CLUSTER_NAME" "$CLUSTER_NAME" -
  down
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$NETS")" -eq 1 ]
  run -1 grep '^docker network rm ' "$LOG"
}

@test "cluster-down: a network that cannot be removed fails the teardown" {
  seed_net "$CLUSTER_NAME" "$CLUSTER_NAME" engine
  NET_RM_FAIL=1 down
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not remove Docker network"* ]]
}

# ---- run-scenario.sh: which scenarios ask for the network ----

# A hermetic engine: the real run-scenario.sh with a cluster-up stub that records
# what the runner exports.
rs_setup() {
  WORK_DIR="$BATS_TEST_TMPDIR/rs"
  FAKE="$WORK_DIR/engine/scripts"
  mkdir -p "$FAKE/lib" "$WORK_DIR/bin" "$WORK_DIR/project/chart" "$WORK_DIR/project/chart-test/asserts"
  cp "$SCRIPTS_DIR/run-scenario.sh" "$FAKE/"
  for f in "$SCRIPTS_DIR/lib/"*; do ln -sf "$f" "$FAKE/lib/$(basename "$f")"; done
  ln -sfn "$SCRIPTS_DIR/../asserts" "$WORK_DIR/engine/asserts"
  printf '#!/usr/bin/env bash\necho "up flag=${CTS_KIND_EXCLUSIVE_NETWORK:-unset} net=${KIND_EXPERIMENTAL_DOCKER_NETWORK:-unset}" >> "$LOG"\n' > "$FAKE/cluster-up.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE/apply-scenario.sh"
  printf '#!/usr/bin/env bash\necho down >> "$LOG"\n' > "$FAKE/cluster-down.sh"
  chmod +x "$FAKE"/*.sh
  for t in kubectl helm docker; do printf '#!/usr/bin/env bash\n[ "${1:-}" = show ] && echo "{}"\nexit 0\n' > "$WORK_DIR/bin/$t"; done
  printf '#!/usr/bin/env bash\n[ "${1:-}" = version ] && echo 0.31.0\nexit 0\n' > "$WORK_DIR/bin/kind"
  chmod +x "$WORK_DIR/bin"/*
  echo "schema_version: 1" > "$WORK_DIR/project/helm-testgrid-matrix.yaml"
  printf 'apiVersion: v2\nname: fake\nversion: 0.1.0\n' > "$WORK_DIR/project/chart/Chart.yaml"
  printf '#!/usr/bin/env bash\necho "ASSERTION_RESULT: PASS"\n' > "$WORK_DIR/project/chart-test/asserts/char-probe.sh"
  chmod +x "$WORK_DIR/project/chart-test/asserts/char-probe.sh"
}

# rs_run PROVIDER CHART: run a scenario whose only preinstall is a helm chart CHART.
rs_run() {
  rs_setup
  cat > "$WORK_DIR/scenario.yaml" <<EOF
id: net-probe
cluster:
  provider: $1
  preinstall:
    - kind: helm
      chart: $2
      release: addon
      namespace: addon
product: { chart: ./chart, release: fake, namespace: default }
asserts:
  - type: char-probe
EOF
  run env PATH="$WORK_DIR/bin:$PATH" PROJECT_DIR="$WORK_DIR/project" REPORTS_DIR="$WORK_DIR/reports" \
    CLUSTER_NAME=helm-testgrid-matrix-bats-net KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 \
    "$BASH_CMD" "$FAKE/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

@test "run-scenario: a MetalLB scenario starts its cluster with the exclusive network" {
  rs_run kind metallb/metallb
  [ "$status" -eq 0 ]
  grep -Fx "up flag=1 net=helm-testgrid-matrix-bats-net" "$LOG"
}

@test "run-scenario: a MetalLB chart from an OCI path asks for the network too" {
  rs_run kind oci://registry.example/charts/metallb
  [ "$status" -eq 0 ]
  grep -Fx "up flag=1 net=helm-testgrid-matrix-bats-net" "$LOG"
}

@test "run-scenario: a scenario without MetalLB asks for no network, whatever the caller exported" {
  CTS_KIND_EXCLUSIVE_NETWORK=1 rs_run kind jetstack/cert-manager
  [ "$status" -eq 0 ]
  grep -Fx "up flag=unset net=unset" "$LOG"
}

@test "run-scenario: a MetalLB scenario on another provider asks for no network" {
  rs_run minikube metallb/metallb
  [ "$status" -eq 0 ]
  grep -Fx "up flag=unset net=unset" "$LOG"
}
