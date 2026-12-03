# ScrollArea host API (`id:`-слоты) + тег <hscroll> + scroll-snap:
# программный скролл (scroll_to), снап на сетку после отпускания,
# bars=none без резерва полосы. Гоняется чистыми кадрами Context
# (паттерн virtual_scroll_spec) через разметку exml.

require "spec"
require "../src/egui"

SCROLL_MARKUP = <<-XML
  <exml>
    <page id="root/root">
      <box class="films">
        <hscroll id="strip" height="120" snap="100" bars="none">
          <box flex="true" direction="row" wrap="nowrap">
            <box width="100" height="50"/>
            <box width="100" height="50"/>
            <box width="100" height="50"/>
            <box width="100" height="50"/>
            <box width="100" height="50"/>
          </box>
        </hscroll>
      </box>
    </page>
  </exml>
XML

class ScrollHostApp
  getter ctx : Egui::Context
  getter rt : Egui::Exml::Runtime
  @renderer : Egui::Exml::Renderer
  @doc : Egui::Exml::Document
  property time = 0.0

  def initialize
    @ctx = Egui::Context.new
    # лента до края окна — как в карусельных приложениях
    @ctx.style.spacing.window_padding = Egui::Vec2.zero
    @rt = Egui::Exml::Runtime.new
    @renderer = Egui::Exml::Renderer.new
    @doc = Egui::Exml::Document.parse(SCROLL_MARKUP)
  end

  getter strip_id : Egui::Id { Egui::Id.from("strip") }

  def frame(events : Array(Egui::Event) = [] of Egui::Event) : Nil
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(400.0, 300.0))
    @time += 0.016
    @ctx.begin_frame(Egui::RawInput.new(screen, events, @time))
    @renderer.render_routes(@ctx, @doc, @rt)
    @ctx.end_frame
  end

  def offset : Float64
    Egui::ScrollArea.offset(@ctx, strip_id).x
  end
end

# Медленный драг с паузой (скорость на отпускании ~0): пресс внутри
# вьюпорта, сдвиг, удержание, отпускание.
def slow_drag(app : ScrollHostApp, dx : Float64) : Nil
  pos = Egui::Pos2.new(200.0, 50.0)
  app.frame([Egui::Event.pointer_moved(pos)]) # регистрация sink-а
  app.frame([Egui::Event.pointer_moved(pos),
             Egui::Event.pointer_pressed(pos, :primary)])
  steps = 10
  steps.times do |i|
    x = 200.0 - dx * (i + 1) / steps
    app.frame([Egui::Event.pointer_moved(Egui::Pos2.new(x, 50.0))])
  end
  10.times { app.frame([Egui::Event.pointer_moved(Egui::Pos2.new(200.0 - dx, 50.0))]) }
  app.frame([Egui::Event.pointer_released(Egui::Pos2.new(200.0 - dx, 50.0),
    :primary)])
end

describe "ScrollArea host API" do
  it "content/viewport/max_offset through the id slots" do
    app = ScrollHostApp.new
    app.frame
    app.frame
    # контент = 5×100, вьюпорт = 400 без резерва (bars=none)
    Egui::ScrollArea.content_size(app.ctx, app.strip_id)
      .try(&.x).should eq(500.0)
    Egui::ScrollArea.viewport_size(app.ctx, app.strip_id)
      .try(&.x).should eq(400.0)
    Egui::ScrollArea.max_offset(app.ctx, app.strip_id).should eq(100.0)
  end
end

describe "hscroll snap" do
  it "settles onto the nearest snap position after a slow drag" do
    app = ScrollHostApp.new
    app.frame
    app.frame
    slow_drag(app, 30.0) # палец -30 → offset 30, вне сетки
    app.frame
    app.offset.should be > 0.0 # ещё доводится (или уже близко)
    45.times { app.frame }     # выбег + SCROLL_SETTLE = 0.3s
    app.offset.should eq(0.0)  # ближайшая позиция сетки
  end

  it "the tail clamps to max (the Swiper snapGrid end)" do
    app = ScrollHostApp.new
    app.frame
    app.frame
    slow_drag(app, 90.0) # offset ~90
    45.times { app.frame }
    # ближайшая сетка: round(90/100)=1 → 100; max=100 — клэмп тот же
    app.offset.should eq(100.0)
  end
end

describe "hscroll scroll_to" do
  it "eases to the target, then hands the offset back" do
    app = ScrollHostApp.new
    app.frame
    app.frame
    Egui::ScrollArea.scroll_to(app.ctx, app.strip_id, 100.0)
    app.frame
    mid = app.offset
    mid.should be > 0.0    # анимация пошла…
    mid.should be < 100.0  # …не мгновенно
    25.times { app.frame }
    app.offset.should eq(100.0)
    # цель снята: слот = NaN, повторный scroll_to стартует заново
    Egui::ScrollArea.scroll_to(app.ctx, app.strip_id, 0.0)
    25.times { app.frame }
    app.offset.should eq(0.0)
  end
end
