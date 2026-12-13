#!/bin/bash
# Собирает cloud-init user-data (snippet для PVE) из cloud-init/user-data.yaml.tpl и файлов комплекта.
# Файлы встраиваются в write_files (base64), поэтому снимок самодостаточен.
#
# Использование:
#   lib/render-user-data.sh [--out FILE] [--params FILE] [--hostname NAME] [--ip IP] [--gw IP] [--ssh-key-file FILE]
# Без --out результат печатается в stdout. Параметры — см. params.env.example.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export PVE_KIT_ROOT=$ROOT
# shellcheck source=lib/host-common.sh
source "$ROOT/lib/host-common.sh"

OUT=
while [ $# -gt 0 ]; do
  case "$1" in
    --out) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; OUT=$2; shift 2 ;;
    --params) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; PARAMS_FILE=$2; shift 2 ;;
    --filter-profile) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; FILTER_PROFILE=$2; shift 2 ;;
    --hostname) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; VM_HOSTNAME=$2; shift 2 ;;
    --ip) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; VM_IP=$2; shift 2 ;;
    --gw) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; GATEWAY=$2; shift 2 ;;
    --ssh-key-file) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; SSH_PUBKEY_FILE=$2; shift 2 ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) fail "неизвестный аргумент: $1" ;;
  esac
done

need base64 sed awk python3
load_params
validate_params
PUBKEY=$(read_pubkey)

TMP=$(mktemp -d)
output_tmp=
cleanup() {
  rm -rf "$TMP"
  if [ -n "$output_tmp" ]; then rm -f -- "$output_tmp"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
STAGE=$TMP/stage
mkdir -p "$STAGE"

# ---- файлы, зависящие от параметров ----------------------------------------
hosts_src=${HOSTS_FILE:-$ROOT/mosdns/hosts-home.txt}
[ -r "$hosts_src" ] || fail "нет файла hosts: $hosts_src"
# dns.home.arpa нужен для проверки готовности на адресе нового гостя.
python3 -B -X utf8 "$ROOT/vm/mosdns_kit.py" render-hosts-home "$hosts_src" "$VM_IP" "$GATEWAY" > "$STAGE/hosts-home.txt"
cp "$ROOT/mosdns/local-zones.txt" "$STAGE/local-zones.txt"
sed -i 's/\r$//' "$STAGE/local-zones.txt"
# Идентичность самого экземпляра всегда задаётся в generated/hosts-node.txt, чтобы hosts-home.txt можно было
# синхронизировать между Primary и Secondary без перезаписи имени/IP узла.
{
  echo "# Узловые имена экземпляра $VM_HOSTNAME ($VM_IP). Перегенерируется render-user-data.sh."
  echo "dns.home.arpa $VM_IP"
  if [ "$VM_HOSTNAME" != dns ]; then
    echo "$VM_HOSTNAME.home.arpa $VM_IP"
  fi
  echo "#lan: dns.lan $VM_IP"
  if [ "$VM_HOSTNAME" != dns ]; then
    echo "#lan: $VM_HOSTNAME.lan $VM_IP"
  fi
} > "$STAGE/hosts-node.txt"
if [ "$ENABLE_LAN_ZONE" = yes ]; then
  sed -i -E 's/^#lan: (.*)$/\1 #lan/' "$STAGE/hosts-home.txt" "$STAGE/hosts-node.txt" "$STAGE/local-zones.txt"
fi

IFS=$' \t' read -r -a ptr_nets_list <<< "$PTR_NETS"
{
  echo "# Сети, PTR-запросы которых mosdns отвечает сам (из generated/ptr-home.txt, строится"
  echo "# из hosts-home.txt командой mosdns-ctl gen-ptr). Нет записи -> NXDOMAIN."
  for n in "${ptr_nets_list[@]}"; do
    [ -n "$n" ] && echo "$n"
  done
} > "$STAGE/ptr-nets.txt"

IFS=$' \t' read -r -a local_dns_list <<< "$LOCAL_DNS"
{
  echo "# Локальные резолверы для российских доменов (сгенерировано из LOCAL_DNS)."
  echo "plugins:"
  echo "  - tag: forward_local"
  echo "    type: forward"
  echo "    args:"
  n=${#local_dns_list[@]}
  conc=2
  [ "$n" -ge 2 ] || conc=1
  echo "      concurrent: $conc"
  echo "      upstreams:"
  i=0
  for d in "${local_dns_list[@]}"; do
    [ -n "$d" ] || continue
    i=$((i + 1))
    echo "        - tag: local_$i"
    echo "          addr: $d"
  done
} > "$STAGE/forward-local.yaml"

router_dns_src=${ROUTER_DNS:-}
if [ -z "$router_dns_src" ]; then
  router_dns_src=${local_dns_list[0]}
fi
IFS=$' \t' read -r -a router_dns_list <<< "$router_dns_src"
{
  echo "# Резолвер роутера для частных PTR (RFC 1918), сгенерировано из ROUTER_DNS / первого LOCAL_DNS."
  echo "plugins:"
  echo "  - tag: forward_router"
  echo "    type: forward"
  echo "    args:"
  n_r=0
  for d in "${router_dns_list[@]}"; do
    [ -n "$d" ] && n_r=$((n_r + 1))
  done
  if [ "$n_r" -ge 2 ]; then
    echo "      concurrent: 2"
  fi
  echo "      upstreams:"
  i=0
  for d in "${router_dns_list[@]}"; do
    [ -n "$d" ] || continue
    i=$((i + 1))
    echo "        - tag: router_$i"
    echo "          addr: $d"
  done
} > "$STAGE/forward-router.yaml"

if [ "$BLOCK_AAAA" = yes ]; then
  cp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$STAGE/aaaa-policy.yaml"
else
  cp "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" "$STAGE/aaaa-policy.yaml"
fi

# ---- write_files ------------------------------------------------------------
WF=$TMP/write_files.yaml
: > "$WF"
add_file() { # add_file ИСТОЧНИК НАЗНАЧЕНИЕ РЕЖИМ
  local src=$1 dest=$2 mode=$3 encoded
  [ -r "$src" ] || fail "нет файла комплекта: $src"
  encoded=$(base64 < "$src" | tr -d '\r\n')
  {
    printf '  - path: %s\n' "$dest"
    printf "    owner: root:root\n"
    printf "    permissions: '%s'\n" "$mode"
    printf '    encoding: b64\n'
    printf "    content: '%s'\n" "$encoded"
  } >> "$WF"
}

add_file "$ROOT/config.yaml" /etc/mosdns/config.yaml 0644
add_file "$STAGE/forward-local.yaml" /etc/mosdns/conf.d/forward-local.yaml 0644
add_file "$STAGE/forward-router.yaml" /etc/mosdns/conf.d/forward-router.yaml 0644
add_file "$ROOT/mosdns/conf.d/forward-foreign.yaml" /etc/mosdns/conf.d/forward-foreign.yaml 0644
add_file "$ROOT/mosdns/conf.d/forward-ad.yaml" /etc/mosdns/conf.d/forward-ad.yaml 0644
add_file "$STAGE/aaaa-policy.yaml" /etc/mosdns/conf.d/aaaa-policy.yaml 0644
add_file "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" /etc/mosdns/conf.d/aaaa-policy.pass.yaml 0644
add_file "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" /etc/mosdns/conf.d/aaaa-policy.block.yaml 0644
add_file "$STAGE/hosts-home.txt" /etc/mosdns/hosts-home.txt 0644
add_file "$STAGE/hosts-node.txt" /etc/mosdns/generated/hosts-node.txt 0644
add_file "$STAGE/local-zones.txt" /etc/mosdns/local-zones.txt 0644
add_file "$STAGE/ptr-nets.txt" /etc/mosdns/ptr-nets.txt 0644
for f in allow-domains ads-exceptions bogus-ips extra-allow extra-block extra-ru force-block hosts-override lan-clients local-records private-nets ad-zones; do
  add_file "$ROOT/mosdns/$f.txt" "/etc/mosdns/$f.txt" 0644
done
update_conf=$ROOT/mosdns/update-lists.conf
ads_list=$ROOT/mosdns/lists/ads-domains.txt
if [ "$FILTER_PROFILE" = security-only ]; then
  update_conf=$ROOT/mosdns/update-lists.security-only.conf
  # До первой удачной загрузки списков статус тоже должен отражать выбранный режим.
  ads_list=$STAGE/ads-domains.txt
  printf '# ADS_FILTER=off\n' > "$ads_list"
fi
add_file "$update_conf" /etc/mosdns/update-lists.conf 0644
for f in ru-domains ads-domains geoip-ru threat-domains threat-ips; do
  src_list=$ROOT/mosdns/lists/$f.txt
  if [ "$f" = ads-domains ]; then src_list=$ads_list; fi
  add_file "$src_list" "/etc/mosdns/lists/$f.txt" 0644
done
add_file "$ROOT/vm/common.sh" /usr/local/lib/mosdns/common.sh 0644
add_file "$ROOT/vm/mosdns_kit.py" /usr/local/lib/mosdns/mosdns_kit.py 0644
add_file "$ROOT/mosdns/mosdns-release.sha256" /usr/local/lib/mosdns/mosdns-release.sha256 0644
python3 -B -X utf8 "$ROOT/vm/mosdns_kit.py" stock-manifest write "$ROOT" "$STAGE/stock-manifest.sha256" \
  config.yaml mosdns/conf.d/forward-foreign.yaml mosdns/allow-domains.txt
# Нормализуем пути относительно /etc/mosdns: config.yaml, conf.d/forward-foreign.yaml, allow-domains.txt
sed -i 's|  mosdns/|  |g' "$STAGE/stock-manifest.sha256"
add_file "$STAGE/stock-manifest.sha256" /etc/mosdns/.stock-manifest.sha256 0644
add_file "$ROOT/vm/prepare-cache.py" /usr/local/lib/mosdns/prepare-cache.py 0644
add_file "$ROOT/vm/start-mosdns.py" /usr/local/lib/mosdns/start-mosdns.py 0644
add_file "$ROOT/vm/explain-domain.py" /usr/local/lib/mosdns/explain-domain.py 0644
add_file "$ROOT/vm/flatten-dlc.py" /usr/local/lib/mosdns/flatten-dlc.py 0644
add_file "$ROOT/vm/threat-feeds.py" /usr/local/lib/mosdns/threat-feeds.py 0644
add_file "$ROOT/vm/inco-enterprise-ca.pem" /usr/local/lib/mosdns/inco-enterprise-ca.pem 0644
add_file "$ROOT/vm/install-mosdns.sh" /usr/local/sbin/mosdns-install 0755
add_file "$ROOT/vm/mosdns-ctl.sh" /usr/local/sbin/mosdns-ctl 0755
add_file "$ROOT/vm/firstboot.sh" /usr/local/sbin/mosdns-firstboot 0755
add_file "$ROOT/vm/upgrade-kit.sh" /usr/local/sbin/mosdns-upgrade 0755
add_file "$ROOT/update-lists.sh" /usr/local/sbin/mosdns-update-lists 0755
add_file "$ROOT/vm/openrc-mosdns" /etc/init.d/mosdns 0755
add_file "$ROOT/vm/confd-mosdns" /etc/conf.d/mosdns 0644
add_file "$ROOT/vm/sysctl-mosdns.conf" /etc/sysctl.d/90-mosdns.conf 0644
add_file "$ROOT/vm/logrotate-mosdns" /etc/logrotate.d/mosdns 0644
add_file "$ROOT/vm/periodic-mosdns-update-lists" /etc/periodic/daily/mosdns-update-lists 0755
if [ "$INSTALL_ZABBIX_AGENT" = yes ]; then
  zabbix_conf=$ROOT/zabbix/zabbix_agent2.d/mosdns.conf
  [ -r "$zabbix_conf" ] || fail "нет файла $zabbix_conf"
  zbx_server=$ZABBIX_SERVER
  zbx_active=${ZABBIX_SERVER_ACTIVE:-$ZABBIX_SERVER}
  zbx_host=$ZABBIX_HOSTNAME
  awk -v srv="$zbx_server" -v act="$zbx_active" -v host="$zbx_host" '
    { sub(/\r$/, "") }
    srv != "" && /^Server=CHANGE_ME[[:space:]]*$/ { print "Server=" srv; next }
    act != "" && /^ServerActive=CHANGE_ME[[:space:]]*$/ { print "ServerActive=" act; next }
    host != "" && /^HostnameItem=system\.hostname[[:space:]]*$/ { print "Hostname=" host; next }
    { print }
  ' "$zabbix_conf" > "$STAGE/zabbix-mosdns.conf"
  add_file "$STAGE/zabbix-mosdns.conf" /etc/zabbix/zabbix_agent2.d/mosdns.conf 0644
  add_file "$ROOT/zabbix/libexec/mosdns-metrics.sh" /usr/local/libexec/mosdns-metrics.sh 0755
  add_file "$ROOT/zabbix/install-agent.sh" /usr/local/sbin/mosdns-zabbix-install 0755
fi
if [ "$INSTALL_MCP" = yes ]; then
  add_file "$ROOT/vm/install-mcp.sh" /usr/local/sbin/mosdns-mcp-install 0755
  add_file "$ROOT/mcp/scripts/gen-self-signed-cert.sh" /usr/local/libexec/mosdns-mcp-gen-cert 0755
  add_file "$ROOT/mcp/openrc/mosdns-mcp" /etc/init.d/mosdns-mcp 0755
  add_file "$ROOT/mcp/logrotate-mosdns-mcp" /etc/logrotate.d/mosdns-mcp 0644
  add_file "$ROOT/mcp/mosdns-mcp.env.example" /usr/local/share/mosdns-mcp/mosdns-mcp.env.example 0644
fi

# ---- подстановка в шаблон ----------------------------------------------------
render() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '@@WRITE_FILES@@') cat "$WF" ;;
      '@@ZABBIX_RUNCMD@@')
        if [ "$INSTALL_ZABBIX_AGENT" = yes ]; then
          printf '  - [ /usr/local/sbin/mosdns-zabbix-install ]\n'
        fi
        ;;
      '@@MCP_PACKAGES@@')
        if [ "$INSTALL_MCP" = yes ]; then
          printf '  - openssl\n'
        fi
        ;;
      '@@MCP_RUNCMD@@')
        if [ "$INSTALL_MCP" = yes ]; then
          printf "  - [ /usr/local/sbin/mosdns-mcp-install, --version, '%s', --listen, '%s', --acl, '%s' ]\n" \
            "$MCP_VERSION" "$MCP_LISTEN" "$MCP_ACL"
        fi
        ;;
      '@@RESOLV_SEARCH_DOMAINS@@')
        if [ "${#RESOLVER_SEARCH_DOMAINS[@]}" -gt 0 ]; then
          printf '  searchdomains:\n'
          printf "    - '%s'\n" "${RESOLVER_SEARCH_DOMAINS[@]}"
        fi ;;
      *)
        line=${line//@@HOSTNAME@@/$VM_HOSTNAME}
        line=${line//@@MOSDNS_VERSION@@/$MOSDNS_VERSION}
        line=${line//@@VM_NAMESERVER@@/$VM_NAMESERVER}
        if [[ $line == *@@SSH_PUBKEY@@* ]]; then
          line=${line//@@SSH_PUBKEY@@/$PUBKEY}
        fi
        printf '%s\n' "$line"
        ;;
    esac
  done < "$ROOT/cloud-init/user-data.yaml.tpl"
}

if [ -n "$OUT" ]; then
  [ ! -d "$OUT" ] || fail "путь user-data указывает на каталог: $OUT"
  output_tmp=$(mktemp -- "$(dirname -- "$OUT")/.mosdns-user-data.XXXXXX")
  render > "$output_tmp"
  mv -fT -- "$output_tmp" "$OUT"
  msg "user-data записан: $OUT ($(wc -c < "$OUT") байт)"
else
  render
fi
