# Context#modal with a body taller than the screen: the card must
# fit the screen (its footer buttons stay clickable) and the body
# scrolls instead of running past the bottom edge. A short dialog
# never enters the scroll path — its layout is the plain one.
require "spec"
require "../src/egui"

MS_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

private def ms_frame(ctx : Egui::Context, events = [] of Egui::Event,
                     &app : Egui::Context ->)
  raw = Egui::RawInput.new(MS_SCREEN, events, 0.016)
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

describe "modal (tall body)" do
  it "fits the screen and keeps its footer buttons on it" do
    ctx = Egui::Context.new
    show = ->(c : Egui::Context) do
      c.modal("tall", title: "Tall", buttons: ["OK"]) do |ui|
        60.times { |i| ui.label("Line #{i}") }
      end
    end
    # Frame 1 measures the overflow, frame 2 renders the scroll body.
    3.times { ms_frame(ctx, &show) }
    size = ctx.memory.layer_sizes[Egui::Id.from("modal/tall")].not_nil!
    size.y.should be <= MS_SCREEN.height
    ok = ctx.painter.commands.select(Egui::TextCmd).find(&.text.==("OK")).not_nil!
    # The button sits inside the screen, below the scrolled body.
    ok.pos.y.should be < MS_SCREEN.height
    ok.pos.y.should be > 100.0
    # The body's head is visible; the tail is scrolled out of the viewport.
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("Line 0")
    texts.should_not contain("Line 59")
  end

  it "leaves a short dialog in the plain layout" do
    ctx = Egui::Context.new
    show = ->(c : Egui::Context) do
      c.modal("short", title: "Short", buttons: ["OK"]) { |ui| ui.label("One line") }
    end
    3.times { ms_frame(ctx, &show) }
    size = ctx.memory.layer_sizes[Egui::Id.from("modal/short")].not_nil!
    # Content-sized (the min height floor), nowhere near the screen.
    size.y.should be < MS_SCREEN.height / 2.0
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("One line")
    texts.should contain("OK")
  end
end
