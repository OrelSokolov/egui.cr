require "spec"
require "../src/egui"

CORE_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

def raw_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event, time : Float64 = 0.016)
  raw = Egui::RawInput.new(CORE_SCREEN, events, time)
  ctx.begin_frame(raw)
end

describe Egui::Context do
  it "runs a frame: window + label + button produce paint commands" do
    ctx = Egui::Context.new
    button_rect = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      ui.label("Hello World!")
      r = ui.button("Click me")
      button_rect = r.rect
    end
    ctx.end_frame

    cmds = ctx.painter.commands
    cmds.size.should be > 0
    texts = cmds.select(Egui::TextCmd)
    texts.map(&.text).should contain("Hello World!")
    texts.map(&.text).should contain("demo")
    # window background must be *under* the contents (reserved index)
    cmds.first.should be_a(Egui::RectCmd)
    rects = cmds.select(Egui::RectCmd)
    rects.any? { |c| c.fill == ctx.style.visuals.window_fill }.should be_true
    button_rect.not_nil!.width.should be > 0
  end

  it "reports hover over the button" do
    ctx = Egui::Context.new
    center = nil

    2.times do |i|
      events = i == 1 ? [Egui::Event.pointer_moved(center.not_nil!)] : [] of Egui::Event
      raw_frame(ctx, events: events, time: 0.016 * (i + 1))
      hovered = false
      ctx.window("demo") do |ui|
        ui.label("Hello World!")
        r = ui.button("Click me")
        center = r.rect.center
        hovered = r.hovered?
      end
      ctx.end_frame
      hovered.should be_true if i == 1
    end
  end

  it "reports a click on press+release over the button" do
    ctx = Egui::Context.new
    center = nil

    # frame 1: layout only, learn where the button is
    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      ui.label("Hello World!")
      center = ui.button("Click me").rect.center
    end
    ctx.end_frame

    # frame 2: move + press
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!), Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    clicked = pressed = false
    ctx.window("demo") do |ui|
      ui.label("Hello World!")
      r = ui.button("Click me")
      clicked = r.clicked?
      pressed = r.pressed?
    end
    ctx.end_frame
    clicked.should be_false
    pressed.should be_true

    # frame 3: release — the click lands
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    ctx.window("demo") do |ui|
      ui.label("Hello World!")
      clicked = ui.button("Click me").clicked?
    end
    ctx.end_frame
    clicked.should be_true
  end

  it "does not click when press started outside the widget" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      center = ui.button("Click me").rect.center
    end
    ctx.end_frame

    outside = center.not_nil! + Egui::Vec2.new(-80.0, 0.0)
    # press outside, release over the button — must NOT count as a click
    raw_frame(ctx, events: [Egui::Event.pointer_pressed(outside)], time: 0.032)
    ctx.window("demo") { |ui| ui.button("Click me") }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    clicked = false
    ctx.window("demo") do |ui|
      clicked = ui.button("Click me").clicked?
    end
    ctx.end_frame
    clicked.should be_false
  end

  it "keeps hover on a frame with no pointer events (no flicker)" do
    ctx = Egui::Context.new
    center = nil

    # frame 1: layout, learn the button rect
    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      center = ui.button("Click me").rect.center
    end
    ctx.end_frame

    # frame 2: move over the button → hovered
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!)], time: 0.032)
    hovered = false
    ctx.window("demo") do |ui|
      hovered = ui.button("Click me").hovered?
    end
    ctx.end_frame
    hovered.should be_true

    # frame 3: NO events at all (pointer idle) — hover must persist
    raw_frame(ctx, time: 0.048)
    ctx.window("demo") do |ui|
      hovered = ui.button("Click me").hovered?
    end
    ctx.end_frame
    hovered.should be_true
  end

  it "keeps the button pressed-down state across eventless frames" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      center = ui.button("Click me").rect.center
    end
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.button("Click me") }
    ctx.end_frame

    # frame with no events while still holding the button
    raw_frame(ctx, time: 0.048)
    active = false
    ctx.window("demo") do |ui|
      active = ui.button("Click me").active?
    end
    ctx.end_frame
    active.should be_true
  end

  it "changes label text from app state between frames" do
    ctx = Egui::Context.new
    count = 0

    2.times do |i|
      raw_frame(ctx, time: 0.016 * (i + 1))
      ctx.window("counter") do |ui|
        ui.label("Hello World!")
        if ui.button("Click me").clicked?
          count += 1
        end
        ui.label("count: #{count}")
      end
      ctx.end_frame
    end
    count.should eq(0)

    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("count: 0")
  end
end

# A raw drag-sensing box for interaction specs.
class DragBox
  include Egui::Widget

  def ui(ui : Egui::Ui) : Egui::Response
    rect = ui.allocate_at_least(Egui::Vec2.new(100.0, 30.0))
    ui.interact(rect, ui.next_widget_id, Egui::Sense.drag)
  end
end

describe "system state" do
  it "IdTypeMap persists across frames and prunes dead widgets" do
    ctx = Egui::Context.new
    id = Egui::Id.from("widget/state")
    cell = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(10.0, 10.0))

    # write state from an used widget (that's the real pattern — widgets
    # write while they run; pruning keys off this frame's used ids)
    raw_frame(ctx, time: 0.016)
    ctx.window("demo") { |ui| ui.label("hi") }
    ctx.memory.interact(id, cell, Egui::Sense.click)
    ctx.memory.data.set_string(id, "persist-me")
    ctx.end_frame
    ctx.memory.data.get_string(id).should eq("persist-me")

    # next frame the widget still exists → kept
    raw_frame(ctx, time: 0.032)
    ctx.memory.interact(id, cell, Egui::Sense.click)
    ctx.end_frame
    ctx.memory.data.get_string(id).should eq("persist-me")

    # frame without the widget → pruned (egui end_pass(used_ids))
    raw_frame(ctx, time: 0.048)
    ctx.window("demo") { |ui| ui.label("hi") }
    ctx.end_frame
    ctx.memory.data.get_string(id, "gone").should eq("gone")
  end

  it "classifies double and triple clicks" do
    ctx = Egui::Context.new
    center = nil
    counts = [] of Int32

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") { |ui| center = ui.button("B").rect.center }
    ctx.end_frame

    t = 0.032
    4.times do
      raw_frame(ctx, events: [Egui::Event.pointer_pressed(center.not_nil!)], time: t += 0.016)
      ctx.window("demo") { |ui| ui.button("B") }
      ctx.end_frame
      raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: t += 0.016)
      ctx.window("demo") do |ui|
        r = ui.button("B")
        counts << r.click_count if r.clicked?
      end
      ctx.end_frame
    end
    counts.should eq([1, 2, 3, 1])
  end

  it "drags a drag-sensing widget and reports drag_delta" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") { |ui| center = DragBox.new.ui(ui).rect.center }
    ctx.end_frame

    # press
    raw_frame(ctx, events: [Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| DragBox.new.ui(ui) }
    ctx.end_frame

    # move 12px — beyond CLICK_MAX_DIST, becomes a drag
    moved = center.not_nil! + Egui::Vec2.new(12.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(moved)], time: 0.048)
    dragged = false
    delta = Egui::Vec2.zero
    ctx.window("demo") do |ui|
      r = DragBox.new.ui(ui)
      dragged = r.dragged?
      delta = r.drag_delta
    end
    ctx.end_frame
    dragged.should be_true
    delta.x.should be > 0

    # release → drag_stopped
    raw_frame(ctx, events: [Egui::Event.pointer_released(moved)], time: 0.064)
    stopped = false
    ctx.window("demo") { |ui| stopped = DragBox.new.ui(ui).drag_stopped? }
    ctx.end_frame
    stopped.should be_true
  end

  it "suppresses a click when the pointer moved too much" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") { |ui| center = ui.button("B").rect.center }
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.button("B") }
    ctx.end_frame

    moved = center.not_nil! + Egui::Vec2.new(8.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(moved)], time: 0.048)
    ctx.window("demo") { |ui| ui.button("B") }
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_released(moved)], time: 0.064)
    clicked = false
    ctx.window("demo") { |ui| clicked = ui.button("B").clicked? }
    ctx.end_frame
    clicked.should be_false
  end

  it "CollapsingHeader keeps open state in system state, not app state" do
    ctx = Egui::Context.new
    header_center = nil

    # closed by default: body not laid out
    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      Egui::CollapsingHeader.new("Head").show(ui) do |body|
        body.label("INSIDE")
      end
    end
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should_not contain("INSIDE")

    # learn header rect, then click it open
    raw_frame(ctx, time: 0.032)
    ctx.window("demo") do |ui|
      Egui::CollapsingHeader.new("Head").show(ui) { |body| body.label("INSIDE") }
      header_center = ui.cursor # unused placeholder
    end
    ctx.end_frame

    # learn the header rect from memory: the full-width content row
    # (width ≈ 360-2*pad = 340; the title bar is 380 wide — skip it)
    rects = ctx.memory.widget_rects
    header_rect = rects.values.find do |r|
      r.width > 100 && r.width < 370 && r.height < 40
    end.not_nil!
    center = header_rect.center

    raw_frame(ctx, events: [Egui::Event.pointer_pressed(center)], time: 0.048)
    ctx.window("demo") do |ui|
      Egui::CollapsingHeader.new("Head").show(ui) { |body| body.label("INSIDE") }
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(center)], time: 0.064)
    ctx.window("demo") do |ui|
      Egui::CollapsingHeader.new("Head").show(ui) { |body| body.label("INSIDE") }
    end
    ctx.end_frame

    # now open: body laid out this frame (click took effect last frame)
    raw_frame(ctx, time: 0.080)
    ctx.window("demo") do |ui|
      Egui::CollapsingHeader.new("Head").show(ui) { |body| body.label("INSIDE") }
    end
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should contain("INSIDE")
  end

  it "tree_view node with children closes on click and stays closed" do
    ctx = Egui::Context.new
    base = Egui::Id.from("tree/t")
    src_id = base.child(Egui::Id.from("src").value)
    inner_id = src_id.child(Egui::Id.from("inner").value)

    draw = ->(time : Float64, events : Array(Egui::Event)) do
      raw_frame(ctx, events: events, time: time)
      ctx.window("demo") do |ui|
        ui.tree_view("t") do |tree|
          tree.node("src", default_open: true) do |sub|
            sub.node("inner", default_open: true) do |inner|
              inner.leaf("deep.cr") { }
            end
          end
          tree.leaf("README.md") { }
        end
      end
      ctx.end_frame
    end

    # layout: both branches open
    draw.call(0.016, [] of Egui::Event)
    ctx.memory.widget_rects[src_id]?.should be_truthy
    src_rect = ctx.memory.widget_rects[src_id].not_nil!
    ctx.memory.widget_rects[inner_id]?.should be_truthy

    # click the "src" row: press + release, then a settle frame
    center = src_rect.not_nil!.center
    draw.call(0.032, [Egui::Event.pointer_moved(center),
      Egui::Event.pointer_pressed(center)] of Egui::Event)
    draw.call(0.048, [Egui::Event.pointer_released(center)] of Egui::Event)
    draw.call(0.064, [] of Egui::Event)

    # the stored false must survive (get_bool once fell back to the
    # default on a stored false, reopening the node every frame)
    ctx.memory.data.get_bool(src_id, true).should be_false
    ctx.memory.widget_rects[inner_id]?.should be_nil
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should_not contain("inner")
  end

  it "moves the window when its title bar is dragged (Areas state)" do
    ctx = Egui::Context.new
    win_id = Egui::Id.from("window/demo")
    # title bar geometry: pos (24,24), width 380, title_h = 16*1.25+8 = 28
    title_pos = Egui::Pos2.new(100.0, 35.0)

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") { |ui| ui.label("hi") }
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_pressed(title_pos)], time: 0.032)
    ctx.window("demo") { |ui| ui.label("hi") }
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(title_pos + Egui::Vec2.new(20.0, 0.0))], time: 0.048)
    ctx.window("demo") { |ui| ui.label("hi") }
    ctx.end_frame

    pos = ctx.memory.areas.pos_for(win_id, Egui::Pos2.new(24.0, 24.0))
    pos.x.should be_close(44.0, 0.01)

    # and the painted window actually moved with it
    raw_frame(ctx, time: 0.064)
    ctx.window("demo") { |ui| ui.label("hi") }
    ctx.end_frame
    bg = ctx.painter.commands.first.as(Egui::RectCmd)
    bg.rect.min.x.should be_close(44.0, 0.01)
  end

  it "opens a popup and closes it on outside click" do
    ctx = Egui::Context.new
    btn_center = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      btn_center = ui.button("menu").rect.center
    end
    ctx.end_frame

    # closed popup renders nothing
    raw_frame(ctx, time: 0.032)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should_not contain("POPUP")

    # open → renders
    ctx.open_popup("menu")
    raw_frame(ctx, time: 0.048)
    ctx.window("demo") { |ui| ui.button("menu") }
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should contain("POPUP")

    # click the button (outside the popup) → popup closes next frame
    raw_frame(ctx, events: [Egui::Event.pointer_pressed(btn_center.not_nil!)], time: 0.064)
    ctx.window("demo") { |ui| ui.button("menu") }
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(btn_center.not_nil!)], time: 0.080)
    ctx.window("demo") { |ui| ui.button("menu") }
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame

    raw_frame(ctx, time: 0.096)
    ctx.window("demo") { |ui| ui.button("menu") }
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should_not contain("POPUP")
  end

  it "closes a popup on a click on empty space (no widget hit)" do
    ctx = Egui::Context.new
    empty = Egui::Pos2.new(500.0, 400.0) # no widget anywhere near

    # open → rect registered
    ctx.open_popup("menu")
    raw_frame(ctx, time: 0.016)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    ctx.popup_open?("menu").should be_true

    # click the void: press + release far from any widget
    raw_frame(ctx, events: [Egui::Event.pointer_moved(empty),
      Egui::Event.pointer_pressed(empty)], time: 0.032)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(empty)], time: 0.048)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame

    ctx.popup_open?("menu").should be_false
  end

  it "does not close a popup when the click lands inside its padding" do
    ctx = Egui::Context.new

    # open → rect registered
    ctx.open_popup("menu")
    raw_frame(ctx, time: 0.016)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame

    # click the frame border area (inside the popup rect, no widget there)
    inside = Egui::Pos2.new(101.0, 101.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(inside),
      Egui::Event.pointer_pressed(inside)], time: 0.032)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(inside)], time: 0.048)
    ctx.popup("menu", Egui::Pos2.new(100.0, 100.0)) { |ui| ui.label("POPUP") }
    ctx.end_frame

    ctx.popup_open?("menu").should be_true
    ctx.close_popup("menu")
  end

  it "popup layer occludes the hover of widgets underneath" do
    ctx = Egui::Context.new
    ctx.open_popup("menu")

    # A central-panel rect (z=0) an open popup (z=99) sits right on top
    # of: hovering the popup item must not highlight what's beneath.
    under_rect = Egui::Rect.from_min_size(
      Egui::Pos2.new(10.0, 40.0), Egui::Vec2.new(200.0, 60.0))
    item_center = nil

    raw_frame(ctx, time: 0.016)
    ctx.popup("menu", Egui::Pos2.new(20.0, 40.0), width: 120.0) do |ui|
      item_center = ui.button("Item").rect.center
    end
    under_hovered = true
    ctx.central_panel do |ui|
      under_hovered = ui.interact(under_rect, ui.next_widget_id,
        Egui::Sense.click).hovered?
    end
    ctx.end_frame

    # the popup really covers the point we're about to hover
    under_rect.contains?(item_center.not_nil!).should be_true

    raw_frame(ctx, events: [Egui::Event.pointer_moved(item_center.not_nil!)], time: 0.032)
    item_hovered = false
    ctx.popup("menu", Egui::Pos2.new(20.0, 40.0), width: 120.0) do |ui|
      item_hovered = ui.button("Item").hovered?
    end
    ctx.central_panel do |ui|
      under_hovered = ui.interact(under_rect, ui.next_widget_id,
        Egui::Sense.click).hovered?
    end
    ctx.end_frame

    item_hovered.should be_true
    under_hovered.should be_false
  end

  it "detects duplicate widget ids" do
    ctx = Egui::Context.new
    id = Egui::Id.from("dup")

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") do |ui|
      rect = ui.allocate_at_least(Egui::Vec2.new(50.0, 20.0))
      ui.interact(rect, id, Egui::Sense.click)
      rect2 = ui.allocate_at_least(Egui::Vec2.new(50.0, 20.0))
      ui.interact(rect2, id, Egui::Sense.click)
    end
    ctx.end_frame
    ctx.memory.duplicate_ids.should contain(id)
  end

  it "animates values by id and focus has a dead-man's switch" do
    ctx = Egui::Context.new
    anim_id = Egui::Id.from("anim")

    # first sighting: value appears instantly (egui semantics)
    raw_frame(ctx, time: 0.0)
    v0 = ctx.animate_value_with_time(anim_id, 0.0, 0.1)
    ctx.end_frame
    v0.should eq(0.0)

    # target changes → animation eases from the current value
    raw_frame(ctx, time: 0.05)
    v1 = ctx.animate_value_with_time(anim_id, 1.0, 0.1)
    ctx.end_frame
    v1.should be >= 0.0
    v1.should be < 1.0

    raw_frame(ctx, time: 0.10)
    v2 = ctx.animate_value_with_time(anim_id, 1.0, 0.1)
    ctx.end_frame
    v2.should be > v1
    v2.should be < 1.0

    # focus: request → has_focus next frame; widget disappears → focus drops
    fid = Egui::Id.from("focus/me")
    raw_frame(ctx, time: 0.1)
    ctx.memory.focus.request(fid)
    ctx.end_frame
    raw_frame(ctx, time: 0.15)
    ctx.memory.focus.has_focus?(fid).should be_true
    ctx.end_frame
    # not requested again → dead-man's switch clears it
    raw_frame(ctx, time: 0.2)
    ctx.memory.focus.has_focus?(fid).should be_false
    ctx.end_frame
  end
end

describe "painter primitives (phase 0)" do
  it "emits line/circle/arc commands carrying the current clip" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    clip = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(10.0, 10.0))
    ctx.painter.clip = clip
    ctx.painter.line(Egui::Pos2.zero, Egui::Pos2.new(5.0, 5.0), 2.0,
      Egui::Color32.rgb(1, 2, 3))
    ctx.painter.circle_stroke(Egui::Pos2.new(5.0, 5.0), 3.0,
      Egui::Color32.rgb(4, 5, 6))
    ctx.painter.arc(Egui::Pos2.new(5.0, 5.0), 3.0, 0.0, 1.0, 2.0,
      Egui::Color32.rgb(7, 8, 9))
    ctx.end_frame

    cmds = ctx.painter.commands
    cmds.select(Egui::LineCmd).size.should eq(1)
    cmds.select(Egui::CircleCmd).size.should eq(1)
    cmds.select(Egui::ArcCmd).size.should eq(1)
    cmds.each do |cmd|
      case cmd
      when Egui::LineCmd, Egui::CircleCmd, Egui::ArcCmd
        cmd.clip.should eq(clip)
      end
    end
  end
end

describe "phase 1 widgets" do
  it "checkbox toggles the value through the block on click" do
    ctx = Egui::Context.new
    value = false
    center = nil

    # frame 1: learn the rect
    raw_frame(ctx, time: 0.016)
    widget_ui(ctx).checkbox(value, "core_check") { |v| value = v }
    ctx.end_frame
    raw_frame(ctx, time: 0.016)
    ui = widget_ui(ctx)
    resp = ui.checkbox(value, "core_check") { |v| value = v }
    center = resp.rect.center
    ctx.end_frame

    # frame 3: press
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    widget_ui(ctx).checkbox(value, "core_check") { |v| value = v }
    ctx.end_frame
    value.should be_false

    # frame 4: release — the click lands and the block fires
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    resp = widget_ui(ctx).checkbox(value, "core_check") { |v| value = v }
    ctx.end_frame
    resp.changed?.should be_true
    value.should be_true
  end

  it "radio reports changed only when a new option is selected" do
    ctx = Egui::Context.new
    first_center = nil
    second_center = nil

    raw_frame(ctx, time: 0.016)
    ui = widget_ui(ctx)
    first_center = ui.radio(true, "first").rect.center
    second_center = ui.radio(false, "second").rect.center
    ctx.end_frame

    # click the unselected one → changed
    raw_frame(ctx, events: [Egui::Event.pointer_moved(second_center.not_nil!),
      Egui::Event.pointer_pressed(second_center.not_nil!)], time: 0.032)
    ui = widget_ui(ctx)
    ui.radio(true, "first")
    ui.radio(false, "second")
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(second_center.not_nil!)], time: 0.048)
    ui = widget_ui(ctx)
    ui.radio(true, "first")
    changed = ui.radio(false, "second").changed?
    ctx.end_frame
    changed.should be_true

    # the app now renders second as selected; clicking it again → no change
    raw_frame(ctx, events: [Egui::Event.pointer_moved(second_center.not_nil!),
      Egui::Event.pointer_pressed(second_center.not_nil!)], time: 0.064)
    ui = widget_ui(ctx)
    ui.radio(false, "first")
    ui.radio(true, "second")
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(second_center.not_nil!)], time: 0.080)
    ui = widget_ui(ctx)
    ui.radio(false, "first")
    changed = ui.radio(true, "second").changed?
    ctx.end_frame
    changed.should be_false
  end

  it "separator draws a line spanning the available width" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    widget_ui(ctx).separator
    ctx.end_frame

    line = ctx.painter.commands.select(Egui::LineCmd).first
    line.p1.x.should eq(0.0)
    line.p2.x.should eq(300.0)
    (line.p1.y - line.p2.y).abs.should be < 0.01
  end

  it "progress bar paints a track and a fraction-sized fill" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    widget_ui(ctx).progress_bar(0.5)
    ctx.end_frame

    fill = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.selection_fill }.not_nil!
    (fill.rect.width - 150.0).abs.should be < 0.01
    fill.rect.height.should be > 0
  end

  it "spinner emits an arc and requests a repaint" do
    ctx = Egui::Context.new
    raw_frame(ctx, time: 0.016)
    widget_ui(ctx).spinner
    ctx.end_frame

    ctx.painter.commands.select(Egui::ArcCmd).size.should eq(1)
    ctx.needs_repaint?.should be_true
  end

  it "hyperlink paints colored underlined text and is clickable" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    center = widget_ui(ctx).hyperlink_to("egui", "https://egui.rs").rect.center
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!)], time: 0.032)
    hovered = widget_ui(ctx).hyperlink_to("egui", "https://egui.rs").hovered?
    ctx.end_frame
    hovered.should be_true

    text = ctx.painter.commands.select(Egui::TextCmd).first
    # hovered → the link:hover overlay recolors the text (HTML <a>)
    text.color.should eq(
      ctx.stylesheet.resolve("link", "hover").color?("text_color").not_nil!)
    ctx.painter.commands.select(Egui::LineCmd).size.should eq(1)
  end
end

def widget_ui(ctx : Egui::Context) : Egui::Ui
  Egui::Ui.new(ctx, Egui::Id.from("spec"),
    Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 300.0)))
end

describe "smart_aim (phase 2)" do
  it "picks the roundest number in the range" do
    a = Egui::SmartAim
    a.best_in_range_f64(0.0799999999999996, 0.09999999999999995).should eq(0.08)
    a.best_in_range_f64(-0.2, 0.0).should eq(0.0) # prefer zero
    a.best_in_range_f64(-10_004.23, 3.14).should eq(0.0)
    a.best_in_range_f64(7.8, 17.8).should eq(10.0)
    a.best_in_range_f64(99.0, 300.0).should eq(100.0)
    a.best_in_range_f64(-99.0, -300.0).should eq(-100.0)
    a.best_in_range_f64(0.4, 0.9).should eq(0.5) # prefer ending on 5
    a.best_in_range_f64(14.1, 19.99).should eq(15.0)
    a.best_in_range_f64(12.3, 65.9).should eq(50.0) # prefer leading 5
    a.best_in_range_f64(493.0, 879.0).should eq(500.0)
    a.best_in_range_f64(0.37, 0.48).should eq(0.40)
    a.best_in_range_f64(7.5, 123_456.0).should eq(1000.0) # geometric mean
    a.best_in_range_f64(12345, 12780).should eq(12500)
    a.best_in_range_f64(12371, 12376).should eq(12375)
    a.best_in_range_f64(300, 99).should eq(100.0) # order-insensitive
  end
end

describe "phase 2 widgets" do
  it "slider maps a pointer drag to the value range" do
    ctx = Egui::Context.new
    value = 0.0
    rect = nil

    # frame 1: layout only
    raw_frame(ctx, time: 0.016)
    rect = widget_ui(ctx).slider(value, 0.0..100.0, "v") { |v| value = v }.rect
    ctx.end_frame

    # frame 2: click near the left end of the rail — the value jumps
    # there right away (drag-only widgets drag from the press, like
    # upstream egui; no movement threshold)
    cy = rect.not_nil!.center.y
    press = Egui::Pos2.new(rect.not_nil!.min.x + 15.0, cy)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(press),
      Egui::Event.pointer_pressed(press)], time: 0.032)
    widget_ui(ctx).slider(value, 0.0..100.0, "v") { |v| value = v }
    ctx.end_frame
    value.should be > 0.0 # the click itself sets the value
    value.should be < 10.0

    # frame 3: drag further right; the slider fills the
    # available width (≈270pt here), so 60px in ≈ 20% of the range
    mid = Egui::Pos2.new(rect.not_nil!.min.x + 60.0, cy)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(mid)], time: 0.048)
    widget_ui(ctx).slider(value, 0.0..100.0, "v") { |v| value = v }
    ctx.end_frame
    value.should be > 10.0
    value.should be < 35.0 # smart_aim keeps it round

    # frame 4: drag to the far right → near max
    right = Egui::Pos2.new(rect.not_nil!.max.x, cy)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(right)], time: 0.064)
    widget_ui(ctx).slider(value, 0.0..100.0, "v") { |v| value = v }
    ctx.end_frame
    value.should be > 95.0
  end

  it "drag_value changes by drag_delta * speed" do
    ctx = Egui::Context.new
    value = 10.0
    center = nil

    raw_frame(ctx, time: 0.016)
    center = widget_ui(ctx).drag_value(value) { |v| value = v }.rect.center
    ctx.end_frame

    # press, then drag right by 20 px at speed 0.5 → +10
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    widget_ui(ctx).drag_value(value) { |v| value = v }
    ctx.end_frame
    moved = center.not_nil! + Egui::Vec2.new(20.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(moved)], time: 0.048)
    widget_ui(ctx).drag_value(value, speed: 0.5) { |v| value = v }
    ctx.end_frame

    value.should eq(20.0)
  end

  it "combo box opens, selects and closes" do
    ctx = Egui::Context.new
    selected = "First"

    raw_frame(ctx, time: 0.016)
    widget_ui(ctx).combo_box("spec_combo", selected, ["First", "Second"]) { |s| selected = s }
    ctx.end_frame

    # open it: find the button rect via the frame's geometry
    btn_center = ctx.memory.widget_rects.values.first.center
    raw_frame(ctx, events: [Egui::Event.pointer_moved(btn_center),
      Egui::Event.pointer_pressed(btn_center),
      Egui::Event.pointer_released(btn_center)], time: 0.032)
    widget_ui(ctx).combo_box("spec_combo", selected, ["First", "Second"]) { |s| selected = s }
    ctx.end_frame

    # popup is open: click the second item (registered in the frame
    # above — read widget_rects, which still holds that frame's rects)
    item_center = ctx.memory.widget_rects.values.last.center
    raw_frame(ctx, events: [Egui::Event.pointer_moved(item_center),
      Egui::Event.pointer_pressed(item_center),
      Egui::Event.pointer_released(item_center)], time: 0.048)
    picked = false
    ui = widget_ui(ctx)
    picked = ui.combo_box("spec_combo", selected, ["First", "Second"]) { |s| selected = s }
    ctx.end_frame

    picked.should be_true
    selected.should eq("Second")
    ctx.memory.open_popups.should be_empty
  end

  it "combo box button click toggles the popup closed" do
    ctx = Egui::Context.new
    selected = "First"

    raw_frame(ctx, time: 0.016)
    widget_ui(ctx).combo_box("spec_toggle", selected, ["First", "Second"]) { |s| selected = s }
    ctx.end_frame

    # open it
    btn_center = ctx.memory.widget_rects.values.first.center
    raw_frame(ctx, events: [Egui::Event.pointer_moved(btn_center),
      Egui::Event.pointer_pressed(btn_center),
      Egui::Event.pointer_released(btn_center)], time: 0.032)
    widget_ui(ctx).combo_box("spec_toggle", selected, ["First", "Second"]) { |s| selected = s }
    ctx.end_frame
    ctx.memory.open_popups.should_not be_empty

    # click the same button again — the popup must close, not re-open
    raw_frame(ctx, events: [Egui::Event.pointer_moved(btn_center),
      Egui::Event.pointer_pressed(btn_center),
      Egui::Event.pointer_released(btn_center)], time: 0.048)
    widget_ui(ctx).combo_box("spec_toggle", selected, ["First", "Second"]) { |s| selected = s }
    ctx.end_frame
    ctx.memory.open_popups.should be_empty
  end

  it "menu bar opens a dropdown and menu_item closes it" do
    ctx = Egui::Context.new
    clicked_item = false

    run_frame = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.menu_bar do |bar|
        bar.menu_button("File") do |menu|
          menu.menu_item("Open") { clicked_item = true }
        end
      end
      ctx.end_frame
    end

    # frame 1: layout; frame 2: click File
    run_frame.call([] of Egui::Event, 0.016)
    file_center = ctx.memory.widget_rects.values.first.center
    run_frame.call([Egui::Event.pointer_moved(file_center),
      Egui::Event.pointer_pressed(file_center),
      Egui::Event.pointer_released(file_center)], 0.032)

    ctx.memory.open_popups.should_not be_empty

    # frame 3: click the menu item (rect from the frame that rendered it)
    item_center = ctx.memory.widget_rects.values.last.center
    run_frame.call([Egui::Event.pointer_moved(item_center),
      Egui::Event.pointer_pressed(item_center),
      Egui::Event.pointer_released(item_center)], 0.048)

    clicked_item.should be_true
    ctx.memory.open_popups.should be_empty
  end

  it "menu dropdown closes on a click on empty space and resets menu state" do
    ctx = Egui::Context.new

    run_frame = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.menu_bar do |bar|
        bar.menu_button("File") do |menu|
          menu.menu_item("Open") { }
        end
      end
      ctx.central_panel { |ui| ui.label("void") }
      ctx.end_frame
    end

    # frame 1: layout; frame 2: click File to open the dropdown
    run_frame.call([] of Egui::Event, 0.016)
    file_center = ctx.memory.widget_rects.values.first.center
    run_frame.call([Egui::Event.pointer_moved(file_center),
      Egui::Event.pointer_pressed(file_center),
      Egui::Event.pointer_released(file_center)], 0.032)

    ctx.memory.open_popups.should_not be_empty
    ctx.memory.menu_open.should_not be_nil

    # click empty central-panel space far from any widget
    empty = Egui::Pos2.new(400.0, 300.0)
    run_frame.call([Egui::Event.pointer_moved(empty),
      Egui::Event.pointer_pressed(empty)], 0.048)
    run_frame.call([Egui::Event.pointer_released(empty)], 0.064)

    ctx.memory.open_popups.should be_empty
    ctx.memory.menu_open.should be_nil
  end

  it "menu item click wins over a background widget under the popup" do
    ctx = Egui::Context.new
    clicked_item = false
    clicked_under = false

    run_frame = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.menu_bar do |bar|
        bar.menu_button("File") do |menu|
          menu.menu_item("Open") { clicked_item = true }
        end
      end
      # A clickable panel widget directly under the open dropdown: the
      # popup registers EARLIER in the frame (menu bar renders first)
      # but lives on the Foreground layer, so the click must land on
      # the menu item, not on what's painted underneath.
      ctx.central_panel do |ui|
        clicked_under = true if ui.button("Underneath").clicked?
      end
      ctx.end_frame
    end

    run_frame.call([] of Egui::Event, 0.016)
    file_center = ctx.memory.widget_rects.values.first.center
    run_frame.call([Egui::Event.pointer_moved(file_center),
      Egui::Event.pointer_pressed(file_center),
      Egui::Event.pointer_released(file_center)], 0.032)

    ctx.memory.open_popups.should_not be_empty

    # rects: [File button, menu item, panel button] — the item must
    # actually overlap the panel button or the spec proves nothing:
    # click a point covered by BOTH (the popup is on the Foreground
    # layer but registers earlier than the panel below it).
    rects = ctx.memory.widget_rects.values
    item_rect, under_rect = rects[1], rects[2]
    overlap_min = Egui::Pos2.new({item_rect.left, under_rect.left}.max,
      {item_rect.top, under_rect.top}.max)
    overlap_max = Egui::Pos2.new({item_rect.right, under_rect.right}.min,
      {item_rect.bottom, under_rect.bottom}.min)
    (overlap_max.x - overlap_min.x).should be > 0
    (overlap_max.y - overlap_min.y).should be > 0
    click_at = Egui::Pos2.new((overlap_min.x + overlap_max.x) / 2.0,
      (overlap_min.y + overlap_max.y) / 2.0)

    run_frame.call([Egui::Event.pointer_moved(click_at),
      Egui::Event.pointer_pressed(click_at),
      Egui::Event.pointer_released(click_at)], 0.048)

    clicked_item.should be_true
    clicked_under.should be_false
    ctx.memory.open_popups.should be_empty
  end

  it "menu_bar reserves the top strip so panels don't paint over it" do
    ctx = Egui::Context.new
    raw_frame(ctx, time: 0.016)
    ctx.menu_bar { |bar| bar.menu_button("File") { |menu| menu.menu_item("New") { } } }
    bar_bottom = ctx.available_rect.min.y
    bar_bottom.should be > 0

    # the bar button fills the strip's full height — no padding between
    # the button and the bar itself
    button = ctx.memory.widget_rects.values.first
    button.top.should be_close(0.0, 0.5)
    button.bottom.should be_close(bar_bottom, 0.5)

    side = ctx.side_panel(:left, "side", width: 100.0) { |ui| ui.label("side") }
    side.min.y.should be_close(bar_bottom, 0.01)

    central = ctx.central_panel { |ui| ui.label("center") }
    central.min.y.should be_close(bar_bottom, 0.01)

    # no panel background covers the menu bar strip anymore
    panel_fill = ctx.style.visuals.panel_fill
    ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == panel_fill && c.rect.height != bar_bottom }
      .each { |c| c.rect.min.y.should be >= bar_bottom }
    ctx.end_frame
  end

  it "menu item rows span the popup and the popup hugs its content" do
    ctx = Egui::Context.new
    new_action = Egui::HotkeyAction.new("app.new")
    open_action = Egui::HotkeyAction.new("app.open")
    ctx.hotkeys.bind("Ctrl+N", new_action)
    ctx.hotkeys.bind("Ctrl+O", open_action)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.menu_bar do |bar|
        bar.menu_button("File") do |menu|
          menu.menu_item("New", new_action)
          menu.menu_item("Open…", open_action)
        end
      end
      ctx.end_frame
    end

    # open the menu (click "File")
    draw.call([] of Egui::Event, 0.016)
    file_center = ctx.memory.widget_rects.values.first.center
    draw.call([Egui::Event.pointer_moved(file_center),
      Egui::Event.pointer_pressed(file_center),
      Egui::Event.pointer_released(file_center)], 0.032)

    # let the measured popup size snap, then inspect one stable frame
    draw.call([] of Egui::Event, 0.048)

    rects = ctx.memory.widget_rects.values
    first, second = rects[-2], rects[-1]

    # full-bleed: the item row (highlight + click area) spans the
    # popup frame edge-to-edge, frame hugs the widest item
    frame = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.window_fill }.not_nil!
    frame.rect.width.should be_close(second.width, 0.5)
    frame.rect.width.should be < 180.0 # no more fixed-width right gap

    # the frame hugs the items vertically too: no window_padding band
    # above the first item or below the last one
    frame.rect.top.should be_close(first.top, 0.5)
    frame.rect.bottom.should be_close(second.bottom, 0.5)

    # row height includes the menu vertical padding around the text
    text_h = ctx.fonts.measure("New", ctx.style.font_size).y
    second.height.should be >= text_h + 2 * Egui::MENU_PAD_Y - 0.5

    # rows stack flush: no item_spacing band between menu items
    second.top.should be_close(first.bottom, 0.5)

    # shortcut is right-aligned inside the row: label left of shortcut
    pad_x = ctx.style.spacing.button_padding.x
    texts = ctx.painter.commands.select(Egui::TextCmd)
      .select { |t| t.text == "New" || t.text == "Ctrl+N" }
    label = texts.find(&.text.==("New")).not_nil!
    shortcut = texts.find(&.text.==("Ctrl+N")).not_nil!
    label.pos.x.should be_close(first.left + pad_x, 0.5)
    shortcut.pos.x.should be > label.pos.x
    shortcut.pos.x.should be_close(
      first.right - pad_x -
        ctx.fonts.measure("Ctrl+N", ctx.style.font_size).x, 0.5)
  end

  it "modal blocks interaction with lower layers" do
    ctx = Egui::Context.new
    btn_center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      hovered = false
      ctx.window("demo") do |ui|
        r = ui.button("below modal")
        btn_center = r.rect.center
        hovered = r.hovered?
      end
      ctx.modal { |ui| ui.button("close") }
      ctx.end_frame
      hovered
    end

    # frames 1-2 without pointer: modal latches blocking
    draw.call([] of Egui::Event, 0.016)
    draw.call([] of Egui::Event, 0.032)

    # frame 3: hover the covered button — must be blocked
    blocked_hover = draw.call(
      [Egui::Event.pointer_moved(btn_center.not_nil!)], 0.048)
    blocked_hover.should be_false

    # the modal's own button still works
    modal_btn = ctx.memory.widget_rects.values.last.center
    hovered_modal = draw.call(
      [Egui::Event.pointer_moved(modal_btn)], 0.064)
    hovered_modal.should be_false # window button, not modal
    modal_hover = false
    raw_frame(ctx, events: [Egui::Event.pointer_moved(modal_btn)], time: 0.080)
    ctx.window("demo") { |ui| ui.button("below modal") }
    ctx.modal { |ui| modal_hover = ui.button("close").hovered? }
    ctx.end_frame
    modal_hover.should be_true
  end

  it "modal is a two-zone Win11 content dialog with a button footer" do
    ctx = Egui::Context.new
    clicked = nil
    center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      clicked = ctx.modal("m", title: "Hello",
        buttons: ["OK", "Cancel"]) { |ui| ui.label("Body text") }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)

    # the h1 title (24pt) and the body text are both painted
    texts = ctx.painter.commands.select(Egui::TextCmd)
    texts.find(&.text.==("Hello")).not_nil!.size.should eq(24.0)
    texts.map(&.text).should contain("Body text")

    # two zones: only the footer band (plus its squaring patch) differs
    # from the window_fill shell — h1+content are one plain block
    shell_fill = ctx.style.visuals.window_fill
    fills = ctx.painter.commands.select(Egui::RectCmd)
      .map(&.fill).compact
    fills.should contain(shell_fill)
    fills.count { |c| c != shell_fill &&
      (c.r.to_i - shell_fill.r.to_i).abs < 20 }.should eq(2)

    # the footer buttons: stretched row at the bottom, equal widths,
    # and the footer zone never exceeds 25% of the dialog height
    btns = ctx.memory.widget_rects.values.last(2)
    btns.each { |b| b.height.should be >= 40.0 }
    (btns[0].width - btns[1].width).abs.should be < 1.0
    (btns[0].top - btns[1].top).abs.should be < 0.5
    shell = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == shell_fill }.not_nil!.rect
    # the footer zone (button row + its 12pt padding) never exceeds 25%
    # of the dialog height, and sits flush at the dialog bottom
    (btns[0].height + 2 * 12.0).should be <= shell.height * 0.25 + 0.5
    (shell.bottom - (btns[0].bottom + 12.0)).abs.should be < 0.5

    # clicking a footer button reports its label
    center = btns[1].center
    draw.call([Egui::Event.pointer_moved(center),
      Egui::Event.pointer_pressed(center)], 0.032)
    clicked.should be_nil
    draw.call([Egui::Event.pointer_released(center)], 0.048)
    clicked.should eq("Cancel")
  end

  it "gradient rect carries fill2 and button icon emits line commands" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ui = widget_ui(ctx)
    ui.add(Egui::Button.new("OK").icon(:check)
      .gradient(Egui::Color32.rgb(60, 150, 90), Egui::Color32.rgb(24, 80, 48)))
    ctx.end_frame

    grad = ctx.painter.commands.select(Egui::RectCmd)
      .find(&.fill2.not_nil!).not_nil!
    grad.fill2.not_nil!.should eq(Egui::Color32.rgb(24, 80, 48))
    # icon checkmark = 2 line segments
    ctx.painter.commands.select(Egui::LineCmd).size.should eq(2)
  end

  it "an icon-only button (empty label) still paints its icon" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ui = widget_ui(ctx)
    ui.add(Egui::Button.new("").icon(:close))
    ctx.end_frame

    # measure("") is zero — the icon box must fall back to the
    # estimated glyph height instead of collapsing to nothing.
    lines = ctx.painter.commands.select(Egui::LineCmd)
    lines.size.should eq(2) # ✕ = 2 diagonal segments
    box = lines.first.p1
    box.x.should_not eq(box.y) # a real square, not a degenerate point
  end

  it "vertical button stacks the icon above the label" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ui = widget_ui(ctx)
    btn = ui.add(Egui::Button.new("OK").icon(:check).vertical.icon_size(60.0))
    ctx.end_frame
    rect = btn.rect

    # the 60pt icon drives the height (icon + gap + label), while the
    # width stays at the label's (plus padding)
    rect.height.should be > 60.0
    rect.height.should be > rect.width

    # the core_check icon = 2 line segments; their vertical center must sit
    # ABOVE the label's glyph center (painter text pos.y), both inside
    # the button rect
    lines = ctx.painter.commands.select(Egui::LineCmd)
    lines.size.should eq(2)
    icon_cy = lines.sum { |l| (l.p1.y + l.p2.y) / 2.0 } / lines.size
    text = ctx.painter.commands.select(Egui::TextCmd).first.not_nil!
    icon_cy.should be < text.pos.y
    icon_cy.should be > rect.top
    text.pos.y.should be < rect.bottom
  end

  it "tooltip appears after the hover delay" do
    ctx = Egui::Context.new
    center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      widget_ui(ctx).button("hover me").on_hover_text("tip")
      ctx.end_frame
      ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    end

    draw.call([] of Egui::Event, 0.016)
    center = ctx.memory.widget_rects.values.first.center

    # first hovered frame at t=0.232 starts the delay clock
    texts = draw.call([Egui::Event.pointer_moved(center.not_nil!)], 0.232)
    texts.should_not contain("tip")

    # 0.368s of hover: still hidden
    texts = draw.call([] of Egui::Event, 0.600)
    texts.should_not contain("tip")

    # past the 0.5s delay: tooltip appears
    texts = draw.call([] of Egui::Event, 0.800)
    texts.should contain("tip")
  end

  it "an inline tooltip does not leak an infinite clip into later widgets" do
    ctx = Egui::Context.new
    center = nil

    # A panel-clipped button with a tooltip ABOVE a later label: while
    # the tooltip shows, the label's text command must still carry the
    # panel clip — show_tooltip used to reset the shared painter's clip
    # to infinite, so everything painted after it escaped the panel.
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.side_panel(:left, "p", width: 100.0, resizable: false) do |ui|
        ui.button("hover me").on_hover_text("tip")
        ui.label("after")
      end
      ctx.central_panel { |c| c.label("center") }
      ctx.end_frame
      ctx.painter.commands.select(Egui::TextCmd)
        .find { |c| c.text == "after" }.not_nil!
    end

    draw.call([] of Egui::Event, 0.016)
    center = ctx.memory.widget_rects.values.first.center
    draw.call([Egui::Event.pointer_moved(center.not_nil!)], 0.232)
    after = draw.call([] of Egui::Event, 0.800)
    # the tooltip really showed in that frame (the leak is live) …
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should contain("tip")
    # … and the label below still carries the panel clip
    after.clip.max.x.should be <= 100.0
  end
end

describe "keyboard input (phase 3)" do
  it "Tab cycles focus between widgets, Shift+Tab goes back" do
    ctx = Egui::Context.new
    ids = [] of Egui::Id

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ids = [ui.button("one").id, ui.button("two").id, ui.button("three").id]
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # frame 2: Tab focuses the first (none focused before → index -1 +1 = 0).
    # Focus lags one frame (dead-man's switch): request in frame 2,
    # has_focus? true from frame 3 on — kept alive by interact.
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    ctx.memory.focus.has_focus?(ids[0]).should be_true

    # Tab again → second
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.064)
    draw.call([] of Egui::Event, 0.080)
    ctx.memory.focus.has_focus?(ids[1]).should be_true

    # Shift+Tab → back to first
    mods = Egui::Modifiers.new(shift: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab, mods)], 0.096)
    draw.call([] of Egui::Event, 0.112)
    ctx.memory.focus.has_focus?(ids[0]).should be_true
  end

  it "arrows move focus geometrically" do
    ctx = Egui::Context.new
    first_id = second_id = Egui::Id.from("x")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).horizontal do |row|
        first_id = row.button("left").id
        second_id = row.button("right").id
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # focus "left" by Tab (lands one frame later)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    # ArrowRight → focus moves to "right" (same row, to the right)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Right)], 0.064)
    draw.call([] of Egui::Event, 0.080)
    ctx.memory.focus.has_focus?(second_id).should be_true
  end

  it "typed digits edit a focused drag_value, Enter commits" do
    ctx = Egui::Context.new
    value = 10.0
    id = Egui::Id.from("x")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      r = ui.drag_value(value) { |v| value = v }
      id = r.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)

    # focus it via Tab (it is the only focusable widget); lands next frame
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    ctx.memory.focus.has_focus?(id).should be_true

    # type "42": buffer only — the value commits on Enter
    draw.call([Egui::Event.text_input("4")], 0.064)
    draw.call([Egui::Event.text_input("2")], 0.080)
    value.should eq(10.0)

    # Enter commits and ends editing
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.096)
    value.should eq(42.0)

    # cancel: type "99", Escape → value unchanged
    draw.call([Egui::Event.text_input("9")], 0.112)
    draw.call([Egui::Event.text_input("9")], 0.128)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Escape)], 0.144)
    value.should eq(42.0)
  end

  it "consume_key hides a pressed key from later readers" do
    ctx = Egui::Context.new
    raw_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Up)], 0.016)
    ctx.input.key_pressed?(Egui::KeyCode::Up).should be_true
    ctx.input.consume_key(Egui::KeyCode::Up).should be_true
    ctx.input.key_pressed?(Egui::KeyCode::Up).should be_false
    ctx.input.consume_key(Egui::KeyCode::Up).should be_false
    ctx.end_frame
  end

  it "key state persists across frames while held" do
    ctx = Egui::Context.new
    raw_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Left)], 0.016)
    raw_frame(ctx, [] of Egui::Event, 0.032)
    ctx.input.key_down?(Egui::KeyCode::Left).should be_true
    ctx.input.key_pressed?(Egui::KeyCode::Left).should be_false
    raw_frame(ctx, [Egui::Event.key_released(Egui::KeyCode::Left)], 0.048)
    ctx.input.key_down?(Egui::KeyCode::Left).should be_false
    ctx.input.key_released?(Egui::KeyCode::Left).should be_true
    ctx.end_frame
  end
end

describe "rich text & wrapping (phase 4)" do
  it "wraps a long label into several rows within the available width" do
    ctx = Egui::Context.new
    text = "The quick brown fox jumps over the lazy dog again and again"

    raw_frame(ctx)
    rect = widget_ui(ctx).label(text, wrap: true).rect
    ctx.end_frame

    # monospace estimate: char_w = 0.6 * 16 = 9.6pt; the 300pt-wide ui
    # fits ~31 chars per row, so the 61-char text must wrap to 2+ rows
    line_h = ctx.fonts.measure("x", ctx.style.font_size).y
    rect.height.should be > line_h          # more than a single line
    rows = (rect.height / line_h).round.to_i
    rows.should be >= 2
    rect.width.should be <= 300.0

    # the fragments reassemble into the original words
    cmds = ctx.painter.commands.select(Egui::TextCmd).map(&.text).join
    cmds.gsub(" ", "").should eq(text.gsub(" ", ""))
  end

  it "wraps a long label by default in a vertical layout" do
    ctx = Egui::Context.new
    text = "The quick brown fox jumps over the lazy dog again and again"

    raw_frame(ctx)
    rect = widget_ui(ctx).label(text).rect
    ctx.end_frame

    line_h = ctx.fonts.measure("x", ctx.style.font_size).y
    rect.height.should be > line_h # wrapped to 2+ rows without wrap: true
    rect.width.should be <= 300.0
  end

  it "keeps a fitting label on one line in a horizontal row; wraps only when wider than the whole row" do
    ctx = Egui::Context.new
    text = "The quick brown fox jumps over the lazy dog again and again"

    raw_frame(ctx)
    widget_ui(ctx).horizontal { |row| row.label("short text") }
    ctx.end_frame

    # A label that FITS the row stays a single inline run (one
    # TextCmd holds the whole text).
    ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      .should contain("short text")

    # The long one is wider than the 300pt row even on a fresh line —
    # the mobile-safe default wraps it against the row width instead
    # of painting past the screen edge (old default: one line, text
    # running off the region). wrap: false restores that inline mode.
    ctx2 = Egui::Context.new
    raw_frame(ctx2)
    widget_ui(ctx2).horizontal { |row| row.label(text) }
    ctx2.end_frame
    cmds = ctx2.painter.commands.select(Egui::TextCmd).map(&.text)
    cmds.join.should eq(text)          # nothing lost
    cmds.size.should be > 1            # actually wrapped

    ctx3 = Egui::Context.new
    raw_frame(ctx3)
    widget_ui(ctx3).horizontal do |row|
      row.add(Egui::Label.new(text, wrap: false))
    end
    ctx3.end_frame
    ctx3.painter.commands.select(Egui::TextCmd).map(&.text)
      .should contain(text)            # opt-out keeps the single line
  end

  it "keeps a word longer than the whole width unbroken (CSS overflow-wrap: normal)" do
    ctx = Egui::Context.new
    text = "a" * 100 # single word, no spaces: ~960pt of text

    raw_frame(ctx)
    rect = widget_ui(ctx).label(text).rect
    ctx.end_frame

    line_h = ctx.fonts.measure("x", ctx.style.font_size).y
    # `overflow-wrap: normal` (the initial value): no break inside the
    # word — it stays ONE row and overflows the line box
    rect.height.should be < 2 * line_h
    rect.width.should be <= 300.0
    ctx.painter.commands.select(Egui::TextCmd).map(&.text).join
      .should eq(text)
  end

  it "respects explicit newlines" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    widget_ui(ctx).label("one\ntwo")
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      .should contain("one")
    ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      .should contain("two")
  end

  it "rich text carries color and underline into paint commands" do
    ctx = Egui::Context.new
    red = Egui::Color32.rgb(255, 0, 0)

    raw_frame(ctx)
    widget_ui(ctx).rich(
      Egui::RichText.new("warn").color(red).underline)
    ctx.end_frame

    core_text_cmd = ctx.painter.commands.select(Egui::TextCmd).first
    core_text_cmd.text.should eq("warn")
    core_text_cmd.color.should eq(red)
    # underline emitted as a LineCmd
    ctx.painter.commands.select(Egui::LineCmd).size.should eq(1)
  end

  it "heading sizes the text up via RichText" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    heading_rect = widget_ui(ctx).heading("Title").rect
    label_rect = widget_ui(ctx).label("Title").rect
    ctx.end_frame
    heading_rect.height.should be > label_rect.height
  end
end

describe "text edit (phase 4.5)" do
  it "types characters into a focused text edit" do
    ctx = Egui::Context.new
    buffer = "hello"
    id = Egui::Id.from("x")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      r = ui.text_edit_singleline(buffer) { |t| buffer = t }
      id = r.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)

    # click the right edge to focus (cursor lands at the end)
    rect = ctx.memory.widget_rects.values.first
    right_edge = Egui::Pos2.new(rect.right - 1.0, rect.center.y)
    draw.call([Egui::Event.pointer_moved(right_edge),
      Egui::Event.pointer_pressed(right_edge),
      Egui::Event.pointer_released(right_edge)], 0.032)
    draw.call([] of Egui::Event, 0.048) # focus lands this frame
    ctx.memory.focus.has_focus?(id).should be_true

    # type "!" at the end
    draw.call([Egui::Event.text_input("!")], 0.064)
    buffer.should eq("hello!")

    # Backspace removes the last char
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Backspace)], 0.080)
    buffer.should eq("hello")
  end

  it "Shift held while typing inserts the character (capitals)" do
    ctx = Egui::Context.new
    buffer = ""

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      widget_ui(ctx).text_edit_singleline(buffer) { |t| buffer = t }
      ctx.end_frame
    end

    # focus the (only) field by clicking it
    draw.call([] of Egui::Event, 0.016)
    rect = ctx.memory.widget_rects.values.first
    click = rect.center
    draw.call([Egui::Event.pointer_moved(click),
      Egui::Event.pointer_pressed(click),
      Egui::Event.pointer_released(click)], 0.032)
    draw.call([] of Egui::Event, 0.048)

    # Shift still held while the letter arrives — the key event carries
    # the modifier into the frame; the character must be inserted.
    shift = Egui::Modifiers.new(shift: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::P, modifiers: shift),
      Egui::Event.text_input("П")], 0.064)
    buffer.should eq("П")

    # the rest without shift — "Привет" types completely
    "ривет".each_char do |ch|
      draw.call([Egui::Event.text_input(ch.to_s)], 0.080)
    end
    buffer.should eq("Привет")

    # Ctrl held → shortcut territory, the character is dropped
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::X, modifiers: ctrl),
      Egui::Event.text_input("x")], 0.096)
    buffer.should eq("Привет")
  end

  it "click places the cursor and typing inserts there" do
    ctx = Egui::Context.new
    buffer = "abcd"
    id = Egui::Id.from("x")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      r = ui.text_edit_singleline(buffer) { |t| buffer = t }
      id = r.id
      ctx.end_frame
      ctx.memory.widget_rects.values.first
    end

    rect = draw.call([] of Egui::Event, 0.016)

    # click between the 2nd and 3rd char: "ab|cd"
    # monospace: char_w = 9.6, pad = 6 → char 2 boundary at 6 + 19.2
    click_x = rect.left + 6.0 + 2 * 9.6
    click = Egui::Pos2.new(click_x, rect.center.y)
    draw.call([Egui::Event.pointer_moved(click),
      Egui::Event.pointer_pressed(click),
      Egui::Event.pointer_released(click)], 0.032)
    draw.call([] of Egui::Event, 0.048) # focus active

    # type "X" → inserted at cursor 2
    draw.call([Egui::Event.text_input("X")], 0.064)
    buffer.should eq("abXcd")
  end

  it "password mode masks the display but edits the real text" do
    ctx = Egui::Context.new
    buffer = "abcd"

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.text_edit_singleline(buffer, password: true) { |t| buffer = t }
      ctx.end_frame
      ctx.memory.widget_rects.values.first
    end

    rect = draw.call([] of Egui::Event, 0.016)

    # the field paints circles, never the buffer itself
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text).join
    texts.should contain(Egui::TextEdit::MASK_CHAR * 4)
    texts.should_not contain("abcd")

    # click between the 2nd and 3rd circle: cursor lands at "ab|cd"
    # (monospace metrics — the mask char measures like any other)
    click_x = rect.left + 6.0 + 2 * 9.6
    click = Egui::Pos2.new(click_x, rect.center.y)
    draw.call([Egui::Event.pointer_moved(click),
      Egui::Event.pointer_pressed(click),
      Egui::Event.pointer_released(click)], 0.032)
    draw.call([] of Egui::Event, 0.048) # focus active

    draw.call([Egui::Event.text_input("X")], 0.064)
    buffer.should eq("abXcd")

    # Backspace deletes the real char behind the caret
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Backspace)], 0.080)
    buffer.should eq("abcd")

    # the mask follows the edit — five chars, five circles (one more
    # frame: the event frame still paints the pre-edit buffer)
    draw.call([Egui::Event.text_input("X")], 0.096)
    buffer.should eq("abXcd")
    draw.call([] of Egui::Event, 0.112)
    ctx.painter.commands.select(Egui::TextCmd).map(&.text).join
      .should contain(Egui::TextEdit::MASK_CHAR * 5)
  end

  it "password mode clips the scrolled row to the inner rect, not the border" do
    ctx = Egui::Context.new
    buffer = "0123456789" * 4 # wider than the 60px region → scrolls

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw = Egui::RawInput.new(
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(60.0, 100.0)),
        events, time)
      ctx.begin_frame(raw)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(60.0, 100.0)))
      ui.text_edit_singleline(buffer, password: true) { |t| buffer = t }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)

    field = ctx.memory.widget_rects.values.first
    cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |c| c.text.includes?(Egui::TextEdit::MASK_CHAR) }.not_nil!
    # circles must cut at the content edge — never paint over the
    # padding/border zone (inset = button_padding + 2px border)
    inset = 10.0
    cmd.clip.min.x.should be >= field.min.x + inset - 0.01
    cmd.clip.max.x.should be <= field.max.x - inset + 0.01
  end

  it "arrows move the caret within the field, not focus" do
    ctx = Egui::Context.new
    buffer = "ab"
    id = Egui::Id.from("x")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      r = ui.text_edit_singleline(buffer) { |t| buffer = t }
      id = r.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    ctx.memory.focus.has_focus?(id).should be_true

    # Left moves caret to 1; typing inserts mid-string
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Left)], 0.064)
    draw.call([Egui::Event.text_input("-")], 0.080)
    buffer.should eq("a-b")

    # focus did not leave the field
    ctx.memory.focus.has_focus?(id).should be_true
  end
end

describe "panels (phase 5)" do
  it "panels take bites out of available_rect in order; central gets the rest" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    top = ctx.top_panel { |ui| ui.label("TOP") }
    side = ctx.side_panel(:left, "side", width: 100.0) { |ui| ui.label("SIDE") }
    bottom = ctx.bottom_panel { |ui| ui.label("FPS") }
    central = ctx.central_panel { |ui| ui.label("CENTER") }
    ctx.end_frame

    screen = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))
    top.top.should eq(screen.top)
    side.top.should eq(top.bottom)
    side.left.should eq(screen.left)
    central.left.should eq(side.right)
    central.top.should eq(top.bottom)
    central.bottom.should eq(bottom.top)
    central.right.should eq(screen.right)
  end

  it "central panel is deferred: a bottom panel after it bites first, no overlap" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    # status-bar idiom: central declared BEFORE the bottom panel —
    # previously the bottom strip painted over the central content
    central = ctx.central_panel { |ui| ui.label("CENTER") }
    bottom = ctx.bottom_panel { |ui| ui.label("FPS") }
    ctx.end_frame

    # the bottom panel took its bite before the central panel rendered:
    # the big central background ends exactly at the bottom strip's top
    # (the call-time return `central` is the pre-bite remainder)
    fills = ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == ctx.style.visuals.panel_fill }
    central_bg = fills.max_by(&.rect.height)
    central_bg.rect.bottom.should be_close(bottom.top, 0.01)
    # and the central content sits strictly above the bottom strip
    center = ctx.painter.commands.select(Egui::TextCmd)
      .find(&.text.==("CENTER")).not_nil!
    center.pos.y.should be < bottom.top
  end
end

describe "scroll area (phase 5)" do
  it "wheel scroll moves the offset, clamps it and clips content" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    # frame 1: layout — content ≫ viewport, scrollbar painted
    draw.call([] of Egui::Event, 0.016)
    offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
    offset.y.should eq(0.0)
    ctx.painter.commands.select(Egui::TextCmd)
      .all? { |c| c.clip.height <= 100.0 }.should be_true

    # frame 2: pointer inside the viewport + wheel down → offset grows
    inside = Egui::Pos2.new(50.0, 50.0)
    draw.call([Egui::Event.pointer_moved(inside),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 20.0))], 0.032)
    # arbitration resolved against frame 1's viewport only from frame 3
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 20.0))], 0.048)
    offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
    offset.y.should be > 0.0

    # frame 4: massive scroll clamps to content - viewport
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 100_000.0))], 0.064)
    content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
    offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
    offset.y.should be < content.y # clamped, not past the end
    (offset.y - (content.y - 100.0)).abs.should be < 1.0
  end

  it "clamps the offset before layout at the limit (no overshoot jitter)" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.pointer_moved(Egui::Pos2.new(50.0, 50.0))], 0.032)

    # Frame that overshoots hard: the layout offset must already be
    # clamped against the previous content size (upstream clamps in
    # ScrollState::prepare), so the last row is painted just above the
    # viewport bottom — not flung far above it and snapped back next
    # frame (scrolling down moves the content up past the limit).
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 100_000.0))], 0.048)
    last_row_y = ctx.painter.commands.select(Egui::TextCmd).last.pos.y
    last_row_y.should be > 0.0
    last_row_y.should be < 100.0

    # Further wheel events at the limit change nothing and keep painting
    # at the clamped offset.
    3.times do |i|
      draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 50.0))], 0.064 + i * 0.016)
      offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
      content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
      offset.y.should be_close(content.y - 100.0, 1.0)
      last_row_y = ctx.painter.commands.select(Egui::TextCmd).last.pos.y
      last_row_y.should be > 0.0
      last_row_y.should be < 100.0
    end
  end

  it "dragging the scrollbar thumb scrolls the content" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    # frame 1: layout — content overflows, scrollbar exists
    draw.call([] of Egui::Event, 0.016)
    viewport = ctx.memory.scroll_rects[scroll_id].not_nil!.rect
    content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
    content.y.should be > viewport.height
    max_offset = content.y - viewport.height

    # frame 2: press the track near the bottom (below the thumb) — the
    # thumb centers on the pointer, jumping the offset near the end.
    # The track is the strip RESERVED past the viewport's right edge.
    press = Egui::Pos2.new(viewport.right + 4.0, viewport.bottom - 10.0)
    draw.call([Egui::Event.pointer_moved(press),
      Egui::Event.pointer_pressed(press)], 0.032)
    offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
    offset.should be > 0.8 * max_offset

    # frame 3: drag up along the bar — the offset follows proportionally
    up = Egui::Pos2.new(press.x, viewport.top + 10.0)
    draw.call([Egui::Event.pointer_moved(up)], 0.048)
    dragged = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
    dragged.should be < offset / 2.0

    # frame 4: release — offset stays where it was dragged to
    draw.call([Egui::Event.pointer_released(up)], 0.064)
    after = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
    after.should be_close(dragged, 0.01)
  end

  it "thumb drag past the track end reverses without a dead run back" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    viewport = ctx.memory.scroll_rects[scroll_id].not_nil!.rect

    # Press the track near the bottom — the thumb centers on the
    # pointer, the offset jumps near the end.
    press = Egui::Pos2.new(viewport.right + 4.0, viewport.bottom - 10.0)
    draw.call([Egui::Event.pointer_moved(press),
      Egui::Event.pointer_pressed(press)], 0.032)

    # Drag the pointer 150px ABOVE the track's top: the offset is
    # pinned at 0 and the pointer has run 150px past the end.
    over = Egui::Pos2.new(press.x, viewport.top - 150.0)
    draw.call([Egui::Event.pointer_moved(over)], 0.048)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.should eq(0.0)

    # Reversing just 5px must scroll at once — no dead run back
    # through the 150 overshot pixels.
    back = Egui::Pos2.new(press.x, over.y + 5.0)
    draw.call([Egui::Event.pointer_moved(back)], 0.064)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.should be > 0.0
  end

  it "nested scroll areas: the inner one owns the scroll delta" do
    ctx = Egui::Context.new
    root = Egui::Id.from("spec")
    outer_id = root.child(1)                          # outer scroll area
    inner_id = outer_id.child(1).child(1)             # inner scroll area

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 300.0) do |outer|
        outer.scroll_area(max_height: 100.0) do |inner|
          40.times { |i| inner.label("inner row #{i}") }
        end
        5.times { |i| outer.label("outer row #{i}") }
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # pointer over the inner viewport (first thing in the outer content,
    # at the very top of the outer viewport)
    inner_center = ctx.memory.scroll_rects[inner_id]?.try &.rect.center
    inner_center.should_not be_nil
    draw.call([Egui::Event.pointer_moved(inner_center.not_nil!),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 30.0))], 0.032)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 30.0))], 0.048)

    inner_offset = ctx.memory.data.get_vec2(inner_id, Egui::Vec2.zero).y
    outer_offset = ctx.memory.data.get_vec2(outer_id, Egui::Vec2.zero).y
    inner_offset.should be > 0.0
    outer_offset.should eq(0.0)
  end

  it "scales wheel notches by style.scroll_speed (px per notch)" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0) do |s|
        60.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    draw.call([Egui::Event.pointer_moved(Egui::Pos2.new(50.0, 50.0))], 0.016)
    # the backend reports ±1.0 per wheel notch
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.032)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.048)
    before = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
    before.should be > 0.0

    # once ownership is stable, one notch moves exactly scroll_speed px
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.064)
    after = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
    after.should be_close(before + ctx.style.scroll_speed, 0.01)

    # the speed is theme-tunable at runtime
    ctx.theme.style.scroll_speed = 120.0
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.080)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
      .should be_close(after + 120.0, 0.01)
  end

  it "classic scrollbar: reserved column, arrows line-scroll, track pages" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0, scrollbar: :classic) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    # frame 1: layout — the classic column is carved out of the width,
    # so the viewport is CLASSIC_W narrower than the region.
    draw.call([] of Egui::Event, 0.016)
    viewport = ctx.memory.scroll_rects[scroll_id].not_nil!.rect
    viewport.width.should be_close(300.0 - Egui::ScrollArea::CLASSIC_W, 0.01)
    content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
    max_offset = content.y - viewport.height
    max_offset.should be > 0.0
    offset = ->{ ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y }

    # click the down arrow: one line (plus a little hold-repeat while
    # the button was down)
    w = Egui::ScrollArea::CLASSIC_W
    line = Egui::ScrollArea::LINE
    down_c = Egui::Pos2.new(viewport.right + w / 2, viewport.bottom - w / 2)
    draw.call([Egui::Event.pointer_moved(down_c),
      Egui::Event.pointer_pressed(down_c)], 0.032)
    draw.call([Egui::Event.pointer_released(down_c)], 0.048)
    offset.call.should be > 0.9 * line
    offset.call.should be < 2.5 * line

    # plain click on the track below the thumb: a page down
    page_pos = Egui::Pos2.new(viewport.right + w / 2, viewport.top + w + 40.0)
    draw.call([Egui::Event.pointer_moved(page_pos),
      Egui::Event.pointer_pressed(page_pos)], 0.064)
    draw.call([Egui::Event.pointer_released(page_pos)], 0.080)
    after_page = offset.call
    after_page.should be > Egui::ScrollArea::PAGE * 100.0

    # click the up arrow: back up by about a line
    up_c = Egui::Pos2.new(viewport.right + w / 2, viewport.top + w / 2)
    draw.call([Egui::Event.pointer_moved(up_c),
      Egui::Event.pointer_pressed(up_c)], 0.096)
    draw.call([Egui::Event.pointer_released(up_c)], 0.112)
    offset.call.should be < after_page - 0.9 * line

    # drag the thumb from the top of the track to the bottom: the
    # offset goes to the end of the content
    draw.call([Egui::Event.pointer_released(up_c)], 0.128)
    # move the pointer INSIDE the viewport so the wheel is owned here
    draw.call([Egui::Event.pointer_moved(
      Egui::Pos2.new(viewport.left + 10.0, viewport.top + 10.0))], 0.144)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, -100_000.0))], 0.160)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, -100_000.0))], 0.176)
    offset.call.should be_close(0.0, 0.01)
    track_top = viewport.top + Egui::ScrollArea::CLASSIC_W
    track_bottom = viewport.bottom - Egui::ScrollArea::CLASSIC_W
    thumb_c = Egui::Pos2.new(viewport.right + w / 2, track_top + 8.0)
    draw.call([Egui::Event.pointer_moved(thumb_c),
      Egui::Event.pointer_pressed(thumb_c)], 0.192)
    draw.call([Egui::Event.pointer_moved(
      Egui::Pos2.new(thumb_c.x, track_bottom - 8.0))], 0.208)
    draw.call([Egui::Event.pointer_released(
      Egui::Pos2.new(thumb_c.x, track_bottom - 8.0))], 0.224)
    offset.call.should be_close(max_offset, max_offset * 0.1 + 1.0)
  end

  it "vbar: :left reserves the strip and pins the bar to the left edge" do
    ctx = Egui::Context.new

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0, vbar: :left) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    viewport = ctx.memory.scroll_rects[Egui::Id.from("spec").child(1)].not_nil!.rect
    # the bar strip is reserved out of the content: the viewport is a
    # BAR_W narrower and shifted in from the region's left edge
    viewport.width.should be_close(300.0 - Egui::ScrollArea::BAR_W, 0.01)
    # the track: the 8px strip just outside the viewport's left edge
    # (flush to the region edge, off the content)
    track = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.rect.width <= Egui::ScrollArea::BAR_W && c.rect.height > 50.0 }
    track.should_not be_nil
    track.not_nil!.rect.left.should be <= viewport.left + 1.0
  end

  it "hbar: :bottom — horizontal wheel scrolling, thumb bar, clamp" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)
    shift = Egui::Modifiers.new(shift: true)
    plain = Egui::Modifiers.new

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 60.0, hbar: :bottom) do |s|
        s.label("x" * 400)
      end
      ctx.end_frame
    end

    # frame 1: layout — the single long row is wider than the viewport,
    # the horizontal track rides the RESERVED strip past the bottom
    # edge (the viewport lost BAR_W of height to it)
    draw.call([] of Egui::Event, 0.016)
    viewport = ctx.memory.scroll_rects[scroll_id].not_nil!.rect
    content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
    content.x.should be > viewport.width
    track = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.rect.height <= Egui::ScrollArea::BAR_W && c.rect.width > 100.0 }
    track.should_not be_nil
    track.not_nil!.rect.bottom.should be_close(viewport.bottom + Egui::ScrollArea::BAR_W, 0.01)

    # frame 2/3: pointer inside + Shift+wheel → the horizontal axis
    # consumes the delta, the vertical one stays put
    inside = Egui::Pos2.new(50.0, 30.0)
    draw.call([Egui::Event.pointer_moved(inside)], 0.032)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab, shift),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 3.0))], 0.048)
    offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
    offset.x.should be > 0.0
    offset.y.should eq(0.0)

    # frame 4: massive scroll clamps to content - viewport
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab, shift),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 100_000.0))], 0.064)
    content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
    offset = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
    (offset.x - (content.x - viewport.width)).abs.should be < 1.0

    # frame 5: plain wheel goes back to the vertical axis (nothing to
    # scroll there — the offset must not change)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab, plain),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 5.0))], 0.080)
    after = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero)
    after.x.should be_close(offset.x, 0.01)
    after.y.should eq(0.0)
  end

  it "classic hbar: :top reserves a row above the viewport" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    raw_frame(ctx)
    widget_ui(ctx).scroll_area(max_height: 100.0, scrollbar: :classic,
      hbar: :top) do |s|
      s.label("x" * 400)
    end
    ctx.end_frame

    viewport = ctx.memory.scroll_rects[scroll_id].not_nil!.rect
    w = Egui::ScrollArea::CLASSIC_W
    viewport.top.should be_close(w, 0.01)
    viewport.height.should be_close(100.0 - w, 0.01)
  end
end

describe "window resize (phase 5)" do
  it "dragging the corner grip grows the stored window size" do
    ctx = Egui::Context.new
    win_id = Egui::Id.from("window/demo")
    grip_center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ctx.window("demo") { |ui| ui.label("content") }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    initial = ctx.memory.layer_sizes[win_id].not_nil!
    # grip = bottom-right 12x12 of the window
    grip_center = Egui::Pos2.new(initial.x - 6.0, 0.0)
    # find the window rect: pos (24,24), height from layer_sizes
    grip_center = Egui::Pos2.new(24.0 + initial.x - 6.0, 24.0 + initial.y - 6.0)

    # press on the grip, drag down-right
    draw.call([Egui::Event.pointer_moved(grip_center),
      Egui::Event.pointer_pressed(grip_center)], 0.032)
    moved = grip_center + Egui::Vec2.new(30.0, 20.0)
    draw.call([Egui::Event.pointer_moved(moved)], 0.048)
    draw.call([] of Egui::Event, 0.064)

    grown = ctx.memory.layer_sizes[win_id].not_nil!
    grown.x.should be > initial.x + 10.0
    grown.y.should be > initial.y + 5.0
  end

  it "shrinking the window fixes its size and clips content on both axes" do
    ctx = Egui::Context.new
    win_id = Egui::Id.from("window/demo")
    grip_center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ctx.window("demo") do |ui|
        20.times { |i| ui.label("line #{i}") }
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    initial = ctx.memory.layer_sizes[win_id].not_nil!
    grip_center = Egui::Pos2.new(24.0 + initial.x - 6.0, 24.0 + initial.y - 6.0)

    # press on the grip, drag up-left to shrink below the content height
    draw.call([Egui::Event.pointer_moved(grip_center),
      Egui::Event.pointer_pressed(grip_center)], 0.032)
    moved = grip_center + Egui::Vec2.new(-150.0, -20.0)
    draw.call([Egui::Event.pointer_moved(moved)], 0.048)
    draw.call([Egui::Event.pointer_released(moved)], 0.064)

    # the window keeps the user-set size instead of re-fitting the content
    shrunk = ctx.memory.layer_sizes[win_id].not_nil!
    ctx.memory.fixed_size_layers.includes?(win_id).should be_true
    shrunk.y.should be < initial.y - 10.0

    # content is clipped to the window rect — vertically too, not just
    # the old 1e6-tall horizontal strip
    draw.call([] of Egui::Event, 0.080)
    text = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text.starts_with?("line ") }.not_nil!
    text.clip.max.y.should be_close(24.0 + shrunk.y, 0.01)
    text.clip.max.x.should be_close(24.0 + shrunk.x, 0.01)
  end
end

describe "textures & images (phase 6)" do
  it "register_rgba produces ImageCmd with the texture id" do
    ctx = Egui::Context.new
    tex = ctx.textures.register_rgba(2, 2, Bytes.new(16, 255_u8))
    tex.should be > 0

    raw_frame(ctx)
    widget_ui(ctx).image(tex, Egui::Vec2.new(50.0, 40.0))
    ctx.end_frame

    cmd = ctx.painter.commands.select(Egui::ImageCmd).first
    cmd.texture_id.should eq(tex)
    cmd.rect.width.should eq(50.0)
    cmd.rect.height.should eq(40.0)
  end

  it "stream textures can be updated in place and destroyed" do
    ctx = Egui::Context.new
    stream = ctx.textures.create_stream(2, 2)
    stream.should be > 0

    ctx.textures.update(stream, 2, 2, Bytes.new(16, 128_u8))
    ctx.textures.destroy(stream)
    # a fresh texture must not reuse the destroyed id deterministically
    # (the GPU registry frees the slot; the dummy one just moves on)
    other = ctx.textures.create_stream(4, 4)
    other.should be > 0
  end

  it "hue bar paints the full rainbow gradient (uv 0..1)" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(255, 0, 0)

    raw_frame(ctx)
    widget_ui(ctx).color_edit32(color) { |c| color = c }
    ctx.end_frame

    images = ctx.painter.commands.select(Egui::ImageCmd)
    images.size.should eq(3) # SV square + hue bar + alpha bar
    bar = images[1]
    bar.uv.min.x.should be < 0.01
    bar.uv.width.should be > 0.99
  end

  it "texture cache is bounded per hue step" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(255, 0, 0)
    raw_frame(ctx)
    widget_ui(ctx).color_edit32(color) { |c| color = c }
    ctx.end_frame
    before = ctx.memory.texture_cache.size

    # same hue again → no new textures
    raw_frame(ctx)
    widget_ui(ctx).color_edit32(color) { |c| color = c }
    ctx.end_frame
    ctx.memory.texture_cache.size.should eq(before)
  end
end

describe "hsv conversions (phase 6)" do
  it "roundtrips through hsv within one quantization step" do
    samples = [
      Egui::Color32.rgb(255, 0, 0), Egui::Color32.rgb(0, 255, 0),
      Egui::Color32.rgb(0, 0, 255), Egui::Color32.rgb(128, 64, 200),
      Egui::Color32.rgb(255, 255, 255), Egui::Color32.rgb(10, 10, 10),
      Egui::Color32.rgb(0, 200, 200), Egui::Color32.rgb(255, 128, 0),
    ]
    samples.each do |c|
      hsv = Egui::Hsva.from_color(c)
      hsv.v.should be >= 0.0
      hsv.v.should be <= 1.0
      back = hsv.to_color
      (back.r.to_i - c.r.to_i).abs.should be <= 2
      (back.g.to_i - c.g.to_i).abs.should be <= 2
      (back.b.to_i - c.b.to_i).abs.should be <= 2
    end
  end

  it "picks pure hues on the wheel edges" do
    Egui::Hsva.new(0.0, 1.0, 1.0, 1.0).to_color.should eq(Egui::Color32.rgb(255, 0, 0))
    Egui::Hsva.new(1.0 / 3.0, 1.0, 1.0, 1.0).to_color.should eq(Egui::Color32.rgb(0, 255, 0))
    Egui::Hsva.new(2.0 / 3.0, 1.0, 1.0, 1.0).to_color.should eq(Egui::Color32.rgb(0, 0, 255))
  end

  it "dragging the SV square changes the color" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(255, 0, 0) # pure red: s=1, v=1
    square_center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      # square = first widget of the picker: id spec.child(1)
      r = ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
      r.rect
    end

    rect = draw.call([] of Egui::Event, 0.016)
    # click near the left edge of the square: saturation → ~0
    # (the picker rect is inset by ColorPicker::PAD)
    pad = Egui::ColorPicker::PAD
    left = Egui::Pos2.new(rect.left + pad + 2.0, rect.top + pad + 2.0)
    draw.call([Egui::Event.pointer_moved(left),
      Egui::Event.pointer_pressed(left),
      Egui::Event.pointer_released(left)], 0.032)

    color.should_not eq(Egui::Color32.rgb(255, 0, 0))
    # low saturation + high value at hue 0 ≈ near-white
    color.r.should be > 200
    color.g.should be > 180
    color.b.should be > 180
  end

  it "keeps the hue when dragging the SV square into the white corner" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(0, 0, 255) # pure blue: h = 2/3
    square = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      r = widget_ui(ctx).color_edit32(color) { |c| color = c }
      ctx.end_frame
      # the SV square sits PAD inside the picker rect
      pad = Egui::ColorPicker::PAD
      Egui::Rect.from_min_size(
        r.rect.min + Egui::Vec2.new(pad, pad), Egui::Vec2.new(180.0, 180.0))
    end

    square = draw.call([] of Egui::Event, 0.016)
    # click the white corner: s = 0, v = 1 → the color becomes pure
    # white, whose hue is undefined (from_color would say 0 = red)
    corner = Egui::Pos2.new(square.not_nil!.left, square.not_nil!.top)
    draw.call([Egui::Event.pointer_moved(corner),
      Egui::Event.pointer_pressed(corner),
      Egui::Event.pointer_released(corner)], 0.032)

    color.should eq(Egui::Color32.rgb(255, 255, 255))
    Egui::Hsva.from_color(color).h.should eq(0.0) # the naive roundtrip loses the hue

    # next frame the picker must still remember the blue hue (upstream
    # color_cache: white → the Hsva it was produced from)
    draw.call([] of Egui::Event, 0.048)
    cached = ctx.memory.color_cache[color].not_nil!
    cached.h.should be_close(2.0 / 3.0, 0.01)
  end

  it "dragging the alpha bar changes only the alpha channel" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgba(255, 0, 0, 255)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      r = widget_ui(ctx).color_edit32(color) { |c| color = c }
      ctx.end_frame
      r.rect
    end

    rect = draw.call([] of Egui::Event, 0.016)
    # alpha bar: PAD + the square (180) + hue bar (6 + 16) + gap 6
    pad = Egui::ColorPicker::PAD
    bar_top = rect.top + pad + 180.0 + 6.0 + 16.0 + 6.0
    # click near the left edge: alpha → ~0
    left = Egui::Pos2.new(rect.left + pad + 2.0, bar_top + 8.0)
    draw.call([Egui::Event.pointer_moved(left),
      Egui::Event.pointer_pressed(left),
      Egui::Event.pointer_released(left)], 0.032)

    color.r.should eq(255) # RGB untouched
    color.g.should eq(0)
    color.b.should eq(0)
    color.a.should be < 60 # nearly fully transparent
  end

  it "shows the color name and editable hex/rgb/alpha fields" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(255, 0, 0)

    raw_frame(ctx)
    widget_ui(ctx).color_edit32(color) { |c| color = c }
    ctx.end_frame

    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("Red")          # exact table match
    texts.should contain("#FF0000")      # hex field
    texts.should contain("255")          # R channel field
    texts.should contain("100%")         # alpha percent field
  end

  it "names off-table colors by nearest CSS match" do
    Egui::ColorPicker.color_name(Egui::Color32.rgb(250, 5, 10)).should eq("Red")
    Egui::ColorPicker.color_name(Egui::Color32.rgb(70, 140, 200)).should eq("Steel Blue")
    Egui::ColorPicker.color_name(Egui::Color32.rgb(250, 250, 250)).should eq("Mint Cream")
  end
end

describe "color picker text parsing" do
  it "parses hex #RGB, #RRGGBB and #RRGGBBAA" do
    Egui::ColorPicker.parse_hex?("#f00").should eq(Egui::Color32.rgb(255, 0, 0))
    Egui::ColorPicker.parse_hex?("#FF8000").should eq(Egui::Color32.rgb(255, 128, 0))
    Egui::ColorPicker.parse_hex?("00ff0080").should eq(Egui::Color32.rgba(0, 255, 0, 128))
    Egui::ColorPicker.parse_hex?("#XYZ").should be_nil
    Egui::ColorPicker.parse_hex?("#12345").should be_nil
    Egui::ColorPicker.parse_hex?("").should be_nil
  end

  it "validates rgb channels as integers 0..255" do
    Egui::ColorPicker.parse_channel?("255").should eq(255)
    Egui::ColorPicker.parse_channel?(" 12 ").should eq(12)
    Egui::ColorPicker.parse_channel?("256").should be_nil
    Egui::ColorPicker.parse_channel?("-1").should be_nil
    Egui::ColorPicker.parse_channel?("abc").should be_nil
  end

  it "validates percents 0..100 (alpha field)" do
    Egui::ColorPicker.parse_percent?("100%").should eq(1.0)
    Egui::ColorPicker.parse_percent?("50").should eq(0.5)
    Egui::ColorPicker.parse_percent?("12.5%").should eq(0.125)
    Egui::ColorPicker.parse_percent?("150%").should be_nil
    Egui::ColorPicker.parse_percent?("-5%").should be_nil
    Egui::ColorPicker.parse_percent?("abc").should be_nil
  end

  it "typing a hex value in the readout field edits the color" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(0, 0, 255)
    # the picker with its fields is taller than widget_ui's 300pt
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 600.0)))
      ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # click the hex field (on its text position) — focus lands next frame
    hex_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "#0000FF" }.not_nil!
    pos = hex_cmd.pos
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([] of Egui::Event, 0.040) # focus lands this frame
    # select all, release the key (held modifiers block typing),
    # then type over the selection
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, modifiers: ctrl)], 0.048)
    draw.call([Egui::Event.key_released(Egui::KeyCode::A)], 0.056)
    draw.call([Egui::Event.text_input("#FF0000")], 0.064)

    color.should eq(Egui::Color32.rgb(255, 0, 0))
  end

  it "typing a percent alpha edits only the alpha channel" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgba(0, 0, 255, 255)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 600.0)))
      ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    alpha_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "100%" }.not_nil!
    pos = alpha_cmd.pos
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([] of Egui::Event, 0.040) # focus lands this frame
    # the alpha is a NumberInput: typing seeds a fresh buffer (the
    # "%" is a painted suffix, only digits land), Enter commits
    draw.call([Egui::Event.text_input("50%")], 0.048)
    color.should eq(Egui::Color32.rgba(0, 0, 255, 255)) # not yet — buffer
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.056)
    color.should eq(Egui::Color32.rgba(0, 0, 255, 128))
  end

  it "the spin arrows step the R channel" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(128, 0, 255)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 600.0)))
      ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    r_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "128" }.not_nil!
    pos = r_cmd.pos
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([] of Egui::Event, 0.040) # focus lands this frame
    # Up steps immediately (Windows updown semantics) — no Enter
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Up)], 0.048)
    color.should eq(Egui::Color32.rgb(129, 0, 255))
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.056)
    draw.call([] of Egui::Event, 0.064)
    color.should eq(Egui::Color32.rgb(128, 0, 255))
  end

  it "the mouse wheel over the fields steps the value" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(128, 0, 255)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 600.0)))
      ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    r_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "128" }.not_nil!
    pos = r_cmd.pos
    # hover the field (its scroll sink registered the previous frame),
    # then wheel up — the field eats the delta and steps
    draw.call([Egui::Event.pointer_moved(pos)], 0.032)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 120.0))], 0.048)
    color.should eq(Egui::Color32.rgb(129, 0, 255))

    # wheel down steps back
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, -120.0))], 0.064)
    color.should eq(Egui::Color32.rgb(128, 0, 255))

    # over the alpha field the wheel drives the percents (255 → 100%,
    # one step down → 99%)
    alpha_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "100%" }.not_nil!
    draw.call([Egui::Event.pointer_moved(alpha_cmd.pos)], 0.080)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, -120.0))], 0.096)
    color.should eq(Egui::Color32.rgba(128, 0, 255, 252))
  end

  it "an invalid value keeps the color and blurs back to the formatted one" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(0, 0, 255)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 600.0)))
      ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    hex_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "#0000FF" }.not_nil!
    pos = hex_cmd.pos
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([] of Egui::Event, 0.040) # focus lands this frame
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, modifiers: ctrl)], 0.048)
    draw.call([Egui::Event.key_released(Egui::KeyCode::A)], 0.056)
    # "GG" is not a hex value — the color must not change
    draw.call([Egui::Event.text_input("#GG")], 0.064)
    color.should eq(Egui::Color32.rgb(0, 0, 255))

    # blur: click far outside the field — the buffer drops and the
    # formatted text returns a frame later
    far = Egui::Pos2.new(400.0, 400.0)
    draw.call([Egui::Event.pointer_moved(far),
      Egui::Event.pointer_pressed(far),
      Egui::Event.pointer_released(far)], 0.080)
    draw.call([] of Egui::Event, 0.096)
    draw.call([] of Egui::Event, 0.104)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("#0000FF")
    texts.should_not contain("#GG")
  end

  it "Enter commits a valid hex, an invalid one stays editable" do
    ctx = Egui::Context.new
    color = Egui::Color32.rgb(0, 0, 255)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 600.0)))
      ui.color_edit32(color) { |c| color = c }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    hex_cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "#0000FF" }.not_nil!
    pos = hex_cmd.pos
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([] of Egui::Event, 0.040) # focus lands this frame
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, modifiers: ctrl)], 0.048)
    draw.call([Egui::Event.key_released(Egui::KeyCode::A)], 0.056)

    # an invalid value: Enter does NOT discard it — the text stays in
    # the field, the color is untouched
    draw.call([Egui::Event.text_input("#GG")], 0.064)
    color.should eq(Egui::Color32.rgb(0, 0, 255))
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.072)
    color.should eq(Egui::Color32.rgb(0, 0, 255))
    draw.call([] of Egui::Event, 0.080)
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should contain("#GG")

    # fix the typo to a valid shorthand — Enter commits and the next
    # frame shows the NORMALIZED 6-digit form of the new color
    2.times do |i|
      draw.call([Egui::Event.key_pressed(Egui::KeyCode::Backspace)], 0.088 + i * 0.008)
    end
    draw.call([Egui::Event.text_input("f00")], 0.104)
    color.should eq(Egui::Color32.rgb(255, 0, 0))
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.112)
    draw.call([] of Egui::Event, 0.120)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("#FF0000")
    texts.should_not contain("#f00")
  end
end

describe "interaction clipping (overflowing widgets)" do
  it "does not click or hover widgets outside their panel's clip rect" do
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(400.0, 200.0))
    ctx = Egui::Context.new
    button_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw = Egui::RawInput.new(screen, events, time)
      ctx.begin_frame(raw)
      ctx.central_panel do |ui|
        30.times { |i| ui.label("row #{i}") } # push content past the panel bottom
        r = ui.button("Overflow")
        button_rect = r.rect
      end
      ctx.bottom_panel { |ui| ui.label("fps") }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([] of Egui::Event, 0.032)
    rect = button_rect.not_nil!
    rect.bottom.should be > 200.0 # the button overflows the 200px screen

    # click right on the overflowing button — it must not react
    center = Egui::Pos2.new(rect.center.x, rect.center.y)
    resp = nil
    draw.call([Egui::Event.pointer_moved(center),
      Egui::Event.pointer_pressed(center)], 0.048)
    raw = Egui::RawInput.new(screen, [Egui::Event.pointer_released(center)], 0.064)
    ctx.begin_frame(raw)
    ctx.central_panel do |ui|
      30.times { |i| ui.label("row #{i}") }
      resp = ui.button("Overflow")
    end
    ctx.bottom_panel { |ui| ui.label("fps") }
    ctx.end_frame

    resp.not_nil!.clicked?.should be_false
    resp.not_nil!.hovered?.should be_false
  end

  it "clips interaction of widgets inside a horizontal row to their panel" do
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(400.0, 200.0))
    ctx = Egui::Context.new
    button_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw = Egui::RawInput.new(screen, events, time)
      ctx.begin_frame(raw)
      ctx.central_panel do |ui|
        30.times { |i| ui.label("row #{i}") } # push content past the panel bottom
        ui.horizontal do |row|
          r = row.button("Overflow")
          button_rect = r.rect
        end
      end
      ctx.bottom_panel { |ui| ui.label("fps") }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([] of Egui::Event, 0.032)
    rect = button_rect.not_nil!
    rect.bottom.should be > 200.0 # the row's button overflows the 200px screen

    # click right on the overflowing button — it must not react (the
    # horizontal row inherits the panel's clip rect)
    center = Egui::Pos2.new(rect.center.x, rect.center.y)
    resp = nil
    draw.call([Egui::Event.pointer_moved(center),
      Egui::Event.pointer_pressed(center)], 0.048)
    raw = Egui::RawInput.new(screen, [Egui::Event.pointer_released(center)], 0.064)
    ctx.begin_frame(raw)
    ctx.central_panel do |ui|
      30.times { |i| ui.label("row #{i}") }
      ui.horizontal { |row| resp = row.button("Overflow") }
    end
    ctx.bottom_panel { |ui| ui.label("fps") }
    ctx.end_frame

    resp.not_nil!.clicked?.should be_false
    resp.not_nil!.hovered?.should be_false
  end
end

describe "cursor icons (CSS cursor)" do
  it "maps every CursorIcon to its exact CSS keyword" do
    Egui::CursorIcon.values.size.should eq(35)
    Egui::CursorIcon::Default.to_css.should eq("default")
    Egui::CursorIcon::None.to_css.should eq("none")
    Egui::CursorIcon::Pointer.to_css.should eq("pointer")
    Egui::CursorIcon::ContextMenu.to_css.should eq("context-menu")
    Egui::CursorIcon::VerticalText.to_css.should eq("vertical-text")
    Egui::CursorIcon::NotAllowed.to_css.should eq("not-allowed")
    Egui::CursorIcon::EwResize.to_css.should eq("ew-resize")
    Egui::CursorIcon::NeswResize.to_css.should eq("nesw-resize")
    Egui::CursorIcon::NwseResize.to_css.should eq("nwse-resize")
    Egui::CursorIcon::ColResize.to_css.should eq("col-resize")
    Egui::CursorIcon::SeResize.to_css.should eq("se-resize")
    Egui::CursorIcon::ZoomIn.to_css.should eq("zoom-in")
  end

  it "round-trips every CSS cursor keyword" do
    Egui::CursorIcon.values.each do |icon|
      Egui::CursorIcon.parse?(icon.to_css).should eq(icon)
    end
    Egui::CursorIcon.parse?("pointer").should eq(Egui::CursorIcon::Pointer)
    Egui::CursorIcon.parse?("ew-resize").should eq(Egui::CursorIcon::EwResize)
    Egui::CursorIcon.parse?("auto").should eq(Egui::CursorIcon::Default)
    Egui::CursorIcon.parse?("not-a-cursor").should be_nil
  end

  it "shows the style interact_cursor over a hovered button and resets next frame" do
    ctx = Egui::Context.new
    ctx.style.visuals.interact_cursor.should eq(Egui::CursorIcon::Pointer)
    center = nil

    raw_frame(ctx, time: 0.016)
    ctx.window("demo") { |ui| center = ui.button("Click me").rect.center }
    ctx.end_frame

    # hover frame → the style's pointer
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.button("Click me") }
    ctx.cursor_icon.should eq(Egui::CursorIcon::Pointer)
    ctx.end_frame

    # pointer moved away → back to default
    raw_frame(ctx, events: [Egui::Event.pointer_moved(Egui::Pos2.new(500.0, 500.0))], time: 0.048)
    ctx.window("demo") { |ui| ui.button("Click me") }
    ctx.cursor_icon.should eq(Egui::CursorIcon::Default)
    ctx.end_frame
  end

  it "Button#cursor overrides the style cursor" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    center = widget_ui(ctx).add(Egui::Button.new("zoom").cursor(:zoom_in)).rect.center
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(center)], time: 0.032)
    widget_ui(ctx).add(Egui::Button.new("zoom").cursor(:zoom_in))
    ctx.cursor_icon.should eq(Egui::CursorIcon::ZoomIn)
    ctx.end_frame
  end

  it "hyperlink hover shows the pointer; on_hover_cursor sets any icon" do
    ctx = Egui::Context.new
    ctx.style.visuals.interact_cursor = nil # hyperlink is explicit
    center = nil

    raw_frame(ctx, time: 0.016)
    center = widget_ui(ctx).hyperlink_to("egui", "https://egui.rs").rect.center
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(center)], time: 0.032)
    widget_ui(ctx).hyperlink_to("egui", "https://egui.rs")
    ctx.cursor_icon.should eq(Egui::CursorIcon::Pointer)
    ctx.end_frame

    # on_hover_cursor on an arbitrary interact rect
    rect = Egui::Rect.from_min_size(Egui::Pos2.new(50.0, 50.0), Egui::Vec2.new(80.0, 20.0))
    raw_frame(ctx, time: 0.048)
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(rect.center)], time: 0.064)
    ui = widget_ui(ctx)
    resp = ui.interact(rect, ui.next_widget_id, Egui::Sense.click)
    resp.on_hover_cursor(Egui::CursorIcon::Help)
    resp.hovered?.should be_true
    ctx.cursor_icon.should eq(Egui::CursorIcon::Help)
    ctx.end_frame
  end

  it "drag_value hover shows ew-resize" do
    ctx = Egui::Context.new
    center = nil

    raw_frame(ctx, time: 0.016)
    center = widget_ui(ctx).drag_value(1.5) { |v| }.rect.center
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(center)], time: 0.032)
    widget_ui(ctx).drag_value(1.5) { |v| }
    ctx.cursor_icon.should eq(Egui::CursorIcon::EwResize)
    ctx.end_frame
  end
end

describe "theme (global style + per-widget overrides)" do
  it "defaults to the dark theme" do
    ctx = Egui::Context.new
    ctx.theme.name.should eq("dark")
    ctx.theme.dark?.should be_true
    ctx.style.should be(ctx.theme.style)
  end

  it "swaps the theme instantly — the next frame paints the new palette" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ctx.central_panel { |ui| ui.label("hello") }
    ctx.end_frame
    dark_fill = ctx.theme.style.visuals.panel_fill

    ctx.theme = Egui::Theme.light
    ctx.theme.dark?.should be_false
    ctx.style.visuals.panel_fill.should_not eq(dark_fill)

    raw_frame(ctx, time: 0.032)
    ctx.central_panel { |ui| ui.label("hello") }
    cmds = ctx.end_frame
    panel = cmds.select(Egui::RectCmd).find do |c|
      c.fill && c.fill != Egui::Color32.rgba(0, 0, 0, 0)
    end
    panel.not_nil!.fill.should eq(ctx.theme.style.visuals.panel_fill)
  end

  it "merges widget style overrides over the theme (nil = inherit)" do
    ctx = Egui::Context.new
    red = Egui::Color32.rgb(170, 40, 40)

    raw_frame(ctx)
    widget_ui(ctx).add(Egui::Button.new("OK").style { |s| s.background = red })
    rects = ctx.end_frame.select(Egui::RectCmd)
    rects.any?(&.fill.==(red)).should be_true
  end

  it "overridden fields survive a theme swap; inherited fields follow it" do
    ctx = Egui::Context.new
    red = Egui::Color32.rgb(170, 40, 40)
    button = ->(ui : Egui::Ui) do
      ui.add(Egui::Button.new("OK").style { |s| s.background = red })
      ui.add(Egui::Button.new("plain"))
    end

    raw_frame(ctx)
    button.call(widget_ui(ctx))
    ctx.end_frame

    ctx.theme = Egui::Theme.light
    light_text = ctx.theme.style.visuals.text_color
    light_fill = ctx.theme.style.visuals.button_weak

    raw_frame(ctx, time: 0.032)
    ui = widget_ui(ctx)
    ui.add(Egui::Button.new("OK").style { |s| s.background = red })
    ui.add(Egui::Button.new("plain"))
    ctx.end_frame

    # The overridden button keeps its custom fill; the plain button took
    # the light theme's fill; both labels use the light theme's text
    # color (nobody overrode it).
    rects = ctx.painter.commands.select(Egui::RectCmd)
    rects.any? { |c| c.fill == red }.should be_true
    rects.any? { |c| c.fill == light_fill }.should be_true
    text_cmds = ctx.painter.commands.select(Egui::TextCmd)
    text_cmds.select(&.text.==("OK")).all?(&.color.==(light_text)).should be_true
    text_cmds.select(&.text.==("plain")).all?(&.color.==(light_text)).should be_true
  end

  it "WidgetStyle#merge_over copies the theme and applies only set fields" do
    base = Egui::Theme.dark.style
    ws = Egui::WidgetStyle.new
    ws.text_color = Egui::Color32.rgb(1, 2, 3)
    merged = ws.merge_over(base)

    merged.should_not be(base)
    merged.visuals.text_color.should eq(Egui::Color32.rgb(1, 2, 3))
    merged.visuals.button_weak.should eq(base.visuals.button_weak)
    # mutating the merged copy must not leak into the theme
    merged.visuals.button_weak = Egui::Color32.rgb(9, 9, 9)
    base.visuals.button_weak.should_not eq(Egui::Color32.rgb(9, 9, 9))
  end
end

describe "modal scrim follows the theme" do
  it "paints visuals.modal_dim; light theme lightens it" do
    ctx = Egui::Context.new
    dim = nil

    raw_frame(ctx)
    ctx.modal("m") { |ui| ui.label("blocked") }
    ctx.end_frame
    dim = ctx.painter.commands.select(Egui::RectCmd)
      .find(&.fill.==(ctx.theme.style.visuals.modal_dim))
    dim.should_not be_nil

    ctx.theme = Egui::Theme.light
    raw_frame(ctx, time: 0.032)
    ctx.modal("m") { |ui| ui.label("blocked") }
    ctx.end_frame
    ctx.painter.commands.select(Egui::RectCmd)
      .any?(&.fill.==(Egui::Color32.rgba(0, 0, 0, 70))).should be_true
  end
end

describe "Visuals#fade_color (theme-aware weak variants)" do
  it "darkens on dark themes, lightens on light ones" do
    dark = Egui::Theme.dark.style.visuals
    light = Egui::Theme.light.style.visuals
    base = Egui::Color32.rgb(100, 100, 100)

    faded = dark.fade_color(base, 0.5)
    faded.r.should eq(50)
    faded.g.should eq(50)
    faded.b.should eq(50)

    lightened = light.fade_color(base, 0.5)
    lightened.r.should eq(178)
    lightened.g.should eq(178)
    lightened.b.should eq(178)
  end

  it "hint text fades the right way in both themes" do
    dark = Egui::Theme.dark.style.visuals
    light = Egui::Theme.light.style.visuals
    dark.fade_color(dark.text_color, 0.55).r.should be < dark.text_color.r
    light.fade_color(light.text_color, 0.55).r.should be > light.text_color.r
  end
end

describe "Sidebar (sections + tabs)" do
  it "renders sections and tabs and reports the new selection on click" do
    ctx = Egui::Context.new
    sections = [
      Egui::Sidebar::Section.new("One", ["A", "B"]),
      Egui::Sidebar::Section.new("Two", ["C"]),
    ]
    section = 0
    tab = 0

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      resp = widget_ui(ctx).sidebar(sections, section, tab) do |s, t|
        section = s
        tab = t
      end
      ctx.end_frame
      resp
    end

    # frame 1: layout — section titles (uppercased) + tab texts painted
    draw.call([] of Egui::Event, 0.016)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    {"ONE", "TWO", "A", "B", "C"}.each { |t| texts.should contain(t) }
    section.should eq(0)
    tab.should eq(0)

    # tab interaction rects in creation order (A, B, C) — skip the
    # 1px separator rect between the sections
    a_rect, b_rect, c_rect =
      ctx.memory.widget_rects.values.select { |r| r.height > 5.0 }

    # click tab B (same section) — press, then release lands the click
    draw.call([Egui::Event.pointer_moved(b_rect.center),
      Egui::Event.pointer_pressed(b_rect.center)], 0.032)
    resp = draw.call([Egui::Event.pointer_released(b_rect.center)], 0.048)
    resp.changed?.should be_true
    section.should eq(0)
    tab.should eq(1)

    # click tab C — the selection jumps to the other section
    draw.call([Egui::Event.pointer_moved(c_rect.center),
      Egui::Event.pointer_pressed(c_rect.center)], 0.064)
    draw.call([Egui::Event.pointer_released(c_rect.center)], 0.080)
    section.should eq(1)
    tab.should eq(0)

    # clicking the already-selected tab reports no change
    draw.call([Egui::Event.pointer_moved(c_rect.center),
      Egui::Event.pointer_pressed(c_rect.center)], 0.096)
    resp = draw.call([Egui::Event.pointer_released(c_rect.center)], 0.112)
    resp.changed?.should be_false
    section.should eq(1)
    tab.should eq(0)
  end

  it "paints the selected tab with the selection fill and the hovered one weak" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    widget_ui(ctx).sidebar(
      [Egui::Sidebar::Section.new("S", ["x", "y"])], 0, 1) { |s, t| }
    ctx.end_frame

    x_rect, y_rect = ctx.memory.widget_rects.values
    selected = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.selection_fill }.not_nil!
    # the fill sits on the selected tab (y, the second), not on x
    selected.rect.min.y.should be_close(y_rect.min.y, 0.01)
    selected.rect.min.y.should be > x_rect.min.y
  end

  it "styles tabs from the stylesheet: flush list, no separators, padded boxes" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    widget_ui(ctx).sidebar(
      [Egui::Sidebar::Section.new("S", ["a", "b"])], 0, 0) { |s, t| }
    ctx.end_frame

    a_rect, b_rect = ctx.memory.widget_rects.values
    # zero gap between tab buttons (only the styled tab_spacing may
    # separate them; the layout's item_spacing is dropped)
    (b_rect.min.y - a_rect.max.y).should be_close(
      ctx.stylesheet.resolve("sidebar").f64("tab_spacing", 0.0), 0.01)
    # no separator lines anymore — sections are spaced, not ruled
    ctx.painter.commands.select(Egui::LineCmd).should be_empty
    # padding grows the button: height ≥ text + padding.top + padding.bottom
    pad = ctx.stylesheet.resolve("sidebar.tab").box("padding")
    text_h = ctx.fonts.measure("a", ctx.style.font_size).y
    a_rect.height.should be >= text_h + pad.vertical
  end

  it "re-reads the stylesheet after a live rule tweak" do
    ctx = Egui::Context.new
    sheet = ctx.stylesheet

    raw_frame(ctx)
    widget_ui(ctx).sidebar(
      [Egui::Sidebar::Section.new("S", ["a"])], 0, 0) { |s, t| }
    ctx.end_frame
    before = ctx.memory.widget_rects.values.first.height

    # CSS-like runtime restyle: more tab padding → taller buttons
    sheet.rule(Egui::Sidebar::TAB_CLASS, Egui::StyleVars{
      "padding.top"    => 14.0,
      "padding.bottom" => 14.0,
    })
    raw_frame(ctx, time: 0.032)
    widget_ui(ctx).sidebar(
      [Egui::Sidebar::Section.new("S", ["a"])], 0, 0) { |s, t| }
    ctx.end_frame
    after = ctx.memory.widget_rects.values.first.height
    after.should be > before + 12.0
  end

  it "nests a close button per closable tab: the X eats the click" do
    ctx = Egui::Context.new
    sections = [Egui::Sidebar::Section.new("One", ["A", "B"], closable: true)]
    section = 0
    tab = 0
    closed = nil.as({Int32, Int32}?)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      widget_ui(ctx).sidebar(sections, section, tab,
        on_close: ->(s : Int32, t : Int32) { closed = {s, t} }) do |s, t|
        section = s
        tab = t
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # one X (2 line segments) per closable tab
    ctx.painter.commands.select(Egui::LineCmd).size.should eq(4)
    # hit targets: wide rects are tabs, small ones the nested X buttons
    tab_rects = ctx.memory.widget_rects.values.select { |r| r.width > 100.0 }
    close_rects = ctx.memory.widget_rects.values.select { |r| r.width <= 100.0 }
    tab_rects.size.should eq(2)
    close_rects.size.should eq(2)

    # click the second tab's X: reported closed, tab NOT selected
    x = close_rects[1].center
    draw.call([Egui::Event.pointer_moved(x),
      Egui::Event.pointer_pressed(x)], 0.032)
    draw.call([Egui::Event.pointer_released(x)], 0.048)
    closed.should eq({0, 1})
    section.should eq(0)
    tab.should eq(0)

    # the tab body (away from the X) still selects normally — click
    # the *second* tab's body; the first one is already selected
    body = Egui::Pos2.new(tab_rects[1].min.x + 20.0, tab_rects[1].center.y)
    draw.call([Egui::Event.pointer_moved(body),
      Egui::Event.pointer_pressed(body)], 0.064)
    draw.call([Egui::Event.pointer_released(body)], 0.080)
    section.should eq(0)
    tab.should eq(1)
    closed.should eq({0, 1}) # no new close
  end

  it "survives an empty section list" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    widget_ui(ctx).sidebar([] of Egui::Sidebar::Section, 0, 0) { |s, t| }
    ctx.end_frame
    ctx.painter.commands.select(Egui::LineCmd).should be_empty
  end

  it "scrolls overflowing tabs: they lay out past the bottom, clipped to the viewport" do
    ctx = Egui::Context.new
    # A 90px-tall panel: the section header + first tab fit, the rest
    # overflow. The column rides a scroll area now, so overflowing tabs
    # are laid out past the bottom (instead of being dropped) and every
    # paint command / hit rect is clipped to the 90px viewport.
    short = Egui::Ui.new(ctx, Egui::Id.from("spec"),
      Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(300.0, 90.0)))

    closed = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      short.sidebar(
        [Egui::Sidebar::Section.new("S", ["a", "b", "c"], closable: true)],
        0, 0, on_close: ->(s : Int32, t : Int32) { closed = {s, t} }) { |s, t| }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)

    # All three tabs are laid out (none dropped), and at least one
    # overflows past the panel bottom.
    tab_rects = ctx.memory.widget_rects.values.select { |r| r.width > 100.0 && r.height > 5.0 }
    tab_rects.size.should eq(3)
    tab_rects.any? { |r| r.max.y > 90.0 }.should be_true
    # One close X (2 line segments) per tab — the overflowed ones paint
    # too, but every X command carries the viewport clip.
    xs = ctx.painter.commands.select(Egui::LineCmd)
    xs.size.should eq(2 * tab_rects.size)
    xs.each { |cmd| cmd.clip.max.y.should be <= 90.0 }

    # A click on an overflowed tab's X (below the panel edge) is
    # blocked by the clip: no close, no selection change.
    x = Egui::Pos2.new(tab_rects[2].right - 14.0, tab_rects[2].center.y)
    x.y.should be > 90.0
    draw.call([Egui::Event.pointer_moved(x),
      Egui::Event.pointer_pressed(x)], 0.032)
    draw.call([Egui::Event.pointer_released(x)], 0.048)
    closed.should be_nil
  end
end

describe "Tabs (horizontal top tab strip)" do
  it "lays tabs out horizontally and reports the new selection on click" do
    ctx = Egui::Context.new
    titles = ["Main", "Extra"]
    selected = 0

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      resp = widget_ui(ctx).tabs(titles, selected) { |t| selected = t }
      ctx.end_frame
      resp
    end

    # frame 1: layout — both tab texts painted
    draw.call([] of Egui::Event, 0.016)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    {"Main", "Extra"}.each { |t| texts.should contain(t) }
    selected.should eq(0)

    # tab interaction rects in creation order — same row, side by side
    a_rect, b_rect = ctx.memory.widget_rects.values
    a_rect.min.y.should be_close(b_rect.min.y, 0.01)
    (b_rect.min.x - a_rect.max.x).should be_close(
      ctx.stylesheet.resolve("tabs").f64("tab_spacing", 0.0), 0.01)

    # click the second tab — press, then release lands the click
    draw.call([Egui::Event.pointer_moved(b_rect.center),
      Egui::Event.pointer_pressed(b_rect.center)], 0.032)
    resp = draw.call([Egui::Event.pointer_released(b_rect.center)], 0.048)
    resp.changed?.should be_true
    selected.should eq(1)

    # clicking the already-selected tab reports no change
    draw.call([Egui::Event.pointer_moved(b_rect.center),
      Egui::Event.pointer_pressed(b_rect.center)], 0.064)
    resp = draw.call([Egui::Event.pointer_released(b_rect.center)], 0.080)
    resp.changed?.should be_false
    selected.should eq(1)
  end

  it "underlines the selected tab and draws a wider baseline under the strip" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a", "b"], 1) { |t| }
    ctx.end_frame

    a_rect, b_rect = ctx.memory.widget_rects.values
    lines = ctx.painter.commands.select(Egui::LineCmd)

    # the selection underline sits at the bottom of the selected tab (b),
    # fully INSIDE it (the line's y = max.y - width/2: the centered
    # stroke spans [max.y - w, max.y], CSS border-bottom semantics)
    underline = lines.find { |l|
      l.color == ctx.style.visuals.selection_fill
    }.not_nil!
    underline.width.should be >= 2.0
    underline.p1.y.should be_close(b_rect.max.y - underline.width / 2.0, 0.01)
    underline.p1.x.should be_close(b_rect.min.x, 0.01)
    underline.p2.x.should be_close(b_rect.max.x, 0.01)
    # it spans the selected tab (b), not its neighbor
    (underline.p2.x - underline.p1.x).should be_close(b_rect.width, 0.01)

    # the baseline spans the strip's full width (past the last tab)
    rule = lines.find { |l| l != underline }.not_nil!
    rule.p1.y.should be_close(b_rect.max.y, 0.01)
    rule.p2.x.should be > b_rect.max.x
  end

  it "styles tabs from the stylesheet: flush strip, padded boxes" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a", "b"], 0) { |t| }
    ctx.end_frame

    a_rect, b_rect = ctx.memory.widget_rects.values
    (b_rect.min.x - a_rect.max.x).should be_close(
      ctx.stylesheet.resolve("tabs").f64("tab_spacing", 0.0), 0.01)
    # padding grows the button: width ≥ text + padding.left + padding.right
    pad = ctx.stylesheet.resolve("tabs.tab").box("padding")
    text_w = ctx.fonts.measure("a", ctx.style.font_size).x
    a_rect.width.should be >= text_w + pad.left + pad.right
  end

  it "re-reads the stylesheet after a live rule tweak" do
    ctx = Egui::Context.new
    sheet = ctx.stylesheet

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a"], 0) { |t| }
    ctx.end_frame
    before = ctx.memory.widget_rects.values.first.width

    # CSS-like runtime restyle: more tab padding → wider buttons
    sheet.rule(Egui::Tabs::TAB_CLASS, Egui::StyleVars{
      "padding.left"  => 18.0,
      "padding.right" => 18.0,
    })
    raw_frame(ctx, time: 0.032)
    widget_ui(ctx).tabs(["a"], 0) { |t| }
    ctx.end_frame
    after = ctx.memory.widget_rects.values.first.width
    after.should be > before + 10.0
  end

  it "nests a close button per closable tab: the X eats the click" do
    ctx = Egui::Context.new
    titles = ["A", "B"]
    selected = 0
    closed = nil.as(Int32?)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      widget_ui(ctx).tabs(titles, selected, closable: true,
        on_close: ->(t : Int32) { closed = t }) { |t| selected = t }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # one X (2 line segments) per closable tab, plus baseline + underline
    ctx.painter.commands.select(Egui::LineCmd).size.should eq(6)
    # hit targets: wide rects are tabs, small ones the nested X buttons
    tab_rects = ctx.memory.widget_rects.values.select { |r| r.width > 30.0 }
    close_rects = ctx.memory.widget_rects.values.select { |r| r.width <= 30.0 }
    tab_rects.size.should eq(2)
    close_rects.size.should eq(2)

    # click the second tab's X: reported closed, tab NOT selected
    x = close_rects[1].center
    draw.call([Egui::Event.pointer_moved(x),
      Egui::Event.pointer_pressed(x)], 0.032)
    draw.call([Egui::Event.pointer_released(x)], 0.048)
    closed.should eq(1)
    selected.should eq(0)

    # the tab body (away from the X) still selects normally
    body = Egui::Pos2.new(tab_rects[1].min.x + 15.0, tab_rects[1].center.y)
    draw.call([Egui::Event.pointer_moved(body),
      Egui::Event.pointer_pressed(body)], 0.064)
    draw.call([Egui::Event.pointer_released(body)], 0.080)
    selected.should eq(1)
    closed.should eq(1) # no new close
  end

  it "keeps the active tab on screen when the strip overflows (carousel)" do
    ctx = Egui::Context.new
    titles = (1..12).map { |i| "tab number #{i}" }
    selected = 0

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      resp = widget_ui(ctx).tabs(titles, selected) { |t| selected = t }
      ctx.end_frame
      resp
    end

    # frame 1: first tab selected — the strip (300 px) overflows, the
    # view is pinned to the left, off-screen tabs have no hit rects
    draw.call([] of Egui::Event, 0.016)
    rects = ctx.memory.widget_rects.values
    rects.size.should be < titles.size
    rects.all? { |r| r.max.x <= 300.0 + 0.01 }.should be_true

    # select the LAST tab app-side (File-menu style, not a click)
    selected = titles.size - 1
    draw.call([] of Egui::Event, 0.032)
    rects = ctx.memory.widget_rects.values
    # every hit rect stays inside the 300 px strip…
    rects.all? { |r| r.max.x <= 300.0 + 0.01 }.should be_true
    rects.all? { |r| r.min.x >= -0.01 }.should be_true
    # …and the active (last) tab is fully visible at the right edge
    active = rects.max_by(&.min.x)
    active.max.x.should be_close(300.0, 0.5)
    # its text is painted (not clipped away)
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should contain("tab number 12")

    # back to the first tab — the view scrolls home
    selected = 0
    draw.call([] of Egui::Event, 0.048)
    rects = ctx.memory.widget_rects.values
    rects.min_by(&.min.x).min.x.should be_close(0.0, 0.01)
  end

  it "wraps tabs onto multiple rows instead of scrolling (layout: :multiline)" do
    ctx = Egui::Context.new
    titles = (1..12).map { |i| "tab number #{i}" }
    selected = 0

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      resp = widget_ui(ctx).tabs(titles, selected,
        layout: :multiline) { |t| selected = t }
      ctx.end_frame
      resp
    end

    # frame 1: every tab has a hit rect, all inside the 300 px strip,
    # stacked on several rows (no carousel windowing)
    draw.call([] of Egui::Event, 0.016)
    rects = ctx.memory.widget_rects.values
    rects.size.should eq(titles.size)
    rects.all? { |r| r.max.x <= 300.0 + 0.01 }.should be_true
    ys = rects.map(&.min.y).uniq
    ys.size.should be > 1
    # every tab text painted (nothing clipped away)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    titles.each { |t| texts.should contain(t) }

    # one baseline per row (Win32 property-sheet look), all inside the
    # strip's height
    rules = ctx.painter.commands.select(Egui::LineCmd).select { |l|
      l.width == 1.0
    }
    rules.size.should eq(ys.size)
    strip_bottom = rects.map(&.max.y).max
    rules.all? { |r| r.p1.y <= strip_bottom + 0.01 }.should be_true

    # click the last tab (a later row) — selection reported as usual
    last = rects.last.center
    draw.call([Egui::Event.pointer_moved(last),
      Egui::Event.pointer_pressed(last)], 0.032)
    resp = draw.call([Egui::Event.pointer_released(last)], 0.048)
    resp.changed?.should be_true
    selected.should eq(titles.size - 1)
  end

  it "bevels tabs and merges the selected tab into the page (Win95 keys)" do
    ctx = Egui::Context.new
    light = Egui::Color32.rgb(255, 255, 255)
    dark = Egui::Color32.rgb(128, 128, 128)

    ctx.stylesheet.rule(Egui::Tabs::ROOT_CLASS, Egui::StyleVars{
      "rule_color"     => dark,
      "merge_selected" => 1.0,
    })
    ctx.stylesheet.rule(Egui::Tabs::TAB_CLASS, Egui::StyleVars{
      "bevel_light" => light,
      "bevel_dark"  => dark,
    })
    ctx.stylesheet.rule("#{Egui::Tabs::TAB_CLASS}:selected", Egui::StyleVars{
      "underline_width" => 0.0,
    })

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a", "b", "c"], 1) { |t| }
    ctx.end_frame

    b_rect = ctx.memory.widget_rects.values[1]

    # No selection underline (underline_width = 0 disables it).
    lines = ctx.painter.commands.select(Egui::LineCmd)
    lines.select { |l| l.width >= 2.0 }.should be_empty

    # Raised bevel on every tab: light top + left edge per tab.
    lines.count { |l| l.color == light }.should eq(6)

    # merge_selected: the baseline skips the active tab's span — two
    # dark segments around it instead of one full-width line.
    rules = lines.select { |l| l.color == dark && l.width == 1.0 }
    segs = rules.select { |l| (l.p2.x - l.p1.x).abs > 5.0 }
    segs.size.should eq(2)
    left, right = segs.sort_by(&.p1.x)
    left.p2.x.should be_close(b_rect.min.x, 0.5)
    right.p1.x.should be_close(b_rect.max.x, 0.5)
    left.p1.y.should be_close(b_rect.max.y, 0.5)
    right.p1.y.should be_close(b_rect.max.y, 0.5)
  end

  it "paints the selected tab with its own background fill" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a", "b"], 0) { |t| }
    ctx.end_frame

    a_rect, _b_rect = ctx.memory.widget_rects.values
    fill = ctx.painter.commands.select(Egui::RectCmd).find { |c|
      c.fill == ctx.style.visuals.button_hovered
    }.not_nil!
    fill.rect.min.y.should be_close(a_rect.min.y, 0.01)
  end

  it "survives an empty tab list" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    widget_ui(ctx).tabs([] of String, 0) { |t| }
    ctx.end_frame
    ctx.painter.commands.select(Egui::LineCmd).should be_empty
  end

  it "fill mode: equal 1fr cells, centered text, cell-wide underline" do
    ctx = Egui::Context.new

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a", "b"], 0, fill: true) { |t| }
    ctx.end_frame

    a_rect, b_rect = ctx.memory.widget_rects.values
    # 300px region → cells of 150, tiled edge to edge
    a_rect.width.should be_close(150.0, 0.01)
    b_rect.width.should be_close(150.0, 0.01)
    b_rect.min.x.should be_close(a_rect.max.x, 0.01)

    # the underline spans the WHOLE cell (not the measured text width)
    underline = ctx.painter.commands.select(Egui::LineCmd)
      .find { |l| l.color == ctx.style.visuals.selection_fill }.not_nil!
    underline.p1.x.should be_close(a_rect.min.x, 0.01)
    underline.p2.x.should be_close(a_rect.max.x, 0.01)
    # ...and sits fully INSIDE the cell (border-bottom semantics, not
    # half-clipped by the strip)
    underline.p1.y.should be_close(a_rect.max.y - underline.width / 2.0, 0.01)

    # text centered in its cell: pos = center - half the text width
    text = ctx.painter.commands.select(Egui::TextCmd)
      .find { |c| c.text == "a" }.not_nil!
    size = ctx.stylesheet.resolve("tabs.tab")
      .f64("font_size", ctx.style.font_size)
    half = ctx.fonts.measure("a", size).x / 2.0
    (text.pos.x - (a_rect.center.x - half)).abs.should be < 1.0
  end

  it "the ecss key tabs { tab_fill: 1 } turns the 1fr mode on" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule(Egui::Tabs::ROOT_CLASS, Egui::StyleVars{
      "tab_fill" => 1.0,
    })

    raw_frame(ctx)
    widget_ui(ctx).tabs(["a", "b"], 0) { |t| }
    ctx.end_frame

    a_rect, b_rect = ctx.memory.widget_rects.values
    a_rect.width.should be_close(150.0, 0.01)
    b_rect.width.should be_close(150.0, 0.01)
  end
end

describe "StyleSheet (CSS-like classes)" do
  it "cascades in two layers: class defaults first, states always on top" do
    sheet = Egui::StyleSheet.new
    sheet.rule("sidebar", Egui::StyleVars{"background" => Egui::Color32.rgb(1, 1, 1)})
    # a second rule on the same selector merges per key, CSS-cascade style
    sheet.rule("sidebar", Egui::StyleVars{"font_size" => 14.0})
    sheet.rule("sidebar.tab", Egui::StyleVars{
      "background"   => Egui::Color32.rgb(2, 2, 2),
      "height" => 30.0,
    })
    sheet.rule("sidebar:hover", Egui::StyleVars{
      "background"   => Egui::Color32.rgb(9, 9, 9),
      "height" => 5.0,
    })
    sheet.rule("sidebar.tab:hover", Egui::StyleVars{"background" => Egui::Color32.rgb(3, 3, 3)})

    # class layer (defaults): more specific class wins per key
    base = sheet.resolve("sidebar.tab")
    base["font_size"].should eq(14.0)                    # inherited from ancestor
    base["background"].should eq(Egui::Color32.rgb(2, 2, 2))   # own class wins
    base["height"].should eq(30.0)

    hover = sheet.resolve("sidebar.tab", "hover")
    # states always override classes — even the ancestor state beats
    # the leaf class default ("height" only set by sidebar:hover)
    hover["height"].should eq(5.0)
    # among states the leaf wins ("background")
    hover["background"].should eq(Egui::Color32.rgb(3, 3, 3))
    # the class-only resolve stays unaffected by overlays
    sheet.resolve("sidebar.tab")["background"].should eq(Egui::Color32.rgb(2, 2, 2))
  end

  it "caches merged bags between frames; rule() drops the cache" do
    sheet = Egui::StyleSheet.new
    sheet.rule("x", Egui::StyleVars{"height" => 10.0})

    a = sheet.resolve("x")
    sheet.resolve("x").same?(a).should be_true

    sheet.rule("x", Egui::StyleVars{"height" => 20.0})
    sheet.resolve("x").same?(a).should be_false
    sheet.resolve("x")["height"].should eq(20.0)
  end

  it "coerces Int32 keys to Float64; boxes read per-side with shorthand fallback" do
    vars = Egui::StyleVars.new
    vars["height"] = 24
    vars.f64("height", 0.0).should eq(24.0)
    vars.f64("missing", 7.0).should eq(7.0)
    vars.f64?("background").should be_nil # wrong type = unset, not a crash

    # per-side keys; missing sides fall back to the scalar shorthand,
    # then to 0 (CSS: `padding: 10px` sets all sides)
    box = Egui::StyleVars{"padding" => 10.0, "padding.left" => 24}
    pad = box.box("padding")
    pad.top.should eq(10.0)
    pad.right.should eq(10.0)
    pad.bottom.should eq(10.0)
    pad.left.should eq(24.0) # Int32 key coerced
    pad.vertical.should eq(20.0)
    pad.horizontal.should eq(34.0)
    Egui::StyleVars.new.box("padding").top.should eq(0.0)
  end

  it "clamps negative padding to zero (styles never pull text outside a widget)" do
    # Style keys — scalar shorthand and per-side, both read back at 0.
    box = Egui::StyleVars{"padding" => -5.0, "padding.left" => -3}
    pad = box.box("padding")
    pad.top.should eq(0.0)
    pad.left.should eq(0.0)
    box.box?("padding").not_nil!.right.should eq(0.0)

    # Theme Vec2 paddings clamp in their setters too.
    spacing = Egui::Spacing.new
    spacing.button_padding = Egui::Vec2.new(-8.0, 4.0)
    spacing.window_padding = Egui::Vec2.new(10.0, -2.0)
    spacing.button_padding.x.should eq(0.0)
    spacing.button_padding.y.should eq(4.0)
    spacing.window_padding.x.should eq(10.0)
    spacing.window_padding.y.should eq(0.0)
  end

  it "introspects: classes, selectors and dump list every key" do
    theme = Egui::Theme.dark
    sheet = theme.sheet

    # The bare "sidebar"/"tabs" roots carry NO default rule (commit
    # 52a80ff: their only key restated the readers' fallback, and a
    # shipped bare rule trips the style-applicability warning for an
    # app widget reusing the class name) — the compound classes are
    # the theme's sidebar defaults.
    sheet.classes.should contain("sidebar.section")
    sheet.classes.should contain("sidebar.tab")
    sheet.selectors.should contain("sidebar.tab")
    sheet.selectors.should contain("sidebar.tab:hover")
    sheet.selectors.should contain("sidebar.tab:selected")

    io = IO::Memory.new
    sheet.dump(io)
    tree = io.to_s
    # dump carries the canonical CSS spellings (the ecss v2 key table).
    # No bare "sidebar" and no "tab_spacing": the roots carry no rule on
    # purpose (see default_theme.cr — 52a80ff), the compounds are the
    # sidebar defaults.
    {"section", "tab", ":hover", ":selected", "padding-top",
     "padding-left", "padding-bottom", "padding-right",
     "margin-top", "font_size"}.each do |key|
      tree.should contain(key)
    end
    # values render CSS-ish: colors as #rrggbbaa hex
    hex = sprintf("#%02x%02x%02x%02x", 0, 122, 204, 255)
    tree.should contain(hex)
    sheet.to_s.should eq(tree) # to_s goes through dump
  end

  it "theme presets ship sidebar defaults that follow the palette" do
    dark = Egui::Theme.dark
    light = Egui::Theme.light

    dark.sheet.resolve("sidebar.tab", "selected")["background"]
      .should eq(dark.style.visuals.selection_fill)
    dark.sheet.resolve("sidebar.tab", "hover")["background"]
      .should eq(dark.style.visuals.button_weak)
    # each preset owns its sheet — light hover follows light visuals
    light.sheet.resolve("sidebar.tab", "hover")["background"]
      .should eq(light.style.visuals.button_weak)
    light.sheet.should_not be(dark.sheet)
  end
end

describe "DefaultTheme (default_theme.cr — all defaults in one place)" do
  it "assembles the presets; Theme.dark/light delegate to it" do
    Egui::DefaultTheme.dark.name.should eq("dark")
    Egui::DefaultTheme.light.name.should eq("light")
    Egui::DefaultTheme.dark.style.visuals.selection_fill
      .should eq(Egui::Theme.dark.style.visuals.selection_fill)

    # custom preset derived from the defaults
    custom = Egui::DefaultTheme.build("ocean", dark: true)
    custom.style.visuals.dark.should be_true
    custom.sheet.selectors.should contain("button")
    # hover/active fills are DERIVED from the resting background
    # (Visuals#state_fill), not pinned by state rules — the sheet
    # ships no button:hover/:active background on purpose.
    custom.sheet.selectors.should_not contain("button:hover")
    custom.sheet.selectors.should_not contain("button:active")
  end

  it "ships class rules for every styled element" do
    sheet = Egui::Theme.dark.sheet
    # the bare "sidebar" root carries no rule on purpose (see
    # default_theme.cr) — the compounds are the sidebar defaults
    {"sidebar.section", "sidebar.tab", "sidebar.tab:selected",
     "button"}.each do |sel|
      sheet.selectors.should contain(sel)
    end
    sheet.resolve("button")["background"]
      .should eq(Egui::Theme.dark.style.visuals.button_weak)
  end

  it "hover/active derive from the resting background; an explicit state rule wins" do
    ctx = Egui::Context.new

    # a class-rule (ecss/mockup-port style) background — no state rules
    indigo = Egui::Color32.rgb(0x4f, 0x46, 0xe5)
    ctx.stylesheet.rule("button", Egui::StyleVars{"background" => indigo})

    center = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      center = widget_ui(ctx).button("OK").rect.center
      ctx.end_frame
      ctx.painter.commands.select(Egui::RectCmd)
    end

    # rest: the ported background verbatim
    draw.call([] of Egui::Event, 0.016)
      .find(&.fill.==(indigo)).should_not be_nil

    # hover: the derived shift of the SAME hue, not the theme gray
    hover_fill = ctx.style.visuals.state_fill(indigo, false)
    draw.call([Egui::Event.pointer_moved(center.not_nil!)], 0.032)
      .find(&.fill.==(hover_fill)).should_not be_nil
    draw.call([Egui::Event.pointer_moved(center.not_nil!)], 0.032)
      .find(&.fill.==(ctx.style.visuals.button_hovered)).should be_nil

    # an explicit :hover rule beats the derivation
    orange = Egui::Color32.rgb(255, 140, 0)
    ctx.stylesheet.rule("button:hover", Egui::StyleVars{"background" => orange})
    draw.call([Egui::Event.pointer_moved(center.not_nil!)], 0.048)
      .find(&.fill.==(orange)).should_not be_nil
  end

  it "buttons restyle live through their class (padding box, hover fill)" do
    ctx = Egui::Context.new

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      rect = widget_ui(ctx).button("OK").rect
      ctx.end_frame
      rect
    end

    before = draw.call([] of Egui::Event, 0.016)

    # thicker padding → taller button, same class, next frame
    ctx.stylesheet.rule("button", Egui::StyleVars{
      "padding.top"    => 14.0,
      "padding.bottom" => 14.0,
    })
    after = draw.call([] of Egui::Event, 0.032)
    # 4→14 top and bottom: exactly +20
    after.height.should be_close(before.height + 20.0, 0.01)

    # class state rule paints the hover fill
    orange = Egui::Color32.rgb(255, 140, 0)
    ctx.stylesheet.rule("button:hover", Egui::StyleVars{"background" => orange})
    draw.call([Egui::Event.pointer_moved(after.center)], 0.048)
    ctx.painter.commands.select(Egui::RectCmd)
      .find(&.fill.==(orange)).should_not be_nil

    # per-widget #style still beats the class (inline > stylesheet)
    red = Egui::Color32.rgb(170, 40, 40)
    draw2 = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      widget_ui(ctx).add(Egui::Button.new("OK").style { |s| s.background = red })
      ctx.end_frame
    end
    # park the pointer away so the button is in its base state
    draw2.call([Egui::Event.pointer_moved(Egui::Pos2.new(700.0, 500.0))], 0.064)
    ctx.painter.commands.select(Egui::RectCmd)
      .find(&.fill.==(red)).should_not be_nil
  end
end

describe "classic skin keys (bevels, title bar)" do
  it "paints beveled buttons with class rounding, sunken when active" do
    ctx = Egui::Context.new
    light = Egui::Color32.rgb(255, 255, 255)
    dark = Egui::Color32.rgb(128, 128, 128)

    ctx.stylesheet.rule("button", Egui::StyleVars{
      "rounding"    => 0.0,
      "bevel_light" => light,
      "bevel_dark"  => dark,
    })
    ctx.stylesheet.rule("button:active", Egui::StyleVars{
      "bevel_light" => dark,
      "bevel_dark"  => light,
    })

    # rest: a plain frame paints the raised bevel (2 light + 2 dark
    # edges) and a square fill (rounding 0, no stroke).
    raw_frame(ctx)
    rect = nil
    ctx.window("demo") do |ui|
      rect = ui.button("OK").rect
    end
    ctx.end_frame

    lines = ctx.painter.commands.select(Egui::LineCmd)
    lines.count { |l| l.color == light }.should eq(2)
    lines.count { |l| l.color == dark }.should eq(2)
    r = ctx.painter.commands.select(Egui::RectCmd).find { |c|
      c.rect.height < 30.0 && c.stroke_color.nil? && c.fill2.nil?
    }.not_nil!
    r.rounding.should be_close(0.0, 0.01)

    # press: pointer down → the bevel swaps to sunken (dark top edge)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(rect.not_nil!.center),
      Egui::Event.pointer_pressed(rect.not_nil!.center)], time: 0.032)
    ctx.window("demo") do |ui|
      ui.button("OK")
    end
    ctx.end_frame
    lines = ctx.painter.commands.select(Egui::LineCmd)
    top_edge = lines.find { |l| l.color == dark &&
      (l.p1.y - rect.not_nil!.min.y).abs < 0.5 }.not_nil!
    top_edge.p1.x.should be_close(rect.not_nil!.min.x, 0.5)
  end

  it "paints a themed title bar fill" do
    ctx = Egui::Context.new
    navy = Egui::Color32.rgb(0, 0, 128)
    ctx.style.visuals.title_bar_fill = navy

    raw_frame(ctx)
    ctx.window("demo") do |ui|
      ui.label("body")
    end
    ctx.end_frame

    bar = ctx.painter.commands.select(Egui::RectCmd).find { |c|
      c.fill == navy
    }.not_nil!
    # the bar spans the window's width INSET INSIDE the frame's stroke
    # ring (the stroke draws inward from the window edge) so the
    # caption never covers the top border — min.y is the window top
    # plus the 1pt stroke, not the edge itself.
    bar.rect.min.y.should be_close(25.0, 0.5)
    bar.rect.height.should be > 15.0
  end
end

describe "new widgets (selectable, toggle, segmented)" do
  it "SelectableLabel paints the selection fill and reports toggles" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    fill = nil
    ctx.window("demo") do |ui|
      ui.selectable_label(true, "chosen")
    end
    ctx.end_frame
    selection = ctx.style.visuals.selection_fill
    ctx.painter.commands.select(Egui::RectCmd)
      .find(&.fill.==(selection)).should_not be_nil
  end

  it "SelectableLabel click flips through the block helper" do
    ctx = Egui::Context.new
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.selectable_label(false, "row").rect.center }
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.selectable_label(false, "row") }
    ctx.end_frame
    new_value = nil
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    ctx.window("demo") do |ui|
      ui.selectable(false, "row") { |v| new_value = v }
    end
    ctx.end_frame
    new_value.should be_true
  end

  it "ToggleButton reports a toggle on click" do
    ctx = Egui::Context.new
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.add(Egui::ToggleButton.new(false, "sw")).rect.center }
    ctx.end_frame

    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.add(Egui::ToggleButton.new(false, "sw")) }
    ctx.end_frame
    changed = false
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    ctx.window("demo") do |ui|
      changed = ui.add(Egui::ToggleButton.new(false, "sw")).changed?
    end
    ctx.end_frame
    changed.should be_true
  end

  it "ToggleButton syncs its tumbler with the text height; tumbler_size unties it" do
    ctx = Egui::Context.new
    text = "Toggle me"
    draw = ->(time : Float64) do
      raw_frame(ctx, time: time)
      rect = widget_ui(ctx).add(Egui::ToggleButton.new(false, text)).rect
      ctx.end_frame
      rect
    end

    text_size = ctx.fonts.measure(text, ctx.style.font_size)
    floor = ctx.style.spacing.interact_size.y * 0.7

    # Default (sync_with_text): the tumbler IS the text height.
    synced = draw.call(0.016)
    synced.height.should be_close({text_size.y, floor}.max, 0.01)

    # Untied: tumbler_size drives the geometry (track = size x 2*size).
    ctx.stylesheet.rule("toggle_button", Egui::StyleVars{
      "sync_with_text" => false,
      "tumbler_size"   => 34.0,
    })
    unsynced = draw.call(0.032)
    unsynced.height.should be_close({34.0, floor}.max, 0.01)
    unsynced.width.should be_close(
      68.0 + ctx.style.spacing.icon_spacing + text_size.x, 0.01)
  end

  it "SegmentedControl publishes the clicked index" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ctx.window("demo") do |ui|
      ui.add(Egui::SegmentedControl.new(0, ["A", "B", "C"]))
    end
    ctx.end_frame

    # click on the "B" label (its text sits inside cell 1)
    b_text = ctx.painter.commands.select(Egui::TextCmd)
      .find(&.text.==("B")).not_nil!
    target = b_text.pos + Egui::Vec2.new(2.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(target),
      Egui::Event.pointer_pressed(target)], time: 0.032)
    ctx.window("demo") { |ui| ui.add(Egui::SegmentedControl.new(0, ["A", "B", "C"])) }
    ctx.end_frame
    picked = nil
    raw_frame(ctx, events: [Egui::Event.pointer_released(target)], time: 0.048)
    ctx.window("demo") do |ui|
      ui.segmented(0, ["A", "B", "C"]) { |i| picked = i }
    end
    ctx.end_frame
    picked.should eq(1)
  end
end

describe "Grid" do
  it "aligns columns across rows from the second frame on" do
    ctx = Egui::Context.new
    cols = [] of Tuple(Array(Float64), Array(Float64))

    2.times do |i|
      raw_frame(ctx, time: 0.016 * (i + 1))
      ctx.window("demo") do |ui|
        grid = Egui::Grid.new("g")
        grid.show(ui) do |g|
          g.label("left"); g.label("right"); g.end_row
          g.label("a much wider left cell"); g.label("r"); g.end_row
        end
        # dig the label rects out of this frame's commands
      end
      ctx.end_frame
      texts = ctx.painter.commands.select(Egui::TextCmd)
      left = texts.select { |t| {"left", "a much wider left cell"}.includes?(t.text) }
        .map(&.pos.x)
      right = texts.select { |t| {"right", "r"}.includes?(t.text) }.map(&.pos.x)
      cols << {left, right}
    end

    # frame 1: unaligned (widths not yet measured); frame 2: aligned
    cols[1][0].size.should eq(2)
    (cols[1][0][1] - cols[1][0][0]).abs.should be < 0.01
    (cols[1][1][1] - cols[1][1][0]).abs.should be < 0.01
    # and the right column starts after the widest left cell
    cols[1][1][0].should be > cols[1][0][0]
  end
end

describe "Response#context_menu" do
  it "opens a menu on secondary press and closes on a click elsewhere" do
    ctx = Egui::Context.new
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.label("right-click me").rect.center }
    ctx.end_frame

    open_menu = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.window("demo") do |ui|
        resp = ui.label("right-click me")
        resp.context_menu { |menu| menu.menu_item("Say hi") { } }
        open_menu = ctx.popup_open?("context_menu_#{resp.id.value}")
      end
      ctx.end_frame
      ctx.painter.commands.select(Egui::TextCmd)
        .any?(&.text.==("Say hi"))
    end

    # secondary press opens the menu; the item renders this same frame
    draw.call([Egui::Event.pointer_pressed(center.not_nil!, button: :secondary)], 0.032)
      .should be_true
    open_menu.should be_true

    # a primary click on another widget dismisses it (the button lives
    # in a bottom panel, far from the popup covering the label)
    ok_center = nil
    raw_frame(ctx, time: 0.04)
    ctx.window("demo") do |ui|
      ui.label("right-click me").context_menu do |menu|
        menu.menu_item("Say hi") { }
      end
    end
    ctx.bottom_panel("btn") { |ui| ok_center = ui.button("Elsewhere").rect.center }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(ok_center.not_nil!),
      Egui::Event.pointer_pressed(ok_center.not_nil!)], time: 0.056)
    ctx.window("demo") do |ui|
      ui.label("right-click me").context_menu do |menu|
        menu.menu_item("Say hi") { }
      end
    end
    ctx.bottom_panel("btn") { |ui| ui.button("Elsewhere") }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(ok_center.not_nil!)], time: 0.072)
    menu_key = nil
    ctx.window("demo") do |ui|
      resp = ui.label("right-click me")
      resp.context_menu { |menu| menu.menu_item("Say hi") { } }
      menu_key = "context_menu_#{resp.id.value}"
    end
    ctx.end_frame
    # popups close in Memory#end_frame — after rendering
    ctx.popup_open?(menu_key.not_nil!).should be_false
  end
end

describe "TreeView" do
  it "shows default-open children and toggles on click" do
    ctx = Egui::Context.new
    node_center = nil
    child_seen = false

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.window("demo") do |ui|
        ui.tree_view("t") do |tree|
          tree.node("branch", default_open: true) do |sub|
            sub.leaf("leaf-row") { }
          end
        end
        # rect of the branch row: first interact this frame (the header)
        texts = ctx.painter.commands.select(Egui::TextCmd)
        child_seen = texts.any?(&.text.==("leaf-row"))
        node_center = texts.find(&.text.==("branch")).try(&.pos) || node_center
      end
      ctx.end_frame
      child_seen
    end

    draw.call([] of Egui::Event, 0.016).should be_true

    # click the branch row: press+release cycles open→closed
    raw_frame(ctx, events: [Egui::Event.pointer_moved(node_center.not_nil! + Egui::Vec2.new(10.0, 0.0)),
      Egui::Event.pointer_pressed(node_center.not_nil! + Egui::Vec2.new(10.0, 0.0))], time: 0.032)
    ctx.window("demo") do |ui|
      ui.tree_view("t") do |tree|
        tree.node("branch", default_open: true) do |sub|
          sub.leaf("leaf-row") { }
        end
      end
    end
    ctx.end_frame
    draw.call([Egui::Event.pointer_released(node_center.not_nil! + Egui::Vec2.new(10.0, 0.0))], 0.048)
      .should be_false
  end
end

describe "Table" do
  it "renders headers and body rows with no row fills" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ctx.window("demo") do |ui|
      ui.table("t", ["File", "Size"]) do |rows|
        rows.label("a.txt"); rows.label("1 KB"); rows.end_row
        rows.label("b.txt"); rows.label("2 KB"); rows.end_row
      end
    end
    ctx.end_frame

    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    {"File", "Size", "a.txt", "b.txt"}.each { |t| texts.should contain(t) }
    # no row stripes: the only filled rects are window-level
    # backgrounds (body + title band)
    rects = ctx.painter.commands.select(Egui::RectCmd).select(&.fill)
    rects.all? { |c| [ctx.style.visuals.window_fill,
                      ctx.style.visuals.title_bar_fill].includes?(c.fill) }
      .should be_true
  end

  it "fits the available width — an auto-fit window stops growing" do
    ctx = Egui::Context.new
    widths = [] of Float64

    4.times do |i|
      raw_frame(ctx, time: 0.016 * (i + 1))
      ctx.window("demo", width: 400.0) do |ui|
        ui.table("t", ["File", "Size", "Modified"], [0.5, 0.2, 0.3]) do |rows|
          rows.label("a.txt"); rows.label("1 KB"); rows.label("today"); rows.end_row
          rows.label("b.txt"); rows.label("2 KB"); rows.label("yesterday"); rows.end_row
        end
      end
      ctx.end_frame
      bg = ctx.painter.commands.select(Egui::RectCmd)
        .find { |c| c.fill == ctx.style.visuals.window_fill }.not_nil!
      widths << bg.rect.width
    end

    # fractions + inter-column spacing must stay inside the requested
    # width instead of pushing the window wider every frame
    widths[2].should eq(400.0)
    widths[3].should eq(400.0)
  end
end

describe "Ui helpers (phase 7)" do
  it "enabled(false) blocks clicks inside; re-enabling keeps the widget alive" do
    ctx = Egui::Context.new
    enabled = false
    center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.window("demo") do |ui|
        ui.enabled(enabled) do |block|
          center = block.button("Dead").rect.center
        end
      end
      ctx.end_frame
    end

    # layout frame: learn where the button is
    draw.call([] of Egui::Event, 0.016)

    # press + release while disabled: no click
    draw.call([Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], 0.032)
    clicked = true
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    ctx.window("demo") do |ui|
      ui.enabled(enabled) { |block| clicked = block.button("Dead").clicked? }
    end
    ctx.end_frame
    clicked.should be_false

    # same structure, now enabled: press+release clicks (the widget id
    # survived the disabled frames, so the click classification works)
    enabled = true
    draw.call([Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], 0.064)
    draw.call([] of Egui::Event, 0.08)
    fired = false
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.096)
    ctx.window("demo") do |ui|
      ui.enabled(enabled) { |block| fired = block.button("Dead").clicked? }
    end
    ctx.end_frame
    fired.should be_true
  end

  it "add_sized advances the cursor by the exact cell size" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    first = second = nil
    ctx.window("demo") do |ui|
      first = ui.add_sized(Egui::Vec2.new(150.0, 40.0), Egui::Label.new("x")).rect
      second = ui.label("after").rect
    end
    ctx.end_frame
    gap = second.not_nil!.top - (first.not_nil!.top + 40.0)
    gap.should be_close(ctx.style.spacing.item_spacing.y, 0.1)
  end

  it "a widget in an add_sized cell FILLS the cell (upstream contract)" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    cell = Egui::Rect.from_min_size(Egui::Pos2.new(0.0, 0.0),
      Egui::Vec2.new(220.0, 220.0))
    btn = nil
    ctx.window("demo") do |ui|
      btn = ui.add_sized(Egui::Vec2.new(220.0, 220.0),
        Egui::Button.new("OK")).rect
    end
    ctx.end_frame
    btn = btn.not_nil!
    # not the natural content size — the exact cell (block, not inline)
    btn.width.should be_close(220.0, 0.5)
    btn.height.should be_close(220.0, 0.5)
    # the fill rect is painted too (background over the whole cell)
    fill = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.rect.width > 200.0 && c.rect.height > 200.0 }
    fill.should_not be_nil
  end

  it "columns splits the width into equal columns" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    xs = [] of Float64
    ctx.window("demo") do |ui|
      ui.columns(3) do |cols|
        cols.each { |c| xs << c.cursor.x }
      end
    end
    ctx.end_frame
    xs.size.should eq(3)
    # equal gaps between the column cursors
    d1 = xs[1] - xs[0]
    d2 = xs[2] - xs[1]
    (d1 - d2).abs.should be < 0.01
  end
end

describe "CalendarPicker" do
  it "opens a calendar popup and a day click hands back the date" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.calendar_picker("d", value) { }.rect.center }
    ctx.end_frame

    # open the popup
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    picked = nil
    raw_frame(ctx, events: [Egui::Event.pointer_released(center.not_nil!)], time: 0.048)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame

    ctx.popup_open?("calendar_picker/d").should be_true
    # "September 2026" header + weekday row rendered
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("September 2026")

    # click day "20": press + release over its cell
    day = ctx.painter.commands.select(Egui::TextCmd).find { |t| t.text == "20" }
    day.should_not be_nil
    target = day.not_nil!.pos + Egui::Vec2.new(1.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(target),
      Egui::Event.pointer_pressed(target)], time: 0.064)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(target)], time: 0.08)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { |t| picked = t } }
    ctx.end_frame
    picked.not_nil!.day.should eq(20)
    ctx.popup_open?("calendar_picker/d").should be_false
  end

  it "flips the calendar popup above the button near the screen bottom" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil

    # a picker whose button sits close to the screen's bottom edge
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.new(0.0, 540.0),
          Egui::Vec2.new(300.0, 36.0)))
      center = ui.calendar_picker("d", value) { }.rect.center
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    button = ctx.memory.widget_rects.values.first

    # click the button to open the calendar — it opens (below) and
    # measures its height in the very release frame
    draw.call([Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], 0.032)
    draw.call([Egui::Event.pointer_released(center.not_nil!)], 0.048)
    pop_id = Egui::Id.from("popup/calendar_picker/d")
    below = ctx.memory.popup_rects[pop_id].not_nil!
    below.top.should be_close(button.bottom, 0.01)
    # popup_rects is the window-clamped (visible) rect; the natural
    # measured height that drives next frame's flip lives in layer_sizes.
    natural = ctx.memory.layer_sizes[pop_id].not_nil!
    natural.y.should be > CORE_SCREEN.bottom - button.bottom

    # next frame the calendar flips above the button, fully on screen
    draw.call([] of Egui::Event, 0.064)
    above = ctx.memory.popup_rects[pop_id].not_nil!
    above.bottom.should be_close(button.top, 0.01)
    above.top.should be >= 0.0
  end

  it "advances the shown month on a header arrow click" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.calendar_picker("d", value) { }.rect.center }
    ctx.end_frame

    # open the popup
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    ctx.popup_open?("calendar_picker/d").should be_true

    # click the "›" arrow: press + release over its header cell
    arrow = ctx.painter.commands.select(Egui::TextCmd).find { |t| t.text == "›" }
    arrow.should_not be_nil
    target = arrow.not_nil!.pos + Egui::Vec2.new(1.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(target),
      Egui::Event.pointer_pressed(target)], time: 0.048)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(target)], time: 0.064)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame

    # the shift is latched in Memory#data — the frame after the click
    # renders the new month (and the click must not close the popup)
    raw_frame(ctx, time: 0.08)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    ctx.popup_open?("calendar_picker/d").should be_true
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("October 2026")
  end

  it "keeps the same popup size for every month" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.calendar_picker("d", value) { }.rect.center }
    ctx.end_frame

    # open the popup
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    ctx.popup_open?("calendar_picker/d").should be_true
    pop_id = Egui::Id.from("popup/calendar_picker/d")
    heights = [ctx.memory.popup_rects[pop_id].not_nil!.height]

    # click "›" five times: Sep → … → Feb 2027 — a 28-day month starting
    # on Monday that fits in 4 week rows; the popup must not shrink
    5.times do |i|
      arrow = ctx.painter.commands.select(Egui::TextCmd)
        .find { |t| t.text == "›" }.not_nil!
      target = arrow.pos + Egui::Vec2.new(1.0, 0.0)
      t0 = 0.048 + 0.048 * i
      raw_frame(ctx, events: [Egui::Event.pointer_moved(target),
        Egui::Event.pointer_pressed(target)], time: t0)
      ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
      ctx.end_frame
      raw_frame(ctx, events: [Egui::Event.pointer_released(target)],
        time: t0 + 0.016)
      ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
      ctx.end_frame
      # the frame after the click renders the shifted month
      raw_frame(ctx, time: t0 + 0.032)
      ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
      ctx.end_frame
      heights << ctx.memory.popup_rects[pop_id].not_nil!.height
    end

    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("February 2027")
    heights.each { |h| h.should be_close(heights.first, 0.01) }
  end

  it "closes the calendar on a click on empty space outside it" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.calendar_picker("d", value) { }.rect.center }
    ctx.end_frame

    # open the popup
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    ctx.popup_open?("calendar_picker/d").should be_true

    # click far away from the window — nothing interactive there
    empty = Egui::Pos2.new(600.0, 500.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(empty),
      Egui::Event.pointer_pressed(empty)], time: 0.048)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(empty)], time: 0.064)
    ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
    ctx.end_frame

    ctx.popup_open?("calendar_picker/d").should be_false
  end

  it "toggles the calendar closed on a second button click" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.calendar_picker("d", value) { }.rect.center }
    ctx.end_frame

    # open, then click the button again — must close, not stay open
    2.times do |i|
      raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
        Egui::Event.pointer_pressed(center.not_nil!),
        Egui::Event.pointer_released(center.not_nil!)],
        time: 0.032 + 0.016 * i)
      ctx.window("demo") { |ui| ui.calendar_picker("d", value) { } }
      ctx.end_frame
    end
    # after two full clicks: first opened, second toggled closed
    ctx.popup_open?("calendar_picker/d").should be_false
  end
end

describe "DatePicker (Win11 wheels)" do
  it "shows the format's segments and opens a wheel flyout, day.month.year by default" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.date_picker("d", value) { |t| value = t }.rect.center }
    ctx.end_frame
    # the closed field spells the segments: 15.09.2026
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("15")
    texts.should contain("09")
    texts.should contain("2026")

    # open the flyout
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    ctx.popup_open?("date_picker/d").should be_true

    # wheels: months spelled out, the selection centered; column order
    # follows the format — the flyout opens BELOW the button, so its
    # copies are the bottom-most of each duplicated label
    cmds = ctx.painter.commands.select(Egui::TextCmd)
    month = cmds.select { |t| t.text == "September" }.max_by(&.pos.y).pos.x
    day = cmds.select { |t| t.text == "15" }.max_by(&.pos.y).pos.x
    year = cmds.select { |t| t.text == "2026" }.max_by(&.pos.y).pos.x
    day.should be < month
    month.should be < year
  end

  it "orders the wheels by the format (%m/%d/%Y puts month first)" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.date_picker("d", value, format: "%m/%d/%Y") { |t| value = t }.rect.center }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.date_picker("d", value, format: "%m/%d/%Y") { |t| value = t } }
    ctx.end_frame
    ctx.popup_open?("date_picker/d").should be_true

    cmds = ctx.painter.commands.select(Egui::TextCmd)
    month = cmds.select { |t| t.text == "September" }.max_by(&.pos.y).pos.x
    day = cmds.select { |t| t.text == "15" }.max_by(&.pos.y).pos.x
    year = cmds.select { |t| t.text == "2026" }.max_by(&.pos.y).pos.x
    month.should be < day
    day.should be < year
  end

  it "edits the draft on the wheel; ✕ cancels, ✓ commits with the day clamped" do
    ctx = Egui::Context.new
    value = Time.local(2026, 1, 31)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.date_picker("d", value) { |t| value = t }.rect.center }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame

    # the footer's button centers (bottom bar, two half-width cells)
    pop = ctx.memory.popup_rects[Egui::Id.from("popup/date_picker/d")].not_nil!
    pad_y = Egui::WheelFieldPicker::FLYOUT_PAD
    foot_h = Egui::WheelFieldPicker::FOOTER_H_FACTOR *
             ctx.style.spacing.interact_size.y
    foot_y = pop.bottom - pad_y - foot_h / 2.0
    accept = Egui::Pos2.new(pop.left + pop.width * 0.25, foot_y)
    cancel = Egui::Pos2.new(pop.left + pop.width * 0.75, foot_y)

    # park the pointer over the month column's center row ("January")
    # and wheel down: the DRAFT moves to February — the committed
    # value must not fire while editing
    jan = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "January" }.not_nil!.pos + Egui::Vec2.new(4.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(jan)], time: 0.048)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.scroll(Egui::Vec2.new(0.0, 60.0))],
      time: 0.064)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    value.month.should eq(1) # draft only — nothing committed
    ctx.popup_open?("date_picker/d").should be_true

    # ✕ dismisses: closed, the committed value untouched
    raw_frame(ctx, events: [Egui::Event.pointer_moved(cancel),
      Egui::Event.pointer_pressed(cancel)], time: 0.08)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(cancel)], time: 0.096)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    ctx.popup_open?("date_picker/d").should be_false
    value.should eq(Time.local(2026, 1, 31))

    # reopen (draft reseeds from the committed value), wheel the month
    # again and ✓: January 31 → February, day clamped to 28
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.112)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    jan = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "January" }.not_nil!.pos + Egui::Vec2.new(4.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(jan)], time: 0.128)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.scroll(Egui::Vec2.new(0.0, 60.0))],
      time: 0.144)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(accept),
      Egui::Event.pointer_pressed(accept)], time: 0.16)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(accept)], time: 0.176)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    value.month.should eq(2)
    value.day.should eq(28)
    ctx.popup_open?("date_picker/d").should be_false
  end

  it "picks into the draft on click; ✕ leaves the committed value alone" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.date_picker("d", value) { |t| value = t }.rect.center }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame

    # click day "18" (three rows below the centered 15): the draft
    # recenters on 18 (same center-row y the 15 had), the flyout stays
    # open and the committed value is untouched
    cmds = ctx.painter.commands.select(Egui::TextCmd)
    was_y = cmds.select { |t| t.text == "15" }.max_by(&.pos.y).pos.y
    target = cmds.find { |t| t.text == "18" }.not_nil!.pos + Egui::Vec2.new(1.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(target),
      Egui::Event.pointer_pressed(target)], time: 0.048)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(target)], time: 0.064)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    # one settle frame: the draft's recentering shows up next paint
    raw_frame(ctx, time: 0.072)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    value.day.should eq(15) # draft only
    ctx.popup_open?("date_picker/d").should be_true
    cmds = ctx.painter.commands.select(Egui::TextCmd)
    cmds.select { |t| t.text == "18" }.max_by(&.pos.y).pos.y
      .should be_close(was_y, 0.01)

    # ✕ dismisses the draft
    pop = ctx.memory.popup_rects[Egui::Id.from("popup/date_picker/d")].not_nil!
    pad_y = Egui::WheelFieldPicker::FLYOUT_PAD
    cancel = Egui::Pos2.new(pop.left + pop.width * 0.75,
      pop.bottom - pad_y - Egui::WheelFieldPicker::FOOTER_H_FACTOR *
        ctx.style.spacing.interact_size.y / 2.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(cancel),
      Egui::Event.pointer_pressed(cancel)], time: 0.08)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(cancel)], time: 0.096)
    ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
    ctx.end_frame
    ctx.popup_open?("date_picker/d").should be_false
    value.should eq(Time.local(2026, 9, 15))
  end

  it "toggles the flyout closed on a second button click" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.date_picker("d", value) { |t| value = t }.rect.center }
    ctx.end_frame
    2.times do |i|
      raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
        Egui::Event.pointer_pressed(center.not_nil!),
        Egui::Event.pointer_released(center.not_nil!)],
        time: 0.032 + 0.016 * i)
      ctx.window("demo") { |ui| ui.date_picker("d", value) { |t| value = t } }
      ctx.end_frame
    end
    ctx.popup_open?("date_picker/d").should be_false
  end
end

describe "TimePicker" do
  it "picks a minute into the draft and ✓ commits it" do
    ctx = Egui::Context.new
    value = Time.local(2026, 9, 15, 12, 30, 45)
    center = nil
    raw_frame(ctx)
    ctx.window("demo") { |ui| center = ui.time_picker("t", value) { |t| value = t }.rect.center }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!),
      Egui::Event.pointer_released(center.not_nil!)], time: 0.032)
    ctx.window("demo") { |ui| ui.time_picker("t", value) { |t| value = t } }
    ctx.end_frame
    ctx.popup_open?("time_picker/t").should be_true

    # H/M/S caps label the three columns (top row, faded)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("H")
    texts.should contain("M")
    texts.should contain("S")

    # click minute "31" (one below the centered 30) — draft only
    target = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "31" }.not_nil!.pos + Egui::Vec2.new(1.0, 0.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(target),
      Egui::Event.pointer_pressed(target)], time: 0.048)
    ctx.window("demo") { |ui| ui.time_picker("t", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(target)], time: 0.064)
    ctx.window("demo") { |ui| ui.time_picker("t", value) { |t| value = t } }
    ctx.end_frame
    value.minute.should eq(30) # nothing committed yet
    ctx.popup_open?("time_picker/t").should be_true

    # ✓ commits the draft: minute 31, hour/second preserved
    pop = ctx.memory.popup_rects[Egui::Id.from("popup/time_picker/t")].not_nil!
    pad_y = Egui::WheelFieldPicker::FLYOUT_PAD
    accept = Egui::Pos2.new(pop.left + pop.width * 0.25,
      pop.bottom - pad_y - Egui::WheelFieldPicker::FOOTER_H_FACTOR *
        ctx.style.spacing.interact_size.y / 2.0)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(accept),
      Egui::Event.pointer_pressed(accept)], time: 0.08)
    ctx.window("demo") { |ui| ui.time_picker("t", value) { |t| value = t } }
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(accept)], time: 0.096)
    ctx.window("demo") { |ui| ui.time_picker("t", value) { |t| value = t } }
    ctx.end_frame
    value.minute.should eq(31)
    value.hour.should eq(12)
    value.second.should eq(45)
    ctx.popup_open?("time_picker/t").should be_false
  end
end

describe "Plot" do
  it "auto-fits bounds, draws the series and grid, then pan sticks" do
    ctx = Egui::Context.new
    pts = [{0.0, 0.0}, {1.0, 1.0}, {2.0, 0.5}]

    raw_frame(ctx)
    rect = nil
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("p", height: 150.0)
      p.line("data", pts)
      rect = p.show(ui).rect
    end
    ctx.end_frame

    rect.not_nil!.height.should be_close(150.0, 0.01)
    cmds = ctx.painter.commands
    # 2 line segments for 3 points + 8 grid lines
    cmds.select(Egui::LineCmd).size.should be >= 10
    cmds.select(Egui::TextCmd).map(&.text).should contain("data")

    # drag pans: bounds leave auto mode and stay for the next frame
    from = Egui::Pos2.new(rect.not_nil!.center.x + 20.0, rect.not_nil!.center.y)
    to = Egui::Pos2.new(rect.not_nil!.center.x - 20.0, rect.not_nil!.center.y)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(from),
      Egui::Event.pointer_pressed(from)], time: 0.032)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("p", height: 150.0)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(to)], time: 0.048)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("p", height: 150.0)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(to)], time: 0.064)
    auto = false
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("p", height: 150.0)
      p.line("data", pts)
      p.show(ui)
      id = Egui::Id.from("plot/p")
      auto = ctx.memory.data.get_int(id.child(3), 1) == 1
    end
    ctx.end_frame
    auto.should be_false # a drag locks the bounds
  end

  it "stays in auto mode when draggable is disabled" do
    ctx = Egui::Context.new
    pts = [{0.0, 0.0}, {1.0, 1.0}, {2.0, 0.5}]

    raw_frame(ctx)
    rect = nil
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("ro", height: 150.0).draggable(false)
      p.line("data", pts)
      rect = p.show(ui).rect
    end
    ctx.end_frame

    # the same drag sequence as above must not leave the default view
    from = Egui::Pos2.new(rect.not_nil!.center.x + 20.0, rect.not_nil!.center.y)
    to = Egui::Pos2.new(rect.not_nil!.center.x - 20.0, rect.not_nil!.center.y)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(from),
      Egui::Event.pointer_pressed(from)], time: 0.032)
    ctx.window("demo") do |ui|
      Egui::Plot.new("ro", height: 150.0).draggable(false)
        .tap { |p| p.line("data", pts) }.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(to)], time: 0.048)
    ctx.window("demo") do |ui|
      Egui::Plot.new("ro", height: 150.0).draggable(false)
        .tap { |p| p.line("data", pts) }.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(to)], time: 0.064)
    auto = false
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("ro", height: 150.0).draggable(false)
      p.line("data", pts)
      p.show(ui)
      id = Egui::Id.from("plot/ro")
      auto = ctx.memory.data.get_int(id.child(3), 1) == 1
    end
    ctx.end_frame
    auto.should be_true # read-only: bounds never leave the default view
  end

  it "captures the wheel over a plot inside a ScrollArea (no page scroll)" do
    ctx = Egui::Context.new
    pts = [{0.0, 0.0}, {1.0, 1.0}, {2.0, 0.5}]
    pid = Egui::Id.from("plot/p")
    scroll_id = Egui::Id.from("spec").child(1)
    center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 300.0) do |s|
        p = Egui::Plot.new("p", height: 80.0)
        p.line("data", pts)
        center = p.show(s).rect.center
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    # frame 1: layout — both the viewport and the plot register as
    # scroll sinks, and auto-fit stores the default bounds
    draw.call([] of Egui::Event, 0.016)
    auto_span = begin
      b = {ctx.memory.data.get_vec2(pid.child(1), Egui::Vec2.zero),
           ctx.memory.data.get_vec2(pid.child(2), Egui::Vec2.new(1, 1))}
      b[1].x - b[0].x
    end

    # frame 2: wheel over the plot — the plot wins scroll arbitration:
    # it zooms and the enclosing ScrollArea must not consume the delta
    draw.call([Egui::Event.pointer_moved(center.not_nil!),
               Egui::Event.scroll(Egui::Vec2.new(0.0, 20.0))], 0.032)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.should eq(0.0)
    ctx.memory.data.get_int(pid.child(3), 1).should eq(0) # left auto mode
    min = ctx.memory.data.get_vec2(pid.child(1), Egui::Vec2.zero)
    max = ctx.memory.data.get_vec2(pid.child(2), Egui::Vec2.new(1, 1))
    (max.x - min.x).should_not be_close(auto_span, 0.001) # bounds re-zoomed

    # frame 3: wheel below the plot, still inside the viewport — now
    # the ScrollArea owns the delta and the page scrolls
    draw.call([Egui::Event.pointer_moved(Egui::Pos2.new(150.0, 200.0)),
               Egui::Event.scroll(Egui::Vec2.new(0.0, 20.0))], 0.064)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.abs.should be > 0.0
  end

  it "shows the reset pill on a standard plot after a drag; reset_button \
hides it" do
    ctx = Egui::Context.new
    pts = [{0.0, 0.0}, {1.0, 1.0}, {2.0, 0.5}]

    # pan "pill" (default reset button) left by 40 px
    rect = nil
    raw_frame(ctx)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("pill", height: 150.0)
      p.line("data", pts)
      rect = p.show(ui).rect
    end
    ctx.end_frame
    from = Egui::Pos2.new(rect.not_nil!.center.x + 20.0, rect.not_nil!.center.y)
    to = Egui::Pos2.new(rect.not_nil!.center.x - 20.0, rect.not_nil!.center.y)
    raw_frame(ctx, events: [Egui::Event.pointer_moved(from),
      Egui::Event.pointer_pressed(from)], time: 0.032)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("pill", height: 150.0)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(to)], time: 0.048)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("pill", height: 150.0)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(to)], time: 0.064)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("pill", height: 150.0)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    labels = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    labels.should contain("Reset view") # non-animated plot still gets it

    # same drag on "nopill" with reset_button: false
    raw_frame(ctx)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("nopill", height: 150.0).reset_button(false)
      p.line("data", pts)
      rect = p.show(ui).rect
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(from),
      Egui::Event.pointer_pressed(from)], time: 0.100)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("nopill", height: 150.0).reset_button(false)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_moved(to)], time: 0.116)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("nopill", height: 150.0).reset_button(false)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    raw_frame(ctx, events: [Egui::Event.pointer_released(to)], time: 0.132)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("nopill", height: 150.0).reset_button(false)
      p.line("data", pts)
      p.show(ui)
    end
    ctx.end_frame
    labels = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    labels.should_not contain("Reset view")
  end

  it "keeps the axis labels and legend entries from overlapping" do
    ctx = Egui::Context.new
    pts = [{0.0, 0.0}, {1.0, 1.0}, {2.0, 0.5}]

    rect = nil
    raw_frame(ctx)
    ctx.window("demo") do |ui|
      p = Egui::Plot.new("ovl", height: 150.0)
      p.line("sin(x)", pts)
      p.points("peaks", pts)
      rect = p.show(ui).rect
    end
    ctx.end_frame

    # every plot text (4 corner axis labels + 2 legend names); pos is
    # the left-center of the text box
    r = rect.not_nil!
    texts = ctx.painter.commands.select(Egui::TextCmd)
      .select { |c| r.contains?(c.pos) }
    texts.size.should eq 6
    boxes = texts.map do |c|
      ts = ctx.fonts.measure(c.text, c.size)
      {c.pos.x, c.pos.y - ts.y / 2.0,
       c.pos.x + ts.x, c.pos.y + ts.y / 2.0}
    end
    boxes.each_permutation(2) do |(a, b)|
      overlap = !(a[2] <= b[0] || b[2] <= a[0] ||
                  a[3] <= b[1] || b[3] <= a[1])
      overlap.should be_false
    end
  end
end

describe "DragValue format" do
  it "renders through the custom formatter" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ctx.window("demo") do |ui|
      ui.drag_value(3.14159, format: ->(v : Float64) { "%.3f rad" % v }) { }
    end
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).should contain("3.142 rad")
  end
end

describe "floating containers are constrained to the screen" do
  it "a window wider than the screen shifts to fit inside it" do
    ctx = Egui::Context.new

    raw_frame(ctx, time: 0.016)
    ctx.window("wide", width: 5000.0) { |ui| ui.label("content") }
    ctx.end_frame

    bg = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.window_fill }.not_nil!
    bg.rect.left.should be >= CORE_SCREEN.left
    bg.rect.right.should be <= CORE_SCREEN.right
  end

  it "grip resize cannot grow the window past the screen edge" do
    ctx = Egui::Context.new
    win_id = Egui::Id.from("window/demo")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ctx.window("demo") { |ui| ui.label("content") }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    initial = ctx.memory.layer_sizes[win_id].not_nil!
    grip_center = Egui::Pos2.new(24.0 + initial.x - 6.0, 24.0 + initial.y - 6.0)

    # press on the grip, drag far past the right/bottom screen edge
    draw.call([Egui::Event.pointer_moved(grip_center),
      Egui::Event.pointer_pressed(grip_center)], 0.032)
    moved = grip_center + Egui::Vec2.new(5000.0, 5000.0)
    draw.call([Egui::Event.pointer_moved(moved)], 0.048)
    draw.call([] of Egui::Event, 0.064)

    grown = ctx.memory.layer_sizes[win_id].not_nil!
    grown.x.should be <= CORE_SCREEN.right - 24.0
    grown.y.should be <= CORE_SCREEN.bottom - 24.0
  end

  it "a popup anchored at the right edge shifts left instead of shrinking" do
    ctx = Egui::Context.new
    pop_id = Egui::Id.from("popup/edge")
    avail = nil

    ctx.open_popup("edge")
    raw_frame(ctx, time: 0.016)
    ctx.popup("edge", Egui::Pos2.new(790.0, 100.0)) { |ui|
      avail = ui.max_rect.width }
    ctx.end_frame

    rect = ctx.memory.popup_rects[pop_id].not_nil!
    rect.right.should be <= CORE_SCREEN.right
    # the anchor shifted left so the requested width fits — the popup
    # did not get squeezed against the edge
    rect.left.should be_close(CORE_SCREEN.right - 220.0, 0.01)
    avail.not_nil!.should be >= 220.0 - 2 * ctx.style.spacing.window_padding.x
  end

  it "popup min_width floors the width below the requested default" do
    ctx = Egui::Context.new
    avail = nil

    ctx.open_popup("narrow")
    raw_frame(ctx, time: 0.016)
    ctx.popup("narrow", Egui::Pos2.new(50.0, 50.0),
      width: 50.0, min_width: 180.0) { |ui| avail = ui.max_rect.width }
    ctx.end_frame

    avail.not_nil!.should be >= 180.0 - 2 * ctx.style.spacing.window_padding.x
  end

  it "the combo popup is never narrower than its button" do
    ctx = Egui::Context.new
    center = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ui = widget_ui(ctx)
      Egui::ComboBox.new("cb", "sel", ["a", "b"], 240.0).show(ui) { |_| }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    center = ctx.memory.widget_rects.values.first.center

    # click the combo button to open its popup
    draw.call([Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], 0.032)
    draw.call([Egui::Event.pointer_released(center.not_nil!)], 0.048)
    draw.call([] of Egui::Event, 0.064)

    rect = ctx.memory.popup_rects[Egui::Id.from("popup/cb")].not_nil!
    rect.width.should be >= 240.0
  end

  it "combo popup rows span the popup width even after the button shrank" do
    ctx = Egui::Context.new
    selected = ""

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ui = widget_ui(ctx)
      Egui::ComboBox.new("cb", selected, ["First", "Second"],
        label: "A Very Long Placeholder Option").show(ui) { |s| selected = s }
      ctx.end_frame
    end
    click = ->(pos : Egui::Pos2, time : Float64) do
      draw.call([Egui::Event.pointer_moved(pos),
        Egui::Event.pointer_pressed(pos)], time)
      draw.call([Egui::Event.pointer_released(pos)], time + 0.016)
    end

    # Open with the empty selection: the button shows the long
    # placeholder, so button and popup start out wide.
    draw.call([] of Egui::Event, 0.016)
    button = ctx.memory.widget_rects.values.first
    click.call(button.center, 0.032)

    # Pick "First" (rows[0] is the placeholder row) — the popup closes
    # and the button shrinks to fit the widest option.
    rows = ctx.memory.widget_rects.values.select { |r| r.top > button.bottom }
    click.call(rows[1].center, 0.064)
    selected.should eq("First")

    # Reopen: the popup keeps its measured (wide) width while the
    # button is now narrow — the row bands must span the popup's inner
    # width, not the button's. Click near the button's LEFT edge, a
    # spot that stays on the button in both the pre-shrink and
    # post-shrink geometry (hit-testing at press uses the pre-shrink
    # rect, at release the shrunk one).
    on_button = Egui::Pos2.new(button.left + 10.0, button.center.y)
    click.call(on_button, 0.096)
    shrunk = ctx.memory.widget_rects.values.first
    popup = ctx.memory.popup_rects[Egui::Id.from("popup/cb")].not_nil!
    popup.width.should be > shrunk.width
    # Rows only — the popup's ScrollArea also registers its overlay
    # scrollbar track (BAR_W wide) as an interactive rect.
    rows = ctx.memory.widget_rects.values
      .select { |r| r.top > shrunk.bottom && r.width > Egui::ScrollArea::BAR_W }
    rows.should_not be_empty
    inner = popup.width - 2 * ctx.style.spacing.window_padding.x
    rows.each { |r| r.width.should be >= inner - 0.5 }
  end

  it "a combo popup near the screen bottom flips above its button" do
    ctx = Egui::Context.new

    # a combo whose button sits close to the screen's bottom edge
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.new(0.0, 540.0),
          Egui::Vec2.new(300.0, 36.0)))
      Egui::ComboBox.new("cb", "sel", ["a", "b", "c"], 240.0).show(ui) { |_| }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    button = ctx.memory.widget_rects.values.first
    center = button.center

    # click the combo button to open its popup — it opens (below) and
    # measures its height in the very release frame
    draw.call([Egui::Event.pointer_moved(center),
      Egui::Event.pointer_pressed(center)], 0.032)
    draw.call([Egui::Event.pointer_released(center)], 0.048)
    below = ctx.memory.popup_rects[Egui::Id.from("popup/cb")].not_nil!
    below.top.should be_close(button.bottom, 0.01)

    # next frame the popup flips above the button
    draw.call([] of Egui::Event, 0.064)
    above = ctx.memory.popup_rects[Egui::Id.from("popup/cb")].not_nil!
    above.bottom.should be_close(button.top, 0.01)
    above.top.should be >= 0.0
  end

  it "a popup taller than the window stays inside it" do
    ctx = Egui::Context.new
    tiny = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(200.0, 120.0))
    pop_id = Egui::Id.from("popup/cb")

    # a combo whose list is taller than the whole window and fits
    # neither above nor below its button
    draw = ->(events : Array(Egui::Event), time : Float64) do
      ctx.begin_frame(Egui::RawInput.new(tiny, events, time))
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.new(10.0, 60.0),
          Egui::Vec2.new(180.0, 24.0)))
      Egui::ComboBox.new("cb", "sel",
        ["a", "b", "c", "d", "e", "f", "g", "h"], 160.0).show(ui) { |_| }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    button = ctx.memory.widget_rects.values.first
    center = button.center

    draw.call([Egui::Event.pointer_moved(center),
      Egui::Event.pointer_pressed(center)], 0.032)
    draw.call([Egui::Event.pointer_released(center)], 0.048)

    # once measured, the popup parks at the window's top edge — clamped
    # on every side, never painting past the window
    3.times { |i| draw.call([] of Egui::Event, 0.064 + i * 0.016) }
    popup = ctx.memory.popup_rects[pop_id].not_nil!
    popup.top.should be >= tiny.top
    popup.bottom.should be <= tiny.bottom
    popup.left.should be >= tiny.left
    popup.right.should be <= tiny.right
    # the unclamped measurement stays honest (it drives the flip logic)
    ctx.memory.layer_sizes[pop_id].not_nil!.y.should be > tiny.height
  end

  it "a modal on a narrow screen is never wider than the screen" do
    ctx = Egui::Context.new
    narrow = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(200.0, 200.0))

    ctx.begin_frame(Egui::RawInput.new(narrow, [] of Egui::Event, 0.016))
    ctx.modal("m") { |ui| ui.label("hi") }
    ctx.end_frame

    bg = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.window_fill }.not_nil!
    bg.rect.right.should be <= 200.0
  end

  it "a tooltip at the bottom-right corner flips back on screen" do
    ctx = Egui::Context.new

    # a button in the bottom-right corner of the screen
    corner_ui = ->(ctx : Egui::Context) : Egui::Ui do
      Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.new(750.0, 550.0),
          Egui::Vec2.new(50.0, 50.0)))
    end

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events: events, time: time)
      corner_ui.call(ctx).button("hover me").on_hover_text("tip text")
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    center = Egui::Pos2.new(775.0, 575.0)

    # hover past the 0.5s delay with the pointer near the screen corner
    draw.call([Egui::Event.pointer_moved(center)], 0.232)
    draw.call([] of Egui::Event, 0.800)

    tip = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.window_fill }.not_nil!
    tip.rect.right.should be <= CORE_SCREEN.right
    tip.rect.bottom.should be <= CORE_SCREEN.bottom
  end
end

describe "text edit selection & clipboard (phase 7)" do
  it "shift+arrows build a selection and typing replaces it" do
    ctx = Egui::Context.new
    buffer = "abcdef"

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.text_edit_singleline(buffer) { |t| buffer = t }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048) # focused, caret at the end

    shift = Egui::Modifiers.new(shift: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Left, shift)], 0.064) # sel [5,6)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Left, shift)], 0.080) # sel [4,6)
    # modifiers persist until a key event carries a clean mask (a real
    # backend sends the Shift KEY_UP; synthetic input must too)
    draw.call([Egui::Event.key_released(Egui::KeyCode::Left, Egui::Modifiers.new),
      Egui::Event.text_input("X")], 0.096)
    buffer.should eq("abcdX") # selection [4,6) = "ef" replaced by X
  end

  it "ctrl+A selects all, ctrl+C copies, ctrl+X cuts, ctrl+V pastes" do
    ctx = Egui::Context.new
    buffer = "hello world"
    Egui::SystemPorts::Clipboard.use(Egui::SystemPorts::Clipboard::Implementation.new)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.text_edit_singleline(buffer) { |t| buffer = t }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)

    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, ctrl)], 0.064) # select all
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::C, ctrl)], 0.080) # copy
    Egui::SystemPorts::Clipboard.text.should eq("hello world")
    buffer.should eq("hello world")

    draw.call([Egui::Event.key_pressed(Egui::KeyCode::X, ctrl)], 0.096) # cut
    buffer.should eq("")
    Egui::SystemPorts::Clipboard.text.should eq("hello world")

    Egui::SystemPorts::Clipboard.text = "pasted\r\nmultiline" # paste strips breaks
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::V, ctrl)], 0.112)
    buffer.should eq("pasted multiline")
  end

  it "double-click selects a word; typing replaces it" do
    ctx = Egui::Context.new
    buffer = "hello world"

    rect = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.text_edit_singleline(buffer) { |t| buffer = t }
      ctx.end_frame
      ctx.memory.widget_rects.values.first
    end

    rect = draw.call([] of Egui::Event, 0.016)
    # monospace char width 9.6, padding 6 → "world" spans 6+6*9.6 .. 6+11*9.6
    x = rect.not_nil!.left + 6.0 + 8 * 9.6
    pos = Egui::Pos2.new(x, rect.not_nil!.center.y)

    # two clicks within the double-click window
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.064)

    draw.call([Egui::Event.text_input("!")], 0.080)
    buffer.should eq("hello !")
  end

  it "drag-selects a range, then typing replaces it" do
    ctx = Egui::Context.new
    buffer = "abcdefgh"

    rect = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.text_edit_singleline(buffer) { |t| buffer = t }
      ctx.end_frame
      ctx.memory.widget_rects.values.first
    end

    rect = draw.call([] of Egui::Event, 0.016)
    left = rect.not_nil!.left + 6.0
    from = Egui::Pos2.new(left + 2 * 9.6, rect.not_nil!.center.y) # caret 2
    to = Egui::Pos2.new(left + 5 * 9.6, rect.not_nil!.center.y)   # caret 5

    draw.call([Egui::Event.pointer_moved(from),
      Egui::Event.pointer_pressed(from)], 0.032)
    draw.call([Egui::Event.pointer_moved(to)], 0.048) # drag-select [2,5)
    draw.call([Egui::Event.pointer_released(to)], 0.064)

    draw.call([Egui::Event.text_input("X")], 0.080)
    buffer.should eq("abXfgh")
  end
end

describe "dropped files (phase 7)" do
  it "delivers paths through InputState for one frame" do
    ctx = Egui::Context.new
    seen = [] of Array(String)

    raw_frame(ctx, [Egui::Event.dropped_files(["C:\\a.txt", "C:\\b.png"])], 0.016)
    seen << ctx.input.dropped_files.dup
    ctx.end_frame
    raw_frame(ctx, [] of Egui::Event, 0.032)
    seen << ctx.input.dropped_files.dup
    ctx.end_frame

    seen.should eq([["C:\\a.txt", "C:\\b.png"], [] of String])
  end
end

describe "on-demand repaint (phase 7)" do
  it "input events request a repaint; quiet frames do not" do
    ctx = Egui::Context.new

    raw_frame(ctx, [] of Egui::Event, 0.016)
    ctx.needs_repaint?.should be_false
    ctx.end_frame

    raw_frame(ctx, [Egui::Event.text_input("a")], 0.032)
    ctx.needs_repaint?.should be_true
    ctx.end_frame

    raw_frame(ctx, [] of Egui::Event, 0.048)
    ctx.needs_repaint?.should be_false
    ctx.end_frame
  end

  it "animations keep requesting repaint until they settle" do
    ctx = Egui::Context.new
    id = Egui::Id.from("spec/anim")

    raw_frame(ctx, [] of Egui::Event, 0.016)
    ctx.animate_value_with_time(id, 1.0, 0.15).should eq(1.0)
    ctx.needs_repaint?.should be_true
    ctx.end_frame

    raw_frame(ctx, [] of Egui::Event, 0.030) # still easing
    ctx.animate_value_with_time(id, 1.0, 0.15)
    ctx.needs_repaint?.should be_true
    ctx.end_frame

    raw_frame(ctx, [] of Egui::Event, 0.300) # past the duration
    ctx.animate_value_with_time(id, 1.0, 0.15)
    ctx.needs_repaint?.should be_true # one repaint still outstanding
    ctx.end_frame
    raw_frame(ctx, [] of Egui::Event, 0.316)
    ctx.needs_repaint?.should be_false
    ctx.end_frame
  end
end

describe "history (emath port, kinetic scrolling)" do
  it "estimates velocity over the window and flushes old samples" do
    h = Egui::History.new(2..128, 0.1)
    h.velocity.should be_nil        # empty
    h.add(0.000, 0.0)
    h.velocity.should be_nil        # a lone sample estimates nothing
    h.add(0.016, 10.0)
    h.velocity.not_nil!.should be_close(10.0 / 0.016, 0.01)
    h.size.should eq(2)

    # Samples older than max_age drop out (but min_len keeps two).
    h.add(0.500, 500.0)
    h.size.should eq(2)
    h.velocity.not_nil!.should be_close((500.0 - 10.0) / (0.500 - 0.016), 0.01)
  end

  it "kinetic scroller glides, decays and stops at the edges" do
    ctx = Egui::Context.new
    hist = Egui::History.new(2..128, 0.1)
    kin = Egui::KineticScroller.new(0.0, 0.0, hist)

    # A single impulse: no release velocity without a second sample.
    kin.input(100.0, 0.016, 500.0)
    kin.velocity.should eq(0.0)
    kin.offset.should eq(100.0)

    # Two impulses close together estimate a fling velocity (≈6250 px/s)
    # clamped to MAX_VELOCITY.
    kin.input(100.0, 0.032, 500.0)
    kin.velocity.should eq(Egui::KineticScroller::MAX_VELOCITY)

    # …and once input stops the offset keeps moving, decaying.
    off1 = kin.offset
    kin.glide(0.016, 500.0, ctx)
    kin.offset.should be > off1
    ctx.needs_repaint?.should be_true
    v1 = kin.velocity
    kin.glide(0.016, 500.0, ctx)
    kin.velocity.should be < v1 # decayed

    # Hitting the bottom edge kills the glide.
    kin.glide(10.0, 500.0, ctx)
    kin.offset.should eq(500.0)
    kin.velocity.should eq(0.0)

    # The scrollbar thumb takes over: no inertia afterwards.
    kin2 = Egui::KineticScroller.new(0.0, 900.0,
      Egui::History.new(2..128, 0.1))
    kin2.takeover
    kin2.velocity.should eq(0.0)
  end

  it "a reversal at a clamped edge starts a fresh estimate (no return lag)" do
    ctx = Egui::Context.new
    hist = Egui::History.new(2..128, 0.1)
    kin = Egui::KineticScroller.new(200.0, 0.0, hist)

    # Scroll up to the top edge, then keep notching past it: the offset
    # is clamped at 0 and the flat overscroll samples dilute but do not
    # flip the pre-edge run — the latched velocity stays "up".
    kin.input(-100.0, 0.016, 500.0)
    kin.input(-100.0, 0.032, 500.0)
    kin.offset.should eq(0.0)
    kin.velocity.should be < 0.0
    kin.input(-100.0, 0.048, 500.0)
    kin.velocity.should be < 0.0

    # First notch against it: the stale estimate is dropped, the notch
    # moves the offset and no glide pulls it back on the idle frames.
    kin.input(20.0, 0.064, 500.0)
    kin.offset.should eq(20.0)
    kin.velocity.should eq(0.0)
    kin.glide(0.016, 500.0, ctx)
    kin.offset.should eq(20.0)

    # The next notch rebuilds the estimate in the NEW direction only.
    kin.input(20.0, 0.080, 500.0)
    kin.velocity.should be > 0.0
  end
end

describe "kinetic scroll area" do
  it "glides after the wheel stops and settles without overshoot" do
    ctx = Egui::Context.new
    scroll_id = Egui::Id.from("spec").child(1)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).scroll_area(max_height: 100.0) do |s|
        30.times { |i| s.label("row #{i}") }
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    inside = Egui::Pos2.new(50.0, 50.0)

    # One isolated notch: immediate offset, no fling afterwards.
    draw.call([Egui::Event.pointer_moved(inside),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.032)
    single = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
    single.should be > 0.0
    draw.call([] of Egui::Event, 0.048)
    draw.call([] of Egui::Event, 0.064)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.should eq(single)

    # Two notches on consecutive frames: release velocity builds and
    # the offset keeps growing over the following idle frames.
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 2.0))], 0.080)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 2.0))], 0.096)
    flung = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y

    prev = flung
    monotonic = true
    200.times do |i|
      draw.call([] of Egui::Event, 0.112 + i * 0.016)
      off = ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y
      monotonic &&= off >= prev
      prev = off
    end
    monotonic.should be_true
    prev.should be > flung # the glide really moved the content
    ctx.needs_repaint?.should be_false # …and it settled

    # The glide never overshoots the content bounds.
    content = ctx.memory.data.get_vec2(scroll_id.child(0), Egui::Vec2.zero)
    prev.should be <= content.y - 100.0 + 0.01
  end
end

describe "textarea (multiline text edit)" do
  it "layout preserves blank lines and maps newline rows" do
    galley = Egui::Context.new.fonts.layout(
      [Egui::TextRun.new("a\n\nb", 16.0)])
    galley.rows.map(&.text).should eq(["a", "", "b"])
    galley.rows[1].newline_before?.should be_true
    galley.rows[2].newline_before?.should be_true
    galley.rows[0].newline_before?.should be_false

    # trailing newline still owes an (empty) final row for the caret
    galley2 = Egui::Context.new.fonts.layout(
      [Egui::TextRun.new("x\n", 16.0)])
    galley2.rows.map(&.text).should eq(["x", ""])
  end

  it "Enter inserts newlines, arrows navigate lines, Home/End are line-wise" do
    ctx = Egui::Context.new
    buffer = "ab"
    wid = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      r = ui.textarea(buffer) { |t| buffer = t }
      wid = r.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048) # focused, caret at the end

    # End then Enter: newline at the end of the first line.
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::End)], 0.064)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.080)
    buffer.should eq("ab\n")

    # Type on the second line, then Home jumps to ITS start.
    draw.call([Egui::Event.text_input("cd")], 0.096)
    buffer.should eq("ab\ncd")
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Home)], 0.112)
    draw.call([Egui::Event.text_input("X")], 0.128)
    buffer.should eq("ab\nXcd")

    # Backspace at the START of line two removes the newline and
    # merges the lines (Up keeps its column, Home snaps to the start).
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Up)], 0.160)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.168)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Home)], 0.172)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Backspace)], 0.176)
    buffer.should eq("abXcd") # \n removed → lines merged

    # Down at the bottom is a no-op, caret stays at the end.
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::End)], 0.192)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.208)
    draw.call([Egui::Event.text_input("!")], 0.224)
    buffer.should eq("abXcd!")
  end

  it "Ctrl+Home/Ctrl+End jump document-wise; Ctrl+Shift+End selects to the end" do
    ctx = Egui::Context.new
    buffer = "ab\ncd\nef"
    ctrl = Egui::Modifiers.new(ctrl: true)
    ctrl_shift = Egui::Modifiers.new(ctrl: true, shift: true)

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).textarea(buffer) { |t| buffer = t }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048) # focused, caret at the end

    # Ctrl+Home: caret to the very top (typing lands before "ab"). The
    # released event also clears the ctrl modifier state for the next
    # frame (the OS sends fresh masks per event; specs must too).
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Home, ctrl)], 0.064)
    draw.call([Egui::Event.key_released(Egui::KeyCode::Home)], 0.072)
    draw.call([Egui::Event.text_input("X")], 0.080)
    buffer.should eq("Xab\ncd\nef")

    # Ctrl+Shift+End: select from the caret (after "X") to the end;
    # typing replaces the selection — only the "X" survives.
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::End, ctrl_shift)], 0.096)
    draw.call([Egui::Event.key_released(Egui::KeyCode::End)], 0.104)
    draw.call([Egui::Event.text_input("Y")], 0.112)
    buffer.should eq("XY")

    # Plain End is still line-wise: caret to the (single) line's end.
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::End)], 0.128)
    draw.call([Egui::Event.key_released(Egui::KeyCode::End)], 0.136)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.144)
    draw.call([Egui::Event.key_released(Egui::KeyCode::Down)], 0.152)
    draw.call([Egui::Event.text_input("!")], 0.160)
    buffer.should eq("XY!")
  end

  it "reflects an edit in the same frame — no phantom-row caret jump" do
    ctx = Egui::Context.new
    buffer = "hello"

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).textarea(buffer) { |t| buffer = t }
      ctx.end_frame
    end

    # focus via Tab (the only focusable widget)
    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)

    # type "X" at the end — same frame: the new char is painted and
    # the caret stays on row 0 (the stale galley mapped the caret past
    # the row end onto the phantom row below → a one-line caret jump)
    draw.call([Egui::Event.text_input("X")], 0.064)
    buffer.should eq("helloX")
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("helloX")

    caret = ctx.painter.commands.select(Egui::LineCmd)
      .find { |l| l.p1.x == l.p2.x }.not_nil!
    rect = ctx.memory.widget_rects.values.first
    pad = ctx.style.spacing.button_padding
    inner_top = rect.min.y + pad.y + 2.0
    caret.p1.y.should be_close(inner_top + 1.0, 0.01)
    caret.p1.y.should be < inner_top +
      Egui::Fonts::LINE_H_FACTOR * ctx.style.font_size
  end

  it "scrolls when the requested height is clamped to the parent" do
    ctx = Egui::Context.new
    buffer = (1..40).map { |i| "line #{i}" }.join('\n')
    wid = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      wid = widget_ui(ctx).textarea(buffer, rows: 100) { |t| buffer = t }.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    # the box fills the 300 px parent (the max-size rule clamps the
    # 100-row request) and the content overflows the REAL rect
    rect = ctx.memory.widget_rects[wid.not_nil!]
    rect.height.should be <= 300.0
    inside = Egui::Pos2.new(rect.left + 20.0, rect.top + 10.0)
    scroll_id = wid.not_nil!.child(0x5C40_u64)
    draw.call([Egui::Event.pointer_moved(inside)], 0.032)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.048)
    draw.call([] of Egui::Event, 0.064)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.should be > 0.0
  end

  it "paints a thin sliver on empty lines inside the selection" do
    ctx = Egui::Context.new
    buffer = "ab\n\ncd"
    wid = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      wid = widget_ui(ctx).textarea(buffer) { |t| buffer = t }.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, ctrl)], 0.064)

    # three highlighted rows: "ab", the EMPTY middle line (a thin
    # sliver, not nothing), "cd" — the highlight uses the dedicated
    # text-selection color the widget paints
    sel_fill = ctx.style.visuals.text_selection
    sel = ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == sel_fill }
    sel.size.should eq(3)
    sliver = sel.find { |c| c.rect.width <= 3.5 }.not_nil!
    sorted = sel.sort_by(&.rect.min.y)
    sliver.rect.min.y.should be_close(sorted[1].rect.min.y, 0.01)
    sliver.rect.height.should be > 2.0
  end

  it "paints the selection under the text (glyphs stay visible)" do
    ctx = Egui::Context.new
    buffer = "hello world"

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      widget_ui(ctx).textarea(buffer) { |t| buffer = t }
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, ctrl)], 0.064)

    # paint order: the selection fill goes in BEFORE the text — the
    # glyphs must never be covered by the highlight (the highlight
    # uses the dedicated text-selection color the widget paints)
    sel_fill = ctx.style.visuals.text_selection
    cmds = ctx.painter.commands
    sel_idx = cmds.index { |c| c.is_a?(Egui::RectCmd) &&
      c.fill == sel_fill }.not_nil!
    text_idx = cmds.index { |c| c.is_a?(Egui::TextCmd) &&
      c.text == "hello world" }.not_nil!
    sel_idx.should be < text_idx
  end

  it "paste keeps line breaks and wheel scrolls the viewport" do
    ctx = Egui::Context.new
    buffer = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj"
    wid = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      r = ui.textarea(buffer, rows: 3) { |t| buffer = t }
      wid = r.id
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)

    # Ctrl+A/C copies everything; the clipboard port is in-memory here.
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Tab)], 0.032)
    draw.call([] of Egui::Event, 0.048)
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::A, ctrl)], 0.064)
    draw.call([Egui::Event.key_released(Egui::KeyCode::A, Egui::Modifiers.new),
      Egui::Event.key_pressed(Egui::KeyCode::C, ctrl)], 0.080)
    Egui::SystemPorts::Clipboard.text.should eq("a\nb\nc\nd\ne\nf\ng\nh\ni\nj")

    # Wheel over the box: the content (10 lines) overflows 3 rows, the
    # viewport scrolls (arbitration resolves one frame later).
    rect = ctx.memory.widget_rects[wid.not_nil!]
    inside = Egui::Pos2.new(rect.left + 20.0, rect.top + 10.0)
    scroll_id = wid.not_nil!.child(0x5C40_u64)
    draw.call([Egui::Event.pointer_moved(inside)], 0.096)
    draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, 1.0))], 0.112)
    draw.call([] of Egui::Event, 0.128)
    ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y.should be > 0.0

    # The wheel also scrolls a FOCUSED textarea away from the caret —
    # keep-caret-visible must only run when the caret moved, not every
    # frame (the caret sits at the end after the Ctrl+A/C above).
    offset = ->{ ctx.memory.data.get_vec2(scroll_id, Egui::Vec2.zero).y }
    8.times do |i|
      draw.call([Egui::Event.scroll(Egui::Vec2.new(0.0, -1.0))], 0.144 + 0.016 * i)
    end
    offset.call.should be_close(0.0, 0.01)

    # …and moving the caret scrolls it back into view: Home moves it
    # within the (now off-screen) last row → the viewport jumps down
    # to the caret on that frame…
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Home)], 0.288)
    jumped = offset.call
    jumped.should be > 0.0
    # …then leaves the offset alone while the caret stays put.
    draw.call([] of Egui::Event, 0.304)
    offset.call.should be_close(jumped, 0.01)
  end

  it "clips the galley to the box — text never paints past the bottom" do
    ctx = Egui::Context.new
    buffer = ("line\n" * 20).rchop # 20 lines in a 3-row box

    raw_frame(ctx)
    ui = widget_ui(ctx)
    rect = ui.textarea(buffer, rows: 3) { |t| buffer = t }.rect
    ctx.end_frame

    ctx.painter.commands.select(Egui::TextCmd).each do |cmd|
      next unless cmd.text == "line"
      # every row's clip must end at the box's inner bottom (a clip that
      # reaches past it lets text spill over the widgets below)
      cmd.clip.max.y.should be <= rect.bottom
    end
  end

  it "frame: false fills the rect edge to edge — no box, no inset" do
    ctx = Egui::Context.new
    buffer = "hello"

    raw_frame(ctx)
    ui = widget_ui(ctx)
    rect = ui.textarea(buffer, rows: 3, frame: false) { |t| buffer = t }.rect
    ctx.end_frame

    # no frame: nothing painted with the framed box's rounding/fill
    visuals = ctx.style.visuals
    ctx.painter.commands.select(Egui::RectCmd)
      .any? { |c| c.fill == visuals.button_weak && c.rounding > 0.0 }
      .should be_false

    # no inset: the galley starts at the rect's left edge
    ctx.painter.commands.select(Egui::TextCmd)
      .find { |c| c.text.includes?("hello") }.not_nil!.pos.x
      .should be < rect.min.x + 2.0
  end
end

describe "selectable labels" do
  it "drag-selects label text and copies it with Ctrl+C" do
    ctx = Egui::Context.new
    label_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      label_rect = ui.label("Hello World!").rect
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    rect = label_rect.not_nil!
    left = rect.min
    right = Egui::Pos2.new(rect.right, rect.center.y)

    # press at the text start, drag to the far end
    draw.call([Egui::Event.pointer_moved(left),
      Egui::Event.pointer_pressed(left)], 0.032)
    draw.call([Egui::Event.pointer_moved(right)], 0.048)
    # the selection highlight paints behind the text
    ctx.painter.commands.select(Egui::RectCmd)
      .any? { |c| c.fill == ctx.style.visuals.text_selection }.should be_true

    # Ctrl+C (nothing holds keyboard focus) → clipboard gets the text
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::C, ctrl)], 0.064)
    Egui::SystemPorts::Clipboard.text.should eq("Hello World!")
  end

  it "double-click selects a word" do
    ctx = Egui::Context.new
    label_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      label_rect = ui.label("Hello World!").rect
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    rect = label_rect.not_nil!
    # inside "Hello" (monospace metrics: 0.6 × 16 px per char)
    mid = Egui::Pos2.new(rect.left + 3.0 * 9.6, rect.center.y)

    # two quick clicks at the same spot → double click
    draw.call([Egui::Event.pointer_moved(mid),
      Egui::Event.pointer_pressed(mid)], 0.032)
    draw.call([Egui::Event.pointer_released(mid)], 0.048)
    draw.call([Egui::Event.pointer_pressed(mid)], 0.064)
    draw.call([Egui::Event.pointer_released(mid)], 0.080)

    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::C, ctrl)], 0.096)
    Egui::SystemPorts::Clipboard.text.should eq("Hello")
  end

  it "copies the selection with Cmd+C (macOS super modifier)" do
    ctx = Egui::Context.new
    label_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      label_rect = ui.label("Hello World!").rect
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    rect = label_rect.not_nil!
    left = rect.min
    right = Egui::Pos2.new(rect.right, rect.center.y)

    draw.call([Egui::Event.pointer_moved(left),
      Egui::Event.pointer_pressed(left)], 0.032)
    draw.call([Egui::Event.pointer_moved(right)], 0.048)

    # Cmd+C on macOS arrives as the SUPER modifier, not ctrl
    cmd = Egui::Modifiers.new(super_key: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::C, cmd)], 0.064)
    Egui::SystemPorts::Clipboard.text.should eq("Hello World!")
  end

  it "right-click opens Copy / Select all and Copy works" do
    Egui::SystemPorts::Clipboard.text = ""
    ctx = Egui::Context.new
    label_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      label_rect = ui.label("Hello World!").rect
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    rect = label_rect.not_nil!
    left = rect.min
    right = Egui::Pos2.new(rect.right, rect.center.y)

    # drag-select the whole text
    draw.call([Egui::Event.pointer_moved(left),
      Egui::Event.pointer_pressed(left)], 0.032)
    draw.call([Egui::Event.pointer_moved(right)], 0.048)
    draw.call([Egui::Event.pointer_released(right)], 0.064)

    # secondary (right-click) press over the label opens the menu
    mid = rect.center
    draw.call([Egui::Event.pointer_pressed(mid,
      Egui::PointerButton::Secondary)], 0.080)
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("Copy")
    texts.should contain("Select all")

    # click the Copy row (popup opens at the press position)
    item = Egui::Pos2.new(mid.x + 12.0, mid.y + 12.0)
    draw.call([Egui::Event.pointer_released(mid,
      Egui::PointerButton::Secondary)], 0.096)
    draw.call([Egui::Event.pointer_pressed(item)], 0.112)
    draw.call([Egui::Event.pointer_released(item)], 0.128)
    Egui::SystemPorts::Clipboard.text.should eq("Hello World!")
    # the menu closes on the click (menu_popup_key must survive the
    # `enabled` child ui the rows live in)
    ctx.memory.open_popups.empty?.should be_true
  end

  it "userselect: false stays inert" do
    ctx = Egui::Context.new
    Egui::SystemPorts::Clipboard.text = "sentinel"
    label_rect = nil

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      response = ui.label("nope", userselect: false)
      response.sense.none?.should be_true
      label_rect = response.rect
      ctx.end_frame
    end

    draw.call([] of Egui::Event, 0.016)
    rect = label_rect.not_nil!
    mid = rect.center

    draw.call([Egui::Event.pointer_moved(mid),
      Egui::Event.pointer_pressed(mid)], 0.032)
    draw.call([Egui::Event.pointer_moved(rect.max)], 0.048)
    ctrl = Egui::Modifiers.new(ctrl: true)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::C, ctrl)], 0.064)
    Egui::SystemPorts::Clipboard.text.should eq("sentinel")
  end
end

describe "max-size rule (widgets never overflow their region)" do
  it "allocate_space clamps the rect to max_rect" do
    ctx = Egui::Context.new
    raw_frame(ctx)
    ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
      Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(200.0, 100.0)))
    rect = ui.allocate_at_least(Egui::Vec2.new(500.0, 30.0))
    rect.width.should be_close(200.0, 0.01)
    rect.height.should be_close(30.0, 0.01)
    # the cursor advanced by the CLAMPED size — in a horizontal row the
    # next widget starts past the remaining room and clamps at the
    # region's right edge, never past it
    row = Egui::Ui.new(ctx, Egui::Id.from("spec/row"),
      Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(200.0, 100.0)),
      Egui::Layout.left_to_right)
    r1 = row.allocate_at_least(Egui::Vec2.new(150.0, 30.0))
    r2 = row.allocate_at_least(Egui::Vec2.new(100.0, 30.0))
    r1.width.should be_close(150.0, 0.01)
    r2.right.should be_close(200.0, 0.01)
    r2.width.should be < 100.0
    ctx.end_frame
  end

  it "a long single-line edit is bounded by the region width and scrolls its caret into view" do
    ctx = Egui::Context.new
    buffer = "1" * 200
    id = Egui::Id.from("x")

    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = Egui::Ui.new(ctx, Egui::Id.from("spec"),
        Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(150.0, 300.0)))
      r = ui.text_edit_singleline(buffer) { |t| buffer = t }
      id = r.id
      ctx.end_frame
      r
    end

    r0 = draw.call([] of Egui::Event, 0.016)
    r0.rect.width.should be <= 150.0

    # click the right edge → focus with the caret at the end of a
    # 200-char line — far past the 150px view
    right_edge = Egui::Pos2.new(r0.rect.right - 1.0, r0.rect.center.y)
    draw.call([Egui::Event.pointer_moved(right_edge),
      Egui::Event.pointer_pressed(right_edge),
      Egui::Event.pointer_released(right_edge)], 0.032)
    r = draw.call([] of Egui::Event, 0.048)
    ctx.memory.focus.has_focus?(id).should be_true
    r.rect.width.should be <= 150.0

    # the field scrolled horizontally to keep the caret visible, and
    # the text is painted clipped to the field rect
    scroll_id = id.child(0x5C20_u64)
    ctx.memory.data.get_f64(scroll_id, 0.0).should be > 0.0
    texts = ctx.painter.commands.select(Egui::TextCmd)
    texts.each do |cmd|
      cmd.clip.right.should be <= r.rect.right + 0.01
    end

    # Home scrolls back to the start
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Home)], 0.064)
    ctx.memory.data.get_f64(scroll_id, 0.0).should be_close(0.0, 0.01)
  end
end

describe "text edit on multibyte text (character-index state)" do
  it "password field: click then Backspace/typing near cyrillic stays in bounds" do
    ctx = Egui::Context.new
    password = "hunter2пароль"

    rect = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.text_edit_singleline(password, password: true) { |t| password = t }
      ctx.end_frame
      ctx.memory.widget_rects.values.first
    end

    rect = draw.call([] of Egui::Event, 0.016)
    # click near the right end — the caret lands inside the masked
    # text; with byte-offset state this used to raise IndexError on
    # the next edit (Crystal String#[] indexes by CHARACTER)
    pos = Egui::Pos2.new(rect.not_nil!.right - 20.0, rect.not_nil!.center.y)
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)
    draw.call([] of Egui::Event, 0.048)

    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Backspace)], 0.064)
    password.size.should eq("hunter2пароль".size - 1)
    draw.call([Egui::Event.text_input("!")], 0.080)
    password.size.should eq("hunter2пароль".size)
  end

  it "textarea: arrows, Delete and Backspace step one character on cyrillic" do
    ctx = Egui::Context.new
    buffer = "привет мир\nвторая строка"

    rect = nil
    draw = ->(events : Array(Egui::Event), time : Float64) do
      raw_frame(ctx, events, time)
      ui = widget_ui(ctx)
      ui.textarea(buffer) { |t| buffer = t }
      ctx.end_frame
      ctx.memory.widget_rects.values.first
    end

    rect = draw.call([] of Egui::Event, 0.016)
    pos = Egui::Pos2.new(rect.not_nil!.left + 30.0, rect.not_nil!.top + 30.0)
    draw.call([Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos),
      Egui::Event.pointer_released(pos)], 0.032)

    draw.call([Egui::Event.key_pressed(Egui::KeyCode::End)], 0.048)
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Delete)], 0.064) # no-op at the end
    buffer.should eq("привет мир\nвторая строка")
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Backspace)], 0.080)
    buffer.should eq("привет мир\nвторая строк") # one character gone
    2.times do |i|
      draw.call([Egui::Event.key_pressed(Egui::KeyCode::Left)], 0.096 + 0.016 * i)
    end
    draw.call([Egui::Event.key_pressed(Egui::KeyCode::Delete)], 0.128)
    buffer.should eq("привет мир\nвторая стрк") # Left x2 then Delete drops 'о'

  end
end

describe "InputState#seconds_since_activity" do
  it "grows on idle frames and resets on any user activity" do
    ctx = Egui::Context.new
    raw_frame(ctx, time: 1.0)
    # first frame (no prev): the counter starts at ~dt
    ctx.input.seconds_since_activity.should be_close(0.016, 1e-9)

    # idle frames accumulate dt (clamped at 1 s per frame, like dt
    # everywhere in InputState)
    raw_frame(ctx, time: 4.0)
    ctx.input.seconds_since_activity.should be_close(1.016, 1e-9)

    # a pointer move resets to zero
    raw_frame(ctx, [Egui::Event.pointer_moved(Egui::Pos2.new(10.0, 10.0))], 4.5)
    ctx.input.seconds_since_activity.should eq(0.0)

    # growth resumes from zero (dt clamp caps this 1.5 s gap at 1.0)
    raw_frame(ctx, time: 6.0)
    ctx.input.seconds_since_activity.should eq(1.0)

    # a key press resets too
    raw_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Space)], 6.25)
    ctx.input.seconds_since_activity.should eq(0.0)
  end
end
