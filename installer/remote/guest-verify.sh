#!/bin/sh
# Проверяет состояние mosdns внутри VM/LXC после обновления.
# stdout: строки key=value. Всегда завершается с кодом 0, чтобы отчёт разобрался полностью.
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_BIN=${MOSDNS_BIN:-/usr/local/bin/mosdns}
MOSDNS_SBIN_DIR=${MOSDNS_SBIN_DIR:-/usr/local/sbin}
LOCAL_PROBE=${LOCAL_PROBE:-}
EXTERNAL_PROBE=${EXTERNAL_PROBE:-example.com}

sanitize_val() {
  printf '%s' "$1" | tr '\r\n\t' '   ' | tr -cd 'A-Za-z0-9._:/ -'
}

read_dns_plan() (
  common_lib=${MOSDNS_LIB:-${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}/common.sh}
  if [ -r "$common_lib" ]; then
    # The installed library is checked separately and can come from an older kit.
    # shellcheck source=/dev/null
    . "$common_lib"
  fi
  if [ -z "$LOCAL_PROBE" ] && command -v mosdns_listener_verification_plan >/dev/null 2>&1; then
    mosdns_listener_verification_plan "$MOSDNS_DIR/config.yaml"
    exit $?
  fi
  if command -v mosdns_dns_endpoints >/dev/null 2>&1; then
    mosdns_dns_endpoints "$MOSDNS_DIR/config.yaml"
    exit $?
  fi

  # Совместимость с гостями, обновлёнными из старого архива.
  work=$(mktemp -d) || exit 1
  trap 'rm -rf -- "$work"' EXIT
  "$MOSDNS_BIN" config conv -i "$MOSDNS_DIR/config.yaml" -o "$work/config.json" >/dev/null || exit 1
  python3 -B - "$work/config.json" <<'PY'
import json
import re
import sys

sys.stdout.reconfigure(newline="\n")
with open(sys.argv[1], encoding="utf-8") as stream:
    config = json.load(stream)

for plugin in config.get("plugins", []):
    kind = plugin.get("type")
    if kind not in ("udp_server", "tcp_server"):
        continue
    listen = plugin.get("args", {}).get("listen")
    if not isinstance(listen, str):
        sys.exit(1)
    host, separator, port = listen.rpartition(":")
    if not separator or not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) <= 65535:
        sys.exit(1)
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    if host in ("", "0.0.0.0"):
        host = "127.0.0.1"
    elif host == "::":
        host = "::1"
    if not re.fullmatch(r"[A-Za-z0-9._%:-]+", host):
        sys.exit(1)
    print(kind.split("_", 1)[0], host, int(port))
PY
)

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

probe_dig() {
  qname=$1
  seconds=$2
  shift 2
  code=0
  reply=$(dig -r "+time=$seconds" +tries=1 -p "$port" "@$host" "$qname" A "$@" 2>&1) || code=$?
  status=UNKNOWN
  if [ "$code" -eq 0 ]; then
    status=$(printf '%s\n' "$reply" | sed -n 's/^;; .*status: \([A-Z][A-Z0-9]*\).*/\1/p' | head -n 1)
    status=${status:-UNKNOWN}
    if [ "$protocol" = udp ] && printf '%s\n' "$reply" | grep -Eq '^;; flags:([^;]*[[:blank:]])tc([[:blank:];])'; then
      status=TRUNCATED
    fi
  elif printf '%s\n' "$reply" | grep -Eiq 'timed out|no servers could be reached'; then
    status=TIMEOUT
  fi
}

parse_dig_answers() {
  printf '%s\n' "$1" | awk -v owner="${2:-}" '
    /^;; ANSWER SECTION:/ { show = 1; next }
    show && /^;;/ { exit }
    show && (owner == "" || tolower($1) == owner) && $3 == "IN" && $4 == "A" &&
      $5 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $5 }
  '
}

probe_transport() (
  protocol=$1
  prefix=dns_
  suffix=
  if [ "$protocol" = tcp ]; then
    prefix=dns_tcp_
    suffix=_tcp
    set -- +tcp
  else
    set -- +notcp +ignore
  fi
  local_status=UNKNOWN
  local_answer=
  local_name=${LOCAL_PROBE:-probe.home.arpa}
  local_expected=
  ext_status=UNKNOWN
  ext_answer=
  ext_checked=0
  probe_host=
  while read -r kind host port policy expected_a; do
    [ "$kind" = "$protocol" ] || continue
    probe_host=$host
    if [ "$protocol" = udp ]; then port=${udp_override:-$port}; fi
    local_name=${LOCAL_PROBE:-probe.home.arpa}
    local_expected=$expected_a
    if [ -n "$local_expected" ]; then local_name=dns.home.arpa; fi
    probe_dig "$local_name" 5 "$@"
    local_status=$status
    local_answer=
    if [ -n "$local_expected" ] && [ "$local_status" = NOERROR ]; then
      local_answer=$(parse_dig_answers "$reply" dns.home.arpa. | LC_ALL=C sort -u | paste -sd ',' -)
    fi
    if [ "$policy" != other ]; then
      ext_checked=1
      probe_dig "$EXTERNAL_PROBE" 10 "$@"
      ext_status=$status
      ext_answer=
      if [ "$ext_status" = NOERROR ]; then ext_answer=$(parse_dig_answers "$reply" | head -n 1); fi
    elif [ "$ext_checked" -eq 0 ]; then
      ext_status=SKIPPED
    fi
    if [ -n "$local_expected" ]; then
      [ "$local_status" = NOERROR ] && [ "$local_answer" = "$local_expected" ] || break
    else
      case "$local_status" in NOERROR|NXDOMAIN) ;; *) break ;; esac
    fi
    [ "$policy" = other ] || { [ "$ext_status" = NOERROR ] && [ -n "$ext_answer" ]; } || break
  done <<EOF
$dns_plan
EOF
  printf 'probe%s_host=%s\n' "$suffix" "$(sanitize_val "$probe_host")"
  printf '%slocal_name=%s\n' "$prefix" "$(sanitize_val "$local_name")"
  printf '%slocal_expected=%s\n' "$prefix" "$local_expected"
  printf '%slocal_status=%s\n' "$prefix" "$local_status"
  printf '%slocal_answer=%s\n' "$prefix" "$local_answer"
  printf '%sexternal_status=%s\n' "$prefix" "$ext_status"
  printf '%sexternal_answer=%s\n' "$prefix" "$ext_answer"
)

dns_plan=
udp_override=
if command -v dig >/dev/null 2>&1 && [ -x "$MOSDNS_BIN" ]; then
  dns_plan=$(read_dns_plan 2>/dev/null) || dns_plan=
  if [ -n "${CHECK_PORT:-}" ] && [ "$(printf '%s\n' "$dns_plan" | awk '$1 == "udp" {n++} END {print n}')" = 1 ]; then
    udp_override=$CHECK_PORT
  fi
fi
probe_transport udp
probe_transport tcp
exit 0
