#!/bin/sh
# Прогон внутри одноразового Alpine с собственными PID и сетью.
set -eu

if [ ! -f /run/mosdns-openrc-test ]; then
  printf 'Эту проверку запускает tests/docker-test.sh в одноразовом Alpine\n' >&2
  exit 2
fi

# Образ для проверки собран поверх Docker-образа. Используем штатные
# команду перезапуска и пути блокировок гостевого OpenRC.
unset RESTART_CMD MOSDNS_PENDING_ROOT MAINTENANCE_LOCK MOSDNS_PIDFILE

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

wait_for_recovery() {
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pending=0
    for snapshot in "$@"; do
      if [ -e "$snapshot" ]; then pending=1; fi
    done
    [ "$pending" -ne 0 ] || return 0
    sleep 1
  done
  return 1
}

config=/etc/mosdns/config.yaml
cp "$config" /tmp/openrc-original.yaml
rc-service -D mosdns start
wait_for_service
pid_before=$pid
mosdns_uid=$(id -u mosdns)
[ "$mosdns_uid" -ne 0 ]
[ "$(awk '/^Uid:/ { print $2, $3, $4, $5 }' "/proc/$pid/status")" = "$mosdns_uid $mosdns_uid $mosdns_uid $mosdns_uid" ]
cmp "$config" /run/mosdns/config.yaml
[ "$(stat -c '%a %U:%G' /run/mosdns)" = '750 root:mosdns' ]
[ "$(stat -c '%a %U:%G' /run/mosdns/config.yaml)" = '640 root:mosdns' ]

# Подмена пробных портов не должна скрывать ошибки исходных адресов.
sed 's/http: "127.0.0.1:9099"/http: true/' /tmp/openrc-original.yaml > "$config"
if /usr/local/sbin/mosdns-ctl check > /tmp/openrc-invalid-check.log 2>&1; then
  exit 1
fi
grep -Fq 'API mosdns должен слушать только 127.0.0.1:9099' /tmp/openrc-invalid-check.log
sed 's/listen: "0.0.0.0:53"/listen: invalid-address/' /tmp/openrc-original.yaml > "$config"
if /usr/local/sbin/mosdns-ctl check > /tmp/openrc-invalid-check.log 2>&1; then
  exit 1
fi
grep -Fq 'некорректный адрес DNS-слушателя udp: invalid-address' /tmp/openrc-invalid-check.log
cp /tmp/openrc-original.yaml "$config"

# Тот же допустимый YAML должен проверяться и запускаться одинаково.
python3 -B - "$config" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
config = path.read_text()
config = config.replace('api:\n  http: "127.0.0.1:9099"', 'api: {http: 127.0.0.1:9099}')
config = config.replace('    args:\n      entry: main\n      listen: "0.0.0.0:53"',
                        '    args: {entry: main, listen: 0.0.0.0:53}')
path.write_text(config)
PY
rc-service -D mosdns restart
wait_for_service "$pid_before"
/usr/local/sbin/mosdns-ctl check
cp /tmp/openrc-original.yaml "$config"

# Вложенный TCP-слушатель работает на пробном порту, его обычный порт свободен.
mkdir -p /etc/mosdns/conf.d/test
cat > /etc/mosdns/conf.d/test-include.yml <<'YAML'
include: [conf.d/test/listener.yaml]
YAML
cat > /etc/mosdns/conf.d/test/listener.yaml <<'YAML'
plugins:
  - tag: trial_extra
    type: sequence
    args: [{exec: reject 3}]
  - type: tcp_server
    args: {entry: trial_extra, listen: "127.0.0.1:15479"}
  - type: http_server
    args: {entries: [{exec: trial_extra, path: /dns-query}], listen: "127.0.0.1:15480"}
YAML
mkfifo -m 0644 /tmp/openrc-trial-include.fifo
sed -i '/^include:$/a\  - conf.d/test-include.yml' "$config"
cp "$config" /tmp/openrc-with-includes.yaml
cat >> "$config" <<'YAML'
  - type: ip_set
    args: {files: ["/tmp/openrc-trial-include.fifo"]}
YAML
python3 -B - <<'PY'
import errno
import os
import socket
import subprocess
import time

with subprocess.Popen(["/usr/local/sbin/mosdns-ctl", "check"], stdout=subprocess.PIPE,
                      stderr=subprocess.STDOUT, text=True) as task:
    for attempt in range(100):
        try:
            writer = os.open("/tmp/openrc-trial-include.fifo", os.O_WRONLY | os.O_NONBLOCK)
        except OSError as error:
            if error.errno != errno.ENXIO:
                raise
            if task.poll() is not None:
                raise SystemExit(task.stdout.read())
            time.sleep(0.1)
        else:
            break
    else:
        raise SystemExit("пробный mosdns не дошёл до чтения последнего плагина")

    with os.fdopen(writer, "wb") as stream:
        for port in (15479, 15480):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=1):
                    raise SystemExit(f"пробный запуск открыл рабочий порт {port} из include")
            except ConnectionRefusedError:
                pass
        with socket.create_connection(("127.0.0.1", 15355), timeout=1):
            pass
        for port, status in (("15353", "NXDOMAIN"), ("15356", "NOERROR")):
            response = subprocess.check_output(
                ["dig", "-r", "+tcp", "+time=1", "+tries=1", "@127.0.0.1", "-p", port, "wb.home.arpa", "A"],
                text=True,
            )
            if f"status: {status}," not in response:
                raise SystemExit(f"порт {port}: ожидался {status}, получен {response}")
        stream.write(b"127.0.0.1/32\n")
    output, _ = task.communicate(timeout=10)
    if task.returncode != 0:
        raise SystemExit(output)
PY
cp /tmp/openrc-with-includes.yaml "$config"
/usr/local/sbin/mosdns-ctl reload
wait_for_service "$pid"
dig -r +tcp +time=1 +tries=1 @127.0.0.1 -p 15479 wb.home.arpa A | grep -F 'status: NXDOMAIN,'
pid_before=$pid
cp /tmp/openrc-original.yaml "$config"

# Первый include уже читается самим mosdns, но остальные файлы ещё не загружены.
mkfifo -m 0644 /tmp/openrc-input.fifo
cat > /tmp/openrc-input.yaml <<'YAML'
plugins:
  - type: ip_set
    args:
      files: ["/tmp/openrc-input.fifo"]
YAML
awk '{ print } /^include:$/ { print "  - /tmp/openrc-input.yaml" }' "$config" > /run/mosdns/config.yaml
kill -TERM "$pid_before"
python3 -B - <<'PY'
import errno
import os
import subprocess
import time

for attempt in range(100):
    try:
        writer = os.open("/tmp/openrc-input.fifo", os.O_WRONLY | os.O_NONBLOCK)
    except OSError as error:
        if error.errno != errno.ENXIO:
            raise
        time.sleep(0.1)
    else:
        break
else:
    raise SystemExit("mosdns не дошёл до чтения первого include")

with os.fdopen(writer, "wb") as stream:
    result = subprocess.run(["flock", "-n", "/etc/mosdns/.startup.flock", "true"])
    if result.returncode == 0:
        raise SystemExit("запись разрешена до завершения чтения конфигурации mosdns")
    stream.write(b"127.0.0.1/32\n")
PY
wait_for_service "$pid_before"
flock -w 5 /etc/mosdns/.startup.flock true
cp "$config" /run/mosdns/config.yaml
pid_before=$pid

# DNS и API уже доступны, а последний плагин ещё читает файл.
mkfifo -m 0644 /tmp/openrc-late.fifo
cat >> /run/mosdns/config.yaml <<'YAML'
  - type: ip_set
    args:
      files: ["/tmp/openrc-late.fifo"]
YAML
kill -TERM "$pid_before"
python3 -B - <<'PY'
import errno
import os
import subprocess
import time

for attempt in range(100):
    try:
        writer = os.open("/tmp/openrc-late.fifo", os.O_WRONLY | os.O_NONBLOCK)
    except OSError as error:
        if error.errno != errno.ENXIO:
            raise
        time.sleep(0.1)
    else:
        break
else:
    raise SystemExit("mosdns не дошёл до чтения последнего плагина")

with os.fdopen(writer, "wb") as stream:
    for transport in ("+notcp", "+tcp"):
        answer = subprocess.check_output(
            ["dig", "-r", "+short", "+time=1", "+tries=1", transport, "@127.0.0.1", "wb.home.arpa", "A"],
            text=True,
        ).strip()
        if answer != "10.10.10.2":
            raise SystemExit("контроль DNS не установил исходное состояние")
    subprocess.run(
        ["curl", "--noproxy", "*", "-fsS", "--max-time", "2", "http://127.0.0.1:9099/metrics"],
        check=True, stdout=subprocess.DEVNULL,
    )
    probe = subprocess.run(
        ["sh", "-ec", '. "$1"; wait_for_config_dns 1', "probe", "/usr/local/lib/mosdns/common.sh"],
        text=True, capture_output=True,
    )
    if probe.returncode == 0 or "ещё загружает конфигурацию" not in probe.stderr:
        raise SystemExit(f"службу ошибочно признали готовой: {probe}")
    stream.write(b"127.0.0.1/32\n")
PY
wait_for_service "$pid_before"
sh -ec '. "$1"; wait_for_config_dns 5' probe /usr/local/lib/mosdns/common.sh
cp "$config" /run/mosdns/config.yaml
pid_before=$pid

# Проверяем отказ на другом loopback-порту, не открывая API в сеть.
sed -i -e '/^api:$/c api: {http: "127.0.0.1:9199"}' -e '/^  http:/d' "$config"
if rc-service -D mosdns restart > /tmp/openrc-preflight.log 2>&1; then
  printf 'OpenRC принял неверный порт API при перезапуске\n' >&2
  exit 1
fi
grep -F 'API mosdns должен слушать только 127.0.0.1:9099' /tmp/openrc-preflight.log
wait_for_service
[ "$pid" = "$pid_before" ]

# Активная публикация блокирует запуск. После освобождения блокировки идёт откат.
lists=/etc/mosdns/lists
exec 8>"$lists/.publish.flock"
flock -n 8
mkdir -m 0700 "$lists/.pending"
cp -p "$lists"/*.txt "$lists/.pending/"
cp "$lists/ru-domains.txt" /tmp/openrc-original-list.txt
printf 'domain:partial-publish.test\n' > "$lists/ru-domains.txt"
kill -TERM "$pid_before"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if grep -Fq 'нельзя запустить mosdns во время замены списков' /var/log/mosdns/mosdns.log; then
    break
  fi
  sleep 1
done
grep -Fq 'нельзя запустить mosdns во время замены списков' /var/log/mosdns/mosdns.log
if pgrep -x mosdns; then
  exit 1
fi
[ -d "$lists/.pending" ]
flock -u 8
exec 8>&-
wait_for_service "$pid_before"
cmp /tmp/openrc-original-list.txt "$lists/ru-domains.txt"
wait_for_recovery "$lists/.pending"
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

# Обновление разрешило проверочный перезапуск, но прервалось до подтверждения.
kit_pending=/usr/local/sbin/.mosdns-upgrade.pending
exec 6>"$kit_pending.flock"
flock -n 6
mkdir -m 0700 "$kit_pending"
printf '4\n' > "$kit_pending/count"
printf '%s' "$config" > "$kit_pending/path-1"
cp -p "$config" "$kit_pending/orig-1"
printf '%s' /usr/local/sbin/mosdns-ctl > "$kit_pending/path-2"
printf '#!/bin/sh\nexit 43\n' > "$kit_pending/orig-2"
chmod 0755 "$kit_pending/orig-2"
printf '%s' /usr/local/lib/mosdns/common.sh > "$kit_pending/path-3"
printf 'exit 43\n' > "$kit_pending/orig-3"
printf '%s' /usr/local/lib/mosdns/prepare-cache.py > "$kit_pending/path-4"
touch "$kit_pending/absent-4"
cp "$config" /tmp/openrc-before-kit.yaml
printf '\n# Новый комплект\n' >> "$config"
touch "$kit_pending/.restart-ready"
rc-service -D mosdns restart 6>&-
wait_for_service "$pid"
cmp "$config" /run/mosdns/config.yaml
[ -d "$kit_pending" ]

binary=/usr/local/bin/mosdns
mkdir -m 0700 "$binary.pending"
cp -p "$binary" "$binary.pending/previous"
cp "$binary" /tmp/openrc-before-binary
printf '#!/bin/sh\nexit 43\n' > /tmp/openrc-failed-binary
chmod 0755 /tmp/openrc-failed-binary
mv /tmp/openrc-failed-binary "$binary"
flock -u 6
exec 6>&-
kill -TERM "$pid"
wait_for_service "$pid"
wait_for_recovery "$kit_pending" "$binary.pending"
cmp /tmp/openrc-before-binary "$binary"
cmp /tmp/openrc-before-kit.yaml "$config"
cmp "$config" /run/mosdns/config.yaml
kill -TERM "$pid"
wait_for_service "$pid"

# Старый установщик может обновить службу без отдельного помощника кеша.
cp /run/mosdns/mosdns-ctl /usr/local/sbin/mosdns-ctl
cp /run/mosdns/common.sh /usr/local/lib/mosdns/common.sh
test ! -e /usr/local/lib/mosdns/prepare-cache.py
test -e /var/lib/mosdns/cache-routes.sha256
rc-service -D mosdns restart
wait_for_service "$pid"
test ! -e /var/lib/mosdns/cache-routes.sha256
printf 'OpenRC восстанавливает списки, бинарник и конфигурацию перед повторным запуском\n'

# После отката журнал должен выключиться и при последующих автоперезапусках.
confd=/etc/conf.d/mosdns
logfile=/var/log/mosdns/mosdns.log
exec 6>"$kit_pending.flock"
flock -n 6
mkdir -m 0700 "$kit_pending"
printf '1\n' > "$kit_pending/count"
printf '%s' "$confd" > "$kit_pending/path-1"
printf '#export MOSDNS_QUERY_LOG=1\n' > "$kit_pending/orig-1"
printf 'export MOSDNS_QUERY_LOG=1\n' > "$confd"
touch "$kit_pending/.switch" "$kit_pending/.querylog" "$kit_pending/.restart" "$kit_pending/.restart-ready"
rc-service -D mosdns restart 6>&-
wait_for_service "$pid"
dig -r +time=1 +tries=1 @127.0.0.1 before-querylog-rollback.home.arpa A >/dev/null
grep -Fq 'before-querylog-rollback.home.arpa' "$logfile"
flock -u 6
exec 6>&-
for attempt in 1 2; do
  kill -TERM "$pid"
  wait_for_service "$pid"
  wait_for_recovery "$kit_pending"
  grep -Fxq '#export MOSDNS_QUERY_LOG=1' "$confd"
  dig -r +time=1 +tries=1 @127.0.0.1 "after-querylog-rollback-$attempt.home.arpa" A >/dev/null
  if grep -Fq "after-querylog-rollback-$attempt.home.arpa" "$logfile"; then
    printf 'OpenRC сохранил флаг журнала после отката\n' >&2
    exit 1
  fi
done
printf 'OpenRC выключает неподтверждённый журнал после отката и автоперезапуска\n'

# Восстановленные файлы сами по себе не подтверждают успешный запуск.
rc-service -D mosdns stop
fifo=/tmp/openrc-recovery.fifo
mkfifo -m 0644 "$fifo"
mkdir -m 0700 "$kit_pending" "$binary.pending" "$lists/.pending"
printf '1\n' > "$kit_pending/count"
printf '%s' "$config" > "$kit_pending/path-1"
cp -p "$config" "$kit_pending/orig-1"
cat >> "$kit_pending/orig-1" <<'YAML'
  - type: ip_set
    args:
      files: ["/tmp/openrc-recovery.fifo"]
YAML
cp -p "$binary" "$binary.pending/previous"
cp -p "$lists"/*.txt "$lists/.pending/"
cp -p "$lists/ru-domains.txt" /tmp/openrc-recovery-list.txt
printf 'domain:interrupted-list.test\n' > "$lists/ru-domains.txt"
rc-service -D mosdns start
python3 -B - "$kit_pending" "$binary.pending" "$lists/.pending" "$fifo" <<'PY'
import errno
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

*snapshots, fifo = map(Path, sys.argv[1:])
locks = (
    snapshots[0].with_suffix(".pending.flock"),
    snapshots[1].with_suffix(".publish.flock"),
    snapshots[2].parent / ".publish.flock",
)


def wait_for_loading(previous=None):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        probe = subprocess.run(["pgrep", "-x", "mosdns"], capture_output=True, text=True)
        pids = probe.stdout.split()
        if len(pids) == 1 and int(pids[0]) != previous:
            try:
                writer = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
            except OSError as error:
                if error.errno != errno.ENXIO:
                    raise
            else:
                return int(pids[0]), writer
        time.sleep(0.1)
    raise SystemExit("восстановленный mosdns не дошёл до чтения последнего плагина")


def check_snapshots():
    missing = [str(path) for path in snapshots if not path.is_dir()]
    if missing:
        raise SystemExit(f"снимки удалены до готовности mosdns: {missing}")
    for lock in locks:
        result = subprocess.run(["flock", "-n", "-E", "75", lock, "true"])
        if result.returncode != 75:
            raise SystemExit(f"снимок не защищён блокировкой: {lock}")


first, writer = wait_for_loading()
try:
    check_snapshots()
    os.kill(first, signal.SIGKILL)
finally:
    os.close(writer)
_, writer = wait_for_loading(first)
with os.fdopen(writer, "wb") as stream:
    check_snapshots()
    stream.write(b"127.0.0.1/32\n")

deadline = time.monotonic() + 15
while any(path.exists() for path in snapshots):
    if time.monotonic() >= deadline:
        raise SystemExit("снимки не удалены после успешного запуска mosdns")
    time.sleep(0.1)
for lock in locks:
    subprocess.run(["flock", "-w", "5", lock, "true"], check=True)
PY
wait_for_service
cmp /tmp/openrc-recovery-list.txt "$lists/ru-domains.txt"
printf 'OpenRC хранит снимки восстановления до успешного запуска и проверки DNS\n'

# После загрузки слушатели могут работать, хотя восстановленная зона не отвечает.
rc-service -D mosdns stop
mkdir -m 0700 "$kit_pending"
printf '1\n' > "$kit_pending/count"
printf '%s' "$config" > "$kit_pending/path-1"
sed '/- exec: [$]hosts_local/d' /tmp/openrc-original.yaml > "$kit_pending/orig-1"
rc-service -D mosdns start
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if grep -Fq 'DNS не подтвердил восстановление, снимки сохранены' "$logfile"; then break; fi
  sleep 1
done
grep -Fq 'DNS не подтвердил восстановление, снимки сохранены' "$logfile"
broken_answer=$(dig -r +tcp +time=1 +tries=1 @127.0.0.1 dns.home.arpa A)
printf '%s\n' "$broken_answer" | grep -F 'status: NOERROR,'
printf '%s\n' "$broken_answer" | grep -F 'ANSWER: 0,'
[ -d "$kit_pending" ]
rc-service -D mosdns stop
cp -p /tmp/openrc-original.yaml "$kit_pending/orig-1"
rc-service -D mosdns start
wait_for_service
wait_for_recovery "$kit_pending"
printf 'OpenRC сохраняет снимок при ошибке DNS после завершения загрузки\n'
