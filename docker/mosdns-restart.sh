#!/bin/sh
# Перезапуск процесса mosdns без остановки контейнера.
# Вызывается из mosdns-ctl и mosdns-update-lists (RESTART_CMD).
set -eu

MOSDNS_BIN=/usr/local/bin/mosdns
# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"

mosdns_api_loopback "$MOSDNS_DIR/config.yaml" || die 'API mosdns должен слушать только 127.0.0.1:9099'

pidfile=${MOSDNS_PIDFILE:-/run/mosdns/mosdns.pid}
shutdown_flag=$pidfile.stopping
if [ -e "$shutdown_flag" ]; then
  printf 'ОШИБКА: контейнер останавливается, перезапуск пропущен\n' >&2
  exit 1
fi
[ -r "$pidfile" ] || {
  printf 'ОШИБКА: нет pid-файла %s\n' "$pidfile" >&2
  exit 1
}
old_pid=$(cat "$pidfile")
case "$old_pid" in
  ''|*[!0-9]*)
    printf 'ОШИБКА: некорректный PID %s\n' "$old_pid" >&2
    exit 1
    ;;
esac
kill -TERM "$old_pid"

i=0
while [ "$i" -lt 15 ]; do
  if [ -e "$shutdown_flag" ]; then
    printf 'ОШИБКА: контейнер останавливается, перезапуск прерван\n' >&2
    exit 1
  fi
  if ! kill -0 "$old_pid" 2>/dev/null && [ -r "$pidfile" ]; then
    new_pid=$(cat "$pidfile" 2>/dev/null || true)
    case "$new_pid" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$new_pid" != "$old_pid" ] && kill -0 "$new_pid" 2>/dev/null; then
          exit 0
        fi
        ;;
    esac
  fi
  sleep 1
  i=$((i + 1))
done

printf 'ОШИБКА: новый процесс mosdns не запустился после SIGTERM (%s)\n' "$old_pid" >&2
exit 1
