#!/bin/sh
# Самоподписанный сертификат для удалённого OpenClaw.
# Ключ и сертификат остаются на узле MCP и в Git не попадают.
#
# Использование:
#   gen-self-signed-cert.sh <cert.pem> <key.pem> <FQDN> [IPv4 ...]
#
# Правило именования: subject CN = полное DNS-имя узла (FQDN),
# SAN = DNS:<FQDN> плюс IP:<каждый переданный IPv4>.
# CN обязан быть уникальным на каждый узел: клиент на Node.js/OpenSSL
# в одном бандле доверия различает якоря по subject, и сертификаты
# с одинаковым CN схлопываются в один — доверенным остаётся только первый.
set -eu
umask 077

if [ "${1:-}" = "" ] || [ "${2:-}" = "" ] || [ "${3:-}" = "" ] || [ "${1:-}" = "-h" ]; then
  echo "Использование: $0 <cert.pem> <key.pem> <FQDN> [IPv4 ...]" >&2
  exit 2
fi

cert=$1
key=$2
fqdn=$3
shift 3

if [ "$cert" = "$key" ]; then
  echo "Пути сертификата и ключа не должны совпадать: $cert" >&2
  exit 1
fi
case "$cert:$key" in
  */|*/:*|*:)
    echo "Ожидается путь к файлу, а не каталогу" >&2
    exit 1 ;;
esac
if [ -e "$cert" ] || [ -L "$cert" ] || [ -e "$key" ] || [ -L "$key" ]; then
  echo "Файл уже есть: не перезаписываю $cert или $key" >&2
  exit 1
fi

# FQDN: минимум две метки RFC 1123.
if ! printf '%s\n' "$fqdn" | grep -Eq \
  '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$'; then
  echo "ожидается полное DNS-имя узла (FQDN), получено: $fqdn" >&2
  exit 1
fi

valid_ipv4() {
  case $1 in
    ''|*[!0-9.]*|*..*|.*|*.) return 1 ;;
  esac
  awk -F. -v ip="$1" 'BEGIN {
    if (split(ip, o, ".") != 4) exit 1
    for (i = 1; i <= 4; i++) {
      if (o[i] == "" || (length(o[i]) > 1 && substr(o[i], 1, 1) == "0") || o[i] + 0 > 255) exit 1
    }
  }'
}

san_list="DNS:$fqdn"
for ip in "$@"; do
  if ! valid_ipv4 "$ip"; then
    echo "ожидается IPv4-адрес, получено: $ip" >&2
    exit 1
  fi
  san_list="$san_list,IP:$ip"
done

command -v openssl >/dev/null 2>&1 || {
  echo "нужна команда openssl" >&2
  exit 1
}

cert_dir=$(dirname -- "$cert")
key_dir=$(dirname -- "$key")
if [ ! -d "$cert_dir" ]; then
  mkdir -p -- "$cert_dir"
  chmod 0700 "$cert_dir"
fi
if [ ! -d "$key_dir" ]; then
  mkdir -p -- "$key_dir"
  chmod 0700 "$key_dir"
fi

cert_real=$(cd -- "$cert_dir" && pwd -P)/$(basename -- "$cert")
key_real=$(cd -- "$key_dir" && pwd -P)/$(basename -- "$key")
if [ "$cert_real" = "$key_real" ]; then
  echo "Пути сертификата и ключа не должны совпадать: $cert" >&2
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-mcp-cert.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$work/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_req
prompt = no
[dn]
CN = $fqdn
[v3_req]
subjectAltName = $san_list
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
EOF

openssl req -x509 -newkey rsa:2048 -sha256 -days 825 -nodes \
  -keyout "$work/key.pem" \
  -out "$work/cert.pem" \
  -config "$work/openssl.cnf" \
  -extensions v3_req

chmod 0600 "$work/key.pem"
chmod 0644 "$work/cert.pem"
mv -f -- "$work/key.pem" "$key"
if ! mv -f -- "$work/cert.pem" "$cert"; then
  rm -f -- "$key"
  exit 1
fi

echo "Сертификат: $cert (CN=$fqdn, SAN=$san_list)"
echo "Ключ: $key"
openssl x509 -in "$cert" -noout -fingerprint -sha256
echo "Отпечаток закрепляется у клиента. Ключ в Git не копировать."
