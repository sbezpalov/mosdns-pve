#!/bin/bash
# Проверяет параметры клона без Proxmox и без доступа к сети.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export PERL5LIB="$ROOT/tests/fixtures${PERL5LIB:+:$PERL5LIB}"
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin" || true

fail() { printf '%s\n' "$*" >&2; exit 1; }

KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
printf '%s comment: [example] # comment\n' "$KEY" > "$WORK/key.pub"
cat > "$WORK/params.env" <<'PARAMS'
MOSDNS_VERSION=v5.1.2
LOCAL_DNS="192.0.2.1 tcp://192.0.2.2"
PTR_NETS="192.0.2.0/24 198.51.100.0/24"
BLOCK_AAAA=yes
FILTER_PROFILE=security-only
ENABLE_LAN_ZONE=yes
VLAN_TAG=20
VM_NAMESERVER=192.0.2.53
SEARCH_DOMAIN="office.example home.arpa"
PARAMS

mkdir -p "$WORK/bin" "$WORK/snippets"
export MOCK_PVE_SNIPPETS="$WORK/snippets" MOCK_PVE_CALLS="$WORK/pve-calls"
export MOCK_IMAGE="$WORK/test-image.qcow2"
printf 'fixture for checksum verification\n' > "$MOCK_IMAGE"
cat > "$WORK/bin/qm" <<'SH'
#!/bin/sh
printf 'qm %s\n' "$*" >> "$MOCK_PVE_CALLS"
case "$1" in
  config)
    if [ "${MOCK_VM_IMPORT_FAILURE:-0}" = 1 ]; then printf 'unused0: local-lvm:vm-%s-disk-0\n' "$2"
    elif [ "$2" = 9053 ]; then printf 'template: 1\n'
    else printf 'net0: virtio=02:00:00:00:00:53,bridge=vmbr4,firewall=1,mtu=1450,tag=10\n'; fi ;;
  status) exit 1 ;;
  clone)
    if [ -n "${MOCK_CLONE_HOSTS:-}" ]; then
      printf 'changed.home.arpa 198.51.100.9\n' > "$MOCK_CLONE_HOSTS"
    fi
    [ "${MOCK_CLONE_FAILURE:-0}" = 0 ] ;;
  create)
    [ "${MOCK_VM_CREATE_FAILURE:-0}" = 0 ] || exit 1
    if [ -n "${MOCK_TEMPLATE_CREATE_HOOK:-}" ]; then sh "$MOCK_TEMPLATE_CREATE_HOOK"; fi ;;
  start) [ "${MOCK_VM_START_FAILURE:-0}" = 0 ] ;;
  importdisk) [ "${MOCK_VM_IMPORT_FAILURE:-0}" = 1 ] ;;
  disk)
    [ "$2" = resize ] || exit 2
    if [ "${MOCK_VM_RESIZE_FAILURE:-0}" = 1 ]; then
      printf 'mock PVE: disk resize failed\n' >&2
      exit 45
    fi ;;
  resize) ;;
  set)
    if [ "$3" = --ide2 ] && [ "${MOCK_TEMPLATE_CONFIG_FAILURE:-0}" = 1 ]; then exit 24; fi
    if [ "$3" = --virtio0 ]; then
      case "$4" in
        *,import-from=/*,discard=on)
          if [ "${MOCK_VM_IMPORT_FAILURE:-0}" = 1 ]; then
            printf 'mock PVE: disk import failed\n' >&2
            exit 43
          fi
          if [ -n "${MOCK_IMPORTED_IMAGE:-}" ]; then
            image=${4#*,import-from=}
            cp "${image%,discard=on}" "$MOCK_IMPORTED_IMAGE"
          fi ;;
        *,import-from=*) printf 'mock PVE: import-from requires an absolute path\n' >&2; exit 44 ;;
      esac
    fi ;;
  template) ;;
  *) exit 2 ;;
esac
SH
cat > "$WORK/bin/pvesm" <<'SH'
#!/bin/sh
printf 'pvesm %s\n' "$*" >> "$MOCK_PVE_CALLS"
case "$1" in
  status) printf 'mock PVE: unrelated storage did not respond\n' >&2; exit 37 ;;
  path)
    [ "${MOCK_SNIPPET_PATH_FAILURE:-0}" = 0 ] || exit 23
    printf '%s/%s\n' "$MOCK_PVE_SNIPPETS" "${2##*/}" ;;
  *) exit 2 ;;
esac
SH
printf '#!/bin/sh\nprintf "0\\n"\n' > "$WORK/bin/id"
printf '#!/bin/sh\nprintf "0 700\\n"\n' > "$WORK/bin/stat"
cat > "$WORK/bin/qemu-img" <<'SH'
#!/bin/sh
cat <<JSON
{
    "children": [
        {
            "name": "file",
            "info": {
                "virtual-size": 160235520,
                "format": "file"
            }
        }
    ],
    "virtual-size": ${MOCK_IMAGE_VIRTUAL_SIZE:-2147483648},
    "format": "qcow2"
}
JSON
SH
cat > "$WORK/bin/curl" <<'SH'
#!/bin/sh
printf 'curl %s\n' "$*" >> "$MOCK_PVE_CALLS"
while [ "$#" -gt 0 ]; do
  case "$1" in
    https://*/cloud/)
      printf '<a href="alpine-3.25.0-x86_64-cloudinit-r0.qcow2">image</a>\n'; exit ;;
    https://*.qcow2.sha512)
      sha512sum "$MOCK_IMAGE"; exit ;;
    https://*.qcow2)
      [ "$2" = -o ] && cp "$MOCK_IMAGE" "$3"; exit ;;
  esac
  shift
done
exit 2
SH
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

deploy() {
  "$ROOT/deploy-clone.sh" --params "$WORK/params.env" \
    --vmid 153 --ssh-key-file "$WORK/key.pub" "$@"
}

snippet=$MOCK_PVE_SNIPPETS/mosdns-user-data-153.yaml
extract() {
  awk -v file="$1" '$1 == "-" && $2 == "path:" { found = $3 == file }
    found && $1 == "content:" { print $2; exit }' "$snippet" | tr -d "'" | base64 -d
}

dry_run() {
  WORKDIR="$WORK/unused" "$@" --dry-run --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub" > "$WORK/preview"
  grep -Fq '[dry-run] qm' "$WORK/preview" || fail "не показаны команды PVE"
  [ ! -e "$WORK/unused" ] && [ ! -e "$MOCK_PVE_CALLS" ] && [ ! -e "$snippet" ] \
    || fail "dry-run вызвал PVE или изменил файлы"
}
dry_run "$ROOT/build-template.sh"
if deploy --dry-run --filter-profile ../security-only 2>"$WORK/profile.err"; then
  fail "принят неизвестный профиль фильтрации"
fi
grep -Fq FILTER_PROFILE "$WORK/profile.err" || fail "не указана причина отказа профиля"
dry_run "$ROOT/deploy-clone.sh" --vmid 153 --start
grep -Fq '[dry-run] qm start 153' "$WORK/preview" || fail "не показан запуск VM"

# Интерпретатор есть, но модуль JSON::PP может отсутствовать в минимальной системе.
mkdir "$WORK/no-json-pp"
printf '#!/bin/sh\nexit 1\n' > "$WORK/no-json-pp/perl"
chmod +x "$WORK/no-json-pp/perl"
if PATH="$WORK/no-json-pp:$PATH" WORKDIR="$WORK/without-json-pp" \
  "$ROOT/build-template.sh" --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub" \
  > "$WORK/json-pp.log" 2>&1; then
  fail "сборка началась без модуля JSON::PP"
fi
grep -Fq 'Perl-модуль JSON::PP' "$WORK/json-pp.log" || fail "нет точной диагностики отсутствия JSON::PP"
[ ! -e "$WORK/without-json-pp" ] && [ ! -e "$MOCK_PVE_CALLS" ] \
  || fail "без JSON::PP скрипт обратился к PVE или изменил файлы"

mkdir "$WORK/cache"
cache_name=alpine-3.25.0-x86_64-cloudinit-r0
image_sha=$(sha512sum "$MOCK_IMAGE" | cut -d' ' -f1)
cp "$MOCK_IMAGE" "$WORK/cache/$cache_name.qcow2"
WORKDIR="$WORK/cache" "$ROOT/build-template.sh" --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub"
cmp "$MOCK_IMAGE" "$WORK/cache/$cache_name-$image_sha.qcow2" || fail "в кеше нет проверенного образа"
if grep -Eq '^curl .*\.qcow2 -o ' "$MOCK_PVE_CALLS"; then fail "проверенный старый кеш скачан повторно"; fi
grep -Fxq 'qm template 9053' "$MOCK_PVE_CALLS" || fail "шаблон не создан"
if grep -Eq '^qm (disk resize|resize) ' "$MOCK_PVE_CALLS"; then
  fail "размер backend-файла принят за виртуальный размер диска"
fi
template_snippet=$MOCK_PVE_SNIPPETS/mosdns-user-data-template-9053.yaml
[ -s "$template_snippet" ] || fail "нет сниппета шаблона"
cp "$template_snippet" "$WORK/expected-template.yaml"
for failure in MOCK_VM_CREATE_FAILURE MOCK_TEMPLATE_CONFIG_FAILURE; do
  if env "$failure=1" "WORKDIR=$WORK/cache" MOSDNS_VERSION=v5.3.4 \
    "MOCK_PVE_CALLS=$WORK/$failure.calls" \
    "$ROOT/build-template.sh" --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub" \
    > "$WORK/$failure.log" 2>&1; then
    fail "$failure не остановил сборку шаблона"
  fi
  cmp "$WORK/expected-template.yaml" "$template_snippet" || fail "$failure затронул прежний сниппет шаблона"
  if grep -q '^qm template ' "$WORK/$failure.calls"; then fail "создан неполный шаблон"; fi
  if compgen -G "$MOCK_PVE_SNIPPETS/.mosdns-stage.*" >/dev/null; then fail "остался временный сниппет"; fi
done

import_status=0
MOCK_VM_IMPORT_FAILURE=1 WORKDIR="$WORK/cache" MOCK_PVE_CALLS="$WORK/import-failure.calls" \
  "$ROOT/build-template.sh" --vmid 9063 --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub" \
  > "$WORK/import-failure.log" 2>&1 || import_status=$?
[ "$import_status" -eq 43 ] || fail "сборка не сохранила исходный код ошибки импорта: $import_status"
grep -Fxq 'mock PVE: disk import failed' "$WORK/import-failure.log" || fail "исходная ошибка импорта потеряна"
if grep -Eq '^qm (importdisk |template |set 9063 --ide2 )' "$WORK/import-failure.calls"; then
  fail "сборка продолжилась после ошибки импорта"
fi
if compgen -G "$MOCK_PVE_SNIPPETS/.mosdns-stage.*" >/dev/null; then fail "остался временный сниппет после ошибки импорта"; fi
[ ! -e "$MOCK_PVE_SNIPPETS/mosdns-user-data-template-9063.yaml" ] || fail "после ошибки импорта опубликован сниппет"

MOCK_IMAGE_VIRTUAL_SIZE=1073741824 WORKDIR="$WORK/cache" MOCK_PVE_CALLS="$WORK/resize.calls" \
  "$ROOT/build-template.sh" --vmid 9065 --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub"
grep -Fxq 'qm disk resize 9065 virtio0 2G' "$WORK/resize.calls" || fail "сборка не расширила меньший диск"
grep -Fxq 'qm template 9065' "$WORK/resize.calls" || fail "после расширения не создан шаблон"

resize_status=0
MOCK_VM_RESIZE_FAILURE=1 MOCK_IMAGE_VIRTUAL_SIZE=1073741824 WORKDIR="$WORK/cache" \
  MOCK_PVE_CALLS="$WORK/resize-failure.calls" \
  "$ROOT/build-template.sh" --vmid 9066 --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub" \
  > "$WORK/resize-failure.log" 2>&1 || resize_status=$?
[ "$resize_status" -eq 45 ] || fail "сборка не сохранила исходный код ошибки расширения: $resize_status"
grep -Fxq 'mock PVE: disk resize failed' "$WORK/resize-failure.log" || fail "исходная ошибка расширения потеряна"
if grep -Eq '^qm (resize |template |set 9066 --ide2 )' "$WORK/resize-failure.calls"; then
  fail "сборка продолжилась после ошибки расширения"
fi
if compgen -G "$MOCK_PVE_SNIPPETS/.mosdns-stage.*" >/dev/null; then fail "остался временный сниппет после ошибки расширения"; fi
[ ! -e "$MOCK_PVE_SNIPPETS/mosdns-user-data-template-9066.yaml" ] || fail "после ошибки расширения опубликован сниппет"

(
  cd "$WORK"
  WORKDIR='relative cache' MOCK_PVE_CALLS="$WORK/relative-cache.calls" \
    "$ROOT/build-template.sh" --vmid 9064 --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub"
) > "$WORK/relative-cache.log" 2>&1 || fail "сборка с относительным WORKDIR не импортировала образ"
work_absolute=$(cd "$WORK" && pwd -P)
grep -Fq -- "import-from=$work_absolute/relative cache/" "$WORK/relative-cache.calls" \
  || fail "Proxmox не получил абсолютный путь к файлу в кэше"

# Вторая сборка публикует тот же релиз с новой контрольной суммой,
# пока первая находится между проверкой образа и его импортом.
printf 'republished image fixture\n' > "$WORK/republished.qcow2"
mkdir "$WORK/image-race"
printf 'invalid legacy image\n' > "$WORK/image-race/$cache_name.qcow2"
cat > "$WORK/build-republished.sh" <<'SH'
#!/bin/sh
MOCK_TEMPLATE_CREATE_HOOK= MOCK_IMAGE="$MOCK_BUILD_FIXTURE/republished.qcow2" \
  MOCK_IMPORTED_IMAGE="$MOCK_BUILD_FIXTURE/import-republished.qcow2" \
  MOCK_PVE_CALLS="$MOCK_BUILD_FIXTURE/republished.calls" \
  "$MOCK_REPO_ROOT/build-template.sh" --vmid 9062 --params "$MOCK_BUILD_FIXTURE/params.env" \
    --ssh-key-file "$MOCK_BUILD_FIXTURE/key.pub"
SH
WORKDIR="$WORK/image-race" MOCK_TEMPLATE_CREATE_HOOK="$WORK/build-republished.sh" \
  MOCK_BUILD_FIXTURE="$WORK" MOCK_REPO_ROOT="$ROOT" MOCK_PVE_CALLS="$WORK/race.calls" \
  MOCK_IMPORTED_IMAGE="$WORK/import-verified.qcow2" \
  "$ROOT/build-template.sh" --vmid 9061 --params "$WORK/params.env" --ssh-key-file "$WORK/key.pub"
cmp "$WORK/republished.qcow2" "$WORK/import-republished.qcow2" || fail "вторая сборка не импортировала новый образ"
cmp "$MOCK_IMAGE" "$WORK/import-verified.qcow2" || fail "другая сборка подменила проверенный образ до импорта"
republished_sha=$(sha512sum "$WORK/republished.qcow2" | cut -d' ' -f1)
cmp "$MOCK_IMAGE" "$WORK/image-race/$cache_name-$image_sha.qcow2" || fail "первая версия образа не сохранена в кеше"
cmp "$WORK/republished.qcow2" "$WORK/image-race/$cache_name-$republished_sha.qcow2" || fail "новая версия образа не сохранена в кеше"

deploy
grep -Eq -- '^qm set 153 .*--onboot 1' "$MOCK_PVE_CALLS" || fail "настроенный клон без --start не добавлен в автозапуск"
grep -Fq -- '--net0 virtio=02:00:00:00:00:53,bridge=vmbr4,firewall=1,mtu=1450,tag=20' "$MOCK_PVE_CALLS" \
  || fail "VLAN из файла должен сохранять остальные параметры интерфейса"
grep -Fq -- "- '$KEY'" "$snippet" || fail "SSH-ключ должен быть одним YAML-скаляром без комментария"
grep -Fq '"v5.1.2"' "$snippet" || fail "потеряна версия из --params"
grep -Fxq 'manage_resolv_conf: true' "$snippet" || fail "не включена настройка DNS Alpine"
grep -Fxq "    - '192.0.2.53'" "$snippet" || fail "потерян VM_NAMESERVER из --params"
grep -Fxq "    - 'office.example'" "$snippet" || fail "потерян первый SEARCH_DOMAIN"
grep -Fxq "    - 'home.arpa'" "$snippet" || fail "потерян второй SEARCH_DOMAIN"
extract /etc/mosdns/conf.d/forward-local.yaml > "$WORK/forward"
grep -Fq 'addr: 192.0.2.1' "$WORK/forward" || fail "потерян первый DNS из --params"
grep -Fq 'addr: tcp://192.0.2.2' "$WORK/forward" || fail "потерян второй DNS из --params"
grep -Fq 'addr: 192.0.2.1' <<< "$(extract /etc/mosdns/conf.d/forward-router.yaml)" \
  || fail "forward-router.yaml должен по умолчанию брать первый адрес LOCAL_DNS"
grep -Fq 'Split-Horizon' <<< "$(extract /etc/mosdns/hosts-override.txt)" || fail "нет hosts-override.txt в user-data"
grep -Fq 'arbitrary' <<< "$(extract /etc/mosdns/local-records.txt)" || fail "нет local-records.txt в user-data"
grep -Fxq '198.51.100.0/24' <<< "$(extract /etc/mosdns/ptr-nets.txt)" || fail "потеряна PTR-сеть из --params"
extract /etc/mosdns/conf.d/aaaa-policy.yaml | cmp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" - \
  || fail "потеряна политика AAAA из --params"
extract /usr/local/lib/mosdns/prepare-cache.py | cmp "$ROOT/vm/prepare-cache.py" - \
  || fail "в cloud-init нет скрипта подготовки DNS-кеша"
extract /usr/local/lib/mosdns/start-mosdns.py | cmp "$ROOT/vm/start-mosdns.py" - \
  || fail "в cloud-init нет помощника запуска"
extract /usr/local/sbin/mosdns-ctl | cmp "$ROOT/vm/mosdns-ctl.sh" - \
  || fail "в cloud-init нет mosdns-ctl для запуска OpenRC"
extract /etc/init.d/mosdns | cmp "$ROOT/vm/openrc-mosdns" - \
  || fail "в cloud-init нет актуальной службы OpenRC"
grep -Eq '^wb\.lan[[:space:]]' <<< "$(extract /etc/mosdns/hosts-home.txt)" || fail "не включена зона .lan из --params"

extract /etc/mosdns/update-lists.conf | cmp "$ROOT/mosdns/update-lists.security-only.conf" - \
  || fail "потерян FILTER_PROFILE из --params"
extract /etc/mosdns/lists/ads-domains.txt | grep -Fxq '# ADS_FILTER=off' || fail "нет маркера отключения рекламы"
printf 'custom.home.arpa 198.51.100.7' > "$WORK/custom-hosts"
deploy --mosdns-version v5.3.4 --block-aaaa no --local-dns 203.0.113.1 --hosts-file "$WORK/custom-hosts" \
  --bridge vmbr2 --vlan '' --nameserver 203.0.113.53 --ip 192.0.2.53 --filter-profile default
extract /etc/mosdns/update-lists.conf | cmp "$ROOT/mosdns/update-lists.conf" - || fail "флаг профиля не переопределил --params"
extract /etc/mosdns/lists/ads-domains.txt | cmp "$ROOT/mosdns/lists/ads-domains.txt" - || fail "утечка настроек security-only"
grep -Eq -- '--net0 virtio=02:00:00:00:00:53,firewall=1,mtu=1450,bridge=vmbr2$' "$MOCK_PVE_CALLS" \
  || fail "флаги моста и пустого VLAN не применены"
grep -Fq '"v5.3.4"' "$snippet" || fail "флаг версии не переопределил --params"
grep -Fxq "    - '203.0.113.53'" "$snippet" || fail "флаг --nameserver не переопределил --params"
grep -Fq 'addr: 203.0.113.1' <<< "$(extract /etc/mosdns/conf.d/forward-local.yaml)" || fail "потерян флаг --local-dns"
extract /etc/mosdns/conf.d/aaaa-policy.yaml | cmp "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" - \
  || fail "флаг --block-aaaa не переопределил --params"
host_entries=$(extract /etc/mosdns/hosts-home.txt)
grep -Fxq 'custom.home.arpa 198.51.100.7' <<< "$host_entries" || fail "потерян флаг --hosts-file"
if grep -Eq '^dns\.home\.arpa([[:space:]]|$)' <<< "$host_entries"; then
  fail "свой hosts-home.txt не должен загрязняться dns.home.arpa (она перенесена в hosts-node.txt)"
fi
node_entries=$(extract /etc/mosdns/generated/hosts-node.txt)
grep -Eq '^dns\.home\.arpa[[:space:]]+192\.0\.2\.53$' <<< "$node_entries" \
  || fail "в generated/hosts-node.txt нет dns.home.arpa"
grep -Eq '^mosdns\.home\.arpa[[:space:]]+192\.0\.2\.53$' <<< "$node_entries" \
  || fail "в generated/hosts-node.txt нет <VM_HOSTNAME>.home.arpa"

cat > "$WORK/router-params.env" <<'PARAMS'
LOCAL_DNS="192.0.2.1 192.0.2.2"
ROUTER_DNS="192.0.2.254"
PARAMS
"$ROOT/deploy-clone.sh" --params "$WORK/router-params.env" --vmid 153 --ssh-key-file "$WORK/key.pub"
grep -Fq 'addr: 192.0.2.254' <<< "$(extract /etc/mosdns/conf.d/forward-router.yaml)" \
  || fail "ROUTER_DNS не подставлен в forward-router.yaml"

printf '  full:DNS.HOME.ARPA. 192.0.2.99 2001:db8::53 # DNS\r\n' > "$WORK/custom-dns-hosts"
deploy --hosts-file "$WORK/custom-dns-hosts" --ip 192.0.2.53
host_entries=$(extract /etc/mosdns/hosts-home.txt)
[ "$host_entries" = 'dns.home.arpa 192.0.2.53 2001:db8::53 # DNS' ] \
  || fail "служебная запись должна получить новый IPv4 и сохранить дополнительные данные"

printf 'dns.home.arpa 10.10.10.XX # placeholder\nfull:DNS.Home.Arpa. 10.10.10.1 10.10.10.2 fd00::53 # dup\n' > "$WORK/placeholder-hosts"
deploy --hosts-file "$WORK/placeholder-hosts" --ip 192.0.2.53
host_entries=$(extract /etc/mosdns/hosts-home.txt)
[ "$host_entries" = 'dns.home.arpa 192.0.2.53 # placeholder' ] \
  || fail "плейсхолдер 10.10.10.XX и дубль dns.home.arpa не очищены: $host_entries"

printf 'full:DNS.Home.Arpa. 10.10.10.1 10.10.10.2 fd00::53 # dual\ndns.home.arpa 10.10.10.99\n' > "$WORK/multi-v4-hosts"
deploy --hosts-file "$WORK/multi-v4-hosts" --ip 192.0.2.53
host_entries=$(extract /etc/mosdns/hosts-home.txt)
[ "$host_entries" = 'dns.home.arpa 192.0.2.53 fd00::53 # dual' ] \
  || fail "старые IPv4 или дубль dns.home.arpa остались в hosts-home.txt: $host_entries"

cp "$snippet" "$WORK/expected.yaml"
if deploy --mosdns-version v4.0.0; then fail "принята версия вне ветки v5"; fi
cmp "$WORK/expected.yaml" "$snippet" || fail "ошибка затронула существующий сниппет"

: > "$MOCK_PVE_CALLS"
for inventory in remote remote_ct error invalid; do
  if MOCK_GUEST_INVENTORY="$inventory" MOCK_PVE_CALLS="$WORK/guest-$inventory.calls" \
    deploy > "$WORK/guest-$inventory.log" 2>&1; then
    fail "разрешено клонирование при проблеме реестра VMID: $inventory"
  fi
  [ ! -e "$WORK/guest-$inventory.calls" ] || fail "PVE вызван до подтверждения свободного VMID"
done
grep -Fq 'pve2' "$WORK/guest-remote.log" || fail "не указан узел занятого VMID"
if MOCK_GUEST_INVENTORY=remote_ct MOCK_GUEST_VMID=9053 MOCK_PVE_CALLS="$WORK/guest-build.calls" \
  WORKDIR="$WORK/guest-build-cache" "$ROOT/build-template.sh" --params "$WORK/params.env" \
  --ssh-key-file "$WORK/key.pub" > "$WORK/guest-build.log" 2>&1; then
  fail "сборка разрешена с VMID контейнера на другом узле"
fi
[ ! -e "$WORK/guest-build.calls" ] && [ ! -e "$WORK/guest-build-cache" ] \
  || fail "сборка начала работу до проверки VMID"

for storage in remote-only offline unreachable vm-state-only; do
  if MOCK_PVE_CALLS="$WORK/$storage.calls" deploy --target-storage "$storage" > "$WORK/$storage.log" 2>&1; then
    fail "клонирование началось с недоступным или неподходящим хранилищем '$storage'"
  fi
  grep -Fq -- "$storage" "$WORK/$storage.log" || fail "ошибка не указала хранилище '$storage'"
  if grep -Eq '^(qm clone|pvesm path) ' "$WORK/$storage.calls"; then
    fail "скрипт дошёл до подготовки сниппета или клонирования после ошибки хранилища"
  fi
done
MOCK_PVE_CALLS="$WORK/vm-volume-only.calls" deploy --vmid 156 --target-storage vm-volume-only
grep -Fxq 'qm clone 9053 156 --name mosdns --full 1 --storage vm-volume-only' "$WORK/vm-volume-only.calls" \
  || fail "скрипт не передал хранилище с типом vm-vol при клонировании"

if MOCK_SNIPPET_PATH_FAILURE=1 deploy > "$WORK/path-failure.log" 2>&1; then
  fail "развёртывание прошло без пути к сниппету"
fi
if grep -q '^qm clone ' "$MOCK_PVE_CALLS"; then
  fail "клон начали создавать до проверки пути к сниппету"
fi
cmp "$WORK/expected.yaml" "$snippet" || fail "сбой поиска хранилища изменил существующий сниппет"

if MOCK_CLONE_FAILURE=1 deploy > "$WORK/clone-failure.log" 2>&1; then
  fail "сбой qm clone остался незамеченным"
fi
cmp "$WORK/expected.yaml" "$snippet" || fail "сбой клонирования изменил существующий сниппет"
if compgen -G "$MOCK_PVE_SNIPPETS/.mosdns-stage.*" >/dev/null; then
  fail "после сбоя клонирования остался временный сниппет"
fi

printf 'snapshot.home.arpa 198.51.100.8\n' > "$WORK/snapshot-hosts"
MOCK_CLONE_HOSTS="$WORK/snapshot-hosts" deploy --hosts-file "$WORK/snapshot-hosts"
grep -Fxq 'snapshot.home.arpa 198.51.100.8' <<< "$(extract /etc/mosdns/hosts-home.txt)" \
  || fail "в клон попал изменившийся после подготовки список хостов"

: > "$MOCK_PVE_CALLS"
if MOCK_VM_START_FAILURE=1 deploy --start > "$WORK/start-failure.log" 2>&1; then
  fail "сбой qm start остался незамеченным"
fi
if grep -Eq -- '^qm set 153 .*--onboot 1' "$MOCK_PVE_CALLS"; then
  fail "клон попал в автозапуск до первого успешного старта"
fi
grep -Fxq 'qm set 153 --onboot 0' "$MOCK_PVE_CALLS" || fail "клон мог унаследовать автозапуск шаблона"

: > "$MOCK_PVE_CALLS"
deploy --start
awk '/^qm set 153 --onboot 0$/ { off = NR }
     /^qm start 153$/ { start = NR }
     /^qm set 153 --onboot 1$/ { on = NR }
     END { exit !(off && off < start && start < on) }' "$MOCK_PVE_CALLS" \
  || fail "неверный порядок отключения автозапуска, старта и включения автозапуска"

: > "$MOCK_PVE_CALLS"
deploy --start --defer-onboot
grep -Fxq 'qm start 153' "$MOCK_PVE_CALLS" || fail "клон с отложенным автозапуском не запущен"
if grep -Eq -- '^qm set 153 .*--onboot 1' "$MOCK_PVE_CALLS"; then
  fail "флаг --defer-onboot не оставил автозапуск выключенным"
fi

(
  export PVE_KIT_ROOT=$ROOT
  # shellcheck source=lib/host-common.sh
  source "$ROOT/lib/host-common.sh"
  for name in MCP_ACL ZABBIX_SERVER ZABBIX_SERVER_ACTIVE; do
    for invalid in '192.0.2.1/00' '::/000' '192.0.2.1/0.0.0.0' '192.0.2.1/32,'; do
      if (validate_zabbix_servers "$name" "$invalid") 2>/dev/null; then
        fail "$name: принят некорректный список $invalid"
      fi
    done
  done
  validate_zabbix_servers MCP_ACL '192.0.2.0/24,2001:db8::/64'
  if (validate_zabbix_servers MCP_ACL '192.0.2.1/32,  ,::1') 2>/dev/null; then
    fail "принят пустой элемент ACL с пробелами"
  fi
  if (validate_zabbix_servers MCP_ACL '192.0. 2.1/32') 2>/dev/null; then
    fail "принят пробел внутри IP"
  fi
  unset HOSTS_FILE WORKDIR
  PARAMS_FILE=$WORK/literal.env
  # shellcheck disable=SC2016  # Проверяется буквальная строка.
  literal='$(touch${IFS}params-executed)'
  printf '%s\r\n' 'WORKDIR="path with spaces" # comment' "HOSTS_FILE=$literal" > "$PARAMS_FILE"
  cd "$WORK"
  load_params
  for invalid in '127.0.0.1:65536' '127.0.0.1' '127.0.0.1:' ':0' '::1:8765' 'unix://'; do
    if (INSTALL_MCP=yes MCP_LISTEN="$invalid" validate_params) 2>/dev/null; then
      fail "принят некорректный MCP_LISTEN=$invalid"
    fi
  done
  for valid in 'unix:///run/mcp.sock' '/run/mcp.sock' '[::1]:65535' ':8765' 'localhost:1'; do
    (INSTALL_MCP=yes MCP_LISTEN="$valid" validate_params) || fail "отклонён MCP_LISTEN=$valid"
  done
  (
    MCP_ACL=$' 192.0.2.1/32 ,\t2001:db8::/64 '
    validate_params
    [ "$MCP_ACL" = '192.0.2.1/32,2001:db8::/64' ] || fail "не нормализованы разделители MCP_ACL"
  )
  (
    INSTALL_ZABBIX_AGENT=yes
    ZABBIX_SERVER=192.0.2.0/24
    for active in '' '192.0.2.3,2001:db8::/64'; do
      if (ZABBIX_SERVER_ACTIVE=$active; validate_params) 2>"$WORK/active.err"; then
        fail "в ServerActive прошла подсеть"
      fi
      grep -Fq ZABBIX_SERVER_ACTIVE "$WORK/active.err" || fail "нет подсказки для ServerActive"
    done
    ZABBIX_SERVER_ACTIVE=192.0.2.3:10051
    validate_params
  )
  [ "$WORKDIR" = 'path with spaces' ] || fail "не прочитано значение в кавычках"
  [ "$HOSTS_FILE" = "$literal" ] || fail "параметр должен быть литеральным"
  [ ! -e params-executed ] || fail "выполнена команда из файла параметров"
)
if WORKDIR=$WORK "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/missing.env" --vmid 153; then
  fail "отсутствующий --params принят"
fi

# Пустой SEARCH_DOMAIN, CRLF HOSTS_FILE и проверка YAML
printf 'wb.home.arpa 10.10.10.2\r\n' > "$WORK/crlf-hosts"
cat > "$WORK/empty-search.env" <<'PARAMS'
SEARCH_DOMAIN=""
HOSTS_FILE=""
PARAMS
SEARCH_DOMAIN="" HOSTS_FILE="$WORK/crlf-hosts" "$ROOT/build-template.sh" --dry-run --params "$WORK/empty-search.env" --ssh-key-file "$WORK/key.pub" > "$WORK/tpl-empty-sd"
if grep -Fq -- '--searchdomain' "$WORK/tpl-empty-sd"; then
  fail "пустой SEARCH_DOMAIN не должен передавать --searchdomain в build-template"
fi
SEARCH_DOMAIN="" HOSTS_FILE="$WORK/crlf-hosts" "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/empty-search.env" --vmid 154 --ssh-key-file "$WORK/key.pub" > "$WORK/clone-empty-sd"
grep -Fq -- '--delete searchdomain' "$WORK/clone-empty-sd" || fail "пустой SEARCH_DOMAIN должен передавать --delete searchdomain в deploy-clone"
if PTR_NETS="999.0.0.1/24" "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/empty-search.env" --vmid 154 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "принят некорректный PTR_NETS"
fi
if VM_IP="010.0.0.1" "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/empty-search.env" --vmid 154 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "принят IPv4 с ведущим нулём"
fi
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
  python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$snippet"
fi

# INSTALL_MCP=yes: пакет openssl, установщик и служба mosdns-mcp, проверка запрещённого MCP_ACL
cat > "$WORK/mcp-params.env" <<'PARAMS'
INSTALL_MCP=yes
MCP_VERSION=v0.2.0
MCP_LISTEN=10.10.10.53:8765
MCP_ACL=10.10.10.0/24
PARAMS
"$ROOT/deploy-clone.sh" --params "$WORK/mcp-params.env" --vmid 155 --ssh-key-file "$WORK/key.pub"
mcp_snippet=$MOCK_PVE_SNIPPETS/mosdns-user-data-155.yaml
grep -Fq -- '  - openssl' "$mcp_snippet" || fail "INSTALL_MCP=yes должен добавлять openssl"
grep -Fq -- 'path: /usr/local/sbin/mosdns-mcp-install' "$mcp_snippet" || fail "нет mosdns-mcp-install в user-data"
grep -Fq -- 'path: /etc/init.d/mosdns-mcp' "$mcp_snippet" || fail "нет OpenRC-службы mosdns-mcp в user-data"
grep -Fq -- "[ /usr/local/sbin/mosdns-mcp-install, --version, 'v0.2.0', --listen, '10.10.10.53:8765', --acl, '10.10.10.0/24' ]" "$mcp_snippet" \
  || fail "не сгенерирован runcmd для mosdns-mcp-install"
if MCP_ACL=0.0.0.0/0 "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/mcp-params.env" --vmid 155 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "принят открытый MCP_ACL 0.0.0.0/0"
fi
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
  python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$mcp_snippet"
fi

# W3-3: aarch64 шаблон, профиль PVE Firewall и deploy-lxc.sh --dry-run
cat > "$WORK/fw-params.env" <<'PARAMS'
ALPINE_ARCH=aarch64
PVE_FIREWALL=yes
PVE_FIREWALL_DNS_CIDRS="10.10.10.0/24 192.168.10.0/24"
PVE_FIREWALL_ADMIN_CIDRS="10.10.10.10/32"
INSTALL_ZABBIX_AGENT=yes
ZABBIX_SERVER=10.10.10.250
INSTALL_MCP=yes
MCP_LISTEN=10.10.10.53:8765
MCP_ACL=10.10.10.15/32
PARAMS
: > "$MOCK_PVE_CALLS"
"$ROOT/build-template.sh" --dry-run --params "$WORK/fw-params.env" --vmid 9054 --ssh-key-file "$WORK/key.pub" > "$WORK/tpl-arm64.log" 2>&1
grep -Fq 'firewall=1' "$WORK/tpl-arm64.log" || fail "PVE_FIREWALL=yes не выставил firewall=1 в build-template"
grep -Fq 'aarch64' "$WORK/tpl-arm64.log" || fail "ALPINE_ARCH=aarch64 не попал в план build-template"
grep -Fq -- '--arch aarch64' "$WORK/tpl-arm64.log" || fail "для aarch64 не передан --arch aarch64"
grep -Fq -- '--bios ovmf' "$WORK/tpl-arm64.log" || fail "для aarch64 не передан --bios ovmf"
grep -Fq -- '--efidisk0' "$WORK/tpl-arm64.log" || fail "для aarch64 не передан --efidisk0"
grep -Fq -- '--scsi1' "$WORK/tpl-arm64.log" || fail "для aarch64 cloud-init должен подключаться к --scsi1"
if grep -Fq -- '--ide2' "$WORK/tpl-arm64.log"; then
  fail "для aarch64 не должен использоваться --ide2"
fi

fw_dir=$WORK/pve-fw
PVE_FIREWALL_DIR="$fw_dir" "$ROOT/deploy-clone.sh" --params "$WORK/fw-params.env" --vmid 156 --ssh-key-file "$WORK/key.pub" > "$WORK/clone-fw.log" 2>&1
fw_file="$fw_dir/156.fw"
[ -f "$fw_file" ] || fail "deploy-clone с PVE_FIREWALL=yes не создал $fw_file"
grep -Fxq 'policy_in: DROP' "$fw_file" || fail "в $fw_file отсутствует policy_in: DROP"
grep -Fxq 'ipfilter: 1' "$fw_file" || fail "в $fw_file отсутствует ipfilter: 1"
grep -Fxq '[IPSET ipfilter-net0]' "$fw_file" || fail "в $fw_file отсутствует [IPSET ipfilter-net0]"
grep -Fxq '10.10.10.53' "$fw_file" || fail "в $fw_file отсутствует VM_IP в IPSET ipfilter-net0"
grep -Fq -- '-dport 53 -source 10.10.10.0/24' "$fw_file" || fail "нет правила DNS в $fw_file"
grep -Fq -- '-dport 22 -source 10.10.10.10/32' "$fw_file" || fail "нет правила SSH в $fw_file"
grep -Fq -- '-dport 10050 -source 10.10.10.250' "$fw_file" || fail "нет правила Zabbix в $fw_file"
grep -Fq -- '-dport 8765 -source 10.10.10.15/32' "$fw_file" || fail "нет правила MCP в $fw_file"
if grep -Fq -- '9099' "$fw_file"; then
  fail "порт API 9099 не должен открываться в $fw_file"
fi
if PVE_FIREWALL=yes PVE_FIREWALL_DNS_CIDRS="0.0.0.0/0" "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/fw-params.env" --vmid 156 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "PVE_FIREWALL принял небезопасный CIDR 0.0.0.0/0"
fi
if PVE_FIREWALL=yes PVE_FIREWALL_DNS_CIDRS="10.0.0.0/0" "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/fw-params.env" --vmid 156 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "PVE_FIREWALL принял небезопасный CIDR 10.0.0.0/0"
fi
if MCP_LISTEN="0.0.0.0:09099" "$ROOT/deploy-clone.sh" --dry-run --params "$WORK/fw-params.env" --vmid 156 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "PVE_FIREWALL пропустил MCP_LISTEN=0.0.0.0:09099 (порт API 9099 с ведущим нулём)"
fi
for local_listen in '/run/mcp.sock' 'unix:///run/mcp.sock' 'unix:///run/mcp:8765' \
  '127.0.0.2:8765' 'LOCALHOST:8765' '[::1]:8765'; do
  local_rules=$(
    PVE_FIREWALL_DNS_CIDRS="192.0.2.0/24" PVE_FIREWALL_ADMIN_CIDRS="192.0.2.3/32" \
      INSTALL_MCP=yes MCP_LISTEN="$local_listen" MCP_ACL="192.0.2.5/32" VM_IP="" \
      bash -c 'source "$1/lib/pve-firewall.sh"; render_pve_firewall_rules' _ "$ROOT"
  ) || fail "PVE Firewall отклонил локальный слушатель $local_listen"
  [[ $local_rules != *'-dport 8765 '* ]] || fail "лишнее правило TCP для $local_listen"
done
fw_wild_out=$(
  PVE_FIREWALL_DNS_CIDRS="10.10.10.0/24" PVE_FIREWALL_ADMIN_CIDRS="10.10.10.10/32" \
    INSTALL_MCP=yes MCP_LISTEN=":8765" MCP_ACL="10.10.10.15/32" VM_IP="" \
    bash -c 'source "$1/lib/pve-firewall.sh"; render_pve_firewall_rules' _ "$ROOT"
)
printf '%s\n' "$fw_wild_out" | grep -Fq -- '-dport 8765 -source 10.10.10.15/32' || fail "MCP_LISTEN=:8765 должен считаться внешним портом в PVE Firewall"
printf '%s\n' "$fw_wild_out" | grep -Fxq 'ipfilter: 0' || fail "при пустом VM_IP ожидается ipfilter: 0"
PVE_FIREWALL_DIR="$fw_dir" "$ROOT/deploy-lxc.sh" --dry-run --params "$WORK/fw-params.env" --ctid 157 --ssh-key-file "$WORK/key.pub" > "$WORK/lxc-dry.log" 2>&1
grep -Fq '[dry-run] write' "$WORK/lxc-dry.log" || fail "deploy-lxc --dry-run не показал план firewall"
if "$ROOT/deploy-lxc.sh" --dry-run --params "$WORK/fw-params.env" --ctid 157 --parent-nic nic0 --ssh-key-file "$WORK/key.pub" 2>/dev/null; then
  fail "deploy-lxc разрешил несовместимую пару PVE_FIREWALL=yes + --parent-nic"
fi
# Проверка round-trip write_env_kv из deploy-lxc.sh через load_params_file
roundtrip_out=$(
  bash -c '
    set -e
    eval "$(sed -n "/^write_env_kv()/,/^}/p" "$1/deploy-lxc.sh")"
    source "$1/lib/host-common.sh"
    tmp_env=$2/lxc-roundtrip.env
    LOCAL_DNS="192.0.2.1 192.0.2.2"
    ROUTER_DNS=""
    FILTER_PROFILE=security-only
    eval "$(sed -n -E "/^  write_env_kv (LOCAL_DNS|ROUTER_DNS|FILTER_PROFILE) /p" "$1/deploy-lxc.sh")" > "$tmp_env"
    unset LOCAL_DNS ROUTER_DNS FILTER_PROFILE
    PARAMS_FILE="$tmp_env" load_params
    printf "LOCAL=%s|ROUTER=%s|PROFILE=%s\n" "$LOCAL_DNS" "$ROUTER_DNS" "$FILTER_PROFILE"
  ' _ "$ROOT" "$WORK"
)
[ "$roundtrip_out" = "LOCAL=192.0.2.1 192.0.2.2|ROUTER=|PROFILE=security-only" ] || fail "сломан round-trip write_env_kv -> load_params: $roundtrip_out"
printf 'Проверка cloud-init пройдена.\n'
