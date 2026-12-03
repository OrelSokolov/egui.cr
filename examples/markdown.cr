# Markdown widget demo — renders the project's README.md (embedded
# into the binary at compile time via `read_file`). Images are
# supported: standalone `![alt](path)` lines load through the texture
# registry and scale down to the available width; relative paths
# resolve against the repo root. Inline `**bold**`, *italic*, `code`
# and links through RichLabel; fenced code is syntax highlighted
# (highlight_cr — the fence's info string names the language, a
# missing or unknown one falls back to autodetect).

require "../src/egui/driver_selector"

REPO_ROOT = File.expand_path(File.join(__DIR__, ".."))

# Demo fonts: NotoSans (prose) + LiberationMono (code) shipped in
# assets/fonts (both SIL OFL). NotoSans becomes the PRIMARY stack with
# REAL bold/italic variant faces (headings, **bold**, *italic* draw and
# measure through the actual 600/oblique files — never an emulation);
# LiberationMono the "monospace" family. Symbols2 and the Math-Arrows
# subset ride every stack as FALLBACK faces (same chain as
# Sokol.install_bundled_fonts): the text faces carry Latin/Cyrillic/
# Greek but none of the geometric shapes (► ✓) or arrows (→ ⇄) the
# README markdown draws. Missing files degrade silently to the faces
# that did load (a variant without its file falls back to the regular
# face).
def pick_fonts : Nil
  fonts_dir = File.join(REPO_ROOT, "assets", "fonts")
  symbols = File.join(fonts_dir, "NotoSansSymbols2-Regular.ttf")
  arrows = File.join(fonts_dir, "NotoSansMath-Arrows-Regular.ttf")

  noto = Egui::Driver::Sokol.fonts_from_system([
    File.join(fonts_dir, "NotoSans-Regular.ttf"), symbols, arrows,
  ])
  if noto
    bold = Egui::Driver::Sokol.fonts_from_system(
      [File.join(fonts_dir, "NotoSans-SemiBold.ttf"), symbols, arrows])
    italic = Egui::Driver::Sokol.fonts_from_system(
      [File.join(fonts_dir, "NotoSans-Italic.ttf"), symbols, arrows])
    bold_italic = Egui::Driver::Sokol.fonts_from_system(
      [File.join(fonts_dir, "NotoSans-SemiBoldItalic.ttf"), symbols, arrows])
    Egui::Driver::Sokol.select_fonts(noto,
      bold: bold, italic: italic, bold_italic: bold_italic)
  else
    STDERR.puts "markdown demo: NotoSans-Regular.ttf not found — system font"
  end

  mono_candidates = [
    File.join(fonts_dir, "LiberationMono-Regular.ttf"),
    "JetBrainsMonoNerdFontMono-Regular.ttf",
    "JetBrainsMono-Regular.ttf",
    symbols, # code fences may quote the same arrows/checkmarks
    arrows,
  ]
  {% if flag?(:win32) %}
    mono_candidates += ["C:\\Windows\\Fonts\\consola.ttf",
                        "C:\\Windows\\Fonts\\lucon.ttf"]
  {% else %}
    mono_candidates += [
      "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
      "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
      "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
      "/usr/share/fonts/dejavu/DejaVuSansMono.ttf",
      "/usr/share/fonts/truetype/ubuntu/UbuntuMono-R.ttf",
      "/System/Library/Fonts/SFNSMono.ttf",
    ]
  {% end %}
  mono = Egui::Driver::Sokol.fonts_from_system(mono_candidates)
  Egui::Driver::Sokol.register_font("monospace", mono) if mono
end

pick_fonts

# The README rides inside the binary: `read_file` inlines the file at
# compile time, so the app never reads it from disk at runtime.
README_MD = {{ read_file(__DIR__ + "/../README.md") }}

class MarkdownApp < Egui::App
  def update(ctx : Egui::Context) : Nil
    ctx.routes do |r|
      r.page "root/root" do
        ctx.central_panel do |ui|
          Egui::ScrollArea.new.show(ui) do |scroll|
            scroll.markdown(README_MD, base_dir: REPO_ROOT)
          end
        end
      end
    end
  end
end

app = MarkdownApp.new
app.theme = Egui::Theme.light # a markdown reader reads best light
Egui.run(app, title: "egui-cr — markdown",
  inspector: :hidden)
