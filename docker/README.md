# Docker-вариант mosdns

Необязательный способ поднять тот же DNS-маршрутизатор без мини-VM: образ Alpine с mosdns v5.3.4,
конфигурация и списки из этого репозитория, обновление списков тем же `update-lists.sh`.
Для домашней сети комплекта основной путь по-прежнему VM на Proxmox VE (`README.md` в корне).

Образ не публикуется в реестр. Его собирают на хосте, где будет работать контейнер.

## Что внутри образа

| | |
|---|---|
| База | `alpine:3.25.0` с закреплённым дайджестом в `Dockerfile` |
| mosdns | v5.3.4, архив GitHub, SHA-256 в `docker/mosdns-v5.3.4.sha256` (amd64 и arm64) |
| Пользователь | `mosdns`, uid/gid `10053`. `tini` и процесс DNS работают от него |
| Capability | У процесса mosdns только `NET_BIND_SERVICE` (file capability на бинарнике, порт 53). Контейнеру дополнительно нужны `SETUID`, `SETGID` и `CHOWN`: entrypoint один раз выставляет владельца томов и переходит в `mosdns` |
| API | `127.0.0.1:9099` внутри контейнера. Порт не объявлен в `EXPOSE` и не публикуется |
| Скрипты | `mosdns-ctl`, `mosdns-update-lists`, `vm/common.sh`, `vm/flatten-dlc.py` |

`MOSDNS_VERSION` в `params.env` относится к установщику VM (`latest` или тег). Образ Docker всегда собирается с v5.3.4: другая версия не сойдётся с закреплённой суммой.

Режим `network_mode: host` в комплект не входит. На нём loopback контейнера совпадает с loopback хоста, и API без аутентификации видят все процессы хоста.

## Параметры

Тот же файл, что у VM:

```sh
cp params.env.example params.env
```

Секция Docker в `params.env.example` — в конце файла. Секретов в ней нет. Разбор строк тот же, что у `lib/host-common.sh`: без подстановок и без выполнения команд. Скрипт `docker/mosdns-docker.sh` читает файл и передаёт в Compose только нужные ключи (путь к SSH-ключу и параметры Proxmox в контейнер не попадают).

| Параметр | Роль в Docker |
|---|---|
| `VM_IP`, `VM_CIDR`, `GATEWAY` | Адрес контейнера в macvlan, его сеть и шлюз. Имена `dns.home.arpa` и `gw.home.arpa` в `hosts-home.txt` получают `VM_IP` и `GATEWAY` |
| `BRIDGE`, `VLAN_TAG` | Если `DOCKER_PARENT` пуст: родитель macvlan — `BRIDGE`, а при заданном VLAN — `BRIDGE.VLAN_TAG` (например `vmbr0.10`) |
| `DOCKER_PARENT` | Родительский интерфейс macvlan. Пусто — см. строку выше |
| `DOCKER_SUBNET` | Подсеть macvlan. Пусто — сеть адреса `VM_IP/VM_CIDR` |
| `DOCKER_IP_RANGE` | Диапазон адресов macvlan. Пусто — только `VM_IP/32` |
| `DOCKER_NETWORK` | `macvlan` (по умолчанию) или `bridge` |
| `DOCKER_PUBLISH_IP` | В режиме bridge — адрес хоста, на котором слушает порт 53. Пусто — все интерфейсы хоста |
| `LOCAL_DNS`, `PTR_NETS`, `BLOCK_AAAA`, `ENABLE_LAN_ZONE` | Те же файлы, что собирает `lib/render-user-data.sh` для VM |
| `HOSTS_FILE` | Путь на хосте к своему `hosts-home.txt`. Учитывается командой `render` и первым `up`, пока каталог конфигурации пуст |
| `VM_NAMESERVER` | DNS самого контейнера (скачивание списков). Не адрес, который слушает mosdns |
| `MOSDNS_APPLY_PARAMS` | `once` — подставить параметры, пока в томе кеша нет отметки; `always` — подставлять при каждом старте; `never` — не трогать уже лежащие файлы |
| `UPDATE_LISTS_INTERVAL` | Секунды между запусками `mosdns-update-lists` с момента старта контейнера. `0` — только вручную |

`VM_IP` должен входить в `DOCKER_SUBNET` и не совпадать со шлюзом. Шлюз тоже должен быть в этой подсети: так устроен IPAM macvlan.

## Сеть

### macvlan (рекомендуется)

У контейнера свой адрес в LAN (`VM_IP`), порт 53 хоста остаётся свободен. Клиенты и DHCP option 6 указывают на `VM_IP`, как на адрес VM.

Родительский интерфейс должен существовать на хосте. Docker включает на нём promiscuous mode — это свойство macvlan, без него кадры до контейнера не доходят.
Подключение macvlan к физической LAN рассчитано на Linux-хост. Поддерживаемые платформы перечислены в [документации Docker](https://docs.docker.com/engine/network/drivers/macvlan/#platform-support-and-requirements).

```sh
./docker/mosdns-docker.sh config    # показать итоговый compose, ничего не создавая
./docker/mosdns-docker.sh up        # собрать образ и запустить
```

Для `config` достаточно клиента Docker с плагином Compose. Флаги `--macvlan` и `--bridge` перекрывают `DOCKER_NETWORK` на один запуск. `--params FILE` задаёт файл параметров.

### bridge

Запасной режим, если macvlan на хосте нельзя (нет своего адреса в LAN, NAS без поддержки macvlan, проверка на машине разработчика). Наружу публикуются только `53/udp` и `53/tcp`. Клиенты ходят на адрес хоста, а не на `VM_IP`. В DHCP option 6 тогда ставят адрес хоста. Имя `dns.home.arpa` по-прежнему берётся из `VM_IP`: в этом режиме имеет смысл сделать `VM_IP` адресом хоста в LAN либо не опираться на это имя.

```sh
./docker/mosdns-docker.sh --bridge up
```

Тот же файл напрямую, без обёртки (подстановки Compose возьмёт из окружения и значений по умолчанию, не из `params.env`):

```sh
docker compose --project-directory docker -f docker/docker-compose.bridge.yml up -d --build
```

## Тома

Каталоги создаёт `mosdns-docker.sh` рядом с compose-файлом. В git они не входят.
Переменная `MOSDNS_DOCKER_DATA` переопределяет этот каталог. Относительный путь отсчитывается от рабочего каталога команды.

| Каталог | В контейнере | Что хранит |
|---|---|---|
| `docker/data/config` | `/etc/mosdns` | `config.yaml`, `conf.d/`, hosts, правила. Списки этого каталога скрыты соседним монтированием |
| `docker/data/lists` | `/etc/mosdns/lists` | `ru-domains.txt`, `ads-domains.txt`, `geoip-ru.txt` и каталог `.prev` после обновления |
| `docker/data/cache` | `/var/lib/mosdns` | `public-cache.dump`. Ссылка `/etc/mosdns/state` указывает сюда |

Первый `up` заполняет пустые каталоги файлами комплекта и подставляет параметры. Повторный `up` файлы не пересобирает. Команда `render` показывает дерево до запуска; если оно уже есть, нужен `--force` (снова записывает `forward-local`, `ptr-nets`, политику AAAA и строки `dns`/`gw`).

Пересборка образа сохраняет `config.yaml` и `conf.d/forward-foreign.yaml` в существующих томах. Изменения правил кэша и резервного DoT применяются после обновления этих файлов в томе.
При запуске mosdns сравнивает отпечаток файлов маршрутизации с сохранённым. Если маршруты изменились, контейнер начинает с пустым кешем.

Отметка «параметры уже подставлены» — файл `docker/data/cache/.params-applied`. Пока `MOSDNS_APPLY_PARAMS=once` и отметка на месте, правка `forward-local.yaml` внутри тома переживает перезапуск. Чтобы заново взять `LOCAL_DNS` из `params.env`, удалите отметку или один раз запустите с `MOSDNS_APPLY_PARAMS=always`.

Владелец файлов после старта — uid `10053`. Entrypoint выставляет владельца в доступных каталогах томов. Закрытые каталоги, которые уже принадлежат `mosdns`, сохраняются без обхода содержимого.

Остановить контейнер, не удаляя каталоги: `./docker/mosdns-docker.sh down`. Каталоги `docker/data` при этом остаются.

## API 9099

В `config.yaml` значение `api.http` должно быть `127.0.0.1:9099`. Перед каждым запуском mosdns контейнер проверяет временную копию конфигурации штатным парсером и запускает службу с этой же копией. `mosdns-restart` проверяет адрес до остановки работающего процесса. Compose не публикует этот порт ни в macvlan, ни в bridge. Healthcheck проверяет, что единственный адрес прослушивания порта `9099` — `127.0.0.1`, и требует HTTP 200 с корректным рядом метрик mosdns.

С macvlan хост не достучится до контейнера по его LAN-адресу: ядро не отдаёт кадры macvlan-потомку через тот же родительский интерфейс (изоляция macvlan). Это не открывает API. Метрики и сброс кеша — из пространства имён контейнера:

```sh
docker exec mosdns-pve curl -fsS http://127.0.0.1:9099/metrics | head
docker exec mosdns-pve mosdns-ctl flush
```

Шим на хосте нужен только если самому хосту надо ходить в DNS контейнера по `VM_IP`. API он не открывает: 9099 по-прежнему лишь на loopback контейнера. Адрес шима должен быть свободен и не совпадать с `VM_IP`. Пример для `vmbr0` и контейнера `10.10.10.53` (шим `10.10.10.52`):

```sh
ip link add mosdns-shim link vmbr0 type macvlan mode bridge
ip addr add 10.10.10.52/32 dev mosdns-shim
ip link set mosdns-shim up
ip route add 10.10.10.53/32 dev mosdns-shim
```

Это меняет сеть хоста. Обёртка этого не делает. Удаление: `ip link del mosdns-shim`.

## Обслуживание

Журнал контейнера: `./docker/mosdns-docker.sh logs`.

Пока нет отметки `/var/lib/mosdns/.lists-initialized`, контейнер при старте ждёт ответов DNS по UDP и TCP на `127.0.0.1:53` перед первой загрузкой списков. Затем загрузки идут по интервалу `UPDATE_LISTS_INTERVAL`. Если DNS не готов за 15 попыток, первая загрузка тоже выполняется по интервалу.

Команды `mosdns-ctl`, `mosdns-update-lists` и `mosdns-restart` при вызове через `docker exec` автоматически сбрасывают привилегии на `mosdns:mosdns` через `su-exec`, поэтому работают без `-u mosdns` и с `cap_drop: ALL`. Вручную в любой момент:

```sh
docker exec mosdns-pve mosdns-update-lists
```

Скрипт тот же, что на VM: пороги, пробный запуск на `127.0.0.1:15353`, атомарная замена, откат. Перезапуск процесса внутри контейнера делает `mosdns-restart` (контейнер при этом не останавливается). Предыдущие списки остаются в `docker/data/lists/.prev/`.
При `docker stop` контейнер прерывает фоновое обновление списков и ждёт его очистки перед остановкой mosdns.
После принудительного завершения во время замены списков предыдущий набор из `docker/data/lists/.pending` восстанавливается перед запуском mosdns.
Прерванные переключения `mosdns-ctl lan` и `mosdns-ctl aaaa` восстанавливаются из снимка на томе конфигурации перед запуском mosdns. Если контейнер продолжает работать, завершите откат командой `docker exec mosdns-pve mosdns-ctl recover`.

Проверка конфигурации и PTR:

```sh
docker exec mosdns-pve mosdns-ctl check
docker exec mosdns-pve mosdns-ctl reload
```

Журнал запросов на VM включается через `mosdns-ctl querylog` и файл OpenRC. В контейнере этого файла нет. Чтобы включить журнал, добавьте в окружение сервиса `MOSDNS_QUERY_LOG=1` и перезапустите контейнер. В журнале персональные данные: выключите переменную, когда белый список подобран.

Сборка под обе архитектуры (на хосте с buildx и qemu):

```sh
docker buildx build --platform linux/amd64,linux/arm64 \
  -f docker/Dockerfile -t mosdns-pve:5.3.4 .
```

Обычный `docker build` собирает архитектуру хоста. Сумма для второй архитектуры проверяется на стадии `RUN`, когда сборка идёт под неё.

## Проверка живости

`HEALTHCHECK` требует доступных метрик на `http://127.0.0.1:9099/metrics` и ответа `NOERROR` или `NXDOMAIN` без флага `TC` на `probe.home.arpa` по UDP и TCP на `127.0.0.1:53`.

```sh
docker inspect --format '{{.State.Health.Status}}' mosdns-pve
```

## Откат

- Списки: скопировать нужный файл из `docker/data/lists/.prev/` в `docker/data/lists/` и выполнить `docker exec mosdns-pve mosdns-ctl reload`. Неудачное обновление откатывается само.
- Конфигурация: предыдущая копия файлов в `docker/data/config` (сохраните её до правки) и перезапуск контейнера.
- Образ: заново собрать предыдущий коммит. Бинарник вшит в образ, отдельного `mosdns-install` в контейнере нет.
- Вернуть клиентов на прежний DNS: option 6 в DHCP. Каталоги `docker/data` можно оставить.

## Чего этот вариант не делает

- Не создаёт VM, не вызывает `qm` и не меняет установщик LXC.
- Не ставит Zabbix. Если агент стоит на хосте Docker, сокет агента и шаблон остаются как в `zabbix/README.md`; порт 9099 слушает loopback **внутри** контейнера в обоих режимах (`macvlan` и `bridge`), поэтому с хоста напрямую недоступен и метрики можно забрать только из сетевого пространства контейнера.
- Не заменяет файрвол. ACL `lan-clients.txt` по-прежнему не повод открывать порт 53 в интернет.
