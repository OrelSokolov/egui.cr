# "Bold font" — the weight axis on REAL faces. The engine never
# emulates a weight: a bold run (or a CSS font_weight >= 600) renders
# bold ONLY through an installed variant face. The one-liner below
# (#install_bundled_fonts) installs the repo-bundled Noto Sans
# Regular + SemiBold (+ the oblique cuts) — without it the whole UI
# renders one cut (the plain system scan on macOS picks a lone
# SFNS.ttf with no bold face).
#
# Row pairs are metric twins per size: measure and draw share one
# stack per weight (Context#fonts_for_weight), so a bold row measures
# WIDER than the regular one — never overlapping, never emulated.

require "../src/egui/driver_selector"

Egui::Driver::Sokol.install_bundled_fonts

class BoldFontApp < Egui::App
  TEXT = "egui.cr — bold font demo, real faces"

  def update(ctx : Egui::Context) : Nil
    ctx.central_panel do |ui|
      ui.heading("Bold font — real faces, no emulation")
      ui.separator
      # Size ladder: Regular vs SemiBold (the CSS 600/700/800/900 slot
      # — every weight >= 600 lands on the real bold face).
      {16.0, 20.0, 24.0, 30.0}.each do |s|
        ui.horizontal do |row|
          row.rich(Egui::RichText.new("Regular #{s.to_i}").size(s))
          row.rich(Egui::RichText.new("SemiBold #{s.to_i}").size(s).bold)
        end
      end
      ui.separator
      # The run flavors the variant faces serve: regular, bold, italic,
      # bold+italic (each through its own real cut file).
      ui.rich(Egui::RichText.new(TEXT).size(26.0))
      ui.rich(Egui::RichText.new(TEXT).size(26.0).bold)
      ui.rich(Egui::RichText.new(TEXT).size(26.0).italic)
      ui.rich(Egui::RichText.new(TEXT).size(26.0).bold.italic)
    end
  end
end

Egui.run(BoldFontApp.new, title: "egui-cr — bold font",
  width: 900, height: 480, inspector: :hidden)
