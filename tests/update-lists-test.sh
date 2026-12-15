#!/bin/bash
# Офлайн-тест замены списков с имитацией сбоев файловой системы и OpenRC.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"
tests_use_trial_port

mkdir -p "$WORK/bin" "$WORK/source/fixture/data"
printf 'ru.example\n' > "$WORK/source/fixture/data/category-ru"
printf 'ads.example\n' > "$WORK/source/fixture/data/category-ads-all"
tar -czf "$WORK/dlc.tgz" -C "$WORK/source" fixture
printf 'tracker.example\r\n||ad.example^\r\n@@||allowed.example^\r\n0.0.0.0 localhost\r\n127.0.0.1 adhost.example # comment\r\n||com^\r\n||1.2.3.4^\r\n' > "$WORK/adguard"
printf 'extra-ad.example\n' > "$WORK/extra-ads"
printf '192.0.2.0/24\n' > "$WORK/geo4"
printf '2001:0DB8::/32 # comment\r\n' > "$WORK/geo6"
printf '192.0.2.0/24\n' > "$WORK/geo6-wrong-family"
printf '# empty feed\n' > "$WORK/geo6-empty"

export REAL_MV REAL_SLEEP RESTART_STATE="$WORK/restart-count" FIXTURE_DIR="$WORK" TI_CURL_LOG="$WORK/ti-curl.log"
export MOCK_CONFIG_CONV="$ROOT/tests/fixtures/mosdns-config-conv.py"
REAL_MV=$(command -v mv)
REAL_SLEEP=$(command -v sleep)
cat > "$WORK/bin/curl" <<'SH'
#!/bin/sh
[ "$1" = -q ] || exit 90
url=
out=
has_k=0
has_cacert=0
max_redirs=
max_filesize=
dump_hdr=
write_out=
if_none_match=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w) write_out=$2; shift 2 ;;
    -K) has_k=1; [ -f "$2" ] || exit 3; shift 2 ;;
    --cacert) has_cacert=1; [ -s "$2" ] || exit 4; shift 2 ;;
    --max-redirs) max_redirs=$2; shift 2 ;;
    --max-filesize) max_filesize=$2; shift 2 ;;
    -D) dump_hdr=$2; shift 2 ;;
    -H)
      case "$2" in
        If-None-Match:\ *) if_none_match=${2#If-None-Match: } ;;
      esac
      shift 2 ;;
    --proto|--proto-redir|--retry-delay|--connect-timeout|--max-time|--retry) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
[ -n "$url" ] && [ -n "$out" ] || exit 2
[ "$write_out" = '%{http_code}' ] || exit 91
http_code=200
case "$url" in
  https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/tif.mini-onlydomains.txt)
    [ "$has_cacert:$has_k" = 1:0 ] || exit 5
    printf '# Threat Intelligence Feeds\nunsafe.example\n' > "$out"
    ;;
  https://www.spamhaus.org/drop/drop.txt)
    [ "$has_cacert:$has_k" = 1:0 ] || exit 5
    printf '; DROP IPv4\n93.184.216.0/24 ; test\n10.0.0.0/8\n' > "$out"
    ;;
  https://www.spamhaus.org/drop/dropv6.txt)
    [ "$has_cacert:$has_k" = 1:0 ] || exit 5
    printf '; DROP IPv6\n2606:4700::/32 ; test\n' > "$out"
    ;;
  https://mirror-fixture.invalid/invalid-geo6\?*)
    dd if="$FIXTURE_DIR/geo6-wrong-family" of="$out" bs=1024 2>/dev/null || exit 1
    ;;
  https://mirror-fixture.invalid/*)
    printf 'test curl stdout for %s\n' "$url"
    printf 'test curl stderr for %s\n' "$url" >&2
    exit 22
    ;;
  https://fixture/*)
    http_code=${TI_HTTP_CODE:-200}
    [ "$has_cacert" -eq 1 ] || exit 5
    name=${url#https://fixture/}
    if [ -n "${TI_LIMIT_TRACE:-}" ]; then
      printf '%s\n' "$max_filesize" > "$TI_LIMIT_TRACE/$name"
    elif [ "${TI_SKIP_CURL_LOG:-0}" != 1 ]; then
      printf 'url=%s cacert=%s auth=%s redirs=%s\n' "$url" "$has_cacert" "$has_k" "${max_redirs:-unset}" >> "$TI_CURL_LOG"
    fi
    if [ "${TI_CURL_FAIL:-0}" = 1 ]; then
      printf 'test curl diagnostics for %s\n' "$url" >&2
      exit 22
    fi
    if [ "${TI_ENFORCE_CURL_LIMIT:-0}" = 1 ] && [ -n "$max_filesize" ] && [ "$max_filesize" -gt 0 ] &&
      [ "$(wc -c < "$FIXTURE_DIR/$name")" -gt "$max_filesize" ]; then
      exit 63
    fi
    # Записываем ровно размер фикстуры без оптимизации копирования целого файла.
    dd if="$FIXTURE_DIR/$name" of="$out" bs=1 2>/dev/null || exit 1
    ;;
  *)
    if [ "$url" = "$DLC_URL" ]; then http_code=${DLC_HTTP_CODE:-200}; fi
    if [ -n "${BASE_CURL_TRACE:-}" ]; then
      printf '%s\n' "$max_filesize" > "$BASE_CURL_TRACE/${url##*/}"
    fi
    if [ "${BASE_FAIL_DLC:-0}" = 1 ] && [ "$url" = "$DLC_URL" ]; then
      exit 22
    fi
    if [ -n "$dump_hdr" ]; then
      if [ "$url" = "$DLC_URL" ] && [ -n "${DLC_FORCE_304:-}" ]; then
        if [ -n "${DLC_CHANGE_CACHE:-}" ]; then printf 'broken' > "$DLC_CHANGE_CACHE"; fi
        printf 'HTTP/1.1 304 Not Modified\r\nETag: %s\r\n\r\n' "$DLC_FORCE_304" > "$dump_hdr"
        printf '304'
        : > "$out"
        exit 0
      fi
      if [ -n "${ETAG_WANT:-}" ] && [ "$if_none_match" = "$ETAG_WANT" ]; then
        printf 'HTTP/1.1 304 Not Modified\r\nETag: %s\r\n\r\n' "$ETAG_WANT" > "$dump_hdr"
        printf '304'
        : > "$out"
        exit 0
      fi
      printf 'HTTP/1.1 200 OK\r\nETag: "%s"\r\n\r\n' "${ETAG_NEW:-v1}" > "$dump_hdr"
    fi
    dd if="$url" of="$out" bs=1024 2>/dev/null || exit 1
    ;;
esac
printf '%s' "$http_code"
SH
cat > "$WORK/bin/mosdns" <<'SH'
#!/bin/sh
if [ "${1:-}:${2:-}" = config:conv ]; then
  exec python3 -B "$MOCK_CONFIG_CONV" "$4" "$6"
fi
if [ "${CHECK_TRIAL_PUBLICATION_LOCK:-0}" = 1 ] && [ -e /proc/self/fd/8 ]; then exit 1; fi
while :; do "$REAL_SLEEP" 0.1; done
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
status=NOERROR
if [ "${CHECK_TRIAL_PUBLICATION_LOCK:-0}" = 1 ] && [ "$7" = "$TRIAL_PORT" ]; then
  [ -e /proc/self/fd/8 ] || exit 1
fi
if [ "$7" = "$CHECK_PORT" ] && [ "${DNS_SCENARIO:-}" = servfail ] \
  && [ "$(cat "$RESTART_STATE")" = 1 ]; then
  status=SERVFAIL
fi
case "${DNS_SCENARIO:-}:$(cat "$RESTART_STATE"): $* " in
  'tcp-fail:1: '*'+tcp '*) exit 9 ;;
esac
printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 100\n' "$status"
SH
cat > "$WORK/bin/restart-test" <<'SH'
#!/bin/sh
if [ "${CHECK_STARTUP_LOCK:-0}" = 1 ]; then
  # shellcheck source=/dev/null
  . "$MOSDNS_LIB"
  recover_lists_before_start || exit 1
fi
count=$(cat "$RESTART_STATE")
printf '%s\n' "$((count + 1))" > "$RESTART_STATE"
if [ "${PUBLISH_SCENARIO:-}" = restart ]; then
  kill -KILL "$(cat "$FIXTURE_DIR/interrupted-updater")"
  exit 1
fi
[ "$count" -ne 0 ] || [ "${RESTART_SCENARIO:-}" != fail ]
SH
cat > "$WORK/bin/mv" <<'SH'
#!/bin/sh
if [ -n "${FAIL_ETAG_PATH:-}" ] && [ "${3:-}" = "$FAIL_ETAG_PATH" ]; then
  exit 1
fi
if [ "${PUBLISH_SCENARIO:-}" = metadata-interrupt ] && [ "${3:-}" = "$MOSDNS_DIR/lists/.prev.pending" ]; then
  [ "$PPID" = "$(cat "$FIXTURE_DIR/interrupted-updater")" ] || exit 2
  "$REAL_MV" "$@" || exit 1
  kill -KILL "$PPID"
  exit 0
fi
if [ "${PUBLISH_SCENARIO:-}" = confirm-interrupt ] && [ "${3:-}" = "$MOSDNS_DIR/lists/.prev/ru-domains.txt" ]; then
  [ "$PPID" = "$(cat "$FIXTURE_DIR/interrupted-updater")" ] || exit 2
  "$REAL_MV" "$@" || exit 1
  kill -KILL "$PPID"
  exit 0
fi
if [ "${PUBLISH_SCENARIO:-}" = interrupt ] && [ "${3:-}" = "$MOSDNS_DIR/lists/ads-domains.txt" ]; then
  case "$2" in
    */.update.*/ads-domains.txt)
      [ "$PPID" = "$(cat "$FIXTURE_DIR/interrupted-updater")" ] || exit 2
      "$REAL_MV" "$@" || exit 1
      kill -KILL "$PPID"
      exit ;;
  esac
fi
if [ "${PUBLISH_SCENARIO:-}" = fail ] && [ "${3:-}" = "$MOSDNS_DIR/lists/ads-domains.txt" ]; then
  case "$2" in
    */previous/*) ;;
    */.update.*/ads-domains.txt) exit 1 ;;
  esac
fi
if [ "${PUBLISH_SCENARIO:-}" = restore-fail ]; then
  case "${2:-}" in */.update.restore.*/geoip-ru.txt) exit 1 ;; esac
fi
exec "$REAL_MV" "$@"
SH
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
# Git Bash на Windows не поставляет flock. В Linux тест использует реальную утилиту.
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*)
    if ! command -v flock >/dev/null 2>&1; then
      printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/flock"
    fi ;;
esac
chmod +x "$WORK/bin/"*

export PATH="$WORK/bin:$PATH" RESTART_CMD=restart-test CHECK_PORT=15553

# Противоречивая отметка в конце снимка не должна затрагивать другие списки.
MOSDNS_DIR="$WORK/list recovery" sh -eus "$ROOT" <<'SH'
lists="$MOSDNS_DIR/lists"
mkdir -p "$lists/.pending"
. "$1/vm/common.sh"
for name in $mosdns_list_names; do
  printf 'current\n' > "$lists/$name.txt"
  printf 'old\n' > "$lists/.pending/$name.txt"
done
: > "$lists/.pending/threat-ips.absent"
if restore_pending_lists "$lists"; then
  printf 'принят снимок с копией и отметкой отсутствия одного списка\n' >&2
  exit 1
fi
for name in $mosdns_list_names; do
  grep -Fxq current "$lists/$name.txt"
done
rm "$lists/.pending/threat-ips.txt"
restore_pending_lists "$lists"
grep -Fxq old "$lists/ru-domains.txt"
[ ! -e "$lists/threat-ips.txt" ]
SH

export DLC_URL="$WORK/dlc.tgz" ADGUARD_URL="$WORK/adguard" EXTRA_ADS_URLS="$WORK/extra-ads" GEOIP_RU_V4_URLS="$WORK/geo4"
export GEOIP_RU_V6_URLS="$WORK/geo6-wrong-family $WORK/geo6"
export MIN_RU_DOMAINS=1 MIN_ADS_DOMAINS=1 MIN_GEOIP_RANGES=1 CURL_OPTS=-fsS
cat "$ROOT/vm/common.sh" "$ROOT/tests/fixtures/mock-trial-mosdns.sh" > "$WORK/common.sh"
cp "$ROOT/vm/flatten-dlc.py" "$ROOT/vm/threat-feeds.py" "$ROOT/vm/mosdns_kit.py" "$ROOT/vm/inco-enterprise-ca.pem" "$WORK/"
export MOSDNS_DIR="$WORK/config with spaces" MOSDNS_UPDATE_CONF=/dev/null MOSDNS_LIB="$WORK/common.sh"
export MOSDNS_BIN="$WORK/bin/mosdns" LOCK_FILE="$WORK/update.lock"

prepare() {
  mkdir -p "$MOSDNS_DIR/conf.d" "$MOSDNS_DIR/lists/.prev"
  cp "$ROOT/config.yaml" "$MOSDNS_DIR/"
  cp "$ROOT/mosdns/conf.d/"*.yaml "$MOSDNS_DIR/conf.d/"
  printf 'domain:old-ru.example\n' > "$MOSDNS_DIR/lists/ru-domains.txt"
  printf '198.51.100.0/24\n' > "$MOSDNS_DIR/lists/geoip-ru.txt"
  printf 'domain:old-ads.example\n' > "$MOSDNS_DIR/lists/.prev/ads-domains.txt"
  printf '0\n' > "$RESTART_STATE"
}

updater() { sh "$ROOT/update-lists.sh" "$@"; }
unchanged() {
  grep -Fxq 'domain:old-ru.example' "$MOSDNS_DIR/lists/ru-domains.txt" &&
    [ ! -e "$MOSDNS_DIR/lists/ads-domains.txt" ] &&
    grep -Fxq '198.51.100.0/24' "$MOSDNS_DIR/lists/geoip-ru.txt"
}

dlc_cache_key() {
  printf '%s' "$DLC_URL" | python3 -c 'import hashlib,sys; sys.stdout.write(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

check_list_thresholds() {
  local MOSDNS_DIR RESTART_STATE BASE_CURL_TRACE setting
  export MOSDNS_DIR="$WORK/thresholds" RESTART_STATE="$WORK/threshold-restarts"
  export BASE_CURL_TRACE="$WORK/threshold-downloads"
  mkdir "$BASE_CURL_TRACE"
  prepare
  for setting in MIN_RU_DOMAINS=-1 MIN_RU_DOMAINS=0 MIN_ADS_DOMAINS=bad \
      MIN_GEOIP_RANGES=99999999999999999999999999; do
    if env "$setting" sh "$ROOT/update-lists.sh" > "$WORK/threshold.log" 2>&1; then
      printf 'Принят некорректный порог %s\n' "$setting" >&2
      exit 1
    fi
    grep -Fq "${setting%%=*}" "$WORK/threshold.log"
    [ ! -e "$BASE_CURL_TRACE/dlc.tgz" ]
    unchanged
    [ "$(cat "$RESTART_STATE")" = 0 ]
  done
  MIN_RU_DOMAINS=0001 MIN_GEOIP_RANGES=02 updater --no-restart
  grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
}
check_list_thresholds

check_ads_filter() {
  local MOSDNS_DIR RESTART_STATE MOSDNS_UPDATE_CONF BASE_CURL_TRACE ads
  local THREAT_DOMAIN_URLS THREAT_IP_URLS THREAT_SYSTEM_CA
  export MOSDNS_DIR="$WORK/ads-switch" RESTART_STATE="$WORK/ads-restarts"
  export MOSDNS_UPDATE_CONF="$WORK/ads.conf" BASE_CURL_TRACE="$WORK/ads-downloads"
  export THREAT_DOMAIN_URLS=https://fixture/filter-domains THREAT_IP_URLS=https://fixture/filter-ips
  export THREAT_SYSTEM_CA="$WORK/filter-ca.pem"
  cp "$ROOT/vm/inco-enterprise-ca.pem" "$THREAT_SYSTEM_CA"
  printf 'unsafe.example\n' > "$WORK/filter-domains"
  printf '93.184.216.34\n' > "$WORK/filter-ips"
  mkdir "$BASE_CURL_TRACE"
  prepare
  ads="$MOSDNS_DIR/lists/ads-domains.txt"
  printf 'domain:old.example\n' > "$ads"
  printf 'ADS_FILTER=invalid\n' > "$MOSDNS_UPDATE_CONF"
  if updater; then exit 1; fi
  printf 'ADS_FILTER=off\n' > "$MOSDNS_UPDATE_CONF"
  if RESTART_SCENARIO=fail updater; then exit 1; fi
  grep -Fxq 'domain:old.example' "$ads"
  ADS_ROOT=missing updater
  grep -Fxq '# ADS_FILTER=off' "$ads"
  [ ! -e "$BASE_CURL_TRACE/adguard" ] && [ ! -e "$BASE_CURL_TRACE/extra-ads" ] || exit 1
  grep -Fxq 'domain:unsafe.example' "$MOSDNS_DIR/lists/threat-domains.txt"
  grep -Fxq '93.184.216.34/32' "$MOSDNS_DIR/lists/threat-ips.txt"
  printf 'ADS_FILTER=on\n' > "$MOSDNS_UPDATE_CONF"
  printf 'changed.example\n' > "$WORK/filter-domains"
  if MIN_ADS_DOMAINS=999 updater; then exit 1; fi
  grep -Fxq '# ADS_FILTER=off' "$ads"
  grep -Fxq 'domain:changed.example' "$MOSDNS_DIR/lists/threat-domains.txt"
  updater
  grep -Fxq 'domain:tracker.example' "$ads"
  grep -Fxq 'domain:extra-ad.example' "$ads"
}
check_ads_filter

check_security_profile() {
  local MOSDNS_DIR RESTART_STATE MOSDNS_UPDATE_CONF BASE_CURL_TRACE ADS_ROOT THREAT_SYSTEM_CA THREAT_INCO_CA
  export MOSDNS_DIR="$WORK/security-profile" RESTART_STATE="$WORK/security-restarts"
  export MOSDNS_UPDATE_CONF="$ROOT/mosdns/update-lists.security-only.conf"
  export BASE_CURL_TRACE="$WORK/security-downloads" ADS_ROOT=missing
  export THREAT_SYSTEM_CA="$WORK/profile-ca.pem" THREAT_INCO_CA="$WORK/absent.pem"
  cp "$ROOT/vm/inco-enterprise-ca.pem" "$THREAT_SYSTEM_CA"
  mkdir "$BASE_CURL_TRACE"
  prepare
  updater
  grep -Fxq '# ADS_FILTER=off' "$MOSDNS_DIR/lists/ads-domains.txt"
  [ ! -e "$BASE_CURL_TRACE/adguard" ] && [ ! -e "$BASE_CURL_TRACE/extra-ads" ] || exit 1
  grep -Fxq '1 1' "$MOSDNS_DIR/lists/.threat-enabled"
  grep -Fxq 'domain:unsafe.example' "$MOSDNS_DIR/lists/threat-domains.txt"
  grep -Fxq '93.184.216.0/24' "$MOSDNS_DIR/lists/threat-ips.txt"
  grep -Fxq '2606:4700::/32' "$MOSDNS_DIR/lists/threat-ips.txt"
  [ "$(wc -l < "$MOSDNS_DIR/lists/threat-ips.txt")" -eq 2 ]
}
check_security_profile

check_unexpected_304() {
  local MOSDNS_DIR="$WORK/unexpected-304" RESTART_STATE="$WORK/unexpected-304-restarts"
  local cache="$WORK/unexpected-304/lists/.etag-cache" key
  export MOSDNS_DIR RESTART_STATE
  prepare
  mkdir "$cache"
  key=$(dlc_cache_key)
  cp "$DLC_URL" "$cache/$key.body"
  if USE_ETAG=no DLC_HTTP_CODE=206 updater > "$WORK/partial.log" 2>&1; then
    printf 'Принят частичный ответ HTTP 206 с корректным архивом.\n' >&2
    exit 1
  fi
  grep -Fq 'не получен полный ответ HTTP 200' "$WORK/partial.log"
  unchanged
  if USE_ETAG=yes DLC_FORCE_304='"v1"' updater > "$WORK/no-tag.log" 2>&1; then
    printf 'Принят HTTP 304 без условного запроса.\n' >&2
    exit 1
  fi
  grep -Fq 'неподтверждённый ответ HTTP 304' "$WORK/no-tag.log"
  unchanged
  printf '"v1"\n' > "$cache/$key.etag"
  # Старый формат без суммы не подтверждает локальную копию.
  if USE_ETAG=yes DLC_FORCE_304='"v1"' updater > "$WORK/legacy-tag.log" 2>&1; then exit 1; fi
  grep -Fq 'неподтверждённый ответ HTTP 304' "$WORK/legacy-tag.log"
  unchanged
  cp "$cache/$key.etag" "$cache/$key.etag-v2"
  { printf '"v1"\n'; cat "$DLC_URL"; } | sha256sum | cut -c1-64 >> "$cache/$key.etag-v2"
  printf 'wrong' > "$cache/$key.body"
  if USE_ETAG=yes DLC_FORCE_304='"v1"' updater > "$WORK/corrupt-tag.log" 2>&1; then exit 1; fi
  grep -Fq 'неподтверждённый ответ HTTP 304' "$WORK/corrupt-tag.log"
  unchanged
  cp "$DLC_URL" "$cache/$key.body"
  if USE_ETAG=yes DLC_CHANGE_CACHE="$cache/$key.body" DLC_FORCE_304='"v1"' updater > "$WORK/changed-tag.log" 2>&1; then exit 1; fi
  grep -Fq 'не совпала контрольная сумма ETag-кеша' "$WORK/changed-tag.log"
  unchanged
  cp "$DLC_URL" "$cache/$key.body"
  if USE_ETAG=yes DLC_FORCE_304='"v2"' updater > "$WORK/different-tag.log" 2>&1; then
    printf 'Принят HTTP 304 с чужой меткой.\n' >&2
    exit 1
  fi
  grep -Fq 'неподтверждённый ответ HTTP 304' "$WORK/different-tag.log"
  unchanged
  [ ! -e "$MOSDNS_DIR/lists/.last-update" ]
  USE_ETAG=yes DLC_FORCE_304='W/"v1"' updater
  grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
}
check_unexpected_304

check_etag_publication() {
  local MOSDNS_DIR="$WORK/etag-config" RESTART_STATE="$WORK/etag-restarts"
  local cache="$WORK/etag-config/lists/.etag-cache" stage="$WORK/etag-config/lists/.prev.pending/metadata/etag-cache"
  local key scenario
  export MOSDNS_DIR RESTART_STATE
  prepare
  mkdir -p "$cache"
  key=$(dlc_cache_key)
  for scenario in body etag-v2 interrupted complete; do
    mkdir -p "$stage"
    printf 'old\n' > "$cache/$key.body"
    printf '"old"\n' > "$cache/$key.etag"
    printf '"old"\n' > "$cache/$key.etag-v2"
    printf '"new"\n' > "$stage/$key.etag-v2"
    if [ "$scenario" != interrupted ]; then printf 'new\n' > "$stage/$key.body"; fi
    if FAIL_ETAG_PATH="$cache/$key.$scenario" BASE_FAIL_DLC=1 updater; then exit 1; fi
    [ ! -e "$MOSDNS_DIR/lists/.prev.pending" ]
    [ ! -e "$cache/$key.etag" ]
    if [ "$scenario" = complete ]; then
      grep -Fxq '"new"' "$cache/$key.etag-v2"
      grep -Fxq new "$cache/$key.body"
    elif [ -f "$cache/$key.etag-v2" ]; then
      grep -Fxq '"old"' "$cache/$key.etag-v2"
      grep -Fxq old "$cache/$key.body"
    fi
    unchanged
  done
}
check_etag_publication

check_short_dlc_mirror() {
  local MOSDNS_DIR="$WORK/short-dlc-config" RESTART_STATE="$WORK/short-dlc-restarts" limit key
  export MOSDNS_DIR RESTART_STATE
  prepare
  mkdir -p "$WORK/full/fixture/data"
  printf 'ru.example\nother.example\n' > "$WORK/full/fixture/data/category-ru"
  printf 'full-ads.example\n' > "$WORK/full/fixture/data/category-ads-all"
  tar -czf "$WORK/full.tgz" -C "$WORK/full" fixture
  limit=$(cat "$WORK/full.tgz" "$ADGUARD_URL" "$EXTRA_ADS_URLS" "$WORK/geo4" "$WORK/geo6" | wc -c | tr -d ' ')
  DLC_URLS="$DLC_URL $WORK/full.tgz" MIN_RU_DOMAINS=2 USE_ETAG=yes BASE_MAX_BYTES=$limit updater
  grep -Fxq 'domain:other.example' "$MOSDNS_DIR/lists/ru-domains.txt"
  grep -Fxq 'domain:full-ads.example' "$MOSDNS_DIR/lists/ads-domains.txt"
  [ "$(cat "$RESTART_STATE")" = 1 ]
  key=$(dlc_cache_key)
  [ ! -e "$MOSDNS_DIR/lists/.etag-cache/$key.etag" ]
  [ ! -e "$MOSDNS_DIR/lists/.etag-cache/$key.etag-v2" ]
}
check_short_dlc_mirror

# Все источники по отдельности укладываются в бюджет, но вместе превышают
# его. Подставной curl записывает ответ, не применяя --max-filesize.
check_base_budget() {
  local MOSDNS_DIR="$WORK/base-budget-config" BASE_CURL_TRACE="$WORK/base-trace"
  local dlc_bytes adguard_bytes extra_bytes second_bytes limit geo4_bytes geo6_bytes exact
  export MOSDNS_DIR BASE_CURL_TRACE
  prepare
  mkdir "$BASE_CURL_TRACE"
  printf 'second-ad.example\n' > "$WORK/second-extra-ads"
  dlc_bytes=$(wc -c < "$DLC_URL")
  adguard_bytes=$(wc -c < "$ADGUARD_URL")
  extra_bytes=$(wc -c < "$EXTRA_ADS_URLS")
  second_bytes=$(wc -c < "$WORK/second-extra-ads")
  limit=$((dlc_bytes + adguard_bytes + extra_bytes + second_bytes - 1))
  if BASE_MAX_BYTES=$limit EXTRA_ADS_URLS="$EXTRA_ADS_URLS $WORK/second-extra-ads" \
    CURL_OPTS='-fsS --max-filesize 9999' updater > "$WORK/base-limit.log" 2>&1; then
    printf 'Превышение суммарного лимита базовых списков не остановило обновление.\n' >&2
    exit 1
  fi
  grep -Fxq "$limit" "$BASE_CURL_TRACE/dlc.tgz"
  grep -Fxq "$((limit - dlc_bytes))" "$BASE_CURL_TRACE/adguard"
  grep -Fxq "$((second_bytes - 1))" "$BASE_CURL_TRACE/second-extra-ads"
  [ ! -e "$BASE_CURL_TRACE/geo4" ]
  unchanged
  [ "$(cat "$RESTART_STATE")" = 0 ]
  [ ! -e "$MOSDNS_DIR/lists/.last-update" ]

  geo4_bytes=$(wc -c < "$WORK/geo4")
  geo6_bytes=$(wc -c < "$WORK/geo6")
  exact=$((dlc_bytes + adguard_bytes + extra_bytes + geo4_bytes + geo6_bytes))
  BASE_MAX_BYTES="0$exact" updater
  grep -Fxq "$geo6_bytes" "$BASE_CURL_TRACE/geo6-wrong-family"
  grep -Fxq "$geo6_bytes" "$BASE_CURL_TRACE/geo6"
  grep -Fxq '2001:db8::/32' "$MOSDNS_DIR/lists/geoip-ru.txt"
  [ "$(cat "$RESTART_STATE")" = 1 ]
}
check_base_budget

check_private_base_failure() { # SETTING VALUE SOURCE
  if env "$1=$2" sh "$ROOT/update-lists.sh" > "$WORK/base-private.log" 2>&1; then
    printf 'Отказ источника %s не остановил обновление.\n' "$1" >&2
    exit 1
  fi
  if grep -Eq 'mirror-fixture\.invalid|base-fixture-private-value' "$WORK/base-private.log"; then
    printf 'Диагностика источника %s раскрыла адрес загрузки.\n' "$1" >&2
    exit 1
  fi
  grep -Fq "ошибка загрузки $3 (curl 22," "$WORK/base-private.log"
  unchanged
  [ "$(cat "$RESTART_STATE")" = 0 ]
  [ ! -e "$MOSDNS_DIR/lists/.last-update" ]
}

check_private_base_logs() {
  local MOSDNS_DIR="$WORK/base-private-config"
  local url='https://mirror-fixture.invalid/private?key=base-fixture-private-value'
  local invalid_geo='https://mirror-fixture.invalid/invalid-geo6?key=base-fixture-private-value'
  export MOSDNS_DIR
  prepare
  check_private_base_failure DLC_URL "$url" domain-list-community
  check_private_base_failure ADGUARD_URL "$url" 'AdGuard DNS filter'
  check_private_base_failure EXTRA_ADS_URLS "$EXTRA_ADS_URLS $url" 'дополнительного списка №2'
  check_private_base_failure GEOIP_RU_V4_URLS "$url" 'GeoIP IPv4, зеркало №1'
  check_private_base_failure GEOIP_RU_V6_URLS "$url" 'GeoIP IPv6, зеркало №1'

  GEOIP_RU_V6_URLS="$url $invalid_geo $WORK/geo6" updater > "$WORK/base-private-fallback.log" 2>&1
  if grep -Eq 'mirror-fixture\.invalid|base-fixture-private-value' "$WORK/base-private-fallback.log"; then
    printf 'Диагностика перехода на другое зеркало GeoIP раскрыла адрес загрузки.\n' >&2
    exit 1
  fi
  grep -Fq 'ошибка загрузки GeoIP IPv6, зеркало №1 (curl 22,' "$WORK/base-private-fallback.log"
  grep -Fq 'GeoIP IPv6, зеркало №2 вернуло некорректный список' "$WORK/base-private-fallback.log"
  grep -Fxq '2001:db8::/32' "$MOSDNS_DIR/lists/geoip-ru.txt"
  [ "$(cat "$RESTART_STATE")" = 1 ]
}
check_private_base_logs

if [ ! -e "$WORK/bin/flock" ]; then
  export CHECK_STARTUP_LOCK=1
  prepare
  (
    exec 8>>"$LOCK_FILE"
    flock -n 8
    if updater; then exit 1; fi
  )
  unchanged
fi

prepare
if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
unchanged
[ "$(cat "$RESTART_STATE")" = 0 ]

prepare
if PUBLISH_SCENARIO=fail updater; then exit 1; fi
unchanged
[ "$(cat "$RESTART_STATE")" = 0 ]

# SIGKILL оставляет смесь старых и новых файлов. Следующий запуск восстанавливает
# набор до обращения к источникам, даже если их загрузка снова не удалась.
interrupt_update() {
  PUBLISH_SCENARIO=${1:-interrupt} sh "$ROOT/update-lists.sh" > "$WORK/interrupted.log" 2>&1 &
  interrupted=$!
  printf '%s\n' "$interrupted" > "$WORK/interrupted-updater"
  if wait "$interrupted"; then exit 1; fi
  grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
  grep -Fxq 'domain:ad.example' "$MOSDNS_DIR/lists/ads-domains.txt"
}
prepare
interrupt_update
[ "$(cat "$RESTART_STATE")" = 0 ]
abandoned=("$MOSDNS_DIR/lists/".update.*)
[ "${#abandoned[@]}" = 1 ]
[ -d "${abandoned[0]}" ]
mkdir -p "$MOSDNS_DIR/lists/.update.legacy/confirmed-previous" "$MOSDNS_DIR/lists/.update.operator-copy"
printf 'legacy snapshot\n' > "$MOSDNS_DIR/lists/.update.legacy/confirmed-previous/retained.txt"
printf 'operator backup\n' > "$MOSDNS_DIR/lists/.update.operator-copy/retained.txt"
scope_target="$WORK/keep-outside-lists"
mkdir "$scope_target"
printf 'outside lists\n' > "$scope_target/retained.txt"
scope_link="$MOSDNS_DIR/lists/.update.BKlink"
if ln -s "$scope_target" "$scope_link" 2>/dev/null && [ -L "$scope_link" ]; then
  scope_link_created=1
else
  scope_link_created=0
fi
if [ ! -e "$WORK/bin/flock" ]; then
  (
    exec 8>>"$MOSDNS_DIR/lists/.publish.flock"
    flock -n 8
    if updater 8>&-; then exit 1; fi
    [ -d "${abandoned[0]}" ]
  )
fi
if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
if ! unchanged; then
  printf 'После SIGKILL и ошибки загрузки остались частично опубликованные списки.\n' >&2
  exit 1
fi
[ ! -e "${abandoned[0]}" ] || { printf 'После восстановления остался брошенный каталог загрузки.\n' >&2; exit 1; }
grep -Fxq 'legacy snapshot' "$MOSDNS_DIR/lists/.update.legacy/confirmed-previous/retained.txt"
grep -Fxq 'operator backup' "$MOSDNS_DIR/lists/.update.operator-copy/retained.txt"
grep -Fxq 'outside lists' "$scope_target/retained.txt"
if [ "$scope_link_created" = 1 ]; then [ -L "$scope_link" ]; fi
grep -Fxq 'domain:old-ads.example' "$MOSDNS_DIR/lists/.prev/ads-domains.txt"
[ "$(cat "$RESTART_STATE")" = 1 ]
[ ! -e "$MOSDNS_DIR/lists/.pending" ]

prepare
interrupt_update restart
[ "$(cat "$RESTART_STATE")" = 1 ]
if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater --no-restart > "$WORK/no-restart.log" 2>&1; then exit 1; fi
if [ ! -f "$MOSDNS_DIR/lists/.pending/ru-domains.txt" ]; then
  printf 'Откат с --no-restart удалил снимок списков.\n' >&2
  exit 1
fi
grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
grep -Fq 'повторите команду без --no-restart' "$WORK/no-restart.log"
[ "$(cat "$RESTART_STATE")" = 1 ]
if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
unchanged
[ "$(cat "$RESTART_STATE")" = 2 ]
[ ! -e "$MOSDNS_DIR/lists/.pending" ]

prepare
interrupt_update
if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater --no-restart; then exit 1; fi
unchanged
[ "$(cat "$RESTART_STATE")" = 0 ]
[ ! -e "$MOSDNS_DIR/lists/.pending" ]

# Служба уже подтвердила новый набор, но запись .prev прервана после первого файла.
check_interrupted_previous() {
  local MOSDNS_DIR="$WORK/confirmed-prev-config" RESTART_STATE="$WORK/confirmed-prev-restarts"
  local CHECK_TRIAL_PUBLICATION_LOCK=0
  export MOSDNS_DIR RESTART_STATE CHECK_TRIAL_PUBLICATION_LOCK
  if [ ! -e "$WORK/bin/flock" ] && [ -d /proc/self/fd ]; then CHECK_TRIAL_PUBLICATION_LOCK=1; fi
  prepare
  interrupt_update confirm-interrupt
  [ "$(cat "$RESTART_STATE")" = 1 ]
  grep -Fxq 'domain:old-ru.example' "$MOSDNS_DIR/lists/.prev/ru-domains.txt"
  if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
  grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
  grep -Fxq 'domain:old-ru.example' "$MOSDNS_DIR/lists/.prev/ru-domains.txt"
  grep -Fxq '198.51.100.0/24' "$MOSDNS_DIR/lists/.prev/geoip-ru.txt" \
    || { printf 'После прерывания не завершена запись прежнего списка GeoIP.\n' >&2; exit 1; }
  [ ! -e "$MOSDNS_DIR/lists/.prev/ads-domains.txt" ]
  [ ! -e "$MOSDNS_DIR/lists/.pending" ]
  [ ! -e "$MOSDNS_DIR/lists/.prev.pending" ]
  [ "$(cat "$RESTART_STATE")" = 1 ]
  if compgen -G "$MOSDNS_DIR/lists/.update.*" >/dev/null; then exit 1; fi

  MOSDNS_DIR="$WORK/previous-write-failure"
  prepare
  rm -- "$MOSDNS_DIR/lists/.prev/ads-domains.txt"
  mkdir "$MOSDNS_DIR/lists/.prev/ads-domains.txt"
  if updater; then exit 1; fi
  [ -f "$MOSDNS_DIR/lists/.prev.pending/ads-domains.absent" ]
  grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
  rmdir "$MOSDNS_DIR/lists/.prev/ads-domains.txt"
  if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
  grep -Fxq '198.51.100.0/24' "$MOSDNS_DIR/lists/.prev/geoip-ru.txt"
  [ ! -e "$MOSDNS_DIR/lists/.prev.pending" ]
  [ "$(cat "$RESTART_STATE")" = 1 ]
}
check_interrupted_previous

# OpenRC и Docker используют этот путь до запуска mosdns. Повторный запуск
# восстанавливает исходный набор, даже если первая попытка отката прервалась.
start_recovery() {
  # shellcheck disable=SC2016  # MOSDNS_LIB читается в дочерней оболочке.
  sh -c '. "$MOSDNS_LIB"; recover_lists_before_start'
}
prepare
interrupt_update
if [ ! -e "$WORK/bin/flock" ]; then
  (
    exec 8>>"$MOSDNS_DIR/lists/.publish.flock"
    flock -n 8
    if start_recovery 8>&-; then exit 1; fi
  )
fi
if PUBLISH_SCENARIO=restore-fail start_recovery; then exit 1; fi
[ -d "$MOSDNS_DIR/lists/.pending" ]
start_recovery
unchanged
[ ! -e "$MOSDNS_DIR/lists/.pending" ]
[ "$(cat "$RESTART_STATE")" = 0 ]

prepare
if RESTART_SCENARIO=fail updater; then exit 1; fi
unchanged
[ "$(cat "$RESTART_STATE")" = 2 ]

for scenario in servfail tcp-fail; do
  prepare
  if DNS_SCENARIO=$scenario updater; then exit 1; fi
  unchanged
  [ "$(cat "$RESTART_STATE")" = 2 ]
  [ ! -e "$MOSDNS_DIR/lists/.last-update" ]
done

prepare
if MIN_RU_DOMAINS=10 updater; then exit 1; fi
unchanged
grep -Fxq 'domain:old-ads.example' "$MOSDNS_DIR/lists/.prev/ads-domains.txt"
[ "$(cat "$RESTART_STATE")" = 0 ]

prepare
updater
grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
grep -Fxq 'domain:tracker.example' "$MOSDNS_DIR/lists/ads-domains.txt"
grep -Fxq 'domain:ad.example' "$MOSDNS_DIR/lists/ads-domains.txt"
grep -Fxq 'domain:adhost.example' "$MOSDNS_DIR/lists/ads-domains.txt"
grep -Fxq 'domain:extra-ad.example' "$MOSDNS_DIR/lists/ads-domains.txt"
if grep -Eq '^domain:(allowed\.example|localhost|com|1\.2\.3\.4)$' "$MOSDNS_DIR/lists/ads-domains.txt"; then
  exit 1
fi
grep -Fxq '2001:db8::/32' "$MOSDNS_DIR/lists/geoip-ru.txt"
grep -Fxq 'domain:old-ru.example' "$MOSDNS_DIR/lists/.prev/ru-domains.txt"
[ ! -e "$MOSDNS_DIR/lists/.prev/ads-domains.txt" ]
[ "$(cat "$RESTART_STATE")" = 1 ]

# Давний mtime активных файлов не должен выглядеть как сбой загрузки после
# успешного получения того же содержимого. При реальном сбое возраст сохраняется.
old_check=1700000000
touch -d "@$old_check" "$MOSDNS_DIR/lists/"{ru-domains,ads-domains,geoip-ru}.txt
if [ -f "$MOSDNS_DIR/lists/.last-update" ]; then
  touch -d "@$old_check" "$MOSDNS_DIR/lists/.last-update"
fi
monitor_lists() {
  MOSDNS_NOW=$1 sh "$ROOT/zabbix/libexec/mosdns-metrics.sh" lists
}
if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
python3 - "$(monitor_lists "$((old_check + 180000))")" <<'PY'
import json, sys
lists = json.loads(sys.argv[1])["lists"]
for name in ("ru_domains", "ads_domains", "geoip_ru"):
    assert lists[name]["age_sec"] == 180000, lists[name]
PY
updater
[ "$(cat "$RESTART_STATE")" = 1 ]
[ "$(stat -c %Y "$MOSDNS_DIR/lists/ru-domains.txt")" = "$old_check" ]
python3 - "$(monitor_lists "$(date +%s)")" <<'PY'
import json, sys
lists = json.loads(sys.argv[1])["lists"]
for name in ("ru_domains", "ads_domains", "geoip_ru"):
    assert 0 <= lists[name]["age_sec"] <= 60, lists[name]
PY

updater --force
[ "$(cat "$RESTART_STATE")" = 2 ]
[ "$(stat -c %Y "$MOSDNS_DIR/lists/.last-update")" -gt "$old_check" ]

# --- Фиды безопасности (Threat Intelligence): доменный и IP-слои ----------------
printf 'malware.example\n||phish.example^\n0.0.0.0 badhost.example\n' > "$WORK/ti-domains.txt"
printf 'other.example\n' > "$WORK/ti-extra-domains.txt"
printf '10.10.10.50\n192.0.2.99\n93.184.216.34\n' > "$WORK/ti-ips.txt"
printf 'secret-feed-token\n' > "$WORK/ti.token"
chmod 0600 "$WORK/ti.token"
cp "$ROOT/vm/inco-enterprise-ca.pem" "$WORK/sys-ca.pem"
: > "$TI_CURL_LOG"

domain_urls='https://fixture/ti-domains.txt https://fixture/ti-extra-domains.txt'
ip_urls='https://fixture/ti-ips.txt'

# Признаки описывают настройки запуска, даже если обязательный список недоступен.
check_threat_settings() {
  local MOSDNS_DIR="$WORK/threat-settings-config" RESTART_STATE="$WORK/threat-settings-restarts"
  local GEOIP_RU_V6_URLS="$WORK/geo6-empty" MOSDNS_UPDATE_CONF="$MOSDNS_DIR/update-lists.conf"
  export MOSDNS_DIR RESTART_STATE GEOIP_RU_V6_URLS MOSDNS_UPDATE_CONF
  prepare
  cat > "$MOSDNS_UPDATE_CONF" <<'CONF'
THREAT_DOMAIN_URLS=${FIXTURE_DOMAIN_URLS:-}
THREAT_IP_URLS=${FIXTURE_IP_URLS:-}
CONF
  chmod 0600 "$MOSDNS_UPDATE_CONF"
  if FIXTURE_DOMAIN_URLS="$domain_urls" FIXTURE_IP_URLS=$' \t' updater; then exit 1; fi
  grep -Fxq '1 0' "$MOSDNS_DIR/lists/.threat-enabled"
  if FIXTURE_DOMAIN_URLS='' FIXTURE_IP_URLS="$ip_urls" updater; then exit 1; fi
  grep -Fxq '0 1' "$MOSDNS_DIR/lists/.threat-enabled"
  [ "$(cat "$RESTART_STATE")" = 0 ]
  [ ! -e "$MOSDNS_DIR/lists/.last-update" ]
  unchanged
}
check_threat_settings

threat_updater() {
  THREAT_DOMAIN_URLS="$1" \
  THREAT_IP_URLS="${2:-}" \
  THREAT_TOKEN_FILE="$WORK/ti.token" \
  THREAT_HELPER="$ROOT/vm/threat-feeds.py" \
  THREAT_INCO_CA="$ROOT/vm/inco-enterprise-ca.pem" \
  THREAT_SYSTEM_CA="$WORK/sys-ca.pem" \
    updater
}

# Сбой после фиксации набора не должен терять ни свежесть, ни проверенный TI-фид.
check_interrupted_metadata() (
  export MOSDNS_DIR="$WORK/confirmed-metadata-config" RESTART_STATE="$WORK/confirmed-metadata-restarts"
  export THREAT_DOMAIN_URLS="$domain_urls" THREAT_IP_URLS="$ip_urls"
  export THREAT_HELPER="$ROOT/vm/threat-feeds.py" THREAT_SYSTEM_CA="$WORK/sys-ca.pem"
  prepare
  lists="$MOSDNS_DIR/lists"
  confirmed_at=$((old_check + 37))
  cache_mtime=$(($(date +%s) - 60))
  for commit in changed unchanged; do
    touch -d "@$old_check" "$lists/.last-update"
    if [ "$commit" = unchanged ]; then
      touch -d "@$old_check" "$lists/.threat-cache/"*.txt
    fi
    interrupt_update metadata-interrupt
    [ "$(cat "$RESTART_STATE")" = 1 ]
    [ ! -e "$lists/.pending" ] && [ -d "$lists/.prev.pending" ]
    [ "$(stat -c %Y "$lists/.last-update")" = "$old_check" ]
    grep -Fxq 'domain:malware.example' "$lists/threat-domains.txt"
    # Имитируем задержку перезапуска без ожидания в реальном времени.
    touch -d "@$confirmed_at" "$lists/.prev.pending/metadata/.last-update"
    touch -d "@$cache_mtime" "$lists/.prev.pending/metadata/threat-cache/"*.txt
    touch -d "@$cache_mtime" "$lists/.prev.pending/metadata/threat-cache/".last-update.threat-*

    # Обязательный источник недоступен. Уже подтверждённый набор всё равно
    # должен вернуть служебные файлы до новой попытки скачивания.
    if GEOIP_RU_V6_URLS="$WORK/geo6-empty" updater; then exit 1; fi
    if [ "$(stat -c %Y "$lists/.last-update")" != "$confirmed_at" ]; then
      printf 'Не восстановлено время подтверждённого обновления (%s).\n' "$commit" >&2
      exit 1
    fi
    grep -Fxq 'domain:malware.example' "$lists/.threat-cache/threat-domains.txt"
    grep -Fxq '93.184.216.34/32' "$lists/.threat-cache/threat-ips.txt"
    [ "$(stat -c %Y "$lists/.threat-cache/threat-domains.txt")" = "$cache_mtime" ]
    [ "$(stat -c %Y "$lists/.threat-cache/threat-ips.txt")" = "$cache_mtime" ]
    [ "$(stat -c %Y "$lists/.last-update.threat-domains")" = "$cache_mtime" ]
    [ "$(stat -c %Y "$lists/.last-update.threat-ips")" = "$cache_mtime" ]
    grep -Fxq 'domain:old-ru.example' "$lists/.prev/ru-domains.txt"
    [ ! -e "$lists/.prev.pending" ]
    TI_CURL_FAIL=1 updater
    grep -Fxq 'domain:malware.example' "$lists/threat-domains.txt"
    grep -Fxq '93.184.216.34/32' "$lists/threat-ips.txt"
    [ "$(cat "$RESTART_STATE")" = 1 ]
    [ "$(stat -c %Y "$lists/.last-update.threat-domains")" = "$cache_mtime" ]
    [ "$(stat -c %Y "$lists/.last-update.threat-ips")" = "$cache_mtime" ]
  done
)
check_interrupted_metadata

# Повторное использование снимка учитывает текущую политику, даже когда
# обновить исходные данные нельзя.
check_stale_policy() {
  local MOSDNS_DIR="$WORK/stale-policy-config"
  local RESTART_STATE="$WORK/stale-policy-restarts" TI_CURL_LOG="$WORK/stale-policy-curl.log"
  local mixed_ips='https://fixture/ti-mixed-ips.txt'
  local cache_file cache_mtime
  export MOSDNS_DIR RESTART_STATE TI_CURL_LOG
  prepare
  printf '10.0.0.0/7\n192.0.2.99\n' > "$WORK/ti-mixed-ips.txt"
  THREAT_IP_DROP_PRIVATE=no threat_updater "$domain_urls" "$mixed_ips"
  grep -Fxq '10.0.0.0/7' "$MOSDNS_DIR/lists/threat-ips.txt"
  cache_file="$MOSDNS_DIR/lists/.threat-cache/threat-ips.txt"
  cache_mtime=$(stat -c %Y "$cache_file")

  # Валидное тело редиректа с авторизацией не должно заменить проверенный кеш.
  printf '8.8.8.8\n' > "$WORK/ti-mixed-ips.txt"
  TI_HTTP_CODE=302 threat_updater "$domain_urls" "$mixed_ips"
  grep -Fxq '11.0.0.0/8' "$MOSDNS_DIR/lists/threat-ips.txt"
  [ "$(stat -c %Y "$cache_file")" = "$cache_mtime" ]

  TI_CURL_FAIL=1 threat_updater "$domain_urls" "$mixed_ips"
  if grep -Eq '^(10\.0\.0\.0|192\.0\.2\.99)' "$MOSDNS_DIR/lists/threat-ips.txt"; then
    printf 'Резервная копия вернула частные диапазоны после смены политики.\n' >&2
    exit 1
  fi
  grep -Fxq '11.0.0.0/8' "$MOSDNS_DIR/lists/threat-ips.txt"
  grep -Fxq 'domain:malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"

  THREAT_MAX_ENTRIES=1 TI_CURL_FAIL=1 threat_updater "$domain_urls" "$mixed_ips"
  if grep -q '^domain:' "$MOSDNS_DIR/lists/threat-domains.txt"; then exit 1; fi
  grep -Fxq '11.0.0.0/8' "$MOSDNS_DIR/lists/threat-ips.txt"

  THREAT_MAX_BYTES=1 TI_SKIP_CURL_LOG=1 TI_CURL_FAIL=1 threat_updater "$domain_urls" "$mixed_ips"
  if grep -Eq '^[0-9]' "$MOSDNS_DIR/lists/threat-ips.txt"; then exit 1; fi
  [ "$(stat -c %Y "$cache_file")" = "$cache_mtime" ]
  grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
}
check_stale_policy

threat_updater "$domain_urls" "$ip_urls"

grep -Fxq 'domain:malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"
grep -Fxq 'domain:phish.example' "$MOSDNS_DIR/lists/threat-domains.txt"
grep -Fxq 'domain:badhost.example' "$MOSDNS_DIR/lists/threat-domains.txt"
grep -Fxq 'domain:other.example' "$MOSDNS_DIR/lists/threat-domains.txt"
grep -Fxq '93.184.216.34/32' "$MOSDNS_DIR/lists/threat-ips.txt"
if grep -Eq '^(10\.10\.10\.50|192\.0\.2\.99)' "$MOSDNS_DIR/lists/threat-ips.txt"; then
  exit 1
fi
grep -Fq 'cacert=1 auth=1 redirs=0' "$TI_CURL_LOG"
[ "$(cat "$RESTART_STATE")" = 3 ]

# Прежняя схема кэша остаётся читаемой. Новая загрузка тех же правил обновляет возраст без рестарта.
cache="$MOSDNS_DIR/lists/.threat-cache"
cache_hash=$(printf '%s' "$domain_urls" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
{
  printf '# mosdns-ti-cache-v1 %s\n' "$cache_hash"
  cat "$MOSDNS_DIR/lists/threat-domains.txt"
} > "$cache/threat-domains.txt"
marker="$MOSDNS_DIR/lists/.last-update.threat-domains"
rm -f -- "$marker"
legacy_mtime=$(($(date +%s) - 180000))
touch -d "@$legacy_mtime" "$cache/threat-domains.txt"
TI_CURL_FAIL=1 threat_updater "$domain_urls" "$ip_urls"
grep -Fxq 'domain:malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"
[ "$(stat -c %Y "$marker")" = "$legacy_mtime" ]
cp "$MOSDNS_DIR/lists/threat-domains.txt" "$cache/threat-domains.txt"
printf '%s\n' "$domain_urls" > "$cache/threat-domains.urls"
TI_CURL_FAIL=1 threat_updater "$domain_urls" "$ip_urls"
grep -Fxq 'domain:malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"
touch -t 200001010000 "$cache/threat-domains.txt"
threat_updater "$domain_urls" "$ip_urls"
grep -Eq '^# mosdns-ti-cache-v3 [0-9a-f]{64} [0-9]+ [0-9]+ [0-9a-f]{64}$' "$cache/threat-domains.txt"
[ ! -e "$cache/threat-domains.urls" ]
[ "$(cat "$RESTART_STATE")" = 3 ]
[ "$(stat -c %Y "$marker")" = "$(stat -c %Y "$cache/threat-domains.txt")" ]
[ "$(stat -c %Y "$marker")" -gt "$legacy_mtime" ]

# Непрошедший проверку набор не становится запасным при следующем сбое источника.
printf 'unconfirmed.example\n' > "$WORK/ti-domains.txt"
printf '0\n' > "$RESTART_STATE"
touch -d "@$old_check" "$MOSDNS_DIR/lists/.last-update"
if RESTART_SCENARIO=fail threat_updater "$domain_urls" "$ip_urls"; then
  printf 'Не замечен сбой перезапуска с новыми TI-списками.\n' >&2
  exit 1
fi
grep -Fxq 'domain:malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"
[ "$(cat "$RESTART_STATE")" = 2 ]
[ "$(stat -c %Y "$MOSDNS_DIR/lists/.last-update")" = "$old_check" ]

# Сбой TI-источника не ломает базовые списки и использует сохранённую копию
TI_CURL_FAIL=1 threat_updater "$domain_urls" "$ip_urls"
if ! grep -Fxq 'domain:malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"; then
  printf 'Запасная копия TI-фида содержит набор, отклонённый предыдущим обновлением.\n' >&2
  exit 1
fi
grep -Fxq '93.184.216.34/32' "$MOSDNS_DIR/lists/threat-ips.txt"
[ "$(cat "$RESTART_STATE")" = 2 ]
[ "$(stat -c %Y "$MOSDNS_DIR/lists/.last-update")" -gt "$old_check" ]

# Ошибка конфигурации (http:// вместо https://) не поднимает кэш и не ломает базовые списки
threat_updater 'http://fixture/ti-domains.txt'
if grep -Fq 'malware.example' "$MOSDNS_DIR/lists/threat-domains.txt"; then
  exit 1
fi
grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"
[ ! -e "$marker" ]
[ ! -e "$MOSDNS_DIR/lists/.last-update.threat-ips" ]

TI_CURL_FAIL=1 threat_updater 'https://fixture/ti-domains.txt?key=fixture-private-value' > "$WORK/private-feed.log" 2>&1
grep -Fq 'не удалось скачать TI-фид threat-domains, источник №1 (curl 22)' "$WORK/private-feed.log"
if grep -Fq 'fixture-private-value' "$WORK/private-feed.log"; then
  printf 'Диагностика загрузки раскрыла параметры URL TI-фида.\n' >&2
  exit 1
fi

# Три корректных источника по отдельности укладываются в лимит, но второй
# превышает оставшийся бюджет. Запрос к третьему уже не выполняется.
printf 'first-bound.example\n' > "$WORK/ti-bound-first.txt"
printf 'second-bound.example\n' > "$WORK/ti-bound-second.txt"
printf 'third-bound.example\n' > "$WORK/ti-bound-third.txt"
: > "$WORK/ti-bound-empty.txt"
bound_urls='https://fixture/ti-bound-first.txt https://fixture/ti-bound-second.txt'
first_bytes=$(wc -c < "$WORK/ti-bound-first.txt")
second_bytes=$(wc -c < "$WORK/ti-bound-second.txt")
limit=$((first_bytes + second_bytes - 1))
mkdir "$WORK/ti-limit-trace"
THREAT_MAX_BYTES="0$limit" THREAT_CURL_OPTS='-fsS' TI_ENFORCE_CURL_LIMIT=1 TI_LIMIT_TRACE="$WORK/ti-limit-trace" \
  threat_updater "$bound_urls https://fixture/ti-bound-third.txt" > "$WORK/ti-limit.log" 2>&1
grep -Fxq "$limit" "$WORK/ti-limit-trace/ti-bound-first.txt"
grep -Fxq "$((second_bytes - 1))" "$WORK/ti-limit-trace/ti-bound-second.txt"
if [ -e "$WORK/ti-limit-trace/ti-bound-third.txt" ]; then
  printf 'После превышения лимита загружен ещё один источник.\n' >&2
  exit 1
fi
grep -Fxq 'domain:ru.example' "$MOSDNS_DIR/lists/ru-domains.txt"

THREAT_MAX_BYTES=$((first_bytes + second_bytes)) TI_ENFORCE_CURL_LIMIT=1 TI_SKIP_CURL_LOG=1 threat_updater "$bound_urls"
grep -Fxq 'domain:first-bound.example' "$MOSDNS_DIR/lists/threat-domains.txt"
grep -Fxq 'domain:second-bound.example' "$MOSDNS_DIR/lists/threat-domains.txt"
THREAT_MAX_BYTES=$first_bytes TI_ENFORCE_CURL_LIMIT=1 TI_SKIP_CURL_LOG=1 \
  threat_updater 'https://fixture/ti-bound-first.txt https://fixture/ti-bound-empty.txt'
grep -Fxq 'domain:first-bound.example' "$MOSDNS_DIR/lists/threat-domains.txt"
THREAT_MAX_BYTES=$first_bytes TI_SKIP_CURL_LOG=1 TI_CURL_FAIL=1 \
  threat_updater 'https://fixture/ti-bound-first.txt https://fixture/ti-bound-empty.txt'
grep -Fxq 'domain:first-bound.example' "$MOSDNS_DIR/lists/threat-domains.txt"

# W3-2: зеркала DLC_URLS / ADGUARD_URLS, исключения @@ и $important, ETag 304 и автономность TI при сбое базы.
# shellcheck disable=SC2016
printf 'tracker-exc.example\r\n||exc-ad.example^\r\n@@||exc-ad.example^\r\n||imp-ad.example^\r\n@@||imp-ad.example^\r\n||imp-ad.example^$important\r\n' > "$WORK/adguard-rules"
DLC_URLS="https://mirror-fixture.invalid/dlc.tgz $WORK/dlc.tgz" \
  ADGUARD_URLS="https://mirror-fixture.invalid/adguard.txt $WORK/adguard-rules" \
  USE_ETAG=yes ETAG_NEW=tag1 \
  updater
grep -Fxq 'domain:imp-ad.example' "$MOSDNS_DIR/lists/ads-domains.txt" \
  || { printf 'модификатор important не сработал поверх @@||\n' >&2; exit 1; }
if grep -Fxq 'domain:exc-ad.example' "$MOSDNS_DIR/lists/ads-domains.txt"; then
  printf 'правило @@|| не исключило домен\n' >&2
  exit 1
fi
[ -d "$MOSDNS_DIR/lists/.etag-cache" ] || { printf 'не создан каталог .etag-cache\n' >&2; exit 1; }

# Повторный запуск с USE_ETAG=yes получает 304 (0 байт на DLC и AdGuard) и переиспользует кэш
ADGUARD_URLS="$WORK/adguard-rules" USE_ETAG=yes ETAG_WANT='"tag1"' \
  updater

# Сбой базового списка (DLC) при настроенном TI-фиде обновляет TI, не сбрасывая .last-update и возвращая ошибку
printf 'ti-during-outage.example\n' > "$WORK/ti-outage.txt"
rm -f -- "$MOSDNS_DIR/lists/.last-update"
printf '2026-01-01\n' > "$MOSDNS_DIR/lists/.last-update"
cp "$MOSDNS_DIR/lists/.last-update" "$WORK/last-update-before"
if BASE_FAIL_DLC=1 THREAT_DOMAIN_URLS='https://fixture/ti-outage.txt' \
  THREAT_HELPER="$ROOT/vm/threat-feeds.py" \
  THREAT_INCO_CA="$ROOT/vm/inco-enterprise-ca.pem" \
  THREAT_SYSTEM_CA="$WORK/sys-ca.pem" \
  THREAT_CURL_OPTS='-fsS' updater > "$WORK/outage.log" 2>&1; then
  printf 'сбой базы при живом TI-фиде должен завершаться ненулевым кодом\n' >&2
  exit 1
fi
grep -Fxq 'domain:ti-during-outage.example' "$MOSDNS_DIR/lists/threat-domains.txt" \
  || { printf 'TI-фид не обновился при сбое базового списка\n' >&2; exit 1; }
cmp -s "$WORK/last-update-before" "$MOSDNS_DIR/lists/.last-update" \
  || { printf 'отметка .last-update обновилась при сбое базовых списков\n' >&2; exit 1; }

# 304 ETag-ответ должен учитывать размер кэшированного тела в бюджете BASE_MAX_BYTES
dlc_bytes=$(wc -c < "$WORK/dlc.tgz")
ad_bytes=$(wc -c < "$WORK/adguard-rules")
if BASE_MAX_BYTES=$((dlc_bytes + ad_bytes)) ADGUARD_URLS="$WORK/adguard-rules" USE_ETAG=yes ETAG_WANT='"tag1"' \
  updater > "$WORK/etag-budget.log" 2>&1; then
  printf 'ожидался отказ при нехватке бюджета BASE_MAX_BYTES с учётом 304 ETag\n' >&2
  exit 1
fi

# Скачанный базовый список меньше MIN_RU_DOMAINS активирует fallback для настроенного TI-фида
printf 'domain:ru1.example\ndomain:ru2.example\ndomain:ru3.example\ndomain:ru4.example\ndomain:ru5.example\n' > "$MOSDNS_DIR/lists/ru-domains.txt"
printf 'ti-during-short-base.example\n' > "$WORK/ti-outage.txt"
if MIN_RU_DOMAINS=3 THREAT_DOMAIN_URLS='https://fixture/ti-outage.txt' \
  THREAT_HELPER="$ROOT/vm/threat-feeds.py" \
  THREAT_INCO_CA="$ROOT/vm/inco-enterprise-ca.pem" \
  THREAT_SYSTEM_CA="$WORK/sys-ca.pem" \
  THREAT_CURL_OPTS='-fsS' updater > "$WORK/short-base.log" 2>&1; then
  printf 'усечённый базовый список не должен считаться успешным обновлением базы\n' >&2
  exit 1
fi
grep -Fxq 'domain:ru5.example' "$MOSDNS_DIR/lists/ru-domains.txt" \
  || { printf 'действующий ru-domains.txt не сохранился при fallback\n' >&2; exit 1; }
grep -Fxq 'domain:ti-during-short-base.example' "$MOSDNS_DIR/lists/threat-domains.txt" \
  || { printf 'TI-фид не обновился при базовом списке меньше MIN_RU_DOMAINS\n' >&2; exit 1; }

printf 'Проверка замены и отката списков пройдена.\n'
