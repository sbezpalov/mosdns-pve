#!/bin/sh
# Запускается внутри VM/LXC для безопасного обновления комплекта через vm/upgrade-kit.sh из архива.
# Проверяет приватную копию архива, затем передаёт распакованный комплект в vm/upgrade-kit.sh.
set -eu
umask 077
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

archive=${UPGRADE_ARCHIVE:-}
sha256_want=${UPGRADE_SHA256:-}
dry_run=${UPGRADE_DRY_RUN:-0}
keep_config=${UPGRADE_KEEP_CONFIG:-0}
with_zabbix=${UPGRADE_WITH_ZABBIX:-0}
no_restart=${UPGRADE_NO_RESTART:-0}

die() {
  printf 'ОШИБКА: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "не найдена команда '$c'"
  done
}

usage() {
  cat <<'USAGE'
Использование:
  guest-upgrade.sh [--archive PATH] [--sha256 HEX] [--dry-run] [--keep-config] [--with-zabbix] [--no-restart]
Переменные окружения:
  UPGRADE_ARCHIVE, UPGRADE_SHA256, UPGRADE_DRY_RUN=0|1, UPGRADE_KEEP_CONFIG=0|1,
  UPGRADE_WITH_ZABBIX=0|1, UPGRADE_NO_RESTART=0|1
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --archive)
      [ $# -ge 2 ] || die "флагу --archive нужно значение"
      archive=$2; shift 2 ;;
    --sha256)
      [ $# -ge 2 ] || die "флагу --sha256 нужно значение"
      sha256_want=$2; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --keep-config) keep_config=1; shift ;;
    --with-zabbix) with_zabbix=1; shift ;;
    --no-restart) no_restart=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done

[ -n "$archive" ] || die "не указан путь к архиву (--archive / UPGRADE_ARCHIVE)"
[ ! -L "$archive" ] || die "путь к архиву не должен быть символической ссылкой: $archive"
[ -f "$archive" ] || die "архив не найден: $archive"

[ -n "$sha256_want" ] || die "не указана ожидаемая сумма (--sha256 / UPGRADE_SHA256)"
printf '%s\n' "$sha256_want" | grep -Eq '^[0-9a-fA-F]{64}$' \
  || die "SHA-256 должен содержать 64 шестнадцатеричных символа"
sha256_want=$(printf '%s' "$sha256_want" | tr '[:upper:]' '[:lower:]')

need_cmd sha256sum tar awk mktemp cp

WORK=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-guest-upgrade.XXXXXX")
cleanup() {
  rm -rf -- "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

snapshot=$WORK/kit.tar.gz
cp -- "$archive" "$snapshot" || die "не удалось скопировать архив: $archive"
have=$(sha256sum "$snapshot")
have=${have%% *}
have=$(printf '%s' "$have" | tr '[:upper:]' '[:lower:]')
[ "$have" = "$sha256_want" ] || die "SHA-256 архива не совпадает: ожидалось $sha256_want, получено $have"
printf 'SHA-256 архива совпадает (%s)\n' "$have" >&2

if ! tar -tzf "$snapshot" > "$WORK/tar.list"; then
  die "не удалось прочитать список файлов архива: $archive"
fi

if awk '
  { sub(/^\.\//, "") }
  /^\// || /(^|\/)\.\.(\/|$)/ { bad = 1 }
  END { exit bad }
' "$WORK/tar.list"; then
  :
else
  die "архив содержит небезопасные пути (/ или ..): $archive"
fi

mkdir -p "$WORK/extract"
tar -xzf "$snapshot" -C "$WORK/extract" || die "ошибка распаковки архива: $archive"

KIT=
if [ -f "$WORK/extract/config.yaml" ] && [ -f "$WORK/extract/vm/upgrade-kit.sh" ]; then
  KIT=$WORK/extract
else
  found=
  count=0
  for d in "$WORK/extract"/*; do
    [ -d "$d" ] || continue
    if [ -f "$d/config.yaml" ] && [ -f "$d/vm/upgrade-kit.sh" ]; then
      found=$d
      count=$((count + 1))
    fi
  done
  [ "$count" -eq 1 ] || die "в архиве $archive не найден корень комплекта mosdns-pve"
  KIT=$found
fi

[ -f "$KIT/vm/upgrade-kit.sh" ] && [ ! -L "$KIT/vm/upgrade-kit.sh" ] \
  || die "в архиве некорректный файл vm/upgrade-kit.sh"
[ -f "$KIT/vm/common.sh" ] && [ ! -L "$KIT/vm/common.sh" ] \
  || die "в архиве некорректный файл vm/common.sh"

set -- --from "$KIT"
[ "$dry_run" = "1" ] && set -- "$@" --dry-run
[ "$keep_config" = "1" ] && set -- "$@" --keep-config
[ "$with_zabbix" = "1" ] && set -- "$@" --with-zabbix
[ "$no_restart" = "1" ] && set -- "$@" --no-restart

MOSDNS_LIB="$KIT/vm/common.sh" sh "$KIT/vm/upgrade-kit.sh" "$@"
