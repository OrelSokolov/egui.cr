# GPU scroll — прокрутка готовой текстуры (как слой композитора)

> Статус: реализовано (2026-12-09). Спеки: `spec/gpu_scroll_spec.cr`
> (5) — A-сторона. Демо: `examples/gpu_scroll.cr` + `assets/
> gpu_scroll.exml` (10 экранов lorem) — `rake build:dev[gpu_scroll]`.
> Брат-документ: `COMPOSITED_SCROLL.md` (translate-режим того же
> bracket-протокола).

## Идея

Composited scroll (перевод на R) уже убрал кадр Crystal из тика
колеса, но R всё равно переигрывает ВСЕ ops брекета каждый тик и
держит контент только в overscan-band (2 вьюпорта). GPU scroll идёт
дальше по модели браузерного композитора: контент брекета
**растеризуется один раз** в постоянный offscreen render target
(размером в ВЕСЬ контент), ops вырезаются из пакета, а презентация —
**один текстурированный квад**, uv-окно которого следует за
applied-offset. Прокрутка = сдвиг uv на GPU: ноль переигрывания ops,
ноль кадров Crystal, длина не ограничена (band = весь контент ⇒
clamp applied = [0, max]).

## Протокол по потокам

```
A (Crystal, main)                     R (C, шим)
─────────────────────────────────     ────────────────────────────────────────
ScrollArea(texture: true):            intake свежего пакета (sh_rt_frame):
  bracket: texture=1, cw, ch, gen       • pre-ops (атласы) — уже есть
  band = ПОЛНЫЙ контент (clip           • sh_scrtex_splice: SH_OP_SCROLL_BEGIN
  расширен на всё — куллинги              (tex)…END → ops в слой sh_scrtex_t,
  ничего не режут; virtual off)           замена на SH_OP_SCROLL_TEX idx;
  gen++ только при изменении           • rasterize (gen/размер/ppp сменились):
    content_size (2 кадра дебаунс —      offscreen pass, sgl-контекст scrtex,
    бистабильная пыль раскладки не       RT = ceil(cw·ppp) × ceil(ch·ppp)
    должна перевыпекать RT)            replay каждые тик (пакет может быть
  колесо/fling/adoption — БЕЗ          старый): SH_OP_SCROLL_TEX → квад
    изменений (та же машина, что        с uv = applied (целые device-px),
    у composited translate)             scissor = window ∩ внешние брекеты
```

Ключевые решения реализации:

- **Splice на intake** (`sh_scrtex_splice`, вызывается из
  `sh_rt_frame` после pre-ops): пасс не открыт — создание/уничтожение
  GPU-объектов легальны; stream мутируется только во взятый пакет.
  Прохождение по ops — `sh_op_words` (таблица размеров, синхронна со
  switch'ем `sh_replay_pass`).
- **Растеризация переиспользует `sh_replay_pass`** на ФЕЙКОВОМ пакете
  (fb = RT): собственный setup пасса (ortho/viewport/scale) и так
  отображает контентные точки на пиксели RT; синтетический `SH_OP_XFORM`
  в голове буфера даёт translate контента к origin (x0,y0 =
  window.min − offset записи), а SCISSOR-ops контента переписываются
  в RT-локальные пиксели на захвате (то, что пересечение с окном
  брекета отрезало бы в translate-пути).
- **Отдельный sgl-контекст** (`g_scrtex_ctx`, sample 1, depth NONE)
  + twin-пайплайны (alpha/text/replace): стоковые 2D-пайплайны
  созданы под дефолтный контекст (sample/depth swapchain) — в пассе
  без depth-attachment Metal их отвергнет. MSAA-гейт НЕ нужен:
  растеризация целиком на близнецах (sample 1), квад презентации
  рисуется дефолтным контекстом (какой бы ни был sample swapchain) —
  MSAA и не-MSAA не встречаются в одном пассе. Пул sg-пайплайнов
  поднят до 256 (дефолт 64 был уже на грани исчерпания).
- **uv = абсолютный applied-offset**: RT покрывает весь контент в
  контентных координатах и не зависит от запечённого offset записи —
  изменение offset'а на A НЕ перевыпекает текстуру. Округление uv до
  целых device-пикселей (`floor(a·ppp+0.5)/ppp`) — текст остаётся
  пиксельно чётким (та же причина, по которой `sh_scroll_delta`
  округляет translate).
- **Авторитет offset'а** — правила `sh_scroll_delta` без изменений:
  applied-таблица пока жест жив, иначе записанный offset пакета (A
  ведёт: программные скроллы, thumb). Вложенность gpu-брекета ВНУТРИ
  translate-брекета работает (modelview двигает квад вместе с окном).

## Точки в коде

| Что | Где |
|---|---|
| `ScrollArea(texture: true)` (band = контент, gen + 2-кадровый дебаунс, virtual off) | `src/egui/containers/scroll_area.cr` (GEN/STABLE/PENDING_SALT) |
| `ScrollBracketCmd` + `Painter#scroll_begin` (content_size, generation, texture) | `src/egui/painter.cr` |
| FFI `pkt_scroll_begin` (+cw, ch, gen, texture), проброс в `paint_plain` | `src/egui/driver/sokol.cr` |
| `sh_scroll_t` (cw/ch/gen/texture), `SH_OP_SCROLL_TEX`, дескриптор | `backend/sokol_shim.c` |
| `sh_scrtex_t`-слои (16, LRU), raster-контекст + близнецы, `sh_scrtex_bake` | `backend/sokol_shim.c` |
| `sh_op_words` / `sh_scrtex_op_ok` (walk + допустимые ops) | там же |
| splice на intake + prune (правило applied-таблицы), растеризация через `sh_replay_pass(fake)` | там же |
| квад презентации в replay-цикле + twin-выбор в PIPE/`sh_text_run` | там же |
| тег `<gpuscroll>` (height/snap/bars, как vscroll) | `src/egui/exml_scroll.cr` |
| демо 10 экранов lorem | `examples/gpu_scroll.cr`, `assets/gpu_scroll.{exml,ecss}` |
| пул sg-пайплайнов 64 → 256 | `backend/sokol_shim.c` (sg_setup) |

## Гейты/фолбэки

- нет detached-потока / `composited_scroll? false` → флаг инертен,
  обычный путь (как у composited);
- `EGUI_GPU_SCROLL=0` — kill-switch;
- ops внутри брекета, которые нельзя запечь (Mesh3D, SDF-инстансы,
  rounded-clip стенсилы, видео, kawase-blur, кастомные шейдеры,
  абсолютные XFORM-матрицы, вложенные скроллы) → брекет остаётся на
  translate-пути composited (пакет не режется — семантика прежняя);
- RT больше `sg_limits.max_image_size_2d` (контент ~8700 pt при
  ppp 2 упирается на 16k px) → translate-фолбэк. Плитка RT
  (tiled layers, как у браузеров) — будущая работа;
- интерактивный ресайз окна: A-дебаунс гасит gen-churn, но C-сторона
  перевыпекает по размеру во время драга (RT реаллокается); на
  settle — одна перевыпечка. Приемлемо; кэлирование — future.

## Приёмка

1. Спеки: `crystal spec spec/gpu_scroll_spec.cr` — эмиссия брекета
   (texture, band = контент, content_size/gen), дебаунс gen
   (рост — bump, скролл — нет), инертность без драйвера, тег.
2. Живое демо: `./bin/apps/gpu_scroll` — гладкая прокрутка 10 экранов,
   инерция, клики после прокрутки попадают в видимое (adoption).
3. `EGUI_FRAME_DEBUG=1`: `[scrtex] rasterize` — только при изменении
   контента/ресайзе; при прокрутке под CPU-нагрузкой (`yes`×N)
   картинка движется каждый vsync, A спит.

## Android

Тот же бинарь ставится как APK: `octo deploy example gpu_scroll POCO`
(конфиг синтезируется на лету, пакет `dev.egui.example_gpu_scroll`,
иконка-буква G). Специфика платформы:

- exml/ecss вшиты в бинарь фолбэком `Egui::Assets.embed` — В ОТДЕЛЬНОМ
  файле `examples/gpu_scroll_components/assets_embed.cr` (паттерн
  music_components): `{{ read_file }}` на top-level главного файла
  примера валит парсер при `--cross-compile --target=android`
  (misattribution в noheap.cr); в требуемом файле — чисто.
- aapt v1 не пакует не-ASCII имена файлов (общие `assets/` движка
  содержат `music/Северный поворот.mp3`) — AndroidBuilder теперь
  отбрасывает такие пути с записью в лог и перезаписывает
  OCTO_ASSET_INDEX (iOS/host-стейджи не тронуты).
- Android-транслог: detached-петля (ANDROID_DETACHED_BOOT) — тот же
  R-машинерия; тач-дельты идут на A (POINTER), инерция — handoff
  `egui_cr_scroll_fling`, R продвигает applied per tick → uv
  движется каждый vsync. Колеса нет; composited-гейт для Android
  уже открыт (см. `Sokol.composited_scroll?`).

## Известные ограничения / следующие шаги

- A-кадр по-прежнему обходит всё дерево (layout 10 экранов на
  catch-up кадр) — во время чистого R-скролла A спит, но каждый
  wake платит полный layout. Кэш поддерева A-стороны (paint-cache
  на band) — отдельная задача.
- интерактивные виджеты внутри gpu-скролла живут обычным путём A:
  hover/click обновляют контент ⇒ gen bump ⇒ перевыпечка. Статичный
  контент — идеальный случай (lorem-страницы, галереи-витрины).
- overscroll rubber-band — только A-сторона (как у composited);
- растеризация — один проход при intake: очень длинный контент
  (десятки тысяч pt) даст дорогую перевыпечку; плитка RT вернёт
  демо-случай «10 экранов» в устойчивый бюджет при любой длине.
