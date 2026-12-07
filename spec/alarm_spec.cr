require "spec"
require "../src/egui"

# SystemPorts::Alarm / SoundAlarm — the cron-style time-callback port.
# Headless: the in-process scheduler thread delivers when no backend
# runner is installed; the fakes stand in for the native backends
# (arming + the fire delivery hook).

private class FakeRunner
  include Egui::SystemPorts::Alarm::Runner

  property armed = [] of {String, Bool}
  property cancelled = [] of String
  property requested : Bool?

  def initialize(@status_sound : Egui::SystemPorts::Alarm::Status =
                   Egui::SystemPorts::Alarm::Status::Granted)
  end

  def schedule(id : String, at : Time, sound : Bool) : Bool
    @armed << {id, sound}
    true
  end

  def cancel(id : String) : Nil
    @cancelled << id
  end

  def status(sound : Bool) : Egui::SystemPorts::Alarm::Status
    @status_sound
  end

  def request(sound : Bool) : Bool
    @requested = sound
    true
  end
end

# Arms like the native runner would and delivers through the port's
# fire hook a moment later — the "process woken by the OS" path.
private class DeliveringRunner < FakeRunner
  def schedule(id : String, at : Time, sound : Bool) : Bool
    super
    spawn { sleep 20.milliseconds; Egui::SystemPorts::Alarm.fire(id) }
    true
  end
end

# The platform refused to arm — nothing may look scheduled.
private class RefusingRunner < FakeRunner
  def schedule(id : String, at : Time, sound : Bool) : Bool
    super
    false
  end
end

describe Egui::SystemPorts::Alarm do
  around_each do |block|
    block.run
    Egui::SystemPorts::Alarm.clear
    Egui::SystemPorts::Alarm.use
  end

  it "fires the job block once at the scheduled time" do
    ch = Channel(String).new
    at = Time.local + 50.milliseconds
    Egui::SystemPorts::Alarm.schedule("one", at) { |id| ch.send(id) }
    Egui::SystemPorts::Alarm.scheduled?("one").should be_true
    ch.receive.should eq "one"
    Egui::SystemPorts::Alarm.scheduled?("one").should be_false
  end

  it "does not fire a cancelled alarm" do
    ch = Channel(String).new
    Egui::SystemPorts::Alarm.schedule("two", Time.local + 80.milliseconds) do |id|
      ch.send(id)
    end
    Egui::SystemPorts::Alarm.cancel("two").should be_true
    Egui::SystemPorts::Alarm.cancel("two").should be_false
    select
    when ch.receive
      fail "cancelled alarm fired"
    when timeout 200.milliseconds
      # expected — nothing delivered
    end
  end

  it "replaces the job when the same id is rescheduled" do
    ch = Channel(String).new
    Egui::SystemPorts::Alarm.schedule("dup", Time.local + 100.milliseconds) do
      ch.send("first")
    end
    Egui::SystemPorts::Alarm.schedule("dup", Time.local + 40.milliseconds) do
      ch.send("second")
    end
    ch.receive.should eq "second"
    select
    when ch.receive
      fail "replaced job fired too"
    when timeout 300.milliseconds
      # expected
    end
  end

  it "fires overdue alarms immediately, once" do
    ch = Channel(String).new
    Egui::SystemPorts::Alarm.schedule("late", Time.local - 20.milliseconds) do |id|
      ch.send(id)
    end
    ch.receive.should eq "late"
    select
    when ch.receive
      fail "overdue alarm fired twice"
    when timeout 200.milliseconds
      # expected
    end
  end

  it "refuses to store an alarm the runner did not arm" do
    Egui::SystemPorts::Alarm.use(RefusingRunner.new)
    armed = Egui::SystemPorts::Alarm.schedule("x", Time.local + 1.minute) { }
    armed.should be_false
    Egui::SystemPorts::Alarm.scheduled?("x").should be_false
  end

  it "delivers through the runner's fire hook" do
    ch = Channel(String).new
    Egui::SystemPorts::Alarm.use(DeliveringRunner.new)
    Egui::SystemPorts::Alarm.schedule("hooked", Time.local + 1.minute) do |id|
      ch.send(id)
    end
    ch.receive.should eq "hooked"
  end

  it "reports job failures through last_error" do
    ch = Channel(Nil).new
    Egui::SystemPorts::Alarm.schedule("boom", Time.local + 30.milliseconds) do
      ch.send(nil)
      raise ArgumentError.new("job exploded")
    end
    ch.receive
    deadline = Time.instant + 2.seconds
    until Egui::SystemPorts::Alarm.last_error
      fail "last_error never set" if Time.instant > deadline
      sleep 10.milliseconds
    end
    Egui::SystemPorts::Alarm.last_error.should_not be_nil
    Egui::SystemPorts::Alarm.last_error.not_nil!.should contain "boom"
  end
end

describe Egui::SystemPorts::SoundAlarm do
  around_each do |block|
    block.run
    Egui::SystemPorts::Alarm.clear
    Egui::SystemPorts::Alarm.use
  end

  it "shares the registry and id space with Alarm" do
    ch = Channel(String).new
    Egui::SystemPorts::SoundAlarm.schedule("shared", Time.local + 30.milliseconds) do |id|
      ch.send(id)
    end
    Egui::SystemPorts::Alarm.scheduled?("shared").should be_true
    ch.receive.should eq "shared"
    Egui::SystemPorts::Alarm.scheduled?("shared").should be_false
  end

  it "arms runners with sound=true, Alarm with sound=false" do
    runner = FakeRunner.new
    Egui::SystemPorts::Alarm.use(runner)
    Egui::SystemPorts::Alarm.schedule("plain", Time.local + 1.minute) { }
    Egui::SystemPorts::SoundAlarm.schedule("ring", Time.local + 1.minute) { }
    runner.armed.should contain({"plain", false})
    runner.armed.should contain({"ring", true})
    Egui::SystemPorts::SoundAlarm.cancel("ring")
    runner.cancelled.should contain "ring"
  end

  it "requests the ring bundle, not the plain one" do
    runner = FakeRunner.new
    Egui::SystemPorts::Alarm.use(runner)
    Egui::SystemPorts::Alarm.request_permission.should be_true
    runner.requested.should eq false
    Egui::SystemPorts::SoundAlarm.request_permission.should be_true
    runner.requested.should eq true
  end

  it "reports permission status per bundle" do
    Egui::SystemPorts::Alarm.permission_status.should eq(
      Egui::SystemPorts::Alarm::Status::Unsupported)
    Egui::SystemPorts::SoundAlarm.permission_status.should eq(
      Egui::SystemPorts::Alarm::Status::Unsupported)
    runner = FakeRunner.new(
      Egui::SystemPorts::Alarm::Status::NeedsSettings)
    Egui::SystemPorts::Alarm.use(runner)
    Egui::SystemPorts::Alarm.permission_status.should eq(
      Egui::SystemPorts::Alarm::Status::NeedsSettings)
    Egui::SystemPorts::SoundAlarm.permission_status.should eq(
      Egui::SystemPorts::Alarm::Status::NeedsSettings)
  end
end
