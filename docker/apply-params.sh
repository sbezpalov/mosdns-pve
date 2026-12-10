#!/bin/sh
# Собирает дерево /etc/mosdns из комплекта и параметров LOCAL_DNS, PTR_NETS,
# BLOCK_AAAA, ENABLE_LAN_ZONE, VM_IP, GATEWAY. Те же правила, что у lib/render-user-data.sh
# для этих файлов. API в config.yaml обязан остаться на 127.0.0.1:9099.
#
# MOSDNS_SEED — каталог-образец (в контейнере) или MOSDNS_REPO — корень репозитория.
# MOSDNS_APPLY_PARAMS: once (по умолчанию), always, never.
set -eu

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

DEST=${MOSDNS_DEST:-${MOSDNS_DIR:-/etc/mosdns}}
LISTS=${MOSDNS_LISTS_DIR:-$DEST/lists}
STATE=${MOSDNS_STATE_DIR:-/var/lib/mosdns}
MODE=${MOSDNS_APPLY_PARAMS:-once}
params_pending=$DEST/.mosdns-params.pending
platform=$(uname -s)
config_stage=
conf_stage=
state_stage=
params_owned=0

operation=${1:-}
case "$operation" in
  ''|--recover|--await-start|--accept-start) ;;
  *) die "неизвестный аргумент: $1" ;;
esac

is_ipv4() {
  printf '%s\n' "$1" | awk -F. '
    NR > 1 { exit 1 }
    NF != 4 { exit 1 }
    {
      for (i = 1; i <= 4; i++) {
        if ($i !~ /^(0|[1-9][0-9]{0,2})$/ || $i + 0 > 255) exit 1
      }
    }
    END { if (NR != 1) exit 1 }
  '
}

is_cidr() {
  case "$1" in
    */*) ;;
    *) return 1 ;;
  esac
  ip=${1%/*}
  prefix=${1#*/}
  is_ipv4 "$ip" || return 1
  case "$prefix" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$prefix" -le 32 ]
}

copy_if_missing() { # SRC DEST
  [ -f "$1" ] || die "нет файла комплекта: $1"
  if [ ! -e "$2" ] && [ ! -L "$2" ]; then
    mkdir -p "$(dirname "$2")"
    cp -f "$1" "$2"
  fi
}

publish_params_file() { # SRC DEST
  case "$platform" in
    Darwin) mv -fh -- "$1" "$2" ;;
    *) mv -fT -- "$1" "$2" ;;
  esac
}

# Файлы снимка привязаны к именам, а не к абсолютным путям хоста или контейнера.
each_params_file() {
  action=$1
  for name in hosts-home.txt local-zones.txt ptr-nets.txt; do
    "$action" "$name" "$DEST/$name" "$config_stage" || return 1
  done
  "$action" hosts-node.txt "$DEST/generated/hosts-node.txt" "$config_stage" || return 1
  for name in forward-local.yaml forward-router.yaml aaaa-policy.yaml; do
    "$action" "$name" "$DEST/conf.d/$name" "$conf_stage" || return 1
  done
  if [ -f "$params_pending/startup" ]; then
    "$action" ptr-home.txt "$DEST/generated/ptr-home.txt" "$config_stage" || return 1
    "$action" local-names.txt "$DEST/generated/local-names.txt" "$config_stage" || return 1
  fi
  if [ "${record_request:-0}" -eq 1 ] || [ -f "$params_pending/next-request" ]; then
    "$action" .params-request-applied "$STATE/.params-request-applied" "$state_stage" || return 1
  fi
  "$action" .params-applied "$STATE/.params-applied" "$state_stage"
}

check_params_target() {
  if [ -e "$2" ] && [ ! -L "$2" ] && [ ! -f "$2" ]; then
    die "ожидался обычный файл $2"
  fi
}

save_params_file() {
  if [ -e "$2" ] || [ -L "$2" ]; then
    cp -pP -- "$2" "$params_pending/$1"
  else
    : > "$params_pending/absent-$1"
  fi
}

check_params_backup() {
  [ -f "$params_pending/$1" ] || [ -L "$params_pending/$1" ] || [ -f "$params_pending/absent-$1" ]
}

params_file_metadata() {
  case "$platform" in
    Darwin) stat -f '%Lp:%u:%g:%m' "$1" ;;
    *) stat -c '%a:%u:%g:%Y' "$1" ;;
  esac
}

restore_params_file() (
  if [ -f "$params_pending/absent-$1" ]; then
    rm -f -- "$2"
    exit $?
  fi
  original=$params_pending/$1
  # Не трогаем неизменившийся путь, который мог быть недоступен для записи.
  if [ -L "$original" ]; then
    if [ -L "$2" ] && old_link=$(readlink "$original" && printf '.') &&
      current_link=$(readlink "$2" && printf '.') && [ "$old_link" = "$current_link" ]; then
      exit 0
    fi
  elif [ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$original" "$2" &&
    old_metadata=$(params_file_metadata "$original") && current_metadata=$(params_file_metadata "$2") &&
    [ "$old_metadata" = "$current_metadata" ]; then
    exit 0
  fi
  restored=$(mktemp -d "$(dirname -- "$2")/.mosdns-params-restore.XXXXXX") || exit 1
  trap 'rm -rf -- "$restored"' EXIT
  cp -pP -- "$original" "$restored/file" && publish_params_file "$restored/file" "$2"
)

retire_params_snapshot() (
  retired=$(mktemp -d "$DEST/.mosdns-params-retired.XXXXXX") || exit 1
  trap 'rm -rf -- "$retired"' EXIT
  publish_params_file "$params_pending" "$retired/snapshot"
)

restore_pending_params() {
  [ -e "$params_pending" ] || [ -L "$params_pending" ] || return 0
  [ -d "$params_pending" ] && [ ! -L "$params_pending" ] &&
    [ -r "$params_pending" ] && [ -x "$params_pending" ] || return 1
  if [ "$params_locked" -eq 0 ]; then
    IFS= read -r owner < "$params_pending/owner" || return 1
    case "$owner" in ''|0*|*[!0-9]*) return 1 ;; esac
    if [ "$owner" -ne "$$" ] && kill -0 "$owner" 2>/dev/null; then
      printf '%s\n' 'параметры Docker применяет другой процесс' >&2
      return 1
    fi
  fi
  if [ -e "$params_pending/ready" ] || [ -L "$params_pending/ready" ]; then
    [ -f "$params_pending/ready" ] && [ ! -L "$params_pending/ready" ] || return 1
    each_params_file check_params_backup || return 1
    each_params_file restore_params_file || return 1
    retire_params_snapshot || return 1
    log 'восстановлены файлы до применения параметров Docker'
  else
    retire_params_snapshot || return 1
  fi
}

publish_staged_param() {
  # При запуске PTR и local-names генерирует entrypoint. Снимок содержит их предыдущие копии.
  case "$1" in
    ptr-home.txt|local-names.txt) return 0 ;;
  esac
  case "$operation:$1" in
    --await-start:.params-applied|--await-start:.params-request-applied) return 0 ;;
  esac
  publish_params_file "$3/$1" "$2" || die "не удалось применить параметры к $2"
}

confirm_started_params() (
  [ -f "$params_pending/next-params" ] && [ ! -L "$params_pending/next-params" ] || exit 1
  confirmed=$(mktemp -d "$STATE/.mosdns-params-confirm.XXXXXX") || exit 1
  trap 'rm -rf -- "$confirmed"' EXIT
  cp -p -- "$params_pending/next-params" "$confirmed/.params-applied" || exit 1
  if [ -f "$params_pending/next-request" ]; then
    cp -p -- "$params_pending/next-request" "$confirmed/.params-request-applied" || exit 1
    publish_params_file "$confirmed/.params-request-applied" "$STATE/.params-request-applied" || exit 1
  fi
  publish_params_file "$confirmed/.params-applied" "$STATE/.params-applied" || exit 1
  retire_params_snapshot
)

if [ -n "${MOSDNS_REPO:-}" ]; then
  # shellcheck source=vm/common.sh
  . "$MOSDNS_REPO/vm/common.sh"
  validate_api=mosdns_api_loopback_block
  cfg_src=$MOSDNS_REPO/config.yaml
  tree=$MOSDNS_REPO/mosdns
elif [ -n "${MOSDNS_SEED:-}" ]; then
  # shellcheck source=vm/common.sh
  . "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"
  validate_api=mosdns_api_loopback
  cfg_src=$MOSDNS_SEED/config.yaml
  tree=$MOSDNS_SEED
else
  die "не задан MOSDNS_SEED или MOSDNS_REPO"
fi

if [ "$operation" = --recover ] && [ ! -e "$params_pending" ] && [ ! -L "$params_pending" ]; then exit 0; fi
params_locked=0
if [ -z "${MOSDNS_REPO:-}" ] || { [ "$platform" = Linux ] && command -v flock >/dev/null 2>&1; }; then
  lock_startup "$DEST" || die "не удалось получить блокировку применения параметров"
  params_locked=1
fi
if [ "$operation" = --accept-start ]; then
  [ "$params_locked" -eq 1 ] && [ -d "$params_pending" ] && [ ! -L "$params_pending" ] &&
    [ -f "$params_pending/startup" ] && [ -f "$params_pending/ready" ] || die "нет снимка ожидающих параметров Docker"
  confirm_started_params || die "не удалось подтвердить применение параметров"
  exit 0
fi
restore_pending_params || die "не удалось восстановить параметры из $params_pending"
[ "$operation" != --recover ] || exit 0

mkdir -p "$DEST/conf.d" "$DEST/generated" "$LISTS" "$STATE"
copy_if_missing "$cfg_src" "$DEST/config.yaml"
"$validate_api" "$DEST/config.yaml" || die "API mosdns должен слушать только 127.0.0.1:9099 ($DEST/config.yaml)"
for src in "$tree"/conf.d/*.yaml "$tree"/*.txt "$tree"/update-lists.conf; do
  [ -f "$src" ] || continue
  base=$(basename "$src")
  case "$base" in
    *.yaml) copy_if_missing "$src" "$DEST/conf.d/$base" ;;
    *) copy_if_missing "$src" "$DEST/$base" ;;
  esac
done
for src in "$tree"/lists/*.txt; do
  [ -f "$src" ] || continue
  copy_if_missing "$src" "$LISTS/$(basename "$src")"
done

# Один и тот же запрос должен пережить откат, но не заменять hosts при следующих стартах.
request_id=
record_request=0
request_pending=0
use_requested_hosts=0
params_request=$STATE/.params-request
if [ -e "$params_request" ] || [ -L "$params_request" ]; then
  [ -f "$params_request" ] && [ ! -L "$params_request" ] || die "неверный файл запроса $params_request"
  exec 8< "$params_request"
  IFS=' ' read -r request_id request_kind request_extra <&8 || die "неверный заголовок $params_request"
  case "$request_id" in ''|*[!A-Za-z0-9]*) die "неверный идентификатор в $params_request" ;; esac
  [ "${#request_id}" -eq 12 ] && [ -z "$request_extra" ] || die "неверный заголовок $params_request"
  case "$request_kind" in existing|hosts) ;; *) die "неизвестный вид запроса в $params_request" ;; esac
  receipt=$STATE/.params-request-applied
  if [ ! -f "$receipt" ] || [ -L "$receipt" ] || ! grep -Fxq "$request_id" "$receipt"; then
    record_request=1
    if [ "$operation" = --await-start ]; then
      request_pending=1
      if [ "$request_kind" = hosts ]; then use_requested_hosts=1; fi
    fi
  fi
fi

case "$MODE" in
  never) [ "$request_pending" -eq 1 ] || exit 0 ;;
  once)
    if [ "$request_pending" -eq 0 ] && [ -f "$STATE/.params-applied" ]; then
      exit 0
    fi
    ;;
  always) ;;
  *) die "MOSDNS_APPLY_PARAMS должен быть once, always или never" ;;
esac

: "${VM_IP:?VM_IP не задан}"
: "${GATEWAY:?GATEWAY не задан}"
: "${LOCAL_DNS:?LOCAL_DNS не задан}"
: "${PTR_NETS:?PTR_NETS не задан}"
BLOCK_AAAA=${BLOCK_AAAA:-no}
ENABLE_LAN_ZONE=${ENABLE_LAN_ZONE:-no}
ROUTER_DNS=${ROUTER_DNS:-}
VM_HOSTNAME=${VM_HOSTNAME:-mosdns}

is_ipv4 "$VM_IP" || die "VM_IP='$VM_IP' не похож на IPv4-адрес"
is_ipv4 "$GATEWAY" || die "GATEWAY='$GATEWAY' не похож на IPv4-адрес"
case "$VM_HOSTNAME" in
  ''|*[!A-Za-z0-9-]*|-*|*-) die "VM_HOSTNAME='$VM_HOSTNAME' — недопустимое имя узла" ;;
esac
case "$BLOCK_AAAA" in yes|no) ;; *) die "BLOCK_AAAA должен быть yes или no" ;; esac
case "$ENABLE_LAN_ZONE" in
  yes) lan_mode=on ;;
  no) lan_mode=off ;;
  *) die "ENABLE_LAN_ZONE должен быть yes или no" ;;
esac

check_upstream_addrs() (
  cu_label=$1; cu_raw=$2; cu_required=$3; cu_count=0; cu_d=; cu_addr=
  case "$cu_raw" in *"$NL"*) die "$cu_label содержит перевод строки" ;; esac
  # shellcheck disable=SC2086
  for cu_d in $cu_raw; do
    cu_count=$((cu_count + 1))
    cu_addr=$cu_d
    case "$cu_addr" in
      tcp://*) cu_addr=${cu_addr#tcp://} ;;
    esac
    is_ipv4 "$cu_addr" || die "$cu_label: '$cu_d' — ожидается IPv4-адрес (или tcp://IPv4)"
  done
  [ "$cu_required" -eq 0 ] || [ "$cu_count" -ge 1 ] || die "$cu_label пуст"
)
NL='
'
check_upstream_addrs LOCAL_DNS "$LOCAL_DNS" 1
n=0
# shellcheck disable=SC2086
for _d in $LOCAL_DNS; do n=$((n + 1)); done
check_upstream_addrs ROUTER_DNS "$ROUTER_DNS" 0
# shellcheck disable=SC2086
for d in $PTR_NETS; do
  is_cidr "$d" || die "PTR_NETS: '$d' — ожидается CIDR IPv4"
done

hosts_src=${HOSTS_FILE:-$DEST/hosts-home.txt}
if [ "$use_requested_hosts" -eq 0 ]; then
  [ -r "$hosts_src" ] || die "нет файла hosts: $hosts_src"
  if [ -z "${HOSTS_FILE:-}" ] && [ ! -f "$hosts_src" ]; then
    die "ожидался обычный файл $hosts_src"
  fi
fi
[ -f "$DEST/local-zones.txt" ] || die "нет $DEST/local-zones.txt"

each_params_file check_params_target

# Готовим всю конфигурацию до подмены. Временные файлы лежат на томах назначения.
config_stage=$(mktemp -d "$DEST/.mosdns-params.XXXXXX")
cleanup() {
  status=$?
  trap '' INT TERM
  if [ "$params_owned" -eq 1 ]; then
    restore_pending_params || printf 'ОШИБКА: копия для повторного восстановления в %s\n' "$params_pending" >&2
  fi
  rm -rf -- "$config_stage"
  if [ -n "$conf_stage" ]; then rm -rf -- "$conf_stage"; fi
  if [ -n "$state_stage" ]; then rm -rf -- "$state_stage"; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
conf_stage=$(mktemp -d "$DEST/conf.d/.mosdns-params.XXXXXX")
state_stage=$(mktemp -d "$STATE/.mosdns-params.XXXXXX")

# Занимаем имя снимка до чтения файлов. Готовый снимок отмечается перед первой подменой.
backup=$config_stage/.mosdns-params.pending
mkdir "$backup"
printf '%s\n' "$$" > "$backup/owner"
if [ -e "$params_pending" ] || [ -L "$params_pending" ]; then
  die "ожидает восстановления снимок $params_pending"
fi
mv -- "$backup" "$DEST/" || die "не удалось опубликовать снимок параметров"
params_owned=1

if [ "$use_requested_hosts" -eq 1 ]; then
  hosts_src=$config_stage/request-hosts
  cat <&8 > "$hosts_src"
fi
if [ -n "$request_id" ]; then exec 8<&-; fi

if command -v python3 >/dev/null 2>&1; then
  kit_helper=$(mosdns_kit_helper)
  [ -r "$kit_helper" ] || die "не найден помощник $kit_helper"
  python3 -B -X utf8 "$kit_helper" render-hosts-home "$hosts_src" "$VM_IP" "$GATEWAY" > "$config_stage/hosts-home.txt"
else
  sed -E \
    -e "s/^((#lan: )?dns\\.(home\\.arpa|lan)[[:space:]]+)[0-9.]+/\\1$VM_IP/" \
    -e "s/^((#lan: )?gw\\.(home\\.arpa|lan)[[:space:]]+)[0-9.]+/\\1$GATEWAY/" \
    "$hosts_src" > "$config_stage/hosts-home.txt"
fi
cp -p "$DEST/local-zones.txt" "$config_stage/local-zones.txt"
{
  printf '# Узловые имена экземпляра %s (%s). Перегенерируется Docker.\n' "$VM_HOSTNAME" "$VM_IP"
  printf 'dns.home.arpa %s\n' "$VM_IP"
  if [ "$VM_HOSTNAME" != dns ]; then
    printf '%s.home.arpa %s\n' "$VM_HOSTNAME" "$VM_IP"
  fi
  printf '#lan: dns.lan %s\n' "$VM_IP"
  if [ "$VM_HOSTNAME" != dns ]; then
    printf '#lan: %s.lan %s\n' "$VM_HOSTNAME" "$VM_IP"
  fi
} > "$config_stage/hosts-node.txt"
set_lan_markers "$lan_mode" "$config_stage/hosts-home.txt" "$config_stage/hosts-node.txt" "$config_stage/local-zones.txt"

{
  printf '%s\n' "# Сети, PTR-запросы которых mosdns отвечает сам (из PTR_NETS)."
  printf '%s\n' "# Нет записи для адреса из этой сети -> NXDOMAIN."
  # shellcheck disable=SC2086
  for d in $PTR_NETS; do
    printf '%s\n' "$d"
  done
} > "$config_stage/ptr-nets.txt"

{
  printf '%s\n' "# Локальные резолверы для российских доменов (сгенерировано из LOCAL_DNS)."
  printf '%s\n' "plugins:"
  printf '%s\n' "  - tag: forward_local"
  printf '%s\n' "    type: forward"
  printf '%s\n' "    args:"
  conc=2
  [ "$n" -ge 2 ] || conc=1
  printf '      concurrent: %s\n' "$conc"
  printf '%s\n' "      upstreams:"
  i=0
  # shellcheck disable=SC2086
  for d in $LOCAL_DNS; do
    i=$((i + 1))
    printf '        - tag: local_%s\n' "$i"
    printf '          addr: %s\n' "$d"
  done
} > "$conf_stage/forward-local.yaml"

router_src=$ROUTER_DNS
if [ -z "$router_src" ]; then
  # shellcheck disable=SC2086
  set -- $LOCAL_DNS
  router_src=${1:-}
fi
router_n=0
# shellcheck disable=SC2086
for d in $router_src; do router_n=$((router_n + 1)); done
{
  printf '%s\n' "# Резолвер роутера для частных PTR (сгенерировано из ROUTER_DNS / LOCAL_DNS)."
  printf '%s\n' "plugins:"
  printf '%s\n' "  - tag: forward_router"
  printf '%s\n' "    type: forward"
  printf '%s\n' "    args:"
  if [ "$router_n" -ge 2 ]; then
    printf '%s\n' "      concurrent: 2"
  fi
  printf '%s\n' "      upstreams:"
  i=0
  # shellcheck disable=SC2086
  for d in $router_src; do
    i=$((i + 1))
    printf '        - tag: router_%s\n' "$i"
    printf '          addr: %s\n' "$d"
  done
} > "$conf_stage/forward-router.yaml"

if [ "$BLOCK_AAAA" = yes ]; then
  cp "$DEST/conf.d/aaaa-policy.block.yaml" "$conf_stage/aaaa-policy.yaml"
else
  cp "$DEST/conf.d/aaaa-policy.pass.yaml" "$conf_stage/aaaa-policy.yaml"
fi

chmod 0644 "$config_stage/ptr-nets.txt" "$conf_stage/forward-local.yaml" "$conf_stage/forward-router.yaml" \
  "$conf_stage/aaaa-policy.yaml" "$config_stage/hosts-home.txt" "$config_stage/hosts-node.txt"

{
  printf '%s\n' "VM_IP=$VM_IP"
  printf '%s\n' "GATEWAY=$GATEWAY"
  printf '%s\n' "LOCAL_DNS=$LOCAL_DNS"
  printf '%s\n' "ROUTER_DNS=$ROUTER_DNS"
  printf '%s\n' "VM_HOSTNAME=$VM_HOSTNAME"
  printf '%s\n' "PTR_NETS=$PTR_NETS"
  printf '%s\n' "BLOCK_AAAA=$BLOCK_AAAA"
  printf '%s\n' "ENABLE_LAN_ZONE=$ENABLE_LAN_ZONE"
} > "$state_stage/.params-applied"

if [ "$record_request" -eq 1 ]; then
  printf '%s\n' "$request_id" > "$params_pending/next-request"
  if [ "$operation" != --await-start ]; then
    cp -p -- "$params_pending/next-request" "$state_stage/.params-request-applied"
  fi
fi
if [ "$operation" = --await-start ]; then
  : > "$params_pending/startup"
  cp -p -- "$state_stage/.params-applied" "$params_pending/next-params"
fi
each_params_file save_params_file || die "не удалось создать снимок перед применением параметров"
: > "$params_pending/ready"
each_params_file publish_staged_param
if [ "$operation" != --await-start ]; then
  retire_params_snapshot || die "не удалось подтвердить применение параметров"
fi
params_owned=0
