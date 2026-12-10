#!/usr/bin/env bats
# Hermetic tests for chart-test/assertions/f5-nginx-ingress-live.sh.
# kubectl, curl and openssl are stubs; kubectl exec runs the curl stub, which
# answers like an F5 NGINX Ingress Controller configured by the STUB_* knobs.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/f5-nginx-ingress-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  STUB_LOG="${WORK_DIR}/commands.log"
  mkdir -p "${STUB_DIR}" "${WORK_DIR}/artifacts"
  : > "${STUB_LOG}"
  export STUB_LOG PATH="${STUB_DIR}:${PATH}"
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export RELEASE=storefront NAMESPACE=storefront KUBE_CONTEXT=kind-helm-testgrid-matrix-ingress-t
  export F5_NIC_ATTEMPTS=2 F5_NIC_SLEEP_SECONDS=0

  cat > "${STUB_DIR}/openssl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "rand" ] && printf '%s\n' 0badc0de
STUB

  cat > "${STUB_DIR}/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
host="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -H) shift; host="${1#Host: }" ;;
    -w|--max-time) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
path="/${url#http://*/}"
case "${host}" in
  storefront.example.test)
    if [ "${STUB_REWRITE:-honored}" = "honored" ]; then
      upstream="/${path#/shop/}"
    else
      upstream="${path}"
    fi
    printf 'storefront uri=%s\n\n%s' "${upstream}" "${STUB_PRODUCT_STATUS:-200}" ;;
  control-*.f5nic.test)
    printf 'storefront uri=%s\n\n200' "${path}" ;;
  *)
    printf '<html>404 Not Found</html>\n\n%s' "${STUB_UNKNOWN_STATUS:-404}" ;;
esac
STUB

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
args="$*"
if [[ "${args}" == *" exec "* ]]; then
  while [ "$1" != "--" ]; do shift; done
  shift
  exec "$@"
elif [[ "${args}" == *"get ingressclass nginx"* ]]; then
  printf '%s' "${STUB_CLASS_CONTROLLER-nginx.org/ingress-controller}"
elif [[ "${args}" == *" wait pod"* ]]; then
  :
elif [[ "${args}" == *"get deploy nginx-ingress-controller"* && "${args}" == *" -o json" ]]; then
  printf '%s\n' '{"metadata":{"labels":{"helm.sh/chart":"nginx-ingress-2.9.2"}},"spec":{"template":{"spec":{"containers":[{"image":"nginx/nginx-ingress:5.8.2"}]}}}}'
elif [[ "${args}" == *"get deploy nginx-ingress-controller"* ]]; then
  printf '%s' "${STUB_CTRL_IMAGE-nginx/nginx-ingress:5.8.2}"
elif [[ "${args}" == *"get ingress storefront"* ]]; then
  [ "${STUB_NO_INGRESS:-0}" = "0" ] || exit 1
  jq -n --arg rw "${STUB_REWRITES-serviceName=storefront rewrite=/}" --arg cls "${STUB_ING_CLASS-nginx}" '{
    metadata: {name: "storefront", annotations: (if $rw == "" then {} else {"nginx.org/rewrites": $rw} end)},
    spec: {ingressClassName: $cls, rules: [{host: "storefront.example.test", http: {paths: [{
      path: "/shop/", pathType: "Prefix",
      backend: {service: {name: "storefront", port: {name: "http"}}}}]}}]}}'
elif [[ "${args}" == *"get events"* ]]; then
  if [[ "${args}" == *"involvedObject.name=storefront,"* && "${STUB_PRODUCT_EVENT:-1}" = "0" ]]; then
    exit 0
  fi
  printf 'AddedOrUpdated'
elif [[ "${args}" == *" apply -f -"* ]]; then
  cat > "${STUB_LOG}.applied"
elif [[ "${args}" == *" run f5nic-client-"* || "${args}" == *" delete "* ]]; then
  :
else
  printf 'unhandled kubectl %s\n' "${args}" >&2
  exit 1
fi
STUB
  chmod +x "${STUB_DIR}"/*
}

teardown() {
  rm -rf "${WORK_DIR}"
}

@test "f5 probe: PASSes when routing, rewrite and host isolation are all observed" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: routed-rewritten: Host storefront.example.test GET /shop/f5nic-0badc0de -> 200 'storefront uri=/f5nic-0badc0de'"* ]]
  [[ "${output}" == *"PASS: control-unrewritten"*"'storefront uri=/shop/f5nic-0badc0de'"* ]]
  [[ "${output}" == *"PASS: unknown-host"*"-> 404"* ]]
  [ -f "${ARTIFACTS_DIR}/f5-nginx-ingress/routed-rewritten.txt" ]
  [ -f "${ARTIFACTS_DIR}/f5-nginx-ingress/control-unrewritten.txt" ]
  [ -f "${ARTIFACTS_DIR}/f5-nginx-ingress/product-ingress.json" ]
  run jq -r .controllerImage "${ARTIFACTS_DIR}/f5-nginx-ingress/versions.json"
  [ "${output}" = "nginx/nginx-ingress:5.8.2" ]
}

@test "f5 probe: control Ingress has no annotations and reuses the product backend" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  run grep -c 'nginx.org/' "${STUB_LOG}.applied"
  [ "${output}" -eq 0 ]
  run grep -c 'name: f5nic-control-0badc0de' "${STUB_LOG}.applied"
  [ "${output}" -eq 1 ]
  run grep -c 'host: control-0badc0de.f5nic.test' "${STUB_LOG}.applied"
  [ "${output}" -eq 1 ]
}

@test "f5 probe: deletes only its own client pod and control Ingress by exact name" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  run grep -c ' delete ' "${STUB_LOG}"
  [ "${output}" -eq 2 ]
  run grep -c 'delete ingress f5nic-control-0badc0de ' "${STUB_LOG}"
  [ "${output}" -eq 1 ]
  run grep -c 'delete pod f5nic-client-0badc0de ' "${STUB_LOG}"
  [ "${output}" -eq 1 ]
}

@test "f5 probe: FAILs when the annotation is silently ignored" {
  STUB_REWRITE=ignored run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: routed-rewritten"*"'storefront uri=/shop/f5nic-0badc0de'"* ]]
}

@test "f5 probe: FAILs when the product route returns a non-200 status" {
  STUB_PRODUCT_STATUS=502 run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: routed-rewritten"*"-> 502"* ]]
}

@test "f5 probe: FAILs when an unknown Host is served instead of 404" {
  STUB_UNKNOWN_STATUS=200 run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: unknown-host"* ]]
}

@test "f5 probe: FAILs when IngressClass nginx belongs to another controller" {
  STUB_CLASS_CONTROLLER=k8s.io/ingress-nginx run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: IngressClass nginx controller is 'k8s.io/ingress-nginx'"* ]]
}

@test "f5 probe: FAILs when the controller image is not F5 NGINX Ingress" {
  STUB_CTRL_IMAGE=registry.k8s.io/ingress-nginx/controller:v1.15.1 run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not nginx/nginx-ingress"* ]]
}

@test "f5 probe: FAILs when the product Ingress is missing" {
  STUB_NO_INGRESS=1 run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: product Ingress storefront/storefront not found"* ]]
}

@test "f5 probe: FAILs when nginx.org/rewrites is absent" {
  STUB_REWRITES="" run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: nginx.org/rewrites is 'unset'"* ]]
}

@test "f5 probe: FAILs when the Ingress uses another class" {
  STUB_ING_CLASS=traefik run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ingressClassName is 'traefik'"* ]]
}

@test "f5 probe: FAILs when the controller never accepts the product Ingress" {
  STUB_PRODUCT_EVENT=0 run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"no AddedOrUpdated event from the controller for Ingress storefront/storefront"* ]]
  run grep -c ' run f5nic-client-' "${STUB_LOG}"
  [ "${output}" -eq 0 ]
}

@test "f5 probe: FAILs without an artifacts directory" {
  ARTIFACTS_DIR="${WORK_DIR}/missing" run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ARTIFACTS_DIR must point"* ]]
}
