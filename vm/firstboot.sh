#!/bin/sh
# mosdns-firstboot — первичная настройка VM (вызывается cloud-init из runcmd один раз).
# Использование: mosdns-firstboot [версия mosdns | latest]
# Журнал: /var/log/mosdns-firstboot.log
set -eu

VERSION=${1:-latest}
LOG=/var/log/mosdns-firstboot.log
exec >>"$LOG" 2>&1
echo "=== mosdns-firstboot $(date '+%Y-%m-%dT%H:%M:%S%z'), версия: $VERSION ==="

# shellcheck source=vm/common.sh
. /usr/local/lib/mosdns/common.sh

# 1. Порт 53 для непривилегированного пользователя
sysctl -w net.ipv4.ip_unprivileged_port_start=53 || log "sysctl не применился сейчас; вступит в силу после перезагрузки"

# 2. Бинарник mosdns (создаёт пользователя mosdns, каталоги, проверяет sha256)
/usr/local/sbin/mosdns-install --version "$VERSION" --no-restart

# 3. Каталоги, права, state -> /var/lib/mosdns
mkdir -p /etc/mosdns/lists /etc/mosdns/generated /var/lib/mosdns /var/log/mosdns
if [ ! -e /etc/mosdns/state ]; then
  ln -sfn /var/lib/mosdns /etc/mosdns/state
fi
chown -R mosdns:mosdns /var/lib/mosdns /var/log/mosdns
/usr/local/sbin/mosdns-ctl gen-ptr

# 4. Служебные сервисы
rc-update add sysctl boot >/dev/null 2>&1 || true
for svc in crond mosdns; do
  rc-update add "$svc" default
done
rc-service crond start
in_container=0
if [ -f /.dockerenv ] || [ "${container:-}" = lxc ] || grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; then
  in_container=1
fi
if [ "$in_container" -eq 0 ]; then
  if rc-service chronyd start; then
    rc-update add chronyd default || log "ПРЕДУПРЕЖДЕНИЕ: не удалось добавить chronyd в автозапуск"
  else
    log "ПРЕДУПРЕЖДЕНИЕ: не удалось настроить chronyd"
  fi
  rc-service qemu-guest-agent start || die "не удалось запустить qemu-guest-agent"
  rc-update add qemu-guest-agent default || die "не удалось добавить qemu-guest-agent в автозапуск"
fi

# 5. Поднимаем DNS со списками из комплекта до обращения к интернет-источникам.
rc-service mosdns start
wait_for_config_dns 10 || die "mosdns не отвечает; см. /var/log/mosdns/mosdns.log"
log "mosdns отвечает по UDP и TCP"

# 6. Обновлятор проверяет новые списки, перезапускает службу и откатывается при сбое.
if /usr/local/sbin/mosdns-update-lists; then
  log "списки проверены и обновлены при необходимости"
else
  wait_for_config_dns 10 || die "mosdns не восстановился после попытки обновления списков"
  log "ПРЕДУПРЕЖДЕНИЕ: работают прежние списки; следующая попытка по cron (daily)"
fi
echo "=== готово ==="
