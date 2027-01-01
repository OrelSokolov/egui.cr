# Port of egui_upstream/crates/egui/src/containers/scroll_area.rs
# (wheel scrolling, canvas drag scrolling, offset state, clipping,
# scrollbar painting + thumb dragging; kinetic scrolling for wheel
# release and touch fling).
#
# State (upstream ScrollState): scroll offset + content size, stored
# per-id in IdTypeMap. The viewport registers itself with Memory as a
# scroll sink — only the top-most sink under the pointer (scroll area,
# textarea, plot…) consumes `input.scroll`.
#
# Two scrollbar flavors, both RESERVING their strip up front — the
# content's available_width/height never includes the bar, so layout
# is stable whether or not the bars are currently scrollable (the
# same contract the TextArea and terminal widgets keep):
#   :overlay (default) — a thin 8px strip beside the content
#   :classic — a 16px strip, Win95/XP style: square arrow buttons on
#        both ends, a draggable thumb, and track clicks that page
#        toward the pointer
#
# Bar PLACEMENT is per axis and per side:
#   vbar: :right (default) | :left   — the vertical scrollbar's side
#   hbar: nil (default) | :bottom | :top — horizontal scrolling, off
#        unless a side is given (nil keeps the inner Ui viewport-wide,
#        which is what fill-width content like the Sidebar wants)
# Shift+wheel drives the horizontal axis when one exists (upstream
# convention); otherwise each axis takes its own wheel delta.

module Egui
  class ScrollArea
    include Widget
    # Пул кадровых скроллов (m2-gc, Context#pool_for): экземпляр живёт
    # ровно один #show — выдаётся, конфигурируется reset'ом (поле в
    # поле повторяет initialize), возвращается после рендера.
    include ReusableObject

    # The Widget-protocol content: `ScrollArea.new(...).content { … }`
    # + `ui.add(scroll_area)` — the block form of `#show` (which
    # stays as sugar with its legacy Rect return).
    @content : (Ui ->)? = nil
    @resp_id : Id? = nil
    EMPTY_CONTENT = ->(_ui : Ui) { }

    # Attach the scrolled content (the `#show` block as a builder);
    # then the ScrollArea goes through `ui.add` like any Widget.
    def content(&block : Ui ->) : self
      @content = block
      self
    end

    def ui(ui : Ui) : Response
      rect = render(ui, &(@content || EMPTY_CONTENT))
      Response.container(ui.ctx, @resp_id.not_nil!, rect)
    end

    # Overlay bar thickness (px), pinned over the content's edge.
    BAR_W = 8.0
    # Classic bar: width of the reserved strip and of each square
    # arrow button (px).
    CLASSIC_W = 16.0
    # Classic arrows: one line per click, and a hold repeats at
    # LINE_RATE lines per second.
    LINE = 20.0
    LINE_RATE = 10.0
    # Classic track click: the page is a fraction of the viewport
    # (Win95 pages a little less than a full page so context stays
    # visible at the jump).
    PAGE = 0.8
    # Virtualization: how far past the viewport edge a cached row is
    # still built (straddling rows must not pop in), and the extent
    # cache cap (a filtered list leaves stale keys behind; wholesale
    # clear at the cap).
    VIRTUAL_MARGIN  = 128.0
    VIRTUAL_ROWS_MAX = 8192
    # Precise trackpad deltas are native POINTS already: sokol's macOS
    # path hands scrollingDeltaY over AS-IS (the ÷10 "lines" convention
    # is emscripten/win32 — the old 4.3–7 values compensated a ×0.1
    # REPLAY injection that entered the pipeline below the touchpad).
    # PRECISE_SCALE is a plain SPEED multiplier on that stream: the
    # native 1:1 (NSScrollView) feel proved too slow, so every precise
    # delta — the finger gesture, the OS momentum tail, the release
    # ges_delta — scales by the same factor, keeping position and
    # velocity consistent (the momentum tail still never lands as
    # position — #momentum_release decays it, see
    # KineticScroller#momentum_release).
    # scroll_speed (px per notch) stays a mouse-wheel-only knob.
    PRECISE_SCALE = 4.0

    # Детект на стороне КОМАНД отрисовки (NO_MUTATIONS/scroll_sweep):
    # пока контент скроллится, полоса обязана присутствовать в
    # командном стриме КАЖДОГО кадра. render регистрирует strip-
    # прямоугольник полосы (vbar_rect), detect_in_commands на
    # end_frame ищет в стриме хоть одну команду в нём; ни одной —
    # FLAG немедленно (stdout + .<app>_scroll, 10px-диапазоны без
    # дублей). CPU-хук «overlay_vbar отрисовалась» не годится: команды
    # может выкинуть/занулить уже конвейер после неё.
    @@detect_strips : Hash(UInt64, Rect) = {} of UInt64 => Rect
    @@detect_meta : Hash(UInt64, Tuple(Id, Float64, Bool)) = {} of UInt64 => Tuple(Id, Float64, Bool)

    def self.detect_begin_frame : Nil
      @@detect_strips.clear
      @@detect_meta.clear
    end

    def self.detect_register(id : Id, strip : Rect, offset : Float64,
                             scrollable : Bool) : Nil
      @@detect_strips[id.value] = strip
      @@detect_meta[id.value] = {id, offset, scrollable}
    end

    def self.detect_in_commands(cmds : Array(PaintCmd)) : Nil
      return if @@detect_strips.empty?
      @@detect_meta.each do |value, (id, offset, scrollable)|
        next unless scrollable
        strip = @@detect_strips[value]?
        next unless strip
        present = false
        # Ищем ТРЕК: RectCmd, совпадающий с strip-прямоугольником
        # (overlay/classic track рисуются ровно по vbar_rect). Пересечение
        # не годится — фон панели пересекается с любым strip.
        cmds.each do |cmd|
          next unless cmd.is_a?(RectCmd)
          r = cmd.rect
          if (r.min.x - strip.min.x).abs < 0.5 &&
             (r.max.x - strip.max.x).abs < 0.5 &&
             (r.min.y - strip.min.y).abs < 0.5 &&
             (r.max.y - strip.max.y).abs < 0.5
            present = true
            break
          end
        end
        log_flag!(id, offset) unless present
      end
    end

    @@log_path : String? = nil
    @@log_flagged : Hash(UInt64, Set(Int64)) = Hash(UInt64, Set(Int64)).new

    def self.log_install! : Nil
      # Android: cwd is read-only (a NativeActivity process starts in
      # "/"), and the log is a desktop dev aid — opening it there
      # raises File::Error and takes the process down (SIGSEGV via the
      # unhandled raise in the pre-frame boot). Skip on any mobile
      # container platform; EGUI_SCROLL_LOG=0 does the same anywhere.
      {% if flag?(:android) || flag?(:ios) %}
        return
      {% end %}
      return if ENV["EGUI_SCROLL_LOG"]? == "0"
      # .scroll_-префикс: все логи покрываются одним правилом .gitignore
      # (".scroll_*") — имя бинарника варьируется (quick_sync, mock_app…).
      @@log_path = ".scroll_#{File.basename(PROGRAM_NAME)}"
      # Файл и строка в stdout — СРАЗУ при старте: живой лог виден
      # без всяких условий.
      File.open(@@log_path.not_nil!, "w") do |f|
        f.puts "# scroll log: включён #{Time.utc} — FLAG пишется в " \
               "кадре обнаружения (10px-диапазоны), отключение " \
               "EGUI_SCROLL_LOG=0"
        f.flush
      end
      STDOUT.puts "scroll log: .scroll_#{File.basename(PROGRAM_NAME)}"
    end

    def self.log_flag!(id : Id, offset : Float64) : Nil
      path = @@log_path || return
      range = (offset / 10.0).floor.to_i64
      flagged = @@log_flagged[id.value] ||= Set(Int64).new
      return if flagged.includes?(range)
      flagged << range
      line = "FLAG o=#{offset.round(1)} (диапазон " \
             "#{(range * 10).to_f}..#{(range * 10 + 10).to_f}) id=#{id}"
      STDOUT.puts line
      File.open(path, "a") do |f|
        f.puts line
        f.flush
      end
    end

    # Subpixel draw-offset switch (see the draw_offset comment in
    # #render): false = whole-pixel snap; true = fractional offset
    # (browser-style motion). EGUI_SUBPIXEL_SCROLL=0/1 at boot;
    # ScrollArea.subpixel= at runtime.
    #
    # DEFAULT ON for the touch-first targets (the overscroll flag's
    # family): a whole-pixel draw offset strobes at sub-pixel-per-frame
    # speeds — the fling tail's 0.5 px/frame advances 0,1,0,1 — visible
    # as trembling exactly when a decelerating scroll looks slowest,
    # while the kinetics themselves are a perfect exponential (measured
    # PERFECT_SCROLL 2026-12-17: produce-side ratio 0.983, the wobble is
    # pure rasterization). Fractional quads sample bilinearly — a
    # blended edge, not a pop; glyphs and strokes glide fractionally
    # while the area MOVES (subpixel_text! latch) and snap back to the
    # crisp pixel grid at rest. Desktops keep the snap by default
    # (text-first, notchless ppp).
    @@subpixel : Bool = if ENV["EGUI_SUBPIXEL_SCROLL"]? == "0"
      false
    else
      {{ flag?(:android) || flag?(:ios) }} ||
        ENV["EGUI_SUBPIXEL_SCROLL"]? == "1"
    end

    def self.subpixel=(v : Bool) : Nil
      @@subpixel = v
    end

    def self.subpixel? : Bool
      @@subpixel
    end

    # Spring overscroll (the rubber band): ON by default on the
    # touch-first targets (Android/iOS — the same flag family as
    # InputState::TOUCH_FIRST / KineticScroller::MOBILE_TARGET), where
    # dragging a fully-scrolled page past its edge must stretch and
    # spring back and a fast fling hitting the edge must bounce.
    # Desktops keep the hard clamp (upstream egui). EGUI_OVERSCROLL=1
    # forces it on for desktop A/B; ScrollArea.overscroll= at runtime.
    @@overscroll : Bool = {{ flag?(:android) || flag?(:ios) }} ||
                           ENV["EGUI_OVERSCROLL"]? == "1"

    def self.overscroll=(v : Bool) : Nil
      @@overscroll = v
    end

    def self.overscroll? : Bool
      @@overscroll
    end

    # EGUI_SCROLL_GRID (default on, =0 kills): the precise trackpad
    # stream rides the Fix-Your-Timestep grid path —
    # KineticScroller#direct_grid on the driver's fixed-dt clock.
    @@grid : Bool = ENV["EGUI_SCROLL_GRID"]? != "0"

    def self.grid_scroll=(v : Bool) : Nil
      @@grid = v
    end

    def self.grid_scroll? : Bool
      @@grid
    end

    # Fractional GLYPH placement, latched per frame by any ScrollArea
    # that draws subpixel AND actually moved this frame (the browser
    # contract: snapped, crisp text at rest; fractional quads sampled
    # bilinearly from the atlas while gliding — see paint_text in the
    # sokol driver). Reset in Context#begin_frame.
    @@subpixel_text : Bool = false
    @@dbg_n : Int32 = 0

    def self.subpixel_text! : Nil
      @@subpixel_text = true
    end

    def self.subpixel_text? : Bool
      @@subpixel_text
    end

    def self.subpixel_text_reset : Nil
      @@subpixel_text = false
    end

    # `id:` pins the offset/content cells to a STABLE Id instead of the
    # hosting Ui's child counter — for hosts that need to reach the
    # scroll state directly (SelectBox's follow-the-active-row).
    # `virtual: true` enables row virtualization (Ui#virtual_row): the
    # content block still enumerates every row, but rows cached as
    # offscreen are not built — the scroll replays their extent (see
    # VirtualRowState). Heights are invalidated wholesale when the
    # viewport width changes.
    # `composited: true` opts the area into the browser-style
    # compositor scroll (plans/COMPOSITED_SCROLL.md): the content is
    # rasterized with an overscan band and the render thread applies
    # the scroll offset at replay time — wheel scrolling keeps
    # presenting at vsync even when the Crystal main thread is starved
    # by CPU load. Silently ignored without a detached render thread.
    # The overscan band (how far past the window the content stays
    # rasterized, in viewports) bounds how long the compositor can
    # scroll before the main thread's catch-up frame arrives.
    # `texture: true` (GPU scroll, implies composited): the whole
    # content is rasterized ONCE into a persistent offscreen texture
    # and scrolling is one textured quad per tick on the render
    # thread — no op replay, no band, no length limit. Static content
    # only (a content change re-rasterizes; interactive widgets inside
    # still work through the normal A-frame path). Ignored without
    # detached render thread support; the render thread falls back to
    # the translate path when the content carries ops it cannot bake
    # (Mesh3D/shaders/video/blur) — see plans/completed/GPU_SCROLL.md.
    OVERSCAN_VIEWPORTS = 2.0

    def initialize(@max_height : Float64? = nil,
                   @scrollbar : Symbol = :overlay,
                   @vbar : Symbol = :right,
                   @hbar : Symbol? = nil,
                   @id : Id? = nil,
                   @virtual : Bool = false,
                   @composited : Bool = false,
                   # CSS `scroll-snap-type` (a fixed step, slidesPerView-auto
                   # style): on release/glide end the offset settles onto the
                   # nearest multiple, clamped to the scrollable range.
                   @snap_step : Float64? = nil,
                   # `scrollbar-width: none`: no reserved strips, no bars —
                   # the viewport takes the full extent (Swiper-style bands).
                   @show_bars : Bool = true,
                   @texture : Bool = false,
                   # Reserve the bar strip (gutter) so the viewport — and
                   # with it the content layout — stays stable across the
                   # overflow threshold. Overlay bars without the gutter
                   # pin over the content edge and the full extent always
                   # reaches it (the routed-page contract: content that
                   # fits renders byte-for-byte as without the scroller).
                   @bar_gutter : Bool = true,
                   # Explicit id for the CONTENT Ui — the transparent
                   # wrapper case (the routed page's scroller): widget
                   # ids inside chain from the PAGE id, not from the
                   # scroll wrapper, so `page/x#fragment` deep links and
                   # `focus_id:` addressing keep their pre-scroll shape
                   # (Ui#named_id). nil mints id.child(1), as before.
                   @inner_id : Id? = nil)
    end

    # Конфигурация выданного из пула экземпляра — параметры повторяют
    # initialize, per-render состояние (content/resp_id) сбрасывается.
    def reset(@max_height : Float64? = nil, @scrollbar : Symbol = :overlay,
              @vbar : Symbol = :right, @hbar : Symbol? = nil,
              @id : Id? = nil, @virtual : Bool = false,
              @composited : Bool = false, @snap_step : Float64? = nil,
              @show_bars : Bool = true, @texture : Bool = false,
              @bar_gutter : Bool = true, @inner_id : Id? = nil) : Nil
      @content = nil
      @resp_id = nil
    end

    # ReusableObject: к дефолтам initialize (все параметры имеют
    # дефолты — reset без аргументов и есть полная реинициализация).
    def clear! : Nil
      reset
    end

    def classic? : Bool
      @scrollbar == :classic
    end

    # ── host API (the `id:` contract) ──────────────────────────────
    # ScrollArea state lives in Memory keyed by the widget's STABLE
    # `id:` (the constructor parameter) — hosts may reach it WITHOUT
    # a frame of their own (arrow buttons, snap controllers, tests).
    # Slot layout (see #render): the offset is the id itself, the
    # measured content size is child(CONTENT_SALT), the horizontal
    # kinetic velocity is child(HKIN_SALT), the programmatic scroll
    # target set by .scroll_to is child(TARGET_SALT) (NaN = none).
    CONTENT_SALT = 0_u64
    VKIN_SALT    = 3_u64
    HKIN_SALT    = 6_u64
    TARGET_SALT  = 11_u64
    VIEWPORT_SALT = 12_u64
    # EGUI_SCROLL_GRID (Fix Your Timestep for the trackpad): the raw
    # grid-path anchor (NaN = none — see KineticScroller#direct_grid),
    # the filter's position (NaN = none), its last real delta (the
    # anti-reversal reference) and the grid stream's last event time
    # (a quiet frame within GRID_STREAM_MS of it still belongs to the
    # stream: coast on the smoothed velocity, no glide fling — the OS
    # momentum lives in the deltas themselves).
    SMOOTH_SALT    = 13_u64
    SMOOTH_T_SALT  = 14_u64
    SMOOTH_S2_SALT = 15_u64
    # GPU-scroll content generation: bumped whenever the measured
    # content size changes (the render thread re-rasterizes the
    # offscreen texture only then; offset changes do NOT bump it —
    # the texture covers the whole content regardless of the baked
    # offset). STABLE_SALT keeps the size the current gen was baked
    # for; PENDING_SALT/PENDING_N_SALT debounce: a drifted size must
    # HOLD two consecutive frames before bumping (bistable layout
    # dust — a label wrap flipping between two widths every frame —
    # must not re-rasterize the RT per tick; an interactive resize
    # re-bakes once, on settle, instead of per drag frame).
    GEN_SALT = 16_u64
    STABLE_SALT = 17_u64
    PENDING_N_SALT = 18_u64
    PENDING_SALT = 19_u64
    GRID_STREAM_MS = 80.0
    # Programmatic settle duration (Swiper speed default: 300ms).
    SCROLL_SETTLE = 0.3

    # The current scroll offset (zero until the first render).
    def self.offset(ctx : Context, id : Id) : Vec2
      ctx.memory.data.get_vec2(id, Vec2.zero)
    end

    # The measured content size (nil until the first rendered frame —
    # the sentinel is negative).
    def self.content_size(ctx : Context, id : Id) : Vec2?
      c = ctx.memory.data.get_vec2(id.child(CONTENT_SALT),
        Vec2.new(-1.0, -1.0))
      c.x >= 0.0 ? c : nil
    end

    # The last rendered viewport size (nil before the first frame).
    def self.viewport_size(ctx : Context, id : Id) : Vec2?
      ctx.memory.data.get_vec2(id.child(VIEWPORT_SALT),
        Vec2.new(-1.0, -1.0))
      .try { |v| v.x >= 0.0 ? v : nil }
    end

    # The horizontal scrollable extent: content − viewport (0 while
    # unmeasured, or when everything fits).
    def self.max_offset(ctx : Context, id : Id) : Float64
      return 0.0 unless (c = content_size(ctx, id)) &&
                       (v = viewport_size(ctx, id))
      {c.x - v.x, 0.0}.max
    end

    # The vertical kinetic velocity (glide/fling estimate, px/s).
    def self.h_velocity(ctx : Context, id : Id) : Float64
      ctx.memory.data.get_f64(id.child(HKIN_SALT), 0.0)
    end

    # The vertical rubber-band overshoot (px): 0 at rest, negative while
    # the content is pulled past the top edge, positive past the bottom
    # (a live gesture or the return spring in flight). Pull-to-refresh
    # reads this (plans/todo/mobile_widgets.md #15).
    def self.overscroll_y(ctx : Context, id : Id) : Float64
      y = offset(ctx, id).y
      if (c = content_size(ctx, id)) && (v = viewport_size(ctx, id))
        max = {c.y - v.y, 0.0}.max
        return y if y < 0.0 || y > max
      end
      0.0
    end

    # Jump to `x` with no animation; kills the horizontal glide.
    def self.set_offset(ctx : Context, id : Id, x : Float64) : Nil
      ctx.memory.data.set_vec2(id, Vec2.new(x, offset(ctx, id).y))
      ctx.memory.data.set_f64(id.child(HKIN_SALT), 0.0)
      ctx.memory.data.set_f64(id.child(TARGET_SALT), Float64::NAN)
      ctx.request_repaint
    end

    # The vertical scrollable extent: content − viewport (0 while
    # unmeasured, or when everything fits). The y twin of `max_offset`.
    def self.max_offset_y(ctx : Context, id : Id) : Float64
      return 0.0 unless (c = content_size(ctx, id)) &&
                        (v = viewport_size(ctx, id))
      {c.y - v.y, 0.0}.max
    end

    # Jump to `y` (vertical) with no animation; kills the vertical
    # glide. The y twin of `set_offset` — the follow-tail contract
    # (log/chat auto-scroll): the host drives the axis itself, frame
    # by frame.
    def self.set_offset_y(ctx : Context, id : Id, y : Float64) : Nil
      ctx.memory.data.set_vec2(id, Vec2.new(offset(ctx, id).x, y))
      ctx.memory.data.set_f64(id.child(VKIN_SALT), 0.0)
      ctx.request_repaint
    end

    # Programmatic smooth scroll (the arrows' scrollBy): eases from
    # the current offset over SCROLL_SETTLE seconds. Clamped to the
    # scrollable range as the animation runs (#render).
    def self.scroll_to(ctx : Context, id : Id, x : Float64) : Nil
      anim = id.child(TARGET_SALT)
      # Seed the animation FROM the current offset (the manager's
      # first call would otherwise snap: Anim is born at its target),
      # then retarget — the Pager's release trick.
      ctx.animate_value_with_time(anim, offset(ctx, id).x, 0.0)
      ctx.animate_value_with_time(anim, x, SCROLL_SETTLE)
      ctx.memory.data.set_f64(anim, x)
      ctx.request_repaint
    end

    # `show` stays yield-style (uncaptured): callers' blocks keep
    # plain-local semantics. The Widget protocol goes through #ui,
    # which replays the `.content` proc.
    def show(ui : Ui, &) : Rect
      render(ui) { |inner| yield inner }
    end

    def ui(ui : Ui) : Response
      rect = render(ui, &(@content || EMPTY_CONTENT))
      Response.container(ui.ctx, @resp_id.not_nil!, rect)
    end

    private def render(ui : Ui, &) : Rect
      style = ui.style
      memory = ui.ctx.memory
      input = ui.ctx.input
      id = @id || ui.next_widget_id
      @resp_id = id

      height = {@max_height || ui.available_height, ui.available_height}.min
      # The scrollbar strips are reserved up front — both flavors — so
      # the viewport (and thus the content size) is stable whether or
      # not the bars are currently scrollable, and the content never
      # sees an available_width/height that includes the bar. A
      # left/top bar shifts the viewport in; a right/bottom one is
      # carved out of its far edge. `show_bars: false` reserves
      # nothing at all (scrollbar-width: none) — the viewport takes
      # the full extent.
      vbar_w = (@show_bars && @bar_gutter) ? bar_w : 0.0
      hbar_h = (@hbar && @show_bars && @bar_gutter) ? bar_w : 0.0
      viewport = Rect.from_min_size(
        Pos2.new(ui.cursor.x + (vbar_left? ? bar_w : 0.0),
          ui.cursor.y + (hbar_top? ? bar_w : 0.0)),
        Vec2.new({ui.available_width - vbar_w, 0.0}.max,
          {height - hbar_h, 0.0}.max))
      # Soft-keyboard cut (the adjustNothing contract — the canvas does
      # not resize, WE carve the visible area): with the IME up, the
      # viewport's VISIBLE bottom ends at the screen bottom minus the
      # keyboard height, so the scrollable extent grows by the occluded
      # strip (native adjustResize parity — the last fields must be able
      # to clear the keyboard). Sheets lift themselves above the IME
      # (BottomSheet#show), so their viewports sit clear of the cut.
      kbd_cut = 0.0
      if ui.ctx.keyboard_shown?
        cut = ui.ctx.input.screen_rect.max.y - ui.ctx.keyboard_height
        kbd_cut = {viewport.max.y - cut, 0.0}.max
      end
      kbd_view_h = {viewport.height - kbd_cut, 0.0}.max

      offset = memory.data.get_vec2(id, Vec2.zero)
      # Pin the offset cell: frames this scroll doesn't render (a route
      # covering its page) would prune it — the back nav must land on
      # the SAME scroll position (see Memory#pin / Memory#pinned).
      memory.pin(id)
      # …and the content-size cell: a returning frame that lost it
      # reads the never-measured sentinel, max_offset_prev collapses
      # to 0 — and on overscroll targets (touch) #glide then reads the
      # deep offset as a stretched rubber band and #spring_back walks
      # it to the top edge (the scroll "resets" on back nav).
      memory.pin(id.child(CONTENT_SALT))
      # Host-API slot: the viewport size for max_offset readers.
      memory.data.set_vec2(id.child(VIEWPORT_SALT), viewport.size)
      memory.use_id(id.child(VIEWPORT_SALT)) # survives the end-frame prune
      # Sentinel content (negative) = first frame: the real content size
      # is written at the END of the first render, so "never measured"
      # must count as scrollable (the sink registers from frame one).
      prev_content = memory.data.get_vec2(id.child(0), Vec2.new(-1.0, -1.0))
      kin_id = id.child(3)
      h_kin_id = id.child(6)
      target_id = id.child(TARGET_SALT)
      memory.use_id(kin_id)
      memory.use_id(h_kin_id) if @hbar
      memory.use_id(target_id) if @hbar
      if ScrollArea.grid_scroll?
        memory.use_id(id.child(SMOOTH_SALT))
        memory.use_id(id.child(SMOOTH_T_SALT))
        memory.use_id(id.child(SMOOTH_S2_SALT))
      end
      # Any user-driven horizontal input this frame (wheel/precise/
      # canvas drag): cancels a running programmatic target below.
      user_h_input = false

      # Kinetic scrolling (both axes run their own scroller): the
      # offset's History estimates a release velocity while direct
      # input drives the offset (wheel below, thumb later); once input
      # stops the offset glides on by that velocity, decaying (see
      # KineticScroller). On touch-first targets the scrollers also run
      # the rubber band (ScrollArea.overscroll?) — the rubber depth is
      # half the axis's viewport, like UIScrollView's band.
      max_v_prev = {prev_content.y - kbd_view_h, 0.0}.max
      max_h_prev = {prev_content.x - viewport.width, 0.0}.max
      # Пул скролл-обёрток (m2-gc): KineticScroller выдаётся из пула,
      # конфигурируется reset'ом, возвращается в конце render (ensure —
      # до самого конца метода обёртки живы: offset/velocity пишутся в
      # Memory на хвосте). Мест .new ровно два — пересозданий мимо пула
      # нет, direct/glide мутируют на месте.
      kin_pool = ui.ctx.pool_for(KineticScroller) do
        KineticScroller.new(0.0, 0.0, History.new(2..128, 0.1))
      end
      v_kin = kin_pool.get
      v_kin.reset(offset.y,
        memory.data.get_f64(kin_id, 0.0), memory.scroll_history(id),
        overscroll: ScrollArea.overscroll?,
        rubber_depth: {viewport.height * 0.5, 50.0}.max,
        x_raw: begin
          xr = memory.data.get_f64(id.child(SMOOTH_SALT), Float64::NAN)
          xr.nan? ? nil : xr
        end,
        grid_s: begin
          gs = memory.data.get_f64(id.child(SMOOTH_S2_SALT), Float64::NAN)
          gs.nan? ? nil : gs
        end)
      h_kin = nil
      if @hbar
        h_kin = kin_pool.get
        h_kin.reset(offset.x,
          memory.data.get_f64(h_kin_id, 0.0), memory.scroll_history(h_kin_id),
          overscroll: ScrollArea.overscroll?,
          rubber_depth: {viewport.width * 0.5, 50.0}.max)
      end
      # Пул внутренних регионов (m2-gc): inner раньше рождался через
      # #child_ui (новый Ui каждый кадр). nil, пока не выдан; release —
      # в ensure ниже, как у kin.
      inner : Ui? = nil
      begin


      # Wheel scroll — only if this viewport owns the delta. The raw
      # delta is in wheel notches (±1.0 per click from the backend);
      # `style.scroll_speed` scales it to pixels. Shift+wheel goes to
      # the horizontal axis when one exists (upstream convention).
      #
      # Composited gesture (plans/COMPOSITED_SCROLL.md): while the
      # render thread owns this area's offset (wheel/fling consumed on
      # R, adopted at produce time), the kinetic scroller stands down
      # — the offset below is already R's applied value.
      #
      # Canvas drag-to-scroll (touch finger / mouse drag on empty
      # space): Memory's gesture (latched at press — see
      # Memory#canvas_drag_delta) feeds the pointer delta through the
      # kinetic scroller: the content follows the finger, flat samples
      # while holding still bleed the velocity off, and the release
      # carries the estimate into the glide (fling). Only a FINGER
      # (InputState#touch_pointer?, latched at press) engages the
      # rubber band past the edges — a mouse drag is mouse input and
      # keeps the hard clamp. Drag-SENSING
      # widgets under the press (sliders, text selection, paint
      # canvases) claim the gesture in Memory and never get here.
      active = memory.active_scroll_area? == id
      canvas_drag = memory.canvas_drag_active?(id)
      to_h = @hbar && input.modifiers.shift && !input.scroll.y.zero?
      # RECURSIVE wheel chaining (Memory#wheel_share): this frame's
      # vertical share — the full delta while the inner sinks under the
      # pointer have headroom, 0 when they ate it, the cut remainder at
      # their edges. Notch wheels and trackpad streams use different
      # point scales — the share is computed with THIS consumer's.
      wv = !input.scroll.y.zero? && !to_h
      share = wv ? memory.wheel_share(id,
        input.scroll_precise? ? PRECISE_SCALE.to_f64 : style.scroll_speed) :
        0.0
      if ui.ctx.composited_gesture?(id)
        v_kin.takeover
        h_kin.try(&.takeover)
      elsif canvas_drag
        v_kin.input(-memory.canvas_drag_delta(id).y, input.time, max_v_prev,
          touch: input.touch_pointer?)
      elsif wv && (active || !share.zero?) &&
            momentum_release?(v_kin, input, share * PRECISE_SCALE,
                             max_v_prev)
        if active
          # MOMENTUM-phase delta (the fingers are already off the glass
          # — the OS tail after lift-off): the release owns the offset,
          # the delta never lands as position. See #momentum_release?
          # for the routing and KineticScroller#momentum_release for
          # the semantics.
          v_kin.momentum_release(input.momentum_scroll.y * PRECISE_SCALE,
            input.dt, max_v_prev, ui.ctx,
            ges_delta: (input.scroll.y - input.momentum_scroll.y) *
                       PRECISE_SCALE)
        else
          # The tail CHAINED from an exhausted inner container: this
          # sink gets its cut of the stream (share of input.scroll —
          # in tail frames momentum rides inside the deltas).
          r = input.scroll.y.zero? ? 0.0 : share / input.scroll.y
          v_kin.momentum_release(share * PRECISE_SCALE, input.dt,
            max_v_prev, ui.ctx,
            ges_delta: (share - input.momentum_scroll.y * r) *
                       PRECISE_SCALE)
        end
      elsif wv && !share.zero? && input.scroll_precise?
        # Trackpad FINGER stream (the momentum tail routed above):
        # native points ×PRECISE_SCALE (the trackpad speed knob —
        # see the constant). scroll_speed is the per-NOTCH mouse-wheel
        # knob and must not touch this path. While the fingers are
        # on the glass this also STRETCHES the rubber band past an
        # edge — the hold the release below respects.
        if ScrollArea.grid_scroll?
          # The EMA rate needs the time the delta COVERS: macOS
          # coalesces a skipped tick's motion into the next delta, so
          # delta/dt would double-kick the velocity at every hole end.
          t_prev = memory.data.get_f64(id.child(SMOOTH_T_SALT),
            Float64::NAN)
          span = t_prev.nan? ? input.dt :
                 (input.time - t_prev).clamp(input.dt, 0.25)
          v_kin.direct_grid(share * PRECISE_SCALE, max_v_prev,
            input.dt, span)
          memory.data.set_f64(id.child(SMOOTH_T_SALT), input.time)
        else
          v_kin.direct(share * PRECISE_SCALE, max_v_prev)
        end
      elsif wv && !share.zero?
        # The notched MOUSE wheel: mouse input never engages the
        # rubber band (see KineticScroller#input `touch:` — the
        # NSScrollView contract: the wheel stops dead at the edge,
        # the trackpad bounces).
        v_kin.input(share * style.scroll_speed,
          input.time, max_v_prev, touch: false)
      elsif input.scroll_gesture? && !input.scroll_end? && active
        # Fingers resting on the glass (gesture phase, zero deltas): a
        # resting finger holds a stretched band in place — the return
        # spring must not fight it (see InputState#scroll_gesture?).
        # The terminal ENDED bit means the fingers just LIFTED: fall
        # through to #glide instead so the return spring starts THIS
        # frame (a slow release carries no momentum tail to feed it
        # later — without this the stretch would strand). Frames keep
        # coming while the gesture lives (the backend repaints on its
        # events).
      else
        # nil is TRUTHY in Crystal — anchor checks must go through
        # .nil?, never the raw Optional (a momentum-release glide
        # nils the anchor; a raw check would kill it on the first gap
        # frame through grid_stop).
        if ScrollArea.grid_scroll? && !v_kin.x_raw.nil? &&
           (input.time - memory.data.get_f64(id.child(SMOOTH_T_SALT),
             -1e9)) < GRID_STREAM_MS / 1000.0
          # A gap frame INSIDE a live grid stream (anchor alive): coast
          # on the EMA velocity (see KineticScroller#direct_grid) —
          # never #glide here, it would fling on top of the OS momentum
          # the deltas themselves carry.
          v_kin.direct_grid(0.0, max_v_prev, input.dt, 0.0)
        else
          # The grid stream expired: stop ONCE (a live anchor marks an
          # active stream) — a dead precise stream means stop, the OS
          # momentum tail rides inside the deltas. A wheel-latched
          # fling has no anchor and glides on untouched; so does a
          # momentum-release glide (anchor nil'ed, velocity px/s).
          v_kin.grid_stop if ScrollArea.grid_scroll? && !v_kin.x_raw.nil?
          hk_offset = h_kin.try(&.offset) || 0.0
          # Composited fling handoff (touch): the release tail runs
          # R-side — sh_scroll_fling_tick advances it per presented tick
          # (waking A for catch-up frames) and the replay translates the
          # last packet, a uniform whole-pixel shift at the full vsync
          # rate instead of a full A re-render per tick. Only a real
          # glide hands off (velocity above stop); a rubber-band
          # spring-back stays local — its excursion rides A's band
          # geometry, the C-side clamp would truncate it. Takeover is
          # kept alive by the composited-gesture set (adopt back); when
          # the fling decays below the C stop threshold the applied
          # entry goes stale and A's recorded offset leads again —
          # handback is automatic.
          #
          # The gate is the AREA's composited flag, not just the
          # driver's: the handoff rides the packet's scroll bracket
          # (ScrollBracketCmd → pkt_scroll_begin), which only exists
          # for areas opened with composited: true (the emission below,
          # `composited = @composited && ...`). A plain area handing off
          # would register an applied entry whose id R can't find in
          # the packet — sh_scroll_fling_tick zeroes the velocity on
          # the FIRST tick and the fling silently dies (observed on
          # Android: offset froze at the release frame exactly). A
          # non-composited area flings LOCALLY instead — A-side #glide,
          # no packet, no TTL.
          # The handoff itself goes through the driver contract
          # (Driver::Base#scroll_fling), never LibEguiCr directly: the
          # headless core (`require "egui"`) compiles driver-free.
          if @composited && Egui::Driver::Base.composited_scroll? &&
             v_kin.velocity.abs >= KineticScroller::STOP_VELOCITY &&
             v_kin.offset >= 0.0 && v_kin.offset <= max_v_prev
            Egui::Driver::Base.scroll_fling(id.value, hk_offset,
              v_kin.offset, 0.0, v_kin.velocity)
            v_kin.takeover
          else
            v_kin.glide(input.dt, max_v_prev, ui.ctx)
          end
        end
      end
      if (hk = h_kin)
        # Sokol's scroll_x sign: a positive notch is view-LEFT (X11
        # button 6, macOS scrollingDeltaX with natural scrolling,
        # negated Win32 WM_MOUSEHWHEEL) — the same direction family as
        # shift+wheel-up. Invert into the offset's view-right direction;
        # the shift+wheel fallback below keeps its own sign (scroll.y is
        # already negated by the backend).
        dx = -input.scroll.x
        dx = input.scroll.y if input.scroll.x.zero? && to_h
        if canvas_drag && @hbar
          hk.input(-memory.canvas_drag_delta(id).x, input.time, max_h_prev,
            touch: input.touch_pointer?)
          user_h_input = true
        elsif active && !dx.zero?
          if momentum_release?(hk, input, dx * PRECISE_SCALE, max_h_prev)
            # Same release routing as the vertical axis (see there).
            # The tail's momentum part mirrors dx's construction (the
            # momentum stream is x-only; shift+wheel rides scroll.y).
            mom_dx = -input.momentum_scroll.x
            mom_dx = 0.0 if input.scroll.x.zero? && to_h
            hk.momentum_release(mom_dx * PRECISE_SCALE, input.dt,
              max_h_prev, ui.ctx, ges_delta: (dx - mom_dx) * PRECISE_SCALE)
          elsif input.scroll_precise?
            hk.direct(dx * PRECISE_SCALE, max_h_prev)
          else
            # The notched mouse wheel — same touch: false as the
            # vertical axis (see there).
            hk.input(dx * style.scroll_speed, input.time, max_h_prev,
              touch: false)
          end
          user_h_input = true
        elsif input.scroll_gesture? && !input.scroll_end? && active
          # Same band hold as the vertical axis (see there).
        else
          hk.glide(input.dt, max_h_prev, ui.ctx)
        end
      end
      # A released band must never strand: a frame that leaves the
      # offset out of range while the fingers are already OFF the glass
      # — a momentum frame (the bounce above ran the spring itself) or
      # the terminal ENDED bit sharing the frame with the last gesture
      # delta (which #direct just applied) — buys the next frame, so
      # #glide's return spring keeps running until the band settles
      # (it requests its own repaints once started). A live gesture
      # never does: while the finger holds the stretch, the band is the
      # finger's — only its events drive frames (see the hold branch).
      if active && v_kin.in_band?(max_v_prev) &&
         (!input.scroll_gesture? || input.scroll_end?)
        ui.ctx.request_repaint
      end
      if active && (hk = h_kin) && hk.in_band?(max_h_prev) &&
         (!input.scroll_gesture? || input.scroll_end?)
        ui.ctx.request_repaint
      end
      # Focus-driven scrolling — a direct, inertia-free adjustment (a
      # focus jump is discrete, not a fling). Two triggers:
      #   * TV navigation (D-pad arrows move focus): the focused
      #     widget's rect (previous frame) must sit inside the viewport;
      #   * the soft keyboard (adjustNothing contract: the canvas does
      #     not resize — WE carve the visible area): a focused text
      #     input must sit inside the viewport CUT BY the keyboard's
      #     height at the screen bottom, the mobile counterpart of
      #     native scroll-into-view. Sheets lift themselves above the
      #     keyboard (BottomSheet#show), so their inner viewports are
      #     already clear of the cut.
      # Only when this scroll owns the focus: the rect must lie in this
      # area's content extent; with nested scrolls the innermost
      # viewport scrolls this frame, the outer converges on the next.
      # Stands down while the user drives the offset.
      kbd_scroll = ui.ctx.keyboard_shown? && memory.focus_is_text_input?
      fr = memory.focused_rect?
      if fr && (memory.tv_navigation || kbd_scroll) && !active &&
         !canvas_drag && !ui.ctx.composited_gesture?(id) &&
         prev_content.y >= 0.0
        content = Rect.from_min_size(viewport.min - offset, prev_content)
        if content.contains?(fr.center)
          # The visible band: the viewport, cut by the keyboard when
          # its bottom is occluded (kbd_cut — 0 for lifted sheets).
          vis_bottom = viewport.max.y - kbd_cut
          dy = 0.0
          dy = fr.max.y - vis_bottom if fr.max.y > vis_bottom
          dy = fr.min.y - viewport.min.y if dy.zero? && fr.min.y < viewport.min.y
          v_kin.direct(dy, max_v_prev) unless dy.zero?
          if (hk = h_kin)
            dx = 0.0
            dx = fr.max.x - viewport.max.x if fr.max.x > viewport.max.x
            dx = fr.min.x - viewport.min.x if dx.zero? && fr.min.x < viewport.min.x
            hk.direct(dx, max_h_prev) unless dx.zero?
          end
        end
      end
      # ── programmatic target + snap (the horizontal axis) ──────────
      # A target set by ScrollArea.scroll_to (or by the snap below)
      # owns the offset until the ease settles; any user input this
      # frame (wheel/precise/canvas drag) cancels it — the thumb path
      # writes the offset itself later in the bar section and clears
      # the cell there.
      h_offset = h_kin.try(&.offset) || 0.0
      if @hbar
        tgt = memory.data.get_f64(target_id, Float64::NAN)
        if !tgt.nan? && !user_h_input && !canvas_drag
          val = ui.ctx.animate_value_with_time(target_id, tgt,
            SCROLL_SETTLE).clamp(0.0, max_h_prev)
          h_offset = val
          # The ease is done (also when clamped short of an oversized
          # target): hand the offset back to the kinetics.
          unless ui.ctx.memory.animations.running?(target_id, input.time)
            memory.data.set_f64(target_id, Float64::NAN)
          end
        elsif !tgt.nan?
          memory.data.set_f64(target_id, Float64::NAN) # user took over
        end

        # scroll-snap (a fixed step): once the glide has bled off and
        # no finger holds the strip, settle onto the nearest snap
        # position (clamped to the range — the Swiper snapGrid tail).
        # Runs INSIDE the frame that ends the glide, so no extra wake
        # is needed (the animation requests its own repaints).
        if (step = @snap_step) && step > 0.0 && tgt.nan? &&
           !user_h_input && !canvas_drag &&
           !ui.ctx.input.pointer_down? &&
           (hk = h_kin) && hk.velocity.abs < 1.0
          near = snap_nearest(h_offset, step, max_h_prev)
          if (near - h_offset).abs > 0.5
            ui.ctx.animate_value_with_time(target_id, h_offset, 0.0)
            memory.data.set_f64(target_id, near)
          end
        end
      end
      offset = Vec2.new(h_offset, v_kin.offset)

      # Draw offset on the physical pixel grid: the backend snaps glyph
      # quads to whole framebuffer pixels (sokol `paint_text` rounds
      # baseline + pen), so a fractionally gliding offset moves the row
      # chrome subpixel-smoothly while its text steps whole pixels —
      # text wobbles against its background while scrolling. Shift the
      # content by the offset ROUNDED onto the pixel grid (1/ppp
      # points); the stored offset keeps its fractional value so the
      # kinetics stay smooth.
      #
      # SUBPIXEL (the browser way, scroll_anim.cr's A/B lever): skip the
      # rounding — rects/strokes/separators move fractionally with the
      # stored offset (bilinear edge coverage instead of whole-pixel
      # strobing; see COMPOSITED_SCROLL.md's aliasing notes), while text
      # still snaps in the backend. EGUI_SUBPIXEL_SCROLL=1 flips it at
      # boot.
      ppp = ui.ctx.pixels_per_point
      draw_offset = ScrollArea.subpixel? ? offset :
        Vec2.new((offset.x * ppp).round / ppp,
          (offset.y * ppp).round / ppp)

      # Motion detection for the fractional-glyph latch: child(10)
      # keeps the previous frame's offset — any delta (the demo's
      # direct cell writes included, kinetic velocity is 0 there)
      # marks this frame as moving and latches subpixel_text!.
      if ScrollArea.subpixel?
        prev_off = memory.data.get_vec2(id.child(10),
          Vec2.new(Float64::INFINITY, 0.0))
        if (offset.x - prev_off.x).abs + (offset.y - prev_off.y).abs > 1e-9
          ScrollArea.subpixel_text!
          if ENV["EGUI_TEXT_DBG"]? && ((@@dbg_n += 1) % 60).zero?
            STDERR.puts "[textdbg] latch: off=#{offset.y.round(2)} " \
                        "delta=#{(offset.y - prev_off.y).round(3)}"
          end
        end
        memory.data.set_vec2(id.child(10), offset)
        memory.use_id(id.child(10))
      end

      # Scroll chaining (browser rule): a viewport whose content fits
      # (neither axis can scroll) does not claim the wheel — the sink
      # UNDER it gets the delta instead. Each axis is declared separately
      # (an hbar-only strip leaves the vertical wheel to the parent).
      # First frame (sentinel prev_content) counts as scrollable on both
      # axes. The offset/content cells stay marked used either way, so
      # the scroll position survives a temporarily-shrinking content.
      #
      # RECURSIVE chaining: true scroll containers register their
      # vertical headroom to the edges (next frame's arbitration state —
      # this frame's post-consumption offset) and chain outward; Memory
      # cuts the wheel delta along the containment chain (see
      # Memory#wheel_share). First frame = unmeasured = unbounded room.
      first_frame = prev_content.y < 0.0
      can_v = first_frame || max_v_prev > 0.0
      can_h = !@hbar.nil? && (first_frame || max_h_prev > 0.0)
      if can_v || can_h
        # Rooms to the edges for the recursive wheel split. Unlimited on
        # the first frame (content unmeasured) and under OVERSCROLL: the
        # rubber band owns its edge — the wheel past it stretches the
        # band instead of chaining to the parent (touch-target contract).
        unbounded = first_frame || v_kin.overscroll?
        memory.register_scroll_area(id, viewport, ui.layer,
          can_v: can_v, can_h: can_h, chain: true,
          room_up: unbounded ? Float64::INFINITY :
            {v_kin.offset, 0.0}.max,
          room_down: unbounded ? Float64::INFINITY :
            {max_v_prev - v_kin.offset, 0.0}.max)
      else
        memory.use_id(id)
        memory.use_id(id.child(0))
      end

      # Lay the content out inside the viewport shifted by the offset;
      # clip painting to the viewport (intersected with the ambient
      # clip). With horizontal scrolling the inner Ui is unbounded in
      # width; otherwise it stays viewport-wide so fill-width content
      # (the Sidebar tabs) keeps its extent.
      outer_clip = ui.painter.clip
      clip_min = Pos2.new({outer_clip.min.x, viewport.min.x}.max,
        {outer_clip.min.y, viewport.min.y}.max)
      clip_max = Pos2.new({outer_clip.max.x, viewport.max.x}.min,
        {outer_clip.max.y, viewport.max.y}.min)
      window = Rect.new(clip_min, clip_max)
      # The scrollport is a HARD clip — the one clip that still cuts a
      # box-shadow (Painter#shadow_clip; a browser scrollport does the
      # same — examples/box_shadow.html case D) — but at the SCROLLER's
      # edge, not the content viewport's. A bounded scroll (max_height,
      # the widget-in-a-page kind) cuts at its viewport like a browser
      # `overflow-y: auto` div. The panel's auto-scroll is the page
      # scroller: its padding box is the canvas, so shadows bleed
      # across the panel margin to the screen edge (the browser body —
      # `body { padding }` — does exactly this; nothing clips a shadow
      # until the canvas). A rounded painted host still adds its own
      # overflow bracket via #clip_apply either way.
      outer_shadow = ui.painter.shadow_clip
      host = @max_height ? viewport : ui.ctx.input.screen_rect
      shadow_min = Pos2.new({outer_shadow.min.x, host.min.x}.max,
        {outer_shadow.min.y, host.min.y}.max)
      shadow_max = Pos2.new({outer_shadow.max.x, host.max.x}.min,
        {outer_shadow.max.y, host.max.y}.min)
      shadow_window = Rect.new(shadow_min, shadow_max)

      # Composited scroll (plans/COMPOSITED_SCROLL.md): open the scroll
      # bracket and widen the ambient clip to the overscan BAND. The
      # clip is the one thing every culling consumer reads (galley
      # rows, paint-cache capture/replay, exml subtrees), so band
      # content stays rasterized below the fold; the render thread
      # re-clips the bracket's ops to `window` at present time and
      # translates them by the live scroll offset — the classic path's
      # semantics with delta = 0, so output is pixel-identical until
      # the render thread actually scrolls.
      #
      # GPU scroll (`texture: true`, plans/completed/GPU_SCROLL.md):
      # the band is the WHOLE content (no overscan math, no length
      # limit) — everything is recorded so the render thread can bake
      # it into one offscreen texture and present it as a single quad.
      # Row virtualization is disabled for the same reason: it cuts
      # content below the fold, which the texture path must keep.
      texture = @texture && Egui::Driver::Base.composited_scroll?
      if texture # the gen/debounce slots survive the end-frame prune
        memory.use_id(id.child(GEN_SALT))
        memory.use_id(id.child(STABLE_SALT))
        memory.use_id(id.child(PENDING_N_SALT))
        memory.use_id(id.child(PENDING_SALT))
      end
      composited = (@composited || texture) &&
                   Egui::Driver::Base.composited_scroll?
      prev_content = memory.data.get_vec2(id.child(CONTENT_SALT),
        Vec2.new(-1.0, -1.0))
      band = texture ?
        Vec2.new({prev_content.x, viewport.width}.max + viewport.width,
          {prev_content.y, viewport.height}.max + viewport.height) :
        Vec2.new(
          @hbar ? viewport.width * OVERSCAN_VIEWPORTS : 0.0,
          viewport.height * OVERSCAN_VIEWPORTS)
      if composited
        # GPU-scroll descriptor payload: the PREVIOUS frame's content
        # size and its generation (content changes bump it — see the
        # post-yield check below). The first frame carries none (the
        # render thread skips the texture until a real size exists);
        # a size change re-rasterizes on the next frame's packet.
        tex_cw, tex_ch, tex_gen = 0.0, 0.0, 0_u32
        if texture && prev_content.x > 0.0 && prev_content.y > 0.0
          tex_cw = prev_content.x
          tex_ch = prev_content.y
          tex_gen = memory.data.get_int(id.child(GEN_SALT), 0).to_u32
        end
        ui.painter.scroll_begin(id.value, window, draw_offset,
          Vec2.new(max_h_prev, max_v_prev), band,
          style.scroll_speed, can_v, can_h,
          content_size: Vec2.new(tex_cw, tex_ch),
          generation: tex_gen,
          texture: texture)
        band_rect = Rect.new(
          Pos2.new(window.min.x - band.x, window.min.y - band.y),
          Pos2.new(window.max.x + band.x, window.max.y + band.y))
        ui.painter.clip = band_rect
        ui.painter.shadow_clip = shadow_window
      else
        ui.painter.clip = window
        ui.painter.shadow_clip = shadow_window
      end

      # The inner Ui is viewport-sized but vertically unbounded
      # (`v_overflow`, CSS overflow-y): fill-height widgets size to the
      # viewport via `available_height`, while longer content keeps
      # allocating below it — clipped by `clip`, scrolled by this
      # ScrollArea — instead of collapsing into zero-height rows.
      inner = ui.pooled_child_ui(
        Rect.from_min_size(viewport.min - draw_offset,
          Vec2.new(@hbar ? 1e6 : viewport.width, viewport.height)),
        @inner_id || id.child(1))
      inner.v_overflow = true
      inner.layer = ui.layer
      # CSS `position: sticky` context (Ui#scroll_port / #sticky_shift):
      # the visible port plus the offset this frame's layout is
      # translated by — the descendants resolve their sticky shift
      # against it.
      inner.scroll_port = ScrollPort.new(viewport, draw_offset)
      inner.clip = composited ? band_rect.not_nil! : window
      # Row virtualization is off in texture mode (it cuts content
      # below the fold — the offscreen texture must record everything).
      if @virtual && !texture
        # Row virtualization state (Ui#virtual_row): the extent cache
        # lives in Memory (survives frames), keyed by this scroll's
        # id; the visible band is padded by VIRTUAL_MARGIN so a row
        # straddling the edge is built (no pop-in at the fold). A
        # composited area uses the overscan band instead — the
        # compositor keeps presenting band content while it scrolls.
        # A viewport width change invalidates every height — the next
        # frame re-measures all rows once.
        heights = memory.virtual_rows[id] ||= {} of UInt64 => Tuple(Float64, UInt64)
        if memory.virtual_row_widths[id]? != viewport.width
          heights.clear
          memory.virtual_row_widths[id] = viewport.width
        end
        heights.clear if heights.size > VIRTUAL_ROWS_MAX
        inner.virtual_rows = VirtualRowState.new(heights,
          composited ? band_rect.not_nil!.min.y : viewport.min.y - VIRTUAL_MARGIN,
          composited ? band_rect.not_nil!.max.y : viewport.max.y + VIRTUAL_MARGIN)
      end
      yield inner

      content_size = inner.min_rect.size
      max_v = {content_size.y - kbd_view_h, 0.0}.max
      max_h = {content_size.x - viewport.width, 0.0}.max
      # GPU-scroll generation (see the salt block): a drifted size must
      # hold two consecutive frames before bumping the gen.
      if texture
        stable = memory.data.get_vec2(id.child(STABLE_SALT),
          Vec2.new(-1.0, -1.0))
        pending = memory.data.get_vec2(id.child(PENDING_SALT), Vec2.zero)
        count = memory.data.get_int(id.child(PENDING_N_SALT), 0)
        drifted = (content_size.x - stable.x).abs > 0.5 ||
                  (content_size.y - stable.y).abs > 0.5
        if !drifted
          count = 0
          pending = Vec2.zero
        elsif (content_size.x - pending.x).abs <= 0.5 &&
              (content_size.y - pending.y).abs <= 0.5
          count &+= 1
        else
          pending = content_size
          count = 1
        end
        if count >= 2
          memory.data.set_int(id.child(GEN_SALT),
            memory.data.get_int(id.child(GEN_SALT), 0) &+ 1)
          memory.data.set_vec2(id.child(STABLE_SALT), pending)
          count = 0
          pending = Vec2.zero
        end
        memory.data.set_vec2(id.child(PENDING_SALT), pending)
        memory.data.set_int(id.child(PENDING_N_SALT), count)
      end
      # The stored offset keeps a rubber-band overshoot (mobile) so the
      # return spring can run on the next frames; anything further out
      # than the band could have stretched is content shrinkage — hard
      # clamp (see #band_clamp). The BARS work on the clamped value: a
      # thumb never leaves its track while the content bounces.
      offset = Vec2.new(band_clamp(h_kin, offset.x, max_h),
        band_clamp(v_kin, offset.y, max_v))
      bar_offset = Vec2.new(offset.x.clamp(0.0, max_h),
        offset.y.clamp(0.0, max_v))
      memory.data.set_vec2(id, offset)
      memory.data.set_vec2(id.child(0), content_size)
      # Регистрация strip-прямоугольника полосы для командного детекта
      # (detect_in_commands на end_frame): скроллится + полосы
      # включены — в стриме обязана быть команда в этом прямоугольнике.
      ScrollArea.detect_register(id, vbar_rect(viewport), offset.y,
        max_v > 0.0 && @show_bars)

      ui.painter.clip = outer_clip
      ui.painter.shadow_clip = outer_shadow
      ui.painter.scroll_end if composited

      # Scrollbars when the content overflows. Both flavors report
      # whether the user directly drove the offset this frame (thumb
      # drag / arrows / paging) — direct control kills inertia. The
      # reserved strips are always part of the covering min_rect, so
      # the widget's bounds stay stable whether the bars show or not.
      # `show_bars: false` skips them entirely (scrollbar-width: none).
      covering = @show_bars ? viewport.union(vbar_rect(viewport)) : viewport
      covering = covering.union(hbar_rect(viewport)) if @hbar && @show_bars
      v_direct = false
      # Same knife-edge guard as TextArea's bar: content_size carries
      # ~1e-13 of layout float dust — a bare `>` blinks the bar on an
      # exactly-fitting page.
      if @show_bars && content_size.y > viewport.height + 0.5 &&
         viewport.height > 0.0
        if classic?
          _bar, v_direct = classic_vbar(ui, id, viewport, content_size.y,
            max_v, bar_offset, v_kin)
        else
          v_direct = overlay_vbar(ui, id, viewport, content_size.y,
            max_v, bar_offset, v_kin)
        end
      elsif @show_bars && classic?
        # Nothing to scroll: the column stays (stable layout) with a
        # disabled look — groove + dimmed arrows, no thumb, no clicks.
        classic_vbar_disabled(ui, viewport)
      end
      h_direct = false
      if (hk = h_kin)
        if @show_bars && content_size.x > viewport.width + 0.5 &&
           viewport.width > 0.0
          if classic?
            _bar, h_direct = classic_hbar(ui, id, viewport, content_size.x,
              max_h, bar_offset, hk)
          else
            h_direct = overlay_hbar(ui, id, viewport, content_size.x,
              max_h, bar_offset, hk)
          end
          # A thumb drag owns the offset — cancel a programmatic
          # target (it would fight the finger next frame).
          memory.data.set_f64(id.child(TARGET_SALT),
            Float64::NAN) if h_direct
        elsif @show_bars && classic?
          classic_hbar_disabled(ui, viewport)
        end
      end

      memory.data.set_f64(kin_id, v_direct ? 0.0 : v_kin.velocity)
      if ScrollArea.grid_scroll?
        # Grid-path state (see KineticScroller#direct_grid): the raw
        # anchor and the filter position persist for the next frame;
        # nil anchors (drag/thumb/programmatic took over) store NaN.
        memory.data.set_f64(id.child(SMOOTH_SALT),
          v_kin.x_raw || Float64::NAN)
        memory.data.set_f64(id.child(SMOOTH_S2_SALT),
          v_kin.grid_s || Float64::NAN)
      end
      memory.data.set_f64(h_kin_id, h_direct ? 0.0 : hk.try(&.velocity) || 0.0) if @hbar
      # Живой детект пропавшего скроллбара: контент скроллится, а
      # полоса в ЭТОМ кадре не отрисована — FLAG в .<app>_scroll
      # немедленно, в моменте обнаружения (см. log_flag!).
      ui.min_rect = ui.min_rect.union(covering)
      ui.cursor = ui.cursor + Vec2.new(0.0, height + style.spacing.item_spacing.y)
        viewport
      ensure
        # Пул внутренних регионов: release ДО kin (inner мог остаться
        # живым после исключения в блоке контента — reset в clear!
        # перевяжет его состояние).
        ui.ctx.ui_pool.release(inner) if inner
        kin_pool.release(v_kin)
        kin_pool.release(h_kin) if h_kin
      end
    end

    private def vbar_left? : Bool
      @vbar == :left
    end

    private def hbar_top? : Bool
      @hbar == :top
    end

    # scroll-snap: the nearest multiple of the step, clamped into the
    # scrollable range (the tail collapses onto max, like the Swiper
    # snapGrid — the last slide right-aligns with the viewport edge).
    private def snap_nearest(off : Float64, step : Float64,
                             max_off : Float64) : Float64
      ((off / step).round * step).clamp(0.0, max_off)
    end

    # Momentum-phase routing for one axis (see KineticScroller#
    # momentum_release): the fingers are off the glass, and the bounce
    # owns the offset while the band is stretched — or while it rests
    # AT an edge the tail still pushes against. The at-edge absorb is
    # the anti-sawtooth: without it every late tail delta re-crosses
    # the edge through #direct, re-arms the bounce's entry kick and
    # the content lurches back and forth until the stream dies.
    private def momentum_release?(kin : KineticScroller,
                                  input : InputState, delta : Float64,
                                  max_off : Float64) : Bool
      return false unless input.scroll_precise? &&
                          input.scroll_momentum? &&
                          (input.scroll_end? || !input.scroll_gesture?)
      # The OS momentum tail NEVER lands as position — mid-content
      # NSScrollView decays it into its own animation (oracle: the
      # applied dy rides ~0.5→0.2 of the deltas, a glide's shape), and
      # in the band / at an edge the release owns the offset outright
      # (kin.in_band? / at-edge below keep the absorb + anti-sawtooth
      # semantics for those cases). The lift-off cluster — gesture
      # marker + first momentum delta in one frame — routes here too:
      # scroll_end? marks it.
      true
    end

    # Range discipline of the STORED offset (see #render's tail): plain
    # clamp — or, with overscroll, keep an out-of-range value within
    # what the rubber band could have stretched to (the return spring
    # needs the overshoot to survive the frame); anything further out
    # is content shrinkage, hard-clamped.
    private def band_clamp(kin : KineticScroller?, x : Float64,
                           max_off : Float64) : Float64
      if (k = kin) && k.overscroll? &&
         x >= -k.rubber_depth * 3.0 && x <= max_off + k.rubber_depth * 3.0
        x
      else
        x.clamp(0.0, max_off)
      end
    end

    # The reserved strip's thickness (px) — the only geometric
    # difference between the two flavors.
    private def bar_w : Float64
      classic? ? CLASSIC_W : BAR_W
    end

    # Reserved strip rects: the column/row at the configured side of
    # the viewport (outside it — the viewport was shrunk/shifted up
    # front to make room).
    private def vbar_rect(viewport : Rect) : Rect
      x = vbar_left? ? viewport.left - bar_w : viewport.right
      Rect.from_min_size(Pos2.new(x, viewport.top),
        Vec2.new(bar_w, viewport.height))
    end

    private def hbar_rect(viewport : Rect) : Rect
      y = hbar_top? ? viewport.top - bar_w : viewport.bottom
      Rect.from_min_size(Pos2.new(viewport.left, y),
        Vec2.new(viewport.width, bar_w))
    end

    # --- overlay bars (default) -----------------------------------------
    #
    # The whole track senses click+drag (upstream scroll_area.rs:
    # `ui.interact(max_bar_rect, interact_id, Sense::CLICK | Sense::DRAG)`);
    # while pressed or dragged the thumb is positioned absolutely under
    # the pointer — grabbing the thumb keeps the grab point, pressing
    # the track centers the thumb on the pointer. Returns whether the
    # user directly drove the offset this frame.
    private def overlay_vbar(ui : Ui, id : Id, viewport : Rect,
                             content_h : Float64, max_offset : Float64,
                             offset : Vec2, kin : KineticScroller) : Bool
      memory = ui.ctx.memory
      # The bar lives in the strip RESERVED beside the viewport (see
      # `vbar_rect`) — the content never flows under it. The strip can
      # still fall outside the ambient clip (which ends at the
      # viewport), so hit-testing and painting below run on a clip
      # widened by the track rect.
      track = vbar_rect(viewport)
      bar_id = id.child(2)
      response = ui.ctx.interact(bar_id, track, Sense.click_and_drag,
        ui.layer, ui.clip.union(track))

      thumb_h = (viewport.height * viewport.height / content_h)
        .clamp(12.0, viewport.height)
      scrollable = viewport.height - thumb_h
      thumb_y = ->(off : Float64) : Float64 do
        max_offset > 0.0 ? viewport.top + scrollable * off / max_offset
                          : viewport.top
      end

      # Upstream `scroll_start_offset_from_top_left`: where inside the
      # thumb the pointer grabbed, latched at interaction start and
      # cleared when the pointer leaves (NaN = no grab in progress).
      direct = false
      if (response.pressed? || response.dragged?) &&
         (pointer = ui.ctx.input.pointer_pos)
        kin.takeover # direct control: no inertia after a thumb drag
        direct = true
        grab = memory.data.get_f64(bar_id, Float64::NAN)
        if grab.nan?
          thumb_now = Rect.from_min_size(
            Pos2.new(track.left, thumb_y.call(offset.y)),
            Vec2.new(BAR_W, thumb_h))
          grab = thumb_now.contains?(pointer) ? pointer.y - thumb_now.top
                                              : thumb_h / 2.0
          memory.data.set_f64(bar_id, grab)
        end
        if scrollable > 0.0
          raw = (pointer.y - grab - track.top) * max_offset / scrollable
          off = raw.clamp(0.0, max_offset)
          if off != raw
            # Pinned at an edge: re-anchor the grab point to the
            # clamped offset — reversing the drag moves the thumb at
            # once instead of waiting out the pixels the pointer ran
            # past the end (a thumb never accumulates a dead run).
            grab = pointer.y - track.top - off * scrollable / max_offset
            memory.data.set_f64(bar_id, grab)
          end
          memory.data.set_vec2(id, Vec2.new(offset.x, off))
        end
      else
        memory.data.set_f64(bar_id, Float64::NAN)
      end

            visuals = ui.style.visuals
      saved_clip = ui.painter.clip
      ui.painter.clip = saved_clip.union(track)
      ui.painter.rect(track, 4.0, visuals.button_weak)

      thumb = Rect.from_min_size(
        Pos2.new(track.left + 1.0, thumb_y.call(offset.y) + 1.0),
        Vec2.new(BAR_W - 2.0, {thumb_h - 2.0, 4.0}.max)
      )
      # Classic thumb: face-colored with a stroke border — the border is
      # what keeps it visible when the face matches the track (light
      # system themes set weak = track = face, e.g. XP #ECE9D8). The
      # interaction states use the button states, never the selection
      # accent — no OS tints its scrollbar thumb accent-blue.
      thumb_color = visuals.button_hovered if response.hovered?
      thumb_color = visuals.button_active if response.pressed? || response.dragged?
      thumb_color ||= visuals.button_weak
      ui.painter.rect(thumb, 3.0, thumb_color, visuals.button_stroke, 1.0)
      ui.painter.clip = saved_clip
      direct
    end

    # Horizontal twin of `overlay_vbar` (thumb drag on the x axis).
    private def overlay_hbar(ui : Ui, id : Id, viewport : Rect,
                             content_w : Float64, max_offset : Float64,
                             offset : Vec2, kin : KineticScroller) : Bool
      memory = ui.ctx.memory
      track = hbar_rect(viewport)
      bar_id = id.child(7)
      response = ui.interact(track, bar_id, Sense.click_and_drag)

      thumb_w = (viewport.width * viewport.width / content_w)
        .clamp(12.0, viewport.width)
      scrollable = viewport.width - thumb_w
      thumb_x = ->(off : Float64) : Float64 do
        max_offset > 0.0 ? viewport.left + scrollable * off / max_offset
                          : viewport.left
      end

      direct = false
      if (response.pressed? || response.dragged?) &&
         (pointer = ui.ctx.input.pointer_pos)
        kin.takeover
        direct = true
        grab = memory.data.get_f64(bar_id, Float64::NAN)
        if grab.nan?
          thumb_now = Rect.from_min_size(
            Pos2.new(thumb_x.call(offset.x), track.top),
            Vec2.new(thumb_w, BAR_W))
          grab = thumb_now.contains?(pointer) ? pointer.x - thumb_now.left
                                              : thumb_w / 2.0
          memory.data.set_f64(bar_id, grab)
        end
        if scrollable > 0.0
          raw = (pointer.x - grab - track.left) * max_offset / scrollable
          off = raw.clamp(0.0, max_offset)
          if off != raw
            # Same edge re-anchor as the vertical bar (no dead run).
            grab = pointer.x - track.left - off * scrollable / max_offset
            memory.data.set_f64(bar_id, grab)
          end
          memory.data.set_vec2(id, Vec2.new(off, offset.y))
        end
      else
        memory.data.set_f64(bar_id, Float64::NAN)
      end

      visuals = ui.style.visuals
      ui.painter.rect(track, 4.0, visuals.button_weak)

      thumb = Rect.from_min_size(
        Pos2.new(thumb_x.call(offset.x) + 1.0, track.top + 1.0),
        Vec2.new({thumb_w - 2.0, 4.0}.max, BAR_W - 2.0)
      )
      thumb_color = visuals.button_hovered if response.hovered?
      thumb_color = visuals.button_active if response.pressed? || response.dragged?
      thumb_color ||= visuals.button_weak
      ui.painter.rect(thumb, 3.0, thumb_color, visuals.button_stroke, 1.0)
      direct
    end

    # --- classic bars (Win95/XP) ----------------------------------------
    #
    # Vertical geometry shared by the live and disabled branches:
    # {bar, up button, down button} (the track spans between them).
    private def classic_v_geometry(viewport : Rect)
      bar = vbar_rect(viewport)
      up_r = Rect.from_min_size(bar.min, Vec2.new(CLASSIC_W, CLASSIC_W))
      down_r = Rect.from_min_size(
        Pos2.new(bar.left, bar.bottom - CLASSIC_W),
        Vec2.new(CLASSIC_W, CLASSIC_W))
      {bar, up_r, down_r}
    end

    # Horizontal geometry: {bar, left button, right button}.
    private def classic_h_geometry(viewport : Rect)
      bar = hbar_rect(viewport)
      left_r = Rect.from_min_size(bar.min, Vec2.new(CLASSIC_W, CLASSIC_W))
      right_r = Rect.from_min_size(
        Pos2.new(bar.right - CLASSIC_W, bar.top),
        Vec2.new(CLASSIC_W, CLASSIC_W))
      {bar, left_r, right_r}
    end

    # Returns {bar rect, direct-control flag}. `offset` in/out goes
    # through Memory (`memory.data`), same as the overlay bar.
    private def classic_vbar(ui : Ui, id : Id, viewport : Rect,
                             content_h : Float64, max_offset : Float64,
                             offset : Vec2, kin : KineticScroller)
      memory = ui.ctx.memory
      bar, up_r, down_r = classic_v_geometry(viewport)
      track = Rect.from_min_size(
        Pos2.new(bar.left, bar.top + CLASSIC_W),
        Vec2.new(CLASSIC_W, {bar.height - CLASSIC_W * 2.0, 0.0}.max))

      bar_id = id.child(2)
      up = ui.interact(up_r, id.child(4), Sense.click)
      down = ui.interact(down_r, id.child(5), Sense.click)
      track_resp = ui.interact(track, bar_id, Sense.click_and_drag)

      # Thumb: sized by the viewport/content ratio inside the track
      # (not the viewport), positioned by the offset.
      thumb_h = track.height.positive? ?
        (track.height * viewport.height / content_h).clamp(12.0, track.height) : 0.0
      scrollable = track.height - thumb_h
      thumb = ->(off : Float64) : Rect do
        top = max_offset > 0.0 && scrollable > 0.0 ?
          track.top + scrollable * off / max_offset : track.top
        Rect.from_min_size(Pos2.new(track.left + 1.0, top + 1.0),
          Vec2.new(CLASSIC_W - 2.0, {thumb_h - 2.0, 4.0}.max))
      end

      # Helper: drive the offset directly (clamp + store + no inertia).
      direct_ctrl = false
      set_offset = ->(y : Float64) do
        kin.takeover
        direct_ctrl = true
        offset = Vec2.new(offset.x, y.clamp(0.0, max_offset))
        memory.data.set_vec2(id, offset)
      end

      # Arrow buttons: one line per click, hold repeats. The repeat
      # runs on the interaction itself, so keep frames coming.
      if up.pressed?
        ui.ctx.request_repaint
        set_offset.call(offset.y - LINE * LINE_RATE * ui.ctx.input.dt)
      end
      if up.clicked?
        set_offset.call(offset.y - LINE)
      end
      if down.pressed?
        ui.ctx.request_repaint
        set_offset.call(offset.y + LINE * LINE_RATE * ui.ctx.input.dt)
      end
      if down.clicked?
        set_offset.call(offset.y + LINE)
      end
      offset = memory.data.get_vec2(id, offset)

      # Track: press on the thumb grabs it (grab point kept, absolute
      # positioning like the overlay bar); a plain click on the track
      # pages toward the pointer (Win95 paging).
      pointer = ui.ctx.input.pointer_pos
      if track_resp.pressed? || track_resp.dragged?
        grab = memory.data.get_f64(bar_id, Float64::NAN)
        if grab.nan? && (ptr = pointer) && thumb.call(offset.y).contains?(ptr)
          grab = ptr.y - thumb.call(offset.y).top
          memory.data.set_f64(bar_id, grab)
        end
        if !grab.nan? && scrollable > 0.0 && (ptr = pointer)
          raw = (ptr.y - grab - track.top) * max_offset / scrollable
          clamped = raw.clamp(0.0, max_offset)
          set_offset.call(clamped)
          if clamped != raw
            # Edge re-anchor (overlay bar): no dead run back after the
            # pointer ran past the end of the track.
            grab = ptr.y - track.top - clamped * scrollable / max_offset
            memory.data.set_f64(bar_id, grab)
          end
          offset = memory.data.get_vec2(id, offset)
        end
      else
        memory.data.set_f64(bar_id, Float64::NAN)
        if track_resp.clicked? && (ptr = pointer) &&
           !thumb.call(offset.y).contains?(ptr)
          page = viewport.height * PAGE
          set_offset.call(offset.y +
            (ptr.y > thumb.call(offset.y).center.y ? page : -page))
          offset = memory.data.get_vec2(id, offset)
        end
      end

      # Paint: groove under everything, beveled buttons + thumb, line
      # arrows from the built-in icon set.
      visuals = ui.style.visuals
      strip = visuals.scrollbar_fill
      track_fill = visuals.scrollbar_track || strip || visuals.button_weak
      arrow = visuals.scrollbar_arrow || visuals.text_color
      painter = ui.painter
      painter.rect(bar, fill: track_fill)

      Icons.arrow_button(painter, :up, up_r,
        strip || visuals.button_fill(up.hovered?, up.pressed?),
        arrow, pressed: up.pressed?)
      Icons.arrow_button(painter, :down, down_r,
        strip || visuals.button_fill(down.hovered?, down.pressed?),
        arrow, pressed: down.pressed?)

      if track.height.positive?
        dragging = track_resp.pressed? || track_resp.dragged?
        thumb_hover = false
        if track_resp.hovered? && (ptr = pointer)
          thumb_hover = thumb.call(offset.y).contains?(ptr)
        end
        Icons.bevel(painter, thumb.call(offset.y),
          strip || visuals.button_fill(thumb_hover, dragging), dragging)
      end

      {bar, direct_ctrl}
    end

    # Horizontal twin of `classic_vbar` (left/right arrows, paging on
    # the x axis).
    private def classic_hbar(ui : Ui, id : Id, viewport : Rect,
                             content_w : Float64, max_offset : Float64,
                             offset : Vec2, kin : KineticScroller)
      memory = ui.ctx.memory
      bar, left_r, right_r = classic_h_geometry(viewport)
      track = Rect.from_min_size(
        Pos2.new(bar.left + CLASSIC_W, bar.top),
        Vec2.new({bar.width - CLASSIC_W * 2.0, 0.0}.max, CLASSIC_W))

      bar_id = id.child(7)
      left = ui.interact(left_r, id.child(8), Sense.click)
      right = ui.interact(right_r, id.child(9), Sense.click)
      track_resp = ui.interact(track, bar_id, Sense.click_and_drag)

      thumb_w = track.width.positive? ?
        (track.width * viewport.width / content_w).clamp(12.0, track.width) : 0.0
      scrollable = track.width - thumb_w
      thumb = ->(off : Float64) : Rect do
        x = max_offset > 0.0 && scrollable > 0.0 ?
          track.left + scrollable * off / max_offset : track.left
        Rect.from_min_size(Pos2.new(x + 1.0, track.top + 1.0),
          Vec2.new({thumb_w - 2.0, 4.0}.max, CLASSIC_W - 2.0))
      end

      direct_ctrl = false
      set_offset = ->(x : Float64) do
        kin.takeover
        direct_ctrl = true
        offset = Vec2.new(x.clamp(0.0, max_offset), offset.y)
        memory.data.set_vec2(id, offset)
      end

      if left.pressed?
        ui.ctx.request_repaint
        set_offset.call(offset.x - LINE * LINE_RATE * ui.ctx.input.dt)
      end
      if left.clicked?
        set_offset.call(offset.x - LINE)
      end
      if right.pressed?
        ui.ctx.request_repaint
        set_offset.call(offset.x + LINE * LINE_RATE * ui.ctx.input.dt)
      end
      if right.clicked?
        set_offset.call(offset.x + LINE)
      end
      offset = memory.data.get_vec2(id, offset)

      pointer = ui.ctx.input.pointer_pos
      if track_resp.pressed? || track_resp.dragged?
        grab = memory.data.get_f64(bar_id, Float64::NAN)
        if grab.nan? && (ptr = pointer) && thumb.call(offset.x).contains?(ptr)
          grab = ptr.x - thumb.call(offset.x).left
          memory.data.set_f64(bar_id, grab)
        end
        if !grab.nan? && scrollable > 0.0 && (ptr = pointer)
          raw = (ptr.x - grab - track.left) * max_offset / scrollable
          clamped = raw.clamp(0.0, max_offset)
          set_offset.call(clamped)
          if clamped != raw
            # Edge re-anchor (overlay bar): no dead run back.
            grab = ptr.x - track.left - clamped * scrollable / max_offset
            memory.data.set_f64(bar_id, grab)
          end
          offset = memory.data.get_vec2(id, offset)
        end
      else
        memory.data.set_f64(bar_id, Float64::NAN)
        if track_resp.clicked? && (ptr = pointer) &&
           !thumb.call(offset.x).contains?(ptr)
          page = viewport.width * PAGE
          set_offset.call(offset.x +
            (ptr.x > thumb.call(offset.x).center.x ? page : -page))
          offset = memory.data.get_vec2(id, offset)
        end
      end

      visuals = ui.style.visuals
      strip = visuals.scrollbar_fill
      track_fill = visuals.scrollbar_track || strip || visuals.button_weak
      arrow = visuals.scrollbar_arrow || visuals.text_color
      painter = ui.painter
      painter.rect(bar, fill: track_fill)

      Icons.arrow_button(painter, :left, left_r,
        strip || visuals.button_fill(left.hovered?, left.pressed?),
        arrow, pressed: left.pressed?)
      Icons.arrow_button(painter, :right, right_r,
        strip || visuals.button_fill(right.hovered?, right.pressed?),
        arrow, pressed: right.pressed?)

      if track.width.positive?
        dragging = track_resp.pressed? || track_resp.dragged?
        thumb_hover = false
        if track_resp.hovered? && (ptr = pointer)
          thumb_hover = thumb.call(offset.x).contains?(ptr)
        end
        Icons.bevel(painter, thumb.call(offset.x),
          strip || visuals.button_fill(thumb_hover, dragging), dragging)
      end

      {bar, direct_ctrl}
    end

    # Disabled looks for the classic strips (nothing to scroll): the
    # strip stays for stable layout — groove + dimmed arrows, no
    # thumb, no clicks.
    private def classic_vbar_disabled(ui : Ui, viewport : Rect) : Nil
      bar, up_r, down_r = classic_v_geometry(viewport)
      visuals = ui.style.visuals
      strip = visuals.scrollbar_fill
      arrow = visuals.scrollbar_arrow || visuals.separator_color
      ui.painter.rect(bar, fill:
        visuals.scrollbar_track || strip || visuals.button_weak)
      Icons.arrow_button(ui.painter, :up, up_r, strip || visuals.button_weak,
        arrow, pressed: false)
      Icons.arrow_button(ui.painter, :down, down_r, strip || visuals.button_weak,
        arrow, pressed: false)
    end

    private def classic_hbar_disabled(ui : Ui, viewport : Rect) : Nil
      bar, left_r, right_r = classic_h_geometry(viewport)
      visuals = ui.style.visuals
      strip = visuals.scrollbar_fill
      arrow = visuals.scrollbar_arrow || visuals.separator_color
      ui.painter.rect(bar, fill:
        visuals.scrollbar_track || strip || visuals.button_weak)
      Icons.arrow_button(ui.painter, :left, left_r, strip || visuals.button_weak,
        arrow, pressed: false)
      Icons.arrow_button(ui.painter, :right, right_r, strip || visuals.button_weak,
        arrow, pressed: false)
    end
  end
end
