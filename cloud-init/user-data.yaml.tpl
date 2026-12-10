#cloud-config
# Шаблон cloud-init user-data для VM с mosdns (Alpine Linux, nocloud, Proxmox VE).
# Значения @@...@@ и раздел write_files подставляет lib/render-user-data.sh.
# Секретов здесь нет: только публичный SSH-ключ.

hostname: @@HOSTNAME@@
preserve_hostname: false
ssh_pwauth: false
disable_root: true

# Публичный ключ добавляется пользователю по умолчанию (alpine); вход по паролю выключен.
ssh_authorized_keys:
  - '@@SSH_PUBKEY@@'

# Alpine 3.25 кладёт помощник вывода SSH-отпечатков в /usr/libexec.
# Cloud-init может искать его в /usr/lib ещё до исправления пакета Alpine.
bootcmd:
  - |
    helper=/usr/libexec/cloud-init/write-ssh-key-fingerprints
    expected=/usr/lib/cloud-init/write-ssh-key-fingerprints
    if [ -x "$helper" ] && [ ! -e "$expected" ] && [ ! -L "$expected" ]; then
      mkdir -p /usr/lib/cloud-init && ln -s "$helper" "$expected"
    fi

# На Alpine статическая сеть NoCloud может оставить /etc/resolv.conf пустым.
# Модуль resolv_conf отрабатывает до установки пакетов.
manage_resolv_conf: true
resolv_conf:
  nameservers:
    - '@@VM_NAMESERVER@@'
@@RESOLV_SEARCH_DOMAINS@@

package_update: true
package_upgrade: false
packages:
  - ca-certificates
  - curl
  - jq
  - python3
  - flock
  - unzip
  - bind-tools
  - chrony
  - qemu-guest-agent
  - logrotate
  - cloud-utils-growpart
  - e2fsprogs-extra
@@MCP_PACKAGES@@

growpart:
  mode: auto
  devices: ["/"]
resize_rootfs: true

write_files:
@@WRITE_FILES@@

# Сбой первого запуска DNS должен остановить скрипт до установки агента Zabbix.
runcmd:
  - set -e
  - [ /usr/local/sbin/mosdns-firstboot, "@@MOSDNS_VERSION@@" ]
@@ZABBIX_RUNCMD@@
@@MCP_RUNCMD@@

final_message: "cloud-init завершён за $UPTIME секунд; журнал mosdns: /var/log/mosdns-firstboot.log"
