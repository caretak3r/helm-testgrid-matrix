#!/usr/bin/env bash
# kube-proxy.sh — start `kubectl proxy` for asserts that call a Service through the
# API server. Source it after defining fail() and the helpers=() array; the caller's
# cleanup trap must kill every PID in helpers. No side effects on source.
#
#   start_kube_proxy <log-file>   sets proxy_port, appends the proxy PID to helpers
#   proxy_url <ns> <svc:port> <path>   prints the Service proxy URL

start_kube_proxy() {
  local log=$1 pid _
  kubectl --context "$KUBE_CONTEXT" proxy --port=0 > "$log" 2>&1 &
  pid=$!
  helpers+=("$pid")
  proxy_port=
  for _ in {1..100}; do
    kill -0 "$pid" 2>/dev/null || fail "kubectl proxy exited"
    proxy_port=$(sed -nE 's/^Starting to serve on 127\.0\.0\.1:([0-9]+).*/\1/p' "$log")
    [[ -z $proxy_port ]] || return 0
    sleep 0.1
  done
  fail "kubectl proxy did not start"
}

proxy_url() {
  printf 'http://127.0.0.1:%s/api/v1/namespaces/%s/services/%s/proxy%s' "$proxy_port" "$1" "$2" "$3"
}
