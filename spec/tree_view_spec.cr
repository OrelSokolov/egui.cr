# TreeView specs: branch open state and the keyboard cursor are system
# state (Memory, keyed by node path ids), clicks focus the tree and
# move the cursor, the navigation keys walk the cursor while focused
# (Enter/Space activate), expand_all/collapse_all sweep the branches,
# row icons shift the label right, and the wheel PIXEL-SCROLLS the
# internal viewport when the rows overflow it (a fitting tree never
# claims the wheel) — the cursor is keyboard-only. The default mode's
# dashed ring MARKS the future active element (activation only on
# Enter/Space/click), :immediate activates the row the cursor lands on
# at once (blue, no ring).

require "spec"
require "../src/egui"

TREE_SPEC_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 600.0))

private def tree_frame(ctx : Egui::Context, events : Array(Egui::Event),
                       time : Float64, mode : Symbol = :default,
                       &block : Egui::TreeView ->) : Nil
  raw = Egui::RawInput.new(TREE_SPEC_SCREEN, events, time)
  ctx.begin_frame(raw)
  ctx.central_panel do |ui|
    ui.tree_view("t", scroll_mode: mode, &block)
  end
  ctx.end_frame
end

private def text_pos(ctx : Egui::Context, text : String) : Egui::Pos2?
  ctx.painter.commands.each do |cmd|
    next unless cmd.is_a?(Egui::TextCmd) && cmd.text == text
    return cmd.pos
  end
  nil
end

# A flat three-leaf tree with a click-recording selection.
private def flat_tree(t : Egui::TreeView, sel : Array(String)) : Nil
  t.leaf("a", sel[0] == "a") { sel[0] = "a" }
  t.leaf("b", sel[0] == "b") { sel[0] = "b" }
  t.leaf("c", sel[0] == "c") { sel[0] = "c" }
end

# A nested tree: an open branch over two leaves, one root-level leaf.
private def nested_tree(t : Egui::TreeView, sel : Array(String)) : Nil
  t.node("src", default_open: true) do |sub|
    sub.leaf("one", sel[0] == "one") { sel[0] = "one" }
    sub.leaf("two", sel[0] == "two") { sel[0] = "two" }
  end
  t.leaf("top", sel[0] == "top") { sel[0] = "top" }
end

# 60 rows overflow the 600px screen: the tree owns the wheel and the
# viewport follows the cursor. Each leaf records its activation.
private def tall_tree(t : Egui::TreeView, sel : Array(String)? = nil) : Nil
  (1..60).each do |i|
    selected = sel ? sel[0] == "row#{i}" : false
    t.leaf("row#{i}", selected) do
      sel[0] = "row#{i}" if sel
    end
  end
end

# The tree's system cells, for direct assertions.
private def tree_scroll_id : Egui::Id
  Egui::Id.from("tree/t").child(Egui::TreeView::SCROLL_SALT)
end

private def tree_cursor_hex(ctx : Egui::Context) : String
  cell = Egui::Id.from("tree/t").child(Egui::TreeView::CURSOR_SALT)
  ctx.memory.data.get_string(cell, "")
end

private def row_hex(row : String) : String
  Egui::Id.from("tree/t").child(Egui::Id.from(row).value).value.to_s(16)
end

# The dashed cursor ring's current rect (nil = none painted).
private def dashed_ring(ctx : Egui::Context) : Egui::Rect?
  ctx.painter.commands.select(Egui::RectCmd)
    .find(&.stroke_style.==(:dashed)).try(&.rect)
end

describe Egui::TreeView do
  it "toggles a branch through a click and keeps it in Memory" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016) { |t| nested_tree(t, sel) }
    text_pos(ctx, "one").should_not be_nil # default_open

    pos = text_pos(ctx, "src").not_nil!
    tree_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.032) { |t| nested_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.pointer_released(pos)], 0.048) { |t| nested_tree(t, sel) }
    text_pos(ctx, "one").should be_nil # closed

    tree_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.064) { |t| nested_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.pointer_released(pos)], 0.080) { |t| nested_tree(t, sel) }
    text_pos(ctx, "one").should_not be_nil # reopened
  end

  it "clicks a leaf, focuses the tree and walks the cursor with keys" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016) { |t| flat_tree(t, sel) }

    pos = text_pos(ctx, "a").not_nil!
    tree_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.032) { |t| flat_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.pointer_released(pos)], 0.048) { |t| flat_tree(t, sel) }
    sel[0].should eq("a")

    # One idle frame lets the focus request land, then walk: Down moves
    # the cursor (no activation yet), Enter activates.
    tree_frame(ctx, [] of Egui::Event, 0.064) { |t| flat_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.080) { |t| flat_tree(t, sel) }
    sel[0].should eq("a") # cursor moved, leaf not activated

    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.096) { |t| flat_tree(t, sel) }
    sel[0].should eq("b")

    # End jumps to the last row; Space activates it too.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::End)], 0.112) { |t| flat_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Space)], 0.128) { |t| flat_tree(t, sel) }
    sel[0].should eq("c")

    # Home jumps back to the first row; Up from there stays put.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Home)], 0.144) { |t| flat_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Up)], 0.160) { |t| flat_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.176) { |t| flat_tree(t, sel) }
    sel[0].should eq("a")
  end

  it "Left closes an open branch, Right reopens it, Left on a leaf jumps to the parent" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016) { |t| nested_tree(t, sel) }

    # Click the first leaf (cursor = "one", tree focused).
    pos = text_pos(ctx, "one").not_nil!
    tree_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.032) { |t| nested_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.pointer_released(pos)], 0.048) { |t| nested_tree(t, sel) }
    sel[0].should eq("one")
    tree_frame(ctx, [] of Egui::Event, 0.064) { |t| nested_tree(t, sel) }

    # Left on a LEAF jumps the cursor to the parent node (branch stays
    # open); Enter then toggles the node closed.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Left)], 0.080) { |t| nested_tree(t, sel) }
    text_pos(ctx, "two").should_not be_nil # still open
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.096) { |t| nested_tree(t, sel) }
    text_pos(ctx, "two").should be_nil # closed

    # Right reopens it.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Right)], 0.112) { |t| nested_tree(t, sel) }
    text_pos(ctx, "two").should_not be_nil

    # Up walks to the node row; Left CLOSES the open branch directly.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Up)], 0.128) { |t| nested_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Left)], 0.144) { |t| nested_tree(t, sel) }
    text_pos(ctx, "two").should be_nil
  end

  it "expand_all cascades into closed branches in one frame" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016) do |t|
      t.expand_all
      t.node("a") do |sub|
        sub.node("b") do |inner|
          inner.leaf("deep") { sel[0] = "deep" }
        end
      end
    end
    # No clicks: expand_all opened "a", whose children rendered and saw
    # the same flag — "deep" is visible on the very first frame.
    text_pos(ctx, "deep").should_not be_nil
  end

  it "collapse_all closes default-open branches" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016) do |t|
      t.collapse_all
      nested_tree(t, sel)
    end
    text_pos(ctx, "one").should be_nil
    text_pos(ctx, "src").should_not be_nil
  end

  it "shifts the label right for rows with an icon" do
    ctx = Egui::Context.new
    tree_frame(ctx, [] of Egui::Event, 0.016) do |t|
      t.leaf("plain") { }
      t.leaf("marked", icon: Egui::Icon.from_file(:lucide, :file_text)) { }
    end
    plain = text_pos(ctx, "plain").not_nil!
    marked = text_pos(ctx, "marked").not_nil!
    (marked.x - plain.x).should be >= 15.0
  end

  it "pixel-scrolls with the mouse wheel when the rows overflow" do
    ctx = Egui::Context.new
    tree_frame(ctx, [] of Egui::Event, 0.016) { |t| tall_tree(t) }
    tree_frame(ctx, [] of Egui::Event, 0.032) { |t| tall_tree(t) }
    pos = text_pos(ctx, "row1").not_nil!
    # Settle the pointer over the tree, then two notches down: the
    # viewport pixel-scrolls (scroll_speed px per notch) and the wheel
    # never touches the keyboard cursor (there is none yet).
    tree_frame(ctx, [Egui::Event.pointer_moved(pos)], 0.048) { |t| tall_tree(t) }
    tree_frame(ctx, [Egui::Event.pointer_moved(pos),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 2.0))], 0.064) { |t| tall_tree(t) }
    ctx.memory.data.get_vec2(tree_scroll_id, Egui::Vec2.zero).y
      .should be > 0.0
    tree_cursor_hex(ctx).should eq("")
    # A notch up scrolls back.
    tree_frame(ctx, [Egui::Event.pointer_moved(pos),
      Egui::Event.scroll(Egui::Vec2.new(0.0, -1.0))], 0.080) { |t| tall_tree(t) }
    ctx.memory.data.get_vec2(tree_scroll_id, Egui::Vec2.zero).y
      .should be > 0.0
    tree_cursor_hex(ctx).should eq("")
  end

  it "does not claim the wheel when the rows fit the viewport" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016) { |t| flat_tree(t, sel) }
    tree_frame(ctx, [] of Egui::Event, 0.032) { |t| flat_tree(t, sel) }
    pos = text_pos(ctx, "a").not_nil!
    tree_frame(ctx, [Egui::Event.pointer_moved(pos),
      Egui::Event.scroll(Egui::Vec2.new(0.0, 5.0))], 0.048) { |t| flat_tree(t, sel) }
    # A fitting tree chains the wheel: no sink, no offset movement.
    ctx.memory.data.get_vec2(tree_scroll_id, Egui::Vec2.zero).y
      .should eq(0.0)
  end

  it "activates the leaf instantly with no ring in :immediate mode" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016, :immediate) { |t| tall_tree(t, sel) }
    pos = text_pos(ctx, "row1").not_nil!
    # Click row1: it ACTIVATES at once — it turns selected (blue) via
    # its click handler, no dashed ring anywhere.
    tree_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.032,
      :immediate) { |t| tall_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.pointer_released(pos)], 0.048,
      :immediate) { |t| tall_tree(t, sel) }
    sel[0].should eq("row1")
    dashed_ring(ctx).should be_nil
    tree_cursor_hex(ctx).should eq(row_hex("row1"))
    # The Down key activates just the same.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.080,
      :immediate) { |t| tall_tree(t, sel) }
    sel[0].should eq("row2")
    # End jumps AND activates the last row in one go; the reveal snaps
    # the viewport to it in the same frame.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::End)], 0.096,
      :immediate) { |t| tall_tree(t, sel) }
    sel[0].should eq("row60")
    tree_frame(ctx, [] of Egui::Event, 0.112, :immediate) { |t| tall_tree(t, sel) }
    text_pos(ctx, "row60").not_nil!.y.should be < TREE_SPEC_SCREEN.height
  end

  it "marks the future active element with the dashed ring in the default mode" do
    ctx = Egui::Context.new
    sel = ["none"]
    tree_frame(ctx, [] of Egui::Event, 0.016, :default) { |t| tall_tree(t, sel) }
    pos = text_pos(ctx, "row1").not_nil!
    # Click row1: the cursor lands on it and the tree gains focus (the
    # dashed ring shows from the next frame, when the focus lands).
    tree_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.032,
      :default) { |t| tall_tree(t, sel) }
    tree_frame(ctx, [Egui::Event.pointer_released(pos)], 0.048,
      :default) { |t| tall_tree(t, sel) }
    tree_cursor_hex(ctx).should eq(row_hex("row1"))
    tree_frame(ctx, [] of Egui::Event, 0.064, :default) { |t| tall_tree(t, sel) }
    dashed_ring(ctx).should_not be_nil
    # Down moves the cursor — the ring glides, nothing activates, ever,
    # on its own: the ring only marks the FUTURE active element.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Down)], 0.080,
      :default) { |t| tall_tree(t, sel) }
    tree_cursor_hex(ctx).should eq(row_hex("row2"))
    12.times do |i|
      tree_frame(ctx, [] of Egui::Event, 0.096 + i * 0.016,
        :default) { |t| tall_tree(t, sel) }
    end
    sel[0].should eq("row1") # still only the click confirmed
    # Enter confirms: the ring's row becomes the active (selected) one.
    tree_frame(ctx, [Egui::Event.key_pressed(Egui::KeyCode::Enter)], 0.288,
      :default) { |t| tall_tree(t, sel) }
    sel[0].should eq("row2")
  end
end
