#!/usr/bin/env bash
#
# Local test of deploy-app.sh: proves the deploy -> smoke test -> automatic
# rollback logic against a throw-away registry, without needing AWS.
#
# Needs only Docker. Builds the app image, creates a deliberately broken
# variant (it crashes on start, so /health never answers), then:
#   1. deploys the good image        -> must succeed
#   2. deploys the broken image      -> must FAIL and roll back to the good one
#   3. `rollback` after a good deploy -> must switch to the previous image
#
# Usage: deploy/ec2/test-deploy.sh   (run from the repository root)
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
registry="deploy-test-registry"
port="${TEST_HOST_PORT:-18090}"
reg_port="${TEST_REGISTRY_PORT:-15000}"
repo="localhost:${reg_port}/devops-task-service"

export DEPLOY_STATE_DIR="${work}/state"
export DEPLOY_LOCK_FILE="${work}/lock"
export APP_CONTAINER=deploy-test-app
export APP_HOST_PORT="$port"
export SMOKE_TIMEOUT=8
deploy="${root}/deploy/ec2/deploy-app.sh"

cleanup() {
  docker rm -f "$registry" "$APP_CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

pass() { printf '\033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '\033[31mFAIL\033[0m %s\n' "$*"; exit 1; }
step() { printf '\n== %s\n' "$*"; }
served_version() { curl -fsS "http://127.0.0.1:${port}/" | sed 's/.*"version":"\([^"]*\)".*/\1/'; }
# expect <description> <expected> <actual>
expect() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

step "Preparing: registry on :${reg_port}, good and broken images"
docker run -d --name "$registry" -p "127.0.0.1:${reg_port}:5000" registry:2 >/dev/null
docker build -q --build-arg VERSION=1.0.0 -t "${repo}:good" "$root" >/dev/null
docker build -q --build-arg VERSION=1.1.0-broken -t "${repo}:bad-base" "$root" >/dev/null
# Broken variant: a release that crashes on start (here: the entrypoint exits
# immediately), i.e. the container never answers /health.
printf 'FROM %s\nENTRYPOINT ["/app", "healthcheck"]\n' "${repo}:bad-base" | docker build -q -t "${repo}:bad" - >/dev/null
docker build -q --build-arg VERSION=1.2.0 -t "${repo}:good2" "$root" >/dev/null || true
docker build -q --build-arg VERSION=1.2.0 -t "${repo}:good2" "$root" >/dev/null
docker push -q "${repo}:good" >/dev/null
docker push -q "${repo}:bad" >/dev/null
docker push -q "${repo}:good2" >/dev/null

step "1. Deploy a good image"
"$deploy" deploy "${repo}:good"
expect "serving 1.0.0" 1.0.0 "$(served_version)"

step "2. Deploy a broken image: expect failure + automatic rollback"
rc=0
"$deploy" deploy "${repo}:bad" || rc=$?
expect "deploy reported as failed (exit 1)" 1 "$rc"
expect "rolled back: still serving 1.0.0" 1.0.0 "$(served_version)"
expect "state: current is still the good image" "${repo}:good" "$(cat "${DEPLOY_STATE_DIR}/current")"

step "3. Deploy a newer good image, then manual rollback"
"$deploy" deploy "${repo}:good2"
expect "serving 1.2.0" 1.2.0 "$(served_version)"
"$deploy" rollback
expect "rollback switched back to 1.0.0" 1.0.0 "$(served_version)"

step "4. Idempotency: redeploying the running image is a no-op"
out="$("$deploy" deploy "${repo}:good")"
echo "$out"
expect "no-op detected" yes "$([[ "$out" == *"nothing to do"* ]] && echo yes || echo no)"

step "5. Input validation"
rc=0
"$deploy" deploy 'bad image; rm -rf /' >/dev/null 2>&1 || rc=$?
expect "malformed image ref rejected (exit 64)" 64 "$rc"

step "status"
"$deploy" status
printf '\nAll deploy tests passed.\n'
