# wpt_breaking_changes

Движковые изменения под браузерную совместимость (WPT), которые меняют
существующее поведение/визуал не-WPT сцен. Новые записи сверху.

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
