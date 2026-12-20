# AGENTS.md — Easy Home DNS (mosdns-pve)

> Общие инструкции для ИИ-агентов и людей. Codex, Cursor, Kimi Code, Devin/Windsurf, OpenCode,
> DeepSeek Harness, Copilot CLI и другие совместимые с AGENTS.md инструменты читают этот файл сами.
> Claude Code и Gemini CLI подключают его через свои файлы (`CLAUDE.md`, `GEMINI.md`).
> Файл короткий: здесь только то, чего не видно из кода.

## 1. Проект

Комплект для Proxmox VE: скрипты создают мини-VM (Alpine Linux + cloud-init, 1 vCPU, 512 МБ, диск 2 ГБ)
с DNS-маршрутизатором [mosdns v5](https://github.com/IrineSistiana/mosdns) для домашней сети и умного дома.
VM отвечает на локальную зону `home.arpa` и PTR, режет рекламу и трекеры, российские домены отправляет
локальным резолверам, остальные — по DoH/DoT, кеширует ответы и сама обновляет списки с откатом.
Сегмент по умолчанию — `10.10.10.0/24`
(Wiren Board `10.10.10.2`, Home Assistant `10.10.10.3`, VM mosdns `10.10.10.53`).
Главное: DNS не должен ломать автоматику умного дома (облака Aqara, Xiaomi, Tuya, Apple, NTP в белом списке),
а каждая замена бинарника и списков имеет проверку и откат. Подробности и порядок запросов — в `README.md`.

## 2. Стек

- Bash — скрипты на хосте PVE (`build-template.sh`, `deploy-clone.sh`, `deploy-lxc.sh`, `remote-upgrade.sh`, `lib/`, `installer/remote/`) и на VM (`vm/`, `update-lists.sh`).
  Часть скриптов на VM и на узле PVE запускается под BusyBox `sh` / POSIX `sh` (Alpine, OpenRC): CI проверяет их и `shellcheck`, и `sh -n`.
- PowerShell 5.1 / 7 — установщик для Windows (`installer/Install-MosdnsPve.ps1`, обязательна кодировка UTF-8 с BOM).
- Python 3 — только стандартная библиотека для `vm/start-mosdns.py`, `vm/mosdns_kit.py`, `vm/explain-domain.py`, `vm/prepare-cache.py`, `vm/threat-feeds.py`, `vm/flatten-dlc.py` и базовых тестов; для проверки шаблонов и YAML (`tests/zabbix-template-test.py`, `tests/docker-test.sh`) дополнительно нужны `PyYAML` и `yamllint`.
- Go 1.25 — отдельный модуль `mcp/` (MCP-сервер, официальный `github.com/modelcontextprotocol/go-sdk`). В скрипты комплекта не входит.
- YAML — конфигурация mosdns v5 (`config.yaml`, `mosdns/conf.d/`), шаблон cloud-init, шаблон Zabbix 7.0, compose Docker.
- Alpine Linux (cloud-образ nocloud), cloud-init, OpenRC, Proxmox VE 8.x/9.x (`qm`, `pct`, `pvesm`).
- mosdns v5.3.4 в CI (версия и SHA-256 закреплены в `mosdns/mosdns-release.sha256`, который читает `tests/test-dns-release.sh`).
- GitHub Actions (`ubuntu-24.04`), pre-commit (необязательно, повторяет проверки CI).

## 3. Структура

| Путь | Назначение |
|---|---|
| `build-template.sh` | на хосте PVE: создать шаблон VM (скачать образ Alpine, собрать user-data, `qm template`) |
| `deploy-clone.sh` | на хосте PVE: клонировать шаблон, задать IP, шлюз, DNS и запустить |
| `deploy-lxc.sh` | на хосте PVE (Linux): развернуть LXC-контейнер Alpine с mosdns без PowerShell |
| `remote-upgrade.sh` | на Linux/macOS: удалённое rolling-обновление VM/LXC по SSH (`mosdns-upgrade`) |
| `update-lists.sh` | на VM: обновление списков с проверкой и откатом (ставится как `mosdns-update-lists`) |
| `params.env.example` | все параметры; рабочая копия `params.env` в git не попадает |
| `config.yaml` | конфигурация mosdns v5 (цепочка обработки запроса) |
| `mosdns/` | файлы, которые попадают в `/etc/mosdns` на VM: списки, `hosts-home.txt`, `conf.d/` |
| `cloud-init/` | шаблон user-data (плейсхолдеры `@@...@@` подставляет `lib/render-user-data.sh`) |
| `lib/` | общие функции и генератор user-data (работают на хосте PVE) |
| `vm/` | скрипты и службы, которые ставятся на VM: OpenRC, cron, logrotate, `mosdns-ctl`, установщик |
| `installer/` | установщик для Windows (`Install-MosdnsPve.ps1`) и удалённые скрипты PVE/LXC (`installer/remote/`) |
| `docs/` | планы (`roadmap.md`) и архитектурные решения (`adr/`) |
| `tests/` | офлайн-тесты (shell и Python), DNS-тест с настоящим mosdns, `local-test.sh` |
| `mcp/` | MCP-сервер для OpenClaw: модуль Go, тесты, `README.md` |
| `zabbix/` | Zabbix Agent 2: drop-in, скрипт метрик loopback, шаблон 7.0, `README.md` |
| `docker/` | необязательный вариант без VM: образ Alpine, compose macvlan/bridge и Zabbix sidecar (`docker-compose.zabbix.yml`, `Dockerfile.zabbix`), `README.md` |
| `.github/` | CI (`workflows/checks.yml`), релиз (`workflows/release.yml`), `dependabot.yml` и шаблон PR |
| `.ai/`, `.claude/`, `.cursor/`, `CLAUDE.md`, `GEMINI.md` | слой для ИИ-ассистентов, см. «Раскладка инструментов» |
| `README.md`, `SECURITY.md`, `CHANGELOG.md`, `LICENSE` | описание и развёртывание, политика безопасности, история версий, лицензия Apache-2.0 |

## 4. Статус / текущий приоритет

- Easy Home DNS **1.0.0 (2026-12-20)**, см. [описание выпуска](docs/releases/v1.0.0.md). Добавлены профиль `security-only` для VM/LXC, резервный SOCKS5 для внешних DoH/DoT и команды `mosdns-ctl --version` и `about`.
- В 0.2.0 вошли все 3 волны эволюции (HA-пара DNS, `explain`, Split-Horizon, zero-touch MCP/Zabbix, `mosdns_kit.py`, `PVE_FIREWALL`, `aarch64`, CLI `deploy-lxc.sh`/`remote-upgrade.sh`, Docker Zabbix sidecar) и исправления пост-аудита.
- CI (`checks.yml`): `shellcheck`, `sh -n` + `busybox sh -n`, `yamllint`, офлайн-тесты, DNS-тест на `mosdns v5.3.4`, тесты `mcp/` и `Install-MosdnsPve.ps1` (PowerShell 5.1 и 7). Число тестов здесь не фиксируется: смотрите вывод запуска.
- Проверено в QEMU на Alpine 3.25.0: загрузка, cloud-init, SSH, mosdns, Guest Agent, ежедневное обновление списков (`README.md`).
- Развёртывание на настоящем Proxmox VE подтверждено (2026-12-05, база `0.1.0`) на двух узлах (PVE 9.2.32 и PVE 9.2.24;
  предупреждение о версии не мешает установке): установщик `installer/Install-MosdnsPve.ps1` в режиме Vm собрал
  шаблон 9053 и клоны 153; проверки установщика и запросы по сети (локальная зона, PTR, блокировка, DoH, API `9099`
  только на `127.0.0.1`) прошли на обоих стендах.
- Пока проверено только офлайн / через `--dry-run` и подставные команды (на живом стенде не гонялось): режим LXC установщика и `deploy-lxc.sh`, rolling-обновление `remote-upgrade.sh` по реальному SSH, профиль `PVE_FIREWALL`, образы `aarch64` и Docker `macvlan` / Zabbix sidecar в LAN.
- Версия 1.0.0 на реальном PVE не проверялась. При переходе с 0.2.0 сохраните конфигурацию и проверьте план обновления. Перед переходом на второй узел проверьте DNS и восстановление на тестовом узле.
- MCP-сервер есть в `mcp/` (версия `1.0.0`), покрыт локальными тестами Go и проверен на живых гостях Alpine (2026-12-05, база `0.1.0`): служба `mosdns-mcp`
  (TLS + bearer-токен + ACL по ADR 0001) и подключение OpenClaw (`openclaw mcp doctor`: ok). На узле Proxmox VE как таковом
  он не запускался — ему там и не нужно. Офлайн проверены установка бинарника через `vm/install-mcp.sh`
  и установка вспомогательных файлов через `--with-mcp`. Этот флаг оставляет версию бинарника прежней.
- Zabbix Agent 2 проверен в бою (2026-12-05, база `0.1.0`): агенты на гостевых VM (порт 10050, hostname из drop-in),
  шаблон импортирован в живой Zabbix 8.0 (экспорт формата 7.0), мониторинг активен: `agent.ping`, `mosdns.api.up`, метрики кеша
  и активные проверки работают. Имя узла в Zabbix должно совпадать с коротким hostname агента (не FQDN), иначе активные
  проверки не находят узел.
- 2026-12-14 в Zabbix 8.0.0 обновили шаблон с `7.0-4` до `7.0-7`. Обе VM унаследовали
  `{$MOSDNS.SOCKS5.MONITOR}=2`. В репозитории шаблон `7.0-9`. Проверка на стенде относится к `7.0-7`. На каждой VM зафиксированы три успешных минутных опроса подряд,
  оба триггера SOCKS5 включены и в состоянии `OK`. Отказ проверили только на временной конфигурации
  сборщика. [Результаты и границы проверки](zabbix/README.md#socks5-verification).
- Docker Compose есть в `docker/` (`mosdns` v5.3.4, `macvlan`, `bridge` и Zabbix sidecar `docker-compose.zabbix.yml` + `Dockerfile.zabbix`). Это не замена VM. Прогон macvlan и sidecar на домашнем LAN ещё не делался.

## 5. Как вносить изменения (агент)

- Перед правкой прочитайте `README.md` (порядок обработки запроса и ограничения) и затронутый скрипт целиком.
- Проверки из корня репозитория. Все команды синхронизированы с `.github/workflows/checks.yml`:
  ```sh
  shellcheck -x build-template.sh deploy-clone.sh deploy-lxc.sh remote-upgrade.sh update-lists.sh lib/*.sh vm/*.sh \
    vm/openrc-mosdns vm/periodic-mosdns-update-lists tests/*.sh tests/fixtures/*.sh \
    installer/remote/*.sh \
    mcp/scripts/gen-self-signed-cert.sh mcp/openrc/mosdns-mcp \
    zabbix/libexec/mosdns-metrics.sh zabbix/install-agent.sh \
    docker/mosdns-docker.sh docker/apply-params.sh docker/entrypoint.sh \
    docker/mosdns-healthcheck.sh docker/mosdns-restart.sh docker/stock-config.sh
  for script in update-lists.sh lib/pve-guest.sh vm/*.sh vm/openrc-mosdns \
    vm/periodic-mosdns-update-lists tests/openrc-mosdns-test.sh \
    installer/remote/api-check.sh installer/remote/ct-prep.sh installer/remote/dns-check.sh \
    installer/remote/guest-upgrade.sh installer/remote/guest-verify.sh \
    installer/remote/lxc-query.sh installer/remote/probe-guest.sh \
    installer/remote/probe-host.sh installer/remote/qm-query.sh \
    mcp/scripts/gen-self-signed-cert.sh mcp/openrc/mosdns-mcp \
    zabbix/libexec/mosdns-metrics.sh zabbix/install-agent.sh \
    docker/apply-params.sh docker/entrypoint.sh docker/mosdns-healthcheck.sh \
    docker/mosdns-restart.sh docker/stock-config.sh; do
    sh -n "$script"
    # В CI (Ubuntu) также выполняется busybox sh -n "$script"
  done
  yamllint -c .yamllint.yaml config.yaml mosdns/conf.d/*.yaml tests/*.yaml tests/fixtures/*.yaml \
    zabbix/templates/*.yaml docker/docker-compose*.yml \
    .github/workflows/*.yml .github/dependabot.yml .github/ISSUE_TEMPLATE/*.yml \
    .pre-commit-config.yaml .yamllint.yaml
  python3 -B tests/test_mosdns_kit.py
  python3 -B tests/test_package_docs.py
  bash tests/render-user-data-test.sh
  python3 -B tests/test_flatten_dlc.py
  python3 -B tests/test_threat_feeds.py
  python3 -B tests/test_explain_domain.py
  python3 -B tests/test_prepare_cache.py
  bash tests/trial-tree-test.sh
  bash tests/update-lists-config-test.sh
  bash tests/update-lists-test.sh
  bash tests/periodic-test.sh
  bash tests/install-mosdns-test.sh
  bash tests/download-curl-test.sh
  bash tests/lock-path-test.sh
  bash tests/local-preflight-test.sh
  bash tests/install-mcp-test.sh
  bash tests/mosdns-ctl-test.sh
  bash tests/upgrade-kit-test.sh
  bash tests/zabbix-metrics-test.sh
  bash tests/zabbix-install-test.sh
  python3 -B tests/zabbix-template-test.py
  bash tests/installer-remote-test.sh
  bash tests/gen-self-signed-cert-test.sh
  bash tests/docker-test.sh
  bash tests/test-dns-release.sh   # mosdns v5.3.4 со сверкой SHA-256 на Linux, Windows и macOS
  pwsh -NoProfile -File tests/installer-powershell-test.ps1
  ( cd mcp && unformatted=$(gofmt -l .) && test -z "$unformatted" && go vet ./... && go test -race -count=1 ./... )
  ```
  Для Linux нужны Bash, Python 3 (`PyYAML`), `shellcheck`, `yamllint`, `flock`, `jq`, для `mcp/` — Go 1.25, для проверки установщика — `pwsh`. `pre-commit run --all-files` запускает shellcheck и yamllint.
- На Windows (Git Bash) команды из `checks.yml` тоже работают, с оговорками:
  - `python3` из Microsoft Store может быть заглушкой с кодом выхода 9009. Офлайн-тесты проверяют интерпретаторы через `tests/lib-python.sh` (`python3` → `python` → `py -3`) и при необходимости добавляют shim `python3` в PATH. Python-файлы напрямую можно запускать через `py -3 -B`.
  - `shellcheck` — `winget install koalaman.shellcheck`, `yamllint` — `py -3 -m pip install --user yamllint`; `flock` в Git Bash нет, тесты подставляют заглушку сами.
  - `bash tests/test-dns-release.sh` загружает и проверяет Windows-сборку. Уже проверенный `mosdns.exe` можно передать напрямую в `test_dns_offline.py`.
  - Без gcc (`CGO_ENABLED=0`) `go test -race` недоступен — локально запускайте `go test -count=1 ./...`.
- Создание VM и всё остальное, что трогает хост PVE, проверяйте только через `--dry-run` и тесты с подставными командами.
- Меняете логику — меняйте и тест; поведение, видимое пользователю, отражайте в `README.md` и `CHANGELOG.md` (раздел `Unreleased`).
- Закреплённые значения (версия mosdns, SHA-256 в `mosdns/mosdns-release.sha256`, SHA коммитов действий GitHub) обновляйте осознанно и вместе с проверкой суммы.
- Не переписывайте рабочий код и логику ради стиля: правки минимальные, одна логическая правка на коммит (Conventional Commits: `fix:`, `docs:`, `chore:`).
- Работайте непосредственно в локальной ветке `main`. Не создавайте отдельные ветки и PR без явной просьбы владельца.
- Перед каждым коммитом убедитесь, что текущая ветка — `main`. Запустите проверки для этой правки и проверьте `git diff --cached`.
  После успешных проверок сразу зафиксируйте завершённую правку отдельным локальным коммитом. Не выполняйте `git push`.
- Файлы `mosdns/lists/*` — стартовые заглушки, настоящие списки скачивает VM при первом запуске; не заменяйте их большими выгрузками.
- В документах нет заглушек и пометок «сделать потом». Незакрытый вопрос формулируйте в статусе (раздел 4).

## 6. Безопасность (NEVER)

- Коммитить или выводить секреты: `params.env`, приватные SSH-ключи, токены, пароли. В `params.env` ключ задаётся **путём** к публичному ключу;
  в репозитории остаются только `*.example`.
- Класть в репозиторий серийные номера, MAC-адреса, коды и пароли устройств умного дома; в `hosts-home.txt` — только имена и IP.
- Менять рабочую систему без явной команды владельца: хост PVE, запущенные VM и сам DNS работают в режиме «только чтение».
  Без команды не запускать `qm create|clone|start|stop|destroy|rollback`, `pct create|start|stop|destroy|exec`, `pvesm set`, не править `/etc/mosdns` на живой VM,
  не переключать DHCP и DNS сети.
- Публиковать API mosdns (`9099`) за пределами `127.0.0.1` VM: у него нет аутентификации. Доступ — через SSH-туннель
  (`README.md`), любое исключение закрывается файрволом PVE или роутера.
- Открывать порт `53` наружу: mosdns отвечает только клиентам из `mosdns/lan-clients.txt` (остальным `REFUSED`), но это не замена файрвола.
- Включать журнал запросов (`mosdns-ctl querylog on`) и оставлять его включённым: в нём персональные данные.
- Выполнять `git push` без явной команды владельца; использовать `--force`; вливать PR самостоятельно.
- Менять настройки репозитория GitHub: видимость, защиту веток, секреты Actions.
- Ослаблять проверки (SHA-256, sha512 образа Alpine, `shellcheck`, откат при сбое) ради «чтобы заработало».
- Предлагать решения по биллингу GitHub или менять тарифный план. Если GitHub Actions не запускается по лимитам или отчётам
  биллинга — опирайтесь на локальные проверки теми же командами, что в `checks.yml` (раздел 5).

## 7. Критерии готовности

- `shellcheck` и все тесты из раздела 5 проходят; новая логика покрыта тестом.
- `README.md` и `CHANGELOG.md` отражают изменение; в документах нет заглушек и пометок «сделать потом».
- В диффе нет секретов и `params.env`; новые параметры добавлены в `params.env.example` с комментарием.
- Для изменений, которые трогают развёртывание на PVE, в отчёте владельцу указано, что проверено через `--dry-run`, а что ещё нет.

## Раскладка инструментов

Артефакты — в `.ai/artifacts/` (общие для всех инструментов). Подробности — `.ai/README.md`.
Планы, исследования и другие результаты сессий, которые нужно сохранить, кладите туда, имя `YYYY-MM-DD-тема.md` (тема латиницей).
