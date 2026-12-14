#!/bin/bash
# Проверяем ранние отказы локального теста без загрузок и запуска DNS.
set -euo pipefail
unset KEEP PORT
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/tests" "$work/tmp"
cp "$root/tests/local-test.sh" "$work/tests/"
cat > "$work/tests/lib-python.sh" <<'SH'
tests_ensure_python3() {
  printf '%s\n' "$1" > "$PREFLIGHT_MARKER"
  return 1
}
SH
export PREFLIGHT_MARKER="$work/python.called"
# Страховка от реальной загрузки, если скрипт пропустит ошибку Python.
curl() { exit 97; }
export -f curl

check_failure() {
  local status=0
  bash "$work/tests/local-test.sh" > "$work/output" 2>&1 || status=$?
  if [ "$status" -ne 2 ]; then
    printf 'ожидался отказ подготовки с кодом 2, получен %s\n' "$status" >&2
    exit 1
  fi
}

TMPDIR="$work/missing" check_failure
[ ! -e "$PREFLIGHT_MARKER" ] || { echo 'после отказа mktemp началась подготовка Python' >&2; exit 1; }
TMPDIR="$work/tmp" check_failure
[ -s "$PREFLIGHT_MARKER" ] || { echo 'не выполнена проверка Python' >&2; exit 1; }
if compgen -G "$work/tmp/mosdns-local-test.*" >/dev/null; then
  echo 'после отказа Python остался временный каталог' >&2
  exit 1
fi
echo 'Подготовка локального теста проверена.'
