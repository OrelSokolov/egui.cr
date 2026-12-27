# The abstract inspector — the shared half of every debug panel (the
# concrete ones: inspector.cr "element" inspector, pages_inspector.cr
# pages inspector). Whatever a panel SHOWS, it APPEARS the same way:
#
#   * a DevTools-styled panel riding its own z=98 layer ABOVE app
#     windows (but under its own popups z=99 and tooltips z=100),
#     docked to a screen edge — a right column or a bottom strip —
#     biting #available_rect BEFORE the app's own panels (drivers call
#     Context#pump_inspectors right after begin_frame). Like Chrome
#     DevTools, an app modal never covers or blocks it: the panel rides
#     the Foreground ORDER (the modal gate in Memory#interact blocks
#     everything below that order), while the app's screen — the window
#     minus the panels — is `Context#app_screen_rect` AND
#     `#visible_screen.rect` (the panels' footprint is carved into the
#     transform as its chrome, see VisibleScreen): every screen-anchored
#     thing the app does stays inside it. The panels' OWN popups opt
#     back into the whole window through `Context#with_chrome_screen`
#     (the frame pump runs them before the carve, end_frame after it
#     wraps them);
#   * the RESIZE arithmetic. A FORCED (device-emulated) window grows
#     by the panel's footprint (Display#chrome_width / #chrome_height —
#     the SUM across every open inspector, Context#sync_inspector_chrome)
#     so the app area keeps the mode's true size. An UNFORCED window
#     does not belong to the emulation, so the real window is grown on
#     the panel's axis instead, on every (open, dock) TRANSITION, and
#     restored on close (#fit_free_window).
#
# A subclass declares its panel's identity and geometry (panel_key /
# panel_width / panel_height) and paints itself (#render_header rows +
# #render_body). Per-inspector input behavior — the element inspector's
# F12 toggle and right-click pick detection — rides an overridden
# #before_update that calls `super`.

module Egui
  abstract class BaseInspector
    getter ctx : Context
    # Where the panel lives: a right column or a bottom strip.
    property dock : Symbol                 # :right | :bottom
    property? open : Bool

    # The panel rides its own layer ABOVE app windows (z=98 vs
    # Middle/windows z=50) — a debug tool must never be covered — but
    # under its own popups (z=99) and tooltips (z=100).
    PANEL_Z = 98

    # The panel's OWN skin — DevTools dark, whatever theme the app
    # runs. An app may patch ctx.style halfway (light fills over a dark
    # preset's controls) or run a light preset outright — the debug
    # tool must neither inherit that soup nor flip with the app: it
    # always looks the same, like Chrome DevTools. ONE shared instance
    # on purpose: paint-cache keys fold the resolved style objects'
    # identity, so a per-frame rebuild would thrash the cache. The
    # panel's class-rule EDITING still reads the app's sheet —
    # Context#app_stylesheet (see Inspector's tabs).
    INSPECTOR_THEME : Theme = DefaultTheme.dark

    # Free-window fit state (see #fit_free_window): the last applied
    # (open, dock) key and the window size to restore on close.
    @win_key : {Bool, Symbol}? = nil
    @win_restore : {Int32, Int32}? = nil

    def initialize(@ctx : Context)
      @dock = :right
      @open = true
    end

    # --- subclass contract ---------------------------------------------------

    # The panel's identity: the side/bottom panel id AND the layer name
    # ("inspector" → the "inspector_panel" layer). Unique per inspector.
    abstract def panel_key : String

    # The right-dock column width.
    abstract def panel_width : Float64

    # The bottom-dock strip height.
    abstract def panel_height : Float64

    # The pinned header rows (title, actions, tabs).
    abstract def render_header(ui : Ui) : Nil

    # The body below the header. In the bottom dock this runs inside
    # the panel's own scroll_area (the header rows stay pinned); in the
    # right dock Context#panel_ui's auto-scroll takes the overflow.
    abstract def render_body(ui : Ui) : Nil

    # --- frame hook -----------------------------------------------------------

    # The driver's pre-update hook (Context#pump_inspectors): sync the
    # resize arithmetic, then bite the screen edge before the app's own
    # panels. Runs with the panel closed too — closing must re-sync the
    # footprint back to zero (and F12-style toggles land here first).
    def before_update : Nil
      @ctx.sync_inspector_chrome
      fit_free_window
      render_panel if open?
    end

    # The panel itself: the DevTools background (a DISTINCT fill —
    # `panel_fill` blended 5.5% toward the text color) on the inspector
    # layer, docked to the screen edge. The WHOLE panel renders under
    # #INSPECTOR_THEME (Context#with_theme) — style and class rules —
    # so every control in it (buttons, selects, text edits, the tree
    # nodes) carries the DevTools look whatever the app's theme is.
    def render_panel : Nil
      @ctx.with_theme(INSPECTOR_THEME) do
        v = @ctx.style.visuals
        fill = v.fade_color(v.panel_fill, 0.055)
        if @dock == :right
          # A top-down panel gets its own auto-scroll from
          # Context#panel_ui, so the body needs no nested scroll_area —
          # the overflow is the panel's business.
          @ctx.side_panel(:right, panel_key, width: panel_width,
            layer: layer, fill: fill) do |ui|
            render_header(ui)
            render_body(ui)
          end
        else
          # The bottom strip keeps the header rows pinned — the body
          # wraps in its own scroll_area.
          @ctx.bottom_panel(panel_key, height: panel_height,
            layer: layer, fill: fill) do |ui|
            render_header(ui)
            ui.scroll_area { |body| render_body(body) }
          end
        end
      end
    end

    # The panel's layer: Foreground ORDER at z=98, one Id per panel_key
    # so two open inspectors never fight over a layer id. The order is
    # the modal gate's key (Memory#interact blocks every non-Foreground
    # layer while a modal is open): on Foreground the panel stays
    # clickable under an app modal — a review is captured FROM the
    # modal (ReviewInspector), the element inspector keeps editing.
    # Paint order is the z alone, so the panel still paints under the
    # the app's popups; those anchor to the app's screen
    # (`Context#visible_screen.rect` == #app_screen_rect) and never
    # reach the panel's column.
    def layer : LayerId
      LayerId.new(Order::Foreground, Id.from("#{panel_key}_panel"), z: PANEL_Z)
    end

    # Grow the real window for the panel when the mode is NOT forced
    # (a forced one grows through the Display footprint — see
    # #before_update): on every (open, dock) TRANSITION — not every
    # frame, so a manual resize sticks while the panel is open — the
    # window gains the panel's size along the dock axis (right →
    # width, bottom → height), clamped to the screen when there is no
    # room. Closing or re-docking restores the size the window had
    # before the panel first grew it. Per-panel state: with TWO
    # inspectors open each grows/restores on its own transitions — a
    # debug-tool approximation, exact bookkeeping would need one shared
    # grower.
    private def fit_free_window : Nil
      return if Display.forced?
      key = {open?, @dock}
      return if key == @win_key
      @win_key = key
      return if SystemPorts::Window.fullscreen?
      # The window's FRAME size (title bar included) — the units
      # set_size speaks; the content-sized screen_rect would shrink the
      # window by the title bar on every write. Headless / no port: the
      # content rect is the only approximation available.
      size = SystemPorts::Window.size || @ctx.input.screen_rect.size
      return if size.x <= 0.0 || size.y <= 0.0
      # A re-dock grows from the user's own size; closing lands back
      # on it — restore first, then apply the new delta.
      if (base = @win_restore)
        SystemPorts::Window.set_size(base[0], base[1])
        size = Vec2.new(base[0].to_f64, base[1].to_f64)
      end
      if open?
        @win_restore = {size.x.round.to_i, size.y.round.to_i}
        w = (size.x + (@dock == :right ? panel_width : 0.0)).round.to_i
        h = (size.y + (@dock == :bottom ? panel_height : 0.0)).round.to_i
        if (scr = SystemPorts::Screen.size) && scr.x > 0.0 && scr.y > 0.0
          w = {w, scr.x.round.to_i}.min
          h = {h, scr.y.round.to_i}.min
        end
        SystemPorts::Window.set_size(w, h)
      else
        @win_restore = nil
      end
    end
  end
end
