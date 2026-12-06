#!/bin/bash
# Общий поиск рабочего Python 3 для офлайн-тестов.
# На Windows каталог `python3` из Microsoft Store — заглушка (код выхода 9009);
# подбираем `python` или `py -3` и при необходимости создаём shim `python3` в PATH.
# Использование: . "$ROOT/tests/lib-python.sh"; tests_ensure_python3 "$WORK/bin"

tests_find_python() {
  local cand
  for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys' >/dev/null 2>&1; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  if command -v py >/dev/null 2>&1 && py -3 -c 'import sys' >/dev/null 2>&1; then
    printf '%s\n' 'py -3'
    return 0
  fi
  return 1
}

# tests_ensure_python3 <каталог-shim>: гарантирует, что в PATH есть рабочий python3.
tests_ensure_python3() {
  local bindir=$1 resolved
  resolved=$(tests_find_python) || {
    printf 'не найден рабочий Python 3 (python3, python или py -3)\n' >&2
    return 1
  }
  [ "$resolved" = python3 ] && return 0
  mkdir -p "$bindir"
  printf '#!/bin/sh\nexec %s "$@"\n' "$resolved" > "$bindir/python3"
  chmod +x "$bindir/python3"
  case ":$PATH:" in
    *":$bindir:"*) ;;
    *) PATH="$bindir:$PATH" ;;
  esac
  export PATH
}
