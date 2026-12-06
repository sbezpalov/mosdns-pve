# 2026-12-05 — наведение порядка по ai-tooling-starter-kit

Источник: [sbezpalov/ai-tooling-starter-kit](https://github.com/sbezpalov/ai-tooling-starter-kit) 2.2.0 (скрипты `init-ai-tooling`, `init-repo-bootstrap`, навык `repo-tidy`).
Снимок на дату; текущее состояние проекта — в `AGENTS.md`, раздел 4.

## Взято

| Что | Откуда в комплекте | Как адаптировано |
|---|---|---|
| `AGENTS.md` — единый источник правил | `templates/ai/AGENTS.md.tpl` | русские разделы, заполнены по `README.md` и `checks.yml`, без пометок «сделать потом» |
| `CLAUDE.md`, `GEMINI.md`, `.github/copilot-instructions.md` | `templates/ai/` | тонкие файлы-ссылки на `AGENTS.md` |
| `.cursor/rules/000-project.mdc`, `010-safety.mdc`, `.cursorignore` | `templates/ai/.cursor/` | правила про живой Proxmox, `params.env`, порт 9099 |
| `.claude/settings.json`, `.claude/README.md` | `templates/ai/.claude/` | базовый список запретов плюс `params.env`, `qm destroy`, `qm rollback` |
| `.ai/README.md`, `.ai/artifacts/` | `templates/ai/.ai/` | на русском, с индексом артефактов |
| `SECURITY.md`, `CHANGELOG.md`, `.editorconfig` | `templates/repo/` | переписаны под проект; в SECURITY — таблица границ развёртывания |
| `.github/PULL_REQUEST_TEMPLATE.md` | `templates/repo/.github/` | чек-лист про shellcheck, `--dry-run`, секреты |
| `.gitignore` (базовые строки) | `layout.json` | добавлены к существующей строке `/params.env` |
| pre-commit, yamllint | — (идея навыка `repo-tidy`: проверки до коммита) | shellcheck с тем же набором файлов, что в CI; yamllint для YAML-файлов |

## Не взято

| Что | Почему |
|---|---|
| `LICENSE` | на момент начальной настройки был пустой заглушкой; позднее добавлена лицензия `Apache-2.0` перед публикацией |
| `CONTRIBUTING.md`, `CODEOWNERS`, шаблоны issue | у репозитория один мейнтейнер; правила работы уже в `AGENTS.md` |
| `.github/dependabot.yml` | сам начнёт открывать PR; включать стоит по решению владельца |
| `docs/`, `docs/adr/` | документация — один `README.md`, решений для ADR пока нет; пустые разделы только шумят |
| `.ai/manifest.json`, `.claude/commands`, `.claude/agents` | автообновление слоя по комплекту не планируется, пустые папки не нужны |
| yamllint и pre-commit в `checks.yml` | CI не менялся: шаги, которые нельзя проверить на раннере заранее, могут сломать зелёный прогон |
| `.gitattributes` | уже закрепляет LF для всего репозитория |
