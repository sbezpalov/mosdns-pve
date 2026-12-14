#!/bin/bash
# Проверяем загрузчики без сети. file:// должен быть отклонён до передачи данных.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export CURL_HOME="$work"
case "$(uname -s)" in
  MINGW*|MSYS*) CURL_HOME=$(cygpath -m "$work"); export MSYS2_ARG_CONV_EXCL='*' ;;
esac
printf 'write-out = "curlrc-loaded"\n' > "$work/.curlrc"
cp "$work/.curlrc" "$work/_curlrc"
url=file:///curlrc-test.invalid
control=$(curl -s --proto '=https' "$url" || :)
if [ "$control" != curlrc-loaded ]; then
  echo 'curl не прочитал контрольный файл настроек' >&2
  exit 1
fi
for script in build-template.sh vm/install-mosdns.sh vm/install-mcp.sh; do
  unset -f download
  # Изолируем функцию без запуска установки, загрузки релиза или команд PVE.
  # shellcheck disable=SC1090
  source <(sed -n '/^ *download() {/,/^ *}/p' "$script")
  args=(5 "$url")
  if [ "$script" != build-template.sh ]; then args+=("$work/out"); fi
  status=0
  download "${args[@]}" > "$work/stdout" 2> "$work/stderr" || status=$?
  if [ "$status" != 1 ] || [ -s "$work/stdout" ]; then
    echo "$script: curl применил пользовательские настройки или нарушил ограничение HTTPS" >&2
    exit 1
  fi
done
echo 'Проверка изоляции curl пройдена.'
