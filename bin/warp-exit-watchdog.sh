#!/usr/bin/env bash
# warp-exit-watchdog — check a Cloudflare WARP (wg-quick) egress and, only when
# it is confirmed unhealthy, restart that wg-quick instance.
#
# Idle tunnels (stale handshake, probes still succeed) are not bounced.
# Proxy managers are never restarted. Nothing here is host-specific:
# interface, unit, routes, and timings come from the environment,
# /etc/default/warp-exit-watchdog, or flags.
#
# SPDX-License-Identifier: MIT

# No -e: a failed probe must not abort the rest of the check. Each result is
# handled explicitly below.
set -uo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
  printf 'error: bash 4 or newer is required\n' >&2
  exit 1
fi

VERSION="1.0.0"

# Public probe URLs. These are fixed content signals, not a server list.
GOOGLE_URL="https://www.google.com/"
YOUTUBE_URL="https://www.youtube.com/premium"
CURL_MAX_TIME="10"

SHOW_HELP=0
SHOW_VERSION=0
DRY_RUN=0
ONCE=0
CLI_CONFIG=""

CONFIG_KEYS=(
  WG_IFACE
  WG_SERVICE
  CHECK_FAMILIES
  ROUTE_MODE
  ROUTE_TABLE
  ROUTE_METRIC
  MAX_BOUNCES
  RECHECK_DELAY_SEC
  STALE_HANDSHAKE_SEC
  LOG_FILE
  POST_RESTART_SETTLE_SEC
)

declare -A ENV_SET=()
declare -A ENV_VAL=()
declare -A CLI_SET=()
declare -A CLI_VAL=()
declare -a NORMALIZED_FAMILIES=()
declare -a REASONS=()

HANDSHAKE_STATE=""
IDLE=0
MUTATED=0
TMP_WORK=""

usage() {
  cat <<'EOF'
Usage: warp-exit-watchdog.sh [options]

Check Cloudflare WARP egress on a wg-quick interface. When the exit is
unhealthy, wait and check once more, then restart only that wg-quick unit.

Options:
  --dry-run                 Check and log; do not change routes or restart
  --once                    Run one cycle and exit (this is the only mode)
  --config PATH             Config file (default: /etc/default/warp-exit-watchdog)
  --iface NAME              WG_IFACE (default: wgcf)
  --service UNIT            WG_SERVICE (default: wg-quick@wgcf)
  --families LIST           CHECK_FAMILIES: "4", "6", or "4 6"
  --route-mode MODE         policy (ip rule) or metric (default route)
  --route-table NUM         ROUTE_TABLE for policy mode (default: 51820)
  --route-metric NUM        ROUTE_METRIC for metric mode (default: 2000)
  --max-bounces NUM         Restarts of the wg-quick unit (default: 5)
  --recheck-delay SEC       Wait before the confirming check (default: 60)
  --stale-handshake SEC     Handshake age treated as idle (default: 180)
  --settle SEC              Wait after a restart before probing (default: 5)
  --log-file PATH           Log file (default: /var/log/warp-exit-watchdog.log)
  --help                    Show this help
  --version                 Print the version

Precedence: flags > environment > config file > built-in defaults.
The config file is KEY=VALUE only (optional quotes and "export"); it is not
executed as shell.

Status values: clean, idle-clean, dirty, recovered, failed.
Exit 0 when the final status is clean, idle-clean, or recovered.
Exit 1 when the final status is dirty or failed.
Exit 2 on a usage or configuration error.
EOF
}

die() {
  local code="$1"
  shift
  printf '%s error: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
  exit "$code"
}

log() {
  local ts line
  ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  line="${ts} $*"
  printf '%s\n' "$line"
  if [[ -n "${LOG_FILE:-}" ]]; then
    printf '%s\n' "$line" >>"$LOG_FILE" 2>/dev/null || true
  fi
}

snapshot_env() {
  local key
  for key in "${CONFIG_KEYS[@]}" CONFIG_FILE; do
    if [[ -n "${!key+x}" ]]; then
      ENV_SET["$key"]=1
      ENV_VAL["$key"]="${!key}"
    fi
  done
}

require_value() {
  local flag="$1"
  local have="$2"
  if (( have < 2 )); then
    die 2 "missing value for ${flag}"
  fi
}

parse_cli() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      --once)
        ONCE=1
        shift
        ;;
      --help|-h)
        SHOW_HELP=1
        shift
        ;;
      --version)
        SHOW_VERSION=1
        shift
        ;;
      --config)
        require_value "$1" "$#"
        CLI_CONFIG="$2"
        shift 2
        ;;
      --iface)
        require_value "$1" "$#"
        CLI_SET[WG_IFACE]=1
        CLI_VAL[WG_IFACE]="$2"
        shift 2
        ;;
      --service)
        require_value "$1" "$#"
        CLI_SET[WG_SERVICE]=1
        CLI_VAL[WG_SERVICE]="$2"
        shift 2
        ;;
      --families)
        require_value "$1" "$#"
        CLI_SET[CHECK_FAMILIES]=1
        CLI_VAL[CHECK_FAMILIES]="$2"
        shift 2
        ;;
      --route-mode)
        require_value "$1" "$#"
        CLI_SET[ROUTE_MODE]=1
        CLI_VAL[ROUTE_MODE]="$2"
        shift 2
        ;;
      --route-table)
        require_value "$1" "$#"
        CLI_SET[ROUTE_TABLE]=1
        CLI_VAL[ROUTE_TABLE]="$2"
        shift 2
        ;;
      --route-metric)
        require_value "$1" "$#"
        CLI_SET[ROUTE_METRIC]=1
        CLI_VAL[ROUTE_METRIC]="$2"
        shift 2
        ;;
      --max-bounces)
        require_value "$1" "$#"
        CLI_SET[MAX_BOUNCES]=1
        CLI_VAL[MAX_BOUNCES]="$2"
        shift 2
        ;;
      --recheck-delay)
        require_value "$1" "$#"
        CLI_SET[RECHECK_DELAY_SEC]=1
        CLI_VAL[RECHECK_DELAY_SEC]="$2"
        shift 2
        ;;
      --stale-handshake)
        require_value "$1" "$#"
        CLI_SET[STALE_HANDSHAKE_SEC]=1
        CLI_VAL[STALE_HANDSHAKE_SEC]="$2"
        shift 2
        ;;
      --settle)
        require_value "$1" "$#"
        CLI_SET[POST_RESTART_SETTLE_SEC]=1
        CLI_VAL[POST_RESTART_SETTLE_SEC]="$2"
        shift 2
        ;;
      --log-file)
        require_value "$1" "$#"
        CLI_SET[LOG_FILE]=1
        CLI_VAL[LOG_FILE]="$2"
        shift 2
        ;;
      --)
        shift
        break
        ;;
      -*)
        die 2 "unknown option: $1"
        ;;
      *)
        die 2 "unexpected argument: $1"
        ;;
    esac
  done
  if [[ $# -gt 0 ]]; then
    die 2 "unexpected argument: $1"
  fi
}

apply_defaults() {
  WG_IFACE="wgcf"
  WG_SERVICE="wg-quick@wgcf"
  CHECK_FAMILIES="4 6"
  ROUTE_MODE="policy"
  ROUTE_TABLE="51820"
  ROUTE_METRIC="2000"
  MAX_BOUNCES="5"
  RECHECK_DELAY_SEC="60"
  STALE_HANDSHAKE_SEC="180"
  LOG_FILE="/var/log/warp-exit-watchdog.log"
  POST_RESTART_SETTLE_SEC="5"
}

# Print the unquoted or dequoted value of a KEY=VALUE assignment.
strip_config_value() {
  local val="$1"
  local inner=""
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  if [[ "$val" == \"* ]]; then
    inner="${val:1}"
    val="${inner%%\"*}"
  elif [[ "$val" == \'* ]]; then
    inner="${val:1}"
    val="${inner%%\'*}"
  else
    val="${val%%[[:space:]]#*}"
    val="${val%"${val##*[![:space:]]}"}"
  fi
  printf '%s' "$val"
}

load_config_file() {
  local file="$1"
  local line="" key="" val="" short=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" == export[[:space:]]* ]]; then
      line="${line#export}"
      line="${line#"${line%%[![:space:]]*}"}"
    fi
    if [[ ! "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      short="${line:0:160}"
      die 2 "invalid config line in ${file}: ${short}"
    fi
    key="${BASH_REMATCH[1]}"
    val="$(strip_config_value "${BASH_REMATCH[2]}")"
    case "$key" in
      WG_IFACE|WG_SERVICE|CHECK_FAMILIES|ROUTE_MODE|ROUTE_TABLE|ROUTE_METRIC|MAX_BOUNCES|RECHECK_DELAY_SEC|STALE_HANDSHAKE_SEC|LOG_FILE|POST_RESTART_SETTLE_SEC)
        printf -v "$key" '%s' "$val"
        ;;
      *)
        die 2 "unknown config key: ${key}"
        ;;
    esac
  done <"$file"
}

apply_config_layers() {
  local key config_path="/etc/default/warp-exit-watchdog" explicit=0
  if [[ -n "${ENV_SET[CONFIG_FILE]:-}" ]]; then
    config_path="${ENV_VAL[CONFIG_FILE]}"
    explicit=1
  fi
  if [[ -n "$CLI_CONFIG" ]]; then
    config_path="$CLI_CONFIG"
    explicit=1
  fi
  CONFIG_FILE="$config_path"

  apply_defaults
  if (( explicit == 1 )); then
    if [[ ! -r "$CONFIG_FILE" ]]; then
      die 2 "config file not readable: ${CONFIG_FILE}"
    fi
    load_config_file "$CONFIG_FILE"
  elif [[ -r "$CONFIG_FILE" ]]; then
    load_config_file "$CONFIG_FILE"
  fi

  for key in "${CONFIG_KEYS[@]}"; do
    if [[ -n "${ENV_SET[$key]:-}" ]]; then
      printf -v "$key" '%s' "${ENV_VAL[$key]}"
    fi
    if [[ -n "${CLI_SET[$key]:-}" ]]; then
      printf -v "$key" '%s' "${CLI_VAL[$key]}"
    fi
  done
}

is_uint() {
  local value="$1"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  # Keep arithmetic inside signed 64-bit range and force base 10 so values
  # such as 08 are not treated as octal.
  (( ${#value} <= 10 )) || return 1
  return 0
}

validate() {
  local family seen4=0 seen6=0
  local -a fams=()

  if [[ ! "$WG_IFACE" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]; then
    die 2 "invalid WG_IFACE"
  fi
  # Only a wg-quick instance may be restarted. Any other unit name is rejected
  # before a health check, so a proxy unit cannot be targeted.
  if [[ ! "$WG_SERVICE" =~ ^wg-quick@[A-Za-z0-9_.:-]{1,15}(\.service)?$ ]]; then
    die 2 "WG_SERVICE must be a wg-quick@ instance"
  fi

  NORMALIZED_FAMILIES=()
  # Intentional word-splitting on the configured family list.
  read -r -a fams <<< "$CHECK_FAMILIES"
  if [[ "${#fams[@]}" -eq 0 ]]; then
    die 2 "CHECK_FAMILIES is empty"
  fi
  for family in "${fams[@]}"; do
    case "$family" in
      4)
        if (( seen4 == 0 )); then
          NORMALIZED_FAMILIES+=("4")
          seen4=1
        fi
        ;;
      6)
        if (( seen6 == 0 )); then
          NORMALIZED_FAMILIES+=("6")
          seen6=1
        fi
        ;;
      *)
        die 2 "invalid address family: ${family}"
        ;;
    esac
  done

  case "$ROUTE_MODE" in
    policy|metric) ;;
    *) die 2 "ROUTE_MODE must be policy or metric" ;;
  esac

  if ! is_uint "$ROUTE_TABLE" || (( 10#$ROUTE_TABLE < 1 || 10#$ROUTE_TABLE > 4294967295 )); then
    die 2 "invalid ROUTE_TABLE"
  fi
  if ! is_uint "$ROUTE_METRIC" || (( 10#$ROUTE_METRIC > 4294967295 )); then
    die 2 "invalid ROUTE_METRIC"
  fi
  if ! is_uint "$MAX_BOUNCES" || (( 10#$MAX_BOUNCES > 30 )); then
    die 2 "invalid MAX_BOUNCES"
  fi
  if ! is_uint "$RECHECK_DELAY_SEC" || (( 10#$RECHECK_DELAY_SEC > 3600 )); then
    die 2 "invalid RECHECK_DELAY_SEC"
  fi
  if ! is_uint "$STALE_HANDSHAKE_SEC" || (( 10#$STALE_HANDSHAKE_SEC > 86400 )); then
    die 2 "invalid STALE_HANDSHAKE_SEC"
  fi
  if ! is_uint "$POST_RESTART_SETTLE_SEC" || (( 10#$POST_RESTART_SETTLE_SEC > 300 )); then
    die 2 "invalid POST_RESTART_SETTLE_SEC"
  fi
  if [[ ! "$LOG_FILE" =~ ^/[A-Za-z0-9_./:-]+$ ]]; then
    die 2 "LOG_FILE must be an absolute path"
  fi
}

prepare_log() {
  local dir
  dir="$(dirname "$LOG_FILE")"
  if [[ ! -d "$dir" || ! -w "$dir" ]]; then
    printf 'warning: log directory %s is not writable; using stdout only\n' "$dir" >&2
    LOG_FILE=""
    return 0
  fi
  if [[ -e "$LOG_FILE" && ! -w "$LOG_FILE" ]]; then
    printf 'warning: log file %s is not writable; using stdout only\n' "$LOG_FILE" >&2
    LOG_FILE=""
    return 0
  fi
  if ! : >>"$LOG_FILE" 2>/dev/null; then
    printf 'warning: cannot append to %s; using stdout only\n' "$LOG_FILE" >&2
    LOG_FILE=""
  fi
}

require_cmds() {
  local cmd
  for cmd in curl wg ip sleep date mktemp; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      die 1 "required command not found: ${cmd}"
    fi
  done
  if (( DRY_RUN == 0 && 10#$MAX_BOUNCES > 0 )); then
    if ! command -v systemctl >/dev/null 2>&1; then
      die 1 "required command not found: systemctl"
    fi
  fi
}

acquire_lock() {
  local lock dir
  if [[ -d /run/lock && -w /run/lock ]]; then
    lock="/run/lock/warp-exit-watchdog.lock"
  else
    lock="${TMPDIR:-/tmp}/warp-exit-watchdog.lock"
  fi
  dir="$(dirname "$lock")"
  if [[ ! -d "$dir" || ! -w "$dir" ]]; then
    log "event=lock result=skipped"
    return 0
  fi
  if ! command -v flock >/dev/null 2>&1; then
    log "event=lock result=skipped"
    return 0
  fi
  if ! exec 9>>"$lock"; then
    log "event=lock result=skipped"
    return 0
  fi
  if ! flock -n 9; then
    log "event=skip note=already-running"
    exit 0
  fi
}

join_csv() {
  local IFS=','
  printf '%s' "$*"
}

# Newest handshake age in seconds, or "none" (peers, but no handshake),
# or "missing" (wg show failed or no peers).
handshake_state() {
  local out="" line="" key="" ts="" now=0 age=0 newest=-1 have=0
  if ! out="$(wg show "$WG_IFACE" latest-handshakes 2>/dev/null)"; then
    printf 'missing\n'
    return 0
  fi
  if [[ -z "${out//[[:space:]]/}" ]]; then
    printf 'none\n'
    return 0
  fi
  now="$(date +%s)"
  while IFS= read -r line; do
    [[ -z "${line//[[:space:]]/}" ]] && continue
    key=""
    ts=""
    read -r key ts <<<"$line" || true
    if [[ -z "$key" || ! "$ts" =~ ^[0-9]+$ ]]; then
      continue
    fi
    have=1
    if [[ "$ts" == "0" ]]; then
      continue
    fi
    if (( 10#$ts > now )); then
      age=0
    else
      age=$((now - 10#$ts))
    fi
    if (( newest < 0 || age < newest )); then
      newest=$age
    fi
  done <<<"$out"
  if (( have == 0 )); then
    printf 'missing\n'
    return 0
  fi
  if (( newest < 0 )); then
    printf 'none\n'
    return 0
  fi
  printf '%s\n' "$newest"
}

normalize_ws() {
  local text="$1"
  printf '%s' "$text" | tr -s '[:space:]' ' '
}

route_ok() {
  local family="$1"
  local show="" line="" norm=""
  if [[ "$ROUTE_MODE" == "policy" ]]; then
    show="$(ip "-${family}" rule show 2>/dev/null)" || return 1
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      norm="$(normalize_ws "$line")"
      if [[ " ${norm} " == *" oif ${WG_IFACE} lookup ${ROUTE_TABLE} "* ]]; then
        return 0
      fi
    done <<<"$show"
    return 1
  fi
  show="$(ip "-${family}" route show 2>/dev/null)" || return 1
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    norm="$(normalize_ws "$line")"
    if [[ "$norm" == default* \
      && " ${norm} " == *" dev ${WG_IFACE} "* \
      && " ${norm} " == *" metric ${ROUTE_METRIC} "* ]]; then
      return 0
    fi
  done <<<"$show"
  return 1
}

restore_route() {
  local family="$1"
  local rc=0
  if [[ "$ROUTE_MODE" == "policy" ]]; then
    ip "-${family}" rule add oif "$WG_IFACE" lookup "$ROUTE_TABLE" || rc=$?
  else
    ip "-${family}" route add default dev "$WG_IFACE" metric "$ROUTE_METRIC" || rc=$?
  fi
  if (( rc != 0 )); then
    log "event=route family=${family} mode=${ROUTE_MODE} action=restore-failed rc=${rc}"
    return 1
  fi
  log "event=route family=${family} mode=${ROUTE_MODE} action=restored"
  return 0
}

to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

probe_target() {
  local family="$1"
  local kind="$2"
  local url="$3"
  local body="" err="" meta="" code="" effective="" body_text="" haystack="" lower=""
  local rc=0

  body="$(mktemp "${TMP_WORK}/body.XXXXXX")" || {
    REASONS+=("f${family}:${kind}-curl-failed")
    log "event=probe family=${family} target=${kind} result=curl-failed rc=mktemp"
    return 1
  }
  err="$(mktemp "${TMP_WORK}/err.XXXXXX")" || {
    REASONS+=("f${family}:${kind}-curl-failed")
    log "event=probe family=${family} target=${kind} result=curl-failed rc=mktemp"
    return 1
  }

  meta="$(curl \
    --interface "$WG_IFACE" \
    "-${family}" \
    --max-time "$CURL_MAX_TIME" \
    --silent \
    --show-error \
    --location \
    --max-redirs 5 \
    --output "$body" \
    --write-out '%{http_code}\t%{url_effective}' \
    --user-agent 'warp-exit-watchdog/1.0' \
    "$url" 2>"$err")" || rc=$?

  if (( rc != 0 )); then
    REASONS+=("f${family}:${kind}-curl-failed")
    log "event=probe family=${family} target=${kind} result=curl-failed rc=${rc}"
    return 1
  fi

  if [[ "$meta" == *$'\t'* ]]; then
    code="${meta%%$'\t'*}"
    effective="${meta#*$'\t'}"
  else
    code="$meta"
    effective=""
  fi
  body_text="$(<"$body")" || body_text=""
  body_text="${body_text//$'\r'/ }"
  body_text="${body_text//$'\n'/ }"
  if ((${#body_text} > 20000)); then
    body_text="${body_text:0:20000}"
  fi
  haystack="${effective} ${body_text}"
  lower="$(to_lower "$haystack")"

  if [[ "$kind" == "google" ]]; then
    if [[ "$lower" == *"google.com.hk"* || "$lower" == *"hkredirect"* ]]; then
      REASONS+=("f${family}:google-hk-redirect")
      log "event=probe family=${family} target=google result=hk-redirect"
      return 1
    fi
    if [[ "$lower" == *"/sorry"* ]]; then
      REASONS+=("f${family}:google-sorry")
      log "event=probe family=${family} target=google result=sorry"
      return 1
    fi
    if [[ "$code" != "200" ]]; then
      REASONS+=("f${family}:google-http-${code}")
      log "event=probe family=${family} target=google result=http code=${code}"
      return 1
    fi
    log "event=probe family=${family} target=google result=ok"
    return 0
  fi

  if [[ "$lower" == *"gl=cn"* || "$lower" == *"gl=hk"* ]]; then
    REASONS+=("f${family}:youtube-region-gl")
    log "event=probe family=${family} target=youtube result=region-gl"
    return 1
  fi
  if [[ "$lower" == *"not available in your country"* ]]; then
    REASONS+=("f${family}:youtube-region-block")
    log "event=probe family=${family} target=youtube result=region-block"
    return 1
  fi
  if [[ "$code" != "200" ]]; then
    REASONS+=("f${family}:youtube-http-${code}")
    log "event=probe family=${family} target=youtube result=http code=${code}"
    return 1
  fi
  log "event=probe family=${family} target=youtube result=ok"
  return 0
}

check_health() {
  local family hs
  REASONS=()
  IDLE=0
  hs="$(handshake_state)"
  HANDSHAKE_STATE="$hs"
  case "$hs" in
    none|missing)
      IDLE=1
      ;;
    *)
      if (( 10#$hs >= 10#$STALE_HANDSHAKE_SEC )); then
        IDLE=1
      else
        IDLE=0
      fi
      ;;
  esac

  for family in "${NORMALIZED_FAMILIES[@]}"; do
    if route_ok "$family"; then
      log "event=route family=${family} mode=${ROUTE_MODE} result=present"
    else
      log "event=route family=${family} mode=${ROUTE_MODE} result=missing"
      if (( DRY_RUN == 1 )); then
        log "event=route family=${family} mode=${ROUTE_MODE} action=would-restore"
        REASONS+=("f${family}:route-missing")
      elif restore_route "$family" && route_ok "$family"; then
        MUTATED=1
      else
        REASONS+=("f${family}:route-restore-failed")
      fi
    fi
    probe_target "$family" "google" "$GOOGLE_URL" || true
    probe_target "$family" "youtube" "$YOUTUBE_URL" || true
  done

  if [[ "${#REASONS[@]}" -eq 0 ]]; then
    return 0
  fi
  return 1
}

reasons_only_route() {
  local reason
  if [[ "${#REASONS[@]}" -eq 0 ]]; then
    return 1
  fi
  for reason in "${REASONS[@]}"; do
    [[ "$reason" == *:route-* ]] || return 1
  done
  return 0
}

current_note() {
  if [[ "${#REASONS[@]}" -eq 0 ]]; then
    if (( MUTATED == 1 )); then
      printf 'route-restored'
      return 0
    fi
    if (( IDLE == 1 )); then
      case "$HANDSHAKE_STATE" in
        none) printf 'idle-no-handshake' ;;
        missing) printf 'idle-handshake-unknown' ;;
        *) printf 'idle-handshake-stale' ;;
      esac
      return 0
    fi
    printf 'handshake-fresh'
    return 0
  fi
  if reasons_only_route; then
    printf 'route-missing'
    return 0
  fi
  if (( IDLE == 1 )); then
    printf 'stale-and-probe-failed'
    return 0
  fi
  printf 'active-but-unhealthy'
}

emit_status() {
  local status="$1"
  shift
  log "status=${status} iface=${WG_IFACE} $*"
}

healthy_status() {
  local families="$1"
  local note="$2"
  if (( MUTATED == 1 )); then
    emit_status recovered "families=${families} handshake=${HANDSHAKE_STATE} note=route-restored dry_run=${DRY_RUN}"
    return 0
  fi
  if (( IDLE == 1 )); then
    emit_status idle-clean "families=${families} handshake=${HANDSHAKE_STATE} note=${note} dry_run=${DRY_RUN}"
    return 0
  fi
  emit_status clean "families=${families} handshake=${HANDSHAKE_STATE} note=${note} dry_run=${DRY_RUN}"
}

run_cycle() {
  local families="" note="" reason="" ok=0 i=0
  families="$(join_csv "${NORMALIZED_FAMILIES[@]}")"
  MUTATED=0
  log "event=start iface=${WG_IFACE} service=${WG_SERVICE} families=${families} route_mode=${ROUTE_MODE} dry_run=${DRY_RUN} once=${ONCE}"

  check_health
  ok=$?
  note="$(current_note)"
  reason="$(join_csv "${REASONS[@]}")"
  if (( ok == 0 )); then
    healthy_status "$families" "$note"
    return 0
  fi

  log "event=unhealthy phase=initial note=${note} reason=${reason} handshake=${HANDSHAKE_STATE}"

  # Dry-run cannot put the rule back, and probes already succeeded. A live run
  # would restore the route and stop, so do not claim a WireGuard restart.
  if (( DRY_RUN == 1 )) && reasons_only_route; then
    log "event=route action=would-restore-only"
    emit_status dirty "families=${families} handshake=${HANDSHAKE_STATE} note=${note} reason=${reason} dry_run=1"
    return 1
  fi

  log "event=recheck delay_sec=${RECHECK_DELAY_SEC}"
  sleep "$RECHECK_DELAY_SEC"

  check_health
  ok=$?
  note="$(current_note)"
  reason="$(join_csv "${REASONS[@]}")"
  if (( ok == 0 )); then
    if (( MUTATED == 1 )); then
      emit_status recovered "families=${families} handshake=${HANDSHAKE_STATE} note=route-restored dry_run=${DRY_RUN}"
    elif (( IDLE == 1 )); then
      emit_status idle-clean "families=${families} handshake=${HANDSHAKE_STATE} note=transient-recheck dry_run=${DRY_RUN}"
    else
      emit_status clean "families=${families} handshake=${HANDSHAKE_STATE} note=transient-recheck dry_run=${DRY_RUN}"
    fi
    return 0
  fi

  log "event=unhealthy phase=recheck note=${note} reason=${reason} handshake=${HANDSHAKE_STATE}"

  if (( DRY_RUN == 1 )); then
    log "event=bounce action=would-restart service=${WG_SERVICE} max=${MAX_BOUNCES}"
    emit_status dirty "families=${families} handshake=${HANDSHAKE_STATE} note=${note} reason=${reason} dry_run=1"
    return 1
  fi

  for (( i = 1; i <= 10#$MAX_BOUNCES; i++ )); do
    log "event=bounce action=restart service=${WG_SERVICE} attempt=${i} max=${MAX_BOUNCES}"
    if ! systemctl restart "$WG_SERVICE"; then
      log "event=bounce result=restart-failed attempt=${i} service=${WG_SERVICE}"
    else
      sleep "$POST_RESTART_SETTLE_SEC"
    fi
    check_health
    ok=$?
    note="$(current_note)"
    reason="$(join_csv "${REASONS[@]}")"
    if (( ok == 0 )); then
      emit_status recovered "families=${families} handshake=${HANDSHAKE_STATE} note=bounce bounces=${i} dry_run=0"
      return 0
    fi
    log "event=unhealthy phase=post-bounce attempt=${i} note=${note} reason=${reason}"
  done

  emit_status failed "families=${families} handshake=${HANDSHAKE_STATE} note=max-bounces bounces=${MAX_BOUNCES} reason=${reason} dry_run=0"
  return 1
}

cleanup() {
  if [[ -n "${TMP_WORK}" && -d "${TMP_WORK}" ]]; then
    rm -rf "${TMP_WORK}"
  fi
}

main() {
  local rc=0
  export LC_ALL=C
  snapshot_env
  parse_cli "$@"
  if (( SHOW_HELP == 1 )); then
    usage
    exit 0
  fi
  if (( SHOW_VERSION == 1 )); then
    printf '%s\n' "$VERSION"
    exit 0
  fi
  apply_config_layers
  validate
  prepare_log
  require_cmds
  TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/warp-exit-watchdog.XXXXXX")" || die 1 "mktemp failed"
  trap cleanup EXIT
  acquire_lock
  run_cycle
  rc=$?
  cleanup
  exit "$rc"
}

main "$@"
