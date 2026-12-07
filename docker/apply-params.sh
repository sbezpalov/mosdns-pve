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

case "$MODE" in
  never) exit 0 ;;
  once)
    if [ -f "$STATE/.params-applied" ]; then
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

is_ipv4 "$VM_IP" || die "VM_IP='$VM_IP' не похож на IPv4-адрес"
is_ipv4 "$GATEWAY" || die "GATEWAY='$GATEWAY' не похож на IPv4-адрес"
case "$BLOCK_AAAA" in yes|no) ;; *) die "BLOCK_AAAA должен быть yes или no" ;; esac
case "$ENABLE_LAN_ZONE" in
  yes) lan_mode=on ;;
  no) lan_mode=off ;;
  *) die "ENABLE_LAN_ZONE должен быть yes или no" ;;
esac

n=0
# shellcheck disable=SC2086
for d in $LOCAL_DNS; do
  n=$((n + 1))
  addr=$d
  case "$addr" in
    tcp://*) addr=${addr#tcp://} ;;
  esac
  is_ipv4 "$addr" || die "LOCAL_DNS: '$d' — ожидается IPv4-адрес (или tcp://IPv4)"
done
[ "$n" -ge 1 ] || die "LOCAL_DNS пуст"
# shellcheck disable=SC2086
for d in $PTR_NETS; do
  is_cidr "$d" || die "PTR_NETS: '$d' — ожидается CIDR IPv4"
done

hosts_src=${HOSTS_FILE:-$DEST/hosts-home.txt}
[ -r "$hosts_src" ] || die "нет файла hosts: $hosts_src"
if [ -z "${HOSTS_FILE:-}" ] && [ ! -f "$hosts_src" ]; then
  die "ожидался обычный файл $hosts_src"
fi
[ -f "$DEST/local-zones.txt" ] || die "нет $DEST/local-zones.txt"

for target in "$DEST/hosts-home.txt" "$DEST/local-zones.txt" "$DEST/ptr-nets.txt" \
  "$DEST/conf.d/forward-local.yaml" "$DEST/conf.d/aaaa-policy.yaml" "$STATE/.params-applied"; do
  if [ -e "$target" ] && [ ! -L "$target" ] && [ ! -f "$target" ]; then
    die "ожидался обычный файл $target"
  fi
done

platform=$(uname -s)
# Готовим всю конфигурацию до подмены. Временные файлы лежат на томах назначения.
config_stage=$(mktemp -d "$DEST/.mosdns-params.XXXXXX")
conf_stage=
state_stage=
cleanup() {
  rm -rf -- "$config_stage"
  if [ -n "$conf_stage" ]; then rm -rf -- "$conf_stage"; fi
  if [ -n "$state_stage" ]; then rm -rf -- "$state_stage"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
conf_stage=$(mktemp -d "$DEST/conf.d/.mosdns-params.XXXXXX")
state_stage=$(mktemp -d "$STATE/.mosdns-params.XXXXXX")

sed -E \
  -e "s/^((#lan: )?dns\\.(home\\.arpa|lan)[[:space:]]+)[0-9.]+/\\1$VM_IP/" \
  -e "s/^((#lan: )?gw\\.(home\\.arpa|lan)[[:space:]]+)[0-9.]+/\\1$GATEWAY/" \
  "$hosts_src" > "$config_stage/hosts-home.txt"
cp -p "$DEST/local-zones.txt" "$config_stage/local-zones.txt"
set_lan_markers "$lan_mode" "$config_stage/hosts-home.txt" "$config_stage/local-zones.txt"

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

if [ "$BLOCK_AAAA" = yes ]; then
  cp "$DEST/conf.d/aaaa-policy.block.yaml" "$conf_stage/aaaa-policy.yaml"
else
  cp "$DEST/conf.d/aaaa-policy.pass.yaml" "$conf_stage/aaaa-policy.yaml"
fi

chmod 0644 "$config_stage/ptr-nets.txt" "$conf_stage/forward-local.yaml" "$conf_stage/aaaa-policy.yaml" \
  "$config_stage/hosts-home.txt"

{
  printf '%s\n' "VM_IP=$VM_IP"
  printf '%s\n' "GATEWAY=$GATEWAY"
  printf '%s\n' "LOCAL_DNS=$LOCAL_DNS"
  printf '%s\n' "PTR_NETS=$PTR_NETS"
  printf '%s\n' "BLOCK_AAAA=$BLOCK_AAAA"
  printf '%s\n' "ENABLE_LAN_ZONE=$ENABLE_LAN_ZONE"
} > "$state_stage/.params-applied"

for name in hosts-home.txt local-zones.txt ptr-nets.txt; do
  publish_params_file "$config_stage/$name" "$DEST/$name"
done
for name in forward-local.yaml aaaa-policy.yaml; do
  publish_params_file "$conf_stage/$name" "$DEST/conf.d/$name"
done
publish_params_file "$state_stage/.params-applied" "$STATE/.params-applied"
