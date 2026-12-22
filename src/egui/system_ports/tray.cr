# System port Tray: system tray / status bar icon with a native menu.
#
# Ported from positron.cr (which ported it from getlantern/systray and
# the OrelSokolov/systray fork). The core keeps the port headless: it
# owns the cross-platform menu model (`TrayItem`, `IconSource`) and the
# click queue, and delegates the native surface to an installable
# implementation — the sokol driver wires driver/tray_darwin.cr
# (NSStatusBar/NSStatusItem) on macOS; Linux apps opt into
# driver/tray_linux.cr (Ayatana AppIndicator, `require
# "egui/driver/tray_linux"`); other platforms keep the no-op default
# (`supported?` false).
#
# Close-to-tray: while a tray icon is live (#active?), the window's
# close button HIDES the window instead of quitting (see
# #hide_on_close= — the sokol driver syncs the gate into
# src/c_extensions/sokol_shim.c, which intercepts sokol's QUIT_REQUESTED with
# sapp_cancel_quit). The real exit stays SystemPorts::Quit.quit!.
#
# Clicks arrive between frames — from the native menu tracker on the
# GUI thread (macOS) or from the tray's GTK thread (Linux) — so the
# queue is mutex-guarded. Two consumption styles, pick one:
#   * `on_click { |id| }` — handler fires as the click arrives (on
#     macOS: the GUI thread; on Linux: the tray's GTK thread);
#   * `take_clicks` — drain the queue from `update` (immediate-mode
#     apps mutate state there anyway).
#
# Built-in default items: activating the tray (#create) ALWAYS installs
# a default menu tail — Hide/Show app + separator + Quit. The framework
# owns the three reserved ids (HIDE_SHOW_ID …), keeps the tail LAST on
# the root menu however the app mutates its own items, retitles the
# toggle to match the live window visibility, and handles the clicks
# itself — they never reach on_click/take_clicks. Localize the titles
# with #default_titles; removing a default id is a no-op (the set is
# mandatory — the whole point of a tray is that Quit always works).

module Egui
  module SystemPorts
    module Tray
      # Reserved ids of the built-in default items (see the file
      # comment): far below any sane app range, negative so a clash is
      # a deliberate act.
      HIDE_SHOW_ID         = -100_000_001_i32
      QUIT_ID              = -100_000_002_i32
      DEFAULT_SEPARATOR_ID = -100_000_003_i32

      class_getter implementation : Implementation = Implementation.new

      # Install a platform implementation (called by the backend).
      def self.use(implementation : Implementation) : Nil
        @@implementation = implementation
      end

      # Whether the current platform/backend has a real tray surface.
      def self.supported? : Bool
        implementation.supported?
      end

      # Whether a tray icon has been created (and not since quit) —
      # the "tray is enabled" half of the close-to-tray gate below.
      def self.active? : Bool
        @@created
      end

      # Close-to-tray policy: while a tray icon is live (a platform
      # surface AND #create called), the window's close button HIDES
      # the window instead of quitting — the process, fibers and every
      # piece of app state survive, the tray menu's Show entry (or a
      # dock/taskbar click) brings the window back. The sokol driver
      # syncs the effective flag into the shim every frame
      # (#sync_hide_on_close); the interception itself is synchronous
      # C-side (sapp_cancel_quit inside QUIT_REQUESTED — see
      # src/c_extensions/sokol_shim.c). Opt out with `hide_on_close = false`;
      # the real exit is always SystemPorts::Quit.quit! (a hard quit
      # that bypasses the interception). Default on: a tray-icon app
      # that dies on close would lose the whole point of the tray.
      def self.hide_on_close=(flag : Bool) : Bool
        @@hide_on_close = flag
      end

      def self.hide_on_close? : Bool
        @@hide_on_close
      end

      @@hide_on_close = true
      @@created = false

      # --- Built-in default items ---

      # App ids known to live on the ROOT menu (submenu items never
      # move the tail); drives the sticky-tail dance below.
      @@root_item_ids = Set(Int32).new
      @@defaults_placed = false
      @@last_hidden_sync = false
      @@hide_title : String = "Hide app"
      @@show_title : String = "Show app"
      @@quit_title : String = "Quit"

      # Localize the built-in Hide/Show/Quit titles. Call before or
      # after #create — live items retitle immediately.
      def self.default_titles(*, hide : String? = nil, show : String? = nil,
                              quit : String? = nil) : Nil
        hide.try { |h| @@hide_title = h }
        show.try { |s| @@show_title = s }
        quit.try { |q| @@quit_title = q }
        return unless @@defaults_placed
        implementation.add_item(TrayItem.new(id: HIDE_SHOW_ID,
          title: hide_show_title))
        implementation.add_item(TrayItem.new(id: QUIT_ID, title: @@quit_title))
      end

      # Per-frame sync (the driver's slot next to its close-to-tray
      # flag sync): retitle the built-in toggle when the window
      # visibility changed through any other path — the intercepted
      # close, a dock/taskbar click, an app-side Window.hide.
      def self.sync_default_items : Nil
        return unless @@defaults_placed
        hidden = Egui::SystemPorts::Window.hidden?
        return if hidden == @@last_hidden_sync
        @@last_hidden_sync = hidden
        implementation.add_item(TrayItem.new(id: HIDE_SHOW_ID,
          title: hide_show_title))
      end

      private def self.hide_show_title : String
        Egui::SystemPorts::Window.hidden? ? @@show_title : @@hide_title
      end

      private def self.reserved_id?(id : Int32) : Bool
        id == HIDE_SHOW_ID || id == QUIT_ID || id == DEFAULT_SEPARATOR_ID
      end

      # Append the default tail (Hide/Show + separator + Quit). Called
      # from #create and after every new root item, so the tail is
      # always LAST — idempotent through @@defaults_placed.
      private def self.place_default_items : Nil
        return if @@defaults_placed
        return unless @@created && implementation.supported?
        @@defaults_placed = true
        @@last_hidden_sync = Egui::SystemPorts::Window.hidden?
        implementation.add_item(TrayItem.new(id: HIDE_SHOW_ID,
          title: hide_show_title))
        implementation.add_separator(DEFAULT_SEPARATOR_ID)
        implementation.add_item(TrayItem.new(id: QUIT_ID, title: @@quit_title))
      end

      private def self.remove_default_items : Nil
        return unless @@defaults_placed
        @@defaults_placed = false
        implementation.remove_item(HIDE_SHOW_ID)
        implementation.remove_item(DEFAULT_SEPARATOR_ID)
        implementation.remove_item(QUIT_ID)
      end

      # The built-in actions, straight from the native menu tracker's
      # thread — safe there because Window.hide/show and Quit.quit!
      # marshal to the loop thread through the backend's command
      # mailbox. Returns true when the id was built-in; such clicks
      # never reach the app's queue/handler.
      private def self.handle_default_click(id : Int32) : Bool
        return false unless @@defaults_placed
        case id
        when HIDE_SHOW_ID
          if Egui::SystemPorts::Window.hidden?
            Egui::SystemPorts::Window.show
          else
            Egui::SystemPorts::Window.hide
          end
          # Retitle right away (the per-frame sync covers the paths
          # that bypass this handler).
          sync_default_items
          true
        when QUIT_ID
          Egui::SystemPorts::Quit.quit!
          true
        else
          false
        end
      end

      # Create the tray icon. Call from `update` (the GUI thread).
      # Creating the tray also installs the built-in default menu —
      # Hide/Show app + separator + Quit — as a tail the framework
      # keeps last and handles itself (see the file comment).
      def self.create(icon : IconSource? = nil, title : String? = nil,
                      tooltip : String? = nil) : Nil
        @@created = true
        @@root_item_ids.clear
        @@defaults_placed = false
        implementation.create(icon, title, tooltip)
        place_default_items
      end

      def self.set_icon(icon : IconSource) : Nil
        implementation.set_icon(icon)
      end

      # Text next to the icon (macOS/Linux only — the Windows tray has
      # no label).
      def self.set_title(title : String) : Nil
        implementation.set_title(title)
      end

      def self.set_tooltip(tooltip : String) : Nil
        implementation.set_tooltip(tooltip)
      end

      # Add a menu item, or update it when the id already exists.
      # The default tail stays LAST: a NEW root-level item first drops
      # the tail, appends the item, then re-places the tail after it.
      # Submenu items and updates to known ids forward unchanged.
      def self.add_item(item : TrayItem) : Nil
        if reserved_id?(item.id) || item.parent_id > 0 ||
           @@root_item_ids.includes?(item.id)
          implementation.add_item(item)
          return
        end
        @@root_item_ids << item.id
        remove_default_items
        implementation.add_item(item)
        place_default_items
      end

      def self.add_item(id : Int32, title : String, *, tooltip : String = "",
                        disabled : Bool = false, checked : Bool = false,
                        checkable : Bool = false, parent_id : Int32 = 0,
                        hidden : Bool = false) : Nil
        add_item(TrayItem.new(id: id, title: title, tooltip: tooltip,
          disabled: disabled, checked: checked, checkable: checkable,
          parent_id: parent_id, hidden: hidden))
      end

      # Add a separator; like add_item, a NEW root separator lands
      # before the re-placed default tail, updates forward unchanged.
      def self.add_separator(id : Int32) : Nil
        if reserved_id?(id) || @@root_item_ids.includes?(id)
          implementation.add_separator(id)
          return
        end
        @@root_item_ids << id
        remove_default_items
        implementation.add_separator(id)
        place_default_items
      end

      # Remove a menu item. Removing a built-in default id is a no-op:
      # the default set is mandatory — a tray whose Quit can be
      # deleted strands the app with a hidden window and no exit.
      def self.remove_item(id : Int32) : Nil
        return if reserved_id?(id)
        @@root_item_ids.delete(id)
        implementation.remove_item(id)
      end

      def self.show_item(id : Int32) : Nil
        implementation.show_item(id)
      end

      def self.hide_item(id : Int32) : Nil
        implementation.hide_item(id)
      end

      def self.show : Nil
        implementation.show
      end

      def self.hide : Nil
        implementation.hide
      end

      # Remove the tray icon and release native resources (called by
      # the backend's cleanup path). Also drops the default-tail
      # bookkeeping — a later #create reinstalls the tail.
      def self.quit : Nil
        @@created = false
        @@defaults_placed = false
        @@root_item_ids.clear
        implementation.quit
      end

      # --- Click queue ---

      # Register a click handler; fires as the native menu item is
      # activated — on the GUI thread (macOS) or the tray's GTK thread
      # (Linux); prefer `take_clicks` for immediate-mode apps.
      def self.on_click(&block : Int32 ->) : Nil
        @@handler = block
      end

      # Drain and clear pending menu-item clicks (poll from `update`).
      def self.take_clicks : Array(Int32)
        @@lock.synchronize do
          clicks = @@pending
          @@pending = [] of Int32
          clicks
        end
      end

      # Clicks that arrived since the last take — zeroing read, safe
      # from any thread. The driver's produce loop consumes this as
      # "a tray click landed between frames, produce now": a tray
      # click is user input, so it bypasses the unfocused idle gate
      # (like any other input event). Zeroing semantics keep the loop
      # honest for apps that never drain take_clicks.
      def self.take_arrivals : Int32
        @@lock.synchronize do
          n = @@arrivals
          @@arrivals = 0
          n
        end
      end

      # Implementations report menu-item activations here (any thread).
      # The enqueue also knocks on the backend doorbell: clicks arrive
      # on the tray's own thread BETWEEN frames, and an unfocused or
      # minimized window otherwise paints at its idle rate (1 fps) —
      # the wake returns the produce loop from its blocking doorbell
      # read; take_arrivals then marks the frame as due immediately.
      def self.enqueue_click(id : Int32) : Nil
        # Built-in ids act here and never reach the app's queue.
        if handle_default_click(id)
          # The action already ran; still knock on the doorbell so the
          # app's next frame reflects the new window state.
          Egui::Driver::Base.current.try &.wake
          return
        end
        handler = @@lock.synchronize do
          @@pending << id
          @@arrivals += 1
          @@handler
        end
        # Outside the lock: a handler that drains take_clicks would
        # otherwise deadlock against itself.
        handler.try(&.call(id))
        Egui::Driver::Base.current.try &.wake
      end

      @@pending = [] of Int32
      @@arrivals = 0
      @@handler : Proc(Int32, Nil)?
      @@lock = Thread::Mutex.new

      # A single entry in the tray menu. `parent_id > 0` nests the item
      # in that item's submenu; a separator is any item whose title is
      # "-" (getlantern/systray convention).
      class TrayItem
        getter id : Int32
        getter parent_id : Int32
        property title : String
        property tooltip : String
        property disabled : Bool
        property checked : Bool
        property checkable : Bool
        property hidden : Bool

        def initialize(@id : Int32, @title : String, @tooltip : String = "",
                       @disabled : Bool = false, @checked : Bool = false,
                       @checkable : Bool = false, @parent_id : Int32 = 0,
                       @hidden : Bool = false)
        end

        def separator? : Bool
          @title == "-"
        end
      end

      # Cross-platform icon descriptor: raw image bytes plus their
      # format. Adapters convert to the native handle (PNG for macOS
      # NSImage, ICO/PNG for the Windows NotifyIcon, pixels/SNI on
      # Linux).
      struct IconSource
        getter bytes : Bytes
        getter format : Symbol

        def initialize(@bytes : Bytes, @format : Symbol = :png)
        end

        def self.png(bytes : Bytes) : self
          new(bytes, :png)
        end

        def self.svg(bytes : Bytes) : self
          new(bytes, :svg)
        end

        def self.ico(bytes : Bytes) : self
          new(bytes, :ico)
        end

        def svg? : Bool
          @format == :svg
        end

        def png? : Bool
          @format == :png
        end

        def ico? : Bool
          @format == :ico
        end
      end

      # Platform seam; the default is a headless no-op (`supported?`
      # false) so specs run without a desktop.
      class Implementation
        def supported? : Bool
          false
        end

        def create(icon : IconSource?, title : String?, tooltip : String?) : Nil
        end

        def set_icon(icon : IconSource) : Nil
        end

        def set_title(title : String) : Nil
        end

        def set_tooltip(tooltip : String) : Nil
        end

        def add_item(item : TrayItem) : Nil
        end

        def add_separator(id : Int32) : Nil
        end

        def remove_item(id : Int32) : Nil
        end

        def show_item(id : Int32) : Nil
        end

        def hide_item(id : Int32) : Nil
        end

        def show : Nil
        end

        def hide : Nil
        end

        def quit : Nil
        end
      end
    end
  end
end
