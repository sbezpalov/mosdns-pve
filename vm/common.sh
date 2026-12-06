# shellcheck shell=sh
# Общие функции для mosdns-update-lists, mosdns-ctl, mosdns-install (POSIX sh, busybox ash).
# Подключается через `. /usr/local/lib/mosdns/common.sh`.

MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_BIN=${MOSDNS_BIN:-/usr/local/bin/mosdns}
MOSDNS_STATE_DIR=${MOSDNS_STATE_DIR:-/var/lib/mosdns}
MOSDNS_LOG_DIR=${MOSDNS_LOG_DIR:-/var/log/mosdns}
TRIAL_PORT=${TRIAL_PORT:-15353}
MAINTENANCE_LOCK=${MAINTENANCE_LOCK:-/run/mosdns-maintenance.flock}

log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

# need_cmd cmd... — проверка наличия утилит.
need_cmd() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "не найдена команда '$c'"
  done
}

lock_maintenance() {
  need_cmd flock
  mkdir -p "$(dirname "$1")"
  if [ ! -e "$1" ] && [ ! -L "$1" ]; then
    (umask 077; : >> "$1")
  fi
  chmod 0600 "$1" 2>/dev/null || true
  exec 9>>"$1"
  flock -n 9 || die "не удалось получить блокировку обслуживания ($1)"
}

# copy_tree SRC DST — копия «живого» дерева конфигурации для пробного запуска
# (без каталога state и служебных .update.*).
copy_tree() {
  src=$1
  dst=$2
  mkdir -p "$dst/lists" "$dst/generated" "$dst/state" "$dst/conf.d" || return 1
  cp -f "$src/config.yaml" "$dst/" || return 1
  cp -f "$src"/conf.d/*.yaml "$dst/conf.d/" || return 1
  for f in "$src"/*.txt "$src"/lists/*.txt "$src"/generated/*.txt; do
    [ -e "$f" ] || continue
    relative=${f#"$src"/}
    cp -f "$f" "$dst/$relative" || return 1
  done
}

# render_listener_config CONFIG DNS_PORT API_PORT — переназначает порты копии.
render_listener_config() {
  sed -E -e "s|(listen:[[:space:]]*)[\"']?[^\"'#[:space:]]+[\"']?|\\1\"127.0.0.1:$2\"|g" \
         -e "s|(http:[[:space:]]*)[\"']?[^\"'#[:space:]]+[\"']?|\\1\"127.0.0.1:$3\"|g" "$1"
}

# dns_probe_endpoint — адрес и порт для UDP-пробы, разделённые пробелом.
dns_probe_endpoint() (
  cfg=${MOSDNS_DIR:-/etc/mosdns}/config.yaml
  listen=
  if [ -r "$cfg" ]; then
    listen=$(awk '
      /^[[:space:]]*-[[:space:]]*tag:/ {
        udp = ($0 ~ /tag:[[:space:]]*["\047]?udp_server["\047]?([[:space:]#]|$)/)
      }
      /^[[:space:]]*listen:[[:space:]]*/ {
        sub(/^[[:space:]]*listen:[[:space:]]*/, "")
        sub(/[[:space:]]*(#.*)?$/, "")
        gsub(/["\047]/, "")
        if (first == "") first = $0
        if (udp) { print; found = 1; exit }
      }
      END { if (!found) print first }
    ' "$cfg") || exit 1
  fi
  port=53
  case "$listen" in
    \[*\]:*)
      host=${listen#\[}
      host=${host%%\]:*}
      port=${listen##*:}
      ;;
    *:*)
      host=${listen%:*}
      port=${listen##*:}
      ;;
    *)
      host=$listen
      ;;
  esac
  case "$host" in
    ''|0.0.0.0) host=127.0.0.1 ;;
    ::|\[::\]) host=::1 ;;
  esac
  case "$port" in
    ''|*[!0-9]*) port=53 ;;
  esac
  printf '%s %s\n' "$host" "$port"
)

dns_probe_target() {
  endpoint=$(dns_probe_endpoint) || return 1
  printf '%s\n' "${endpoint% *}"
}

# Успешный DNS-ответ в локальной зоне, включая отсутствие имени.
dns_healthy() {
  probe_host=${2:-127.0.0.1}
  dns_answer=$(dig +time=1 +tries=1 +noall +comments -p "$1" "@$probe_host" probe.home.arpa A 2>/dev/null) \
    || return 1
  printf '%s\n' "$dns_answer" | grep -Eq 'status: (NOERROR|NXDOMAIN),'
}

wait_for_dns() {
  attempts=$2
  probe_host=${3:-127.0.0.1}
  while [ "$attempts" -gt 0 ]; do
    dns_healthy "$1" "$probe_host" && return 0
    attempts=$((attempts - 1))
    [ "$attempts" -eq 0 ] || sleep 1
  done
  return 1
}

# wait_for_config_dns ATTEMPTS — проверяет действующий адрес и порт, с переопределением CHECK_PORT.
wait_for_config_dns() {
  endpoint=$(dns_probe_endpoint) || return 1
  wait_for_dns "${CHECK_PORT:-${endpoint##* }}" "$1" "${endpoint% *}"
}

# trial_start DIR — запускает mosdns на 127.0.0.1:$TRIAL_PORT с копией конфигурации
# из DIR и проверяет, что сервер поднялся и отвечает. Возврат 0 — всё в порядке.
trial_start() (
  dir=$1
  port=$TRIAL_PORT
  api=$((port + 1))
  render_listener_config "$dir/config.yaml" "$port" "$api" > "$dir/config.trial.yaml" || exit 1
  grep -Fq "listen: \"127.0.0.1:$port\"" "$dir/config.trial.yaml" || {
    log "не удалось переназначить listen в пробной конфигурации"
    exit 1
  }
  grep -Fq "http: \"127.0.0.1:$api\"" "$dir/config.trial.yaml" || {
    log "не удалось переназначить api.http в пробной конфигурации"
    exit 1
  }
  "$MOSDNS_BIN" start -c "$dir/config.trial.yaml" -d "$dir" > "$dir/trial.log" 2>&1 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  ok=0
  i=0
  while [ "$i" -lt 15 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    if dns_healthy "$port" && kill -0 "$pid" 2>/dev/null; then
      ok=1
      break
    fi
    sleep 1
    i=$((i + 1))
  done
  if [ "$ok" -ne 1 ]; then
    log "пробный запуск не удался; последние строки журнала:"
    tail -n 15 "$dir/trial.log" >&2 || true
    exit 1
  fi
)
