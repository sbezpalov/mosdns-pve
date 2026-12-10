#!/bin/bash
# Сборка и запуск варианта Docker. Параметры — тот же params.env, что у VM.
# Использование:
#   docker/mosdns-docker.sh render [--force] [--params FILE]
#   docker/mosdns-docker.sh config [--bridge] [--with-zabbix] [--params FILE]
#   docker/mosdns-docker.sh up [--force] [--bridge|--macvlan] [--with-zabbix] [--params FILE]
#   docker/mosdns-docker.sh down|logs [--with-zabbix] [--params FILE]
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
  local data=${MOSDNS_DOCKER_DATA:-$ROOT/docker/data}
  case "$data" in
    *$'\n'*|*$'\r'*) fail "путь MOSDNS_DOCKER_DATA содержит перевод строки" ;;
  esac
  case "$OSTYPE" in
    msys*|cygwin*) cygpath -am -- "$data" ;;
    *)
      case "$data" in
        /*) printf '%s\n' "$data" ;;
        *) printf '%s/%s\n' "$PWD" "$data" ;;
      esac
      ;;
  esac
}

compose_file() {
  if [ "$DOCKER_NETWORK" = bridge ]; then
    printf '%s\n' "$ROOT/docker/docker-compose.bridge.yml"
  else
    printf '%s\n' "$ROOT/docker/docker-compose.yml"
  fi
}

write_env() {
  local dest=$1 data key value
  data=$(data_root)
  # shellcheck disable=SC2034  # Значения читаются по имени ключа в цикле ниже.
  MOSDNS_CONFIG_DIR=$data/config MOSDNS_LISTS_DIR=$data/lists MOSDNS_CACHE_DIR=$data/cache
  (
    umask 077
    for key in VM_IP VM_CIDR VM_HOSTNAME GATEWAY VM_NAMESERVER LOCAL_DNS ROUTER_DNS PTR_NETS BLOCK_AAAA ENABLE_LAN_ZONE \
      ZABBIX_SERVER ZABBIX_SERVER_ACTIVE ZABBIX_HOSTNAME \
      MOSDNS_APPLY_PARAMS UPDATE_LISTS_INTERVAL DOCKER_PARENT DOCKER_SUBNET DOCKER_IP_RANGE \
      DOCKER_PUBLISH_IP DOCKER_NETWORK MOSDNS_CONFIG_DIR MOSDNS_LISTS_DIR MOSDNS_CACHE_DIR; do
      value=${!key}
      case "$value" in
        *\\*) fail "параметр $key содержит обратную косую черту" ;;
        *$'\n'*|*$'\r'*) fail "параметр $key содержит перевод строки" ;;
      esac
      # Compose интерполирует значения в двойных кавычках, одинарные сохраняют знак доллара.
      printf "%s='%s'\n" "$key" "${value//\'/\\\'}"
    done > "$dest"
  )
}

DOCKER_PROBE_SECONDS=8

docker_probe() (
  # Отдельная группа включает плагин Compose, если его запустит клиент.
  set -m
  "$@" </dev/null >/dev/null 2>&1 &
  pid=$!
  deadline=$((SECONDS + DOCKER_PROBE_SECONDS))
  trap '
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    sleep 0.1
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  ' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  while kill -0 "$pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || exit 124
    sleep 0.1
  done
  trap - EXIT
  wait "$pid"
) 2>/dev/null

select_docker() {
  local status=0
  if docker_probe docker "$@"; then
    DOCKER_BIN=(docker)
    return 0
  elif [ "$?" -eq 124 ]; then
    return 124
  fi
  docker_probe sudo -n docker "$@" || status=$?
  if [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ -t 0 ] && sudo -v; then
    status=0
    docker_probe sudo -n docker "$@" || status=$?
  fi
  [ "$status" -eq 0 ] || return "$status"
  DOCKER_BIN=(sudo docker)
}

prepare_docker() {
  local -a probe=(info)
  local component='Docker Engine'
  if [ "$1" = config ]; then
    probe=(compose version)
    component='Docker Compose'
  fi
  select_docker "${probe[@]}" && return 0
  case $? in
    124) fail "$component не ответил за $DOCKER_PROBE_SECONDS с" ;;
    *) fail "$component недоступен" ;;
  esac
}

compose_files() {
  local -a args=(-f "$(compose_file)")
  if [ "${WITH_ZABBIX:-0}" = 1 ]; then
    args+=(-f "$ROOT/docker/docker-compose.zabbix.yml")
  fi
  printf '%s\n' "${args[@]}"
}

run_compose() {
  local env=$1 file
  local -a f_args=()
  shift
  while IFS= read -r file; do
    f_args+=("$file")
  done < <(compose_files)
  "${DOCKER_BIN[@]}" compose \
    --project-directory "$ROOT/docker" \
    --env-file "$env" \
    "${f_args[@]}" \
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
    VM_IP="$VM_IP" VM_HOSTNAME="$VM_HOSTNAME" GATEWAY="$GATEWAY" \
    LOCAL_DNS="$LOCAL_DNS" ROUTER_DNS="$ROUTER_DNS" PTR_NETS="$PTR_NETS" \
    BLOCK_AAAA="$BLOCK_AAAA" ENABLE_LAN_ZONE="$ENABLE_LAN_ZONE" \
    HOSTS_FILE="${HOSTS_FILE:-}" \
    "$ROOT/docker/apply-params.sh"
  msg "конфигурация Docker: $data/config (списки $data/lists, кеш $data/cache)"
}

stage_startup_request() (
  local state=$1 kind=existing tmp_req request_id request='' sudo_tmp=''
  if [ -n "${HOSTS_FILE:-}" ]; then
    [ -r "$HOSTS_FILE" ] || fail "нет файла hosts: $HOSTS_FILE"
    kind=hosts
  fi
  tmp_req=$(mktemp "${TMPDIR:-/tmp}/.mosdns-req.XXXXXXXXXXXX")
  trap 'rm -f -- "$tmp_req" ${request:+"$request"}; [ -z "$sudo_tmp" ] || sudo rm -f -- "$sudo_tmp" >/dev/null 2>&1 || true' EXIT
  request_id=${tmp_req##*.}
  {
    printf '%s %s\n' "$request_id" "$kind"
    if [ "$kind" = hosts ]; then cat -- "$HOSTS_FILE"; fi
  } > "$tmp_req"
  if [ -w "$state" ]; then
    request=$(mktemp "$state/.mosdns-params-request.XXXXXXXXXXXX")
    cp "$tmp_req" "$request" && chmod 0644 "$request"
    case "$OSTYPE" in
      darwin*) mv -fh -- "$request" "$state/.params-request" ;;
      *) mv -fT -- "$request" "$state/.params-request" ;;
    esac
    request=
  elif [ "${DOCKER_BIN[0]:-}" = sudo ]; then
    sudo_tmp=$(sudo mktemp "$state/.mosdns-params-request.XXXXXXXXXXXX")
    sudo install -m 0644 "$tmp_req" "$sudo_tmp" >/dev/null
    case "$OSTYPE" in
      darwin*) sudo mv -fh -- "$sudo_tmp" "$state/.params-request" >/dev/null ;;
      *) sudo mv -fT -- "$sudo_tmp" "$state/.params-request" >/dev/null ;;
    esac
    sudo_tmp=
  else
    fail "нет прав на запись в $state (каталог принадлежит UID контейнера); запустите через sudo или проверьте права тома"
  fi
  printf '%s\n' "$request_id"
)

rollback_startup_request() (
  local state=$1 expected_id=$2 backup=${3:-} current_id='' first_line='' restore='' sudo_tmp=''
  if [ -r "$state/.params-request" ]; then
    [ -f "$state/.params-request" ] || exit 0
    read -r current_id _ < "$state/.params-request" 2>/dev/null || exit 0
  elif [ "${DOCKER_BIN[0]:-}" = sudo ] && sudo test -f "$state/.params-request"; then
    first_line=$(sudo head -n 1 -- "$state/.params-request" 2>/dev/null) || exit 0
    current_id=${first_line%% *}
  else
    exit 0
  fi
  [ "$current_id" = "$expected_id" ] || exit 0
  if [ -n "$backup" ] && [ -r "$backup" ]; then
    if [ -w "$state" ]; then
      restore=$(mktemp "$state/.mosdns-params-request.XXXXXXXXXXXX")
      trap 'rm -f -- "$restore"' EXIT
      cp "$backup" "$restore" && chmod 0644 "$restore"
      case "$OSTYPE" in
        darwin*) mv -fh -- "$restore" "$state/.params-request" ;;
        *) mv -fT -- "$restore" "$state/.params-request" ;;
      esac
    elif [ "${DOCKER_BIN[0]:-}" = sudo ]; then
      trap '[ -z "$sudo_tmp" ] || sudo rm -f -- "$sudo_tmp" >/dev/null 2>&1 || true' EXIT
      sudo_tmp=$(sudo mktemp "$state/.mosdns-params-request.XXXXXXXXXXXX")
      sudo install -m 0644 "$backup" "$sudo_tmp" >/dev/null
      case "$OSTYPE" in
        darwin*) sudo mv -fh -- "$sudo_tmp" "$state/.params-request" >/dev/null ;;
        *) sudo mv -fT -- "$sudo_tmp" "$state/.params-request" >/dev/null ;;
      esac
      sudo_tmp=
    fi
  else
    if [ -w "$state" ]; then
      rm -f -- "$state/.params-request"
    elif [ "${DOCKER_BIN[0]:-}" = sudo ]; then
      sudo rm -f -- "$state/.params-request"
    fi
  fi
)

usage() {
  sed -n '2,7p' "$0" >&2
  exit 2
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  network_flag=
  FORCE_RENDER=0
  WITH_ZABBIX=0
  cmd=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --params) [ "$#" -ge 2 ] || fail "флагу $1 нужно значение"; PARAMS_FILE=$2; shift 2 ;;
      --force) FORCE_RENDER=1; shift ;;
      --bridge) network_flag=bridge; shift ;;
      --macvlan) network_flag=macvlan; shift ;;
      --with-zabbix) WITH_ZABBIX=1; shift ;;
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
      prepare_docker config
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" config
      ;;
    up)
      load_and_derive
      if [ "$DOCKER_NETWORK" = macvlan ] && [ ! -e "/sys/class/net/$DOCKER_PARENT" ]; then
        fail "нет интерфейса $DOCKER_PARENT для macvlan. Задайте DOCKER_PARENT или BRIDGE и VLAN_TAG"
      fi
      prepare_docker up
      data=$(data_root)
      mkdir -p "$data/config" "$data/lists" "$data/cache"
      env_file=$(mktemp)
      prev_req=
      trap 'rm -f -- "$env_file" ${prev_req:+"$prev_req"}' EXIT
      write_env "$env_file"
      compose_up=(up -d --build)
      staged_id=
      if [ ! -f "$data/config/config.yaml" ] || [ "$FORCE_RENDER" = 1 ]; then
        if [ -f "$data/cache/.params-request" ] && [ -r "$data/cache/.params-request" ]; then
          prev_req=$(mktemp)
          cp "$data/cache/.params-request" "$prev_req"
        elif [ "${DOCKER_BIN[0]:-}" = sudo ] && sudo test -f "$data/cache/.params-request"; then
          prev_req=$(mktemp)
          # shellcheck disable=SC2024  # СудO читает исходник, пользователь пишет в свой $prev_req.
          sudo cat -- "$data/cache/.params-request" > "$prev_req"
        fi
        staged_id=$(stage_startup_request "$data/cache")
        compose_up+=(--force-recreate)
      fi
      status=0
      run_compose "$env_file" "${compose_up[@]}" || status=$?
      if [ "$status" -ne 0 ]; then
        if [ -n "$staged_id" ]; then
          rollback_startup_request "$data/cache" "$staged_id" "$prev_req" || true
        fi
        exit "$status"
      fi
      ;;
    down)
      load_and_derive
      prepare_docker down
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" down
      ;;
    logs)
      load_and_derive
      prepare_docker logs
      env_file=$(mktemp)
      trap 'rm -f "$env_file"' EXIT
      write_env "$env_file"
      run_compose "$env_file" logs --tail 100
      ;;
  esac
fi
