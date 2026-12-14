#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"
unset MOSDNS_MCP_VERSION MOSDNS_MCP_SHA256 REQUIRE_SHA256 GITHUB_API MOSDNS_MCP_REPO TEST_MCP_VERSION

fail() { printf '%s\n' "$*" >&2; exit 1; }

case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) arch=amd64 ;;
esac

# Собираем тестовый релизный архив mosdns-mcp
PKG=$WORK/stage/mosdns-mcp_0.2.0_linux_$arch
mkdir -p "$PKG/openrc" "$PKG/scripts"
cat > "$PKG/mosdns-mcp" <<'SH'
#!/bin/sh
case "${1:-}" in
  version|--version) printf '%s\n' "${TEST_MCP_VERSION-mosdns-mcp 0.2.0}" ;;
  fingerprint) printf 'SHA256 Fingerprint=AA:BB:CC:DD\n' ;;
  *) exit 0 ;;
esac
SH
cp "$ROOT/mcp/openrc/mosdns-mcp" "$PKG/openrc/mosdns-mcp"
cp "$ROOT/mcp/logrotate-mosdns-mcp" "$PKG/logrotate-mosdns-mcp"
cp "$ROOT/mcp/mosdns-mcp.env.example" "$PKG/mosdns-mcp.env.example"
cp "$ROOT/mcp/scripts/gen-self-signed-cert.sh" "$PKG/scripts/gen-self-signed-cert.sh"
chmod +x "$PKG/mosdns-mcp" "$PKG/openrc/mosdns-mcp" "$PKG/scripts/gen-self-signed-cert.sh"

ARCHIVE=$WORK/mosdns-mcp_0.2.0_linux_${arch}.tar.gz
tar -czf "$ARCHIVE" -C "$WORK/stage" "mosdns-mcp_0.2.0_linux_$arch"
GOOD_SHA=$(sha256sum "$ARCHIVE" | awk '{print $1}')
BAD_SHA=0000000000000000000000000000000000000000000000000000000000000000
[ "$GOOD_SHA" != "$BAD_SHA" ] || BAD_SHA=1111111111111111111111111111111111111111111111111111111111111111

mkdir -p "$WORK/bin" "$WORK/rc-calls"
cat > "$WORK/bin/rc-update-mock" <<'SH'
#!/bin/sh
printf 'rc-update\n' >> "$RC_LOG"
SH
cat > "$WORK/bin/rc-service-mock" <<'SH'
#!/bin/sh
printf 'rc-service\n' >> "$RC_LOG"
if [ -n "${NESTED_INSTALL:-}" ]; then
  if TEST_LOCK_BUSY=yes sh "$NESTED_INSTALL" --archive "$NESTED_ARCHIVE" --sha256 "$NESTED_SHA" \
    --no-start > "$RC_LOG.nested" 2>&1; then
    exit 1
  fi
  grep -Fq 'блокировку установки mosdns-mcp' "$RC_LOG.nested" || exit 1
  printf 'overlap-blocked\n' >> "$RC_LOG"
fi
if [ "${INTERRUPT_RESTART:-}" = yes ] && [ ! -e "$RC_LOG.interrupted" ]; then
  : > "$RC_LOG.interrupted"
  kill -TERM "$PPID"
  exit 1
fi
if [ -n "${EXPECTED_BIN_SHA:-}" ]; then
  [ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$EXPECTED_BIN_SHA" ] || exit 1
  printf 'previous-version-started\n' >> "$RC_LOG"
fi
SH
command -v openssl >/dev/null || fail "нет openssl для проверки пары TLS"
chmod +x "$WORK/bin/"*
if ! command -v flock >/dev/null 2>&1; then
  cat > "$WORK/bin/flock" <<'SH'
#!/bin/sh
[ "$1" = -n ] && [ "$2" = 8 ] && [ "${TEST_LOCK_BUSY:-}" != yes ]
SH
  chmod +x "$WORK/bin/flock"
fi
export PATH="$WORK/bin:$PATH"
export RC_LOG="$WORK/rc.log"
export RC_UPDATE_CMD="$WORK/bin/rc-update-mock"
export RC_SERVICE_CMD="$WORK/bin/rc-service-mock"

VM=$WORK/vm
export MOSDNS_MCP_BIN="$VM/usr/local/bin/mosdns-mcp"
export MOSDNS_MCP_ETC_DIR="$VM/etc/mosdns-mcp"
export MOSDNS_MCP_CONFD="$VM/etc/conf.d/mosdns-mcp"
export MOSDNS_MCP_INIT="$VM/etc/init.d/mosdns-mcp"
export MOSDNS_MCP_LOGROTATE="$VM/etc/logrotate.d/mosdns-mcp"
export MOSDNS_MCP_GEN_CERT="$VM/usr/local/libexec/mosdns-mcp-gen-cert"
export MOSDNS_MCP_LOG_DIR="$VM/var/log/mosdns-mcp"

# 1. Отклонение плохого SHA-256 и открытого ACL
if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$BAD_SHA" > "$WORK/badsha.log" 2>&1; then
  fail "принят неверный SHA-256 архива mosdns-mcp"
fi
[ ! -e "$MOSDNS_MCP_BIN" ] || fail "бинарник установлен при неверном SHA-256"

# Верная сумма архива не подтверждает версию вложенного бинарника.
for reported in 'mosdns-mcp 0.1.9' 'another-tool 0.2.0' '' $'mosdns-mcp 0.2.0\nextra'; do
  if TEST_MCP_VERSION="$reported" sh "$ROOT/vm/install-mcp.sh" --version v0.2.0 \
    --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --no-start > "$WORK/version.log" 2>&1; then
    fail "принята неверная версия бинарника mosdns-mcp"
  fi
  grep -Fq 'верси' "$WORK/version.log" || fail "нет диагностики версии бинарника"
  [ ! -e "$VM" ] && [ ! -e "$RC_LOG" ] || fail "файлы или служба изменены до проверки версии"
done

# latest должен сверять версию с выбранным тегом, даже если сумма совпала.
jq -n --arg digest "sha256:$GOOD_SHA" --arg arch "$arch" '[{
  tag_name:"v0.2.1", draft:false, prerelease:false,
  assets:[{name:("mosdns-mcp_0.2.1_linux_" + $arch + ".tar.gz"),
           browser_download_url:"https://example.invalid/mcp.tar.gz", digest:$digest}]
}]' > "$WORK/releases.json"
install_release() {
  MOCK_RELEASES="$WORK/releases.json" MOCK_ARCHIVE="$ARCHIVE" MOCK_SUMS="$WORK/SHA256SUMS" sh -c '
  curl() {
    while [ "$#" -gt 3 ]; do shift; done
    [ "$2" = -o ] || return 2
    case "$1" in
      https://api.github.com/*/releases\?*) cp "$MOCK_RELEASES" "$3" ;;
      https://example.invalid/mcp.tar.gz) touch "$MOCK_ARCHIVE.requested"; cp "$MOCK_ARCHIVE" "$3" ;;
      https://example.invalid/sums) cp "$MOCK_SUMS" "$3" ;;
      *) return 2 ;;
    esac
  }
  installer=$1
  shift
  . "$installer"
' sh "$ROOT/vm/install-mcp.sh" --no-start
}
if install_release > "$WORK/latest.log" 2>&1; then
  fail "latest принял бинарник другой версии"
fi
grep -Fq 'v0.2.0 вместо v0.2.1' "$WORK/latest.log" || fail "latest не сверил версию с тегом"
[ ! -e "$VM" ] && [ ! -e "$RC_LOG" ] || fail "публикация до сверки с тегом"

asset=${ARCHIVE##*/}
jq -n --arg asset "$asset" '[{
  tag_name:"v0.2.0", draft:false, prerelease:false,
  assets:[{name:$asset, browser_download_url:"https://example.invalid/mcp.tar.gz"},
          {name:"SHA256SUMS", browser_download_url:"https://example.invalid/sums"}]
}]' > "$WORK/releases.json"
rm -f -- "$ARCHIVE.requested"
for suffix in "  ./$asset" " *$asset" "  $asset" " *./$asset"; do
  printf '%s  %s\n%s%s\n' "$GOOD_SHA" "$asset" "$BAD_SHA" "$suffix" > "$WORK/SHA256SUMS"
  if install_release > "$WORK/sums.log" 2>&1; then
    fail "приняты разные суммы одного архива"
  fi
  grep -Fq 'SHA256SUMS' "$WORK/sums.log" || fail "нет диагностики неоднозначной суммы"
  [ ! -e "$ARCHIVE.requested" ] && [ ! -e "$VM" ] || fail "загрузка до проверки SHA256SUMS"
done
for line in "$GOOD_SHA  other.tar.gz" "$GOOD_SHA  $asset extra" "bad  $asset"; do
  printf '%s\n' "$line" > "$WORK/SHA256SUMS"
  if install_release > "$WORK/sums.log" 2>&1; then fail "принята неверная запись SHA256SUMS"; fi
  [ ! -e "$ARCHIVE.requested" ] && [ ! -e "$VM" ] || fail "загрузка без проверяемой суммы"
done
cp "$WORK/releases.json" "$WORK/unique.json"
jq '.[0].assets += [.[0].assets[1]]' "$WORK/unique.json" > "$WORK/releases.json"
printf '%s  %s\n' "$GOOD_SHA" "$asset" > "$WORK/SHA256SUMS"
if install_release > "$WORK/sums.log" 2>&1; then fail "приняты два файла SHA256SUMS"; fi
grep -Fq 'однозначно определить SHA256SUMS' "$WORK/sums.log" || fail "нет диагностики дубликата SHA256SUMS"
cp "$WORK/unique.json" "$WORK/releases.json"
printf '%s  other.tar.gz\n%s  %s\n' "$BAD_SHA" "$GOOD_SHA" "$asset" > "$WORK/SHA256SUMS"
if TEST_MCP_VERSION='mosdns-mcp 0.1.9' install_release > "$WORK/sums.log" 2>&1; then
  fail "установка другой версии через SHA256SUMS"
fi
grep -Fq 'v0.1.9 вместо v0.2.0' "$WORK/sums.log" || fail "не найдена единственная сумма архива"

if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --acl 0.0.0.0/0 > "$WORK/badacl.log" 2>&1; then
  fail "принят открытый ACL 0.0.0.0/0"
fi
if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --acl 10.0.0.0/0 > "$WORK/badacl0.log" 2>&1; then
  fail "принят ACL 10.0.0.0/0 с маской /0"
fi
for mapped in '::ffff:0.0.0.0/96' '::ffff:192.0.2.20/96' '0:0:0:0:0:ffff:0:0/96'; do
  if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
    --acl "127.0.0.1/32,$mapped" > "$WORK/mapped.log" 2>&1; then
    fail "установщик принял всю сеть IPv4 через $mapped"
  fi
  grep -Fq 'MOSDNS_MCP_ACL' "$WORK/mapped.log" || fail "нет диагностики ACL для $mapped"
  [ ! -e "$MOSDNS_MCP_BIN" ] || fail "бинарник установлен до проверки IPv4-mapped ACL"
done
for invalid in '127.0.0.1:65536' '127.0.0.1' '127.0.0.1:' ':0' '::1:8765' 'unix://'; do
  if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --listen "$invalid" > "$WORK/badlisten.log" 2>&1; then
    fail "принят некорректный --listen $invalid"
  fi
  grep -Fq -- '--listen' "$WORK/badlisten.log" || fail "нет диагностики адреса $invalid"
  [ ! -e "$MOSDNS_MCP_BIN" ] || fail "бинарник установлен при ошибке адреса"
done
if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --listen '127.0.0.1:8765;id' > "$WORK/badlisten.log" 2>&1; then
  fail "принят небезопасный --listen"
fi

# Для нового внешнего слушателя сервер требует TLS ещё до запуска.
for addr in '192.0.2.20:8765' ':8765' '[::]:8765' '[::ffff:192.0.2.20]:8765'; do
  if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
    --listen "$addr" --no-tls > "$WORK/unencrypted.log" 2>&1; then
    fail "принят удалённый адрес $addr без TLS"
  fi
  grep -Fq -- '--no-tls' "$WORK/unencrypted.log" || fail "нет диагностики --no-tls для $addr"
  [ ! -e "$MOSDNS_MCP_BIN" ] && [ ! -e "$MOSDNS_MCP_CONFD" ] || fail "ошибка TLS после установки"
done
# Существующий токен для нового conf.d должен подходить серверу даже при --no-start.
mkdir -p "$MOSDNS_MCP_ETC_DIR"
for invalid_token in '' ' leading-space' $'first\nsecond' $'bad\x7fvalue' $'\xc2\xa0space'; do
  printf '%s\n' "$invalid_token" > "$MOSDNS_MCP_ETC_DIR/token"
  chmod 0600 "$MOSDNS_MCP_ETC_DIR/token"
  before=$(sha256sum "$MOSDNS_MCP_ETC_DIR/token")
  if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --no-start > "$WORK/token.log" 2>&1; then
    fail "установка приняла повреждённый токен"
  fi
  grep -Fq 'токен' "$WORK/token.log" || fail "нет диагностики повреждённого токена"
  [ "$(sha256sum "$MOSDNS_MCP_ETC_DIR/token")" = "$before" ] || fail "повреждённый токен заменён"
  [ ! -e "$MOSDNS_MCP_BIN" ] && [ ! -e "$MOSDNS_MCP_CONFD" ] || fail "ошибка токена после установки"
done
rm -f -- "$MOSDNS_MCP_ETC_DIR/token"
# Специальные файлы и каталоги не должны приводить к частичной установке.
mkdir -p "$(dirname "$MOSDNS_MCP_BIN")" "$(dirname "$MOSDNS_MCP_CONFD")"
for dest in "$MOSDNS_MCP_BIN" "$MOSDNS_MCP_CONFD"; do
  mkdir "$dest"
  if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --no-start > "$WORK/dest.log" 2>&1; then
    fail "принят каталог вместо файла назначения"
  fi
  grep -Fq 'файл назначения' "$WORK/dest.log" || fail "ошибка обнаружена после начала установки"
  rmdir "$dest"
  [ ! -e "$MOSDNS_MCP_ETC_DIR/token" ] && [ ! -e "$MOSDNS_MCP_INIT" ] || fail "частичная установка"
done
if command -v timeout >/dev/null 2>&1 && command -v mkfifo >/dev/null 2>&1; then
  lock_file=$MOSDNS_MCP_BIN.install.flock
  rm -f -- "$lock_file"
  mkfifo "$lock_file"
  status=0
  timeout 30 sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --no-start \
    > "$WORK/lock.log" 2>&1 || status=$?
  [ "$status" -eq 1 ] || fail "неверное завершение на FIFO вместо файла блокировки ($status)"
  grep -Fq 'файл блокировки' "$WORK/lock.log" || fail "нет диагностики FIFO"
  [ -p "$lock_file" ] || fail "заменён специальный файл блокировки"
  rm -f -- "$lock_file"
fi
# Проверяем отказ атомарной замены после записи временного файла.
for target in "$MOSDNS_MCP_INIT" "$MOSDNS_MCP_ETC_DIR/token" "$MOSDNS_MCP_CONFD"; do
  status=0
  FAIL_DEST="$target" sh -c '
    mv() {
      if [ "$3" = "$FAIL_DEST" ]; then return 73; fi
      command mv "$@"
    }
    installer=$1
    shift
    . "$installer"
  ' sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --no-start \
    > "$WORK/rename.log" 2>&1 || status=$?
  [ "$status" -eq 73 ] || fail "не смоделирован отказ переименования ($status)"
  [ ! -e "$target" ] && [ ! -e "$MOSDNS_MCP_BIN" ] || fail "замена после отказа mv"
  [ -z "$(find "$VM" \( -name '.token.*' -o -name '.mosdns-mcp*' \) -print)" ] || fail "после отказа mv остался временный файл"
done
rm -f -- "$MOSDNS_MCP_ETC_DIR/token"
# 2. Loopback установка: токен 0600 создан, не утек в лог, TLS не создаётся
sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --version v0.2.0 \
  --listen 127.0.0.1:8765 --no-tls --acl '127.0.0.1/32,::ffff:192.0.2.20/128' > "$WORK/loop.log" 2>&1
[ -x "$MOSDNS_MCP_BIN" ] || fail "mosdns-mcp не установлен"
[ -s "$MOSDNS_MCP_ETC_DIR/token" ] || fail "не сгенерирован токен MCP"
token_val=$(cat "$MOSDNS_MCP_ETC_DIR/token")
if grep -Fq "$token_val" "$WORK/loop.log"; then
  fail "токен попал в лог установщика"
fi
[ ! -e "$MOSDNS_MCP_ETC_DIR/tls/cert.pem" ] || fail "для loopback не должен создаваться TLS сертификат"
grep -Fxq "export MOSDNS_MCP_LISTEN='127.0.0.1:8765'" "$MOSDNS_MCP_CONFD" || fail "не прописан LISTEN в confd"
if ! grep -Fxq 'rc-update' "$RC_LOG" || ! grep -Fxq 'rc-service' "$RC_LOG"; then
  fail "OpenRC не запущен"
fi

# 3. Повторный запуск сохраняет токен и пользовательский confd
printf '# custom-mcp-conf\nexport MOSDNS_MCP_ACL=10.10.10.0/24\n' > "$MOSDNS_MCP_CONFD"
sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" --no-start > "$WORK/reinstall.log" 2>&1
[ "$(cat "$MOSDNS_MCP_ETC_DIR/token")" = "$token_val" ] || fail "токен перезаписан при повторной установке"
grep -Fxq '# custom-mcp-conf' "$MOSDNS_MCP_CONFD" || fail "перезаписан существующий /etc/conf.d/mosdns-mcp"

# 4. Не-loopback с удалением confd -> автогенерация самоподписанного TLS + отпечаток в логе
rm -f -- "$MOSDNS_MCP_CONFD" "$MOSDNS_MCP_GEN_CERT"
sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  --listen 10.10.10.53:8765 --acl 10.10.10.0/24 > "$WORK/tls.log" 2>&1
[ -f "$MOSDNS_MCP_ETC_DIR/tls/cert.pem" ] && [ -f "$MOSDNS_MCP_ETC_DIR/tls/key.pem" ] \
  || fail "не сгенерирован TLS для не-loopback адреса"
grep -Fq 'SHA256 Fingerprint=AA:BB:CC:DD' "$WORK/tls.log" || fail "не выведен отпечаток TLS сертификата"
grep -Fq "export MOSDNS_MCP_TLS_CERT='$MOSDNS_MCP_ETC_DIR/tls/cert.pem'" "$MOSDNS_MCP_CONFD" \
  || fail "TLS не прописан в confd"

# Во время restart ещё нельзя публиковать следующую версию, в том числе с --no-start.
NESTED_INSTALL="$ROOT/vm/install-mcp.sh" NESTED_ARCHIVE="$ARCHIVE" NESTED_SHA="$GOOD_SHA" \
  sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" > "$WORK/overlap.log" 2>&1 \
  || fail "не удалось отклонить параллельный запуск"
grep -Fxq 'overlap-blocked' "$RC_LOG" || fail "повторный запуск не проверен"

# 5. OpenRC принимает только прежний бинарник. Установка должна сообщить об отказе.
printf '\n# previous release\n' >> "$MOSDNS_MCP_BIN"
previous_sha=$(sha256sum "$MOSDNS_MCP_BIN")
status=0
INTERRUPT_RESTART=yes EXPECTED_BIN_SHA="$previous_sha" sh "$ROOT/vm/install-mcp.sh" \
  --archive "$ARCHIVE" --sha256 "$GOOD_SHA" > "$WORK/term.log" 2>&1 || status=$?
[ "$status" -eq 143 ] || fail "не сохранён код SIGTERM ($status)"
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "после SIGTERM остался новый бинарник"
grep -Fxq 'previous-version-started' "$RC_LOG" || fail "после SIGTERM не восстановлена служба"
: > "$RC_LOG"
if EXPECTED_BIN_SHA="$previous_sha" sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  > "$WORK/restart.log" 2>&1; then
  fail "скрыта ошибка запуска новой версии MCP"
fi
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "после отказа OpenRC остался новый бинарник"
grep -Fxq 'previous-version-started' "$RC_LOG" || fail "прежняя версия не перезапущена"
if RC_SERVICE_CMD=false sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  > "$WORK/restart-both.log" 2>&1; then
  fail "скрыта ошибка запуска обеих версий"
fi
grep -Fq 'служба не запустилась' "$WORK/restart-both.log" || fail "нет диагностики повторного отказа"
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "при повторном отказе утрачен прежний бинарник"
if RC_UPDATE_CMD=false sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  > "$WORK/register.log" 2>&1; then
  fail "скрыта ошибка rc-update"
fi
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "ошибка rc-update заменила бинарник"

# 6. Два валидных файла от разных пар не должны пройти проверку.
tls_dir=$MOSDNS_MCP_ETC_DIR/tls
sh "$MOSDNS_MCP_GEN_CERT" "$WORK/other.pem" "$WORK/other.key" other.example > "$WORK/other.log" 2>&1
cp "$WORK/other.key" "$tls_dir/key.pem"
if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  --listen 192.0.2.20:8765 --no-start > "$WORK/mismatch.log" 2>&1; then
  fail "установщик принял ключ от другого сертификата"
fi
grep -Fq 'некорректная пара TLS' "$WORK/mismatch.log" || fail "нет диагностики несовпадения TLS"
cmp "$WORK/other.key" "$tls_dir/key.pem" || fail "установщик изменил ключ оператора"
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "несовпадение TLS после замены бинарника"

# 7. Неполное состояние TLS (есть только cert.pem без key.pem) отвергается
previous_calls=$(cat "$RC_LOG")
rm -f -- "$MOSDNS_MCP_ETC_DIR/tls/key.pem"
if sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  --listen 10.10.10.53:8765 --acl 10.10.10.0/24 > "$WORK/half-tls.log" 2>&1; then
  fail "допущено неполное состояние TLS (cert без key)"
fi
grep -Fq 'неполное состояние TLS' "$WORK/half-tls.log" || fail "неверная причина отказа"
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "ошибка TLS заменила установленный бинарник"
[ "$(cat "$RC_LOG")" = "$previous_calls" ] || fail "при ошибке TLS вызван OpenRC"
if compgen -G "$(dirname "$MOSDNS_MCP_BIN")/.mosdns-mcp.*" >/dev/null; then
  fail "остался временный бинарник после ошибки TLS"
fi

# 8. При откате возвращаем относительную ссылку, сохраняя файл оператора.
case "$(uname -s)" in
  MINGW*|MSYS*) export MSYS="${MSYS:-} winsymlinks:sys" ;;
esac
bin_dir=$(dirname "$MOSDNS_MCP_BIN")
mv "$MOSDNS_MCP_BIN" "$bin_dir/previous-release"
ln -s previous-release "$MOSDNS_MCP_BIN"
[ -L "$MOSDNS_MCP_BIN" ] || fail "тест требует символическую ссылку"
: > "$RC_LOG"
if EXPECTED_BIN_SHA="$previous_sha" sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" \
  > "$WORK/symlink.log" 2>&1; then
  fail "скрыта ошибка обновления по символической ссылке"
fi
[ -L "$MOSDNS_MCP_BIN" ] && [ "$(readlink "$MOSDNS_MCP_BIN")" = previous-release ] || fail "откат потерял ссылку"
[ "$(sha256sum "$MOSDNS_MCP_BIN")" = "$previous_sha" ] || fail "изменена цель ссылки"
grep -Fxq 'previous-version-started' "$RC_LOG" || fail "прежняя версия по ссылке не запущена"
if compgen -G "$bin_dir/.mosdns-mcp.*" >/dev/null; then fail "осталась копия после отката ссылки"; fi
target_sha=$(sha256sum "$bin_dir/previous-release")
sh "$ROOT/vm/install-mcp.sh" --archive "$ARCHIVE" --sha256 "$GOOD_SHA" > "$WORK/symlink-ok.log" 2>&1
if [ -L "$MOSDNS_MCP_BIN" ] || ! cmp -s "$MOSDNS_MCP_BIN" "$PKG/mosdns-mcp"; then
  fail "ссылка не заменена бинарником"
fi
[ "$(sha256sum "$bin_dir/previous-release")" = "$target_sha" ] || fail "при обновлении изменена цель ссылки"
if compgen -G "$bin_dir/.mosdns-mcp.*" >/dev/null; then fail "осталась копия после обновления ссылки"; fi

printf 'Проверка mosdns-mcp-install пройдена.\n'
