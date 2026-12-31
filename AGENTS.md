# AGENTS.md

## UI: только exml + ecss

Весь интерфейс приложений — декларативно, Rails-структура `app/`:
страницы `app/pages/*.exml` (main.exml — главная, одна страница или
группа на файл; рендерер принимает весь набор —
`render_routes(ctx, pages, rt)`), общий хром `app/layouts/*.exml`
(рельсовые layout'ы с `<yield/>`, резолвятся от корня проекта по
octo.yml), компоненты `app/components/` (шаблон + класс в src/ или
рядом). Стили — `.ecss`-файл либо инлайн — блок `<style>` внутри
exml-документа (та же грамматика ecss, применяется документ-широко;
отдельный `.ecss`-файл остаётся для diff'ов инспектора). `assets/` —
только статика (иконка, шрифты). Код приложения — только стор
(Runtime: strings/floats/bools/rows) и действия (actions). Прямые
вызовы painter'а в коде приложений и примеров НЕ делать: painter —
внутренность движка, путь к багам и код на выброс. Если словаря
разметки не хватает — кастомный тег (`widget`-регистрация или
Component в `src/components/`), и он тоже рисует через виджеты
(Ui#box/label/button), не через painter. Старая плоская раскладка
(разметка в `assets/`) резолвером поддерживается; новые приложения и
шаблон octo — только `app/`.

## examples/apps/ — примеры-приложения как настоящие octo-проекты

Примеры, которым нужны exml-ассеты (разметка + стили + компоненты),
живут не плоско (`examples/<name>.cr` + `examples/<name>_components/`),
а как полные octo-проекты в `examples/apps/<name>/` — структура как у
`~/quick-sync`: `octo.yml` (name, display_name, id `dev.egui.<name>`,
`entry: src/main.cr`, `framework: ../../..` — три уровня вверх до
корня репо, БЕЗ абсолютных путей), `shard.yml` (`egui-cr:
path: ../../..`), `src/main.cr` — только require +
`Egui.run`, `app/pages/*.exml` — разметка, `app/pages/<name>.ecss` — стили
(отдельный файл ради diff'ов инспектора), `assets/` — статика, README.
Порядок programfiles у билдеров: entry-дерево `src/` типизируется ПЕРВЫМ,
затем все `.cr` из `app/` — поэтому классы, которые entry наследует/
инстанцирует (сам класс приложения и его type-time зависимости:
плеер, библиотека, теги-хелперы), живут в `src/<name>_components/`,
а в `app/components/` — компоненты рантайм-диспетчеризации по образцу
quick-sync (регистрации `widget`, партиалы; используются рендерером
уже после полного тайпинга). Дев-цикл:
`cd examples/apps/<name> && ../../../bin/octo build desktop`, бинарь —
`bin/<name>` проекта (hot-reload `app/pages/` — живое дерево в dev,
staged-копия + `Egui::Assets.embed`-фолбэк в упаковке). Компоненты из
`src/` проекта переиспользуются плоскими примерами (A/B-твины, бенчи,
спеки) через относительные require; компоненты требуют фреймворк тоже
относительно (из `src/<name>_components/x.cr` —
`require "../../../../../src/egui"`): плоская дев-сборка идёт без
CRYSTAL_PATH на `src/`. Поглощённые
tmp-проекты (chat100k) удаляются целиком — дубли и бинари не копятся.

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

## Verification of GUI changes

If a change to egui.cr (widgets, overlays, animations, anything visual)
is faster to verify by eye than by script — ask the user to check it.
Do not write verification scripts, do not burn tokens on pixel-diff
screenshot pipelines. The user can look at the window and tell you in
seconds whether it works.

## Screenshot checkpoints: rake checkpoint (twinshot ≥ 1.4)

Демо-приложения снимаются только по whitelist `CHECKPOINT_APPS` в Rakefile
(новый пример попадает в прогон, когда его туда добавят; живой контент —
FPS/тайминги в дефолтном UI, анимации, ленты — и `stress_scroll` (segfault
под `--screenshot`) вне списка, причины — в комментарии у константы)
встроенным `--screenshot` (PAUSE=1 замораживает время кадра, EGUI_SDF=0 —
снимок не зависит от env оболочки) и сверяются попиксельно гемом twinshot с
именованным чекпоинтом. Конфиг `oracle/screenshots/twinshot.yml`: oracle —
симлинк `checkpoints/current → <name>` (команда `twinshot checkpoint`), current —
свежий снимок (`rake checkpoint:capture`, generate-нога в yml).
`rake checkpoint:create[name]` — заморозить baseline (имя по умолчанию —
таймстамп), `rake checkpoint` — capture + compare, падает списком
расхождений (отчёт `oracle/screenshots/twinshot-report/default/`),
`checkpoint:use|list|drop`; `APPS=hello,notepad` — подмножество. Снимают
только свежие бинарники: старше последнего коммита (или новейшей
незакоммиченной правки исходников) пересобираются флагами build:dev. Чекпоинты
коммитим (это baseline), `current/` и `tmp/` — gitignore. Расхождение =
регресс либо осознанное изменение → новый checkpoint.


Производительности дебаг сборок всегда хватает, не нужно собирать релиз при разработке и изменениях в репозитории,
только для delivery клиенту затем, то есть в агентской работе почти НИКОГДА

Исключение — batch-CLI инструменты (`tools/wpt_runner.cr` → `bin/wpt_runner`,
другие прогонщики-бенчмарки): они CPU-bound и debug-бинарй стоит ~7×
(замер: 18.3 s → 2.7 s на 15 WPT-тестов — пер-пиксельный растр Capybara
в debug не инлайнится). Собирать только `--release`; `rake wpt:build`
следит за этим стампом `bin/.wpt_runner_release` — ручная сборка без
релизного флага перекрывается им навсегда (mtime свежее исходника, но
режим сборки rake по mtime не видит).

## Overflow-клип vs absolute: CSS 2.1 §11.1.1

Крашеный бокс с радиусом режет всю ветку своей скобкой
(`Painter#clip_apply`, включая z-поднятые слои `z < POPUP_LAYER_Z`), НО
absolute/fixed-бокс уходит из-под клипа всех предков, не лежащих на пути
root → его containing block: static-контейнер (тулбар, карточка) НИКОГДА не
режет absolute-ребёнка, чей containing block выше него; containing block
(relative/absolute-бокс) и боксы над ним — режут как раньше. Механика:
`Ui#pos_own_id`/`pos_ancestor` (цепочка позиционированных предков, ссылки
на пуловые Ui, без аллокаций), `Painter#clip_mark(owner)` /
`#clip_mark_owner` (владелец скобки: 0 = static, id = positioned,
CLIP_OWNER_UNKNOWN = окна/картинки — их absolute-дети не покидают),
`#abspos_exempt` в `Ui#placed_box`. Спеки — spec/rounded_clip_spec.cr
(«an absolute panel escapes a static rounded ancestor's clip» и соседние).
Симптом регрессии: у панели видна только тень (ShadowCmd скобка не режет).
Диагностика — дамп команд с clip (Capybara `t.commands`).

## Две зоны окна: панель инспектора и экран приложения

Открытая панель runtime-инспектора (`BaseInspector`: правая колонка /
нижняя полоса) — НЕ поверх приложения, а рядом с ним, как Chrome
DevTools. Окно делится на две зоны, обе в `VisibleScreen`:
`#window_rect` (окно минус системные инсеты — зона, из которой панели
кусают своё место и в которой ограничиваются ИХ собственные попапы:
`Context#with_chrome_screen`, end_frame оборачивает в него
`after_update`) и `#rect` (виртуальный экран ПРИЛОЖЕНИЯ — окно минус
инсеты минус `#chrome`, след панелей). Хром выкусывает
`Context#pump_inspectors` по факту (`#carve_inspector_chrome`: окно
минус оставшийся `available_rect`), в стационарном кадре объект
трансформации переиспользуется (m2-gc). ВСЁ, что приложение привязывает
к «экрану», идёт через `visible_screen.rect` и потому следует за
зоной: `constrain_floating` (popup/window/area), `dropdown_anchor`,
тултипы, база `position:fixed/absolute` (`Ui#box_positioning`), vw/vh,
жесты по кромкам (router), `app_screen_rect` ≡ `visible_screen.rect`.
БЫЛО: хром знал только `app_screen_rect` (модалы/BottomSheet), а
absolute-dropdown с `right="10"` якорился к правому краю ОКНА и уезжал
под панель (z=20 < z=98). Симптом регрессии: попап/меню приложения при
открытом инспекторе обрезан панелью или сдвинут влево от своей кнопки в
панели инспектора (обратный случай — хром не в with_chrome_screen).
Спеки — spec/visible_screen_spec.cr («pump_inspectors carves the open
panel out as chrome» и соседние).

Инспекторы (элементный/pages/states/review) — dev-инструмент: в `--release`
подсистема выключена целиком compile-time (gate в `Sokol.run` рядом с
мобильным branches: `inspector:` приложения и `--*-inspector` флаги
парсятся, но не действуют, F11/F12 и «Inspect …»-хвост контекстного меню
нет). Запись метаданных ленивая (`Inspector#recording`): в режиме
`:hidden` пишут только кадры с открытой панелью, pick-нажатием или
ОТКРЫТЫМ pick-меню (`pick_menu_open?`) — иначе «Inspect …»-строки живут
два кадра, пока `@prev_meta` не обнулится (спеки «keeps the «Inspect …»
tail rows …», inspector_spec.cr).

## Redirects: таблица переходов и dead-page линт

`redirect_to ctx, "main/x"` (макрос, egui/redirects.cr) — единственная
дверь навигации из Crystal-кода: literal адреса копятся в compile-time
таблицу, `Router#route_to` ругается на незадекларированные переходы
(cross-check в рантайме). Dead-page линт (тик в `Context#end_frame`,
после первого routed-кадра) = P \ (E_cr ∪ E_xml ∪ Entry).

ГРАБЛЯ (проверено на FastDrawCast): compile-time таблица читается
через замороженную константу — первый reference-site анализа
фиксирует содержимое НАВСЕГДА, а `redirect_to` в замыканиях действий
(`a["x"] = ->{ … }`) анализируются в самом КОНЦЕ (deferral-очередь
после всего движка и top-level'ов) — никакой сайт чтения не бывает
позже них. Таблица для таких приложений ВСЕГДА пуста, код-открытые
страницы ловили ложный DEAD PAGE. Чинить «ещё одним умным чтением»
бесполезно (проверены блок / proc-аргумент / proc в return-позиции —
все анализируются раньше замыканий). Рабочая семантика:

- href-рёбра exml собираются в РАНТАЙМЕ (static-scan рендерера,
  `declare_markup`) — порядок-независимо;
- страницы, открываемые ТОЛЬКО из кода, объявляет приложение:
  `Egui::Redirects.declare_code_edge("main/x")` один раз при старте
  (до первого routed-кадра);
- встроенная `main/settings/debug` — entry по определению (диплинк
  `--page`), в линт не входит.

Спеки: spec/redirects_spec.cr (там же — трюк top-level-снапшота для
порядка анализа).

## Сборщик мусора: GC=gogc

GC выбирается при компиляции. Дефолт bdwgc — ничего делать не надо.
`GC=gogc rake build:dev[hello]` (и build:release) и `GC=gogc octo
build|run desktop` собирают через форк-компилятор (`GOGC_CRYSTAL=…` —
путь до его бинаря, stdlib рядом; дефолта НЕТ) + рантайм из ШАРДА:
`gogc` (github `OrelSokolov/gogc`) с зависимостью `gcry` (форк
`sdogruyol/gcry` с фиксами gogc — ветка `gogc-write-barrier`) лежит в
`lib/` как обычная зависимость egui.cr, `require "gogc"` резолвится
через CRYSTAL_PATH. Приложение/пример компилируется через
сгенерированную обёртку (`tmp/gcwrap/` в репо, `build/gcwrap/` в
octo-проекте): gcry требуется ДО приложения (контракт app-стороны,
приложения сами gogc не требуют), бинарник получает суффикс `_gogc`,
bdwgc-бинарник не трогается. `GOGC_ROOT` и `tmp/gcpath`-симлинки
удалены. Android/ios кросс-сборки — только bdwgc. Грабли
(pkg-config в PATH) — комментарий `GOGC` в Rakefile.

Синтетическое сравнение сборщиков (bdwgc vs gogc): `bench/gc_synth_bench.cr`
— рендер-цикл с governor'ом, темпящим память приложения до `RAM_MBPS`
(синтетическая скорость памяти — параметр, можно занижать и свипать).
Сборка/свип — `rake gc:build` / `rake gc:bench` (свип RAM_MBPS, таблица +
JSON в `tmp/gc_synth/`); gogc-бинарь — при заданном `GOGC_CRYSTAL` (та же
форк-машинерия). CPU-bound — только `--release`, как wpt_runner. Нагрузка
(ALLOC_MB/LIVE_MB/MUT_KB/FRAMES/MODE) и сетка скоростей (`GC_SYNTH_RATES`)
— env; полный словарь — шапка bench-файла.

## octo (project CLI)

Приложения на фреймворке собираются нативным инструментом `octo`
(`rake build:cli` → `bin/octo`; логика — stdlib-only библиотека в
`src/egui/cmd/`, её НЕ тянет `require "egui"` — приложения не грузят
билд-тулинг): `octo create <name> --target phone|desktop` (шаблоны в
`templates/`), `octo g model <Name> [field:type …]` (генератор моделей:
миграция `db/migrate/` + стаб `src/models/` + вязка require/AR-зависимости,
грамматика полей как в Rails/crails), `octo build desktop|android|ios`
(билдеры скармливают crystal'у ВСЕ .cr под `app/` — `Builder#app_sources`:
programfile'ами после entry, порядок по глубине пути, так что базы
неймспейсов (файлы .cr прямо в `app/components/<ns>/`) тайпятся раньше
компонентов в подпапках — require внутри `app/` не нужен; require уже
перечисленных файлов — no-op),
`octo run …` (adb /
simctl, бут эмулятора/симулятора при отсутствии), `octo logs <device>`
(logcat текущего приложения: pid-фильтр, тег `egui_cr` как фолбэк,
когда процесс не запущен — `src/egui/cmd/logs.cr`). `octo create` кладёт в новый проект
готовую иконку-букву (первая буква display name, `AppIcon.gradient_png`
перезаписывает шаблонную «E» из `templates/*/assets/icon.png`); «E»
остаётся в скаффолде только без SVG-растеризатора на хосте.
Платформенные ассеты
(манифест, IME-мост, Info.plist, main.c) живут в
`src/egui/cmd/assets/`; статика iOS — `etc/aarch64-apple-ios/`
(`scripts/build_ios_deps.sh`). С нуля (новая машина/снесённый tmp/):
пропатченный iOS-компилятор из приватного репо
`OrelSokolov/crystal-mobile` (клон в `tmp/crystal-ios`, ветка
`ios-support`, `make crystal`) + статические зависимости таргетов —
пошагово в `docs/MOBILE_TOOLCHAIN.md`; Android-кросс-сборка ходит
хостовым crystal, патченный компилятор нужен только iOS (и armv7). Иконка приложения — `assets: appicon:`
в shard.yml проекта (ключ carat): `octo build android/ios` рендерит
mipmap/AppIcon из PNG (`src/egui/cmd/appicon.cr`), без ключа —
иконка-буква с градиентом (раздел «appicon-градиенты» ниже; «E»
фреймворка остаётся только если на хосте нет SVG-растеризатора).
`octo deploy example <name> <device>` —
пример из `examples/` как готовое приложение на телефоне (без
octo.yml: конфиг синтезируется на лету — заголовок из имени
markdown → «Markdown», пакет `dev.egui.example_<name>`, иконка-буква
из заголовка; работает из любой директории). Изменения CLI — проверять сборкой
`bin/octo` и тестовым проектом (`octo create` в tmp/), не скриптами.

## C-расширения: src/c_extensions/ (фреймворк) и c_extensions/ (проекты)

Весь C/ObjC-код, линкуемый под Crystal — в `src/c_extensions/`
(сокол/натали-шимы `sokol_shim.c`…, PTY, rlottie-склейка, video_pool,
SPIR-V-шейдеры `shaders/`). Конвейер Rakefile: `src/c_extensions/*.c →
lib/*.o` (архивы `libegui_cr_sokol.a`, `libegui_cr_pty.a`, …), объекты
линкуются в приложение; пути к шимам из билдеров (`cmd/android.cr`,
`cmd/ios.cr`, `builder.cr` — санити-чек) идут через этот же каталог.
Имя «c_extensions» согласовано с флагом `C_EXTENSIONS` (см.
`src/egui/driver/freetype.cr`). Слой WINDOW/рендера на Crystal —
это `src/egui/driver/`, слово «backend» ему больше не принадлежит.

В octo-проектах своя C-шитая кода живёт в `c_extensions/` проекта
(см. quick-sync: `c_extensions/quick_ftp_cert.c → lib/quick_ftp_cert.o`,
сборка в Rakefile проекта, кросс-объекты для мобилы —
`build/<platform>-libs/`). Линк — через `octo.yml`: `host_libs`
(десктоп), `android_libs`, `ios_libs`.

## appicon-градиенты (иконки-буквы)

Иконка-буква генерируется из первой буквы имени + фиксированного
градиента и используется в двух местах: fallback билдеров (проект без
`assets: appicon:`) и `octo create` (запекается в
`assets/icon.png` скаффолда, перезаписывая шаблонную «E»). Курируемый
набор — 69 палитр в `src/octo/gradients.cr` (stdlib-only, отдельный
верхнеуровневый путь `src/octo/`, подключается и в `tools/octo.cr`,
и в приложения напрямую — `require "../src/octo/gradients"`;
буква A–Z/А–Я/0–9 → палитра по индексу, `Octo::Gradients::svg`
собирает иконку для запекания в SVG/PNG/ICO; билдеры octo запекают
её в PNG сами — `AppIcon.gradient_png` (`src/egui/cmd/appicon.cr`,
растеризация host-тулом: qlmanage на macOS, rsvg-convert/inkscape/
ImageMagick на Linux, кэш `build/<platform>/appicon.png`). Источник палитр —
открытая коллекция uiGradients; набор заморожен по итогам ревью —
HTML-оракул для сверки: `appicon_gallery.html` в корне (статичный
близнец без JS, генерится ECR-шаблоном из тех же данных:
`crystal run scripts/make_appicon_oracle.cr` из корня; шаблон —
`assets/appicon_gallery.html.ecr`), живой ревью-стенд:
`examples/appicon_gallery.cr` (`rake appicon_gallery`, UI — exml+
ecss `assets/appicon_gallery.*`).

## screens / mock (HTML-мокапы)

Конвейер мокапов — машинерия фреймворка (`tools/screens/`):
`octo screens init` (скеффолд `screens/` в проекте: `screens.rb`
конфиг, `partials/`, `templates/` витрины), `octo screens gen`
(ruby `tools/screens/gen.rb`: ERB-партиалы → `screens/html/` витрина
+ `fragments/` для конвертеров; контракт «appbody = только виджеты»,
словарь состояний = STATE_WORDS), `octo mock gen` (универсальный
`tools/screens/html2exml.cr`: фрагменты → `assets/mock2/` exml-каркас,
без дизайн-системы). В проекте — только контент; конвенции живут
во фреймворке и эволюционируют вместе с egui.cr. Проверка изменений
машинерии — прогон в живом проекте (quick-sync: `rake screens`,
`rake mock2:shots`) и `octo screens init` в tmp/.



## WPT

При работе с WPT если обнаружен тест с Javascript - его нужно исключать из прогона, wpt-ignore.yaml

Тесты, которые НЕВОЗМОЖНО починить в рамках текущей архитектуры движка
(immediate-mode layout; пример: `text-align: right/center` НА СТРОКЕ
инлайнов — ширина строки не известна до раскладки айтемов), тоже
исключаются из прогона через `wpt-ignore.yaml` и ОБЯЗАТЕЛЬНО
помечаются в `wpt_not_possible.md`: что за тест, почему невозможно,
что понадобится для возврата. Не оставлять такие тесты красными и не
городить под них костыли: тест вернётся в прогон, когда машинерия
появится (условия возврата — в `wpt_not_possible.md`). Отличать от
обычных красных: красный = баг движка, чинится; impossible = архитектуры
нет, выкидывается с пометкой.

Обнаруженные проблемы НЕ ДОЛЖНЫ чиниться костылями, если требуется архитектурное изменение в движке - делаем по образцу 
движков HTML, потому что exml должен расширять обычный HTML, а не быть параллельной его сестрой, таким образом
это относится и к CSS\ECSS, мы должны максимально соблюдать конвенции, это проще чем параллельно разрабатывать что-то
и запоминать как оно работает, плюс проще будет переносить сразу код HTML в приложение


Приоритет в тестах WPT над текущим состоянием движка, движок временный, мы двигаемся в сторону браузерной совместимости ПОЛНОЙ,
поэтому меняй движок даже если что-то сломается, просто делай пометки в wpt_breaking_changes.md
