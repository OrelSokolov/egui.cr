# GPU shader demo — the evil eye, reborn as runtime-GLSL ripples.
#
# The fragment bodies are NOT baked into this file: they live next to
# the demo as editable sources —
#   examples/shaders/evil_eye.frag  parallax bulge variant
#   examples/shaders/ripple.frag    plain concentric ripple variant
# — and are loaded + compiled at startup through the custom-shader
# seam (see shaders.cr + the runtime-GLSL section of
# backend/sokol_shim.c): ctx.shaders.create reads the body onto the
# fixed prelude (v_uv, u_res, u_time, u_p0..u_p8, frag_color), and
# Painter#shader paints one full-resolution quad per frame. Editing a
# .frag and restarting is the intended workflow.
#
# Left panel: pause, speed, variant picker (the two .frag files).

require "../src/egui/driver_selector"

module EvilEyeShader
  # {file stem, panel label} — examples/shaders/<stem>.frag
  VARIANTS = [
    {"evil_eye", "Evil Eye (parallax)"},
    {"ripple",   "Ripple (plain)"},
  ]
  LABELS = VARIANTS.map(&.[1])

  class App < Egui::App
    @ids = [0_u64, 0_u64] # shader id per variant (0 = not loaded)
    @missing = {} of Int32 => String # load errors, per variant
    @variant = 0
    # random per-launch phase — the ripple is a function of time, a
    # random t0 makes every run open on a different wave pattern
    @time : Float64 = Random.rand * 100.0
    @running = true
    @speed : Float64 = 1.0

    def update(ctx : Egui::Context) : Nil
      @time += ctx.input.dt * @speed if @running
      ctx.request_repaint if @running # keep the animation alive
      ensure_shaders

      ctx.side_panel(:left, "controls", width: 230.0) do |panel|
        panel.heading("Evil Eye — GPU shader demo")
        panel.label("runtime GLSL · .frag files on disk")
        panel.separator
        if panel.button(@running ? "Pause" : "Resume").clicked?
          @running = !@running
        end
        panel.label("speed")
        panel.slider(@speed, 0.0..3.0) { |v| @speed = v; ctx.request_repaint }
        panel.label("variant")
        panel.select_box("eye_variant", LABELS[@variant], LABELS,
          160.0) do |pick|
          if (i = LABELS.index(pick)) && i != @variant
            @variant = i
            ctx.request_repaint
          end
        end
        panel.separator
        if (err = @missing[@variant]?)
          panel.label(err)
        else
          panel.label("%.1f fps" % ctx.fps)
        end
      end

      ctx.central_panel do |ui|
        rect = ui.allocate_space(Egui::Vec2.new(ui.available_width,
          ui.available_height))
        ui.painter.clip = ui.clip
        next if @ids[@variant].zero?
        # u_p0 = (res.x, res.y, time, -)
        uniforms = [
          rect.width.to_f32!, rect.height.to_f32!, @time.to_f32!, 0.0f32,
        ] of Float32
        ui.painter.shader(rect, @ids[@variant], uniforms)
      end
    end

    # The shader registry exists once the driver installed it (its own
    # on_init) — load + compile each .frag lazily on the first update.
    # The demo runs from the repo root (bin/apps/evil_eye), so the
    # sources resolve relative to the cwd.
    private def ensure_shaders : Nil
      VARIANTS.each_with_index do |(stem, _), i|
        next if @ids[i] != 0 || @missing.has_key?(i)
        path = File.join("examples", "shaders", "#{stem}.frag")
        begin
          @ids[i] = @ctx.shaders.create(File.read(path))
          @missing[i] = "#{path}: compile failed" if @ids[i].zero?
        rescue err
          @missing[i] = "#{path}: #{err.message}"
        end
      end
    end
  end
end

Egui.run(EvilEyeShader::App.new,
  title: "egui.cr — evil eye (GPU shader demo)", width: 900, height: 640,
  inspector: :hidden)
