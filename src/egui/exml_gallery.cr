# EXML gallery vocabulary — теги gallery-набора виджетов стандартной
# библиотеки (Egui::Widgets). `require "egui-cr/src/egui/exml_gallery"`
# регистрирует ГЛОБАЛЬНЫЕ custom-element хендлеры (`widget`-сахар —
# тот же путь расширения, что exml_mobile). Имена тегов и атрибутов
# 1:1 со словарём приложения-оракула ~/gallery (репо заморожен):
# разметка оракула/quick-sync переносится без правок.
#
#   <gallery-grid in="gallery_items"
#                 on_click="gallery_photo_tap"   (долгий тап / пикер)
#                 on_open="gallery_photo_open"   (тап — просмотр)
#                 on_double="gallery_photo_double" (двойной тап — вход
#                 в режим выделения; клик пары не дублирует одиночный)
#                 on_end="gallery_load_more"/>   (конец ленты → дозагрузка)
#   <photo-view in="gallery_items" index="{viewer_index}"
#               on_swipe="photo_swipe"
#               chrome_alpha="{viewer_chrome_alpha}"/>  (0..1 — гашение
#               хрома кинозала: скроллбар гаснет/пропадает, как в оракуле)
#   <selectboxbutton bind="gallery_filter" options="Все|Фото|Видео"
#                    on_change="gallery_filter_change" icon="filter"/>
#   <mobile-select title="Просмотр" value="{settings_view_mode}">
#     …children (обычные <tile>-строки)…
#   </mobile-select>
#
# Бейджи плитки: состояние — колонки строк хоста + реестр
# Egui::Widgets::GridBadge (см. widgets/gallery_grid.cr); разметке
# атрибутов не нужно.
#
# Контракт (как у exml_mobile): `on_*` называет акцию rt.actions;
# `bind` — строковый слот, виджет пишет выбор обратно; `in` — слот
# rows. Индекс события — в слоте «_i» (как у <repeat>).
require "./exml_mobile"
require "./widgets/gallery"

widget "gallery-grid" do |node, ui, ctx, rt, r|
  key = Egui::ExmlMobile.attr_s(node, rt, "in") || "gallery"
  rows = rt.rows[key]? || [] of Hash(String, String)
  act = Egui::ExmlMobile.attr_s(node, rt, "on_click")
  open_act = Egui::ExmlMobile.attr_s(node, rt, "on_open")
  dbl_act = Egui::ExmlMobile.attr_s(node, rt, "on_double")
  end_act = Egui::ExmlMobile.attr_s(node, rt, "on_end")
  grid = Egui::Widgets::GalleryGrid.new(rows, id: node.path)
  ui.add(grid)
  # двойной тап — on_double (вход в режим выделения); клик второй
  # подачи пары не дублирует одиночный. Тап — on_open, без on_open —
  # on_click (как пикер); долгий тап — on_click (выбор). Индекс — в
  # «_i», как у <repeat>.
  if (i = grid.double_index) && (a = dbl_act)
    rt.strings["_i"] = i.to_s
    rt.fire(a)
  end
  if (i = grid.clicked_index) && (a = open_act || act) &&
     i != grid.double_index
    rt.strings["_i"] = i.to_s
    rt.fire(a)
  end
  if (i = grid.long_index) && (a = act)
    rt.strings["_i"] = i.to_s
    rt.fire(a)
  end
  # конец ленты на подходе — on_end (дозагрузка страницы; контроллер
  # сам гасит повторы, пока страница летит или источник исчерпан)
  if grid.near_end && (a = end_act)
    rt.fire(a)
  end
end

# photo-view: вертикальная лента-пейджер (свайп вверх-вниз, как
# камера-ролл); скраб-полосы у пейджера нет — вместо неё вертикальный
# скроллбар FilmScrollbar поверх правой кромки вьюпорта. Скраб и
# свайп идут через одну акцию on_swipe (контракт _i). Строка с видео
# (колонка "video" или расширение) — страница VideoStub, пока
# видео-слой не назначил фабрику Egui::Widgets.add_video_page.
widget "photo-view" do |node, ui, ctx, rt, r|
  key = Egui::ExmlMobile.attr_s(node, rt, "in") || "gallery_items"
  rows = rt.rows[key]? || [] of Hash(String, String)
  sel = (Egui::ExmlMobile.attr_s(node, rt, "index") || "0").to_i
  act = Egui::ExmlMobile.attr_s(node, rt, "on_swipe")
  on_change = act ? ->(i : Int32) {
    rt.strings["_i"] = i.to_s
    rt.fire(act.not_nil!)
  } : nil
  # бейдж «в кэше» на странице просмотра: заказывается атрибутом
  # cache_badge="true" (спрашивает стандартный кэш
  # Egui::Widgets::PreviewCache)
  cache_badge = Egui::ExmlMobile.attr_b(node, rt, "cache_badge", false)
  # предел зума — слот хоста (настройка «Максимальный зум»): страница
  # пересоздаётся каждый кадр, значение живое
  mx = rt.strings["max_zoom"]?.try(&.to_f64?) ||
       Egui::Widgets::PhotoView::DEFAULT_MAX_ZOOM
  pager = ui.pager(rows.size, sel, id: node.path,
           height: {ui.available_height, 1.0}.max,
           scrollbar: false,
           vertical: true,
           on_change: on_change) do |page, i|
    if path = rows[i]?.try &.["path"]?
      # именной id страницы: Memory-ячейки адресуются по нему
      # (photo_view/N — индекс страницы ленты); видео — video_view/N.
      # Признак видео — столбец строки (по имени файла): handle на
      # Android — content:// без расширения
      if rows[i]["video"]? == "true" || Egui::Widgets.video?(path)
        if fn = Egui::Widgets.add_video_page
          fn.call(page, path, "video_view/#{i}")
        else
          page.add(Egui::Widgets::VideoStub.new(path, id: "video_view/#{i}"))
        end
      else
        page.add(Egui::Widgets::PhotoView.new(path, id: "photo_view/#{i}",
          max_zoom: mx, cache_badge: cache_badge))
      end
    end
  end
  # гашение хрома кинозала хоста: слот chrome_alpha="{…}" (числo 0..1,
  # как Gallery::Chrome.alpha оракула) — полоса скроллбара гаснет
  # вместе с шапкой/панелью видео; ~0 — виджет не добавляется вовсе
  # (не рисуется и не хиттестится, драг дорожки спит — свайп у правой
  # кромки уходит пейджеру). Без атрибута — 1.0, полоса всегда видна
  alpha = Egui::ExmlMobile.attr_s(node, rt, "chrome_alpha")
           .try(&.to_f64?) || 1.0
  if rows.size > 1 && alpha > 0.01
    ui.child_ui(pager.rect, Egui::Id.from(node.path, "scrollbar"))
      .add(Egui::Widgets::FilmScrollbar.new(rows.size, sel,
        id: "#{node.path}/scrollbar", on_change: on_change, alpha: alpha))
  end
end

# `<selectboxbutton bind="slot" options="a|b|c" on_change="act" icon="filter"/>`
# — кнопка-фильтр с всплывающим меню (Egui::Widgets::SelectBoxButton):
# bind — текущая строка (виджет пишет выбор в слот), options — «a|b|c»
# (литерал или {slot}-строка), on_change — акция после записи, icon —
# глиф кнопки (по умолчанию lucide filter).
widget "selectboxbutton" do |node, ui, ctx, rt, r|
  ui.add(Egui::ExmlGallery.select_box_button(node, rt))
end

# Сборка Egui::Widgets::SelectBoxButton из узла разметки (bind/
# options/icon/on_change — как у тега <selectboxbutton>): общий для
# standalone-тега и для шапки — <app-bar> хоста может взять его
# ребёнком в слот экшенов (фильтр в навбаре, а не над сеткой).
module Egui::ExmlGallery
  def self.select_box_button(node : Egui::Exml::Node, rt : Egui::Exml::Runtime) : Egui::Widgets::SelectBoxButton
    key = Egui::ExmlMobile.attr_s(node, rt, "bind") || ""
    opts = (Egui::ExmlMobile.attr_s(node, rt, "options") || "")
             .split('|').map(&.strip).reject(&.empty?)
    sb = Egui::Widgets::SelectBoxButton.new(node.path,
      key.empty? ? "" : rt.string(key), opts,
      icon: Egui::Widgets::Icons.attr(node, rt, "icon", fallback: :filter),
      widget_id: node.path)
    on_act = Egui::ExmlMobile.attr_s(node, rt, "on_change")
    sb.on_select do |opt|
      rt.strings[key] = opt unless key.empty?
      rt.fire(on_act.not_nil!) if on_act
    end
    sb
  end
end

# `<mobile-select title value open/>` — экспандер «Mobile Select»:
# заголовок-строка с текущим значением и шевроном, тап разворачивает
# children (обычные <tile>-строки) слайдом, повторный тап сворачивает.
# value — {слот} с текущим выбором (подпись заголовка, обновляет
# контроллер), open="true" — развёрнут по умолчанию. Стиль — класс
# mobile_select в ecss хоста.
widget "mobile-select" do |node, ui, ctx, rt, r|
  title = Egui::ExmlMobile.attr_s(node, rt, "title") || ""
  value = Egui::ExmlMobile.attr_s(node, rt, "value") || ""
  open = Egui::ExmlMobile.attr_b(node, rt, "open", false)
  id = Egui::ExmlMobile.attr_s(node, rt, "id") || node.path
  content = ->(cell : Egui::Ui) { r.render_each(node, cell, ctx, rt) }
  ui.add(Egui::Widgets::MobileSelect.new(title, value, content, id: id,
    default_open: open))
end
