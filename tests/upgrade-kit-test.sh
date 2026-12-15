#!/bin/bash
# Офлайн-тест безопасного обновления комплекта на VM (vm/upgrade-kit.sh).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
ORIGINAL_FOREIGN="$ROOT/tests/fixtures/forward-foreign-original.yaml"
DOH_GUARD_FOREIGN="$ROOT/tests/fixtures/forward-foreign-doh-guard.yaml"

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"
tests_use_trial_port

fail() { printf '%s\n' "$*" >&2; exit 1; }

mkdir -p "$WORK/bin"
cat "$ROOT/vm/common.sh" "$ROOT/tests/fixtures/mock-trial-mosdns.sh" > "$WORK/common.sh"
cp "$ROOT/vm/mosdns_kit.py" "$WORK/mosdns_kit.py"
export MOSDNS_LIB="$WORK/common.sh"
export REAL_SLEEP REAL_MV RESTART_COUNT="$WORK/restarts"
export MOCK_CONFIG_CONV="$ROOT/tests/fixtures/mosdns-config-conv.py" PROBE_LOG="$WORK/probe-log"
printf '0\n' > "$RESTART_COUNT"
REAL_SLEEP=$(command -v sleep)
REAL_MV=$(command -v mv)

cat > "$WORK/bin/mosdns" <<'SH'
#!/bin/sh
if [ "${1:-}:${2:-}" = config:conv ]; then
  exec python3 -B "$MOCK_CONFIG_CONV" "$4" "$6"
fi
[ "${TRIAL_SCENARIO:-}" != fail ] || exit 1
while :; do "$REAL_SLEEP" 0.1; done
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
port=$7
host=$8
count=$(cat "$RESTART_COUNT")
transport=udp
case " $* " in
  *' +tcp '*) transport=tcp ;;
esac
printf '%s %s %s %s\n' "$count" "$transport" "$host" "$port" >> "$PROBE_LOG"
if [ "${DNS_SCENARIO:-}" = local-mixed ]; then
  printf '%s %s %s %s\n' "$count" "$transport" "$port" "$9" >> "$PROBE_LOG.local"
  case "$transport:$port" in
    tcp:"$((TRIAL_PORT + 2))"|tcp:15479)
      printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 100\n'
      exit 0
      ;;
  esac
fi
if [ "$9" = dns.home.arpa ]; then
  case "${DNS_SCENARIO:-}:$count:$transport" in
    local-missing:1:tcp|local-missing-rollback:1:tcp|local-missing-rollback:2:tcp)
      printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 100\n'
      exit 0
      ;;
  esac
  address=10.10.10.53
  if [ "${DNS_SCENARIO:-}:$count:$transport" = local-trial-wrong:0:udp ]; then address=10.10.10.54; fi
  printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 100\n;; ANSWER SECTION:\ndns.home.arpa. 60 IN A %s\n' "$address"
  exit 0
fi
if [ "$transport" = tcp ]; then
  case "${DNS_SCENARIO:-}:$count" in
    tcp-trial:0|tcp-fail:1|tcp-fail-rollback:1|tcp-fail-rollback:2) exit 9 ;;
  esac
fi
if [ "$port" = "$CHECK_PORT" ] && [ "${DNS_SCENARIO:-}" = servfail ] && [ "$count" = 1 ]; then
  printf ';; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 100\n'
  exit 0
fi
printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 100\n'
SH
cat > "$WORK/bin/restart-test" <<'SH'
#!/bin/sh
count=$(cat "$RESTART_COUNT")
printf '%s\n' "$((count + 1))" > "$RESTART_COUNT"
if [ "${UPGRADE_INTERRUPTION:-}" = restart ]; then
  kill -KILL "$(cat "$UPGRADE_PID_FILE")"
  exit 1
fi
[ "$count" -ne 0 ] || [ "${RESTART_SCENARIO:-}" != fail ]
SH
cat > "$WORK/bin/mv" <<'SH'
#!/bin/sh
if [ "${UPGRADE_INTERRUPTION:-}" = config ] && [ "${3:-}" = "$MOSDNS_DIR/config.yaml" ]; then
  "$REAL_MV" "$@" || exit 1
  kill -KILL "$(cat "$UPGRADE_PID_FILE")"
  exit 0
fi
if [ "${UPGRADE_INTERRUPTION:-}" = stage ] && [ "${3:-}" = "$MOSDNS_DIR/config.yaml" ]; then
  kill -KILL "$(cat "$UPGRADE_PID_FILE")"
  exit 1
fi
if [ "${UPGRADE_INTERRUPTION:-}" = restore-fail ] && [ "${3:-}" = "$MOSDNS_DIR/config.yaml" ]; then
  case "${2:-}" in */.mosdns-restore.*/item) exit 1 ;; esac
fi
exec "$REAL_MV" "$@"
SH
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*)
    if ! command -v flock >/dev/null 2>&1; then
      cp "$WORK/bin/sleep" "$WORK/bin/flock"
    fi ;;
esac
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

export MOSDNS_BIN="$WORK/bin/mosdns" CHECK_PORT=15553 RESTART_CMD=restart-test
export MAINTENANCE_LOCK="$WORK/upgrade.lock"

setup_vm() {
  rm -rf -- "$WORK/vm"
  export MOSDNS_DIR="$WORK/vm/etc/mosdns"
  export MOSDNS_LIB_DIR="$WORK/vm/usr/local/lib/mosdns"
  export MOSDNS_SBIN_DIR="$WORK/vm/usr/local/sbin"
  export INIT_DIR="$WORK/vm/etc/init.d"
  export CONFD_DIR="$WORK/vm/etc/conf.d"
  export SYSCTL_DIR="$WORK/vm/etc/sysctl.d"
  export LOGROTATE_DIR="$WORK/vm/etc/logrotate.d"
  export PERIODIC_DIR="$WORK/vm/etc/periodic/daily"
  export ZABBIX_LIBEXEC_DIR="$WORK/vm/usr/local/libexec"
  export ZABBIX_CONFD_DIR="$WORK/vm/etc/zabbix/zabbix_agent2.d"
  mkdir -p "$MOSDNS_DIR/conf.d" "$MOSDNS_DIR/lists" "$MOSDNS_DIR/generated" \
    "$MOSDNS_LIB_DIR" "$MOSDNS_SBIN_DIR" "$INIT_DIR" "$CONFD_DIR" "$SYSCTL_DIR" \
    "$LOGROTATE_DIR" "$PERIODIC_DIR" "$ZABBIX_LIBEXEC_DIR" \
    "$WORK/vm/etc/zabbix/zabbix_agent2.d"

  # Имитируем старую установленную VM с пользовательским listen и своими конфигами
  sed 's/listen: "0\.0\.0\.0:53"/listen: "10.10.10.53:53"/g' "$ROOT/config.yaml" > "$MOSDNS_DIR/config.yaml"
  printf '# старый mosdns-ctl\n' > "$MOSDNS_SBIN_DIR/mosdns-ctl"
  printf '# старый update-lists\n' > "$MOSDNS_SBIN_DIR/mosdns-update-lists"
  printf '# старый zabbix-metrics\n' > "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh"
  printf 'custom.home.arpa 10.10.10.42\n' > "$MOSDNS_DIR/hosts-home.txt"
  printf 'home.arpa\n' > "$MOSDNS_DIR/local-zones.txt"
  printf '10.10.10.0/24\n' > "$MOSDNS_DIR/ptr-nets.txt"
  printf '10.0.0.0/8\n127.0.0.0/8\n' > "$MOSDNS_DIR/lan-clients.txt"
  printf 'domain:custom-allow.example\n' > "$MOSDNS_DIR/allow-domains.txt"
  printf 'domain:custom-force.example\n' > "$MOSDNS_DIR/force-block.txt"
  printf 'domain:custom-extra.example\n' > "$MOSDNS_DIR/extra-block.txt"
  printf 'domain:custom-ru.example\n' > "$MOSDNS_DIR/extra-ru.txt"
  printf '10.0.0.0/8\n' > "$MOSDNS_DIR/private-nets.txt"
  printf '127.0.0.0/8\n' > "$MOSDNS_DIR/bogus-ips.txt"
  printf 'THREAT_DOMAIN_URLS="https://hub.mscs.ru/feeds/domain-blocklist"\n' > "$MOSDNS_DIR/update-lists.conf"
  printf 'my-secret-token\n' > "$MOSDNS_DIR/threat-feed.token"
  cp "$ROOT/mosdns/conf.d/forward-local.yaml" "$MOSDNS_DIR/conf.d/forward-local.yaml"
  printf '# custom local\n' >> "$MOSDNS_DIR/conf.d/forward-local.yaml"
  cp "$ORIGINAL_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml"
  cp "$ROOT/mosdns/conf.d/aaaa-policy.block.yaml" "$MOSDNS_DIR/conf.d/aaaa-policy.yaml"
  printf 'export MOSDNS_QUERY_LOG=1\n' > "$CONFD_DIR/mosdns"
  printf 'Server=10.10.10.100\n' > "$WORK/vm/etc/zabbix/zabbix_agent2.d/mosdns.conf"
  printf '0\n' > "$RESTART_COUNT"
  : > "$PROBE_LOG"
}

upgrade() { sh "$ROOT/vm/upgrade-kit.sh" "$@"; }

# Пробное дерево не должно менять содержимое по ссылке в рабочей конфигурации.
setup_vm
template="$MOSDNS_DIR/conf.d/aaaa-policy.pass.yaml"
policy_target="$WORK/saved-policy.yaml"
printf '# исходное содержимое\n' > "$WORK/policy-before.yaml"
cp "$WORK/policy-before.yaml" "$policy_target"
if ln -s "$policy_target" "$template" 2>/dev/null && [ -L "$template" ]; then
  if TRIAL_SCENARIO=fail upgrade --from "$ROOT" > "$WORK/symlink-trial.log" 2>&1; then
    fail "принят заведомо неуспешный пробный запуск"
  fi
  cmp -s "$policy_target" "$WORK/policy-before.yaml" || fail "пробная копия изменила файл по ссылке"
  [ "$(readlink "$template")" = "$policy_target" ] || fail "пробный запуск заменил рабочую ссылку"
  [ "$(cat "$RESTART_COUNT")" = 0 ] || fail "пробный запуск перезапустил службу"

  missing_target="$WORK/missing-forward-ad.yaml"
  ln -s "$missing_target" "$MOSDNS_DIR/conf.d/forward-ad.yaml"
  dry_out=$(upgrade --from "$ROOT" --dry-run)
  printf '%s\n' "$dry_out" | grep -Fxq "СОХРАНИТЬ  $MOSDNS_DIR/conf.d/forward-ad.yaml" \
    || fail "dry-run предложил заменить сохраняемую ссылку с недоступным файлом"
  rm -- "$MOSDNS_DIR/conf.d/forward-ad.yaml"

  if RESTART_SCENARIO=fail upgrade --from "$ROOT" > "$WORK/symlink-restart.log" 2>&1; then
    fail "принят заведомо неуспешный перезапуск"
  fi
  cmp -s "$policy_target" "$WORK/policy-before.yaml" || fail "откат изменил файл по ссылке"
  [ "$(readlink "$template")" = "$policy_target" ] || fail "откат не восстановил ссылку"

  upgrade --from "$ROOT"
  [ ! -L "$template" ] || fail "при обновлении не заменён штатный шаблон"
  cmp -s "$template" "$ROOT/mosdns/conf.d/aaaa-policy.pass.yaml" || fail "не установлен штатный шаблон"
  cmp -s "$policy_target" "$WORK/policy-before.yaml" || fail "обновление изменило файл по ссылке"
fi

# Каталог на месте установленного скрипта нельзя заменить файлом.
setup_vm
mv "$MOSDNS_SBIN_DIR/mosdns-ctl" "$WORK/before-bad-target"
mkdir "$MOSDNS_SBIN_DIR/mosdns-ctl"
if upgrade --from "$ROOT" --dry-run > "$WORK/bad-target.log" 2>&1; then
  fail "dry-run принял каталог вместо mosdns-ctl"
fi
grep -Fq "ожидался обычный файл назначения: $MOSDNS_SBIN_DIR/mosdns-ctl" "$WORK/bad-target.log"
[ -d "$MOSDNS_SBIN_DIR/mosdns-ctl" ] || fail "повреждён каталог назначения"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "ошибка назначения вызвала перезапуск"

# 1. --dry-run ничего не меняет и не перезапускает службу
setup_vm
dry_out=$(upgrade --from "$ROOT" --dry-run)
printf '%s\n' "$dry_out" | grep -Fq 'Итого [dry-run]:' || fail "dry-run не напечатал итог"
printf '%s\n' "$dry_out" | grep -Fxq "ОБНОВИТЬ   $MOSDNS_DIR/conf.d/forward-foreign.yaml (0644)" \
  || fail "dry-run не предложил обновить исходный forward-foreign.yaml"
cmp -s "$ORIGINAL_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml" || fail "dry-run изменил forward-foreign.yaml"
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "dry-run изменил mosdns-ctl"
[ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "dry-run создал ad-zones.txt"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "dry-run вызвал перезапуск"

# 2. Полное обновление из каталога: системные файлы обновлены, пользовательские и listen сохранены
upgrade --from "$ROOT"
cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "mosdns-ctl не обновлён"
cmp -s "$ROOT/update-lists.sh" "$MOSDNS_SBIN_DIR/mosdns-update-lists" || fail "mosdns-update-lists не обновлён"
cmp -s "$ROOT/vm/prepare-cache.py" "$MOSDNS_LIB_DIR/prepare-cache.py" || fail "prepare-cache.py не установлен"
cmp -s "$ROOT/vm/start-mosdns.py" "$MOSDNS_LIB_DIR/start-mosdns.py" || fail "start-mosdns.py не установлен"
cmp -s "$ROOT/vm/threat-feeds.py" "$MOSDNS_LIB_DIR/threat-feeds.py" || fail "threat-feeds.py не добавлен"
cmp -s "$ROOT/vm/explain-domain.py" "$MOSDNS_LIB_DIR/explain-domain.py" || fail "explain-domain.py не добавлен"
cmp -s "$ROOT/vm/inco-enterprise-ca.pem" "$MOSDNS_LIB_DIR/inco-enterprise-ca.pem" || fail "inco-enterprise-ca.pem не добавлен"
cmp -s "$ROOT/vm/upgrade-kit.sh" "$MOSDNS_SBIN_DIR/mosdns-upgrade" || fail "mosdns-upgrade не установлен"
cmp -s "$ROOT/zabbix/libexec/mosdns-metrics.sh" "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" || fail "mosdns-metrics.sh не обновлён"
cmp -s "$ROOT/zabbix/install-agent.sh" "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" || fail "mosdns-zabbix-install не добавлен"
[ -f "$MOSDNS_DIR/ad-zones.txt" ] || fail "ad-zones.txt не добавлен"
[ -f "$MOSDNS_DIR/extra-allow.txt" ] || fail "extra-allow.txt не добавлен"
[ -f "$MOSDNS_DIR/conf.d/forward-ad.yaml" ] || fail "forward-ad.yaml не добавлен"
[ -f "$MOSDNS_DIR/conf.d/forward-router.yaml" ] || fail "forward-router.yaml не добавлен"
[ -f "$MOSDNS_DIR/hosts-override.txt" ] || fail "hosts-override.txt не добавлен"
[ -f "$MOSDNS_DIR/local-records.txt" ] || fail "local-records.txt не добавлен"
[ -f "$MOSDNS_DIR/generated/local-names.txt" ] || fail "local-names.txt не сгенерирован"
[ -f "$MOSDNS_DIR/generated/hosts-node.txt" ] || fail "hosts-node.txt не создан"
[ -f "$MOSDNS_DIR/lists/threat-domains.txt" ] || fail "threat-domains.txt не добавлен"
[ -f "$MOSDNS_DIR/lists/threat-ips.txt" ] || fail "threat-ips.txt не добавлен"

[ "$(grep -c 'listen: "10.10.10.53:53"' "$MOSDNS_DIR/config.yaml")" = 2 ] || fail "listen не сохранён в config.yaml"
grep -Fq 'http: "127.0.0.1:9099"' "$MOSDNS_DIR/config.yaml" || fail "api.http изменился в config.yaml"
grep -Fxq 'custom.home.arpa 10.10.10.42' "$MOSDNS_DIR/hosts-home.txt" || fail "перезаписан hosts-home.txt"
grep -Fxq 'domain:custom-allow.example' "$MOSDNS_DIR/allow-domains.txt" || fail "перезаписан allow-domains.txt"
grep -Fq 'hub.mscs.ru' "$MOSDNS_DIR/update-lists.conf" || fail "перезаписан update-lists.conf"
grep -Fxq 'my-secret-token' "$MOSDNS_DIR/threat-feed.token" || fail "задет threat-feed.token"
grep -Fxq '# custom local' "$MOSDNS_DIR/conf.d/forward-local.yaml" || fail "перезаписан forward-local.yaml"
cmp -s "$ROOT/mosdns/conf.d/forward-foreign.yaml" "$MOSDNS_DIR/conf.d/forward-foreign.yaml" \
  || fail "исходный forward-foreign.yaml не обновлён"
grep -Fxq 'export MOSDNS_QUERY_LOG=1' "$CONFD_DIR/mosdns" || fail "перезаписан conf.d/mosdns"
grep -Fxq 'Server=10.10.10.100' "$WORK/vm/etc/zabbix/zabbix_agent2.d/mosdns.conf" || fail "перезаписан zabbix config"
grep -Fxq '42.10.10.10.in-addr.arpa. 300 IN PTR custom.home.arpa.' "$MOSDNS_DIR/generated/ptr-home.txt" || fail "PTR не пересобран"
[ "$(cat "$RESTART_COUNT")" = 1 ] || fail "ожидался 1 перезапуск после обновления"

# 3. Повторный запуск идемпотентен
upgrade --from "$ROOT"
[ "$(cat "$RESTART_COUNT")" = 1 ] || fail "повторный запуск не должен вызывать перезапуск"

# Изменения службы вступают в силу даже при неизменном дереве /etc/mosdns.
printf '\n# предыдущая служба\n' >> "$INIT_DIR/mosdns"
upgrade --from "$ROOT" --keep-config
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "обновлённая служба OpenRC не перезапущена"
printf '\n# предыдущий mosdns-ctl\n' >> "$MOSDNS_SBIN_DIR/mosdns-ctl"
upgrade --from "$ROOT" --keep-config --no-restart
cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "--no-restart не установил mosdns-ctl"
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "--no-restart перезапустил службу OpenRC"

# Кавычки у tag допустимы в YAML. Привязки UDP и TCP сохраняются отдельно.
setup_vm
sed -i -e 's/tag: udp_server/tag: "udp_server"/' \
  -e "s/tag: tcp_server/tag: 'tcp_server'/" \
  -e '/type: udp_server/,/listen:/s/listen: .*/listen: "127.0.0.1:15451"/' \
  -e '/type: tcp_server/,/listen:/s/listen: .*/listen: "[::1]:15452"/' "$MOSDNS_DIR/config.yaml"
upgrade --from "$ROOT"
grep -Fq 'listen: "127.0.0.1:15451"' "$MOSDNS_DIR/config.yaml" || fail "обновление потеряло привязку UDP"
grep -Fq 'listen: "[::1]:15452"' "$MOSDNS_DIR/config.yaml" || fail "обновление потеряло привязку TCP"
grep -Fq 'http: "127.0.0.1:9099"' "$MOSDNS_DIR/config.yaml" || fail "обновление изменило привязку API"

# 4. --keep-config сохраняет config.yaml без изменений
printf '\n# keep-me\n' >> "$MOSDNS_DIR/config.yaml"
printf '# old ctl again\n' > "$MOSDNS_SBIN_DIR/mosdns-ctl"
cp "$ORIGINAL_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml"
upgrade --from "$ROOT" --keep-config
grep -Fxq '# keep-me' "$MOSDNS_DIR/config.yaml" || fail "--keep-config перезаписал config.yaml"
cmp -s "$ORIGINAL_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml" || fail "--keep-config изменил существующий forward-foreign.yaml"
cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "--keep-config не обновил скрипты"

setup_vm
cat >> "$MOSDNS_DIR/config.yaml" <<'YAML'

  - tag: alternate_udp
    type: udp_server
    args:
      entry: main
      listen: "127.0.0.1:15453"
YAML
cp "$MOSDNS_DIR/config.yaml" "$WORK/ambiguous-config.yaml"
if upgrade --from "$ROOT" > "$WORK/ambiguous-plan.log" 2>&1; then fail "приняты неоднозначные привязки UDP"; fi
grep -Fq 'ожидается один udp_server' "$WORK/ambiguous-plan.log"
cmp -s "$WORK/ambiguous-config.yaml" "$MOSDNS_DIR/config.yaml" || fail "изменён config.yaml с неоднозначными привязками"
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "установлены скрипты при неоднозначных привязках"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "служба перезапущена при неоднозначных привязках"

setup_vm
cp "$DOH_GUARD_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml"
upgrade --from "$ROOT"
cmp -s "$ROOT/mosdns/conf.d/forward-foreign.yaml" "$MOSDNS_DIR/conf.d/forward-foreign.yaml" \
  || fail "шаблон с проверкой только DoH не получил проверку DoT"

setup_vm
cp "$DOH_GUARD_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml"
printf '# custom foreign\n' >> "$MOSDNS_DIR/conf.d/forward-foreign.yaml"
cp "$MOSDNS_DIR/conf.d/forward-foreign.yaml" "$WORK/custom-foreign.yaml"
upgrade --from "$ROOT"
cmp -s "$WORK/custom-foreign.yaml" "$MOSDNS_DIR/conf.d/forward-foreign.yaml" || fail "перезаписан пользовательский forward-foreign.yaml"

# 5. Обновление из архива .tar.gz с проверкой SHA-256 и защитой от path traversal
setup_vm
mkdir -p "$WORK/archive-stage/mosdns-pve-main"
cp -R "$ROOT/config.yaml" "$ROOT/update-lists.sh" "$ROOT/vm" "$ROOT/mosdns" "$ROOT/zabbix" \
  "$WORK/archive-stage/mosdns-pve-main/"
staged_vm="$WORK/archive-stage/mosdns-pve-main/vm"
rm -f -- "$staged_vm/start-mosdns.py"
if upgrade --from "$WORK/archive-stage/mosdns-pve-main" --dry-run > "$WORK/missing-startup-helper.log" 2>&1; then
  fail "принят комплект без обязательного помощника запуска"
fi
grep -Fq 'start-mosdns.py' "$WORK/missing-startup-helper.log" || fail "нет диагностики отсутствующего помощника запуска"
cp "$ROOT/vm/start-mosdns.py" "$staged_vm/"
rm -f -- "$staged_vm/prepare-cache.py"
if upgrade --from "$WORK/archive-stage/mosdns-pve-main" --dry-run > "$WORK/missing-cache-helper.log" 2>&1; then
  fail "принят комплект со службой OpenRC без нужного ей скрипта"
fi
grep -Fq 'prepare-cache.py' "$WORK/missing-cache-helper.log" || fail "нет диагностики отсутствующего скрипта"
cat > "$staged_vm/openrc-mosdns" <<'OPENRC'
#!/sbin/openrc-run
command=/usr/local/bin/mosdns
command_args="start -c /etc/mosdns/config.yaml -d /etc/mosdns"
command_user=mosdns:mosdns
supervisor=supervise-daemon
OPENRC
upgrade --from "$WORK/archive-stage/mosdns-pve-main" --dry-run >/dev/null
cp "$ROOT/vm/openrc-mosdns" "$ROOT/vm/prepare-cache.py" "$staged_vm/"
tar -czf "$WORK/kit.tar.gz" -C "$WORK/archive-stage" mosdns-pve-main
good_sha=$(sha256sum "$WORK/kit.tar.gz" | awk '{print $1}')

if upgrade --from "$WORK/kit.tar.gz" --sha256 0000000000000000000000000000000000000000000000000000000000000000 2>/dev/null; then
  fail "принят архив с неверным SHA-256"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "ошибка SHA-256 изменила файлы"

# Архив с .. в пути, симлинками и хардлинками отклоняется до распаковки
mkdir -p "$WORK/sub"
printf 'pwn\n' > "$WORK/evil.txt"
tar -Pczf "$WORK/bad-traversal.tar.gz" -C "$WORK/sub" ../evil.txt
if upgrade --from "$WORK/bad-traversal.tar.gz" 2>/dev/null; then
  fail "принят архив с path traversal"
fi
python3 -B - "$WORK/bad-symlink.tar.gz" "$WORK/bad-hardlink.tar.gz" <<'PY'
import io
import sys
import tarfile

with tarfile.open(sys.argv[1], "w:gz") as tf:
    info = tarfile.TarInfo("mosdns-pve-main/mosdns/ad-zones.txt")
    info.type = tarfile.SYMTYPE
    info.linkname = "/etc/hosts"
    tf.addfile(info)

with tarfile.open(sys.argv[2], "w:gz") as tf:
    cfg = tarfile.TarInfo("mosdns-pve-main/config.yaml")
    data = b"log: {level: info}\n"
    cfg.size = len(data)
    tf.addfile(cfg, io.BytesIO(data))
    hl = tarfile.TarInfo("mosdns-pve-main/mosdns/ad-zones.txt")
    hl.type = tarfile.LNKTYPE
    hl.linkname = "mosdns-pve-main/config.yaml"
    tf.addfile(hl)
PY
if upgrade --from "$WORK/bad-symlink.tar.gz" 2>/dev/null; then
  fail "принят архив с символической ссылкой"
fi
if upgrade --from "$WORK/bad-hardlink.tar.gz" 2>/dev/null; then
  fail "принят архив с жёсткой ссылкой"
fi
if ln -s /etc/hosts "$WORK/evil-link" 2>/dev/null && [ -L "$WORK/evil-link" ]; then
  rm -rf -- "$WORK/bad-dir"
  cp -R "$WORK/archive-stage/mosdns-pve-main" "$WORK/bad-dir"
  rm -f -- "$WORK/bad-dir/vm/firstboot.sh"
  ln -s /etc/hosts "$WORK/bad-dir/vm/firstboot.sh"
  if upgrade --from "$WORK/bad-dir" 2>/dev/null; then
    fail "принят каталог комплекта с символической ссылкой"
  fi
fi

upgrade --from "$WORK/kit.tar.gz" --sha256 "$good_sha"
cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "архивное обновление не обновило mosdns-ctl"
[ "$(cat "$RESTART_COUNT")" = 1 ] || fail "архивное обновление не перезапустило сервис"

# 6. Откат при сбое пробного запуска, перезапуска и DNS-пробы
setup_vm
if TRIAL_SCENARIO=fail upgrade --from "$ROOT" 2>/dev/null; then
  fail "сбой пробного запуска не остановил обновление"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "пробный сбой изменил mosdns-ctl"
[ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "пробный сбой создал ad-zones.txt"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "пробный сбой вызвал перезапуск"

setup_vm
if DNS_SCENARIO=tcp-trial upgrade --from "$ROOT" > "$WORK/tcp-trial.log" 2>&1; then
  fail "комплект опубликован после отказа TCP в пробном запуске"
fi
grep -Fxq "0 tcp @127.0.0.1 $TRIAL_PORT" "$PROBE_LOG" || fail "пробный запуск не проверил TCP"
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "пробный сбой TCP изменил mosdns-ctl"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "пробный сбой TCP вызвал перезапуск"

setup_vm
if RESTART_SCENARIO=fail upgrade --from "$ROOT" 2>/dev/null; then
  fail "сбой перезапуска не остановил обновление"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "откат при сбое перезапуска не вернул mosdns-ctl"
cmp -s "$ORIGINAL_FOREIGN" "$MOSDNS_DIR/conf.d/forward-foreign.yaml" || fail "откат не вернул прежний forward-foreign.yaml"
[ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "откат не удалил новый ad-zones.txt"
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "ожидался повторный перезапуск при откате"

setup_vm
if DNS_SCENARIO=servfail upgrade --from "$ROOT" 2>/dev/null; then
  fail "сбой DNS-пробы не остановил обновление"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "откат при SERVFAIL не вернул mosdns-ctl"
[ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "откат при SERVFAIL не удалил ad-zones.txt"
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "ожидался повторный перезапуск при откате после SERVFAIL"

setup_vm
printf 'dns.home.arpa 10.10.10.53\n' >> "$MOSDNS_DIR/hosts-home.txt"
if MOCK_PARSE_LOCAL_HOSTS=1 DNS_SCENARIO=local-missing upgrade --from "$ROOT" > "$WORK/local-missing.log" 2>&1; then
  fail "обновление подтвердилось при NXDOMAIN для заданной dns.home.arpa"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "сбой локальной записи не вернул mosdns-ctl"
[ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "сбой локальной записи не удалил новый ad-zones.txt"
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "не было перезапуска с прежним комплектом"
[ ! -e "$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending" ] || fail "подтверждённый откат локальной записи оставил снимок"

setup_vm
printf 'dns.home.arpa 10.10.10.53\n' >> "$MOSDNS_DIR/hosts-home.txt"
if MOCK_PARSE_LOCAL_HOSTS=1 DNS_SCENARIO=local-trial-wrong upgrade --from "$ROOT" > "$WORK/local-trial.log" 2>&1; then
  fail "комплект опубликован после неверного A-ответа пробного экземпляра"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "пробный сбой локального имени изменил mosdns-ctl"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "пробный сбой локального имени вызвал перезапуск"

setup_vm
printf 'dns.home.arpa 10.10.10.53\n' >> "$MOSDNS_DIR/hosts-home.txt"
cat >> "$MOSDNS_DIR/config.yaml" <<'YAML'

  - tag: private_server
    type: tcp_server
    args:
      entry: private_chain
      listen: "127.0.0.1:15479"
YAML
if ! MOCK_PARSE_LOCAL_HOSTS=1 DNS_SCENARIO=local-mixed upgrade --from "$ROOT" --keep-config > "$WORK/local-mixed.log" 2>&1; then
  fail "обновление отклонило слушатель с отдельной цепочкой"
fi
for expected in "0 udp $TRIAL_PORT dns.home.arpa" "0 tcp $TRIAL_PORT dns.home.arpa" \
                "0 tcp $((TRIAL_PORT + 2)) probe.home.arpa" \
                '1 tcp 53 dns.home.arpa' '1 tcp 15479 probe.home.arpa'; do
  grep -Fxq "$expected" "$PROBE_LOG.local" || fail "не выполнена проверка $expected"
done
legacy_plan=$(MOCK_PARSE_LOCAL_HOSTS=1 sh -c '. "$MOSDNS_LIB"; mosdns_dns_verification_plan "$MOSDNS_DIR/config.yaml"')
if ! printf '%s\n' "$legacy_plan" | awk 'NF != 3 { exit 1 } END { if (NR != 3) exit 1 }'; then
  fail "план старого установщика применил ожидание main к частной цепочке"
fi

setup_vm
printf 'dns.home.arpa 10.10.10.53\n' >> "$MOSDNS_DIR/hosts-home.txt"
if MOCK_PARSE_LOCAL_HOSTS=1 DNS_SCENARIO=local-missing-rollback upgrade --from "$ROOT" > "$WORK/local-rollback.log" 2>&1; then
  fail "подтверждён неудачный откат локальной записи"
fi
pending=$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending
[ -d "$pending" ] || fail "потерян снимок после неудачной проверки dns.home.arpa при откате"
if MOCK_PARSE_LOCAL_HOSTS=1 upgrade --from "$WORK/unavailable.tar.gz" > "$WORK/local-recovery.log" 2>&1; then
  fail "несуществующий архив принят"
fi
[ "$(cat "$RESTART_COUNT")" = 3 ] || fail "повторное восстановление не перезапустило службу"
[ ! -e "$pending" ] || fail "снимок остался после восстановления локальной записи"

setup_vm
sed -i -e '/type: udp_server/,/listen:/s/listen: .*/listen: "10.10.10.53:15451"/' \
       -e '/type: tcp_server/,/listen:/s/listen: .*/listen: "[::1]:15452"/' "$MOSDNS_DIR/config.yaml"
cp "$MOSDNS_DIR/config.yaml" "$WORK/tcp-previous.yaml"
if CHECK_PORT='' DNS_SCENARIO=tcp-fail upgrade --from "$ROOT" > "$WORK/tcp-fail.log" 2>&1; then
  fail "обновление подтвердилось при недоступном TCP"
fi
grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "откат при отказе TCP не вернул mosdns-ctl"
[ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "откат при отказе TCP не удалил новый ad-zones.txt"
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "ожидался повторный перезапуск при откате после отказа TCP"
cmp -s "$WORK/tcp-previous.yaml" "$MOSDNS_DIR/config.yaml" || fail "откат не восстановил привязки DNS"
for restart in 1 2; do
  grep -Fxq "$restart udp @10.10.10.53 15451" "$PROBE_LOG" || fail "не проверен прежний IPv4-слушатель UDP"
  grep -Fxq "$restart tcp @::1 15452" "$PROBE_LOG" || fail "не проверен прежний IPv6-слушатель TCP"
done
[ ! -e "$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending" ] || fail "после подтверждения отката остался снимок"

setup_vm
if DNS_SCENARIO=tcp-fail-rollback upgrade --from "$ROOT" > "$WORK/tcp-rollback.log" 2>&1; then
  fail "подтверждён неудачный откат TCP"
fi
pending=$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending
[ -d "$pending" ] || fail "потерян снимок после неудачного отката TCP"
printf '10.10.10.53:53\n' > "$pending/previous-udp"
if upgrade --from "$WORK/unavailable.tar.gz" > "$WORK/tcp-recovery.log" 2>&1; then fail "несуществующий архив принят"; fi
grep -Fxq '3 tcp @10.10.10.53 53' "$PROBE_LOG" || fail "снимок прежнего формата не проверен по TCP"
[ ! -e "$pending" ] || fail "снимок остался после восстановления TCP"

# 7. Другой процесс успел обновить файлы перед получением блокировки.
setup_vm
mkdir -p "$WORK/lock-bin"
cat > "$WORK/lock-bin/flock" <<'SH'
#!/bin/sh
set -eu
[ "$2" = 9 ] || exit 0
sed 's/10\.10\.10\.53:53/10.10.10.54:53/g' "$MOSDNS_DIR/config.yaml" > "$MOSDNS_DIR/config.new"
mv "$MOSDNS_DIR/config.new" "$MOSDNS_DIR/config.yaml"
printf 'domain:fresh.example\n' > "$MOSDNS_DIR/lists/threat-domains.txt"
SH
chmod +x "$WORK/lock-bin/flock"
PATH="$WORK/lock-bin:$PATH" upgrade --from "$ROOT"
grep -Fxq 'domain:fresh.example' "$MOSDNS_DIR/lists/threat-domains.txt" \
  || fail "план обновления затёр список, созданный до получения блокировки"
[ "$(grep -c 'listen: "10.10.10.54:53"' "$MOSDNS_DIR/config.yaml")" = 2 ] \
  || fail "план обновления вернул прежний listen после получения блокировки"

# 8. PTR из впервые добавленного hosts-home.txt тоже подлежит откату.
for ptr_before in absent existing; do
  setup_vm
  rm -- "$MOSDNS_DIR/hosts-home.txt"
  ptr_file="$MOSDNS_DIR/generated/ptr-home.txt"
  if [ "$ptr_before" = existing ]; then
    printf '99.10.10.10.in-addr.arpa. 300 IN PTR old.home.arpa.\n' > "$WORK/old-ptr.txt"
    cp "$WORK/old-ptr.txt" "$ptr_file"
  fi
  if RESTART_SCENARIO=fail upgrade --from "$ROOT" 2>/dev/null; then
    fail "сбой перезапуска не остановил обновление без исходного hosts-home.txt"
  fi
  [ ! -e "$MOSDNS_DIR/hosts-home.txt" ] || fail "откат не удалил новый hosts-home.txt"
  if [ "$ptr_before" = existing ]; then
    cmp -s "$WORK/old-ptr.txt" "$ptr_file" || fail "откат не восстановил прежний ptr-home.txt"
  else
    [ ! -e "$ptr_file" ] || fail "откат не удалил новый ptr-home.txt"
    [ ! -e "$MOSDNS_DIR/generated/local-names.txt" ] || fail "откат не удалил новый local-names.txt"
  fi
  [ "$(cat "$RESTART_COUNT")" = 2 ] || fail "сервис не был перезапущен после отката PTR"
done

# 9. SIGKILL после публикации config.yaml не должен закрепить частичное
# обновление, даже если при следующем запуске архив уже недоступен.
export UPGRADE_PID_FILE="$WORK/upgrade-pid"
export TMPDIR="$WORK/upgrade-scratch"
mkdir "$TMPDIR"
interrupt_upgrade() {
  setup_vm
  printf '\n# previous configuration\n' >> "$MOSDNS_DIR/config.yaml"
  cp "$MOSDNS_DIR/config.yaml" "$WORK/previous-config.yaml"
  rm -f -- "$UPGRADE_PID_FILE"
  UPGRADE_INTERRUPTION=$1 sh "$ROOT/vm/upgrade-kit.sh" --from "$ROOT" > "$WORK/interrupted.log" 2>&1 &
  local interrupted=$!
  printf '%s\n' "$interrupted" > "$UPGRADE_PID_FILE"
  if wait "$interrupted"; then fail "не удалось прервать публикацию комплекта"; fi
  cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "подмена не началась до прерывания"
  if [ "$1" = stage ]; then
    cmp -s "$WORK/previous-config.yaml" "$MOSDNS_DIR/config.yaml" || fail "config.yaml заменён до прерывания"
  elif cmp -s "$WORK/previous-config.yaml" "$MOSDNS_DIR/config.yaml"; then
    fail "не воспроизведена подмена config.yaml"
  fi
}
previous_kit() {
  cmp -s "$WORK/previous-config.yaml" "$MOSDNS_DIR/config.yaml" || fail "не восстановлен config.yaml после прерывания"
  grep -Fxq '# старый mosdns-ctl' "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "не восстановлен mosdns-ctl после прерывания"
  [ ! -e "$MOSDNS_DIR/ad-zones.txt" ] || fail "восстановление оставило новый ad-zones.txt"
  [ ! -e "$MOSDNS_DIR/generated/ptr-home.txt" ] || fail "восстановление оставило новый ptr-home.txt"
  [ ! -e "$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending" ] || fail "снимок остался после завершения отката"
  [ ! -e "$MOSDNS_SBIN_DIR/.mosdns-upgrade.work" ] || fail "после восстановления остался рабочий каталог комплекта"
}

interrupt_upgrade config
upgrade --from "$ROOT" --dry-run > "$WORK/pending-plan.log" 2>&1
grep -Fq 'dry-run показывает файлы прерванного обновления' "$WORK/pending-plan.log"
cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "dry-run применил откат"
if MOSDNS_LIB="$ROOT/vm/common.sh" sh "$ROOT/vm/mosdns-ctl.sh" reload > "$WORK/pending-reload.log" 2>&1; then
  fail "mosdns-ctl продолжил работу с частично обновлённым комплектом"
fi
grep -Fq 'прервано обновление комплекта' "$WORK/pending-reload.log"
if UPGRADE_INTERRUPTION=restore-fail upgrade --from "$WORK/unavailable.tar.gz"; then fail "не замечен сбой восстановления"; fi
[ -d "$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending" ] || fail "потерян снимок после сбоя восстановления"
if upgrade --from "$WORK/unavailable.tar.gz" --no-restart; then fail "несуществующий архив принят"; fi
previous_kit
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "сервис перезапущен после прерывания до первого перезапуска"
for abandoned in "$TMPDIR"/mosdns-upgrade.*; do
  [ ! -e "$abandoned" ] || fail "после восстановления остался рабочий каталог комплекта"
done

interrupt_upgrade restart
[ "$(cat "$RESTART_COUNT")" = 1 ] || fail "не прерван первый перезапуск"
if upgrade --from "$WORK/unavailable.tar.gz" --no-restart > "$WORK/no-restart.log" 2>&1; then
  fail "разрешено восстановление без проверки перезапуска"
fi
[ -d "$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending" ] || fail "потерян снимок после прерванного перезапуска"
cmp -s "$ROOT/vm/mosdns-ctl.sh" "$MOSDNS_SBIN_DIR/mosdns-ctl" || fail "--no-restart изменил файлы"
[ "$(cat "$RESTART_COUNT")" = 1 ] || fail "--no-restart перезапустил службу"
grep -Fq 'повторите команду без --no-restart' "$WORK/no-restart.log"
if upgrade --from "$WORK/unavailable.tar.gz"; then fail "несуществующий архив принят"; fi
previous_kit
[ "$(cat "$RESTART_COUNT")" = 2 ] || fail "повторный запуск не перезапустил службу с восстановленными файлами"

interrupt_upgrade stage
kit_work="$MOSDNS_SBIN_DIR/.mosdns-upgrade.work"
IFS= read -r abandoned_stage < "$kit_work/stage-path"
[ -s "$abandoned_stage" ] || fail "не воспроизведён оставшийся файл подмены"
unrelated="$MOSDNS_DIR/.mosdns-upgrade.manual"
printf 'manual copy\n' > "$unrelated"
upgrade --from "$ROOT" --dry-run >/dev/null
[ -s "$abandoned_stage" ] || fail "dry-run убрал файл подмены"
if upgrade --from "$WORK/unavailable.tar.gz" --no-restart; then fail "несуществующий архив принят"; fi
previous_kit
[ ! -e "$abandoned_stage" ] || fail "после восстановления остался файл подмены"
grep -Fxq 'manual copy' "$unrelated" || fail "при уборке потеряна ручная копия"
[ "$(cat "$RESTART_COUNT")" = 0 ] || fail "уборка временного файла перезапустила службу"

# Необходимая для уборки публикационная блокировка удерживается и при
# отдельной блокировке обслуживания. Символическая ссылка не очищается.
mkdir "$kit_work"
touch "$kit_work/keep"
if [ ! -e "$WORK/bin/flock" ]; then
  (
    exec 6>>"$MOSDNS_SBIN_DIR/.mosdns-upgrade.pending.flock"
    flock -n 6
    if MAINTENANCE_LOCK="$WORK/other.lock" upgrade --from "$ROOT" 6>&- > "$WORK/work-locked.log" 2>&1; then
      fail "удалось начать обновление при занятой блокировке публикации"
    fi
  )
  grep -Fq 'не удалось получить блокировку публикации комплекта' "$WORK/work-locked.log"
  [ -f "$kit_work/keep" ] || fail "удалён рабочий каталог активного обновления"
fi
if upgrade --from "$WORK/unavailable.tar.gz"; then fail "несуществующий архив принят"; fi
previous_kit
if ln -s "$MOSDNS_DIR" "$kit_work" 2>/dev/null && [ -L "$kit_work" ]; then
  if upgrade --from "$ROOT" > "$WORK/work-link.log" 2>&1; then fail "принята ссылка вместо рабочего каталога"; fi
  grep -Fq 'не удалось убрать рабочий каталог' "$WORK/work-link.log"
  [ -L "$kit_work" ] && [ -f "$unrelated" ] || fail "очистка прошла через ссылку"
fi

# Создание нового каталога под umask 077 сохраняет права 0755 для mosdns/zabbix
setup_vm
rm -rf -- "$ZABBIX_LIBEXEC_DIR"
(umask 077; upgrade --from "$ROOT" --with-zabbix)
[ -x "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" ] || fail "не установлен mosdns-metrics.sh под umask 077"
case "$(uname -s)" in
  MSYS*|MINGW*|CYGWIN*) ;;
  *) [ "$(stat -c %a "$ZABBIX_LIBEXEC_DIR")" = 755 ] || fail "неверные права $ZABBIX_LIBEXEC_DIR под umask 077" ;;
esac

# --with-zabbix ставит отсутствующий mosdns.conf, но сохраняет пользовательский конфиг
setup_vm
rm -f -- "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" "$ZABBIX_CONFD_DIR/mosdns.conf"
upgrade --from "$ROOT" --with-zabbix --no-restart
[ -x "$ZABBIX_LIBEXEC_DIR/mosdns-metrics.sh" ] || fail "--with-zabbix не установил mosdns-metrics.sh"
[ -x "$MOSDNS_SBIN_DIR/mosdns-zabbix-install" ] || fail "--with-zabbix не установил mosdns-zabbix-install"
cmp -s "$ROOT/zabbix/zabbix_agent2.d/mosdns.conf" "$ZABBIX_CONFD_DIR/mosdns.conf" || fail "--with-zabbix не установил mosdns.conf"
printf 'Server=10.10.10.250\n' > "$ZABBIX_CONFD_DIR/mosdns.conf"
upgrade --from "$ROOT" --with-zabbix --no-restart
grep -Fxq 'Server=10.10.10.250' "$ZABBIX_CONFD_DIR/mosdns.conf" || fail "--with-zabbix перезаписал настроенный mosdns.conf"

# --with-mcp устанавливает помощники и службу OpenRC, не затрагивая существующий conf.d/mosdns-mcp
setup_vm
export MCP_SHARE_DIR="$WORK/vm/usr/local/share/mosdns-mcp"
rm -f -- "$MOSDNS_SBIN_DIR/mosdns-mcp-install" "$ZABBIX_LIBEXEC_DIR/mosdns-mcp-gen-cert" "$INIT_DIR/mosdns-mcp" \
  "$LOGROTATE_DIR/mosdns-mcp" "$MCP_SHARE_DIR/mosdns-mcp.env.example"
printf '# operator mcp conf\nexport MOSDNS_MCP_TOKEN_FILE=/etc/mosdns-mcp/token\n' > "$CONFD_DIR/mosdns-mcp"
upgrade --from "$ROOT" --with-mcp --no-restart
[ -x "$MOSDNS_SBIN_DIR/mosdns-mcp-install" ] || fail "--with-mcp не установил mosdns-mcp-install"
[ -x "$ZABBIX_LIBEXEC_DIR/mosdns-mcp-gen-cert" ] || fail "--with-mcp не установил mosdns-mcp-gen-cert"
[ -x "$INIT_DIR/mosdns-mcp" ] || fail "--with-mcp не установил OpenRC mosdns-mcp"
[ -f "$LOGROTATE_DIR/mosdns-mcp" ] || fail "--with-mcp не установил logrotate mosdns-mcp"
[ -f "$MCP_SHARE_DIR/mosdns-mcp.env.example" ] || fail "--with-mcp не установил mosdns-mcp.env.example"
grep -Fxq '# operator mcp conf' "$CONFD_DIR/mosdns-mcp" || fail "--with-mcp перезаписал conf.d/mosdns-mcp"

# .stock-manifest.sha256: обновляет неизменённый allow-domains.txt и сохраняет отредактированный
setup_vm
rm -f -- "$MOSDNS_DIR/allow-domains.txt"
upgrade --from "$ROOT" --no-restart
[ -f "$MOSDNS_DIR/.stock-manifest.sha256" ] || fail "upgrade не создал .stock-manifest.sha256"
cmp -s "$ROOT/mosdns/allow-domains.txt" "$MOSDNS_DIR/allow-domains.txt" || fail "не установлен allow-domains.txt"
mkdir -p "$WORK/stock-kit"
cp -R "$ROOT/config.yaml" "$ROOT/update-lists.sh" "$ROOT/vm" "$ROOT/mosdns" "$ROOT/zabbix" "$ROOT/mcp" "$WORK/stock-kit/"
printf '\ndomain:new-stock-smart.example\n' >> "$WORK/stock-kit/mosdns/allow-domains.txt"
upgrade --from "$WORK/stock-kit" --no-restart
grep -Fxq 'domain:new-stock-smart.example' "$MOSDNS_DIR/allow-domains.txt" \
  || fail ".stock-manifest не обновил неизменённый allow-domains.txt"
printf '\ndomain:operator-edited.example\n' >> "$MOSDNS_DIR/allow-domains.txt"
printf '\ndomain:newer-stock-smart.example\n' >> "$WORK/stock-kit/mosdns/allow-domains.txt"
upgrade --from "$WORK/stock-kit" --no-restart
grep -Fxq 'domain:operator-edited.example' "$MOSDNS_DIR/allow-domains.txt" \
  || fail ".stock-manifest перезаписал изменённый оператором allow-domains.txt"
if grep -Fxq 'domain:newer-stock-smart.example' "$MOSDNS_DIR/allow-domains.txt"; then
  fail "обновился allow-domains.txt после правки оператора"
fi

# --keep-config не должен выкидывать неизменённый forward-foreign.yaml из .stock-manifest.sha256
setup_vm
upgrade --from "$ROOT" --no-restart
upgrade --from "$WORK/stock-kit" --keep-config --no-restart
grep -Fq 'conf.d/forward-foreign.yaml' "$MOSDNS_DIR/.stock-manifest.sha256" \
  || fail "--keep-config удалил forward-foreign.yaml из .stock-manifest.sha256"

# Комментарий после addr в forward-local.yaml не попадает в сгенерированный forward-router.yaml
setup_vm
rm -f -- "$MOSDNS_DIR/conf.d/forward-router.yaml"
printf 'plugins:\n  - tag: forward_local\n    type: forward\n    args:\n      upstreams:\n        - tag: l1\n          addr: "77.88.8.8" # primary ru\n' > "$MOSDNS_DIR/conf.d/forward-local.yaml"
upgrade --from "$ROOT" --no-restart
grep -Fq 'addr: "77.88.8.8"' "$MOSDNS_DIR/conf.d/forward-router.yaml" \
  || fail "в forward-router.yaml попал комментарий или сломался формат адреса"

printf 'Проверка безопасного обновления комплекта пройдена.\n'
