# AGENTS.md

## Project plans: Taskdown

Plans live in `plans/*.tasks.md` in the Taskdown format
(spec: `~/myshards/TASKDOWN.md`, parser/validator CLI:
`~/myshards/taskdown`). Rules in short:

- Milestone (h1): `# >M1< Name`; task (h1): `# {todo|feature} >M1-T02< Title`;
  subtask (h2+): same grammar, nesting = hierarchy.
- Statuses (first tag, forward-only): `todo → doing → review → done|failed`,
  `dropped`. Terminal statuses are never edited back; a failed task gets a
  NEW task with `retry-of: >ID<`.
- Metadata lists right after a task header: `depends:` / `retry-of:` with
  `>M<n>-T<n><` references. IDs are flat, permanent, never reused.
- `- [ ]` checkboxes are FORBIDDEN; free headings without `{}` are body text.

Validate before committing plan changes:
`~/myshards/taskdown validate plans` (exit 1 on errors).
GUI board: `rake build:dev[tasksdown] && ./bin/apps/tasksdown`.

## Verification of GUI changes

If a change to egui.cr (widgets, overlays, animations, anything visual)
is faster to verify by eye than by script — ask the user to check it.
Do not write verification scripts, do not burn tokens on pixel-diff
screenshot pipelines. The user can look at the window and tell you in
seconds whether it works.


Производительности дебаг сборок всегда хватает, не нужно собирать релиз при разработке и изменениях в репозитории,
только для delivery клиенту затем, то есть в агентской работе почти НИКОГДА

## octo (project CLI)

Приложения на фреймворке собираются нативным инструментом `octo`
(`rake build:cli` → `bin/octo`; логика — stdlib-only библиотека в
`src/egui/cmd/`, её НЕ тянет `require "egui"` — приложения не грузят
билд-тулинг): `octo create <name> --target phone|desktop` (шаблоны в
`templates/`), `octo build desktop|android|ios`, `octo run …` (adb /
simctl, бут эмулятора/симулятора при отсутствии). Платформенные ассеты
(манифест, IME-мост, Info.plist, main.c) живут в
`src/egui/cmd/assets/`; статика iOS — `etc/aarch64-apple-ios/`
(`scripts/build_ios_deps.sh`). Изменения CLI — проверять сборкой
`bin/octo` и тестовым проектом (`octo create` в tmp/), не скриптами.

