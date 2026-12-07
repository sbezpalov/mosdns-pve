# mosdns-pve — DNS-маршрутизатор mosdns в мини-VM на Proxmox VE

[![Checks](https://github.com/sbezpalov/mosdns-pve/actions/workflows/checks.yml/badge.svg)](https://github.com/sbezpalov/mosdns-pve/actions/workflows/checks.yml)
[![Release](https://github.com/sbezpalov/mosdns-pve/actions/workflows/release.yml/badge.svg)](https://github.com/sbezpalov/mosdns-pve/releases)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)

Комплект разворачивает на Proxmox VE минимальную VM (Alpine Linux + cloud-init, 1 vCPU, 512 МБ, диск 2 ГБ)
с DNS-сервером [mosdns v5](https://github.com/IrineSistiana/mosdns) для домашней сети и умного дома.
По умолчанию рассчитан на сегмент `10.10.10.0/24` (Wiren Board `10.10.10.2`, Home Assistant `10.10.10.3`,
хабы Aqara и Zigbee-устройства); все адреса вынесены в параметры.

Что делает DNS-маршрутизатор:

- отвечает сам на локальную зону `home.arpa` (`wb.home.arpa`, `ha.home.arpa`, …) и на обратные запросы (PTR) для `10.10.10.0/24`;
- блокирует рекламу и трекеры по спискам, при этом не ломает облака Aqara/Xiaomi, Tuya, Apple Home/iCloud, Wiren Board и NTP (белый список);
- российские домены (список v2fly `category-ru`) отправляет локальным резолверам (DNS провайдера, `77.88.8.8`), остальные — по DoH/DoT
  на `1.1.1.1` и `9.9.9.9` с запасным вариантом; ECS выключен;
- кеширует ответы (lazy cache: при недоступности апстрима отдаётся устаревший ответ, минимальный TTL 60 с);
- сам обновляет списки раз в сутки с проверкой и откатом.

## Архитектура

```mermaid
flowchart LR
    C["Клиенты LAN<br/>телефоны, ПК, ТВ"] -->|"DNS 53 udp+tcp"| M
    S["Умный дом<br/>WB, HA, Aqara"] -->|"DNS 53 (по желанию)"| M
    subgraph VM["VM mosdns 10.10.10.53"]
        M["mosdns<br/>ACL, кеш, маршрутизация"]
        M --> H["home.arpa и PTR<br/>отвечает локально"]
        M --> B["блок-лист<br/>рекламы и трекеров"]
        M --> R{"домен из<br/>category-ru?"}
    end
    R -->|да| L["Локальные резолверы<br/>DNS провайдера, 77.88.8.8"]
    R -->|нет| F["DoH/DoT<br/>1.1.1.1 и 9.9.9.9"]
    F -.->|"ответ в РФ (geoip RU)<br/>перепроверка"| L
    HA["Home Assistant"] -.->|"MQTT по IP 10.10.10.2:1883<br/>без DNS"| WB["Wiren Board"]
```

Порядок обработки запроса в `config.yaml`:

1. ACL по `lan-clients.txt` (чужим клиентам — `REFUSED`).
2. PTR: адреса из `ptr-nets.txt` отвечаются локально; при промахе в зоне из `ad-zones.txt` запрос уходит AD DNS;
   прочие частные сети уходят локальным резолверам.
3. Локальная зона: неизвестное имя A — `NXDOMAIN`, прочие типы записей для известного имени — пустой `NOERROR`.
4. Политика AAAA (по флагу `BLOCK_AAAA`).
5. Блокировка: `force-block.txt` всегда побеждает; иначе `lists/threat-domains.txt` (опциональные фиды безопасности) и `ads-domains.txt`,
   если имени нет в `allow-domains.txt`.
6. Зоны из `ad-zones.txt` (например, домен Active Directory и его обратные зоны) пересылаются напрямую на AD DNS
   из `conf.d/forward-ad.yaml`. Пустой список выключает пересылку. Наружу эти имена не уходят.
7. Кеш ответов обычных апстримов.
8. Домены из `ru-domains.txt` — `fallback`: сначала локальные резолверы (ответы с частными/loopback-адресами отбрасываются как заглушки),
   при ошибке — зарубежные.
9. Остальные — зарубежные. DoH Cloudflare и Quad9 опрашиваются параллельно. При таймауте или ошибке DNS, например `SERVFAIL` или `REFUSED`, включается резервный DoT. Ответы `NXDOMAIN` и пустой `NOERROR` возвращаются клиенту.
10. Если зарубежный ответ попал в диапазоны России (`geoip-ru.txt`), домен перепроверяется у локального резолвера
    (CDN и геозависимые сервисы отдают российским клиентам «свои» адреса); при неудаче остаётся исходный ответ.
11. TTL нового ответа обычного апстрима ограничивается диапазоном 60–86400 с.
12. Опционально: если IP в новом или кешированном ответе входит в `lists/threat-ips.txt` и имени нет в `allow-domains.txt`, отдаётся `NXDOMAIN`.

## Состав комплекта

```
build-template.sh        создать шаблон VM на хосте PVE
deploy-clone.sh          клонировать шаблон и запустить VM
params.env.example       все параметры (копия -> params.env)
config.yaml              конфигурация mosdns v5
mosdns/                  файлы, которые попадают в /etc/mosdns на VM
  conf.d/                forward-local, forward-foreign, forward-ad (условная пересылка), политика AAAA
  hosts-home.txt         локальные имена (wb, ha, ...)
  ad-zones.txt           зоны условной пересылки на AD DNS (пусто = выключено)
  allow-domains.txt      белый список (Aqara, Xiaomi, Tuya, Apple, WB, NTP)
  force-block.txt        домены, которые блокируются всегда
  extra-block.txt, extra-ru.txt   ваши добавки
  lan-clients.txt, ptr-nets.txt, private-nets.txt, bogus-ips.txt, local-zones.txt
  update-lists.conf      переопределения для обновления списков
  lists/                 начальные списки (заполняются при первом запуске)
update-lists.sh          обновление списков -> /usr/local/sbin/mosdns-update-lists
cloud-init/user-data.yaml.tpl   шаблон cloud-init
lib/                     общие функции и генератор user-data (на хосте PVE)
vm/                      скрипты и службы, ставящиеся на VM (OpenRC, cron, logrotate, mosdns-ctl, mosdns-upgrade)
installer/               установщик для Windows (PowerShell 5.1/7) для режимов VM и LXC (см. installer/README.md)
mcp/                     MCP-сервер на Go для OpenClaw (см. mcp/README.md)
zabbix/                  Zabbix Agent 2: drop-in, скрипт метрик, шаблон 7.0 (см. zabbix/README.md)
docker/                  необязательный вариант без VM: образ, compose macvlan/bridge (см. docker/README.md)
docs/                    планы (roadmap) и архитектурные решения (ADR)
tests/                   офлайн-тесты и DNS-тест (см. «Проверки при разработке»)
tests/local-test.sh      локальный прогон конфигурации с настоящим mosdns (без PVE)
.github/workflows/checks.yml     CI: shellcheck, офлайн-тесты, DNS-тест на mosdns v5.3.4
.pre-commit-config.yaml  локальные проверки (shellcheck, yamllint), повторяют CI
```

## Документы проекта

| Файл | Что внутри |
|---|---|
| [`AGENTS.md`](AGENTS.md) | правила проекта для людей и ИИ-ассистентов: стек, структура, статус, проверки, запреты |
| [`SECURITY.md`](SECURITY.md) | границы развёртывания: API `9099` без аутентификации, порт 53, SSH, секреты |
| [`CHANGELOG.md`](CHANGELOG.md) | история версий |
| [`.ai/README.md`](.ai/README.md) | слой для ИИ-инструментов (Cursor, Claude, Gemini, Copilot) и индекс артефактов |
| [`docs/roadmap.md`](docs/roadmap.md) | порядок работ: MCP, Zabbix Agent 2, Docker Compose и развёртывание VM на PVE 9.2.32/9.2.24 |
| [`docs/adr/0001-mcp-api-auth-and-tls.md`](docs/adr/0001-mcp-api-auth-and-tls.md) | принятое решение: авторизация на уровне MCP и TLS для удалённого OpenClaw |
| [`installer/README.md`](installer/README.md) | Установщик для Windows (PowerShell 5.1 и 7): режимы VM и LXC, параметры и диагностика |
| [`mcp/README.md`](mcp/README.md) | MCP-сервер для OpenClaw: инструменты, установка на гостевую Alpine, ACL, токен и TLS |
| [`zabbix/README.md`](zabbix/README.md) | Zabbix Agent 2: метрики хоста и API mosdns, установка на Alpine, шаблон, макросы, триггеры |
| [`docker/README.md`](docker/README.md) | Необязательный Docker: образ Alpine, macvlan или bridge, тома, API только на loopback |

## Планы

Порядок работ — в [`docs/roadmap.md`](docs/roadmap.md):

1. Мониторинг Zabbix Agent 2 (метрики хоста, сокет Docker, API mosdns) — реализован в [`zabbix/README.md`](zabbix/README.md), импорт шаблона 7.0 и активные проверки подтверждены в живом Zabbix 8.0.
2. Вариант развёртывания Docker через compose-файл — реализован в [`docker/README.md`](docker/README.md). Основной путь по-прежнему VM.
3. Развёртывание на PVE 9.2.32/9.2.24 установщиком [`installer/Install-MosdnsPve.ps1`](installer/Install-MosdnsPve.ps1) — подтверждено в режиме Vm; прогон режима Lxc на живом узле ещё не делался.

MCP-сервер для OpenClaw реализован и слит в main: [`mcp/README.md`](mcp/README.md).
Граница доступа принята и не менялась:
[`docs/adr/0001-mcp-api-auth-and-tls.md`](docs/adr/0001-mcp-api-auth-and-tls.md).

## Docker

Необязательный запуск без VM: образ Alpine 3.25.0 с mosdns v5.3.4, сеть macvlan (свой адрес в LAN) или запасной bridge.
API `9099` слушает только `127.0.0.1` внутри контейнера и в compose не публикуется. С macvlan хост до контейнера напрямую не ходит;
метрики смотрят через `docker exec`. Сборка, параметры и тома — в [`docker/README.md`](docker/README.md).
Команда `./docker/mosdns-docker.sh config` проверяет итоговую конфигурацию через Docker Compose при выключенном движке Docker.
`MOSDNS_DOCKER_DATA` задаёт каталог томов. Относительный путь отсчитывается от рабочего каталога и сохраняет пробелы, апострофы и знаки `$`.
После подготовки томов `tini` и служба работают под пользователем `mosdns`. Сигнал остановки передаётся службе с тем же UID.
При повторном запуске Docker пропускает закрытые каталоги, уже принадлежащие `mosdns`, и передаёт службе новые файлы из доступных каталогов томов.

## Мониторинг

Zabbix Agent 2 на госте читает Prometheus mosdns с `127.0.0.1:9099` и не публикует этот порт.
Проверка готовности требует хотя бы один корректный ряд `mosdns_` в `/metrics`.
Установка, drop-in, импорт шаблона, макросы и триггеры — в [`zabbix/README.md`](zabbix/README.md).
В user-data агент попадает только при `INSTALL_ZABBIX_AGENT=yes` в `params.env`.

## Развёртывание на Proxmox VE

Установщик для Windows (PowerShell): [installer/README.md](installer/README.md).
Для режима LXC у хранилища корневого тома должен быть тип `rootdir`, у хранилища шаблонов — `vztmpl`.
При первом запуске LXC установщик создаёт недостающие ключи SSH-сервера и проверяет его конфигурацию.
Автозапуск LXC включается после успешной первичной настройки mosdns.

Требуется: PVE 8.x или новее (нужны `qm`, `pvesm`, `import-from`), root на хосте, выход хоста в интернет
(образ Alpine с `dl-cdn.alpinelinux.org`), VM выходит в интернет через шлюз (GitHub, зеркала Alpine).

1. **Скопируйте комплект на хост PVE** и распакуйте:

   ```sh
   scp mosdns-pve.tar.gz root@PVE_HOST:/root/
   ssh root@PVE_HOST 'tar xzf mosdns-pve.tar.gz && cd mosdns-pve && cp params.env.example params.env'
   ```

2. **Включите тип содержимого `snippets`** в хранилище для user-data (по умолчанию `local`):

   ```sh
   pvesm set local --content iso,vztmpl,backup,snippets
   ```

   Команду `pvesm set` задавайте с полным списком типов, который уже включён у вас (`pvesm status`, `cat /etc/pve/storage.cfg`),
   добавив к нему `snippets`, иначе остальные типы отключатся.

3. **Отредактируйте `params.env`.** Файл состоит из строк `KEY=VALUE` и комментариев с `#`.
   Значения с пробелами заключайте в кавычки. Пути указывайте явно, включая домашний каталог.
   Приоритет у флагов командной строки, затем у переменных окружения, файла и встроенных значений.

   | Параметр | Что подставить |
   |---|---|
   | `SSH_PUBKEY_FILE` | путь к *публичному* ключу администратора на хосте PVE (вместо `/root/.ssh/CHANGE_ME.pub`) |
   | `STORAGE` | хранилище для дисков (`pvesm status`), например `local-lvm` |
   | `SNIPPET_STORAGE` | хранилище с типом `snippets` |
   | `BRIDGE`, `VLAN_TAG` | мост и номер VLAN сегмента умного дома (пусто — без VLAN) |
   | `VMID` | свободный номер для шаблона (по умолчанию 9053) |
   | `VM_IP`, `VM_CIDR`, `GATEWAY` | адрес, маска и шлюз VM (по умолчанию `10.10.10.53/24`, `10.10.10.1`) |
   | `VM_NAMESERVER`, `SEARCH_DOMAIN` | резолвер самой VM и поисковые домены. Cloud-init записывает их в `/etc/resolv.conf` до установки пакетов |
   | `LOCAL_DNS` | DNS вашего провайдера и/или `77.88.8.8 77.88.8.1` — локальные резолверы для российских доменов |
   | `PTR_NETS` | сети, обратные запросы которых отвечает mosdns |

   Также заполните `mosdns/hosts-home.txt` (раскомментируйте хабы Aqara и впишите их адреса).
   Укажите разрешённые клиентские подсети в `mosdns/lan-clients.txt`. Начальный список включает стандартные частные
   сети и loopback. Записи loopback нужны для локальной проверки службы.
   Ключ — только путь; сам файл ключа в комплект не копируется, в user-data попадает только публичная часть.

4. **Создайте шаблон:**

   ```sh
   cd /root/mosdns-pve
   ./build-template.sh --dry-run   # проверить параметры и показать команды qm без сети и записи сниппета
   ./build-template.sh
   ```

   Скрипт скачивает последний стабильный cloud-образ Alpine (`cloudinit`, nocloud, x86_64), сверяет sha512,
   создаёт VM (1 vCPU, 512 МБ, диск 2 ГБ virtio, сеть virtio, cloud-init диск, guest agent) и превращает её в шаблон.
   Сниппет шаблона публикуется после подготовки диска и привода cloud-init.
   Любой параметр можно переопределить флагом, например `--vmid 9053 --storage local-lvm --bridge vmbr0 --vlan 10 --ip 10.10.10.53 --gw 10.10.10.1 --ssh-key-file /root/.ssh/admin.pub`.

5. **Разверните VM из шаблона:**

   ```sh
   ./deploy-clone.sh --vmid 153 --name mosdns --ip 10.10.10.53 --gw 10.10.10.1 --start
   ```

   Для клона заранее проверяется хранилище snippets и собирается собственный user-data. После успешного клонирования скрипт публикует его как `mosdns-user-data-153.yaml` и задаёт IP, шлюз и DNS.
   Автозапуск включается после настройки VM и, при `--start`, после успешного `qm start`. Флаг `--defer-onboot` оставляет автозапуск выключенным до проверки гостя и отдельной команды `qm set 153 --onboot 1`.
   Явные параметры `BRIDGE` и `VLAN_TAG` или флаги `--bridge` и `--vlan` меняют соответствующие свойства сетевой карты.
   Пустой VLAN удаляет тег. `--dry-run` проверяет параметры и показывает план без записи сниппета.

6. **Дождитесь первого запуска.** На VM выполните `cloud-init status --wait --long`, затем
   `doas rc-service mosdns status` и `doas rc-service crond status`. Проверьте DNS из клиентской сети (см. раздел «Проверка»).
   После установки пакетов DNS запускается со стартовыми списками. Служба отвечает, пока обновлятор скачивает новые списки.
   Журнал первого запуска на VM: `/var/log/mosdns-firstboot.log`. Сообщение `failed to load cache dump` при самом первом старте — штатное
   (файла кеша ещё нет).

Администрирование: `ssh alpine@10.10.10.53` — пользователь по умолчанию в cloud-образе Alpine, ему добавляется ваш публичный ключ; вход по паролю отключён.
Команды `mosdns-ctl`, `mosdns-install`, `mosdns-update-lists` выполняются от root (в образе Alpine для этого обычно используется `doas`:
`doas mosdns-ctl status`). Привилегии пользователя `alpine` задаёт сам образ; проверьте их один раз после первого запуска (см. «Ограничения»).

## Настройка DHCP

На роутере (или DHCP-сервере) для сегмента умного дома и обычной сети задайте:

- option 6 (DNS servers): `10.10.10.53`;
- option 15 (domain name) / search domain: `home.arpa`.

Запасной DNS в option 6 лучше не добавлять, пока не поднят второй mosdns: клиенты будут обращаться к нему вперемешку с основным, и
блокировки/локальные имена станут работать нестабильно. Если нужна отказоустойчивость — разверните вторую VM (`--vmid 154 --ip 10.10.10.54`) и укажите оба адреса.

**Home Assistant и Wiren Board можно оставить на прямых адресах.** Интеграции и MQTT продолжают ходить по IP
(`10.10.10.2:1883`); DNS-имена `wb.home.arpa`, `ha.home.arpa` нужны людям, дашбордам и скриптам. Даже при остановке mosdns
автоматика умного дома не зависит от него. Сами HA и WB можно перевести на `10.10.10.53` позже, когда убедитесь в стабильной работе
(для WB нужен NTP — серверы NTP входят в белый список).

HTTP API на порту `9099` по умолчанию слушает `127.0.0.1` внутри VM. Для доступа с админского компьютера используйте
`ssh -N -L 127.0.0.1:9099:127.0.0.1:9099 alpine@10.10.10.53` и обращайтесь к `http://127.0.0.1:9099/metrics`.
На ранее развёрнутых VM установите `http: "127.0.0.1:9099"` в секции `api` файла `/etc/mosdns/config.yaml`
и выполните `mosdns-ctl reload`.

## Проверка

С любого компьютера в LAN (замените адрес при необходимости):

```sh
dig @10.10.10.53 wb.home.arpa +short            # 10.10.10.2
dig @10.10.10.53 ha.home.arpa +short            # 10.10.10.3
dig @10.10.10.53 -x 10.10.10.3 +short          # ha.home.arpa.
dig @10.10.10.53 nonexistent.home.arpa          # status: NXDOMAIN
dig @10.10.10.53 ya.ru +short                   # российский домен, через локальные резолверы
dig @10.10.10.53 example.com +short             # зарубежный, через DoH
dig @10.10.10.53 doubleclick.net +short         # status: NXDOMAIN (заблокирован)
nslookup wb.home.arpa 10.10.10.53
```

Имя в PTR-ответе — первое имя для IP из `hosts-home.txt` (для `10.10.10.3` это `ha.home.arpa`).

На самой VM:

```sh
mosdns-ctl status        # версия, состояние службы, возраст и размеры списков
mosdns-ctl test          # контрольные запросы
mosdns-ctl check         # пробный запуск текущей конфигурации на 127.0.0.1:15353
curl -s http://127.0.0.1:9099/metrics | head
```

Подбор белого списка: если устройство перестало работать, включите журнал запросов `mosdns-ctl querylog on`, повторите действие,
посмотрите `/var/log/mosdns/mosdns.log` (строки вида `q {"qname": "...", "rcode": ...}`), добавьте нужный домен в
`/etc/mosdns/allow-domains.txt` (или в `extra-ru.txt`, если он должен резолвиться локально), выполните `mosdns-ctl reload`,
затем отключите журнал: `mosdns-ctl querylog off`.

## Управление

| Задача | Команда на VM |
|---|---|
| Добавить локальное имя | править `/etc/mosdns/hosts-home.txt`, затем `mosdns-ctl reload` |
| Включить зону `.lan` | `mosdns-ctl lan on` (и раскомментированные строки `#lan:` в `hosts-home.txt`) |
| Не отвечать на AAAA | `mosdns-ctl aaaa block` (вернуть: `mosdns-ctl aaaa pass`) |
| Сбросить кеш | `mosdns-ctl flush` |
| Обновить списки сейчас | `mosdns-update-lists` (ежедневно само: `/etc/periodic/daily/mosdns-update-lists`, журнал `logread \| grep mosdns-update-lists`) |
| Добавить свой блок/RU-домен | `/etc/mosdns/extra-block.txt`, `/etc/mosdns/extra-ru.txt`, затем `mosdns-ctl reload` |
| Сменить зарубежные резолверы | `/etc/mosdns/conf.d/forward-foreign.yaml`, затем `mosdns-ctl reload` |
| Сменить локальные резолверы | `/etc/mosdns/conf.d/forward-local.yaml`, затем `mosdns-ctl reload` |

Команды `aaaa`, `lan` и `querylog` восстанавливают затронутые файлы, если проверка конфигурации,
перезапуск или контрольный запрос завершаются ошибкой. Для ручных правок сохраняйте копию файлов перед редактированием.

Обновление списков: скрипт скачивает geosite RU (v2fly `category-ru`), реклама (`category-ads-all` и AdGuard DNS filter), geoip RU и (если настроены в `update-lists.conf`) внешние фиды безопасности `threat-domains`/`threat-ips`;
читает категории v2fly из архива через Python 3 (до 32 МиБ после декомпрессии);
проверяет, что списки не пустые (пороги в `update-lists.conf`); запускает пробный экземпляр mosdns на копии конфигурации с новыми списками
(127.0.0.1:15353); только потом подменяет файлы атомарным `rename`, перезапускает службу и делает контрольный запрос.
При ошибке замены, перезапуска или контрольного запроса скрипт восстанавливает прежние списки и, если требовалось,
перезапускает службу с ними. Одновременные запуски обновлятора блокируются через `flock`.
Если процесс был принудительно завершён во время замены, предыдущий набор восстанавливается из `lists/.pending` при старте службы или перед следующей попыткой загрузки списков.
Zabbix определяет свежесть основных списков по последнему успешному запуску обновлятора, в том числе когда скачанные данные совпали с рабочими.
Кеш сохраняется в `/var/lib/mosdns/public-cache.dump` (он же `/etc/mosdns/state/public-cache.dump`). При запуске OpenRC или Docker сохранённые ответы загружаются, если не изменились основной конфиг, локальные и внешние апстримы, RU-списки, GeoIP RU и список подменных адресов. При первом запуске с этой схемой кеш заполняется заново.

## Фиды безопасности (Threat Intelligence)

По умолчанию внешние фиды безопасности **выключены** (в `mosdns/lists/threat-domains.txt` и `threat-ips.txt` лежат пустые заглушки). Подключение настраивается в `/etc/mosdns/update-lists.conf` (на VM или в томе Docker):

- **Доменные фиды (`THREAT_DOMAIN_URLS`)** — основной сценарий для DNS (фишинг, malware, C2): принимаются HTTPS-ссылки в форматах «домен на строку», `hosts` или AdGuard `||domain^`. Проверка идёт после `force-block.txt` и до кеша; `allow-domains.txt` защищает сервисы умного дома от ложных срабатываний.
- **IP-фиды (`THREAT_IP_URLS`)** — строго опционально (`resp_ip`): блокирует ответ внешнего апстрима, если возвращённый IP попал в `threat-ips.txt` (кроме доменов из `allow-domains.txt`). При загрузке `THREAT_IP_DROP_PRIVATE=yes` по умолчанию отбрасывает частные, loopback, link-local и CGNAT-диапазоны. Учитывайте риск shared hosting и CDN: один скомпрометированный IP может задеть другие сайты на том же сервере.
- **Подключение `hub.mscs.ru`:** сохраните выданный токен в `/etc/mosdns/threat-feed.token` с правами `0600` (только raw-токен, без `Bearer `) и раскомментируйте в `update-lists.conf`:
  ```sh
  THREAT_DOMAIN_URLS="https://hub.mscs.ru/feeds/domain-blocklist"
  THREAT_TOKEN_FILE="/etc/mosdns/threat-feed.token"
  # THREAT_IP_URLS="https://hub.mscs.ru/feeds/ip-blocklist"   # по желанию
  ```
- **Доверие TLS:** для `hub.mscs.ru` в комплект включён публичный корневой сертификат `INCO Enterprise Root` ([`vm/inco-enterprise-ca.pem`](vm/inco-enterprise-ca.pem)) с проверкой отпечатка SHA-256 (`e5a84476...`). Он добавляется только во временный бандл на время скачивания TI-фидов и не попадает в системное хранилище VM; для собственного CA можно указать `THREAT_CA_FILE`.
- **Изоляция сбоев:** недоступность TI-источника не срывает обновление базовых списков (`ru-domains`, `ads-domains`, `geoip-ru`). При сбое применяется последняя подтверждённая копия для тех же источников (до `THREAT_MAX_STALE_DAYS=7` суток). Новая копия сохраняется после успешной проверки DNS или повторной загрузки уже действующего набора. При ошибке конфигурации (`http://`, неверные права токена) кэш не применяется.
- Обработчик TI-фидов поддерживает пробелы в пути к каталогу конфигурации mosdns.

## Обновление mosdns и комплекта на VM

Обновить только бинарник `mosdns`:

```sh
mosdns-install            # последний стабильный v5.x
mosdns-install v5.3.4     # конкретная версия
```

Установщик берёт стабильный релиз v5 для вашей архитектуры и сверяет SHA-256 с `digest` из API GitHub.
Если релиз без `digest`, передайте проверенную сумму через `MOSDNS_SHA256`. Явный параметр `REQUIRE_SHA256=0`
разрешает установку без опубликованной суммы. При сбое перезапуска или контрольного DNS-запроса установщик возвращает
предыдущий бинарник. Обновления бинарника и списков используют общую блокировку обслуживания.

Чтобы обновить скрипты, шаблоны и `config.yaml` на уже развёрнутой VM без пересоздания клона:

```sh
# 1. Предварительный план (ничего не меняет)
mosdns-upgrade --from /root/mosdns-pve.tar.gz --sha256 <SHA256> --dry-run

# 2. Обновление (или из распакованного каталога комплекта: sh ./vm/upgrade-kit.sh --from .)
mosdns-upgrade --from /root/mosdns-pve.tar.gz --sha256 <SHA256>
```

`mosdns-upgrade` обновляет системные скрипты, сервисные файлы, политики и `config.yaml` (сохраняя текущие `listen`
серверов и `api.http: 127.0.0.1:9099`), добавляет недостающие новые файлы (`ad-zones.txt`, `forward-ad.yaml`,
`lists/threat-*.txt`), но **не перезаписывает** пользовательские `hosts-home.txt`, `allow-domains.txt`,
`force-block.txt`, `extra-*.txt`, `ad-zones.txt`, `update-lists.conf`, `forward-local.yaml`/`forward-foreign.yaml`,
токены и настройки Zabbix. План применения строится под общей блокировкой обслуживания. Предварительный
`--dry-run` показывает состояние файлов на момент запуска без захвата блокировки. Перед подменой скрипт
запускает пробный экземпляр на `127.0.0.1:15353`, а при ошибке перезапуска
или проверки DNS откатывает все изменения, включая сгенерированный PTR при первом добавлении `hosts-home.txt`.
Контрольные запросы после перезапуска и отката используют адрес и порт UDP из действующего `config.yaml`.
При обновлении из архива проверка SHA-256 и распаковка читают одну приватную временную копию.
При обновлении прежнего штатного `forward-foreign.yaml` скрипт сверяет его SHA-256 и применяет новую схему перехода на DoT. `--keep-config` сохраняет существующий файл.
Флаг `--keep-config` оставляет текущий `config.yaml` нетронутым;
`--with-zabbix` принудительно обновляет хелперы Zabbix (иначе — автоматически, если они уже стоят).

С Windows тот же шаг обновления на живой VM/LXC можно выполнить по SSH из установщика (`installer/README.md`):

```powershell
powershell -NoProfile -File .\installer\Install-MosdnsPve.ps1 `
  -Mode Upgrade -TargetHost 10.10.10.53 -KeyFile $env:USERPROFILE\.ssh\id_ed25519
```

## Откат

- **Списки:** предыдущие файлы хранятся в `/etc/mosdns/lists/.prev/` (скопируйте нужные файлы в `/etc/mosdns/lists/`, затем выполните `mosdns-ctl reload`);
  при неудачном обновлении скрипт откатывает их сам.
- **Версия mosdns:** `mosdns-install v5.x.y` предыдущей версии (или автоматический откат при неудаче).
- **Вся VM:** снимок PVE перед экспериментами (`qm snapshot 153 before-change`, откат `qm rollback 153 before-change`), либо пересоздание клона:
  `qm stop 153 && qm destroy 153 --purge`, затем `deploy-clone.sh` заново.
- **Вернуть сеть на прежний DNS:** в DHCP поставьте прежние DNS (option 6). Клиентам с прямыми адресами (HA, WB) ничего менять не нужно.

## Ресурсы

Измеренное на тестовом запуске с полными списками (около 199 тыс. доменов рекламы, 10,9 тыс. диапазонов geoip): около 85 МБ RSS у mosdns.
VM с 512 МБ памяти работает с запасом; диск 2 ГБ вмещает систему, списки, кеш и журналы (ротация включена, `logrotate`).
Нагрузка домашней сети на 1 vCPU пренебрежимо мала.

## Ограничения и что учесть

- **DNSSEC не проверяется** самим mosdns; полагайтесь на проверку у апстрима (Cloudflare/Quad9 проверяют).
- **DoH/DoT к `1.1.1.1` и `9.9.9.9` могут блокироваться** в российских сетях или у отдельных провайдеров. Тогда зарубежные домены будут
  отвечаться медленнее (ожидание таймаута) или не отвечать; смените серверы в `conf.d/forward-foreign.yaml` (другие DoH/DoT-провайдеры).
- **sysctl `net.ipv4.ip_unprivileged_port_start=53`** позволяет непривилегированному пользователю mosdns занять порт 53, но действует и на остальных
  пользователей VM. На VM кроме mosdns ничего не запущено.
- **Обновление списков перезапускает mosdns** (около секунды без ответов).
- **Белые списки собраны по публичным источникам** (документация и обсуждения Aqara, Xiaomi, Tuya, Apple); у конкретной прошивки могут быть
  дополнительные домены: используйте журнал запросов. Домены рекламы/телеметрии Apple из `force-block.txt` блокируются, даже если лежат внутри `apple.com`/`icloud.com`.
- **Локальные PTR только для IPv4**, для каждого адреса отдаётся первое имя из `hosts-home.txt`.
- **Правило «российский ответ → перепроверка»** сделано в одну сторону: зарубежный ответ с российским адресом проверяется локальным резолвером.
  Обратная проверка («локальный ответ вне РФ») не делается, потому что российские сервисы часто используют CDN за рубежом.
- **Сетевой интерфейс шаблона создаётся с `firewall=0`.** Если вы опираетесь на правила файрвола Proxmox VE на уровне VM (например,
  для ограничения доступа к портам `22`, `53` или `10050`), включите `firewall=1` на `net0` у развёрнутого клона.
- **Проверка на вашем стенде.** Импорт, выпуск шаблона, создание клона и формирование диска NoCloud проверяйте командами
  `qm` и `pvesm` на Proxmox VE. Проверьте доступность DNS-провайдера и DoH/DoT из сети клона.

## Проверки при разработке

GitHub Actions проверяет shell-скрипты, YAML-файлы, PowerShell-установщик, Go-модуль `mcp/`, запускает офлайн-тесты и прогоняет DNS на mosdns v5.3.4 с закреплённой SHA-256.
Задание Linux также собирает Docker-образ и проверяет DNS, изоляцию API, остановку и повторный запуск контейнера.
На Windows и macOS CI проверяет переносимые Python-тесты и MCP. На Windows CI дополнительно запускает установщик в Windows PowerShell 5.1 и PowerShell 7, на macOS включает детектор гонок Go.
Те же проверки можно запускать локально.

| Команда | Что проверяет |
|---|---|
| `bash tests/render-user-data-test.sh` | `--dry-run`, сборку и клонирование с подставными командами PVE, сверку SHA-512, настройки сети и cloud-init |
| `python3 -B tests/test_flatten_dlc.py` | Чтение архива v2fly, фильтрацию включений и обработку некорректных категорий |
| `python3 -B tests/test_threat_feeds.py` | Нормализация доменных/IP TI-фидов (`drop_private`), проверка URL/токена `0600` и пин `INCO Enterprise Root` |
| `bash tests/update-lists-test.sh` | Обновление списков с локальными источниками и откат при сбоях |
| `bash tests/install-mosdns-test.sh` | Проверку SHA-256, замену бинарника и откат с подставным OpenRC |
| `bash tests/mosdns-ctl-test.sh` | Переключатели конфигурации и восстановление прежних файлов |
| `bash tests/upgrade-kit-test.sh` | Обновление комплекта на VM (`mosdns-upgrade`), сохранение пользовательских конфигов и откат при сбоях |
| `bash tests/zabbix-metrics-test.sh` | Скрипт метрик Zabbix: loopback, фикстура `/metrics`, LLD, редирект, флаг user-data |
| `python3 -B tests/zabbix-template-test.py` | Шаблон Zabbix 7.0: yamllint, схема триггеров/расчётных элементов и имена рядов mosdns v5.3.4 |
| `bash tests/installer-remote-test.sh` | Удалённые скрипты установщика, включая тип хранилища LXC, очистку временных ресурсов и проверку метрик mosdns |
| `pwsh -NoProfile -File tests/installer-powershell-test.ps1` | Синтаксис, кодировку, `-DryRun`, SHA-256 и изоляцию временных каталогов установщика |
| `bash tests/docker-test.sh` | Рендеринг и итоговая конфигурация Compose. При доступном демоне проверяет образ, DNS из соседнего контейнера, API на loopback и подготовку SSH на чистом Alpine |
| `( cd mcp && gofmt -l . && go vet ./... && go test -race -count=1 ./... )` | Go-модуль MCP-сервера: форматирование, веттинг и все тесты с `-race` |
| `python3 -B tests/test_dns_offline.py /path/to/mosdns` | Реальный DNS по UDP/TCP, PTR, ACL, правила маршрутизации, блокировку, кеш и метрики с локальными апстримами |

Для офлайн-проверок под Linux нужны Bash, Python 3 (`PyYAML`), `shellcheck`, `yamllint`, `flock`, `jq`, `unzip`, а для `mcp/` — Go 1.25. На Windows DNS-тест можно
запускать напрямую с `mosdns.exe`, а shell-тесты запускать через Git Bash с `python3` и `jq` в PATH.
`MOSDNS_DOCKER_SMOKE=0` оставляет только проверки конфигурации. В CI `MOSDNS_DOCKER_SMOKE=1` требует доступные Docker Engine и Compose.
В Git Bash без `flock` тесты замен и отката используют подставную блокировку. Реальная блокировка проверяется под Linux.
Для `build-template.sh` на PVE и его офлайн-теста нужен Perl с модулем `JSON::PP`. Команда `perl -MJSON::PP -e 1` проверяет доступность модуля.

Для проверки интернет-источников, живых апстримов, журнала запросов и дополнительных сценариев используйте
`./tests/local-test.sh` на Linux. Дополнительно нужны `curl`, `dig` или `dnspython` и доступ в интернет.

На Alpine 3.25.0 в QEMU проверены SeaBIOS, статическая сеть NoCloud, вход по SSH и `doas`, установка `apk`, расширение
VirtIO-диска до 2 ГиБ, запуск mosdns и Guest Agent через OpenRC, обнаружение ежедневного задания и блокировка `flock`.
Локальные запросы UDP/TCP, PTR и блокировка работают с реальными списками. DNS отвечает и при задержке зеркала,
а после ошибки загрузки служба продолжает работать с прежними списками.

Развёртывание на настоящем узле Proxmox VE 9.2.32 подтверждено (2026-12-05): установщик в режиме Vm собрал шаблон
и клон, cloud-init завершился, проверки установщика и запросы из LAN (локальная зона, PTR, блокировка рекламы,
внешние имена через DoH, API только на `127.0.0.1:9099`) прошли.

## Участие и безопасность

Рекомендации по разработке и проверкам — в [CONTRIBUTING.md](CONTRIBUTING.md), политика безопасности — в [SECURITY.md](SECURITY.md).

## Лицензия

Проект распространяется под лицензией [Apache License 2.0](LICENSE).

Сам [mosdns](https://github.com/IrineSistiana/mosdns) является отдельным проектом под лицензией GNU GPL v3.0, не входит в состав этого репозитория и загружается напрямую из релизов апстрима при развёртывании или сборке образа.
