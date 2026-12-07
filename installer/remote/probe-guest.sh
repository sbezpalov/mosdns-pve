#!/bin/sh
# Снимает с гостевой VM/LXC mosdns факты для обновления. Паролей и токенов не печатает.
# stdout: строки key=value.
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_BIN=${MOSDNS_BIN:-/usr/local/bin/mosdns}
MOSDNS_SBIN_DIR=${MOSDNS_SBIN_DIR:-/usr/local/sbin}

have() {
  if command -v "$1" >/dev/null 2>&1; then
    printf '%s=yes\n' "$2"
  else
    printf '%s=no\n' "$2"
  fi
}

sanitize_val() {
  printf '%s' "$1" | tr '\r\n\t' '   ' | tr -cd 'A-Za-z0-9._:/ -'
}

host_name=$(hostname 2>/dev/null || uname -n 2>/dev/null || true)
host_name=$(sanitize_val "$host_name")
printf 'hostname=%s\n' "${host_name%% *}"

os_id=
if [ -r /etc/os-release ]; then
  os_id=$(awk -F= '$1 == "ID" { gsub(/["\047]/, "", $2); print $2; exit }' /etc/os-release 2>/dev/null || true)
fi
if [ -z "$os_id" ]; then
  os_id=$(uname -s 2>/dev/null || true)
fi
os_id=$(sanitize_val "$os_id")
printf 'os=%s\n' "${os_id%% *}"

uid=$(id -u 2>/dev/null || printf '1')
printf 'uid=%s\n' "$uid"

if [ "$uid" = "0" ]; then
  printf 'doas=root\n'
  printf 'sudo=root\n'
else
  if command -v doas >/dev/null 2>&1 && doas -n true >/dev/null 2>&1; then
    printf 'doas=yes\n'
  else
    printf 'doas=no\n'
  fi
  if command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
    printf 'sudo=yes\n'
  else
    printf 'sudo=no\n'
  fi
fi

if [ -d "$MOSDNS_DIR" ] && [ -r "$MOSDNS_DIR/config.yaml" ]; then
  printf 'mosdns_dir=yes\n'
else
  printf 'mosdns_dir=no\n'
fi

if [ -x "$MOSDNS_BIN" ]; then
  printf 'mosdns_bin=yes\n'
else
  printf 'mosdns_bin=no\n'
fi

if [ -x "$MOSDNS_SBIN_DIR/mosdns-upgrade" ]; then
  printf 'mosdns_upgrade=yes\n'
else
  printf 'mosdns_upgrade=no\n'
fi

have tar tar
have sha256sum sha256sum
have awk awk
have dig dig
have curl curl
have python3 python3
have flock flock
have rc-service rc_service

service_status=unknown
if command -v rc-service >/dev/null 2>&1; then
  svc_out=$(rc-service mosdns status 2>&1 || true)
  case "$svc_out" in
    *started*) service_status=started ;;
    *stopped*) service_status=stopped ;;
    *) service_status=other ;;
  esac
fi
printf 'service_status=%s\n' "$service_status"
