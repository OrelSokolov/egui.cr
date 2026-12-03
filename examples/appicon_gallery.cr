# appicon_gallery — ревью-стенд «буква + градиент», 1:1 порт
# gradient_icons.html: разметка assets/appicon_gallery.exml, стили
# assets/appicon_gallery.ecss. Код приложения — только стор и
# действия: строки групп (rt.rows["g_*"]), слоты легенды/тоста,
# копирование CSS в буфер, вычёркивание ×/+, скрытие групп. Палитры —
# Octo::Gradients (src/octo/gradients.cr), набор заморожен по ревью.
#
# Запуск: rake build:dev[appicon_gallery] && ./bin/apps/appicon_gallery

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"
{% end %}
require "../src/octo/gradients"

class AppIconGalleryApp < Egui::App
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

  # Вычеркнутая плитка: серый градиент вместо палитры (паритет
  # .dead из HTML — opacity/grayscale, см. список отличий).
  DEAD_GRAD = "linear-gradient(135deg, #434852, #6d7480)"

  getter rt : Egui::Exml::Runtime

  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @ecss : Egui::Ecss::Session? = nil
  @styled = false

  # Вычеркнутые (глобальные индексы набора 1..69 — те же номера,
  # что в gradient_icons.html и на плитках).
  @dead = Set(Int32).new
  @rows_dirty = true

  # Действия срабатывают во время рендера (клика): тост ставим сразу
  # после render_routes — с часами этого кадра (паттерн mobile_gallery).
  @pending_toast : String? = nil
  @toast_at = -1.0_f64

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
    # Показаны все группы — ДО publish_legend: текст кнопки читает
    # слот в момент публикации.
    Octo::Gradients.groups.each do |group, _palettes|
      @rt.bools["show_#{GROUP_KEYS[group]}"] = true
    end
    publish_rows
    publish_legend
    register_actions
    lint_exml
  end

  def update(ctx : Egui::Context) : Nil
    unless @styled
      # Тёмная страница #14161b (паритет body из HTML), нулевой
      # window_padding: вьюпорт скролла = вся центральная панель.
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

    # Хот-релоад разметки (правка exml вживую), пересборка строк
    # после вычёркивания.
    @exml.reload_if_changed
    publish_rows if @rows_dirty

    @renderer.render_routes(ctx, @exml, @rt)

    if (text = @pending_toast)
      @pending_toast = nil
      @rt.strings["toast_text"] = text
      @rt.bools["toast_on"] = true
      @toast_at = ctx.input.time
    end
    if @rt.bool("toast_on") && @toast_at >= 0.0 &&
       ctx.input.time - @toast_at > 1.2
      @rt.bools["toast_on"] = false
    end
  end

  # ── стор ─────────────────────────────────────────────────────────

  # Строки групп. Поля: letter_dark/letter_light (ровно одна
  # непустая — цвет буквы из набора), name, stops, grad (CSS
  # gradient 135°), idx, dead_btn (×/+).
  private def publish_rows : Nil
    Octo::Gradients.groups.each do |group, palettes|
      key = GROUP_KEYS.fetch(group) do
        raise "appicon_gallery.exml has no section for gradient group #{group}"
      end
      @rt.rows[key] = palettes.map { |pal| row_for(pal) }
    end
    @rows_dirty = false
  end

  private def row_for(pal : Octo::Gradients::Palette) : Hash(String, String)
    idx = (Octo::Gradients::PALETTES.index(pal) || -1) + 1
    dark = pal.fg == Octo::Gradients::FG_DARK
    letter_dark = dark ? pal.letter.to_s : ""
    letter_light = dark ? "" : pal.letter.to_s
    if @dead.includes?(idx)
      {
        "letter_dark"  => letter_dark,
        "letter_light" => letter_light,
        "name"         => "#{pal.name} — вычеркнуто",
        "stops"        => "—",
        "grad"         => DEAD_GRAD,
        "idx"          => idx.to_s,
        "dead_btn"     => "+",
      }
    else
      {
        "letter_dark"  => letter_dark,
        "letter_light" => letter_light,
        "name"         => pal.name,
        "stops"        => pal.stops.join(" "),
        "grad"         => Octo::Gradients.css(pal),
        "idx"          => idx.to_s,
        "dead_btn"     => "×",
      }
    end
  end

  # Текст кнопки легенды: «Группа (N)» / «Группа (N) · скрыта».
  private def publish_legend : Nil
    Octo::Gradients.groups.each do |group, palettes|
      key = GROUP_KEYS[group]
      hidden = !@rt.bool("show_#{key}")
      @rt.strings["legend_#{key}"] =
        "#{group} (#{palettes.size})#{hidden ? " · скрыта" : ""}"
    end
  end

  # ── действия ─────────────────────────────────────────────────────

  private def register_actions : Nil
    Octo::Gradients.groups.each do |group, _palettes|
      key = GROUP_KEYS[group]
      @rt.actions["toggle_#{key}"] = ->{
        @rt.bools["show_#{key}"] = !@rt.bools["show_#{key}"]
        publish_legend
      }
      @rt.actions["copy_#{key}"] = ->{ copy_row(key) }
      @rt.actions["dead_#{key}"] = ->{ dead_row(key) }
    end
  end

  # Клик по плитке: CSS градиента в буфер + тост. Действие строки
  # пишет её индекс в "_i" ДО вызова (контракт repeat).
  private def copy_row(key : String) : Nil
    row = row_of(key)
    pal = row.try { |r| Octo::Gradients::PALETTES[r["idx"].to_i - 1]? }
    return unless pal
    Egui::SystemPorts::Clipboard.text = "background: #{Octo::Gradients.css(pal)};"
    @pending_toast = "Скопировано: #{pal.name}"
  end

  # ×/+: вычеркнуть/вернуть вариант (глобальный индекс набора).
  private def dead_row(key : String) : Nil
    return unless row = row_of(key)
    idx = row["idx"].to_i
    @dead.includes?(idx) ? @dead.delete(idx) : @dead.add(idx)
    @rows_dirty = true
  end

  private def row_of(key : String) : Hash(String, String)?
    i = @rt.string("_i").to_i?
    return nil unless i
    @rt.rows[key]?.try(&.[i]?)
  end

  # ── линт ─────────────────────────────────────────────────────────

  # Словарь разметки против виджетов + читаемые слоты против
  # записанных (мёртвые тоглы видны на старте, не молчанием).
  private def lint_exml : Nil
    written = GROUP_KEYS.values + GROUP_KEYS.values.flat_map { |k|
      ["legend_#{k}", "show_#{k}"]
    } + %w(view_h toast_text toast_on)
    Egui::Exml.validate(@exml, written: written)
      .each { |issue| STDERR.puts "exml: #{issue}" }
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(AppIconGalleryApp.new,
  title: "egui.cr — appicon gallery",
  width: 1180, height: 780)
{% end %}
