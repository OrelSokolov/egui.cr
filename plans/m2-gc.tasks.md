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

# {done|feature} >M2-T9< STW-паузы chat100k (Android): разбор состава

Разбор «GC занимает 20 мс на телефоне, хвост кадра 26 мс» (эмулятор
arm64 — GC включён, воспроизводит телефонные цифры: mark 6–13 мс,
хвост 13–16 мс, стартовая сборка seed — 124 мс). Инструменты: HUD
gc-строка + wrap-свойство `wrap.dev.egui.chat100k "GC_PRINT_STATS=1"`
в logcat (egui_cr_io), N= через тот же env.

Состав паузы (GC_PRINT_STATS, полный режим):
- mark = ~90% паузы; finalize+sweep ≈ 0.5 мс — пауза это MARK, не sweep.
- Стоимость mark ∝ ЖИВОМУ набору: chat100k держит 41 МБ live СРАЗУ ПОСЛЕ
  старта (модель 100k: Entry+String ≈ 25–30 МБ + шрифты/глифы ~10 МБ
  atomic), при скролле ~45 МБ. На телефонных ядрах это 15–20 мс даже с
  параллельным mark (mk N работает: bdwgc markers = nproc).
- В ЧАСТОТЕ виноват скролл-churn: 20–30 МБ/с аллокаций (layout-промахи
  новых строк 2/кадр + paintcache 12/кадр + обёртки строк модели + сами
  HUD-кадры) → сборка каждые ~0.6 с → спайк в хвосте.
- Стационарный кадр — действительно zero-alloc: markdown в простое не
  собирается ВООБЩЕ (замер: нет ни одной GC после загрузки).
- Статика бинаря и data-сегменты .so — мизер (≤2 МБ), НЕ причина.

Инкрементальный bdwgc (штатное лечение пауз) — ЗАМЕРЕН, РЕГРЕССИЯ на
этом workload: с time limit bdwgc отключает parallel mark (докраски
однопоточные, паузы до 32 мс), mprotect-VDB — fault-шторм на пишущих
кадрах (frame p50 1.0 → 11.3 мс; STW 20 → 120 мс/с). Дефолт оставлен
full, ручка EGUI_GC_MODE=incremental для A/B будущих bdwgc (связка
incremental+parallel в 8.2.2 не работает). Метрика HUD поправлена:
колбэк считает честные окна STOP_WORLD→START_WORLD вне полных сборок
(раньше инкрементальные докраски были бы невидимы).

Вывод: «2 мс на сборку» недостижим GC-тюнингом bdwgc 8.2.2 при живом
наборе в десятки МБ — только сокращением live (см. >M2-T10<).

# {done|feature} >M2-T10< NoHeap: живой набор чата вне графа GC

- depends:
  - >M2-T9<

Сделано по согласованному интерфейсу (нейминг в сторону Java/Go
«off-heap»):

    class ChatMessage
      include Egui::NoHeap          # примитивы байтами, String — текст-регион
      property role : Role          # enum
      property text : String
    end

    log = Egui::NoHeapStore(ChatMessage).new
    log << ChatMessage.new(:user, "…")   # упаковать объект целиком
    msg = log[99999]                     # распаковать в готовый объект

- `Egui::NoHeap` (src/egui/noheap.cr): macro included + verbatim
  (паттерн stdlib-сериализаторов — ivar-поля на момент хука ещё не
  объявлены) генерит `__noheap_record_bytes/__noheap_store/
  __noheap_load/__noheap_unpack`. Поддержка: Bool/Int*/Float*/enum
  (Int32)/String; ссылки/Symbol/nilable/union — ошибка компиляции
  (скрытая в блобе ссылка = собранная цель = битый указатель).
  Только class: struct без ссылков уже плоский.
- `Egui::NoHeapStore(T)`: буфер записей фикс. длины + текст-регион
  ([len:4][байты]), оба через `Pointer(UInt8).malloc` (компилятор
  кладёт атомиком — не сканируются), рост удвоением, `include
  Enumerable(T)`. Жизненный цикл «всё или ничего»: clear/умирает
  целиком. Спека: spec/noheap_spec.cr (5 green).
- chat-модель (examples/apps/chat100k/src/chat_components/chat_app.cr (бывш.
  tmp/chat100k): Entry → ChatMessage; @log : NoHeapStore(ChatMessage);
  rows — параллельный Array(Int32) + Фенвик; per-entry кэш
  обёрнутого текста убран (раскладку держит Fonts#layout по контенту).
  Публичный API приложения не изменился; bench/chat_bench.cr зелёный.
- Попутно починен paintcache (src/egui/paint_cache.cr): stale-эвикция
  была заперта воротом size >= BUDGET/2 — ниже него прокрученные
  экраны пинили память. Ворота сняты, но unlocked-sweep вскрыл второй
  баг: сторы исторически передавали Entry(..., last_gen: 0) — sweep
  выметал свежую запись на ПЕРВОМ же тике (записи жили один кадр,
  каждый видимый виджет ре-рендерился каждый кадр; лестница
  bench/alloc_bench ALLOC_FLY 0/5/40: 21/82/90 KiB/кадр — против
  21/30/64 у правильного кэша). Фикс: #store штампует last_gen = @gen
  (единая точка сторы), sweep работает при любом размере. Диагностика
  промахов — ENV PC_DEBUG=skip:count (печатает компоненты ключа;
  ею баг и найден).

Замеры (эмулятор arm64, GC_PRINT_STATS, сидинг 100k + 8 флингов;
«до» — модель на объектах):

| метрика                     | до          | после       |
|-----------------------------|-------------|-------------|
| In-use pointers (старт)     | 14.5 МБ     | 4.3 МБ      |
| In-use pointers (скролл)    | 22.7 МБ     | 5.0 МБ      |
| World-stopped mark (скролл) | 6–13 мс     | 2.8–3.7 мс  |
| heap                        | 75–77 МБ    | 44 МБ       |

Сборок/с на эмуляторе стало больше (3.2 против 1.7: хип меньше —
порог раньше; HUD эмулятора гоняет 300-400 полных кадров/с), но
каждая вдвое-втрое дешевле; на телефоне при 60 fps churn в ~6 раз
ниже. Плата paintcache-фикса: хит-рейт при быстром флинге 28.6% →
5.9% (перезапуск отрендеренного), p50 кадра не пострадал (2.47 мс —
в шумовой полосе прежних прогонов 2.7–3.7 мс).

Шрифты (второй пункт постановки) — НЕ переносились: замер показал,
что TTF-байты и так лежат атомарно (String → malloc_atomic,
«In-use other» ≈ 25 МБ — GC их не сканирует), паузу они не движут.

Инструментарий (остаётся в движке/бенче):
- HUD-строка «alloc N KB/frame · M MB/s» (FrameBench, окно 60 кадров,
  дельта GC.stats.total_bytes) — живой поток мусора на устройстве;
  им и поймали 300 КБ/кадр на телефоне.
- bench/alloc_bench.cr: сценарий «chat-fling» (ScrollChatApp, ENV
  ALLOC_FLY px/кадр) — лестница 0/5/40/600 → 21/30/64/217 KiB/кадр:
  стационар ~21, реальный флинг ~64, экстремальный ~217. Хвост >21 —
  контент-зависимые промахи (новые записи), не позиционные: ключ
  {key,id,focus,fs,ppp,clip} стабилен, translated-replay работает.

HUD сам по себе больше не мусорит (пользовательское наблюдение «hello
без HUD чист, с F10 — активный мусор», поймано alloc-строкой):
- pct(): было a.sort — копия 240-элементного кольца ДВАЖДЫ на строку
  (×7 строк ≈ 27 КБ/кадр) → переиспользуемый буфер;
- peak(): a.map → ручной максимум;
- cache_rows(): пересобирался каждый кадр → мемо до флипа окна;
- строки таблицы/кэшей: пересборка раз в TABLE_HZ=6 кадров (~10 Гц)
  — между пересборками контент тех же строк, layout/measure хитятся
  (M2-T4 «HUD капает стрингами» закрыт в части HUD).
Харнесс-проверка: alloc_bench сценарий «hud» (спаны+show+frame_done,
как в прод-петле) — 2.1 KiB/frame. NB: декстопный замер hello+HUD
«234 КБ/кадр» через --screenshot — артефакт: PNG-энкод скриншота
(~8 МБ) попадает в последние 60 кадров окна; окно на живом приложении
без скриншота чистое.

Спеки: noheap/paint_cache/capybara/html/flex/tableview/widget_pool —
зелёные. spec/markdown_spec.cr:455 («on_link») падает и ДО изменения
(проверено возвратом ворота) — предсуществующее, вне рамок.

Дальше (не в этой задаче): телефонная верификация HUD gc-строки
глазами; рантайм-стора («Runtime rows») поверх NoHeapStore.

# {done|chore} >M2-T11< Этап закрыт: alloc-инструментарий + срезы churn

Результат этапа (телефон POCO, телефонные цифры до/после):
- live-набор: NoHeap-модель + paintcache last_gen-фикс — In-use
  pointers 22.7 → 5 МБ, mark 6-13 → 2.8-3.7 мс (эмулятор);
- GC-частота: divisor 1 на Android — 3.6 → 1.2 сборки/с;
- HUD: zero-alloc (pct/peak/cache_rows/строки TABLE_HZ=6) — харнесс
  2.1 KiB/frame; десктопные «234 КБ» сняты как артефакт PNG-энкода
  --screenshot.
- ОСТАЁТСЯ ОТКРЫТЫМ: на телефоне alloc-строка в статике >400 КБ/кадр
  и после HUD-фиксов — источник НЕ в HUD (харнесс это исключает) и
  НЕ в головном рендер-пути headless-харнесса. Локализация
  переносится на уровень компилятора (инструментирование аллокаций в
  дебаг-сборке Crystal — отдельная работа пользователя).

Инструменты, оставшиеся в репо: HUD-строка «alloc KB/frame · MB/s»
(FrameBench), bench/alloc_bench.cr сценарии «chat-fling» (ALLOC_FLY)
и «hud», ENV PC_DEBUG=skip:count (компоненты ключа paintcache на
промахах), EGUI_GC_MODE/EGUI_GC_DIVISOR — ручки для A/B.

# {done|feature} >M2-T12< Пол пустого кадра: 163 B → 0 (zero-alloc frame)

- depends:
  - >M2-T8<

Доведение пола до честного нуля (allocations_tracer: детерминированный
`--screenshot`-прогон + headless-харнесс + 12c live-прогоны; счётчик
кадров — EGUI_PRESENT_LOG). Все источники стационарного кадра закрыты
точечными фиксами, режим рендера не менялся:

- `Driver::Sokol.set_stack_scales`/`all_stacks`: конкатенация
  `[slots].concat(named.values).concat(materialized.values.compact)`
  собирала ~8 массивов мусора каждый кадр → кэш `@@all_stacks_cache`
  с инвалидацией в каждой точке мутации реестра (select_fonts, init,
  register_font, materialize/re-pick, evict);
- `evict_stale_stacks` (звался из paint_frame КАЖДЫЙ кадр):
  `values.compact.uniq` → fast-path `@@materialized.size <=
  MAX_LIVE_STACKS`;
- `Memory#navigate_focus`: `[] of Id` каждый кадр → блочно-фри скан
  (has_focusable), массив строится только когда навигация реально
  нужна (TV-режим / Tab / стрелки);
- `Redirects#tick`: `[] of String` на каждый кадр → константа EMPTY;
- `Layout.top_down/bottom_up/left_to_right`: 8-байтовый объект на
  каждый вызов (panel flush + child regions) → мемоизированные
  синглтоны (Layout иммутабелен);
- `Context#ui_pool`: литерал блока у `pool_for(&factory : -> T)`
  боксится в ПРОЛОГЕ метода — `@ui_pool ||= …` платил 8 Б на каждый
  вызов (3×/кадр) → билдер вынесен в отдельный `ui_pool_build`;
- `Inspector#after_update`: render_pick_menu/dock_menu/export_modal
  держали блоки для ctx.popup/modal (Proc-аргументы → боксы в
  прологах, ранний return не спасал) → гейты на входе;
- `Painter#commands_in_layer_order`: блоки с захватом self боксились
  в прологе даже на sorted fast-path → безблочный скан, замыкательные
  fallback'ы (sparse/dense) вынесены в private-методы;
- A-loop doorbell: блокирующий read с read_timeout поднимал
  IO::TimeoutError (исключение + бэктрейс) на каждый занятый кадр →
  `egui_cr_poll_fd` в sokol-шиме (poll + read-when-ready, POSIX;
  win32-ветка его не зовёт).

Общий паттерн (важно для будущих правок): в debug-сборке Crystal
создаёт closure-env в ПРОЛОГЕ метода — для блоков, передаваемых как
Proc-параметры (`&block : -> T`) и замыканий с захватом self;
ранний `return` внутри метода аллокацию НЕ предотвращает. Вынос
замыкательного кода в отдельный метод/константу — единственный
надёжный способ.

HUD (EGUI_BENCH, опциональная инструментация) — покадровый churn
тоже убран: closure `right` → метод `hud_right`, заголовок caches —
константа, ячейки таблицы — FmtLine-сетка 7×4, fps/cmds/gc/caches —
snprintf в переиспользуемые буферы (FmtLine дополнен len/empty?).
Остаток ~1.2-1.4 KiB/кадр СРЕДНЕЕ — тик самообновления TABLE_HZ=6
(~10 Гц): решейп меняющихся чисел (ShapeRun + TT-хинтинг) — это
M2-T4(b) (layout-кэш, переиспользующий шейп при отличии только
цифрами), отложен сознательно.

Замеры (после): харнесс alloc_bench — empty 0.0 KiB/frame (было
1.0), window 0.0 (было 1.6); трейсер: стационарные кадры
`--screenshot`-прогона — ноль аллокаций frame-loop; live 12 c —
движковый пол ноль, HUD среднее 1.4 KiB/кадр (было 2.4-5).
Спеки: core/redirects/layout_cache/paint_cache/pools/inspector/
terminal/scroll/menus — зелёные.

## {done} >M2-T13< Всплески alloc-строки HUD: kern-пинг-понг + ринг-реаллоки

Разбор «0-5 КБ» вспышек поверх нулевого пола (allocations_tracer,
12c live-прогоны, atos-атрибуция цепочек):

- КЕРН-ПИНГ-ПОНГ (главный источник): CrystalFonts#kern_px звал
  #set_ppem на каждый промах керн-кэша с размером, отличным от
  последнего установленного на фейсе → TT set_pixel_size (~1.2 КБ
  массивов TT) — HUD перешейпливает числа в нескольких кеглях каждый
  тик, фейс пинг-понговал ppem, churn ~300 КБ/с. Фикс: kerning —
  чистый табличный lookup в font units (TT::Font#kerning), значение
  масштабируется арифметически (ppem/upem), состояние фейса не
  трогается (build_glyph армит фейс как прежде; parity-смоук без
  изменений, 9 растровых диффов й/Ё/Й предсуществующие).
- РИНГ-РЕАЛЛОКИ: sliding-окна @@real_win/@@gc_budget на Array —
  push+shift переаллоцировали буфер, когда хвост окна догонял конец
  буфера — периодические 10-64 КБ покадровые реаллоки, самый
  заметный спайк. Фикс: Deque (кольцевой буфер, без реаллокаций).
- Одноразовое (первые секунды): ленивая материализация основного
  стека + bench_hud_stack (чтение файлов лиц) — первичные аллокации,
  допустимы; в логе растянуты из-за fiber-интерливинга (чтения
  файлов уступают планировщик, кадры идут между ними).
- Остаток стационара: тик TABLE_HZ (решейп меняющихся чисел,
  M2-T4(b)) + first-use бейк глифов (новые цифро-кеглевые комбо).
  Средние mid-size события (1КБ+) в позднем стационаре: 312 КБ/с →
  83 КБ/с после фиксов; периодических мульти-КБ спайков нет.

Коммит 9934178.

# {done|feature} >M2-T14< html_gallery: 140 → ~44 KiB/frame (steady CPU-кадр)

Постановка: bin/html/html_gallery — 140 KiB/кадр против <3 KiB у пустого
приложения. Замер (tmp/html_alloc_probe.cr — headless-проба HtmlGalleryApp
с дельтами GC.stats по фазам, twin EGUI_ALLOC_DEBUG): 140 KiB, весь в
end_frame — центральная панель отложенная, её контент рендерится там;
steady-кадр пересобирает 4 видимые карточки virtual-scroll (~21 div, 12
readonly-TextArea, ~27 Label/RichText). Профиль — alloc-лог
(tools/alloc_log + resolve) по measured-кадрам. Фиксы (каждый точечный,
«дострелить пол на месте»):

- EAGER CLOSURE ENV в Ui#box (главный, ~19 KiB/кадр): кложура
  flex-перехвата `f.child do |cell| cell.box(…32 аргумента…) end`
  захватывает весь фрейм #box, и компилятор строит её env (~584 Б) ДО
  проверки `if (f = @flex_capture)` — т.е. на КАЖДЫЙ бокс, даже вне
  флекс-контейнера. Тело ветки вынесено в box_as_flex_item (env рождается
  только на flex-пути); то же для #horizontal (horizontal_as_flex_item).
  Диагностика: lldb-дизасм malloc(584) в #box + cbz на @flex_capture ПОСЛЕ
  заполнения env.
- Html.declarations — мемо по строке (бюджет 1024, обрезание головы):
  inline `style:` парсился заново каждый рендер div (и дважды — #box_style
  + #computed_font). Все потребители — только чтение/копирование.
- Html.background_fill — ключевые слова `background`-шортхенда теперь
  константный Set (19 вставок в свежий Set на каждый парс).
- Html::BoxParams — пул в Ui#div (clear!-ресет, release в ensure);
  side_widths/side_colors/side_styles чистятся на месте.
- BoxParams#stroke_sides? и StyleVars#stroke_sides? — без кложур и
  интерполяций ключей (константные пары ключей, приватный side-метод).
- StyleVars#shadow? — литеральные ключи дефолтного префикса "shadow"
  (интерполяции "#{prefix}.…" на каждый #box).
- Ui#rich — Label из пула (как #label): RichText#copy_from + перегрузка
  Label#reset(RichText) копирует содержимое, объект приложения не
  захватывается; flex-исключение как у #label.
- Ui#columns — колонки из ui_pool (было: новый Ui 648 Б ×2 на карточку)
  + ручной min/max вместо cols.map.
- Ui#style_chain_paths — интерн ["*", cls] (как Widget#class_paths):
  3 аллокации на каждый #box.
- Ui#box/#placed_box: `child.with_style_scope(sc) { |c| yield c }` →
  push_style_scope/pop_style_scope без кложуры (блочная форма тащила
  фрейм метода в env).
- TextArea#ui: memory.use_id(scroll_id) — History кинетик-скролла
  выметался end-frame prune'ом и рождался заново каждый кадр.
- TextEditMenu::show + Response#context_menu — мемо id меню по значению
  виджетного id (интерполяции "context_menu_#{…}"/"popup/#{…}" на каждый
  текстовый виджет каждый кадр).
- Приложение (examples/html_gallery_components): мемо focus_id
  код-панелей в Demo, fast-path пустого запроса (без strip/downcase и
  select-массивов), мемо строки стиля страницы, статические кортежи
  подписей/классов код-панелей вместо Array из 3 heap-кортежей на
  карточку.

Лестница замеров (headless-проба, 20 measured-кадров, avg KiB/frame):
140 → 92 (парс-мемо + константный Set + stroke_sides/shadow) → 73
(BoxParams-пул) → 60 (eager-env #box) → 49 (колонки/#rich) → 43.6.
Живое окно (EGUI_ALLOC_DEBUG): end_frame 128–483 → 28–55 KiB.

Остаток (~40 KiB, атрибуция по alloc-логу): RichText::new ×27 и
TextArea/TextRun/KineticScroller ×12 — пер-кадровая пересборка видимых
виджетов (честная цена immediate-дерева 4 карточек; кложуры html_block/
appear_transform — мелкие env); дальнейшее снижение — retained-поддеревья
для virtual_row (архитектурный шаг, не точечный фикс). Спеки: batch
html/flex/box/style_scope/textarea/context_menu/exml/tree_view/tableview
— зелёные (html_doc_table 3 падения и ошибка компиляции router_spec
предсуществуют на HEAD, вне рамок).

# {done|feature} >M2-T15< Retained-строки virtual_row: ключи и инвалидация в движке

Продолжение M2-T14: остаток ~40 KiB/кадра html_gallery был честной
immediate-пересборкой видимых карточек. Решение — retained-поддеревья
для virtual-строк ПО ОБРАЗЦУ exml (row_subtree_key живёт в рендерере,
НЕ в приложении — приложение не считает ключи и флаги кэша):

- `Ui#virtual_row(key, retained: true)`: строка рендерится в СВОЙ
  pooled-регион (как колонки #columns) и оборачивается в
  `cached_subtree(ключ = хэш(row-key) ⊕ stylesheet.version)`. Регион
  обязателен: на общей Ui страницы накопленный min_rect срединных
  строк всегда straddle-отказ (SUBDEBUG «straddle» — ниже первой
  строки ничего не сторилось). Плата: id виджетов строки ребейзятся
  под id региона (стейт переживает одно пере-присвоение);
  не-retained путь (exml и прочие) идёт по старой схеме, id не меняются.
- Инвалидация реплея — ДВЕ половины, обе в движке:
  (а) контент: ключ (row identity + stylesheet epoch) + СИГНАЛЫ,
    которые блок прочитал (ReactiveTracking subtree-read-лог, версии
    узлов в fold — app-стейт по конвенции в сигналах);
  (б) движковый стейт: Entry.state_fold — interaction_state записанных
    interact-id (hover/active флип перерисовывает), box-hover сенсы
    (запись `Ui#box` :hover-хвоста логируется, реплей пересчитывает
    вердикт по транслированному ректу) и Memory-ячейки, прочитанные
    блоком (IdTypeMap read-лог: внутренние скроллы textarea и прочий
    widget-local стейт, невидимый никакому app-ключу). Mismatch →
    один live-кадр под захватом, запись обновляется.
- Само-анимация: repaint, запрошенный ВНУТРИ захвата — entry получает
  live_until_gen = gen+1 (Context#repaint_epoch): реплей не глушит
  анимацию (прогресс-карточка сама покупает кадры), одноразовый
  settle-repaint перезаторится чистым.
- Keep-alive зависимостей: прочитанные ячейки метятся use_id на реплеях
  и захватах — иначе end-frame prune выметает их и fold осциллирует
  «значение/0» (строка никогда не уходила в реплей).
- Аллокационная механика захватов: straddle/xfm-гейты ДО take_bucket
  (бакет строится килобайтными массивами, а straddle-строки (край
  вьюпорта + VIRTUAL_MARGIN-запас) отказывают каждый кадр — 42→33
  KiB); логи захвата (interact/sense/read/reactive) — скретч-пул
  (borrow/return, стор копирует через dup) — 33→24.6.

Замеры (tmp/html_alloc_probe.cr, headless, 20 кадров, avg KiB/frame):
43.9 (M2-T14 floor) → 24.6 top / 24.2 scrolled-to-middle; p50 CPU
html_bench 1.6 → 0.82 мс/кадр. Живое окно: end_frame до 483 → 12-36.
Остаток: 2 крайние (straddle) строки рендерятся живьём by design
(HOVERFLICKER-BISECT: straddle-захваты отключены осознанно), секционные
заголовки и поиск — вне строк.

Приложение (html_gallery): `virtual_row(d.title, retained: true)` —
одно слово, словарь, не механика; `@radio` → Signal (стейт демо и так
конвенционно сигнальный; без этого радио-карточка протухала бы при
реплее — plain-ivar не входит в реактивный fold).

Контракт задокументирован в Ui#virtual_row/cached_subtree: строка,
чьё содержимое зависит от plain-ivar (не сигнал) — не покрывается;
такой стейт обязан жить в сигналах. FOLDDBG/SUBDEBUG — диагностика
дрейфа/отказов (SUBDEBUG-цепочка причину straddle теперь честная).

Спеки: exml (103)/mobile/virtual_scroll/tree_view/tableview/html/
flex/box/style_scope/scroll — зелёные.

# {done|bugfix} >M2-T16< «500 KB/frame» HUD: boot-бурст в первом окне метрики

Пользовательский репорт: область page-frame в html_gallery «триггерит
500 КБ/кадр». Разбор (живое окно + EGUI_ALLOC_DEBUG + alloc-лог, скролл
инжектом Quartz CGEvent — tmp/inject_scroll.py + pyobjc-venv):

- Steady-кадр НЕ 500: idle 16-28 KiB (CPU) + 5-12 KiB (paint/p.emit);
  при активном скролле ~25-35 KiB CPU — retained-строки при жесте
  рендерятся живьём (subtree_hit_ok?), новый текст шейпится/хинтится
  (Autofit AfPoint, WrapState-массивы) — нормальная цена прокрутки.
- 500 КБ/кадр — артефакт МЕТРИКИ: HUD-строка alloc = дельта
  GC.stats.total_bytes / 60 кадров ПЕРВОГО окна. Boot-бурст (загрузка
  шрифтов ~26 МиБ: raw_read + TT::HintedFace + атлас + HUD-стек)
  укладывается в первые ~60 кадров → окно показывает 25.7 МиБ/60 ≈
  420-500 KB/frame в первые секунды. Никуда не «течёт»: те же
  единовременные событиеfirst-boot-аллокации, что и у пустого
  приложения (шрифты грузятся всегда).
- Фикс: первое аллокационное окно не семплится (@@alloc_windows
  счётчик в FrameBench#frame_done) — окно стартует со второй границы,
  к которой boot утих. HUD — телеметрия стационара; boot-бурст в
  покадровом среднем смысла не несет (ср. M2-T11: «234 КБ»
  PNG-энкод-артефакт).

Верификация: живое окно + инжект 40 скролл-нотчей — после первой
границы окна в логе только 16-35 KiB/фазу; boot-строки (13.8 МиБ
end_frame первого кадра, 4.2 МиБ p.fonts) остаются разовыми.
Спеки зелёные, html_bench p50 0.79 мс.
