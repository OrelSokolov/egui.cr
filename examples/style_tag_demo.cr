# style_tag_demo.cr — демо inline-стилей: <style> внутри exml-документа.
# Разметка и стили — assets/style_tag_demo.exml; по AGENTS-конвенции
# код приложения — только стор и действия (count/fps слоты, inc/reset).
# Запуск: rake build:dev[style_tag_demo] && ./bin/apps/style_tag_demo
# (или STYLE_TAG_DEMO_EXML=… — путь к своей копии разметки).

# EGUI_EMBEDDED: без нативного драйвера — так headless-спеки
# (spec/style_tag_demo_spec.cr) компилируют класс без sokol-линковки.
{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"
{% end %}

class StyleTagDemoApp < Egui::App
  @count = 0
  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  getter rt : Egui::Exml::Runtime

  def self.exml_path : String
    env = ENV["STYLE_TAG_DEMO_EXML"]?
    return env if env && File.exists?(env)
    root = File.dirname(__DIR__) # examples/ → корень проекта
    c = File.join(root, "assets", "style_tag_demo.exml")
    return c if File.exists?(c)
    raise "assets/style_tag_demo.exml not found (set STYLE_TAG_DEMO_EXML)"
  end

  def initialize
    super
    @exml = Egui::Exml::Document.load(self.class.exml_path)
    @rt = Egui::Exml::Runtime.new
  end

  def update(ctx : Egui::Context) : Nil
    # Раз в процесс: действия разметки (on_click="inc"/"reset").
    unless @rt.actions["inc"]?
      @rt.actions["inc"] = ->{ @count += 1 }
      @rt.actions["reset"] = ->{ @count = 0 }
    end

    # Hot-reload: правка assets/style_tag_demo.exml подхватится на лету —
    # и разметка, и <style>-правила (добавь/убери правило, посмотри).
    @exml.reload_if_changed

    # Store → разметка: живые значения для {…}-интерполяции.
    @rt.strings["count"] = @count.to_s
    @rt.strings["fps"] = "%.1f" % ctx.fps

    # Как hello: FPS-метр и @keyframes-анимация требуют живые кадры.
    ctx.request_repaint
    @renderer.render_routes(ctx, @exml, @rt)
  end
end

# Точка входа — только с настоящим драйвером (EGUI_EMBEDDED-сборкам,
# как у live-спеков, класса без Egui.run достаточно).
{% unless env("EGUI_EMBEDDED") %}
Egui.run(StyleTagDemoApp.new, title: "egui-cr — <style> в exml",
  inspector: :hidden)
{% end %}
