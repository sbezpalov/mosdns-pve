#!/bin/bash
# Проверяем код задания cron без обращения к syslog и сетевым источникам.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export PATH="$work:$PATH" MOSDNS_UPDATE_CMD="$work/update" MOSDNS_CRON_JITTER_SEC=0
export LOG_FILE="$work/log"

cat > "$work/update" <<'SH'
#!/bin/sh
echo "$*"
echo diagnostic >&2
exit "$UPDATE_STATUS"
SH
cat > "$work/logger" <<'SH'
#!/bin/sh
echo "$*" > "$LOG_FILE"
cat >> "$LOG_FILE"
exit "$LOGGER_STATUS"
SH
chmod +x "$work/update" "$work/logger"

check_status() {
  local status=0
  : > "$LOG_FILE"
  UPDATE_STATUS=$1 LOGGER_STATUS=$2 sh "$ROOT/vm/periodic-mosdns-update-lists" || status=$?
  if [ "$status" -ne "$3" ]; then
    printf 'update=%s logger=%s: ожидался код %s, получен %s\n' "$1" "$2" "$3" "$status" >&2
    exit 1
  fi
  printf '%s\n' '-t mosdns-update-lists -p daemon.notice' '--quiet' diagnostic | cmp - "$LOG_FILE"
}

check_status 0 0 0
check_status 23 0 23
check_status 0 42 42
check_status 23 42 23

cat > "$work/sleep" <<'SH'
#!/bin/sh
echo "$1" > "$DELAY_FILE"
SH
chmod +x "$work/sleep"
export DELAY_FILE="$work/delay" MOSDNS_JITTER_SEED=mosdns-1
# cksum("mosdns-1") = 3055690008. Проверяем десятичный делитель и нулевую задержку.
MOSDNS_CRON_JITTER_SEC=000 check_status 0 0 0
MOSDNS_CRON_JITTER_SEC=08 check_status 0 0 0
[ ! -e "$DELAY_FILE" ]
MOSDNS_CRON_JITTER_SEC=010 check_status 0 0 0
grep -Fxq 8 "$DELAY_FILE"
