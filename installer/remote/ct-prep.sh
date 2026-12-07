#!/bin/sh
# Выполняется внутри контейнера Alpine: пакеты и sshd только по ключу.
set -eu

if ! grep -Eq '^https?://' /etc/apk/repositories 2>/dev/null; then
  ver=$(cut -d. -f1,2 /etc/alpine-release)
  printf '%s\n' \
    "https://dl-cdn.alpinelinux.org/alpine/v${ver}/main" \
    "https://dl-cdn.alpinelinux.org/alpine/v${ver}/community" \
    > /etc/apk/repositories
fi

apk add --no-cache \
  ca-certificates \
  curl \
  jq \
  python3 \
  unzip \
  bind-tools \
  logrotate \
  openssh \
  flock

if [ -f /etc/ssh/sshd_config ]; then
  if grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    mkdir -p /etc/ssh/sshd_config.d
    rm -f /etc/ssh/sshd_config.d/99-mosdns-pve.conf
    cat > /etc/ssh/sshd_config.d/00-mosdns-pve.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
  else
    sed -i -E \
      -e '/^[[:space:]#]*PasswordAuthentication([[:space:]]|$)/d' \
      -e '/^[[:space:]#]*KbdInteractiveAuthentication([[:space:]]|$)/d' \
      -e '/^[[:space:]#]*ChallengeResponseAuthentication([[:space:]]|$)/d' \
      -e '/^[[:space:]#]*PermitRootLogin([[:space:]]|$)/d' \
      /etc/ssh/sshd_config
    tmp_sshd=$(mktemp)
    {
      printf '%s\n' \
        'PasswordAuthentication no' \
        'KbdInteractiveAuthentication no' \
        'PermitRootLogin prohibit-password'
      cat /etc/ssh/sshd_config
    } > "$tmp_sshd"
    mv -f "$tmp_sshd" /etc/ssh/sshd_config
    chmod 0644 /etc/ssh/sshd_config
  fi
  if command -v sshd >/dev/null 2>&1; then
    # В чистом Alpine ключи узла ещё не созданы. -A сохраняет существующие ключи.
    ssh-keygen -A
    sshd -t
    effective=$(sshd -T)
    printf '%s\n' "$effective" | grep -Fixq 'passwordauthentication no' \
      || { echo "ОШИБКА: sshd не отключил PasswordAuthentication" >&2; exit 1; }
    printf '%s\n' "$effective" | grep -Fixq 'kbdinteractiveauthentication no' \
      || { echo "ОШИБКА: sshd не отключил KbdInteractiveAuthentication" >&2; exit 1; }
    printf '%s\n' "$effective" | grep -Eiq '^permitrootlogin (without-password|prohibit-password)$' \
      || { echo "ОШИБКА: sshd не ограничил PermitRootLogin" >&2; exit 1; }
  fi
fi

if [ -x /etc/init.d/sshd ]; then
  rc-update add sshd default
  rc-service sshd restart
elif [ -x /etc/init.d/dropbear ]; then
  rc-update add dropbear default
  rc-service dropbear restart
else
  echo "ПРЕДУПРЕЖДЕНИЕ: служба ssh не найдена" >&2
fi
