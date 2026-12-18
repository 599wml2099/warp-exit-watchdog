#!/usr/bin/env bash
# Parser, dry-run, recovery, and installer tests for warp-exit-watchdog.
# Mocked curl/wg/ip/systemctl/sleep: no root and no WireGuard device.
# SPDX-License-Identifier: MIT

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
MOCKBIN=""
CASE_DIR=""
STATE=""
CONF=""
LOG=""
KEEP_WG_IFACE_SET=0
KEEP_WG_IFACE=""

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [[ -n "${CASE_DIR}" ]]; then
    printf 'case dir: %s\n' "$CASE_DIR" >&2
  fi
  if [[ -n "${LOG}" && -f "${LOG}" ]]; then
    printf '%s\n' '---- log ----' >&2
    cat "$LOG" >&2
  fi
  if [[ -n "${CASE_DIR}" && -f "${CASE_DIR}/stderr" ]]; then
    printf '%s\n' '---- stderr ----' >&2
    cat "${CASE_DIR}/stderr" >&2
  fi
  if [[ -n "${CASE_DIR}" && -f "${CASE_DIR}/stdout" ]]; then
    printf '%s\n' '---- stdout ----' >&2
    cat "${CASE_DIR}/stdout" >&2
  fi
  exit 1
}

ok() {
  PASS=$((PASS + 1))
  printf 'ok  %s\n' "$1"
}

write_mocks() {
  MOCKBIN="$(mktemp -d)"

  cat >"${MOCKBIN}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: "${WARP_TEST_DIR:?}"
: "${WARP_TEST_CURL_LOG:?}"
family=""
iface=""
output=""
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -4|--ipv4) family=4; shift ;;
    -6|--ipv6) family=6; shift ;;
    --interface) iface="${2:?}"; shift 2 ;;
    --max-time|--max-redirs|--user-agent|--write-out) shift 2 ;;
    --output) output="${2:?}"; shift 2 ;;
    --silent|--show-error|--location) shift ;;
    https://*) url="$1"; shift ;;
    *)
      printf 'mock curl: unexpected arg %s\n' "$1" >&2
      exit 1
      ;;
  esac
done
if [[ -z "$family" || -z "$iface" || -z "$output" || -z "$url" ]]; then
  printf 'mock curl: incomplete invocation\n' >&2
  exit 1
fi
printf 'curl family=%s iface=%s url=%s\n' "$family" "$iface" "$url" >>"$WARP_TEST_CURL_LOG"

count_file="${WARP_TEST_DIR}/curl.count"
n=0
if [[ -f "$count_file" ]]; then
  n="$(cat "$count_file")"
fi
n=$((n + 1))
printf '%s\n' "$n" >"$count_file"

emit() {
  local code="$1"
  local final_url="$2"
  local body="$3"
  printf '%s' "$body" >"$output"
  printf '%s\t%s\n' "$code" "$final_url"
}

if [[ -f "${WARP_TEST_DIR}/healed" && "${WARP_TEST_ALWAYS_BAD:-0}" != "1" ]]; then
  case "$url" in
    https://www.google.com/) emit 200 "https://www.google.com/" "ok" ;;
    https://www.youtube.com/premium) emit 200 "https://www.youtube.com/premium" "ok" ;;
    *)
      printf 'mock curl: unexpected url %s\n' "$url" >&2
      exit 1
      ;;
  esac
  exit 0
fi

fail_n="${WARP_TEST_FAIL_CURLS:-0}"
if [[ "$fail_n" =~ ^[0-9]+$ ]] && (( n <= fail_n )); then
  printf 'curl: (28) operation timed out\n' >&2
  exit 28
fi

case "$url" in
  https://www.google.com/)
    case "${WARP_TEST_GOOGLE:-ok}" in
      ok) emit 200 "https://www.google.com/" "ok" ;;
      hk-url) emit 200 "https://www.google.com.hk/" "redirected" ;;
      hk-body) emit 200 "https://www.google.com/" "please HKRedirect" ;;
      sorry-url) emit 429 "https://www.google.com/sorry/index" "unusual traffic" ;;
      sorry-body) emit 200 "https://www.google.com/" '<a href="/sorry/index">' ;;
      http) emit "${WARP_TEST_GOOGLE_CODE:-503}" "https://www.google.com/" "nope" ;;
      fail)
        printf 'curl: (28) operation timed out\n' >&2
        exit 28
        ;;
      *)
        printf 'mock curl: unknown google mode\n' >&2
        exit 1
        ;;
    esac
    ;;
  https://www.youtube.com/premium)
    case "${WARP_TEST_YOUTUBE:-ok}" in
      ok) emit 200 "https://www.youtube.com/premium" "YouTube Premium" ;;
      gl-hk-url) emit 200 "https://www.youtube.com/premium?gl=HK" "premium" ;;
      gl-cn-body) emit 200 "https://www.youtube.com/premium" "<html>gl=CN</html>" ;;
      country) emit 200 "https://www.youtube.com/premium" "The service is Not Available In Your Country today" ;;
      http) emit "${WARP_TEST_YOUTUBE_CODE:-451}" "https://www.youtube.com/premium" "blocked" ;;
      fail)
        printf 'curl: (28) operation timed out\n' >&2
        exit 28
        ;;
      *)
        printf 'mock curl: unknown youtube mode\n' >&2
        exit 1
        ;;
    esac
    ;;
  *)
    printf 'mock curl: unexpected url %s\n' "$url" >&2
    exit 1
    ;;
esac
EOF

  cat >"${MOCKBIN}/wg" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: "${WARP_TEST_WG_LOG:?}"
printf 'wg %s\n' "$*" >>"$WARP_TEST_WG_LOG"
if [[ "${1:-}" != "show" || "${3:-}" != "latest-handshakes" ]]; then
  printf 'mock wg: unexpected invocation\n' >&2
  exit 1
fi
mode="${WARP_TEST_HANDSHAKE:-fresh}"
case "$mode" in
  missing) exit 1 ;;
  none)
    printf 'TESTPEERPUBLICKEY=\t0\n'
    exit 0
    ;;
  fresh) age=10 ;;
  stale) age=10000 ;;
  mixed)
    now="$(date +%s)"
    printf 'PEERONE=\t0\n'
    printf 'PEERTWO=\t%s\n' "$((now - 5))"
    exit 0
    ;;
  *)
    if [[ "$mode" =~ ^[0-9]+$ ]]; then
      age="$mode"
    else
      printf 'mock wg: bad handshake mode\n' >&2
      exit 1
    fi
    ;;
esac
now="$(date +%s)"
printf 'TESTPEERPUBLICKEY=\t%s\n' "$((now - age))"
EOF

  cat >"${MOCKBIN}/ip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: "${WARP_TEST_DIR:?}"
: "${WARP_TEST_IP_LOG:?}"
printf 'ip %s\n' "$*" >>"$WARP_TEST_IP_LOG"
family="4"
if [[ "${1:-}" == "-4" || "${1:-}" == "-6" ]]; then
  family="${1#-}"
  shift
fi
kind="${1:-}"
action="${2:-}"
if [[ -z "$kind" || -z "$action" ]]; then
  printf 'mock ip: incomplete invocation\n' >&2
  exit 1
fi
shift 2

value_after() {
  local want="$1"
  local prev="" arg
  shift
  for arg in "$@"; do
    if [[ "$prev" == "$want" ]]; then
      printf '%s' "$arg"
      return 0
    fi
    prev="$arg"
  done
  return 1
}

if [[ "$kind" == "rule" && "$action" == "show" ]]; then
  if [[ -f "${WARP_TEST_DIR}/rule${family}.show" ]]; then
    cat "${WARP_TEST_DIR}/rule${family}.show"
    exit 0
  fi
  state="absent"
  if [[ -f "${WARP_TEST_DIR}/rule${family}" ]]; then
    state="$(cat "${WARP_TEST_DIR}/rule${family}")"
  fi
  iface="${WARP_TEST_IFACE:-wgcf}"
  table="${WARP_TEST_TABLE:-51820}"
  if [[ -f "${WARP_TEST_DIR}/rule${family}.iface" ]]; then
    iface="$(cat "${WARP_TEST_DIR}/rule${family}.iface")"
  fi
  if [[ -f "${WARP_TEST_DIR}/rule${family}.table" ]]; then
    table="$(cat "${WARP_TEST_DIR}/rule${family}.table")"
  fi
  printf '0:\tfrom all lookup local\n'
  printf '32766:\tfrom all lookup main\n'
  if [[ "$state" == "present" ]]; then
    printf '100:\tfrom all oif %s lookup %s\n' "$iface" "$table"
  fi
  printf '32767:\tfrom all lookup default\n'
  exit 0
fi

if [[ "$kind" == "rule" && "$action" == "add" ]]; then
  added_iface="$(value_after oif "$@")" || added_iface=""
  added_table="$(value_after lookup "$@")" || added_table=""
  printf 'present\n' >"${WARP_TEST_DIR}/rule${family}"
  printf '%s\n' "$added_iface" >"${WARP_TEST_DIR}/rule${family}.iface"
  printf '%s\n' "$added_table" >"${WARP_TEST_DIR}/rule${family}.table"
  exit 0
fi

if [[ "$kind" == "route" && "$action" == "show" ]]; then
  if [[ -f "${WARP_TEST_DIR}/route${family}.show" ]]; then
    cat "${WARP_TEST_DIR}/route${family}.show"
    exit 0
  fi
  state="absent"
  if [[ -f "${WARP_TEST_DIR}/route${family}" ]]; then
    state="$(cat "${WARP_TEST_DIR}/route${family}")"
  fi
  dev="${WARP_TEST_IFACE:-wgcf}"
  metric="${WARP_TEST_METRIC:-2000}"
  if [[ -f "${WARP_TEST_DIR}/route${family}.dev" ]]; then
    dev="$(cat "${WARP_TEST_DIR}/route${family}.dev")"
  fi
  if [[ -f "${WARP_TEST_DIR}/route${family}.metric" ]]; then
    metric="$(cat "${WARP_TEST_DIR}/route${family}.metric")"
  fi
  printf 'default dev eth0 metric 100\n'
  if [[ "$state" == "present" ]]; then
    printf 'default dev %s metric %s\n' "$dev" "$metric"
  fi
  exit 0
fi

if [[ "$kind" == "route" && "$action" == "add" ]]; then
  added_dev="$(value_after dev "$@")" || added_dev=""
  added_metric="$(value_after metric "$@")" || added_metric=""
  printf 'present\n' >"${WARP_TEST_DIR}/route${family}"
  printf '%s\n' "$added_dev" >"${WARP_TEST_DIR}/route${family}.dev"
  printf '%s\n' "$added_metric" >"${WARP_TEST_DIR}/route${family}.metric"
  exit 0
fi

printf 'mock ip: unhandled %s %s\n' "$kind" "$action" >&2
exit 1
EOF

  cat >"${MOCKBIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: "${WARP_TEST_DIR:?}"
: "${WARP_TEST_SYSTEMCTL_LOG:?}"
printf 'systemctl %s\n' "$*" >>"$WARP_TEST_SYSTEMCTL_LOG"
if [[ "${1:-}" != "restart" || "$#" -ne 2 ]]; then
  printf 'mock systemctl: unexpected invocation\n' >&2
  exit 1
fi
case "$2" in
  wg-quick@*) ;;
  *)
    printf 'mock systemctl: refusing %s\n' "$2" >&2
    exit 1
    ;;
esac
if [[ "${WARP_TEST_HEAL_ON_RESTART:-0}" == "1" ]]; then
  : >"${WARP_TEST_DIR}/healed"
fi
exit 0
EOF

  cat >"${MOCKBIN}/sleep" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
: "${WARP_TEST_SLEEP_LOG:?}"
printf 'sleep %s\n' "$*" >>"$WARP_TEST_SLEEP_LOG"
exit 0
EOF

  chmod 0755 "${MOCKBIN}/curl" "${MOCKBIN}/wg" "${MOCKBIN}/ip" "${MOCKBIN}/systemctl" "${MOCKBIN}/sleep"
  bash -n "${MOCKBIN}/curl"
  bash -n "${MOCKBIN}/wg"
  bash -n "${MOCKBIN}/ip"
  bash -n "${MOCKBIN}/systemctl"
  bash -n "${MOCKBIN}/sleep"
}

setup_case() {
  CASE_DIR="$(mktemp -d)"
  STATE="${CASE_DIR}/state"
  CONF="${CASE_DIR}/watchdog.env"
  LOG="${CASE_DIR}/watchdog.log"
  mkdir -p "$STATE"
  printf 'present\n' >"${STATE}/rule4"
  printf 'present\n' >"${STATE}/rule6"
  printf 'present\n' >"${STATE}/route4"
  printf 'present\n' >"${STATE}/route6"
  : >"${STATE}/curl.log"
  : >"${STATE}/ip.log"
  : >"${STATE}/wg.log"
  : >"${STATE}/systemctl.log"
  : >"${STATE}/sleep.log"
  cat >"$CONF" <<'EOF'
WG_IFACE=wgcf
WG_SERVICE=wg-quick@wgcf
CHECK_FAMILIES="4 6"
ROUTE_MODE=policy
ROUTE_TABLE=51820
ROUTE_METRIC=2000
MAX_BOUNCES=5
RECHECK_DELAY_SEC=60
STALE_HANDSHAKE_SEC=180
POST_RESTART_SETTLE_SEC=5
EOF
  WARP_TEST_HANDSHAKE=fresh
  WARP_TEST_GOOGLE=ok
  WARP_TEST_YOUTUBE=ok
  WARP_TEST_FAIL_CURLS=0
  WARP_TEST_HEAL_ON_RESTART=0
  WARP_TEST_ALWAYS_BAD=0
  WARP_TEST_IFACE=wgcf
  WARP_TEST_TABLE=51820
  WARP_TEST_METRIC=2000
  WARP_TEST_GOOGLE_CODE=503
  WARP_TEST_YOUTUBE_CODE=451
  KEEP_WG_IFACE_SET=0
  KEEP_WG_IFACE=""
  export WARP_TEST_DIR="$STATE"
  export WARP_TEST_CURL_LOG="${STATE}/curl.log"
  export WARP_TEST_IP_LOG="${STATE}/ip.log"
  export WARP_TEST_WG_LOG="${STATE}/wg.log"
  export WARP_TEST_SYSTEMCTL_LOG="${STATE}/systemctl.log"
  export WARP_TEST_SLEEP_LOG="${STATE}/sleep.log"
  export WARP_TEST_HANDSHAKE WARP_TEST_GOOGLE WARP_TEST_YOUTUBE
  export WARP_TEST_FAIL_CURLS WARP_TEST_HEAL_ON_RESTART WARP_TEST_ALWAYS_BAD
  export WARP_TEST_IFACE WARP_TEST_TABLE WARP_TEST_METRIC
  export WARP_TEST_GOOGLE_CODE WARP_TEST_YOUTUBE_CODE
}

run_wd() {
  local -a prefix=()
  local ec=0
  prefix=(
    env
    -u WG_SERVICE
    -u CHECK_FAMILIES
    -u ROUTE_MODE
    -u ROUTE_TABLE
    -u ROUTE_METRIC
    -u MAX_BOUNCES
    -u RECHECK_DELAY_SEC
    -u STALE_HANDSHAKE_SEC
    -u LOG_FILE
    -u CONFIG_FILE
    -u POST_RESTART_SETTLE_SEC
    -u WG_IFACE
  )
  if [[ "$KEEP_WG_IFACE_SET" -eq 1 ]]; then
    prefix+=("WG_IFACE=${KEEP_WG_IFACE}")
  fi
  prefix+=(
    "PATH=${MOCKBIN}:/usr/bin:/bin"
    "WARP_TEST_DIR=${STATE}"
    "WARP_TEST_CURL_LOG=${STATE}/curl.log"
    "WARP_TEST_IP_LOG=${STATE}/ip.log"
    "WARP_TEST_WG_LOG=${STATE}/wg.log"
    "WARP_TEST_SYSTEMCTL_LOG=${STATE}/systemctl.log"
    "WARP_TEST_SLEEP_LOG=${STATE}/sleep.log"
    "WARP_TEST_HANDSHAKE=${WARP_TEST_HANDSHAKE}"
    "WARP_TEST_GOOGLE=${WARP_TEST_GOOGLE}"
    "WARP_TEST_YOUTUBE=${WARP_TEST_YOUTUBE}"
    "WARP_TEST_FAIL_CURLS=${WARP_TEST_FAIL_CURLS}"
    "WARP_TEST_HEAL_ON_RESTART=${WARP_TEST_HEAL_ON_RESTART}"
    "WARP_TEST_ALWAYS_BAD=${WARP_TEST_ALWAYS_BAD}"
    "WARP_TEST_IFACE=${WARP_TEST_IFACE}"
    "WARP_TEST_TABLE=${WARP_TEST_TABLE}"
    "WARP_TEST_METRIC=${WARP_TEST_METRIC}"
    "WARP_TEST_GOOGLE_CODE=${WARP_TEST_GOOGLE_CODE}"
    "WARP_TEST_YOUTUBE_CODE=${WARP_TEST_YOUTUBE_CODE}"
  )
  set +e
  "${prefix[@]}" bash "$ROOT/bin/warp-exit-watchdog.sh" \
    --config "$CONF" \
    --log-file "$LOG" \
    "$@" >"${CASE_DIR}/stdout" 2>"${CASE_DIR}/stderr"
  ec=$?
  set -e
  printf '%s\n' "$ec" >"${CASE_DIR}/exit"
}

assert_exit() {
  local want="$1"
  local got
  got="$(cat "${CASE_DIR}/exit")"
  if [[ "$got" != "$want" ]]; then
    fail "exit ${got}, want ${want}"
  fi
}

last_status_line() {
  grep 'status=' "$LOG" | tail -n 1 || true
}

assert_token() {
  local needle="$1"
  local line pad
  line="$(last_status_line)"
  pad=" ${line} "
  if [[ "$pad" != *" ${needle} "* ]]; then
    fail "expected token ${needle} in [${line}]"
  fi
}

assert_contains() {
  local needle="$1"
  local line
  line="$(last_status_line)"
  if [[ "$line" != *"$needle"* ]]; then
    fail "expected ${needle} in [${line}]"
  fi
}

assert_log_contains() {
  local needle="$1"
  if ! grep -q -F "$needle" "$LOG"; then
    fail "log missing ${needle}"
  fi
}

assert_log_lacks() {
  local needle="$1"
  if grep -q -F "$needle" "$LOG"; then
    fail "log unexpectedly contains ${needle}"
  fi
}

assert_no_mutation() {
  if [[ -s "${STATE}/systemctl.log" ]]; then
    fail "systemctl was invoked: $(cat "${STATE}/systemctl.log")"
  fi
  if grep -q -E 'rule add|route add' "${STATE}/ip.log"; then
    fail "ip changed routes: $(cat "${STATE}/ip.log")"
  fi
}

assert_no_sleep() {
  if [[ -s "${STATE}/sleep.log" ]]; then
    fail "sleep was invoked: $(cat "${STATE}/sleep.log")"
  fi
}

write_single_family_config() {
  local family="$1"
  local mode="${2:-policy}"
  local bounces="${3:-5}"
  local recheck="${4:-60}"
  local settle="${5:-5}"
  cat >"$CONF" <<EOF
WG_IFACE=wgcf
WG_SERVICE=wg-quick@wgcf
CHECK_FAMILIES="${family}"
ROUTE_MODE=${mode}
ROUTE_TABLE=51820
ROUTE_METRIC=2000
MAX_BOUNCES=${bounces}
RECHECK_DELAY_SEC=${recheck}
STALE_HANDSHAKE_SEC=180
POST_RESTART_SETTLE_SEC=${settle}
EOF
}

# --- static checks ----------------------------------------------------------

bash -n "$ROOT/bin/warp-exit-watchdog.sh"
bash -n "$ROOT/install.sh"
ok "syntax"

if ! grep -q '^#!/usr/bin/env bash$' "$ROOT/bin/warp-exit-watchdog.sh"; then
  fail "watchdog shebang"
fi
if ! grep -qx 'set -uo pipefail' "$ROOT/bin/warp-exit-watchdog.sh"; then
  fail "watchdog must use set -uo pipefail"
fi
mapfile -t restart_lines < <(grep -n 'systemctl restart' "$ROOT/bin/warp-exit-watchdog.sh")
if [[ "${#restart_lines[@]}" -ne 1 ]]; then
  fail "expected exactly one systemctl restart, found ${#restart_lines[@]}"
fi
restart_needle="systemctl restart \"\$WG_SERVICE\""
case "${restart_lines[0]}" in
  *"$restart_needle"*) ;;
  *) fail "restart is not limited to WG_SERVICE: ${restart_lines[0]}" ;;
esac
if grep -E 'systemctl[[:space:]]+(start|stop|reload|try-restart)[[:space:]]' "$ROOT/bin/warp-exit-watchdog.sh"; then
  fail "unexpected systemctl action in the watchdog"
fi
if grep -E 'xray|sing-box|singbox' "$ROOT/bin/warp-exit-watchdog.sh"; then
  fail "watchdog names a proxy service"
fi
ok "watchdog restarts only WG_SERVICE"

if grep -RInE --exclude-dir=.git '([0-9]{1,3}\.){3}[0-9]{1,3}' "$ROOT"; then
  fail "found a dotted IP address"
fi
if grep -RInE \
  --exclude-dir=.git \
  --exclude='test_watchdog.sh' \
  'BEGIN [A-Z ]*PRIVATE KEY|ssh-ed25519|ssh-rsa|ssh-dss' \
  "$ROOT"; then
  fail "found key material"
fi
ok "sanitized tree"

grep -q 'ExecStart=/usr/local/bin/warp-exit-watchdog.sh --once' "$ROOT/systemd/warp-exit-watchdog.service"
grep -q 'Type=oneshot' "$ROOT/systemd/warp-exit-watchdog.service"
grep -q 'TimeoutStartSec=15min' "$ROOT/systemd/warp-exit-watchdog.service"
grep -q 'OnBootSec=2min' "$ROOT/systemd/warp-exit-watchdog.timer"
grep -q 'OnUnitActiveSec=30min' "$ROOT/systemd/warp-exit-watchdog.timer"
grep -q 'Persistent=true' "$ROOT/systemd/warp-exit-watchdog.timer"
grep -q 'ManageForeignRoutingPolicyRules=no' "$ROOT/systemd/99-keep-foreign-rules.conf"
grep -q 'ManageForeignRoutes=no' "$ROOT/systemd/99-keep-foreign-rules.conf"
grep -q 'WG_IFACE=wgcf' "$ROOT/config/warp-exit-watchdog.env.example"
ok "unit and example files"

help_out="$(bash "$ROOT/bin/warp-exit-watchdog.sh" --help)"
if [[ "$help_out" != *"--dry-run"* || "$help_out" != *"--once"* ]]; then
  fail "help text is incomplete"
fi
version_out="$(bash "$ROOT/bin/warp-exit-watchdog.sh" --version)"
if [[ "$version_out" != "1.0.0" ]]; then
  fail "version ${version_out}"
fi
ok "help and version"

write_mocks
ok "mocks"

# --- health -----------------------------------------------------------------

setup_case
cp "$ROOT/config/warp-exit-watchdog.env.example" "$CONF"
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
assert_token "note=handshake-fresh"
assert_token "dry_run=1"
assert_token "families=4,6"
assert_no_mutation
assert_no_sleep
if [[ "$(grep -c 'family=4' "${STATE}/curl.log")" -ne 2 ]]; then
  fail "expected two IPv4 probes"
fi
if [[ "$(grep -c 'family=6' "${STATE}/curl.log")" -ne 2 ]]; then
  fail "expected two IPv6 probes"
fi
if ! grep -q 'url=https://www.google.com/' "${STATE}/curl.log"; then
  fail "google probe URL"
fi
if ! grep -q 'url=https://www.youtube.com/premium' "${STATE}/curl.log"; then
  fail "youtube probe URL"
fi
ok "example config clean dual stack"

setup_case
write_single_family_config 4
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
assert_token "families=4"
if grep -q 'family=6' "${STATE}/curl.log"; then
  fail "IPv6 probe ran for a v4-only check"
fi
if grep -q 'ip -6 ' "${STATE}/ip.log"; then
  fail "IPv6 rule check ran for a v4-only check"
fi
ok "family 4 only"

setup_case
write_single_family_config "6 4"
run_wd --dry-run --once
assert_exit 0
assert_token "families=6,4"
first_curl="$(head -n 1 "${STATE}/curl.log")"
if [[ "$first_curl" != *"family=6"* ]]; then
  fail "family order was not preserved: ${first_curl}"
fi
ok "family order"

setup_case
WARP_TEST_HANDSHAKE=stale
run_wd --dry-run --once
assert_exit 0
assert_token "status=idle-clean"
assert_token "note=idle-handshake-stale"
assert_no_mutation
assert_no_sleep
ok "stale handshake with good probes is idle"

setup_case
WARP_TEST_HANDSHAKE=none
run_wd --dry-run --once
assert_exit 0
assert_token "status=idle-clean"
assert_token "note=idle-no-handshake"
assert_no_mutation
ok "no handshake with good probes is idle"

setup_case
WARP_TEST_HANDSHAKE=missing
run_wd --dry-run --once
assert_exit 0
assert_token "status=idle-clean"
assert_token "note=idle-handshake-unknown"
assert_no_mutation
ok "wg show failure with good probes is not bounced"

setup_case
WARP_TEST_HANDSHAKE=mixed
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
assert_token "note=handshake-fresh"
ok "newest handshake wins when another peer never handshook"

setup_case
write_single_family_config 4
WARP_TEST_HANDSHAKE=stale
WARP_TEST_GOOGLE=fail
run_wd --dry-run --once
assert_exit 1
assert_token "status=dirty"
assert_token "note=stale-and-probe-failed"
assert_contains "f4:google-curl-failed"
assert_log_contains "action=would-restart service=wg-quick@wgcf"
assert_no_mutation
if ! grep -qx 'sleep 60' "${STATE}/sleep.log"; then
  fail "recheck did not sleep 60: $(cat "${STATE}/sleep.log")"
fi
ok "stale handshake and failed probe is dirty in dry-run"

setup_case
write_single_family_config 4
WARP_TEST_GOOGLE=fail
run_wd --dry-run --once
assert_exit 1
assert_token "status=dirty"
assert_token "note=active-but-unhealthy"
assert_log_contains "action=would-restart"
assert_no_mutation
ok "fresh handshake and failed probe is active-but-unhealthy"

probe_dirty() {
  local name="$1"
  local google="$2"
  local youtube="$3"
  local token="$4"
  setup_case
  write_single_family_config 4
  WARP_TEST_GOOGLE="$google"
  WARP_TEST_YOUTUBE="$youtube"
  run_wd --dry-run --once
  assert_exit 1
  assert_token "status=dirty"
  assert_token "note=active-but-unhealthy"
  assert_contains "$token"
  assert_no_mutation
  ok "$name"
}

probe_dirty "youtube gl=HK url" ok gl-hk-url "f4:youtube-region-gl"
probe_dirty "youtube gl=CN body" ok gl-cn-body "f4:youtube-region-gl"
probe_dirty "youtube country text" ok country "f4:youtube-region-block"
probe_dirty "google hk url" hk-url ok "f4:google-hk-redirect"
probe_dirty "google hkredirect body" hk-body ok "f4:google-hk-redirect"
probe_dirty "google sorry url" sorry-url ok "f4:google-sorry"
probe_dirty "google sorry body" sorry-body ok "f4:google-sorry"
probe_dirty "google http 503" http ok "f4:google-http-503"
probe_dirty "youtube http 451" ok http "f4:youtube-http-451"

setup_case
write_single_family_config 4 policy 5 7 5
WARP_TEST_FAIL_CURLS=1
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
assert_token "note=transient-recheck"
assert_no_mutation
if ! grep -qx 'sleep 7' "${STATE}/sleep.log"; then
  fail "transient recheck sleep: $(cat "${STATE}/sleep.log")"
fi
ok "transient probe failure clears on recheck"

setup_case
write_single_family_config 4 policy 5 4 2
WARP_TEST_HANDSHAKE=stale
WARP_TEST_FAIL_CURLS=1
run_wd --once
assert_exit 0
assert_token "status=idle-clean"
assert_token "note=transient-recheck"
assert_no_mutation
ok "stale tunnel that recovers on recheck stays idle"

setup_case
write_single_family_config 4 policy 5 3 1
WARP_TEST_GOOGLE=fail
WARP_TEST_HEAL_ON_RESTART=1
run_wd --once
assert_exit 0
assert_token "status=recovered"
assert_token "note=bounce"
assert_token "bounces=1"
if [[ "$(grep -c '^systemctl restart wg-quick@wgcf$' "${STATE}/systemctl.log")" -ne 1 ]]; then
  fail "expected one wg-quick restart: $(cat "${STATE}/systemctl.log")"
fi
if grep -v '^systemctl restart wg-quick@wgcf$' "${STATE}/systemctl.log" | grep -q .; then
  fail "unexpected systemctl line: $(cat "${STATE}/systemctl.log")"
fi
expected_sleep="$(printf '%s\n' 'sleep 3' 'sleep 1')"
if [[ "$(cat "${STATE}/sleep.log")" != "$expected_sleep" ]]; then
  fail "bounce sleep sequence: $(cat "${STATE}/sleep.log")"
fi
ok "one bounce recovers and restarts only wg-quick"

setup_case
write_single_family_config 4 policy 2 3 1
WARP_TEST_GOOGLE=fail
run_wd --once
assert_exit 1
assert_token "status=failed"
assert_token "note=max-bounces"
assert_token "bounces=2"
assert_contains "f4:google-curl-failed"
if [[ "$(grep -c '^systemctl restart wg-quick@wgcf$' "${STATE}/systemctl.log")" -ne 2 ]]; then
  fail "expected two restarts: $(cat "${STATE}/systemctl.log")"
fi
ok "bounces stop at MAX_BOUNCES"

setup_case
write_single_family_config 4 policy 0 3 1
WARP_TEST_GOOGLE=fail
run_wd --once
assert_exit 1
assert_token "status=failed"
assert_token "bounces=0"
assert_no_mutation
if ! grep -qx 'sleep 3' "${STATE}/sleep.log"; then
  fail "expected only the recheck sleep"
fi
ok "MAX_BOUNCES=0 reports failure without restart"

setup_case
write_single_family_config 4
printf 'absent\n' >"${STATE}/rule4"
run_wd --dry-run --once
assert_exit 1
assert_token "status=dirty"
assert_token "note=route-missing"
assert_contains "f4:route-missing"
assert_log_contains "action=would-restore-only"
assert_log_lacks "would-restart"
assert_no_mutation
assert_no_sleep
ok "dry-run missing policy rule does not add or restart"

setup_case
write_single_family_config 4
printf 'absent\n' >"${STATE}/rule4"
run_wd --once
assert_exit 0
assert_token "status=recovered"
assert_token "note=route-restored"
assert_no_sleep
if [[ -s "${STATE}/systemctl.log" ]]; then
  fail "route restore restarted wireguard"
fi
if ! grep -q 'ip -4 rule add oif wgcf lookup 51820' "${STATE}/ip.log"; then
  fail "policy rule was not restored: $(cat "${STATE}/ip.log")"
fi
ok "live run restores a missing policy rule without a bounce"

setup_case
write_single_family_config 4
printf 'absent\n' >"${STATE}/rule4"
WARP_TEST_GOOGLE=fail
run_wd --dry-run --once
assert_exit 1
assert_log_contains "action=would-restore"
assert_log_contains "action=would-restart"
assert_no_mutation
ok "dry-run with a missing rule and a bad probe would restore and restart"

setup_case
write_single_family_config 4
cat >"${STATE}/rule4.show" <<'EOF'
0:	from all lookup local
100:	from all oif wgcf0 lookup 51820
101:	from all oif wgcf lookup 999
102:	from all oif eth0 lookup 51820
32767:	from all lookup default
EOF
run_wd --dry-run --once
assert_exit 1
assert_token "note=route-missing"
assert_no_mutation
ok "lookalike policy rules do not count"

setup_case
write_single_family_config 4 metric
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
assert_no_mutation
if ! grep -q 'ip -4 route show' "${STATE}/ip.log"; then
  fail "metric mode did not show routes"
fi
if grep -q 'ip -4 rule ' "${STATE}/ip.log"; then
  fail "metric mode inspected policy rules"
fi
ok "metric mode with the default route present is clean"

setup_case
write_single_family_config 4 metric
printf 'absent\n' >"${STATE}/route4"
run_wd --dry-run --once
assert_exit 1
assert_token "note=route-missing"
assert_log_lacks "would-restart"
assert_no_mutation
assert_no_sleep
ok "dry-run missing metric route does not add"

setup_case
write_single_family_config 4 metric
printf 'absent\n' >"${STATE}/route4"
# Ask for a non-default metric via the flag so the add line is unambiguous.
run_wd --once --route-metric 1500
assert_exit 0
assert_token "status=recovered"
assert_token "note=route-restored"
if ! grep -q 'ip -4 route add default dev wgcf metric 1500' "${STATE}/ip.log"; then
  fail "metric route was not restored: $(cat "${STATE}/ip.log")"
fi
if [[ -s "${STATE}/systemctl.log" ]]; then
  fail "metric restore restarted wireguard"
fi
ok "live run restores a missing metric route"

setup_case
write_single_family_config 4 metric
cat >"${STATE}/route4.show" <<'EOF'
default dev eth0 metric 100
default dev wgcf metric 20000
default dev wgcf0 metric 2000
EOF
run_wd --dry-run --once
assert_exit 1
assert_token "note=route-missing"
assert_no_mutation
ok "nearby metric and interface names do not count"

# --- parser and precedence --------------------------------------------------

setup_case
run_wd --dry-run --service xray
assert_exit 2
if [[ -s "${STATE}/wg.log" || -s "${STATE}/systemctl.log" ]]; then
  fail "rejected service still ran checks"
fi
if ! grep -q 'wg-quick@ instance' "${CASE_DIR}/stderr"; then
  fail "missing service error"
fi
ok "refuses xray"

setup_case
run_wd --dry-run --service sing-box
assert_exit 2
assert_no_mutation
ok "refuses sing-box"

setup_case
run_wd --dry-run --service 'wg-quick@wgcf;systemctl restart xray'
assert_exit 2
ok "refuses a service value with a command separator"

setup_case
sentinel="${CASE_DIR}/pwned"
cat >"$CONF" <<EOF
WG_IFACE=wgcf; touch ${sentinel}
EOF
run_wd --dry-run --once
assert_exit 2
if [[ -e "$sentinel" ]]; then
  fail "config value was executed"
fi
ok "config values are not executed"

setup_case
run_wd --dry-run --iface '../evil'
assert_exit 2
ok "refuses a path-like interface"

setup_case
run_wd --dry-run --families 7
assert_exit 2
ok "refuses an unknown family"

setup_case
run_wd --dry-run --route-mode nat
assert_exit 2
ok "refuses an unknown route mode"

setup_case
run_wd --dry-run --max-bounces -1
assert_exit 2
ok "refuses a negative bounce limit"

setup_case
printf 'NOT A LINE\n' >"$CONF"
run_wd --dry-run --once
assert_exit 2
ok "refuses a malformed config line"

setup_case
printf 'UNKNOWN_KEY=1\n' >"$CONF"
run_wd --dry-run --once
assert_exit 2
ok "refuses an unknown config key"

setup_case
cat >"$CONF" <<'EOF'
# comment
export WG_IFACE=wgexport

CHECK_FAMILIES="4" # v4 only
ROUTE_MODE=policy
EOF
WARP_TEST_IFACE=wgexport
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
assert_token "families=4"
if ! grep -q 'wg show wgexport latest-handshakes' "${STATE}/wg.log"; then
  fail "export/quoted config was not applied: $(cat "${STATE}/wg.log")"
fi
ok "comments, export, and quotes parse"

setup_case
printf 'WG_IFACE=fromfile\n' >"$CONF"
WARP_TEST_IFACE=fromfile
run_wd --dry-run --once
assert_exit 0
if ! grep -q 'wg show fromfile latest-handshakes' "${STATE}/wg.log"; then
  fail "file iface was not used"
fi
ok "config file sets the interface"

setup_case
printf 'WG_IFACE=fromfile\n' >"$CONF"
KEEP_WG_IFACE_SET=1
KEEP_WG_IFACE=fromenv
WARP_TEST_IFACE=fromenv
run_wd --dry-run --once
assert_exit 0
if ! grep -q 'wg show fromenv latest-handshakes' "${STATE}/wg.log"; then
  fail "environment did not override the file: $(cat "${STATE}/wg.log")"
fi
ok "environment overrides the config file"

setup_case
printf 'WG_IFACE=fromfile\n' >"$CONF"
KEEP_WG_IFACE_SET=1
KEEP_WG_IFACE=fromenv
WARP_TEST_IFACE=fromcli
run_wd --dry-run --once --iface fromcli
assert_exit 0
if ! grep -q 'wg show fromcli latest-handshakes' "${STATE}/wg.log"; then
  fail "flag did not override the environment: $(cat "${STATE}/wg.log")"
fi
ok "flags override the environment"

setup_case
write_single_family_config 4 policy 5 60 5
WARP_TEST_GOOGLE=fail
run_wd --dry-run --once --recheck-delay 9
assert_exit 1
if ! grep -qx 'sleep 9' "${STATE}/sleep.log"; then
  fail "flag did not override recheck delay: $(cat "${STATE}/sleep.log")"
fi
ok "recheck-delay flag overrides the config file"

setup_case
run_wd --once
assert_exit 0
assert_token "status=clean"
assert_token "dry_run=0"
ok "default single cycle without --dry-run"

# Leading zero must be decimal, not octal.
setup_case
write_single_family_config 4 policy 5 08 5
run_wd --dry-run --once
assert_exit 0
assert_token "status=clean"
ok "leading-zero recheck delay is accepted as decimal"

# --- installer --------------------------------------------------------------

help_install="$(bash "$ROOT/install.sh" --help)"
if [[ "$help_install" != *"--with-networkd"* ]]; then
  fail "install help"
fi
ok "install help"

if [[ "${EUID}" -ne 0 ]]; then
  noroot="$(mktemp -d)"
  set +e
  bash "$ROOT/install.sh" --no-enable >"${noroot}/out" 2>"${noroot}/err"
  noroot_ec=$?
  set -e
  if [[ "$noroot_ec" -ne 1 ]]; then
    fail "non-root install exit ${noroot_ec}"
  fi
  if ! grep -q 'root' "${noroot}/err"; then
    fail "non-root install message"
  fi
  ok "install requires root without DESTDIR"
fi

stage="$(mktemp -d)"
mkdir -p "${stage}/usr/local/bin"
printf 'old-script\n' >"${stage}/usr/local/bin/warp-exit-watchdog.sh"
if ! DESTDIR="$stage" bash "$ROOT/install.sh" --with-networkd --no-enable >"${stage}/install.out" 2>&1; then
  cat "${stage}/install.out" >&2
  fail "install failed"
fi
mapfile -t backups < <(find "${stage}/root" -mindepth 1 -maxdepth 1 -type d -name 'warp-exit-watchdog-backup-*')
if [[ "${#backups[@]}" -ne 1 ]]; then
  fail "expected one backup dir, found ${#backups[@]}"
fi
backup="${backups[0]}"
if [[ ! -x "${backup}/ROLLBACK.sh" ]]; then
  fail "ROLLBACK.sh is not executable"
fi
bash -n "${backup}/ROLLBACK.sh"
if ! grep -q 'old-script' "${backup}/usr/local/bin/warp-exit-watchdog.sh"; then
  fail "backup did not keep the previous script"
fi
if ! grep -q 'set -uo pipefail' "${stage}/usr/local/bin/warp-exit-watchdog.sh"; then
  fail "new script was not installed"
fi
[[ -f "${stage}/etc/systemd/system/warp-exit-watchdog.service" ]]
[[ -f "${stage}/etc/systemd/system/warp-exit-watchdog.timer" ]]
[[ -f "${stage}/etc/systemd/networkd.conf.d/99-keep-foreign-rules.conf" ]]
if ! grep -q 'ManageForeignRoutes=no' "${stage}/etc/systemd/networkd.conf.d/99-keep-foreign-rules.conf"; then
  fail "networkd drop-in content"
fi
if ! grep -q 'WG_IFACE=wgcf' "${stage}/etc/default/warp-exit-watchdog"; then
  fail "default config was not seeded"
fi
if ! DESTDIR="$stage" bash "${backup}/ROLLBACK.sh" >"${stage}/rollback.out" 2>&1; then
  cat "${stage}/rollback.out" >&2
  fail "rollback failed"
fi
if ! grep -q 'old-script' "${stage}/usr/local/bin/warp-exit-watchdog.sh"; then
  fail "rollback did not restore the previous script"
fi
if [[ -e "${stage}/etc/systemd/system/warp-exit-watchdog.service" \
  || -e "${stage}/etc/systemd/system/warp-exit-watchdog.timer" \
  || -e "${stage}/etc/systemd/networkd.conf.d/99-keep-foreign-rules.conf" \
  || -e "${stage}/etc/default/warp-exit-watchdog" ]]; then
  fail "rollback left installed files behind"
fi
ok "install backup, networkd drop-in, and rollback"

stage_plain="$(mktemp -d)"
if ! DESTDIR="$stage_plain" bash "$ROOT/install.sh" --no-enable >"${stage_plain}/install.out" 2>&1; then
  cat "${stage_plain}/install.out" >&2
  fail "install without networkd failed"
fi
if [[ -e "${stage_plain}/etc/systemd/networkd.conf.d/99-keep-foreign-rules.conf" ]]; then
  fail "networkd drop-in installed without --with-networkd"
fi
[[ -f "${stage_plain}/etc/systemd/system/warp-exit-watchdog.timer" ]]
ok "networkd drop-in is opt-in"

stage_keep="$(mktemp -d)"
mkdir -p "${stage_keep}/etc/default"
printf 'WG_IFACE=customiface\n' >"${stage_keep}/etc/default/warp-exit-watchdog"
if ! DESTDIR="$stage_keep" bash "$ROOT/install.sh" --no-enable >"${stage_keep}/install.out" 2>&1; then
  cat "${stage_keep}/install.out" >&2
  fail "install over existing config failed"
fi
if ! grep -qx 'WG_IFACE=customiface' "${stage_keep}/etc/default/warp-exit-watchdog"; then
  fail "existing config was overwritten"
fi
ok "existing config is kept"

if command -v shellcheck >/dev/null 2>&1; then
  shellcheck "$ROOT/bin/warp-exit-watchdog.sh" "$ROOT/install.sh" "$ROOT/tests/test_watchdog.sh"
  shellcheck "${MOCKBIN}/curl" "${MOCKBIN}/wg" "${MOCKBIN}/ip" "${MOCKBIN}/systemctl" "${MOCKBIN}/sleep"
  ok "shellcheck"
else
  printf 'skip shellcheck (not installed)\n'
fi

printf 'passed %s\n' "$PASS"
