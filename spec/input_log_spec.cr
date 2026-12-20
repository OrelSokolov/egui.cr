# InputLog specs: the global click history (egui/input_log.cr) —
# entries recorded through Ui#add on click (press+release), the page
# tag for routed apps, the ring-buffer cap, and the "Input context"
# tail every crash report carries (CrashReport.report_text /
# FrameStuckError).

require "spec"
require "../src/egui"

INPUTLOG_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

def inputlog_frame(ctx : Egui::Context,
                   events : Array(Egui::Event) = [] of Egui::Event,
                   time : Float64 = 0.016, &body : Egui::Ui ->) : Nil
  ctx.begin_frame(Egui::RawInput.new(INPUTLOG_SCREEN, events, time))
  ctx.central_panel { |ui| body.call(ui) }
  ctx.end_frame
end

# Press at pos, then release at pos — the two frames a click takes
# (the core_spec idiom).
def click_at!(ctx : Egui::Context, pos : Egui::Pos2, time : Float64,
              &body : Egui::Ui ->) : Nil
  inputlog_frame(ctx, [Egui::Event.pointer_moved(pos),
    Egui::Event.pointer_pressed(pos)], time) { |ui| body.call(ui) }
  inputlog_frame(ctx, [Egui::Event.pointer_released(pos)],
    time + 0.016) { |ui| body.call(ui) }
end

describe Egui::InputLog do
  before_each { Egui::CrashReport.reset }

  it "records a button click (press+release) through Ui#add" do
    ctx = Egui::Context.new
    center = nil
    inputlog_frame(ctx) { |ui| center = ui.button("Save").rect.center }
    click_at!(ctx, center.not_nil!, 0.032) { |ui| ui.button("Save") }

    Egui::InputLog.entries.size.should eq(1)
    entry = Egui::InputLog.last.not_nil!
    entry.what.should eq(%(button "Save"))
    entry.page.should be_nil # non-routed app
    Egui::InputLog.last_description.should eq(%(button "Save"))
  end

  it "does not record a plain press or a hover" do
    ctx = Egui::Context.new
    center = nil
    inputlog_frame(ctx) { |ui| center = ui.button("Save").rect.center }
    # press without release
    inputlog_frame(ctx, [Egui::Event.pointer_moved(center.not_nil!),
      Egui::Event.pointer_pressed(center.not_nil!)], 0.032) do |ui|
      ui.button("Save")
    end
    Egui::InputLog.entries.should be_empty
    # release outside — no click
    outside = center.not_nil! + Egui::Vec2.new(-300.0, 0.0)
    inputlog_frame(ctx, [Egui::Event.pointer_released(outside)], 0.048) do |ui|
      ui.button("Save")
    end
    Egui::InputLog.entries.should be_empty
  end

  it "tags the entry with the routed page" do
    ctx = Egui::Context.new
    center = nil
    routed_page = ->(ctx : Egui::Context, events : Array(Egui::Event)) do
      ctx.begin_frame(
        Egui::RawInput.new(INPUTLOG_SCREEN, events, 0.016))
      ctx.routes do |r|
        r.page "main/root" { |ui| ui.label("home") }
        r.page "main/settings" { |ui| center = ui.button("Apply").rect.center }
      end
      ctx.end_frame
    end
    ctx.router.route_to("main/settings")
    routed_page.call(ctx, [] of Egui::Event)
    pos = center.not_nil!
    # press, then release — the click lands on the routed page
    routed_page.call(ctx, [Egui::Event.pointer_moved(pos),
      Egui::Event.pointer_pressed(pos)])
    routed_page.call(ctx, [Egui::Event.pointer_released(pos)])

    entry = Egui::InputLog.last.not_nil!
    entry.what.should eq(%(button "Apply"))
    entry.page.should eq("main/settings")
    Egui::InputLog.last_description.not_nil!
      .should start_with("button \"Apply\" (main/settings, ")
  end

  it "caps the buffer at 50 entries" do
    60.times { |i| Egui::InputLog.record("button \"B#{i}\"", nil) }
    entries = Egui::InputLog.entries
    entries.size.should eq(Egui::InputLog::LIMIT)
    entries.first.what.should eq(%(button "B10"))
    entries.last.what.should eq(%(button "B59"))
  end

  it "stops recording once a crash is captured (report-window noise)" do
    Egui::CrashReport.capture(Egui::FrameStuckError.new(5000))
    Egui::InputLog.record(%(button "Copy report"), nil)
    Egui::InputLog.entries.should be_empty
  end

  it "carries the input context in every report_text" do
    ctx = Egui::Context.new
    center = nil
    inputlog_frame(ctx) { |ui| center = ui.button("Delete all").rect.center }
    click_at!(ctx, center.not_nil!, 0.032) { |ui| ui.button("Delete all") }

    text = Egui::CrashReport.report_text(RuntimeError.new("boom"))
    text.should contain("RuntimeError: boom")
    text.should contain("Input context:")
    text.should contain("Last input: ")
    text.should contain(%(button "Delete all"))
    text.should contain("Recent clicks (1 of #{Egui::InputLog::LIMIT}")
  end

  it "omits the input section when nothing was clicked (startup crash)" do
    text = Egui::CrashReport.report_text(RuntimeError.new("early boom"))
    text.should_not contain("Last input:")
    text.should_not contain("Recent clicks")
    text.should contain("RuntimeError: early boom")
  end

  it "FrameStuckError carries page and last input" do
    Egui::InputLog.record(%(button "Save"), "main/settings")
    msg = Egui::FrameStuckError.new(5374, "main/settings",
      Egui::InputLog.last_description).message.not_nil!
    msg.should contain("frame stuck for 5374 ms")
    msg.should contain("Last page: main/settings.")
    msg.should contain("Last input: button \"Save\" (main/settings, ")
    # and without any input/page — the plain legacy message
    plain = Egui::FrameStuckError.new(1000).message.not_nil!
    plain.should_not contain("Last page")
    plain.should_not contain("Last input")
  end

  it "AppFrozenError (process freezer) is distinct from FrameStuckError" do
    frozen = Egui::AppFrozenError.new(3_780_000)
    msg = frozen.message.not_nil!
    # the freezer line a log/monitor can grep, apart from a hang
    msg.should contain("is frozen! **")
    msg.should contain("frozen for 3780000 ms")
    msg.should contain("not a hang")
    # and it is NOT a frame-stuck report — never captured either
    msg.should_not contain("frame stuck")
    Egui::CrashReport.captured?.should be_false
  end
end
