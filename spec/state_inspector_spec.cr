require "spec"
require "../src/egui"

# depth-first tree node lookup by row text (the menu spec's helper)
def find_state_node(n : Egui::Exml::StateDebug::TreeNode, text : String)
  return n if n.text == text
  n.children.each do |c|
    if (hit = find_state_node(c, text))
      return hit
    end
  end
  nil
end

# The states inspector (state_inspector.cr): the exml renderer fills
# the StateDebug registry from the pages rendered THIS frame, the
# panel reads it a frame later and writes state slots through the same
# Runtime the render gate reads — the debug path equals the
# production path.
describe Egui::StateInspector do
  screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
    Egui::Vec2.new(400.0, 300.0))

  markup = %(
    <exml><page id="main/root">
      <label text="always"/>
      <state-present in="devices"><label text="content"/></state-present>
      <state-empty in="devices">
        <state-loading><label text="nested spinner"/></state-loading>
      </state-empty>
      <state-error in="stats"><label text="stats down"/></state-error>
    </page></exml>
  )

  it "collects every <state-*> of the rendered page, hidden branches included" do
    doc = Egui::Exml.parse(markup)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    ctx.begin_frame(Egui::RawInput.new(screen))
    renderer.render_routes(ctx, doc, rt)
    ctx.end_frame

    rows = ctx.state_debug.rows
    rows.keys.should contain("devices_state")
    rows.keys.should contain("stats_state")
    rows["devices_state"].words.should contain("present")
    rows["devices_state"].words.should contain("empty")
    rows["stats_state"].words.should eq(["error"])
    # the static walk sees branches under INACTIVE gates too: the
    # bare <state-loading> nested inside the empty branch is recorded
    # even while devices_state is unset (present wins)
    rows.keys.should contain("state")
    rows["state"].label.should eq("(page)")
    ctx.state_debug.rt.should eq(rt)

    # the TREE mirrors the markup: the page row, structural children,
    # every <state-*> as a leaf row with its word + key
    ctx.state_debug.trees.size.should eq(1)
    root = ctx.state_debug.trees.first
    root.text.should contain("page")
    leaf_texts = [] of String
    collect = uninitialized Egui::Exml::StateDebug::TreeNode -> Nil
    collect = ->(tn : Egui::Exml::StateDebug::TreeNode) do
      leaf_texts << tn.text
      tn.children.each { |c| collect.call(c) }
    end
    collect.call(root)
    leaf_texts.should contain("state-present: devices")
    leaf_texts.should contain("state-empty: devices")
    leaf_texts.should contain("state-loading: (page)")
    leaf_texts.should contain("state-error: stats")
    leaf_texts.should contain("label: always")
  end

  it "offers state transitions per widget row, 'unavailable' when none" do
    doc = Egui::Exml.parse(markup)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.begin_frame(Egui::RawInput.new(screen))
    renderer.render_routes(ctx, doc, rt)
    ctx.end_frame

    # a tree node by row text (first match, depth-first)
    root = ctx.state_debug.trees.first

    # a stateless widget row (a plain label): no transitions — the
    # context menu renders a grayed "unavailable"
    plain = find_state_node(root, "label: always").not_nil!
    ctx.state_inspector.row_menu_entries(plain, rt).should be_empty

    # the devices present-branch row: its own scope's transitions,
    # the EFFECTIVE current (unset → present) marked
    present = find_state_node(root, "state-present: devices").not_nil!
    entries = ctx.state_inspector.row_menu_entries(present, rt)
    entries.map(&.label).should eq(["* devices: present", "devices: empty"])
    entries.map(&.slot).uniq.should eq(["devices_state"])

    # a click on an entry writes the slot — the menu path IS the
    # production path
    rt.strings["devices_state"] = "present"
    ctx.state_inspector.row_menu_entries(present, rt)
      .find { |e| e.word == "empty" }.not_nil!.try do |e|
      ctx.state_inspector.set_state(rt, e.slot, e.word)
    end
    rt.strings["devices_state"].should eq("empty")

    # the PAGE row: every scope its subtree carries (devices, the
    # nested bare, stats) — all three in one menu
    page_entries = ctx.state_inspector.row_menu_entries(root, rt)
    slots = page_entries.map(&.slot).uniq
    slots.should contain("devices_state")
    slots.should contain("state")
    slots.should contain("stats_state")
  end

  it "drops the rows of a page routed away" do
    doc = Egui::Exml.parse(%(
      <exml>
        <page id="main/a"><state-empty in="one"><label text="a"/></state-empty></page>
        <page id="main/b"><state-empty in="two"><label text="b"/></state-empty></page>
      </exml>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    # frame 1 registers the routes; the default target ("main/root")
    # matches none — nothing records. Replace now that a/b are known.
    ctx.begin_frame(Egui::RawInput.new(screen))
    renderer.render_routes(ctx, doc, rt)
    ctx.end_frame
    ctx.state_debug.rows.should be_empty

    ctx.router.replace("main/a")
    ctx.begin_frame(Egui::RawInput.new(screen, time: 0.032))
    renderer.render_routes(ctx, doc, rt)
    ctx.end_frame
    ctx.state_debug.rows.keys.should contain("one_state")
    ctx.state_debug.rows.keys.should_not contain("two_state")

    # navigate to b: the registry follows the router
    ctx.router.replace("main/b")
    ctx.begin_frame(Egui::RawInput.new(screen, time: 0.048))
    renderer.render_routes(ctx, doc, rt)
    ctx.end_frame
    ctx.state_debug.rows.keys.should_not contain("one_state")
    ctx.state_debug.rows.keys.should contain("two_state")
  end

  it "writes the slot through the panel action and the gate follows" do
    doc = Egui::Exml.parse(markup)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    texts = ->(t : Float64) do
      ctx.begin_frame(Egui::RawInput.new(screen, time: t))
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame
      ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    end

    # nobody drives the slot: present (the default branch)
    texts.call(0.016).should contain("content")
    texts.call(0.016).should_not contain("stats down")

    # the panel's cell click action — same slot the gate reads
    ctx.state_inspector.set_state(rt, "devices_state", "empty")
    frame = texts.call(0.032)
    frame.should_not contain("content") # the empty branch won
    # the branch nested inside is gated by its OWN bare slot: flipping
    # the parent alone shows nothing until "state" is loading — the
    # panel drives each slot separately, exactly like a controller
    ctx.state_inspector.set_state(rt, "state", "loading")
    texts.call(0.032).should contain("nested spinner")

    # out-of-vocabulary is the gate's own fallback: panel or app, the
    # same rule — the default branch renders
    ctx.state_inspector.set_state(rt, "stats_state", "error")
    texts.call(0.048).should contain("stats down")
    ctx.state_inspector.set_state(rt, "stats_state", "present")
    frame = texts.call(0.064)
    frame.should_not contain("stats down")

    rt.strings["devices_state"].should eq("empty")
  end

  it "renders the panel body from the last frame's registry" do
    deep = %(
      <column><column><column><label text="deep leaf"/></column></column></column>
    )
    doc = Egui::Exml.parse(markup.sub(%(</page></exml>), "#{deep}</page></exml>"))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false # only the states panel is up
    ctx.state_inspector.open = true

    begin
      # frame 1: the panel pumps BEFORE the app — registry still empty,
      # the body says so; then the renderer fills it
      ctx.begin_frame(Egui::RawInput.new(screen))
      ctx.pump_inspectors
      empty = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      empty.join(" ").should contain("No exml markup")
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame

      # frame 2: the panel sees the tree — the page row, the markup
      # rows and the clickable state-branch leaves. The tree is FULLY
      # expanded: the deep leaf (page > column > column > column >
      # label, four levels down) is on screen without a single click.
      # A stateless row paints GRAY (fade toward the background), a
      # stateful one full contrast.
      ctx.begin_frame(Egui::RawInput.new(screen, time: 0.032))
      ctx.pump_inspectors
      body = ctx.painter.commands.select(Egui::TextCmd)
      joined = body.map(&.text).join(" ")
      joined.should contain("page: main/root")
      # The rows ellipsize to the selection band (CSS overflow: hidden
      # + text-overflow: ellipsis): a label longer than the band's
      # remainder paints CUT with "…" instead of smearing past the
      # selection rectangle — the assertions match the fitted prefix.
      joined.should contain("state-present: ")
      joined.should contain("state-empty: devices")
      joined.should contain("state-error: stats")
      joined.should contain("label: deep")
      text_color = ctx.style.visuals.text_color
      grayed = ctx.style.visuals.fade_color(text_color, 0.45)
      # the stateless deep label's row text is grayed; the state
      # branch leaf's row text is full contrast
      deep = body.find { |cmd| cmd.text.starts_with?("label: deep") }
      deep.not_nil!.color.should eq(grayed)
      branch = body.find { |cmd| cmd.text.starts_with?("state-present:") }
      branch.not_nil!.color.should eq(text_color)
      # the too-long rows are cut WITH the ellipsis, not painted whole
      deep.not_nil!.text.should end_with("…")
      branch.not_nil!.text.should end_with("…")
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame
    ensure
      # class-level Display chrome: leave it zeroed for later specs
      ctx.state_inspector.open = false
      ctx.pump_inspectors
    end
  end

  it "re-expands the whole tree on a page transition" do
    doc = Egui::Exml.parse(%(
      <exml>
        <page id="main/a"><column><label text="a leaf"/></column></page>
        <page id="main/b"><column><label text="b leaf"/></column></page>
      </exml>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false
    ctx.state_inspector.open = true

    frame = ->(t : Float64) do
      ctx.begin_frame(Egui::RawInput.new(screen, time: t))
      ctx.pump_inspectors
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text).dup
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame
      texts.join(" ")
    end

    begin
      # settle on page a (the registry fills a frame late — pump twice)
      ctx.router.replace("main/a")
      frame.call(0.016)
      frame.call(0.032).should contain("label: a leaf")

      # navigate to b: the next panel frame force-expands the new
      # page's tree — its leaf is visible immediately, no clicks
      ctx.router.replace("main/b")
      frame.call(0.048) # registry still shows a — one frame of lag
      frame.call(0.064).should contain("label: b leaf")
    ensure
      ctx.state_inspector.open = false
      ctx.pump_inspectors
    end
  end

  it "pins the value against a per-frame republish; same word releases" do
    doc = Egui::Exml.parse(markup)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    # the real app's shape: the controller republishes the slot EVERY
    # frame (publish_store → publish_devices) before the walk
    frame = ->(t : Float64) do
      ctx.begin_frame(Egui::RawInput.new(screen, time: t))
      rt.strings["devices_state"] = "present" # the controller's write
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame
      ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    end

    frame.call(0.016)
    # a plain slot write (no pin) is masked by the next republish —
    # this is the "click does nothing" the pin exists to fix
    rt.strings["devices_state"] = "empty"
    frame.call(0.032).should contain("content") # the republish won

    # the panel's set_state PINS: the renderer re-applies it after the
    # controller's write — the present branch is gone frame after
    # frame, the slot STAYS "empty"
    ctx.state_inspector.set_state(rt, "devices_state", "empty")
    3.times { |i| frame.call(0.048 + i * 0.016).should_not contain("content") }
    rt.strings["devices_state"].should eq("empty")
    ctx.state_debug.pins["devices_state"]?.should eq("empty")

    # picking the same word again releases the pin: the controller's
    # value flows back
    ctx.state_inspector.set_state(rt, "devices_state", "empty")
    ctx.state_debug.pins["devices_state"]?.should be_nil
    frame.call(0.112).should contain("content")
    rt.strings["devices_state"].should eq("present")
  end

  it "a row pick lights the markup element up on screen (inspecting)" do
    # A BUTTON row: the element renders as a widget carrying node.path
    # as its id — the exact id the row's pick marks (Context#
    # set_inspecting) and the end-frame overlay covers.
    doc = Egui::Exml.parse(%(
      <exml><page id="main/root">
        <button text="Go"/>
      </page></exml>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false
    ctx.state_inspector.open = true

    tap_events = [] of Egui::Event
    frame = ->(t : Float64) do
      events = tap_events
      tap_events = [] of Egui::Event
      ctx.begin_frame(Egui::RawInput.new(screen, events, t))
      ctx.pump_inspectors
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame
    end

    begin
      frame.call(0.016) # registry fills
      frame.call(0.032) # the panel renders the tree, row rects settle

      # the row for the button element
      root = ctx.state_debug.trees.first.not_nil!
      btn_node = root.children.find do |n|
        n.text.starts_with?("button:")
      end.not_nil!
      path = btn_node.path

      # tap the row: press over its text, release next frame
      row = ctx.painter.commands.select(Egui::TextCmd)
        .find { |t| t.text.starts_with?("button:") }.not_nil!
      at = Egui::Pos2.new(row.pos.x + 10.0, row.pos.y)
      tap_events = [Egui::Event.pointer_moved(at),
                    Egui::Event.pointer_pressed(at)] of Egui::Event
      frame.call(0.048)
      tap_events = [Egui::Event.pointer_released(at)] of Egui::Event
      frame.call(0.064)

      # the pick marked the element, and the translucent blue overlay
      # covers its region (the element band for a container, the
      # widget rect for an id'd widget)
      ctx.inspecting_element?(path).should be_true
      overlay = ctx.painter.commands.select(Egui::RectCmd)
        .find { |r| r.fill == Egui::Context::INSPECTING_FILL }.not_nil!
      region = ctx.state_debug.element_rects[path]?.not_nil!
      overlay.rect.min.should eq(region.min)
      overlay.rect.max.should eq(region.max)

      # the mark is persistent: the next frame still lights the widget
      frame.call(0.080)
      ctx.painter.commands.select(Egui::RectCmd)
        .find { |r| r.fill == Egui::Context::INSPECTING_FILL }
        .should_not be_nil

      # closing the panel drops the pick — the highlight exists only
      # while the inspector is open
      ctx.state_inspector.open = false
      frame.call(0.096)
      ctx.inspecting_element?(path).should be_false
      ctx.painter.commands.select(Egui::RectCmd)
        .find { |r| r.fill == Egui::Context::INSPECTING_FILL }
        .should be_nil
    ensure
      ctx.clear_inspecting
      ctx.state_inspector.open = false
      ctx.pump_inspectors
    end
  end
end