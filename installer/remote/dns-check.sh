#!/bin/sh
# Проверка DNS: dns-check.sh IP ИМЯ
# Печатает tool=, status= и answer= (по одному адресу на строку).
# POSIX sh: скрипт выполняется и на узле PVE, и внутри Alpine.
set -u

ip=${1:-}
qname=${2:-}

valid_ipv4() {
  case "$1" in
    ''|*[!0-9.]*|.*|*.|*..*) return 1 ;;
  esac
  old_ifs=$IFS
  IFS=.
  set -f
  # shellcheck disable=SC2086
  set -- $1
  set +f
  IFS=$old_ifs
  [ "$#" -eq 4 ] || return 1
  for octet in "$@"; do
    case "$octet" in
      0) ;;
      [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
      *) return 1 ;;
    esac
    [ "$octet" -le 255 ] || return 1
  done
  return 0
}

valid_ipv4 "$ip" || { printf 'error=bad-ip\n'; exit 2; }
case "$qname" in
  ''|-*|*[!A-Za-z0-9.-]*) printf 'error=bad-name\n'; exit 2 ;;
esac

if command -v dig >/dev/null 2>&1; then
  printf 'tool=dig\n'
  raw=$(dig @"$ip" -p 53 "$qname" A +time=10 +tries=1 2>&1 || true)
  status=$(printf '%s\n' "$raw" | sed -n 's/.*status: \([A-Z][A-Z0-9]*\).*/\1/p' | head -n 1)
  if [ -z "$status" ]; then
    if printf '%s\n' "$raw" | grep -Eqi 'timed out|no servers could be reached'; then
      status=TIMEOUT
    else
      status=UNKNOWN
    fi
  fi
  printf 'status=%s\n' "$status"
  printf '%s\n' "$raw" | awk '
    /^;; ANSWER SECTION:/{show=1; next}
    /^;;/{if (show) exit}
    show && $4 == "A" {print "answer="$5}
  '
  exit 0
fi

if command -v nslookup >/dev/null 2>&1; then
  printf 'tool=nslookup\n'
  raw=$(nslookup -type=A -timeout=10 "$qname" "$ip" 2>&1 || true)
  case "$raw" in
    *nvalid\ option*|*nrecognized*|*sage:*)
      raw=$(nslookup "$qname" "$ip" 2>&1 || true)
      ;;
  esac
  parsed=$(printf '%s\n' "$raw" | awk '
    BEGIN { status = "UNKNOWN"; in_answer = 0 }
    /[Tt]imed out|no servers could be reached|connection refused|communications error/ { status = "TIMEOUT" }
    /NXDOMAIN/ { if (status == "UNKNOWN") status = "NXDOMAIN" }
    /SERVFAIL/ { if (status == "UNKNOWN") status = "SERVFAIL" }
    /REFUSED|[Rr]efused/ { if (status == "UNKNOWN") status = "REFUSED" }
    /^Name:/ { in_answer = 1; next }
    in_answer && ($1 == "Address:" || $1 == "Addresses:") {
      addr = $2
      sub(/[:#].*/, "", addr)
      if (addr ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
        print "answer=" addr
      }
    }
    END { print "status=" status }
  ')
  answers=$(printf '%s\n' "$parsed" | grep '^answer=' || true)
  status=$(printf '%s\n' "$parsed" | sed -n 's/^status=//p' | head -n 1)
  if [ -n "$answers" ]; then
    status=NOERROR
  fi
  printf 'status=%s\n' "${status:-UNKNOWN}"
  if [ -n "$answers" ]; then
    printf '%s\n' "$answers"
  fi
  exit 0
fi

printf 'tool=none\n'
printf 'status=NO_TOOL\n'
exit 3
