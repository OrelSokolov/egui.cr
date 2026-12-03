# Port of egui_upstream/crates/emath/src/history.rs (Float64 specialized:
# that's the only series the port tracks — offset over time for kinetic
# scrolling velocity estimation).
#
# Tracks recent values of a time series: a minimum length (enough data
# for an estimate), a maximum length and a maximum age (the estimate is
# never outdated). Times are monotonically increasing seconds; the time
# difference between values can be zero, never negative.

module Egui
  class History
    getter max_len : Int32
    getter max_age : Float64
    getter total_count : UInt64

    @values : Deque(Tuple(Float64, Float64)) # (time, value), oldest front

    def initialize(length_range : Range(Int32, Int32), @max_age : Float64)
      @min_len = length_range.begin
      @max_len = length_range.end
      @total_count = 0_u64
      @values = Deque(Tuple(Float64, Float64)).new
    end

    def empty? : Bool
      @values.empty?
    end

    def size : Int32
      @values.size.to_i32
    end

    def latest : Float64?
      @values.last?.try(&.[1])
    end

    # Time contained from the first to the last sample.
    def duration : Float64
      if (first = @values.first?) && (last = @values.last?)
        last[0] - first[0]
      else
        0.0
      end
    end

    def clear : Nil
      @values.clear
    end

    # Values must be added with a non-decreasing time.
    def add(now : Float64, value : Float64) : Nil
      @total_count += 1
      @values << {now, value}
      flush(now)
    end

    # Drop samples that are too old / too many.
    def flush(now : Float64) : Nil
      while @values.size > @max_len
        @values.shift
      end
      oldest_allowed = now - @max_age
      while @min_len < @values.size &&
            (front = @values.first?) && front[0] < oldest_allowed
        @values.shift
      end
    end

    # Smooth velocity (per second) over the time span: last value minus
    # first value over the elapsed time between them.
    def velocity : Float64?
      if (first = @values.first?) && (last = @values.last?)
        dt = last[0] - first[0]
        (last[1] - first[1]) / dt if dt > 0.0
      end
    end
  end

  # Kinetic scrolling state machine (one per scrollable axis, driven by
  # a `History` of the offset): while direct input arrives (wheel,
  # scrollbar thumb) the offset moves immediately and the history
  # estimates the release velocity; once input stops, the offset keeps
  # gliding by that velocity with exponential decay (half-life
  # HALF_LIFE seconds), stopping dead at the content edges.
  #
  # Touch-first targets (Android/iOS builds) run a different profile
  # (`touch_profile?`, compile-time default): a hotter fling — native
  # flicks reach several thousand px/s and coast far longer than a
  # mouse wheel (TOUCH_* constants). With `overscroll:` the scroller
  # also runs the rubber band: a fully-scrolled page can be dragged
  # past its edge with damped resistance (asymptotically capped at the
  # rubber depth) and springs back to the edge; a fling arriving at
  # the edge carries its leftover momentum into the same spring.
  #
  # The band is a TOUCH affordance — only touch input engages it: a
  # finger drag (#input with `touch:`), a trackpad gesture/momentum
  # stream (#direct / #momentum_release), a touch-profile fling
  # (#glide). Mouse input — the notched wheel, a mouse drag — passes
  # `touch: false` and keeps the plain hard clamp even when overscroll
  # is on (NSScrollView: the wheel never bounces, the trackpad does).
  # Desktops keep the hard clamp outright (upstream egui).
  #
  # Stateless across frames: the owner persists `offset`/`velocity`
  # (IdTypeMap cells) and the History (Memory#scroll_history) and
  # rebuilds the scroller each frame.
  class KineticScroller
    MAX_VELOCITY = 1500.0 # px/s — fling clamp
    STOP_VELOCITY = 15.0  # px/s — below this the glide ends
    HALF_LIFE = 0.12      # s — velocity halves every HALF_LIFE seconds
    # Touch profile (Android/iOS): a finger flick is faster than any
    # wheel and coasts ~2.5× longer (half-life 0.30s ≈ the UIScrollView
    # normal decelerationRate), so one swipe pages much further.
    TOUCH_MAX_VELOCITY = 6000.0
    TOUCH_HALF_LIFE    = 0.30
    # Compile-time seed (same flag family as InputState::TOUCH_FIRST):
    # Android/iOS builds start in the touch profile.
    MOBILE_TARGET = {{ flag?(:android) || flag?(:ios) }}
    @@touch : Bool = MOBILE_TARGET

    # Force the touch profile on/off (tests, desktop A/B; the mobile
    # builds never need to touch this).
    def self.touch_profile=(v : Bool) : Nil
      @@touch = v
    end

    def self.touch_profile? : Bool
      @@touch
    end

    # The rubber band: how far past an edge the offset may visually
    # travel while dragging (ScrollArea sizes it to the viewport).
    getter? overscroll : Bool
    getter rubber_depth : Float64
    # The band's return spring: response 0.3s, ζ 0.75 — a quick pull
    # with a small overshoot (the iOS settle feel; tune by eye).
    SPRING_RESPONSE = 0.30
    SPRING_DAMPING  = 0.75
    SETTLE_PX = 0.5  # px — snap once this close to the edge
    SETTLE_V  = 25.0 # px/s — …and this slow

    getter velocity : Float64

    def initialize(@offset : Float64, @velocity : Float64,
                   @history : History, @overscroll : Bool = false,
                   @rubber_depth : Float64 = 100.0)
    end

    def offset : Float64
      @offset
    end

    private def fling_max : Float64
      KineticScroller.touch_profile? ? TOUCH_MAX_VELOCITY : MAX_VELOCITY
    end

    private def half_life : Float64
      KineticScroller.touch_profile? ? TOUCH_HALF_LIFE : HALF_LIFE
    end

    # Visual overscroll for a RAW drag distance `over` past an edge:
    # 1:1 right at the edge, asymptotically capped at the rubber depth
    # (the UIScrollView `_rubberBandOffset` shape).
    private def rubber(over : Float64) : Float64
      return over if over <= 0.0
      r = {@rubber_depth, 20.0}.max
      r * (1.0 - 1.0 / (over / r + 1.0))
    end

    # The raw drag distance that produced the visual overscroll `vis`
    # (rubber's inverse; the offset decompresses 1:1 coming back).
    private def unrubber(vis : Float64) : Float64
      return vis if vis <= 0.0
      r = {@rubber_depth, 20.0}.max
      vis = {vis, r * 0.999}.min
      r * (1.0 / (1.0 - vis / r) - 1.0)
    end

    # Map a RAW (finger-true) offset through the band: in range it
    # passes through, past an edge it is resisted. Without overscroll
    # this is the plain hard clamp.
    def rubberize(raw : Float64, max_offset : Float64) : Float64
      return raw.clamp(0.0, max_offset) unless @overscroll
      if raw < 0.0
        -rubber(-raw)
      elsif raw > max_offset
        max_offset + rubber(raw - max_offset)
      else
        raw
      end
    end

    # The raw offset the stored (possibly rubbered) value decodes to.
    private def unrubbered(x : Float64, max_offset : Float64) : Float64
      if x < 0.0
        -unrubber(-x)
      elsif x > max_offset
        max_offset + unrubber(x - max_offset)
      else
        x
      end
    end

    # True while the stored offset sits past an edge — the rubber band
    # is stretched (a live gesture holding it or the return spring
    # running). The release-phase routing in ScrollArea's render asks
    # this before applying a momentum delta (see #momentum_bounce).
    def in_band?(max_offset : Float64) : Bool
      @overscroll && (@offset < 0.0 || @offset > max_offset)
    end

    # MOMENTUM-phase input (the fingers are already off the glass — the
    # OS tail after lift-off), routed here by ScrollArea while the band
    # is stretched or rests at an edge the tail pushes against: the
    # bounce owns the offset and the tail is ABSORBED — never applied
    # as position. The old #direct path ate it for a second, deepening
    # and holding the stretch, then stranded it once the stream died.
    # While the offset is out of range the return spring steps every
    # frame; the first such frame after #direct (velocity zero) kicks
    # the stream's speed into the spring ONCE — a fling crossing the
    # edge bounces off it, the excursion capped like a glide fling's so
    # it stays within the band tolerance. A resting-at-edge offset (in
    # range, velocity zero) has nothing to add — the settle already
    # happened; the absorb just keeps late tail deltas from re-crossing
    # the edge, re-arming the entry kick and sawtoothing the content.
    def momentum_release(delta : Float64, dt : Float64, max_offset : Float64,
                         ctx : Context) : Nil
      in_band = @offset < 0.0 || @offset > max_offset
      if in_band && @velocity.zero?
        v = delta / {dt, 1.0 / 60.0}.max
        v_cap = (6.2831853 / SPRING_RESPONSE) * @rubber_depth * 1.5
        @velocity = v.clamp(-v_cap, v_cap)
      end
      @history.clear
      spring_back(dt, max_offset, ctx) if in_band && dt > 0.0
    end

    # Direct input this frame: a touch drag (finger / trackpad stream,
    # `touch: true` — the default) or a MOUSE one (notched wheel, mouse
    # drag — `touch: false`): apply now, latch a sample for the
    # release-velocity estimate. A lone sample (one isolated notch)
    # estimates nothing — no fling.
    #
    # Touch input runs the rubber band past the edges (see the class
    # comment); mouse input keeps the hard clamp — the wheel never
    # stretches the band. Mouse input while the band is stretched (a
    # finger let go mid-stretch, the wheel picked up) snaps the offset
    # back to the edge: the mouse takes the offset over.
    #
    # Reversal (input against the latched velocity) starts a FRESH
    # estimate: at a clamped edge the overscroll keeps adding flat
    # samples, so the window still spans the pre-edge run and the old
    # sign would survive for max_age seconds — glide frames between the
    # notches would then fight the new direction (the scroll appears
    # dead until the pre-edge gap "works off").
    def input(delta : Float64, time : Float64, max_offset : Float64,
              touch : Bool = true) : Nil
      @history.clear if !delta.zero? && !@velocity.zero? &&
                        delta.sign != @velocity.sign
      if touch && @overscroll
        if @offset < 0.0 || @offset > max_offset
          # Already in the band: accumulate on the RAW position (invert,
          # move, re-map) so returning toward the edge decompresses 1:1.
          @offset = rubberize(unrubbered(@offset, max_offset) + delta,
            max_offset)
        else
          @offset = rubberize(@offset + delta, max_offset)
        end
      else
        # Mouse: the plain hard clamp (a wheel notch never stretches
        # the band — see the class comment).
        @offset = (@offset + delta).clamp(0.0, max_offset)
      end
      @history.add(time, @offset)
      @velocity = if @history.size >= 2
                    v = @history.velocity || 0.0
                    v.clamp(-fling_max, fling_max)
                  else
                    0.0
                  end
      # An overscrolled drag never flings on release — the rubber ate
      # the gesture; the spring takes over instead.
      @velocity = 0.0 if touch && @overscroll &&
                         (@offset < 0.0 || @offset > max_offset)
    end

    # No input this frame: glide by the latched velocity, decaying it.
    # `request_repaint` keeps frames coming while the glide lives.
    # With overscroll, an offset past an edge (or a glide step crossing
    # one) hands the motion to the return spring, carrying the leftover
    # velocity — a fast fling bounces off the edge like a finger drag
    # does.
    def glide(dt : Float64, max_offset : Float64, ctx : Context) : Nil
      return if dt <= 0.0
      if @overscroll && (@offset < 0.0 || @offset > max_offset)
        spring_back(dt, max_offset, ctx)
        return
      end
      return if @velocity.zero?
      @history.clear
      raw = @offset + @velocity * dt
      # A fling crossing an edge bounces only in the TOUCH profile:
      # there #glide IS the fling carrier (a touchscreen has no OS
      # momentum — the release estimate is all the motion there is).
      # On the desktop profile a latched fling is a wheel/mouse coast
      # — the trackpad's momentum is the OS tail routed through
      # #momentum_release, never #glide — and a coast stops dead at
      # the edge (NSScrollView wheel behavior).
      if @overscroll && KineticScroller.touch_profile? &&
         (raw < 0.0 || raw > max_offset)
        # A fling reaching the edge: enter the band carrying the
        # leftover velocity; the next frame's spring absorbs it. The
        # carried momentum is capped so the spring's excursion stays
        # within ~2.5 bands however hard the fling — a bounce never
        # stretches further than a bounded pull (UIScrollView feel),
        # and never reaches #band_clamp's hard-clamp tolerance.
        @offset = rubberize(raw, max_offset)
        v_cap = (6.2831853 / SPRING_RESPONSE) * @rubber_depth * 1.5
        @velocity = @velocity.clamp(-v_cap, v_cap)
        @velocity *= 0.5 ** (dt / half_life)
        ctx.request_repaint
        return
      end
      target = raw.clamp(0.0, max_offset)
      # Hitting either edge kills the glide (content can't compress).
      if target == @offset && (max_offset.zero? || @offset == 0.0 ||
                               @offset == max_offset)
        @velocity = 0.0
        return
      end
      @offset = target
      @velocity *= 0.5 ** (dt / half_life)
      if @velocity.abs < STOP_VELOCITY
        @velocity = 0.0
      else
        ctx.request_repaint
      end
    end

    # The band's return: a damped-oscillator pull to the nearest edge
    # with the current velocity carried (velocity continuity — a fling
    # arriving at the edge hands its momentum to the spring, which
    # absorbs it, overshoots a little within the band and settles).
    # Exact closed form (see Spring#step): framerate independent,
    # stable after long frames. ONE-SIDED: the oscillation is cut at
    # the edge (a bounce never crosses INTO the content — the content
    # settles exactly at the edge, the UIScrollView behavior). A stored
    # offset further out than the band could have stretched is not a
    # gesture (content shrank) — snap.
    private def spring_back(dt : Float64, max_offset : Float64,
                            ctx : Context) : Nil
      target = @offset.clamp(0.0, max_offset)
      if (@offset - target).abs > @rubber_depth * 3.0
        @offset = target
        @velocity = 0.0
        return
      end
      side = (@offset - target).sign
      spring = Spring.new(@offset)
      spring.velocity = @velocity
      spring.step(dt, target, SPRING_RESPONSE, SPRING_DAMPING)
      @offset = spring.value
      @velocity = spring.velocity
      if (@offset - target).sign != side ||
         ((@offset - target).abs <= SETTLE_PX && @velocity.abs <= SETTLE_V)
        # Crossed the edge (or settled): rest exactly at it.
        @offset = target
        @velocity = 0.0
      else
        ctx.request_repaint
      end
    end

    # PRECISE wheel input (macOS trackpad / touchpad — Event
    # #scroll_precise?): apply directly, like the scrollbar thumb. The
    # deltas arrive every frame and carry the FULL motion — including
    # the OS's own momentum after the finger lifts — so the velocity
    # estimate would only extrapolate stale averages between them
    # (visible as 2:1 judder on a 120 Hz display: wheel events are 60 Hz
    # and the glide frames in-between run at the window-average speed).
    # The notch path (#input/#glide) stays for discrete wheels.
    #
    # While the fingers are ON the glass this also runs the band: a
    # drag past the edge stretches it (macOS NSScrollView does exactly
    # this) and holds it stretched as long as the finger rests there.
    # The momentum tail after lift-off does NOT come here — a stretched
    # band routes it through #momentum_bounce (the release fires the
    # spring) instead.
    def direct(delta : Float64, max_offset : Float64) : Nil
      if @overscroll && (@offset < 0.0 || @offset > max_offset)
        # Already in the band: accumulate on the RAW position (invert,
        # move, re-map) so returning toward the edge decompresses 1:1.
        @offset = rubberize(unrubbered(@offset, max_offset) + delta,
          max_offset)
      else
        @offset = rubberize(@offset + delta, max_offset)
      end
      @velocity = 0.0
      @history.clear
    end

    # The scrollbar thumb takes over: direct control, no inertia.
    def takeover : Nil
      @velocity = 0.0
      @history.clear
    end
  end
end

