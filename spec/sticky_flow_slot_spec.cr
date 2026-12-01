# `position: sticky` + Flex: a bottom-sticky flex item (the mockup
# converter's `.bottombar { margin-top: auto }` footer as a DIRECT
# child of the page's flex column) reserves a NATURAL flow slot. The
# painted rect rides the scroll shift (pinned into the viewport), but
# the scroll content height must include the slot — otherwise the
# scroller stops at the slot's TOP, the footer never settles after
# the content, and the last rows stay hidden behind it forever.
#
# Repro: tall item + sticky footer in a flex column inside a
# ScrollArea → content height = tall + footer (not just tall).

require "spec"
require "../src/egui"

SFS_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(300.0, 300.0))
SFS_ID = Egui::Id.from("sfs-spec")

private def sfs_frame(ctx : Egui::Context, time : Float64) : Nil
  ctx.begin_frame(Egui::RawInput.new(SFS_SCREEN, [] of Egui::Event, time))
  ui = Egui::Ui.new(ctx, Egui::Id.from("spec"), SFS_SCREEN)
  Egui::ScrollArea.new(max_height: 200.0, id: SFS_ID)
    .content { |area|
      area.flex(direction: :column) do |f|
        f.child do |cell|
          cell.box(:column, width: 100.0, height: 400.0) { |b| b.label("tall") }
        end
        f.child(margin_main_start_auto: true) do |cell|
          cell.box(:row, position: :sticky, bottom: "0",
            height: 40.0) { |b| b.button("footer") }
        end
      end
    }.ui(ui)
  ctx.end_frame
end

describe "sticky flex item flow slot" do
  it "the scroll content height includes the sticky footer's slot" do
    ctx = Egui::Context.new
    # two frames: the sticky shift settles after the first (the
    # footer's natural height is remembered under its id)
    3.times { |i| sfs_frame(ctx, 0.016 * (i + 1)) }
    content = ctx.memory.data.get_vec2(SFS_ID.child(0), Egui::Vec2.zero)
    # 400 tall + 40 footer (+ the flex container's trailing item
    # spacing) — the footer's slot extends the content; pre-fix this
    # read exactly 400.0 (the shifted paint never reached below the
    # tall item's bottom, the slot's height was lost).
    content.y.should be_close(447.5, 1.0)
  end
end
