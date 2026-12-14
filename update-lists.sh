#!/bin/sh
# mosdns-update-lists — обновление списков для mosdns (POSIX sh, busybox ash/Alpine).
#
# Скачивает и собирает:
#   lists/ru-domains.txt   российские домены: v2fly/domain-list-community, категория category-ru
#                          (текстовые исходники, include раскрываются локально)
#   lists/ads-domains.txt    реклама/трекеры: category-ads-all (v2fly) + AdGuard DNS filter
#   lists/geoip-ru.txt       IPv4/IPv6-диапазоны России (ipverse, запасной источник — ipdeny)
#   lists/threat-domains.txt (опционально) доменные фиды безопасности (THREAT_DOMAIN_URLS)
#   lists/threat-ips.txt     (опционально) IP/CIDR фиды безопасности (THREAT_IP_URLS)
# Затем: проверка размеров -> пробный запуск mosdns на копии конфигурации с новыми списками ->
# атомарная подмена файлов (rename) -> перезапуск сервиса -> контрольный запрос.
# При любой неудаче рабочие списки остаются прежними; после неудачной проверки
# на живом сервисе выполняется откат.
#
# Использование: mosdns-update-lists [--quiet] [--force] [--no-restart]
#   --force       подменять файлы, даже если содержимое не изменилось
#   --no-restart  не перезапускать сервис (для тестов)
#
# Настройки — переменные окружения или файл /etc/mosdns/update-lists.conf
# (в нём можно переопределить URL зеркал, пороги и команды).
set -eu
export LC_ALL=C

MOSDNS_LIB=${MOSDNS_LIB:-/usr/local/lib/mosdns/common.sh}
# shellcheck source=vm/common.sh
. "$MOSDNS_LIB"

CONF=${MOSDNS_UPDATE_CONF:-${MOSDNS_DIR:-/etc/mosdns}/update-lists.conf}
# Для имени без слеша POSIX-команда "." ищет файл в PATH.
case "$CONF" in
  /*) ;;
  *) CONF=./$CONF ;;
esac
if [ "$CONF" != /dev/null ] && { [ -n "${MOSDNS_UPDATE_CONF:-}" ] || [ -e "$CONF" ] || [ -L "$CONF" ]; }; then
  [ -f "$CONF" ] && [ -r "$CONF" ] || die "ожидался доступный обычный файл настроек обновления: $CONF"
  # shellcheck disable=SC1090
  . "$CONF"
fi

DLC_URL=${DLC_URL:-https://codeload.github.com/v2fly/domain-list-community/tar.gz/refs/heads/master}
DLC_URLS=${DLC_URLS:-$DLC_URL}
ADGUARD_URL=${ADGUARD_URL:-https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt}
ADGUARD_URLS=${ADGUARD_URLS:-$ADGUARD_URL}
USE_ETAG=${USE_ETAG:-no}
GEOIP_RU_V4_URLS=${GEOIP_RU_V4_URLS:-"https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"}
GEOIP_RU_V6_URLS=${GEOIP_RU_V6_URLS:-"https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv6-aggregated.txt https://www.ipdeny.com/ipv6/ipaddresses/aggregated/ru-aggregated.zone"}
EXTRA_ADS_URLS=${EXTRA_ADS_URLS:-}     # дополнительные списки в формате AdGuard (||domain^) или по одному домену на строку
BASE_MAX_BYTES=${BASE_MAX_BYTES:-33554432}
ADS_ROOT=${ADS_ROOT:-category-ads-all} # корневая категория рекламы в v2fly
RU_ROOT=${RU_ROOT:-category-ru}        # корневая категория российских доменов в v2fly
MIN_RU_DOMAINS=${MIN_RU_DOMAINS:-1000}
MIN_ADS_DOMAINS=${MIN_ADS_DOMAINS:-3000}
ADS_FILTER=${ADS_FILTER-on}
case "$ADS_FILTER" in
  on|off) ;;
  *) die "ADS_FILTER должен быть on или off" ;;
esac
ads_disabled='# ADS_FILTER=off'
MIN_GEOIP_RANGES=${MIN_GEOIP_RANGES:-1000}
THREAT_DOMAIN_URLS=${THREAT_DOMAIN_URLS:-}
THREAT_IP_URLS=${THREAT_IP_URLS:-}
THREAT_TOKEN_FILE=${THREAT_TOKEN_FILE:-}
THREAT_TRUST_INCO_CA=${THREAT_TRUST_INCO_CA:-yes}
THREAT_CA_FILE=${THREAT_CA_FILE:-}
THREAT_IP_DROP_PRIVATE=${THREAT_IP_DROP_PRIVATE:-yes}
THREAT_MAX_STALE_DAYS=${THREAT_MAX_STALE_DAYS:-7}
THREAT_MAX_BYTES=${THREAT_MAX_BYTES:-16777216}
THREAT_MAX_ENTRIES=${THREAT_MAX_ENTRIES:-250000}
FEED_HELPER=$(dirname "$MOSDNS_LIB")/threat-feeds.py
THREAT_HELPER=${THREAT_HELPER:-$FEED_HELPER}
KIT_HELPER=${KIT_HELPER:-$(mosdns_kit_helper)}
THREAT_INCO_CA=${THREAT_INCO_CA:-$(dirname "$MOSDNS_LIB")/inco-enterprise-ca.pem}
THREAT_SYSTEM_CA=${THREAT_SYSTEM_CA:-}
THREAT_CURL_OPTS=${THREAT_CURL_OPTS:-}
CURL_OPTS=${CURL_OPTS:--fsSL --proto =https --proto-redir =https --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 180}
SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}
LOCK_FILE=${LOCK_FILE:-${LOCK_DIR:+$LOCK_DIR.file}}
LOCK_FILE=${LOCK_FILE:-$MAINTENANCE_LOCK}

quiet=0
force=0
restart=1
while [ $# -gt 0 ]; do
  case "$1" in
    --quiet) quiet=1 ;;
    --force) force=1 ;;
    --no-restart) restart=0 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
  shift
done

info() { [ "$quiet" -eq 1 ] || log "$*"; }

LISTS_DIR="$MOSDNS_DIR/lists"
PENDING="$LISTS_DIR/.pending"
PREV="$LISTS_DIR/.prev"
PREV_PENDING="$LISTS_DIR/.prev.pending"
(umask 022; mkdir -p -- "$LISTS_DIR")

lock_maintenance "$LOCK_FILE"
try_lock_list_publication "$LISTS_DIR" || die "не удалось получить блокировку публикации списков"
publishing=0
restart_attempted=0

remove_abandoned_list_work() (
  root=$(cd -- "$LISTS_DIR" && pwd -P) || exit 1
  for orphan in "$root"/.update.*; do
    [ -d "$orphan" ] && [ ! -L "$orphan" ] || continue
    name=${orphan##*/}
    case "$name" in
      .update.restore.*) suffix=${name#.update.restore.} ;;
      .update.recovered.*) suffix=${name#.update.recovered.} ;;
      *) suffix=${name#.update.} ;;
    esac
    [ "${#suffix}" -eq 6 ] || continue
    case "$suffix" in *[!0-9a-zA-Z]*) continue ;; esac
    # Старые версии оставляли подтверждённую копию внутри рабочего каталога.
    [ ! -e "$orphan/confirmed-previous" ] && [ ! -L "$orphan/confirmed-previous" ] || continue
    physical=$(cd -- "$orphan" && pwd -P) || continue
    [ "$physical" = "$orphan" ] || continue
    rm -rf -- "$orphan" || log "ПРЕДУПРЕЖДЕНИЕ: не удалось убрать временный каталог $orphan"
  done
)

finish_list_metadata() (
  metadata=$1
  [ -e "$metadata" ] || [ -L "$metadata" ] || exit 0
  [ -d "$metadata" ] && [ ! -L "$metadata" ] || exit 1
  if [ -f "$metadata/.last-update" ] &&
    ! mv -fT "$metadata/.last-update" "$LISTS_DIR/.last-update"; then
    log 'ПРЕДУПРЕЖДЕНИЕ: не удалось записать время обновления основных списков'
    rm -f -- "$metadata/.last-update" || exit 1
  fi

  staged_cache="$metadata/threat-cache"
  cache_dir="$LISTS_DIR/.threat-cache"
  if [ -e "$staged_cache" ] || [ -L "$staged_cache" ]; then
    [ -d "$staged_cache" ] && [ ! -L "$staged_cache" ] || exit 1
    for feed in threat-domains threat-ips; do
      staged="$staged_cache/$feed.txt"
      marker=".last-update.$feed"
      if [ -f "$staged" ]; then
        if [ -s "$staged" ]; then
          if mkdir -p -- "$cache_dir" && mv -fT "$staged" "$cache_dir/$feed.txt"; then
            rm -f -- "$cache_dir/$feed.urls" ||
              log "ПРЕДУПРЕЖДЕНИЕ: не удалось убрать файл источников прежней копии $feed"
          else
            log "ПРЕДУПРЕЖДЕНИЕ: не удалось записать резервную копию $feed"
            rm -f -- "$staged_cache/$marker" "$staged" || exit 1
          fi
        else
          rm -f -- "$cache_dir/$feed.txt" "$cache_dir/$feed.urls" "$LISTS_DIR/$marker" ||
            log "ПРЕДУПРЕЖДЕНИЕ: не удалось удалить резервную копию или отметку $feed"
          rm -f -- "$staged" || exit 1
        fi
      fi
      if [ -f "$staged_cache/$marker" ] && ! mv -fT "$staged_cache/$marker" "$LISTS_DIR/$marker"; then
        log "ПРЕДУПРЕЖДЕНИЕ: не удалось записать время обновления $feed"
        rm -f -- "$staged_cache/$marker" || exit 1
      fi
    done
    rmdir -- "$staged_cache" || exit 1
  fi

  staged_etag="$metadata/etag-cache"
  etag_dir="$LISTS_DIR/.etag-cache"
  if [ -e "$staged_etag" ] || [ -L "$staged_etag" ]; then
    [ -d "$staged_etag" ] && [ ! -L "$staged_etag" ] || exit 1
    if mkdir -p -- "$etag_dir"; then
      # Метка разрешает повторное использование тела. При сбое между
      # переименованиями следующая загрузка должна идти без If-None-Match.
      for tag in "$staged_etag"/*.etag-v2; do
        [ -f "$tag" ] && [ ! -L "$tag" ] || continue
        key=${tag##*/}
        key=${key%.etag-v2}
        body="$staged_etag/$key.body"
        # Старый обновлятор при откате не должен передать сумму в HTTP-заголовке.
        rm -f -- "$etag_dir/$key.etag" "$etag_dir/$key.etag-v2" || continue
        [ -f "$body" ] && [ ! -L "$body" ] || continue
        if ! mv -fT "$body" "$etag_dir/$key.body" ||
          ! mv -fT "$tag" "$etag_dir/$key.etag-v2"; then
          log 'ПРЕДУПРЕЖДЕНИЕ: не удалось сохранить пару ETag и тела ответа'
        fi
      done
    fi
    rm -rf -- "$staged_etag" || exit 1
  fi
  rmdir -- "$metadata"
)

finish_previous_lists() {
  [ -e "$PREV_PENDING" ] || [ -L "$PREV_PENDING" ] || return 0
  [ -d "$PREV_PENDING" ] && [ ! -L "$PREV_PENDING" ] || return 1
  finish_list_metadata "$PREV_PENDING/metadata" || return 1
  for previous_name in $mosdns_list_names; do
    previous_file="$PREV_PENDING/$previous_name.txt"
    previous_absent="$PREV_PENDING/$previous_name.absent"
    if [ -f "$previous_file" ] || [ -L "$previous_file" ]; then
      mkdir -p -- "$PREV" || return 1
      mv -fT "$previous_file" "$PREV/$previous_name.txt" || return 1
    elif [ -f "$previous_absent" ]; then
      rm -f -- "$PREV/$previous_name.txt" || return 1
      rm -f -- "$previous_absent" || return 1
    fi
  done
  rm -f -- "$PREV_PENDING/.not-restarted" "$PREV_PENDING/.restart-ready" || return 1
  rmdir -- "$PREV_PENDING"
}

restart_service() {
  rm -f -- "$PENDING/.not-restarted" || return 1
  # Разрешаем запуск только после полной подмены или восстановления всех файлов.
  : > "$PENDING/.restart-ready" || return 1
  restart_with_cmd
}

rollback_list_update() {
  log "восстанавливаем прежние списки"
  restore_pending_lists "$LISTS_DIR" || return 1
  if [ "$1" -eq 1 ]; then
    restart_service && wait_for_config_dns 10 || return 1
  fi
  retire_pending_lists "$LISTS_DIR" || return 1
  log "откат списков завершён"
}

publish_threat_settings() (
  # Используем то же разбиение, что и при выборе источников TI.
  set -f
  # shellcheck disable=SC2086
  set -- $THREAT_DOMAIN_URLS
  domain_enabled=$(( $# > 0 ))
  # shellcheck disable=SC2086
  set -- $THREAT_IP_URLS
  ip_enabled=$(( $# > 0 ))
  settings="$WORK/.threat-enabled"
  printf '%s %s\n' "$domain_enabled" "$ip_enabled" > "$settings" &&
    chmod 0644 "$settings" && mv -fT "$settings" "$LISTS_DIR/.threat-enabled"
)

cleanup() {
  result=$?
  trap '' INT TERM
  trap - EXIT
  if [ "$publishing" -eq 1 ] && [ -d "$PENDING" ]; then
    rollback_list_update "$restart_attempted" \
      || log "ОШИБКА: не удалось завершить откат, резервные файлы в $PENDING"
  fi
  rm -rf -- "$WORK"
  exit "$result"
}
remove_abandoned_list_work || log "ПРЕДУПРЕЖДЕНИЕ: не удалось проверить временные каталоги списков"
if [ -e "$PENDING" ] || [ -L "$PENDING" ]; then
  # Старый снимок без отметки мог остаться после начала перезапуска.
  if [ "$restart" -eq 0 ] && [ ! -f "$PENDING/.not-restarted" ]; then
    die "восстановление требует перезапуска; повторите команду без --no-restart"
  fi
  rollback_list_update "$restart" || die "не удалось завершить предыдущий откат, резервные файлы в $PENDING"
fi
finish_previous_lists || die "не удалось завершить запись .prev, прежние файлы в $PREV_PENDING"
check_minimum() {
  case "$2" in *[!0-9]*) die "$1 должен быть положительным целым числом" ;; esac
  [ "$2" -gt 0 ] 2>/dev/null || die "$1 должен быть положительным целым числом"
}
check_minimum MIN_RU_DOMAINS "$MIN_RU_DOMAINS"
check_minimum MIN_ADS_DOMAINS "$MIN_ADS_DOMAINS"
check_minimum MIN_GEOIP_RANGES "$MIN_GEOIP_RANGES"
WORK=$(mktemp -d "$LISTS_DIR/.update.XXXXXX")
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
publish_threat_settings || log 'ПРЕДУПРЕЖДЕНИЕ: не удалось записать признаки включения TI-фидов'
need_cmd curl python3 awk sort cmp mktemp dig
[ -r "$KIT_HELPER" ] || die "не найден помощник $KIT_HELPER"
case "$USE_ETAG" in yes|no) ;; *) die "USE_ETAG должен быть yes или no" ;; esac
case "$BASE_MAX_BYTES" in *[!0-9]*) die "BASE_MAX_BYTES должен быть положительным целым числом" ;; esac
base_remaining=$(printf '%s\n' "$BASE_MAX_BYTES" | sed 's/^0*//')
[ "${base_remaining:-0}" -gt 0 ] 2>/dev/null || die "BASE_MAX_BYTES должен быть положительным целым числом"
METADATA="$WORK/metadata"
mkdir -p "$METADATA/threat-cache" "$METADATA/etag-cache"

etag_key() {
  printf '%s' "$1" | python3 -B -c 'import hashlib,sys; sys.stdout.write(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

etag_record() { # write BODY BUDGET TAG | read BODY BUDGET RECORD
  python3 -B - "$@" <<'PY'
import hashlib
import re
import sys

mode, body, budget, value = sys.argv[1:]
try:
    if mode == "read":
        with open(value, "rb") as record:
            tag, expected, end = record.read(8192).split(b"\n")
        if end:
            sys.exit(1)
    else:
        tag = value.encode("utf-8")
    if len(tag) > 8000 or not re.fullmatch(rb'(?:W/)?"[!#-~]*"', tag):
        sys.exit(1)
    digest = hashlib.sha256(tag + b"\n")
    remaining = int(budget)
    with open(body, "rb") as stream:
        while chunk := stream.read(min(65536, remaining + 1)):
            remaining -= len(chunk)
            if remaining < 0:
                sys.exit(1)
            digest.update(chunk)
    checksum = digest.hexdigest().encode("ascii")
    if mode == "read":
        if checksum != expected:
            sys.exit(1)
        sys.stdout.buffer.write(tag)
    else:
        sys.stdout.buffer.write(tag + b"\n" + checksum + b"\n")
except (OSError, ValueError):
    sys.exit(1)
PY
}

etag_header_value() {
  python3 -B - "$1" <<'PY'
import sys
val = ""
try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
        for line in f:
            s = line.rstrip("\r\n")
            if line.startswith("HTTP/"):
                val = ""
            elif s.lower().startswith("etag:"):
                val = s[5:].strip()
except OSError:
    pass
if "\n" not in val and "\r" not in val and val:
    sys.stdout.write(val)
PY
}

limited_curl() ( # HELPER BUDGET OUT URL [CURL_OPTIONS...]
  helper=$1
  budget=$2
  file=$3
  url=$4
  shift 4
  curl_limit=$budget
  # Для пустого остатка curl с лимитом 0 отключил бы ограничение.
  if [ "$budget" = 0 ]; then curl_limit=1; fi
  # curl игнорирует пользовательский curlrc, только если -q идёт первым.
  # -f пропускает 206 и редиректы без перехода. Проверяем итоговый код отдельно.
  set -- -q "$@" --globoff --max-filesize "$curl_limit" -o "$file" -w '%{http_code}' -- "$url"
  case "$(uname -s)" in
    Linux|Darwin) python3 "$helper" curl-with-limit "$budget" "$@" ;;
    *) curl "$@" ;;
  esac
)

download_size() ( # FILE BUDGET
  bytes=$(wc -c < "$1") || exit 1
  [ "$bytes" -le "$2" ] || exit 1
  printf '%s\n' "$bytes"
)

fetch_base() { # SOURCE URL OUT
  fb_hdr=
  fb_key=
  fb_etag=
  fb_body_cache=
  if [ "$USE_ETAG" = yes ]; then
    fb_key=$(etag_key "$2")
    fb_hdr=$WORK/hdr-$fb_key
    fb_etag_file=$LISTS_DIR/.etag-cache/$fb_key.etag-v2
    fb_body_cache=$LISTS_DIR/.etag-cache/$fb_key.body
    if [ -f "$fb_etag_file" ] && [ ! -L "$fb_etag_file" ] && [ -f "$fb_body_cache" ] && [ ! -L "$fb_body_cache" ]; then
      fb_etag=$(etag_record read "$fb_body_cache" "$base_remaining" "$fb_etag_file") || fb_etag=
    fi
  fi
  fb_code=$(
    exec 2>/dev/null
    set -f
    if [ "$USE_ETAG" = yes ]; then
      if [ -n "$fb_etag" ]; then
        # shellcheck disable=SC2086
        limited_curl "$FEED_HELPER" "$base_remaining" "$3" "$2" -H "If-None-Match: $fb_etag" -D "$fb_hdr" $CURL_OPTS
      else
        # shellcheck disable=SC2086
        limited_curl "$FEED_HELPER" "$base_remaining" "$3" "$2" -D "$fb_hdr" $CURL_OPTS
      fi
    else
      # shellcheck disable=SC2086
      limited_curl "$FEED_HELPER" "$base_remaining" "$3" "$2" $CURL_OPTS
    fi
  ) || {
    curl_status=$?
    log "ошибка загрузки $1 (curl $curl_status, остаток бюджета $base_remaining байт)"
    return 1
  }
  if [ "$USE_ETAG" = yes ] && [ -f "$fb_hdr" ] && [ "$fb_code" = 304 ]; then
    response_tag=$(etag_header_value "$fb_hdr") || return 1
    # If-None-Match допускает слабое сравнение. Без условного запроса
    # оставшееся на диске тело нельзя считать подтверждённым.
    if [ -z "$fb_etag" ] || [ ! -f "$fb_body_cache" ] || [ -L "$fb_body_cache" ] ||
      { [ -n "$response_tag" ] && [ "${response_tag#W/}" != "${fb_etag#W/}" ]; }; then
      log "неподтверждённый ответ HTTP 304 для $1"
      return 1
    fi
    if ! received=$(download_size "$fb_body_cache" "$base_remaining"); then
      log "кэшированный ETag для $1 превышает остаток бюджета ($base_remaining байт)"
      return 1
    fi
    cp -f "$fb_body_cache" "$3" || return 1
    # Файл мог измениться за время HTTP-запроса. Проверяем именно рабочую копию.
    if ! copied_tag=$(etag_record read "$3" "$base_remaining" "$fb_etag_file") || [ "$copied_tag" != "$fb_etag" ]; then
      log "не совпала контрольная сумма ETag-кеша для $1"
      return 1
    fi
    base_remaining=$((base_remaining - received))
    return 0
  fi
  if [ "$fb_code" != 200 ]; then
    log "не получен полный ответ HTTP 200 для $1"
    return 1
  fi
  if ! received=$(download_size "$3" "$base_remaining"); then
    log "превышен остаток бюджета ($base_remaining байт) при загрузке $1"
    return 1
  fi
  base_remaining=$((base_remaining - received))
  if [ "$USE_ETAG" = yes ] && [ -f "$fb_hdr" ]; then
    new_etag=$(etag_header_value "$fb_hdr")
    if [ -n "$new_etag" ]; then
      if ! cp -f "$3" "$METADATA/etag-cache/$fb_key.body" ||
        ! etag_record write "$METADATA/etag-cache/$fb_key.body" "$received" "$new_etag" > "$METADATA/etag-cache/$fb_key.etag-v2"; then
        rm -f -- "$METADATA/etag-cache/$fb_key.etag-v2" "$METADATA/etag-cache/$fb_key.body" || return 1
      fi
    fi
  fi
}

normalize_geoip() {
  python3 -B -X utf8 "$KIT_HELPER" normalize-geoip "$1" "$2"
}

fetch_geoip() { # fetch_geoip OUT FAMILY URL...
  out=$1
  family=$2
  shift 2
  available=$base_remaining
  raw_geoip=$WORK/geoip-download
  mirror_index=0
  for u in "$@"; do
    mirror_index=$((mirror_index + 1))
    mirror="GeoIP IPv$family, зеркало №$mirror_index"
    if fetch_base "$mirror" "$u" "$raw_geoip"; then
      if normalize_geoip "$family" "$raw_geoip" > "$out" && [ -s "$out" ]; then
        rm -f -- "$raw_geoip" || return 1
        return 0
      fi
      log "$mirror вернуло некорректный список"
    fi
    [ -z "$fb_key" ] || rm -f -- "$METADATA/etag-cache/$fb_key.etag-v2" "$METADATA/etag-cache/$fb_key.body"
    rm -f -- "$raw_geoip" || return 1
    base_remaining=$available
  done
  return 1
}

convert_dlc() (
  set -- "$WORK/dlc.tgz" "$RU_ROOT" "$WORK/ru-domains.txt"
  if [ "$ADS_FILTER" = on ]; then
    set -- "$@" "$ADS_ROOT" "$WORK/ads-dlc.txt"
  fi
  python3 "$(dirname "$MOSDNS_LIB")/flatten-dlc.py" "$@"
)

fetch_dlc() { # fetch_dlc URL...
  available=$base_remaining
  mirror_index=0
  for u in "$@"; do
    mirror_index=$((mirror_index + 1))
    label="domain-list-community"
    [ "$#" -eq 1 ] || label="domain-list-community, зеркало №$mirror_index"
    if fetch_base "$label" "$u" "$WORK/dlc.tgz"; then
      if convert_dlc; then
        # Только DLC формирует RU, поэтому порог можно проверить до выбора зеркала.
        n_ru=$(count "$WORK/ru-domains.txt") || return 1
        if [ "$n_ru" -ge "$MIN_RU_DOMAINS" ]; then
          rm -f -- "$WORK/dlc.tgz"
          return 0
        fi
        log "$label вернуло слишком мало доменов RU ($n_ru/$MIN_RU_DOMAINS)"
      else
        log "$label вернуло некорректный архив"
      fi
    fi
    [ -z "$fb_key" ] || rm -f -- "$METADATA/etag-cache/$fb_key.etag-v2" "$METADATA/etag-cache/$fb_key.body"
    rm -f -- "$WORK/dlc.tgz"
    base_remaining=$available
  done
  return 1
}

fetch_adguard() { # fetch_adguard URL...
  available=$base_remaining
  mirror_index=0
  for u in "$@"; do
    mirror_index=$((mirror_index + 1))
    label="AdGuard DNS filter"
    [ "$#" -eq 1 ] || label="AdGuard DNS filter, зеркало №$mirror_index"
    if fetch_base "$label" "$u" "$WORK/adguard.txt"; then
      if python3 -B -X utf8 "$KIT_HELPER" parse-adguard --out "$WORK/ads-adguard.txt" "$WORK/adguard.txt" &&
        [ -s "$WORK/ads-adguard.txt" ]; then
        rm -f -- "$WORK/adguard.txt"
        return 0
      fi
      log "$label вернуло пустой или некорректный список"
    fi
    [ -z "$fb_key" ] || rm -f -- "$METADATA/etag-cache/$fb_key.etag-v2" "$METADATA/etag-cache/$fb_key.body"
    rm -f -- "$WORK/adguard.txt"
    base_remaining=$available
  done
  return 1
}

write_threat_stub() { # write_threat_stub NAME OUT
  case "$1" in
    threat-domains)
      printf '%s\n' '# Заполняется mosdns-update-lists при заданном THREAT_DOMAIN_URLS (фиды безопасности: домены).' > "$2" ;;
    threat-ips)
      printf '%s\n' '# Заполняется mosdns-update-lists при заданном THREAT_IP_URLS (фиды безопасности: IP/CIDR).' > "$2" ;;
  esac
}

disable_threat_layer() { # disable_threat_layer NAME OUT
  : > "$METADATA/threat-cache/$1.txt"
  write_threat_stub "$1" "$2"
}

stage_base_lists_updated() {
  if ! (: > "$1/.last-update" && chmod 0644 "$1/.last-update"); then
    log 'ПРЕДУПРЕЖДЕНИЕ: не удалось подготовить время обновления основных списков'
    rm -f -- "$1/.last-update" || return 1
  fi
}

stage_threat_freshness() {
  marker_path="$METADATA/threat-cache/.last-update.$1"
  if ! (touch -r "$2" "$marker_path" && chmod 0644 "$marker_path"); then
    log "ПРЕДУПРЕЖДЕНИЕ: не удалось подготовить время обновления $1"
    rm -f -- "$marker_path" || return 1
  fi
}

use_threat_stale_or_stub() ( # NAME KIND NORM_URLS OUT
  cache_txt="$LISTS_DIR/.threat-cache/$1.txt"
  if [ -e "$cache_txt" ] || [ -L "$cache_txt" ]; then
    if age=$(printf '%s' "$3" | python3 "$THREAT_HELPER" restore-cache \
      --file "$cache_txt" --legacy-urls "$LISTS_DIR/.threat-cache/$1.urls" --out "$4" --kind "$2" \
      --max-days "$THREAT_MAX_STALE_DAYS" --max-bytes "$THREAT_MAX_BYTES" \
      --max-entries "$THREAT_MAX_ENTRIES" --drop-private "$THREAT_IP_DROP_PRIVATE"); then
      log "ПРЕДУПРЕЖДЕНИЕ: используется сохранённая копия $1 (возраст ${age} с, лимит ${THREAT_MAX_STALE_DAYS} сут.)"
      stage_threat_freshness "$1" "$cache_txt"
      exit 0
    fi
  fi
  write_threat_stub "$1" "$4"
)

threat_ready=0
threat_config_err=0
prepare_threat_fetch() {
  [ "$threat_ready" -eq 0 ] || return 0
  [ -r "$THREAT_HELPER" ] || { log "ОШИБКА: не найден $THREAT_HELPER"; threat_config_err=1; return 1; }
  case "$THREAT_TRUST_INCO_CA" in yes|no) ;; *) log "ОШИБКА: THREAT_TRUST_INCO_CA должен быть yes или no"; threat_config_err=1; return 1 ;; esac
  case "$THREAT_IP_DROP_PRIVATE" in yes|no) ;; *) log "ОШИБКА: THREAT_IP_DROP_PRIVATE должен быть yes или no"; threat_config_err=1; return 1 ;; esac
  case "$THREAT_MAX_STALE_DAYS" in ''|*[!0-9]*) log "ОШИБКА: THREAT_MAX_STALE_DAYS должен быть числом"; threat_config_err=1; return 1 ;; esac
  case "$THREAT_MAX_BYTES" in ''|*[!0-9]*) log "ОШИБКА: THREAT_MAX_BYTES должен быть числом"; threat_config_err=1; return 1 ;; esac
  case "$THREAT_MAX_ENTRIES" in ''|*[!0-9]*) log "ОШИБКА: THREAT_MAX_ENTRIES должен быть числом"; threat_config_err=1; return 1 ;; esac

  if [ -n "$THREAT_TOKEN_FILE" ]; then
    if ! python3 "$THREAT_HELPER" write-curl-auth --token-file "$THREAT_TOKEN_FILE" --out "$WORK/threat-curl.cfg"; then
      threat_config_err=1
      return 1
    fi
  fi
  if ! python3 "$THREAT_HELPER" build-ca-bundle \
      --out "$WORK/threat-ca.pem" \
      --system-ca "$THREAT_SYSTEM_CA" \
      --inco-ca "$THREAT_INCO_CA" \
      --trust-inco "$THREAT_TRUST_INCO_CA" \
      --extra-ca "$THREAT_CA_FILE"; then
    threat_config_err=1
    return 1
  fi
  threat_ready=1
  return 0
}

fetch_threat_url() ( # fetch_threat_url URL OUT REMAINING
  url=$1
  file=$2
  budget=$3
  if [ -n "$THREAT_CURL_OPTS" ]; then
    set -f
    # shellcheck disable=SC2086
    set -- $THREAT_CURL_OPTS
  elif [ -n "$THREAT_TOKEN_FILE" ]; then
    set -- -fsS --max-redirs 0 --proto =https --proto-redir =https \
      --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60
  else
    set -- -fsSL --max-redirs 5 --proto =https --proto-redir =https \
      --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60
  fi
  if [ -n "$THREAT_TOKEN_FILE" ]; then
    set -- "$@" -K "$WORK/threat-curl.cfg"
  fi
  code=$(limited_curl "$THREAT_HELPER" "$budget" "$file" "$url" "$@" --cacert "$WORK/threat-ca.pem") || exit $?
  [ "$code" = 200 ] || exit 22
)

update_threat_layer() { # update_threat_layer NAME KIND URLS OUT
  name=$1
  kind=$2
  urls=$3
  out=$4

  norm_urls=
  set -f
  # shellcheck disable=SC2086
  set -- $urls
  set +f
  for u in "$@"; do
    norm_urls=${norm_urls:+$norm_urls }$u
  done

  if [ -z "$norm_urls" ]; then
    disable_threat_layer "$name" "$out"
    return 0
  fi

  if [ "$threat_config_err" -eq 1 ] || ! prepare_threat_fetch; then
    disable_threat_layer "$name" "$out"
    return 0
  fi

  for u in "$@"; do
    if ! python3 "$THREAT_HELPER" validate-url -- "$u"; then
      disable_threat_layer "$name" "$out"
      return 0
    fi
  done
  cache_hash=$(printf '%s' "$norm_urls" | python3 -c \
    'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
  info "загрузка TI-фида $name"
  dl_ok=1
  idx=0
  remaining=$(printf '%s\n' "$THREAT_MAX_BYTES" | sed -e 's/^0*//' -e 's/^$/0/')
  initial_budget=$remaining
  for u in "$@"; do
    idx=$((idx + 1))
    dl_file="$WORK/$name-dl-$idx.txt"
    fetch_status=0
    fetch_threat_url "$u" "$dl_file" "$remaining" >/dev/null 2>&1 || fetch_status=$?
    if [ "$fetch_status" -ne 0 ]; then
      log "ПРЕДУПРЕЖДЕНИЕ: не удалось скачать TI-фид $name, источник №$idx (curl $fetch_status)"
      rm -f -- "$dl_file"
      dl_ok=0
      break
    fi
    if ! received=$(download_size "$dl_file" "$remaining"); then
      log "ПРЕДУПРЕЖДЕНИЕ: не удалось уложиться в лимит загрузки TI-фида $name, источник №$idx"
      rm -f -- "$dl_file"
      dl_ok=0
      break
    fi
    remaining=$((remaining - received))
  done

  if [ "$dl_ok" -eq 1 ]; then
    set -- "$WORK/$name-dl-"*.txt
    if [ "$kind" = ips ]; then
      set -- --drop-private "$THREAT_IP_DROP_PRIVATE" -- "$@"
    else
      set -- -- "$@"
    fi
    if python3 "$THREAT_HELPER" "normalize-$kind" --out "$out" \
      --max-bytes "$THREAT_MAX_BYTES" --max-entries "$THREAT_MAX_ENTRIES" "$@"; then
      payload_bytes=$(wc -c < "$out")
      {
        printf '# mosdns-ti-cache-v2 %s %s %s\n' "$cache_hash" "$((initial_budget - remaining))" "$payload_bytes"
        cat "$out"
      } > "$METADATA/threat-cache/$name.txt"
      stage_threat_freshness "$name" "$METADATA/threat-cache/$name.txt"
      return 0
    fi
    log "ПРЕДУПРЕЖДЕНИЕ: некорректное содержимое TI-фида $name"
  fi

  use_threat_stale_or_stub "$name" "$kind" "$norm_urls" "$out"
}

# ---------------------------------------------------------------- загрузка
count() { awk '!/^[[:space:]]*(#|$)/ { n++ } END { print n + 0 }' "$1"; }

fetch_extra_ads_all() {
  : > "$WORK/ads-extra.txt"
  ad_index=0
  for u in $EXTRA_ADS_URLS; do
    ad_index=$((ad_index + 1))
    fetch_base "дополнительного списка №$ad_index" "$u" "$WORK/extra-ad.txt" || return 1
    python3 -B -X utf8 "$KIT_HELPER" parse-adguard "$WORK/extra-ad.txt" >> "$WORK/ads-extra.txt" || return 1
    rm -f -- "$WORK/extra-ad.txt"
  done
}

base_failed=0
info "загрузка domain-list-community"
# shellcheck disable=SC2086
if ! fetch_dlc $DLC_URLS; then
  base_failed=1
fi
if [ "$ADS_FILTER" = off ]; then
  # Маркер и содержимое публикуются и откатываются одним rename.
  printf '%s\n' "$ads_disabled" > "$WORK/ads-domains.txt"
  info "автоматический фильтр рекламы отключён"
elif [ "$base_failed" -eq 0 ]; then
  info "загрузка AdGuard DNS filter"
  # shellcheck disable=SC2086
  if ! fetch_adguard $ADGUARD_URLS || ! fetch_extra_ads_all; then
    base_failed=1
  else
    sort -u "$WORK/ads-dlc.txt" "$WORK/ads-adguard.txt" "$WORK/ads-extra.txt" > "$WORK/ads-domains.txt"
  fi
fi
if [ "$base_failed" -eq 0 ]; then
  info "загрузка geoip RU"
  # shellcheck disable=SC2086
  if ! fetch_geoip "$WORK/geoip4.txt" 4 $GEOIP_RU_V4_URLS ||
    ! fetch_geoip "$WORK/geoip6.txt" 6 $GEOIP_RU_V6_URLS; then
    base_failed=1
  else
    sort -u "$WORK/geoip4.txt" "$WORK/geoip6.txt" > "$WORK/geoip-ru.txt"
  fi
fi

if [ "$base_failed" -eq 0 ]; then
  n_ru=$(count "$WORK/ru-domains.txt")
  n_ads=$(count "$WORK/ads-domains.txt")
  n_geo=$(count "$WORK/geoip-ru.txt")
  if [ "$n_ru" -lt "$MIN_RU_DOMAINS" ] || { [ "$ADS_FILTER" = on ] && [ "$n_ads" -lt "$MIN_ADS_DOMAINS" ]; } || [ "$n_geo" -lt "$MIN_GEOIP_RANGES" ]; then
    log "ПРЕДУПРЕЖДЕНИЕ: скачанные базовые списки меньше порога (ru=$n_ru/$MIN_RU_DOMAINS, ads=$n_ads/$MIN_ADS_DOMAINS, geoip=$n_geo/$MIN_GEOIP_RANGES)"
    base_failed=1
  fi
fi

if [ "$base_failed" -eq 1 ]; then
  ti_configured=0
  set -f
  # shellcheck disable=SC2086
  set -- $THREAT_DOMAIN_URLS $THREAT_IP_URLS
  set +f
  [ "$#" -gt 0 ] && ti_configured=1
  if [ "$ti_configured" -eq 1 ] &&
    [ -f "$LISTS_DIR/ru-domains.txt" ] && [ -f "$LISTS_DIR/ads-domains.txt" ] && [ -f "$LISTS_DIR/geoip-ru.txt" ] &&
    [ "$(count "$LISTS_DIR/ru-domains.txt")" -ge "$MIN_RU_DOMAINS" ] &&
    { printf '%s\n' "$ads_disabled" | cmp -s - "$LISTS_DIR/ads-domains.txt" ||
      [ "$(count "$LISTS_DIR/ads-domains.txt")" -ge "$MIN_ADS_DOMAINS" ]; } &&
    [ "$(count "$LISTS_DIR/geoip-ru.txt")" -ge "$MIN_GEOIP_RANGES" ]; then
    log "ПРЕДУПРЕЖДЕНИЕ: не удалось обновить базовые списки; сохраняются действующие базовые списки и выполняется обновление TI-фидов"
    cp "$LISTS_DIR/ru-domains.txt" "$WORK/ru-domains.txt"
    cp "$LISTS_DIR/ads-domains.txt" "$WORK/ads-domains.txt"
    cp "$LISTS_DIR/geoip-ru.txt" "$WORK/geoip-ru.txt"
    rm -rf -- "$METADATA/etag-cache"
    mkdir -p "$METADATA/etag-cache"
  else
    die "не удалось получить базовые списки"
  fi
fi

update_threat_layer threat-domains domains "$THREAT_DOMAIN_URLS" "$WORK/threat-domains.txt"
update_threat_layer threat-ips ips "$THREAT_IP_URLS" "$WORK/threat-ips.txt"

# ---------------------------------------------------------------- проверка размеров
n_ru=$(count "$WORK/ru-domains.txt")
n_ads=$(count "$WORK/ads-domains.txt")
n_geo=$(count "$WORK/geoip-ru.txt")
n_td=$(count "$WORK/threat-domains.txt")
n_ti=$(count "$WORK/threat-ips.txt")
info "получено: ru-domains=$n_ru ads-domains=$n_ads geoip-ru=$n_geo threat-domains=$n_td threat-ips=$n_ti"
[ "$n_ru" -ge "$MIN_RU_DOMAINS" ] || die "ru-domains: $n_ru записей < $MIN_RU_DOMAINS, списки не заменены"
if ! printf '%s\n' "$ads_disabled" | cmp -s - "$WORK/ads-domains.txt"; then
  [ "$n_ads" -ge "$MIN_ADS_DOMAINS" ] || die "ads-domains: $n_ads записей < $MIN_ADS_DOMAINS, списки не заменены"
fi
[ "$n_geo" -ge "$MIN_GEOIP_RANGES" ] || die "geoip-ru: $n_geo диапазонов < $MIN_GEOIP_RANGES, списки не заменены"

changed=0
for f in $mosdns_list_names; do
  if [ ! -e "$LISTS_DIR/$f.txt" ] || ! cmp -s "$WORK/$f.txt" "$LISTS_DIR/$f.txt"; then
    changed=1
  fi
done
if [ "$changed" -eq 0 ] && [ "$force" -eq 0 ]; then
  if [ "$base_failed" -eq 1 ]; then
    die "ошибка обновления базовых списков (TI-фиды без изменений)"
  fi
  stage_base_lists_updated "$METADATA"
  mkdir "$WORK/unchanged"
  mv -fT "$METADATA" "$WORK/unchanged/metadata"
  mv -fT "$WORK/unchanged" "$PREV_PENDING"
  finish_previous_lists || die "не удалось завершить запись отметки и кэша, снимок в $PREV_PENDING"
  info "списки не изменились, перезапуск не нужен"
  exit 0
fi

# ---------------------------------------------------------------- пробный запуск на копии
info "пробный запуск mosdns с новыми списками"
copy_tree "$MOSDNS_DIR" "$WORK/tree"
for f in $mosdns_list_names; do
  cp -f "$WORK/$f.txt" "$WORK/tree/lists/$f.txt"
done
# Пробная оболочка удерживает блокировку публикации до остановки пробного процесса.
trial_start "$WORK/tree" 9>&- || die "mosdns не стартовал с новыми списками, рабочие списки не тронуты"

# ---------------------------------------------------------------- снимок и подмена
mkdir -p "$PREV" "$WORK/previous"
mv -fT "$METADATA" "$WORK/previous/metadata"
: > "$WORK/previous/.not-restarted"
for f in $mosdns_list_names; do
  active="$LISTS_DIR/$f.txt"
  if [ -e "$active" ] || [ -L "$active" ]; then
    cp -pP "$active" "$WORK/previous/$f.txt"
  else
    : > "$WORK/previous/$f.absent"
  fi
  chmod 0644 "$WORK/$f.txt"
done

lock_startup || die "не удалось получить блокировку запуска"
publishing=1
mv -fT "$WORK/previous" "$PENDING"
for f in $mosdns_list_names; do
  mv -fT "$WORK/$f.txt" "$LISTS_DIR/$f.txt"
done
info "списки заменены"

if [ "$restart" -eq 1 ]; then
  restart_attempted=1
  restart_service || die "команда перезапуска вернула ошибку"
  wait_for_config_dns 10 || die "сервис не подтвердил готовность после обновления"
  info "сервис отвечает"
fi
if [ "$base_failed" -eq 0 ]; then
  stage_base_lists_updated "$PENDING/metadata"
fi
mv -fT "$PENDING" "$PREV_PENDING"
publishing=0
finish_previous_lists || die "не удалось завершить запись .prev, прежние файлы в $PREV_PENDING"
if [ "$base_failed" -eq 1 ]; then
  die "ошибка обновления базовых списков (TI-фиды обновлены)"
fi
info "готово: списки обновлены"
