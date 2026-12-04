# wpt_breaking_changes

Движковые изменения под браузерную совместимость (WPT), которые меняют
существующее поведение/визуал не-WPT сцен. Новые записи сверху.

## 2026-12-04 — боксы html/body, content-box у placed_box, CB = padding-box, blockification inline, inline-padding (`html_doc.cr`, `ui.cr`, `wpt_runner.cr`)

- **`<html>`/`<body>` — настоящие CSS-боксы** (`html_doc#document`,
  `#walk_body`, `#canvas_box_style`): корневой элемент рендерится
  `ui.div` со своими декларациями (position/width/height/margin/
  border — группа `abspos-containing-block-initial`: abspos-корень с
  рамкой больше не разваливается), body — такой же бокс внутри него
  (UA-дефолт `margin:8px` подсыпается ПЕРЕД авторскими декларациями).
  background-группа из стилей бокса вычитается — ею владеет
  canvas-пропагация (иначе двойная отрисовка паттерна).
- **`#placed_box`: `width`/`height` = content-box** (`ui.cr`): раньше
  definite-экстент считался габаритом painted-rect (рамка внутрь), а
  потоковый путь считал его content-box (рамка наружу) — abspos-бокс
  с рамкой был на 2×border меньше потокового двойника
  (`abspos-containing-block-initial-005`). Теперь outer = width +
  хром; размеры для right/bottom-пиннинга — внешние (margin-box).
- **`#placed_box`: проценты width/height — против containing block**:
  раньше резолвились против ambient flow-региона (высота = бездонный
  остаток потока — `height:50%` у fixed-бокса читал полмиллиона px);
  теперь против `placement.containing` (CSS ICB / padding-box
  позиционированного предка).
- **containing block для abspos-потомков = padding-box** (`ui.cr`,
  `child.pos_context` у relative/sticky): раньше origin стягивался на
  margin-box и размер включал рамку; теперь — контентная область
  (`abspos-containing-block-initial-007/009f`: `bottom:0` у abspos
  body садится на padding-box нижнего края, проценты — против
  padding-box ширины/высоты).
- **Харнесс WPT — `central_panel(scroll: false)`** (`tools/wpt_runner.cr`):
  у браузерного ICB нет полосы под скроллбар — flow-регион документа
  теперь полный вьюпорт (800px), а не 792. Чинит систематические 8px
  (`width:100%` на корне, canvas right/bottom — бывшие «известно
  красным» `background-position-001/002` и хвосты bg-pos-206/208).
- **Blockification abspos inline** (`html_doc#render_inline`):
  inline-элемент с `position:absolute/fixed` выходит из строки placed
  box'ом в гипотетической статической позиции (курсор строки), со
  своей box-лексикой — `hypothetical-inline-alone-on-second-line`.
- **Inline `padding-left/right`** (`html_doc#nested_inline`): тот же
  allocate-приём, что у replaced-элемента (#render_img_inline) —
  inline-бокс растёт по горизонтали. Ограничение: фрагментация
  inline-бокса по строкам (border/padding на КАЖДЫЙ фрагмент —
  `box/ltr-basic`: span через `<br>` с паддингами по 5/10px на
  фрагменты) пока не моделируется — 5 bidi-тестов box/ltr-*, rtl-*
  известны красными.
- **`Ui#flush_flow_gap`: sibling-каналы чистятся ДО allocate** —
  добавленный в `#allocate_space` вызов `#apply_flow_gap` применял тот
  же prev-маргин второй раз (зазор после `<p>` удваивался: 16 → 32,
  `hypothetical-inline` уезжал на строку вниз).

## 2026-12-04 — UA margin-дефолты, paint-order absolute, canvas-якорь, валидация `background-image` (`html_doc.cr`, `ui.cr`, `html.cr`)

- **UA `body {margin: 8px}`** (`html_doc#canvas_box_style`): бокс body
  несёт браузерный дефолт по всем сторонам, когда документ не
  объявил своих маргинов — страницы без `<style>`-маргинов «сжались»
  от края вьюпорта на 8px со всех сторон, как в браузере.
- **`p`-рамка — CSS-маргины, не allocate** (`html_doc#p_frame`):
  ведущий `1em` резервируется flow-маргином (коллапс с предыдущим
  сиблом и с верхним маргином body — `Ui#flush_flow_gap` доносит его
  до строки-обёртки, раньше терялся), хвостовой пишется в prev-канал
  (`Ui#record_flow_trailing_margin` — собственный резерв бокса его
  не перетирает). Чисто-текстовый `<p>` идёт тем же путём, что и
  смешанный (раньше — лейбл-фаст-путь с другим ритмом).
- **`apply_flow_gap`/`flush_flow_gap` в tight flow без item_spacing**:
  база вычитания — `flow_spacing` (0 в документе), не theme
  `item_spacing` (6px призрачного зазора между блоками ушли).
- **Paint-order `position: absolute`** (`html_doc#show`): `Ui#layer`
  документа поднят в z=1 — раньше absolute-боксы красились слоем
  z=0 (фоном), ПОД обычным контентом; теперь в ambient контента,
  по DOM-порядку.
- **Клип out-of-flow бокса** (`ui.cr#placed_box`): боксы с
  containing block = ICB (нет positioned-предка) красятся по экрану,
  скролл-клип на них не действует (CSS: клипуют только overflow-clip'ы
  между боксом и ЕГО containing block'ом).
- **canvas-фон: якорь только по корню** (`html_doc#propagation_anchor`):
  маргин `<html>` сдвигает паттерн canvas (`background-body-002`),
  маргин `<body>` — НЕТ (`background-position-001/002`: линия от края
  canvas, body-рамка двигает поток, не паттерн). Клип паттерна — весь
  экран, не клип панели.
- **CSS error handling для `background-image`** (`Html#declarations`):
  значение обязано быть `none` или списком url()/gradient() —
  `url(x.png) repeat` (хвост шортката в длинном свойстве) отбрасывает
  объявление целиком (`background-image-005`).
- **`render_img`: `position: absolute/fixed`** на replaced-элементе —
  img выходит из строки через placed box (`background-bg-pos-204`
  и refs).

Известно красным после этого захода:
- `background-position-001/002`, `background-bg-pos-206/208` —
  хвостовые 48–120px: `visible_screen` резервирует 8px под скроллбар
  (792 вместо 800) — вьюпорт-referencing тесты (`width:100%` на ICB,
  canvas right/bottom) систематически на 8px уже; лечится overlay-
  семантикой ScrollArea (не трогал — app-риски);
- `background-attachment-applies-to-012` — inline-block 2in в строке
  садится на 16px ниже браузерного (baseline inline-block = нижний
  margin edge; у движка cross-centering строки).

## 2026-12-04 — border-width: font-relative единицы, отрицательные значения, гейт `border-color` без стиля (`html.cr`, `stylesheet.cr`)

- **`em`/`ex`/`%` в ширине бордера** (`Html#border_len` →
  `StyleLength#resolve_at(fonts:)`): раньше `border_len` брал только
  абсолютные единицы (`absolute_px`) — `1em`/`6ex` считались
  невалидными, ширина падала в `medium` (3px). Теперь font-relative
  единицы резолвятся против computed `font-size` элемента (финальное
  значение `font-size`/`font` шортката деклараций, порядок не важен),
  `ex` меряется через семейный стек элемента (`ctx.fonts_for(family)`,
  не родительский ambient) — `6ex` при Ahem 20px = 96px (sxHeight
  0.8em). `%` — против ширины Ui.
- **Отрицательная ширина бордера — invalid** (`-1px`, `-1ex`): раньше
  `to_f64?` съедал, теперь nil → сброс в initial (`medium`), по CSS.
- **`border-color`/`border-width` без `border-style` больше не
  рисуют рамку** (`Html::BoxParams#legacy_stroke`, гейт в `Ui#div` и
  `BoxParams#stroke_sides?`): CSS initial `border-style: none` —
  цвет/ширина сами по себе ничего не красят (было: рамка красилась,
  если объявлен хоть цвет). Engine-легаси spelling `stroke:` красит
  как раньше (`legacy_stroke`). Не-WPT стили вида
  `border-color: red` без стиля погаснут — писать `border-style:
  solid`.

## 2026-12-04 — tight_flow, слои z, `em`/`ex`, canvas-фон (`ui.cr`, `html_doc.cr`, `html.cr`, `stylesheet.cr`, `fonts.cr`, `crystalfonts.cr`, `wpt_runner.cr`)

- **Tight flow документа** (`Ui#tight_flow`, `html_doc#show`): документ
  идёт в CSS-модели потока — продвиг только размерами контента, без
  engine `item_spacing` (между блоками, строками wrap'а и через
  `<br>`; зазоры — только margin'ы). Дефолт движкового виджета-потока
  не тронут (флаг выключен вне html-пути). `Html#p`/`p_frame`:
  маргины теперь CSS UA `1em` (было 0.35 line-height) — параграфы в
  документах «разъехались» до браузерного ритма.
- **Слои z со сдвигом +1** (`ui.cr`, `html_doc#show`): ambient-слой
  контента документа — 1, canvas-фон — 0; CSS `z-index` теперь ложится
  слоем `n + 1` (в flow-пути и positioned-пути) — отрицательный z
  рисуется НИЖЕ обычного контента (было: клампился в 0 и выигрывал
  порядком push'а). Не-WPT сцены с явным `z:` поднимутся на один слой
  — порядок между собой не меняется.
- **`em`/`ex` в `StyleLength`** (`stylesheet.cr`): юниты `em`/`ex` +
  безюнитный `0`. `em` читает ambient font-size; `ex` — x-height
  (`Fonts#x_height_at`, дефолт 0.5em; `CrystalFonts` — OS/2
  `sxHeight` первичной грани). Длины `background-position`
  (`ox`/`oy`) теперь едут `StyleLength?` до paint-сайтов, где
  резолвятся против ambient шрифта (было: только px на этапе парса —
  `1em` в шорткате молча терялся). `background_position_spec`
  возвращает `StyleLength?`.
- **computed font-size ранов по цепочке** (`html_doc#computed_font_size`):
  размер шрифта рана считается по всем декларациям `font-size` вверх
  по цепочке (px/pt/em/rem/ex), относительные юниты — против
  enclosing computed размера, `ex` — против x-height СЕМЬИ СВОЕГО
  УРОВНЯ (html `20px Ahem` → body `2.5ex` = 40px, даже если ран сам
  serif). Раньше читался только ближайший decl (`css_px`: px/pt/em/rem,
  em от 16px) — цепочки `ex`/относительные em давали неверный кегль.
- **canvas-пропагация фонового изображения** (`html_doc#canvas_background_image`):
  фон `<html>`, иначе `<body>` (цветовая нога была — `canvas_fill`,
  картинка нет) — тайлится по всему canvas первым законом кадра,
  `background-position` длины резолвятся против computed шрифта
  источника.
- **`<p>` со смешанным контентом** (`html_doc#render_block`): `<p>`
  с элементами-детьми (`<br>`/`<img>`/`<span>`) идёт inline-run путём
  — чисто-текстовый фаст-путь (`only_text`) молча выбрасывал `<br>`.
  Туда же: `css_style` больше не выходит рано при пустом `@rules` —
  inline-стили применялись только если в документе есть `<style>`.
- **`img` в block flow** (`html_doc#render_block`): blockified `img`
  (`display: block`, `position: absolute`) рендерится `render_img`'ом —
  раньше падал в «unknown block» и рисовал пустой div.
- **`wpt_runner`**: `window_padding = 0` — вьюпорт браузера без
  панельной хром-обводки (отступ страницы даёт UA margin/body).

## 2026-12-04 — CSS-модель бордера, абсолютные единицы, `<link>`/`@font-face`, line-height ранов (`html.cr`, `html_doc.cr`, `stylesheet.cr`, `rich_text.cr`, `raster.cr`)

- **Бордер красится только при ненулевом стиле** (`html.cr`,
  `BoxParams#style_on`): CSS initial `border-style: none` — ширина
  (`border: 25px`, `border-width`) и цвет (`border-color`) без стиля
  больше НЕ рисуют рамку; `border-style: <keyword>` включает её.
  Цвет без объявления падает в `currentColor` (чернила), ширина — в
  `medium` (3px). Инлайн-стиль движкового размета `stroke:`-без-стиля
  рамку терял (раньше рисовался 1px дефолтом) — CSS-семантика
  победила.
- **Абсолютные единицы в бордерах** (`stylesheet.cr#absolute_px`,
  `html.cr#border_len`): `border: 1in`, `border-top-width: 2cm`,
  `thin/medium/thick` парсятся (96px/inch reference), раньше читался
  только `px`/число — `1in` молча давал 0. Таблицы
  (`html_doc.cr#cell_border_v`) считают тем же парсером.
- **`<link rel="stylesheet">` + `@font-face`** (`html_doc.cr`):
  внешние локальные таблицы стилей читаются, root-absolute url
  (`/fonts/ahem.css`) резолвится против suite root (`root_dir`),
  `@font-face` регистрирует семейство — локальный файл синхронно
  (deferred-путь + `fonts_changed!`), http(s) — через `WebFonts.load`.
  Headless-раннер получил `ctx.font_loader` (CrystalFonts.from_system)
  — без него deferred-семейство деградировало в primary при первом
  использовании.
- **`font`-шорткат + наследование ранов** (`html.cr#font_shorthand`,
  `html_doc.cr#RunStyle`): `font: 50px/1em Ahem` разворачивается в
  font-size/line-height/font-family; size/family/line-height
  наследуются в inline-раны (`inherited("font-size")` и т.д.),
  `Label#line_height` берёт CSS line-height (мультипликатор),
  `RichText` получил `family`. Раньше webfont и крупный кегль
  до ранов не доезжали.
- **Растеризатор: stroke-sides-only RectCmd красится**
  (`capybara/raster.cr`): ранний `return` не учитывал
  `stroke_sides` — рамка «одни стороны без fill/stroke_color»
  (например `border-bottom: solid green 3px` на row-group) терялась
  целиком в CPU-растре (GPU-путь рисовал). Полоса sides также
  клипится по SDF бокса (без капсульных «шапок» за границей box).

## 2026-12-04 — наследование с корня, reset `background`-шортката (`html_doc.cr`, `html.cr`)

- **Декларации `<html>` открыли inherit-цепочку** (`html_doc.cr`,
  `Document#show`): `color`/`font-*`/`inherit`-замены с корневого
  элемента теперь доезжают до всех потомков — раньше цепочка
  открывалась только `<body>`, и `html { color: white }` молча
  игнорировался. Не-WPT html-сцены, объявлявшие `color` на `<html>`,
  перекрашиваются этим цветом (как в браузере).
- **`background`-шорткат сбрасывает `background-color` к initial**
  (`html.cr`, `Html.box_style`): шорткат без цвета
  (`background: bottom fixed`) очищает ранее объявленный цвет
  (`background-color: red` перед ним больше не красит), с цветом —
  побеждает по порядку объявлений, как в CSS. Сцены со связкой
  «цвет до шортката» перестанут красить фон цветом.

## 2026-12-04 — display-разрешение, CSS-таблицы, inherit/наследование, fixed-attachment (`html_doc.cr`, `html.cr`, `ui.cr`, `flex.cr`, `painter.cr`, растеризатор)

- **Блок/инлайн по CSS `display`, не по имени тега** (`html_doc.cr`):
  эффективный display = свойство `display` поверх UA-дефолта тега.
  `display: block` на inline-элементе (span→block) строит блок,
  `inline-block` — атомарный бокс в строке, `display: none` выкидывает
  поддерево. Раньше словарь блоков был захардкожен по имени тега.
- **Настоящая CSS-табличная модель** (`html_doc.cr`) вместо
  div-приближения: `table`/`inline-table`, row-group/header/footer,
  `table-row`, `table-cell`, colgroup/col, caption; анонимные строки/
  ячейки (CSS anonymous table model), colspan/rowspan с occupancy-grid,
  fixed-layout слайс (хинты ширины из `<col>`/ячеек, распределение
  остатка, авто-ширина таблицы = сумма колонок), фон группы/строки/
  ячейки красится как в CSS, фон колонки проезжает на её ячейки без
  своего фона (вместе с background-image), `vertical-align` ячейки
  bottom/middle → flex-колонка с justify, ряд ячеек — flex без зазоров
  (не horizontal с item_spacing). Приближения: content-based ширина
  колонок без хинтов (равные доли), rowspan-высоты не распределяются по
  простираемым строкам, `border-spacing`/`border-collapse` нет.
- **`inherit` + вычисляемое наследование `color`** (`html_doc.cr`):
  цепочка деклараций при обходе дерева; `background: inherit`,
  `background-color: inherit`, `background-image: inherit` и любые
  `inherit` подставляют ближайшее родительское значение. `color`
  наследуется вычисляемо (элемент без своего declaration получает
  цвет предка) — блочный текст (`ui.p`, `li`, заголовки) красится
  как в браузере. Тексты не-WPT html-сцен, где предок объявлял `color`,
  теперь красятся этим цветом (раньше — темой).
- **`background-attachment: fixed`** (`html.cr`, `ui.cr`, `painter.cr`,
  `capybara/images.cr`): `ImageCmd` получил `tile_fixed` — сетка тайлов
  мапится в экранных координатах (вьюпорт = positioning area), бокс
  только клипит; `BackgroundLayer`/BoxParams несут признак,
  `background-attachment` парсится в шорткате и как longhand.
  GPU-бэкенды по-прежнему игнорируют тайлинг.
- **CSS-размеры `<img>` из inline style** (`html.cr`): `width`/`height`
  читаются из style (px/%), не только из атрибутов.
- **Фон `body`→канва**: `Document#canvas_fill` отдаёт фон `<html>`,
  иначе `<body>` (CSS background propagation); headless-раннер красит
  им панель. UA-дефолт цвета текста документа — чёрный (не тематический
  #232323) — в `tools/wpt_runner.cr` (визуал не-WPT приложений не
  меняется: они не через canvas_fill/чёрный по умолчанию).
- **Фикс двойной отрисовки вложенного flex** (`ui.cr`, `flex.cr`):
  тело объявления `#flex` перезапускается на measure/real проходах
  предка — дети накапливались в одном `Flex` и красились дважды.
  `Flex#clear` перед декларацией. Затрагивает любой
  `display:flex` внутри flex-элемента (html/exml пути).
- **`bg_image` пробрасывается в `Ui#flex` и в перехват flex-итема
  `#box`** (`ui.cr`): flex-контейнер/итем с фоном-картинкой красили
  белую пустоту.
- **CSS border-box: рамка инсетит контент** (`ui.cr` `#box`): дети
  бокса с рамкой ложатся ВНУТРЬ рамки (origin + ширина инсета), и
  процентные размеры детей (`img width/height: 100%` в div с
  `border`) резолвятся от content-box, а не от border-box — раньше
  картинка перекрывала рамку. Область фона-паттерна (`bg_area`) и
  child-регион теперь согласованы (padding-box = content-box при
  отсутствии padding). Все боксы с `stroke`/`sides` по всему движку:
  контент сдвинулся на ширину рамки (CSS-корректно).
- **border-варианты `*-color-175`** и `background-color-175`:
  `background-color-175` зелёный (тест-нога — div с фоном и рамкой),
  border-варианты — та же border-box фаза.

Известно красным после этого захода (следующие шаги движка):
- `background-154/182/…/196` (400px) и `background-attachment-009`
  (225px) — однопиксельный сдвиг базлайна inline-картинки в ячейке и
  позиция-длина (`1em`) в background;
- `background-328/329` — background-position ДЛИНАМИ (`px`/`em`) в
  шорткате не парсится (только ключевые слова/проценты);
- `background-attachment-applies-to-*` (1248px) — UA-метрики текста
  (высота строки/маргины `p`) отличаются от браузерных, полоса
  fixed-тайла надрезается на другой высоте;
- `background-image-cover-002` — padding/border-box модель (padding
  сейчас ≈ margin); `cover-004`/`cover-attachment-001` сведены
  border-box-инсетом (см. выше), остаются на той же фазе;
- ~~`background-intrinsic-*`~~ — сведены следующим заходом (ниже).

## 2026-12-04 — intrinsic-сайзинг фона + каскад попутных багов

- **CSS intrinsic dimensions** (`ui.cr` `Ui::BgIntrinsic`, `html.cr`,
  `context.cr`, `image_codec.cr`): `background-image` несёт спецификацию
  intrinsic-размеров (px width/height, флаги `%`, ratio из viewBox);
  размер тайла резолвится на paint-сайте от positioning area
  (`BgIntrinsic#tile_for`) — css3-background default sizing: обе
  размерности выигрывают, одна + ratio выводит вторую, одна без ratio
  берёт positioning area на недостающей оси, ratio-only contain-fit,
  полностью безразмерная растягивается в area
  (`background-intrinsic-001..010` — все зелёные).
- **NanoSVG: проценты без viewBox** (`nanosvg_cr.cr`): NanoSVG
  резолвит `rect width="100%"` ТОЛЬКО от viewBox — без него даже SVG
  с width/height растеризовался пустым. viewBox-меньшие источники
  всегда идут через viewport-rewrite: инъекция width/height (при
  отсутствии) и `viewBox="0 0 W H"` — абсолютные координаты не
  трогаются (маппинг 1:1). Безразмерный SVG декодится на CSS default
  object size (300×150); SVG с одной осью — известная ось в px,
  недостающая на 300×150 (слепой 300×150 letterbox'ил width-only
  источник в прозрачную полосу). Тайл масштабирует текстуру через uv,
  так что растер-размер геометрии не меняет. `String#[](regex)` в
  Crystal бросает NilAssertionError на промахе — корневой тег
  извлекается через `match.try(&.[0])` (svg_spec «not an svg»).
- **`transparent` как цвет** (`html.cr` `Html.color`): CSS-ключевое
  слово — прозрачный чёрный (фоны, рамки `border: Npx solid
  transparent`).
- **`padding: 10px` в style-каскаде** (`html.cr`): padding-ключи
  парсились `to_f64?` — суффикс `px` молча терял декларацию (в
  inline-пробах без `px` работало, из `<style>`-блоков — нет).
  Хелпер `style_len_px` (bare/px/абсолютные единицы).
- **Settle на первом кадре** (`ui.cr`, `tools/wpt_runner.cr`):
  containing block relative-бокса (`pos_context`) живёт по
  settle-схеме (размер прошлого кадра) — на первом кадре всегда
  ESTIMATE, и absolute-потомок с парой инсетов (`left+right`,
  `top+bottom`) сайзился от мусорной высоты. Теперь definite CSS
  `height` даёт containing block сразу; headless-раннер рендерит два
  кадра (второй — как steady state браузера), растер со второго.

## 2026-12-04 — CSS-модель блока и блочного флоу в HTML-пути (`src/egui/html.cr`, `src/egui/ui.cr`, растеризатор)

- **Пиксельный снап прямоугольников и картинок** в CPU-растеризаторе
  (`capybara/raster.cr`, `capybara/images.cr`): края бокса/картинки
  округляются до пиксельной сетки при отрисовке (как Blink pixel
  snapping). Все headless-скриншоты стали «резче» — дробные кромки не
  антиалиасятся.
- **`ui.div` — CSS-box вместо chrome-box**: дефолтное скругление 6 → 0
  (CSS: у div прямые углы), убран дефолтный window-padding у покрашенного
  бокса (`margin: Vec2.zero` — padding только если объявлен `padding:`).
  Прежнее поведение — движковая «карточка» с 6px-углами и паддингом 8 —
  остаётся у exml-боксов.
- **Блочный флоу без UI-зазоров**: `ui.box` получил `flow_gap:`; div
  передаёт `0.0` — соседние блоки stacking'аются вплотную (CSS: зазор
  только из margin'ов), а не через `item_spacing`. Документы на html-пути
  «поджались» по вертикали.
- **`<style>`-каскад применяется** (`html_doc.cr`): селекторы
  тег/.класс/#id и комбинаторы (descendant, `>`, `+`, `~`), группа через
  запятую; декларации едут на элемент как inline-стиль. Инлайн-`RunStyle`
  наследует `color`/`font-size` в текстовые runs. Псевдо-классы/элементы,
  `@media`, атрибутные селекторы — ещё нет.
- **`background` шорткат + `background-image`**: именованные CSS-цвета
  (16+orange/grey), `url(...)` грузится и тайлится (repeat/repeat-x/
  repeat-y/no-repeat, `background-position` ключевые слова/проценты) —
  `ImageCmd#tile/repeat/tile_pos`. GPU-бэкенды пока игнорируют тайлинг
  (рисуют растянутый квад) — CPU-растеризатор (WPT-референс)
  разворачивает паттерн честно. Область паттерна — padding-box (инсет на
  нарисованную рамку).
- **CSS-абсолютные единицы** в `StyleLength`: `in`/`cm`/`mm`/`pt`/`pc`
  (96 px/inch).

Известно красным после этого захода (не фазы, а следующие шаги движка):
- `syntax/at-charset-*`, `syntax/character-encoding-*` — декодирование
  документа по `@charset`/BOM (UTF-16 и пр.) — фаза кодировок; до неё
  недекодируемые байты скрабятся в U+FFFD (краша нет, тест красный);
- bidi-группа — нет Unicode BiDi-алгоритма (фаза текстового шейпинга).

Закрыто этим заходом (было в списке красным):
- `background-003` — строчный бокс обнимает содержимое (`horizontal(seed:)`,
  строчный сид без interact_size-стрида) — replaced-элемент прилегает к
  краю блока;
- `background-043..152` (див-ноги `bottom repeat-x` против табличных
  рефов) — табличный layout с `vertical-align` ячеек, `border:`
  шорткаты с именованными цветами, `stroke_width` в flex-пути `div`,
  высота ячейки = строка минус вертикальные рамки;
- `background-154..196` — тот же класс (тот же реф `background-090-ref`);
- `background-328` — CSS `img{width:100%}` резолвится против containing
  block (как атрибут `width`), без item_spacing-вычета;
- `background-329` — длины в `background-position` (`0.5in`): едут как
  px-офсеты `BackgroundLayer#ox/oy`, фракции — для ключевых слов/процентов.

## Заход «почини кейсы» (borders, сессия 2026-12-04, вечер)

Закрыто:
- **Специфичность каскада** в `css_style`: matched-правила сортируются по
  (ids, classes, tags) лучшего совпавшего селектора, source order — тай-брейк
  (`.test { border: solid 1em }` бьёт `div { border-color: red }`);
- **currentColor в сбросе шортката**: `border`/`border-<side>` без цветового
  токена сбрасывает цвет на вычисленный `color` элемента (не на тему) —
  `border-shorthands-002/003`;
- **Отрицательная `border-*-width`** — невалидное объявление, сторона падает
  к `medium` (3px) (`border-top-width-001..040` минусовая группа);
- **font-relative `width`/`height`** бокса резолвятся против вычисленного
  шрифта элемента (`1ex` с Ahem ≠ контекстный дефолт);
- **Пустые таблицы сжимаются** (shrink-wrap): width auto без хинтов колонок и
  с пустыми ячейками даёт таблицу нулевой ширины — бордер-боксы групп/строк/
  ячеек становятся единственным видимым боксом (`border-*-applies-to-001..
  004/007/013/014`). Это поведение ближе к браузеру, чем прежний fill-available:
  движковые приложения с авто-таблицами из пустых ячеек поменяют ширину;
- **caption рендерится внутри бокса таблицы** (ширина следует за таблицей);
- **`border-top` колонки/группы** в `border-collapse: collapse` красится на
  ячейках первой строки спана (колонковый бокс top edge = край таблицы);
- **margin-top между блоками / inline-block в анонимном блоке** — flow-gap
  consumable-каналы.

Осталось красным (кластеры, не кейсы):
- колонковые `border-right` (1in-полосы на всю высоту таблицы) — ждут
  абсолютного оверлея (`*-applies-to-005/006` всех свойств);
- `border-right-width-095` — `float: right` в референсе (фаза float);
- block auto-width не вычитает собственные рамки/паддинги (CSS 10.3.3) —
  правый бордер прижат внутрь вместо ухода за край вьюпорта
  (`border-color-001`-семейство, `border-width-shorthand-*`);
- дублирующий токен в шорткате должен делать объявление невалидным
  (`shand-border-001`).

## Дожим среза 800 (borders, сессия 2026-12-04, поздний вечер)

Срез `rake wpt:verify[800]` доведён до 100/100. Дополнительно к заходу
выше закрыты кластеры из «осталось красным»:

- **Колонковые бордеры через прямой painter-оверлей** (`render_column_borders`):
  банды col/colgroup красятся мимо лейаута по краям колонкового бокса
  (право — на trailing edge спана, top/bottom — поперёк), собственные decls
  колонки отделены от унаследованных групповых (`TableCol#own`) — банд
  группы не дублируется на каждый член (`border-*-applies-to-005/006`).
- **`float: right` — минимальный слайс** (CSS §9.5.1): бокс выходит из
  потока и прижимается к правому content-краю содержащего блока на своей
  гипотетической позиции; поздний right-float, пересекающийся по вертикали
  с ранним, ограничивает правый край его внешним левым (`margin-left`
  раннего учитывается). Рендер — out-of-flow бокс в абсолютных координатах.
  `float: left` не поддержан (вне корпуса).
- **body margin collapse** (CSS parent-first-child): верхний марджин body
  схлопывается с первым in-flow блок-ребёнком (`<p>` UA `1em`) — максимум
  уходит наружу, бокс body опускается, детский ведущий марджин
  поглощается. `first_child_margin_top` теперь: пропускает out-of-flow
  (float) детей, резолвит font-relative марджины (`margin: 1em 0`) через
  `font_len_px` и опционально считает UA-марджин безстилевого `<p>`
  (`ua_em:` — только для body). ГЕОМЕТРИЯ ВСЕХ ДОКУМЕНТОВ С `<p>` ПЕРВЫМ
  В BODY СМЕСТИЛАСЬ на −8px (текст стартует на y=16, а не 24) —
  соответствует браузеру; движковые макеты с отступами от body-марджина
  поедут.

Сломано осознанно: прежняя позиция первого блока после body-марджина
(см. выше) и ширина авто-таблиц из пустых ячеек (см. shrink-wrap выше).

## Заход «почини wpt:verify[900]» (сессия 2026-12-04, поздний вечер)

Срез `[900..999]`: 47/100 → 91/100 (полный suite: 3855 → 3212 красных).
Закрыто:

- **Двойная отрисовка inline-run**: `flush_inline` не очищал накопленный
  run — `walk_children` перерисовывал весь run ПОСЛЕ прерывающего блока
  (anonymous-box-generation: «Filler Text» над и под полосой;
  anonymous-boxes-inheritance: три X вместо двух);
- **block-in-inline сплит** (CSS2.1 §9.2.1.1): inline с блочными
  потомками больше не сжимается в атомарный бокс строки — рвётся
  вокруг блоков (`split_block_in_inline`): inline-сегменты остаются в
  охватывающем блок-флоу (пустые run'ы не рисуются — их поля
  схлопываются насквозь, как самосхлопывающийся анонимный блок),
  блоки рендерятся блоками потока; фон рваного inline красится за
  каждым сегментом (полная ширина строки, как у браузера). Атомарные
  inline (`inline-block`) НЕ рвутся — их внутренние блоки остаются
  внутри (border-*-applies-to-012);
- **Пер-сторонние бордеры на CPU-растре** (`Raster#side_band`):
  раньше пиксель забирала ближайшая центрline-полоса — при разных
  ширинах сторон в углах оставались белые клинья
  (`border-width-004/008`, pinwheel). Теперь при rad=0 каждая сторона
  предлагает свой полный band-прямоугольник (CSS border areas —
  box с content 0 замощается целиком), побеждает глубже всего
  накрытая сторона; скруглённые углы (rad>0) — прежняя модель
  полос + кольцо. sokol-бэкенд (GPU) всё ещё красит по-старому —
  живые окна с разными ширина­ми сторон будут с клиньями, пока его
  тесcелляция не перейдёт на ту же модель;
- **`margin.right` участвует в layout** (CSS 10.3.3): раньше был
  no-op («the converter reports it»), теперь сужает auto-width блок
  (`fill_right = max_rect.right - mar_right` в растяжке блока):
  `body {margin: 8px}` → контентная ширина 784, правый бордер
  прижат к своему краю (`border-width-shorthand-*`,
  `border-color-001`-семейство — половина кластера);
- **margin-коллапс сквозь самосхлопывающийся бокс** (CSS 8.3.1):
  бокс с нулевой внешней высотой (пустой, без паддинга/рамки) — его
  верхнее и нижнее поля смежны и схлопываются в ОДНО: ведущий gap
  откатывается (новые каналы `@flow_gap_applied/@flow_gap_prev` в
  `#apply_flow_gap`), слитое поле уезжает в следующего сиблинга,
  cover родителя не растёт (`block-in-inline-zero-height-margin-
  collapse`, `block-in-inline-self-collapsing-only-child`,
  `border-*-applies-to-005/006` — пустые группы перестали раздувать
  таблицу);
- **margin последнего ребёнка выходит из родителя** (CSS 8.3.1):
  нижнее поле последнего потокового ребёнка схлопывается с нижним
  полем родителя (без нижнего паддинга/рамки, auto-height) — канал
  `Ui#flow_tail_margin`, родитель мержит его в свою запись
  (`block-in-inline-followed-by-empty-span`: трейлинг пустой span
  не разделяет поля);
- **Шорткаты `border`/`border-<side>` — validate-first** (CSS §1.4.3
  + §8.5): невалидный токен (отрицательная длина, мусор) или
  повтор слота (`border: red solid 16px red`) — объявление целиком
  невалидно, ничего не применяется (`border-width-010`,
  `shand-border-001`);
- **`border-width` принимает только длины** (`<length> | thin |
  medium | thick`): `%` и вьюпорт-единицы — невалидное значение,
  объявление падает (`border-width-013`);
- **Отрицательный padding** — невалидное объявление (CSS §box:
  padding не бывает отрицательным); раньше применялся и давал
  инвертированный rect (`padding-*-067/078`);
- **Невалидный `border-style`** больше не выключает рамку: только
  `none`/`hidden` гасят (мусор — объявление падает);
- **wpt_runner: композитор глифов перепривязывается на каждую
  страницу** (`Fonts.install_renderer!(ctx)` в `setup_fonts`):
  первый `install!` навсегда держал `Raster.text_renderer` на proto
  ctx — семейство, зарегистрированное ЛЮБОЙ следующей страницей
  (@font-face → Ahem в WPT-листах), рисовалось fallback-глифами на
  всех страницах после первой. Массовый «флейк» Ahem-тестов в
  групповых прогонах был именно этим.

Осталось красным в срезе (кластеры, не кейсы):
- `border-width-shorthand-001..004` — референсы собираются на
  `img + img {float: right}` (фаза float);
- `border-width-applies-to-008` — рамки на display:inline (inline
  box paint: background/border фрагментов);
- `block-in-inline-007` — сетка строк с `margin: 1em 0` в сплите
  (шаг строк чуть едет, ~1px на букву);
- `block-in-inline-relpos-001/002` — `position: relative` на
  фрагментах рваного inline;
- `box-generation-001` — float в тесте.

Отдельно: rgb()-цвета (`rgb(0, 0, 255)`) парсером `Html.color` не
берутся ни на HEAD, ни сейчас — новые спеки
`html_doc_table_spec.cr` (conflict-борьба таблиц, 3 примера) на
этом стоят; margin-collapse-101/105 откатились при параллельных
правках html_doc 19:43/19:55 (не мой заход — проверено бисекцией с
выключенными всеми моими правками).
