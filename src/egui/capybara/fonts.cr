# Optional Capybara font leg: real glyphs in headless screenshots.
#
# Requires the pure-Crystal font backend (freetype-cr → CrystalFonts) and
# installs it into a Context, then hooks `Raster`'s text renderer so
# TextCmds composite through the same glyph atlas the sokol backend walks
# (one `Fonts#walk` per command; coverage straight out of the CPU-side
# atlas — see src/egui/driver/text.cr). Without this file, screenshots still
# render shapes but text shows as extent boxes.
#
#   require "egui/capybara"
#   require "egui/capybara/fonts"
#   Egui::Capybara::Fonts.install!(ctx)

require "../driver/crystalfonts"

module Egui
  module Capybara
    module Fonts
      # Repo-bundled faces (assets/fonts) — deterministic across machines,
      # preferred over whatever the system scan would pick. The symbols
      # and arrows/math fallbacks ride the chain exactly as in
      # Sokol.install_bundled_fonts: the text faces carry no geometric
      # shapes (▾ ▸ ✓) and no Arrows/Math blocks (↑ ↓ → ≈).
      def self.bundled_paths : Array(String)
        dir = File.expand_path("../../../assets/fonts", __DIR__)
        ["#{dir}/NotoSans-Regular.ttf", "#{dir}/LiberationMono-Regular.ttf",
         "#{dir}/NotoSansSymbols2-Regular.ttf",
         "#{dir}/NotoSansMath-Arrows-Regular.ttf"]
      end

      # Repo-bundled VARIANT faces of the bundled primary: SemiBold
      # serves every CSS font_weight >= 600, the oblique files the
      # italic runs (the engine never emulates a weight — see
      # Context#fonts_for_weight). A file that fails to load leaves
      # its slot nil and the runs degrade to the base face.
      def self.bundled_variants : NamedTuple(bold: String, italic: String,
                                             bold_italic: String)
        dir = File.expand_path("../../../assets/fonts", __DIR__)
        {bold: "#{dir}/NotoSans-SemiBold.ttf",
         italic: "#{dir}/NotoSans-Italic.ttf",
         bold_italic: "#{dir}/NotoSans-SemiBoldItalic.ttf"}
      end

      # FULL-coverage system faces appended as the TAIL of the default
      # chain: the bundled Noto is a Latin subset, so non-Latin scripts
      # (Georgian, Armenian, …) rendered .notdef in headless runs
      # (WPT). The bundled primary stays first — metrics and Latin
      # glyphs are untouched, only previously-missing codepoints fall
      # through to a wide-coverage face. Missing files are skipped by
      # from_system, so a machine without them keeps the bare bundled
      # chain.
      def self.coverage_paths : Array(String)
        {% if flag?(:win32) %}
          ["C:\\Windows\\Fonts\\segoeui.ttf"]
        {% elsif flag?(:darwin) %}
          ["/System/Library/Fonts/Supplemental/Arial Unicode.ttf"]
        {% else %}
          ["/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
           "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf"]
        {% end %}
      end

      # Install primary (+ optional mono) stacks, the bundled primary's
      # variant faces, and the Raster text renderer. `paths` defaults to
      # the bundled Noto Sans + the full-coverage tail (#coverage_paths);
      # pass `SystemPorts::Fonts.search_paths` to match a live app
      # instead (variants then stay off — a custom primary keeps its own
      # family's faces, never a Noto bolt-on). Each bundled variant
      # chains the same fallbacks as the primary stack.
      def self.install!(ctx : Egui::Context,
                        paths : Array(String)? = nil,
                        mono_paths : Array(String)? = nil) : Nil
        default = bundled_paths + coverage_paths
        paths ||= default
        font = Egui::Driver::CrystalFonts.from_system(paths)
        ctx.fonts = font if font
        if font && paths == default
          fallbacks = paths[1..]
          bundled_variants.each do |slot, path|
            stack = Egui::Driver::CrystalFonts.from_system([path] + fallbacks)
            next unless stack
            case slot
            when :bold        then ctx.bold_fonts = stack
            when :italic      then ctx.italic_fonts = stack
            when :bold_italic then ctx.bold_italic_fonts = stack
            end
          end
        end
        if mono_paths
          mono = Egui::Driver::CrystalFonts.from_system(mono_paths)
          ctx.mono_fonts = mono if mono
        elsif paths == default
          # CSS `monospace` resolves to a MONOSPACE face (the browser's
          # UA sheet): the bundled LiberationMono over the same
          # fallback tail — a proportional Noto chain made every nbsp
          # narrower than a digit (the c414-flt-fit corpus wraps on the
          # uniform mono advance). `mono_paths` still wins when given.
          dir = File.expand_path("../../../assets/fonts", __DIR__)
          mono = Egui::Driver::CrystalFonts.from_system(
            ["#{dir}/LiberationMono-Regular.ttf"] + paths[1..])
          ctx.mono_fonts = mono if mono
        end

        install_renderer!(ctx)
      end

      # Hook Raster's text renderer onto this ctx (the draw_atlas_text
      # closure). Split out of #install! so a pre-selected backend stack
      # (driver/headless.cr's select_fonts branch) can hook the
      # compositor without swapping the fonts themselves.
      def self.install_renderer!(ctx : Egui::Context) : Nil
        Egui::Capybara::Raster.text_renderer = ->(cmd : TextCmd,
          raster : Egui::Capybara::Raster) do
          raster.draw_atlas_text(cmd, ctx)
        end
      end

      # Convenience for Sessions/suites: install into the app's context.
      def self.install_for!(app : Egui::App, **opts) : Nil
        install!(app.ctx, **opts)
      end
    end
  end
end

# The atlas compositor, re-opened onto Raster (kept out of the core
# rasterizer: Driver::AtlasFonts only exists when a font backend is
# required).
class Egui::Capybara::Raster
  def draw_atlas_text(cmd : Egui::TextCmd, ctx : Egui::Context) : Nil
    fonts = ctx.fonts_for(cmd.family, cmd.bold?, cmd.italic?)
    return unless fonts.is_a?(Egui::Driver::AtlasFonts) && fonts.loaded?
    af = fonts.as(Egui::Driver::AtlasFonts)

    # Same anchoring as the sokol backend (paint_text) at 1×: pos is the
    # left-center of the text box, baseline via ascender/descender,
    # rounded pen + baseline (egui pixel snapping). The per-text
    # tracking/word gap (TextCmd) replaces the stacks' globals for this
    # run — measurement folded the same values (`Fonts#layout` under
    # `with_letter_spacing`/`with_word_spacing`), so the painted
    # advance matches the laid-out galley.
    asc, desc = af.metrics_at(cmd.size)
    baseline = (cmd.pos.y + (asc + desc) / 2.0).round
    atlas = af.atlas
    x_origin = cmd.pos.x
    saved_spacing = af.letter_spacing
    af.letter_spacing = cmd.letter_spacing || saved_spacing
    saved_word = af.word_spacing
    af.word_spacing = cmd.word_spacing || saved_word
    begin
      af.walk(cmd.text, cmd.size) do |pen, g|
      next if g.w == 0 || g.h == 0
      x0 = (x_origin + pen + g.xoff).round.to_i
      y0 = (baseline - g.ytop).round.to_i
      cov = atlas.debug_region(g)
      h = g.h
      w = g.w
      # An affine stamp (paint-only CSS transform — the GPU path folds
      # it into the sgl modelview, see src/egui/driver/sokol.cr #paint):
      # composite the glyph INVERSE-mapped — each target pixel of the
      # transformed bbox bilinear-samples the glyph coverage. Before
      # this the headless raster painted rotated text at its
      # UNtransformed position.
      if (xf = cmd.xform) && !xf.identity?
        pts = [{x0, y0}, {x0 + w, y0}, {x0, y0 + h}, {x0 + w, y0 + h}]
          .map { |px, py| xf * Egui::Pos2.new(px.to_f64, py.to_f64) }
        xs = pts.map(&.x)
        ys = pts.map(&.y)
        min_x = xs.min.floor.to_i.clamp(0, width - 1)
        max_x = xs.max.ceil.to_i.clamp(0, width - 1)
        min_y = ys.min.floor.to_i.clamp(0, height - 1)
        max_y = ys.max.ceil.to_i.clamp(0, height - 1)
        det = xf.a * xf.d - xf.b * xf.c
        next if det.abs < 1e-12
        ia = xf.d / det
        ib = -xf.b / det
        ic = -xf.c / det
        id = xf.a / det
        (min_y..max_y).each do |py|
          (min_x..max_x).each do |px|
            dx = px + 0.5 - xf.e
            dy = py + 0.5 - xf.f
            u = ia * dx + ic * dy - x0
            v = ib * dx + id * dy - y0
            next if u < 0 || v < 0 || u >= w || v >= h
            u0 = u.floor.to_i
            v0 = v.floor.to_i
            u1 = {u0 + 1, w - 1}.min
            v1 = {v0 + 1, h - 1}.min
            fu = u - u0
            fv = v - v0
            c00 = cov[v0 * w + u0].to_f64
            c10 = cov[v0 * w + u1].to_f64
            c01 = cov[v1 * w + u0].to_f64
            c11 = cov[v1 * w + u1].to_f64
            a = (c00 + (c10 - c00) * fu + (c01 - c00) * fv +
                 (c11 - c10 - c01 + c00) * fu * fv) / 255.0
            next if a <= 0.0
            blend_px(px, py, cmd.color, a, cmd.clip,
              corners: cmd.clip_corners)
          end
        end
        next
      end
      h.times do |row|
        y = y0 + row
        next if y < 0 || y >= height
        w.times do |col|
          x = x0 + col
          next if x < 0 || x >= width
          a = cov[row * w + col].to_f64 / 255.0
          next if a <= 0.0
          blend_px(x, y, cmd.color, a, cmd.clip, corners: cmd.clip_corners)
        end
      end
      end
    ensure
      af.letter_spacing = saved_spacing
      af.word_spacing = saved_word
    end
  end
end
