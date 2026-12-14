# MCP-сервер mosdns

Сервер даёт OpenClaw инструменты для домашнего DNS на гостевой Alpine (VM или LXC) узла Proxmox VE 9.2.32. Он читает и правит файлы каталога mosdns (`/etc/mosdns`), записывает изменения атомарно и проверяет через `mosdns-ctl check` с автоматическим откатом из копии при ошибке, а при `reload=true` (или `mosdns_reload`) перезагружает службу так же, как это уже делает комплект: `mosdns-ctl reload` (сборка PTR и перезапуск OpenRC). Метрики берутся с loopback API.

Стек — Go и официальный SDK [`github.com/modelcontextprotocol/go-sdk`](https://github.com/modelcontextprotocol/go-sdk) v1.9.0. Один статический бинарник не тянет интерпретатор на гостевую систему с 512 МБ памяти; сам mosdns тоже написан на Go. Каталог `mcp/` — отдельный модуль, скрипты комплекта по-прежнему на shell и Python без сторонних библиотек.

Граница доступа принята в [`docs/adr/0001-mcp-api-auth-and-tls.md`](../docs/adr/0001-mcp-api-auth-and-tls.md) и здесь не пересматривается. API mosdns на `127.0.0.1:9099` остаётся без авторизации. Этот сервер его наружу не публикует.

## Инструменты

Запись выполняется только при `confirm=true`. `dry_run=true` показывает новое содержимое и ничего не пишет. MCP готовит копии всех затронутых файлов перед первой записью. При ошибке записи или проверки либо при отмене запроса до подтверждения MCP откатывает опубликованные файлы. Если откат завершается ошибкой, ответ содержит её причину. `reload=true` у инструментов записи после успешной проверки вызывает ту же перезагрузку, что и `mosdns_reload`.

После успешной перезагрузки MCP сохраняет рабочую конфигурацию в `.mcp-backup/last-good.v1` вместе с SHA-256 файлов и отметками об их отсутствии. При прерывании ротации MCP может восстановить снимок из `.mcp-backup/last-good.v1.previous`. Снимки прежнего формата читаются до публикации первого снимка нового формата.
Перед откатом MCP проверяет весь снимок. Если при сбое `mosdns_reload` снимок повреждён, сервер использует копии перед перезапуском, повторяет проверку службы и возвращает причины обеих ошибок.
MCP подтверждает изменение после сохранения снимка. Ошибка сохранения запускает откат и повторную проверку службы.
Снимок перед перезапуском учитывает сгенерированный PTR. При записи, копировании и откате MCP сохраняет режим доступа файла, а на Unix также владельца и группу. Если ОС отклоняет установку владельца или группы, запись завершается до подмены файла. Если файла до неудачной попытки не было, откат его удаляет. Новые каталоги конфигурации создаются с правами `0755` для чтения службой mosdns.

На Linux сервер удерживает общую блокировку обслуживания от построения плана записи до проверки, перезапуска и возможного отката. Если другой процесс обслуживает mosdns, инструмент возвращает ошибку до изменения конфигурации. При переопределении `MAINTENANCE_LOCK` укажите один абсолютный путь для MCP и shell-скриптов обслуживания.
На гостевой Alpine MCP сохраняет снимок для OpenRC до первой записи и держит его до подтверждения. После принудительного завершения процесса OpenRC восстанавливает прежние файлы перед следующим запуском DNS. У работающей службы откат можно завершить через `mosdns-ctl recover`. MCP отклоняет запись и перезагрузку, пока прерванное обслуживание не восстановлено.
Во время загрузки конфигурации OpenRC удерживает блокировку запуска. MCP отклоняет запись до подмены файлов, если предыдущий запуск ещё читает их.
Если комплект установлен со своим `MOSDNS_SBIN_DIR` или `MOSDNS_PENDING_ROOT`, задайте тот же абсолютный путь для MCP и скриптов обслуживания.

| Инструмент | Что делает |
|---|---|
| `mosdns_status` | состояние службы (`mosdns-ctl status`) и размеры файлов конфигурации |
| `mosdns_health` | жив ли API: `GET /metrics` |
| `mosdns_metrics` | сводка Prometheus: запросы, кеш, ошибки и задержка upstream |
| `mosdns_show_hosts` | записи `hosts-home.txt`, зоны, сети PTR и предпросмотр PTR с приоритетом имён из `generated/hosts-node.txt` |
| `mosdns_set_host` | добавить, заменить или удалить имя→IP в локальной зоне (сохраняя IPv6) и пересобрать PTR (включая `.ip6.arpa.`) |
| `mosdns_set_ptr_net` | добавить или удалить IPv4 CIDR в `ptr-nets.txt` |
| `mosdns_show_listen` | адреса DNS (UDP/TCP) и `api.http` |
| `mosdns_set_listen` | сменить `listen` UDP и TCP; `api.http` не меняется |
| `mosdns_show_routes` | локальные резолверы, DoH/DoT и размеры списков |
| `mosdns_show_forward_zones` | зоны условной пересылки (`ad-zones.txt`) и upstream группы `ad` |
| `mosdns_set_forward_zone` | добавить или удалить суффикс в `ad-zones.txt` (прямые и обратные зоны) |
| `mosdns_set_upstream` | добавить, заменить или удалить адрес в группе `local`, `router`, `doh`, `dot` или `ad` |
| `mosdns_list_rules` | домены списка `allow`, `extra_allow`, `force_block`, `extra_block`, `extra_ru` (и read-only `threat_*`) |
| `mosdns_set_rule` | добавить или удалить домен в одном из редактируемых списков (`allow`, `extra_allow`, `force_block`, `extra_block`, `extra_ru`) |
| `mosdns_explain` | трассировка решения для домена или IP без включения `querylog` |
| `mosdns_flush_cache` | сброс `cache_main` и `cache_servfail` по loopback API при `confirm=true`. Ожидается HTTP 200, только для `cache_servfail` допускается также 404. |
| `mosdns_rollback` | откат конфигурации к снимку `last-good.v1` или `previous` (`dry_run` / `confirm`) |
| `mosdns_recover` | завершение прерванного отката через `mosdns-ctl recover` при `confirm=true` |
| `mosdns_apply_batch` | атомарная пакетная правка хостов, правил, сетей PTR и зон AD за один `check`/`reload` |
| `mosdns_set_policy` | переключение политики `aaaa` (`block`/`pass`) и зоны `.lan` (`on`/`off`) |
| `mosdns_export_profile` | выгрузка профиля и SHA-256 для сверки пары HA. Для `hosts-home.txt` версия 1 поддерживает точные имена, включая `full:`. Правила `domain:`, `keyword:` и `regexp:` останавливают экспорт и импорт до записи файлов. |
| `mosdns_import_profile` | сохраняет адреса ведомого узла и `config.yaml`, переключает метки `.lan`, пересобирает PTR и локальные имена. Проверяет соответствие шаблона политике AAAA из профиля. |
| `mosdns_update_lists` | запуск `mosdns-update-lists` для обновления базовых списков и фидов с откатом |
| `mosdns_reload` | `mosdns-ctl check`, затем `mosdns-ctl reload`, затем повторный `GET /metrics` |

Имя в `mosdns_set_host` должно входить в зону из `local-zones.txt`. Собственное имя узла (`dns.home.arpa`/`dns.lan`) хранится отдельно в `generated/hosts-node.txt`. Выключенная зона `.lan` пишется строкой `#lan:` и в PTR не попадает, пока её не включит `mosdns-ctl lan on`. PTR собирается по тем же правилам, что `mosdns-ctl gen-ptr`: первое имя для IPv4 побеждает, а также обновляется `generated/local-names.txt`. Файлы `lists/`, которые подменяет `update-lists.sh`, инструменты не переписывают.

Смена адреса самой VM — операция хоста Proxmox (`deploy-clone.sh`, cloud-init). Её в наборе нет. `mosdns_set_listen` меняет только адрес, на котором процесс mosdns принимает DNS, если он задан в `config.yaml`.

<a id="ha-profile"></a>
## Перенос настроек между узлами HA

Новые профили включают в отпечаток опубликованный режим `ads_filter` и набор
`ads_exceptions` без комментариев и повторов. Импорт сверяет их и в предпросмотре,
и при записи. При расхождении примените [настройки рекламы](../README.md#ads-filter)
на каждом узле и повторите экспорт. Старые профили без обоих полей пропускают эту
сверку. Импорт не изменяет `update-lists.conf` и `ads-exceptions.txt`.

1. На основном узле вызовите `mosdns_export_profile`. Сохраните объект профиля и его `fingerprint`.
2. На ведомом узле передайте объект в поле `profile` инструмента `mosdns_import_profile` с `dry_run=true`. Сверьте `files` и `preview`. Импорт пересобирает общие файлы, поэтому комментарии и параметры вне схемы профиля могут исчезнуть.
3. Для записи передайте тот же профиль с `dry_run=false` и `confirm=true`. С `reload=true` MCP также перезагрузит службу и проверит API. Без этого флага изменения на диске вступят в силу после перезагрузки службы.
4. Повторите экспорт на ведомом узле и сравните `fingerprint` обоих профилей. Отпечаток отражает общие настройки на диске. Проверяйте ответы работающего DNS отдельно.

| Что проверить в версии 1 | Требования и поведение |
|---|---|
| Хосты | Все IPv4- и IPv6-адреса одного имени укажите в одной строке. Дубли общих имён определяются без учёта регистра и завершающей точки. Если строку нельзя перенести, MCP указывает её номер. |
| Зоны | Допускаются суффиксы с префиксом `domain:` или без него. Другие модификаторы в `local-zones.txt` прерывают перенос. У одной зоны не может быть двух разных состояний даже при разном регистре имени. Метки `.lan` меняются и в узловом файле. |
| Серверы | В каждой группе теги уникальны без учёта регистра и пробелов по краям. Пустой `dial_addr` опускается. Если профиль задаёт только DoH или только DoT, серверы второй группы берутся из `conf.d/forward-foreign.yaml`. Ошибка чтения или разбора существующего файла прерывает импорт. |
| AAAA | Экспорт распознаёт штатные последовательности `block` и `pass` в `conf.d/aaaa-policy.yaml`. Импорт и `mosdns_set_policy` проверяют, что содержимое `conf.d/aaaa-policy.block.yaml` или `conf.d/aaaa-policy.pass.yaml` соответствует запрошенному режиму. |

Для `mosdns_set_upstream` и импорта профиля адрес DoH задаётся как URL
с HTTPS. IPv6 указывайте в квадратных скобках. Допустимы, например,
`https://dns.example/dns-query` и `https://[2001:db8::1]:8443/dns-query`.
После двоеточия обязателен порт от 1 до 65535.

## Что есть у API mosdns v5.3.4

Сверено с тегом `v5.3.4` репозитория IrineSistiana/mosdns (`coremain/mosdns.go`, `plugin/executable/cache/cache.go`, `plugin/executable/forward/utils.go`):

- `GET /metrics` — Prometheus. Кеш: `mosdns_cache_query_total`, `mosdns_cache_hit_total`, `mosdns_cache_lazy_hit_total`, `mosdns_cache_size_current` (метка `tag="cache_main"`). Цепочка `main`: `mosdns_metrics_collector_query_total` и `mosdns_metrics_collector_err_total`. Upstream с тегом: `mosdns_forward_query_total`, `mosdns_forward_err_total`, гистограмма `mosdns_forward_response_latency_millisecond`.
- `GET /plugins/cache_main/flush`, `GET /plugins/cache_main/dump`, `POST /plugins/cache_main/load_dump`.
- `GET /debug/pprof/...`.

Метода, который меняет конфигурацию, маршруты, адрес или перезагружает процесс, у API нет. Эти действия идут через файлы и `mosdns-ctl`. По умолчанию сервер MCP опрашивает `GET /metrics`; инструмент `mosdns_flush_cache` (при явном `confirm=true`) вызывает `flush` для `cache_main` и `cache_servfail` только на loopback. Дамп и `pprof` сервер не открывает. Отдельной ручки health нет: живость — это ответ `/metrics`. Проверить встроенную версию бинарника можно командой `mosdns-mcp version` (или `--version`).

При очистке кеша MCP проверяет, что каждый ответ HTTP 200 прочитан полностью
и укладывается в 4 КиБ. При обрыве подтверждения нет, хотя сервер уже мог
выполнить операцию. Для старых конфигураций допустим HTTP 404 от `cache_servfail`.

При регулярном опросе MCP переиспользует соединения с API. Простаивающие соединения закрываются через 30 секунд.
После перезапуска MCP отводит на проверку API до 10 секунд, включая выполнение HTTP-запросов и паузы между попытками.
Готовность подтверждает успешный разбор `/metrics` с фактическим рядом `mosdns_*`. Пока API отдаёт метрики другого сервиса или пустой ответ, MCP продолжает проверку до истечения срока.

## Установка на гостевой Alpine

Для записи и перезагрузки обновите гостевой комплект mosdns-pve и перезапустите mosdns через OpenRC, если обновление было выполнено с `--no-restart`. MCP проверяет поддержку восстановления перед изменением конфигурации.

### Автоматическая установка и обновление (`mosdns-mcp-install`)

При создании конфигурации флаг `--no-tls` допустим только для loopback и Unix-сокета.
Для внешнего TCP-адреса, включая привязку ко всем интерфейсам, оставьте генерацию
сертификата включённой. Существующая конфигурация OpenRC при обновлении сохраняется.

- При создании VM или LXC укажите `INSTALL_MCP=yes` (и при необходимости `MCP_VERSION`, `MCP_LISTEN`, `MCP_ACL`) в `params.env` или передайте `-InstallMcp`, `-McpVersion`, `-McpListen`, `-McpAcl` в `Install-MosdnsPve.ps1`: комплект установит `mosdns-mcp` через `/usr/local/sbin/mosdns-mcp-install` со сверкой SHA-256 по `SHA256SUMS` из GitHub Releases, сгенерирует токен (`0600`, в лог не выводится), а для не-loopback адреса — локальный самоподписанный TLS-сертификат (в лог попадает только отпечаток SHA-256).

На существующем госте обновление выполняется в два шага.

1. При обновлении комплекта добавьте `--with-mcp` к `mosdns-upgrade` или `-WithMcp` к `Install-MosdnsPve.ps1 -Mode Upgrade`. Это установит вспомогательные файлы, включая установщик и службу OpenRC. Версия бинарника MCP останется прежней.
2. На госте от root выполните `mosdns-mcp-install` для установки последнего релиза. Для локального архива используйте `mosdns-mcp-install --archive <tar.gz> --sha256 <hex>`. Существующие `/etc/conf.d/mosdns-mcp`, токен и TLS-ключи сохраняются.

Проверьте версию установленного файла командой `mosdns-mcp version`, а состояние службы командой `rc-service mosdns-mcp status`.

### Сборка вручную из исходников

Собрать статический бинарник на машине с Go 1.25 (проверено на Go 1.25.14) и перенести его в гость. На самом госте компилятор не нужен.

```sh
cd mcp
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o mosdns-mcp ./cmd/mosdns-mcp
```

На госте, из корня распакованного комплекта (бинарник собран в `mcp/mosdns-mcp`):

```sh
install -m 0755 mcp/mosdns-mcp /usr/local/bin/mosdns-mcp
install -m 0755 mcp/openrc/mosdns-mcp /etc/init.d/mosdns-mcp
install -m 0600 mcp/mosdns-mcp.env.example /etc/conf.d/mosdns-mcp
install -m 0644 mcp/logrotate-mosdns-mcp /etc/logrotate.d/mosdns-mcp
rc-update add mosdns-mcp default
rc-service mosdns-mcp start
```

OpenRC нужен, когда слушатель HTTP или unix-сокет должен жить сам. Логи службы пишутся в `/var/log/mosdns-mcp/mosdns-mcp.log` (отдельно от `/var/log/mosdns`, которым владеет пользователь `mosdns`). Для stdio OpenClaw запускает бинарник как дочерний процесс, служба не нужна. Каталог конфигурации по умолчанию — `/etc/mosdns`, команда — `/usr/local/sbin/mosdns-ctl`. Процессу нужна запись в этот каталог и право перезапускать OpenRC, на госте это root.

## Конфигурация

Образец без секретов — [`mosdns-mcp.env.example`](mosdns-mcp.env.example).

| Переменная | По умолчанию | Смысл |
|---|---|---|
| `MOSDNS_MCP_TRANSPORT` | `stdio` | `stdio` или `http` |
| `MOSDNS_MCP_LISTEN` | `127.0.0.1:8765` | `host:port` или путь сокета (`/run/mosdns-mcp.sock`) |
| `MOSDNS_MCP_SOCKET_MODE` | `0660` | режим сокета; запись для «остальных» отклоняется |
| `MOSDNS_MCP_ACL` | `127.0.0.1/32,::1/128` | разрешённые IP и CIDR через запятую. Пустой элемент внутри списка, в начале или в конце приводит к ошибке запуска |
| `MOSDNS_MCP_TOKEN` | пусто | bearer-токен; в Git не класть |
| `MOSDNS_MCP_TOKEN_FILE` | пусто | файл токена, режим `0600`; если задан, важнее переменной |
| `MOSDNS_MCP_TLS_CERT` / `MOSDNS_MCP_TLS_KEY` | пусто | пара для удалённого слушателя |
| `MOSDNS_MCP_CONFIG_DIR` | `/etc/mosdns` | каталог конфигурации |
| `MOSDNS_MCP_CTL` | `/usr/local/sbin/mosdns-ctl` | проверка и перезагрузка |
| `MOSDNS_MCP_API_URL` | `http://127.0.0.1:9099` | HTTP на loopback без пути и строки запроса, включая пустой `?`. Явный порт от 1 до 65535 |

`MOSDNS_MCP_TOKEN_FILE` имеет приоритет над `MOSDNS_MCP_TOKEN`. В файле разрешён завершающий перевод строки (LF или CRLF). Внутри токена сервер отклоняет переводы строк и другие управляющие символы, запрещённые в HTTP-заголовках. Файл токена и файл приватного ключа TLS (`MOSDNS_MCP_TLS_KEY`) принимаются только с правами «только владелец» (`0600`/`0400`, без доступа группе и остальным). Сравнение секрета идёт по SHA-256 через `subtle.ConstantTimeCompare`, длина предъявленной строки короткого пути не даёт.

## Кто может подключиться

Два разных участка, как в ADR.

**OpenClaw → MCP.** На stdio токен и ACL не проверяются: процесс запущен тем пользователем, от которого работает OpenClaw. На unix-сокете источник ограничивает режим файла (по умолчанию `0660`); если токен задан, он всё равно требуется в заголовке `Authorization: Bearer`. На TCP адрес клиента берётся из соединения, заголовок `X-Forwarded-For` не учитывается. Сети `0.0.0.0/0` и `::/0` в ACL отклоняются при старте.

**MCP → API mosdns.** Только `http://127.0.0.1` или `http://[::1]`. Авторизации на этом участке нет и не добавляется.

### Та же нода, без TLS

OpenClaw в том же госте, где mosdns:

```json5
{
  mcp: {
    servers: {
      mosdns: {
        command: "/usr/local/bin/mosdns-mcp",
        args: ["serve"],
        env: {
          MOSDNS_MCP_TRANSPORT: "stdio",
          MOSDNS_MCP_CONFIG_DIR: "/etc/mosdns",
        },
      },
    },
  },
}
```

Долгоживущий сокет на том же госте: `MOSDNS_MCP_TRANSPORT=http`, `MOSDNS_MCP_LISTEN=/run/mosdns-mcp.sock`. В OpenClaw это HTTP на сокете не описывается отдельным полем; для сокета удобнее stdio. Любой TCP-слушатель (в том числе loopback `127.0.0.1:8765`) требует bearer-токен (`MOSDNS_MCP_TOKEN` или `MOSDNS_MCP_TOKEN_FILE`), как закреплено в ADR 0001. Loopback HTTP допускается без TLS (например, за локальным SSH-туннелем), а адрес не из loopback без сертификата и токена процесс не откроет: секрет не должен идти открытым текстом.

OpenClaw на хосте Proxmox и mosdns в госте — разные сетевые пространства. Localhost хоста до гостя не доходит. Доступ с хоста той же ноды — SSH-туннель к loopback MCP в госте (слушатель остаётся на `127.0.0.1`) либо вариант удалённого клиента ниже. Туннель не заменяет TLS, если клиент позже откроет эндпоинт напрямую.

### Удалённый OpenClaw, самоподписанный сертификат

Слушатель не на loopback требует и сертификат, и токен. ACL должен включать адрес клиента, иначе будет 403.

```sh
install -d -m 0700 /etc/mosdns-mcp/tls
sh mcp/scripts/gen-self-signed-cert.sh \
  /etc/mosdns-mcp/tls/cert.pem /etc/mosdns-mcp/tls/key.pem \
  mosdns.home.arpa 10.10.10.53
```

Правило именования: subject CN — полное DNS-имя узла (FQDN), SAN — `DNS:<FQDN>` плюс `IP:` для каждого переданного IPv4. CN обязан быть уникальным на каждый узел: клиент на Node.js/OpenSSL различает якоря доверия по subject, и сертификаты с одинаковым CN в одном бандле схлопываются — доверенным остаётся только первый.

Ключ после генерации — режим `0600`. В репозиторий не копируется. Скрипт вызывает `openssl req -x509 -newkey rsa:2048 -sha256 -days 825 -nodes` и передаёт SAN через временный `openssl.cnf`: флаг `-addext` есть не у каждого `openssl` в Alpine. Отпечаток SHA-256 — это хэш DER, как у `openssl x509 -fingerprint -sha256`.

```sh
openssl x509 -in /etc/mosdns-mcp/tls/cert.pem -noout -fingerprint -sha256
mosdns-mcp fingerprint /etc/mosdns-mcp/tls/cert.pem
```

На стороне OpenClaw токен передаётся ссылкой на переменную, не литералом. В документации OpenClaw для MCP-сервера есть `sslVerify`, `clientCert` и `clientKey` и нет поля отпечатка. `sslVerify: false` проверку отключает и принятой модели не соответствует. Сертификат закрепляют так: копируют `cert.pem` на хост OpenClaw и добавляют его в хранилище доверия процесса/ОС (например, `NODE_EXTRA_CA_CERTS=/path/to/cert.pem` для Node-рантайма OpenClaw или в системное хранилище CA хоста OpenClaw). Перед первым включением сверьте отпечаток командой `openssl s_client -connect 10.10.10.53:8765 -servername mosdns.home.arpa </dev/null 2>/dev/null | openssl x509 -fingerprint -sha256 -noout` с выводом `mosdns-mcp fingerprint`. Пока отпечаток не совпал, удалённый клиент не подключается. Смена пары: новый сертификат на госте, новый отпечаток у клиента, старый ключ удалить после смены. Канал stdio и сокет на той же машине от сертификата не зависят.

```json5
{
  mcp: {
    servers: {
      mosdns: {
        url: "https://10.10.10.53:8765/mcp",
        transport: "streamable-http",
        headers: {
          Authorization: "Bearer ${MOSDNS_MCP_TOKEN}",
        },
        sslVerify: true,
      },
    },
  },
}
```

Путь HTTP — `/mcp`. Токен в примере — ссылка на окружение OpenClaw, не значение.

## Проверки

Из каталога `mcp/`, Go 1.25:

```sh
gofmt -l .
go test ./...
go vet ./...
shellcheck -x scripts/gen-self-signed-cert.sh openrc/mosdns-mcp
```

Живой Proxmox VE и запущенный mosdns этими тестами не поднимаются: API подменяется локальным HTTP-сервером, `mosdns-ctl` — функцией в тесте.
В полном репозитории `TestStockProfileTransfer` копирует настройки из `mosdns/` во временные каталоги, применяет профиль на втором узле и сверяет отпечаток и PTR его собственного адреса. При отдельной сборке модуля без каталога `mosdns/` этот тест пропускается.
