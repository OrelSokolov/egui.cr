# change_branding: egui → Octo

План переименования фреймворка **egui-cr → Octo**. Пока только план —
ничего не переименовываем, пока не утверждён.

Важно: Rust-проект [egui](https://github.com/emilk/egui) — это внешняя
сущность (референс-архитектура). Все упоминания *upstream egui* как
проекта остаются как есть; переименовывается только наш бренд
(репозиторий, shard, модуль, окружение).

Особенность имени **octo**: проектный CLI уже так называется — `bin/octo`
(entry point `tools/octo.cr`, логика в `src/egui/cmd/`, шаблоны в
`templates/` его упоминают, описан в AGENTS.md/README). Это не коллизия,
а готовая опора бренда: CLI переименовывать не нужно вообще, меняется
только namespace его кода (`Egui::Cmd` → `Octo::Cmd`) вместе со всем
остальным кодом.

---

## 0. Текущее состояние (замеры)

| Слой | Что | Объём |
|---|---|---|
| Репозиторий | `/Users/oleg/egui.cr`, git remote `OrelSokolov/egui.cr.git` | 1 |
| shard.yml | `name: egui-cr`, version 0.5.2 | 1 файл |
| Код: каталог | `src/egui/` (~140 файлов) → `src/octo/` | 209 файлов упоминают `egui`, ~2 200 вхождений (без учёта регистра) |
| Код: модуль | `module Egui` в ~60+ файлах; `Egui::` — 840 вхождений в src | |
| Код: прочее | `EguiCrActivity` (Android, 6 вхождений), `EguiCrTrayTarget`, `EguiGen` | |
| CLI | `tools/octo.cr` + `src/egui/cmd/` (`module Egui::Cmd`) + `bin/octo` | имя уже целевое, меняется только namespace |
| Подключение | `require "../src/egui"` — 154 (examples+spec+bench), `require "egui"` — в доке egui_gen и у внешних пользователей | ~250 require-строк |
| env-переменные | `EGUI_*` — 28 штук (`EGUI_DPR`, `EGUI_SDF`, `EGUI_MSAA`, `EGUI_EMBEDDED`, …) | src + Rakefile + spec |
| Сборка | Rakefile + backend/*.c + crosspack.yml: `libegui_cr_sokol.a`, `libegui-cr/…` — ~674 вхождения `egui_cr` / `egui-cr` | |
| Скрипты | `scripts/egui_gen.cr` (+ его вызовы из Rakefile/доков) | 1 файл + вызовы |
| Спеки | 152 файла с `Egui::` | spec/*.cr |
| Примеры | 87 файлов с `Egui::` | examples/*.cr, bench/*.cr |
| Доки | README.md, SPEC.md, DEMO.md, LICENSE, PRICING.md, MARKETING-ROADMAP.md, SHARDS-ROADMAP.md, ANDROID_SUPPORT_PLAN.md, METAL.md, VULKAN.md, AGENTS.md, docs/{ARCHITECTURE,ANALYSIS,TERMINAL}.md | 13 файлов |
| Артефакты | `bin/*`, `bin/*.dwarf`, `builds/*.app`, `lib/*.a`, `lib/*.o` | пересобрать, не переименовывать руками |
| История | `plans/completed/*`, `crystal_bug_reports/*`, старые планы в `plans/todo/*` | **не трогаем** (история проекта) |

---

## 1. Целевые имена

| Было | Станет |
|---|---|
| egui-cr (shard, пакет, бренд) | **octo** |
| `src/egui/` | `src/octo/` |
| `module Egui` / `Egui::X` | `module Octo` / `Octo::X` |
| `require "egui"` / `require "../src/egui"` | `require "octo"` / `require "../src/octo"` |
| `EGUI_*` env-переменные | `OCTO_*` |
| `libegui_cr_<name>.a`, `libegui-cr/<app>` | `libocto_<name>.a`, `lib/octo/<app>` |
| `scripts/egui_gen.cr` | `scripts/octo_gen.cr` |
| `EguiCrActivity` | `OctoActivity` |
| `EguiCrTrayTarget` | `OctoTrayTarget` |
| `EguiGen` | `OctoGen` |
| CLI `octo` (`bin/octo`, `octo …`) | без изменений (уже целевое имя) |
| репозиторий `egui.cr` | `octo.cr` (или `octo` — решить) |
| каталог `/Users/oleg/egui.cr` | `/Users/oleg/octo.cr` |

Открытые вопросы (решить до старта):
1. Имя репозитория: `octo.cr` (симметрично старому, подчёркивает Crystal)
   или просто `octo`?
2. ~~`EGUI_*` env: сразу сломать или держать алиасы?~~ — **решено: алиасы
   остаются** (см. §1.1 и этап 3).
3. Имя `octo` в реестре shards и на GitHub: проверить до старта, что
   под этим именем нет конфликтующего Crystal-shard (на shards.xyz);
   бренд CLI уже занят нами самими — это не проблема.
4. `tools/vue2velour.cr` + `examples/vue2velour.cr` + спек: имя содержит
   «velour» — выкинутое имя бренда. Переименовать в `vue2octo` вместе со
   всем или оставить как историческое? (Не мешает механике, чисто
   вопрос поверхности.)
5. Ссылки на upstream egui в доках и комментариях («порт архитектуры egui»)
   — оставить формулировку «inspired by egui (Rust)» и ссылки на upstream.

### 1.1 Алиасы обратной совместимости (остаётся навсегда, не только на релиз)

Старые имена продолжают работать через слой совместимости:

- **env-переменные**: код читает `OCTO_*`, но если переменная не задана —
  фолбэк на старую `EGUI_*` (одна точка: helper вида
  `Octo.env("DPR")` в `src/octo/context.cr` / `cli.cr`; в логах —
  warning «EGUI_DPR is deprecated, use OCTO_DPR» один раз за процесс).
- **`require "egui"`**: компат-файл `src/egui.cr` (после переноса кода в
  `src/octo/`) — просто `require "./octo"`; ломается только если
  пользователь ставил по пути `src/`, что вне shard-установки.
- **Модуль**: `alias Egui = Octo` в `src/octo.cr` — весь старый код
  с `Egui::X` компилируется без правок. Новый код пишем только `Octo::`.
  В предупреждениях о депрекейшене не нуждается: алиас не мешает ничему.
- В доках — раздел «Compatibility» в README: что работает, что считается
  устаревшим.

---

## 2. Этапы

### Этап 0 — базлайн (полдня)
- `rake build:native && rake spec` — зафиксировать зелёное состояние.
- Тег/ветка `pre-octo` для отката.
- Проверить, свободно ли имя `octo` на shards (вопрос §1.3).

### Этап 1 — namespace в коде (самый большой, механический)
- `git mv src/egui src/octo`.
- Замена в `src/`, `spec/`, `examples/`, `bench/`, `tools/`:
  - `module Egui` → `module Octo`; `Egui::` → `Octo::`;
    `include Egui` → `include Octo` (проверить, есть ли такое);
  - `require "../src/egui…"`, `{% unless env("EGUI_EMBEDDED") %}` и т.п.;
  - `env("EGUI_…")` → `env("OCTO_…")` (28 имён, список в §0).
- CLI: `src/egui/cmd/*` переехавшие в `src/octo/cmd/*` получают
  `module Octo::Cmd` автоматом; `tools/octo.cr` — только правка
  require-строк и комментария в шапке. Имя бинарника `octo` не меняется.
- `EguiCrActivity` → `OctoActivity` (Android-слой: Java/Kotlin обёртка
  в crosspack/android-шаблонах; найти по grep).
- `EguiCrTrayTarget`, `EguiGen` — точечно.
- Проверка: `crystal spec` (или `rake spec`) — зелёный.
- Один коммит на этап; замена только по целым словам, чтобы не задеть
  `egui` внутри ссылок на upstream.

### Этап 2 — сборка и нативный слой
- `shard.yml`: `name: egui-cr` → `name: octo`; переписать description
  («immediate-mode GUI for Crystal, inspired by the egui architecture…»);
  пути `lib/egui-cr/…` если есть.
- `Rakefile`: `ARCHIVES` (`libegui_cr_sokol.a` и др. — 674 вхождения
  `egui_cr`/`egui-cr` вместе с backend), пути `bin/`, задачи.
- `backend/*.c`, `backend/shaders/`: include-пути, `spv`-хедеры
  (`EGUI_SDF_MASK_SPV_H`-guard'ы → `OCTO_…`).
- `crosspack.yml`: `name: egui-cr`, maintainer, summary, путь
  `bin/widgets_gallery: ../lib/egui-cr/widgets_gallery`.
- `scripts/egui_gen.cr` → `scripts/octo_gen.cr` + все вызовы
  (Rakefile, доки, шапки сгенерированных файлов `src/gen/*_gen.cr`).
- Локальные статические либы: `lib/libegui_cr_*.a`, `lib/*.o` —
  пересобрать через `rake build:native`, руками не переименовывать.
- `lib/.shards.info`, `shard.lock` — регенерируются (`shards install`).
- Проверка: `rake build:native && rake build:examples` — зелёный.

### Этап 3 — env-переменные и слой совместимости
- Все `EGUI_*` → `OCTO_*` в коде, Rakefile, спеках, доках.
- Helper `Octo.env(name)` (или эквивалент в одной точке): берёт
  `OCTO_<NAME>`, при отсутствии — `EGUI_<NAME>` + разовый
  deprecation-warning в stderr.
- `alias Egui = Octo` в `src/octo.cr`, компат-файл `src/egui.cr`
  → `require "./octo"` (см. §1.1).
- Проверить, что все места чтения env в коде идут через helper
  (grep `env("EGUI_` / `ENV[\"EGUI_` после замены — должно быть 0 вне helper).

### Этап 4 — пользовательская поверхность
- README.md (заголовок «egui.cr — Easy crossplatform GUI…», alt у логотипа),
  SPEC.md, DEMO.md, LICENSE, PRICING.md, MARKETING-ROADMAP.md,
  SHARDS-ROADMAP.md, ANDROID_SUPPORT_PLAN.md, METAL.md, VULKAN.md,
  docs/{ARCHITECTURE,ANALYSIS,TERMINAL}.md, AGENTS.md.
- **README: раздел «Origin» / история проекта.** Тезисы (написать честно,
  не по-маркетинговому):
  - Проект начинался как эксперимент: «попробуем порт подхода egui
    (immediate mode: Context / Ui / Memory / Response) на Crystal —
    посмотрим, что получится».
  - Оказалось, что подход egui критически недостаточен для вменяемой
    производительности *разработки* (не только рендера): immediate mode
    не даёт needed-уровня компонентности, состояния, реактивности и
    переиспользования, которые проект наработал поверх — exml/ecss,
    компоненты, MVC, reactive-слой.
  - От оригинальной идеи (1:1 порт egui) почти ничего не осталось —
    осталась инфраструктура (sokol-драйвер, шрифты, отрисовка) и опыт;
    архитектура выросла в свою.
  - Раздел нужен, чтобы (а) честно отвязать бренд от egui, (б) объяснить
    почему алиасы `Egui::`/`require "egui"` существуют, (в) задать
    ожидания людям, приходящим с Rust-egui.
- Раздел «Compatibility» (см. §1.1): алиасы env и require, что устарело.
- `assets/icon.png` alt-тексты, `assets/*.exml` если упоминают egui.
- HTML-заголовки/окна примеров (title «egui…»), `assets/macos_camera_info.plist`.
- Ссылки `github.com/OrelSokolov/egui.cr` в доках → новый URL (после
  переименования на GitHub, см. этап 5).
- `HTML_ALIASES.md`, `DEMO.md` — сверить демонстрационные пути.
- `vue2velour` (tools/examples/spec) — по решению вопроса §1.4: либо
  переименовать в `vue2octo`, либо оставить (зафиксировать решение здесь).

### Этап 5 — репозиторий и внешние ссылки (требует подтверждения!)
- GitHub: Settings → Rename repository `egui.cr` → новое имя
  (GitHub поставит redirect со старого URL, но shard-ссылки вида
  `github: OrelSokolov/…` в чужих shard.yml лучше обновить).
- Локальный каталог `/Users/oleg/egui.cr` → `/Users/oleg/octo.cr`
  (влияет на абсолютные пути в IDE/скриптах — предупредить).
- Проверить внешние зависимости, если они ссылаются обратно
  (lottie.cr, freetype.cr, nanosvg.cr — их README/примеры).
- Публикация под новым именем (shards, если публиковался).

### Этап 6 — финальная проверка
- `grep -ri egui` по рабочему дереву (исключая `plans/completed`,
  `crystal_bug_reports`, `oracle/`, ссылки на upstream egui **и слой
  совместимости**: `src/egui.cr`, helper `Octo.env`, `alias Egui`) —
  должно остаться ~0.
- Прогнать спек-кейс «алиасы работают»: сборка старого кода с
  `require "egui"` + `Egui::Context` + `EGUI_DPR=2` (без `OCTO_DPR`) —
  компилируется, читает значение, warning в stderr.
- `rake build:native && rake build:examples && rake spec`.
- Собрать и запустить руками: `hello`, `widgets_gallery` (по AGENTS.md —
  глазами проверяет пользователь).
- Android/iOS: `rake android <app>`, `rake ios <app>` — проверить
  `OctoActivity` в шаблонах и манифестах.
- CLI: `rake build:cli && octo create testproj` в tmp/ — что scaffold
  под новым namespace работает.
- Обновить этот файл в `plans/completed/`.

---

## 3. Риски

- **Массовая замена по подстроке** заденет ссылки на Rust-egui. Только
  целые слова: `Egui::`, `module Egui`, `src/egui`, `EGUI_`, `egui_cr`,
  `egui-cr`, `require "egui"`. Свободное слово «egui» в текстах — руками.
- **env-переменные** — внешний контракт (скрипты пользователя, CI).
  Решено: не ломаем — алиасы остаются постоянно (§1.1), не «на релиз».
  Из этого следует: в этапе 6 grep не должен требовать нуля вхождений
  в компат-слое (`src/egui.cr`, helper `Octo.env`, `alias Egui`).
- **Имя каталога репозитория** зашито в абсолютных путях (oracle-скрипты,
  `tmp/*_probe.cr` используют `require "/Users/oleg/egui.cr/…"` — grep
  перед переименованием каталога).
- **Артефакты** (`bin/`, `builds/`, `lib/*.a`) не переименовывать —
  только пересборка, иначе сломаются пути в Rakefile/crosspack.
- **Исторические доки** (`plans/completed/*`, `crystal_bug_reports/*`)
  — не трогаем, это история, а не поверхность продукта.
- Android/iOS-шаблоны crosspack: имя `EguiCrActivity` может сидеть в
  сгенерённых манифестах — проверить сборку обоих платформ.
- **Совпадение с CLI-именем `octo`** — не риск, а опора: CLI уже носит
  целевое имя. Но при grep-контроле (этап 6) не путать: вхождения
  «octo» в CLI/шаблонах — нормальные, целевые.

## 4. Оценка

- Этапы 1–3: один-два вечера механики + прогоны спеков/сборок.
- Этапы 4–5: полвечера на доки + действия на GitHub вручную.
- Этап 6: прогон полного цикла сборки (macOS сначала; Android/iOS отдельно).
