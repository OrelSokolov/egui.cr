# Egui::Widgets::SelectBoxButton — selectbox за иконкой-кнопкой, порт
# Android context menu. Порт `Gallery::SelectBoxButton`
# приложения-оракула ~/gallery/src/widgets.cr (репо заморожен).
#
# Кнопка-иконка (funnel по умолчанию); клик раскрывает всплывающее
# меню под ней (clip-reveal 0,18 с): строки-опции с галочкой у
# выбранной, тап выбирает и закрывает. Ширина меню — по самой длинной
# опции; якорь — под кнопкой с зазором (у края — переворачивается
# вверх). Стили — классы selectbox-button / selectbox-menu.item в ecss
# хоста (подсветка hover/active, подсветка выбранной строки).
#
# on_select — коллбэк выбора (сборку из exml-узла делает тег
# <selectboxbutton>, см. exml_gallery.cr: bind/on_change/icon).
class Egui::Widgets::SelectBoxButton
  include Egui::Widget

  ROW_H      = 48.0 # Material list item
  BAND_PAD_X = 4.0  # полоса подсветки утоплена в поверхность меню
  MENU_PAD_Y = 6.0
  TEXT_PAD_X = 16.0
  CHECK_SIZE = 18.0
  CHECK_ZONE = 34.0 # колонка галочки справа (16 + 18)
  MIN_WIDTH  = 112.0
  GAP        = 6.0  # зазор кнопка → меню
  REVEAL     = 0.18

  def initialize(@id : String, @selected : String,
                 @options : Array(String), @icon : Symbol = :filter,
                 widget_id : String? = nil)
    @id_name = widget_id
    @reveal_id = Egui::Id.from("#{@id}/reveal")
  end

  @on_select : (String ->)? = nil
  @button_response : Egui::Response? = nil
  @reveal_id : Egui::Id

  def on_select(&block : String ->) : self
    @on_select = block
    self
  end

  def style_class : String?
    "selectbox-button"
  end

  def style_properties : Array(Egui::StyleProp)
    [Egui::StyleProp.new("background", :color, states: true),
     Egui::StyleProp.new("rounding", :number, fallback: 12.0, min: 0.0),
     Egui::StyleProp.new("size", :number, fallback: 38.0, min: 0.0),
     Egui::StyleProp.new("icon_color", :color),
     Egui::StyleProp.new("icon_size", :number, fallback: 20.0, min: 0.0),
     # ключи строк меню (класс selectbox-menu.item, читаются этим же
     # виджетом в #ui при отрисовке попапа)
     Egui::StyleProp.new("check_color", :color),
     Egui::StyleProp.new("selected_background", :color)]
  end

  def inspector_label : String?
    @selected
  end

  def ui(ui : Egui::Ui) : Egui::Response
    ctx = ui.ctx
    id = resolve_id(ui)
    vars = style_vars(ui, id)
    size = vars.f64("size", 38.0)
    rect = ui.allocate_at_least(Egui::Vec2.new(size, size))
    response = ui.interact(rect, id, Egui::Sense.click)
    @button_response = response

    open = ctx.popup_open?(@id)
    # Тумблер: клик по кнопке при открытом меню закрывает (повторное
    # открытие иначе экранировало бы close-по-клику-мимо в Memory#end_frame)
    if response.clicked?
      open = !open
      open ? ctx.open_popup(@id) : ctx.close_popup(@id)
    end

    # Открытая кнопка держит полосу hover — как appbar-акция под меню
    state = response.active? ? "active" :
            (response.hovered? || open) ? "hover" : nil
    fill = style_vars(ui, id, state).color?("background") ||
           ui.style.visuals.button_fill(response.hovered?, response.active?)
    ui.painter.rect(rect, vars.rounding_px("rounding", rect, 12.0), fill)
    icon_size = vars.f64("icon_size", 20.0)
    Icons.draw(ui, @icon,
      Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.center.x - icon_size / 2.0,
          rect.center.y - icon_size / 2.0),
        Egui::Vec2.new(icon_size, icon_size)),
      vars.color("icon_color", ui.style.visuals.text_color))

    # Раскрытие из кнопки: 0 → 1 при открытии; закрытое меню не
    # рисуется, но значение успевает вернуться к 0 к следующему открытию
    t = if ctx.reduced_motion?
          open ? 1.0 : 0.0
        else
          ctx.animate_value_with_time(@reveal_id, open ? 1.0 : 0.0, REVEAL)
        end

    # Ширина меню — по самой длинной строке (стиль строк — selectbox-menu.item)
    row_vars = style_vars_for(ui, id, "selectbox-menu.item")
    row_style = effective_style(ui, id, row_vars)
    fonts, family, bold = ctx.fonts_for_weight(
      row_style.font_family, row_style.font_weight, false)
    widest = @options.empty? ? 0.0 : @options.max_of do |o|
      fonts.measure(o, row_style.font_size).x
    end
    w = {MIN_WIDTH,
         widest + 2 * BAND_PAD_X + 2 * TEXT_PAD_X + CHECK_ZONE}.max

    # Якорь под кнопкой с зазором (у самого края — переворачивается вверх);
    # expand относится и к x — левый край меню выравниваем по кнопке
    anchor = ctx.dropdown_anchor(@id, rect.expand(GAP))
    anchor = Egui::Pos2.new(rect.left, anchor.y)
    ctx.popup(@id, anchor, width: w, min_width: w,
      pad: Egui::Vec2.new(BAND_PAD_X, MENU_PAD_Y),
      style_class: "selectbox-menu") do |pop|
      font_size = row_style.font_size
      row_h = row_vars.f64("height", ROW_H)
      band_r = row_vars.f64("rounding", 12.0)
      text_c = row_vars.color("text_color", pop.style.visuals.text_color)
      check_c = row_vars.color("check_color", Egui::Color32.rgb(0x4F, 0x46, 0xE5))
      sel_fill = row_vars.color?("selected_background")
      hover_fill = style_vars_for(pop, id, "selectbox-menu.item", "hover")
                     .color?("background") || pop.style.visuals.button_hovered
      avail = pop.available_width
      # видимая часть при clip-reveal — из угла кнопки (вправо-вниз)
      vis_w = avail * t
      vis_h = @options.size * row_h * t
      x0 = pop.cursor.x
      y0 = pop.cursor.y
      @options.each_with_index do |option, i|
        row = Egui::Rect.from_min_size(Egui::Pos2.new(x0, y0 + i * row_h),
          Egui::Vec2.new(avail, row_h))
        cut = vis_h - i * row_h
        next if cut <= 0.0
        pop.min_rect = pop.min_rect.union(Egui::Rect.from_min_size(
          row.min, Egui::Vec2.new({vis_w, 1.0}.max, {cut, row_h}.min)))
        pop.cursor = Egui::Pos2.new(x0, row.bottom)
        # Частично раскрытая строка только рисуется — кадр меню её
        # обрежет, тап по ней не срабатывает
        resp = cut >= row_h ? pop.interact(row, pop.next_widget_id, Egui::Sense.click) : nil
        selected = option == @selected
        if selected && (fill = sel_fill)
          pop.painter.rect(row, band_r, fill)
        elsif resp.try(&.hovered?) && (fill = hover_fill)
          pop.painter.rect(row, band_r, fill)
        end
        pop.painter.text(Egui::Pos2.new(row.left + TEXT_PAD_X, row.center.y),
          option, font_size, text_c, family: family, bold: bold)
        if selected
          Icons.draw(pop, :check,
            Egui::Rect.from_min_size(
              Egui::Pos2.new(row.right - TEXT_PAD_X - CHECK_SIZE,
                row.center.y - CHECK_SIZE / 2.0),
              Egui::Vec2.new(CHECK_SIZE, CHECK_SIZE)), check_c)
        end
        if resp.try(&.clicked?)
          @selected = option
          @on_select.try &.call(option)
          ctx.close_popup(@id)
        end
      end
    end
    response
  end
end
