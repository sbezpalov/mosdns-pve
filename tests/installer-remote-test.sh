#!/bin/bash
# Офлайн-тест скриптов installer/remote/*.sh без Proxmox VE.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

fail() { printf '%s\n' "$*" >&2; exit 1; }

# --- dns-check.sh: BusyBox nslookup, BIND nslookup, dig, валидация ------------
# Ограниченный PATH с базовыми POSIX-утилитами (без системного dig/nslookup).
base_bin=$WORK/base-bin
mkdir -p "$base_bin"
for cmd in awk cat grep sed head tr sh; do
  if p=$(type -P "$cmd" 2>/dev/null) && [ -n "$p" ]; then
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$p" > "$base_bin/$cmd"
    chmod +x "$base_bin/$cmd"
  fi
done

bb_bin=$WORK/bb-bin
mkdir -p "$bb_bin"
cat > "$bb_bin/nslookup" <<'SH'
#!/bin/sh
cat <<'OUT'
Server:		10.10.10.53
Address:	10.10.10.53:53

Name:	wb.home.arpa
Address: 10.10.10.2
OUT
SH
chmod +x "$bb_bin/nslookup"

out=$(PATH="$bb_bin:$base_bin" sh "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 wb.home.arpa)
printf '%s\n' "$out" | grep -Fxq 'tool=nslookup' || fail "BusyBox nslookup: нет tool=nslookup"
printf '%s\n' "$out" | grep -Fxq 'status=NOERROR' || fail "BusyBox nslookup: нет status=NOERROR"
printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "BusyBox nslookup: потерян первый A-ответ"

bind_bin=$WORK/bind-bin
mkdir -p "$bind_bin"
cat > "$bind_bin/nslookup" <<'SH'
#!/bin/sh
cat <<'OUT'
Server:		10.10.10.53
Address:	10.10.10.53#53

Non-authoritative answer:
Name:	wb.home.arpa
Address: 10.10.10.2
OUT
SH
chmod +x "$bind_bin/nslookup"

out=$(PATH="$bind_bin:$base_bin" sh "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 wb.home.arpa)
printf '%s\n' "$out" | grep -Fxq 'status=NOERROR' || fail "BIND nslookup: нет status=NOERROR"
printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "BIND nslookup: нет answer"

refused_bin=$WORK/refused-bin
mkdir -p "$refused_bin"
cat > "$refused_bin/nslookup" <<'SH'
#!/bin/sh
printf '** server can'\''t find wb.home.arpa: REFUSED\n'
SH
chmod +x "$refused_bin/nslookup"

out=$(PATH="$refused_bin:$base_bin" sh "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 wb.home.arpa)
printf '%s\n' "$out" | grep -Fxq 'status=REFUSED' || fail "nslookup REFUSED не распознан"

dig_bin=$WORK/dig-bin
mkdir -p "$dig_bin"
cat > "$dig_bin/dig" <<'SH'
#!/bin/sh
cat <<'OUT'
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1
;; ANSWER SECTION:
wb.home.arpa.		300	IN	A	10.10.10.2
;; Query time: 1 msec
OUT
SH
chmod +x "$dig_bin/dig"

out=$(PATH="$dig_bin:$base_bin" sh "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 wb.home.arpa)
printf '%s\n' "$out" | grep -Fxq 'tool=dig' || fail "dig: нет tool=dig"
printf '%s\n' "$out" | grep -Fxq 'answer=10.10.10.2' || fail "dig: нет answer"

for bad_ip in "1.2.3.4." "010.0.0.1" "10.0.0.256" "10..0.1" "*.*.*.*"; do
  if sh "$ROOT/installer/remote/dns-check.sh" "$bad_ip" wb.home.arpa >/dev/null 2>&1; then
    fail "dns-check принял плохой IP: $bad_ip"
  fi
done
if sh "$ROOT/installer/remote/dns-check.sh" 10.10.10.53 -type=ANY >/dev/null 2>&1; then
  fail "dns-check принял qname с ведущим дефисом"
fi

# --- decode-user-data.sh: обычные, пустые файлы и отказ от path traversal -----
b64_ok=$(printf 'hello\n' | base64 | tr -d '\r\n')
cat > "$WORK/ok.yaml" <<YAML
#cloud-config
write_files:
  - path: /etc/mosdns/test.txt
    permissions: '0644'
    encoding: b64
    content: '$b64_ok'
  - path: /etc/mosdns/empty.txt
    permissions: '0644'
    encoding: b64
    content: ''
YAML

bash "$ROOT/installer/remote/decode-user-data.sh" "$WORK/ok.yaml" "$WORK/root" "$WORK/manifest"
[ "$(cat "$WORK/root/etc/mosdns/test.txt")" = "hello" ] || fail "decode-user-data: неверное содержимое"
[ -f "$WORK/root/etc/mosdns/empty.txt" ] && [ ! -s "$WORK/root/etc/mosdns/empty.txt" ] || fail "decode-user-data: не создан пустой файл"

cat > "$WORK/bad-traversal.yaml" <<YAML
#cloud-config
write_files:
  - path: /etc/../evil.txt
    permissions: '0644'
    encoding: b64
    content: '$b64_ok'
YAML
if bash "$ROOT/installer/remote/decode-user-data.sh" "$WORK/bad-traversal.yaml" "$WORK/root2" "$WORK/manifest2" 2>/dev/null; then
  fail "decode-user-data принял path traversal"
fi

# --- prepare-kit.sh: отказ от path traversal ----------------------------------
if bash "$ROOT/installer/remote/prepare-kit.sh" "/root/mosdns-pve-install-0/../../tmp/pwn" "/tmp/mosdns-pve-upload-20261205120000" 2>/dev/null; then
  fail "prepare-kit принял path traversal в final"
fi
if bash "$ROOT/installer/remote/prepare-kit.sh" "/root/mosdns-pve-install-20261205120000" "/tmp/mosdns-pve-upload-0/../../etc" 2>/dev/null; then
  fail "prepare-kit принял path traversal в upload"
fi

# --- qm-query.sh и lxc-query.sh: проброс кода curl и проверка exists/ct -------
pve_bin=$WORK/pve-bin
mkdir -p "$pve_bin"
cat > "$pve_bin/curl" <<'SH'
#!/bin/sh
exit 7
SH
cat > "$pve_bin/qm" <<SH
#!/bin/sh
case "\$1" in
  status) exit 1 ;;
  guest)
    shift 2
    while [ "\$1" != "--" ]; do shift; done
    shift
    PATH="$pve_bin:\$PATH" exec "\$@"
    ;;
esac
exit 2
SH
cat > "$pve_bin/pct" <<SH
#!/bin/sh
case "\$1" in
  status) exit 0 ;;
  exec)
    shift 2
    [ "\$1" = "--" ] && shift
    PATH="$pve_bin:\$PATH" exec "\$@"
    ;;
esac
exit 2
SH
chmod +x "$pve_bin/"*

exists_out=$(PATH="$pve_bin:$PATH" sh "$ROOT/installer/remote/qm-query.sh" exists 153)
[ "$exists_out" = "ct" ] || fail "qm-query exists не обнаружил занятый LXC CTID: '$exists_out'"

if PATH="$pve_bin:$PATH" sh "$ROOT/installer/remote/qm-query.sh" api 153 >/dev/null 2>&1; then
  fail "qm-query api скрыл ошибку curl"
fi
if PATH="$pve_bin:$PATH" sh "$ROOT/installer/remote/lxc-query.sh" api 153 >/dev/null 2>&1; then
  fail "lxc-query api скрыл ошибку curl"
fi
if sh "$ROOT/installer/remote/qm-query.sh" dns 153 -bad 10.10.10.53 >/dev/null 2>&1; then
  fail "qm-query dns принял имя с дефисом"
fi
if sh "$ROOT/installer/remote/lxc-query.sh" dns 153 wb.home.arpa 1.2.3.4. >/dev/null 2>&1; then
  fail "lxc-query dns принял плохой IP"
fi

printf 'Проверка installer/remote пройдена.\n'
