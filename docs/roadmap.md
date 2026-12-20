# Easy Home DNS

## Версия 1.0.0 от 20 декабря 2026 года

[Выпуск 1.0.0](releases/v1.0.0.md) сохраняет имена команд и служб mosdns-pve. Версию комплекта показывает `mosdns-ctl --version`, версию резолвера — `mosdns version`.

- Для VM и LXC профиль `security-only` сохраняет фильтрацию угроз без автоматической блокировки рекламы. [ADR 0002](adr/0002-independent-ads-and-threat-filtering.md) описывает разделение этих правил.
- Для внешних DoH и DoT доступен резервный SOCKS5. [Мониторинг Zabbix](../zabbix/README.md#socks5) проверяет этот путь независимо от клиентского трафика.
- В комплект входит шаблон Zabbix `7.0-9`. На двух VM [проверена версия 7.0-7](../zabbix/README.md#socks5-verification). Развёртывание комплекта 1.0.0 на реальном PVE не проверялось.

## Ранее выполненные работы

1. Мониторинг Zabbix Agent 2 (метрики хоста, сокет Docker, API mosdns) — **реализовано и проверено** в [`../zabbix/README.md`](../zabbix/README.md): шаблон 7.0 импортирован в живой Zabbix 8.0, метрики и активные проверки работают.
2. Вариант развёртывания Docker через compose-файл — **реализовано и слито в main** в [`../docker/README.md`](../docker/README.md). Основной путь по-прежнему VM.
3. Развёртывание на PVE 9.2.32 установщиком [`../installer/Install-MosdnsPve.ps1`](../installer/Install-MosdnsPve.ps1) — **выполнено** в режиме Vm (2026-12-05): шаблон и клон собраны на настоящем узле, проверки установщика и запросы из LAN прошли. Прогон режима Lxc на узле ещё не делался.
4. Эволюция продукта **`v0.2.0`** (Waves 1–3 и пост-аудит) — **реализовано и слито в main** (2026-12-10, [`../CHANGELOG.md`](../CHANGELOG.md)): изоляция `generated/hosts-node.txt` и `generated/local-names.txt` для HA-пары Primary/Secondary, Split-Horizon (`hosts-override.txt`), произвольные записи (`local-records.txt`), `ROUTER_DNS`, `extra-allow.txt`, офлайн-трассировщик `explain` без `querylog`, джиттер cron и управление сбросом кеша, гостевой `mosdns-mcp-install` и новые инструменты MCP (`mosdns_export_profile`/`import_profile`, `apply_batch`, `explain`, `flush_cache`, `rollback`, `recover`, `update_lists`, `set_policy`), шаблон Zabbix `7.0-4` + Docker Zabbix sidecar (`docker/docker-compose.zabbix.yml`), профиль `PVE_FIREWALL`, поддержка `aarch64`, CLI `deploy-lxc.sh` / `remote-upgrade.sh`, зеркала `DLC_URLS`/`ADGUARD_URLS` + ETag, единый помощник `vm/mosdns_kit.py` и манифест `.stock-manifest.sha256`.

MCP-сервер — **реализовано и слито в main**: [`../mcp/README.md`](../mcp/README.md). Принятая граница доступа не менялась. Рабочий путь по-прежнему мини-VM на Proxmox VE; порядок развёртывания — в [`../README.md`](../README.md). Блокер первого прогона на узле из [`../AGENTS.md`](../AGENTS.md) (раздел 4) закрыт развёртыванием в режиме Vm (2026-12-05).

Граница доступа MCP-сервера принята:
[`adr/0001-mcp-api-auth-and-tls.md`](adr/0001-mcp-api-auth-and-tls.md).
Статус решения — «Принято». Реализация сервера на это решение опирается и его не меняет.

## Мониторинг через Zabbix Agent 2

**Статус: реализовано и проверено на живом стенде.** Файлы — в [`../zabbix/`](../zabbix/README.md): drop-in агента 2, скрипт метрик, шаблон Zabbix 7.0 и заметки OpenRC; импорт шаблона и активные проверки подтверждены на Zabbix 8.0.

Агент 2 стоит на той же машине, где работает mosdns: на VM, в LXC или на хосте Docker.
Сервер Zabbix к порту 9099 не подключается. В user-data гостя агент попадает только при `INSTALL_ZABBIX_AGENT=yes`.

### Хост

Штатные ключи агента 2: процессор, память, занятость `/` и тома с `/var/lib/mosdns`,
трафик интерфейсов (кроме loopback и мостов Docker), процесс `mosdns`, слушатели UDP/53 и TCP/53.

### Docker

Плагин Docker агента 2 читает сокет `unix:///var/run/docker.sock`
(`Plugins.Docker.Endpoint`; схема только `unix://`). Пользователь `zabbix` состоит
в группе `docker`. Ключи шаблона: `docker.ping`, `docker.containers.discovery[false]`,
`docker.container_info`, `docker.container_stats`. Элементы и правило обнаружения выключены,
триггеры дополнительно закрыты макросом `{$MOSDNS.DOCKER.MONITOR}` (по умолчанию `0`).
Агент контейнерами не управляет. На VM без Docker этот набор не включают.

### API mosdns

Скрипт на том же хосте забирает только `http://127.0.0.1:9099/metrics` (или `http://[::1]` с тем же путём).
Порт наружу не открывают: у API нет авторизации ([ADR 0001](adr/0001-mcp-api-auth-and-tls.md)).
Мастер-элемент хранит сырой текст, зависимые элементы разбирают его правилом Prometheus.

Имена рядов сверены с исходниками тега v5.3.4 (префикс `mosdns_`, затем тип плагина):

- кеш `cache_main`: `mosdns_cache_query_total`, `mosdns_cache_hit_total`,
  `mosdns_cache_lazy_hit_total`, `mosdns_cache_size_current` (ряд `mosdns_cache_cache_size` в этом теге не регистрируется);
- апстрим, метки `tag` и `upstream`: `mosdns_forward_query_total`, `mosdns_forward_err_total`
  (ошибка соединения и таймаут; ответ SERVFAIL сюда не входит), гистограмма
  `mosdns_forward_response_latency_millisecond`;
- цепочка `main`: `mosdns_metrics_collector_query_total`, `mosdns_metrics_collector_err_total`,
  гистограмма `mosdns_metrics_collector_response_latency_millisecond`.

### Триггеры шаблона

| Условие | Зачем |
|---|---|
| Нет данных `agent.ping` | хост или служба агента молчит |
| Нет процесса `mosdns` | служба не запущена |
| `http://127.0.0.1:9099/metrics` с хоста не открывается | процесс не отдаёт API |
| Нет слушателя UDP/53 или TCP/53 | клиенты LAN не могут спросить mosdns |
| Скорость `mosdns_forward_err_total` выше порога | резолвер перестал отвечать (обрыв или таймаут) |
| Размер кеша `mosdns_cache_size_current` равен нулю дольше окна | кеш не наполняется |
| Средняя задержка цепочки `main` выше порога | ответы стали медленными |
| Мало свободной памяти (`vm.memory.size[pavailable]` ниже порога) | гость с 512 МБ приближается к OOM |
| Мало места на `/` или на томе `/var/lib/mosdns` | кеш и журналы упираются в диск |
| `docker.ping` неуспешен или контейнер не running, если `{$MOSDNS.DOCKER.MONITOR}=1` | вариант Docker не запущен |

Пороги — макросы шаблона. Журнал запросов ради этих проверок не включают.

## Необязательное развёртывание в Docker

**Статус: реализовано и слито в main** в [`../docker/README.md`](../docker/README.md).
Образ `mosdns-pve:5.3.4` (Alpine 3.25.0, mosdns v5.3.4, суммы amd64 и arm64 в `mosdns/mosdns-release.sha256`).
Для домашней сети этого комплекта основной путь остаётся VM: cloud-init, OpenRC, гостевой агент,
снимки гипервизора и адрес из `params.env`. Docker — лаборатория, NAS или Linux без PVE.

### Сеть

DNS слушает UDP/53 и TCP/53.

- **macvlan** — рекомендуемый compose-файл `docker/docker-compose.yml`. У контейнера свой адрес в LAN (`VM_IP`), порт 53 хоста свободен. Родитель, подсеть, шлюз и адрес берутся из `params.env`. API слушает loopback контейнера. Хост из-за изоляции macvlan сам до этого адреса не ходит; метрики — `docker exec`.
- **bridge** — `docker/docker-compose.bridge.yml`. Клиенты ходят на адрес хоста, наружу отданы только 53/udp и 53/tcp.
- **host** в комплект не входит: loopback контейнера совпал бы с loopback хоста, и API на `127.0.0.1:9099` увидели бы процессы хоста.

Порт 9099 не публикуют ни в одном режиме ([ADR 0001](adr/0001-mcp-api-auth-and-tls.md),
[`../SECURITY.md`](../SECURITY.md)).

### Тома

- Конфигурация: `docker/data/config` → `/etc/mosdns` (`config.yaml`, `conf.d/`, `hosts-home.txt`).
- Списки: `docker/data/lists` → `/etc/mosdns/lists`.
- Кеш: `docker/data/cache` → `/var/lib/mosdns` (`public-cache.dump`, на него смотрит ссылка `/etc/mosdns/state`).
  Обновление списков — тот же `update-lists.sh`: проверка объёма, пробный запуск, откат.

### Проверка живости

Healthcheck изнутри контейнера запрашивает `http://127.0.0.1:9099/metrics`, проверяет привязку API к loopback и требует ответы DNS по UDP и TCP на `127.0.0.1:53`.

### Отличия от VM

- Нет cloud-init, OpenRC и QEMU Guest Agent. Обновление списков считает интервал `UPDATE_LISTS_INTERVAL` от старта контейнера. Ручной запуск — `docker exec mosdns-pve mosdns-update-lists`.
- Откат — предыдущие файлы на томе и повторный запуск, а не снимок VM. Проба `mosdns-ctl check` на `127.0.0.1:15353` и возврат файлов сохраняются.
- Порт 53 слушает непривилегированный процесс: у бинарника file capability `NET_BIND_SERVICE`, остальные capability контейнера сброшены, кроме `SETUID`, `SETGID` и `CHOWN` на время перехода в пользователя `mosdns`.

## Развёртывание на PVE 9.2.32

**Статус: режим Vm проверен на настоящем узле (2026-12-05, версия 0.1.0), режим Lxc на узле не запускался.**

Скрипт [`../installer/Install-MosdnsPve.ps1`](../installer/Install-MosdnsPve.ps1) уже в комплекте: режим Vm вызывает `build-template.sh` и `deploy-clone.sh`, режим Lxc создаёт непривилегированный контейнер Alpine. Ожидаемая версия узла — `pve-manager` 9.2.32. Другая версия даёт предупреждение и не останавливает установку. Прогон в режиме Vm на Proxmox VE 9.2.32 прошёл целиком: сборка шаблона, клон, cloud-init, локальная зона, PTR, блокировка и API на loopback подтверждены. Режимы и сеть — в [`../installer/README.md`](../installer/README.md).

## MCP-сервер для OpenClaw

**Статус: реализовано и слито в main.** Описание — [`../mcp/README.md`](../mcp/README.md). Имена инструментов ниже были контрактом плана. В коде зона `home.arpa` и PTR — это `mosdns_show_hosts`, `mosdns_set_host` и `mosdns_set_ptr_net`; адрес DNS в `config.yaml` — `mosdns_set_listen`. Смена адреса VM через `deploy-clone.sh` инструментом не стала: это операция хоста. Списки `lists/`, которые подменяет обновлятор, сервер не переписывает.

### Назначение

OpenClaw управляет домашним DNS-маршрутизатором как MCP-клиент: подключается к
серверу MCP и получает его инструменты. Сервер стоит перед уже существующим HTTP API
mosdns (`127.0.0.1:9099` внутри VM) и перед теми же локальными операциями, которыми
пользуется администратор (`mosdns-ctl`, файлы `/etc/mosdns`). Новый слушатель в
локальной сети из-за этого не появляется.

Сейчас API не меняет конфигурацию, маршруты и адрес VM. Он отдаёт метрики
(`GET /metrics`) и операции плагинов. Сброс кеша в комплекте —
`GET /plugins/cache_main/flush`. Правка правил — это правка файлов и
`mosdns-ctl reload`. Смена адреса VM — путь хоста (`deploy-clone.sh`, cloud-init),
не вызов порта 9099.

```mermaid
flowchart LR
  OC["OpenClaw на ноде PVE"] -->|"сокет или localhost, без TLS"| MCP["MCP-сервер"]
  FAR["Удалённый OpenClaw"] -->|"TLS, закреплённый сертификат"| MCP
  MCP -->|"loopback VM или SSH-туннель"| API["mosdns API 127.0.0.1:9099"]
```

### Предполагаемые инструменты

Имена ниже — контракт плана.

| Инструмент | Доступ | Что делает |
|---|---|---|
| `mosdns_status` | чтение | версия, состояние службы, возраст и размеры списков — те же сведения, что `mosdns-ctl status` |
| `mosdns_metrics` | чтение | снимок `http://127.0.0.1:9099/metrics` |
| `mosdns_show_routes` | чтение | локальные резолверы, DoH/DoT, источник geosite, allow/block |
| `mosdns_show_address` | чтение | текущий адрес VM |
| `mosdns_set_address` | изменение | смена адреса VM через существующий путь хоста. Сначала план в режиме `--dry-run`. DHCP сервер не переключает. Откат — прежний адрес |
| `mosdns_set_upstreams` | изменение | `mosdns/conf.d/forward-local.yaml` (локальные резолверы) и `forward-foreign.yaml` (DoH/DoT) |
| `mosdns_set_rules` | изменение | `allow-domains.txt`, `force-block.txt`, `extra-block.txt`, `extra-ru.txt` и источник geosite (v2fly `category-ru`), с которым работает обновление списков. Файлы в `lists/`, которые обновлятор подменяет сам, этот инструмент не переписывает |
| `mosdns_reload` | изменение | копия затронутых файлов, `mosdns-ctl check` на `127.0.0.1:15353`, затем reload. При ошибке копии возвращаются и reload повторяется. Блокировка обслуживания та же, что у `mosdns-ctl` |

Инструмент из строк «изменение» не выполняется без явного подтверждения.
Журнал запросов (`querylog`) в набор не входит: в нём персональные данные.

### Модель безопасности

Принятое решение — [ADR 0001](adr/0001-mcp-api-auth-and-tls.md). Кратко:

- API mosdns остаётся без авторизации и слушает только `127.0.0.1:9099`.
- Управляющие операции проверяет MCP-сервер: токен и/или источник «только OpenClaw».
- Токен, закрытый ключ и сертификат в Git не хранятся.
- OpenClaw на той же ноде PVE: unix-сокет или localhost, без TLS. На сокете источник
  задают права файла; на localhost вызывающего отличает токен.
- Удалённый OpenClaw: TLS на эндпоинте MCP, самоподписанный сертификат, клиент держит
  закрепление сертификата или отпечатка. Токен на этом пути только внутри TLS.
- Администратор по-прежнему открывает API туннелем из [`../README.md`](../README.md)
  либо с самой VM. В LAN порт 9099 не публикуют.

Любой локальный процесс VM может открыть `127.0.0.1:9099` мимо MCP. Это принятый
риск: через API доступны метрики и операции плагинов, а смена конфигурации и адреса
идёт через MCP.

