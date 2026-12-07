require "spec"
require "../src/egui"

# SystemPorts::MobileTray — the tray's mobile twin: a persistent block
# in the Android notification area over a foreground service. Headless
# here: the fake stands in for the Android implementation (driver/
# mobile_tray_android.cr), recording the whole state bundles.

private class FakeMobileTray < Egui::SystemPorts::MobileTray::Implementation
  class_getter bundles = [] of {String?, String?, String}

  property start_ok = true
  property stopped = 0

  def supported?
    true
  end

  def create(title : String?, text : String?, actions : String) : Bool
    return false unless @start_ok
    FakeMobileTray.bundles << {title, text, actions}
    true
  end

  def update(title : String?, text : String?, actions : String) : Nil
    FakeMobileTray.bundles << {title, text, actions}
  end

  def stop : Nil
    @stopped += 1
  end
end

describe Egui::SystemPorts::MobileTray do
  around_each do |block|
    block.run
    Egui::SystemPorts::MobileTray.use
    FakeMobileTray.bundles.clear
  end

  it "is unsupported headless (the no-op default)" do
    Egui::SystemPorts::MobileTray.supported?.should be_false
    Egui::SystemPorts::MobileTray.create("app", "idle").should be_false
    Egui::SystemPorts::MobileTray.active?.should be_false
    Egui::SystemPorts::MobileTray.quit # safe when not live
  end

  it "creates, updates and stops through the implementation" do
    fake = FakeMobileTray.new
    Egui::SystemPorts::MobileTray.use(fake)
    Egui::SystemPorts::MobileTray.supported?.should be_true

    Egui::SystemPorts::MobileTray.create("EV Alarm", "не запущен",
      {110 => "Отключить"} of Int32 => String).should be_true
    Egui::SystemPorts::MobileTray.active?.should be_true

    # Signature-guarded by the port itself: identical state is not
    # re-pushed, mutations re-push the whole bundle.
    Egui::SystemPorts::MobileTray.set_text("не запущен")
    Egui::SystemPorts::MobileTray.set_title("EV Alarm")
    FakeMobileTray.bundles.size.should eq 1

    Egui::SystemPorts::MobileTray.set_text("дежурит · 29:59")
    Egui::SystemPorts::MobileTray.add_item(110, "Отключить") # no-op: same title
    Egui::SystemPorts::MobileTray.remove_item(999)           # no-op: unknown
    FakeMobileTray.bundles.size.should eq 2
    title, text, actions = FakeMobileTray.bundles.last
    title.should eq "EV Alarm"
    text.should eq "дежурит · 29:59"
    actions.should eq "110:Отключить"

    Egui::SystemPorts::MobileTray.quit
    Egui::SystemPorts::MobileTray.active?.should be_false
    fake.stopped.should eq 1
  end

  it "refuses to look live when the implementation refuses" do
    fake = FakeMobileTray.new
    fake.start_ok = false
    Egui::SystemPorts::MobileTray.use(fake)
    Egui::SystemPorts::MobileTray.create("app", "idle").should be_false
    Egui::SystemPorts::MobileTray.active?.should be_false
    # Mutations on a dead port are quiet no-ops, never native calls.
    Egui::SystemPorts::MobileTray.set_text("later")
    Egui::SystemPorts::MobileTray.add_item(1, "one")
    FakeMobileTray.bundles.should be_empty
  end

  it "routes action clicks through the queue" do
    fake = FakeMobileTray.new
    Egui::SystemPorts::MobileTray.use(fake)
    Egui::SystemPorts::MobileTray.create("EV Alarm", "дежурит",
      {110 => "Отключить"} of Int32 => String)

    got = [] of Int32
    Egui::SystemPorts::MobileTray.on_click { |id| got << id }
    Egui::SystemPorts::MobileTray.take_clicks.should be_empty

    # Both consumption styles: a registered handler fires as the click
    # lands; the queue stays the source of truth for update-drains.
    Egui::SystemPorts::MobileTray.enqueue_click(110)
    got.should eq [110]
    Egui::SystemPorts::MobileTray.take_clicks.should eq [110]
    Egui::SystemPorts::MobileTray.take_clicks.should be_empty

    Egui::SystemPorts::MobileTray.enqueue_click(110)
    Egui::SystemPorts::MobileTray.enqueue_click(111)
    Egui::SystemPorts::MobileTray.take_clicks.should eq [110, 111]
  end

  it "clears the whole action set with clear_items" do
    fake = FakeMobileTray.new
    Egui::SystemPorts::MobileTray.use(fake)
    Egui::SystemPorts::MobileTray.create("EV Alarm", "дежурит",
      {110 => "Отключить", 111 => "Открыть"} of Int32 => String)
    Egui::SystemPorts::MobileTray.clear_items
    _, _, actions = FakeMobileTray.bundles.last
    actions.should be_empty
  end
end
