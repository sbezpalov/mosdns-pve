#!/bin/sh
# Общая проверка API внутри гостя или контейнера. Подключается через . или sh -c.

mosdns_api_listeners() (
  set -- /proc/net/tcp
  if [ -e /proc/net/tcp6 ]; then
    [ -r /proc/net/tcp6 ] || exit 1
    set -- "$@" /proc/net/tcp6
  fi
  # В Linux на amd64 и arm64 адрес 127.0.0.1 здесь записан как 0100007F.
  awk '
    FNR == 1 || $4 != "0A" { next }
    {
      split(toupper($2), addr, ":")
      if (addr[2] != "238B") next
      if (addr[1] == "0100007F") loopback = 1
      else other = 1
    }
    END { exit (!loopback || other) }
  ' "$@"
)

mosdns_api_ok() (
  mosdns_api_listeners || exit 1
  response=$(curl -q -fsS --proto '=http' --noproxy '*' --max-time "${1:-5}" \
    -w '\n%{http_code}' http://127.0.0.1:9099/metrics) || exit 1
  code=${response##*'
'}
  [ "$code" = 200 ] || exit 1

  # Текстовый формат Prometheus 0.0.4, который использует mosdns.
  label='[A-Za-z_][A-Za-z0-9_]*[[:blank:]]*=[[:blank:]]*"([^"\\]|\\["\\n])*"'
  labels="\{[[:blank:]]*($label([[:blank:]]*,[[:blank:]]*$label)*[[:blank:]]*,?[[:blank:]]*)?\}"
  value='([+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?|[+-]?Inf|NaN)'
  printf '%s\n' "$response" | LC_ALL=C grep -E \
    "^[[:blank:]]*mosdns_[A-Za-z0-9_:]+($labels)?[[:blank:]]+$value([[:blank:]]+[+-]?[0-9]+)?[[:space:]]*$" >/dev/null
)
