# CSS flexbox for egui.cr — the real algorithm (line breaking →
# resolve flexible lengths → cross-axis distribution), all modes:
#
#   flex-direction: row | row-reverse | column | column-reverse
#   flex-wrap:      nowrap | wrap | wrap-reverse
#   justify-content:flex-start | center | flex-end | space-between |
#                  space-around | space-evenly
#   align-items:    stretch | flex-start | center | flex-end | baseline
#   align-content:  stretch | flex-start | center | flex-end |
#                  space-between | space-around | space-evenly
#   flex-grow / flex-shrink / flex-basis (px or %), order, gap
#
# Two-pass layout: immediate mode lays out as it runs, but flex needs
# every child's natural size before placing anything. Pass 1 (the
# measure pass, `Context#measure`) runs each child block in a cell of
# the container's width — paint discarded, `Context#interact`
# returning dead verdicts — so response-gated callbacks fire exactly
# once (pass 2). Geometry is therefore EXACT FROM THE FIRST FRAME,
# with no Grid-style one-frame convergence; the contract is that a
# child block must be idempotent (widget state writes are — same id,
# same inputs, same values), and side effects not gated on a Response
# must guard with `ui.measuring?`.
#
#   ui.flex(justify: :space_between) do |f|
#     f.child { |ui| ui.label("left") }
#     f.child(grow: 1) { |ui| ui.text_field(...) }
#   end
#
# Deviations from the CSS spec (documented in SPEC.md):
#   * `align-items: baseline` is approximated as bottom-alignment
#     (every label-like widget already shares the row center line, so
#     the common case renders correctly);
#   * §4.5 automatic minimum size is per-WIDGET (Ui#record_flex_item_min),
#     not a general min-content pass: a Button floors the shrink at its
#     label's natural size (it never reflows), reflowing content (labels,
#     boxes) has no floor and shrinks toward 0 as before; an EXPLICIT
#     `min-width`/`min-height` on the item (exml passes it as #min_main)
#     is always honored (CSS §9.9 step 4);
#   * percentages resolve only against a definite axis (in flow the
#     width is definite, the height is not — `box(height: …)` or an
#     absolute top+bottom stretch makes it definite).

module Egui
  class Flex
    # One flex item: the child's placement inputs plus what the two
    # passes fill in (`natural` from measure, `base`/`slot` from the
    # distribution).
    class Child
      property grow : Float64
      property shrink : Float64
      # `flex-basis`: a px number, a "%"-string (definite main axis
      # only) or nil (`auto` — the measured natural main size).
      property basis : Float64 | String | Nil
      property order : Int32
      property align_self : Symbol?
      # CSS main-axis auto margins (`margin-top: auto` in a column,
      # `margin-left: auto` in a row): the line's positive free space
      # distributes onto them — a `margin-top: auto` footer pins to the
      # container's bottom (see #place).
      property margin_main_start_auto : Bool = false
      property margin_main_end_auto : Bool = false
      # CSS `min-width` (row) / `min-height` (column): the item's
      # explicit main-axis MIN — the floor the resolved flexible length
      # never sinks below (§9.9 step 4: basis → grow/shrink → clamp).
      # A nil floor is 0 (the documented no-min-content deviation).
      property min_main : Float64? = nil
      getter block : (Ui ->)?
      getter widget : Widget?
      # An `Ui#add_sized` item: the widget's cell is an exact-size
      # cell (not its natural size). Nil = the plain #add route.
      property sized : Vec2? = nil
      property natural : Vec2 = Vec2.zero
      # CSS §4.5 automatic minimum size (min-width/height: auto): the
      # content floor the item's widget recorded during the measure
      # pass (Ui#record_flex_item_min) — nil = reflowing content, no
      # floor. See Flex#resolve_main's shrink branch.
      property content_min : Vec2? = nil
      property base : Float64 = 0.0
      property slot : Rect = Rect.zero
      # The slot's EXACT extent — what #place built the slot Rect from
      # (`slot_cross`/`size_i`). A Rect stores min+max, so its
      # #width/#height re-derive the extent from coordinates and can
      # drift an ULP below the size (the coordinate round-trip behind
      # the splash-tag wrap bug); consumers that need the canonical
      # room read THIS — the real pass hands it to the child cell as
      # `Ui#definite_size`, and the incremental-layout memo persists it
      # across frames (see FlexLayout#sizes).
      property exact_size : Vec2 = Vec2.zero

      def initialize(@grow : Float64 = 0.0, @shrink : Float64 = 1.0,
                     @basis : Float64 | String | Nil = nil,
                     @order : Int32 = 0, @align_self : Symbol? = nil,
                     @block : (Ui ->)? = nil, @widget : Widget? = nil,
                     @margin_main_start_auto : Bool = false,
                     @margin_main_end_auto : Bool = false,
                     @sized : Vec2? = nil,
                     @min_main : Float64? = nil)
      end
    end

    # One wrap line: the items packed on it, their resolved main
    # sizes and the line's cross extent.
    class Line
      property items : Array(Child) = [] of Child
      property sizes : Array(Float64) = [] of Float64
      property cross : Float64 = 0.0
    end

    getter flex_id : Id

    # Container properties — CSS spellings mapped to Crystal symbols
    # by `Flex.parse_*` (also what Ui#flex uses for the ECSS cascade).
    property direction : Symbol = :row
    property wrap : Symbol = :nowrap
    property justify : Symbol = :start
    property align : Symbol = :stretch
    property align_content : Symbol = :stretch
    # gap.x = main-axis gap (row-gap), gap.y = cross-axis gap
    # (column-gap) — per CSS, each applies along its axis whatever
    # the direction is.
    property gap : Vec2 = Vec2.zero
    # CSS `display: grid; grid-template-columns: repeat(N, 1fr)` —
    # equal-width columns, N items per line: line breaking chunks by
    # N and each item's main size is (main - (N-1)·gap) / N. A
    # `.gallery-grid { grid-template-columns: repeat(3, 1fr) }` then
    # lays out its thumbs exactly like the browser.
    property columns : Int32 = 0

    @children : Array(Child) = [] of Child

    EPS = 0.01

    def initialize(id : String | Id = "flex")
      @flex_id = id.is_a?(Id) ? id : Id.from("flex/#{id}")
    end

    # Drop the declared children. The declaration body re-runs for
    # every ANCESTOR flex pass (a nested flex declares its items
    # through the capture inside the parent's measure/real pass — see
    # Ui#flex): without the reset the same item registers twice into
    # the one Flex object and paints twice.
    def clear : Nil
      @children.clear
    end

    # --- child declaration ----------------------------------------------

    def child(grow : Float64 = 0.0, shrink : Float64 = 1.0,
              basis : Float64 | String | Symbol? = nil,
              order : Int32 = 0, align_self : Symbol? = nil,
              margin_main_start_auto : Bool = false,
              margin_main_end_auto : Bool = false,
              min_main : Float64? = nil,
              &block : Ui ->) : Nil
      @children << Child.new(grow, shrink,
        basis.is_a?(Symbol) ? nil : basis, order, align_self, block, nil,
        margin_main_start_auto, margin_main_end_auto, nil, min_main)
    end

    # A ready `Widget` (the `Widget#ui` protocol) as a flex item.
    # `sized` routes the item through an exact-size cell
    # (Ui#add_sized's interception) instead of the natural-size one.
    def add(widget : Widget, grow : Float64 = 0.0, shrink : Float64 = 1.0,
            basis : Float64 | String | Symbol? = nil, order : Int32 = 0,
            align_self : Symbol? = nil,
            margin_main_start_auto : Bool = false,
            margin_main_end_auto : Bool = false,
            sized : Vec2? = nil,
            min_main : Float64? = nil) : Nil
      @children << Child.new(grow, shrink,
        basis.is_a?(Symbol) ? nil : basis, order, align_self, nil, widget,
        margin_main_start_auto, margin_main_end_auto, sized, min_main)
    end

    # --- the two passes ---------------------------------------------------

    # Lay the children out inside `ui` (the chrome-less content region
    # `Ui#flex` gets from `#box`, or any region with a definite width).
    # Returns the content bounding rect; `ui.min_rect` grows to cover
    # every child (overflowing children included — CSS `overflow:
    # visible`).
    #
    # Nesting cost: a flex inside an ANCESTOR's measure pass runs in
    # measure MODE — one pass over its children (their real pass
    # would be discarded paint anyway), reporting its natural content
    # extent upward; a per-frame memo (`Context#flex_measure`) reuses
    # the measured naturals when the real pass lands on the same
    # available width. Without these, each nesting level doubled the
    # subtree runs (2^depth); with them the cost is linear in depth.
    def render(ui : Ui) : Rect
      return ui.min_rect if @children.empty?
      # Whole-subtree retained paint (see #subtree_key): a data-driven
      # flex (every child a Widget with a paint-cache key) replays as
      # one span — measure + distribute + place + child runs skipped
      # entirely on a hit.
      skey = ui.ctx.measuring? ? nil : subtree_key(ui)
      if skey
        ui.cached_subtree(skey) { render_uncached(ui) }
        return ui.min_rect
      end
      render_uncached(ui)
    end

    # Aggregate subtree key, computable BEFORE anything runs: per child
    # the widget's own paint_cache_key evaluated on a PROBE cell ui
    # carrying the real cell id (so the child's hover/active state
    # resolves exactly like the real pass will see) plus the child's
    # flex parameters; the flex's own properties and region on top.
    # Block children opt out — closures cannot be keyed.
    private def subtree_key(ui : Ui) : UInt64?
      return nil if @children.empty?
      h = 0xcbf29ce484222325_u64
      @children.each_with_index do |child, i|
        return nil if child.block
        widget = child.widget
        return nil unless widget
        probe = ui.child_ui(
          Rect.from_min_size(ui.max_rect.min,
            Vec2.new(ui.max_rect.width, 1e6)),
          id: @flex_id.child(i.to_u64 + 1))
        k = widget.paint_cache_key(probe)
        return nil unless k
        rh = {k, child.grow, child.shrink, child.basis, child.order,
              child.align_self, child.margin_main_start_auto,
              child.margin_main_end_auto, child.sized, child.min_main}.hash
        h = (h ^ rh) &* 0x100000001b3
      end
      (h ^ {ui.max_rect.width, ui.max_rect.height, ui.style.object_id,
            @direction, @wrap, @justify, @align, @align_content,
            @gap, @columns}.hash) &* 0x100000001b3
    end

    def render_uncached(ui : Ui) : Rect
      row = @direction == :row || @direction == :row_reverse
      rev_main = @direction == :row_reverse || @direction == :column_reverse
      wrapped = @wrap == :wrap || @wrap == :wrap_reverse
      wrap_reverse = @wrap == :wrap_reverse

      # Definite container axes: the flow width always is; the height
      # only when the box got an explicit one (the 1e6 layout region
      # marks content-driven, see Ui#box).
      height_definite = ui.max_rect.height < 1e5
      main_size = row ? ui.max_rect.width
        : (height_definite ? ui.max_rect.height : 0.0)
      cross_size = row ? (height_definite ? ui.max_rect.height : 0.0)
        : ui.max_rect.width
      # A vertical flex inside a scroll region (`v_overflow` — CSS
      # overflow-y content): the container SCROLLS instead of
      # squeezing its children (see #resolve_main).
      scrolls = !row && ui.v_overflow

      ordered = @children.each_with_index
        .to_a.sort_by { |(child, i)| {child.order, i} }
        .map(&.first)

      ctx = ui.ctx
      measuring = ctx.measuring?

      # --- pass 1: measure (paint discarded, interaction dead) ----------
      # The per-frame memo short-circuits the child runs when this
      # flex already measured at (nearly) the same available width —
      # the nested case: measured inside the ancestor's measure pass,
      # reused by the real pass.
      avail = ui.max_rect.width
      Egui::Bench.count("flex.render")
      cell_ids = nil
      reuse_layout = false
      memo = ctx.flex_measure(@flex_id, avail)
      if memo &&
         (memo.avail - avail).abs < 0.5 &&
         memo.naturals.size == ordered.size
        Egui::Bench.count("flex.memo.hit")
        ordered.each_with_index { |child, i| child.natural = memo.naturals[i] }
        # The §4.5 automatic minimums ride the memo alongside the
        # naturals — Child objects are re-declared every frame, the
        # record only exists inside the measure runs the memo skipped.
        if memo.mins.size == ordered.size
          ordered.each_with_index { |child, i| child.content_min = memo.mins[i] }
        end
        cell_ids = memo.ids
        # Incremental layout: same placement inputs → reuse the last
        # pass's slots (relative to max_rect.min), skip distribute +
        # place. A measuring pass never reuses (its axes differ from
        # the real pass — the 1e6 measure cell).
        if !measuring &&
           (lay = memo.layout) &&
           lay.inputs == layout_inputs_hash(ordered, main_size, cross_size)
          Egui::Bench.count("flex.layout.hit")
          reuse_layout = true
          ordered.each_with_index do |child, i|
            r = lay.slots[i]
            child.slot = Rect.from_min_size(
              Pos2.new(ui.max_rect.min.x + r.min.x,
                ui.max_rect.min.y + r.min.y), r.size)
            # The memoized slot's EXACT extent — the Rect re-derives its
            # extent from coordinates (see Child#exact_size).
            child.exact_size = lay.sizes[i]
          end
        end
      else
        Egui::Bench.count("flex.memo.miss")
        naturals = [] of Vec2
        mins = [] of Vec2?
        ids = [] of Id
        Egui::Bench.span("flex.measure") do
        ordered.each_with_index do |child, i|
          cid = @flex_id.child(i.to_u64 + 1)
          ids << cid
          # CSS grid (`columns`): an item's measure runs at TRACK width,
          # not the whole container — a `1fr` track is the item's
          # definite width, so a `aspect-ratio` thumb measures square
          # and the line's cross extent is the track, not the icon.
          cell_w = @columns > 0 ?
            {(avail - @gap.x * (@columns - 1)) / @columns, 0.0}.max : avail
          cell = ui.child_ui(
            Rect.from_min_size(ui.max_rect.min,
              Vec2.new(cell_w, 1e6)),
            id: cid)
          # Items measure shrink-to-fit (CSS): a block box child must
          # not stretch to the full measure width (see
          # Ui#flex_item_measure) — EXCEPT grid items, which stretch
          # into their track (CSS `justify-self: stretch`).
          cell.flex_item_measure = @columns <= 0
          # The measure cell's own extent, canonically (see
          # Ui#definite_size): 1e6-tall content-driven region, definite
          # width = the container width the item measures against.
          cell.definite_size = Vec2.new(cell_w, 1e6)
          if measuring
            # Already inside the ancestor's measure bracket: the paint
            # is truncated by it and interact is dead — run directly.
            run_child(child, cell)
          else
            ctx.measure { run_child(child, cell) }
          end
          child.natural = cell.min_rect.size
          # CSS §4.5: the widget's recorded content floor (nil for
          # reflowing content). The cell was freshly reset (pooled or
          # new), so the record is THIS run's — a stale value cannot
          # leak in from a previous item.
          child.content_min = cell.flex_item_min
          naturals << child.natural
          mins << child.content_min
        end
        end
        cell_ids = ids
        memo = ctx.set_flex_measure(@flex_id, avail,
          Context::FlexMeasure.new(avail, naturals, ids))
        memo.mins = mins
      end

      # --- distribution ---------------------------------------------------
      unless reuse_layout
        # Hypothetical main size (flex-basis, % against the definite
        # main axis, else the measured natural size).
        ordered.each do |child|
          child.base = case (b = child.basis)
                       when Float64 then b
                       when String  then percent_of(b, main_size) || natural_main(child, row)
                       else              natural_main(child, row)
                       end
        end

        lines = Egui::Bench.span("flex.distribute") { break_lines(ordered, main_size) }
        Egui::Bench.span("flex.distribute") do
        lines.each do |line|
          resolve_main(line, main_size, row, scrolls)
          # Layout at the USED size (CSS): the measure pass ran every
          # child in a cell the width of the whole container; an item
          # whose resolved slot is NARROWER can wrap there, and the
          # wide-cell natural (one line) would understate its cross
          # size — every later sibling rides onto the overflow. See
          # #re_measure_narrow_slots.
          re_measure_narrow_slots(line, ui, ordered, row, cell_ids, memo) if row
          crosses = line.items.map { |c| row ? c.natural.y : c.natural.x }
          line.cross = crosses.max? || 0.0
        end
        # A single-line (nowrap) container with a definite cross size
        # sizes its line to the CONTAINER, not the tallest child's
        # natural (CSS §9.4: the line fills the flex container under
        # `align-content: stretch`, the default). Taller children
        # overflow and are clipped — they must not enlarge the siblings'
        # cells (a sidebar list would blow up the center panel's slot).
        if !wrapped && cross_size > EPS && @align_content == :stretch
          lines.each { |l| l.cross = cross_size }
        end
        end
        line_crosses = Egui::Bench.span("flex.distribute") { stretch_lines(lines, cross_size) } if wrapped

        Egui::Bench.span("flex.place") do
          place(lines, ui, row, rev_main, wrap_reverse,
            main_size, cross_size, line_crosses)
        end

        # Memoize the placement (relative to max_rect.min) for the next
        # stationary frame — never from a measuring pass (its axes are
        # the measure cell's, not the real region's).
        unless measuring
          Egui::Bench.count("flex.layout.miss")
          min = ui.max_rect.min
          slots = ordered.map do |child|
            s = child.slot
            Rect.from_min_size(Pos2.new(s.min.x - min.x, s.min.y - min.y),
              s.size)
          end
          # The slots' EXACT extents (see Child#exact_size): the Rects
          # above re-derive their extent from min/max pairs; these stay
          # bitwise what place() computed.
          sizes = ordered.map(&.exact_size)
          memo.layout = Context::FlexMeasure::FlexLayout.new(
            layout_inputs_hash(ordered, main_size, cross_size), slots, sizes)
        end
      end

      # --- measure mode: single pass, no real layout ---------------------
      # This flex renders inside an ANCESTOR's measure pass — the real
      # child pass would only produce discarded paint. Report the
      # natural content extent (what the ancestor's distribution needs)
      # and return: the real layout happens in the ancestor's real
      # pass, reusing the memo above when widths match.
      if measuring
        ls = lines.not_nil! # reuse never happens in measure mode
        main_extent = ls.map do |l|
          l.sizes.sum + @gap.x * {l.sizes.size - 1, 0}.max
        end.max? || 0.0
        cross_extent = ls.sum(&.cross) + @gap.y * (ls.size - 1)
        size = row ? Vec2.new(main_extent, cross_extent)
          : Vec2.new(cross_extent, main_extent)
        ui.min_rect = ui.min_rect.union(
          Rect.from_min_size(ui.max_rect.min, size))
        ui.cursor = Pos2.new(ui.max_rect.min.x,
          ui.min_rect.bottom + ui.style.spacing.item_spacing.y)
        return ui.min_rect
      end

      # --- off-screen cull ------------------------------------------------
      # A flex fully outside the ambient clip paints nothing and
      # hit-tests nothing: replay the last real pass's content extent
      # into the flow and skip the child runs entirely — a 1000-row
      # page then pays for its ~30 visible rows, not all thousand (the
      # browser's compositor-scroll equivalent). Contract matches
      # Ui#virtual_row / exml below-clip culling: cell ids are
      # deterministic (nothing mints against this Ui's counter), but
      # Memory state of widgets inside an unseen row is pruned; a
      # content change made while off-screen shows one frame late (the
      # visible re-run detects the miss and drops the memo).
      if reuse_layout && (c = memo.layout.not_nil!.content)
        clip = ui.painter.clip
        crect = Rect.from_min_size(
          Pos2.new(ui.max_rect.min.x + c.min.x, ui.max_rect.min.y + c.min.y),
          c.size)
        if crect.max.x <= clip.min.x || crect.min.x >= clip.max.x ||
           crect.max.y <= clip.min.y || crect.min.y >= clip.max.y
          Egui::Bench.count("flex.cull")
          cell_ids.not_nil!.each { |cid| ui.ctx.memory.use_id(cid) }
          ui.min_rect = ui.min_rect.union(crect)
          ui.cursor = Pos2.new(ui.max_rect.min.x,
            ui.min_rect.bottom + ui.style.spacing.item_spacing.y)
          return ui.min_rect
        end
      end

      # --- pass 2: the real layout ----------------------------------------
      # A paint-cache miss inside the pass means some child's CONTENT
      # changed — its natural size may be stale in the memo; drop it so
      # the next frame re-measures (hover transitions miss too — a
      # single re-measure frame, then the memo is stored again).
      miss0 = ctx.paint_cache.real_misses
      ids = cell_ids
      Egui::Bench.span("flex.real") do
        total = ordered.size
        ordered.each_with_index do |child, i|
          cell = ui.child_ui(child.slot,
            id: ids ? ids.not_nil![i] : @flex_id.child(i.to_u64 + 1))
          # CSS: a grown/stretched slot IS the item's definite extent —
          # mark the cell so a box rendering into it (and a nested flex
          # inside THAT) treats the region as a definite height
          # (justify-content of a grown child centers from the first
          # frame; see Ui#flex_cell). The slot never shrinks below the
          # natural size, so the bounded region cannot squeeze content.
          cell.flex_cell = child.slot.width > child.natural.x + EPS ||
                           child.slot.height > child.natural.y + EPS
          # The slot's canonical extent into the cell (see
          # Ui#definite_size): widgets lay out against the size place()
          # computed, not against a coordinate-derived Rect width.
          cell.definite_size = child.exact_size
          # CSS: a flex item's percentage MAIN-axis extent resolves
          # against the flex container's content size (the item's
          # containing block), never the slot — the slot itself was
          # sized from that same percentage in the measure pass, so
          # re-resolving against it compounds (`width: 74%` of a
          # two-part splitbar painting at 74% OF 74%). See
          # Ui#flex_item_percent_base.
          if main_size > EPS
            cell.flex_item_percent_base = row ?
              Vec2.new(main_size, child.slot.height) :
              Vec2.new(child.slot.width, main_size)
          end
          # CSS structural pseudo-classes: the boundary kids carry
          # :first-child/:last-child into their cascade (the box
          # consumes the flags — see Ui#pending_last_child).
          cell.pending_first_child = (i == 0)
          cell.pending_last_child = (i == total - 1)
          ui.ctx.memory.use_id(cell.id)
          run_child(child, cell)
          ui.min_rect = ui.min_rect.union(cell.min_rect)
        end
      end
      ctx.drop_flex_measure(@flex_id, avail) if ctx.paint_cache.real_misses > miss0
      # Record this real pass's content extent for the off-screen cull
      # above (relative to max_rect.min, like the slots).
      if (lay = memo.layout)
        m = ui.min_rect.min
        lay.content = Rect.from_min_size(
          Pos2.new(m.x - ui.max_rect.min.x, m.y - ui.max_rect.min.y),
          ui.min_rect.size)
      end
      ui.cursor = Pos2.new(ui.max_rect.min.x,
        ui.min_rect.bottom + ui.style.spacing.item_spacing.y)
      ui.min_rect
    end

    private def run_child(child : Child, cell : Ui) : Nil
      if (block = child.block)
        block.call(cell)
      elsif (widget = child.widget)
        # The full Ui#add (not bare Widget#ui): paint-cache lookup,
        # current_widget tracking and id minting included — the same
        # route a flex-captured widget takes (Ui#add's interception),
        # so both declaration channels behave identically per pass.
        if (s = child.sized)
          cell.add_sized(s, widget)
        else
          cell.add(widget)
        end
      end
    end

    # The placement inputs folded into one UInt64 — the incremental
    # layout's identity: every child's flex parameters + natural size,
    # the container's properties and its two axes (a definite cross
    # axis changes place()). naturals are part of the hash, so stale
    # naturals never reuse a placement made from fresh ones.
    private def layout_inputs_hash(ordered : Array(Child),
                                   main_size : Float64,
                                   cross_size : Float64) : UInt64
      h = 0xcbf29ce484222325_u64
      ordered.each do |c|
        rh = {c.grow, c.shrink, c.basis, c.order, c.align_self,
              c.margin_main_start_auto, c.margin_main_end_auto,
              c.natural.x, c.natural.y, c.content_min, c.min_main}.hash
        h = (h ^ rh) &* 0x100000001b3
      end
      (h ^ {main_size, cross_size, @direction, @wrap, @justify,
            @align, @align_content, @gap, @columns}.hash) &* 0x100000001b3
    end

    private def natural_main(child : Child, row : Bool) : Float64
      row ? child.natural.x : child.natural.y
    end

    # The item's §4.5 automatic minimum on the main axis — the recorded
    # content floor (nil = reflowing, no floor). The floor can exceed
    # the item's measured natural (a button wider than the whole row
    # measures clamped — `allocate_space` clamps to the cell): the
    # distribution then restores the content size, the line overflows.
    private def auto_min(child : Child, row : Bool) : Float64?
      return nil unless (m = child.content_min)
      v = row ? m.x : m.y
      v > EPS ? v : nil
    end

    # The item's combined shrink floor: the §4.5 content minimum and
    # the EXPLICIT `min-width`/`min-height` (CSS §9.9 step 4) — the
    # bigger of the two. Nil = no floor.
    private def main_floor(child : Child, row : Bool) : Float64?
      a = auto_min(child, row)
      b = child.min_main
      return a || b unless a && b
      {a, b}.max
    end

    # Re-measure items whose resolved main slot is narrower than the
    # width they were measured at. The measure pass gives every child
    # a cell as wide as the whole container (shrink-to-fit); an item
    # whose final slot is narrower — `flex-basis: 0%` + grow taking
    # only the leftover, or a shrunk item — can WRAP its content there
    # (a name + badge line, a long label). The wide-cell natural (one
    # line, short cross extent) then understates the item, the line
    # cross and the container's extent, so placement puts every later
    # sibling too high — onto the overflowing content (the mockup
    # devices page: the ghost button rides onto the card whose badge
    # row wrapped). CSS lays content out at the USED size; this is the
    # one extra measure pass that reproduces it: run such items in a
    # measure cell of the SLOT width, keep the corrected natural (it
    # feeds the line cross above) and sync the per-frame memo, so the
    # placement is exact from the first frame.
    #
    # Main-axis sizes stay as distributed: a grower's share never
    # depends on its own natural, and re-running shrink for corrected
    # naturals is not worth another pass. The memo records the slot
    # each item was re-measured at (#re_slots) — a nowrap item whose
    # natural stays wider than its slot would otherwise re-measure
    # every frame for an identical result.
    private def re_measure_narrow_slots(line : Line, ui : Ui,
                                         ordered : Array(Child),
                                         row : Bool,
                                         cell_ids : Array(Id)?,
                                         memo : Context::FlexMeasure?) : Nil
      return unless row
      ctx = ui.ctx
      measuring = ctx.measuring?
      idx = {} of UInt64 => Int32
      ordered.each_with_index { |c, i| idx[c.object_id] = i }
      line.items.each_with_index do |child, j|
        size_i = line.sizes[j]? || next
        next unless size_i > EPS
        next unless child.natural.x > size_i + EPS
        i = idx[child.object_id]? || next
        if (m = memo)
          next if m.re_slots.size > i && m.re_slots[i] == size_i
        end
        cid = (cell_ids.try { |ids| ids[i]? }) || @flex_id.child(i.to_u64 + 1)
        cell = ui.child_ui(
          Rect.from_min_size(ui.max_rect.min, Vec2.new(size_i, 1e6)),
          id: cid)
        cell.flex_item_measure = @columns <= 0
        if measuring
          run_child(child, cell)
        else
          ctx.measure { run_child(child, cell) }
        end
        child.natural = cell.min_rect.size
        # The re-run refreshes the §4.5 record too (content may have
        # changed since the memo's measure pass).
        child.content_min = cell.flex_item_min || child.content_min
        if (m = memo) && m.naturals.size > i
          m.naturals[i] = child.natural
          m.mins[i] = child.content_min if m.mins.size > i
          while m.re_slots.size <= i
            m.re_slots << 0.0
          end
          m.re_slots[i] = size_i
        end
      end
    end

    private def percent_of(s : String, whole : Float64) : Float64?
      return nil unless s.ends_with?('%')
      return nil unless whole > 0.0
      (pct = s[0...s.size - 1].to_f64?) ? pct / 100.0 * whole : nil
    end

    # --- line breaking (§3) / flexible lengths (§4) ----------------------

    private def break_lines(ordered : Array(Child),
                            main_size : Float64) : Array(Line)
      lines = [Line.new]
      single = @wrap == :nowrap
      # Grid mode: hard chunking — exactly N items per line.
      if @columns > 0
        grid = [] of Line
        ordered.each_slice(@columns) do |slice|
          l = Line.new
          slice.each { |c| l.items << c }
          grid << l
        end
        return grid
      end
      ordered.each do |child|
        line = lines.last
        used = line.items.sum(&.base) + @gap.x * {line.items.size - 1, 0}.max
        if !single && !line.items.empty? && main_size > EPS &&
           used + @gap.x + child.base > main_size + EPS
          line = Line.new
          lines << line
        end
        line.items << child
      end
      lines
    end

    # Resolve each line's main sizes in place: grow distributes
    # positive free space proportionally to the factors (CSS: an
    # `auto`-basis child starts at its natural size and grows BEYOND
    # it — `flex: 1` content-based items stretch like in a browser),
    # shrink takes negative free space proportionally to
    # `shrink × size` (floor 0). Leftover free space stays for
    # justify-content.
    private def resolve_main(line : Line, main_size : Float64, row : Bool,
                             scrolls : Bool = false) : Nil
      items = line.items
      sizes = items.map(&.base)
      gaps = @gap.x * {items.size - 1, 0}.max

      # Grid mode: every item is an equal `1fr` track — the line's
      # main size split into whole tracks (a partially filled last
      # line still uses whole tracks, like CSS grid).
      if @columns > 0 && main_size > EPS && !items.empty?
        track = {(main_size - @gap.x * (@columns - 1)) / @columns, 0.0}.max
        line.sizes = items.map { track }
        return
      end

      # An INDEFINITE main axis (a column flex in flow, no explicit
      # height — CSS `height: auto`): the container grows with its
      # content, there is no free space and no overflow — children
      # keep their natural sizes (no grow, no shrink).
      if main_size <= EPS
        line.sizes = sizes
        return
      end

      free = main_size - sizes.sum - gaps
      if free > EPS
        # grow: CSS free-space distribution — every grower takes its
        # share of the free space, auto-basis children included (a
        # max-content cap belongs on `max-width`, not on flex-grow)
        loop do
          free = main_size - sizes.sum - gaps
          break if free <= EPS
          growers = items.each_index
            .select { |i| items[i].grow > 0.0 }.to_a
          break if growers.empty?
          sum_grow = growers.sum { |i| items[i].grow }
          break if sum_grow <= 0.0
          moved = false
          growers.each do |i|
            take = free * items[i].grow / sum_grow
            if take > EPS
              sizes[i] += take
              moved = true
            end
          end
          break unless moved
        end
      elsif free < -EPS
        # CSS `min-height: auto`: a flex item never shrinks below its
        # content size. Inside a scroll region (`scrolls` — the Ui is
        # v_overflow, CSS overflow-y) the container must SCROLL past
        # the fold instead of squeezing the children to nothing: keep
        # the natural sizes, the content allocates below and the
        # scroller picks it up.
        return line.sizes = sizes if scrolls
        total = items.each_index.sum do |i|
          items[i].shrink > 0.0 ? items[i].shrink * sizes[i] : 0.0
        end
        if total > 0.0
          items.each_index do |i|
            next unless items[i].shrink > 0.0
            cut = -free * items[i].shrink * sizes[i] / total
            # CSS §4.5 automatic minimum: the item's recorded content
            # floor (Ui#record_flex_item_min — a Button's label never
            # reflows). Shrunk below it the row OVERFLOWS instead
            # (CSS `overflow: visible`) — the widget never gets a slot
            # too small for its content, so no ellipsis where a
            # browser would show none either. Reflowing items (nil)
            # shrink toward 0 as before. An EXPLICIT min-width/
            # min-height (#min_main) floors alongside it (the bigger
            # of the two wins — CSS §9.9 step 4).
            floor = main_floor(items[i], row)
            sizes[i] = if (f = floor) && sizes[i] - cut < f
              f
            else
              {sizes[i] - cut, 0.0}.max
            end
          end
        end
      end

      # CSS §9.9 step 4: the resolved flexible length clamps to the
      # item's explicit min main size whatever produced it — basis,
      # grow or shrink. Without it a `flex-basis: 0` grower with a
      # `min-width` collapses to its share of the leftover below the
      # declared floor.
      items.each_index do |i|
        next unless (mn = items[i].min_main) && mn > 0.0
        sizes[i] = {sizes[i], mn}.max
      end

      line.sizes = sizes
    end

    # `align-content: stretch` (wrap only, definite cross axis): grow
    # each line's cross extent onto the leftover. The space-* modes
    # are placement, not extent — they run in #place.
    private def stretch_lines(lines : Array(Line),
                              cross_size : Float64) : Array(Float64)?
      return nil unless lines.size > 1 && cross_size > EPS
      crosses = lines.map(&.cross)
      extra = cross_size - crosses.sum - @gap.y * (lines.size - 1)
      return nil if extra <= EPS
      return nil unless @align_content == :stretch
      crosses.map { |c| c + extra / lines.size }
    end

    # --- placement ---------------------------------------------------------

    # Compute every child's slot rect: line cross positions
    # (align-content / wrap-reverse), main offsets inside the line
    # (justify-content, direction reversed), child cross position
    # (align-items / align-self).
    private def place(lines : Array(Line), ui : Ui, row : Bool,
                      rev_main : Bool, wrap_reverse : Bool,
                      main_size : Float64, cross_size : Float64,
                      line_crosses : Array(Float64)?) : Nil
      crosses = line_crosses || lines.map(&.cross)
      gaps_cross = @gap.y * (lines.size - 1)
      extra_cross = cross_size > EPS ?
        {cross_size - crosses.sum - gaps_cross, 0.0}.max : 0.0
      cross_at = line_cross_positions(crosses, extra_cross)

      lines.each_with_index do |line, li|
        line.cross = crosses[li]
        sizes = line.sizes
        used = sizes.sum + @gap.x * {sizes.size - 1, 0}.max
        free = main_size > EPS ? main_size - used : 0.0
        # CSS overflow alignment (§8.2): the space-* distributions only
        # share POSITIVE free space — under a negative one (the line
        # overflows — min floors, unbreakable content) they degrade to
        # flex-start: items pack from the main start and overflow the
        # far edge. Negative offsets would pull each item LEFT onto its
        # predecessor — literal overlap (the FDC header: a min-floored
        # button riding onto the navbar). :end / :center keep unsafe
        # alignment — their negative offsets OVERFLOW past the start
        # edge (end) / both edges (center), which is what CSS does too.
        just_free = case @justify
                    when :space_between, :space_around, :space_evenly
                      {free, 0.0}.max
                    else
                      free
                    end
        # CSS §8.1 main-axis auto margins: positive free space
        # distributes equally onto them BEFORE justify-content — which
        # auto margins then neutralize. A start-auto margin shifts its
        # item (and whatever follows); an end-auto margin pushes the
        # items after it. `.bottombar { margin-top: auto }` in a column
        # pins to the container's bottom this way.
        autos = line.items.count { |c|
          c.margin_main_start_auto || c.margin_main_end_auto
        }
        auto_share = autos > 0 && free > EPS ? free / autos : 0.0
        offsets = auto_share > 0.0 ?
          justify_offsets(sizes.size, 0.0) :
          justify_offsets(sizes.size, just_free)

        cross_pos = cross_at[li]
        # wrap-reverse mirrors the line stack on the cross axis.
        if wrap_reverse && cross_size > EPS
          cross_pos = cross_size - cross_pos - line.cross
        end

        # Accumulated main position on the logical axis (main-start).
        logical = 0.0
        line.items.each_with_index do |child, i|
          size_i = sizes[i]
          logical_pos = logical + offsets[i] +
            (auto_share > 0.0 && child.margin_main_start_auto ? auto_share : 0.0)
          # row-reverse / column-reverse mirror the logical axis.
          main_pos = rev_main && main_size > EPS ?
            main_size - logical_pos - size_i : logical_pos

          a = child.align_self || @align
          slot_cross, cross_off = cross_slot(child, a, line.cross, row)
          cell_cross_pos = cross_pos + cross_off
          # The exact extent travels with the slot (see Child#exact_size):
          # what the Rect below re-derives through min/max can drift.
          child.exact_size = row ? Vec2.new(size_i, slot_cross)
                                 : Vec2.new(slot_cross, size_i)

          child.slot = if row
            Rect.from_min_size(
              Pos2.new(ui.max_rect.min.x + main_pos,
                ui.max_rect.min.y + cell_cross_pos),
              Vec2.new(size_i, slot_cross))
          else
            Rect.from_min_size(
              Pos2.new(ui.max_rect.min.x + cell_cross_pos,
                ui.max_rect.min.y + main_pos),
              Vec2.new(slot_cross, size_i))
          end
          logical += size_i + @gap.x
          # An END auto margin occupies space AFTER its item — the
          # following items (and only them) shift past it.
          logical += auto_share if auto_share > 0.0 && child.margin_main_end_auto
        end
      end
    end

    # Line start offsets on the cross axis (align-content; `extra` is
    # the leftover after the lines' extents).
    private def line_cross_positions(crosses : Array(Float64),
                                     extra : Float64) : Array(Float64)
      pos = [] of Float64
      acc = 0.0
      count = crosses.size
      crosses.each_with_index do |c, i|
        offset = case @align_content
                 when :end           then extra
                 when :center        then extra / 2.0
                 when :space_between then count > 1 ? i * extra / (count - 1) : 0.0
                 when :space_around  then i * (extra / count) + extra / (2 * count)
                 when :space_evenly  then (i + 1) * extra / (count + 1)
                 else                     0.0 # :stretch, :start
                 end
        pos << acc + offset
        acc += c + @gap.y
      end
      pos
    end

    # Main-axis offsets inside a line (justify-content), one per item.
    private def justify_offsets(count : Int32, free : Float64) : Array(Float64)
      (0...count).map do |i|
        case @justify
        when :end           then free
        when :center        then free / 2.0
        when :space_between then count > 1 ? i * free / (count - 1) : 0.0
        when :space_around  then i * (free / count) + free / (2 * count)
        when :space_evenly  then (i + 1) * free / (count + 1)
        else                     0.0 # :start
        end
      end
    end

    # The child's cross extent and offset inside its line
    # (align-items / align-self). `stretch` gives the child the whole
    # line extent (the child decides whether to fill it); `baseline`
    # is approximated as bottom-alignment (SPEC.md).
    private def cross_slot(child : Child, a : Symbol, line_cross : Float64,
                           row : Bool) : Tuple(Float64, Float64)
      natural = row ? child.natural.y : child.natural.x
      case a
      when :stretch         then {line_cross, 0.0}
      when :center          then {natural, (line_cross - natural) / 2.0}
      when :end, :baseline  then {natural, line_cross - natural}
      else                       # :start
        {natural, 0.0}
      end
    end

    # --- CSS spellings (also used by Ui#flex for the ECSS cascade) -------

    def self.parse_direction(s : String?) : Symbol?
      case s
      when "row"            then :row
      when "row-reverse"    then :row_reverse
      when "column"         then :column
      when "column-reverse" then :column_reverse
      end
    end

    def self.parse_wrap(s : String?) : Symbol?
      case s
      when "nowrap"       then :nowrap
      when "wrap"         then :wrap
      when "wrap-reverse" then :wrap_reverse
      end
    end

    def self.parse_justify(s : String?) : Symbol?
      case s
      when "flex-start", "start"  then :start
      when "center"               then :center
      when "flex-end", "end"      then :end
      when "space-between"        then :space_between
      when "space-around"         then :space_around
      when "space-evenly"         then :space_evenly
      end
    end

    def self.parse_cross_align(s : String?) : Symbol?
      case s
      when "stretch"              then :stretch
      when "flex-start", "start"  then :start
      when "center"               then :center
      when "flex-end", "end"      then :end
      when "baseline"             then :baseline
      end
    end

    # align-content accepts both the cross-axis keywords and the
    # space-* distributions.
    def self.parse_align_content(s : String?) : Symbol?
      parse_cross_align(s) || parse_justify(s)
    end
  end
end
