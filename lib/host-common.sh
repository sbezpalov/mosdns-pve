# shellcheck shell=bash
# shellcheck disable=SC2034  # переменные используются скриптами, подключающими этот файл
# Общие функции для скриптов, запускаемых на хосте PVE: загрузка параметров, проверки.
# Подключается через `source lib/host-common.sh`.

PVE_KIT_ROOT=${PVE_KIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}

msg() { printf '\033[1m==> %s\033[0m\n' "$*" >&2; }
warn() { printf 'ПРЕДУПРЕЖДЕНИЕ: %s\n' "$*" >&2; }
fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }

need() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || fail "не найдена команда '$c'"
  done
}

# set_default NAME VALUE — присвоить, только если переменная ещё не задана (env/флаг приоритетнее файла).
set_default() {
  if [ -z "${!1+x}" ]; then
    printf -v "$1" '%s' "$2"
  fi
}

# load_params_file FILE KEY... — читает только литеральные присваивания известных параметров.
load_params_file() {
  local file=$1 line key value number=0
  local empty='^[[:blank:]]*(#|$)'
  local assignment='^[[:blank:]]*([A-Z_][A-Z0-9_]*)[[:blank:]]*=[[:blank:]]*(.*)$'
  local single="^'([^']*)'[[:blank:]]*(#.*)?$"
  local double='^"([^"]*)"[[:blank:]]*(#.*)?$'
  local bare="^([^[:blank:]\"']*)([[:blank:]]+#.*|[[:blank:]]*)$"
  shift
  [ -r "$file" ] && [ ! -d "$file" ] || fail "не удаётся прочитать файл параметров: $file"
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    line=${line%$'\r'}
    [[ $line =~ $empty ]] && continue
    [[ $line =~ $assignment ]] || fail "$file:$number: ожидается KEY=VALUE"
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    [[ " $* " == *" $key "* ]] || fail "$file:$number: неизвестный параметр $key"
    if [[ -z $value || $value == \#* ]]; then
      value=
    elif [[ $value =~ $single || $value =~ $double || $value =~ $bare ]]; then
      value=${BASH_REMATCH[1]}
    else
      fail "$file:$number: значение с пробелами нужно заключить в кавычки"
    fi
    set_default "$key" "$value"
  done < "$file"
}

# load_params — файл параметров (PARAMS_FILE или ./params.env рядом с комплектом), затем значения по умолчанию.
load_params() {
  local key file=${PARAMS_FILE:-$PVE_KIT_ROOT/params.env}
  local -A defaults=(
    [VMID]=9053
    [TEMPLATE_NAME]=mosdns-alpine-tpl
    [STORAGE]=local-lvm
    [SNIPPET_STORAGE]=local
    [BRIDGE]=vmbr0
    [VLAN_TAG]=""
    [CPU_TYPE]=host
    [CORES]=1
    [MEMORY]=512
    [DISK_SIZE]=2G
    [VM_IP]=10.10.10.53
    [VM_CIDR]=24
    [GATEWAY]=10.10.10.1
    [VM_HOSTNAME]=mosdns
    [VM_NAMESERVER]=77.88.8.8
    [SEARCH_DOMAIN]=home.arpa
    [SSH_PUBKEY_FILE]=/root/.ssh/CHANGE_ME.pub
    [MOSDNS_VERSION]=latest
    [LOCAL_DNS]="77.88.8.8 77.88.8.1"
    [ROUTER_DNS]=""
    [PTR_NETS]=10.10.10.0/24
    [BLOCK_AAAA]=no
    [FILTER_PROFILE]=default
    [ENABLE_LAN_ZONE]=no
    [HOSTS_FILE]=""
    [ALPINE_BRANCH]=latest-stable
    [ALPINE_ARCH]=x86_64
    [WORKDIR]=/var/tmp/mosdns-pve
    [INSTALL_ZABBIX_AGENT]=no
    [ZABBIX_SERVER]=""
    [ZABBIX_SERVER_ACTIVE]=""
    [ZABBIX_HOSTNAME]=""
    [INSTALL_MCP]=no
    [MCP_VERSION]=latest
    [MCP_LISTEN]="127.0.0.1:8765"
    [MCP_ACL]="127.0.0.1/32,::1/128"
    [PVE_FIREWALL]=no
    [PVE_FIREWALL_DNS_CIDRS]=""
    [PVE_FIREWALL_ADMIN_CIDRS]=""
    [PVE_FIREWALL_ZABBIX_CIDRS]=""
    [PVE_FIREWALL_MCP_CIDRS]=""
    # Ключи Docker читаются из того же params.env. Скрипты VM их не подставляют в user-data.
    [DOCKER_PARENT]=""
    [DOCKER_SUBNET]=""
    [DOCKER_IP_RANGE]=""
    [DOCKER_NETWORK]=macvlan
    [DOCKER_PUBLISH_IP]=""
    [MOSDNS_APPLY_PARAMS]=once
    [UPDATE_LISTS_INTERVAL]=86400
  )
  if [ -n "${PARAMS_FILE:-}" ] || [ -e "$file" ]; then
    load_params_file "$file" "${!defaults[@]}"
  fi
  BRIDGE_CONFIGURED=${BRIDGE+x}
  VLAN_CONFIGURED=${VLAN_TAG+x}
  for key in "${!defaults[@]}"; do
    set_default "$key" "${defaults[$key]}"
  done
}

is_ipv4() {
  local ip=$1 o
  [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  local IFS=.
  for o in $ip; do
    [[ $o =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$o" -le 255 ] || return 1
  done
}

validate_params() {
  local d n
  local dns_label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
  local dns_domain="^${dns_label}(\.${dns_label})*\.?$"
  is_ipv4 "$VM_IP" || fail "VM_IP='$VM_IP' не похож на IPv4-адрес"
  is_ipv4 "$GATEWAY" || fail "GATEWAY='$GATEWAY' не похож на IPv4-адрес"
  is_ipv4 "$VM_NAMESERVER" || fail "VM_NAMESERVER='$VM_NAMESERVER' не похож на IPv4-адрес"
  [[ $SEARCH_DOMAIN != *$'\n'* && $SEARCH_DOMAIN != *$'\r'* ]] \
    || fail "SEARCH_DOMAIN должен быть списком доменов в одной строке"
  IFS=$' \t' read -r -a RESOLVER_SEARCH_DOMAINS <<< "$SEARCH_DOMAIN"
  for d in "${RESOLVER_SEARCH_DOMAINS[@]}"; do
    [[ $d == . || ( ${#d} -le 254 && $d =~ $dns_domain ) ]] \
      || fail "SEARCH_DOMAIN: недопустимое имя '$d'"
  done
  [[ $VM_CIDR =~ ^[0-9]+$ ]] && [ "$VM_CIDR" -ge 8 ] && [ "$VM_CIDR" -le 30 ] || fail "VM_CIDR='$VM_CIDR' должен быть числом 8..30"
  [[ $VM_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || fail "VM_HOSTNAME='$VM_HOSTNAME' — недопустимое имя узла"
  is_vmid "$VMID" || fail "VMID='$VMID' должен быть числом 100..999999999"
  [[ $BRIDGE =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ ]] || fail "недопустимое имя моста BRIDGE"
  [[ $TEMPLATE_NAME =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || fail "недопустимое имя шаблона TEMPLATE_NAME"
  [[ $STORAGE != *,* && $SNIPPET_STORAGE != *,* && $WORKDIR != *,* ]] || fail "STORAGE, SNIPPET_STORAGE и WORKDIR не должны содержать запятых"
  [[ $MEMORY =~ ^[0-9]+$ ]] && [ "$MEMORY" -ge 128 ] || fail "MEMORY должен быть числом >= 128 (МБ)"
  [[ $CORES =~ ^[0-9]+$ ]] && [ "$CORES" -ge 1 ] || fail "CORES должен быть числом >= 1"
  if [ -n "$VLAN_TAG" ]; then
    [[ $VLAN_TAG =~ ^[0-9]+$ ]] && [ "$VLAN_TAG" -ge 1 ] && [ "$VLAN_TAG" -le 4094 ] || fail "VLAN_TAG='$VLAN_TAG' должен быть 1..4094 или пустым"
  fi
  case "$BLOCK_AAAA" in yes|no) ;; *) fail "BLOCK_AAAA должен быть yes или no" ;; esac
  case "$FILTER_PROFILE" in default|security-only) ;; *) fail "FILTER_PROFILE должен быть default или security-only" ;; esac
  case "$ENABLE_LAN_ZONE" in yes|no) ;; *) fail "ENABLE_LAN_ZONE должен быть yes или no" ;; esac
  case "$INSTALL_ZABBIX_AGENT" in yes|no) ;; *) fail "INSTALL_ZABBIX_AGENT должен быть yes или no" ;; esac
  validate_zabbix_servers ZABBIX_SERVER "$ZABBIX_SERVER"
  validate_zabbix_servers ZABBIX_SERVER_ACTIVE "$ZABBIX_SERVER_ACTIVE"
  if [[ $INSTALL_ZABBIX_AGENT == yes && ${ZABBIX_SERVER_ACTIVE:-$ZABBIX_SERVER} == */* ]]; then
    fail "ZABBIX_SERVER_ACTIVE: укажите адрес сервера активных проверок без CIDR"
  fi
  case "$INSTALL_MCP" in yes|no) ;; *) fail "INSTALL_MCP должен быть yes или no" ;; esac
  [[ $MCP_VERSION == latest || $MCP_VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$ ]] \
    || fail "MCP_VERSION должен быть latest или vX.Y.Z"
  [[ -n $MCP_LISTEN && $MCP_LISTEN =~ ^[]A-Za-z0-9._:/[-]+$ ]] \
    || fail "MCP_LISTEN содержит недопустимые символы"
  if [[ $INSTALL_MCP == yes && $MCP_LISTEN != /* && $MCP_LISTEN != unix://?* ]]; then
    local listen_re='^([A-Za-z0-9._-]*|\[[0-9A-Fa-f:.]+\]):([1-9][0-9]{0,4})$'
    [[ $MCP_LISTEN =~ $listen_re ]] && [ "${BASH_REMATCH[2]}" -le 65535 ] \
      || fail "MCP_LISTEN требует host:port с портом 1–65535 или путь Unix-сокета"
  fi
  validate_zabbix_servers MCP_ACL "$MCP_ACL"
  [ -n "$MCP_ACL" ] || fail "MCP_ACL не должен быть пустым"
  # После проверки пробелы допустимы только по краям элементов.
  MCP_ACL=${MCP_ACL//[[:blank:]]/}
  if [ -n "$ZABBIX_HOSTNAME" ]; then
    [[ $ZABBIX_HOSTNAME != *$'\n'* && $ZABBIX_HOSTNAME != *$'\r'* ]] \
      || fail "ZABBIX_HOSTNAME должен быть в одной строке"
    [[ $ZABBIX_HOSTNAME != *CHANGE_ME* && $ZABBIX_HOSTNAME != *'#'* ]] \
      || fail "ZABBIX_HOSTNAME содержит недопустимую строку"
    [[ $ZABBIX_HOSTNAME =~ ^[A-Za-z0-9][A-Za-z0-9._\ -]{0,127}$ ]] \
      || fail "ZABBIX_HOSTNAME='$ZABBIX_HOSTNAME' — недопустимое имя узла Zabbix"
  fi
  [[ $MOSDNS_VERSION == latest || $MOSDNS_VERSION =~ ^v5\.[0-9]+\.[0-9]+$ ]] \
    || fail "MOSDNS_VERSION должен быть latest или v5.X.Y"
  validate_local_upstream_list LOCAL_DNS "$LOCAL_DNS" 1
  validate_local_upstream_list ROUTER_DNS "$ROUTER_DNS" 0
  [[ $PTR_NETS != *$'\n'* && $PTR_NETS != *$'\r'* ]] || fail "PTR_NETS должен быть в одной строке"
  IFS=$' \t' read -r -a ptr_nets_list <<< "$PTR_NETS"
  for d in "${ptr_nets_list[@]}"; do
    [ -n "$d" ] || continue
    is_ipv4_cidr "$d" || fail "PTR_NETS: '$d' — ожидается CIDR IPv4"
  done
  case "$ALPINE_ARCH" in
    x86_64|aarch64) ;;
    *) fail "ALPINE_ARCH должен быть x86_64 или aarch64" ;;
  esac
  case "$PVE_FIREWALL" in
    yes|no) ;;
    *) fail "PVE_FIREWALL должен быть yes или no" ;;
  esac
  validate_fw_cidrs PVE_FIREWALL_DNS_CIDRS "$PVE_FIREWALL_DNS_CIDRS"
  validate_fw_cidrs PVE_FIREWALL_ADMIN_CIDRS "$PVE_FIREWALL_ADMIN_CIDRS"
  validate_fw_cidrs PVE_FIREWALL_ZABBIX_CIDRS "$PVE_FIREWALL_ZABBIX_CIDRS"
  validate_fw_cidrs PVE_FIREWALL_MCP_CIDRS "$PVE_FIREWALL_MCP_CIDRS"
  if [ "$PVE_FIREWALL" = yes ] && [ -z "${PVE_FIREWALL_DNS_CIDRS:-}" ] && [ -z "${PTR_NETS:-}" ]; then
    fail "для PVE_FIREWALL=yes задайте PVE_FIREWALL_DNS_CIDRS или PTR_NETS"
  fi
  case "$DOCKER_NETWORK" in
    macvlan|bridge) ;;
    *) fail "DOCKER_NETWORK должен быть macvlan или bridge" ;;
  esac
  case "$MOSDNS_APPLY_PARAMS" in
    once|always|never) ;;
    *) fail "MOSDNS_APPLY_PARAMS должен быть once, always или never" ;;
  esac
  [[ $UPDATE_LISTS_INTERVAL =~ ^[0-9]+$ ]] || fail "UPDATE_LISTS_INTERVAL должен быть числом секунд"
  if [ -n "$DOCKER_PUBLISH_IP" ]; then
    is_ipv4 "$DOCKER_PUBLISH_IP" || fail "DOCKER_PUBLISH_IP='$DOCKER_PUBLISH_IP' не похож на IPv4-адрес"
  fi
  if [ -n "$DOCKER_PARENT" ]; then
    [[ $DOCKER_PARENT =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]] || fail "недопустимое имя интерфейса DOCKER_PARENT"
  fi
  if [ -n "$DOCKER_SUBNET" ]; then
    is_ipv4_cidr "$DOCKER_SUBNET" || fail "DOCKER_SUBNET='$DOCKER_SUBNET' — ожидается CIDR IPv4"
  fi
  if [ -n "$DOCKER_IP_RANGE" ]; then
    is_ipv4_cidr "$DOCKER_IP_RANGE" || fail "DOCKER_IP_RANGE='$DOCKER_IP_RANGE' — ожидается CIDR IPv4"
  fi
}

# is_ipv4_cidr SPEC — IPv4-адрес и префикс 0..32.
is_ipv4_cidr() {
  local spec=$1 ip prefix
  [[ $spec =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/(0|[1-9][0-9]?)$ ]] || return 1
  ip=${BASH_REMATCH[1]}
  prefix=${BASH_REMATCH[2]}
  is_ipv4 "$ip" || return 1
  [ "$prefix" -le 32 ]
}

is_vmid() { [[ $1 =~ ^[1-9][0-9]{2,8}$ ]]; }

validate_local_upstream_list() {
  local name=$1 raw=$2 required=$3 d n=0
  [[ $raw != *$'\n'* && $raw != *$'\r'* ]] || fail "$name должен быть в одной строке"
  local -a items
  IFS=$' \t' read -r -a items <<< "$raw"
  for d in "${items[@]}"; do
    [ -n "$d" ] || continue
    n=$((n + 1))
    if [[ $d == tcp://* ]]; then d=${d#tcp://}; fi
    is_ipv4 "$d" || fail "$name: '$d' — ожидается IPv4-адрес (или tcp://IPv4)"
  done
  [ "$required" -eq 0 ] || [ "$n" -ge 1 ] || fail "$name пуст"
}

validate_zabbix_servers() {
  local name=$1 raw=$2 tok
  [ -n "$raw" ] || return 0
  [[ $raw != *$'\n'* && $raw != *$'\r'* && $raw != *'#'* ]] \
    || fail "$name должен быть списком адресов в одной строке без #"
  [[ $raw != *CHANGE_ME* ]] || fail "$name не должен содержать CHANGE_ME"
  # read -a отбрасывает пустой элемент после последнего разделителя.
  [[ $raw != *, ]] || fail "$name содержит пустой элемент"
  local IFS=,
  local -a tokens
  read -r -a tokens <<< "$raw"
  [ "${#tokens[@]}" -ge 1 ] || fail "$name пуст"
  for tok in "${tokens[@]}"; do
    if [[ $name == MCP_ACL && $tok =~ ^[[:blank:]]*([^[:blank:]]+)[[:blank:]]*$ ]]; then
      tok=${BASH_REMATCH[1]}
    fi
    [ -n "$tok" ] || fail "$name содержит пустой элемент"
    if [[ $tok =~ /(0+|0\.0\.0\.0)$ ]]; then
      fail "$name: $tok открывает доступ всем узлам"
    fi
    [[ $tok =~ ^[A-Za-z0-9.:_/-]{1,253}$ ]] || fail "$name: недопустимый адрес '$tok'"
  done
}

validate_fw_cidrs() {
  local name=$1 raw=$2 cleaned tok
  [ -n "$raw" ] || return 0
  [[ $raw != *$'\n'* && $raw != *$'\r'* && $raw != *'#'* ]] \
    || fail "$name должен быть в одной строке без #"
  cleaned=${raw//,/ }
  local -a items
  IFS=$' \t' read -r -a items <<< "$cleaned"
  for tok in "${items[@]}"; do
    [ -n "$tok" ] || continue
    case "$tok" in
      0.0.0.0/0|::/0|*/0) fail "$name: $tok открывает доступ всем узлам" ;;
    esac
    if [[ $tok == */* ]]; then
      is_ipv4_cidr "$tok" || fail "$name: '$tok' — ожидается IPv4 или CIDR IPv4"
    else
      is_ipv4 "$tok" || fail "$name: '$tok' — ожидается IPv4 или CIDR IPv4"
    fi
  done
}

# read_pubkey — печатает тип и данные ключа без произвольного комментария.
read_pubkey() {
  local f=$SSH_PUBKEY_FILE key
  [ -r "$f" ] || fail "файл публичного ключа не найден: $f (задайте SSH_PUBKEY_FILE или --ssh-key-file)"
  if grep -q 'PRIVATE KEY' "$f"; then
    fail "$f содержит ПРИВАТНЫЙ ключ; нужен файл *.pub"
  fi
  key=$(awk '$1 ~ /^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)$/ &&
             $2 ~ /^[A-Za-z0-9+\/]+=*\r?$/ { sub(/\r$/, "", $2); print $1, $2; exit }' "$f")
  [ -n "$key" ] || fail "в $f не найден публичный ключ OpenSSH"
  printf '%s' "$key"
}

# Передаём вычисленные на хосте параметры без повторного чтения params.env.
render_vm_user_data() {
  local args=()
  [ "$#" -eq 0 ] || args=(--out "$1")
  VM_HOSTNAME="$VM_HOSTNAME" VM_IP="$VM_IP" GATEWAY="$GATEWAY" SSH_PUBKEY_FILE="$SSH_PUBKEY_FILE" \
    VM_NAMESERVER="$VM_NAMESERVER" SEARCH_DOMAIN="$SEARCH_DOMAIN" \
    MOSDNS_VERSION="$MOSDNS_VERSION" LOCAL_DNS="$LOCAL_DNS" ROUTER_DNS="$ROUTER_DNS" PTR_NETS="$PTR_NETS" \
    BLOCK_AAAA="$BLOCK_AAAA" FILTER_PROFILE="$FILTER_PROFILE" ENABLE_LAN_ZONE="$ENABLE_LAN_ZONE" HOSTS_FILE="$HOSTS_FILE" \
    INSTALL_ZABBIX_AGENT="$INSTALL_ZABBIX_AGENT" ZABBIX_SERVER="$ZABBIX_SERVER" \
    ZABBIX_SERVER_ACTIVE="$ZABBIX_SERVER_ACTIVE" ZABBIX_HOSTNAME="$ZABBIX_HOSTNAME" \
    INSTALL_MCP="$INSTALL_MCP" MCP_VERSION="$MCP_VERSION" MCP_LISTEN="$MCP_LISTEN" MCP_ACL="$MCP_ACL" \
    "$PVE_KIT_ROOT/lib/render-user-data.sh" --params /dev/null "${args[@]}"
}

# Готовим файл рядом с конечным сниппетом, чтобы опубликовать его одной операцией переименования.
stage_vm_user_data() {
  local snippet_name=$1 snippet_dir
  SNIPPET_PATH=$(pvesm path "$SNIPPET_STORAGE:snippets/$snippet_name") \
    || fail "не удалось определить путь к сниппету $snippet_name"
  [[ $SNIPPET_PATH == /* ]] || fail "pvesm не вернул абсолютный путь к сниппету"
  [ ! -d "$SNIPPET_PATH" ] || fail "путь сниппета указывает на каталог: $SNIPPET_PATH"
  snippet_dir=$(dirname -- "$SNIPPET_PATH")
  mkdir -p -- "$snippet_dir"
  STAGED_SNIPPET=$(mktemp -- "$snippet_dir/.mosdns-stage.XXXXXXXX")
  trap 'rm -f -- "$STAGED_SNIPPET"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  render_vm_user_data "$STAGED_SNIPPET"
}

publish_vm_user_data() {
  mv -fT -- "$STAGED_SNIPPET" "$SNIPPET_PATH"
  trap - EXIT
}

# ---- запуск команд PVE с поддержкой --dry-run -----------------------------------
DRY_RUN=${DRY_RUN:-0}

# run CMD... — выполняет команду или (при DRY_RUN=1) только печатает её.
run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

# parse_common_flag NAME VALUE — применяет флаг --NAME VALUE к переменной параметра; 0, если флаг распознан.
parse_common_flag() {
  case "$1" in
    --params) PARAMS_FILE=$2 ;;
    --vmid) VMID=$2 ;;
    --storage) STORAGE=$2 ;;
    --snippet-storage) SNIPPET_STORAGE=$2 ;;
    --bridge) BRIDGE=$2 ;;
    --vlan) VLAN_TAG=$2 ;;
    --ip) VM_IP=$2 ;;
    --cidr) VM_CIDR=$2 ;;
    --gw) GATEWAY=$2 ;;
    --hostname) VM_HOSTNAME=$2 ;;
    --nameserver) VM_NAMESERVER=$2 ;;
    --ssh-key-file) SSH_PUBKEY_FILE=$2 ;;
    --mosdns-version) MOSDNS_VERSION=$2 ;;
    --alpine-arch) ALPINE_ARCH=$2 ;;
    --local-dns) LOCAL_DNS=$2 ;;
    --router-dns) ROUTER_DNS=$2 ;;
    --block-aaaa) BLOCK_AAAA=$2 ;;
    --filter-profile) FILTER_PROFILE=$2 ;;
    --lan-zone) ENABLE_LAN_ZONE=$2 ;;
    --hosts-file) HOSTS_FILE=$2 ;;
    --install-zabbix-agent) INSTALL_ZABBIX_AGENT=$2 ;;
    --zabbix-server) ZABBIX_SERVER=$2 ;;
    --zabbix-server-active) ZABBIX_SERVER_ACTIVE=$2 ;;
    --zabbix-hostname) ZABBIX_HOSTNAME=$2 ;;
    --install-mcp) INSTALL_MCP=$2 ;;
    --mcp-version) MCP_VERSION=$2 ;;
    --mcp-listen) MCP_LISTEN=$2 ;;
    --mcp-acl) MCP_ACL=$2 ;;
    --pve-firewall) PVE_FIREWALL=$2 ;;
    --pve-firewall-dns-cidrs) PVE_FIREWALL_DNS_CIDRS=$2 ;;
    --pve-firewall-admin-cidrs) PVE_FIREWALL_ADMIN_CIDRS=$2 ;;
    --pve-firewall-zabbix-cidrs) PVE_FIREWALL_ZABBIX_CIDRS=$2 ;;
    --pve-firewall-mcp-cidrs) PVE_FIREWALL_MCP_CIDRS=$2 ;;
    *) return 1 ;;
  esac
}
