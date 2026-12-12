#!/usr/bin/env bash
# A FAILED rollout: deploy an image tag that does not exist. Shows that with
# maxUnavailable: 0 the old pods keep serving (zero failed requests), that
# `rollout status` gives up once progressDeadlineSeconds passes, and that
# `rollout undo` restores the previous version.
#
#   k8s/scripts/demo-bad-rollout.sh
#   EVIDENCE_DIR=docs/evidence/kubernetes k8s/scripts/demo-bad-rollout.sh
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need kubectl curl awk

K=(kubectl -n "$NS")
BAD_TAG=9.9.9-does-not-exist

bad() {
  echo "### Failed rollout: image tag that does not exist"
  run "${K[@]}" get deploy/"$DEPLOY" -o wide
  run "${K[@]}" get deploy/"$DEPLOY" -o jsonpath='progressDeadlineSeconds={.spec.progressDeadlineSeconds} maxSurge={.spec.strategy.rollingUpdate.maxSurge} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable}{"\n"}'

  load_start
  echo ">> request loop started: ${LOAD_WORKERS} workers -> http://${HOST}:${HTTP_PORT}/"
  sleep 5
  load_event "BAD IMAGE APPLIED"
  run "${K[@]}" set image deployment/"$DEPLOY" "$CONTAINER=$IMAGE:$BAD_TAG"
  run "${K[@]}" annotate deployment/"$DEPLOY" kubernetes.io/change-cause="BAD: image tag that does not exist" --overwrite

  # Give the new pod time to fail visibly before looking.
  sleep 20
  run "${K[@]}" get pods
  run "${K[@]}" get rs

  # Blocks until the progress deadline (60s in staging) is exceeded, then exits non-zero.
  # `|| rc=$?` only so this demo script carries on to the undo.
  rc=0
  run "${K[@]}" rollout status deployment/"$DEPLOY" --timeout=180s || rc=$?
  echo "(rollout status exit code: $rc  -> non-zero means the rollout failed; CI/CD would stop here and alert)"
  run "${K[@]}" get deploy/"$DEPLOY" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason}{"\n"}{end}'
  run "${K[@]}" get pods
  run "${K[@]}" get events --field-selector type=Warning --sort-by=.lastTimestamp
  run "${K[@]}" rollout history deployment/"$DEPLOY"

  load_event "ROLLOUT UNDO"
  run "${K[@]}" rollout undo deployment/"$DEPLOY"
  run "${K[@]}" rollout status deployment/"$DEPLOY" --timeout=180s
  sleep "${SETTLE:-6}"
  load_stop
  load_report "bad image rollout, then undo (old pods served throughout)"

  run "${K[@]}" get pods
  run "${K[@]}" rollout history deployment/"$DEPLOY"
}

if [ -n "${EVIDENCE_DIR:-}" ]; then
  mkdir -p "$EVIDENCE_DIR"
  bad 2>&1 | tee "$EVIDENCE_DIR/failed-rollout.txt"
else
  bad
fi
