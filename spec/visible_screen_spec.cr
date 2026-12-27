# VisibleScreen — промежуточный слой между реальным системным экраном
# и приложением (src/egui/visible_screen.cr): трансформация сырого
# экрана системными вырезами. Тесты: чистая арифметика (десктоп —
# трансформация не меняет ничего; Android — навбар/статус-бар
# вычитаются), интеграция с Context (available_rect / app_screen_rect /
# vw-vh / ручной safe_area=), доступ из Ui (#box viewport для
# position:fixed) и вторая зона окна — панель runtime-инспектора
# (pump_inspectors выкусывает её в chrome: попапы и absolute-боксы
# приложения якорятся к экрану приложения, а не к окну).
require "spec"
require "../src/egui"

VS_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.new(10.0, 20.0), Egui::Vec2.new(360.0, 760.0))

describe Egui::VisibleScreen do
  it "zero insets (desktop): rect == screen_rect, nothing covered" do
    vs = Egui::VisibleScreen.new(VS_SCREEN, Egui::SafeArea.zero)
    vs.rect.should eq(VS_SCREEN)
    vs.size.should eq(VS_SCREEN.size)
    vs.width.should eq(360.0)
    vs.height.should eq(760.0)
    vs.covered?.should be_false
  end

  it "subtracts the system bars (nav bar at the bottom, status bar on top)" do
    vs = Egui::VisibleScreen.new(VS_SCREEN,
      Egui::SafeArea.new(top: 24.0, right: 0.0, bottom: 48.0, left: 8.0))
    vs.covered?.should be_true
    vs.rect.min.x.should eq(VS_SCREEN.min.x + 8.0)
    vs.rect.min.y.should eq(VS_SCREEN.min.y + 24.0)
    vs.rect.max.x.should eq(VS_SCREEN.max.x)
    vs.rect.max.y.should eq(VS_SCREEN.max.y - 48.0)
    vs.width.should eq(360.0 - 8.0)
    vs.height.should eq(760.0 - 24.0 - 48.0)
    # the raw screen is still there — it is the coordinate space
    vs.screen_rect.should eq(VS_SCREEN)
  end

  it "clamps to zero when the insets swallow the screen" do
    vs = Egui::VisibleScreen.new(VS_SCREEN,
      Egui::SafeArea.new(bottom: 8000.0))
    vs.rect.max.y.should be <= vs.rect.min.y
  end
end

describe "Context#visible_screen" do
  it "begin_frame derives available_rect / app_screen_rect from it" do
    ctx = Egui::Context.new
    raw = Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.016,
      Egui::SafeArea.new(top: 24.0, bottom: 48.0))
    ctx.begin_frame(raw)
    ctx.visible_screen.screen_rect.should eq(VS_SCREEN)
    ctx.visible_screen.covered?.should be_true
    ctx.available_rect.should eq(ctx.visible_screen.rect)
    ctx.app_screen_rect.should eq(ctx.visible_screen.rect)
    ctx.end_frame
  end

  it "zero insets (desktop) reproduce the full-screen layout" do
    ctx = Egui::Context.new
    raw = Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.016)
    ctx.begin_frame(raw)
    ctx.available_rect.should eq(VS_SCREEN)
    ctx.end_frame
  end

  it "a manual safe_area= rebuilds the transform before the next frame" do
    ctx = Egui::Context.new
    raw = Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.016)
    ctx.begin_frame(raw)
    ctx.end_frame
    ctx.safe_area = Egui::SafeArea.new(bottom: 48.0)
    ctx.visible_screen.covered?.should be_true
    ctx.visible_screen.height.should eq(760.0 - 48.0)
  end

  it "vw/vh resolve against the visible screen, not the raw one" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("vstest", Egui::StyleVars{
      "width"  => Egui::StyleLength.new(50.0, :vw),
      "height" => Egui::StyleLength.new(50.0, :vh),
    })
    raw = Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.016,
      Egui::SafeArea.new(bottom: 48.0))
    ctx.begin_frame(raw)
    vals = nil
    ctx.central_panel do |ui|
      vars = ctx.stylesheet.resolve("vstest")
      vals = {vars.length_px?("width", ui),
              vars.length_px?("height", ui, :y)}
    end
    ctx.end_frame
    vals.not_nil![0].should eq(180.0)  # 50vw — the inset-free axis
    vals.not_nil![1].should eq(356.0)  # 50vh of (760 - 48), not 380
  end

  # The second kind of coverage — the runtime inspector's panel. The
  # window splits into two zones: the panel's column and the APP's
  # virtual screen (#visible_screen.rect); everything the app anchors
  # to «the screen» must follow the latter.
  it "pump_inspectors carves the open panel out as chrome" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false
    pages = ctx.pages_inspector
    pages.open = true
    begin
      ctx.begin_frame(Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.016))
      # before the pump the whole window is the app's (no chrome yet)
      ctx.visible_screen.rect.should eq(VS_SCREEN)
      ctx.visible_screen.chrome?.should be_false

      ctx.pump_inspectors
      ctx.visible_screen.chrome?.should be_true
      ctx.visible_screen.covered?.should be_false # no system bars
      ctx.visible_screen.window_rect.should eq(VS_SCREEN)
      app = ctx.app_screen_rect
      app.should eq(ctx.visible_screen.rect)
      app.left.should eq(VS_SCREEN.left)
      app.width.should be_close(VS_SCREEN.width - pages.panel_width, 0.5)
      app.right.should be_close(VS_SCREEN.right - pages.panel_width, 0.5)
      # the chrome's own scope sees the window zone again
      seen = Egui::Rect.zero
      ctx.with_chrome_screen { seen = ctx.visible_screen.rect }
      seen.should eq(VS_SCREEN)
      ctx.visible_screen.rect.should eq(app)
      carved = ctx.visible_screen
      ctx.end_frame

      # a stationary frame reuses the same transform object (m2-gc floor)
      ctx.begin_frame(Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.032))
      ctx.visible_screen.rect.should eq(VS_SCREEN)
      ctx.pump_inspectors
      ctx.visible_screen.should be(carved)
      ctx.end_frame

      # re-docking to the bottom strip moves the chrome to the bottom
      # edge: a new object, the app keeps the full width
      pages.dock = :bottom
      ctx.begin_frame(Egui::RawInput.new(VS_SCREEN, [] of Egui::Event, 0.048))
      ctx.pump_inspectors
      ctx.visible_screen.should_not be(carved)
      app = ctx.app_screen_rect
      app.width.should be_close(VS_SCREEN.width, 0.5)
      app.bottom.should be_close(VS_SCREEN.bottom - pages.panel_height, 0.5)
      ctx.end_frame
    ensure
      pages.open = false
      pages.dock = :right
      ctx.pump_inspectors
    end
    ctx.visible_screen.chrome?.should be_false
  end

  it "an <box position=absolute right=…> anchors to the app screen" do
    doc = Egui::Exml.parse(%(
      <page id="p">
        <box position="absolute" top="40" right="10" width="60" height="20">
          <label text="pin"/>
        </box>
      </page>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(800.0, 600.0))
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false
    pages = ctx.pages_inspector
    pages.open = true
    begin
      ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
      ctx.pump_inspectors
      ctx.central_panel do |ui|
        doc.pages.first.children.each { |n| renderer.render(n, ui, ctx, rt) }
      end
      ctx.end_frame
      # right=10 is measured from the APP's right edge — the pin sits
      # in the app column, not under the panel (window right − 10).
      pin = ctx.painter.commands.select(Egui::TextCmd)
        .find { |c| c.text == "pin" }.should_not be_nil
      app = ctx.app_screen_rect
      pin.pos.x.should be < app.right
      pin.pos.x.should be > app.right - 60.0 - 40.0
    ensure
      pages.open = false
      ctx.pump_inspectors
    end
  end

  it "a popup is constrained to the app screen" do
    ctx = Egui::Context.new
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(800.0, 600.0))
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false
    pages = ctx.pages_inspector
    pages.open = true
    begin
      ctx.open_popup("edge")
      ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
      ctx.pump_inspectors
      # anchored at the WINDOW's right edge — the app column's edge
      # must win, the popup never slides under the panel
      ctx.popup("edge", Egui::Pos2.new(screen.right - 50.0, 100.0),
        width: 100.0) { |ui| ui.label("x") }
      ctx.end_frame
      outer = ctx.memory.popup_rects[Egui::Id.from("popup/edge")]
      # the frame was shifted left by the constrain: anchor 750 → the
      # app column's right edge minus the 100-wide frame (480), and the
      # painted rect never crosses into the panel's column
      outer.left.should be_close(ctx.app_screen_rect.right - 100.0, 0.5)
      outer.right.should be <= ctx.app_screen_rect.right + 0.5
    ensure
      pages.open = false
      ctx.pump_inspectors
    end
  end
end
