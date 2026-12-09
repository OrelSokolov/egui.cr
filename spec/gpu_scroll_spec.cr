# GPU scroll (plans/completed/GPU_SCROLL.md): the ScrollArea
# `texture: true` mode — the bracket carries the whole-content descriptor
# (content_size + generation), the band is the full content (no overscan
# culling: everything is recorded for the offscreen texture), the content
# generation bumps on size drift and stays put on plain scrolling, and the
# no-driver gate keeps the flag inert. The C-side rasterization/splice/quad
# lives in backend/sokol_shim.c and is verified by eye (AGENTS.md) plus
# EGUI_FRAME_DEBUG logging — this spec covers the A-side emission only.

require "spec"
require "../src/egui"
require "../src/egui/exml_scroll"

GS_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(300.0, 300.0))
GS_ID = Egui::Id.from("gs-spec")

# A detached-render-thread stand-in (see composited_scroll_spec).
class GS::FakeDriver < Egui::Driver::Base
  def run : Nil
  end

  def stop : Nil
  end

  def wake : Nil
  end

  def gui_context? : Bool
    false
  end

  def run_on_main(&block : ->) : Nil
  end

  def composited_scroll? : Bool
    true
  end
end

private def gs_with_driver
  old = Egui::Driver::Base.current
  driver = GS::FakeDriver.new
  Egui::Driver::Base.current = driver
  begin
    yield driver
  ensure
    Egui::Driver::Base.current = old
  end
end

GS_TIME = [0.0]

# One frame of a GPU-scroll area with `rows` labeled rows in a 150-px
# viewport. Returns the frame's commands.
private def gs_frame(ctx : Egui::Context, rows : Int32 = 60,
                     offset_y : Float64 = 0.0) : Array(Egui::PaintCmd)
  GS_TIME[0] += 0.016
  # (a local for the clock — `[] of Egui::Event, CONST[0]` in one argument
  # list trips the parser, see composited_scroll_spec)
  time = GS_TIME[0]
  ctx.begin_frame(Egui::RawInput.new(GS_SCREEN, [] of Egui::Event, time))
  ui = Egui::Ui.new(ctx, Egui::Id.from("spec"), GS_SCREEN)
  Egui::ScrollArea.new(max_height: 150.0, id: GS_ID, texture: true)
    .content { |area| rows.times { |i| area.label("gs row #{i}") } }
    .ui(ui)
  ctx.end_frame
end

private def gs_brackets(cmds) : Array(Egui::ScrollBracketCmd)
  cmds.select(Egui::ScrollBracketCmd)
end

describe "gpu scroll" do
  it "emits a texture bracket; first frame carries no content size yet" do
    gs_with_driver do |_drv|
      ctx = Egui::Context.new
      cmds = gs_frame(ctx)
      brs = gs_brackets(cmds)
      brs.size.should eq(2)
      first = brs.first
      first.texture?.should be_true
      first.end?.should be_false
      # no measured content yet — the render thread skips the texture
      # until a real size exists (the translate path presents meanwhile)
      first.content_size.should eq(Egui::Vec2.zero)
      first.generation.should eq(0)
      ctx.painter.scroll_layer_ids.should contain(GS_ID.value)
    end
  end

  it "no driver (legacy/headless): the flag is inert, no bracket" do
    ctx = Egui::Context.new
    cmds = gs_frame(ctx)
    gs_brackets(cmds).should be_empty
    ctx.painter.scroll_layer_ids.should be_empty
  end

  it "steady state: the bracket carries the full content size and the whole content is recorded" do
    gs_with_driver do |_drv|
      ctx = Egui::Context.new
      2.times { gs_frame(ctx) }
      cmds = gs_frame(ctx)
      first = gs_brackets(cmds).first
      first.texture?.should be_true
      # 60 rows at a ~25-px pitch ≈ 1500 px of content — the texture
      # descriptor carries it whole (no overscan band math)
      first.content_size.y.should be > 1000.0
      first.band.y.should be >= first.content_size.y
      # the band is the whole content: nothing is culled below the fold
      text = cmds.select(Egui::TextCmd)
      text.any?(&.text.includes?("gs row 0")).should be_true
      text.any?(&.text.includes?("gs row 59")).should be_true
    end
  end

  it "the generation bumps on content growth, not on scrolling" do
    gs_with_driver do |_drv|
      ctx = Egui::Context.new
      2.times { gs_frame(ctx, rows: 60) }
      gen1 = gs_brackets(gs_frame(ctx, rows: 60)).first.generation
      gen2 = gs_brackets(gs_frame(ctx, rows: 60)).first.generation
      gen2.should eq(gen1) # same content: no re-rasterize

      # grow the content: the size drift bumps the generation (the next
      # frame's packet carries it — the render thread re-rasterizes)
      2.times { gs_frame(ctx, rows: 90) }
      gen3 = gs_brackets(gs_frame(ctx, rows: 90)).first.generation
      gen3.should eq(gen1 &+ 1)

      # plain scrolling (offset change) must NOT bump: the texture covers
      # the whole content regardless of the baked offset
      ctx.memory.data.set_vec2(GS_ID, Egui::Vec2.new(0.0, 400.0))
      gen4 = gs_brackets(gs_frame(ctx, rows: 90)).first.generation
      gen4.should eq(gen3)
    end
  end

  it "the exml <gpuscroll> tag renders a texture-mode scroll area" do
    gs_with_driver do |_drv|
      doc = Egui::Exml.parse(%(
        <page id="root">
          <central>
            <gpuscroll id="lorem" height="200">
              <label text="one"/>
              <label text="two"/>
            </gpuscroll>
          </central>
        </page>
      ))
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new
      GS_TIME[0] += 0.016
      # (local for the clock — see gs_frame)
      time = GS_TIME[0]
      ctx.begin_frame(Egui::RawInput.new(GS_SCREEN, [] of Egui::Event,
        time))
      ctx.window("w") do |ui|
        doc.pages.first.children.each { |n| renderer.render(n, ui, ctx, rt) }
      end
      ctx.end_frame
      first = gs_brackets(ctx.painter.commands).first
      first.id.should eq(Egui::Id.from("lorem").value)
      first.texture?.should be_true
    end
  end
end
