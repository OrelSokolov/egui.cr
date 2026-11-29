# The tri-state `userselect` (Label / RichLabel): nil (the default) is
# AUTO — selectable while the pointer is a mouse, INERT under a touch
# finger. Inert means: no cell in the document-wide selection, no drag
# sense — so a finger drag over labels inside a scroll area scrolls
# (canvas drag-to-scroll) instead of extending a selection. `true`
# forces the selectable behavior on touch too; `false` stays inert
# everywhere. An inert-but-LINKED RichLabel keeps click-only sense: a
# tap opens the link, a moved-too-much drag never clicks.

require "spec"
require "../src/egui"

US_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 300.0))
US_TIME = [0.0]

# One frame: a 150-px scroll viewport with `rows` labels (auto
# selectability unless `forced`), the raw events, a advancing clock.
private def us_frame(ctx : Egui::Context,
                     events : Array(Egui::Event) = [] of Egui::Event,
                     forced : Bool? = nil) : Nil
  US_TIME[0] += 0.016
  time = US_TIME[0]
  ctx.begin_frame(Egui::RawInput.new(US_SCREEN, events, time))
  ui = Egui::Ui.new(ctx, Egui::Id.from("spec"), US_SCREEN)
  Egui::ScrollArea.new(max_height: 150.0)
    .content { |area|
      40.times do |i|
        if forced.nil?
          area.label("row #{i}")
        else
          area.add(Egui::Label.new("row #{i}", userselect: forced))
        end
      end
    }.ui(ui)
  ctx.end_frame
end

# The scroll viewport's current vertical offset.
private def us_offset(ctx : Egui::Context) : Float64
  ctx.memory.scroll_rects.each_key
    .max_of { |k| ctx.memory.data.get_vec2(k, Egui::Vec2.zero).y }
end

# A press + N move frames with a pointer of the given kind: a drag
# from (20, 60) upward by 12 px per frame.
private def us_drag(ctx : Egui::Context, touch : Bool, frames = 4,
                    forced : Bool? = nil) : Nil
  us_frame(ctx, [Egui::Event.pointer_pressed(
    Egui::Pos2.new(20.0, 60.0), from_touch: touch)], forced)
  (1..frames).each do |i|
    us_frame(ctx, [Egui::Event.pointer_moved(
      Egui::Pos2.new(20.0, 60.0 - 12.0 * i), from_touch: touch)], forced)
  end
end

describe "userselect auto (tri-state)" do
  it "a mouse drag over labels selects, and does not scroll" do
    ctx = Egui::Context.new
    2.times { us_frame(ctx) }
    us_drag(ctx, touch: false)
    ctx.text_selection.any_selection?.should be_true
    us_offset(ctx).should be < 0.5
  end

  it "a finger drag over labels scrolls, and selects nothing" do
    ctx = Egui::Context.new
    # Warm up with the finger already down-mode: the press frame's
    # hit-test uses the PREVIOUS frame's senses, so the labels must be
    # inert one frame before the press lands.
    2.times do
      us_frame(ctx, [Egui::Event.pointer_moved(
        Egui::Pos2.new(20.0, 60.0), from_touch: true)])
    end
    us_drag(ctx, touch: true)
    ctx.text_selection.any_selection?.should be_false
    us_offset(ctx).should be > 10.0
  end

  it "userselect: true keeps finger selection (the explicit opt-in)" do
    ctx = Egui::Context.new
    2.times do
      us_frame(ctx, [Egui::Event.pointer_moved(
        Egui::Pos2.new(20.0, 60.0), from_touch: true)], forced: true)
    end
    us_drag(ctx, touch: true, forced: true)
    ctx.text_selection.any_selection?.should be_true
    us_offset(ctx).should be < 0.5
  end

  it "userselect: false stays inert with a mouse too" do
    ctx = Egui::Context.new
    2.times { us_frame(ctx, forced: false) }
    us_drag(ctx, touch: false)
    ctx.text_selection.any_selection?.should be_false
  end
end

# Link behavior on the inert paths: an inert-but-linked RichLabel
# senses click only — the tap still opens the link, the drag (a scroll
# on touch) never clicks.
private def link_frame(ctx : Egui::Context,
                       events : Array(Egui::Event) = [] of Egui::Event,
                       opened : Array(String) = [] of String,
                       userselect : Bool? = nil) : Egui::Rect
  US_TIME[0] += 0.016
  time = US_TIME[0]
  ctx.begin_frame(Egui::RawInput.new(US_SCREEN, events, time))
  ui = Egui::Ui.new(ctx, Egui::Id.from("spec"), US_SCREEN)
  label = Egui::RichLabel.new("[tap me](https://egui.cr/x)",
    userselect: userselect)
  label.link_handler = ->(url : String) { opened << url }
  rect = ui.add(label).rect
  ctx.end_frame
  rect
end

describe "inert RichLabel links" do
  it "a mouse tap opens the link on the inert (userselect: false) path" do
    ctx = Egui::Context.new
    opened = [] of String
    rect = link_frame(ctx, opened: opened, userselect: false)
    center = rect.center
    2.times do
      link_frame(ctx, [Egui::Event.pointer_moved(center)], opened,
        userselect: false)
    end
    link_frame(ctx, [Egui::Event.pointer_pressed(center)], opened,
      userselect: false)
    link_frame(ctx, [Egui::Event.pointer_released(center)], opened,
      userselect: false)
    opened.should eq(["https://egui.cr/x"])
  end

  it "a touch tap opens the link on the auto-inert path" do
    ctx = Egui::Context.new
    opened = [] of String
    rect = link_frame(ctx, opened: opened)
    center = rect.center
    2.times do
      link_frame(ctx, [Egui::Event.pointer_moved(center, from_touch: true)],
        opened)
    end
    link_frame(ctx, [Egui::Event.pointer_pressed(center, from_touch: true)],
      opened)
    link_frame(ctx, [Egui::Event.pointer_released(center, from_touch: true)],
      opened)
    opened.should eq(["https://egui.cr/x"])
  end
end
