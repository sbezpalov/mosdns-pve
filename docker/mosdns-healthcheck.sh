#!/bin/sh
# Живость изнутри контейнера: метрики на loopback и DNS по UDP и TCP.
# Слушатель 9099 обязан быть loopback. Порт наружу эта проверка не открывает.
set -eu

# shellcheck source=installer/remote/api-check.sh
. /usr/local/lib/mosdns/api-check.sh
# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"
startup_read_lock "$MOSDNS_DIR" || die "mosdns ещё загружает конфигурацию"
mosdns_api_ok 3 || exit 1

for protocol in udp tcp; do
  dns_healthy 53 127.0.0.1 "$protocol" || die "DNS не отвечает по $protocol на 127.0.0.1:53"
done
