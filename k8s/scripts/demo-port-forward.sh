#!/usr/bin/env bash
# Port-forward alternative to the Ingress: reach the Service directly, with no
# ingress controller involved. Useful for debugging ("is it the app or the
# ingress?") and on clusters that have no ingress controller at all.
#
#   k8s/scripts/demo-port-forward.sh
#   EVIDENCE_DIR=docs/evidence/kubernetes k8s/scripts/demo-port-forward.sh
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need kubectl curl

LOCAL_PORT=${LOCAL_PORT:-18090}

demo() {
  echo "### Port-forward alternative (no Ingress involved)"
  printf '\n$ kubectl -n %s port-forward svc/%s %s:80 &\n' "$NS" "$DEPLOY" "$LOCAL_PORT"
  command kubectl --context "$CTX" -n "$NS" port-forward "svc/$DEPLOY" "${LOCAL_PORT}:80" &
  local pf=$!
  trap 'kill $pf 2>/dev/null || true' EXIT
  # Wait for the tunnel to accept connections.
  for _ in $(seq 20); do
    curl -s -o /dev/null "http://127.0.0.1:${LOCAL_PORT}/health" && break
    sleep 0.5
  done
  run curl -sS -i "http://127.0.0.1:${LOCAL_PORT}/"
  run curl -sS "http://127.0.0.1:${LOCAL_PORT}/health"
  kill "$pf"; wait "$pf" 2>/dev/null || true
  trap - EXIT
}

if [ -n "${EVIDENCE_DIR:-}" ]; then
  mkdir -p "$EVIDENCE_DIR"
  demo 2>&1 | tee "$EVIDENCE_DIR/port-forward.txt"
else
  demo
fi
