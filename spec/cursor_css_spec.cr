# CSS `cursor` (HTML 1:1): a box with the class cursor flips the OS
# pointer icon while hovered — `.iconbtn { cursor: pointer }`.
#
# ВАЖНО: указатель ставим в КОНТЕНТ-зоне окна (y≈200), не в шапке —
# caption-бар окна регистрирует Sense.click (window_frame.cr#handle_drag),
# и ховер над ним сам ставит Pointer через interact_cursor по умолчанию.
require "spec"
require "../src/egui"

CURSOR_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

def cursor_frame(pointer : Egui::Pos2?, cursor_var : String) : Egui::Context
  ctx = Egui::Context.new
  ctx.stylesheet.rule("hoverable", Egui::StyleVars{"cursor" => cursor_var})
  events = pointer ? [Egui::Event.pointer_moved(pointer)] : [] of Egui::Event
  ctx.begin_frame(Egui::RawInput.new(CURSOR_SCREEN, events, 0.016))
  ctx.window("w") do |ui|
    # высокий бокс: пустой коллапсируется, ховеру не по чему попадать
    ui.box(:column, style_class: "hoverable", width: 200, height: 400) do |b|
      b.label("hover me")
    end
  end
  ctx.end_frame
  ctx
end

describe "ui.box CSS cursor" do
  it "a class cursor sets the pointer icon while hovered" do
    ctx = cursor_frame(Egui::Pos2.new(100.0, 200.0), "pointer")
    ctx.cursor_icon.should eq(Egui::CursorIcon::Pointer)
  end

  it "no pointer over the box leaves the default icon" do
    ctx = cursor_frame(nil, "pointer")
    ctx.cursor_icon.should eq(Egui::CursorIcon::Default)
  end

  it "an unknown cursor keyword degrades to the platform default" do
    ctx = cursor_frame(Egui::Pos2.new(100.0, 200.0), "bogus")
    ctx.cursor_icon.should eq(Egui::CursorIcon::Default)
  end
end
