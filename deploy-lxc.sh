#!/bin/bash
# Запускается на ХОСТЕ Proxmox VE от root. Разворачивает непривилегированный LXC-контейнер Alpine с mosdns
# через installer/remote/lxc-deploy.sh (POSIX/Linux альтернатива Install-MosdnsPve.ps1 -Mode Lxc).
#
# Использование:
#   ./deploy-lxc.sh --ctid 154 --name mosdns-2 --ip 10.10.10.54 --gw 10.10.10.1 [--parent-nic nic0] [--dry-run]
#
# Флаги (остальные значения берутся из params.env):
#   --ctid N             CTID нового контейнера (обязательно или из VMID)
#   --name NAME          имя контейнера и узла (по умолчанию = VM_HOSTNAME)
#   --storage S          хранилище rootfs (по умолчанию STORAGE из params.env)
#   --vztmpl-storage S   хранилище шаблонов Alpine (по умолчанию SNIPPET_STORAGE)
#   --parent-nic IFACE   физический интерфейс для macvlan (пусто = автоопределение или veth)
#   --disk-gb N          размер rootfs в ГБ (по умолчанию из DISK_SIZE)
#   --params --ip --cidr --gw --hostname --nameserver --bridge --vlan --ssh-key-file
#   --mosdns-version --alpine-arch --local-dns --router-dns --block-aaaa --lan-zone --hosts-file --filter-profile default|security-only
#   --pve-firewall yes|no --pve-firewall-dns-cidrs CIDRS --pve-firewall-admin-cidrs CIDRS
#   --dry-run            проверить параметры и показать план без создания контейнера
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export PVE_KIT_ROOT=$ROOT
# shellcheck source=lib/host-common.sh
source "$ROOT/lib/host-common.sh"
# shellcheck source=lib/pve-firewall.sh
source "$ROOT/lib/pve-firewall.sh"

CTID=
LXC_NAME=
VZTMPL_STORAGE=
PARENT_NIC=
DISK_GB=
HOSTNAME_SET=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --ctid) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; CTID=$2; shift 2 ;;
    --name) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; LXC_NAME=$2; shift 2 ;;
    --hostname) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; VM_HOSTNAME=$2; HOSTNAME_SET=1; shift 2 ;;
    --vztmpl-storage) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; VZTMPL_STORAGE=$2; shift 2 ;;
    --parent-nic) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; PARENT_NIC=$2; shift 2 ;;
    --disk-gb) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; DISK_GB=$2; shift 2 ;;
    --*) [ $# -ge 2 ] || fail "флагу $1 нужно значение"
         parse_common_flag "$1" "$2" || fail "неизвестный флаг: $1"
         shift 2 ;;
    *) fail "неожиданный аргумент: $1" ;;
  esac
done

load_params
[ -n "$CTID" ] || CTID=${VMID:-}
is_vmid "$CTID" || fail "укажите допустимый --ctid (100..999999999)"
if [ "$HOSTNAME_SET" = 0 ] && [ -n "$LXC_NAME" ]; then
  VM_HOSTNAME=$LXC_NAME
fi
validate_params
[ -n "$VZTMPL_STORAGE" ] || VZTMPL_STORAGE=$SNIPPET_STORAGE
if [ -z "$DISK_GB" ]; then
  [[ $DISK_SIZE =~ ^([1-9][0-9]*)G$ ]] || fail "DISK_SIZE='$DISK_SIZE' должен быть в гигабайтах (например 2G) или задайте --disk-gb"
  DISK_GB=${BASH_REMATCH[1]}
else
  [[ $DISK_GB =~ ^[1-9][0-9]*$ ]] || fail "--disk-gb должен быть положительным целым числом"
fi
if [ -n "$PARENT_NIC" ]; then
  [[ $PARENT_NIC =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]] || fail "недопустимое имя интерфейса --parent-nic: $PARENT_NIC"
  if [ "$PVE_FIREWALL" = yes ]; then
    fail "PVE_FIREWALL=yes несовместим с --parent-nic (macvlan); используйте veth"
  fi
fi

if [ "$DRY_RUN" = 1 ]; then
  render_vm_user_data > /dev/null
  msg "[dry-run] LXC CTID=$CTID ($VM_HOSTNAME), arch=$ALPINE_ARCH, storage=$STORAGE, vztmpl=$VZTMPL_STORAGE, ip=$VM_IP/$VM_CIDR, gw=$GATEWAY"
  if [ "$PVE_FIREWALL" = yes ]; then
    apply_pve_firewall "$CTID"
  fi
  exit 0
fi

[ "$(id -u)" -eq 0 ] || fail "запускайте от root на хосте PVE"
PUBKEY=$(read_pubkey)
stage=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-lxc-cli.XXXXXXXX")
cleanup() { rm -rf -- "$stage"; }
trap cleanup EXIT

cp -R "$ROOT/lib" "$ROOT/cloud-init" "$ROOT/mosdns" "$ROOT/vm" "$stage/"
cp "$ROOT/config.yaml" "$ROOT/update-lists.sh" "$stage/"
mkdir -p "$stage/remote"
cp "$ROOT/installer/remote/"*.sh "$stage/remote/"
if [ -d "$ROOT/zabbix" ]; then cp -R "$ROOT/zabbix" "$stage/"; fi
if [ -d "$ROOT/mcp" ]; then cp -R "$ROOT/mcp" "$stage/"; fi
printf '%s\n' "$PUBKEY" > "$stage/vm-admin.pub"

write_env_kv() {
  local key=$1 val=$2
  [[ $val != *$'\r'* && $val != *$'\n'* && $val != *"'"* ]] \
    || fail "значение $key содержит недопустимый символ для передачи в LXC"
  if [[ $val =~ ^[A-Za-z0-9_./:+-]*$ ]]; then
    printf '%s=%s\n' "$key" "$val"
  else
    printf "%s='%s'\n" "$key" "$val"
  fi
}
{
  write_env_kv VM_IP "$VM_IP"
  write_env_kv VM_CIDR "$VM_CIDR"
  write_env_kv GATEWAY "$GATEWAY"
  write_env_kv VM_HOSTNAME "$VM_HOSTNAME"
  write_env_kv VM_NAMESERVER "$VM_NAMESERVER"
  write_env_kv SEARCH_DOMAIN "$SEARCH_DOMAIN"
  write_env_kv SSH_PUBKEY_FILE "$stage/vm-admin.pub"
  write_env_kv MOSDNS_VERSION "$MOSDNS_VERSION"
  write_env_kv LOCAL_DNS "$LOCAL_DNS"
  write_env_kv ROUTER_DNS "$ROUTER_DNS"
  write_env_kv PTR_NETS "$PTR_NETS"
  write_env_kv BLOCK_AAAA "$BLOCK_AAAA"
  write_env_kv FILTER_PROFILE "$FILTER_PROFILE"
  write_env_kv ENABLE_LAN_ZONE "$ENABLE_LAN_ZONE"
  write_env_kv HOSTS_FILE "$HOSTS_FILE"
  write_env_kv INSTALL_ZABBIX_AGENT "$INSTALL_ZABBIX_AGENT"
  write_env_kv ZABBIX_SERVER "$ZABBIX_SERVER"
  write_env_kv ZABBIX_SERVER_ACTIVE "$ZABBIX_SERVER_ACTIVE"
  write_env_kv ZABBIX_HOSTNAME "$ZABBIX_HOSTNAME"
  write_env_kv INSTALL_MCP "$INSTALL_MCP"
  write_env_kv MCP_VERSION "$MCP_VERSION"
  write_env_kv MCP_LISTEN "$MCP_LISTEN"
  write_env_kv MCP_ACL "$MCP_ACL"
} > "$stage/params.env"

KIT_DIR="$stage" \
CTID="$CTID" \
STORAGE="$STORAGE" \
VZTMPL_STORAGE="$VZTMPL_STORAGE" \
BRIDGE="$BRIDGE" \
VLAN_TAG="$VLAN_TAG" \
PARENT_NIC="$PARENT_NIC" \
ALPINE_ARCH="$ALPINE_ARCH" \
VM_IP="$VM_IP" \
VM_CIDR="$VM_CIDR" \
GATEWAY="$GATEWAY" \
VM_HOSTNAME="$VM_HOSTNAME" \
VM_NAMESERVER="$VM_NAMESERVER" \
SEARCH_DOMAIN="$SEARCH_DOMAIN" \
SSH_PUBKEY_FILE="$stage/vm-admin.pub" \
MOSDNS_VERSION="$MOSDNS_VERSION" \
CORES="$CORES" \
MEMORY="$MEMORY" \
DISK_GB="$DISK_GB" \
INSTALL_ZABBIX_AGENT="$INSTALL_ZABBIX_AGENT" \
ZABBIX_SERVER="$ZABBIX_SERVER" \
ZABBIX_SERVER_ACTIVE="$ZABBIX_SERVER_ACTIVE" \
ZABBIX_HOSTNAME="$ZABBIX_HOSTNAME" \
MCP_VERSION="$MCP_VERSION" \
MCP_LISTEN="$MCP_LISTEN" \
MCP_ACL="$MCP_ACL" \
PVE_FIREWALL="$PVE_FIREWALL" \
PVE_FIREWALL_DNS_CIDRS="$PVE_FIREWALL_DNS_CIDRS" \
PVE_FIREWALL_ADMIN_CIDRS="$PVE_FIREWALL_ADMIN_CIDRS" \
PVE_FIREWALL_ZABBIX_CIDRS="$PVE_FIREWALL_ZABBIX_CIDRS" \
PVE_FIREWALL_MCP_CIDRS="$PVE_FIREWALL_MCP_CIDRS" \
PTR_NETS="$PTR_NETS" \
INSTALL_MCP="$INSTALL_MCP" \
bash "$stage/remote/lxc-deploy.sh"

pct set "$CTID" --onboot 1
msg "готово: LXC CTID=$CTID ($VM_HOSTNAME, $VM_IP/$VM_CIDR) запущен и включён в автозапуск"
