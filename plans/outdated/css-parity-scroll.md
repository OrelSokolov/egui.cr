# css-parity-scroll.md — HTML-паритет карусели: скролл, снап, hover, блюр

## Цель

Карусель афиши (examples/spaces_arena, порт mooon.by/spaces/arena) и
подобные ей ленты должны выражаться ЧИСТОЙ разметкой exml + ecss — без
аппаратных хаков. Сейчас в examples/spaces_arena.cr их пять: хендлер
`<hscroll>`, покой внутренних Memory-слотов ScrollArea, снап-контроллер,
сенсоры ховера (кнопки s0..s9 + хит-тэст), сэмплированный блюр. План
закрывает недостающие куски движка; по мере готовности кусков хаки из
приложения вычёркиваются. Тег `<img>` (load_image + object-fit cover)
делается параллельно и здесь не дублируется — план только оставляет ему
стыковку (blur-режим для приближения backdrop-filter).

Приоритет-порядок стадий = порядок цен/риска: сначала строка-баг,
затем ядро (скролл), затем каскад (hover), блюр — последним.

## Stage 0 — баг оверлейной рамки: alpha-0 заливка ≠ фон (строка)

`Painter.border_overlay_layers` (src/egui/painter.cr:277) считает
заливку с alpha=0 «фоном под рамкой»: кнопка/бокс с
`background: transparent` + рамкой рисуется залитым диском цвета рамки,
CSS даёт кольцо. Симметрично существующему alpha-0 guard'у для stroke
(painter.cr:271-276, «an alpha-0 border must not push the background
in») — alpha-0 fill не должен включать оверлей-декомпозицию.

- [x] guard в `border_overlay_layers`: alpha-0 `fill`/`fill2` = «фона нет»
- [x] спека: transparent-фон + stroke → кольцо (raster), покой/диск — нет
      (spec/border_sides_spec.cr, «transparent background»)
- [x] в spaces_arena.ecss вернуть честные `background: #00000000` —
      покой стрелок; hover остаётся предвычисленным #575757 (вложенные
      заливки оверлея кладут полупрозрачный фон НА плашку рамки —
      честный rgba(255,255,255,.3) даёт #9a9a9a вместо #575757; это
      отдельная движковая approximation, не Stage 0)

## Stage 1 — публичный API скролл-состояния (убирает покой внутренностей)

Контроллеры приложений читают/пишут приватные соли ScrollArea
(offset = сам id, контент = child(0), h-кинетика = child(6)) —
любая правка scroll_area.cr ломает их молча. Солам — имена и публичный
статический API, контракт в доках `id:` (уже заявлен «for hosts that
need to reach the scroll state directly»).

- [x] константы слотов + `ScrollArea.offset/content_size/viewport_size/
      max_offset/h_velocity/set_offset/scroll_to` (scroll_area.cr, блок
      «host API»)
- [x] settled-детект: снап срабатывает В КАДРЕ окончания glide (внутри
      #render — без внешнего «будильника»), scroll_to снимает цель по
      `animations.running?`
- [x] drive_strip в examples/spaces_arena.cr — на API (16 строк)

## Stage 2 — `<hscroll>` в движке + скрытие баров (убирает апп-хендлер)

Хендлер из spaces_arena.cr — в фреймворковый глобальный тег по образцу
exml_svg.cr/exml_mobile.cr (новый src/egui/exml_scroll.cr, требует
require "egui/exml_scroll"). Атрибуты: `id`, `height` (контентная
высота, бар сверху добавляется), `axis="x|y"` (x — hbar, y — vbar),
`bars="none|overlay"` (`scrollbar-width: none` — bar-cover-хак умирает).

- [x] `widget :hscroll` + `vscroll` (src/egui/exml_scroll.cr, в ядре
      через src/egui.cr)
- [x] `bars: none` (show_bars: false в ScrollArea): без резерва и без
      полос, вьюпорт на всю ширину
- [x] спека: spec/scroll_host_api_spec.cr (слоты, снап, scroll_to,
      viewport без резерва)
- [x] spaces_arena: хендлер и bar-cover вычеркнуты

## Stage 3 — scroll-snap в ScrollArea (убивает снап-контроллер)

CSS `scroll-snap-type: x mandatory` + `scroll-snap-align: start`:
двигается движком, а не приложением. На карусельном кейсе достаточно
snap-шага (позиция k*step, хвост клэмпится к maxTranslate — как
snapGrid Swiper); per-child `scroll-snap-align` — расширение потом.

- [x] `snap_step` у ScrollArea: цель-слот + анимация доводки
      (SCROLL_SETTLE 300 мс), отмена при пользовательском вводе
      (wheel/precise/canvas-drag/thumb), хвост клэмпится в диапазон
- [x] разметка: `snap="360"` на `<hscroll>`
- [x] спека: драг 30 → ровно 0.0; хвост → max (spec/scroll_host_api_spec)
- [x] spaces_arena: контроллер = стрелки через scroll_to

## Stage 4 — `:hover` на ХРОМЕ боксов (убирает сенсоры и sync_hover)

Уточнение по итогам Stage 0-5: containment-hover ЧАСТИЧНО уже есть —
бокс с `:hover`-правилом своего класса сенсит указатель по своему
rect (ui.cr:2256-2270, `Memory#box_hover?`) и переключает state-слой
ВИДЖЕТОВ поддерева (Widget#vars_for, ui.scope_hover_ids). НЕ хватает:
хром самих боксов (background/opacity/visible…) не разрешается с
state-слоем от наведённого предка — только виджеты. Для карусели нужно
`filmcard:hover → fc-hover { visible: true }` (структурный показ
панели) — то есть:
- [ ] Ui#box: ambient scope_hover_ids с наведённым предком →
      resolve_chain(paths, "hover") для ХРОМА бокса (сейчас только
      keyframe_box_vars базового resolve)
- [ ] `visible:`-ключ со state-слоем (style_visible? в exml.cr
      читает только базу — не :hover)
- [ ] спека: вложенный бокс с `:hover`-правилом меняет фон/видимость
      при наведении на предка (capybara hover-события)
- [ ] проверка перфа: сенсинг только у боксов с :hover-правилами
      (уже так), resolve-кэш не ломается

- [ ] Ui#box: если у class-цепочки есть :hover-слой (или явный
      `hover="true"`-атрибут) — interact(Sense.hover) по rect боксa и
      протекание hover в scope_hover_ids детей (механизм fold_hover_
      states/2265 уже это ест)
- [ ] каскад: правило `filmcard:hover …` красит и сам бокс, и детей
      через state-слой предка
- [ ] проверка перфа: interact только у боксов с hover-правилами, не у
      всех
- [ ] спека: box c `:hover`-правилом + вложенный бокс меняют стиль под
      указателем (capybara: hover-события есть)
- [ ] spaces_arena: вычеркнуть s0..s9, sync_hover; `fc-hover`/blur-img
      включаются правилом `filmcard:hover { … visible … }` (или
      state-ключом)

## Stage 5 — class= на `<button>`/`<label>` (убирает боксы-обёртки)

Скоуп стилей наследуется только от предка-бокса: ради двух кнопок
разного вида в разметке плодятся `<box class="fc-buy">`-обёртки.
В HTML class есть у каждого элемента.

- [ ] exml: `class=` у button/label → доп. сегмент в class_paths
      виджета ("button.buy"-путь глубже "button")
- [ ] спека: два `<button class="a">`/`<button class="b">` красятся
      по разным правилам без обёрток
- [ ] spaces_arena: fc-buy/fc-detail-обёртки → class= на кнопках

## Stage 6 — blur: фильтр текстуры ГОТОВ; backdrop-часть осталась

`filter: blur(R)` (blur ИСТОЧНИКА, не фона) — в движке, настоящий
гаусс, оба конца:

- [x] GPU: blur-пайплайн (Metal MSL runtime + GLSL 410/es; Vulkan —
      нет, без SPIR-V) — Dual Kawase: down/up-пирамида RT
      (квад/2^(i+1)), 8 тапов на уровень, O(1) выборок на пиксель
      при любом радиусе; σ = blur/2·ppp (CSS-конвенция), уровни
      n = ceil(log2 σ), дробный остаток — масштаб офсетов. Default-пасс
      на время цепочки приостанавливается (RT нельзя семплить, пока он
      привязан), возобновляется с LOAD (контент и стенсил-брекет
      живы); композит + стенсильный близнец + дизеринг против
      8-битного бандинга (backend/sokol_shim.c, «texture blur
      pipeline»); kind-4 sgl-сегмент (паттерн видео)
- [x] op-протокол: SH_OP_BLUR — прямая дорога и detached-replay
      (egui_cr_pkt_blur; радиус конвертится ppp на стороне драйвера)
- [x] Painter: `ImageCmd#blur` + `Painter#image_blur`; растровое
      CPU-зеркало того же кернела (capybara/images.cr)
- [x] разметка: `<img blur="15">` (exml_img.cr; fit-ветки учтены)
- [x] спека: spec/image_blur_spec.cr — двухцветный источник: граница
      под блюром — смесь, кернел симметричен
- [x] spaces_arena: апп-тег `<img-blur>` (сэмплированное приближение)
      ВЫЧЕРКНУТ — hover-постер на движковом блюре

Остаток Stage 6 (отдельная работа, когда понадобится именно
BACKDROP-filter — блюр лежащего ПОД элементом фона):

- [ ] framebuffer readback (glCopyTexSubImage2D / Metal blit) +
      двухпроходный сепарабельный blur по региональной копии —
      требует offscreen-проходов, которых в бэкенде нет (см. план
      3d support: «the heaviest change»)
- [ ] mips для минифицируемых текстур (480→328 чуть «хрустит» и без
      блюра)

## Финал — чистая разметка карусели

- [ ] examples/spaces_arena.cr: приложение = данные (апишный снимок),
      computed-слоты и экшены стрелок («JS»-слой сайта — паритет);
      все пять хаков вычеркнуты
- [ ] assets/spaces_arena.exml/.ecss — единственный носитель вёрстки
- [ ] UPDATE: этот файл → plans/completed/ по мере закрытия стадий
