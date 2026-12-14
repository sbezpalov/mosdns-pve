#!/bin/bash
# Удалённое rolling-обновление комплекта mosdns-pve на одной или нескольких VM/LXC по SSH (Linux/macOS CLI).
#
# Использование:
#   ./remote-upgrade.sh --host 10.10.10.54,10.10.10.53 [--user alpine] [--key-file ~/.ssh/id_ed25519] [флаги...]
#
# Флаги:
#   --host HOST[,HOST...]  целевые адреса VM/LXC (можно повторять; обновляются последовательно с остановкой при сбое)
#   --user USER            логин SSH (по умолчанию alpine; для LXC укажите root)
#   --port PORT            порт SSH (по умолчанию 22)
#   --key-file FILE        приватный ключ OpenSSH для ssh/scp
#   --archive FILE         готовый .tar.gz архив комплекта вместо упаковки текущего репозитория
#   --sha256 HEX           ожидаемый SHA-256 архива (обязателен для --archive)
#   --keep-config          передать --keep-config в mosdns-upgrade
#   --with-zabbix          передать --with-zabbix в mosdns-upgrade
#   --with-mcp             передать --with-mcp в mosdns-upgrade
#   --no-restart           передать --no-restart в mosdns-upgrade
#   --remote-dry-run       передать --dry-run в mosdns-upgrade на госте (ничего не меняя)
#   --dry-run              подготовить архив/SHA-256 и показать локальный план без SSH
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

fail() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
msg() { printf '==> %s\n' "$*" >&2; }

HOSTS=()
SSH_USER=alpine
SSH_PORT=22
KEY_FILE=
ARCHIVE=
SHA256_WANT=
KEEP_CONFIG=0
WITH_ZABBIX=0
WITH_MCP=0
NO_RESTART=0
REMOTE_DRY_RUN=0
DRY_RUN=0

add_hosts() {
  local raw=${1//,/ } item
  local -a targets
  read -r -a targets <<< "${raw//$'\n'/ }"
  for item in "${targets[@]+"${targets[@]}"}"; do
    [ -n "$item" ] || continue
    [[ $item =~ ^[A-Za-z0-9._:-]+$ ]] || fail "недопустимый адрес узла: $item"
    local existing seen=0
    for existing in "${HOSTS[@]+"${HOSTS[@]}"}"; do
      if [ "$existing" = "$item" ]; then seen=1; break; fi
    done
    [ "$seen" -eq 1 ] || HOSTS+=("$item")
  done
}

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    --host|--hosts) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; add_hosts "$2"; shift 2 ;;
    --user) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; SSH_USER=$2; shift 2 ;;
    --port) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; SSH_PORT=$2; shift 2 ;;
    --key-file) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; KEY_FILE=$2; shift 2 ;;
    --archive) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; ARCHIVE=$2; shift 2 ;;
    --sha256) [ $# -ge 2 ] || fail "флагу $1 нужно значение"; SHA256_WANT=$2; shift 2 ;;
    --keep-config) KEEP_CONFIG=1; shift ;;
    --with-zabbix) WITH_ZABBIX=1; shift ;;
    --with-mcp) WITH_MCP=1; shift ;;
    --no-restart) NO_RESTART=1; shift ;;
    --remote-dry-run) REMOTE_DRY_RUN=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) fail "неизвестный аргумент: $1" ;;
  esac
done

[ "${#HOSTS[@]}" -ge 1 ] || fail "укажите хотя бы один узел: --host HOST[,HOST...]"
[[ $SSH_USER =~ ^[A-Za-z_][A-Za-z0-9_-]{0,31}$ ]] || fail "недопустимый логин SSH: $SSH_USER"
[[ $SSH_PORT =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 1 ] && [ "$SSH_PORT" -le 65535 ] || fail "SSH-порт должен быть 1..65535"
if [ "$DRY_RUN" -eq 1 ] && [ "$REMOTE_DRY_RUN" -eq 1 ]; then
  fail "укажите либо --dry-run, либо --remote-dry-run"
fi
if [ -n "$KEY_FILE" ]; then
  [ -r "$KEY_FILE" ] && [ ! -d "$KEY_FILE" ] || fail "не найден файл ключа SSH: $KEY_FILE"
fi
if [ -n "$ARCHIVE" ]; then
  [ -r "$ARCHIVE" ] && [ ! -d "$ARCHIVE" ] || fail "не найден архив комплекта: $ARCHIVE"
  [ -n "$SHA256_WANT" ] || fail "при использовании --archive обязательно укажите --sha256 HEX"
  [[ $SHA256_WANT =~ ^[0-9a-fA-F]{64}$ ]] || fail "--sha256 должен содержать 64 шестнадцатеричных символа"
  SHA256_WANT=$(printf '%s' "$SHA256_WANT" | tr '[:upper:]' '[:lower:]')
elif [ -n "$SHA256_WANT" ]; then
  fail "--sha256 используется только вместе с --archive"
fi

compute_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  else
    python3 -B -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
  fi
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-remote-upgrade.XXXXXXXX")
ACTIVE_REMOTE_TARGET=
ACTIVE_REMOTE_TMP=
cleanup_remote() {
  if [ -n "$ACTIVE_REMOTE_TMP" ] && [ -n "$ACTIVE_REMOTE_TARGET" ]; then
    printf '%s\n' "$ACTIVE_REMOTE_TMP" \
      | ssh "${ssh_opts[@]}" "${SSH_USER}@${ACTIVE_REMOTE_TARGET}" 'IFS= read -r d && rm -rf -- "$d"' >/dev/null 2>&1 || true
  fi
  ACTIVE_REMOTE_TMP=
  ACTIVE_REMOTE_TARGET=
}
cleanup() {
  cleanup_remote
  rm -rf -- "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "$ARCHIVE" ]; then
  KIT_TAR="$ARCHIVE"
  KIT_SHA=$(compute_sha256 "$KIT_TAR")
  [ "$KIT_SHA" = "$SHA256_WANT" ] || fail "SHA-256 архива не совпадает: ожидалось $SHA256_WANT, получено $KIT_SHA"
else
  STAGE="$WORK/kit"
  mkdir -p "$STAGE"
  cp "$ROOT/config.yaml" "$ROOT/update-lists.sh" "$STAGE/"
  cp -R "$ROOT/vm" "$ROOT/mosdns" "$STAGE/"
  if [ -d "$ROOT/zabbix" ]; then cp -R "$ROOT/zabbix" "$STAGE/"; fi
  if [ -d "$ROOT/mcp" ]; then
    mkdir -p "$STAGE/mcp/scripts" "$STAGE/mcp/openrc"
    for f in mcp/scripts/gen-self-signed-cert.sh mcp/openrc/mosdns-mcp mcp/logrotate-mosdns-mcp mcp/mosdns-mcp.env.example; do
      [ -f "$ROOT/$f" ] && cp "$ROOT/$f" "$STAGE/$f"
    done
  fi
  find "$STAGE" \( -name '__pycache__' -o -name '*.pyc' -o -name '*.pyo' -o -name '*.pyd' -o -name '*.token' \) -exec rm -rf -- {} +
  find "$STAGE" ! -type d \( -iname 'dns-proxy.conf' -o -iname '*.key' -o -iname '*.token' -o -iname '*.pem' \) \
    ! -path "$STAGE/vm/inco-enterprise-ca.pem" -delete
  find "$STAGE" ! -type d \( -iname 'params.env' -o -iname '.env' -o -iname '.env.*' -o -iname '*.local' -o -iname '*.ppk' \) -delete
  KIT_TAR="$WORK/mosdns-pve-kit.tar.gz"
  tar_entries=(config.yaml update-lists.sh vm mosdns)
  [ ! -d "$STAGE/zabbix" ] || tar_entries+=(zabbix)
  [ ! -d "$STAGE/mcp" ] || tar_entries+=(mcp)
  tar_fmt=()
  if tar --help 2>&1 | grep -q -- '--format'; then
    tar_fmt=(--format=ustar)
  fi
  COPYFILE_DISABLE=1 tar "${tar_fmt[@]}" -czf "$KIT_TAR" -C "$STAGE" "${tar_entries[@]}"
  KIT_SHA=$(compute_sha256 "$KIT_TAR")
fi

if [ "$DRY_RUN" -eq 1 ]; then
  msg "[dry-run] rolling upgrade targets (${#HOSTS[@]}): ${HOSTS[*]}"
  msg "[dry-run] user=$SSH_USER port=$SSH_PORT sha256=$KIT_SHA keep_config=$KEEP_CONFIG with_zabbix=$WITH_ZABBIX with_mcp=$WITH_MCP no_restart=$NO_RESTART"
  exit 0
fi

command -v ssh >/dev/null 2>&1 || fail "не найдена команда ssh"
command -v scp >/dev/null 2>&1 || fail "не найдена команда scp"

ssh_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -p "$SSH_PORT")
scp_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -P "$SSH_PORT")
if [ -n "$KEY_FILE" ]; then
  ssh_opts+=(-i "$KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes)
  scp_opts+=(-i "$KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes)
fi

run_host_upgrade() {
  local target=$1 remote_tmp=''
  local -a env_exports
  msg "проверка узла $SSH_USER@$target:$SSH_PORT"
  local probe_out
  probe_out=$(ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" sh -s < "$ROOT/installer/remote/probe-guest.sh")
  printf '%s\n' "$probe_out" | grep -Fxq 'mosdns_dir=yes' \
    || fail "на $target отсутствует /etc/mosdns/config.yaml"
  local uid doas_ok sudo_ok escalate=''
  uid=$(printf '%s\n' "$probe_out" | sed -n 's/^uid=//p' | head -n 1)
  doas_ok=$(printf '%s\n' "$probe_out" | sed -n 's/^doas=//p' | head -n 1)
  sudo_ok=$(printf '%s\n' "$probe_out" | sed -n 's/^sudo=//p' | head -n 1)
  if [ "$uid" = 0 ]; then
    escalate=''
  elif [ "$doas_ok" = yes ]; then
    escalate='doas -n sh -s'
  elif [ "$sudo_ok" = yes ]; then
    escalate='sudo -n sh -s'
  else
    fail "на $target нужен root либо doas/sudo без пароля"
  fi

  remote_tmp=$(ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" 'd=$(mktemp -d /tmp/mosdns-pve-upgrade.XXXXXXXXXX) && chmod 700 "$d" && printf "%s\n" "$d"')
  [[ $remote_tmp =~ ^/tmp/mosdns-pve-upgrade\.[A-Za-z0-9._-]+$ ]] || fail "некорректный каталог загрузки: $remote_tmp"
  ACTIVE_REMOTE_TARGET=$target
  ACTIVE_REMOTE_TMP=$remote_tmp
  trap cleanup_remote RETURN

  msg "копирование архива комплекта на $target (SHA-256: $KIT_SHA)"
  local scp_host=$target
  case "$scp_host" in
    *:*) [[ $scp_host == \[*\] ]] || scp_host="[$scp_host]" ;;
  esac
  scp "${scp_opts[@]}" -- "$KIT_TAR" "${SSH_USER}@${scp_host}:${remote_tmp}/mosdns-pve-kit.tar.gz"

  env_exports=(
    "export UPGRADE_ARCHIVE='${remote_tmp}/mosdns-pve-kit.tar.gz'"
    "export UPGRADE_SHA256='${KIT_SHA}'"
    "export UPGRADE_DRY_RUN='${REMOTE_DRY_RUN}'"
    "export UPGRADE_KEEP_CONFIG='${KEEP_CONFIG}'"
    "export UPGRADE_WITH_ZABBIX='${WITH_ZABBIX}'"
    "export UPGRADE_WITH_MCP='${WITH_MCP}'"
    "export UPGRADE_NO_RESTART='${NO_RESTART}'"
  )
  msg "запуск mosdns-upgrade на $target"
  case "$escalate" in
    'doas -n sh -s')
      { printf '%s\n' "${env_exports[@]}"; cat "$ROOT/installer/remote/guest-upgrade.sh"; } \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" doas -n sh -s ;;
    'sudo -n sh -s')
      { printf '%s\n' "${env_exports[@]}"; cat "$ROOT/installer/remote/guest-upgrade.sh"; } \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" sudo -n sh -s ;;
    *)
      { printf '%s\n' "${env_exports[@]}"; cat "$ROOT/installer/remote/guest-upgrade.sh"; } \
        | ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" sh -s ;;
  esac

  if [ "$REMOTE_DRY_RUN" -eq 0 ]; then
    msg "проверка DNS и API на $target"
    local verify_out
    case "$escalate" in
      'doas -n sh -s')
        verify_out=$(cat "$ROOT/installer/remote/api-check.sh" "$ROOT/installer/remote/guest-verify.sh" | ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" doas -n sh -s) ;;
      'sudo -n sh -s')
        verify_out=$(cat "$ROOT/installer/remote/api-check.sh" "$ROOT/installer/remote/guest-verify.sh" | ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" sudo -n sh -s) ;;
      *)
        verify_out=$(cat "$ROOT/installer/remote/api-check.sh" "$ROOT/installer/remote/guest-verify.sh" | ssh "${ssh_opts[@]}" "${SSH_USER}@${target}" sh -s) ;;
    esac
    printf '%s\n' "$verify_out" | grep -Fxq 'api=ok' || fail "проверка API 127.0.0.1:9099 на $target не прошла"
    printf '%s\n' "$verify_out" | grep -Fxq 'dns_local_status=NOERROR' || fail "проверка DNS UDP на $target не прошла"
    printf '%s\n' "$verify_out" | grep -Fxq 'dns_tcp_local_status=NOERROR' || fail "проверка DNS TCP на $target не прошла"
  fi
}

idx=0
for h in "${HOSTS[@]}"; do
  idx=$((idx + 1))
  msg "rolling-обновление [$idx/${#HOSTS[@]}]: $h"
  run_host_upgrade "$h"
done
msg "готово: обновлено узлов ${#HOSTS[@]}"
