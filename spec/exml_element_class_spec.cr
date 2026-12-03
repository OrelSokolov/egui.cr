# HTML `class=` на `<button>`/`<label>` (element_class): правило с
# именем класса — последний, самый специфичный слой каскада виджета,
# поверх базового «button»/«label» и скоупа предка. HTML-паритет:
# без боксов-обёрток ради стилизации одной кнопки.

require "spec"
require "../src/egui"

ELCLASS_MARKUP = <<-XML
  <exml>
    <page id="root/root">
      <box class="zone">
        <button class="buy" text="Купить"/>
        <button class="ghost" text="Отмена"/>
        <label class="big" text="Заголовок"/>
      </box>
    </page>
  </exml>
XML

describe "exml element class" do
  it "a button's own class rule beats the base and the scope" do
    ctx = Egui::Context.new
    sheet = ctx.stylesheet
    sheet.rule("buy", Egui::StyleVars{
      "background" => Egui::Color32.rgb(245, 137, 31),
    })
    sheet.rule("zone.button", Egui::StyleVars{
      "background" => Egui::Color32.rgb(9, 9, 9),
    })
    sheet.rule("ghost", Egui::StyleVars{
      "background" => Egui::Color32.rgb(1, 2, 3),
    })
    rt = Egui::Exml::Runtime.new
    r = Egui::Exml::Renderer.new
    doc = Egui::Exml::Document.parse(ELCLASS_MARKUP)

    # фильтруем команды кнопок по заливкам правил
    seen = [] of Egui::Color32
    2.times do
      screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
        Egui::Vec2.new(400.0, 300.0))
      ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
      r.render_routes(ctx, doc, rt)
      ctx.end_frame
    end
    ctx.painter.commands.select(Egui::RectCmd).each do |c|
      if (f = c.fill) && f.a == 255
        seen << f
      end
    end
    # «buy» перекрыл и базу, и zone.button; «ghost» — свой цвет
    seen.should contain(Egui::Color32.rgb(245, 137, 31))
    seen.should contain(Egui::Color32.rgb(1, 2, 3))
    seen.should_not contain(Egui::Color32.rgb(9, 9, 9))
  end

  it "a label's own class styles the text (font size)" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("big", Egui::StyleVars{
      "font_size" => 40.0,
      "text_color" => Egui::Color32.rgb(255, 0, 255),
    })
    rt = Egui::Exml::Runtime.new
    r = Egui::Exml::Renderer.new
    doc = Egui::Exml::Document.parse(ELCLASS_MARKUP)
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(400.0, 300.0))
    ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
    r.render_routes(ctx, doc, rt)
    ctx.end_frame
    text = ctx.painter.commands.select(Egui::TextCmd)
      .find { |t| t.text == "Заголовок" }.not_nil!
    text.size.should eq(40.0)
  end
end
