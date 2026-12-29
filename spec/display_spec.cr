require "spec"
require "../src/egui"

describe Egui::DeviceType do
  it "parses the EGUI_DEVICE_TYPE values (mobile/ipad synonyms)" do
    Egui::DeviceType.parse("desktop").should eq(Egui::DeviceType::Desktop)
    Egui::DeviceType.parse("Phone").should eq(Egui::DeviceType::Phone)
    Egui::DeviceType.parse("mobile").should eq(Egui::DeviceType::Phone)
    Egui::DeviceType.parse("ipad").should eq(Egui::DeviceType::Tablet)
    Egui::DeviceType.parse("tv").should eq(Egui::DeviceType::Tv)
    Egui::DeviceType.parse("car").should eq(Egui::DeviceType::Car)
    Egui::DeviceType.parse("CarTablet").should eq(Egui::DeviceType::Car)
    Egui::DeviceType.parse("fridge").should be_nil
  end

  it "maps every type to a base size in its natural orientation" do
    Egui::DeviceType::Desktop.base_size.should eq(Egui::Vec2.new(1280.0, 800.0))
    Egui::DeviceType::Phone.base_size.should eq(Egui::Vec2.new(360.0, 760.0))
    Egui::DeviceType::Tablet.base_size.should eq(Egui::Vec2.new(820.0, 1180.0))
    Egui::DeviceType::Tv.base_size.should eq(Egui::Vec2.new(1920.0, 1080.0))
    Egui::DeviceType::Car.base_size.should eq(Egui::Vec2.new(1280.0, 720.0))
    Egui::DeviceType::Phone.natural_orientation
      .should eq(Egui::Orientation::Portrait)
    Egui::DeviceType::Tv.natural_orientation
      .should eq(Egui::Orientation::Landscape)
    Egui::DeviceType::Car.natural_orientation
      .should eq(Egui::Orientation::Landscape)
  end
end

describe Egui::Orientation do
  it "parses the EGUI_ORIENTATION values (axis synonyms included)" do
    Egui::Orientation.parse("portrait").should eq(Egui::Orientation::Portrait)
    Egui::Orientation.parse("vertical").should eq(Egui::Orientation::Portrait)
    Egui::Orientation.parse("landscape").should eq(Egui::Orientation::Landscape)
    Egui::Orientation.parse("horizontal").should eq(Egui::Orientation::Landscape)
    Egui::Orientation.parse("diagonal").should be_nil
  end
end

describe Egui::Device do
  it "finds presets case-insensitively (dashes/underscores equal)" do
    Egui::Device.find("iphone-15").should eq(Egui::Device.find("IPHONE_15"))
    Egui::Device.find("pixel-7").try(&.size)
      .should eq(Egui::Vec2.new(412.0, 915.0))
    Egui::Device.find("pixel-7").try(&.dpr).should eq(2.625)
    Egui::Device.find("car-tablet").try(&.size)
      .should eq(Egui::Vec2.new(1280.0, 720.0))
    Egui::Device.find("car-tablet").try(&.type).should eq(Egui::DeviceType::Car)
    Egui::Device.find("nokia-3310").should be_nil
  end
end

describe Egui::Display do
  # The mode is a process-wide singleton and the suite runs examples in
  # random order: restore the fresh-process state after EVERY example
  # here, or a forced phone/tablet mode leaks into whichever spec
  # builds the next Context (the coarse-pointer emulation, Display
  # #touch_first?). The examples below are self-contained.
  after_each { Egui::Display.reset }

  # Fresh process state: no env yet → NOT forced, the app's own run
  # size passes through untouched and the DPR follows the host. (Each
  # example starts from Display.reset — see the after_each above.)
  it "passes the app's own run size through while not forced" do
    Egui::Display.forced?.should be_false
    Egui::Display.apply(800, 600).should eq({800, 600})
    Egui::Display.dpr.should be_nil
  end

  # The app-side startup default (Egui.run's device_type: param): the
  # same forced state the env vars produce, minus the window resize.
  it "sets the app default device_type (run's param)" do
    Egui::Display.set_default(device_type: Egui::DeviceType::Phone)
    Egui::Display.forced?.should be_true
    Egui::Display.device.should be_nil
    Egui::Display.size.should eq(Egui::Vec2.new(360.0, 760.0))
    Egui::Display.apply(800, 600).should eq({360, 760})
  end

  it "loads EGUI_DEVICE (preset) and forces size + DPR" do
    ENV["EGUI_DEVICE"] = "pixel-7"
    begin
      Egui::Display.load_env
      Egui::Display.forced?.should be_true
      Egui::Display.device.try(&.name).should eq("pixel-7")
      Egui::Display.size.should eq(Egui::Vec2.new(412.0, 915.0))
      Egui::Display.dpr.should eq(2.625)
      Egui::Display.apply(800, 600).should eq({412, 915})
    ensure
      ENV.delete("EGUI_DEVICE")
    end
  end

  it "loads EGUI_DEVICE_TYPE + EGUI_RETINA + EGUI_ORIENTATION" do
    # Reset the runtime state the previous test left behind — the state
    # is a process singleton, and load_env must see a preset-less mode
    # to honor EGUI_DEVICE_TYPE.
    Egui::Display.device = nil
    Egui::Display.dpr = nil
    Egui::Display.orientation = nil
    ENV["EGUI_DEVICE_TYPE"] = "phone"
    ENV["EGUI_RETINA"] = "1"
    ENV["EGUI_ORIENTATION"] = "landscape"
    begin
      Egui::Display.load_env
      Egui::Display.device.should be_nil
      Egui::Display.device_type.should eq(Egui::DeviceType::Phone)
      # landscape swaps the phone's portrait base
      Egui::Display.size.should eq(Egui::Vec2.new(760.0, 360.0))
      Egui::Display.dpr.should eq(2.0)
      # physical pixels = logical × DPR ÷ host scale
      Egui::Display.pixel_size(1.0).should eq({1520, 720})
      Egui::Display.pixel_size(2.0).should eq({760, 360})
    ensure
      ENV.delete("EGUI_DEVICE_TYPE")
      ENV.delete("EGUI_RETINA")
      ENV.delete("EGUI_ORIENTATION")
    end
  end

  # Runtime change (the inspector path): the setter re-computes the
  # size immediately — SystemPorts::Window#set_size is the headless
  # no-op here, so the call itself is the smoke test.
  it "applies a runtime device change" do
    Egui::Display.dpr = nil # drop the RETINA=1 override from above
    Egui::Display.orientation = nil # drop the landscape override too
    Egui::Display.device = Egui::Device.find("ipad-pro").not_nil!
    Egui::Display.size.should eq(Egui::Vec2.new(1024.0, 1366.0))
    Egui::Display.dpr.should eq(2.0)
    Egui::Display.device = nil
    Egui::Display.device_type = Egui::DeviceType::Tv
    Egui::Display.size.should eq(Egui::Vec2.new(1920.0, 1080.0))
    Egui::Display.dpr.should be_nil
    # An unset DPR follows the HOST scale (the ppp fallback does too):
    # the footprint is the mode's logical size, not half of it.
    Egui::Display.pixel_size(2.0).should eq({1920, 1080})
    Egui::Display.pixel_size(1.0).should eq({1920, 1080})
    Egui::Display.orientation = Egui::Orientation::Portrait
    Egui::Display.size.should eq(Egui::Vec2.new(1080.0, 1920.0))
    Egui::Display.orientation = nil
  end

  # The runtime resize is fitted to the host screen (the
  # TV-preset-on-a-laptop case): fake Screen/Window ports record the
  # set_size call, the previous implementations are restored after.
  it "fits a runtime resize inside the host screen" do
    screen = Egui::SystemPorts::Screen.implementation
    window = Egui::SystemPorts::Window.implementation

    fake_screen = FitSpecScreen.new(Egui::Vec2.new(1000.0, 900.0), 2.0)
    fake_window = FitSpecWindow.new

    Egui::SystemPorts::Screen.use(fake_screen)
    Egui::SystemPorts::Window.use(fake_window)
    begin
      # Fresh state (chrome included): the mode is a process
      # singleton and the example order is random.
      Egui::Display.reset
      Egui::Display.orientation = nil # natural: desktop is landscape
      # Landscape mode on a landscape screen (1000×900): fill it.
      Egui::Display.device_type = Egui::DeviceType::Tv
      fake_window.sizes.last.should eq({1000, 900})
      # Portrait mode on a landscape screen: the emulated footprint,
      # unchanged when it fits.
      Egui::Display.device_type = Egui::DeviceType::Phone # 360×760
      fake_window.sizes.last.should eq({360, 760})
      # Portrait mode EXCEEDING the screen: clamped proportionally.
      Egui::Display.device = Egui::Device.find("ipad-pro").not_nil!
      # 1024×1366 (portrait, DPR 2) → scale = 900/1366 → 675×900.
      fake_window.sizes.last.should eq({675, 900})
    ensure
      Egui::SystemPorts::Screen.use(screen)
      Egui::SystemPorts::Window.use(window)
    end
  end

  # The inspector's open right column rides beside the viewport: a
  # forced window grows by the chrome width, so the app area keeps the
  # mode's true size (the sync itself is BaseInspector#before_update /
  # Context#sync_inspector_chrome — see inspector_panel_spec).
  it "adds the inspector's chrome width to a forced window footprint" do
    screen = Egui::SystemPorts::Screen.implementation
    window = Egui::SystemPorts::Window.implementation

    fake_screen = FitSpecScreen.new(Egui::Vec2.new(1000.0, 900.0), 2.0)
    fake_window = FitSpecWindow.new

    Egui::SystemPorts::Screen.use(fake_screen)
    Egui::SystemPorts::Window.use(fake_window)
    begin
      # Fresh state: the mode AND the chrome are process singletons —
      # an inspector spec that ran earlier may have left its panel's
      # footprint behind (random example order).
      Egui::Display.reset
      Egui::Display.device_type = Egui::DeviceType::Phone # 360×760
      fake_window.sizes.last.should eq({360, 760})
      # The panel opens → the window grows by its width (360 + 430).
      Egui::Display.chrome_width = 430.0
      fake_window.sizes.last.should eq({790, 760})
      # The panel closes → back to the emulated footprint.
      Egui::Display.chrome_width = 0.0
      fake_window.sizes.last.should eq({360, 760})
    ensure
      Egui::SystemPorts::Screen.use(screen)
      Egui::SystemPorts::Window.use(window)
    end
  end
end

# Fakes for the fit-to-screen spec above: a screen reporting a fixed
# geometry and a window port recording every set_size call.
class FitSpecScreen < Egui::SystemPorts::Screen::Implementation
  def initialize(@size : Egui::Vec2, @dpi_scale : Float64)
  end

  def size : Egui::Vec2?
    @size
  end

  def dpi_scale : Float64
    @dpi_scale
  end
end

class FitSpecWindow < Egui::SystemPorts::Window::Implementation
  getter sizes : Array({Int32, Int32}) = [] of {Int32, Int32}

  def set_size(width : Int32, height : Int32) : Nil
    @sizes << {width, height}
  end
end
