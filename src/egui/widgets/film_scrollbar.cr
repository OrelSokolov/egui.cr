# Egui::Widgets::FilmScrollbar — вертикальный скроллбар ленты
# просмотрщика. Порт `Gallery::FilmScrollbar` приложения-оракула
# ~/gallery/src/widgets.cr (репо заморожен).
#
# Тонкая дорожка у правой кромки вьюпорта пейджера, бегунок — 1/N
# её высоты на текущей странице (N — число снимков; на длинных лентах,
# где 1/N меньше пикселя, — не короче THUMB_MIN). Рисуется ПОВЕРХ
# пейджера: child_ui на rect его вьюпорта, страницы уже
# зарегистрированы — topmost-хиттест отдаёт драг дорожке. Захват —
# полоса шире дорожки (палец); перетаскивание бегунка листает ленту
# через on_change — тот же канал, что свайп. Драг начинается только НА
# бегунке (тянем за него, движение относительное): тап/драг по пустой
# дорожке мгновенного переброса страницы не делает.
#
# alpha — гашение хрома кинозала хоста: множится в альфа-канал цветов
# (полоса гаснет вместе с шапкой/панелью); ~0 — тег photo-view не
# добавляет виджет вовсе (не рисуется и не хиттестится). Скин — класс
# film_scrollbar в ecss хоста.
class Egui::Widgets::FilmScrollbar
  include Egui::Widget

  THUMB_MIN = 36.0

  def initialize(@pages : Int32, @page : Int32, id : String? = nil,
                 @on_change : (Int32 ->)? = nil,
                 @alpha : Float64 = 1.0)
    @id_name = id
  end

  def style_class : String?
    "film_scrollbar"
  end

  def style_properties : Array(Egui::StyleProp)
    [Egui::StyleProp.new("track", :color),
     Egui::StyleProp.new("fill", :color),
     Egui::StyleProp.new("width", :number, min: 0.0),
     Egui::StyleProp.new("hit_width", :number, min: 0.0),
     Egui::StyleProp.new("margin", :number, min: 0.0)]
  end

  def inspector_label : String?
    "#{@page + 1}/#{@pages}"
  end

  def ui(ui : Egui::Ui) : Egui::Response
    id = resolve_id(ui)
    vars = style_vars(ui, id)
    rect = ui.allocate_at_least(Egui::Vec2.new(ui.available_width,
      {ui.available_height, 1.0}.max))
    return ui.interact(rect, id, Egui::Sense.none) if @pages < 2
    w = vars.f64("width", 3.0)
    m = vars.f64("margin", 8.0)
    hit_w = vars.f64("hit_width", 24.0)
    track = Egui::Rect.from_min_size(
      Egui::Pos2.new(rect.max.x - m - w, rect.min.y + m),
      Egui::Vec2.new(w, {rect.height - m * 2.0, 1.0}.max))
    # бегунок — 1/N дорожки, но не короче THUMB_MIN (и не длиннее дорожки)
    thumb_h = {track.height / @pages, {THUMB_MIN, track.height}.min}.max
    room = track.height - thumb_h
    hit = Egui::Rect.from_min_size(
      Egui::Pos2.new(rect.max.x - hit_w, track.min.y),
      Egui::Vec2.new(hit_w, track.height))
    resp = ui.interact(hit, id, Egui::Sense.drag)
    frac = @page.clamp(0, @pages - 1).to_f64 / (@pages - 1)
    thumb_y = track.min.y + room * frac
    # тянем ТОЛЬКО за бегунок: драг включается с пресса на бегунке,
    # признак захвата — ячейка IdTypeMap (виджет пересоздаётся каждый
    # кадр, жест живёт много кадров)
    grabbed = ui.ctx.memory.data.get_bool(id, false)
    if resp.drag_started? && (pos = ui.ctx.input.pointer_pos)
      # на кадре старта drag_delta бэкфиллена до press-точки
      press_y = (pos - resp.drag_delta).y
      grabbed = press_y >= thumb_y && press_y <= thumb_y + thumb_h
      ui.ctx.memory.data.set_bool(id, grabbed)
    end
    ui.ctx.memory.data.set_bool(id, false) if resp.drag_stopped?
    if resp.dragged? && grabbed && room > 0.0
      # относительное управление: бегунок не прыгает под палец,
      # страница — по его положению на дорожке
      frac = (frac + resp.drag_delta.y / room).clamp(0.0, 1.0)
      page = (frac * (@pages - 1)).round.to_i
      if page != @page
        @page = page
        @on_change.try &.call(page)
        ui.ctx.request_repaint
      end
    end
    ui.painter.rect(track, w / 2.0,
      fade(vars.color("track", Egui::Color32.new(0x3A, 0x41, 0x55, 0xFF))))
    ui.painter.rect(
      Egui::Rect.from_min_size(
        Egui::Pos2.new(track.min.x, track.min.y + room * frac),
        Egui::Vec2.new(w, thumb_h)),
      w / 2.0, fade(vars.color("fill", Egui::Color32.new(0xC7, 0xCB, 0xD6, 0xFF))))
    resp
  end

  # альфа хрома кинозала в альфа-канал цвета (гашение вместе с шапкой)
  private def fade(c : Egui::Color32) : Egui::Color32
    return c if @alpha >= 1.0
    Egui::Color32.new(c.r, c.g, c.b,
      (c.a.to_f64 * @alpha).round.clamp(0.0, 255.0).to_u8)
  end
end
