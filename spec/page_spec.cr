# Page specs: the full-window page container (Win11 Notepad
# settings-page idiom) — it claims the whole remainder below the
# caption, covers everything else, draws the header (round back
# button + title) without a stroked frame, and fires on_back on
# click. Navigation stays the app's business — the page renders
# whatever it is asked for.

require "spec"
require "../src/egui"

PAGE_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

def page_frame(ctx : Egui::Context, events : Array(Egui::Event),
               time : Float64, chrome : Bool = false,
               on_back : (-> Nil)? = nil,
               &content : Egui::Ui ->) : Egui::Rect
  raw = Egui::RawInput.new(PAGE_SCREEN, events, time)
  ctx.begin_frame(raw)
  if chrome
    Egui::WindowFrame.show(ctx, "t", Egui::WindowFrame::Style::Windows)
  end
  rect = ctx.page("p", title: "Settings", on_back: on_back) do |ui|
    content.call(ui)
  end
  ctx.end_frame
  rect
end

describe Egui::Page do
  it "claims the whole remainder — all of it without chrome, below the caption with chrome" do
    ctx = Egui::Context.new
    rect = page_frame(ctx, [] of Egui::Event, 0.016) { |ui| }
    rect.top.should eq(0.0)
    rect.size.should eq(PAGE_SCREEN.size)

    ctx2 = Egui::Context.new
    rect2 = page_frame(ctx2, [] of Egui::Event, 0.032, chrome: true) { |ui| }
    rect2.top.should eq(Egui::WindowFrame::Windows::CAPTION_H)
    rect2.height.should eq(600.0 - Egui::WindowFrame::Windows::CAPTION_H)
  end

  it "paints an opaque stroke-free surface and bites the remainder" do
    ctx = Egui::Context.new
    rect = page_frame(ctx, [] of Egui::Event, 0.016) { |ui| }
    surface = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == ctx.style.visuals.panel_fill }
    surface.should_not be_nil
    surface.not_nil!.rect.size.should eq(PAGE_SCREEN.size)
    surface.not_nil!.stroke_color.should be_nil

    # everything after the page gets an empty remainder
    ctx.available_rect.height.should be <= 0.0
  end

  it "the back button fires on_back exactly once on click" do
    fired = 0
    back = -> { fired += 1; nil }
    ctx = Egui::Context.new
    page_frame(ctx, [] of Egui::Event, 0.016, on_back: back) { |ui| }

    # the round button: 8pt inset, 32pt box, centered in the 44pt header
    pos = Egui::Pos2.new(
      Egui::Page::BACK_PAD + Egui::Page::BACK_D / 2.0,
      Egui::Page::HEADER_H / 2.0)
    page_frame(ctx, [Egui::Event.pointer_pressed(pos)], 0.032,
      on_back: back) { |ui| }
    page_frame(ctx, [Egui::Event.pointer_released(pos)], 0.048,
      on_back: back) { |ui| }
    fired.should eq(1)
  end

  it "the mouse X1 (back) side button fires on_back wherever it lands" do
    fired = 0
    back = -> { fired += 1; nil }
    ctx = Egui::Context.new
    page_frame(ctx, [] of Egui::Event, 0.016, on_back: back) { |ui| }

    # A press anywhere in the window — the middle of the page content,
    # not the header button. Fired on the press, once; the release is
    # a no-op.
    anywhere = Egui::Pos2.new(400.0, 300.0)
    page_frame(ctx,
      [Egui::Event.pointer_pressed(anywhere, :extra1),
       Egui::Event.pointer_released(anywhere, :extra1)], 0.032,
      on_back: back) { |ui| }
    page_frame(ctx, [] of Egui::Event, 0.048, on_back: back) { |ui| }
    fired.should eq(1)
  end

  it "content runs below the header; no header without title/on_back" do
    ctx = Egui::Context.new
    cursor_y = 0.0
    page_frame(ctx, [] of Egui::Event, 0.016) do |ui|
      cursor_y = ui.cursor.y
    end
    cursor_y.should be >= Egui::Page::HEADER_H

    ctx2 = Egui::Context.new
    cursor_y2 = 0.0
    raw = Egui::RawInput.new(PAGE_SCREEN, [] of Egui::Event, 0.032)
    ctx2.begin_frame(raw)
    ctx2.page("bare") { |ui| cursor_y2 = ui.cursor.y }
    ctx2.end_frame
    cursor_y2.should be < Egui::Page::HEADER_H
  end

  it "claims the content area — ctx-level panels in the block lay out below the header" do
    ctx = Egui::Context.new
    claimed = side = central = Egui::Rect.zero
    page_frame(ctx, [] of Egui::Event, 0.016) do |ui|
      claimed = ctx.available_rect.dup
      side = ctx.side_panel(:left, "s", width: 100.0) { |pui| pui.label("side") }
      central = ctx.central_panel { |cui| cui.label("center") }
    end
    # The claim is the content area: below the 44pt header, full width.
    claimed.top.should eq(Egui::Page::HEADER_H)
    claimed.width.should eq(PAGE_SCREEN.width)
    claimed.height.should eq(PAGE_SCREEN.height - Egui::Page::HEADER_H)
    # Without the claim both panels would start at the page top and
    # paint over the header — the "chrome-ful page" idiom (a page
    # declaring its own side/central panels) needs them below it.
    side.top.should eq(Egui::Page::HEADER_H)
    side.height.should eq(PAGE_SCREEN.height - Egui::Page::HEADER_H)
    central.top.should eq(Egui::Page::HEADER_H)
    central.left.should eq(100.0) # right of the side panel
    # …and the page still bites the whole remainder afterwards.
    ctx.available_rect.height.should be <= 0.0

    # A headerless page claims the identical rect — plain content
    # pages are unaffected.
    ctx2 = Egui::Context.new
    bare = Egui::Rect.zero
    raw = Egui::RawInput.new(PAGE_SCREEN, [] of Egui::Event, 0.032)
    ctx2.begin_frame(raw)
    ctx2.page("bare") { |ui| bare = ctx2.available_rect.dup }
    ctx2.end_frame
    bare.should eq(PAGE_SCREEN)
  end
end
