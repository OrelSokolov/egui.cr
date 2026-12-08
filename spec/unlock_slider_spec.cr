# UnlockSlider: drag past the threshold unlocks (fires once), an
# early release springs back, dragging back re-locks; geometry and
# style keys resolve through the `unlock_slider` class; the exml tag
# renders and fires its on_unlock action.
require "spec"
require "../src/egui"

# File-prefixed on purpose — see exml_mobile_spec.cr: the whole spec
# directory compiles as one program, bare top-level names collide.
UNLOCK_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

def us_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event,
             time : Float64 = 0.016, &)
  ctx.begin_frame(Egui::RawInput.new(UNLOCK_SCREEN, events, time))
  yield ctx
  ctx.end_frame
end

# The exml node path of the demo page's only unlock_slider (the
# per-id phase machine keys on it).
SLIDER_PATH = "/exml[0]/page[0]:root/root/central[0]/unlock_slider[1]"

describe Egui::UnlockSlider do
  it "fills the available width at the default height" do
    ctx = Egui::Context.new
    rect = nil
    available = 0.0
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        available = ui.available_width
        rect = ui.unlock_slider(id: "us1").rect
      end
    end
    r = rect.not_nil!
    r.width.should eq(available)
    r.height.should eq(Egui::UnlockSlider::DEFAULT_TRACK_H)
  end

  it "resolves the unlock_slider class style keys" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("unlock_slider", Egui::StyleVars{
      "height"     => 48.0,
      "knob_width" => 60.0,
    })
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        r = ui.unlock_slider(id: "us2").rect
        r.height.should eq(48.0)
      end
    end
  end

  it "unlocks (and fires once) when dragged past the threshold" do
    ctx = Egui::Context.new
    rect = nil
    unlocks = 0
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        rect = ui.unlock_slider(id: "us3") { unlocks += 1 }.rect
      end
    end
    r = rect.not_nil!

    # Press at the knob's home, drag to the far end, release.
    events = [Egui::Event.pointer_moved(Egui::Pos2.new(r.left + 10.0, r.center.y)),
              Egui::Event.pointer_pressed(Egui::Pos2.new(r.left + 10.0, r.center.y))]
    us_frame(ctx, events) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "us3") { unlocks += 1 }
      end
    end
    us_frame(ctx, events: [Egui::Event.pointer_moved(Egui::Pos2.new(r.right - 5.0, r.center.y))]) do
      ctx.window("demo") do |ui|
        resp = ui.unlock_slider(id: "us3") { unlocks += 1 }
        resp.changed?.should be_false # fires on release, not mid-drag
      end
    end
    us_frame(ctx, events: [Egui::Event.pointer_released(Egui::Pos2.new(r.right - 5.0, r.center.y))]) do
      ctx.window("demo") do |ui|
        resp = ui.unlock_slider(id: "us3") { unlocks += 1 }
        resp.changed?.should be_true
      end
    end
    unlocks.should eq(1)
    Egui::UnlockSlider.reset("us3")
  end

  it "springs back when released before the threshold" do
    ctx = Egui::Context.new
    rect = nil
    unlocks = 0
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        rect = ui.unlock_slider(id: "us4") { unlocks += 1 }.rect
      end
    end
    r = rect.not_nil!
    mid = r.left + r.width * 0.3
    events = [Egui::Event.pointer_moved(Egui::Pos2.new(r.left + 10.0, r.center.y)),
              Egui::Event.pointer_pressed(Egui::Pos2.new(r.left + 10.0, r.center.y))]
    us_frame(ctx, events) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "us4") { unlocks += 1 }
      end
    end
    us_frame(ctx, events: [Egui::Event.pointer_moved(Egui::Pos2.new(mid, r.center.y))]) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "us4") { unlocks += 1 }
      end
    end
    us_frame(ctx, events: [Egui::Event.pointer_released(Egui::Pos2.new(mid, r.center.y))]) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "us4") { unlocks += 1 }
      end
    end
    unlocks.should eq(0)
    Egui::UnlockSlider.reset("us4")
  end

  it "renders through the exml tag and fires on_unlock" do
    ctx = Egui::Context.new
    doc = Egui::Exml.parse(%(<exml>
      <page id="root/root" title="t">
        <central>
          <heading text="t"/>
          <unlock_slider welcome="Slide to unlock"
                         unlocked="Unlocked" on_unlock="go"/>
        </central>
      </page>
    </exml>))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    fired = 0
    rt.actions["go"] = ->{ fired += 1 }

    render = ->do
      renderer.render_routes(ctx, doc, rt)
    end
    us_frame(ctx) { render.call }
    # Locate the slider's track among the rendered widgets: the only
    # default-height element on the page.
    track = ctx.memory.widget_rects.values.find do |r|
      r.height == Egui::UnlockSlider::DEFAULT_TRACK_H
    end
    track.should_not be_nil
    t = track.not_nil!

    events = [Egui::Event.pointer_moved(Egui::Pos2.new(t.left + 10.0, t.center.y)),
              Egui::Event.pointer_pressed(Egui::Pos2.new(t.left + 10.0, t.center.y))]
    us_frame(ctx, events) { render.call }
    us_frame(ctx, events: [Egui::Event.pointer_moved(Egui::Pos2.new(t.right - 5.0, t.center.y))]) { render.call }
    us_frame(ctx, events: [Egui::Event.pointer_released(Egui::Pos2.new(t.right - 5.0, t.center.y))]) { render.call }
    fired.should eq(1)
  end

  it "parks in verifying on unlock and flips to verified on the flag" do
    ctx = Egui::Context.new
    rect = nil
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        rect = ui.unlock_slider(id: "usv", verify: true).rect
      end
    end
    r = rect.not_nil!

    # Drag to the end, release → unlocked + verifying (no flag yet).
    press = [Egui::Event.pointer_moved(Egui::Pos2.new(r.left + 10.0, r.center.y)),
             Egui::Event.pointer_pressed(Egui::Pos2.new(r.left + 10.0, r.center.y))]
    us_frame(ctx, press) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "usv", verify: true)
      end
    end
    us_frame(ctx, events: [Egui::Event.pointer_moved(Egui::Pos2.new(r.right - 5.0, r.center.y))]) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "usv", verify: true)
      end
    end
    us_frame(ctx, events: [Egui::Event.pointer_released(Egui::Pos2.new(r.right - 5.0, r.center.y))]) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "usv", verify: true)
      end
    end
    Egui::UnlockSlider.unlocked?("usv").should be_true
    Egui::UnlockSlider.verifying?("usv").should be_true
    Egui::UnlockSlider.verified?("usv").should be_false

    # The flag lands (the app's async check passed) → verified.
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        resp = ui.unlock_slider(id: "usv", verify: true, verified: true)
        resp.changed?.should be_true
      end
    end
    Egui::UnlockSlider.verifying?("usv").should be_false
    Egui::UnlockSlider.verified?("usv").should be_true
    # The flag going back false does not un-verify — verified is
    # terminal until a drag-back re-locks.
    us_frame(ctx) do
      ctx.window("demo") do |ui|
        ui.unlock_slider(id: "usv", verify: true, verified: false)
      end
    end
    Egui::UnlockSlider.verified?("usv").should be_true
    Egui::UnlockSlider.reset("usv")
  end

  it "runs the verify flow through the exml tag and the store flag" do
    ctx = Egui::Context.new
    doc = Egui::Exml.parse(%(<exml>
      <page id="root/root" title="t">
        <central>
          <heading text="t"/>
          <unlock_slider welcome="Slide to unlock"
                         verifying="Checking…" verified="{v}"
                         unlocked="Unlocked" on_unlock="go"/>
        </central>
      </page>
    </exml>))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    fired = 0
    rt.actions["go"] = ->{ fired += 1 }
    rt.bools["v"] = false
    # The path-keyed phase outlives a test (class-level @@states) — the
    # other exml test above unlocks the same node path; start clean.
    Egui::UnlockSlider.reset(SLIDER_PATH)

    render = ->{ renderer.render_routes(ctx, doc, rt) }
    us_frame(ctx) { render.call }
    track = ctx.memory.widget_rects.values.find do |r|
      r.height == Egui::UnlockSlider::DEFAULT_TRACK_H
    end
    t = track.not_nil!

    events = [Egui::Event.pointer_moved(Egui::Pos2.new(t.left + 10.0, t.center.y)),
              Egui::Event.pointer_pressed(Egui::Pos2.new(t.left + 10.0, t.center.y))]
    us_frame(ctx, events) { render.call }
    us_frame(ctx, events: [Egui::Event.pointer_moved(Egui::Pos2.new(t.right - 5.0, t.center.y))]) { render.call }
    us_frame(ctx, events: [Egui::Event.pointer_released(Egui::Pos2.new(t.right - 5.0, t.center.y))]) { render.call }
    fired.should eq(1)
    Egui::UnlockSlider.verifying?(SLIDER_PATH).should be_true

    # The app sets the store bool → the next frame reads verified.
    rt.bools["v"] = true
    us_frame(ctx) { render.call }
    Egui::UnlockSlider.verifying?(SLIDER_PATH).should be_false
    Egui::UnlockSlider.verified?(SLIDER_PATH).should be_true
    Egui::UnlockSlider.reset(SLIDER_PATH)
  end
end
