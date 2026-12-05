# UnlockSlider demo — три скина одного виджета (см. шапку
# src/egui/widgets/unlock_slider.cr): разметка и стили —
# assets/unlock_slider.exml (inline <style>, element-классы
# .unlock-plain / .unlock-arrow / .unlock-pill), код приложения —
# только стор (счётчики анлоков) и действия. Запуск:
# crystal run examples/unlock_slider.cr

require "../src/egui/driver_selector"

class UnlockSliderDemo < Egui::App
  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @rt = Egui::Exml::Runtime.new
  @unlocks = {"u1" => 0, "u2" => 0, "u3" => 0} of String => Int32

  def self.exml_path : String
    env = ENV["UNLOCK_SLIDER_EXML"]?
    return env if env && File.exists?(env)
    root = File.dirname(__DIR__) # examples/ → корень проекта
    c = File.join(root, "assets", "unlock_slider.exml")
    return c if File.exists?(c)
    raise "assets/unlock_slider.exml not found (set UNLOCK_SLIDER_EXML)"
  end

  def initialize
    super
    @exml = Egui::Exml::Document.load(self.class.exml_path)
    Egui::Exml.validate(@exml).each { |issue| STDERR.puts "exml: #{issue}" }
    @unlocks.each do |slot, n|
      @rt.actions[slot] = ->{ @unlocks[slot] += 1 }
      @rt.strings[slot] = n.to_s
    end
    # Verify flow on the pill slider: unlock fires u3, the «check»
    # runs 5s in a fiber, then the store flag flips verifying →
    # verified (markup: verified="{v3}").
    @rt.bools["v3"] = false
    @rt.actions["u3"] = -> do
      @unlocks["u3"] += 1
      @rt.strings["u3"] = @unlocks["u3"].to_s
      @rt.bools["v3"] = false
      spawn do
        sleep 5.seconds
        @rt.bools["v3"] = true
      end
    end
  end

  def update(ctx : Egui::Context) : Nil
    # Hot-reload: правка разметки/стилей подхватывается на лету.
    @exml.reload_if_changed
    @unlocks.each { |slot, n| @rt.strings[slot] = n.to_s }
    ctx.request_repaint
    @renderer.render_routes(ctx, @exml, @rt)
  end
end

Egui.run(UnlockSliderDemo.new, title: "egui.cr — UnlockSlider",
  inspector: :hidden)
