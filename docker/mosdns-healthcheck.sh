#!/bin/sh
# Живость изнутри контейнера: метрики на loopback и локальный DNS-запрос.
# Слушатель 9099 обязан быть loopback. Порт наружу эта проверка не открывает.
set -eu

metrics=$(curl -fsS --proto '=http' --noproxy '*' --max-time 3 http://127.0.0.1:9099/metrics) || exit 1
printf '%s\n' "$metrics" | grep -q '^mosdns_' || exit 1

answer=$(dig +time=2 +tries=1 +noall +comments @127.0.0.1 probe.home.arpa A) || exit 1
printf '%s\n' "$answer" | grep -Eq 'status: (NOERROR|NXDOMAIN),' || exit 1

set -- /proc/net/tcp
if [ -r /proc/net/tcp6 ]; then
  set -- /proc/net/tcp /proc/net/tcp6
fi
# Порт 9099 в /proc/net/tcp — 238b. Loopback: 127.0.0.1 (0100007f) или ::1.
awk '
  FNR == 1 { next }
  $4 != "0A" { next }
  {
    split($2, a, ":")
    if (tolower(a[2]) != "238b") next
    addr = tolower(a[1])
    if (addr == "0100007f" || addr == "00000000000000000000000001000000") ok = 1
    else bad = 1
  }
  END { exit (bad || !ok) }
' "$@"
