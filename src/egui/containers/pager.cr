# Horizontal swipe pager / carousel — plans/todo/mobile_widgets.md #17,
# Phase 5. The mobile "pages" container: N full-width pages, a
# horizontal drag slides the strip, release commits on a QUARTER of
# the page width of travel OR a flick (smoothed pointer velocity in
# the drag's direction) — a slow sub-threshold drag snaps back.
# `vertical: true` turns the strip 90°: pages stack top-to-bottom,
# the drag and the flick read off the Y axis — a photo viewer's
# up/down film strip; the commit math is axis-symmetric.
# Selection follows the app-owned
# Checkbox/Tabs pattern: the app passes the current page in and reads
# the swipe-changed one back through `Response#changed?` +
# `Pager#page` (or the `Ui#pager` helper's `on_change`). A finger
# release eases to the nearest page (`SETTLE_TIME`); a PROGRAMMATIC
# selection change (the app passes a different page with no finger
# behind it this frame) SNAPS — an external jump, e.g. a tile tap
# deep in a gallery, must not fly the strip across every page in
# between (the native-viewer behavior); the swipe settle is one page
# away and keeps its ease.
#
# State (the float translation of page 0) lives in Memory's IdTypeMap
# keyed by the pager id — like Tabs' carousel offset. The animated
# value rides the same id (`animate_value_with_time` stores its own
# per-id anim there), so drag→settle is velocity-agnostic: during the
# drag the display follows the finger exactly, the animation only
# owns the settle.
#
# Each page renders into its own `child_ui` translated by
# `i * width + offset`, clipped to the viewport (painter clip — the
# standard save/restore, since the painter is shared). Off-screen
# pages neither paint nor run their block. Page content widgets
# register AFTER the viewport's drag interact, so they win taps while
# the pager keeps the drags — the same ordering as SwipeItem's row.
#
# V1 simplifications (honest, documented):
# * one page per release: the commit is at most ±1 page however far
#   or fast the drag went (a multi-page fling doesn't cascade).
# * the viewport height is the `height` constructor parameter (or the
#   `pager.height` style key) — pages are not measured; oversized
#   content is clipped, not grown.
# * pages render at the full viewport width; no peek/preview layout.
#
# Styling — the `pager` class: `height` (the viewport height).

module Egui
  class Pager
    include Widget

    OFFSET_SALT = 0x9A0_u64
    PAGE_SALT   = 0x9B0_u64
    SCRUB_SALT  = 0x9C0_u64

    SETTLE_TIME = 0.22

    # Release commit thresholds: a quarter of the page width of finger
    # travel, or a flick (smoothed pointer velocity, px/s, in the
    # swipe's direction) — a short fast swipe switches too.
    COMMIT_FRACTION = 0.25
    FLING_VELOCITY  = 400.0
    # The flick only counts when the finger TRAVELLED past this slop in
    # the commit's direction (≈ Memory::TOUCH_MAX_DIST): velocity alone
    # must not page. A tap never leaves the slop, yet lifts with a
    # micro-slip — or with the previous gesture's still-decaying
    # velocity EMA (see InputState's press reset) — at ≥
    # FLING_VELOCITY; without the travel gate that tap paged the film.
    FLING_TRAVEL    = 16.0

    # The scrub bar's thumb: minimum width (a touch target) and the
    # track inset from the pager's sides.
    THUMB_MIN = 28.0

    ROOT_CLASS = "pager"
    def style_class : String?
      ROOT_CLASS
    end

    def style_properties : Array(StyleProp)
      [StyleProp.new("height", :number, min: 0.0),
       # The scrub bar (scrollbar: true): the fill under the bar, the
       # track and the thumb, and the bar's hit height. Colors default
       # to neutral grays — the app skins the bar via the `pager` class
       # (a dark photo viewer fills the bar with its cinema color).
       StyleProp.new("bar_fill", :color),
       StyleProp.new("track_color", :color),
       StyleProp.new("thumb_color", :color),
       StyleProp.new("scrub_height", :number, min: 0.0)]
    end

    getter page : Int32

    def initialize(@pages : Int32, selected : Int32 = 0,
                   @height : Float64 = 200.0, id : String? = nil,
                   @scrollbar : Bool = false, @vertical : Bool = false,
                   &page_block : Ui, Int32 ->)
      @id_name = id
      @page_block = page_block
      @page = {selected, 0}.max
      @page = @page.clamp(0, {@pages - 1, 0}.max)
    end

    def inspector_label : String?
      "page #{@page + 1}/#{@pages}"
    end

    def ui(ui : Ui) : Response
      id = resolve_id(ui)
      ctx = ui.ctx
      vars = style_vars(ui, id)
      height = vars.f64("height", @height)
      w = ui.available_width
      bar_h = @scrollbar && @pages > 1 ?
                vars.f64("scrub_height", 26.0) : 0.0
      view_h = {height - bar_h, 1.0}.max

      viewport = ui.allocate_at_least(Vec2.new(w, view_h))
      # A single page still renders its content: a one-photo viewer
      # must not be a blank strip (there is nothing to SWIPE — the
      # drag/commit machinery below all degenerates to a no-op at
      # span 0). Zero pages or zero width — nothing to draw at all.
      return ui.interact(viewport, id, Sense.none) if @pages < 1 || w <= 0.0

      response = ui.interact(viewport, id, Sense.drag)
      response.mark_changed if response.clicked?

      # The strip's translation along the pager's axis: 0 shows page
      # 0, -span shows the last page. Stored per id: the raw finger
      # position while dragging, the settled target otherwise.
      # `vertical: true` stacks the pages top-to-bottom and reads the
      # drag off the Y axis (a photo viewer's film strip) — the commit
      # math is axis-symmetric, only the deltas and the page step swap.
      state_id = id.child(OFFSET_SALT)
      # No widget is minted under this id — keep its IdTypeMap cell
      # (and the animation keyed here) alive across frames.
      ctx.memory.use_id(state_id)
      step = @vertical ? view_h : w
      span = (@pages - 1) * step
      target = ->(i : Int32) { -i.to_f64 * step }
      prev = ctx.memory.data.get_f64(state_id, Float64::NAN)
      if prev.nan?
        # The offset cell was PRUNED while this pager wasn't rendering
        # (a back nav, another route). The ANIMATION outlives the cell
        # — easing from the lingering anim would fly the strip from
        # wherever the last visit left it, across every page in
        # between. Start at the commanded page, instantly, and sync
        # the anim manager (a stale anim would otherwise retarget from
        # the past on the next #animate call).
        prev = target.call(@page)
        ctx.memory.data.set_f64(state_id, prev)
        ctx.animate_value_with_time(state_id, prev, 0.0)
      end
      display =
        if response.dragged?
          drag = @vertical ? response.drag_delta.y : response.drag_delta.x
          raw = (prev + drag).clamp(-span, 0.0)
          ctx.memory.data.set_f64(state_id, raw)
          # Sync the animation manager to the finger (zero duration =
          # snap): the release retarget must ease FROM the drag
          # position, or a not-far-enough swipe matches the stale
          # anim's target 0.0 and resets with no animation.
          ctx.animate_value_with_time(state_id, raw, 0.0)
          ctx.request_repaint
          raw
        else
          if response.drag_stopped?
            # Release commit — a QUARTER of the page size (round =
            # half felt strict: the swipe demanded half the screen) OR
            # a flick: a fast short swipe switches too (the smoothed
            # pointer velocity in the drag's direction). Travel is
            # measured from the page the drag started on; a slow
            # sub-threshold drag still snaps back.
            travel = prev + @page.to_f64 * step # px, < 0 — палец ушёл «вперёд»
            vel = @vertical ? ctx.input.pointer_velocity.y : ctx.input.pointer_velocity.x
            # The flick needs travel past FLING_TRAVEL in the SAME
            # direction as the velocity: a tap (travel within the slop)
            # commits nothing however fast the lift-off slip read —
            # it snaps back.
            idx = if travel <= -COMMIT_FRACTION * step ||
                      (travel <= -FLING_TRAVEL && vel <= -FLING_VELOCITY)
                    @page + 1
                  elsif travel >= COMMIT_FRACTION * step ||
                        (travel >= FLING_TRAVEL && vel >= FLING_VELOCITY)
                    @page - 1
                  else
                    @page
                  end
            idx = idx.clamp(0, @pages - 1)
            if idx != @page
              @page = idx
              response.mark_changed
              ctx.request_repaint
            end
            ctx.memory.data.set_f64(state_id, target.call(@page))
          end
          if (prev + @page.to_f64 * step).abs > step
            # EXTERNAL jump: the strip stands more than a page away
            # from the commanded page with no finger behind it (a
            # tile tap deep in a gallery, a list → detail navigation —
            # the offset cell survives page revisits even when the
            # page cell got pruned). Snap: both the raw offset and
            # the animation — easing would fly the strip across every
            # page in between (a 0.22 s blur of unrelated photos).
            # Adjacent moves (arrows, the swipe settle) keep their
            # ease.
            ctx.memory.data.set_f64(state_id, target.call(@page))
            ctx.animate_value_with_time(state_id, target.call(@page), 0.0)
          else
            # At rest the cell holds the SETTLED target — the state
            # contract two comments up ("the raw finger position while
            # dragging, the settled target otherwise"). Writing only
            # the animation left the cell stale after a ONE-page
            # external jump — (prev + page*step).abs == step, not >,
            # so the snap branch above skipped it — and the next press
            # anchored its drag from the stale offset: the strip
            # jumped under the finger and a ZERO-travel tap released
            # as a full-page commit (a photo-viewer tap paged the film
            # and closed the player). The display keeps its ease; the
            # cell is the anchor, not the animation.
            ctx.memory.data.set_f64(state_id, target.call(@page))
            ctx.animate_value_with_time(state_id, target.call(@page), SETTLE_TIME)
          end
        end

      # One child Ui per visible page, translated with the strip and
      # clipped to the viewport (painter clip only — hit-testing keeps
      # the parent's clip, and page content belongs to the viewport's
      # interaction in v1). Vertical: the strip runs down the Y axis,
      # each page a full viewport tall.
      outer_clip = ui.painter.clip
      @pages.times do |i|
        prect =
          if @vertical
            Rect.from_min_size(
              Pos2.new(viewport.min.x, viewport.min.y + i.to_f64 * step + display),
              Vec2.new(w, view_h))
          else
            Rect.from_min_size(
              Pos2.new(viewport.min.x + i.to_f64 * step + display, viewport.min.y),
              Vec2.new(w, height))
          end
        if @vertical
          next if prect.bottom <= viewport.top || prect.top >= viewport.bottom
        else
          next if prect.right <= viewport.left || prect.left >= viewport.right
        end
        child = ui.child_ui(prect, id.child(PAGE_SALT + i.to_u64))
        ui.painter.clip = Rect.new(
          Pos2.new({outer_clip.min.x, viewport.min.x}.max,
            {outer_clip.min.y, viewport.min.y}.max),
          Pos2.new({outer_clip.max.x, viewport.max.x}.min,
            {outer_clip.max.y, viewport.max.y}.min))
        @page_block.call(child, i)
      end
      ui.painter.clip = outer_clip

      # ── the scrub bar (scrollbar: true): the pager's own scrollbar ──
      # A thin draggable strip under the pages (a photo viewer's
      # timeline): the thumb is 1/N of the track, positioned at the
      # current page; dragging scrubs the strip page by page — the
      # commanded page goes out through the SAME changed?/on_change
      # channel as a swipe (the app mirrors it back as `selected`).
      # The thumb follows the finger while dragging.
      if bar_h > 0.0
        bar = Rect.from_min_size(
          Pos2.new(viewport.min.x, viewport.max.y), Vec2.new(w, bar_h))
        visuals = ui.style.visuals
        ctx = ui.ctx
        if (fill = vars.color?("bar_fill"))
          ui.painter.rect(bar, 0.0, fill)
        end
        track_x = bar.min.x + 8.0
        track_w = {bar.width - 16.0, 1.0}.max
        ui.painter.rect(Rect.from_min_size(
          Pos2.new(track_x, bar.center.y - 1.5),
          Vec2.new(track_w, 3.0)), 1.5,
          vars.color("track_color", Egui::Color32.new(0x3A, 0x41, 0x55, 0xFF)))
        bar_resp = ui.interact(bar, id.child(SCRUB_SALT), Sense.drag)
        thumb_w = {track_w / @pages, THUMB_MIN}.max
        span = {track_w - thumb_w, 1.0}.max
        frac =
          if bar_resp.dragged? && (pos = ctx.input.pointer_pos)
            f = ((pos.x - track_x - thumb_w / 2) / span).clamp(0.0, 1.0)
            page = (f * (@pages - 1)).round.to_i
            if page != @page
              @page = page
              response.mark_changed
              ctx.request_repaint
            end
            f # ползунок под пальцем
          else
            @page.to_f64 / (@pages - 1)
          end
        ui.painter.rect(Rect.from_min_size(
          Pos2.new(track_x + span * frac, bar.center.y - 5.0),
          Vec2.new(thumb_w, 10.0)), 5.0,
          vars.color("thumb_color", Egui::Color32.new(0xC7, 0xCB, 0xD6, 0xFF)))
      end

      response
    end
  end
end

# Ui sugar for the mobile widget set. Each phase file appends its own
# helpers here (the class is reopened per file — the shared `ui.cr`
# stays untouched by the mobile plan).
class Egui::Ui
  # `ui.pager(3, page, id: "onboarding", height: 300) { |page_ui, i| … }`
  # — N swipe pages, the block renders page `i` into `page_ui`.
  # `Response#changed?` reports a swipe-driven page change and
  # `on_change` fires with the new index (the app mirrors it into its
  # own state and passes it back as `selected` next frame).
  # `scrollbar: true` — the pager's scrub bar (a draggable timeline
  # under the pages, skinnable via the `pager` ecss class); scrubbing
  # reports through the same on_change.
  # `vertical: true` — the pages stack top-to-bottom and the swipe
  # reads off the Y axis (up/down instead of left/right).
  def pager(pages : Int32, selected : Int32 = 0, id : String? = nil,
            height : Float64 = 200.0, on_change : (Int32 ->)? = nil,
            scrollbar : Bool = false, vertical : Bool = false,
            &page_block : Ui, Int32 ->) : Response
    widget = Pager.new(pages, selected, height, id: id,
      scrollbar: scrollbar, vertical: vertical, &page_block)
    response = add(widget)
    if response.changed? && (cb = on_change)
      cb.call(widget.page)
    end
    response
  end
end
