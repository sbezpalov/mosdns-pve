#!/bin/sh
# Живость изнутри контейнера: метрики на loopback и локальный DNS-запрос.
# Слушатель 9099 обязан быть loopback. Порт наружу эта проверка не открывает.
set -eu

# shellcheck source=installer/remote/api-check.sh
. /usr/local/lib/mosdns/api-check.sh
mosdns_api_ok 3 || exit 1

answer=$(dig +time=2 +tries=1 +noall +comments @127.0.0.1 probe.home.arpa A) || exit 1
printf '%s\n' "$answer" | grep -Eq 'status: (NOERROR|NXDOMAIN),' || exit 1
