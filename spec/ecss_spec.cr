require "spec"
require "../src/egui"

ECSS_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

private def ecss_tmp_path : String
  File.join(Dir.tempdir, "ecss_spec_#{Random.rand(1_000_000_000)}",
    "app_style.ecss")
end

describe "ecss" do
  it "parses classes, states, elements, colors, numbers and strings" do
    src = <<-ECSS
      .button {
        background: #3d3d3dff;
        padding.top: 4; // line comment
        /* block comment */
        text_color: #fff;
      }
      .button:hover {
        background: #5a5a5a;
      }
      #save:active {
        background: #ff8800ff;
        font_family: "Inter Semi";
      }
      #0x1a2b3c {
        text_color: #ffffff00;
      }
    ECSS
    doc = Egui::Ecss::Doc.parse(src)
    base = doc.class_vars("button", nil).not_nil!
    base.color?("background").should eq Egui::Color32.rgb(0x3d, 0x3d, 0x3d)
    base.f64?("padding.top").should eq 4.0
    base.color?("text_color").should eq Egui::Color32.rgb(255, 255, 255)
    hover = doc.class_vars("button", "hover").not_nil!
    hover.color?("background").should eq Egui::Color32.rgb(90, 90, 90)
    act = doc.element(Egui::Id.from("save")).not_nil!
    act.states["active"].color?("background").should eq Egui::Color32.rgb(255, 136, 0)
    act.states["active"].str?("font_family").should eq "Inter Semi"
    # Raw auto-id rules are filtered out — a raw value means nothing
    # in another process.
    doc.element(Egui::Id.new(0x1a2b3c)).should be_nil
  end

  it "parses v2 CSS selectors: .class, descendant, child, groups, ::after" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .button {
        background: #102030ff;
      }
      .card .label {
        text_color: #ff0000ff;
      }
      .card > .label {
        padding.top: 2;
      }
      .switch::after {
        background: #00ff00ff;
      }
      .sidebar .button:hover {
        background: #5a5a5aff;
      }
      .a, .b {
        stroke: #112233ff;
      }
      *.card {
        rounding: 4;
      }
    ECSS
    # `.button` — the class form of the bare v1 spelling: the same
    # internal path ("button"), the same bucket.
    doc.class_vars("button", nil).not_nil!
      .color?("background").should eq Egui::Color32.rgb(0x10, 0x20, 0x30)
    # Descendant/child: the CSS combinator compiles to the internal
    # dotted scope path.
    doc.class_vars("card.label", nil).not_nil!
      .color?("text_color").should eq Egui::Color32.rgb(255, 0, 0)
    # Only ONE rule lands there — `>` compiles to the same path
    # (phase-1 limitation, ECSS_v2.md), the two bodies merge per key.
    doc.class_vars("card.label", nil).not_nil!
      .f64?("padding.top").should eq 2.0
    # Pseudo-element rides the state slot (the v1 convention).
    doc.class_vars("switch", "after").not_nil!
      .color?("background").should eq Egui::Color32.rgb(0, 255, 0)
    doc.class_vars("sidebar.button", "hover").not_nil!
      .color?("background").should eq Egui::Color32.rgb(90, 90, 90)
    # `,`-group: every member becomes a rule.
    doc.class_vars("a", nil).not_nil!.color?("stroke")
      .should eq Egui::Color32.rgb(0x11, 0x22, 0x33)
    doc.class_vars("b", nil).not_nil!.color?("stroke")
      .should eq Egui::Color32.rgb(0x11, 0x22, 0x33)
    # `*` universal compounds keep the leading tag slot.
    doc.class_vars("*.card", nil).not_nil!
      .f64?("rounding").should eq 4.0
  end

  it "parses v2 multi-class compounds — .a.b compiles sorted" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .btn.primary {
        background: #ff8800ff;
      }
      .primary.btn { /* reversed spelling — same rule */ }
      .card .btn.primary {
        padding: 8;
      }
      .primary {
        rounding: 6;
      }
    ECSS
    # Classes of one compound join the path in SORTED order, so both
    # spellings hit the same bucket — the widget side (class_paths)
    # sorts its element class list the same way.
    doc.class_vars("btn.primary", nil).not_nil!
      .color?("background").should eq Egui::Color32.rgb(255, 136, 0)
    doc.class_vars("card.btn.primary", nil).not_nil!
      .f64?("padding.top").should eq 8.0
    doc.class_vars("primary", nil).not_nil!.f64?("rounding").should eq 6.0
  end

  it "v1 spellings compile to the same paths as before the migration" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      @ecss v1;
      button { padding.top: 4; }
      sidebar.tab:selected { background: #3d3d3dff; }
      .card { stroke: #00ff00ff; }
    ECSS
    doc.class_vars("button", nil).not_nil!.f64?("padding.top").should eq 4.0
    doc.class_vars("sidebar.tab", "selected").not_nil!
      .color?("background").should eq Egui::Color32.rgb(0x3d, 0x3d, 0x3d)
    doc.class_vars("card", nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(0, 255, 0)
  end

  it "v2 rejects bare type selectors — classes carry the dot" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .dotted { stroke: #00ff00ff; }
      bare { stroke: #ff0000ff; }
      .scope .nested { padding.top: 2; }
      scope2 .nested { padding.top: 3; }
    ECSS
    # The dotted form parses; the bare spelling (v1 type selector)
    # warns and drops its rule in v2 — files must migrate or declare
    # `@ecss v1;`.
    doc.class_vars("dotted", nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(0, 255, 0)
    doc.class_vars("bare", nil).should be_nil
    doc.class_vars("scope.nested", nil).not_nil!
      .f64?("padding.top").should eq 2.0
    doc.class_vars("scope2.nested", nil).should be_nil

    # A v1-declaring file still accepts the bare spelling.
    v1 = Egui::Ecss::Doc.parse("@ecss v1;\nbare { stroke: #ff0000ff; }")
    v1.class_vars("bare", nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(255, 0, 0)
  end

  it "parses v2 attribute selectors — [attr=value] rides the path segment" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .track[data-state=playing] { background: #00ff00ff; }
      .track[data-state=paused] { background: #ff0000ff; }
      .track { padding: 4; }
      .button.buy[data-x=on] { rounding: 8; }
      [data-mode=dark] { stroke: #ffffffff; }
      [b=2][a=1] { margin.top: 5; }
      .q[data-state="quoted"] { padding.top: 7; }
    ECSS
    # Attr suffixes append to the compound's segment (classes sorted,
    # attrs sorted by name) — the widget side (class_paths /
    # style_chain_paths) expands the same spelling.
    doc.class_vars("track[data-state=playing]", nil).not_nil!
      .color?("background").should eq Egui::Color32.rgb(0, 255, 0)
    doc.class_vars("track[data-state=paused]", nil).not_nil!
      .color?("background").should eq Egui::Color32.rgb(255, 0, 0)
    # the plain class rule still applies to an attr-carrying element
    # (the `padding` shorthand expands into the per-side keys)
    doc.class_vars("track", nil).not_nil!.f64?("padding.top").should eq 4.0
    doc.class_vars("button.buy[data-x=on]", nil).not_nil!
      .f64?("rounding").should eq 8.0
    # attr-only selector = a bare "[a=v]" path
    doc.class_vars("[data-mode=dark]", nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(255, 255, 255)
    # several attrs of ONE compound compile name-sorted
    doc.class_vars("[a=1][b=2]", nil).not_nil!
      .f64?("margin.top").should eq 5.0
    # quoted value spelling compiles to the same path as the bare one
    doc.class_vars("q[data-state=quoted]", nil).not_nil!
      .f64?("padding.top").should eq 7.0
  end

  it "serializes attribute selectors in CSS form and round-trips" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .track[data-state=playing] { background: #00ff00ff; }
      [data-mode=dark] { stroke: #ffffffff; }
    ECSS
    doc.to_s.should contain(".track[data-state=playing]")
    doc.to_s.should contain("[data-mode=dark]")
    round = Egui::Ecss::Doc.parse(doc.to_s)
    round.class_vars("track[data-state=playing]", nil).not_nil!
      .color?("background").should eq Egui::Color32.rgb(0, 255, 0)
    round.class_vars("[data-mode=dark]", nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(255, 255, 255)
  end

  it "attribute selectors parse leniently — bare/operator forms drop, not raise" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      [disabled] { background: #0000ffff; }
      .x[data-a~=b] { background: #0000ffff; }
      .y[data-a] { background: #0000ffff; }
    ECSS
    # bare [attr] existence and operator forms (~= ^= …) are not the
    # v2 grammar — the whole rule warns and drops
    doc.class_vars("disabled", nil).should be_nil
    doc.class_vars("x[data-a~=b]", nil).should be_nil
    doc.class_vars("y[data-a]", nil).should be_nil
  end

  it "parses v2 canonical properties (padding-top, border-*) into engine keys" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .panel {
        padding-top: 4;
        padding-right: 8px;
        padding-bottom: 1.5;
        padding-left: 0;
        border-radius: 12;
        border-width: 2px;
        border-top-width: 1;
        border-right-width: 0;
        border-color: #112233ff;
        border-top-color: #ff8800ff;
      }
    ECSS
    base = doc.class_vars("panel", nil).not_nil!
    base.f64?("padding.top").should eq 4.0
    base.f64?("padding.right").should eq 8.0
    base.f64?("padding.bottom").should eq 1.5
    base.f64?("padding.left").should eq 0.0
    base.f64?("rounding").should eq 12.0
    base.f64?("stroke_width").should eq 2.0
    base.f64?("stroke_width.top").should eq 1.0
    base.f64?("stroke_width.right").should eq 0.0
    base.color?("stroke").should eq Egui::Color32.rgb(0x11, 0x22, 0x33)
    base.color?("stroke.top").should eq Egui::Color32.rgb(255, 136, 0)
  end

  it "parses the v2 text/font family: font-size, color, line-height, …" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .body {
        font-size: 16;
        font-weight: 600;
        font-family: "Inter Semi";
        font-style: italic;
        color: white;
        letter-spacing: 0.5;
        word-spacing: 1;
        line-height: 22;
        text-align: center;
        text-transform: uppercase;
        text-overflow: ellipsis;
      }
    ECSS
    base = doc.class_vars("body", nil).not_nil!
    base.f64?("font_size").should eq 16.0
    base.f64?("font_weight").should eq 600.0
    base.str?("font_family").should eq "Inter Semi"
    base.str?("font_style").should eq "italic"
    base.color?("text_color").should eq Egui::Color32.rgb(255, 255, 255)
    base.f64?("letter_spacing").should eq 0.5
    base.f64?("word_spacing").should eq 1.0
    base.f64?("line_height").should eq 22.0
    base.str?("text_align").should eq "center"
    base.str?("text_transform").should eq "uppercase"
    base.str?("text_overflow").should eq "ellipsis"
    # and back out: the canonical serialization is the CSS spelling
    text = doc.to_s
    text.should contain("font-size: 16;")
    text.should contain("font-weight: 600;")
    text.should contain(%[font-family: "Inter Semi";])
    text.should contain("color: #ffffffff;")
    text.should contain("line-height: 22;")
    # keyword values keep their quoted-string shape (round-trips)
    text.should contain(%[text-align: "center";])
  end

  it "serializes canonical v2 properties and the transition shorthand" do
    src = <<-ECSS
      .panel {
        padding.top: 4;
        stroke_width: 2;
        stroke.top: #ff8800ff;
        rounding: 12;
        transition.background: 150;
        transition.transform: spring(bouncy);
      }
    ECSS
    text = Egui::Ecss::Doc.parse(src).to_s
    text.should contain("padding-top: 4;")
    text.should contain("border-width: 2;")
    text.should contain("border-top-color: #ff8800ff;")
    text.should contain("border-radius: 12;")
    text.should contain("transition: background 150ms;")
    text.should contain("transition: transform spring(bouncy);")
    # Old spellings parse; the canonical text round-trips to the same
    # internal keys.
    again = Egui::Ecss::Doc.parse(text)
    base = again.class_vars("panel", nil).not_nil!
    base.f64?("padding.top").should eq 4.0
    base.f64?("stroke_width").should eq 2.0
    base.color?("stroke.top").should eq Egui::Color32.rgb(255, 136, 0)
    base.f64?("rounding").should eq 12.0
    base.f64?("transition.background").should eq 150.0
    base.str?("transition.transform").should eq "spring(bouncy)"
  end

  it "parses filter: blur(Rpx) into the img blur key" do
    src = <<-ECSS
      .fc-poster {
        filter: blur(15px);
      }
      .small {
        filter: blur(4);
      }
      .caps {
        filter: blur(1.5pt);
      }
      .broken {
        filter: saturate(0.5);
      }
    ECSS
    doc = Egui::Ecss::Doc.parse(src)
    doc.class_vars("fc-poster", nil).not_nil!.f64?("blur").should eq 15.0
    doc.class_vars("small", nil).not_nil!.f64?("blur").should eq 4.0
    doc.class_vars("caps", nil).not_nil!.f64?("blur").should eq 1.5
    # Unsupported filter functions drop their declaration (warned) —
    # the class never materializes.
    doc.class_vars("broken", nil).should be_nil
  end

  it "parses the box-shadow shorthand into the flat shadow.* keys" do
    src = <<-ECSS
      .card-hero {
        box-shadow: 0 1 2 #1118270A;
      }
      .pressed {
        box-shadow: inset 0 2px 4px 1px tomato;
      }
      .flat {
        box-shadow: none;
      }
      .broken {
        box-shadow: 0 1 2;
      }
    ECSS
    doc = Egui::Ecss::Doc.parse(src)
    vars = doc.class_vars("card-hero", nil).not_nil!
    vars.color?("shadow.color").should eq \
      Egui::Color32.rgba(0x11, 0x18, 0x27, 0x0A)
    vars.f64?("shadow.blur").should eq 2.0
    vars.f64?("shadow.spread").should eq 0.0
    vars.f64?("shadow.x").should eq 0.0
    vars.f64?("shadow.y").should eq 1.0
    vars.shadow?.not_nil!.inset?.should be_false
    spec = doc.class_vars("pressed", nil).not_nil!.shadow?.not_nil!
    spec.inset?.should be_true
    spec.blur.should eq 4.0
    spec.spread.should eq 1.0
    spec.offset.should eq Egui::Vec2.new(0.0, 2.0)
    spec.color.should eq Egui::Color32.rgb(0xff, 0x63, 0x47)
    # `none` resets the family — a transparent color kills the shadow.
    doc.class_vars("flat", nil).not_nil!.shadow?.not_nil!.color.a.should eq 0
    # No color token (CSS currentColor default) — the declaration drops.
    doc.class_vars("broken", nil).should be_nil
  end

  it "parses the border shorthand into the stroke_width/stroke keys" do
    src = <<-ECSS
      .panel {
        border: 1 solid #E8EAF0;
      }
      .accent {
        border: 2px tomato;
      }
      .left-only {
        border-left: 3 dashed red;
      }
      .hairline {
        border-top: thin solid black;
      }
      .off {
        border: none;
      }
      .gated {
        border: 1px hidden;
      }
      .broken {
        border: 1 solid red 2;
      }
    ECSS
    doc = Egui::Ecss::Doc.parse(src)
    vars = doc.class_vars("panel", nil).not_nil!
    vars.f64?("stroke_width").should eq 1.0
    vars.color?("stroke").should eq Egui::Color32.rgb(0xE8, 0xEA, 0xF0)
    # width/color alone (no style keyword) — the ecss family has no
    # style gate, it paints like border-width/border-color always did
    vars = doc.class_vars("accent", nil).not_nil!
    vars.f64?("stroke_width").should eq 2.0
    vars.color?("stroke").should eq Egui::Color32.rgb(0xff, 0x63, 0x47)
    # the per-side spelling targets the .top/.left keys
    vars = doc.class_vars("left-only", nil).not_nil!
    vars.f64?("stroke_width.left").should eq 3.0
    vars.color?("stroke.left").should eq Egui::Color32.rgb(255, 0, 0)
    # thin/medium/thick map onto their CSS px
    doc.class_vars("hairline", nil).not_nil!.f64?("stroke_width.top").should eq 1.0
    # `none` = border-style none → width 0, the ecss off-switch; a
    # spelled length does not override the style gate
    doc.class_vars("off", nil).not_nil!.f64?("stroke_width").should eq 0.0
    doc.class_vars("gated", nil).not_nil!.f64?("stroke_width").should eq 0.0
    # two widths — the whole declaration drops (like CSS)
    doc.class_vars("broken", nil).should be_nil
    # serialization stays per-key (the canonical longhands)
    text = Egui::Ecss::Doc.parse(".panel { border: 1 solid #E8EAF0; }").to_s
    text.should contain("border-width: 1;")
    text.should contain("border-color: #e8eaf0ff;")
  end

  it "round-trips through serialize → parse" do
    src = <<-ECSS
      .button {
        background: #3d3d3dff;
        padding.top: 4;
      }
      .button:hover {
        background: #5a5a5aff;
      }
      #save:active {
        background: #ff8800ff;
        font_family: "Inter";
      }
    ECSS
    once = Egui::Ecss::Doc.parse(src).to_s
    twice = Egui::Ecss::Doc.parse(once).to_s
    twice.should eq once
    # v2 canonical form: classes carry the dot, paths serialize with
    # the descendant combinator (round-trip stable).
    twice.should contain(".button:hover")
    twice.should contain("#save:active")
    twice.should contain("font-family: \"Inter\";")
  end

  it "parses leniently — broken pieces warn, not raise" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .button { background: nope; stroke: #00ff00ff; }
      .bogus {
      #bad-raw { text_color: #0x }
    ECSS
    base = doc.class_vars("button", nil).not_nil!
    # Bare identifiers parse as keyword Strings now (CSS vibes:
    # `rounding: capsule`); they must never leak into typed getters.
    base.color?("background").should be_nil
    base.color?("stroke").should eq Egui::Color32.rgb(0, 255, 0)
  end

  it "parses CSS named-color keywords (case-insensitive, transparent)" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      .progressbar {
        selection_fill: green;
        stroke: TOMATO;
      }
      .button { background: transparent; }
      .progressbar2 { rounding: capsule; }
    ECSS
    base = doc.class_vars("progressbar", nil).not_nil!
    base.color?("selection_fill").should eq Egui::Color32.rgb(0, 128, 0)
    base.color?("stroke").should eq Egui::Color32.rgb(255, 99, 71)
    doc.class_vars("button", nil).not_nil!
      .color?("background").should eq Egui::Color32.rgba(0, 0, 0, 0)
    # Non-color bare keywords keep their String shape.
    doc.class_vars("progressbar2", nil).not_nil!
      .str?("rounding").should eq "capsule"
  end

  it "parses the @ecss version directive" do
    doc = Egui::Ecss::Doc.parse("@ecss v1;\nbutton { padding.top: 4.0; }")
    doc.version.should eq 1

    # `v` prefix and trailing semicolon are optional
    Egui::Ecss::Doc.parse("@ecss 2\nbutton {}").version.should eq 2
    Egui::Ecss::Doc.parse("@ecss v3;").version.should eq 3

    # No directive — the current version is assumed
    Egui::Ecss::Doc.parse("button {}").version
      .should eq Egui::Ecss::ECSS_VERSION

    # A newer version parses leniently (with a warning)
    Egui::Ecss::Doc.parse("@ecss v99;\nbutton {}").version.should eq 99

    # Garbage after @ecss keeps the default version
    Egui::Ecss::Doc.parse("@ecss nonsense;\nbutton {}").version
      .should eq Egui::Ecss::ECSS_VERSION

    # Round-trip: the directive is the first line of the output
    doc.to_s.should start_with("@ecss v1;")
  end

  it "skips // and /* */ comments at the top level and in rule bodies" do
    doc = Egui::Ecss::Doc.parse(<<-ECSS)
      // file-level line comment
      /* file-level block comment */
      .button {
        // body line comment
        padding.top: 4; /* trailing block */
        /* standalone block */
        text_color: #fff;
      }
      /* between rules */ .label { stroke: #00ff00ff; }
    ECSS
    base = doc.class_vars("button", nil).not_nil!
    base.f64?("padding.top").should eq 4.0
    base.color?("text_color").should eq Egui::Color32.rgb(255, 255, 255)
    doc.class_vars("label", nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(0, 255, 0)
  end

  it "Session applies a loaded file to the context" do
    path = ecss_tmp_path
    Dir.mkdir_p(File.dirname(path))
    File.write(path, <<-ECSS)
      .button { background: #102030ff; }
      #save:hover { text_color: #ff0000ff; }
    ECSS
    ctx = Egui::Context.new
    Egui::Ecss::Session.new(ctx, path)
    ctx.stylesheet.resolve("button")
      .color?("background").should eq Egui::Color32.rgb(16, 32, 48)
    ctx.id_style_state_vars(Egui::Id.from("save"), "hover")
      .not_nil!.color?("text_color").should eq Egui::Color32.rgb(255, 0, 0)
  end

  it "records edits, flushes the file and hot-reloads external changes" do
    path = ecss_tmp_path
    ctx = Egui::Context.new
    default_hover = ctx.stylesheet.resolve("button", "hover")
      .color?("background")
    s = Egui::Ecss::Session.new(ctx, path)
    File.exists?(path).should be_false

    # An auto-id element edit applies live but never persists.
    auto = Egui::Id.new(0xdeadbeef_u64)
    s.record_element(auto, nil, "stroke", Egui::Color32.rgb(9, 9, 9))
    ctx.id_style_state_vars(auto, nil).not_nil!
      .color?("stroke").should eq Egui::Color32.rgb(9, 9, 9)
    s.record_class("button:hover", "background", Egui::Color32.rgb(1, 2, 3))
    s.record_element(Egui::Id.from("save"), "save", "stroke",
      Egui::Color32.rgb(4, 5, 6))
    s.flush
    text = File.read(path)
    text.should contain(".button:hover")
    text.should contain("#save")
    text.should_not contain("deadbeef")

    # External edit: the old hover rule must DISAPPEAR (journal un-applies).
    File.write(path, ".button { stroke: #00ff00ff; }\n")
    s.poll
    ctx.stylesheet.resolve("button")
      .color?("stroke").should eq Egui::Color32.rgb(0, 255, 0)
    ctx.stylesheet.resolve("button", "hover")
      .color?("background").should eq default_hover
    # The never-persisted auto-id override survived the reload (it
    # lives only in the Context, outside the document).
    ctx.id_style_state_vars(auto, nil)
      .not_nil!.color?("stroke").should eq Egui::Color32.rgb(9, 9, 9)
  end

  it "clear_element wipes every state of an element override" do
    path = ecss_tmp_path
    ctx = Egui::Context.new
    s = Egui::Ecss::Session.new(ctx, path)
    id = Egui::Id.from("save")
    s.record_element(id, "save", "stroke", Egui::Color32.rgb(1, 1, 1))
    s.record_element(id, "save", "background", Egui::Color32.rgb(2, 2, 2), "hover")
    s.flush
    File.read(path).should contain("#save:hover")
    s.clear_element(id)
    s.flush
    File.read(path).should_not contain("#save")
    ctx.id_style_overrides.empty?.should be_true
  end

  it "re-applies class rules after a theme swap" do
    path = ecss_tmp_path
    ctx = Egui::Context.new
    s = Egui::Ecss::Session.new(ctx, path)
    ctx.ecss = s
    s.record_class("button", "background", Egui::Color32.rgb(9, 8, 7))
    ctx.stylesheet.resolve("button")
      .color?("background").should eq Egui::Color32.rgb(9, 8, 7)
    ctx.theme = Egui::Theme.light
    ctx.stylesheet.resolve("button")
      .color?("background").should eq Egui::Color32.rgb(9, 8, 7)
  end

  it "records edits in memory — the file is written only by flush" do
    path = ecss_tmp_path
    ctx = Egui::Context.new
    s = Egui::Ecss::Session.new(ctx, path)
    ctx.ecss = s
    raw = Egui::RawInput.new(ECSS_SCREEN, [] of Egui::Event, 0.016)
    ctx.begin_frame(raw)
    s.record_class("button", "background", Egui::Color32.rgb(3, 3, 3))
    ctx.end_frame
    File.exists?(path).should be_false # no write per change
    s.flush(force: true)               # the «Сохранить» button
    File.exists?(path).should be_true
    File.read(path).should contain("button")
  end

  it "inspector Class tab writes through to the .ecss file" do
    path = ecss_tmp_path
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = true
    ctx.inspector.tab = :class
    ctx.ecss = Egui::Ecss::Session.new(ctx, path)

    # Taller than ECSS_SCREEN: the buttonlike prop table keeps growing
    # (background-gradient, then scale/bevel/shadow rows from the
    # button-props WIP) — on 600px, later 800px, the "rounding" row
    # (the test's click target) falls past the bottom edge.
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(800.0, 1200.0))
    t = 0.016
    draw = ->(events : Array(Egui::Event)) do
      t += 0.016
      raw = Egui::RawInput.new(screen, events, t)
      ctx.begin_frame(raw)
      ctx.inspector.before_update
      ctx.central_panel do |ui|
        ui.add(Egui::Button.new("OK", id: "save"))
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event) # meta recorded ("button" class)
    # Pick the button: the Class tab targets the picked element's class
    # (the plain alphabetical-first default would be "app_bar" — the
    # theme's classes join the list).
    ctx.inspector.selected = Egui::Id.from("save")
    draw.call([] of Egui::Event) # class tab rows render, rects register

    # The marker checkbox renders just before its name Label — locate
    # the row's marker that way. Pick a key NOT in the default theme's
    # class rule ("rounding"): its marker starts unchecked, so the
    # click SEEDS the value (a checked marker like "background" would
    # take the unset branch instead).
    vals = ctx.inspector.meta_values
    idx = vals.index { |m| m.kind == "Label" && m.label == "rounding" }.not_nil!
    marker = vals[idx - 1]
    marker.kind.should eq("Checkbox")
    rect = ctx.memory.widget_rects[marker.id].not_nil!
    center = Egui::Pos2.new(rect.center.x, rect.center.y)

    draw.call([Egui::Event.pointer_pressed(center)])
    draw.call([Egui::Event.pointer_released(center)])

    # Edits recorded, but nothing on disk until «Сохранить».
    File.exists?(path).should be_false
    save = ctx.inspector.meta_values.find { |m| m.kind == "Button" && m.label == "Сохранить" }.not_nil!
    save_rect = ctx.memory.widget_rects[save.id].not_nil!
    save_center = Egui::Pos2.new(save_rect.center.x, save_rect.center.y)
    draw.call([Egui::Event.pointer_pressed(save_center)])
    draw.call([Egui::Event.pointer_released(save_center)])

    text = File.read(path)
    text.should contain(".button {")
    text.should contain("border-radius:")

    # Un-tick: the override row resets; after another «Сохранить» the
    # rule has left the file.
    draw.call([] of Egui::Event)
    draw.call([Egui::Event.pointer_pressed(center)])
    draw.call([Egui::Event.pointer_released(center)])
    draw.call([Egui::Event.pointer_pressed(save_center)])
    draw.call([Egui::Event.pointer_released(save_center)])
    File.read(path).should_not contain("rounding:")
  end

  it "inspector Element tab writes through to the .ecss file" do
    path = ecss_tmp_path
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = true
    ctx.ecss = Egui::Ecss::Session.new(ctx, path)

    t = 0.016
    draw = ->(events : Array(Egui::Event)) do
      t += 0.016
      raw = Egui::RawInput.new(ECSS_SCREEN, events, t)
      ctx.begin_frame(raw)
      ctx.inspector.before_update
      ctx.central_panel do |ui|
        ui.add(Egui::Button.new("OK", id: "save"))
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event)
    ctx.inspector.selected = Egui::Id.from("save")
    # the element tab is a manual switch now (Class is the default)
    ctx.inspector.tab = :element
    draw.call([] of Egui::Event) # element tab rows render

    markers = ctx.inspector.meta_values
    idx = markers.index { |m| m.kind == "Label" && m.label == "background" }.not_nil!
    marker = markers[idx - 1]
    marker.kind.should eq("Checkbox")
    rect = ctx.memory.widget_rects[marker.id].not_nil!
    center = Egui::Pos2.new(rect.center.x, rect.center.y)

    draw.call([Egui::Event.pointer_pressed(center)])
    draw.call([Egui::Event.pointer_released(center)])
    File.exists?(path).should be_false

    save = ctx.inspector.meta_values.find { |m| m.kind == "Button" && m.label == "Сохранить" }.not_nil!
    save_rect = ctx.memory.widget_rects[save.id].not_nil!
    save_center = Egui::Pos2.new(save_rect.center.x, save_rect.center.y)
    draw.call([Egui::Event.pointer_pressed(save_center)])
    draw.call([Egui::Event.pointer_released(save_center)])

    text = File.read(path)
    text.should contain("#save {")
    text.should contain("background:")
    ctx.id_style_state_vars(Egui::Id.from("save"), nil)
      .not_nil!.has_key?("background").should be_true
  end

  it "switching to the Class tab targets the last selected element's class" do
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.open = true
    ctx.inspector.tab = :class
    ctx.ecss = Egui::Ecss::Session.new(ctx, ecss_tmp_path)

    t = 0.016
    draw = ->(events : Array(Egui::Event)) do
      t += 0.016
      raw = Egui::RawInput.new(ECSS_SCREEN, events, t)
      ctx.begin_frame(raw)
      ctx.inspector.before_update
      ctx.central_panel do |ui|
        ui.add(Egui::Button.new("OK", id: "save"))
        ui.add(Egui::Checkbox.new(false, "check me", id: "the_box"))
      end
      ctx.end_frame
    end

    draw.call([] of Egui::Event) # meta recorded
    # Pick the button first — the class tab targets the picked widget's
    # class; the plain default (alphabetically first of the theme's
    # classes) is "app_bar", not a widget of this frame.
    ctx.inspector.selected = Egui::Id.from("save")
    draw.call([] of Egui::Event) # class tab renders (the picked
    # element's class), the header cells register rects
    ctx.inspector.class_sel.should eq "button"

    # Pick the Checkbox — the pick itself stays on the Class tab and
    # targets the picked widget's class ("checkbox"); the manual
    # Element switch stays available.
    ctx.inspector.selected = Egui::Id.from("the_box")
    ctx.inspector.tab.should eq :class
    ctx.inspector.class_sel.should eq "checkbox"
    draw.call([] of Egui::Event)

    class_tab = ctx.inspector.meta_values.find { |m|
      m.kind == "InspectorTab" && m.label == "Class" }.not_nil!
    rect = ctx.memory.widget_rects[class_tab.id].not_nil!
    center = Egui::Pos2.new(rect.center.x, rect.center.y)
    draw.call([Egui::Event.pointer_pressed(center)])
    draw.call([Egui::Event.pointer_released(center)])

    ctx.inspector.tab.should eq :class
    ctx.inspector.class_sel.should eq "checkbox"
  end

  {% if flag?(:debug) %}
    it "enable_ecss macro defines the debug hooks" do
      EcssSpecApp.new.ecss_app_id.should eq "ecss_spec_app"
    end
  {% end %}
end

class EcssSpecApp < Egui::App
  enable_ecss "ecss_spec_app"

  def update(ctx : Egui::Context) : Nil
  end
end
