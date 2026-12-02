# FULL_DETACHED — все платформы на detached-петле

Контекст (2026-12-01): на приложении-потребителе (quick-sync, устройство
Vivo V2320) поймали и разобрали класс бага «миграция C-петли между
потоками». Механизм: sokol-петля живёт на **корневом файбере** Crystal;
когда файбер блокируется в Crystal-IO (sqlite/File при буте, IO в
колбэке) при готовых runnable-файберах — шедулер 1.21+ отдаёт поток пулу
(`Scheduler#syscall` → detach), а возобновление файбера может прилететь на
другой воркер. Всё потоколокальное C-состояние остаётся на старом потоке.
На Android это фатально: `ALooper` потоколокален → `ALooper_pollOnce`
возвращает `POLL_ERROR` мгновенно (плюс варнинг в лог на каждый вызов —
спам 384K строк, 100% CPU), input-очередь не читается → ANR «Input
dispatching timed out» на первом таче. Доказательства: ANR-трейсы
2026-12-01 20:52/20:57/21:08 — кадры `_sapp_android_loop` на воркере
`DEFAULT-0` (sysTid 21038), исходный поток петли (sysTid 19806,
hijack-нутый шедулер DEFAULT) спит в `ThreadPool::Parked#wait`.

Цель: **поток, владеющий C-петлёй ОС, никогда не исполняет Crystal-код.**
Тогда мигрировать нечему — hazard исчезает по построению, а не лечится
перепривязкой. Заодно A-петля получает нормальный MT (MVC-запросы, AsyncJob
в Concurrent-контексте вместо последовательного root-файбера) и parity
всех платформ.

## Текущее состояние (2026-12-01)

| Платформа | Петля | Риск миграции |
|---|---|---|
| macOS | detached (инвертированный): AppKit владеет main, A — воркер «egui-a» | защищена дисциплиной (main не делает Crystal-IO), запрета нет |
| Linux | detached по умолчанию (R = C-pthread) | безопасна |
| Win32 | detached по умолчанию (R = C-pthread) | безопасна |
| Linux/Win32 (легаси) | `EGUI_RENDER_THREAD=0` или фейл detached → `sapp_run` на root-файбере | Win32: очередь сообщений окна привязана к потоку-создателю, API пере-аттача нет → замороженное окно; X11: GLX/соединение на старом потоке |
| iOS | **detached (инвертированный, фаза 1)**: UIApplicationMain владеет main (R-реплей в CADisplayLink-тике), A — воркер «egui-a»; легаси — fallback `EGUI_RENDER_THREAD=0` | исключена по построению; симулятор проверен, устройство — pending |
| Android | **detached (инвертированный, фаза 2)**: C-петля sokol (поток ANativeActivity) — чистый C (R), Crystal бутится на raw-pthread, A — воркер «egui-a»; легаси — fallback `EGUI_RENDER_THREAD=0` / фейл бута | исключена по построению; эмулятор проверен 2026-12-02, устройство — pending |

Интерим-фикс (уже в репо): self-healing перепривязка в
`vendor/sokol/sokol_app.h` — петля сверяет `pthread_self()` с
`loop_thread`, при миграции пере-`ALooper_prepare` + пере-регистрация fd
канала сообщений, пере-аттач input-очереди, ре-арм choreographer, лог
`ANDROID_LOOP_FIBER_MIGRATED`. **Остаётся как defense-in-depth** —
выкупается только на Android (у `ALooper` есть API пере-аттача; у
Win32-очереди сообщений и GLX его нет). Покрывает бут-миграции (единственный
наблюдавшийся случай: EGL инициализируется после бута в msg-колбэках — на
том же мигрировавшем потоке). Не покрывает миграцию посреди кадра (EGL
застрянет на старом потоке, рендер заморожен) — её исключает только
фаза 0/2.

## Фаза 0 — фрейм-гард (часы; закрывает остаток сразу везде) — ✅ сделана 2026-12-02

Механический запрет блокирующего Crystal-IO на петлевом файбере — тот же
принцип, что у «no DB queries in view» в Rails. Флаг «я в петле» ставится
брекетом вокруг init/frame/event/cleanup-проков, которые C зовёт на
потоке петли (Sokol.run, src/egui/driver/sokol.cr); обвязка в точке
прохода IO (событийный слой шедулера: путь `Scheduler#syscall` — все
сырые блокирующие сисколлы stdlib заворачиваются в `Fiber.syscall`,
маркер, по которому монитор шедулера 1.21+ мигрирует поток) кидает
исключение «blocking IO on loop fiber» в debug-сборках. Любой будущий
залёт ловится сразу, а не ANR-ом/крашем на устройстве.

Реализация: `src/egui/driver/loop_guard.cr` (гвард + переоткрытие
`Fiber#syscall` через `previous_def`), подключается через
`driver_selector.cr` — headless `require "egui"` его не тянет, спеки
чисты. Особенности:

- `--release` компилируется без переоткрытия вовсе (ноль накладных и
  ноль риска превратить случайный IO у клиента в краш); debug-сборку
  можно погасить на лету: `EGUI_LOOP_GUARD=0` (бисекты).
- Detached-пути гард не накрывает by design: R-реплей macOS — чистый C
  (в Crystal не заходит), A-петля на воркере IO делать МОЖЕТ (там живут
  MVC/AsyncJob/Http). Брекеты стоят ровно на легаси-петле: Android
  всегда, iOS, macOS/Linux/Win32 fallback (`EGUI_RENDER_THREAD=0`).
- Проверка — сравнение файберов (`Fiber.current`), не глобальный флаг:
  другие файберы того же потока под гард не попадают.
- Шрифты бут не простреливают: Fonts.raw_read (freetype.cr/crystalfonts.cr)
  читает мимо Crystal-IO — тот же workaround, что уже жил в репо.

Критерии: спека `spec/loop_guard_spec.cr` (File.read из update внутри
брекета → исключение; спавн с тем же IO — можно; после колбэка флаг
снят) — зелёная. macOS: `hello` (detached) — жив, 0 срабатываний;
позитивный контроль (probe с File.read из update на легаси-петле
`EGUI_RENDER_THREAD=0`) — гард поднял `BlockingIOError` прямо в
`sh_frame_cb → drawRect`, перехвачено `frame_crash` (приложение живо,
crash-report показывает причину). Android (эмулятор test_avd/Pixel 7,
`rake run:android:android_demo`): бут живой, гард скомпилирован в
libegui_cr_android.so, `adb shell input tap` доставляется (процесс жив,
logcat: ноль срабатываний гарда, ноль «not attached to a looper», ноль
`FIBER_MIGRATED`) — прогон 2026-12-02.

## Фаза 1 — iOS detached (дни; следующий шаг) — ✅ сделана 2026-12-02 (симулятор)

Форма совпадает с инвертированным macOS один в один — образец
`run_detached_mac` (src/egui/driver/sokol.cr:2134). Бут проще андроидного:
обычный `main()`, стандартный старт Crystal на main, хирургия бута не
нужна.

1. **desc-ветка** `SH_IOS + sh_detached()` в шиме — зеркалирование
   macOS-ветки (backend/sokol_shim.c:2723-2753): init/frame/event/cleanup
   → `sh_rt_*`. Metal уже поддержан (`.metal.disable_display_sync`,
   macOS-detached гоняет Metal; produce/replay-пакеты бэкенд-агностичны,
   iOS рендерит через CAMetalLayer тем же путём).
2. **`run_detached_ios`** в драйвере — копия `run_detached_mac`: A-петля
   в `Concurrent`-контексте «egui-a» (НЕ Isolated: спавны MVC/AsyncJob
   должны жить в этом же контексте, иначе голодают — см. комментарий в
   src/egui/driver/sokol.cr:2141-2154), R-колбэки в desc, `sapp_run` →
   `UIApplicationMain` (root-файбер уходит в сырой C-блок навсегда).
3. **Маршалинг событий в кольцо для A** (основная работа): тачи
   (мультитач-синтез, pinch `SH_EVENT_PINCH`), IME/клавиатура
   (`ios_kb_profile`), ротация/resize (`sh_ios_sync_dims`), lifecycle
   (willResignActive/didEnterBackground) — сейчас зовут Crystal
   синхронно на main.
4. **idle-пробуждение**: `ios_pause`/`ios_wake` (пауза display-link,
   src/egui/driver/sokol.cr:590-593) — A будит R через границу потоков.
5. Fallback: фейл старта detached → легаси-петля (как на macOS).

Критерии: симулятор + устройство — инпут/IME/ротация/бэкграунд живые;
миграций нет; спеки фронтенда (capybara) зелёные.

Статус реализации (2026-12-02, симулятор):

1. **desc-ветка** — `egui_cr_sapp_run` (backend/sokol_shim.c): guard
   `_SAPP_MACOS || _SAPP_IOS`, R-колбэки `sh_rt_*`, Metal по CAMetalLayer
   тем же реплеем, что macOS. Все detached-секции шима (primitives,
   doorbell-пайп, кольцо, pkt builder/replay, mailbox) расширены на
   `_SAPP_IOS`; `egui_cr_start`/`egui_cr_join` — инвертированная ветка
   (без render-thread), как на macOS.
2. **`run_detached_ios`** (src/egui/driver/sokol.cr) — копия
   `run_detached_mac`: A-петля в Concurrent-контексте «egui-a», sapp_run
   на main → UIApplicationMain навсегда. Guard'ы detached-пути в
   драйвере включают `flag?(:ios)`.
3. **События в кольцо**: тач-синтез/пinch/RESIZED из `sh_ios_sync_dims`
   идут через `sh_ios_emit` (legacy → g_event, detached → кольцо +
   doorbell); `sh_rt_event_cb` несёт тач-синтез и RESIZE-дедуп (твин
   легаси-пре-pass в `sh_event_cb`), SUSPENDED/RESUMED приходят от
   vendor-сцены как обычные события в кольцо. UIKit-точки, вызываемые из
   A-воркера (kb_profile, show_keyboard, idle_timer, badge, open_url,
   msgbox, docpick, orientation_watch, pause) маршализуются на main;
   safe-area/system_prefs кэшируются на R-тике (`sh_ios_probe_refresh`)
   по образцу Android-проб.
4. **idle**: `a_loop` на idle ставит `ios_pause(1)` (main-хоп в C),
   `egui_cr_ios_wake` будит и display-link, и doorbell A;
   `sh_rt_event_cb` снимает паузу синхронно на main.
5. Fallback: `EGUI_RENDER_THREAD=0` → легаси-петля — проверен в
   симуляторе (hello жив, рендер идёт).

Сборка: iOS-Crystal 1.20 требует `-Dpreview_mt -Dexecution_context`
для `Fiber::ExecutionContext` (мас 1.21 даёт их компилятором) — флаги
добавлены во все пайплайны (octo `src/egui/cmd/ios.cr`, tmp/ios/*
build-скрипты) и в линк `-framework Metal` (шим на iOS всегда Metal).

Проверено в симуляторе (iPhone 17 Pro, iOS 26.5): ios_demo — рендер
живой (скриншот с контентом), `[pkt] publish` → `[pkt] render thread
took packet` идут, RESIZED-событие доходит через кольцо
(`[event] type=14` из A), статичная проба — 0,1% CPU в idle (пауза
display-link работает), legacy-fallback жив. Осталось по критериям:
устройство (инпут/IME/ротация/бэкграунд руками), живой тач в симе —
только глазами (GUI-симулятор в этой сессии не поднимался, тапов
программно нет — RESIZED через кольцо доказывает событийный путь, но
тач-синтез стоит потрогать руками). Спеки фронтенда: capybara, flex —
зелёные (macOS).

Дофикс (2026-12-02, по репорту «не могу ввести текст в форму»):
IME-синк «фокус → show_keyboard + kb_profile» жил только в
`on_frame_inner` (легаси-петля) — в `produce_frame` его не было, так
что в detached-режиме скрытый UITextField никогда не становился
first responder: ни экранная клавиатура не поднималась, ни события
ввода не генерились. Блок перенесён в `produce_frame` (iOS-флаг;
вызовы хопают на main-очередь из A-воркера). Проверка пробой
автофокуса (`tmp/ios/kb_probe`): `[kb] egui_cr_show_keyboard(1)
main=0` из A-петли + KeyboardUI поднят в логе. КЛАВИАТУРНЫЕ события
(CHAR/KEY) приходят тем же кольцом, что и RESIZED.

## Фаза 2 — Android detached (последняя; поверх обкатанного на iOS)

Добавляется к iOS-паттерну два андроидных узла: перенос бута и lifecycle
ОС.

1. **Бут на выделенном raw-pthread** — ядро работы. Сейчас
   `sh_init_cb` (первый код на потоке петли) зовёт `egui_cr_android_boot`
   → `__crystal_main` прямо на потоке петли, и DEFAULT-контекст hijack-ает
   **поток петли** как шедулер (src/egui/driver/android_boot.cr). Новое:
   `sh_init_cb` стартует отдельный raw-pthread; на нём GC.init +
   init_runtime + `__crystal_main` (DEFAULT hijack-ает его);
   `egui_cr_sapp_run` (detached-ветка) ставит R-колбэки и возвращает;
   `sh_init_cb` ждёт «бут готов» на сырой condvar и возвращается в C.
   Поток петли — чистый C навсегда. GC-регистрация бут-потока — та же
   задача, что уже решена для текущего бута на sokol-pthread.
2. **Статичный desc**: `sokol_main` на Android возвращает статичный desc
   до запуска Crystal, sokol копирует его в `_sapp.desc` при старте —
   менять desc после бута поздно. Поэтому не подмена desc, а C-флаг
   режима: `sh_frame_cb`/`sh_event_cb` ветвятся «легаси: позвать g_frame»
   vs «detached: сериализовать событие / реплеить пакет».
3. **События через границу**: тачи/IME/resize → в кольцо для A (по
   образцу iOS-фазы). BACK-арбитраж (vendor/sokol/sokol_app.h) и
   SAF-пикеры — JNI-мосты, потоко-независимы (`sh_jni_run`).
4. **Lifecycle ОС**: окно даёт и отбирает ОС
   (`onNativeWindowCreated/Destroyed`, pause/resume, ротация) — R
   переживает потерю EGL-поверхности (sokol умеет), A узнаёт через
   колокол и встаёт в idle. Shutdown-рукопожатие при destroy (дождаться
   A перед `g_cleanup`).
5. Choreographer-каденс: R реплеит последний FramePacket в тике
   choreographer; A производит пакеты по дверному колоколу — как на
   десктопе.

Критерии: устройство (проверялось на Vivo V2320) — тапы/свайпы/скролл
без ANR (мониторинг `/data/anr` и logcat: ноль «not attached to a
looper», ноль `FIBER_MIGRATED`); передача при свёрнутом приложении;
пауза/резюм без потери поверхности; спеки + smoke-скриншоты страниц.

Статус реализации (2026-12-02, эмулятор):

1. **Бут на raw-pthread**: `sh_android_detached_boot` (backend/
   sokol_shim.c) — открывает doorbell ДО старта потока (режим не может
   «провалиться» после бута — Crystal спрашивает его обратно через
   `egui_cr_android_detached`/`egui_cr_android_doorbell`, согласие
   сторон по построению), поднимает raw-pthread (16 МБ стек, detached)
   с `egui_cr_android_boot` (GC.init на нём — Boehm-main, та же
   регистрация по построению), ставит `g_detached` и сразу делает
   R-инициализацию (`gfx_init`/`text_pipeline_init`/`ensure_pipelines`,
   wake INIT). Никакого рукопожатия-ожидания: байт INIT лежит в пайпе,
   лупер продолжает обслуживать сообщения весь бут Crystal. Фейл
   pipe/pthread → легаси-инлайн-бут на потоке петли (исторический путь).
   `EGUI_RENDER_THREAD=0` — тот же легаси-выход по env.
2. **Режим-флаг вместо desc**: статичный desc `sokol_main` прежний;
   `sh_frame_cb` → `sh_rt_frame_cb`, `sh_event_cb` → `sh_rt_event_cb`,
   `sh_cleanup_cb` → GL-teardown (R-роль), когда `sh_detached()` — тот
   же инвертированный контракт, что у macOS/iOS. Detached-секции шима
   (primitives/doorbell/ring/pkt-builder/replay/mailbox/sgl-роутинг)
   расширены на `_SAPP_ANDROID`; легаси-заглушки «one thread» из
   12612-секции для Android исключены (mailbox-маршруты вместо них).
3. **События через кольцо**: тач-синтез (pointer/scroll/pinch) идёт
   через `sh_android_emit` — легаси → g_event, detached → кольцо +
   doorbell; KEY/RESIZED/SUSPENDED/RESUMED/FOCUSED/UNFOCUSED — через
   `sh_rt_event_cb` (focus-трекинг, resize-дедуп-стэмп, SUSPENDED→
   iconified для 1-fps-гейта). IME-синк и BACK-арбитраж перенесены в
   `produce_frame` с легаси-петли (iOS-образец); `Android.pump`
   (SAF/msgbox-кольцо) — туда же.
4. **Lifecycle**: потеря EGL-поверхности пережита (SUSPENDED без
   крэша, RESUMED продолжает рендер тем же процессом — проверено
   home/возврат на эмуляторе); шатдаун — легаси-путь ОС (destroy →
   cleanup R-роль → exit), BACK-выход через mailbox→`sapp_quit`→
   `_exit(0)` проверен (двойное нажатие, тост первой фазы).
5. **Каденс**: choreographer тикает R; present-ack (`SH_WAKE_PRESENT`)
   в конце каждого тика кадра — A читает частоту дисплея как на десктопе.
   Idle: R не реплеит (1-fps-гейт) и ставит `egui_cr_android_skip_swap`
   (MiTV-фликер) — дрейф пикселей в idle = 0 (два скриншота подряд
   идентичны).
6. **Сборочные**: octo (src/egui/cmd/android.cr) больше НЕ передаёт
   `-Dwithout_mt` (он вырезает `Fiber::ExecutionContext`, нужный
   Concurrent-контексту «egui-a»; GL/JNI-аффинность, которую флаг
   лечил, исчезает по построению detached) — вместо него явно
   `-Dexecution_context`; rake-пайплайн unchanged (1.21+ даёт EC по
   умолчанию). Трап со stale-объектами шима (см. ниже) в силе.

Проверено в эмуляторе (test_avd/Pixel 7): `ANDROID_DETACHED_BOOT a_fd=…`
в логе, sg_setup на потоке петли (tid R), атлас-крейте на `egui-a-0`;
рендер живой (скриншот с контентом, тёмная тема); тач доставлен (тап
Info → нативный message box открылся — JNI с A-воркера); Confirm-цикл —
ответ «no» вернулся через sys-кольцо в produce_frame (статус-строка
обновилась); home → SUSPENDED/потеря поверхности → возврат → рендер
продолжается тем же pid; BACK-дабл-пресс → тост → выход; logcat:
ноль «not attached to a looper», ноль `FIBER_MIGRATED`, ноль ANR/FATAL.
Регресс: шим компилируется для Android/macOS(Metal+GL)/iOS, десктопная
сборка hello + loop_guard-спека зелёные, мак-смоук (скриншот+self-quit)
жив. Осталось по критериям: прогон на **устройстве** (Vivo V2320 —
тапы/скролл/ANR-мониторинг руками), IME-набор текста руками и
легаси-фолбэк `EGUI_RENDER_THREAD=0` на устройстве.

## Сборочные ловушки (проверено на своей шкуре)

- Правила сборки шима сверяют mtime только с `.c`, а не с include-
  заголовками: правка `vendor/sokol/sokol_app.h` **не пересобирает**
  `sokol_shim_android.o` ни в octo-пайплайне (stale? в src/egui/cmd/
  android.cr), ни в rake-пайплайне (Rakefile). При любой правке
  заголовка — удалять объекты (`tmp/android/obj/sokol_shim_android.o`
  и build-каталог потребителя).
- ANR-трейсы на Vivo: `/data/anr` читается только через bugreport
  (`adb bugreport`, дампы в `FS/data/anr/` внутри zip).

## Порядок и обоснование

0 → 1 → 2 (все три фазы сделаны; 0 — 2026-12-02, 1 — 2026-12-02
симулятор, 2 — 2026-12-02 эмулятор; хвосты — ручные прогоны на
устройствах). Гард закрывает практический остаток немедленно; iOS дала
обкатанный образец «мобила на инвертированной петле»; Android добавил
только бут NativeActivity и lifecycle.
ALooper-перепривязка из интерим-фикса не удаляется — страховка на случай
любого блокирующего IO на петле до полного перехода и после (legacy
fallback-путь остаётся в коде как режим).
