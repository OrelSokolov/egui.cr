# Spring overscroll (the rubber band) + the touch scroll profile:
# on the touch-first targets (Android/iOS) a fully-scrolled page can
# be dragged past its edge with damped resistance and springs back to
# it; a fast fling arriving at the edge carries its momentum into the
# same spring; the fling itself is hotter and coasts longer than the
# desktop wheel glide. The band engages for TOUCH input only — mouse
# input (the notched wheel, a mouse canvas drag) keeps the hard clamp
# even with overscroll on. Desktops keep the hard clamp — the
# ScrollArea specs force the mobile profile on and restore it after.

require "spec"
require "../src/egui"

OS_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 300.0))

# A frame with a 150px-tall scroll area of 40 buttons (scrollable), the
# scroll_drag_spec layout.
def os_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event,
             time : Float64 = 0.016)
  ctx.begin_frame(Egui::RawInput.new(OS_SCREEN, events, time))
  ui = Egui::Ui.new(ctx, Egui::Id.from("spec"), OS_SCREEN)
  ui.scroll_area(max_height: 150.0) do |area|
    40.times { |i| area.button("btn #{i}") }
  end
  ctx.end_frame
end

# The scroll area's stored offset (y) by id (the canvas sink registers
# first — its viewport is the tall rect).
def os_offset(ctx : Egui::Context) : Float64
  ctx.memory.data.get_vec2(
    ctx.memory.scroll_rects.each_key.first, Egui::Vec2.zero).y
end

# A BUTTON's rect (buttons are one line high, the canvas is 150 tall).
def os_button_rect(ctx : Egui::Context) : Egui::Rect
  ctx.memory.widget_rects.each_value.find { |r| r.height < 60.0 }.not_nil!
end

describe Egui::KineticScroller do
  it "rubber-bands a drag past the edge and springs back to it" do
    ctx = Egui::Context.new
    kin = Egui::KineticScroller.new(0.0, 0.0,
      Egui::History.new(2..128, 0.1),
      overscroll: true, rubber_depth: 100.0)

    # A 300px drag past the top edge shows far less than 300px — the
    # band resists, asymptotically capped at the rubber depth.
    kin.input(-300.0, 0.016, 500.0)
    kin.offset.should be < 0.0
    kin.offset.should be > -100.0

    # A second step compounds on the RAW position (still bounded) and
    # an overscrolled drag never latches a fling velocity.
    kin.input(-300.0, 0.032, 500.0)
    kin.offset.should be < 0.0
    kin.offset.should be > -100.0
    kin.velocity.should eq(0.0)

    # Release: the spring pulls the offset back to the edge exactly.
    300.times { kin.glide(0.016, 500.0, ctx) }
    kin.offset.should be_close(0.0, 0.01)
    kin.velocity.should eq(0.0)
  end

  it "carries a fling into the edge and settles back at it" do
    ctx = Egui::Context.new
    # A touch-profile flick: the band entry in #glide is touch-only
    # (a desktop-profile coast — a wheel release — stops dead at the
    # edge instead, see the wheel spec below).
    Egui::KineticScroller.touch_profile = true
    begin
      kin = Egui::KineticScroller.new(400.0, 2000.0,
        Egui::History.new(2..128, 0.1),
        overscroll: true, rubber_depth: 100.0)

      # Glide toward the bottom edge (max 500): once the step crosses
      # it, the offset enters the band instead of stopping dead…
      10.times { kin.glide(0.016, 500.0, ctx) }
      kin.offset.should be > 500.0

      # …and the spring hands the momentum back, settling exactly at the
      # edge.
      300.times { kin.glide(0.016, 500.0, ctx) }
      kin.offset.should be_close(500.0, 0.01)
      kin.velocity.should eq(0.0)
    ensure
      Egui::KineticScroller.touch_profile = false
    end
  end

  it "rubber-bands the precise trackpad stream and springs back" do
    ctx = Egui::Context.new
    kin = Egui::KineticScroller.new(0.0, 0.0,
      Egui::History.new(2..128, 0.1),
      overscroll: true, rubber_depth: 100.0)

    # The macOS trackpad stream (KineticScroller#direct) stretches the
    # band past the top edge too — the NSScrollView behavior.
    3.times { kin.direct(-200.0, 500.0) }
    kin.offset.should be < 0.0
    kin.offset.should be > -100.0

    # The stream ends: the return spring pulls back to the edge.
    300.times { kin.glide(0.016, 500.0, ctx) }
    kin.offset.should be_close(0.0, 0.01)
    kin.velocity.should eq(0.0)
  end

  it "absorbs the momentum tail — the release fires once, never sawtooths" do
    ctx = Egui::Context.new
    kin = Egui::KineticScroller.new(0.0, 0.0,
      Egui::History.new(2..128, 0.1),
      overscroll: true, rubber_depth: 100.0)

    # The gesture drag (fingers on the glass) stretches the band.
    3.times { kin.direct(-200.0, 500.0) }
    kin.offset.should be < 0.0

    # Lift-off: momentum keeps streaming, but #direct never sees it —
    # #momentum_release absorbs the tail and fires the return spring,
    # so the band returns to the edge WHILE the tail is still
    # streaming (the old path ate the tail with #direct, then
    # stranded the stretch once the stream died).
    40.times do |i|
      kin.momentum_release(-100.0 * (1.0 - i / 40.0), 0.016, 500.0, ctx)
    end
    # The bounce happened once (deeper than the drag's stretch, the
    # entry kick) and the settle is exact.
    50.times { kin.glide(0.016, 500.0, ctx) }
    kin.offset.should be_close(0.0, 0.01)
    kin.velocity.should eq(0.0)
  end

  it "absorbs late tail deltas at the edge — no re-plunge lurch" do
    ctx = Egui::Context.new
    kin = Egui::KineticScroller.new(0.0, 0.0,
      Egui::History.new(2..128, 0.1),
      overscroll: true, rubber_depth: 100.0)

    # The band engaged, bounced and settled at the top edge…
    3.times { kin.direct(-200.0, 500.0) }
    40.times { |i| kin.momentum_release(-100.0 * (1.0 - i / 40.0), 0.016, 500.0, ctx) }
    50.times { kin.glide(0.016, 500.0, ctx) }
    kin.offset.should be_close(0.0, 0.01)

    # …but the OS tail is STILL streaming: every delta must be
    # absorbed at the edge (in range + resting → nothing moves), never
    # re-crossed through #direct and never re-kicked — the sawtooth
    # the at-edge absorb exists to kill.
    20.times { kin.momentum_release(-60.0, 0.016, 500.0, ctx) }
    kin.offset.should be_close(0.0, 0.01)
    kin.velocity.should eq(0.0)
  end

  it "keeps the hard clamp without overscroll (desktop)" do
    ctx = Egui::Context.new
    kin = Egui::KineticScroller.new(400.0, 2000.0,
      Egui::History.new(2..128, 0.1))
    10.times { kin.glide(0.016, 500.0, ctx) }
    kin.offset.should eq(500.0)
    kin.velocity.should eq(0.0)
  end

  it "keeps the mouse wheel off the band — hard clamp even with overscroll" do
    ctx = Egui::Context.new
    kin = Egui::KineticScroller.new(0.0, 0.0,
      Egui::History.new(2..128, 0.1),
      overscroll: true, rubber_depth: 100.0)

    # Notched-wheel notches (touch: false — mouse input never engages
    # the rubber band) past the top edge: the plain hard clamp, no
    # stretch, no fling.
    3.times { |i| kin.input(-200.0, 0.016 * (i + 1), 500.0, touch: false) }
    kin.offset.should eq(0.0)
    kin.velocity.should eq(0.0)

    # A latched wheel coast crossing the edge stops dead at it too (the
    # #glide band entry is touch-profile only) — the pre-fix behavior
    # rubberized the notch stretch and bounced the coast.
    coast = Egui::KineticScroller.new(400.0, 2000.0,
      Egui::History.new(2..128, 0.1),
      overscroll: true, rubber_depth: 100.0)
    10.times { coast.glide(0.016, 500.0, ctx) }
    coast.offset.should eq(500.0)
    coast.velocity.should eq(0.0)
  end

  it "bounds a hard fling's bounce within the band tolerance" do
    ctx = Egui::Context.new
    Egui::KineticScroller.touch_profile = true
    begin
      # Small band (rubber 60) + the touch fling ceiling (6000 px/s):
      # the bounce must stay within the 3×rubber tolerance the stored
      # offset keeps (no hard clamp mid-flight) and settle at the edge.
      kin = Egui::KineticScroller.new(490.0, 6000.0,
        Egui::History.new(2..128, 0.1),
        overscroll: true, rubber_depth: 60.0)
      peak = 500.0
      400.times do |i|
        kin.glide(0.016, 500.0, ctx)
        peak = {peak, kin.offset}.max
        break if i > 0 && kin.velocity.zero? && kin.offset == 500.0
      end
      peak.should be > 500.0        # it did bounce
      peak.should be <= 500.0 + 60.0 * 3.0 # within the band tolerance
      kin.offset.should be_close(500.0, 0.01)
      kin.velocity.should eq(0.0)
    ensure
      Egui::KineticScroller.touch_profile = false
    end
  end

  it "touch profile flings hotter and coasts further" do
    ctx = Egui::Context.new
    Egui::KineticScroller.touch_profile = true
    begin
      kin = Egui::KineticScroller.new(0.0, 0.0,
        Egui::History.new(2..128, 0.1))
      kin.input(300.0, 0.0, 1_000_000.0)
      kin.input(300.0, 0.016, 1_000_000.0)
      v_touch = kin.velocity
      100.times { kin.glide(0.016, 1_000_000.0, ctx) }
      d_touch = kin.offset

      Egui::KineticScroller.touch_profile = false
      kin2 = Egui::KineticScroller.new(0.0, 0.0,
        Egui::History.new(2..128, 0.1))
      kin2.input(300.0, 0.0, 1_000_000.0)
      kin2.input(300.0, 0.016, 1_000_000.0)
      v_desk = kin2.velocity
      100.times { kin2.glide(0.016, 1_000_000.0, ctx) }
      d_desk = kin2.offset

      v_touch.should be > v_desk
      # Distance MOVED by the same 300px×2 impulse: the touch glide
      # coasts several times further (both offsets include the 600px
      # the inputs themselves moved).
      (d_touch - 600.0).should be > (d_desk - 600.0) * 5.0
    ensure
      Egui::KineticScroller.touch_profile = false
    end
  end
end

describe "ScrollArea rubber band" do
  it "a finger drag past the top edge stretches and springs back" do
    Egui::ScrollArea.overscroll = true
    begin
      ctx = Egui::Context.new
      2.times { |i| os_frame(ctx, time: 0.016 * (i + 1)) }
      btn_rect = os_button_rect(ctx)
      grab = Egui::Pos2.new(btn_rect.right + 10.0, btn_rect.top + 4.0)

      # Press on the empty canvas and pull DOWN 80px: the offset goes
      # negative (the content follows the finger past the top edge),
      # resisted — visibly less than 80px. The events are from_touch
      # (a finger): the band engages for touch drags only — a mouse
      # drag keeps the hard clamp.
      os_frame(ctx, [Egui::Event.pointer_moved(grab, from_touch: true),
        Egui::Event.pointer_pressed(grab, from_touch: true)], 0.048)
      pulled = Egui::Pos2.new(grab.x, grab.y + 80.0)
      os_frame(ctx, [Egui::Event.pointer_moved(pulled, from_touch: true)], 0.064)
      os_offset(ctx).should be < 0.0
      os_offset(ctx).should be > -80.0

      # Release: the spring returns the content to the top edge.
      os_frame(ctx, [Egui::Event.pointer_released(pulled, from_touch: true)], 0.080)
      100.times { |i| os_frame(ctx, time: 0.080 + 0.016 * (i + 1)) }
      os_offset(ctx).should be_close(0.0, 0.01)
    ensure
      Egui::ScrollArea.overscroll = false
    end
  end

  it "exposes the live overshoot for pull-to-refresh" do
    Egui::ScrollArea.overscroll = true
    begin
      ctx = Egui::Context.new
      2.times { |i| os_frame(ctx, time: 0.016 * (i + 1)) }
      area_id = ctx.memory.scroll_rects.each_key.first
      Egui::ScrollArea.overscroll_y(ctx, area_id).should eq(0.0)

      btn_rect = os_button_rect(ctx)
      grab = Egui::Pos2.new(btn_rect.right + 10.0, btn_rect.top + 4.0)
      os_frame(ctx, [Egui::Event.pointer_moved(grab, from_touch: true),
        Egui::Event.pointer_pressed(grab, from_touch: true)], 0.048)
      pulled = Egui::Pos2.new(grab.x, grab.y + 60.0)
      os_frame(ctx, [Egui::Event.pointer_moved(pulled, from_touch: true)], 0.064)

      Egui::ScrollArea.overscroll_y(ctx, area_id).should be < 0.0
    ensure
      Egui::ScrollArea.overscroll = false
    end
  end

  it "releases the band on trackpad lift-off — momentum never strands it" do
    Egui::ScrollArea.overscroll = true
    begin
      ctx = Egui::Context.new
      2.times { |i| os_frame(ctx, time: 0.016 * (i + 1)) }
      btn_rect = os_button_rect(ctx)
      hover = Egui::Pos2.new(btn_rect.right + 10.0, btn_rect.top + 4.0)
      t = 0.048
      os_frame(ctx, [Egui::Event.pointer_moved(hover)], t)

      # Trackpad drag past the top edge (gesture phase — fingers on
      # the glass): the band stretches with the finger.
      3.times do |i|
        t += 0.016
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, -9.0), true,
          gesture: true)], t)
      end
      held = os_offset(ctx)
      held.should be < 0.0

      # A resting finger (zero-delta gesture frames) holds the stretch.
      2.times do
        t += 0.016
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.zero, true,
          gesture: true)], t)
      end
      os_offset(ctx).should be < 0.0

      # Lift-off (the terminal ENDED bit), then the OS momentum tail:
      # the release FIRES the spring — the tail's deltas must not push
      # the content deeper nor strand the stretched band (the pre-fix
      # freeze: the last event frame never bought another frame, so
      # the return spring never ran).
      t += 0.016
      os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.zero, true, ended: true)], t)
      30.times do |i|
        t += 0.016
        amt = -3.0 * (1.0 - i / 30.0)
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, amt), true,
          momentum: true)], t)
      end
      # The spring ran DURING the tail — the band is on its way back
      # (the old #direct path left it deeper than the hold, frozen).
      os_offset(ctx).should be > held

      # Idle frames finish the settle exactly at the edge.
      100.times { |i| os_frame(ctx, time: t + 0.016 * (i + 1)) }
      os_offset(ctx).should be_close(0.0, 0.01)
    ensure
      Egui::ScrollArea.overscroll = false
    end
  end

  it "bounces a momentum fling off the edge once, then rests there" do
    Egui::ScrollArea.overscroll = true
    begin
      ctx = Egui::Context.new
      2.times { |i| os_frame(ctx, time: 0.016 * (i + 1)) }
      btn_rect = os_button_rect(ctx)
      hover = Egui::Pos2.new(btn_rect.right + 10.0, btn_rect.top + 4.0)
      t = 0.048
      os_frame(ctx, [Egui::Event.pointer_moved(hover)], t)

      # Scroll into the content (gesture phase), then a fling up: the
      # momentum stream crosses the top edge — the bounce engages once
      # (the entry kick, depth ∝ the fling's speed) and the spring
      # returns the content to the edge while the tail decays.
      3.times do
        t += 0.016
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, 9.0), true,
          gesture: true)], t)
      end
      depth = 0.0
      30.times do |i|
        t += 0.016
        amt = -8.0 * {1.0 - i / 30.0, 0.05}.max
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, amt), true,
          momentum: true)], t)
        depth = {depth, os_offset(ctx)}.min
      end
      depth.should be < 0.0 # it did bounce past the top edge
      os_offset(ctx).should be_close(0.0, 0.5)

      # The tail is STILL live after the settle: every late delta is
      # absorbed at the edge — no re-cross, no re-plunge sawtooth.
      10.times do
        t += 0.016
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, -1.0), true,
          momentum: true)], t)
      end
      os_offset(ctx).should be_close(0.0, 0.5)
    ensure
      Egui::ScrollArea.overscroll = false
    end
  end

  it "the notched mouse wheel never engages the band" do
    Egui::ScrollArea.overscroll = true
    begin
      ctx = Egui::Context.new
      2.times { |i| os_frame(ctx, time: 0.016 * (i + 1)) }
      btn_rect = os_button_rect(ctx)
      hover = Egui::Pos2.new(btn_rect.right + 10.0, btn_rect.top + 4.0)
      t = 0.048
      os_frame(ctx, [Egui::Event.pointer_moved(hover)], t)

      # Notched-wheel frames (no precise/gesture bits — the mouse):
      # 60px per notch × 50 notches runs far past the bottom edge. The
      # offset rests exactly at the edge — never rubberized past it
      # (the pre-fix code stretched the band on the notch deltas).
      5.times do
        t += 0.016
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, 10.0))], t)
      end
      area_id = ctx.memory.scroll_rects.each_key.first
      content = ctx.memory.data.get_vec2(area_id.child(0), Egui::Vec2.zero)
      max_off = {content.y - 150.0, 0.0}.max
      os_offset(ctx).should eq(max_off)

      # Wheel back up past the top edge: the hard clamp at 0.
      5.times do
        t += 0.016
        os_frame(ctx, [Egui::Event.scroll(Egui::Vec2.new(0.0, -10.0))], t)
      end
      os_offset(ctx).should eq(0.0)

      # Idle frames: nothing springs back — nothing ever stretched.
      20.times { |i| os_frame(ctx, time: t + 0.016 * (i + 1)) }
      os_offset(ctx).should eq(0.0)
    ensure
      Egui::ScrollArea.overscroll = false
    end
  end

  it "a mouse drag on the canvas keeps the hard clamp — touch only" do
    Egui::ScrollArea.overscroll = true
    begin
      ctx = Egui::Context.new
      2.times { |i| os_frame(ctx, time: 0.016 * (i + 1)) }
      btn_rect = os_button_rect(ctx)
      grab = Egui::Pos2.new(btn_rect.right + 10.0, btn_rect.top + 4.0)

      # The same pull-down as the finger spec, but WITHOUT from_touch
      # (a mouse dragging the empty canvas): the offset never leaves
      # the range — the band engages for fingers only.
      os_frame(ctx, [Egui::Event.pointer_moved(grab),
        Egui::Event.pointer_pressed(grab)], 0.048)
      pulled = Egui::Pos2.new(grab.x, grab.y + 80.0)
      os_frame(ctx, [Egui::Event.pointer_moved(pulled)], 0.064)
      os_offset(ctx).should eq(0.0)

      os_frame(ctx, [Egui::Event.pointer_released(pulled)], 0.080)
      20.times { |i| os_frame(ctx, time: 0.080 + 0.016 * (i + 1)) }
      os_offset(ctx).should eq(0.0)
    ensure
      Egui::ScrollArea.overscroll = false
    end
  end
end
