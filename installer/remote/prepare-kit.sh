#!/bin/bash
# Переносит загруженный комплект в /root и выставляет права.
# prepare-kit.sh КАТАЛОГ_НАЗНАЧЕНИЯ КАТАЛОГ_ЗАГРУЗКИ
# Оба пути проверяются по шаблону, чтобы не задеть чужие файлы.
set -euo pipefail
umask 077

final=${1:?}
upload=${2:?}
if [[ ! $final =~ ^/root/mosdns-pve-install-[0-9]{14}$ ]]; then
  printf 'ОШИБКА: неожиданный каталог назначения\n' >&2
  exit 2
fi
if [[ ! $upload =~ ^(/root/mosdns-pve-install-[0-9]{14}|/tmp/mosdns-pve-upload\.[A-Za-z0-9._-]+|/tmp/mosdns-pve-upload-[0-9]{14})$ ]]; then
  printf 'ОШИБКА: неожиданный каталог загрузки\n' >&2
  exit 2
fi
[ ! -L "$upload" ] && [ ! -L "$final" ] || { printf 'ОШИБКА: путь не должен быть символической ссылкой\n' >&2; exit 2; }
[ -d "$upload" ] || { printf 'ОШИБКА: нет каталога %s\n' "$upload" >&2; exit 1; }

if [ "$upload" != "$final" ]; then
  rm -rf -- "$final"
  mkdir -m 700 -- "$final"
  cp -a -- "$upload"/. "$final"/
  rm -rf -- "$upload"
fi

find "$final" -type f -exec sed -i 's/\r$//' {} +
chmod 700 -- "$final"
chmod 600 -- "$final/params.env" "$final/vm-admin.pub"
find "$final" -type f -name '*.sh' -exec chmod 755 {} +
chmod 755 -- "$final/build-template.sh" "$final/deploy-clone.sh" "$final/update-lists.sh"
chown -R root:root -- "$final"
