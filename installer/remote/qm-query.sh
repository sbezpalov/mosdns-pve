#!/bin/sh
# Запросы к VM через qm. Запускается на узле PVE.
# qm-query.sh exists|ping|interfaces|cloudinit|service|api|dns VMID [имя IP [udp|tcp]]
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

cmd=${1:-}
vmid=${2:-}
case "$vmid" in
  [1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
  *) printf 'error=bad-vmid\n' >&2; exit 2 ;;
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
  exists)
    script_dir=$(dirname -- "$0") || exit 1
    guest_lib="$script_dir/../lib/pve-guest.sh"
    [ -r "$guest_lib" ] || guest_lib="$script_dir/../../lib/pve-guest.sh"
    # shellcheck source=lib/pve-guest.sh
    . "$guest_lib" || exit 1
    state=$(pve_guest_state "$vmid") || exit 1
    case "$state" in
      remote:*)
        printf 'ОШИБКА: идентификатор %s уже занят на узле %s.\n' "$vmid" "${state#remote:}" >&2
        exit 1 ;;
      vm)
        config=$(qm config "$vmid") || exit 1
        if [ -z "$config" ]; then
          printf 'ОШИБКА: пустая конфигурация VM %s.\n' "$vmid" >&2
          exit 1
        fi
        if printf '%s\n' "$config" | grep -Fxq 'template: 1'; then
          state=template
        fi ;;
    esac
    printf '%s\n' "$state"
    ;;
  ping)
    qm agent "$vmid" ping
    ;;
  interfaces)
    qm guest cmd "$vmid" network-get-interfaces
    ;;
  cloudinit)
    qm guest exec "$vmid" --timeout 900 -- cloud-init status --wait --long
    ;;
  service)
    qm guest exec "$vmid" --timeout 60 -- rc-service mosdns status
    ;;
  api)
    check=$(cat "$(dirname -- "$0")/api-check.sh") || exit 1
    qm guest exec "$vmid" --timeout 30 -- sh -c "$check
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
      udp|tcp)
        check=$(cat "$(dirname -- "$0")/dns-check.sh") || exit 1
        qm guest exec "$vmid" --timeout 40 -- sh -c "$check" mosdns-dns-check "$target" "$qname" "$5"
        ;;
      '') qm guest exec "$vmid" --timeout 40 -- dig "@${target}" -p 53 "$qname" A +time=10 +tries=1 ;;
      *) printf 'error=bad-transport\n' >&2; exit 2 ;;
    esac
    ;;
  *)
    printf 'error=bad-cmd\n' >&2
    exit 2
    ;;
esac
