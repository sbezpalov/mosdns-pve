#!/bin/sh
# Запросы внутрь LXC через pct. Запускается на узле PVE.
# lxc-query.sh service|api|dns CTID [имя IP [udp|tcp]]
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

cmd=${1:-}
ctid=${2:-}
case "$ctid" in
  [1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
  *) printf 'error=bad-id\n' >&2; exit 2 ;;
esac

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

case "$cmd" in
  service)
    pct exec "$ctid" -- rc-service mosdns status
    ;;
  api)
    check=$(cat "$(dirname -- "$0")/api-check.sh") || exit 1
    pct exec "$ctid" -- sh -c "$check
      mosdns_api_ok && printf 'mosdns_metrics=ok\n'
    "
    ;;
  dns)
    qname=${3:-}
    target=${4:-}
    case "$qname" in
      ''|-*|*[!A-Za-z0-9.-]*) printf 'error=bad-name\n' >&2; exit 2 ;;
    esac
    valid_ipv4 "$target" || { printf 'error=bad-ip\n' >&2; exit 2; }
    case "${5:-}" in
      ''|udp|tcp) pct exec "$ctid" -- /usr/local/sbin/mosdns-dns-check "$target" "$qname" "${5:-}" ;;
      *) printf 'error=bad-transport\n' >&2; exit 2 ;;
    esac
    ;;
  *)
    printf 'error=bad-cmd\n' >&2
    exit 2
    ;;
esac
