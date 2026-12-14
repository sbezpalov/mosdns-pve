#!/bin/sh
# mosdns-mcp-install — установка/обновление mosdns-mcp из релизов GitHub или локального архива
# с проверкой SHA-256, генерацией локального токена (0600) и самоподписанного TLS внутри гостя.
#
# Использование:
#   mosdns-mcp-install [--version vX.Y.Z|latest] [--archive PATH] [--sha256 HEX]
#                      [--listen ADDR] [--acl CIDRS] [--no-start] [--no-tls]
#
# Переменные окружения:
#   MOSDNS_MCP_VERSION  версия (latest или vX.Y.Z; по умолчанию latest)
#   MOSDNS_MCP_SHA256   ожидаемый SHA-256 архива .tar.gz
#   REQUIRE_SHA256      1 — требовать SHA-256 (по умолчанию); 0 — разрешить без суммы
#   MOSDNS_MCP_REPO     репозиторий GitHub (по умолчанию sbezpalov/mosdns-pve)
#   GITHUB_API          базовый URL API GitHub (по умолчанию https://api.github.com)
#   MOSDNS_MCP_LISTEN   адрес прослушивания (по умолчанию 127.0.0.1:8765)
#   MOSDNS_MCP_ACL      список CIDR (по умолчанию 127.0.0.1/32,::1/128)
set -eu
umask 077

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

log() { printf '%s %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z 2>/dev/null || date)" "$*" >&2; }
die() { log "ОШИБКА: $*"; exit 1; }

need_cmd() {
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "не найдена команда '$c'"
  done
}

REPO=${MOSDNS_MCP_REPO:-sbezpalov/mosdns-pve}
API=${GITHUB_API:-https://api.github.com}
MCP_BIN=${MOSDNS_MCP_BIN:-/usr/local/bin/mosdns-mcp}
MCP_ETC_DIR=${MOSDNS_MCP_ETC_DIR:-/etc/mosdns-mcp}
MCP_CONFD=${MOSDNS_MCP_CONFD:-/etc/conf.d/mosdns-mcp}
MCP_INIT=${MOSDNS_MCP_INIT:-/etc/init.d/mosdns-mcp}
MCP_LOGROTATE=${MOSDNS_MCP_LOGROTATE:-/etc/logrotate.d/mosdns-mcp}
MCP_GEN_CERT=${MOSDNS_MCP_GEN_CERT:-/usr/local/libexec/mosdns-mcp-gen-cert}
MCP_LOG_DIR=${MOSDNS_MCP_LOG_DIR:-/var/log/mosdns-mcp}
MCP_LISTEN=${MOSDNS_MCP_LISTEN:-127.0.0.1:8765}
MCP_ACL=${MOSDNS_MCP_ACL:-127.0.0.1/32,::1/128}
MCP_CONFIG_DIR=${MOSDNS_MCP_CONFIG_DIR:-/etc/mosdns}
MCP_CTL=${MOSDNS_MCP_CTL:-/usr/local/sbin/mosdns-ctl}

version=${MOSDNS_MCP_VERSION:-latest}
archive=${MOSDNS_MCP_ARCHIVE:-}
sha256_want=${MOSDNS_MCP_SHA256:-}
start_svc=1
want_tls=1
version_arg=0

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || die "флагу --version нужно значение"
      [ "$version_arg" -eq 0 ] || die "укажите версию один раз"
      version=$2; version_arg=1; shift 2 ;;
    --archive)
      [ "$#" -ge 2 ] || die "флагу --archive нужно значение"
      archive=$2; shift 2 ;;
    --sha256)
      [ "$#" -ge 2 ] || die "флагу --sha256 нужно значение"
      sha256_want=$2; shift 2 ;;
    --listen)
      [ "$#" -ge 2 ] || die "флагу --listen нужно значение"
      MCP_LISTEN=$2; shift 2 ;;
    --acl)
      [ "$#" -ge 2 ] || die "флагу --acl нужно значение"
      MCP_ACL=$2; shift 2 ;;
    --no-start) start_svc=0; shift ;;
    --no-tls) want_tls=0; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done

release_tag() {
  case "$1" in *'
'*) return 1 ;; esac
  printf '%s\n' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._-]+)?$'
}

case "${REQUIRE_SHA256:-1}" in 0|1) ;; *) die "REQUIRE_SHA256 должен быть 0 или 1" ;; esac
[ "$version" = latest ] || release_tag "$version" \
  || die "версия должна быть latest или vX.Y.Z"

need_cmd python3 sha256sum uname mktemp cp mv chmod mkdir

MCP_ACL=$(python3 -B - "$MCP_LISTEN" "$MCP_ACL" "$want_tls" "$MCP_CONFD" <<'PY'
import ipaddress, os, re, sys
listen, acl_raw, want_tls, conf = sys.argv[1:]
if not re.fullmatch(r"[A-Za-z0-9._:/\[\]-]+", listen):
    sys.exit(f"некорректный адрес --listen: {listen}")
is_socket = listen.startswith(("/", "unix://"))
if listen == "unix://":
    sys.exit("пустой путь Unix-сокета --listen")
if not is_socket:
    tcp = re.fullmatch(r"(?:[A-Za-z0-9._-]*|\[[0-9A-Fa-f:.]+\]):([1-9][0-9]{0,4})", listen)
    if not tcp or int(tcp[1]) > 65535:
        sys.exit("--listen требует host:port с портом 1–65535 или путь Unix-сокета")
if want_tls == "0" and not os.path.lexists(conf) and not is_socket:
    # Как в config.Validate сервера MCP. Существующий conf.d сохраняет свою пару TLS.
    host = listen.rpartition(":")[0].removeprefix("[").removesuffix("]")
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        local = host.lower() == "localhost"
    else:
        if ip.version == 6 and ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        local = ip.is_loopback
    if not local:
        sys.exit("--no-tls для новой конфигурации допустим только на loopback или Unix-сокете")
items = [part.strip() for part in acl_raw.split(",")]
if not items or any(not part for part in items):
    sys.exit("MOSDNS_MCP_ACL не должен быть пустым или содержать пустые элементы")
normalized = []
for part in items:
    try:
        net = ipaddress.ip_network(part, strict=False)
    except ValueError:
        sys.exit(f"некорректный CIDR в MOSDNS_MCP_ACL: {part}")
    if net.prefixlen == 0:
        sys.exit("MOSDNS_MCP_ACL не должен содержать маску /0 (0.0.0.0/0 или ::/0)")
    if net.version == 6 and net.prefixlen == 96 and net.network_address.ipv4_mapped is not None:
        sys.exit("MOSDNS_MCP_ACL: сеть ::ffff:0:0/96 охватывает все адреса IPv4")
    normalized.append(str(net))
print(",".join(normalized))
PY
) || die "некорректные параметры --listen или --acl"

validate_checksum() {
  case "$1" in *[!0-9a-fA-F]*) die "некорректный символ в SHA-256" ;; esac
  [ "${#1}" -eq 64 ] || die "ожидается SHA-256 из 64 шестнадцатеричных цифр"
}
[ -z "$sha256_want" ] || validate_checksum "$sha256_want"

case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) die "неподдерживаемая архитектура: $(uname -m)" ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/mosdns-mcp-install.XXXXXX") || die "не удалось создать временный каталог"
stage_bin=
im_tmp=
token_tmp=
conf_tmp=
backup_dir=
backup_bin=
rollback_pending=0
cleanup() {
  # Не передаём службе игнорирование сигналов при повторном запуске.
  trap ':' INT TERM HUP
  # После атомарного mv исходный путь исчезает, даже если сигнал пришёл
  # до выполнения следующей команды оболочки.
  if [ "$rollback_pending" -eq 1 ] && [ ! -e "$stage_bin" ]; then
    if ! mv -fT "$backup_bin" "$MCP_BIN"; then
      log "ОШИБКА: не удалось вернуть mosdns-mcp, копия сохранена в $backup_bin"
      backup_dir=
    elif restart_mcp; then
      log "прежняя версия mosdns-mcp восстановлена и запущена"
    else
      log "ОШИБКА: прежний бинарник mosdns-mcp восстановлен, но служба не запустилась"
    fi
    backup_bin=
  fi
  for tmp in "$im_tmp" "$token_tmp" "$conf_tmp" "$stage_bin"; do
    if [ -n "$tmp" ]; then rm -f -- "$tmp"; fi
  done
  if [ -n "$backup_bin" ]; then rm -f -- "$backup_bin"; fi
  if [ -n "$backup_dir" ]; then rmdir -- "$backup_dir"; fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

tar_path=
tag=$version
if [ -n "$archive" ]; then
  [ -f "$archive" ] && [ ! -L "$archive" ] || die "некорректный архив: $archive"
  tar_path=$work/archive.tar.gz
  cp -- "$archive" "$tar_path" || die "не удалось скопировать архив: $archive"
else
  need_cmd curl jq
  download() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 15 --max-time "$1" "$2" -o "$3"
  }
  rel_json=$work/release.json
  if [ "$version" = latest ]; then
    download 60 "$API/repos/$REPO/releases?per_page=30" "$work/releases.json" \
      || die "не удалось получить список релизов $REPO"
    jq -e '[.[] | select(.prerelease == false and .draft == false)][0]' \
      "$work/releases.json" > "$rel_json" || die "в $REPO не найден стабильный релиз"
    tag=$(jq -er 'select(.prerelease == false and .draft == false) | .tag_name' "$rel_json") \
      || die "релиз не является стабильным или не содержит tag_name"
  else
    download 60 "$API/repos/$REPO/releases/tags/$version" "$rel_json" \
      || die "не удалось получить релиз $version"
    tag=$(jq -er 'select(.draft == false) | .tag_name' "$rel_json") \
      || die "релиз является черновиком или не содержит tag_name"
  fi
  release_tag "$tag" || die "некорректная версия релиза mosdns-mcp"
  [ "$version" = latest ] || [ "$version" = "$tag" ] || die "получен релиз $tag вместо $version"
  ver=${tag#v}
  asset="mosdns-mcp_${ver}_linux_${arch}.tar.gz"
  asset_json=$(jq -e --arg a "$asset" '[.assets[] | select(.name == $a)] | select(length == 1) | .[0]' "$rel_json") \
    || die "релиз $tag должен содержать один файл $asset"
  url=$(printf '%s\n' "$asset_json" | jq -er '.browser_download_url | select(startswith("https://"))') \
    || die "релиз $tag не содержит HTTPS-адрес $asset"
  digest=$(printf '%s\n' "$asset_json" | jq -r '.digest // empty')

  if [ -z "$sha256_want" ] && [ -n "$digest" ]; then
    case "$digest" in
      sha256:*) sha256_want=${digest#sha256:}; [ -n "$sha256_want" ] || die "пустой digest SHA-256" ;;
      *) die "неподдерживаемый тип digest: $digest" ;;
    esac
  fi
  if [ -z "$sha256_want" ]; then
    sums_url=$(jq -r '[.assets[] | select(.name == "SHA256SUMS")] |
      if length > 1 then error("duplicate SHA256SUMS") else .[0].browser_download_url // empty end' "$rel_json") \
      || die "не удалось однозначно определить SHA256SUMS"
    if [ -n "$sums_url" ]; then
      case "$sums_url" in https://*) ;; *) die "SHA256SUMS не HTTPS" ;; esac
      download 60 "$sums_url" "$work/SHA256SUMS" || die "не удалось скачать SHA256SUMS"
      sha256_want=$(awk -v a="$asset" '
        { sub(/\r$/, ""); name=$2; sub(/^\*/, "", name); sub(/^\.\//, "", name) }
        name == a {
          if (seen++ || NF != 2 || length($1) != 64 || $1 ~ /[^0-9a-fA-F]/) exit 1
          print $1
        }
      ' "$work/SHA256SUMS") || die "повторная или некорректная запись $asset в SHA256SUMS"
    fi
  fi
  tar_path=$work/$asset
fi

if [ -n "$sha256_want" ]; then
  validate_checksum "$sha256_want"
  sha256_want=$(printf '%s' "$sha256_want" | tr '[:upper:]' '[:lower:]')
elif [ "${REQUIRE_SHA256:-1}" = 1 ]; then
  die "SHA-256 не задан и отсутствует в релизе; укажите --sha256 или MOSDNS_MCP_SHA256"
fi

if [ -z "$archive" ]; then
  download 300 "$url" "$tar_path" || die "не удалось скачать $url"
fi
if [ -n "$sha256_want" ]; then
  have=$(sha256sum "$tar_path")
  have=${have%% *}
  have=$(printf '%s' "$have" | tr '[:upper:]' '[:lower:]')
  [ "$have" = "$sha256_want" ] || die "SHA-256 не совпадает: ожидалось $sha256_want, получено $have"
  log "SHA-256 архива mosdns-mcp совпадает ($have)"
else
  log "ПРЕДУПРЕЖДЕНИЕ: установка mosdns-mcp без проверки SHA-256"
fi

mkdir -p "$work/extract"
python3 -B -X utf8 - "$tar_path" "$work/extract" <<'PY' || die "ошибка распаковки архива mosdns-mcp"
from pathlib import Path, PurePosixPath
import sys
import tarfile

archive_path = Path(sys.argv[1])
root = Path(sys.argv[2]).resolve()
max_members = 256
max_bytes = 64 * 1024 * 1024

with tarfile.open(archive_path, "r|gz") as tf:
    count = 0
    total = 0
    while True:
        member = tf.next()
        if member is None:
            break
        count += 1
        if count > max_members or not (member.isfile() or member.isdir()):
            sys.exit(1)
        name = member.name
        if not name or "\x00" in name or "\\" in name or name.startswith("/"):
            sys.exit(1)
        parts = PurePosixPath(name).parts
        if (parts and ":" in parts[0]) or any(p == ".." for p in parts) or member.size < 0:
            sys.exit(1)
        if total + member.size > max_bytes:
            sys.exit(1)
        dest = (root / Path(*parts)).resolve()
        if dest != root and root not in dest.parents:
            sys.exit(1)
        if member.isdir():
            dest.mkdir(parents=True, exist_ok=True)
        else:
            dest.parent.mkdir(parents=True, exist_ok=True)
            try:
                output = dest.open("xb")
            except FileExistsError:
                sys.exit("повторный путь в архиве mosdns-mcp")
            with output as dst, tf.extractfile(member) as src:
                while True:
                    chunk = src.read(65536)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > max_bytes:
                        sys.exit(1)
                    dst.write(chunk)
PY

pkg_bin=
pkg_dir=
if [ -f "$work/extract/mosdns-mcp" ]; then
  pkg_bin=$work/extract/mosdns-mcp
  pkg_dir=$work/extract
else
  for cand in "$work/extract"/*/mosdns-mcp; do
    [ -f "$cand" ] || continue
    [ -z "$pkg_bin" ] || die "в архиве несколько каталогов с mosdns-mcp"
    pkg_bin=$cand
    pkg_dir=${cand%/mosdns-mcp}
  done
fi
[ -n "$pkg_bin" ] && [ -f "$pkg_bin" ] || die "в архиве не найден бинарник mosdns-mcp"

chmod 0755 "$pkg_bin"
ver_out=$("$pkg_bin" version 2>/dev/null) || ver_out=$("$pkg_bin" --version 2>/dev/null) || die "бинарник mosdns-mcp не запускается"
case "$ver_out" in
  "mosdns-mcp "*) actual=v${ver_out#mosdns-mcp } ;;
  *) die "неверный ответ на запрос версии mosdns-mcp" ;;
esac
release_tag "$actual" || die "некорректная версия бинарника mosdns-mcp"
[ "$tag" = latest ] || [ "$actual" = "$tag" ] || die "версия бинарника mosdns-mcp $actual вместо $tag"
log "проверен бинарник: $ver_out"

need_cmd flock
bin_dir=$(dirname -- "$MCP_BIN")
(umask 022; mkdir -p -- "$bin_dir")
lock_file=$MCP_BIN.install.flock
# Открытие FIFO на запись зависнет до вызова flock -n.
if [ -L "$lock_file" ] || { [ -e "$lock_file" ] && [ ! -f "$lock_file" ]; }; then
  die "нужен обычный файл блокировки: $lock_file"
fi
exec 8>>"$lock_file"
flock -n 8 || die "не удалось получить блокировку установки mosdns-mcp"
for dest in "$MCP_BIN" "$MCP_CONFD" "$MCP_INIT" "$MCP_LOGROTATE" "$MCP_GEN_CERT"; do
  if [ -e "$dest" ] && [ ! -f "$dest" ]; then
    die "ожидается обычный файл назначения: $dest"
  fi
done
token_file=$MCP_ETC_DIR/token
# Существующий conf.d может ссылаться на другой источник токена.
if [ ! -e "$MCP_CONFD" ] && [ ! -L "$MCP_CONFD" ] && { [ -e "$token_file" ] || [ -L "$token_file" ]; }; then
  python3 -B - "$token_file" <<'PY' || die "проверьте существующий файл токена MCP"
import os, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    with os.fdopen(fd, "rb") as stream:
        mode = os.fstat(fd).st_mode
        if not stat.S_ISREG(mode) or (os.name == "posix" and mode & 0o077):
            sys.exit("токен MCP требует обычный файл с правами только для владельца")
        raw = stream.read(65537)
except OSError:
    sys.exit("не удалось прочитать файл токена MCP")
secret = raw.rstrip(b"\r\n")
text = secret.decode("utf-8", "surrogateescape")
if len(raw) > 65536 or not secret or text.strip() != text or any(
    (b < 32 and b != 9) or b == 127 for b in secret
):
    sys.exit("некорректное содержимое файла токена MCP")
PY
fi
(umask 022; mkdir -p -- "$MCP_LOG_DIR" "$MCP_ETC_DIR")
chmod 0755 "$MCP_ETC_DIR"
chmod 0750 "$MCP_LOG_DIR"
stage_bin=$(mktemp "${bin_dir%/}/.mosdns-mcp.XXXXXX")
cp -f "$pkg_bin" "$stage_bin"
chmod 0755 "$stage_bin"

install_missing() {
  im_mode=$1; im_src=$2; im_dst=$3
  [ -r "$im_src" ] || return 0
  if [ ! -e "$im_dst" ] && [ ! -L "$im_dst" ]; then
    (umask 022; mkdir -p -- "$(dirname -- "$im_dst")")
    im_tmp=$(mktemp "$(dirname -- "$im_dst")/.mosdns-mcp-f.XXXXXX")
    cp -f "$im_src" "$im_tmp" && chmod "$im_mode" "$im_tmp" && mv -fT "$im_tmp" "$im_dst" || return $?
    im_tmp=
  fi
}

[ -r "$MCP_INIT" ] || install_missing 0755 "$pkg_dir/openrc/mosdns-mcp" "$MCP_INIT"
[ -r "$MCP_LOGROTATE" ] || install_missing 0644 "$pkg_dir/logrotate-mosdns-mcp" "$MCP_LOGROTATE"
[ -r "$MCP_GEN_CERT" ] || install_missing 0755 "$pkg_dir/scripts/gen-self-signed-cert.sh" "$MCP_GEN_CERT"

if [ ! -e "$token_file" ] && [ ! -L "$token_file" ]; then
  token_tmp=$(mktemp "$MCP_ETC_DIR/.token.XXXXXX")
  python3 -c 'import secrets, sys; sys.stdout.write(secrets.token_hex(32) + "\n")' > "$token_tmp"
  chmod 0600 "$token_tmp"
  mv -fT "$token_tmp" "$token_file"
  token_tmp=
  log "сгенерирован локальный токен $token_file (режим 0600)"
fi

is_non_loopback() {
  case "$1" in
    unix://*|/*|127.0.0.1|127.0.0.1:*|localhost|localhost:*|::1|\[::1\]|\[::1\]:*) return 1 ;;
    *) return 0 ;;
  esac
}

cert_file=$MCP_ETC_DIR/tls/cert.pem
key_file=$MCP_ETC_DIR/tls/key.pem
use_tls=0
if [ "$want_tls" -eq 1 ] && is_non_loopback "$MCP_LISTEN"; then
  tls_dir=$MCP_ETC_DIR/tls
  (umask 022; mkdir -p -- "$tls_dir")
  chmod 0755 "$tls_dir"
  if [ -L "$cert_file" ] || [ -L "$key_file" ]; then
    die "TLS сертификат или ключ не должен быть симлинком: $tls_dir"
  fi
  if { [ -e "$cert_file" ] && [ ! -e "$key_file" ]; } || { [ ! -e "$cert_file" ] && [ -e "$key_file" ]; }; then
    die "неполное состояние TLS (есть только сертификат или только ключ): $tls_dir"
  fi
  if [ ! -e "$cert_file" ] && [ ! -e "$key_file" ]; then
    [ -r "$MCP_GEN_CERT" ] || die "нет скрипта генерации сертификата: $MCP_GEN_CERT"
    need_cmd openssl
    fqdn=$(hostname -f 2>/dev/null || hostname 2>/dev/null || printf 'mosdns')
    case "$fqdn" in
      *.*) ;;
      *) fqdn="${fqdn}.home.arpa" ;;
    esac
    listen_ip=${MCP_LISTEN%:*}
    listen_ip=${listen_ip#\[}; listen_ip=${listen_ip%\]}
    if printf '%s\n' "$listen_ip" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' && [ "$listen_ip" != "0.0.0.0" ]; then
      sh "$MCP_GEN_CERT" "$cert_file" "$key_file" "$fqdn" "$listen_ip" >/dev/null
    else
      sh "$MCP_GEN_CERT" "$cert_file" "$key_file" "$fqdn" >/dev/null
    fi
    chmod 0644 "$cert_file"
    chmod 0600 "$key_file"
  elif [ ! -f "$cert_file" ] || [ ! -f "$key_file" ]; then
    die "TLS сертификат и ключ должны быть обычными файлами: $tls_dir"
  fi
  # Отпечаток проверяет только сертификат. Проверяем также ключ до публикации.
  python3 -B - "$cert_file" "$key_file" <<'PY' || die "не удалось проверить пару TLS"
import os, ssl, stat, sys
cert, key = sys.argv[1:]
for path in (cert, key):
    info = os.lstat(path)
    if not stat.S_ISREG(info.st_mode) or info.st_size > 1 << 20:
        sys.exit("для TLS нужны обычные файлы размером до 1 МиБ")
    if path == key and os.name == "posix" and info.st_mode & 0o077:
        sys.exit("приватный ключ TLS должен быть доступен только владельцу")
try:
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password=b"")
except (OSError, ValueError):
    sys.exit("некорректная пара TLS: проверьте сертификат и приватный ключ")
PY
  use_tls=1
  if ! fp=$("$stage_bin" fingerprint "$cert_file" 2>/dev/null); then
    need_cmd openssl
    fp=$(openssl x509 -in "$cert_file" -noout -fingerprint -sha256)
  fi
  log "TLS сертификат MCP ($cert_file): $fp"
fi

check_conf_val() {
  python3 -B - "$1" "$2" <<'PY' || die "недопустимый символ в значении $1"
import sys
val = sys.argv[2]
if any(c in val for c in ("'", "\n", "\r", "\x00")):
    sys.exit(1)
PY
}

if [ ! -e "$MCP_CONFD" ] && [ ! -L "$MCP_CONFD" ]; then
  check_conf_val MOSDNS_MCP_LISTEN "$MCP_LISTEN"
  check_conf_val MOSDNS_MCP_ACL "$MCP_ACL"
  check_conf_val MOSDNS_MCP_TOKEN_FILE "$token_file"
  check_conf_val MOSDNS_MCP_CONFIG_DIR "$MCP_CONFIG_DIR"
  check_conf_val MOSDNS_MCP_CTL "$MCP_CTL"
  if [ "$use_tls" -eq 1 ]; then
    check_conf_val MOSDNS_MCP_TLS_CERT "$cert_file"
    check_conf_val MOSDNS_MCP_TLS_KEY "$key_file"
  fi
  (umask 022; mkdir -p -- "$(dirname -- "$MCP_CONFD")")
  conf_tmp=$(mktemp "$(dirname -- "$MCP_CONFD")/.mosdns-mcp-conf.XXXXXX")
  {
    printf '%s\n' "# Сгенерировано mosdns-mcp-install. Секреты хранятся в $MCP_ETC_DIR (0600)."
    printf '%s\n' "export MOSDNS_MCP_TRANSPORT='http'"
    printf "export MOSDNS_MCP_LISTEN='%s'\n" "$MCP_LISTEN"
    printf "export MOSDNS_MCP_ACL='%s'\n" "$MCP_ACL"
    printf "export MOSDNS_MCP_TOKEN_FILE='%s'\n" "$token_file"
    if [ "$use_tls" -eq 1 ]; then
      printf "export MOSDNS_MCP_TLS_CERT='%s'\n" "$cert_file"
      printf "export MOSDNS_MCP_TLS_KEY='%s'\n" "$key_file"
    fi
    printf "export MOSDNS_MCP_CONFIG_DIR='%s'\n" "$MCP_CONFIG_DIR"
    printf "export MOSDNS_MCP_CTL='%s'\n" "$MCP_CTL"
    printf '%s\n' "export MOSDNS_MCP_API_URL='http://127.0.0.1:9099'"
  } > "$conf_tmp"
  chmod 0600 "$conf_tmp"
  mv -fT "$conf_tmp" "$MCP_CONFD"
  conf_tmp=
  log "создана конфигурация $MCP_CONFD (существующие настройки сохраняются)"
fi

# Блокировку держит установщик, запущенная служба не должна её наследовать.
restart_mcp() {
  if [ -n "${RC_SERVICE_CMD:-}" ]; then
    # shellcheck disable=SC2086
    $RC_SERVICE_CMD
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service mosdns-mcp restart
  fi
} 8>&-

if [ "$start_svc" -eq 1 ]; then
  if [ -f "$MCP_BIN" ] || [ -L "$MCP_BIN" ]; then
    backup_dir=$(mktemp -d "${bin_dir%/}/.mosdns-mcp.previous.XXXXXX")
    backup_bin=$backup_dir/previous
    cp -pP "$MCP_BIN" "$backup_bin"
  fi
  if [ -n "${RC_UPDATE_CMD:-}" ]; then
    # shellcheck disable=SC2086
    $RC_UPDATE_CMD
  elif command -v rc-update >/dev/null 2>&1; then
    rc-update add mosdns-mcp default >/dev/null
  fi
fi

# До завершения подготовки TLS и conf.d оставляем прежний бинарник на месте.
if [ -n "$backup_bin" ]; then rollback_pending=1; fi
mv -fT "$stage_bin" "$MCP_BIN"
if [ "$start_svc" -eq 1 ] && ! restart_mcp; then
  [ -n "$backup_bin" ] || die "не удалось запустить mosdns-mcp, предыдущей копии нет"
  die "не удалось запустить новую версию mosdns-mcp"
fi
rollback_pending=0
stage_bin=
log "установка mosdns-mcp завершена -> $MCP_BIN"
