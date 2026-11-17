#!/usr/bin/env bash
# =============================================================================
# system_temperature_monitor.sh - Read-only Linux temperature and throttling monitor
# Version: 1.0.0 | Bash 4.3+
#
# INSTALLATION
#   Debian / Ubuntu: sudo apt install coreutils gawk sed
#   Fedora / RHEL:   sudo dnf install coreutils gawk sed
#   Arch Linux:      sudo pacman -S --needed coreutils gawk sed
#   Optional sensor discovery: install lm-sensors, then run sensors-detect
#   manually as an administrator when appropriate. This script never runs it.
#   chmod +x system_temperature_monitor.sh
#
# USAGE
#   ./system_temperature_monitor.sh
#   ./system_temperature_monitor.sh --watch --interval 2
#   ./system_temperature_monitor.sh --watch --interval 2 --count 30
#   ./system_temperature_monitor.sh --warn 70 --critical 85
#   ./system_temperature_monitor.sh --json
#   ./system_temperature_monitor.sh --sysfs-root ./tests/fixtures/sys
#
# OPTIONS
#   --watch              Refresh continuously (default: one snapshot).
#   --interval SEC       Watch interval in seconds (1..3600; default: 5).
#   --count N            Stop after N watch samples (default: 0 = forever).
#   --warn C             Warning threshold in Celsius (default: 75).
#   --critical C         Critical threshold in Celsius (default: 90).
#   --json               Emit one JSON snapshot (requires Python 3; no --watch).
#   --sysfs-root DIR     Read a sysfs tree rooted at DIR instead of /sys.
#                        Useful for containers, alternate mounts, and testing.
#   --no-color           Disable ANSI colors (also honors NO_COLOR).
#   -h, --help           Show this help and exit.
#   --version            Show version and exit.
#
# FEATURES / NOTES
#   - Reads hwmon temperature inputs and Linux thermal-zone temperatures.
#   - Reports CPU/core/package and other sensor labels when exposed by drivers.
#   - Reads kernel thermal-throttling counters when available; watch mode shows
#     counter increments between samples. Counters are cumulative since boot.
#   - Applies configurable global warning/critical thresholds. Hardware-specific
#     trip points are not uniform across drivers and are not used as thresholds.
#   - Sensor coverage depends on kernel drivers, firmware, permissions, and
#     hardware. Missing sensors do not mean the machine is cool or healthy.
#   - Duplicate physical readings may appear through both hwmon and thermal zones.
#   - Read-only: does not change fan controls, thermal policy, CPU frequency,
#     kernel parameters, or any other system setting.
#   - Requires Linux sysfs hwmon and/or thermal interfaces. No sensors is a
#     supported detection result, not a reason to guess a temperature.
#   - Bash 4.3+, awk, mktemp, and standard core utilities are required.
#     Python 3 is optional and required only for --json.
# =============================================================================
set -Eeuo pipefail
export LC_ALL=C
umask 077

VERSION="1.0.0"
SYSFS_ROOT="/sys"
WATCH=0
INTERVAL=5
COUNT=0
WARN=75
CRITICAL=90
JSON=0
DISABLE_COLOR=0
[[ -n "${NO_COLOR:-}" ]] && DISABLE_COLOR=1
[[ -t 1 ]] || DISABLE_COLOR=1

usage() {
  sed -n '2,50p' "$0" | sed 's/^# //' | sed 's/^#$//'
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
    --watch) WATCH=1; shift ;;
    --interval) need_value "$@"; INTERVAL=$2; shift 2 ;;
    --count) need_value "$@"; COUNT=$2; shift 2 ;;
    --warn) need_value "$@"; WARN=$2; shift 2 ;;
    --critical) need_value "$@"; CRITICAL=$2; shift 2 ;;
    --json) JSON=1; shift ;;
    --sysfs-root) need_value "$@"; SYSFS_ROOT=${2%/}; [[ -n "$SYSFS_ROOT" ]] || SYSFS_ROOT=/; shift 2 ;;
    --no-color) DISABLE_COLOR=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --version) printf '%s\n' "$VERSION"; exit 0 ;;
    --) shift; (($# == 0)) || die "Positional arguments are not supported" ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

[[ "$INTERVAL" =~ ^[0-9]+$ ]] && ((${#INTERVAL} <= 4)) && ((10#$INTERVAL >= 1 && 10#$INTERVAL <= 3600)) || die "--interval must be an integer from 1 to 3600"
[[ "$COUNT" =~ ^[0-9]+$ ]] && ((${#COUNT} <= 7)) && ((10#$COUNT <= 1000000)) || die "--count must be an integer from 0 to 1000000"
for threshold in "$WARN" "$CRITICAL"; do
  [[ "$threshold" =~ ^([0-9]{1,3})(\.[0-9])?$ ]] || die "Thresholds must be positive Celsius values with at most one decimal place"
  awk -v n="$threshold" 'BEGIN { exit !(n > 0 && n <= 200) }' || die "Thresholds must be greater than 0 and no more than 200 C"
done
awk -v w="$WARN" -v c="$CRITICAL" 'BEGIN { exit !(w < c) }' || die "--warn must be lower than --critical"
(( WATCH == 1 || COUNT == 0 )) || die "--count requires --watch"
(( JSON == 0 || WATCH == 0 )) || die "--json cannot be combined with --watch"
[[ -d "$SYSFS_ROOT" ]] || die "Sysfs root is not a directory: $SYSFS_ROOT"

for cmd in awk mktemp sleep sed rm; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done
if (( JSON )); then
  command -v python3 >/dev/null 2>&1 || die "Python 3 is required for --json"
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/system-temperature-monitor.XXXXXX") || die "Unable to create temporary directory"
SENSOR_FILE="$TMP_DIR/sensors.tsv"
THROTTLE_FILE="$TMP_DIR/throttle.tsv"
declare -A PREVIOUS_THROTTLE=()
declare -A CURRENT_THROTTLE=()
cleanup() { rm -rf -- "$TMP_DIR"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

sanitize_field() {
  local value=$1
  value=${value//$'\t'/ }
  value=${value//$'\n'/ }
  value=${value//$'\r'/ }
  printf '%s' "$value"
}

read_number() {
  local file=$1 value
  [[ -r "$file" ]] || return 1
  IFS= read -r value < "$file" || [[ -n "$value" ]] || return 1
  [[ "$value" =~ ^-?[0-9]+$ ]] || return 1
  printf '%s' "$value"
}

classify_temp() {
  awk -v t="$1" -v w="$WARN" -v c="$CRITICAL" 'BEGIN { if (t >= c) print "CRITICAL"; else if (t >= w) print "WARNING"; else print "OK" }'
}

collect_sensors() {
  local root="$SYSFS_ROOT" dir input base index raw label chip celsius status type
  : > "$SENSOR_FILE"
  shopt -s nullglob

  for dir in "$root"/class/hwmon/hwmon*; do
    [[ -d "$dir" ]] || continue
    chip=${dir##*/}
    if [[ -r "$dir/name" ]]; then IFS= read -r type < "$dir/name" || type=$chip; else type=$chip; fi
    [[ -n "$type" ]] || type=$chip
    for input in "$dir"/temp*_input; do
      raw=$(read_number "$input") || continue
      base=${input%_input}
      index=${base##*temp}
      label="${type} temp${index}"
      if [[ -r "${base}_label" ]]; then
        IFS= read -r label < "${base}_label" || label="${type} temp${index}"
        [[ -n "$label" ]] || label="${type} temp${index}"
      fi
      label=$(sanitize_field "$label")
      celsius=$(awk -v n="$raw" 'BEGIN { printf "%.1f", n/1000 }')
      status=$(classify_temp "$celsius")
      printf 'hwmon\t%s\t%s\t%s\n' "$label" "$celsius" "$status" >> "$SENSOR_FILE"
    done
  done

  for dir in "$root"/class/thermal/thermal_zone*; do
    [[ -d "$dir" ]] || continue
    raw=$(read_number "$dir/temp") || continue
    label=${dir##*/}
    if [[ -r "$dir/type" ]]; then IFS= read -r type < "$dir/type" || type=$label; label=${type:-$label}; fi
    label=$(sanitize_field "$label")
    celsius=$(awk -v n="$raw" 'BEGIN { printf "%.1f", n/1000 }')
    status=$(classify_temp "$celsius")
    printf 'thermal\t%s\t%s\t%s\n' "$label" "$celsius" "$status" >> "$SENSOR_FILE"
  done

  shopt -u nullglob
}

collect_throttling() {
  local root="$SYSFS_ROOT" cpu_dir counter kind value key
  : > "$THROTTLE_FILE"
  CURRENT_THROTTLE=()
  shopt -s nullglob
  for cpu_dir in "$root"/devices/system/cpu/cpu[0-9]*/thermal_throttle; do
    [[ -d "$cpu_dir" ]] || continue
    for counter in "$cpu_dir"/*_throttle_count; do
      [[ -r "$counter" ]] || continue
      IFS= read -r value < "$counter" || continue
      [[ "$value" =~ ^[0-9]+$ ]] || continue
      kind=${counter##*/}
      kind=${kind%_throttle_count}
      key=${cpu_dir%/thermal_throttle}
      key=${key##*/}
      key="${key}/${kind}"
      CURRENT_THROTTLE["$key"]=$value
      printf '%s\t%s\n' "$key" "$value" >> "$THROTTLE_FILE"
    done
  done
  shopt -u nullglob
}

sensor_count() { awk 'END { print NR+0 }' "$SENSOR_FILE"; }
throttle_count() { awk 'END { print NR+0 }' "$THROTTLE_FILE"; }

worst_status() {
  if (( $(sensor_count) == 0 )); then
    printf NO_SENSORS
  elif awk -F '\t' '$4 == "CRITICAL" { found=1 } END { exit !found }' "$SENSOR_FILE"; then
    printf CRITICAL
  elif awk -F '\t' '$4 == "WARNING" { found=1 } END { exit !found }' "$SENSOR_FILE"; then
    printf WARNING
  else
    printf OK
  fi
}

render() {
  local sample=$1 overall count_s count_t source label temp status key value previous delta color reset
  overall=$(worst_status)
  count_s=$(sensor_count)
  count_t=$(throttle_count)
  color='' reset=''
  if (( ! DISABLE_COLOR )); then
    color=$'\033[1;32m'; reset=$'\033[0m'
    [[ "$overall" == WARNING || "$overall" == NO_SENSORS ]] && color=$'\033[1;33m'
    [[ "$overall" == CRITICAL ]] && color=$'\033[1;31m'
  fi
  if (( WATCH )) && [[ -t 1 ]]; then printf '\033[H\033[2J'; fi
  printf 'Linux Temperature Monitor v%s  |  Sample: %s\n' "$VERSION" "$sample"
  printf 'Thresholds: warning >= %s C  |  critical >= %s C\n' "$WARN" "$CRITICAL"
  printf 'Overall: %b%s%b  |  Sensors: %s  |  Throttling counters: %s\n\n' "$color" "$overall" "$reset" "$count_s" "$count_t"
  if (( count_s == 0 )); then
    printf 'No readable temperature sensors were found in %s.\n' "$SYSFS_ROOT"
    printf 'Check kernel hwmon/thermal drivers, firmware, container sysfs mounts, and permissions.\n'
    printf 'Optional: install lm-sensors and run sensors-detect manually if appropriate.\n\n'
  else
    printf '%-9s %-34s %10s  %s\n' 'SOURCE' 'SENSOR' 'TEMP (C)' 'STATUS'
    printf '%-9s %-34s %10s  %s\n' '---------' '----------------------------------' '----------' '------'
    while IFS=$'\t' read -r source label temp status; do
      case "$status" in
        WARNING) color=$'\033[1;33m' ;;
        CRITICAL) color=$'\033[1;31m' ;;
        *) color=$'\033[1;32m' ;;
      esac
      (( DISABLE_COLOR )) && color=''
      printf '%-9s %-34.34s %10s  %b%s%b\n' "$source" "$label" "$temp" "$color" "$status" "$reset"
    done < "$SENSOR_FILE"
    printf '\n'
  fi
  if (( count_t > 0 )); then
    printf 'THERMAL THROTTLING COUNTERS (cumulative since boot)\n'
    printf '%-22s %12s  %s\n' 'COUNTER' 'TOTAL' 'SINCE LAST SAMPLE'
    while IFS=$'\t' read -r key value; do
      previous=${PREVIOUS_THROTTLE[$key]-}
      if [[ -n "$previous" ]] && (( value >= previous )); then delta=$((value-previous)); else delta='—'; fi
      printf '%-22s %12s  %s\n' "$key" "$value" "$delta"
    done < "$THROTTLE_FILE"
    printf '\n'
  else
    printf 'No kernel thermal-throttling counters exposed by this system.\n\n'
  fi
  printf 'Read-only monitoring; no thermal or CPU settings were changed.\n'
}

emit_json() {
  python3 - "$VERSION" "$WARN" "$CRITICAL" "$SYSFS_ROOT" "$SENSOR_FILE" "$THROTTLE_FILE" <<'PY'
import json, sys
version, warn, critical, root, sensor_file, throttle_file = sys.argv[1:]
sensors = []
with open(sensor_file, encoding="utf-8") as stream:
    for line in stream:
        source, label, temp, status = line.rstrip("\n").split("\t", 3)
        sensors.append({"source": source, "label": label, "temperature_c": float(temp), "status": status})
throttling = []
with open(throttle_file, encoding="utf-8") as stream:
    for line in stream:
        key, count = line.rstrip("\n").split("\t", 1)
        throttling.append({"counter": key, "count": int(count)})
statuses = {item["status"] for item in sensors}
overall = "NO_SENSORS" if not sensors else "CRITICAL" if "CRITICAL" in statuses else "WARNING" if "WARNING" in statuses else "OK"
print(json.dumps({"version": version, "thresholds_c": {"warning": float(warn), "critical": float(critical)}, "overall_status": overall, "sensor_count": len(sensors), "sensors": sensors, "throttling_counter_count": len(throttling), "throttling_counters": throttling, "sysfs_root": root, "read_only": True}, separators=(",", ":")))
PY
}

sample=0
final_status=0
while :; do
  sample=$((sample + 1))
  collect_sensors
  collect_throttling
  if (( JSON )); then
    emit_json
    (( $(sensor_count) > 0 )) || exit 3
    status=$(worst_status)
    [[ "$status" == OK ]] || exit 1
    exit 0
  fi
  render "$sample"
  status=$(worst_status)
  if [[ "$status" == NO_SENSORS ]]; then
    final_status=3
  elif [[ "$status" != OK && $final_status -ne 3 ]]; then
    final_status=1
  fi
  PREVIOUS_THROTTLE=()
  for key in "${!CURRENT_THROTTLE[@]}"; do PREVIOUS_THROTTLE["$key"]=${CURRENT_THROTTLE[$key]}; done
  (( WATCH )) || break
  (( COUNT == 0 || sample < COUNT )) || break
  sleep "$INTERVAL"
done
exit "$final_status"
