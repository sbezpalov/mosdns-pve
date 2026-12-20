#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
for flag in --version version about; do
  info=$(sh "$ROOT/vm/mosdns-ctl.sh" "$flag")
  grep -Fx "Easy Home DNS $(cat "$ROOT/VERSION")" <<<"$info"
  grep -Fx 'Created by Sergey Bezpalov' <<<"$info"
done
WORK=$(mktemp -d)
listener_pid=
stop_listener() {
  if [ -n "$listener_pid" ]; then
    kill "$listener_pid" 2>/dev/null || true
    wait "$listener_pid" 2>/dev/null || true
    listener_pid=
  fi
}
cleanup() {
  stop_listener
  rm -rf -- "$WORK"
}
trap cleanup EXIT
fail() { printf '%s\n' "$*" >&2; exit 1; }

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"
tests_use_trial_port

cp -R "$ROOT/mosdns" "$WORK/config"
cp "$ROOT/config.yaml" "$WORK/config/"
mkdir -p "$WORK/bin" "$WORK/config/generated"
cat "$ROOT/vm/common.sh" "$ROOT/tests/fixtures/mock-trial-mosdns.sh" > "$WORK/common.sh"
cp "$ROOT/vm/mosdns_kit.py" "$WORK/mosdns_kit.py"
export MOSDNS_DIR="$WORK/config" MOSDNS_CONFD="$WORK/confd" MOSDNS_LIB="$WORK/common.sh"
export MOSDNS_BIN="$WORK/bin/mosdns" MAINTENANCE_LOCK="$WORK/lock" RESTART_CMD=restart-test
export RESTART_COUNT="$WORK/restarts" CHECK_PORT=15553 REAL_SLEEP REAL_SED
export MOSDNS_SBIN_DIR="$WORK/sbin"
mkdir -p "$MOSDNS_SBIN_DIR"
export MOCK_CONFIG_CONV="$ROOT/tests/fixtures/mosdns-config-conv.py"
printf '0\n' > "$RESTART_COUNT"
REAL_SLEEP=$(command -v sleep)
REAL_SED=$(command -v sed)
cat > "$WORK/bin/mosdns" <<'SH'
#!/bin/sh
if [ "${1:-}:${2:-}" = config:conv ]; then
  exec python3 -B "$MOCK_CONFIG_CONV" "$4" "$6"
fi
if [ "${1:-}" = version ]; then
  printf 'v5.3.4\n'
  exit 0
fi
[ "${TRIAL_SCENARIO:-}" != fail ] || exit 1
# Пробный процесс не должен удерживать блокировку при гибели команды.
if ( : >&6 ) 2>/dev/null; then exit 1; fi
if ( : >&3 ) 2>/dev/null; then exit 1; fi
while :; do "$REAL_SLEEP" 0.1; done
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
if [ "${2:-}" = +time=3 ]; then
  name=${10}
  [ "$name" != "${FAIL_DIG_NAME:-}" ] || exit 9
  status=NOERROR
  case "$name" in
    wb.home.arpa) status=${TEST_RCODE:-NOERROR} ;;
    doubleclick.net) status=NXDOMAIN ;;
  esac
  [ "$status" != missing ] || exit 0
  printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 100\n' "$status"
  if [ "$status" = NOERROR ]; then
    printf ';; ANSWER SECTION:\n%s. 60 IN A 192.0.2.1\n' "$name"
  fi
  exit 0
fi
[ "$7" = "$CHECK_PORT" ] || [ "${TRIAL_SCENARIO:-}" != fail ] || exit 1
if [ -n "${EXPECTED_LIVE_PORT:-}" ] && [ "$7" != "$TRIAL_PORT" ]; then
  port=$EXPECTED_LIVE_PORT
  case " $* " in *' +tcp '*) port=15453 ;; esac
  [ "$7" = "$port" ] && [ "$8" = "@10.10.10.53" ] || exit 1
fi
if [ -n "${COLLISION_DIR:-}" ]; then
  : > "$COLLISION_DIR/start"
  i=0
  while [ ! -f "$COLLISION_DIR/ready" ] && [ "$i" -lt 50 ]; do
    "$REAL_SLEEP" 0.1
    i=$((i + 1))
  done
  [ -f "$COLLISION_DIR/ready" ] || exit 1
fi
printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 100\n'
SH
cat > "$WORK/bin/restart-test" <<'SH'
#!/bin/sh
count=$(cat "$RESTART_COUNT")
printf '%s\n' "$((count + 1))" > "$RESTART_COUNT"
if [ "${EXPECT_MCP_RESTART:-}" = yes ]; then
  [ -f "$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending/.restart-ready" ] || exit 1
  if ( : >&3 ) 2>/dev/null; then exit 1; fi
fi
case "${RESTART_SCENARIO:-}" in
  interrupt) kill -KILL "$PPID"; exit 1 ;;
  fail-always) exit 1 ;;
esac
[ "$count" -ne 0 ] || [ "${RESTART_SCENARIO:-}" != fail ]
SH
cat > "$WORK/bin/sed" <<'SH'
#!/bin/sh
if [ "${SWITCH_INTERRUPT:-}" = lan ] && [ "${6:-}" = "$MOSDNS_DIR/local-zones.txt" ]; then
  "$REAL_SED" "$1" "$2" "$3" "$4" "$5" "$6" || exit 1
  kill -KILL "$PPID"
  exit 1
fi
exec "$REAL_SED" "$@"
SH
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*)
    if ! command -v flock >/dev/null 2>&1; then
      cp "$WORK/bin/sleep" "$WORK/bin/flock"
    fi ;;
esac
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

ctl() { sh "$ROOT/vm/mosdns-ctl.sh" "$@"; }
ptr=$MOSDNS_DIR/generated/ptr-home.txt
aaaa=$MOSDNS_DIR/conf.d/aaaa-policy.yaml
pending=$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending
printf 'fixture PTR\n' > "$ptr"
cp "$ptr" "$WORK/expected-ptr"

# Повреждение второй записи не должно менять первый файл.
for damage in missing conflict short-count extra-line duplicate-path; do
  mkdir "$pending"
  : > "$pending/.switch"
  printf '2\n' > "$pending/count"
  for i in 1 2; do
    printf '%s' "$WORK/current-$i" > "$pending/path-$i"
    printf 'new\n' > "$WORK/current-$i"
    printf 'old\n' > "$pending/orig-$i"
  done
  case "$damage" in
    missing) rm "$pending/orig-2" ;;
    conflict) : > "$pending/absent-2" ;;
    short-count) printf '1\n' > "$pending/count" ;;
    extra-line) printf '2\n1\n' > "$pending/count" ;;
    duplicate-path)
      cp "$pending/path-1" "$pending/path-2"
      rm "$pending/orig-2"
      : > "$pending/absent-2" ;;
  esac
  if ctl recover >"$WORK/damaged.log" 2>&1; then fail "принят повреждённый снимок: $damage"; fi
  [ -d "$pending" ] || fail "потерян повреждённый снимок: $damage"
  for i in 1 2; do
    grep -Fxq new "$WORK/current-$i" || fail "частичный откат файла $i: $damage"
  done
  mv "$pending" "$WORK/damaged-$damage"
done

# Контрольные запросы продолжаются после ошибки dig.
for status in SERVFAIL REFUSED missing; do
  if TEST_RCODE=$status ctl test > "$WORK/check-queries" 2>&1; then
    fail "ctl test скрыл ошибку DNS: $status"
  fi
  grep -Fq 'doubleclick.net A' "$WORK/check-queries" || fail "ctl test остановился после $status"
done
ctl test > "$WORK/check-queries"
grep -Fq '192.0.2.1' "$WORK/check-queries"
grep -Fq 'NXDOMAIN' "$WORK/check-queries"
if FAIL_DIG_NAME=wb.home.arpa ctl test > "$WORK/check-queries" 2>&1; then
  fail "ctl test скрыл ошибку dig"
fi
grep -Fq 'doubleclick.net A' "$WORK/check-queries" || fail "ctl test прервал остальные запросы"

# Неверный тип файла не должен приводить к потере локальных записей.
for bad in hosts-home.txt generated/hosts-node.txt local-records.txt generated/local-names.txt; do
  broken="$WORK/broken-$bad"
  mkdir -p "$broken/generated"
  cp "$MOSDNS_DIR/hosts-home.txt" "$broken/hosts-home.txt"
  cp "$ptr" "$broken/generated/ptr-home.txt"
  if [ -f "$broken/$bad" ]; then mv "$broken/$bad" "$broken/old"; fi
  mkdir "$broken/$bad"
  if MOSDNS_DIR="$broken" ctl gen-ptr >/dev/null 2>&1; then
    fail "gen-ptr принял каталог $bad"
  fi
  cmp "$WORK/expected-ptr" "$broken/generated/ptr-home.txt"
done

# Некорректная кодировка входа не должна попадать в производные файлы.
for bad in hosts-home.txt generated/hosts-node.txt local-records.txt; do
  broken="$WORK/encoding-$bad"
  mkdir -p "$broken/generated"
  printf 'ok.home.arpa 192.0.2.1\n' > "$broken/hosts-home.txt"
  printf 'bad\377.home.arpa 192.0.2.2\n' > "$broken/$bad"
  for output in ptr-home.txt local-names.txt; do
    cp "$WORK/expected-ptr" "$broken/generated/$output"
  done
  if MOSDNS_DIR="$broken" ctl gen-ptr > "$WORK/encoding.log" 2>&1; then
    fail "gen-ptr принял неверную кодировку $bad"
  fi
  grep -Fq "${bad##*/}" "$WORK/encoding.log"
  for output in ptr-home.txt local-names.txt; do
    cmp "$WORK/expected-ptr" "$broken/generated/$output"
  done
  if [ "$bad" != generated/hosts-node.txt ]; then
    [ ! -e "$broken/generated/hosts-node.txt" ] || fail "ошибка разбора создала hosts-node.txt"
  fi
done

# Ошибка публикации local-names.txt не должна оставлять новую версию PTR.
(
  export REAL_MV
  REAL_MV=$(command -v mv)
  mkdir "$WORK/fail-names"
  cat > "$WORK/fail-names/mv" <<'SH'
#!/bin/sh
case "$3" in
  */local-names.txt) : > "$MOSDNS_DIR/failed"; exit 1 ;;
esac
case "$2" in */previous) [ "${FAIL_RESTORE:-}" != yes ] || exit 1 ;; esac
exec "$REAL_MV" "$@"
SH
  chmod +x "$WORK/fail-names/mv"
  pair="$WORK/pair"
  mkdir -p "$pair/generated"
  printf 'wb.home.arpa 10.10.10.2\n' > "$pair/hosts-home.txt"
  target="$pair/generated/ptr-home.txt"
  fail_publish() { PATH="$WORK/fail-names:$PATH" MOSDNS_DIR="$pair" ctl gen-ptr; }
  for previous in absent present; do
    if [ "$previous" = present ]; then cp "$WORK/expected-ptr" "$target"; fi
    if fail_publish >/dev/null 2>&1; then fail "gen-ptr скрыл ошибку замены local-names"; fi
    [ -f "$pair/failed" ]
    rm "$pair/failed"
    if [ "$previous" = present ]; then
      cmp "$WORK/expected-ptr" "$target"
    else
      [ ! -e "$target" ] || fail "после ошибки остался новый PTR"
    fi
  done
  if FAIL_RESTORE=yes fail_publish >"$WORK/restore.log" 2>&1; then fail "gen-ptr скрыл ошибку отката"; fi
  for saved in "$pair/generated"/.ptr.*/previous; do
    cmp "$WORK/expected-ptr" "$saved"
    grep -Fq "$saved" "$WORK/restore.log"
  done
)

# Формат снимка MCP совпадает с тем, который читает OpenRC при старте.
mkdir -p "$pending" "$MOSDNS_DIR/.mcp-backup/last-good.v1"
printf '%s' "$MOSDNS_DIR/hosts-home.txt" > "$pending/path-1"
cp "$MOSDNS_DIR/hosts-home.txt" "$pending/orig-1"
printf '1\n' > "$pending/count"
printf '%s' fixture-token > "$pending/.mcp"
: > "$pending/.switch"
if ctl mcp-check 2>"$WORK/mcp-unauthorized.log"; then fail "проверка MCP прошла без дескриптора"; fi
grep -Fq 'нет действующей блокировки записи MCP' "$WORK/mcp-unauthorized.log"
if ctl mcp-reload 3>>"$WORK/unrelated.lock" 2>"$WORK/mcp-unauthorized.log"; then
  fail "перезапуск MCP прошёл с чужим дескриптором"
fi
grep -Fq 'нет действующей блокировки записи MCP' "$WORK/mcp-unauthorized.log"

if [ "$(uname -s)" = Linux ]; then
  (
    exec 3>>"$pending.flock"
    flock -n 3
    ctl mcp-check
    EXPECT_MCP_RESTART=yes ctl mcp-reload
  )
  [ -f "$pending/.restart" ]
  [ "$(cat "$RESTART_COUNT")" = 1 ]
  printf '0\n' > "$RESTART_COUNT"
fi

# После публикации рабочего снимка восстановление завершает подтверждённую запись.
printf 'accepted.home.arpa 10.10.10.99\n' > "$MOSDNS_DIR/hosts-home.txt"
printf '%s' fixture-token > "$MOSDNS_DIR/.mcp-backup/last-good.v1/transaction-id"
ctl recover
grep -Fxq 'accepted.home.arpa 10.10.10.99' "$MOSDNS_DIR/hosts-home.txt"
[ ! -e "$pending" ]
[ "$(cat "$RESTART_COUNT")" = 0 ]
cp "$ROOT/mosdns/hosts-home.txt" "$MOSDNS_DIR/hosts-home.txt"
cp "$WORK/expected-ptr" "$ptr"

if [ "$(uname -s)" = Linux ]; then
  if TRIAL_SCENARIO=loading ctl check >"$WORK/trial-loading.log" 2>&1; then
    fail "ответ DNS преждевременно подтвердил пробный запуск"
  fi
  grep -Fq 'пробный запуск не удался' "$WORK/trial-loading.log"
fi

# Подтверждённая запись без перезапуска также сохраняется при восстановлении.
mkdir "$pending"
printf '%s' second-token > "$pending/.mcp"
cp "$pending/.mcp" "$pending/.accepted"
: > "$pending/.switch"
ctl recover
[ ! -e "$pending" ]

# Обрыв между двумя подменами .lan. Следующая операция должна восстановить старое дерево.
if SWITCH_INTERRUPT=lan ctl lan on > "$WORK/interrupted.log" 2>&1; then
  fail "прерванное переключение вернуло успех"
fi
grep -Fxq 'lan #lan' "$MOSDNS_DIR/local-zones.txt"
cmp "$ROOT/mosdns/hosts-home.txt" "$MOSDNS_DIR/hosts-home.txt"
if ctl check > "$WORK/pending.log" 2>&1; then fail "проверка приняла частично изменённую конфигурацию"; fi
grep -Fq 'mosdns-ctl recover' "$WORK/pending.log"
ctl recover
cmp "$ROOT/mosdns/local-zones.txt" "$MOSDNS_DIR/local-zones.txt"
cmp "$ROOT/mosdns/hosts-home.txt" "$MOSDNS_DIR/hosts-home.txt"
cmp "$WORK/expected-ptr" "$ptr"
[ "$(cat "$RESTART_COUNT")" = 0 ]
[ ! -e "$pending" ]

# Обрыв после публикации требует восстановления конфигурации и повторного перезапуска.
node_hosts="$MOSDNS_DIR/generated/hosts-node.txt"
rm -f "$node_hosts"
if RESTART_SCENARIO=interrupt ctl aaaa block > "$WORK/interrupted-restart.log" 2>&1; then
  fail "прерванный перезапуск вернул успех"
fi
[ -f "$pending/.restart" ] || { cat "$WORK/interrupted-restart.log" >&2; fail "не достигнут перезапуск"; }
cmp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$aaaa"
[ -f "$node_hosts" ] || fail "gen-ptr не создал hosts-node.txt"
if RESTART_SCENARIO=fail-always ctl recover; then fail "ошибка перезапуска подтвердила откат"; fi
[ ! -e "$node_hosts" ] || fail "после отката остался новый hosts-node.txt"
cmp "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" "$aaaa"
cmp "$WORK/expected-ptr" "$ptr"
[ -d "$pending" ]
ctl recover
[ "$(cat "$RESTART_COUNT")" = 3 ]
[ ! -e "$pending" ]
printf '0\n' > "$RESTART_COUNT"

if TRIAL_SCENARIO=fail ctl lan on; then exit 1; fi
cmp "$ROOT/mosdns/local-zones.txt" "$MOSDNS_DIR/local-zones.txt"
cmp "$ROOT/mosdns/hosts-home.txt" "$MOSDNS_DIR/hosts-home.txt"
cmp "$WORK/expected-ptr" "$ptr"
[ "$(cat "$RESTART_COUNT")" = 0 ]

if RESTART_SCENARIO=fail ctl aaaa block; then exit 1; fi
[ ! -e "$node_hosts" ] || fail "автоматический откат оставил новый hosts-node.txt"
cmp "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" "$aaaa"
cmp "$WORK/expected-ptr" "$ptr"
[ "$(cat "$RESTART_COUNT")" = 2 ]

if TRIAL_SCENARIO=fail ctl querylog on; then exit 1; fi
[ ! -e "$MOSDNS_CONFD" ]
cmp "$WORK/expected-ptr" "$ptr"
[ "$(cat "$RESTART_COUNT")" = 2 ]

ctl aaaa block
cmp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$aaaa"
grep -Fxq '2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.' "$ptr"
[ "$(cat "$RESTART_COUNT")" = 3 ]

# Неверный аргумент переключателя не меняет файлы и не вызывает перезапуск
if ctl aaaa bogus 2>/dev/null; then exit 1; fi
cmp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$aaaa"
[ "$(cat "$RESTART_COUNT")" = 3 ]

# CRLF в hosts-home.txt и generated/hosts-node.txt: gen-ptr, IPv6 PTR, local-names и lan on/off работают корректно
printf 'wb.home.arpa 10.10.10.2 fd00::2\r\n#lan: wb.lan 10.10.10.2\r\n' > "$MOSDNS_DIR/hosts-home.txt"
printf 'dns.home.arpa 10.10.10.54\r\n#lan: dns.lan 10.10.10.54\r\n' > "$MOSDNS_DIR/generated/hosts-node.txt"
cp "$ROOT/mosdns/local-records.txt" "$MOSDNS_DIR/local-records.txt"
printf '_mqtt._tcp.home.arpa. 300 IN TXT "a;b" ; comment\n' >> "$MOSDNS_DIR/local-records.txt"
printf 'short.home.arpa. TXT "ok"\n' >> "$MOSDNS_DIR/local-records.txt"
ctl gen-ptr
python3 -B - "$ptr" "$MOSDNS_DIR/generated/local-names.txt" <<'PY'
import sys
from pathlib import Path

for path in map(Path, sys.argv[1:]):
    data = path.read_bytes()
    if b"\r" in data or not data.endswith(b"\n"):
        sys.exit(f"expected LF line endings in {path.name}")
PY
grep -Fxq '2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.' "$ptr"
grep -Fxq '2.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.d.f.ip6.arpa. 300 IN PTR wb.home.arpa.' "$ptr"
grep -Fxq 'full:dns.home.arpa' "$MOSDNS_DIR/generated/local-names.txt"
grep -Fxq 'full:wb.home.arpa' "$MOSDNS_DIR/generated/local-names.txt"
grep -Fxq 'full:_mqtt._tcp.home.arpa' "$MOSDNS_DIR/generated/local-names.txt"
grep -Fxq 'full:short.home.arpa' "$MOSDNS_DIR/generated/local-names.txt" || fail "пропущена TXT-запись без TTL и IN"
if grep -Fq 'full:;' "$MOSDNS_DIR/generated/local-names.txt"; then exit 1; fi
if grep -Fq 'local-records-stub.invalid' "$MOSDNS_DIR/generated/local-names.txt"; then exit 1; fi
ctl lan on
grep -Fxq 'wb.lan 10.10.10.2 #lan' "$MOSDNS_DIR/hosts-home.txt"
grep -Fxq 'dns.lan 10.10.10.54 #lan' "$MOSDNS_DIR/generated/hosts-node.txt"
grep -Fxq 'lan #lan' "$MOSDNS_DIR/local-zones.txt"
ctl lan off
grep -Fxq '#lan: wb.lan 10.10.10.2' "$MOSDNS_DIR/hosts-home.txt"
grep -Fxq '#lan: dns.lan 10.10.10.54' "$MOSDNS_DIR/generated/hosts-node.txt"
grep -Fxq '#lan: lan' "$MOSDNS_DIR/local-zones.txt"

# querylog on / off
ctl querylog on
grep -Fxq 'export MOSDNS_QUERY_LOG=1' "$MOSDNS_CONFD"
ctl querylog off
grep -Fxq '#export MOSDNS_QUERY_LOG=1' "$MOSDNS_CONFD"

# Отступ и табуляция в конфигурации OpenRC не должны мешать отключению.
printf '  export\t MOSDNS_QUERY_LOG=1\nexport OTHER_SETTING=1\n' > "$MOSDNS_CONFD"
ctl querylog off
grep -Fxq '#export MOSDNS_QUERY_LOG=1' "$MOSDNS_CONFD" || fail "querylog off пропустил export с отступом"
grep -Fxq 'export OTHER_SETTING=1' "$MOSDNS_CONFD"
if grep -Eq '^[[:space:]]*export[[:space:]]+MOSDNS_QUERY_LOG=' "$MOSDNS_CONFD"; then
  fail "после querylog off осталась активная настройка"
fi

# Откат восстанавливает ссылку, а переключение меняет только управляемый путь.
cp "$aaaa" "$WORK/linked-policy.yaml"
cp "$aaaa" "$WORK/policy-before.yaml"
if ln -s "$WORK/linked-policy.yaml" "$WORK/test-link" 2>/dev/null && [ -L "$WORK/test-link" ]; then
  mv -fT "$WORK/test-link" "$aaaa"
  printf '# OpenRC fixture\n' > "$WORK/query-before"
  cp "$WORK/query-before" "$WORK/query-target"
  ln -s "$WORK/query-target" "$WORK/test-link"
  mv -fT "$WORK/test-link" "$MOSDNS_CONFD"

  if TRIAL_SCENARIO=fail ctl aaaa pass; then fail "принята неподтверждённая политика AAAA"; fi
  [ "$(readlink "$aaaa")" = "$WORK/linked-policy.yaml" ] || fail "не восстановлена ссылка политики AAAA"
  cmp "$WORK/policy-before.yaml" "$WORK/linked-policy.yaml"

  if TRIAL_SCENARIO=fail ctl querylog on; then fail "журнал включён после неуспешной пробы"; fi
  [ "$(readlink "$MOSDNS_CONFD")" = "$WORK/query-target" ] || fail "не восстановлена ссылка настроек журнала"
  cmp "$WORK/query-before" "$WORK/query-target"

  ctl aaaa pass
  [ ! -L "$aaaa" ] || fail "политика AAAA записана по ссылке"
  cmp "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" "$aaaa"
  cmp "$WORK/policy-before.yaml" "$WORK/linked-policy.yaml"
  ctl querylog on
  [ ! -L "$MOSDNS_CONFD" ] || fail "настройки журнала записаны по ссылке"
  grep -Fxq '# OpenRC fixture' "$MOSDNS_CONFD"
  grep -Fxq 'export MOSDNS_QUERY_LOG=1' "$MOSDNS_CONFD"
  cmp "$WORK/query-before" "$WORK/query-target"
  ctl querylog off
fi

# render_listener_config для нестандартного listen (например 10.10.10.53:53)
sed 's/0\.0\.0\.0:53/10.10.10.53:53/g' "$ROOT/config.yaml" > "$WORK/custom-listen.yaml"

# Без ручного CHECK_PORT перезапуск проверяет порт из действующей конфигурации.
sed 's/10\.10\.10\.53:53/10.10.10.53:15453/g' "$WORK/custom-listen.yaml" > "$MOSDNS_DIR/config.yaml"
CHECK_PORT='' EXPECTED_LIVE_PORT=15453 ctl reload
CHECK_PORT=15553 EXPECTED_LIVE_PORT=15553 ctl reload

(
  # shellcheck source=vm/common.sh
  . "$MOSDNS_LIB"
  render_listener_config "$WORK/custom-listen.yaml" 15353 15354 "$WORK/trial-ports" > "$WORK/trial.json"
  python3 -B - "$WORK/trial.json" <<'PY'
import json
import sys
from pathlib import Path

config = json.loads(Path(sys.argv[1]).read_bytes())
assert config["api"]["http"] == "127.0.0.1:15354"
assert [plugin["args"]["listen"] for plugin in config["plugins"]] == ["127.0.0.1:15353"] * 2
PY
  printf 'tcp 15354 0\nudp 15353 1\ntcp 15353 1\n' | cmp - "$WORK/trial-ports"
  MOSDNS_DIR=$WORK
  cp "$WORK/custom-listen.yaml" "$WORK/config.yaml"
  [ "$(dns_probe_target)" = "10.10.10.53" ]
  cat > "$WORK/config.yaml" <<'YAML'
plugins:
  - tag: tcp_server
    args:
      listen: "0.0.0.0:53"
  - tag: 'udp_server'
    args:
      listen: "[::]:15453" # IPv6 wildcard
YAML
  [ "$(dns_probe_endpoint)" = "::1 15453" ]
)

port_collision() {
  local phase=$1 collision_dir="$WORK/$1" port trigger=
  mkdir -p "$collision_dir"
  # dig имитирует ответ стороннего DNS на реально занятом UDP-порту.
  python3 - "$collision_dir" "$phase" <<'PY' &
import socket
import sys
import time
from pathlib import Path

state = Path(sys.argv[1])
phase = sys.argv[2]
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as listener:
    listener.bind(("127.0.0.1", 0))
    port = listener.getsockname()[1]
    if phase == "during":
        listener.close()
    (state / "port").write_text(str(port), encoding="ascii")
    if phase == "before":
        listener.recvfrom(512)

if phase == "during":
    while not (state / "start").exists():
        time.sleep(0.02)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as listener:
        listener.bind(("127.0.0.1", port))
        (state / "ready").touch()
        listener.recvfrom(512)
PY
  listener_pid=$!
  for _ in {1..50}; do
    [ ! -s "$collision_dir/port" ] || break
    "$REAL_SLEEP" 0.1
  done
  port=$(cat "$collision_dir/port")
  if [ "$phase" = during ]; then trigger=$collision_dir; fi
  if TRIAL_PORT=$port COLLISION_DIR=$trigger ctl check > "$collision_dir/check.log" 2>&1; then
    printf 'Пробный запуск принял ответ стороннего DNS (%s).\n' "$phase" >&2
    exit 1
  fi
  if ! grep -Fq "127.0.0.1:$port/udp недоступен" "$collision_dir/check.log"; then
    cat "$collision_dir/check.log" >&2
    exit 1
  fi
  stop_listener
}
port_collision before
port_collision during
if TRIAL_PORT=65535 ctl check > "$WORK/trial-port.log" 2>&1; then exit 1; fi
grep -Fq 'TRIAL_PORT должен быть целым числом' "$WORK/trial-port.log"

# wait_for_config_dns прекращает ожидание сразу при завершении watch_pid
(
  # shellcheck source=vm/common.sh
  . "$MOSDNS_LIB"
  "$REAL_SLEEP" 0 &
  dead_pid=$!
  wait "$dead_pid" || true
  mosdns_listener_verification_plan() {
    : > "$WORK/dead-watch-plan"
    return 1
  }
  start_ts=$(date +%s)
  if wait_for_config_dns 10 "$WORK/custom-listen.yaml" "$dead_pid" 2>"$WORK/dead-watch.log"; then
    fail "wait_for_config_dns должен завершиться ошибкой при смерти процесса"
  fi
  elapsed=$(( $(date +%s) - start_ts ))
  [ ! -e "$WORK/dead-watch-plan" ] || fail "запрошен план проверки для завершившегося процесса"
  [ "$elapsed" -lt 3 ] || fail "wait_for_config_dns ждал слишком долго ($elapsed с) после смерти процесса"
  grep -Fq "процесс mosdns ($dead_pid) завершился" "$WORK/dead-watch.log"
)

# prepare_openrc публикует откаченные скрипты v1 вместо прерванного v2,
# а для старого комплекта без openrc-run сохраняет запасную копию запускателя.
(
  prep=$WORK/openrc-prep
  mkdir -p "$prep/bin" "$prep/sbin" "$prep/lib" "$prep/run" "$prep/etc"
  cat > "$prep/bin/chown" <<'SH'
#!/bin/sh
exit 0
SH
  chmod +x "$prep/bin/chown"
  cp "$ROOT/config.yaml" "$prep/etc/config.yaml"

  setup_prep_kit() {
    local kind=$1
    rm -rf -- "$prep/run/.mosdns"* "$prep/sbin/.mosdns-upgrade.pending"*
    rm -f -- "$prep/run/mosdns-ctl" "$prep/run/common.sh" "$prep/run/start-mosdns.py" "$prep/run/prepare-cache.py" "$prep/run/config.yaml"
    cp "$ROOT/vm/mosdns-ctl.sh" "$prep/sbin/mosdns-ctl"
    printf '\n# v2 marker\n' >> "$prep/sbin/mosdns-ctl"
    chmod +x "$prep/sbin/mosdns-ctl"
    cp "$ROOT/vm/common.sh" "$prep/lib/common.sh"
    cp "$ROOT/vm/mosdns_kit.py" "$prep/lib/mosdns_kit.py"
    printf '\n# v2 marker\n' >> "$prep/lib/common.sh"
    printf '\n# v2 marker\n' >> "$prep/lib/mosdns_kit.py"
    printf '#!/usr/bin/env python3\n# v2 marker\n' > "$prep/lib/start-mosdns.py"
    printf '#!/usr/bin/env python3\n# v2 marker\n' > "$prep/lib/prepare-cache.py"

    local snap="$prep/sbin/.mosdns-upgrade.pending"
    mkdir -p "$snap"
    printf '6\n' > "$snap/count"
    printf '%s' "$prep/sbin/mosdns-ctl" > "$snap/path-1"
    cp "$ROOT/vm/mosdns-ctl.sh" "$snap/orig-1"
    if [ "$kind" = legacy ]; then
      sed 's/openrc-run/legacy-run/g' "$snap/orig-1" > "$snap/orig-1.tmp" && mv -f "$snap/orig-1.tmp" "$snap/orig-1"
    fi
    printf '\n# v1 marker\n' >> "$snap/orig-1"
    printf '%s' "$prep/lib/common.sh" > "$snap/path-2"
    cp "$ROOT/vm/common.sh" "$snap/orig-2"
    printf '\n# v1 marker\n' >> "$snap/orig-2"
    printf '%s' "$prep/lib/start-mosdns.py" > "$snap/path-3"
    printf '#!/usr/bin/env python3\n# v1 marker\n' > "$snap/orig-3"
    printf '%s' "$prep/lib/prepare-cache.py" > "$snap/path-4"
    printf '#!/usr/bin/env python3\n# v1 marker\n' > "$snap/orig-4"
    printf '%s' "$prep/etc/config.yaml" > "$snap/path-5"
    cp "$ROOT/config.yaml" "$snap/orig-5"
    printf '%s' "$prep/lib/mosdns_kit.py" > "$snap/path-6"
    cp "$ROOT/vm/mosdns_kit.py" "$snap/orig-6"
    printf '\n# v1 marker\n' >> "$snap/orig-6"
  }

  setup_prep_kit modern
  PATH="$prep/bin:$WORK/bin:$PATH" MOSDNS_DIR="$prep/etc" MOSDNS_SBIN_DIR="$prep/sbin" \
    MOSDNS_LIB_DIR="$prep/lib" MOSDNS_PENDING_ROOT="$prep/sbin" OPENRC_RUNTIME="$prep/run" \
    MOSDNS_LIB="$prep/lib/common.sh" sh "$prep/sbin/mosdns-ctl" openrc-prepare
  grep -Fq '# v1 marker' "$prep/run/mosdns-ctl" || fail "prepare_openrc опубликовал неподтверждённый v2 mosdns-ctl"
  grep -Fq '# v1 marker' "$prep/run/common.sh" || fail "prepare_openrc опубликовал неподтверждённый v2 common.sh"
  grep -Fq '# v1 marker' "$prep/run/mosdns_kit.py" || fail "prepare_openrc опубликовал неподтверждённый v2 mosdns_kit.py"
  grep -Fq '# v1 marker' "$prep/run/start-mosdns.py" || fail "prepare_openrc опубликовал неподтверждённый v2 start-mosdns.py"
  grep -Fq '# v1 marker' "$prep/run/prepare-cache.py" || fail "prepare_openrc опубликовал неподтверждённый v2 prepare-cache.py"

  setup_prep_kit legacy
  PATH="$prep/bin:$WORK/bin:$PATH" MOSDNS_DIR="$prep/etc" MOSDNS_SBIN_DIR="$prep/sbin" \
    MOSDNS_LIB_DIR="$prep/lib" MOSDNS_PENDING_ROOT="$prep/sbin" OPENRC_RUNTIME="$prep/run" \
    MOSDNS_LIB="$prep/lib/common.sh" sh "$prep/sbin/mosdns-ctl" openrc-prepare
  grep -Fq '# v2 marker' "$prep/run/mosdns-ctl" || fail "prepare_openrc не сохранил запасной запускатель для старого комплекта"
  grep -Fq '# v2 marker' "$prep/run/mosdns_kit.py" || fail "prepare_openrc не сохранил запасной mosdns_kit.py для старого комплекта"
)

# hold_lock в start-mosdns.py не убивает здоровый mosdns, если ready_file не удалось создать
python3 -B - "$ROOT/vm/start-mosdns.py" <<'PY'
import importlib.util
import io
import os
import signal
import sys
import tempfile
import types
from pathlib import Path

sys.modules.setdefault("pwd", types.ModuleType("pwd"))
spec = importlib.util.spec_from_file_location("start_mosdns", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

mod.wait_for_load = lambda pidfd, fifo: True
killed = []
signal.pidfd_send_signal = lambda pidfd, sig: killed.append((pidfd, sig))

def fake_exit(code):
    raise SystemExit(code)

os._exit = fake_exit

with tempfile.TemporaryDirectory() as td:
    stage = Path(td) / "stage"
    stage.mkdir()
    missing_ready = Path(td) / "gone" / "loaded"
    stderr = io.StringIO()
    old_err = sys.stderr
    real_close = os.close
    sys.stderr = stderr
    os.close = lambda fd: None
    try:
        try:
            mod.hold_lock(-1, Path(td) / "fifo", stage, missing_ready)
        except SystemExit as exc:
            assert exc.code == 0, exc.code
    finally:
        os.close = real_close
        sys.stderr = old_err
    assert not killed, f"unexpected SIGKILL: {killed}"
    assert "ПРЕДУПРЕЖДЕНИЕ" in stderr.getvalue(), stderr.getvalue()
PY

# explain, status (.last-update + предупреждение о querylog) и flush (cache_main + cache_servfail)
(
  explain_lib=$WORK/explain-lib
  mkdir -p "$explain_lib"
  cp "$ROOT/vm/explain-domain.py" "$explain_lib/explain-domain.py"
  cat > "$WORK/config/extra-block.txt" <<'EOF'
ads.example
extra-ok.example
EOF
  cat > "$WORK/config/extra-allow.txt" <<'EOF'
extra-ok.example
EOF
  explain_out=$(MOSDNS_LIB_DIR="$explain_lib" ctl explain ads.example)
  printf '%s\n' "$explain_out" | grep -Fq 'BLOCKED_ADS' || fail "mosdns-ctl explain не распознал блокировку"
  explain_allow=$(MOSDNS_LIB_DIR="$explain_lib" ctl explain extra-ok.example --json)
  printf '%s\n' "$explain_allow" | grep -Fq '"ROUTE_FOREIGN"' || fail "mosdns-ctl explain не учёл extra-allow.txt"

  cat > "$WORK/bin/rc-service" <<'SH'
#!/bin/sh
echo " * status: started"
SH
  chmod +x "$WORK/bin/rc-service"
  printf 'domain:one.ru\n# comment\n\ndomain:two.ru\n' > "$WORK/config/lists/ru-domains.txt"
  : > "$WORK/config/lists/.last-update"
  touch -d '2026-01-02 03:04:00' "$WORK/config/lists/.last-update" 2>/dev/null || true
  printf 'export MOSDNS_QUERY_LOG=1\n' > "$MOSDNS_CONFD"
  status_out=$(ctl status)
  printf '%s\n' "$status_out" | grep -Fq 'журнал запросов включён' || fail "mosdns-ctl status не предупредил о включённом querylog"
  printf '%s\n' "$status_out" | grep -Eq 'ru-domains[[:space:]]+2 правил,' || fail "mosdns-ctl status неверно посчитал активные правила: $status_out"
  printf '# ADS_FILTER=off\n' > "$WORK/config/lists/ads-domains.txt"
  status_out=$(ctl status)
  printf '%s\n' "$status_out" | grep -Eq 'ads-domains[[:space:]]+ADS_FILTER=off' || fail "не показан выключенный фильтр"
  : > "$WORK/config/lists/ads-domains.txt"
  status_out=$(ctl status)
  printf '%s\n' "$status_out" | grep -Eq 'ads-domains[[:space:]]+0 правил,' || fail "пустой файл принят за отключение"

  cat > "$WORK/bin/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$WORK/curl-calls.log"
case "$*" in
  */cache_main/flush) printf '%s' "${MAIN_CODE:-200}" ;;
  */cache_servfail/flush) printf '%s' "${SERVFAIL_CODE:-200}"; exit "${SERVFAIL_EXIT:-0}" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$WORK/bin/curl"
  WORK="$WORK" ctl flush >/dev/null
  grep -Fq 'cache_main/flush' "$WORK/curl-calls.log" || fail "ctl flush не сбросил cache_main"
  grep -Fq 'cache_servfail/flush' "$WORK/curl-calls.log" || fail "ctl flush не сбросил cache_servfail"
  if WORK="$WORK" SERVFAIL_CODE=500 ctl flush >/dev/null 2>&1; then fail "flush принял HTTP 500 второго кеша"; fi
  if WORK="$WORK" SERVFAIL_EXIT=28 ctl flush >/dev/null 2>&1; then fail "flush проигнорировал таймаут"; fi
  if WORK="$WORK" MAIN_CODE=302 ctl flush >/dev/null 2>&1; then fail "flush принял редирект"; fi
  if WORK="$WORK" MAIN_CODE=404 ctl flush >/dev/null 2>&1; then fail "flush принял отсутствие cache_main"; fi
  WORK="$WORK" SERVFAIL_CODE=404 ctl flush >/dev/null
  if grep -qv '^-q ' "$WORK/curl-calls.log"; then fail "flush читает пользовательский curlrc"; fi

  # Docker-ограничение для querylog и флаг --for N
  if MOSDNS_CONFD=/etc/conf.d/mosdns RESTART_CMD=/usr/local/sbin/mosdns-restart ctl querylog on 2>"$WORK/docker-qlog.log"; then
    fail "querylog on должен отклоняться внутри Docker"
  fi
  grep -Fq 'Docker-контейнере' "$WORK/docker-qlog.log"

  qdir=$WORK/qlog-for
  mkdir -p "$qdir/bin" "$qdir/mosdns/generated" "$qdir/mosdns/conf.d" "$qdir/sbin"
  cp "$WORK/config/hosts-home.txt" "$qdir/mosdns/hosts-home.txt"
  cp "$ROOT/config.yaml" "$qdir/mosdns/config.yaml"
  cp -R "$ROOT/mosdns/conf.d/." "$qdir/mosdns/conf.d/"
  cat > "$qdir/bin/sleep" <<'SH'
#!/bin/sh
printf '%s\n' "$1" > "$QLOG_SLEEP_LOG"
exit 0
SH
  chmod +x "$qdir/bin/sleep"
  printf '# fixture\n#export MOSDNS_QUERY_LOG=1\n' > "$qdir/confd"
  if MOSDNS_DIR="$qdir/mosdns" MOSDNS_CONFD="$qdir/confd" MOSDNS_SBIN_DIR="$qdir/sbin" \
    PATH="$qdir/bin:$WORK/bin:$PATH" ctl querylog on --for 0 2>/dev/null; then
    fail "--for 0 должен отклоняться"
  fi
  QLOG_SLEEP_LOG="$qdir/sleep.log" MOSDNS_DIR="$qdir/mosdns" MOSDNS_CONFD="$qdir/confd" MOSDNS_SBIN_DIR="$qdir/sbin" \
    PATH="$qdir/bin:$WORK/bin:$PATH" ctl querylog on --for 5 > "$qdir/for.log" 2>&1
  grep -Fq 'автоотключение журнала запросов запланировано через 5 мин' "$qdir/for.log"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if grep -Fxq '#export MOSDNS_QUERY_LOG=1' "$qdir/confd"; then break; fi
    "$REAL_SLEEP" 0.2
  done
  grep -Fxq '#export MOSDNS_QUERY_LOG=1' "$qdir/confd" || fail "querylog --for не выключил журнал"
  [ "$(cat "$qdir/sleep.log")" = 300 ] || fail "ожидалась пауза 300 с для --for 5"
  if PATH="$qdir/bin:$WORK/bin:$PATH" MOSDNS_DIR="$qdir/etc" MOSDNS_CONF_D="$qdir/confd" \
    RESTART_CMD=true sh "$ROOT/vm/mosdns-ctl.sh" querylog on --for 01 >/dev/null 2>&1; then
    fail "querylog --for 01 должен отвергаться"
  fi

  # periodic-mosdns-update-lists: джиттер отключён (0) и детерминированный ненулевой
  cron_bin=$WORK/cron-bin
  mkdir -p "$cron_bin"
  cat > "$cron_bin/sleep" <<'SH'
#!/bin/sh
printf '%s\n' "$1" >> "$CRON_SLEEP_LOG"
SH
  cat > "$cron_bin/logger" <<'SH'
#!/bin/sh
cat >/dev/null
SH
  cat > "$cron_bin/update-stub" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$CRON_UPDATE_LOG"
SH
  chmod +x "$cron_bin/"*
  CRON_SLEEP_LOG="$WORK/cron-sleep-0" CRON_UPDATE_LOG="$WORK/cron-upd" \
    PATH="$cron_bin:$PATH" MOSDNS_CRON_JITTER_SEC=0 MOSDNS_UPDATE_CMD="$cron_bin/update-stub" \
    sh "$ROOT/vm/periodic-mosdns-update-lists"
  [ ! -s "$WORK/cron-sleep-0" ] || fail "при MOSDNS_CRON_JITTER_SEC=0 sleep не должен вызываться"
  grep -Fxq -- '--quiet' "$WORK/cron-upd" || fail "periodic-mosdns-update-lists не вызвал update-lists --quiet"

  CRON_SLEEP_LOG="$WORK/cron-sleep-n1" CRON_UPDATE_LOG="$WORK/cron-upd" \
    PATH="$cron_bin:$PATH" MOSDNS_CRON_JITTER_SEC=900 MOSDNS_JITTER_SEED=mosdns-1 MOSDNS_UPDATE_CMD="$cron_bin/update-stub" \
    sh "$ROOT/vm/periodic-mosdns-update-lists"
  CRON_SLEEP_LOG="$WORK/cron-sleep-n2" CRON_UPDATE_LOG="$WORK/cron-upd" \
    PATH="$cron_bin:$PATH" MOSDNS_CRON_JITTER_SEC=900 MOSDNS_JITTER_SEED=mosdns-2 MOSDNS_UPDATE_CMD="$cron_bin/update-stub" \
    sh "$ROOT/vm/periodic-mosdns-update-lists"
  d1=$(cat "$WORK/cron-sleep-n1")
  d2=$(cat "$WORK/cron-sleep-n2")
  [ -n "$d1" ] && [ -n "$d2" ] && [ "$d1" != "$d2" ] || fail "ожидался разный джиттер для двух узлов ($d1 vs $d2)"
)

printf 'Проверка переключателей и отката конфигурации пройдена.\n'
