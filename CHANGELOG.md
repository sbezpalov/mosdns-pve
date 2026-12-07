# История изменений

Формат — [Keep a Changelog](https://keepachangelog.com/ru/1.1.0/), версии — [SemVer](https://semver.org/lang/ru/).

## [Unreleased]

### Исправлено

- Автозапуск OpenRC и Docker удерживает блокировку до чтения конфигурации mosdns. Запись MCP, переключатели и обновления больше не могут подменить файлы между проверкой снимка и загрузкой плагинов.

- MCP сохраняет снимок до записи или перезапуска. OpenRC восстанавливает неподтверждённые файлы после прерывания MCP, а `mosdns-ctl recover` завершает откат у работающей службы.

- MCP проверяет состав и SHA-256 последнего рабочего снимка до отката. При повреждении снимка `mosdns_reload` восстанавливает файлы из копий перед перезапуском и повторно проверяет готовность.
- MCP готовит копии всех затронутых файлов до первой записи, откатывает изменения при отмене запроса во время проверки и сохраняет причину сбоя отката в ошибке.
- MCP сохраняет владельца и группу файлов на Unix при записи, резервном копировании и восстановлении рабочего снимка, включая конфигурацию `0640` с группой `mosdns`.
- MCP сохраняет исходные режимы файлов при откате и создаёт новые каталоги конфигурации с правами чтения для mosdns при строгом `umask`.
- Переключатели `mosdns-ctl` сохраняют снимок до подтверждения DNS. OpenRC и Docker восстанавливают файлы после прерывания, а `mosdns-ctl recover` завершает откат у работающей службы.
- Сбой `mosdns-firstboot` теперь завершает сценарий cloud-init `runcmd` с ошибкой до установки Zabbix Agent 2.
- В Docker проверка живости и немедленная загрузка списков при старте требуют DNS-ответов по UDP и TCP на порту 53.
- Пробный запуск и контроль гостевых обновлений проверяют DNS по UDP и TCP. Отказ одного транспорта вызывает откат комплекта, бинарника или списков. При откате проверяются прежние адреса и порты.
- Установщик проверяет DNS отдельно по UDP и TCP при развёртывании и обновлении. Автозапуск VM и LXC включается после успешных проверок службы, API и обоих транспортов.
- Проверки API в установщике VM и LXC, при обновлении и в Docker требуют единственную привязку `127.0.0.1:9099`, ответ HTTP 200 и корректный ряд метрик mosdns.
- Автоматический перезапуск OpenRC проверяет состояние обновления до запуска DNS. При прерывании восстанавливаются прежние списки, бинарник и конфигурация комплекта, а mosdns запускается без прав root.
- OpenRC в VM и LXC проверяет привязку API перед запуском и штатным перезапуском. При неверной привязке работающий DNS продолжает отвечать. Автоматический перезапуск процесса загружает проверенную копию основного конфига.
- DNS-тест выбирает общий свободный порт для UDP и TCP с учётом отдельных резервирований Windows. Нативные задания CI на Windows и macOS запускают тот же набор с проверенными по SHA-256 сборками mosdns v5.3.4.
- Docker проверяет `api.http` штатным парсером mosdns перед каждым запуском, включая повторный запуск процесса. При неверной привязке штатный перезапуск сохраняет работающую службу.
- Обновление комплекта сохраняет раздельные привязки UDP и TCP при кавычках вокруг тегов и других допустимых вариантах YAML. При неоднозначных привязках скрипт останавливается до подмены файлов.
- `mosdns-upgrade` сохраняет снимок до завершения обновления. При прерывании OpenRC или следующий запуск установщика восстанавливает прежний набор файлов, включая PTR, даже если новый архив недоступен.
- Пробный запуск проверяет доступность портов DNS и API до старта и после остановки. Сторонний слушатель на пробном порту приводит к отказу от применения изменений.
- OpenRC и `mosdns-install` восстанавливают прежний бинарник после принудительно прерванной подмены. Повторный запуск установщика выполняет восстановление до обращения к GitHub и сохраняет `.prev` до подтверждения новой версии.
- Zabbix измеряет свежесть основных списков по последнему успешному обновлению, даже если содержимое совпало и перезапуск не понадобился. Сбой загрузки или откат сохраняют прежнюю отметку.
- Zabbix подтверждает готовность API и принимает ответ `/metrics` только при наличии корректного ряда `mosdns_`. Обнаружение upstream пропускает повреждённые ряды.
- Если MCP не может сохранить подтверждённый снимок после перезапуска, он сообщает об ошибке и выполняет откат.
- При неудачном перезапуске MCP возвращает прежний сгенерированный PTR или удаляет новый файл до повторного запуска.
- MCP подтверждает готовность службы после перезапуска только по разобранному ответу `/metrics` с рядом mosdns.
- При изменении маршрутов OpenRC и Docker сбрасывают сохранённые DNS-ответы перед запуском mosdns. При прежней маршрутизации кеш переживает перезапуск.
- Штатный внешний маршрут переключается на DoT и при ошибочном DNS-ответе от DoH. `mosdns-upgrade` обновляет прежний штатный `forward-foreign.yaml` по SHA-256 и сохраняет пользовательские версии.
- Актуальные IP-правила проверяются и на ответах из кэша. Запросы к AD-зонам сразу идут на AD DNS. Общий кэш заполняется заново в `state/public-cache.dump`.
- После принудительно прерванной замены списков OpenRC, Docker и следующий запуск обновлятора восстанавливают предыдущий набор из сохранённого снимка.
- Резервные копии TI-фидов обновляются после успешной проверки DNS. Отклонённые наборы не возвращаются при следующем сбое источника.
- При штатной остановке Docker фоновые загрузки списков завершаются с очисткой временных файлов перед остановкой mosdns.
- `deploy-clone.sh` готовит cloud-init в проверенном хранилище до `qm clone` и публикует готовый файл после успешного клонирования.
- `build-template.sh` сохраняет прежний сниппет при сбое создания VM или подготовки её дисков.
- `deploy-clone.sh --start` включает автозапуск VM после успешного старта. Windows-установщик откладывает его до успешных проверок cloud-init, mosdns и DNS.
- Проверка API в установщике обращается к loopback без прокси и требует полный успешный ответ с метрикой mosdns.
- Установщик LXC проверяет тип `rootdir` для хранилища корневого тома контейнера.
- Установщик LXC ограничивает очистку и диагностику ресурсами, созданными и запущенными в текущем развёртывании.
- Установщик LXC включает автозапуск контейнера после успешной первичной настройки mosdns.
- Первичная подготовка LXC создаёт недостающие ключи узла перед `sshd -t` и устанавливает `flock` как отдельный пакет Alpine.
- В Docker `tini` передаёт сигнал остановки под тем же UID, что и mosdns. Контейнер штатно завершает работу с урезанным набором прав.
- Docker-контейнер повторно запускается, если в томе остался закрытый каталог обновления списков, принадлежащий `mosdns`. Новые файлы оператора из доступных каталогов получают владельца `mosdns`.
- `mosdns-docker.sh config` проверяет итоговую конфигурацию с выключенным движком Docker. Тесты обеих сетей Compose могут выполняться в этой среде.
- Docker-обёртка передаёт пути к томам без интерполяции знаков `$`. Недопустимый перевод строки приводит к ошибке подготовки конфигурации.
- Docker-обёртка разрешает относительный `MOSDNS_DOCKER_DATA` от рабочего каталога и передаёт нативные пути к томам из Windows Git Bash.
- CLI и SSH-установщик проверяют и распаковывают одну приватную копию архива комплекта. SSH-установщик передаёт распакованный комплект в `mosdns-upgrade`.
- Общий срок проверки готовности API mosdns применяется к каждому запросу `/metrics`, включая медленный ответ после перезапуска.
- MCP переиспользует HTTP-соединения при опросе `/metrics` и закрывает простаивающие соединения через 30 секунд.
- На Linux MCP и shell-скрипты используют общую блокировку транзакций обслуживания, чтобы параллельное обновление не перезаписывало конфигурацию во время проверки или отката MCP.
- MCP сохраняет предыдущий рабочий снимок конфигурации при ротации и использует его для восстановления, если публикация нового снимка прервалась.
- Установщик создаёт отдельные каталоги для параллельных запусков и сохраняет уже занятый каталог комплекта на узле.
- `mosdns-update-lists` обрабатывает скачанные TI-фиды, когда путь к каталогу конфигурации содержит пробелы.
- Проверки DNS при обслуживании VM/LXC используют порт UDP из `config.yaml`, включая нестандартный `listen` и проверку восстановленной конфигурации после отката.
- `build-template.sh` проверяет доступность Perl-модуля `JSON::PP` перед обращением к PVE и загрузкой образа Alpine.
- Офлайн-тест установщика изолирует сценарии SSH-диагностики от системных `id`, `sudo`, `curl` и DNS-утилит.
- `mosdns-upgrade` при откате восстанавливает прежний `generated/ptr-home.txt` или удаляет новый, в том числе когда `hosts-home.txt` впервые добавлен обновлением.
- `mosdns-upgrade` строит план применения под общей блокировкой обслуживания и сохраняет списки и `listen`, изменившиеся до её захвата.
- Threat feeds (`vm/threat-feeds.py`, `update-lists.sh`): URL, начинающийся с `-h`, обходил валидацию `validate-url` — argparse подкоманд трактовал его как флаг помощи и завершался с кодом 0; подкоманды создаются с `add_help=False`, а вызывающий скрипт передаёт URL после `--`. Точечные `shellcheck disable` для ложных SC2269 (`installer/remote/guest-verify.sh`) и SC2016 (`tests/zabbix-metrics-test.sh`, намеренная тестовая инъекция).

### Добавлено

- В Linux CI проверяются сборка Docker-образа, DNS из соседнего контейнера, изоляция API и жизненный цикл контейнера.
- Нативные задания CI для Windows и macOS проверяют Python и MCP. Windows запускает общий офлайн-тест установщика в PowerShell 5.1 и 7, macOS запускает `go test -race`.
- Zabbix Agent 2 в `zabbix/`: drop-in `zabbix_agent2.d/mosdns.conf` (плейсхолдеры Server/ServerActive и PSK, сокет Docker закомментирован), скрипт `mosdns-metrics.sh` для `http://127.0.0.1:9099/metrics` и мониторинга списков/TI-фидов (`lists`), шаблон Zabbix 7.0 `templates/mosdns-pve.yaml` (мастер-элемент и зависимые элементы Prometheus, списки и возраст TI-фидов с триггерами устаревания, хост, процесс mosdns, Docker выключен макросом). Описание — `zabbix/README.md`. В user-data агент попадает только при `INSTALL_ZABBIX_AGENT=yes`.
- MCP-сервер `mcp/` (`mosdns-mcp`) для OpenClaw на гостевой Alpine: правка локальной зоны `home.arpa` и PTR, upstream и списков доменов, перезагрузка через `mosdns-ctl` с проверкой и откатом, сводка `GET /metrics`. Транспорт stdio и streamable HTTP. ACL по IP/CIDR (по умолчанию loopback), обязательный bearer-токен на всех TCP-слушателях, TLS с самоподписанным сертификатом для удалённого OpenClaw, отдельная ротация журналов `mcp/logrotate-mosdns-mcp`. API mosdns на `127.0.0.1:9099` без авторизации не менялся. Описание — `mcp/README.md`.
- `installer/Install-MosdnsPve.ps1`: установщик для Windows (PowerShell 5.1 и 7). Режим Vm вызывает `build-template.sh` и `deploy-clone.sh`. Режим Lxc создаёт непривилегированный контейнер Alpine (`pveam`, `pct`) и ставит тот же комплект mosdns.
- `tests/installer-remote-test.sh`: офлайн-проверка удалённых скриптов установщика (`dns-check.sh`, `decode-user-data.sh`, `prepare-kit.sh`, `qm-query.sh`, `lxc-query.sh`).
- `installer/Install-MosdnsPve.ps1`: параметры `-Hostname` и `-PtrNets` — переопределяют `VM_HOSTNAME` и `PTR_NETS` из `params.env.example`; валидация имени узла и CIDR IPv4, участие в интерактивных подсказках.
- Условная пересылка DNS-зон на AD DNS: `ad-zones.txt` (суффиксы прямых зон и обратных `in-addr.arpa`) и `conf.d/forward-ad.yaml` (плагин `forward_ad`, адрес-заглушка до настройки). Ветка в `config.yaml` идёт до развилки RU/foreign, наружу эти имена не уходят; локальные PTR из `ptr-nets.txt` сохраняют приоритет, промах PTR в ad-зоне пересылается AD DNS. Пустой список зон полностью выключает пересылку. `tests/test_dns_offline.py` покрывает маршрутизацию (приоритет над foreign, локальный PTR, оба PTR-fall-through).
- MCP (`mcp/`): инструменты `mosdns_show_forward_zones` и `mosdns_set_forward_zone` (add/delete суффикса в `ad-zones.txt`), группа upstream `ad` в `mosdns_set_upstream` (IPv4 или tcp://IPv4); файлы добавлены в реестр отката; версия сервера 0.2.0.
- `AGENTS.md` и слой для ИИ-ассистентов: `CLAUDE.md`, `GEMINI.md`, `.github/copilot-instructions.md`, `.cursor/rules/`, `.cursorignore`,
  `.claude/settings.json`, `.ai/README.md` (по раскладке ai-tooling-starter-kit).
- `SECURITY.md`: границы развёртывания, API mosdns на порту 9099 без аутентификации.
- `.editorconfig`, `.pre-commit-config.yaml` (shellcheck с теми же файлами, что в CI, и yamllint), `.yamllint.yaml`.
- Шаблон PR `.github/PULL_REQUEST_TEMPLATE.md`.
- `docs/roadmap.md`: порядок работ (MCP, Zabbix Agent 2 и Docker Compose реализованы и слиты в `main`; развёртывание на PVE 9.2.32 — последним).
- `docs/adr/TEMPLATE.md` и `docs/adr/0001-mcp-api-auth-and-tls.md`: API mosdns на `127.0.0.1:9099` без авторизации;
  проверка вызывающего на MCP-сервере (токен и/или источник OpenClaw). OpenClaw на той же ноде PVE — unix-сокет
  или localhost без TLS; удалённый OpenClaw — TLS с самоподписанным сертификатом и закреплением. Токен по удалённому
  каналу только поверх TLS; ключ и сертификат в Git не хранятся.
- Вариант Docker в `docker/`: образ Alpine 3.25.0 с mosdns v5.3.4 (amd64 и arm64, SHA-256 в `docker/mosdns-v5.3.4.sha256`), compose macvlan и запасной bridge, тома конфигурации, списков и кеша, параметры из `params.env`. API остаётся на `127.0.0.1:9099` и не публикуется. Описание — `docker/README.md`.
- `LICENSE`: лицензия Apache License 2.0 для открытой публикации репозитория.
- Инфраструктура публичного репозитория: `CONTRIBUTING.md`, шаблоны задач `.github/ISSUE_TEMPLATE/` (`bug_report.yml`, `feature_request.yml`, `config.yml`), `.github/dependabot.yml` (Go-модуль `mcp/` и GitHub Actions), `.github/workflows/release.yml` (выпуск архива комплекта `mosdns-pve_<ver>.tar.gz` со smoke-проверкой через `upgrade-kit.sh --dry-run`, статических сборок `mosdns-mcp` для `linux/amd64` и `linux/arm64` и файла контрольных сумм `SHA256SUMS`) и бейджи CI/Release/License в `README.md`.
- `vm/upgrade-kit.sh` (ставится как `/usr/local/sbin/mosdns-upgrade`): безопасное in-place обновление комплекта на уже развёрнутой VM/LXC из каталога или архива `.tar.gz` (опционально с `--sha256` и проверкой путей, `--dry-run`, `--keep-config`, `--with-zabbix`), сохранением `listen` в `config.yaml` и всех пользовательских списков/токенов, пробным запуском и полным откатом; покрыто тестом `tests/upgrade-kit-test.sh`.
- `installer/Install-MosdnsPve.ps1`: режим `-Mode Upgrade` для обновления уже развёрнутых VM/LXC с Windows по SSH (упаковка или `-KitArchive`, проверка SHA-256 до и после передачи, повышение прав через `root`/`doas -n`/`sudo -n`, `-KeepConfig`, `-WithZabbix`, `-NoRestart`, `-RemoteDryRun`), гостевые скрипты `installer/remote/probe-guest.sh`, `guest-upgrade.sh`, `guest-verify.sh` и офлайн-тесты в `tests/installer-remote-test.sh`.
- Опциональные фиды безопасности (Threat Intelligence) в `update-lists.sh`, `vm/threat-feeds.py`, `config.yaml` и `mosdns/update-lists.conf`: доменные (`THREAT_DOMAIN_URLS`, `lists/threat-domains.txt`) и IP (`THREAT_IP_URLS`, `lists/threat-ips.txt` через `resp_ip` с `THREAT_IP_DROP_PRIVATE=yes`), готовый пример для `hub.mscs.ru`, Bearer-токен из файла `0600` (`curl -K` без редиректов), универсальный `THREAT_CA_FILE` и встроенный публичный `INCO Enterprise Root` ([`vm/inco-enterprise-ca.pem`](vm/inco-enterprise-ca.pem)) со сверкой SHA-256 отпечатка, ограниченный загрузкой TI-фидов; read-only статистика в `mosdns-ctl status` и MCP `mosdns_show_routes`/`mosdns_status`; тесты `tests/test_threat_feeds.py`, расширение `tests/update-lists-test.sh` и `tests/test_dns_offline.py`.

### Изменено

- `.github/workflows/checks.yml`: переход на `apt-get install python3-yaml yamllint` (совместимость с PEP 668 на `ubuntu-24.04`), добавлены проверки `installer/remote/*.sh`, `yamllint` по всем YAML-файлам репозитория, `tests/installer-remote-test.sh`, проверка BOM/AST/`-DryRun` для `installer/Install-MosdnsPve.ps1` и Go-проверки `mcp/` (`gofmt`, `go vet`, `go test -race`).
- `.pre-commit-config.yaml`, `.editorconfig`, `.gitignore`, `.dockerignore`: синхронизирован список shell-скриптов, закреплён `utf-8-bom` для `*.ps1` и табуляция для `*.go`/OpenRC, исключены артефакты/секреты (`.pem`, `.key`, `.ppk`, `mcp/mosdns-mcp.env`, `mcp/mosdns-mcp.exe`) и ненужные каталоги из Docker build context.
- `params.env.example`: секция Docker (сеть macvlan/bridge, родитель, подсеть, режим подстановки параметров, интервал обновления списков).
- `README.md`, `docs/roadmap.md`, `AGENTS.md`, `SECURITY.md`: синхронизирован статус Zabbix Agent 2, Docker Compose, MCP и установщика, актуализирован список проверок и уточнено поведение `firewall=0` на `net0`.
- `README.md`, `docs/roadmap.md`, `AGENTS.md`, `installer/README.md`: зафиксировано подтверждённое развёртывание на Proxmox VE 9.2.32 в режиме Vm (2026-12-05); блокер первого прогона на узле снят.
- `AGENTS.md`, `zabbix/README.md`: зафиксирована боевая проверка Zabbix-части (2026-12-05) — агенты на обеих VM, импорт шаблона в живой Zabbix 8.0, метрики и активные проверки работают; задокументировано требование короткого hostname для имени узла.
- Документация, конфиги по умолчанию и тесты обезличены перед открытой публикацией: сегмент по умолчанию переведён на нейтральный `10.10.10.0/24`, примеры AD-зоны и тестовых стендов — на `corp.example` и `172.16.50.0/24`, удалены имена конкретных домашних узлов и упоминания закрытого статуса репозитория.

### Безопасность

- MCP-сервер (`mcp/`): обязательный bearer-токен на всех TCP HTTP-слушателях (включая loopback) по ADR 0001; проверка регулярного файла и прав `0600` для файла токена и закрытого TLS-ключа; отказ от IPv4-mapped IPv6 в ACL и проверка локального адреса сокета; изоляция окружения дочерних команд (удаление `MOSDNS_MCP_*`); отключение редиректов и прокси на HTTP-клиенте API `9099`.
- `update-lists.sh`, `vm/install-mosdns.sh`, `vm/mosdns-ctl.sh`, `lib/host-common.sh`, `lib/render-user-data.sh`: запрет небезопасных протоколов/прокси в `curl`/`wget`, строгий `umask 077`, проверка путей и отказ от симлинков в установщике и удалённых скриптах `installer/remote/prepare-kit.sh` и `decode-user-data.sh`.
- `docker/Dockerfile`: обёртки `su-exec mosdns:mosdns` для `mosdns-ctl`, `mosdns-update-lists` и `mosdns-restart`, чтобы `docker exec` не оставлял root-файлы в томах; запрет прокси и не-HTTP протоколов в `docker/mosdns-healthcheck.sh`.

### Исправлено

- Core PVE/VM и DNS: исправлены fail-closed переключение в `config.yaml`, ротация логов с правами `mosdns:mosdns`, перезапуск/откат в `update-lists.sh`, `vm/install-mosdns.sh` и `vm/mosdns-ctl.sh`, порядок и валидация параметров в `build-template.sh`/`deploy-clone.sh`, а также изоляция тестов `tests/`.
- MCP-сервер (`mcp/`): единая транзакция с межпроцессной блокировкой на запись, проверку, перезапуск и откат через `WithoutCancel`; проверка занятости Unix-сокета перед удалением; `ReadTimeout` и graceful shutdown; выделенный каталог логов OpenRC `/var/log/mosdns-mcp/`; переносимость сборки и тестов на Windows.
- Zabbix (`zabbix/`): исправлена схема Zabbix 7.0 (`trigger_prototypes` на прототипах элементов, префикс `//` во всех `CALCULATED`-элементах, отдельные rate-элементы для расчёта средней задержки, `CUSTOM_VALUE=0` на счётчиках ошибок, маска Docker LLD `^/?mosdns(-pve)?$`), валидация порта и выход с ошибкой при сбое LLD в `mosdns-metrics.sh`.
- Docker (`docker/`): исправлен разбор флагов после подкоманды в `mosdns-docker.sh`, восьмеричная арифметика IP, первичное обновление списков до цикла ожидания и корректное завершение фонового обновлятора в `entrypoint.sh`, ожидание смены PID в `mosdns-restart.sh`, откат зоны `.lan` при `ENABLE_LAN_ZONE=no` в `apply-params.sh`.
- Установщик (`installer/`): исправлены сохранение сети LXC после перезагрузки (`.pve-ignore.interfaces`, `lxc.sysctl.net.ipv4.ip_unprivileged_port_start=53`), macvlan с `VLAN_TAG` через `${parent}.${VLAN_TAG}`, разбор вывода BusyBox `nslookup` и `REFUSED` в `dns-check.sh`, проброс кода `curl` в `qm-query.sh`/`lxc-query.sh`, сохранение UTF-8 BOM, экранирование аргументов, IPv6 в `scp` и обработка ошибок в `Install-MosdnsPve.ps1`.
- Тесты (`tests/`): `updater()` в `update-lists-test.sh` снова передаёт аргументы вызывающего, поэтому сценарий `--force` действительно проверяется (ранее финальная проверка счётчика перезапусков всегда падала).
- Тесты (`tests/`): переносимость на Windows (Git Bash) — добавлен `tests/lib-python.sh`, который отличает рабочий Python от заглушки Microsoft Store (`python3` с кодом выхода 9009), подбирает `python`/`py -3` и создаёт shim `python3` в PATH офлайн-тестов.
- Удалённые скрипты установщика (`installer/remote/qm-query.sh`, `lxc-query.sh`): точечное подавление ложного SC2016 (shellcheck 0.11) для `sh -c '...'` — подстановки намеренно выполняются shell'ем внутри гостя/контейнера.
- MCP (`mcp/scripts/gen-self-signed-cert.sh`): новая сигнатура `<cert> <key> <FQDN> [IPv4 ...]`; subject сертификата — CN=FQDN узла, SAN — `DNS:<FQDN>` и `IP:` для каждого адреса. Раньше у всех узлов был одинаковый `CN=mosdns-mcp`, и клиент на Node.js в общем бандле доверия принимал только первый сертификат (второй узел падал с `DEPTH_ZERO_SELF_SIGNED_CERT`). Добавлен офлайн-тест `tests/gen-self-signed-cert-test.sh`.
- Zabbix (`zabbix/install-agent.sh`): установщик дописывает `Include=/etc/zabbix/zabbix_agent2.d/*.conf` в конец главного конфига — пакет Alpine этого каталога не подключает, а его `HostnameItem=system.run[hostname -f]` падает без FQDN в `/etc/hosts` (`character ":" is not allowed in host name`), из-за чего агент не слушал порт 10050; `HostnameItem=system.hostname` из drop-in теперь реально переопределяет пакетный. Пути в скрипте переопределяются переменными окружения; добавлен офлайн-тест `tests/zabbix-install-test.sh`.
- Zabbix (`zabbix/templates/mosdns-pve.yaml`): импорт в живой Zabbix 7.0 — шаги `PROMETHEUS_PATTERN` приведены к канонической схеме `[pattern, value]` и `[pattern, function, sum]` (вторым параметром стоял `sum`, а третьим пустая строка, и импорт падал с «value must be one of value, label, function»); `tests/zabbix-template-test.py` теперь валидирует режимы `value/label/function` и имя функции.

## [0.1.0] - 2026-12-05

Первая версия комплекта.

### Добавлено

- `build-template.sh`: шаблон VM Alpine Linux + cloud-init на Proxmox VE (скачивание образа со сверкой sha512, user-data в snippets, `qm template`); режим `--dry-run`.
- `deploy-clone.sh`: полный клон шаблона с собственным user-data, IP, шлюзом и DNS.
- Конфигурация mosdns v5: локальная зона `home.arpa` (опционально `.lan`), PTR для локальных сетей, ACL по `lan-clients.txt`,
  блокировка рекламы и трекеров с белым списком (Aqara, Xiaomi, Tuya, Apple, Wiren Board, NTP), политика AAAA, кеш с lazy cache.
- Маршрутизация: российские домены (v2fly `category-ru`) на локальные резолверы, остальные по DoH с запасным DoT (Cloudflare и Quad9), перепроверка ответов из диапазонов РФ.
- `update-lists.sh`: суточное обновление списков с проверкой, пробным запуском и откатом; `mosdns-install` с проверкой SHA-256 и откатом; `mosdns-ctl` (статус, проверка, переключатели).
- API и метрики mosdns только на `127.0.0.1:9099`.
- Параметры в `params.env` (образец `params.env.example`), README с развёртыванием, настройкой DHCP, проверкой и откатом.
- Тесты: подставные команды PVE, обновление списков и откат, установщик, `mosdns-ctl`, чтение архива v2fly, DNS на настоящем mosdns v5.3.4.
- CI GitHub Actions `checks.yml`: shellcheck, `sh -n`, офлайн-тесты и DNS-тест с закреплённой SHA-256 mosdns.
