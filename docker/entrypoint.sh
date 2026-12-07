#!/bin/sh
# Первый проход готовит тома. Tini и mosdns работают с одним UID после подготовки.
set -eu

if [ "$(id -u)" -eq 0 ]; then
  mkdir -p /etc/mosdns /var/lib/mosdns /var/log/mosdns /run/mosdns
  owners=$(mktemp)
  trap 'rm -f -- "$owners"' EXIT
  # Закрытые каталоги пользователя mosdns, например остатки обновления списков, уже принадлежат службе.
  find /etc/mosdns /var/lib/mosdns /var/log/mosdns /run/mosdns \
    -type d -user mosdns ! -perm -0005 -prune -o \
    \( ! -user mosdns -o ! -group mosdns \) -print0 > "$owners"
  # Сначала передаём файлы, затем родительские каталоги, которые после chown могут стать закрытыми для root.
  LC_ALL=C sort -z -r -o "$owners" "$owners"
  xargs -0 -r chown -h -- mosdns:mosdns < "$owners"
  rm -f -- "$owners"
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

interval=${UPDATE_LISTS_INTERVAL:-86400}
case "$interval" in
  *[!0-9]*) die "UPDATE_LISTS_INTERVAL должен быть числом секунд" ;;
esac

lock_startup || die "не удалось получить блокировку запуска"
recover_kit_before_start

if [ -e /etc/mosdns/state ] && [ ! -L /etc/mosdns/state ]; then
  die "/etc/mosdns/state должен быть ссылкой на /var/lib/mosdns"
fi
ln -sfn /var/lib/mosdns /etc/mosdns/state
/usr/local/sbin/mosdns-apply-params --await-start
params_waiting=0
if [ -f "$MOSDNS_DIR/.mosdns-params.pending/startup" ]; then params_waiting=1; fi

rollback_startup_params() {
  log 'новые параметры Docker не прошли проверку запуска, восстанавливаем прежние'
  /usr/local/sbin/mosdns-apply-params --recover
  params_waiting=0
  if [ ! -s "$MOSDNS_DIR/generated/ptr-home.txt" ]; then
    /usr/local/sbin/mosdns-ctl gen-ptr
  fi
}

if ! /usr/local/sbin/mosdns-ctl gen-ptr; then
  [ "$params_waiting" -eq 1 ] || die 'не удалось построить PTR'
  rollback_startup_params
fi

pidfile=${MOSDNS_PIDFILE:-/run/mosdns/mosdns.pid}
runtime_config_dir=$(mktemp -d "$(dirname -- "$pidfile")/.mosdns-config.XXXXXX")
runtime_config=$runtime_config_dir/config.yaml
startup_ready=$runtime_config_dir/loaded
rm -f -- "$pidfile" "$pidfile.tmp"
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
  if [ -n "$updater_pid" ]; then
    kill -TERM "$updater_pid" 2>/dev/null || true
    wait "$updater_pid" 2>/dev/null || true
  fi
  stop_mosdns
  rm -f -- "$pidfile" "$pidfile.tmp"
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
  python3 -B /usr/local/lib/mosdns/prepare-cache.py "$MOSDNS_DIR" "$runtime_config"
}

start_mosdns() {
  python3 -B /usr/local/lib/mosdns/start-mosdns.py "$MOSDNS_BIN" "$MOSDNS_DIR" "$runtime_config" "$@" &
  child=$!
  printf '%s\n' "$child" > "$pidfile.tmp"
  mv -f "$pidfile.tmp" "$pidfile"
}

wait_for_parameter_start() {
  # Помощник отводит по 30 секунд на разбор и загрузку файла.
  remaining=65
  while [ ! -f "$startup_ready" ]; do
    [ "$remaining" -gt 0 ] && kill -0 "$child" 2>/dev/null || return 1
    remaining=$((remaining - 1))
    sleep 1
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$child" 2>/dev/null || return 1
    if dns_healthy 53 127.0.0.1 udp && dns_healthy 53 127.0.0.1 tcp &&
      mosdns_api_ok 3 && kill -0 "$child" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

while :; do
  lock_startup || die "не удалось получить блокировку запуска"
  recover_kit_before_start
  if [ "$params_waiting" -eq 0 ]; then /usr/local/sbin/mosdns-apply-params --recover; fi
  recover_lists_before_start
  if ! prepare_mosdns_start; then
    [ "$params_waiting" -eq 1 ] || die 'не удалось подготовить запуск mosdns'
    rollback_startup_params
    continue
  fi
  if [ "$params_waiting" -eq 1 ]; then
    start_mosdns --ready-file "$startup_ready"
    if wait_for_parameter_start && /usr/local/sbin/mosdns-apply-params --accept-start; then
      params_waiting=0
    else
      stop_mosdns
      rm -f -- "$pidfile"
      rollback_startup_params
      continue
    fi
  else
    start_mosdns
  fi
  unlock_startup
  if [ "$interval" -gt 0 ] && [ -z "$updater_pid" ]; then start_updater; fi
  wait "$child" || true
  child=
  rm -f -- "$pidfile"
  sleep 1
done
