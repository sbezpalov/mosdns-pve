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

# Фикстура на loopback. Тело можно менять между запросами.
cp "$FIXTURE" "$WORK/metrics.prom"
python3 - <<'PY' "$WORK/metrics.prom" "$WORK/port" &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        body = Path(sys.argv[1]).read_bytes()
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

for invalid_row in \
  'mosdns_status temporarily unavailable' \
  'mosdns_forward_query_total{tag="forward_local",upstream="local_1"}' \
  'mosdns_forward_query_total{tag="forward_local",upstream="local_1" 1'; do
  printf '%s\n' '# TYPE mosdns_cache_hit_total counter' 'go_goroutines 12' "$invalid_row" > "$WORK/metrics.prom"
  out=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" up)
  [ "$out" = 0 ] || fail "up принял некорректный ряд: $invalid_row"
  for cmd in metrics lld; do
    if MOSDNS_METRICS_URL="$base" "$SCRIPT" "$cmd" > "$WORK/invalid.out" 2>/dev/null; then
      fail "$cmd принял некорректный ряд: $invalid_row"
    fi
    [ ! -s "$WORK/invalid.out" ] || fail "$cmd вернул данные для некорректного ряда"
  done
done

printf '%s\n' 'mosdns_custom_gauge{tag="with } and \"quote\""} -1.2e+03 1700000000000' > "$WORK/metrics.prom"
printf '%s\n' 'mosdns_forward_query_total{tag="forward_local",upstream="local_1"} pending' >> "$WORK/metrics.prom"
out=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" up)
[ "$out" = 1 ] || fail "up отклонил ряд с меткой, числом в экспоненциальной форме и временем"
lld=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" lld)
[ "$lld" = '{"data":[]}' ] || fail "LLD без корректных метрик upstream должен быть пуст"
printf '  mosdns_forward_query_total{ upstream = "local_1",\ttag = "forward_local" } 1\n' > "$WORK/metrics.prom"
printf '%s\n' 'mosdns_forward_query_total{tag="bad tag",upstream="local_2"} 1' >> "$WORK/metrics.prom"
lld=$(MOSDNS_METRICS_URL="$base" "$SCRIPT" lld)
[ "$lld" = '{"data":[{"{#TAG}":"forward_local","{#UPSTREAM}":"local_1"}]}' ] ||
  fail "LLD неверно обработал пробелы между метками или внутри значения: $lld"
cp "$FIXTURE" "$WORK/metrics.prom"

rport=$(cat "$WORK/redir_port")
if command -v curl >/dev/null 2>&1; then
  mkdir "$WORK/curl-home"
  printf 'location\n' > "$WORK/curl-home/.curlrc"
  cp "$WORK/curl-home/.curlrc" "$WORK/curl-home/_curlrc"
  curl_home=$(python3 -c 'import os,sys; sys.stdout.write(os.path.abspath(sys.argv[1]))' "$WORK/curl-home")
  out=$(CURL_HOME="$curl_home" MOSDNS_METRICS_URL="http://127.0.0.1:${rport}/metrics" "$SCRIPT" up)
  [ "$out" = 0 ] || fail "настройки curl включили переход по редиректу"

  # Проверка установщика и Docker использует тот же endpoint. В копии
  # меняем только порт, проверку /proc/net подменяем для локальных фикстур.
  check_guest_metrics() {
    sed "s/127[.]0[.]0[.]1:9099/127.0.0.1:$1/g" "$ROOT/installer/remote/api-check.sh" > "$WORK/guest-api.sh"
    # shellcheck disable=SC2016
    CURL_HOME="$curl_home" sh -c '. "$1"; mosdns_api_listeners() { return 0; }; mosdns_api_ok' _ "$WORK/guest-api.sh"
  }
  check_guest_metrics "$port" || fail "проверка API гостя отклонила метрики"
  if check_guest_metrics "$rport"; then fail "проверка API гостя приняла редирект из-за .curlrc"; fi
fi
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

unset INSTALL_ZABBIX_AGENT MOSDNS_VERSION
printf '# нет параметров агента\n' > "$WORK/params"
default=$("$ROOT/lib/render-user-data.sh" --params "$WORK/params" --ssh-key-file "$WORK/key.pub")
printf '%s\n' "$default" | grep -Fq 'zabbix' && fail "user-data по умолчанию не должен содержать zabbix"
printf 'INSTALL_ZABBIX_AGENT=yes\nMOSDNS_VERSION=v5.3.4\n' > "$WORK/params-on"
enabled=$("$ROOT/lib/render-user-data.sh" --params "$WORK/params-on" --ssh-key-file "$WORK/key.pub")
printf '%s\n' "$enabled" > "$WORK/user-data.yaml"
runcmd=$(sed -n '/^runcmd:$/,/^$/p' "$WORK/user-data.yaml")
expected_runcmd=$(cat <<'YAML'
runcmd:
  - set -e
  - [ /usr/local/sbin/mosdns-firstboot, "v5.3.4" ]
  - [ /usr/local/sbin/mosdns-zabbix-install ]
YAML
)
[ "$runcmd" = "$expected_runcmd" ] || fail "runcmd должен завершаться при сбое первого запуска mosdns до установки агента"
decode_path() {
  awk -v file="$1" '$1 == "-" && $2 == "path:" { found = ($3 == file) }
    found && $1 == "content:" { print $2; exit }' "$WORK/user-data.yaml" | tr -d "'" | base64 -d
}
decode_path /etc/zabbix/zabbix_agent2.d/mosdns.conf > "$WORK/agent.conf"
grep -Fq 'UserParameter=mosdns.metrics' "$WORK/agent.conf" || fail "в user-data нет UserParameter"
grep -Fq 'UserParameter=mosdns.lists,/usr/local/libexec/mosdns-metrics.sh lists' "$WORK/agent.conf" || fail "в user-data нет UserParameter mosdns.lists"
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

# --- Команда lists: размеры, свежесть, TI-фиды и безопасность conf ----------
lists_etc=$WORK/lists-etc
mkdir -p "$lists_etc/lists/.threat-cache"
now_epoch=1700000000
cat > "$lists_etc/lists/ru-domains.txt" <<'TXT'
# comment
yandex.ru

vk.com
TXT
cat > "$lists_etc/lists/ads-domains.txt" <<'TXT'
doubleclick.net
TXT
cat > "$lists_etc/lists/geoip-ru.txt" <<'TXT'
5.255.255.0/24
77.88.0.0/18
TXT
printf '# stub\n' > "$lists_etc/lists/threat-domains.txt"
printf '# stub\n' > "$lists_etc/lists/threat-ips.txt"
cat > "$lists_etc/update-lists.conf" <<'CONF'
#THREAT_DOMAIN_URLS="https://hub.mscs.ru/feeds/domain-blocklist"
#THREAT_IP_URLS="https://hub.mscs.ru/feeds/ip-blocklist"
CONF
touch -d "@$((now_epoch - 3600))" "$lists_etc/lists/ru-domains.txt"
touch -d "@$((now_epoch - 1200))" "$lists_etc/lists/ads-domains.txt"
touch -d "@$((now_epoch - 7200))" "$lists_etc/lists/geoip-ru.txt"

lists_json=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists)
python3 - "$lists_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["ru_domains"] == {"present": 1, "enabled": 1, "rules": 2, "age_sec": 3600}, d["ru_domains"]
assert d["ads_domains"] == {"present": 1, "enabled": 1, "rules": 1, "age_sec": 1200}, d["ads_domains"]
assert d["geoip_ru"] == {"present": 1, "enabled": 1, "rules": 2, "age_sec": 7200}, d["geoip_ru"]
assert d["threat_domains"]["enabled"] == 0 and d["threat_domains"]["rules"] == 0, d["threat_domains"]
assert d["threat_ips"]["enabled"] == 0 and d["threat_ips"]["rules"] == 0, d["threat_ips"]
PY

ads_etc="$lists_etc/ads-test"
mkdir -p "$ads_etc/lists"
printf 'ADS_FILTER=off\n' > "$ads_etc/update-lists.conf"
for state in missing empty disabled; do
  case "$state" in
    empty) : > "$ads_etc/lists/ads-domains.txt" ;;
    disabled) printf '# ADS_FILTER=off\n' > "$ads_etc/lists/ads-domains.txt" ;;
  esac
  ads_json=$(MOSDNS_DIR="$ads_etc" "$SCRIPT" lists)
  python3 - "$ads_json" "$state" <<'PY'
import json, sys
ads = json.loads(sys.argv[1])["lists"]["ads_domains"]
assert ads["rules"] == 0 and ads["enabled"] == int(sys.argv[2] != "disabled"), ads
PY
done

# Включён только THREAT_DOMAIN_URLS, а возраст должен браться из .threat-cache
cat > "$lists_etc/update-lists.conf" <<'CONF'
THREAT_DOMAIN_URLS="https://hub.mscs.ru/feeds/domain-blocklist"
THREAT_IP_URLS=""
CONF
printf 'evil.example\nbad.example\nphish.example\n' > "$lists_etc/lists/threat-domains.txt"
cp "$lists_etc/lists/threat-domains.txt" "$lists_etc/lists/.threat-cache/threat-domains.txt"
touch -d "@$((now_epoch - 10))" "$lists_etc/lists/threat-domains.txt"
touch -d "@$((now_epoch - 90000))" "$lists_etc/lists/.threat-cache/threat-domains.txt"

lists_ti=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists)
python3 - "$lists_ti" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["threat_domains"] == {"present": 1, "enabled": 1, "rules": 3, "age_sec": 90000}, d["threat_domains"]
assert d["threat_ips"]["enabled"] == 0, d["threat_ips"]
PY

# После записи отметок Zabbix получает возраст без чтения содержимого кэша.
mv "$lists_etc/lists/.threat-cache" "$lists_etc/lists/private-cache"
touch -d "@$((now_epoch - 300000))" "$lists_etc/lists/.last-update.threat-domains"
touch -d "@$((now_epoch - 200000))" "$lists_etc/lists/.last-update.threat-ips"
printf '%s\n' 'THREAT_IP_URLS="https://fixture.invalid/ips"' >> "$lists_etc/update-lists.conf"
printf '1.1.1.1/32\n' > "$lists_etc/lists/threat-ips.txt"
lists_ti=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists)
python3 - "$lists_ti" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["threat_domains"] == {"present": 1, "enabled": 1, "rules": 3, "age_sec": 300000}, d["threat_domains"]
assert d["threat_ips"] == {"present": 1, "enabled": 1, "rules": 1, "age_sec": 200000}, d["threat_ips"]
PY

# При сдвиге часов отметка из будущего не означает только что обновлённый список.
lists_clock=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$((now_epoch - 300000))" "$SCRIPT" lists)
python3 - "$lists_clock" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["threat_domains"]["age_sec"] == 0, d
assert d["threat_ips"]["age_sec"] is None, d
assert d["ru_domains"]["age_sec"] is None, d
PY

# Флаги обновлятора учитывают вычисленную конфигурацию даже без доступа к ней.
cat > "$lists_etc/update-lists.conf" <<'CONF'
THREAT_DOMAIN_URLS="https://fixture.invalid/domains"
THREAT_IP_URLS=""
CONF
printf '%s\n' '0 1' > "$lists_etc/lists/.threat-enabled"
lists_ti=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists)
python3 - "$lists_ti" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["threat_domains"]["enabled"] == 0, d["threat_domains"]
assert d["threat_ips"]["enabled"] == 1, d["threat_ips"]
PY
printf '%s\n' 'broken' > "$lists_etc/lists/.threat-enabled"
lists_ti=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists)
python3 - "$lists_ti" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["threat_domains"]["enabled"] == 1, d["threat_domains"]
assert d["threat_ips"]["enabled"] == 0, d["threat_ips"]
PY
rm "$lists_etc/lists/.threat-enabled"
mkdir "$lists_etc/lists/.threat-enabled"
lists_directory=$(MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists 2>"$WORK/lists.err")
[ "$lists_directory" = "$lists_ti" ] || fail "каталог вместо флагов не должен менять метрики"
[ ! -s "$WORK/lists.err" ] || fail "каталог вместо флагов не должен попадать в вывод агента"

# Отсутствующие файлы дают present=0 и не ломают JSON; conf не исполняется как shell
lists_empty=$WORK/lists-empty
mkdir -p "$lists_empty"
# shellcheck disable=SC2016  # литерал $(touch ...) — намеренная инъекция для проверки, что conf разбирается awk, а не исполняется
printf 'THREAT_DOMAIN_URLS=$(touch %s/pwned)\n' "$WORK" > "$lists_empty/update-lists.conf"
lists_missing=$(MOSDNS_DIR="$lists_empty" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists)
[ ! -e "$WORK/pwned" ] || fail "update-lists.conf был выполнен вместо разбора awk"
python3 - "$lists_missing" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["ru_domains"] == {"present": 0, "enabled": 1, "rules": 0, "age_sec": 0}, d["ru_domains"]
assert d["threat_domains"] == {"present": 0, "enabled": 1, "rules": 0, "age_sec": 0}, d["threat_domains"]
assert d["threat_ips"] == {"present": 0, "enabled": 0, "rules": 0, "age_sec": 0}, d["threat_ips"]
PY

# При отсутствии опубликованных флагов не читаем каталог или FIFO как конфигурацию.
mkdir "$WORK/invalid-conf" "$WORK/invalid-conf/update-lists.conf"
check_invalid_conf() {
  local result
  result=$(MOSDNS_DIR="$WORK/invalid-conf" "$@" "$SCRIPT" lists)
  python3 - "$result" <<'PY'
import json, sys
lists = json.loads(sys.argv[1])["lists"]
for name in ("threat_domains", "threat_ips"):
    assert lists[name]["enabled"] == 0, lists[name]
PY
}
check_invalid_conf
if command -v timeout >/dev/null && command -v mkfifo >/dev/null; then
  rmdir "$WORK/invalid-conf/update-lists.conf"
  mkfifo "$WORK/invalid-conf/update-lists.conf"
  check_invalid_conf timeout 10
fi

# Fallback на BSD stat -f %m и отказ от ложного age_sec=0 при недоступном mtime
mkdir -p "$WORK/stat-bsd" "$WORK/stat-fail"
cat > "$WORK/stat-bsd/stat" <<'SH'
#!/bin/sh
if [ "${1:-}" = "-f" ] && [ "${2:-}" = "%m" ]; then
  exec python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$3"
fi
exit 1
SH
cat > "$WORK/stat-fail/stat" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$WORK/stat-bsd/stat" "$WORK/stat-fail/stat"

lists_bsd=$(PATH="$WORK/stat-bsd:$PATH" MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists 2>"$WORK/bsd.err")
[ ! -s "$WORK/bsd.err" ] || fail "stat -f %m не должен писать в stderr: $(cat "$WORK/bsd.err")"
python3 - "$lists_bsd" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
assert d["ru_domains"]["age_sec"] == 3600, d["ru_domains"]
assert d["threat_domains"]["age_sec"] == 300000, d["threat_domains"]
PY

lists_nomtime=$(PATH="$WORK/stat-fail:$PATH" MOSDNS_DIR="$lists_etc" MOSDNS_NOW="$now_epoch" "$SCRIPT" lists 2>"$WORK/nomtime.err")
[ ! -s "$WORK/nomtime.err" ] || fail "ошибка stat не должна попадать в stderr (ломает JSON для Zabbix): $(cat "$WORK/nomtime.err")"
python3 - "$lists_nomtime" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["lists"]
for key in ("ru_domains", "ads_domains", "geoip_ru", "threat_domains", "threat_ips"):
    assert d[key]["present"] == 1, (key, d[key])
    assert d[key]["age_sec"] is None, (key, d[key])
PY

# --- Команда mcp: статус бинарника, автозапуска и срок TLS-сертификата --------
mcp_none=$(MOSDNS_MCP_BIN="$WORK/no-mcp" MOSDNS_MCP_RUNLEVEL="$WORK/no-runlevel" \
  MOSDNS_MCP_CERT="$WORK/no-cert.pem" "$SCRIPT" mcp)
python3 - "$mcp_none" <<'PY'
import json, sys
assert json.loads(sys.argv[1]) == {
    "mcp": {"installed": 0, "enabled": 0, "tls_enabled": 0, "cert_days_left": None}
}, sys.argv[1]
PY

mcp_dirs=$(MOSDNS_MCP_BIN="$WORK" MOSDNS_MCP_RUNLEVEL="$WORK" \
  MOSDNS_MCP_CERT="$WORK/no-cert.pem" "$SCRIPT" mcp)
[ "$mcp_dirs" = "$mcp_none" ] || fail "каталоги приняты за бинарник и автозапуск MCP"

mcp_bin=$WORK/mcp-bin
mcp_run=$WORK/mcp-runlevel
mcp_cert=$WORK/mcp-cert.pem
mcp_key=$WORK/mcp-key.pem
printf '#!/bin/sh\nexit 0\n' > "$mcp_bin"
chmod +x "$mcp_bin"
: > "$mcp_run"
if command -v openssl >/dev/null 2>&1; then
  sh "$ROOT/mcp/scripts/gen-self-signed-cert.sh" "$mcp_cert" "$mcp_key" mosdns.home.arpa 10.10.10.53 >/dev/null 2>&1
  mcp_tls=$(MOSDNS_MCP_BIN="$mcp_bin" MOSDNS_MCP_RUNLEVEL="$mcp_run" \
    MOSDNS_MCP_CERT="$mcp_cert" MOSDNS_NOW="$now_epoch" "$SCRIPT" mcp)
  python3 - "$mcp_tls" <<'PY'
import json, sys
d = json.loads(sys.argv[1])["mcp"]
assert d["installed"] == 1 and d["enabled"] == 1 and d["tls_enabled"] == 1, d
assert isinstance(d["cert_days_left"], int) and d["cert_days_left"] > 800, d
PY
fi

# --- Zero-touch Zabbix в user-data -------------------------------------------
(
  export INSTALL_ZABBIX_AGENT=yes MOSDNS_VERSION=v5.3.4
  export ZABBIX_SERVER=10.10.10.20 ZABBIX_SERVER_ACTIVE=10.10.10.21:10051 ZABBIX_HOSTNAME=mosdns-1
  zt_yaml=$("$ROOT/lib/render-user-data.sh" --params "$WORK/params" --ssh-key-file "$WORK/key.pub")
  printf '%s\n' "$zt_yaml" > "$WORK/zt-user-data.yaml"
)
awk '$1 == "-" && $2 == "path:" { found = ($3 == "/etc/zabbix/zabbix_agent2.d/mosdns.conf") }
  found && $1 == "content:" { print $2; exit }' "$WORK/zt-user-data.yaml" | tr -d "'" | base64 -d > "$WORK/zt-agent.conf"
grep -Fxq 'Server=10.10.10.20' "$WORK/zt-agent.conf" || fail "не подставлен ZABBIX_SERVER"
grep -Fxq 'ServerActive=10.10.10.21:10051' "$WORK/zt-agent.conf" || fail "не подставлен ZABBIX_SERVER_ACTIVE"
grep -Fxq 'Hostname=mosdns-1' "$WORK/zt-agent.conf" || fail "не подставлен ZABBIX_HOSTNAME"
grep -Fq 'UserParameter=mosdns.mcp,/usr/local/libexec/mosdns-metrics.sh mcp' "$WORK/zt-agent.conf" \
  || fail "в user-data нет UserParameter mosdns.mcp"

if ZABBIX_SERVER='0.0.0.0/0' "$ROOT/lib/render-user-data.sh" --params "$WORK/params" --ssh-key-file "$WORK/key.pub" >/dev/null 2>"$WORK/bad-zbx.err"; then
  fail "render-user-data принял небезопасный ZABBIX_SERVER=0.0.0.0/0"
fi

printf '%s\n' "ok zabbix metrics"
