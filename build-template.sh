#!/bin/bash
# Запускается на ХОСТЕ Proxmox VE от root. Создаёт шаблон VM с Alpine Linux + cloud-init,
# в который при первом запуске клона ставится mosdns v5 (user-data генерируется из файлов комплекта).
#
# Что делает:
#   1. скачивает официальный cloud-образ Alpine (cloudinit, nocloud, x86_64; последний стабильный
#      выпуск) и сверяет sha512 с файлом .sha512 с dl-cdn.alpinelinux.org;
#   2. собирает cloud-init user-data и кладёт его в snippets-хранилище PVE;
#   3. создаёт VM: 1 vCPU, 512 МБ, диск 2 ГБ (virtio), сеть virtio, cloud-init диск,
#      qemu-guest-agent; автозапуск настраивается при развёртывании клона;
#   4. превращает VM в шаблон (qm template).
#
# Параметры: переменные в params.env (см. params.env.example), переменные окружения или флаги:
#   --params FILE --vmid N --storage S --snippet-storage S --bridge B --vlan N
#   --ip A.B.C.D --cidr N --gw A.B.C.D --hostname NAME --nameserver A.B.C.D
#   --ssh-key-file ПУТЬ_К_ПУБЛИЧНОМУ_КЛЮЧУ --mosdns-version vX.Y.Z|latest --local-dns "IP IP"
#   --block-aaaa yes|no --lan-zone yes|no --hosts-file FILE --alpine-branch latest-stable|v3.25
#   --dry-run   только показать команды qm (без изменений на хосте)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export PVE_KIT_ROOT=$ROOT
# shellcheck source=lib/host-common.sh
source "$ROOT/lib/host-common.sh"

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --alpine-branch) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; ALPINE_BRANCH=$2; shift 2 ;;
    --*) [ $# -ge 2 ] || fail "флагу $1 нужно значение"
         parse_common_flag "$1" "$2" || fail "неизвестный флаг: $1"
         shift 2 ;;
    *) fail "неожиданный аргумент: $1" ;;
  esac
done

load_params
validate_params
[[ $ALPINE_BRANCH == latest-stable || $ALPINE_BRANCH =~ ^v[0-9]+\.[0-9]+$ ]] \
  || fail "ALPINE_BRANCH должен быть latest-stable или vX.Y"
[ "$ALPINE_ARCH" = x86_64 ] || fail "для шаблона PVE поддерживается ALPINE_ARCH=x86_64"
[[ $DISK_SIZE =~ ^[1-9][0-9]*[KMGT]$ ]] || fail "DISK_SIZE должен быть размером в формате 2G"

SNIPPET_NAME="mosdns-user-data-template-$VMID.yaml"
resize=1
# ---------------------------------------------------------------- проверки PVE
if [ "$DRY_RUN" = 1 ]; then
  IMG="$WORKDIR/alpine-X.Y.Z-$ALPINE_ARCH-cloudinit-rN-SHA512.qcow2"
  render_vm_user_data > /dev/null
  msg "выбор образа Alpine ($ALPINE_BRANCH) и сверка SHA-512 при реальном запуске"
else
  [ "$(id -u)" -eq 0 ] || fail "запускайте от root на хосте PVE"
  need qm pvesm curl sha512sum stat sort qemu-img numfmt perl
  perl -MJSON::PP -e 1 >/dev/null 2>&1 || fail "Perl-модуль JSON::PP нужен для чтения размера образа из qemu-img"
  if qm status "$VMID" >/dev/null 2>&1; then
    fail "VMID $VMID уже существует. Выберите другой (--vmid) или удалите VM вручную."
  fi
  pvesm status --content images 2>/dev/null | awk 'NR>1 && $3 == "active" {print $1}' | grep -Fx -- "$STORAGE" >/dev/null \
    || fail "активное хранилище '$STORAGE' с типом 'images' не найдено (pvesm status)"
  pvesm status --content snippets 2>/dev/null | awk 'NR>1 && $3 == "active" {print $1}' | grep -Fx -- "$SNIPPET_STORAGE" >/dev/null \
    || fail "в активном хранилище '$SNIPPET_STORAGE' не включён тип содержимого 'snippets'.
Включите: Datacenter -> Storage -> $SNIPPET_STORAGE -> Edit -> Content -> Snippets
(или: pvesm set $SNIPPET_STORAGE --content iso,vztmpl,backup,snippets — перечислите все нужные типы)"

  # Кеш используется от root. Каталог должен принадлежать root и быть защищён от записи другими.
  [ ! -L "$WORKDIR" ] || fail "WORKDIR не должен быть символической ссылкой"
  if [ ! -d "$WORKDIR" ]; then (umask 077; mkdir -p -- "$WORKDIR"); fi
  read -r owner mode < <(stat -c '%u %a' -- "$WORKDIR")
  if [[ $owner != 0 || ! $mode =~ ^[0-7]+$ ]] || (( (8#$mode & 8#022) != 0 )); then
    fail "WORKDIR должен принадлежать root и запрещать запись группе и остальным"
  fi

  BASE="https://dl-cdn.alpinelinux.org/alpine/$ALPINE_BRANCH/releases/cloud"
  download() {
    local limit=$1
    shift
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 3 --max-time "$limit" "$@"
  }
  msg "поиск последнего cloud-образа Alpine ($ALPINE_BRANCH, $ALPINE_ARCH, cloudinit)"
  listing=$(download 60 "$BASE/") || fail "не удалось получить $BASE/"
  IMG_NAME=$(printf '%s\n' "$listing" \
    | { grep -oE "href=\"alpine-[0-9]+\.[0-9]+\.[0-9]+-${ALPINE_ARCH}-cloudinit-r[0-9]+\.qcow2\"" || true; } \
    | sed -e 's/^href="//' -e 's/"$//' | sort -uV | tail -n 1)
  [ -n "$IMG_NAME" ] || fail "в $BASE/ нет подходящего образа"
  want=$(download 60 "$BASE/$IMG_NAME.sha512" | awk 'NR == 1 {print $1}') \
    || fail "не удалось получить sha512 для $IMG_NAME"
  [[ $want =~ ^[0-9a-f]{128}$ ]] || fail "некорректная sha512 для $IMG_NAME"
  # При повторной публикации релиза другая сборка получит отдельный путь.
  IMG="$WORKDIR/${IMG_NAME%.qcow2}-$want.qcow2"
  if [ ! -L "$IMG" ] && [ -f "$IMG" ] && [ "$(sha512sum "$IMG" | cut -d' ' -f1)" = "$want" ]; then
    msg "образ уже скачан и проверен: $IMG"
  else
    part=$(mktemp -- "$WORKDIR/.$IMG_NAME.XXXXXX")
    trap 'rm -f -- "$part"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    legacy_image=$WORKDIR/$IMG_NAME
    have=
    if [ ! -L "$legacy_image" ] && [ -f "$legacy_image" ] && cp -- "$legacy_image" "$part"; then
      have=$(sha512sum "$part" | cut -d' ' -f1)
    fi
    if [ "$have" = "$want" ]; then
      msg "используется проверенная копия из прежнего кэша: $legacy_image"
    else
      msg "скачивание $BASE/$IMG_NAME"
      download 900 "$BASE/$IMG_NAME" -o "$part"
      have=$(sha512sum "$part" | cut -d' ' -f1)
      [ "$have" = "$want" ] || fail "sha512 не совпал: ожидалось $want, получено $have"
    fi
    mv -fT -- "$part" "$IMG"
    trap - EXIT
    msg "sha512 совпал"
  fi

  want_bytes=$(numfmt --from=iec "$DISK_SIZE") || fail "некорректный размер DISK_SIZE"
  # Во вложенных узлах QEMU также указывает virtual-size для файлов бэкенда.
  img_bytes=$(qemu-img info --output=json "$IMG" \
    | perl -MJSON::PP -0777 -ne 'print decode_json($_)->{"virtual-size"} // ""') \
    || fail "не удалось прочитать размер образа"
  [[ $img_bytes =~ ^[1-9][0-9]*$ ]] || fail "не удалось определить размер образа"
  if [ "$img_bytes" -ge "$want_bytes" ]; then
    resize=0
    msg "образ уже имеет виртуальный размер не меньше $DISK_SIZE"
  fi

  stage_vm_user_data "$SNIPPET_NAME"
fi

# ---------------------------------------------------------------- создание VM
NET0="virtio,bridge=$BRIDGE,firewall=0"
[ -z "$VLAN_TAG" ] || NET0="$NET0,tag=$VLAN_TAG"

msg "создание VM $VMID ($TEMPLATE_NAME)"
run qm create "$VMID" \
  --name "$TEMPLATE_NAME" \
  --description "mosdns (DNS-маршрутизатор) на Alpine Linux; шаблон собран build-template.sh" \
  --tags "mosdns;dns" \
  --ostype l26 \
  --cpu "$CPU_TYPE" --cores "$CORES" --sockets 1 \
  --memory "$MEMORY" --balloon 0 \
  --scsihw virtio-scsi-single \
  --net0 "$NET0" \
  --agent enabled=1 \
  --serial0 socket --vga serial0 \
  --onboot 0

msg "импорт диска (virtio) и изменение размера до $DISK_SIZE"
if [ "$DRY_RUN" = 1 ]; then
  run qm set "$VMID" --virtio0 "$STORAGE:0,import-from=$IMG,discard=on"
else
  if ! qm set "$VMID" --virtio0 "$STORAGE:0,import-from=$IMG,discard=on"; then
    warn "import-from не поддерживается этой версией PVE — используется qm importdisk"
    qm importdisk "$VMID" "$IMG" "$STORAGE"
    vol=$(qm config "$VMID" | awk -F': ' '/^unused0:/{print $2}')
    [ -n "$vol" ] || fail "после qm importdisk не найден диск unused0"
    qm set "$VMID" --virtio0 "$vol,discard=on"
  fi
fi

if [ "$resize" -eq 1 ]; then
  run qm disk resize "$VMID" virtio0 "$DISK_SIZE" || run qm resize "$VMID" virtio0 "$DISK_SIZE"
fi

msg "cloud-init, загрузка, сеть"
run qm set "$VMID" --ide2 "$STORAGE:cloudinit"
run qm set "$VMID" --boot order=virtio0
if [ "$DRY_RUN" != 1 ]; then publish_vm_user_data; fi
run qm set "$VMID" --cicustom "user=$SNIPPET_STORAGE:snippets/$SNIPPET_NAME"
run qm set "$VMID" --ipconfig0 "ip=$VM_IP/$VM_CIDR,gw=$GATEWAY"
if [ -n "$SEARCH_DOMAIN" ]; then
  run qm set "$VMID" --nameserver "$VM_NAMESERVER" --searchdomain "$SEARCH_DOMAIN"
else
  run qm set "$VMID" --nameserver "$VM_NAMESERVER"
fi

msg "превращение в шаблон"
run qm template "$VMID"

[ "$DRY_RUN" != 1 ] || exit 0

cat >&2 <<DONE

Готово: шаблон VMID=$VMID ($TEMPLATE_NAME).
Создать VM с mosdns:
  ./deploy-clone.sh --vmid <НОВЫЙ_VMID> --name mosdns --ip $VM_IP --gw $GATEWAY --start
Первичная настройка внутри VM занимает 1–3 минуты (apk, загрузка mosdns и списков);
журнал: /var/log/mosdns-firstboot.log (вход: ssh alpine@$VM_IP).
DONE
