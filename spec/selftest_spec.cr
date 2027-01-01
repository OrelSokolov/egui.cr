# --selftest specs: the runner's frame-stepped state machine — the
# page walk (modals included), the no-pages boot-only pass verdict, the
# crash → fail verdict. Driven exactly the way the sokol driver drives
# it: #step at the frame entry (BEFORE the frame), the frame renders
# the route the walk navigated to.

require "spec"
require "../src/egui"

SELFTEST_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

# The driver's frame loop, minus the window: step, then a routed
# frame, until the runner finishes (bounded — a stuck walk fails the
# spec by timeout, not by hanging).
def selftest_run(ctx : Egui::Context, st : Egui::Selftest,
                 & : Egui::Router ->) : Nil
  time = 0.016
  100.times do
    break if st.finished?
    st.step
    break if st.finished?
    ctx.begin_frame(Egui::RawInput.new(SELFTEST_SCREEN,
      [] of Egui::Event, time))
    ctx.routes { |r| yield r }
    ctx.end_frame
    time += 0.016
  end
end

describe Egui::Selftest do
  it "walks every declared page (modals included) and finishes clean" do
    Egui::CrashReport.reset
    ctx = Egui::Context.new
    st = Egui::Selftest.new(ctx)
    rendered = [] of String

    selftest_run(ctx, st) do |r|
      r.page "main/root" { rendered << "main/root" }
      r.page "main/settings" { rendered << "main/settings" }
      r.modal "main/confirm" { rendered << "main/confirm" }
    end

    st.finished?.should be_true
    st.failed?.should be_false
    # every page block actually ran, not just got navigated to
    rendered.should contain("main/root")
    rendered.should contain("main/settings")
    rendered.should contain("main/confirm")
    # the registry snapshot the walk worked from — exactly the app's
    # own declared pages plus the built-in debug page (main/settings/
    # debug — the engine registers it unconditionally, the `--page`
    # dip-link target)
    ctx.router.page_ids.should eq(
      ["main/root", "main/settings", "main/confirm", "main/settings/debug"])
  end

  it "passes when the app declares no pages (boot frames, no crash)" do
    Egui::CrashReport.reset
    ctx = Egui::Context.new
    st = Egui::Selftest.new(ctx)

    time = 0.016
    (Egui::Selftest::BOOT_WAIT_FRAMES + 2).times do
      break if st.finished?
      st.step
      ctx.begin_frame(Egui::RawInput.new(SELFTEST_SCREEN,
        [] of Egui::Event, time))
      ctx.end_frame
      time += 0.016
    end

    st.finished?.should be_true
    st.failed?.should be_false
  end

  it "fails when a page raises while rendering" do
    Egui::CrashReport.reset
    ctx = Egui::Context.new
    st = Egui::Selftest.new(ctx)

    time = 0.016
    100.times do
      break if st.finished?
      st.step
      break if st.finished?
      begin
        # run_update's contract: a raise mid-update is captured and
        # the loop keeps running — the next #step turns it into the
        # verdict.
        ctx.begin_frame(Egui::RawInput.new(SELFTEST_SCREEN,
          [] of Egui::Event, time))
        ctx.routes do |r|
          r.page "main/root" { |ui| ui.label("home") }
          r.page "main/boom" { |ui| raise "boom" }
        end
        ctx.end_frame
      rescue ex
        Egui::CrashReport.capture(ex)
      end
      time += 0.016
    end

    st.failed?.should be_true
    st.finished?.should be_true
    st.current_page.should eq("main/boom")
  end
end

describe Egui::CLI do
  it "extracts --selftest in place, leaving the app's args alone" do
    Egui::CLI.reset
    argv = ["--selftest", "file.txt"]
    parsed = Egui::CLI.parse(argv)
    parsed[:selftest].should be_true
    parsed[:route].should be_nil
    argv.should eq(["file.txt"])

    argv2 = ["--selftest=0"]
    Egui::CLI.parse(argv2)[:selftest].should be_false
    argv2.should be_empty

    argv3 = ["file.txt"]
    parsed3 = Egui::CLI.parse(argv3)
    parsed3[:selftest].should be_false
    parsed3[:route].should be_nil
    argv3.should eq(["file.txt"])
    Egui::CLI.reset
  end

  it "remembers --selftest across parses (the app pre-parses before Egui.run)" do
    Egui::CLI.reset
    argv = ["--selftest", "file.txt"]
    Egui::CLI.parse(argv) # the app's entry-point parse consumes ARGV
    Egui::CLI.selftest?.should be_true

    # the framework's Backend.run parse sees a cleaned ARGV — but the
    # flag is still known
    second = Egui::CLI.parse(argv)
    second[:selftest].should be_false
    second[:argv].should eq(["file.txt"])
    Egui::CLI.selftest?.should be_true
    Egui::CLI.reset
  end

  it "extracts --headless and --shots in place, leaving the app's args alone" do
    Egui::CLI.reset
    argv = ["--headless", "--shots", "out/shots", "file.txt"]
    parsed = Egui::CLI.parse(argv)
    parsed[:headless].should be_true
    parsed[:shots].should eq("out/shots")
    parsed[:selftest].should be_false
    parsed[:route].should be_nil
    argv.should eq(["file.txt"])
    Egui::CLI.headless?.should be_true
    Egui::CLI.shots_path.should eq("out/shots")

    # = forms, explicit off, last --shots wins
    argv2 = ["--shots=a", "--shots=b", "--headless=0"]
    parsed2 = Egui::CLI.parse(argv2)
    parsed2[:shots].should eq("b")
    parsed2[:headless].should be_false
    argv2.should be_empty

    # a bare --shots with no value is dropped (route-like soft parse)
    argv3 = ["--shots"]
    parsed3 = Egui::CLI.parse(argv3)
    parsed3[:shots].should be_nil
    argv3.should eq(["--shots"])
    Egui::CLI.reset
  end

  it "remembers --headless/--shots across parses (the app pre-parses before Egui.run)" do
    Egui::CLI.reset
    argv = ["--headless", "--shots", "out", "file.txt"]
    Egui::CLI.parse(argv) # the app's entry-point parse consumes ARGV
    Egui::CLI.headless?.should be_true
    Egui::CLI.shots_path.should eq("out")

    # the framework's Backend.run parse sees a cleaned ARGV — but the
    # flags are still known
    second = Egui::CLI.parse(argv)
    second[:headless].should be_false
    second[:shots].should be_nil
    second[:argv].should eq(["file.txt"])
    Egui::CLI.headless?.should be_true
    Egui::CLI.shots_path.should eq("out")
    Egui::CLI.reset
  end

  it "extracts --pages in place, leaving the app's args alone" do
    Egui::CLI.reset
    argv = ["--pages", "file.txt"]
    parsed = Egui::CLI.parse(argv)
    parsed[:pages].should be_true
    parsed[:route].should be_nil
    argv.should eq(["file.txt"])
    Egui::CLI.pages?.should be_true

    argv2 = ["--pages=0"]
    Egui::CLI.parse(argv2)[:pages].should be_false
    argv2.should be_empty
    Egui::CLI.pages?.should be_false

    Egui::CLI.reset
  end

  it "remembers --pages across parses (the app pre-parses before Egui.run)" do
    Egui::CLI.reset
    argv = ["--pages", "file.txt"]
    Egui::CLI.parse(argv) # the app's entry-point parse consumes ARGV
    Egui::CLI.pages?.should be_true

    # the framework's Backend.run parse sees a cleaned ARGV — but the
    # flag is still known
    second = Egui::CLI.parse(argv)
    second[:pages].should be_false
    second[:argv].should eq(["file.txt"])
    Egui::CLI.pages?.should be_true
    Egui::CLI.reset
  end
end
