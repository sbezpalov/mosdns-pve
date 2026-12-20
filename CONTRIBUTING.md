# Как участвовать в разработке Easy Home DNS

Спасибо за интерес к проекту! Перед отправкой PR ознакомьтесь с границами безопасности в [SECURITY.md](SECURITY.md) и общими правилами репозитория в [AGENTS.md](AGENTS.md).

## Порядок работы

1. Создайте ветку от `main` в своём форке или репозитории.
2. Держите изменения сфокусированными: одно логическое изменение на коммит в формате [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `ci:`, `chore:`).
3. Добавьте или обновите офлайн-тест в `tests/` (или `mcp/`), а поведение, заметное пользователю, отразите в [README.md](README.md) и разделе `Unreleased` в [CHANGELOG.md](CHANGELOG.md).
4. Откройте Pull Request по шаблону [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md).

## Локальные проверки

Полный перечень проверок синхронизирован с [`.github/workflows/checks.yml`](.github/workflows/checks.yml) и описан в [AGENTS.md](AGENTS.md) (раздел 5):

- **Shell:** `shellcheck -x ...` и `sh -n` для POSIX-скриптов VM/LXC. CI и pre-commit используют ShellCheck 0.11.0.
- **YAML:** `yamllint -c .yamllint.yaml ...` и `pre-commit run --all-files`.
- **Офлайн-тесты:** `bash tests/render-user-data-test.sh`, `python3 -B tests/test_flatten_dlc.py`, `python3 -B tests/test_threat_feeds.py`, `bash tests/update-lists-test.sh`, `bash tests/install-mosdns-test.sh`, `bash tests/mosdns-ctl-test.sh`, `bash tests/upgrade-kit-test.sh`, `bash tests/zabbix-metrics-test.sh`, `bash tests/zabbix-install-test.sh`, `python3 -B tests/zabbix-template-test.py`, `bash tests/installer-remote-test.sh`, `bash tests/gen-self-signed-cert-test.sh`, `MOSDNS_DOCKER_SMOKE=0 bash tests/docker-test.sh`.
- **PowerShell:** `pwsh -NoProfile -File tests/installer-powershell-test.ps1` проверяет BOM, синтаксис, три режима с `-DryRun`, контрольную сумму архива и изоляцию временных каталогов. Для проверки Windows PowerShell 5.1 используйте `powershell.exe` с теми же аргументами.
- **Go (`mcp/`):** `gofmt -l .`, `go vet ./...`, `go test -race -count=1 ./...`.
- **DNS:** `python3 -B tests/test_dns_offline.py /path/to/mosdns` (с бинарником `mosdns` v5.3.4).

Скрипты, затрагивающие хост Proxmox VE (`build-template.sh`, `deploy-clone.sh`), в PR проверяйте через `--dry-run` и подставные тесты.
Офлайн-тест сборки шаблона требует Perl с модулем `JSON::PP`. Проверить модуль можно командой `perl -MJSON::PP -e 1`.

### Windows и macOS

- **Windows.** Shell-тесты запускайте из Git Bash. Из PowerShell для прямого запуска Python-тестов используйте `py -3 -B`, например `py -3 -B tests/test_threat_feeds.py`. Для проверки настоящей `flock` можно запустить shell-набор в Linux под WSL. Установщик проверяется через `powershell.exe -NoProfile -File` или `pwsh -NoProfile -File` с `-DryRun`.
- **macOS.** Python-тесты запускайте как `python3 -B tests/test_threat_feeds.py`, Go-тесты из `mcp/` как `go test -count=1 ./...`. Для shell-тестов, которые вызывают `stat -c`, `mv -fT` и `sed -i`, нужны GNU-утилиты. Если они установлены через Homebrew, добавьте их в `PATH` текущего сеанса. [coreutils](https://formulae.brew.sh/formula/coreutils), [gnu-sed](https://formulae.brew.sh/formula/gnu-sed), [gnu-tar](https://formulae.brew.sh/formula/gnu-tar).

  ```sh
  export PATH="$(brew --prefix coreutils)/libexec/gnubin:$(brew --prefix gnu-sed)/libexec/gnubin:$(brew --prefix gnu-tar)/libexec/gnubin:$PATH"
  bash tests/render-user-data-test.sh
  ```

Полный Linux-прогон из `checks.yml` служит контрольным для обеих систем. CI также запускает переносимые Python-тесты и модуль MCP на `windows-2025` и `macos-15`, детектор гонок Go на macOS и оба PowerShell на Windows. Тест `tests/update-lists-test.sh` проверяет захват блокировки по файловому дескриптору и отказ при занятой `flock` в Linux. Для `go test -race` нужен C-компилятор и включённый cgo на поддерживаемой платформе.

## Инварианты проекта

- **Безопасность API и сети:** `api.http` в `config.yaml` обязан оставаться на `127.0.0.1:9099` (без публикации наружу); порт `53` отвечает только сетям из `mosdns/lan-clients.txt`.
- **Автоматика умного дома:** не удаляйте и не ослабляйте белый список (`mosdns/allow-domains.txt`) и не ломайте локальную зону `home.arpa`.
- **Целостность и откат:** не ослабляйте проверку SHA-256 / SHA-512, ограничения `0600` на токены/ключи и механизм отката в `update-lists.sh`, `vm/install-mosdns.sh`, `vm/mosdns-ctl.sh` и `vm/upgrade-kit.sh`.
- **Кодировки файлов:** `installer/Install-MosdnsPve.ps1` **всегда** сохраняется в UTF-8 с BOM (совместимость с Windows PowerShell 5.1); все остальные текстовые файлы и скрипты — в UTF-8 с окончаниями строк LF без BOM. Исполняемые скрипты сохраняют режим `100755`.
- **Никаких секретов в Git:** не коммитьте `params.env`, приватные ключи, токены (`*.token`), PSK Zabbix, реальные MAC/серийные номера устройств и дампы querylog.

## Уязвимости

О проблемах безопасности **не пишите** в публичных Issue — следуйте [SECURITY.md](SECURITY.md).
