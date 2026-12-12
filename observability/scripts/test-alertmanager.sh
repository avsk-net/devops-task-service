#!/usr/bin/env bash
#
# Proves that Alertmanager delivers a Discord-format notification.
#
# A throw-away HTTP receiver stands in for Discord; Alertmanager is started
# with the REAL config (only the timings are shortened), a synthetic alert is
# posted to its API, and the script checks what the receiver got. Nothing here
# talks to the real Discord.
#
# Usage (from the repository root): observability/scripts/test-alertmanager.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AM_IMAGE="$(grep -oE 'prom/alertmanager:[^ ]+' "$root/docker-compose.monitoring.yml" | head -1)"
net="am-test-net"; am="am-test-alertmanager"; rx="am-test-receiver"
work="$(mktemp -d)"; port="${AM_TEST_PORT:-19093}"

cleanup() { docker rm -f "$am" "$rx" >/dev/null 2>&1 || true; docker network rm "$net" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; docker logs "$am" 2>&1 | tail -15; exit 1; }

docker network create "$net" >/dev/null

# 1. a receiver that logs every POST body it gets (stands in for discord.com)
cat >"$work/receiver.py" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        print("RECEIVED " + self.path + " " + body, flush=True)
        self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("0.0.0.0", 8080), H).serve_forever()
PY
docker run -d --name "$rx" --network "$net" -v "$work/receiver.py:/r.py:ro" python:3.13-alpine python /r.py >/dev/null

# 2. the real config, with the timings shortened for the test
sed -e 's/group_wait: 30s/group_wait: 1s/' -e 's/group_interval: 5m/group_interval: 5s/' \
  "$root/observability/alertmanager/alertmanager.yml" >"$work/alertmanager.yml"
printf 'http://%s:8080/api/webhooks/test/token' "$rx" >"$work/webhook"
chmod 644 "$work/alertmanager.yml" "$work/webhook"

docker run -d --name "$am" --network "$net" -p "127.0.0.1:${port}:9093" \
  -v "$work/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" \
  -v "$work/webhook:/run/secrets/discord_webhook:ro" \
  "$AM_IMAGE" --config.file=/etc/alertmanager/alertmanager.yml --storage.path=/tmp >/dev/null
for _ in $(seq 1 30); do curl -fsS "http://127.0.0.1:${port}/-/ready" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "http://127.0.0.1:${port}/-/ready" >/dev/null || fail "alertmanager did not become ready"
pass "alertmanager started with the real config"

# 3. fire a synthetic critical alert
now="$(date -u +%FT%TZ)"
curl -fsS -X POST "http://127.0.0.1:${port}/api/v2/alerts" -H 'Content-Type: application/json' -d "[{
  \"labels\": {\"alertname\": \"AppDown\", \"severity\": \"critical\", \"job\": \"app\"},
  \"annotations\": {\"summary\": \"app is down\", \"description\": \"synthetic alert for the delivery test\"},
  \"startsAt\": \"${now}\"}]" >/dev/null
pass "synthetic AppDown alert posted"

# 4. wait for the notification to arrive at the receiver
got=""
for _ in $(seq 1 20); do
  got="$(docker logs "$rx" 2>&1 | grep '^RECEIVED' || true)"
  [ -n "$got" ] && break; sleep 1
done
[ -n "$got" ] || fail "no notification reached the receiver"
echo "$got" | head -c 700; echo
case "$got" in *"/api/webhooks/test/token"*) pass "posted to the webhook URL read from the secret file";; *) fail "wrong path";; esac
case "$got" in *'"embeds"'*) pass "payload is Discord-format (embeds)";; *) fail "not a Discord payload";; esac
case "$got" in *AppDown*) pass "payload carries the alert name";; *) fail "alert name missing";; esac

# 5. inhibition: a consequence alert must be suppressed while AppDown fires
curl -fsS -X POST "http://127.0.0.1:${port}/api/v2/alerts" -H 'Content-Type: application/json' -d "[{
  \"labels\": {\"alertname\": \"HighErrorRate\", \"severity\": \"critical\", \"job\": \"app\"},
  \"annotations\": {\"summary\": \"errors\"}, \"startsAt\": \"${now}\"}]" >/dev/null
sleep 8
state="$(curl -fsS "http://127.0.0.1:${port}/api/v2/alerts" | python3 -c '
import json,sys
for a in json.load(sys.stdin):
    if a["labels"]["alertname"]=="HighErrorRate": print(a["status"]["state"], a["status"]["inhibitedBy"] != [])')"
if [ "$state" = "suppressed True" ]; then
  pass "HighErrorRate is inhibited while AppDown fires"
else
  fail "inhibition did not apply (got: $state)"
fi
printf '\nAll Alertmanager checks passed.\n'
