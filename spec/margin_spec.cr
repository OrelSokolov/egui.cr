require "spec"
require "../src/egui"

# CSS margin on flow items (Label via the "label" class chain, Ui#box
# via its style_class chain): the leading side shifts the flow cursor
# COLLAPSING with the previous sibling's trailing margin (CSS `max`
# sibling semantics — never a stack with the default item_spacing
# gap), the trailing side feeds the next sibling's gap, `margin.left`
# indents a label in a vertical flow. See Ui#reserve_flow_margin and
# plans/todo/implement_margin.md.

MARGIN_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(900.0, 2000.0))

def margin_frame(ctx : Egui::Context, &app : Egui::Context ->)
  raw = Egui::RawInput.new(MARGIN_SCREEN, [] of Egui::Event, 0.016)
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

describe "CSS margin on flow items" do
  it "default gap without margins stays item_spacing (backward compat)" do
    ctx = Egui::Context.new
    top = bottom = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        top = ui.label("AAA").rect
        bottom = ui.label("BBB").rect
      end
    end
    gap = bottom.not_nil!.min.y - top.not_nil!.max.y
    gap.should be_close(ctx.style.spacing.item_spacing.y, 0.01)
  end

  it "margin.bottom on the first label widens the gap to the margin (not margin + item_spacing)" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"margin.bottom" => 20.0})
    top = bottom = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        top = ui.label("AAA").rect
        bottom = ui.label("BBB").rect
      end
    end
    gap = bottom.not_nil!.min.y - top.not_nil!.max.y
    gap.should be_close(20.0, 0.01)
  end

  it "adjacent margins collapse (max), like CSS siblings" do
    # Both labels carry margin 4 (scalar shorthand): the gap between
    # them is max(4, 4) = 4 — WebKit's collapsed ul/li spacing.
    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"margin" => 4.0})
    top = bottom = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        top = ui.label("AAA").rect
        bottom = ui.label("BBB").rect
      end
    end
    gap = bottom.not_nil!.min.y - top.not_nil!.max.y
    gap.should be_close(4.0, 0.01)
  end

  it "margin.top on the first label applies fully from the content top" do
    bare_ctx = Egui::Context.new
    bare = nil
    margin_frame(bare_ctx) do |c|
      c.central_panel do |ui|
        bare = ui.label("AAA").rect
      end
    end

    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"margin.top" => 30.0})
    top = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        top = ui.label("AAA").rect
      end
    end
    # First item: no default gap was ever applied before it — the
    # leading margin is the full 30, not 30 - item_spacing.
    (top.not_nil!.min.y - bare.not_nil!.min.y).should eq(30.0)
  end

  it "margin.left indents the label text in a vertical flow" do
    ctx = Egui::Context.new
    plain = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        plain = ui.label("AAA").rect
      end
    end

    ctx2 = Egui::Context.new
    ctx2.stylesheet.rule("label", Egui::StyleVars{"margin.left" => 16.0})
    shifted = nil
    margin_frame(ctx2) do |c|
      c.central_panel do |ui|
        shifted = ui.label("AAA").rect
      end
    end
    # The margin is flow space OUTSIDE the rect: the rect still starts
    # at the region's left; the text content is indented inside it.
    plain.not_nil!.min.x.should eq(shifted.not_nil!.min.x)
  end

  it "margin.left sums into the inline gap in a horizontal row" do
    ctx = Egui::Context.new
    first = second = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.horizontal(wrap: false) do |row|
          first = row.label("AAA").rect
          second = row.label("BBB").rect
        end
      end
    end
    gap_bare = second.not_nil!.min.x - first.not_nil!.max.x
    gap_bare.should be_close(ctx.style.spacing.item_spacing.x, 0.01)

    ctx2 = Egui::Context.new
    ctx2.stylesheet.rule("indented.label", Egui::StyleVars{"margin.left" => 10.0})
    f2 = s2 = nil
    margin_frame(ctx2) do |c|
      c.central_panel do |ui|
        ui.horizontal(wrap: false) do |row|
          f2 = row.label("AAA").rect
          row.with_style_scope("indented") { |s| s2 = s.label("BBB").rect }
        end
      end
    end
    # CSS flex/inline: the inline gap is the SUM of the adjacent
    # margins — 0 (none) + 10 — replacing the default item_spacing.x.
    gap = s2.not_nil!.min.x - f2.not_nil!.max.x
    gap.should be_close(10.0, 0.01)
  end

  it "box margin.top moves the box down by the margin (collapsed, not stacked)" do
    bare_ctx = Egui::Context.new
    bare_label = bare_box = nil
    margin_frame(bare_ctx) do |c|
      c.central_panel do |ui|
        bare_label = ui.label("AAA").rect
        bare_box = ui.box(style_class: "padded") { |b| b.label("BOX") }
      end
    end
    gap_bare = bare_box.not_nil!.min.y - bare_label.not_nil!.max.y
    gap_bare.should be_close(bare_ctx.style.spacing.item_spacing.y, 0.01)

    ctx = Egui::Context.new
    ctx.stylesheet.rule("padded", Egui::StyleVars{"margin.top" => 14.0})
    label = box = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        label = ui.label("AAA").rect
        box = ui.box(style_class: "padded") { |b| b.label("BOX") }
      end
    end
    gap = box.not_nil!.min.y - label.not_nil!.max.y
    gap.should be_close(14.0, 0.01)
    gap.should_not eq(gap_bare)
  end

  it "box scalar margin shorthand sets all flow sides" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("padded", Egui::StyleVars{"margin" => 18.0})
    label = box = below = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        label = ui.label("AAA").rect
        box = ui.box(style_class: "padded") { |b| b.label("BOX") }
        below = ui.label("BBB").rect
      end
    end
    # Leading: 18 above the box; trailing: 18 below it (the "BBB"
    # label's gap collapses to the box's margin.bottom).
    (box.not_nil!.min.y - label.not_nil!.max.y).should be_close(18.0, 0.01)
    (below.not_nil!.min.y - box.not_nil!.max.y).should be_close(18.0, 0.01)
  end

  it "a label after a margined box gets the collapsed gap (cross-widget)" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("padded", Egui::StyleVars{"margin.bottom" => 25.0})
    box = label = nil
    margin_frame(ctx) do |c|
      c.central_panel do |ui|
        box = ui.box(style_class: "padded") { |b| b.label("BOX") }
        label = ui.label("BBB").rect
      end
    end
    # The label (a plain allocate_space widget) still sees the box's
    # trailing margin: 25, not the default 6.
    (label.not_nil!.min.y - box.not_nil!.max.y).should be_close(25.0, 0.01)
  end
end
