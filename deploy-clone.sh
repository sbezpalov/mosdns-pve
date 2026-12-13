#!/bin/bash
# Запускается на ХОСТЕ Proxmox VE от root. Клонирует шаблон, созданный build-template.sh,
# собирает для клона собственный cloud-init user-data (IP, имя, ключ, списки хостов) и запускает VM.
#
# Использование:
#   ./deploy-clone.sh --vmid 153 --name mosdns --ip 10.10.10.53 --gw 10.10.10.1 [--start]
#
# Флаги (остальные значения берутся из params.env):
#   --template N        VMID шаблона (по умолчанию VMID из params.env)
#   --vmid N            VMID нового VM (обязательно)
#   --name NAME         имя VM в PVE (по умолчанию mosdns)
#   --hostname NAME     имя узла внутри VM (по умолчанию = --name)
#   --target-storage S  хранилище для полного клона (по умолчанию — как у шаблона)
#   --ip --cidr --gw --nameserver --bridge --vlan --ssh-key-file --mosdns-version
#   --local-dns "IP IP" --block-aaaa yes|no --lan-zone yes|no --hosts-file FILE --params FILE --filter-profile default|security-only
#   --start             запустить VM после создания
#   --wait-ready        при --start дождаться Guest Agent и ответа DNS перед --onboot 1
#   --defer-onboot      оставить автозапуск выключенным для последующей проверки VM
#   --dry-run           только показать команды qm
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export PVE_KIT_ROOT=$ROOT
# shellcheck source=lib/host-common.sh
source "$ROOT/lib/host-common.sh"
# shellcheck source=lib/pve-firewall.sh
source "$ROOT/lib/pve-firewall.sh"

TEMPLATE_ID=
NEW_VMID=
VM_NAME=mosdns
TARGET_STORAGE=
START=0
WAIT_READY=0
DEFER_ONBOOT=0
HOSTNAME_SET=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --start) START=1; shift ;;
    --wait-ready) WAIT_READY=1; shift ;;
    --defer-onboot) DEFER_ONBOOT=1; shift ;;
    --template) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; TEMPLATE_ID=$2; shift 2 ;;
    --vmid) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; NEW_VMID=$2; shift 2 ;;
    --name) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; VM_NAME=$2; shift 2 ;;
    --hostname) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; VM_HOSTNAME=$2; HOSTNAME_SET=1; shift 2 ;;
    --target-storage) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; TARGET_STORAGE=$2; shift 2 ;;
    --*) [ $# -ge 2 ] || fail "флагу $1 нужно значение"
         parse_common_flag "$1" "$2" || fail "неизвестный флаг: $1"
         shift 2 ;;
    *) fail "неожиданный аргумент: $1" ;;
  esac
done

[ -n "$NEW_VMID" ] || fail "укажите --vmid НОВЫЙ_VMID"
# --vmid в parse_common_flag не используется: здесь он означает VMID клона, а VMID шаблона берётся из --template/params
load_params
TEMPLATE_ID=${TEMPLATE_ID:-$VMID}
VMID=$NEW_VMID
[ "$HOSTNAME_SET" = 1 ] || VM_HOSTNAME=$VM_NAME
[[ $VM_NAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || fail "VM_NAME='$VM_NAME' — недопустимое имя VM"
if [ -n "$TARGET_STORAGE" ]; then
  [[ $TARGET_STORAGE != *,* ]] || fail "TARGET_STORAGE не должен содержать запятых"
fi
validate_params
is_vmid "$TEMPLATE_ID" || fail "VMID шаблона должен быть числом 100..999999999"
[ "$TEMPLATE_ID" != "$NEW_VMID" ] || fail "VMID клона должен отличаться от VMID шаблона"

if [ "$DRY_RUN" != 1 ]; then
  [ "$(id -u)" -eq 0 ] || fail "запускайте от root на хосте PVE"
  need qm pvesm perl
  if [ "$START" = 1 ] && [ "$WAIT_READY" = 1 ]; then
    need dig
  fi
  # shellcheck source=lib/pve-storage.sh
  source "$ROOT/lib/pve-storage.sh"
  # shellcheck source=lib/pve-guest.sh
  source "$ROOT/lib/pve-guest.sh"
  pve_require_free_guest "$NEW_VMID"
  qm config "$TEMPLATE_ID" 2>/dev/null | grep -Fx 'template: 1' >/dev/null \
    || fail "VMID $TEMPLATE_ID не является шаблоном (сначала ./build-template.sh)"
  if [ -n "$TARGET_STORAGE" ]; then
    pve_storage_active "$TARGET_STORAGE" images \
      || fail "активное хранилище '$TARGET_STORAGE' для дисков VM не найдено (тип images или vm-vol)"
  fi
  pve_storage_active "$SNIPPET_STORAGE" snippets \
    || fail "в активном хранилище '$SNIPPET_STORAGE' не включён тип содержимого 'snippets'"
fi

SNIPPET_NAME="mosdns-user-data-$NEW_VMID.yaml"
if [ "$DRY_RUN" = 1 ]; then
  render_vm_user_data > /dev/null
else
  stage_vm_user_data "$SNIPPET_NAME"
fi

msg "клонирование шаблона $TEMPLATE_ID -> $NEW_VMID"
clone_args=(qm clone "$TEMPLATE_ID" "$NEW_VMID" --name "$VM_NAME" --full 1)
[ -z "$TARGET_STORAGE" ] || clone_args+=(--storage "$TARGET_STORAGE")
run "${clone_args[@]}"
run qm set "$NEW_VMID" --onboot 0

if [ "$DRY_RUN" != 1 ]; then
  msg "user-data для VM $NEW_VMID ($VM_HOSTNAME, $VM_IP/$VM_CIDR)"
  publish_vm_user_data
fi

clone_settings=(
  --cicustom "user=$SNIPPET_STORAGE:snippets/$SNIPPET_NAME"
  --ipconfig0 "ip=$VM_IP/$VM_CIDR,gw=$GATEWAY"
  --nameserver "$VM_NAMESERVER"
  --startup "order=1,up=30"
)
if [ -n "$SEARCH_DOMAIN" ]; then
  clone_settings+=(--searchdomain "$SEARCH_DOMAIN")
else
  clone_settings+=(--delete searchdomain)
fi
if [ -n "$BRIDGE_CONFIGURED" ] || [ -n "$VLAN_CONFIGURED" ] || [ "$PVE_FIREWALL" = yes ]; then
  if [ "$DRY_RUN" = 1 ]; then
    [ -z "$BRIDGE_CONFIGURED" ] || msg "net0 клона: задать bridge=$BRIDGE"
    [ -z "$VLAN_CONFIGURED" ] || msg "net0 клона: задать VLAN_TAG=${VLAN_TAG:-<без тега>}"
    [ "$PVE_FIREWALL" != yes ] || msg "net0 клона: задать firewall=1"
  else
    net0=$(qm config "$NEW_VMID" | sed -n 's/^net0: //p')
    [ -n "$net0" ] || fail "в конфигурации клона $NEW_VMID отсутствует net0"
    IFS=, read -r -a net_opts <<< "$net0"
    net0=${net_opts[0]}
    for opt in "${net_opts[@]:1}"; do
      if [[ ( -n $BRIDGE_CONFIGURED && $opt == bridge=* ) || ( -n $VLAN_CONFIGURED && $opt == tag=* ) || ( $PVE_FIREWALL == yes && $opt == firewall=* ) ]]; then
        continue
      fi
      net0+=",$opt"
    done
    [ -z "$BRIDGE_CONFIGURED" ] || net0+=",bridge=$BRIDGE"
    if [ -n "$VLAN_CONFIGURED" ] && [ -n "$VLAN_TAG" ]; then net0+=",tag=$VLAN_TAG"; fi
    if [ "$PVE_FIREWALL" = yes ]; then net0+=",firewall=1"; fi
    clone_settings+=(--net0 "$net0")
  fi
fi

run qm set "$NEW_VMID" "${clone_settings[@]}"
if [ "$PVE_FIREWALL" = yes ]; then
  apply_pve_firewall "$NEW_VMID" || fail "не удалось записать профиль PVE Firewall для VM $NEW_VMID"
fi

if [ "$START" = 1 ]; then
  run qm start "$NEW_VMID"
  if [ "$DRY_RUN" != 1 ]; then
    msg "VM $NEW_VMID запущена; первичная настройка работает внутри VM"
    if [ "$WAIT_READY" = 1 ]; then
      msg "ожидание Guest Agent и DNS на VM $NEW_VMID ($VM_IP)"
      ready=0
      for _ in $(seq 1 150); do
        if qm guest cmd "$NEW_VMID" ping >/dev/null 2>&1 &&
          [ "$(dig +time=2 +tries=1 +short "@$VM_IP" dns.home.arpa 2>/dev/null | head -n 1)" = "$VM_IP" ] &&
          [ "$(dig +tcp +time=2 +tries=1 +short "@$VM_IP" dns.home.arpa 2>/dev/null | head -n 1)" = "$VM_IP" ]; then
          ready=1
          break
        fi
        sleep 2
      done
      [ "$ready" = 1 ] || fail "VM $NEW_VMID не подтвердила готовность Guest Agent и DNS за отведённое время"
    fi
  fi
fi
if [ "$DEFER_ONBOOT" = 0 ]; then
  run qm set "$NEW_VMID" --onboot 1
fi

[ "$DRY_RUN" != 1 ] || exit 0

cat >&2 <<DONE

Готово: VM $NEW_VMID ($VM_NAME), $VM_IP/$VM_CIDR, шлюз $GATEWAY.
Проверка (через 2–3 минуты):
  dig @$VM_IP dns.home.arpa +short       # ожидается $VM_IP
  ssh alpine@$VM_IP 'doas mosdns-ctl status'
DONE
