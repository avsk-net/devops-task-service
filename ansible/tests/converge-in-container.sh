#!/usr/bin/env bash
# shellcheck disable=SC2015  # "cmd && pass || fail" is the intended check helper pattern here (pass/fail never fails)
# converge-in-container.sh - runs INSIDE a throw-away debian:12 or
# amazonlinux:2023 container (started by run-tests.sh, repo mounted read-only
# at /repo, no --privileged, no docker socket). It:
#   1. installs a test-only toolchain (python venv + pinned ansible-core) and
#      openssh-server, so the sshd validation path has an sshd to talk to;
#   2. dry-runs the playbook (--check --diff) on the pristine container;
#   3. converges it, then converges again and REQUIRES changed=0 (idempotency);
#   4. checks the results (files, modes, effective sshd config, health script);
#   5. proves the webhook secret is written 0600 and never printed;
#   6. proves a bad sshd setting is rejected by `sshd -t` and the file is kept.
# Exit code 0 only if every check passed.
set -euo pipefail

# shellcheck source=/dev/null
# shellcheck source=/dev/null
. /repo/ansible/tests/versions.env

export ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0 PY_COLORS=0
export DEBIAN_FRONTEND=noninteractive
# Quiet a harmless cryptography deprecation notice printed by ansible-core.
export PYTHONWARNINGS=ignore
FAILS=0
step() { printf '\n==== %s ====\n' "$*"; }
ok()   { printf 'PASS: %s\n' "$*"; }
bad()  { printf 'FAIL: %s\n' "$*"; FAILS=$((FAILS + 1)); }

# shellcheck disable=SC1091  # exists only inside the test container
. /etc/os-release
printf 'Container OS: %s (id=%s)\n' "$PRETTY_NAME" "$ID"

# --- 1. test-only bootstrap (NOT part of the playbook) --------------------------
step "Bootstrap: python, ansible-core ${ANSIBLE_CORE_VERSION}, openssh-server"
case "$ID" in
  debian | ubuntu)
    apt-get update -qq
    # python3-apt: needed by ansible's apt module (it runs with /usr/bin/python3).
    apt-get install -y -qq --no-install-recommends \
      python3 python3-venv python3-pip python3-apt ca-certificates openssh-server >/dev/null
    PY=python3
    mkdir -p /run/sshd # sshd -t refuses to run without its privilege-separation dir
    ;;
  amzn)
    dnf install -y -q python3.11 python3.11-pip openssh-server >/dev/null
    PY=python3.11
    ;;
  *) echo "unsupported test image: $ID"; exit 2 ;;
esac
ssh-keygen -A >/dev/null # host keys, otherwise sshd -t/-T report "no hostkeys available"

"$PY" -m venv /opt/venv
/opt/venv/bin/pip install -q --disable-pip-version-check "ansible-core==${ANSIBLE_CORE_VERSION}"
export PATH=/opt/venv/bin:$PATH
export ANSIBLE_COLLECTIONS_PATH=/opt/collections
ansible-galaxy collection install -r /repo/ansible/requirements.yml -p /opt/collections >/dev/null
ansible --version | head -1

# The playbook is run straight from the read-only mount.
cd /repo/ansible
PB=(ansible-playbook -i tests/inventory.ini site.yml)

# recap_changed FILE -> number after "changed=" on the host recap line.
recap_changed() { sed -n 's/^localhost .*changed=\([0-9]*\) .*/\1/p' "$1" | tail -1; }
recap_failed()  { sed -n 's/^localhost .*failed=\([0-9]*\) .*/\1/p' "$1" | tail -1; }

# --- 2. dry run on the pristine container -------------------------------------
step "Run 0: --check --diff on a fresh container (must succeed and change nothing)"
echo "\$ ${PB[*]} --check --diff"
if "${PB[@]}" --check --diff >/tmp/run0.log 2>&1; then
  tail -n 25 /tmp/run0.log
  ok "check mode succeeded"
  [ ! -e /usr/local/bin/system_health.sh ] && ok "check mode installed nothing" || bad "check mode changed the system"
else
  cat /tmp/run0.log; bad "check mode failed"
fi

# --- 3. converge twice ----------------------------------------------------------
step "Run 1: first convergence"
echo "\$ ${PB[*]}"
if "${PB[@]}" >/tmp/run1.log 2>&1; then rc1=0; else rc1=$?; fi
cat /tmp/run1.log
[ "$rc1" -eq 0 ] && ok "run 1 succeeded" || bad "run 1 failed (rc=$rc1)"

step "Run 2: idempotency (must report changed=0)"
echo "\$ ${PB[*]}"
if "${PB[@]}" >/tmp/run2.log 2>&1; then rc2=0; else rc2=$?; fi
cat /tmp/run2.log
c2=$(recap_changed /tmp/run2.log); f2=$(recap_failed /tmp/run2.log)
echo "IDEMPOTENCY run2: changed=${c2:-?} failed=${f2:-?} rc=${rc2}"
if [ "$rc2" -eq 0 ] && [ "${c2:-x}" = "0" ] && [ "${f2:-x}" = "0" ]; then
  ok "second run changed=0"
else
  bad "second run was not idempotent"
fi

# --- 4. inspect the result -------------------------------------------------------
step "Resulting state"
ls -l /usr/local/bin/system_health.sh /etc/cron.d/system-health \
  /etc/sysctl.d/90-hardening.conf /etc/ssh/sshd_config.d/00-hardening.conf \
  /etc/crontab /etc/ssh/sshd_config /var/log/system_health
echo "--- /etc/ssh/sshd_config.d/00-hardening.conf"
cat /etc/ssh/sshd_config.d/00-hardening.conf
echo "--- effective sshd settings (sshd -T)"
/usr/sbin/sshd -T | grep -E '^(permitrootlogin|passwordauthentication|x11forwarding|maxauthtries) '
echo "--- /etc/sysctl.d/90-hardening.conf (first 14 lines)"
head -n 14 /etc/sysctl.d/90-hardening.conf
echo "--- ip_forward is not set by the drop-in:"
grep -c ip_forward /etc/sysctl.d/90-hardening.conf || true
echo "--- /etc/cron.d/system-health"
cat /etc/cron.d/system-health
case "$ID" in
  debian | ubuntu) echo "--- 20auto-upgrades"; cat /etc/apt/apt.conf.d/20auto-upgrades ;;
  amzn) echo "--- dnf automatic.conf [commands] keys"; grep -E '^(upgrade_type|apply_updates)' /etc/dnf/automatic.conf ;;
esac
[ -e /etc/default/system-health ] && bad "env file exists without a webhook URL" || ok "no /etc/default/system-health when no webhook URL is given"
[ "$(stat -c %a /etc/crontab)" = 600 ] && ok "/etc/crontab is 0600" || bad "/etc/crontab mode"

step "Health script: run the installed copy as cron would (report + exit code)"
set +e
/usr/local/bin/system_health.sh --log-file /var/log/system_health/health_log.txt
hrc=$?
set -e
echo "system_health.sh exit code: ${hrc}"
case "$hrc" in 0 | 1 | 2) ok "health script executed (0/1/2 are valid results)" ;; *) bad "health script failed with $hrc" ;; esac
ls -l /var/log/system_health/health_log.txt

# --- 5. webhook secret handling -------------------------------------------------
step "Webhook URL: provided via environment, written 0600, never printed (--diff on)"
FAKE_TOKEN="FAKE-TOKEN-$$-abcdef"
export HEALTH_WEBHOOK_URL="https://discord.com/api/webhooks/000000/${FAKE_TOKEN}"
echo "\$ HEALTH_WEBHOOK_URL=<fake discord url> ${PB[*]} --diff"
if "${PB[@]}" --diff >/tmp/run3.log 2>&1; then rc3=0; else rc3=$?; fi
grep -E 'TASK \[health_check : (Write the webhook|Check the webhook)|^localhost ' /tmp/run3.log
[ "$rc3" -eq 0 ] && ok "run with webhook succeeded" || { cat /tmp/run3.log; bad "run with webhook failed"; }
if grep -q "$FAKE_TOKEN" /tmp/run3.log; then bad "secret leaked into Ansible output"; else ok "secret not present anywhere in the output (no_log + diff: false)"; fi
[ "$(stat -c '%a %U' /etc/default/system-health)" = "600 root" ] && ok "env file is 0600 root" || bad "env file mode/owner"
echo "--- /etc/default/system-health with the value masked:"
sed "s#${FAKE_TOKEN}#<masked>#" /etc/default/system-health
echo "\$ (again) ${PB[*]}"
"${PB[@]}" >/tmp/run4.log 2>&1 || true
c4=$(recap_changed /tmp/run4.log)
echo "IDEMPOTENCY run4 (with webhook): changed=${c4:-?}"
[ "${c4:-x}" = "0" ] && ok "re-run with webhook changed=0" || bad "re-run with webhook not idempotent"
unset HEALTH_WEBHOOK_URL

# --- 6. sshd validation really protects the config -------------------------------
step "sshd -t validation: a bad value must be rejected and the file left untouched"
before=$(sha256sum /etc/ssh/sshd_config.d/00-hardening.conf)
echo "\$ ${PB[*]} --tags ssh -e hardening_ssh_max_auth_tries=bogus"
if "${PB[@]}" --tags ssh -e hardening_ssh_max_auth_tries=bogus >/tmp/run5.log 2>&1; then
  bad "bad sshd value was accepted"
else
  grep -iE 'fatal|failed to validate|bad number|invalid' /tmp/run5.log | head -n 6
  ok "playbook failed on the invalid sshd value"
fi
after=$(sha256sum /etc/ssh/sshd_config.d/00-hardening.conf)
[ "$before" = "$after" ] && ok "existing drop-in unchanged after the failed validation" || bad "drop-in was modified"

step "Summary"
if [ "$FAILS" -eq 0 ]; then echo "ALL CHECKS PASSED on ${PRETTY_NAME}"; else echo "${FAILS} CHECK(S) FAILED on ${PRETTY_NAME}"; fi
exit $((FAILS > 0))
