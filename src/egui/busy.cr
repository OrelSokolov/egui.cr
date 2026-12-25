# Egui::Busy — the fire-and-forget half of off-frame work, the
# busy-screen pattern's engine.
#
# The shape (voicenotes' STT is the reference): an app kicks off a
# heavy task and shows a busy page — label + spinner — until it lands.
# `Background.perform` is the run-and-await half (the caller parks on a
# channel); this one never blocks anyone: the body runs on its own OS
# thread (a CPU-bound body must not monopolize the single worker
# fiber), the frame only POLLS the job (`done?`/`error` in update —
# never a blocking receive), and completion rings the driver doorbell
# (`Driver::Base#wake`) so the result shows up in the next frame even
# while the loop is parked.
#
# `task: true` also registers the job in SystemPorts::BackgroundTasks
# (the Android FGS surface — the job survives backgrounding, with a
# notification and a «Стоп» action observed via BackgroundTasks.
# canceled?(id) on the job's own boundaries). Off by default: a
# seconds-long job with the busy page on screen needs no OS surface.
#
# The body may touch the file system, ports and mutex-guarded stores;
# UI state is off-limits (it is written on the job thread). Exceptions
# never escape the job — they land in `error` for the harvest.

require "./system_ports/background_tasks"

module Egui
  module Busy
    # One running job: pollable state for the frame, written by the
    # job thread. Kept deliberately dumb — no callbacks, no result
    # plumbing; the app decides what "done" means in its harvest.
    class Job
      getter id : String
      getter label : String
      getter error : String?
      getter? done : Bool = false

      @task : Bool
      @mutex = Thread::Mutex.new

      def initialize(@id : String, @label : String, @task : Bool)
      end

      def failed? : Bool
        !@error.nil?
      end

      def running? : Bool
        !done?
      end

      # Job-thread wrapper: runs the body, captures its exception,
      # flips the state, reports to BackgroundTasks (when registered)
      # and wakes the render loop. `Background.fire` calls this.
      def perform(body : ->) : Nil
        error = nil
        begin
          body.call
        rescue ex : Exception
          error = ex.message || ex.class.name
        end
        @mutex.synchronize do
          @error = error
          @done = true
        end
        if @task
          if error
            Egui::SystemPorts::BackgroundTasks.fail(@id, error)
          else
            Egui::SystemPorts::BackgroundTasks.finish(@id)
          end
        end
        Egui::Driver::Base.current.try(&.wake)
      end
    end

    @@seq = 0_u64
    @@jobs = [] of Job
    @@mutex = Thread::Mutex.new

    # Run `body` off the frame loop and return the pollable job. The
    # busy page should go up in the same breath (the app's own
    # `redirect_to`), and the app's update polls `done?` to harvest.
    def self.run(label : String, task : Bool = false, &body : ->) : Job
      job = Job.new(next_id, label, task)
      @@mutex.synchronize do
        prune_finished_locked
        @@jobs << job
      end
      Egui::SystemPorts::BackgroundTasks.start(job.id, label) if task
      Egui::Background.fire("busy-#{job.id}") { job.perform(body) }
      job
    end

    # Any live job — the app's animate gate while a busy page is up.
    # (Finished jobs leave the registry on the next call.)
    def self.running? : Bool
      @@mutex.synchronize do
        prune_finished_locked
        !@@jobs.empty?
      end
    end

    # Drop the registry (spec hygiene; live jobs keep running).
    def self.reset : Nil
      @@mutex.synchronize { @@jobs.clear }
    end

    private def self.next_id : String
      @@seq += 1
      "busy-#{@@seq}"
    end

    private def self.prune_finished_locked : Nil
      @@jobs.reject!(&.done?)
    end
  end
end
