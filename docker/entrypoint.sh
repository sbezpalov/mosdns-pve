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

interval=${UPDATE_LISTS_INTERVAL:-86400}
case "$interval" in
  *[!0-9]*) die "UPDATE_LISTS_INTERVAL должен быть числом секунд" ;;
esac

lock_startup || die "не удалось получить блокировку запуска"
recover_kit_before_start
/usr/local/sbin/mosdns-apply-params

if [ -e /etc/mosdns/state ] && [ ! -L /etc/mosdns/state ]; then
  die "/etc/mosdns/state должен быть ссылкой на /var/lib/mosdns"
fi
ln -sfn /var/lib/mosdns /etc/mosdns/state
/usr/local/sbin/mosdns-ctl gen-ptr
unlock_startup

pidfile=${MOSDNS_PIDFILE:-/run/mosdns/mosdns.pid}
runtime_config_dir=$(mktemp -d "$(dirname -- "$pidfile")/.mosdns-config.XXXXXX")
runtime_config=$runtime_config_dir/config.yaml
rm -f -- "$pidfile" "$pidfile.tmp"
updater_pid=
child=

cleanup() {
  trap '' TERM INT
  if [ -n "$updater_pid" ]; then
    kill -TERM "$updater_pid" 2>/dev/null || true
    wait "$updater_pid" 2>/dev/null || true
  fi
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  rm -f -- "$pidfile" "$pidfile.tmp"
  rm -rf -- "$runtime_config_dir"
}
trap cleanup EXIT
trap 'exit 0' TERM INT

if [ "$interval" -gt 0 ]; then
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
  ) &
  updater_pid=$!
fi

printf '%s\n' "mosdns: uid $(id -u), API только 127.0.0.1:9099" >&2

while :; do
  lock_startup || die "не удалось получить блокировку запуска"
  recover_kit_before_start
  /usr/local/sbin/mosdns-apply-params --recover
  recover_lists_before_start
  cp "$MOSDNS_DIR/config.yaml" "$runtime_config"
  mosdns_api_loopback "$runtime_config" || die 'API mosdns должен слушать только 127.0.0.1:9099'
  python3 -B /usr/local/lib/mosdns/prepare-cache.py "$MOSDNS_DIR" "$runtime_config"
  python3 -B /usr/local/lib/mosdns/start-mosdns.py "$MOSDNS_BIN" "$MOSDNS_DIR" "$runtime_config" &
  child=$!
  unlock_startup
  printf '%s\n' "$child" > "$pidfile.tmp"
  mv -f "$pidfile.tmp" "$pidfile"
  wait "$child" || true
  child=
  rm -f -- "$pidfile"
  sleep 1
done
