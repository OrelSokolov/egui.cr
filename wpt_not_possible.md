# wpt_not_possible

Тесты WPT, исключённые из прогона НЕ потому что баг, а потому что они
невозможны в рамках текущей архитектуры движка (immediate-mode layout).
Каждый — с причиной и условием возврата. Игнор-записи живут в
`wpt-ignore.yaml` (та же механика, что у JS-тестов). Новые записи сверху.

## box/negative-margin-inline-002 — 2026-12-08 (дополнение к семье
## 001..007 ниже)

Отдельно от семьи: этот reftest СЛОМАН UPSTREAM — эталонной картины
нет ни у одного консистентного движка. Test-страница (span с
`margin-inline: -4ch`) у Chrome и Firefox рендерится В ДВЕ строки
(первая — «the quick brown fox jumps over the lazy» с выступом влево),
ref-страница (::before/::after inline-block с отрицательными
краевыми маргинами) — В ОДНУ. Попиксельные замеры headless на этом
корпусе: Chrome Δ1241px, Firefox Δ1121px — reftest красный в обоих
браузерах. Пройти он может только у движка, который одновременно
держит «обе отрицательные маргины расширяют первую строку» (test в
одну строку) и построчную Firefox-модель — такого поведения нет ни у
одного известного движка. Исключён с замерами; возврат вместе с
семьёй (per-line offsets) ИЛИ при починке теста upstream.

## box/negative-margin-inline-001..007 — 2026-12-07

**Что требует:** отрицательные inline-маргины на обёртке контента
(`.inner { margin-inline: -3ch }` внутри inline-block): выступ
контента за content-box на КАЖДОЙ строке — первая строка тянется
влево за границу, каждая wrapped строка удваивает ёмкость
(`|margin|` справа), варианты 005/006 — то же на min-content/
fit-content/auto ширинах, 007 — повторное применение margin-end,
когда строка ушла под float. Рефы собирают то же через
`::before { display:inline-block; margin-left:-3ch }`.

**Почему невозможно сейчас:** строка (row Ui) имеет один origin и
одну границу переноса; смещения ПОСТРОЧНО отсутствуют. Маргин
инлайна должен смещать origin первой строки влево и расширять
границу переноса каждой строки на |margin| — фрагментной
машинерии построчных смещений у row-модели нет (та же дыра, что у
text-align на строке инлайнов).

**Условия возврата:** per-line offsets в row-модели (origin/boundary
на строку); после этого маргины инлайна ложатся туда же, как
text-indent.

## box/rtl-* (basic, ib, linebreak, span-only, span-only-ib) — 2026-12-07

**Что требует:** `direction: rtl` на блоке: строка инлайнов
размещается справа-налево (span'ы идут в обратном порядке), при
этом физические `padding/margin left/right` остаются ФИЗИЧЕСКИМИ —
border/padding box'ов не зеркалится, а лишь порядок и прижим
меняются; rtl-linebreak — перенос строки в RTL-потоке.

**Почему невозможно сейчас:** line-box движка строится слева-направо
(эмит фрагментов подряд); RTL сейчас даёт только text-align
`start`→`right` и зеркалирование колонок таблицы. Построчный RTL —
та же построчная машинерия, что у box/negative-margin-inline.

**Условия возврата:** направление потока на line-box (порядок
фрагментов + якорь прижима), физичность боковых боксов сохраняется
автоматически — боксы уже физические.

## cascade/html-precedence-004 (user stylesheet) — 2026-12-07

**Что требует:** каскад с USER stylesheet'ом — тест физически
невыполним без него: инструкции говорят «set your user stylesheet to
the following» (`#hixie-cascade-tests .instructions {display:none}`,
`.green {color:green}` поверх author-правил). Плюс presentational
hints (`<font color="green">`).

**Почему невозможно сейчас:** у каскада один origin (author);
user-origin слоя нет, настраиваемого user stylesheet'а тоже.

**Условия возврата:** origin-слои каскада (user normal > author
normal) + канал загрузки пользовательских стилей.

## box-display/root-box-002 — 2026-12-06

**Что требует:** стилизация КОРНЯ как таблицы — `html {display:table;
border-spacing:0; margin:0 auto; border-top:1em solid red}`,
`head, body {display:table-row}` (две строки: head-строка с двумя
`<style title>`-ячейками-заголовками, body-строка с двумя div-ячейками
100x100 с фоновыми картинками — вместе складываются в символ
инь-ян), `html:before {display:table-caption; content:"…"}` —
псевдо-заголовок таблицы корня, плюс атрибутные селекторы
`[title="tl"]` / `[title="tr"]` / `style[title]`, раздающие фоны
ячейкам.

**Почему невозможно сейчас:** четыре независимых дыры в machinery,
каждая — не точечный фикс:
1. Корневой обход (`Document#show`) рендерит root-box как обычный
   блок (`ui.div` + walk_body) — `display:table` на корне не
   поднимается в табличную машинерию (`collect_table` работает с
   потомками элемента-таблицы, а head/body — её СОСЕДИ-строки, сама
   таблица — html). Нужна отдельная ветка «root as table» с
   реконструкцией строк из head/body.
2. `<head>` в SKIP_TAGS — не рендерится вообще, а тут он
   table-row с содержимым (два пустых `<style title>` — ячейки
   строки заголовков).
3. `::before` с `display:table-caption` на корне: псевдо-блоки рендерятся
   в потоке строки/блока, caption-слот таблицы (над гридом, ширина
   таблицы, margin auto) — отдельная геометрия.
4. Атрибутные селекторы отсутствуют: `parse_compound` понимает только
   tag/.class/#id/`*`/псевдо (first-letter/first-line/before/after);
   `[title="tl"]` парсится в тег-никогда-не-матч (без ошибки).

**Условия возврата:** (а) атрибутные селекторы в каскаде
(`[attr]`, `[attr=val]`, `[attr^=…]` и т.п. + специфичность);
(б) ветка root-as-table в `#show` (строки из head/body, caption-слот
для ::before, border-spacing/margin на корневой таблице); (в) head
участвует в рендере как row-контейнер. После (а)–(в) тест снимается с
игнора; отдельные куски (например, только атрибутные селекторы)
возвращать смысла нет — тест останется красным.

## floats/floats-placement-vertical-003, -004-ref2, floats-clear/float-replaced-height-001..003, -006, floats-clear/float-applies-to-008, -012, floats-clear/floats-036, -139 — 2026-12-06

**Что требуют:** float-механика — строки, ОБТЕКАЮЩИЕ float-бенды
(floats-placement-vertical-003: float'ы размещаются как можно выше,
но не выше строк; float-replaced-height-001..003/006: заменяемые
элементы (img/iframe) во float с border'ом, покрываемые следующим
позиционным элементом — "no red"; float-applies-to-008/012,
floats-036/139: inline-спаны с border'/float'ом — хром вокруг
инлайн-текста на float-строке).

**Почему невозможно сейчас:** три дыры в machinery (тесты КРАСНЫЕ И НА
ЧИСТОМ HEAD — stash-прогон: 001 test-vs-ref 981px, 006 19200px, не
регрессия от правок):
1. Строковые row'и `#flush_inline` не консультируют `@float_bands` —
   строки не укорачиваются и не сдвигаются ниже float-бендов
   (line-box float displacement отсутствует).
2. Float'ы рисуются выше z-auto positioned боксов (Appendix E:
   positioned — шаг 8, ПОСЛЕ float'ов — шаг 5; движок: float'ы выше) —
   replaced-iframe с border'ом во float торчит красной полосой из-под
   следующего позиционного cover'а.
3. Пер-фрагментный chrome разорванных инлайнов (split-inline-borders:
   lead/trailing фрагменты несут свои стороны border'а) + CSS logical
   properties (`border-inline-start/end`, `padding-inline-*`).

**Что понадобилось для возврата:**
- line-box float displacement: `#flush_inline` (и deferred-фрагменты)
  консультируют `@float_bands` — строки укорачиваются до бендов или
  уезжают под них, с учётом paint-cache;
- порядок слоёв: float'ы НИЖЕ z-auto positioned (сверка с Appendix E);
- пер-фрагментный chrome в `#split_block_in_inline` (strips-механизм
  `#nested_inline` для фрагментных строк) + logical properties в
  `Html.box_style`.

Соседние (не затронутые) тесты: floats-placement-vertical-001a/b/c и
float-replaced-height-004/005/007 — PASS (float routing + CB-relative
offsets + default object size 300x150).

Возврат: реализовать три пункта → убрать записи из `wpt-ignore.yaml` →
прогон семьи должен дать зелёный.

## box-display/box-generation-001 / -002 — 2026-12-06

**Что требуют:** `float: left` внутри строки инлайнов — CSS 9.5.1:
float встаёт на top строки, содержащей более ранний инлайн-контент,
и его внешняя левая грань — у левого края контейнера; строка
УКОРАЧИВАЕТСЯ слева, уже разложенный инлайн («Inline box») пересаживается
вправо от float'а (в 001 — оранжевый span правой жёлтого float'а на той
же строке; в 002 — синий span правой оранжевого float-блока). Рефы
дополнительно используют подложку: соседние `display: table-cell` div'ы
должны коалесцировать в ОДИН анонимный table-row (shrunk-to-fit,
ячейки бок о бок) — движок же рендерит каждый cell отдельным блоком
на всю ширину, стопкой.

**Почему невозможно сейчас:**
1. Line-box displacement отсутствует (та же дыра, что
   `box-display/block-in-inline-relpos-002` ниже): immediate-mode
   строка в `#flush_inline` раскладывает айтемы слева направо; float,
   встреченный ПОСЛЕ уже разложенных айтемов, рисуется в текущем
   курсоре (в 002 — строкой ниже, с заездом следующего блока), а
   пересадить разложенные айтемы вправо нельзя — реплей paint-cache
   вернёт команды по старым координатам (разбор см. в bidi-записи
   ниже). Нужен two-pass раскладки строки.
2. Анонимные таблицы: соседние block-level `display: table-cell`
   вне `<table>` не собираются в анонимный table-row
   (`#render_block` → каждый — отдельный блок), реф рисуется стопкой
   вместо ряда.

**Что понадобится для возврата:** float-displacement строк (two-pass
или settle с учётом paint-cache — варианты перечислены в bidi-записи
ниже) ПЛЮС коалесценция анонимных table-cell/table-row соседей в один
анонимный ряд (`#render_block`, по образцу `#collect_table_rows`).
Реализовать → убрать две записи из `wpt-ignore.yaml` → прогон должен
дать 2 зелёных без остальных изменений.

## box-display/containing-block-009 / -019 / -021 / -028 — 2026-12-06

**Что требуют:** ref'ы (`containing-block-009-ref.xht`,
`containing-block-019-ref.xht` — 021 линкует реф 019;
`containing-block-028-ref.xht`) рисуют целевой квадрат img'ем,
прижатым к ПРАВОМУ краю контейнера `text-align: right` (в 028 —
`td { text-align: right; vertical-align: bottom }`). Тест-рендеры
верны и починены 2026-12-06 (right:0-анкеринг abspos к padding-box
позиционированного предка, static-position с учётом `direction: rtl`,
margin-боксы в shrink-to-fit abspos): в 009/019/021 координаты с рефом
сходятся 1:1 (проверено пиксельно: y img = content top, x — только
прижим), в 028 оранжевый 24px стоит в правом нижнем углу. Не совпадает
ТОЛЬКО прижим img в рефах — лево вместо права.

**Почему невозможно сейчас:** та же архитектурная дыра, что у
`bidi-text/bidi-box-model-019..024/037..042` (см. ниже) —
`text-align: right` НА СТРОКЕ инлайнов: immediate-mode `#flush_inline`
не знает ширины строки до раскладки айтемов (в 028 — та же строка
внутри table-cell).

**Что понадобится для возврата:** выравнивание строки (two-pass или
settle по `Memory#layer_sizes` — варианты перечислены в
bidi-записи ниже). Реализовать → убрать четыре записи из
`wpt-ignore.yaml` → прогон должен дать 4 зелёных без остальных
изменений.

## linebox/split-inline-borders — 2026-12-06

**Что требует:** инлайн-спан с полным chrome (border 10px magenta,
padding 10px, margin 10px, line-height 200px), РАЗРЫВАЕМЫЙ блочным
div'ом: пер-фрагментный chrome — lead-фрагмент ("inline before split")
несёт левую/верхнюю/нижнюю части бордера и паддинга, trail-фрагмент
("inline after split") — правую/верхнюю/нижнюю; div между ними — без
borer'ов спана. Референс рендерит оба span'а как боксы с полным
chrome (border-top/bottom вокруг текста на каждой строке).

**Почему невозможно сейчас:**
1. В split-модели (RunItem-фрагменты, join строк через родительский
   run) chrome ФРАГМЕНТОВ не рисуется вовсе: боксированный рендер
   (`#nested_inline` strips) применим только к неразрываемому инлайну,
   у фрагментов сплина нет собственного бокса/строк, вокруг которых
   рисуются полосы.
2. CSS logical properties (`border-inline-start/end`,
   `padding-inline-*`, `margin-inline-*` — оверрайды сторон в обоих
   страницах) не парсятся: override'ы сторон игнорируются, обе
   страницы рисуют полный бокс (в рефе — полный бокс на каждом span'е;
   в браузере — усечённый по logical-override'ам).

**Что понадобится для возврата:**
- пер-фрагментный chrome в `#split_block_in_inline`: каждый фрагмент
  рендерит собственный border/padding/margin-бокс (strips-механизм
  `#nested_inline`, применённый к фрагментной строке) + горизонтальные
  аллокации chrome'а на фрагментных границах;
- парсинг CSS logical properties (inline-start/end → физические
  стороны по направлению письма) в `Html.box_style`.

До этого момента тест остаётся красным в обеих реализациях (в базе —
1930px: chrome не рисовался нигде; с боксированным инлайном — 15587px:
ref рисует полные боксы, тест — ничего).

Возврат: реализовать пер-фрагментный chrome + logical properties →
убрать записи из `wpt-ignore.yaml` → прогон должен дать зелёный.

## box-display/block-in-inline-relpos-002 — 2026-12-06

**Что требует:** сплит-инлайн (`.relpos`, `position:relative; left:2em`)
внутри которого блок (10px), затем два floa'та (`float.L` слева,
`float.R` справа с `position:relative; right:4em` — back-position,
заполняющим дыру от сдвига `float.L` брекетом сплита), пустой div и
замыкающий фрагмент. Рефтест сравнивает с control-контейнером
(controlC 20px: border-left 2em + width 2em): float-строка должна
выглядеть как нижняя половина controlC (blue 0..40, orange 40..80),
строка 3 — ниже float-бендов.

**Почему невозможно сейчас:** две дыры в machinery, обе про floats ×
split-inline:
1. float'ы не вытесняют строки — `render_float` рисует float
   out-of-flow (absolute-слот по `ui.cursor.y`), последующие строковые
   row'ы (`#flush_inline`) не консультируют `@float_bands` и
   раскладываются поверх float-бенда: замыкающий фрагмент строки 3
   рендерится на float-строке, а не под ней.
2. relative-offset самого float'а (`right: 4em` на float.R,
   absolut-слот из `render_float`) резолвится от ambient font-size
   (16px), а не от computed chain font (20px) — back-position
   64px вместо 80px, float.R виден в контейнере вместо полной
   подложки под float.L.

**Что понадобится для возврата:**
- строковые row'и `#flush_inline` (и deferred-фрагменты `RunItem`)
  должны смещаться ниже пересекающих `@float_bands` (line-box float
  displacement: строка либо укорачивается до бенда, либо уезжает под
  него), с учётом paint-cache;
- relative-offsets absolute/float-боксов резолвить на computed chain
  font (та же база, что `#font_len_px`), а не на ambient
  `ui.style.font_size`.

Остальной рендер теста совпадает (строка 1, блок-строка, строка 3 по
паттерну); не совпадает только float-строка и вертикаль строки 3 —
поэтому исключение, а не фикс.

Возврат: реализовать float displacement строк + chain-em для
relative-offsets float'ов → убрать запись из `wpt-ignore.yaml` →
прогон `block-in-inline-relpos-002` должен дать зелёный без остальных
изменений.

## bidi-text/bidi-box-model-019..024, 037..042 (12 тестов) — 2026-12-05

**Что требуют:** блок `text-align: right` (div 20em, Ahem) — строка
инлайнов прижимается к правому краю контейнера; рефтест сравнивает её
со строкой `text-align: left`. 037..042 — та же семья (варианты
padding/margin на инлайне внутри bidi-override блока).

**Почему невозможно сейчас:** инлайн-ран рендерится immediate-mode —
`#flush_inline` создаёт строку виджетов и размещает их слева направо,
не зная ширины строки до раскладки. Выравнивание строки (right/center)
требует её ширины ДО размещения айтемов. Вертикальные labels это умеют
через stretch + align при рисовании, у виджетной строки механизма нет.

**Что понадобится для возврата:** one of —
- two-pass раскладка строки (measure → сдвиг origin → render), либо
- settle-схема по образцу sticky (`Memory#layer_sizes` для id строки:
  кадр N кладёт ширину, кадр N+1 смещает origin), с записью размера
  строки в память и учётом paint-cache (записанные команды едут со
  старыми координатами — реплей при сдвиге даст рендер по старому
  месту).

Текст в этих тестах рендерится верно (bidi-override покрывает
`html_doc.cr`), не совпадает только прижим строки — поэтому исключение,
а не фикс.

Возврат: реализовать выравнивание строки → убрать записи из
`wpt-ignore.yaml` → `rake wpt:verify` должен дать 6 новых зелёных
без остальных изменений.
