# scroll_anim.cr — page auto-scroll with a debug HUD: the animation
# playground for the scroll-smoothness investigation. The page is a
# long markdown text scrolled by one of several FORMULAS (see MODES);
# the HUD paints the frame pacing (dt stats, jank counter, a dt
# sparkline with vsync reference lines) and the animation's own
# parameters, so a dip in FPS shows up as *relative* inter-frame lag
# — exactly the class of judder that average-fps numbers miss.
#
# Modes (the point is comparing them side by side):
#   linear   — offset += speed*dt          (dt-integrated: the correct
#                                         baseline, time-true at any fps)
#   sine     — offset = f(t)               (position-parametric shuttle)
#   spring   — Egui::Spring tracks a stepping target (velocity continuity)
#   kinetic  — one fling per cycle: ramped kick, half-life decay to
#                                         STOP, rest, repeat (velocity
#                                         continuous — no re-kick jumps)
#   framebug — offset += speed/60 per frame (NO dt — deliberately
#                                         frame-locked: slows down the
#                                         moment fps sags; the control)

require "../src/egui/driver_selector"

REPO_ROOT = File.expand_path(File.join(__DIR__, ".."))

# Demo fonts (same pick as markdown.cr): NotoSans prose + mono code.
def pick_fonts : Nil
  fonts_dir = File.join(REPO_ROOT, "assets", "fonts")
  noto = Egui::Driver::Sokol.fonts_from_system([
    File.join(fonts_dir, "NotoSans-Regular.ttf")])
  if noto
    bold = Egui::Driver::Sokol.fonts_from_system(
      [File.join(fonts_dir, "NotoSans-SemiBold.ttf")])
    italic = Egui::Driver::Sokol.fonts_from_system(
      [File.join(fonts_dir, "NotoSans-Italic.ttf")])
    bold_italic = Egui::Driver::Sokol.fonts_from_system(
      [File.join(fonts_dir, "NotoSans-SemiBoldItalic.ttf")])
    Egui::Driver::Sokol.select_fonts(noto,
      bold: bold, italic: italic, bold_italic: bold_italic)
  end
  mono = Egui::Driver::Sokol.fonts_from_system([
    File.join(fonts_dir, "LiberationMono-Regular.ttf"),
    "/System/Library/Fonts/SFNSMono.ttf",
    "/usr/share/fonts/truetype/dejavu/DejavuSansMono.ttf",
  ])
  Egui::Driver::Sokol.register_font("monospace", mono) if mono
end

pick_fonts

MD_SECTION = <<-'MD'
## {TITLE}

Inline **bold**, *italic*, `code` and a
[link](https://crystal-lang.org) wrap through the rich-label path, so
the scrolled content measures and paints like a real reader page —
long paragraphs exercise the wrap layout, the part whose cost moves
when the viewport fills with text.

> A quoted block renders weak with an accent bar on the left, which
> keeps the painter on the stroke path while it glides past.

- list item one with a little more text than fits one line
- list item two
- list item three

```crystal
# the formula under test, spelled out in the page it animates:
def advance(offset : Float64, dt : Float64, speed : Float64) : Float64
  offset + speed * dt
end
```

MD

SOURCE = begin
  head = "# Scroll animation playground\n\n" \
         "The offset below is driven by the selected formula; the HUD " \
         "in the corner watches the frame pacing, not the average fps.\n\n---\n\n"
  head + 48.times.map { |i|
    MD_SECTION.gsub("{TITLE}", "Section #{i + 1} — the long text")
  }.join("\n")
end

class ScrollAnimApp < Egui::App
  AREA_ID = Egui::Id.from("scroll_anim_area")

  MODES = {:off, :linear, :sine, :spring, :kinetic, :framebug}
  MODE_LABEL = {
    :off       => "OFF",
    :linear    => "LINEAR",
    :sine      => "SINE",
    :spring    => "SPRING",
    :kinetic   => "KINETIC",
    :framebug  => "FRAMEBUG",
  }

  # KINETIC: один выбег профилем KineticScroller#glide — рампа разгона,
  # экспоненциальное торможение до STOP (константа движка), пауза,
  # повтор. Скорость НЕПРЕРЫВНА всегда: мгновенный re-kick (старый код)
  # делал её пилой speed→20%→speed с периодом log2(5)·half-life = 0.28с
  # — частота НЕ зависит от скорости (экспонента!), глаз читал это как
  # «рывки 2-3 раза в секунду» при любой скорости.
  KICK_RAMP_S    = 0.25  # разгон до speed, с — как реальный флик пальца
  KINETIC_STOP_V = 15.0  # KineticScroller::STOP_VELOCITY
  REST_S         = 0.6   # пауза между выбегами, с

  # HUD tuning
  DT_RING   =   140   # sparkline samples
  JANK_MULT =   1.5   # dt above JANK_MULT×avg counts as a jank frame
  JANK_MIN  =   0.020 # …and at least this many seconds

  @mode : Symbol = :linear
  @speed : Float64 = 60.0
  @paused : Bool = false

  # animation state
  @t : Float64 = 0.0          # sine clock
  @offset : Float64 = 0.0     # what we write into the scroll cell
  @spring = Egui::Spring.new(0.0)
  @spring_target : Float64 = 0.0
  @spring_step_t : Float64 = 0.0
  @vel : Float64 = 0.0        # kinetic mode
  @kin_phase : Symbol = :accel # kinetic mode: :accel / :glide / :rest
  @kin_rest : Float64 = 0.0   # kinetic mode: rest countdown, s

  # HUD state
  @dts = [] of Float64
  @janks = 0
  @last_jank_ms = 0.0
  @scroll_vel : Float64 = 0.0 # measured from the offset cell
  @prev_cell : Float64 = 0.0

  def update(ctx : Egui::Context) : Nil
    dt = ctx.input.dt

    # --- dt bookkeeping (the pacing HUD) ------------------------------
    @dts.push(dt)
    while @dts.size > DT_RING
      @dts.shift
    end
    avg = @dts.sum / @dts.size
    if dt > {avg * JANK_MULT, JANK_MIN}.max
      @janks += 1
      @last_jank_ms = dt * 1000.0
    end

    # --- advance the animation ----------------------------------------
    # The offset cell + content-size cell are the ScrollArea's own
    # state (id → offset, id.child(0) → content size) — written here,
    # BEFORE the area renders this frame, so the screen shows exactly
    # this frame's step.
    cell = ctx.memory.data.get_vec2(AREA_ID, Egui::Vec2.zero)
    content = ctx.memory.data.get_vec2(AREA_ID.child(0),
      Egui::Vec2.new(-1.0, -1.0))
    @scroll_vel = dt > 0.0 ? (cell.y - @prev_cell) / dt : 0.0
    @prev_cell = cell.y
    max_off = content.y > 0.0 ? content.y * 0.85 : 0.0

    if !@paused && @mode != :off && max_off > 0.0
      case @mode
      when :linear
        @offset += @speed * dt
        @offset -= max_off if @offset > max_off
      when :sine
        # ping-pong shuttle, period from the speed setting
        period = 2.0 * max_off / @speed
        @t += dt
        @offset = max_off * (0.5 - 0.5 * Math.cos(2.0 * Math::PI * @t / period))
      when :spring
        # target steps a "page" every second; the spring glides between
        # steps with velocity continuity (retarget keeps the velocity)
        @spring_step_t += dt
        if @spring_step_t >= 1.0
          @spring_step_t = 0.0
          @spring_target += 320.0
          if @spring_target > max_off
            # wrap both by the same amount — the flight stays continuous
            @spring_target -= max_off
            @spring.value -= max_off
          end
        end
        @offset = @spring.track(dt, @spring_target, 0.35, 0.95)
      when :kinetic
        # Один выбег как у KineticScroller#glide: плавный разгон по
        # рампе, экспоненциальное торможение (half-life .12s — как в
        # движке) до STOP, пауза — и новый выбег. Разрывов скорости нет
        # нигде (старый мгновенный re-kick — см. KICK_RAMP_S).
        case @kin_phase
        when :accel
          @vel += (@speed / KICK_RAMP_S) * dt
          if @vel >= @speed
            @vel = @speed
            @kin_phase = :glide
          end
          @offset += @vel * dt
        when :glide
          @offset += @vel * dt
          @vel *= 0.5 ** (dt / 0.12)
          if @vel < KINETIC_STOP_V
            @vel = 0.0
            @kin_phase = :rest
            @kin_rest = REST_S
          end
        when :rest
          @kin_rest -= dt
          if @kin_rest <= 0.0
            @kin_phase = :accel
          end
        end
        @offset -= max_off if @offset > max_off
      when :framebug
        # NO dt: a fixed step per produced frame. At 60 Hz it matches
        # LINEAR; the moment frames sag, the motion slows with them —
        # the classic frame-locked bug this demo exists to expose.
        @offset += @speed / 60.0
        @offset -= max_off if @offset > max_off
      when :off
        # manual wheel scrolling only
      end
    end

    ctx.memory.data.set_vec2(AREA_ID, Egui::Vec2.new(0.0, @offset)) \
      unless @mode == :off

    ctx.request_repaint # the HUD is live every frame

    # --- controls ------------------------------------------------------
    # 106 fits BOTH rows at their real heights: the mode row (~29) and
    # the controls row, whose height the slider sets (~42: the label
    # line above its rail) — at 92 the rail row sat past the panel's
    # bottom edge and clipped away.
    ctx.top_panel("anim_bar", height: 106.0) do |ui|
      # Two wrapped rows (the panel's own LTR flow does not wrap — ten
      # widgets in one line squeezed SNAP/PAUSE/RESET into strips).
      ui.horizontal do |row|
        MODES.each do |m|
          mark = m == @mode ? "» " : ""
          if row.button("#{mark}#{MODE_LABEL[m]}").clicked?
            @mode = m
            reset_anim(m)
          end
        end
      end
      ui.horizontal do |row|
        row.slider(@speed, 1.0..400.0, "px/s") { |v| @speed = v }
        # A/B the engine's draw-offset path: SNAP = whole-pixel grid
        # (text-friendly, the default), SUBPIXEL = fractional offset —
        # the browser answer to whole-pixel strobing of lines/edges.
        if row.button(Egui::ScrollArea.subpixel? ? "SUBPIXEL" : "SNAP").clicked?
          Egui::ScrollArea.subpixel = !Egui::ScrollArea.subpixel?
        end
        if row.button(@paused ? "Resume" : "Pause").clicked?
          @paused = !@paused
        end
        if row.button("Reset").clicked?
          reset_anim(@mode)
        end
      end
    end

    # --- the page ------------------------------------------------------
    ctx.central_panel("anim_scroll") do |ui|
      Egui::ScrollArea.new(id: AREA_ID).show(ui) do |scroll|
        scroll.markdown(SOURCE)
      end
    end

    paint_hud(ctx, avg)
  end

  private def reset_anim(mode : Symbol) : Nil
    @t = 0.0
    @offset = 0.0
    @spring.set(0.0)
    @spring_target = 0.0
    @spring_step_t = 0.0
    @vel = 0.0
    @kin_phase = :accel
    @kin_rest = 0.0
    @dts.clear
    @janks = 0
    @last_jank_ms = 0.0
    @prev_cell = 0.0
  end

  # --- the HUD ---------------------------------------------------------
  # Painter-only, top-right, one layer under the popups — same idiom as
  # Bench::PerfOverlay, so it never enters layout or its own timings.
  private def paint_hud(ctx : Egui::Context, dt_avg : Float64) : Nil
    screen = ctx.input.screen_rect
    painter = ctx.painter
    painter.layer = Egui::POPUP_LAYER_Z - 1
    painter.clip = screen

    white = Egui::Color32.rgba(235, 235, 245, 255)
    dim   = Egui::Color32.rgba(150, 150, 165, 255)
    green = Egui::Color32.rgba(120, 220, 160, 255)
    hot   = Egui::Color32.rgba(240, 160, 120, 255)

    n = @dts.size
    inst_fps = ctx.input.dt > 0.0 ? 1.0 / ctx.input.dt : 0.0
    avg_fps = dt_avg > 0.0 ? 1.0 / dt_avg : 0.0
    std = if n > 1
      m = dt_avg
      Math.sqrt(@dts.sum { |d| (d - m) ** 2 } / n)
    else
      0.0
    end

    panel_w = 320.0
    panel_h = 190.0
    x0 = screen.max.x - 8.0 - panel_w
    y0 = screen.min.y + 48.0
    painter.rect(Egui::Rect.from_min_size(Egui::Pos2.new(x0, y0),
      Egui::Vec2.new(panel_w, panel_h)), 6.0,
      Egui::Color32.rgba(16, 16, 24, 228),
      Egui::Color32.rgba(90, 90, 110, 255), 1.0)

    pt = 11.0
    lh = 16.0
    y = y0 + 6.0
    painter.text(Egui::Pos2.new(x0 + 10.0, y + lh / 2),
      "scroll anim — #{MODE_LABEL[@mode]}#{@paused ? " (paused)" : ""}",
      12.0, white, bold: true)
    y += lh + 4.0

    rows = [
      "fps      %5.1f avg  %5.1f inst" % {avg_fps, inst_fps},
      "dt       %5.1f ms  avg %5.1f  min %5.1f  max %5.1f  σ %4.1f" % {
        ctx.input.dt * 1000.0, dt_avg * 1000.0,
        n > 0 ? @dts.min * 1000.0 : 0.0,
        n > 0 ? @dts.max * 1000.0 : 0.0, std * 1000.0},
      "jank     %d frames (dt > %.1f×avg)  last %.0fms" % {
        @janks, JANK_MULT, @last_jank_ms},
      "scroll   %.0f px  vel %.0f px/s  content %.0f px" % {
        @prev_cell, @scroll_vel,
        ctx.memory.data.get_vec2(AREA_ID.child(0), Egui::Vec2.zero).y},
      "draw     %s" % (Egui::ScrollArea.subpixel? ? "subpixel (fractional)" : "pixel-snap (rounded)"),
    ]
    mode_row = case @mode
    when :spring
      "spring   target %.0f  val %.2f  vel %.2f/s (resp .35 ζ .95)" % {
        @spring_target, @spring.value, @spring.velocity}
    when :kinetic
      "kinetic  vel %.0f px/s  phase %s (half-life .12s, stop %.0f)" % {
        @vel, @kin_phase, KINETIC_STOP_V}
    when :framebug
      "framebug speed/60 per frame — no dt (the bug)"
    else
      ""
    end
    rows.push(mode_row) unless mode_row.empty?

    rows.each do |text|
      color = text.starts_with?("jank") && @janks > 0 ? hot : white
      painter.text(Egui::Pos2.new(x0 + 10.0, y + lh / 2), text, pt, color)
      y += lh
    end

    # --- dt sparkline: one bar per produced frame ----------------------
    # 16.67 ms (one 60 Hz vsync) → 20 px; 33.3 ms → 40 px. Reference
    # lines mark one and two vsync periods; bars above the second line
    # are dropped frames, bars below the first are early wakes.
    spark_x = x0 + 10.0
    spark_w = panel_w - 20.0
    base_y = y0 + panel_h - 12.0
    scale = 20.0 / 16.667
    @dts.each_with_index do |d, i|
      h = {d * 1000.0 * scale, 52.0}.min
      color = d < 0.017 ? green :
              d < 0.026 ? Egui::Color32.rgba(235, 200, 90, 255) : hot
      bw = spark_w / DT_RING
      painter.rect(Egui::Rect.from_min_size(
        Egui::Pos2.new(spark_x + i * bw, base_y - h),
        Egui::Vec2.new({bw - 1.0, 0.75}.max, h)), 0.0, color)
    end
    {16.667, 33.333}.each do |ms|
      yy = base_y - ms * scale
      painter.line(Egui::Pos2.new(spark_x, yy),
        Egui::Pos2.new(spark_x + spark_w, yy), 1.0, dim)
      painter.text(Egui::Pos2.new(spark_x + spark_w, yy - 7.0),
        "%.0f" % ms, 9.0, dim, anchor: :right)
    end
    painter.text(Egui::Pos2.new(spark_x, base_y + 2.0),
      "dt per frame, last #{DT_RING}", 9.0, dim)
  end
end

Egui.run(ScrollAnimApp.new, title: "egui-cr — scroll anim",
  width: 760, height: 820, inspector: :hidden)
