#!/usr/bin/env bash
# Zero-downtime rolling update 1.0.0 -> 1.1.0, then rollback with `rollout undo`,
# while a continuous request loop hits the ingress and every response is counted.
#
#   k8s/scripts/demo-rollout.sh              # both phases
#   EVIDENCE_DIR=docs/evidence/kubernetes k8s/scripts/demo-rollout.sh   # also save the output
#
# Prerequisite: k8s/scripts/kind-up.sh (cluster running with image 1.0.0 deployed).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need kubectl curl awk

K=(kubectl -n "$NS")
SETTLE=${SETTLE:-6}   # seconds of load kept running after the rollout completes

# Run a command while the request loop is active. The load starts 5s before the
# action (baseline) and continues $SETTLE seconds after it, so the old pods'
# termination (preStop + drain) happens while requests are still being counted.
under_load() { # <title> <command...>
  local title=$1; shift
  load_start
  echo ">> request loop started: ${LOAD_WORKERS} workers -> http://${HOST}:${HTTP_PORT}/"
  sleep 5
  load_event "ACTION START"
  "$@"
  load_event "ACTION DONE (rollout finished)"
  sleep "$SETTLE"
  load_stop
  load_report "$title"
}

update() {
  echo "### Zero-downtime rolling update 1.0.0 -> 1.1.0"
  run "${K[@]}" get deploy/"$DEPLOY" -o wide
  run "${K[@]}" rollout history deployment/"$DEPLOY"
  run "${K[@]}" get pods -o wide
  roll() {
    run "${K[@]}" set image deployment/"$DEPLOY" "$CONTAINER=$IMAGE:1.1.0"
    # Record why, for `rollout history`. Done right AFTER the image change: the
    # controller stamps the annotation onto the NEW ReplicaSet only. (Annotating
    # before would overwrite the cause shown for the revision being replaced.)
    run "${K[@]}" annotate deployment/"$DEPLOY" kubernetes.io/change-cause="upgrade to image 1.1.0" --overwrite
    run "${K[@]}" rollout status deployment/"$DEPLOY" --timeout=180s
  }
  under_load "rolling update 1.0.0 -> 1.1.0" roll
  run "${K[@]}" get pods -o wide
  run "${K[@]}" get rs
}

rollback() {
  echo "### Rollback with kubectl rollout undo"
  run "${K[@]}" rollout history deployment/"$DEPLOY"
  undo() {
    run "${K[@]}" rollout undo deployment/"$DEPLOY"
    run "${K[@]}" rollout status deployment/"$DEPLOY" --timeout=180s
  }
  under_load "rollback (rollout undo) 1.1.0 -> 1.0.0" undo
  run "${K[@]}" rollout history deployment/"$DEPLOY"
  run "${K[@]}" get pods -o wide
  run "${K[@]}" get deploy/"$DEPLOY" -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
}

if [ -n "${EVIDENCE_DIR:-}" ]; then
  mkdir -p "$EVIDENCE_DIR"
  update 2>&1 | tee "$EVIDENCE_DIR/rolling-update.txt"
  rollback 2>&1 | tee "$EVIDENCE_DIR/rollback.txt"
else
  update
  rollback
fi
