#!/bin/bash
# Сборка и запуск варианта Docker. Параметры — тот же params.env, что у VM.
# Использование:
#   docker/mosdns-docker.sh render [--force] [--params FILE]
#   docker/mosdns-docker.sh config [--bridge] [--params FILE]
#   docker/mosdns-docker.sh up [--bridge|--macvlan] [--params FILE]
#   docker/mosdns-docker.sh down|logs [--params FILE]
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
fi

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export PVE_KIT_ROOT=$ROOT
# shellcheck source=lib/host-common.sh
source "$ROOT/lib/host-common.sh"

# ipv4_network IP PREFIX — сеть CIDR, в которую входит адрес.
ipv4_network() {
  local ip=$1 cidr=$2
  local IFS=.
  local a b c d ip_int mask net
  read -r a b c d <<< "$ip"
  ip_int=$(( (10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d ))
  if [ "$cidr" -eq 0 ]; then
    mask=0
  else
    mask=$(( (0xFFFFFFFF << (32 - cidr)) & 0xFFFFFFFF ))
  fi
  net=$(( ip_int & mask ))
  printf '%d.%d.%d.%d/%s\n' \
    $(( (net >> 24) & 255 )) \
    $(( (net >> 16) & 255 )) \
    $(( (net >> 8) & 255 )) \
    $(( net & 255 )) \
    "$cidr"
}

# ipv4_in_cidr IP CIDR — 0, если адрес входит в сеть.
ipv4_in_cidr() {
  local ip=$1 spec=$2 base prefix
  base=${spec%/*}
  prefix=${spec#*/}
  [ "$(ipv4_network "$ip" "$prefix")" = "$(ipv4_network "$base" "$prefix")" ]
}

derive_docker_network() {
  if [ -z "$DOCKER_PARENT" ]; then
    if [ -n "$VLAN_TAG" ]; then
      DOCKER_PARENT="${BRIDGE}.${VLAN_TAG}"
    else
      DOCKER_PARENT=$BRIDGE
    fi
  fi
  if [ -z "$DOCKER_SUBNET" ]; then
    DOCKER_SUBNET=$(ipv4_network "$VM_IP" "$VM_CIDR")
  fi
  if [ -z "$DOCKER_IP_RANGE" ]; then
    DOCKER_IP_RANGE="${VM_IP}/32"
  fi
  [[ $DOCKER_PARENT =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]] \
    || fail "недопустимое имя интерфейса DOCKER_PARENT=$DOCKER_PARENT"
  is_ipv4_cidr "$DOCKER_SUBNET" || fail "DOCKER_SUBNET='$DOCKER_SUBNET' — ожидается CIDR IPv4"
  is_ipv4_cidr "$DOCKER_IP_RANGE" || fail "DOCKER_IP_RANGE='$DOCKER_IP_RANGE' — ожидается CIDR IPv4"
  ipv4_in_cidr "$VM_IP" "$DOCKER_SUBNET" \
    || fail "VM_IP=$VM_IP не входит в DOCKER_SUBNET=$DOCKER_SUBNET"
  ipv4_in_cidr "$GATEWAY" "$DOCKER_SUBNET" \
    || fail "GATEWAY=$GATEWAY не входит в DOCKER_SUBNET=$DOCKER_SUBNET"
  [ "$VM_IP" != "$GATEWAY" ] || fail "VM_IP и GATEWAY совпадают"
  ipv4_in_cidr "$VM_IP" "$DOCKER_IP_RANGE" \
    || fail "VM_IP=$VM_IP не входит в DOCKER_IP_RANGE=$DOCKER_IP_RANGE"
}

data_root() {
  printf '%s\n' "${MOSDNS_DOCKER_DATA:-$ROOT/docker/data}"
}

compose_file() {
  if [ "$DOCKER_NETWORK" = bridge ]; then
    printf '%s\n' "$ROOT/docker/docker-compose.bridge.yml"
  else
    printf '%s\n' "$ROOT/docker/docker-compose.yml"
  fi
}

# Кавычки в значениях ломают env-файл Compose. Параметры DNS их не содержат.
quote_env() {
  case "$1" in
    *\"*) fail "значение параметра содержит кавычку: $1" ;;
    *\\*) fail "значение параметра содержит обратную косую черту: $1" ;;
    *$'\n'*|*$'\r'*) fail "значение параметра содержит перевод строки: $1" ;;
  esac
  printf '"%s"' "$1"
}

write_env() {
  local dest=$1 data
  data=$(data_root)
  MOSDNS_CONFIG_DIR=$data/config
  MOSDNS_LISTS_DIR=$data/lists
  MOSDNS_CACHE_DIR=$data/cache
  umask 077
  {
    printf 'VM_IP=%s\n' "$(quote_env "$VM_IP")"
    printf 'VM_CIDR=%s\n' "$(quote_env "$VM_CIDR")"
    printf 'GATEWAY=%s\n' "$(quote_env "$GATEWAY")"
    printf 'VM_NAMESERVER=%s\n' "$(quote_env "$VM_NAMESERVER")"
    printf 'LOCAL_DNS=%s\n' "$(quote_env "$LOCAL_DNS")"
    printf 'PTR_NETS=%s\n' "$(quote_env "$PTR_NETS")"
    printf 'BLOCK_AAAA=%s\n' "$(quote_env "$BLOCK_AAAA")"
    printf 'ENABLE_LAN_ZONE=%s\n' "$(quote_env "$ENABLE_LAN_ZONE")"
    printf 'MOSDNS_APPLY_PARAMS=%s\n' "$(quote_env "$MOSDNS_APPLY_PARAMS")"
    printf 'UPDATE_LISTS_INTERVAL=%s\n' "$(quote_env "$UPDATE_LISTS_INTERVAL")"
    printf 'DOCKER_PARENT=%s\n' "$(quote_env "$DOCKER_PARENT")"
    printf 'DOCKER_SUBNET=%s\n' "$(quote_env "$DOCKER_SUBNET")"
    printf 'DOCKER_IP_RANGE=%s\n' "$(quote_env "$DOCKER_IP_RANGE")"
    printf 'DOCKER_PUBLISH_IP=%s\n' "$(quote_env "$DOCKER_PUBLISH_IP")"
    printf 'DOCKER_NETWORK=%s\n' "$(quote_env "$DOCKER_NETWORK")"
    printf 'MOSDNS_CONFIG_DIR=%s\n' "$(quote_env "$MOSDNS_CONFIG_DIR")"
    printf 'MOSDNS_LISTS_DIR=%s\n' "$(quote_env "$MOSDNS_LISTS_DIR")"
    printf 'MOSDNS_CACHE_DIR=%s\n' "$(quote_env "$MOSDNS_CACHE_DIR")"
  } > "$dest"
}

prepare_docker() {
  local -a probe=(info)
  local unavailable='docker недоступен'
  if [ "$1" = config ]; then
    probe=(compose version)
    unavailable='плагин Docker Compose недоступен'
  fi
  if docker "${probe[@]}" >/dev/null 2>&1; then
    DOCKER_BIN=(docker)
  elif sudo docker "${probe[@]}" >/dev/null 2>&1; then
    DOCKER_BIN=(sudo docker)
  else
    fail "$unavailable"
  fi
}

run_compose() {
  local env=$1
  shift
  prepare_docker "$1"
  "${DOCKER_BIN[@]}" compose \
    --project-directory "$ROOT/docker" \
    --env-file "$env" \
    -f "$(compose_file)" \
    "$@"
}

load_and_derive() {
  if [ -n "${network_flag:-}" ]; then
    DOCKER_NETWORK=$network_flag
  fi
  load_params
  validate_params
  derive_docker_network
}

render_tree() {
  local data
  data=$(data_root)
  mkdir -p "$data/config" "$data/lists" "$data/cache"
  if [ -f "$data/config/config.yaml" ] && [ "${FORCE_RENDER:-0}" != 1 ]; then
    fail "конфигурация уже есть ($data/config). Повторите с --force, чтобы заново подставить параметры"
  fi
  MOSDNS_REPO=$ROOT \
    MOSDNS_DEST="$data/config" \
    MOSDNS_LISTS_DIR="$data/lists" \
    MOSDNS_STATE_DIR="$data/cache" \
    MOSDNS_APPLY_PARAMS=always \
    VM_IP="$VM_IP" GATEWAY="$GATEWAY" \
    LOCAL_DNS="$LOCAL_DNS" PTR_NETS="$PTR_NETS" \
    BLOCK_AAAA="$BLOCK_AAAA" ENABLE_LAN_ZONE="$ENABLE_LAN_ZONE" \
    HOSTS_FILE="${HOSTS_FILE:-}" \
    "$ROOT/docker/apply-params.sh"
  msg "конфигурация Docker: $data/config (списки $data/lists, кеш $data/cache)"
}

usage() {
  sed -n '2,7p' "$0" >&2
  exit 2
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  network_flag=
  FORCE_RENDER=0
  cmd=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --params) [ "$#" -ge 2 ] || fail "флагу $1 нужно значение"; PARAMS_FILE=$2; shift 2 ;;
      --force) FORCE_RENDER=1; shift ;;
      --bridge) network_flag=bridge; shift ;;
      --macvlan) network_flag=macvlan; shift ;;
      render|config|up|down|logs) [ -z "$cmd" ] || fail "команда уже указана: $cmd"; cmd=$1; shift ;;
      -h|--help) usage ;;
      *) fail "неизвестный аргумент: $1" ;;
    esac
  done
  [ -n "$cmd" ] || usage
  export PARAMS_FILE="${PARAMS_FILE:-}"

  case "$cmd" in
    render)
      load_and_derive
      render_tree
      ;;
    config)
      load_and_derive
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" config
      ;;
    up)
      load_and_derive
      data=$(data_root)
      mkdir -p "$data/config" "$data/lists" "$data/cache"
      if [ ! -f "$data/config/config.yaml" ] || [ "$FORCE_RENDER" = 1 ]; then
        FORCE_RENDER=1
        render_tree
      fi
      if [ "$DOCKER_NETWORK" = macvlan ] && [ ! -e "/sys/class/net/$DOCKER_PARENT" ]; then
        fail "нет интерфейса $DOCKER_PARENT для macvlan. Задайте DOCKER_PARENT или BRIDGE и VLAN_TAG"
      fi
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" up -d --build
      ;;
    down)
      load_and_derive
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" down
      ;;
    logs)
      load_and_derive
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" logs --tail 100
      ;;
  esac
fi
