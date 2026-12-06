#!/bin/sh
# Снимает с узла Proxmox факты, нужные установщику. Паролей не печатает.
# stdout: строки key=value.
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

have() {
  if command -v "$1" >/dev/null 2>&1; then
    printf '%s=yes\n' "$2"
  else
    printf '%s=no\n' "$2"
  fi
}

if command -v pveversion >/dev/null 2>&1; then
  line=$(pveversion 2>/dev/null | head -n 1 || true)
  line=$(printf '%s' "$line" | tr '\n\r' ' ')
  printf 'pveversion=%s\n' "$line"
else
  printf 'pveversion=\n'
fi

have qm qm
have pvesm pvesm
have pct pct
have pveam pveam
printf 'uid=%s\n' "$(id -u)"
if [ "$(id -u)" -eq 0 ]; then
  printf 'sudo=root\n'
elif sudo -n true >/dev/null 2>&1; then
  printf 'sudo=yes\n'
else
  printf 'sudo=no\n'
fi
