# Optional Capybara font leg: real glyphs in headless screenshots.
#
# Requires the pure-Crystal font backend (freetype-cr → CrystalFonts) and
# installs it into a Context, then hooks `Raster`'s text renderer so
# TextCmds composite through the same glyph atlas the sokol backend walks
# (one `Fonts#walk` per command; coverage straight out of the CPU-side
# atlas — see backend/text.cr). Without this file, screenshots still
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
      # preferred over whatever the system scan would pick.
      def self.bundled_paths : Array(String)
        dir = File.expand_path("../../../assets/fonts", __DIR__)
        ["#{dir}/NotoSans-Regular.ttf", "#{dir}/LiberationMono-Regular.ttf"]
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

      # Install primary (+ optional mono) stacks, the bundled primary's
      # variant faces, and the Raster text renderer. `paths` defaults to
      # the bundled Noto Sans; pass `SystemPorts::Fonts.search_paths` to
      # match a live app instead (variants then stay off — a custom
      # primary keeps its own family's faces, never a Noto bolt-on).
      def self.install!(ctx : Egui::Context,
                        paths : Array(String)? = nil,
                        mono_paths : Array(String)? = nil) : Nil
        paths ||= bundled_paths
        font = Egui::Driver::CrystalFonts.from_system(paths)
        ctx.fonts = font if font
        if font && paths == bundled_paths
          bundled_variants.each do |slot, path|
            stack = Egui::Driver::CrystalFonts.from_system([path])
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
    # rounded pen + baseline (egui pixel snapping).
    asc, desc = af.metrics_at(cmd.size)
    baseline = (cmd.pos.y + (asc + desc) / 2.0).round
    atlas = af.atlas
    x_origin = cmd.pos.x
    af.walk(cmd.text, cmd.size) do |pen, g|
      next if g.w == 0 || g.h == 0
      x0 = (x_origin + pen + g.xoff).round.to_i
      y0 = (baseline - g.ytop).round.to_i
      cov = atlas.debug_region(g)
      h = g.h
      w = g.w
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
  end
end
