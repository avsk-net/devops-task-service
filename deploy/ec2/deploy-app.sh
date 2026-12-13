#!/usr/bin/env bash
#
# deploy-app - deploy a container image on a single Docker host with a smoke
# test and automatic rollback.
#
# Installed on the EC2 instance by Terraform user-data and invoked by the CI
# pipeline through AWS SSM Run Command (no SSH, no open management port).
#
#   deploy-app deploy <image-ref>   pull, replace, smoke test, roll back on failure
#   deploy-app rollback             switch back to the previous image
#   deploy-app status               show current/previous image and health
#
# Exit codes: 0 ok | 1 deploy failed (rolled back if possible) | 2 rollback
# also failed (needs a human) | 64 usage error
#
# State lives in $DEPLOY_STATE_DIR: `current` and `previous` hold image refs.
# A deploy is only recorded as current after it passed the smoke test, so
# `previous` is always a known-good image.
set -euo pipefail

# Host-specific settings (environment name, region, log group) are written by
# Terraform user-data. SSM Run Command starts a clean shell, so read them here.
ENV_FILE="${DEPLOY_ENV_FILE:-/etc/default/app-deploy}"
if [[ -r "$ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
fi

STATE_DIR="${DEPLOY_STATE_DIR:-/var/lib/app-deploy}"
CONTAINER="${APP_CONTAINER:-app}"
HOST_PORT="${APP_HOST_PORT:-80}"
CONTAINER_PORT=8080
APP_ENV="${APP_ENV:-staging}"
LOG_LEVEL="${APP_LOG_LEVEL:-info}"
SMOKE_TIMEOUT="${SMOKE_TIMEOUT:-30}"   # seconds to wait for /health
LOG_GROUP="${APP_LOG_GROUP:-}"         # empty = default docker logging
AWS_REGION="${AWS_REGION:-}"
LOCK_FILE="${DEPLOY_LOCK_FILE:-/var/lock/app-deploy.lock}"

log() { printf '%s deploy-app: %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { local msg=$1 code=${2:-1}; log "ERROR: ${msg}"; exit "$code"; }

usage() {
  sed -n '3,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 64
}

# An image reference must not contain anything a shell could misinterpret: it
# comes from a CI-supplied SSM parameter and is later passed to docker.
validate_image() {
  [[ "$1" =~ ^[A-Za-z0-9._:/@-]+$ ]] || die "invalid image reference: $1" 64
}

# Log in to ECR using the instance profile (no static credentials) when the
# image lives in ECR. Other registries (local tests, public images) need none.
registry_login() {
  local image="$1" host
  host="${image%%/*}"
  if [[ "$host" =~ ^[0-9]+\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com$ ]]; then
    log "logging in to ECR ${host}"
    aws ecr get-login-password --region "${BASH_REMATCH[1]}" \
      | docker login --username AWS --password-stdin "$host" >/dev/null
  fi
}

start_container() {
  local image="$1"
  local -a logging=()
  if [[ -n "$LOG_GROUP" ]]; then
    logging=(--log-driver awslogs
      --log-opt "awslogs-region=${AWS_REGION}"
      --log-opt "awslogs-group=${LOG_GROUP}"
      --log-opt "tag={{.Name}}/{{.ID}}")
  fi
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" \
    --restart unless-stopped \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --pids-limit 100 --memory 256m \
    -p "${HOST_PORT}:${CONTAINER_PORT}" \
    -e "PORT=${CONTAINER_PORT}" -e "APP_ENV=${APP_ENV}" -e "LOG_LEVEL=${LOG_LEVEL}" \
    "${logging[@]}" \
    "$image" >/dev/null
}

smoke_test() {
  local deadline=$((SECONDS + SMOKE_TIMEOUT))
  while ((SECONDS < deadline)); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

read_state() { [[ -s "${STATE_DIR}/$1" ]] && cat "${STATE_DIR}/$1" || true; }
write_state() { printf '%s\n' "$2" >"${STATE_DIR}/$1"; }

# Start `image` and verify it; used by both deploy and rollback.
activate() {
  local image="$1"
  start_container "$image" && smoke_test
}

cmd_deploy() {
  local image="${1:-}"
  [[ -n "$image" ]] || usage
  validate_image "$image"

  local current running
  current="$(read_state current)"
  running="$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)"
  if [[ "$current" == "$image" && "$running" == "true" ]] && smoke_test; then
    log "already running ${image}, nothing to do"
    return 0
  fi

  registry_login "$image"
  log "pulling ${image}"
  docker pull "$image" >/dev/null || die "pull failed for ${image}"

  log "starting ${image} (previous: ${current:-none})"
  if activate "$image"; then
    [[ -n "$current" && "$current" != "$image" ]] && write_state previous "$current"
    write_state current "$image"
    log "deploy OK: ${image}"
    prune_images
    return 0
  fi

  log "smoke test FAILED for ${image}; container output follows"
  docker logs --tail 20 "$CONTAINER" 2>&1 | sed 's/^/    | /' || true

  if [[ -z "$current" ]]; then
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    die "no previous image to roll back to" 1
  fi
  log "rolling back to ${current}"
  if activate "$current"; then
    log "ROLLBACK OK: serving ${current} again"
    exit 1 # the deploy itself failed; CI must report it as such
  fi
  die "rollback to ${current} FAILED too - manual intervention required" 2
}

cmd_rollback() {
  local current previous
  current="$(read_state current)"
  previous="$(read_state previous)"
  [[ -n "$previous" ]] || die "no previous image recorded" 1
  log "rolling back ${current:-none} -> ${previous}"
  registry_login "$previous"
  docker pull "$previous" >/dev/null || die "pull failed for ${previous}"
  activate "$previous" || die "rollback to ${previous} failed health check" 2
  write_state current "$previous"
  [[ -n "$current" ]] && write_state previous "$current"
  log "ROLLBACK OK: serving ${previous}"
}

cmd_status() {
  printf 'current : %s\nprevious: %s\n' "$(read_state current)" "$(read_state previous)"
  docker ps --filter "name=^${CONTAINER}\$" --format 'container: {{.Names}} {{.Status}}'
  if smoke_test; then echo "health  : ok"; else echo "health  : FAILING"; return 1; fi
}

# Keep only the current and previous image so the root volume cannot fill up.
prune_images() {
  local keep_a keep_b
  keep_a="$(read_state current)"
  keep_b="$(read_state previous)"
  docker image ls --format '{{.Repository}}:{{.Tag}}' \
    | grep -v '<none>' \
    | grep -Fxv -e "$keep_a" -e "${keep_b:-__none__}" \
    | grep -F "${keep_a%:*}" \
    | xargs -r docker rmi >/dev/null 2>&1 || true
}

main() {
  local sub="${1:-}"
  case "$sub" in
    deploy | rollback | status) shift ;;
    -h | --help | "") usage ;;
    *) usage ;;
  esac

  mkdir -p "$STATE_DIR"
  # Serialise deploys: two overlapping SSM commands must not race.
  exec 9>"$LOCK_FILE"
  flock -w 120 9 || die "another deploy is running (lock: $LOCK_FILE)"

  "cmd_${sub}" "$@"
}

main "$@"
