# >M4< Gallery-виджеты в стандартной библиотеке

Порт view-виджетов галереи из `~/gallery` (замороженный оракул —
репо не правим, код переносится копией с адаптацией имён) в
стандартную библиотеку виджетов egui. Цель: quick-sync (и любое
приложение) получает сетку/просмотрщик/селекторы фреймворковыми
тегами без зависимости от `~/gallery`.

Namespace: все ПЕРЕНОСИМЫЕ виджеты живут в `Egui::Widgets::*`
(существующие плоские `Egui::*` не переименовываем — новое правило
для добавлений в стандартную библиотеку, чтобы не путать фреймворковые
`Egui::GalleryGrid` и оракульные `Gallery::GalleryGrid`).

Слой тегов — opt-in `src/egui/exml_gallery.cr`
(`require "egui-cr/src/egui/exml_gallery"`): имена тегов и атрибутов
1:1 со словарём оракула (gallery-grid, photo-view, film-scrollbar,
selectboxbutton, mobile-select), разметка приложений совместима.

Контракт (как у остальной библиотеки): данные — слоты Runtime
(`in`-rows), события — `on_*`-акции через rt.fire, стили —
style_class + style_properties (дефолты в фолбэках, ecss хоста
перекрывает). Контроллер (скан/фильтр/сортировка/выбор) —
app-сторона, в фреймворк не идёт.

Критерии закрытия: probe-пример на новых тегах рендерит сетку,
просмотрщик и селекторы неотличимо от оракула (глаза + скриншоты
рядом); спек на бейдж-слой зелёный; quick-sync может перейти на
теги без ~/gallery в зависимостях (интеграция — план в репо
quick-sync, не здесь).

СТАТУС (дек. 2026): интеграция quick-sync ВЫПОЛНЕНА — require
exml_gallery + src/ui/gallery_controller.cr (порт контроллера
оракула: скан media_page/walk, фильтр/сортировка, режим выделения,
лента просмотра, sync-бейджи из БД); старая локальная галерея
вырезана. Осталась глазная сверка с живым оракулом за
пользователем. Обновления оракула (a67e186/b2fb14a: двойной тап
входа в выделение, диапазон долгим тапом, нижняя панель visible=)
перенесены: double_index/on_double у сетки, chrome_alpha,
bottombar visible в quick-sync.

# {done|feature} >M4-T01< Namespace Egui::Widgets + скелет слоя

Правило namespace (см. шапку) + файлы-скелеты:
`src/egui/widgets/{gallery,gallery_icons,gallery_grid,photo_view,
film_scrollbar,select_box_button,mobile_select}.cr` (gallery.cr —
агрегатор с общими швами: видео-признак, фабрика видео-страницы,
шов PreviewCache, ImgProf), теги — `src/egui/exml_gallery.cr`
(требует `./exml_mobile` и `./widgets/gallery`; НЕ в дефолтном
require egui.cr — слой opt-in, как exml_mobile).

# {done|feature} >M4-T02< Иконный словарь Egui::Widgets::Icons

- depends:
  - >M4-T01<

Порт `Gallery::Icons` (LUCIDE-словарь → `Egui::Icon.from_file(:lucide,
…)` + DRAW/SVG/attr-парсер): имена, нужные перенесённым виджетам
и их icon-атрибутам. Словарь живёт в `Egui::Widgets::Icons`,
дублирует базовый `Egui::Icons` только нужными именами.

# {done|feature} >M4-T03< GalleryGrid + бейдж-слой плитки

- depends:
  - >M4-T01<
  - >M4-T02<

Порт `Gallery::GalleryGrid` (widgets.cr:2669 оригинала): секции
даты + липнущий заголовок, virtualized-рисование (только видимые
клетки), долгий тап (Memory), `near_end` → on_end, cover-кроп
превью, лестница :loading/:failed; двойной тап — double_index +
атрибут on_double (a67e186 оракула: вход в режим выделения, клик
пары не дублирует одиночный). Плюс НОВОЕ — бейдж-слой:

## {todo} >M4-T13< Реестр GridBadge

Состояние бейджа — данные (колонка строки хоста: `"sync" =>
"done"`), вид — реестр `Egui::Widgets::GridBadge.register(ключ,
значение → Spec{icon, corner, tint, size})`. Хост обогащает rows
чем хочет (quick-sync: sync-статус из БД), виджет рисует по
реестру; стек бейджей в одном углу. Сегодняшний хардкод
«кэш-иконка» (Prefs.show_cache_overlay) становится примером
хост-колонки, НЕ встроенным знанием виджета.

## {todo} >M4-T14< Кастомный on_badge

Proc-свойство `(Ui, Rect(cell), row) -> Nil` на классе — аварийный
выход для полностью кастомной отрисовки (markup-уровень — только
колонки+реестр, Proc задаётся из Crystal).

# {done|feature} >M4-T04< Шов PreviewCache для PhotoView

- depends:
  - >M4-T01<

`Egui::Widgets::PreviewCache`-модуль с hook'ами `cached?/generate`
( assignable Proc'и, дефолт false/no-op): фреймворковый виджет не
владеет дисковой политикой, приложение (или полный порт из T11)
подключает реализацию. Полный порт — отдельная задача.

# {done|feature} >M4-T05< PhotoView

- depends:
  - >M4-T01<
  - >M4-T02<
  - >M4-T04<

Порт `Gallery::PhotoView` (widgets.cr:3077): лестница качества
(плитка 256 → экранный бокс → полный кадр), upg-самолечение через
шов T04, зум/пан/щипок/двойной-тап (Memory-соли + анимации),
клавиатура — app-стороной (viewer_key_nav оракула — не виджет).
glog-строки → Egui::Log.

# {done|feature} >M4-T06< FilmScrollbar

- depends:
  - >M4-T01<
  - >M4-T02<

Порт `Gallery::FilmScrollbar` (widgets.cr:3712): 1/N-бегунок,
захват только с бегунка, on_change. Обновление оракула (wip поверх
02b2fe1) перенесено: alpha-параметр (гашение хрома кинозала — цвет
× альфа через fade; ~0 — тег photo-view не добавляет виджет вовсе),
тег получает альфу атрибутом chrome_alpha (политика гашения — хоста,
модуля Chrome в базовом слое нет).

# {done|feature} >M4-T07< SelectBoxButton + MobileSelect

- depends:
  - >M4-T01<
  - >M4-T02<

Порт `Gallery::SelectBoxButton` (widgets.cr:468, popup-меню в
стиле Android context menu) и `Gallery::MobileSelect` (widgets.cr:669,
экспандер-строка со слайдом). Оба — generic mobile-виджеты.

# {done|feature} >M4-T08< Слой тегов exml_gallery.cr

- depends:
  - >M4-T03<
  - >M4-T05<
  - >M4-T06<
  - >M4-T07<

Теги: `gallery-grid in on_click on_open on_end`, `photo-view in
index on_swipe cache_badge` (FilmScrollbar строится внутри photo-view
поверх вьюпорта пейджера, как в оракуле — отдельного тега нет),
`selectboxbutton bind options on_change icon`, `mobile-select title
value open`. Атрибуты/поведение 1:1 с оракулом. Видео-строки ленты:
признак — ext-проверка (VIDEO_EXT без FFmpeg); страница видео — через
назначаемую фабрику `Egui::Widgets.add_video_page=` (слой видео,
T10, ставит её; без неё — заглушка-плёнка).

# {review|feature} >M4-T09< Probe-пример + спеки, сверка с оракулом

- depends:
  - >M4-T08<

`examples/gallery_widgets.cr` + `assets/gallery_widgets.exml` (стили
— inline `<style>`) — store + actions, без painter (AGENTS.md):
сетка из папки (COVER-кроп, секции, долгий тап), бейджи
demo-колонками, просмотр с зумом, селекторы. Спек —
`spec/exml_gallery_spec.cr`, 10 контрактов (тап/долгий тап/_i,
секции, on_end, бейдж-реестр, выбор selectboxbutton, разворот
mobile-select, пейджер photo-view). Скриншоты:
`rake build:dev[gallery_widgets]`, `PAUSE=1 … --screenshot
tmp/x.png` (+ `GALLERY_START=photo|settings`) — корень/просмотр/
настройки сняты. Осталась глазная сверка против живого оракула
(`~/gallery rake run`) — за пользователем (AGENTS.md).
Замечено при порте: bind=-контракт движка (render_custom,
exml.cr) дёргает on_change селектбокса лишний раз на открытии
меню и дважды на выборе — у оракула то же, акции хостов
идемпотентны по конвенции.

# {todo|feature} >M4-T10< Видео-слой opt-in (фаза 2)

- depends:
  - >M4-T08<

Порт `Gallery::VideoView` + видео-контроллера отдельным require-файлом
(FFmpeg/minaudio линкуются только у подключивших): ставит фабрику
`Egui::Widgets.add_video_page=`. Забрать обновления оракула (wip поверх
02b2fe1): Video.open БЕЗ автозапуска (миниатюра-первый кадр, старт —
toggle), двойной тап по кадру (пауза → старт игры, игра → оконный
fullscreen), Chrome-модуль (гашение хрома по простою, старт
воспроизведения гасит сразу — Chrome.frame, window-fullscreen через
SystemPorts::Window) — как app-хелперы видео-слоя.
VideoPlayer пока живёт в examples/video —
требуется решением: поднять в src/ или требовать из examples
(как делает оракул).

# {todo|feature} >M4-T11< PreviewCache: полный порт (фаза 2)

- depends:
  - >M4-T04<

Порт `preview_cache.cr` оригинала как подключаемой реализации шва
T04 (дисковый LRU, sha256-ключ путь|mtime|бокс, JPEG-кодек
images-decode): кандидат на дефолт для приложений.

# {todo|feature} >M4-T12< EXIF-миниатюра + JPEG-декодер в шов кодека

- depends:
  - >M4-T01<

Порт `image_codec_provider.cr` + `exif_thumb.cr` оригинала в шов
`Egui::ImageCodec` (images-decode — уже зависимость egui):
быстрый путь плиток для ВСЕХ приложений фреймворка, не только
галереи.
