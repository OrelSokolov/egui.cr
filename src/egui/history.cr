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
    # wheel and coasts ~2.5× longer (half-life 0.34s ≈ the UIScrollView
    # normal decelerationRate), so one swipe pages much further.
    #
    # Both constants are MEASURED on the android scroll oracle (POCO
    # marble, oracle/android/scroll-oracle + scripts/compare_touch.py):
    # the native ScrollView fling tail decays exponentially with
    # half-life ≈ 0.338 s (the exp model predicts the measured 4059 px
    # coast to within 3%), and releases at v0 ≈ 8.6k px/s where the
    # frame-quantized History estimate sees ~6.2k — the 0.1 s window
    # regression smears the ease-out flick's peak. RELEASE_K
    # compensates that 28% (the mac precedent: MOMENTUM_K below, and
    # PRECISE_SCALE in sokol.cr — calibration constants fit on oracle
    # recordings, not magic numbers).
    TOUCH_MAX_VELOCITY = 6000.0
    TOUCH_HALF_LIFE    = 0.34
    TOUCH_RELEASE_K    = 1.38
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
                   @rubber_depth : Float64 = 100.0,
                   @x_raw : Float64? = nil, @grid_s : Float64? = nil)
    end

    # Пул скролл-обёрток (m2-gc): KineticScroller — транзитная обёртка
    # над Memory-состоянием (offset/velocity/History живут в Memory по
    # id; direct/glide мутируют объект на месте), объект выдаётся из
    # пула и возвращается в конце render. Жизненный цикл прозрачен:
    # создание → render → ensure-release.
    include ReusableObject

    # Конфигурация выданного из пула экземпляра — параметры повторяют
    # initialize.
    def reset(@offset : Float64, @velocity : Float64,
              @history : History, @overscroll : Bool = false,
              @rubber_depth : Float64 = 100.0,
              @x_raw : Float64? = nil, @grid_s : Float64? = nil) : Nil
    end

    # ReusableObject: к дефолтам (history не трогаем — чужой объект,
    # перепривязывается следующим reset).
    def clear! : Nil
      reset(0.0, 0.0, @history)
    end


    def offset : Float64
      @offset
    end

    # The grid path's raw anchor (see #direct_grid): the exact sum the
    # rendered position corrects toward; nil when a non-grid mutation
    # invalidated it (the ScrollArea persists it as NaN in Memory).
    def x_raw : Float64?
      @x_raw
    end

    # The grid path's filter position (see #direct_grid; persisted by
    # the ScrollArea in Memory).
    def grid_s : Float64?
      @grid_s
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
    # OS tail after lift-off), routed here by ScrollArea: the tail NEVER
    # lands as position. In the band (or resting at an edge it pushes
    # against) the bounce owns the offset and the tail is ABSORBED —
    # the old #direct path ate it for a second, deepening and holding
    # the stretch, then stranded it once the stream died. While the
    # offset is out of range the return spring steps every frame; the
    # first such frame after #direct (velocity zero) kicks the stream's
    # speed into the spring ONCE — a fling crossing the edge bounces
    # off it, the excursion capped like a glide fling's so it stays
    # within the band tolerance. A resting-at-edge offset (in range,
    # velocity zero) has nothing to add — the settle already happened;
    # the absorb just keeps late tail deltas from re-crossing the edge,
    # re-arming the entry kick and sawtoothing the content.
    #
    # MID-CONTENT the oracle says the same: NSScrollView does not apply
    # the tail's deltas as position either — it runs its own decaying
    # animation over them (measured on the reference recording, both
    # gestures: the applied dy rides ~0.5 of each delta at the tail's
    # start, decaying through ~0.2, the whole contribution ≈ v0·τ of an
    # exponential glide — #glide's HALF_LIFE shape). So the tail's
    # FIRST frame latches the glide velocity as MOMENTUM_K × the delta
    # stream's rate (a live grid anchor marks the just-ended gesture;
    # a resting scroller has zero velocity), every later delta is
    # absorbed, and #glide runs the decay to the landing point.
    # Fit on the reference recording, both gestures: native's applied
    # v0 ≈ 0.57 × the tail's delta rate (~1500 px/s at rates
    # ~2600/~2500). The decay: native's momentum tail is exponential
    # with τ ≈ 190-230 ms — HALF_LIFE 0.14 sits between (the wheel
    # glide's 0.12 is close enough that the post-stream #glide frames
    # don't jar).
    MOMENTUM_K = 0.57
    MOMENTUM_HALF_LIFE = 0.14

    def momentum_release(delta : Float64, dt : Float64, max_offset : Float64,
                         ctx : Context, ges_delta : Float64 = 0.0) : Nil
      anchored = !@x_raw.nil? # capture before the release invalidates it
      @x_raw = nil # the release owns the offset — the anchor is stale
      @grid_s = nil
      in_band = @offset < 0.0 || @offset > max_offset
      if in_band
        if @velocity.zero?
          v = delta / {dt, 1.0 / 60.0}.max
          v_cap = (6.2831853 / SPRING_RESPONSE) * @rubber_depth * 1.5
          @velocity = v.clamp(-v_cap, v_cap)
        end
        @history.clear
        spring_back(dt, max_offset, ctx) if dt > 0.0
      else
        # The FINGER part of a merged lift-off frame (last delta +
        # marker + first tail delta in one produce tick) still lands
        # as position — native applies it exactly. Pure tail frames
        # carry ges_delta = 0.
        unless ges_delta.zero?
          @offset = rubberize(unrubbered(@offset, max_offset) + ges_delta,
            max_offset)
        end
        # Latch the glide ONCE — at the tail's start (a live grid
        # anchor) or from rest; a scroller already resting AT an edge
        # never re-latches (the at-edge absorb: late tail deltas must
        # not re-plunge the content, spec-locked). The rate comes from
        # the MOMENTUM part alone — the merged frame sum would count
        # the finger delta too and double the fling.
        at_edge = @offset <= 0.0 || @offset >= max_offset
        if (anchored || @velocity.zero?) && !at_edge
          v = delta / {dt, 1.0 / 60.0}.max
          @velocity = v * MOMENTUM_K
        end
        @history.clear
        return if dt <= 0.0 || @velocity.zero?
        raw = @offset + @velocity * dt
        if @overscroll && (raw < 0.0 || raw > max_offset)
          # A fling tail crossing an edge enters the band carrying the
          # leftover velocity (capped like a glide fling's); the spring
          # takes over on the next frame. NOT #glide's desktop profile:
          # that stops dead at the edge, but the trackpad tail is touch
          # input — NSScrollView bounces it (spec-locked behavior).
          @offset = rubberize(raw, max_offset)
          v_cap = (6.2831853 / SPRING_RESPONSE) * @rubber_depth * 1.5
          @velocity = @velocity.clamp(-v_cap, v_cap)
          ctx.request_repaint
        else
          @offset = raw.clamp(0.0, max_offset)
          ctx.request_repaint
        end
        @velocity *= 0.5 ** (dt / MOMENTUM_HALF_LIFE)
        @velocity = 0.0 if @velocity.abs < STOP_VELOCITY
      end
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
      @x_raw = nil # a drag/scroll_to/thumb move invalidates the anchor
      @grid_s = nil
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
                    v = (@history.velocity || 0.0) *
                        (KineticScroller.touch_profile? ? TOUCH_RELEASE_K : 1.0)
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
      @x_raw = nil # no live grid stream — the next one re-anchors
      @grid_s = nil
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
      # Inequalities, not `==`: the clamp above lands the offset ON the
      # edge bitwise, but a dust-off-edge offset (content re-measured
      # under a resting scroller) must still kill the glide — strict
      # equality would leave the velocity alive with nowhere to go.
      # Safe to widen: `target == @offset` can only hold at the edges
      # (a clamp inside the range returns `raw` ≠ a resting offset) or
      # when `velocity * dt` underflows mid-content — where the clause
      # stays false and the STOP_VELOCITY decay ends the glide as
      # before.
      if target == @offset && (max_offset.zero? || @offset <= 0.0 ||
                               @offset >= max_offset)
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
      @x_raw = nil # the grid anchor is stale the moment direct moves
      @grid_s = nil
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
      @x_raw = nil
      @grid_s = nil
      @velocity = 0.0
      @history.clear
    end

    # EGUI_SCROLL_GRID (see ScrollArea): the Fix-Your-Timestep trackpad
    # path. The precise stream's raw sum is the truth but BURsty (macOS
    # delivers the lift-off cluster — last finger delta + zero-phase
    # marker + first momentum delta — within 0.2 ms; NSScrollView
    # spreads such a burst over ~3 ticks instead of jumping). So the
    # raw sum feeds a complementary filter — EMA velocity (GRID_TAU_V,
    # the native amplitude profile) integrated over the frame's grid
    # quanta, the position pulled toward the exact anchor (GRID_TAU_C)
    # — and the offset IS the filter output: no prediction term. The
    # native reference itself rides ~70 ms behind the raw event sum
    # (measured on the oracle), so lag compensation only overshoots;
    # this filter's ~80 ms matches, and the exact anchor keeps the end
    # converged (sim on the native recording: final 889.67 of 889.7,
    # zero backward steps, burst spread 12.5→23.5→23.6→23.6 px/tick).
    #
    # Two refinements make the event cadence irrelevant:
    #  - the EMA rate is delta/SPAN, where span is the time since the
    #    previous event — macOS coalesces a skipped tick's motion into
    #    the next delta, so delta/dt would double-kick the velocity at
    #    every hole end;
    #  - gap frames (no event) HOLD the velocity — a hole carries no
    #    information; decaying on it digs amplitude dips into the
    #    deceleration tail.
    # The coast may pass the raw anchor by at most half a tick of
    # motion: just enough to fill a one-tick event hole (33 ms holes
    # are normal in the native stream) instead of freezing on it, but
    # the end still converges to the exact sum (+0.8 px on the
    # recording) — more slack reads as the content coasting past the
    # gesture's end.
    #
    # The raw anchor (@x_raw, persisted by the ScrollArea in Memory)
    # carries the exact sum so the end converges; a sub-quantum frame
    # (dt = 0) anchors the sum but does not move (no time, no motion).
    # Past an edge the rubber band owns the feel — the method falls
    # back to #direct's edge semantics there (and on desktop hard-clamp
    # the raw anchor clamps too, or wheeling past the edge would eat
    # the return motion).
    GRID_TAU_V = 0.040 # s — velocity EMA (native's amplitude profile)
    GRID_TAU_C = 0.080 # s — filter position's pull toward the raw sum

    def direct_grid(delta : Float64, max_offset : Float64, dt : Float64,
                    span : Float64) : Nil
      raw = ((xr = @x_raw) ? xr : unrubbered(@offset, max_offset)) + delta
      if @overscroll && (raw < 0.0 || raw > max_offset)
        @x_raw = raw
        @grid_s = nil
        @offset = rubberize(raw, max_offset)
        @velocity = 0.0
        @history.clear
        return
      end
      raw = raw.clamp(0.0, max_offset) unless @overscroll
      @x_raw = raw
      # A sub-grid frame (dt = 0 — the produce woke inside one
      # quantum): anchor the sum now, move on the next quantum — no
      # time, no motion, no decay double-dip.
      return if dt <= 0.0
      unless delta.zero?
        span = dt if span <= 0.0
        @velocity += (delta / span - @velocity) * {span / GRID_TAU_V, 1.0}.min
      end
      s = ((s0 = @grid_s) ? s0 : unrubbered(@offset, max_offset)) +
          @velocity * dt
      cap = raw + @velocity * dt * 0.5
      s = @velocity >= 0.0 ? {s, cap}.min : {s, cap}.max
      s += (raw - s) * {dt / GRID_TAU_C, 1.0}.min
      @grid_s = s
      @offset = rubberize(s, max_offset)
      @history.clear
    end

    # The precise stream died (a gap past ScrollArea's GRID_STREAM_MS):
    # the OS momentum tail lives INSIDE the delta stream, so a dead
    # stream means stop — no glide fling on top. The band's return
    # spring still runs via #glide.
    def grid_stop : Nil
      @x_raw = nil
      @grid_s = nil
      @velocity = 0.0
      @history.clear
    end
  end
end

