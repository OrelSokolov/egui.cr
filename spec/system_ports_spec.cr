require "spec"
require "../src/egui"

# Storage proxy shorthand for the describe below (blocks can't define
# constants).
SPSTORAGE = Egui::SystemPorts::Storage

# Headless system-port specs. Ports that touch the real desktop (file
# dialogs, MessageBox, notifications, OpenUrl) are NOT invoked here —
# they would open real windows / spawn apps on a desktop machine. The
# injectable ports are exercised through their defaults and recorders.
# AsyncDialogs IS exercised, with fake work procs instead of real
# dialog processes (same fiber path, no desktop needed).

class QuitRecorder < Egui::SystemPorts::Quit::Implementation
  getter count = 0

  def quit : Nil
    @count += 1
  end
end

class WindowRecorder < Egui::SystemPorts::Window::Implementation
  getter title = ""
  # recorded set_size calls — NOT an override of Implementation#size
  # (Vec2?): redefining that breaks the whole-suite compile's virtual
  # return type.
  getter last_set_size = {0, 0}
  getter icon = Bytes.new(0)
  getter icon_size = {0, 0}

  def set_title(title : String) : Nil
    @title = title
  end

  def set_size(width : Int32, height : Int32) : Nil
    @last_set_size = {width, height}
  end

  def set_icon(rgba : Bytes, width : Int32, height : Int32) : Nil
    @icon = rgba
    @icon_size = {width, height}
  end

  getter hidden = false
  getter shown = false

  def hide : Nil
    @hidden = true
    @shown = false
  end

  def show : Nil
    @shown = true
    @hidden = false
  end
end

describe Egui::SystemPorts do
  it "Quit delegates to the installed implementation" do
    recorder = QuitRecorder.new
    Egui::SystemPorts::Quit.use(recorder)
    Egui::SystemPorts::Quit.quit!
    recorder.count.should eq(1)
  ensure
    Egui::SystemPorts::Quit.use(Egui::SystemPorts::Quit::Implementation.new)
  end

  it "default Quit implementation is a headless no-op" do
    Egui::SystemPorts::Quit.quit! # must not raise
  end

  it "Clipboard default implementation round-trips in memory" do
    Egui::SystemPorts::Clipboard.text = "hello"
    Egui::SystemPorts::Clipboard.text.should eq("hello")
  ensure
    Egui::SystemPorts::Clipboard.use(Egui::SystemPorts::Clipboard::Implementation.new)
  end

  it "Window delegates to the installed implementation" do
    recorder = WindowRecorder.new
    Egui::SystemPorts::Window.use(recorder)
    Egui::SystemPorts::Window.set_title("demo")
    Egui::SystemPorts::Window.set_size(640, 480)
    px = Bytes[1, 2, 3, 255]
    Egui::SystemPorts::Window.set_icon(px, 1, 1)
    recorder.title.should eq("demo")
    recorder.last_set_size.should eq({640, 480})
    recorder.icon.should eq(px)
    recorder.icon_size.should eq({1, 1})
  ensure
    Egui::SystemPorts::Window.use(Egui::SystemPorts::Window::Implementation.new)
  end

  it "default Window implementation is a headless no-op" do
    Egui::SystemPorts::Window.set_title("x")
    Egui::SystemPorts::Window.minimize
    Egui::SystemPorts::Window.maximize
    Egui::SystemPorts::Window.restore
    Egui::SystemPorts::Window.toggle_fullscreen
    Egui::SystemPorts::Window.fullscreen?.should be_false
  end

  it "set_fullscreen is idempotent and fullscreen? reads recorded state" do
    Egui::SystemPorts::Window.set_fullscreen(true)
    Egui::SystemPorts::Window.fullscreen?.should be_false # headless: no-op
    Egui::SystemPorts::Window.fullscreen = true
    Egui::SystemPorts::Window.fullscreen?.should be_true
    Egui::SystemPorts::Window.set_fullscreen(false) # must not raise
  ensure
    Egui::SystemPorts::Window.fullscreen = false # recorded, == headless
  end

  it "FullscreenChanged drains through Events.take" do
    Egui::SystemPorts::Events.enqueue(
      Egui::SystemPorts::Events::FullscreenChanged.new(true))
    events = Egui::SystemPorts::Events.take
    found = events.any? do |e|
      e.is_a?(Egui::SystemPorts::Events::FullscreenChanged) && e.fullscreen
    end
    found.should be_true
  end

  it "hide/show delegate to the implementation and record the hidden state" do
    recorder = WindowRecorder.new
    Egui::SystemPorts::Window.use(recorder)
    Egui::SystemPorts::Window.hidden?.should be_false
    Egui::SystemPorts::Window.hide
    recorder.hidden.should be_true
    Egui::SystemPorts::Window.hidden?.should be_true
    Egui::SystemPorts::Window.show
    recorder.shown.should be_true
    Egui::SystemPorts::Window.hidden?.should be_false
    # backend reports (the sokol driver's quit interception) land here
    Egui::SystemPorts::Window.hidden = true
    Egui::SystemPorts::Window.hidden?.should be_true
  ensure
    Egui::SystemPorts::Window.use(Egui::SystemPorts::Window::Implementation.new)
    Egui::SystemPorts::Window.hidden = false
    Egui::SystemPorts::Events.take # hide/show now report themselves
  end

  it "VisibilityChanged drains through Events.take" do
    Egui::SystemPorts::Events.enqueue(
      Egui::SystemPorts::Events::VisibilityChanged.new(true))
    events = Egui::SystemPorts::Events.take
    found = events.any? do |e|
      e.is_a?(Egui::SystemPorts::Events::VisibilityChanged) && e.hidden
    end
    found.should be_true
  end

  it "default Screen implementation is headless" do
    Egui::SystemPorts::Screen.size.should be_nil
    Egui::SystemPorts::Screen.dpi_scale.should eq(1.0)
  end

  it "UserDirs resolves platform base dirs with spec defaults" do
    home = Egui::SystemPorts::UserDirs.home
    home.should_not be_empty
    {% if flag?(:win32) %}
      Egui::SystemPorts::UserDirs.config.should eq(ENV["APPDATA"]? || home)
      Egui::SystemPorts::UserDirs.data.should eq(ENV["LOCALAPPDATA"]? || Egui::SystemPorts::UserDirs.config)
      Egui::SystemPorts::UserDirs.cache.should eq(File.join(Egui::SystemPorts::UserDirs.data, "cache"))
    {% elsif flag?(:darwin) %}
      Egui::SystemPorts::UserDirs.config.should eq(File.join(home, "Library/Application Support"))
      Egui::SystemPorts::UserDirs.data.should eq(File.join(home, "Library/Application Support"))
      Egui::SystemPorts::UserDirs.cache.should eq(File.join(home, "Library/Caches"))
      Egui::SystemPorts::UserDirs.documents.should eq(File.join(home, "Documents"))
    {% else %}
      Egui::SystemPorts::UserDirs.config.should eq(File.join(home, ".config"))
      Egui::SystemPorts::UserDirs.data.should eq(File.join(home, ".local/share"))
      Egui::SystemPorts::UserDirs.cache.should eq(File.join(home, ".cache"))
    {% end %}
  end

  {% if flag?(:win32) %}
    it "file dialogs use the installed native runner (no subprocess)" do
      calls = [] of {Bool, Bool, String, Array(String), String?, String?}
      Egui::SystemPorts::Dialogs.use_native_dialogs do |save, multiple, title, filters, dir, name|
        calls << {save, multiple, title, filters, dir, name}
        save ? "C:\\saved.txt" : "C:\\opened.txt"
      end
      got = [] of String?
      Egui::SystemPorts::OpenFileDialog.show(
        title: "Pick", filters: ["*.png"], directory: "C:\\tmp") { |p| got << p }
      Egui::SystemPorts::SaveFileDialog.show(
        title: "Save", default_name: "out.png") { |p| got << p }
      drain_async_dialogs
      got.should eq(["C:\\opened.txt", "C:\\saved.txt"])
      calls.size.should eq(2)
      calls[0][0].should be_false
      calls[0][1].should be_false
      calls[0][3].should eq(["*.png"])
      calls[0][4].should eq("C:\\tmp")
      calls[1][0].should be_true
      calls[1][5].should eq("out.png")
    ensure
      Egui::SystemPorts::Dialogs.use_native_dialogs
    end

    it "show_multiple passes the multiple flag and splits the joined result" do
      calls = [] of {Bool, Bool}
      Egui::SystemPorts::Dialogs.use_native_dialogs do |save, multiple, title, filters, dir, name|
        calls << {save, multiple}
        "C:\\a.txt\nC:\\b.txt"
      end
      got = [] of Array(String)?
      Egui::SystemPorts::OpenFileDialog.show_multiple { |paths| got << paths }
      drain_async_dialogs
      got.should eq([["C:\\a.txt", "C:\\b.txt"]])
      calls.should eq([{false, true}])
    ensure
      Egui::SystemPorts::Dialogs.use_native_dialogs
    end

    it "Dialogs.which finds PATHEXT executables on PATH" do
      Egui::SystemPorts::Dialogs.which("powershell").should_not be_nil
      Egui::SystemPorts::Dialogs.which("surely-not-a-real-tool-xyz").should be_nil
    end

    it "Dialogs.run_powershell round-trips stdout via EncodedCommand" do
      Egui::SystemPorts::Dialogs.run_powershell("Write-Output 'ok'").should eq("ok")
    end

    it "UserDirs.documents resolves a real known folder" do
      docs = Egui::SystemPorts::UserDirs.documents
      docs.should_not be_nil
      File.directory?(docs.not_nil!).should be_true
    end
  {% end %}

  it "Fonts lists per-platform candidates, best-first" do
    paths = Egui::SystemPorts::Fonts.search_paths
    paths.should_not be_empty
    paths.all? { |p| p.ends_with?(".ttf") }.should be_true
    # The platform list must be one coherent set, not a mix.
    {% if flag?(:win32) %}
      paths.first.should eq("C:\\Windows\\Fonts\\segoeui.ttf")
    {% elsif flag?(:darwin) %}
      paths.first.should eq("/System/Library/Fonts/SFNS.ttf")
    {% else %}
      paths.first.should eq("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
    {% end %}
  end
end

# A minimal JSON::Serializable config type for the AppConfig specs.
class SpecSettings
  include JSON::Serializable
  property theme : String = "dark"

  def initialize(@theme : String = "dark")
  end
end

def with_temp_base(&) : Nil
  dir = File.join(Dir.tempdir, "egui-appconfig-spec-#{rand(UInt64::MAX).to_s(16)}")
  Egui::SystemPorts::AppConfig.use(dir)
  begin
    yield dir
  ensure
    Egui::SystemPorts::AppConfig.use(nil)
    FileUtils.rm_rf(dir)
  end
end

describe Egui::SystemPorts::AppConfig do
  it "namespaces configs by app, key → .json" do
    with_temp_base do |dir|
      Egui::SystemPorts::AppConfig.path("notepad")
        .should eq File.join(dir, "notepad", "settings.json")
      Egui::SystemPorts::AppConfig.path("notepad", "profiles")
        .should eq File.join(dir, "notepad", "profiles.json")
      Egui::SystemPorts::AppConfig.path("notepad", "keep.json")
        .should eq File.join(dir, "notepad", "keep.json")
    end
  end

  it "places configs in the platform user config dir by default" do
    Egui::SystemPorts::AppConfig.path("notepad")
      .should eq File.join(Egui::SystemPorts::UserDirs.config,
        "notepad", "settings.json")
  end

  it "load yields the default for a missing file" do
    with_temp_base do |dir|
      Egui::SystemPorts::AppConfig.load("notepad",
        SpecSettings.new).theme.should eq "dark"
    end
  end

  it "load yields the default for corrupt JSON" do
    with_temp_base do |dir|
      path = Egui::SystemPorts::AppConfig.path("notepad")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "{ not json")
      Egui::SystemPorts::AppConfig.load("notepad",
        SpecSettings.new).theme.should eq "dark"
    end
  end

  it "save → load round-trips through the user dir" do
    with_temp_base do |dir|
      settings = SpecSettings.new("light")
      Egui::SystemPorts::AppConfig.save("notepad", settings)
      File.exists?(Egui::SystemPorts::AppConfig.path("notepad")).should be_true
      Egui::SystemPorts::AppConfig.load("notepad",
        SpecSettings.new).theme.should eq "light"
    end
  end
end

# Drain any leftover async-dialog requests so worker fibers can't
# leak across tests.
def drain_async_dialogs : Nil
  50.times do
    Egui::SystemPorts::AsyncDialogs.pump_pass
    break unless Egui::SystemPorts::AsyncDialogs.pending?
  end
end

class TrayRecorder < Egui::SystemPorts::Tray::Implementation
  getter created = false
  getter items = Hash(Int32, Egui::SystemPorts::Tray::TrayItem).new
  getter separators = [] of Int32
  getter removed = [] of Int32
  getter icon : Egui::SystemPorts::Tray::IconSource?
  # Unified menu-mutation order ("i:ID" / "s:ID" / "r:ID") — the
  # default tail's stick-to-the-end contract asserts on it.
  getter log = [] of String

  def supported? : Bool
    true
  end

  def create(icon, title, tooltip) : Nil
    @created = true
    @icon = icon
  end

  def add_item(item : Egui::SystemPorts::Tray::TrayItem) : Nil
    @items[item.id] = item
    @log << "i:#{item.id}"
  end

  def add_separator(id : Int32) : Nil
    @separators << id
    @log << "s:#{id}"
  end

  def remove_item(id : Int32) : Nil
    @removed << id
    @log << "r:#{id}"
  end
end

describe Egui::SystemPorts::Tray do
  it "TrayItem models separators, checkables and submenu parents" do
    item = Egui::SystemPorts::Tray::TrayItem.new(7, "Toggle", checkable: true, checked: true, parent_id: 3)
    item.separator?.should be_false
    item.checkable.should be_true
    item.checked.should be_true
    item.parent_id.should eq(3)
    item.checked = false

    Egui::SystemPorts::Tray::TrayItem.new(8, "-").separator?.should be_true
  end

  it "IconSource carries bytes + format with helpers" do
    icon = Egui::SystemPorts::Tray::IconSource.png(Bytes[1, 2, 3])
    icon.png?.should be_true
    icon.svg?.should be_false
    icon.ico?.should be_false
    icon.bytes.should eq(Bytes[1, 2, 3])
    Egui::SystemPorts::Tray::IconSource.ico(Bytes.new(0)).ico?.should be_true
  end

  it "delegates to the installed implementation" do
    recorder = TrayRecorder.new
    Egui::SystemPorts::Tray.use(recorder)
    Egui::SystemPorts::Tray.supported?.should be_true

    icon = Egui::SystemPorts::Tray::IconSource.png(Bytes[1])
    Egui::SystemPorts::Tray.create(icon: icon, tooltip: "t")
    Egui::SystemPorts::Tray.add_item(1, "One")
    Egui::SystemPorts::Tray.add_item(2, "Nested", parent_id: 1)
    Egui::SystemPorts::Tray.add_separator(10)
    Egui::SystemPorts::Tray.remove_item(1)

    recorder.created.should be_true
    recorder.icon.should eq(icon)
    recorder.items[2].parent_id.should eq(1)
    # The default tail (create) is lifted and re-placed around every
    # NEW root entry, then rides after the user's separator; the
    # submenu item forwards without the dance.
    recorder.removed.should eq([
      Egui::SystemPorts::Tray::HIDE_SHOW_ID,
      Egui::SystemPorts::Tray::DEFAULT_SEPARATOR_ID,
      Egui::SystemPorts::Tray::QUIT_ID,
      Egui::SystemPorts::Tray::HIDE_SHOW_ID,
      Egui::SystemPorts::Tray::DEFAULT_SEPARATOR_ID,
      Egui::SystemPorts::Tray::QUIT_ID,
      1,
    ])
    recorder.separators.should eq([
      Egui::SystemPorts::Tray::DEFAULT_SEPARATOR_ID,
      Egui::SystemPorts::Tray::DEFAULT_SEPARATOR_ID,
      10,
      Egui::SystemPorts::Tray::DEFAULT_SEPARATOR_ID,
    ])
  ensure
    Egui::SystemPorts::Tray.use(Egui::SystemPorts::Tray::Implementation.new)
    Egui::SystemPorts::Tray.quit
    Egui::SystemPorts::Tray.take_clicks
  end

  it "built-in default tail: installed on create, kept last, clicks handled" do
    recorder = TrayRecorder.new
    Egui::SystemPorts::Tray.use(recorder)
    Egui::SystemPorts::Window.hidden = false
    Egui::SystemPorts::Tray.create

    recorder.items[Egui::SystemPorts::Tray::HIDE_SHOW_ID].title.should eq("Hide app")
    recorder.items[Egui::SystemPorts::Tray::QUIT_ID].title.should eq("Quit")

    # Updates to a known root id forward to the implementation (that
    # IS the retitle path) without the tail dance.
    Egui::SystemPorts::Tray.add_item(1, "One")
    log_size = recorder.log.size
    Egui::SystemPorts::Tray.add_item(1, "One (updated)")
    recorder.log.size.should eq(log_size + 1)
    recorder.log.last.should eq("i:1")

    # A NEW root item lands before the re-placed tail.
    Egui::SystemPorts::Tray.add_item(2, "Two")
    recorder.log.last(3).should eq([
      "i:#{Egui::SystemPorts::Tray::HIDE_SHOW_ID}",
      "s:#{Egui::SystemPorts::Tray::DEFAULT_SEPARATOR_ID}",
      "i:#{Egui::SystemPorts::Tray::QUIT_ID}",
    ])

    # Removing a built-in id is a no-op — the set is mandatory.
    Egui::SystemPorts::Tray.remove_item(Egui::SystemPorts::Tray::QUIT_ID)
    recorder.log.size.should eq(log_size + 1 + 7)

    # Built-in clicks toggle the window, retitle, and never reach the
    # app's queue/handler.
    Egui::SystemPorts::Tray.enqueue_click(Egui::SystemPorts::Tray::HIDE_SHOW_ID)
    Egui::SystemPorts::Window.hidden?.should be_true
    recorder.items[Egui::SystemPorts::Tray::HIDE_SHOW_ID].title.should eq("Show app")
    Egui::SystemPorts::Tray.take_clicks.should be_empty
    Egui::SystemPorts::Events.take.should contain(
      Egui::SystemPorts::Events::VisibilityChanged.new(true))

    Egui::SystemPorts::Tray.enqueue_click(Egui::SystemPorts::Tray::HIDE_SHOW_ID)
    Egui::SystemPorts::Window.hidden?.should be_false
    recorder.items[Egui::SystemPorts::Tray::HIDE_SHOW_ID].title.should eq("Hide app")

    # Per-frame sync retitles after visibility changes from other paths.
    Egui::SystemPorts::Window.hide
    Egui::SystemPorts::Tray.sync_default_items
    recorder.items[Egui::SystemPorts::Tray::HIDE_SHOW_ID].title.should eq("Show app")

    # The built-in Quit forwards to the Quit port.
    quit_recorder = QuitRecorder.new
    Egui::SystemPorts::Quit.use(quit_recorder)
    Egui::SystemPorts::Tray.enqueue_click(Egui::SystemPorts::Tray::QUIT_ID)
    quit_recorder.count.should eq(1)
    Egui::SystemPorts::Tray.take_clicks.should be_empty

    # Localization retitles live items.
    Egui::SystemPorts::Tray.default_titles(
      hide: "Скрыть приложение", show: "Показать приложение", quit: "Выход")
    recorder.items[Egui::SystemPorts::Tray::HIDE_SHOW_ID].title
      .should eq("Показать приложение") # the window is hidden right now
    recorder.items[Egui::SystemPorts::Tray::QUIT_ID].title.should eq("Выход")
  ensure
    Egui::SystemPorts::Tray.use(Egui::SystemPorts::Tray::Implementation.new)
    Egui::SystemPorts::Quit.use(Egui::SystemPorts::Quit::Implementation.new)
    Egui::SystemPorts::Window.hidden = false
    Egui::SystemPorts::Events.take
    Egui::SystemPorts::Tray.quit
    Egui::SystemPorts::Tray.on_click { }
    Egui::SystemPorts::Tray.take_clicks
  end

  it "default implementation is a headless no-op and unsupported" do
    Egui::SystemPorts::Tray.supported?.should be_false
    Egui::SystemPorts::Tray.create # must not raise
  end

  it "close-to-tray gate: active? tracks create/quit, hide_on_close defaults on" do
    Egui::SystemPorts::Tray.quit # reset state leaked by earlier specs
    Egui::SystemPorts::Tray.hide_on_close?.should be_true
    Egui::SystemPorts::Tray.active?.should be_false
    Egui::SystemPorts::Tray.create
    Egui::SystemPorts::Tray.active?.should be_true
    Egui::SystemPorts::Tray.quit
    Egui::SystemPorts::Tray.active?.should be_false
    Egui::SystemPorts::Tray.hide_on_close = false
    Egui::SystemPorts::Tray.hide_on_close?.should be_false
  ensure
    Egui::SystemPorts::Tray.hide_on_close = true
    Egui::SystemPorts::Tray.quit
  end

  it "enqueue_click queues ids, fires the handler, take_clicks drains" do
    fired = [] of Int32
    Egui::SystemPorts::Tray.on_click { |id| fired << id }
    Egui::SystemPorts::Tray.enqueue_click(5)
    Egui::SystemPorts::Tray.enqueue_click(6)
    fired.should eq([5, 6])
    Egui::SystemPorts::Tray.take_clicks.should eq([5, 6])
    Egui::SystemPorts::Tray.take_clicks.should be_empty # drained
  ensure
    Egui::SystemPorts::Tray.on_click { }
  end
end

describe Egui::SystemPorts::Events do
  it "enqueue → take round-trips and drains" do
    Egui::SystemPorts::Events.enqueue(
      Egui::SystemPorts::Events::RotationChanged.new(Egui::Orientation::Landscape))
    Egui::SystemPorts::Events.pending?.should be_true
    Egui::SystemPorts::Events.take.should eq([
      Egui::SystemPorts::Events::RotationChanged.new(Egui::Orientation::Landscape)])
    Egui::SystemPorts::Events.pending?.should be_false
    Egui::SystemPorts::Events.take.should be_empty # drained
  end

  it "on_event fires as the event arrives (outside the queue lock)" do
    fired = [] of Egui::SystemPorts::Events::Event
    Egui::SystemPorts::Events.on_event { |e| fired << e }
    Egui::SystemPorts::Events.enqueue(
      Egui::SystemPorts::Events::RotationChanged.new(Egui::Orientation::Portrait))
    fired.size.should eq(1)
    rot = fired[0]
    rot.should be_a(Egui::SystemPorts::Events::RotationChanged)
    rot.as(Egui::SystemPorts::Events::RotationChanged).orientation
      .should eq(Egui::Orientation::Portrait)
    # the event is queued regardless — take is the primary contract
    Egui::SystemPorts::Events.take.size.should eq(1)
  ensure
    Egui::SystemPorts::Events.on_event { }
  end
end

describe Egui::SystemPorts::Screen do
  it "orientation records the last report and answers it back" do
    Egui::SystemPorts::Screen.orientation.should be_nil # headless default
    Egui::SystemPorts::Screen.orientation = Egui::Orientation::Landscape
    Egui::SystemPorts::Screen.orientation.should eq(Egui::Orientation::Landscape)
  ensure
    Egui::SystemPorts::Screen.orientation = Egui::Orientation::Portrait
  end
end

describe Egui::SystemPorts::AsyncDialogs do
  it "OpenFileDialog.split_paths parses the newline-joined wire format" do
    Egui::SystemPorts::OpenFileDialog.split_paths("a.png\nb.png\nc.png")
      .should eq(["a.png", "b.png", "c.png"])
    # a trailing separator (osascript's linefeed loop) drops out
    Egui::SystemPorts::OpenFileDialog.split_paths("a.png\n")
      .should eq(["a.png"])
    Egui::SystemPorts::OpenFileDialog.split_paths("").should be_nil
    Egui::SystemPorts::OpenFileDialog.split_paths(nil).should be_nil
  end

  it "delivers the result via callback during a scheduler pass" do
    got = [] of String?
    Egui::SystemPorts::AsyncDialogs.start(-> { "picked.png" }, ->(path : String?) { got << path })
    Egui::SystemPorts::AsyncDialogs.pending?.should be_true
    got.should be_empty

    Egui::SystemPorts::AsyncDialogs.pump_pass
    got.should eq(["picked.png"])
    Egui::SystemPorts::AsyncDialogs.pending?.should be_false
  end

  it "delivers nil for a cancelled/failed dialog" do
    got = [] of String?
    Egui::SystemPorts::AsyncDialogs.start(-> { nil.as(String?) }, ->(path : String?) { got << path })
    Egui::SystemPorts::AsyncDialogs.pump_pass
    got.should eq([nil])
  end

  it "does not block the frame while the dialog is open" do
    got = [] of String?
    Egui::SystemPorts::AsyncDialogs.start(
      -> { sleep 50.milliseconds; "slow.png" },
      ->(path : String?) { got << path })

    # A pass while the worker fiber is still waiting must return
    # in ~1ms (the bounded scheduler pass), not after the worker.
    start = Time.instant
    Egui::SystemPorts::AsyncDialogs.pump_pass
    (Time.instant - start).total_milliseconds.should be < 50
    got.should be_empty
    Egui::SystemPorts::AsyncDialogs.pending?.should be_true

    # Later passes deliver as soon as the work finishes.
    100.times do
      Egui::SystemPorts::AsyncDialogs.pump_pass
      break unless Egui::SystemPorts::AsyncDialogs.pending?
    end
    got.should eq(["slow.png"])
  ensure
    drain_async_dialogs
  end

  it "delivers multiple concurrent requests in completion order" do
    got = [] of String?
    Egui::SystemPorts::AsyncDialogs.start(-> { "a.png" }, ->(p : String?) { got << p })
    Egui::SystemPorts::AsyncDialogs.start(-> { "b.png" }, ->(p : String?) { got << p })
    100.times do
      Egui::SystemPorts::AsyncDialogs.pump_pass
      break if got.size == 2
    end
    got.should eq(["a.png", "b.png"])
  end

  it "pump is a no-op (and instant) when idle" do
    Egui::SystemPorts::AsyncDialogs.pending?.should be_false
    Egui::SystemPorts::AsyncDialogs.pump_pass # must not raise / block
  end
end

# Dir.tmpdir (Ruby) has no Crystal stdlib twin: a unique dir that
# exists for the block and is swept afterwards. Top-level def — blocks
# can't declare methods either.
def storage_tmpdir(&)
  dir = File.tempname("egui_storage_spec", ".d")
  Dir.mkdir(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_r(dir) if Dir.exists?(dir)
  end
end

describe Egui::SystemPorts::Storage do
  # Desktop branch: the proxy delegates to File/Dir — same contract,
  # real temp dirs, no android flag. (SPSTORAGE declared at file top.)

  it "classifies handles and validates picks (desktop: any path)" do
    SPSTORAGE.content_uri?("content://x/tree/y").should be_true
    SPSTORAGE.content_uri?("/tmp/x").should be_false
    SPSTORAGE.allowed?("/tmp/anywhere").should be_true
    storage_tmpdir do |dir|
      SPSTORAGE.resolve_pick(dir).should eq(dir)
    end
    SPSTORAGE.resolve_pick(nil).should be_nil
    SPSTORAGE.resolve_pick("").should be_nil
  end

  it "stats, lists and resolves nodes" do
    storage_tmpdir do |dir|
      File.write(File.join(dir, "a.txt"), "hello")
      Dir.mkdir(File.join(dir, "sub"))
      File.write(File.join(dir, "sub", "b.bin"), "\x00\x01")

      root = SPSTORAGE.stat(dir).not_nil!
      root.dir.should be_true
      root.name.should eq(File.basename(dir))

      names = SPSTORAGE.entries(dir).not_nil!.map(&.name).sort
      names.should eq(["a.txt", "sub"])

      file = SPSTORAGE.child(dir, "a.txt").not_nil!
      file.dir.should be_false
      file.size.should eq(5)

      nested = SPSTORAGE.resolve(dir, "sub/b.bin").not_nil!
      nested.dir.should be_false
      nested.size.should eq(2)
      SPSTORAGE.resolve(dir, "sub/missing").should be_nil
      SPSTORAGE.resolve(dir, "../escape").should be_nil # ".." dropped
      SPSTORAGE.exists?(File.join(dir, "a.txt")).should be_true
      SPSTORAGE.exists?(File.join(dir, "nope")).should be_false
    end
  end

  it "carries the capture date: taken defaults to unknown, taken_time falls back to mtime" do
    storage_tmpdir do |dir|
      path = File.join(dir, "a.txt")
      File.write(path, "hello")
      e = SPSTORAGE.stat(path).not_nil!
      e.taken.should eq(0)
      e.taken_time.should eq(e.mtime)
      d = e.with_taken(1_600_000_000_i64)
      d.taken_time.should eq(1_600_000_000_i64)
      d.name.should eq(e.name)
      d.handle.should eq(e.handle)
      d.size.should eq(e.size)
      e.taken.should eq(0) # a record is a value: the original is untouched
    end
  end

  it "reads in chunks and writes/appends" do
    storage_tmpdir do |dir|
      path = File.join(dir, "f.bin")
      SPSTORAGE.write(path, Bytes[1, 2, 3]).should be_true
      SPSTORAGE.read_chunk(path, 0, 2).should eq(Bytes[1, 2])
      SPSTORAGE.read_chunk(path, 2, 10).should eq(Bytes[3])
      SPSTORAGE.read_chunk(path, 10, 4).should eq(Bytes.empty) # EOF
      chunks = [] of Bytes
      SPSTORAGE.each_chunk(path) { |c| chunks << c.dup }
      chunks.sum(&.size).should eq(3)
      SPSTORAGE.read_bytes(path).should eq(Bytes[1, 2, 3])
      SPSTORAGE.read_text(path).should eq(String.new(Bytes[1, 2, 3]))

      SPSTORAGE.append_rel(dir, "f.bin", Bytes[4])
      SPSTORAGE.read_bytes(path).should eq(Bytes[1, 2, 3, 4])
      SPSTORAGE.write_rel(dir, "f.bin", Bytes[9])
      SPSTORAGE.read_bytes(path).should eq(Bytes[9])
    end
  end

  it "creates, renames, deletes and mkdir_rel's composites" do
    storage_tmpdir do |dir|
      SPSTORAGE.create(dir, "newdir", true).should eq(File.join(dir, "newdir"))
      # existing name → nil (providers would "(1)"-rename a duplicate)
      SPSTORAGE.create(dir, "newdir", true).should be_nil
      SPSTORAGE.create(dir, "newdir", false).should be_nil

      file = SPSTORAGE.create(dir, "doc.txt", false).not_nil!
      SPSTORAGE.stat(file).not_nil!.dir.should be_false

      renamed = SPSTORAGE.rename(file, "doc2.txt").not_nil!
      File.exists?(File.join(dir, "doc.txt")).should be_false
      SPSTORAGE.stat(renamed).not_nil!.name.should eq("doc2.txt")

      nested = SPSTORAGE.mkdir_rel(dir, "x/y/z").not_nil!
      File.directory?(nested).should be_true
      SPSTORAGE.write_rel(dir, "x/y/z/deep.txt", Bytes[7]).should be_true
      File.exists?(File.join(dir, "x", "y", "z", "deep.txt")).should be_true

      SPSTORAGE.delete(renamed).should be_true
      SPSTORAGE.exists?(renamed).should be_false
      SPSTORAGE.delete(renamed).should be_true # idempotent
    end
  end

  it "display_name is the basename" do
    storage_tmpdir do |dir|
      SPSTORAGE.display_name(File.join(dir, "name.txt")).should eq("name.txt")
      SPSTORAGE.display_name(dir).should eq(File.basename(dir))
    end
  end
end

# FileImport port shorthand for the describe below.
SPIMPORT = Egui::SystemPorts::FileImport

describe Egui::SystemPorts::FileImport do
  # Desktop branch: real temp dirs on both sides of the copy — same
  # contract the SAF branch routes through the tree* bridge.

  it "imports a file and reports its name in the folder" do
    storage_tmpdir do |src|
      storage_tmpdir do |dst|
        File.write(File.join(src, "photo.jpg"), "data")
        SPIMPORT.import(File.join(src, "photo.jpg"), dst)
          .should eq("photo.jpg")
        File.read(File.join(dst, "photo.jpg")).should eq("data")
      end
    end
  end

  it "streams chunk-crossing files whole (size is verified)" do
    storage_tmpdir do |src|
      storage_tmpdir do |dst|
        path = File.join(src, "big.bin")
        File.write(path, Bytes.new(3 * Egui::SystemPorts::FileImport::CHUNK // 2))
        SPIMPORT.import(path, dst).should eq("big.bin")
        SPSTORAGE.stat(File.join(dst, "big.bin")).not_nil!
          .size.should eq(3 * Egui::SystemPorts::FileImport::CHUNK // 2)
      end
    end
  end

  it "imports a zero-byte source (no chunks to stream)" do
    storage_tmpdir do |src|
      storage_tmpdir do |dst|
        path = File.join(src, "empty.txt")
        File.touch(path)
        SPIMPORT.import(path, dst).should eq("empty.txt")
        SPSTORAGE.stat(File.join(dst, "empty.txt")).not_nil!.size.should eq(0)
      end
    end
  end

  it "suffixes name collisions (extension kept)" do
    storage_tmpdir do |src|
      storage_tmpdir do |dst|
        File.write(File.join(src, "a.txt"), "one")
        File.write(File.join(dst, "a.txt"), "old")
        File.write(File.join(dst, "a 2.txt"), "older")
        SPIMPORT.import(File.join(src, "a.txt"), dst).should eq("a 3.txt")
        File.read(File.join(dst, "a 3.txt")).should eq("one")
        File.read(File.join(dst, "a.txt")).should eq("old") # untouched
      end
    end
  end

  it "fail-soft: missing source, source dir, dst not a dir" do
    storage_tmpdir do |src|
      storage_tmpdir do |dst|
        SPIMPORT.import(File.join(src, "nope"), dst).should be_nil
        SPIMPORT.import(src, dst).should be_nil
        SPIMPORT.import(src, File.join(dst, "missing")).should be_nil
      end
    end
  end
end



# Network port shorthand for the describe below.
SPNET = Egui::SystemPorts::Network

describe Egui::SystemPorts::Network do
  it "maps the Android bridge flags" do
    SPNET.from_android_flags(-1).should eq(Egui::SystemPorts::Network::State::Unknown)
    SPNET.from_android_flags(0).should eq(Egui::SystemPorts::Network::State::Offline)
    # radio on but not associated is not a connection
    SPNET.from_android_flags(Egui::SystemPorts::Android::NET_WIFI_RADIO)
         .should eq(Egui::SystemPorts::Network::State::Offline)
    # online without Wi-Fi (cellular, adapter) → Other
    SPNET.from_android_flags(Egui::SystemPorts::Android::NET_ONLINE)
         .should eq(Egui::SystemPorts::Network::State::Other)
    # associated Wi-Fi wins over "just online"
    SPNET.from_android_flags(Egui::SystemPorts::Android::NET_ONLINE |
                             Egui::SystemPorts::Android::NET_WIFI_CONNECTED |
                             Egui::SystemPorts::Android::NET_WIFI_RADIO)
         .should eq(Egui::SystemPorts::Network::State::Wifi)
  end

  it "state polls the platform and the helpers agree with it" do
    state = SPNET.state
    {% if flag?(:ios) %}
      state.should eq(Egui::SystemPorts::Network::State::Unknown)
    {% end %}
    SPNET.online?.should eq(
      state.in?(Egui::SystemPorts::Network::State::Wifi, Egui::SystemPorts::Network::State::Wired, Egui::SystemPorts::Network::State::Other))
    SPNET.wifi?.should eq(state == Egui::SystemPorts::Network::State::Wifi)
    # wifi_enabled? is Bool or nil — never raises
    (SPNET.wifi_enabled?.nil? || SPNET.wifi_enabled?.is_a?(Bool)).should be_true
  end
end

# Media library pages — the filesystem adapter (the Android one is the
# MediaStore SQL bridge, exercised on the device).
{% unless flag?(:android) %}
# Storage shorthand + media predicate for the describe below.
SPST = Egui::SystemPorts::Storage
SPST_MEDIA = ->(e : Egui::SystemPorts::Storage::Entry) { e.name.ends_with?(".jpg") }

describe Egui::SystemPorts::Storage do
  it "media_page sorts the whole source by size and serves pages from the index" do
    dir = File.join(Dir.tempdir, "egui_media_page_#{Random.rand(1_000_000)}")
    FileUtils.mkdir_p(File.join(dir, "sub"))
    FileUtils.mkdir_p(File.join(dir, ".photoslibrary"))
    FileUtils.mkdir_p(File.join(dir, ".hidden"))
    File.write(File.join(dir, "a.jpg"), "x" * 300)
    File.write(File.join(dir, "sub", "b.jpg"), "x" * 100)
    File.write(File.join(dir, "sub", "c.jpg"), "x" * 200)
    File.write(File.join(dir, "notes.txt"), "x" * 900)
    File.write(File.join(dir, ".photoslibrary", "huge.jpg"), "x" * 900)
    File.write(File.join(dir, ".hidden", "d.jpg"), "x" * 900)

    largest = SPST.media_page(dir, :largest, 0, 10, rescan: true, &SPST_MEDIA).not_nil!
    largest.map(&.name).should eq(["a.jpg", "c.jpg", "b.jpg"])
    SPST.media_page(dir, :smallest, 0, 10, &SPST_MEDIA).not_nil!
           .map(&.name).should eq(["b.jpg", "c.jpg", "a.jpg"])
    # pages by offset over the sorted index; past the end — empty
    SPST.media_page(dir, :largest, 0, 2, &SPST_MEDIA).not_nil!
           .map(&.name).should eq(["a.jpg", "c.jpg"])
    SPST.media_page(dir, :largest, 2, 2, &SPST_MEDIA).not_nil!
           .map(&.name).should eq(["b.jpg"])
    SPST.media_page(dir, :largest, 5, 2, &SPST_MEDIA).not_nil!.should be_empty
    # the index holds until rescan
    File.write(File.join(dir, "new.jpg"), "x" * 999)
    SPST.media_page(dir, :largest, 0, 10, &SPST_MEDIA).not_nil!.size.should eq(3)
    SPST.media_page(dir, :largest, 0, 10, rescan: true, &SPST_MEDIA).not_nil!
           .first.name.should eq("new.jpg")
    # missing root — an empty page, not a raise
    SPST.media_page(File.join(dir, "nope"), :newest, 0, 10, &SPST_MEDIA)
           .not_nil!.should be_empty
    SPST.media_library?.should be_false
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "media_count is the whole-source size with media_page's selection" do
    dir = File.join(Dir.tempdir, "egui_media_count_#{Random.rand(1_000_000)}")
    FileUtils.mkdir_p(File.join(dir, "sub"))
    File.write(File.join(dir, "a.jpg"), "x" * 300)
    File.write(File.join(dir, "sub", "b.jpg"), "x" * 100)
    File.write(File.join(dir, "notes.txt"), "x" * 900)

    # after a page — from the index; before any page — walks the source
    SPST.media_page(dir, :newest, 0, 1, rescan: true, &SPST_MEDIA).not_nil!
    SPST.media_count(dir, &SPST_MEDIA).should eq(2)
    SPST.media_count(File.join(dir, "sub"), &SPST_MEDIA).should eq(1)
    # missing root — 0, not a raise
    SPST.media_count(File.join(dir, "nope"), &SPST_MEDIA).should eq(0)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # The filesystem's own shot-date leg: the earlier of the file's birth
  # time and mtime (macOS; File::Info carries no birth time — LibC.stat).
  {% if flag?(:darwin) %}
    it "media_page :newest dates a file by the earlier of birth time and mtime" do
      dir = File.join(Dir.tempdir, "egui_media_taken_#{Random.rand(1_000_000)}")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "edited.jpg"), "x" * 10)
      File.write(File.join(dir, "older.jpg"), "x" * 10)
      # "edited": an edit stamps the file with a fresh mtime while it was
      # created earlier — by mtime alone it is dated a day ahead; "older":
      # an mtime OLDER than the birth time (a copy that kept its time) —
      # the earlier of the two is the mtime itself
      File.utime(Time.local + 1.day, Time.local + 1.day, File.join(dir, "edited.jpg"))
      File.utime(Time.local - 1.hour, Time.local - 1.hour, File.join(dir, "older.jpg"))

      page = SPST.media_page(dir, :newest, 0, 10, rescan: true, &SPST_MEDIA).not_nil!
      page.map(&.name).should eq(["edited.jpg", "older.jpg"])
      edited = page[0]
      edited.taken.should be > 0 # the birth time won over the +1 day mtime
      (Time.local.to_unix - edited.taken_time).abs.should be < 60
      page[1].taken.should eq(0) # nothing earlier than the mtime → unknown
      page[1].taken_time.should eq(page[1].mtime)
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  {% end %}
end
{% end %}
