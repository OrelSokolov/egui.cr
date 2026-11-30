# implement_margin — CSS margin для HTML-паритета

Контекст: `examples/webview_compare.cr` (A/B: egui vs WKWebView) расходится
по вертикальному ритму — у WebKit промежутки между блоками задают CSS-маржины
(`h1 { margin: 0 0 8px }`, `.sub { margin: 0 0 20px }`, `ul { margin: 20px 0 0;
padding-left: 22px }`, `li { margin: 4px 0 }`), а egui-половина их не
реализует: межблочный зазор — всегда голый `item_spacing.y = 6`.

Что уже есть в движке (не трогаем):
- `Ui#box` читает `margin.top/bottom/left` из ecss (`margin_len`,
  `ui.cr:1839-1847`, `:2250`) — но семантика «сумма с item_spacing», без
  скалярного shorthand, без `margin.right`, и семантика не CSS.
- `Ui#box(margin: Vec2)` — АРГУМЕНТ, ведёт себя как padding (историческое,
  оставляем).
- `StyleVars#box?` умеет читать `margin`/`margin.*` ключи (клампит
  отрицательные в 0 — `stylesheet.cr:474`).
- `Egui::Html` (`html.cr`) — отдельный стек со своими маржинами, не involved.

## Модель (семантика)

Маржин — свойство элемента ПОТОКА (flow item) в его родительском Ui.
Ключи ecss: `margin` (скаляр — все стороны) и `margin.top/right/bottom/left`
(CSS shorthand-семантика: указанное сторона = значение, неуказанные = 0;
`margin.top: 8` без скаляра → top 8, остальные 0).

Межэлементный зазор по вертикали (block flow, top_down):
- обе смежные стороны без явного маржина → зазор = `item_spacing.y`
  (полная обратная совместимость);
- хотя бы одна явная → зазор = `max(prev.margin.bottom, cur.margin.top)`
  (CSS sibling collapsing; неуказанная сторона считается 0).

По горизонтали (row flow):
- обе неявные → `item_spacing.x`;
- хотя бы одна явная → `prev.margin.right + cur.margin.left` (сумма,
  как CSS flex/inline — коллапса нет).

Прочее:
- `margin.top` у ПЕРВОГО элемента региона — применяется полностью от
  content-top (зазор «до» не вычитался — флаг `@flow_started`).
- `margin.bottom` последнего элемента — не резервирует хвост (следующего
  нет; косметика, как в текущем box).
- bottom_up (rendering_direction :up) — маржины не применяются (как сегодня).
- Отрицательные маржины у Label клампятся в 0 (`StyleVars#box?`); у box
  остаются (margin_len/StyleLength — indeterminate bar).
- НЕ делаем: parent-child collapsing (ul↔первый li) — компенсация в демо;
  маржины flex-детей (gap уже есть); маржины у Button и прочих виджетов
  (Label + box покрывают HTML-теги).

## Изменения

### 1. `src/egui/ui.cr` — механизм потока

Поля Ui: `@flow_prev_v/@flow_prev_h : Float64?` (явный bottom/right
ПРЕДЫДУЩЕГО элемента потока; nil = не задан), `@flow_pending : StyleBox?`
(маржины ТЕКУЩЕГО элемента, widget ставит до аллокации),
`@flow_started : Bool`.

- `Ui#reserve_flow_margin(m : StyleBox?) : Nil` — публичный; widget
  вызывает ДО своей аллокации. Только кладёт в `@flow_pending`.
- `#apply_flow_gap` (private) — на входе `allocate_space` (после
  wrap-ветви, чтобы x-коррекция попала на НОВУЮ строку) и в `box` на месте
  старого `cursor.y += mar_top` (`ui.cr:1845`): считает desired-зазор,
  сдвигает курсор на `desired - item_spacing` (первый элемент: `desired`),
  потребляет `@flow_prev_*`. Горизонталь: только `layout.horizontal?`.
- `#record_flow_trailing` (private) — после advance в `allocate_space` и
  в `box` на месте старого `cursor.y += mar_bottom` (`ui.cr:2250`):
  `@flow_prev_v = pending.bottom` (горизонталь: `@flow_prev_h =
  pending.right`), чистит pending.
- Сброс состояния: `child_ui` (новый Ui — свой поток), `end_line` и
  wrap-ветвь `allocate_space` (чистят только `@flow_prev_h` — новая строка).
- `box`: скалярный fallback `margin` для всех сторон через `margin_len`;
  `margin.right` — в inline_row-advance (`ui.cr:2190`) плюс
  `@flow_prev_h`. Убираем прямой `cursor.y += mar_top/mar_bottom` —
  их заменяют apply/record (сумма → max).

### 2. `src/egui/widgets/label.cr`

- `style_properties` += `StyleProp.new("margin", :box)`.
- В `#ui`: `mar = class_vars.box?("margin")`; `ui.reserve_flow_margin(mar)`
  до `allocate_at_least`; ширина переноса минус `mar.left + mar.right`;
  текст сдвигается на `mar.left` (block-flow indent, в content-расчёт);
  `mar.top` двигает сам rect (через cursor-коррекцию) — ничего дополнительно.
- `Widget#flow_margin(ui)` (widget.cr, хук по умолчанию nil) — override
  Label'а: тот же маржин-бокс для RETAINED-PAINT путей (replay в
  `Ui#paint_cache_add`, measure-хит и `add_sized` резерчат его ДО своей
  аллокации) — без хука кэшированный кадр терял зазоры (диагностика:
  кадр 0 — 8/20/4, кадр 1+ — 6/6; см. ниже «Проверка»).

### 3. `examples/webview_compare_components/html_tags.cr`

- `ul` → `ui.box(style_class: "ul")` (блок: margin.top + padding.left из
  ecss), дети как раньше.
- `li` → `ui.box(direction: :row, wrap: false, style_class: "li")` вместо
  `ui.horizontal` (маржины li живут на боксе, диск+текст внутри как сегодня;
  скоуп «li» теперь даёт боксу — Label парится «li.label», как и раньше).

### 4. `assets/webview_compare.ecss` — твин DEMO_HTML

```
h1.label { …; margin.bottom: 8; }
sub.label { …; margin.bottom: 20; }
ul  { margin.top: 16; padding.left: 22; }  /* 16 + первый li 4 = 20:
     WebKit схлопывает parent/child до 20, наш движок — нет, компенсация */
li  { margin: 4; }
```

### 5. `examples/webview_compare.cr` — body padding

Обернуть детей exml в `ui.box(margin: Vec2(24,24))` (аргумент = padding,
CSS `body { padding: 24px }`), БЕЗ style_class (не ломает скоуп-пейринг
«h1.label»). Если сайд-панель сама даёт внутренний отступ — вычесть его
из 24 при реализации.

### 6. `spec/margin_spec.cr` (новый, по шаблону label_padding_spec)

- дефолт без маржинов не меняется (двойной контекст-твин);
- `margin.bottom` на label → зазор = max(8, ...) ЗАМЕСТО 6 (не 6+8);
- коллапс 4/4 → 4; 20 → 20; scalar `margin: 12` у box;
- первый элемент с `margin.top`;
- `margin.left` у label в вертикали — indent текста;
- label в row: `margin.left` суммируется в зазор;
- keyframes-регресс: анимированный `margin.left` (.StyleLength) не сломан.

## Проверка

1. `crystal spec spec/margin_spec.cr` (9 примеров: дефолт 6 не меняется,
   margin.bottom 20 → зазор 20, коллапс 4/4 → 4, первый элемент 30 → 30,
   indent, box scalar 18/18, кросс-виджет 25) + соседние: label_padding,
   box, label_align, position, length_units, keyframes, overlay,
   responsive_extras, flex, panel_overflow, widget_bounds, row_wrap,
   appear, partial_frame, composited_scroll — 163 примера, 0 падений;
   `core_spec` — 214, 0 падений.
2. Зонд (tmp, удалён после): реальный ecss-файл + скоупы демо —
   покадровые зазоры. ДО фикса replay: кадр 0 = 8/20/16/4, кадр 1+ =
   6/6/16/4 (paint-cache терял label-маржины) → хук `Widget#flow_margin`.
   ПОСЛЕ: все кадры 8/20/16/4.
3. `rake build:dev[webview_compare]`; headless `--shots`:
   card top = 157 = sub bottom + 20 ✓, зазоры h1→sub 8, li 4.
4. Глазами пользователя: A/B против живого WKWebView (running-инстанс
   нужно перезапустить — старый бинарь без движковых изменений).

## Остатки (осознанно вне скоупа)

- parent-child margin collapsing — компенсация в деме-твине;
- line-height 1.3 (`Fonts::LINE_H_FACTOR`) vs WebKit `normal` ≈1.2 — влияет
  на ВЫСОТУ блоков, не на зазоры;
- маржины у Button/прочих виджетов, flex-детей, bottom_up-потоков.
