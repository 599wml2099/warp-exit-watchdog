#!/usr/bin/env bash
# Install warp-exit-watchdog.
# Existing files are copied into /root/warp-exit-watchdog-backup-<UTC timestamp>/
# and ROLLBACK.sh is written there before any new file is installed.
# SPDX-License-Identifier: MIT

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DESTDIR="${DESTDIR:-}"
DESTDIR="${DESTDIR%/}"
WITH_NETWORKD=0
ENABLE_TIMER=1

usage() {
  cat <<'EOF'
Usage: install.sh [--with-networkd] [--no-enable]

Install the watchdog script, systemd service, and timer.
When --with-networkd is set, also install the systemd-networkd drop-in that
keeps foreign WireGuard rules across networkd restarts.

Existing copies are saved under /root/warp-exit-watchdog-backup-<timestamp>/
and ROLLBACK.sh is written in that directory before files are replaced.

  --with-networkd   Install the optional networkd drop-in
  --no-enable       Do not enable or start the timer
  --help            Show this help

Set DESTDIR to stage the install without root and without systemctl.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-networkd)
      WITH_NETWORKD=1
      shift
      ;;
    --no-enable)
      ENABLE_TIMER=0
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      printf 'unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$DESTDIR" && "${EUID}" -ne 0 ]]; then
  printf 'run as root, or set DESTDIR to stage an install\n' >&2
  exit 1
fi

ts="$(date -u +%Y%m%dT%H%M%SZ)"
backup="${DESTDIR}/root/warp-exit-watchdog-backup-${ts}"
if [[ -e "$backup" ]]; then
  backup="${backup}-$$"
fi
mkdir -p "$backup"

manifest="${backup}/manifest"
plan="${backup}/plan"
: >"$manifest"
: >"$plan"

stage_file() {
  local src="$1"
  local rel="$2"
  local mode="$3"
  local dest="${DESTDIR}${rel}"
  mkdir -p "$(dirname "${backup}${rel}")"
  if [[ -e "$dest" ]]; then
    cp -a "$dest" "${backup}${rel}"
    printf 'restore %s\n' "$rel" >>"$manifest"
  else
    printf 'remove %s\n' "$rel" >>"$manifest"
  fi
  printf '%s %s %s\n' "$src" "$rel" "$mode" >>"$plan"
}

stage_file "$ROOT/bin/warp-exit-watchdog.sh" "/usr/local/bin/warp-exit-watchdog.sh" "0755"
stage_file "$ROOT/systemd/warp-exit-watchdog.service" "/etc/systemd/system/warp-exit-watchdog.service" "0644"
stage_file "$ROOT/systemd/warp-exit-watchdog.timer" "/etc/systemd/system/warp-exit-watchdog.timer" "0644"

if [[ "$WITH_NETWORKD" -eq 1 ]]; then
  stage_file \
    "$ROOT/systemd/99-keep-foreign-rules.conf" \
    "/etc/systemd/networkd.conf.d/99-keep-foreign-rules.conf" \
    "0644"
fi

default_config="/etc/default/warp-exit-watchdog"
if [[ -e "${DESTDIR}${default_config}" ]]; then
  printf 'keeping existing %s\n' "${DESTDIR}${default_config}"
else
  stage_file "$ROOT/config/warp-exit-watchdog.env.example" "$default_config" "0644"
fi

# ROLLBACK.sh is written before any new file is copied into place.
cat >"${backup}/ROLLBACK.sh" <<'EOF'
#!/usr/bin/env bash
# Restore the files snapshotted by install.sh. Written before those files were replaced.
set -euo pipefail
BACKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${DESTDIR:-}" && "${EUID}" -ne 0 ]]; then
  printf 'run as root\n' >&2
  exit 1
fi
if [[ -z "${DESTDIR:-}" ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl disable --now warp-exit-watchdog.timer || true
fi
while IFS= read -r action || [[ -n "${action}" ]]; do
  [[ -z "${action}" ]] && continue
  op="${action%% *}"
  rel="${action#* }"
  dest="${DESTDIR:-}${rel}"
  case "${op}" in
    restore)
      mkdir -p "$(dirname "${dest}")"
      cp -a "${BACKUP_DIR}${rel}" "${dest}"
      ;;
    remove)
      rm -f "${dest}"
      ;;
    *)
      printf 'unknown rollback action: %s\n' "${action}" >&2
      exit 1
      ;;
  esac
done < "${BACKUP_DIR}/manifest"
if [[ -z "${DESTDIR:-}" ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload || true
fi
printf 'rollback complete\n'
EOF
chmod 0755 "${backup}/ROLLBACK.sh"
printf 'wrote %s\n' "${backup}/ROLLBACK.sh"

while read -r src rel mode || [[ -n "${src:-}" ]]; do
  [[ -z "${src:-}" ]] && continue
  mkdir -p "$(dirname "${DESTDIR}${rel}")"
  install -m "$mode" "$src" "${DESTDIR}${rel}"
  printf 'installed %s\n' "${DESTDIR}${rel}"
done <"$plan"

if [[ "$WITH_NETWORKD" -eq 0 ]]; then
  printf 'networkd drop-in not installed; re-run with --with-networkd on hosts that use systemd-networkd\n'
fi

if [[ -n "$DESTDIR" ]]; then
  printf 'staged under %s\n' "$DESTDIR"
elif [[ "$ENABLE_TIMER" -eq 0 ]]; then
  printf 'installed; timer not enabled\n'
else
  if ! command -v systemctl >/dev/null 2>&1; then
    printf 'systemctl not found; units are installed but the timer was not enabled\n' >&2
    exit 1
  fi
  systemctl daemon-reload
  systemctl enable --now warp-exit-watchdog.timer
  printf 'timer enabled\n'
fi

printf 'backup %s\n' "$backup"
