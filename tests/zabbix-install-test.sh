#!/bin/bash
# Офлайн-проверка zabbix/install-agent.sh с подставными apk/rc-update/rc-service:
# Include для drop-in добавляется в главный конфиг один раз, служба не включается,
# пока в drop-in есть CHANGE_ME, после замены — rc-update и start.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

fail() { printf '%s\n' "$*" >&2; exit 1; }

mkdir -p "$WORK/bin" "$WORK/zabbix_agent2.d" "$WORK/libexec"
export CALLS=$WORK/calls GROUP_CALLS=$WORK/group-calls REAL_GREP
REAL_GREP=$(command -v grep)
: > "$CALLS"

cat > "$WORK/bin/apk" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$WORK/bin/addgroup" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$GROUP_CALLS"
SH
cat > "$WORK/bin/grep" <<'SH'
#!/bin/sh
# Имитируем наличие группы Docker без изменения /etc/group хоста.
if [ "${1:-}" = -q ] && [ "${2:-}" = '^docker:' ] && [ "${3:-}" = /etc/group ]; then
  exit 0
fi
exec "$REAL_GREP" "$@"
SH
cat > "$WORK/bin/rc-update" <<'SH'
#!/bin/sh
echo "rc-update $*" >> "$CALLS"
SH
cat > "$WORK/bin/rc-service" <<'SH'
#!/bin/sh
if [ "$2" = status ]; then exit 1; fi
echo "rc-service $*" >> "$CALLS"
SH
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

# Главный конфиг как у пакета Alpine: plugins.d подключён, наш каталог — нет.
cat > "$WORK/agent2.conf" <<'CONF'
HostnameItem=system.run[hostname -f]
Include=./zabbix_agent2.d/plugins.d/*.conf
CONF
printf '#!/bin/sh\nexit 0\n' > "$WORK/libexec/mosdns-metrics.sh"
chmod +x "$WORK/libexec/mosdns-metrics.sh"
cp "$ROOT/zabbix/zabbix_agent2.d/mosdns.conf" "$WORK/zabbix_agent2.d/mosdns.conf"

export ZABBIX_MOSDNS_CONF=$WORK/zabbix_agent2.d/mosdns.conf
export ZABBIX_METRICS_SCRIPT=$WORK/libexec/mosdns-metrics.sh
export ZABBIX_AGENT2_CONF=$WORK/agent2.conf

includes() { grep -c '^Include=/etc/zabbix/zabbix_agent2.d/\*\.conf$' "$ZABBIX_AGENT2_CONF"; }

# 1. С CHANGE_ME: установка без включения службы, Include добавлен.
out=$(sh "$ROOT/zabbix/install-agent.sh")
[[ $out == *CHANGE_ME* ]] || fail "нет подсказки про CHANGE_ME: $out"
[ "$(includes)" = 1 ] || fail "Include не добавлен"
[ ! -s "$CALLS" ] || fail "служба тронута при CHANGE_ME: $(cat "$CALLS")"
[ ! -e "$GROUP_CALLS" ] || fail "установка агента меняет членство в группе Docker"

# 2. Повторный запуск: Include не дублируется.
sh "$ROOT/zabbix/install-agent.sh" >/dev/null
[ "$(includes)" = 1 ] || fail "Include продублирован"

# 3. После замены CHANGE_ME служба включается и стартует.
sed -i 's/^Server=CHANGE_ME$/Server=192.0.2.15/; s/^ServerActive=CHANGE_ME$/ServerActive=192.0.2.15/' "$ZABBIX_MOSDNS_CONF"
sh "$ROOT/zabbix/install-agent.sh" >/dev/null
grep -Fxq 'rc-update add zabbix-agent2 default' "$CALLS" || fail "нет rc-update add"
grep -Fxq 'rc-service zabbix-agent2 start' "$CALLS" || fail "нет rc-service start"

# 4. Плейсхолдер PSK тоже блокирует запуск.
: > "$CALLS"
printf 'TLSPSKIdentity=CHANGE_ME_PSK_IDENTITY\n' >> "$ZABBIX_MOSDNS_CONF"
out=$(sh "$ROOT/zabbix/install-agent.sh")
[[ $out == *PSK* ]] || fail "нет подсказки про PSK: $out"
[ ! -s "$CALLS" ] || fail "служба тронута при PSK-плейсхолдере"
[ ! -e "$GROUP_CALLS" ] || fail "повторный запуск установки меняет членство в группе Docker"

printf 'Проверка установщика агента пройдена.\n'
