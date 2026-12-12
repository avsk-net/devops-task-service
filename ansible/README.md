# Ansible: basic server hardening + health-check deployment

One playbook (`site.yml`) with two roles:

| Role | What it does |
|------|--------------|
| `hardening` | Automatic security updates, chrony, sysctl network hardening, sshd hardening (only if sshd exists), legacy package removal, a few file permissions, optional login banner |
| `health_check` | Installs `scripts/system_health.sh`, schedules it every 5 minutes (systemd timer, or cron when systemd is not the init), writes the optional webhook file, runs the script once as a smoke test |

It works on **Amazon Linux 2023 (dnf)** and **Debian/Ubuntu (apt)**. The roles
choose package and service names from `ansible_os_family`.

```
ansible/
  ansible.cfg  site.yml  requirements.yml  requirements-ssm.yml  .ansible-lint
  inventory/hosts.example.ini        SSH and SSM examples
  roles/hardening/                   tasks/, defaults/ (all variables), vars/ (per OS), templates/, handlers/
  roles/health_check/
  tests/run-tests.sh                 lint + syntax check + container convergence, only Docker needed
```

## Prerequisites

- Controller: `ansible-core >= 2.19` (tested with 2.19.15), Python >= 3.11,
  and `ansible-galaxy collection install -r requirements.yml`
  (only `community.general`, pinned).
- Target: Amazon Linux 2023 or Debian 12 / Ubuntu 22.04+, Python 3, a user with
  sudo (or root over a non-SSH connection).
- The play reads `../scripts/` from this repository, so run it from a checkout.

## How to run

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml
cp inventory/hosts.example.ini inventory/hosts.ini     # edit; hosts.ini is git-ignored

# 1. Always dry-run first: shows what WOULD change, changes nothing.
ansible-playbook -i inventory/hosts.ini site.yml --check --diff
# 2. Apply.
ansible-playbook -i inventory/hosts.ini site.yml
# 3. Run again: a converged host reports changed=0.
# One half only:   --tags hardening     or    --tags health
# Finer tags:      updates time sysctl ssh banner packages permissions
#                  webhook systemd cron smoke
```

Webhook alerts are optional. Provide the URL at run time, never in the repo:

```bash
export HEALTH_WEBHOOK_URL='https://discord.com/api/webhooks/...'   # or put health_check_webhook_url in an ansible-vault file
ansible-playbook -i inventory/hosts.ini site.yml
```

The URL goes to `/etc/default/system-health` (root, `0600`). The task uses
`no_log` and `diff: false`, so it is not printed, even with `--diff`.

### Connecting: SSH or SSM

- **SSH host**: the normal case, see the first example in
  `inventory/hosts.example.ini`. Connect as a non-root user with sudo; the
  hardening role sets `PermitRootLogin no` and refuses to run if Ansible itself
  logs in as root over SSH.
- **The Terraform EC2 instance** has no SSH, no key pair and a security group
  that only allows tcp/80; it is managed through AWS SSM. Two ways to run this
  playbook there:
  1. `community.aws.aws_ssm` connection plugin from your machine (example in
     the inventory file). **It needs an S3 bucket**: the plugin cannot send
     files over the SSM session, so modules and the files the roles copy are
     staged in the bucket. The repository's Terraform does not create one and
     the instance role has no S3 access yet, so you must add both. Needs
     `requirements-ssm.yml`, `boto3` and the AWS `session-manager-plugin`.
  2. Open an SSM Session Manager shell on the instance, check out the repo and
     run with `-i 'localhost,' -c local -e ansible_become=false` as root.
     No S3 bucket needed.
  **Neither SSM path could be tested here** (no AWS access); they are
  documented from the plugin documentation. On that host the sshd tasks are
  skipped automatically because sshd is not installed.

## Variables

Role defaults live in `roles/*/defaults/main.yml`; override them in inventory,
`group_vars` or with `-e`.

| Variable | Default | Meaning |
|----------|---------|---------|
| `hardening_auto_updates_enabled` | `true` | security-only automatic updates, no automatic reboot |
| `hardening_time_sync_enabled` | `true` | chrony installed and enabled (its config is not touched) |
| `hardening_sysctl_enabled` | `true` | write `/etc/sysctl.d/90-hardening.conf` |
| `hardening_sysctl_apply_live` | `true` | also apply it now (auto-skipped in containers) |
| `hardening_sysctl_settings` | list | key / value / why triples; override to change values |
| `hardening_ssh_enabled` | `true` | harden sshd, only if `/usr/sbin/sshd` exists |
| `hardening_ssh_permit_root_login` | `"no"` | sshd `PermitRootLogin` |
| `hardening_ssh_password_authentication` | `"no"` | sshd `PasswordAuthentication` (opt out if you have no keys yet) |
| `hardening_ssh_x11_forwarding` | `"no"` | sshd `X11Forwarding` |
| `hardening_ssh_max_auth_tries` | `3` | sshd `MaxAuthTries` |
| `hardening_ssh_allow_root_connection` | `false` | bypass the "do not lock out the root SSH user" guard |
| `hardening_login_banner_enabled` | `false` (opt-in) | write `/etc/issue.net` and set sshd `Banner` |
| `hardening_remove_legacy_packages` | `true` | remove telnet/rsh/NIS/TFTP server packages if installed |
| `hardening_file_permissions` | `/etc/crontab` and `/etc/ssh/sshd_config` to `0600` | applied only if the file exists |
| `health_check_cpu_warn` / `_crit` | `90` / `95` | percent, same defaults as the script |
| `health_check_mem_warn` / `_crit` | `85` / `95` | percent |
| `health_check_disk_warn` / `_crit` | `80` / `90` | percent, per mount |
| `health_check_webhook_url` | env `HEALTH_WEBHOOK_URL` | empty means no env file and no alerts |
| `health_check_webhook_type` | env `HEALTH_WEBHOOK_TYPE` | `slack`, `discord` or empty (auto) |
| `health_check_smoke_test` | `true` | run the script once after deploying |
| `health_check_install_path` | `/usr/local/bin/system_health.sh` | where the script goes |
| `health_check_log_dir` | `/var/log/system_health` | log directory (see notes) |

Notes on the health check:

- **systemd**: the units are copied unchanged from `scripts/systemd/`; the
  thresholds are applied through a drop-in
  (`system-health.service.d/10-thresholds.conf`). The unit's
  `LogsDirectory=system_health` creates and owns the log directory, so the role
  does not touch it there.
- **cron fallback** (used when `ansible_service_mgr` is not `systemd`): writes
  `/etc/cron.d/system-health` and creates the log directory `root:root 0750`.
  The cron daemon must be running.
- **Log rotation** is done by the script itself (1 MiB, 5 generations); no
  logrotate config is installed.
- If you stop providing the webhook URL later, the existing env file is
  left in place; delete it by hand to turn alerts off.

## What each hardening item protects against

| Item | Protects against |
|------|------------------|
| Automatic security updates (`unattended-upgrades` / `dnf-automatic`, security only) | Known vulnerabilities that already have a fix. Security-only keeps the chance of a surprise breaking upgrade low. |
| chrony | Clock drift: breaks TLS validation, token expiry and log correlation. |
| `rp_filter=1` | IP spoofing (packets with a source that cannot arrive on that interface). |
| `accept_source_route=0`, `accept_redirects=0`, `secure_redirects=0`, `send_redirects=0` | Attackers steering or rerouting traffic with source routing or ICMP redirects. |
| `tcp_syncookies=1` | SYN-flood denial of service. |
| `icmp_echo_ignore_broadcasts=1` | Being used as a smurf amplifier. |
| `log_martians=1` | Not a protection but a detection signal for spoofed packets. |
| `kptr_restrict=2`, `dmesg_restrict=1` | Kernel address leaks that make kernel exploits easier. |
| sshd: no root login, no passwords, no X11, `MaxAuthTries 3` | Brute-force and credential-stuffing against SSH, a known account name, and exposure of the client's X display. |
| Legacy package removal | Clear-text remote-access services nobody should run. |
| `/etc/crontab`, `/etc/ssh/sshd_config` `0600` | Local users reading or planning around root's schedule and sshd config. |
| Health-script env file `0600` | The webhook URL is a credential. |

Deliberately **not** touched: `net.ipv4.ip_forward` (Docker needs it), `/tmp`
mount options, Docker, the SSM agent, the firewall (the security group is the
firewall here) and anything that restarts a service in a way that drops
sessions (sshd is reloaded, never restarted).

Safety notes: sshd changes are written as a drop-in and validated with
`sshd -t` before they replace the file; afterwards `sshd -T` is checked to
confirm the settings are really effective. Make sure key-based login for a
non-root user works **before** running this against an SSH host, because
`PasswordAuthentication no` removes the fallback.
`rp_filter=1` can drop traffic on hosts with asymmetric routing; set
`hardening_sysctl_settings` to loose mode (`2`) there.

On Amazon Linux 2023, repositories are pinned to a release version, so
`dnf-automatic` only sees security updates within that release. Moving to a
newer release is a deliberate step (`dnf upgrade --releasever=latest`) and a
kernel update still needs a reboot you schedule yourself.

## What this is NOT

This is a **basic** baseline, not CIS compliance and not a security audit.
Sensible next steps, in rough priority order:

- a maintained CIS benchmark role (for example the ansible-lockdown roles) with
  its own scoring, instead of hand-picked items;
- `auditd` rules and log shipping (the host already ships app logs to CloudWatch);
- file integrity monitoring (AIDE) and malware scanning;
- `fail2ban` or equivalent where SSH is exposed (not needed behind SSM);
- IMDSv2-only enforcement and a minimal IAM instance role (done in Terraform,
  not here);
- kernel module blacklisting, `/etc/security/limits`, password policy and
  `umask` defaults, if the host ever has interactive users;
- an automatic-reboot policy (for example `needrestart` / a maintenance window).

## Testing

```bash
ansible/tests/run-tests.sh            # needs only Docker and internet access
ansible/tests/run-tests.sh lint       # lint + syntax-check only
```

It builds a small tools image with pinned `ansible-core` and `ansible-lint`
(versions in `tests/versions.env`), then converges throw-away `debian:12` and
`amazonlinux:2023` containers (unprivileged, repo mounted read-only,
`ansible_connection=local`). For each distro it checks: a `--check --diff` dry
run changes nothing, the first run succeeds, the **second run reports
`changed=0`**, the health script is installed and runs, sshd validation
accepts good settings and rejects a bad one, the webhook secret is `0600` and
never printed. Evidence is in `docs/evidence/ansible/`.

### What the tests cannot prove

Containers have no systemd and no writable `/proc/sys`, so these paths are
written and linted but **not executed**:

- the systemd path of `health_check` (units, drop-in, `daemon-reload`,
  enabling the timer); in containers the cron path runs instead;
- enabling `chrony` and the update timers (`dnf-automatic.timer`,
  `apt-daily*.timer`), and reloading sshd;
- applying sysctl values to the running kernel (the file is written and
  checked; the live apply is skipped when a container is detected);
- the real `unattended-upgrades` / `dnf-automatic` runs, SSM connections, and
  Ubuntu (only Debian 12 and Amazon Linux 2023 were converged).
