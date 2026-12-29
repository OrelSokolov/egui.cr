# Bottom sheet (Material 3 `ModalBottomSheet` / iOS detent sheet) —
# Phase 4 of plans/todo/mobile_widgets.md (#13).
#
# A MODAL sheet anchored to the bottom edge of the APP's screen
# (`Context#app_screen_rect` — the window minus any open inspector
# panel), full app-screen width, over a dimmed scrim. The app owns the
# open flag exactly like `AboutModal`
# — it creates one `BottomSheet`, calls `#show(ctx)` every frame while
# open, and drops the flag when `#show` returns true (the frame a
# dismissal FINISHED — see below).
#
# Close gestures:
#   * DRAG the sheet down (the handle strip, a label, or any empty
#     body space — the card claims CLICK+DRAG before the body runs, so
#     body widgets keep their clicks, but a drag that starts over a
#     click-only widget belongs to the sheet; a drag over a scroll
#     area scrolls the body instead, the same hand-off native sheets
#     do). The sheet follows the finger 1:1; on release a flick
#     (pointer velocity > 550 px/s) or a pull past ~30% of the sheet
#     dismisses it, anything less springs back — the release velocity
#     is kicked into the spring either way, so the motion is
#     continuous. The remaining native gap is the OVERSCROLL hand-off
#     (a scrollable body at its top converting further scroll into
#     sheet drag — needs the ScrollArea gesture contract, plan #15).
#   * TAP the scrim.
#   * Programmatically: `#dismiss` (the same animated exit), or stop
#     calling `#show` to drop it instantly.
#
# Every dismissal is ANIMATED: the spring slides the sheet back down
# under the caller's feet (the caller keeps calling `#show` until it
# returns true — the frame the exit settled). A scrim dismissal
# re-arms the slide for the next open automatically; for a
# PROGRAMMATIC close + reopen the app should call `#open` before the
# first `#show` of the next open (the sheet cannot see the gap), or
# `#dismiss` to get the same animated exit a user gesture produces.
#
# The slide is a `Spring` (spring.cr) stored on the instance, stepped
# with `Context#input.dt` — frame-rate independent (exact closed-form
# solution), velocity-continuous while frames keep coming. Every open
# starts from rest at the bottom edge. While the spring moves (or a
# finger holds the sheet) frames are requested via
# `Context#request_repaint`; at rest the sheet costs nothing.
#
# Styling goes through the global `StyleSheet` under the
# `bottom_sheet` class (resolved with `StyleSheet#resolve` — this is
# a Context-level presenter like `AboutModal`, not a flow `Widget`,
# so it carries no per-widget inspector plumbing):
#   bottom_sheet — corner_radius (12, the TOP corners; the bottom
#                  edge sits on the screen and stays square),
#                  handle_width (36), handle_height (4; 0 disables
#                  the bar), handle_color (nil = separator_color),
#                  sheet_fill (nil = window_fill), scrim_color (nil
#                  = Visuals#modal_dim), max_height_share (0.7 — the
#                  sheet never grows past this fraction of the screen;
#                  taller bodies scroll inside), slide_response (0.35
#                  — spring period in seconds), slide_damping (1.0 =
#                  critically damped; < 1 bounces).
#
#   sheet = Egui::BottomSheet.new(id: "filters")
#   # every frame while @filters_open:
#   @filters_open = false if sheet.show(ctx) do |ui|
#     ui.label("Filter by…")
#   end

module Egui
  class BottomSheet
    # Reserved strip above the body where the handle bar sits.
    HANDLE_ZONE = 32.0
    # First-frame height estimate until the body is measured (the
    # `Memory#layer_sizes` scheme `#modal`/`#overlay` use — the sheet
    # settles once its content is first measured).
    ESTIMATE_H = 240.0
    # A release past this fraction of the sheet height dismisses; a
    # faster flick dismisses from anywhere.
    DISMISS_SHARE = 0.30
    DISMISS_FLICK = 550.0 # px/s

    getter sheet_rect : Rect?
    getter handle_rect : Rect?
    getter id : String

    def initialize(@id : String = "sheet")
      @spring = Spring.new(0.0)
      @closed_last = false
      # Exit-in-progress: the spring is chasing 0 and `#show` reports
      # `closed` the frame it settles.
      @exiting = false
      # Accumulated downward drag displacement (px) — drag_delta is
      # per-frame (backfilled to press→current on the start frame).
      @drag_dy = 0.0
      # The slide progress the LAST drawn frame ended at — the grab
      # anchor: a pull is measured from where the sheet was when the
      # finger took it, so grabbing mid-slide continues from there
      # instead of jumping to the open spot.
      @last_t = 0.0
      # The anchor itself (spring value at the engagement frame).
      @grab_t = 1.0
      @sheet_rect = nil
      @handle_rect = nil
    end

    # Seat the spring at the bottom edge — call before the FIRST
    # `#show` of a programmatic open to make it slide. A scrim
    # dismissal re-arms the slide by itself; calling this redundantly
    # is harmless.
    def open : Nil
      @spring.set(0.0)
      @exiting = false
    end

    # Animated close: the sheet slides down and `#show` returns true
    # when it lands (the caller must keep calling `#show` until then —
    # the same contract a user-gesture dismissal follows).
    def dismiss : Nil
      @exiting = true
    end

    # True while an exit animation is running (a dismissed sheet the
    # caller still has to draw).
    def exiting? : Bool
      @exiting
    end

    # Draw the sheet (call every frame while open). True the frame a
    # dismissal finished (scrim tap or drag release settled the exit
    # slide) — the caller then clears its open flag. The body block
    # lays out into a top-down Ui occupying the sheet width minus the
    # window padding; it re-runs every frame.
    #
    # A `->` proc literal passed here as `&body` must end with an
    # explicit `nil` when its last line is a widget call (`ui.label(…)`
    # returns a Response struct). Crystal coerces the struct-returning
    # closure into `Proc(Ui, Nil)` but keeps its struct return
    # convention, while `body.call` assumes no return value: on an
    # sret struct the caller skips the hidden buffer pointer, the
    # arguments shift and the call dies with SIGBUS — the compiler bug
    # documented in crystal_bug_reports/. It bit mobile_sheets_spec
    # (the first sheet frame crashed at `body.call`) and is codegen-
    # dependent: the same proc in a one-file binary runs fine. The
    # trailing `nil` types the closure as Nil-returning outright, so
    # it is the rule for every stored proc body, whatever the build.
    def show(ctx : Context, &body : Ui ->) : Bool
      closed = false
      ctx.memory.mark_modal
      root = Id.from("sheet/#{@id}")
      layer = LayerId.new(Order::Foreground, root)
      # The APP's screen, not the raw window: with an inspector panel
      # open the window has grown by its footprint (BaseInspector's
      # resize arithmetic), and the sheet must stay inside the app
      # area — spanning the whole window would cover/dim the inspector
      # and stretch the sheet's centered content past the app screen.
      screen = ctx.app_screen_rect
      # Клавиатура (adjustNothing-контракт: канвас НЕ прыгает — видимую
      # область режем сами): шит якорится над клавиатурой, как нативные
      # M3-модалы. Перекрытие считается с ВИДИМОЙ областью: IME накрывает
      # и nav-bar, который из app-экрана уже вырезан safe-area — вычесть
      # полную высоту значило бы вычесть его дважды и оставить полосу
      # между шитом и клавиатурой. Скрытая клавиатура = 0 → низ экрана.
      bottom_cut = {ctx.input.screen_rect.max.y - screen.max.y, 0.0}.max
      lift = {ctx.keyboard_height - bottom_cut, 0.0}.max
      anchor = screen.bottom - lift
      v = ctx.style.visuals
      pad = ctx.style.spacing.window_padding
      vars = ctx.stylesheet.resolve("bottom_sheet")
      width = screen.width
      response = vars.f64("slide_response", 0.35)
      damping = vars.f64("slide_damping", 1.0)

      ctx.painter.with_layer(layer.z, screen) do
        # A completed dismissal last time re-seats the spring so the
        # next open slides from the edge.
        if @closed_last
          @spring.set(0.0)
          @closed_last = false
        end

        # The card rect LAST frame — the drag verdict is id-based and
        # the press-time hit-test reads the previous frame's geometry
        # anyway, so a frame-old rect is exactly what the finger saw
        # when it grabbed.
        card_prev = @sheet_rect || Rect.from_min_size(
          Pos2.new(screen.left, anchor - ESTIMATE_H),
          Vec2.new(width, ESTIMATE_H))
        card_h = {card_prev.height, 1.0}.max

        # Scrim over everything below, fading with the slide — a tap
        # outside the sheet starts the exit slide. Registered BEFORE
        # the card so the card's later claim wins the overlap.
        scrim = ctx.interact(Id.from("sheet/#{@id}/scrim"), screen,
          Sense::Click, layer, screen)
        if scrim.clicked? && !@exiting
          @exiting = true
          ctx.request_repaint
        end

        # The card claim (CLICK to eat taps + DRAG for the pull): it
        # sits BEFORE the content in registration order, so body
        # widgets keep their clicks — but only the card (and scroll
        # bodies) sense drag, so a pull starting anywhere else drags
        # the sheet.
        grip = ctx.interact(Id.from("sheet/#{@id}/card"), card_prev,
          Sense.click_and_drag, layer, card_prev)
        dragging = false
        unless @exiting
          if grip.drag_started?
            @drag_dy = grip.drag_delta.y
            @grab_t = @last_t
          elsif grip.dragged?
            @drag_dy += grip.drag_delta.y
          end
          dragging = grip.dragged?
          if dragging
            # The finger owns the sheet: park the spring at the
            # finger's position (velocity stays zero while held).
            @spring.set(
              (@grab_t - @drag_dy / card_h).clamp(0.0, 1.0))
            ctx.request_repaint
          end
          if grip.drag_stopped?
            # Flick decision. The finger's smoothed velocity is kicked
            # into the spring (t/s) so the hand-off is continuous.
            vy = ctx.input.pointer_velocity.y
            @spring.kick(-vy / card_h)
            @exiting = true if 1.0 - @spring.value > DISMISS_SHARE ||
                               vy > DISMISS_FLICK
            @drag_dy = 0.0
            ctx.request_repaint
          end
        end

        # Slide progress 0..1: the spring chases 1 (open) or 0
        # (leaving); while the finger holds the sheet it is parked at
        # the finger's position and does not step. `step` (not
        # `track`): a fresh spring is not `started` yet and `track`
        # would snap it to the target instead of sliding.
        target = @exiting ? 0.0 : 1.0
        @spring.step(ctx.input.dt, target, response, damping) unless dragging
        ctx.request_repaint if dragging || @spring.moving?(target)
        t = @spring.value.clamp(0.0, 1.0)
        @last_t = t

        # The exit slide settled THIS frame → report the close (and
        # @closed_last re-arms the next open's slide).
        if @exiting && !@spring.moving?(0.0)
          @exiting = false
          closed = true
        end

        # Paint: scrim first (under the shell), theme-driven dim —
        # `Visuals#modal_dim` — alpha-faded by the slide progress.
        dim = vars.color?("scrim_color") || v.modal_dim
        ctx.painter.rect(screen, 0.0, Color32.rgba(
          dim.r, dim.g, dim.b, (dim.a.to_f64 * t).round.to_i))

        # Geometry: full app-screen width, content-driven height
        # (capped by max_height_share), anchored to the bottom edge —
        # the spring slides it up from below the screen (t < 1 leaves
        # the sheet's bottom edge off-screen, which is the slide).
        prev_h = (ctx.memory.layer_sizes[root]? ||
                  Vec2.new(width, ESTIMATE_H)).y
        h = {prev_h, screen.height * vars.f64("max_height_share", 0.7)}.min
        y = anchor - h * t
        rect = Rect.from_min_size(Pos2.new(screen.left, y),
          Vec2.new(width, h))
        @sheet_rect = rect

        # Shell: rounded TOP corners, square bottom — the rounded
        # shell is painted past the sheet's bottom edge (the anchor)
        # and a square patch fills its rounding back to a straight
        # edge, the same trick `#modal`'s footer band uses.
        fill = vars.color?("sheet_fill") || v.window_fill
        radius = vars.f64("corner_radius", 12.0)
        ctx.painter.rect(Rect.new(rect.min,
          Pos2.new(rect.right, anchor + radius + 1.0)),
          radius, fill, nil, 0.0)
        ctx.painter.rect(Rect.from_min_size(
          Pos2.new(rect.left, anchor - 1.0),
          Vec2.new(width, radius + 2.0)), 0.0, fill, nil, 0.0)

        # The drag handle bar.
        hh = vars.f64("handle_height", 4.0)
        if hh > 0.0
          hw = vars.f64("handle_width", 36.0)
          hrect = Rect.from_min_size(
            Pos2.new(screen.left + width / 2.0 - hw / 2.0,
              rect.top + (HANDLE_ZONE - hh) / 2.0),
            Vec2.new(hw, hh))
          ctx.painter.rect(hrect, hh / 2.0,
            vars.color?("handle_color") || v.separator_color, nil, 0.0)
          @handle_rect = hrect
        else
          @handle_rect = nil
        end

        # The body.
        ctx.memory.use_id(root)
        ui = Ui.new(ctx, root,
          Rect.from_min_size(
            Pos2.new(screen.left + pad.x, rect.top + HANDLE_ZONE),
            Vec2.new(width - 2.0 * pad.x, 1e6)))
        ui.layer = layer
        ctx.painter.clip = rect
        body.call(ui)
        ctx.memory.layer_sizes[root] =
          Vec2.new(width, ui.min_rect.bottom + pad.y - rect.top)
      end

      @closed_last = true if closed
      closed
    end
  end
end
