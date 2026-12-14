#!/bin/bash
# Офлайн-тест скриптов installer/remote/*.sh без Proxmox VE.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export PERL5LIB="$ROOT/tests/fixtures${PERL5LIB:+:$PERL5LIB}"
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/python-bin"
tests_use_trial_port

fail() { printf '%s\n' "$*" >&2; exit 1; }

# --- dns-check.sh: BusyBox nslookup, BIND nslookup, dig, валидация ------------
# Ограниченный PATH с базовыми POSIX-утилитами (без системного dig/nslookup).
base_bin=$WORK/base-bin
mkdir -p "$base_bin"
for cmd in awk cat grep sed head; do
  if p=$(type -P "$cmd" 2>/dev/null) && [ -n "$p" ]; then
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$p" > "$base_bin/$cmd"
    chmod +x "$base_bin/$cmd"
  fi
done

# BusyBox ash может выбирать встроенный nslookup даже при наличии подстановки в PATH.
# Для проверки текстовых форматов запускаем скрипт через уже доступный Bash в режиме POSIX.
fixture_dns() {
  local fixture_bin=$1
  shift
  PATH="$fixture_bin:$base_bin" "$BASH" --posix "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 wb.home.arpa "$@"
}

bb_bin=$WORK/bb-bin
mkdir -p "$bb_bin"
cat > "$bb_bin/nslookup" <<'SH'
#!/bin/sh
cat <<'OUT'
Server:		10.10.10.53
Address:	10.10.10.53:53

Name:	wb.home.arpa
Address: 10.10.10.2
OUT
SH
chmod +x "$bb_bin/nslookup"

out=$(fixture_dns "$bb_bin")
printf '%s\n' "$out" | grep -Fxq 'tool=nslookup' || fail "BusyBox nslookup: нет tool=nslookup"
printf '%s\n' "$out" | grep -Fxq 'status=NOERROR' || fail "BusyBox nslookup: нет status=NOERROR"
printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "BusyBox nslookup: потерян первый A-ответ"

bind_bin=$WORK/bind-bin
mkdir -p "$bind_bin"
cat > "$bind_bin/nslookup" <<'SH'
#!/bin/sh
cat <<'OUT'
Server:		10.10.10.53
Address:	10.10.10.53#53

Non-authoritative answer:
Name:	wb.home.arpa
Address: 10.10.10.2
OUT
SH
chmod +x "$bind_bin/nslookup"

out=$(fixture_dns "$bind_bin")
printf '%s\n' "$out" | grep -Fxq 'status=NOERROR' || fail "BIND nslookup: нет status=NOERROR"
printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "BIND nslookup: нет answer"

refused_bin=$WORK/refused-bin
mkdir -p "$refused_bin"
cat > "$refused_bin/nslookup" <<'SH'
#!/bin/sh
printf '** server can'\''t find wb.home.arpa: REFUSED\n'
SH
chmod +x "$refused_bin/nslookup"

out=$(fixture_dns "$refused_bin")
printf '%s\n' "$out" | grep -Fxq 'status=REFUSED' || fail "nslookup REFUSED не распознан"

dig_bin=$WORK/dig-bin
mkdir -p "$dig_bin"
cat > "$dig_bin/dig" <<'SH'
#!/bin/sh
if [ -n "${MOCK_DNS_ARGS:-}" ]; then printf '%s\n' "$*" > "$MOCK_DNS_ARGS"; fi
case " $* " in
  *' +tcp '*)
    if [ "${MOCK_DNS_TCP_FAIL:-0}" = 1 ]; then
      printf ';; no servers could be reached\n'
      exit 9
    fi
    ;;
esac
if [ "${MOCK_DNS_TRUNCATED:-0}" = 1 ]; then printf ';; flags: qr tc rd ra; QUERY: 1, ANSWER: 1\n'; fi
cat <<'OUT'
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1
;; ANSWER SECTION:
wb.home.arpa.		300	IN	A	10.10.10.2
;; Query time: 1 msec
OUT
SH
chmod +x "$dig_bin/dig"

out=$(fixture_dns "$dig_bin")
printf '%s\n' "$out" | grep -Fxq 'tool=dig' || fail "dig: нет tool=dig"
printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "dig: нет answer"

out=$(MOCK_DNS_TCP_FAIL=1 fixture_dns "$dig_bin" tcp)
printf '%s\n' "$out" | grep -Fxq 'status=TIMEOUT' || fail "проверка TCP приняла успешный ответ UDP"
printf '%s\n' "$out" | grep -Fxq 'transport=tcp' || fail "не указан транспорт TCP"
out=$(MOCK_DNS_ARGS="$WORK/dig-args" MOCK_DNS_TRUNCATED=1 fixture_dns "$dig_bin" udp)
printf '%s\n' "$out" | grep -Fxq 'status=TRUNCATED' || fail "принят усечённый UDP-ответ"
grep -Fq -- '+notcp +ignore' "$WORK/dig-args" || fail "dig может автоматически переключиться на TCP"
for protocol in udp tcp; do
  status=0
  out=$(fixture_dns "$bb_bin" "$protocol") || status=$?
  [ "$status" -eq 3 ] || fail "nslookup подменил явную проверку $protocol"
  printf '%s\n' "$out" | grep -Fxq 'tool=none' || fail "не указан отсутствующий dig для $protocol"
done

for bad_ip in "1.2.3.4." "010.0.0.1" "10.0.0.256" "10..0.1" "*.*.*.*"; do
  if sh "$ROOT/installer/remote/dns-check.sh" "$bad_ip" wb.home.arpa >/dev/null 2>&1; then
    fail "dns-check принял плохой IP: $bad_ip"
  fi
done
if sh "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 -type=ANY >/dev/null 2>&1; then
  fail "dns-check принял qname с ведущим дефисом"
fi

# --- decode-user-data.sh: обычные, пустые файлы и отказ от path traversal -----
b64_ok=$(printf 'hello\n' | base64 | tr -d '\r\n')
cat > "$WORK/ok.yaml" <<YAML
#cloud-config
write_files:
  - path: /etc/mosdns/test.txt
    permissions: '0644'
    encoding: b64
    content: '$b64_ok'
  - path: /etc/mosdns/empty.txt
    permissions: '0644'
    encoding: b64
    content: ''
YAML

bash "$ROOT/installer/remote/decode-user-data.sh" "$WORK/ok.yaml" "$WORK/root" "$WORK/manifest"
[ "$(cat "$WORK/root/etc/mosdns/test.txt")" = "hello" ] || fail "decode-user-data: неверное содержимое"
[ -f "$WORK/root/etc/mosdns/empty.txt" ] && [ ! -s "$WORK/root/etc/mosdns/empty.txt" ] || fail "decode-user-data: не создан пустой файл"

cat > "$WORK/bad-traversal.yaml" <<YAML
#cloud-config
write_files:
  - path: /etc/../evil.txt
    permissions: '0644'
    encoding: b64
    content: '$b64_ok'
YAML
if bash "$ROOT/installer/remote/decode-user-data.sh" "$WORK/bad-traversal.yaml" "$WORK/root2" "$WORK/manifest2" 2>/dev/null; then
  fail "decode-user-data принял path traversal"
fi

# --- prepare-kit.sh: отказ от path traversal ----------------------------------
if bash "$ROOT/installer/remote/prepare-kit.sh" "/root/mosdns-pve-install-0/../../tmp/pwn" "/tmp/mosdns-pve-upload-20261205120000" 2>/dev/null; then
  fail "prepare-kit принял path traversal в final"
fi
if bash "$ROOT/installer/remote/prepare-kit.sh" "/root/mosdns-pve-install-20261205120000" "/tmp/mosdns-pve-upload-0/../../etc" 2>/dev/null; then
  fail "prepare-kit принял path traversal в upload"
fi

# Подставные команды имитируют занятый каталог назначения. Настоящий /root не меняется.
(
  upload=$(mktemp -d /tmp/mosdns-pve-upload.XXXXXXXXXX)
  trap 'rm -rf -- "$upload"' EXIT
  prepare_bin=$WORK/prepare-bin
  mkdir -p "$prepare_bin"
  export MKDIR_MARKER="$WORK/prepare-mkdir" RM_MARKER="$WORK/prepare-rm"
  cat > "$prepare_bin/mkdir" <<'SH'
#!/bin/sh
printf '%s\n' "$*" > "$MKDIR_MARKER"
exit 1
SH
  cat > "$prepare_bin/rm" <<'SH'
#!/bin/sh
: > "$RM_MARKER"
exit 1
SH
  chmod +x "$prepare_bin/"*
  for final in /root/mosdns-pve-install-20261205120000 /root/mosdns-pve-install-20261205120000-12345678123456781234567812345678; do
    if PATH="$prepare_bin:$PATH" bash "$ROOT/installer/remote/prepare-kit.sh" "$final" "$upload" 2>/dev/null; then
      fail "prepare-kit использовал уже занятый каталог"
    fi
    [ ! -e "$RM_MARKER" ] || fail "prepare-kit пытался удалить занятый каталог"
    grep -Fq -- "$final" "$MKDIR_MARKER" || fail "prepare-kit не дошёл до создания каталога $final"
  done
)

# --- lxc-deploy.sh: тип хранилища для корневого тома ---------------------------
lxc_kit=$WORK/lxc-kit
mkdir -p "$lxc_kit/lib" "$lxc_kit/remote"
cp "$ROOT/lib/pve-storage.sh" "$ROOT/lib/pve-guest.sh" "$ROOT/lib/pve-firewall.sh" "$lxc_kit/lib/"
touch "$lxc_kit/vm-admin.pub"
cat > "$lxc_kit/lib/render-user-data.sh" <<'SH'
#!/bin/bash
[ "$lxc_capture_create" -ne 0 ] || exit 42
[ "$3" = --out ] || exit 2
printf '#cloud-config\n' > "$4"
SH
cat > "$lxc_kit/remote/decode-user-data.sh" <<'SH'
#!/bin/bash
set -e
mkdir -p "$2/etc/mosdns"
printf 'api: {}\n' > "$2/etc/mosdns/config.yaml"
printf '0644 /etc/mosdns/config.yaml\n' > "$3"
if [ "${MOCK_LXC_ZABBIX:-0}" = 1 ]; then
  mkdir -p "$2/usr/local/sbin"
  printf '#!/bin/sh\nexit 0\n' > "$2/usr/local/sbin/mosdns-zabbix-install"
  printf '0755 /usr/local/sbin/mosdns-zabbix-install\n' >> "$3"
fi
SH
chmod +x "$lxc_kit/lib/render-user-data.sh" "$lxc_kit/remote/decode-user-data.sh"

# Удалённый Bash вызывает функции даже после добавления системных каталогов в PATH.
# shellcheck disable=SC2329
lxc_storage_plan() (
  export lxc_kit lxc_capture_create="${2:-0}"
  export lxc_network_case="${3:-veth}"
  export lxc_template_case="${4:-cached}" lxc_alpine_template=alpine-3.25-default_20261201_amd64.tar.xz
  if [ "$lxc_template_case" = catalog-fallback ]; then
    lxc_alpine_template=alpine-3.25.1-default_20261203_amd64.tar.zst
  fi
  export lxc_template_calls="$lxc_kit/template-$lxc_template_case.calls"
  : > "$lxc_template_calls"
  export lxc_events="$lxc_kit/events-$lxc_network_case"
  lxc_script=$ROOT/installer/remote/lxc-deploy.sh
  if [ "$lxc_capture_create" = 2 ]; then
    # Сохраняем сценарий развёртывания, подменяем только пути к PVE и sysfs.
    lxc_script=$lxc_kit/lxc-deploy.sh
    # shellcheck disable=SC2016  # Путь раскрывает временная копия сценария.
    sed -e 's|conf="/etc/pve/lxc/|conf="$lxc_kit/pve/lxc/|' \
      -e 's|/sys/class/net/|$lxc_kit/sys/class/net/|g' \
      "$ROOT/installer/remote/lxc-deploy.sh" > "$lxc_script"
    : > "$lxc_events"
  fi
  PARENT_NIC=
  if [ "$lxc_network_case" != veth ]; then
    PARENT_NIC=lan0
  fi
  export PARENT_NIC MOCK_LXC_ZABBIX="${MOCK_LXC_ZABBIX:-0}"
  pct() {
    if [ "$1" = create ]; then printf 'create %s\n' "$3" >> "$lxc_template_calls"; fi
    if [ "$1" = create ] && [ "$lxc_capture_create" = 1 ]; then
      printf '%s\n' "$@" > "$lxc_kit/pct-create"
      printf 'mock PVE: CTID was taken after the preflight\n' >&2
      return 43
    fi
    if [ "$lxc_capture_create" = 2 ]; then
      case "$1" in
        create)
          printf '%s\n' "$@" > "$lxc_kit/pct-create"
          mkdir -p "$lxc_kit/pve/lxc"
          printf 'onboot: 0\n' > "$lxc_kit/pve/lxc/$2.conf"
          return 0 ;;
        start|push) return 0 ;;
        exec)
          case "$*" in
            *' touch /etc/network/.pve-ignore.interfaces') printf 'persist interfaces\n' >> "$lxc_events" ;;
            *' rc-update add networking boot')
              printf 'register network boot\n' >> "$lxc_events"
              [ "$lxc_network_case" != boot-failure ] || return 49 ;;
            *' ifup eth0') printf 'start interface\n' >> "$lxc_events" ;;
            *' ip -4 addr show dev eth0') printf 'inet 192.0.2.53/24\n' ;;
            *' /usr/local/sbin/mosdns-firstboot v5.3.4') printf 'firstboot\n' >> "$lxc_events" ;;
            *' -- /usr/local/sbin/mosdns-zabbix-install') printf 'zabbix\n' >> "$lxc_events" ;;
          esac
          return 0 ;;
      esac
    fi
    printf '%s\n' "$*" >> "$lxc_kit/pct-unexpected"
    return 99
  }
  qm() { return 1; }
  pveam() {
    case "$*" in
      update)
        if [ "$lxc_template_case" = catalog-fallback ]; then
          printf 'update failed - see /var/log/pveam.log for details\n' >&2
        fi ;;
      'available --section system')
        [ "$lxc_template_case" != catalog-fallback ] || return 39
        printf 'system %s\n' "$lxc_alpine_template" ;;
      available)
        [ "$lxc_template_case" = catalog-fallback ] || return 99
        printf '%s\n' \
          'system alpine-3.9-default_20200101_amd64.tar.xz amd64' \
          "system $lxc_alpine_template amd64" \
          'system alpine-99.9-default_20261201_arm64.tar.xz arm64' \
          'system copy-alpine-99.9-default_20261201_amd64.tar.xz amd64' \
          'system alpine-99.9-default_20261201_amd64.tar.zst.partial amd64' \
          'system alpine-99.9-default_20261201_amd64.tar.xz copy.tar.xz amd64' \
          'system alpine-99.9-default_20261201_amd64.tar.xz arm64' \
          'turnkeylinux alpine-99.9-default_20261201_amd64.tar.xz amd64' ;;
      'list local')
        printf 'NAME SIZE\n'
        case "$lxc_template_case" in
          lookalike) printf 'local:vztmpl/copy-%s 3.00MB\n' "$lxc_alpine_template" ;;
          spaced) printf 'local:vztmpl/%s copy.tar.xz 3.00MB\n' "$lxc_alpine_template" ;;
          *) printf 'local:vztmpl/%-60s 3.00MB\n' "$lxc_alpine_template" ;;
        esac
        case "$lxc_template_case" in
          cached-large) awk 'BEGIN { for (i=0; i<5000; i++) printf "local:vztmpl/archive-%d.tar.xz 3.00MB\n", i }' ;;
          list-error) printf 'mock PVE: storage went offline\n' >&2; return 41 ;;
        esac ;;
      "download local $lxc_alpine_template"|download\ local\ alpine-*) printf 'download %s\n' "$3" >> "$lxc_template_calls" ;;
      *) return 99 ;;
    esac
  }
  ip() {
    if [ "$lxc_network_case" != veth ]; then
      case "$*" in
        'link add mv'*' link lan0 type macvlan mode bridge'|'link del mv'*) return 0 ;;
      esac
    fi
    printf '%s\n' "$*" >> "$lxc_kit/ip-unexpected"
    return 99
  }
  pvesm() {
    printf 'mock PVE: unrelated storage did not respond\n' >&2
    return 37
  }
  export -f pct qm pveam ip pvesm
  KIT_DIR="$lxc_kit" CTID=153 STORAGE="$1" VZTMPL_STORAGE=local BRIDGE=vmbr0 \
    VM_IP=192.0.2.53 VM_CIDR=24 GATEWAY=192.0.2.1 VM_HOSTNAME=mosdns \
    VM_NAMESERVER=192.0.2.1 SEARCH_DOMAIN="${MOCK_SEARCH_DOMAIN-home.arpa}" SSH_PUBKEY_FILE="$lxc_kit/vm-admin.pub" \
    MOSDNS_VERSION=v5.3.4 CORES=1 MEMORY=512 DISK_GB=2 \
    ALPINE_ARCH="${MOCK_ALPINE_ARCH-}" PVE_FIREWALL="${MOCK_PVE_FIREWALL-no}" \
    PVE_FIREWALL_DIR="${MOCK_PVE_FIREWALL_DIR-}" PVE_FIREWALL_DNS_CIDRS="${MOCK_PVE_FW_DNS-}" \
    bash "$lxc_script"
)

lxc_status=0
lxc_out=$(MOCK_GUEST_INVENTORY=remote lxc_storage_plan ct-only 1 veth occupied 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 1 ] || fail "lxc-deploy пропустил занятый на другом узле CTID: $lxc_out"
printf '%s\n' "$lxc_out" | grep -Fq 'pve2' || fail "lxc-deploy не указал узел занятого CTID"
[ ! -s "$lxc_kit/template-occupied.calls" ] || fail "для занятого CTID началось создание контейнера или скачивание"
lxc_status=0
lxc_out=$(MOCK_GUEST_INVENTORY=error lxc_storage_plan ct-only 1 veth unknown-ctid 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 1 ] || fail "lxc-deploy продолжил с недоступным реестром гостей: $lxc_out"
[ ! -s "$lxc_kit/template-unknown-ctid.calls" ] || fail "при недоступном pmxcfs началось создание контейнера или скачивание"

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 42 ] || fail "lxc-deploy отверг хранилище с типом rootdir: $lxc_out"
lxc_status=0
lxc_out=$(lxc_storage_plan ct-volume-only 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 42 ] || fail "lxc-deploy отверг хранилище с типом ct-vol: $lxc_out"
lxc_status=0
lxc_out=$(lxc_storage_plan vm-only 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 1 ] || fail "lxc-deploy не отклонил хранилище только для дисков VM: $lxc_out"
printf '%s\n' "$lxc_out" | grep -Fq 'rootdir' || fail "lxc-deploy не сообщил, что хранилищу нужен тип rootdir"
[ ! -e "$lxc_kit/ip-unexpected" ] || fail "lxc-deploy тронул пробный интерфейс, который не создавал"
[ ! -e "$lxc_kit/pct-unexpected" ] || fail "lxc-deploy обратился внутрь контейнера, который не запускал"

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 1 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 43 ] || fail "lxc-deploy не дошёл до pct create: $lxc_out"
grep -Fxq 'create local:vztmpl/alpine-3.25-default_20261201_amd64.tar.xz' "$lxc_kit/template-cached.calls" \
  || fail "точный том из кэша не передан в pct create"
if grep -q '^download ' "$lxc_kit/template-cached.calls"; then fail "точный шаблон скачан повторно"; fi

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 1 veth lookalike 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 43 ] || fail "lxc-deploy не дошёл до pct create при похожем архиве: $lxc_out"
printf 'download %s\ncreate local:vztmpl/%s\n' alpine-3.25-default_20261201_amd64.tar.xz \
  alpine-3.25-default_20261201_amd64.tar.xz \
  | cmp - "$lxc_kit/template-lookalike.calls" || fail "похожее имя принято за выбранный том"

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 1 veth spaced 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 43 ] || fail "lxc-deploy не дошёл до pct create при имени с пробелом: $lxc_out"
cmp "$lxc_kit/template-lookalike.calls" "$lxc_kit/template-spaced.calls" \
  || fail "часть имени до пробела принята за выбранный том"

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 1 veth cached-large 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 43 ] || fail "lxc-deploy не дошёл до pct create с большим кэшем: $lxc_out"
cmp "$lxc_kit/template-cached.calls" "$lxc_kit/template-cached-large.calls" \
  || fail "точное совпадение потерялось в большом списке шаблонов"

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 1 veth list-error 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 1 ] || fail "ошибка списка хранилища не остановила lxc-deploy: $lxc_out"
printf '%s\n' "$lxc_out" | grep -Fq "не удалось прочитать список шаблонов в 'local'" \
  || fail "не объяснена ошибка чтения списка хранилища"
[ ! -s "$lxc_kit/template-list-error.calls" ] || fail "после ошибки списка вызваны команды скачивания или создания"

lxc_status=0
lxc_out=$(lxc_storage_plan ct-only 1 veth catalog-fallback 2>&1) || lxc_status=$?
[ "$lxc_status" -eq 43 ] || fail "lxc-deploy не выбрал шаблон из полного каталога: $lxc_out"
printf '%s\n' "$lxc_out" | grep -Fq 'update failed - see /var/log/pveam.log' \
  || fail "диагностика pveam потеряна при нулевом коде"
printf 'create local:vztmpl/alpine-3.25.1-default_20261203_amd64.tar.zst\n' \
  | cmp - "$lxc_kit/template-catalog-fallback.calls" || fail "не выбран последний шаблон Alpine из раздела system"

lxc_onboot=$(awk 'prev == "--onboot" { print; exit } { prev=$0 }' "$lxc_kit/pct-create")
[ "$lxc_onboot" = 0 ] || fail "lxc-deploy включил автозапуск до готовности контейнера"
lxc_out=$(lxc_storage_plan ct-only 2 2>&1) || fail "не прошла симуляция развёртывания LXC: $lxc_out"
grep -Fxq 'firstboot' "$lxc_kit/events-veth" || fail "симуляция не дошла до первичной настройки"
grep -Fxq 'onboot: 0' "$lxc_kit/pve/lxc/153.conf" || fail "автозапуск LXC включён до проверок установщика"

mkdir -p "$lxc_kit/sys/class/net/lan0"
printf '1\n' > "$lxc_kit/sys/class/net/lan0/type"
lxc_out=$(lxc_storage_plan ct-only 2 macvlan 2>&1) || fail "не прошла симуляция macvlan: $lxc_out"
printf '%s\n' "$lxc_out" | grep -Fx 'result_net=macvlan' >/dev/null || fail "установщик не выбрал macvlan"
printf 'persist interfaces\nregister network boot\nstart interface\nfirstboot\n' \
  | cmp - "$lxc_kit/events-macvlan" || fail "нарушен порядок настройки macvlan"

lxc_out=$(MOCK_SEARCH_DOMAIN="" MOCK_LXC_ZABBIX=1 lxc_storage_plan ct-only 2 macvlan 2>&1) \
  || fail "lxc-deploy отверг пустой SEARCH_DOMAIN или INSTALL_ZABBIX_AGENT: $lxc_out"
if grep -Fxq -- '--searchdomain' "$lxc_kit/pct-create"; then
  fail "пустой SEARCH_DOMAIN не должен передавать --searchdomain в pct create"
fi
printf 'persist interfaces\nregister network boot\nstart interface\nfirstboot\nzabbix\n' \
  | cmp - "$lxc_kit/events-macvlan" || fail "lxc-deploy не запустил mosdns-zabbix-install после firstboot"

if lxc_out=$(lxc_storage_plan ct-only 2 boot-failure 2>&1); then
  fail "установщик продолжил развёртывание после ошибки rc-update networking: $lxc_out"
fi
printf '%s\n' "$lxc_out" | grep -F 'автозапуск сети' >/dev/null \
  || fail "не объяснена ошибка регистрации сети в OpenRC: $lxc_out"
printf 'persist interfaces\nregister network boot\n' \
  | cmp - "$lxc_kit/events-boot-failure" || fail "установщик начал первичную настройку без автозапуска сети"
grep -Fxq 'onboot: 0' "$lxc_kit/pve/lxc/153.conf" || fail "автозапуск LXC включён после ошибки сети"
[ ! -e "$lxc_kit/pct-unexpected" ] || fail "сценарий LXC вызвал лишнюю команду pct"
[ ! -e "$lxc_kit/ip-unexpected" ] || fail "сценарий LXC вызвал лишнюю команду ip"

# --- firstboot: гостевой агент VM должен запускаться при каждой загрузке ----
firstboot=$WORK/firstboot
mkdir -p "$firstboot/bin"
cat > "$firstboot/common.sh" <<'SH'
log() { printf '%s\n' "$*" >&2; }
die() { log "$*"; exit 1; }
wait_for_config_dns() { return 0; }
SH
cat > "$firstboot/mock" <<'SH'
#!/bin/sh
set -eu
call="${0##*/} $*"
printf '%s\n' "$call" >> "$FIRSTBOOT_FIXTURE/calls"
[ "$call" != "$FIRSTBOOT_FAIL" ]
SH
for command in sysctl mkdir ln chown mosdns-install mosdns-ctl mosdns-update-lists rc-update rc-service; do
  cp "$firstboot/mock" "$firstboot/bin/$command"
  chmod +x "$firstboot/bin/$command"
done
# shellcheck disable=SC2016  # Переменную раскрывает временный сценарий.
sed -e 's|^LOG=.*|LOG=$FIRSTBOOT_FIXTURE/log|' \
  -e 's|/usr/local/lib/mosdns/common.sh|"$FIRSTBOOT_FIXTURE/common.sh"|' \
  -e 's|/usr/local/sbin/||g' -e 's|/\.dockerenv|"$FIRSTBOOT_FIXTURE/dockerenv"|' \
  -e 's|/etc/mosdns/state|"$FIRSTBOOT_FIXTURE/state"|g' \
  -e 's|/proc/1/environ|"$FIRSTBOOT_FIXTURE/guest-environ"|' \
  "$ROOT/vm/firstboot.sh" > "$firstboot/firstboot.sh"

run_firstboot() {
  : > "$firstboot/calls"
  FIRSTBOOT_FIXTURE="$firstboot" FIRSTBOOT_FAIL="$1" container="$2" PATH="$firstboot/bin:$PATH" \
    "$BASH" --posix "$firstboot/firstboot.sh" v5.3.4
}

run_firstboot '' '' || fail "первичная настройка VM завершилась ошибкой"
grep -Fxq 'rc-update add qemu-guest-agent default' "$firstboot/calls" || fail "гостевой агент не добавлен в автозапуск"
grep -Fxq 'rc-service qemu-guest-agent start' "$firstboot/calls" || fail "гостевой агент не запущен"
for failed_command in 'rc-update add qemu-guest-agent default' 'rc-service qemu-guest-agent start'; do
  if run_firstboot "$failed_command" ''; then
    fail "первичная настройка VM сообщила об успехе после сбоя $failed_command"
  fi
  grep -Fq 'qemu-guest-agent' "$firstboot/log" || fail "не объяснён сбой гостевого агента"
  if grep -Fxq 'rc-service mosdns start' "$firstboot/calls"; then
    fail "настройка VM продолжилась после сбоя гостевого агента"
  fi
done
run_firstboot 'rc-service chronyd start' '' || fail "сбой chronyd не должен останавливать настройку"
run_firstboot 'rc-service qemu-guest-agent start' lxc || fail "первичная настройка LXC завершилась ошибкой"
if grep -Fq 'qemu-guest-agent' "$firstboot/calls"; then fail "в LXC вызван гостевой агент QEMU"; fi
grep -Fxq 'rc-service mosdns start' "$firstboot/calls" || fail "в LXC не запущен mosdns"

# --- qm-query.sh и lxc-query.sh: проброс кода curl и проверка exists/ct -------
pve_bin=$WORK/pve-bin
mkdir -p "$pve_bin"
export REAL_API_AWK
REAL_API_AWK=$(command -v awk)
export MOCK_API_NET="$WORK/api-sockets"
mkdir -p "$MOCK_API_NET"
header='  sl  local_address rem_address   st'
listener='   0: 0100007F:238B 00000000:0000 0A'
printf '%s\n' "$header" "$listener" '   1: 0100007F:238B 0100007F:9000 01' > "$MOCK_API_NET/loopback-tcp"
printf '%s\n' "$header" > "$MOCK_API_NET/loopback-tcp6"
printf '%s\n' "$header" '   0: 00000000:238B 00000000:0000 0A' > "$MOCK_API_NET/wildcard-tcp"
printf '%s\n' "$header" > "$MOCK_API_NET/wildcard-tcp6"
printf '%s\n' "$header" "$listener" > "$MOCK_API_NET/extra-v6-tcp"
printf '%s\n' "$header" '   0: 00000000000000000000000001000000:238B 00000000000000000000000000000000:0000 0A' > "$MOCK_API_NET/extra-v6-tcp6"
printf '%s\n' "$header" '   0: 0100007F:238B 0100007F:9000 01' > "$MOCK_API_NET/established-tcp"
printf '%s\n' "$header" > "$MOCK_API_NET/established-tcp6"
cat > "$pve_bin/awk" <<'SH'
#!/bin/sh
if [ "${2:-}" = /proc/net/tcp ]; then
  fixture=${MOCK_API_LISTENERS:-loopback}
  exec "$REAL_API_AWK" "$1" "$MOCK_API_NET/$fixture-tcp" "$MOCK_API_NET/$fixture-tcp6"
fi
exec "$REAL_API_AWK" "$@"
SH
cat > "$pve_bin/curl" <<'SH'
#!/bin/sh
case "${MOCK_API_BODY:-offline}" in
  unrelated) printf '# HELP sample_counter A counter\nsample_counter 1\n' ;;
  malformed) printf 'mosdns_cache_query_total invalid-value\n' ;;
  bad-labels) printf 'mosdns_cache_query_total{tag=cache} 1\n' ;;
  mosdns)
    i=0
    while [ "$i" -lt 40 ]; do printf 'other_metric_%s 1\n' "$i"; i=$((i + 1)); done
    printf '%s\n' 'mosdns_forward_query_total{tag="a\"b",upstream="resolver"} 1.2e+03 1760000000000'
    ;;
  *) exit 7 ;;
esac
printf '\n%s' "${MOCK_API_STATUS:-200}"
printf '%s\n' "$*" > "$MOCK_API_CALLS"
SH
cat > "$pve_bin/qm" <<SH
#!/bin/sh
case "\$1" in
  status) exit 1 ;;
  guest)
    shift 2
    while [ "\$1" != "--" ]; do shift; done
    shift
    PATH="$pve_bin:\$PATH" exec "\$@"
    ;;
esac
exit 2
SH
cat > "$pve_bin/pct" <<SH
#!/bin/sh
case "\$1" in
  status) exit 0 ;;
  exec)
    shift 2
    [ "\$1" = "--" ] && shift
    if [ "\$1" = /usr/local/sbin/mosdns-dns-check ]; then
      shift
      PATH="$pve_bin:\$PATH" exec sh "\$DNS_CHECK_FIXTURE" "\$@"
    fi
    PATH="$pve_bin:\$PATH" exec "\$@"
    ;;
esac
exit 2
SH
chmod +x "$pve_bin/"*
cp "$dig_bin/dig" "$pve_bin/dig"
export DNS_CHECK_FIXTURE="$ROOT/installer/remote/dns-check.sh"

# shellcheck disable=SC2329  # Подстановки используются в дочернем Bash.
node_query() (
  local script=$1
  shift
  qm() {
    if [ "$1" = config ]; then
      case "${MOCK_QM_CONFIG:-vm}" in
        error) return 19 ;;
        empty) return 0 ;;
        template) printf 'name: mosdns-template\ntemplate: 1\n' ;;
        vm) printf 'name: mosdns\n' ;;
      esac
      return 0
    fi
    "$pve_bin/qm" "$@"
  }
  pct() { "$pve_bin/pct" "$@"; }
  export MOCK_GUEST_INVENTORY="${MOCK_GUEST_INVENTORY:-ct}"
  export pve_bin MOCK_API_CALLS="$WORK/api-calls"
  export -f qm pct
  bash "${MOCK_QUERY_DIR:-$ROOT/installer/remote}/$script-query.sh" "$@"
)

exists_out=$(node_query qm exists 153)
[ "$exists_out" = "ct" ] || fail "qm-query exists не обнаружил занятый LXC CTID: '$exists_out'"
exists_out=$(MOCK_GUEST_INVENTORY=empty node_query qm exists 153)
[ "$exists_out" = "absent" ] || fail "qm-query отверг пустой реестр гостей: '$exists_out'"
exists_out=$(MOCK_GUEST_INVENTORY=vm MOCK_QM_CONFIG=template node_query qm exists 153)
[ "$exists_out" = "template" ] || fail "qm-query не обнаружил шаблон: '$exists_out'"
exists_out=$(MOCK_GUEST_INVENTORY=vm node_query qm exists 153)
[ "$exists_out" = "vm" ] || fail "qm-query не обнаружил VM: '$exists_out'"
for inventory in remote remote_ct error invalid bad-ids bad-entry; do
  if exists_out=$(MOCK_GUEST_INVENTORY="$inventory" node_query qm exists 153 2>"$WORK/$inventory.err"); then
    fail "qm-query принял состояние $inventory за '$exists_out'"
  fi
  [ -z "$exists_out" ] || fail "qm-query вернул состояние при ошибке проверки VMID"
done
grep -Fq 'pve2' "$WORK/remote.err" || fail "qm-query не указал узел занятого VMID"
grep -Fq 'реестре гостей PVE' "$WORK/error.err" || fail "qm-query скрывает ошибку pmxcfs"
for state in error empty; do
  if MOCK_GUEST_INVENTORY=vm MOCK_QM_CONFIG="$state" node_query qm exists 153 >/dev/null 2>&1; then
    fail "qm-query принял конфигурацию VM при состоянии $state"
  fi
done
mkdir -p "$WORK/query-kit/remote" "$WORK/query-kit/lib"
cp "$ROOT/installer/remote/qm-query.sh" "$WORK/query-kit/remote/"
cp "$ROOT/lib/pve-guest.sh" "$WORK/query-kit/lib/"
exists_out=$(MOCK_QUERY_DIR="$WORK/query-kit/remote" node_query qm exists 153)
[ "$exists_out" = "ct" ] || fail "qm-query не нашёл библиотеку в структуре комплекта"

for query in qm lxc; do
  if node_query "$query" api 153 >/dev/null 2>&1; then
    fail "$query-query api скрыл ошибку curl"
  fi
  for fixture in unrelated malformed bad-labels; do
    if MOCK_API_BODY="$fixture" node_query "$query" api 153 >/dev/null 2>&1; then
      fail "$query-query api принял ответ $fixture"
    fi
  done
  if MOCK_API_BODY=mosdns MOCK_API_STATUS=302 node_query "$query" api 153 >/dev/null 2>&1; then
    fail "$query-query api принял редирект"
  fi
  for fixture in wildcard extra-v6 established; do
    if MOCK_API_BODY=mosdns MOCK_API_LISTENERS="$fixture" node_query "$query" api 153 >/dev/null 2>&1; then
      fail "$query-query api принял слушатели $fixture"
    fi
  done
  out=$(MOCK_API_BODY=mosdns node_query "$query" api 153)
  [ "$out" = mosdns_metrics=ok ] || fail "$query-query api пропустил метрику mosdns в конце ответа"
  grep -Fq -- '--noproxy *' "$WORK/api-calls" || fail "$query-query api не отключил прокси"
done
if node_query qm dns 153 -bad 10.10.10.53 >/dev/null 2>&1; then
  fail "qm-query dns принял имя с дефисом"
fi
if node_query lxc dns 153 wb.home.arpa 1.2.3.4. >/dev/null 2>&1; then
  fail "lxc-query dns принял плохой IP"
fi
for query in qm lxc; do
  out=$(MOCK_DNS_TCP_FAIL=1 node_query "$query" dns 153 wb.home.arpa 10.10.10.53 tcp)
  printf '%s\n' "$out" | grep -Fxq 'transport=tcp' || fail "$query-query потерял транспорт TCP"
  printf '%s\n' "$out" | grep -Fxq 'status=TIMEOUT' || fail "$query-query принял UDP за TCP"
  out=$(node_query "$query" dns 153 wb.home.arpa 10.10.10.53 udp)
  printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "$query-query потерял UDP-ответ"
done

# --- probe-guest.sh: факты о гостевой VM/LXC и права doas/sudo ----------------
guest_bin=$WORK/guest-bin
mkdir -p "$guest_bin"
export MOCK_CONFIG_CONV="$ROOT/tests/fixtures/mosdns-config-conv.py" REAL_GUEST_SLEEP
REAL_GUEST_SLEEP=$(command -v sleep)
cat > "$guest_bin/mosdns" <<'SH'
#!/bin/sh
if [ "${1:-}:${2:-}" = config:conv ]; then
  exec python3 -B "$MOCK_CONFIG_CONV" "$4" "$6"
fi
[ "$1" = start ] || exit 2
while :; do "$REAL_GUEST_SLEEP" 0.1; done
SH
cat > "$guest_bin/dig" <<'SH'
#!/bin/sh
printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 100\n'
SH
printf '#!/bin/sh\nexit 0\n' > "$guest_bin/restart-ok"
printf '#!/bin/sh\nexit 0\n' > "$guest_bin/sleep"
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*)
    if ! command -v flock >/dev/null 2>&1; then
      cp "$guest_bin/sleep" "$guest_bin/flock"
    fi ;;
esac
chmod +x "$guest_bin/"*

probe_dir=$WORK/probe-etc
probe_sbin=$WORK/probe-sbin
mkdir -p "$probe_dir" "$probe_sbin"
printf 'log:\n  level: info\n' > "$probe_dir/config.yaml"
printf '#!/bin/sh\necho v5.3.4\n' > "$WORK/mock-mosdns"
chmod +x "$WORK/mock-mosdns"

# Функции остаются подстановками после того, как гостевой скрипт добавит системные каталоги в PATH.
# shellcheck disable=SC2329  # Подстановки вызываются из дочернего Bash.
probe_guest() (
  id() { printf '1000\n'; }
  doas() { [ "${1:-}" = -n ] && [ "${2:-}" = true ]; }
  sudo() { return 1; }
  rc-service() { printf ' * status: started\n'; }
  export -f id doas sudo rc-service
  bash "$ROOT/installer/remote/probe-guest.sh"
)

probe_out=$(MOSDNS_DIR="$probe_dir" MOSDNS_BIN="$WORK/mock-mosdns" MOSDNS_SBIN_DIR="$probe_sbin" probe_guest)
printf '%s\n' "$probe_out" | grep -Fxq 'doas=yes' || fail "probe-guest: не определил doas=yes"
printf '%s\n' "$probe_out" | grep -Fxq 'sudo=no' || fail "probe-guest: не определил sudo=no"
printf '%s\n' "$probe_out" | grep -Fxq 'mosdns_dir=yes' || fail "probe-guest: не нашёл MOSDNS_DIR/config.yaml"
printf '%s\n' "$probe_out" | grep -Fxq 'mosdns_bin=yes' || fail "probe-guest: не нашёл MOSDNS_BIN"
printf '%s\n' "$probe_out" | grep -Fxq 'mosdns_upgrade=no' || fail "probe-guest: неверный статус mosdns_upgrade"
printf '%s\n' "$probe_out" | grep -Eq '^python3=(yes|no)$' || fail "probe-guest: нет статуса python3"
printf '%s\n' "$probe_out" | grep -Eq '^flock=(yes|no)$' || fail "probe-guest: нет статуса flock"
printf '%s\n' "$probe_out" | grep -Fxq 'service_status=started' || fail "probe-guest: не определил service_status=started"

probe_missing=$(MOSDNS_DIR="$WORK/no-such-dir" MOSDNS_BIN="$WORK/no-such-bin" MOSDNS_SBIN_DIR="$probe_sbin" probe_guest)
printf '%s\n' "$probe_missing" | grep -Fxq 'mosdns_dir=no' || fail "probe-guest: должен сообщать mosdns_dir=no"

# Два имени одного файла должны остановить распаковку до поиска и запуска комплекта.
(
  duplicate="$WORK/duplicate.tar.gz"
  python3 -B - "$duplicate" <<'PY'
import io
import sys
import tarfile
with tarfile.open(sys.argv[1], "w:gz") as archive:
    for name in ("kit/config.yaml", "./kit/./config.yaml"):
        item = tarfile.TarInfo(name)
        item.size = 1
        archive.addfile(item, io.BytesIO(b"x"))
PY
  digest=$(sha256sum "$duplicate")
  check_duplicate() {
    if sh "$@" --sha256 "${digest%% *}" > "$WORK/duplicate.log" 2>&1; then
      fail "принят архив с повторным путём: $1"
    fi
    grep -Fq 'ошибка распаковки архива' "$WORK/duplicate.log" || fail "повторный путь пропущен: $1"
  }
  export MOSDNS_KIT_HELPER="$WORK/missing-helper" MOSDNS_LIB="$ROOT/vm/common.sh"
  check_duplicate "$ROOT/vm/upgrade-kit.sh" --from "$duplicate" --dry-run
  check_duplicate "$ROOT/installer/remote/guest-upgrade.sh" --archive "$duplicate" --dry-run
  check_duplicate "$ROOT/vm/install-mcp.sh" --archive "$duplicate" --no-start
)

# --- guest-upgrade.sh: SHA-256, защита путей, dry-run и применение на госте ---
kit_stage=$WORK/kit-src
mkdir -p "$kit_stage/zabbix/libexec" "$kit_stage/zabbix/zabbix_agent2.d" "$kit_stage/mcp/scripts" "$kit_stage/mcp/openrc"
cp "$ROOT/config.yaml" "$ROOT/update-lists.sh" "$kit_stage/"
cp -R "$ROOT/vm" "$ROOT/mosdns" "$kit_stage/"
cat "$ROOT/tests/fixtures/mock-trial-mosdns.sh" >> "$kit_stage/vm/common.sh"
cp "$ROOT/zabbix/libexec/mosdns-metrics.sh" "$kit_stage/zabbix/libexec/"
cp "$ROOT/zabbix/install-agent.sh" "$kit_stage/zabbix/"
cp "$ROOT/zabbix/zabbix_agent2.d/mosdns.conf" "$kit_stage/zabbix/zabbix_agent2.d/"
cp "$ROOT/mcp/scripts/gen-self-signed-cert.sh" "$kit_stage/mcp/scripts/"
cp "$ROOT/mcp/openrc/mosdns-mcp" "$kit_stage/mcp/openrc/"
cp "$ROOT/mcp/logrotate-mosdns-mcp" "$ROOT/mcp/mosdns-mcp.env.example" "$kit_stage/mcp/"

kit_tgz=$WORK/mosdns-pve-kit.tar.gz
tar -czf "$kit_tgz" -C "$kit_stage" config.yaml update-lists.sh vm mosdns zabbix mcp
kit_sha=$(sha256sum "$kit_tgz")
kit_sha=${kit_sha%% *}

if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$kit_tgz" 2>/dev/null; then
  fail "guest-upgrade принял запуск без --sha256"
fi
if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$kit_tgz" --sha256 "not-hex" 2>/dev/null; then
  fail "guest-upgrade принял некорректный --sha256"
fi
bad_sha=0000000000000000000000000000000000000000000000000000000000000000
if [ "$kit_sha" = "$bad_sha" ]; then
  bad_sha=1111111111111111111111111111111111111111111111111111111111111111
fi
if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$kit_tgz" --sha256 "$bad_sha" 2>/dev/null; then
  fail "guest-upgrade принял архив с неверным SHA-256"
fi

# Симлинк (если поддерживается ОС/ФС) и path traversal в архиве отвергаются
ln -s "$kit_tgz" "$WORK/link.tar.gz" 2>/dev/null || true
if [ -L "$WORK/link.tar.gz" ]; then
  if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$WORK/link.tar.gz" --sha256 "$kit_sha" 2>/dev/null; then
    fail "guest-upgrade принял символическую ссылку вместо архива"
  fi
fi

mkdir -p "$WORK/trav-sub"
printf 'evil\n' > "$WORK/evil.txt"
tar -Pczf "$WORK/bad-traversal.tar.gz" -C "$WORK/trav-sub" ../evil.txt
bad_trav_sha=$(sha256sum "$WORK/bad-traversal.tar.gz")
bad_trav_sha=${bad_trav_sha%% *}
if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$WORK/bad-traversal.tar.gz" --sha256 "$bad_trav_sha" 2>/dev/null; then
  fail "guest-upgrade принял архив с path traversal"
fi
python3 -B - "$WORK/bad-sym.tar.gz" "$WORK/bad-lnk.tar.gz" <<'PY'
import io
import sys
import tarfile

with tarfile.open(sys.argv[1], "w:gz") as tf:
    info = tarfile.TarInfo("mosdns/ad-zones.txt")
    info.type = tarfile.SYMTYPE
    info.linkname = "/etc/hosts"
    tf.addfile(info)

with tarfile.open(sys.argv[2], "w:gz") as tf:
    cfg = tarfile.TarInfo("config.yaml")
    data = b"log: {level: info}\n"
    cfg.size = len(data)
    tf.addfile(cfg, io.BytesIO(data))
    hl = tarfile.TarInfo("mosdns/ad-zones.txt")
    hl.type = tarfile.LNKTYPE
    hl.linkname = "config.yaml"
    tf.addfile(hl)
PY
bad_sym_sha=$(sha256sum "$WORK/bad-sym.tar.gz"); bad_sym_sha=${bad_sym_sha%% *}
bad_lnk_sha=$(sha256sum "$WORK/bad-lnk.tar.gz"); bad_lnk_sha=${bad_lnk_sha%% *}
if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$WORK/bad-sym.tar.gz" --sha256 "$bad_sym_sha" 2>/dev/null; then
  fail "guest-upgrade принял архив с символической ссылкой"
fi
if sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$WORK/bad-lnk.tar.gz" --sha256 "$bad_lnk_sha" 2>/dev/null; then
  fail "guest-upgrade принял архив с жёсткой ссылкой"
fi

setup_fake_guest() {
  rm -rf -- "$WORK/g"
  export MOSDNS_DIR="$WORK/g/etc/mosdns"
  export MOSDNS_LIB_DIR="$WORK/g/usr/local/lib/mosdns"
  export MOSDNS_SBIN_DIR="$WORK/g/usr/local/sbin"
  export INIT_DIR="$WORK/g/etc/init.d"
  export CONFD_DIR="$WORK/g/etc/conf.d"
  export SYSCTL_DIR="$WORK/g/etc/sysctl.d"
  export LOGROTATE_DIR="$WORK/g/etc/logrotate.d"
  export PERIODIC_DIR="$WORK/g/etc/periodic/daily"
  export ZABBIX_LIBEXEC_DIR="$WORK/g/usr/local/libexec"
  export ZABBIX_CONFD_DIR="$WORK/g/etc/zabbix/zabbix_agent2.d"
  export MOSDNS_BIN="$WORK/g/no-mosdns"
  export MAINTENANCE_LOCK="$WORK/g-upgrade.lock"
  mkdir -p "$MOSDNS_DIR/conf.d" "$MOSDNS_DIR/lists" "$MOSDNS_DIR/generated" \
    "$MOSDNS_LIB_DIR" "$MOSDNS_SBIN_DIR" "$INIT_DIR" "$CONFD_DIR" "$SYSCTL_DIR" \
    "$LOGROTATE_DIR" "$PERIODIC_DIR" "$ZABBIX_LIBEXEC_DIR"
  sed 's/listen: "0\.0\.0\.0:53"/listen: "10.10.10.53:53"/g' "$ROOT/config.yaml" > "$MOSDNS_DIR/config.yaml"
  printf '# old ctl\n' > "$MOSDNS_SBIN_DIR/mosdns-ctl"
  printf 'custom.home.arpa 10.10.10.42\n' > "$MOSDNS_DIR/hosts-home.txt"
  printf '# custom conf\n' > "$MOSDNS_DIR/update-lists.conf"
}

setup_fake_guest
# Только наблюдаем пути, с которыми работают команды, используя обычный архив комплекта.
# shellcheck disable=SC2329  # Подстановки вызываются из дочернего Bash.
archive_plan() (
  export HASH_PATH="$WORK/archive-hashed" TAR_PATHS="$WORK/archive-reads"
  : > "$TAR_PATHS"
  sha256sum() { printf '%s\n' "$1" > "$HASH_PATH"; command sha256sum "$@"; }
  python3() {
    for arg in "$@"; do
      case "$arg" in
        *.tar.gz) printf '%s\n' "$arg" >> "$TAR_PATHS" ;;
      esac
    done
    command python3 "$@"
  }
  export -f sha256sum python3
  plan=$(PATH="$guest_bin:$PATH" bash "$1" "$2" "$kit_tgz" --sha256 "$kit_sha" --dry-run) || fail "не удалось построить план для $1"
  snapshot=$(cat "$HASH_PATH")
  [ -n "$snapshot" ] && [ "$snapshot" != "$kit_tgz" ] || fail "SHA-256 должен проверять приватную копию архива"
  printf '%s\n' "$snapshot" | cmp -s - "$TAR_PATHS" || fail "распаковка должна читать проверенную копию архива"
  printf '%s\n' "$plan"
)

dry_local=$(archive_plan "$ROOT/vm/upgrade-kit.sh" --from)
printf '%s\n' "$dry_local" | grep -Fq 'Итого [dry-run]:' || fail "mosdns-upgrade --dry-run не напечатал итог"
dry_guest=$(archive_plan "$ROOT/installer/remote/guest-upgrade.sh" --archive)
printf '%s\n' "$dry_guest" | grep -Fq 'Итого [dry-run]:' || fail "guest-upgrade --dry-run не напечатал итог"
grep -Fxq '# old ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "guest-upgrade --dry-run изменил mosdns-ctl"
[ ! -e "$MOSDNS_SBIN_DIR/mosdns-upgrade" ] || fail "guest-upgrade --dry-run установил mosdns-upgrade"

setup_fake_guest
cp "$ROOT/mosdns/conf.d/"*.yaml "$MOSDNS_DIR/conf.d/"
PATH="$guest_bin:$PATH" MOSDNS_BIN="$guest_bin/mosdns" MOCK_DIG_BIN="$guest_bin/dig" RESTART_CMD="$guest_bin/restart-ok" \
  sh "$ROOT/installer/remote/guest-upgrade.sh" --archive "$kit_tgz" --sha256 "$kit_sha" --with-zabbix
cmp -s "$ROOT/vm/upgrade-kit.sh" "$MOSDNS_SBIN_DIR/mosdns-upgrade" || fail "guest-upgrade не установил mosdns-upgrade"
cmp -s "$ROOT/vm/inco-enterprise-ca.pem" "$MOSDNS_LIB_DIR/inco-enterprise-ca.pem" || fail "guest-upgrade не установил inco-enterprise-ca.pem"
cmp -s "$ROOT/zabbix/libexec/mosdns-metrics.sh" "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" || fail "guest-upgrade --with-zabbix не обновил mosdns-metrics.sh"
cmp -s "$ROOT/zabbix/zabbix_agent2.d/mosdns.conf" "$ZABBIX_CONFD_DIR/mosdns.conf" || fail "guest-upgrade --with-zabbix не установил mosdns.conf"
[ "$(grep -c 'listen: "10.10.10.53:53"' "$MOSDNS_DIR/config.yaml")" = 2 ] || fail "guest-upgrade не сохранил listen"
grep -Fq 'http: "127.0.0.1:9099"' "$MOSDNS_DIR/config.yaml" || fail "guest-upgrade потерял api.http"
grep -Fxq 'custom.home.arpa 10.10.10.42' "$MOSDNS_DIR/hosts-home.txt" || fail "guest-upgrade перезаписал hosts-home.txt"
grep -Fxq '# custom conf' "$MOSDNS_DIR/update-lists.conf" || fail "guest-upgrade перезаписал update-lists.conf"

# Режим через переменные окружения (как вызывает Install-MosdnsPve.ps1) и --keep-config
setup_fake_guest
printf '# my manual config\nhttp: "127.0.0.1:9099"\n' > "$MOSDNS_DIR/config.yaml"
PATH="$guest_bin:$PATH" MOCK_DIG_BIN="$guest_bin/dig" \
  UPGRADE_ARCHIVE="$kit_tgz" UPGRADE_SHA256="$kit_sha" \
  UPGRADE_KEEP_CONFIG=1 UPGRADE_WITH_MCP=1 UPGRADE_NO_RESTART=1 \
  MCP_SHARE_DIR="$WORK/g/usr/local/share/mosdns-mcp" \
  sh "$ROOT/installer/remote/guest-upgrade.sh"
grep -Fxq '# my manual config' "$MOSDNS_DIR/config.yaml" || fail "guest-upgrade UPGRADE_KEEP_CONFIG=1 затёр config.yaml"
[ -x "$MOSDNS_SBIN_DIR/mosdns-ctl" ] || fail "guest-upgrade через env не обновил mosdns-ctl"
[ -x "$MOSDNS_SBIN_DIR/mosdns-mcp-install" ] || fail "guest-upgrade UPGRADE_WITH_MCP=1 не установил mosdns-mcp-install"
[ -x "$INIT_DIR/mosdns-mcp" ] || fail "guest-upgrade UPGRADE_WITH_MCP=1 не установил OpenRC mosdns-mcp"

# --- guest-verify.sh: проверка службы, loopback API и DNS-запросов ------------
verify_bin=$WORK/verify-bin
mkdir -p "$verify_bin"
# Windows Python can launch a native executable when resolving includes.
# Running Python from this directory makes `config` and `version` its fixtures.
verify_mosdns=$(python3 -c 'import sys; print(sys.executable, end="")')
case "$(uname -s)" in
  MSYS*|MINGW*|CYGWIN*) verify_mosdns=$(cygpath -u -- "$verify_mosdns") ;;
esac
cat > "$verify_bin/version" <<'PY'
import sys

sys.stdout.write("v5.3.4")
PY
cat > "$verify_bin/config" <<'PY'
import json
import os
import sys
from pathlib import Path

_, command, input_flag, source, output_flag, target = sys.argv
if (command, input_flag, output_flag) != ("conv", "-i", "-o"):
    sys.exit(2)
if os.environ.get("MOCK_DNS_CONFIG_FAIL", "0") != "0" or not Path(source).is_file():
    sys.exit(2)

layout = os.environ.get("MOCK_DNS_LAYOUT", "root")
plugins = [
    {"tag": "dns-main", "type": "udp_server", "args": {"listen": "10.10.10.53:15453", "entry": "main"}},
    {"tag": "dns-tcp", "type": "tcp_server", "args": {"listen": "[::1]:15454", "entry": "main"}},
]
hosts = os.environ.get("MOCK_LOCAL_HOSTS")
if hosts:
    entries = ["dns.home.arpa 10.10.10.1"] if hosts == "1" else []
    plugins.append(
        {
            "tag": "hosts_local",
            "type": "hosts",
            "args": {"entries": entries, "files": ["hosts-home.txt"]},
        }
    )
config = {"plugins": plugins}
if Path(source).name == "config.yaml":
    if layout == "included":
        config = {"plugins": [], "include": ["listeners.yaml"]}
    elif layout == "missing":
        config["include"] = ["missing-listeners.yaml"]
    elif layout == "multiple":
        plugins.append(
            {
                "tag": "dns-extra",
                "type": "udp_server",
                "args": {"listen": "10.10.10.53:15455", "entry": "main"},
            }
        )
    elif layout in ("mixed", "private-tcp"):
        if layout == "private-tcp":
            plugins.pop(1)
        plugins.append(
            {
                "tag": "dns-private",
                "type": "tcp_server",
                "args": {"listen": "127.0.0.1:15456", "entry": "private_chain"},
            }
        )
Path(target).write_text(json.dumps(config), encoding="ascii")
PY
cat > "$verify_bin/rc-service" <<'SH'
#!/bin/sh
printf ' * status: started\n'
SH
cat > "$verify_bin/curl" <<'SH'
#!/bin/sh
case "${MOCK_API_BODY:-mosdns}" in
  mosdns) printf 'mosdns_cache_query_total 1\n' ;;
  unrelated) printf '# TYPE other_metric gauge\nother_metric 1\n' ;;
  malformed) printf 'mosdns_cache_query_total invalid-value\n' ;;
  partial) printf 'mosdns_cache_query_total 1\n'; exit 18 ;;
esac
printf '\n%s' "${MOCK_API_STATUS:-200}"
SH
cat > "$verify_bin/dig" <<'SH'
#!/bin/sh
[ "$1" = -r ] && [ "$4" = -p ] || exit 1
case " $* " in
  *' +notcp +ignore '*)
    [ "$6" = '@10.10.10.53' ] || exit 1
    case "$5" in
      15453) ;;
      15455) printf ';; no servers could be reached\n'; exit 9 ;;
      *) exit 1 ;;
    esac
    ;;
  *' +tcp '*)
    case "$5:$6" in
      15454:@::1|15456:@127.0.0.1) ;;
      *) exit 1 ;;
    esac
    if [ "${MOCK_DNS_TCP_FAIL:-0}" = 1 ]; then
      printf ';; no servers could be reached\n'
      exit 9
    fi
    ;;
  *) exit 1 ;;
esac
case "$7" in
  probe.home.arpa)
    cat <<'OUT'
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1
OUT
    ;;
  dns.home.arpa)
    if [ "$5" = 15456 ]; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n'
      exit 0
    fi
    case "${MOCK_LOCAL_DNS_REPLY:-ok}:$9" in
      nxdomain:+tcp)
        printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n'
        exit 0
        ;;
    esac
    cat <<'OUT'
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1
;; ANSWER SECTION:
unrelated.home.arpa. 60 IN A 10.10.10.53
OUT
    case "${MOCK_LOCAL_DNS_REPLY:-ok}" in
      wrong) printf 'dns.home.arpa. 60 IN A 10.10.10.54\n' ;;
      no-data) ;;
      *) printf '%s\n' 'DNS.HOME.ARPA. 60 IN A 10.10.10.53' 'dns.home.arpa. 60 IN A 10.10.10.52' ;;
    esac
    ;;
  *)
    if [ "$5" = 15456 ] || [ "$5:${MOCK_TCP_EXTERNAL_FAIL:-0}" = 15454:1 ]; then
      printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 2\n'
      exit 0
    fi
    cat <<'OUT'
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 2
;; ANSWER SECTION:
example.com.		60	IN	A	93.184.216.34
OUT
    ;;
esac
SH
chmod +x "$verify_bin/"*
printf '#!/bin/sh\necho up\n' > "$MOSDNS_SBIN_DIR/mosdns-upgrade"
chmod +x "$MOSDNS_SBIN_DIR/mosdns-upgrade"
sed 's/0\.0\.0\.0:53/10.10.10.53:15453/g' "$ROOT/config.yaml" > "$MOSDNS_DIR/config.yaml"
: > "$MOSDNS_DIR/listeners.yaml"

# shellcheck disable=SC2329  # Подстановки вызываются из дочернего Bash.
verify_guest() (
  cd "$verify_bin"
  rc-service() { "$verify_bin/rc-service" "$@"; }
  curl() { "$verify_bin/curl" "$@"; }
  dig() { "$verify_bin/dig" "$@"; }
  awk() { "$pve_bin/awk" "$@"; }
  export verify_bin pve_bin MOSDNS_BIN="$verify_mosdns"
  export -f rc-service curl dig awk
  if [ "${1:-}" = stdin ]; then
    cat "$ROOT/installer/remote/api-check.sh" "$ROOT/installer/remote/guest-verify.sh" | bash
  else
    bash "$ROOT/installer/remote/guest-verify.sh"
  fi
)

verify_out=$(verify_guest)
printf '%s\n' "$verify_out" | grep -Fxq 'mosdns_upgrade=yes' || fail "guest-verify: нет mosdns_upgrade=yes"
printf '%s\n' "$verify_out" | grep -Fxq 'mosdns_version=v5.3.4' || fail "guest-verify: нет mosdns_version=v5.3.4"
printf '%s\n' "$verify_out" | grep -Fxq 'service=started' || fail "guest-verify: нет service=started"
printf '%s\n' "$verify_out" | grep -Fxq 'api=ok' || fail "guest-verify: нет api=ok"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_status=NXDOMAIN' || fail "guest-verify: нет dns_local_status=NXDOMAIN: $verify_out"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_status=NOERROR' || fail "guest-verify: нет dns_external_status=NOERROR"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_answer=93.184.216.34' || fail "guest-verify: нет dns_external_answer"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_local_status=NXDOMAIN' || fail "guest-verify: нет локальной проверки TCP"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=NOERROR' || fail "guest-verify: нет внешней проверки TCP"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_answer=93.184.216.34' || fail "guest-verify: нет TCP-ответа"
printf '%s\n' "$verify_out" | grep -Fxq 'probe_host=10.10.10.53' || fail "guest-verify: потерян кастомный IPv4 UDP"
printf '%s\n' "$verify_out" | grep -Fxq 'probe_tcp_host=::1' || fail "guest-verify: потерян кастомный IPv6 TCP"

verify_out=$(verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'api=ok' || fail "guest-verify не проверил API при передаче скриптов по SSH"

printf '# common.sh из старого архива\n' > "$WORK/legacy-common.sh"
verify_out=$(MOSDNS_LIB="$WORK/legacy-common.sh" verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_status=NOERROR' || fail "guest-verify потерял UDP старого архива"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=NOERROR' || fail "guest-verify потерял TCP старого архива"

verify_out=$(MOCK_DNS_LAYOUT=included verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_status=NOERROR' || fail "guest-verify потерял UDP из include"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=NOERROR' || fail "guest-verify потерял TCP из include"

cat > "$MOSDNS_DIR/hosts-home.txt" <<'HOSTS'
dns.home.arpa 10.10.10.2
full:DNS.Home.Arpa. 10.10.10.53 ::1 10.10.10.52 # используется последняя точная запись
HOSTS
verify_out=$(MOCK_DNS_LAYOUT=included MOCK_LOCAL_HOSTS=1 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_name=dns.home.arpa' || fail "guest-verify не проверил dns.home.arpa"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_expected=10.10.10.52,10.10.10.53' || fail "guest-verify неверно прочитал hosts_local"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_answer=10.10.10.52,10.10.10.53' || fail "guest-verify потерял локальные A-записи по UDP"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_local_answer=10.10.10.52,10.10.10.53' || fail "guest-verify потерял локальные A-записи по TCP"

verify_out=$(MOCK_DNS_LAYOUT=mixed MOCK_LOCAL_HOSTS=1 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'probe_tcp_host=127.0.0.1' || fail "guest-verify пропустил отдельный TCP-слушатель"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_local_name=probe.home.arpa' || fail "guest-verify применил правило main к частному слушателю"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_local_expected=' || fail "guest-verify ожидал A-запись на частном слушателе"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=NOERROR' || fail "guest-verify запрашивал внешний домен через частную цепочку"
verify_out=$(MOCK_DNS_LAYOUT=mixed MOCK_LOCAL_HOSTS=1 MOCK_TCP_EXTERNAL_FAIL=1 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=NXDOMAIN' || fail "guest-verify скрыл сбой внешнего DNS на main"
verify_out=$(MOCK_DNS_LAYOUT=private-tcp MOCK_LOCAL_HOSTS=1 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=SKIPPED' || fail "guest-verify потребовал внешний DNS при отсутствии main"

verify_out=$(MOCK_LOCAL_HOSTS=1 MOCK_LOCAL_DNS_REPLY=nxdomain verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_status=NOERROR' || fail "guest-verify потерял исправный локальный UDP"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_local_status=NXDOMAIN' || fail "guest-verify потерял NXDOMAIN по TCP"

verify_out=$(MOCK_LOCAL_HOSTS=1 MOCK_LOCAL_DNS_REPLY=wrong verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_answer=10.10.10.54' || fail "guest-verify принял A-запись другого имени"
verify_out=$(MOCK_LOCAL_HOSTS=1 MOCK_LOCAL_DNS_REPLY=no-data verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_answer=' || fail "guest-verify принял ответ без нужных A-записей"

printf 'ha.home.arpa 10.10.10.3\n' > "$MOSDNS_DIR/hosts-home.txt"
# Конфигурация со своей базой имён без точной записи совместима с прежней пробой.
verify_out=$(MOCK_DNS_LAYOUT=included MOCK_LOCAL_HOSTS=empty verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_name=probe.home.arpa' || fail "guest-verify потерял прежнюю пробу"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_expected=' || fail "guest-verify ожидал незаданную A-запись"

verify_out=$(MOCK_DNS_LAYOUT=missing verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_status=UNKNOWN' || fail "guest-verify принял отсутствующий include"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=UNKNOWN' || fail "guest-verify принял TCP при отсутствующем include"

verify_out=$(MOCK_DNS_LAYOUT=multiple CHECK_PORT=15453 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_status=TIMEOUT' || fail "CHECK_PORT скрыл отказ второго UDP-слушателя"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=NOERROR' || fail "guest-verify потерял исправный TCP"

verify_out=$(MOCK_DNS_TCP_FAIL=1 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_external_status=NOERROR' || fail "guest-verify потерял исправный UDP"
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=TIMEOUT' || fail "guest-verify пропустил недоступный TCP"

verify_out=$(MOCK_DNS_CONFIG_FAIL=1 verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_external_status=UNKNOWN' || fail "guest-verify принял непрочитанный конфиг"

for fixture in unrelated malformed partial; do
  verify_out=$(MOCK_API_BODY="$fixture" verify_guest)
  printf '%s\n' "$verify_out" | grep -Fxq 'api=fail' || fail "guest-verify принял ответ $fixture"
done

verify_out=$(MOCK_API_LISTENERS=wildcard verify_guest stdin)
printf '%s\n' "$verify_out" | grep -Fxq 'api=fail' || fail "guest-verify принял API на всех интерфейсах"

cat > "$verify_bin/curl" <<'SH'
#!/bin/sh
exit 7
SH
cat > "$verify_bin/rc-service" <<'SH'
#!/bin/sh
printf ' * status: stopped\n'
SH
chmod +x "$verify_bin/curl" "$verify_bin/rc-service"
verify_fail=$(verify_guest)
printf '%s\n' "$verify_fail" | grep -Fxq 'api=fail' || fail "guest-verify не сообщил api=fail"
printf '%s\n' "$verify_fail" | grep -Fxq 'service=stopped' || fail "guest-verify не сообщил service=stopped"

# W3-3: LXC aarch64, PVE_FIREWALL veth/macvlan конфликт и remote-upgrade.sh --dry-run
if MOCK_PVE_FIREWALL=yes lxc_storage_plan ct-only 2 macvlan 2>/dev/null; then
  fail "lxc-deploy допустил PVE_FIREWALL=yes в режиме macvlan"
fi
fw_lxc_dir=$WORK/lxc-fw
lxc_out=$(MOCK_PVE_FIREWALL=yes MOCK_PVE_FIREWALL_DIR="$fw_lxc_dir" MOCK_PVE_FW_DNS="192.0.2.0/24" lxc_storage_plan ct-only 2 veth 2>&1) \
  || fail "lxc-deploy отверг PVE_FIREWALL=yes в режиме veth: $lxc_out"
grep -Fq 'firewall=1' "$lxc_kit/pct-create" || fail "lxc-deploy не включил firewall=1 в --net0"
grep -Fxq 'policy_in: DROP' "$fw_lxc_dir/153.fw" || fail "lxc-deploy не записал $fw_lxc_dir/153.fw"

lxc_arm_out=$(MOCK_ALPINE_ARCH=aarch64 lxc_storage_plan ct-only 1 veth catalog-fallback 2>&1) || true
grep -Fq 'alpine-99.9-default_20261201_arm64.tar.xz' "$lxc_kit/template-catalog-fallback.calls" \
  || fail "lxc-deploy для ALPINE_ARCH=aarch64 не выбрал arm64-шаблон: $lxc_arm_out"

if (cd "$ROOT" && bash ./remote-upgrade.sh --host 'README*' --dry-run) >"$WORK/glob.log" 2>&1; then
  fail "remote-upgrade принял маску файлов вместо имени узла"
fi
grep -Fq 'недопустимый адрес узла' "$WORK/glob.log" || fail "нет диагностики маски узла"
remote_dry=$(bash "$ROOT/remote-upgrade.sh" --host 192.0.2.54,192.0.2.53 --host 192.0.2.54 --with-mcp --dry-run 2>&1) \
  || fail "remote-upgrade --dry-run завершился ошибкой: $remote_dry"
printf '%s\n' "$remote_dry" | grep -Fq 'targets (2): 192.0.2.54 192.0.2.53' || fail "remote-upgrade --dry-run потерял список узлов"
printf '%s\n' "$remote_dry" | grep -Fq 'with_mcp=1' || fail "remote-upgrade --dry-run потерял флаг --with-mcp"

# Проверка mock ssh/scp для remote-upgrade.sh: IPv6 скобки в scp, api-check + guest-verify и очистка remote_tmp
mock_ssh_dir=$WORK/mock-remote-bin
mkdir -p "$mock_ssh_dir"
cat > "$mock_ssh_dir/ssh" <<'SH'
#!/bin/sh
printf 'SSH_CMD: %s\n' "$*" >> "$MOCK_SSH_LOG"
case "$*" in
  *'mktemp -d /tmp/mosdns-pve-upgrade.'*)
    printf '/tmp/mosdns-pve-upgrade.Test123456\n'
    ;;
  *'rm -rf -- "$d"'*)
    cat >/dev/null
    ;;
  *'sh -s'*)
    stdin_body=$(cat)
    if printf '%s' "$stdin_body" | grep -Fq 'mosdns_dir='; then
      printf 'mosdns_dir=yes\nuid=0\ndoas=no\nsudo=no\n'
    elif printf '%s' "$stdin_body" | grep -Fq 'mosdns_api_ok'; then
      printf '%s\n' "$stdin_body" > "$MOCK_VERIFY_SCRIPT"
      printf 'api=ok\ndns_local_status=NOERROR\ndns_tcp_local_status=NOERROR\n'
    fi
    ;;
esac
SH
cat > "$mock_ssh_dir/scp" <<'SH'
#!/bin/sh
printf 'SCP: %s\n' "$*" >> "$MOCK_SCP_LOG"
for arg do
  case "$arg" in
    */mosdns-pve-kit.tar.gz) tar -tzf "$arg" > "$MOCK_SCP_LOG.entries"; exit $? ;;
  esac
done
exit 1
SH
chmod +x "$mock_ssh_dir/ssh" "$mock_ssh_dir/scp"
printf 'dummy-key\n' > "$WORK/mock.key"
mock_repo=$WORK/upgrade-repo
mkdir -p "$mock_repo/mosdns/conf.d" "$mock_repo/vm" "$mock_repo/installer"
cp "$ROOT/remote-upgrade.sh" "$ROOT/config.yaml" "$ROOT/update-lists.sh" "$mock_repo/"
cp -R "$ROOT/installer/remote" "$mock_repo/installer/"
touch "$mock_repo/mosdns/conf.d/dns-proxy.conf" "$mock_repo/mosdns/threat-feed.token" \
  "$mock_repo/vm/.env" "$mock_repo/vm/.env.prod" "$mock_repo/vm/params.env" \
  "$mock_repo/vm/private.ppk" "$mock_repo/mosdns/settings.local" \
  "$mock_repo/vm/private.key" "$mock_repo/vm/private.pem" "$mock_repo/vm/inco-enterprise-ca.pem"
MOCK_SSH_LOG="$WORK/mock-ssh.log" MOCK_SCP_LOG="$WORK/mock-scp.log" MOCK_VERIFY_SCRIPT="$WORK/mock-verify-script.sh" \
  PATH="$mock_ssh_dir:$PATH" bash "$mock_repo/remote-upgrade.sh" --host 'fd00::53' --key-file "$WORK/mock.key" > "$WORK/remote-ipv6.log" 2>&1 \
  || fail "remote-upgrade mock IPv6 завершился ошибкой: $(cat "$WORK/remote-ipv6.log")"
if grep -Ei 'dns-proxy\.conf|\.(token|local)$|private\.(key|pem|ppk)$|/(params)?\.env($|\.)' "$WORK/mock-scp.log.entries"; then
  fail "в архив обновления попали локальные настройки или ключи"
fi
grep -Fxq 'vm/inco-enterprise-ca.pem' "$WORK/mock-scp.log.entries" || fail "в архиве нет штатного CA"
grep -Fq '[fd00::53]:/tmp/mosdns-pve-upgrade.Test123456/mosdns-pve-kit.tar.gz' "$WORK/mock-scp.log" \
  || fail "scp в remote-upgrade не экранировал IPv6 адрес скобками"
grep -Fq 'mosdns_api_ok()' "$WORK/mock-verify-script.sh" \
  || fail "remote-upgrade не передал api-check.sh перед guest-verify.sh"
# shellcheck disable=SC2016
grep -Fq 'rm -rf -- "$d"' "$WORK/mock-ssh.log" \
  || fail "remote-upgrade не очистил временный каталог на госте"

printf 'Проверка installer/remote пройдена.\n'
