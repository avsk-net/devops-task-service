#!/usr/bin/env bash
#
# system_health.sh - one-shot host health check for production servers.
#
# Collects CPU, memory, per-filesystem disk usage, load average and the top
# processes by memory, compares them with thresholds, appends a timestamped
# entry to a log file (with built-in size-based rotation) and exits with a
# monitoring-friendly status code:
#
#   0 healthy   1 warning   2 critical   (64/69/73: the script itself failed)
#
# Design notes (the "why" behind the non-obvious choices):
#   * Pure Linux userland: /proc plus df, ps, awk, date, sort, cksum. No jq,
#     python or root needed. Optional helpers (flock, curl, gzip, timeout) are
#     used when present and degrade with a notice when they are not.
#   * Needs bash >= 4.1 (Amazon Linux 2 ships 4.2). Avoids namerefs and
#     expansions of empty arrays, which break on older bash with `set -u`.
#   * LC_ALL=C is forced so every number uses '.' as decimal separator and
#     every awk/sort/regex behaves identically regardless of the caller's locale.
#   * CPU usage is a delta between two /proc/stat samples taken --interval
#     seconds apart. A single read would give the average since boot, which is
#     useless for alerting.
#   * Memory uses MemAvailable (what the kernel says can be allocated without
#     swapping), not "free", which counts reclaimable page cache as used.
#   * Webhook secrets only come from the environment, never from flags (flags
#     are visible in `ps`) and never from the source.
#
# Run with --help for the full option list.

set -euo pipefail

# --- Environment hardening ---------------------------------------------------
export LC_ALL=C
# cron runs with a tiny PATH; pin a sane one so the tools below are found
# (this also stops a poisoned inherited PATH from substituting binaries).
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# Log entries include process command lines, so keep them group-readable at most.
umask 027

readonly VERSION="1.0.0"
PROGNAME=${0##*/}
readonly PROGNAME

# --- Exit codes ---------------------------------------------------------------
# 0/1/2 are health states (Nagios convention). 64+ follow sysexits.h and mean
# "the check itself could not run", so a monitor can tell them apart.
readonly EX_OK=0
readonly EX_WARNING=1
readonly EX_CRITICAL=2
readonly EX_USAGE=64        # bad flag or value
readonly EX_UNAVAILABLE=69  # required tool or /proc file missing
readonly EX_CANTCREAT=73    # log file / directory not writable

# --- Defaults (all overridable by flags) --------------------------------------
CPU_WARN=90;  CPU_CRIT=""   # percent; CRIT empty = "use default, but never below WARN"
MEM_WARN=85;  MEM_CRIT=""
DISK_WARN=80; DISK_CRIT=""
LOAD_WARN=""; LOAD_CRIT=""  # empty = derive from CPU count (1.0x / 2.0x)
readonly DEFAULT_CPU_CRIT=95 DEFAULT_MEM_CRIT=95 DEFAULT_DISK_CRIT=90

INTERVAL=1                  # seconds between the two CPU samples
TOP_N=5                     # processes listed
CMD_MAX=100                 # truncate command lines to this many characters
COMM_ONLY=0                 # 1 = log only the executable name, not its arguments
JSON=0
QUIET=0
NO_LOG=0
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_SIZE=1048576            # rotate when the log reaches 1 MiB
KEEP=5                      # rotated files kept (health_log.txt.1 ... .5)
COMPRESS=0                  # gzip rotated files
LOCK_TIMEOUT=5              # seconds to wait for the log lock
WEBHOOK_COOLDOWN=3600       # seconds before an unchanged alert is re-sent

# Test seam: lets the test-suite point at fake /proc files. Not for production.
PROC_DIR="${HEALTH_PROC_DIR:-/proc}"

# Filesystem types that are not real storage (anchored regex for awk).
readonly SKIP_FS_TYPES='^(tmpfs|devtmpfs|devpts|proc|sysfs|cgroup|cgroup2|overlay|squashfs|ramfs|efivarfs|securityfs|debugfs|tracefs|fusectl|configfs|pstore|mqueue|hugetlbfs|bpf|autofs|binfmt_misc|nsfs|rpc_pipefs|iso9660|udf|fuse[.]lxcfs|fuse[.]gvfsd-fuse)$'

# --- Run state ----------------------------------------------------------------
STATUS_CODE=$EX_OK
ALERTS=()          # TAB-separated records: level, metric, subject, message
DISKS=()           # TAB-separated: mount, fstype, device, size_mib, used_mib, pct
PROCS=()           # TAB-separated: pid, rss_mib, mem_pct, command
TMP_PAYLOAD=""     # temp file for the webhook body, removed by the EXIT trap
LOCK_FD=""         # fd holding the flock, closed automatically at exit

# --- Small helpers ------------------------------------------------------------
err()    { printf '%s: error: %s\n' "$PROGNAME" "$*" >&2; }
notice() { printf '%s: notice: %s\n' "$PROGNAME" "$*" >&2; }

usage() {
  cat <<EOF
Usage: $PROGNAME [options]

Collect CPU, memory, disk, load and top-process data, compare it with
thresholds, append a timestamped entry to a log and exit 0/1/2.

Thresholds (a metric above WARN is a warning, above CRIT is critical):
  --cpu N            CPU usage warning, percent 0-100         (default 90)
  --cpu-crit N       CPU usage critical, percent              (default 95)
  --mem N            Memory used warning, percent 0-100       (default 85)
  --mem-crit N       Memory used critical, percent            (default 95)
  --disk N           Disk used warning per mount, percent     (default 80)
  --disk-crit N      Disk used critical per mount, percent    (default 90)
  --load X           5-minute load average warning            (default 1.0 x CPU cores)
  --load-crit X      5-minute load average critical           (default 2.0 x CPU cores)
  If you raise a warning threshold above the default critical one without
  giving the matching --*-crit, the critical threshold follows it upward.
  An explicit --*-crit below its warning threshold is rejected.

Collection:
  --interval SEC     Seconds between the two CPU samples, 1-60 (default 1)
  --top N            Number of top memory processes, 0-50      (default 5)
  --comm-only        Log only process names, not full command lines (command
                     lines can contain secrets passed as arguments)

Output:
  --json             One JSON object per run instead of text (stdout and log)
  --quiet            Print nothing to stdout (log and exit code still work)
  --log-file PATH    Log file (default ./health_log.txt, env HEALTH_LOG_FILE)
  --no-log           Do not write the log file
  --max-size SIZE    Rotate when the log reaches SIZE bytes; K/M/G suffixes
                     allowed                                   (default 1M)
  --keep N           Rotated files to keep, 1-100              (default 5)
  --compress         gzip rotated files (health_log.txt.1.gz ...)
  --lock-timeout SEC Wait up to SEC seconds for the log lock, 0-300 (default 5);
                     if still held, the log write and alert are skipped

Alerting (environment only, so secrets never show up in 'ps' or shell history):
  HEALTH_WEBHOOK_URL    Slack or Discord incoming-webhook URL. Unset = no alerts.
  HEALTH_WEBHOOK_TYPE   slack | discord | auto (default auto: discord.com and
                        discordapp.com hosts get {"content":..}, anything else
                        gets Slack-style {"text":..})
  --webhook-cooldown SEC  Re-send an unchanged alert at most every SEC seconds,
                        0-604800; 0 = always send              (default 3600)
  Alerts are sent only when a threshold is exceeded; a changed set of problems
  (new metric, escalation to critical) is sent immediately. Delivery problems
  are reported on stderr and never change the exit code.

Other:
  -h, --help         Show this help
  -V, --version      Show version

Exit codes:
  0   healthy
  1   at least one WARNING
  2   at least one CRITICAL (the highest severity wins)
  64  usage error (bad or unknown flag/value)
  69  a required tool or /proc file is missing
  73  log file or directory not writable
EOF
}

# usage_error MESSAGE: report a bad invocation, show usage, exit 64.
usage_error() {
  err "$*"
  usage >&2
  exit "$EX_USAGE"
}

# parse_int VAR OPTION VALUE MIN MAX: validate an integer, store it in VAR.
# The 10# prefix stops bash reading "010" as octal.
parse_int() {
  local var=$1 opt=$2 val=$3 min=$4 max=$5
  [[ $val =~ ^[0-9]{1,9}$ ]] || usage_error "$opt expects an integer (got '$val')"
  val=$((10#$val))
  if ((val < min || val > max)); then
    usage_error "$opt must be between $min and $max (got $val)"
  fi
  printf -v "$var" '%s' "$val"
}

# parse_decimal VAR OPTION VALUE: validate a non-negative decimal like 4 or 1.5.
parse_decimal() {
  local var=$1 opt=$2 val=$3
  [[ $val =~ ^[0-9]{1,6}(\.[0-9]{1,3})?$ ]] ||
    usage_error "$opt expects a non-negative number such as 4 or 1.5 (got '$val')"
  # Normalise ("007" -> "7.00") so the value is always a valid JSON number.
  printf -v "$var" '%s' "$(awk -v v="$val" 'BEGIN { printf "%.2f", v }')"
}

# parse_size VAR OPTION VALUE: bytes, optionally with K/M/G (binary) suffix.
parse_size() {
  local var=$1 opt=$2 val=$3 n
  [[ $val =~ ^([0-9]{1,12})([KkMmGg]?)$ ]] ||
    usage_error "$opt expects a size such as 1048576, 512K, 1M or 1G (got '$val')"
  n=$((10#${BASH_REMATCH[1]}))
  case ${BASH_REMATCH[2]} in
    [Kk]) n=$((n * 1024)) ;;
    [Mm]) n=$((n * 1024 * 1024)) ;;
    [Gg]) n=$((n * 1024 * 1024 * 1024)) ;;
    *) ;;
  esac
  ((n >= 1)) || usage_error "$opt must be at least 1 byte"
  printf -v "$var" '%s' "$n"
}

# num_gt A B: true when A > B (floating point, via awk).
num_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'
}

# --- Argument parsing -----------------------------------------------------------
parse_args() {
  local opt val has_val
  while (($#)); do
    opt=$1
    val=""
    has_val=0
    # Accept both "--cpu 90" and "--cpu=90".
    if [[ $opt == --*=* ]]; then
      val=${opt#*=}
      opt=${opt%%=*}
      has_val=1
    fi

    # Options that take a value: fetch it from the next argument if needed.
    case $opt in
      --cpu | --cpu-crit | --mem | --mem-crit | --disk | --disk-crit | --load | \
        --load-crit | --interval | --top | --log-file | --max-size | --keep | \
        --lock-timeout | --webhook-cooldown)
        if ((!has_val)); then
          (($# >= 2)) || usage_error "option $opt requires a value"
          val=$2
          shift
        fi
        ;;
      --json | --quiet | --no-log | --compress | --comm-only | -h | --help | -V | --version)
        ((!has_val)) || usage_error "option $opt does not take a value"
        ;;
      *)
        usage_error "unknown option: $opt"
        ;;
    esac
    shift # the option itself (its value, if separate, was shifted above)

    case $opt in
      --cpu)               parse_int CPU_WARN "$opt" "$val" 0 100 ;;
      --cpu-crit)          parse_int CPU_CRIT "$opt" "$val" 0 100 ;;
      --mem)               parse_int MEM_WARN "$opt" "$val" 0 100 ;;
      --mem-crit)          parse_int MEM_CRIT "$opt" "$val" 0 100 ;;
      --disk)              parse_int DISK_WARN "$opt" "$val" 0 100 ;;
      --disk-crit)         parse_int DISK_CRIT "$opt" "$val" 0 100 ;;
      --load)              parse_decimal LOAD_WARN "$opt" "$val" ;;
      --load-crit)         parse_decimal LOAD_CRIT "$opt" "$val" ;;
      --interval)          parse_int INTERVAL "$opt" "$val" 1 60 ;;
      --top)               parse_int TOP_N "$opt" "$val" 0 50 ;;
      --log-file)          [[ -n $val ]] || usage_error "$opt must not be empty"
                           LOG_FILE=$val ;;
      --max-size)          parse_size MAX_SIZE "$opt" "$val" ;;
      --keep)              parse_int KEEP "$opt" "$val" 1 100 ;;
      --lock-timeout)      parse_int LOCK_TIMEOUT "$opt" "$val" 0 300 ;;
      --webhook-cooldown)  parse_int WEBHOOK_COOLDOWN "$opt" "$val" 0 604800 ;;
      --json)              JSON=1 ;;
      --quiet)             QUIET=1 ;;
      --no-log)            NO_LOG=1 ;;
      --compress)          COMPRESS=1 ;;
      --comm-only)         COMM_ONLY=1 ;;
      -h | --help)         usage; exit "$EX_OK" ;;
      -V | --version)      printf '%s %s\n' "$PROGNAME" "$VERSION"; exit "$EX_OK" ;;
      *)                   usage_error "unhandled option: $opt" ;; # unreachable
    esac
  done
}

# --- Setup and validation -------------------------------------------------------
require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    err "required command not found: $1"
    exit "$EX_UNAVAILABLE"
  }
}

preflight() {
  local c f
  for c in awk df date sleep sort cksum uname; do
    require_cmd "$c"
  done
  for f in stat meminfo loadavg; do
    [[ -r $PROC_DIR/$f ]] || {
      err "cannot read $PROC_DIR/$f (this script needs Linux /proc)"
      exit "$EX_UNAVAILABLE"
    }
  done
}

# Count online CPUs (nproc honours cgroup/affinity limits; fall back to /proc).
cpu_count() {
  local n=""
  if command -v nproc >/dev/null 2>&1; then
    n=$(nproc 2>/dev/null || true)
  fi
  if [[ ! $n =~ ^[0-9]+$ ]] || ((n < 1)); then
    n=$(grep -c '^processor' "$PROC_DIR/cpuinfo" 2>/dev/null || true)
  fi
  if [[ ! $n =~ ^[0-9]+$ ]] || ((n < 1)); then
    n=1
  fi
  printf '%s' "$n"
}

# Fill in thresholds the user did not set and cross-check warn <= crit.
resolve_thresholds() {
  # Critical not given: use the default, but never below the warning level.
  [[ -n $CPU_CRIT ]]  || { CPU_CRIT=$DEFAULT_CPU_CRIT;   ((CPU_WARN <= CPU_CRIT))   || CPU_CRIT=$CPU_WARN; }
  [[ -n $MEM_CRIT ]]  || { MEM_CRIT=$DEFAULT_MEM_CRIT;   ((MEM_WARN <= MEM_CRIT))   || MEM_CRIT=$MEM_WARN; }
  [[ -n $DISK_CRIT ]] || { DISK_CRIT=$DEFAULT_DISK_CRIT; ((DISK_WARN <= DISK_CRIT)) || DISK_CRIT=$DISK_WARN; }

  CORES=$(cpu_count)
  # Load average is "runnable tasks": 1.0 per core means fully busy, so that is
  # the warning level and 2x is already queueing badly.
  [[ -n $LOAD_WARN ]] || LOAD_WARN=$(awk -v c="$CORES" 'BEGIN { printf "%.2f", c * 1.0 }')
  if [[ -z $LOAD_CRIT ]]; then
    LOAD_CRIT=$(awk -v c="$CORES" 'BEGIN { printf "%.2f", c * 2.0 }')
    if num_gt "$LOAD_WARN" "$LOAD_CRIT"; then
      LOAD_CRIT=$LOAD_WARN
    fi
  fi

  ((CPU_WARN <= CPU_CRIT))   || usage_error "--cpu-crit ($CPU_CRIT) must be >= --cpu ($CPU_WARN)"
  ((MEM_WARN <= MEM_CRIT))   || usage_error "--mem-crit ($MEM_CRIT) must be >= --mem ($MEM_WARN)"
  ((DISK_WARN <= DISK_CRIT)) || usage_error "--disk-crit ($DISK_CRIT) must be >= --disk ($DISK_WARN)"
  if num_gt "$LOAD_WARN" "$LOAD_CRIT"; then
    usage_error "--load-crit ($LOAD_CRIT) must be >= --load ($LOAD_WARN)"
  fi
}

# Fail early and clearly when the log cannot be written (cron would otherwise
# fail silently every 5 minutes).
check_log_writable() {
  local dir
  dir=$(dirname -- "$LOG_FILE")
  if [[ ! -d $dir ]]; then
    mkdir -p -- "$dir" 2>/dev/null || {
      err "log directory '$dir' does not exist and cannot be created (use --log-file, or --no-log)"
      exit "$EX_CANTCREAT"
    }
  fi
  if [[ -e $LOG_FILE ]]; then
    [[ -f $LOG_FILE && -w $LOG_FILE ]] || {
      err "log file '$LOG_FILE' is not a writable regular file"
      exit "$EX_CANTCREAT"
    }
  elif [[ ! -w $dir ]]; then
    err "log directory '$dir' is not writable by $(id -un 2>/dev/null || echo 'this user') (use --log-file, or --no-log)"
    exit "$EX_CANTCREAT"
  fi
}

# Invoked through `trap cleanup EXIT` in main (shellcheck cannot see that).
# shellcheck disable=SC2329
cleanup() {
  if [[ -n $TMP_PAYLOAD ]]; then
    rm -f -- "$TMP_PAYLOAD"
  fi
}

# --- Collectors -------------------------------------------------------------------
# read_cpu_sample: print "busy total" jiffies from the aggregate "cpu" line.
# Fields: user nice system idle iowait irq softirq steal (guest time is already
# counted inside user/nice, so it is not added again).
read_cpu_sample() {
  local label user nice system idle iowait irq softirq steal
  read -r label user nice system idle iowait irq softirq steal _ <"$PROC_DIR/stat"
  [[ $label == cpu ]] || { err "unexpected format in $PROC_DIR/stat"; exit "$EX_UNAVAILABLE"; }
  local total=$((user + nice + system + idle + ${iowait:-0} + ${irq:-0} + ${softirq:-0} + ${steal:-0}))
  local idle_all=$((idle + ${iowait:-0}))
  printf '%s %s\n' "$((total - idle_all))" "$total"
}

# cpu_percent BUSY1 TOTAL1 BUSY2 TOTAL2: busy share of the elapsed jiffies.
cpu_percent() {
  awk -v b1="$1" -v t1="$2" -v b2="$3" -v t2="$4" 'BEGIN {
    dt = t2 - t1
    if (dt <= 0) { print "0.0"; exit }
    p = (b2 - b1) * 100 / dt
    if (p < 0) p = 0
    if (p > 100) p = 100
    printf "%.1f", p
  }'
}

# collect_cpu: sample twice, INTERVAL seconds apart.
collect_cpu() {
  local b1 t1 b2 t2
  local s1 s2
  # Command substitution (not process substitution) so a failure in
  # read_cpu_sample is seen here and exits with the right code.
  s1=$(read_cpu_sample) || exit "$EX_UNAVAILABLE"
  sleep "$INTERVAL"
  s2=$(read_cpu_sample) || exit "$EX_UNAVAILABLE"
  read -r b1 t1 <<<"$s1"
  read -r b2 t2 <<<"$s2"
  CPU_PCT=$(cpu_percent "$b1" "$t1" "$b2" "$t2")
}

# collect_memory: "total_mib available_mib used_percent" from MemAvailable.
# Old kernels (< 3.14) lack MemAvailable; approximate it then.
collect_memory() {
  local out
  out=$(awk '
    /^MemTotal:/     { t = $2 }
    /^MemAvailable:/ { a = $2; have = 1 }
    /^MemFree:/      { f = $2 }
    /^Buffers:/      { b = $2 }
    /^Cached:/       { c = $2 }
    END {
      if (!have) a = f + b + c
      if (t <= 0) exit 1
      printf "%d %d %.1f\n", t / 1024, a / 1024, (t - a) * 100 / t
    }' "$PROC_DIR/meminfo") || { err "could not parse $PROC_DIR/meminfo"; exit "$EX_UNAVAILABLE"; }
  read -r MEM_TOTAL_MIB MEM_AVAIL_MIB MEM_PCT <<<"$out"
}

collect_load() {
  read -r LOAD1 LOAD5 LOAD15 _ <"$PROC_DIR/loadavg"
}

# collect_disks: one record per real filesystem.
#  * pseudo filesystems (tmpfs, overlay, squashfs, ...) are skipped;
#  * the same device mounted several times (bind mounts, btrfs subvolumes)
#    is reported once, under its shortest mount point;
#  * `timeout` stops a hung network mount from blocking the whole run, and a
#    non-zero df exit (one unreadable mount) must not discard the rest.
collect_disks() {
  local -a cmd=(df -P -k -T)
  if command -v timeout >/dev/null 2>&1; then
    cmd=(timeout 15 "${cmd[@]}")
  fi
  mapfile -t DISKS < <(
    { "${cmd[@]}" 2>/dev/null || true; } | awk -v skip="$SKIP_FS_TYPES" '
      NR == 1 { next }                       # header
      {
        fstype = $2; dev = $1
        if (fstype ~ skip) next
        mount = $7
        for (i = 8; i <= NF; i++) mount = mount " " $i   # mount points may contain spaces
        pct = $6; sub(/%$/, "", pct)
        if (pct !~ /^[0-9]+$/ || $3 + 0 == 0) next        # no size / unreadable
        gsub(/[^[:print:]]/, "?", mount)
        if (!(dev in best)) order[++n] = dev
        else if (length(mount) >= length(best[dev])) next
        best[dev] = mount
        rec[dev] = sprintf("%s\t%s\t%s\t%d\t%d\t%d", mount, fstype, dev, $3 / 1024, $4 / 1024, pct)
      }
      END { for (i = 1; i <= n; i++) print rec[order[i]] }'
  )
}

# collect_procs: top N processes by resident memory. If ps is missing the
# section is left empty (with a notice) rather than failing the whole check.
collect_procs() {
  PROCS=()
  ((TOP_N > 0)) || return 0
  if ! command -v ps >/dev/null 2>&1; then
    notice "ps not found (install procps); top-process list omitted"
    return 0
  fi
  local field="args="
  ((COMM_ONLY == 0)) || field="comm="
  # -ww: never truncate the command column. Non-printable bytes become '?' so
  # the output is always safe to embed in the log and in JSON.
  mapfile -t PROCS < <(
    { ps -eo "pid=,rss=,pmem=,$field" --sort=-rss -ww 2>/dev/null || true; } |
      awk -v n="$TOP_N" -v max="$CMD_MAX" '
        $1 ~ /^[0-9]+$/ && cnt < n {
          cmd = $4
          for (i = 5; i <= NF; i++) cmd = cmd " " $i
          gsub(/[^[:print:]]/, "?", cmd)
          if (length(cmd) > max) cmd = substr(cmd, 1, max - 3) "..."
          printf "%s\t%.1f\t%s\t%s\n", $1, $2 / 1024, $3, cmd
          cnt++
        }'
  )
}

# --- Evaluation ---------------------------------------------------------------------
# add_alert LEVEL METRIC SUBJECT MESSAGE: record a finding, raise the exit code.
add_alert() {
  local level=$1
  ALERTS+=("$level"$'\t'"$2"$'\t'"$3"$'\t'"$4")
  if [[ $level == CRITICAL ]]; then
    STATUS_CODE=$EX_CRITICAL
  elif ((STATUS_CODE < EX_WARNING)); then
    STATUS_CODE=$EX_WARNING
  fi
}

# check_threshold METRIC SUBJECT LABEL VALUE UNIT WARN CRIT
# Strictly greater than: a disk at exactly 80% with --disk 80 is still fine.
check_threshold() {
  local metric=$1 subject=$2 label=$3 value=$4 unit=$5 warn=$6 crit=$7
  if num_gt "$value" "$crit"; then
    add_alert CRITICAL "$metric" "$subject" "$label is ${value}${unit}, above critical threshold ${crit}${unit}"
  elif num_gt "$value" "$warn"; then
    add_alert WARNING "$metric" "$subject" "$label is ${value}${unit}, above warning threshold ${warn}${unit}"
  fi
}

evaluate() {
  local i mount fstype dev size used pct
  check_threshold cpu cpu "CPU usage" "$CPU_PCT" % "$CPU_WARN" "$CPU_CRIT"
  check_threshold memory memory "Memory usage" "$MEM_PCT" % "$MEM_WARN" "$MEM_CRIT"
  check_threshold load load5 "5-minute load average" "$LOAD5" "" "$LOAD_WARN" "$LOAD_CRIT"
  for ((i = 0; i < ${#DISKS[@]}; i++)); do
    IFS=$'\t' read -r mount fstype dev size used pct <<<"${DISKS[i]}"
    check_threshold disk "$mount" "Disk usage on $mount" "$pct" % "$DISK_WARN" "$DISK_CRIT"
  done
}

status_name() {
  case $STATUS_CODE in
    "$EX_OK") printf 'OK' ;;
    "$EX_WARNING") printf 'WARNING' ;;
    *) printf 'CRITICAL' ;;
  esac
}

# --- Rendering ------------------------------------------------------------------------
# json_esc TEXT: print TEXT escaped for use inside a JSON string. Non-printable
# bytes (control characters, invalid UTF-8 under LC_ALL=C) become '?', then the
# two characters JSON requires escaping are handled. No jq needed.
json_esc() {
  local s=${1//[^[:print:]]/?}
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

# json_str TEXT: json_esc plus the surrounding quotes.
json_str() {
  printf '"%s"' "$(json_esc "$1")"
}

render_text() {
  local i mount fstype dev size used pct pid rss mp cmd level metric subject msg
  printf '=== system health | %s | host=%s | status=%s ===\n' "$TS" "$HOST" "$(status_name)"
  printf 'CPU      : %s%% busy over %ss, %s cores  [warn>%s%% crit>%s%%]\n' \
    "$CPU_PCT" "$INTERVAL" "$CORES" "$CPU_WARN" "$CPU_CRIT"
  printf 'Memory   : %s%% used, %s MiB available of %s MiB  [warn>%s%% crit>%s%%]\n' \
    "$MEM_PCT" "$MEM_AVAIL_MIB" "$MEM_TOTAL_MIB" "$MEM_WARN" "$MEM_CRIT"
  printf 'Load avg : %s %s %s (1/5/15 min, 5 min compared)  [warn>%s crit>%s]\n' \
    "$LOAD1" "$LOAD5" "$LOAD15" "$LOAD_WARN" "$LOAD_CRIT"
  printf 'Disks    : (warn>%s%% crit>%s%%)\n' "$DISK_WARN" "$DISK_CRIT"
  for ((i = 0; i < ${#DISKS[@]}; i++)); do
    IFS=$'\t' read -r mount fstype dev size used pct <<<"${DISKS[i]}"
    printf '  %-24s %-8s %3s%%  %s of %s MiB used  (%s)\n' "$mount" "$fstype" "$pct" "$used" "$size" "$dev"
  done
  printf 'Top %s processes by memory:\n' "$TOP_N"
  if ((${#PROCS[@]} > 0)); then
    printf '  %-8s %6s %10s  %s\n' PID '%MEM' 'RSS(MiB)' COMMAND
  fi
  for ((i = 0; i < ${#PROCS[@]}; i++)); do
    IFS=$'\t' read -r pid rss mp cmd <<<"${PROCS[i]}"
    printf '  %-8s %6s %10s  %s\n' "$pid" "$mp" "$rss" "$cmd"
  done
  for ((i = 0; i < ${#ALERTS[@]}; i++)); do
    IFS=$'\t' read -r level metric subject msg <<<"${ALERTS[i]}"
    printf '[%s] %s\n' "$level" "$msg"
  done
}

# render_json: a single-line object (JSON Lines), so the log stays greppable
# and every line is independently parseable.
render_json() {
  local i mount fstype dev size used pct pid rss mp cmd level metric subject msg sep
  printf '{"timestamp":%s,"hostname":%s,"status":%s,"exit_code":%s,' \
    "$(json_str "$TS")" "$(json_str "$HOST")" "$(json_str "$(status_name)")" "$STATUS_CODE"
  printf '"cpu":{"usage_percent":%s,"warn":%s,"crit":%s,"cores":%s,"sample_seconds":%s},' \
    "$CPU_PCT" "$CPU_WARN" "$CPU_CRIT" "$CORES" "$INTERVAL"
  printf '"memory":{"total_mib":%s,"available_mib":%s,"used_percent":%s,"warn":%s,"crit":%s},' \
    "$MEM_TOTAL_MIB" "$MEM_AVAIL_MIB" "$MEM_PCT" "$MEM_WARN" "$MEM_CRIT"
  printf '"load":{"load1":%s,"load5":%s,"load15":%s,"warn":%s,"crit":%s},' \
    "$LOAD1" "$LOAD5" "$LOAD15" "$LOAD_WARN" "$LOAD_CRIT"
  printf '"disk_thresholds":{"warn":%s,"crit":%s},"disks":[' "$DISK_WARN" "$DISK_CRIT"
  sep=""
  for ((i = 0; i < ${#DISKS[@]}; i++)); do
    IFS=$'\t' read -r mount fstype dev size used pct <<<"${DISKS[i]}"
    printf '%s{"mount":%s,"fstype":%s,"device":%s,"size_mib":%s,"used_mib":%s,"used_percent":%s}' \
      "$sep" "$(json_str "$mount")" "$(json_str "$fstype")" "$(json_str "$dev")" "$size" "$used" "$pct"
    sep=","
  done
  printf '],"top_processes":['
  sep=""
  for ((i = 0; i < ${#PROCS[@]}; i++)); do
    IFS=$'\t' read -r pid rss mp cmd <<<"${PROCS[i]}"
    printf '%s{"pid":%s,"rss_mib":%s,"mem_percent":%s,"command":%s}' \
      "$sep" "$pid" "$rss" "$mp" "$(json_str "$cmd")"
    sep=","
  done
  printf '],"warnings":['
  sep=""
  for ((i = 0; i < ${#ALERTS[@]}; i++)); do
    IFS=$'\t' read -r level metric subject msg <<<"${ALERTS[i]}"
    printf '%s{"level":%s,"metric":%s,"subject":%s,"message":%s}' \
      "$sep" "$(json_str "$level")" "$(json_str "$metric")" "$(json_str "$subject")" "$(json_str "$msg")"
    sep=","
  done
  printf ']}\n'
}

# --- Locking, log rotation and log writing ------------------------------------------------
# Everything that touches the log or the alert state runs under one flock, so
# overlapping runs (a slow run still going when the next timer tick fires) can
# not interleave writes or rotate the file twice.
acquire_lock() {
  local lock_file="$LOG_FILE.lock"
  if ! command -v flock >/dev/null 2>&1; then
    notice "flock not found (install util-linux); continuing without a log lock"
    return 0
  fi
  if ! { exec {LOCK_FD}>>"$lock_file"; } 2>/dev/null; then
    notice "cannot open lock file '$lock_file'; continuing without a log lock"
    LOCK_FD=""
    return 0
  fi
  if flock -w "$LOCK_TIMEOUT" "$LOCK_FD"; then
    return 0
  fi
  return 1
}

# rotate_log: health_log.txt -> .1 -> .2 ... -> .KEEP (oldest is deleted).
# Handles both plain and gzipped generations so toggling --compress is safe.
rotate_log() {
  local i suffix
  rm -f -- "$LOG_FILE.$KEEP" "$LOG_FILE.$KEEP.gz"
  for ((i = KEEP - 1; i >= 1; i--)); do
    for suffix in "" ".gz"; do
      if [[ -e $LOG_FILE.$i$suffix ]]; then
        mv -f -- "$LOG_FILE.$i$suffix" "$LOG_FILE.$((i + 1))$suffix"
      fi
    done
  done
  mv -f -- "$LOG_FILE" "$LOG_FILE.1"
  if ((COMPRESS)); then
    if command -v gzip >/dev/null 2>&1; then
      gzip -f -- "$LOG_FILE.1" || notice "gzip of '$LOG_FILE.1' failed; left uncompressed"
    else
      notice "gzip not found; rotated log left uncompressed"
    fi
  fi
}

# write_log ENTRY: rotate if needed, then append. A failure here (for example
# a full disk, exactly when this tool matters) is reported but must not hide
# the health status, so it never changes the exit code.
write_log() {
  local entry=$1 size=0
  if [[ -f $LOG_FILE ]]; then
    size=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
    size=$((10#${size//[[:space:]]/}))
  fi
  if ((size >= MAX_SIZE)); then
    rotate_log || notice "log rotation failed; appending to the current file"
  fi
  printf '%s\n' "$entry" >>"$LOG_FILE" 2>/dev/null ||
    notice "could not append to '$LOG_FILE'"
}

# --- Webhook alerting ---------------------------------------------------------------------
# webhook_kind: slack or discord, from HEALTH_WEBHOOK_TYPE or the URL host.
webhook_kind() {
  local url=$1 type=${HEALTH_WEBHOOK_TYPE:-auto} host
  type=$(printf '%s' "$type" | tr '[:upper:]' '[:lower:]')
  case $type in
    slack | discord) printf '%s' "$type"; return 0 ;;
    auto) ;;
    *) notice "unknown HEALTH_WEBHOOK_TYPE; using auto-detection" ;;
  esac
  host=${url#*://}
  host=${host%%[/?#]*}  # drop the path
  host=${host##*@}      # drop user:pass@
  host=${host%%:*}      # drop :port
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  case $host in
    discord.com | discordapp.com | *.discord.com | *.discordapp.com) printf 'discord' ;;
    *) printf 'slack' ;;  # Slack, Mattermost, Rocket.Chat all accept {"text":...}
  esac
}

# alert_fingerprint: identifies the *set* of problems (level+metric+subject),
# deliberately not their values, so a CPU that flaps between 91% and 93% does
# not look like a new alert every run.
alert_fingerprint() {
  local i level metric subject msg
  for ((i = 0; i < ${#ALERTS[@]}; i++)); do
    IFS=$'\t' read -r level metric subject msg <<<"${ALERTS[i]}"
    printf '%s:%s:%s\n' "$level" "$metric" "$subject"
  done | sort | cksum | awk '{ print $1 "-" $2 }'
}

# should_send FINGERPRINT NOW: true when this alert is new, changed, or the
# cooldown since the last identical alert has elapsed.
should_send() {
  local fp=$1 now=$2 last_ts="" last_fp=""
  if [[ -r $STATE_FILE ]]; then
    IFS=$'\t' read -r last_ts last_fp <"$STATE_FILE" || true
  fi
  [[ $last_ts =~ ^[0-9]{1,12}$ ]] || return 0
  [[ $last_fp == "$fp" ]] || return 0
  ((now - 10#$last_ts >= WEBHOOK_COOLDOWN))
}

# send_webhook: best-effort. Every failure path returns 0 after a notice; the
# caller also appends "|| true". The URL is a credential, so it is never
# printed, never put on a command line (visible in `ps`): curl reads it from
# a config on stdin, and curl's own error text is not echoed.
send_webhook() {
  local url=${HEALTH_WEBHOOK_URL:-}
  [[ -n $url ]] || return 0

  if ((STATUS_CODE == EX_OK)); then
    # Healthy again: forget the last alert so the next problem pages at once.
    rm -f -- "$STATE_FILE" 2>/dev/null || true
    return 0
  fi

  # No whitespace, quotes or backslashes: they could break the curl config line.
  if [[ ! $url =~ ^https?://[^[:space:]\"\\]+$ ]]; then
    notice "HEALTH_WEBHOOK_URL is not a valid http(s) URL; alert not sent"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    notice "curl not found; alert not sent"
    return 0
  fi

  local fp now
  fp=$(alert_fingerprint)
  now=$(date +%s)
  if ! should_send "$fp" "$now"; then
    return 0 # same problems as last time and still inside the cooldown
  fi

  # Message: header plus one line per finding (no process data is sent).
  # It is built already JSON-escaped, with a literal \n between lines.
  local i level metric subject msg text kind key rc=0
  text=$(json_esc "$(status_name) on $HOST")
  for ((i = 0; i < ${#ALERTS[@]}; i++)); do
    IFS=$'\t' read -r level metric subject msg <<<"${ALERTS[i]}"
    text+="\\n$(json_esc "[$level] $msg")"
  done
  # Chat services cap messages (Discord: 2000 chars); stay well below. A cut
  # that leaves a dangling backslash would make invalid JSON, so trim those.
  text=${text:0:1800}
  while [[ $text == *\\ ]]; do text=${text%\\}; done

  kind=$(webhook_kind "$url")
  key=text
  if [[ $kind == discord ]]; then
    key=content
  fi

  TMP_PAYLOAD=$(mktemp) || { notice "mktemp failed; alert not sent"; return 0; }
  printf '{"%s":"%s"}\n' "$key" "$text" >"$TMP_PAYLOAD"

  printf 'url = "%s"\n' "$url" |
    curl --silent --show-error --fail --output /dev/null \
      --connect-timeout 5 --max-time 10 --retry 0 \
      --request POST --header 'Content-Type: application/json' \
      --data-binary "@$TMP_PAYLOAD" --config - 2>/dev/null || rc=$?

  if ((rc != 0)); then
    notice "webhook delivery failed (curl exit $rc); will retry on the next run"
    return 0
  fi
  # Record success only after delivery, so failures are retried next run.
  printf '%s\t%s\n' "$now" "$fp" >"$STATE_FILE" 2>/dev/null ||
    notice "could not write alert state '$STATE_FILE'; cooldown will not apply"
  return 0
}

# --- Main ---------------------------------------------------------------------------------
main() {
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  parse_args "$@"
  preflight
  resolve_thresholds
  if ((!NO_LOG)); then
    check_log_writable
  fi
  STATE_FILE="$LOG_FILE.alert_state"

  TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  HOST=$(uname -n)

  collect_cpu
  collect_memory
  collect_load
  collect_disks
  collect_procs
  evaluate

  local entry
  if ((JSON)); then
    entry=$(render_json)
  else
    entry=$(render_text)
  fi

  if ((!QUIET)); then
    printf '%s\n' "$entry"
  fi

  # Log + alert state share one lock. Nothing to protect when we neither log
  # nor alert.
  if ((!NO_LOG)) || [[ -n ${HEALTH_WEBHOOK_URL:-} ]]; then
    if acquire_lock; then
      if ((!NO_LOG)); then
        write_log "$entry"
      fi
      send_webhook || true
    else
      notice "log lock '$LOG_FILE.lock' still held after ${LOCK_TIMEOUT}s; log write and alert skipped for this run"
    fi
  fi

  exit "$STATUS_CODE"
}

# Run main only when executed, not when sourced (the test-suite sources this
# file to unit-test helpers such as json_esc and cpu_percent).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
