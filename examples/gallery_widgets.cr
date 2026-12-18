# gallery_widgets.cr — probe-пример gallery-набора стандартной
# библиотеки (milestone M4, plans/gallery-widgets.tasks.md): теги
# exml_gallery на реальной папке с фото — сетка с секциями и бейджами,
# лента просмотра с зумом, selectboxbutton-фильтр, mobile-select.
# The app is the store + actions (AGENTS.md): вся отрисовка —
# фреймворковые виджеты, painter в коде приложения нет.
#
# Запуск: rake build:dev[gallery_widgets] && ./bin/apps/gallery_widgets
# Папка: EGUI_GALLERY_FOLDER=… (дефолт — Pictures).
# Бейджи: demo-колонки строк ("sync"/"cache") + реестр GridBadge —
# ровно тот контракт, которым quick-sync покажет sync-статусы.

{% if env("EGUI_EMBEDDED") %}
require "../src/egui"
{% else %}
require "../src/egui/driver_selector"
{% end %}
require "../src/egui/exml_gallery"
require "../src/egui/system_ports/storage"

class Egui::Router
  # Мобильный лук (как в оракуле ~/gallery): шапка страницы — это
  # <app-bar> из разметки, framework page-header (титул) не рисуем —
  # иначе титул дублируется. render_page (простая сигнатура)
  # перехватывается переоткрытием.
  private def render_page(route : Route, decl : Router::PageDecl)
    @active_fragment = @pending == route ? route.fragment : nil
    @ctx.page(route.page, title: nil, on_back: nil) do |ui|
      decl.block.call(ui)
    end
    @active_fragment = nil
  end
end

class GalleryWidgetsApp < Egui::App
  Log = ::Log.for("GalleryWidgets")

  getter rt = Egui::Exml::Runtime.new
  @exml = Egui::Exml::Document.hybrid("assets/gallery_widgets.exml")
  @renderer = Egui::Exml::Renderer.new
  @styled = false

  IMG_EXT = {"jpg", "jpeg", "png", "gif", "webp", "bmp", "tiff",
             "heic", "avif", "svg"}
  SCAN_DEPTH = 3
  PAGE = 200 # строк на страницу (gallery_load_more)

  record Entry, path : String, name : String, mtime : Int64, video : Bool

  @all = [] of Entry            # полный скан (фильтр — срез)
  @filtered = [] of Entry       # @all по фильтру
  @shown = 0                    # сколько строк @filtered в gallery_items
  @filter = "Все"
  @group : Symbol = :month      # :month | :day | :flat (sect-колонки)
  @selected = Set(String).new
  @rows_dirty = true
  @viewer_index = -1
  @scanned = false
  @routed_start = false
  @empty_msg = "Нет фото"

  def initialize
    super
    # бейдж-слой: колонки строк → реестр. Это demo-значения; quick-sync
    # здесь кладёт sync-статус из БД (files/transfers)
    Egui::Widgets::GridBadge.register("sync", {
      "done"    => Egui::Widgets::GridBadge::Spec.new(:cloud_check),
      "syncing" => Egui::Widgets::GridBadge::Spec.new(:cloud,
        tint: Egui::Color32.rgb(0x4F, 0x46, 0xE5)),
      "queued"  => Egui::Widgets::GridBadge::Spec.new(:cloud_off),
    })
    Egui::Widgets::GridBadge.register("cache", {
      "on" => Egui::Widgets::GridBadge::Spec.new(:cache,
        corner: :bottom_right),
    })
    seed_store
    register_actions
  end

  private def folder : String
    ENV["EGUI_GALLERY_FOLDER"]? ||
      Egui::SystemPorts::UserDirs.pictures.to_s
  end

  # ── скан (первый кадр): папка → строки; офреймовость тут не нужна —
  # probe на своей папке, App.update не в кадре критического пути
  private def scan : Nil
    @all = [] of Entry
    walk(folder, SCAN_DEPTH)
    @all.sort_by! &.mtime
    @all.reverse!
    @empty_msg = @all.empty? ? "В папке нет фото: #{folder}" : "Нет фото"
    refilter
  end

  private def walk(dir : String, depth : Int32) : Nil
    return if depth.zero?
    Dir.each_child(dir) do |name|
      path = File.join(dir, name)
      st = File.info?(path, follow_symlinks: false)
      next unless st
      if st.directory?
        walk(path, depth - 1) unless name.starts_with?('.')
      else
        ext = File.extname(name).downcase.lchop('.')
        if (video = Egui::Widgets.video?(path)) || IMG_EXT.includes?(ext)
          @all << Entry.new(path, name, st.modification_time.to_unix, video)
        end
      end
    end
  rescue
  end

  private def refilter : Nil
    @filtered = case @filter
                when "Фото" then @all.reject(&.video)
                when "Видео" then @all.select(&.video)
                else @all
                end
    @shown = {@filtered.size, PAGE}.min
    @selected.clear
    @rows_dirty = true
  end

  # ── стор ─────────────────────────────────────────────────────────

  private def seed_store : Nil
    rt.strings["gallery_state"] = "loading"
    rt.strings["gallery_source"] = "Сканирую…"
    rt.strings["gallery_filter"] = @filter
    rt.strings["gallery_summary"] = "Ничего не выбрано"
    rt.strings["gallery_empty"] = @empty_msg
    rt.strings["photo_name"] = ""
    rt.strings["photo_pos"] = ""
    rt.strings["photo_index"] = "0"
    rt.strings["ms_value"] = "По месяцам"
    rt.strings["ms_zoom_value"] = "4×"
    rt.strings["max_zoom"] = "4"
    rt.bools["gallery_none"] = true
    rt.bools["gallery_more"] = false
    rt.rows["gallery_items"] = [] of Hash(String, String)
  end

  private def register_actions : Nil
    a = rt.actions
    a["go_back"] = ->{ ctx.router.back if ctx }
    a["open_settings"] = ->{ redirect_to ctx, "main/settings" }
    a["gallery_filter_change"] = ->{
      f = rt.string("gallery_filter")
      if f != @filter
        @filter = f
        refilter
      end
    }
    a["gallery_refresh"] = ->{ @scanned = false }
    a["gallery_photo_tap"] = ->{
      if (i = rt.string("_i").to_i?) && (e = @filtered[i]?)
        h = e.path
        @selected.includes?(h) ? @selected.delete(h) : @selected << h
        @rows_dirty = true
      end
    }
    a["gallery_photo_open"] = ->{
      if (i = rt.string("_i").to_i?)
        @viewer_index = i
        publish_photo
        redirect_to ctx, "main/photo"
      end
    }
    a["photo_swipe"] = ->{
      if (i = rt.string("_i").to_i?)
        @viewer_index = i
        publish_photo
      end
    }
    a["gallery_load_more"] = ->{
      if @shown < @filtered.size
        @shown = {@shown + PAGE, @filtered.size}.min
        @rows_dirty = true
      end
    }
    a["group_month"] = ->{ set_group(:month, "По месяцам") }
    a["group_day"] = ->{ set_group(:day, "По датам") }
    a["group_flat"] = ->{ set_group(:flat, "Слитно") }
    a["zoom_2"] = ->{ set_zoom(2) }
    a["zoom_4"] = ->{ set_zoom(4) }
    a["zoom_8"] = ->{ set_zoom(8) }
    a["zoom_16"] = ->{ set_zoom(16) }
  end

  private def set_zoom(v : Int32) : Nil
    rt.strings["ms_zoom_value"] = "#{v}×"
    rt.strings["max_zoom"] = v.to_s
  end

  private def set_group(mode : Symbol, label : String) : Nil
    @group = mode
    rt.strings["ms_value"] = label
    @rows_dirty = true
  end

  # ключ секции + подпись заголовка («Октябрь 2026» / «12 октября»)
  private def sect(e : Entry) : {String, String}?
    return nil if @group == :flat
    t = Time.unix(e.mtime).in(Time::Location.local)
    if @group == :month
      key = t.to_s("%Y-%m")
      {key, "#{MONTHS_N[t.month - 1]} #{t.year}"}
    else
      key = t.to_s("%Y-%m-%d")
      {key, "#{t.day} #{MONTHS[t.month - 1]}"}
    end
  end

  MONTHS_N = {"Январь", "Февраль", "Март", "Апрель", "Май", "Июнь",
              "Июль", "Август", "Сентябрь", "Октябрь", "Ноябрь",
              "Декабрь"}
  MONTHS = {"января", "февраля", "марта", "апреля", "мая", "июня",
            "июля", "августа", "сентября", "октября", "ноября",
            "декабря"}

  # ── публикация слотов (каждый кадр — дёшево; rows — только по dirty)
  private def publish : Nil
    rt.strings["gallery_state"] =
      @all.empty? ? "empty" : (@filtered.empty? ? "empty" : "present")
    rt.strings["gallery_source"] =
      "#{File.basename(folder)} · #{@filtered.size}" \
      "#{@shown < @filtered.size ? "+ (ещё есть)" : ""} · свежие сверху"
    rt.bools["gallery_more"] = @shown < @filtered.size
    rt.strings["gallery_empty"] = @empty_msg
    if @rows_dirty
      @rows_dirty = false
      rt.rows["gallery_items"] = @filtered.first(@shown).map_with_index do |e, i|
        row = {"path" => e.path, "id" => e.path,
               "sel" => @selected.includes?(e.path) ? "true" : "false",
               "video" => e.video ? "true" : "false"}
        if (s = sect(e))
          row["sect"] = s[0]
          row["sect_label"] = s[1]
        end
        # demo-бейджи (quick-sync: sync-статус из БД)
        row["sync"] = "done" if i % 3 == 0
        row["sync"] = "syncing" if i % 3 == 1
        row["cache"] = "on" if i % 7 == 0
        row
      end
    end
    sel = @filtered.first(@shown).count { |e| @selected.includes?(e.path) }
    rt.strings["gallery_summary"] = sel.zero? ? "Ничего не выбрано" :
      "Выбрано: #{sel}"
    publish_photo
  end

  private def publish_photo : Nil
    i = @viewer_index
    rt.strings["photo_index"] = {i, 0}.max.to_s
    if i >= 0 && (e = @filtered[i]?)
      rt.strings["photo_name"] = e.name
      rt.strings["photo_pos"] = "#{i + 1} / #{@filtered.size}"
    end
  end

  # ── кадр ─────────────────────────────────────────────────────────

  def update(ctx : Egui::Context) : Nil
    unless @styled
      @styled = true
      ctx.theme = Egui::Theme.light
      ctx.style.visuals.panel_fill = Egui::Color32.new(0xF4, 0xF5, 0xF9)
      ctx.style.spacing.window_padding = Egui::Vec2.new(0.0, 0.0)
      ctx.style.spacing.item_spacing = Egui::Vec2.new(8.0, 0.0)
    end

    @exml.reload_if_changed
    scan unless @scanned
    @scanned = true

    # стартовая страница для скриншотов: GALLERY_START=photo|settings
    # (probe-обвязка, не фреймворк)
    if (start = ENV["GALLERY_START"]?) && !@routed_start
      @routed_start = true
      case start
      when "photo"
        @viewer_index = 0
        publish
        redirect_to ctx, "main/photo"
      when "settings"
        publish
        redirect_to ctx, "main/settings"
      end
    end
    publish
    @renderer.render_routes(ctx, @exml, rt)
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(GalleryWidgetsApp.new,
  title: "egui-cr — gallery widgets (exml)", inspector: :hidden)
{% end %}
