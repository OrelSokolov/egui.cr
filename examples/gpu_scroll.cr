# gpu_scroll — демо GPU-режима прокрутки (plans/completed/GPU_SCROLL.md):
# контент РАЗ запекается в offscreen-текстуру на render-потоке, дальше
# прокрутка = один квад с uv по applied-offset — ни кадра Crystal, ни
# переигрывания ops на тик колеса (браузерная модель compositor-слоя).
# Контент — 10 экранов lorem ipsum, СТАТИЧЕСКИ запечённый в разметку
# (assets/gpu_scroll.exml, без rt.rows — стор исключён из уравнения),
# стили — assets/gpu_scroll.ecss.
#
# Проверка запекания: EGUI_FRAME_DEBUG=1 — «[scrtex] rasterize» печатается
# при изменении контента (первый кадр / resize), НЕ на каждый тик; при
# прокрутке под CPU-нагрузкой (yes ×N) картинка движется каждый vsync.
#
# Запуск: rake build:dev[gpu_scroll] && ./bin/apps/gpu_scroll

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"

# Real variant faces (repo-bundled Noto Sans, SemiBold = weight >= 600):
# без этой строки font_weight: 700 в ecss рендерит базовой нарезкой.
Egui::Driver::Sokol.install_bundled_fonts
{% end %}

# Разметка и стили вшиты в бинарь как ФОЛБЭК (Egui::Assets.embed, в
# отдельном файле gpu_scroll_components/assets_embed.cr — паттерн
# music_components): на Android (и в desktop-release) файлового дерева
# рядом с бинарем нет — Exml::Document.load / Ecss::Session резолвят
# через Assets.read?. Desktop-debug читает живые файлы (хот-релоад
# без пересборки).
require "./gpu_scroll_components/assets_embed"

class GpuScrollApp < Egui::App
  getter rt : Egui::Exml::Runtime

  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @ecss : Egui::Ecss::Session? = nil
  @styled = false

  # Разметка/стили: env-оверрайд, затем репо-чекаут, затем cwd.
  def self.asset_path(name : String) : String
    if (env = ENV["GPU_SCROLL_ASSETS"]?) && Dir.exists?(env)
      return File.join(env, name)
    end
    File.join(File.dirname(__DIR__), "assets", name)
  end

  def initialize
    super
    @exml = Egui::Exml::Document.load(self.class.asset_path("gpu_scroll.exml"))
    @rt = Egui::Exml::Runtime.new
    lint_exml
  end

  def update(ctx : Egui::Context) : Nil
    unless @styled
      # Тёмная страница #14161b, нулевой window_padding: вьюпорт скролла =
      # вся центральная панель.
      ctx.theme = Egui::Theme.dark
      visuals = ctx.style.visuals
      visuals.window_fill = Egui::Color32.rgb(0x14, 0x16, 0x1b)
      visuals.panel_fill = Egui::Color32.rgb(0x14, 0x16, 0x1b)
      ctx.style.spacing.window_padding = Egui::Vec2.new(0.0, 0.0)
      @ecss = Egui::Ecss::Session.new(ctx, self.class.asset_path("gpu_scroll.ecss"))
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
Egui.run(GpuScrollApp.new,
  title: "egui-cr — GPU scroll (lorem ×10)",
  width: 1180, height: 780)
{% end %}
