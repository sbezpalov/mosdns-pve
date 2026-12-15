#!/bin/bash
# Локальная проверка config.yaml и списков на обычном Linux-компьютере (без PVE и без root).
# mosdns запускается на 127.0.0.1:$PORT (непривилегированный порт), затем выполняются запросы dig.
#
# Использование:  tests/local-test.sh [путь/к/mosdns]
# Без аргумента бинарник скачивается с GitHub (последний релиз v5, сверка sha256 из API).
# Требуется: bash, curl, jq, python3 (для tests/dig-shim.py, если нет dig, нужен dnspython).
# Исходящий UDP/53 не нужен: «локальный резолвер» в тесте работает по DoH (tests/forward-local.test.yaml).
set -uo pipefail
unset MOSDNS_QUERY_LOG

ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 2
PORT=${PORT:-15353}
# Основной API использует PORT+1, пробный DNS и его API — PORT+10 и PORT+11.
if [[ ! $PORT =~ ^[1-9][0-9]{0,4}$ ]] || (( PORT > 65524 )); then
  printf 'PORT должен быть целым числом от 1 до 65524 без ведущих нулей\n' >&2
  exit 2
fi
API_PORT=$((PORT + 1))
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-local-test.XXXXXX") || exit 2
MOSDNS_BIN=${1:-}
PASS=0
FAIL=0
PID=

cleanup() {
  [ -n "$PID" ] && kill "$PID" 2>/dev/null
  wait 2>/dev/null
  [ "${KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
trap cleanup EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh" || exit 2
tests_ensure_python3 "$WORK/bin" || exit 2

say() { printf '%s\n' "$*"; }

# ---- dig или замена на dnspython
if command -v dig >/dev/null 2>&1; then
  DIG=(dig)
else
  DIG=(python3 "$ROOT/tests/dig-shim.py")
fi
q() { "${DIG[@]}" +time=5 +tries=2 -p "$PORT" @127.0.0.1 "$@"; }

expect() { # expect "описание" "regexp (bash ERE)" значение
  local v
  v=$(printf '%s' "$3" | tr '\n' ' ')
  v=${v% }
  if [[ $v =~ $2 ]]; then
    PASS=$((PASS + 1)); say "  ok   $1  ->  ${v:-<пусто>}"
  else
    FAIL=$((FAIL + 1)); say "  FAIL $1  (ожидалось /$2/, получено: ${v:-<пусто>})"
  fi
}
status() {
  local response
  response=$(q "$@" +noall +comments) || return 1
  sed -n 's/^;; .*status: \([A-Z0-9]*\),.*/\1/p' <<< "$response"
}

check_absence() {
  local name=$1 type=$2 response code answers
  if ! response=$(q "$name" "$type" +noall +comments +answer); then
    FAIL=$((FAIL + 1))
    say "  FAIL $name $type: нет ответа DNS"
    return
  fi
  code=$(sed -n 's/^;; .*status: \([A-Z]*\),.*/\1/p' <<< "$response")
  answers=$(awk 'NF && $1 !~ /^;/ {print $NF}' <<< "$response")
  case "$type:$code" in
    AAAA:NOERROR)
      expect "$name AAAA при BLOCK_AAAA -> NOERROR без записей" '^$' "$answers" ;;
    A:NOERROR|A:NXDOMAIN)
      expect "$name при выключенной .lan -> нет локального адреса" '^$' \
        "$(grep -Fx '10.10.10.2' <<< "$answers" || true)" ;;
    *)
      FAIL=$((FAIL + 1))
      say "  FAIL $name $type: неожиданный статус ${code:-<нет статуса>}" ;;
  esac
}

# ---- бинарник mosdns
if [ -z "$MOSDNS_BIN" ]; then
  case "$(uname -m)" in x86_64) A=amd64 ;; aarch64) A=arm64 ;; *) say "архитектура не поддержана"; exit 2 ;; esac
  say "== скачивание mosdns (последний релиз v5)"
  curl -q -fsSL --proto '=https' --proto-redir '=https' 'https://api.github.com/repos/IrineSistiana/mosdns/releases?per_page=30' -o "$WORK/rel.json" || exit 2
  jq -e '[.[] | select((.prerelease|not) and (.draft|not) and (.tag_name|startswith("v5.")))][0]' "$WORK/rel.json" > "$WORK/sel.json" || exit 2
  URL=$(jq -r --arg a "mosdns-linux-$A.zip" '.assets[]|select(.name==$a)|.browser_download_url' "$WORK/sel.json")
  SUM=$(jq -r --arg a "mosdns-linux-$A.zip" '.assets[]|select(.name==$a)|.digest // empty' "$WORK/sel.json")
  [[ $SUM =~ ^sha256:[0-9a-f]{64}$ ]] || { say "у релиза нет корректного sha256 digest"; exit 2; }
  curl -q -fsSL --proto '=https' --proto-redir '=https' "$URL" -o "$WORK/m.zip" || exit 2
  python3 -B -X utf8 "$ROOT/vm/mosdns_kit.py" extract-release "$WORK/m.zip" "$WORK/mosdns" \
    --sha256 "${SUM#sha256:}" || exit 2
  say "sha256 совпал"
  MOSDNS_BIN=$WORK/mosdns
fi
say "== $("$MOSDNS_BIN" version | head -n 1)"

# ---- рабочее дерево /etc/mosdns
E=$WORK/etc
mkdir -p "$E" "$E/generated" "$E/state" || exit 2
cp -a "$ROOT/config.yaml" "$ROOT"/mosdns/. "$E/" || exit 2
cp -T "$ROOT/tests/forward-local.test.yaml" "$E/conf.d/forward-local.yaml" || exit 2
export MOSDNS_DIR=$E MOSDNS_BIN MOSDNS_LIB="$ROOT/vm/common.sh" MOSDNS_STATE_DIR=$WORK/state \
       LOCK_DIR=$WORK/lock TRIAL_PORT=$((PORT + 10))
# shellcheck source=vm/common.sh
. "$MOSDNS_LIB" || exit 2
if ! command -v dig >/dev/null 2>&1; then
  mkdir -p "$WORK/bin"
  printf '#!/bin/sh\nexec python3 %q/tests/dig-shim.py "$@"\n' "$ROOT" > "$WORK/bin/dig"
  chmod +x "$WORK/bin/dig"
  export PATH="$WORK/bin:$PATH"
fi

say "== mosdns-ctl gen-ptr и update-lists.sh (реальная загрузка списков)"
sh "$ROOT/vm/mosdns-ctl.sh" gen-ptr || exit 1
sh "$ROOT/update-lists.sh" --no-restart || { say "update-lists.sh завершился с ошибкой"; exit 1; }
wc -l "$E"/lists/*.txt

start() {
  local mode=${1:-normal} code
  # Включаем текущие версии фрагментов после каждого изменения в тесте.
  render_listener_config "$E/config.yaml" "$PORT" "$API_PORT" "$WORK/listeners" > "$E/config.run.json" || return 1
  trial_ports_free "$WORK/listeners" || return 1
  "$MOSDNS_BIN" start -c "$E/config.run.json" -d "$E" > "$WORK/mosdns.log" 2>&1 &
  PID=$!
  for _ in $(seq 1 30); do
    code=$(status probe.home.arpa 2>/dev/null) || code=
    kill -0 "$PID" 2>/dev/null || { cat "$WORK/mosdns.log"; return 1; }
    case "$mode:$code" in
      normal:NOERROR|normal:NXDOMAIN|acl:REFUSED) return 0 ;;
    esac
    sleep 0.5
  done
  return 1
}
stop() { kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=; }

say "== запуск mosdns на 127.0.0.1:$PORT"
start || { say "mosdns не стартовал"; exit 1; }

say "== локальная зона и PTR"
expect "wb.home.arpa A" '^10\.10\.10\.2$' "$(q +short wb.home.arpa A)"
expect "ha.home.arpa A" '^10\.10\.10\.3$' "$(q +short ha.home.arpa A)"
expect "smart.home.arpa A" '^10\.10\.10\.3$' "$(q +short smart.home.arpa A)"
expect "dns.home.arpa A" '^10\.10\.10\.53$' "$(q +short dns.home.arpa A)"
expect "несуществующее имя A -> NXDOMAIN" '^NXDOMAIN$' "$(status nope.home.arpa A)"
expect "AAAA существующего имени -> NOERROR (NODATA)" '^NOERROR$' "$(status wb.home.arpa AAAA)"
expect "HTTPS(65) существующего имени -> NOERROR" '^NOERROR$' "$(status wb.home.arpa TYPE65)"
expect "PTR 10.10.10.2 -> wb.home.arpa" '^wb\.home\.arpa\.$' "$(q +short -x 10.10.10.2)"
expect "PTR 10.10.10.3 -> ha.home.arpa" '^ha\.home\.arpa\.$' "$(q +short -x 10.10.10.3)"
expect "PTR 10.10.10.200 (нет записи) -> NXDOMAIN" '^NXDOMAIN$' "$(status -x 10.10.10.200)"
check_absence wb.lan A

listed_domain() {
  local rc=0
  grep -Fx -e "domain:$1" -e "full:$1" "$2" >/dev/null || rc=$?
  if [ "$rc" -gt 1 ]; then
    say "  FAIL не удалось прочитать $2"
    exit 1
  fi
  return "$rc"
}

say "== российские сервисы не попали в рекламный список (регрессия: include с @ads)"
for d in ok.ru vk.com sberbank.ru dzen.ru mail.ru yandex.ru gosuslugi.ru; do
  if listed_domain "$d" "$E/lists/ads-domains.txt"; then
    FAIL=$((FAIL + 1)); say "  FAIL $d присутствует в ads-domains.txt"
  else
    PASS=$((PASS + 1)); say "  ok   $d нет в ads-domains.txt"
  fi
done

say "== российский домен (локальный резолвер)"
expect "ya.ru A" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "$(q +short ya.ru A | tail -n 1)"
expect "www.sberbank.ru A" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "$(q +short www.sberbank.ru A | tail -n 1)"

say "== зарубежный домен (DoH Cloudflare/Quad9)"
expect "example.com A" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "$(q +short example.com A | tail -n 1)"
expect "wikipedia.org A" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "$(q +short wikipedia.org A | tail -n 1)"

say "== реклама и трекеры"
expect "doubleclick.net -> NXDOMAIN" '^NXDOMAIN$' "$(status doubleclick.net A)"
expect "ad.xiaomi.com -> NXDOMAIN" '^NXDOMAIN$' "$(status ad.xiaomi.com A)"
expect "metrics.icloud.com (force-block) -> NXDOMAIN" '^NXDOMAIN$' "$(status metrics.icloud.com A)"
expect "advertising.apple.com (force-block) -> NXDOMAIN" '^NXDOMAIN$' "$(status advertising.apple.com A)"

say "== домены белого списка резолвятся"
for d in account.xiaomi.com miot-spec.org ha.api.io.mi.com apple-cloudkit.com api.io.mi.com rpc-ru.aqara.com coap-ger.aqara.com m1.tuyaeu.com a1.tuyaeu.com setup.icloud.com wirenboard.com pool.ntp.org time.cloudflare.com; do
  expect "$d -> есть ответ" '^NOERROR$' "$(status $d A)"
done

check_metrics() {
  local response metrics
  if ! response=$(curl -q -fsS --proto '=http' --noproxy '*' --max-time 5 \
    -w '\n%{http_code}' "http://127.0.0.1:$API_PORT/metrics") || [ "${response##*$'\n'}" != 200 ]; then
    say "  FAIL не получен полный ответ HTTP 200 от /metrics"
    FAIL=$((FAIL + 1))
    return
  fi
  metrics=${response%$'\n'*}
  expect "метрики Prometheus (/metrics)" '^mosdns_cache_hit_total' \
    "$(grep -m1 '^mosdns_cache_hit_total{' <<< "$metrics")"
  expect "cache_main: есть попадания" '^yes$' \
    "$(awk '$1 == "mosdns_cache_hit_total{tag=\"cache_main\"}" && $2+0 > 0 {print "yes"; exit}' <<< "$metrics")"
  expect "metrics_collector main" '^mosdns_metrics_collector_query_total' \
    "$(grep -m1 '^mosdns_metrics_collector_query_total{name="main"}[[:blank:]]' <<< "$metrics")"
}
say "== кеш и метрики"
q +short example.com A >/dev/null
check_metrics

say "== перепроверка по geoip RU (домен вне списка, внешний ответ — российский IP)"
in_geoip_ru() { # in_geoip_ru IP — входит ли IP в lists/geoip-ru.txt
  python3 - "$1" "$E/lists/geoip-ru.txt" <<'PY'
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
for line in open(sys.argv[2]):
    line = line.strip()
    if line and not line.startswith('#') and ip.version == ipaddress.ip_network(line).version and ip in ipaddress.ip_network(line):
        sys.exit(0)
sys.exit(1)
PY
}
RECHECK_DOMAIN=
for d in yandex.com yandex.net yandex.cloud kinopoisk.dev; do
  listed_domain "$d" "$E/lists/ru-domains.txt" && continue
  ip=$(q +short "$d" A | tail -n 1)
  if [ -n "$ip" ] && in_geoip_ru "$ip"; then RECHECK_DOMAIN=$d; RECHECK_IP=$ip; break; fi
done
if [ -n "$RECHECK_DOMAIN" ]; then
  expect "$RECHECK_DOMAIN (вне ru-списка) -> ответ с RU-адресом ($RECHECK_IP) получен" '^[0-9]+\.' "$RECHECK_IP"
else
  say "  пропуск: не нашёлся домен вне ru-списка с RU-ответом"
fi

say "== отказ на AAAA (флаг)"
stop
cp -T "$E/conf.d/aaaa-policy.block.yaml" "$E/conf.d/aaaa-policy.yaml" || exit 1
start || { say "mosdns не стартовал (aaaa block)"; exit 1; }
check_absence example.com AAAA
expect "example.com A по-прежнему работает" '^[0-9]+\.' "$(q +short example.com A | tail -n 1)"
stop
cp -T "$E/conf.d/aaaa-policy.pass.yaml" "$E/conf.d/aaaa-policy.yaml" || exit 1

say "== зона .lan включается переключателем"
sed -i 's/^#lan: \(.*\)$/\1 #lan/' "$E/local-zones.txt" "$E/hosts-home.txt" || exit 1
sh "$ROOT/vm/mosdns-ctl.sh" gen-ptr >/dev/null || exit 1
start || { say "mosdns не стартовал (lan on)"; exit 1; }
expect "wb.lan A (после lan on)" '^10\.10\.10\.2$' "$(q +short wb.lan A)"
expect "PTR остался прежним (первое имя)" '^wb\.home\.arpa\.$' "$(q +short -x 10.10.10.2)"
stop
sed -i 's/^\([^#].*\) #lan$/#lan: \1/' "$E/local-zones.txt" "$E/hosts-home.txt" || exit 1

say "== белый список побеждает блокировку; force-block побеждает белый список"
cp "$E/extra-block.txt" "$E/extra-block.txt.orig" || exit 1
cp "$E/allow-domains.txt" "$E/allow-domains.txt.orig" || exit 1
printf 'example.org\nexample.net\nwww.iana.org\n' >> "$E/extra-block.txt" || exit 1
printf 'example.net\niana.org\n' >> "$E/allow-domains.txt" || exit 1
printf 'www.iana.org\n' >> "$E/force-block.txt" || exit 1
start || { say "mosdns не стартовал (allow/block)"; exit 1; }
expect "example.org (в extra-block) -> NXDOMAIN" '^NXDOMAIN$' "$(status example.org A)"
expect "example.net (в extra-block И в allow) -> NOERROR" '^NOERROR$' "$(status example.net A)"
expect "www.iana.org (allow iana.org, но force-block) -> NXDOMAIN" '^NXDOMAIN$' "$(status www.iana.org A)"
stop
mv "$E/extra-block.txt.orig" "$E/extra-block.txt" || exit 1
mv "$E/allow-domains.txt.orig" "$E/allow-domains.txt" || exit 1
sed -i '/^www\.iana\.org$/d' "$E/force-block.txt" || exit 1

say "== fallback: локальный резолвер недоступен -> RU-домен всё равно резолвится через DoH"
cp -T "$ROOT/tests/forward-local.dead.yaml" "$E/conf.d/forward-local.yaml" || exit 1
rm -f -- "$WORK/state/"*.dump "$E/state/"*.dump || exit 1
start || { say "mosdns не стартовал (dead local)"; exit 1; }
expect "ya.ru при мёртвом локальном резолвере" '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "$(q +short ya.ru A | tail -n 1)"
if [ -n "$RECHECK_DOMAIN" ]; then
  expect "$RECHECK_DOMAIN при мёртвом локальном резолвере: исходный внешний ответ сохраняется" '^[0-9]+\.' "$(q +short "$RECHECK_DOMAIN" A | tail -n 1)"
fi
expect "PTR частной сети вне ptr-nets при мёртвом резолвере -> ответ получен" '^(NXDOMAIN|SERVFAIL|NOERROR)$' "$(status -x 192.168.1.1)"
stop

check_query_log() {
  local answer pattern='"qname":' rc=0 expected=1
  if ! answer=$(q +short wb.home.arpa A) || [ "$answer" != 10.10.10.2 ]; then
    FAIL=$((FAIL + 1))
    say "  FAIL querylog $1: нет ожидаемого ответа wb.home.arpa"
    return
  fi
  if [ "$1" = on ]; then
    pattern='"qname": "wb.home.arpa."'
    expected=0
  fi
  sleep 1
  grep -F "$pattern" "$WORK/mosdns.log" >/dev/null || rc=$?
  expect "querylog $1 (код grep)" "^$expected$" "$rc"
}

say "== журнал запросов (env MOSDNS_QUERY_LOG)"
MOSDNS_QUERY_LOG=1 start || { say "mosdns не стартовал (querylog)"; exit 1; }
check_query_log on
stop
start || { say "mosdns не стартовал (без querylog)"; exit 1; }
check_query_log off
stop

say "== ACL: клиент вне lan-clients.txt получает REFUSED"
cp -T "$ROOT/tests/forward-local.test.yaml" "$E/conf.d/forward-local.yaml" || exit 1
grep -v '^127\.0\.0\.0/8$' "$E/lan-clients.txt" > "$E/lan-clients.tmp" || exit 1
mv "$E/lan-clients.tmp" "$E/lan-clients.txt" || exit 1
start acl || { say "mosdns не стартовал (acl)"; exit 1; }
expect "запрос с 127.0.0.1 без записи в lan-clients -> REFUSED" '^REFUSED$' "$(status example.com A)"
stop

echo
say "Итого: успешно $PASS, ошибок $FAIL"
[ "$FAIL" -eq 0 ]
