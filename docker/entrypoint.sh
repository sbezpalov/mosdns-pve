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

# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"

interval=${UPDATE_LISTS_INTERVAL:-86400}
case "$interval" in
  *[!0-9]*) die "UPDATE_LISTS_INTERVAL должен быть числом секунд" ;;
esac

/usr/local/sbin/mosdns-apply-params

if [ -e /etc/mosdns/state ] && [ ! -L /etc/mosdns/state ]; then
  die "/etc/mosdns/state должен быть ссылкой на /var/lib/mosdns"
fi
ln -sfn /var/lib/mosdns /etc/mosdns/state
/usr/local/sbin/mosdns-ctl gen-ptr

pidfile=${MOSDNS_PIDFILE:-/run/mosdns/mosdns.pid}
rm -f -- "$pidfile" "$pidfile.tmp"
stop=0
updater_pid=

shutdown() {
  stop=1
  if [ -n "$updater_pid" ]; then
    kill -TERM "$updater_pid" 2>/dev/null || true
    wait "$updater_pid" 2>/dev/null || true
  fi
  if [ -f "$pidfile" ]; then
    child_pid=$(cat "$pidfile" 2>/dev/null || true)
    if [ -n "$child_pid" ]; then
      kill -TERM "$child_pid" 2>/dev/null || true
      wait "$child_pid" 2>/dev/null || true
    fi
  fi
  rm -f -- "$pidfile" "$pidfile.tmp"
  exit 0
}
trap shutdown TERM INT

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
        if dig +time=1 +tries=1 +noall +comments @127.0.0.1 probe.home.arpa A 2>/dev/null | grep -Eq 'status: (NOERROR|NXDOMAIN),'; then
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

while [ "$stop" -eq 0 ]; do
  recover_lists_before_start
  python3 -B /usr/local/lib/mosdns/prepare-cache.py "$MOSDNS_DIR"
  /usr/local/bin/mosdns start -c /etc/mosdns/config.yaml -d /etc/mosdns &
  child=$!
  printf '%s\n' "$child" > "$pidfile.tmp"
  mv -f "$pidfile.tmp" "$pidfile"
  wait "$child" || true
  [ "$stop" -eq 0 ] || exit 0
  sleep 1
done
