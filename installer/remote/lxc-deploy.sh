#!/bin/bash
# Непривилегированный LXC с mosdns на узле PVE.
# Файлы комплекта и сгенерированные конфиги берёт lib/render-user-data.sh,
# внутрь контейнера их кладёт pct push, службу поднимает mosdns-firstboot.
# Автозапуск включает установщик после сетевых проверок.
#
# Переменные окружения задаёт установщик (значения уже проверены):
#   KIT_DIR CTID STORAGE VZTMPL_STORAGE BRIDGE VLAN_TAG PARENT_NIC
#   VM_IP VM_CIDR GATEWAY VM_HOSTNAME VM_NAMESERVER SEARCH_DOMAIN
#   SSH_PUBKEY_FILE MOSDNS_VERSION CORES MEMORY DISK_GB
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

msg() { printf '==> %s\n' "$*" >&2; }
fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

require() {
  local name=$1 value=${2-}
  [ -n "$value" ] || fail "не задано $name"
}

require KIT_DIR "${KIT_DIR-}"
require CTID "${CTID-}"
require STORAGE "${STORAGE-}"
require VZTMPL_STORAGE "${VZTMPL_STORAGE-}"
require BRIDGE "${BRIDGE-}"
require VM_IP "${VM_IP-}"
require VM_CIDR "${VM_CIDR-}"
require GATEWAY "${GATEWAY-}"
require VM_HOSTNAME "${VM_HOSTNAME-}"
require VM_NAMESERVER "${VM_NAMESERVER-}"
SEARCH_DOMAIN=${SEARCH_DOMAIN-}
require SSH_PUBKEY_FILE "${SSH_PUBKEY_FILE-}"
require MOSDNS_VERSION "${MOSDNS_VERSION-}"
require CORES "${CORES-}"
require MEMORY "${MEMORY-}"
require DISK_GB "${DISK_GB-}"
VLAN_TAG=${VLAN_TAG-}
PARENT_NIC=${PARENT_NIC-}
ALPINE_ARCH=${ALPINE_ARCH-}
PVE_FIREWALL=${PVE_FIREWALL:-no}
PVE_FIREWALL_DNS_CIDRS=${PVE_FIREWALL_DNS_CIDRS-}
PVE_FIREWALL_ADMIN_CIDRS=${PVE_FIREWALL_ADMIN_CIDRS-}
PVE_FIREWALL_ZABBIX_CIDRS=${PVE_FIREWALL_ZABBIX_CIDRS-}
PVE_FIREWALL_MCP_CIDRS=${PVE_FIREWALL_MCP_CIDRS-}

if [ -z "$ALPINE_ARCH" ]; then
  case "$(uname -m)" in
    x86_64|amd64) ALPINE_ARCH=x86_64 ;;
    aarch64|arm64) ALPINE_ARCH=aarch64 ;;
    *) ALPINE_ARCH=x86_64 ;;
  esac
fi
case "$ALPINE_ARCH" in
  x86_64|amd64) lxc_arch=amd64 ;;
  aarch64|arm64) lxc_arch=arm64 ;;
  *) fail "недопустимый ALPINE_ARCH: $ALPINE_ARCH (ожидается x86_64 или aarch64)" ;;
esac
case "$PVE_FIREWALL" in
  yes|no) ;;
  *) fail "PVE_FIREWALL должен быть yes или no" ;;
esac
if [ "$PVE_FIREWALL" = yes ] && [ -n "$PARENT_NIC" ]; then
  fail "PVE_FIREWALL=yes несовместим с LXC macvlan (указан PARENT_NIC=$PARENT_NIC); используйте veth"
fi

[[ $CTID =~ ^[1-9][0-9]{2,8}$ ]] || fail "CTID должен быть числом 100..999999999"
[[ $VM_CIDR =~ ^[0-9]+$ ]] || fail "VM_CIDR должен быть числом"
[[ $CORES =~ ^[0-9]+$ && $MEMORY =~ ^[0-9]+$ && $DISK_GB =~ ^[0-9]+$ ]] || fail "CPU, память или диск заданы не числом"
[[ $BRIDGE =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] || fail "недопустимое имя моста"
[[ -z $VLAN_TAG || $VLAN_TAG =~ ^[0-9]+$ ]] || fail "VLAN должен быть числом или пустым"
[[ -z $PARENT_NIC || $PARENT_NIC =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]] || fail "недопустимое имя интерфейса"
[[ $VM_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || fail "недопустимое имя узла"
[[ $MOSDNS_VERSION == latest || $MOSDNS_VERSION =~ ^v5\.[0-9]+\.[0-9]+$ ]] || fail "версия mosdns"
[ -d "$KIT_DIR" ] || fail "нет каталога комплекта"
[ -r "$SSH_PUBKEY_FILE" ] || fail "нет публичного ключа"
# shellcheck source=lib/pve-storage.sh
source "$KIT_DIR/lib/pve-storage.sh"
# shellcheck source=lib/pve-guest.sh
source "$KIT_DIR/lib/pve-guest.sh"

command -v pct >/dev/null 2>&1 || fail "не найдена команда pct"
command -v pveam >/dev/null 2>&1 || fail "не найдена команда pveam"
command -v perl >/dev/null 2>&1 || fail "не найдена команда perl"
command -v ip >/dev/null 2>&1 || fail "не найдена команда ip"

pve_require_free_guest "$CTID"

pve_storage_active "$STORAGE" rootdir \
  || fail "в активном хранилище '$STORAGE' нет типа rootdir или ct-vol для корневого тома LXC"
pve_storage_active "$VZTMPL_STORAGE" vztmpl \
  || fail "в активном хранилище '$VZTMPL_STORAGE' нет типа vztmpl (туда pveam кладёт шаблон Alpine)"

work=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-lxc.XXXXXXXX")
probe_if="mv${work##*.}"
probe_created=0
started=0
cleanup() {
  rc=$?
  trap - EXIT
  if [ "$probe_created" -eq 1 ]; then
    ip link del "$probe_if" >/dev/null 2>&1 || msg "ПРЕДУПРЕЖДЕНИЕ: не удалось убрать интерфейс проверки $probe_if"
  fi
  rm -rf -- "$work"
  if [ "$rc" -ne 0 ] && [ "$started" -eq 1 ]; then
    pct exec "$CTID" -- tail -n 40 /var/log/mosdns-firstboot.log >&2 || true
  fi
  exit "$rc"
}
trap cleanup EXIT

msg "проверка параметров и сборка файлов mosdns"
"$KIT_DIR/lib/render-user-data.sh" --params "$KIT_DIR/params.env" --out "$work/user-data.yaml"
"$KIT_DIR/remote/decode-user-data.sh" "$work/user-data.yaml" "$work/root" "$work/manifest"

msg "обновление индекса шаблонов pveam"
pveam update >/dev/null || msg "ПРЕДУПРЕЖДЕНИЕ: не удалось обновить индекс pveam; используется локальный кэш"
if ! available=$(pveam available --section system 2>/dev/null); then
  available=$(pveam available) || fail "не удалось прочитать каталог шаблонов pveam"
fi
template=$(printf '%s\n' "$available" \
  | awk -v arch="$lxc_arch" '
      $1 == "system" && $2 ~ ("^alpine-[0-9]+\\.[0-9]+(\\.[0-9]+)?-default_[0-9]+_" arch "\\.tar\\.(xz|zst)$") &&
      (NF == 2 || (NF == 3 && ($3 == arch || $3 == "unknown"))) {
        print $2
      }
    ' \
  | sort -uV | tail -n 1)
[ -n "$template" ] || fail "в каталоге pveam нет шаблона Alpine default для $lxc_arch"
msg "шаблон $template"
ostemplate="$VZTMPL_STORAGE:vztmpl/$template"
cached=$(pveam list "$VZTMPL_STORAGE") || fail "не удалось прочитать список шаблонов в '$VZTMPL_STORAGE'"
# Идентификатор тома может содержать пробелы. Отсекаем только колонку размера.
if printf '%s\n' "$cached" | awk -v volid="$ostemplate" '
  sub(/[[:blank:]]+[0-9]+([.,][0-9]+)?MB[[:space:]]*$/, "") && $0 == volid {found=1}
  END {exit !found}
'; then
  msg "шаблон уже скачан в $VZTMPL_STORAGE"
else
  pveam download "$VZTMPL_STORAGE" "$template"
fi

is_physical() {
  local ifc=$1
  [ -e "/sys/class/net/$ifc" ] || return 1
  case "$ifc" in
    lo|vmbr*|veth*|tap*|fwpr*|fwln*|fwbr*) return 1 ;;
  esac
  [ "$(cat "/sys/class/net/$ifc/type")" = 1 ] || return 1
  [ ! -d "/sys/class/net/$ifc/bridge" ] || return 1
  return 0
}

if [ "$PVE_FIREWALL" = yes ] && [ -n "${PARENT_NIC:-}" ]; then
  fail "PVE_FIREWALL=yes несовместим с PARENT_NIC (macvlan не фильтруется PVE Firewall)"
fi

parent=
if [ "$PVE_FIREWALL" != yes ]; then
  if [ -n "$PARENT_NIC" ]; then
    is_physical "$PARENT_NIC" || fail "интерфейс '$PARENT_NIC' не похож на физический (мост vmbr для macvlan не подходит)"
    parent=$PARENT_NIC
  elif [ -d "/sys/class/net/$BRIDGE/brif" ]; then
    found=()
    for slave_path in "/sys/class/net/$BRIDGE/brif"/*; do
      [ -e "$slave_path" ] || continue
      slave=$(basename -- "$slave_path")
      if is_physical "$slave"; then
        found+=("$slave")
      fi
    done
    if [ "${#found[@]}" -eq 1 ]; then
      parent=${found[0]}
    fi
  fi
fi

net_mode=veth
if [ "$PVE_FIREWALL" = yes ]; then
  msg "PVE Firewall включён: принудительно используется сеть veth в $BRIDGE"
elif [ -n "$parent" ] && [ -n "$VLAN_TAG" ]; then
  vlan_if="${parent}.${VLAN_TAG}"
  if [ -e "/sys/class/net/$vlan_if" ]; then
    parent=$vlan_if
    msg "для macvlan с VLAN $VLAN_TAG используется интерфейс хоста $parent"
  else
    msg "ПРЕДУПРЕЖДЕНИЕ: macvlan с VLAN $VLAN_TAG требует субинтерфейс $vlan_if; используется veth в $BRIDGE"
    parent=
  fi
fi
if [ -n "$parent" ]; then
  if ip link add "$probe_if" link "$parent" type macvlan mode bridge; then
    probe_created=1
    ip link del "$probe_if" || fail "не удалось убрать интерфейс проверки $probe_if"
    probe_created=0
    net_mode=macvlan
    msg "сеть: macvlan mode=bridge на $parent"
  else
    msg "ПРЕДУПРЕЖДЕНИЕ: macvlan на $parent не создаётся, используется veth в $BRIDGE"
  fi
else
  if [ -z "$VLAN_TAG" ]; then
    msg "ПРЕДУПРЕЖДЕНИЕ: физический интерфейс для macvlan не определён, используется veth в $BRIDGE"
  fi
fi

create_args=(
  pct create "$CTID" "$ostemplate"
  --hostname "$VM_HOSTNAME"
  --cores "$CORES"
  --memory "$MEMORY"
  --swap 0
  --rootfs "${STORAGE}:${DISK_GB}"
  --unprivileged 1
  --onboot 0
  --ssh-public-keys "$SSH_PUBKEY_FILE"
  --nameserver "$VM_NAMESERVER"
)
if [ -n "$SEARCH_DOMAIN" ]; then
  create_args+=(--searchdomain "$SEARCH_DOMAIN")
fi
startup='order=1,up=30'
create_args+=(--startup "$startup")
if [ "$net_mode" = veth ]; then
  fw_flag=0
  [ "$PVE_FIREWALL" = yes ] && fw_flag=1
  net0="name=eth0,bridge=${BRIDGE},firewall=${fw_flag},ip=${VM_IP}/${VM_CIDR},gw=${GATEWAY},type=veth"
  if [ -n "$VLAN_TAG" ]; then
    net0="${net0},tag=${VLAN_TAG}"
  fi
  create_args+=(--net0 "$net0")
fi

msg "создание контейнера $CTID"
"${create_args[@]}"
if [ "$PVE_FIREWALL" = yes ]; then
  [ -r "$KIT_DIR/lib/pve-firewall.sh" ] || fail "не найден $KIT_DIR/lib/pve-firewall.sh для настройки PVE Firewall"
  # shellcheck source=lib/pve-firewall.sh
  source "$KIT_DIR/lib/pve-firewall.sh"
  apply_pve_firewall "$CTID" || fail "не удалось записать профиль PVE Firewall для CTID $CTID"
fi

conf="/etc/pve/lxc/${CTID}.conf"
[ -f "$conf" ] || fail "нет конфига $conf"
if ! grep -q '^lxc\.sysctl\.net\.ipv4\.ip_unprivileged_port_start:' "$conf"; then
  printf 'lxc.sysctl.net.ipv4.ip_unprivileged_port_start: 53\n' >> "$conf"
fi

if [ "$net_mode" = macvlan ]; then
  if grep -q '^lxc\.net\.0\.type:' "$conf"; then
    fail "в $conf уже есть lxc.net.0"
  fi
  {
    printf 'lxc.net.0.type: macvlan\n'
    printf 'lxc.net.0.macvlan.mode: bridge\n'
    printf 'lxc.net.0.link: %s\n' "$parent"
    printf 'lxc.net.0.flags: up\n'
    printf 'lxc.net.0.name: eth0\n'
  } >> "$conf"
fi

msg "запуск контейнера $CTID"
pct start "$CTID"
started=1

if [ "$net_mode" = macvlan ]; then
  cat > "$work/interfaces" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address ${VM_IP}/${VM_CIDR}
    gateway ${GATEWAY}
EOF
  {
    printf 'nameserver %s\n' "$VM_NAMESERVER"
    if [ -n "$SEARCH_DOMAIN" ]; then
      printf 'search %s\n' "$SEARCH_DOMAIN"
    fi
  } > "$work/resolv.conf"
  pct push "$CTID" "$work/interfaces" /etc/network/interfaces
  pct push "$CTID" "$work/resolv.conf" /etc/resolv.conf
  pct exec "$CTID" -- touch /etc/network/.pve-ignore.interfaces
  pct exec "$CTID" -- rc-update add networking boot >/dev/null \
    || fail "не удалось настроить автозапуск сети в OpenRC для контейнера $CTID"
  pct exec "$CTID" -- ifdown eth0 || true
  pct exec "$CTID" -- ifup eth0
  pct push "$CTID" "$work/resolv.conf" /etc/resolv.conf
fi

ready=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  if pct exec "$CTID" -- ip -4 addr show dev eth0 2>/dev/null | grep -F "inet ${VM_IP}/" >/dev/null; then
    ready=1
    break
  fi
  sleep 2
done
[ "$ready" = 1 ] || fail "в контейнере не появился адрес ${VM_IP}"

msg "пакеты Alpine и sshd"
pct push "$CTID" "$KIT_DIR/remote/ct-prep.sh" /usr/local/sbin/mosdns-ct-prep
pct exec "$CTID" -- chmod 755 /usr/local/sbin/mosdns-ct-prep
pct exec "$CTID" -- /usr/local/sbin/mosdns-ct-prep

msg "развёртывание файлов mosdns в контейнер"
while read -r mode dest; do
  [ -n "$dest" ] || continue
  pct exec "$CTID" -- mkdir -p "$(dirname -- "$dest")"
  pct push "$CTID" "$work/root$dest" "$dest"
  pct exec "$CTID" -- chmod "$mode" "$dest"
done < "$work/manifest"

pct push "$CTID" "$KIT_DIR/remote/dns-check.sh" /usr/local/sbin/mosdns-dns-check
pct exec "$CTID" -- chmod 755 /usr/local/sbin/mosdns-dns-check

msg "первичная настройка mosdns (это может занять несколько минут)"
pct exec "$CTID" -- /usr/local/sbin/mosdns-firstboot "$MOSDNS_VERSION"
if [ -f "$work/root/usr/local/sbin/mosdns-zabbix-install" ]; then
  msg "установка Zabbix Agent 2 в контейнер $CTID"
  pct exec "$CTID" -- /usr/local/sbin/mosdns-zabbix-install
fi
if [ -f "$work/root/usr/local/sbin/mosdns-mcp-install" ]; then
  msg "установка mosdns-mcp в контейнер $CTID"
  pct exec "$CTID" -- sh -c 'command -v openssl >/dev/null 2>&1 || apk add --no-cache openssl >/dev/null'
  pct exec "$CTID" -- /usr/local/sbin/mosdns-mcp-install \
    --version "${MCP_VERSION:-latest}" \
    --listen "${MCP_LISTEN:-127.0.0.1:8765}" \
    --acl "${MCP_ACL:-127.0.0.1/32,::1/128}"
fi

printf 'result_net=%s\n' "$net_mode"
printf 'result_ip=%s\n' "$VM_IP"
printf 'result_id=%s\n' "$CTID"
if [ "$net_mode" = macvlan ]; then
  printf 'result_parent=%s\n' "$parent"
else
  printf 'result_parent=\n'
fi
