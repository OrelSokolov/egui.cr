# Painter#text(max_width:) — the CSS `text-overflow: ellipsis` for
# DIRECT painter callers (custom widgets that don't go through Label):
# the string is cut with "…" through the resolved Fonts stack before
# the TextCmd is emitted, and a :center/:right anchor shifts by the
# FITTED width. A bare painter (no text_fonts hook) keeps the text
# as given — benches/tests paint uncut.
require "spec"
require "../src/egui"

PAINTFIT_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 300.0))

def paintfit_frame(&app : Egui::Context ->) : Egui::Context
  ctx = Egui::Context.new
  ctx.begin_frame(Egui::RawInput.new(PAINTFIT_SCREEN, [] of Egui::Event, 0.016))
  yield ctx
  ctx.end_frame
  ctx
end

def paintfit_cmds(ctx : Egui::Context) : Array(Egui::TextCmd)
  ctx.painter.commands.select(Egui::TextCmd)
end

describe "Painter#text max_width" do
  it "truncates with an ellipsis through the resolved font stack" do
    ctx = paintfit_frame do |c|
      c.central_panel do |ui|
        ui.painter.text(Egui::Pos2.new(10.0, 50.0),
          "очень длинная строка которая не влезает", 12.0,
          Egui::Color32.rgb(0xFF, 0xFF, 0xFF), max_width: 60.0)
      end
    end
    t = paintfit_cmds(ctx).first.text
    t.ends_with?("…").should be_true
    t.size.should be < "очень длинная строка которая не влезает".size
  end

  it "keeps text that already fits" do
    ctx = paintfit_frame do |c|
      c.central_panel do |ui|
        ui.painter.text(Egui::Pos2.new(10.0, 50.0), "ok", 12.0,
          Egui::Color32.rgb(0xFF, 0xFF, 0xFF), max_width: 400.0)
      end
    end
    paintfit_cmds(ctx).first.text.should eq("ok")
  end

  it "a :center anchor shifts by the FITTED width" do
    ctx = paintfit_frame do |c|
      c.central_panel do |ui|
        ui.painter.text(Egui::Pos2.new(200.0, 50.0),
          "very long line that cannot fit", 12.0,
          Egui::Color32.rgb(0xFF, 0xFF, 0xFF), anchor: :center, max_width: 60.0)
      end
    end
    cmd = paintfit_cmds(ctx).first
    cmd.text.ends_with?("…").should be_true
    fitted_w = ctx.painter.text_measurer.not_nil!
      .call(cmd.text, 12.0, nil, false, false)
    cmd.pos.x.should be_close(200.0 - fitted_w / 2.0, 0.01)
  end

  it "emits nothing when not even the ellipsis fits" do
    ctx = paintfit_frame do |c|
      c.central_panel do |ui|
        ui.painter.text(Egui::Pos2.new(10.0, 50.0), "длинный текст", 12.0,
          Egui::Color32.rgb(0xFF, 0xFF, 0xFF), max_width: 1.0)
      end
    end
    paintfit_cmds(ctx).should be_empty
  end

  it "a bare painter without the text_fonts hook paints the text as given" do
    painter = Egui::Painter.new
    painter.text(Egui::Pos2.new(10.0, 10.0), "очень длинная строка", 12.0,
      Egui::Color32.rgb(0xFF, 0xFF, 0xFF), max_width: 30.0)
    painter.commands.select(Egui::TextCmd).first.text
      .should eq("очень длинная строка")
  end
end
