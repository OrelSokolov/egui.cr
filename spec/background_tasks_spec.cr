require "spec"
require "../src/egui"

# SystemPorts::BackgroundTasks — the job-progress store and its OS
# surface. Headless: the fakes stand in for the native backend (the
# Android FGS bridge); the store semantics (refcount, throttle, frozen
# snapshots, the cancel fence, shadow mode) run for real.

private class FakeImpl < Egui::SystemPorts::BackgroundTasks::Implementation

  property created = [] of String
  property updates = [] of String
  property stops = 0
  property ok = true

  def supported? : Bool
    true
  end

  def create(title : String, text : String,
             actions : Array({id: Int32, title: String})) : Bool
    @created << "#{title}|#{text}|#{actions.map(&.[:id]).join(",")}"
    @ok
  end

  def update(title : String, text : String,
             actions : Array({id: Int32, title: String})) : Nil
    @updates << "#{title}|#{text}"
  end

  def stop : Nil
    @stops += 1
  end
end

private def bgt
  Egui::SystemPorts::BackgroundTasks
end

describe Egui::SystemPorts::BackgroundTasks do
  around_each do |block|
    block.run
    Egui::SystemPorts::BackgroundTasks.use # reset to the no-op default
  end

  it "starts the surface on the first active task and stops on drain" do
    impl = FakeImpl.new
    bgt.use(impl)

    bgt.start("hash", "Подсчёт хэшей", 100_i64)
    impl.created.size.should eq(1)
    impl.created.first.should contain("Подсчёт хэшей")
    impl.stops.should eq(0)
    bgt.owns_surface?.should be_true
    bgt.running?.should be_true

    bgt.finish("hash")
    impl.stops.should eq(1)
    bgt.owns_surface?.should be_false
    bgt.running?.should be_false
  end

  it "reports determinate progress as X из Y (Z%)" do
    impl = FakeImpl.new
    bgt.use(impl)

    bgt.start("hash", "Подсчёт хэшей", 100_i64)
    sleep 0.6.seconds # past PUSH_INTERVAL: the report must land
    bgt.report("hash", 34_i64)
    impl.updates.size.should eq(1)
    impl.updates.first.should contain("34 из 100 (34%)")

    # Frozen snapshot: the slice a frame took does not mutate under it
    slice = bgt.tasks
    bgt.report("hash", 99_i64)
    slice.first.done.should eq(34_i64)
    bgt.task("hash").not_nil!.percent.should eq(99)
  end

  it "throttles rapid reports to one push" do
    impl = FakeImpl.new
    bgt.use(impl)

    bgt.start("hash", "Подсчёт хэшей", 100_i64)
    10.times { |i| bgt.report("hash", i.to_i64 + 1) }
    impl.updates.size.should eq(0) # all inside the PUSH_INTERVAL window

    # A lifecycle event is unthrottled and lands immediately
    bgt.cancel("hash")
    impl.stops.should eq(1)
  end

  it "serializes concurrent tasks with an ещё-N tail" do
    impl = FakeImpl.new
    bgt.use(impl)

    bgt.start("hash", "Подсчёт хэшей", 10_i64)
    bgt.start("sync:1", "Синхронизация", 5_i64)
    # the second start force-pushes an update of its own
    impl.updates.size.should eq(1)
    sleep 0.6.seconds
    bgt.report("sync:1", 2_i64)
    impl.updates.size.should eq(2)
    impl.updates.last.should contain("Синхронизация")
    impl.updates.last.should contain("2 из 5 (40%)")
    impl.updates.last.should contain("ещё 1 задач")
  end

  it "is the cancel fence for jobs (notification «Стоп»)" do
    impl = FakeImpl.new
    bgt.use(impl)

    bgt.start("hash", "Подсчёт хэшей", 10_i64)
    bgt.canceled?("hash").should be_false

    bgt.enqueue_click(Egui::SystemPorts::BackgroundTasks::STOP_ID)
    bgt.canceled?("hash").should be_true
    bgt.task("hash").not_nil!.stopped?.should be_true

    # A report after cancellation stays terminal
    bgt.report("hash", 5_i64)
    bgt.canceled?("hash").should be_true
  end

  it "retries the surface on the next start after a refusal" do
    impl = FakeImpl.new
    impl.ok = false
    bgt.use(impl)

    bgt.start("hash", "Подсчёт хэшей", 10_i64)
    impl.created.size.should eq(1)
    bgt.owns_surface?.should be_false # shadow mode: the store lives
    bgt.running?.should be_true

    sleep 0.6.seconds
    bgt.report("hash", 1_i64)
    impl.updates.size.should eq(0) # nothing is posted in shadow mode

    impl.ok = true
    bgt.start("send:1", "Передача", 4_i64) # a fresh start retries
    impl.created.size.should eq(2)
    bgt.owns_surface?.should be_true
  end

  it "keeps a failure's error for the UI" do
    impl = FakeImpl.new
    bgt.use(impl)

    bgt.start("sync:1", "Синхронизация")
    bgt.fail("sync:1", "FTP::Error: connect")
    bgt.last_error.not_nil!.should contain("FTP::Error")
    bgt.running?.should be_false
  end

  it "bumps the version on every mutation" do
    v0 = bgt.version
    bgt.start("hash", "Подсчёт хэшей", 10_i64)
    v = bgt.version
    v.should be > v0
    bgt.report("hash", 1_i64)
    bgt.version.should be > v
  end
end
