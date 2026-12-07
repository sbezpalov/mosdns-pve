# Установщик mosdns-pve для Windows

`Install-MosdnsPve.ps1` запускается на Windows (Windows PowerShell 5.1 или PowerShell 7) и по SSH разворачивает mosdns на узле Proxmox VE. Сборку шаблона и cloud-init он не повторяет: вызывает скрипты комплекта.

## Какой режим выбрать

Параметр `-Mode Lxc`, `-Mode Vm` или `-Mode Upgrade`. Без него скрипт спрашивает номер.

1. **Lxc** — непривилегированный контейнер Alpine. Меньше ресурсов и быстрее старт, чем VM. Рассчитан на Proxmox VE 9.2.32: другая версия даёт предупреждение, не ошибку. Сеть по возможности macvlan на физическом интерфейсе, иначе обычный veth в мост.
2. **Vm** — виртуальная машина Alpine через `build-template.sh` и `deploy-clone.sh` (`qm`, cloud-init, гостевой агент). Шаблон можно клонировать ещё раз. Этот режим — если нужна отдельная VM, а не контейнер.
3. **Upgrade** — безопасное in-place обновление комплекта на уже развёрнутой VM или LXC по SSH. Локальный комплект упаковывается в `.tar.gz` (или берётся готовый архив из `-KitArchive`), проверяется SHA-256 на Windows и на самой VM/LXC, после чего запускается `vm/upgrade-kit.sh` (`mosdns-upgrade`) с сохранением пользовательских конфигов и автоматическим откатом при сбое.

### Режим `Upgrade`

Для обновления укажите адрес развёрнутой VM или контейнера в `-TargetHost` (или `-PveHost`). Логин по умолчанию — `alpine` (для VM; для LXC укажите `-User root`), повышение прав — `doas -n`, `sudo -n` или прямой вход `root`.

Гость проверяет SHA-256 приватной временной копии полученного архива, распаковывает её и применяет обновление из распакованного каталога.

Дополнительные параметры режима:

- `-KitArchive` и `-KitSha256` — передать готовый архив комплекта `.tar.gz` и ожидаемый SHA-256 вместо упаковки текущего репозитория (Windows `tar.exe --format ustar`).
- `-KeepConfig` — не обновлять `/etc/mosdns/config.yaml`.
- `-WithZabbix` — обновить также хелперы Zabbix (иначе они обновляются только если уже установлены).
- `-NoRestart` — не перезапускать службу после обновления.
- `-DryRun` — показать локальный план и ничего не отправлять по SSH; `-RemoteDryRun` — передать архив на VM/LXC и выполнить `mosdns-upgrade --dry-run` без изменения файлов.

## macvlan

В `/etc/pve/lxc/<id>.conf` добавляются строки `lxc.net.0.type: macvlan`, `lxc.net.0.macvlan.mode: bridge` и `lxc.sysctl.net.ipv4.ip_unprivileged_port_start: 53`. Родитель — физический интерфейс (при заданном `-Vlan` — субинтерфейс `<parent>.<vlan>`), не мост `vmbr`. Контейнер получает свой MAC и статический IP в том же сегменте L2, а `/etc/network/.pve-ignore.interfaces` сохраняет ручной `/etc/network/interfaces` при перезапусках контейнера.

Что из этого следует:

- Узел Proxmox не видит контейнер через этот интерфейс: ядро не возвращает кадры macvlan обратно на хост. `dig` и `ssh` с самой ноды на IP контейнера обычно не работают. С другой машины в LAN — работают. С ноды контейнер обслуживается командой `pct exec`.
- Контейнер не достучится до IP хоста на этом же физическом интерфейсе.
- Если задан `-Vlan`, а субинтерфейса `<parent>.<vlan>` на хосте нет, либо интерфейс не найден или пробный macvlan не создаётся, установщик переходит на veth в указанный мост и пишет предупреждение.
- При проверке macvlan установщик удаляет временный интерфейс, созданный этим запуском. При сбое первичной настройки он выводит журнал запущенного им контейнера.
- Проверка DNS при macvlan выполняется из контейнера. Недоступность с ноды в этом случае — предупреждение, если из контейнера DNS отвечает.

Вход в контейнер: `root` по публичному ключу, пароль SSH выключен. В VM пользователь по-прежнему `alpine`.
На чистом Alpine установщик создаёт ключи узла перед проверкой `sshd`. Повторная подготовка сохраняет существующие ключи.
Для `-Mode Lxc` параметр `-Storage` указывает активное хранилище с типом `rootdir`, а `-Vztmpl` — с типом `vztmpl`.
Автозапуск LXC включается после успешного `mosdns-firstboot`. При сбое контейнер остаётся доступен для диагностики с выключенным автозапуском.

## Пароль узла

Отдельного параметра пароля нет. Скрипт спрашивает его через `Read-Host -AsSecureString`. Пароль не попадает в командную строку, историю PSReadLine, журнал и файлы на диске. Скрипт сам транскрипт не включает. После сессии строка очищается.

Предпочтительно поставить модуль Posh-SSH:

```powershell
Install-Module Posh-SSH -Scope CurrentUser
```

Без модуля используются `ssh` и `scp`. Тогда нужен `-KeyFile`, либо пароль каждый раз спрашивает сам клиент ssh. Неинтерактивный запуск без ключа и без Posh-SSH останавливается.

При первом подключении новый ключ узла принимается один раз (`AcceptKey` у Posh-SSH, `StrictHostKeyChecking=accept-new` у OpenSSH).

## Примеры

Интерактивно:

```powershell
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1
```

Контейнер по ключу:

```powershell
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1 `
  -Mode Lxc -PveHost 10.0.0.2 -KeyFile $env:USERPROFILE\.ssh\id_ed25519 `
  -Vmid 153 -VmPublicKey $env:USERPROFILE\.ssh\id_ed25519.pub `
  -ParentNic nic0
```

Виртуальная машина, только план, без узла:

```powershell
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1 `
  -Mode Vm -DryRun -PveHost 10.0.0.2 -TemplateVmid 9053 -Vmid 153 `
  -VmPublicKey $env:USERPROFILE\.ssh\id_ed25519.pub
```

Обновить существующую VM (`alpine@10.10.10.53`) и LXC (`root@10.10.10.54`) по ключу:

```powershell
# Сначала проверить план на самой VM (ничего не меняет):
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1 `
  -Mode Upgrade -TargetHost 10.10.10.53 -KeyFile $env:USERPROFILE\.ssh\id_ed25519 -RemoteDryRun

# Применить обновление на VM (пользователь alpine + doas -n):
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1 `
  -Mode Upgrade -TargetHost 10.10.10.53 -KeyFile $env:USERPROFILE\.ssh\id_ed25519

# Применить обновление на LXC (пользователь root) с сохранением config.yaml:
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1 `
  -Mode Upgrade -TargetHost 10.10.10.54 -User root -KeyFile $env:USERPROFILE\.ssh\id_ed25519 -KeepConfig
```

`-WhatIf` делает то же, что `-DryRun`: файлы на узел не копируются.

Если шаблон VM с этим VMID уже есть, скрипт спрашивает, пропустить ли сборку. `-Force` пропускает вопрос и использует существующий шаблон. Удалять VM и контейнер скрипт не будет.

Значения по умолчанию берутся из `params.env.example`: хранилище `local-lvm`, snippets и шаблоны LXC `local` (для LXC у хранилища должен быть тип `vztmpl`), мост `vmbr0`, адрес `10.10.10.53/24`, шлюз `10.10.10.1`, локальные DNS `77.88.8.8 77.88.8.1`. Свой DNS провайдера можно поставить в `-LocalDns` первым в списке. Имя узла и PTR-сети по умолчанию — `VM_HOSTNAME` и `PTR_NETS` из того же файла; переопределяются параметрами `-Hostname` и `-PtrNets` (например, `-Hostname mosdns-1 -PtrNets '172.16.50.0/24'`).

В конце печатается таблица: идентификатор, IP, порт DNS 53, API `127.0.0.1:9099` (только внутри VM или контейнера) и статус каждой проверки. При ошибке код выхода ненулевой.
Проверка API обращается к loopback без прокси и ищет метрику `mosdns_` в полном ответе.

У каждого развёртывания свой каталог `/root/mosdns-pve-install-<время>-<идентификатор>`. Уже занятый каталог сохраняется. В `params.env` пароля нет, права файла `600`.

Режим Vm проверен на настоящем узле Proxmox VE 9.2.32 (2026-12-05): шаблон, клон, cloud-init и все проверки DNS/API прошли. Режим Lxc проверен с подставными командами PVE, а запуск SSH и вход по ключу проверены в изолированном Alpine/OpenRC. Развёртывание LXC на настоящем PVE ещё предстоит проверить. В CI входят разбор PowerShell, `-DryRun`, `shellcheck`/`sh -n`, офлайн-тесты удалённых скриптов и подготовка SSH на чистом Alpine.
