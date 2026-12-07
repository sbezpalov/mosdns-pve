#!/bin/sh
# mosdns-ctl — управление mosdns на VM: статус, перезагрузка конфигурации, переключатели.
# Использование: mosdns-ctl {status|check|reload|gen-ptr|aaaa block|pass|lan on|off|querylog on|off|flush|test}
set -eu

openrc_runtime=/run/mosdns
if [ "${1:-}" = openrc-run ]; then
  MOSDNS_LIB=$openrc_runtime/common.sh
fi
# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"

SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}

usage() {
  cat >&2 <<USAGE
Использование: mosdns-ctl <команда>
  status           версия, состояние сервиса, возраст списков, число записей
  check            пробный запуск текущей конфигурации на 127.0.0.1:$TRIAL_PORT
  reload           пересобрать PTR из hosts-home.txt, проверить конфигурацию, перезапустить
  gen-ptr          только пересобрать generated/ptr-home.txt
  aaaa block|pass  отвечать на AAAA пустым NOERROR / пропускать AAAA (перезапуск)
  lan on|off       включить/выключить зону .lan (перезапуск)
  querylog on|off  журнал запросов в /var/log/mosdns/mosdns.log (для подбора белого списка; перезапуск)
  flush            сбросить кеш через API
  test             контрольные запросы к локальному серверу
USAGE
  exit 2
}

gen_ptr() (
  hosts="$MOSDNS_DIR/hosts-home.txt"
  out="$MOSDNS_DIR/generated/ptr-home.txt"
  [ -r "$hosts" ] || die "нет файла $hosts"
  mkdir -p "$MOSDNS_DIR/generated" || die "не удалось создать каталог PTR"
  tmp=$(mktemp "$out.XXXXXX") || die "не удалось подготовить файл PTR"
  trap 'rm -f -- "$tmp"' EXIT
  awk '
    { sub(/\r$/, "") }
    /^[ \t]*#/ || NF < 2 { next }
    {
      name = $1
      if (name ~ /^full:/) name = substr(name, 6)
      else if (name ~ /^(domain|keyword|regexp):/) next
      sub(/\.$/, "", name)
      if (name == "") next
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^#/) break
        if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !($i in seen)) {
          split($i, o, ".")
          if (o[1] > 255 || o[2] > 255 || o[3] > 255 || o[4] > 255) continue
          seen[$i] = 1
          printf "%s.%s.%s.%s.in-addr.arpa. 300 IN PTR %s.\n", o[4], o[3], o[2], o[1], name
        }
      }
    }
  ' "$hosts" > "$tmp" || die "не удалось собрать PTR"
  if [ ! -s "$tmp" ]; then
    # arbitrary не любит пустой файл — оставляем служебную запись
    echo "invalid.in-addr.arpa. 300 IN PTR invalid." > "$tmp" || die "не удалось записать PTR"
  fi
  if ! chmod 0644 "$tmp" || ! mv -fT "$tmp" "$out"; then
    die "не удалось опубликовать PTR"
  fi
  log "PTR пересобраны: $(wc -l < "$out") записей"
)

check_conf() (
  need_cmd dig
  work=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-check.XXXXXX") || die "не удалось подготовить каталог проверки"
  trap 'rm -rf -- "$work"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  copy_tree "$MOSDNS_DIR" "$work" || die "не удалось скопировать конфигурацию"
  MOSDNS_DIR="$work" gen_ptr || die "не удалось построить PTR для пробного запуска"
  if trial_start "$work" 9>&-; then
    log "конфигурация корректна (пробный запуск успешен)"
    return 0
  fi
  return 1
)

switch_aaaa() {
  case "${1:-}" in
    block) src="$MOSDNS_DIR/conf.d/aaaa-policy.block.yaml" ;;
    pass) src="$MOSDNS_DIR/conf.d/aaaa-policy.pass.yaml" ;;
    *) usage ;;
  esac
  [ -r "$src" ] || die "нет файла $src"
  cp -f "$src" "$MOSDNS_DIR/conf.d/aaaa-policy.yaml"
  log "политика AAAA: $1"
}

switch_lan() {
  case "${1:-}" in
    on)
      sed -i -e 's/\r$//' -e 's/^#lan: \(.*\)$/\1 #lan/' "$MOSDNS_DIR/local-zones.txt" "$MOSDNS_DIR/hosts-home.txt" ;;
    off)
      sed -i -e 's/\r$//' -e 's/^\([^#].*\) #lan$/#lan: \1/' "$MOSDNS_DIR/local-zones.txt" "$MOSDNS_DIR/hosts-home.txt" ;;
    *) usage ;;
  esac
  log "зона .lan: $1"
}

switch_querylog() {
  conf=${MOSDNS_CONFD:-/etc/conf.d/mosdns}
  case "${1:-}" in
    on)
      if [ -e "$conf" ] && grep -q '^#\{0,1\}export MOSDNS_QUERY_LOG=' "$conf"; then
        sed -i 's/^#\{0,1\}export MOSDNS_QUERY_LOG=.*/export MOSDNS_QUERY_LOG=1/' "$conf"
      else
        echo 'export MOSDNS_QUERY_LOG=1' >> "$conf"
      fi
      log "журнал запросов включён: tail -f /var/log/mosdns/mosdns.log; не забудьте выключить (querylog off)" ;;
    off)
      if [ -e "$conf" ]; then
        sed -i 's/^export MOSDNS_QUERY_LOG=.*/#export MOSDNS_QUERY_LOG=1/' "$conf"
      fi
      log "журнал запросов выключен" ;;
    *) usage ;;
  esac
}

restart_service() {
  # shellcheck disable=SC2086
  $RESTART_CMD 9>&-
}

restart_checked() {
  check_conf || die "конфигурация не прошла проверку, сервис не перезапущен"
  gen_ptr
  restart_attempted=1
  restart_service || die "ошибка перезапуска"
  wait_for_config_dns 10 || die "служба не подтвердила готовность после перезапуска"
}

publish_openrc_config() (
  stage=$(mktemp -d "$openrc_runtime/.config.XXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  cp "$MOSDNS_DIR/config.yaml" "$stage/config.yaml" || exit 1
  mosdns_api_loopback "$stage/config.yaml" || die 'API mosdns должен слушать только 127.0.0.1:9099'
  chown root:mosdns "$stage/config.yaml" && chmod 0640 "$stage/config.yaml" || exit 1
  mv -fT "$stage/config.yaml" "$openrc_runtime/config.yaml"
)

prepare_openrc() (
  stage=$(mktemp -d "$openrc_runtime/.launcher.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  # Откат комплекта может заменить установленные скрипты уже работающей службы.
  cp /usr/local/sbin/mosdns-ctl /usr/local/lib/mosdns/common.sh "$stage/"
  chmod 0700 "$stage/mosdns-ctl"
  chmod 0600 "$stage/common.sh"
  if [ -r /usr/local/lib/mosdns/prepare-cache.py ]; then
    cp /usr/local/lib/mosdns/prepare-cache.py "$stage/"
    chmod 0600 "$stage/prepare-cache.py"
  fi
  recover_binary_before_start
  recover_kit_before_start
  recover_lists_before_start
  publish_openrc_config
  for file in mosdns-ctl common.sh; do
    mv -fT "$stage/$file" "$openrc_runtime/$file"
  done
  if [ -f "$stage/prepare-cache.py" ]; then
    mv -fT "$stage/prepare-cache.py" "$openrc_runtime/prepare-cache.py"
  else
    rm -f -- "$openrc_runtime/prepare-cache.py"
  fi
)

run_openrc() {
  recover_binary_before_start
  # Без отката комплекта сохраняем конфигурацию, принятую при штатном запуске.
  recover_kit_before_start publish_openrc_config
  recover_lists_before_start
  if [ -r "$openrc_runtime/prepare-cache.py" ]; then
    python3 -B "$openrc_runtime/prepare-cache.py" "$MOSDNS_DIR" "$openrc_runtime/config.yaml"
  else
    # Ранние версии mosdns-upgrade ещё не устанавливали помощник кеша.
    rm -f -- "$MOSDNS_DIR/state/public-cache.dump" "$MOSDNS_DIR/state/cache-routes.sha256"
  fi

  # После подготовки OpenRC наблюдает тот же PID, уже без прав root.
  exec python3 -B - "$MOSDNS_BIN" "$MOSDNS_DIR" "$openrc_runtime/config.yaml" <<'PY'
import os
import pwd
import sys

binary, directory, config = sys.argv[1:]
account = pwd.getpwnam("mosdns")
os.initgroups(account.pw_name, account.pw_gid)
os.setgid(account.pw_gid)
os.setuid(account.pw_uid)
os.execv(binary, [binary, "start", "-c", config, "-d", directory])
PY
}

# Снимок файлов, которые меняет переключатель (и производного PTR).
apply_switch() (
  action=$1
  value=$2
  shift 2
  lock_maintenance "$MAINTENANCE_LOCK"
  backup=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-ctl.XXXXXX")
  modified=0
  restart_attempted=0
  # shellcheck disable=SC2329  # Вызывается обработчиком EXIT.
  cleanup() {
    result=$?
    trap '' INT TERM
    trap - EXIT
    if [ "$modified" -eq 1 ]; then
      restored=1
      for marker in "$backup"/path-*; do
        [ -e "$marker" ] || continue
        index=${marker##*-}
        target=$(cat "$marker" && printf '.') || { restored=0; continue; }
        target=${target%.}
        if [ -e "$backup/$index" ] || [ -L "$backup/$index" ]; then
          rdir=$(mktemp -d "$(dirname -- "$target")/.mosdns-restore.XXXXXX") || { restored=0; continue; }
          if ! cp -fpP "$backup/$index" "$rdir/item" || ! mv -fT "$rdir/item" "$target"; then
            rm -rf -- "$rdir"
            restored=0
            continue
          fi
          rmdir -- "$rdir" 2>/dev/null || rm -rf -- "$rdir"
        else
          rm -f -- "$target" || restored=0
        fi
      done
      if [ "$restored" -eq 1 ]; then
        log "прежняя конфигурация восстановлена"
      else
        log "ОШИБКА: не все файлы восстановлены; снимок в $backup"
      fi
      if [ "$restart_attempted" -eq 1 ]; then
        if ! restart_service || ! wait_for_config_dns 10; then
          log "ОШИБКА: конфигурация восстановлена, но сервис не подтвердил готовность"
        fi
      fi
      if [ "$restored" -ne 1 ]; then
        exit "${result:-1}"
      fi
    fi
    rm -rf -- "$backup"
    exit "$result"
  }
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  index=0
  for target in "$@"; do
    index=$((index + 1))
    printf '%s' "$target" > "$backup/path-$index"
    if [ -e "$target" ] || [ -L "$target" ]; then
      cp -pP "$target" "$backup/$index"
    fi
  done
  modified=1
  "$action" "$value"
  restart_checked
  modified=0
)

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
case "$cmd" in
  status)
    if [ -x "$MOSDNS_BIN" ]; then "$MOSDNS_BIN" version; fi
    rc-service "$SERVICE" status 2>&1 || true
    for f in ru-domains ads-domains geoip-ru threat-domains threat-ips; do
      p="$MOSDNS_DIR/lists/$f.txt"
      if [ -e "$p" ]; then
        printf '%-14s %8s строк, обновлён %s\n' "$f" "$(wc -l < "$p")" "$(date -r "$p" '+%Y-%m-%d %H:%M')"
      fi
    done
    ;;
  check) lock_maintenance "$MAINTENANCE_LOCK"; check_conf ;;
  gen-ptr) gen_ptr ;;
  openrc-prepare) prepare_openrc ;;
  openrc-run) run_openrc ;;
  reload) lock_maintenance "$MAINTENANCE_LOCK"; restart_checked ;;
  aaaa)
    case "${1:-}" in block|pass) ;; *) usage ;; esac
    apply_switch switch_aaaa "$1" "$MOSDNS_DIR/conf.d/aaaa-policy.yaml" "$MOSDNS_DIR/generated/ptr-home.txt" ;;
  lan)
    case "${1:-}" in on|off) ;; *) usage ;; esac
    apply_switch switch_lan "$1" "$MOSDNS_DIR/local-zones.txt" "$MOSDNS_DIR/hosts-home.txt" "$MOSDNS_DIR/generated/ptr-home.txt" ;;
  querylog)
    case "${1:-}" in on|off) ;; *) usage ;; esac
    apply_switch switch_querylog "$1" "${MOSDNS_CONFD:-/etc/conf.d/mosdns}" "$MOSDNS_DIR/generated/ptr-home.txt" ;;
  flush)
    need_cmd curl
    curl -fsS --noproxy '*' --connect-timeout 3 --max-time 10 "http://127.0.0.1:9099/plugins/cache_main/flush" && echo "кеш сброшен"
    ;;
  test)
    need_cmd dig
    endpoint=$(dns_probe_endpoint) || die "не удалось определить адрес DNS для проверки"
    host=${endpoint% *}
    port=${CHECK_PORT:-${endpoint##* }}
    for q in "dns.home.arpa A" "wb.home.arpa A" "ya.ru A" "example.com A" "doubleclick.net A"; do
      # shellcheck disable=SC2086
      printf '%-24s -> %s\n' "$q" "$(dig +time=3 +tries=1 +short -p "$port" "@$host" $q | tr '\n' ' ')"
    done
    ;;
  *) usage ;;
esac
