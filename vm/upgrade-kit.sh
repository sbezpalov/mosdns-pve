#!/bin/sh
# mosdns-upgrade — безопасное обновление комплекта mosdns-pve на уже развёрнутой VM/LXC.
# Обновляет системные скрипты, сервисы, config.yaml (с сохранением listen) и добавляет
# недостающие шаблонные файлы (ad-zones.txt, lists/threat-*.txt и др.), НЕ перезаписывая
# пользовательские настройки, списки, токены и ключи. Перед применением запускает пробный
# экземпляр mosdns, а при сбое перезапуска или проверки DNS откатывает все изменения.
#
# Использование:
#   mosdns-upgrade --from КАТАЛОГ|АРХИВ.tar.gz [--sha256 HEX] [--dry-run] [--keep-config] [--with-zabbix] [--with-mcp] [--no-restart]
#
# Основные параметры:
#   --from PATH     путь к распакованному каталогу комплекта или архиву .tar.gz/.tgz
#   --sha256 HEX    ожидаемый SHA-256 архива (только для архива .tar.gz/.tgz)
#   --dry-run       показать план изменений и ничего не менять
#   --keep-config   не обновлять /etc/mosdns/config.yaml
#   --with-zabbix   обновить также скрипты Zabbix (иначе — только если уже установлены)
#   --with-mcp      установить/обновить также помощники и службу OpenRC mosdns-mcp (не трогая конфиг/ключи/токен)
#   --no-restart    не перезапускать сервис после обновления
set -eu

_self_dir=$(cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${MOSDNS_LIB:-}" ]; then
  _common_lib=$MOSDNS_LIB
elif [ -r "$_self_dir/common.sh" ]; then
  _common_lib=$_self_dir/common.sh
else
  _common_lib=/usr/local/lib/mosdns/common.sh
fi
# shellcheck source=vm/common.sh
. "$_common_lib"
export MOSDNS_LIB="$_common_lib"

from=
sha256_want=
dry_run=0
keep_config=0
with_zabbix=0
with_mcp=0
restart=1

while [ $# -gt 0 ]; do
  case "$1" in
    --from)
      [ $# -ge 2 ] || die "флагу --from нужно значение"
      from=$2; shift 2 ;;
    --sha256)
      [ $# -ge 2 ] || die "флагу --sha256 нужно значение"
      sha256_want=$2; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --keep-config) keep_config=1; shift ;;
    --with-zabbix) with_zabbix=1; shift ;;
    --with-mcp) with_mcp=1; shift ;;
    --no-restart) restart=0; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done

[ -n "$from" ] || die "укажите источник обновления: --from КАТАЛОГ|АРХИВ.tar.gz"
if [ -n "$sha256_want" ]; then
  printf '%s\n' "$sha256_want" | grep -Eq '^[0-9a-fA-F]{64}$' \
    || die "--sha256 должен содержать 64 шестнадцатеричных символа"
  sha256_want=$(printf '%s' "$sha256_want" | tr '[:upper:]' '[:lower:]')
fi

MOSDNS_DIR=${MOSDNS_DIR:-/etc/mosdns}
MOSDNS_LIB_DIR=${MOSDNS_LIB_DIR:-/usr/local/lib/mosdns}
INIT_DIR=${INIT_DIR:-/etc/init.d}
CONFD_DIR=${CONFD_DIR:-/etc/conf.d}
SYSCTL_DIR=${SYSCTL_DIR:-/etc/sysctl.d}
LOGROTATE_DIR=${LOGROTATE_DIR:-/etc/logrotate.d}
PERIODIC_DIR=${PERIODIC_DIR:-/etc/periodic/daily}
ZABBIX_LIBEXEC_DIR=${ZABBIX_LIBEXEC_DIR:-/usr/local/libexec}
ZABBIX_CONFD_DIR=${ZABBIX_CONFD_DIR:-/etc/zabbix/zabbix_agent2.d}
MCP_SHARE_DIR=${MCP_SHARE_DIR:-/usr/local/share/mosdns-mcp}
SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}

need_cmd awk cmp mktemp

WORK=
stage_tmp=
publishing=0

remove_work() (
  [ -d "$1" ] && [ ! -L "$1" ] && [ "$(cd -- "$1" && pwd -P)" = "$1" ] || exit 1
  journal=$1/stage-path
  if [ -e "$journal" ] || [ -L "$journal" ]; then
    [ -f "$journal" ] && [ ! -L "$journal" ] || exit 1
    staged=$(cat -- "$journal") || exit 1
    case "$staged" in /*) ;; *) exit 1 ;; esac
    case "${staged##*/}" in .mosdns-upgrade.??????) ;; *) exit 1 ;; esac
    if [ -e "$staged" ] || [ -L "$staged" ]; then
      parent=${staged%/*}
      [ -f "$staged" ] && [ ! -L "$staged" ] &&
        [ "$(cd -- "${parent:-/}" && pwd -P)" = "${parent:-/}" ] || exit 1
      rm -f -- "$staged" || exit 1
    fi
  fi
  rm -rf -- "$1"
)

cleanup() {
  result=$?
  trap '' INT TERM
  trap - EXIT
  if [ "$publishing" -eq 1 ] && [ -d "$kit_pending" ]; then
    rollback_pending_kit "$restart" || log "ОШИБКА: копия для повторного восстановления в $kit_pending"
  fi
  if [ -n "$stage_tmp" ] && ! rm -f -- "$stage_tmp"; then
    log "ОШИБКА: не удалось убрать временный файл $stage_tmp"
    result=1
  elif [ -n "$WORK" ] && ! remove_work "$WORK"; then
    log "ОШИБКА: не удалось убрать рабочий каталог $WORK"
    result=1
  fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Снимок восстанавливаем до чтения нового источника. План и публикацию защищает
# та же блокировка обслуживания, которую используют остальные операции.
if [ "$dry_run" -eq 0 ]; then
  lock_maintenance "$MAINTENANCE_LOCK" upgrade
  (umask 022; mkdir -p -- "$pending_root")
  physical_pending_root=$(cd -- "$pending_root" && pwd -P)
  work_path=${physical_pending_root%/}/.mosdns-upgrade.work
  try_lock_kit_publication || die "не удалось получить блокировку публикации комплекта"
  if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
    if [ "$restart" -eq 1 ] && [ -f "$kit_pending/.restart" ]; then need_cmd dig; fi
    rollback_pending_kit "$restart" || die "не удалось завершить предыдущий откат, копия в $kit_pending"
  fi
  if [ -e "$work_path" ] || [ -L "$work_path" ]; then
    remove_work "$work_path" || die "не удалось убрать рабочий каталог $work_path"
  fi
  (umask 077; mkdir -- "$work_path")
  WORK=$work_path
else
  if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
    log 'ПРЕДУПРЕЖДЕНИЕ: dry-run показывает файлы прерванного обновления до восстановления'
  fi
  tmp_root=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
  WORK=$(mktemp -d "${tmp_root%/}/mosdns-upgrade.XXXXXX")
fi
PLAN_DIR=$WORK/plan
mkdir -p "$PLAN_DIR"

# ---------------------------------------------------------------- источник комплекта
SRC=
if [ -d "$from" ]; then
  [ -z "$sha256_want" ] || die "--sha256 применим только к архиву, не к каталогу"
  SRC=$(cd -- "$from" && pwd)
elif [ -f "$from" ]; then
  need_cmd python3 sha256sum cp
  snapshot=$WORK/kit.tar.gz
  cp -- "$from" "$snapshot" || die "не удалось скопировать архив: $from"
  if [ -n "$sha256_want" ]; then
    have=$(sha256sum "$snapshot")
    have=${have%% *}
    [ "$have" = "$sha256_want" ] || die "SHA-256 архива не совпадает: ожидалось $sha256_want, получено $have"
    log "SHA-256 архива совпадает ($have)"
  fi
  mkdir -p "$WORK/extract"
  _kit_helper=$(mosdns_kit_helper)
  if [ -r "$_kit_helper" ]; then
    python3 -B -X utf8 "$_kit_helper" extract-tar "$snapshot" "$WORK/extract" || die "ошибка распаковки архива $from"
  else
    python3 -B -X utf8 - "$snapshot" "$WORK/extract" <<'PY' || die "ошибка распаковки архива $from"
from pathlib import Path, PurePosixPath
import sys
import tarfile

archive_path = Path(sys.argv[1])
extract_root = Path(sys.argv[2]).resolve()
max_members = 5000
max_bytes = 64 * 1024 * 1024
chunk_size = 64 * 1024

try:
    with tarfile.open(archive_path, "r|gz") as archive:
        member_count = 0
        total_bytes = 0
        while True:
            member = archive.next()
            if member is None:
                break
            member_count += 1
            if member_count > max_members:
                print("ОШИБКА: архив содержит слишком много записей", file=sys.stderr)
                sys.exit(1)
            if not (member.isfile() or member.isdir()):
                print(f"ОШИБКА: архив содержит недопустимые типы записей: {member.name}", file=sys.stderr)
                sys.exit(1)
            name = member.name
            if not name or "\x00" in name or "\\" in name or name.startswith("/"):
                print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                sys.exit(1)
            parts = PurePosixPath(name).parts
            if (parts and ":" in parts[0]) or any(part == ".." for part in parts):
                print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                sys.exit(1)
            if member.size < 0:
                print(f"ОШИБКА: некорректный размер записи в архиве: {name}", file=sys.stderr)
                sys.exit(1)
            if total_bytes + member.size > max_bytes:
                print("ОШИБКА: распакованный размер архива превышает 64 МиБ", file=sys.stderr)
                sys.exit(1)
            dest = (extract_root / Path(*parts)).resolve()
            if dest != extract_root and extract_root not in dest.parents:
                print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                sys.exit(1)
            if member.isdir():
                dest.mkdir(parents=True, exist_ok=True)
            else:
                dest.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as src, dest.open("xb") as dst:
                    while True:
                        chunk = src.read(chunk_size)
                        if not chunk:
                            break
                        total_bytes += len(chunk)
                        if total_bytes > max_bytes:
                            print("ОШИБКА: распакованный размер архива превышает 64 МиБ", file=sys.stderr)
                            sys.exit(1)
                        dst.write(chunk)
except (tarfile.TarError, EOFError, OSError) as error:
    print(f"ОШИБКА: не удалось прочитать архив: {error}", file=sys.stderr)
    sys.exit(1)
PY
  fi
  if [ -f "$WORK/extract/config.yaml" ] && [ -f "$WORK/extract/update-lists.sh" ]; then
    SRC=$WORK/extract
  else
    sub_found=
    sub_count=0
    for d in "$WORK/extract"/*; do
      [ -d "$d" ] || continue
      if [ -f "$d/config.yaml" ] && [ -f "$d/update-lists.sh" ]; then
        sub_found=$d
        sub_count=$((sub_count + 1))
      fi
    done
    [ "$sub_count" -eq 1 ] || die "в архиве $from не найден корень комплекта mosdns-pve"
    SRC=$sub_found
  fi
else
  die "источник не найден: $from"
fi

for req in \
  "$SRC/config.yaml" \
  "$SRC/update-lists.sh" \
  "$SRC/vm/common.sh" \
  "$SRC/vm/mosdns_kit.py" \
  "$SRC/vm/flatten-dlc.py" \
  "$SRC/vm/threat-feeds.py" \
  "$SRC/vm/inco-enterprise-ca.pem" \
  "$SRC/vm/install-mosdns.sh" \
  "$SRC/vm/mosdns-ctl.sh" \
  "$SRC/vm/firstboot.sh" \
  "$SRC/vm/upgrade-kit.sh" \
  "$SRC/vm/openrc-mosdns" \
  "$SRC/vm/confd-mosdns" \
  "$SRC/vm/sysctl-mosdns.conf" \
  "$SRC/vm/logrotate-mosdns" \
  "$SRC/vm/periodic-mosdns-update-lists" \
  "$SRC/mosdns/ad-zones.txt" \
  "$SRC/mosdns/conf.d/forward-ad.yaml" \
  "$SRC/mosdns/conf.d/aaaa-policy.pass.yaml" \
  "$SRC/mosdns/conf.d/aaaa-policy.block.yaml" \
  "$SRC/mosdns/lists/threat-domains.txt" \
  "$SRC/mosdns/lists/threat-ips.txt"; do
  [ -f "$req" ] && [ ! -L "$req" ] && [ -r "$req" ] || die "в источнике отсутствует обязательный файл: $req"
done
export MOSDNS_KIT_HELPER="$SRC/vm/mosdns_kit.py"
cache_helper="$SRC/vm/prepare-cache.py"
if { [ ! -f "$cache_helper" ] || [ -L "$cache_helper" ] || [ ! -r "$cache_helper" ]; } &&
  grep -Fq -e '/usr/local/lib/mosdns/prepare-cache.py' -e 'command_args="openrc-run"' "$SRC/vm/openrc-mosdns"; then
  die "в источнике отсутствует обязательный файл: $cache_helper"
fi
startup_helper="$SRC/vm/start-mosdns.py"
if { [ ! -f "$startup_helper" ] || [ -L "$startup_helper" ] || [ ! -r "$startup_helper" ]; } &&
  grep -Fq 'start-mosdns.py' "$SRC/vm/mosdns-ctl.sh"; then
  die "нет помощника запуска start-mosdns.py в комплекте"
fi

# ---------------------------------------------------------------- подготовка config.yaml
read_listeners() {
  rm -f -- "$WORK/listeners.json" || return 1
  mosdns_config_json "$1" "$WORK/listeners.json" || return 1
  python3 -B -X utf8 - "$WORK/listeners.json" "$2" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    config = json.load(stream)

if sys.argv[2] == "check-api" and (config.get("api") or {}).get("http") != "127.0.0.1:9099":
    sys.exit("config.yaml обязан оставлять api.http на 127.0.0.1:9099")

listeners = []
for protocol in ("udp", "tcp"):
    plugins = [p for p in config.get("plugins", []) if p.get("type") == f"{protocol}_server"]
    if len(plugins) != 1:
        sys.exit(f"ожидается один {protocol}_server в config.yaml")
    address = plugins[0].get("args", {}).get("listen")
    if not isinstance(address, str) or not re.fullmatch(r"[A-Za-z0-9._%:\[\]-]+", address):
        sys.exit(f"не удалось прочитать listen для {protocol}_server")
    listeners.append(address)
print(*listeners)
PY
}

# В штатном шаблоне имена секций известны. После переноса проверяем результат
# штатным парсером или побайтовым сравнением с работающей копией шаблона.
render_listeners() {
  awk -v udp="$2" -v tcp="$3" '
    /^[[:space:]]*-[[:space:]]*tag:[[:space:]]*udp_server([[:space:]]|$)/ { role = "udp"; print; next }
    /^[[:space:]]*-[[:space:]]*tag:[[:space:]]*tcp_server([[:space:]]|$)/ { role = "tcp"; print; next }
    /^[[:space:]]*-[[:space:]]*tag:/ { role = ""; print; next }
    role != "" && /^[[:space:]]*listen:[[:space:]]*/ {
      count[role]++
      sub(/listen:[^\r]*/, "listen: \"" (role == "udp" ? udp : tcp) "\"")
    }
    { print }
    END { exit !(count["udp"] == 1 && count["tcp"] == 1) }
  ' "$1"
}

stage_config() {
  src_cfg=$1
  cur_cfg=$2
  out_cfg=$3
  if [ -e "$cur_cfg" ] && [ ! -r "$cur_cfg" ]; then
    die "не удалось прочитать действующий config.yaml"
  fi
  if [ -x "$MOSDNS_BIN" ]; then
    need_cmd python3
    if [ -r "$cur_cfg" ]; then
      expected=$(read_listeners "$cur_cfg" keep-api) || die "не удалось определить привязки действующего config.yaml; используйте --keep-config"
    else
      expected=$(read_listeners "$src_cfg" check-api) || die "не удалось разобрать config.yaml из комплекта"
    fi
    render_listeners "$src_cfg" "${expected%% *}" "${expected#* }" > "$out_cfg" || die "не удалось перенести привязки в config.yaml из комплекта"
    actual=$(read_listeners "$out_cfg" check-api) || die "не удалось проверить подготовленный config.yaml"
    [ "$actual" = "$expected" ] || die "подготовленный config.yaml изменяет привязки DNS"
    return 0
  fi

  # Без mosdns разрешаем сохранение существующих привязок только для точной
  # копии штатного шаблона с изменёнными значениями listen.
  cp "$src_cfg" "$out_cfg" || die "не удалось подготовить config.yaml"
  if [ -r "$cur_cfg" ] && ! cmp -s "$cur_cfg" "$src_cfg"; then
    expected=$(awk '
      /^[[:space:]]*-[[:space:]]*tag:[[:space:]]*udp_server[[:space:]]*$/ { role = "udp"; next }
      /^[[:space:]]*-[[:space:]]*tag:[[:space:]]*tcp_server[[:space:]]*$/ { role = "tcp"; next }
      /^[[:space:]]*-[[:space:]]*tag:/ { role = ""; next }
      role != "" && /^[[:space:]]*listen:[[:space:]]*/ {
        value = $0
        sub(/^[[:space:]]*listen:[[:space:]]*/, "", value)
        sub(/\r$/, "", value)
        if (value !~ /^"[]A-Za-z0-9._%:[-]+"$/) { bad = 1; next }
        count[role]++
        listen[role] = substr(value, 2, length(value) - 2)
      }
      END {
        if (bad || count["udp"] != 1 || count["tcp"] != 1) exit 1
        print listen["udp"], listen["tcp"]
      }
    ' "$cur_cfg") || die "не удалось прочитать привязки без mosdns; используйте --keep-config"
    if ! render_listeners "$src_cfg" "${expected%% *}" "${expected#* }" > "$out_cfg" ||
      ! cmp -s "$cur_cfg" "$out_cfg"; then
      die "без mosdns нельзя проверить привязки действующего config.yaml; используйте --keep-config"
    fi
  fi
  mosdns_api_loopback_block "$out_cfg" || die "config.yaml обязан оставлять api.http на 127.0.0.1:9099"
}

STAGED_CONFIG=$WORK/config.yaml
if [ "$keep_config" -eq 0 ]; then
  stage_config "$SRC/config.yaml" "$MOSDNS_DIR/config.yaml" "$STAGED_CONFIG"
fi

# ---------------------------------------------------------------- план изменений
plan_count=0
skip_count=0
keep_count=0
mosdns_restart_needed=0

add_plan() { # POLICY MODE SRC DEST SCOPE(etc|service|sys)
  policy=$1
  mode=$2
  src_file=$3
  dest_file=$4
  scope=$5

  [ -f "$src_file" ] && [ ! -L "$src_file" ] && [ -r "$src_file" ] \
    || die "некорректный файл источника: $src_file"

  action=
  if [ ! -e "$dest_file" ] && [ ! -L "$dest_file" ]; then
    action=ADD
  elif [ -e "$dest_file" ] && [ ! -f "$dest_file" ]; then
    die "ожидался обычный файл назначения: $dest_file"
  elif [ "$policy" = always ]; then
    if cmp -s "$src_file" "$dest_file"; then
      skip_count=$((skip_count + 1))
      return 0
    fi
    action=UPDATE
  else
    keep_count=$((keep_count + 1))
    if [ "$dry_run" -eq 1 ]; then
      printf 'СОХРАНИТЬ  %s\n' "$dest_file"
    fi
    return 0
  fi

  plan_count=$((plan_count + 1))
  printf '%s' "$action" > "$PLAN_DIR/$plan_count.action"
  printf '%s' "$mode" > "$PLAN_DIR/$plan_count.mode"
  printf '%s' "$src_file" > "$PLAN_DIR/$plan_count.src"
  printf '%s' "$dest_file" > "$PLAN_DIR/$plan_count.dest"
  printf '%s' "$scope" > "$PLAN_DIR/$plan_count.scope"
  case "$scope" in etc|service) mosdns_restart_needed=1 ;; esac
  if [ "$dry_run" -eq 1 ]; then
    case "$action" in
      ADD)    printf 'ДОБАВИТЬ   %s (%s)\n' "$dest_file" "$mode" ;;
      UPDATE) printf 'ОБНОВИТЬ   %s (%s)\n' "$dest_file" "$mode" ;;
    esac
  fi
}

# Системные компоненты комплекта
add_plan always 0644 "$SRC/vm/common.sh"                     "$MOSDNS_LIB_DIR/common.sh" service
add_plan always 0644 "$SRC/vm/mosdns_kit.py"                 "$MOSDNS_LIB_DIR/mosdns_kit.py" service
if [ -e "$SRC/mosdns/mosdns-release.sha256" ] || [ -L "$SRC/mosdns/mosdns-release.sha256" ]; then
  add_plan always 0644 "$SRC/mosdns/mosdns-release.sha256"   "$MOSDNS_LIB_DIR/mosdns-release.sha256" sys
fi
if [ -e "$cache_helper" ] || [ -L "$cache_helper" ]; then
  add_plan always 0644 "$cache_helper" "$MOSDNS_LIB_DIR/prepare-cache.py" service
fi
if [ -e "$startup_helper" ] || [ -L "$startup_helper" ]; then
  add_plan always 0644 "$startup_helper" "$MOSDNS_LIB_DIR/start-mosdns.py" service
fi
add_plan always 0644 "$SRC/vm/flatten-dlc.py"                "$MOSDNS_LIB_DIR/flatten-dlc.py" sys
if [ -e "$SRC/vm/explain-domain.py" ] || [ -L "$SRC/vm/explain-domain.py" ]; then
  add_plan always 0644 "$SRC/vm/explain-domain.py"           "$MOSDNS_LIB_DIR/explain-domain.py" sys
fi
add_plan always 0644 "$SRC/vm/threat-feeds.py"               "$MOSDNS_LIB_DIR/threat-feeds.py" sys
add_plan always 0644 "$SRC/vm/inco-enterprise-ca.pem"        "$MOSDNS_LIB_DIR/inco-enterprise-ca.pem" sys
add_plan always 0755 "$SRC/vm/install-mosdns.sh"             "$MOSDNS_SBIN_DIR/mosdns-install" sys
add_plan always 0755 "$SRC/vm/mosdns-ctl.sh"                 "$MOSDNS_SBIN_DIR/mosdns-ctl" service
add_plan always 0755 "$SRC/vm/firstboot.sh"                  "$MOSDNS_SBIN_DIR/mosdns-firstboot" sys
add_plan always 0755 "$SRC/vm/upgrade-kit.sh"                "$MOSDNS_SBIN_DIR/mosdns-upgrade" sys
add_plan always 0755 "$SRC/update-lists.sh"                  "$MOSDNS_SBIN_DIR/mosdns-update-lists" sys
add_plan always 0755 "$SRC/vm/openrc-mosdns"                 "$INIT_DIR/mosdns" service
add_plan always 0644 "$SRC/vm/sysctl-mosdns.conf"            "$SYSCTL_DIR/90-mosdns.conf" sys
add_plan always 0644 "$SRC/vm/logrotate-mosdns"              "$LOGROTATE_DIR/mosdns" sys
add_plan always 0755 "$SRC/vm/periodic-mosdns-update-lists"  "$PERIODIC_DIR/mosdns-update-lists" sys

# Необязательные хелперы Zabbix (существующий zabbix_agent2.d/mosdns.conf не перезаписываем)
if [ "$with_zabbix" -eq 1 ] || [ -e "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" ] || [ -e "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" ]; then
  if [ -e "$SRC/zabbix/libexec/mosdns-metrics.sh" ] || [ -L "$SRC/zabbix/libexec/mosdns-metrics.sh" ]; then
    add_plan always 0755 "$SRC/zabbix/libexec/mosdns-metrics.sh" "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" sys
  fi
  if [ -e "$SRC/zabbix/install-agent.sh" ] || [ -L "$SRC/zabbix/install-agent.sh" ]; then
    add_plan always 0755 "$SRC/zabbix/install-agent.sh" "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" sys
  fi
  if [ -e "$SRC/zabbix/zabbix_agent2.d/mosdns.conf" ] || [ -L "$SRC/zabbix/zabbix_agent2.d/mosdns.conf" ]; then
    add_plan missing 0644 "$SRC/zabbix/zabbix_agent2.d/mosdns.conf" "$ZABBIX_CONFD_DIR/mosdns.conf" sys
  fi
fi

# Необязательные хелперы MCP (существующие /etc/conf.d/mosdns-mcp, токен и TLS не перезаписываются)
if [ "$with_mcp" -eq 1 ] || [ -e "$MOSDNS_SBIN_DIR/mosdns-mcp-install" ] || [ -e "$INIT_DIR/mosdns-mcp" ]; then
  for pair in \
    "0755:$SRC/vm/install-mcp.sh:$MOSDNS_SBIN_DIR/mosdns-mcp-install" \
    "0755:$SRC/mcp/scripts/gen-self-signed-cert.sh:$ZABBIX_LIBEXEC_DIR/mosdns-mcp-gen-cert" \
    "0755:$SRC/mcp/openrc/mosdns-mcp:$INIT_DIR/mosdns-mcp" \
    "0644:$SRC/mcp/logrotate-mosdns-mcp:$LOGROTATE_DIR/mosdns-mcp" \
    "0644:$SRC/mcp/mosdns-mcp.env.example:$MCP_SHARE_DIR/mosdns-mcp.env.example"; do
    m_mode=${pair%%:*}; m_rest=${pair#*:}
    m_src=${m_rest%%:*}; m_dst=${m_rest#*:}
    if [ -e "$m_src" ] || [ -L "$m_src" ]; then
      add_plan always "$m_mode" "$m_src" "$m_dst" sys
    fi
  done
fi

# Шаблоны политик и основная конфигурация /etc/mosdns
add_plan always 0644 "$SRC/mosdns/conf.d/aaaa-policy.pass.yaml"  "$MOSDNS_DIR/conf.d/aaaa-policy.pass.yaml" etc
add_plan always 0644 "$SRC/mosdns/conf.d/aaaa-policy.block.yaml" "$MOSDNS_DIR/conf.d/aaaa-policy.block.yaml" etc
if [ "$keep_config" -eq 0 ]; then
  add_plan always 0644 "$STAGED_CONFIG" "$MOSDNS_DIR/config.yaml" etc
else
  keep_count=$((keep_count + 1))
  [ "$dry_run" -eq 0 ] || printf 'СОХРАНИТЬ  %s (--keep-config)\n' "$MOSDNS_DIR/config.yaml"
fi

# Сохраняемые конфигурации и обновление исходного шаблона внешнего маршрута.
add_plan missing 0644 "$SRC/vm/confd-mosdns"                 "$CONFD_DIR/mosdns" sys
add_plan missing 0644 "$SRC/mosdns/update-lists.conf"        "$MOSDNS_DIR/update-lists.conf" etc
add_plan missing 0644 "$SRC/mosdns/ad-zones.txt"             "$MOSDNS_DIR/ad-zones.txt" etc
add_plan missing 0644 "$SRC/mosdns/conf.d/forward-ad.yaml"   "$MOSDNS_DIR/conf.d/forward-ad.yaml" etc
add_plan missing 0644 "$SRC/mosdns/conf.d/forward-local.yaml" "$MOSDNS_DIR/conf.d/forward-local.yaml" etc
router_seed=$SRC/mosdns/conf.d/forward-router.yaml
if [ ! -e "$MOSDNS_DIR/conf.d/forward-router.yaml" ] && [ ! -L "$MOSDNS_DIR/conf.d/forward-router.yaml" ] &&
  [ -r "$MOSDNS_DIR/conf.d/forward-local.yaml" ]; then
  first_local=$(awk '/^[[:space:]]*addr:[[:space:]]*/ { sub(/^[[:space:]]*addr:[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); gsub(/[\042\047\r]/, ""); if ($0 != "" && $0 !~ /[[:space:]]/) { print; exit } }' "$MOSDNS_DIR/conf.d/forward-local.yaml" || true)
  if [ -n "$first_local" ]; then
    router_seed=$WORK/forward-router.yaml
    cat > "$router_seed" <<YAML
# Резолвер роутера для частных PTR (перенесено из первого адреса forward-local.yaml при обновлении).
plugins:
  - tag: forward_router
    type: forward
    args:
      upstreams:
        - tag: router_1
          addr: "$first_local"
YAML
  fi
fi
add_plan missing 0644 "$router_seed" "$MOSDNS_DIR/conf.d/forward-router.yaml" etc
stock_manifest=$MOSDNS_DIR/.stock-manifest.sha256
foreign_config="$MOSDNS_DIR/conf.d/forward-foreign.yaml"
foreign_policy=missing
foreign_is_stock=0
# Обновляем только точные копии прежних шаблонов (по .stock-manifest или историческим SHA-256).
if [ -f "$foreign_config" ] && [ ! -L "$foreign_config" ]; then
  if [ -f "$stock_manifest" ] && [ ! -L "$stock_manifest" ] &&
    python3 -B "$SRC/vm/mosdns_kit.py" stock-manifest match "$stock_manifest" "$MOSDNS_DIR" conf.d/forward-foreign.yaml; then
    foreign_is_stock=1
  elif foreign_sha=$(sha256sum 2>/dev/null < "$foreign_config"); then
    case "${foreign_sha%% *}" in
      43b201a1a914562e6efce6c35040bcb8515d61b3d50f53aff663f77082c5beef|\
      9c2bceb89f564bcd57aa04387658a1e4fdcc20890f76b30c75a723950a33535f|\
      98a2ddf8e0ab724d114a5ea0b3d23ee9a52cd1eb7d3d939238b1818aeec7dcdc) foreign_is_stock=1 ;;
    esac
  fi
  if [ "$keep_config" -eq 0 ] && [ "$foreign_is_stock" -eq 1 ]; then
    foreign_policy=always
  fi
fi
add_plan "$foreign_policy" 0644 "$SRC/mosdns/conf.d/forward-foreign.yaml" "$foreign_config" etc
add_plan missing 0644 "$SRC/mosdns/conf.d/aaaa-policy.yaml"  "$MOSDNS_DIR/conf.d/aaaa-policy.yaml" etc

allow_policy=missing
if [ -f "$stock_manifest" ] && [ ! -L "$stock_manifest" ] &&
  [ -f "$MOSDNS_DIR/allow-domains.txt" ] && [ ! -L "$MOSDNS_DIR/allow-domains.txt" ] &&
  python3 -B "$SRC/vm/mosdns_kit.py" stock-manifest match "$stock_manifest" "$MOSDNS_DIR" allow-domains.txt; then
  allow_policy=always
fi
add_plan "$allow_policy" 0644 "$SRC/mosdns/allow-domains.txt" "$MOSDNS_DIR/allow-domains.txt" etc

for f in ads-exceptions bogus-ips extra-allow extra-block extra-ru force-block hosts-home hosts-override lan-clients local-records local-zones private-nets ptr-nets; do
  if [ -e "$SRC/mosdns/$f.txt" ] || [ -L "$SRC/mosdns/$f.txt" ]; then
    add_plan missing 0644 "$SRC/mosdns/$f.txt" "$MOSDNS_DIR/$f.txt" etc
  fi
done
for f in ru-domains ads-domains geoip-ru threat-domains threat-ips; do
  if [ -e "$SRC/mosdns/lists/$f.txt" ] || [ -L "$SRC/mosdns/lists/$f.txt" ]; then
    add_plan missing 0644 "$SRC/mosdns/lists/$f.txt" "$MOSDNS_DIR/lists/$f.txt" etc
  fi
done

# Актуализируем стоковый манифест под подтверждённый или новый стоковый набор.
stock_stage_dir=$WORK/stock-stage
mkdir -p "$stock_stage_dir/conf.d"
stock_rels=
if [ "$keep_config" -eq 0 ]; then
  cp "$STAGED_CONFIG" "$stock_stage_dir/config.yaml"
  stock_rels="$stock_rels config.yaml"
elif [ -f "$stock_manifest" ] && [ ! -L "$stock_manifest" ] &&
  [ -f "$MOSDNS_DIR/config.yaml" ] && [ ! -L "$MOSDNS_DIR/config.yaml" ] &&
  python3 -B "$SRC/vm/mosdns_kit.py" stock-manifest match "$stock_manifest" "$MOSDNS_DIR" config.yaml; then
  cp "$MOSDNS_DIR/config.yaml" "$stock_stage_dir/config.yaml"
  stock_rels="$stock_rels config.yaml"
fi
if [ "$foreign_policy" = always ] || { [ ! -e "$foreign_config" ] && [ ! -L "$foreign_config" ]; }; then
  cp "$SRC/mosdns/conf.d/forward-foreign.yaml" "$stock_stage_dir/conf.d/forward-foreign.yaml"
  stock_rels="$stock_rels conf.d/forward-foreign.yaml"
elif [ "$foreign_is_stock" -eq 1 ]; then
  cp "$foreign_config" "$stock_stage_dir/conf.d/forward-foreign.yaml"
  stock_rels="$stock_rels conf.d/forward-foreign.yaml"
fi
if [ "$allow_policy" = always ] || { [ ! -e "$MOSDNS_DIR/allow-domains.txt" ] && [ ! -L "$MOSDNS_DIR/allow-domains.txt" ]; }; then
  cp "$SRC/mosdns/allow-domains.txt" "$stock_stage_dir/allow-domains.txt"
  stock_rels="$stock_rels allow-domains.txt"
fi
if [ -n "$stock_rels" ]; then
  # shellcheck disable=SC2086
  python3 -B -X utf8 "$SRC/vm/mosdns_kit.py" stock-manifest write "$stock_stage_dir" "$WORK/stock-manifest.sha256" $stock_rels
  add_plan always 0644 "$WORK/stock-manifest.sha256" "$stock_manifest" etc
fi

if [ "$dry_run" -eq 1 ]; then
  printf 'Итого [dry-run]: изменить=%s, без изменений=%s, сохранено=%s\n' "$plan_count" "$skip_count" "$keep_count"
  exit 0
fi

if [ "$plan_count" -eq 0 ]; then
  log "комплект уже актуален, изменений нет (проверено файлов: $skip_count, сохранено: $keep_count)"
  exit 0
fi

# ---------------------------------------------------------------- пробный запуск
if [ -x "$MOSDNS_BIN" ]; then
  need_cmd dig
  copy_tree "$MOSDNS_DIR" "$WORK/trial-tree" || die "не удалось скопировать текущую конфигурацию для проверки"
  idx=1
  while [ "$idx" -le "$plan_count" ]; do
    scope=$(cat "$PLAN_DIR/$idx.scope")
    if [ "$scope" = etc ]; then
      src_file=$(cat "$PLAN_DIR/$idx.src")
      dest_file=$(cat "$PLAN_DIR/$idx.dest")
      rel=${dest_file#"$MOSDNS_DIR"/}
      trial_file=$WORK/trial-tree/$rel
      mkdir -p "$(dirname -- "$trial_file")"
      # Повторяем реальную подмену пути без записи через скопированную ссылку.
      rm -f -- "$trial_file" || die "не удалось убрать предыдущую версию файла проверки: $rel"
      cp "$src_file" "$trial_file" || die "не удалось подготовить файл проверки: $rel"
    fi
    idx=$((idx + 1))
  done
  if [ -r "$WORK/trial-tree/hosts-home.txt" ] || [ -r "$WORK/trial-tree/generated/hosts-node.txt" ]; then
    MOSDNS_DIR="$WORK/trial-tree" MOSDNS_LIB="$SRC/vm/common.sh" \
      sh "$SRC/vm/mosdns-ctl.sh" gen-ptr || die "не удалось собрать PTR для пробного запуска"
  fi
  trial_start "$WORK/trial-tree" "$(dirname -- "$_common_lib")/start-mosdns.py" 9>&- \
    || die "пробный запуск с обновлённой конфигурацией не удался; система не изменена"
fi

# ---------------------------------------------------------------- резервная копия и подмена
backup_stage=$WORK/backup
(umask 077; mkdir -- "$backup_stage")

idx=1
while [ "$idx" -le "$plan_count" ]; do
  dest_file=$(cat "$PLAN_DIR/$idx.dest")
  save_snapshot_file "$backup_stage" "$idx" "$dest_file" || die "не удалось создать резервную копию $dest_file"
  idx=$((idx + 1))
done
# При первом добавлении/обновлении hosts-home.txt обновление также публикует производные файлы в generated/.
backup_count=$plan_count
if [ -r "$MOSDNS_DIR/hosts-home.txt" ] || [ -r "$SRC/mosdns/hosts-home.txt" ]; then
  for gen_name in ptr-home.txt local-names.txt hosts-node.txt; do
    gen_path=$MOSDNS_DIR/generated/$gen_name
    backup_count=$((backup_count + 1))
    save_snapshot_file "$backup_stage" "$backup_count" "$gen_path" || die "не удалось создать резервную копию $gen_path"
  done
fi
printf '%s\n' "$backup_count" > "$backup_stage/count"

lock_startup || die "не удалось получить блокировку запуска"
publishing=1
mv -fT "$backup_stage" "$kit_pending"

idx=1
while [ "$idx" -le "$plan_count" ]; do
  src_file=$(cat "$PLAN_DIR/$idx.src")
  dest_file=$(cat "$PLAN_DIR/$idx.dest")
  mode=$(cat "$PLAN_DIR/$idx.mode")
  dest_dir=$(dirname -- "$dest_file")
  (umask 022; mkdir -p -- "$dest_dir")
  dest_dir=$(cd -- "$dest_dir" && pwd -P)
  stage_tmp=$(mktemp "${dest_dir%/}/.mosdns-upgrade.XXXXXX")
  # Записываем путь до копирования. Если подмена прервётся, повтор удалит
  # точный временный файл рядом с назначением, не перебирая каталог.
  printf '%s\n' "$stage_tmp" > "$WORK/stage-path.next"
  mv -fT "$WORK/stage-path.next" "$WORK/stage-path"
  cp -f "$src_file" "$stage_tmp" || die "ошибка копирования в $dest_file"
  chmod "$mode" "$stage_tmp" || die "ошибка установки прав $mode для $dest_file"
  mv -fT "$stage_tmp" "$dest_file" || die "ошибка подмены $dest_file"
  stage_tmp=
  idx=$((idx + 1))
done

if [ -r "$MOSDNS_DIR/hosts-home.txt" ] || [ -r "$MOSDNS_DIR/generated/hosts-node.txt" ]; then
  MOSDNS_DIR="$MOSDNS_DIR" MOSDNS_LIB="$MOSDNS_LIB_DIR/common.sh" \
    sh "$MOSDNS_SBIN_DIR/mosdns-ctl" gen-ptr || die "ошибка пересборки PTR после обновления"
fi

should_restart=0
if [ "$restart" -eq 1 ] && [ "$mosdns_restart_needed" -eq 1 ]; then
  if [ "$RESTART_CMD" != "rc-service $SERVICE restart" ]; then
    should_restart=1
  elif command -v rc-service >/dev/null 2>&1 && rc-service "$SERVICE" status >/dev/null 2>&1; then
    should_restart=1
  fi
fi

if [ "$should_restart" -eq 1 ]; then
  need_cmd dig
  : > "$kit_pending/.restart"
  restart_pending_kit || die "перезапуск службы завершился ошибкой"
  wait_for_config_dns 10 || die "служба не подтвердила готовность после обновления"
  log "сервис перезапущен и отвечает"
fi

retire_pending_kit || die "не удалось подтвердить обновление комплекта"
publishing=0
log "комплект обновлён: применено файлов=$plan_count, без изменений=$skip_count, сохранено=$keep_count"
