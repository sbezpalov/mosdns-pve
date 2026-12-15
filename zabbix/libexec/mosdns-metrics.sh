#!/bin/sh
# Чтение Prometheus-метрик mosdns v5.3.4 только с loopback и состояния списков.
# Команды: up | metrics | lld | lists | mcp | socks5
# URL по умолчанию: http://127.0.0.1:9099/metrics
# MOSDNS_METRICS_URL допускается лишь для http://127.0.0.1 или http://[::1]
# и только с путём /metrics (для проверки на другом порту loopback).
# shellcheck shell=sh
set -eu

DEFAULT_URL=http://127.0.0.1:9099/metrics
TIMEOUT=5
URL=${MOSDNS_METRICS_URL:-$DEFAULT_URL}
MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_NOW=${MOSDNS_NOW:-}
MOSDNS_MCP_BIN=${MOSDNS_MCP_BIN:-/usr/local/bin/mosdns-mcp}
MOSDNS_MCP_RUNLEVEL=${MOSDNS_MCP_RUNLEVEL:-/etc/runlevels/default/mosdns-mcp}
MOSDNS_MCP_CERT=${MOSDNS_MCP_CERT:-/etc/mosdns-mcp/tls/cert.pem}
BODY=
PAIRS=

cleanup() {
  [ -z "${BODY:-}" ] || rm -f -- "$BODY"
  [ -z "${PAIRS:-}" ] || rm -f -- "$PAIRS"
}

on_signal() {
  cleanup
  exit 130
}

trap cleanup EXIT
trap on_signal INT TERM

usage() {
  printf '%s\n' 'usage: mosdns-metrics.sh up|metrics|lld|lists|mcp|socks5' >&2
  exit 2
}

# Разрешены только loopback и путь /metrics. Редиректы наружу не запрашиваем:
# curl их не следует, wget без отключения редиректов не используем.
valid_url() {
  rest=${1#http://}
  [ "$rest" != "$1" ] || return 1
  case $rest in
    *'?'*|*'#'*|*'@'*) return 1 ;;
  esac
  case $rest in
    \[::1\]:*)
      rest=${rest#'[::1]:'}
      ;;
    \[::1\]/metrics)
      rest=80/metrics
      ;;
    127.0.0.1:*)
      rest=${rest#127.0.0.1:}
      ;;
    127.0.0.1/metrics)
      rest=80/metrics
      ;;
    *)
      return 1
      ;;
  esac
  case $rest in
    */metrics) ;;
    *) return 1 ;;
  esac
  port=${rest%/metrics}
  case $port in
    ''|*[!0-9]*|0*) return 1 ;;
  esac
  [ "${#port}" -le 5 ] || return 1
  [ "$rest" = "$port/metrics" ] || return 1
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

fetch() {
  BODY=$(mktemp)
  if command -v curl >/dev/null 2>&1; then
    # -q должен быть первым аргументом, чтобы curl не читал .curlrc агента.
    code=$(curl -q -s --max-time "$TIMEOUT" --proto '=http' --noproxy '*' \
      -o "$BODY" -w '%{http_code}' -- "$URL" 2>/dev/null) || return 1
    [ "$code" = 200 ] || return 1
    [ -s "$BODY" ] || return 1
    return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    if wget --help 2>&1 | grep -q max-redirect; then
      # --max-redirect=0: код выхода ненулевой и на 3xx, и на 4xx/5xx.
      if wget -q -T "$TIMEOUT" -O "$BODY" --max-redirect=0 --no-proxy -- "$URL"; then
        [ -s "$BODY" ] || return 1
        return 0
      fi
      return 1
    fi
    printf '%s\n' 'mosdns-metrics: BusyBox wget следует редиректам, нужен curl' >&2
    return 1
  fi
  printf '%s\n' 'mosdns-metrics: нет curl и wget' >&2
  return 1
}

refuse_url() {
  printf '%s\n' 'mosdns-metrics: разрешён только http://127.0.0.1 или http://[::1] с путём /metrics' >&2
}

# Ряды текстового формата Prometheus 0.0.4, который отдаёт mosdns v5.3.4.
mosdns_samples() {
  label='[A-Za-z_][A-Za-z0-9_]*[[:blank:]]*=[[:blank:]]*"([^"\\]|\\["\\n])*"'
  labels="\{[[:blank:]]*($label([[:blank:]]*,[[:blank:]]*$label)*[[:blank:]]*,?[[:blank:]]*)?\}"
  value='([+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?|[+-]?Inf|NaN)'
  LC_ALL=C grep -E "$@" "^[[:blank:]]*mosdns_[A-Za-z0-9_:]+($labels)?[[:blank:]]+$value([[:blank:]]+[+-]?[0-9]+)?[[:space:]]*$" "$BODY"
}

cmd_up() {
  if ! valid_url "$URL"; then
    refuse_url
    printf '%s\n' 0
    return 0
  fi
  if fetch && mosdns_samples -q; then
    printf '%s\n' 1
  else
    printf '%s\n' 0
  fi
}

require_metrics() {
  if ! valid_url "$URL"; then
    refuse_url
    return 1
  fi
  if ! fetch; then
    printf '%s\n' 'mosdns-metrics: не удалось прочитать /metrics' >&2
    return 1
  fi
  if ! mosdns_samples -q; then
    printf '%s\n' 'mosdns-metrics: в ответе нет корректных рядов mosdns_' >&2
    return 1
  fi
}

cmd_metrics() {
  require_metrics || return 1
  cat "$BODY"
}

cmd_lld() {
  require_metrics || return 1
  PAIRS=$(mktemp)
  mosdns_samples | while read -r line || [ -n "$line" ]; do
    case $line in
      mosdns_forward_query_total\{*) ;;
      *) continue ;;
    esac
    tag=$(printf '%s\n' "$line" | sed -n 's/.*[{,][[:blank:]]*tag[[:blank:]]*=[[:blank:]]*"\([^"]*\)".*/\1/p')
    upstream=$(printf '%s\n' "$line" | sed -n 's/.*[{,][[:blank:]]*upstream[[:blank:]]*=[[:blank:]]*"\([^"]*\)".*/\1/p')
    if [ -z "$tag" ] || [ -z "$upstream" ]; then
      continue
    fi
    case $tag in *[!A-Za-z0-9_.-]*) continue ;; esac
    case $upstream in *[!A-Za-z0-9_.-]*) continue ;; esac
    printf '%s\t%s\n' "$tag" "$upstream"
  done | sort -u > "$PAIRS"
  first=1
  printf '%s' '{"data":['
  while IFS=$(printf '\t') read -r tag upstream || [ -n "${tag:-}" ]; do
    [ -n "${tag:-}" ] || continue
    if [ "$first" -eq 0 ]; then
      printf '%s' ','
    fi
    first=0
    printf '{"{#TAG}":"%s","{#UPSTREAM}":"%s"}' "$tag" "$upstream"
  done < "$PAIRS"
  printf '%s\n' ']}'
}

conf_url_enabled() {
  key=$1
  conf="$MOSDNS_DIR/update-lists.conf"
  if [ ! -f "$conf" ] || [ ! -r "$conf" ]; then
    printf '%s\n' 0
    return 0
  fi
  awk -v k="$key" '
    BEGIN { found = 0 }
    {
      sub(/\r$/, "")
      line = $0
      sub(/^[ \t]+/, "", line)
      if (line == "" || line ~ /^#/) next
      sub(/^export[ \t]+/, "", line)
      eq = index(line, "=")
      if (eq < 2) next
      name = substr(line, 1, eq - 1)
      sub(/[ \t]+$/, "", name)
      if (name != k) next
      val = substr(line, eq + 1)
      sub(/^[ \t]+/, "", val)
      if (val ~ /^"/) {
        sub(/^"/, "", val)
        q = index(val, "\"")
        if (q > 0) val = substr(val, 1, q - 1)
      } else if (val ~ /^\047/) {
        sub(/^\047/, "", val)
        q = index(val, "\047")
        if (q > 0) val = substr(val, 1, q - 1)
      } else {
        sub(/[ \t]*#.*$/, "", val)
      }
      gsub(/^[ \t]+|[ \t]+$/, "", val)
      found = (val != "" ? 1 : 0)
    }
    END { printf "%d\n", found }
  ' "$conf"
}

file_mtime() {
  m=$(stat -c %Y "$1" 2>/dev/null) || m=$(stat -f %m "$1" 2>/dev/null) || return 1
  case $m in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s' "$m"
}

emit_list_json() {
  json_key=$1
  file_base=$2
  enabled=$3
  now=$5

  path="$MOSDNS_DIR/lists/$file_base.txt"
  age_path="$MOSDNS_DIR/lists/$4"
  if [ ! -f "$age_path" ]; then
    age_path=$path
    if [ "$#" -eq 6 ] && [ -f "$MOSDNS_DIR/lists/$6" ]; then
      age_path="$MOSDNS_DIR/lists/$6"
    fi
  fi

  present=0
  rules=0
  age=0
  if [ -f "$path" ] && [ -r "$path" ]; then
    present=1
    rules=$(awk '!/^[[:space:]]*(#|$)/ { n++ } END { print n + 0 }' "$path")
    if [ "$file_base" = ads-domains ] && [ "$rules" -eq 0 ] &&
       printf '%s\n' '# ADS_FILTER=off' | cmp -s - "$path"; then
      enabled=0
    fi
    if mtime=$(file_mtime "$age_path") || { [ "$age_path" != "$path" ] && mtime=$(file_mtime "$path"); }; then
      age=$((now - mtime))
      [ "$age" -ge 0 ] || age=null
    else
      age=null
    fi
  fi

  printf '"%s":{"present":%s,"enabled":%s,"rules":%s,"age_sec":%s}' \
    "$json_key" "$present" "$enabled" "$rules" "$age"
}

cmd_lists() {
  now=$MOSDNS_NOW
  case $now in
    ''|*[!0-9]*) now=$(date +%s) ;;
  esac
  settings=
  settings_file="$MOSDNS_DIR/lists/.threat-enabled"
  if [ -f "$settings_file" ]; then
    IFS= read -r settings 2>/dev/null < "$settings_file" || settings=
  fi
  case "$settings" in
    '0 0'|'0 1'|'1 0'|'1 1')
      td_enabled=${settings% *}
      ti_enabled=${settings#* } ;;
    *)
      td_enabled=$(conf_url_enabled THREAT_DOMAIN_URLS)
      ti_enabled=$(conf_url_enabled THREAT_IP_URLS) ;;
  esac
  printf '{"lists":{'
  emit_list_json ru_domains ru-domains 1 .last-update "$now"
  printf ','
  emit_list_json ads_domains ads-domains 1 .last-update "$now"
  printf ','
  emit_list_json geoip_ru geoip-ru 1 .last-update "$now"
  printf ','
  emit_list_json threat_domains threat-domains "$td_enabled" .last-update.threat-domains "$now" .threat-cache/threat-domains.txt
  printf ','
  emit_list_json threat_ips threat-ips "$ti_enabled" .last-update.threat-ips "$now" .threat-cache/threat-ips.txt
  printf '}}\n'
}

cmd_mcp() {
  now=$MOSDNS_NOW
  case $now in
    ''|*[!0-9]*) now=$(date +%s) ;;
  esac
  installed=0
  enabled=0
  tls_enabled=0
  cert_days_left=null
  if [ -f "$MOSDNS_MCP_BIN" ] && [ -x "$MOSDNS_MCP_BIN" ]; then
    installed=1
  fi
  if [ -f "$MOSDNS_MCP_RUNLEVEL" ]; then
    enabled=1
  fi
  if [ -f "$MOSDNS_MCP_CERT" ] && [ -r "$MOSDNS_MCP_CERT" ]; then
    tls_enabled=1
    if command -v openssl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
      endline=$(openssl x509 -in "$MOSDNS_MCP_CERT" -noout -enddate 2>/dev/null || true)
      if [ -n "$endline" ]; then
        parsed_days=$(python3 -B - "$endline" "$now" 2>/dev/null <<'PY' || true
import datetime
import re
import sys

line = sys.argv[1].strip()
now = int(sys.argv[2])
m = re.match(r"^notAfter=([A-Z][a-z]{2})\s+(\d{1,2})\s+(\d{2}):(\d{2}):(\d{2})\s+(\d{4})\s+GMT$", line)
months = {"Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
          "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12}
if not m or m[1] not in months:
    raise SystemExit(1)
dt = datetime.datetime(
    int(m[6]), months[m[1]], int(m[2]),
    int(m[3]), int(m[4]), int(m[5]),
    tzinfo=datetime.timezone.utc,
)
print(int((dt.timestamp() - now) // 86400))
PY
)
        case "$parsed_days" in
          ''|*[!-0-9]*|-) ;;
          -*|[0-9]*)
            case "${parsed_days#-}" in
              ''|*[!0-9]*) ;;
              *) cert_days_left=$parsed_days ;;
            esac ;;
        esac
      fi
    fi
  fi
  printf '{"mcp":{"installed":%s,"enabled":%s,"tls_enabled":%s,"cert_days_left":%s}}\n' \
    "$installed" "$enabled" "$tls_enabled" "$cert_days_left"
}

cmd_socks5() {
  # Не передаём агенту адреса и текст ошибок. В sidecar нет конфигурации VM.
  conf_dir=$MOSDNS_DIR/conf.d
  # test -e также возвращает false, когда агент не может пройти в каталог.
  for parent in "$MOSDNS_DIR" "$conf_dir"; do
    if [ ! -e "$parent" ] && [ ! -h "$parent" ]; then
      echo 2
      return
    fi
    if [ ! -d "$parent" ] || [ ! -x "$parent" ]; then
      echo 3
      return
    fi
  done
  if [ ! -e "$conf_dir/dns-proxy.conf" ] && [ ! -h "$conf_dir/dns-proxy.conf" ]; then
    echo 2
    return
  fi
  python3 -I -B - "$MOSDNS_DIR" "$MOSDNS_LIB_DIR" "$MOSDNS_BIN" 2>/dev/null <<'PY' || echo 3
import ipaddress
import json
import runpy
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit


def targets(directory, binary):
    # Читаем те же числовые dial_addr, без резолвинга через проверяемый DNS.
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "forward.json"
        subprocess.run([binary, "config", "conv", "-i", directory / "conf.d/forward-foreign.yaml",
                        "-o", out], timeout=2, check=True, stdout=subprocess.DEVNULL)
        plugins = json.loads(out.read_bytes())["plugins"]
    groups = [p for p in plugins if p.get("tag") == "forward_doh"]
    if len(groups) != 1 or groups[0].get("type") != "forward":
        return
    for up in groups[0]["args"]["upstreams"]:
        try:
            url = urlsplit(up["addr"])
            if url.scheme != "https" or not url.hostname or url.netloc.endswith(":") or url.port == 0:
                continue
            port = url.port if url.port is not None else 443
            dial = up.get("dial_addr") or url.hostname
            try:
                ip = ipaddress.ip_address(dial)
            except ValueError:
                parsed = urlsplit("//" + dial)
                if parsed.username is not None or parsed.path or parsed.query or parsed.fragment or dial.endswith(":"):
                    continue
                ip = ipaddress.ip_address(parsed.hostname)
                if parsed.port is not None:
                    port = parsed.port
        except ValueError:
            continue
        if port == 0:
            continue
        yield bytes([1 if ip.version == 4 else 4]) + ip.packed + port.to_bytes(2, "big")


def connect(proxy, target, deadline):
    with socket.socket() as sock:
        def remaining():
            sock.settimeout(max(0.001, deadline - time.monotonic()))

        def read(size):
            data = b""
            while len(data) < size:
                remaining()
                part = sock.recv(size - len(data))
                if not part:
                    raise EOFError
                data += part
            return data

        remaining()
        sock.connect(proxy)
        sock.sendall(b"\x05\x01\x00")
        if read(2) != b"\x05\x00":
            return False
        sock.sendall(b"\x05\x01\x00" + target)
        reply = read(4)
        if reply[:3] != b"\x05\x00\x00":
            return False
        size = read(1)[0] if reply[3] == 3 else {1: 4, 4: 16}.get(reply[3])
        if not size:
            return False
        read(size + 2)
        return True


def probe(directory, lib, binary):
    settings = runpy.run_path(str(lib / "start-mosdns.py"))["proxy_settings"]
    policy = settings(directory / "conf.d/dns-proxy.conf")
    if policy is None:
        return 2
    host, port = policy[0].split(":")
    routes = list(dict.fromkeys(targets(directory, binary)))
    if not routes:
        return 3
    end = time.monotonic() + 4
    for i, route in enumerate(routes):
        now = time.monotonic()
        if now >= end:
            break
        try:
            if connect((host, int(port)), route, now + (end - now) / (len(routes) - i)):
                return 1
        except (OSError, EOFError):
            pass
    return 0


print(probe(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]))
PY
}

[ "$#" -eq 1 ] || usage
case $1 in
  up|health) cmd_up ;;
  metrics) cmd_metrics ;;
  lld) cmd_lld ;;
  lists) cmd_lists ;;
  mcp) cmd_mcp ;;
  socks5)
    MOSDNS_LIB_DIR=${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}
    MOSDNS_BIN=${MOSDNS_BIN:-/usr/local/bin/mosdns}
    cmd_socks5 ;;
  *) usage ;;
esac
