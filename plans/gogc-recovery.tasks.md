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

# {todo|feature} >M3-T04< Стоимость drain/old-walk на запись: find_object O(1)

depends: >M3-T02<

Остаток drain после дедупа: ~100k find_object × 16 нс = 1.6 мс/минор
(кольцо всё ещё заливается young-базами — дёшево, но объёмно). Полный
old-walk (gapped/переполнение) — ~0.5 ГБ/с при линейке walk 10 ГБ/с.
Свести к O(1): chunk-radix containment для отсечки не-кучных слов,
пакетная проверка слов. Цель: full-walk 400 МБ ≤ 50 мс.

# {todo|bug} >M3-T05< heap_size завышает: 285-385 МБ при ~35-340 МБ аллокаций

depends: >M3-T02<

heap_size считает mapped-чанки, включая large-recycle-кэш (кэш
теперь живёт и от миноров — переиспользуемая память, но метрика
читается как «утечка»). Инструментировать heap_size vs RSS vs
total_bytes; отделить «cached, reusable» от «live» в GC.stats; idle
release кэша при давлении. Гейт: heap_size ≤ 2× (live + young
high-water) ИЛИ явный gc_cached_bytes в статах.

# {todo|feature} >M3-T06< Дедлайн минора и backpressure

depends: >M3-T02<

minor_collect атомарен и игнорирует budget шага: первый минор после
setup (gapped, полный old-walk 21-30 мс) пробивает бюджет кадра.
Правило: стоимость минора превышает бюджет → открытие инкрементального
major (слайсы под дедлайн), не повторный минор. После T02 минор
дешёвый — это страховка от патологических нагрузок.

# {todo|chore} >M3-T07< Регрессионные ворота: gc_synth_bench как гейт

depends: >M3-T02<

rake gc:bench (bdwgc + gogc через GOGC_CRYSTAL) — две контрольные
точки: ALLOC_MB=1 (стресс) и 0.1 (реалистичный GUI-churn). Нормативы
(текущее состояние после T02): стресс — gogc CPU ≤ 20%, p99 кадра
≤ BUDGET_MS, вне-бюджет ≤ 1%; реализм — CPU ≤ 20%, пауза p99
< bdwgc. Ломается — красный, чинится до мержа.

# {todo|spike} >M3-T08< Head-to-head с bdwgc: изначальная цель проекта

depends: >M3-T04< >M3-T05< >M3-T06<

Свип RAM_MBPS × ALLOC_MB обоими сборщиками: цель — не хуже bdwgc по
CPU на churn 0.1–1 МБ/кадр при паузах p99 строго меньше. Отчёт —
tmp/gc_synth/report.json: что из плана gogc (soft-dirty, idle-major,
барьер) реально окупается на этой нагрузке, и где потолок (линейки
memcpy/walk из бенча).
