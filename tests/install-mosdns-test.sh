#!/bin/bash
# Офлайн-тест установщика с реальным ZIP и подставными GitHub/OpenRC.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"
tests_use_trial_port

unset MOSDNS_VERSION MOSDNS_SHA256 REQUIRE_SHA256 MOSDNS_REPO GITHUB_API SERVICE

mkdir -p "$WORK/bin" "$WORK/target"
export TEST_RELEASE="$WORK/release.json" TEST_ARCHIVE="$WORK/mosdns.zip"
export RESTART_STATE="$WORK/restart-count" DOWNLOAD_STATE="$WORK/downloaded"
cat "$ROOT/vm/common.sh" "$ROOT/tests/fixtures/mock-trial-mosdns.sh" > "$WORK/common.sh"
cp "$ROOT/vm/mosdns_kit.py" "$WORK/mosdns_kit.py"
export MOSDNS_LIB="$WORK/common.sh" MOSDNS_BIN="$WORK/target/mosdns" MOSDNS_DIR="$WORK/etc"
export MOSDNS_STATE_DIR="$WORK/state" MOSDNS_LOG_DIR="$WORK/log" MAINTENANCE_LOCK="$WORK/lock"
export CHECK_PORT=15553 REAL_SLEEP REAL_MV
export MOCK_CONFIG_CONV="$ROOT/tests/fixtures/mosdns-config-conv.py"
REAL_SLEEP=$(command -v sleep)
REAL_MV=$(command -v mv)
mkdir -p "$MOSDNS_DIR/conf.d" "$MOSDNS_DIR/lists" "$MOSDNS_DIR/generated"
cp "$ROOT/config.yaml" "$MOSDNS_DIR/"
cp "$ROOT/mosdns/conf.d/"*.yaml "$MOSDNS_DIR/conf.d/"
cp "$ROOT/mosdns/"*.txt "$MOSDNS_DIR/"
cp "$ROOT/mosdns/lists/"*.txt "$MOSDNS_DIR/lists/"

cat > "$WORK/bin/curl" <<'SH'
#!/bin/sh
[ "${RELEASE_OFFLINE:-}" != 1 ] || exit 1
while [ "$#" -gt 3 ]; do shift; done
[ "$2" = -o ] || exit 2
case "$1" in
  https://api.github.com/*/releases/tags/*) cp "$TEST_RELEASE" "$3" ;;
  https://api.github.com/*/releases\?*) jq -s '.' "$TEST_RELEASE" > "$3" ;;
  https://example.invalid/mosdns.zip) touch "$DOWNLOAD_STATE"; cp "$TEST_ARCHIVE" "$3" ;;
  *) exit 2 ;;
esac
SH
cat > "$WORK/bin/mv" <<'SH'
#!/bin/sh
if [ "${PUBLISH_SCENARIO:-}" = interrupt ] &&
   [ "${2:-}" = "$MOSDNS_BIN.pending" ] && [ "${3:-}" = "$MOSDNS_BIN.prev.pending" ]; then
  while [ ! -s "$INSTALL_PID_FILE" ]; do "$REAL_SLEEP" 0.05; done
  "$REAL_MV" "$@" || exit 1
  kill -KILL "$(cat "$INSTALL_PID_FILE")"
  exit 0
fi
exec "$REAL_MV" "$@"
SH
cat > "$WORK/bin/rc-service" <<'SH'
#!/bin/sh
case "$2" in
  status) exit 0 ;;
  restart)
    if [ "${CHECK_BINARY_LOCK:-}" = 1 ]; then
      # shellcheck source=/dev/null
      . "$MOSDNS_LIB"
      recover_binary_before_start || exit 1
    fi
    count=$(cat "$RESTART_STATE")
    printf '%s\n' "$((count + 1))" > "$RESTART_STATE"
    if [ "${RESTART_SCENARIO:-}" = interrupt ]; then
      while [ ! -s "$INSTALL_PID_FILE" ]; do "$REAL_SLEEP" 0.05; done
      kill -KILL "$(cat "$INSTALL_PID_FILE")"
      exit 1
    fi
    [ "${RESTART_SCENARIO:-}" != always-fail ] || exit 1
    [ "$count" -ne 0 ] || [ "${RESTART_SCENARIO:-}" != fail ] ;;
  *) exit 2 ;;
esac
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
status=NOERROR
if [ "${DNS_SCENARIO:-}" = servfail ] && [ "$(cat "$RESTART_STATE")" = 1 ]; then
  status=SERVFAIL
fi
case "${DNS_SCENARIO:-}:$(cat "$RESTART_STATE"): $* " in
  'tcp-fail:1: '*'+tcp '*) exit 9 ;;
esac
printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 100\n' "$status"
SH
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/getent"
cp "$WORK/bin/getent" "$WORK/bin/chown"
cp "$WORK/bin/getent" "$WORK/bin/sleep"
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*)
    if ! command -v flock >/dev/null 2>&1; then
      cp "$WORK/bin/getent" "$WORK/bin/flock"
    fi ;;
esac
printf '#!/bin/sh\nprintf "x86_64\\n"\n' > "$WORK/bin/uname"
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"
if [ ! -e "$WORK/bin/flock" ]; then export CHECK_BINARY_LOCK=1; fi

make_archive() {
  python3 - "$TEST_ARCHIVE" "$1" "${2:-0}" <<'PY'
import sys
import zipfile

ver = sys.argv[2]
fail_start = sys.argv[3] == "1"
body = (
    "#!/bin/sh\n"
    'if [ "${1:-}:${2:-}" = config:conv ]; then\n'
    '  exec python3 -B "$MOCK_CONFIG_CONV" "$4" "$6"\n'
    'fi\n'
    'if [ "$1" = start ]; then\n'
    + ('  exit 1\n' if fail_start else '  while :; do "$REAL_SLEEP" 0.1; done\n')
    + 'fi\n'
    '[ "$1" = version ] || exit 2\n'
    f"printf '%s\\n' '{ver}'\n"
)
with zipfile.ZipFile(sys.argv[1], "w") as archive:
    archive.writestr("mosdns", body)
PY
}

make_release() {
  jq -n --arg digest "$1" '{
    tag_name: "v5.3.4", prerelease: false, draft: false, assets: [{
      name: "mosdns-linux-amd64.zip", browser_download_url: "https://example.invalid/mosdns.zip",
      digest: $digest
    }]
  }' > "$TEST_RELEASE"
}

install_test() { sh "$ROOT/vm/install-mosdns.sh" "$@"; }
old_version() { [ "$("$MOSDNS_BIN" version)" = v5.3.40 ]; }
prepare() {
  cat > "$MOSDNS_BIN" <<'SH'
#!/bin/sh
if [ "${1:-}:${2:-}" = config:conv ]; then
  exec python3 -B "$MOCK_CONFIG_CONV" "$4" "$6"
fi
printf 'v5.3.40\n'
SH
  chmod +x "$MOSDNS_BIN"
  printf '0\n' > "$RESTART_STATE"
}

prepare
make_archive v5.3.4-0-g1234567
digest=$(sha256sum "$TEST_ARCHIVE")
digest=${digest%% *}
make_release ''
if install_test; then exit 1; fi
[ ! -e "$DOWNLOAD_STATE" ]
old_version

make_release "sha256:$digest"
make_archive v5.2.0
if install_test --version v5.3.4; then exit 1; fi
old_version
bad_digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${bad_digest%% *}"
if install_test --version v5.3.4; then exit 1; fi
old_version

make_archive v5.3.4
python3 -B - "$TEST_ARCHIVE" <<'PY'
import sys
import warnings
import zipfile

with zipfile.ZipFile(sys.argv[1], "a") as archive:
    warnings.filterwarnings("ignore", message="Duplicate name:")
    archive.writestr("mosdns", "# duplicate\n")
PY
digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${digest%% *}"
if install_test --version v5.3.4 --no-restart > "$WORK/duplicate.log" 2>&1; then
  echo "принят ZIP с двумя записями mosdns" >&2
  exit 1
fi
grep -Fq 'одна запись mosdns' "$WORK/duplicate.log"
old_version
[ "$(cat "$RESTART_STATE")" = 0 ]

for candidate in v5.3.4-rc.1 v5.3.4-1-g1234567 v5.3.4-0-g1234567-dirty; do
  make_archive "$candidate"
  digest=$(sha256sum "$TEST_ARCHIVE")
  make_release "sha256:${digest%% *}"
  if install_test --version v5.3.4 --no-restart; then
    echo "за стабильный релиз принят $candidate" >&2
    exit 1
  fi
  old_version
  [ "$(cat "$RESTART_STATE")" = 0 ]
done

# Предварительная сборка на диске не должна мешать установке стабильной.
prepare
printf '#!/bin/sh\nprintf "v5.3.4-rc.1\\n"\n' > "$MOSDNS_BIN"
make_archive v5.3.4
digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${digest%% *}"
install_test --version v5.3.4 --no-restart
[ "$("$MOSDNS_BIN" version)" = v5.3.4 ]
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.4-rc.1 ]

make_archive v5.3.4-0-g1234567 1
digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${digest%% *}"
prepare
if install_test; then exit 1; fi
[ "$(cat "$RESTART_STATE")" = 0 ]
old_version

make_archive v5.3.4-0-g1234567
digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${digest%% *}"
prepare
# Без читаемой конфигурации нельзя перезапускать работающую службу даже один раз.
mv "$MOSDNS_DIR/config.yaml" "$WORK/saved-config.yaml"
for kind in missing directory; do
  if [ "$kind" = directory ]; then mkdir "$MOSDNS_DIR/config.yaml"; fi
  if install_test > "$WORK/config-error.log" 2>&1; then
    echo "пропущен пробный запуск ($kind)" >&2
    exit 1
  fi
  grep -Fq 'config.yaml для пробного запуска' "$WORK/config-error.log"
  [ "$(cat "$RESTART_STATE")" = 0 ]
  [ ! -e "$MOSDNS_BIN.pending" ]
  old_version
done
rmdir "$MOSDNS_DIR/config.yaml"
MOSDNS_BIN="$WORK/target/first-install" install_test --no-restart
[ "$("$WORK/target/first-install" version)" = v5.3.4-0-g1234567 ]
[ "$(cat "$RESTART_STATE")" = 0 ]
mv "$WORK/saved-config.yaml" "$MOSDNS_DIR/config.yaml"
printf '#!/bin/sh\nprintf "v5.3.39\n"\n' > "$MOSDNS_BIN.prev"
chmod +x "$MOSDNS_BIN.prev"
if RESTART_SCENARIO=fail install_test; then exit 1; fi
[ "$(cat "$RESTART_STATE")" = 2 ]
old_version
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.39 ]

for scenario in servfail tcp-fail; do
  prepare
  if DNS_SCENARIO=$scenario install_test; then exit 1; fi
  [ "$(cat "$RESTART_STATE")" = 2 ]
  old_version
done

# Прерывание сразу после публикации кандидата оставляет полноценную копию
# для восстановления, даже если GitHub при следующем запуске недоступен.
prepare
export INSTALL_PID_FILE="$WORK/install-pid"
interrupt_install() {
  rm -f -- "$INSTALL_PID_FILE"
  RESTART_SCENARIO=interrupt sh "$ROOT/vm/install-mosdns.sh" > "$WORK/interrupted.log" 2>&1 &
  interrupted=$!
  printf '%s\n' "$interrupted" > "$INSTALL_PID_FILE"
  if wait "$interrupted"; then exit 1; fi
  [ "$(cat "$RESTART_STATE")" = 1 ]
  [ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
}
interrupt_install
[ -d "$MOSDNS_BIN.install-work" ]
if RELEASE_OFFLINE=1 install_test --no-restart > "$WORK/no-restart.log" 2>&1; then exit 1; fi
[ -f "$MOSDNS_BIN.pending/previous" ] || { printf 'Откат с --no-restart удалил снимок бинарника.\n' >&2; exit 1; }
[ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
[ "$(cat "$RESTART_STATE")" = 1 ]
grep -Fq 'повторите команду без --no-restart' "$WORK/no-restart.log"
if RELEASE_OFFLINE=1 RESTART_SCENARIO=always-fail install_test; then exit 1; fi
old_version
[ -f "$MOSDNS_BIN.pending/previous" ]
[ "$(cat "$RESTART_STATE")" = 2 ]
if RELEASE_OFFLINE=1 install_test; then exit 1; fi
old_version || { printf 'Не восстановлен прежний бинарник после прерывания установки.\n' >&2; exit 1; }
[ "$(cat "$RESTART_STATE")" = 3 ]
[ ! -e "$MOSDNS_BIN.pending" ]
[ ! -e "$MOSDNS_BIN.install-work" ]

# Тот же путь восстановления при запуске OpenRC. Активная подмена без
# разрешения на перезапуск блокирует запуск с ещё не готовым набором.
start_recovery() {
  # shellcheck disable=SC2016  # MOSDNS_LIB читается в дочерней оболочке.
  sh -c '. "$MOSDNS_LIB"; recover_binary_before_start'
}
prepare
interrupt_install
if [ "${CHECK_BINARY_LOCK:-}" = 1 ]; then
  rm -f -- "$MOSDNS_BIN.pending/.restart-ready"
  (
    exec 7>>"$MOSDNS_BIN.publish.flock"
    flock -n 7
    if start_recovery 7>&-; then exit 1; fi
  )
fi
start_recovery
old_version
[ ! -e "$MOSDNS_BIN.pending" ]

prepare
install_test v5.3.4
[ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.40 ]
[ "$(cat "$RESTART_STATE")" = 1 ]
install_test --version v5.3.4
[ "$(cat "$RESTART_STATE")" = 1 ]

# После подтверждения DNS повторный запуск сохраняет прежнюю версию в .prev
# до обращения к GitHub, без отката или перезапуска проверенного бинарника.
prepare
printf '#!/bin/sh\nprintf "v5.3.39\n"\n' > "$MOSDNS_BIN.prev"
legacy="${MOSDNS_BIN%/*}/.mosdns-install.legacy/confirmed"
mkdir -p "$legacy"
cp -p "$MOSDNS_BIN.prev" "$legacy/previous"
rm -f -- "$INSTALL_PID_FILE"
PUBLISH_SCENARIO=interrupt sh "$ROOT/vm/install-mosdns.sh" > "$WORK/confirmed.log" 2>&1 &
interrupted=$!
printf '%s\n' "$interrupted" > "$INSTALL_PID_FILE"
if wait "$interrupted"; then exit 1; fi
[ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
[ "$(cat "$RESTART_STATE")" = 1 ]
[ ! -e "$MOSDNS_BIN.pending" ]
[ -d "$MOSDNS_BIN.prev.pending" ]
[ -d "$MOSDNS_BIN.install-work" ]
if RELEASE_OFFLINE=1 install_test --no-restart; then exit 1; fi
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.40 ] || {
  printf 'После прерывания прежний бинарник не перенесён в .prev.\n' >&2
  exit 1
}
[ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
[ "$(cat "$RESTART_STATE")" = 1 ]
[ ! -e "$MOSDNS_BIN.prev.pending" ]
[ ! -e "$MOSDNS_BIN.install-work" ]
[ "$("$legacy/previous" version)" = v5.3.39 ]

# Если .prev недоступен для rename, установщик оставляет подтверждённый
# бинарник и сообщает путь к сохранённой предыдущей версии.
prepare
mv -fT "$MOSDNS_BIN.prev" "$WORK/previous-established"
mkdir "$MOSDNS_BIN.prev"
install_test --version v5.3.4 > "$WORK/backup-warning" 2>&1
[ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
grep -Fq 'копия в' "$WORK/backup-warning"
[ "$("$MOSDNS_BIN.prev.pending/previous" version)" = v5.3.40 ]
if RELEASE_OFFLINE=1 install_test --no-restart > "$WORK/backup-conflict" 2>&1; then exit 1; fi
grep -Fq 'не удалось обновить' "$WORK/backup-conflict"
[ "$("$MOSDNS_BIN.prev.pending/previous" version)" = v5.3.40 ]
rmdir "$MOSDNS_BIN.prev"
if RELEASE_OFFLINE=1 install_test --no-restart; then exit 1; fi
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.40 ]
[ "$(cat "$RESTART_STATE")" = 1 ]
[ ! -e "$MOSDNS_BIN.prev.pending" ]

# Если прервалась уборка снимка после переноса прежнего бинарника, достаточно
# убрать его метаданные и сохранить уже опубликованную копию.
mkdir "$MOSDNS_BIN.prev.pending"
touch "$MOSDNS_BIN.prev.pending/.restart" "$MOSDNS_BIN.prev.pending/.restart-ready"
if RELEASE_OFFLINE=1 install_test --no-restart; then exit 1; fi
[ ! -e "$MOSDNS_BIN.prev.pending" ]
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.40 ]
[ "$(cat "$RESTART_STATE")" = 1 ]

# Временный каталог с чужим содержимым через симлинк не удаляется.
mkdir "$WORK/outside"
touch "$WORK/outside/sentinel"
if ln -s "$WORK/outside" "$MOSDNS_BIN.install-work" 2>/dev/null && [ -L "$MOSDNS_BIN.install-work" ]; then
  if install_test > "$WORK/work-conflict" 2>&1; then exit 1; fi
  grep -Fq 'необычный рабочий каталог' "$WORK/work-conflict"
  [ -L "$MOSDNS_BIN.install-work" ]
  [ -f "$WORK/outside/sentinel" ]
fi
printf 'Проверка установки и отката бинарника пройдена.\n'
