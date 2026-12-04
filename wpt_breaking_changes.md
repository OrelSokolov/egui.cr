# wpt_breaking_changes

Движковые изменения под браузерную совместимость (WPT), которые меняют
существующее поведение/визуал не-WPT сцен. Новые записи сверху.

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
- `background-003` — inline-картинки в строках центруются движком,
  браузер сажает на базлайн (фаза inline-layout);
- `background-043/048/055/060/078/081/087/090/093/096` — референсы на
  `<table>` (высота таблицы, `vertical-align` в ячейках) — фаза
  табличного layout;
- bidi-группа — нет Unicode BiDi-алгоритма (фаза текстового шейпинга).
