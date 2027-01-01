# Phase 4 overlays (plans/todo/mobile_widgets.md #13–#15): headless
# state-machine and geometry checks — Dialog opens/closes on scrim tap
# and its buttons fire; BottomSheet slides, settles at the bottom
# edge, follows a pull-down drag finger, closes on a flick release,
# springs back on a short pull, re-slides after a dismissal;
# PullToRefresh reserves/collapses its spinner strip and resolves its
# class style keys.

require "spec"
require "../src/egui"
require "../src/egui/containers/bottom_sheet"
require "../src/egui/widgets/dialog"
require "../src/egui/widgets/pull_to_refresh"

SHEET_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(400.0, 600.0))

def sheets_overlay_frame(ctx : Egui::Context,
                  events : Array(Egui::Event) = [] of Egui::Event,
                  time : Float64 = 0.016, &)
  ctx.begin_frame(Egui::RawInput.new(SHEET_SCREEN, events, time))
  yield ctx
  ctx.end_frame
  # CI diagnostics (the Linux runner saw the app screen twice the
  # SHEET_SCREEN width): print the rects once per frame while the
  # platform delta is being hunted; remove when green.
  if ENV["SHEETS_PROBE"]?
    # STDOUT: the spec runner surfaces it in the failure block; STDERR
    # got swallowed by the CI log.
    puts "SHEETS_PROBE input=#{ctx.input.screen_rect} app=#{ctx.app_screen_rect} safe=#{ctx.safe_area}"
  end
end

def sheets_tap_events(at : Egui::Pos2) : Array(Egui::Event)
  [
    Egui::Event.pointer_moved(at),
    Egui::Event.pointer_pressed(at),
    Egui::Event.pointer_released(at),
  ] of Egui::Event
end

# BottomSheet frames until `#show` reports closed (the exit slide is
# animated — the caller keeps calling until it lands). Returns the
# frame count spent, nil if it never closed.
def sheet_run_exit(ctx : Egui::Context, sheet : Egui::BottomSheet,
                   body : Egui::Ui ->, t : Float64, frames : Int32 = 80)
  frames.times do |i|
    closed = false
    sheets_overlay_frame(ctx, time: t + (i + 1) * 0.016) do
      closed = sheet.show(ctx, &body)
    end
    return i + 1 if closed
  end
  nil
end

describe Egui::Dialog do
  it "centers the card and fires the clicked button once" do
    ctx = Egui::Context.new
    dialog = Egui::Dialog.new(title: "Delete file?",
      body: "This cannot be undone.",
      buttons: ["Cancel", "Delete"], id: "d1")
    result = nil
    sheets_overlay_frame(ctx) { result = dialog.show(ctx) }
    result.should be_nil
    sheets_overlay_frame(ctx, time: 0.032) { result = dialog.show(ctx) }
    result.should be_nil

    card = dialog.card_rect.not_nil!
    card.width.should eq 320.0
    if card.center.x != SHEET_SCREEN.width / 2
      raise "SHEETS_PROBE input=#{ctx.input.screen_rect} app=#{ctx.app_screen_rect} safe=#{ctx.safe_area} card=#{card}"
    end
    card.center.x.should eq 200.0
    card.center.y.should be_close(300.0, 0.5)

    # Both buttons laid out in the row: Delete is the LAST button, so
    # its right edge hugs the card's inner padding edge.
    cancel = dialog.button_rect("Cancel").not_nil!
    del = dialog.button_rect("Delete").not_nil!
    del.left.should be > cancel.right
    card.right.should be > del.right
    del.height.should eq 40.0

    sheets_overlay_frame(ctx, sheets_tap_events(del.center), 0.048) do
      result = dialog.show(ctx)
    end
    result.should eq "Delete"
    # Nothing still held: a quiet frame fires nothing.
    sheets_overlay_frame(ctx, time: 0.064) { result = dialog.show(ctx) }
    result.should be_nil
  end

  it "closes on a scrim tap with the SCRIM marker" do
    ctx = Egui::Context.new
    dialog = Egui::Dialog.new(title: "Sign out?",
      body: "You will need to sign in again.",
      buttons: ["Cancel"], id: "d2")
    sheets_overlay_frame(ctx) { dialog.show(ctx) }
    sheets_overlay_frame(ctx, time: 0.032) { dialog.show(ctx) }
    result = nil
    # Top-left corner: outside the centered card.
    sheets_overlay_frame(ctx, sheets_tap_events(Egui::Pos2.new(5.0, 5.0)), 0.048) do
      result = dialog.show(ctx)
    end
    result.should eq Egui::Dialog::SCRIM
  end

  it "caps the button row at three" do
    ctx = Egui::Context.new
    dialog = Egui::Dialog.new(title: "t", body: "b",
      buttons: ["a", "b", "c", "d"], id: "d3")
    sheets_overlay_frame(ctx) { dialog.show(ctx) }
    dialog.button_rect("c").should_not be_nil
    dialog.button_rect("d").should be_nil
  end
end

describe Egui::BottomSheet do
  it "slides up from the edge, settles, and dismisses on a scrim tap" do
    ctx = Egui::Context.new
    sheet = Egui::BottomSheet.new(id: "s1")
    closed = false
    body_ran = false
    body = ->(ui : Egui::Ui) do
      body_ran = true
      ui.label("Filters")
      ui.label("Price range")
      # The trailing nil is load-bearing (see BottomSheet#show): a
      # struct-returning `->` closure coerced to Proc(Ui, Nil) crashed
      # here with SIGBUS in the spec binary — the Crystal sret bug
      # (crystal_bug_reports/). Every body proc below ends the same way.
      nil
    end
    sheets_overlay_frame(ctx) do
      closed = sheet.show(ctx, &body)
    end
    closed.should be_false
    body_ran.should be_true
    # Still rising: the sheet's bottom edge hangs below the screen.
    r1 = sheet.sheet_rect.not_nil!
    r1.width.should eq 400.0
    r1.left.should eq 0.0
    r1.bottom.should be > 600.0

    t = 0.032
    30.times do
      sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
      t += 0.016
    end
    r = sheet.sheet_rect.not_nil!
    r.bottom.should be_close(600.0, 1.0)
    r.top.should be < 600.0
    # Handle bar: top center, inside the reserved strip above the body.
    hr = sheet.handle_rect.not_nil!
    hr.center.x.should eq 200.0
    hr.width.should eq 36.0
    hr.height.should eq 4.0
    hr.top.should be >= r.top
    hr.bottom.should be <= r.top + 32.0

    # A quiet frame: no dismissal.
    quiet = false
    sheets_overlay_frame(ctx, time: t) { quiet = sheet.show(ctx, &body) }
    quiet.should be_false

    # Tap the top-left corner — the scrim, outside the sheet. The
    # exit slide STARTS (not closed yet: the sheet animates down
    # while the caller keeps calling), then `#show` reports true the
    # frame it lands.
    sheets_overlay_frame(ctx, sheets_tap_events(Egui::Pos2.new(5.0, 5.0)), t + 0.016) do
      quiet = sheet.show(ctx, &body)
    end
    quiet.should be_false
    sheet_run_exit(ctx, sheet, body, t + 0.016).should_not be_nil
  end

  it "re-opens with a fresh slide after a scrim dismissal" do
    ctx = Egui::Context.new
    sheet = Egui::BottomSheet.new(id: "s2")
    body = ->(ui : Egui::Ui) { ui.label("Sort by"); nil }
    t = 0.016
    32.times do
      sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
      t += 0.016
    end
    sheet.sheet_rect.not_nil!.bottom.should be_close(600.0, 1.0)

    # Dismiss (animated), then re-open: the very first frame is
    # mid-slide again (bottom edge below the screen), not a snap at
    # the settled spot.
    sheets_overlay_frame(ctx, sheets_tap_events(Egui::Pos2.new(5.0, 5.0)), t) do
      sheet.show(ctx, &body).should be_false
    end
    t += 0.016
    spent = sheet_run_exit(ctx, sheet, body, t).should_not be_nil
    t += spent * 0.016
    sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
    sheet.sheet_rect.not_nil!.bottom.should be > 600.0
    # And it settles again.
    30.times do
      t += 0.016
      sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
    end
    sheet.sheet_rect.not_nil!.bottom.should be_close(600.0, 1.0)
  end

  it "follows the finger down and closes on a drag release" do
    ctx = Egui::Context.new
    sheet = Egui::BottomSheet.new(id: "s4")
    body = ->(ui : Egui::Ui) { ui.label("Filters"); nil }
    t = 0.016
    32.times do
      sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
      t += 0.016
    end
    settled = sheet.sheet_rect.not_nil!
    settled.bottom.should be_close(600.0, 1.0)

    # Grab the handle strip (press) and pull straight down 150px —
    # the sheet follows the finger: its bottom edge leaves the screen
    # by roughly the pulled distance.
    grab = Egui::Pos2.new(200.0, settled.top + 16.0)
    sheets_overlay_frame(ctx, [Egui::Event.pointer_moved(grab),
      Egui::Event.pointer_pressed(grab)], t) { sheet.show(ctx, &body) }
    t += 0.016
    cur = grab
    5.times do
      cur = Egui::Pos2.new(grab.x, cur.y + 30.0)
      sheets_overlay_frame(ctx, [Egui::Event.pointer_moved(cur)], t) do
        sheet.show(ctx, &body)
      end
      t += 0.016
    end
    pulled = sheet.sheet_rect.not_nil!
    # 150px down a ~60px sheet: t clamps to 0 — the sheet rides fully
    # below the settled spot, bottom = screen + its own height.
    pulled.bottom.should be > 600.0 + settled.height * 0.95
    pulled.top.should be > settled.top

    # Release: the pull (and the flick) dismisses — the animated exit
    # runs and `#show` reports closed.
    sheets_overlay_frame(ctx, [Egui::Event.pointer_released(cur)], t) do
      sheet.show(ctx, &body).should be_false
    end
    t += 0.016
    sheet_run_exit(ctx, sheet, body, t).should_not be_nil
  end

  it "springs back when the pull is short and slow" do
    ctx = Egui::Context.new
    sheet = Egui::BottomSheet.new(id: "s5")
    body = ->(ui : Egui::Ui) { ui.label("Filters"); nil }
    t = 0.016
    32.times do
      sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
      t += 0.016
    end
    settled = sheet.sheet_rect.not_nil!

    # A short slow pull (10px, one step): released under the 30%
    # threshold with no flick → back to the settled spot, and `#show`
    # never reports closed.
    grab = Egui::Pos2.new(200.0, settled.top + 16.0)
    sheets_overlay_frame(ctx, [Egui::Event.pointer_moved(grab),
      Egui::Event.pointer_pressed(grab)], t) { sheet.show(ctx, &body) }
    t += 0.016
    moved = Egui::Pos2.new(grab.x, grab.y + 10.0)
    sheets_overlay_frame(ctx, [Egui::Event.pointer_moved(moved)], t) do
      sheet.show(ctx, &body)
    end
    t += 0.016
    sheets_overlay_frame(ctx, [Egui::Event.pointer_released(moved)], t) do
      sheet.show(ctx, &body).should be_false
    end
    t += 0.016
    closed = false
    80.times do
      sheets_overlay_frame(ctx, time: t) { closed = sheet.show(ctx, &body) }
      t += 0.016
    end
    closed.should be_false
    sheet.sheet_rect.not_nil!.bottom.should be_close(600.0, 2.0)
  end

  it "honors the bottom_sheet class style keys" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("bottom_sheet", Egui::StyleVars{
      "corner_radius"  => 20.0,
      "handle_width"   => 48.0,
      "handle_height"  => 6.0,
      "slide_response" => 0.1,
    })
    sheet = Egui::BottomSheet.new(id: "s3")
    body = ->(ui : Egui::Ui) { ui.label("x"); nil }
    t = 0.016
    40.times do
      sheets_overlay_frame(ctx, time: t) { sheet.show(ctx, &body) }
      t += 0.016
    end
    hr = sheet.handle_rect.not_nil!
    hr.width.should eq 48.0
    hr.height.should eq 6.0
  end

  it "confines to the app screen when an inspector panel is open" do
    ctx = Egui::Context.new
    # The driver's frame prologue: inspectors bite #available_rect
    # before the app runs (Context#pump_inspectors). A 560-wide window
    # with the pages inspector's 220 column open leaves a 340-wide app
    # screen — the sheet must stay inside it, not span the window.
    ctx.inspector_enabled = true
    ctx.inspector.not_nil!.open = false
    ctx.pages_inspector.open = true

    sheet = Egui::BottomSheet.new(id: "insp")
    sheet.open
    dialog = Egui::Dialog.new(title: "t", body: "b", buttons: ["OK"],
      id: "d_insp")
    body = ->(ui : Egui::Ui) { ui.label("x"); nil }

    # The inspector footprints live in class-level Display chrome —
    # close the panel and re-pump so later specs (display_spec) see a
    # clean zero, whatever order the suite runs in.
    begin
      t = 0.016
      10.times do
        ctx.begin_frame(Egui::RawInput.new(SHEET_SCREEN, [] of Egui::Event, t))
        ctx.pump_inspectors
        sheet.show(ctx, &body)
        dialog.show(ctx)
        ctx.end_frame
        t += 0.016
      end

      ctx.app_screen_rect.width.should be_close(180.0, 0.5)
      sheet_rect = sheet.sheet_rect.not_nil!
      sheet_rect.left.should be_close(SHEET_SCREEN.left, 0.5)
      sheet_rect.right.should be_close(SHEET_SCREEN.right - 220.0, 0.5)
      handle = sheet.handle_rect.not_nil!
      handle.center.x.should be_close(sheet_rect.center.x, 0.5)

      card = dialog.card_rect.not_nil!
      card.center.x.should be_close(ctx.app_screen_rect.center.x, 0.5)
      card.right.should be <= ctx.app_screen_rect.right
    ensure
      ctx.pages_inspector.open = false
      ctx.pump_inspectors
    end
  end
end

describe Egui::PullToRefresh do
  it "reserves the strip while refreshing and collapses when idle" do
    ctx = Egui::Context.new
    idle_r = nil
    busy_r = nil
    sheets_overlay_frame(ctx) do
      ctx.window("demo") do |ui|
        idle_r = ui.pull_to_refresh(false, id: "ptr").rect
      end
    end
    idle_r.not_nil!.height.should eq 0.0
    expected_w = 0.0
    sheets_overlay_frame(ctx) do
      ctx.window("demo") do |ui|
        expected_w = ui.available_width
        busy_r = ui.pull_to_refresh(true, id: "ptr",
          label: "Refreshing…").rect
      end
    end
    busy_r.not_nil!.height.should eq 56.0
    busy_r.not_nil!.width.should eq expected_w
  end

  it "resolves the pull_to_refresh class style keys" do
    ctx = Egui::Context.new
    ctx.stylesheet.rule("pull_to_refresh", Egui::StyleVars{
      "strip_height" => 80.0,
      "spinner_size" => 32.0,
    })
    r = nil
    sheets_overlay_frame(ctx) do
      ctx.window("demo") do |ui|
        r = ui.pull_to_refresh(true, id: "ptr2").rect
      end
    end
    r.not_nil!.height.should eq 80.0
  end

  it "keeps the flow: content below the strip advances past it" do
    ctx = Egui::Context.new
    below = nil
    sheets_overlay_frame(ctx) do
      ctx.window("demo") do |ui|
        ui.pull_to_refresh(true, id: "ptr3")
        below = ui.label("list item").rect
      end
    end
    below.not_nil!.top.should be > 56.0
  end
end
