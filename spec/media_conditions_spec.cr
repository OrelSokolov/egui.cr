# Этап 3 of plans/responsive-mobile.md: media conditions beyond
# width — orientation, min/max-height, pointer/hover — parsed from
# `@media` blocks and matched against the live viewport each frame.
require "spec"
require "../src/egui"

MEDIA_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

private def media_frame(ctx : Egui::Context,
                        screen : Egui::Rect = MEDIA_SCREEN,
                        &app : Egui::Context ->)
  raw = Egui::RawInput.new(screen, [] of Egui::Event, 0.016)
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

describe "media conditions" do
  it "parses orientation, height and pointer conditions" do
    c = Egui::MediaCond.parse("(orientation: portrait)").not_nil!
    c.matches?(800.0, 600.0).should be_false # landscape
    c.matches?(600.0, 800.0).should be_true

    c = Egui::MediaCond.parse("(orientation: landscape)").not_nil!
    c.matches?(800.0, 600.0).should be_true
    c.matches?(600.0, 800.0).should be_false
    # A square is landscape per CSS (w >= h).
    c.matches?(600.0, 600.0).should be_true

    c = Egui::MediaCond.parse("(min-height: 700px)").not_nil!
    c.matches?(800.0, 750.0).should be_true
    c.matches?(800.0, 650.0).should be_false

    c = Egui::MediaCond.parse("(pointer: coarse)").not_nil!
    c.matches?(800.0, 600.0, pointer_coarse: true).should be_true
    c.matches?(800.0, 600.0, pointer_coarse: false).should be_false

    c = Egui::MediaCond.parse("(hover: none)").not_nil!
    c.matches?(800.0, 600.0, pointer_coarse: true).should be_true
    c.matches?(800.0, 600.0, pointer_coarse: false).should be_false

    # Combinations bind with AND; width still parses alongside.
    c = Egui::MediaCond.parse(
      "(min-width: 600px) and (orientation: portrait)").not_nil!
    c.matches?(700.0, 900.0).should be_true
    c.matches?(700.0, 500.0).should be_false
    c.matches?(500.0, 900.0).should be_false

    # Unsupported features still reject the whole condition (a media
    # type in parens is not valid CSS either).
    Egui::MediaCond.parse("(print)").should be_nil
    Egui::MediaCond.parse("(resolution: 96dpi)").should be_nil
    Egui::MediaCond.parse("(min-height: 400em)").should be_nil
  end

  it "parses media types, not/only, OR lists and MQ4 ranges" do
    # Bare types: screen/all are always on, print never (no print
    # pipeline) — a bare `@media screen` block applies like in CSS.
    Egui::MediaCond.parse("screen").not_nil!
      .matches?(800.0, 600.0).should be_true
    Egui::MediaCond.parse("only screen").not_nil!
      .matches?(100.0, 100.0).should be_true
    Egui::MediaCond.parse("print").not_nil!
      .matches?(800.0, 600.0).should be_false
    Egui::MediaCond.parse("all").not_nil!
      .matches?(800.0, 600.0).should be_true

    # `not` negates the whole branch; commas are OR.
    c = Egui::MediaCond.parse("not (min-width: 600px)").not_nil!
    c.matches?(599.0).should be_true
    c.matches?(601.0).should be_false
    Egui::MediaCond.parse("not print").not_nil!
      .matches?(800.0, 600.0).should be_true
    c = Egui::MediaCond.parse(
      "(min-width: 900px), (orientation: portrait)").not_nil!
    c.matches?(1000.0, 500.0).should be_true
    c.matches?(500.0, 900.0).should be_true
    c.matches?(500.0, 400.0).should be_false
    # A malformed branch goes inert (`not all`), the rest survives.
    c = Egui::MediaCond.parse("tv, (min-width: 600px)").not_nil!
    c.matches?(700.0).should be_true
    c.matches?(500.0).should be_false

    # MQ4 range syntax, with strict vs inclusive bounds.
    c = Egui::MediaCond.parse("(width > 600px)").not_nil!
    c.matches?(600.0).should be_false
    c.matches?(600.5).should be_true
    c = Egui::MediaCond.parse("(600px <= width < 900px)").not_nil!
    c.matches?(600.0).should be_true
    c.matches?(899.99).should be_true
    c.matches?(900.0).should be_false
    c = Egui::MediaCond.parse("(width = 600px)").not_nil!
    c.matches?(600.0).should be_true
    c.matches?(601.0).should be_false
    c = Egui::MediaCond.parse("(600px >= width)").not_nil!
    c.matches?(600.0).should be_true
    c.matches?(601.0).should be_false

    # aspect-ratio — the ratio of the live viewport.
    c = Egui::MediaCond.parse("(aspect-ratio: 16/9)").not_nil!
    c.matches?(1600.0, 900.0).should be_true
    c.matches?(800.0, 600.0).should be_false
    c = Egui::MediaCond.parse("(min-aspect-ratio: 1)").not_nil!
    c.matches?(1000.0, 500.0).should be_true
    c.matches?(500.0, 1000.0).should be_false

    # any-pointer/any-hover ride the single coarse flag.
    c = Egui::MediaCond.parse("(any-pointer: coarse)").not_nil!
    c.matches?(800.0, 600.0, pointer_coarse: true).should be_true
    c.matches?(800.0, 600.0, pointer_coarse: false).should be_false

    # to_s round-trips every form through parse.
    {"screen", "print", "not print", "all",
     "only screen and (hover: none)",
     "(min-width: 900px), (orientation: portrait)",
     "(width > 600px)", "(600px <= width < 900px)",
     "(width = 600px)", "(aspect-ratio: 16/9)",
     "not (min-width: 600px)"}.each do |t|
      once = Egui::MediaCond.parse(t).not_nil!.to_s
      Egui::MediaCond.parse(once).not_nil!.to_s.should eq(once)
    end
  end

  it "a bare @media screen block applies, @media print never does" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("button", Egui::StyleVars{"width" => 500.0},
      media: "screen")
    ctx.stylesheet.rule("button", Egui::StyleVars{"width" => 999.0},
      media: "print")
    width = nil
    media_frame(ctx) do |c|
      c.central_panel do |ui|
        width = ui.add(Egui::Button.new("OK")).rect.width
      end
    end
    width.not_nil!.should eq 500.0
  end

  it "@media orientation/height rules apply through the cascade" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("button", Egui::StyleVars{
      "width" => Egui::StyleLength.new(100.0, :percent),
    }, media: "(orientation: portrait)")
    ctx.stylesheet.rule("button", Egui::StyleVars{
      "width" => Egui::StyleLength.new(50.0, :percent),
    }, media: "(min-height: 700px)")

    portrait = Egui::Rect.from_min_size(
      Egui::Pos2.zero, Egui::Vec2.new(600.0, 900.0))
    landscape = Egui::Rect.from_min_size(
      Egui::Pos2.zero, Egui::Vec2.new(900.0, 600.0))

    widths = {} of String => Float64
    media_frame(ctx, landscape) do |c|
      c.central_panel do |ui|
        widths["landscape"] = ui.add(Egui::Button.new("OK")).rect.width
      end
    end
    media_frame(ctx, portrait) do |c|
      c.central_panel do |ui|
        widths["portrait"] = ui.add(Egui::Button.new("OK")).rect.width
      end
    end

    panel_w = nil
    media_frame(ctx, landscape) do |c|
      c.central_panel do |ui|
        panel_w = ui.max_rect.width
      end
    end
    # landscape: no rule matches → natural width; portrait (600 wide,
    # both rules match — the later min-height declaration wins per
    # source order) → 100% of the panel.
    widths["landscape"].should be < panel_w.not_nil! # natural, no rule
    widths["portrait"].should be > 0.0
    widths["portrait"].should_not eq(widths["landscape"])
  end

  it "pointer_coarse flips (pointer: coarse) rules live" do
    # Display is a process-wide singleton: start from the fresh state
    # (the emulated device class flips the flag now too).
    Egui::Display.reset
    ctx = Egui::Context.new
    ctx.stylesheet.rule("button", Egui::StyleVars{"width" => 500.0},
      media: "(pointer: coarse)")

    width = nil
    media_frame(ctx) do |c|
      c.central_panel do |ui|
        width = ui.add(Egui::Button.new("OK")).rect.width
      end
    end
    width.not_nil!.should be < 500.0 # fine pointer — rule not active

    ctx.pointer_coarse = true
    media_frame(ctx) do |c|
      c.central_panel do |ui|
        width = ui.add(Egui::Button.new("OK")).rect.width
      end
    end
    width.not_nil!.should eq 500.0
  end

  it "a phone/tablet device mode emulates the coarse pointer, a
     switch back to desktop restores the fine one" do
    Egui::Display.reset
    ctx = Egui::Context.new
    ctx.stylesheet.rule("button", Egui::StyleVars{"width" => 500.0},
      media: "(pointer: coarse)")

    # No real touch anywhere — the emulated device class alone flips
    # the flag (Chrome DevTools device-mode semantics).
    Egui::Display.device = Egui::Device.find("iphone-15")
    width = nil
    media_frame(ctx) do |c|
      c.central_panel do |ui|
        width = ui.add(Egui::Button.new("OK")).rect.width
      end
    end
    width.not_nil!.should eq 500.0

    # Back on a fine-pointer mode the rule goes inert again — the
    # emulation is live, not a sticky one-way switch.
    Egui::Display.device = nil
    Egui::Display.device_type = Egui::DeviceType::Desktop
    media_frame(ctx) do |c|
      c.central_panel do |ui|
        width = ui.add(Egui::Button.new("OK")).rect.width
      end
    end
    width.not_nil!.should be < 500.0
    ctx.pointer_coarse?.should be_false
  ensure
    # The mode is a process singleton and the suite's example order is
    # random — a forced phone left behind turns every later spec's
    # pointer coarse.
    Egui::Display.reset
  end

  it "ecss parses @media blocks with the new conditions" do
    doc = Egui::Ecss::Doc.parse(<<-'ECSS')
      @media (orientation: portrait) {
        .button { width: 100%; }
      }
      @media (pointer: coarse) and (max-height: 500px) {
        .button { min_width: 48; }
      }
    ECSS
    buckets = doc.media
    buckets.size.should eq 2
    buckets[0][0].to_s.should eq "(orientation: portrait)"
    buckets[1][0].to_s.should eq "(max-height: 500px) and (pointer: coarse)"
    buckets[0][1]["button"].not_nil!
      .vars["width"].should eq Egui::StyleLength.new(100.0, :percent)
    # Round-trip keeps the spelling.
    once = doc.to_s
    Egui::Ecss::Doc.parse(once).to_s.should eq(once)
  end
end
