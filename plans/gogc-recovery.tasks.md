# >M3< gogc: восстановление производительности

Данные из gc_synth_bench (bench/gc_synth_bench.cr, RAM_MBPS=512,
ALLOC_MB=1, LIVE_MB=8): 96% CPU, минор 200 мс, heap 422 МБ при live 8.
Разбор по коду + пер-фазная инструментация (GOGC_PHASES=1 в бенче,
тайминги фаз gcry из готовых геттеров): НЕ кольцо и НЕ old-walk сам
по себе, а два дефекта:
  1. drain ринга: элементы — часто ИНТЕРЬЕРНЫЕ базы (динамический
     индекс buffer[i]), find_object сводит пачку к ОДНОМУ блоку, а
     дедупа нет → один large-буфер кадра сканировался ~1000×/минор
     (замер: 200 мс при ~5 уникальных old-объектах);
  2. large-объекты вне nursery: свежий Array-буфер кадра для minor
     выглядел old → drain помечал его young-содержимое → ЦЕЛОЕ дерево
     кадра промоучилось → heap-спираль (422 МБ при live 8).
Изначальная цель gogc — быть ЛУЧШЕ bdwgc: паузы и CPU ниже при том
же churn.

# {done|feature} >M3-T01< Drain-дедуп ринга write-barrier (было: young-фильтр в hit)

 ЗАМЕНЕНО: store-site young-фильтр по block-флагу отвергнут как
 unsound — задокументирован в gogc_barrier.cr:22 (GEP-база из кодогена
 часто ИНТЕРЬЕРНАЯ, «флаги» = мусор → пропуск old-записи → SIGBUS,
 пойман бисектом; диапазонный чанк-фильтр тоже unsound — промоученный
 old в nursery-чанке, chat100k UAF).
 Сделано вместо него: дедуп РАЗРЕШЁННЫХ заголовков в drain
 (collect_mark.cr): таблица прямого отображения 64k слотов
 (@wb_drain_dedup, C-память), эвикция = повторный скан (sound).
 Эффект: drain 200 мс → 3.5 мс (5177 «old»-записей → 118 уникальных:
 4 large-буфера сканировались по ~1000 раз).

# {done|feature} >M3-T02< Large-объекты — полноценный young (NURSERY с рождения)

Четыре правки, вся generic-машина промоушена уже была:
  - heap.cr: set_used_large с NURSERY (оба пути: fresh + recycled);
  - collect_mark.cr clear_nursery_marks: чистить метки large-nursery
    (иначе помеченный однажды young large живёт вечно);
  - collect_sweep.cr sweep_large_one: выживший young large →
    promote+survival; НЕпомеченный → выметается И минором;
  - collect_sweep.cr sweep-цикл: минор заходит в large-чанки (раньше
    только major). БЕЗ этого визита promote — мёртвый код: NURSERY
    висит вечно, «вечно-young» old large не помечается минором и
    скипается drain'ом → его young-дети выметаются под живым
    родителем → UAF (поймано T03: chat-fling, OverflowError в
    purge_layout_cache).
Диагностика из gcry УДАЛЕНА (STDERR.printf/Hash в коллекторе будят
raises-цикл вывода типов форка: egui+http приложения перестают
собираться, SSL::Error @underlying_eof — бисект по конфигам A+B vs
C+D); фазовые тайминги доступны с app-стороны через геттеры heap
(GOGC_PHASES=1 в gc_synth_bench).
Гейт (RAM_MBPS=512, ALLOC_MB=1, 300 кадров): миноры p50 200 мс →
1.4 мс, p99 1.8 мс; gogc CPU 96% → 16%; кадры 0.33% вне бюджета
(было 50%); heap 663 → 93 МБ (live 8). Реалистичный churn
0.1 МБ/кадр не регрессировал.

# {done|bug} >M3-T03< Регрессия UAF: chat100k живым приложением

Headless-репро живого ChatApp: alloc_bench gogc-сборкой
(bin/benchmarks/alloc_bench_gogc, обёртка tmp/gcwrap/alloc_bench.cr —
egui ДО gogc в require: gcry-первым ломает вывод типов SSL::Error
форка; отдельная тема для форка). ALLOC_FLY=600 (флинг 600 px/кадр),
ALLOC_CHAT_N=20000, 300 кадров. ПЕРВЫЙ прогон поймал UAF (см. T02,
мёртвый promote) — после фикса chat-fling идентичен чистому gcry:
207.5 KiB/frame, 36 сборок, heap 54 МБ, без падений. Спеки: gcry
312/0 (INVARIANT-принт live_objects — и на чистом gcry, не регресс),
gogc 23/0.

# {todo|feature} >M3-T04< Объём кольца: CPU и границы роста nursery

depends: >M3-T02<

СДЕЛАНО ПОЧТИ ВСЁ, кроме кодогена:
  - адаптивный nursery-контроллер (gogc): порог не константа, а
    сходимость по сигналам (переполнение кольца → /2, дедлайн → ×3/4,
    чистое окно → ×5/4; границы 512К..8М свойства, для классов
    устройств); gcry-адаптация по survival-rate выключена в setup —
    две политики в одну ручку конфликтуют;
  - incremental-drain: дедуп + ПОТРЕБЛЕНИЕ кольца (SATB) — иначе
    дрейн квадратичен через окно цикла, CAP переполняется, цикл
    падает в полный collect ~200 мс в кадре (мобильный профиль
    gc_synth: BUDGET 8.3 мс — поймал паузу p99 197 мс);
  - ДЕСКТОП: стресс 11.1% CPU / реализм 9.2%, pause max ≤1.3 мс.
  - слайс цикла 64 → 1024 units (gogc): мобильный CPU 41 → 26%
    (4080 слайсов → 242: оверхед stop/resume-world на слайс
    доминировал), шаг ≤1.9 мс при любом бюджете;
  - мобильный профиль: 25.9% GC CPU против 19.6% у bdwgc, pause
    p99 1.14 мс, 0% вне бюджета.
  - ПРОЕКЦИЯ TLAB-фильтра (GOGC_STUB_HIT=1, диагностически, пол
    выигрыша): стресс CPU 11.1 → 4.7%, pause p99 1.24 → 0.32 мс
    (3× лучше bdwgc); мобильный CPU 20.0% = паритет bdwgc, паузы
    лучше. Осталось сделать SOUND: TLAB-окно мутатора в
    WriteBarrierPass (TLS) + публикация границ TLAB из gcry.

# {todo|bug} >M3-T05< heap_size: отделить large-recycle-кэш от live

depends: >M3-T02<

ПОЧТИ закрылось само: после T06 и large-reclaim в минорах heap на
0.1 МБ/кадр = 31 МБ (было 286), на 1 МБ/кадр = 84 МБ. Осталось:
heap_size считает large-recycle-кэш (маппинги под переиспользование,
не утечка, но в GC.stats «cached» не отличён от «live»); idle release
кэша при давлении. Гейт: явный gc_cached_bytes в статах ИЛИ
heap_size ≤ 2× (live + young high-water).

# {done|feature} >M3-T06< Дедлайн минора: выжигание gapped-walk в setup

Сеттер gogc_compiler_barrier= ставит gapped → первый минор из КАДРА
делал полный old-walk всей кучи и пробивал бюджет шага (gc_synth:
38–41 мс, единственный выброс прогона). Fix: setup() гоняет этот
минор сам — в init-слоте, до горячего цикла (явный minor_collect не
гейтится GC.disable; куча в init = long-lived, walk дёшев).
Результат: step max 41 → 3.0 мс, pause max 39 → 1.8 мс, кадров вне
бюджета 0.33% → 0.0%; p50 кадра СОВПАЛ с bdwgc на всех скоростях
свипа. Спеки gogc 23/0, chat-fling гейт зелёный. Mid-run gap'ы
(ленивый sweep, abort) остаются страховочным full-walk путём.

# {todo|chore} >M3-T07< Регрессионные ворота: gc_synth_bench как гейт

depends: >M3-T02<

rake gc:bench (bdwgc + gogc через GOGC_CRYSTAL) — две контрольные
точки: ALLOC_MB=1 (стресс) и 0.1 (реалистичный GUI-churn). Нормативы
(текущее состояние после T02): стресс — gogc CPU ≤ 20%, p99 кадра
≤ BUDGET_MS, вне-бюджет ≤ 1%; реализм — CPU ≤ 20%, пауза p99
< bdwgc. Ломается — красный, чинится до мержа.

# {todo|spike} >M3-T08< Head-to-head с bdwgc: изначальная цель проекта

depends: >M3-T04< >M3-T05< >M3-T06<

ЗАМЕР РАВНОГО БЮДЖЕТА ПАМЯТИ (сегодня): bdwgc НЕ ВЫЖИВАЕТ под
GC_MAXIMUM_HEAP_SIZE < ~380 МБ на stress-профиле — OOM-краш
(консервативный ретеншн не даёт освобождать под капом), при этом
gogc держит тот же workload в 84 МБ (11% CPU, паузы 1.2 мс). То
есть на телефонных бюджетах сравнение = «bdwgc падает, gogc
работает». CPU-паритет без ограничения памяти достигается
TLAB-фильтром (проекция измерена), 3-4× по паузам — там же.

Свип RAM_MBPS × ALLOC_MB обоими сборщиками: цель — не хуже bdwgc по
CPU на churn 0.1–1 МБ/кадр при паузах p99 строго меньше. Отчёт —
tmp/gc_synth/report.json: что из плана gogc (soft-dirty, idle-major,
барьер) реально окупается на этой нагрузке, и где потолок (линейки
memcpy/walk из бенча).
