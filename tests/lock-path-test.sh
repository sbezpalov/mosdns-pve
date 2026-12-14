#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
case $(uname -s) in
  MINGW*|MSYS*) export MSYS="${MSYS:-} winsymlinks:sys" ;;
esac
export MOSDNS_BIN="$work/mosdns" MOSDNS_PENDING_ROOT="$work" MOSDNS_DIR="$work"
printf 'unchanged\n' > "$work/target"
chmod 0644 "$work/target"
mode=$(stat -c %a "$work/target")
for action in maintenance kit binary lists startup read; do
  case $action in
    maintenance) path=$work/maintenance.flock ;;
    kit) path=$work/.mosdns-upgrade.pending.flock ;;
    binary) path=$MOSDNS_BIN.publish.flock ;;
    lists) path=$work/.publish.flock ;;
    startup|read) path=$work/.startup.flock ;;
  esac
  for kind in fifo link dangling directory file missing; do
    case $kind in
      fifo) mkfifo "$path" ;;
      link) ln -s target "$path" ;;
      dangling) ln -s absent "$path" ;;
      directory) mkdir "$path" ;;
      file) printf 'existing\n' > "$path" ;;
    esac
    rc=0
    timeout 10 sh -eu -s "$root" "$action" "$path" > "$work/log" 2>&1 <<'SH' || rc=$?
. "$1/vm/common.sh"
if ! command -v flock >/dev/null; then flock() { :; }; fi
case $2 in
  maintenance) lock_maintenance "$3" ;;
  kit) try_lock_kit_publication ;;
  binary) try_lock_binary_publication ;;
  lists) try_lock_list_publication "$MOSDNS_DIR" ;;
  startup) lock_startup ;;
  read) startup_read_lock "$MOSDNS_DIR" ;;
esac
SH
    if [ "$kind" = missing ]; then
      if [ "$action" = read ]; then
        [ "$rc" = 1 ] && [ ! -e "$path" ] || exit 1
      else
        [ "$rc" = 0 ] && [ -f "$path" ] || exit 1
      fi
    elif [ "$kind" = file ]; then
      if [ "$rc" != 0 ] || ! grep -Fxq existing "$path"; then
        cat "$work/log" >&2
        exit 1
      fi
    elif [ "$rc" != 1 ] || ! grep -Fq 'файл блокировки' "$work/log"; then
      echo "$action/$kind: неожиданный код $rc" >&2
      cat "$work/log" >&2
      exit 1
    fi
    [ ! -e "$work/absent" ]
    [ "$(stat -c %a "$work/target")" = "$mode" ]
    grep -Fxq unchanged "$work/target"
    if [ "$kind" = directory ]; then rmdir "$path"; else rm -f -- "$path"; fi
  done
done
echo 'Проверка путей блокировок пройдена.'
