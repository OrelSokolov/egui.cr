# GPU shader demo — a gas giant with Jupiter-like churning vortices,
# shaded ENTIRELY on the GPU through the custom-shader seam (see
# shaders.cr + the runtime-GLSL section of backend/sokol_shim.c).
#
# The fragment body is NOT baked into this file: it lives next to the
# demo as an editable source —
#   examples/shaders/cosmic_planet.frag
# — loaded + compiled at startup via ctx.shaders.create onto the
# fixed prelude (v_uv, u_res, u_time, u_p0..u_p8, frag_color), then
# painted every frame as one quad (Painter#shader) at the central
# panel's full resolution. Editing the .frag and restarting is the
# intended workflow.
#
# Left panel: pause, speed, turbulence, vortex strength, rim glow,
# planet hue. Random per-launch time phase + noise seed, so no two
# runs start on the same pattern.

require "../src/egui/driver_selector"

module CosmicPlanet
  class App < Egui::App
    @shader_id : UInt64 = 0
    @load_error : String? = nil
    # random per-launch start: the flow is a deterministic function of
    # time, so a random t0 (plus the noise seed below) makes every run
    # open on different storms, bands and stars
    @time : Float64 = Random.rand * 1000.0
    @seed_x : Float64 = Random.rand * 100.0
    @seed_y : Float64 = Random.rand * 100.0
    @running = true
    @speed : Float64 = 1.0
    @turb : Float64 = 1.0
    @vortex : Float64 = 1.0
    @rim : Float64 = 1.0
    @hue : Float64 = 0.0

    def update(ctx : Egui::Context) : Nil
      @time += ctx.input.dt * @speed if @running
      ctx.request_repaint if @running # keep the animation alive
      ensure_shader

      ctx.side_panel(:left, "controls", width: 220.0) do |panel|
        panel.heading("Gas Giant — GPU shader")
        panel.label("runtime GLSL · .frag file on disk")
        panel.separator
        if panel.button(@running ? "Pause" : "Resume").clicked?
          @running = !@running
        end
        panel.label("speed")
        panel.slider(@speed, 0.0..3.0) { |v| @speed = v; ctx.request_repaint }
        panel.label("turbulence")
        panel.slider(@turb, 0.0..2.0) { |v| @turb = v; ctx.request_repaint }
        panel.label("vortex strength")
        panel.slider(@vortex, 0.0..3.0) { |v| @vortex = v; ctx.request_repaint }
        panel.label("rim glow")
        panel.slider(@rim, 0.0..2.0) { |v| @rim = v; ctx.request_repaint }
        panel.label("planet hue")
        panel.slider(@hue, 0.0..1.0) { |v| @hue = v; ctx.request_repaint }
        panel.separator
        if (err = @load_error)
          panel.label(err)
        else
          panel.label("%.1f fps" % ctx.fps)
        end
      end

      ctx.central_panel do |ui|
        rect = ui.allocate_space(Egui::Vec2.new(ui.available_width,
          ui.available_height))
        ui.painter.clip = ui.clip
        next if @shader_id.zero?
        # u_p0 = (res.x, res.y, time, -);
        # u_p1 = (turbulence, vortex strength, rim glow, hue)
        # u_p2 = (seed.x, seed.y, -, -)
        uniforms = [
          rect.width.to_f32!, rect.height.to_f32!, @time.to_f32!, 0.0f32,
          @turb.to_f32!, @vortex.to_f32!, @rim.to_f32!, @hue.to_f32!,
          @seed_x.to_f32!, @seed_y.to_f32!, 0.0f32, 0.0f32,
        ] of Float32
        ui.painter.shader(rect, @shader_id, uniforms)
      end
    end

    # The shader registry exists once the driver installed it (its own
    # on_init) — load + compile the .frag lazily on the first update.
    # The demo runs from the repo root (bin/apps/cosmic_planet), so the
    # source resolves relative to the cwd.
    private def ensure_shader : Nil
      return if @shader_id != 0 || @load_error
      path = File.join("examples", "shaders", "cosmic_planet.frag")
      begin
        @shader_id = @ctx.shaders.create(File.read(path))
        @load_error = "#{path}: compile failed" if @shader_id.zero?
      rescue err
        @load_error = "#{path}: #{err.message}"
      end
    end
  end
end

Egui.run(CosmicPlanet::App.new,
  title: "egui.cr — gas giant (GPU shader demo)", width: 900, height: 640,
  inspector: :hidden)
