# Spawn-fiber crash funnel — feeds Egui::CrashReport (the standard
# crash window, egui/crash_report.cr) from EVERY spawned fiber.
#
# stdlib's Fiber#run swallows a raise in a spawned fiber: it prints
# "Unhandled exception in spawn" to STDERR and kills the fiber only —
# the process lives on, the render loop keeps drawing, and an app
# whose boot fiber died just hangs (the OldXiaomi case: a TZ parse
# error killed the init fiber mid-boot, leaving a forever-splash with
# the cause buried as one info-level logcat line).
#
# Every non-main fiber is created through the single stdlib funnel
# `Fiber.new(name, [execution_context], &proc)` — top-level spawn,
# scheduler workers, execution contexts (Isolated watchdogs incl.).
# Redefining that one entry wraps the block in a rescue that reports
# to CrashReport.on_fiber_exception BEFORE Fiber#run's own rescue can
# swallow it. The fiber still dies (same end state as stdlib), but
# the crash shows: STDERR keeps the classic report and the next frame
# draws the green-bug window with the full backtrace.
#
# Kept in --release (unlike the loop guard): one closure per spawn is
# nothing against the stack checkout a spawn already pays, and a
# fiber crash at the client's must still surface.
#
# The redefinition mirrors the stdlib funnel signature exactly: the
# execution_context parameter exists in MT builds, -Dwithout_mt drops
# it. The {% begin %} wrapper matches stdlib's own — the 1.21 parser
# only accepts macro conditionals in a parameter list inside one. The
# whole reopen is gated on 1.21+: the patched 1.20-based cross
# compilers (iOS, armv7-Android) keep the plain stdlib behavior
# (silent print) rather than risk a signature mismatch there.

module Egui
  module FiberCrash
    # The per-fiber wrapper: run the block; on a raise, report and end
    # the fiber quietly (stdlib would have ended it after printing).
    def self.wrap(name : String?, proc : ->) : ->
      -> do
        begin
          proc.call
        rescue ex : Exception
          Egui::CrashReport.on_fiber_exception(ex, name)
        end
      end
    end
  end
end

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
class Fiber
  {% begin %}
  def self.new(name : String? = nil, {% if !flag?(:without_mt) && !flag?(:preview_mt) || flag?(:execution_context) %}execution_context : ExecutionContext = ExecutionContext.current,{% end %} &proc : ->) : self
    wrapped = Egui::FiberCrash.wrap(name, proc)
    previous_def(name, {% if !flag?(:without_mt) && !flag?(:preview_mt) || flag?(:execution_context) %}execution_context,{% end %}) { wrapped.call }
  end
  {% end %}
end
{% end %}
