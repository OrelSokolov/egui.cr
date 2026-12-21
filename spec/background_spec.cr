require "spec"
require "../src/egui"

# Egui::Background — run-and-await off the worker: the value returns
# to the calling fiber, the block's exception re-raises in the caller,
# and the body demonstrably runs on another thread (the A-loop worker
# stays free while the caller is parked on the channel).

describe Egui::Background do
  it "performs returns the block's value to the calling fiber" do
    v = Egui::Background.perform("spec-value") { 40 + 2 }
    v.should eq(42)
  end

  it "re-raises the block's exception in the calling fiber" do
    expect_raises(Exception, "boom") do
      Egui::Background.perform("spec-raise") { raise "boom" }
    end
  end

  {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
    it "runs the body off the caller's thread" do
      caller_thread = Fiber::ExecutionContext.current
      body_thread = Egui::Background.perform("spec-thread") do
        Fiber::ExecutionContext.current
      end
      body_thread.should_not eq(caller_thread)
    end

    it "keeps the worker responsive while the body blocks (parked caller)" do
      # A parked caller must not hold the worker: the A-loop side can
      # keep producing fibers while perform waits on a sleeping body.
      ran = false
      parked = Channel(Nil).new
      spawn do
        parked.send(nil)
        Egui::Background.perform("spec-sleep") { sleep 50.milliseconds }
        ran = true
      end
      parked.receive # the fiber entered perform and parked
      # The same worker must be free to run THIS fiber now.
      ticks = 0
      while !ran
        Fiber.yield
        ticks += 1
        sleep 1.millisecond
      end
      ticks.should be > 0 # this fiber ran while the body slept
    end
  {% end %}
end
