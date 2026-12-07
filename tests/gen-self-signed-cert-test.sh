#!/bin/bash
# Офлайн-проверка генератора сертификатов mcp/scripts/gen-self-signed-cert.sh:
# subject CN = FQDN, SAN = DNS:FQDN + IP:..., права файлов, отказ от перезаписи
# и от некорректных аргументов. Нужен openssl (в CI и Git Bash он есть).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=$ROOT/mcp/scripts/gen-self-signed-cert.sh
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

fail() { printf '%s\n' "$*" >&2; exit 1; }

command -v openssl >/dev/null 2>&1 || fail "нет openssl"

# 1. Генерация: CN = FQDN, SAN = DNS + оба IP, права 0644/0600.
sh "$SCRIPT" "$WORK/cert.pem" "$WORK/key.pem" dns1.home.arpa 192.0.2.53 198.51.100.53 >/dev/null 2>&1
subj=$(openssl x509 -in "$WORK/cert.pem" -noout -subject -nameopt RFC2253)
[[ $subj == *"CN=dns1.home.arpa"* ]] || fail "subject без CN=FQDN: $subj"
san=$(openssl x509 -in "$WORK/cert.pem" -noout -ext subjectAltName)
[[ $san == *"DNS:dns1.home.arpa"* ]] || fail "SAN без DNS:FQDN: $san"
[[ $san == *"IP Address:192.0.2.53"* ]] || fail "SAN без первого IP: $san"
[[ $san == *"IP Address:198.51.100.53"* ]] || fail "SAN без второго IP: $san"
# Git Bash на Windows эмулирует права: режимы проверяются только на Linux.
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*) ;;
  *)
    [ "$(stat -c %a "$WORK/cert.pem")" = 644 ] || fail "права cert.pem не 0644"
    [ "$(stat -c %a "$WORK/key.pem")" = 600 ] || fail "права key.pem не 0600" ;;
esac

# 2. Без FQDN — код 2.
if sh "$SCRIPT" "$WORK/c2.pem" "$WORK/k2.pem" >/dev/null 2>&1; then
  fail "вызов без FQDN не отвергнут"
fi

# 3. Некорректный FQDN (одна метка, недопустимые символы) — код 1.
if sh "$SCRIPT" "$WORK/c3.pem" "$WORK/k3.pem" mosdns >/dev/null 2>&1; then
  fail "однометочное имя принято за FQDN"
fi
if sh "$SCRIPT" "$WORK/c3.pem" "$WORK/k3.pem" 'bad_name.home.arpa' >/dev/null 2>&1; then
  fail "имя с подчёркиванием принято за FQDN"
fi

# 4. Некорректный IPv4 (в т.ч. ведущий ноль в октете) — код 1.
if sh "$SCRIPT" "$WORK/c4.pem" "$WORK/k4.pem" dns1.home.arpa 999.1.1.1 >/dev/null 2>&1; then
  fail "октет > 255 принят"
fi
if sh "$SCRIPT" "$WORK/c4.pem" "$WORK/k4.pem" dns1.home.arpa 192.0.2 >/dev/null 2>&1; then
  fail "три октета приняты за IPv4"
fi
if sh "$SCRIPT" "$WORK/c4.pem" "$WORK/k4.pem" dns1.home.arpa 010.0.0.1 >/dev/null 2>&1; then
  fail "IPv4 с ведущим нулём в октете принят"
fi
[ ! -e "$WORK/c4.pem" ] || fail "после ошибки валидации остался cert.pem"

# 5. Существующие файлы не перезаписываются; канонически совпадающий путь отвергается.
if sh "$SCRIPT" "$WORK/cert.pem" "$WORK/key.pem" dns1.home.arpa >/dev/null 2>&1; then
  fail "перезапись существующего сертификата не отвергнута"
fi
if (cd "$WORK" && sh "$SCRIPT" ./same.pem same.pem dns1.home.arpa >/dev/null 2>&1); then
  fail "совпадающие канонические пути cert/key не отвергнуты"
fi
[ ! -e "$WORK/same.pem" ] || fail "после ошибки совпадающих путей остался same.pem"
if sh "$SCRIPT" "$WORK/newdir/same.pem" "$WORK/newdir/./same.pem" dns1.home.arpa >/dev/null 2>&1; then
  fail "совпадающие пути в новом каталоге не отвергнуты"
fi
[ ! -e "$WORK/newdir" ] || fail "после отказа в несуществующем каталоге остался пустой каталог newdir"
if sh "$SCRIPT" "$WORK/trail/." "$WORK/k5.pem" dns1.home.arpa >/dev/null 2>&1; then
  fail "путь, оканчивающийся на /., принят"
fi
[ ! -e "$WORK/trail" ] && [ ! -e "$WORK/k5.pem" ] || fail "остался след после отказа пути /."

printf 'Проверка генерации сертификата пройдена.\n'
