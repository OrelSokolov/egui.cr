# Live phase tracker for the detached produce loop — the "where is
# produce_frame parked" diagnostics for the Logos-click hang.
#
# Every `Bench.span` entry records its name here (spans nest, so the
# LAST one set is the deepest live span), plus the driver's coarse
# produce_frame markers. A ticker fiber on the SAME scheduler context
# (spawned in Sokol#a_loop) beats 4 Hz and prints "[phase] STUCK at
# <span> for Ns" while an open frame fails to advance: a produce
# fiber parked on a Crystal-level wait (Channel/evented IO) leaves
# the scheduler free to run the ticker, so the park location surfaces
# on stderr within ~2 s — where the C watchdog can only say
# "somewhere inside produce_frame".
#
# Between frames nothing is judged (the produce bracket gates the
# ticker), and EGUI_PHASE=0 turns the span-entry hook into a no-op.

module Egui
  module Phase
    @@enabled : Bool = ENV["EGUI_PHASE"]? != "0"
    @@t0 = Time.instant
    @@current : String? = nil
    @@since : Float64 = 0.0
    @@last_report : Float64 = 0.0
    @@producing : Bool = false

    def self.enabled? : Bool
      @@enabled
    end

    # Called at every Bench.span entry and by the driver's produce
    # markers. Deepest span wins — it is simply the last writer.
    def self.set(name : String) : Nil
      return unless @@enabled
      @@current = name
      @@since = now
    end

    def self.clear : Nil
      @@current = nil
    end

    # The produce_frame bracket: stuckness is only judged while a
    # frame is open, so a lingering last-span name between frames is
    # not a false report.
    def self.produce_open! : Nil
      @@producing = true
    end

    def self.produce_close! : Nil
      @@producing = false
    end

    def self.now : Float64
      (Time.instant - @@t0).total_seconds
    end

    # One ticker beat: the stuck line to print, or nil. Rate-limited
    # to ~1 report/second.
    def self.stuck_line : String?
      return nil unless @@producing
      ph = @@current
      return nil unless ph
      t = now
      age = t - @@since
      return nil unless age > 1.5 && t - @@last_report >= 1.0
      @@last_report = t
      "[phase] %8.3f STUCK at %s for %.1fs" % {t, ph, age}
    end
  end
end
