# appicon_gallery — витрина «буква + градиент», вырезка оракула
# appicon_gallery.html (body+css, 1:1, без интерактива — эталон для
# сверки «окно против браузера»). Разметка — assets/
# appicon_gallery.exml, стили — assets/appicon_gallery.ecss; код
# приложения — только стор: строки групп из Octo::Gradients и высота
# вьюпорта скролла.
#
# Запуск: rake build:dev[appicon_gallery] && ./bin/apps/appicon_gallery
# Оракул: appicon_gallery.html (crystal run scripts/make_appicon_oracle.cr)
#
# Замер скролла (scroll-oracle, как examples/egui_scroll.cr):
# APPICON_SCROLL_AUTO=1 ./bin/apps/appicon_gallery — реплей нативной
# записи тачпада (tmp/scroll_native.json) в vscroll#appicon_grid,
# сэмплы offset'а каждый кадр, автосохранение в tmp/scroll_appicon.json
# и выход; график — scripts/compare_scroll.py.

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"

# Real variant faces (repo-bundled Noto Sans, SemiBold = weight >= 600):
# the engine never emulates a bold — without this line every
# font_weight: 700 rule here (letters, names, group titles) renders
# the base cut (macOS system scan picks a lone SFNS.ttf).
Egui::Driver::Sokol.install_bundled_fonts
{% end %}
require "../src/octo/gradients"

class AppIconGalleryApp < Egui::App
  # Замер скролла (см. шапку файла): контейнеру в разметке нужен
  # стабильный id — тот же, что вешает widget "vscroll".
  GRID_ID = Egui::Id.from("appicon_grid")
  SAVE_PATH = File.join(__DIR__, "..", "tmp", "scroll_appicon.json")
  NATIVE_PATH = File.join(__DIR__, "..", "tmp", "scroll_native.json")
  AUTO = !!ENV["APPICON_SCROLL_AUTO"]?
  @auto_started = false
  @auto_done_at : Float64? = nil
  @auto_saved = false

  # Разделы разметки ↔ группы набора: rows-слот на группу. Порядок —
  # как в exml (тёмные в середине, итог ревью HTML-версии).
  GROUP_KEYS = {
    "Фиолетовые"         => "g_purple",
    "Синие"              => "g_blue",
    "Тёмные"             => "g_dark",
    "Бирюзовые"          => "g_teal",
    "Зелёные"            => "g_green",
    "Жёлтые и оранжевые" => "g_yellow",
    "Красные и розовые"  => "g_red",
    "Многоцветные"       => "g_multi",
  }

  getter rt : Egui::Exml::Runtime

  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @ecss : Egui::Ecss::Session? = nil
  @styled = false

  # Разметка/стили: env-оверрайд, затем репо-чекаут, затем cwd.
  def self.asset_path(name : String) : String
    if (env = ENV["APPICON_ASSETS"]?) && Dir.exists?(env)
      return File.join(env, name)
    end
    File.join(File.dirname(__DIR__), "assets", name)
  end

  def initialize
    super
    @exml = Egui::Exml::Document.load(self.class.asset_path("appicon_gallery.exml"))
    @rt = Egui::Exml::Runtime.new
    publish_rows
    lint_exml
  end

  def update(ctx : Egui::Context) : Nil
    unless @styled
      # Тёмная страница #14161b (body оракула), нулевой window_padding:
      # вьюпорт скролла = вся центральная панель.
      ctx.theme = Egui::Theme.dark
      visuals = ctx.style.visuals
      visuals.window_fill = Egui::Color32.rgb(0x14, 0x16, 0x1b)
      visuals.panel_fill = Egui::Color32.rgb(0x14, 0x16, 0x1b)
      ctx.style.spacing.window_padding = Egui::Vec2.new(0.0, 0.0)
      @ecss = Egui::Ecss::Session.new(ctx, self.class.asset_path("appicon_gallery.ecss"))
      @styled = true
    end

    # Высота вьюпорта скролла — каждый кадр (ресайз окна).
    @rt.floats["view_h"] = ctx.input.screen_rect.height

    # ── замер скролла (APPICON_SCROLL_AUTO) ───────────────────────────
    # Тот же сценарий, что в examples/egui_scroll.cr: реплей-насос живёт
    # в A-цикле драйвера, но кадры нужны каждый тик — пока идёт реплей,
    # просим перерисовку. Offset сэмплируется после render_routes (в
    # Memory уже лежит свежий сink и состояние vscroll).
    rec = Egui::ScrollRecorder
    ctx.request_repaint if rec.replaying?
    if AUTO && !@auto_started
      @auto_started = true
      n = rec.load(NATIVE_PATH)
      if n.zero?
        STDERR.puts "[auto] load FAILED: #{NATIVE_PATH}"
        # _exit, не exit: exit() из потока update проваливается в C-atexit
        # и виснет (sokol.cr, комментарий к LibC._exit) — C-watchdog через
        # 10 s рвёт процесс SIGABRT. Вердикт должен быть немедленным.
        STDERR.flush
        LibC._exit(1)
      end
      puts "[auto] loaded #{n} events, replay starts"
      rec.start_replay
    elsif AUTO && @auto_started && !rec.replaying?
      # Расписание исчерпано (запись сама остановилась): даём выбегу
      # осесть, чтобы последние дельты попали в сэмпл, затем save+exit.
      done = @auto_done_at || (ctx.input.time + 0.6)
      @auto_done_at = done
      ctx.request_repaint
      if ctx.input.time >= done && !@auto_saved
        @auto_saved = true # graceful quit проводит ещё один кадр
        rec.save(SAVE_PATH)
        offs = rec.offsets
        puts "[auto] saved #{rec.events.size} events, " \
             "#{offs.size} offset samples, " \
             "net y=#{offs.empty? ? "?" : (offs.last.y - offs.first.y).round(1)}"
        STDOUT.flush
        # Не exit(0): из потока update он виснет в C-atexit и watchdog
        # рвёт процесс SIGABRT. Чистый выход — закрыть окно через
        # системный порт (request_quit), цикл завершится штатно.
        Egui::SystemPorts::Quit.quit!
      end
    end

    # Хот-релоад разметки (правка exml вживую).
    @exml.reload_if_changed
    @renderer.render_routes(ctx, @exml, @rt)

    if rec.recording?
      # Offset, на который vscroll реально прокрутился за кадр — из той
      # же ячейки состояния (Memory IdTypeMap), что рендер и кинетика;
      # sy — сырой скролл кадра, active — вердикт арбитража сиков.
      pos = ctx.input.pointer_pos
      sink = ctx.memory.prev_scroll_sink(GRID_ID)
      diag = "#{pos.try(&.x.round(1))},#{pos.try(&.y.round(1))}" \
        " sink=#{sink ? "1" : "0"}" \
        " in=#{sink && pos && sink.rect.contains?(pos) ? 1 : 0}" \
        " cv=#{sink.try(&.can_v) ? 1 : 0}"
      y = ctx.memory.data.get_vec2(GRID_ID, Egui::Vec2.zero).y
      rec.record_offset(y, ctx.input.scroll.y,
        ctx.memory.active_scroll_area? == GRID_ID, diag)
      # EGUI_PRESENT_LOG: тот же y едет штампом на пакете — рендер-поток
      # пишет видимую лестницу (t_tick, stamp) с стороны экрана.
      rec.stamp(y)
    end
  end

  # ── стор ─────────────────────────────────────────────────────────

  # Строки групп. Поля: letter_dark/letter_light (ровно одна непустая
  # — цвет буквы из набора), name, stops, grad (CSS gradient 135°),
  # idx (глобальный номер набора — тот же, что на плитках оракула).
  private def publish_rows : Nil
    Octo::Gradients.groups.each do |group, palettes|
      key = GROUP_KEYS.fetch(group) do
        raise "appicon_gallery.exml has no section for gradient group #{group}"
      end
      @rt.rows[key] = palettes.map do |pal|
        dark = pal.fg == Octo::Gradients::FG_DARK
        {
          "letter_dark"  => dark ? pal.letter.to_s : "",
          "letter_light" => dark ? "" : pal.letter.to_s,
          "name"         => pal.name,
          "stops"        => pal.stops.join(" "),
          "grad"         => Octo::Gradients.css(pal),
          "idx"          => ((Octo::Gradients::PALETTES.index(pal) || -1) + 1).to_s,
        }
      end
    end
  end

  # ── линт ─────────────────────────────────────────────────────────

  # Словарь разметки против виджетов + читаемые слоты против
  # записанных (мёртвые тоглы видны на старте, не молчанием).
  private def lint_exml : Nil
    written = GROUP_KEYS.values + %w(view_h)
    Egui::Exml.validate(@exml, written: written)
      .each { |issue| STDERR.puts "exml: #{issue}" }
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(AppIconGalleryApp.new,
  title: "egui-cr — appicon gallery",
  width: 1180, height: 780)
{% end %}
