# borderless_native.cr — macOS «authored app» chrome: окно сохраняет
# нативную титлбар-машинерию (настоящие светофоры, нативный ресайз за
# кромку, нативный драг), но сама полоса невидима и контент занимает
# всё окно (NSFullSizeContentView + transparent titlebar — рецепт
# Xcode/Notes). Сравни с examples/borderless.cr — там декорации
# срезаются целиком и хром (включая ресайз-кромки) рисует движок.
# Разметка — assets/borderless_native.exml (тег <titlebar> — в
# borderless_native_components/native_tags.cr).
# Запуск: rake build:dev[borderless_native] && ./bin/apps/borderless_native

require "../src/egui/driver_selector"
require "./borderless_native_components/native_tags"

class BorderlessNativeApp < Egui::App
  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  getter rt : Egui::Exml::Runtime

  def self.exml_path : String
    env = ENV["BORDERLESS_NATIVE_EXML"]?
    return env if env && File.exists?(env)
    File.join(File.dirname(__DIR__), "assets", "borderless_native.exml")
  end

  def initialize
    super
    @exml = Egui::Exml::Document.load(self.class.exml_path)
    @rt = Egui::Exml::Runtime.new
  end

  def update(ctx : Egui::Context) : Nil
    # Раз в процесс: действия разметки (on_click="…").
    unless @rt.actions["minimize"]?
      @rt.actions["minimize"]  = ->{ Egui::SystemPorts::Window.minimize }
      @rt.actions["zoom"]      = ->{ Egui::SystemPorts::Window.maximize }
      @rt.actions["fullscreen"] = ->{ Egui::SystemPorts::Window.toggle_fullscreen }
      @rt.actions["center"]    = ->{ Egui::SystemPorts::Window.center }
      @rt.actions["quit"]      = ->{ Egui::SystemPorts::Quit.quit! }
    end

    @exml.reload_if_changed

    # Store → разметка: живые значения для {…}-интерполяции.
    @rt.strings["fps"] = "%.1f" % ctx.fps
    @rt.strings["size"] = if (s = Egui::SystemPorts::Window.size)
                            "#{"%.0f" % s.x}×#{"%.0f" % s.y} pt"
                          else
                            "—"
                          end

    # Живой FPS-метр требует живые кадры.
    ctx.request_repaint
    @renderer.render_routes(ctx, @exml, @rt)
  end
end

Egui.run(BorderlessNativeApp.new,
  title: "egui-cr — native chrome", decorations: :native,
  width: 720, height: 480, inspector: :hidden)
