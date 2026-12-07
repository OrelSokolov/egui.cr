# System port Alarm: cron-style time callbacks.
#
# The general interface — schedule a block to run at a wall-clock time
# ("cron, but called Alarm"). The block is the job body; it runs on the
# port's scheduler thread (or on whatever thread the native backend
# delivers on) and must not draw UI — it is job code, like starting a
# playback or posting a notification, not frame code.
#
# Without a backend runner the port runs an honest in-process
# scheduler (one background thread): reliable for a living process,
# powerless against a frozen or killed one.
#
# SoundAlarm extends Alarm for the wake-and-ring case (the Yandex
# Taxometer pattern): the job must fire — and a ring sound must play —
# even when the app is not active. Same cron surface, same registry
# and id space; the difference is the sound flag, which (a) asks the
# backend for the OS-level scheduler that survives the process
# (Android AlarmManager.setAlarmClock, macOS UNUserNotificationCenter)
# and (b) drives the extended permission bundle — on Android exact
# alarm + POST_NOTIFICATIONS + USE_FULL_SCREEN_INTENT + foreground-
# service audio. The actual sound playback is a later phase: the
# runner starts it on delivery. Plain Alarm (sound=false) needs only
# the exact-schedule permission, so its own permission surface stays
# narrow.
#
# When a runner is installed it OWNS delivery (the in-app thread does
# not run): it arms the alarm with the OS and calls the port's
# `fire` hook when the alarm triggers, whether the process was alive
# all along or woken by the OS. Without a runner the in-app scheduler
# delivers itself.

module Egui
  module SystemPorts
    module Alarm
      enum Status
        # Everything the requested alarm kind needs is in place.
        Granted
        # The user (or platform policy) refused the permission.
        Denied
        # Grantable, but only through the system settings page —
        # `request_permission` can only open it.
        NeedsSettings
        # No mechanism on this platform (or no runner installed).
        Unsupported
      end

      # The port's native surface, installed by the backend (the
      # Notification.use_native pattern). `sound` is false for plain
      # Alarm, true for SoundAlarm.
      module Runner
        # Arm `id` at the wall-clock time `at`. Returns false when the
        # platform refuses (missing permission, failed arming). The
        # runner owns delivery: when the alarm triggers it calls
        # Alarm.fire(id) — the process may be freshly woken.
        abstract def schedule(id : String, at : Time, sound : Bool) : Bool

        abstract def cancel(id : String) : Nil

        # Permission state for the bundle this alarm kind needs.
        def status(sound : Bool) : Status
          Status::Unsupported
        end

        # Kick the OS prompt / settings page for that bundle. Returns
        # false when nothing could be requested.
        def request(sound : Bool) : Bool
          false
        end
      end

      private record Entry, at : Time, sound : Bool, job : Proc(String, Nil)

      @@lock = Thread::Mutex.new
      @@wakeup = Thread::ConditionVariable.new
      @@entries = {} of String => Entry
      @@runner : Runner?
      @@thread : Thread?
      @@last_error : String?

      # The last failure's reason (a job raised, a delivery failed) —
      # surfaced by UI so a silent alarm is diagnosable. Nil after a
      # clean delivery.
      def self.last_error : String?
        @@last_error
      end

      def self.use(runner : Runner) : Nil
        @@runner = runner
      end

      # Drop the installed runner — the in-process scheduler takes over
      # again (spec hygiene).
      def self.use : Nil
        @@runner = nil
      end

      # Schedule a job at a wall-clock time. Re-scheduling an existing
      # id replaces it. Returns false when the installed runner refused
      # to arm (nothing is stored then — a refused alarm must not look
      # scheduled).
      def self.schedule(id : String, at : Time, &job : String ->) : Bool
        install(id, at, false, job)
      end

      # Drop a scheduled alarm. Safe on unknown ids; returns true when
      # something was actually removed.
      def self.cancel(id : String) : Bool
        @@runner.try(&.cancel(id))
        removed = @@lock.synchronize do
          @@wakeup.signal
          !@@entries.delete(id).nil?
        end
        removed
      end

      def self.scheduled?(id : String) : Bool
        @@lock.synchronize { @@entries.has_key?(id) }
      end

      # Permission state for plain alarms (no sound — the narrow
      # bundle: exact scheduling on Android).
      def self.permission_status : Status
        status_for(false)
      end

      # Request the plain-alarm bundle.
      def self.request_permission : Bool
        request_for(false)
      end

      # Cancel everything (app teardown, spec hygiene); the in-process
      # scheduler thread exits once the registry drains.
      def self.clear : Nil
        ids = @@lock.synchronize do
          @@wakeup.signal
          keys = @@entries.keys
          @@entries.clear
          keys
        end
        ids.each { |id| @@runner.try(&.cancel(id)) }
      end

      # Internal: one registry for both interfaces — SoundAlarm forces
      # sound=true here.
      def self.install(id : String, at : Time, sound : Bool,
                       job : Proc(String, Nil)) : Bool
        if (r = @@runner)
          # Охрана права (точные будильники) живёт в конструкторе
          # объекта-действия SoundAlarm::Action (system_ports/action.cr):
          # создать = проверить, выполнить = run!. Прямой install —
          # внутренняя поверхность порта.
          return false unless r.schedule(id, at, sound)
          @@lock.synchronize { @@entries[id] = Entry.new(at, sound, job) }
          return true
        end
        @@lock.synchronize do
          @@entries[id] = Entry.new(at, sound, job)
          @@wakeup.signal
          ensure_thread
        end
        true
      end

      # Internal: the permission surface — SoundAlarm passes sound=true,
      # plain Alarm sound=false.
      def self.status_for(sound : Bool) : Status
        @@runner.try(&.status(sound)) || Status::Unsupported
      end

      # Internal: see status_for.
      def self.request_for(sound : Bool) : Bool
        (r = @@runner) ? r.request(sound) : false
      end

      # Internal: the delivery hook native runners call when an armed
      # alarm triggers (freshly woken process included). Removes the
      # entry — a delivered alarm fires exactly once, and a duplicate
      # delivery (native + late in-app) is a no-op. Returns false when
      # the id is unknown or already delivered.
      def self.fire(id : String) : Bool
        job = @@lock.synchronize { @@entries.delete(id).try(&.job) }
        return false unless job
        job.call(id)
        true
      rescue e
        @@last_error = "alarm #{id}: #{e.message}"
        false
      end

      # The in-process scheduler: one thread sleeping until the nearest
      # fire time. Woken by schedule/cancel (condition variable), so it
      # never polls; exits when the registry drains and a fresh
      # schedule respawns it. Overdue alarms (the process was frozen
      # asleep past the time) fire immediately, once.
      private def self.ensure_thread : Nil
        return if @@thread
        @@thread = Thread.new do
          loop do
            fire_id : String? = nil
            drained = false
            @@lock.synchronize do
              if @@entries.empty?
                @@thread = nil
                drained = true
              else
                id, entry = @@entries.min_by { |_, e| e.at }
                delta = entry.at - Time.local
                if delta.total_seconds <= 0
                  fire_id = id
                else
                  @@wakeup.wait(@@lock, delta) { }
                end
              end
            end
            fire(fire_id) if fire_id
            break if drained
          end
        end
      end
    end

    # SoundAlarm — Alarm for the wake-and-ring case (see the Alarm
    # header). Same cron surface and id space; sound=true is what makes
    # the backend arm the process-surviving scheduler and what the
    # permission surface covers — on Android the full ring bundle
    # (exact alarm + POST_NOTIFICATIONS + USE_FULL_SCREEN_INTENT +
    # foreground-service audio, the Taxometer wake-and-ring set), on
    # macOS the notification permission alongside exact scheduling.
    module SoundAlarm
      # Объект-действие «поставить звонковый будильник» (паттерн
      # system_ports/action.cr): право декларируется макросом и
      # регистрируется в реестре при загрузке класса, проверяется В
      # КОНСТРУКТОРЕ — при отказе обработчик реестра (дефолт:
      # сообщение + системные настройки) и ActionNotAllowed, объект
      # не создаётся; выполнить — только через run!. Тексты —
      # функции (I18n.t, ключи переводит приложение).
      class Action < SystemPorts::SystemAction
        requirement :exact_alarms,
          label: -> { I18n.t("req.exact_alarms.label") ||
                      "req.exact_alarms.label" },
          hint: -> { I18n.t("req.exact_alarms.hint") ||
                     "req.exact_alarms.hint" }

        def initialize(@id : String, @at : Time, &@job : String ->)
          super() # guard: право проверяется в конструкторе базового класса
        end

        # Арм через порт: ин-процесс шедулер или OS-бэкенд. true —
        # встал (реестр и доставку ведёт порт).
        def run! : Bool
          once!
          Alarm.install(@id, @at, true, @job)
        end
      end

      # Schedule a job that must fire even when the app is not active.
      # Прямой функциональный путь — для неохраняемых вызовов
      # (ин-процесс шедулер); охраняемое действие — Action.new + run!.
      def self.schedule(id : String, at : Time, &job : String ->) : Bool
        Alarm.install(id, at, true, job)
      end

      def self.cancel(id : String) : Bool
        Alarm.cancel(id)
      end

      def self.scheduled?(id : String) : Bool
        Alarm.scheduled?(id)
      end

      # Permission state of the ring bundle.
      def self.permission_status : Alarm::Status
        Alarm.status_for(true)
      end

      # Request the ring bundle (Android: exact alarm + notifications +
      # full-screen intent + FGS audio in one sweep).
      def self.request_permission : Bool
        Alarm.request_for(true)
      end
    end
  end
end
