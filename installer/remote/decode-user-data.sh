#!/bin/bash
# Достаёт write_files из user-data, который собрал lib/render-user-data.sh.
# Использование: decode-user-data.sh USER_DATA.yaml КАТАЛОГ МАНИФЕСТ
# Манифест: строки «режим абсолютный-путь».
set -euo pipefail

input=${1:?}
dest_root=${2:?}
manifest=${3:?}
[ -f "$input" ] || { printf 'ОШИБКА: нет user-data: %s\n' "$input" >&2; exit 1; }
mkdir -p -- "$dest_root"
: > "$manifest"

path=
perm=
content=
has_content=0

flush() {
  [ -n "$path" ] || return 0
  case "$path" in
    /*) ;;
    *) printf 'ОШИБКА: путь user-data не абсолютный: %s\n' "$path" >&2; exit 1 ;;
  esac
  case "$path" in
    */../*|*/..|*[[:space:]]*) printf 'ОШИБКА: недопустимый путь user-data: %s\n' "$path" >&2; exit 1 ;;
  esac
  case "$perm" in
    0[0-7][0-7][0-7]) ;;
    *) printf 'ОШИБКА: режим файла %s: %s\n' "$path" "$perm" >&2; exit 1 ;;
  esac
  [ "$has_content" -eq 1 ] || { printf 'ОШИБКА: отсутствует content для %s\n' "$path" >&2; exit 1; }
  out="$dest_root$path"
  mkdir -p -- "$(dirname -- "$out")"
  if [ -n "$content" ]; then
    printf '%s' "$content" | base64 -d > "$out"
  else
    : > "$out"
  fi
  printf '%s %s\n' "$perm" "$path" >> "$manifest"
  path=
  perm=
  content=
  has_content=0
}

while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    '  - path: '*)
      flush
      path=${line#'  - path: '}
      ;;
    '    permissions: '*)
      perm=${line#'    permissions: '}
      perm=${perm//\'/}
      ;;
    '    content: '*)
      has_content=1
      content=${line#'    content: '}
      content=${content#\'}
      content=${content%\'}
      ;;
  esac
done < "$input"
flush

[ -s "$manifest" ] || { printf 'ОШИБКА: в user-data нет write_files\n' >&2; exit 1; }
