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
# shellcheck disable=SC1090
source <(sed -n '/^download_release() {/,/^}/p' tests/test-dns-release.sh)
status=0
download_release "$url" "$work/out" > "$work/stdout" 2> "$work/stderr" || status=$?
[ "$status" -eq 1 ] && [ ! -s "$work/stdout" ] || exit 1
(
  export PATH="$work:$PATH" CURL_ATTEMPTS="$work/attempts"
  printf '#!/bin/sh\nexit 0\n' > "$work/sleep"
  cat > "$work/curl" <<'SH'
#!/bin/sh
attempts=$(cat "$CURL_ATTEMPTS")
echo "$((attempts + 1))" > "$CURL_ATTEMPTS"
if [ "$attempts" -lt "$CURL_FAILURES" ]; then exit "$CURL_ERROR"; fi
for output do :; done
printf 'bad archive' > "$output"
exit 0
SH
  chmod +x "$work/sleep" "$work/curl"
  check_attempts() {
    local status=0
    export CURL_ERROR=$1 CURL_FAILURES=$2
    echo 0 > "$CURL_ATTEMPTS"
    download_release https://example.invalid/release.zip "$work/out" || status=$?
    [ "$(cat "$CURL_ATTEMPTS")" -eq "$3" ] && [ "$status" -eq "$4" ] || exit 1
  }
  check_attempts 35 2 3 0
  check_attempts 35 3 3 35
  check_attempts 60 1 1 60
  check_attempts 22 1 1 22
  unset MSYS2_ARG_CONV_EXCL
  export CURL_ERROR=35 CURL_FAILURES=1
  echo 0 > "$CURL_ATTEMPTS"
  if bash tests/test-dns-release.sh > "$work/log" 2>&1; then exit 1; fi
  grep -Fq 'SHA-256 архива не совпадает' "$work/log"
  [ "$(cat "$CURL_ATTEMPTS")" -eq 2 ]
)
echo 'Проверка изоляции curl и повторов загрузки пройдена.'
