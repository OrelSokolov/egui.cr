# egui/fiber_crash.cr — every spawned fiber's raise must land in the
# standard crash flow (Egui::CrashReport) instead of stdlib's silent
# print-and-swap: the crash window (run_update) draws it, STDERR keeps
# the classic report. The OldXiaomi forever-splash (a TZ parse error
# killed the boot fiber) is the case this spec pins down.

require "spec"
require "../src/egui"

describe Egui::FiberCrash do
  after_each do
    Egui::CrashReport.reset
  end

  it "captures a raise from a spawned fiber" do
    spawn(name: "crasher") { raise "fiber boom" }
    sleep 50.milliseconds # let the fiber run (and die)
    Egui::CrashReport.captured?.should be_true
    Egui::CrashReport.captured.not_nil!.message.should eq("fiber boom")
    # the backtrace survived the wrapper: the raise site is in there
    Egui::CrashReport.captured.not_nil!.backtrace?.should_not be_nil
  end

  it "captures unnamed spawns too" do
    spawn { raise "unnamed boom" }
    sleep 50.milliseconds
    Egui::CrashReport.captured.not_nil!.message.should eq("unnamed boom")
  end

  it "keeps the FIRST crash: fallout must not clobber the report" do
    first = Exception.new("root cause")
    Egui::CrashReport.capture(first)
    spawn { raise "fallout" }
    sleep 50.milliseconds
    Egui::CrashReport.captured.should be(first)
  end

  it "a healthy fiber leaves no capture" do
    ch = Channel(Nil).new
    spawn { ch.send nil }
    ch.receive
    Egui::CrashReport.captured?.should be_false
  end
end
