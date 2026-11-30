#!/usr/bin/env bash
set -euo pipefail

# http-root.sh: port-forward the main Service, curl the root endpoint,
# and verify HTTP 200 + nginx welcome text.

# Clean up port-forward on exit
cleanup() {
  if [[ -n "${PF_PID:-}" ]] && kill -0 "$PF_PID" 2>/dev/null; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Find a free local port
find_free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("", 0)); print(s.getsockname()[1]); s.close()'
}

LOCAL_PORT=$(find_free_port)
SERVICE_NAME="$RELEASE"

echo "Starting port-forward to $SERVICE_NAME on local port $LOCAL_PORT..."
kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" port-forward "svc/$SERVICE_NAME" "$LOCAL_PORT:80" &
PF_PID=$!

# Wait for port-forward to start (retry curl a few times)
max_attempts=10
attempt=0
while ((attempt < max_attempts)); do
  if curl -fsS --max-time 2 "http://localhost:$LOCAL_PORT/" >/dev/null 2>&1; then
    break
  fi
  attempt=$((attempt + 1))  # ((attempt++)) returns 1 at 0 and trips set -e
  sleep 1
done

if ((attempt == max_attempts)); then
  echo "ERROR: port-forward did not start within $max_attempts seconds"
  exit 1
fi

# Check HTTP 200 and nginx welcome text
response=$(curl -fsS --max-time 10 "http://localhost:$LOCAL_PORT/")
if ! echo "$response" | grep -q "Welcome to nginx"; then
  echo "ERROR: expected nginx welcome text, got: $response"
  exit 1
fi

echo "PASS: HTTP 200 received with nginx welcome text"
