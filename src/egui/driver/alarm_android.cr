# Android alarm ring runner: the SystemPorts::Alarm backend backed by
# AlarmManager + the EguiCrAlarmService FGS (system_ports/alarm.cr is
# the port). Thin by design — the schedule surface is one JNI call per
# arm/cancel (system_ports/android.cr → src/c_extensions/sokol_shim.c →
# EguiCrActivity statics); delivery arrives through the sys ring
# (pump's alarm fire case) and Alarm.fire hands the id to the port's
# job, which may run on the frame thread or a freshly woken Doze
# process.
#
# Installed by the sokol driver under flag?(:android) — desktop builds
# keep the in-process scheduler (reliable for a living process, which
# is all a desktop alarm needs). Requires the app to opt into the
# `alarm` octo.yml capability: without USE_EXACT_ALARM the arm is
# refused by the platform and schedule reports false (the port stores
# nothing — a refused alarm must not look scheduled; the in-process
# thread still carries the app as a best-effort fallback, see the port
# header).
#
# Ring teardown (notification + FGS + CPU hold) is a runner-adjacent
# concern the port's Runner interface does not carry: Driver::Android-
# AlarmRing.complete calls it from the app on dismiss/stop.

module Egui
  module Driver
    class AndroidAlarmRunner
      include Egui::SystemPorts::Alarm::Runner

      # Установка бэкенда = чекер и фикс в реестре прав
      # (system_ports/requirements.cr): точные будильники — чекер
      # `canScheduleExactAlarms`, фикс — системная страница «Будильники
      # и напоминания» (ACTION_REQUEST_SCHEDULE_EXACT_ALARM). Метка
      # права — в каталоге CATALOG, на платформах без бэкенда право
      # показывается со состоянием OK.
      def initialize
        SystemPorts::Requirements.check(:exact_alarms) do
          SystemPorts::Android.alarm_status == 1
        end
        SystemPorts::Requirements.fix(:exact_alarms) do
          SystemPorts::Android.alarm_request
        end
      end

      def schedule(id : String, at : Time, sound : Bool) : Bool
        ok = SystemPorts::Android.alarm_arm(id, at.to_unix * 1000, sound)
        egui_android_log("alarm arm #{id}: #{at} sound=#{sound} -> #{ok}")
        ok
      end

      def cancel(id : String) : Nil
        SystemPorts::Android.alarm_cancel(id)
      end

      # The ring bundle rides the exact-alarm grant (the rest of the
      # capability set is install-time). Granted on pre-12 always;
      # revoked-but-grantable maps to NeedsSettings — the settings page
      # (alarmRequest) is the only way back.
      def status(sound : Bool) : Egui::SystemPorts::Alarm::Status
        case SystemPorts::Android.alarm_status
        when 1 then Egui::SystemPorts::Alarm::Status::Granted
        else        Egui::SystemPorts::Alarm::Status::NeedsSettings
        end
      end

      def request(sound : Bool) : Bool
        SystemPorts::Android.alarm_request
      end
    end

    # Ring teardown hook (see the class comment): call once the ring is
    # dismissed/stopped. Idempotent — the Java side no-ops when nothing
    # is live. `prime` is the arm-time twin: publish the sound file the
    # FGS rings with at delivery (the service plays on its own — the
    # app's frame loop only watches/restarts the player once awake).
    module AndroidAlarmRing
      def self.prime(path : String) : Nil
        SystemPorts::Android.alarm_sound_path(path)
      end

      def self.complete : Nil
        SystemPorts::Android.alarm_complete
      end
    end
  end
end
