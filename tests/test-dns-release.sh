#!/bin/bash
# Запускает офлайн DNS-тест с проверенной сборкой mosdns для текущей платформы.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RELEASE_PIN="$ROOT/mosdns/mosdns-release.sha256"
[ -r "$RELEASE_PIN" ] || { printf 'Не найден файл версий %s\n' "$RELEASE_PIN" >&2; exit 2; }
version=$(sed -n 's/^# MOSDNS_VERSION=//p' "$RELEASE_PIN" | head -n 1)
[ -n "$version" ] || { printf 'В %s не указан # MOSDNS_VERSION=\n' "$RELEASE_PIN" >&2; exit 2; }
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
  *) printf 'Не поддерживается платформа %s для %s\n' "$platform" "$version" >&2; exit 2 ;;
esac
digest=$(awk -v asset="mosdns-${target}.zip" '$2 == asset { print $1; exit }' "$RELEASE_PIN")
[[ $digest =~ ^[0-9a-f]{64}$ ]] || { printf 'В %s не найден SHA-256 для mosdns-%s.zip\n' "$RELEASE_PIN" "$target" >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$work/bin"
export PYTHONUTF8=1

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
python3 -B -X utf8 - "$archive" "$work/$binary" "$digest" <<'PY'
import hashlib
import shutil
import sys
import zipfile
from pathlib import Path

archive, executable = map(Path, sys.argv[1:3])
with archive.open("rb") as stream:
    actual = hashlib.sha256(stream.read()).hexdigest()
if actual != sys.argv[3]:
    raise SystemExit(f"SHA-256 архива не совпадает: {actual}")
with zipfile.ZipFile(archive) as release, release.open(executable.name) as source, executable.open("wb") as output:
    shutil.copyfileobj(source, output)
executable.chmod(0o755)
PY
printf 'Проверена SHA-256 архива mosdns %s (%s)\n' "$version" "$target"
python3 -B -X utf8 "$ROOT/tests/test_dns_offline.py" "$work/$binary"
