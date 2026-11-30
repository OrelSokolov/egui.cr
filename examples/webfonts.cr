# egui-cr: WebFonts — async font loading from the network.
#
# Egui::WebFonts (egui/webfonts.cr) in all three flavors: the worker
# fiber downloads the bytes, Context#begin_frame materializes them into
# a deferred family (parsed lazily on first use) — the sample text
# below re-resolves on the next frame, riding the CSS fallback stack
# (sans-serif) until then. Cached in UserDirs.cache/webfonts.
#
# ⚠️ Opt-in feature: downloaded bytes go straight into the font parser
# (see the webfonts.cr header) — trusted hosts only. Needs network.

require "../src/egui/driver_selector"

class WebFontsApp < Egui::App
  # Poppins/Press Start 2P via the Google Fonts CSS API (load_google);
  # Pacifico as a direct TTF URL (load). None of them ship with macOS,
  # so a glyph change is visible the moment the slot turns :ready.
  FAMILIES = [
    {"Poppins",        :google},
    {"Press Start 2P", :google},
    {"Pacifico",       :direct},
  ]

  PACIFICO_TTF = "https://raw.githubusercontent.com/google/fonts/main/ofl/pacifico/Pacifico-Regular.ttf"

  @kicked = false

  def update(ctx : Egui::Context) : Nil
    unless @kicked
      @kicked = true
      FAMILIES.each do |family, mode|
        case mode
        when :google then Egui::WebFonts.load_google(ctx, family)
        when :direct then Egui::WebFonts.load(ctx, family, PACIFICO_TTF)
        end
      end
    end

    ctx.central_panel do |ui|
      ui.heading("WebFonts")
      ui.label("async download → cache → deferred family; fallback until :ready")

      FAMILIES.each do |family, _mode|
        ui.add(Egui::Separator.new)
        case Egui::WebFonts.state(family)
        when :ready
          ui.label("ready")
        when :failed
          ui.label("failed (see log)")
        else
          ui.add(Egui::Spinner.new)
          ui.label("loading…")
        end
        ui.add(Egui::Label.new("The quick brown fox jumps over the lazy dog 0123 — #{family}")
          .style { |s| s.font_family = "#{family}, sans-serif"; s.font_size = 28.0 })
      end
    end
  end
end

Egui.run(WebFontsApp.new, title: "egui-cr — webfonts", inspector: :hidden)
