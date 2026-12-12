#!/usr/bin/env bash
# Create the app Secret out-of-band, so no secret value is ever stored in git.
#
#   APP_API_TOKEN=... k8s/scripts/create-secret.sh [namespace]
#
# If APP_API_TOKEN is unset a random value is generated (fine for the demo;
# the app does not actually use it). The value is never printed.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"

namespace=${1:-$NS}

token=${APP_API_TOKEN:-}
if [ -z "$token" ]; then
  token=$(openssl rand -hex 24 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
fi

# --from-file with process substitution keeps the value out of the process
# list (a --from-literal argument would be visible in `ps`). The create|apply
# pipe makes the script idempotent: re-running updates the Secret in place.
# Pods read the Secret when a container starts, so changing it needs a restart:
#   kubectl -n <ns> rollout restart deployment/devops-task-service
kubectl -n "$namespace" create secret generic app-secrets \
  --from-file=API_TOKEN=<(printf '%s' "$token") \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
unset token

echo "secret/app-secrets applied in namespace ${namespace} (value not shown)"
