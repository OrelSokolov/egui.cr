# redirects_spec.cr — the transitions table (Egui::Redirects): the
# redirect_to macro's compile-time registration and late read, the
# dead-page lint's set arithmetic, the undeclared-transition
# cross-check and the exml href= markup edge.

require "spec"
require "../src/egui"

REDIRECTS_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

# Spec isolation: the module is process-global state (one lint per
# process), specs drive it with explicit tables.
def redirects_isolated(&) : Nil
  Egui::Redirects.reset
  yield
  Egui::Redirects.reset
end

def redirects_frame(ctx : Egui::Context, & : Egui::Router ->) : Nil
  ctx.begin_frame(Egui::RawInput.new(REDIRECTS_SCREEN,
    [] of Egui::Event, 0.016))
  ctx.routes { |r| yield r }
  ctx.end_frame
end

# A four-page app: root (the entry), settings (a redirect_to
# target), orphan + dead (nothing targets them).
def redirects_routed_app(ctx : Egui::Context) : Nil
  redirects_frame(ctx) do |r|
    r.page "main/root" { |ui| ui.label("home") }
    r.page "main/settings" { |ui| ui.label("settings") }
    r.page "main/orphan" { |ui| ui.label("orphan") }
    r.page "main/dead" { |ui| ui.label("dead") }
  end
end

# The "button handler" shape of real apps: the body (and its
# redirect_to registration) is analyzed at the call site — before the
# next statement's macro read — the ordering the whole contract
# rests on. NOTE: that ordering holds in method bodies and top-level
# statements (tmp/nav_macro_probe6/7.cr) but NOT inside spec `it`
# closures (tmp/nav_macro_probe8.cr), so the read below lives at
# file top level, right after the registration call.
def redirects_open_settings(ctx : Egui::Context) : Nil
  redirect_to ctx, "main/settings"
end

macro redirects_spec_table
  {% if Egui::REDIRECTS_TABLE.empty? %} [] of String {% else %} {{ Egui::REDIRECTS_TABLE }} {% end %}
end

# Top-level, in source order: the call statement analyzes the helper
# (registers "main/settings" in the compile-time table), then the
# snapshot constant reads the table — proving the late-read ordering.
REDIRECTS_SPEC_CTX = Egui::Context.new
redirects_open_settings(REDIRECTS_SPEC_CTX)
REDIRECTS_SPEC_TABLE = redirects_spec_table

describe Egui::Redirects do
  it "redirect_to registers its literal in the compile-time table" do
    # The snapshot was baked at file top level, right after the
    # helper's registration (see the comment above it).
    REDIRECTS_SPEC_TABLE.should contain("main/settings")
  end

  it "computes dead pages as the set difference (entries and targets exempt)" do
    redirects_isolated do
      ctx = Egui::Context.new
      redirects_routed_app(ctx) # the end_frame tick stays quiet (empty table)
      Egui::Redirects.reset     # now drive the lint with an explicit table
      dead = Egui::Redirects.tick(ctx, ->{ ["main/settings"] })
      dead.sort.should eq(["main/dead", "main/orphan"])
    end
  end

  it "counts modal pages in the declared set too" do
    redirects_isolated do
      ctx = Egui::Context.new
      redirects_frame(ctx) do |r|
        r.page "main/root" { |ui| ui.label("home") }
        r.modal "main/confirm", title: "Sure?" { |ui| ui.label("body") }
      end
      Egui::Redirects.reset
      # nothing targets the modal — it is dead
      Egui::Redirects.tick(ctx, ->{ ["main/nowhere"] })
        .should eq(["main/confirm"])
      Egui::Redirects.reset
      Egui::Redirects.tick(ctx, ->{ ["main/confirm"] })
        .should eq([] of String)
    end
  end

  it "note_entry exempts a page from the lint (--page deep links)" do
    redirects_isolated do
      ctx = Egui::Context.new
      redirects_routed_app(ctx)
      Egui::Redirects.reset
      # note_entry AFTER the reset — reset re-seeds the entries
      # (main/root) and would wipe a pre-reset entry.
      Egui::Redirects.note_entry(
        Egui::Route.parse("main/dead").not_nil!)
      dead = Egui::Redirects.tick(ctx, ->{ ["main/settings"] })
      dead.sort.should eq(["main/orphan"])
    end
  end

  it "warns once on undeclared transitions (empty table = no check)" do
    redirects_isolated do
      Egui::Redirects.install(["main/settings"])
      Egui::Redirects.note_transition("main/settings").should be_false
      Egui::Redirects.note_transition("main/help").should be_true
      Egui::Redirects.note_transition("main/help").should be_false # once

      # The real router path reports through the same guard.
      ctx = Egui::Context.new
      ctx.router.route_to("main/orphan") # warns (not in the table)
      ctx.router.current.page_id.should eq("main/orphan")

      # A compilation with an empty table (specs, transition-free
      # apps) cross-checks nothing.
      Egui::Redirects.install([] of String)
      Egui::Redirects.note_transition("main/help").should be_false
    end
  end

  it "internal route_to stays quiet (driver deep links, inspector)" do
    redirects_isolated do
      Egui::Redirects.install(["main/settings"])
      ctx = Egui::Context.new
      ctx.router.route_to("main/settings", internal: true)
      Egui::Redirects.note_transition("main/settings").should be_false
    end
  end

  it "exml disabled= keeps a page out of the registry (and the lint)" do
    redirects_isolated do
      doc = Egui::Exml.parse(%(
        <exml>
          <page id="main/root"><label text="home"/></page>
          <page id="main/wip" disabled><label text="wip"/></page>
          <page id="main/flag" disabled="{flag}"><label text="flag"/></page>
        </exml>
      ))
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new
      frame = ->(t : Float64) do
        ctx.begin_frame(Egui::RawInput.new(REDIRECTS_SCREEN,
          [] of Egui::Event, t))
        renderer.render_routes(ctx, doc, rt)
        ctx.end_frame
      end

      # Bare disabled= and disabled="true": the page is not registered
      # (page_ids has no "main/wip") — so the dead-page math never sees
      # it. A {slot} resolves per frame: false keeps the page in.
      frame.call(0.016)
      ctx.router.page_ids.should_not contain("main/wip")
      ctx.router.page_ids.should contain("main/flag")
      rt.bools["flag"] = false
      frame.call(0.032)
      ctx.router.page_ids.should contain("main/flag")
      rt.bools["flag"] = true
      frame.call(0.048)
      ctx.router.page_ids.should_not contain("main/flag")

      # The lint's view: root is an entry, the wip page is not
      # registered (disabled) — nothing is dead.
      Egui::Redirects.reset
      Egui::Redirects.tick(ctx, ->{ [] of String })
        .should eq([] of String)
    end
  end

  it "exml href= declares a markup edge and routes the click" do
    redirects_isolated do
      doc = Egui::Exml.parse(%(
        <exml>
          <page id="root/root"><button text="To settings" href="main/settings"/></page>
          <page id="root/settings"><label text="settings body"/></page>
        </exml>
      ))
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new
      step = ->(events : Array(Egui::Event), t : Float64) do
        ctx.begin_frame(Egui::RawInput.new(REDIRECTS_SCREEN, events, t))
        renderer.render_routes(ctx, doc, rt)
        ctx.end_frame
      end

      # First frame: pages registered, the literal href scanned into
      # the markup edge set — the settings page is reachable.
      step.call([] of Egui::Event, 0.016)
      ctx.router.current.page_id.should eq("main/root")
      Egui::Redirects.markup_edges.should contain("main/settings")
      ctx.router.page_ids.should contain("main/settings")

      # Click the button (its text run) → the router follows the href.
      label = ctx.painter.commands.select(Egui::TextCmd)
        .find { |c| c.text == "To settings" }.should_not be_nil
      pos = Egui::Pos2.new(label.pos.x + 2, label.pos.y - label.size / 2)
      step.call([Egui::Event.pointer_moved(pos)] of Egui::Event, 0.032)
      step.call([Egui::Event.pointer_pressed(pos)] of Egui::Event, 0.048)
      step.call([Egui::Event.pointer_released(pos)] of Egui::Event, 0.064)
      ctx.router.current.page_id.should eq("main/settings")

      # The dead-page math now sees both pages as reachable (the
      # frame's own tick already ran with this doc — drive it again
      # explicitly to assert the arithmetic).
      Egui::Redirects.reset
      Egui::Redirects.tick(ctx, ->{ [] of String })
        .should eq([] of String)
    end
  end
end
