# >M1< Review Inspector: ревью области экрана для AI-контекста

Дев-фича: в работающем приложении выделяешь рамкой область экрана →
фреймворк собирает виджеты в этой области (kind/классы/id/label/rect),
делает скриншот области, пишет комментарий «что не так» — и всё это
хранится на диске (JSON + PNG), чтобы отдать нейронке как контекст
проблемы. Всё в ОДНОЙ панели `ReviewInspector` (не сайдбар-виджет в
pages inspector — решение владельца), список ревью — per-page.

Исследованные строительные блоки (всё есть):

- геометрия всех виджетов: `Memory#widget_rects` /
  `#prev_widget_rects` (SoA-массивы `prv_*`), точечный хит-тест
  `Memory#widgets_at` (memory.cr:1372) — образец для областного запроса;
- идентичность: `Inspector::WidgetMeta` (kind, style_classes,
  id_name, label), пишется лениво при открытом инспекторе
  (`Inspector#record_meta`, `recording=`);
- readback кадра: C-шим one-shot `--screenshot`
  (sokol_shim.c:16126, RGBA top-down, glReadPixels / Metal
  two-phase), PNG-энкодер `Capybara::PNG.encode_rgba`;
- буфер обмена: `SystemPorts::Clipboard.text=`;
- панель: `BaseInspector` (base_inspector.cr), образец —
  `PagesInspector` (pages_inspector.cr), регистрация в
  `Context#pump_inspectors` / `#each_inspector` (context.cr:1963),
  вход из контекст-меню виджета (`Inspector#render_menu_tail`) и
  CLI-флаг по образцу `--page-inspector` (sokol.cr:3300);
- блокировка app-инпута на время выделения: `ctx.modal` +
  `memory.mark_modal` (context.cr:2481) — scrim на Foreground-слое;
- мини-превью PNG с диска: `ImageLoader#submit` (async workers).

Решения (зафиксированы):

- **Папка — `reviews/` в корне ПРОЕКТА ПРИЛОЖЕНИЯ, не фреймворка**:
  ревью принадлежат конкретному приложению (page_id «main/notes»
  voicenotes ≠ page_id другого octo-приложения), складывать их в
  общий корень egui.cr значило бы смешивать ревью всех приложений.
  Разрешение директории: `ENV["EGUI_REVIEWS"]` → иначе родитель
  каталога бинаря, если там octo-приложение (есть `app/pages` —
  dev-бинарь лежит в `<project>/bin/`) → иначе `Dir.current`.
- **Файл — `reviews/reviews.json`** (имя из ТЗ `.reviews.json`, без
  ведущей точки: файл уже живёт в своей папке). Скриншоты —
  `reviews/shots/<page_id>/<review_id>.png` (page_id с `/` → `_`).
- **Desktop-dev only**: инспектор выключен на mobile
  (sokol.cr:3234), Vulkan/Metal-iOS readback — заглушки (шим);
  фича дев-инструментария, релизные сборки её не видят.
- Скриншот области = кроп полного readback-кадра по
  `rect * dpr` (rect в логических пунктах, readback в пикселях
  фреймбуфера; dpr = fb_w / screen.width на момент захвата).
- Устаревание: REFRESH перезахватывает область по сохранённому
  rect, сравнивает SHA1-дайджест пикселей с сохранённым —
  отличается → ревью помечается `stale`. Удаление — только stale
  (решение владельца), плюс «Очистить страницу» целиком.

Отклонения от плана по ходу реализации (зафиксировано):

- `Memory#widgets_in(region, modal_gate : Bool = true)` — добавлен
  параметр: на кадре mouse-up `@modal_open` ещё стоит (наш же скрим),
  гейт вырезал бы все app-виджеты; инспектор зовёт с `false`;
- `Review::Capture` — seam из двух proc (`request`/`poll`), драйвер
  sokol ставит их на `egui_cr_screenshot_capture`/`_poll`/`_free`
  (ядро линкуется в спеках без драйвера); счётчик `MAX_WAIT = 4`
  кадров — фолбэк пустого снимка на Vulkan/iOS-заглушках;
- `ReviewInspector#handle_selection` — release обрабатывается только
  при начатом drag: клик по «Select area» сам является release на кадре
  включения режима (панель рисуется в before_update) и в первой версии
  сбрасывал режим в тот же кадр; поймано спеком на поток выделения
  (`spec/review_spec.cr`, «selection flow»: клик → drag → release →
  диалог → Cancel);
- Правки после первой живой проверки (владелец): (а) заём
  `recording` детектируется собственным флагом, а не переходом
  `@open` (панель открывается внешним `open = true` ещё до
  before_update — переход невидим, все виджеты шли как «?»); возврат
  флага при закрытии — `unless nil?` (сохранённое значение в
  `:hidden`-режиме равно false, truthy-проверка его пропускала);
  (б) диалог: `ctx.modal` центрируется по размеру прошлого кадра, на
  первом кадре карточка выше экрана и footer (Save/Cancel) уходил за
  край — контент уменьшен (превью 160×96, ≤5 строк виджетов, textarea
  3 строки); Esc и клик по скриму = Cancel, scrim вооружается только
  со второго кадра (release, открывший диалог, иначе попадал на scrim
  и отменял его); именованные виджеты в списке — первыми;
- `Context#modal` (фреймворк-уровень, всё приложения): тело,
  переполняющее экран, рендерится в `scroll_area` с оставшимся бюджетом
  высоты — footer (кнопки) всегда на экране; короткие диалоги идут
  прежним путём. Условие входа «карточка ≥ лимита» с гистерезисом:
  строгий `>` давал качели (overflow → scroll → overflow…), т.к. в
  режиме скролла карточка ровно упирается в лимит. Спек
  `spec/modal_scroll_spec.cr`;
- Диалог ревью — КАСТОМНАЯ карточка (решение владельца: генерический
  `ctx.modal` «топорный»): своя рамка с тенью на Foreground-слое,
  шапка (заголовок + ✕), скриншот в собственном «колодце» по размеру
  снимка (не растянутом на ширину карточки), meta-строка, список
  виджетов с маркерами и размерами справа, textarea, действия
  (Cancel / акцентная Save с градиентом). Рендерится под
  DevTools-темой (`with_theme INSPECTOR_THEME`) — раньше шёл в теме
  приложения, и светлый снимок сливался со светлым модалом. Зона
  «снимок + список» скроллится при выходе за бюджет высоты. Проверка
  — headless-растер `Capybara` с фейковым capture-бэкендом
  (кроп-путь тоже отработал);
- `Review#comment` — `property` (диалог присваивает текст после
  создания), `Store#mark_stale` мутирует через индекс (struct-копия);
- спеки: `Dir.mktmpdir` в stdlib 1.22 отсутствует (шард `tmp` не
  подключён — старые спеки с ним уже сломаны), helper `rv_tmpdir` через
  `File.tempname`; `spec/review_spec.cr` — 8 примеров;
- `Digest::SHA1` безусловно — как webfonts/tile_cache (Android больше
  не собирается с `-Dwithout_openssl`); спеки требуют `pkg-config` в
  PATH (`/opt/homebrew/bin`), иначе stdlib-проба OpenSSL роняет линк
  (`EVP_MD_size`, см. Rakefile:542).

Схема JSON (v1):

```json
{
  "version": 1,
  "pages": {
    "main/notes": [
      {
        "id": "r_1735134012_a3f",
        "created_at": "2026-12-25T13:20:01Z",
        "comment": "кнопка записи наезжает на фильтр",
        "rect": {"x": 12.0, "y": 88.0, "w": 316.0, "h": 96.0},
        "dpr": 2.0,
        "window": {"w": 340.0, "h": 670.0},
        "stale": false,
        "screenshot": "shots/main_notes/r_..._a3f.png",
        "digest": "sha1-hex",
        "framework": {
          "program": "voicenotes",
          "title": "Voice Notes",
          "page": "main/notes"
        },
        "widgets": [
          {"kind": "Button", "class": "record.btn", "id": "rec",
           "label": "Записать", "rect": {"x": 12.0, "y": 88.0, "w": 40.0, "h": 40.0}}
        ]
      }
    ]
  }
}
```

# {done|feature} >M1-T01< Review::Store — модель и JSON I/O

`src/egui/review/store.cr` (новый; подключение из egui.cr рядом с
pages_inspector — инспекторы живут в ядре, отдельного opt-in-слоя
не нужно).

- `Review` struct: поля схемы выше; `Rect` → plain-хеш
  (from_json/to_json конвертеры);
- `Store#load(path)` / `#save` — атомарно (tmp + `File.rename`),
  пустой документ при отсутствии файла; загрузка один раз при
  первом обращении, сохранение на каждое изменение;
- API: `#for_page(page_id)`, `#add(page_id, review)`,
  `#mark_stale(page_id, id, digest?)`, `#delete(page_id, id)`,
  `#clear_page(page_id)`; удаление ревью удаляет и PNG;
- id: `"r_<unix_ms>_<rand hex 3>"` — monotone + collision-free.

# {done|feature} >M1-T02< Разрешение директории reviews/

`Review::Store.resolve_dir` по правилу из решений (ENV →
bin-parent-if-octo → cwd), `Dir.mkdir_p` лениво при первой записи
(чтение молча пустое, если папки нет — ревью-режим выключен без
папки). Скриншоты в `<dir>/shots/<page>/<id>.png`.

# {done|feature} >M2-T03< Шим: повторяемый readback без задержки

- depends:
  - >M1-T01<

`src/c_extensions/sokol_shim.c`, секция `--screenshot` (16126):

- `egui_cr_screenshot_free` сейчас НЕ сбрасывает state — после
  первого `--screenshot` атом залипает в 3, повторный захват
  невозможен. Добавить сброс в 0;
- новый `egui_cr_screenshot_capture()` — request с задержкой 0
  (обходит `SH_SHOT_AT`), той же машиной: state 1 → readback после
  sg_commit → state 2; Metal-путь двухфазный (первый вызов только
  retains drawable) — сохранить контракт;
- биндинг в `LibEguiCr` (sokol.cr рядом с 630-ми), для Vulkan
  остаются стаб-заглушки (панель пишет «скриншот недоступен»).

# {done|feature} >M2-T04< RegionCapture: кроп + PNG + дайджест

- depends:
  - >M2-T03<

`src/egui/review/capture.cr`:

- `#request(rect : Rect)` — выставляет «кадр захвата»: на этом
  кадре НЕ рисовать рамку выделения/скрим (pending-флаг в
  ReviewInspector, modal открывается кадром позже), зовёт
  `egui_cr_screenshot_capture`;
- `#poll` на следующем кадре: `screenshot_poll(w, h)` → RGBA
  top-down → кроп `x = rect.x * dpr` (округление, clamp в границы),
  строки копируются построчно → `Capybara::PNG.encode_rgba` →
  запись файла → `screenshot_free`;
- digest: SHA1 (`Digest::SHA1`) пиксельных байтов области — в JSON;
- окно/панель инспектора вне области: панель кусает
  `available_rect` ДО приложения, выделение ограничено
  `ctx.app_screen_rect` — в кроп панель не попадает.

# {done|feature} >M2-T05< Memory#widgets_in(region) — виджеты области

- depends:
  - >M1-T01<

`memory.cr`, рядом с `widgets_at` (1372): тот же цикл по
`@prv_order`, но `rect.intersects?(region)` вместо `contains?`,
гейты clip (clip ∩ region пуст → skip), layer, `@modal_open`;
выход — `Array({Id, Rect})`, сортировка по площади (убыв., как
`widgets_at`). Rect-нормализация: пустое пересечение с нулевой
площадью пропускается.

Мета: `Inspector#meta_for(id)` для kind/классов/id/label; id без
меты (неинтерактивный виджет, interact не звался) — строка
`Id#short_label`, kind «?». Пока панель review открыта —
`ctx.inspector.recording = true`, иначе меты нет.

# {review|feature} >M3-T06< ReviewInspector — панель и регистрация

- depends:
  - >M1-T01<

`src/egui/review_inspector.cr` (по образцу pages_inspector.cr):

- `class ReviewInspector < BaseInspector`: `panel_key
  "review_inspector"`, PANEL_W ~340 (превью + текст), dock :right;
- `Context#review_inspector` / `#review_inspector?` (lazy,
  context.cr рядом с pages_inspector:1857), включение в
  `#pump_inspectors` и `#each_inspector` (1963/1993);
- вход: строка «Inspect Reviews» в `Inspector#render_menu_tail`
  (рядом с «Inspect Pages») + CLI `--review-inspector` по образцу
  `--page-inspector` (sokol.cr:3300) — флаг поднимает
  `inspector_enabled` и `review_inspector.open`;
- старт-состояние: закрыта, `@open = false`.

# {review|feature} >M3-T07< Тело панели: инструмент + список ревью

- depends:
  - >M3-T06<
  - >M2-T05<

`render_header`: «Reviews (N)» + ✕. `render_body`:

- верх: кнопка «Выделить область» (вход в режим M3-T08);
- список ревью ТЕКУЩЕЙ страницы (`ctx.router.current.page_id`):
  строка = превью PNG (ImageView + `ImageLoader#submit(path)`,
  unload при уходе), rect в пунктах, коммент (2 строки, ellipsis),
  бейдж stale (серый «устарело») / свежести;
- клик по строке → детали: полный список виджетов (kind, class,
  id, label, rect) + framework-данные;
- empty state: «Нет ревью для этой страницы»;
- экшены строки: «Обновить снапшот» (M3-T09), «Удалить» (только
  stale — иначе кнопка disabled с тултипом «сначала обнови
  снапшот»); внизу «Очистить страницу» с confirm-модалом.

# {review|feature} >M3-T08< Режим выделения: скрим, рамка, диалог

- depends:
  - >M3-T07<
  - >M2-T04<

В `ReviewInspector#after_update` (панель уже отрисована, оверлей
после всего контента — как `highlight_selected`):

- вход: `ctx.modal("review_select", …)` — fullscreen scrim
  (Foreground-слой, `mark_modal` блокирует app-виджеты), курсор
  crosshair, подсказка «Рамкой выдели проблемную область, Esc —
  отмена»;
- drag: press → rect от origin до `pointer_pos`, clamp в
  `ctx.app_screen_rect`; живая рамка (painter, как
  highlight_selected) + затемнение вне рамки; Esc/клик без
  движения (< 4 px) — отмена;
- mouse-up: `RegionCapture#request(rect)` (кадр захвата чистый —
  скрим/рамку не рисуем) → на следующем кадре poll → PNG записан →
  `Memory#widgets_in(rect)` + меты → модал-диалог коммента:
  textarea «Что не так» + мини-превью сделанного скриншота + список
  найденных виджетов + «Сохранить»/«Отмена»;
- «Сохранить»: `Store#add` (JSON + PNG уже на диске), выход из
  режима; «Отмена»: PNG и данные выбрасываются.

# {review|feature} >M3-T09< REFRESH: перезахват и пометка stale

- depends:
  - >M3-T08<

- «Обновить снапшот» в строке: тот же захват по СОХРАНЁННОМУ rect
  (без нового выделения, скрим не нужен — просто чистый кадр:
  suppress-флаг оверлеев на кадр захвата);
- новый digest ≠ старый → `stale = true` (строка сереет, бейдж
  «устарело»), PNG перезаписывается, старый digest заменяется;
  равен → ревью остаётся свежим;
- stale — условие разблокировки «Удалить» (M3-T07); «Очистить
  страницу» — безусловно, с confirm;
- NB: dpr/resize окна тоже дают diff → ревью честно устаревает
  (область в логических пунктах остаётся той же).

# {done|chore} >M4-T10< Спеки: Store и widgets_in

- depends:
  - >M1-T01<
  - >M2-T05<

`spec/` по образцу существующих (headless, без драйвера):

- Store: round-trip JSON во tmp-директории, add/mark_stale/delete/
  clear_page, атомарность (нет частичных файлов), резолв
  директории (ENV / octo-паттерн через PROGRAM_NAME-stab нельзя —
  параметризовать);
- widgets_in: Ui#add виджеты с известными rect'ами → запрос
  области: пересечение, clip-вырезание, модал-гейт, сортировка.

# {doing|chore} >M4-T11< Ручная проверка в voicenotes (глазами)

- depends:
  - >M3-T09<

Конвенция AGENTS.md: GUI-изменения проверяет владелец. Сценарий:
`cd ~/voicenotes && ~/egui.cr/bin/octo build desktop && ./bin/voicenotes`
→ правый клик → «Inspect Reviews» → выделить область на странице
заметок → коммент → сохранить → проверить `reviews/reviews.json` +
PNG в `reviews/shots/` → перезапуск (список жив, превью грузится) →
изменить страницу → «Обновить снапшот» → stale → удалить → «Очистить
страницу».

