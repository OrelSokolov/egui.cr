# folder_gallery.cr — point it at a folder, get a square-tile gallery.
#
# The demo of the framework's image pipeline as a grid:
# - the folder is a plain path typed into the field OR picked with the
#   native dialog (PickFolderDialog → Storage.resolve_pick: a path on
#   desktop, a content:// root handle on Android — the same port reads
#   both, see examples/openfiledialog.cr)
# - the scan lists images (shallow recursion, package folders like
#   macOS' *.photoslibrary skipped), freshest first
# - every tile goes through the FRAMEWORK loader (Context#
#   load_image_async → Egui::ImageLoader, image_loader.cr): a pool of
#   cpu_count/2 Isolated-context OS threads decodes OFF-frame, the
#   decode is SCALED to the tile box (ImageCodec.decode(box) →
#   images.cr decode_at_least: the largest 1/2..1/8 step that still
#   covers 256px — a 48-MP photo never materializes full-frame), the
#   GPU contain-fits the texture into the square tile (the browser
#   grid model). Decode/upload times land on STDERR ([img] lines).
#   Dev builds (-Degui_img_c, see Rakefile) send JPEG through stb
#   (C way) instead — full-frame, but fast unoptimized; release keeps
#   the pure-Crystal scaled decode.
#   A tile is submitted only when VISIBLE (thumbnails collect as you
#   scroll); :loading tints + spinner, :failed shows the photo glyph.
# - tap toggles selection (accent border + check badge)
#
# Запуск: rake build:dev[folder_gallery] && ./bin/apps/folder_gallery
# Папка по умолчанию — Pictures (EGUI_GALLERY_FOLDER=… переопределяет).

{% if env("EGUI_EMBEDDED") %}
require "../src/egui"
{% else %}
require "../src/egui/driver_selector"
{% end %}

require "../src/egui/system_ports/storage"

class FolderGalleryApp < Egui::App
  # Стор для probe/спеков (как rt у mobile_gallery_exml).
  getter items
  getter selected
  IMG_EXT = {"jpg", "jpeg", "png", "gif", "webp", "bmp", "tiff",
             "heic", "avif", "svg"}

  THUMB_MAX = 256                    # длинная сторона превью
  SCAN_DEPTH = 3

  record Item, handle : String, name : String, mtime : Int64
  record Thumb, id : UInt64, w : Int32, h : Int32

  @folder = ""
  @items = [] of Item
  @selected = Set(String).new
  @want_more = false                    # есть видимые плитки в :loading — петля не спит
  @loaded_for = ""
  @first_frame = true

  def initialize
    super
    @folder = ENV["EGUI_GALLERY_FOLDER"]? ||
              Egui::SystemPorts::UserDirs.pictures.to_s
  end

  def update(ctx : Egui::Context) : Nil
    scan_folder if @first_frame
    @first_frame = false
    @want_more = false

    ctx.central_panel do |ui|
      ui.heading("Folder gallery")

      # строка адреса: поле + загрузка + системный выбор папки
      ui.horizontal do |h|
        h.label("Folder:")
        resp = h.text_edit_singleline(@folder, hint: "~/Pictures") do |text|
          @folder = text
        end
        if resp.lost_focus? && @folder != @loaded_for
          scan_folder
        end
        if h.button("Load").clicked?
          scan_folder
        end
        if h.button("Choose…").clicked?
          Egui::SystemPorts::PickFolderDialog.show(title: "Pick a folder") do |pick|
            root = Egui::SystemPorts::Storage.resolve_pick(pick)
            if root
              @folder = root
              scan_folder
            end
          end
        end
      end

      selected = @items.count { |it| @selected.includes?(it.handle) }
      ready = @items.count { |it| ctx.async_image_state(it.handle) == :ready }
      ui.label("#{@items.size} images · #{selected} selected · " \
               "#{ready} thumbnails · " \
               "decoder: framework pool (#{Egui::ImageLoader::WORKERS} threads)")

      ui.separator

      if @items.empty?
        ui.label("No images in #{@folder}")
      else
        draw_grid(ui, ctx)
      end

      ui.separator
      ui.label("Thumbnails decode on the framework ImageLoader pool " \
               "(#{Egui::ImageLoader::WORKERS}× Isolated threads, scaled " \
               "decode, visible first) — the grid fills in as you scroll; " \
               "tap a tile to select.")
    end

    # петля не спит, пока видимые плитки в :loading (спиннеры живые,
    # сабмиты летят); готовый результат будит петлю сам (doorbell из
    # воркера лоадера).
    ctx.request_repaint if @want_more
  end

  # ── скан папки ────────────────────────────────────────────────────
  #
  # Неглубокая рекурсия с пропуском пакетов (`*.photoslibrary`) —
  # walk-в-лоб утонул бы в медиатеке; лимит плиток делает скан конечным.
  private def scan_folder : Nil
    @loaded_for = @folder
    items = [] of Item
    if Egui::SystemPorts::Storage.stat(@folder).try(&.dir)
      queue = Deque({String, Int32}).new
      queue.push({@folder, 0})
      while cur = queue.pop?
        Egui::SystemPorts::Storage.entries(cur[0]).try &.each do |e|
          next if e.name.starts_with?('.')
          if e.dir
            next if e.name.ends_with?(".photoslibrary")
            queue.push({e.handle, cur[1] + 1}) if cur[1] < SCAN_DEPTH
          elsif IMG_EXT.includes?(File.extname(e.name).downcase.lchop('.'))
            items << Item.new(e.handle, e.name, e.mtime)
          end
        end
        break if items.size >= 1000
      end
    end
    items.sort_by! { |it| -it.mtime }
    @items = items
    @selected.clear
    # Лоадер кэширует по handle навсегда (готовое другой папки не
    # мешает: ключи — полные пути); невалидация по mtime — известное
    # упрощение (файл, отредактированный в живой сессии, покажет
    # старое превью до перезапуска).
  end

  # ── сетка квадратных плиток ────────────────────────────────────────

  private def draw_grid(ui : Egui::Ui, ctx : Egui::Context) : Nil
    avail = ui.available_width
    cols = {(avail / 140.0).floor.to_i, 2}.max
    cols = {cols, 8}.min
    gap = 4.0
    side = ((avail - gap * (cols - 1)) / cols).floor
    return if side < 8.0

    @items.each_slice(cols) do |row|
      ui.horizontal(wrap: false) do |h|
        row.each do |it|
          draw_tile(h, ctx, it, side)
        end
      end
    end
  end

  private def draw_tile(ui : Egui::Ui, ctx : Egui::Context,
                        it : Item, side : Float64) : Nil
    rect = ui.allocate_at_least(Egui::Vec2.new(side, side))
    resp = ui.interact(rect, ui.next_widget_id, Egui::Sense.click)
    sel = @selected.includes?(it.handle)
    visible = rect.intersects?(ui.clip)

    visuals = ui.style.visuals
    ui.painter.rect(rect, 6.0,
      sel ? Egui::Color32.rgb(0xC7, 0xD2, 0xFE) : visuals.panel_fill)

    if (thumb = thumbnail(ctx, it, visible))
      # вписать с сохранением пропорций, по центру клетки
      k = {side / thumb.w, side / thumb.h}.min
      w = thumb.w * k
      h = thumb.h * k
      img = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.min.x + (side - w) / 2.0,
                       rect.min.y + (side - h) / 2.0),
        Egui::Vec2.new(w, h))
      ui.painter.image(img, thumb.id,
        tint: Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xFF))
    elsif ctx.async_image_state(it.handle) == :loading
      # декод запущен (джоба летит в пуле): лёгкий индиговый тинт +
      # вращающаяся дуга по центру — «спиннер» из painter.arc, угол от
      # input.time (как Egui::Spinner, 3 об/с); кадры качает
      # @want_more-петля, пока летят джобы, — дуга живая
      @want_more = true
      ui.painter.rect(rect, 6.0, Egui::Color32.rgb(0xEE, 0xF2, 0xFF))
      tau = 2.0 * Math::PI
      angle = (ctx.input.time * tau / 3.0) % tau
      radius = {side * 0.16, 22.0}.min
      ui.painter.arc(rect.center, radius, angle,
        angle + tau * 0.3, 3.0, Egui::Color32.rgb(0x4F, 0x46, 0xE5))
    else
      # заглушка до готовности превью (фото-глиф: рамка, солнце, горы)
      draw_image_glyph(ui.painter, rect, visuals.text_color)
    end

    if sel
      # рамка + галочка, как плитки галереи QuickSync
      ui.painter.rect(rect, 6.0, nil,
        Egui::Color32.rgb(0x4F, 0x46, 0xE5), stroke_width: 2.0)
      badge = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.max.x - 24.0, rect.min.y + 6.0),
        Egui::Vec2.new(18.0, 18.0))
      ui.painter.rect(badge, 9.0, Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xE6))
      mark = Egui::Rect.from_min_size(
        Egui::Pos2.new(badge.min.x + 3.0, badge.min.y + 3.0),
        Egui::Vec2.new(12.0, 12.0))
      ui.painter.rect(mark, 3.0, Egui::Color32.rgb(0x4F, 0x46, 0xE5))
    end

    if resp.clicked?
      if sel
        @selected.delete(it.handle)
      else
        @selected << it.handle
      end
    end
  end


  # ── фото-глиф ──────────────────────────────────────────────────────

  # Фото-глиф для плиток без превью (пока декод не дошёл): рамка,
  # солнце и две горы — в духе встроенных глифов Egui::Icons.
  private def draw_image_glyph(painter : Egui::Painter, rect : Egui::Rect,
                               color : Egui::Color32) : Nil
    w = 2.0
    frame = Egui::Rect.from_min_size(
      Egui::Pos2.new(rect.min.x + rect.width * 0.2,
                     rect.min.y + rect.height * 0.2),
      Egui::Vec2.new(rect.width * 0.6, rect.height * 0.6))
    painter.rect(frame, 1.0, nil, color, stroke_width: w)
    painter.circle_filled(
      Egui::Pos2.new(frame.min.x + frame.width * 0.3,
                     frame.min.y + frame.height * 0.3),
      rect.width * 0.045, color)
    painter.line(
      Egui::Pos2.new(frame.min.x, frame.max.y - frame.height * 0.2),
      Egui::Pos2.new(frame.min.x + frame.width * 0.35, frame.max.y),
      w, color)
    painter.line(
      Egui::Pos2.new(frame.min.x + frame.width * 0.35, frame.max.y),
      Egui::Pos2.new(frame.min.x + frame.width * 0.65,
                     frame.max.y - frame.height * 0.45),
      w, color)
    painter.line(
      Egui::Pos2.new(frame.min.x + frame.width * 0.65,
                     frame.max.y - frame.height * 0.45),
      Egui::Pos2.new(frame.max.x, frame.max.y),
      w, color)
  end

  # ── превью: фреймворковый лоадер ────────────────────────────────────

  # Плитка без превью: невидимое не декодируется вовсе (превью
  # собираются по мере прокрутки — сабмит только для видимых, лоадер
  # дедупит по handle). Готовое → Thumb из кэша лоадера (scaled-кадр
  # покрывает бокс — GPU вписывает его в квадрат клетки); :loading →
  # nil (спиннер в draw_tile); :failed → nil навсегда (глиф).
  private def thumbnail(ctx : Egui::Context, it : Item,
                        visible : Bool) : Thumb?
    return nil unless visible
    id = ctx.load_image_async(it.handle, THUMB_MAX, THUMB_MAX)
    if id > 0 && (sz = ctx.async_image_size(it.handle))
      Thumb.new(id, sz.x.round.to_i32, sz.y.round.to_i32)
    end
  end
end


{% unless env("EGUI_EMBEDDED") %}
Egui.run(FolderGalleryApp.new,
  title: "egui-cr — folder gallery", width: 720, height: 520,
  inspector: :hidden)
{% end %}
