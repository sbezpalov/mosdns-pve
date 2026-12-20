# Zabbix Agent 2 для Easy Home DNS

Агент стоит на той же машине, где работает mosdns v5.3.4: гостевая VM или LXC (либо хост Docker для метрик контейнера).
Сервер Zabbix забирает данные у агента по порту `10050`. К API `127.0.0.1:9099` сервер не подключается:
этот порт без авторизации и остаётся на loopback ([ADR 0001](../docs/adr/0001-mcp-api-auth-and-tls.md)).
В варианте Docker порт `9099` слушает только loopback **внутри** контейнера (в обоих режимах — `macvlan` и `bridge`), поэтому с хоста Docker без доступа в сетевое пространство контейнера `mosdns-metrics.sh` не дойдёт до `/metrics`, а в `macvlan` на хосте отсутствуют и слушатели `53/udp` / `53/tcp`. Для мониторинга Docker-контейнера используйте встроенный sidecar-overlay [`docker/docker-compose.zabbix.yml`](../docker/docker-compose.zabbix.yml) и [`docker/zabbix-agent2-sidecar.conf`](../docker/zabbix-agent2-sidecar.conf) (`./docker/mosdns-docker.sh up --with-zabbix`, `network_mode: "service:mosdns"`, без публикации `9099` и без `docker.sock`), либо с самого Docker-хоста используйте только элементы `Docker:*`.

## Что мониторится

Хост, штатные ключи агента 2:

- процессор (`system.cpu.util` и вычисленная загрузка);
- память (`vm.memory.size`);
- занятость `/` и файловой системы, на которой лежит `/var/lib/mosdns`;
- трафик интерфейсов, кроме loopback и мостов Docker;
- процесс `mosdns`, слушатели UDP/53 и TCP/53;
- разрешение A-записи `dns.home.arpa` через UDP и TCP на порту 53;
- доступность самого агента (`agent.ping`).

API mosdns. Скрипт `libexec/mosdns-metrics.sh` читает только `http://127.0.0.1:9099/metrics`
(или `http://[::1]` с путём `/metrics`). Проверка `mosdns.api.up` требует хотя бы один корректный
ряд `mosdns_` в текстовом формате Prometheus. Ответ без таких рядов даёт `0` для `mosdns.api.up`
и ошибку для `mosdns.metrics` и `mosdns.metrics.lld`.

Запросы `net.dns` выполняет сам агент. По умолчанию он обращается к `127.0.0.1`. Если mosdns слушает только
на адресе LAN, задайте его в макросах `{$MOSDNS.DNS.UDP.IP}` и `{$MOSDNS.DNS.TCP.IP}`. Для своей локальной зоны
укажите существующую A-запись в `{$MOSDNS.DNS.PROBE.NAME}`. Проверки показывают отказ разрешения, даже если порт
открыт и API продолжает отдавать метрики.
[Ключи агента Zabbix 7.0](https://www.zabbix.com/documentation/7.0/en/manual/config/items/itemtypes/zabbix_agent#netdns)

Мастер-элемент `mosdns.metrics` отдаёт сырой текст. Зависимые элементы шаблона разбирают его
препроцессингом Prometheus. Низкоуровневое обнаружение `mosdns.metrics.lld` строит пары
меток `tag` и `upstream` по рядам `mosdns_forward_query_total`.
Допускаются отступы перед именем метрики и пробелы или табуляция вокруг разделителей меток. В самих значениях разрешены латинские буквы, цифры, точка, дефис и подчёркивание.

Имена рядов сверены с исходниками тега [v5.3.4](https://github.com/IrineSistiana/mosdns/tree/v5.3.4)
(`plugin/executable/cache`, `forward`, `metrics_collector`; общий префикс регистратора `mosdns_`):

| Ряд | Метки | Смысл |
|---|---|---|
| `mosdns_cache_query_total` | `tag` | запросы к кешу |
| `mosdns_cache_hit_total` | `tag` | все попадания, включая устаревшие ответы |
| `mosdns_cache_lazy_hit_total` | `tag` | попадания в устаревшую запись |
| `mosdns_cache_size_current` | `tag` | текущее число записей |
| `mosdns_forward_query_total` | `tag`, `upstream` | запросы к upstream |
| `mosdns_forward_err_total` | `tag`, `upstream` | ошибка соединения или таймаут; ответ SERVFAIL сюда не входит |
| `mosdns_forward_response_latency_millisecond` | `tag`, `upstream` | гистограмма задержки успешного ответа, корзины 1, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000 мс |
| `mosdns_metrics_collector_query_total` | `name` | запросы цепочки (`main` в этом комплекте) |
| `mosdns_metrics_collector_err_total` | `name` | ошибка шага цепочки |
| `mosdns_metrics_collector_response_latency_millisecond` | `name` | гистограмма задержки цепочки, те же корзины |

В теге v5.3.4 gauge кеша называется `size_current`. Имя `mosdns_cache_cache_size` не регистрируется.
Шаблон берёт сумму и число наблюдений гистограмм (`_sum` и `_count`), не отдельные корзины.

Docker, только вариант compose: `docker.ping`, `docker.containers.discovery[false]`,
`docker.container_info`, `docker.container_stats`. В шаблоне эти элементы выключены.
Агент контейнеры не останавливает и не создаёт.

Списки и фиды безопасности (Threat Intelligence): UserParameter `mosdns.lists` отдаёт JSON
с размером (число активных правил без комментариев), признаком включения и возрастом
`/etc/mosdns/lists/{ru-domains,ads-domains,geoip-ru,threat-domains,threat-ips}.txt`.
Возраст основных списков считается по `/etc/mosdns/lists/.last-update`. Обновлятор записывает эту
отметку после проверки скачанных данных, когда содержимое совпало с рабочим, или после успешной
публикации новых списков. До появления отметки используется время изменения файла списка.
С шаблоном `7.0-5` и обновлённым скриптом метрик триггеры размера и возраста
`ads-domains` отключаются только при публикации файла с единственной строкой
`# ADS_FILTER=off`. Пустой или отсутствующий файл считается ошибкой.

Для `threat-domains` и `threat-ips` обновлятор записывает признаки включения в `lists/.threat-enabled`
до скачивания списков. Файл содержит два числа, по одному на фид. Они отражают настройки
последнего запуска, включая значения из окружения. До появления файла или при повреждении
флагов агент извлекает простые присваивания через `awk`, если `update-lists.conf` доступен для чтения
и является обычным файлом. При недоступной конфигурации и отсутствии корректных флагов оба фида считаются выключенными.
Возраст берётся по отметкам `lists/.last-update.threat-domains` и `lists/.last-update.threat-ips`.
Они сохраняют время последнего удачного скачивания при повторном применении резервной копии.
Первая успешная загрузка или применение существующей копии создаёт отметку. До её появления агент
смотрит время изменения кэша, если каталог доступен агенту, или время изменения активного списка.
Пока TI-фид выключен, его триггеры молчат.

Журнал запросов mosdns для мониторинга не включается.

## Установка на госте (Alpine, OpenRC)

Пакет `zabbix-agent2` лежит в репозитории community. Если `apk` его не видит, раскомментируйте строку
community в `/etc/apk/repositories` и выполните `apk update`. На VM из этого комплекта `curl` уже ставит cloud-init.
Скрипт метрик предпочитает `curl`: он не следует редиректам. BusyBox `wget` редиректы следует, поэтому скрипт его не использует.

```sh
doas apk add zabbix-agent2 curl
doas mkdir -p /etc/zabbix/zabbix_agent2.d /usr/local/libexec
doas cp zabbix/zabbix_agent2.d/mosdns.conf /etc/zabbix/zabbix_agent2.d/mosdns.conf
doas cp zabbix/libexec/mosdns-metrics.sh /usr/local/libexec/mosdns-metrics.sh
doas chmod 0755 /usr/local/libexec/mosdns-metrics.sh
```

В `/etc/zabbix/zabbix_agent2.conf` нужна строка `Include=/etc/zabbix/zabbix_agent2.d/*.conf`.
У пакета Alpine её **нет** (подключён только `zabbix_agent2.d/plugins.d/*.conf`), а его
`HostnameItem=system.run[hostname -f]` падает на узле без FQDN в `/etc/hosts`
(`character ":" is not allowed in host name`), и агент не начинает слушать порт.
`mosdns-zabbix-install` дописывает `Include` в конец главного конфига — тогда `HostnameItem=system.hostname`
из drop-in переопределяет пакетный. При ручной установке добавьте ту же строку сами.

Проверка скрипта на самой машине:

```sh
/usr/local/libexec/mosdns-metrics.sh up
/usr/local/libexec/mosdns-metrics.sh metrics | head
```

`up` печатает `1`, если в ответе есть ряды `mosdns_`, и `0`, если API молчит. Код выхода `up` при этом нулевой,
чтобы элемент Zabbix оставался поддерживаемым и триггер мог сработать по значению.

Дальше замените `CHANGE_ME` в drop-in (раздел ниже) и включите службу:

```sh
doas rc-update add zabbix-agent2 default
doas rc-service zabbix-agent2 start
doas rc-service zabbix-agent2 status
```

Служба OpenRC называется `zabbix-agent2`. Отдельного init-скрипта комплект не подменяет: его даёт пакет.

### Cloud-init

В `params.env` параметр `INSTALL_ZABBIX_AGENT=yes` (по умолчанию `no`) добавляет в user-data три файла
и команду `mosdns-zabbix-install` после `mosdns-firstboot`. Если задать `ZABBIX_SERVER`, `ZABBIX_SERVER_ACTIVE` (и опционально `ZABBIX_HOSTNAME` и PSK-параметры в `params.env`), облачная инициализация сразу подставит их в конфиг вместо `CHANGE_ME`, и служба `zabbix-agent2` запустится автоматически без ручной правки. Иначе до замены `CHANGE_ME` служба не включается. После правки адреса:

```sh
doas rc-update add zabbix-agent2 default
doas rc-service zabbix-agent2 start
```

Доступ к Docker-сокету для мониторинга администратор хоста настраивает отдельно. Членство в группе `docker`
для обычного Docker Engine даёт права уровня root. После обновления ранее установленного агента проверьте
его группы командой `id -nG zabbix` и отзовите доступ, если он больше не нужен.
[Документация Docker](https://docs.docker.com/engine/install/linux-postinstall/#manage-docker-as-a-non-root-user)

## Конфигурация

Файл `zabbix/zabbix_agent2.d/mosdns.conf`:

| Параметр | Что подставить |
|---|---|
| `Server` | адрес сервера Zabbix, с которого разрешены пассивные проверки. Несколько адресов — через запятую |
| `ServerActive` | адрес сервера или прокси для активных проверок. Если в `ZABBIX_SERVER` указана подсеть, задайте `ZABBIX_SERVER_ACTIVE` явно, например `zabbix.example:10051` |
| `Timeout` | 8 секунд, чтобы UserParameter успел прочитать `/metrics` |
| `Plugins.Docker.Endpoint` | закомментирован. Для мониторинга Docker укажите разрешённый агенту Unix-сокет |
| `UserParameter` | `mosdns.api.up`, `mosdns.metrics`, `mosdns.metrics.lld`, `mosdns.lists`, `mosdns.mcp`, `mosdns.socks5.status` |

В `mosdns.mcp` признак установки требует обычного исполняемого файла, а признак автозапуска — файла в runlevel OpenRC или ссылки на него. Каталоги по этим путям не учитываются.

Мониторинг в шаблоне `Mosdns PVE by Zabbix agent 2` задаёт `timeout: 10s` на элементах UserParameter (`mosdns.metrics`, `mosdns.api.up`, `mosdns.lists`, `mosdns.metrics.lld`) поверх `Timeout=8` в `mosdns.conf` и `TIMEOUT=5` в скрипте. Целочисленные счётчики Prometheus используют шаг препроцессинга `MULTIPLIER: 1` после `PROMETHEUS_PATTERN`, чтобы научная запись (`1e+06` от Go `expfmt`) корректно приводилась к `UNSIGNED`. При невозможности прочитать время изменения списка (`stat -c %Y` / `stat -f %m`) или при отметке времени из будущего скрипт отдаёт `"age_sec":null` без вывода в `stderr`.

Команда `mosdns-upgrade --with-zabbix` устанавливает отсутствующий `/etc/zabbix/zabbix_agent2.d/mosdns.conf` (режим `0644`, существующий конфиг не перезаписывается).

> На ранее настроенных агентах после обновления скрипта (`mosdns-upgrade`) добавьте
> `UserParameter=mosdns.lists,/usr/local/libexec/mosdns-metrics.sh lists` в `/etc/zabbix/zabbix_agent2.d/mosdns.conf`
> и перезапустите службу: `rc-service zabbix-agent2 restart`.

`UnsafeUserParameters` не нужен: ключи не принимают аргументы из данных элемента.

<a id="socks5"></a>
### Проверка резервного SOCKS5 на VM и LXC

Начиная с шаблона `7.0-7` агент каждую минуту читает локальные настройки и через SOCKS5
пробует открыть TCP-соединение к числовым адресам группы `forward_doh`.
В `conf.d/forward-foreign.yaml` должен быть ровно один плагин с тегом
`forward_doh` и типом `forward`. При повторе тега или неверном типе агент
возвращает `3` до подключения к прокси.
Достаточно одного успешного CONNECT. Явный порт должен быть в диапазоне
1–65535. Пустой порт после двоеточия и порт `0` исключают цель из проверки.
Если не осталось ни одной подходящей цели, агент возвращает `3`.
На все попытки отведено четыре секунды.
Проверка не зависит от кеша, доступности API или загрузки основного канала.
Она не отправляет DNS-запросов, не проверяет TLS и DoT. Счётчики mosdns
при этом не увеличиваются. В Zabbix передаётся только код состояния.

| `mosdns.socks5.status` | Что означает |
|---|---|
| 1 | Через SOCKS5 доступен хотя бы один адрес DoH |
| 0 | Ни одна попытка не удалась. Проверьте доступность прокси, его ACL и путь до резолверов |
| 2 | Режим `direct` или файл настройки отсутствует. Для штатного Docker sidecar это ожидаемо |
| 3 | Проверьте тип и права каталогов `/etc/mosdns` и `conf.d`, чтение файла политики, числовые `dial_addr`, Python 3 и версию комплекта |

Обновите комплект с агентом и импортируйте [шаблон](templates/mosdns-pve.yaml).
При обновлении существующий drop-in сохраняется. Если ключа ещё нет, добавьте
в `/etc/zabbix/zabbix_agent2.d/mosdns.conf` ровно одну строку

```ini
UserParameter=mosdns.socks5.status,/usr/local/libexec/mosdns-metrics.sh socks5
```

На госте с настроенным резервом разрешите группе агента чтение только файла
политики прокси. Проверьте результат от имени агента, поскольку root читает
файл даже при исходных правах `0600`.

```sh
chown root:zabbix /etc/mosdns/conf.d/dns-proxy.conf
chmod 0640 /etc/mosdns/conf.d/dns-proxy.conf
rc-service zabbix-agent2 restart
su -s /bin/sh zabbix -c '/usr/local/libexec/mosdns-metrics.sh socks5'
```

Убедитесь, что в последних данных узла появилось значение `1`.
Макрос `{$MOSDNS.SOCKS5.MONITOR}` управляет оповещениями. Сбор продолжается во всех режимах.

| Режим | Поведение |
|---|---|
| `2` — автоматический, по умолчанию | Три результата `0` или `3` подряд вызывают тревогу. Статус `2` сбрасывает серию. Тревога о пропаже данных возможна только после статуса `0`, `1` или `3` |
| `1` — обязательный | Три результата, отличных от `1`, вызывают тревогу, включая отключение резерва и удаление файла. Контроль отсутствия данных действует и до первого результата |
| `0` — без оповещений | Обе тревоги отключены |

При обновлении шаблона проверьте макрос на узле. Явное значение `0` или `1`
имеет приоритет. Удалите переопределение, чтобы наследовать автоматический режим.

### PSK

Блок TLS в drop-in закомментирован. Чтобы включить:

1. Создайте ключ на госте, не в Git. Режим `0600`, владелец `zabbix`.
2. Снимите комментарий с `TLSConnect`, `TLSAccept`, `TLSPSKIdentity`, `TLSPSKFile`.
3. `TLSPSKIdentity` — своя строка, не `CHANGE_ME_PSK_IDENTITY`.
4. Тот же ключ и identity пропишите у сервера Zabbix на интерфейсе хоста.

Пока в незакомментированных строках `Server`, `ServerActive` или `TLSPSK*` есть `CHANGE_ME`,
`mosdns-zabbix-install` службу не запускает.

## Импорт шаблона

В версии `7.0-9` все пять элементов возраста списков отбрасывают отсутствующее поле и `null` через `DISCARD_VALUE`. Ноль остаётся допустимым измерением. Если возраст перестал поступать, проверьте часы гостя и доступ агента к отметкам обновления. Триггеры устаревания сравнивают с порогом последнее полученное число.

В версии `7.0-8` исправлен расчёт `mosdns.cache.hit.ratio`. Например,
при трёх запросах и двух попаданиях по устаревшим записям доля попаданий
равна 66,7%. Оба ответа уже вошли в `hit`, поэтому добавлять к нему
`lazy_hit` повторно нельзя. Для исправления формулы достаточно обновить
шаблон. Ранее собранные значения в истории останутся прежними.

Шаблон `zabbix/templates/mosdns-pve.yaml` — экспорт Zabbix 7.0 LTS (`zabbix_export.version: '7.0'`).

В веб-интерфейсе: Data collection → Templates → Import, файл `mosdns-pve.yaml`.
Группа шаблонов `Templates/Applications`. Техническое имя: `Mosdns PVE by Zabbix agent 2`.

Привяжите шаблон к узлу, у которого интерфейс агента смотрит на гостя (порт `10050`).
Для пассивных проверок имя узла в Zabbix может не совпадать с `mosdns`; для активных проверок используется `HostnameItem=system.hostname`, поэтому имя узла в Zabbix должно совпадать с `hostname` машины.

На варианте compose после настройки сокета включите элементы `Docker: ping` и правило
`Docker container discovery`, затем поставьте макрос `{$MOSDNS.DOCKER.MONITOR}` в `1`.
Пока элементы выключены, отсутствие сокета не делает узел неподдерживаемым.

## Макросы

| Макрос | По умолчанию | Когда срабатывает связанный триггер |
|---|---|---|
| `{$MOSDNS.METRICS.INTERVAL}` | `1m` | интервал сбора `/metrics`, проверки API и запросов DNS |
| `{$MOSDNS.DNS.PROBE.NAME}` | `dns.home.arpa` | имя A-записи для проверок DNS |
| `{$MOSDNS.DNS.UDP.IP}`, `{$MOSDNS.DNS.TCP.IP}` | `127.0.0.1` | адреса слушателей UDP/53 и TCP/53 |
| `{$MOSDNS.AGENT.NODATA}` | `5m` | нет `agent.ping` |
| `{$MOSDNS.CACHE.ZERO.TIME}` | `30m` | размер кеша всё это окно равен нулю |
| `{$MOSDNS.LATENCY.MS}` | `500` | средняя задержка цепочки `main`, миллисекунды |
| `{$MOSDNS.LATENCY.TIME}` | `5m` | как долго держится эта задержка |
| `{$MOSDNS.UPSTREAM.ERR.RATE}` | `0.05` | ошибки upstream в секунду |
| `{$MOSDNS.UPSTREAM.ERR.TIME}` | `5m` | как долго держится эта скорость |
| `{$MOSDNS.MEMORY.PUSED.MAX}` | `90` | занятая память, проценты |
| `{$MOSDNS.FS.PUSED.MAX}` | `80` | занятость файловой системы, проценты |
| `{$MOSDNS.DOCKER.MONITOR}` | `0` | `1` разрешает триггеры Docker |
| `{$MOSDNS.DOCKER.NAME.MATCHES}` | `^/?mosdns(-pve)?$` | какие контейнеры обнаруживать |
| `{$MOSDNS.LISTS.INTERVAL}` | `15m` | интервал опроса состояния списков (`mosdns.lists`) |
| `{$MOSDNS.LISTS.STALE.SEC}` | `259200` | порог устаревания `ru-domains`, `ads-domains`, `geoip-ru`, с (3 суток) |
| `{$MOSDNS.THREAT.STALE.SEC}` | `172800` | порог устаревания включённых TI-фидов `threat-domains`, `threat-ips`, с (2 суток) |
| `{$MOSDNS.MCP.MONITOR}` | `0` | `1` включает контроль `mosdns-mcp` (процесс, служба, срок действия TLS-сертификата) |
| `{$MOSDNS.SOCKS5.MONITOR}` | `2` | [Режим оповещений SOCKS5](#socks5) — автоматический, обязательный (`1`) или отключённый (`0`) |
| `{$MOSDNS.MCP.CERT.WARN.DAYS}` | `30` | за сколько дней предупреждать об истечении сертификата `mosdns-mcp` |

## Триггеры

| Имя | Условие |
|---|---|
| mosdns: процесс не запущен | `proc.num[mosdns]=0` |
| mosdns: API /metrics недоступен | `mosdns.api.up=0` (подавляется, если процесс уже не запущен) |
| mosdns: резервный SOCKS5 недоступен | Три неудачи подряд с учётом режима оповещений. Первая успешная проверка закрывает проблему |
| mosdns: нет данных проверки SOCKS5 | Пять минут нет значений `mosdns.socks5.status`. В автоматическом режиме узлы без истории или с последним статусом `2` исключены |
| mosdns: UDP/53 не слушается | нет слушателя UDP/53 |
| mosdns: TCP/53 не слушается | нет слушателя TCP/53 |
| mosdns: ошибки upstream выше порога | скорость суммы `mosdns_forward_err_total` выше макроса |
| mosdns: upstream {tag}/{upstream} ошибки выше порога | то же для одной пары меток |
| mosdns: размер кеша равен нулю | `mosdns_cache_size_current` для `cache_main` равен нулю всё окно |
| mosdns: высокая задержка ответов | средняя задержка цепочки `main` выше макроса |
| mosdns: все зарубежные upstream недоступны | рост попаданий в `cache_servfail` (`mosdns_cache_size_current{tag="cache_servfail"}` / частота попаданий) |
| mosdns: высокая задержка upstream {tag}/{upstream} | средняя задержка конкретного upstream по LLD выше порога |
| mosdns-mcp: служба/процесс недоступен | при `{$MOSDNS.MCP.MONITOR}=1` `mosdns.mcp` или `proc.num[mosdns-mcp]` сигнализирует остановку |
| mosdns-mcp: истекает сертификат TLS | при `{$MOSDNS.MCP.MONITOR}=1` до окончания сертификата меньше `{$MOSDNS.MCP.CERT.WARN.DAYS}` дней |
| mosdns: мало свободной памяти | занятая память выше макроса |
| mosdns: мало места на корневой ФС | занятость `/` выше макроса |
| mosdns: мало места на томе кеша | занятость тома `/var/lib/mosdns` выше макроса |
| Zabbix agent: нет данных | нет `agent.ping` дольше макроса |
| Docker: сервис недоступен | `{$MOSDNS.DOCKER.MONITOR}=1` и `docker.ping=0` |
| mosdns: контейнер {name} не запущен | тот же макрос и контейнер не running |
| mosdns: список {ru-domains,ads-domains,geoip-ru} пуст или отсутствует | число правил в списке равно нулю |
| mosdns: список {ru-domains,ads-domains,geoip-ru} устарел | время с успешного обновления основных списков больше `{$MOSDNS.LISTS.STALE.SEC}` |
| mosdns: TI-фид {threat-domains,threat-ips} включён, но пуст | Фид включён, правил `0` |
| mosdns: TI-фид {threat-domains,threat-ips} устарел | Фид включён, возраст последней успешной загрузки больше `{$MOSDNS.THREAT.STALE.SEC}` |

Средняя задержка считается по отношению скоростей `CHANGE_PER_SECOND` рядов `_sum` и `_count` (что устойчиво к сбросу счётчиков при перезапуске mosdns).
Если новых ответов не было или счётчик только что сбросился, вычисляемый элемент не поддерживается, и триггер задержки не открывается.
Сразу после пустого старта кеш может быть нулевым, пока не пойдут запросы: для этого у триггера есть окно `30m`.

Карта значений `Mosdns service state`: `0` — Down, `1` — Up. Ею пользуются API, слушатели портов, `agent.ping` и `docker.ping`.

## Безопасность

- Порт `10050/tcp` открывайте только с адреса сервера Zabbix. В `Server` не оставляйте `0.0.0.0/0` и не ставьте пустой список.
- PSK включайте, если агент доступен не только из одной административной сети. Ключ и identity в репозиторий не кладите.
- Порт `9099` не пробрасывайте и не добавляйте в `Server`. Скрипт сам отвергает URL не на loopback и не на путь `/metrics`.
- Сборщик вызывает `curl -q` только по `http`. Он игнорирует пользовательский файл настроек curl, включая `location`. Если исходный адрес не вернул `200`, сбор считается неудачным.
- Пользователь `zabbix` читает сокет Docker, но шаблон не вызывает ключей, которые меняют контейнеры.
- Журнал запросов DNS ради метрик не нужен.

## Проверено в бою

<a id="socks5-verification"></a>
### 2026-12-14 — автоматический мониторинг SOCKS5 на двух VM

В Zabbix 8.0.0 сохранили экспорт шаблона `7.0-4` и обновили его до `7.0-7`
без удаления объектов. На обеих VM обновили сборщик и добавили ключ
`mosdns.socks5.status` в конфигурацию Zabbix Agent 2. Перезапустили только
агенты. PID mosdns и контрольные суммы настроек DNS остались прежними.

| Проверка | Результат на каждой VM |
|---|---|
| Запрос с сервера через `zabbix_get` | `agent.ping`, `mosdns.api.up` и `mosdns.socks5.status` вернули `1` |
| Наследование макроса | `{$MOSDNS.SOCKS5.MONITOR}=2` из шаблона без переопределения на узле |
| История штатных опросов с 20:47 до 20:49 МСК | Три результата `CONNECT успешен (1)` подряд с интервалом в минуту |
| Триггеры недоступности SOCKS5 и отсутствия данных | Оба включены, состояние `OK` |

После внеочередного опроса `mosdns.lists` на обеих VM закрылись прежние
предупреждения о пустом `ads-domains` при отключённой антирекламе.

Отдельно от рабочего опроса запустили сборщик от имени агента на обеих VM
с временными конфигурациями. Без файла и в режиме `direct` он вернул `2`,
при ошибке настройки — `3`, при недоступном прокси — `0`. Рабочий прокси
не отключали. Срабатывание и восстановление тревог SOCKS5 при реальном
отказе или прекращении сбора на стенде не проверяли.

### 2026-12-05 — базовый мониторинг

Проверено 2026-12-05 на живом стенде: агент `zabbix-agent2` из пакета Alpine 3.25.0 на двух гостевых VM Alpine 3.25.0
(слушает `10050`, `mosdns-metrics.sh up` отвечает `1` против боевого mosdns v5.3.4), шаблон импортирован в живой
Zabbix 8.0 (формат экспорта 7.0 принимается), узлы под мониторингом: `agent.ping`, `mosdns.api.up`, метрики кеша
и активные проверки работают.

Два требования, подтверждённые практикой:

- Имя узла в Zabbix — короткий hostname (`mosdns-1`), не FQDN: активные проверки ищут узел по `system.hostname`.
- Пакет Alpine не подключает `/etc/zabbix/zabbix_agent2.d/*.conf` и задаёт ломающийся `HostnameItem` —
  `mosdns-zabbix-install` исправляет оба (см. раздел установки).

Имена рядов метрик взяты из исходников тега v5.3.4 и подтверждены живым `/metrics`.
