# Scroll-oracle recorder (driver side): captures the raw wheel stream
# (timestamp, deltas, precise/momentum/phase bits) and caller-provided
# offset samples into an in-memory buffer, then writes them as JSON for
# the compare tool (scripts/compare_scroll.py). Format matches the
# native NSScrollView oracle (examples/native_scroll.m), so the two
# timelines overlay on the same charts.
#
# Buttons (Record/Stop/Save) live in the app (examples/egui_scroll.cr);
# they call start/stop/save here. `start` strips the buffer first:
# everything before the last >=1 s idle gap is dropped, so pre-record
# idle history never pollutes the capture.
require "json"

module Egui
  module ScrollRecorder
    struct ScrollEvent
      getter t, sy, sx, precise, momentum, gesture, inj
      def initialize(@t : Float64, @sy : Float64, @sx : Float64,
                     @precise : Bool, @momentum : Bool, @gesture : Bool,
                     @inj : Bool = false)
      end
    end

    struct OffsetSample
      getter t, y, sy, active, diag
      def initialize(@t : Float64, @y : Float64, @sy : Float64 = 0.0,
                     @active : Bool = true, @diag : String = "")
      end
    end

    # One scheduled event of a loaded foreign recording (native oracle
    # JSON): t is relative to the recording's first event, so the pump
    # re-bases it onto the replay clock. momentum/gesture carry the
    # NSEvent phase bits — the replay must enter the pipeline exactly
    # where the touchpad enters it, phases included (the momentum tail
    # routes through ScrollArea's release path, not the gesture one).
    struct ScheduledEvent
      getter t, sy, sx, precise, momentum, gesture, ended
      def initialize(@t : Float64, @sy : Float64, @sx : Float64,
                     @precise : Bool, @momentum : Bool, @gesture : Bool,
                     @ended : Bool)
      end
    end

    # Touch-oracle mode (android twin of the wheel pipeline): the native
    # android oracle records MotionEvents — finger positions at times,
    # action 0=down 1=move 2=up 3=cancel — and this side replays them
    # as pointer events (from_touch), so ScrollArea's canvas
    # drag-to-scroll and kinetic release run on the IDENTICAL position
    # stream the native ScrollView saw. Compare tool: touch variant of
    # compare_scroll.py; JSON files carry "kind":"touch".
    TOUCH_DOWN = 0
    TOUCH_MOVE = 1
    TOUCH_UP   = 2
    TOUCH_CANCEL = 3

    struct TouchEvent
      getter t, x, y, action, inj
      def initialize(@t : Float64, @x : Float64, @y : Float64,
                     @action : Int32, @inj : Bool = false)
      end
    end

    struct TouchScheduled
      getter t, x, y, action
      def initialize(@t : Float64, @x : Float64, @y : Float64,
                     @action : Int32)
      end
    end

    @@t0 : Time::Instant = Time.instant
    @@events = [] of ScrollEvent
    @@offsets = [] of OffsetSample
    @@recording = false
    @@replay = [] of ScheduledEvent
    @@replay_i = 0
    @@replay_t0 = 0.0
    @@replaying = false
    @@replay_stop_pending = false
    # Post-schedule settle tail (seconds): after the last scheduled
    # event the RESPONSE still runs — a touch fling glides ~1 s — so
    # the capture must outlive the schedule or the release tail is cut
    # mid-flight (the wheel pipeline never needed this: mac momentum
    # rides inside the event stream itself; the touch fling is egui's
    # own response). The pollution window (a live touch landing in the
    # buffer during the tail) is accepted on the oracle device — nobody
    # touches during a replay run there.
    SETTLE_TAIL = 1.0
    @@replay_stop_at = 0.0
    @@native_start_offset = 0.0
    @@kind : Symbol = :wheel
    @@touch = [] of TouchEvent
    @@touch_replay = [] of TouchScheduled
    @@touch_replay_i = 0

    # Which schedule kind is loaded (:wheel mac recording, :touch android
    # MotionEvent recording) — save/load/pump all branch on it.
    def self.kind : Symbol
      @@kind
    end

    # Monotonic seconds since the recorder's epoch — the single clock
    # for both event and offset entries.
    def self.now : Float64
      (Time.instant - @@t0).total_seconds
    end

    def self.recording? : Bool
      @@recording
    end

    def self.events : Array(ScrollEvent)
      @@events
    end

    def self.touch : Array(TouchEvent)
      @@touch
    end

    def self.offsets : Array(OffsetSample)
      @@offsets
    end

    # Strip: drop everything before the last >=1 s idle gap (same rule
    # as the native oracle), then start recording.
    def self.start : Nil
      # A FRESH capture: clear all buffers first. (The old strip rule —
      # drop everything before the last >=1 s idle gap — kept the
      # PREVIOUS run's events alive: the touch buffer survives replays,
      # so a Record after a Play saved stale injected events alongside
      # the fresh live offsets.)
      @@events.clear
      @@touch.clear
      @@offsets.clear
      @@recording = true
    end

    def self.stop : Nil
      @@recording = false
    end

    # Called from the driver's wheel branch. Live input outside an
    # active recording is ignored — post-replay touches must not leak
    # into the buffer (the strip pass only trims the PRE-record tail).
    def self.record_event(sy : Float64, sx : Float64, precise : Bool,
                          momentum : Bool, gesture : Bool,
                          injected : Bool = false) : Nil
      return unless @@recording
      @@events << ScrollEvent.new(now, sy, sx, precise, momentum, gesture,
        injected)
    end

    # Called from the app once per frame while recording. `sy` is the
    # frame's raw input.scroll.y — with it the JSON shows whether a
    # frozen offset had deltas on hand (consumption bug) or none
    # (delivery bug). `active` mirrors the sink arbitration verdict
    # (memory.active_scroll_area? == area id) the frame saw.
    def self.record_offset(y : Float64, sy : Float64 = 0.0,
                           active : Bool = true, diag : String = "") : Nil
      @@offsets << OffsetSample.new(now, y, sy, active, diag) if @@recording
    end

    # Touch-mode twin of #record_event — called from the pump for each
    # injected pointer event (and by a live recorder if the app wants
    # one); live input outside an active recording is ignored.
    def self.record_touch_event(x : Float64, y : Float64, action : Int32,
                                injected : Bool = false) : Nil
      return unless @@recording
      @@touch << TouchEvent.new(now, x, y, action, injected)
    end

    # EGUI_PRESENT_LOG packet stamp (sokol detached loop): the marker
    # rides the frame's packet to the render thread, which logs
    # (tick time, stamp) per present — the VISIBLE staircase from the
    # screen side (see egui_cr_pkt_stamp_set in src/c_extensions/sokol_shim.c).
    def self.stamp(y : Float64) : Nil
      LibEguiCr.pkt_stamp_set(y)
    end

    private def self.strip : Nil
      times = [] of Float64
      @@events.each { |e| times << e.t }
      @@touch.each { |e| times << e.t }
      @@offsets.each { |o| times << o.t }
      times.sort!
      return if times.size < 2
      cut = -1.0
      times.each_cons(2) { |pair| cut = pair[0] if pair[1] - pair[0] >= 1.0 }
      return if cut < 0.0
      @@events.reject! { |e| e.t <= cut }
      @@touch.reject! { |e| e.t <= cut }
      @@offsets.reject! { |o| o.t <= cut }
    end

    def self.save(path : String) : Nil
      touch = @@kind == :touch
      File.open(path, "w") do |f|
        JSON.build(f) do |json|
          json.object do
            json.field("app", "egui")
            json.field("t0", Time.utc.to_unix_f)
            json.field("recording", @@recording)
            json.field("kind", "touch") if touch
            if touch
              json.field("events") do
                json.array do
                  @@touch.each do |e|
                    json.object do
                      json.field("t", e.t)
                      json.field("x", e.x)
                      json.field("y", e.y)
                      json.field("action", e.action)
                      json.field("inj", e.inj ? 1 : 0)
                    end
                  end
                end
              end
            else
              json.field("events") do
                json.array do
                  @@events.each do |e|
                    json.object do
                      json.field("t", e.t)
                      json.field("sy", e.sy)
                      json.field("sx", e.sx)
                      json.field("precise", e.precise ? 1 : 0)
                      json.field("phase", e.gesture ? 1 : 0)
                      json.field("momentum", e.momentum ? 1 : 0)
                      json.field("inj", e.inj ? 1 : 0)
                    end
                  end
                end
              end
            end
            json.field("offsets") do
              json.array do
                @@offsets.each do |o|
                  json.object do
                    json.field("t", o.t)
                    json.field("y", o.y)
                    json.field("sy", o.sy)
                    json.field("active", o.active ? 1 : 0)
                    json.field("diag", o.diag) unless o.diag.empty?
                  end
                end
              end
            end
          end
        end
      end
    end

    # --- foreign-recording replay -------------------------------------
    # The native oracle's JSON loads here; start_replay schedules its
    # events onto this process's clock and the driver's A-loop pumps
    # them into the same event bus real touchpad input uses. The egui
    # offset response is then recorded against the IDENTICAL event
    # sequence the native app ran — overlay the two offset curves and
    # the divergence is pure pipeline behavior.

    def self.load(path : String) : Int32
      data = JSON.parse(File.read(path))
      raw = data["events"].as_a
      base = raw.empty? ? 0.0 : raw[0]["t"].as_f
      # The starting offset of the native capture — the replay must
      # begin from the SAME scroll position, or edge-clamped phases of
      # the gesture (e.g. an up-leg recorded from mid-gesture) diverge
      # against a view parked elsewhere.
      @@native_start_offset = data["offsets"].as_a.first?.try(&.["y"].as_f) || 0.0
      if data["kind"]?.try(&.as_s) == "touch"
        @@kind = :touch
        @@touch_replay = raw.map do |e|
          TouchScheduled.new(e["t"].as_f - base, e["x"].as_f, e["y"].as_f,
            e["action"].as_i)
        end
        @@touch_replay_i = 0
        @@touch_replay.size
      else
        @@kind = :wheel
        @@replay = raw.map do |e|
          phase = e["phase"].as_i? || 0
          ScheduledEvent.new(e["t"].as_f - base, e["sy"].as_f, e["sx"].as_f,
            e["precise"].as_i != 0, e["momentum"].as_i? != 0,
            phase != 0, (phase & 0x8) != 0) # NSEventPhaseEnded bit
        end
        @@replay_i = 0
        @@replay.size
      end
    rescue ex
      STDERR.puts "[replay] load failed: #{ex.message}"
      0
    end

    # The loaded native recording's starting scroll offset (px) — the
    # app applies it before starting the replay.
    def self.native_start_offset : Float64
      @@native_start_offset
    end

    def self.replaying? : Bool
      @@replaying
    end

    # Progress for the UI: events already pumped / total.
    def self.replay_pos : {Int32, Int32}
      @@kind == :touch ? {@@touch_replay_i, @@touch_replay.size}
                       : {@@replay_i, @@replay.size}
    end

    # Seconds until the next scheduled event fires (0.0 when overdue),
    # nil when no replay is running — the A-loop caps its pipe wait by
    # this so an idle worker still wakes exactly on the schedule. A
    # pending capture stop wakes the loop at the SETTLE_TAIL deadline
    # too: after the last event nothing repaints, and without this the
    # stop would only fire on the next frame whenever that happens to
    # come — the capture stayed open for minutes (observed: one
    # straggler offset sample 15 minutes after the gesture).
    def self.replay_next_in : Float64?
      if @@replay_stop_pending
        return {@@replay_stop_at - now, 0.0}.max
      end
      return nil unless @@replaying
      if @@kind == :touch
        return nil unless @@touch_replay_i < @@touch_replay.size
        {@@replay_t0 + @@touch_replay[@@touch_replay_i].t - now, 0.0}.max
      else
        return nil unless @@replay_i < @@replay.size
        {@@replay_t0 + @@replay[@@replay_i].t - now, 0.0}.max
      end
    end

    # Begin: a FRESH capture (the buffer holds the previous replay's
    # events otherwise — the 110-vs-111 bookkeeping bug), strip, then
    # the schedule re-bases onto now + delay.
    def self.start_replay(delay : Float64 = 0.5) : Nil
      return if @@kind == :touch ? @@touch_replay.empty? : @@replay.empty?
      @@events.clear
      @@touch.clear
      @@offsets.clear
      @@recording = true
      @@replay_t0 = now + delay
      @@replay_i = 0
      @@touch_replay_i = 0
      @@replay_stop_pending = false
      @@replaying = true
    end

    def self.stop_replay : Nil
      @@replaying = false
    end

    # Raw screen px (MotionEvent space) → egui points: the SAME scale
    # the event delivery path divides real touches by. NOT Display.dpr
    # — on android dpr is nil and the raw px would land outside the
    # points UI (the drag would never engage).
    private def self.touch_pos(x : Float64, y : Float64) : Egui::Pos2
      scale = Egui::Driver::Sokol.input_scale
      Egui::Pos2.new(x / scale, y / scale)
    end

    # Shared read-only empty batch. The not-replaying case is the
    # steady state — #replay_due runs on EVERY A-loop iteration, and a
    # fresh `[] of Egui::Event` there was 24 B/frame of garbage in the
    # stationary frame (caught by the alloc log). Consumers only
    # iterate or concat FROM the returned batch, never into it.
    REPLAY_NONE = [] of Egui::Event

    # Called once per A-loop iteration. Returns the events due at this
    # instant — wheel recordings as egui scroll events (the same scroll
    # deltas real input uses — precise flag and NSEvent phase bits ride
    # along), touch recordings as pointer events with from_touch (the
    # positions scroll_area's canvas drag-to-scroll and its kinetic
    # release consume — the android twin of the touchpad wheel). Deltas
    # are RAW native points: sokol's macOS live path hands
    # scrollingDeltaY over AS-IS (the ÷10 "lines" convention is
    # emscripten/win32, not macOS — the old ×0.1 injection entered the
    # pipeline 10× below the touchpad and PRECISE_SCALE was tuned
    # 4.3–7 to compensate). Replay must enter exactly where real input
    # enters it, phases included, or the response won't compare.
    def self.replay_due : Array(Egui::Event)
      return REPLAY_NONE unless @@replaying
      due = [] of Egui::Event
      rel = now - @@replay_t0
      if @@kind == :touch
        while @@touch_replay_i < @@touch_replay.size &&
              @@touch_replay[@@touch_replay_i].t <= rel
          e = @@touch_replay[@@touch_replay_i]
          pos = touch_pos(e.x, e.y)
          case e.action
          when TOUCH_DOWN
            due << Egui::Event.pointer_pressed(pos, from_touch: true)
          when TOUCH_MOVE
            due << Egui::Event.pointer_moved(pos, from_touch: true)
          else # TOUCH_UP / TOUCH_CANCEL
            due << Egui::Event.pointer_released(pos, from_touch: true)
          end
          @@touch_replay_i += 1
        end
      else
        while @@replay_i < @@replay.size && @@replay[@@replay_i].t <= rel
          e = @@replay[@@replay_i]
          due << Egui::Event.scroll(
            Egui::Vec2.new(e.sx, -e.sy), e.precise,
            gesture: e.gesture, momentum: e.momentum, ended: e.ended)
          @@replay_i += 1
        end
      end
      if (@@kind == :touch ? @@touch_replay_i : @@replay_i) >=
         (@@kind == :touch ? @@touch_replay.size : @@replay.size)
        @@replaying = false
        # Schedule exhausted — the capture must stop (a live touch
        # after the replay would pollute the offset recording, 277
        # real events in one session), but NOT HERE: this batch is
        # returned to the A-loop, which records it right after this
        # call returns; flipping @@recording now silently dropped the
        # final 1-2 schedule events from the saved capture. The
        # driver calls #replay_capture_stop on its next pump, after
        # the batch is recorded — and THAT stop waits out
        # SETTLE_TAIL first, so the post-schedule release tail
        # (the touch fling) lands in the capture.
        @@replay_stop_at = now + SETTLE_TAIL
        @@replay_stop_pending = true
      end
      due
    end

    # A-loop side: stop the capture one pump after the schedule ran
    # out — the final batch is recorded by then, and live input after
    # the replay still never lands in the buffer. The stop itself
    # waits out SETTLE_TAIL first: the post-schedule response (the
    # touch fling glide) must land in the capture before it closes.
    def self.replay_capture_stop : Nil
      return unless @@replay_stop_pending
      return if now < @@replay_stop_at
      @@replay_stop_pending = false
      @@recording = false
    end
  end
end
