# >M2< GC стационарного кадра

Аллокационное давление immediate-кадра в стационаре (кадр не меняется,
а мусор капает). Базовый замер (headless-бисект, DEV, 200 кадров после
прогрева; сценарий hello): полный кадр ≈ 30–32 KiB/frame при
полезных данных в сотни байт. Разрез: ~10 KiB — копия командного
массива с union-раздутием (sizeof(PaintCmd)=448, RectCmd=440);
~5–10 KiB — перешейпинг «живых» текстов (новая строка каждый кадр →
промах layout-кэша); ~9 KiB — пол виджетов (~1 KiB/виджет); floor
пустого кадра 2.4 KiB.

Апрельский пересбор (после фиксов ниже, DEV-окружение, A/B против
pristine в одной среде, `tmp/floor_probe.cr`): floor пустого кадра
1137 → 163 B/frame (begin 65 / end 98), панель без скролла 114 B,
window-сценарий 1.6 → 1.3 KiB, hello 6.0 → 5.4 KiB. Второй заход
(путь реплея виджетов, `tmp/widget_floor_probe.cr` +
`tmp/hello_live_probe.cr`): label 700 → 330 B, window-механика
515 → 18 B, CollapsingHeader (Ui тела) −640 B, hello-lite
5.5 → 3.3 KiB, живой HelloApp (routes+телеметрия) ~19 → 5.7 KiB.
Ключевой фикс — M2-T2 (буфер): несортированный кадр (окно поверх
панели — z-регрессия КАЖДЫЙ кадр) рождал Array(PaintCmd).build(n)
~13 KiB/кадр; теперь переиспользуемый @sorted_commands (контракт
волатильности прежний). Живые числа hello — через новый
Egui::LiveText (строка 4 Гц, между обновлениями те же кэш-хиты).
Закрытые источники (каждый — точечный фикс, не режим рендера):

- `Memory#begin_frame`/`TextSelection#begin_frame`: ротационные хеши
  `scroll_rects`/`cells` — новый Hash каждый кадр → swap + clear;
- `VisibleScreen.new` каждый begin_frame → пересоздание только при
  смене screen_rect/insets (объект иммутабелен);
- `Id.from("panel/#{id}")` — интерполяция на каждый рендер панели →
  кэш `@panel_ids` (Id детерминирован байтами строки);
- `Id.from("window/#{title}")` + `…/resize_grip` — две интерполяции
  на окно на кадр → кэш `@window_ids`;
- `Context#popup_open?` → мемо `@popup_id_cache` (Id.from на каждый
  вызов); Label: мемо "context_menu_#{id}" (не чистится в reset —
  гарант @cm_key_for);
- `Context#pool_for(Ui, ->{…})` — фабрика боксилась на каждый вызов →
  block-параметр + lookup-first; горячий пул Ui — ленивый
  `Context#ui_pool` (фабрика материализуется один раз);
- `ScrollArea#render`/`CollapsingHeader`: внутренний `Ui` через
  `#child_ui` — новый Ui каждый кадр (главный источник, ~700 Б) →
  `#pooled_child_ui` + release в ensure (тот же контракт, что у
  панельного пула);
- `Response` — класс → struct (value-семантика, как Rust-egui):
  интеракция не рождает объект на куче; реопены в menu.cr/
  context_menu.cr как struct;
- `Ui#paint_cache_add`: "#{class.name} (cached)" — интерполяция на
  каждый хит → мемо REPLAY_SPANS;
- `Painter#commands_in_layer_order`: несортированный путь — свежий
  `Array(PaintCmd).build(n)` (~13 KiB/кадр при окне-поверх-панели) →
  переиспользуемый `@sorted_commands` (>M2-T2, быстрый путь прежний);
- `flush_central_panel`: wrapper-блок с захватом → позиционная
  передача Proc (`&central[1]`);
- `Egui::LiveText` (новый, src/egui/live_text.cr): живые числа без
  мусора — блок хранится в объекте (замыкание один раз), строка
  перевычисляется раз в interval, repaint будится по расписанию.
  examples/hello.cr переведён на него (плюс убран request_repaint
  на каждый кадр).

Решение по архитектуре (разговор про «full retained mode»): НЕ
переходим — движок уже гибрид (retained страницы/paint-cache/layout-
кэш/пулы поверх immediate-рендера внутри страницы), утечки пола —
бытовые баги, не налог immediate mode; Rust-egui держит ~0 B/frame на
том же API за счёт арены и буферов. Курс: дострелить пол до нуля на
месте, retained растить из существующих страниц/exml/компонентов, не
переписывая виджеты.

Остаток пола 163 B (begin 65 / end 98) — разрез по M2-T5-методике.
Остаток пути виджетов: label ~330 B/кадр (квантование GC.stats
размазывает атрибуцию по interact/style/cache-механике — нужен
инструмент точнее, чем дельты total_bytes), page-механика routes
~1.7 KiB/кадр, burst'ы LiveText 4 Гц. Живое окно поверх пола: HUD
сам держит request_repaint (300fps полных кадров) и капает
стрингами/перешейпом живых чисел — см. M2-T4.

Это продолжение §3 FPS_OPTIMIZATION.md («нулевая аллокация в
стационарном кадре») на аллокационной оси: та же идея — retained
экономия под immediate API, метрика не мс/кадр, а B/frame.

Критерии закрытия: hello стационарно ≤ 5 KiB/frame; `bin/hello`
панель GC показывает < 1 collection/с; lucide_bench и html_gallery
не хуже своих baseline (p50) и по B/frame строго лучше; спеки зелёные.

# {todo|feature} >M2-T1< Аллокационный бенчмарк: harness B/frame

Generalize tmp/hello_alloc_probe.cr + tmp/hello_phase_probe.cr в
`bench/alloc_bench.cr` (headless, как lucide_bench): сценарии
(empty / window+heading / hello full / gallery-фрагмент), дельта
GC.stats.total_bytes по фазам begin/update/end_frame, отчёт B/frame.
С харнесом каждый дальнейший пункт A/B-ится как в FutureOptimizations.
Побочно: приписать gc_budget_line (STW-паузы bdwgc) в dev-HUD по
умолчанию — сейчас счётчик ставится, но строку бюджета не видно без
EGUI_BENCH.

# {doing|feature} >M2-T2< Painter: переиспользование командного буфера

- depends:
  - >M2-T1<

БУФЕР СДЕЛАН (переиспользуемый `@sorted_commands`, high-water +
truncate; контракт волатильности прежний, A/B: живой hello
−13 KiB/frame — окно-поверх-панели регрессит слои КАЖДЫЙ кадр).
Осталась вторая половина: разрубить вечно-несортированный случай —
deferred central panel флашится после верхних слоёв, окно (Middle)
рендерится раньше панелей (Background) → z-регрессия → sorted
fast-path (вернуть @commands как есть) не срабатывает. Починить
порядок флаша/слоёв, чтобы стационарный кадр шёл по fast-path —
тогда сортировка (и буфер) не нужны вовсе.
A/B: B/frame и `layers.unsorted` счётчик на hello, спеки
painter/cascade зелёные.

# {todo|feature} >M2-T3< PaintCmd: ужать union

- depends:
  - >M2-T1<

sizeof(PaintCmd)=448 — union раздут RectCmd=440 (painter.cr):
per-corner радиусы ×2 (corners, clip_corners), stroke_sides,
gradient, xform — все опциональные хвосты лежат инлайном и платятся
каждой командой каждого кадра. Хвостовые optional-поля — в упакованную
arc/heap-структуру (nil-часть — один указатель), либо split RectCmd на
базовый hot-тип + редкий styled-хвост. Цель: sizeof(PaintCmd) ≤ ~128.
Риск средний: касаются все бэкенды и reclip/rewrite-пути
(Painter#clip_apply, TransformFrame#stamp, border_overlay_layers).
Независимо от >M2-T2< (эффекты складываются: буфер × меньший элемент).
A/B: sizeof-проба (tmp/paintcmd_sizeof.cr) + lucide_bench B/frame.

# {todo|feature} >M2-T4< Живые числа: без промаха layout-кэша каждый кадр

- depends:
  - >M2-T1<

Замер (headless-изоляция): label с константой 6.9 KiB/frame, с
интерполяцией констант +0.4, с числом, меняющимся каждый кадр,
+4.6 KiB — новая строка = промах Fonts#layout (ключ — контент) →
перешейпинг + новая galley в кэш + вытеснение. Два рычага:
(а) механика для телеметрии — coarse-обновление (fps/alloc-лейблы
пересчитываются раз в N кадров или при изменении на видимую величину;
built-in хелпер, чтобы каждый пример не изобретал), заодно политика в
AGENTS.md «не интерполировать живые счётчики в label каждый кадр»;
(б) spike: layout-кэш, переиспользующий шейп текста, отличающегося
только цифрами (та же метрика/кегль, другая строка глифов той же
длины) — если выйдет дорого, закрыть пунктом (а).

# {todo|spike} >M2-T5< Пол виджетов: разрез ~1 KiB/виджет

- depends:
  - >M2-T1<

Окно+heading → +2.2 KiB/frame, +3 label → +1 KiB/label: id-хэши,
style resolve, hit-test, ключи галлеев — value-структуры и строки,
собираемые заново каждый кадр. Spike с харнесом >M2-T1<: разрез по
внутренним шагам одного Label/Button (как врезали спаны времени в
FPS_OPTIMIZATION, только по GC-дельтам), список топ-аллокаций.
Из разреза — отдельные задачи; кандидаты из известных планов: §6
компиляция каскада в кодогене, §8 push-дифф (FPS_OPTIMIZATION.md) —
не дублировать здесь, только сослаться.

## {todo} >M2-T6< Разрез Label

Топ-аллокации одного Label#paint по фазам (id, ключ, каскад, galley).
Выход — список с числами B/frame в этом файле.

## {todo} >M2-T7< Разрез Button

То же для Button (state/interact/style). Выход — туда же.

# {done|chore} >M2-T8< Floor пустого кадра: 2.4 KiB → 163 B

- depends:
  - >M2-T5<

Пустой кадр — механика routes/page/panels без единого виджета. Это
нижняя граница для каждого приложения. Замер при постановке: 2.4 KiB
(begin 0.97 + update 1.4 + end 0.1); после командного буфера и
панельных фиксов (см. врезку в шапке милстоуна) — 163 B/frame
(begin 65 / update 0 / end 98, `tmp/floor_probe.cr`, A/B против
pristine в одной среде сборки: 1137 → 163 B). Цель «< 1 KiB»
перевыполнена; остаток ~160 B добивать разрезом >M2-T5< (спеки
scroll/panel/pool/selection/layout зелёные, 164 примера).
