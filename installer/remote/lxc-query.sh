#!/bin/sh
# Запросы внутрь LXC через pct. Запускается на узле PVE.
# lxc-query.sh service|api|dns CTID [имя [IP]]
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
    # shellcheck disable=SC2016  # подстановки выполняет sh внутри контейнера, а не локальный shell
    pct exec "$ctid" -- sh -c '
      out=$(curl -fsS --proto "=http" --max-time 5 --noproxy "*" http://127.0.0.1:9099/metrics) || exit 1
      printf "%s\n" "$out" | grep -Eq "^mosdns_[A-Za-z0-9_:]+([{]|[[:space:]])" || exit 1
      printf "mosdns_metrics=ok\n"
    '
    ;;
  dns)
    qname=${3:-}
    target=${4:-}
    case "$qname" in
      ''|-*|*[!A-Za-z0-9.-]*) printf 'error=bad-name\n' >&2; exit 2 ;;
    esac
    valid_ipv4 "$target" || { printf 'error=bad-ip\n' >&2; exit 2; }
    pct exec "$ctid" -- /usr/local/sbin/mosdns-dns-check "$target" "$qname"
    ;;
  *)
    printf 'error=bad-cmd\n' >&2
    exit 2
    ;;
esac
