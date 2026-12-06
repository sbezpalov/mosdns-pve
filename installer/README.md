# Установщик mosdns-pve для Windows

`Install-MosdnsPve.ps1` запускается на Windows (Windows PowerShell 5.1 или PowerShell 7) и по SSH разворачивает mosdns на узле Proxmox VE. Сборку шаблона и cloud-init он не повторяет: вызывает скрипты комплекта.

## Какой режим выбрать

Параметр `-Mode Lxc` или `-Mode Vm`. Без него скрипт спрашивает номер.

1. **Lxc** — непривилегированный контейнер Alpine. Меньше ресурсов и быстрее старт, чем VM. Рассчитан на Proxmox VE 9.2.32: другая версия даёт предупреждение, не ошибку. Сеть по возможности macvlan на физическом интерфейсе, иначе обычный veth в мост.
2. **Vm** — виртуальная машина Alpine через `build-template.sh` и `deploy-clone.sh` (`qm`, cloud-init, гостевой агент). Шаблон можно клонировать ещё раз. Этот режим — если нужна отдельная VM, а не контейнер.

## macvlan

В `/etc/pve/lxc/<id>.conf` добавляются строки `lxc.net.0.type: macvlan`, `lxc.net.0.macvlan.mode: bridge` и `lxc.sysctl.net.ipv4.ip_unprivileged_port_start: 53`. Родитель — физический интерфейс (при заданном `-Vlan` — субинтерфейс `<parent>.<vlan>`), не мост `vmbr`. Контейнер получает свой MAC и статический IP в том же сегменте L2, а `/etc/network/.pve-ignore.interfaces` сохраняет ручной `/etc/network/interfaces` при перезапусках контейнера.

Что из этого следует:

- Узел Proxmox не видит контейнер через этот интерфейс: ядро не возвращает кадры macvlan обратно на хост. `dig` и `ssh` с самой ноды на IP контейнера обычно не работают. С другой машины в LAN — работают. С ноды контейнер обслуживается командой `pct exec`.
- Контейнер не достучится до IP хоста на этом же физическом интерфейсе.
- Если задан `-Vlan`, а субинтерфейса `<parent>.<vlan>` на хосте нет, либо интерфейс не найден или пробный macvlan не создаётся, установщик переходит на veth в указанный мост и пишет предупреждение.
- Проверка DNS при macvlan выполняется из контейнера. Недоступность с ноды в этом случае — предупреждение, если из контейнера DNS отвечает.

Вход в контейнер: `root` по публичному ключу, пароль SSH выключен. В VM пользователь по-прежнему `alpine`.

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

`-WhatIf` делает то же, что `-DryRun`: файлы на узел не копируются.

Если шаблон VM с этим VMID уже есть, скрипт спрашивает, пропустить ли сборку. `-Force` пропускает вопрос и использует существующий шаблон. Удалять VM и контейнер скрипт не будет.

Значения по умолчанию берутся из `params.env.example`: хранилище `local-lvm`, snippets и шаблоны LXC `local` (для LXC у хранилища должен быть тип `vztmpl`), мост `vmbr0`, адрес `10.10.10.53/24`, шлюз `10.10.10.1`, локальные DNS `77.88.8.8 77.88.8.1`. Свой DNS провайдера можно поставить в `-LocalDns` первым в списке. Имя узла и PTR-сети по умолчанию — `VM_HOSTNAME` и `PTR_NETS` из того же файла; переопределяются параметрами `-Hostname` и `-PtrNets` (например, `-Hostname mosdns-1 -PtrNets '172.16.50.0/24'`).

В конце печатается таблица: идентификатор, IP, порт DNS 53, API `127.0.0.1:9099` (только внутри VM или контейнера) и статус каждой проверки. При ошибке код выхода ненулевой.

Каталог на узле остаётся: `/root/mosdns-pve-install-<время>`. В `params.env` пароля нет, права файла `600`.

Режим Vm проверен на настоящем узле Proxmox VE 9.2.32 (2026-12-05): шаблон, клон, cloud-init и все проверки DNS/API прошли. Режим Lxc на настоящем узле ещё не запускался. В CI и локально проверяются разбор PowerShell, `-DryRun`, `shellcheck`/`sh -n` и офлайн-тесты удалённых скриптов (`tests/installer-remote-test.sh`).
