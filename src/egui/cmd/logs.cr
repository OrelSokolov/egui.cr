# `octo logs <device>` — stream THIS app's logcat from a device: the
# pid-filtered buffer + live tail of the current project's package
# (octo.yml id), not the whole system log. The pid filter needs a
# running process; when the app is not running (crashed, or not
# launched yet) the stream falls back to the framework's egui_cr tag
# — every line the app's native side emits carries it — so the last
# run's buffered lines are still there and new ones appear as the app
# starts.
#
#   octo logs POCO              # a named device (~/.octo/devices.yml)
#   octo logs android           # the first attached adb transport
#   octo logs android_simulator # the booted emulator
#
# Named devices resolve exactly like `octo run <name>` (the wifi
# reconnect dance included); iOS targets have no logcat and fail
# fast. The stream owns the terminal (the process is replaced with
# adb, not wrapped) — Ctrl-C stops it.

require "./shell"
require "./config"
require "./devices"

module Egui
  module Cmd
    module Logs
      # The tag the framework's native side logs under
      # (src/c_extensions/sokol_shim.c __android_log_print) — the filter for
      # the app-not-running fallback.
      TAG = "egui_cr"

      def self.stream(device : String, config : Config) : Nil
        serial = resolve_serial(device)
        package = config.id

        if (pid = app_pid(serial, package))
          Cmd.log("logs: #{package} (pid #{pid}) on #{serial} — Ctrl-C to stop")
          Cmd.exec(adb, ["-s", serial, "logcat", "--pid=#{pid}"])
        else
          Cmd.warning("#{package} is not running on #{device} — streaming the #{TAG} tag: the last run's buffered lines, then live as the app starts (`octo run #{device}` launches it)")
          Cmd.exec(adb, ["-s", serial, "logcat", "-s", TAG])
        end
      end

      # The transport to read logs from: a named device resolves the
      # same way `octo run` resolves it (wifi reconnect included);
      # "android" takes the first attached transport — no emulator
      # boot here, logs imply a device that is already there.
      private def self.resolve_serial(device : String) : String
        return default_serial if device == "android"
        unless Devices.known?(device)
          raise "unknown device: #{device} — see `octo devices list` (octo devices search → octo device add <addr> <name>), or `octo logs android` for the first attached device"
        end
        resolved = Devices.resolve(device)
        unless resolved.kind.android?
          raise "logs targets Android (logcat) — #{device} is an iOS target"
        end
        resolved.id || default_serial
      end

      # First attached adb transport (the same default the android
      # runner installs on when nothing is pinned).
      private def self.default_serial : String
        Devices.transports.select { |t| t[:state] == "device" }
          .map(&.[:serial]).first? ||
          raise("no adb device attached — see `octo devices list` (logs never boots an emulator)")
      end

      # The running process id of THIS app (`pidof <package>`); pidof
      # exits 1 when nothing matches — a quiet probe, not an error.
      private def self.app_pid(serial : String, package : String) : String?
        out = begin
          Cmd.capture(adb, "-s", serial, "shell", "pidof", package)
        rescue
          ""
        end
        pid = out.strip.split(' ').first?.to_s
        pid.empty? ? nil : pid
      end

      private def self.adb : String
        path = File.join(sdk_dir, "platform-tools", "adb")
        return path if Cmd.executable(path)
        Cmd.which("adb") || "adb"
      end

      private def self.sdk_dir : String
        [ENV["ANDROID_SDK"]?,
         File.join(ENV["HOME"]? || ".", "Library", "Android", "sdk"),
         File.join(ENV["HOME"]? || ".", "android-sdk")].compact
          .find { |d| Dir.exists?(d) } || ""
      end
    end
  end
end
