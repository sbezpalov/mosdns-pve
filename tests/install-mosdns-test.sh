#!/bin/bash
# Офлайн-тест установщика с реальным ZIP и подставными GitHub/OpenRC.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# shellcheck source=tests/lib-python.sh
. "$ROOT/tests/lib-python.sh"
tests_ensure_python3 "$WORK/bin"

unset MOSDNS_VERSION MOSDNS_SHA256 REQUIRE_SHA256 MOSDNS_REPO GITHUB_API SERVICE

mkdir -p "$WORK/bin" "$WORK/target"
export TEST_RELEASE="$WORK/release.json" TEST_ARCHIVE="$WORK/mosdns.zip"
export RESTART_STATE="$WORK/restart-count" DOWNLOAD_STATE="$WORK/downloaded"
export MOSDNS_LIB="$ROOT/vm/common.sh" MOSDNS_BIN="$WORK/target/mosdns" MOSDNS_DIR="$WORK/etc"
export MOSDNS_STATE_DIR="$WORK/state" MOSDNS_LOG_DIR="$WORK/log" MAINTENANCE_LOCK="$WORK/lock"
export CHECK_PORT=15553 REAL_SLEEP
REAL_SLEEP=$(command -v sleep)
mkdir -p "$MOSDNS_DIR/conf.d" "$MOSDNS_DIR/lists" "$MOSDNS_DIR/generated"
cp "$ROOT/config.yaml" "$MOSDNS_DIR/"
cp "$ROOT/mosdns/conf.d/"*.yaml "$MOSDNS_DIR/conf.d/"
cp "$ROOT/mosdns/"*.txt "$MOSDNS_DIR/"
cp "$ROOT/mosdns/lists/"*.txt "$MOSDNS_DIR/lists/"

cat > "$WORK/bin/curl" <<'SH'
#!/bin/sh
while [ "$#" -gt 3 ]; do shift; done
[ "$2" = -o ] || exit 2
case "$1" in
  https://api.github.com/*/releases/tags/*) cp "$TEST_RELEASE" "$3" ;;
  https://api.github.com/*/releases\?*) jq -s '.' "$TEST_RELEASE" > "$3" ;;
  https://example.invalid/mosdns.zip) touch "$DOWNLOAD_STATE"; cp "$TEST_ARCHIVE" "$3" ;;
  *) exit 2 ;;
esac
SH
cat > "$WORK/bin/rc-service" <<'SH'
#!/bin/sh
case "$2" in
  status) exit 0 ;;
  restart)
    count=$(cat "$RESTART_STATE")
    printf '%s\n' "$((count + 1))" > "$RESTART_STATE"
    [ "$count" -ne 0 ] || [ "${RESTART_SCENARIO:-}" != fail ] ;;
  *) exit 2 ;;
esac
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
status=NOERROR
if [ "${DNS_SCENARIO:-}" = servfail ] && [ "$(cat "$RESTART_STATE")" = 1 ]; then
  status=SERVFAIL
fi
printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 100\n' "$status"
SH
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/getent"
cp "$WORK/bin/getent" "$WORK/bin/chown"
cp "$WORK/bin/getent" "$WORK/bin/sleep"
case $(uname -s) in
  MSYS*|MINGW*|CYGWIN*)
    if ! command -v flock >/dev/null 2>&1; then
      cp "$WORK/bin/getent" "$WORK/bin/flock"
    fi ;;
esac
printf '#!/bin/sh\nprintf "x86_64\\n"\n' > "$WORK/bin/uname"
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

make_archive() {
  python3 - "$TEST_ARCHIVE" "$1" "${2:-0}" <<'PY'
import sys
import zipfile

ver = sys.argv[2]
fail_start = sys.argv[3] == "1"
body = (
    "#!/bin/sh\n"
    'if [ "$1" = start ]; then\n'
    + ('  exit 1\n' if fail_start else '  while :; do "$REAL_SLEEP" 0.1; done\n')
    + 'fi\n'
    '[ "$1" = version ] || exit 2\n'
    f"printf '%s\\n' '{ver}'\n"
)
with zipfile.ZipFile(sys.argv[1], "w") as archive:
    archive.writestr("mosdns", body)
PY
}

make_release() {
  jq -n --arg digest "$1" '{
    tag_name: "v5.3.4", prerelease: false, draft: false, assets: [{
      name: "mosdns-linux-amd64.zip", browser_download_url: "https://example.invalid/mosdns.zip",
      digest: $digest
    }]
  }' > "$TEST_RELEASE"
}

install_test() { sh "$ROOT/vm/install-mosdns.sh" "$@"; }
old_version() { [ "$("$MOSDNS_BIN" version)" = v5.3.40 ]; }
prepare() {
  printf '#!/bin/sh\nprintf "v5.3.40\\n"\n' > "$MOSDNS_BIN"
  chmod +x "$MOSDNS_BIN"
  printf '0\n' > "$RESTART_STATE"
}

prepare
make_archive v5.3.4-0-g1234567
digest=$(sha256sum "$TEST_ARCHIVE")
digest=${digest%% *}
make_release ''
if install_test; then exit 1; fi
[ ! -e "$DOWNLOAD_STATE" ]
old_version

make_release "sha256:$digest"
make_archive v5.2.0
if install_test --version v5.3.4; then exit 1; fi
old_version
bad_digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${bad_digest%% *}"
if install_test --version v5.3.4; then exit 1; fi
old_version

make_archive v5.3.4-0-g1234567 1
digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${digest%% *}"
prepare
if install_test; then exit 1; fi
[ "$(cat "$RESTART_STATE")" = 0 ]
old_version

make_archive v5.3.4-0-g1234567
digest=$(sha256sum "$TEST_ARCHIVE")
make_release "sha256:${digest%% *}"
prepare
if RESTART_SCENARIO=fail install_test; then exit 1; fi
[ "$(cat "$RESTART_STATE")" = 2 ]
old_version

prepare
if DNS_SCENARIO=servfail install_test; then exit 1; fi
[ "$(cat "$RESTART_STATE")" = 2 ]
old_version

prepare
install_test v5.3.4
[ "$("$MOSDNS_BIN" version)" = v5.3.4-0-g1234567 ]
[ "$("$MOSDNS_BIN.prev" version)" = v5.3.40 ]
[ "$(cat "$RESTART_STATE")" = 1 ]
install_test --version v5.3.4
[ "$(cat "$RESTART_STATE")" = 1 ]
printf 'Проверка установки и отката бинарника пройдена.\n'
