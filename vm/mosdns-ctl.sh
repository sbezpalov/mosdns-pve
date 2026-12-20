#!/bin/sh
# mosdns-ctl — управление mosdns на VM: статус, перезагрузка конфигурации, переключатели.
# Использование: mosdns-ctl {status|check|reload|recover|gen-ptr|aaaa block|pass|lan on|off|querylog on|off|flush|test}
set -eu

# Keep version and attribution available even before guest setup.
if [ "$#" -eq 1 ]; then
  case "$1" in
    --version|version|about)
      printf '%s\n' 'Easy Home DNS 1.0.0' 'Created by Sergey Bezpalov' 'Apache-2.0 | https://blog.bezpalov.com/'
      exit 0
      ;;
  esac
fi

openrc_runtime=${OPENRC_RUNTIME:-/run/mosdns}
if [ "${1:-}" = openrc-run ]; then
  MOSDNS_LIB=$openrc_runtime/common.sh
fi
# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"

SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}
confd=${MOSDNS_CONFD:-/etc/conf.d/mosdns}
MOSDNS_LIB_DIR=${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}

usage() {
  cat >&2 <<USAGE
Использование: mosdns-ctl <команда>
  --version, about     версия Easy Home DNS, автор и лицензия
  status           версия, состояние сервиса, возраст списков, число записей
  explain <имя>    офлайн-разбор маршрута и блокировок домена/IP без querylog
  check            пробный запуск текущей конфигурации на 127.0.0.1:$TRIAL_PORT
  reload           пересобрать PTR из hosts-home.txt, проверить конфигурацию, перезапустить
  recover          откатить прерванное изменение файлов из снимка
  gen-ptr          только пересобрать generated/ptr-home.txt
  aaaa block|pass         отвечать на AAAA пустым NOERROR / пропускать AAAA (перезапуск)
  lan on|off              включить/выключить зону .lan (перезапуск)
  querylog on [--for M]|off  журнал запросов (для подбора белого списка; перезапуск)
  flush            сбросить кеш через API
  test             контрольные запросы к локальному серверу
USAGE
  exit 2
}

gen_ptr() (
  hosts="$MOSDNS_DIR/hosts-home.txt"
  node_hosts="$MOSDNS_DIR/generated/hosts-node.txt"
  local_records="$MOSDNS_DIR/local-records.txt"
  out="$MOSDNS_DIR/generated/ptr-home.txt"
  names_out="$MOSDNS_DIR/generated/local-names.txt"
  [ -f "$hosts" ] && [ -r "$hosts" ] || die "нет доступного файла $hosts"
  for path in "$node_hosts" "$local_records" "$out" "$names_out"; do
    if [ -e "$path" ] || [ -L "$path" ]; then
      [ -f "$path" ] || die "ожидался обычный файл $path"
    fi
  done
  (umask 022; mkdir -p -- "$MOSDNS_DIR/generated") || die "не удалось создать каталог PTR"
  need_cmd python3
  stage=$(mktemp -d "$MOSDNS_DIR/generated/.ptr.XXXXXX") || die "не удалось подготовить каталог PTR"
  trap 'rm -rf -- "$stage"' EXIT
  tmp="$stage/ptr"
  tmp_names="$stage/names"
  python3 -B - "$node_hosts" "$hosts" "$local_records" "$tmp" "$tmp_names" <<'PY' || die "не удалось собрать PTR"
import ipaddress
import pathlib
import sys

node_path, hosts_path, arb_path, ptr_out, names_out = [pathlib.Path(p) for p in sys.argv[1:]]
seen_ips = set()
seen_names = set()
ptr_lines = []
name_lines = []

def read_lines(path):
    try:
        return path.read_text(encoding="utf-8").splitlines()
    except UnicodeDecodeError:
        sys.exit(f"{path.name}: некорректный UTF-8")

def add_name(token):
    if token.startswith(("domain:", "keyword:", "regexp:")):
        if token not in seen_names:
            seen_names.add(token)
            name_lines.append(token)
        return
    clean = token.removeprefix("full:").rstrip(".").lower()
    if not clean or clean.endswith(".invalid"):
        return
    rule = "full:" + clean
    if rule not in seen_names:
        seen_names.add(rule)
        name_lines.append(rule)

for src in (node_path, hosts_path):
    if src == node_path and not src.is_file():
        continue
    for raw in read_lines(src):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        fields = line.split()
        if len(fields) < 2:
            continue
        token = fields[0]
        add_name(token)
        if token.startswith(("domain:", "keyword:", "regexp:")):
            continue
        ptr_name = token.removeprefix("full:").rstrip(".")
        if not ptr_name:
            continue
        for tok in fields[1:]:
            try:
                ip = ipaddress.ip_address(tok)
            except ValueError:
                continue
            key = str(ip)
            if key in seen_ips:
                continue
            seen_ips.add(key)
            ptr_lines.append(f"{ip.reverse_pointer}. 300 IN PTR {ptr_name}.")

def strip_zone_comment(raw):
    in_quote = False
    escaped = False
    for idx, ch in enumerate(raw):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_quote:
            escaped = True
            continue
        if ch == '"':
            in_quote = not in_quote
            continue
        if ch == ";" and not in_quote:
            return raw[:idx].strip()
    return raw.strip()

if arb_path.is_file():
    for raw in read_lines(arb_path):
        line = strip_zone_comment(raw)
        if not line or line.startswith("$"):
            continue
        fields = line.split()
        if len(fields) >= 3:  # owner, type, data (TTL and class are optional)
            add_name(fields[0])

if not ptr_lines:
    ptr_lines.append("invalid.in-addr.arpa. 300 IN PTR invalid.")
if not name_lines:
    name_lines.append("# empty")

ptr_out.write_bytes(("\n".join(ptr_lines) + "\n").encode("utf-8"))
names_out.write_bytes(("\n".join(name_lines) + "\n").encode("utf-8"))
PY
  chmod 0644 "$tmp" "$tmp_names" || die "не удалось установить права файлов PTR"
  if [ ! -e "$node_hosts" ] && [ ! -L "$node_hosts" ]; then
    if ! printf '# Узловые имена экземпляра (создаётся cloud-init или Docker).\n' > "$node_hosts" || ! chmod 0644 "$node_hosts"; then
      die "не удалось подготовить hosts-node.txt"
    fi
  fi
  if [ -e "$out" ] || [ -L "$out" ]; then
    cp -pP "$out" "$stage/previous" || die "не удалось сохранить прежние PTR"
  fi
  mv -fT "$tmp" "$out" || die "не удалось опубликовать PTR"
  if ! mv -fT "$tmp_names" "$names_out"; then
    if [ -e "$stage/previous" ] || [ -L "$stage/previous" ]; then
      if ! mv -fT "$stage/previous" "$out"; then
        trap - EXIT
        die "не удалось восстановить PTR, копия в $stage/previous"
      fi
    else
      rm -f -- "$out" || die "не удалось удалить новые PTR после ошибки публикации"
    fi
    die "не удалось опубликовать список локальных имён"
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
  if trial_start "$work"; then
    log "конфигурация корректна (пробный запуск успешен)"
    return 0
  fi
  return 1
) 3>&- 5>&- 6>&- 9>&-

stage_switch_file() {
  switch_stage=$(mktemp -d "$(dirname -- "$1")/.mosdns-switch.XXXXXX") || die "не удалось подготовить замену $1"
  trap 'rm -rf -- "$switch_stage"' EXIT
  if [ -e "$1" ]; then
    [ -f "$1" ] || die "ожидался обычный файл $1"
    cp -p -- "$1" "$switch_stage/file" || die "не удалось скопировать $1"
  fi
}

switch_aaaa() (
  case "${1:-}" in
    block) src="$MOSDNS_DIR/conf.d/aaaa-policy.block.yaml" ;;
    pass) src="$MOSDNS_DIR/conf.d/aaaa-policy.pass.yaml" ;;
    *) usage ;;
  esac
  [ -r "$src" ] || die "нет файла $src"
  target=$MOSDNS_DIR/conf.d/aaaa-policy.yaml
  stage_switch_file "$target"
  cp -f "$src" "$switch_stage/file"
  mv -fT "$switch_stage/file" "$target"
  log "политика AAAA: $1"
)

switch_lan() {
  if [ -f "$MOSDNS_DIR/generated/hosts-node.txt" ]; then
    set_lan_markers "$1" "$MOSDNS_DIR/local-zones.txt" "$MOSDNS_DIR/hosts-home.txt" "$MOSDNS_DIR/generated/hosts-node.txt"
  else
    set_lan_markers "$1" "$MOSDNS_DIR/local-zones.txt" "$MOSDNS_DIR/hosts-home.txt"
  fi
  log "зона .lan: $1"
}

switch_querylog() (
  querylog_export='export[[:blank:]]+MOSDNS_QUERY_LOG='
  case "${1:-}" in
    on)
      stage_switch_file "$confd"
      if [ -e "$switch_stage/file" ] && grep -Eq "^[[:blank:]]*#?[[:blank:]]*$querylog_export" "$switch_stage/file"; then
        sed -E -i "s/^[[:blank:]]*#?[[:blank:]]*$querylog_export.*/export MOSDNS_QUERY_LOG=1/" "$switch_stage/file"
      else
        printf '%s\n' 'export MOSDNS_QUERY_LOG=1' >> "$switch_stage/file"
      fi
      mv -fT "$switch_stage/file" "$confd"
      log "журнал запросов включён: tail -f /var/log/mosdns/mosdns.log; не забудьте выключить (querylog off)" ;;
    off)
      if [ -e "$confd" ]; then
        stage_switch_file "$confd"
        sed -E -i "s/^[[:blank:]]*$querylog_export.*/#export MOSDNS_QUERY_LOG=1/" "$switch_stage/file"
        mv -fT "$switch_stage/file" "$confd"
      fi
      log "журнал запросов выключен" ;;
    *) usage ;;
  esac
)

restart_checked() {
  check_conf || die "конфигурация не прошла проверку, сервис не перезапущен"
  lock_startup || die "не удалось получить блокировку запуска"
  gen_ptr 3>&-
  if [ "${1:-}" = switch ]; then
    : > "$kit_pending/.restart"
    restart_pending_kit || die "ошибка перезапуска"
  else
    restart_with_cmd || die "ошибка перезапуска"
  fi
  wait_for_config_dns 10 || die "служба не подтвердила готовность после перезапуска"
}

lock_mcp_operation() {
  lock_maintenance "$MAINTENANCE_LOCK" upgrade
  # Дочерняя команда получает уже захваченную блокировку публикации от MCP.
  if ! { [ -d "$kit_pending" ] && [ ! -L "$kit_pending" ] && [ -s "$kit_pending/.mcp" ] &&
    [ "$kit_pending.flock" -ef /proc/self/fd/3 ] && flock -n 3; }; then
    die "нет действующей блокировки записи MCP"
  fi
}

check_mcp_recovery() {
  command -v mcp_commit_completed >/dev/null || die "установите обновлённый common.sh"
  [ -r "$MOSDNS_LIB_DIR/start-mosdns.py" ] || die "не установлен помощник запуска mosdns"
  if [ -x "$openrc_runtime/mosdns-ctl" ]; then
    version=$(MOSDNS_LIB="$openrc_runtime/common.sh" "$openrc_runtime/mosdns-ctl" mcp-recovery-version) ||
      die "перезапустите mosdns через OpenRC для обновления механизма восстановления"
    [ "$version" = 2 ] || die "перезапустите mosdns через OpenRC для обновления механизма восстановления"
  elif rc-service "$SERVICE" status >/dev/null 2>&1; then
    die "перезапустите mosdns через OpenRC для обновления механизма восстановления"
  fi
  printf '2\n'
}

publish_openrc_config() (
  stage=$(mktemp -d "$openrc_runtime/.config.XXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  cp "$MOSDNS_DIR/config.yaml" "$stage/config.yaml" || exit 1
  mosdns_api_loopback "$stage/config.yaml" || die 'API mosdns должен слушать только 127.0.0.1:9099'
  chown root:mosdns "$stage/config.yaml" && chmod 0640 "$stage/config.yaml" || exit 1
  mv -fT "$stage/config.yaml" "$openrc_runtime/config.yaml"
)

publish_restored_openrc_config() {
  publish_openrc_config || return 1
  if [ -f "$kit_pending/.querylog" ]; then
    : > "$openrc_runtime/querylog-restored"
  fi
}

prepare_openrc() (
  lock_startup || die "не удалось получить блокировку запуска"
  stage=$(mktemp -d "$openrc_runtime/.launcher.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  mkdir -p "$stage/fallback" "$stage/active"
  # Откат комплекта может заменить установленные скрипты уже работающей службы;
  # запасная копия нужна только если откат вернёт комплект без openrc-run.
  cp "$MOSDNS_SBIN_DIR/mosdns-ctl" "$MOSDNS_LIB_DIR/common.sh" "$stage/fallback/"
  cp "$MOSDNS_LIB_DIR/start-mosdns.py" "$stage/fallback/"
  chmod 0700 "$stage/fallback/mosdns-ctl"
  chmod 0600 "$stage/fallback/common.sh" "$stage/fallback/start-mosdns.py"
  if [ -r "$MOSDNS_LIB_DIR/mosdns_kit.py" ]; then
    cp "$MOSDNS_LIB_DIR/mosdns_kit.py" "$stage/fallback/"
    chmod 0600 "$stage/fallback/mosdns_kit.py"
    export MOSDNS_KIT_HELPER="$stage/fallback/mosdns_kit.py"
  fi
  if [ -r "$MOSDNS_LIB_DIR/prepare-cache.py" ]; then
    cp "$MOSDNS_LIB_DIR/prepare-cache.py" "$stage/fallback/"
    chmod 0600 "$stage/fallback/prepare-cache.py"
  fi
  recover_binary_before_start retain
  rm -f -- "$openrc_runtime/querylog-restored"
  recover_kit_before_start publish_restored_openrc_config retain
  recover_lists_before_start retain
  publish_openrc_config
  source_dir=$stage/fallback
  if [ -r "$MOSDNS_SBIN_DIR/mosdns-ctl" ] && [ -r "$MOSDNS_LIB_DIR/common.sh" ] &&
    [ -r "$MOSDNS_LIB_DIR/start-mosdns.py" ] &&
    grep -Fq 'openrc-run' "$MOSDNS_SBIN_DIR/mosdns-ctl" &&
    grep -Fq 'confirm_startup_recovery' "$MOSDNS_LIB_DIR/common.sh"; then
    cp "$MOSDNS_SBIN_DIR/mosdns-ctl" "$MOSDNS_LIB_DIR/common.sh" \
      "$MOSDNS_LIB_DIR/start-mosdns.py" "$stage/active/"
    chmod 0700 "$stage/active/mosdns-ctl"
    chmod 0600 "$stage/active/common.sh" "$stage/active/start-mosdns.py"
    if [ -r "$MOSDNS_LIB_DIR/mosdns_kit.py" ]; then
      cp "$MOSDNS_LIB_DIR/mosdns_kit.py" "$stage/active/"
      chmod 0600 "$stage/active/mosdns_kit.py"
    fi
    if [ -r "$MOSDNS_LIB_DIR/prepare-cache.py" ]; then
      cp "$MOSDNS_LIB_DIR/prepare-cache.py" "$stage/active/"
      chmod 0600 "$stage/active/prepare-cache.py"
    fi
    source_dir=$stage/active
  fi
  for file in mosdns-ctl common.sh start-mosdns.py; do
    mv -fT "$source_dir/$file" "$openrc_runtime/$file"
  done
  if [ -f "$source_dir/mosdns_kit.py" ]; then
    mv -fT "$source_dir/mosdns_kit.py" "$openrc_runtime/mosdns_kit.py"
  else
    rm -f -- "$openrc_runtime/mosdns_kit.py"
  fi
  if [ -f "$source_dir/prepare-cache.py" ]; then
    mv -fT "$source_dir/prepare-cache.py" "$openrc_runtime/prepare-cache.py"
  else
    rm -f -- "$openrc_runtime/prepare-cache.py"
  fi
)

run_openrc() {
  lock_startup || die "не удалось получить блокировку запуска"
  recover_binary_for_start retain
  # Без отката комплекта сохраняем конфигурацию, принятую при штатном запуске.
  recover_kit_for_start publish_restored_openrc_config retain
  recover_lists_for_start retain
  # supervise-daemon может унаследовать флаг журнала от неподтверждённого запуска.
  if [ -f "$openrc_runtime/querylog-restored" ]; then
    restored_querylog=$(
      unset MOSDNS_QUERY_LOG
      if [ -r "$confd" ]; then
        # shellcheck disable=SC1090  # Конфигурацию этой службы также читает OpenRC.
        . "$confd" >&2 || exit 1
      fi
      if [ "${MOSDNS_QUERY_LOG+x}" = x ]; then printf '%s.' "$MOSDNS_QUERY_LOG"; fi
    )
    if [ -n "$restored_querylog" ]; then
      export MOSDNS_QUERY_LOG="${restored_querylog%.}"
    else
      unset MOSDNS_QUERY_LOG
    fi
  fi
  if [ -r "$openrc_runtime/prepare-cache.py" ]; then
    python3 -B "$openrc_runtime/prepare-cache.py" "$MOSDNS_DIR" "$openrc_runtime/config.yaml" "$MOSDNS_BIN"
  else
    # Ранние версии mosdns-upgrade ещё не устанавливали помощник кеша.
    rm -f -- "$MOSDNS_DIR/state/public-cache.dump" "$MOSDNS_DIR/state/cache-routes.sha256"
  fi

  if [ "$((recovered_kit + recovered_binary + recovered_lists))" -gt 0 ]; then
    recovery_dir=$(mktemp -d "$openrc_runtime/.recovery-ready.XXXXXX") || die "не удалось подготовить проверку восстановления"
    mosdns_pid=$$
    (
      (
        unlock_startup
        confirm_startup_recovery "$mosdns_pid" "$recovery_dir" "$openrc_runtime/config.yaml"
      ) &
    )
    exec python3 -B "$openrc_runtime/start-mosdns.py" "$MOSDNS_BIN" "$MOSDNS_DIR" "$openrc_runtime/config.yaml" \
      --ready-file "$recovery_dir/loaded" 6>&- 7>&- 8>&-
  fi
  exec python3 -B "$openrc_runtime/start-mosdns.py" "$MOSDNS_BIN" "$MOSDNS_DIR" "$openrc_runtime/config.yaml"
}

# Снимок файлов, которые меняет переключатель (и производного PTR).
apply_switch() (
  action=$1
  value=$2
  shift 2
  lock_maintenance "$MAINTENANCE_LOCK"
  try_lock_kit_publication || die "не удалось получить блокировку переключения"
  lock_startup || die "не удалось получить блокировку запуска"
  # gen_ptr создаёт отсутствующий hosts-node.txt при любом переключении.
  node_hosts=$MOSDNS_DIR/generated/hosts-node.txt
  if [ "$action" = switch_lan ] || { [ ! -e "$node_hosts" ] && [ ! -L "$node_hosts" ]; }; then
    set -- "$@" "$node_hosts"
  fi
  set -- "$@" "$MOSDNS_DIR/generated/ptr-home.txt" "$MOSDNS_DIR/generated/local-names.txt"
  backup=$(mktemp -d "$pending_root/.mosdns-ctl.XXXXXX")
  publishing=0
  # shellcheck disable=SC2329  # Вызывается обработчиком EXIT.
  cleanup() {
    result=$?
    trap '' INT TERM
    trap - EXIT
    if [ "$publishing" -eq 1 ] && [ -d "$kit_pending" ]; then
      rollback_pending_kit 1 || log "ОШИБКА: снимок сохранён в $kit_pending"
    fi
    if [ -n "$backup" ]; then rm -rf -- "$backup"; fi
    exit "$result"
  }
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  index=0
  for target in "$@"; do
    index=$((index + 1))
    save_snapshot_file "$backup" "$index" "$target" || die "не удалось создать резервную копию $target"
  done
  printf '%s\n' "$index" > "$backup/count"
  : > "$backup/.switch"
  if [ "$action" = switch_querylog ]; then : > "$backup/.querylog"; fi
  publishing=1
  mv -fT "$backup" "$kit_pending"
  backup=
  "$action" "$value"
  restart_checked switch
  retire_pending_kit || die "не удалось подтвердить переключение"
  publishing=0
)

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
case "$cmd" in
  status)
    if [ -x "$MOSDNS_BIN" ]; then "$MOSDNS_BIN" version; fi
    rc-service "$SERVICE" status 2>&1 || true
    if [ -r "$confd" ] && grep -Eq '^[[:space:]]*export[[:space:]]+MOSDNS_QUERY_LOG=1([[:space:]]|$)' "$confd"; then
      printf 'ВНИМАНИЕ: журнал запросов включён (MOSDNS_QUERY_LOG=1) — отключите после отладки: mosdns-ctl querylog off\n'
    fi
    for f in ru-domains ads-domains geoip-ru threat-domains threat-ips; do
      p="$MOSDNS_DIR/lists/$f.txt"
      if [ -e "$p" ]; then
        if [ "$f" = ads-domains ] && printf '%s\n' '# ADS_FILTER=off' | cmp -s - "$p"; then
          printf '%-14s ADS_FILTER=off\n' "$f"
          continue
        fi
        stamp=$p
        case "$f" in
          ru-domains|ads-domains|geoip-ru)
            if [ -f "$MOSDNS_DIR/lists/.last-update" ]; then stamp="$MOSDNS_DIR/lists/.last-update"; fi ;;
          threat-domains|threat-ips)
            if [ -f "$MOSDNS_DIR/lists/.last-update.$f" ]; then stamp="$MOSDNS_DIR/lists/.last-update.$f"; fi ;;
        esac
        rules=$(awk '!/^[[:space:]]*(#|$)/ { n++ } END { print n + 0 }' "$p")
        printf '%-14s %8s правил, обновлён %s\n' "$f" "$rules" "$(date -r "$stamp" '+%Y-%m-%d %H:%M')"
      fi
    done
    ;;
  explain)
    [ "$#" -ge 1 ] || die "использование: mosdns-ctl explain <домен|IP> [--type A|AAAA|PTR] [--resp-ip IP] [--json]"
    need_cmd python3
    [ -r "$MOSDNS_LIB_DIR/explain-domain.py" ] || die "не установлен помощник explain-domain.py"
    python3 -B "$MOSDNS_LIB_DIR/explain-domain.py" "$MOSDNS_DIR" "$@"
    ;;
  check) lock_maintenance "$MAINTENANCE_LOCK"; check_conf ;;
  mcp-recovery-version)
    command -v mcp_commit_completed >/dev/null || die "установите обновлённый common.sh"
    [ -r "$openrc_runtime/start-mosdns.py" ] || die "не установлен помощник запуска mosdns"
    printf '2\n' ;;
  mcp-recovery-check) check_mcp_recovery ;;
  mcp-check) lock_mcp_operation; check_conf ;;
  mcp-reload) lock_mcp_operation; restart_checked switch ;;
  gen-ptr) lock_startup || die "не удалось получить блокировку запуска"; gen_ptr ;;
  openrc-prepare) prepare_openrc ;;
  openrc-run) run_openrc ;;
  reload) lock_maintenance "$MAINTENANCE_LOCK"; restart_checked ;;
  recover)
    [ "$#" -eq 0 ] || usage
    lock_maintenance "$MAINTENANCE_LOCK" upgrade
    if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
      try_lock_kit_publication || die "не удалось получить блокировку восстановления"
      if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
        rollback_pending_kit 1 || die "не удалось завершить откат, копия в $kit_pending"
      fi
    fi ;;
  aaaa)
    case "${1:-}" in block|pass) ;; *) usage ;; esac
    apply_switch switch_aaaa "$1" "$MOSDNS_DIR/conf.d/aaaa-policy.yaml" ;;
  lan)
    case "${1:-}" in on|off) ;; *) usage ;; esac
    apply_switch switch_lan "$1" "$MOSDNS_DIR/local-zones.txt" "$MOSDNS_DIR/hosts-home.txt" ;;
  querylog)
    if [ "$confd" = /etc/conf.d/mosdns ] &&
      { [ "$RESTART_CMD" = /usr/local/sbin/mosdns-restart ] || [ -x /usr/local/sbin/docker-entrypoint.sh ]; }; then
      die "в Docker-контейнере querylog управляется переменной окружения MOSDNS_QUERY_LOG=1 при запуске (см. docker/README.md)"
    fi
    action=${1:-}
    auto_off_mins=
    case "$action" in
      on)
        if [ "$#" -gt 1 ]; then
          [ "$#" -eq 3 ] && [ "${2:-}" = --for ] || usage
          auto_off_mins=$3
          case "$auto_off_mins" in
            ''|0*|*[!0-9]*) die "значение --for должно быть целым числом минут 1..1440" ;;
          esac
          [ "$auto_off_mins" -le 1440 ] || die "значение --for не должно превышать 1440 минут"
        fi
        ;;
      off)
        [ "$#" -eq 1 ] || usage
        ;;
      *) usage ;;
    esac
    apply_switch switch_querylog "$action" "$confd"
    if [ -n "$auto_off_mins" ]; then
      self_script=$(command -v "$0" 2>/dev/null || printf '%s' "$0")
      (
        trap '' HUP
        sleep "$((auto_off_mins * 60))"
        exec sh "$self_script" querylog off
      ) </dev/null >/dev/null 2>&1 3>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
      log "автоотключение журнала запросов запланировано через ${auto_off_mins} мин."
    fi
    ;;
  flush)
    need_cmd curl
    for cache in cache_main cache_servfail; do
      code=$(curl -q -sS --noproxy '*' --connect-timeout 3 --max-time 10 \
        -o /dev/null -w '%{http_code}' "http://127.0.0.1:9099/plugins/$cache/flush") ||
        die "не удалось сбросить $cache"
      case "$cache:$code" in
        *:200|cache_servfail:404) ;;
        *) die "сброс $cache вернул HTTP $code" ;;
      esac
    done
    echo "кеш сброшен"
    ;;
  test)
    need_cmd dig
    endpoint=$(dns_probe_endpoint) || die "не удалось определить адрес DNS для проверки"
    host=${endpoint% *}
    port=${CHECK_PORT:-${endpoint##* }}
    failed=0
    for q in "dns.home.arpa A" "wb.home.arpa A" "ya.ru A" "example.com A" "doubleclick.net A"; do
      if answer=$(dig -r +time=3 +tries=1 +noall +comments +answer -p "$port" "@$host" "${q% *}" "${q##* }"); then
        status=$(printf '%s\n' "$answer" | sed -n 's/^;; ->>HEADER<<- .*status: \([A-Z0-9]*\),.*/\1/p')
        case "$status" in
          NOERROR|NXDOMAIN)
            records=$(printf '%s\n' "$answer" | awk '$3 == "IN" && ($4 == "A" || $4 == "CNAME") { printf " %s", $5 }')
            printf '%-24s -> %s%s\n' "$q" "$status" "$records" ;;
          *)
            printf '%-24s -> %s\n' "$q" "${status:-нет статуса DNS}" >&2
            failed=1 ;;
        esac
      else
        printf '%-24s -> ошибка dig (%s) %s\n' "$q" "$?" "$answer" >&2
        failed=1
      fi
    done
    exit "$failed"
    ;;
  *) usage ;;
esac
