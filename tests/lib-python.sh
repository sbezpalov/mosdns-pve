#!/bin/bash
# Общий поиск рабочего Python 3 для офлайн-тестов.
# На Windows каталог `python3` из Microsoft Store — заглушка (код выхода 9009);
# подбираем `python` или `py -3` и при необходимости создаём shim `python3` в PATH.
# Использование: . "$ROOT/tests/lib-python.sh"; tests_ensure_python3 "$WORK/bin"

tests_find_python() {
  local cand
  for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  if command -v py >/dev/null 2>&1 && py -3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1; then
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
  mkdir -p -- "$bindir" || return 1
  printf '#!/bin/sh\nexec %s "$@"\n' "$resolved" > "$bindir/python3" || return 1
  chmod +x -- "$bindir/python3" || return 1
  case ":$PATH:" in
    *":$bindir:"*) ;;
    *) PATH="$bindir:$PATH" ;;
  esac
  export PATH
}

# Выбирает порты на loopback для пробного DNS, API и дополнительного слушателя.
tests_use_trial_port() {
  if [ -z "${TRIAL_PORT:-}" ]; then
    TRIAL_PORT=$(python3 -B -X utf8 - <<'PY'
from contextlib import ExitStack
import socket
import sys


def bind(stack, kind, port):
    sock = stack.enter_context(socket.socket(socket.AF_INET, kind))
    if sys.platform == "win32":
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
    sock.bind(("127.0.0.1", port))
    if kind == socket.SOCK_STREAM:
        sock.listen(1)
    return sock.getsockname()[1]


for _ in range(32):
    try:
        with ExitStack() as stack:
            port = bind(stack, socket.SOCK_STREAM, 0)
            if port > 65533:
                continue
            bind(stack, socket.SOCK_DGRAM, port)
            bind(stack, socket.SOCK_STREAM, port + 1)
            bind(stack, socket.SOCK_STREAM, port + 2)
            bind(stack, socket.SOCK_DGRAM, port + 2)
        print(port, end="")
        break
    except OSError:
        continue
else:
    sys.exit("Не удалось выбрать свободные пробные порты на 127.0.0.1")
PY
    ) || return 1
  fi
  export TRIAL_PORT
}
