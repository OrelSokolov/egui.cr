# >M2< GC стационарного кадра

Аллокационное давление immediate-кадра в стационаре (кадр не меняется,
а мусор капает). Базовый замер (headless-бисект, DEV, 200 кадров после
прогрева; сценарий hello): полный кадр ≈ 30–32 KiB/frame при
полезных данных в сотни байт. Разрез: ~10 KiB — копия командного
массива с union-раздутием (sizeof(PaintCmd)=448, RectCmd=440);
~5–10 KiB — перешейпинг «живых» текстов (новая строка каждый кадр →
промах layout-кэша); ~9 KiB — пол виджетов (~1 KiB/виджет); floor
пустого кадра 2.4 KiB.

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

# {todo|feature} >M2-T2< Painter: переиспользование командного буфера

- depends:
  - >M2-T1<

`Painter#commands_in_layer_order` строит `Array(PaintCmd).build(n)`
каждый кадр (painter.cr) — при n=22 и sizeof(PaintCmd)=448 это
~10 KiB/frame каждому приложению. Переиспользовать буфер, как уже
переиспользуется `@commands` (clear + refill, растёт до high-water).
Заодно разрубить вечно-несортированный случай: deferred central panel
флашится после верхних слоёв → layer regression → sorted fast-path
(вернуть @commands как есть) не срабатывает никогда; починить
порядок флаша/слоёв, чтобы стационарный кадр шёл по fast-path.
Воли-контракт (#commands_in_layer_order, painter.cr) сохраняется.
A/B: B/frame −10 KiB на hello, спеки painter/cascade зелёные.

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

# {todo|chore} >M2-T8< Floor пустого кадра: 2.4 → < 1 KiB

- depends:
  - >M2-T5<

Пустой кадр (begin 0.97 + update 1.4 + end 0.1 KiB) — механика
routes/page/panels без единого виджета. Мелочь по абсолюту, но это
нижняя граница для каждого приложения; разбирать после разрезов
>M2-T5<, когда станет видно, что тут движковое, а что общее с виджетами.
