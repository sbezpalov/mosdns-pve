#!/bin/sh
# Ставит Zabbix Agent 2 на гостевой Alpine (OpenRC).
# Файлы конфигурации и скрипт метрик уже лежат на диске (cloud-init write_files
# или ручное копирование). Службу не включает, пока в Server/ServerActive
# или в незакомментированном PSK остаётся CHANGE_ME.
# shellcheck shell=sh
set -eu

conf=${ZABBIX_MOSDNS_CONF:-/etc/zabbix/zabbix_agent2.d/mosdns.conf}
script=${ZABBIX_METRICS_SCRIPT:-/usr/local/libexec/mosdns-metrics.sh}
main_conf=${ZABBIX_AGENT2_CONF:-/etc/zabbix/zabbix_agent2.conf}

[ -f "$conf" ] || {
  printf '%s\n' "mosdns-zabbix-install: нет $conf" >&2
  exit 1
}
[ -x "$script" ] || {
  printf '%s\n' "mosdns-zabbix-install: нет исполняемого $script" >&2
  exit 1
}

apk add --no-cache zabbix-agent2 curl

# Пакет Alpine не подключает каталог drop-in (только plugins.d), а его
# HostnameItem=system.run[hostname -f] падает на узле без FQDN в /etc/hosts
# ("character ':' is not allowed in host name"). Include добавляется в конец
# файла, поэтому наш HostnameItem=system.hostname из drop-in его переопределяет.
if [ -f "$main_conf" ] && ! grep -Eq '^[[:space:]]*Include=[^#]*/zabbix_agent2\.d/\*\.conf' "$main_conf"; then
  printf '%s\n' '' '# mosdns-pve: drop-in с UserParameter и адресом сервера' \
    'Include=/etc/zabbix/zabbix_agent2.d/*.conf' >> "$main_conf"
fi

if grep -q '^docker:' /etc/group 2>/dev/null; then
  # Повторный запуск: пользователь уже в группе, addgroup тогда завершается с ошибкой.
  addgroup zabbix docker || true
fi

if grep -E '^[[:space:]]*Server(Active)?=' "$conf" | grep -q 'CHANGE_ME'; then
  printf '%s\n' "zabbix-agent2 установлен. Служба не включена: в $conf замените CHANGE_ME на адрес сервера Zabbix, затем rc-update add zabbix-agent2 default && rc-service zabbix-agent2 start."
  exit 0
fi
if grep -E '^[[:space:]]*TLSPSK' "$conf" | grep -q 'CHANGE_ME'; then
  printf '%s\n' "zabbix-agent2 установлен. Служба не включена: в $conf замените плейсхолдеры PSK, затем включите службу."
  exit 0
fi

rc-update add zabbix-agent2 default
if rc-service zabbix-agent2 status >/dev/null 2>&1; then
  rc-service zabbix-agent2 restart
else
  rc-service zabbix-agent2 start
fi
