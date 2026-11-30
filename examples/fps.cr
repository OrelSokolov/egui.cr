# egui-cr demo: FPS meter — «FPS» heading in the middle of the screen
# with the live frame rate as large digits under it. That's the whole
# app: no windows, no controls, just the central panel.
#
#   crystal examples/fps.cr
#
# A live meter needs live frames: with on-demand repaint an idle app
# re-emits cached commands and the number freezes — request a repaint
# every frame (ctx.fps is an EMA over frame times, so it settles on
# the steady display rate instead of the full-frame rate).

require "../src/egui/driver_selector"

class FpsMeterApp < Egui::App
  TITLE_SIZE = 24.0
  NUMBER_SIZE = 72.0

  def update(ctx : Egui::Context) : Nil
    ctx.request_repaint

    ctx.central_panel(scroll: false) do |ui|
      # Center the two-line block vertically: skip half of the leftover
      # space above it (each line is font_size * LINE_H_FACTOR tall).
      # `align: :center` then centers both lines horizontally — the
      # galley shifts by the slack inside the full-width rows.
      block_h = (TITLE_SIZE + NUMBER_SIZE) * Egui::Fonts::LINE_H_FACTOR
      ui.allocate_space(Egui::Vec2.new(
        ui.available_width,
        {(ui.available_height - block_h) / 2.0, 0.0}.max))

      ui.rich(Egui::RichText.new("FPS").size(TITLE_SIZE),
        wrap: false, align: :center)
      ui.rich(Egui::RichText.new("%.1f" % ctx.fps).size(NUMBER_SIZE),
        wrap: false, align: :center)
    end
  end
end

Egui.run(FpsMeterApp.new, title: "egui-cr — FPS meter",
  inspector: :hidden)
