# System port BackgroundTasks: cross-platform job progress with a
# store, plus the OS surface that keeps the jobs ALIVE in the
# background (the port's reason to exist).
#
# The jobs (hashing, indexing, transfers — job code, not frame code)
# report their progress into the port's store from their own fibers;
# the frame only READS the store (`tasks` snapshot + `version` gate)
# and never pushes anything. That inversion is the lesson of evaalarm:
# the frame loop parks when the app goes background (on Android the
# choreographer stops on SUSPENDED), so a tray/notifications surface
# fed by the frame goes stale — the JOB must push. The port serializes
# the store into a bundle and drives the installed implementation
# directly (thread-safe; on Android the JNI worker thread — see
# src/c_extensions/sokol_shim.c sh_jni_run — carries the call, frames or no
# frames).
#
# The lifecycle of the OS surface is refcounted by the ACTIVE tasks
# (Queued/Running/Paused): the first one starts it, an empty active
# set stops it. On Android the implementation rides the framework's
# foreground service (EguiCrTrayService via the sysport tray bridge):
# the FGS is what exempts the process from the background freeze/kill
# that otherwise stops in-process job fibers dead (the observed
# "hashing stops when the app goes background"). A refused start
# (missing FOREGROUND_SERVICE permission, a background-start
# restriction on Android 12+) is a REFUSAL, not a crash: the store
# keeps working (shadow mode — jobs run, no notification), and the
# next `start` retries.
#
# Cancellation from the OS surface travels the wake path: the
# notification's «Стоп» action → EguiCrTrayService click → sys ring →
# doorbell (one frame even while parked) → Android.pump →
# `enqueue_click` → cancel(main). The job observes it on its next
# task boundary through `canceled?(id)` — the same fence the in-app
# «Остановить» buttons use.
#
# Statuses persist where the app already keeps them (transfers,
# hash_cache) — the port's store is runtime-only and adds no tables.

module Egui
  module SystemPorts
    module BackgroundTasks
      # Task lifecycle. Queued is settable programmatically (a job
      # declared before its fiber starts); the surface only counts
      # Queued/Running/Paused as active.
      enum Status
        Queued
        Running
        Paused
        Canceled
        Failed
        Done
      end

      # One task's visible state — a frozen snapshot: every store
      # mutation REPLACES the map entry with a new Task, so a slice
      # taken by a frame never mutates under it.
      class Task
        getter id : String
        getter title : String
        getter status : Status
        getter done : Int64
        getter total : Int64
        getter error : String?

        def initialize(@id : String, @title : String, @status : Status,
                       @done : Int64 = 0_i64, @total : Int64 = 0_i64,
                       @error : String? = nil)
        end

        # 0..100; an indeterminate task (total == 0) reports 0.
        def percent : Int32
          return 0 if @total <= 0
          ((@done * 100) // @total).clamp(0_i64, 100_i64).to_i32
        end

        def indeterminate? : Bool
          @total <= 0
        end

        # Terminal states — the job loop treats these as "stop".
        def stopped? : Bool
          @status.canceled? || @status.failed? || @status.done?
        end

        # Counts for the surface's refcount (see Status comment).
        def active? : Bool
          @status.queued? || @status.running? || @status.paused?
        end

        # Store-internal: the next snapshot (frozen-copy discipline).
        def internal_next(status : Status, done : Int64 = @done,
                          total : Int64 = @total, error : String? = @error) : Task
          Task.new(@id, @title, status, done, total, error)
        end
      end

      # The port's native surface seam (the Alarm::Runner pattern):
      # installed by the backend when the platform has one. The port
      # hands over ready-made strings — no store leaking across the
      # seam. `actions` carries the notification's buttons as
      # {id, title} pairs (id 0 stays reserved for "open the app" on
      # the Android service's side).
      class Implementation
        def supported? : Bool
          false
        end

        # Start the surface (post the notification / start the FGS).
        # Returns false when the platform refused — shadow mode.
        def create(title : String, text : String,
                   actions : Array({id: Int32, title: String})) : Bool
          false
        end

        # Re-post the surface with a fresh bundle (throttled by the
        # port: >= PUSH_INTERVAL apart, only on a content change).
        def update(title : String, text : String,
                   actions : Array({id: Int32, title: String})) : Nil
        end

        # Tear the surface down (last active task gone).
        def stop : Nil
        end
      end

      # ── the store ─────────────────────────────────────────────────

      @@lock = Thread::Mutex.new
      @@tasks = {} of String => Task
      @@version = 0_i64
      @@impl : Implementation = Implementation.new
      @@surface = false         # create succeeded; update/stop owed
      @@refused = false         # create refused → shadow until next start
      @@main_id : String? = nil # the task the surface is showing
      @@last_text = ""
      @@last_push = Time.instant

      # Minimum interval between notification re-posts (see
      # Implementation#update). Lifecycle events bypass it.
      PUSH_INTERVAL = 0.5.seconds

      # The «Стоп» action id (0 is the reserved open-the-app slot on
      # the Android service; 1 is the first app-owned slot).
      STOP_ID = 1

      # Install the platform implementation (called by the backend).
      def self.use(impl : Implementation) : Nil
        @@lock.synchronize { @@impl = impl }
      end

      # Drop the installed implementation and reset the store — the
      # headless no-op default takes over again (spec hygiene).
      def self.use : Nil
        impl, had_surface = @@lock.synchronize do
          impl = @@impl
          surface = @@surface
          reset_locked
          @@impl = Implementation.new
          {impl, surface}
        end
        impl.stop if had_surface
      end

      # Reset the store and the surface bookkeeping (spec hygiene /
      # app teardown); keeps the installed implementation, tears a
      # live surface down through it.
      def self.clear : Nil
        impl, had_surface = @@lock.synchronize do
          impl = @@impl
          surface = @@surface
          reset_locked
          {impl, surface}
        end
        impl.stop if had_surface
      end

      # ── job side (thread-safe, called from job fibers) ────────────

      # Declare-and-run a task. Re-`start` of a live id restarts it
      # (the transfer-retry case). The first active task starts the
      # OS surface; a refusal parks the port in shadow mode (the
      # store lives, nothing is posted) until the next start retries.
      def self.start(id : String, title : String, total : Int64 = 0_i64) : Nil
        push force: true do
          @@tasks[id] = Task.new(id, title, Status::Running, 0_i64, total)
          @@main_id = id
          # A fresh start retries the surface even after a refusal
          # (shadow mode holds until the next start, not forever).
          @@refused = false
          true
        end
      end

      # Progress report: `done` of `total` (total may be refined when
      # the queue grows). Throttled to PUSH_INTERVAL — only the last
      # report within a window reaches the surface. Unknown ids are
      # ignored (start first).
      def self.report(id : String, done : Int64, total : Int64? = nil) : Nil
        push force: false do
          if (t = @@tasks[id]?)
            # Reports never resurrect a terminal task; a paused one
            # stays paused (progress may keep arriving underneath).
            status = t.stopped? || t.status.paused? ? t.status : Status::Running
            @@tasks[id] = t.internal_next(status, done, total || t.total)
            @@main_id = id
            true
          else
            false
          end
        end
      end

      # Successful completion (terminal).
      def self.finish(id : String) : Nil
        push force: true do
          if (t = @@tasks[id]?)
            @@tasks[id] = t.internal_next(Status::Done, error: nil)
            true
          else
            false
          end
        end
      end

      # Failure (terminal) — `error` shows in the surface/UI.
      def self.fail(id : String, error : String) : Nil
        push force: true do
          if (t = @@tasks[id]?)
            @@tasks[id] = t.internal_next(Status::Failed, error: error)
            true
          else
            false
          end
        end
      end

      # User pause/resume (the notification «Стоп» maps to cancel).
      def self.pause(id : String) : Nil
        push force: true do
          if (t = @@tasks[id]?)
            @@tasks[id] = t.internal_next(Status::Paused)
            true
          else
            false
          end
        end
      end

      def self.resume(id : String) : Nil
        push force: true do
          if (t = @@tasks[id]?)
            @@tasks[id] = t.internal_next(Status::Running)
            true
          else
            false
          end
        end
      end

      # Cancellation (terminal). The job observes it via canceled? on
      # its next task boundary — that is the ONLY way a «Стоп» from
      # the notification reaches a running loop.
      def self.cancel(id : String) : Nil
        push force: true do
          if (t = @@tasks[id]?)
            @@tasks[id] = t.internal_next(Status::Canceled)
            true
          else
            false
          end
        end
      end

      # True when the task was canceled — the job's stop fence,
      # checked on task boundaries. Cheap (uncontended mutex).
      def self.canceled?(id : String) : Bool
        @@lock.synchronize { @@tasks[id]?.try(&.status.canceled?) || false }
      end

      # The latest snapshot of one task (nil = unknown id).
      def self.task(id : String) : Task?
        @@lock.synchronize { @@tasks[id]? }
      end

      # ── frame side (read-only snapshots) ──────────────────────────

      # All live task snapshots, insertion-ordered. Terminal tasks
      # stay until re-started or `clear` — history is the app's job
      # (its own tables); unbounded retention is the app's choice.
      def self.tasks : Array(Task)
        @@lock.synchronize { @@tasks.values }
      end

      # Store version — bumped on every mutation. The frame compares,
      # rebuilds its slice, moves on (the publish pattern).
      def self.version : Int64
        @@lock.synchronize { @@version }
      end

      # Any active (Queued/Running/Paused) task — the surface's
      # refcount, surfaced for UI gating («фоновые задачи идут»).
      def self.running? : Bool
        @@lock.synchronize { @@tasks.values.any?(&.active?) }
      end

      # The error of the most recent Failed task (nil = none) — the
      # UI's diagnosability hook.
      def self.last_error : String?
        @@lock.synchronize do
          @@tasks.values.reverse.find(&.status.failed?).try(&.error)
        end
      end

      # True while the port owns the platform's tray/notification
      # surface — the Android pump routes service clicks to the owner
      # (an app must not race MobileTray and BackgroundTasks for the
      # one service).
      def self.owns_surface? : Bool
        @@lock.synchronize { @@surface }
      end

      # ── internals ─────────────────────────────────────────────────

      # Delivery hook for the Android pump (the service's «Стоп»
      # click through the sys ring + doorbell wake — one frame even
      # with the loop parked): STOP_ID cancels the task the surface
      # is showing (main).
      def self.enqueue_click(id : Int32) : Nil
        main = @@lock.synchronize { @@main_id }
        cancel(main) if main && id == STOP_ID
      end

      private def self.bump : Nil
        @@version += 1_i64
      end

      private def self.reset_locked : Nil
        @@tasks.clear
        bump
        @@surface = false
        @@refused = false
        @@main_id = nil
        @@last_text = ""
      end

      # What the implementation owes after one store mutation.
      private record Pending, action : Symbol, title : String = "",
                             text : String = "", main_id : String = ""

      # Apply the mutation block under the lock, decide what the
      # implementation owes, then drive the implementation OUTSIDE the
      # lock (it crosses into JNI — never under the store mutex).
      # `force` bypasses the throttle for lifecycle events.
      private def self.push(force : Bool, &) : Nil
        pending = @@lock.synchronize do
          next unless yield # the block mutated nothing
          bump
          active = @@tasks.values.select(&.active?)
          if active.empty?
            # The store drained: tear the surface down and forget any
            # refusal — the next start retries from a clean slate.
            if @@surface
              @@surface = false
              @@refused = false
              @@main_id = nil
              next Pending.new(:stop)
            end
            next Pending.new(:none)
          end
          main = @@main_id.try { |id| active.find { |t| t.id == id } } || active.first
          bundle = serialize(main, active.size)
          unless force
            next Pending.new(:none) if Time.instant - @@last_push < PUSH_INTERVAL
            next Pending.new(:none) if bundle[:text] == @@last_text
          end
          @@last_text = bundle[:text]
          @@last_push = Time.instant
          if @@surface
            Pending.new(:update, bundle[:title], bundle[:text], main.id)
          elsif @@refused
            Pending.new(:none) # shadow mode: the store lives, no surface
          else
            Pending.new(:create, bundle[:title], bundle[:text], main.id)
          end
        end

        return unless pending
        return if pending.action == :none
        impl = @@lock.synchronize { @@impl }
        case pending.action
        when :stop
          impl.stop
        when :create
          ok = impl.create(pending.title, pending.text, actions_wire)
          @@lock.synchronize do
            @@refused = !ok
            @@surface = ok
            @@main_id = ok ? pending.main_id : nil
          end
          # Lost-race guard: the active set may have drained while
          # create ran outside the lock — a surface nobody wants must
          # not linger as a permanent FGS notification.
          if ok && !running?
            @@lock.synchronize do
              @@surface = false
              @@refused = false
              @@main_id = nil
            end
            impl.stop
          end
        when :update
          impl.update(pending.title, pending.text, actions_wire)
        end
      end

      # The visible bundle: the main task's title + a progress line;
      # concurrent tasks get an "ещё N" tail. Determinate tasks read
      # «X из Y (Z%)», indeterminate ones just the count.
      private def self.serialize(main : Task, active_count : Int32)
        text = if main.indeterminate?
                 main.done > 0 ? "#{main.done}" : "…"
               else
                 "#{main.done} из #{main.total} (#{main.percent}%)"
               end
        text += " · ещё #{active_count - 1} задач" if active_count > 1
        {title: main.title, text: text}
      end

      private def self.actions_wire : Array({id: Int32, title: String})
        [{id: STOP_ID, title: "Стоп"}]
      end
    end
  end
end
