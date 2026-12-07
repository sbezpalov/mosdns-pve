#!/bin/bash
# Запускает офлайн DNS-тест с проверенной сборкой mosdns для текущей платформы.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
version=v5.3.4
binary=mosdns
platform=$(uname -s)/$(uname -m)
case "$platform" in
  Linux/x86_64)
    target=linux-amd64
    digest=3abcc73080789eb1ccca78dab5049b85ac1e9b8f865ab60158a527b77cd72e85 ;;
  Linux/aarch64)
    target=linux-arm64
    digest=82d80a1a21606fca0bc6b65ac6f90d30cff6bb4a19a6ab6a246cf247dbb78bc0 ;;
  Darwin/x86_64)
    target=darwin-amd64
    digest=1b1486b691287cfa8042313744068b688b80709ce4993a1827ffc9643b8809d1 ;;
  Darwin/arm64)
    target=darwin-arm64
    digest=5aab6391ef1735ee35ee3c6f6b4e1518d38c2643ca4cb6fb4d537c7f617dd1f5 ;;
  MSYS*/x86_64|MINGW*/x86_64|CYGWIN*/x86_64)
    target=windows-amd64
    binary=mosdns.exe
    digest=3d55b6647e632ad86a1d86e7cf21b96bb63adfde3b4ffdc098c9af79381638ca ;;
  *) printf 'Не поддерживается платформа %s для %s\n' "$platform" "$version" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$work/bin"
export PYTHONUTF8=1

archive="$work/mosdns.zip"
curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 120 \
  "https://github.com/IrineSistiana/mosdns/releases/download/$version/mosdns-$target.zip" \
  -o "$archive"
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
