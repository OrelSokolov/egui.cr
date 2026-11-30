# ui.force_state (see Memory's forced-state scope): a pinned
# hover/active verdict without a pointer over the widget — the widget
# gallery's state toolbar rides on this. Only the VISUAL flags move:
# clicks, drags and focus keep reporting the real input, and a nil
# (the innermost scope) passes through to the actual pointer.

require "spec"
require "../src/egui"

FORCE_STATE_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

def force_state_frame(ctx : Egui::Context,
                      events : Array(Egui::Event) = [] of Egui::Event,
                      time : Float64 = 0.016, &)
  ctx.begin_frame(Egui::RawInput.new(FORCE_STATE_SCREEN, events, time))
  yield ctx
  ctx.end_frame
end

describe "ui.force_state" do
  it "pins hover and active with no pointer at all" do
    ctx = Egui::Context.new
    force_state_frame(ctx) do
      ctx.window("demo") do |ui|
        hover = nil
        ui.force_state("hover") { |cell| hover = cell.button("OK", id: "btn") }
        hover.not_nil!.hovered?.should be_true
        hover.not_nil!.active?.should be_false
        hover.not_nil!.clicked?.should be_false

        active = nil
        ui.force_state("active") { |cell| active = cell.button("OK", id: "btn2") }
        active.not_nil!.hovered?.should be_true
        active.not_nil!.active?.should be_true
        active.not_nil!.clicked?.should be_false
      end
    end
  end

  it "passes the real verdict through on nil" do
    ctx = Egui::Context.new
    rect = nil
    force_state_frame(ctx) do
      ctx.window("demo") do |ui|
        rect = ui.button("OK", id: "btn").rect
      end
    end
    at = rect.not_nil!.center
    events = [Egui::Event.pointer_moved(at)] of Egui::Event
    force_state_frame(ctx, events) do
      ctx.window("demo") do |ui|
        # The nearest scope is nil: the actual hover survives.
        resp = nil
        ui.force_state(nil) { |cell| resp = cell.button("OK", id: "btn") }
        resp.not_nil!.hovered?.should be_true
      end
    end
  end

  it "never fires clicks — only the visual flags are pinned" do
    ctx = Egui::Context.new
    fired = false
    force_state_frame(ctx) do
      ctx.window("demo") do |ui|
        ui.force_state("active") do |cell|
          fired = true if cell.button("OK", id: "btn").clicked?
        end
      end
    end
    fired.should be_false
  end

  it "still resolves dead (not a bogus state) while disabled" do
    ctx = Egui::Context.new
    force_state_frame(ctx) do
      ctx.window("demo") do |ui|
        # Disabled beats the pin: a grayed widget is never "hovered".
        ui.enabled(false) do |dead|
          resp = nil
          dead.force_state("hover") { |cell| resp = cell.button("OK", id: "btn") }
          resp.not_nil!.hovered?.should be_false
          resp.not_nil!.active?.should be_false
        end
      end
    end
  end
end
