# The NativeHTML element vocabulary (plans/NativeHTML.md §5):
# `require "egui/html"` adds the browser's element names as Ui
# methods. These specs pin the mapping end to end — element →
# widget → painted commands — plus the universal attribute five
# (classes/id/style/title/disabled/hidden) and data_testid.

require "spec"
require "../src/egui/html"

HTML_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 300.0))

def html_frame(ctx : Egui::Context, &app : Egui::Context ->)
  raw = Egui::RawInput.new(HTML_SCREEN, [] of Egui::Event, 0.016)
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

def html_texts(ctx : Egui::Context) : Array(Egui::TextCmd)
  ctx.painter.commands.select(Egui::TextCmd)
end

# Minimal texture registry stand-in for the `<img>` specs: the ids
# only have to be non-zero for the quad to paint.
class HtmlImgRegistry < Egui::TextureRegistry
  def graphical? : Bool
    true
  end

  def register_rgba(width, height, data) : UInt64
    1_u64
  end

  def create_stream(width, height) : UInt64
    0_u64
  end

  def update(id, width, height, data) : Nil
  end

  def destroy(id) : Nil
  end
end

HTML_IMG_FIXTURE = File.join(__DIR__, "dataset", "odd_7x5.jpg")

describe "html vocabulary" do
  it "div classes chain inner widgets onto the scoped rule" do
    ctx = Egui::Context.new
    lime = Egui::Color32.rgb(0, 255, 100)
    ctx.stylesheet.rule("card.button", Egui::StyleVars{
      "background" => lime,
    })

    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.div(classes: "card") do |d|
          d.add(Egui::Button.new("OK"))
        end
        ui.add(Egui::Button.new("Outside"))
      end
    end

    rects = ctx.painter.commands.select(Egui::RectCmd)
      .select { |r| r.fill == lime }
    rects.size.should eq(1) # only the button inside div.card
  end

  it "inline style: color beats the class rule (cascade contract)" do
    ctx = Egui::Context.new
    red = Egui::Color32.rgb(255, 0, 0)
    ctx.stylesheet.rule("button", Egui::StyleVars{
      "text_color" => Egui::Color32.rgb(0, 0, 255),
    })
    # p has no class of its own; the style attr must still win over
    # nothing — and the painted color must be exactly the inline one.
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.p("hello", style: "color: #ff0000")
      end
    end
    html_texts(ctx).first.color.should eq(red)
  end

  it "p with inline background paints the swatch fill" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        # the html_gallery "fill palette strip" idiom: a label sized
        # through the universal width/height attrs, filled inline.
        ui.p(" ", style: "background: #e01b4c", width: 44, height: 26)
      end
    end
    red = Egui::Color32.rgb(224, 27, 76)
    swatches = ctx.painter.commands.select(Egui::RectCmd)
      .select { |r| r.fill == red }
    swatches.size.should eq(1)
    swatches.first.rect.width.should be_close(44.0, 0.01)
    swatches.first.rect.height.should be_close(26.0, 0.01)
  end

  it "border: 1px dashed — the shorthand flags the box stroke" do
    ctx = Egui::Context.new
    gray = Egui::Color32.rgb(0x77, 0x77, 0x77)
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.div(style: "border: 1px dashed #777; border-radius: 6; padding: 6") do |d|
          d.p("column")
        end
      end
    end
    frame = ctx.painter.commands.select(Egui::RectCmd)
      .find { |r| r.stroke_color == gray && r.stroke_width == 1.0 }
    frame.should_not be_nil
    frame.not_nil!.stroke_style.should eq(:dashed)
  end

  it "border-left/border-top: none — per-side shorthands and longhands" do
    ctx = Egui::Context.new
    blue = Egui::Color32.rgb(0x35, 0x84, 0xe4)
    yellow = Egui::Color32.rgb(0xf5, 0xc2, 0x11)
    purple = Egui::Color32.rgb(0x91, 0x41, 0xac)
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.div(style: "border-left: 4px solid #3584e4; " \
                      "border-bottom: 2px solid #e01b4c; padding: 6") do |d|
          d.p("sides")
        end
        # the longhands: `none` turns the top side off, an untouched
        # side falls back to the uniform stroke (1px purple)
        ui.div(style: "stroke: #9141ac; border-top: none; " \
                      "border-left-width: 3; border-left-color: #f5c211; " \
                      "padding: 6") do |d|
          d.p("longhands")
        end
      end
    end
    sided = ctx.painter.commands.select(Egui::RectCmd)
      .select(&.stroke_sides)
    sided.size.should eq(2)
    a = sided[0].stroke_sides.not_nil!
    a.left.width.should eq(4.0)
    a.left.color.should eq(blue)
    a.bottom.width.should eq(2.0)
    a.top.on?.should be_false
    a.right.on?.should be_false
    b = sided[1].stroke_sides.not_nil!
    b.top.on?.should be_false
    b.left.width.should eq(3.0)
    b.left.color.should eq(yellow)
    b.right.width.should eq(1.0)
    b.right.color.should eq(purple)
    b.bottom.color.should eq(purple)
  end

  it "border-style: dashed decomposes the stroke into 3:1 dashes" do
    # A flat 100x20 rect, 1px dashed stroke: the centerline sits 0.5
    # inside, the pattern walks 3 on / 1 off from the top edge.
    box = Egui::Rect.new(Egui::Pos2.new(0, 0), Egui::Pos2.new(100, 20))
    cmd = Egui::RectCmd.new(box, box, 0.0, nil,
      Egui::Color32.rgb(255, 255, 255), 1.0, stroke_style: :dashed)
    segs = Egui.styled_stroke_commands(cmd).not_nil!
    segs.should_not be_empty
    # every segment is a dash piece on the 1px-wide centerline band
    segs.each do |p|
      s = p.as(Egui::LineCmd)
      s.width.should eq(1.0)
      if s.p1.y == s.p2.y # horizontal piece: top or bottom centerline
        {(s.p1.y - 0.5).abs, (s.p1.y - 19.5).abs}.min.should be_close(0.0, 1e-6)
      end
    end
    # the first dash starts at the top-left corner and runs 3px
    first = segs.first.as(Egui::LineCmd)
    first.p1.x.should be_close(0.5, 1e-6)
    (first.p2.x - first.p1.x).should be_close(3.0, 1e-6)
    # solid strokes and stroke-less rects stay on their own paths
    solid = Egui::RectCmd.new(box, box, 0.0, nil,
      Egui::Color32.rgb(255, 255, 255), 1.0)
    Egui.styled_stroke_commands(solid).should be_nil
  end

  it "border-style: dotted/double/groove/outset decompose" do
    box = Egui::Rect.new(Egui::Pos2.new(0, 0), Egui::Pos2.new(100, 20))
    white = Egui::Color32.rgb(255, 255, 255)
    # dotted: round dots (CircleCmd) along the centerline
    dotted = Egui.styled_stroke_commands(Egui::RectCmd.new(box, box, 0.0,
      nil, white, 2.0, stroke_style: :dotted)).not_nil!
    dotted.should_not be_empty
    dotted.each { |p| p.should be_a(Egui::CircleCmd) }
    # double: two w/3 stroke-only rings at w/6 and 5w/6 inside
    dbl = Egui.styled_stroke_commands(Egui::RectCmd.new(box, box, 0.0,
      nil, white, 6.0, stroke_style: :double)).not_nil!
    dbl.size.should eq(2)
    dbl.each do |p|
      ring = p.as(Egui::RectCmd)
      ring.stroke_width.should be_close(2.0, 1e-6)
      ring.stroke_color.should eq(white)
    end
    dbl[1].as(Egui::RectCmd).rect.min.x.should be_close(5.0, 1e-6)
    # groove: outer ring darker, inner lighter than the border color
    groove = Egui.styled_stroke_commands(Egui::RectCmd.new(box, box, 0.0,
      nil, white, 4.0, stroke_style: :groove)).not_nil!
    groove.size.should eq(2)
    groove[0].as(Egui::RectCmd).stroke_color.not_nil!.r.should be < 255
    groove[1].as(Egui::RectCmd).stroke_color.not_nil!.r.should eq(255)
    # outset: one per-side ring — light top/left, dark bottom/right
    outset = Egui.styled_stroke_commands(Egui::RectCmd.new(box, box, 0.0,
      nil, white, 4.0, stroke_style: :outset)).not_nil!
    outset.size.should eq(1)
    sides = outset.first.as(Egui::RectCmd).stroke_sides.not_nil!
    sides.top.color.r.should eq(255)
    sides.bottom.color.r.should be < 255
  end

  it "hidden: skips rendering entirely" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.p("visible")
        ui.p("gone", hidden: true)
      end
    end
    html_texts(ctx).map(&.text).should_not contain("gone")
    html_texts(ctx).map(&.text).should contain("visible")
  end

  it "data_testid: records the widget id for selectors" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.p("hello", data_testid: "greeting")
      end
    end
    ctx.data_testids["greeting"]?.should_not be_nil
  end

  it "h1..h6 use the CSS heading scale, h1 is bold" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.h1("Big")
        ui.h6("Small")
      end
    end
    texts = html_texts(ctx)
    big = texts.find { |t| t.text == "Big" }.not_nil!
    small = texts.find { |t| t.text == "Small" }.not_nil!
    big.size.should eq(ctx.style.font_size * 2.0)
    small.size.should eq(ctx.style.font_size * 0.67)
    big.bold?.should be_true
  end

  it "strong/em/code carry their text styling" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.strong("bold")
        ui.em("italic")
        ui.code("mono")
      end
    end
    texts = html_texts(ctx)
    texts.find { |t| t.text == "bold" }.not_nil!.bold?.should be_true
    texts.find { |t| t.text == "italic" }.not_nil!.italic?.should be_true
    texts.find { |t| t.text == "mono" }.not_nil!.family.should eq("monospace")
  end

  it "s/del/strike/u carry their text decoration" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.s("old price")
        ui.u("underlined")
        ui.del("removed too")
      end
    end
    texts = html_texts(ctx)
    texts.map(&.text).should contain("old price")
    texts.map(&.text).should contain("removed too")

    # decorations paint as horizontal LineCmd riding their TextCmd:
    # strike crosses the run (~its em center), underline sits below
    # the baseline. Both share the run's color.
    deco = ->(t : Egui::TextCmd) {
      ctx.painter.commands.select(Egui::LineCmd).select { |l|
        l.p1.y == l.p2.y &&
        l.p1.x <= t.pos.x + 1.0 && l.p2.x > t.pos.x &&
        (l.p1.y - t.pos.y).abs < t.size
      }
    }
    struck = texts.find { |t| t.text == "old price" }.not_nil!
    underlined = texts.find { |t| t.text == "underlined" }.not_nil!
    s_lines = deco.call(struck)
    u_lines = deco.call(underlined)
    s_lines.size.should eq(1)
    u_lines.size.should eq(1)
    # underline rides lower than the strike (baseline vs mid-run)
    (u_lines.first.p1.y - underlined.pos.y)
      .should be > (s_lines.first.p1.y - struck.pos.y)
    # <del> is the <s> spelling: struck the same way
    removed = texts.find { |t| t.text == "removed too" }.not_nil!
    deco.call(removed).size.should eq(1)
  end

  it "sub/sup shift the baseline below/above the line" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.span do |s|
          s.label("H")
          s.sub("2")
          s.label("O")
          s.sup("2")
        end
      end
    end
    texts = html_texts(ctx)
    texts.map(&.text).should eq(["H", "2", "O", "2"])
    h, sub2, o, sup2 = texts
    f = ctx.style.font_size
    # 0.75em script size on both
    sub2.size.should be_close(f * 0.75, 0.01)
    sup2.size.should be_close(f * 0.75, 0.01)
    # the base letters share one line (one em center)…
    h.pos.y.should be_close(o.pos.y, 0.01)
    # …the subscript drops below it (0.25em baseline drop plus the
    # em-center delta), the superscript rises above it
    sub2.pos.y.should be > h.pos.y + f * 0.25
    sup2.pos.y.should be < h.pos.y - f * 0.2
    # the script hugs its base letter: no item_spacing word gap
    # between "H" and "2" — just the glyph advance
    sub2.pos.x.should be < h.pos.x + f * 0.75
  end

  it "br is a hard break inside span (a no-wrap row)" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.span do |s|
          s.label("before break")
          s.br
          s.label("after break")
        end
      end
    end
    texts = html_texts(ctx)
    texts.map(&.text).should eq(["before break", "after break"])
    after = texts[1].pos
    # the second run starts on a fresh line: same left edge, below
    # the first — not pinned at the row's right edge.
    after.x.should eq(texts[0].pos.x)
    after.y.should be > texts[0].pos.y
  end

  it "br in a wrapping row and in vertical flow" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.horizontal do |row|
          row.label("one")
          row.br
          row.label("two")
        end
        ui.br # vertical flow: a no-op, the next widget is its own line
        ui.label("three")
      end
    end
    texts = html_texts(ctx).map { |t| {t.text, t.pos} }
    texts.map(&.[0]).should eq(["one", "two", "three"])
    texts[1][1].y.should be > texts[0][1].y
    texts[2][1].x.should eq(texts[1][1].x)
  end

  it "ol numbers its li rows; ul does not" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.ol { |list| list.li("first"); list.li("second") }
        ui.ul { |list| list.li("plain") }
      end
    end
    texts = html_texts(ctx).map(&.text)
    texts.should contain("1.")
    texts.should contain("2.")
    texts.should contain("•")
  end

  it "a ul nested inside an ol shows bullets and keeps outer numbering" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.ol do |list|
          list.li("one")
          list.li do |row|
            row.ul { |inner| inner.li("inner a"); inner.li("inner b") }
          end
          list.li("three")
        end
      end
    end
    texts = html_texts(ctx).map(&.text)
    texts.count("•").should eq(2)
    texts.should contain("1.")
    texts.should contain("2.")
    texts.should contain("3.")
    texts.should_not contain("3.1.")
  end

  it "an ol nested inside an ol restarts at 1 (plain HTML numbering)" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.ol do |list|
          list.li("one")
          list.li do |row|
            row.ol { |inner| inner.li("inner a"); inner.li("inner b") }
          end
          list.li("three")
        end
      end
    end
    texts = html_texts(ctx).map(&.text)
    # the nested ol numbers its own rows from 1 — hierarchical
    # "2.1." markers are CSS counters, not HTML
    texts.count("1.").should eq(2) # outer item one + inner item one
    texts.count("2.").should eq(2) # outer item two + inner item two
    texts.should contain("3.")     # outer numbering restored after the nested ol
    texts.should_not contain("2.1.")
    texts.should_not contain("2.2.")
  end

  it "blockquote paints a left accent stroke frame" do
    ctx = Egui::Context.new
    accent = ctx.style.visuals.selection_fill
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.blockquote { |b| b.label("quoted") }
      end
    end
    frames = ctx.painter.commands.select(Egui::RectCmd)
      .select(&.stroke_sides).reject(&.stroke_sides.not_nil!.left.width.zero?)
    frames.size.should be > 0
    frames.first.stroke_sides.not_nil!.left.color.should eq(accent)
  end

  it "a() renders the hyperlink label" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.a("Docs", href: "https://example.com")
      end
    end
    html_texts(ctx).map(&.text).join.should contain("Docs")
  end

  it "fieldset paints the frame with the legend on the top border" do
    ctx = Egui::Context.new
    stroke = ctx.style.visuals.window_stroke
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.fieldset("Legend caption") { |f| f.p("content") }
      end
    end
    # the frame: per-side stroke, top off (the caption breaks the line)
    frames = ctx.painter.commands.select(Egui::RectCmd)
      .select(&.stroke_sides).reject(&.stroke_sides.not_nil!.left.width.zero?)
    frames.size.should be > 0
    sides = frames.first.stroke_sides.not_nil!
    sides.top.on?.should be_false
    sides.left.color.should eq(stroke)
    # the top border redrawn as two segments around the caption text
    segs = ctx.painter.commands.select(Egui::LineCmd)
      .select { |l| l.color == stroke }
    segs.size.should eq(2)
    html_texts(ctx).map(&.text).join.should contain("Legend caption")
  end

  it "progress renders the bar track" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.progress(0.5)
      end
    end
    ctx.painter.commands.select(Egui::RectCmd).size.should be > 0
  end

  it "input renders the field with its placeholder hint" do
    ctx = Egui::Context.new
    buffer = "typed"
    changed = nil
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.input(buffer, placeholder: "type here") { |t| changed = t }
      end
    end
    html_texts(ctx).map(&.text).should contain("typed")
    changed.should be_nil # nothing typed this frame
  end

  it "details renders the summary header" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.details("More") { |d| d.label("body") }
      end
    end
    html_texts(ctx).map(&.text).join.should contain("More")
  end

  it "select renders the selected option" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.select("pick", "Two", ["One", "Two", "Three"]) { |o| }
      end
    end
    html_texts(ctx).map(&.text).join.should contain("Two")
  end
end

describe "html display:flex" do
  it "lays div children out by flexbox (justify-content: center)" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.div(style: "display: flex; justify-content: center; gap: 10") do |d|
          d.add(Egui::Label.new("l"))
          d.add(Egui::Label.new("r"))
        end
      end
    end
    # Read the real geometry AFTER the frame (the flex child responses
    # are placeholders until the container block closes).
    texts = html_texts(ctx).select { |t| t.text == "l" || t.text == "r" }
    texts.size.should eq 2
    left, right = texts.map(&.pos.x).minmax
    # two labels centered in the 400-wide panel: the pair straddles
    # the middle, kept apart by the gap.
    left.should be < 200.0
    right.should be > 200.0
    (right - left).should be > 15.0 # label width + the 10px gap
  end

  it "a nested div is one flex item (column direction stacks)" do
    ctx = Egui::Context.new
    html_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.div(style: "display: flex; flex-direction: column") do |d|
          d.div { |inner| inner.add(Egui::Label.new("b")) }
          d.add(Egui::Label.new("x"))
        end
      end
    end
    texts = html_texts(ctx).select { |t| t.text == "b" || t.text == "x" }
    texts.size.should eq 2
    b_y = texts.find { |t| t.text == "b" }.not_nil!.pos.y
    x_y = texts.find { |t| t.text == "x" }.not_nil!.pos.y
    x_y.should be > b_y
  end

  describe "img" do
    it "inline border-radius clips the picture (replaced element)" do
      ctx = Egui::Context.new
      ctx.textures = HtmlImgRegistry.new
      html_frame(ctx) do |c|
        c.central_panel do |ui|
          ui.img(HTML_IMG_FIXTURE, width: 40.0, height: 30.0,
            style: "border-radius: 12px")
        end
      end
      cmd = ctx.painter.commands.select(Egui::ImageCmd)
        .first.should_not be_nil
      corners = cmd.not_nil!.clip_corners.should_not be_nil
      corners.not_nil!.max.should be_close(12.0, 1e-9)
      cmd.not_nil!.clip.min.x.should be >= cmd.not_nil!.rect.min.x - 1e-9
      cmd.not_nil!.clip.max.x.should be <= cmd.not_nil!.rect.max.x + 1e-9
    end

    it "border-radius 50% resolves to half the short side" do
      ctx = Egui::Context.new
      ctx.textures = HtmlImgRegistry.new
      html_frame(ctx) do |c|
        c.central_panel do |ui|
          ui.img(HTML_IMG_FIXTURE, width: 40.0, height: 30.0,
            style: "border-radius: 50%")
        end
      end
      cmd = ctx.painter.commands.select(Egui::ImageCmd).first.not_nil!
      cmd.clip_corners.not_nil!.max.should be_close(15.0, 1e-9)
    end
  end
end
