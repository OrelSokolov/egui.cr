# Android MobileTray surface: the ongoing-notification-over-FGS bridge
# behind SystemPorts::MobileTray (the tray's mobile twin — see the port
# header). Thin by design: the whole visible state travels as one
# bundle (title + text + "id:title" action lines) through the sysport
# JNI surface (src/c_extensions/sokol_shim.c → EguiCrTrayService); the service
# rebuilds its notification from it, so no incremental diffing lives
# on the Java side either.
#
# Installed by the sokol driver under flag?(:android) — desktop builds
# never see it, the port keeps its headless no-op default there.
# Requires the app to opt into the `foreground_service` octo.yml
# capability: without the FOREGROUND_SERVICE permissions the service
# start is refused and create reports false (a logged refusal, not a
# crash).

module Egui
  module Driver
    class AndroidMobileTray < Egui::SystemPorts::MobileTray::Implementation
      @started = false

      def supported? : Bool
        true
      end

      def create(title : String?, text : String?, actions : String) : Bool
        return false if @started
        ok = SystemPorts::Android.tray_start(title || "", text || "", actions)
        @started = ok
        egui_android_log("mobile tray: start #{ok}") unless ok
        ok
      end

      def update(title : String?, text : String?, actions : String) : Nil
        return unless @started
        SystemPorts::Android.tray_update(title || "", text || "", actions)
      end

      # Lock-screen visibility (MobileTray.set_lock_visibility). The
      # value lands in the service's static state even while the
      # service is not running yet, so a pre-create call applies at
      # start; the Java side re-posts and rebuilds the channel live.
      def set_lock_visibility(v : Int32) : Nil
        SystemPorts::Android.tray_lock_visibility(v)
      end

      def stop : Nil
        return unless @started
        @started = false
        SystemPorts::Android.tray_stop
      end
    end
  end
end
