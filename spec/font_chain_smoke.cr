# The CrystalFonts fallback chain, as a runnable smoke script (the
# crystalfonts_smoke.cr pattern — instantiating an AtlasFonts subclass
# in a *_spec.cr would link the native lib into `crystal spec`).
#
# Run: crystal run spec/font_chain_smoke.cr

require "../src/egui"
require "../src/egui/driver/crystalfonts"

SANS = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
MONO = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"

FAILED = [] of String
def fontchain_check(cond : Bool, what : String) : Nil
  FAILED << what unless cond
end

# The missing-glyph warning, exercised through the repo-bundled
# NotoSans (portable — no DejaVu needed): shaping a codepoint the
# whole chain lacks logs ONE stderr line naming the char and the
# font, and the dedupe keeps a re-measure of the same text quiet.
noto = Egui::Driver::CrystalFonts.from_system(
  ["#{__DIR__}/../assets/fonts/NotoSans-Regular.ttf"])
if noto
  noto.measure("中", 16.0)   # → one warning on stderr
  noto.measure("中中中", 16.0) # same codepoint again: nothing
end

# The install_bundled_fonts chain — NotoSans + NotoSansSymbols2 +
# the NotoSansMath Arrows+Math subset, the repo-bundled faces
# (portable too): the text faces lack the arrows tree_view/
# collapsing_header draw and the math operators the bench HUD and
# formulas-style text use, the fallback faces fill them.
fonts_dir = "#{__DIR__}/../assets/fonts"
bundled = Egui::Driver::CrystalFonts.from_system(
  ["#{fonts_dir}/NotoSans-Regular.ttf",
   "#{fonts_dir}/NotoSansSymbols2-Regular.ttf",
   "#{fonts_dir}/NotoSansMath-Arrows-Regular.ttf"])
if bundled
  fontchain_check(bundled.glyph_index('▾'.ord) != 0 && bundled.glyph_index('▸'.ord) != 0,
    "bundled chain covers the tree/collapsing arrows ▾ U+25BE / ▸ U+25B8")
  fontchain_check(bundled.glyph_index('↑'.ord) != 0,
    "bundled chain covers the Arrows block (↑ U+2191)")
  fontchain_check(bundled.glyph_index('≈'.ord) != 0,
    "bundled chain covers the Math Operators block (≈ U+2248)")
  arrow = bundled.glyph(bundled.glyph_index('▾'.ord), 16.0)
  fontchain_check(arrow.w > 0 && arrow.h > 0, "a fallback arrow bakes into the atlas")
  fontchain_check(bundled.glyph_index('中'.ord) == 0,
    "a codepoint no bundled face covers is notdef")
  fontchain_check(bundled.measure("handgloves", 14.0) ==
        noto.not_nil!.measure("handgloves", 14.0),
    "primary-face text measures identically to a single-font load")
end

if File.exists?(SANS) && File.exists?(MONO)
  fonts = Egui::Driver::CrystalFonts.from_system([SANS, MONO, "/nonexistent.ttf"])
  fontchain_check(!fonts.nil? && fonts.not_nil!.loaded?, "chain loads (missing files skipped)")

if fonts
  stride = Egui::Driver::CrystalFonts::STRIDE

  m = fonts.glyph_index('M'.ord)
  fontchain_check(m > 0 && m < stride, "Latin resolves in the primary face (gid #{m})")

  star = fonts.glyph_index('★'.ord)
  fontchain_check(star > 0, "★ resolves somewhere in the chain")

  fontchain_check(fonts.glyph_index('中'.ord) == 0,
    "a codepoint missing everywhere is notdef")

  g = fonts.glyph(star, 16.0)
  fontchain_check(g.w > 0 && g.h > 0, "a fallback glyph bakes into the atlas")

  single = Egui::Driver::CrystalFonts.from_system([SANS]).not_nil!
  fontchain_check(fonts.metrics_at(14.0) == single.metrics_at(14.0),
    "metrics come from the primary face")
  fontchain_check(fonts.measure("hello", 14.0) == single.measure("hello", 14.0),
    "primary-face text measures identically to a single-font load")

  fontchain_check(fonts.kern_px(stride + m, m, 16.0) == 0.0,
    "cross-face pairs never kern")
end
else
  puts "SKIP: DejaVu fonts not installed"
end

puts FAILED.empty? ? "OK: font fallback chain" : "#{FAILED.size} failure(s)"
exit FAILED.empty? ? 0 : 1
