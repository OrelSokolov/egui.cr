require "spec"
require "../src/egui"

PG_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

def pg_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event,
             time : Float64 = 0.016, &app : Egui::Context ->)
  raw = Egui::RawInput.new(PG_SCREEN, events, time)
  ctx.begin_frame(raw)
  ctx.pump_inspectors
  yield ctx
  ctx.end_frame
end

# The routed app under test: two pages plus a modal, all under the
# "main" window.
def pg_routes(ctx : Egui::Context) : Nil
  ctx.routes do |r|
    r.page("main/root") { |ui| ui.label("Home") }
    r.page("main/settings") { |ui| ui.label("Settings") }
    r.modal("main/confirm", title: "Sure?") { |ui| ui.label("Confirm") }
  end
end

describe "pages inspector" do
  it "renders the main window tree with every registered page" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = false # isolate the pages panel
    ctx.pages_inspector.open = true
    # The panel renders BEFORE app.update (it must bite the screen
    # edge first), so its tree reads the LAST completed frame's
    # registry — one warm-up frame before asserting.
    pg_frame(ctx) { |c| pg_routes(c) }
    pg_frame(ctx, time: 0.032) { |c| pg_routes(c) }
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("Pages")
    texts.should contain("main")
    texts.should contain("root")
    texts.should contain("settings")
    texts.should contain("confirm")
    ctx.inspector_enabled = false
  end

  it "says so when the app declares no pages" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = false
    ctx.pages_inspector.open = true
    pg_frame(ctx) { |c| c.window("w") { |ui| ui.label("plain") } }
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.any?(&.starts_with?("No pages")).should be_true
    ctx.inspector_enabled = false
  end

  it "clicking a page row navigates there and marks it selected" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = false
    ctx.pages_inspector.open = true
    pg_frame(ctx) { |c| pg_routes(c) }
    pg_frame(ctx, time: 0.024) { |c| pg_routes(c) } # warm-up: tree visible

    row = ctx.painter.commands.select(Egui::TextCmd)
      .find(&.text.==("settings")).not_nil!
    click = Egui::Pos2.new(row.pos.x + 10.0, row.pos.y)
    pg_frame(ctx, events: [Egui::Event.pointer_moved(click),
                           Egui::Event.pointer_pressed(click),
                           Egui::Event.pointer_released(click)],
      time: 0.032) { |c| pg_routes(c) }
    ctx.router.current.page_id.should eq("main/settings")

    # the next routed frame draws the navigated page, and the tree
    # marks its row selected (the selection_fill band)
    pg_frame(ctx, time: 0.048) { |c| pg_routes(c) }
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("Settings")
    ctx.painter.commands.select(Egui::RectCmd)
      .any? { |r| r.fill == ctx.style.visuals.selection_fill }.should be_true
    ctx.inspector_enabled = false
  end

  it "starts hidden; the «Inspect Pages» pick-menu row reveals it" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    center = nil
    pg_frame(ctx) do |c|
      c.window("w") { |ui| center = ui.button("OK", id: "save").rect.center }
    end
    ctx.pages_inspector.open?.should be_false

    # secondary press over the button → the standalone pick menu, with
    # «Inspect Pages» below the «Inspect …» rows
    events = [Egui::Event.pointer_moved(center.not_nil!),
              Egui::Event.pointer_pressed(center.not_nil!,
                Egui::PointerButton::Secondary)]
    pg_frame(ctx, events: events, time: 0.032) do |c|
      c.window("w") { |ui| ui.button("OK", id: "save") }
    end
    ctx.popup_open?("inspector_pick").should be_true
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.any?(&.starts_with?("Inspect Button")).should be_true
    texts.should contain("Inspect Pages")

    row = ctx.painter.commands.select(Egui::TextCmd)
      .find(&.text.==("Inspect Pages")).not_nil!
    click = Egui::Pos2.new(row.pos.x + 10.0, row.pos.y)
    pg_frame(ctx, events: [Egui::Event.pointer_moved(click),
                           Egui::Event.pointer_pressed(click),
                           Egui::Event.pointer_released(click)],
      time: 0.048) { |c| pg_routes(c) }
    ctx.pages_inspector.open?.should be_true
    ctx.inspector_enabled = false
  end

  # The resize arithmetic is the shared BaseInspector behavior: the
  # chrome footprint (what a FORCED window grows by) is the SUM of the
  # open panels' footprints along their dock axes.
  it "syncs the chrome footprint: panel axis by dock, zero when closed" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = false
    ctx.pages_inspector.open = true
    pg_frame(ctx) { |c| pg_routes(c) }
    Egui::Display.chrome_width.should eq(Egui::PagesInspector::PANEL_W)
    Egui::Display.chrome_height.should eq(0.0)

    ctx.pages_inspector.dock = :bottom
    pg_frame(ctx, time: 0.032) { |c| pg_routes(c) }
    Egui::Display.chrome_width.should eq(0.0)
    Egui::Display.chrome_height.should eq(Egui::PagesInspector::PANEL_H)

    # both panels open on the right → the sum
    ctx.pages_inspector.dock = :right
    ctx.inspector.open = true
    pg_frame(ctx, time: 0.048) { |c| pg_routes(c) }
    Egui::Display.chrome_width
      .should eq(Egui::Inspector::PANEL_W + Egui::PagesInspector::PANEL_W)

    ctx.inspector.open = false
    ctx.pages_inspector.open = false
    pg_frame(ctx, time: 0.064) { |c| pg_routes(c) }
    Egui::Display.chrome_width.should eq(0.0)
    Egui::Display.chrome_height.should eq(0.0)
    ctx.inspector_enabled = false
  end

  # The launch flags (see egui/cli.cr): --page-inspector / --style-inspector
  # force the panels on regardless of the app's run(inspector:) choice.
  it "parses the inspector launch flags; =0 disables, pass-through untouched" do
    Egui::CLI.reset
    out = Egui::CLI.parse(["--page-inspector", "--style-inspector", "file.txt"])
    out[:style_inspector].should be_true
    out[:page_inspector].should be_true
    out[:argv].should eq(["file.txt"])
    Egui::CLI.style_inspector?.should be_true
    Egui::CLI.page_inspector?.should be_true

    out = Egui::CLI.parse(["--page-inspector=0", "a.txt"])
    out[:page_inspector].should be_false
    out[:argv].should eq(["a.txt"])
    Egui::CLI.reset
  end

  it "the launch flags survive an app's own pre-parse" do
    Egui::CLI.reset
    Egui::CLI.parse(["--page-inspector"]) # the app's entry-point parse
    Egui::CLI.parse(["a.txt"])            # the framework-side re-parse
    Egui::CLI.page_inspector?.should be_true
    Egui::CLI.reset
  end
end
