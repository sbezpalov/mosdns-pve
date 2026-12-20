# CLAUDE.md — Easy Home DNS (mosdns-pve)

Правила проекта лежат в `AGENTS.md`; импорт ниже подключает их в каждую сессию Claude Code.

@AGENTS.md

## Особенности Claude
- `.claude/commands/` — слэш-команды, `.claude/agents/` — субагенты (папки создаются по мере надобности).
- Командные настройки — `.claude/settings.json`; личные — `.claude/settings.local.json` (не коммитить).
- Запреты в `settings.json` — ограждение, а не песочница; см. `.claude/README.md`.
