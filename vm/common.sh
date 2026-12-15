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

# set_lan_markers on|off FILE ... — обрабатывает шаблонные строки зоны .lan.
set_lan_markers() {
  case "$1" in
    on) lan_rule='s/^#lan: \(.*\)$/\1 #lan/' ;;
    off) lan_rule='s/^\([^#].*\) #lan$/#lan: \1/' ;;
    *) return 2 ;;
  esac
  shift
  lan_cr=$(printf '\r')
  if [ "$(uname -s)" = Darwin ]; then
    sed -i '' -e "s/$lan_cr\$//" -e "$lan_rule" "$@"
  else
    sed -i -e "s/$lan_cr\$//" -e "$lan_rule" "$@"
  fi
}

# need_cmd cmd... — проверка наличия утилит.
need_cmd() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "не найдена команда '$c'"
  done
}

# Проверяем до chmod и открытия. Запись в FIFO может зависнуть ещё до flock.
check_lock_path() {
  if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
    log "ОШИБКА: недопустимый файл блокировки ($1)"
    return 1
  fi
}

lock_maintenance() {
  need_cmd flock
  mkdir -p "$(dirname "$1")"
  check_lock_path "$1" || exit 1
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
    die "прервано обновление комплекта; запустите mosdns-ctl recover для восстановления"
  fi
}

try_lock_kit_publication() {
  check_lock_path "$kit_pending.flock" || return 1
  exec 6>>"$kit_pending.flock" || return 1
  flock -n -E 75 6
}

# Блокировка чтения конфигурации остаётся у стартующего mosdns до загрузки входных файлов.
lock_startup() {
  startup_dir=${1:-$MOSDNS_DIR}
  (umask 022; mkdir -p -- "$startup_dir") || return 1
  check_lock_path "$startup_dir/.startup.flock" || return 1
  if [ ! "$startup_dir/.startup.flock" -ef /proc/self/fd/5 ]; then
    exec 5>>"$startup_dir/.startup.flock" || return 1
  fi
  flock -w 35 5 || die "mosdns ещё загружает конфигурацию ($startup_dir/.startup.flock)"
}

# Удерживаем разделяемую блокировку во время проверки готовности.
startup_read_lock() {
  check_lock_path "$1/.startup.flock" || return 1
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
  [ -f "$kit_pending/count" ] && [ ! -L "$kit_pending/count" ] || exit 1
  IFS= read -r count < "$kit_pending/count" || exit 1
  case "$count" in ''|0*|*[!0-9]*) exit 1 ;; esac
  [ "${#count}" -le 5 ] || exit 1
  # Проверяем весь снимок до первой замены. Ссылки допустимы только как копии.
  printf '%s\n' "$count" | cmp -s - "$kit_pending/count" || exit 1
  for entry in "$kit_pending"/path-* "$kit_pending"/orig-* "$kit_pending"/absent-*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    number=${entry##*-}
    case "$number" in ''|0*|*[!0-9]*) exit 1 ;; esac
    [ "${#number}" -le 5 ] && [ "$number" -le "$count" ] || exit 1
  done
  set --
  idx=0
  while [ "$idx" -lt "$count" ]; do
    idx=$((idx + 1))
    [ -f "$kit_pending/path-$idx" ] && [ ! -L "$kit_pending/path-$idx" ] || exit 1
    target=$(cat "$kit_pending/path-$idx" && printf '.') || exit 1
    target=${target%.}
    [ -n "$target" ] || exit 1
    for seen do
      [ "$seen" != "$target" ] || {
        log "ОШИБКА: повтор пути в записи $idx снимка"
        exit 1
      }
    done
    original=$kit_pending/orig-$idx
    absent=$kit_pending/absent-$idx
    if [ -L "$original" ] || [ -f "$original" ]; then
      [ ! -e "$absent" ] && [ ! -L "$absent" ] || exit 1
    else
      [ ! -e "$original" ] && [ -f "$absent" ] && [ ! -L "$absent" ] || exit 1
    fi
    set -- "$@" "$target"
  done
  restored=1
  idx=0
  for target do
    idx=$((idx + 1))
    original=$kit_pending/orig-$idx
    if [ -L "$original" ]; then
      if [ -L "$target" ] &&
        orig_link=$(readlink -- "$original" && printf '.') &&
        target_link=$(readlink -- "$target" && printf '.') &&
        [ "$orig_link" = "$target_link" ]; then
        continue
      fi
      stage=$(mktemp -d "$(dirname -- "$target")/.mosdns-restore.XXXXXX") || { restored=0; continue; }
      cp -fpP "$original" "$stage/item" && mv -fT "$stage/item" "$target" || restored=0
      rm -rf -- "$stage"
    elif [ -f "$original" ]; then
      if [ -f "$target" ] && [ ! -L "$target" ] && cmp -s "$original" "$target"; then
        orig_mode=$(stat -c '%a' "$original" 2>/dev/null || true)
        target_mode=$(stat -c '%a' "$target" 2>/dev/null || true)
        if [ -n "$orig_mode" ] && [ "$orig_mode" = "$target_mode" ]; then
          continue
        fi
      fi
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
  if [ "$1" -eq 0 ] && [ -f "$kit_pending/.restart" ]; then
    log "ОШИБКА: восстановление требует перезапуска; повторите команду без --no-restart"
    return 1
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
  recover_kit_for_start "${1:-:}" "${2:-retire}"
)

recover_kit_for_start() {
  recovered_kit=0
  [ -e "$kit_pending" ] || [ -L "$kit_pending" ] || return 0
  lock_status=0
  try_lock_kit_publication || lock_status=$?
  case "$lock_status" in
    0) ;;
    75)
      if [ -d "$kit_pending" ] && [ ! -f "$kit_pending/.restart-ready" ]; then
        die "нельзя запустить mosdns во время изменения файлов конфигурации"
      fi
      exec 6>&-
      return 0 ;;
    *) die "не удалось проверить блокировку публикации комплекта" ;;
  esac
  if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
    if mcp_commit_completed; then
      retire_pending_kit || die "не удалось убрать подтверждённый снимок $kit_pending"
    else
      if ! restore_pending_kit || ! "$1"; then
        die "не удалось восстановить файлы из $kit_pending"
      fi
      log 'восстановлены файлы после прерванного изменения'
      if [ "$2" = retain ]; then
        recovered_kit=1
        return 0
      fi
      retire_pending_kit || die "не удалось убрать снимок $kit_pending"
    fi
  fi
  exec 6>&-
}

try_lock_binary_publication() {
  check_lock_path "$MOSDNS_BIN.publish.flock" || return 1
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
  recover_binary_for_start "${1:-retire}"
)

recover_binary_for_start() {
  recovered_binary=0
  startup_binary_snapshot=$MOSDNS_BIN.pending
  [ -e "$startup_binary_snapshot" ] || [ -L "$startup_binary_snapshot" ] || return 0
  lock_status=0
  try_lock_binary_publication || lock_status=$?
  case "$lock_status" in
    0) ;;
    75)
      if [ ! -f "$startup_binary_snapshot/.restart-ready" ] && [ -d "$startup_binary_snapshot" ]; then
        die "нельзя запустить mosdns во время замены бинарника"
      fi
      exec 7>&-
      return 0 ;;
    *) die "не удалось проверить блокировку публикации бинарника" ;;
  esac
  if [ -e "$startup_binary_snapshot" ] || [ -L "$startup_binary_snapshot" ]; then
    restore_pending_binary || die "не удалось восстановить бинарник из $startup_binary_snapshot"
    log "восстановлен бинарник после прерванного обновления"
    if [ "$1" = retain ]; then
      recovered_binary=1
      return 0
    fi
    retire_pending_binary || die "не удалось убрать снимок $startup_binary_snapshot"
  fi
  exec 7>&-
}

mosdns_list_names='ru-domains ads-domains geoip-ru threat-domains threat-ips'

# Код 75 означает, что снимок принадлежит ещё работающему обновлятору.
try_lock_list_publication() {
  check_lock_path "$1/.publish.flock" || return 1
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
    absent="$snapshot/$name.absent"
    if [ -L "$old" ] || [ -f "$old" ]; then
      [ ! -e "$absent" ] && [ ! -L "$absent" ] || exit 1
      cp -pP "$old" "$stage/$name.txt" || exit 1
    else
      [ ! -e "$old" ] && [ -f "$absent" ] && [ ! -L "$absent" ] || exit 1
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
  recover_lists_for_start "${1:-retire}"
)

recover_lists_for_start() {
  recovered_lists=0
  startup_lists=$MOSDNS_DIR/lists
  [ -e "$startup_lists/.pending" ] || [ -L "$startup_lists/.pending" ] || return 0
  lock_status=0
  try_lock_list_publication "$startup_lists" || lock_status=$?
  case "$lock_status" in
    0) ;;
    75)
      if [ ! -f "$startup_lists/.pending/.restart-ready" ] && [ -d "$startup_lists/.pending" ]; then
        die "нельзя запустить mosdns во время замены списков"
      fi
      exec 8>&-
      return 0 ;;
    *) die "не удалось проверить блокировку списков ($startup_lists/.publish.flock)" ;;
  esac
  if [ -e "$startup_lists/.pending" ] || [ -L "$startup_lists/.pending" ]; then
    restore_pending_lists "$startup_lists" || die "не удалось восстановить списки из $startup_lists/.pending"
    log "восстановлены списки после прерванного обновления"
    if [ "$1" = retain ]; then
      recovered_lists=1
      return 0
    fi
    retire_pending_lists "$startup_lists" || die "не удалось убрать снимок $startup_lists/.pending"
  fi
  exec 8>&-
}

wait_for_mosdns_load() {
  # Разбор и загрузка конфигурации занимают до 30 секунд каждый в помощнике запуска.
  remaining=65
  while [ ! -f "$2" ]; do
    [ "$remaining" -gt 0 ] && kill -0 "$1" 2>/dev/null || return 1
    sleep 1
    remaining=$((remaining - 1))
  done
  kill -0 "$1" 2>/dev/null
}

retire_startup_recovery() {
  [ "$recovered_kit" -eq 0 ] || retire_pending_kit || die "не удалось убрать снимок $kit_pending"
  [ "$recovered_binary" -eq 0 ] || retire_pending_binary || die "не удалось убрать снимок $MOSDNS_BIN.pending"
  [ "$recovered_lists" -eq 0 ] || retire_pending_lists "$MOSDNS_DIR/lists" || die "не удалось убрать снимок списков"
  log 'восстановление подтверждено ответами DNS'
}

# Фоновая проверка OpenRC удерживает только блокировки публикации.
confirm_startup_recovery() (
  recovery_dir=$2
  trap 'rm -rf -- "$recovery_dir"' EXIT
  if ! wait_for_mosdns_load "$1" "$recovery_dir/loaded"; then
    log 'запуск не подтверждён, снимки восстановления сохранены'
    exit 1
  fi
  if ! wait_for_config_dns 10 "$3" "$1" || ! kill -0 "$1" 2>/dev/null; then
    log 'DNS не подтвердил восстановление, снимки сохранены'
    exit 1
  fi
  retire_startup_recovery
)

require_trial_file() {
  if [ ! -f "$1" ] || [ ! -r "$1" ]; then
    log "ОШИБКА: для проверки нужен доступный обычный файл: $1"
    return 1
  fi
}

# copy_tree SRC DST — копия «живого» дерева конфигурации для пробного запуска
# (без каталога state и служебных .update.*).
copy_tree() {
  src=$1
  dst=$2
  require_trial_file "$src/config.yaml" || return 1
  mkdir -p "$dst/lists" "$dst/generated" "$dst/state" "$dst/conf.d" || return 1
  cp -f "$src/config.yaml" "$dst/" || return 1
  if [ -d "$src/conf.d" ]; then
    # cp -RP сохраняет ссылки, но может перенести в пробное дерево и FIFO.
    special=$(find "$src/conf.d/." ! -type d ! -type f ! -type l -print) || return 1
    if [ -n "$special" ]; then
      log "ОШИБКА: специальный файл в конфигурации: $special"
      return 1
    fi
    cp -RP "$src/conf.d/." "$dst/conf.d/" || return 1
  fi
  for f in "$src"/*.txt "$src"/*.yaml "$src"/*.yml "$src"/*.json "$src"/*.pem "$src"/*.crt "$src"/*.key \
    "$src"/lists/*.txt "$src"/generated/*.txt; do
    [ -e "$f" ] || continue
    relative=${f#"$src"/}
    [ "$relative" != config.yaml ] || continue
    require_trial_file "$f" || return 1
    cp -f "$f" "$dst/$relative" || return 1
  done
}

mosdns_config_json() {
  require_trial_file "$1" || return 1
  "$MOSDNS_BIN" config conv -i "$1" -o "$2" >/dev/null 2>&1
}

# listener_config CONFIG DIR MODE ... — читает дерево конфигурации через штатный парсер.
mosdns_kit_helper() {
  if [ -n "${MOSDNS_KIT_HELPER:-}" ]; then
    printf '%s\n' "$MOSDNS_KIT_HELPER"
    return 0
  fi
  if [ -n "${MOSDNS_REPO:-}" ] && [ -r "$MOSDNS_REPO/vm/mosdns_kit.py" ]; then
    printf '%s\n' "$MOSDNS_REPO/vm/mosdns_kit.py"
    return 0
  fi
  _kh_dir=$(dirname -- "${MOSDNS_LIB:-${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}/common.sh}")
  if [ -r "$_kh_dir/mosdns_kit.py" ]; then
    printf '%s\n' "$_kh_dir/mosdns_kit.py"
    return 0
  fi
  if [ -r "${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}/mosdns_kit.py" ]; then
    printf '%s\n' "${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}/mosdns_kit.py"
    return 0
  fi
  printf '%s\n' "/usr/local/lib/mosdns/mosdns_kit.py"
}

# Код остаётся в common.sh: прежние обновляторы копируют только известные файлы комплекта.
listener_config() (
  config=$1
  directory=$2
  mode=$3
  shift 3
  helper=$(mosdns_kit_helper)
  [ -r "$helper" ] || {
    log "не найден помощник $helper"
    exit 1
  }
  parsed=$(mktemp -d) || exit 1
  trap 'rm -rf -- "$parsed"' EXIT
  mosdns_config_json "$config" "$parsed/config.json" || {
    log "не удалось разобрать конфигурацию $config"
    exit 1
  }
  python3 -B -X utf8 "$helper" listeners "$mode" "$MOSDNS_BIN" "$parsed/config.json" "$directory" "$@"
)

# render_listener_config CONFIG DNS_PORT API_PORT [PLAN]
render_listener_config() {
  listener_config "$1" "$(dirname -- "$1")" trial "$2" "$3" "${4:-}"
}

mosdns_api_loopback() (
  helper=$(mosdns_kit_helper)
  [ -r "$helper" ] || exit 1
  parsed=$(mktemp -d) || exit 1
  trap 'rm -rf -- "$parsed"' EXIT
  mosdns_config_json "$1" "$parsed/config.json" || exit 1
  python3 -B "$helper" check-api "$parsed/config.json"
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

# mosdns_dns_endpoints CONFIG — протокол, адрес и порт обычных DNS-слушателей.
mosdns_dns_endpoints() {
  listener_config "$1" "$MOSDNS_DIR" endpoints
}

# Формат ранних установщиков Windows с одним ожиданием для всех слушателей.
mosdns_dns_verification_plan() {
  listener_config "$1" "$MOSDNS_DIR" verify
}

# mosdns_listener_verification_plan CONFIG — ожидаемые A-записи для слушателей main.
mosdns_listener_verification_plan() {
  listener_config "$1" "$MOSDNS_DIR" verify-listeners
}

# Успешный DNS-ответ в локальной зоне по указанному транспорту.
dns_healthy() (
  port=$1
  host=$2
  protocol=$3
  expected_a=${4:-}
  case "$protocol" in
    udp) set -- +notcp +ignore ;;
    tcp) set -- +tcp ;;
    *) exit 1 ;;
  esac
  qname=probe.home.arpa
  if [ -n "$expected_a" ]; then
    qname=dns.home.arpa
    set -- "$@" +answer
  fi
  answer=$(dig -r +time=1 +tries=1 +noall +comments -p "$port" "@$host" "$qname" A "$@" 2>/dev/null) \
    || exit 1
  if printf '%s\n' "$answer" | grep -Eq '^;; flags:([^;]*[[:blank:]])tc([[:blank:];])'; then
    exit 1
  fi
  if [ -z "$expected_a" ]; then
    printf '%s\n' "$answer" | grep -Eq '^;; .*status: (NOERROR|NXDOMAIN),'
    exit $?
  fi
  printf '%s\n' "$answer" | grep -Eq '^;; .*status: NOERROR,' || exit 1
  actual_a=$(printf '%s\n' "$answer" | awk '
    /^;; ANSWER SECTION:/ { show = 1; next }
    show && /^;;/ { exit }
    show && tolower($1) == "dns.home.arpa." && $3 == "IN" && $4 == "A" { print $5 }
  ' | LC_ALL=C sort -u | paste -sd ',' -)
  [ "$actual_a" = "$expected_a" ]
)

# CHECK_PORT переопределяет порт пробы, когда есть только один UDP-слушатель.
probe_dns_plan() (
  plan=$1
  udp_override=
  if [ -n "${CHECK_PORT:-}" ] && [ "$(printf '%s\n' "$plan" | awk '$1 == "udp" {n++} END {print n}')" = 1 ]; then
    udp_override=$CHECK_PORT
  fi
  while IFS=' ' read -r protocol host port _ expected_a; do
    if [ "$protocol" = udp ]; then port=${udp_override:-$port}; fi
    if ! dns_healthy "$port" "$host" "$protocol" "$expected_a"; then
      printf 'DNS не прошёл проверку по %s на %s, порт %s\n' "$protocol" "$host" "$port"
      exit 1
    fi
  done <<EOF
$plan
EOF
)

wait_for_config_dns() (
  attempts=$1
  watch_pid=${3:-}
  [ "$attempts" -gt 0 ] || exit 1
  check_watched_process() {
    if [ -n "$watch_pid" ] && ! kill -0 "$watch_pid" 2>/dev/null; then
      log "процесс mosdns ($watch_pid) завершился до подтверждения DNS"
      exit 1
    fi
  }
  check_watched_process
  plan=$(mosdns_listener_verification_plan "${2:-$MOSDNS_DIR/config.yaml}") || {
    log "не удалось подготовить проверку DNS"
    exit 1
  }
  while [ "$attempts" -gt 0 ]; do
    check_watched_process
    if startup_read_lock "$MOSDNS_DIR"; then
      if failed=$(probe_dns_plan "$plan"); then exit 0; fi
    else
      failed="mosdns ещё загружает конфигурацию"
    fi
    unlock_startup
    check_watched_process
    attempts=$((attempts - 1))
    [ "$attempts" -eq 0 ] || sleep 1
  done
  log "$failed"
  exit 1
)

# Проверяем, что пробный запуск может занять свои адреса и освободил их после
# остановки. TCP на POSIX использует тот же SO_REUSEADDR, что и слушатели Go.
trial_ports_free() {
  python3 -B -X utf8 - "$1" <<'PY'
import socket
import sys
from pathlib import Path

for line in Path(sys.argv[1]).read_text(encoding="ascii").splitlines():
    protocol, port, _ = line.split()[:3]
    kind = socket.SOCK_DGRAM if protocol == "udp" else socket.SOCK_STREAM
    try:
        with socket.socket(socket.AF_INET, kind) as sock:
            if sys.platform == "win32":
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            elif kind == socket.SOCK_STREAM:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("127.0.0.1", int(port)))
            if kind == socket.SOCK_STREAM:
                sock.listen(1)
    except OSError as exc:
        sys.exit(f"Пробный порт 127.0.0.1:{port}/{protocol} недоступен: {exc}")
PY
}

trial_dns_healthy() (
  startup_read_lock "$1" || exit 1
  while read -r protocol port probe expected_a; do
    [ "$probe" = 1 ] || continue
    dns_healthy "$port" 127.0.0.1 "$protocol" "$expected_a" || exit 1
  done < "$1/trial-ports"
)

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
  need_cmd python3
  render_listener_config "$dir/config.yaml" "$port" "$api" "$dir/trial-ports" > "$dir/config.trial.json" || exit 1
  trial_ports_free "$dir/trial-ports" || exit 1
  lock_startup "$dir" || exit 1
  (exec_trial_mosdns "$dir" "$dir/config.trial.json" "$api" "$starter") 6>&- 7>&- 8>&- > "$dir/trial.log" 2>&1 &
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
    if trial_dns_healthy "$dir" && kill -0 "$pid" 2>/dev/null; then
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
  trial_ports_free "$dir/trial-ports"
)
