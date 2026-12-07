#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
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
[ "${TRIAL_SCENARIO:-}" != fail ] || exit 1
# Пробный процесс не должен удерживать блокировку при гибели команды.
if ( : >&6 ) 2>/dev/null; then exit 1; fi
if ( : >&3 ) 2>/dev/null; then exit 1; fi
while :; do "$REAL_SLEEP" 0.1; done
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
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
if RESTART_SCENARIO=interrupt ctl aaaa block > "$WORK/interrupted-restart.log" 2>&1; then
  fail "прерванный перезапуск вернул успех"
fi
cmp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$aaaa"
[ -f "$pending/.restart" ]
if RESTART_SCENARIO=fail-always ctl recover; then fail "ошибка перезапуска подтвердила откат"; fi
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

# CRLF в hosts-home.txt: gen-ptr, lan on и lan off работают корректно
printf 'wb.home.arpa 10.10.10.2\r\n#lan: wb.lan 10.10.10.2\r\n' > "$MOSDNS_DIR/hosts-home.txt"
ctl gen-ptr
grep -Fxq '2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.' "$ptr"
ctl lan on
grep -Fxq 'wb.lan 10.10.10.2 #lan' "$MOSDNS_DIR/hosts-home.txt"
grep -Fxq 'lan #lan' "$MOSDNS_DIR/local-zones.txt"
ctl lan off
grep -Fxq '#lan: wb.lan 10.10.10.2' "$MOSDNS_DIR/hosts-home.txt"
grep -Fxq '#lan: lan' "$MOSDNS_DIR/local-zones.txt"

# querylog on / off
ctl querylog on
grep -Fxq 'export MOSDNS_QUERY_LOG=1' "$MOSDNS_CONFD"
ctl querylog off
grep -Fxq '#export MOSDNS_QUERY_LOG=1' "$MOSDNS_CONFD"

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

printf 'Проверка переключателей и отката конфигурации пройдена.\n'
