# Egui::Widgets::MobileSelect — «Mobile Select»: мобильный
# экспандер-список для выбора из малого числа вариантов (меньше
# десяти — поиск не нужен). Порт `Gallery::MobileSelect`
# приложения-оракула ~/gallery/src/widgets.cr (репо заморожен).
#
# Закрытое состояние — строка-заголовок как list-tile (титул +
# текущее значение + шеврон, закрыт — вниз); тап разворачивает под
# заголовком пункты (children — обычные <tile>-строки) слайдом 0,2 с,
# шеврон доворачивается вверх, повторный тап сворачивает. Это НЕ
# popup (в отличие от SelectBoxButton): пункты выезжают в потоке
# страницы, сдвигая контент под собой — порт Android expansion panel.
#
# Состояние — системное (Memory, ключ id виджета): переживает кадры и
# уход со страницы, приложение его не держит; в стор рендер НЕ пишет
# (флип слота каждым кадром держал бы вечный repaint). Высота пунктов
# меряется в первом развёрнутом кадре под нулевым клипом (паттерн
# Egui::Expander): иначе первый тап мигнул бы полным списком один
# кадр — анимация значений движка возвращает цель сразу, когда замера
# ещё нет.
class Egui::Widgets::MobileSelect
  include Egui::Widget

  REVEAL = 0.2 # слайд разворота, как у Egui::Expander

  def initialize(@title : String, @value : String,
                 @content : Egui::Ui ->, id : String? = nil,
                 @default_open : Bool = false)
    @id_name = id
  end

  def style_class : String?
    "mobile_select"
  end

  def style_properties : Array(Egui::StyleProp)
    [Egui::StyleProp.new("title_color", :color),
     Egui::StyleProp.new("value_color", :color),
     Egui::StyleProp.new("font_size", :number, min: 0.0),
     Egui::StyleProp.new("value_font_size", :number, min: 0.0),
     Egui::StyleProp.new("font_family", :string),
     Egui::StyleProp.new("font_weight", :weight),
     Egui::StyleProp.new("side_padding", :number, min: 0.0),
     Egui::StyleProp.new("height", :number, min: 0.0),
     Egui::StyleProp.new("rounding", :number, min: 0.0),
     Egui::StyleProp.new("chevron_color", :color),
     Egui::StyleProp.new("chevron_size", :number, min: 0.0),
     Egui::StyleProp.new("divider_color", :color)]
  end

  def inspector_label : String?
    @title
  end

  def ui(ui : Egui::Ui) : Egui::Response
    ctx = ui.ctx
    id = resolve_id(ui)
    vars = style_vars(ui, id)
    style = effective_style(ui, id)
    visuals = style.visuals

    memory = ctx.memory
    height_id = id.child(0xB001_u64)
    anim_id = id.child(0xB002_u64)
    body_id = id.child(0xB003_u64)
    # ключи без собственного interact помечаются руками — иначе
    # end-frame pruning их сотрёт (см. Egui::Expander)
    memory.use_id(height_id)

    open = memory.data.get_bool(id, @default_open)
    stored_h = memory.data.get_f64(height_id, 0.0)

    # первый разворот без замера: пункты меряются под нулевым клипом,
    # слайд стартует со следующего кадра; reduced_motion — сразу
    measuring = open && stored_h <= 0.0
    amount = if ctx.reduced_motion?
               open ? 1.0 : 0.0
             elsif measuring
               ctx.animate_value_with_time(anim_id, 0.0, 0.0)
               ctx.request_repaint
               0.0
             else
               ctx.animate_value_with_time(anim_id, open ? 1.0 : 0.0, REVEAL)
             end

    # ── строка-заголовок (метрики list_tile: full-bleed строка) ──
    font_size = vars.f64("font_size", style.font_size)
    value_size = vars.f64("value_font_size", font_size - 2.0)
    fonts, family, bold = ctx.fonts_for_weight(
      style.font_family, style.font_weight, false)
    pad = vars.f64("side_padding", 16.0)
    row_r = vars.f64("rounding", 12.0)
    chev = vars.f64("chevron_size", 18.0)

    # line-height 1.45, как у tile: титул + строка значения
    title_h = font_size * 1.45
    value_h = @value.empty? ? 0.0 : value_size * 1.45
    text_h = title_h + value_h
    floor = vars.f64("height", @value.empty? ? 48.0 : 60.0)
    h = {floor, text_h + 22.0}.max
    rect = ui.allocate_at_least(Egui::Vec2.new(ui.available_width, h))
    rect = Egui::Rect.from_min_size(rect.min,
      Egui::Vec2.new(ui.available_width, rect.height))
    response = ui.interact(rect, id, Egui::Sense.click)

    if response.clicked?
      open = !open
      memory.data.set_bool(id, open)
      response.mark_changed
      ctx.request_repaint
    end

    # подсветка нажатия — как у tile: скруглённая, во всю ширину
    bg = vars.color?("background")
    if bg
      ui.painter.rect(rect, row_r, bg)
    elsif response.active?
      ui.painter.rect(rect, row_r, visuals.button_fill(true, false))
    end

    # шеврон: правый край строки, до него усекаются титул/значение
    chev_rect = Egui::Rect.from_min_size(
      Egui::Pos2.new(rect.right - pad - chev, rect.center.y - chev / 2.0),
      Egui::Vec2.new(chev, chev))
    text_right = chev_rect.min.x - 8.0

    text_top = rect.center.y - text_h / 2.0
    x = rect.left + pad
    tc = vars.color("title_color", visuals.text_color)
    ui.painter.text(Egui::Pos2.new(x, text_top + title_h / 2.0),
      fonts.fit(@title, font_size, text_right - x), font_size, tc,
      family: family, bold: bold)
    unless @value.empty?
      vc = vars.color("value_color", visuals.text_color)
      ui.painter.text(Egui::Pos2.new(x, text_top + title_h + value_h / 2.0),
        fonts.fit(@value, value_size, text_right - x), value_size, vc,
        family: family)
    end

    # шеврон разворачивается вместе со слайдом: вниз → вверх
    draw_chevron(ui.painter, chev_rect, amount * Math::PI,
      vars.color("chevron_color", visuals.text_color))

    # hairline под заголовком — граница с развёрнутым списком
    if amount > 0.001
      ui.painter.rect(Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.left, rect.bottom),
        Egui::Vec2.new(rect.width, 1.0)), 0.0,
        vars.color("divider_color", Egui::Color32.rgb(0xF0, 0xF1, 0xF5)))
    end

    # ── разворот: пункты раскладываются без границ, клип — окно ──
    if amount > 0.001 || measuring
      content_top = rect.bottom
      reveal = stored_h * amount
      body = ui.child_ui(
        Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.left, content_top),
          Egui::Vec2.new(rect.width, 1e6)), id: body_id)
      saved_clip = ui.painter.clip
      clip = Egui::Rect.new(
        Egui::Pos2.new({saved_clip.min.x, body.max_rect.min.x}.max,
          {saved_clip.min.y, content_top}.max),
        Egui::Pos2.new({saved_clip.max.x, body.max_rect.max.x}.min,
          {saved_clip.max.y, content_top + reveal}.min))
      ui.painter.clip = clip
      body.clip = clip
      @content.call(body)
      ui.painter.clip = saved_clip
      memory.data.set_f64(height_id, body.min_rect.height)

      # поток advancing только revealed-срезом: следующий блок едет
      # вместе с анимацией, а не прыгает в конечную позицию
      ui.min_rect = ui.min_rect.union(Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.left, content_top),
        Egui::Vec2.new(rect.width, reveal)))
      ui.cursor = Egui::Pos2.new(ui.max_rect.min.x, content_top + reveal)
    end

    response
  end

  # Шеврон Lucide chevron-down («m6 9 6 6 6-6» на сетке 24×24),
  # повёрнутый вокруг центра на angle: 0 — вниз (закрыт), π — вверх
  # (развёрнут). Скруглённые концы точками, как у polyline-глифов Icons.
  private def draw_chevron(painter : Egui::Painter, rect : Egui::Rect,
                           angle : Float64, color : Egui::Color32) : Nil
    scale = {rect.width, rect.height}.min / 24.0
    cx, cy = rect.center.x, rect.center.y
    s = Math.sin(angle)
    c = Math.cos(angle)
    pts = [{6.0, 9.0}, {12.0, 15.0}, {18.0, 9.0}].map do |x, y|
      dx = (x - 12.0) * scale
      dy = (y - 12.0) * scale
      Egui::Pos2.new(cx + dx * c - dy * s, cy + dx * s + dy * c)
    end
    w = {2.0 * scale, 1.0}.max
    (1...pts.size).each { |i| painter.line(pts[i - 1], pts[i], w, color) }
    r = w / 2.0
    pts.each { |p| painter.circle_filled(p, r, color) }
  end
end
