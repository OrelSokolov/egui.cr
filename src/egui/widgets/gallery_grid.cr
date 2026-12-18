# Egui::Widgets::GalleryGrid — сетка квадратных плиток галереи.
# Порт `Gallery::GalleryGrid` приложения-оракула ~/gallery/src/widgets.cr
# (репо заморожен): секции дат с липнущим заголовком, virtualized-
# рисование (только видимые клетки: сетка из тысячи плиток стоит
# O(visible) на кадр), долгий тап (Memory), near_end → on_end.
#
# Две разновидности строк:
#  * каркас (fill/selected) — градиентные заглушки макетов;
#  * галерея (path/sel/video/sect) — превью через офреймовый лоадер
#    движка (ctx.load_image_async: scaled-декод под бокс плитки).
#    Сабмит — только для видимых клеток (rect ∩ clip): превью
#    догружаются по мере прокрутки. :loading — дуга-спиннер, :failed —
#    фото-глиф (кэш лоадера, без ретрая). Выбор — индиго-вуаль +
#    галочка.
#
# БЕЙДЖ-СЛОЙ (новое против оракула): состояние бейджа — данные строки
# (колонка-ключ: "sync" => "done"), вид — реестр GridBadge. Хост
# обогащает rows чем хочет (quick-sync: sync-статус из БД), сетка
# рисует по реестру; встроенных бейджей нет — «кэш-иконка» оракула и
# sync-статусы заказываются колонками. Полностью кастомная отрисовка —
# Proc-свойство on_badge (задаётся из Crystal, не из разметки).
#
# Тап по плитке — on_open (просмотр фото), двойной тап — on_double
# (вход в режим выделения; клик второй подачи пары НЕ повторяет
# одиночный — иначе первый тап пары открыл бы просмотр), долгий тап —
# on_click (выбор; Memory гасит отпускной клик, как у <tile>). Без
# on_open тап зовёт on_click — поведение пикера. Индекс события — в
# «_i» (кладёт тег, см. exml_gallery.cr).
class Egui::Widgets::GalleryGrid
  include Egui::Widget

  # бокс scaled-декода превью (длинная сторона; лоадер не тащит
  # полный кадр 48 Мп ради плитки ~100px)
  THUMB_MAX = 256
  # миниатюру видео отдаёт ОС (Android MediaStore loadThumbnail, macOS
  # QuickLook, Windows thumbcache — Storage.video_thumbnail_bytes?) —
  # тогда лоадеру отдаём путь файла с thumb_only; там, где ОС не даёт
  # (Linux), превью видео нет: одна плёнка-заглушка
  OS_VIDEO_THUMB = {{ flag?(:android) || flag?(:darwin) || flag?(:win32) }}

  def initialize(@rows : Array(Hash(String, String)), id : String? = nil)
    @id_name = id
    @clicked_index = nil
    @double_index = nil
    @long_index = nil
    @on_badge = nil
  end

  # Индекс ячейки, по которой тапнули в этом кадре.
  getter clicked_index : Int32?

  # Индекс ячейки с ДВОЙНЫМ тапом в этом кадре — вторая подача пары
  # (Memory#click_count == 2), подавляет одиночный клик этой ячейки.
  # Вход в режим выделения (on_double у тега) — жест нативных галерей.
  getter double_index : Int32?

  # Индекс ячейки, по которой сработал ДОЛГИЙ тап в этом кадре.
  getter long_index : Int32?

  # Прокрутка подошла к концу ленты: низ сетки — ближе двух строк к
  # низу вьюпорта (плитки последней строки на подходе). Обвязка зовёт
  # on_end — контроллер дозагружает следующую страницу.
  getter near_end : Bool = false

  # Кастомная отрисовка поверх клетки (после встроенных бейджей):
  # аварийный выход для хостов, которым не хватает реестра GridBadge.
  # (Ui, Rect клетки, row) — каждый кадр для каждой видимой клетки.
  def on_badge(&block : Egui::Ui, Egui::Rect,
               Hash(String, String) -> Nil) : self
    @on_badge = block
    self
  end

  def style_class : String?
    # дефис, как в ecss-селекторе gallery-grid (как selectbox-button):
    # иначе правило стиля не доходит до виджета — vars берут фолбэки
    "gallery-grid"
  end

  def style_properties : Array(Egui::StyleProp)
    [Egui::StyleProp.new("cols", :number, min: 1.0),
     Egui::StyleProp.new("gap", :number, min: 0.0),
     Egui::StyleProp.new("rounding", :number, min: 0.0),
     Egui::StyleProp.new("icon_color", :color),
     # заголовок секции даты (строки с колонкой sect)
     Egui::StyleProp.new("header_h", :number, min: 0.0),
     Egui::StyleProp.new("header_font_size", :number, min: 1.0),
     Egui::StyleProp.new("header_color", :color),
     Egui::StyleProp.new("header_bg", :color)]
  end

  def inspector_label : String?
    "#{@rows.size} фото"
  end

  def ui(ui : Egui::Ui) : Egui::Response
    id = resolve_id(ui)
    vars = style_vars(ui, id)
    cols = {vars.f64("cols", 4.0).round.to_i, 1}.max
    gap = vars.f64("gap", 5.0)
    rounding = vars.f64("rounding", 10.0)
    w = ui.available_width
    cell = ((w - (cols - 1) * gap) / cols).floor
    # Секции дат (колонка sect хоста): каждая строка несёт ключ
    # секции, заголовок встаёт перед первым элементом секции — с новой
    # строки сетки (как ленты нативных галерей). Строки идут в порядке
    # порта (хронология «Свежие»), ключ меняется только на границе.
    # Раскладка — два прохода по строкам со счётчиками (строка сетки,
    # секция), y — формулой: без аллокаций, сетка пересоздаётся каждым
    # кадром. Строк без sect — плоская сетка, как раньше (nsec = 0).
    grouped = !@rows.empty? && @rows[0].has_key?("sect")
    header_h = grouped ? vars.f64("header_h", 30.0) : 0.0
    if grouped
      # первый проход — высота виджета: число строк сетки и секций
      ln = 0
      col = 0
      nsec = 0
      prev = ""
      @rows.each do |row|
        if (row["sect"]? || "") != prev
          if col > 0
            ln += 1
            col = 0
          end
          nsec += 1
          prev = row["sect"]? || ""
        end
        col += 1
        if col == cols
          ln += 1
          col = 0
        end
      end
      ln += 1 if col > 0
      total_h = ln.zero? ? 0.0 : ln * cell + (ln - 1) * gap + nsec * header_h
    else
      lines = @rows.empty? ? 0 : ((@rows.size - 1) // cols) + 1
      total_h = lines.zero? ? 0.0 : lines * cell + (lines - 1) * gap
    end
    rect = ui.allocate_at_least(Egui::Vec2.new(w, {total_h, 1.0}.max))
    clicked = nil
    dbl_i = nil
    long_i = nil
    # долгий тап: Memory зажигает флаг в кадре срабатывания (клик при
    # этом гасится — @long_press_done), позиция ищет ячейку
    mem = ui.ctx.memory
    lp_pos = mem.long_press_fired? ? mem.long_press_pos : nil
    # липнущий заголовок: последняя секция, начавшаяся не ниже верха
    # клипа (её собственный заголовок ушёл вверх или стоит на месте)
    clip_top = ui.clip.min.y
    sticky = nil
    ln = 0
    col = 0
    nsec = 0
    prev = ""
    @rows.each_with_index do |row, i|
      if grouped && (sect = row["sect"]? || "") != prev
        if col > 0
          ln += 1
          col = 0
        end
        head_top = rect.min.y + ln * (cell + gap) + nsec * header_h
        if (label = row["sect_label"]?) && !label.empty?
          head = Egui::Rect.from_min_size(
            Egui::Pos2.new(rect.min.x, head_top), Egui::Vec2.new(w, header_h))
          draw_sect_header(ui, head, label, vars) if head.intersects?(ui.clip)
          sticky = {head_top, label} if head_top <= clip_top
        end
        nsec += 1
        prev = sect
      end
      col_idx = col
      cell_rect = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.min.x + col_idx * (cell + gap),
          rect.min.y + ln * (cell + gap) + nsec * header_h),
        Egui::Vec2.new(cell, cell))
      col += 1
      if col == cols
        col = 0
        ln += 1
      end
      # вне вьюпорта — ни рисования, ни интеракции: рамка прокрутки
      # ниже сгиба не стоит ничего (счётчики выше — строка учтена)
      next unless cell_rect.intersects?(ui.clip)
      if (path = row["path"]?) && !path.empty?
        draw_photo_cell(ui, cell_rect, row, path, row["sel"]? == "true",
                        row["video"]? == "true" || Egui::Widgets.video?(path),
                        rounding, vars)
      else
        draw_mock_cell(ui, cell_rect, row, rounding, vars)
      end
      resp = ui.interact(cell_rect, id.child(i.to_u64), Egui::Sense.click)
      clicked = i if resp.clicked?
      dbl_i = i if resp.double_clicked?
      long_i = i if lp_pos && cell_rect.contains?(lp_pos)
    end
    # липнущий заголовок — ПОСЛЕ плиток: строка, пересекающая верх клипа,
    # рисуется позже и закрасила бы его. Ровно на месте собственного
    # заголовка секции (head_top == clip_top) второй раз не рисуем.
    if (s = sticky) && s[0] < clip_top && clip_top + header_h <= rect.max.y
      head = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.min.x, clip_top), Egui::Vec2.new(w, header_h))
      draw_sect_header(ui, head, s[1], vars)
    end
    @clicked_index = clicked
    @double_index = dbl_i
    @long_index = long_i
    @near_end = !@rows.empty? && rect.max.y <= ui.clip.max.y + cell * 2.0
    ui.interact(rect, id, Egui::Sense.none)
  end

  # Заголовок секции даты («Октябрь 2026»): подложка цвета экрана —
  # непрозрачная, липнущий экземпляр закрывает собой плитки; подпись —
  # слева, по центру полосы.
  private def draw_sect_header(ui : Egui::Ui, rect : Egui::Rect,
                               label : String, vars) : Nil
    visuals = ui.style.visuals
    family = vars.str?("font_family")
    ui.painter.rect(rect, 0.0, vars.color("header_bg", visuals.panel_fill))
    ui.painter.text(Egui::Pos2.new(rect.min.x + 2.0, rect.center.y), label,
      vars.f64("header_font_size", 13.5), vars.color("header_color", visuals.text_color),
      family: family, max_width: rect.width - 4.0)
  end

  # ── плитка реальной галереи: офреймовое превью лоадера ────────────
  #
  # mtime в строке не участвует: лоадер кэширует по handle, невалидация
  # по mtime — известное упрощение (файл, изменённый в живой сессии,
  # покажет старое превью до перезапуска; как в folder_gallery движка).
  # Кэш не «навсегда»: невидимые плитки выселяются лоадером по TTL
  # (ctx.async_image_ttl, см. image_loader.cr), возврат в зону —
  # передекод через дешёвые пути (OS-миниатюра/EXIF).
  private def draw_photo_cell(ui : Egui::Ui, rect : Egui::Rect,
                              row : Hash(String, String),
                              path : String, sel : Bool, video : Bool,
                              rounding : Float64, vars) : Nil
    ctx = ui.ctx
    painter = ui.painter
    # фон-плитка: серый (пусто) / индиго-оттенок (выбрано) / тёмный
    # (видео — как в нативных галереях) — виден, пока летит декод, и
    # у заглушки
    painter.rect(rect, rounding,
      sel ? Egui::Color32.rgb(0xC7, 0xD2, 0xFE)
          : video ? Egui::Color32.rgb(0x1F, 0x29, 0x37)
                  : Egui::Color32.rgb(0xE5, 0xE7, 0xEB))

    # видео: превью — только OS-миниатюра (thumb_only: без неё джоб
    # падает, файл лоадеру не читается — декод видео как картинки всё
    # равно падает, а мегабайты читались бы целиком); где ОС миниатюру
    # не даёт — путь лоадеру не отдаём вовсе
    tex = if video && !OS_VIDEO_THUMB
            0_u64
          elsif video
            ctx.load_image_async(path, THUMB_MAX, THUMB_MAX, thumb_only: true)
          else
            ctx.load_image_async(path, THUMB_MAX, THUMB_MAX)
          end
    # ловец моргания: переход «текстура была → исчезла» (белая вспышка
    # клетки = кадр без текстуры) — в журнал, с состоянием слота
    unless video
      Egui::Widgets::ImgProf.track_blank("grid", path, tex,
        ctx.async_image_state(path, THUMB_MAX, THUMB_MAX))
    end
    if tex > 0 && (sz = ctx.async_image_size(path, THUMB_MAX, THUMB_MAX))
      # COVER-кроп в квадрат клетки, как сетки нативных галерей: фото
      # заполняет клетку целиком, излишек срезается в uv (центровой
      # кроп — приём движкового <img fit="cover">). Скругление углов —
      # clip-скобка (clip_mark/clip_apply): фон и превью режутся одной
      # дугой, фото не вылезает за рамку на углах.
      scale = {rect.width / sz.x, rect.height / sz.y}.max
      vw = rect.width / scale
      vh = rect.height / scale
      uv = Egui::Rect.from_min_size(
        Egui::Pos2.new((sz.x - vw) / 2.0 / sz.x, (sz.y - vh) / 2.0 / sz.y),
        Egui::Vec2.new(vw / sz.x, vh / sz.y))
      mark = rounding > 0.0 ? painter.clip_mark : nil
      painter.image(rect, tex, uv,
        tint: Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xFF))
      if mark
        painter.clip_apply(mark, rect,
          Egui::CornerRadii.new(rounding, rounding, rounding, rounding))
      end
      if video
        # бейдж «это видео»: полупрозрачный круг с глифом play по центру
        painter.circle_filled(rect.center, 18.0,
          Egui::Color32.new(0x00, 0x00, 0x00, 0x80))
        Icons.draw(ui, :play,
          Egui::Rect.from_min_size(
            Egui::Pos2.new(rect.center.x - 10.0, rect.center.y - 10.0),
            Egui::Vec2.new(20.0, 20.0)),
          Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xFF))
      end
    elsif ctx.async_image_state(path, THUMB_MAX, THUMB_MAX) == :loading
      # декод летит в пуле: лёгкий тинт + дуга-спиннер 3 об/с (как
      # Egui::Spinner); пока летят джобы, кадры качает repaint
      painter.rect(rect, rounding, Egui::Color32.rgb(0xEE, 0xF2, 0xFF))
      tau = 2.0 * Math::PI
      angle = (ctx.input.time * tau / 3.0) % tau
      radius = {rect.width * 0.16, 22.0}.min
      painter.arc(rect.center, radius, angle, angle + tau * 0.3, 3.0,
        Egui::Color32.rgb(0x4F, 0x46, 0xE5))
      ctx.request_repaint
    else
      # заглушка: фото-глиф (не декодируется — :failed, кэш без ретрая);
      # видео без миниатюры — глиф-плёнка на тёмной плитке
      glyph = video ? :film : :image
      Icons.draw(ui, glyph,
        Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.center.x - 14.0, rect.center.y - 14.0),
          Egui::Vec2.new(28.0, 28.0)),
        Egui::Color32.rgb(0x9C, 0xA3, 0xAF))
    end

    if sel
      # затемнение поверх клетки + галочка в углу (плитки макета 09-gallery)
      painter.rect(rect, rounding, Egui::Color32.new(0x1E, 0x1B, 0x4B, 0x38))
      badge = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.max.x - 24.0, rect.min.y + 6.0),
        Egui::Vec2.new(18.0, 18.0))
      painter.rect(badge, 9.0, Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xE6))
      Icons.draw(ui, :check,
        Egui::Rect.from_min_size(Egui::Pos2.new(badge.min.x + 3.0,
          badge.min.y + 3.0), Egui::Vec2.new(12.0, 12.0)),
        Egui::Color32.rgb(0x4F, 0x46, 0xE5))
    end

    # бейджи строки (реестр GridBadge) + кастом хоста
    draw_badges(ui, rect, row)
  end

  # ── плитка каркаса: градиентная заглушка макета ───────────────────

  private def draw_mock_cell(ui : Egui::Ui, rect : Egui::Rect,
                              row : Hash(String, String), rounding : Float64,
                              vars) : Nil
    fill = Egui::Exml.parse_box_color(row["fill"]?) ||
           Egui::Color32.rgb(0xEE, 0xF1, 0xF7)
    if (grad = fill.as?(Egui::Gradient))
      ui.painter.rect(rect, rounding, nil, gradient: grad)
    else
      ui.painter.rect(rect, rounding, fill.as?(Egui::Color32))
    end
    # иконка image по центру (svg opacity .55 на цвете .85)
    Icons.draw(ui, :image,
      Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.center.x - 10.0, rect.center.y - 10.0),
        Egui::Vec2.new(20.0, 20.0)),
      vars.color("icon_color", Egui::Color32.new(0xFF, 0xFF, 0xFF, 0x77)))
    selected = row["selected"]? == "true"
    if selected
      # .thumb.sel::before — сплошная индиго-вуаль .38
      ui.painter.rect(rect, rounding, Egui::Color32.new(0x4F, 0x46, 0xE5, 0x61))
      pick = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.max.x - 28.0, rect.min.y + 6.0),
        Egui::Vec2.new(22.0, 22.0))
      ui.painter.rect(pick, 11.0, Egui::Color32.rgb(0x4F, 0x46, 0xE5))
      Icons.draw(ui, :check,
        Egui::Rect.from_min_size(
          Egui::Pos2.new(pick.center.x - 6.5, pick.center.y - 6.5),
          Egui::Vec2.new(13.0, 13.0)), Egui::Color32.rgb(0xFF, 0xFF, 0xFF))
    end

    # бейджи строки (реестр GridBadge) + кастом хоста
    draw_badges(ui, rect, row)
  end

  # Бейджи клетки: колонки строки по ключам реестра GridBadge; стек в
  # одном углу растёт от края (левые — вправо, правые — влево), каждый
  # на своей полупрозрачной пилюле. Порядок — порядок регистрации
  # ключей в реестре. Завершает кастомный on_badge хоста.
  private def draw_badges(ui : Egui::Ui, rect : Egui::Rect,
                          row : Hash(String, String)) : Nil
    stack = {bottom_left: 0.0, bottom_right: 0.0,
             top_left: 0.0, top_right: 0.0}
    GridBadge::REGISTRY.each do |key, variants|
      next unless (val = row[key]?)
      next unless (spec = variants[val]?)
      pad = 3.0
      size = spec.size
      case spec.corner
      when :bottom_left
        x = rect.min.x + pad + stack[:bottom_left]
        y = rect.max.y - pad - size
        stack = stack.merge({bottom_left: stack[:bottom_left] + size + pad * 2.0})
      when :bottom_right
        x = rect.max.x - pad - size - stack[:bottom_right]
        y = rect.max.y - pad - size
        stack = stack.merge({bottom_right: stack[:bottom_right] + size + pad * 2.0})
      when :top_left
        x = rect.min.x + pad + stack[:top_left]
        y = rect.min.y + pad
        stack = stack.merge({top_left: stack[:top_left] + size + pad * 2.0})
      when :top_right
        x = rect.max.x - pad - size - stack[:top_right]
        y = rect.min.y + pad
        stack = stack.merge({top_right: stack[:top_right] + size + pad * 2.0})
      else
        next
      end
      pill = Egui::Rect.from_min_size(
        Egui::Pos2.new(x - pad, y - pad),
        Egui::Vec2.new(size + pad * 2.0, size + pad * 2.0))
      ui.painter.rect(pill, 5.0, Egui::Color32.new(0x00, 0x00, 0x00, 0x66))
      Icons.draw(ui, spec.icon,
        Egui::Rect.from_min_size(Egui::Pos2.new(x, y),
          Egui::Vec2.new(size, size)), spec.tint)
    end
    @on_badge.try &.call(ui, rect, row)
  end
end

# Бейджи плитки сетки: состояние — данные (колонка строки), вид —
# реестр. Ключ реестра = имя колонки; значение колонки выбирает
# вариант. Пример (sync-статусы quick-sync):
#
#   Egui::Widgets::GridBadge.register("sync", {
#     "done"    => Spec.new(:cloud_check, corner: :bottom_left),
#     "syncing" => Spec.new(:cloud, corner: :bottom_left,
#                           tint: Egui::Color32.rgb(0x4F, 0x46, 0xE5)),
#   })
#   # строка: {"path" => …, "sync" => "done"} — бейдж рисуется сам
#
# «Кэш-иконка» оракула заказывается той же колонкой ("cache" =>
# "on"); встроенных бейджей в фреймворке нет — виджет не знает
# политику хоста. Иконки — словарь Egui::Widgets::Icons (незнакомое
# имя — фолбэк на базовый набор).
module Egui::Widgets::GridBadge
  struct Spec
    getter icon : Symbol
    # угол клетки: :bottom_left (default) / :bottom_right /
    # :top_left / :top_right — стек бейджей одного угла растёт от края
    getter corner : Symbol
    getter tint : Egui::Color32
    getter size : Float64

    def initialize(@icon : Symbol, @corner : Symbol = :bottom_left,
                   @tint : Egui::Color32 =
                     Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xE6),
                   @size : Float64 = 16.0)
    end
  end

  # ключ (имя колонки строки) → значение → спека
  REGISTRY = {} of String => Hash(String, Spec)

  def self.register(key : String, variants : Hash(String, Spec)) : Nil
    REGISTRY[key] = variants
  end
end
