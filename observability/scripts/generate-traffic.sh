#!/bin/sh
# Generates demo traffic against the app: healthy -> error burst -> recovery.
# Needs the app started with ENABLE_FAULT_INJECTION=true (GET /debug/error).
#
#   APP_URL=http://127.0.0.1:8080 observability/scripts/generate-traffic.sh
#
# Tunables (environment variables, seconds / percent / requests per second):
#   APP_URL        base URL of the app                       (default http://127.0.0.1:8080)
#   RPS            requests per second                       (default 5)
#   HEALTHY_SECS   phase 1: normal traffic                   (default 300)
#   ERROR_SECS     phase 2: burst of /debug/error requests   (default 540)
#   ERROR_PCT      share of phase-2 requests that fail       (default 20)
#   RECOVERY_SECS  phase 3: normal traffic again             (default 360)
#
# With the defaults the HighErrorRate alert (5% over 5m, for: 2m) goes
# pending after ~1-2 minutes of the burst and firing after ~4 minutes.
set -eu

APP_URL=${APP_URL:-http://127.0.0.1:8080}
RPS=${RPS:-5}
HEALTHY_SECS=${HEALTHY_SECS:-300}
ERROR_SECS=${ERROR_SECS:-540}
ERROR_PCT=${ERROR_PCT:-20}
RECOVERY_SECS=${RECOVERY_SECS:-360}

# Sends RPS requests per second for $1 seconds; $2 = percent of them failing.
phase() {
  secs=$1 err_pct=$2
  end=$(( $(date +%s) + secs ))
  while [ "$(date +%s)" -lt "$end" ]; do
    urls=""
    n=0
    while [ "$n" -lt "$RPS" ]; do
      # "-o /dev/null" must precede every URL (curl applies -o to one URL only).
      if [ $(( (n * 100) / RPS )) -lt "$err_pct" ]; then
        urls="$urls -o /dev/null $APP_URL/debug/error"
      elif [ $(( n % 5 )) -eq 4 ]; then
        urls="$urls -o /dev/null $APP_URL/does-not-exist" # a 404 now and then: level=warn logs
      else
        urls="$urls -o /dev/null $APP_URL/"
      fi
      n=$(( n + 1 ))
    done
    # One curl process, several URLs: the connection is reused.
    # shellcheck disable=SC2086
    curl -s $urls || true
    sleep 1
  done
}

echo "phase 1/3: healthy traffic for ${HEALTHY_SECS}s"
phase "$HEALTHY_SECS" 0
echo "phase 2/3: ${ERROR_PCT}% errors for ${ERROR_SECS}s"
phase "$ERROR_SECS" "$ERROR_PCT"
echo "phase 3/3: recovery for ${RECOVERY_SECS}s"
phase "$RECOVERY_SECS" 0
echo "done"
