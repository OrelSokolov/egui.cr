# ECSS v2 — план миграции на стандартный синтаксис CSS3

Формат `.ecss` (файлы, inline `<style>` в exml, записи инспектора) переводится
с собственного «bare-identifier» синтаксиса на стандартное написание CSS-селекторов
и свойств. Документ — план работ: текущее состояние, целевая грамматика v2,
механика версионирования, фазы миграции и объём данных.

**Статус: фазы 1–3 реализованы** (плюс атрибутные селекторы `[attr=value]`
поверх фазы 1 — грамматика §2.1, мост `data-*` в exml, спеки). Фаза 1 —
`Egui::CssSelector`
(`src/egui/css_selector.cr`); фаза 2 — канонические CSS-свойства
(`Egui::Ecss::PROPERTY_ALIASES`, сериализаторы `Doc#to_s` / `dump` /
сниппет инспектора); фаза 3 — конвертер `tools/ecss_migrate.cr`, все
`.ecss`/`<style>`-файлы репо и dotted-селекторы тем мигрированы
(эквивалентность разбора проверена попарно с HEAD). Спеки:
`spec/ecss_spec.cr` / `spec/style_scope_spec.cr` / `core_spec` (dump).
Осталась фаза 4 (специфичность) — отдельный план.

Движущая причина: exml должен расширять обычный HTML/CSS, а не быть параллельным
языком (AGENTS.md). Сейчас CSS-код реальных проектов нельзя скопировать в `.ecss`
без ручной переработки селекторов, а WPT-совместимость упирается в нестандартную
грамматику.

## 1. Текущее состояние (v1)

Ключевые файлы: `src/egui/ecss.cr` (парсер/сериализатор `Doc`), `src/egui/stylesheet.cr`
(каскад, `split_selector` stylesheet.cr:1459), `src/egui/widgets/widget.cr`
(`class_paths`, `element_class` widget.cr:164), `src/egui/exml.cr`
(`<style>`-блоки → `Ecss::Doc.parse`, exml.cr:1613; `class=` → `box_class` exml.cr:617).

Что уже совместимо с CSS:

- псевдоклассы `:hover/:active/…`, псевдоэлемент `::after`;
- атрибутные селекторы `[attr=value]` (только равенство, `data-*`-мост);
- `@media`-запросы и `@keyframes`; запросы — полная CSS-грамматика:
  типы `screen`/`print`/`all` (голый `@media screen { }` валиден и
  всегда включён — как в браузере; `print` парсится, но не
  матчится — печатного пайплайна нет), `not`/`only`, запятые-OR,
  range-синтаксис MQ4 (`(width >= 600px)`, `(600px < width <= 900px)`,
  `(width = 600px)`), `aspect-ratio`, `pointer`/`hover` и
  `any-pointer`/`any-hover` (алиасы на одном coarse-флаге движка);
  не поддержаны: `resolution`, `prefers-*`, `em` в условиях
  (только `px`/голое число), вложенные `@media`;
- hex-цвета `#rgb/#rrggbb/#rrggbbaa`, named colors (полный список Color L4);
- `border-radius` алиас `rounding`, `linear-/radial-gradient(…)`;
- `transition: background spring(…)` и `transition: transform 250ms` shorthand;
- ведущая точка селектора принимается и молча срезается (stylesheet.cr:1467).

Что не по стандарту (ядро проблемы):

1. **Bare-identifier классы**: `nowplaying { }`, `album-card { }` — класс от типа
   элемента не отличим, точки нет.
2. **Внутренняя точка = scope-разделитель**: `card.label` значит «label внутри
   card» (= CSS `card .label`). В CSS `.card.label` — элемент с ОБЕИМИ классами.
   Грамматика конфликтует со стандартом принципиально: один и тот же символ
   означает разное.
3. **Мульти-класс не работает**: `class="a b"` ложится в `element_class` одной
   строкой (widget.cr:164), списка классов нет, `.a.b` не сматчится.
4. **`#id` — только element-override инспектора** (ecss.cr:455), не каскадный
   селектор с приоритетом.
5. **Свойства**: `padding.top: 4` вместо `padding-top: 4`; `transition.background: 150`
   вместо `transition: background 150ms`; `rounding`/`stroke_width` вместо
   `border-radius`/`border-width`.
6. **Специфичность**: порядок правил фиксирован конструкцией каскада
   (base → scoped path → element_class, последний побеждает), а не
   CSS-приоритетом (id > class > type, потом порядок следования).

## 2. Целевая грамматика v2

### 2.1. Селекторы

```
selector    := complex (',' complex)*            // группа через запятую (фаза 1.2)
complex     := compound (combinator compound)*   // цепочка из компаундов
combinator  := ' ' | '>'                         // descendant, child
compound     := ['*'] ('.' class)+ ['#' id]? (':' state | '::' pseudo | '[' attr ']')*
              | '*'                               // универсальный
class       := идентификатор — один класс из class="…"-списка
id          := имя явного id виджета (exml `id=`)
state       := hover | active | selected | checked | focus | …
pseudo      := after | before
attr        := name '=' value                    // только равенство; value —
                                               // bare или в кавычках, но всегда
                                               // identifier-подобный (буквы/
                                               // цифры/-/_): суффикс сегмента
                                               // пути обязан жить без '.' и ' '
```

Bare-идентификатор (type-селектор CSS) в v2-грамматике ЗАПРЕЩЁН — это
написание v1: v2-файлы (директива `@ecss v2;`/новее или дефолт «без
директивы = текущая версия») парсят его с warning'ом и пропускают
правило; файлы с явным `@ecss v1;` принимают bare как раньше. Внутри
движок тегов не различает — `.foo` компилируется в тот же путь, что
v1-bare `foo`, так что перевод файлов чисто написанием.

Соответствие внутренней модели (компиляция селектора при парсинге,
runtime-каскад не меняется):

| CSS v2                     | Внутреннее представление (v1-модель)                |
| -------------------------- | ---------------------------------------------------- |
| `.class`                   | элементный класс / style_class (один namespace путей)|
| `.a.b`                     | элемент, у которого в списке есть и `a`, и `b`       |
| `#id`                      | element-override entry (`Id.from(name)`)             |
| `.card .label`             | scoped path `card.label` (существующие семантики)    |
| `.card > .label`           | immediate scope (ближайший предок)                   |
| `.button:hover`            | класс + state-оверлей (как сейчас)                   |
| `.switch::after`           | класс + синтетический box `::after` (как сейчас)     |
| `.track[data-state=on]`    | суффикс сегмента: путь `track[data-state=on]`        |
| `[data-mode=dark]`         | attr-only компаунд: путь `[data-mode=dark]`          |

Атрибутные селекторы — канал стейл-зависимого вида без логики в коде:
exml `data-*`-атрибуты (HTML-конвенция неймспейса для стайлинг-хуков)
интерполируются покадрово (`data-state="{mode}"`), мост
`Renderer#class_with_attrs` кладёт `[name=value]`-токены в тот же
классовый словарь (element_class виджета / style_class бокса), а
`CssSelector.attr_forms` (единственное расширение для обеих сторон)
эмитит attr-суффиксные пути ПОСЛЕ плоских: правило `.track` продолжает
матчиться, `.track[data-state=playing]` добавляется сверху. Ограничения
значений — identifier-подобные; bare `[attr]` (существование) и
операторные формы (`~=`, `^=`…) — warning + пропуск правила; не-`data-`
имена — warning (мост кормит только `data-*`); attrs на предке —
warning, игнорируются (правило применяется как classless). Кэши цепочек
(CLASS_PATHS_CACHE / STYLE_CHAIN_CACHE) ключуются строкой с attr-токенами
— интерполированные значения меняют ключ; после CAP (8192) attr-цепочки
считаются без кэширования, чтобы безграничный слот не раздувал интерн.

Правила миграции написания v1 → v2:

- bare `foo` → `.foo` (класс; ЛЮБОЙ сегмент цепочки — `card .label`
  → `.card .label`);
- `card.label` → `.card .label` (пробел — descendant, точки у всех
  сегментов);
- `#save:active` — написание то же, семантика расширяется до каскадного селектора.

### 2.2. Свойства

Канонические написания v2 — kebab-case и CSS-shorthand:

| v1                    | v2 (канонич.)                  | Прим.                            |
| --------------------- | ------------------------------ | -------------------------------- |
| `padding.top: 4`      | `padding-top: 4`               | и `.right/.bottom/.left`         |
| `margin.top: 4`       | `margin-top: 4`                | и `.right/.bottom/.left`         |
| `stroke_width`        | `border-width`                 | стороны: `border-top-width` …    |
| `stroke.top`          | `border-top-color`             | и `.right/.bottom/.left`         |
| `rounding`            | `border-radius`                | алиас уже есть (ecss.cr:499)     |
| `font_size`           | `font-size`                    | + `weight/family/style`          |
| `text_color`          | `color`                        | CSS-имя цвета текста             |
| `letter_spacing`      | `letter-spacing`               | + `word-spacing`, `line-height`  |
| `min_height`          | `min-height`                   | и `min_width`/`max_height`/`max_width`, `aspect_ratio` → `aspect-ratio` (sizable-ключи) |
| `text_align`          | `text-align`                   | + `text-transform/-overflow`     |
| `transition.bg: 150`  | `transition: background 150ms` | shorthand уже есть (ecss.cr:838) |
| `transition.x: spring(…)` | `transition: x spring(…)`   | shorthand уже есть (ecss.cr:506) |
| `shadow.color/blur/…` | `box-shadow: inset? x y blur? spread? color` | shorthand-сахар, ecss.cr (each_decl) |
| `stroke_width` + `stroke` | `border: 1 solid #E8EAF0` | shorthand-сахар (и постраничные `border-top: …`), разворот при парсинге |

`box-shadow` — сахар поверх плоских `shadow.*`-ключей: разворачивается в
`shadow.color/.x/.y/.blur/.spread/.inset` при парсинге, сериализация
остаётся по-ключевой (`shadow.*` — движковые ключи без 1:1 CSS-аналога).
Цвет обязателен и живёт в ecss-грамматике (hex/keyword, БЕЗ `rgb()/rgba()`
— функций-цветов в ecss нет); `none` сбрасывает семейство прозрачным
цветом; несколько теней через запятую — warning, берётся первая (движок
рендерит одну тень). Как любой CSS-shorthand, перезаписывает всё
семейство целиком.

`border` — сахар поверх движковых `stroke_width`/`stroke` (универсальный
и постраничный, порядок токенов свободный, как в CSS): длина →
`stroke_width` (`border-top: 2 …` → `stroke_width.top`), цвет → `stroke`.
Движок в ecss-пути рисует только solid: `solid` — no-op, `dashed`/`dotted`
и прочие style-ключевые слова деградируют до solid с warning'ом, в
каскаде нет ключа стиля штриха; `none`/`hidden` — ширина 0 (ecss-форма
`border-style: none`, гейт сильнее указанной длины, как в CSS
`border: 1px none`). `thin`/`medium`/`thick` → 1/3/5 px. В отличие от
`box-shadow` семейство НЕ сбрасывается: незаписанные слоты остаются
каскадными (у движковых ключей нет currentColor — семантика не 1:1).
Невалидный токен (мусор, повтор слота, отрицательная ширина) роняет
всё объявление, как в CSS; сериализация остаётся по-ключевой
(`border-width`/`border-color`).

Старые написания остаются ПРИНЯТЫМИ парсером (lenient-контракт «полунабранная
строка не роняет приложение», ecss.cr:54), но `Doc#to_s` пишет только канонические.
Нестандартные движковые ключи без CSS-аналога (`selection_fill`, `fill` для
`<checkbox>` и т.п.) остаются как есть — это расширение поверх CSS, как и
`spring(…)`-значение.

### 2.3. Специфичность

В v2 фиксируется написание, НЕ порядок каскада. Слой с настоящей CSS-специфичностью
(id > class > type; при равенстве — порядок следования) — отдельная фаза 4:
это переделка `resolve_chain`/`resolve_scoped` (stylesheet.cr:1078+), сейчас
упорядоченных по построению. Отрезается от фаз 1–3.

## 3. Версионирование

Механизм уже был: `@ecss vN;`-директива первой строкой (ecss.cr, `ECSS_VERSION`),
файлы без директивы = v1. Реализовано в фазе 1:

- `ECSS_VERSION = 2` — `Doc#to_s` пишет `@ecss v2;` и CSS-форму селекторов
  (каждый сегмент пути — `.seg`, сегменты через descendant-комбинатор;
  round-trip стабилен — парсинг результата компилируется в тот же путь);
- **v2-грамматика строго точечная**: bare type-селектор — warning +
  пропуск правила (lenient-контракт); v1-написания остаются принятими
  ТОЛЬКО у файлов с явным `@ecss v1;` — файлы без директивы парсятся
  как текущая версия (v2), поэтому старые v1-файлы при апгрейде
  требуют конвертации (`tools/ecss_migrate.cr`) или директивы;
- внутренние пути совпадают (`.foo` ≡ v1-bare `foo`, `card .label` ≡
  `card.label`, `sidebar.tab:selected` → {"sidebar.tab", "selected"}),
  так что темы/инспектор (не файловый ввод) продолжают работать с
  любым написанием — `StyleSheet#rule` не версионируется;
- warning'и парсера: непарсибельный селектор / несколько псевдоклассов /
  состояние на предке / `#id` с классами / `:not(…)` — STDERR, правило
  (или его часть) пропускается, приложения не падают (lenient-контракт);
- рантайм-диагностика стилей (warn-once в STDERR, рендер не меняется):
  ключ правила, который не читает НИКТО — ни движок
  (`Widget::ENGINE_STYLE_KEYS`: box-chrome/box-model/sizing/текст),
  ни `#style_properties` данного виджета — это опечатка или чужое
  свойство, декларация молча игнорируется и теперь об этом говорит
  (`rule 'x' sets 'k' but widget 'W' has no such style property`);
  типовые читатели `StyleVars` (`#color?`/`#f64?`/`#str?`/`#bool?`/
  `#gradient?`/`#rounding_px`) при значении не того типа тоже
  предупреждают до подстановки дефолта. Каждый ключ печатается один
  раз за жизнь процесса; горячая перезагрузка ecss строит свежие
  bag'и и предупреждение вспыхивает снова — до исправления;
- файл новее `ECSS_VERSION` — прежнее поведение: громкий warning,
  lenient-пропуск.

## 4. Фазы

### Фаза 1 — грамматика селекторов (ядро) — РЕАЛИЗОВАНА

1. **Парсер селекторов** — `Egui::CssSelector` (`src/egui/css_selector.cr`):
   compound'ы `{tag, classes[], id, states[], pseudo}`, combinators, `,`-группы.
   Один на всех: `Ecss::Doc.parse` (parse_rule), `StyleSheet#rule/#unset/
   #cancel_rule` (через приватный `#unset_targets`). `split_selector` остаётся
   для разбиения УЖЕ скомпилированного внутреннего пути (инспектор, Session).
2. **Мульти-класс** — `class="a b"` сплитится: `Widget#class_paths`
   эмитит каждый класс, отсортированную комбинацию (`a.b`), формы
   `base.e` / `base.combo`, и scoped-формы (`{scope}.e`,
   `{scope}.base.e`); `element_class` остался строкой — сплит в
   `class_paths` (все call-sites не тронуты). Сортировка канонична на
   ОБОИХ сторонах: правило `.b.a` компилируется в `a.b` и матчится.
   `Ui#style_chain_paths` и `Ui#push_style_scope` (мульти-класс бокс)
   канонизируют так же; exml key-memo — ключ по каноничной комбинации.
3. **`#id`** — элемент-оверлей как раньше (exml `<style>` применяет их,
   `ensure_doc_styles`); в сложном селекторе берётся последний `#id`,
   классы/тег при нём — warning. `StyleSheet#rule("#id")` — warning
   (элемент-оверлеи живут в ecss-сессии / `Context#set_id_style`).
4. **`>`-combinator** — компилируется в тот же путь, что descendant
   (внутренняя форма не различает глубину — ограничение фазы 1, см. §7).
5. **`Doc#to_s`** — CSS-форма (`.foo`, `card .label`, `#save:active`),
   инспектор сохраняет v2-файлы.
6. **Группы, `*`** — `,`-группа применяет тело к каждому селектору;
   `*` — универсальный путь (как в `style_chain_paths`).
7. **`[attr=value]`** — суффикс сегмента пути, attrs сортированы по
   имени; attr-only компаунд — путь `[a=v]`; `CssSelector.attr_forms`
   — одно расширение для обеих сторон (виджет/бокс), exml кормит
   `data-*` через `class_with_attrs` (см. §2.1).

Ограничения фазы 1 (осознанные, снять может только фаза 4):
- `card > .label` ≡ `card .label` (child/descendant неразличимы);
- `card.label` (компаунд: тег+класс ОДНОГО элемента) и `card .label`
  (descendant) компилируются в один путь `card.label` — внутренняя
  форма не различает эти семантики;
- состояние на предке (`.tile:hover .name`) — warning: пишется как
  собственное правило предка (containment-hover уже так работает);
- несколько псевдоклассов на компаунде — warning, берётся последний;
- специфичность аппроксимирована порядком путей в цепочке (число
  сегментов), не CSS-приоритетом.

Атрибутные селекторы (§2.1) — в тех же рамках:
- `[attr]` на предке и scoped-спеллинги c attr на стороне элемента
  (`{scope}.[a=v]`) не эмитятся: `.card [data-x=1]` не сматчится —
  пишется как собственное правило элемента;
- attr-суффиксные пути стоят ПОСЛЕ всех плоских форм цепочки (per-key
  later-wins): приближение, точная специфичность — фаза 4.

### Фаза 2 — свойства — РЕАЛИЗОВАНА

1. **Алиасы** — `Egui::Ecss::PROPERTY_ALIASES` (ecss.cr, CSS-имя →
   движковый ключ) в `each_decl`: `padding-*`, `margin-*`,
   `border-radius`, `border-width` (+стороны), `border-color`
   (+стороны) и вся текстовая семья — `font-size/-weight/-family/
   -style`, `color` (движковый `text_color`), `letter-spacing`,
   `word-spacing`, `line-height`, `text-align/-transform/-overflow`.
   Движковые написания (`padding.top`, `font_size`) остаются
   принятыми. `cursor`, `background`, `width`, `height` совпадают
   написанием — алиас не нужен.
2. **Сериализация** — только канонические написания: `Doc#to_s`
   (`Ecss.css_key` + transition-shorthand `transition: background
   150ms` с ms-суффиксом у чисел), `StyleSheet#dump` (dump_vars),
   сниппет инспектора (`export_class_snippet` — селекторы в v2-форме
   через `CssSelector.path_to_css`).
3. Ключи без ПРЯМОГО аналога — `icon_color`, `icon_size`,
   `selection_fill`, `tab_spacing`, `shadow.*`, `subtitle_font_size`
   — расширения движка поверх CSS, остаются как есть. Составные CSS
   shorthand'ы: `box-shadow` и `border:` (универсальный и постраничный)
   реализованы парсингом (сахар → плоские ключи `shadow.*` /
   `stroke_width`+`stroke`, см. §2.2).

### Фаза 3 — миграция данных — РЕАЛИЗОВАНА

v1-написания продолжают парситься без конвертации (§3), так что
миграция файлов — косметика (каноническая v2-форма), не ломающий
переход.

- **Конвертер** `tools/ecss_migrate.cr` — текстовый (комментарии и
  формат сохраняет): селекторы `card.label` → `card .label` (первый
  сегмент как написан, scoped-сегменты — с точкой), свойства через
  `KEY_TO_CSS`, `transition.<key>: N` → `transition: <key> Nms`,
  `@ecss v1;` → `@ecss v2;`. Каждый переписанный селектор
  валидируется `CssSelector.compile`. `--write` — на месте.
- **7 `.ecss`-файлов** репо (`assets/*.ecss` ×6 + music) —
  сконвертированы; эквивалентность разбора проверена попарно
  (HEAD-оригинал vs конвертированный: внутренние пути/ключи
  идентичны).
- **inline `<style>`** в `assets/gallery_widgets.exml`,
  `unlock_slider.exml`, `style_tag_demo.exml` — те же
  преобразования сплайсом (без директивы версии — блок-фрагмент).
- **Темы** — dotted-селекторы `rule("sidebar.tab:…")` → v2-написание
  (`"sidebar .tab:…"`) в `default_theme.cr` и `macos_theme.cr`
  (gnome/kde/winxp — bare, менять нечего); внутренние пути после
  компиляции идентичны (проверено).
- **vue2velour** — без изменений: `<style>` Vue копируется в `.ecss`
  дословно, реальный CSS теперь парсится нативно.
- `bin/style_*.ecss` — таких файлов нет, удалять нечего.
- Спеки — новые v2-кейсы в `ecss_spec` (свойства, transition,
  round-trip), `core_spec` (dump-ключи канонические),
  `inspector_panel_spec` (сниппет `.button`); старые v1-фикстуры в
  прочих спеках НЕ переводились — они остаются живым покрытием
  v1-совместимости.

Oracle-порты (`oracle/raven_music/style.css` → `music.ecss`)
принимаются почти как есть — перепроверить при следующем заходе.

### Фаза 4 — CSS-специфичность (отдельный план)

Переделка `resolve_chain`/`resolve_scoped` на вычисление специфичности
правила + порядок следования при равенстве. Требует: числа специфичности
на StyleClass/правиле, сортировку слияния вместо «позже в цепочке побеждает».
Спеки — каскадными кейсами из WPT (css-cascade). Выносится в отдельный
`plans/*.tasks.md`, НЕ в этом файле.

## 5. Проверка (фаза 1 — пройдена)

- юнит: `spec/ecss_spec.cr` — парсинг каждого вида селектора §2.1, round-trip
  `parse → to_s` стабилен (canonical form), v1-совместимость, warning'и;
- поведение: `spec/style_scope_spec.cr` (scoped-семантики не сломаны,
  мульти-класс на виджетах), `spec/exml_*_spec.cr` (inline `<style>`),
  каскад (`cascade_order_spec`) — всё зелёное; инспектор — глазами
  (AGENTS.md: GUI-изменения проверяет пользователь);
- WPT: после фазы 1 снять часть селекторных исключений из `wpt-ignore.yaml`,
  красные чинить по движку, невозможные — `wpt_not_possible.md`.

## 6. Развилки (решены реализацией)

1. **Bare-identifier в v2** — ЗАПРЕЩЁН (strict_classes в
   `CssSelector.compile`, включается из `Ecss::Doc.parse` для v2+);
   v1-bare остаётся у файлов с `@ecss v1;` и у внутренних вызовов
   (`StyleSheet#rule`, темы). Внутренне тег и класс — один namespace
   путей, перевод файлов — чисто написание.
2. **`,`-группы** — в фазе 1 (тело правила применяется к каждому члену).
3. **`>`-combinator** — парсится, компилируется как descendant
   (ограничение фазы 1, §4).
