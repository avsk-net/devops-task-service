#!/bin/sh
# Reproduces the screenshots in docs/evidence/dashboards/ with a headless
# browser. Grafana must be running and have data (see generate-traffic.sh).
#
#   GRAFANA_ADMIN_PASSWORD=... GRAFANA_URL=http://127.0.0.1:3000 \
#     observability/scripts/capture-screenshots.sh
#
# Credentials are read from the environment only (never from a file in the
# repo). --network host lets the container reach Grafana on 127.0.0.1.
set -eu

: "${GRAFANA_ADMIN_PASSWORD:?set GRAFANA_ADMIN_PASSWORD}"
OUT_DIR=${OUT_DIR:-docs/evidence/dashboards}
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$OUT_DIR"
OUT_ABS=$(cd "$OUT_DIR" && pwd)

# Pinned (tag + digest) like every other image of the stack. The `playwright`
# npm package version must match the image version.
PW_IMAGE=mcr.microsoft.com/playwright:v1.60.0-noble@sha256:9bd26ad900bb5e0f4dee75839e957a89ae89c2b7ab1e76050e559790e946b948

docker run --rm --network host --ipc=host \
  -e GRAFANA_URL -e GRAFANA_ADMIN_USER -e GRAFANA_ADMIN_PASSWORD -e RANGE -e SHOTS \
  -e OUT_DIR=/out -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  -v "$OUT_ABS":/out \
  -v "$HERE/capture-screenshots.mjs":/work/capture-screenshots.mjs:ro \
  -w /tmp/pw "$PW_IMAGE" \
  sh -c 'npm init -y >/dev/null && npm install --silent playwright@1.60.0 && cp /work/capture-screenshots.mjs . && node capture-screenshots.mjs && chown "$HOST_UID:$HOST_GID" /out/*.png'
