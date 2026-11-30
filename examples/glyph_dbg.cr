# Missing-glyph diagnostics: a codepoint with no glyph in the
# rendering font used to fail SILENTLY — the character drew nothing
# (or a .notdef box) and no log ever said why. AtlasFonts#shape_run
# now warns once per codepoint on stderr, naming WHAT it tried to
# render — the character itself and its U+ codepoint — and the font
# stack it was missing from:
#
#   egui: warning: no glyph for '雨' (U+96E8) in NotoSans-Regular.ttf — rendered as .notdef
#
# (A chain stack names every face: "A.ttf, B.ttf".)
#
# This probe pins the stack to the repo-bundled Noto Sans (Latin +
# Cyrillic + Greek coverage) and renders runs the faces cannot
# cover, so the warnings fire on launch. Each missing codepoint
# warns exactly once per process — the labels re-measure every
# frame, the dedupe keeps the log readable. The input at the bottom
# probes any pasted text (type CJK, emoji, rare scripts — every new
# missing codepoint adds one stderr line). The bold row exercises
# the SemiBold variant stack missing the same codepoints.

require "../src/egui/driver_selector"

Egui::Driver::Sokol.install_bundled_fonts

class GlyphDbgApp < Egui::App
  # Scripts the bundled Noto Sans faces do not cover. Each entry:
  # {label, sample} — the sample renders through the primary stack
  # (or the bold one), its codepoints warning as they shape.
  SAMPLES = {
    {"CJK",        "日本語 中文 한국어"},
    {"Emoji",      "🦑 🚀 👍"},
    {"Historic",   "𓂀 ᚠ𐌰"},
    {"Cherokee",   "ᏣᎳᎩ"},
    {"Math / APL", "𝔸 ∇⍴⌈"},
    {"Private use", "\uE000\uF8FF"},
  }

  @probe = ""

  def update(ctx : Egui::Context) : Nil
    ctx.central_panel do |ui|
      ui.heading("Missing glyph — warnings on stderr")
      ui.separator
      ui.label("The stack is pinned to the bundled Noto Sans (no CJK/emoji faces),")
      ui.label("so every row below shapes codepoints no face covers.")
      ui.label("Each one logs ONE line per process — check the terminal this")
      ui.label("binary was launched from:")
      ui.rich(Egui::RichText.new(
        "  egui: warning: no glyph for '雨' (U+96E8) in NotoSans-Regular.ttf")
        .color(Egui::Color32.new(200, 160, 60, 255)))
      ui.separator
      SAMPLES.each do |label, sample|
        ui.horizontal do |row|
          row.rich(Egui::RichText.new(label).size(12.0)
            .color(Egui::Color32.new(140, 140, 140, 255)))
          row.rich(Egui::RichText.new(sample).size(22.0))
          row.rich(Egui::RichText.new(sample).size(22.0).bold) if label == "CJK"
        end
      end
      ui.separator
      ui.label("Probe any text — new missing codepoints append one warning each:")
      ui.text_edit_singleline(@probe, hint: "paste / type anything…") do |text|
        @probe = text
      end
      unless @probe.empty?
        codes = @probe.chars.uniq.map { |ch| "U+%04X" % ch.ord }
        ui.label(@probe.chars.size.to_s + " chars: " + codes.join(" "))
      end
    end
  end
end

Egui.run(GlyphDbgApp.new, title: "egui-cr — glyph dbg", width: 640, height: 520)
