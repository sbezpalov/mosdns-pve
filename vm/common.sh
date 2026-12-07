# shellcheck shell=sh
# Общие функции для mosdns-update-lists, mosdns-ctl, mosdns-install (POSIX sh, busybox ash).
# Подключается через `. /usr/local/lib/mosdns/common.sh`.

MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_BIN=${MOSDNS_BIN:-/usr/local/bin/mosdns}
MOSDNS_STATE_DIR=${MOSDNS_STATE_DIR:-/var/lib/mosdns}
MOSDNS_LOG_DIR=${MOSDNS_LOG_DIR:-/var/log/mosdns}
MOSDNS_SBIN_DIR=${MOSDNS_SBIN_DIR:-/usr/local/sbin}
TRIAL_PORT=${TRIAL_PORT:-15353}
MAINTENANCE_LOCK=${MAINTENANCE_LOCK:-/run/mosdns-maintenance.flock}
pending_root=${MOSDNS_PENDING_ROOT:-$MOSDNS_SBIN_DIR}
kit_pending=$pending_root/.mosdns-upgrade.pending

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
  if [ "${2:-}" != upgrade ] && { [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; }; then
    if [ -d "$kit_pending" ] && [ ! -L "$kit_pending" ] && [ -f "$kit_pending/.switch" ]; then
      die "прервано переключение конфигурации; запустите mosdns-ctl recover для восстановления"
    fi
    die "прервано обновление комплекта; запустите mosdns-upgrade для восстановления"
  fi
}

try_lock_kit_publication() {
  exec 6>>"$kit_pending.flock" || return 1
  flock -n -E 75 6
}

# Блокировка чтения конфигурации остаётся у стартующего mosdns до загрузки входных файлов.
lock_startup() {
  startup_dir=${1:-$MOSDNS_DIR}
  mkdir -p -- "$startup_dir" || return 1
  if [ ! "$startup_dir/.startup.flock" -ef /proc/self/fd/5 ]; then
    exec 5>>"$startup_dir/.startup.flock" || return 1
  fi
  flock -w 35 5 || die "mosdns ещё загружает конфигурацию ($startup_dir/.startup.flock)"
}

# Удерживаем разделяемую блокировку во время проверки готовности.
startup_read_lock() {
  [ -f "$1/.startup.flock" ] || return 1
  exec 5<"$1/.startup.flock" || return 1
  flock -s -n 5
}

unlock_startup() {
  exec 5>&-
}

restart_with_cmd() {
  unlock_startup
  # Потомки OpenRC не должны удерживать блокировки обслуживающего процесса.
  # shellcheck disable=SC2086
  $RESTART_CMD 3>&- 5>&- 6>&- 7>&- 8>&- 9>&-
}

# save_snapshot_file КАТАЛОГ НОМЕР ПУТЬ
save_snapshot_file() {
  printf '%s' "$3" > "$1/path-$2" || return 1
  if [ -e "$3" ] || [ -L "$3" ]; then
    cp -pP "$3" "$1/orig-$2"
  else
    : > "$1/absent-$2"
  fi
}

restore_pending_kit() (
  lock_startup || exit 1
  [ -d "$kit_pending" ] && [ ! -L "$kit_pending" ] || exit 1
  rm -f -- "$kit_pending/.restart-ready" || exit 1
  IFS= read -r count < "$kit_pending/count" || exit 1
  case "$count" in ''|0*|*[!0-9]*) exit 1 ;; esac
  [ "${#count}" -le 5 ] || exit 1
  restored=1
  idx=0
  while [ "$idx" -lt "$count" ]; do
    idx=$((idx + 1))
    target=$(cat "$kit_pending/path-$idx" && printf '.') || { restored=0; continue; }
    target=${target%.}
    [ -n "$target" ] || { restored=0; continue; }
    original=$kit_pending/orig-$idx
    if [ -f "$original" ] || [ -L "$original" ]; then
      stage=$(mktemp -d "$(dirname -- "$target")/.mosdns-restore.XXXXXX") || { restored=0; continue; }
      cp -fpP "$original" "$stage/item" && mv -fT "$stage/item" "$target" || restored=0
      rm -rf -- "$stage"
    elif [ -f "$kit_pending/absent-$idx" ]; then
      rm -f -- "$target" || restored=0
    else
      restored=0
    fi
  done
  [ "$restored" -eq 1 ]
)

retire_pending_kit() (
  retired=$(mktemp -d "$pending_root/.mosdns-upgrade.retired.XXXXXX") || exit 1
  trap 'rm -rf -- "$retired"' EXIT
  mv -fT "$kit_pending" "$retired/snapshot"
)

restart_pending_kit() {
  : > "$kit_pending/.restart-ready" || return 1
  restart_with_cmd
}

mcp_commit_completed() {
  [ -s "$kit_pending/.mcp" ] && {
    cmp -s "$kit_pending/.mcp" "$kit_pending/.accepted" ||
      cmp -s "$kit_pending/.mcp" "$MOSDNS_DIR/.mcp-backup/last-good.v1/transaction-id"
  }
}

rollback_pending_kit() {
  if mcp_commit_completed; then
    retire_pending_kit
    return
  fi
  log "восстанавливаем прежние файлы"
  if ! restore_pending_kit; then
    log "ОШИБКА: не все файлы восстановлены; резервная копия в $kit_pending"
    return 1
  fi
  log "прежние файлы восстановлены"
  if [ "$1" -eq 1 ] && [ -f "$kit_pending/.restart" ]; then
    if ! restart_pending_kit || ! wait_for_config_dns 10; then
      log "ОШИБКА: файлы восстановлены, но сервис не подтвердил готовность"
      return 1
    fi
    log "сервис перезапущен с прежней конфигурацией"
  fi
  retire_pending_kit
}

recover_kit_before_start() (
  [ -e "$kit_pending" ] || [ -L "$kit_pending" ] || exit 0
  on_restore=${1:-:}
  lock_status=0
  try_lock_kit_publication || lock_status=$?
  case "$lock_status" in
    0) ;;
    75)
      if [ -d "$kit_pending" ] && [ ! -f "$kit_pending/.restart-ready" ]; then
        die "нельзя запустить mosdns во время изменения файлов конфигурации"
      fi
      exit 0 ;;
    *) die "не удалось проверить блокировку публикации комплекта" ;;
  esac
  [ -e "$kit_pending" ] || [ -L "$kit_pending" ] || exit 0
  if mcp_commit_completed; then
    retire_pending_kit || die "не удалось убрать подтверждённый снимок $kit_pending"
    exit 0
  fi
  # Вызывающий может обновить рабочую конфигурацию до удаления снимка.
  if ! restore_pending_kit || ! "$on_restore" || ! retire_pending_kit; then
    die "не удалось восстановить файлы из $kit_pending"
  fi
  log 'восстановлены файлы после прерванного изменения'
)

try_lock_binary_publication() {
  exec 7>>"$MOSDNS_BIN.publish.flock" || return 1
  flock -n -E 75 7
}

restore_pending_binary() (
  lock_startup || exit 1
  snapshot=$MOSDNS_BIN.pending
  [ -d "$snapshot" ] && [ ! -L "$snapshot" ] || exit 1
  [ -f "$snapshot/previous" ] || [ -L "$snapshot/previous" ] || exit 1
  rm -f -- "$snapshot/.restart-ready" || exit 1
  stage=$(mktemp -d "$(dirname -- "$MOSDNS_BIN")/.mosdns-restore.XXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  cp -pP "$snapshot/previous" "$stage/previous" && mv -fT "$stage/previous" "$MOSDNS_BIN"
)

retire_pending_binary() (
  retired=$(mktemp -d "$(dirname -- "$MOSDNS_BIN")/.mosdns-recovered.XXXXXX") || exit 1
  trap 'rm -rf -- "$retired"' EXIT
  mv -fT "$MOSDNS_BIN.pending" "$retired/snapshot"
)

recover_binary_before_start() (
  snapshot=$MOSDNS_BIN.pending
  [ -e "$snapshot" ] || [ -L "$snapshot" ] || exit 0
  lock_status=0
  try_lock_binary_publication || lock_status=$?
  case "$lock_status" in
    0) ;;
    75)
      if [ ! -f "$snapshot/.restart-ready" ] && [ -d "$snapshot" ]; then
        die "нельзя запустить mosdns во время замены бинарника"
      fi
      exit 0 ;;
    *) die "не удалось проверить блокировку публикации бинарника" ;;
  esac
  [ -e "$snapshot" ] || [ -L "$snapshot" ] || exit 0
  if ! restore_pending_binary || ! retire_pending_binary; then
    die "не удалось восстановить бинарник из $snapshot"
  fi
  log "восстановлен бинарник после прерванного обновления"
)

mosdns_list_names='ru-domains ads-domains geoip-ru threat-domains threat-ips'

# Код 75 означает, что снимок принадлежит ещё работающему обновлятору.
try_lock_list_publication() {
  exec 8>>"$1/.publish.flock" || return 1
  flock -n -E 75 8
}

restore_pending_lists() (
  lock_startup || exit 1
  lists=$1
  snapshot="$lists/.pending"
  [ -d "$snapshot" ] && [ ! -L "$snapshot" ] || exit 1
  rm -f -- "$snapshot/.restart-ready" || exit 1
  stage=$(mktemp -d "$lists/.update.restore.XXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  # Готовим все файлы до первой подмены. Снимок остаётся на месте для повторного отката.
  for name in $mosdns_list_names; do
    old="$snapshot/$name.txt"
    if [ -f "$old" ] || [ -L "$old" ]; then
      cp -pP "$old" "$stage/$name.txt" || exit 1
    else
      [ -f "$snapshot/$name.absent" ] || exit 1
    fi
  done
  for name in $mosdns_list_names; do
    old="$stage/$name.txt"
    if [ -e "$old" ] || [ -L "$old" ]; then
      mv -fT "$old" "$lists/$name.txt" || exit 1
    else
      rm -f -- "$lists/$name.txt" || exit 1
    fi
  done
)

retire_pending_lists() (
  retired=$(mktemp -d "$1/.update.recovered.XXXXXX") || exit 1
  trap 'rm -rf -- "$retired"' EXIT
  mv -fT "$1/.pending" "$retired/snapshot"
)

recover_lists_before_start() (
  lists="$MOSDNS_DIR/lists"
  [ -e "$lists/.pending" ] || [ -L "$lists/.pending" ] || exit 0
  lock_status=0
  try_lock_list_publication "$lists" || lock_status=$?
  case "$lock_status" in
    0) ;;
    75)
      if [ ! -f "$lists/.pending/.restart-ready" ] && [ -d "$lists/.pending" ]; then
        die "нельзя запустить mosdns во время замены списков"
      fi
      exit 0 ;;
    *) die "не удалось проверить блокировку списков ($lists/.publish.flock)" ;;
  esac
  [ -e "$lists/.pending" ] || [ -L "$lists/.pending" ] || exit 0
  if ! restore_pending_lists "$lists" || ! retire_pending_lists "$lists"; then
    die "не удалось восстановить списки из $lists/.pending"
  fi
  log "восстановлены списки после прерванного обновления"
)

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

mosdns_config_json() {
  "$MOSDNS_BIN" config conv -i "$1" -o "$2" >/dev/null 2>&1
}

mosdns_api_loopback() (
  parsed=$(mktemp -d) || exit 1
  trap 'rm -rf -- "$parsed"' EXIT
  mosdns_config_json "$1" "$parsed/config.json" || exit 1
  python3 -B - "$parsed/config.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    api = json.load(stream).get("api")
sys.exit(0 if isinstance(api, dict) and api.get("http") == "127.0.0.1:9099" else 1)
PY
)

# Проверка штатной блочной секции для сборки конфигурации без бинарника mosdns.
mosdns_api_loopback_block() {
  awk '
    /^[^[:space:]#]/ {
      api = ($0 ~ /^(api|"api"|\047api\047):[[:space:]]*(#.*)?$/)
      if (api) sections++
      else if ($0 ~ /^(api|"api"|\047api\047)[[:space:]]*:/) bad = 1
      next
    }
    api && !/^[[:space:]]*(#.*)?$/ {
      value = $0
      if (!sub(/^[[:blank:]]+(http|"http"|\047http\047):[[:space:]]+/, "", value)) { bad = 1; next }
      sub(/[[:space:]]+#.*$/, "", value)
      sub(/[[:space:]]+$/, "", value)
      if (value == "127.0.0.1:9099" || value == "\"127.0.0.1:9099\"" || value == "\047127.0.0.1:9099\047") listeners++
      else bad = 1
    }
    END { exit !(sections == 1 && listeners == 1 && !bad) }
  ' "$1"
}

# dns_probe_endpoint [LISTEN] — адрес и порт для UDP-пробы, разделённые пробелом.
dns_probe_endpoint() (
  cfg=${MOSDNS_DIR:-/etc/mosdns}/config.yaml
  listen=${1:-}
  if [ -z "$listen" ] && [ -r "$cfg" ]; then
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

# mosdns_dns_endpoints CONFIG — протокол, адрес и порт для каждого слушателя.
mosdns_dns_endpoints() (
  parsed=$(mktemp -d) || exit 1
  trap 'rm -rf -- "$parsed"' EXIT
  mosdns_config_json "$1" "$parsed/config.json" || exit 1
  python3 -B - "$parsed/config.json" <<'PY'
import json
import re
import sys

sys.stdout.reconfigure(newline="\n")
with open(sys.argv[1], encoding="utf-8") as stream:
    config = json.load(stream)

endpoints = {"udp_server": [], "tcp_server": []}
for plugin in config.get("plugins", []):
    kind = plugin.get("type")
    if kind not in endpoints:
        continue
    listen = plugin.get("args", {}).get("listen")
    if not isinstance(listen, str):
        sys.exit(1)
    host, separator, port = listen.rpartition(":")
    if not separator or not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) <= 65535:
        sys.exit(1)
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    host = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(host, host)
    if not re.fullmatch(r"[A-Za-z0-9._%:-]+", host):
        sys.exit(1)
    endpoints[kind].append((host, int(port)))

if not all(endpoints.values()):
    sys.exit("в конфигурации нужны DNS-слушатели UDP и TCP")
for kind, addresses in endpoints.items():
    for host, port in addresses:
        print(kind.split("_", 1)[0], host, port)
PY
)

# Успешный DNS-ответ в локальной зоне по указанному транспорту.
dns_healthy() (
  port=$1
  host=$2
  protocol=$3
  case "$protocol" in
    udp) set -- +notcp +ignore ;;
    tcp) set -- +tcp ;;
    *) exit 1 ;;
  esac
  answer=$(dig -r +time=1 +tries=1 +noall +comments -p "$port" "@$host" probe.home.arpa A "$@" 2>/dev/null) \
    || exit 1
  if printf '%s\n' "$answer" | grep -Eq '^;; flags:([^;]*[[:blank:]])tc([[:blank:];])'; then
    exit 1
  fi
  printf '%s\n' "$answer" | grep -Eq '^;; .*status: (NOERROR|NXDOMAIN),'
)

# CHECK_PORT переопределяет порт UDP-пробы. TCP проверяет свой listen.
wait_for_config_dns() (
  attempts=$1
  [ "$attempts" -gt 0 ] || exit 1
  endpoints=$(mosdns_dns_endpoints "$MOSDNS_DIR/config.yaml") || {
    log "не удалось определить привязки DNS для проверки"
    exit 1
  }
  while [ "$attempts" -gt 0 ]; do
    if startup_read_lock "$MOSDNS_DIR"; then
      failed=
      while IFS=' ' read -r protocol host port; do
        if [ "$protocol" = udp ]; then port=${CHECK_PORT:-$port}; fi
        if ! dns_healthy "$port" "$host" "$protocol"; then
          failed="DNS не отвечает по $protocol на $host, порт $port"
          break
        fi
      done <<EOF
$endpoints
EOF
    else
      failed="mosdns ещё загружает конфигурацию"
    fi
    unlock_startup
    [ -n "$failed" ] || exit 0
    attempts=$((attempts - 1))
    [ "$attempts" -eq 0 ] || sleep 1
  done
  log "$failed"
  exit 1
)

# Проверяем, что пробный запуск может занять свои адреса и освободил их после
# остановки. TCP на POSIX использует тот же SO_REUSEADDR, что и слушатели Go.
trial_ports_free() {
  python3 -B -X utf8 - "$1" "$2" <<'PY'
import socket
import sys

dns, api = (int(arg) for arg in sys.argv[1:])
for port, protocol, kind in (
    (dns, "udp", socket.SOCK_DGRAM),
    (dns, "tcp", socket.SOCK_STREAM),
    (api, "tcp", socket.SOCK_STREAM),
):
    try:
        with socket.socket(socket.AF_INET, kind) as sock:
            if sys.platform == "win32":
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            elif kind == socket.SOCK_STREAM:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("127.0.0.1", port))
            if kind == socket.SOCK_STREAM:
                sock.listen(1)
    except OSError as exc:
        sys.exit(f"Пробный порт 127.0.0.1:{port}/{protocol} недоступен: {exc}")
PY
}

exec_trial_mosdns() {
  exec python3 -B "$4" "$MOSDNS_BIN" "$1" "$2" "$3"
}

# trial_start DIR [HELPER] — запускает mosdns на 127.0.0.1:$TRIAL_PORT с копией конфигурации
# из DIR и проверяет, что сервер поднялся и отвечает. Возврат 0 — всё в порядке.
trial_start() (
  dir=$1
  starter=${2:-$(dirname -- "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}")/start-mosdns.py}
  port=$TRIAL_PORT
  case "$port" in
    ''|0*|*[!0-9]*) die "TRIAL_PORT должен быть целым числом от 1 до 65534" ;;
  esac
  [ "${#port}" -le 5 ] && [ "$port" -le 65534 ] || die "TRIAL_PORT должен быть целым числом от 1 до 65534"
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
  need_cmd python3
  trial_ports_free "$port" "$api" || exit 1
  lock_startup "$dir" || exit 1
  (exec_trial_mosdns "$dir" "$dir/config.trial.yaml" "$api" "$starter") > "$dir/trial.log" 2>&1 &
  pid=$!
  unlock_startup
  stop_trial() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  }
  trap stop_trial EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  ok=0
  i=0
  while [ "$i" -lt 15 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    if (startup_read_lock "$dir" && dns_healthy "$port" 127.0.0.1 udp &&
      dns_healthy "$port" 127.0.0.1 tcp && kill -0 "$pid" 2>/dev/null); then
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
  stop_trial
  trap - EXIT
  trial_ports_free "$port" "$api"
)
