#!/bin/bash
# Запускает офлайн DNS-тест с проверенной сборкой mosdns для текущей платформы.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RELEASE_PIN="$ROOT/mosdns/mosdns-release.sha256"
[ -r "$RELEASE_PIN" ] || { printf 'Не найден файл версий %s\n' "$RELEASE_PIN" >&2; exit 2; }
binary=mosdns
platform=$(uname -s)/$(uname -m)
case "$platform" in
  Linux/x86_64)    target=linux-amd64 ;;
  Linux/aarch64)   target=linux-arm64 ;;
  Darwin/x86_64)   target=darwin-amd64 ;;
  Darwin/arm64)    target=darwin-arm64 ;;
  MSYS*/x86_64|MINGW*/x86_64|CYGWIN*/x86_64)
    target=windows-amd64
    binary=mosdns.exe ;;
  *) printf 'Не поддерживается платформа %s\n' "$platform" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$work/bin"
export PYTHONUTF8=1
pin=$(python3 -B -X utf8 "$ROOT/vm/mosdns_kit.py" release-pin "$RELEASE_PIN" "mosdns-$target.zip")
read -r version digest <<< "${pin%$'\r'}"

download_release() {
  local delay status
  for delay in 0 1 2; do
    if [ "$delay" -gt 0 ]; then sleep "$delay"; fi
    curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 120 \
      "$1" -o "$2" && return 0
    status=$?
    # Schannel can lose the TLS handshake before curl's transient retry logic applies.
    [ "$status" -eq 35 ] || return "$status"
  done
  return "$status"
}

archive="$work/mosdns.zip"
download_release "https://github.com/IrineSistiana/mosdns/releases/download/$version/mosdns-$target.zip" "$archive"
python3 -B -X utf8 "$ROOT/vm/mosdns_kit.py" extract-release "$archive" "$work/$binary" --sha256 "$digest"
printf 'Проверена SHA-256 архива mosdns %s (%s)\n' "$version" "$target"
python3 -B -X utf8 "$ROOT/tests/test_dns_offline.py" "$work/$binary"
