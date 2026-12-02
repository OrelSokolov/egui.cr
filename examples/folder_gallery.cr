# folder_gallery.cr — point it at a folder, get a square-tile gallery.
#
# The demo of the framework's image pipeline as a grid:
# - the folder is a plain path typed into the field OR picked with the
#   native dialog (PickFolderDialog → Storage.resolve_pick: a path on
#   desktop, a content:// root handle on Android — the same port reads
#   both, see examples/openfiledialog.cr)
# - the scan lists images (shallow recursion, package folders like
#   macOS' *.photoslibrary skipped), freshest first
# - every tile is a THUMBNAIL, not the full frame: ImageCodec decodes,
#   a pure-Crystal box filter shrinks to ≤256px, the texture registers
#   through ctx.textures — cache key (handle, mtime)
# - thumbnails build OUT OF FRAME: a dedicated Isolated execution
#   context (its own OS thread — cooperative fibers starve together,
#   a 300 ms 48-MP decode on the frame fiber would freeze the UI; see
#   the watchdog note in driver/sokol.cr) reads + decodes + shrinks.
#   The frame thread only submits visible tiles and registers finished
#   RGBA (register_rgba is frame-side by contract — a memcpy + GPU
#   packet, ~8 per frame is free). Each finished result wakes the loop
#   (doorbell, like the PTY/HTTP fibers); request_repaint keeps frames
#   coming while visible tiles are pending.
#   EGUI_GALLERY_ASYNC=0 falls back to the in-frame budget decoder
#   (A/B comparison under EGUI_BENCH=1) on builds with
#   -Dexecution_context; builds without it compile sync-only.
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
  getter thumbs
  IMG_EXT = {"jpg", "jpeg", "png", "gif", "webp", "bmp", "tiff",
             "heic", "avif", "svg"}

  THUMB_MAX = 256                    # длинная сторона превью
  READ_CAP  = 64 * 1024 * 1024       # фото камеры бывают большими
  # Синхронный путь (fallback): декод — ДОРОГОЙ (полный кадр +
  # бокс-фильтр), поэтому ровно ОДИН на кадр и только для видимых
  # плиток: кадр остаётся отзывчивым, сетка заполняется по мере
  # прокрутки.
  DECODES_PER_FRAME = 1
  # Асинхронный путь: лимит ОДНОВРЕМЕННО летящих джоб (не декодируем
  # то, что уже уехало из вьюпорта) и бюджет регистрации готовых
  # превью на кадр (register_rgba — memcpy + пакет, суб-мс).
  INFLIGHT_CAP     = 4
  REGISTER_BUDGET  = 8
  SCAN_DEPTH = 3

  # Асинхронный декод: 1.21+ и -Dexecution_context (dev-сборка macOS
  # ставит флаг — см. Rakefile); EGUI_GALLERY_ASYNC=0 — старый путь в
  # кадре, для A/B под EGUI_BENCH=1.
  ASYNC = {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && flag?(:execution_context) %}
    ENV["EGUI_GALLERY_ASYNC"]? != "0"
  {% else %}
    false
  {% end %}

  record Item, handle : String, name : String, mtime : Int64
  record Thumb, id : UInt64, w : Int32, h : Int32
  # Джоба воркеру и результат обратно. Эпоха — отмена: смена папки
  # прибивает летящие джобы (воркер скипает, результат не кладёт).
  record Job, handle : String, epoch : Int32
  record Decoded, handle : String, w : Int32, h : Int32, rgba : Bytes

  @folder = ""
  @items = [] of Item
  @selected = Set(String).new
  @thumbs = {} of String => Thumb?     # handle → превью (nil = не декодируется)
  @decodes_this_frame = 0
  @want_more = false                    # видимых плиток без превью больше, чем бюджет
  @loaded_for = ""
  @first_frame = true

  # Почтовый ящик кадр↔воркер: скучный Mutex+Deque — каналы между
  # контекстами в 1.21 экспериментальны, мьютекс скучнее и
  # предсказуемее (watchdog по той же причине ходит атомиками).
  @mx = Mutex.new
  @queue = Deque(Job).new
  @results = [] of Decoded
  @submitted = Set(String).new         # летящие: очередь + декодируется
  @epoch = 1
  @decoder_started = false

  def initialize
    super
    @folder = ENV["EGUI_GALLERY_FOLDER"]? ||
              Egui::SystemPorts::UserDirs.pictures.to_s
  end

  def update(ctx : Egui::Context) : Nil
    scan_folder if @first_frame
    @first_frame = false
    @decodes_this_frame = 0
    @want_more = false

    # готовое с воркера (будильник поднял петлю) — ДО отрисовки, кадр
    # сразу видит новые превью
    drain_results(ctx) if ASYNC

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
      ui.label("#{@items.size} images · #{selected} selected · " \
               "#{@thumbs.count { |_, t| !t.nil? }} thumbnails · " \
               "decoder: #{ASYNC ? "off-frame thread" : "in-frame"}")

      ui.separator

      if @items.empty?
        ui.label("No images in #{@folder}")
      else
        draw_grid(ui, ctx)
      end

      ui.separator
      ui.label("Thumbnails decode " \
               "#{ASYNC ? "on a worker thread (Isolated context, visible first)" \
                        : "lazily (#{DECODES_PER_FRAME}/frame, visible first)"}" \
               " — the grid fills in as you scroll; tap a tile to select.")
    end

    # полный цикл: видимые плитки без превью (бюджет полётов), или
    # джобы в полёте (петля не спит, пока воркер работает — тинт
    # «декодируется» живёт), или готовое ещё не дренировано.
    # Завершение воркера будит петлю через request_repaint — хвост
    # покрыт даже если петля успела уснуть между кадрами.
    @want_more = true if inflight?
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
    @thumbs.clear
    retire_inflight
  end

  # Смена папки: летящие джобы умирают по эпохе (воркер скипает),
  # очередь/результаты/дедуп — сброс.
  private def retire_inflight : Nil
    @mx.synchronize do
      @epoch += 1
      @queue.clear
      @results.clear
      @submitted.clear
    end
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
    elsif decoding?(it.handle)
      # декод запущен (джоба летит/воркер работает): лёгкий индиговый
      # тинт + вращающаяся дуга по центру — «спиннер» из painter.arc,
      # угол от input.time (как Egui::Spinner, 3 об/с); кадры качает
      # inflight?-петля, пока летят джобы, — дуга живая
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

  # Джоба этой плитки в полёте (очередь или декодируется воркером)?
  private def decoding?(handle : String) : Bool
    @mx.synchronize { @submitted.includes?(handle) }
  end

  # Есть летящие джобы (петля не спит, пока воркер работает)?
  private def inflight? : Bool
    @mx.synchronize { !@submitted.empty? }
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

  # ── превью: сабмит видимого / дрен готового ────────────────────────

  # Плитка без превью: готовое уже в кэше? Невидимое не декодируется
  # вовсе (превью собираются по мере прокрутки). Видимое: асинхронно —
  # сабмит воркеру (лимит полётов; исчерпан → кадр перезапросит),
  # синхронно — декод прямо тут по бюджету DECODES_PER_FRAME.
  private def thumbnail(ctx : Egui::Context, it : Item,
                        visible : Bool) : Thumb?
    if @thumbs.has_key?(it.handle)
      return @thumbs[it.handle]
    end
    return nil unless visible
    if ASYNC
      request_thumb(it)
      return nil
    end
    if @decodes_this_frame >= DECODES_PER_FRAME
      @want_more = true        # бюджет исчерпан, кадр ещё нужен
      return nil
    end
    @decodes_this_frame += 1

    thumb = begin
      bytes = Egui::SystemPorts::Storage.read_bytes(it.handle, cap: READ_CAP)
      frame = bytes.try { |b| Egui::ImageCodec.decode(b) }
      frame.try { |f| thumb_from(ctx, f) }
    rescue
      nil
    end
    @thumbs[it.handle] = thumb
    @want_more = true          # возможно, за ним есть следующая плитка
    thumb
  end

  # Сабмит видимой плитки: дедуп (@submitted), лимит полётов INFLIGHT_CAP
  # (не декодируем уехавшее из вьюпорта), эпоха снимается при подаче.
  private def request_thumb(it : Item) : Nil
    capped = false
    @mx.synchronize do
      unless @submitted.includes?(it.handle)
        if @submitted.size < INFLIGHT_CAP
          @submitted << it.handle
          @queue << Job.new(it.handle, @epoch)
        else
          capped = true
        end
      end
    end
    start_decoder
    @want_more = true if capped
  end

  # Готовые превью → текстуры. register_rgba ТОЛЬКО из кадра (реестр и
  # пакеты рендера — состояние петли); бюджет REGISTER_BUDGET — memcpy +
  # пакет суб-мс, кадр не замечает. Провал (w=0) — nil в кэш: глиф, без
  # повторного сабмита.
  private def drain_results(ctx : Egui::Context) : Nil
    REGISTER_BUDGET.times do
      res = @mx.synchronize { @results.shift? }
      break unless res
      @mx.synchronize { @submitted.delete(res.handle) }
      if res.w > 0
        id = ctx.textures.register_rgba(res.w, res.h, res.rgba)
        @thumbs[res.handle] = id > 0 ? Thumb.new(id, res.w, res.h) : nil
      else
        @thumbs[res.handle] = nil
      end
    end
  end

  # ── воркер декода: свой OS-тред ────────────────────────────────────

  {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && flag?(:execution_context) %}
  # Isolated-контекст = собственный тред и планировщик: кооперативные
  # файберы на треде петли голодают вместе (300 мс декода = 300 мс
  # замерзшего кадра), а тут декод идёт параллельно. Пустая очередь —
  # сон 20 мс; каждый готовый результат будит петлю (doorbell, как
  # PTY/HTTP-файберы). stb_image (mem-based) — stateless на call,
  # потокобезопасен.
  private def start_decoder : Nil
    return if @decoder_started
    @decoder_started = true
    Fiber::ExecutionContext::Isolated.new("gallery-decode") do
      loop do
        job = @mx.synchronize { @queue.shift? }
        if job.nil?
          STDERR.puts "[wd] idle poll" if ENV["EGUI_GALLERY_DEBUG"]?
          sleep 20.milliseconds
          next
        end
        STDERR.puts "[wd] job #{job.handle}" if ENV["EGUI_GALLERY_DEBUG"]?
        # ранняя проверка эпохи — не декодировать мёртвую джобу;
        # авторитетная — под замком при складывании результата
        dec = job.epoch == @epoch ? decode_and_shrink(job.handle) : nil
        done = false
        @mx.synchronize do
          if job.epoch == @epoch
            if dec
              @results << Decoded.new(job.handle, dec[0], dec[1], dec[2])
            else
              @results << Decoded.new(job.handle, 0, 0, Bytes.empty)
            end
            done = true
          end
        end
        if done
          STDERR.puts "[wd] done #{job.handle} w=#{dec ? dec[0] : 0}" if ENV["EGUI_GALLERY_DEBUG"]?
          # request_repaint, НЕ голый Driver#wake: колокол лишь будит
          # петлю, а кадр она производит только при @repaint_outstanding
          # (его ставит Context#request_repaint — путь PTY-ридеров).
          # Между кадрами он же будит петлю сам; из чужого треда —
          # Int32/Bool-записи, атомарные на arm64.
          ctx.try(&.request_repaint)
        end
      end
    end
  end
  {% else %}
  private def start_decoder : Nil
  end
  {% end %}

  # IO + декод + бокс-фильтр — всё тяжёлое, всё вне кадра: чтение (на
  # Android — JNI-рейндтрип SAF), stb_image, усреднение (чистый CPU).
  private def decode_and_shrink(handle : String) : {Int32, Int32, Bytes}?
    bytes = Egui::SystemPorts::Storage.read_bytes(handle, cap: READ_CAP)
    frame = bytes.try { |b| Egui::ImageCodec.decode(b) }
    frame.try { |f| shrink_frame(f) }
  rescue
    nil
  end

  # ── усреднение и регистрация ───────────────────────────────────────

  # Полный кадр → превью ≤256px: бокс-усреднение ПОДВЫБОРКОЙ ≤4×4
  # пикселя на выходной (полный перебор блока у фото 5184×3888 —
  # 20 млн сложений; подвыборка — ~1 млн, для 256px разницы не видно).
  private def shrink_frame(frame : Egui::ImageCodec::Frame) : {Int32, Int32, Bytes}?
    k = {THUMB_MAX.to_f / frame.width, THUMB_MAX.to_f / frame.height}.min
    k = 1.0 if k > 1.0
    tw = (frame.width * k).ceil.to_i
    th = (frame.height * k).ceil.to_i
    return nil if tw < 1 || th < 1

    rgba = Bytes.new(tw * th * 4)
    src = frame.rgba
    th.times do |ty|
      sy0 = (ty * frame.height // th).clamp(0, frame.height - 1)
      sy1 = ((ty + 1) * frame.height // th).clamp(1, frame.height)
      sys = {(sy1 - sy0) // 4, 1}.max
      tw.times do |tx|
        sx0 = (tx * frame.width // tw).clamp(0, frame.width - 1)
        sx1 = ((tx + 1) * frame.width // tw).clamp(1, frame.width)
        sxs = {(sx1 - sx0) // 4, 1}.max
        r = g = b = a = 0
        count = 0
        sy = sy0
        while sy < sy1
          sx = sx0
          while sx < sx1
            o = (sy * frame.width + sx) * 4
            r += src[o]
            g += src[o + 1]
            b += src[o + 2]
            a += src[o + 3]
            count += 1
            sx += sxs
          end
          sy += sys
        end
        o = (ty * tw + tx) * 4
        rgba[o] = (r / count).to_u8
        rgba[o + 1] = (g / count).to_u8
        rgba[o + 2] = (b / count).to_u8
        rgba[o + 3] = (a / count).to_u8
      end
    end
    {tw, th, rgba}
  end

  # Синхронный путь: превью из уже декодированного кадра.
  private def thumb_from(ctx : Egui::Context,
                         frame : Egui::ImageCodec::Frame) : Thumb?
    s = shrink_frame(frame)
    return nil unless s
    id = ctx.textures.register_rgba(s[0], s[1], s[2])
    return nil if id.zero?
    Thumb.new(id, s[0], s[1])
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(FolderGalleryApp.new,
  title: "egui-cr — folder gallery", width: 720, height: 520,
  inspector: :hidden)
{% end %}
