#!/usr/bin/env bash
# Delete the demo cluster (and with it everything deployed in it).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need kind
kind delete cluster --name "$CLUSTER"
