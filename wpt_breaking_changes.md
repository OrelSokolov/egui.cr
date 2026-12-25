# wpt_breaking_changes

Движковые изменения под браузерную совместимость (WPT), которые меняют
существующее поведение/визуал не-WPT сцен. Новые записи сверху.

## 2026-12-24 — CSS flexbox §4.5: automatic minimum size (`min-width/height: auto`)

- **Сжимание флекса больше не ужимает кнопку ниже её контента**
  (`Flex#resolve_main` + `Ui#record_flex_item_min`, `Button#ui`):
  раньше nowrap-ряд с переполнением резал каждому айтему долю
  пропорционально `shrink × size` с полом 0 — кнопка получала слот
  уже лейбла и эллипсизировала текст («Рендер…», «От…» в узких
  окнах FastDrawCast). Теперь виджет, чей контент НЕ рефлоуится,
  записывает в measure-ячейку свой контентный минимум
  (`Ui#record_flex_item_min`, Button — пре-аллокационный желаемый
  размер), и shrink полится им: ряд ПЕРЕПОЛНЯЕТСЯ (CSS
  `overflow: visible`), слот никогда не уже контента. Минимум может
  быть выше измеренного natural (кнопка шире всего ряда: measure-ячейка
  клампит natural, запись — нет) — раскладка восстанавливает контент.
- **Рефлоуящийся контент без записи — поведение прежнее** (лейблы
  переносятся, боксы пере-флоуятся, пол 0). Полный min-content-пасс
  для произвольных поддеревьев НЕ делался — это пер-виджетный
  контракт; расширение (лейблы nowrap → full text, вложенные боксы →
  агрегат) — по мере необходимости.
- Риск регрессий: ряды, где кнопки раньше «аккуратно» ужимались под
  ширину контейнера, теперь переполняют край — это браузерное
  поведение; лечится разметкой (`flex-wrap: wrap`, `shrink: 0`,
  перенос действий в отдельный ряд). Мемо-механика: минимумы едут в
  `Context::FlexMeasure#mins` рядом с naturals и входят в
  `layout_inputs_hash`.
- Спеки: spec/flex_spec.cr «automatic minimum size (§4.5)» — пол в
  переполняющем ряду, несвязующий пол, смешанный ряд, пол выше
  natural, стабильность мемо, интеграционная кнопка.

## 2026-12-08 — сессия «7 красных css1 → 6»: strut-cap, img max-content, staged margin-box модель (`html_doc.cr`)

- **CSS 10.8.1: undeclared-strut уступает контест базлайна replaced-элементам**
  (`line_union_of`): голос страта (galley-питч 1.3em, артефакт движка — у
  Noto-праймари asc 1.069em ⇒ vote 1.04em) больше не бьёт голос
  baseline-выровненного replaced-элемента: `strut_vote` капится его
  margin-box'ом (`r_base`). Браузерный дефолтный шрифт (Times asc 0.891em)
  даёт strut A ≈ 0.91em < 15px у img — va:top садится НА img; с
  Noto-праймари квадрты расходились на 1.6px (c43-rpl-ibx-000: 30px →
  **PASS**). Голоса текстовых айтемов распознаются парами
  `(vote, vote_d) == (st[:vote_a], st[:vote_d])` (strut-термы); declared
  pitch'и голосуют как раньше. Strut-only строки — точный no-op (слот
  арифметика сворачивается в тождество). Замер среза: bg-position-
  applies-to ×38 и c414-flt-fit ×7 — чисто.
- **CSS 10.3.2: max-content img = натуральная ширина** (`inline_max_width`):
  раньше img без width-атрибута/css давал 0 в preferred-width рекурсии —
  колонка таблицы схлопывалась в ноль, рамки ячеек и вторая картинка
  пропадали (c42-ibx-pad-000 ref-нога: таблица-близнец без контента).
  Фолбэк через `line_img_width` (css width → attr → image_size).
- **Staged за `EGUI_LINE_WRAPPED`: margin-box модель replaced-инлайна**
  (classify → `line_img_boxes` = {margin box, border box, margin-top};
  bake/wrapped красят border box внутри margin box: `dy = target + mt −
  (union − bb)/2`). При флаге union голосует margin box (c44-ln-box-001:
  юнион img-строки 170px — совпадает с оракулом css1test44b.png),
  красится белая рамка img через wrapper-div (`border-color` фолбэк в
  currentColor ходовой цепочки; css `height` = border box, иначе hug-бокс
  в строке ест всю полосу и съедает pending cross-align пин).
  Дефолтный путь (флаг снят) — байт-в-байт прежняя геометрия: h =
  line_img_height, bb = h, mt = 0 сворачивают краску в прежнюю форму.
- **Контракт пина** (`render_img_inline`): `cross_align` читается ПОСЛЕ
  ведущих аллокаций — `allocate_space` потребляет пин первым (полpadding-left
  81px съедал `vertical-align: bottom`, img уезжал на центр полосы,
  background-position-applies-to corpus краснел ×12). В staged-ветке пин
  потребляет wrapper-div (высота = border box), отрицательные
  горизонтальные margin — прямые сдвиги курсора (CSS 8.3).
- Результат среза 0..1100: **1094/6** (было 1093/7); bg-корпус 38/38,
  c414-flt-fit 7/7 — без регрессий.
- Осталось красным (диагностика готова):
  - `c44-ln-box-000..003` — двухпроходный построчный юнион сработал
    наполовину: пер-айтем группировка строк не режет многорядные
    galley (label «xxxx×8» легитимно складывается в 2 визуальных строки,
    а модель считает их одной). Нужен: (а) trim run-edge хвостового
    пробела до решения о переносе, (б) пер-рядная членность — rec должен
    логировать ряды galley, юнион голосовать на каждый визуальный ряд;
    (в) после этого включить флаг. Замер при флаге: 000 — 11300 → 5450,
    001..003 — хуже (margin-box юнион на весь многострочный flush).
  - `c42-ibx-ht/pad` — boxed-спан рендерит контент в вертикальный
    `ui.div` (вложенные элементы стекают, probe: boxed-спан с любым
    вложенным элементом = вертикальный стек), и рамка рисуется замкнутым
    боксом вокруг всего спана. Нужно: контент бокса течёт инлайн
    (пер-фрагментные полосы фона/рамки — CSS 8.6 broken-inline chrome
    поверх бокс-спанов), вертикальный chrome не растит строку.

## 2026-12-08 — сессия «baseline/union-модель строки»: CSS 10.8.1 в `flush_inline`, наследование block-in-inline (`html_doc.cr`)

- **CSS 10.8.1: юнион-модель строки с базовой линией** (`flush_inline`
  → `bake_line_vertical`, pre-pass перед раскладкой): строка = юнион
  inline-боксов; все baseline-айтемы делят одну базовую (максимум
  asc-голосов: текст — em-box каскада, replaced — нижний край
  (+margin-bottom)); `vertical-align` якорит остальных (top/bottom —
  края юниона, text-top/text-bottom — em-box страта, middle —
  x-height/2, длина/процент). Каждый айтем получает `paint_dy`
  (трансформ в `render_inline_items`), красящий его в CSS-слот; полоса
  строки (row_h) пре-сидится высотой юниона — строка съедает
  юнион-высоту, свес над слотом перекрашивает предыдущую строку
  (CSS-стекинг, `text-bottom`-img выше страта). Гейт: прогон,
  заведомо переносящийся на несколько визуальных строк (сумма ширин
  против ширины блока), держит прежнюю геометрию — юнион считался бы
  на весь многострочный flush, а построчный юнион требует
  двухпроходной раскладки (следующая машинерия). Айтемы
  `inline-block`/таблицы не участвуют (их `cross_align`-путь прежний);
  float'ы и out-of-flow (`absolute`/`fixed`) не голосуют. Не-WPT
  риск: смешанные строки (текст + img/va-инлайны) переехали с
  «центрирование в полосе» на браузерные якоря; чисто-текстовые
  строки — точный no-op ( undeclared-страт декомпозируется galley
  боксом: движковый 1.3 = его `normal`, слот-арифметика сворачивается
  в тождество).
- **CSS 9.2.1.1: block-ребёнок инлайна наследует через инлайн**
  (`split_block_in_inline`, фаза 2 под `with_decls(node)`): раньше
  `render_block` блока внутри `span.inline` резолвил наследование от
  блок-контейнера (td), минуя каскад спана — `div {color: black}`
  внутри `td {color: red} span.inline {color: black}` красился
  красным (block-in-inline-001). Фаза 2 (блоки, вложенные сплиты,
  промежуточные flush'и) теперь под декларациями спана. Не-WPT риск:
  block-контент внутри инлайна с font/color декларациями меняет
  унаследованный вид (браузерное поведение).
- **font-shorthand slot** (`strut_line_mult`/`strut_item_pitch`):
  line-height слот шортката (`font: 15px/1 Ahem`) читается моделью
  строки наравне с явным `line-height` (pitch/galley мультипликатор).
- Результаты на срезе 0..1100: block-in-inline-001 — зелёный (был
  218px); c43-rpl-ibx-000 — 90px → 30px (остаток — контест страта
  (Noto asc 1.069em = 17.1px @16) с 15px img: у Chrome-дефолтного
  Times asc < 15 и квадраты совпадают; с Noto-праймари совпадения
  нет — шрифтозависимый хвост); c42×2 — без изменений.
- **Двухпроходный построчный юнион для переносных прогонов —
  реализован и застейджен за `EGUI_LINE_WRAPPED`**: pass 1 (measure
  с записью (line origin, band) по айтемам), построчные голоса/юнион,
  per-item paint_dy, pass 2 бампит полосу до юниона линии на её
  последнем айтеме (перенос съедает юнион — CSS-стекинг). Юнионы
  считаются верно, но структура визуальных линий расходится с
  браузером, пока run-edge хвостовой пробел не триммится ДО решения
  о переносе: приклеенный пробел делает первый label шире строки,
  galley сворачивает его внутрь (2 ряда) — line membership и вся
  геометрия уезжают (c44-000 улучшился 7700→5450, но
  c414-flt-fit-001 краснел: net 1092/8 против 1093/7 одиночной
  модели). План: trim line-end space на уровне прогона → включить
  флаг → c44. Одиночная модель (1093/7) — рабочий дефолт.
- Осталось красным в кластере (диагностика готова):
  `c44-ln-box-000..003` — см. выше (trim + wrapped-флаг);
  `c42-ibx-ht/pad` — рамка boxed-спана рисуется замкнутым боксом
  вокруг всего спана, а должен пофрагментно вокруг каждой линии
  (CSS 8.6 broken-inline chrome, машинерия `inline_split_chrome` на
  бокс-спанах);
  `c43-rpl-ibx-000` (30px) — шрифтозависимый контест (см. выше).

## 2026-12-08 — сессия «12 красных»: float-карман, inline shrink-to-fit, decl-stack, пробел перед boxed-инлайном (`ui.cr`, `html_doc.cr`)

- **CSS 10.3.5: margin-left ребёнка кормит shrink-to-fit extent**
  (`Ui#box`, флаг `shrink_ctx` на child Ui инлайн-строки): раньше
  `margin.left` был paint-only для всех предков (контракт
  анимированного margin-slide индикатора) — inline-block колонка с
  indented-ребёнком (`margin-left: 3.25em`) обнимала контент на
  3.25em уже, чем в браузере, и следующий inline сиблинг наезжал
  (c414-flt-fit-003/006 ref-страницы). Теперь внутри инлайн-объятий
  (inline_row) сдвиг `margin-left` входит в extent. Не-WPT риск:
  блок с анимированным отрицательным `margin-left` внутри
  shrink-обёртки теперь двигает обёртку каждый кадр (раньше — только
  красил).
- **CSS 9.5.1: правый float тонет под левыми** (`render_img_float`):
  правый float не проверял горизонтальную вместимость рядом с более
  ранними левыми float'ами (239px свободно < 240px нужно — падал на
  канву), и его CSS `height: 7em` не резолвил `em` — высота 0 не
  пересекалась ни с одной полосой. Теперь правый float проверяет
  floor левых полос и тонит top до их низа; em-размеры резолвятся
  через `font_len_px`, settled-высота прошлого кадра участвует в
  placement (c414-flt-wrap-001). Не-WPT риск: компоновки «иконка
  слева + широкий float справа» сдвигаются на высоту левого float'а
  (браузерное поведение).
- **CSS em-размеры `<img>` резолвятся по вычисленному шрифту**
  (`render_img_inline` → `css_lengths_px` для стиля виджета):
  `height: 1em` под `font-size: 3.75em` — 60px, а не сырой `1em`
  против ambient-шрифта (c43-rpl-bbx-002).
- **CSS 10.8: font-size элемента применяется ОДИН раз** (decl-stack,
  `html_doc.cr`): `nested_inline` пушил декларации элемента и затем
  `inline_rel_bracket` пушил их же второй раз — `computed_font_size`
  применял `font-size: 3.75em` дважды (56px → 225px глифы,
  c43-rpl-ibx-000). Теперь декларации на цепи один раз;
  `computed_font_size` дедупит шаги по владельцу узла. Не-WPT риск:
  consumers, читавшие двойной размер инлайнов с собственным em
  font-size, увидят одинарный.
- **CSS white-space: пробел перед boxed-инлайном рендерится ВНЕ его
  бокса** (`nested_inline`, one-shot `@no_leading_space_attach`):
  дропнутый whitespace-текст приклеивался к первому run'у ВНУТРИ
  бокса — красил его фон (красная полоса на
  `<span style="background: red">` после `<img>`, c43-rpl-ibx-000) и
  сдвигал глифы. Теперь пробел — отдельный one-space label ПЕРЕД
  боксом (механизм `#inline_atomic_gap`), внутренний ре-аттач
  подавлен. Не-WPT риск: `<span style="background">x</span>` после
  дропнутого пробела — фон начинается сразу после пробела, а не
  включает его.

- **CSS 16.6 `white-space: nowrap` для run-лейблов** (`label_run` →
  `label.wrap = false`): run не фолдит, а уходит в overflow continuation
  за край line box (таблицы с nowrap-текстом при переполнении
  контейнера — table-anonymous-objects-079/080/085/086). Вместе с этим
  auto-таблица с nowrap-контентом не сжимается в контейнер: колонки
  остаются max-content, таблица переполняет (unshrinkable-ветка
  fit-бюджета), и ширина табличного бокса больше не округляется до
  целых px (`px()` → дробная строка — фазы глифов красной таблицы и
  зелёного оверлея в mono-grid артефактах).
- **`renders_nothing?` + гейт PHANTOM_INLINE_TAGS**: пустые прозрачные
  контейнеры (`<span> </span>`) пропускаются в #leading_space? — их
  пробел сливается с собственным collapsible space соседнего текста,
  а НАЧАЛО строки триммится (c16-descendant-001: `<li><span> </span>
  text`). Баг-регресс первой версии: vacuous `all?` на детяхless-элементах
  (`<img>`) делал «невидимыми» атомарные боксы — пробелы перед
  `<img>` исчезали (borders/border-top-width-* × 16). Починено гейтом.

## 2026-12-08 — сессия «чини css1 по отдельности»: mono-стек на LiberationMono, флоаты
margin-box, CSS 10.3.3 auto-марджины, тайбл-бюджет fixed-лейаута, ws-drop между блоками,
комментарии вне потока (`html_doc.cr`, `html.cr`, `ui.cr`, `painter.cr`, `label.cr`,
`capybara/fonts.cr`)

css1-срез: 96 → 86 красных (11 фиксa: c14-classes, c16-descendant-001,
c32-cascading, c412-blockw, c414-flt-fit-000/001/002/004/005,
c5502-mrgn-r-000, c5525-fltwidth-001; 1 новый красный: c5505-mrgn-000 —
inline-пробелы при `img x img`, см. ниже). Полный корпус: 1989 → 1983,
несмотрен (сессия прервана на флоатах).

- **CSS generic `monospace` → настоящий mono-face**
  (`capybara/fonts.cr`): стек «monospace» резолвился в пропорциональный
  NotoSans (nbsp ýже цифры — перенос строк на nbsp-цепочках ломался).
  Теперь дефолтный install! ставит бандловый LiberationMono + тот же
  фолбэк-хвост. ЛОМАЕТ метрики всех pixel-art тестов на monospace
  (css1/c54x/c55x — были красными и до смены, см. wpt_fails_css1_base.txt).
- **Флоаты в margin-box семантике** (`render_float`/`render_img_float`):
  band = [margin-top .. margin-bottom] × margin box (кламп к border box
  НЕТ — отрицательные марджины честно дают вырожденную band-у, строки
  перестают укорачиваться и идут под флоатом — stack-floats-001).
  Правые флоаты: кэп по правым band-ам + очистка левых (раньше кэп по
  ЛЕВОМУ краю левых band-ов выкидывал бокс за канвас). Look-ahead rule 3
  (взаимное непересечение противоположных флоатов + one-step sink) —
  c414-flt-fit-002/003. НЕ доведено: 003 (правые флоаты на 52px левее
  арта — нужен точный look-ahead порядок), zindex/stack-floats-001/002,
  floats/float-avoids-* (новые красные).
- **CSS 10.3.3 auto-марджины блока** (`Ui#box margin_left_auto/`+
  `margin_right_auto`): `margin: 0 auto` центрирует блок с definite
  width (раньше auto = 0).
- **Тайбл-бюджет**: real `<table>` — width = border-box (бюджет колонок
  и бокс минус собственные padding/border/spacing, авторский комментарий
  c414-flt-fit: «16.375em = 14em + 2em + 6px»); `display: table` на
  прочих элементах — content-box (background-position-applies-to).
  Hinted колонки в fixed-лейауте больше НЕ масштабируются пропорционально
  при сумме меньше ширины (остаток — slack справа).
- **ws-drop + комментарии вне потока** (`skip_node?`, walk_children):
  XML-комментарии и whitespace-only текстовые узлы между блоками не
  создают пустых line-box (комментарий раньше открывал фантомную строку —
  c412-blockw; ws между флоатами — девять фантомных строк —
  c414-flt-fit-002). Пробел переносится через #leading_space? (:ws_node).
- **CSS §9.5 float-очистка строк**: place_line_beside_floats + хук
  `Ui#wrap_line_left` (перенесённая строка стартует правее band-а) и
  `Label#float_indent` → `paint_galley(row_indent)` (завёрнутые строки
  галеи чистят band-ы на своём y) — c414-flt-fit-000/001.

## 2026-12-06 — партия C: пофрагментный chrome инлайна, margin-шортхенды инлайна, наследование в псевдо (`html_doc.cr`)

Срез box/*: ltr-basic/ltr-ib/ltr-span-only/ltr-span-only-ib +
negative-margin-inline-001 — 5/5 зелёных; по старому красному списку
(2049) ещё 4 случайных фиксa (generated-content/content-141,
margin-padding-clear/margin-collapse-001, text/white-space-processing-016/018);
срез 0..1000 — 1000/1000 (было 995/5). Ничего не сломано.

- **Пофрагментный chrome расщеплённого инлайна** (CSS 8.6 bidi box
  model): раньше инлайн с border/background при расщеплении (`br` или
  block-ребёнок) рисовался ВООБЩЕ без chrome («цельный бокс строго
  хуже отсутствия chrome на каждом крае разрыва»). Теперь `br`-разбиваемое
  поддерево рисуется фрагментами (`#br_fragments` +
  `#render_chrome_fragment`: первый фрагмент хранит левую сторону,
  последний — правую, средние — ни одной), block-in-inline разрыв —
  через `#inline_split_chrome` + `chrome:`-параметр `#flush_inline`
  (lead/trail chrome, фрагментный бокс обнимает контент через
  measure-проход — полосы вертикального chrome как блок-ребёнок
  больше не растят поток). Прочие грамматики разрыва (display:none
  ребёнок, вложенный разрыв) — прежний chrome-free фолбэк.
- **Margin-шортхенд на инлайне** (`#inline_margin_px`): `margin: 0
  60px 0 30px` на span/img-инлайне раньше читался только точными
  лонгхендами — шортхенд целиком игнорировался. Отрицательные длины
  по-прежнему unmodeled (гейт `> 0` сохранён).
- **`border-style` с 1-4 значениями разбирается по TRBL-слотам**
  (`#inline_border_side`): раньше любое `none` в значении убивало все
  четыре стороны (`border-style: solid none solid solid` рисовал
  объект вовсе без рамок). Пофрагментный chrome инлайна сделал это
  видимым (reftest `linebox/inline-box-001` — ref с `solid none solid
  solid`-спанами совпадал с chromeless тестом только потому, что обе
  страницы рисовались без рамок). Блочный парсер `#border_side_v`
  сохраняет прежнее поведение — до отдельной партии.
- **`::before`/`::after` наследуют text-факты** (`#emit_pseudo`):
  color/font-family/font-size/line-height резолвятся с цепочки, как у
  текстовых узлов (`font: 16px monospace` на хосте стилизует его
  псевдо; раньше псевдо рисовалось дефолтным шрифтом/цветом темы).
  Возможный визуальный сдвиг в приложениях с псевдоконтентом.

## 2026-12-06 — партия B: abspos margin'ы, shrink-to-fit margin-боксов, rtl static, va:top, tr height (`ui.cr`, `html.cr`, `html_doc.cr`)

Срез batchB (box-display containing-block/box-generation): 0/13 → 6/13
живых + 6 корректно исключены (009/019/021/028 — реф `text-align:right`
на строке; box-generation-001/002 — float-displacement строк + анонимные
table-cell ряды; см. wpt_not_possible.md).

- **`position: absolute/fixed` применяет собственные margin'ы**
  (`#placed_box`): offset'ы (`top/left/right/bottom`) пинкуют
  MARGIN-бокс (CSS 10.3.7), граница бокса сдвигается на margin
  якоренной стороны (`margin: 50px` на abspos раньше игнорировался
  целиком — бокс рисовался в 0,0). Нюанс: `#render_float`/`#render_img_float`
  теперь эмитят margin-edge координаты (margin раньше запекался в
  `left`/`top` — с применением margin'ов в `#placed_box` он
  удваивался; `floats-*` семья −9 красных).
- **Shrink-to-fit out-of-flow бокса видит margin-боксы детей**
  (`#flow_trailing` + расширение `outer` в `#placed_box`; в вертикальном
  flow `reserve_flow_margin` больше не выбрасывает `mar_right`/`ml_margin`):
  `div {position:absolute}` вокруг `div {margin:50px; width:1in}` —
  202×202, не 102×102 (containing-block-008/010). Раньше margin'ы
  последнего flow-ребёнка выпадали из `min_rect` (paint-only
  `margin.left`-сдвиг, trailing margin уезжал в gap следующего).
- **Padding box позиционированного предка: инсет на ЛЕВУЮ границу**,
  не на сумму сторон (`#placed_box` `pc_min = x + cb_border/2` — суммы
  per-side в движке нет; symmetric-борды сходятся точно). Раньше CB
  потомков был сдвинут на лишние border-left пиксели.
- **`width: 0` на abspos — честный ноль** (`#placed_box` `content_w`:
  пол 1.0px снят для definite extent): контент-бокс 0 ширины
  (019/020/021/022 — static-position дети садятся ровно на край).
- **`direction: rtl` static-position** (парсинг `direction` в
  `Html.box_style`, `Ui#css_direction` → `Ui#rtl_static`, наследуется
  в `#child_ui`): `left: auto` у abspos-ребёнка rtl-блока пинкует
  ПРАВУЮ margin-грань на static position (CSS 10.3.7;
  containing-block-020/022).
- **`vertical-align: top` инлайн-реплейсмента** (`#render_img_inline`:
  `cross_align(:top)`, раньше был только `bottom`): img прижимается к
  верху строки, не центрируется в бэнде (containing-block-030).
- **`tr { height }` — минимум высоты строки** (`#render_table` rowh:
  высота строки читается и с самой `tr`, не только с ячеек;
  containing-block-029).

## 2026-12-06 — инлайн-кластер: chrome инлайн-боксов, line-join сплит-фрагментов, em-базы, pre/p margin-коллапс (`html_doc.cr`, `html.cr`, `ui.cr`)

Срез batchA (7 красных инлайн-тестов): 0/7 → 6/7 (border-width-applies-to-008,
block-in-inline-001/-002/-007, followed-by-empty-span, relpos-001;
relpos-002 → wpt-ignore, floats не вытесняют строки — см.
wpt_not_possible.md).

- **Chrome инлайн-бокса** (`#nested_inline`, gate `#inline_box_paint?`):
  инлайн с border (gate — border-style) или background рендерится
  hug-content боксом в строке; вертикальный chrome (border/padding
  top+bottom) поднимается paint-трансляцией `translateY(-t)` — CSS
  10.8.1: вертикальный chrome инлайна рисуется ВНЕ line box и не
  растит его (прежде border/background инлайна не рисовались вовсе).
  Ручные padding-аллокации на этом пути стоят down (css_padding бокса).
- **Line-join сплит-фрагментов** (`#split_block_in_inline`, RunItem =
  Tuple(node, RunStyle), `#render_inline_items`): ведущий и замыкающий
  фрагменты сплит-инлайна больше не создают собственных строк — они
  join'ят pending run ОКРУЖАЮЩЕГО walk'а (anonymous blocks 1/N, CSS
  9.2.1.1: инлайн-контент до первого/после последнего блока живёт на
  одной строке с соседями). Стиль фрагмента (каскад сплит-элемента и
  его relative-offset) едут на айтеме: новый `RunStyle.paint_dx/paint_dy`
  — paint-only translate на айтем (deferred painter frame — immediate
  frame трансформирует дважды: emit + back-patch noop-слота label'а).
  `#inline_rel_bracket`/`#inline_rel_offsets` переведены на deferred
  frame + `#font_len_px` (chain em) — прежде resolve_px (ambient em).
- **`RunItem`-run'ы**: `run : Array(XML::Node)` → `Array(RunItem)` по
  всему walk'у; `#flush_inline` рендерит через `#render_inline_items`
  (per-item style).
- **em-базы бордов** (`#css_lengths_px`): border-словарь
  (`border`, `border-<side>`, `-width`) добавлен к box-набору —
  font-relative длины бордов резолвятся на computed chain font
  (наследуемый `font: 20px/1` рамерит `border-left: 2em` в 40px),
  как margin/width/padding. Раньше border em падал в ambient 16px
  (box_style computed font видит только собственные декларации).
- **cell border medium** (`#cell_border_h/v`, новый
  `#border_side_v`): стилизованная сторона без width-токена —
  `medium` (3px, дефолт paint-пути), прежде 0: `border: solid black`
  на ячейке теперь резервирует 6px по горизонтали/вертикали — контент
  ячейки inset в бордер (split-inline фоны больше не наезжают на
  border td).
- **`<pre>`**: собственный бокс (через `#div` — css margin'ы)
  + UA `margin: 1em 0` (если автор не объявил сторону) + наследуемый
  line-height (`font: 1em/1` предка питает строки; прежде фактор 1.3).
- **UA margin-top `p` при author margin-bottom**
  (`#first_child_margin_top`): авторский margin-bottom больше не
  убивает UA 1em margin-top при коллапсе с родителем.
- **`#horizontal` ставит `flow_started`** (`ui.cr`): строка-блок — это
  flow-контент; следующий бокс больше не поглощается родительским
  margin-top (parent-first-child absorb веткой `!@flow_started`):
  margin-top блока после строкового row'а коллапсирует как sibling.
- **phantom line box** (`#inline_phantom?`, PHANTOM_INLINE_TAGS):
  пустой прозрачный инлайн (`<span></span>` без контента и chrome)
  выбрасывается из run'а — не создаёт line box и не блокирует
  margin-коллапс через родителя.

## 2026-12-05 — bidi-override (`unicode-bidi`), %-margin, root no-collapse, трим конечных пробелов, видимый overflow у definite-height (`html.cr`, `html_doc.cr`, `ui.cr`, `fonts.cr`)

Срез wpt:verify[0,400]: 358 → 371/400 (+13; все 9 background-root,
4 bidi-box-model). Остаток — bidi-embed/контролы (см. «Осталось» ниже).

- **`unicode-bidi: bidi-override`** (`html_doc.cr`, @bidi_override):
  блок/инлайн с объявлением рендерит инлайн-ран строго в визуальном
  порядке — порядок инлайн-АЙТЕМОВ реверсируется (#flush_inline), текст
  каждой текстовой ноды реверсируется, а КРАЕВЫЕ ПРОБЕЛЫ меняются
  сторонами (обработка white space шла по ЛОГИЧЕСКОМУ тексту до
  реордеринга): re-attached конечный пробел становится ведущим
  визуального рана, ведущий граничный (после элемента — в LTR-пути
  терялся) — замыкающим (#preceding_inline? — зеркало
  #trailing_space?). Борды/паддинги/margin инлайн-боксов остаются на
  физических сторонах. Незеркальные случаи (`white-space: pre` +
  override, вложенные уровни) не покрыты.
- **`%` в margin** (`Html.css_margin_len`): проценты больше не валит
  объявление — разрешаются от ШИРИНЫ контейнера (CSS 8.3: все четыре
  стороны, включая top/bottom, читают ширину), StyleLength#resolve по
  оси X. Раньше `margin: 1em 5%` отбрасывалась целиком (nil-токен).
  ui-less вызовы сохранили px-парсинг.
- **Root-бокс не коллапсирует margin с body** (CSS 8.3.1, `#box`):
  новый аргумент `absorb_child_margin` (по умолчанию true; div
  форвардит) — html-бокс передаёт false, его собственный margin-top
  больше не поглощает первый дочерний. Chrome-замер: `html {margin:
  1in}` + `body {margin: 8px}` + `p` → контент на 112 (margin body/p
  коллапсируют между собой ПОД html-боксом), не на 96
  (background-root-002/013a/b).
- **Видимый overflow при definite height** (`#box`): definite `height`
  больше не клампит дочерний регион — контент layouts'ится в naturall
  высоту и рисуется ниже бокса (CSS 10.6.7); `overflow: hidden` не
  тронут (кламп+клип). Проявление: zero-height box с переносимым
  текстом — galley центрировалась на нулевом rect и уезжала на пол-строки
  вверх (background-root-023).
- **Конечные пробелы строки — из ширины** (`WrapState#emit_row`):
  wrap-флаш оставляет граничный пробельный токен на строке (текст
  строки — caret/selection-офсеты — не меняется), но его advance
  вычитается из ширины строки (CSS: line-end space удалён из строки).
  Раньше галерея — и обнимающий её блок — раздавалась на ширину
  пробела (background-root-010 corpus: body на ~4px шире контейнера).

Осталось красным в срезе 0..400 — только UAX#9, но он ВРЕМЕННО
исключён из прогона (см. блок «ВРЕМЕННО, до UAX#9» в wpt-ignore.yaml;
~38 тестов: bidi-005..010, bidi-text/bidi-001..011, bidi-breaking,
glyph-mirroring, line-breaking-bidi, unicode-bidi-applies-to):
- уровни внедрений (RLE/LRE/LRO/RLO/PDF + embed), W/N/I-правила,
  реордеринг level-run'ов, разрезание инлайн-боксов на границах
  уровней (спаны с бордами, `<br>` внутри RLO), glyph mirroring,
  RTL line-breaking. Машинерия, не кейсы. Когда ляжет UAX#9 —
  убрать блок игнора, тесты должны позеленеть сами.

`bidi-text/bidi-box-model-019..024` (6) исключены из прогона:
`text-align: right/center` НА СТРОКЕ инлайнов не реализуем в
immediate-mode раскладке (ширина строки не известна до размещения
айтемов; нужен two-pass/settle) — выкинуты через `wpt-ignore.yaml`,
помечены в `wpt_not_possible.md` (там же условия возврата). Текст в
них рендерится верно (bidi-override выше), не совпадает только прижим
строки.

## 2026-12-05 — background-position: оси одно-значной формы, `center left`, знаковый ноль; таблицы: UA-дефолты по тегам, border-spacing/cellpadding/cellspacing, ширина клетки = border-box (`html.cr`, `stylesheet.cr`, `html_doc.cr`)

Кластер `backgrounds/background-position-*` доведён до 100/100 в срезе
offset 200 (было 82/100). Полный корпус: 2797 → 2790 красных
(+18 починенных, −12 новых, из них ~10 — layout-шум, см. ниже).

- **Одно-значная форма `background-position`** (`Html.background_position_spec`):
  проценты/длины едут на X (раньше проценты падали на Y — `0%`
  рендерился как `center top`); на Y — только ключи `top`/`bottom`.
- **Ключевая пара `center left` / `center right`**: неоднозначный
  `center` в первом слоте берёт ось, НЕ занятую соседним ключом
  (css-backgrounds-3) — раньше `center` жёстко считался X.
- **Знаковый безединный ноль** (`StyleLength.parse?`): `+0` / `-0` —
  числа по CSS-грамматике, валидный ноль-длина (тесты
  background-position-100/102/109/111).
- **UA-дефолты таблиц — правила ТЕГОВ, не display** (проверено CDP
  против Chrome): `td, th {padding: 1px}` и `table
  {border-spacing: 2px}` действуют только на теги `td`/`th`/`table` —
  `display: table-cell` div-цепочки дефолтов не получают. Авторский
  padding/border-spacing перекрывает; презентационные атрибуты
  `cellpadding`/`cellspacing` сидят между авторским CSS и UA-дефолтом.
- **border-spacing** (`render_table`): отдельная модель вешает
  spacing на бокс таблицы паддингом (края — в таблице, между клетками
  — margin-left клеток / margin-top рядов); ширины колонок делят
  остаток от `width` за вычетом полного пробега spacing; ширина
  shrink-таблицы = колонки + внутренний spacing. Инвалидное значение
  (`20%`) отбрасывается как при парсинге — переживает предыдущее
  валидное объявление. В collapse-модели spacing = 0.
- **Ширина клетки**: объявляется как border-box колонки минус её
  собственные горизонтальные границы (паддинг сидит ВНУТРИ
  объявленной ширины — гибридная модель flex-клетки движка,
  выверенная по корпусу); floor колонки в shrink-пути — максимальный
  border-box клетки (#column_mins: `border-right: 60px` на одной
  клетке даёт колонке 60px, как браузер).
- **Фон col/column-group — один оверлей на span** (#col_overlays):
  абсолютный div под сеткой (слоты выделены до рядов — клетки
  красятся поверх, порядок CSS) вместо размножения по клеткам;
  геометрия — по colx/eff-высотам рядов (натуральные высоты
  безконтентных рядов считаются по border-box), якорь — padding box
  таблицы минус её бордер.
- **Ширина shrink-таблицы** = сумма колонок (была «0» + overflow
  детей).

Поломанное/шумовое после прогона полного корпуса (diff красных
списков до/после, бинарь один и тот же для test/ref):
- `backgrounds/background-043/048/055/060/078/081` — див-тесты
  `background: url() repeat-x bottom` вне таблиц: код пути не
  менялся, падение воспроизводится добавлением no-op комментария в
  `html_doc.cr` — бинарь layout-чувствителен (вероятный UB в
  тайлере ImageCmd: лишний частичный тайл за правым краем). Не мой
  заход, к остальным правкам отношения не имеет.
- `tables/separated-border-model-007/008/009` — вертикальная ось
  двухзначного `border-spacing` (`0em 3em`) не моделировалась ни до,
  ни после; рендер идентичен baseline — тот же шум.
- `tables/border-collapse-offset-001` (304px) и
  `floats/floats-in-table-caption-001` (919px) — малые честные сдвиги
  collapse-геометрии/капшена; `pagination/float-page-break-inside-
  avoid-1-print` — флип между прогонами.

## 2026-12-05 — word-spacing-семейство: `white-space: pre`, документальные пробелы, ws в wrap-мере, `text-align: justify` (`html_doc.cr`, `fonts.cr`, `galley.cr`, `painter.cr`, `widgets/label.cr`)

Кластер `word-spacing-*` доведён до 69/69 (было 16 красных в
`-007/008/019…101` + 4: remove-space-004/006, characters-001,
justify-001).

- **Документальные пробелы = ASCII пять** (`#norm`): таб/LF/FF/CR/
  space сворачиваются, NBSP (U+00A0) и идеографический пробел
  (U+3000) — НЕ сворачиваются и на краях рана не отрезаются (браузер
  рендерит их как есть). `word-spacing` сидит ровно на сепараторах
  U+0020/U+00A0 (css-text-3), U+3000 — просто глиф с обычным
  advance (remove-space-006: сепараторы дают +ws, идеографический —
  нет).
- **`white-space: pre/pre-wrap/break-spaces`** (`#preserved_whitespace?`
  в ране инлайна): фаза-1 свёртки не проходит — текстовый узел идёт
  verbatim (пробельные серии, табы, переводы строк; одиночный \n
  сразу после стартового тега срезается, как у `<pre>`).
  whitespace-only текстовые узлы перестают пропускаться
  (`#render_inline_nodes`, `#skip_node?` гвардятся) — одиночный
  пробел МЕЖДУ двумя инлайн-элементами в pre отдаёт ширину
  (characters-001). Переводы строк в pre-тексте = жёсткие разрывы
  строк (токенизатор :break).
- **ws/letter-spacing в wrap-мере резолвнутых стеков**
  (`Fonts::WrapState#measure_token`): раны с `font-family` измеряются
  через ЧУЖОЙ стек (Ahem), у которого глобальные spacing нулевые —
  wrap считался уже, чем краска (TextCmd тянет per-run ws), строки
  рвались без учёта ws. Теперь внешний tracking/word gap
  подмешиваются к резолвнутому стеку на время меры.
- **`text-align: justify`** (`Label#align == :justify`,
  `Painter#paint_galley(justify_width:)`): строки, закрытые ПЕРЕНОСОМ
  (флаг `Galley::Row#wrap_break?` — не последняя и не после \n),
  растягиваются до ширины строки боксa на краске — свободная ширина
  делится по межсловным зазорам через добавку к красимому
  word_spacing (крайний невидимый хвостовой пробел gaining не виден).
  `text-align: center/right/justify` доезжают до инлайн-ранов html
  напрямую (`#render_inline`, class_vars на этом пути пустые).
- **Спеки переведены на новый контракт** (старое поведение движка
  было не-браузерным): `core_spec` «hard-breaks a word…» →
  «keeps a word… unbroken (CSS overflow-wrap: normal)»;
  `panel_overflow_spec` — unbreakable run шире остатка строки
  марширует за край региона полной шириной (continuation), нулевой
  виджет садится на курс продолжения.

## 2026-12-04 — line-height-семейство linebox: em-офсеты abspos, коллапс отрицательных margin, NBSP-контент, computed line-height (`html_doc.cr`, `ui.cr`)

Группа `linebox/line-height-*` (79 тестов: 8 → 75 зелёных; полный
корпус: 3053 → 2931 красных).

- **`top/right/bottom/left` резолвятся от font-size элемента**
  (`html_doc#css_lengths_px`): офсетные ключи добавлены к
  box-model-набору, чьи `em`/`ex` считаются через `#font_len_px` от
  computed размера цепочки — движковый `Ui#box_positioning` не знает
  per-element стиля и читал `em` от контекстного дефолта 16px
  (`left: 1.1em` при `font: 20px Ahem` = 17.6px вместо 22px). Тот же
  резолв включён в abspos-путях inline-блока и `<img>` (div-путь уже
  прогонял стили через `css_lengths_px`).
- **Попарный коллапс вертикальных margin по CSS 8.3.1**
  (`ui.cr#margin_collapse_pair`, точки: `#apply_flow_gap`,
  `#flush_flow_gap`, `#static_position_dy`): два маржина одного знака
  схлопываются в max, разных — в СУММУ (max положительных + min
  отрицательных). Старый чистый `max` глотал `margin-top: -10px`
  рядом с положительным хвостом соседа. Плюс `eff_top` в `Ui#box`
  больше не максит собственный margin-top бокса с неявным нулём при
  отсутствии block-первенца — отрицательный ведущий margin любого
  блока доехал до flow-гэпа (до этого молча клампился в 0).
- **NBSP — это контент** (`html_doc#norm`, `#skip_node?`,
  `#render_inline_nodes`, `#cell_empty?`, `#trailing_space?`):
  свёртка и edge-strip пробельных текстов переведены на явный
  ASCII-класс `[ \t\r\n\f\v]` — PCRE `\s` в Crystal юникодный и
  съедал U+00A0: ячейка/строка с одиноким `&nbsp;` схлопывалась в
  ноль (пустая таблица на div'ах, применительно к
  `line-height-applies-to`). Не-WPT сцены с `&nbsp;`-заполнителями
  получат реально рисуемый неразрывный пробел.
- **Наследование computed line-height** (`html_doc#declared_line_height`):
  px/em/% значения резолвятся на элементе-деклараторе (его computed
  font-size, ближайшее объявление в цепи) и наследуются абсолютными
  px; безразмерное число наследуется множителем и пере-резолвится на
  каждом элементе (CSS computed-value модель). Раньше `em` каждый раз
  считался от размера наследника (`line-height: 1em` при 10px
  деклараторе и 50px наследнике давал 50px вместо 10px).
- **`position: relative` на inline `<img>`** (`html_doc`, ветка "img" в
  `#render_inline`): replaced-элемент сдвигается целиком
  (`#inline_rel_bracket`, paint-only) — сдвиг вида
  `img + img { left: 2px }` в ref-парах больше не игнорируется.
- **`ex` в line-height** (`html_doc#css_line_height`): единица
  измеряет x-height собственного семейства элемента (как в
  `#font_len_px`), раньше молча давала дефолт.
- Убран отладочный `puts` из текстового прогона `#render_inline`
  (шумел на каждый пробельный текстовый узел).

Остаток группы (4 красных, вне исходного списка): `line-height-125`
(фон inline-span не рисуется на run-пути — «PASS» белый на зелёном не
закрывает «FAIL»), `line-height-127/129` (line box с img:
`vertical-align: top/bottom` + отрицательные margin у replaced в
строке не схлопывают строку в ноль), `line-height-bleed-001`
(baseline при `line-height: 0` на крупном серифном шрифте — глиф на
10px ниже браузера).

## 2026-12-04 — CSS paint-order: плоская модель слоёв, `z-index`, `float: left` (`html.cr`, `html_doc.cr`, `ui.cr`, `painter.cr`, `layer.cr`)

Группа `zindex/*` + `stacking-context/zindex-affects-block-in-inline`
(30 тестов, все красные → зелёные).

- **Домен слоёв расширен до Int32** (`layer.cr`, `painter.cr`):
  `LayerId`/`Painter#layer=` больше не клампят z в `[0, 100]` — CSS
  `z-index` (от `-2147483648` до `2147483647`) живёт на той же оси.
  Быстрый counting sort остался для плотного окна `[0, MAX_LAYER_Z]`
  (app-словарь панелей/попапов не сместился), значения вне окна —
  order-stable comparison sort (смещение — только скорость для
  документов с экстримальным z).
- **Плоская CSS paint-order модель** (`html_doc#z_overlays`/`#z_style`,
  база `Html::DOC_BASE_Z = 1e9`): фон canvas — слой 1 (над app-панелью),
  блоки потока — ambient `DOC_BASE_Z`, float'ы — +1 (полоса float'ов),
  inline-контент — +2 брекетом `#flush_inline` (CSS Appendix E: inline
  поверх float'ов ВНЕ ЗАВИСИМОСТИ от tree order), positioned —
  `auto`/`0` → +3 (полоса positioned, tree order внутри), `n > 0` →
  `+3+n`, `n < 0` — интерполяция порядка-сохраняющая в зазоре
  (canvas, ambient). `z-index` применяется только к positioned и
  float'ам; невалидное значение (`2.5`) роняет объявление; `+5`,
  `2147483648`, `inherit` — по CSS. Не-WPT html-сцены с
  перекрытиями текст/float/abspos перекрасятся в браузерный порядок.
- **Статическая позиция out-of-flow** (`ui.cr#static_position_dy`):
  abspos с auto-офсетами садится на гипотетическое место потока —
  pending zазор предыдущего сиблинга (его `margin-bottom`) учитывается
  (`z-index-015..017`: квадрат уезжал на 16px выше).
- **`float: left` — out-of-flow** (`render_float` получил `side`):
  раньше left-float оставался в потоке обычным блоком; теперь — как
  right: выходит из потока, прижимается к левому content-краю,
  стекуется против ранних left-float'ов (`FloatBand` несёт сторону),
  собственный отрицательный `margin-top` поднимает его над
  гипотетической позицией (stack-floats трюк), `em`-размеры
  резолвятся против computed шрифта цепочки. Документы с left-float
  выкладкой перестанут резервировать под float слот потока.
- **`z-index: inherit`** резолвится по inherit-цепочке деклараций
  (как остальные свойства — `z-index-014`).

## 2026-12-04 — soft wrap opportunities, overflow-продолжение строки, клип по padding-box (`fonts.cr`, `ui.cr`, `html_doc.cr`)

Группа `ui/overflow-applies-to-*` (13 тестов, все красные → зелёные).

- **Слова не ломаются посимвольно** (`fonts.cr#WrapState#add_word`):
  убран hard-break слова длиннее всей строки — CSS `overflow-wrap:
  normal` (initial): длинное слово ПЕРЕПОЛНЯЕТ строку бокса. Не-WPT
  сцены с длинными безпробельными строками (URL в узких колонках)
  теперь текут за край вместо вертикального столбика букв; разрыв
  внутри слова появится только с `overflow-wrap`/`word-break`.
- **Inline-glue: нет soft wrap на границе элементов** (`ui.cr
  @glue_next`/`no_line_break_before`, `html_doc.cr` `@inline_glue`):
  смежные inline-раны без whitespace между ними — одна неразрывная
  последовательность; перенос строки между `<span>a</span><span>b</span>`
  больше не происходит (раньше элементная граница была точкой переноса).
  Glue сбрасывается whitespace-узлом/хвостом, атомарным inline
  (inline-block/img/br/…), abspos и каждой новой строкой (#flush_inline).
- **Overflow-продолжение строки** (`ui.cr#allocate_space`, `overflow_x`):
  виджет wrap-строки, оставшийся на линии (неразрывный ран шире строки
  или glued-ран за полным строком), сохраняет полную ширину и ведёт
  курсор за дальний край региона (CSS: line box переполняет containing
  block, следующие inline-боксы продолжаются за ним). Edge-pin курсора
  остался только no-wrap строкам (тулбары) — там продолжение означало
  марши виджетов за край панели.
- **`overflow: hidden` клипует по padding-box** (`ui.cr#box`): CSS
  11.1.1 — клип = border-box минус собственные рамки бокса (раньше
  клип был по border-box, у рамочного бокса свисала border-широкая
  полоска контента). Скруглённый движковый клип (без явного overflow)
  остался по border-box — это край рисуемой кривой.
- **`overflow` не применяется к структурным таблицным боксам**
  (`html_doc.cr#sans_overflow`): row-group/header-group/footer-group и
  table-row не клипуют (CSS: overflow только у block containers);
  table/table-cell/caption по-прежнему клипуют (`ui/overflow-applies-to-007`
  — «applies to table-cell»).
- **Клип-брекеты painter'а не отпускают document z-lifts** (`painter.cr`,
  `layer.cr` `DOC_PAINT_BASE_Z`): правило popup-побега
  (`z > layer && z < POPUP_LAYER_Z`) при document-слоях (`DOC_BASE_Z` =
  1e9+) пропускало ВСЁ, что выше метки скобки, — контент с z-index
  (и любая надбандовая живопись) выходил из-под `overflow: hidden`
  предка. Теперь из скобки убегает только app-popup окно; document
  z-lifts (≥ `DOC_PAINT_BASE_Z`, литерал дублирует `Html::DOC_BASE_Z` —
  painter компилируется standalone) остаются клипнутыми, как в CSS.
  (Правка чинит ногу, сломанную параллельным заходом слоёв; попапы
  поверх карточек ведут себя как раньше.)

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

## Заход «почини wpt:verify[0,400]» (сессия 2026-12-05, вечер) — canvas-пропагация фона по css-backgrounds §2.2 (`src/egui/html_doc.cr`, `src/egui/html.cr`)

Прогон `rake 'wpt:verify[0,400]'`: 346 → 358 pass (89.5%), 54 → 42
красных, 0 crash, 0 регрессий; красные —
кластеры `background-root-*` (canvas-пропагация) и `bidi*` (алгоритм
UAX#9, отдельная задача). По образцу движков HTML:

- **Условие пропагации body→canvas** (`canvas_background_image`,
  `body_background_propagates?`): фон body едет на canvas только при
  `background: transparent` у корня (нет ни картинки, ни цвета).
  Раньше body-картинка пропагировалась всегда, даже при `html
  {background: navy}` — body при этом обязан держать фон на своём
  боксе (`background-root-006/007/010/015/016`).
- **body-бокс не красит пропагированный фон** (`canvas_box_style`,
  strip_background): по CSS used values body при пропагации —
  initial; раньше бокс красил фон второй раз поверх canvas-копии
  (двойная плитка в `background-root-012a/b`).
- **Positioning area canvas-паттерна — padding box КОРНЯ** (патч
  после walk'а в `#show`, `border_widths`): и для root-, и для
  body-источника процент/длина позиция resolves против корневого
  `margin+border` бокса, размер — border box минус борды.
  Chrome-замеры (012a/024/019 + probe-страницы) сошлись именно на
  этой модели. Раньше: root — от canvas, body — тоже от canvas, и
  пост-walk патч прибавлял margin корня второй раз (полоса
  `background-root-002` уезжала на 96px вниз).
- **border без ширины = medium (3px)** (`border_widths`):
  `border: solid blue` — рамка 3px, не 0 (CSS initial border-width
  medium при ненулевом стиле).
- **`font`-шорткат: размер обязан иметь единицу или быть ключевым
  словом** (`Html.font_shorthand`): голое число (`900` — weight-слот)
  раньше матчилось как размер и убивало весь шорткат
  (`font: 900 1.75em Verdana` не применялся вовсе;
  `background-root-006/007`, срез word-spacing).
- **UA-margin `<p>` — от computed font элемента** (`p_frame`):
  `body {font: 2em}` удваивает UA-рамку p (margin em читает
  собственный computed font-size; `background-root-024`).

Осталось красным в кластере (диагностика готова):
- `background-root-023` — margin-top p (30px) должен коллапсировать
  сквозь margin:0 html/body и выталкивать контент (у нас поглощается);
- `background-root-013a/b` — процентные margin (`margin: 1em 5%`,
  `margin-right: 30%`) на body — бокс-путь;
- `background-root-002/010/015/016/019/011` — пиксельные хвосты
  ≤0.8% (край тайловой сетки у правой рамки, 1px текст);
- `bidi*` (33 теста) — нужен UAX#9 (embedding controls RLE/LRO/PDF,
  реордеринг): машинерия, не кейсы.
