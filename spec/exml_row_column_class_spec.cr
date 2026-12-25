# HTML-паритет row/column: элемент С классом — настоящий CSS-бокс
# (div): background/padding/rounding из class-цепочки ecss работают,
# паддинг сдвигает контент, <row> горизонтален, <column> вертикален.
# Голые row/column остаются прозрачными pass-through (группировка).
# Регресс FastDrawCast: карточки `<column class="card">` не красили
# фон — текст лежал прямо на странице.

require "spec"
require "../src/egui"

RC_MARKUP = <<-XML
  <exml>
    <page id="root/root">
      <column class="card">
        <label text="Alpha"/>
      </column>
      <row class="strip">
        <label text="Left"/>
        <label text="Right"/>
      </row>
      <column>
        <label text="Plain"/>
      </column>
    </page>
  </exml>
XML

private def rc_frame(markup : String, rules : Array(Tuple(String, Egui::StyleVars)))
  ctx = Egui::Context.new
  rules.each { |(name, vars)| ctx.stylesheet.rule(name, vars) }
  rt = Egui::Exml::Runtime.new
  r = Egui::Exml::Renderer.new
  doc = Egui::Exml::Document.parse(markup)
  2.times do
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(400.0, 300.0))
    ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
    r.render_routes(ctx, doc, rt)
    ctx.end_frame
  end
  {ctx, rt}
end

RC_CARD = Egui::Color32.rgb(200, 60, 10)
RC_STRIP = Egui::Color32.rgb(10, 200, 60)

describe "exml row/column с классом — HTML-бокс" do

  it "column с классом красит фон и паддит контент" do
    ctx, _ = rc_frame(RC_MARKUP, [
      {"card", Egui::StyleVars{
        "background" => RC_CARD,
        "padding"    => 20.0,
        "rounding"   => 12.0,
      }},
    ])
    rects = ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == RC_CARD }
    rects.should_not be_empty
    card = rects.first.rect
    card.width.should be > 50

    text = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "Alpha" }.not_nil!
    # контент внутри паддинга карточки
    (text.pos.x - card.min.x).should be >= 15
    (text.pos.y - card.min.y).should be >= 15
  end

  it "row с классом красит фон, дети в одну строку" do
    ctx, _ = rc_frame(RC_MARKUP, [
      {"strip", Egui::StyleVars{
        "background" => RC_STRIP,
        "padding"    => 8.0,
      }},
    ])
    ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == RC_STRIP }.should_not be_empty

    texts = ctx.painter.commands.select(Egui::TextCmd)
    left = texts.find { |t| t.text == "Left" }.not_nil!
    right = texts.find { |t| t.text == "Right" }.not_nil!
    # <row> горизонтален: дети на одной строке, слева направо
    right.pos.x.should be > left.pos.x
    (right.pos.y - left.pos.y).abs.should be < 2
  end

  it "голая column остаётся прозрачной (без сдвига паддингом)" do
    ctx, _ = rc_frame(RC_MARKUP, [
      {"card", Egui::StyleVars{
        "background" => RC_CARD,
        "padding"    => 20.0,
      }},
    ])
    texts = ctx.painter.commands.select(Egui::TextCmd)
    alpha = texts.find { |t| t.text == "Alpha" }.not_nil!
    plain = texts.find { |t| t.text == "Plain" }.not_nil!
    # оба начинаются у левого края потока, но Alpha утоплена на
    # паддинг карточки, Plain — нет (pass-through, class нет)
    (alpha.pos.x - plain.pos.x).should be >= 15
  end
end
