# Flexbox specs (Ui#flex / Egui::Flex) — the full CSS algorithm over a
# deterministic container: a `position: fixed` box stretched over the
# viewport (all four offsets) has the definite region (0,0,800,600) and
# margin zero, so every slot lands at computable coordinates. Geometry
# is asserted on the FIRST frame — the two-pass measure makes flex
# exact immediately (no Grid-style one-frame settle).

require "spec"
require "../src/egui"

FLEX_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

# A flex item of an exact natural size; records its slot (the child
# Ui's max_rect) once per REAL pass — the `measuring?` guard doubles
# as the assertion that the measure pass stays invisible to app code.
class FlexItem
  include Egui::Widget

  def initialize(@size : Egui::Vec2, @slots : Array(Egui::Rect)? = nil)
  end

  def ui(ui : Egui::Ui) : Egui::Response
    rect = ui.allocate_space(@size)
    @slots.try &.push(ui.max_rect) unless ui.measuring?
    Egui::Response.container(ui.ctx, ui.id, rect)
  end
end

# A flex item whose content cannot reflow — the Button idiom: records
# its desired size as the CSS §4.5 automatic minimum (Ui#
# record_flex_item_min), so the distribution must floor the shrink at
# it instead of squeezing the item below its content.
class MinFloorItem < FlexItem
  def ui(ui : Egui::Ui) : Egui::Response
    ui.record_flex_item_min(@size)
    super
  end
end

def flex_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event,
               &app : Egui::Context ->)
  ctx.begin_frame(Egui::RawInput.new(FLEX_SCREEN, events, 0.016))
  yield ctx
  ctx.end_frame
end

# Element-wise close comparison for arrays of expected slot extents.
def expect_close(actual : Array(Float64), expected : Array(Float64),
                 tol = 0.5) : Nil
  actual.size.should eq expected.size
  actual.zip(expected).each do |(a, e)|
    a.should be_close(e, tol)
  end
end

def slot_lefts(slots : Array(Egui::Rect)) : Array(Float64)
  slots.map(&.left)
end

def slot_tops(slots : Array(Egui::Rect)) : Array(Float64)
  slots.map(&.top)
end

def slot_widths(slots : Array(Egui::Rect)) : Array(Float64)
  slots.map(&.width)
end

def slot_heights(slots : Array(Egui::Rect)) : Array(Float64)
  slots.map(&.height)
end

# Run one frame of `ui.flex(**opts)` over the fixed 800×600 region and
# return the children's slots.
def flex_slots(**opts, &build : Egui::Flex, Array(Egui::Rect) ->)
  ctx = Egui::Context.new
  slots = [] of Egui::Rect
  flex_frame(ctx) do |c|
    c.window("w") do |ui|
      ui.flex(**opts, position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
        margin: Egui::Vec2.zero) { |f| build.call(f, slots) }
    end
  end
  slots
end

def three_items(f : Egui::Flex, slots : Array(Egui::Rect))
  3.times { f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), slots)) }
end

# `level` nested ui.flex containers, `leaf` innermost — the
# exponential-blowup guard spec drives this.
def nest_flex(ui : Egui::Ui, level : Int32, &leaf : Egui::Ui ->) : Nil
  if level == 0
    leaf.call(ui)
    return
  end
  ui.flex do |f|
    f.child { |c2| nest_flex(c2, level - 1, &leaf) }
  end
end

describe "Ui#flex" do
  it "is exact on the first frame (no settle)" do
    slots = flex_slots { |f, s| three_items(f, s) }
    slots.size.should eq 3
    expect_close(slot_lefts(slots), [0.0, 40.0, 80.0])
  end

  describe "justify-content" do
    it "start packs from the main start" do
      slots = flex_slots { |f, s| three_items(f, s) }
      expect_close(slot_lefts(slots), [0.0, 40.0, 80.0], 0.5)
    end

    it "center" do
      slots = flex_slots(justify: :center) { |f, s| three_items(f, s) }
      # free = 800-120 = 680 → first offset 340
      expect_close(slot_lefts(slots), [340.0, 380.0, 420.0], 0.5)
    end

    it "end" do
      slots = flex_slots(justify: :end) { |f, s| three_items(f, s) }
      expect_close(slot_lefts(slots), [680.0, 720.0, 760.0], 0.5)
    end

    it "space-between" do
      slots = flex_slots(justify: :space_between) { |f, s| three_items(f, s) }
      expect_close(slot_lefts(slots), [0.0, 380.0, 760.0], 0.5)
    end

    it "space-around" do
      slots = flex_slots(justify: :space_around) { |f, s| three_items(f, s) }
      # 680/3 per item around: first at 680/6, then +180 apart… spacing
      # = 680/3 between adjacent items, 680/6 at the ends.
      expect_close(slot_lefts(slots),
        [680.0 / 6, 40.0 + 680.0 / 2, 80.0 + 680.0 * 5 / 6])
    end

    it "space-evenly" do
      slots = flex_slots(justify: :space_evenly) { |f, s| three_items(f, s) }
      expect_close(slot_lefts(slots), [170.0, 380.0, 590.0], 0.5)
    end
  end

  it "row-reverse mirrors the main axis" do
    slots = flex_slots(direction: :row_reverse) { |f, s| three_items(f, s) }
    expect_close(slot_lefts(slots), [760.0, 720.0, 680.0], 0.5)
  end

  describe "flex-direction column" do
    it "justify end stacks from the bottom of a definite height" do
      slots = flex_slots(direction: :column, justify: :end) { |f, s| three_items(f, s) }
      expect_close(slot_tops(slots), [540.0, 560.0, 580.0], 0.5)
    end

    it "column-reverse mirrors the main axis" do
      slots = flex_slots(direction: :column_reverse) { |f, s| three_items(f, s) }
      expect_close(slot_tops(slots), [580.0, 560.0, 540.0], 0.5)
    end
  end

  describe "main-axis auto margins" do
    it "margin-top: auto pins the item to the column's bottom" do
      # The sticky-footer pattern: `.bottombar { margin-top: auto }`
      # absorbs all free space above itself.
      slots = flex_slots(direction: :column) { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
        f.child(margin_main_start_auto: true) do |cell|
          cell.add(FlexItem.new(Egui::Vec2.new(40.0, 30.0), s))
        end
      }
      expect_close(slot_tops(slots), [0.0, 570.0], 0.5)
      slots[1].bottom.should be_close(600.0, 0.5)
    end

    it "margin-left: auto pushes the item to the row's end" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s),
          margin_main_start_auto: true)
      }
      slots[1].right.should be_close(800.0, 0.5)
      slots[0].left.should be_close(0.0, 0.5)
    end

    it "an end auto margin pushes the items after it" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s),
          margin_main_end_auto: true)
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
      }
      # 40 + auto-margin 720 = the second item hugs the right edge
      expect_close(slot_lefts(slots), [0.0, 760.0], 0.5)
    end
  end

  describe "grid columns" do
    it "items measure at TRACK width — aspect-ratio thumbs square" do
      ctx = Egui::Context.new
      ctx.stylesheet.rule("thumb", Egui::StyleVars{"aspect_ratio" => 1.0})
      slots = [] of Egui::Rect
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
            margin: Egui::Vec2.zero, columns: 3) do |f|
            3.times do
              f.child do |cell|
                r = cell.box(:column, style_class: "thumb") { |b| b.label("x") }
                slots << r unless cell.measuring?
              end
            end
          end
        end
      end
      # 3 equal 1fr tracks of 800; a width-auto block with
      # aspect-ratio: 1/1 fills its track square.
      expect_close(slot_widths(slots), [266.7, 266.7, 266.7], 1.0)
      expect_close(slot_heights(slots), [266.7, 266.7, 266.7], 1.0)
    end
  end

  describe "flex-grow / flex-shrink / basis" do
    it "grow divides free space by the factors (explicit basis 0)" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s), grow: 1, basis: 0.0)
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s), grow: 3, basis: 0.0)
      }
      expect_close(slot_widths(slots), [200.0, 600.0], 0.5)
    end

    it "an auto basis grows past the natural size like CSS flex: 1" do
      slots = flex_slots { |f, s|
        2.times { f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s), grow: 1) }
      }
      # CSS: auto-basis items start at 40 and share the free space
      # 800 - 80 = 720 equally → 40 + 360 each.
      expect_close(slot_widths(slots), [400.0, 400.0], 0.5)
    end

    it "shrink takes overflow proportionally to shrink × size" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(20.0, 20.0), s), basis: 500.0)
        f.add(FlexItem.new(Egui::Vec2.new(20.0, 20.0), s), basis: 500.0)
      }
      expect_close(slot_widths(slots), [400.0, 400.0], 0.5)
    end

    it "percentage basis resolves against the definite main axis" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(20.0, 20.0), s), basis: "50%")
        f.add(FlexItem.new(Egui::Vec2.new(20.0, 20.0), s), basis: "25%")
      }
      expect_close(slot_widths(slots), [400.0, 200.0], 0.5)
    end

    it "an explicit min_main floors the shrink (CSS §9.9 step 4)" do
      # 700 + 200 = 900 vs the 800 container: without a floor the cut
      # is proportional (77.8 / 22.2); the first item's min 650 keeps
      # it at 650 and the line OVERFLOWS instead of sinking below.
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s),
          basis: 700.0, min_main: 650.0)
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s), basis: 200.0)
      }
      slots[0].width.should be_close 650.0, 0.5
      slots[1].width.should be_close 178.0, 1.0
    end

    it "min_main floors a basis-0 grower's share too" do
      # Three equal growers in 800 → 266.7 each; a min of 300 floors
      # every one — the line overflows, the share never sinks below.
      slots = flex_slots { |f, s|
        3.times do
          f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s),
            grow: 1, basis: 0.0, min_main: 300.0)
        end
      }
      expect_close(slot_widths(slots), [300.0, 300.0, 300.0], 0.5)
    end
  end

  describe "overflow (negative free space)" do
    it "space-between degrades to flex-start — items never overlap" do
      # 3 × 400 (explicit basis, shrink 0) = 1200 vs the 800 container:
      # negative free space must NOT become negative space-between gaps
      # (each item pulled onto its predecessor — the FDC header overlap).
      slots = flex_slots(justify: :space_between) { |f, s|
        3.times do
          f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s),
            basis: 400.0, shrink: 0.0)
        end
      }
      expect_close(slot_lefts(slots), [0.0, 400.0, 800.0], 0.5)
      slots[1].left.should be >= slots[0].right - 0.5
      slots[2].left.should be >= slots[1].right - 0.5
    end

    it "end keeps unsafe alignment — the overflow goes past the start" do
      slots = flex_slots(justify: :end) { |f, s|
        2.times do
          f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s),
            basis: 500.0, shrink: 0.0)
        end
      }
      # 1000 vs 800: end-aligned, the first item overflows the left
      # edge (CSS unsafe alignment), the second hugs the right edge.
      slots[1].right.should be_close 800.0, 0.5
      slots[0].left.should be_close -200.0, 0.5
    end
  end

  # CSS §4.5 — the automatic minimum size of a flex item
  # (`min-width: auto`): a widget that records a content floor
  # (Ui#record_flex_item_min; Button does) never gets a slot smaller
  # than its content — the line overflows (CSS `overflow: visible`)
  # instead of the widget ellipsizing its label.
  describe "automatic minimum size (§4.5)" do
    it "nowrap items keep their recorded floor and the row overflows" do
      slots = flex_slots { |f, s|
        2.times { f.add(MinFloorItem.new(Egui::Vec2.new(500.0, 20.0), s)) }
      }
      # pre-fix behavior was 400/400 (squeezed below content)
      expect_close(slot_widths(slots), [500.0, 500.0], 0.5)
      expect_close(slot_lefts(slots), [0.0, 500.0], 0.5)
    end

    it "a floor smaller than the shrunk share does not bind" do
      slots = flex_slots { |f, s|
        2.times { f.add(MinFloorItem.new(Egui::Vec2.new(20.0, 20.0), s), basis: 500.0) }
      }
      expect_close(slot_widths(slots), [400.0, 400.0], 0.5)
    end

    it "a floored item stops the shrink; reflowing items keep taking it" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(600.0, 20.0), s))
        f.add(MinFloorItem.new(Egui::Vec2.new(300.0, 20.0), s))
      }
      # overflow 100: weight-proportional cuts would give 533.3 /
      # 266.7, the floor pins the second at its 300 content width
      expect_close(slot_widths(slots), [533.3, 300.0], 1.0)
      expect_close(slot_lefts(slots), [0.0, 533.3], 1.0)
    end

    it "a floor above the MEASURED natural restores the content size" do
      # Buttons wider than the whole row: the measure cell clamps the
      # natural to the available width, the floor (recorded
      # pre-allocation, unclamped) is the true content size — the
      # distribution restores it.
      slots = flex_slots { |f, s|
        2.times { f.add(MinFloorItem.new(Egui::Vec2.new(1000.0, 20.0), s)) }
      }
      expect_close(slot_widths(slots), [1000.0, 1000.0], 0.5)
      expect_close(slot_lefts(slots), [0.0, 1000.0], 0.5)
    end

    it "the floor survives the memo across frames (incremental layout)" do
      ctx = Egui::Context.new
      slots = [] of Egui::Rect
      2.times do
        flex_frame(ctx) do |c|
          c.window("w") do |ui|
            ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
              margin: Egui::Vec2.zero) do |f|
              2.times { f.add(MinFloorItem.new(Egui::Vec2.new(500.0, 20.0), slots)) }
            end
          end
        end
      end
      # both real passes record 2 slots; frame 2 reuses the memoized
      # naturals + minimums — the layout must stay identical
      slots.size.should eq 4
      expect_close(slot_widths(slots), [500.0, 500.0, 500.0, 500.0], 0.5)
      expect_close(slot_lefts(slots), [0.0, 500.0, 0.0, 500.0], 0.5)
    end

    it "a real Button keeps its label width in an overflowing row" do
      # The integration case behind the fix: a narrow window's
      # toolbar row squeezed «Рендерить сейчас» into «Рендер…».
      screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
        Egui::Vec2.new(200.0, 600.0))
      # NOTE: the button's natural width is itself viewport-responsive
      # (the theme's mobile media rule thickens the padding under
      # ~700px) — the reference must come from the SAME screen, a
      # single button that fits the row.
      single = [] of Egui::Rect
      ctx0 = Egui::Context.new
      ctx0.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
      ctx0.window("w") do |ui|
        ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
          margin: Egui::Vec2.zero) do |f|
          f.child do |cell|
            r = cell.add(Egui::Button.new("Рендерить сейчас"))
            single << r.rect unless cell.measuring?
          end
        end
      end
      ctx0.end_frame
      natural = single[0].width
      natural.should be > 100.0 # the label actually overflows 200/2

      rects = [] of Egui::Rect
      ctx = Egui::Context.new
      ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
      ctx.window("w") do |ui|
        ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
          margin: Egui::Vec2.zero) do |f|
          2.times do
            f.child do |cell|
              r = cell.add(Egui::Button.new("Рендерить сейчас"))
              rects << r.rect unless cell.measuring?
            end
          end
        end
      end
      ctx.end_frame
      # pre-fix: ~100/100 slots, the label ellipsized to «Рендер…»
      expect_close(slot_widths(rects), [natural, natural], 0.5)
      expect_close(slot_lefts(rects), [0.0, natural], 0.5)
    end
  end

  it "order reorders the visual sequence" do
    slots = flex_slots { |f, s|
      f.add(FlexItem.new(Egui::Vec2.new(30.0, 20.0), s), order: 2)
      f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s), order: 0)
      f.add(FlexItem.new(Egui::Vec2.new(50.0, 20.0), s), order: 1)
    }
    # slots record in RUN order: B (order 0) first, then C (1), A (2).
    expect_close(slot_widths(slots), [40.0, 50.0, 30.0], 0.5)
    expect_close(slot_lefts(slots), [0.0, 40.0, 90.0], 0.5)
  end

  it "gap spaces the main axis" do
    slots = flex_slots(gap: Egui::Vec2.new(10.0, 10.0)) { |f, s|
      three_items(f, s)
    }
    expect_close(slot_lefts(slots), [0.0, 50.0, 100.0], 0.5)
  end

  describe "flex-wrap" do
    it "wraps onto a new line when the main axis overflows" do
      slots = flex_slots(wrap: :wrap, align_content: :start) { |f, s|
        3.times { f.add(FlexItem.new(Egui::Vec2.new(300.0, 20.0), s)) }
      }
      slots[0].top.should be_close 0.0, 0.5
      slots[1].top.should be_close 0.0, 0.5
      slots[2].top.should be_close 20.0, 0.5 # line 2
    end

    it "wrap-reverse stacks the lines bottom-up" do
      slots = flex_slots(wrap: :wrap_reverse, align_content: :start) { |f, s|
        3.times { f.add(FlexItem.new(Egui::Vec2.new(300.0, 20.0), s)) }
      }
      # line 1 mirrors to the bottom of the definite cross axis
      slots[0].top.should be_close 580.0, 0.5
      slots[2].top.should be_close 560.0, 0.5
    end

    it "align-content space-between pushes the lines apart" do
      slots = flex_slots(wrap: :wrap, align_content: :space_between) { |f, s|
        3.times { f.add(FlexItem.new(Egui::Vec2.new(300.0, 20.0), s)) }
      }
      slots[0].top.should be_close 0.0, 0.5
      slots[2].top.should be_close 580.0, 0.5
    end
  end

  describe "align-items" do
    # The definite-height harness container stretches a nowrap line
    # onto the full cross size (CSS §9.4, `align-content: stretch`);
    # these tests pin align-ITEMS semantics against the line's natural
    # extent, so they opt out with `align_content: :start`.
    it "stretch gives the child the line's cross extent" do
      slots = flex_slots(align_content: :start) { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 50.0), s))
      }
      slots[0].height.should be_close 50.0, 0.5
    end

    it "a nowrap definite cross stretches the line (CSS §9.4)" do
      slots = flex_slots { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 50.0), s))
      }
      # the 600-tall container: every child's slot stretches to it
      slots[0].height.should be_close 600.0, 0.5
      slots[1].height.should be_close 600.0, 0.5
    end

    it "end bottom-aligns within the line" do
      slots = flex_slots(align: :end, align_content: :start) { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 50.0), s))
      }
      slots[0].top.should be_close 30.0, 0.5
      slots[1].top.should be_close 0.0, 0.5
    end

    it "center centers within the line" do
      slots = flex_slots(align: :center, align_content: :start) { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s))
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 50.0), s))
      }
      slots[0].top.should be_close 15.0, 0.5
    end

    it "align-self overrides the container's align" do
      slots = flex_slots(align: :end, align_content: :start) { |f, s|
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), s), align_self: :start)
        f.add(FlexItem.new(Egui::Vec2.new(40.0, 50.0), s))
      }
      slots[0].top.should be_close 0.0, 0.5
    end
  end

  describe "the measure pass" do
    it "runs child blocks twice but real-pass work once (ui.measuring?)" do
      ctx = Egui::Context.new
      runs = {measured: 0, real: 0, unguarded: 0}
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
            margin: Egui::Vec2.zero) do |f|
            f.child do |c2|
              if c2.measuring?
                runs = {measured: runs[:measured] + 1, real: runs[:real],
                        unguarded: runs[:unguarded]}
              else
                runs = {measured: runs[:measured], real: runs[:real] + 1,
                        unguarded: runs[:unguarded]}
              end
              runs = {measured: runs[:measured], real: runs[:real],
                unguarded: runs[:unguarded] + 1}
              c2.label("x")
            end
          end
        end
      end
      runs[:measured].should eq 1
      runs[:real].should eq 1
      runs[:unguarded].should eq 2 # the documented two-pass contract
    end

    it "nested flexes run their blocks linearly, not 2^depth" do
      # The exponential-blowup regression: a flex rendering inside an
      # ancestor's measure pass must run its subtree ONCE (measure
      # mode), and the real pass reuses the per-frame measure memo —
      # depth-6 nesting must not run the leaf 64 times.
      ctx = Egui::Context.new
      runs = 0
      leaf = ->(c : Egui::Ui) do
        runs += 1
        c.label("x")
      end
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          nest_flex(ui, 6, &leaf)
        end
      end
      runs.should be < 64        # the old 2^depth blow-up
      runs.should be <= 12       # linear in depth (~depth + 1)
    end

    it "a response-gated callback fires exactly once per click" do
      ctx = Egui::Context.new
      clicks = 0
      btn_rect = Egui::Rect.zero
      app = ->(c : Egui::Context) {
        c.window("w") do |ui|
          ui.flex(margin: Egui::Vec2.zero) do |f|
            f.child do |c2|
              resp = c2.button("Go")
              btn_rect = resp.rect
              clicks += 1 if resp.clicked?
            end
          end
        end
      }
      flex_frame(ctx) { |c| app.call(c) } # frame 1: register the button
      center = btn_rect.center
      flex_frame(ctx) { |c| app.call(c) } # frame 2
      # click = press frame, then release frame
      flex_frame(ctx, [Egui::Event.pointer_pressed(center)]) { |c| app.call(c) }
      flex_frame(ctx, [Egui::Event.pointer_released(center)]) { |c| app.call(c) }
      clicks.should eq 1
    end

    it "leaves no paint from the measure pass" do
      ctx = Egui::Context.new
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          ui.flex(margin: Egui::Vec2.zero) do |f|
            f.child { |c2| c2.label("visible") }
          end
        end
      end
      texts = ctx.painter.commands.count do |cmd|
        cmd.is_a?(Egui::TextCmd) && cmd.text.includes?("visible")
      end
      texts.should eq 1
    end
  end

  describe "Ui#box width/height" do
    it "an explicit height makes a column container's main axis definite" do
      # A column flex inside a plain (in-flow) box with height: 200 —
      # the flow height is content-driven otherwise. The slots assert
      # against the flex's returned content rect (the flow origin
      # depends on the window chrome).
      ctx = Egui::Context.new
      slots = [] of Egui::Rect
      outer = Egui::Rect.zero
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          outer = ui.flex(direction: :column, height: 200,
            margin: Egui::Vec2.zero, justify: :end) do |f|
            2.times { f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), slots)) }
          end
        end
      end
      # content hugs the bottom of the 200-tall region: two 20-tall
      # children packed at 160/180 from the top.
      (slots[0].top - outer.top).should be_close 160.0, 0.5
      (slots[1].top - outer.top).should be_close 180.0, 0.5
    end
  end

  describe "ECSS cascade" do
    it "justify-content comes from the class rule" do
      ctx = Egui::Context.new
      ctx.stylesheet.rule("toolbar", Egui::StyleVars{
        "justify-content" => "space-between",
      })
      slots = [] of Egui::Rect
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
            margin: Egui::Vec2.zero, style_class: "toolbar") do |f|
            2.times { f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), slots)) }
          end
        end
      end
      slots[0].left.should be_close 0.0, 0.5
      slots[1].left.should be_close 760.0, 0.5
    end

    it "an explicit argument beats the cascade" do
      ctx = Egui::Context.new
      ctx.stylesheet.rule("toolbar", Egui::StyleVars{
        "justify-content" => "space-between",
      })
      slots = [] of Egui::Rect
      flex_frame(ctx) do |c|
        c.window("w") do |ui|
          ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
            margin: Egui::Vec2.zero, style_class: "toolbar",
            justify: :center) do |f|
            2.times { f.add(FlexItem.new(Egui::Vec2.new(40.0, 20.0), slots)) }
          end
        end
      end
      slots[0].left.should be_close 360.0, 0.5
    end
  end
end

describe "layout at the used size (narrow-slot re-measure)" do
  it "a wrapping grower's real height places the next sibling (not the one-line natural)" do
    # A row [fixed 100 + grower(basis 0%)] inside a 200-wide region,
    # inside a column flex with a sibling below. The grower's measure
    # cell is the full 200 (label on ONE line); its real slot is 92 —
    # the label wraps there. The sibling below must sit under the
    # WRAPPED height, not the one-line natural (the mockup devices
    # page: the button riding onto the card whose badge row wrapped).
    ctx = Egui::Context.new
    below_slots = [] of Egui::Rect
    flex_frame(ctx) do |c|
      c.window("w") do |ui|
        ui.flex(position: :fixed, top: 0, left: 0, width: 200,
          margin: Egui::Vec2.zero, direction: :column, gap: 0) do |col|
          col.child do |row|
            row.flex(direction: :row, gap: 8) do |r|
              r.add(FlexItem.new(Egui::Vec2.new(100.0, 20.0)))
              r.child(grow: 1, basis: "0%") do |cell|
                cell.label("wrap me again and again " * 3, wrap: true)
              end
            end
          end
          col.child do |cell|
            cell.add(FlexItem.new(Egui::Vec2.new(10.0, 10.0), below_slots))
          end
        end
      end
    end
    # one label line is ~15pt; three-plus wrapped lines must push the
    # sibling past the fixed item's 20pt line by a clear margin
    below_slots[0].top.should be > 45.0
  end
end

describe "flex item percentage extents" do
  # CSS: a flex item's containing block is the flex CONTAINER, so the
  # item's own `width: X%` resolves against the container's content
  # width — never against the slot the distribution already sized from
  # that same percentage. A two-part splitbar (`74%` + `26%`) used to
  # compound: the measure pass sized the item at 74% of the container,
  # then the real pass re-resolved 74% against that slot (74% OF 74%),
  # leaving a hole between the parts and shrinking the second.
  # (The item box renders in BOTH passes — like FlexItem — only the
  # recording is gated on `measuring?`.)
  it "an item box's width: X% resolves against the container, not its slot" do
    ctx = Egui::Context.new
    rects = [] of Egui::Rect
    flex_frame(ctx) do |c|
      c.window("w") do |ui|
        ui.flex(direction: :row, position: :fixed, top: 0, right: 0,
          bottom: 0, left: 0, margin: Egui::Vec2.zero) do |f|
          f.child do |cell|
            r = cell.box(:column, width: "74%") { }
            rects << r unless cell.measuring?
          end
          f.child do |cell|
            r = cell.box(:column, width: "26%") { }
            rects << r unless cell.measuring?
          end
        end
      end
    end
    rects.size.should eq 2
    rects[0].width.should be_close 592.0, 0.5 # 74% of 800
    rects[1].width.should be_close 208.0, 0.5 # 26% of 800
    # adjacent parts, no hole: part 2 starts where part 1 ends
    rects[1].left.should be_close rects[0].right, 0.5
  end
end
