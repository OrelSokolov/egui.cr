# VisibleScreen — промежуточный слой между реальным системным экраном
# и приложением (src/egui/visible_screen.cr): трансформация сырого
# экрана системными вырезами. Тесты: чистая арифметика (десктоп —
# трансформация не меняет ничего; Android — навбар/статус-бар
# вычитаются), интеграция с Context (available_rect / app_screen_rect /
# vw-vh / ручной safe_area=), доступ из Ui (#box viewport для
# position:fixed).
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
end
