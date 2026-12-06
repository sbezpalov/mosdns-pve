#!/bin/bash
# Скрипт метрик Zabbix: loopback, фикстура /metrics, LLD, отказ от чужого URL и редиректа.
# Плюс необязательная вставка агента в user-data (по умолчанию её нет).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$ROOT/zabbix/libexec/mosdns-metrics.sh
FIXTURE=$ROOT/tests/fixtures/mosdns-v5.3.4.prom
WORK=$(mktemp -d)
PIDS=()

fail() { printf '%s\n' "$*" >&2; exit 1; }

cleanup() {
  local pid
  for pid in "${PIDS[@]}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf -- "$WORK"
}
trap cleanup EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"

[ -f "$SCRIPT" ] || fail "нет $SCRIPT"
grep -Fq 'http://127.0.0.1:9099/metrics' "$SCRIPT" || fail "скрипт должен звать loopback :9099"
grep -Eq -- '(^|[[:space:]])-L([[:space:]]|$)|--location' "$SCRIPT" && fail "curl не должен следовать редиректам"

KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
printf '%s comment\n' "$KEY" > "$WORK/key.pub"

out=$(MOSDNS_METRICS_URL='http://192.0.2.1:9099/metrics' "$SCRIPT" up)
[ "$out" = 0 ] || fail "чужой URL для up должен дать 0, получено: $out"
if MOSDNS_METRICS_URL='http://192.0.2.1:9099/metrics' "$SCRIPT" metrics >/dev/null; then
  fail "metrics принял не-loopback"
fi
out=$(MOSDNS_METRICS_URL='http://127.0.0.1:9099/plugins/cache_main/flush' "$SCRIPT" up)
[ "$out" = 0 ] || fail "путь не /metrics должен дать 0"
if MOSDNS_METRICS_URL='http://user:pass@127.0.0.1:9099/metrics' "$SCRIPT" lld >/dev/null; then
  fail "userinfo в URL должен быть отвергнут"
fi
out=$(MOSDNS_METRICS_URL='http://127.0.0.1:9/metrics' "$SCRIPT" up)
[ "$out" = 0 ] || fail "connection refused должен дать 0, получено: $out"
if MOSDNS_METRICS_URL='http://127.0.0.1:9/metrics' "$SCRIPT" lld >/dev/null 2>&1; then
  fail "lld при недоступном API должен завершаться ошибкой"
fi
out=$(MOSDNS_METRICS_URL='http://127.0.0.1:999999999999/metrics' "$SCRIPT" up)
[ "$out" = 0 ] || fail "сверхдлинный порт должен отвергаться, получено: $out"

# Фикстура на loopback.
python3 - <<'PY' "$FIXTURE" "$WORK/port" &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

body = open(sys.argv[1], "rb").read()

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        return

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[2], "w", encoding="ascii") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
PIDS+=($!)

# Редирект на другой loopback, который отдаёт маркер followed.
python3 - <<'PY' "$WORK/marker_port" "$WORK/redir_port" &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

marker = b'mosdns_cache_hit_total{tag="followed"} 1\n'

class Marker(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(marker)))
        self.end_headers()
        self.wfile.write(marker)

    def log_message(self, fmt, *args):
        return

class Redir(BaseHTTPRequestHandler):
    target = ""

    def do_GET(self):
        self.send_response(302)
        self.send_header("Location", self.target)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, fmt, *args):
        return

marker_srv = ThreadingHTTPServer(("127.0.0.1", 0), Marker)
with open(sys.argv[1], "w", encoding="ascii") as fh:
    fh.write(str(marker_srv.server_address[1]))
Redir.target = f"http://127.0.0.1:{marker_srv.server_address[1]}/metrics"
redir = ThreadingHTTPServer(("127.0.0.1", 0), Redir)
with open(sys.argv[2], "w", encoding="ascii") as fh:
    fh.write(str(redir.server_address[1]))
Thread(target=marker_srv.serve_forever, daemon=True).start()
redir.serve_forever()
PY
PIDS+=($!)

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$WORK/port" ] && [ -s "$WORK/redir_port" ] && break
  sleep 0.05
done
[ -s "$WORK/port" ] || fail "мок /metrics не поднялся"
[ -s "$WORK/redir_port" ] || fail "мок редиректа не поднялся"
port=$(cat "$WORK/port")
base="http://127.0.0.1:${port}/metrics"

got=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" metrics)
printf '%s\n' "$got" > "$WORK/got.prom"
cmp -s "$FIXTURE" "$WORK/got.prom" || fail "metrics вернул не тело фикстуры"

out=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" up)
[ "$out" = 1 ] || fail "up на фикстуре должен быть 1, получено: $out"
out=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" health)
[ "$out" = 1 ] || fail "health должен совпадать с up"

lld=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" lld)
python3 - "$lld" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
pairs = [(row["{#TAG}"], row["{#UPSTREAM}"]) for row in data["data"]]
expect = [
    ("forward_doh", "cloudflare_doh"),
    ("forward_doh", "quad9_doh"),
    ("forward_dot", "cloudflare_dot"),
    ("forward_local", "local_1"),
    ("forward_local", "local_2"),
]
if pairs != expect:
    raise SystemExit(f"LLD {pairs!r} != {expect!r}")
PY

rport=$(cat "$WORK/redir_port")
out=$(MOSDNS_METRICS_URL="http://127.0.0.1:${rport}/metrics" "$SCRIPT" up)
[ "$out" = 0 ] || fail "редирект не должен считаться живым API, получено: $out"
if MOSDNS_METRICS_URL="http://127.0.0.1:${rport}/metrics" "$SCRIPT" metrics >"$WORK/redir-body" 2>"$WORK/redir-err"; then
  grep -q 'tag="followed"' "$WORK/redir-body" && fail "скрипт последовал редиректу"
  fail "metrics принял ответ редиректа"
fi

mkdir -p "$WORK/nocurl"
for cmd in sed grep sort mktemp cat rm; do
  ln -s "$(command -v "$cmd")" "$WORK/nocurl/$cmd"
done
if command -v wget >/dev/null 2>&1 && wget --help 2>&1 | grep -q max-redirect; then
  ln -s "$(command -v wget)" "$WORK/nocurl/wget"
  out=$(PATH="$WORK/nocurl" MOSDNS_METRICS_URL="$base" "$SCRIPT" up)
  [ "$out" = 1 ] || fail "wget без curl должен прочитать фикстуру, получено: $out"
  rm -f "$WORK/nocurl/wget"
fi

mkdir -p "$WORK/bb"
cat > "$WORK/bb/wget" <<'SH'
#!/bin/sh
if [ "$1" = "--help" ]; then
  printf '%s\n' 'BusyBox wget'
  exit 0
fi
printf '%s\n' 'wget-called' >&2
exit 1
SH
chmod +x "$WORK/bb/wget"
out=$(PATH="$WORK/bb:$WORK/nocurl" MOSDNS_METRICS_URL="$base" "$SCRIPT" up 2>"$WORK/bb.err")
[ "$out" = 0 ] || fail "BusyBox wget не должен давать up=1, получено: $out"
grep -Fq 'нужен curl' "$WORK/bb.err" || fail "нет сообщения про BusyBox wget"
grep -Fq 'wget-called' "$WORK/bb.err" && fail "BusyBox wget был вызван для загрузки"

printf '# нет параметров агента\n' > "$WORK/params"
default=$("$ROOT/lib/render-user-data.sh" --params "$WORK/params" --ssh-key-file "$WORK/key.pub")
printf '%s\n' "$default" | grep -Fq 'zabbix' && fail "user-data по умолчанию не должен содержать zabbix"
printf '%s\nINSTALL_ZABBIX_AGENT=yes\n' '# agent' > "$WORK/params-on"
enabled=$("$ROOT/lib/render-user-data.sh" --params "$WORK/params-on" --ssh-key-file "$WORK/key.pub")
printf '%s\n' "$enabled" > "$WORK/user-data.yaml"
grep -Fq '/usr/local/sbin/mosdns-zabbix-install' "$WORK/user-data.yaml" || fail "в user-data нет установки агента"
decode_path() {
  awk -v file="$1" '$1 == "-" && $2 == "path:" { found = ($3 == file) }
    found && $1 == "content:" { print $2; exit }' "$WORK/user-data.yaml" | tr -d "'" | base64 -d
}
decode_path /etc/zabbix/zabbix_agent2.d/mosdns.conf > "$WORK/agent.conf"
grep -Fq 'UserParameter=mosdns.metrics' "$WORK/agent.conf" || fail "в user-data нет UserParameter"
grep -Eq '^[[:space:]]*TLSPSK' "$WORK/agent.conf" && fail "PSK не должен быть включён в поставке"
grep -Fq 'BEGIN ' "$WORK/user-data.yaml" && fail "в user-data попал ключ"

bash -c '
  set -euo pipefail
  export PVE_KIT_ROOT=$1 SSH_PUBKEY_FILE=$2 PARAMS_FILE=$3 INSTALL_ZABBIX_AGENT=yes
  # shellcheck disable=SC1091
  source "$PVE_KIT_ROOT/lib/host-common.sh"
  load_params
  [ "$INSTALL_ZABBIX_AGENT" = yes ]
  render_vm_user_data "$4"
' bash "$ROOT" "$WORK/key.pub" "$WORK/params" "$WORK/via-host.yaml"
grep -Fq 'mosdns-zabbix-install' "$WORK/via-host.yaml" || fail "render_vm_user_data не пробросил INSTALL_ZABBIX_AGENT"

printf '%s\n' "ok zabbix metrics"
