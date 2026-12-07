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
    die "прервано обновление комплекта; запустите mosdns-ctl recover для восстановления"
  fi
}

try_lock_kit_publication() {
  exec 6>>"$kit_pending.flock" || return 1
  flock -n -E 75 6
}

# Блокировка чтения конфигурации остаётся у стартующего mosdns до загрузки входных файлов.
lock_startup() {
  startup_dir=${1:-$MOSDNS_DIR}
  (umask 022; mkdir -p -- "$startup_dir") || return 1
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

# copy_tree SRC DST — копия «живого» дерева конфигурации для пробного запуска
# (без каталога state и служебных .update.*).
copy_tree() {
  src=$1
  dst=$2
  mkdir -p "$dst/lists" "$dst/generated" "$dst/state" "$dst/conf.d" || return 1
  cp -f "$src/config.yaml" "$dst/" || return 1
  if [ -d "$src/conf.d" ]; then
    cp -RP "$src/conf.d/." "$dst/conf.d/" || return 1
  fi
  for f in "$src"/*.txt "$src"/*.yaml "$src"/*.yml "$src"/*.json "$src"/*.pem "$src"/*.crt "$src"/*.key \
    "$src"/lists/*.txt "$src"/generated/*.txt; do
    [ -e "$f" ] || continue
    relative=${f#"$src"/}
    [ "$relative" != config.yaml ] || continue
    cp -f "$f" "$dst/$relative" || return 1
  done
}

mosdns_config_json() {
  "$MOSDNS_BIN" config conv -i "$1" -o "$2" >/dev/null 2>&1
}

# listener_config CONFIG DIR MODE ... — читает дерево конфигурации через штатный парсер.
# Код остаётся в common.sh: прежние обновляторы копируют только известные файлы комплекта.
listener_config() (
  config=$1
  directory=$2
  mode=$3
  shift 3
  parsed=$(mktemp -d) || exit 1
  trap 'rm -rf -- "$parsed"' EXIT
  mosdns_config_json "$config" "$parsed/config.json" || {
    log "не удалось разобрать конфигурацию $config"
    exit 1
  }
  python3 -B -X utf8 - "$mode" "$MOSDNS_BIN" "$parsed/config.json" "$directory" "$@" <<'PY'
import ipaddress
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path


SERVER_TRANSPORTS = {
    "udp_server": "udp",
    "tcp_server": "tcp",
    "http_server": "tcp",
    "quic_server": "udp",
}


def read_config(binary, path):
    with tempfile.TemporaryDirectory(prefix="mosdns-include-") as work:
        parsed = Path(work) / "config.json"
        subprocess.run(
            [binary, "config", "conv", "-i", path, "-o", parsed],
            check=True, stdout=subprocess.DEVNULL, timeout=30,
        )
        return json.loads(parsed.read_bytes())


def plugins_in_order(binary, directory, config, parents):
    # mosdns v5 загружает include относительно рабочего каталога до локальных plugins.
    for include in config.get("include") or []:
        path = (directory / include).resolve(strict=True)
        if path in parents:
            raise ValueError(f"циклический include: {path}")
        if len(parents) == 8:
            raise ValueError(f"слишком глубокий include: {path}")
        nested = read_config(binary, path)
        yield from plugins_in_order(binary, directory, nested, (*parents, path))
    yield from config.get("plugins") or []


def listeners(plugins):
    found = []
    plain_transports = set()
    for plugin in plugins:
        kind = plugin.get("type")
        if kind not in SERVER_TRANSPORTS:
            continue
        args = plugin.get("args")
        if not isinstance(args, dict):
            raise ValueError(f"некорректные args слушателя {plugin.get('tag') or kind}")
        transport = SERVER_TRANSPORTS[kind]
        listen = args.get("listen")
        if listen is None:
            listen = ""
        if not isinstance(listen, str):
            raise ValueError(f"некорректный listen у {plugin.get('tag') or kind}")
        plain = kind == "udp_server" or (
            kind == "tcp_server" and not listen.startswith("@") and not (args.get("cert") or args.get("key"))
        )
        if plain:
            plain_transports.add(transport)
        found.append((args, transport, plain))
    if plain_transports != {"udp", "tcp"}:
        raise ValueError("в конфигурации нужны обычные DNS-слушатели UDP и TCP")
    return found


def dns_endpoints(servers):
    for args, transport, plain in servers:
        if not plain:
            continue
        listen = args.get("listen") or "127.0.0.1:53"
        host, separator, port = listen.rpartition(":")
        if not separator or not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) <= 65535:
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        if host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
        elif ":" in host:
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        host = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(host, host)
        if not re.fullmatch(r"[A-Za-z0-9._%:-]+", host):
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        yield transport, host, int(port), args.get("entry")


def local_dns_ipv4(plugins, directory):
    for plugin in plugins:
        if plugin.get("tag") != "hosts_local" or plugin.get("type") != "hosts":
            continue
        args = plugin.get("args") or {}
        rules = list(args.get("entries") or [])
        for file in args.get("files") or []:
            with (directory / file).open(encoding="utf-8") as stream:
                rules.extend(line.partition("#")[0] for line in stream)
        addresses = []
        # mosdns assigns the last exact rule for a name, with files after inline entries.
        for rule in rules:
            fields = rule.split()
            if fields and fields[0].removeprefix("full:").lower().removesuffix(".") == "dns.home.arpa":
                addresses = fields[1:]
        ips = map(ipaddress.ip_address, addresses)
        return sorted({str(ip) for ip in ips if ip.version == 4})
    return []


def prepare_trial(config, plugins, servers, dns_port, api_port, plan_file, expected_a):
    if not all(0 < port <= 65535 for port in (dns_port, api_port)) or dns_port == api_port:
        raise ValueError("некорректные порты пробного запуска")
    api = config.get("api")
    if not isinstance(api, dict) or api.get("http") != "127.0.0.1:9099":
        raise ValueError("API mosdns должен слушать только 127.0.0.1:9099")
    api["http"] = f"127.0.0.1:{api_port}"
    primary = set()
    extra_ports = (port for port in range(dns_port + 1, 65536) if port != api_port)
    plan = [("tcp", api_port, 0)]
    for args, transport, plain in servers:
        if plain and transport not in primary:
            port = dns_port
            primary.add(transport)
        else:
            port = next(extra_ports, None)
            if port is None:
                raise ValueError("не хватает портов для пробного запуска")
        args["listen"] = f"127.0.0.1:{port}"
        probe = (transport, port, int(plain))
        if plain and args.get("entry") == "main" and expected_a:
            probe += (expected_a,)
        plan.append(probe)

    config.pop("include", None)
    config["plugins"] = plugins
    if plan_file:
        lines = [" ".join(map(str, probe)) for probe in plan]
        Path(plan_file).write_bytes(("\n".join(lines) + "\n").encode("ascii"))
    print(json.dumps(config))


def main():
    mode, binary, parsed, directory, *arguments = sys.argv[1:]
    sys.stdout.reconfigure(newline="\n")
    directory = Path(directory).resolve()
    config = json.loads(Path(parsed).read_bytes())
    plugins = list(plugins_in_order(binary, directory, config, ()))
    servers = listeners(plugins)
    endpoints = list(dns_endpoints(servers))
    expected_a = ""
    if mode == "verify":
        # Older installers apply one expectation to every listener.
        if all(entry == "main" for _, _, _, entry in endpoints):
            expected_a = ",".join(local_dns_ipv4(plugins, directory))
    elif mode == "verify-listeners" or (mode == "trial" and arguments[-1]):
        if any(entry == "main" for _, _, _, entry in endpoints):
            expected_a = ",".join(local_dns_ipv4(plugins, directory))
    if mode == "trial":
        dns, api, plan = arguments
        prepare_trial(config, plugins, servers, int(dns), int(api), plan, expected_a)
    elif mode in ("endpoints", "verify", "verify-listeners"):
        if mode == "verify" and expected_a:
            print("local_a", expected_a)
        for transport, host, port, entry in endpoints:
            if mode == "verify-listeners":
                policy = "main" if entry == "main" else "other"
                probe = (transport, host, port, policy)
                if policy == "main" and expected_a:
                    probe += (expected_a,)
                print(*probe)
            else:
                print(transport, host, port)
    else:
        raise ValueError("неизвестный режим проверки слушателей")


try:
    main()
except (OSError, ValueError, TypeError, subprocess.SubprocessError) as error:
    raise SystemExit(f"ОШИБКА: {error}") from None
PY
)

# render_listener_config CONFIG DNS_PORT API_PORT [PLAN]
render_listener_config() {
  listener_config "$1" "$(dirname -- "$1")" trial "$2" "$3" "${4:-}"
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
  plan=$(mosdns_listener_verification_plan "${2:-$MOSDNS_DIR/config.yaml}") || {
    log "не удалось подготовить проверку DNS"
    exit 1
  }
  while [ "$attempts" -gt 0 ]; do
    if [ -n "$watch_pid" ] && ! kill -0 "$watch_pid" 2>/dev/null; then
      log "процесс mosdns ($watch_pid) завершился до подтверждения DNS"
      exit 1
    fi
    if startup_read_lock "$MOSDNS_DIR"; then
      if failed=$(probe_dns_plan "$plan"); then exit 0; fi
    else
      failed="mosdns ещё загружает конфигурацию"
    fi
    unlock_startup
    if [ -n "$watch_pid" ] && ! kill -0 "$watch_pid" 2>/dev/null; then
      log "процесс mosdns ($watch_pid) завершился до подтверждения DNS"
      exit 1
    fi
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
