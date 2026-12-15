# macOS: Metal как ОПЦИЯ сборки (BACKEND), по умолчанию Metal

## Статус: Metal — дефолт macOS (с 2026-12)

Metal — **дефолтный бэкенд на macOS** (замеры arm64: GL→Metal трансляция
удваивает GPU-время кадра, CPU-путь на паритете — native Metal выигрывает
обе колонки). GL остаётся опцией:

    rake build:release                          # macOS: Metal по умолчанию
    BACKEND=gl rake build:release[hello]        # как раньше: Cocoa + NSOpenGL
    BACKEND=metal rake build:release            # то же, что дефолт (явно)

`BACKEND=metal` — только macOS (на Linux/Windows Rakefile отвергает
значение; зеркально `BACKEND=vulkan`, который только Linux — VULKAN.md).

## Зачем

OpenGL на macOS давно в maintenance-режиме (deprecate с 10.14, баги в
драйвере не чинят). Чистый Metal — путь вперёд: CADisplayLink-тайминг
вместо NSTimer, стабильные драйверы, HDR-возможности. Плюс симметрия с
Vulkan-опцией Linux-сборки: один и тот же проект собирается на
«родном» GPU-API каждой платформы.

## Как устроено

- **Rakefile**: `BACKEND=gl|vulkan|metal`. Нативный шим компилируется с
  `-DSOKOL_METAL`, примеры линкуются с `-framework Metal` вместо
  `-framework OpenGL` (Cocoa/QuartzCore/AVFoundation/CoreMedia/IOKit
  общие). Штамп `lib/.native-backend` роняет объект и архив при смене
  бэкенда — как у Vulkan.
- **shard.yml**: darwin `link_flags` несут `-framework Metal` постоянно
  (нужен для `crystal spec`/`shards build` под metal-сборкой; для
  GL-сборки непотянутый фреймворк безвреден).
- **backend/sokol_shim.c**: на macOS рендер идёт через sokol_app's
  Cocoa+CAMetalLayer путь (`_sapp_macos_mtl_init`), кадры гонит
  CADisplayLink. UI-шейдер — sokol_gl's встроенный AIR-байткод
  (`_sgl_shd_*_metal_macos`), ничего компилировать не нужно. GL-специфика
  изолирована `#ifdef`-ами по образцу Vulkan:
  - `sh_gl_ok()` (guard macOS-26 nil-контекста) — только под GLCORE;
  - SDF-путь (EGUI_SDF=1): полные MSL-двойники `SH_SDF_VS/FS_MTL`
    (рантайм-компиляция, как у видео-пайплайна) в `sh_sdf_ensure`.
    Пер-сэмплного шейдинга на Metal нет, поэтому батч-FS исполняется
    per-pixel и аналитически интегрирует форму по фиксированному
    4-сэмплному MSAA-паттерну (измерен эмпирически —
    tmp/sdf_sample_probe.cr, tmp/sdf_pair_probe.cr): альфа =
    доля покрытия × α — ровно resolve-mean тесселлированной ноги.
    Квад растёт от формы на сэмпл-запас (1.5/ppp pt), чтобы каждый
    пиксель кромки блендил все 4 семпла. fb_h едет в запасном float
    инстанса (v_ext.w) — [[position]] у Metal y-down, клип хранится
    bottom-up. Остаток против тесселляции — скругления углов
    (±1 MSAA-шаг, ~0.13% px в tmp/sdftest/hello; порог twinshot
    0.5%). Глифы — per-pixel (атлас 1 texel/px), как на GL hard-
    mode. Rounded-clip маска — MSL-двойник `SH_SDF_MASK_VS/FS_MTL`
    с жёстким пиксельным краем (глад smoothstep раздувал стенсил
    на пиксель наружу — углы в брекетах толстели). Vulkan по-прежнему
    без батч-пути (нет рантайм-GLSL — EGUI_SDF держит тесселляцию
    через `egui_cr_sdf_supported`/`Sokol.sdf_live?`);
  - кастомные шейдер-квады (egui_cr_shader_create/quad): MSL-двойник
    через трансляцию документированного диалекта GLSL→MSL
    (`sh_csh_glsl_to_msl`: vecN/matN → floatN/floatNxN, двухаргументный
    atan → atan2, GLSL mod методом структуры; тело шейдера живёт
    внутри struct, поэтому хелперы видят прелюдию как GLSL-глобалы) +
    рантайм-компиляция в `sh_csh_materialize` — путь SDF/видео
    двойников. Демо-проверка: cosmic_planet / evil_eye / blackhole
    рендерятся под metal (GL-сборка компилирует те же .frag как GLSL);
  - прозрачность: `CAMetalLayer.opaque = NO` вместо
    `NSOpenGLContextParameterSurfaceOpacity`;
  - `present_clear`: end_default_pass сам презентует drawable — без
    flushBuffer;
  - vsync-off (`EGUI_NOVSYNC`/`swap_interval=0`): у Metal деление на
    ноль в display-link rate, поэтому маппится в
    `desc.metal.disable_display_sync`, `swap_interval` держится ≥ 1;
  - скриншоты (`--screenshot`, EGUI_SHOT): вместо glReadPixels —
    CPU-чтение текстуры drawable (`sh_mtl_grab_rgba`, двухфазно: кадр N
    retain'ит drawable, чтение на кадре N+1). Чтение — через blit в
    приватную текстуру собственным command buffer'ом
    (`waitUntilCompleted`): прямое `getBytes` на drawable может
    блокироваться навсегда (гонка с презентацией; наблюдено на arm64).
    Drawable стэшится на ОБЕИХ путях — direct `egui_cr_begin_pass` и
    detached `sh_replay` (иначе инвертированная петля не доносит кадр
    до захвата).
- **vendor/sokol/sokol_app.h** (патч egui-cr): `_sapp_macos_mtl_init`
  ставит `layer.framebufferOnly = false` — иначе CPU-чтение drawable
  запрещено и скриншотные пути не работают.

## Известные ограничения (деградации как у Vulkan-опции)

- GPU-сегмент EGUI_BENCH (GL_TIME_ELAPSED): недоступен, фиолетового
  бара нет. Metal-замена — GPUStart/GPUEnd у MTLCommandBuffer (sg не
  экспонирует command buffer).
- VSync: swap_interval>1 делит display-link rate (2 = 30 FPS),
  untethered — через disable_display_sync, см. выше.

## Видео (zero-copy, как у Vulkan-варианта)

VideoToolbox-кадры идут без единой копии пикселей: декодер пишет в
CVPixelBuffer (IOSurface), рендер оборачивает его плоскости в
MTLTexture через `CVMetalTextureCache` (`sh_video_flush_mtl` в
backend/sokol_shim.c) — sg-обёртки инжектируются через
`sg_image_desc.mtl_textures`. Обёртки кэшируются по указателю буфера
(пул поверхностей фиксирован), YUV→RGB — MSL-шейдер видеопайплайна
(`SH_VIDEO_VS_MTL/FS_MTL`, рантайм-компиляция). Лестница фолбэков:
mtl-zc → NV12/P010 plane upload (как GL) → sws copy-back;
`EGUI_VIDEO_MTL=0` форсирует вторую ступень для тестов. Ключевая
метрика HUD: `upd=0ms` (у GL-пути было 210–270 мс/с CPU на аплоаде).

## Критерий готовности (выполнен)

`BACKEND=metal rake build:dev[hello]` на macOS (arm64, Sequoia+)
собирает бинарник, который открывает окно, рендерит UI (очистка цветом
темы + виджеты/текст), пишет валидный `--screenshot` PNG и выходит с
exit 0. Проверено на hello, widgets_gallery, rounded_window (прозрачное
окно). `BACKEND=metal rake spec` — сьюта зелёная.

## Проверено

- `BACKEND=metal`: нативная сборка, линковка примеров, взаимное
  переключение со сборкой gl (штамп рушит и пересобирает архив).
- Metal-бинарники: hello / widgets_gallery / rounded_window рендерятся,
  `--screenshot` пишет корректный PNG (не пустой кадр), exit 0.
- `rake spec` под GL и `BACKEND=metal rake spec` — без регрессий.
