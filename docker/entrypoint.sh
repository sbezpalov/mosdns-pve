#!/bin/sh
# Первый проход готовит тома. Tini и mosdns работают с одним UID после подготовки.
set -eu

if [ "$(id -u)" -eq 0 ]; then
  mkdir -p /etc/mosdns /var/lib/mosdns /var/log/mosdns /run/mosdns
  owners=$(mktemp)
  foreign=$(mktemp)
  trap 'rm -f -- "$owners" "$foreign"' EXIT
  pass=0
  while [ "$pass" -lt 32 ]; do
    # Без CAP_DAC_READ_SEARCH root не может спуститься в каталог 0700 другого UID:
    # временно передаём такие каталоги root, чтобы основной проход перенёс дерево целиком.
    find /etc/mosdns /var/lib/mosdns /var/log/mosdns /run/mosdns \
      -type d -user mosdns \( ! -perm -0005 -o \( -group root ! -perm -0050 \) \) -prune -o \
      -type d ! -user root ! -user mosdns \( ! -perm -0005 -o \( -group root ! -perm -0050 \) \) -perm -0500 -prune -print0 -o \
      -type d ! -user root \( ! -perm -0005 -o \( -group root ! -perm -0050 \) \) -prune -o \
      -type d -user root ! -perm -0500 -prune > "$foreign"
    [ -s "$foreign" ] || break
    xargs -0 -r chown -h -- root:root < "$foreign"
    pass=$((pass + 1))
  done
  # Закрытые каталоги пользователя mosdns, например остатки обновления списков, уже принадлежат службе.
  find /etc/mosdns /var/lib/mosdns /var/log/mosdns /run/mosdns \
    -type d -user mosdns \( ! -perm -0005 -o \( -group root ! -perm -0050 \) \) -prune -o \
    -type d ! -user root \( ! -perm -0005 -o \( -group root ! -perm -0050 \) \) -prune -print0 -o \
    -type d -user root ! -perm -0500 -prune -print0 -o \
    \( ! -user mosdns -o ! -group mosdns \) -print0 > "$owners"
  # Сначала передаём файлы, затем родительские каталоги, которые после chown могут стать закрытыми для root.
  LC_ALL=C sort -z -r -o "$owners" "$owners"
  xargs -0 -r chown -h -- mosdns:mosdns < "$owners"
  rm -f -- "$owners" "$foreign"
  trap - EXIT
  exec su-exec mosdns:mosdns /sbin/tini -- "$0" "$@"
fi

if [ "$$" -eq 1 ]; then
  exec /sbin/tini -- "$0" "$@"
fi

# Проверяем конфигурацию тем же бинарником, которым запускаем службу.
export MOSDNS_BIN=/usr/local/bin/mosdns
# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"
# shellcheck source=installer/remote/api-check.sh
. /usr/local/lib/mosdns/api-check.sh
# shellcheck source=docker/stock-config.sh
. /usr/local/lib/mosdns/stock-config.sh

interval=${UPDATE_LISTS_INTERVAL:-86400}
case "$interval" in
  *[!0-9]*) die "UPDATE_LISTS_INTERVAL должен быть числом секунд" ;;
esac

lock_startup || die "не удалось получить блокировку запуска"
recover_kit_for_start : retain
recovered_lists=0
recovered_binary=0

if [ -e /etc/mosdns/state ] && [ ! -L /etc/mosdns/state ]; then
  die "/etc/mosdns/state должен быть ссылкой на /var/lib/mosdns"
fi
ln -sfn /var/lib/mosdns /etc/mosdns/state
/usr/local/sbin/mosdns-apply-params --await-start
params_waiting=0
if [ -f "$MOSDNS_DIR/.mosdns-params.pending/startup" ]; then params_waiting=1; fi

rollback_startup_params() {
  log 'новые параметры Docker не прошли проверку запуска, восстанавливаем прежние'
  /usr/local/sbin/mosdns-apply-params --recover || die 'не удалось восстановить параметры Docker'
  params_waiting=0
  if [ ! -s "$MOSDNS_DIR/generated/ptr-home.txt" ] || [ ! -s "$MOSDNS_DIR/generated/local-names.txt" ]; then
    /usr/local/sbin/mosdns-ctl gen-ptr || die 'не удалось восстановить PTR'
  fi
}

if ! /usr/local/sbin/mosdns-ctl gen-ptr; then
  [ "$params_waiting" -eq 1 ] || die 'не удалось построить PTR'
  rollback_startup_params
fi

stock_waiting=0
rollback_stock_config() {
  restore_pending_kit || die "не удалось восстановить конфигурацию Docker из $kit_pending"
  stock_waiting=0
  recovered_kit=1
}

if [ "${MOSDNS_APPLY_PARAMS:-once}" != never ] && [ "$recovered_kit" -eq 0 ] &&
  try_lock_kit_publication && [ ! -e "$kit_pending" ] && [ ! -L "$kit_pending" ]; then
  stock_status=0
  publish_stock_config "$kit_pending" || stock_status=$?
  case "$stock_status" in
    0) stock_waiting=1 ;;
    1) ;;
    *)
      log 'не удалось записать штатную конфигурацию Docker'
      if [ -d "$kit_pending" ]; then rollback_stock_config; fi ;;
  esac
fi
if [ "$stock_waiting" -eq 0 ] && [ "$recovered_kit" -eq 0 ]; then exec 6>&-; fi

rollback_startup_changes() {
  [ "$stock_waiting" -eq 1 ] || [ "$params_waiting" -eq 1 ] || return 1
  if [ "$stock_waiting" -eq 1 ]; then
    log 'штатная конфигурация Docker не прошла проверку запуска, восстанавливаем прежнюю'
    rollback_stock_config
  fi
  if [ "$params_waiting" -eq 1 ]; then rollback_startup_params; fi
}

pidfile=${MOSDNS_PIDFILE:-/run/mosdns/mosdns.pid}
shutdown_flag=$pidfile.stopping
runtime_config_dir=$(mktemp -d "$(dirname -- "$pidfile")/.mosdns-config.XXXXXX")
runtime_config=$runtime_config_dir/config.yaml
rm -f -- "$pidfile" "$pidfile.tmp" "$shutdown_flag"
updater_pid=
child=

stop_mosdns() {
  [ -n "$child" ] || return 0
  kill -TERM "$child" 2>/dev/null || true
  for _ in 1 2 3; do
    kill -0 "$child" 2>/dev/null || break
    sleep 1
  done
  kill -KILL "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  child=
}

cleanup() {
  trap '' TERM INT
  : > "$shutdown_flag" 2>/dev/null || true
  if [ -n "$updater_pid" ]; then
    kill -TERM "$updater_pid" 2>/dev/null || true
    wait "$updater_pid" 2>/dev/null || true
  fi
  stop_mosdns
  rm -f -- "$pidfile" "$pidfile.tmp" "$shutdown_flag"
  rm -rf -- "$runtime_config_dir"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

start_updater() {
  (
    sleep_pid=
    update_pid=
    trap '
      trap "" TERM INT
      if [ -n "$sleep_pid" ]; then
        kill -TERM "$sleep_pid" 2>/dev/null || true
        wait "$sleep_pid" 2>/dev/null || true
      fi
      if [ -n "$update_pid" ]; then
        # Прерываем и оболочку обновлятора, и загрузчик, чтобы сработала очистка.
        kill -TERM "-$update_pid" 2>/dev/null || kill -TERM "$update_pid" 2>/dev/null || true
        wait "$update_pid" 2>/dev/null || true
      fi
      exit 0
    ' TERM INT

    run_update() {
      setsid /usr/local/sbin/mosdns-update-lists --quiet &
      update_pid=$!
      if wait "$update_pid"; then
        : > /var/lib/mosdns/.lists-initialized
      fi
      update_pid=
    }

    pause_updates() {
      sleep "$1" &
      sleep_pid=$!
      wait "$sleep_pid" || exit 0
      sleep_pid=
    }

    if [ ! -f /var/lib/mosdns/.lists-initialized ]; then
      i=0
      while [ "$i" -lt 15 ]; do
        if (startup_read_lock "$MOSDNS_DIR" && dns_healthy 53 127.0.0.1 udp &&
            dns_healthy 53 127.0.0.1 tcp); then
          run_update
          break
        fi
        pause_updates 1
        i=$((i + 1))
      done
    fi
    while true; do
      pause_updates "$interval"
      run_update
    done
  ) 5>&- &
  updater_pid=$!
}

printf '%s\n' "mosdns: uid $(id -u), API только 127.0.0.1:9099" >&2

prepare_mosdns_start() {
  cp "$MOSDNS_DIR/config.yaml" "$runtime_config" || return 1
  if ! mosdns_api_loopback "$runtime_config"; then
    log 'ОШИБКА: API mosdns должен слушать только 127.0.0.1:9099'
    return 1
  fi
  python3 -B /usr/local/lib/mosdns/prepare-cache.py "$MOSDNS_DIR" "$runtime_config" "$MOSDNS_BIN"
}

start_mosdns() {
  python3 -B /usr/local/lib/mosdns/start-mosdns.py "$MOSDNS_BIN" "$MOSDNS_DIR" "$runtime_config" "$@" 6>&- 8>&- &
  child=$!
  printf '%s\n' "$child" > "$pidfile.tmp"
  mv -f "$pidfile.tmp" "$pidfile"
}

verify_startup() {
  wait_for_mosdns_load "$child" "$1" || return 1
  dns_plan=$(mosdns_listener_verification_plan "$runtime_config") || return 1
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$child" 2>/dev/null || return 1
    if probe_dns_plan "$dns_plan" >/dev/null &&
      dns_healthy 53 127.0.0.1 udp && dns_healthy 53 127.0.0.1 tcp &&
      mosdns_api_ok 3 && kill -0 "$child" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

while :; do
  lock_startup || die "не удалось получить блокировку запуска"
  # Снимок, восстановленный перед подстановкой параметров, повторно не применяем.
  if [ "$recovered_kit" -eq 0 ] && [ "$stock_waiting" -eq 0 ]; then recover_kit_for_start : retain; fi
  if [ "$params_waiting" -eq 0 ]; then /usr/local/sbin/mosdns-apply-params --recover; fi
  if [ "$recovered_lists" -eq 0 ]; then recover_lists_for_start retain; fi
  if ! prepare_mosdns_start; then
    rollback_startup_changes || die 'не удалось подготовить запуск mosdns'
    continue
  fi
  recovery_pending=$((recovered_kit + recovered_lists))
  if [ "$params_waiting" -eq 1 ] || [ "$stock_waiting" -eq 1 ] || [ "$recovery_pending" -gt 0 ]; then
    start_check=$(mktemp -d "$runtime_config_dir/.start.XXXXXX")
    start_mosdns --ready-file "$start_check/loaded"
    if verify_startup "$start_check/loaded" &&
      { [ "$params_waiting" -eq 0 ] || /usr/local/sbin/mosdns-apply-params --accept-start; }; then
      params_waiting=0
      if [ "$stock_waiting" -eq 1 ]; then
        retire_pending_kit || die "не удалось убрать снимок $kit_pending"
        stock_waiting=0
        log 'штатная конфигурация Docker обновлена и проверена'
      fi
      if [ "$recovery_pending" -gt 0 ]; then retire_startup_recovery; fi
    else
      stop_mosdns
      rm -f -- "$pidfile"
      if rollback_startup_changes; then
        rm -rf -- "$start_check"
        continue
      fi
      log 'запуск Docker не подтвердил восстановление, снимки сохранены'
    fi
    rm -rf -- "$start_check"
  else
    start_mosdns
  fi
  unlock_startup
  exec 6>&- 8>&-
  recovered_kit=0
  recovered_lists=0
  if [ -n "$child" ]; then
    if [ "$interval" -gt 0 ] && [ -z "$updater_pid" ]; then start_updater; fi
    wait "$child" || true
    child=
    rm -f -- "$pidfile"
  fi
  sleep 1
done
