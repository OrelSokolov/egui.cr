# Android BackgroundTasks surface: the job-progress FGS. Rides the
# framework's tray service (EguiCrTrayService — the MobileTray twin,
# src/c_extensions/sokol_shim.c tray bridge) through the sysport JNI surface:
# the service keeps the process alive against the background
# freeze/kill (the port's reason to exist) and posts the progress
# bundle as its standing notification. Everything visible travels as
# the ready-made title/text/actions bundle the port serializes — no
# store leaking across the seam, and no frame dependency: the calls
# run on the JNI worker thread (sh_jni_run), so a job fiber pushes
# progress with the frame loop parked.
#
# Installed by the sokol driver under flag?(:android); desktop builds
# keep the port's headless no-op default (supported? false — the store
# still works as the app's UI data source). Requires the octo.yml
# `foreground_service` capability: without the FOREGROUND_SERVICE
# permissions the service start is refused and create reports false
# (shadow mode — a logged refusal, not a crash).
#
# Ownership: the ONE service backs either MobileTray (app status
# block) or this port (job progress) — Android.pump routes the
# service's action clicks to BackgroundTasks while owns_surface?,
# never both. QuickSync-style apps use only BackgroundTasks.

module Egui
  module Driver
    class AndroidBackgroundTasks < Egui::SystemPorts::BackgroundTasks::Implementation
      def supported? : Bool
        true
      end

      def create(title : String, text : String,
                 actions : Array({id: Int32, title: String})) : Bool
        SystemPorts::Android.tray_start(title, text, actions_wire(actions))
      end

      def update(title : String, text : String,
                 actions : Array({id: Int32, title: String})) : Nil
        SystemPorts::Android.tray_update(title, text, actions_wire(actions))
      end

      def stop : Nil
        SystemPorts::Android.tray_stop
      end

      # The tray service's wire format: "id:title" lines (the service
      # splits on the FIRST colon — titles may contain colons; id 0 is
      # its reserved open-the-app slot).
      private def actions_wire(actions : Array({id: Int32, title: String})) : String
        actions.map { |a| "#{a[:id]}:#{a[:title]}" }.join("\n")
      end
    end
  end
end
