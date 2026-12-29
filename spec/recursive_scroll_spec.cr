# recursive_scroll_spec.cr — RECURSIVE wheel chaining (the browser
# overflow rule): nested scrollables cut the frame's wheel delta along
# the containment chain under the pointer, innermost first; whatever a
# container cannot consume (its headroom to the edge) flows OUTWARD —
# wheeling over an exhausted inner scroll keeps the page moving (the
# double-scroll dead-zone regression). A stepper sink (NumberInput)
# BLOCKS the chain: the wheel steps it, the page under it stands still.
#
# Determinism: the precise trackpad stream goes through
# KineticScroller#direct (no velocity, no glide) — exact arithmetic,
# 1 notch-unit of scroll = PRECISE_SCALE (4) points.
require "spec"
require "../src/egui"

# Deterministic arithmetic: the precise stream normally rides the
# Fix-Your-Timestep grid (EMA) — off here, no other spec exercises it.
Egui::ScrollArea.grid_scroll = false

RSC_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

class RscApp
  @t = 0.0

  def frame(ctx : Egui::Context,
            events : Array(Egui::Event) = [] of Egui::Event) : Nil
    @t += 1.0 / 60.0
    ctx.begin_frame(Egui::RawInput.new(RSC_SCREEN, events, @t))
    ctx.central_panel do |ui|
      Egui::ScrollArea.new(400.0, :overlay, :right, nil,
        Egui::Id.from("rsc-outer")).show(ui) do |page|
        Egui::ScrollArea.new(120.0, :overlay, :right, nil,
          Egui::Id.from("rsc-inner")).show(page) do |list|
          20.times { |i| list.label("Строка ##{i}") }
        end
        15.times { |i| page.label("Ниже ##{i}") }
      end
    end
    ctx.end_frame
  end
end

class Rsc3App
  @t = 0.0

  def frame(ctx : Egui::Context,
            events : Array(Egui::Event) = [] of Egui::Event) : Nil
    @t += 1.0 / 60.0
    ctx.begin_frame(Egui::RawInput.new(RSC_SCREEN, events, @t))
    ctx.central_panel do |ui|
      Egui::ScrollArea.new(400.0, :overlay, :right, nil,
        Egui::Id.from("r3-outer")).show(ui) do |page|
        Egui::ScrollArea.new(200.0, :overlay, :right, nil,
          Egui::Id.from("r3-mid")).show(page) do |mid|
          Egui::ScrollArea.new(80.0, :overlay, :right, nil,
            Egui::Id.from("r3-deep")).show(mid) do |deep|
            12.times { |i| deep.label("Глубоко ##{i}") }
          end
          8.times { |i| mid.label("Средне ##{i}") }
        end
        10.times { |i| page.label("Снаружи ##{i}") }
      end
    end
    ctx.end_frame
  end
end

private def rsc_offset(ctx : Egui::Context, name : String) : Float64
  Egui::ScrollArea.offset(ctx, Egui::Id.from(name)).y
end

private def rsc_max(ctx : Egui::Context, name : String) : Float64
  Egui::ScrollArea.max_offset_y(ctx, Egui::Id.from(name))
end

private def rsc_wheel(pts : Float64) : Array(Egui::Event)
  [Egui::Event.pointer_moved(Egui::Pos2.new(400.0, 60.0)),
   Egui::Event.scroll(Egui::Vec2.new(0.0, pts / Egui::ScrollArea::PRECISE_SCALE),
     precise: true)]
end

describe "recursive wheel chaining" do
  it "innermost scroll eats the delta while it has headroom" do
    ctx = Egui::Context.new
    app = RscApp.new
    3.times { app.frame(ctx) }

    app.frame(ctx, rsc_wheel(40.0))
    rsc_offset(ctx, "rsc-inner").should eq(40.0)
    rsc_offset(ctx, "rsc-outer").should eq(0.0)
  end

  it "at the inner edge the remainder flows OUTWARD (no dead zone)" do
    ctx = Egui::Context.new
    app = RscApp.new
    3.times { app.frame(ctx) }

    # Wheel down far past the inner list's extent.
    40.times { app.frame(ctx, rsc_wheel(40.0)) }

    inner_max = rsc_max(ctx, "rsc-inner")
    rsc_offset(ctx, "rsc-inner").should eq(inner_max)
    rsc_offset(ctx, "rsc-outer").should be > 0.0
  end

  it "chains BOTH ways: wheel up at the inner top scrolls the page back" do
    ctx = Egui::Context.new
    app = RscApp.new
    3.times { app.frame(ctx) }
    40.times { app.frame(ctx, rsc_wheel(40.0)) }

    80.times { app.frame(ctx, rsc_wheel(-40.0)) }

    rsc_offset(ctx, "rsc-inner").should eq(0.0)
    rsc_offset(ctx, "rsc-outer").should eq(0.0)
  end

  it "cuts the delta ACROSS the edge: inner takes its room, outer the rest" do
    ctx = Egui::Context.new
    app = RscApp.new
    3.times { app.frame(ctx) }

    inner_max = rsc_max(ctx, "rsc-inner")
    # One event just past the inner list's headroom: the inner takes
    # ALL of it, the page takes the remainder — same frame.
    app.frame(ctx, rsc_wheel(inner_max + 50.0))
    rsc_offset(ctx, "rsc-inner").should eq(inner_max)
    rsc_offset(ctx, "rsc-outer").should eq(50.0)
  end

  it "chains recursively through three levels" do
    ctx = Egui::Context.new
    app = Rsc3App.new
    3.times { app.frame(ctx) }

    40.times { app.frame(ctx, rsc_wheel(40.0)) }
    rsc_offset(ctx, "r3-deep").should be_close(rsc_max(ctx, "r3-deep"), 0.01)
    rsc_offset(ctx, "r3-mid").should be_close(rsc_max(ctx, "r3-mid"), 0.01)
    rsc_offset(ctx, "r3-outer").should be > 0.0

    80.times { app.frame(ctx, rsc_wheel(-40.0)) }
    rsc_offset(ctx, "r3-deep").should be_close(0.0, 0.01)
    rsc_offset(ctx, "r3-mid").should be_close(0.0, 0.01)
    rsc_offset(ctx, "r3-outer").should be_close(0.0, 0.01)
  end

  it "a stepper sink blocks the chain: NumberInput eats the wheel" do
    ctx = Egui::Context.new
    t = 0.0
    value = 7
    ni_center = nil
    3.times do
      t += 1.0 / 60.0
      ctx.begin_frame(Egui::RawInput.new(RSC_SCREEN, [] of Egui::Event, t))
      ctx.central_panel do |ui|
        Egui::ScrollArea.new(400.0, :overlay, :right, nil,
          Egui::Id.from("rni-outer")).show(ui) do |page|
          r = page.number_input(value) { |v| value = v }
          ni_center = ctx.memory.widget_rects[r.id]?.try(&.center)
          20.times { |i| page.label("Ниже ##{i}") }
        end
      end
      ctx.end_frame
    end

    # Wheel over the NumberInput (its own rect): it steps (one step per
    # wheel frame), the page under it stands still.
    pos = ni_center.not_nil!
    2.times do
      evs = [Egui::Event.pointer_moved(pos),
             Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))]
      t += 1.0 / 60.0
      ctx.begin_frame(Egui::RawInput.new(RSC_SCREEN, evs, t))
      ctx.central_panel do |ui|
        Egui::ScrollArea.new(400.0, :overlay, :right, nil,
          Egui::Id.from("rni-outer")).show(ui) do |page|
          page.number_input(value) { |v| value = v }
          20.times { |i| page.label("Ниже ##{i}") }
        end
      end
      ctx.end_frame
    end

    value.should eq(9) # stepped by the two wheel frames
    rsc_offset(ctx, "rni-outer").should eq(0.0) # the page did NOT move
  end
end
