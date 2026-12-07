#!/bin/sh
# mosdns-upgrade — безопасное обновление комплекта mosdns-pve на уже развёрнутой VM/LXC.
# Обновляет системные скрипты, сервисы, config.yaml (с сохранением listen) и добавляет
# недостающие шаблонные файлы (ad-zones.txt, lists/threat-*.txt и др.), НЕ перезаписывая
# пользовательские настройки, списки, токены и ключи. Перед применением запускает пробный
# экземпляр mosdns, а при сбое перезапуска или проверки DNS откатывает все изменения.
#
# Использование:
#   mosdns-upgrade --from КАТАЛОГ|АРХИВ.tar.gz [--sha256 HEX] [--dry-run] [--keep-config] [--with-zabbix] [--no-restart]
#
# Основные параметры:
#   --from PATH     путь к распакованному каталогу комплекта или архиву .tar.gz/.tgz
#   --sha256 HEX    ожидаемый SHA-256 архива (только для архива .tar.gz/.tgz)
#   --dry-run       показать план изменений и ничего не менять
#   --keep-config   не обновлять /etc/mosdns/config.yaml
#   --with-zabbix   обновить также скрипты Zabbix (иначе — только если уже установлены)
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

from=
sha256_want=
dry_run=0
keep_config=0
with_zabbix=0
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
    --no-restart) restart=0; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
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
SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}

need_cmd awk cmp mktemp

WORK=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-upgrade.XXXXXX")
backup_stage=
PLAN_DIR=$WORK/plan
mkdir -p "$PLAN_DIR"

publishing=0

restart_service() {
  : > "$kit_pending/.restart-ready" || return 1
  # shellcheck disable=SC2086
  $RESTART_CMD 6>&- 9>&-
}

rollback_kit() {
  log "восстанавливаем прежние файлы комплекта"
  if ! restore_pending_kit; then
    log "ОШИБКА: не все файлы восстановлены; резервная копия в $kit_pending"
    return 1
  fi
  log "прежние файлы восстановлены"
  if [ "$restart" -eq 1 ] && [ -f "$kit_pending/.restart" ]; then
    restored_udp=
    if [ -f "$kit_pending/previous-udp" ]; then
      IFS= read -r restored_udp < "$kit_pending/previous-udp" || return 1
    fi
    if ! restart_service || ! wait_for_config_dns 10 "$restored_udp"; then
      log "ОШИБКА: файлы восстановлены, но сервис не подтвердил готовность"
      return 1
    fi
    log "сервис перезапущен с прежней конфигурацией"
  fi
  retire_pending_kit
}

cleanup() {
  result=$?
  trap '' INT TERM
  trap - EXIT
  if [ "$publishing" -eq 1 ] && [ -d "$kit_pending" ]; then
    rollback_kit || log "ОШИБКА: копия для повторного восстановления в $kit_pending"
  fi
  if [ -n "$backup_stage" ]; then rm -rf -- "$backup_stage"; fi
  rm -rf -- "$WORK"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Снимок восстанавливаем до чтения нового источника. План и публикацию защищает
# та же блокировка обслуживания, которую используют остальные операции.
if [ "$dry_run" -eq 0 ]; then
  lock_maintenance "$MAINTENANCE_LOCK" upgrade
  if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
    try_lock_kit_publication || die "не удалось получить блокировку публикации комплекта"
    if [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
      if [ "$restart" -eq 1 ] && [ -f "$kit_pending/.restart" ]; then need_cmd dig; fi
      rollback_kit || die "не удалось завершить предыдущий откат, копия в $kit_pending"
    fi
    exec 6>&-
  fi
elif [ -e "$kit_pending" ] || [ -L "$kit_pending" ]; then
  log 'ПРЕДУПРЕЖДЕНИЕ: dry-run показывает файлы прерванного обновления до восстановления'
fi

# ---------------------------------------------------------------- источник комплекта
SRC=
if [ -d "$from" ]; then
  [ -z "$sha256_want" ] || die "--sha256 применим только к архиву, не к каталогу"
  SRC=$(cd -- "$from" && pwd)
elif [ -f "$from" ]; then
  need_cmd tar sha256sum cp
  snapshot=$WORK/kit.tar.gz
  cp -- "$from" "$snapshot" || die "не удалось скопировать архив: $from"
  if [ -n "$sha256_want" ]; then
    have=$(sha256sum "$snapshot")
    have=${have%% *}
    [ "$have" = "$sha256_want" ] || die "SHA-256 архива не совпадает: ожидалось $sha256_want, получено $have"
    log "SHA-256 архива совпадает ($have)"
  fi
  if ! tar -tzf "$snapshot" > "$WORK/tar.list"; then
    die "не удалось прочитать архив: $from"
  fi
  if awk '
    { sub(/^\.\//, "") }
    /^\// || /(^|\/)\.\.(\/|$)/ { bad = 1 }
    END { exit bad }
  ' "$WORK/tar.list"; then
    :
  else
    die "архив содержит небезопасные пути (/ или ..): $from"
  fi
  mkdir -p "$WORK/extract"
  tar -xzf "$snapshot" -C "$WORK/extract" || die "ошибка распаковки архива $from"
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
  [ -r "$req" ] || die "в источнике отсутствует обязательный файл: $req"
done
cache_helper="$SRC/vm/prepare-cache.py"
if [ ! -r "$cache_helper" ] && grep -Fq '/usr/local/lib/mosdns/prepare-cache.py' "$SRC/vm/openrc-mosdns"; then
  die "в источнике отсутствует обязательный файл: $cache_helper"
fi

# ---------------------------------------------------------------- подготовка config.yaml
read_listeners() {
  rm -f -- "$WORK/listeners.json" || return 1
  "$MOSDNS_BIN" config conv -i "$1" -o "$WORK/listeners.json" >/dev/null 2>&1 || return 1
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
      previous_udp=${expected%% *}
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
  awk '
    /^[^[:space:]#]/ {
      api = ($0 ~ /^api:[[:space:]]*(#.*)?$/)
      if (api) sections++
      else if ($0 ~ /^(api|"api"|\047api\047)[[:space:]]*:/) bad = 1
      next
    }
    api && !/^[[:space:]]*(#.*)?$/ {
      if ($0 ~ /^  http:[[:space:]]+"127\.0\.0\.1:9099"[[:space:]]*(#.*)?$/) listeners++
      else bad = 1
    }
    END { exit !(sections == 1 && listeners == 1 && !bad) }
  ' "$out_cfg" || die "config.yaml обязан оставлять api.http на 127.0.0.1:9099"
}

STAGED_CONFIG=$WORK/config.yaml
previous_udp=
if [ "$keep_config" -eq 0 ]; then
  stage_config "$SRC/config.yaml" "$MOSDNS_DIR/config.yaml" "$STAGED_CONFIG"
fi

# ---------------------------------------------------------------- план изменений
plan_count=0
skip_count=0
keep_count=0
mosdns_etc_changed=0

add_plan() { # POLICY MODE SRC DEST SCOPE(etc|sys)
  policy=$1
  mode=$2
  src_file=$3
  dest_file=$4
  scope=$5

  action=
  if [ ! -e "$dest_file" ]; then
    action=ADD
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
  if [ "$scope" = etc ]; then
    mosdns_etc_changed=1
  fi
  if [ "$dry_run" -eq 1 ]; then
    case "$action" in
      ADD)    printf 'ДОБАВИТЬ   %s (%s)\n' "$dest_file" "$mode" ;;
      UPDATE) printf 'ОБНОВИТЬ   %s (%s)\n' "$dest_file" "$mode" ;;
    esac
  fi
}

# Системные компоненты комплекта
add_plan always 0644 "$SRC/vm/common.sh"                     "$MOSDNS_LIB_DIR/common.sh" sys
if [ -r "$cache_helper" ]; then
  add_plan always 0644 "$cache_helper" "$MOSDNS_LIB_DIR/prepare-cache.py" sys
fi
add_plan always 0644 "$SRC/vm/flatten-dlc.py"                "$MOSDNS_LIB_DIR/flatten-dlc.py" sys
add_plan always 0644 "$SRC/vm/threat-feeds.py"               "$MOSDNS_LIB_DIR/threat-feeds.py" sys
add_plan always 0644 "$SRC/vm/inco-enterprise-ca.pem"        "$MOSDNS_LIB_DIR/inco-enterprise-ca.pem" sys
add_plan always 0755 "$SRC/vm/install-mosdns.sh"             "$MOSDNS_SBIN_DIR/mosdns-install" sys
add_plan always 0755 "$SRC/vm/mosdns-ctl.sh"                 "$MOSDNS_SBIN_DIR/mosdns-ctl" sys
add_plan always 0755 "$SRC/vm/firstboot.sh"                  "$MOSDNS_SBIN_DIR/mosdns-firstboot" sys
add_plan always 0755 "$SRC/vm/upgrade-kit.sh"                "$MOSDNS_SBIN_DIR/mosdns-upgrade" sys
add_plan always 0755 "$SRC/update-lists.sh"                  "$MOSDNS_SBIN_DIR/mosdns-update-lists" sys
add_plan always 0755 "$SRC/vm/openrc-mosdns"                 "$INIT_DIR/mosdns" sys
add_plan always 0644 "$SRC/vm/sysctl-mosdns.conf"            "$SYSCTL_DIR/90-mosdns.conf" sys
add_plan always 0644 "$SRC/vm/logrotate-mosdns"              "$LOGROTATE_DIR/mosdns" sys
add_plan always 0755 "$SRC/vm/periodic-mosdns-update-lists"  "$PERIODIC_DIR/mosdns-update-lists" sys

# Необязательные хелперы Zabbix (конфиг zabbix_agent2.d/mosdns.conf не трогаем)
if [ "$with_zabbix" -eq 1 ] || [ -e "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" ] || [ -e "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" ]; then
  if [ -r "$SRC/zabbix/libexec/mosdns-metrics.sh" ]; then
    add_plan always 0755 "$SRC/zabbix/libexec/mosdns-metrics.sh" "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" sys
  fi
  if [ -r "$SRC/zabbix/install-agent.sh" ]; then
    add_plan always 0755 "$SRC/zabbix/install-agent.sh" "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" sys
  fi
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
foreign_config="$MOSDNS_DIR/conf.d/forward-foreign.yaml"
foreign_policy=missing
# Обновляем только точную копию прежнего шаблона без правок оператора.
if [ "$keep_config" -eq 0 ] && [ -f "$foreign_config" ] && [ ! -L "$foreign_config" ] &&
  foreign_sha=$(sha256sum 2>/dev/null < "$foreign_config") &&
  [ "${foreign_sha%% *}" = 43b201a1a914562e6efce6c35040bcb8515d61b3d50f53aff663f77082c5beef ]; then
  foreign_policy=always
fi
add_plan "$foreign_policy" 0644 "$SRC/mosdns/conf.d/forward-foreign.yaml" "$foreign_config" etc
add_plan missing 0644 "$SRC/mosdns/conf.d/aaaa-policy.yaml"  "$MOSDNS_DIR/conf.d/aaaa-policy.yaml" etc

for f in allow-domains bogus-ips extra-block extra-ru force-block hosts-home lan-clients local-zones private-nets ptr-nets; do
  if [ -r "$SRC/mosdns/$f.txt" ]; then
    add_plan missing 0644 "$SRC/mosdns/$f.txt" "$MOSDNS_DIR/$f.txt" etc
  fi
done
for f in ru-domains ads-domains geoip-ru threat-domains threat-ips; do
  if [ -r "$SRC/mosdns/lists/$f.txt" ]; then
    add_plan missing 0644 "$SRC/mosdns/lists/$f.txt" "$MOSDNS_DIR/lists/$f.txt" etc
  fi
done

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
      mkdir -p "$(dirname -- "$WORK/trial-tree/$rel")"
      cp -f "$src_file" "$WORK/trial-tree/$rel" || die "не удалось подготовить файл проверки: $rel"
    fi
    idx=$((idx + 1))
  done
  if [ -r "$WORK/trial-tree/hosts-home.txt" ]; then
    MOSDNS_DIR="$WORK/trial-tree" MOSDNS_LIB="$SRC/vm/common.sh" \
      sh "$SRC/vm/mosdns-ctl.sh" gen-ptr || die "не удалось собрать PTR для пробного запуска"
  fi
  trial_start "$WORK/trial-tree" 9>&- \
    || die "пробный запуск с обновлённой конфигурацией не удался; система не изменена"
fi

# ---------------------------------------------------------------- резервная копия и подмена
mkdir -p "$MOSDNS_SBIN_DIR"
try_lock_kit_publication || die "не удалось получить блокировку публикации комплекта"
backup_stage=$(mktemp -d "$MOSDNS_SBIN_DIR/.mosdns-upgrade.backup.XXXXXX")

save_original() {
  printf '%s' "$2" > "$backup_stage/path-$1" || return 1
  if [ -e "$2" ] || [ -L "$2" ]; then
    cp -pP "$2" "$backup_stage/orig-$1"
  else
    : > "$backup_stage/absent-$1"
  fi
}

idx=1
while [ "$idx" -le "$plan_count" ]; do
  dest_file=$(cat "$PLAN_DIR/$idx.dest")
  save_original "$idx" "$dest_file" || die "не удалось создать резервную копию $dest_file"
  idx=$((idx + 1))
done
# При первом добавлении hosts-home.txt обновление также публикует производный PTR.
backup_count=$plan_count
if [ -r "$MOSDNS_DIR/hosts-home.txt" ] || [ -r "$SRC/mosdns/hosts-home.txt" ]; then
  ptr_path=$MOSDNS_DIR/generated/ptr-home.txt
  backup_count=$((plan_count + 1))
  save_original "$backup_count" "$ptr_path" || die "не удалось создать резервную копию $ptr_path"
fi
printf '%s\n' "$backup_count" > "$backup_stage/count"
if [ -n "$previous_udp" ]; then printf '%s\n' "$previous_udp" > "$backup_stage/previous-udp"; fi

publishing=1
mv -fT "$backup_stage" "$kit_pending"
backup_stage=

idx=1
while [ "$idx" -le "$plan_count" ]; do
  src_file=$(cat "$PLAN_DIR/$idx.src")
  dest_file=$(cat "$PLAN_DIR/$idx.dest")
  mode=$(cat "$PLAN_DIR/$idx.mode")
  dest_dir=$(dirname -- "$dest_file")
  mkdir -p "$dest_dir"
  stage_tmp=$(mktemp "$dest_dir/.mosdns-upgrade.XXXXXX")
  cp -f "$src_file" "$stage_tmp" || die "ошибка копирования в $dest_file"
  chmod "$mode" "$stage_tmp" || die "ошибка установки прав $mode для $dest_file"
  mv -fT "$stage_tmp" "$dest_file" || die "ошибка подмены $dest_file"
  idx=$((idx + 1))
done

if [ -r "$MOSDNS_DIR/hosts-home.txt" ]; then
  MOSDNS_DIR="$MOSDNS_DIR" MOSDNS_LIB="$MOSDNS_LIB_DIR/common.sh" \
    sh "$MOSDNS_SBIN_DIR/mosdns-ctl" gen-ptr || die "ошибка пересборки PTR после обновления"
fi

should_restart=0
if [ "$restart" -eq 1 ] && [ "$mosdns_etc_changed" -eq 1 ]; then
  if [ "$RESTART_CMD" != "rc-service $SERVICE restart" ]; then
    should_restart=1
  elif command -v rc-service >/dev/null 2>&1 && rc-service "$SERVICE" status >/dev/null 2>&1; then
    should_restart=1
  fi
fi

if [ "$should_restart" -eq 1 ]; then
  need_cmd dig
  : > "$kit_pending/.restart"
  restart_service || die "перезапуск службы завершился ошибкой"
  wait_for_config_dns 10 || die "служба не подтвердила готовность после обновления"
  log "сервис перезапущен и отвечает"
fi

retire_pending_kit || die "не удалось подтвердить обновление комплекта"
publishing=0
log "комплект обновлён: применено файлов=$plan_count, без изменений=$skip_count, сохранено=$keep_count"
