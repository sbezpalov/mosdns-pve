# .ai/ — слой для ИИ-ассистентов

**Источник истины — [`../AGENTS.md`](../AGENTS.md)**. Остальные файлы только связывают инструменты,
которым нужна своя точка входа, или добавляют подробности для конкретного инструмента.

| Инструмент | Файл | Артефакты |
|---|---|---|
| Codex (Desktop / CLI / IDE) | `AGENTS.md` (читает сам); при необходимости `.codex/config.toml` | `.ai/artifacts/` |
| Cursor / `cursor-agent` | `AGENTS.md` (читает сам); `.cursor/rules/*.mdc`; `.cursorignore` | `.ai/artifacts/` |
| Kimi Code (Desktop / CLI) | `AGENTS.md` (читает сам) | `.ai/artifacts/` |
| Claude (Code / Cowork) | `CLAUDE.md` (импорт `@AGENTS.md`); `.claude/` | `.ai/artifacts/` |
| Gemini CLI / Antigravity | `GEMINI.md` (импорт `@AGENTS.md`); Antigravity читает `AGENTS.md` | `.ai/artifacts/` |
| Devin / Windsurf | `AGENTS.md` (читает сам) | `.ai/artifacts/` |
| VS Code / GitHub Copilot CLI | `AGENTS.md` где поддерживается; мост `.github/copilot-instructions.md` | `.ai/artifacts/` |
| OpenCode | `AGENTS.md` (читает сам) | `.ai/artifacts/` |
| DeepSeek Harness | `AGENTS.md` (читает сам); `.agents/skills/` (читает сам); при необходимости профили `.dsh/` | `.ai/artifacts/` |
| Aide (устарел, архивирован) | открывать `AGENTS.md` вручную; поддерживаемого контракта инструкций нет | `.ai/artifacts/` |

## Правило
Проект меняется → правьте **`AGENTS.md`**. Особенности инструмента → файл этого инструмента.
Общие правила в файлах инструментов не дублируются. Настройки рантайма добавляйте только под конкретную
потребность репозитория. Артефакт — сохранённый результат сессии (план, исследование, дифф, список задач).
`manifest.json` в этот репозиторий не добавлен: обновлять слой по комплекту автоматически не планируется.

<!-- Ниже — специфика репозитория. -->

## Индекс артефактов

Записи отражают состояние проекта на дату создания. Актуальные версии и результаты проверок приведены в [AGENTS.md](../AGENTS.md).

| Артефакт | О чём |
|---|---|
| [`artifacts/2026-12-05-starter-kit-tidy.md`](artifacts/2026-12-05-starter-kit-tidy.md) | что взято из ai-tooling-starter-kit при наведении порядка, что нет и почему |
| [`artifacts/2026-12-07-dialog-action-log.md`](artifacts/2026-12-07-dialog-action-log.md) | журнал диалога, команд и результатов за 7 декабря 2026 года |
| [`artifacts/2026-12-07-production-readiness.md`](artifacts/2026-12-07-production-readiness.md) | подтверждённые исправления, локальные проверки и открытые риски готовности |
