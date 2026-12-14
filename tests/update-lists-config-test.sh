#!/bin/bash
# Проверка выбора профиля до создания списков, блокировок и загрузок.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MOSDNS_DIR="$work/config" MOSDNS_LIB="$root/vm/common.sh"
unset MOSDNS_UPDATE_CONF ADS_FILTER
mkdir -p "$MOSDNS_DIR" "$work/bin"
cd "$work"
export PATH="$work/bin:$PATH"
case $(uname -s) in
  MINGW*|MSYS*) export MSYS="${MSYS:-} winsymlinks:sys" ;;
esac

check_profile() {
  local expected=$1 rc=0
  shift
  "$@" sh "$root/update-lists.sh" --help > "$work/out" 2> "$work/error" || rc=$?
  if [ "$rc" != "$expected" ]; then
    cat "$work/error" >&2
    echo "профиль ${MOSDNS_UPDATE_CONF:-штатный}: получен код $rc, ожидался $expected" >&2
    exit 1
  fi
}

check_profile 0
printf 'ADS_FILTER=invalid\n' > "$MOSDNS_DIR/update-lists.conf"
check_profile 1
grep -Fq ADS_FILTER "$work/error"
MOSDNS_UPDATE_CONF=/dev/null check_profile 0
MOSDNS_UPDATE_CONF=missing.conf check_profile 1
grep -Fq 'файл настроек обновления' "$work/error"
MOSDNS_UPDATE_CONF="$work/config" check_profile 1
grep -Fq 'файл настроек обновления' "$work/error"

printf 'ADS_FILTER=off\n' > profile.conf
printf 'ADS_FILTER=invalid\n' > bin/profile.conf
MOSDNS_UPDATE_CONF=profile.conf check_profile 0
ln -s profile.conf 'active profile'
MOSDNS_UPDATE_CONF="$work/active profile" check_profile 0
rm -f -- "$MOSDNS_DIR/update-lists.conf"
ln -s absent "$MOSDNS_DIR/update-lists.conf"
check_profile 1
grep -Fq 'файл настроек обновления' "$work/error"
if command -v timeout >/dev/null && command -v mkfifo >/dev/null; then
  mkfifo pipe
  MOSDNS_UPDATE_CONF=pipe check_profile 1 timeout 10
  grep -Fq 'файл настроек обновления' "$work/error"
fi
[ ! -e "$MOSDNS_DIR/lists" ]
echo 'Проверка выбора профиля обновления пройдена.'
