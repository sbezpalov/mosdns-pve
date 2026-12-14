#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
source_dir="$work/source tree"
mkdir -p "$source_dir"/{lists,generated,conf.d/nested}
printf 'plugins: []\n' > "$source_dir/config.yaml"
printf 'plugins: []\n' > "$source_dir/conf.d/nested/part.yaml"
printf 'domain:test.example\n' > "$source_dir/lists/ru-domains.txt"
case $(uname -s) in
  MINGW*|MSYS*) export MSYS="${MSYS:-} winsymlinks:sys" ;;
esac
ln -s nested/part.yaml "$source_dir/conf.d/active.yaml"
lib=$root/vm/common.sh
cat > "$work/copy.sh" <<'SH'
set -eu
. "$1"
copy_tree "$2" "$3"
SH
sh "$work/copy.sh" "$lib" "$source_dir" "$work/good"
for rel in config.yaml conf.d/active.yaml lists/ru-domains.txt; do
  cmp "$source_dir/$rel" "$work/good/$rel"
done
[ -L "$work/good/conf.d/active.yaml" ]

if command -v timeout >/dev/null && command -v mkfifo >/dev/null; then
  for rel in hosts-home.txt lists/threat-domains.txt generated/ptr-home.txt conf.d/nested/bad.yaml config.yaml; do
    if [ "$rel" = config.yaml ]; then mv "$source_dir/$rel" "$work/original"; fi
    mkfifo "$source_dir/$rel"
    code=0
    timeout 10 sh "$work/copy.sh" "$lib" "$source_dir" "$work/bad" \
      > "$work/log" 2>&1 || code=$?
    if [ "$code" != 1 ] || ! grep -Fq "${rel##*/}" "$work/log"; then
      echo "неверный отказ при FIFO $rel (код $code)" >&2
      cat "$work/log" >&2
      exit 1
    fi
    [ -p "$source_dir/$rel" ]
    rm -f -- "$source_dir/$rel"
  done
fi
echo 'Проверка подготовки пробной конфигурации пройдена.'
