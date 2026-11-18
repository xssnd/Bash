#!/usr/bin/env bash
# =============================================================================
# system_dashboard.sh - Read-only Linux health dashboard with tmux server tabs
# Version: 1.0.0 | Bash 4.3+
#
# INSTALLATION
#   Debian / Ubuntu: sudo apt install tmux openssh-client procps coreutils gawk
#   Fedora / RHEL:   sudo dnf install tmux openssh-clients procps-ng coreutils gawk
#   Arch Linux:      sudo pacman -S --needed tmux openssh procps-ng coreutils gawk
#   chmod +x system_dashboard.sh
#
# SSH SECURITY
#   For remote servers, configure key authentication and verify host fingerprints:
#     ssh-keygen -t ed25519
#     ssh-copy-id admin@server
#   StrictHostKeyChecking=yes and BatchMode=yes are enforced. The script never
#   disables host-key verification or asks SSH to accept unknown fingerprints.
#
# HOST FILE: one host or user@host per line; blank lines and # comments ignored.
#   admin@192.0.2.10
#   ops@web01.example.net
#   SSH aliases from ~/.ssh/config are supported. Maximum: 50 hosts.
#
# USAGE
#   ./system_dashboard.sh
#   ./system_dashboard.sh --hosts servers.txt
#   ./system_dashboard.sh --hosts servers.txt --user admin --identity ~/.ssh/id_ed25519
#   ./system_dashboard.sh --hosts servers.txt --port 2222 --parallel 10
#   ./system_dashboard.sh --interval 3 --session prod-dashboard
#   ./system_dashboard.sh --once
#   ./system_dashboard.sh --hosts servers.txt --once --json
#
# OPTIONS
#   --hosts FILE       Read remote targets from a host file (maximum 50).
#   --user USER        SSH user for host entries without an explicit user@.
#   --port PORT        SSH port (default: 22).
#   --identity FILE    SSH private key file.
#   --parallel N       Concurrent remote polls (1..50; default: 5).
#   --interval SEC     Refresh interval (1..3600; default: 5).
#   --timeout SEC      SSH connection timeout (1..300; default: 8).
#   --session NAME     tmux session name (default: sysadmin-dashboard).
#   --once             Print one terminal snapshot and exit (no tmux needed).
#   --json             Emit one JSON snapshot (requires Python 3; implies --once).
#   --no-color         Disable status colors; also honors NO_COLOR.
#   --version          Show version; -h, --help show this help.
#
# EXIT CODES (snapshot mode)
#   0 = all reachable hosts report OK; 1 = at least one WARN/CRITICAL;
#   2 = one or more hosts unreachable; 3 = invalid configuration/dependency.
#
# FEATURES
#   - tmux session with an Overview window and one detail window per server.
#   - Overview: CPU, RAM, swap, root filesystem, load, uptime, temperature,
#     failed systemd services, process count and online CPU cores.
#   - Detail windows: top CPU/RAM processes, mounted filesystems, temperatures,
#     failed systemd services and host summary.
#   - Local mode works without SSH. Remote mode polls hosts in bounded parallel
#     batches and sends this script to the remote Bash process over SSH stdin.
#   - --once provides a terminal snapshot; --json emits a JSON snapshot.
#   - Read-only: no service changes, process signals, configuration edits,
#     package installation, or automatic remediation.
#
# REQUIREMENTS
#   Bash 4.3+, Linux /proc, awk, df, ps, sleep, date, mktemp, and core utilities.
#   Interactive mode additionally requires tmux. Remote mode requires OpenSSH
#   client locally and Bash plus standard Linux procps/core utilities remotely.
#   Python 3 is optional and required only for --json. Temperature and systemd
#   fields are reported as N/A when the kernel/manager does not expose them.
# =============================================================================
set -Eeuo pipefail
export LC_ALL=C
umask 077

VERSION="1.0.0"
HOSTS_FILE=""
SSH_USER=""
SSH_PORT=22
IDENTITY=""
PARALLEL=5
INTERVAL=5
TIMEOUT=8
SESSION="sysadmin-dashboard"
ONCE=0
JSON=0
DISABLE_COLOR=0
AGENT=0
AGENT_DETAIL=0
INTERNAL_OVERVIEW=0
INTERNAL_DETAIL=""
[[ -n "${NO_COLOR:-}" ]] && DISABLE_COLOR=1

SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
if command -v readlink >/dev/null 2>&1; then
  SCRIPT_PATH=$(readlink -f -- "$SCRIPT_PATH" 2>/dev/null || printf '%s' "$SCRIPT_PATH")
fi

usage() {
  sed -n '2,68p' "$0" | sed 's/^# //' | sed 's/^#$//'
}

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit "${2:-2}"
}

need_value() {
  (($# >= 2)) || die "Option $1 requires a value"
  [[ -n "$2" ]] || die "Option $1 requires a non-empty value"
}

while (($#)); do
  case "$1" in
    --hosts) need_value "$@"; HOSTS_FILE=$2; shift 2 ;;
    --user) need_value "$@"; SSH_USER=$2; shift 2 ;;
    --port) need_value "$@"; SSH_PORT=$2; shift 2 ;;
    --identity) need_value "$@"; IDENTITY=$2; shift 2 ;;
    --parallel) need_value "$@"; PARALLEL=$2; shift 2 ;;
    --interval) need_value "$@"; INTERVAL=$2; shift 2 ;;
    --timeout) need_value "$@"; TIMEOUT=$2; shift 2 ;;
    --session) need_value "$@"; SESSION=$2; shift 2 ;;
    --once) ONCE=1; shift ;;
    --json) JSON=1; ONCE=1; shift ;;
    --no-color) DISABLE_COLOR=1; shift ;;
    --agent) AGENT=1; shift ;;
    --agent-detail) AGENT_DETAIL=1; shift ;;
    --internal-overview) INTERNAL_OVERVIEW=1; shift ;;
    --internal-detail) need_value "$@"; INTERNAL_DETAIL=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --version) printf '%s\n' "$VERSION"; exit 0 ;;
    --) shift; (($# == 0)) || die "Positional arguments are not supported" ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

[[ "$SSH_PORT" =~ ^[0-9]{1,5}$ ]] && ((10#$SSH_PORT >= 1 && 10#$SSH_PORT <= 65535)) || die "--port must be 1..65535"
[[ "$PARALLEL" =~ ^[0-9]{1,2}$ ]] && ((10#$PARALLEL >= 1 && 10#$PARALLEL <= 50)) || die "--parallel must be 1..50"
[[ "$INTERVAL" =~ ^[0-9]{1,4}$ ]] && ((10#$INTERVAL >= 1 && 10#$INTERVAL <= 3600)) || die "--interval must be 1..3600"
[[ "$TIMEOUT" =~ ^[0-9]{1,3}$ ]] && ((10#$TIMEOUT >= 1 && 10#$TIMEOUT <= 300)) || die "--timeout must be 1..300"
[[ "$SESSION" =~ ^[A-Za-z0-9_-]{1,40}$ ]] || die "--session must contain 1..40 letters, digits, underscores or hyphens"
[[ -z "$SSH_USER" || "$SSH_USER" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]] || die "Invalid SSH username"
[[ -z "$IDENTITY" || -r "$IDENTITY" ]] || die "Cannot read SSH identity: $IDENTITY"
if [[ -n "$INTERNAL_DETAIL" ]]; then
  [[ "$INTERNAL_DETAIL" =~ ^[A-Za-z0-9_.@:-]+$ && "$INTERNAL_DETAIL" != -* ]] || die "Invalid internal host target"
  if [[ "$INTERNAL_DETAIL" == *@* ]]; then
    [[ "$INTERNAL_DETAIL" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}@[A-Za-z0-9_.:-]+$ ]] || die "Invalid internal user@host target"
    [[ "${INTERNAL_DETAIL##*@}" != -* ]] || die "Host names must not begin with a hyphen"
  fi
fi

if ((AGENT || AGENT_DETAIL)); then
  ((AGENT + AGENT_DETAIL == 1)) || die "Internal agent modes cannot be combined"
  [[ -r /proc/stat && -r /proc/meminfo ]] || die "Linux /proc interfaces are unavailable" 3
  for cmd in awk df ps sleep wc tr hostname; do
    command -v "$cmd" >/dev/null 2>&1 || die "Agent dependency not found: $cmd" 3
  done
  if ((AGENT_DETAIL)); then command -v sed >/dev/null 2>&1 || die "Agent dependency not found: sed" 3; fi
fi

cpu_totals() {
  awk '/^cpu / { total=0; for (i=2; i<=9 && i<=NF; i++) total += $i; idle=$5+$6; printf "%.0f %.0f\n", total, idle; exit }' /proc/stat
}

sanitize() {
  local value=$1
  value=${value//$'\t'/ }
  value=${value//$'\r'/ }
  value=${value//$'\n'/ }
  printf '%s' "$value"
}

read_max_temperature() {
  local input raw celsius label base label_file best="" best_label=""
  for input in /sys/class/hwmon/hwmon*/temp*_input /sys/class/thermal/thermal_zone*/temp; do
    [[ -r "$input" ]] || continue
    IFS= read -r raw < "$input" || continue
    [[ "$raw" =~ ^-?[0-9]+$ ]] || continue
    celsius=$(awk -v n="$raw" 'BEGIN { printf "%.1f", n/1000 }')
    base=${input%/*}
    case "$input" in
      */hwmon*/temp*_input)
        label_file="${input%_input}_label"
        if [[ -r "$label_file" ]]; then IFS= read -r label < "$label_file" || label=""; else label=""; fi
        if [[ -z "$label" && -r "$base/name" ]]; then IFS= read -r label < "$base/name" || label="hwmon"; fi
        ;;
      *)
        if [[ -r "$base/type" ]]; then IFS= read -r label < "$base/type" || label="thermal"; else label="thermal"; fi
        ;;
    esac
    label=$(sanitize "${label:-sensor}")
    if [[ -z "$best" ]] || awk -v a="$celsius" -v b="$best" 'BEGIN { exit !(a>b) }'; then
      best=$celsius
      best_label=$label
    fi
  done
  if [[ -n "$best" ]]; then printf '%s\t%s\n' "$best" "$best_label"; else printf 'N/A\tN/A\n'; fi
}

agent_snapshot() {
  local host total1 idle1 total2 idle2 cpu="N/A" mt ma st sf mem swap disk load uptime temp temp_label failed="N/A" procs cores status="OK" value metric limit
  host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf unknown)
  if [[ -r /proc/stat ]]; then
    read -r total1 idle1 < <(cpu_totals)
    sleep 0.2
    read -r total2 idle2 < <(cpu_totals)
    if [[ "$total1" =~ ^[0-9]+$ && "$total2" =~ ^[0-9]+$ ]] && ((total2 > total1)); then
      cpu=$(awk -v t1="$total1" -v i1="$idle1" -v t2="$total2" -v i2="$idle2" 'BEGIN { d=t2-t1; v=(d>0 ? (d-(i2-i1))*100/d : 0); if(v<0)v=0; if(v>100)v=100; printf "%.1f",v }')
    fi
  fi
  read -r mt ma < <(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {print t+0, a+0}' /proc/meminfo)
  read -r st sf < <(awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {print t+0, f+0}' /proc/meminfo)
  mem=$(awk -v t="$mt" -v a="$ma" 'BEGIN { if(t>0) printf "%.1f",(t-a)*100/t; else print "N/A" }')
  swap=$(awk -v t="$st" -v f="$sf" 'BEGIN { if(t>0) printf "%.1f",(t-f)*100/t; else print "0.0" }')
  disk=$(df -P / 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); if($5 ~ /^[0-9]+$/) print $5; exit}')
  [[ "$disk" =~ ^[0-9]+$ ]] || disk="N/A"
  load=$(awk '{print $1"/"$2"/"$3}' /proc/loadavg 2>/dev/null || printf N/A)
  uptime=$(awk '{s=int($1); printf "%dd %dh %dm",s/86400,(s%86400)/3600,(s%3600)/60}' /proc/uptime 2>/dev/null || printf N/A)
  read -r temp temp_label < <(read_max_temperature)
  if command -v systemctl >/dev/null 2>&1 && systemctl --failed --no-legend --plain --type=service >/dev/null 2>&1; then
    failed=$(systemctl --failed --no-legend --plain --type=service 2>/dev/null | awk 'NF {n++} END {print n+0}')
  fi
  if ps -e --no-headers >/dev/null 2>&1; then
    procs=$(ps -e --no-headers 2>/dev/null | wc -l | tr -d ' ')
  else
    procs="N/A"
  fi
  cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf N/A)
  if [[ "$failed" =~ ^[0-9]+$ ]] && ((failed > 0)); then status="WARN"; fi
  for value in "$cpu:90" "$mem:90" "$disk:95" "$temp:90"; do
    metric=${value%%:*}; limit=${value##*:}
    if [[ "$metric" != "N/A" ]] && awk -v n="$metric" -v l="$limit" 'BEGIN {exit !(n>=l)}'; then status="CRITICAL"; fi
  done
  if [[ "$status" == "OK" ]]; then
    for value in "$cpu:80" "$mem:80" "$disk:85" "$temp:75"; do
      metric=${value%%:*}; limit=${value##*:}
      if [[ "$metric" != "N/A" ]] && awk -v n="$metric" -v l="$limit" 'BEGIN {exit !(n>=l)}'; then status="WARN"; fi
    done
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(sanitize "$host")" "$status" "$cpu" "$mem" "$swap" "$disk" \
    "$(sanitize "$load")" "$(sanitize "$uptime")" "$temp" \
    "$(sanitize "$temp_label")" "$failed" "$procs" "$cores"
}

agent_detail() {
  local snapshot host status cpu mem swap disk load uptime temp temp_label failed procs cores
  snapshot=$(agent_snapshot) || return 1
  IFS=$'\t' read -r host status cpu mem swap disk load uptime temp temp_label failed procs cores <<< "$snapshot"
  printf 'SYSTEM DETAIL — %s\n' "$host"
  printf 'Status: %-10s  Uptime: %-16s  Load (1/5/15m): %s\n' "$status" "$uptime" "$load"
  printf 'CPU: %-8s RAM: %-8s Swap: %-8s Root FS: %-8s Temperature: %s %s\n' \
    "${cpu}%" "${mem}%" "${swap}%" "${disk}%" "$temp" "$temp_label"
  printf 'Processes: %s  Online cores: %s  Failed system services: %s\n' "$procs" "$cores" "$failed"
  printf '\nTOP PROCESSES BY CPU\n'
  if command -v ps >/dev/null 2>&1; then
    ps -eo pid,ppid,user,stat,pcpu,pmem,rss,comm --sort=-pcpu 2>/dev/null | sed -n '1,11p' || printf 'Process listing unavailable.\n'
  else printf 'procps-compatible ps unavailable.\n'; fi
  printf '\nTOP PROCESSES BY MEMORY\n'
  if command -v ps >/dev/null 2>&1; then
    ps -eo pid,ppid,user,stat,pcpu,pmem,rss,comm --sort=-pmem 2>/dev/null | sed -n '1,11p' || printf 'Process listing unavailable.\n'
  else printf 'procps-compatible ps unavailable.\n'; fi
  printf '\nFILESYSTEMS\n'
  df -hP -x tmpfs -x devtmpfs 2>/dev/null || printf 'Filesystem report unavailable.\n'
  printf '\nTEMPERATURE SENSORS (when exposed by kernel drivers)\n'
  local input raw label base label_file
  local found=0
  for input in /sys/class/hwmon/hwmon*/temp*_input /sys/class/thermal/thermal_zone*/temp; do
    [[ -r "$input" ]] || continue
    IFS= read -r raw < "$input" || continue
    [[ "$raw" =~ ^-?[0-9]+$ ]] || continue
    base=${input%/*}; label="sensor"
    case "$input" in
      */hwmon*/temp*_input)
        label_file="${input%_input}_label"
        if [[ -r "$label_file" ]]; then IFS= read -r label < "$label_file" || label=sensor
        elif [[ -r "$base/name" ]]; then IFS= read -r label < "$base/name" || label=sensor; fi
        ;;
      *) if [[ -r "$base/type" ]]; then IFS= read -r label < "$base/type" || label=thermal; fi ;;
    esac
    printf '  %-24s %6.1f C\n' "$(sanitize "$label")" "$(awk -v n="$raw" 'BEGIN {print n/1000}')"
    found=1
  done
  ((found)) || printf '  No readable hwmon/thermal-zone sensor exposed.\n'
  printf '\nFAILED SYSTEMD SERVICES\n'
  if command -v systemctl >/dev/null 2>&1 && systemctl --failed --no-legend --plain --type=service >/dev/null 2>&1; then
    systemctl --failed --no-legend --plain --type=service 2>/dev/null || true
  else printf '  systemd system manager unavailable; service status is N/A.\n'; fi
  printf '\nRead-only report. Ctrl-C stops this detail view; the tmux session remains.\n'
}

if ((AGENT)); then agent_snapshot; exit 0; fi
if ((AGENT_DETAIL)); then agent_detail; exit 0; fi

# Agent modes above are intentionally usable over SSH with this file on stdin.
for cmd in awk df ps sleep date mktemp wc tr sed rm hostname cut; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd" 3
done
[[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg && -r /proc/uptime ]] || die "Linux /proc interfaces are unavailable" 3
if ((JSON)); then command -v python3 >/dev/null 2>&1 || die "Python 3 is required for --json" 3; fi
if [[ -n "$HOSTS_FILE" ]]; then
  [[ -r "$HOSTS_FILE" && -f "$HOSTS_FILE" ]] || die "Cannot read host file: $HOSTS_FILE"
  command -v ssh >/dev/null 2>&1 || die "OpenSSH client is required for remote hosts" 3
fi

TARGETS=()
LOCAL_ONLY=0
if [[ -z "$HOSTS_FILE" ]]; then
  local_hostname=$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf localhost)
  if [[ "$local_hostname" =~ ^[A-Za-z0-9_.:-]+$ && "$local_hostname" != -* ]]; then
    TARGETS=("$local_hostname")
  else
    TARGETS=("localhost")
  fi
  LOCAL_ONLY=1
else
  declare -A SEEN_TARGETS=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^[A-Za-z0-9_.@:-]+$ && "$line" != -* ]] || die "Invalid host entry in $HOSTS_FILE: $line"
    if [[ "$line" == *@* ]]; then
      [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}@[A-Za-z0-9_.:-]+$ ]] || die "Invalid user@host entry: $line"
      host_part=${line##*@}
      [[ "$host_part" != -* ]] || die "Host names must not begin with a hyphen: $line"
      target=$line
    else
      [[ -z "$SSH_USER" ]] && target=$line || target="$SSH_USER@$line"
    fi
    [[ -n "${SEEN_TARGETS[$target]:-}" ]] && continue
    SEEN_TARGETS[$target]=1
    TARGETS+=("$target")
    ((${#TARGETS[@]} <= 50)) || die "Host file exceeds the 50-host limit"
  done < "$HOSTS_FILE"
  ((${#TARGETS[@]} > 0)) || die "Host file contains no usable hosts"
fi

SSH_ARGS=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout="$TIMEOUT" -o ConnectionAttempts=1 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o LogLevel=ERROR -p "$SSH_PORT")
[[ -z "$IDENTITY" ]] || SSH_ARGS+=(-i "$IDENTITY")

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/system-dashboard.XXXXXX") || die "Cannot create temporary directory" 3
cleanup() { rm -rf -- "$TMP_DIR"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

collect_one() {
  local target=$1
  if ((LOCAL_ONLY)); then
    "$SCRIPT_PATH" --agent
  else
    ssh "${SSH_ARGS[@]}" "$target" 'bash -s -- --agent' < "$SCRIPT_PATH"
  fi
}

collect_one_detail() {
  local target=$1
  if ((LOCAL_ONLY)); then
    "$SCRIPT_PATH" --agent-detail
  else
    ssh "${SSH_ARGS[@]}" "$target" 'bash -s -- --agent-detail' < "$SCRIPT_PATH"
  fi
}

COLLECTION_STATUS=0
collect_all() {
  COLLECTION_STATUS=0
  local total=${#TARGETS[@]} start end i status
  local -a pids=()
  for ((start=0; start<total; start+=PARALLEL)); do
    end=$((start + PARALLEL))
    ((end > total)) && end=$total
    pids=()
    for ((i=start; i<end; i++)); do
      collect_one "${TARGETS[$i]}" > "$TMP_DIR/$i.out" 2> "$TMP_DIR/$i.err" &
      pids[$i]=$!
    done
    for ((i=start; i<end; i++)); do wait "${pids[$i]}" || true; done
  done
  for i in "${!TARGETS[@]}"; do
    if [[ ! -s "$TMP_DIR/$i.out" ]]; then
      COLLECTION_STATUS=2
    else
      IFS=$'\t' read -r _ status _ < "$TMP_DIR/$i.out" || status="UNKNOWN"
      if [[ "$status" != "OK" && "$COLLECTION_STATUS" -eq 0 ]]; then COLLECTION_STATUS=1; fi
    fi
  done
  return "$COLLECTION_STATUS"
}

render_overview() {
  local clear_screen=${1:-0} i target host display_host status status_display cpu mem swap disk load uptime temp temp_label temp_display failed procs cores
  if ((clear_screen)) && [[ -t 1 ]]; then printf '\033[H\033[2J'; fi
  printf 'SYSTEM DASHBOARD  |  %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  printf 'Targets: %s  |  Refresh: %ss  |  Read-only\n\n' "${#TARGETS[@]}" "$INTERVAL"
  printf '%-22s %-10s %7s %7s %7s %7s %-18s %-12s %-20s %7s %9s\n' \
    'HOST' 'STATUS' 'CPU' 'RAM' 'SWAP' 'ROOT' 'LOAD' 'UPTIME' 'TEMP / SENSOR' 'FAILED' 'PROC/CORE'
  printf '%-22s %-10s %7s %7s %7s %7s %-18s %-12s %-20s %7s %9s\n' \
    '----------------------' '----------' '-------' '-------' '-------' '-------' '------------------' '------------' '--------------------' '-------' '---------'
  for i in "${!TARGETS[@]}"; do
    target=${TARGETS[$i]}
    if [[ ! -s "$TMP_DIR/$i.out" ]]; then
      printf '%-22s %-10s %7s %7s %7s %7s %-18s %-12s %-20s %7s %9s\n' \
        "${target:0:22}" 'UNREACHABLE' '-' '-' '-' '-' '-' '-' '-' '-' '-'
      continue
    fi
    IFS=$'\t' read -r host status cpu mem swap disk load uptime temp temp_label failed procs cores < "$TMP_DIR/$i.out" || true
    display_host=${host:-$target}
    temp_display=$temp
    if [[ "$temp_display" != "N/A" ]]; then temp_display+="C ($temp_label)"; fi
    printf '%-22s ' "${display_host:0:22}"
    status_display=$status
    if [[ -t 1 ]] && ((DISABLE_COLOR == 0)); then
      case "$status" in
        OK) printf '\033[32m%-10s\033[0m' "$status_display" ;;
        WARN) printf '\033[33m%-10s\033[0m' "$status_display" ;;
        CRITICAL|UNREACHABLE) printf '\033[31m%-10s\033[0m' "$status_display" ;;
        *) printf '%-10s' "$status_display" ;;
      esac
    else
      printf '%-10s' "$status_display"
    fi
    printf ' %6s%% %6s%% %6s%% %6s%% %-18s %-12s %-20s %7s %9s\n' \
      "$cpu" "$mem" "$swap" "$disk" "$load" "$uptime" "$temp_display" "$failed" "$procs/$cores"
  done
  printf '\nWindows: 0 = Overview; 1..N = server details.  Prefix + number changes windows.\n'
  printf 'Thresholds (default): WARN >= 80%% CPU/RAM, >=85%% root FS, >=75 C; CRITICAL >=90%% CPU/RAM/temp or >=95%% root FS.\n'
}

render_json() {
  python3 - "$TMP_DIR" "${TARGETS[@]}" <<'PY'
import json, os, sys
root, *targets = sys.argv[1:]
fields = ["hostname", "status", "cpu_percent", "memory_percent", "swap_percent", "root_fs_percent", "load_1_5_15", "uptime", "max_temperature_c", "max_temperature_sensor", "failed_services", "process_count", "online_cores"]
def numeric(value, kind=float):
    if value in ("", "N/A"):
        return None
    try:
        return kind(value)
    except (TypeError, ValueError):
        return None
rows = []
for index, target in enumerate(targets):
    path = os.path.join(root, f"{index}.out")
    try:
        with open(path, encoding="utf-8") as handle:
            values = handle.readline().rstrip("\n").split("\t")
        if len(values) != len(fields):
            raise ValueError("no agent response (SSH failed or remote prerequisites are missing)")
        row = dict(zip(fields, values))
        for key in ("cpu_percent", "memory_percent", "swap_percent", "max_temperature_c"):
            row[key] = numeric(row[key])
        row["root_fs_percent"] = numeric(row["root_fs_percent"], int)
        row["failed_services"] = numeric(row["failed_services"], int)
        row["process_count"] = numeric(row["process_count"], int)
        row["online_cores"] = numeric(row["online_cores"], int)
        try:
            row["load_average"] = [float(value) for value in row.pop("load_1_5_15").split("/")]
        except (TypeError, ValueError):
            row["load_average"] = None
        row["target"] = target
    except Exception as exc:
        row = {"target": target, "status": "UNREACHABLE", "error": str(exc)}
    rows.append(row)
print(json.dumps({"generated_at": __import__("datetime").datetime.now().astimezone().isoformat(), "read_only": True, "servers": rows}, indent=2))
PY
}

render_detail_loop() {
  local target=$1 output
  while :; do
    if [[ -t 1 ]]; then printf '\033[H\033[2J'; fi
    printf 'SYSTEM DASHBOARD — %s  |  %s\n\n' "$target" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    if output=$(collect_one_detail "$target" 2>&1); then printf '%s\n' "$output"; else printf 'UNREACHABLE / COLLECTION ERROR\n\n%s\n' "$output"; fi
    printf '\nRefreshing in %s seconds. Press Ctrl-C to stop this detail view.\n' "$INTERVAL"
    sleep "$INTERVAL"
  done
}

if ((INTERNAL_OVERVIEW)); then
  while :; do
    collect_all || true
    render_overview 1
    sleep "$INTERVAL"
  done
fi
if [[ -n "$INTERNAL_DETAIL" ]]; then
  render_detail_loop "$INTERNAL_DETAIL"
fi

if ((ONCE)); then
  collect_all || true
  collection_status=$COLLECTION_STATUS
  if ((JSON)); then
    render_json
  else
    render_overview 0
  fi
  exit "$collection_status"
fi

command -v tmux >/dev/null 2>&1 || die "tmux is required for interactive mode; install tmux or use --once" 3
if tmux has-session -t "$SESSION" 2>/dev/null; then
  die "tmux session '$SESSION' already exists; attach with: tmux attach -t '$SESSION'"
fi

shell_quote() {
  local value=$1
  value=${value//\'/\'\\\'\'}
  printf "'%s'" "$value"
}

build_command() {
  local arg quoted command_line=""
  for arg in "$@"; do
    quoted=$(shell_quote "$arg")
    command_line+="${command_line:+ }$quoted"
  done
  printf '%s' "$command_line"
}

common_args=(--interval "$INTERVAL" --timeout "$TIMEOUT" --parallel "$PARALLEL" --port "$SSH_PORT")
[[ -z "$HOSTS_FILE" ]] || common_args+=(--hosts "$HOSTS_FILE")
[[ -z "$SSH_USER" ]] || common_args+=(--user "$SSH_USER")
[[ -z "$IDENTITY" ]] || common_args+=(--identity "$IDENTITY")
[[ "$DISABLE_COLOR" == 0 ]] || common_args+=(--no-color)

overview_cmd=$(build_command "$SCRIPT_PATH" "${common_args[@]}" --internal-overview)
tmux new-session -d -s "$SESSION" -n Overview "$overview_cmd" || die "Unable to create tmux dashboard session" 3

window_index=0
declare -A USED_WINDOW_NAMES=()
for target in "${TARGETS[@]}"; do
  ((window_index+=1))
  window_host=${target##*@}
  window_name=$(printf '%s' "$window_host" | tr -c 'A-Za-z0-9_-' '_' | cut -c1-24)
  [[ -n "$window_name" ]] || window_name="server-$window_index"
  base_name=$window_name
  suffix=1
  while [[ -n "${USED_WINDOW_NAMES[$window_name]:-}" ]]; do
    ((suffix+=1))
    window_name="${base_name:0:19}-$suffix"
  done
  USED_WINDOW_NAMES[$window_name]=1
  detail_cmd=$(build_command "$SCRIPT_PATH" "${common_args[@]}" --internal-detail "$target")
  if ! tmux new-window -d -t "$SESSION" -n "$window_name" "$detail_cmd"; then
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    die "Unable to create detail window for $target" 3
  fi
done

tmux select-window -t "$SESSION:0" || true
printf 'Created tmux session: %s\n' "$SESSION"
printf 'Overview window plus %s server detail window(s).\n' "${#TARGETS[@]}"
cleanup
trap - EXIT INT TERM
exec tmux attach-session -t "$SESSION"
