module Egui
  # A STATEFUL widget for the back/forward trackpad gesture — the
  # counterpart of the browser's edge-swipe navigation.
  #
  # The backend (sokol modifier bits, see `Event#scroll_gesture?`)
  # classifies every precise scroll delta:
  #   * gesture  — the fingers are ON the glass (NSEvent.phase != 0);
  #   * momentum — the OS tail streaming ~1 s after the fingers lift;
  #   * end      — the lift-off event itself (phase Ended/Cancelled).
  # That turns the event stream into a real state machine:
  #
  #   idle ──drag──▶ drag ──threshold/flick──▶ consumed ──lift──▶ idle
  #                    │                          (deltas ignored,
  #                    │                           momentum must end)
  #                    └─lift below the toss distance─▶ idle (indicator off)
  #
  # The whole point of holding state: a resting finger emits NO events,
  # so an eventless-frame accumulator cannot tell "paused" from "over".
  # This widget can — the indicator holds while the finger rests, snaps
  # back when released short of the commit distance, and commits on
  # either enough travel (THRESHOLD), one fast frame (FLICK) or a
  # release past the toss distance (RELEASE).
  #
  # Displacement sign follows the scroll deltas directly (the caller
  # scales sapp units to points): positive = the BACK direction, so
  # #displacement IS the indicator — its size tracks the fingers 1:1.
  class NavGesture
    # Points of accumulated travel that commit navigation.
    THRESHOLD = 80.0_f32
    # Points in ONE frame (~600 pt/s) — a fast flick commits instantly.
    FLICK = 10.0_f32
    # Release below THRESHOLD still commits from this distance on up
    # (a light toss that runs out of travel).
    RELEASE = 0.5_f32 * THRESHOLD
    # Seconds of drag silence before treating the gesture as over —
    # a finger resting on the glass is a HOLD, not an end, so this is
    # a safety valve for a missed terminal event, not a feature.
    HOLD_TIMEOUT = 1.0_f32

    # Current signed displacement in points: positive = back (the left
    # edge indicator), negative = forward. It equals the fingers' travel
    # while they are on the glass and zeroes on lift-off.
    getter displacement : Float32 = 0.0_f32

    # The phase the gesture is in this frame (:idle / :drag /
    # :consumed). The indicator is visible while dragging — INCLUDING
    # on eventless frames (a resting finger).
    getter phase : Symbol = :idle

    def initialize
      @quiet = 0.0_f32
    end

    # One frame with fingers on the glass (gesture-phase deltas):
    # `delta` is the frame's scaled horizontal delta, `fresh` marks a
    # began-phase event (the FIRST event of a NEW touch). Returns
    # :back / :forward on the frame the gesture commits, nil otherwise.
    def drag(delta : Float32, fresh : Bool = false) : Symbol?
      @quiet = 0.0_f32
      if phase == :consumed
        # The gesture already fired. Leftover motion of the SAME
        # gesture (the fingers kept sliding past the commit) stays
        # swallowed — but the fingers coming BACK (a began event:
        # a new touch cancels the old momentum in flight) restarts
        # the gesture. Without this, a quick second swipe during
        # the ~1 s momentum tail is eaten whole — the "sometimes
        # the gesture stops working" trap.
        return nil unless fresh
        @displacement = 0.0_f32
        @phase = :drag
      end
      if phase == :idle
        @displacement = 0.0_f32
        @phase = :drag
      end
      @displacement = (@displacement + delta)
        .clamp(-3.0_f32 * THRESHOLD, 3.0_f32 * THRESHOLD)
      if @displacement.abs >= THRESHOLD || delta.abs >= FLICK
        dir = @displacement > 0 ? :back : :forward
        @phase = :consumed
        @displacement = 0.0_f32
        dir
      end
    end

    # One momentum frame: the fingers are already off the glass. The
    # first such frame after a drag is the RELEASE — evaluate it.
    def momentum : Symbol?
      @quiet = 0.0_f32
      release if phase == :drag
      nil
    end

    # The explicit lift-off event (NSEvent phase Ended/Cancelled) —
    # same release evaluation, and the exit from :consumed.
    def lift : Symbol?
      @quiet = 0.0_f32
      return release if phase == :drag
      @phase = :idle if phase == :consumed
      nil
    end

    # Animation/idle bookkeeping — call EVERY frame (dt in seconds),
    # eventless frames included: it holds the drag through pauses and
    # ends the gesture after a long silence (a missed terminal event).
    def tick(dt : Float32) : Nil
      @quiet += dt
      case phase
      when :drag
        # a resting finger is a hold; only a long silence (a missed
        # terminal event) releases the gesture
        release if @quiet > HOLD_TIMEOUT
      when :consumed
        @phase = :idle if @quiet > 0.25 # momentum tail ran out
      end
    end

    # Indicator visibility: live while the fingers are on the glass
    # (resting or moving) — gone the frame they lift.
    def hint? : Bool
      phase == :drag && @displacement.abs > 0.5
    end

    # Which edge the indicator belongs to this frame.
    def hint_side : Symbol
      @displacement > 0 ? :left : :right
    end

    # Indicator progress 0..1 (clamped past the commit distance).
    def hint_progress : Float32
      (@displacement.abs / THRESHOLD).clamp(0.0_f32, 1.0_f32)
    end

    def reset : Nil
      @displacement = 0.0_f32
      @phase = :idle
      @quiet = 0.0_f32
    end

    # Fingers left the glass: a toss past RELEASE still navigates;
    # anything below just ends the gesture — the indicator vanishes
    # with the lift-off, no snap-back animation.
    private def release : Symbol?
      if @displacement.abs >= RELEASE
        dir = @displacement > 0 ? :back : :forward
        @phase = :consumed
        @displacement = 0.0_f32
        return dir
      end
      @phase = :idle
      @displacement = 0.0_f32
      nil
    end
  end
end
