#!/usr/bin/env bash
#
# test_system_health.sh - plain-bash test runner for scripts/system_health.sh.
# No bats or other framework: each check calls pass/fail and the script exits
# non-zero if anything failed, so it works unchanged in CI (ubuntu-latest).
#
# Usage: scripts/tests/test_system_health.sh
# Needs: bash, flock, gzip, python3 (JSON validation and a fake webhook
# server; those tests are skipped with a message when python3 is missing).
#
# Thresholds are chosen so each result is deterministic on any machine:
#   * "healthy" sets every warning level to its maximum;
#   * "warning"/"critical" set --mem to 0, because used memory is always > 0.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=${SYSTEM_HEALTH:-$HERE/../system_health.sh}
TMP=$(mktemp -d)
PASSED=0
FAILED=0

# Background helpers (busy loop, lock holders, fake webhook server) are all
# children of this shell, so `jobs -p` finds every one to stop.
cleanup() {
  local pid
  for pid in $(jobs -p); do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf -- "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- tiny assertion library -----------------------------------------------------
pass() { PASSED=$((PASSED + 1)); printf 'PASS  %s\n' "$1"; }
fail() {
  FAILED=$((FAILED + 1))
  printf 'FAIL  %s\n' "$1"
  [[ -z ${2:-} ]] || printf '      %s\n' "$2"
}
skip() { printf 'SKIP  %s\n' "$1"; }

# run CMD...: execute, capture stdout/stderr/exit code in OUT, ERR, RC.
run() {
  RC=0
  "$@" >"$TMP/out" 2>"$TMP/err" || RC=$?
  OUT=$(<"$TMP/out")
  ERR=$(<"$TMP/err")
}

assert_rc() { # NAME EXPECTED
  if ((RC == $2)); then pass "$1"; else fail "$1" "expected exit $2, got $RC (stderr: ${ERR:0:300})"; fi
}
assert_contains() { # NAME HAYSTACK NEEDLE
  if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1" "missing '$3' in: ${2:0:300}"; fi
}
assert_not_contains() { # NAME HAYSTACK NEEDLE
  if [[ $2 != *"$3"* ]]; then pass "$1"; else fail "$1" "unexpected '$3' in: ${2:0:300}"; fi
}
assert_eq() { # NAME EXPECTED ACTUAL
  if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

# Optional tools: tests that need one are skipped (not failed) when absent,
# which is also how the script itself degrades on a bare image.
HAVE_PY=0
command -v python3 >/dev/null 2>&1 && HAVE_PY=1
HAVE_PS=0
command -v ps >/dev/null 2>&1 && HAVE_PS=1
HAVE_CURL=0
command -v curl >/dev/null 2>&1 && HAVE_CURL=1

# is_json TEXT: valid JSON according to python's parser (or jq as a fallback).
is_json() {
  if ((HAVE_PY)); then
    printf '%s' "$1" | python3 -I -m json.tool >/dev/null 2>&1
  elif command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -e . >/dev/null 2>&1
  else
    return 0
  fi
}

new_dir() { # fresh working directory per test, returned in D
  D=$(mktemp -d "$TMP/t.XXXXXX")
}

# Every threshold at its ceiling: nothing can trip. Later flags override.
HEALTHY=(--cpu 100 --mem 100 --disk 100 --load 999999)
S=("$SCRIPT" --interval 1)

# =============================================================================
echo "== static / CLI =="

run "${S[@]}" --help
assert_rc "help exits 0" 0
assert_contains "help shows usage" "$OUT" "Usage:"
assert_contains "help documents exit codes" "$OUT" "Exit codes:"
assert_contains "help documents webhook env" "$OUT" "HEALTH_WEBHOOK_URL"

run "${S[@]}" --version
assert_rc "version exits 0" 0
assert_contains "version prints a number" "$OUT" "1."

for bad in "--bogus" "--disk abc" "--disk 101" "--disk -1" "--cpu" "--keep 0" \
  "--max-size 5X" "--interval 0" "--load x" "--json=1" "positional" \
  "--cpu 95 --cpu-crit 90" "--webhook-cooldown 9999999"; do
  # shellcheck disable=SC2086 # word-splitting of $bad into flag + value is intended
  run "${S[@]}" --no-log $bad
  assert_rc "bad usage '$bad' exits 64" 64
done
run "${S[@]}" --bogus
assert_contains "unknown flag prints usage to stderr" "$ERR" "Usage:"

new_dir
run "${S[@]}" --log-file /proc/nonexistent/health.txt
assert_rc "unwritable log directory exits 73" 73
assert_contains "unwritable log gives a clear message" "$ERR" "cannot be created"

# =============================================================================
echo "== exit codes =="

new_dir
run "${S[@]}" --no-log "${HEALTHY[@]}"
assert_rc "healthy run exits 0" 0
assert_contains "healthy text header" "$OUT" "status=OK"
assert_not_contains "healthy run has no warnings" "$OUT" "[WARNING]"

run "${S[@]}" --no-log "${HEALTHY[@]}" --mem 0 --mem-crit 100
assert_rc "memory over warn exits 1" 1
assert_contains "warning line printed" "$OUT" "[WARNING] Memory usage"

run "${S[@]}" --no-log "${HEALTHY[@]}" --mem 0 --mem-crit 0
assert_rc "memory over crit exits 2" 2
assert_contains "critical line printed" "$OUT" "[CRITICAL] Memory usage"

# Highest severity wins: disk critical-capable + memory warning-only -> 2.
run "${S[@]}" --no-log "${HEALTHY[@]}" --mem 0 --mem-crit 100 --disk 0 --disk-crit 0
assert_rc "max severity wins (warning + critical = 2)" 2
assert_contains "per-mount disk finding" "$OUT" "Disk usage on /"

run "${S[@]}" --no-log "${HEALTHY[@]}" --mem=0 --mem-crit=100
assert_rc "--flag=value syntax works" 1

# Raising --disk above the default crit (90) must not be an error.
run "${S[@]}" --no-log "${HEALTHY[@]}" --disk 95
assert_rc "warn above default crit raises crit instead of failing" 0

# Load average with a fake /proc so the result is deterministic.
new_dir
mkdir -p "$D/proc"
cp /proc/stat /proc/meminfo "$D/proc/"
cp /proc/cpuinfo "$D/proc/" 2>/dev/null || true
echo "9.00 9.00 9.00 1/100 123" >"$D/proc/loadavg"
run env HEALTH_PROC_DIR="$D/proc" "${S[@]}" --no-log "${HEALTHY[@]}" --load 1 --load-crit 100
assert_rc "load over warn exits 1" 1
assert_contains "load warning text" "$OUT" "5-minute load average is 9.00"
run env HEALTH_PROC_DIR="$D/proc" "${S[@]}" --no-log "${HEALTHY[@]}" --load 1 --load-crit 5
assert_rc "load over crit exits 2" 2
run env HEALTH_PROC_DIR="$D/proc" "${S[@]}" --no-log "${HEALTHY[@]}" --load 9
assert_rc "load equal to threshold is not a warning" 0

# A /proc/stat in an unexpected format must exit 69 (unavailable), not 1.
rm -f "$D/proc/stat"; echo "garbage 1 2 3" >"$D/proc/stat"
run env HEALTH_PROC_DIR="$D/proc" "${S[@]}" --no-log "${HEALTHY[@]}"
assert_rc "malformed /proc/stat exits 69" 69
rm -f "$D/proc/stat"; cp /proc/stat "$D/proc/stat"

# CPU: a busy loop guarantees non-zero usage during the sampling window.
(while :; do :; done) &
BUSY=$!
run "${S[@]}" --no-log "${HEALTHY[@]}" --cpu 0 --cpu-crit 100
kill "$BUSY" 2>/dev/null || true
assert_rc "cpu over warn exits 1" 1
assert_contains "cpu warning text" "$OUT" "[WARNING] CPU usage"

# =============================================================================
echo "== output formats =="

run "${S[@]}" --json --no-log "${HEALTHY[@]}" --mem 0 --mem-crit 100 --top 50
assert_rc "json warning exits 1" 1
if is_json "$OUT"; then pass "--json output is valid JSON"; else fail "--json output is valid JSON" "${OUT:0:300}"; fi
assert_eq "json output is a single line" 1 "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
assert_contains "json has status" "$OUT" '"status":"WARNING"'
assert_contains "json has warnings array entry" "$OUT" '"warnings":[{"level":"WARNING","metric":"memory"'
assert_contains "json has disks array" "$OUT" '"disks":[{"mount":'
if ((HAVE_PS)); then
  assert_contains "json has top_processes" "$OUT" '"top_processes":[{"pid":'
else
  assert_contains "json has empty top_processes without ps" "$OUT" '"top_processes":[]'
  assert_contains "missing ps is reported, not fatal" "$ERR" "ps not found"
fi

run "${S[@]}" --json --no-log "${HEALTHY[@]}"
assert_contains "healthy json has empty warnings" "$OUT" '"warnings":[]'

# Locale must not leak into number formatting (comma decimals would break JSON).
run env LC_ALL=de_DE.UTF-8 LANG=de_DE.UTF-8 "${S[@]}" --json --no-log "${HEALTHY[@]}"
if is_json "$OUT"; then pass "JSON stays valid under a foreign locale"; else fail "JSON stays valid under a foreign locale" "${OUT:0:200}"; fi

run "${S[@]}" --quiet --no-log "${HEALTHY[@]}" --mem 0 --mem-crit 0
assert_eq "--quiet prints nothing to stdout" "" "$OUT"
assert_rc "--quiet keeps the exit code" 2

run "${S[@]}" --no-log "${HEALTHY[@]}" --comm-only --top 3
assert_rc "--comm-only works" 0

# Pseudo filesystems must be filtered out of the disk list.
run "${S[@]}" --json --no-log "${HEALTHY[@]}"
assert_not_contains "tmpfs is not reported" "$OUT" '"fstype":"tmpfs"'
assert_not_contains "overlay is not reported" "$OUT" '"fstype":"overlay"'

# --- unit tests of helpers (script is sourced in a subshell) ---------------------
# in_script FUNCTION [ARGS...]: call one function of the script under test
# without running main (the script only runs main when executed directly).
in_script() {
  # shellcheck source=scripts/system_health.sh
  ( source "$SCRIPT"; "$@" )
}

if ((HAVE_PY)); then
  nasty=$'quote" back\\slash tab\t newline\n ctrl\001 utf8 \303\251 end'
  got=$(in_script json_str "$nasty")
  if is_json "[$got]"; then pass "json_str neutralises quotes, backslashes, control and non-ASCII bytes"; else fail "json_str escaping" "$got"; fi
  got=$(in_script json_str '{"a":1}')
  assert_eq "json_str escapes embedded JSON" '"{\"a\":1}"' "$got"
else
  skip "json_str unit tests (python3 missing)"
fi
got=$(in_script cpu_percent 100 1000 200 1100)
assert_eq "cpu_percent: 100 busy of 100 total jiffies = 100.0 (clamped delta)" "100.0" "$got"
got=$(in_script cpu_percent 100 1000 125 1100)
assert_eq "cpu_percent: 25 busy of 100 total = 25.0" "25.0" "$got"
got=$(in_script cpu_percent 100 1000 100 1000)
assert_eq "cpu_percent: zero elapsed jiffies does not divide by zero" "0.0" "$got"
got=$(in_script webhook_kind "https://discord.com/api/webhooks/1/x")
assert_eq "webhook_kind: discord.com host -> discord" "discord" "$got"
got=$(in_script webhook_kind "https://hooks.slack.com/services/T/B/x")
assert_eq "webhook_kind: slack host -> slack" "slack" "$got"
got=$(HEALTH_WEBHOOK_TYPE=Discord in_script webhook_kind "https://example.org/hook")
assert_eq "webhook_kind: explicit type wins (case-insensitive)" "discord" "$got"

# =============================================================================
echo "== log append, rotation, locking =="

new_dir
LOG=$D/health_log.txt
run "${S[@]}" --log-file "$LOG" "${HEALTHY[@]}"
assert_rc "logging run exits 0" 0
assert_eq "log entry equals stdout" "$OUT" "$(<"$LOG")"
run "${S[@]}" --log-file "$LOG" "${HEALTHY[@]}"
assert_eq "second run appends (2 entries)" 2 "$(grep -c '^=== system health' "$LOG")"
assert_contains "entry has ISO8601 UTC timestamp" "$(head -n1 "$LOG")" "T"
if [[ $(head -n1 "$LOG") =~ \|\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ \| ]]; then
  pass "timestamp format is YYYY-MM-DDTHH:MM:SSZ"
else
  fail "timestamp format is YYYY-MM-DDTHH:MM:SSZ" "$(head -n1 "$LOG")"
fi

new_dir
LOG=$D/h.jsonl
run "${S[@]}" --json --log-file "$LOG" "${HEALTHY[@]}"
assert_eq "json log line equals stdout" "$OUT" "$(<"$LOG")"

new_dir
run env HEALTH_LOG_FILE="$D/from_env.txt" "${S[@]}" "${HEALTHY[@]}" --quiet
if [[ -s $D/from_env.txt ]]; then pass "HEALTH_LOG_FILE env is honoured"; else fail "HEALTH_LOG_FILE env is honoured"; fi
run env HEALTH_LOG_FILE="$D/from_env2.txt" "${S[@]}" "${HEALTHY[@]}" --quiet --log-file "$D/from_flag.txt"
if [[ -s $D/from_flag.txt && ! -e $D/from_env2.txt ]]; then pass "--log-file beats HEALTH_LOG_FILE"; else fail "--log-file beats HEALTH_LOG_FILE"; fi

new_dir
run bash -c "cd '$D' && '$SCRIPT' --interval 1 --no-log --quiet"
assert_eq "--no-log creates no file" "" "$(find "$D" -type f -printf '%f\n')"

# Rotation: tiny limit forces a rotation on every run after the first.
new_dir
LOG=$D/h.txt
for _ in 1 2 3 4 5 6; do
  "${S[@]}" --quiet --log-file "$LOG" --max-size 1 --keep 3 "${HEALTHY[@]}" || true
done
count=$(find "$D" -maxdepth 1 -name 'h.txt.[0-9]*' | wc -l | tr -d ' ')
assert_eq "rotation keeps exactly --keep=3 rotated files" 3 "$count"
if [[ -s $LOG && -s $LOG.1 && -s $LOG.2 && -s $LOG.3 && ! -e $LOG.4 ]]; then
  pass "rotated generations .1-.3 exist, .4 does not"
else
  fail "rotated generations .1-.3 exist, .4 does not" "$(find "$D" -type f -printf '%f ')"
fi

new_dir
LOG=$D/h.txt
for _ in 1 2 3 4; do
  "${S[@]}" --quiet --log-file "$LOG" --max-size 1 --keep 2 --compress "${HEALTHY[@]}" || true
done
if [[ -s $LOG.1.gz && -s $LOG.2.gz && ! -e $LOG.3.gz ]] && gzip -t "$LOG.1.gz" "$LOG.2.gz"; then
  pass "--compress produces valid .gz generations and respects --keep"
else
  fail "--compress produces valid .gz generations" "$(find "$D" -type f -printf '%f ')"
fi

new_dir
LOG=$D/h.txt
"${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}"
before=$(wc -c <"$LOG")
"${S[@]}" --quiet --log-file "$LOG" --max-size 10M "${HEALTHY[@]}"
if ((before > 0)) && [[ ! -e $LOG.1 ]]; then pass "no rotation while under --max-size"; else fail "no rotation while under --max-size"; fi

# hold_lock LOCKFILE SECONDS READYFILE: take the flock, signal readiness, keep
# it for SECONDS. Meant to be run in the background.
hold_lock() {
  exec 9>>"$1"
  flock 9
  : >"$3"
  sleep "$2"
}

# Lock contention: hold the lock from another process.
new_dir
LOG=$D/h.txt
: >"$LOG.lock"
hold_lock "$LOG.lock" 6 "$D/holder_ready" &
for _ in $(seq 1 50); do [[ -e $D/holder_ready ]] && break; sleep 0.1; done
run "${S[@]}" --log-file "$LOG" "${HEALTHY[@]}" --mem 0 --mem-crit 100 --lock-timeout 0
assert_rc "lock held: health exit code is still reported (1)" 1
assert_contains "lock held: clear stderr message" "$ERR" "log write and alert skipped"
assert_contains "lock held: stdout still printed" "$OUT" "status=WARNING"
if [[ ! -s $LOG ]]; then pass "lock held: log was not written"; else fail "lock held: log was not written"; fi

# A waiting run succeeds once the holder lets go.
new_dir
LOG=$D/h.txt
: >"$LOG.lock"
hold_lock "$LOG.lock" 2 "$D/holder_ready" &
for _ in $(seq 1 50); do [[ -e $D/holder_ready ]] && break; sleep 0.1; done
run "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}" --lock-timeout 15
assert_rc "waiting for the lock succeeds" 0
if [[ -s $LOG ]]; then pass "log written after the lock was released"; else fail "log written after the lock was released"; fi

# Overlapping runs must not corrupt the log or lose entries.
new_dir
LOG=$D/h.jsonl
(
  # The subshell's own `wait` covers just these six runs.
  for _ in 1 2 3 4 5 6; do
    "${S[@]}" --quiet --json --log-file "$LOG" --max-size 3000 --keep 20 "${HEALTHY[@]}" --lock-timeout 30 &
  done
  wait
)
total=0
valid=1
shopt -s nullglob
for f in "$LOG" "$LOG".[0-9]*; do
  while IFS= read -r line; do
    total=$((total + 1))
    is_json "$line" || valid=0
  done <"$f"
done
shopt -u nullglob
assert_eq "6 concurrent runs -> 6 intact log entries" 6 "$total"
assert_eq "every concurrent log line is valid JSON" 1 "$valid"

# =============================================================================
echo "== webhook =="

# 127.0.0.1:9 (discard) has nothing listening: connection refused, instantly.
new_dir
run env HEALTH_WEBHOOK_URL="http://127.0.0.1:9/secret-token" "${S[@]}" --log-file "$D/h.txt" "${HEALTHY[@]}" --mem 0 --mem-crit 100
assert_rc "failing webhook does not change exit code (warning=1)" 1
if ((HAVE_CURL)); then
  assert_contains "failing webhook is reported on stderr" "$ERR" "webhook delivery failed"
else
  assert_contains "missing curl is reported on stderr" "$ERR" "curl not found"
fi
assert_not_contains "webhook URL is never printed (stderr)" "$ERR" "secret-token"
assert_not_contains "webhook URL is never printed (stdout)" "$OUT" "secret-token"
run env HEALTH_WEBHOOK_URL="http://127.0.0.1:9/x" "${S[@]}" --log-file "$D/h.txt" "${HEALTHY[@]}" --mem 0 --mem-crit 0
assert_rc "failing webhook does not change exit code (critical=2)" 2
run env HEALTH_WEBHOOK_URL="not a url" "${S[@]}" --no-log "${HEALTHY[@]}" --mem 0 --mem-crit 100
assert_rc "invalid webhook URL does not change exit code" 1
assert_contains "invalid webhook URL is reported" "$ERR" "not a valid http(s) URL"
run env HEALTH_WEBHOOK_URL="http://127.0.0.1:9/x" "${S[@]}" --log-file "$D/h.txt" "${HEALTHY[@]}"
assert_rc "healthy run with webhook configured exits 0" 0
assert_not_contains "no webhook attempt when healthy" "$ERR" "webhook"

if ((HAVE_PY && HAVE_CURL)); then
  new_dir
  cat >"$D/server.py" <<'PY'
# Minimal webhook receiver: appends each POST body to a file, answers 200.
import http.server, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        with open(sys.argv[1], "a") as f:
            f.write(body.strip() + "\n")
        self.send_response(200)
        self.end_headers()
    def log_message(self, *args):
        pass

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(sys.argv[2], "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
  BODIES=$D/bodies
  : >"$BODIES"
  python3 -I "$D/server.py" "$BODIES" "$D/port" &
  for _ in $(seq 1 50); do [[ -s $D/port ]] && break; sleep 0.1; done
  URL="http://127.0.0.1:$(<"$D/port")/hook"
  LOG=$D/h.txt
  bodies() { wc -l <"$BODIES" | tr -d ' '; }

  run env HEALTH_WEBHOOK_URL="$URL" "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}"
  assert_eq "healthy run sends nothing" 0 "$(bodies)"

  run env HEALTH_WEBHOOK_URL="$URL" "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}" --mem 0 --mem-crit 100
  assert_rc "successful webhook keeps exit code 1" 1
  assert_eq "warning sends one message" 1 "$(bodies)"
  if is_json "$(tail -n1 "$BODIES")"; then pass "Slack payload is valid JSON"; else fail "Slack payload is valid JSON" "$(tail -n1 "$BODIES")"; fi
  assert_contains "default payload uses Slack key" "$(tail -n1 "$BODIES")" '{"text":"WARNING on '
  assert_contains "payload names the finding" "$(tail -n1 "$BODIES")" '[WARNING] Memory usage'

  run env HEALTH_WEBHOOK_URL="$URL" "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}" --mem 0 --mem-crit 100
  assert_eq "same warning inside cooldown is suppressed" 1 "$(bodies)"

  run env HEALTH_WEBHOOK_URL="$URL" "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}" --mem 0 --mem-crit 100 --webhook-cooldown 0
  assert_eq "--webhook-cooldown 0 always sends" 2 "$(bodies)"

  run env HEALTH_WEBHOOK_URL="$URL" "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}" --mem 0 --mem-crit 0
  assert_rc "escalation to critical exits 2" 2
  assert_eq "escalation bypasses the cooldown" 3 "$(bodies)"

  run env HEALTH_WEBHOOK_URL="$URL" HEALTH_WEBHOOK_TYPE=discord "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}"
  assert_eq "recovery itself sends nothing" 3 "$(bodies)"
  run env HEALTH_WEBHOOK_URL="$URL" HEALTH_WEBHOOK_TYPE=discord "${S[@]}" --quiet --log-file "$LOG" "${HEALTHY[@]}" --mem 0 --mem-crit 0
  assert_eq "a new problem after recovery alerts immediately" 4 "$(bodies)"
  assert_contains "HEALTH_WEBHOOK_TYPE=discord uses the content key" "$(tail -n1 "$BODIES")" '{"content":"CRITICAL on '
  if is_json "$(tail -n1 "$BODIES")"; then pass "Discord payload is valid JSON"; else fail "Discord payload is valid JSON" "$(tail -n1 "$BODIES")"; fi
else
  skip "webhook delivery tests (python3 and curl are both required)"
fi

# =============================================================================
echo
printf 'Result: %d passed, %d failed\n' "$PASSED" "$FAILED"
((FAILED == 0))
