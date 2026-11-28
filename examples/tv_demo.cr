# Android TV / D-pad navigation demo.
#
# Runs on the desktop too (arrows + Enter + Escape) — the exact same
# engine path the TV remote drives: DPAD arrows → KeyCode::Left/…,
# DPAD_CENTER / gamepad A → Enter (vendor/sokol/sokol_app.h), BACK →
# Escape (see the BACK arbitration patch: sokol turns BACK into an
# Escape key event and counts it; the driver quits only when the app
# leaves the Escape unconsumed).
#
# What it exercises (Memory#tv_navigation, enabled below):
#   * auto-focus: the first focusable on screen always holds focus
#     (startup, tab switches, focus lost when a widget disappears);
#   * geometric D-pad focus moves (navigate_focus), popups included;
#   * Enter/Space clicks the focused click-only focusable (remote OK);
#   * ScrollArea scrolls the focused card into view.
#
# Layout: top tab bar, left rail, a card grid in a ScrollArea, a
# "Now Playing" bar and a key-event strip at the bottom — the strip is
# the live-test companion: it shows what actually arrives from the
# remote on the TV.

require "../src/egui/driver_selector"

class TvDemoApp < Egui::App
  TABS       = {"Home", "Movies", "Series", "Live"}
  RAIL       = {"Featured", "New", "Popular", "My list", "Downloads"}
  CARD_W     = 300.0
  CARD_H     = 168.0
  CARD_GAP   = 24.0
  PER_ROW    = 5
  ROWS       = 4
  ACCENT     = Egui::Color32.rgb(80, 170, 255)
  BG         = Egui::Color32.rgb(18, 20, 28)
  BG_CARD    = Egui::Color32.rgb(38, 42, 56)
  BG_CARD_HI = Egui::Color32.rgb(58, 64, 86)
  TEXT       = Egui::Color32.rgb(230, 233, 240)
  TEXT_DIM   = Egui::Color32.rgb(140, 146, 160)

  # One tab's card grid: deterministic pseudo-random titles + tint so
  # the layout is stable frame to frame (no per-frame allocation churn
  # from a real PRNG).
  private def cards_for(tab : Int32) : Array({String, Int32})
    seed = (tab + 1) * 7
    (0...ROWS * PER_ROW).map do |i|
      hue = (seed * 31 + i * 47) % 360
      {"#{TABS[tab]} item #{i + 1}", hue}
    end
  end

  @tab : Int32 = 0
  @rail : Int32 = 0
  @selected : Int32? = nil
  @playing : Bool = false
  # Last key presses (bottom HUD): the live-test companion.
  @key_log = [] of String

  def update(ctx : Egui::Context) : Nil
    # TV navigation mode: auto-focus + OK-clicks + focus scroll-into-view.
    ctx.memory.tv_navigation = true

    log_keys(ctx)

    # BACK (Escape): close the player first, then quit at the root.
    if ctx.input.key_pressed?(Egui::KeyCode::Escape) &&
       ctx.input.consume_key(Egui::KeyCode::Escape)
      if @playing
        @playing = false
      elsif @selected
        @selected = nil
      else
        Egui::SystemPorts::Quit.quit!
      end
    end

    # ── top bar: app title + tabs ─────────────────────────────────
    ctx.top_panel("tv_top", height: 72.0) do |ui|
      bar = ui.max_rect
      ui.painter.rect(bar, 0.0, BG, nil)
      ui.painter.text(Egui::Pos2.new(bar.left + 32.0, bar.top + 24.0),
        "egui.cr TV", 24.0, ACCENT)
      TABS.each_with_index do |name, t|
        rect = Egui::Rect.from_min_size(
          Egui::Pos2.new(bar.left + 220.0 + t * 132.0, bar.top + 16.0),
          Egui::Vec2.new(120.0, 40.0))
        resp = ui.interact(rect, Egui::Id.from("tv/tab/#{name}"),
          Egui::Sense.click | Egui::Sense::Focusable)
        focused = resp.has_focus?
        fill = t == @tab ? BG_CARD_HI : BG_CARD
        ui.painter.rect(rect, 10.0, fill, nil)
        ui.painter.text(Egui::Pos2.new(rect.left + 20.0, rect.top + 11.0),
          name, 16.0, focused ? TEXT : TEXT_DIM)
        focus_ring(ui, rect) if focused
        if resp.clicked?
          @tab = t
          @selected = nil
          @playing = false
        end
      end
    end

    # ── left rail ──────────────────────────────────────────────────
    ctx.side_panel(:left, "tv_rail", width: 240.0) do |ui|
      panel = ui.max_rect
      ui.painter.rect(panel, 0.0, BG, nil)
      RAIL.each_with_index do |name, r|
        rect = Egui::Rect.from_min_size(
          Egui::Pos2.new(panel.left + 16.0, panel.top + 96.0 + r * 56.0),
          Egui::Vec2.new(panel.width - 32.0, 44.0))
        resp = ui.interact(rect, Egui::Id.from("tv/rail/#{name}"),
          Egui::Sense.click | Egui::Sense::Focusable)
        focused = resp.has_focus?
        on = r == @rail
        ui.painter.rect(rect, 10.0,
          focused || on ? BG_CARD_HI : BG_CARD, on ? ACCENT : nil, 2.0)
        ui.painter.text(Egui::Pos2.new(rect.left + 16.0, rect.top + 12.0),
          name, 16.0, focused || on ? TEXT : TEXT_DIM)
        focus_ring(ui, rect) if focused
        @rail = r if resp.clicked?
      end
    end

    # ── card grid ──────────────────────────────────────────────────
    ctx.central_panel("tv_main") do |ui|
      ui.painter.rect(ui.max_rect, 0.0, BG, nil)
      cards = cards_for(@tab)
      Egui::ScrollArea.new(id: Egui::Id.from("tv/grid")).show(ui) do |scroll|
        cards.each_with_index.each_slice(PER_ROW) do |row|
          scroll.horizontal(wrap: false) do |h|
            row.each do |(title, hue), i|
              card(h, i, title, hue)
            end
          end
        end
      end
    end

    # ── bottom: "Now Playing" + key-event strip ────────────────────
    ctx.bottom_panel("tv_bottom", height: 56.0) do |ui|
      bar = ui.max_rect
      ui.painter.rect(bar, 0.0, BG, nil)
      if @playing && (sel = @selected)
        title = cards_for(@tab)[sel][0]
        ui.painter.text(Egui::Pos2.new(bar.left + 32.0, bar.top + 18.0),
          "Now playing: #{title}", 16.0, ACCENT)
        ui.painter.text(Egui::Pos2.new(bar.left + 480.0, bar.top + 18.0),
          "OK pauses, BACK stops", 14.0, TEXT_DIM)
      else
        ui.painter.text(Egui::Pos2.new(bar.left + 32.0, bar.top + 18.0),
          "D-pad moves focus · OK activates · BACK closes/quits", 16.0,
          TEXT_DIM)
      end
      # The remote events that actually arrived — the live-test HUD.
      unless @key_log.empty?
        ui.painter.text(Egui::Pos2.new(bar.right - 360.0, bar.top + 20.0),
          @key_log.last, 13.0, ACCENT)
      end
    end
  end

  # A focusable, OK-activatable card. TV visuals: the focused card
  # lifts (brighter fill + accent ring outside the rect + slightly
  # scaled title), the selected one carries the accent border.
  private def card(ui : Egui::Ui, i : Int32, title : String, hue : Int32) : Nil
    rect = ui.allocate_at_least(Egui::Vec2.new(CARD_W, CARD_H))
    resp = ui.interact(rect, Egui::Id.from("tv/card/#{@tab}/#{i}"),
      Egui::Sense.click | Egui::Sense::Focusable)
    focused = resp.has_focus?
    on = @selected == i

    tint = Egui::Hsva.new(hue.to_f64 / 360.0, 0.45,
      focused ? 0.42 : 0.30, 1.0).to_color
    ui.painter.rect(rect, 12.0, tint, on ? ACCENT : nil, 3.0)
    # A darker plate for the text so the label reads on any tint.
    plate = Egui::Rect.from_min_size(
      Egui::Pos2.new(rect.left, rect.top + CARD_H - 56.0),
      Egui::Vec2.new(rect.width, 56.0))
    ui.painter.rect(plate, 12.0,
      Egui::Color32.new(12, 14, 20, 200), nil)
    ui.painter.text(Egui::Pos2.new(rect.left + 16.0, rect.top + CARD_H - 44.0),
      title, 17.0, TEXT)
    ui.painter.text(Egui::Pos2.new(rect.left + 16.0, rect.top + CARD_H - 22.0),
      @playing && on ? "playing" : "OK to play", 12.0,
      on ? ACCENT : TEXT_DIM)

    focus_ring(ui, rect) if focused

    if resp.clicked?
      if @selected == i
        @playing = !@playing
      else
        @selected = i
        @playing = true
      end
    end
  end

  # The 10-foot focus ring: 4pt accent stroke OUTSIDE the rect.
  private def focus_ring(ui : Egui::Ui, rect : Egui::Rect) : Nil
    ui.painter.rect(rect.expand(3.0), 12.0, nil, ACCENT, 4.0)
  end

  private def log_keys(ctx : Egui::Context) : Nil
    ctx.input.keys_pressed.each do |k|
      @key_log << "#{k} #{"%.3f" % ctx.input.time}"
      @key_log.shift if @key_log.size > 8
    end
  end
end

Egui.run(TvDemoApp.new, title: "egui.cr — TV",
  device_type: :tv, inspector: :hidden)
