# system_health.sh

A single-file Bash health check for Linux servers. It samples CPU, memory,
every real mounted filesystem, load average and the top processes by memory,
compares them with thresholds, appends a timestamped entry to a log (with its
own rotation) and returns an exit code a monitoring tool can act on.

```
scripts/
  system_health.sh              the check
  tests/test_system_health.sh   plain-bash test runner (no bats)
  systemd/system-health.service hardened oneshot unit
  systemd/system-health.timer   every 5 minutes
  cron.example                  /etc/cron.d alternative to the timer
```

## Requirements

- Linux with `/proc`, **bash >= 4.1** (Amazon Linux 2 has 4.2), and the
  userland found on a minimal Debian/Ubuntu/Amazon Linux install: `awk`
  (mawk or gawk), `df`, `date`, `sort`, `cksum`, `sleep`, `uname`, `nproc`.
- Optional, used when present, otherwise degrades with a notice on stderr:
  `ps` (package `procps`; without it the top-process list is empty), `flock`
  (`util-linux`), `curl` (webhook), `gzip` (`--compress`), `timeout`.
- No root, no `jq`, no Python. BusyBox/Alpine is **not** a supported target
  (its `df`, `ps` and `awk` lack the options used here); use a Debian-family or
  RHEL-family host, or the container image of your choice with those tools.

Tested on `debian:stable-slim` (bash 5.2, mawk) both bare (graceful
degradation: no `ps`/`curl`) and with `procps curl python3` installed, and on
a Linux desktop host.

## Usage

```
scripts/system_health.sh                          # text report, appends to ./health_log.txt
scripts/system_health.sh --json --quiet           # JSON line to the log only
scripts/system_health.sh --disk 80 --cpu 90 --mem 85
scripts/system_health.sh --help
```

| Flag | Default | Meaning |
|------|---------|---------|
| `--cpu N` / `--cpu-crit N` | 90 / 95 | CPU busy %, measured over `--interval` |
| `--mem N` / `--mem-crit N` | 85 / 95 | Memory used % (`MemAvailable` based) |
| `--disk N` / `--disk-crit N` | 80 / 90 | Used % **per mounted filesystem** |
| `--load X` / `--load-crit X` | 1.0 x cores / 2.0 x cores | 5-minute load average |
| `--interval SEC` | 1 | gap between the two `/proc/stat` samples (1-60) |
| `--top N` | 5 | processes listed (0-50) |
| `--comm-only` | off | log process names only, not arguments (arguments can hold secrets) |
| `--json` | off | one-line JSON object per run instead of text |
| `--quiet` | off | nothing on stdout (log and exit code unaffected) |
| `--log-file PATH` | `./health_log.txt` | also env `HEALTH_LOG_FILE`; flag wins |
| `--no-log` | off | do not write a log |
| `--max-size SIZE` | 1M | rotate at this size (`K`/`M`/`G` suffixes) |
| `--keep N` | 5 | rotated files kept (`.1` ... `.N`) |
| `--compress` | off | gzip rotated files |
| `--lock-timeout SEC` | 5 | wait for the log lock before skipping the write |
| `--webhook-cooldown SEC` | 3600 | minimum gap between identical alerts (0 = always) |
| `-h/--help`, `-V/--version` | | |

`--flag value` and `--flag=value` both work. All values are validated; a bad
or unknown flag prints the usage and exits 64.

A metric **above** its warning threshold is a warning, **above** its critical
threshold is critical (a disk at exactly 80% with `--disk 80` is fine). If you
raise a warning level above the default critical level without also passing the
matching `--*-crit`, the critical level follows it up; an explicit `--*-crit`
below its warning level is rejected.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Healthy: nothing above a warning threshold |
| 1 | At least one `[WARNING]` |
| 2 | At least one `[CRITICAL]` (the highest severity across all metrics wins) |
| 64 | Usage error: unknown flag, bad value, crit below warn |
| 69 | A required tool or `/proc` file is missing (not Linux?) |
| 73 | Log file/directory not writable (fail fast; use `--no-log` to skip logging) |

1 and 2 are reserved for health states so a monitor can distinguish "the host
is unhealthy" from "the check itself is broken". Problems *during* a run that
should not hide the health result (a full disk while appending, a failed
webhook, a held lock) are reported on stderr and **never** change the code.

## Output

Text (also what goes in the log):

```
=== system health | 2026-12-12T10:00:00Z | host=web-01 | status=WARNING ===
CPU      : 12.3% busy over 1s, 4 cores  [warn>90% crit>95%]
Memory   : 88.1% used, 950 MiB available of 8000 MiB  [warn>85% crit>95%]
Load avg : 0.40 0.35 0.30 (1/5/15 min, 5 min compared)  [warn>4.00 crit>8.00]
Disks    : (warn>80% crit>90%)
  /                        ext4      45%  20000 of 50000 MiB used  (/dev/nvme0n1p1)
Top 5 processes by memory:
  PID        %MEM   RSS(MiB)  COMMAND
  ...
[WARNING] Memory usage is 88.1%, above warning threshold 85%
```

`--json` emits one object per line (JSON Lines) with `timestamp`, `hostname`,
`status`, `exit_code`, `cpu`, `memory`, `load`, `disks[]`, `top_processes[]` and
a `warnings[]` array of `{level, metric, subject, message}`. Strings are
escaped in pure Bash; bytes that are not printable ASCII become `?` so the
output is always valid JSON.

## Design decisions

- **CPU** is a delta of two `/proc/stat` samples; a single read is the
  average since boot and useless for alerting. `iowait` counts as idle.
- **Memory** uses `MemAvailable`, not `free`'s "used", which counts reclaimable
  page cache and would alarm on every healthy cache-heavy server.
- **Disks**: `df -P -k -T`, skipping pseudo filesystems (tmpfs, devtmpfs,
  overlay, squashfs, proc, cgroup, ...) and reporting a device mounted several
  times (bind mounts, btrfs subvolumes) once. `timeout` guards against hung NFS.
- **Load** compares the 5-minute figure against a threshold derived from the CPU
  count, so the default scales from a 1-core VM to a 64-core host.
- `LC_ALL=C` and a fixed `PATH` are forced inside the script, so behaviour does
  not depend on the caller's locale or on cron's minimal `PATH`.
- **Locking**: one `flock` on `<log>.lock` covers log rotation, the append and
  the alert state. If it is still held after `--lock-timeout`, the run still
  prints its report and returns its health code but skips the log write and
  alert, with a clear message. Rotation is therefore safe against overlapping
  runs and no external `logrotate` is needed.
- **Logs contain process command lines.** Files are created `0640` (umask 027).
  Use `--comm-only` if arguments may carry secrets.

## Log rotation

When `health_log.txt` reaches `--max-size` (default 1 MiB) the next run shifts
`health_log.txt.N-1 -> .N` (oldest dropped), renames the live file to `.1` and
starts a fresh one, optionally gzipping the rotated file. At most `--keep`
rotated files exist, so disk use is bounded by roughly `(keep + 1) x max-size`.

## Slack / Discord alerts

```
export HEALTH_WEBHOOK_URL='https://hooks.slack.com/services/...'   # or a Discord webhook URL
export HEALTH_WEBHOOK_TYPE=auto                                    # auto | slack | discord
```

- The URL comes from the environment only: a flag would be visible in `ps`.
  Internally curl receives it on stdin (`--config -`), not as an argument, and
  the URL is never printed, even on errors.
- `auto` picks Discord's `{"content": ...}` for `discord.com`/`discordapp.com`
  hosts and Slack's `{"text": ...}` otherwise (Mattermost and Rocket.Chat accept
  that too). Set `HEALTH_WEBHOOK_TYPE` explicitly for anything unusual, such as
  Discord's `/slack`-compatible endpoint.
- Sent only when a threshold is exceeded. The message lists the findings
  (never process data).
- **De-duplication**: the state file `<log>.alert_state` stores the time and a
  fingerprint of the *set* of problems (level + metric + mount, not values). An
  unchanged problem is re-sent at most every `--webhook-cooldown` seconds
  (default 1 h); a new problem or an escalation to critical is sent at once; a
  healthy run clears the state so the next problem alerts immediately. There is
  deliberately no "recovered" message.
- curl uses `--connect-timeout 5 --max-time 10 --retry 0`. A failure prints a
  one-line notice, is retried on the next run, and never changes the exit code.

## Install: systemd timer (preferred)

```
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 scripts/systemd/system-health.service scripts/systemd/system-health.timer /etc/systemd/system/
# optional, for alerts (holds a credential, so root-only):
printf 'HEALTH_WEBHOOK_URL=%s\n' 'https://hooks.slack.com/services/...' | sudo tee /etc/default/system-health >/dev/null
sudo chmod 0600 /etc/default/system-health
sudo systemctl daemon-reload
sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer      # next run
journalctl -u system-health.service -n 20      # last reports
sudo tail /var/log/system_health/health_log.txt
```

The unit runs as a `DynamicUser` with `ProtectSystem=strict`, `ProtectHome=read-only`,
`NoNewPrivileges`, `PrivateTmp`, an empty capability set and a syscall filter;
`LogsDirectory=system_health` provides the only writable path,
`/var/log/system_health/`. `systemd-analyze security` rates it 1.5 (OK).
`/proc` is intentionally *not* restricted, because ranking all processes by
memory needs to see them. Consequence: a filesystem mounted below a directory
the unprivileged user cannot traverse (for example a mode-0700 mount point)
is silently left out of the disk report; run the unit as a dedicated user in
the right group if that matters to you.

`SuccessExitStatus=1 2` is deliberate: exit 1 (warning) and 2 (critical) are
valid *results*, so they must not leave the unit in the `failed` state (which
would fire generic "unit failed" alerts and make `systemctl --failed` noisy).
Only a real failure of the script (64/69/73 or a crash) fails the unit. If you
want systemd to flag criticals as failures, use `SuccessExitStatus=1`.

The timer uses `OnCalendar=*:0/5` (every five minutes on the clock),
`Persistent=true` (one catch-up run after downtime) and `RandomizedDelaySec=15`
(fleet jitter).

## Install: cron (alternative)

```
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -d -m 0750 /var/log/system_health
sudo install -m 0644 scripts/cron.example /etc/cron.d/system-health
```

Use one of timer or cron, not both. Cron ignores exit codes; the log and
webhook carry the result.

## Tests

```
scripts/tests/test_system_health.sh
```

Plain Bash, no framework. It covers help/version, usage errors, exit codes
0/1/2/64/73 (deterministic: "healthy" sets every warning level to its maximum,
"warning" sets `--mem 0` because memory use is always above 0; load uses a
fake `/proc` through the test-only `HEALTH_PROC_DIR`), valid JSON, log append,
rotation (plain and gzip), lock contention and six concurrent runs, and the
webhook (unreachable endpoint leaves the exit code unchanged; against a local
fake receiver: Slack vs Discord payloads, cooldown, escalation, recovery).
Tests needing `python3`, `curl` or `ps` are skipped when those are missing.
Lint with `shellcheck -x scripts/system_health.sh scripts/tests/test_system_health.sh`
from the repository root.
