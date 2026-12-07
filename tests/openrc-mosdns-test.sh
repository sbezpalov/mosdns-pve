#!/bin/sh
# Прогон внутри одноразового Alpine с собственными PID и сетью.
set -eu

if [ ! -f /run/mosdns-openrc-test ]; then
  printf 'Эту проверку запускает tests/docker-test.sh в одноразовом Alpine\n' >&2
  exit 2
fi

cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then
    tail -n 30 /var/log/mosdns/mosdns.log >&2 || true
  fi
  rc-service -D mosdns stop >/dev/null 2>&1 || true
  exit "$status"
}
trap cleanup EXIT

wait_for_service() {
  previous_pid=${1:-}
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pid=$(pgrep -x mosdns || true)
    if [ -n "$pid" ] && [ "$pid" != "$previous_pid" ] &&
       [ "$(dig +short +time=1 +tries=1 @127.0.0.1 wb.home.arpa A)" = 10.10.10.2 ] &&
       curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:9099/metrics > /tmp/openrc-metrics 2>/dev/null &&
       grep -q '^mosdns_' /tmp/openrc-metrics; then
      return 0
    fi
    sleep 1
  done
  return 1
}

config=/etc/mosdns/config.yaml
cp "$config" /tmp/openrc-original.yaml
rc-service -D mosdns start
wait_for_service
pid_before=$pid
cmp "$config" /run/mosdns/config.yaml
[ "$(stat -c '%a %U:%G' /run/mosdns)" = '750 root:mosdns' ]
[ "$(stat -c '%a %U:%G' /run/mosdns/config.yaml)" = '640 root:mosdns' ]

# Проверяем отказ на другом loopback-порту, не открывая API в сеть.
sed -i -e '/^api:$/c api: {http: "127.0.0.1:9199"}' -e '/^  http:/d' "$config"
if rc-service -D mosdns restart > /tmp/openrc-preflight.log 2>&1; then
  printf 'OpenRC принял неверный порт API при перезапуске\n' >&2
  exit 1
fi
grep -F 'API mosdns должен слушать только 127.0.0.1:9099' /tmp/openrc-preflight.log
wait_for_service
[ "$pid" = "$pid_before" ]

kill -TERM "$pid_before"
wait_for_service "$pid_before"
cmp /tmp/openrc-original.yaml /run/mosdns/config.yaml
rc-service -D mosdns stop
if rc-service -D mosdns start; then
  printf 'OpenRC принял неверный порт API при запуске\n' >&2
  exit 1
fi
if pgrep -x mosdns; then
  exit 1
fi

sed -e '/^api:$/c api: {http: "127.0.0.1:9099"}' -e '/^  http:/d' /tmp/openrc-original.yaml > "$config"
rc-service -D mosdns start
wait_for_service
cmp "$config" /run/mosdns/config.yaml
rc-service -D mosdns restart
wait_for_service "$pid"
printf 'OpenRC проверяет API до запуска и перезапуска и сохраняет конфигурацию при respawn\n'
