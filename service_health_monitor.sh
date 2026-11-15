#!/usr/bin/env bash
# =============================================================================
# service_health_monitor.sh - Read-only Linux systemd service health monitor
# Version: 1.0.0 | Bash 4.3+
#
# INSTALLATION
#   Debian / Ubuntu: sudo apt install systemd coreutils gawk
#   Fedora / RHEL:   sudo dnf install systemd coreutils gawk
#   Arch Linux:      sudo pacman -S --needed systemd coreutils gawk
#   chmod +x service_health_monitor.sh
#
# USAGE
#   ./service_health_monitor.sh
#   ./service_health_monitor.sh --service nginx --service sshd
#   ./service_health_monitor.sh --failed
#   ./service_health_monitor.sh --strict --service nginx
#   ./service_health_monitor.sh --watch --interval 5 --count 12
#   ./service_health_monitor.sh --json
#
# OPTIONS
#   --service NAME       Inspect a service unit; repeat to inspect several.
#                        The .service suffix is optional.
#   --failed             Display only units whose ActiveState is failed.
#   --strict             Return warning status for any selected non-active unit.
#   --watch              Refresh continuously (default: one snapshot).
#   --interval SEC       Refresh interval (default: 5; 1..3600).
#   --count N            Stop after N watch samples (default: 0 = forever).
#   --top N              Maximum rows displayed/returned (default: 30; 1..500).
#   --json               Emit one JSON snapshot (requires Python 3; no --watch).
#   --no-color           Disable ANSI colors (also honors NO_COLOR).
#   -h, --help           Show this help and exit.
#
# FEATURES / NOTES
#   - Without --service, inventories loaded system service units. With
#     --service, checks the exact requested units, including missing units.
#   - Reports active/sub states, enablement, restart count when supported,
#     last main-process exit status, manager state, and aggregate counts.
#   - Failed units are highlighted. Inactive units are informational unless
#     --strict is used; this avoids flagging intentionally stopped services.
#   - Exit codes: 0 = no detected issue; 1 = failed (or strict non-active)
#     service(s); 2 = invalid input/runtime/unknown service query; 3 = systemd
#     manager unsupported or unavailable.
#   - Read-only: never starts, stops, restarts, enables, disables, or edits units.
#   - Requires a running systemd system manager. SysVinit/OpenRC are detected
#     as unsupported; generic init scripts are not executed for safety.
#   - Python 3 is optional and required only for --json output.
# =============================================================================
set -Eeuo pipefail
export LC_ALL=C
umask 077

VERSION="1.0.0"
SERVICES=()
FAILED_ONLY=0
STRICT=0
WATCH=0
INTERVAL=5
COUNT=0
TOP=30
JSON=0
DISABLE_COLOR=0
[[ -n "${NO_COLOR:-}" ]] && DISABLE_COLOR=1

usage() {
  cat <<'HELP'
service_health_monitor.sh - Read-only Linux systemd service health monitor

Usage:
  ./service_health_monitor.sh [options]

Options:
  --service NAME       Inspect a service unit; repeat for multiple services.
                       The .service suffix is optional.
  --failed             Display only failed service units.
  --strict             Treat any non-active selected unit as a warning.
  --watch              Refresh continuously.
  --interval SEC       Refresh interval in seconds (1..3600, default: 5).
  --count N            Stop after N watch samples (default: 0 = forever).
  --top N              Maximum rows displayed/returned (1..500, default: 30).
  --json               Emit one JSON snapshot (requires Python 3; no --watch).
  --no-color           Disable ANSI colors (also honors NO_COLOR).
  -h, --help           Show this help and exit.

Examples:
  ./service_health_monitor.sh
  ./service_health_monitor.sh --service nginx --service sshd
  ./service_health_monitor.sh --failed
  ./service_health_monitor.sh --strict --service nginx
  ./service_health_monitor.sh --watch --interval 5 --count 12
  ./service_health_monitor.sh --json

Without --service, loaded system service units are inventoried. Inactive units
are informational unless --strict is selected. The tool is read-only and
requires a running systemd system manager; SysVinit/OpenRC are not supported.
HELP
}

die() {
  local code=${2:-2}
  printf 'ERROR: %s\n' "$1" >&2
  exit "$code"
}

need_value() {
  (($# >= 2)) || die "Option $1 requires a value"
  [[ -n "$2" ]] || die "Option $1 requires a non-empty value"
}

while (($#)); do
  case "$1" in
    --service)
      need_value "$@"
      service_name=$2
      [[ "$service_name" =~ ^[A-Za-z0-9_.@:-]+$ ]] || die "Invalid service unit name: $service_name"
      [[ "$service_name" == *.service ]] || service_name+=".service"
      SERVICES+=("$service_name")
      shift 2
      ;;
    --failed) FAILED_ONLY=1; shift ;;
    --strict) STRICT=1; shift ;;
    --watch) WATCH=1; shift ;;
    --interval) need_value "$@"; INTERVAL=$2; shift 2 ;;
    --count) need_value "$@"; COUNT=$2; shift 2 ;;
    --top) need_value "$@"; TOP=$2; shift 2 ;;
    --json) JSON=1; shift ;;
    --no-color) DISABLE_COLOR=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; (($# == 0)) || die "Positional arguments are not supported" ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

[[ "$INTERVAL" =~ ^[0-9]+$ ]] && (${#INTERVAL} <= 4) && ((10#$INTERVAL >= 1 && 10#$INTERVAL <= 3600)) || die "--interval must be an integer from 1 to 3600"
[[ "$COUNT" =~ ^[0-9]+$ ]] && (${#COUNT} <= 6) && ((10#$COUNT <= 100000)) || die "--count must be an integer from 0 to 100000"
[[ "$TOP" =~ ^[0-9]+$ ]] && (${#TOP} <= 3) && ((10#$TOP >= 1 && 10#$TOP <= 500)) || die "--top must be an integer from 1 to 500"
(( WATCH == 1 || COUNT == 0 )) || die "--count requires --watch"
(( JSON == 0 || WATCH == 0 )) || die "--json cannot be combined with --watch"

for cmd in systemctl awk sort mktemp date wc tr sed sleep; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd" 3
done
if ((JSON)); then
  command -v python3 >/dev/null 2>&1 || die "python3 is required for --json" 3
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/service-health.XXXXXX") || die "Cannot create temporary directory" 3
cleanup() { rm -rf -- "$TMP_DIR"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

UNIT_LIST="$TMP_DIR/units.txt"
SHOW_ERR="$TMP_DIR/show.err"
ROWS_FILE="$TMP_DIR/services.tsv"
SORTED_FILE="$TMP_DIR/services.sorted.tsv"

check_systemd_manager() {
  local error_file="$TMP_DIR/list.err"
  if ! systemctl list-units --type=service --all --no-legend --no-pager --plain --full >"$UNIT_LIST" 2>"$error_file"; then
    if [[ -s "$error_file" ]]; then sed 's/^/systemctl: /' "$error_file" >&2; fi
    die "A running systemd system manager is unavailable. SysVinit/OpenRC are not supported." 3
  fi
}

sanitize_field() {
  local value=$1
  value=${value//$'\t'/ }
  value=${value//$'\r'/ }
  value=${value//$'\n'/ }
  printf '%s' "$value"
}

collect_snapshot() {
  local unit show_output key value
  local id load_state active_state sub_state unit_file_state n_restarts exec_status description
  local health priority

  check_systemd_manager
  : > "$ROWS_FILE"

  if (${#SERVICES[@]}); then
    printf '%s\n' "${SERVICES[@]}" | sort -u > "$TMP_DIR/selected-units.txt"
  else
    awk 'NF && $1 ~ /\.service$/ {print $1}' "$UNIT_LIST" | sort -u > "$TMP_DIR/selected-units.txt"
  fi

  while IFS= read -r unit; do
    [[ -n "$unit" ]] || continue
    id=$unit
    load_state="unknown"
    active_state="unknown"
    sub_state="unknown"
    unit_file_state="n/a"
    n_restarts="n/a"
    exec_status="n/a"
    description=""
    health="UNKNOWN"

    if ! show_output=$(systemctl show --no-pager \
      --property=Id --property=LoadState --property=ActiveState \
      --property=SubState --property=UnitFileState --property=NRestarts \
      --property=ExecMainStatus --property=Description -- "$unit" 2>"$SHOW_ERR"); then
      # NRestarts is not exposed by every older systemd release. Retry with
      # the baseline properties so the rest of the health check still works.
      n_restarts="n/a"
      show_output=$(systemctl show --no-pager \
        --property=Id --property=LoadState --property=ActiveState \
        --property=SubState --property=UnitFileState \
        --property=ExecMainStatus --property=Description -- "$unit" 2>"$SHOW_ERR") || show_output=""
    fi

    if [[ -n "$show_output" ]]; then
      while IFS='=' read -r key value; do
        case "$key" in
          Id) id=$value ;;
          LoadState) load_state=$value ;;
          ActiveState) active_state=$value ;;
          SubState) sub_state=$value ;;
          UnitFileState) unit_file_state=$value ;;
          NRestarts) n_restarts=$value ;;
          ExecMainStatus) exec_status=$value ;;
          Description) description=$value ;;
        esac
      done <<< "$show_output"

      if [[ "$load_state" == not-found ]]; then
        health="NOT_FOUND"
      else
        case "$active_state" in
          active) health="ACTIVE" ;;
          failed) health="FAILED" ;;
          inactive) health="INACTIVE" ;;
          activating) health="ACTIVATING" ;;
          deactivating) health="DEACTIVATING" ;;
          reloading) health="RELOADING" ;;
          *) health="UNKNOWN" ;;
        esac
      fi
    else
      health="UNKNOWN"
    fi

    (( FAILED_ONLY == 0 )) || [[ "$health" == "FAILED" ]] || continue

    case "$health" in
      FAILED) priority=0 ;;
      NOT_FOUND|UNKNOWN) priority=1 ;;
      INACTIVE) priority=2 ;;
      ACTIVATING|DEACTIVATING|RELOADING) priority=3 ;;
      ACTIVE) priority=4 ;;
      *) priority=5 ;;
    esac

    [[ -n "$id" ]] || id=$unit
    [[ -n "$load_state" ]] || load_state="unknown"
    [[ -n "$active_state" ]] || active_state="unknown"
    [[ -n "$sub_state" ]] || sub_state="n/a"
    [[ -n "$unit_file_state" ]] || unit_file_state="n/a"
    [[ -n "$n_restarts" ]] || n_restarts="n/a"
    [[ -n "$exec_status" ]] || exec_status="n/a"
    [[ -n "$description" ]] || description="n/a"
    id=$(sanitize_field "$id")
    load_state=$(sanitize_field "$load_state")
    active_state=$(sanitize_field "$active_state")
    sub_state=$(sanitize_field "$sub_state")
    unit_file_state=$(sanitize_field "$unit_file_state")
    n_restarts=$(sanitize_field "$n_restarts")
    exec_status=$(sanitize_field "$exec_status")
    description=$(sanitize_field "$description")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$priority" "$health" "$id" "$load_state" "$active_state" \
      "$sub_state" "$unit_file_state" "$n_restarts" "$exec_status" "$description" >> "$ROWS_FILE"
  done < "$TMP_DIR/selected-units.txt"

  sort -t $'\t' -k1,1n -k3,3 "$ROWS_FILE" > "$SORTED_FILE"

  TOTAL=$(wc -l < "$SORTED_FILE" | tr -d '[:space:]')
  ACTIVE_COUNT=0
  FAILED_COUNT=0
  INACTIVE_COUNT=0
  OTHER_COUNT=0
  UNKNOWN_COUNT=0
  NOT_FOUND_COUNT=0
  while IFS=$'\t' read -r _ health _rest; do
    case "$health" in
      ACTIVE) ACTIVE_COUNT=$((ACTIVE_COUNT + 1)) ;;
      FAILED) FAILED_COUNT=$((FAILED_COUNT + 1)) ;;
      INACTIVE) INACTIVE_COUNT=$((INACTIVE_COUNT + 1)) ;;
      UNKNOWN) UNKNOWN_COUNT=$((UNKNOWN_COUNT + 1)) ;;
      NOT_FOUND) NOT_FOUND_COUNT=$((NOT_FOUND_COUNT + 1)) ;;
      *) OTHER_COUNT=$((OTHER_COUNT + 1)) ;;
    esac
  done < "$SORTED_FILE"
}

render_json() {
  python3 - "$SORTED_FILE" "$TOP" "$FAILED_ONLY" "$STRICT" \
    "$ACTIVE_COUNT" "$FAILED_COUNT" "$INACTIVE_COUNT" "$OTHER_COUNT" \
    "$UNKNOWN_COUNT" "$NOT_FOUND_COUNT" "$MANAGER_STATE" <<'PY'
import datetime
import json
import socket
import sys

(path, top, failed_only, strict, active, failed, inactive, other,
 unknown, not_found, manager_state) = sys.argv[1:]
services = []
with open(path, encoding="utf-8", errors="replace") as handle:
    for line in handle:
        fields = line.rstrip("\n").split("\t", 9)
        if len(fields) != 10:
            continue
        _, health, unit, load, active_state, sub_state, enabled, restarts, exit_status, description = fields
        def number_or_none(value):
            try:
                return int(value)
            except (TypeError, ValueError):
                return None
        services.append({
            "unit": unit,
            "health": health.lower(),
            "load_state": load,
            "active_state": active_state,
            "sub_state": sub_state,
            "unit_file_state": enabled or None,
            "restart_count": number_or_none(restarts),
            "exec_main_status": number_or_none(exit_status),
            "description": description,
        })

limit = int(top)
print(json.dumps({
    "hostname": socket.gethostname(),
    "captured_at": datetime.datetime.now().astimezone().isoformat(),
    "systemd_manager_state": manager_state,
    "filters": {"failed_only": failed_only == "1", "strict": strict == "1"},
    "summary": {
        "total_matching": len(services),
        "active": int(active),
        "failed": int(failed),
        "inactive": int(inactive),
        "other": int(other),
        "unknown": int(unknown),
        "not_found": int(not_found),
        "returned": min(len(services), limit),
    },
    "services": services[:limit],
}, indent=2, ensure_ascii=False))
PY
}

render_table() {
  local sample=$1 health unit load active sub enabled restarts exec_status description
  local reset="" bold="" cyan="" green="" red="" yellow="" shown=0
  if [[ "$DISABLE_COLOR" == 0 && -t 1 && "${TERM:-dumb}" != dumb ]]; then
    reset=$'\033[0m'; bold=$'\033[1m'; cyan=$'\033[36m'
    green=$'\033[32m'; red=$'\033[31m'; yellow=$'\033[33m'
  fi
  if [[ -t 1 && "$WATCH" == 1 ]]; then printf '\033[H\033[2J'; fi

  printf '%sSYSTEM SERVICE HEALTH MONITOR%s v%s | %s | sample %d\n' \
    "$bold" "$reset" "$VERSION" "$(date '+%F %T %Z')" "$sample"
  printf 'systemd manager: %s | matching: %s | showing: %s\n' \
    "$MANAGER_STATE" "$TOTAL" "$(( TOTAL < TOP ? TOTAL : TOP ))"
  (( ${#SERVICES[@]} == 0 )) || printf 'Selected units: %s\n' "${SERVICES[*]}"
  (( FAILED_ONLY == 0 )) || printf 'Filter: failed units only\n'
  (( STRICT == 0 )) || printf 'Mode: strict (non-active units are warnings)\n'
  printf '\n%s%-34s %-12s %-10s %-12s %-12s %-12s %8s %8s  %s%s\n' \
    "$cyan" UNIT HEALTH LOAD ACTIVE SUB ENABLED RESTARTS EXIT_STATUS DESCRIPTION "$reset"

  while IFS=$'\t' read -r _ health unit load active sub enabled restarts exec_status description; do
    shown=$((shown + 1))
    (( shown <= TOP )) || break
    local status_color="$reset"
    case "$health" in
      ACTIVE) status_color=$green ;;
      FAILED|NOT_FOUND|UNKNOWN) status_color=$red ;;
      INACTIVE|ACTIVATING|DEACTIVATING|RELOADING) status_color=$yellow ;;
    esac
    printf '%-34.34s %s%-12s%s %-10s %-12s %-12s %-12s %8s %8s  %.48s\n' \
      "$unit" "$status_color" "$health" "$reset" "$load" "$active" "$sub" \
      "$enabled" "$restarts" "$exec_status" "$description"
  done < "$SORTED_FILE"

  if (( TOTAL == 0 )); then
    if (( FAILED_ONLY )); then
      printf '\nNo failed service units found.\n'
    else
      printf '\nNo matching loaded service units found.\n'
    fi
  fi
  printf '\nSummary: active=%s | failed=%s | inactive=%s | other=%s | unknown=%s | not-found=%s\n' \
    "$ACTIVE_COUNT" "$FAILED_COUNT" "$INACTIVE_COUNT" "$OTHER_COUNT" "$UNKNOWN_COUNT" "$NOT_FOUND_COUNT"
  printf 'Read-only: no service state or configuration is changed. Ctrl+C stops watch mode.\n'
}

check_systemd_manager
MANAGER_STATE=$(systemctl is-system-running 2>/dev/null || true)
[[ -n "$MANAGER_STATE" ]] || MANAGER_STATE="unknown"

sample=0
final_status=0
while :; do
  sample=$((sample + 1))
  collect_snapshot

  if (( JSON )); then
    render_json
  else
    render_table "$sample"
  fi

  if (( UNKNOWN_COUNT > 0 || NOT_FOUND_COUNT > 0 )); then
    final_status=2
  elif (( FAILED_COUNT > 0 )); then
    final_status=1
  elif (( STRICT == 1 && (INACTIVE_COUNT > 0 || OTHER_COUNT > 0) )); then
    final_status=1
  else
    final_status=0
  fi

  (( WATCH == 1 )) || break
  (( COUNT == 0 || sample < COUNT )) || break
  sleep "$INTERVAL"
done

exit "$final_status"
