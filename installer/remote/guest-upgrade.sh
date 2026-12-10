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
with_mcp=${UPGRADE_WITH_MCP:-0}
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
  guest-upgrade.sh [--archive PATH] [--sha256 HEX] [--dry-run] [--keep-config] [--with-zabbix] [--with-mcp] [--no-restart]
Переменные окружения:
  UPGRADE_ARCHIVE, UPGRADE_SHA256, UPGRADE_DRY_RUN=0|1, UPGRADE_KEEP_CONFIG=0|1,
  UPGRADE_WITH_ZABBIX=0|1, UPGRADE_WITH_MCP=0|1, UPGRADE_NO_RESTART=0|1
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
    --with-mcp) with_mcp=1; shift ;;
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

need_cmd python3 sha256sum mktemp cp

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

mkdir -p "$WORK/extract"
_kit_helper=${MOSDNS_KIT_HELPER:-/usr/local/lib/mosdns/mosdns_kit.py}
if [ -r "$_kit_helper" ]; then
  python3 -B -X utf8 "$_kit_helper" extract-tar "$snapshot" "$WORK/extract" || die "ошибка распаковки архива: $archive"
else
  python3 -B -X utf8 - "$snapshot" "$WORK/extract" <<'PY' || die "ошибка распаковки архива: $archive"
from pathlib import Path, PurePosixPath
import sys
import tarfile

archive_path = Path(sys.argv[1])
extract_root = Path(sys.argv[2]).resolve()
max_members = 5000
max_bytes = 64 * 1024 * 1024
chunk_size = 64 * 1024

try:
    with tarfile.open(archive_path, "r|gz") as archive:
        member_count = 0
        total_bytes = 0
        while True:
            member = archive.next()
            if member is None:
                break
            member_count += 1
            if member_count > max_members:
                print("ОШИБКА: архив содержит слишком много записей", file=sys.stderr)
                sys.exit(1)
            if not (member.isfile() or member.isdir()):
                print(f"ОШИБКА: архив содержит недопустимые типы записей: {member.name}", file=sys.stderr)
                sys.exit(1)
            name = member.name
            if not name or "\x00" in name or "\\" in name or name.startswith("/"):
                print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                sys.exit(1)
            parts = PurePosixPath(name).parts
            if (parts and ":" in parts[0]) or any(part == ".." for part in parts):
                print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                sys.exit(1)
            if member.size < 0:
                print(f"ОШИБКА: некорректный размер записи в архиве: {name}", file=sys.stderr)
                sys.exit(1)
            if total_bytes + member.size > max_bytes:
                print("ОШИБКА: распакованный размер архива превышает 64 МиБ", file=sys.stderr)
                sys.exit(1)
            dest = (extract_root / Path(*parts)).resolve()
            if dest != extract_root and extract_root not in dest.parents:
                print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                sys.exit(1)
            if member.isdir():
                dest.mkdir(parents=True, exist_ok=True)
            else:
                dest.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as src, dest.open("wb") as dst:
                    while True:
                        chunk = src.read(chunk_size)
                        if not chunk:
                            break
                        total_bytes += len(chunk)
                        if total_bytes > max_bytes:
                            print("ОШИБКА: распакованный размер архива превышает 64 МиБ", file=sys.stderr)
                            sys.exit(1)
                        dst.write(chunk)
except (tarfile.TarError, EOFError, OSError) as error:
    print(f"ОШИБКА: не удалось прочитать архив: {error}", file=sys.stderr)
    sys.exit(1)
PY
fi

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
[ "$with_mcp" = "1" ] && set -- "$@" --with-mcp
[ "$no_restart" = "1" ] && set -- "$@" --no-restart

MOSDNS_LIB="$KIT/vm/common.sh" sh "$KIT/vm/upgrade-kit.sh" "$@"
