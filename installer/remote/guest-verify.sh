#!/bin/sh
# Проверяет состояние mosdns внутри VM/LXC после обновления.
# stdout: строки key=value. Всегда завершается с кодом 0, чтобы отчёт разобрался полностью.
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_BIN=${MOSDNS_BIN:-/usr/local/bin/mosdns}
MOSDNS_LIB=${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}
MOSDNS_SBIN_DIR=${MOSDNS_SBIN_DIR:-/usr/local/sbin}
LOCAL_PROBE=${LOCAL_PROBE:-probe.home.arpa}
EXTERNAL_PROBE=${EXTERNAL_PROBE:-example.com}

sanitize_val() {
  printf '%s' "$1" | tr '\r\n\t' '   ' | tr -cd 'A-Za-z0-9._:/ -'
}

probe_host=127.0.0.1
probe_port=53
if [ -r "$MOSDNS_LIB" ]; then
  detected=$(
    # shellcheck disable=SC2269  # повторное присвоение нужно, чтобы экспортировать переменную для sourced common.sh
    MOSDNS_DIR=$MOSDNS_DIR
    export MOSDNS_DIR
    # shellcheck disable=SC1090
    . "$MOSDNS_LIB" >/dev/null 2>&1 || exit 0
    if command -v dns_probe_endpoint >/dev/null 2>&1; then
      dns_probe_endpoint 2>/dev/null || true
    else
      old_host=$(dns_probe_target 2>/dev/null || true)
      [ -z "$old_host" ] || printf '%s 53\n' "$old_host"
    fi
  )
  detected=$(sanitize_val "$detected")
  if [ -n "$detected" ]; then
    probe_host=${detected%% *}
    probe_port=${detected##* }
  fi
fi
CHECK_PORT=${CHECK_PORT:-$probe_port}

if [ -x "$MOSDNS_SBIN_DIR/mosdns-upgrade" ]; then
  printf 'mosdns_upgrade=yes\n'
else
  printf 'mosdns_upgrade=no\n'
fi

ver=
if [ -x "$MOSDNS_BIN" ]; then
  ver=$("$MOSDNS_BIN" version 2>/dev/null | head -n 1 || true)
  ver=$(sanitize_val "$ver")
fi
printf 'mosdns_version=%s\n' "$ver"

svc=unknown
if command -v rc-service >/dev/null 2>&1; then
  svc_out=$(rc-service mosdns status 2>&1 || true)
  case "$svc_out" in
    *started*) svc=started ;;
    *stopped*) svc=stopped ;;
    *) svc=other ;;
  esac
fi
printf 'service=%s\n' "$svc"

api_status=fail
if ! command -v mosdns_api_ok >/dev/null 2>&1; then
  api_check=$(dirname -- "$0")/api-check.sh
  if [ -r "$api_check" ]; then
    # shellcheck source=installer/remote/api-check.sh
    . "$api_check"
  fi
fi
if command -v mosdns_api_ok >/dev/null 2>&1 && mosdns_api_ok 2>/dev/null; then
  api_status=ok
fi
printf 'api=%s\n' "$api_status"
printf 'probe_host=%s\n' "$probe_host"

parse_dig_status() {
  txt=$1
  st=$(printf '%s\n' "$txt" | sed -n 's/.*status:[[:space:]]*\([A-Za-z0-9_]*\).*/\1/p' | head -n 1)
  if [ -z "$st" ]; then
    if printf '%s\n' "$txt" | grep -Eiq 'timed out|no servers could be reached|connection timed out'; then
      st=TIMEOUT
    else
      st=UNKNOWN
    fi
  fi
  printf '%s\n' "$st"
}

parse_dig_answer() {
  printf '%s\n' "$1" | awk '
    /^;; ANSWER SECTION:/ { show = 1; next }
    show && /^;;/ { exit }
    show && $4 == "A" && $5 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $5; exit }
  '
}

local_status=UNKNOWN
ext_status=UNKNOWN
ext_answer=
if command -v dig >/dev/null 2>&1; then
  local_out=$(dig +time=5 +tries=1 -p "$CHECK_PORT" "@${probe_host}" "$LOCAL_PROBE" A 2>&1 || true)
  local_status=$(parse_dig_status "$local_out")
  ext_out=$(dig +time=10 +tries=1 -p "$CHECK_PORT" "@${probe_host}" "$EXTERNAL_PROBE" A 2>&1 || true)
  ext_status=$(parse_dig_status "$ext_out")
  ext_answer=$(parse_dig_answer "$ext_out")
fi

printf 'dns_local_status=%s\n' "$(sanitize_val "$local_status")"
printf 'dns_external_status=%s\n' "$(sanitize_val "$ext_status")"
printf 'dns_external_answer=%s\n' "$(sanitize_val "$ext_answer")"
exit 0
