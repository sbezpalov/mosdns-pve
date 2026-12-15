#!/bin/bash
# Проверяем ранние отказы локального теста без загрузок и запуска DNS.
set -euo pipefail
unset KEEP PORT
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/tests" "$work/tmp"
export PATH="$work:$PATH"
cp "$root/tests/local-test.sh" "$work/tests/"
cat > "$work/tests/lib-python.sh" <<'SH'
tests_ensure_python3() {
  printf '%s\n' "$1" > "$PREFLIGHT_MARKER"
  return 1
}
SH
export PREFLIGHT_MARKER="$work/python.called"
# Страховка от реальной загрузки, если скрипт пропустит ошибку Python.
curl() { exit 97; }
export -f curl

check_failure() {
  local status=0
  bash "$work/tests/local-test.sh" > "$work/output" 2>&1 || status=$?
  if [ "$status" -ne 2 ]; then
    printf 'ожидался отказ подготовки с кодом 2, получен %s\n' "$status" >&2
    exit 1
  fi
}

TMPDIR="$work/missing" check_failure
[ ! -e "$PREFLIGHT_MARKER" ] || { echo 'после отказа mktemp началась подготовка Python' >&2; exit 1; }
for value in '65525' '65535' '0' '015353' '2+3' '-1' '655360000000000000000'; do
  PORT="$value" TMPDIR="$work/tmp" check_failure
  [ ! -e "$PREFLIGHT_MARKER" ] || { echo "принят PORT=$value" >&2; exit 1; }
done
for value in 1 65524; do
  PORT="$value" TMPDIR="$work/tmp" check_failure
  [ -s "$PREFLIGHT_MARKER" ] || { echo "отклонён PORT=$value" >&2; exit 1; }
  rm -f -- "$PREFLIGHT_MARKER"
done
TMPDIR="$work/tmp" check_failure
[ -s "$PREFLIGHT_MARKER" ] || { echo 'не выполнена проверка Python' >&2; exit 1; }
if compgen -G "$work/tmp/mosdns-local-test.*" >/dev/null; then
  echo 'после отказа Python остался временный каталог' >&2
  exit 1
fi
(
  # shellcheck source=tests/lib-python.sh
  . "$root/tests/lib-python.sh"
  check_python_precedence() {
    local PATH=$PATH saved
    mkdir "$work/stub" "$work/shim"
    printf '#!/bin/sh\nexit 41\n' > "$work/stub/python3"
    printf '#!/bin/sh\nexit 0\n' > "$work/stub/python"
    chmod +x "$work/stub/python3" "$work/stub/python"
    PATH="$work/stub:$work/shim:$PATH"
    tests_ensure_python3 "$work/shim"
    [ "$(command -v python3)" = "$work/shim/python3" ] || exit 1
    python3 -c 'import sys'
    saved=$PATH
    tests_ensure_python3 "$work/shim"
    [ "$PATH" = "$saved" ] || exit 1
  }
  check_python_precedence
  tests_find_python() { printf '%s\n' python; }
  original_path=$PATH
  touch "$work/not-a-dir"
  mkdir -p "$work/blocked/python3"
  for dest in "$work/not-a-dir/bin" "$work/blocked"; do
    if tests_ensure_python3 "$dest" 2>/dev/null; then
      echo 'ошибка создания python3 проигнорирована' >&2
      exit 1
    fi
    [ "$PATH" = "$original_path" ] || { echo 'после ошибки изменён PATH' >&2; exit 1; }
  done
  chmod() { return 1; }
  if tests_ensure_python3 "$work/no-exec"; then
    echo 'ошибка установки прав python3 проигнорирована' >&2
    exit 1
  fi
  [ "$PATH" = "$original_path" ] || exit 1
  unset -f chmod
  tests_ensure_python3 "$work/ready"
  [ "$(command -v python3)" = "$work/ready/python3" ] || exit 1
)
(
  # shellcheck disable=SC1090
  source <(sed -n '/^say() /p; /^expect() /,/^}/p; /^check_metrics() /,/^}/p' "$work/tests/local-test.sh")
  export API_PORT=15354
  unset -f curl
  cat > "$work/curl" <<'SH'
#!/bin/sh
[ "$1" = -q ] || exit 90
printf 'call\n' >> "$work/calls"
printf 'mosdns_cache_hit_total{tag="cache_main"} %s\n' "$hits"
printf 'mosdns_metrics_collector_query_total{name="main"} 2\n\n%s' "$code"
exit "$transfer"
SH
  chmod +x "$work/curl"
  export hits code transfer work
  for scenario in valid partial redirect zero; do
    PASS=0 FAIL=0 hits=1e+06 code=200 transfer=0
    : > "$work/calls"
    case $scenario in
      partial) transfer=18 ;;
      redirect) code=302 ;;
      zero) hits=0e+01 ;;
    esac
    check_metrics > "$work/metrics.log"
    [ "$(cat "$work/calls")" = call ] || exit 1
    case $scenario in
      valid) (( PASS == 3 && FAIL == 0 )) ;;
      zero) (( PASS == 2 && FAIL == 1 )) ;;
      *) (( PASS == 0 && FAIL == 1 )) ;;
    esac
  done
)
bash -eu -s "$work" <<'SH'
source <(sed -n '/^say() /p; /^listed_domain() /,/^}/p' "$1/tests/local-test.sh")
file=$1/domains
for rule in domain:ok.ru full:ok.ru; do
  echo "$rule" > "$file"
  listed_domain ok.ru "$file"
done
printf '%s\n' domain:okxru full:ok.ru.example > "$file"
if listed_domain ok.ru "$file"; then exit 1; fi
if (listed_domain ok.ru "$file.missing" || exit 0) > "$1/read-error" 2>&1; then exit 1; fi
grep -Fq 'FAIL' "$1/read-error"
SH
bash -eu -s "$work" <<'SH'
WORK=$1
source <(sed -n '/^say() /p; /^expect() /,/^}/p; /^check_query_log() /,/^}/p' "$WORK/tests/local-test.sh")
sleep() { :; }
q() {
  [ "$*" = '+short wb.home.arpa A' ] || return 2
  printf '%s\n' "$ip"
  return "$result"
}
check() {
  local PASS=0 FAIL=0 result=$2 ip=$3
  check_query_log "$1" > "$WORK/query.log" 2>&1
  (( PASS == $4 && FAIL == 1 - $4 ))
}
ip=10.10.10.2
check off 0 "$ip" 0
: > "$WORK/mosdns.log"
check off 0 "$ip" 1
check off 9 "$ip" 0
check off 0 '' 0
check on 0 "$ip" 0
echo '"qname": "wbXhome.arpa."' > "$WORK/mosdns.log"
check on 0 "$ip" 0
check off 0 "$ip" 0
echo '"qname": "wb.home.arpa."' > "$WORK/mosdns.log"
check on 0 "$ip" 1
check on 9 "$ip" 0
SH
bash -eu -s "$work" <<'SH'
source <(sed -n '/^say() /p; /^expect() /,/^}/p; /^check_absence() /,/^}/p' "$1/tests/local-test.sh")
q() {
  [ "$5" = +answer ] || return 2
  printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n' "$mock_code"
  if [ -n "$answer" ]; then printf '%s. 60 IN %s %s\n' "$1" "$2" "$answer"; fi
  return "$rc"
}
check() {
  local PASS=0 FAIL=0 mock_code=$2 answer=$3 rc=$4
  check_absence test.example "$1" > "$work_log"
  (( PASS == $5 && FAIL == 1 - $5 ))
}
work_log="$1/absence.log"
for type in A AAAA; do
  check "$type" NOERROR '' 9 0
  check "$type" SERVFAIL '' 0 0
  check "$type" '' '' 0 0
  check "$type" NOERROR '' 0 1
done
check AAAA NXDOMAIN '' 0 0
check AAAA NOERROR 2001:db8::1 0 0
check A NXDOMAIN '' 0 1
check A NOERROR 10.10.10.2 0 0
check A NOERROR 192.0.2.20 0 1
SH
bash -eu -s "$work" <<'SH'
WORK=$1 E=$1 PORT=15353 API_PORT=15354 MOSDNS_BIN=false PID=
source <(sed -n '/^status() /,/^}/p; /^start() {/,/^}/p' "$WORK/tests/local-test.sh")
render_listener_config() { printf 'udp %s 1\n' "$2" > "$4"; }
trial_ports_free() { [ -s "$1" ] && [ "$busy" = no ]; }
# Имитируем ответ от другого сервиса после завершения нашего процесса.
q() { printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n'; }
kill() { wait "$PID" 2>/dev/null || :; builtin kill "$@"; }
busy=yes
if start || [ -n "$PID" ]; then echo 'запуск при занятом порте' >&2; exit 1; fi
busy=no
if start || [ -z "$PID" ]; then echo 'ошибка проверки завершившегося процесса' >&2; exit 1; fi
SH
bash -eu -s "$work" <<'SH'
source <(sed -n '/^status() /,/^}/p' "$1/tests/local-test.sh")
q() {
  printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 10\n'
  return "$rc"
}
rc=9
if [ -n "$(status example.test A)" ]; then
  echo 'статус из прерванного ответа dig принят' >&2
  exit 1
fi
rc=0
[ "$(status example.test A)" = NOERROR ]
SH
bash -eu -s "$work" <<'SH'
WORK=$1 E=$1 PORT=15353 API_PORT=15354 MOSDNS_BIN=true PID=
source <(sed -n '/^status() /,/^}/p; /^start() {/,/^}/p' "$WORK/tests/local-test.sh")
render_listener_config() { printf 'udp %s 1\n' "$2" > "$4"; }
trial_ports_free() { return 0; }
kill() { [ "$1" = -0 ]; }
sleep() { :; }
q() {
  if [ ! -e "$WORK/first-probe" ]; then
    touch "$WORK/first-probe"
    printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n' "$first"
  else
    touch "$WORK/retry"
    printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 2\n' "$next"
  fi
}
check_start() {
  local first=$1 next=$2
  rm -f "$WORK/first-probe" "$WORK/retry"
  start "$3"
  wait "$PID"
  [ -e "$WORK/retry" ] || { echo "первый статус $first ошибочно подтвердил запуск ($3)" >&2; exit 1; }
}
check_start SERVFAIL NXDOMAIN normal
check_start REFUSED NOERROR normal
check_start NOERROR REFUSED acl
SH
# Прогон fallback имеет смысл только с подменённым резолвером и без кеша.
sed -n '/^say "== fallback:/,/^start ||/p' "$work/tests/local-test.sh" > "$work/fallback.sh"
mkdir -p "$work/etc/conf.d" "$work/state" "$work/etc/state"
printf 'working\n' > "$work/etc/conf.d/forward-local.yaml"
for scenario in missing stale ready; do
  case $scenario in
    stale)
      printf 'dead\n' > "$work/tests/forward-local.dead.yaml"
      mkdir "$work/state/busy.dump" ;;
    ready)
      rmdir "$work/state/busy.dump"
      touch "$work/state/old.dump" "$work/etc/state/old.dump" ;;
  esac
  status=0
  bash -u -s "$work" 2>"$work/fallback.log" <<'SH' || status=$?
WORK=$1 ROOT=$1 E=$1/etc
say() { :; }
start() { touch "$WORK/started"; }
. "$WORK/fallback.sh"
SH
  if [ "$scenario" = ready ]; then
    [ "$status" = 0 ] && [ -e "$work/started" ] || exit 1
    [ "$(cat "$work/etc/conf.d/forward-local.yaml")" = dead ] || exit 1
    [ ! -e "$work/state/old.dump" ] && [ ! -e "$work/etc/state/old.dump" ] || exit 1
  elif [ "$status" != 1 ] || [ -e "$work/started" ]; then
    echo "после ошибки подготовки fallback начался запуск ($scenario)" >&2
    exit 1
  fi
done
(
  cp "$root/tests/lib-python.sh" "$work/tests/"
  mkdir -p "$work/vm"
  cp "$root/vm/mosdns_kit.py" "$work/vm/"
  printf 'not a ZIP' > "$work/bad.zip"
  export work
  unset -f curl
  cat > "$work/curl" <<'SH'
#!/bin/sh
while [ "$#" -gt 3 ]; do shift; done
case "$1" in
  https://api.github.com/*) cp "$work/release.json" "$3" ;;
  https://example.invalid/release.zip) touch "$work/requested"; cp "$work/bad.zip" "$3" ;;
  *) exit 97 ;;
esac
SH
  chmod +x "$work/curl"
  for digest in missing "sha256:$(sha256sum < "$work/bad.zip" | cut -d' ' -f1)"; do
    jq -n --arg digest "$digest" '[{tag_name:"v5.3.4", prerelease:false, draft:false,
      assets:(["amd64","arm64"] | map({name:("mosdns-linux-" + . + ".zip"),
        browser_download_url:"https://example.invalid/release.zip",digest:$digest}))}]' > "$work/release.json"
    TMPDIR="$work/tmp" check_failure
    if [ "$digest" = missing ]; then
      [ ! -e "$work/requested" ] || exit 1
    else
      [ -e "$work/requested" ] || exit 1
      grep -Fq 'ОШИБКА:' "$work/output"
    fi
  done
)
echo 'Подготовка, запуск и проверка метрик локального теста пройдены.'
