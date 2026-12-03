# very_long_scroll — стресс-прокрутка: контент appicon_gallery,
# повторённый N раз, СТАТИЧЕСКИ запечённый в разметку.
# Разметка — assets/very_long_scroll.exml (генератор
# scripts/make_very_long_scroll.cr -- --n 5: те же секции/плитки, но
# данные запечены, без rt.rows — динамический вариант ловил баг
# конвейера, статический исключает стор из уравнения). Стили —
# assets/appicon_gallery.ecss (те же классы).
#
# Это измеритель деградации плавности от позиции прокрутки: вверху
# окна ничего не прокручено (быстро), к низу почти вся страница выше
# вьюпорта — видно, как конвейер платит за «выше склада» (exml-cull
# режет только ниже вьюпорта). Замер: --logfps (или HUD) при
# прокрутке в начало/конец.
#
# Запуск: rake build:dev[very_long_scroll] && ./bin/apps/very_long_scroll
# Перегенерация длины: crystal run scripts/make_very_long_scroll.cr -- --n 20

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"

# Real variant faces (repo-bundled Noto Sans, SemiBold = weight >= 600):
# the engine never emulates a bold — without this line every
# font_weight: 700 rule here (letters, names, group titles) renders
# the base cut (macOS system scan picks a lone SFNS.ttf).
Egui::Driver::Sokol.install_bundled_fonts
{% end %}

class VeryLongScrollApp < Egui::App
  getter rt : Egui::Exml::Runtime

  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @ecss : Egui::Ecss::Session? = nil
  @styled = false

  # Разметка/стили: env-оверрайд, затем репо-чекаут, затем cwd.
  def self.asset_path(name : String) : String
    if (env = ENV["VERYLONG_ASSETS"]?) && Dir.exists?(env)
      return File.join(env, name)
    end
    File.join(File.dirname(__DIR__), "assets", name)
  end

  def initialize
    super
    @exml = Egui::Exml::Document.load(self.class.asset_path("very_long_scroll.exml"))
    @rt = Egui::Exml::Runtime.new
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

    # Хот-релоад разметки (правка exml вживую).
    @exml.reload_if_changed
    @renderer.render_routes(ctx, @exml, @rt)
  end

  # ── линт ──────────────────────────────────────────────────────────

  private def lint_exml : Nil
    Egui::Exml.validate(@exml, written: %w(view_h))
      .each { |issue| STDERR.puts "exml: #{issue}" }
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(VeryLongScrollApp.new,
  title: "egui-cr — very long scroll (static ×5)",
  width: 1180, height: 780)
{% end %}
