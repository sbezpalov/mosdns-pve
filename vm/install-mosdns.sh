#!/bin/sh
# mosdns-install — установка/обновление бинарника mosdns v5 с GitHub (IrineSistiana/mosdns).
#
# Использование:
#   mosdns-install [--version v5.3.4|latest] [--no-restart]
#
# Переменные окружения:
#   MOSDNS_VERSION   то же, что --version (по умолчанию latest = последний стабильный релиз ветки v5.x)
#   MOSDNS_SHA256    явная контрольная сумма zip-архива (приоритетнее digest из API GitHub)
#   REQUIRE_SHA256   1 — требовать SHA-256 (по умолчанию); 0 — разрешить установку без суммы
#   MOSDNS_BIN       путь установки (по умолчанию /usr/local/bin/mosdns)
set -eu

# shellcheck source=vm/common.sh
. "${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}"

REPO=${MOSDNS_REPO:-IrineSistiana/mosdns}
API=${GITHUB_API:-https://api.github.com}
SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}
CHECK_PORT=${CHECK_PORT:-53}
version=${MOSDNS_VERSION:-latest}
restart=1
version_arg=0

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || die "флагу --version нужно значение"
      [ "$version_arg" -eq 0 ] || die "укажите версию один раз"
      version=$2; version_arg=1; shift 2 ;;
    latest|v5.*)
      [ "$version_arg" -eq 0 ] || die "укажите версию один раз"
      version=$1; version_arg=1; shift ;;
    --no-restart) restart=0; shift ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done

stable_tag() { printf '%s\n' "$1" | grep -Eq '^v5\.[0-9]+\.[0-9]+$'; }
[ "$version" = latest ] || stable_tag "$version" || die "версия должна быть latest или v5.X.Y"
case "${REQUIRE_SHA256:-1}" in 0|1) ;; *) die "REQUIRE_SHA256 должен быть 0 или 1" ;; esac

need_cmd curl jq unzip sha256sum uname
lock_maintenance "$MAINTENANCE_LOCK"

case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  armv7*) arch=arm-7 ;;
  armv6*) arch=arm-6 ;;
  armv5*) arch=arm-5 ;;
  *) die "неподдерживаемая архитектура: $(uname -m)" ;;
esac
asset="mosdns-linux-$arch.zip"

ensure_user() {
  if ! getent group mosdns >/dev/null 2>&1; then addgroup -S mosdns; fi
  if ! getent passwd mosdns >/dev/null 2>&1; then
    adduser -S -D -H -h "$MOSDNS_STATE_DIR" -s /sbin/nologin -G mosdns -g "mosdns DNS router" mosdns
  fi
  mkdir -p "$MOSDNS_STATE_DIR" "$MOSDNS_LOG_DIR"
  chown mosdns:mosdns "$MOSDNS_STATE_DIR" "$MOSDNS_LOG_DIR"
  chmod 0750 "$MOSDNS_STATE_DIR"
}

tmp=$(mktemp -d)
rel_json=$tmp/release.json
stage=
published=0
restart_attempted=0

restart_service() {
  # shellcheck disable=SC2086
  $RESTART_CMD 9>&-
}

cleanup() {
  result=$?
  trap '' INT TERM
  trap - EXIT
  if [ "$published" -eq 1 ]; then
    log "восстанавливаем прежние бинарник"
    if ! mv -fT "$stage/previous" "$MOSDNS_BIN"; then
      die "не удалось восстановить бинарник; его копия находится в $stage/previous"
    fi
    if [ "$restart_attempted" -eq 1 ]; then
      probe_host=$(dns_probe_target)
      if ! restart_service || ! wait_for_dns "$CHECK_PORT" 10 "$probe_host"; then
        log "ОШИБКА: бинарник восстановлен, но сервис не подтвердил готовность"
      fi
    fi
  fi
  if [ -n "$stage" ]; then rm -rf -- "$stage"; fi
  rm -rf -- "$tmp"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

download() {
  curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 15 --max-time "$1" "$2" -o "$3"
}

if [ "$version" = latest ]; then
  download 60 "$API/repos/$REPO/releases?per_page=30" "$tmp/releases.json" \
    || die "не удалось получить список релизов $REPO"
  jq -e '[.[] | select(.prerelease == false and .draft == false and
    (.tag_name | test("^v5\\.[0-9]+\\.[0-9]+$")))][0]' \
    "$tmp/releases.json" > "$rel_json" || die "в $REPO не найден стабильный релиз v5.x"
else
  download 60 "$API/repos/$REPO/releases/tags/$version" "$rel_json" \
    || die "не удалось получить релиз $version"
fi

tag=$(jq -er 'select(.prerelease == false and .draft == false) | .tag_name' "$rel_json") \
  || die "релиз не является стабильным или не содержит версию"
stable_tag "$tag" || die "получен невалидный тег релиза v5"
[ "$version" = latest ] || [ "$version" = "$tag" ] || die "получен релиз $tag вместо $version"
asset_json=$(jq -e --arg a "$asset" '[.assets[] | select(.name == $a)] | select(length == 1) | .[0]' "$rel_json") \
  || die "релиз $tag должен содержать один файл $asset"
url=$(printf '%s\n' "$asset_json" | jq -er '.browser_download_url | select(startswith("https://"))') \
  || die "релиз $tag не содержит HTTPS-адрес файла $asset"
digest=$(printf '%s\n' "$asset_json" | jq -r '.digest // empty')

installed=
if [ -x "$MOSDNS_BIN" ]; then
  installed=$("$MOSDNS_BIN" version 2>/dev/null | head -n 1 || true)
fi
log "релиз $tag, файл $asset; установлено: ${installed:-ничего}"
case "$installed" in
  "$tag"|"$tag"-*) log "версия $tag уже установлена"; ensure_user; exit 0 ;;
esac

want=${MOSDNS_SHA256:-}
if [ -z "$want" ]; then
  case "$digest" in
    sha256:*) want=${digest#sha256:}; [ -n "$want" ] || die "пустой digest SHA-256" ;;
    '') ;;
    *) die "неподдерживаемый тип digest" ;;
  esac
fi
if [ -n "$want" ]; then
  printf '%s\n' "$want" | grep -Eq '^[0-9a-fA-F]{64}$' || die "ожидается SHA-256 из 64 шестнадцатеричных цифр"
  want=$(printf '%s' "$want" | tr '[:upper:]' '[:lower:]')
elif [ "${REQUIRE_SHA256:-1}" = 1 ]; then
  die "релиз не публикует sha256; задайте проверенную сумму через MOSDNS_SHA256"
else
  log "ПРЕДУПРЕЖДЕНИЕ: установка без проверки SHA-256"
fi

download 300 "$url" "$tmp/$asset" || die "не удалось скачать $url"
if [ -n "$want" ]; then
  have=$(sha256sum "$tmp/$asset")
  have=${have%% *}
  [ "$have" = "$want" ] || die "sha256 не совпадает: ожидалось $want, получено $have"
  log "sha256 совпадает ($have)"
fi

unzip -p "$tmp/$asset" mosdns > "$tmp/mosdns" || die "в архиве нет бинарника mosdns"
chmod 0755 "$tmp/mosdns"
candidate_out=$("$tmp/mosdns" version 2>/dev/null) || die "скачанный бинарник не запускается"
candidate_version=$(printf '%s\n' "$candidate_out" | head -n 1)
case "$candidate_version" in "$tag"|"$tag"-*) ;; *) die "бинарник не соответствует релизу $tag" ;; esac

restart_running=0
if [ "$restart" -eq 1 ] && command -v rc-service >/dev/null 2>&1 && rc-service "$SERVICE" status >/dev/null 2>&1; then
  need_cmd dig
  [ -x "$MOSDNS_BIN" ] || die "сервис запущен, но предыдущий бинарник недоступен для отката"
  restart_running=1
fi
if [ "$restart_running" -eq 1 ] && [ -r "$MOSDNS_DIR/config.yaml" ]; then
  need_cmd dig
  copy_tree "$MOSDNS_DIR" "$tmp/tree" || die "не удалось подготовить копию конфигурации для проверки"
  MOSDNS_BIN="$tmp/mosdns" trial_start "$tmp/tree" 9>&- \
    || die "новый бинарник $tag не прошёл пробный запуск; рабочий бинарник не заменён"
fi
ensure_user
bin_dir=$(dirname "$MOSDNS_BIN")
mkdir -p "$bin_dir"
stage=$(mktemp -d "$bin_dir/.mosdns-install.XXXXXX")
install -m 0755 "$tmp/mosdns" "$stage/candidate"
if [ -x "$MOSDNS_BIN" ]; then
  cp -pP "$MOSDNS_BIN" "$stage/previous"
  cp -pP "$MOSDNS_BIN" "$stage/backup"
  mv -fT "$stage/backup" "$MOSDNS_BIN.prev"
  published=1
fi
mv -fT "$stage/candidate" "$MOSDNS_BIN"

if [ "$restart_running" -eq 1 ]; then
  probe_host=$(dns_probe_target)
  restart_attempted=1
  restart_service || die "перезапуск службы с $tag завершился ошибкой"
  wait_for_dns "$CHECK_PORT" 10 "$probe_host" || die "служба не подтвердила готовность после обновления до $tag"
  log "сервис перезапущен и отвечает"
fi
published=0
log "установлен $tag -> $MOSDNS_BIN"
