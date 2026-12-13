#!/usr/bin/env bash
# verify_systemd_units.sh - static check of the systemd service and timer with
# `systemd-analyze verify`, without installing anything on the host.
#
# The units reference /usr/local/bin/system_health.sh, which does not exist on a
# CI runner or laptop. The check therefore runs on temporary copies whose
# ExecStart path points to the script in this checkout. Only that path is
# rewritten; every other directive is verified exactly as shipped.
#
# This catches misspelled or unknown directives, bad values and a missing
# ExecStart binary. It does NOT check that Unit= in the timer names an existing
# unit, and it does NOT prove that the timer fires on a real host.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

command -v systemd-analyze >/dev/null || { echo "systemd-analyze not found" >&2; exit 69; }

for unit in system-health.service system-health.timer; do
  sed "s#/usr/local/bin/system_health.sh#${root}/scripts/system_health.sh#g" \
    "${root}/scripts/systemd/${unit}" >"${tmp}/${unit}"
done

echo "systemd-analyze verify (temporary copies in ${tmp})"
# Environment problems of the machine running the check (other units, missing
# /run access) are not ours; only complaints that name our two units count.
out="$(systemd-analyze verify "${tmp}/system-health.service" "${tmp}/system-health.timer" 2>&1 || true)"
mine="$(printf '%s\n' "$out" | grep -E 'system-health\.(service|timer)' || true)"

if [ -n "$mine" ]; then
  printf '%s\n' "$mine"
  echo "FAIL: systemd-analyze reported problems in the system-health units" >&2
  exit 1
fi
echo "PASS: no findings for system-health.service / system-health.timer"
