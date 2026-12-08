# Пул кадровых регионов (m2-gc): Ui/ScrollArea выдаются из ObjectPool
# через panel_ui/window/scroll_area — стейт между кадрами не протекает.
require "spec"
require "../src/egui"

FP_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

private def fp_frame(ctx : Egui::Context, &app : Egui::Context ->)
  raw = Egui::RawInput.new(FP_SCREEN, [] of Egui::Event, 0.016)
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

describe "frame region pool" do
  it "Ui state does not leak between release and next get" do
    # Примечание: central_panel выдаёт ВНУТРЕННИЙ Ui ScrollArea (overflow
    # true — легитимный дефолт панели), поэтому протечку проверяем прямо
    # на пуле: release очищает, get выдаёт дефолты reset'а.
    ctx = Egui::Context.new
    pool = ctx.pool_for(Egui::Ui, ->{ Egui::Ui.new(ctx, Egui::Id.from("probe"), FP_SCREEN) })
    a = pool.get
    a.reset(ctx, Egui::Id.from("probe/a"), FP_SCREEN)
    a.v_overflow = true
    a.set_style_scope("leaked_scope")
    a.wrap_x = true
    pool.release(a)
    b = pool.get
    b.should be a
    b.v_overflow.should be_false
    b.style_scope.should be_nil
    b.wrap_x.should be_false
    pool.release(b)
    pool.recycled.should eq 1
    pool.live.should eq 0
  end

  it "identical frames draw identical panel rects across reused Ui" do
    ctx = Egui::Context.new
    rects = [] of Egui::Rect
    2.times do
      fp_frame(ctx) do |c|
        c.central_panel do |ui|
          rects << ui.label("same text").rect
        end
      end
    end
    rects[0].should eq rects[1]
  end

  it "ScrollArea pooling: scrollbar renders identically across frames" do
    ctx = Egui::Context.new
    tops = [] of Float64
    2.times do
      fp_frame(ctx) do |c|
        c.central_panel do |ui|
          ui.scroll_area(40.0) do |inner|
            tops << inner.label("row").rect.min.y
            inner.label("row2")
            inner.label("row3")
          end
        end
      end
    end
    tops[0].should eq tops[1]
    pool = ctx.pool_for(Egui::ScrollArea, ->{ Egui::ScrollArea.new })
    pool.recycled.should be > 0
    pool.live.should eq 0
  end
end
