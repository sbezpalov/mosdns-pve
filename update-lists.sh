#!/bin/sh
# mosdns-update-lists — обновление списков для mosdns (POSIX sh, busybox ash/Alpine).
#
# Скачивает и собирает:
#   lists/ru-domains.txt   российские домены: v2fly/domain-list-community, категория category-ru
#                          (текстовые исходники, include раскрываются локально)
#   lists/ads-domains.txt  реклама/трекеры: category-ads-all (v2fly) + AdGuard DNS filter
#   lists/geoip-ru.txt     IPv4/IPv6-диапазоны России (ipverse, запасной источник — ipdeny)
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
if [ -r "$CONF" ]; then
  # shellcheck disable=SC1090
  . "$CONF"
fi

DLC_URL=${DLC_URL:-https://codeload.github.com/v2fly/domain-list-community/tar.gz/refs/heads/master}
ADGUARD_URL=${ADGUARD_URL:-https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt}
GEOIP_RU_V4_URLS=${GEOIP_RU_V4_URLS:-"https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"}
GEOIP_RU_V6_URLS=${GEOIP_RU_V6_URLS:-"https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv6-aggregated.txt https://www.ipdeny.com/ipv6/ipaddresses/aggregated/ru-aggregated.zone"}
EXTRA_ADS_URLS=${EXTRA_ADS_URLS:-}     # дополнительные списки в формате AdGuard (||domain^) или по одному домену на строку
ADS_ROOT=${ADS_ROOT:-category-ads-all} # корневая категория рекламы в v2fly
RU_ROOT=${RU_ROOT:-category-ru}        # корневая категория российских доменов в v2fly
MIN_RU_DOMAINS=${MIN_RU_DOMAINS:-1000}
MIN_ADS_DOMAINS=${MIN_ADS_DOMAINS:-3000}
MIN_GEOIP_RANGES=${MIN_GEOIP_RANGES:-1000}
CURL_OPTS=${CURL_OPTS:--fsSL --proto =https --proto-redir =https --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 180}
SERVICE=${SERVICE:-mosdns}
RESTART_CMD=${RESTART_CMD:-rc-service $SERVICE restart}
CHECK_PORT=${CHECK_PORT:-53}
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

need_cmd curl python3 awk sort cmp mktemp dig

LISTS_DIR="$MOSDNS_DIR/lists"
mkdir -p "$LISTS_DIR"

lock_maintenance "$LOCK_FILE"
WORK=$(mktemp -d "$LISTS_DIR/.update.XXXXXX")
list_names='ru-domains ads-domains geoip-ru'
publishing=0
restart_attempted=0

restart_service() {
  # OpenRC и процесс службы не должны унаследовать блокировку.
  # shellcheck disable=SC2086
  $RESTART_CMD 9>&-
}

cleanup() {
  result=$?
  trap '' INT TERM
  trap - EXIT
  if [ "$publishing" -eq 1 ]; then
    log "восстанавливаем прежние списки"
    restored=1
    for name in $list_names; do
      old="$WORK/previous/$name.txt"
      active="$LISTS_DIR/$name.txt"
      if [ -e "$old" ] || [ -L "$old" ]; then
        mv -fT "$old" "$active" || restored=0
      else
        rm -f -- "$active" || restored=0
      fi
    done
    if [ "$restored" -ne 1 ]; then
      die "не все списки восстановлены; резервные файлы в $WORK/previous"
    fi
    if [ "$restart_attempted" -eq 1 ]; then
      if ! restart_service || ! wait_for_dns "$CHECK_PORT" 10 "$probe_host"; then
        log "ОШИБКА: списки восстановлены, но сервис не подтвердил готовность"
      else
        log "откат списков завершён"
      fi
    else
      log "откат списков завершён"
    fi
  fi
  rm -rf -- "$WORK"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------- awk-скрипты
# Списки в формате AdGuard/hosts/«один домен на строку» -> domain:...
# Берутся только простые правила ||example.com^ (без модификаторов и масок); @@-исключения пропускаются.
cat > "$WORK/adguard.awk" <<'AWK'
function valid_domain(d,    parts, n, i) {
  if (d == "" || index(d, ".") == 0 || index(d, "..") > 0) return 0
  if (d ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return 0
  n = split(d, parts, ".")
  if (n < 2) return 0
  for (i = 1; i <= n; i++) {
    if (parts[i] !~ /^[A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?$/) return 0
  }
  return 1
}
{ sub(/\r$/, "") }
/^[ \t]*[!#]/ { next }
/^@@/ { next }
/^\|\|[A-Za-z0-9._-]+\^$/ {
  d = tolower(substr($0, 3, length($0) - 3))
  if (valid_domain(d)) print "domain:" d
  next
}
/^[A-Za-z0-9][A-Za-z0-9._-]*\.[A-Za-z0-9-]+[ \t]*$/ {
  gsub(/[ \t]+/, "")
  d = tolower($0)
  if (valid_domain(d)) print "domain:" d
  next
}
/^(0\.0\.0\.0|127\.0\.0\.1)[ \t]+[A-Za-z0-9._-]+[ \t]*(#.*)?$/ {
  d = tolower($2)
  if (d == "localhost" || d == "localhost.localdomain" || d == "local" || d == "0.0.0.0" || d == "broadcasthost" || d == "ip6-localhost" || d == "ip6-loopback") next
  if (valid_domain(d)) print "domain:" d
  next
}
AWK

fetch() { # fetch URL OUT
  # shellcheck disable=SC2086
  curl $CURL_OPTS "$1" -o "$2"
}

normalize_geoip() {
  python3 - "$1" "$2" <<'PY'
import ipaddress
import sys

family = int(sys.argv[1])
with open(sys.argv[2], encoding="utf-8-sig") as source:
    for number, line in enumerate(source, start=1):
        value = line.partition("#")[0].strip()
        if not value:
            continue
        try:
            if "/" not in value:
                raise ValueError
            network = ipaddress.ip_network(value)
            if network.version != family:
                raise ValueError
        except ValueError:
            raise SystemExit(f"GeoIP: строка {number} не содержит CIDR IPv{family}") from None
        print(network)
PY
}

fetch_geoip() { # fetch_geoip OUT FAMILY URL...
  out=$1
  family=$2
  shift 2
  for u in "$@"; do
    if fetch "$u" "$WORK/geoip-download" && normalize_geoip "$family" "$WORK/geoip-download" > "$out" && [ -s "$out" ]; then
      return 0
    fi
    log "источник GeoIP IPv$family недоступен или вернул некорректный список: $u"
  done
  return 1
}

# ---------------------------------------------------------------- загрузка
info "загрузка domain-list-community"
fetch "$DLC_URL" "$WORK/dlc.tgz" || die "не удалось скачать $DLC_URL"
python3 "$(dirname "$MOSDNS_LIB")/flatten-dlc.py" "$WORK/dlc.tgz" \
  "$RU_ROOT" "$WORK/ru-domains.txt" "$ADS_ROOT" "$WORK/ads-dlc.txt" \
  || die "не удалось обработать архив domain-list-community"

info "загрузка AdGuard DNS filter"
fetch "$ADGUARD_URL" "$WORK/adguard.txt" || die "не удалось скачать $ADGUARD_URL"
awk -f "$WORK/adguard.awk" "$WORK/adguard.txt" > "$WORK/ads-adguard.txt"
: > "$WORK/ads-extra.txt"
i=0
for u in $EXTRA_ADS_URLS; do
  i=$((i + 1))
  fetch "$u" "$WORK/extra-$i.txt" || die "не удалось скачать $u"
  awk -f "$WORK/adguard.awk" "$WORK/extra-$i.txt" >> "$WORK/ads-extra.txt"
done
sort -u "$WORK/ads-dlc.txt" "$WORK/ads-adguard.txt" "$WORK/ads-extra.txt" > "$WORK/ads-domains.txt"

info "загрузка geoip RU"
# shellcheck disable=SC2086
fetch_geoip "$WORK/geoip4.txt" 4 $GEOIP_RU_V4_URLS || die "не удалось получить IPv4-диапазоны RU"
# shellcheck disable=SC2086
fetch_geoip "$WORK/geoip6.txt" 6 $GEOIP_RU_V6_URLS || die "не удалось получить IPv6-диапазоны RU"
sort -u "$WORK/geoip4.txt" "$WORK/geoip6.txt" > "$WORK/geoip-ru.txt"

# ---------------------------------------------------------------- проверка размеров
count() { wc -l < "$1" | tr -d ' '; }
n_ru=$(count "$WORK/ru-domains.txt")
n_ads=$(count "$WORK/ads-domains.txt")
n_geo=$(count "$WORK/geoip-ru.txt")
info "получено: ru-domains=$n_ru ads-domains=$n_ads geoip-ru=$n_geo"
[ "$n_ru" -ge "$MIN_RU_DOMAINS" ] || die "ru-domains: $n_ru записей < $MIN_RU_DOMAINS, списки не заменены"
[ "$n_ads" -ge "$MIN_ADS_DOMAINS" ] || die "ads-domains: $n_ads записей < $MIN_ADS_DOMAINS, списки не заменены"
[ "$n_geo" -ge "$MIN_GEOIP_RANGES" ] || die "geoip-ru: $n_geo диапазонов < $MIN_GEOIP_RANGES, списки не заменены"

changed=0
for f in $list_names; do
  if [ ! -e "$LISTS_DIR/$f.txt" ] || ! cmp -s "$WORK/$f.txt" "$LISTS_DIR/$f.txt"; then
    changed=1
  fi
done
if [ "$changed" -eq 0 ] && [ "$force" -eq 0 ]; then
  info "списки не изменились, перезапуск не нужен"
  exit 0
fi

# ---------------------------------------------------------------- пробный запуск на копии
info "пробный запуск mosdns с новыми списками"
copy_tree "$MOSDNS_DIR" "$WORK/tree"
for f in $list_names; do
  cp -f "$WORK/$f.txt" "$WORK/tree/lists/$f.txt"
done
trial_start "$WORK/tree" 9>&- || die "mosdns не стартовал с новыми списками, рабочие списки не тронуты"

# ---------------------------------------------------------------- снимок и подмена
PREV="$LISTS_DIR/.prev"
mkdir -p "$PREV" "$WORK/previous"
for f in $list_names; do
  active="$LISTS_DIR/$f.txt"
  if [ -e "$active" ] || [ -L "$active" ]; then
    cp -pP "$active" "$WORK/previous/$f.txt"
    cp -pP "$active" "$WORK/backup-$f.txt"
  fi
  chmod 0644 "$WORK/$f.txt"
done

probe_host=$(dns_probe_target)
publishing=1
for f in $list_names; do
  mv -fT "$WORK/$f.txt" "$LISTS_DIR/$f.txt"
done
info "списки заменены"

if [ "$restart" -eq 1 ]; then
  restart_attempted=1
  restart_service || die "команда перезапуска вернула ошибку"
  wait_for_dns "$CHECK_PORT" 10 "$probe_host" || die "сервис не подтвердил готовность после обновления"
  info "сервис отвечает"
fi
publishing=0
for f in $list_names; do
  if [ -e "$WORK/backup-$f.txt" ] || [ -L "$WORK/backup-$f.txt" ]; then
    mv -fT "$WORK/backup-$f.txt" "$PREV/$f.txt"
  else
    rm -f -- "$PREV/$f.txt"
  fi
done
info "готово: списки обновлены"
