#!/usr/bin/env bash
# Shared settings and helpers for the k8s demo scripts. Source it; do not run it.
# shellcheck disable=SC2034  # variables are used by the scripts that source this file

# Always run from the repository root so relative paths (k8s/..., Dockerfile) work.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR/../.." || exit 1

CLUSTER=devops-task
CTX="kind-${CLUSTER}"
NS=devops-task-staging
DEPLOY=devops-task-service
CONTAINER=app
IMAGE=devops-task-service
HOST=app.localtest.me
HTTP_PORT=18088
HTTPS_PORT=18443
# Pinned versions (also referenced in k8s/README.md).
TRAEFIK_CHART_VERSION=43.1.0
FORTIO_IMAGE=fortio/fortio:1.77.0

# Every kubectl/helm call is pinned to the kind context, so these scripts can
# never act on whatever cluster the user's current context points at.
kubectl() { command kubectl --context "$CTX" "$@"; }
helm() { command helm --kube-context "$CTX" "$@"; }

need() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || { echo "missing required tool: $c" >&2; exit 1; }
  done
}

# Print a command, then run it (so the saved evidence shows what was executed).
run() {
  local a
  printf '\n$'
  for a in "$@"; do if [[ $a == *[' {}[]"$']* ]]; then printf " '%s'" "$a"; else printf ' %s' "$a"; fi; done
  printf '\n'
  "$@"
}

# ---------------------------------------------------------------------------
# Request-loop load generator: bash + curl only.
# N background workers each send GET / through the ingress in a loop and append
# "<epoch-seconds> <http-code> <curl-exit-code> <version>" per request to a log.
# A request that fails at the transport level (refused/reset/timeout) is logged
# with code 000 and a non-zero curl exit code, so it is counted, not hidden.
# ---------------------------------------------------------------------------
LOAD_WORKERS=${LOAD_WORKERS:-4}
LOAD_SLEEP=${LOAD_SLEEP:-0.08}   # pause between requests per worker

_worker() { # <logfile> <stopfile>
  local log=$1 stop=$2 out code rc ver
  while [ ! -e "$stop" ]; do
    out=$(curl -sS --max-time 3 --resolve "${HOST}:${HTTP_PORT}:127.0.0.1" \
      -w '\n%{http_code}' "http://${HOST}:${HTTP_PORT}/" 2>/dev/null)
    rc=$?
    code=${out##*$'\n'}
    ver=-
    if [[ $out =~ \"version\":\"([^\"]*)\" ]]; then ver=${BASH_REMATCH[1]}; fi
    echo "$EPOCHREALTIME $code $rc $ver" >>"$log"
    sleep "$LOAD_SLEEP"
  done
}

load_start() { # sets LOAD_DIR, LOAD_T0; workers stop if the script exits early
  LOAD_DIR=$(mktemp -d)
  LOAD_T0=$EPOCHREALTIME
  trap 'touch "$LOAD_DIR/stop" 2>/dev/null || true' EXIT
  : >"$LOAD_DIR/events"
  local i
  for i in $(seq "$LOAD_WORKERS"); do
    _worker "$LOAD_DIR/w$i.log" "$LOAD_DIR/stop" &
  done
}

load_event() { echo "$EPOCHREALTIME $*" >>"$LOAD_DIR/events"; }

load_stop() { touch "$LOAD_DIR/stop"; wait; trap - EXIT; }

# Summarise the request log: totals, per status code, per version, the moment
# the served version changes, and a per-second timeline.
load_report() { # <title>
  echo
  echo "=== Request accounting: $1 ==="
  cat "$LOAD_DIR"/w*.log | sort -n | awk -v t0="$LOAD_T0" -v evfile="$LOAD_DIR/events" '
    BEGIN { while ((getline l < evfile) > 0) { split(l, a, " "); t = a[1]; sub(/^[^ ]+ /, "", l); ev[int(t - t0)] = ev[int(t - t0)] "  <-- " l } }
    { n++; code[$2]++; if ($3 != 0) curlerr++; ver[$4]++
      s = int($1 - t0); bucket[s]++; bv[s, $4]++; if ($2 != 200) bad[s]++
      if (!($4 in first)) { first[$4] = $1 - t0; order[++nv] = $4 }
      last[$4] = $1 - t0; if (s > smax) smax = s }
    END {
      printf "duration:               %.1fs, ~%.0f requests/s\n", smax + 1, n / (smax + 1)
      printf "total requests:         %d\n", n
      for (c in code) printf "  HTTP %s:            %d\n", c, code[c]
      printf "transport errors:       %d (curl exit code != 0)\n", curlerr + 0
      printf "non-200 / failed:       %d\n", n - code["200"]
      print "responses by version:"
      for (i = 1; i <= nv; i++) { v = order[i]; printf "  %-8s %6d  (first seen t=%.1fs, last seen t=%.1fs)\n", v, ver[v], first[v], last[v] }
      print "per-second timeline (t = seconds since load start):"
      for (i = 1; i <= nv; i++) hdr = hdr sprintf(" %8s", order[i])
      printf "  %4s %6s%s %6s\n", "t", "reqs", hdr, "failed"
      for (s = 0; s <= smax; s++) {
        line = ""; for (i = 1; i <= nv; i++) line = line sprintf(" %8d", bv[s, order[i]])
        printf "  %4d %6d%s %6d%s\n", s, bucket[s], line, bad[s], ev[s]
      }
    }'
  rm -rf "$LOAD_DIR"
}
