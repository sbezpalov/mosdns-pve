# shellcheck shell=bash
# Генерация и атомарная запись профиля Proxmox VE Firewall (/etc/pve/firewall/<vmid>.fw).
# Подключается через `source lib/pve-firewall.sh`.

_pve_fw_valid_v4_or_cidr() {
  local tok=$1 o prefix ip
  case "$tok" in
    ''|*'#'*|*$'\n'*|*$'\r'*|'0.0.0.0/0'|'::/0'|*/0) return 1 ;;
  esac
  if [[ $tok == */* ]]; then
    [[ $tok =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/([1-9][0-9]?)$ ]] || return 1
    ip=${BASH_REMATCH[1]}
    prefix=${BASH_REMATCH[2]}
    [ "$prefix" -ge 1 ] && [ "$prefix" -le 32 ] || return 1
  else
    ip=$tok
  fi
  [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  local IFS=.
  for o in $ip; do
    [[ $o =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$o" -le 255 ] || return 1
  done
}

_pve_fw_collect_v4() {
  local raw=${1//,/ } tok
  local -a items=()
  IFS=$' \t' read -r -a items <<< "$raw"
  for tok in "${items[@]}"; do
    [ -n "$tok" ] || continue
    _pve_fw_valid_v4_or_cidr "$tok" || continue
    printf '%s\n' "$tok"
  done
}

_pve_fw_strict_cidrs() {
  local name=$1 raw=${2//,/ } tok out=()
  local -a items=()
  IFS=$' \t' read -r -a items <<< "$raw"
  for tok in "${items[@]}"; do
    [ -n "$tok" ] || continue
    case "$tok" in
      0.0.0.0/0|::/0|*/0) printf 'ОШИБКА: %s: %s открывает доступ всем узлам\n' "$name" "$tok" >&2; return 1 ;;
    esac
    _pve_fw_valid_v4_or_cidr "$tok" || {
      printf 'ОШИБКА: %s содержит недопустимый адрес/CIDR: %s\n' "$name" "$tok" >&2
      return 1
    }
    out+=("$tok")
  done
  [ "${#out[@]}" -eq 0 ] || printf '%s\n' "${out[@]}"
}

_pve_fw_mcp_tcp_port() {
  local listen=${MCP_LISTEN:-127.0.0.1:8765} host port
  case "$listen" in
    /*|unix://*|'') return 1 ;;
  esac
  [[ $listen == *:* ]] || return 1
  port=${listen##*:}
  host=${listen%:*}
  host=${host#[}
  host=${host%]}
  case "${host,,}" in
    '::1'|'localhost') return 1 ;;
    127.*) if [[ $host != */* ]] && _pve_fw_valid_v4_or_cidr "$host"; then return 1; fi ;;
  esac
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ] || {
    printf 'ОШИБКА: некорректный TCP-порт MCP_LISTEN (%s)\n' "$listen" >&2
    return 2
  }
  if [ "$port" -eq 9099 ]; then
    printf 'ОШИБКА: порт 9099 (API mosdns) не может открываться в PVE Firewall\n' >&2
    return 2
  fi
  printf '%s\n' "$port"
}

render_pve_firewall_rules() {
  local dns_raw=${PVE_FIREWALL_DNS_CIDRS:-${PTR_NETS:-}}
  local admin_raw=${PVE_FIREWALL_ADMIN_CIDRS:-$dns_raw}
  local _out=''
  local -a dns_cidrs=() admin_cidrs=() zabbix_cidrs=() mcp_cidrs=()
  _out=$(_pve_fw_strict_cidrs PVE_FIREWALL_DNS_CIDRS "$dns_raw") || return 1
  [ -z "$_out" ] || mapfile -t dns_cidrs <<< "$_out"
  [ "${#dns_cidrs[@]}" -ge 1 ] || {
    printf 'ОШИБКА: для PVE Firewall не задана ни одна клиентская подсеть DNS\n' >&2
    return 1
  }
  _out=$(_pve_fw_strict_cidrs PVE_FIREWALL_ADMIN_CIDRS "$admin_raw") || return 1
  [ -z "$_out" ] || mapfile -t admin_cidrs <<< "$_out"
  [ "${#admin_cidrs[@]}" -ge 1 ] || {
    printf 'ОШИБКА: для PVE Firewall не задана ни одна подсеть SSH\n' >&2
    return 1
  }

  if [ -n "${PVE_FIREWALL_ZABBIX_CIDRS:-}" ]; then
    _out=$(_pve_fw_strict_cidrs PVE_FIREWALL_ZABBIX_CIDRS "$PVE_FIREWALL_ZABBIX_CIDRS") || return 1
    [ -z "$_out" ] || mapfile -t zabbix_cidrs <<< "$_out"
  elif [ "${INSTALL_ZABBIX_AGENT:-no}" = yes ] && [ -n "${ZABBIX_SERVER:-}" ]; then
    _out=$(_pve_fw_collect_v4 "$ZABBIX_SERVER")
    [ -z "$_out" ] || mapfile -t zabbix_cidrs <<< "$_out"
  fi

  local mcp_port='' rc=0
  if [ "${INSTALL_MCP:-no}" = yes ]; then
    mcp_port=$(_pve_fw_mcp_tcp_port) || rc=$?
    [ "$rc" -ne 2 ] || return 1
    if [ -n "$mcp_port" ]; then
      if [ -n "${PVE_FIREWALL_MCP_CIDRS:-}" ]; then
        _out=$(_pve_fw_strict_cidrs PVE_FIREWALL_MCP_CIDRS "$PVE_FIREWALL_MCP_CIDRS") || return 1
        [ -z "$_out" ] || mapfile -t mcp_cidrs <<< "$_out"
      elif [ -n "${MCP_ACL:-}" ]; then
        _out=$(_pve_fw_collect_v4 "$MCP_ACL")
        [ -z "$_out" ] || mapfile -t mcp_cidrs <<< "$_out"
      fi
    fi
  fi

  local ipfilter_flag=0 ipfilter_ip=''
  if [ -n "${VM_IP:-}" ] && [[ $VM_IP != */* ]] && _pve_fw_valid_v4_or_cidr "$VM_IP"; then
    ipfilter_flag=1
    ipfilter_ip=$VM_IP
  fi

  cat <<HDR
[OPTIONS]

enable: 1
policy_in: DROP
policy_out: ACCEPT
ipfilter: $ipfilter_flag
ndp: 0

HDR
  if [ "$ipfilter_flag" -eq 1 ]; then
    cat <<IPSET
[IPSET ipfilter-net0]

$ipfilter_ip

IPSET
  fi
  cat <<'RULES'
[RULES]

IN ACCEPT -p icmp -log nolog
RULES
  local c
  for c in "${dns_cidrs[@]}"; do
    printf 'IN ACCEPT -p udp -dport 53 -source %s -log nolog\n' "$c"
    printf 'IN ACCEPT -p tcp -dport 53 -source %s -log nolog\n' "$c"
  done
  for c in "${admin_cidrs[@]}"; do
    printf 'IN ACCEPT -p tcp -dport 22 -source %s -log nolog\n' "$c"
  done
  for c in "${zabbix_cidrs[@]}"; do
    printf 'IN ACCEPT -p tcp -dport 10050 -source %s -log nolog\n' "$c"
  done
  if [ -n "$mcp_port" ]; then
    for c in "${mcp_cidrs[@]}"; do
      printf 'IN ACCEPT -p tcp -dport %s -source %s -log nolog\n' "$mcp_port" "$c"
    done
  fi
}

apply_pve_firewall() {
  local vmid=$1
  local fw_dir=${PVE_FIREWALL_DIR:-/etc/pve/firewall}
  local target="${fw_dir%/}/${vmid}.fw"
  local content
  content=$(render_pve_firewall_rules) || return 1
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '[dry-run] write %s (enable: 1, policy_in: DROP)\n' "$target"
    return 0
  fi
  [ ! -L "$fw_dir" ] || { printf 'ОШИБКА: каталог %s не должен быть симлинком\n' "$fw_dir" >&2; return 1; }
  [ ! -L "$target" ] || { printf 'ОШИБКА: файл %s не должен быть симлинком\n' "$target" >&2; return 1; }
  mkdir -p -- "$fw_dir" || return 1
  local tmp perm_ok=1
  case "$fw_dir" in
    /etc/pve|/etc/pve/*) perm_ok=0 ;;
  esac
  tmp=$(mktemp -- "${fw_dir%/}/.${vmid}.fw.XXXXXX") || return 1
  if ! printf '%s\n' "$content" > "$tmp" ||
    { [ "$perm_ok" -eq 1 ] && ! chmod 0640 "$tmp"; } ||
    ! mv -fT -- "$tmp" "$target"; then
    rm -f -- "$tmp"
    return 1
  fi
}
