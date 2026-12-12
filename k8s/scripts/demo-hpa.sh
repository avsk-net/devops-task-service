#!/usr/bin/env bash
# HPA demo: generate CPU load inside the cluster and watch the Deployment scale
# out, then (after the load stops) scale back in after the stabilization window.
#
#   k8s/scripts/demo-hpa.sh
#   EVIDENCE_DIR=docs/evidence/kubernetes k8s/scripts/demo-hpa.sh
#
# Load: fortio (pinned image) with 32 concurrent connections and no QPS cap
# (-qps 0) for 90s, aimed at the Service from a separate namespace, so it
# exercises Service load balancing and the pods' CPU, not the ingress.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need kubectl

K=(kubectl -n "$NS")
LOAD_NS=loadgen
LOAD_SECONDS=90
SAMPLE=10                 # seconds between samples
MAX_WAIT_AFTER=300        # give up waiting for scale-in after this many seconds
TARGET="http://${DEPLOY}.${NS}.svc.cluster.local/"

sample() { # <seconds since start>
  local util cur des ready
  util=$("${K[@]}" get hpa "$DEPLOY" -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}')
  cur=$("${K[@]}" get hpa "$DEPLOY" -o jsonpath='{.status.currentReplicas}')
  des=$("${K[@]}" get hpa "$DEPLOY" -o jsonpath='{.status.desiredReplicas}')
  ready=$("${K[@]}" get deploy "$DEPLOY" -o jsonpath='{.status.readyReplicas}')
  printf 't=%3ss  cpu=%4s%% (target 70%%)  hpa current=%s desired=%s  ready pods=%s\n' \
    "$1" "${util:-?}" "${cur:-?}" "${des:-?}" "${ready:-0}"
}

demo() {
  echo "### HPA demo: CPU load -> scale out -> scale in"
  run "${K[@]}" get hpa "$DEPLOY"
  run "${K[@]}" get hpa "$DEPLOY" -o jsonpath='min={.spec.minReplicas} max={.spec.maxReplicas} target={.spec.metrics[0].resource.target.averageUtilization}% scaleDownStabilization={.spec.behavior.scaleDown.stabilizationWindowSeconds}s{"\n"}'
  run "${K[@]}" top pods

  kubectl create namespace "$LOAD_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$LOAD_NS" delete pod fortio --ignore-not-found >/dev/null
  run kubectl -n "$LOAD_NS" run fortio --image="$FORTIO_IMAGE" --restart=Never -- \
    load -qps 0 -c 32 -t "${LOAD_SECONDS}s" -quiet "$TARGET"

  # Start the clock only once the load generator is really running (the first
  # run also has to pull its image, which would otherwise skew the timeline).
  kubectl -n "$LOAD_NS" wait --for=condition=Ready pod/fortio --timeout=180s
  echo
  echo "## samples every ${SAMPLE}s (load runs for the first ${LOAD_SECONDS}s)"
  local t=0 min_seen_after=0
  local start=$SECONDS
  while :; do
    t=$((SECONDS - start))
    sample "$t"
    if [ "$t" -gt "$LOAD_SECONDS" ]; then
      # After the load: done once the Deployment is back at the HPA minimum.
      cur=$("${K[@]}" get deploy "$DEPLOY" -o jsonpath='{.spec.replicas}')
      min=$("${K[@]}" get hpa "$DEPLOY" -o jsonpath='{.spec.minReplicas}')
      if [ "$cur" -le "$min" ] && [ "$t" -gt $((LOAD_SECONDS + 20)) ]; then min_seen_after=1; break; fi
      [ "$t" -gt $((LOAD_SECONDS + MAX_WAIT_AFTER)) ] && break
    fi
    sleep "$SAMPLE"
  done
  [ "$min_seen_after" = 1 ] && echo "(back at minReplicas)" || echo "(stopped waiting)"

  printf '\n$ kubectl -n %s logs fortio | grep -E "^(Sockets|Code|All done)"\n' "$LOAD_NS"
  kubectl -n "$LOAD_NS" logs fortio | grep -E '^(Sockets|Code|All done)'
  run "${K[@]}" get hpa "$DEPLOY"
  run "${K[@]}" get events --field-selector involvedObject.kind=HorizontalPodAutoscaler,reason=SuccessfulRescale --sort-by=.lastTimestamp
  run "${K[@]}" get pods
  kubectl delete namespace "$LOAD_NS" --wait=false >/dev/null
}

if [ -n "${EVIDENCE_DIR:-}" ]; then
  mkdir -p "$EVIDENCE_DIR"
  demo 2>&1 | tee "$EVIDENCE_DIR/hpa-scale.txt"
else
  demo
fi
