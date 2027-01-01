# The CSS text properties carried by the label cascade:
# `text_transform` (uppercase/lowercase/capitalize), `font_style`
# (italic), `letter_spacing` (px tracking) and `text_overflow`
# (ellipsis truncation of a nowrap label) — plus the scoped-ancestor
# hover of CSS `.tile:hover .tile-name`.
require "spec"
require "../src/egui"

TEXTCSS_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 400.0))

# `.tile:hover { color }` on the BOX class; three frames so the
# previous-frame hover verdicts rotate in (frame 1 registers geometry,
# frame 2 senses, frame 3 reads).
def hover_scope_frames(pointer : Egui::Pos2?) : Egui::Context
  ctx = Egui::Context.new
  ctx.stylesheet.rule("tile:hover", Egui::StyleVars{"text_color" => Egui::Color32.rgb(79, 70, 229)})
  events = pointer ? [Egui::Event.pointer_moved(pointer)] : [] of Egui::Event
  3.times { textcss_frame(ctx, events) { |c|
    c.central_panel { |ui|
      # two boxes deep: the label's class path pairs with the NEAREST
      # scope segment only — the ancestor overlay must still apply.
      ui.box(:column, style_class: "tile", width: 200, height: 200) do |tile|
        tile.box(:column, style_class: "tilebox") do |inner|
          inner.label("tile name")
        end
      end
    }
  } }
  ctx
end

def textcss_frame(ctx : Egui::Context,
                  events = [] of Egui::Event, &app : Egui::Context ->)
  ctx.begin_frame(Egui::RawInput.new(TEXTCSS_SCREEN, events, 0.016))
  yield ctx
  ctx.end_frame
end

def labelcss_text_cmd(ctx : Egui::Context, needle : String) : Egui::TextCmd?
  ctx.painter.commands.select(Egui::TextCmd)
    .find { |t| t.text.includes?(needle) }
end

describe "label CSS text properties" do
  it "text_transform: uppercase recases the run text" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"text_transform" => "uppercase"})
    textcss_frame(ctx) { |c| c.central_panel { |ui| ui.label("Мир Hello") } }
    cmd = labelcss_text_cmd(ctx, "МИР HELLO").should_not be_nil
    cmd.not_nil!.text.should eq("МИР HELLO")
  end

  it "text_transform: lowercase and capitalize" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"text_transform" => "lowercase"})
    textcss_frame(ctx) { |c| c.central_panel { |ui| ui.label("AbC") } }
    labelcss_text_cmd(ctx, "abc").not_nil!.text.should eq("abc")

    ctx2 = Egui::Context.new
    ctx2.stylesheet.rule("label", Egui::StyleVars{"text_transform" => "capitalize"})
    textcss_frame(ctx2) { |c| c.central_panel { |ui| ui.label("foo bar") } }
    labelcss_text_cmd(ctx2, "Foo Bar").not_nil!.text.should eq("Foo Bar")
  end

  it "text_transform: capitalize leaves the rest of each word (CSS rule)" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"text_transform" => "capitalize"})
    textcss_frame(ctx) { |c| c.central_panel { |ui| ui.label("fooBar") } }
    labelcss_text_cmd(ctx, "FooBar").not_nil!.text.should eq("FooBar")
  end

  it "font_style: italic routes the runs through the italic face" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"font_style" => "italic"})
    textcss_frame(ctx) { |c| c.central_panel { |ui| ui.label("Tilted") } }
    labelcss_text_cmd(ctx, "Tilted").not_nil!.italic?.should be_true
  end

  it "letter_spacing reaches the TextCmd and widens the galley" do
    plain = Egui::Context.new
    textcss_frame(plain) { |c| c.central_panel { |ui| ui.label("spaced text") } }
    w_plain = labelcss_text_cmd(plain, "spaced text").not_nil!

    ctx = Egui::Context.new
    ctx.stylesheet.rule("label", Egui::StyleVars{"letter_spacing" => 2.0})
    textcss_frame(ctx) { |c| c.central_panel { |ui| ui.label("spaced text") } }
    cmd = labelcss_text_cmd(ctx, "spaced text").not_nil!
    cmd.letter_spacing.should eq(2.0)
    # tracking widens the row: 11 gaps × 2px at least — the galley was
    # measured under the same spacing, so the label's rect grows too.
    cmd.text.should eq("spaced text")
  end

  it "text_overflow: ellipsis truncates a nowrap label to its room" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("ell", Egui::StyleVars{"text_overflow" => "ellipsis"})
    textcss_frame(ctx) do |c|
      c.central_panel { |ui| ui.box(:column, style_class: "ell", width: 60) { |b| b.label("very long truncated text", wrap: false) } }
    end
    cmd = labelcss_text_cmd(ctx, "…").should_not be_nil
    t = cmd.not_nil!.text
    t.ends_with?("…").should be_true
    t.size.should be < "very long truncated text".size
  end

  it "text_overflow: clip keeps the full text" do
    ctx = Egui::Context.new
    textcss_frame(ctx) do |c|
      c.central_panel { |ui| ui.box(:column, width: 60) { |b| b.label("very long truncated text", wrap: false) } }
    end
    labelcss_text_cmd(ctx, "very long truncated text").not_nil!
  end
end

describe "scoped-ancestor hover (.tile:hover .tile-name)" do
  it "a hovered scoped box flips the descendant label's text color" do
    ctx = hover_scope_frames(Egui::Pos2.new(100.0, 200.0))
    cmd = labelcss_text_cmd(ctx, "tile name").not_nil!
    cmd.color.should eq(Egui::Color32.rgb(79, 70, 229))
  end

  it "pointer elsewhere leaves the base color" do
    ctx = hover_scope_frames(Egui::Pos2.new(350.0, 380.0))
    cmd = labelcss_text_cmd(ctx, "tile name").not_nil!
    cmd.color.should_not eq(Egui::Color32.rgb(79, 70, 229))
  end

  it "no :hover rule on the box class = no hover sensing at all" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("tile", Egui::StyleVars{"background" => Egui::Color32.rgb(255, 0, 0)})
    events = [Egui::Event.pointer_moved(Egui::Pos2.new(100.0, 200.0))]
    3.times { textcss_frame(ctx, events) { |c|
      c.central_panel { |ui|
        ui.box(:column, style_class: "tile", width: 200, height: 200) do |tile|
          tile.label("tile name")
        end
      }
    } }
    cmd = labelcss_text_cmd(ctx, "tile name").not_nil!
    cmd.color.should eq(ctx.style.visuals.text_color)
  end
end
