# System port MobileTray: the tray's mobile twin — a persistent block
# in the Android notification area backed by a foreground service.
#
# Same concept as Tray (a standing system-UI surface with user actions)
# mapped to the platform that has no tray: the ongoing notification of
# a foreground service. The process-survival the desktop tray gets
# "for free" (a hidden window still runs) comes here from the service
# itself — an FGS process is exempt from the background freeze/kill
# that would otherwise stop an in-process timer dead. The visible
# contract:
#   * the notification TITLE/TEXT carry app status (a countdown, the
#     ringing state) — updated per frame through set_title/set_text,
#     signature-guarded by the app so the native surface is not
#     re-posted every frame;
#   * a tap on the block opens the app — built-in (the service's
#     content intent), never a click in the port;
#   * the block's ACTIONS are app-defined buttons (Android caps three
#     pre-N, many since) — add_item/remove_item, clicks arrive through
#     the Tray-style queue: on_click { |id| } fires as the click
#     lands, take_clicks drains from `update`. Id 0 is RESERVED as
#     the "open the app" action: the service wires the content intent
#     into that slot directly, so no click is ever delivered for it;
#   * set_lock_visibility controls the keyguard: Public keeps the
#     countdown readable on the lock screen, Private/Secret redact or
#     hide it there.
#
# No default item tail (unlike Tray): a mobile user exits from the
# recents screen, the tap already brings the app back, and a Quit
# button would fight apps whose exit gate blocks quitting while a
# timer runs. Everything actionable is the app's own.
#
# Desktop/headless builds keep the no-op default (`supported?` false):
# the Android implementation (driver/mobile_tray_android.cr, wired by
# the sokol driver) bridges to EguiCrTrayService through the sysport
# JNI surface in src/c_extensions/sokol_shim.c. The app MUST also ship the
# surface's prerequisites — octo.yml `foreground_service` (the
# FOREGROUND_SERVICE + FGS_SPECIAL_USE permissions) and the manifest's
# service declaration, both provided by the framework's Android
# builder; without the permission the start is refused (create
# returns false), never a crash.

module Egui
  module SystemPorts
    module MobileTray
      # Lock-screen visibility of the persistent block (mirrors
      # Notification.VISIBILITY_*): Public shows the block with its full
      # content over the keyguard, Private redacts the content (the
      # custom RemoteViews then render nothing), Secret hides it on the
      # lock screen entirely. Default Public — a timer countdown is
      # exactly the thing a user glances at without unlocking.
      enum LockVisibility
        Secret  = -1
        Private =  0
        Public  =  1
      end

      class_getter implementation : Implementation = Implementation.new

      # Install a platform implementation (called by the backend).
      def self.use(implementation : Implementation) : Nil
        @@implementation = implementation
      end

      # Drop the installed implementation and reset the port — the
      # headless no-op default takes over again (spec hygiene).
      def self.use : Nil
        @@implementation = Implementation.new
        @@created = false
        @@title = ""
        @@text = ""
        @@items.clear
        @@pending.clear
        @@handler = nil
        @@lock_visibility = LockVisibility::Public
      end

      # Whether the current platform/backend has a real surface (an
      # Android build with the service bridge wired in).
      def self.supported? : Bool
        implementation.supported?
      end

      # Whether the persistent block is live (create succeeded and not
      # since quit).
      def self.active? : Bool
        @@created
      end

      @@created = false

      # The local model, re-pushed as a whole after every mutation:
      # the service rebuilds its notification from one bundle, so the
      # Crystal side never diff-delays a rename behind a text update.
      @@title : String = ""
      @@text : String = ""
      @@items = {} of Int32 => String # id → title, insertion order
      @@lock_visibility : LockVisibility = LockVisibility::Public

      # Create the persistent block. `title`/`text` seed the
      # notification; `items` seed the action buttons. Returns false
      # when the platform refused (no foreground-service permission,
      # service start rejected) — nothing is live then, retrying on a
      # later frame is safe.
      def self.create(title : String, text : String,
                      items : Hash(Int32, String)? = nil) : Bool
        return false if @@created
        items.try { |h| @@items = h.clone }
        @@title = title
        @@text = text
        return false unless implementation.create(title, text, actions_wire)
        @@created = true
        true
      end

      # Notification title (the app label line).
      def self.set_title(title : String) : Nil
        return unless @@created
        return if title == @@title
        @@title = title
        push
      end

      # Notification text (the status/countdown line).
      def self.set_text(text : String) : Nil
        return unless @@created
        return if text == @@text
        @@text = text
        push
      end

      # Add an action button, or retitle when the id already exists
      # (Android shows actions in insertion order). Id 0 is reserved:
      # the slot opens the app natively, no click is delivered.
      def self.add_item(id : Int32, title : String) : Nil
        return unless @@created
        return if @@items[id]? == title
        @@items[id] = title
        push
      end

      def self.remove_item(id : Int32) : Nil
        return unless @@created
        return unless @@items.delete(id)
        push
      end

      # Drop every action button (a bare status block).
      def self.clear_items : Nil
        return unless @@created
        return if @@items.empty?
        @@items.clear
        push
      end

      # Lock-screen visibility of the block (see LockVisibility).
      # Settable before create (applied at start) and while live (the
      # surface re-posts; on Android the channel is rebuilt — channels
      # are immutable once created).
      def self.set_lock_visibility(v : LockVisibility) : Nil
        return if v == @@lock_visibility
        @@lock_visibility = v
        implementation.set_lock_visibility(v.value)
      end

      # Current lock-screen visibility (the model, not the platform's).
      def self.lock_visibility : LockVisibility
        @@lock_visibility
      end

      # Remove the block and stop the service. Safe when not live.
      def self.quit : Nil
        return unless @@created
        @@created = false
        @@items.clear
        implementation.stop
      end

      # The actions bundle for the wire: "id:title" lines. The service
      # splits on the FIRST colon (titles may contain colons).
      private def self.actions_wire : String
        @@items.join("\n") { |id, title| "#{id}:#{title}" }
      end

      private def self.push : Nil
        implementation.update(@@title, @@text, actions_wire)
      end

      # --- Click queue (the Tray pattern) ---

      # Register a click handler; fires as the action click lands
      # (between frames, wherever the OS delivered it). Prefer
      # `take_clicks` for immediate-mode apps.
      def self.on_click(&block : Int32 ->) : Nil
        @@handler = block
      end

      # Drain and clear pending action clicks (poll from `update`).
      def self.take_clicks : Array(Int32)
        @@lock.synchronize do
          clicks = @@pending
          @@pending = [] of Int32
          clicks
        end
      end

      # Implementations report action activations here. On Android the
      # call arrives on the sokol loop thread (Android.pump draining
      # the sys ring between frames); the queue stays mutex-guarded so
      # any future delivery thread stays safe. A tap on the block body
      # NEVER lands here — opening the app is the service's built-in
      # content intent.
      def self.enqueue_click(id : Int32) : Nil
        handler = @@lock.synchronize do
          @@pending << id
          @@handler
        end
        # Outside the lock: a handler that drains take_clicks would
        # otherwise deadlock against itself.
        handler.try(&.call(id))
      end

      @@pending = [] of Int32
      @@handler : Proc(Int32, Nil)?
      @@lock = Thread::Mutex.new

      # Platform seam; the default is a headless no-op (`supported?`
      # false) so desktop builds and specs run without the service.
      class Implementation
        def supported? : Bool
          false
        end

        # Start the foreground service and post the block. Returns
        # false when the platform refused.
        def create(title : String?, text : String?, actions : String) : Bool
          false
        end

        # Re-post the notification from a fresh bundle.
        def update(title : String?, text : String?, actions : String) : Nil
        end

        # Apply a lock-screen visibility change (LockVisibility#value,
        # the raw Notification.VISIBILITY_*). Safe when not live: the
        # Android bridge stores it in the service's static state, so a
        # value set before create applies at start.
        def set_lock_visibility(v : Int32) : Nil
        end

        # Stop the service and drop the block.
        def stop : Nil
        end
      end
    end
  end
end
