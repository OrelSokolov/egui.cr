# The `inspecting` debug state (Widget#inspecting? /
# Context#set_inspecting): a translucent blue overlay painted OVER the
# marked widget's drawing at end_frame — "подсветить где этот виджет
# вообще находится". Two mark sources: the persistent per-id marks
# (the states panel's row picks) and the per-frame widget flags.
require "spec"
require "../src/egui"

INSPECT_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.zero, Egui::Vec2.new(400.0, 300.0))

def inspecting_frame(ctx : Egui::Context,
                     events : Array(Egui::Event) = [] of Egui::Event,
                     time : Float64 = 0.016, &app : Egui::Context ->)
  ctx.begin_frame(Egui::RawInput.new(INSPECT_SCREEN, events, time))
  yield ctx
  ctx.end_frame
end

def inspecting_overlay(ctx : Egui::Context) : Egui::RectCmd?
  ctx.painter.commands.select(Egui::RectCmd)
    .find { |r| r.fill == Egui::Context::INSPECTING_FILL }
end

describe "the inspecting debug state" do
  it "set_inspecting paints the translucent overlay over the widget" do
    ctx = Egui::Context.new
    inspecting_frame(ctx) { |c|
      c.window("w") { |ui| ui.button("OK", id: "save") }
    }
    ctx.set_inspecting(Egui::Id.from("save"))
    inspecting_frame(ctx, time: 0.032) { |c|
      c.window("w") { |ui| ui.button("OK", id: "save") }
    }
    overlay = inspecting_overlay(ctx).not_nil!
    button = ctx.memory.widget_rects[Egui::Id.from("save")].not_nil!
    overlay.rect.min.should eq(button.min)
    overlay.rect.max.should eq(button.max)
    overlay.stroke_color.should eq(Egui::Context::INSPECTING_STROKE)
  end

  it "a widget built with inspecting = true lights up for that frame" do
    ctx = Egui::Context.new
    inspecting_frame(ctx) { |c|
      c.window("w") do |ui|
        btn = Egui::Button.new("X", id: "marked")
        btn.inspecting = true
        ui.add(btn)
        ui.button("plain", id: "plain")
      end
    }
    overlay = inspecting_overlay(ctx).not_nil!
    marked = ctx.memory.widget_rects[Egui::Id.from("marked")].not_nil!
    overlay.rect.min.should eq(marked.min)
    overlay.rect.max.should eq(marked.max)
  end

  it "the overlay survives hidden frames and clear_inspecting drops it" do
    ctx = Egui::Context.new
    inspecting_frame(ctx) { |c|
      c.window("w") { |ui| ui.button("OK", id: "save") }
    }
    ctx.set_inspecting(Egui::Id.from("save"))
    ctx.inspecting?(Egui::Id.from("save")).should be_true

    # The widget left the frame (a state gate closed over it): the mark
    # survives, the overlay paints nothing.
    inspecting_frame(ctx, time: 0.032) { |c| c.window("w") { |ui| ui.label("gone") } }
    inspecting_overlay(ctx).should be_nil
    ctx.inspecting?(Egui::Id.from("save")).should be_true

    # Back on screen — lit again.
    inspecting_frame(ctx, time: 0.048) { |c|
      c.window("w") { |ui| ui.button("OK", id: "save") }
    }
    inspecting_overlay(ctx).should_not be_nil

    ctx.clear_inspecting
    inspecting_frame(ctx, time: 0.064) { |c|
      c.window("w") { |ui| ui.button("OK", id: "save") }
    }
    inspecting_overlay(ctx).should be_nil
    ctx.inspecting?(Egui::Id.from("save")).should be_false
  end

  it "a new pick replaces the previous mark" do
    ctx = Egui::Context.new
    inspecting_frame(ctx) { |c|
      c.window("w") do |ui|
        ui.button("A", id: "a")
        ui.button("B", id: "b")
      end
    }
    ctx.set_inspecting(Egui::Id.from("a"))
    ctx.set_inspecting(Egui::Id.from("b"))
    ctx.inspecting?(Egui::Id.from("a")).should be_false
    ctx.inspecting?(Egui::Id.from("b")).should be_true
    inspecting_frame(ctx, time: 0.032) { |c|
      c.window("w") do |ui|
        ui.button("A", id: "a")
        ui.button("B", id: "b")
      end
    }
    overlay = inspecting_overlay(ctx).not_nil!
    b = ctx.memory.widget_rects[Egui::Id.from("b")].not_nil!
    overlay.rect.min.should eq(b.min)
  end
end
