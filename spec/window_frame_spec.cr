# WindowFrame specs: the default client-side chrome — caption
# geometry, caption buttons wired to the Window/Quit ports,
# double-click maximize, hover fills and the edge resize grips — for
# all five styles (Windows 11 dark, Windows XP Luna, Windows XP
# Silver, Ubuntu Ambiance, macOS traffic lights). Driven headless:
# Egui::WindowFrame.show is exactly what the sokol backend calls
# before app frames.

require "spec"
require "../src/egui"

FRAME_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

class FrameQuitRecorder < Egui::SystemPorts::Quit::Implementation
  getter count = 0

  def quit : Nil
    @count += 1
  end
end

class FrameWindowRecorder < Egui::SystemPorts::Window::Implementation
  getter minimized = 0
  getter maximized = 0
  getter restored = 0
  getter drags = 0
  getter resizes = [] of Symbol
  getter positions = [] of Tuple(Int32, Int32)
  getter sizes = [] of Tuple(Int32, Int32)

  def minimize : Nil
    @minimized += 1
  end

  def maximize : Nil
    @maximized += 1
  end

  def restore : Nil
    @restored += 1
  end

  def start_drag : Nil
    @drags += 1
  end

  def start_resize(edge : Symbol) : Nil
    @resizes << edge
  end

  # The macOS client-side resize (WindowFrame::ClientResize) reads the
  # window frame once per session and applies rects back through the
  # port — a fixed origin/size plus call recording is all the headless
  # mock needs.
  def position : Egui::Vec2?
    Egui::Vec2.new(100.0, 100.0)
  end

  def size : Egui::Vec2?
    Egui::Vec2.new(800.0, 600.0)
  end

  def set_position(x : Int32, y : Int32) : Nil
    @positions << {x, y}
  end

  def set_size(width : Int32, height : Int32) : Nil
    @sizes << {width, height}
  end
end

def frame_draw(ctx : Egui::Context, style : Egui::WindowFrame::Style,
               events : Array(Egui::Event), time : Float64) : Egui::Rect
  raw = Egui::RawInput.new(FRAME_SCREEN, events, time)
  ctx.begin_frame(raw)
  Egui::WindowFrame.show(ctx, "egui-cr — borderless", style)
  remainder = ctx.central_panel { }
  ctx.end_frame
  remainder
end

describe Egui::WindowFrame do
  it "windows: reserves a 32pt caption strip and fills it #202020" do
    ctx = Egui::Context.new
    remainder = frame_draw(ctx, Egui::WindowFrame::Style::Windows,
      [] of Egui::Event, 0.016)
    remainder.top.should eq(Egui::WindowFrame::Windows::CAPTION_H)

    caption = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::Windows::BG }
    caption.should_not be_nil
    caption.not_nil!.rect.top.should be <= 0.0
    caption.not_nil!.rect.bottom.should be >= Egui::WindowFrame::Windows::CAPTION_H

    texts = ctx.painter.commands.select(Egui::TextCmd)
    title = texts.find { |c| c.text == "egui-cr — borderless" }.should_not be_nil
  end

  it "windows: light theme paints the light caption, glyphs and outline" do
    ctx = Egui::Context.new
    ctx.theme = Egui::Theme.light
    frame_draw(ctx, Egui::WindowFrame::Style::Windows, [] of Egui::Event, 0.016)

    caption = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::Windows::BG_LIGHT }
    caption.should_not be_nil
    outline = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::BORDER_LIGHT }
    outline.should_not be_nil
    title = ctx.painter.commands.select(Egui::TextCmd)
      .find { |c| c.text == "egui-cr — borderless" }
    title.not_nil!.color.should eq(Egui::WindowFrame::Windows::FG_LIGHT)
  end

  it "windows: buttons minimize / quit, double-click maximizes then restores" do
    quit = FrameQuitRecorder.new
    win = FrameWindowRecorder.new
    Egui::SystemPorts::Quit.use(quit)
    Egui::SystemPorts::Window.use(win)

    ctx = Egui::Context.new
    style = Egui::WindowFrame::Style::Windows
    frame_draw(ctx, style, [] of Egui::Event, 0.016) # rects registered

    # minimize button center (46pt-wide buttons from the right edge)
    btn_w = Egui::WindowFrame::Windows::BTN_W
    min_pos = Egui::Pos2.new(800.0 - 2.5 * btn_w, 16.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(min_pos)], 0.032)
    frame_draw(ctx, style, [Egui::Event.pointer_released(min_pos)], 0.048)
    win.minimized.should eq(1)

    # close button center
    close_pos = Egui::Pos2.new(800.0 - 0.5 * btn_w, 16.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(close_pos)], 0.064)
    frame_draw(ctx, style, [Egui::Event.pointer_released(close_pos)], 0.080)
    quit.count.should eq(1)

    # double-click on the caption toggles maximize, then restore
    cap = Egui::Pos2.new(400.0, 10.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(cap)], 0.096)
    frame_draw(ctx, style, [Egui::Event.pointer_released(cap)], 0.112)
    win.maximized.should eq(0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(cap)], 0.128)
    frame_draw(ctx, style, [Egui::Event.pointer_released(cap)], 0.144)
    win.maximized.should eq(1)
    Egui::WindowFrame.maximized?.should be_true
    # beyond the double-click window the count resets to 1
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(cap)], 0.500)
    frame_draw(ctx, style, [Egui::Event.pointer_released(cap)], 0.516)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(cap)], 0.532)
    frame_draw(ctx, style, [Egui::Event.pointer_released(cap)], 0.548)
    win.restored.should eq(1)
    Egui::WindowFrame.maximized?.should be_false
  end

  it "windows: close hover paints the #C42B1C fill" do
    ctx = Egui::Context.new
    style = Egui::WindowFrame::Style::Windows
    frame_draw(ctx, style, [] of Egui::Event, 0.016)
    close_pos = Egui::Pos2.new(
      800.0 - 0.5 * Egui::WindowFrame::Windows::BTN_W, 16.0)
    frame_draw(ctx, style, [Egui::Event.pointer_moved(close_pos)], 0.032)

    close_fill = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::Windows::CLOSE_HOVER }
    close_fill.should_not be_nil
  end

  it "ubuntu: gradient titlebar, round buttons, orange close quits" do
    quit = FrameQuitRecorder.new
    win = FrameWindowRecorder.new
    Egui::SystemPorts::Quit.use(quit)
    Egui::SystemPorts::Window.use(win)

    ctx = Egui::Context.new
    style = Egui::WindowFrame::Style::Ubuntu
    remainder = frame_draw(ctx, style, [] of Egui::Event, 0.016)
    remainder.top.should eq(Egui::WindowFrame::Ubuntu::CAPTION_H)

    # gradient fill (fill + fill2 on one rect) + the orange close circle
    gradient = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::Ubuntu::BG_TOP &&
                   c.fill2 == Egui::WindowFrame::Ubuntu::BG_BOTTOM }
    gradient.should_not be_nil
    close_circle = ctx.painter.commands.select(Egui::CircleCmd)
      .find { |c| c.fill == Egui::WindowFrame::Ubuntu::CLOSE }
    close_circle.should_not be_nil

    # click the orange close circle (rightmost, 8pt inset, d=14)
    ub = Egui::WindowFrame::Ubuntu
    close_pos = Egui::Pos2.new(
      800.0 - Egui::WindowFrame::Ubuntu::INSET - Egui::WindowFrame::Ubuntu::BTN_D / 2.0,
      Egui::WindowFrame::Ubuntu::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(close_pos)], 0.032)
    frame_draw(ctx, style, [Egui::Event.pointer_released(close_pos)], 0.048)
    quit.count.should eq(1)

    # minimize is the leftmost of the three round buttons
    min_pos = Egui::Pos2.new(
      800.0 - Egui::WindowFrame::Ubuntu::INSET -
        2.5 * Egui::WindowFrame::Ubuntu::BTN_D -
        2 * Egui::WindowFrame::Ubuntu::BTN_GAP,
      Egui::WindowFrame::Ubuntu::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(min_pos)], 0.064)
    frame_draw(ctx, style, [Egui::Event.pointer_released(min_pos)], 0.080)
    win.minimized.should eq(1)
  end

  it "macos: traffic lights left, close first, separator hairline" do
    quit = FrameQuitRecorder.new
    Egui::SystemPorts::Quit.use(quit)

    ctx = Egui::Context.new
    style = Egui::WindowFrame::Style::Macos
    remainder = frame_draw(ctx, style, [] of Egui::Event, 0.016)
    remainder.top.should eq(Egui::WindowFrame::Macos::CAPTION_H)

    mac = Egui::WindowFrame::Macos
    # three lights: red, yellow, green — in that order from the left
    fills = ctx.painter.commands.select(Egui::CircleCmd)
      .select { |c| c.fill == Egui::WindowFrame::Macos::CLOSE ||
                     c.fill == Egui::WindowFrame::Macos::MIN ||
                     c.fill == Egui::WindowFrame::Macos::ZOOM }
      .map { |c| {c.fill, c.center.x} }
    fills.size.should eq(3)
    ordered = fills.sort_by { |(_, x)| x }
    ordered[0][0].should eq(Egui::WindowFrame::Macos::CLOSE) # close is the LEFTMOST light
    ordered[1][0].should eq(Egui::WindowFrame::Macos::MIN)
    ordered[2][0].should eq(Egui::WindowFrame::Macos::ZOOM)

    # separator hairline under the titlebar
    separator = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::Macos::SEPARATOR }
    separator.should_not be_nil

    # each light reacts to its OWN hover only: no glyphs without hover,
    # and hovering one light reveals just that glyph (no group coupling)
    step = Egui::WindowFrame::Macos::LIGHT_D + Egui::WindowFrame::Macos::LIGHT_GAP
    group_right = Egui::WindowFrame::Macos::FIRST_CX + 2 * step + 10.0
    glyph_lines = ->do
      ctx.painter.commands.select(Egui::LineCmd)
        .count { |c| c.p1.x < group_right && c.p2.x < group_right }
    end
    glyph_lines.call.should eq(0)

    hover_pos = Egui::Pos2.new(
      Egui::WindowFrame::Macos::FIRST_CX + step,
      Egui::WindowFrame::Macos::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_moved(hover_pos)], 0.032)
    # hovered the MINIMIZE light: its glyph is a rect, no X / triangle
    # lines from the neighbors may appear
    glyph_lines.call.should eq(0)
    min_glyph = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::Macos::MIN_GLYPH }
    min_glyph.should_not be_nil

    # clicking the leftmost (red close) light quits
    close_pos = Egui::Pos2.new(Egui::WindowFrame::Macos::FIRST_CX,
      Egui::WindowFrame::Macos::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(close_pos)], 0.032)
    frame_draw(ctx, style, [Egui::Event.pointer_released(close_pos)], 0.048)
    quit.count.should eq(1)
  end

  it "windows xp: thick blue frame reserves the rim, gradient caption, close quits" do
    quit = FrameQuitRecorder.new
    win = FrameWindowRecorder.new
    Egui::SystemPorts::Quit.use(quit)
    Egui::SystemPorts::Window.use(win)

    ctx = Egui::Context.new
    style = Egui::WindowFrame::Style::WindowsXp
    remainder = frame_draw(ctx, style, [] of Egui::Event, 0.016)
    # the client area sits INSIDE the thick frame: caption on top,
    # BORDER_W strips on left/right/bottom

    remainder.top.should eq(Egui::WindowFrame::WindowsXp::CAPTION_H)
    remainder.left.should eq(Egui::WindowFrame::WindowsXp::BORDER_W)
    remainder.width.should eq(800.0 - 2 * Egui::WindowFrame::WindowsXp::BORDER_W)
    remainder.bottom.should eq(600.0 - Egui::WindowFrame::WindowsXp::BORDER_W)

    # Luna titlebar: deep-blue body gradient + the bright top band
    gradient = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::WindowsXp::CAP_MID && c.fill2 == Egui::WindowFrame::WindowsXp::CAP_DEEP }
    gradient.should_not be_nil
    band = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::WindowsXp::CAP_LIGHT && c.fill2 == Egui::WindowFrame::WindowsXp::CAP_MID }
    band.should_not be_nil

    # the thick blue frame is painted (6pt strips in Luna blue)
    frame_fill = ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == Egui::WindowFrame::WindowsXp::FRAME }
    frame_fill.size.should eq(3) # left + right + bottom strips

    # glossy caption buttons: the red close gradient is painted
    close = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::WindowsXp::CLOSE_TOP && c.fill2 == Egui::WindowFrame::WindowsXp::CLOSE_BOTTOM }
    close.should_not be_nil

    # clicking the red close button (rightmost, BTN_INSET from the
    # edge) quits; the blue minimize next to it minimizes
    close_pos = Egui::Pos2.new(
      800.0 - Egui::WindowFrame::WindowsXp::BTN_INSET - Egui::WindowFrame::WindowsXp::BTN / 2.0,
      Egui::WindowFrame::WindowsXp::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(close_pos)], 0.032)
    frame_draw(ctx, style, [Egui::Event.pointer_released(close_pos)], 0.048)
    quit.count.should eq(1)

    min_pos = Egui::Pos2.new(
      800.0 - Egui::WindowFrame::WindowsXp::BTN_INSET - 2.5 * Egui::WindowFrame::WindowsXp::BTN - 2 * Egui::WindowFrame::WindowsXp::BTN_GAP,
      Egui::WindowFrame::WindowsXp::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(min_pos)], 0.064)
    frame_draw(ctx, style, [Egui::Event.pointer_released(min_pos)], 0.080)
    win.minimized.should eq(1)
  end

  it "windows xp silver: same chrome, silver palette, rose #DFA1A6→#913448 close quits" do
    quit = FrameQuitRecorder.new
    Egui::SystemPorts::Quit.use(quit)

    ctx = Egui::Context.new
    style = Egui::WindowFrame::Style::WindowsXpSilver
    remainder = frame_draw(ctx, style, [] of Egui::Event, 0.016)
    # identical layout to the Luna style: caption + thick rim
    remainder.top.should eq(Egui::WindowFrame::WindowsXp::CAPTION_H)
    remainder.left.should eq(Egui::WindowFrame::WindowsXp::BORDER_W)

    silver = Egui::WindowFrame::WindowsXpSilver
    gradient = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::WindowsXpSilver::CAP_MID &&
                   c.fill2 == Egui::WindowFrame::WindowsXpSilver::CAP_DEEP }
    gradient.should_not be_nil

    # the close button is the rose gradient #DFA1A6 → #913448
    close = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == Egui::WindowFrame::WindowsXpSilver::CLOSE_TOP &&
                   c.fill2 == Egui::WindowFrame::WindowsXpSilver::CLOSE_BOTTOM }
    close.should_not be_nil

    # the silver frame strips replace Luna blue
    frame_fill = ctx.painter.commands.select(Egui::RectCmd)
      .select { |c| c.fill == Egui::WindowFrame::WindowsXpSilver::FRAME }
    frame_fill.size.should eq(3)

    # clicking the close button (same geometry as Luna) quits
    close_pos = Egui::Pos2.new(
      800.0 - Egui::WindowFrame::WindowsXp::BTN_INSET - Egui::WindowFrame::WindowsXp::BTN / 2.0,
      Egui::WindowFrame::WindowsXp::CAPTION_H / 2.0)
    frame_draw(ctx, style, [Egui::Event.pointer_pressed(close_pos)], 0.032)
    frame_draw(ctx, style, [Egui::Event.pointer_released(close_pos)], 0.048)
    quit.count.should eq(1)
  end

  it "an edge press hands the resize to the native loop" do
    win = FrameWindowRecorder.new
    Egui::SystemPorts::Window.use(win)
    {% if flag?(:darwin) %}
      # A session from a previous spec would tick in the frames below.
      Egui::WindowFrame::ClientResize.reset
    {% end %}

    ctx = Egui::Context.new
    frame_draw(ctx, Egui::WindowFrame::Style::Windows,
      [] of Egui::Event, 0.016) # grip rects registered
    # left-edge grip (drag-only sense: the drag starts on press)
    frame_draw(ctx, Egui::WindowFrame::Style::Windows,
      [Egui::Event.pointer_pressed(Egui::Pos2.new(2.0, 300.0))], 0.032)
    {% if flag?(:darwin) %}
      # macOS: the drag runs client-side (see .resize_grips) — the
      # window sits at (100,100) 800×600 (the mock's frame), so the
      # press at local (2,300) snaps the left edge to screen x=102:
      # one set_position + set_size per applied rect.
      win.resizes.should be_empty
      win.positions.should eq([{102, 100}])
      win.sizes.should eq([{798, 600}])
      # Drag frame: the edge follows the pointer. Window-local coords
      # shift with the origin the session applied — the screen point
      # is derived from the APPLIED origin, so the drag does not feed
      # back on its own moves.
      frame_draw(ctx, Egui::WindowFrame::Style::Windows,
        [Egui::Event.pointer_moved(Egui::Pos2.new(30.0, 310.0))], 0.048)
      win.positions.should eq([{102, 100}, {132, 100}])
      win.sizes.should eq([{798, 600}, {768, 600}])
      # The release ends the session — later frames apply nothing.
      frame_draw(ctx, Egui::WindowFrame::Style::Windows,
        [Egui::Event.pointer_released(Egui::Pos2.new(30.0, 310.0))], 0.064)
      frame_draw(ctx, Egui::WindowFrame::Style::Windows,
        [Egui::Event.pointer_moved(Egui::Pos2.new(60.0, 310.0))], 0.080)
      win.positions.size.should eq(2)
      Egui::WindowFrame::ClientResize.reset
    {% else %}
      win.resizes.should eq([:left])
    {% end %}
  end
end
