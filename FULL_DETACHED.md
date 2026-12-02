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
| iOS | легаси: `g_frame` на root-файбере main внутри `UIApplicationMain` | та же гонка, фейл-мода — нарушения «UIKit только с main» (краши/ассерты); исключена из detached в src/egui/driver/sokol.cr:1849 |
| Android | легаси всегда (sapp_run = no-op, петлю создаёт `ANativeActivity_onCreate`) | фатально, ANR — **закрыто интерим-фиксом** (см. ниже) |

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

## Фаза 0 — фрейм-гард (часы; закрывает остаток сразу везде)

Механический запрет блокирующего Crystal-IO на петлевом файбере — тот же
принцип, что у «no DB queries in view» в Rails. Флаг «я в петле» ставится
на входе C-колбэков (sh_init/sh_frame/sh_event и R-реплей-путь macOS);
обвязка в точке прохода IO (событийный слой шедулера: путь
`Scheduler#syscall`) кидает исключение «blocking IO on loop fiber» в
debug-сборках. Любой будущий залёт (в т.ч. в колбэках AppKit на macOS и
бут-миграция на iOS) ловится сразу, а не ANR-ом/крашем на устройстве.

Критерий: спека/проба, дёргающая File.read из update → исключение;
обычный прогон приложения на macOS + Android — зелёный.

## Фаза 1 — iOS detached (дни; следующий шаг)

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

0 → 1 → 2. Гард закрывает практический остаток немедленно; iOS даёт
обкатанный образец «мобила на инвертированной петле» без самой хрупкой
части (бут NativeActivity); Android добавляет только её и lifecycle.
ALooper-перепривязка из интерим-фикса не удаляется — страховка на случай
любого блокирующего IO на петле до полного перехода и после (legacy
fallback-путь остаётся в коде как режим).
