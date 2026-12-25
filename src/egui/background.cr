# Egui::Background — run a block on its own OS thread and return its
# result to the calling fiber.
#
# Why: the whole Crystal side of an egui app — the A-loop (frame
# production, input, the MVC pump) AND the background fibers (job
# workers, async scans) — lives in ONE Concurrent execution context
# with a single worker (the driver creates it with capacity: 1, see
# driver/sokol.cr). A CPU-bound body that never yields monopolizes
# that worker for as long as it runs: no frame gets produced and the
# window freezes. Moving the body to an Isolated context (its own
# thread and scheduler) frees the worker — the calling fiber parks on
# a channel (an evented park costs the worker nothing), and the
# result — or the exception — is delivered back when the body ends.
# The block's exception is re-raised in the calling fiber, so retries
# and task-fail handlers see the job's honest end.
#
# The block must be thread-safe and touch no frame-loop state: DB (a
# connection pool), the file system, ports and mutexes are fine; UI
# state and rt-side structures are not. Fire-and-forget daemon loops
# (the image decode pool, the preview cache) keep spawning
# Fiber::ExecutionContext::Isolated directly — perform is for the
# run-and-await shape, #fire for the poll-your-own-state one.
#
# Before 1.21 / under -Dwithout_mt there is no
# Fiber::ExecutionContext hierarchy: the block runs inline on the
# calling fiber (the patched cross compilers and headless runs keep
# working).

module Egui
  module Background
    # Run `block` on its own thread and return its value to the
    # calling fiber. Re-raises the block's exception in the caller.
    def self.perform(name : String, &block : -> T) : T forall T
      # The closure is built BEFORE the {% if %} branches: code inside
      # {% if %} does not participate in closure capture (the
      # qs-gallery-scan pattern).
      done = Channel(T | Exception).new
      run = -> do
        begin
          done.send(block.call)
        rescue ex
          done.send(ex)
        end
      end
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
        Fiber::ExecutionContext::Isolated.new(name, &run)
      {% else %}
        run.call
      {% end %}
      result = done.receive
      if result.is_a?(Exception)
        raise result
      end
      result
    end

    # Fire-and-forget `block` on its own thread: no channel, no
    # result delivery — the caller keeps polling shared state (the
    # daemon-loop / loader shape apps previously hand-rolled with a
    # local Isolated spawner, e.g. voicenotes' Stt model load). Same
    # thread-safety contract as #perform. See Egui::Busy for the
    # pollable-job layer built on top of this.
    def self.fire(name : String, &block : ->) : Nil
      # The closure is built BEFORE the {% if %} branches: code inside
      # {% if %} does not participate in closure capture (the
      # qs-gallery-scan pattern).
      run = -> { block.call }
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
        Fiber::ExecutionContext::Isolated.new(name, &run)
      {% else %}
        run.call
      {% end %}
    end
  end
end
