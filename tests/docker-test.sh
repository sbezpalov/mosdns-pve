#!/bin/bash
# Офлайн-проверки варианта Docker и, если демон доступен, сборка образа и smoke.
# MOSDNS_DOCKER_SMOKE=0 пропускает сборку, 1 требует рабочий Docker и Compose.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
smoke=${MOSDNS_DOCKER_SMOKE:-auto}
trap 'rm -rf -- "$WORK"' EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"

fail() { printf '%s\n' "$*" >&2; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }

# --- shellcheck, sh -n, hadolint, yamllint ------------------------------------
command -v shellcheck >/dev/null 2>&1 || fail "нет shellcheck"
shellcheck -x \
  "$ROOT/docker/mosdns-docker.sh" \
  "$ROOT/docker/apply-params.sh" \
  "$ROOT/docker/entrypoint.sh" \
  "$ROOT/docker/stock-config.sh" \
  "$ROOT/docker/mosdns-healthcheck.sh" \
  "$ROOT/docker/mosdns-restart.sh" \
  "$ROOT/tests/docker-test.sh"
for script in apply-params.sh entrypoint.sh stock-config.sh mosdns-healthcheck.sh mosdns-restart.sh; do
  sh -n "$ROOT/docker/$script"
done
ok "shellcheck и sh -n"

if command -v hadolint >/dev/null 2>&1; then
  hadolint "$ROOT/docker/Dockerfile"
  ok "hadolint"
else
  printf 'пропуск: hadolint не установлен\n'
fi

if command -v yamllint >/dev/null 2>&1; then
  lint=(yamllint)
else
  lint=(python3 -m yamllint)
fi
"${lint[@]}" -c "$ROOT/.yamllint.yaml" \
  "$ROOT/docker/docker-compose.yml" \
  "$ROOT/docker/docker-compose.bridge.yml" \
  "$ROOT/docker/docker-compose.zabbix.yml"
ok "yamllint compose"

# Порт API не упоминается в compose: его нельзя случайно опубликовать.
if grep -n '9099' "$ROOT/docker/docker-compose.yml" "$ROOT/docker/docker-compose.bridge.yml"; then
  fail "compose-файл упоминает порт 9099"
fi
ok "в compose нет порта 9099"

# Для обеих архитектур Docker использует единый файл версий и сумм, что и DNS-тест в CI.
RELEASE_PIN="$ROOT/mosdns/mosdns-release.sha256"
[ -f "$RELEASE_PIN" ] || fail "отсутствует $RELEASE_PIN"
pinned_ver=$(sed -n 's/^# MOSDNS_VERSION=v//p' "$RELEASE_PIN" | head -n 1)
dockerfile_ver=$(sed -n 's/^ARG MOSDNS_VERSION=//p' "$ROOT/docker/Dockerfile" | head -n 1)
[ -n "$pinned_ver" ] && [ "$pinned_ver" = "$dockerfile_ver" ] || fail "версия в Dockerfile ($dockerfile_ver) не совпадает с $RELEASE_PIN ($pinned_ver)"
grep -qE '^[0-9a-f]{64}  mosdns-linux-amd64\.zip$' "$RELEASE_PIN"
grep -qE '^[0-9a-f]{64}  mosdns-linux-arm64\.zip$' "$RELEASE_PIN"
grep -Fq 'mosdns/mosdns-release.sha256' "$ROOT/tests/test-dns-release.sh"
grep -Fq 'mosdns/mosdns-release.sha256' "$ROOT/docker/Dockerfile"
ok "контрольные суммы v${pinned_ver}"

# --- params.env.example проходит общую проверку --------------------------------
# shellcheck source=lib/host-common.sh
source "$ROOT/lib/host-common.sh"
export PVE_KIT_ROOT=$ROOT
export PARAMS_FILE=$ROOT/params.env.example
load_params
validate_params
[ "$DOCKER_NETWORK" = macvlan ]
[ "$MOSDNS_APPLY_PARAMS" = once ]
[ "$UPDATE_LISTS_INTERVAL" = 86400 ]
ok "params.env.example"

# --- сеть macvlan из адреса VM -------------------------------------------------
# shellcheck source=docker/mosdns-docker.sh
source "$ROOT/docker/mosdns-docker.sh"
[ "$(ipv4_network 10.10.10.53 24)" = 10.10.10.0/24 ]
[ "$(ipv4_network 10.1.2.53 16)" = 10.1.0.0/16 ]
[ "$(ipv4_network 192.0.2.53 32)" = 192.0.2.53/32 ]
ipv4_in_cidr 10.10.10.53 10.10.10.0/24
ipv4_in_cidr 10.10.10.1 10.10.10.0/24
if ipv4_in_cidr 10.10.11.1 10.10.10.0/24; then
  fail "адрес из другой сети прошёл проверку"
fi
ok "расчёт подсети"

# --- render: API, LOCAL_DNS, PTR, AAAA, зона .lan, dns/gw ----------------------
cat > "$WORK/params.env" <<'PARAMS'
VM_IP=10.1.2.53
VM_CIDR=24
GATEWAY=10.1.2.1
BRIDGE=vmbr1
VLAN_TAG=10
LOCAL_DNS="192.0.2.1 tcp://192.0.2.2"
PTR_NETS="10.1.2.0/24"
BLOCK_AAAA=yes
ENABLE_LAN_ZONE=yes
VM_NAMESERVER=192.0.2.53
DOCKER_PUBLISH_IP=192.0.2.10
PARAMS
export MOSDNS_DOCKER_DATA=$WORK/data
"$ROOT/docker/mosdns-docker.sh" render --params "$WORK/params.env" --force

cfg=$WORK/data/config
grep -q 'http: "127.0.0.1:9099"' "$cfg/config.yaml" || fail "API не на loopback"
grep -q 'addr: 192.0.2.1' "$cfg/conf.d/forward-local.yaml"
grep -q 'addr: tcp://192.0.2.2' "$cfg/conf.d/forward-local.yaml"
grep -q 'concurrent: 2' "$cfg/conf.d/forward-local.yaml"
grep -q 'addr: 192.0.2.1' "$cfg/conf.d/forward-router.yaml" || fail "forward-router не унаследовал первый LOCAL_DNS"
grep -q '^dns.home.arpa 10.1.2.53$' "$cfg/generated/hosts-node.txt" || fail "нет dns.home.arpa в hosts-node.txt"
grep -q '^mosdns.home.arpa 10.1.2.53$' "$cfg/generated/hosts-node.txt" || fail "нет <hostname>.home.arpa в hosts-node.txt"
grep -q '10.1.2.0/24' "$cfg/ptr-nets.txt"
grep -q '^dns.home.arpa[[:space:]]*10.1.2.53$' "$cfg/hosts-home.txt" || fail "dns.home.arpa не получил VM_IP"
grep -q '^gw.home.arpa[[:space:]]*10.1.2.1$' "$cfg/hosts-home.txt" || fail "gw.home.arpa не получил GATEWAY"
grep -q '^wb.lan[[:space:]]' "$cfg/hosts-home.txt" || fail "зона .lan не включена в hosts"
grep -q '^lan #lan$' "$cfg/local-zones.txt" || fail "зона .lan не включена в local-zones"
cmp -s "$cfg/conf.d/aaaa-policy.yaml" "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" \
  || fail "BLOCK_AAAA=yes не подставил политику block"
[ -s "$WORK/data/lists/ru-domains.txt" ]
grep -q '^VM_IP=10.1.2.53$' "$WORK/data/cache/.params-applied"
ok "render из params.env"

# once не затирает правку forward-local. always затирает.
edited=$WORK/once
mkdir -p "$edited/config" "$edited/lists" "$edited/cache"
MOSDNS_REPO=$ROOT MOSDNS_DEST=$edited/config MOSDNS_LISTS_DIR=$edited/lists \
  MOSDNS_STATE_DIR=$edited/cache MOSDNS_APPLY_PARAMS=always \
  VM_IP=10.1.2.53 GATEWAY=10.1.2.1 LOCAL_DNS=192.0.2.1 PTR_NETS=10.1.2.0/24 \
  BLOCK_AAAA=no ENABLE_LAN_ZONE=no \
  "$ROOT/docker/apply-params.sh"
printf '\n# правка оператора\n' >> "$edited/config/conf.d/forward-local.yaml"
MOSDNS_REPO=$ROOT MOSDNS_DEST=$edited/config MOSDNS_LISTS_DIR=$edited/lists \
  MOSDNS_STATE_DIR=$edited/cache MOSDNS_APPLY_PARAMS=once \
  VM_IP=10.1.2.53 GATEWAY=10.1.2.1 LOCAL_DNS=198.51.100.1 PTR_NETS=10.1.2.0/24 \
  BLOCK_AAAA=no ENABLE_LAN_ZONE=no \
  "$ROOT/docker/apply-params.sh"
grep -q 'правка оператора' "$edited/config/conf.d/forward-local.yaml" || fail "once затёр правку"
MOSDNS_REPO=$ROOT MOSDNS_DEST=$edited/config MOSDNS_LISTS_DIR=$edited/lists \
  MOSDNS_STATE_DIR=$edited/cache MOSDNS_APPLY_PARAMS=always \
  VM_IP=10.1.2.53 GATEWAY=10.1.2.1 LOCAL_DNS=198.51.100.1 PTR_NETS=10.1.2.0/24 \
  BLOCK_AAAA=no ENABLE_LAN_ZONE=no \
  "$ROOT/docker/apply-params.sh"
grep -q 'addr: 198.51.100.1' "$edited/config/conf.d/forward-local.yaml"
grep -q 'concurrent: 1' "$edited/config/conf.d/forward-local.yaml"
if grep -q 'правка оператора' "$edited/config/conf.d/forward-local.yaml"; then
  fail "always не пересобрал forward-local"
fi
MOSDNS_REPO=$ROOT MOSDNS_DEST=$edited/config MOSDNS_LISTS_DIR=$edited/lists \
  MOSDNS_STATE_DIR=$edited/cache MOSDNS_APPLY_PARAMS=always \
  VM_IP=10.1.2.53 GATEWAY=10.1.2.1 LOCAL_DNS=198.51.100.1 PTR_NETS=10.1.2.0/24 \
  BLOCK_AAAA=no ENABLE_LAN_ZONE=yes \
  "$ROOT/docker/apply-params.sh"
grep -q '^wb.lan[[:space:]]' "$edited/config/hosts-home.txt" || fail "yes не включил .lan"
for file in hosts-home.txt local-zones.txt; do
  awk '{ printf "%s\r\n", $0 }' "$edited/config/$file" > "$WORK/crlf"
  mv -f "$WORK/crlf" "$edited/config/$file"
done
MOSDNS_REPO=$ROOT MOSDNS_DEST=$edited/config MOSDNS_LISTS_DIR=$edited/lists \
  MOSDNS_STATE_DIR=$edited/cache MOSDNS_APPLY_PARAMS=always \
  VM_IP=10.1.2.53 GATEWAY=10.1.2.1 LOCAL_DNS=198.51.100.1 PTR_NETS=10.1.2.0/24 \
  BLOCK_AAAA=no ENABLE_LAN_ZONE=no \
  "$ROOT/docker/apply-params.sh"
grep -q '^#lan: wb.lan' "$edited/config/hosts-home.txt" || fail "no не откатил .lan"
grep -Fxq '#lan: lan' "$edited/config/local-zones.txt" || fail "no не выключил зону .lan в файле CRLF"
if grep -q $'\r' "$edited/config/hosts-home.txt"; then fail "в hosts остались CR из строк CRLF"; fi
if MOSDNS_REPO=$ROOT MOSDNS_DEST=$edited/config MOSDNS_LISTS_DIR=$edited/lists \
  MOSDNS_STATE_DIR=$edited/cache MOSDNS_APPLY_PARAMS=always \
  VM_IP=$'10.1.2.53\n10.1.2.54' GATEWAY=10.1.2.1 LOCAL_DNS=198.51.100.1 PTR_NETS=10.1.2.0/24 \
  BLOCK_AAAA=no ENABLE_LAN_ZONE=no \
  "$ROOT/docker/apply-params.sh" 2>/dev/null; then
  fail "многострочный VM_IP был принят"
fi
ok "once, always и откат .lan"

(
  transaction=$WORK/transaction
  cp -R "$edited" "$transaction"
  snapshot=$transaction/config/.mosdns-params.pending
  export REAL_MV
  REAL_MV=$(command -v mv)
  mkdir "$WORK/params-mv"
  cat > "$WORK/params-mv/mv" <<'SH'
#!/bin/sh
case "${PARAMS_FAULT:-}:${3:-}:${4:-}" in
  publish:*/.mosdns-params.*/forward-local.yaml:*/forward-local.yaml|publish:*/.mosdns-params-restore.*/file:*/forward-local.yaml)
    exit 1 ;;
  interrupt:*/.mosdns-params.*/hosts-home.txt:*/hosts-home.txt)
    "$REAL_MV" "$@" || exit 1
    kill -KILL "$PPID"
    exit 0 ;;
  restore:*/.mosdns-params-restore.*/file:*/hosts-home.txt) exit 1 ;;
esac
exec "$REAL_MV" "$@"
SH
  chmod +x "$WORK/params-mv/mv"

  transaction_apply() {
    local mode=$1
    shift
    MOSDNS_REPO=$ROOT MOSDNS_DEST=$transaction/config MOSDNS_LISTS_DIR=$transaction/lists \
      MOSDNS_STATE_DIR=$transaction/cache MOSDNS_APPLY_PARAMS=$mode \
      VM_IP=10.1.2.54 GATEWAY=10.1.2.254 LOCAL_DNS=192.0.2.90 PTR_NETS=10.1.3.0/24 \
      BLOCK_AAAA=yes ENABLE_LAN_ZONE=yes "$ROOT/docker/apply-params.sh" "$@"
  }

  assert_params_restored() {
    for path in config/hosts-home.txt config/generated/hosts-node.txt config/local-zones.txt config/ptr-nets.txt \
      config/conf.d/forward-local.yaml config/conf.d/forward-router.yaml config/conf.d/aaaa-policy.yaml cache/.params-applied; do
      cmp "$edited/$path" "$transaction/$path"
    done
    [ ! -e "$snapshot" ] || fail "после восстановления остался снимок параметров"
  }

  if PARAMS_FAULT=publish PATH="$WORK/params-mv:$PATH" transaction_apply always > "$WORK/publish-error.log" 2>&1; then
    fail "отказ подмены маршрута вернул успех"
  fi
  grep -Fq 'не удалось применить параметры к' "$WORK/publish-error.log"
  assert_params_restored

  if [ "$(uname -s)" = Linux ]; then
    if PARAMS_FAULT=interrupt PATH="$WORK/params-mv:$PATH" transaction_apply always > "$WORK/interrupted-params.log" 2>&1; then
      fail "прерванная подмена вернула успех"
    fi
    [ -d "$snapshot" ] || fail "после прерывания потерян снимок параметров"
    grep -q '^dns.home.arpa[[:space:]]*10.1.2.54$' "$transaction/config/hosts-home.txt"
    cmp "$edited/cache/.params-applied" "$transaction/cache/.params-applied"
    if PARAMS_FAULT=restore PATH="$WORK/params-mv:$PATH" transaction_apply never --recover > "$WORK/restore-params.log" 2>&1; then
      fail "отказ восстановления маршрута вернул успех"
    fi
    [ -d "$snapshot" ] || fail "после отказа восстановления потерян снимок параметров"
    mv "$transaction" "$WORK/transaction relocated"
    transaction="$WORK/transaction relocated"
    transaction_apply once
    snapshot=$transaction/config/.mosdns-params.pending
    assert_params_restored

    printf 'previous PTR\n' > "$transaction/config/generated/ptr-home.txt"
    printf 'full:previous.home.arpa\n' > "$transaction/config/generated/local-names.txt"
    transaction_apply always --await-start
    [ -f "$snapshot/startup" ] || fail "нет снимка ожидающего запуска"
    cmp "$edited/cache/.params-applied" "$transaction/cache/.params-applied"
    printf 'candidate PTR\n' > "$transaction/config/generated/ptr-home.txt"
    printf 'full:candidate.home.arpa\n' > "$transaction/config/generated/local-names.txt"
    transaction_apply never --recover
    assert_params_restored
    grep -Fxq 'previous PTR' "$transaction/config/generated/ptr-home.txt"
    grep -Fxq 'full:previous.home.arpa' "$transaction/config/generated/local-names.txt"

    transaction_apply always --await-start
    cmp "$edited/cache/.params-applied" "$transaction/cache/.params-applied"
    transaction_apply never --accept-start
    [ ! -e "$snapshot" ] || fail "снимок остался после подтверждения запуска"
    grep -Fxq 'VM_IP=10.1.2.54' "$transaction/cache/.params-applied"
  fi
)
ok "откат при сбое публикации и восстановление прерванной подмены Docker-файлов"

if ln -s "$edited/config/hosts-home.txt" "$WORK/check-link" 2>/dev/null && [ -L "$WORK/check-link" ]; then
  (
    linked=$WORK/linked
    refs=$WORK/refs
    before=$WORK/before
    cp -R "$edited" "$linked"
    mkdir "$refs" "$before"
    generated=(config/hosts-home.txt config/generated/hosts-node.txt config/local-zones.txt config/ptr-nets.txt
      config/conf.d/forward-local.yaml config/conf.d/forward-router.yaml config/conf.d/aaaa-policy.yaml cache/.params-applied)
    for file in "${generated[@]}" config/config.yaml; do
      name=${file##*/}
      mv "$linked/$file" "$refs/$name"
      cp "$refs/$name" "$before/$name"
      ln -s "$refs/$name" "$linked/$file"
    done
    chmod 0600 "$refs/config.yaml"
    export MOSDNS_REPO=$ROOT MOSDNS_DEST=$linked/config MOSDNS_LISTS_DIR=$linked/lists
    export MOSDNS_STATE_DIR=$linked/cache MOSDNS_APPLY_PARAMS=always
    export VM_IP=10.1.2.54 GATEWAY=10.1.2.254 LOCAL_DNS=192.0.2.90 PTR_NETS=10.1.3.0/24
    export BLOCK_AAAA=yes ENABLE_LAN_ZONE=yes HOSTS_FILE=$refs/hosts-home.txt

    template=$linked/config/conf.d/aaaa-policy.block.yaml
    rm -- "$template"
    ln -s "$WORK/missing-policy.yaml" "$template"
    if "$ROOT/docker/apply-params.sh" > "$WORK/prepare-error.log" 2>&1; then
      fail "применены параметры при недоступном шаблоне AAAA"
    fi
    for file in "${generated[@]}" config/config.yaml; do
      name=${file##*/}
      [ "$(readlink "$linked/$file")" = "$refs/$name" ] || fail "сбой подготовки заменил $file"
      cmp "$before/$name" "$refs/$name"
    done
    [ -L "$template" ] && [ ! -e "$WORK/missing-policy.yaml" ] || fail "была перезаписана ссылка шаблона"
    rm -- "$template"
    cp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$template"

    mkdir "$WORK/linked-directory"
    rm -- "$linked/config/ptr-nets.txt"
    ln -s "$WORK/linked-directory" "$linked/config/ptr-nets.txt"
    "$ROOT/docker/apply-params.sh"
    for file in "${generated[@]}"; do
      [ ! -L "$linked/$file" ] && [ -f "$linked/$file" ] || fail "не подменён управляемый файл $file"
      name=${file##*/}
      cmp "$before/$name" "$refs/$name"
    done
    cmp "$before/config.yaml" "$refs/config.yaml"
    [ "$(readlink "$linked/config/config.yaml")" = "$refs/config.yaml" ] || fail "изменена ссылка config.yaml"
    [ ! -e "$WORK/linked-directory/ptr-nets.txt" ] || fail "файл записан в каталог по ссылке"
    python3 -B - "$refs/config.yaml" <<'PY'
import stat
import sys
from pathlib import Path

assert stat.S_IMODE(Path(sys.argv[1]).stat().st_mode) == 0o600
PY
    grep -Fxq '10.1.3.0/24' "$linked/config/ptr-nets.txt"
    grep -Fxq 'lan #lan' "$linked/config/local-zones.txt"
    grep -Fxq 'VM_IP=10.1.2.54' "$linked/cache/.params-applied"
  )
  ok "подготовка и подмена Docker-файлов без записи через ссылки"
fi

bad=$WORK/bad
mkdir -p "$bad/config/conf.d" "$bad/lists" "$bad/cache"
cp "$ROOT/config.yaml" "$bad/config/config.yaml"
sed -i 's/127\.0\.0\.1:9099/0.0.0.0:9099/' "$bad/config/config.yaml"
if MOSDNS_REPO=$ROOT MOSDNS_DEST=$bad/config MOSDNS_LISTS_DIR=$bad/lists \
  MOSDNS_STATE_DIR=$bad/cache MOSDNS_APPLY_PARAMS=never \
  "$ROOT/docker/apply-params.sh"; then
  fail "конфигурация с API на 0.0.0.0 была принята"
fi
ok "отказ при API не на loopback"

# Кавычки YAML в секции api не меняют легитимную привязку к loopback.
sed "s/http: \"127\.0\.0\.1:9099\"/http: '127.0.0.1:9099'/" "$ROOT/config.yaml" > "$bad/config/config.yaml"
MOSDNS_REPO=$ROOT MOSDNS_DEST=$bad/config MOSDNS_LISTS_DIR=$bad/lists \
  MOSDNS_STATE_DIR=$bad/cache MOSDNS_APPLY_PARAMS=never \
  "$ROOT/docker/apply-params.sh" || fail "отклонён корректный loopback API в одинарных кавычках"

# up оставляет рабочие файлы контейнеру и передаёт запрос отдельно от отметки применения.
(
  startup=$WORK/startup
  startup_params=$WORK/startup.env
  input="$WORK/custom hosts.txt"
  printf '%s\r\n' 'dns.home.arpa 10.1.2.10' 'custom.home.arpa 10.1.2.42' '#lan: custom.lan 10.1.2.42' > "$input"
  cp "$WORK/params.env" "$startup_params"
  printf 'HOSTS_FILE="%s"\n' "$input" >> "$startup_params"
  mkdir "$WORK/up-mock"
  cat > "$WORK/up-mock/docker" <<'SH'
#!/bin/sh
case "$1" in
  info) exit 0 ;;
  compose) printf '%s\n' "$*" >> "$DOCKER_UP_CALLS"; exit "${DOCKER_UP_EXIT:-0}" ;;
esac
exit 1
SH
  chmod +x "$WORK/up-mock/docker"
  startup_up() {
    local status=0 expected=${DOCKER_UP_EXIT:-0}
    PATH="$WORK/up-mock:$PATH" DOCKER_UP_CALLS="$WORK/up-calls" MOSDNS_DOCKER_DATA=$startup \
      "$ROOT/docker/mosdns-docker.sh" up --bridge --params "$startup_params" "$@" || status=$?
    [ "$status" -eq "$expected" ] || fail "up вернул $status вместо $expected"
  }
  startup_apply() {
    local mode=$1
    shift
    MOSDNS_REPO=$ROOT MOSDNS_DEST=$startup/config MOSDNS_LISTS_DIR=$startup/lists \
      MOSDNS_STATE_DIR=$startup/cache MOSDNS_APPLY_PARAMS=$mode \
      VM_IP=10.1.2.53 GATEWAY=10.1.2.1 LOCAL_DNS=192.0.2.1 PTR_NETS=10.1.2.0/24 \
      BLOCK_AAAA=yes ENABLE_LAN_ZONE=yes "$ROOT/docker/apply-params.sh" "$@"
  }

  request=$startup/cache/.params-request
  applied=$startup/cache/.params-applied
  receipt=$startup/cache/.params-request-applied
  DOCKER_UP_EXIT=23 startup_up
  [ ! -e "$request" ] || fail "ошибка первого up оставила .params-request"

  startup_up
  [ ! -e "$startup/config/config.yaml" ] && [ ! -e "$applied" ] || fail "up изменил конфигурацию до запуска"
  read -r first_id kind < "$request"
  [ "$kind" = hosts ] || fail "up не передал пользовательский hosts"
  tail -n +2 "$request" | cmp - "$input"
  grep -q ' up .* --force-recreate$' "$WORK/up-calls" || fail "первый up не запросил запуск"

  if [ "$(uname -s)" = Linux ] && command -v flock >/dev/null 2>&1; then
    if startup_apply invalid --await-start > "$WORK/startup-invalid-mode.log" 2>&1; then
      fail "ожидающий запрос скрыл неверный режим применения"
    fi
    grep -Fq 'MOSDNS_APPLY_PARAMS должен быть once, always или never' "$WORK/startup-invalid-mode.log"
    startup_apply once --await-start
    [ ! -e "$applied" ] || fail "запрос подтверждён до запуска"
    grep -Fxq 'custom.lan 10.1.2.42 #lan' "$startup/config/hosts-home.txt"
    grep -Fxq 'dns.home.arpa 10.1.2.53' "$startup/config/hosts-home.txt"
    startup_apply once --recover
    [ ! -e "$applied" ] && [ ! -e "$receipt" ] || fail "откат подтвердил запрос"
    startup_apply once --await-start
    startup_apply once --accept-start
    grep -Fxq "$first_id" "$receipt"
    printf '%s\n' 'operator.home.arpa 10.1.2.43' >> "$startup/config/hosts-home.txt"
    startup_apply always --await-start
    startup_apply always --accept-start
    grep -Fxq 'operator.home.arpa 10.1.2.43' "$startup/config/hosts-home.txt" \
      || fail "повторный старт заново импортировал hosts"
    rm -- "$applied"
    startup_apply once --await-start
    startup_apply once --accept-start
    grep -Fxq 'operator.home.arpa 10.1.2.43' "$startup/config/hosts-home.txt" \
      || fail "удаление отметки параметров привело к повторному импорту hosts"
  else
    startup_apply always
  fi

  cp "$startup/config/hosts-home.txt" "$WORK/startup-hosts-before"
  cp "$applied" "$WORK/startup-marker-before"
  startup_up
  read -r same_id kind < "$request"
  [ "$same_id" = "$first_id" ] || fail "повторный up заменил запрос"
  tail -n 1 "$WORK/up-calls" | grep -q ' up -d --build$' || fail "обычный up запросил повторное создание контейнера"
  startup_up --force
  read -r forced_id kind < "$request"
  [ "$forced_id" != "$first_id" ] && [ "$kind" = hosts ] || fail "up --force не подготовил новый запрос"
  tail -n 1 "$WORK/up-calls" | grep -q ' up .* --force-recreate$' || fail "up --force не запросил повторное создание"
  cmp "$WORK/startup-hosts-before" "$startup/config/hosts-home.txt"
  cmp "$WORK/startup-marker-before" "$applied"
  DOCKER_UP_EXIT=23 startup_up --force
  read -r rolled_back_id kind < "$request"
  [ "$rolled_back_id" = "$forced_id" ] || fail "ошибка up --force не восстановила прежний .params-request"
)
ok "up передаёт запрос настроек контейнеру для подтверждения после запуска"

# При остановке контейнера mosdns-restart прерывается сразу, не ожидая нового PID.
(
  rst=$WORK/restart-stop
  mkdir -p "$rst"
  cp "$ROOT/config.yaml" "$rst/config.yaml"
  sleep 30 &
  dummy_pid=$!
  trap 'kill "$dummy_pid" 2>/dev/null || true; wait "$dummy_pid" 2>/dev/null || true' EXIT
  printf '%s\n' "$dummy_pid" > "$rst/mosdns.pid"
  : > "$rst/mosdns.pid.stopping"
  cat > "$rst/mock-lib.sh" <<SH
. "$ROOT/vm/common.sh"
mosdns_api_loopback() { return 0; }
SH
  start_ts=$(date +%s)
  if MOSDNS_DIR="$rst" MOSDNS_LIB="$rst/mock-lib.sh" MOSDNS_PIDFILE="$rst/mosdns.pid" \
    sh "$ROOT/docker/mosdns-restart.sh" 2>"$rst/err.log"; then
    fail "mosdns-restart должен отклонять перезапуск при наличии .stopping"
  fi
  elapsed=$(( $(date +%s) - start_ts ))
  [ "$elapsed" -lt 3 ] || fail "mosdns-restart ждал слишком долго ($elapsed с) при остановке"
  kill -0 "$dummy_pid" 2>/dev/null || fail "mosdns-restart убил процесс при .stopping"
  grep -Fq 'контейнер останавливается' "$rst/err.log"
)
ok "mosdns-restart прекращает работу при остановке контейнера"

# restore_pending_kit не подменяет неизменённые файлы (например, single-file bind mount).
(
  rpk=$WORK/restore-unchanged
  mkdir -p "$rpk/bin" "$rpk/etc" "$rpk/pending"
  printf 'same content\n' > "$rpk/etc/config.yaml"
  chmod 0644 "$rpk/etc/config.yaml"
  cp -p "$rpk/etc/config.yaml" "$rpk/pending/orig-1"
  printf '%s' "$rpk/etc/config.yaml" > "$rpk/pending/path-1"
  printf '1\n' > "$rpk/pending/count"
  cat > "$rpk/bin/mv" <<SH
#!/bin/sh
: > "$rpk/mv-called"
exit 1
SH
  chmod +x "$rpk/bin/mv"
  if ! command -v flock >/dev/null 2>&1; then
    printf '#!/bin/sh\nexit 0\n' > "$rpk/bin/flock"
    chmod +x "$rpk/bin/flock"
  fi
  MOSDNS_DIR="$rpk/etc" MOSDNS_PENDING_ROOT="$rpk" PATH="$rpk/bin:$PATH" sh -eu -c '
    . "$1"
    kit_pending=$2
    restore_pending_kit
  ' _ "$ROOT/vm/common.sh" "$rpk/pending"
  [ ! -e "$rpk/mv-called" ] || fail "restore_pending_kit вызвал mv для неизменённого файла"
)
ok "restore_pending_kit пропускает неизменённые файлы"

# --- docker compose config ----------------------------------------------------
compose_bin=$WORK/compose-bin
mkdir -p "$compose_bin"
cat > "$compose_bin/docker" <<'SH'
#!/bin/sh
case "$*" in
  'compose version') exit 0 ;;
  'compose '*\ config) printf 'offline-compose\n' ;;
  *) printf '%s\n' "$*" >> "$DOCKER_CALLS"; exit 1 ;;
esac
SH
printf '#!/bin/sh\nexit 1\n' > "$compose_bin/sudo"
chmod +x "$compose_bin/docker" "$compose_bin/sudo"
offline=$(PATH="$compose_bin:$PATH" DOCKER_CALLS="$WORK/docker-calls" \
  "$ROOT/docker/mosdns-docker.sh" config --params "$WORK/params.env") \
  || fail "compose config требует доступного демона"
[ "$offline" = offline-compose ] && [ ! -e "$WORK/docker-calls" ] \
  || fail "compose config обратился к демону"
if PATH="$compose_bin:$PATH" DOCKER_CALLS="$WORK/docker-calls" \
  MOSDNS_DOCKER_DATA="$WORK/"$'line\nbreak' \
  "$ROOT/docker/mosdns-docker.sh" config --params "$WORK/params.env" >/dev/null 2>&1; then
  fail "compose config принял перевод строки в пути к томам"
fi
ok "compose config без демона"

timeout_bin=$WORK/timeout-bin
mkdir "$timeout_bin"
cat > "$timeout_bin/docker" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$DOCKER_CALLS"
if [ "$*" = info ] && [ "${DOCKER_SCENARIO:-}" != sudo ]; then exec sleep 12; fi
exit 2
SH
cat > "$timeout_bin/sudo" <<'SH'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$DOCKER_CALLS"
case "$*" in
  '-n docker info') exit 0 ;;
  'docker compose '*\ logs\ --tail\ 100) exit 23 ;;
esac
exit 2
SH
chmod +x "$timeout_bin/docker" "$timeout_bin/sudo"
if PATH="$timeout_bin:$PATH" DOCKER_CALLS="$WORK/timeout-calls" MOSDNS_DOCKER_DATA="$WORK/timeout-data" \
  "$ROOT/docker/mosdns-docker.sh" up --bridge --params "$WORK/params.env" > "$WORK/docker-timeout.log" 2>&1; then
  fail "проверка Docker с зависшим клиентом завершилась успешно"
fi
grep -Fq 'Docker Engine не ответил за 8 с' "$WORK/docker-timeout.log" \
  || fail "нет диагностики тайм-аута Docker Engine"
[ "$(cat "$WORK/timeout-calls")" = info ] || fail "после тайм-аута вызван Compose или sudo"
[ ! -e "$WORK/timeout-data" ] || fail "up подготовил тома до проверки Docker Engine"
ok "тайм-аут проверки Docker Engine"

sudo_status=0
PATH="$timeout_bin:$PATH" DOCKER_CALLS="$WORK/sudo-calls" DOCKER_SCENARIO=sudo \
  "$ROOT/docker/mosdns-docker.sh" logs --bridge --params "$WORK/params.env" || sudo_status=$?
[ "$sudo_status" -eq 23 ] || fail "не выполнен Compose через sudo после отказа Docker"
grep -Fxq 'sudo -n docker info' "$WORK/sudo-calls"

# Проверка Zabbix sidecar overlay (без docker.sock и без публикации порта 9099)
[ -f "$ROOT/docker/Dockerfile.zabbix" ] || fail "отсутствует docker/Dockerfile.zabbix"
grep -Fq 'apk add --no-cache curl' "$ROOT/docker/Dockerfile.zabbix" || fail "Dockerfile.zabbix не ставит curl"
grep -Fq 'local-names.txt' "$ROOT/docker/apply-params.sh" || fail "apply-params.sh не сохраняет generated/local-names.txt"
python3 - "$ROOT/docker/docker-compose.zabbix.yml" "$ROOT/docker/zabbix-agent2-sidecar.conf" <<'PY'
import pathlib, sys, yaml

zbx_yaml = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
zbx_conf = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
doc = yaml.safe_load(zbx_yaml)
assert "9099" not in zbx_yaml and "docker.sock" not in zbx_yaml, "sidecar не должен упоминать 9099 или docker.sock"
svc = doc["services"]["zabbix-agent2"]
assert svc["network_mode"] == "service:mosdns"
assert svc["build"]["dockerfile"] == "Dockerfile.zabbix"
assert "mosdns-pve-zabbix:7.0" in svc["image"]
assert svc["cap_drop"] == ["ALL"]
assert "read_only" not in svc and "tmpfs" not in svc
assert "no-new-privileges:true" in svc["security_opt"]
assert "ports" not in svc
assert any(v.endswith(":/etc/zabbix/zabbix_agentd.d/mosdns.conf:ro") for v in svc["volumes"])
for v in svc["volumes"]:
    assert v.endswith(":ro"), f"том sidecar должен быть :ro: {v}"
for key in ("mosdns.api.up", "mosdns.metrics", "mosdns.metrics.lld", "mosdns.lists", "mosdns.mcp"):
    assert f"UserParameter={key}," in zbx_conf, key
PY
cfgs=$(bash -euo pipefail -c '
  source "$1/docker/mosdns-docker.sh"
  WITH_ZABBIX=1 DOCKER_NETWORK=macvlan
  compose_files
' _ "$ROOT")
grep -Fq 'docker-compose.zabbix.yml' <<< "$cfgs" || fail "--with-zabbix не подключил docker-compose.zabbix.yml"
ok "zabbix sidecar overlay (офлайн-проверка)"

if ! select_docker compose version; then
  [ "$smoke" != 1 ] || fail "для проверки образа требуется Docker Compose"
  printf 'пропуск: Docker Compose недоступен, проверка compose-файлов и smoke не запускались\n'
  exit 0
fi

"$ROOT/docker/mosdns-docker.sh" --params "$WORK/params.env" config > "$WORK/macvlan.yml"
python3 - "$WORK/macvlan.yml" <<'PY'
import sys
import yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
if "9099" in str(doc):
    sys.exit("в разобранном compose есть 9099")
svc = doc["services"]["mosdns"]
assert "NET_BIND_SERVICE" in svc["cap_add"]
assert "ALL" in svc["cap_drop"]
assert "ports" not in svc
assert svc["networks"]["lan"]["ipv4_address"] == "10.1.2.53"
lan = doc["networks"]["lan"]
assert lan["driver"] == "macvlan"
assert lan["driver_opts"]["parent"] == "vmbr1.10"
ipam = lan["ipam"]["config"][0]
assert ipam["subnet"] == "10.1.2.0/24"
assert ipam["gateway"] == "10.1.2.1"
assert ipam["ip_range"] == "10.1.2.53/32"
env = svc["environment"]
if isinstance(env, list):
    env = dict(item.split("=", 1) for item in env)
assert env["LOCAL_DNS"] == "192.0.2.1 tcp://192.0.2.2"
assert env["VM_IP"] == "10.1.2.53"
PY
ok "compose config macvlan"

relative_data="./space's \${MOSDNS_TEST_COMPONENT}"
(
  cd "$WORK"
  unset DOCKER_PUBLISH_IP
  MOSDNS_DOCKER_DATA="$relative_data" MOSDNS_TEST_COMPONENT=unexpected \
    "$ROOT/docker/mosdns-docker.sh" config --bridge --params "$WORK/params.env"
) > "$WORK/bridge.yml"
sed 's/^DOCKER_PUBLISH_IP=.*/DOCKER_PUBLISH_IP=/' "$WORK/params.env" > "$WORK/bridge-default.env"
(
  unset DOCKER_PUBLISH_IP
  "$ROOT/docker/mosdns-docker.sh" config --bridge --params "$WORK/bridge-default.env"
) > "$WORK/bridge-default.yml"
: > "$WORK/bridge-direct.env"
(
  unset DOCKER_PUBLISH_IP
  "${DOCKER_BIN[@]}" compose --project-directory "$ROOT/docker" \
    -f "$ROOT/docker/docker-compose.bridge.yml" --env-file "$WORK/bridge-direct.env" config
) > "$WORK/bridge-direct.yml"
python3 - "$WORK/bridge.yml" "$relative_data" \
  "$WORK/bridge-default.yml" "$WORK/bridge-direct.yml" <<'PY'
import sys
from pathlib import Path
import yaml

def published_ports(service):
    bindings = set()
    for port in service["ports"]:
        if isinstance(port, str):
            mapping, protocol = port.rsplit("/", 1)
            address, published, target = mapping.rsplit(":", 2)
        else:
            address = port.get("host_ip")
            published, target, protocol = port["published"], port["target"], port["protocol"]
        bindings.add((address, int(published), int(target), protocol))
    return bindings

doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
if "9099" in str(doc):
    sys.exit("в bridge compose есть 9099")
svc = doc["services"]["mosdns"]
assert published_ports(svc) == {("192.0.2.10", 53, 53, protocol) for protocol in ("udp", "tcp")}
for path in sys.argv[3:]:
    default_doc = yaml.safe_load(Path(path).read_text(encoding="utf-8"))
    actual = published_ports(default_doc["services"]["mosdns"])
    assert actual == {("127.0.0.1", 53, 53, protocol) for protocol in ("udp", "tcp")}, (path, actual)
assert "lan" not in (doc.get("networks") or {})
# Compose escapes literal dollar signs in its serialized YAML.
volumes = {item["target"]: Path(item["source"].replace("$$", "$")) for item in svc["volumes"]}
# Git Bash may leave a /tmp path containing a literal ${...} unconverted.
# The generated YAML is in the directory from which config was invoked.
root = (Path(sys.argv[1]).resolve().parent / sys.argv[2]).resolve()
assert volumes == {
    "/etc/mosdns": root / "config",
    "/etc/mosdns/lists": root / "lists",
    "/var/lib/mosdns": root / "cache",
}, volumes
PY
ok "compose config bridge"

"$ROOT/docker/mosdns-docker.sh" --with-zabbix --params "$WORK/params.env" config > "$WORK/macvlan-zabbix.yml"
python3 - "$WORK/macvlan-zabbix.yml" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
assert "zabbix-agent2" in doc["services"]
assert doc["services"]["zabbix-agent2"]["network_mode"] == "service:mosdns"
assert "ports" not in doc["services"]["zabbix-agent2"]
assert "9099" not in str(doc)
PY
ok "compose config --with-zabbix"

if [ "$smoke" = 0 ]; then
  printf 'пропуск: MOSDNS_DOCKER_SMOKE=0\n'
  exit 0
fi

# --- сборка и smoke -----------------------------------------------------------
if select_docker info; then
  DOCKER=("${DOCKER_BIN[@]}")
else
  case $? in
    124) engine_error="Docker Engine не ответил за $DOCKER_PROBE_SECONDS с" ;;
    *) engine_error='Docker Engine недоступен' ;;
  esac
  [ "$smoke" != 1 ] || fail "$engine_error"
  printf 'пропуск: %s, сборка образа и smoke не запускались\n' "$engine_error"
  exit 0
fi
run_id=${WORK##*.}
name=mosdns-pve-smoke-$run_id
cancel_name=$name-cancel
net=$name-net
image=mosdns-pve-smoke:$run_id
ssh_image=mosdns-pve-smoke:$run_id-ssh
openrc_image=mosdns-pve-smoke:$run_id-openrc
cleanup_smoke() {
  "${DOCKER[@]}" rm -fv "$name" "$cancel_name" >/dev/null 2>&1 || true
  "${DOCKER[@]}" network rm "$net" >/dev/null 2>&1 || true
  "${DOCKER[@]}" image rm "$openrc_image" "$ssh_image" "$image" >/dev/null 2>&1 || true
}
trap 'cleanup_smoke; rm -rf -- "$WORK"' EXIT

"${DOCKER[@]}" build -f "$ROOT/docker/Dockerfile" -t "$image" "$ROOT"
"${DOCKER[@]}" network create --internal "$net" >/dev/null
"${DOCKER[@]}" run -d --pull never --name "$name" \
  --network "$net" \
  --cap-drop ALL \
  --cap-add NET_BIND_SERVICE \
  --cap-add SETUID \
  --cap-add SETGID \
  --cap-add CHOWN \
  -e LOCAL_DNS=192.0.2.9 \
  -e PTR_NETS=192.0.2.0/24 \
  -e VM_IP=192.0.2.53 \
  -e GATEWAY=192.0.2.1 \
  -e BLOCK_AAAA=no \
  -e ENABLE_LAN_ZONE=no \
  -e MOSDNS_APPLY_PARAMS=always \
  -e UPDATE_LISTS_INTERVAL=0 \
  --mount type=volume,dst=/etc/mosdns \
  --mount type=volume,dst=/etc/mosdns/lists \
  --mount type=volume,dst=/var/lib/mosdns \
  "$image" >/dev/null

wait_smoke() {
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if "${DOCKER[@]}" exec "$name" /usr/local/sbin/mosdns-healthcheck; then
      return 0
    fi
    [ "$("${DOCKER[@]}" inspect -f '{{.State.Running}}' "$name")" = true ] || break
    sleep 5
  done
  "${DOCKER[@]}" logs "$name" >&2 || true
  fail "контейнер не прошёл healthcheck"
}
wait_smoke

# Штатная пара обновляется вместе, откатывается при ошибке запуска и сохраняет правки оператора.
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
cd /etc/mosdns
cp conf.d/forward-ad.yaml conf.d/smoke-previous-ad.yaml
sed 's@conf[.]d/forward-ad[.]yaml@conf.d/smoke-previous-ad.yaml@' config.yaml > /tmp/previous-stock-config.yaml
cp conf.d/forward-foreign.yaml /tmp/previous-stock-foreign.yaml
printf '\n# previous stock foreign\n' >> /tmp/previous-stock-foreign.yaml
cp /tmp/previous-stock-config.yaml config.yaml
cp /tmp/previous-stock-foreign.yaml conf.d/forward-foreign.yaml
main=$(sha256sum < config.yaml)
foreign=$(sha256sum < conf.d/forward-foreign.yaml)
printf '%s %s\n' "${main%% *}" "${foreign%% *}" > .mosdns-stock-config
cp .mosdns-stock-config /tmp/previous-stock-marker
cp conf.d/forward-ad.yaml /tmp/stock-forward-ad.yaml
cat > conf.d/forward-ad.yaml <<'YAML'
plugins:
  - tag: stock_candidate_failure
    type: unsupported_validation_fixture
YAML
SH
"${DOCKER[@]}" restart "$name" >/dev/null
wait_smoke
stock_logs=$("${DOCKER[@]}" logs "$name" 2>&1)
grep -Fq 'штатная конфигурация Docker не прошла проверку запуска' <<< "$stock_logs" || fail "штатная пара не прошла через проверку запуска"
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
cd /etc/mosdns
cmp /tmp/previous-stock-config.yaml config.yaml
cmp /tmp/previous-stock-foreign.yaml conf.d/forward-foreign.yaml
cmp /tmp/previous-stock-marker .mosdns-stock-config
test ! -e .mosdns-upgrade.pending
mv -f /tmp/stock-forward-ad.yaml conf.d/forward-ad.yaml
printf '\n# operator edit\n' >> conf.d/forward-foreign.yaml
cp conf.d/forward-foreign.yaml /tmp/stock-operator-foreign.yaml
SH
"${DOCKER[@]}" restart "$name" >/dev/null
wait_smoke
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
cd /etc/mosdns
cmp /tmp/previous-stock-config.yaml config.yaml
cmp /tmp/stock-operator-foreign.yaml conf.d/forward-foreign.yaml
cmp /tmp/previous-stock-marker .mosdns-stock-config
mv -f conf.d/forward-foreign.yaml conf.d/smoke-previous-foreign.yaml
cp /tmp/previous-stock-foreign.yaml conf.d/smoke-previous-foreign.yaml
ln -s smoke-previous-foreign.yaml conf.d/forward-foreign.yaml
SH
"${DOCKER[@]}" restart "$name" >/dev/null
wait_smoke
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
cd /etc/mosdns
cmp /tmp/previous-stock-config.yaml config.yaml
test -L conf.d/forward-foreign.yaml
cmp /tmp/previous-stock-foreign.yaml conf.d/forward-foreign.yaml
rm conf.d/forward-foreign.yaml
mv conf.d/smoke-previous-foreign.yaml conf.d/forward-foreign.yaml
chmod 0640 conf.d/forward-foreign.yaml
SH
"${DOCKER[@]}" restart "$name" >/dev/null
wait_smoke
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
. /usr/local/lib/mosdns/stock-config.sh
cd /etc/mosdns
cmp "$MOSDNS_SEED/config.yaml" config.yaml
cmp "$MOSDNS_SEED/conf.d/forward-foreign.yaml" conf.d/forward-foreign.yaml
test "$(cat .mosdns-stock-config)" = "$(stock_config_pair "$MOSDNS_SEED")"
test "$(stat -c '%a' conf.d/forward-foreign.yaml)" = 640
test ! -e .mosdns-upgrade.pending
SH
ok "Docker обновляет штатную пару, откатывает нерабочую и сохраняет правки и ссылки"

# Ошибка загрузки с новым шаблоном запускает сервис с предыдущей политикой.
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
. "$MOSDNS_LIB"
cd /etc/mosdns
cp conf.d/aaaa-policy.pass.yaml /tmp/startup-pass.yaml
cp conf.d/aaaa-policy.yaml /tmp/startup-active.yaml
cp generated/ptr-home.txt /tmp/startup-ptr.txt
cp generated/local-names.txt /tmp/startup-local-names.txt
cp /var/lib/mosdns/.params-applied /tmp/startup-params
cp hosts-home.txt /tmp/startup-hosts
mkdir -m 0700 "$kit_pending"
save_snapshot_file "$kit_pending" 1 /etc/mosdns/hosts-home.txt
printf '1\n' > "$kit_pending/count"
printf '# публикация комплекта прервана\n' >> hosts-home.txt
cat > conf.d/aaaa-policy.pass.yaml <<'YAML'
plugins:
  - tag: startup_failure_fixture
    type: unsupported_validation_fixture
YAML
SH
"${DOCKER[@]}" restart "$name" >/dev/null
wait_smoke
startup_logs=$("${DOCKER[@]}" logs "$name" 2>&1)
grep -Fq 'новые параметры Docker не прошли проверку запуска' <<< "$startup_logs" \
  || fail "нет отката параметров после ошибки загрузки"
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
cd /etc/mosdns
cmp /tmp/startup-active.yaml conf.d/aaaa-policy.yaml
cmp /tmp/startup-ptr.txt generated/ptr-home.txt
cmp /tmp/startup-local-names.txt generated/local-names.txt
cmp /tmp/startup-params /var/lib/mosdns/.params-applied
cmp /tmp/startup-hosts hosts-home.txt
test ! -e .mosdns-params.pending
test ! -e .mosdns-upgrade.pending
mv -f /tmp/startup-pass.yaml conf.d/aaaa-policy.pass.yaml
SH
ok "Docker откатывает неподтверждённые параметры и восстанавливает DNS"

# Второй слушатель на том же порту должен дать ошибку даже при рабочем /metrics.
"${DOCKER[@]}" exec -i "$name" python3 -B - <<'PY'
import socket
import subprocess

with socket.socket() as extra:
    extra.bind(("127.0.0.2", 9099))
    extra.listen()
    check = subprocess.run(["/usr/local/sbin/mosdns-healthcheck"], check=False)
    if check.returncode == 0:
        raise SystemExit("healthcheck принял дополнительный слушатель на порту API")
PY
wait_smoke

# Отключение одного транспорта на порту 53 должно изменить результат healthcheck.
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
config=/etc/mosdns/config.yaml
cp "$config" /tmp/health-config.yaml
probe() {
  port=$1
  shift
  test "$(dig -r +short +time=1 +tries=1 -p "$port" @127.0.0.1 wb.home.arpa A "$@")" = 10.10.10.2
}
for kind in tcp udp; do
  sed "/type: ${kind}_server/,/listen:/s/listen: .*/listen: \"0.0.0.0:1053\"/" /tmp/health-config.yaml > "$config"
  mosdns-restart
  case "$kind" in
    tcp) probe 53 +notcp +ignore; probe 1053 +tcp ;;
    udp) probe 53 +tcp; probe 1053 +notcp +ignore ;;
  esac
  curl -fsS --max-time 3 http://127.0.0.1:9099/metrics >/dev/null
  if output=$(/usr/local/sbin/mosdns-healthcheck 2>&1); then
    printf 'healthcheck принял отсутствие %s на порту 53\n' "$kind" >&2
    exit 1
  fi
  printf '%s\n' "$output" | grep -F "DNS не отвечает по $kind на 127.0.0.1:53"
done
cp /tmp/health-config.yaml "$config"
mosdns-restart
SH
wait_smoke
ok "healthcheck требует DNS по UDP и TCP на порту 53"

"${DOCKER[@]}" exec "$name" sh -c 'grep -q "http: \"127.0.0.1:9099\"" /etc/mosdns/config.yaml'
metrics=$("${DOCKER[@]}" exec "$name" curl -fsS --max-time 3 http://127.0.0.1:9099/metrics)
printf '%s\n' "$metrics" | grep -q '^mosdns_' || fail "нет метрик mosdns"
answer=$("${DOCKER[@]}" exec "$name" dig +time=2 +tries=1 +short @127.0.0.1 dns.home.arpa A)
[ "$answer" = 192.0.2.53 ] || fail "dns.home.arpa из контейнера: '$answer'"
wb=$("${DOCKER[@]}" exec "$name" dig +time=2 +tries=1 +short @127.0.0.1 wb.home.arpa A)
[ "$wb" = 10.10.10.2 ] || fail "wb.home.arpa из контейнера: '$wb'"
"${DOCKER[@]}" exec "$name" mosdns-ctl check >/dev/null || fail "mosdns-ctl check внутри контейнера завершился ошибкой"

pid=$("${DOCKER[@]}" exec "$name" cat /run/mosdns/mosdns.pid)
uid=$("${DOCKER[@]}" exec "$name" sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' "/proc/${pid}/status")
[ "$uid" = 10053 ] || fail "процесс mosdns запущен от uid $uid, ожидался 10053"
capeff=$("${DOCKER[@]}" exec "$name" sed -n 's/^CapEff:[[:space:]]*//p' "/proc/${pid}/status")
capeff=$((16#$capeff))
[ "$capeff" = $((1 << 10)) ] || fail "CapEff процесса mosdns = $capeff, ожидался только NET_BIND_SERVICE"

if "${DOCKER[@]}" port "$name" | grep -q .; then
  fail "у контейнера опубликованы порты: $("${DOCKER[@]}" port "$name")"
fi

cip=$("${DOCKER[@]}" inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name")
[ -n "$cip" ] || fail "у контейнера нет IPv4-адреса"
# shellcheck disable=SC2016  # Переменные раскрывает shell соседнего контейнера.
"${DOCKER[@]}" run --rm --pull never --network "$net" --cap-drop ALL --entrypoint /bin/sh "$image" -ec '
  for transport in +notcp +tcp; do
    answer=$(dig "$transport" +time=2 +tries=1 +short "@$1" dns.home.arpa A)
    if [ "$answer" != 192.0.2.53 ]; then
      printf "DNS из соседнего контейнера (%s): %s\n" "$transport" "$answer" >&2
      exit 1
    fi
  done
  if curl --noproxy "*" --proto "=http" -sS --max-time 2 "http://$1:9099/metrics" >/dev/null 2>&1; then
    printf "API доступен из соседнего контейнера\n" >&2
    exit 1
  fi
' peer "$cip"
ok "smoke: DNS по UDP/TCP из соседнего контейнера и API только на loopback"

tini_uid=$("${DOCKER[@]}" exec "$name" sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' /proc/1/status)
[ "$tini_uid" = 10053 ] || fail "tini запущен от uid $tini_uid, ожидался 10053"
cache_routes=$("${DOCKER[@]}" exec --user 10053:10053 "$name" cat /var/lib/mosdns/cache-routes.sha256)
# shellcheck disable=SC2016  # Переменные раскрывает оболочка контейнера.
"${DOCKER[@]}" exec --user 10053:10053 "$name" sh -ec '
  . "$MOSDNS_LIB"
  sed -i -e "/^api:$/c api: {http: \"127.0.0.1:9099\"}" -e "/^  http:/d" /etc/mosdns/config.yaml
  mkdir -m 0700 "$kit_pending"
  save_snapshot_file "$kit_pending" 1 /etc/mosdns/hosts-home.txt
  sed -i "/^dns.home.arpa[[:space:]]/s/192\.0\.2\.53/192.0.2.58/" "$kit_pending/orig-1"
  grep -Eq "^dns.home.arpa[[:space:]]+192\.0\.2\.58" "$kit_pending/orig-1"
  printf "1\n" > "$kit_pending/count"
  mkdir -m 0700 /etc/mosdns/lists/.update.fixture
  printf "pending\n" > /etc/mosdns/lists/.update.fixture/pending
  mkdir -m 0700 /etc/mosdns/lists/.pending
  cp -p /etc/mosdns/lists/*.txt /etc/mosdns/lists/.pending/
  printf "domain:interrupted.example\n" > /etc/mosdns/lists/ru-domains.txt
  printf "\nlocal-route.example\n" >> /etc/mosdns/extra-ru.txt
'
mkdir -m 0700 "$WORK/ownership"
printf 'operator\n' > "$WORK/ownership/file"
chmod 0600 "$WORK/ownership/file"
"${DOCKER[@]}" cp "$WORK/ownership" "$name:/etc/mosdns/ownership"
"${DOCKER[@]}" stop --time 10 "$name" >/dev/null
exit_code=$("${DOCKER[@]}" inspect -f '{{.State.ExitCode}}' "$name")
if [ "$exit_code" != 0 ]; then
  "${DOCKER[@]}" logs --tail 25 "$name" >&2 || true
  fail "контейнер завершился с кодом $exit_code после docker stop"
fi
ok "штатная остановка контейнера"

"${DOCKER[@]}" start "$name" >/dev/null
wait_smoke
# shellcheck disable=SC2016  # Переменные раскрывает оболочка контейнера.
"${DOCKER[@]}" exec --user 10053:10053 "$name" sh -ec '
  grep -Fxq "api: {http: \"127.0.0.1:9099\"}" /etc/mosdns/config.yaml
  grep -Fxq pending /etc/mosdns/lists/.update.fixture/pending
  grep -Fxq operator /etc/mosdns/ownership/file
  test ! -e /etc/mosdns/lists/.pending
  test ! -e /etc/mosdns/.mosdns-upgrade.pending
  for transport in +notcp +tcp; do
    test "$(dig -r +short +time=1 +tries=1 "$transport" @127.0.0.1 dns.home.arpa A)" = 192.0.2.53
  done
  cmp /etc/mosdns/lists/ru-domains.txt /usr/local/share/mosdns-seed/lists/ru-domains.txt
'
cache_after=$("${DOCKER[@]}" exec --user 10053:10053 "$name" cat /var/lib/mosdns/cache-routes.sha256)
[ "$cache_after" != "$cache_routes" ] || fail "контейнер сохранил прежний отпечаток маршрутов"
restart_logs=$("${DOCKER[@]}" logs "$name" 2>&1)
grep -Fq 'Сброшен сохранённый DNS-кэш' <<< "$restart_logs" || fail "контейнер загрузил кеш прежних маршрутов"
ok "повторный запуск с восстановлением списков и сбросом кеша прежних маршрутов"

# Прерванная публикация .lan и списков сохраняет снимки до готовности нового процесса.
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" sh -eu <<'SH'
. "$MOSDNS_LIB"
zones=$MOSDNS_DIR/local-zones.txt
config=$MOSDNS_DIR/config.yaml
lists=$MOSDNS_DIR/lists
cp "$zones" /tmp/docker-zones-before
cp "$config" /tmp/docker-config-before
cp "$lists/ru-domains.txt" /tmp/docker-list-before
mkfifo -m 0600 /tmp/docker-recovery.fifo
mkdir -m 0700 "$kit_pending"
save_snapshot_file "$kit_pending" 1 "$zones"
save_snapshot_file "$kit_pending" 2 "$config"
printf '2\n' > "$kit_pending/count"
cat >> "$kit_pending/orig-2" <<'YAML'
  - type: ip_set
    args:
      files: ["/tmp/docker-recovery.fifo"]
YAML
touch "$kit_pending/.switch"
sed -i 's/^#lan: lan$/lan #lan/' "$zones"
grep -Fxq 'lan #lan' "$zones"
mkdir -m 0700 "$lists/.pending"
cp -p "$lists"/*.txt "$lists/.pending/"
printf 'domain:interrupted-docker-list.test\n' > "$lists/ru-domains.txt"
kill -TERM "$(cat "$MOSDNS_PIDFILE")"
SH
"${DOCKER[@]}" exec --user 10053:10053 -i "$name" python3 -B - <<'PY'
import errno
import os
import signal
import subprocess
import time
from pathlib import Path

kit = Path("/etc/mosdns/.mosdns-upgrade.pending")
lists = Path("/etc/mosdns/lists/.pending")
pid_file = Path("/run/mosdns/mosdns.pid")
locks = (kit.with_suffix(".pending.flock"), lists.parent / ".publish.flock")


def loading(previous=None):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        try:
            pid = int(pid_file.read_text().strip())
        except FileNotFoundError:
            pid = None
        if pid is not None and pid != previous:
            try:
                writer = os.open("/tmp/docker-recovery.fifo", os.O_WRONLY | os.O_NONBLOCK)
            except OSError as error:
                if error.errno != errno.ENXIO:
                    raise
            else:
                return pid, writer
        time.sleep(0.1)
    raise SystemExit("восстановленный mosdns не дошёл до последнего плагина")


def check_snapshots():
    if not kit.is_dir() or not lists.is_dir():
        raise SystemExit("Docker удалил снимок до загрузки mosdns")
    for lock in locks:
        if subprocess.run(["flock", "-n", "-E", "75", lock, "true"]).returncode != 75:
            raise SystemExit(f"снимок не защищён блокировкой: {lock}")


first, writer = loading()
try:
    check_snapshots()
    os.kill(first, signal.SIGKILL)
finally:
    os.close(writer)
_, writer = loading(first)
with os.fdopen(writer, "wb") as stream:
    check_snapshots()
    stream.write(b"127.0.0.1/32\n")
PY
wait_smoke
"${DOCKER[@]}" exec --user 10053:10053 "$name" sh -ec '
  test ! -e /etc/mosdns/.mosdns-upgrade.pending
  test ! -e /etc/mosdns/lists/.pending
  cmp /tmp/docker-zones-before /etc/mosdns/local-zones.txt
  cmp /tmp/docker-list-before /etc/mosdns/lists/ru-domains.txt
  cp /tmp/docker-config-before /etc/mosdns/config.yaml
  rm /tmp/docker-recovery.fifo
'
ok "автоперезапуск Docker сохраняет снимки до подтверждения DNS"

"${DOCKER[@]}" exec --user 10053:10053 "$name" mosdns-restart
wait_smoke
ok "штатный перезапуск с проверенной привязкой API"

# Другой loopback-порт проверяет отказ без каких-либо внешних слушателей.
# shellcheck disable=SC2016  # PID и пути раскрывает оболочка тестового контейнера.
"${DOCKER[@]}" exec --user 10053:10053 "$name" sh -ec '
  pid=$(cat /run/mosdns/mosdns.pid)
  sed -i "s/127\.0\.0\.1:9099/127.0.0.1:9100/" /etc/mosdns/config.yaml
  if mosdns-restart > /tmp/restart-refused.log 2>&1; then
    printf "Не отклонён перезапуск с изменённым портом API\n" >&2
    exit 1
  fi
  grep -Fq "API mosdns должен слушать только 127.0.0.1:9099" /tmp/restart-refused.log
  test "$(cat /run/mosdns/mosdns.pid)" = "$pid"
  kill -0 "$pid"
  /usr/local/sbin/mosdns-healthcheck
  kill -TERM "$pid"
'
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  [ "$("${DOCKER[@]}" inspect -f '{{.State.Running}}' "$name")" = true ] || break
  sleep 1
done
[ "$("${DOCKER[@]}" inspect -f '{{.State.Running}} {{.State.ExitCode}}' "$name")" = 'false 1' ] \
  || fail "контейнер продолжил работу после остановки процесса с неверной настройкой API"
api_logs=$("${DOCKER[@]}" logs "$name" 2>&1)
grep -Fq 'API mosdns должен слушать только 127.0.0.1:9099' <<< "$api_logs" || fail "нет диагностики проверки API при повторном запуске"
ok "отказ от перезапуска и автоматического запуска при изменившемся порте API"

# Первая загрузка ждёт TCP на порту 53. Штатная остановка прерывает загрузку.
slow_curl=$(cat <<'SH'
#!/bin/sh
trap 'printf "cancelled\n" > /var/lib/mosdns/curl-result; exit 1' TERM
sleep 60 &
printf 'started\n' > /var/lib/mosdns/curl-started
wait "$!"
SH
)
# shellcheck disable=SC2016  # Аргумент раскрывает shell тестового контейнера.
"${DOCKER[@]}" run -d --pull never --name "$cancel_name" --network "$net" --no-healthcheck \
  --cap-drop ALL --cap-add NET_BIND_SERVICE --cap-add SETUID --cap-add SETGID --cap-add CHOWN \
  -e UPDATE_LISTS_INTERVAL=86400 -e MOSDNS_APPLY_PARAMS=never \
  --mount type=volume,dst=/var/lib/mosdns \
  --entrypoint /bin/sh "$image" -ec '
    printf "%s\n" "$1" > /usr/local/bin/curl
    chmod 0755 /usr/local/bin/curl
    cp /usr/local/share/mosdns-seed/config.yaml /etc/mosdns/config.yaml
    sed -i "/type: tcp_server/,/listen:/s/listen: .*/listen: \"0.0.0.0:1053\"/" /etc/mosdns/config.yaml
    exec /usr/local/sbin/docker-entrypoint.sh
  ' setup "$slow_curl" >/dev/null
"${DOCKER[@]}" exec -i "$cancel_name" sh -eu <<'SH'
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  if [ "$(dig -r +short +time=1 +tries=1 +notcp +ignore @127.0.0.1 wb.home.arpa A 2>/dev/null)" = 10.10.10.2 ]; then
    break
  fi
  sleep 1
done
test "$(dig -r +short +time=1 +tries=1 +tcp -p 1053 @127.0.0.1 wb.home.arpa A)" = 10.10.10.2
sleep 2
if [ -e /var/lib/mosdns/curl-started ]; then
  printf 'Первая загрузка списков началась при недоступном TCP на порту 53\n' >&2
  exit 1
fi
SH
"${DOCKER[@]}" exec --user 10053:10053 "$cancel_name" sh -ec '
  cp /usr/local/share/mosdns-seed/config.yaml /etc/mosdns/config.yaml
  mosdns-restart
'
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  if "${DOCKER[@]}" exec "$cancel_name" test -f /var/lib/mosdns/curl-started 2>/dev/null; then break; fi
  sleep 1
done
if ! "${DOCKER[@]}" exec "$cancel_name" test -f /var/lib/mosdns/curl-started; then
  "${DOCKER[@]}" logs --tail 25 "$cancel_name" >&2 || true
  fail "фоновое обновление списков не дошло до загрузки"
fi
"${DOCKER[@]}" stop --time 10 "$cancel_name" >/dev/null
exit_code=$("${DOCKER[@]}" inspect -f '{{.State.ExitCode}}' "$cancel_name")
[ "$exit_code" = 0 ] || fail "docker stop во время загрузки завершился с кодом $exit_code"
"${DOCKER[@]}" cp "$cancel_name:/var/lib/mosdns/curl-result" "$WORK/curl-result"
grep -Fxq cancelled "$WORK/curl-result" || fail "загрузчик не получил сигнал остановки"
"${DOCKER[@]}" cp "$cancel_name:/etc/mosdns/lists" "$WORK/cancelled-lists"
if compgen -G "$WORK/cancelled-lists/.update.*" >/dev/null; then
  fail "остался временный каталог прерванного обновления"
fi
ok "первая загрузка списков ждёт UDP/TCP, штатная остановка прерывает загрузку"

# Проверяем ct-prep с настоящим OpenSSH на чистом Alpine из той же закреплённой базы.
ssh_context=$WORK/ssh
mkdir -p "$ssh_context"
cp "$ROOT/installer/remote/ct-prep.sh" "$ssh_context/ct-prep.sh"
sed -n '/^FROM alpine:/ { p; q; }' "$ROOT/docker/Dockerfile" > "$ssh_context/Dockerfile"
[ -s "$ssh_context/Dockerfile" ] || fail "не удалось найти базовый Alpine для теста SSH"
cat >> "$ssh_context/Dockerfile" <<'DOCKERFILE'
COPY ct-prep.sh /tmp/ct-prep.sh
RUN set -eu; \
    test ! -e /etc/ssh/ssh_host_ed25519_key.pub; \
    trap 'rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub' EXIT; \
    sh /tmp/ct-prep.sh; \
    command -v flock >/dev/null; \
    before=$(sha256sum /etc/ssh/ssh_host_ed25519_key.pub); \
    sh /tmp/ct-prep.sh; \
    test "$before" = "$(sha256sum /etc/ssh/ssh_host_ed25519_key.pub)"; \
    config=$(sshd -T); \
    printf '%s\n' "$config" | grep -Fixq 'pubkeyauthentication yes'; \
    printf '%s\n' "$config" | grep -Fixq 'passwordauthentication no'; \
    printf '%s\n' "$config" | grep -Fixq 'kbdinteractiveauthentication no'; \
    printf '%s\n' "$config" | grep -Eiq '^permitrootlogin (without-password|prohibit-password)$'
DOCKERFILE
"${DOCKER[@]}" build -t "$ssh_image" "$ssh_context"
ok "подготовка SSH на чистом Alpine и повторное использование ключей узла"

# Служба OpenRC использует тот же mosdns, но запускается с файлами для VM/LXC.
openrc_context=$WORK/openrc
mkdir -p "$openrc_context"
cp "$ROOT/vm/openrc-mosdns" "$ROOT/vm/mosdns-ctl.sh" "$ROOT/tests/openrc-mosdns-test.sh" "$openrc_context/"
printf 'FROM %s\n' "$image" > "$openrc_context/Dockerfile"
cat >> "$openrc_context/Dockerfile" <<'DOCKERFILE'
RUN apk add --no-cache openrc \
    && mkdir -p /run/openrc \
    && touch /run/openrc/softlevel /run/mosdns-openrc-test \
    && cp -a /usr/local/share/mosdns-seed/. /etc/mosdns/
COPY --chmod=0755 openrc-mosdns /etc/init.d/mosdns
COPY --chmod=0755 mosdns-ctl.sh /usr/local/sbin/mosdns-ctl
COPY --chmod=0755 openrc-mosdns-test.sh /tmp/openrc-mosdns-test.sh
DOCKERFILE
"${DOCKER[@]}" build -t "$openrc_image" "$openrc_context"
"${DOCKER[@]}" run --rm --pull never --network none --no-healthcheck \
  --sysctl net.ipv4.ip_unprivileged_port_start=53 \
  --entrypoint /bin/sh "$openrc_image" /tmp/openrc-mosdns-test.sh
ok "запуск, перезапуск и автоматическое восстановление службы OpenRC"
