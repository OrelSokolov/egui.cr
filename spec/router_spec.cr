# Router specs: the page-based app architecture — Route parsing
# (window/page#fragment), the route_to/back stack, per-frame page
# declaration through ctx.routes, the soft "page not found" warning
# page, modal pages (addressable overlays rendered over the base
# page) and the --page fragment landing keyboard focus.

require "spec"
require "../src/egui"

ROUTER_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

def router_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event,
                 time : Float64 = 0.016, & : Egui::Router ->) : Nil
  ctx.begin_frame(Egui::RawInput.new(ROUTER_SCREEN, events, time))
  ctx.routes { |r| yield r }
  ctx.end_frame
end

# A two-page + one-modal app used across the specs below. The frame
# clock ADVANCES (0.016 per frame): the nav gesture's decay/hold are
# time-based, so specs with a fixed raw.time (dt = 0) would freeze
# them mid-animation.
def routed_app(ctx : Egui::Context, ran : Hash(String, Bool),
               events : Array(Egui::Event) = [] of Egui::Event) : Nil
  ctx.begin_frame(Egui::RawInput.new(ROUTER_SCREEN, events,
    ctx.input.time + 0.016))
  ctx.routes do |r|
    r.page "main/root" do |ui|
      ran["root"] = true
      ui.label("home")
    end
    r.page "main/settings", title: "Settings" do |ui|
      ran["settings"] = true
      ui.add(Egui::TextEdit.new("", hint: "search", focus_id: "search"))
    end
    r.page "main/help" do |ui|
      ran["help"] = true
      ui.label("help")
    end
    r.modal "main/confirm", title: "Sure?" do |ui|
      ran["confirm"] = true
      ui.label("confirm body")
    end
  end
  ctx.end_frame
end

describe Egui::Route do
  it "parses window/page#fragment" do
    r = Egui::Route.parse("main/settings#search").not_nil!
    r.window.should eq("main")
    r.page.should eq("settings")
    r.fragment.should eq("search")
    r.to_s.should eq("main/settings#search")

    bare = Egui::Route.parse("settings").not_nil!
    bare.window.should eq("main")
    bare.page.should eq("settings")
    bare.fragment.should be_nil
    bare.page_id.should eq("main/settings")

    Egui::Route.parse("main/root").not_nil!.fragment.should be_nil
  end

  it "aliases the legacy root window to main" do
    Egui::Route.parse("root/settings").should eq(
      Egui::Route.parse("main/settings"))
    Egui::Route.parse("root/root").should eq(Egui::Route.root)
  end

  it "parses nested page paths (main/settings/debug)" do
    r = Egui::Route.parse("main/settings/debug#top").not_nil!
    r.window.should eq("main")
    r.page.should eq("settings/debug")
    r.fragment.should eq("top")
    r.page_id.should eq("main/settings/debug")
    r.to_s.should eq("main/settings/debug#top")

    # "settings/debug" (2 segments) is window "settings" — a foreign
    # window, rejected; the nested page address is always
    # "main/settings/debug".
    Egui::Route.parse("settings/debug").should be_nil
  end

  it "rejects garbage and foreign windows (soft — nil, never raise)" do
    Egui::Route.parse("").should be_nil
    Egui::Route.parse("a/b/c").should be_nil # window "a", one window today
    Egui::Route.parse("win2/settings").should be_nil # one window today
    Egui::Route.parse("main/").should be_nil
    Egui::Route.parse("main//debug").should be_nil # empty segment
    Egui::Route.parse("main/settings//debug").should be_nil
  end

  it "== compares by value" do
    Egui::Route.parse("main/root").should eq(Egui::Route.root)
  end
end

describe Egui::Router do
  it "starts at main/root and the journal obeys navigate/back/replace" do
    ctx = Egui::Context.new
    r = ctx.router
    r.current.should eq(Egui::Route.root)

    r.route_to("main/settings")
    r.current.page_id.should eq("main/settings")

    # Navigating home appends root AGAIN (a revisit is a new visit):
    # settings now sits BELOW, reachable by back — not forward.
    r.route_to("main/root")
    r.current.page_id.should eq("main/root")
    r.can_back?.should be_true
    r.can_forward?.should be_false
    r.back
    r.current.page_id.should eq("main/settings")
    r.back
    r.current.should eq(Egui::Route.root)
    r.back # at the journal's start — stays
    r.current.should eq(Egui::Route.root)

    # Idempotent: re-navigating the page the pointer sits on is a
    # no-op (immediate-mode pages navigate every frame).
    r.route_to("main/settings")
    r.route_to("main/settings")
    r.current.page_id.should eq("main/settings")
    Egui::NavHistory.journal.size.should eq(2) # root + settings

    r.replace("main/confirm")
    r.current.page_id.should eq("main/confirm")
  end

  it "soft-warns and ignores unparsable addresses" do
    ctx = Egui::Context.new
    ctx.router.route_to("win2/nope")
    ctx.router.route_to("a/b/c")
    ctx.router.current.should eq(Egui::Route.root)
  end

  it "renders only the top full page; the stack below is skipped" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran) # first frame at main/root
    ran.keys.should eq(["root"])

    ctx.router.route_to("main/settings")
    ran.clear
    routed_app(ctx, ran)
    ran.keys.should eq(["settings"])
    # a full page bites the whole window
    ctx.available_rect.height.should be <= 0.0
  end

  it "renders the base page under a modal route and dims it (modal = page)" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    ctx.router.route_to("main/confirm")
    routed_app(ctx, ran)
    ran.keys.should contain("root")
    ran.keys.should contain("confirm")

    # The semi-transparent scrim over the base page.
    dim = ctx.style.visuals.modal_dim
    scrim = ctx.painter.commands.select(Egui::RectCmd)
      .find { |c| c.fill == dim && c.rect.size == ROUTER_SCREEN.size }
    scrim.should_not be_nil
    dim.a.should be < 255 # see-through — that is the point of a modal page

    # Modal blocking latches from the next begin_frame.
    ctx.begin_frame(Egui::RawInput.new(ROUTER_SCREEN, [] of Egui::Event, 0.032))
    ctx.memory.modal_open?.should be_true
    ctx.end_frame
  end

  it "the page back button pops the stack" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/settings")
    ran = {} of String => Bool
    routed_app(ctx, ran)

    # The round back button: 8pt inset, 32pt box, centered in the 44pt
    # header (see page_spec).
    pos = Egui::Pos2.new(
      Egui::Page::BACK_PAD + Egui::Page::BACK_D / 2.0,
      Egui::Page::HEADER_H / 2.0)
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(pos)])
    ctx.router.current.page_id.should eq("main/settings") # press is not a click
    routed_app(ctx, ran, [Egui::Event.pointer_released(pos)])
    ctx.router.current.should eq(Egui::Route.root)
  end

  it "an unknown page renders the soft not-found page" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/void")
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ran.should be_empty # no app page ran

    text = ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).join
    text.should contain("Page not found")
    text.should contain("main/void")
    # the warning page still claims the window (a page, not a toast)
    ctx.available_rect.height.should be <= 0.0
  end

  it "a #fragment lands keyboard focus on the focus_id widget" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/settings#search")
    ran = {} of String => Bool
    routed_app(ctx, ran) # focus.request latches — current from next frame
    routed_app(ctx, ran)
    ran.keys.should eq(["settings"])

    id = Egui::Id.from("page/settings")
      .child(Egui::Id.from("named/search").value)
    ctx.memory.focus.has_focus?(id).should be_true
  end

  it "a fragment for another page does not focus this page's widget" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/confirm#search") # no focus_id in the modal
    ran = {} of String => Bool
    routed_app(ctx, ran)
    id = Egui::Id.from("page/settings")
      .child(Egui::Id.from("named/search").value)
    ctx.memory.focus.has_focus?(id).should be_false
  end

  it "the modal scrim IS the back: a click outside the card pops it" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/confirm")
    ran = {} of String => Bool
    routed_app(ctx, ran) # frame 1: sizes the card, modal latches

    outside = Egui::Pos2.new(40.0, 40.0) # dimmed area, far from the card
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(outside)])
    ctx.router.current.page_id.should eq("main/confirm") # press ≠ click
    routed_app(ctx, ran, [Egui::Event.pointer_released(outside)])
    ctx.router.current.page_id.should eq("main/root")
  end

  it "a click ON the modal card does not pop the route" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/confirm")
    ran = {} of String => Bool
    routed_app(ctx, ran)

    on_card = Egui::Pos2.new(400.0, 300.0) # card center (480x220, centered)
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(on_card)])
    routed_app(ctx, ran, [Egui::Event.pointer_released(on_card)])
    ctx.router.current.page_id.should eq("main/confirm")
  end

  it "an app that never declares routes leaves the router idle" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/anything")
    ctx.begin_frame(Egui::RawInput.new(ROUTER_SCREEN, [] of Egui::Event, 0.016))
    ctx.end_frame # no ctx.routes — nothing renders, nothing raises
    ctx.available_rect.height.should be > 0.0
  end

  it "ctx-level panels inside a page render inside it (deferred central too)" do
    # Regression: the deferred central panel used to render in
    # end_frame AFTER the page bit the remainder — into an empty rect,
    # the routed-notepad empty-editor lesson. The page must flush it
    # before biting.
    ctx = Egui::Context.new
    ran = {} of String => Bool
    router_frame(ctx) do |r|
      r.page "main/root" do
        ctx.menu_bar { |bar| ran["menu"] = true }
        ctx.central_panel do |ui|
          ran["central"] = true
          ui.label("editor content")
        end
        ctx.bottom_panel("status", height: 30.0) { |ui| ran["status"] = true }
      end
    end
    ran.keys.should contain("central")
    ctx.painter.commands.select(Egui::TextCmd)
      .map(&.text).join.should contain("editor content")
  end
end

describe "router back/forward history" do
  it "a page popped by back returns by forward" do
    ctx = Egui::Context.new
    r = ctx.router
    r.can_back?.should be_false
    r.can_forward?.should be_false

    r.route_to("main/settings")
    r.route_to("main/help")
    r.back
    r.current.page_id.should eq("main/settings")
    r.can_back?.should be_true
    r.can_forward?.should be_true

    r.forward
    r.current.page_id.should eq("main/help")
    r.can_forward?.should be_false
  end

  it "a fresh navigate truncates the walked-back entries (browser semantics)" do
    ctx = Egui::Context.new
    r = ctx.router
    r.route_to("main/settings")
    r.route_to("main/help")
    r.back # → settings
    r.back # → root
    r.can_forward?.should be_true

    # A fresh navigate commits to a NEW branch: the forward entries
    # (settings, help) die, the revisited page is a NEW journal
    # entry — the journal records the walk order.
    r.route_to("main/help")
    r.current.page_id.should eq("main/help")
    Egui::NavHistory.journal.size.should eq(2) # root + help
    r.can_forward?.should be_false

    # Back lands on the page the transition came FROM — root here.
    r.back
    r.current.should eq(Egui::Route.root)
    r.forward
    r.current.page_id.should eq("main/help")

    # A NEW page appends.
    r.route_to("main/extra")
    Egui::NavHistory.journal.size.should eq(3)
    r.back
    r.current.page_id.should eq("main/help")
  end

  it "back returns to the page the transition came from (the mock-app trace)" do
    # index → add_device → back → splash: back from splash must land
    # on index (the page splash was opened from), NOT add_device —
    # the walked-back forward entries do not survive a fresh
    # navigate.
    ctx = Egui::Context.new
    r = ctx.router
    r.route_to("main/index")
    r.route_to("main/add_device")
    r.back
    r.current.page_id.should eq("main/index")
    r.route_to("main/splash")
    r.current.page_id.should eq("main/splash")
    Egui::NavHistory.journal.map(&.page_id)
      .should eq(["main/root", "main/index", "main/splash"])
    r.back
    r.current.page_id.should eq("main/index")
  end

  it "the journal is a ring of the last ROUTE_LIMIT transitions" do
    ctx = Egui::Context.new
    r = ctx.router
    12.times { |i| r.route_to("main/p#{i}") }
    Egui::NavHistory.journal.size.should eq(Egui::NavHistory::ROUTE_LIMIT)
    # The root shifted out — back walks exactly LIMIT-1 steps.
    steps = 0
    while r.can_back?
      r.back
      steps += 1
    end
    steps.should eq(Egui::NavHistory::ROUTE_LIMIT - 1)
    # And forward walks them all back.
    while r.can_forward?
      r.forward
    end
    r.current.page_id.should eq("main/p11")
  end

  it "modals are not history: back dismisses, forward waits, navigate closes" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran) # frame 1: the app registers main/confirm as modal

    ctx.router.route_to("main/settings")
    ctx.router.route_to("main/confirm")
    ctx.router.current.page_id.should eq("main/confirm")

    ctx.router.back # dismisses the dialog — no forward entry appears
    ctx.router.current.page_id.should eq("main/settings")
    ctx.router.can_forward?.should be_false

    # Navigating to a page from a dialog closes the dialog.
    ctx.router.route_to("main/confirm")
    ctx.router.route_to("main/help")
    ctx.router.current.page_id.should eq("main/help")
    ctx.router.back
    ctx.router.current.page_id.should eq("main/settings")
    ctx.router.back
    ctx.router.current.should eq(Egui::Route.root)
  end

  it "the mouse X1/X2 side buttons drive the router (not the page)" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    anywhere = Egui::Pos2.new(400.0, 300.0)
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(anywhere, :extra1),
                          Egui::Event.pointer_released(anywhere, :extra1)])
    ctx.router.current.should eq(Egui::Route.root) # X1 = back

    routed_app(ctx, ran, [Egui::Event.pointer_pressed(anywhere, :extra2),
                          Egui::Event.pointer_released(anywhere, :extra2)])
    ctx.router.current.page_id.should eq("main/settings") # X2 = forward
  end

  it "the X1 back button dismisses an open modal (routed pages only)" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/confirm")

    routed_app(ctx, ran, [Egui::Event.pointer_pressed(Egui::Pos2.new(400.0, 300.0), :extra1)])
    ctx.router.current.page_id.should eq("main/root")
    ctx.router.can_forward?.should be_false # the modal left no entry
  end

  it "Alt+Left / Alt+Right navigate (and are not stolen by focus nav)" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    alt = Egui::Modifiers.new(alt: true)
    routed_app(ctx, ran, [Egui::Event.key_pressed(Egui::KeyCode::Left, alt)])
    ctx.router.current.should eq(Egui::Route.root)
    routed_app(ctx, ran, [Egui::Event.key_pressed(Egui::KeyCode::Right, alt)])
    ctx.router.current.page_id.should eq("main/settings")
  end

  it "a trackpad horizontal swipe navigates; momentum tail never double-fires" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # Natural scrolling: fingers LEFT (the user's "swipe left = back"
    # convention) → positive scroll.x, GESTURE phase (fingers on the
    # glass). 5 sapp units = 50 points — past the commit threshold.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(5.0, 0.0), true, gesture: true)])
    ctx.router.current.should eq(Egui::Route.root) # swipe back fired

    # The OS momentum tail streams after lift-off — the gesture is in
    # the consumed phase, an immediate reversed swipe (a forward
    # intent, fingers still implied on the glass) must do nothing.
    2.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(-6.0, 0.0), true, momentum: true)])
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(-6.0, 0.0), true, gesture: true)])
    end
    ctx.router.current.should eq(Egui::Route.root)

    # The fingers lift (the terminal event) — the gesture is over…
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.zero, true, ended: true)])
    routed_app(ctx, ran)
    # …and the fingers-right swipe (scroll.x < 0) → forward.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(-5.0, 0.0), true, gesture: true)])
    ctx.router.current.page_id.should eq("main/settings")
  end

  it "a fresh touch during the momentum tail restarts the gesture" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")
    ctx.router.route_to("main/help")

    # A back swipe commits…
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(5.0, 0.0), true, gesture: true)])
    ctx.router.current.page_id.should eq("main/settings")
    # …the momentum tail streams (fingers lifted — no began bit)…
    2.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(6.0, 0.0), true, momentum: true)])
    end
    # …leftover same-gesture motion is swallowed…
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(-5.0, 0.0), true, gesture: true)])
    ctx.router.current.page_id.should eq("main/settings")
    # …but a NEW touch (began) restarts even mid-tail: the reversed
    # swipe navigates forward immediately.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(-5.0, 0.0), true,
        gesture: true, began: true)])
    ctx.router.current.page_id.should eq("main/help")
  end

  it "vertical scroll, imprecise wheels and opt-out never swipe" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # A precise but y-dominant stream (scrolling) — no navigation.
    5.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(-20.0, -100.0), true, gesture: true)])
    end
    ctx.router.current.page_id.should eq("main/settings")

    # A notched horizontal wheel tilt is not a swipe either.
    5.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(-80.0, 0.0), false)])
    end
    ctx.router.current.page_id.should eq("main/settings")

    # Opt-out: even a clean horizontal precise swipe does nothing.
    ctx.router.trackpad_swipe = false
    5.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(-80.0, 0.0), true, gesture: true)])
    end
    ctx.router.current.page_id.should eq("main/settings")
  end

  it "the edge indicator tracks the fingers: holds through a pause, vanishes on lift" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # The hill is a triangle fan — a black triangle with a vertex at
    # the very edge (x < 1) is its foot.
    hill = ->do
      ctx.painter.commands.select(Egui::TriCmd)
        .find { |t| t.fill.r == 0 && t.fill.g == 0 &&
                     {t.a, t.b, t.c}.any? { |p| p.x < 1.0 &&
                                                  (p.y - 300.0).abs < 150.0 } }
    end

    # A small back-intent drag: +0.4 sapp units = 4 points (below the
    # flick velocity, far from the 80-point commit) — no navigation
    # yet, but the left-edge preview hill is on screen.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(0.4, 0.0), true, gesture: true)])
    ctx.router.current.page_id.should eq("main/settings")
    hill.call.should_not be_nil

    # THE point of the stateful gesture: the fingers rest on the glass
    # (eventless frames — a pause emits NO scroll events) and the hill
    # HOLDS instead of vanishing.
    5.times { routed_app(ctx, ran) }
    hill.call.should_not be_nil

    # The fingers lift far short of the toss distance: the hill is
    # gone on the very next frame — no snap-back animation.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.zero, true, ended: true)])
    routed_app(ctx, ran)
    hill.call.should be_nil
  end

  it "a light toss released past half the threshold still commits" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # 50 points of slow drag (below the 80-point commit), then the
    # fingers lift — past the toss distance (40 pt) it navigates.
    10.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(0.5, 0.0), true, gesture: true)])
    end
    ctx.router.current.page_id.should eq("main/settings")
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.zero, true, ended: true)])
    ctx.router.current.should eq(Egui::Route.root)
  end

  it "a light flick commits on velocity, not distance" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # 15 points in ONE frame — above the flick velocity: commits
    # immediately, though the accumulated distance is far below the
    # commit threshold. This is the browser feel: a quick flick never
    # has to travel the full distance.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(1.5, 0.0), true, gesture: true)])
    ctx.router.current.should eq(Egui::Route.root)
  end

  it "a diagonal blip mid-gesture does not wipe the swipe accumulator" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # Eight 9-point frames (below the flick velocity — a deliberate
    # slow drag) with a y-dominant blip between the first two: the
    # gesture only has to stay MOSTLY horizontal — a wipe on every
    # blip is why slightly-diagonal swipes never committed.
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(0.9, 0.0), true, gesture: true)])
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(0.1, -10.0), true, gesture: true)])
    7.times do
      routed_app(ctx, ran,
        [Egui::Event.scroll(Egui::Vec2.new(0.9, 0.0), true, gesture: true)])
    end
    ctx.router.current.page_id.should eq("main/settings") # 72pt — not yet
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(0.9, 0.0), true, gesture: true)])
    ctx.router.current.should eq(Egui::Route.root) # 81pt — committed
  end

  it "a touch edge pan navigates on RELEASE past 30% of the width; a vertical pan does not" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    start = Egui::Pos2.new(5.0, 300.0) # inside the left edge zone
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(start, from_touch: true)])

    # Mostly-vertical drag (a scroll), released — never navigates.
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(30.0, 500.0), from_touch: true),
       Egui::Event.pointer_released(Egui::Pos2.new(30.0, 500.0), from_touch: true)])
    ctx.router.current.page_id.should eq("main/settings")

    # Cross the commit distance (30% of 800 = 240 points): the drag
    # ALONE holds the page — only the release commits.
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(start, from_touch: true)])
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(260.0, 310.0), from_touch: true)])
    ctx.router.current.page_id.should eq("main/settings") # still holding
    routed_app(ctx, ran,
      [Egui::Event.pointer_released(Egui::Pos2.new(260.0, 310.0), from_touch: true)])
    ctx.router.current.should eq(Egui::Route.root)

    # Released short of the threshold — snaps back, no navigation.
    ctx.router.route_to("main/settings")
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(start, from_touch: true)])
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(150.0, 310.0), from_touch: true),
       Egui::Event.pointer_released(Egui::Pos2.new(150.0, 310.0), from_touch: true)])
    ctx.router.current.page_id.should eq("main/settings")

    # A mouse drag from the edge is NOT a gesture — nothing latched.
    ctx.router.route_to("main/settings")
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(start)])
    routed_app(ctx, ran, [Egui::Event.pointer_moved(Egui::Pos2.new(200.0, 310.0)),
                          Egui::Event.pointer_released(Egui::Pos2.new(200.0, 310.0))])
    ctx.router.current.page_id.should eq("main/settings")
  end

  it "system gesture navigation owns the edges: the touch pan stays off" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    ctx.system_gesture_nav = true # the Android probe reported gesture nav
    routed_app(ctx, ran)
    ctx.router.route_to("main/settings")

    # The same press + past-threshold release that pops the page in the
    # spec above — here nothing latches, nothing navigates.
    start = Egui::Pos2.new(5.0, 300.0)
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(start, from_touch: true)])
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(260.0, 310.0), from_touch: true),
       Egui::Event.pointer_released(Egui::Pos2.new(260.0, 310.0), from_touch: true)])
    ctx.router.current.should eq(Egui::Route.parse("main/settings"))

    # Without the flag the in-app gesture is back on (desktops never
    # set it — the spec above proves the normal path).
    ctx.system_gesture_nav = false
    ctx.router.route_to("main/help")
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(start, from_touch: true)])
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(260.0, 310.0), from_touch: true),
       Egui::Event.pointer_released(Egui::Pos2.new(260.0, 310.0), from_touch: true)])
    ctx.router.current.should eq(Egui::Route.parse("main/settings"))
  end

  it "the gesture preview only shows where the gesture can navigate" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    routed_app(ctx, ran) # fresh journal: [root] — no back, no forward

    # Dead ends on BOTH edges: the pans run past the commit distance
    # (240 pt) but no preview ever appears, and nothing navigates on
    # release — the gesture does not tease a dead transition.
    left = Egui::Pos2.new(5.0, 300.0)
    right = Egui::Pos2.new(795.0, 300.0)
    [{left, 260.0}, {right, 540.0}].each do |start, x|
      routed_app(ctx, ran, [Egui::Event.pointer_pressed(start, from_touch: true)])
      routed_app(ctx, ran,
        [Egui::Event.pointer_moved(Egui::Pos2.new(x, 310.0), from_touch: true)])
      ctx.router.nav_hint.should be_nil
      routed_app(ctx, ran,
        [Egui::Event.pointer_released(Egui::Pos2.new(x, 310.0), from_touch: true)])
    end
    ctx.router.current.should eq(Egui::Route.root)

    # A trackpad back swipe at the journal's bottom previews nothing
    # either (9 pt of drag — far below the commit threshold).
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.new(0.9, 0.0), true, gesture: true, began: true)])
    ctx.router.nav_hint.should be_nil
    routed_app(ctx, ran,
      [Egui::Event.scroll(Egui::Vec2.zero, true, ended: true)]) # gesture over

    # With somewhere to go the SAME gestures preview again.
    ctx.router.route_to("main/settings")
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(left, from_touch: true)])
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(260.0, 310.0), from_touch: true)])
    hint = ctx.router.nav_hint.not_nil!
    hint[:side].should eq(:left)
    hint[:progress].should be > 0.05
    routed_app(ctx, ran,
      [Egui::Event.pointer_released(Egui::Pos2.new(260.0, 310.0), from_touch: true)])
    ctx.router.current.should eq(Egui::Route.root)
    ctx.router.can_forward?.should be_true

    # Forward side — available now: the right-edge pan previews.
    routed_app(ctx, ran, [Egui::Event.pointer_pressed(right, from_touch: true)])
    routed_app(ctx, ran,
      [Egui::Event.pointer_moved(Egui::Pos2.new(540.0, 310.0), from_touch: true)])
    ctx.router.nav_hint.not_nil![:side].should eq(:right)
    routed_app(ctx, ran,
      [Egui::Event.pointer_released(Egui::Pos2.new(540.0, 310.0), from_touch: true)])
    ctx.router.current.page_id.should eq("main/settings")
  end
end

describe Egui::CLI do
  it "extracts --page and passes everything else through" do
    out = Egui::CLI.parse(["--page", "main/settings", "file.txt",
                           "--page=root/root#x"])
    out[:route].should eq("root/root#x") # raw passthrough; the router canonicalizes
    out[:argv].should eq(["file.txt"])
  end

  it "no --page means nil route, argv untouched" do
    out = Egui::CLI.parse(["a.txt", "b.txt"])
    out[:route].should be_nil
    out[:argv].should eq(["a.txt", "b.txt"])
  end

  it "passes unknown app flags through instead of raising" do
    out = Egui::CLI.parse(["--theme", "Light", "a.txt"])
    out[:route].should be_nil
    out[:argv].should eq(["--theme", "Light", "a.txt"])
  end

  it "extracts --lock (and --lock=0 disables)" do
    out = Egui::CLI.parse(["--page", "main/settings", "--lock"])
    out[:route].should eq("main/settings")
    out[:lock].should be_true
    out[:argv].should be_empty

    Egui::CLI.parse(["--lock=0"])[:lock].should be_false
    Egui::CLI.parse(["a.txt"])[:lock].should be_false
  end

  it "extracts --logfps, bare and =<path>, and remembers it module-wide" do
    out = Egui::CLI.parse(["--logfps", "a.txt"])
    out[:logfps].should be_true
    out[:logfps_path].should be_nil
    out[:argv].should eq(["a.txt"])

    out = Egui::CLI.parse(["--logfps=/tmp/fps.txt"])
    out[:logfps].should be_true
    out[:logfps_path].should eq("/tmp/fps.txt")
    out[:argv].should be_empty

    # module-wide survival: a pre-parse by the app still reaches the
    # framework-side re-parse of the cleaned ARGV.
    Egui::CLI.reset
    Egui::CLI.parse(["--logfps"])
    Egui::CLI.parse(["a.txt"])
    Egui::CLI.logfps.should be_true
    Egui::CLI.reset
    Egui::CLI.logfps.should be_nil

    Egui::CLI.parse(["a.txt"])[:logfps].should be_false
  end
end

describe "router navigation lock" do
  it "lock freezes the stack: navigate/back/replace are soft no-ops" do
    ctx = Egui::Context.new
    ctx.router.route_to("main/settings")
    ctx.router.current.page_id.should eq("main/settings")

    ctx.router.lock
    ctx.router.locked?.should be_true
    ctx.router.route_to("main/confirm")
    ctx.router.back
    ctx.router.replace("main/root")
    ctx.router.current.page_id.should eq("main/settings")

    # A locked page keeps rendering even when it "auto-completes" —
    # the navigate its block fires every frame is a no-op.
    ran = {} of String => Bool
    routed_app(ctx, ran)
    ran.keys.should eq(["settings"])

    ctx.router.unlock
    ctx.router.locked?.should be_false
    ctx.router.back
    ctx.router.current.should eq(Egui::Route.root)
  end

  it "lock covers the exml slot idiom: the renderer freezes the nav slots" do
    doc = Egui::Exml.parse(
      %(<page id="root/root"><button text="go" on_click="nav"/></page>)
    )
    rt = Egui::Exml::Runtime.new
    rt.actions["nav"] = ->{ rt.strings["page"] = "sub" }
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    frame = ->{
      ctx.begin_frame(Egui::RawInput.new(ROUTER_SCREEN, [] of Egui::Event,
        0.016))
      renderer.render_routes(ctx, doc, rt)
      ctx.end_frame
    }

    ctx.router.lock
    frame.call # the renderer syncs the standard nav slots to the lock
    rt.frozen?("page").should be_true
    rt.frozen?("tab").should be_true

    # Every write path is a no-op: actions (the nav= idiom)…
    rt.actions["nav"].call
    rt.strings["page"]?.should be_nil
    # …direct writes (floats too — bottom-nav's bind=), scoped writes…
    rt.floats["page"] = 1.0
    rt.floats["page"]?.should be_nil
    scope = Egui::Exml::ScopedRuntime.new(rt)
    scope.strings["page"] = "sub"
    rt.strings["page"]?.should be_nil
    # …and bound-scope echo writes (bind= write-back).
    rt.strings["bound_slot"] = "old"
    bound = Egui::Exml::BoundRuntime.new(rt)
    bound.rebind("bound_slot")
    rt.freeze("bound_slot")
    bound.strings["value"] = "new"
    rt.strings["bound_slot"].should eq("old")

    ctx.router.unlock
    frame.call # the sync releases the standard slots
    rt.frozen?("page").should be_false
    rt.strings["page"] = "sub"
    rt.strings["page"].should eq("sub")
  end
end
