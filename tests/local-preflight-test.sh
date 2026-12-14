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
for value in '65525' '65535' '0' '015353' '2+3' '-1' '655360000000000000000'; do
  PORT="$value" TMPDIR="$work/tmp" check_failure
  [ ! -e "$PREFLIGHT_MARKER" ] || { echo "принят PORT=$value" >&2; exit 1; }
done
for value in 1 65524; do
  PORT="$value" TMPDIR="$work/tmp" check_failure
  [ -s "$PREFLIGHT_MARKER" ] || { echo "отклонён PORT=$value" >&2; exit 1; }
  rm -f -- "$PREFLIGHT_MARKER"
done
TMPDIR="$work/tmp" check_failure
[ -s "$PREFLIGHT_MARKER" ] || { echo 'не выполнена проверка Python' >&2; exit 1; }
if compgen -G "$work/tmp/mosdns-local-test.*" >/dev/null; then
  echo 'после отказа Python остался временный каталог' >&2
  exit 1
fi
(
  # shellcheck source=tests/lib-python.sh
  . "$root/tests/lib-python.sh"
  tests_find_python() { printf '%s\n' python; }
  original_path=$PATH
  touch "$work/not-a-dir"
  mkdir -p "$work/blocked/python3"
  for dest in "$work/not-a-dir/bin" "$work/blocked"; do
    if tests_ensure_python3 "$dest" 2>/dev/null; then
      echo 'ошибка создания python3 проигнорирована' >&2
      exit 1
    fi
    [ "$PATH" = "$original_path" ] || { echo 'после ошибки изменён PATH' >&2; exit 1; }
  done
  chmod() { return 1; }
  if tests_ensure_python3 "$work/no-exec"; then
    echo 'ошибка установки прав python3 проигнорирована' >&2
    exit 1
  fi
  [ "$PATH" = "$original_path" ] || exit 1
  unset -f chmod
  tests_ensure_python3 "$work/ready"
  [ "$(command -v python3)" = "$work/ready/python3" ] || exit 1
)
echo 'Подготовка локального теста проверена.'
