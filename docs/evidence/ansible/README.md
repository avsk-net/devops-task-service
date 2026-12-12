# Ansible evidence

Output of `ansible/tests/run-tests.sh`, unedited. Each file starts with the
command and ends with its exit code.

| File | What it shows |
|------|---------------|
| `lint.txt` | `ansible-lint` 25.12.2, profile `production`, run in a pinned container: 0 failures, 0 warnings |
| `syntax-check.txt` | `ansible-playbook --syntax-check` with ansible-core 2.19.15 |
| `converge-debian.txt` | `debian:12` container: dry run, run 1, run 2 (idempotency), file/permission checks, health script run, webhook secret handling, sshd validation rejecting a bad value |
| `converge-amazonlinux.txt` | the same on `amazonlinux:2023` |
| `idempotency.txt` | the second-run recaps (`changed=0`) from both distros |

Limits: the containers have no systemd and no writable `/proc/sys`, so the
cron path of `health_check` runs instead of the systemd timer, and enabling
services and applying sysctl values live are skipped. See "What the tests
cannot prove" in `ansible/README.md`. The recorded health-script exit code 1
(warning) is a genuine result (a bind-mounted host filesystem at 82% disk use, above the 80% warning threshold, seen from
inside the container), not an error: 0, 1 and 2 are all valid results.
