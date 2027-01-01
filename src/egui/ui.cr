# Port of egui_upstream/crates/egui/src/ui.rs.
#
# `Ui` is a layout region: a cursor advancing through `max_rect`,
# minting child ids, and handing widgets their rects + `Response`s.
# Everything here mirrors the upstream mechanics kept for slice 1:
# `allocate_at_least` → `interact` → paint → return Response.

module Egui
  # Virtualization bookkeeping a `virtual:` ScrollArea pushes onto its
  # inner Ui (consumed by `Ui#virtual_row`): the per-row extent cache
  # (shared with Memory — it survives frames) and the visible band, in
  # the inner Ui's own coordinates, padded by the scroll's margin.
  class VirtualRowState
    getter heights : Hash(UInt64, Tuple(Float64, UInt64))
    getter band_top : Float64
    getter band_bottom : Float64

    def initialize(@heights, @band_top, @band_bottom)
    end

    def visible?(top : Float64, bottom : Float64) : Bool
      bottom >= @band_top && top <= @band_bottom
    end
  end

  class Ui
    # Пул кадровых регионов (m2-gc, Context#pool_for): Ui/панели/окна
    # рождаются и умирают в пределах одного вызова — выдаются из пула
    # (panel_ui, window), reset конфигурирует на месте, release после
    # блока. Контракт: после pool.get ОБЯЗАТЕЛЬНО reset(...) — между
    # ним и выдачей объект пуст.
    include ReusableObject
    # The shared no-hover default of #scope_hover_ids (never mutated:
    # Ui#box dups before appending).
    SCOPE_HOVER_EMPTY = [] of Id

    getter ctx : Context
    getter id : Id
    getter max_rect : Rect

    # The region narrowing for a band-clamped line box (see
    # #place_line_beside_floats): the html walk shrinks the line's
    # region to the float window BEFORE its runs allocate, so the
    # runs' wrap decisions read the window width.
    def max_rect=(r : Rect) : Nil
      @max_rect = r
    end
    getter min_rect : Rect
    getter layout : Layout
    property cursor : Pos2
    # egui `Region::expand_to_include_rect`: containers grow their
    # bounding box to cover child regions laid out manually.
    setter min_rect : Rect
    # Layer widgets created through this Ui belong to (egui WidgetRect's
    # layer_id) — hit-testing and paint order both read it.
    property layer : LayerId
    # egui `Ui::clip_rect`: widgets laid out through this Ui are only
    # interactable inside this rect (panels/windows/scroll viewports
    # clip their contents; overflowing parts are painted over).
    property clip : Rect
    # CSS `overflow-y`: when true, vertical allocations are NOT
    # clamped to `max_rect`'s bottom edge — content may extend below
    # (clipped by `clip`, scrollable through a ScrollArea viewport)
    # instead of collapsing into zero-height rows. `available_height`
    # stays bounded by `max_rect`, so fill-height widgets keep sizing
    # to the viewport. Set by `ScrollArea#show` on its inner Ui.
    property v_overflow : Bool = false
    # Virtual-scroll state (see ScrollArea `virtual:`): set on the
    # scroll's inner Ui, inherited by child regions — #virtual_row
    # reads it. Nil outside a virtual scroll.
    property virtual_rows : VirtualRowState? = nil
    # CSS-like style scope (see #with_style_scope): the dotted class
    # prefix widgets added through this Ui style under — nil = no
    # scope, widgets ride their plain `style_class`. A child Ui
    # inherits it (see #child_ui), so scoping is opt-in per container
    # and flows down the whole subtree.
    getter style_scope : String?
    # Boxes whose hover gates this subtree's `:hover` state layer (CSS
    # `.tile:hover .tile-name` — see Ui#box's hover sensing and
    # Widget#vars_for): the box's CHILD-UI id of every ancestor box
    # that declared a `:hover` rule. Inherited by child Ui's like
    # #style_scope. The shared empty default keeps Ui allocation-free
    # until a hover-scoping box actually appears.
    property scope_hover_ids : Array(Id) = SCOPE_HOVER_EMPTY
    # CSS structural pseudo-class markers (`:first-child` /
    # `:last-child`): the DOM-walking renderer (exml/flex/html) sets
    # these on the PARENT Ui right before the boundary child renders;
    # `Ui#box` consumes them (into its cascade state) and clears —
    # they never leak into the subtree (child Ui's start false).
    property pending_last_child : Bool = false
    property pending_first_child : Bool = false
    # CSS containing block for `position: absolute` descendants (see
    # Ui#box_positioning): the rect of the nearest positioned (`position:
    # relative|absolute|fixed`) ancestor box, inherited by child Ui's —
    # nil = none yet, `absolute` then falls back to the viewport
    # (`fixed` always uses the viewport, CSS semantics).
    property pos_context : Rect?
    # The positioned-ancestor chain of a region (see #pos_chain_includes?):
    # `pos_own_id` — this Ui is the content of a positioned box (a
    # containing block: #box's relative/sticky branch, #placed_box) with
    # that id, nil otherwise; `pos_ancestor` — the content Ui of the
    # nearest such ancestor. Inherited by child Ui's like `pos_context`,
    # frame-lived references to pooled Ui's (no allocation). Read by
    # #placed_box: an absolute box escapes the overflow clip of every
    # ancestor bracket whose owner is NOT on this chain (CSS 2.1 §11.1.1,
    # Painter#abspos_exempt).
    property pos_own_id : Id? = nil
    property pos_ancestor : Ui? = nil
    # The paint slot of the nearest positioned ancestor's unit (see
    # #box's z lift and #placed_box): the layer a z-auto/0 positioned
    # child of that unit nests past. Inherited by child Ui's like
    # `pos_context` — the walk-moment `painter.layer` is NOT the same
    # thing (an inline-band flush lifts it temporarily; a blockified
    # `position:absolute` inline placed inside must still base on the
    # unit slot, not the inline band — absolute-replaced-height-007).
    property unit_slot : Int32 = DOC_PAINT_BASE_Z
    # Whether `unit_slot` came from an EXPLICIT z-index (a REAL
    # stacking context, CSS-wise): z-auto descendants of such a unit
    # map document-absolutely (they join that context's bands), they
    # do not nest past it.
    property unit_explicit : Bool = false
    # CSS scroll viewport context for `position: sticky` (see
    # Ui#sticky_shift): the nearest enclosing ScrollArea's visible port
    # plus the scroll offset this frame's layout is translated by.
    # Set by ScrollArea on its inner content Ui, inherited by every
    # descendant Ui — nil = no scroller above, sticky degenerates to
    # the natural flow position.
    property scroll_port : ScrollPort?

    # CSS margin flow state (see #reserve_flow_margin): the explicit
    # trailing margin of the PREVIOUS flow item in this Ui (`nil` = not
    # set — the default item_spacing gap applies), the pending margins of
    # the CURRENT item (set by the widget before its allocation), and
    # whether any flow item was laid out yet (the first item's leading
    # margin applies from the content top — there is no default gap
    # before it to subtract). Child Ui's start fresh: a box's children
    # are a new flow sequence.
    @flow_prev_v : Float64? = nil
    @flow_prev_h : Float64? = nil
    @flow_pending : StyleBox? = nil
    # The last flow item's full margin box (see #record_flow_trailing):
    # the out-of-flow shrink-wrap (#placed_box) reads the trailing
    # right/bottom margins the flow bookkeeping itself drops.
    getter flow_trailing : StyleBox? = nil
    # CSS `direction: rtl` flow (inherited): an out-of-flow child with
    # auto left/right pins its RIGHT margin edge at the static position
    # — the flow region's right edge (CSS 10.3.7, #placed_box).
    property rtl_static : Bool = false
    @flow_started : Bool = false
    # The leading-gap correction the CURRENT item consumed at its start
    # (#apply_flow_gap) and the previous sibling's trailing margin that
    # went into it — a self-collapsing box (zero outer height) rolls the
    # gap back and merges all adjoining margins into one (CSS 8.3.1,
    # see the tail of #box).
    @flow_gap_applied : Float64 = 0.0
    @flow_gap_prev : Float64? = nil

    # Band leaves (NO_MUTATIONS): фильтрованный ход детей контейнера
    # восстанавливает входящее flow-состояние каждого ребёнка из
    # layout-таблицы (capture его снял на холодном кадре) — тогда
    # коррекция #apply_flow_gap на band-кадре совпадает с полным
    # обходом попиксно, каким бы ни был набор отрисованных детей.
    property flow_prev_v : Float64?
    property flow_started : Bool

    # Horizontal-row line wrapping (CSS `flex-wrap: wrap`, on by
    # default in #horizontal): when the next widget does not fit the
    # remaining row width — and would fit on a fresh line — the
    # cursor breaks to a new line instead of pinning the widget at
    # the region edge as a zero-remainder rect. Mobile-safe default:
    # nothing runs off the screen edge just because a row overflows.
    # (The FULL flexbox — direction/justify/align/grow/order/gap — is
    # `Ui#flex` / `Egui::Flex`, SPEC.md §8; this is the cursor-flow
    # wrap the default layout uses.)
    property wrap_x : Bool = false
    # One-shot inline glue (CSS soft wrap opportunities, the document
    # renderer): when set, the NEXT allocation in a wrap-capable row
    # does not line-break — adjacent inline runs with no whitespace
    # between them form one unbreakable sequence, so a run continues
    # on the line even past the row's far edge (`<span>a</span><span>b</span>`
    # overflows instead of wrapping at the element boundary). Consumed
    # by the next #allocate_space.
    @glue_next : Bool = false

    # Mark the next allocation as glued to the previous inline run —
    # no soft wrap opportunity before it (see @glue_next).
    def no_line_break_before : Nil
      @glue_next = true
    end

    # Tight flow (the CSS layout model, the document renderer): the
    # flow advances by content sizes ALONE — no engine item spacing
    # between siblings, between wrapped lines or across a `<br>` hard
    # break. Gaps belong to margins (`Html`'s vocabulary reserves
    # them); a browser's line boxes stack flush, `line-height` is the
    # whole pitch. Off by default — the egui widget vocabulary keeps
    # its spaced flow.
    property? tight_flow : Bool = false

    # Set while a `display: flex` container's declaration block runs
    # (see Ui#flex / Html `div(style: "display:flex")`): every widget
    # (#add/#add_sized) and container (#box/#horizontal) added through
    # this Ui becomes a FLEX ITEM of the captured Flex instead of
    # flowing by the cursor — the Ui-level flex interception. Cleared
    # around the flex container's own box, so the container itself
    # stays in its parent's flow; child Ui's inherit the capture
    # (#enabled/#scope blocks inside a flex div route too). The Flex
    # child cells never carry it (they are created from the flex's
    # inner region), so routing cannot recurse.
    property flex_capture : Flex? = nil

    # Cross-axis growth direction of a horizontal row (see #horizontal
    # and #allocate_space): true only for a row opened inside an
    # up-flowing (bottom_up) region — the row band then hugs the flow
    # line from above and grows upward, instead of the default
    # downward growth. Never set by hand; #horizontal flips it.
    property cross_up : Bool = false

    # This Ui is a flex item's MEASURE cell (Flex pass 1): block boxes
    # inside shrink-to-fit instead of stretching to the region's right
    # edge — CSS flexbox, where a block child of a flex container is an
    # ITEM whose `width: auto` sizes to content. Without the flag a
    # box item measures at the full available width and justify-content
    # has no free space to distribute. Set only by Flex's measure pass;
    # the real-pass cells stretch into their slots as before.
    property flex_item_measure : Bool = false

    # CSS flexbox §4.5 — the AUTOMATIC MINIMUM SIZE of a flex item
    # (`min-width/height: auto`): the content-based floor the flex
    # distribution must not shrink the item below. A widget whose
    # content cannot reflow (a Button's label never wraps — the
    # ellipsis is the HOST's overflow policy, not a license for the
    # row to squeeze the item) records its pre-allocation desired
    # size here during ANY pass; the flex measure pass picks it up as
    # the item's shrink floor. Widgets that reflow (wrapping labels,
    # re-flowing boxes) record nothing — nil = no floor, shrink as
    # before. Max-merge on repeat records: a cell holding several
    # nowrap widgets (a grouped column) floors at the widest of them.
    # Only flex item cells are ever read; the record on any other Ui
    # is write-only noise, cleared by #reset.
    property flex_item_min : Vec2? = nil

    # See #flex_item_min: a widget's content floor declaration, merged
    # per-axis as the MAX (the column-grouping approximation — a row
    # of nowrap widgets inside one cell would need the sum).
    def record_flex_item_min(size : Vec2) : Nil
      if (m = @flex_item_min)
        @flex_item_min = Vec2.new({m.x, size.x}.max, {m.y, size.y}.max)
      else
        @flex_item_min = size
      end
    end

    # This Ui lays out INSIDE a shrink-to-fit box (the inline_row hug
    # of `Ui#box` — an inline-block/atomic inline): a flow child's
    # `margin-left` shift then feeds the hug extent (CSS 10.3.5 — the
    # preferred width is the widest child MARGIN box), instead of the
    # paint-only shift the plain block flow sees (the animated-margin
    # contract of the #box flow tail). Set on the child Ui of every
    # inline_row box; the #box flow tail consults it.
    property shrink_ctx : Bool = false

    # This Ui is a flex item's REAL cell (Flex pass 2) whose slot is
    # BIGGER than the measured natural size — i.e. the item actually
    # grew or stretched. CSS: the slot IS the item's definite extent,
    # so a box rendering into this cell treats the region as a
    # definite height instead of the content-driven 1e6 (a nested flex
    # then has a definite main axis and justify-content centers from
    # the first frame). Slots never shrink below the natural size, so
    # the bounded region can never squeeze content.
    property flex_cell : Bool = false

    # This Ui is a flex item's REAL cell (Flex pass 2) carrying the
    # flex CONTAINER's content size for the item's own percentage
    # extents. CSS: a flex item's containing block is the flex
    # container, so its `width: 74%` resolves against the container —
    # never against the slot the distribution already sized FROM that
    # same percentage (a two-part splitbar `74%`+`26%` would otherwise
    # compound: the real pass re-resolves 74% against the 74% slot).
    # Only the main axis differs from the cell (x for a row flex, y
    # for a column one); the cross base stays the cell's own. Nested
    # content is unaffected — child Ui's never inherit it.
    property flex_item_percent_base : Vec2? = nil

    # This Ui is a container cell (a flex item's real/measure cell)
    # carrying the slot's EXACT extent. THE canonical room for
    # anything laid out inside: a size placed into a `Rect` loses an
    # ULP to the coordinate round-trip — `Rect` stores min+max, so
    # `Rect#width` recomputes `(min.x + w) − min.x`, which rounds
    # against min.x and can land BELOW w. A wrapped label laying out
    # against that dusty room wrapped an EXACTLY-fitting caption onto
    # a second line (a flex-centered slabel on 392.727…pt phone
    # screens): the last word cost to ~1e-14 of float dust. Set by
    # Flex for every child cell (the measure cell included);
    # `#available_width`/`#available_height` read it canonically —
    # the slot's own size minus the cursor's advance INSIDE it (a
    # fresh cell advances exactly 0.0, so the room equals the slot
    # size bitwise). Nested child Uis re-seed their own (never
    # inherited), same as `flex_item_percent_base`.
    property definite_size : Vec2? = nil

    @child_counter : UInt64 = 0
    # read by the exml renderer's below-clip culling (extent records)
    getter child_counter : UInt64
    # Band rendering (NO_MUTATIONS): the band path seeds the counter
    # with the table's cumulative id base so skipped off-band blocks
    # never shift the ids of the rendered ones (same trick as
    # #cull_subtree / #virtual_row, applied at block granularity).
    setter child_counter : UInt64

    # Horizontal-row cross-axis extent (upstream's cursor cross sides):
    # the height of the row built so far — the max of every widget
    # placed on it, seeded by #horizontal with `interact_size.y`
    # (upstream's initial row height). Each new widget is vertically
    # CENTERED within it (upstream `Layout::cross_align == Align::Center`
    # for horizontal layouts), and the row only ever grows DOWN
    # (upstream: "for horizontal layouts we always want to expand down,
    # or we will overlap the row above"). Without this every widget in
    # a mixed-height row (checkbox + label + DragValue) top-aligns and
    # their centers scatter by a pixel or two. Only read for
    # left_to_right layouts.
    @row_h : Float64 = 0.0

    # The flow row height (see #@row_h): read/restored by the html
    # line-box two-pass — #flush_inline measures the row at the same
    # origin #horizontal would open it at.
    property row_h : Float64

    # Seed the row height (see #@row_h): #horizontal and #add_sized open
    # a row whose baseline height is known upfront.
    def seed_row_height(h : Float64) : Nil
      @row_h = {@row_h, h}.max
    end

    # The cross-axis alignment of the NEXT widget placed on a
    # horizontal row (the CSS `vertical-align` of an inline replaced
    # element — `:bottom` pins it to the row band's bottom edge, the
    # default centers). Consumed once by #allocate_space.
    @pending_cross_align : Symbol? = nil

    def cross_align(a : Symbol) : Nil
      @pending_cross_align = a
    end

    # CSS parent-first-child margin collapse: the enclosing box's own
    # resolved top margin (see Ui#box). The FIRST flow item's leading
    # margin collapses with it (#apply_flow_gap) — the gap shrinks by
    # what the box already reserved outside its content area, to zero
    # when the box's margin is the larger of the two.
    getter margin_absorb : Float64 = 0.0

    def margin_absorb=(v : Float64) : Nil
      @margin_absorb = {v, 0.0}.max
    end

    # CSS §9.5 float clearing for WRAPPED lines: the hook takes the
    # fresh line's y and the pending widget's width, returns the
    # line's (x, y) — the left bound at a y where the content fits
    # beside the float bands (the line sinks below the blocking
    # bands, CSS §9.5.1). The html walk sets it on a wrap-capable
    # line box; nil = wrapped lines reset to the region's left edge.
    # #wrap_line_floor keeps the UN-clamped line left — the band-clear
    # bound floors there, while the region itself may shrink to the
    # first line's band edge.
    property wrap_line_left : Proc(Float64, Float64, Tuple(Float64, Float64))? = nil
    property wrap_line_floor : Float64? = nil

    # The current row band's cross extent — the tallest widget seen on
    # the line so far (seeded at `interact_size.y`). A cross-axis
    # consumer that cannot use the region's 1e6 content-driven extent
    # (a vertical `Separator` inside a horizontal row) sizes to this
    # instead of blowing the flow past the panel.
    def row_band_height : Float64
      {@row_h, style.spacing.interact_size.y}.max
    end

    # The exact-size cell of #add_sized, when this Ui is one (nil for
    # every flow region). A widget in an exact cell FILLS it — the
    # upstream `add_sized` contract ("make the widget exactly this
    # size"): the natural/content size only governs layout in flow
    # regions, in a sized cell it is the CELL that wins (see
    # #allocate_at_least). Not inherited by child regions — only the
    # single widget placed by #add_sized sees it.
    @exact_cell : Rect? = nil

    protected def exact_cell=(rect : Rect?) : Nil
      @exact_cell = rect
    end

    def initialize(@ctx : Context, @id : Id, @max_rect : Rect,
                   @layout : Layout = Layout.top_down)
      Egui.finite_guard("Ui#initialize: max_rect", @max_rect.size, @max_rect)
      # rendering_direction :up (bottom_up layout, dialogue mode): the
      # cursor starts at the region's bottom-left corner and the flow
      # marches upward; every other direction starts at the top-left.
      @cursor = @layout.bottom_up? ? Pos2.new(@max_rect.min.x, @max_rect.bottom)
                                   : @max_rect.min
      @min_rect = Rect.new(@cursor, @cursor)
      @layer = LayerId.background
      @clip = Rect.infinite
      @style_scope = nil
    end

    # Конфигурация выданного из пула региона — поле в поле повторяет
    # initialize ПЛЮС полный сброс пер-кадрового состояния (все property-
    # дефолты: overflow/scope/flow/css-контексты). Пропущенное поле =
    # протечка стейта между кадрами, спек фиксирует симметрию.
    def reset(ctx : Context, id : Id, max_rect : Rect,
              layout : Layout = Layout.top_down) : Nil
      @ctx = ctx
      @id = id
      @max_rect = max_rect
      @layout = layout
      Egui.finite_guard("Ui#reset: max_rect", @max_rect.size, @max_rect)
      @cursor = @layout.bottom_up? ? Pos2.new(@max_rect.min.x, @max_rect.bottom)
                                   : @max_rect.min
      @min_rect = Rect.new(@cursor, @cursor)
      @layer = LayerId.background
      @clip = Rect.infinite
      @style_scope = nil
      @v_overflow = false
      @virtual_rows = nil
      # Общий константный массив (никогда не мутируется — #box дупит
      # перед добавлением), не новый Array.
      @scope_hover_ids = SCOPE_HOVER_EMPTY
      @pending_last_child = false
      @pending_first_child = false
      @pos_context = nil
      @pos_own_id = nil
      @pos_ancestor = nil
      @unit_slot = DOC_PAINT_BASE_Z
      @unit_explicit = false
      @scroll_port = nil
      @flow_prev_v = nil
      @flow_prev_h = nil
      @flow_pending = nil
      @flow_started = false
      @flow_gap_applied = 0.0
      @flow_gap_prev = nil
      @flow_trailing = nil
      @glue_next = false
      @child_counter = 0
      @row_h = 0.0
      @pending_cross_align = nil
      @margin_absorb = 0.0
      @exact_cell = nil
      @wrap_x = false
      @rtl_static = false
      @flex_capture = nil
      # Flex-пасс-специфика ячеек (m2-gc, пул флекс-селлов): measure-
      # pass ставит flex_item_measure=true + definite_size=Vec2(w, 1e6);
      # real-pass — flex_cell + percent_base. reset НЕ сбрасывал их —
      # переиспользованная ячейка тащила стейл прошлого пасса в новый
      # (measure-флаг в real-pass = shrink-to-fit, 1e6 definite height
      # = «высота бесконечна») — раскладка плыла. Для panel_ui/window
      # это тоже корректно: child_ui всегда начинался с дефолтов.
      @flex_item_measure = false
      @flex_cell = false
      @definite_size = nil
      @flex_item_percent_base = nil
      @flex_item_min = nil
      # cross_up ставится ТОЛЬКО восходящей row-веткой #box — пул без
      # сброса протаскивал его в обычные регионы (раскладка детей
      # переворачивалась, transform_spec ловил).
      @cross_up = false
    end

    # ReusableObject: симметрично reset — все пер-кадровые поля в
    # дефолт (параметры не имеют смысла без перепривязки региона).
    def clear! : Nil
      reset(@ctx, @id, @max_rect, @layout)
    end

    # rendering_direction (`:down` by default, `:up` for the bottom_up
    # layout): the vertical axis this region lays widgets out along.
    # Architectural, not per-widget — every widget places itself
    # through #allocate_space, so labels, buttons, frames, rows… all
    # flip together with the region (see #with_rendering_direction).
    def rendering_direction : Symbol
      @layout.bottom_up? ? :up : :down
    end

    def style : Style
      @ctx.style
    end

    # The font stack this Ui's text measures through: the theme's
    # `font_family` resolved via `Context#fonts_for` (nil family = the
    # primary stack). Widgets whose effective style carries a family
    # (class rules / inline / inspector cascade) resolve their own
    # `ctx.fonts_for(style.font_family)` instead — this helper is the
    # "whatever the ambient theme says" default.
    def fonts : Fonts
      @ctx.fonts_for(style.font_family)
    end

    def painter : Painter
      @ctx.painter
    end

    # egui `ui.next_auto_id()`: parent id + incrementing child salt.
    def next_widget_id : Id
      @child_counter += 1
      @id.child(@child_counter)
    end

    # The id the NEXT #next_widget_id would mint, without consuming it
    # (paint-cache gate — see Widget#cache_id).
    def peek_next_widget_id : Id
      @id.child(@child_counter + 1)
    end

    # A stable, route-addressable widget id: this Ui's id + the name.
    # When the router owes this page a focus fragment (`main/page#name`
    # from `--page` or navigate) and `name` matches, the id is also
    # given keyboard focus right away — that is how deep links land on
    # a widget. Widgets opt in via their `focus_id:` parameter.
    def named_id(name : String) : Id
      id = @id.child(Id.from("named/#{name}").value)
      if (router = @ctx.router?) && router.fragment_armed?(name)
        @ctx.memory.focus.request(id)
      end
      id
    end

    # Global DEFAULT widget size (egui.cr, no upstream counterpart):
    # the fallback floor a widget falls back to when neither its
    # content nor an explicit size (`min_size:`, `add_sized`) defines
    # one — a widget may be larger, but its size never collapses to
    # zero. Window-frame chrome is exempt (it passes its own exact
    # sizes). Panels have their own default (`Context::PANEL_MIN_SIZE`).
    DEFAULT_WIDGET_SIZE = 10.0

    # egui `Ui::allocate_at_least`: place a widget of `size` at the
    # cursor, grow `min_rect`, advance the cursor.
    #
    # Max-size rule (egui.cr guarantee, no upstream counterpart): a
    # widget rect never extends past `max_rect`'s far corner — the
    # effective max width/height of every widget is at least bounded
    # by its parent region. How a widget FITS inside the bound is the
    # widget's own policy (Label `wrap`, TextEdit horizontal scroll,
    # plain clipping otherwise); this is the hard floor that makes
    # "long content grows past the parent" impossible. Regions with a
    # semi-infinite `max_rect` (frames, scroll contents) are
    # unaffected by the clamp — and so are `v_overflow` regions (CSS
    # `overflow-y`: the content grows past the bottom on purpose,
    # clipped by `clip` and scrolled by the owning ScrollArea).
    # The flow advance spacing: zero in tight flow (CSS — gaps are
    # margins), the theme item spacing otherwise. Public for the same
    # two-pass line-box reader (#flush_inline).
    def flow_spacing : Vec2
      tight_flow? ? Vec2.zero : style.spacing.item_spacing
    end

    def allocate_space(size : Vec2) : Rect
      Egui.finite_guard("Ui#allocate_space: non-finite widget size", size)
      glued = @glue_next
      @glue_next = false
      if @layout.horizontal? && @wrap_x && !glued
        # Line wrap (see #wrap_x): break to a fresh line when the
        # widget cannot fit the remainder but fits a full line. A
        # widget wider than the WHOLE row stays put (the max-size
        # clamp applies, as before wrapping existed). A wrapped
        # galley may overshoot the row width by a hair (rounding, a
        # word slightly wider than the wrap limit) — tolerate up to
        # one item spacing so such a widget still breaks to a fresh
        # line instead of collapsing into the end-of-row sliver.
        # remaining = @max_rect.right - @cursor.x carries sub-pixel
        # float dust (the cursor accumulates sizes+gaps; `right` is the
        # max of a min+max pair) — compare with the layout epsilon so a
        # widget that EXACTLY fills the remainder does not break onto a
        # fresh line (the row then reads as jumping without a content
        # change; same dust class as the wrap-threshold bug).
        remaining = @max_rect.right - @cursor.x
        if @cursor.x > @max_rect.min.x && size.x > remaining + LAYOUT_EPSILON &&
           size.x <= @max_rect.width + style.spacing.item_spacing.x
          step = @row_h + flow_spacing.y
          # CSS §9.5: a wrapped line box clears the float bands — the
          # hook returns the fresh line's (x, y): the left bound at a y
          # where the pending content fits beside the bands (the line
          # sinks below the blocking ones).
          new_x, new_y = if (hook = @wrap_line_left)
            hook.call(@cursor.y + (@cross_up ? -step : step), size.x)
          else
            ny = @cursor.y + (@cross_up ? -step : step)
            {@max_rect.min.x, ny}
          end
          @cursor = Pos2.new(new_x, new_y)
          @row_h = 0.0 # the new line's height starts fresh
          @flow_prev_h = nil # ...and its inline margins start fresh too
        end
      end
      # CSS `margin` (see #reserve_flow_margin): the leading-side gap
      # correction runs AFTER the wrap branch, so a line-breaking
      # widget's `margin.left` lands on the fresh line, not the old
      # one's end.
      apply_flow_gap
      # Inline overflow continuation (wrap-capable rows): a widget
      # that stayed put — an unbreakable run wider than the row, or a
      # glued run past a full line — keeps its FULL width and marches
      # the cursor past the far edge. CSS: the line box overflows the
      # containing block, the following inline boxes continue after
      # it, and an `overflow: hidden` ancestor clips. The edge pin
      # below stays for no-wrap rows, where continuation meant widgets
      # marching one item spacing further out into the panel padding.
      overflow_x = @layout.horizontal? && @wrap_x &&
                   size.x > @max_rect.right - @cursor.x
      max_x = overflow_x ? @cursor.x + size.x
                         : { {@cursor.x + size.x, @max_rect.right}.min, @cursor.x }.max
      if @layout.horizontal?
        # Cross-axis centering (see #@row_h): center the widget within
        # the current row height, clamped to this region's far edge by
        # the max-size rule like everything else. In an up-flowing
        # parent (#cross_up) the row band hugs the flow line from
        # ABOVE and grows upward — the mirror of "horizontal rows
        # always expand down, or we will overlap the row above".
        @row_h = {@row_h, size.y}.max
        if @cross_up
          bottom = @cursor.y - (@row_h - size.y) / 2.0
          raw_top = bottom - size.y
          min_y = @v_overflow ? raw_top : {raw_top, @max_rect.min.y}.max
          min_y = {min_y, @cursor.y}.min
          rect = Rect.new(Pos2.new(@cursor.x, min_y), Pos2.new(max_x, bottom))
          frame_top = @v_overflow ? @cursor.y - @row_h
                                  : {@cursor.y - @row_h, @max_rect.min.y}.max
          @min_rect = @min_rect.union(
            Rect.new(Pos2.new(@cursor.x, {frame_top, @cursor.y}.min),
              Pos2.new(max_x, @cursor.y)))
        else
          # The pending cross alignment (see #cross_align): `:bottom`
          # pins the widget to the row band's bottom edge (`vertical-
          # align: bottom`), the default centers within the band.
          top = case @pending_cross_align
          when :bottom
            @cursor.y + @row_h - size.y
          when :top
            @cursor.y
          else
            @cursor.y + (@row_h - size.y) / 2.0
          end
          @pending_cross_align = nil
          raw_bottom = top + size.y
          max_y = @v_overflow ? raw_bottom : {raw_bottom, @max_rect.bottom}.min
          max_y = {max_y, @cursor.y}.max
          rect = Rect.new(Pos2.new(@cursor.x, top), Pos2.new(max_x, max_y))
          # The row slice (upstream's frame rect) reserves the FULL row
          # height even when the centered widget doesn't reach its bottom
          # edge — otherwise the region's bounding box would depend on
          # widget order.
          frame_bottom = @v_overflow ? @cursor.y + @row_h
                                     : {@cursor.y + @row_h, @max_rect.bottom}.min
          @min_rect = @min_rect.union(
            Rect.new(@cursor, Pos2.new(max_x, {frame_bottom, @cursor.y}.max)))
        end
      elsif @layout.bottom_up?
        # rendering_direction :up — the mirror of the top_down branch
        # below: the rect sits ABOVE the cursor, the max-size rule
        # clamps it to max_rect's top edge (v_overflow lets content
        # grow past it, CSS overflow-y flipped).
        raw_min_y = @cursor.y - size.y
        min_y = @v_overflow ? raw_min_y : {raw_min_y, @max_rect.min.y}.max
        min_y = {min_y, @cursor.y}.min
        rect = Rect.new(Pos2.new(@cursor.x, min_y), Pos2.new(max_x, @cursor.y))
        @min_rect = @min_rect.union(rect)
      else
        raw_y = @cursor.y + size.y
        max_y = @v_overflow ? raw_y : {raw_y, @max_rect.bottom}.min
        max_y = {max_y, @cursor.y}.max
        rect = Rect.new(@cursor, Pos2.new(max_x, max_y))
        @min_rect = @min_rect.union(rect)
      end
      @cursor = @layout.advance(@cursor, rect.size, flow_spacing)
      # A clamped allocation must not march the cursor past the
      # region's far edge (egui.cr fix, no upstream counterpart): in
      # an already-full horizontal row the follow-up widgets would get
      # zero-size rects BEYOND max_rect — outside the clip, out in the
      # panel padding — each marching one item_spacing further. Pin
      # them at the edge instead; they still don't fit, and the
      # widget's own policy (Button's ellipsis) renders what it can.
      # VERTICAL stays as-is: below-the-fold widgets in a bounded
      # region march down on purpose and the painter's row culling
      # hides them, so pinning them at the fold would stack them
      # visibly on the last fitting row.
      if @layout.horizontal? && !overflow_x
        @cursor = Pos2.new({@cursor.x, @max_rect.right}.min, @cursor.y)
      end
      # CSS `margin`: the trailing sides feed the NEXT sibling's gap
      # (see #record_flow_trailing).
      record_flow_trailing
      rect
    end

    def allocate_at_least(size : Vec2) : Rect
      # Exact-size cell (#add_sized): the widget fills the cell — the
      # upstream contract. Without this a sized Button hugs its natural
      # size at the cell's start (allocate_space only CLAMPS to
      # max_rect, it never grows UP to it), which is the "inline, not
      # block" look. The cell rect is already allocated and the parent
      # cursor already advanced (#add_sized did allocate_space itself),
      # so there is nothing else to do here.
      return @exact_cell.not_nil! if @exact_cell
      allocate_space(size)
    end

    # CSS `margin` for flow items (Label reads it from its class chain,
    # Ui#box from its style_class chain): the widget calls this BEFORE
    # its own allocation, passing the resolved margin box (nil = no
    # margin keys — the default item_spacing gap applies). Margins never
    # resize the widget's rect: the leading side shifts the flow cursor
    # (see #apply_flow_gap), the trailing side feeds the NEXT sibling's
    # gap (see #record_flow_trailing).
    def reserve_flow_margin(margin : StyleBox?) : Nil
      @flow_pending = margin
    end

    # Consume the flow-gap correction for the current item (#reserve
    # set the pending box; the previous item's trailing margin sits in
    # @flow_prev_*). Without explicit margins on either side nothing
    # moves — the default item_spacing gap (already applied by the
    # previous item's advance) stands. With at least one explicit side
    # the CSS semantics take over: vertical gap = max(prev.bottom,
    # cur.top) (sibling collapsing), horizontal gap = prev.right +
    # cur.left (flex/inline sum — no collapsing there). The FIRST item
    # has no default gap before it, so its leading margin applies in
    # full. Up-flowing (bottom_up) regions skip vertical margins, like
    # the historical box behavior.
    private def apply_flow_gap : Nil
      pend = @flow_pending
      # Per-item state: what this item's leading correction consumed
      # (see the self-collapse rollback in #box).
      @flow_gap_applied = 0.0
      @flow_gap_prev = nil
      if @layout.horizontal?
        prev = @flow_prev_h
        cur = pend.try(&.left)
        if prev || cur
          desired = (prev || 0.0) + (cur || 0.0)
          base = @flow_started ? flow_spacing.x : 0.0
          @cursor = Pos2.new(@cursor.x + desired - base, @cursor.y)
        end
      elsif @layout.vertical? && !@layout.bottom_up?
        prev = @flow_prev_v
        cur = pend.try(&.top)
        if prev || cur
          desired = margin_collapse_pair(prev || 0.0, cur || 0.0)
          # Parent-first-child collapse (see #margin_absorb): the
          # enclosing box's top margin sits outside the region — the
          # first item's leading margin collapses with it, only the
          # remainder applies inside. FIRST item only (`!@flow_started`)
          # — a margin-less previous sibling leaves `prev` nil too, and
          # its follower is a normal collapsed pair (CSS: gap = max(0,
          # cur.top)), not a parent-absorb case.
          if !@flow_started && prev.nil? && cur && @margin_absorb > 0
            desired = {cur - @margin_absorb, 0.0}.max
          end
          base = @flow_started ? flow_spacing.y : 0.0
          @flow_gap_applied = desired - base
          @flow_gap_prev = prev
          @cursor = Pos2.new(@cursor.x, @cursor.y + @flow_gap_applied)
        end
      end
      @flow_prev_v = nil
      @flow_prev_h = nil
    end

    # Apply a pending leading flow margin as direct flow space (see
    # #reserve_flow_margin / #apply_flow_gap): the same max-collapse
    # against the previous sibling's trailing margin and the
    # parent-first-child absorb, minus the item_spacing base. For
    # containers whose next allocation happens on a CHILD Ui (a
    # wrapping row — #flush_inline), the pending margin set before the
    # container never reaches a consuming allocation on THIS Ui and
    # would be lost — the gap goes in as plain space instead.
    def flush_flow_gap : Nil
      pend = @flow_pending
      @flow_pending = nil
      cur = pend.try(&.top)
      if @layout.vertical? && !@layout.bottom_up? && (cur || @flow_prev_v)
        desired = margin_collapse_pair(cur || 0.0, @flow_prev_v || 0.0)
        # Parent-first-child collapse (see #apply_flow_gap) — the
        # first item only (`!@flow_started`), same sibling rule.
        if !@flow_started && cur && @flow_prev_v.nil? && @margin_absorb > 0
          desired = {desired - @margin_absorb, 0.0}.max
        end
        base = @flow_started ? flow_spacing.y : 0.0
        gap = desired - base
        # The sibling channels are CONSUMED into the gap here — clear
        # them BEFORE the allocation, or #allocate_space's own
        # #apply_flow_gap applies the same prev margin a second time
        # (the gap rode the cursor twice: 16 → 32).
        @flow_prev_v = nil
        @flow_prev_h = nil
        allocate_space(Vec2.new(0.0, gap)) if gap > 0.0
      end
      # The gap went in as plain space — the prev channel is consumed
      # with it, or the wrapping row's own allocation would apply the
      # same trailing margin a second time (#flush_inline).
      @flow_prev_v = nil
      @flow_prev_h = nil
    end

    # The vertical offset of an out-of-flow box's CSS static position
    # (the auto `top`): where its flow slot WOULD be — the previous
    # sibling's trailing margin and the box's own leading margin
    # collapse in (the same max the flow gap applies; #apply_flow_gap
    # never runs for an out-of-flow box, so #placed_box reads this
    # instead). `own_top` is the box's resolved margin-top; 0 when no
    # pending gap and no own margin — the bare cursor, today's
    # behavior unchanged.
    private def static_position_dy(own_top : Float64) : Float64
      prev = @flow_prev_v
      return 0.0 if prev.nil? && own_top.zero?
      desired = margin_collapse_pair(prev || 0.0, own_top)
      base = @flow_started ? flow_spacing.y : 0.0
      desired - base
    end

    # One pairwise vertical margin collapse (CSS 8.3.1): two margins
    # of the same sign collapse to the max, opposite signs to the SUM
    # (the max positive + min negative rule, pairwise). The plain max
    # swallowed a negative margin against a positive neighbor (the
    # `margin-top: -10px` lift following a `p`'s trailing `1em`).
    private def margin_collapse_pair(a : Float64, b : Float64) : Float64
      if (a < 0.0) == (b < 0.0)
        {a, b}.max
      else
        a + b
      end
    end

    # Record the current item's trailing margins for the NEXT sibling's
    # gap (#apply_flow_gap consumes them). Runs after the item's cursor
    # advance — the trailing margin adds no space HERE (unlike the
    # historical box behavior): the next sibling's gap correction
    # carries it, so two adjacent margins collapse (max) instead of
    # stacking with the default item_spacing.
    private def record_flow_trailing : Nil
      if (pend = @flow_pending)
        # The full margin box rides along for the out-of-flow
        # shrink-wrap (#placed_box): CSS 10.3.7 preferred widths include
        # the contents' margin boxes, but the flow bookkeeping below
        # only carries the NEXT sibling's collapsed gap — the trailing
        # right margin is otherwise dropped in vertical flow.
        @flow_trailing = pend
        if @layout.horizontal?
          @flow_prev_h = pend.right
        else
          @flow_prev_v = pend.bottom
        end
      end
      @flow_pending = nil
      @flow_started = true
    end

    # Record a trailing flow margin for the NEXT sibling's gap without
    # an item of one's own — #record_flow_trailing for a synthetic
    # block (the document's `p` frame): the value lands in the prev
    # channel, which a following box's own #reserve_flow_margin cannot
    # overwrite (the pending channel it would clobber), so CSS margin
    # collapsing against the frame's `1em` still happens.
    def record_flow_trailing_margin(v : Float64) : Nil
      return if v.zero?
      if @layout.horizontal?
        @flow_prev_h = v
      else
        @flow_prev_v = v
      end
      @flow_started = true
    end

    # The trailing flow margin left in the prev channel when this
    # region's content ended (the last in-flow item's `margin.bottom`
    # — the box's parent merges it into its own trailing record, CSS
    # 8.3.1: a child's bottom margin collapses with the parent's
    # bottom margin across a padding-less border-less bottom edge).
    def flow_tail_margin : Float64?
      @layout.horizontal? ? nil : @flow_prev_v
    end

    # End the current horizontal row: the cursor breaks to a fresh
    # line below (above in an up-flowing row) — upstream
    # `Layout::end_line`, the layout primitive behind the HTML `<br>`
    # hard break. Unlike the wrap branch of #allocate_space this is a
    # REQUESTED break: it fires in no-wrap rows too (span, toolbars),
    # where nothing else can move the cursor off the line, and even at
    # a line's start (`<br>` on its own line yields an empty line). A
    # no-op in vertical flow, where every widget already starts its
    # own line.
    def end_line : Nil
      return unless @layout.horizontal?
      step = @row_h + flow_spacing.y
      @cursor = Pos2.new(@max_rect.min.x,
        @cursor.y + (@cross_up ? -step : step))
      @row_h = 0.0
      @flow_prev_h = nil # a fresh line resets the inline margin chain
    end

    # egui `Ui::interact` — delegates to Context/Memory.
    def interact(rect : Rect, id : Id, sense : Sense) : Response
      @ctx.interact(id, rect, sense, @layer, @clip)
    end

    # True inside a two-pass container's measure pass (see
    # `Context#measure`): paint is discarded and `#interact` returns
    # dead verdicts. App code with side effects NOT gated on a
    # Response guards them with this — a flex child block runs twice,
    # once to measure and once for real.
    def measuring? : Bool
      @ctx.measuring?
    end

    # egui `Ui::new_child`: a child region with its own cursor/layout.
    # Inherits the parent's layer, clip rect, vertical-overflow mode
    # (`v_overflow` — the CSS overflow-y semantics of a scroll
    # viewport must reach the whole subtree: without this, rows built
    # through `#horizontal`/`#scope` near the fold would clamp their
    # children to the viewport's bottom edge and overlap there), style
    # scope (a widget inside stays inside the scope) AND the vertical
    # rendering direction — a child of an up-flowing region flows up
    # too, unless the caller passes an explicit layout (the #horizontal
    # row is always left_to_right; panels are pinned top_down).
    def child_ui(max_rect : Rect, id : Id? = nil,
                 layout : Layout? = nil) : Ui
      child = Ui.new(@ctx, id || next_widget_id, max_rect,
        layout || (@layout.bottom_up? ? Layout.bottom_up : Layout.top_down))
      adopt_child(child)
    end

    # Конфигурация родителя на дочерний регион — общая часть #child_ui
    # (Ui.new) и пул-выдачи контейнеров (#pooled_child_ui, m2-gc):
    # наследование layer/clip/css-контекстов вниз по дереву регионов.
    def adopt_child(child : Ui) : Ui
      child.layer = @layer
      child.clip = @clip
      child.v_overflow = @v_overflow
      child.virtual_rows = @virtual_rows
      child.tight_flow = @tight_flow
      # Menu rows inside a child Ui (e.g. `Ui#enabled` blocks grouping
      # disabled items) must still close their popup on click.
      child.menu_popup_key = @menu_popup_key
      child.set_style_scope(@style_scope)
      child.scope_hover_ids = @scope_hover_ids
      child.pos_context = @pos_context
      child.rtl_static = @rtl_static
      child.unit_slot = @unit_slot
      child.unit_explicit = @unit_explicit
      child.scroll_port = @scroll_port
      child.flex_capture = @flex_capture
      child.pos_own_id = @pos_own_id
      child.pos_ancestor = @pos_ancestor
      child
    end

    # Is the positioned box `owner` (its id) on this region's
    # root → containing block path — this region's own box or one of
    # its positioned ancestors? The out-of-flow branch exempts an
    # absolute span from exactly the ancestor brackets that fail this
    # (Painter#abspos_exempt): a static container never clips an
    # absolute child, the containing block and the boxes above it do.
    def pos_chain_includes?(owner : UInt64) : Bool
      n = self
      while n
        return true if n.pos_own_id.try(&.value) == owner
        n = n.pos_ancestor
      end
      false
    end

    # Пул-выдача дочернего региона (m2-gc): #child_ui рождала новый Ui
    # на каждый вызов — в дефолтном ScrollArea панели это сотни байт
    # мусора на кадр. Тот же контракт, что у панельного пула: reset +
    # конфигурация родителя; ВЫЗЫВАЮЩИЙ возвращает объект release'ем
    # (@ctx.ui_pool) до конца рендера — min_rect читается ДО release
    # (clear! стирает пер-кадровое состояние).
    def pooled_child_ui(max_rect : Rect, id : Id,
                        layout : Layout? = nil) : Ui
      child = @ctx.ui_pool.get
      child.reset(@ctx, id, max_rect,
        layout || (@layout.bottom_up? ? Layout.bottom_up : Layout.top_down))
      adopt_child(child)
    end

    # The "fill editor" region as one call: a child Ui covering this
    # region's REMAINDER — everything from the cursor to the far edge
    # (a textarea/editor that stretches to the container's bottom
    # instead of sizing to its own rows, like a browser
    # `<textarea style="height:100%">`). Replaces the three-line manual
    # idiom (allocate_at_least + child_ui + clamp) copied around apps.
    #
    # v_overflow is switched OFF on the child on purpose: the panel
    # body is a ScrollArea whose overflow-y a plain #child_ui would
    # inherit, and inside an overflowing Ui the max-size rule is
    # disabled — a fill widget sized beyond the fold (textarea
    # `rows: 100`) would keep its natural height past the visible
    # edge, its viewport would tower over the content, and its own
    # scrolling (bar + wheel) would never engage while the tail is
    # clipped off-screen (the crash-report/notepad bug). With the
    # clamp on, the widget sizes to the visible remainder and scrolls
    # itself. Vertical flow only.
    def fill_child(id : Id? = nil) : Ui
      rect = allocate_at_least(
        Vec2.new(available_width, available_height))
      child = child_ui(rect, id)
      child.v_overflow = false
      child
    end

    # CSS-like scoping for complex components: while the block runs,
    # widgets added through this Ui carry an extra class path
    # `"{scope}.{own class}"` on top of their base `style_class` (see
    # `Widget#class_paths`) — a Button inside `with_style_scope("sidebar")`
    # styles under BOTH "button" and "sidebar.button" without any
    # per-widget wiring. Scopes nest by dots ("sidebar" → "sidebar.toolbar").
    # Returns the block's value. The current scope is also mirrored on
    # the Context (inspector meta and paint-in-place `StyledPart`s read
    # it without a Ui).
    def with_style_scope(name : String, &)
      prev = push_style_scope(name)
      begin
        yield self
      ensure
        pop_style_scope(prev)
      end
    end

    # m2-gc: push/pop без блока — блочная форма в горячих гигантах
    # (Ui#box, #placed_box) заставляла `{ |c| yield c }` захватывать
    # closure-env со ВСЕМИ живыми локалами метода (~584 Б на каждый
    # бокс со style_class каждый кадр; уловлено alloc-логом на
    # html_gallery). Возвращает прежнюю пару (scope, ctx scope) —
    # передать её в #pop_style_scope.
    def push_style_scope(name : String) : {String?, String?}
      old = @style_scope
      old_ctx = @ctx.current_style_scope
      # v2 class lists: a scope pushed from a multi-class box
      # (`class="a b"`) carries an HTML class list — canonicalize to
      # the sorted dotted combo ("a.b", the same spelling
      # `Widget#class_paths` and `CssSelector` compile) so the chain
      # stays one dotted path.
      tokens = name.split(' ').reject(&.empty?)
      canon = tokens.size > 1 ? tokens.sort.join('.') : name
      @style_scope = old ? "#{old}.#{canon}" : canon
      @ctx.current_style_scope = @style_scope
      {old, old_ctx}
    end

    def pop_style_scope(prev : {String?, String?}) : Nil
      @style_scope = prev[0]
      @ctx.current_style_scope = prev[1]
    end

    # Internal: seed a child Ui's inherited scope (#child_ui).
    def set_style_scope(scope : String?) : Nil
      @style_scope = scope
    end

    # egui `Ui::add(widget)` — the generic Widget entry point. While
    # the widget runs, it is the Context's `current_widget` — the
    # inspector records kind/class/properties per id from it (nil for
    # interact calls not coming from an `Ui#add`).
    # Спан-имя реплея (m2-gc): "#{class.name} (cached)" интерполировалось
    # на каждый хит paint-кэша (~48 Б/виджет/кадр). Имя класса стабильно —
    # кэш по строке, lookup без аллокаций.
    private REPLAY_SPANS = {} of String => String

    def self.replay_span_name(widget : Widget) : String
      name = widget.class.name
      REPLAY_SPANS[name]? || (REPLAY_SPANS[name] = "#{name} (cached)")
    end

    def add(widget : Widget) : Response
      # Flex interception (see #flex_capture): the widget becomes a
      # flex item, laid out in its own cell by the Flex algorithm.
      # The item is stored directly (Flex#add) — a block capturing the
      # placeholder Response made EVERY add pay an unconditional
      # ~192 B closure-env malloc, flex or not (m2-gc: the env is
      # allocated at method entry, before the flex branch). Each pass
      # runs the widget through the full Ui#add on its cell (see
      # Flex#run_child). The returned Response stays the declaration-
      # time placeholder (dead verdicts, Rect.zero), like before: a
      # returned struct is a copy, so pass-time verdicts never reached
      # the caller anyway (the old Response#absorb wrote an
      # unreachable env copy).
      if (f = @flex_capture)
        id = next_widget_id
        f.add(widget)
        return Response.container(@ctx, id, Rect.zero)
      end
      parent = @ctx.current_widget
      @ctx.current_widget = widget
      begin
        # Retained paint (FPS_OPTIMIZATION.md §1, stage 2): when the
        # widget offers a cache key and nothing volatile is in play,
        # a hit replays the recorded paint instead of running the
        # widget; a miss runs it and captures the emitted span. Inside
        # a two-pass MEASURE bracket (Flex) a hit IS the natural size:
        # allocate it and skip the run — the paint would be truncated
        # and the interaction is dead anyway, so the measure pass
        # becomes a cache lookup (this is the cross-frame measure memo
        # the per-frame Flex memo can't be).
        resp = if PaintCache.disabled?
                 # EGUI_NOCACHE: run for real, no key/lookup/store.
                 Egui::Bench.span(widget.class.name) { widget.ui(self) }
               elsif @ctx.measuring? &&
                  (mkey = widget.paint_cache_key(self)) &&
                  (mentry = paint_cache_hit(widget, mkey))
                reserve_flow_margin(widget.flow_margin(self))
                rect = allocate_at_least(mentry.size)
                interact(rect, mentry.id, mentry.sense)
              elsif (key = widget.paint_cache_key(self)) &&
                    paint_cache_usable?(widget, key)
                paint_cache_add(widget, key, exact: false)
              else
                Egui::Bench.span(widget.class.name) { widget.ui(self) }
              end
        record_input(widget, resp) if resp.clicked?
        # The widget's `inspecting` flag (Widget#inspecting?): collect
        # the id — the overlay itself paints at end_frame, ABOVE all
        # app content, from the rect Memory#widget_rects holds by then.
        @ctx.mark_frame_inspecting(resp.id) if widget.inspecting?
        resp
      ensure
        @ctx.current_widget = parent
      end
    end

    # The global input history hook (see egui/input_log.cr): every
    # widget reporting a click this frame lands in the 50-entry
    # InputLog — kind + label + the routed page — so every crash
    # report says what the user last pressed. Runs HERE, not inside
    # the widgets: #add is the funnel both the live and the
    # paint-cache replay paths return through (a cached click never
    # re-enters Widget#ui).
    private def record_input(widget : Widget, resp : Response) : Nil
      what = String.build do |io|
        io << widget.inspector_kind.downcase
        if (label = widget.inspector_label) && !label.empty?
          io << " " << label.inspect
        end
      end
      page = @ctx.router?.try(&.current.to_s)
      Egui::InputLog.record(what, page)
    end

    # --- retained paint (see paint_cache.cr) --------------------------------
    #
    # Gates that make caching opt-out safe: no Flex measure pass (its
    # paint is provisional), no live transition/appear animation for
    # the widget's id (time-dependent output would freeze mid-flight),
    # no transform bracket churn during the span (recorded commands
    # must be in the painter's base space to replay correctly). The
    # key itself carries the volatile parts the widget can't see
    # (focus flag, ppp, font scale) — Ui#add folds them in below.

    # (No `private`: #add_sized calls these on its exact-size cell —
    # another Ui instance.)

    # The full cache key (widget key + Ui-level extensions) and a
    # lookup — shared by the replay path and the measure-only path.
    def paint_cache_hit(widget : Widget, key)
      id = widget.cache_id(self)
      # The ambient clip rides the key: a container whose clip ANIMATES
      # (RoundedWindow growing its card, a panel resize transition)
      # would otherwise let a mid-animation capture — commands baked
      # hard-cut to the smaller clip on the contained path — replay
      # that truncated paint forever (replay can only INTERSECT clips,
      # never widen them back).
      full = {key, id, @ctx.memory.focus.id == id, @ctx.font_scale,
              @ctx.pixels_per_point, painter.clip}.hash
      @ctx.paint_cache.lookup(full, @ctx.measuring?)
    end

    def paint_cache_usable?(widget : Widget, key) : Bool
      return false if @ctx.measuring?
      id = widget.cache_id(self)
      # Per-widget animation gate: cells owned by THIS widget (its
      # salted transition cells included — see
      # StyleAnimations#owner_running?) block only its own caching; a
      # perpetual animation elsewhere no longer pauses the cache
      # globally. Appear runs are keyed by the widget id directly.
      return false if @ctx.memory.style_animations
                        .owner_running?(id, @ctx.input.time)
      return false if @ctx.memory.appear_anims.run?(id)
      true
    end

    def paint_cache_add(widget : Widget, key, exact : Bool) : Response
      cache = @ctx.paint_cache
      id = Egui::Bench.span("paintcache.key") { widget.cache_id(self) }
      # Ui-level key extensions: the widget's id (two identical
      # widgets at different sites are different cache entries), the
      # focus flag (the focus ring is painted inside the widget) and
      # the ctx scalars its output depends on (font_scale scales
      # sizes, ppp scales baked rasters).
      full = Egui::Bench.span("paintcache.key") do
        # Same ambient-clip term as #paint_cache_hit (the capture is
        # only valid for the clip it was taken under).
        {key, id, @ctx.memory.focus.id == id, @ctx.font_scale,
         @ctx.pixels_per_point, painter.clip}.hash
      end
      if (entry = Egui::Bench.span("paintcache.key") { cache.lookup(full) })
        # Re-mint the widget's id span so siblings keep their ids,
        # then replay layout + interaction + paint from the entry.
        # The "(cached)" suffix keeps replay cost visible as its own
        # PerfOverlay row (a hit runs no Widget#ui, so the plain
        # class-name span would show nothing for cached widgets).
        resp = Egui::Bench.span(Ui.replay_span_name(widget)) do
          Egui::Bench.span("paintcache.mint") do
            entry.ids_consumed.times { next_widget_id }
          end
          r = nil
          Egui::Bench.span("paintcache.replay") do
            Egui::Phase.set "replay.alloc"
            # CSS `margin` (Widget#flow_margin): Widget#ui never runs on
            # a hit, so the replay reserves the widget's flow margins
            # itself — without it a cached frame loses the gaps (a
            # margined label replays with the plain default spacing).
            reserve_flow_margin(widget.flow_margin(self))
            rect = exact ? allocate_space(entry.size)
                         : allocate_at_least(entry.size)
            # Sub-rect interact (Response#paint_rect widgets): the hit
            # test lands where the widget really put it, so the replayed
            # Response#rect matches a real run's.
            if sr = entry.sense_rect
              hit = Rect.new(
                Pos2.new(rect.min.x + sr.min.x, rect.min.y + sr.min.y),
                Pos2.new(rect.min.x + sr.max.x, rect.min.y + sr.max.y))
              Egui::Phase.set "replay.interact"
              r = interact(hit, entry.id, entry.sense)
            else
              Egui::Phase.set "replay.interact"
              r = interact(rect, entry.id, entry.sense)
            end
            # Fully outside the ambient clip → emit nothing, matching
            # the galley culling of the uncached path (replayed
            # commands with degenerate clips would still show up in
            # the command list).
            clip = painter.clip
            outside = rect.max.x <= clip.min.x || rect.min.x >= clip.max.x ||
                      rect.max.y <= clip.min.y || rect.min.y >= clip.max.y
            Egui::Phase.set "replay.emit"
            PaintCache.replay(entry, rect, painter) unless outside
            Egui::Phase.set "replay.cache_replay"
            r = widget.cache_replay(self, r.not_nil!)
          end
          r.not_nil!
        end
        return resp
      end
      # Miss: run the widget under capture — with the painter's clip
      # OPENED to infinite. Galley paint culls rows against the
      # ambient clip (Painter#paint_galley), so a capture taken at the
      # real clip is position-dependent — a widget below the viewport
      # captures an EMPTY bucket. That is why off-screen captures were
      # never storable (see the old gate below) and off-screen widgets
      # missed the cache EVERY frame: a 1000-row page rebuilt ~960 of
      # its widgets per scroll tick (the browser oracle pays ~0 for
      # the same scroll). With the clip open the bucket is always
      # complete; the frame's own copy is fitted back afterwards —
      # re-clipped to the ambient clip, or truncated away for a fully
      # off-screen widget that painted nothing visible anyway.
      if (dbg = ENV["PC_DEBUG"]?)
        # Диагностика промахов при скролле (m2-gc): какой компонент
        # ключа плывёт от кадра к кадру. Формат «skip:count» —
        # пропустить первые skip промахов (прогрев/холодный кэш),
        # напечатать следующие count (по умолчанию 0:12).
        skip, count = dbg.split(':', 2)
        seen = (@@pc_dbg_seen ||= 0)
        seen += 1
        @@pc_dbg_seen = seen
        if seen > (skip.to_i? || 0) &&
           seen <= (skip.to_i? || 0) + (count.to_i? || 12)
          STDERR.printf("[pc-miss %d] %s key=%s id=%s fs=%s ppp=%s clip=%s\n",
            seen, widget.class.name, key.to_s[0, 48],
            id.to_s[0, 24], @ctx.font_scale, @ctx.pixels_per_point,
            painter.clip.to_s[0, 72])
        end
      end
      counter0 = @child_counter
      cmd0 = painter.snapshot
      epoch0 = painter.xform_epoch
      clip0 = painter.clip
      shadow0 = painter.shadow_clip
      painter.clip = Rect.infinite
      painter.shadow_clip = Rect.infinite
      resp = Egui::Bench.span(widget.class.name) { widget.ui(self) }
      painter.clip = clip0
      painter.shadow_clip = shadow0
      # The widget's full outer extent — Response#paint_rect when the
      # interact rect is a sub-rect of it (Slider's rail). Everything
      # below (damage region, containment, entry size/origin) tracks
      # what the widget PAINTED, not just what it hit-tests as.
      pr = resp.paint_rect
      # The interact rect relative to the outer one (nil when they
      # coincide — the store then takes the classic path).
      srel = pr == resp.rect ? nil : Rect.new(
        Pos2.new(resp.rect.min.x - pr.min.x, resp.rect.min.y - pr.min.y),
        Pos2.new(resp.rect.max.x - pr.min.x, resp.rect.max.y - pr.min.y))
      # The key changed — the output changed: fold into the frame's
      # damage region (Painter#mark_dirty).
      painter.mark_dirty(pr)
      contained = clip0.min.x <= pr.min.x && clip0.max.x >= pr.max.x &&
                  clip0.min.y <= pr.min.y && clip0.max.y >= pr.max.y
      # Degenerate rects (a size-0 label — font_size floored to 0)
      # never count as outside: they sit ON an edge (`max == min ==
      # clip.min`), and the old path shipped their commands (clipped
      # to nothing) — the command-list contract tests rely on it.
      degenerate = pr.min.x == pr.max.x ||
                   pr.min.y == pr.max.y
      outside = !degenerate &&
                (pr.max.x <= clip0.min.x || pr.min.x >= clip0.max.x ||
                 pr.max.y <= clip0.min.y || pr.min.y >= clip0.max.y)
      # Storeability gates, unchanged in spirit: an appear-animation
      # run for this id makes the output time-dependent (skip); a
      # transform bracket churned during the span (skip); Mesh3D is
      # not replayable (skip); a ShaderCmd carries per-frame uniforms
      # (skip — a replay would freeze its animation).
      #
      # A transition RETARGET during the run also skips the store: the
      # animation gate (#paint_cache_usable?) ran BEFORE the widget —
      # the cells were settled then — but a state flip inside #ui
      # retargets them, and the retarget frame paints the OLD value
      # (the easing starts from it). Recording that transient as the
      # NEW key's entry would replay it after the animation settles —
      # the "hover glow snaps back" look. Real runs continue while the
      # easing runs; the first SETTLED frame records the settled look.
      retargeted = @ctx.memory.style_animations.owner_running?(
        id, @ctx.input.time)
      bucket = nil
      if !retargeted &&
         !@ctx.memory.appear_anims.run?(id) &&
         painter.xform_epoch == epoch0 &&
         (b = painter.take_bucket(cmd0)) &&
         !b[0].any? { |c| c.is_a?(Mesh3DCmd) || c.is_a?(ShaderCmd) }
        bucket = b
      elsif (dbg2 = ENV["PC_DEBUG"]?) && !ENV["PC_QUIET"]?
        # Диагностика (m2-gc): почему запись не сохранилась в кэш.
        # take_bucket повторно НЕ зовём — он изымает команды из кадра.
        seen = (@@pc_dbg_seen || 0)
        skip, count = dbg2.split(':', 2)
        if seen > (skip.to_i? || 0) &&
           seen <= (skip.to_i? || 0) + (count.to_i? || 12)
          reason = retargeted ? "retargeted" :
                   @ctx.memory.appear_anims.run?(id) ? "appear" :
                   painter.xform_epoch != epoch0 ? "xform_epoch" :
                   "bucket/mesh-shader"
          STDERR.printf("[pc-skip %d] %s reason=%s key=%s\n",
            seen, widget.class.name, reason, key.to_s[0, 32])
        end
      end
      if outside
        # Fully off-screen: the same pixels as the old culled run
        # (nothing) — drop the clip-open commands from the frame and
        # keep the complete bucket. ambient_clip = the infinite
        # sentinel: replays always re-clip into the frame's real clip
        # (the wholesale `outside` replay skip keeps them unpainted
        # while they stay off-screen).
        painter.truncate_to(cmd0)
        if (b = bucket)
          cmds, layers = b
          cache.store(full, PaintCache::Entry.new(
            resp.id, (@child_counter - counter0).to_i32, pr.size,
            resp.sense, pr.min, Rect.infinite, cmds, layers, 0,
            sense_rect: srel))
        end
      else
        # Contained, or straddling the clip edge: bound the frame copy
        # by the ambient clip (the capture ran with it open).
        painter.reclip_range(cmd0, clip0)
        if (b = bucket)
          cmds, layers = b
          if contained
            # Contained: store with the ambient clip, like the classic
            # path — an unmoved replay in the same clip skips the
            # per-command re-clip (the static-frame fast path).
            cmds = painter.reclip_commands(cmds, clip0, layers)
            cache.store(full, PaintCache::Entry.new(
              resp.id, (@child_counter - counter0).to_i32, pr.size,
              resp.sense, pr.min, clip0, cmds, layers, 0,
              sense_rect: srel))
          else
            # Straddling the edge: store the complete (clip-open)
            # bucket with the sentinel — when it scrolls fully into
            # view the replay has every row, re-clipped correctly.
            cache.store(full, PaintCache::Entry.new(
              resp.id, (@child_counter - counter0).to_i32, pr.size,
              resp.sense, pr.min, Rect.infinite, cmds, layers, 0,
              sense_rect: srel))
          end
        end
      end
      resp
    end

    # --- retained subtree (FPS_OPTIMIZATION.md §2: containers) ----------
    #
    # The container-level generalization of the per-widget paint cache:
    # run the block once, capture its WHOLE effect — paint commands,
    # interaction registrations, cursor/min_rect movement — and on
    # later frames with the same `key` replay all of it without
    # running the block. A hit skips the block's closures, layout and
    # paint entirely (one translate + re-clip of the recorded span);
    # hit-testing keeps working through the recorded interactions.
    #
    # `key` must fold EVERYTHING the block's output depends on besides
    # what this method adds (the Ui's id, its region size, font scale,
    # ppp): content, resolved style identities, hover/active inputs of
    # the widgets inside. A nil key — or any gate below — just runs
    # the block:
    #
    #   * the block must be a pure declaration (the Flex measure-pass
    #     contract: side effects not gated on a Response must not
    #     happen, or must guard with `ui.measuring?`);
    #   * frames with pointer presses/drags/releases/wheel inside the
    #     subtree, or keyboard focus held inside it, run for real —
    #     gestures and app response callbacks must fire;
    #   * while ANY animation runs anywhere (style transitions, appear,
    #     keyframes, value animations) nothing replays — a subtree
    #     spans ids it cannot enumerate, so this gate is global and
    #     coarse (the leaf cache gates per widget id instead); the block
    #     still runs under capture on those frames, so the entry it
    #     leaves behind is the animation's settled frame, never a
    #     mid-flight one;
    #   * captures must be fully inside the ambient clip (row culling
    #     makes partially visible spans position-dependent) and free of
    #     transform brackets and Mesh3D commands;
    #   * a stored entry replays only while its VOLATILE ENGINE STATE
    #     holds (m2-gc): the fold of the recorded widgets' interaction
    #     states, the recorded boxes' hover verdicts and the Memory
    #     data cells the block read (scroll offsets and other
    #     widget-local state no app key can see). A flip — hover
    #     arriving, a code panel scrolled — treats the hit as a miss:
    #     one live re-render under capture, then replay again. The
    #     `key` still owns the CONTENT (the caller folds everything the
    #     block's output depends on); this fold owns the engine side.
    def cached_subtree(key : UInt64?, & : Ui ->)
      return yield self unless key
      return yield self if @ctx.measuring?
      return yield self if PaintCache.disabled?
      # An active text selection: the selectable cells inside must
      # re-register and re-paint their highlight strips every frame —
      # a replay does neither (the leaf cache has the same escape
      # hatch, Label#paint_cache_key's any_selection? nil). Run live,
      # no store.
      return yield self if @ctx.text_selection.any_selection?
      # While ANY animation runs anywhere, a stored entry may not REPLAY
      # (its content can be mid-flight) — but the block still runs UNDER
      # CAPTURE below, refreshing the entry: without that, a transition's
      # first frame (e.g. a hover fade barely started) would be the last
      # thing stored under the new key, and every replay after the
      # transition settles would serve that near-invisible paint forever.
      anims = @ctx.subtree_animations_running?
      cache = @ctx.paint_cache
      # The ambient clip rides the key, like the leaf cache's
      # (#paint_cache_hit): a capture taken under a mid-animation
      # container clip must not replay after the clip has grown —
      # the recorded commands are baked to the clip they were taken
      # under, and replay can only intersect.
      full = {key, @id, @max_rect.width, @max_rect.height,
              @ctx.font_scale, @ctx.pixels_per_point, painter.clip}.hash
      if ENV["SUBDEBUG"]? && key != 0u64
        STDERR.puts "SUB full=#{full.to_s(16)[0,12]} key=#{key.to_s(16)[0,10]} id=#{@id.to_s[0,20]} mr=#{@max_rect.width.round.to_i}x#{@max_rect.height.round.to_i} fs=#{@ctx.font_scale} ppp=#{@ctx.pixels_per_point} clip=#{painter.clip.min.x.round.to_i},#{painter.clip.min.y.round.to_i},#{painter.clip.max.x.round.to_i},#{painter.clip.max.y.round.to_i}"
      end
      if !anims && (entry = cache.lookup(full))
        # Self-animating subtree: the block's own request_repaint keeps
        # its frames coming; while live_until holds, run live so it can
        # keep requesting (a settled one-shot re-stores clean, a looping
        # animation keeps extending the stamp).
        volatile = cache.gen <= entry.live_until_gen
        state_ok = subtree_state_fold(entry) == entry.state_fold
        if !volatile && state_ok && subtree_hit_ok?(entry)
          Egui::Bench.count("paintcache.subtree.replay")
          Egui::Bench.span("paintcache.subtree.replay") do
            Egui::Bench.span("paintcache.mint") do
              entry.ids_consumed.times { next_widget_id }
            end
            dx = @max_rect.min.x - entry.origin.x
            dy = @max_rect.min.y - entry.origin.y
            if (mr = entry.min_rect)
              @min_rect = @min_rect.union(Rect.new(
                Pos2.new(mr.min.x + dx, mr.min.y + dy),
                Pos2.new(mr.max.x + dx, mr.max.y + dy)))
            end
            if (cur = entry.cursor)
              @cursor = Pos2.new(cur.x + dx, cur.y + dy)
            end
            # Box-hover sensing (see #note_box_sense): the box's own
            # tail never runs on a replay — re-run the recorded
            # verdicts against the translated rects, so a `:hover`-ruled
            # box inside a retained subtree keeps sensing (the state
            # fold turns the flip into a re-render next frame).
            entry.box_senses.each do |bs|
              pos = @ctx.input.pointer_pos
              r = bs.rect
              c = bs.clip
              tr = Rect.new(Pos2.new(r.min.x + dx, r.min.y + dy),
                Pos2.new(r.max.x + dx, r.max.y + dy))
              tc = Rect.new(Pos2.new(c.min.x + dx, c.min.y + dy),
                Pos2.new(c.max.x + dx, c.max.y + dy))
              hovered = !pos.nil? && tr.contains?(pos) && tc.contains?(pos)
              @ctx.memory.set_box_hover(bs.id, hovered)
            end
            # Dependency keep-alive: the read cells are the entry's
            # inputs — they must survive the end-frame prune while the
            # entry is servable, or the fold flips present↔absent every
            # frame and the row never settles into replay (a bare
            # get_* read does not mark a slot used; #use_id does).
            entry.read_ids.each { |rid| @ctx.memory.use_id(rid) }
            entry.interacts.each do |ia|
              r = ia.rect
              c = ia.clip
              irect = Rect.new(Pos2.new(r.min.x + dx, r.min.y + dy),
                Pos2.new(r.max.x + dx, r.max.y + dy))
              resp = @ctx.interact(ia.id, irect, ia.sense, ia.layer,
                Rect.new(Pos2.new(c.min.x + dx, c.min.y + dy),
                  Pos2.new(c.max.x + dx, c.max.y + dy)))
              # The recorded hover cursor (see Interact#cursor_icon):
              # replays don't run the widget, so re-set the imperative
              # icon here — a label's Text, a slider's Grab, a button's
              # custom cursor — instead of degrading to the generic
              # click/Default one (#interact already set the click
              # cursor; this overwrites it with the recorded one).
              if (icon = ia.cursor_icon) && resp.hovered?
                @ctx.set_cursor_icon(icon)
              end
              # Selectable-text keep-alive (the leaf twin is
              # Label#cache_replay's reregister): a cell that ran live
              # at least once stays registered across replay frames, so
              # the global selection gesture can still hit-test it —
              # without this, a press over a replayed row finds no cell
              # under the pointer and the selection never starts.
              # No-op for ids with no cell (buttons etc.).
              @ctx.text_selection.reregister(ia.id, irect)
            end
            PaintCache.replay_subtree(entry, dx, dy, painter)
          end
          return
        end
        if state_ok && !volatile
          # An interaction frame inside the subtree: the hit's replay
          # would swallow gestures and response callbacks — run the block
          # for real, without storing (pointer-dependent output). The
          # entry stays as it was; once the gesture ends, the state fold
          # (or the app key) decides whether it is still servable.
          painter.mark_dirty(@min_rect) if min_rect = @min_rect
          yield self
          return
        end
        # Volatile state drifted (hover flip, an internal scroll
        # offset, a signal) or the subtree is self-animating: fall
        # through to the capture path — one live re-render, the entry
        # refreshes, replay resumes next frame.
        Egui::Bench.count("paintcache.subtree.stale")
      end
      # Miss: run the block under capture.
      # HOVERFLICKER-BISECT: захват с открытым до infinite клипом
      # ВЫКЛЮЧЕН (было: полный bucket для поддеревьев на краю вьюпорта
      # + reclip на реплее) — блок работает под ambient-клипом, как
      # до этого. Вернуть: раскомментировать строки с shadow0/clip.
      cmd0 = painter.snapshot
      counter0 = @child_counter
      epoch0 = painter.xform_epoch
      origin0 = @max_rect.min
      clip0 = painter.clip
      # shadow0 = painter.shadow_clip
      # painter.clip = Rect.infinite
      # painter.shadow_clip = Rect.infinite
      # m2-gc: логи захвата — скретч из пула (свежие Array росли
      # push'ами на каждый захват, ~2.5 КБ на захват каждый кадр —
      # straddle-отказы платили это вечно). Стор копирует содержимое
      # себе (см. store_subtree_entry), скретч — одноразовый.
      log = borrow_capture_scratch(@@interact_scratch)
      sense_log = borrow_capture_scratch(@@sense_scratch)
      read_log = borrow_capture_scratch(@@read_scratch)
      reactive_log = borrow_capture_scratch(@@reactive_scratch)
      repaint0 = @ctx.repaint_epoch
      outer_log = @ctx.swap_interact_log(log)
      outer_sense_log = @ctx.swap_box_sense_log(sense_log)
      outer_read_log = @ctx.memory.data.swap_read_log(read_log)
      outer_reactive_log = ReactiveTracking.swap_subtree_reads(reactive_log)
      begin
        begin
          yield self
        ensure
          @ctx.swap_interact_log(outer_log)
          @ctx.swap_box_sense_log(outer_sense_log)
          @ctx.memory.data.swap_read_log(outer_read_log)
          ReactiveTracking.swap_subtree_reads(outer_reactive_log)
          # painter.clip = clip0
          # painter.shadow_clip = shadow0
        end
        # Dependency keep-alive (see the replay branch's twin): the cells
        # the block read are the entry's inputs — mark them used so the
        # end-frame prune keeps them, or the fold flips present↔absent
        # and the row never settles into replay.
        read_log.each { |rid| @ctx.memory.use_id(rid) }
        # The subtree's key changed — its output changed.
        painter.mark_dirty(@min_rect) if min_rect = @min_rect
      # Store only fully clip-contained, transform-stable, mesh-free
      # captures — the leaf-capture rules (see #paint_cache_add).
      # ShaderCmd is excluded too (per-frame uniforms — same reason).
      # m2-gc: straddle/xfm гейты — ДО #take_bucket: bucket строится
      # свежими массивами на ~каждую команду (килобайты), а
      # straddle-захваты (крайние/запасные строки virtual-скролла)
      # отказывают КАЖДЫЙ кадр — строить и выбрасывать bucket ради
      # отказа дороже самого отказа.
      mr = @min_rect
      storable = mr && painter.xform_epoch == epoch0 &&
                 clip0.min.x <= mr.min.x && clip0.max.x >= mr.max.x &&
                 clip0.min.y <= mr.min.y && clip0.max.y >= mr.max.y
      bucket = storable ? painter.take_bucket(cmd0) : nil
      if bucket
        storable = !bucket[0].any? { |c|
          c.is_a?(Mesh3DCmd) || c.is_a?(ShaderCmd) }
      end
      if ENV["SUBDEBUG"]? && key != 0u64
        reason = if painter.xform_epoch != epoch0
          "xfm"
        elsif !mr
          "nominrect"
        elsif !storable && !bucket
          "straddle"
        elsif !bucket
          "nobucket"
        elsif !storable
          "mesh"
        else
          "STORED"
        end
        STDERR.puts "REFUSAL #{reason} key=#{key.to_s(16)[0,10]}"
      end
      # HOVERFLICKER-BISECT: хранятся только полностью clip-contained
      # захваты — straddle/off-screen ветки (открытый bucket с
      # sentinel, reclip_commands, truncate_to) отключены, старый
      # гейт. Вернуть: развернуть ветки contained/degenerate/outside.
      if storable && bucket
        store_subtree_entry(cache, full, counter0, mr.not_nil!, origin0,
          clip0, bucket, log, sense_log, read_log, reactive_log,
          self_animating: @ctx.repaint_epoch != repaint0)
      end
      ensure
        # Скретч-логи — назад в пул (после стора: entry копирует
        # содержимое, ссылки не остаются).
        return_capture_scratch(@@interact_scratch, log)
        return_capture_scratch(@@sense_scratch, sense_log)
        return_capture_scratch(@@read_scratch, read_log)
        return_capture_scratch(@@reactive_scratch, reactive_log)
      end
    end

    # m2-gc (retained subtrees): скретч-буферы логов захвата. Захват
    # бывает вложенным (подстрока внутри строки) и частым (straddle
    # отказ каждый кадр), поэтому пул, а не один буфер; глубина 8
    # покрывает вложенность с запасом, лишние выбрасываются GC.
    private CAPTURE_SCRATCH_DEPTH = 8
    @@interact_scratch = [] of Array(PaintCache::Interact)
    @@sense_scratch = [] of Array(PaintCache::BoxSense)
    @@read_scratch = [] of Array(Id)
    @@reactive_scratch = [] of Array(ReactiveNode)

    private def borrow_capture_scratch(pool : Array(T)) : T forall T
      pool.pop? || T.new
    end

    private def return_capture_scratch(pool : Array(T), buf : T) : Nil forall T
      buf.clear # refs не пиннятся GC между захватами
      pool.push(buf) if pool.size < CAPTURE_SCRATCH_DEPTH
      nil
    end

    # The shared tail of #cached_subtree's store paths: dedupes the
    # recorded interactions (last registration wins — the later one
    # carries the z-meaningful geometry), folds the volatile state
    # (interaction states + box hovers + read cells + read signals —
    # the lookup-time twin is #subtree_state_fold) and files the entry.
    # `self_animating`: the block requested a repaint during the
    # capture — the entry gets a one-frame live stamp (see
    # Entry#live_until_gen).
    # Логи приходят из скретч-пула (m2-gc) — вход КОПИРУЕТ содержимое
    # себе (dup), скретч возвращается пулу и переиспользуется.
    private def store_subtree_entry(cache : PaintCache, full : UInt64,
                                    counter0 : UInt64, mr : Rect,
                                    origin : Pos2, ambient : Rect,
                                    bucket : Tuple(Array(PaintCmd), Array(Int32)),
                                    log : Array(PaintCache::Interact),
                                    sense_log : Array(PaintCache::BoxSense),
                                    read_log : Array(Id),
                                    reactive_log : Array(ReactiveNode),
                                    self_animating : Bool) : Nil
      dedup = {} of UInt64 => PaintCache::Interact
      log.each { |ia| dedup[ia.id.value] = ia }
      interacts = dedup.values
      read_log.uniq!
      reactive_log.uniq!(&.object_id)
      fold = subtree_state_fold_of(interacts, sense_log,
        read_log, reactive_log)
      STDERR.printf("[folddbg] STORE key=%s fold=%x (ia=%x rd=%x) anim=%d\n",
        full.to_s(16)[0,10], fold, interact_fold(interacts),
        cell_fold(read_log), self_animating ? 1 : 0) if ENV["FOLDDBG"]? == "3"
      cache.store(full, PaintCache::Entry.new(
        @id, (@child_counter - counter0).to_i32, mr.size, Sense.none,
        origin, ambient, bucket[0], bucket[1], 0,
        interacts: interacts, cursor: @cursor, min_rect: mr,
        read_ids: read_log.dup, box_senses: sense_log.dup,
        reactive_reads: reactive_log.dup,
        state_fold: fold,
        live_until_gen: self_animating ? cache.gen + 1 : 0))
    end

    # The lookup-time fold (see #store_subtree_entry): recomputed on
    # every subtree hit — a mismatch with the stored fold means the
    # engine-side or app-signal state the capture painted against has
    # drifted, the entry is stale (see #cached_subtree's contract
    # bullet). FOLDDBG=1 prints the per-component sub-folds on a drift.
    private def subtree_state_fold(entry : PaintCache::Entry) : UInt64
      h = subtree_state_fold_of(entry.interacts, entry.box_senses,
        entry.read_ids, entry.reactive_reads)
      if h != entry.state_fold && ENV["FOLDDBG"]?
        STDERR.printf("[folddbg] LOOK key=%s cur=%x stored=%x ia=%x rd=%x\n",
          "n/a", h, entry.state_fold,
          interact_fold(entry.interacts), cell_fold(entry.read_ids))
        if ENV["FOLDDBG"]? == "2"
          m = @ctx.memory
          entry.interacts.first?.try do |ia0|
            entry.interacts.each_with_index do |ia, k|
              break if k > 3
              STDERR.printf("[folddbg]   ia[%d] id=%s state=%s\n", k,
                ia.id.to_s[0,24], m.interaction_state(ia.id).inspect)
            end
          end
          entry.read_ids.each_with_index do |rid, k|
            break if k > 6
            STDERR.printf("[folddbg]   rd[%d] id=%s hash=%x\n", k,
              rid.to_s[0,24], m.data.cell_hash(rid))
          end
        end
      end
      h
    end

    private def interact_fold(interacts : Array(PaintCache::Interact)) : UInt64
      m = @ctx.memory
      h = 0xcbf29ce484222325_u64
      interacts.each { |ia| h = (h ^ m.interaction_state(ia.id).hash) &* 0x100000001b3 }
      h
    end

    private def sense_fold(senses : Array(PaintCache::BoxSense)) : UInt64
      m = @ctx.memory
      h = 0xcbf29ce484222325_u64
      senses.each { |bs| h = (h ^ m.box_hover?(bs.id).hash) &* 0x100000001b3 }
      h
    end

    private def cell_fold(read_ids : Array(Id)) : UInt64
      h = 0xcbf29ce484222325_u64
      read_ids.each { |rid| h = (h ^ @ctx.memory.data.cell_hash(rid)) &* 0x100000001b3 }
      h
    end

    private def reactive_fold(nodes : Array(ReactiveNode)) : UInt64
      h = 0xcbf29ce484222325_u64
      nodes.each { |n| h = (h ^ n.version) &* 0x100000001b3 }
      h
    end

    private def subtree_state_fold_of(interacts : Array(PaintCache::Interact),
                                      senses : Array(PaintCache::BoxSense),
                                      read_ids : Array(Id),
                                      reactive_reads : Array(ReactiveNode)) : UInt64
      m = @ctx.memory
      h = 0xcbf29ce484222325_u64
      interacts.each do |ia|
        h = (h ^ m.interaction_state(ia.id).hash) &* 0x100000001b3
      end
      senses.each do |bs|
        h = (h ^ m.box_hover?(bs.id).hash) &* 0x100000001b3
      end
      read_ids.each do |rid|
        h = (h ^ m.data.cell_hash(rid)) &* 0x100000001b3
      end
      # App state: the signals/computeds the block read (versions).
      reactive_reads.each do |node|
        h = (h ^ node.version) &* 0x100000001b3
      end
      h
    end

    # A subtree hit may replay only on a frame with no live gesture
    # inside it: presses/drags/releases/wheel with the pointer over the
    # subtree, or keyboard focus on one of its registered widgets, need
    # the block to run (responses and app callbacks must fire).
    private def subtree_hit_ok?(entry : PaintCache::Entry) : Bool
      return false unless (mr = entry.min_rect)
      ctx = @ctx
      input = ctx.input
      if (pos = input.pointer_pos) &&
         (input.pointer_pressed? || input.pointer_down? ||
          input.pointer_released? ||
          input.scroll.x != 0.0 || input.scroll.y != 0.0)
        dx = @max_rect.min.x - entry.origin.x
        dy = @max_rect.min.y - entry.origin.y
        zone = Rect.new(Pos2.new(mr.min.x + dx, mr.min.y + dy),
          Pos2.new(mr.max.x + dx, mr.max.y + dy))
        return false if zone.contains?(pos)
      end
      if (fid = ctx.memory.focus.id)
        return false if entry.interacts.any? { |ia| ia.id == fid }
      end
      true
    end

    # egui `ui.label` — selectable text by default, the `userselect`
    # tri-state (nil = auto: selectable with a mouse, inert under a
    # touch finger so the swipe scrolls — see Label; `false` = inert
    # everywhere; `true` = forced selectable). `wrap` nil (default)
    # wraps the label against the available width in a vertical
    # layout; `true` wraps always, `false` never. `align:`
    # (:left/:center/:right) places the text inside the rect (nil =
    # left).
    def label(text : String, wrap : Bool? = nil,
              userselect : Bool? = nil, align : Symbol? = nil) : Response
      # Пул виджетов (m2-gc, Context#pool_for): Label мёртв сразу после
      # #add — paint-кэш хранит команды, не объект, Response не ссылается
      # на виджет — выдаём из пула, рисуем, возвращаем. Исключение — flex
      # перехват: там виджет добавляется из замыкания ПОСЛЕ закрытия
      # контейнера (#flex_capture), ранний release был бы
      # use-after-release — в flex-пути обычный Label.new.
      if @flex_capture
        return add(Label.new(text, wrap: wrap, userselect: userselect, align: align))
      end
      pool = @ctx.pool_for(Label) { Label.new }
      w = pool.get
      begin
        w.reset(text, wrap: wrap, userselect: userselect, align: align)
        add(w)
      ensure
        pool.release(w)
      end
    end

    # egui `ui.label(RichText)`.
    def rich(text : RichText, wrap : Bool? = nil,
             userselect : Bool? = nil, align : Symbol? = nil) : Response
      # Пул виджетов (m2-gc): как #label — Label мёртв сразу после #add,
      # RichText приложения копируется в собственный (см. Label#reset).
      # Flex-исключение: ранний release был бы use-after-release (виджет
      # добавляется из замыкания после закрытия контейнера).
      if @flex_capture
        return add(Label.new(text, wrap: wrap, userselect: userselect, align: align))
      end
      pool = @ctx.pool_for(Label) { Label.new }
      w = pool.get
      begin
        w.reset(text, wrap: wrap, userselect: userselect, align: align)
        add(w)
      ensure
        pool.release(w)
      end
    end

    # A label that scrolls: wraps exactly like a TextArea, grows with
    # its content up to `max_height`, then scrolls (wheel / touch /
    # scrollbar). Read-only — selection and Copy work, editing doesn't.
    def scrolledlabel(text : String, max_height : Float64? = nil,
                      id : String? = nil) : Response
      add(ScrolledLabel.new(text, max_height, id))
    end

    def heading(text : String) : Response
      # Пул-путь (m2-gc): RichText#heading — это только size*1.25, т.е.
      # heading семантически равен label с size — идём через пул без
      # RichText.new + Label.new на кадр. Flex-исключение как в #label.
      if @flex_capture
        return add(Label.new(RichText.new(text).heading(style.font_size)))
      end
      pool = @ctx.pool_for(Label) { Label.new }
      w = pool.get
      begin
        w.reset(text, size: style.font_size * 1.25)
        add(w)
      ensure
        pool.release(w)
      end
    end

    def button(text : String, id : String? = nil) : Response
      # Пул виджетов (m2-gc): Button мёртв сразу после #add — выдаём
      # из пула, рисуем, возвращаем. Flex-исключение как в #label.
      if @flex_capture
        return add(Button.new(text, id: id))
      end
      pool = @ctx.pool_for(Button) { Button.new("") }
      w = pool.get
      begin
        w.reset(text, id)
        add(w)
      ensure
        pool.release(w)
      end
    end

    # egui `ui.checkbox(&mut bool, text)` — Crystal keeps the value in
    # app state; the block fires with the new value on toggle, and
    # `Response#changed?` reports the same on the returned Response.
    def checkbox(checked : Bool, text : String, id : String? = nil,
                 &on_change : Bool ->) : Response
      response = add(Checkbox.new(checked, text, id: id))
      on_change.call(!checked) if response.changed?
      response
    end

    def checkbox(checked : Bool, text : String, id : String? = nil) : Response
      add(Checkbox.new(checked, text, id: id))
    end

    # egui `ui.radio(selected, text)`.
    def radio(selected : Bool, text : String) : Response
      add(RadioButton.new(selected, text))
    end

    # egui `ui.radio_value(&mut value, new_value, text)`.
    def radio_value(selected : Bool, value : Bool, text : String,
                    &on_select : Bool ->) : Response
      response = add(RadioButton.new(selected, text))
      on_select.call(value) if response.changed?
      response
    end

    def separator : Response
      add(Separator.new)
    end

    # Rendered markdown — a three-stage pipeline: blocks → explicit
    # HTML (`Markdown.to_html`) → an EXML fragment rendered by the
    # engine (`Exml::Renderer`), every emitted tag drawn through the
    # standard widgets (headings, lists, quotes, code fences with
    # syntax highlighting, rules, images, tables; inline
    # `**bold**`/`*italic*`/`` `code` ``/links as preset RichLabel
    # runs). `base_dir` roots relative image paths. See
    # `Egui::Markdown`.
    def markdown(source : String, base_dir : String? = nil,
                 id : String? = nil) : Response
      add(Markdown.new(source, base_dir: base_dir, id: id))
    end

    def progress_bar(fraction : Float64, text : String? = nil,
                     animate : Bool = false) : Response
      add(ProgressBar.new(fraction, text: text, animate: animate))
    end

    def spinner(size : Float64? = nil) : Response
      add(Spinner.new(size))
    end

    # Vector SVG (mini parser → painter primitives); see `Egui::Svg`.
    def svg(source : String, size : Vec2 = Vec2.new(128.0, 128.0),
            current_color : Color32 = Svg::BLACK) : Response
      add(Svg.new(source, size, current_color))
    end

    # Animated vector (Lottie); see `Egui::Lottie::Player` and
    # `LottieWidget`. `size` defaults to the renderer's viewport.
    def lottie(player : Lottie::Player, size : Vec2? = nil) : Response
      add(LottieWidget.new(player, size))
    end

    # egui `ui.hyperlink(url)` / `ui.hyperlink_to(label, url)`.
    # egui `ui.add_enabled`-style block helpers for value widgets:
    # the block fires with the new value when it changed this frame.
    # `tips:` adds macOS-style {left, right} captions under the rail;
    # `quantized: true` restricts the value to `values:` (required) —
    # the handle snaps to the nearest list entry; `ticks:` draws a
    # vertical stroke per entry (`true`/`:down` under the rail, `:up`
    # above, `:up_down` both; requires `values:`); `handle:` picks the
    # handle shape (`:circle`, `:rect`, `:pentagon_up`, `:pentagon_down`).
    def slider(value : Float64, range : Range(Float64, Float64),
               text : String? = nil, id : String? = nil,
               tips : {String, String}? = nil, quantized : Bool = false,
               values : Array(Float64)? = nil, ticks : Bool | Symbol = false,
               handle : Symbol = :circle,
               &on_change : Float64 ->) : Response
      response = add(Slider.new(value, range, text, id: id, tips: tips,
        quantized: quantized, values: values, ticks: ticks,
        handle: handle))
      if response.changed? && (v = response.widget_value)
        on_change.call(v)
      end
      response
    end

    def drag_value(value : Float64, speed : Float64 = 1.0,
                   prefix : String = "", suffix : String = "",
                   format : (Float64 -> String)? = nil,
                   &on_change : Float64 ->) : Response
      response = add(DragValue.new(value, speed, prefix, suffix, format))
      if response.changed? && (v = response.widget_value)
        on_change.call(v)
      end
      response
    end

    # Windows-style integer spin box (`NumberInput`): digits-only field
    # with up/down arrow buttons; the block fires with the new Int32 on
    # every commit (arrow click, Enter, blur, wheel, arrow keys).
    def number_input(value : Int32, range : Range(Int32, Int32)? = nil,
                     step : Int32 = 1, prefix : String = "",
                     suffix : String = "",
                     &on_change : Int32 ->) : Response
      response = add(NumberInput.new(value, range, step, prefix, suffix))
      if response.changed? && (v = response.widget_value)
        on_change.call(v.to_i32)
      end
      response
    end

    # egui `ScrollArea::vertical().show(ui, …)`. `scrollbar: :classic`
    # switches the flavor: a separate Win95/XP-style strip beside the
    # content (arrow buttons, paging track) instead of the thin bar
    # overlaying the edge. Bar placement per axis: `vbar: :left` moves
    # the vertical bar to the left edge; `hbar: :bottom`/`:top` turns
    # on horizontal scrolling with the bar on that edge (see ScrollArea).
    # `id:` — стабильный идентификатор скролла (контракт host-API
    # `ScrollArea.offset`/`set_offset_y`…): приложение достаёт/ведёт
    # смещение без рендера; без него — auto-id пути (как раньше).
    def scroll_area(max_height : Float64? = nil, scrollbar : Symbol = :overlay,
                    vbar : Symbol = :right, hbar : Symbol? = nil,
                    id : Id? = nil, virtual : Bool = false,
                    show_bars : Bool = true,
                    &block : Ui ->) : Rect
      # Пул скроллов (m2-gc): конфигурация через reset, release после show.
      sa_pool = @ctx.pool_for(ScrollArea) { ScrollArea.new }
      scroll = sa_pool.get
      begin
        scroll.reset(max_height, scrollbar, vbar, hbar, id, virtual,
          show_bars: show_bars)
        scroll.show(self, &block)
      ensure
        sa_pool.release(scroll)
      end
    end

    # A virtualized row of a `virtual:` ScrollArea: the row's extent
    # and widget-id span are cached across frames by `key` (stable
    # across the frame's content — a filtered list reuses the same
    # keys for the surviving rows). A row falling entirely outside the
    # visible band is NOT built — the cached extent is replayed into
    # the flow (cursor + min_rect) and the child-id counter advanced
    # by the row's recorded span, so the widget ids of LATER rows
    # never shift when rows are skipped (their Memory state — hover,
    # textarea scroll — is pruned with any other unseen widget, which
    # is the same contract as scrolling a virtualized table).
    #
    # The first frame — and the frame after a viewport width change,
    # which invalidates every cached height — builds all rows once to
    # measure them. Outside a virtual scroll the call is a plain block.
    #
    # Returns true when the row ran, false when it was skipped.
    # Below-clip culling for exml nodes (incremental layout: the
    # virtual_row trick generalized to any subtree). The renderer
    # recorded this subtree's flow extent (dx, dy) and widget-id span
    # the last time it really rendered; both replay here in O(1)
    # without building anything, so later siblings keep their widget
    # ids and the scroll extent stays true.
    def cull_subtree(dx : Float64, dy : Float64, id_span : UInt64) : Nil
      top = @cursor
      @cursor = Pos2.new(@cursor.x + dx, @cursor.y + dy)
      if dy > 0.0
        @min_rect = @min_rect.union(Rect.from_min_size(
          Pos2.new(@max_rect.min.x, top.y),
          Vec2.new(@max_rect.width, dy)))
      elsif dx > 0.0
        @min_rect = @min_rect.union(Rect.from_min_size(
          top, Vec2.new(dx, {dy, 1.0}.max)))
      end
      @child_counter += id_span
    end

    def virtual_row(key : String, retained : Bool = false,
                    &block : Ui ->) : Bool
      state = @virtual_rows
      unless state
        yield self
        return true
      end
      kh = Id.from(key).value
      top = @cursor.y
      if (cached = state.heights[kh]?) && !state.visible?(top, top + cached[0])
        h, id_span = cached
        @cursor = Pos2.new(@cursor.x, top + h)
        @min_rect = @min_rect.union(Rect.from_min_size(
          Pos2.new(@max_rect.min.x, top), Vec2.new(@max_rect.width, h)))
        @child_counter += id_span
        return false
      end
      counter_before = @child_counter
      if retained
        # Retained row (m2-gc): the row's whole render is captured once
        # and replayed while its inputs hold — a virtualized page pays
        # O(visible) capture, not O(visible) rebuild, per frame.
        # Everything the replay validity needs is engine-side (see
        # Ui#cached_subtree's contract): the volatile-state fold covers
        # hover verdicts, internal scroll offsets, and the SIGNALS the
        # row read (app reactive state — the documented app-state
        # vocabulary), while a repaint requested by the row's own block
        # keeps it live (self-animating rows never freeze). The row key
        # + stylesheet epoch identify the CONTENT; rows whose paint
        # depends on plain ivars the block reads are NOT covered — such
        # state belongs in signals (the app-state contract).
        #
        # Строка рендерится в СВОЙ регион (пул, как колонки #columns):
        # захват cached_subtree пишет row-scoped cursor/min_rect/
        # origin. На общей Ui страницы накопленный min_rect срединных
        # строк всегда straddling-отказ (SUBDEBUG «straddle» — строки
        # ниже первой не сторились никогда). Плата: id виджетов строки
        # ребейзятся под id региона (стейт переживает одно
        # пере-присвоение на первом кадре); НЕ-retained путь (exml и
        # прочие) идёт по старой схеме на общей Ui — id не меняются.
        pool = @ctx.ui_pool
        row_ui = pool.get
        row_ui.reset(@ctx, next_widget_id,
          @layout.bottom_up? ?
            Rect.new(Pos2.new(@cursor.x, @cursor.y - 1e6),
              Pos2.new(@cursor.x + (@max_rect.max.x - @cursor.x), @cursor.y)) :
            Rect.from_min_size(@cursor,
              Vec2.new(@max_rect.max.x - @cursor.x, 1e6)),
          @layout.bottom_up? ? Layout.bottom_up : Layout.top_down)
        row_ui.wrap_x = @wrap_x
        adopt_child(row_ui)
        begin
          row_ui.cached_subtree(
            kh &* 1_000_003_u64 &+ @ctx.stylesheet.version, &block)
          @min_rect = @min_rect.union(row_ui.min_rect)
          @cursor = Pos2.new(@cursor.x, row_ui.cursor.y)
        ensure
          pool.release(row_ui)
        end
      else
        yield self
      end
      state.heights[kh] = {@cursor.y - top, @child_counter - counter_before}
      true
    end

    # A region-anchored floating block (`position: fixed`-style, see
    # `Egui::Overlay`): widgets laid out ON TOP of this region at one
    # of nine anchors with a margin from the pinned edges — the parent
    # flow is untouched. `rect:` re-bases it (the map's rect);
    # `pass_through: true` drops the background click target (HUD
    # overlays must not eat the map's drags). Anchor/margin/z also
    # style through the "overlay" class and are inspector-editable.
    def overlay(anchor : Symbol? = nil, margin : StyleBox? = nil,
                z : Int32? = nil, rect : Rect? = nil,
                pass_through : Bool = false, id : String? = nil,
                &block : Ui ->) : Response
      add(Overlay.new(anchor, margin, z, rect, pass_through, id) do |o|
        block.call(o)
      end)
    end

    # `variant:` picks the closed-combo look (`:button` separated arrow
    # strip, `:plain` rigid single button, `:field` input field + select
    # button); `label:` is a placeholder for the empty selection that
    # also leads the list as the zero option (picking it reports "");
    # `overlay:` opens the list on top of the button, GTK3-style;
    # `max_height:` caps the open list — beyond it the list scrolls.
    def combo_box(id : String, selected : String, options : Array(String),
                  width : Float64? = nil, variant : Symbol = :button,
                  label : String? = nil, overlay : Bool = false,
                  max_height : Float64 = 220.0,
                  &on_select : String ->) : Bool
      ComboBox.new(id, selected, options, width, variant, label, overlay,
        max_height).show(self) { |opt| on_select.call(opt) }
    end

    # egui `egui::ComboBox` + search: a SelectBox — a searchable
    # select for option lists too long to scan linearly (the font
    # family catalog). See `widgets/select_box.cr`.
    def select_box(id : String, selected : String, options : Array(String),
                   width : Float64? = nil, label : String? = nil,
                   max_height : Float64 = 220.0,
                   &on_select : String ->) : Bool
      SelectBox.new(id, selected, options, width, label, max_height)
        .show(self) { |opt| on_select.call(opt) }
    end

    # --- reactive bindings (see reactive.cr) -------------------------------
    #
    # The `Signal` forms of the value widgets above: display + write-back
    # in one call, no `on_change` block, no app-field to copy into. The
    # write lands directly in the signal — bindings run inside the frame,
    # so no repaint request is needed (the driving event already bought
    # the settle repaints).
    #
    # Every form shares ONE skeleton (`signal_form`): add the widget,
    # push the new value into the signal when it changed this frame,
    # return the Response. Only the widget construction and the write
    # line differ per widget — no more hand-copied boilerplate.

    # :nodoc: the shared signal write-back skeleton. The block body
    # runs only when the widget changed; `response` is in scope.
    private macro signal_form(widget, &write)
      response = {{ widget }}
      if response.changed?
        {{ write.body }}
      end
      response
    end

    def slider(sig : Signal(Float64), range : Range(Float64, Float64),
               text : String? = nil, tips : {String, String}? = nil,
               quantized : Bool = false,
               values : Array(Float64)? = nil,
               ticks : Bool | Symbol = false,
               handle : Symbol = :circle) : Response
      signal_form add(Slider.new(sig.value, range, text, tips: tips,
        quantized: quantized, values: values, ticks: ticks,
        handle: handle)) do
        sig.value = response.widget_value.not_nil!
      end
    end

    def drag_value(sig : Signal(Float64), speed : Float64 = 1.0,
                   prefix : String = "", suffix : String = "",
                   format : (Float64 -> String)? = nil) : Response
      signal_form add(DragValue.new(sig.value, speed, prefix, suffix, format)) do
        sig.value = response.widget_value.not_nil!
      end
    end

    def number_input(sig : Signal(Int32), range : Range(Int32, Int32)? = nil,
                     step : Int32 = 1, prefix : String = "",
                     suffix : String = "") : Response
      signal_form add(NumberInput.new(sig.value, range, step, prefix, suffix)) do
        sig.value = response.widget_value.not_nil!.to_i32
      end
    end

    def checkbox(sig : Signal(Bool), text : String) : Response
      signal_form add(Checkbox.new(sig.value, text)) do
        sig.value = !sig.value
      end
    end

    def toggle_button(sig : Signal(Bool), text : String? = nil) : Response
      signal_form add(ToggleButton.new(sig.value, text)) do
        sig.value = !sig.value
      end
    end

    def selectable(sig : Signal(Bool), text : String) : Response
      signal_form add(SelectableLabel.new(sig.value, text)) do
        sig.value = !sig.value
      end
    end

    def text_field(sig : Signal(String), hint : String? = nil,
                   password : Bool = false,
                   cursor_style : Symbol = :line,
                   cursor_blinks : Bool = true) : Response
      signal_form add(TextEdit.new(sig.value, hint, password,
        cursor_style: cursor_style, cursor_blinks: cursor_blinks)) do
        sig.value = response.widget_text.not_nil!
      end
    end

    def textarea(sig : Signal(String), hint : String? = nil,
                 rows : Int32 = 8, frame : Bool = true,
                 cursor_style : Symbol = :line,
                 cursor_blinks : Bool = true) : Response
      signal_form add(TextArea.new(sig.value, hint, rows, frame,
        cursor_style: cursor_style, cursor_blinks: cursor_blinks)) do
        sig.value = response.widget_text.not_nil!
      end
    end

    # The select-shaped exception: ComboBox reports a picked option,
    # not a changed Response — the block writes the pick directly.
    def combo_box(id : String, sig : Signal(String), options : Array(String),
                  width : Float64? = nil, variant : Symbol = :button,
                  label : String? = nil, overlay : Bool = false,
                  max_height : Float64 = 220.0) : Bool
      ComboBox.new(id, sig.value, options, width, variant, label, overlay,
        max_height).show(self) { |opt| sig.value = opt }
    end

    # egui `ui.text_edit_singleline(&mut String, hint)`: the block fires
    # with the new buffer whenever it changed this frame. `password:
    # true` masks the display with bullets (one per character).
    # `leading_icon` draws an SVG inside the field's left padding (a
    # search lens). `required`/`pattern` are the HTML constraint
    # attributes — an invalid field resolves the `:invalid` state of
    # the `text_edit` class once touched (see form.cr for the form
    # submit gate).
    def text_edit_singleline(buffer : String, hint : String? = nil,
                             password : Bool = false,
                             focus_id : String? = nil,
                             frame : Bool = true,
                             cursor_style : Symbol = :line,
                             cursor_blinks : Bool = true,
                             width : Float64? = nil,
                             leading_icon : Svg? = nil,
                             required : Bool = false,
                             pattern : Regex? = nil,
                             &on_change : String ->) : Response
      edit = TextEdit.new(buffer, hint, password, focus_id, frame,
        cursor_style, cursor_blinks, width, leading_icon, required,
        pattern)
      edit.width(width) if width
      response = add(edit)
      if response.changed? && (text = response.widget_text)
        on_change.call(text)
      end
      response
    end

    # egui `ui.text_edit_multiline` — here an HTML-textarea-shaped
    # widget: soft wrap, `rows` lines tall, its own kinetic scroll.
    def textarea(buffer : String, hint : String? = nil, rows : Int32 = 8,
                 frame : Bool = true, cursor_blinks : Bool = true,
                 &on_change : String ->) : Response
      response = add(TextArea.new(buffer, hint, rows, frame,
        cursor_blinks: cursor_blinks))
      if response.changed? && (text = response.widget_text)
        on_change.call(text)
      end
      response
    end

    # egui `ui.image(texture, size)`.
    def image(texture_id : UInt64, size : Vec2,
              tint : Color32 = Color32.new(255, 255, 255, 255)) : Response
      add(Image.new(texture_id, size, tint))
    end

    # An image fetched from `url` (placeholder + spinner while it
    # loads); see `Egui::RemoteImage`.
    def remote_image(url : String, size : Vec2? = nil, fit : Bool = true) : Response
      add(RemoteImage.new(url, size, fit))
    end

    # A pixel Canvas with Paint-style interaction; the block receives
    # this frame's Canvas::Interaction (pointer/drag in pixel coords).
    def canvas(canvas : Canvas, & : Canvas::Interaction ->) : Response
      ia = canvas.show(self)
      yield ia
      ia.response
    end

    # A Canvas2D drawing surface; the block draws through the canvas
    # (recorded ops bake into the texture on this frame).
    def canvas2d(canvas : Canvas2D, & : Canvas2D ->) : Response
      yield canvas
      canvas.ui(self)
    end

    # A depth-tested 3D viewport with an orbit camera; the block draws
    # meshes through the frame it receives.
    def viewport3d(viewport : Viewport3D, & : Frame3D ->) : Response
      viewport.show(self) { |frame| yield frame }
    end

    # egui `ui.color_edit32(&mut color)`: the block fires with the new
    # color when the picker changed it this frame.
    def color_edit32(color : Color32, &on_change : Color32 ->) : Response
      response = add(ColorPicker.new(color))
      if response.changed? && (picked = response.widget_color)
        on_change.call(picked)
      end
      response
    end

    def hyperlink(url : String) : Response
      add(Hyperlink.new(url, url))
    end

    def hyperlink_to(label : String, url : String, id : String? = nil) : Response
      add(Hyperlink.new(label, url, id: id))
    end

    # egui `ui.selectable_label(selected, text)` (upstream 0.36:
    # `Button::selectable`). The block form hands the new state back
    # when the row is clicked, like `#checkbox`.
    def selectable_label(selected : Bool, text : String, id : String? = nil) : Response
      add(SelectableLabel.new(selected, text, id: id))
    end

    def selectable(selected : Bool, text : String, id : String? = nil,
                   &on_change : Bool ->) : Response
      response = add(SelectableLabel.new(selected, text, id: id))
      on_change.call(!selected) if response.changed?
      response
    end

    def selectable(selected : Bool, text : String, id : String? = nil) : Response
      add(SelectableLabel.new(selected, text, id: id))
    end

    # Switch-style toggle; block form like `#checkbox`.
    def toggle_button(checked : Bool, text : String? = nil,
                      id : String? = nil, &on_change : Bool ->) : Response
      response = add(ToggleButton.new(checked, text, id: id))
      on_change.call(!checked) if response.changed?
      response
    end

    def toggle_button(checked : Bool, text : String? = nil,
                      id : String? = nil) : Response
      add(ToggleButton.new(checked, text, id: id))
    end

    # One-of-many segmented selector; the block fires with the newly
    # selected index.
    def segmented(selected : Int32, labels : Array(String),
                  &on_select : Int32 ->) : Response
      response = add(SegmentedControl.new(selected, labels))
      if response.changed? && (v = response.widget_value)
        on_select.call(v.to_i)
      end
      response
    end

    # egui_extras `DatePickerButton` — see `CalendarPicker`. The block
    # fires from inside #show on the day click (and Today).
    def calendar_picker(id : String, value : Time,
                        format : String = "%Y-%m-%d",
                        &on_change : Time ->) : Response
      add(CalendarPicker.new(id, value, format, &on_change))
    end

    # Windows 11–style date picker (wheel flyout, ✓/✕ footer) — see
    # `DatePicker`.
    def date_picker(id : String, value : Time, format : String = "%d.%m.%Y",
                    &on_change : Time ->) : Response
      add(DatePicker.new(id, value, format, &on_change))
    end

    # Windows 11–style time picker (wheel flyout, ✓/✕ footer) — see
    # `TimePicker`.
    def time_picker(id : String, value : Time, format : String = "%H:%M:%S",
                    &on_change : Time ->) : Response
      add(TimePicker.new(id, value, format, &on_change))
    end

    # egui_plot-style line/scatter plot; see `Plot`. `animated: true`
    # adds live-plot behavior: double-click (or the overlay button)
    # resets a manually panned/zoomed view back to the default.
    # `draggable: false` makes it read-only (no pan/zoom, default view).
    # `reset_button: false` hides the reset pill that otherwise appears
    # on any panned/zoomed plot.
    def plot(id : String, height : Float64 = 200.0, animated : Bool = false,
             draggable : Bool = true, reset_button : Bool = true,
             &block : Plot ->) : Response
      p = Plot.new(id, height: height, animated: animated,
        draggable: draggable, reset_button: reset_button)
      block.call(p)
      add(p)
    end

    # egui `ui.grid(id) { |grid| … }` — aligned columns; see `Grid`.
    def grid(id : String, &block : Grid ->) : Rect
      Grid.new(id).show(self, &block)
    end

    # Hierarchical list; see `TreeView`. The returned Response is
    # `changed` on any branch toggle, cursor move or activation. The
    # wheel pixel-scrolls the viewport when the rows overflow it;
    # `scroll_mode:` picks the keyboard-cursor flavor: :default (a
    # dashed ring glides and marks the future active element —
    # activation stays with Enter/Space/click) or :immediate (no ring:
    # the leaf activates instantly, like a click). `max_height:` bounds
    # the internal scroll viewport.
    def tree_view(id : String, scroll_mode : Symbol = :default,
                  max_height : Float64? = nil, &block : TreeView ->) : Response
      TreeView.new(id, scroll_mode: scroll_mode, max_height: max_height)
        .show(self, &block)
    end

    # Header + body table; see `Table`.
    def table(id : String, headers : Array(String),
              fractions : Array(Float64)? = nil, &block : Grid ->) : Nil
      Table.new(id, headers, fractions).show(self, &block)
    end

    # GTK TreeView-style model/view table; see `TableView`. The block
    # configures columns before the table lays out, the return value
    # carries the selection for post-frame queries.
    def table_view(id : String, store : ListStore,
                   &block : TableView ->) : TableView
      tv = TableView.new(id, store)
      yield tv
      tv.show(self)
      tv
    end

    # egui `ui.add_sized(size, widget)` — lay the widget out in an
    # exact-size cell instead of its natural size (still bounded by
    # the region's max_rect, like every allocation).
    #
    # The cell is a HARD bound: unlike flow regions (#horizontal,
    # #scope, scroll content) it does NOT inherit `v_overflow` — a
    # widget placed in an exact-size cell can never outgrow it, even
    # inside a scrollable panel. Without this, a fixed-height header
    # cell (the Inspector's ✕) lets the natural-size button inside
    # grow past the row and overlap what's below.
    def add_sized(size : Vec2, widget : Widget) : Response
      # Flex interception (see #flex_capture) — same routing as #add:
      # the item carries its exact cell size (Flex::Child#sized), no
      # closure env (see #add's comment for why that mattered).
      if (f = @flex_capture)
        id = next_widget_id
        f.add(widget, sized: size)
        return Response.container(@ctx, id, Rect.zero)
      end
      # CSS `margin` (Widget#flow_margin): the exact-size cell must
      # reserve the widget's flow margins too — the live path does it
      # inside the widget's own #ui, the cache path here.
      reserve_flow_margin(widget.flow_margin(self))
      rect = allocate_space(size)
      # Upstream `allocate_ui` keeps the PARENT layout for the cell: in
      # a horizontal row the cell is left_to_right too, so its content
      # cross-centers within the exact cell instead of hugging its top
      # (a Label in a 20pt cell would sit 2px low otherwise). Vertical
      # parents keep their flow direction — an up-flowing parent gets a
      # bottom_up cell (#child_ui inheritance).
      if @layout.horizontal?
        cell = child_ui(rect, layout: Layout.left_to_right)
        cell.seed_row_height(rect.height)
      else
        cell = child_ui(rect)
      end
      cell.v_overflow = false
      cell.exact_cell = rect
      # Same current_widget bookkeeping as #add — #interact records
      # inspector meta from it, and widgets placed through #add_sized
      # (the Inspector header's Export/✕ buttons) must not be the only
      # unpickable widgets on screen.
      parent = @ctx.current_widget
      @ctx.current_widget = widget
      begin
        # Retained paint, same as #add but inside the exact cell: the
        # key comes from the CELL (its available width differs), and a
        # hit replays with allocate_space semantics.
        resp = if (key = widget.paint_cache_key(cell)) &&
                  cell.paint_cache_usable?(widget, key)
                cell.paint_cache_add(widget, key, exact: true)
              else
                Egui::Bench.span(widget.class.name) { widget.ui(cell) }
              end
        resp
      ensure
        @ctx.current_widget = parent
      end
    end

    # egui `ui.scope` — a nested region with its own id space (children
    # mint ids under the scope's id, not the parent's counter). In an
    # up-flowing region the scope covers the space ABOVE the cursor and
    # the flow continues above it (see #remaining_rect/#advance_flow_past).
    def scope(&block : Ui ->) : self
      child = child_ui(remaining_rect)
      yield child
      @min_rect = @min_rect.union(child.min_rect)
      @cursor = advance_flow_past(child.min_rect)
      self
    end

    # rendering_direction entry point (dialogue mode): run the block in
    # a child region whose widgets flow `:up` — the first widget is
    # laid out at the region's bottom edge, the next one above it, and
    # so on — or `:down` (the default everywhere). Architectural: any
    # widget allocated through the child Ui flips (labels, buttons,
    # frames, rows, scopes) because they all place themselves via
    # #allocate_space. Afterwards the parent flow continues past the
    # block's bounding box in the parent's own direction.
    def with_rendering_direction(direction : Symbol, &block : Ui ->) : self
      layout = direction == :up ? Layout.bottom_up : Layout.top_down
      child = child_ui(remaining_rect, layout: layout)
      yield child
      @min_rect = @min_rect.union(child.min_rect)
      @cursor = advance_flow_past(child.min_rect)
      self
    end

    # The space left in this region after the cursor, in the region's
    # own flow direction (below the cursor for :down flows, above it
    # for :up) — what a child block (#scope, #enabled,
    # #with_rendering_direction) lays out into.
    private def remaining_rect : Rect
      if @layout.bottom_up?
        Rect.new(Pos2.new(@cursor.x, @max_rect.min.y),
          Pos2.new(@max_rect.right, @cursor.y))
      else
        Rect.new(@cursor, Pos2.new(@max_rect.right, @max_rect.bottom))
      end
    end

    # Where this region's flow continues after a child block's
    # bounding box (below it for :down flows, above it for :up).
    private def advance_flow_past(child_rect : Rect) : Pos2
      if @layout.bottom_up?
        Pos2.new(@max_rect.min.x,
          child_rect.top - style.spacing.item_spacing.y)
      else
        Pos2.new(@max_rect.min.x,
          child_rect.bottom + style.spacing.item_spacing.y)
      end
    end

    # egui `ui.columns(n)` — split the remaining width into `n` equal
    # columns; the block receives one Ui per column. In an up-flowing
    # region the columns hug the flow line from above and the flow
    # continues above the tallest one.
    def columns(n : Int32, &block : Array(Ui) ->) : Nil
      spacing = style.spacing.item_spacing.x
      gap_total = spacing * (n - 1)
      col_w = {(available_width - gap_total) / {n, 1}.max, 1.0}.max
      height = available_height
      # Пул регионов (m2-gc): колонки — те же child-Ui, что и у #box;
      # новый Ui (648 Б) на колонку на кадр — уловлено alloc-логом на
      # html_gallery (4 карточки × 2 колонки). min_rect читается до
      # release в ensure — clear! стирает пер-кадровое состояние.
      pool = @ctx.ui_pool
      cols = Array(Ui).new(n) do |i|
        x = @cursor.x + i * (col_w + spacing)
        cell = pool.get
        cell.reset(@ctx, next_widget_id,
          @layout.bottom_up? ?
            Rect.new(Pos2.new(x, @cursor.y - height),
              Pos2.new(x + col_w, @cursor.y)) :
            Rect.from_min_size(Pos2.new(x, @cursor.y),
              Vec2.new(col_w, height)),
          @layout.bottom_up? ? Layout.bottom_up : Layout.top_down)
        adopt_child(cell)
        cell
      end
      begin
        yield cols
        cols.each { |c| @min_rect = @min_rect.union(c.min_rect) }
        # Ручной min/max по колонкам — без map-массива на каждый вызов.
        if @layout.bottom_up?
          top = cols.first.min_rect.top
          cols.each { |c| top = {top, c.min_rect.top}.min }
          @cursor = Pos2.new(@max_rect.min.x,
            top - style.spacing.item_spacing.y)
        else
          bottom = cols.first.min_rect.bottom
          cols.each { |c| bottom = {bottom, c.min_rect.bottom}.max }
          @cursor = Pos2.new(@max_rect.min.x,
            bottom + style.spacing.item_spacing.y)
        end
      ensure
        cols.each { |c| pool.release(c) }
      end
    end

    # egui `ui.enabled(flag, |ui| …)` — gray-out + interaction-block a
    # region. Contents ALWAYS render through a child Ui so widget ids
    # stay stable when the flag flips (interaction state must survive
    # disable/enable cycles). While disabled every Response comes back
    # dead and a translucent panel_fill scrim is painted OVER the
    # contents — the gray-out look — except inside menu popups, where
    # rows gray out through muted text instead (a scrim band over the
    # menu frame reads as a washed-out rectangle).
    def enabled(flag : Bool, &block : Ui ->) : Nil
      child = child_ui(remaining_rect)

      if flag
        yield child
      else
        @ctx.memory.push_disabled
        yield child
        @ctx.memory.pop_disabled
      end

      @min_rect = @min_rect.union(child.min_rect)
      @cursor = advance_flow_past(child.min_rect)
      return if flag
      # Menu rows mute their own text when disabled (menu_item_impl,
      # restylable via the `menu.item:disabled` state layer): a
      # panel_fill band over the menu frame reads as a washed-out
      # rectangle, not as "grayed out".
      return if @menu_popup_key
      # A REAL scrim: a 50%-alpha panel_fill wash OVER the contents
      # (the classic gray-out). The old spelling — an OPAQUE
      # fade_color(panel_fill) rect painted BEHIND them — read as a
      # near-black band on dark themes (fade_color darkens by
      # multiplying) while the widgets on top kept their full colors;
      # only the gaps between them darkened.
      v = style.visuals
      wash = Color32.new(v.panel_fill.r, v.panel_fill.g, v.panel_fill.b, 128)
      painter.rect(child.min_rect, 0.0, wash)
    end

    # Pin the interaction state ("hover"/"active"; nil = the real
    # pointer verdict) of every widget rendered inside the block —
    # visual debugging without a pointer over the widget: pin the
    # state instead of chasing the widget with the mouse. Styling
    # resolves exactly as in real interaction (the cascade's
    # :hover/:active layers, transitions, tooltips); clicks, drags and
    # focus still report the actual input, so a pinned demo never
    # fires the widgets it shows. Scopes
    # nest: the nearest one wins, its nil passes through.
    def force_state(state : String?, &block : Ui ->) : Nil
      @ctx.memory.push_forced_state(state)
      yield self
      @ctx.memory.pop_forced_state
    end

    # egui `Ui::available_size` — how much room is left in this region
    # (from the cursor to max_rect's far corner in layout direction).
    def available_size : Vec2
      if @layout.horizontal?
        Vec2.new({@max_rect.right - @cursor.x, 0.0}.max, @max_rect.bottom - @cursor.y)
      elsif @layout.bottom_up?
        Vec2.new({@max_rect.right - @cursor.x, 0.0}.max,
          {@cursor.y - @max_rect.min.y, 0.0}.max)
      else
        Vec2.new(@max_rect.right - @cursor.x, @max_rect.bottom - @cursor.y)
      end
    end

    def available_width : Float64
      w = if (d = @definite_size)
            # canonical: the cell's own extent minus the cursor's
            # advance inside it — never the coordinate round-trip
            # (`max_rect.right − cursor.x`), which re-derives the
            # extent from a min/max pair and can land an ULP below it
            # (see #definite_size).
            d.x - (@cursor.x - @max_rect.min.x)
          else
            @max_rect.right - @cursor.x
          end
      w = {w, 0.0}.max
      Egui.finite_guard("Ui#available_width", w, @max_rect)
      w
    end

    def available_height : Float64
      h = if (d = @definite_size)
            # canonical form of #available_width (see #definite_size):
            # the cell's extent minus the consumed run inside it, on
            # whichever side the flow grows.
            consumed = @layout.bottom_up? ? @max_rect.max.y - @cursor.y
                                          : @cursor.y - @max_rect.min.y
            d.y - consumed
          elsif @layout.bottom_up?
            {@cursor.y - @max_rect.min.y, 0.0}.max
          else
            {@max_rect.bottom - @cursor.y, 0.0}.max
          end
      h = {h, 0.0}.max unless @definite_size
      Egui.finite_guard("Ui#available_height", h, @max_rect)
      h
    end

    # `ui.box` — THE generic container ("div"): one entry point over
    # the shared core that #scope/#frame/#horizontal specialize.
    # `direction` picks the children's flow (`:column` — the default —
    # like #scope, `:row` like #horizontal, wrap included), `style_class`
    # runs the children under a style scope (#with_style_scope —
    # `box(style_class: "card")` styles everything inside under
    # "card.*" in ECSS), and fill/stroke/rounding/margin paint chrome
    # under the contents (the #frame trick; margin defaults to the
    # window padding only when chrome is requested, else zero — a
    # plain div has no padding). `stroke_width` is a scalar or a
    # per-side `StyleBox` (`StyleBox.new(top: 1, left: 3)` — CSS
    # `border-width`; nil = take the class chain's `stroke_width`,
    # 1.0 when neither sets it), `stroke_sides` additionally carries
    # per-side colors (usually resolved from style keys by
    # `StyleVars#stroke_sides?`). `corners` carries the per-corner
    # CSS `border-radius: a b c d` shorthand (nil = uniform
    # `rounding`). `stroke_style` is CSS `border-style` — the uniform
    # stroke re-styles per the keyword (`:dashed` a 3:1 dash pattern,
    # `:dotted` round dots, `:double`/`:groove`/`:ridge`/`:inset`/
    # `:outset` the layered CSS bands — see
    # `.styled_stroke_commands`; per-side borders ignore it). `shadow` is the CSS `box-shadow` (an explicit
    # CSS intrinsic dimensions of a background image: px width/height
    # (nil = absent), the percentage flags (the SVG root
    # `width="40%"` spelling), and the intrinsic ratio (a viewBox
    # ratio for SVGs). `tile_for` resolves the per-tile size against
    # the background positioning area — css3-background default
    # sizing: both dimensions win, one + ratio derives the other, one
    # alone takes the positioning area on the missing axis, a
    # ratio-only image contain-fits, a fully dimensionless image
    # stretches to the area (`background-intrinsic-*`).
    record BgIntrinsic, width : Float64?, height : Float64?,
      width_pct : Bool = false, height_pct : Bool = false,
      ratio : Float64? = nil do
      def tile_for(area : Vec2) : Vec2
        iw = width
        ih = height
        w = iw && (width_pct ? area.x * iw / 100.0 : iw)
        h = ih && (height_pct ? area.y * ih / 100.0 : ih)
        if w && h
          Vec2.new(w, h)
        elsif w && (r = ratio)
          Vec2.new(w, w / r)
        elsif h && (r = ratio)
          Vec2.new(h * r, h)
        elsif w
          Vec2.new(w, area.y)
        elsif h
          Vec2.new(area.x, h)
        elsif (r = ratio)
          # the largest rectangle at the ratio inside the area
          if area.x / area.y > r
            Vec2.new(area.y * r, area.y)
          else
            Vec2.new(area.x, area.x / r)
          end
        else
          area
        end
      end
    end

    # CSS `background-image` layer of a box: the uploaded texture, the
    # CSS intrinsic spec (`BgIntrinsic`) the per-tile size resolves
    # from at paint time — the positioning area exists only there —
    # the `repeat` mode and the `background-position` as fractions of
    # (area - tile) per axis (keywords/percentages; the CSS `%`
    # model). Length offsets ride `ox`/`oy` (`StyleLength`s — px from
    # the area's origin, CSS length semantics; `em`/`ex` resolve at
    # paint where the box's ambient font size lives); a nil axis falls
    # back to the fraction. Painted into a slot reserved BEFORE the contents
    # run (under the children, over the color fill — the CSS paint
    # order), expanded into tiles by the backends at draw time
    # (`ImageCmd#tile`).
    record BackgroundLayer, texture : UInt64, intrinsic : BgIntrinsic?,
      repeat : Symbol, position : Vec2 = Vec2.zero,
      ox : StyleLength? = nil, oy : StyleLength? = nil, fixed : Bool = false

    # The background positioning area of a box: CSS `background-origin:
    # padding-box` — the border insets it (uniform width, or the
    # per-side widths when a sides build is in play).
    private def bg_area(outer : Rect, sides : StrokeSides?,
                        border : Float64) : Rect
      if sides
        Rect.new(
          Pos2.new(outer.min.x + sides.left.width,
            outer.min.y + sides.top.width),
          Pos2.new(outer.max.x - sides.right.width,
            outer.max.y - sides.bottom.width))
      else
        outer.shrink(border)
      end
    end

    # argument over the box's class chain — the same `shadow.*` keys
    # widgets read); outset paints under the fill, inset over it, in
    # both cases under the contents. `appear`/`appear_delay` override the
    # `appear:`/`appear-delay:` style keys with a named transition
    # played when the box first shows up (see AppearAnims). Returns the
    # outer rect.
    def box(direction : Symbol = :column, wrap : Bool = true,
            fill : Color32 | Gradient? = nil, stroke : Color32? = nil,
            rounding : Float64 = 6.0, margin : Vec2? = nil,
            stroke_width : Float64 | StyleBox | Nil = nil,
            style_class : String? = nil,
            stroke_sides : StrokeSides? = nil,
            corners : CornerRadii? = nil,
            stroke_style : Symbol = :solid,
            shadow : BoxShadowSpec? = nil,
            appear : String | Symbol? = nil,
            appear_delay : Float64? = nil,
            transform : String | CssTransform | Affine2? = nil,
            transform_origin : String? = nil,
            overflow : Symbol? = nil,
            position : Symbol? = nil,
            top : Float64 | Int32 | String? = nil,
            right : Float64 | Int32 | String? = nil,
            bottom : Float64 | Int32 | String? = nil,
            left : Float64 | Int32 | String? = nil,
            z : Int32? = nil,
            width : Float64 | Int32 | String? = nil,
            height : Float64 | Int32 | String? = nil,
            bg_image : BackgroundLayer? = nil,
            flow_gap : Float64? = nil,
            # CSS `margin` (the declaration vocabulary): the auto
            # keyword per horizontal side (CSS 10.3.3 — the free-space
            # split below; the px value itself is 0)
            css_margin : StyleBox? = nil,
            margin_left_auto : Bool = false,
            margin_right_auto : Bool = false,
            # CSS `direction` (`rtl`/`ltr`): sets the static-position
            # side for this box's out-of-flow children (`left/top: auto`
            # pins the right margin edge in an rtl flow — CSS 10.3.7;
            # see #placed_box and `rtl_static`)
            css_direction : String? = nil,
            # CSS first-in-flow-child margin collapse: with no top
            # padding/border on the box, the first block child's
            # margin-top collapses with the box's own — the MAX rides
            # outside (the box's leading flow margin), nothing applies
            # inside. The html layer computes it from the child's
            # declarations (browsers resolve it before positioning
            # the box too); nil = no collapsible first child.
            first_margin_top : Float64? = nil,
            # CSS 8.3.1: margins of the ROOT element's box do not
            # collapse with anything — the root's own margin-top must
            # not absorb the first child's leading margin (the html
            # layer passes false for the html box; `body {margin: 8px}`
            # then collapses with the p's UA `1em` alone). Default
            # true — every other box collapses as CSS says.
            absorb_child_margin : Bool = true,
            # CSS per-side `padding` (the html layer's inside insets):
            # wins over the uniform `margin` argument
            css_padding : StyleBox? = nil,
            # The element's computed font (CSS): font-relative extents
            # (`width: 1em`, `height: 2ex`) resolve against it — the
            # html layer threads BoxParams' computed size/family.
            font_size : Float64? = nil,
            font_family : String? = nil,
            &block : Ui ->) : Rect
      # Flex interception (see #flex_capture): the box becomes ONE
      # flex item — laid out in its own cell, chrome and all. The
      # flex container itself never passes here (its capture is set
      # only inside its own box block, after this entry). The return
      # is a placeholder Rect (the real outer exists only after the
      # Flex passes — read it after the flex container's block).
      # m2-gc: тело ветки — в отдельном методе. Кложура `f.child do
      # … end` захватывает ВСЕ аргументы бокса, и компилятор строит
      # её env (~584 Б) ДО проверки `if (f = @flex_capture)` — то
      # есть на КАЖДЫЙ вызов #box, даже вне флекс-контейнера (21
      # безполезный env/кадр в html_gallery; уловлено alloc-логом).
      # В отдельном методе env создаётся только на самом flex-пути.
      if (f = @flex_capture)
        box_as_flex_item(f, direction, wrap, fill, stroke, rounding,
          margin, stroke_width, style_class, stroke_sides, corners,
          stroke_style, shadow, appear, appear_delay, transform,
          transform_origin, overflow, position, top, right, bottom,
          left, z, width, height, bg_image, css_margin, &block)
        return Rect.zero
      end
      # CSS chrome from the class chain — the HTML compat layer: a
      # plain `div`/`<box class>` paints its background/border/rounding/
      # padding straight out of the ECSS rule, like a browser div.
      # Explicit arguments win, class keys fill what the arguments left
      # unset. Resolved BEFORE the box-model math below (the per-side
      # insets feed it), with the @keyframes overlay on top (boxes
      # resolve their class chain directly — the widget-side overlay
      # in Widget#vars_for never runs for them).
      # CSS structural pseudo-classes (`:last-child` / `:first-child`):
      # the caller (exml/flex/html — whoever iterates the DOM children)
      # marks the boundary kids on this Ui BEFORE they render; the box
      # consumes the flag here and folds the matching state layer into
      # its own resolve (`.devsum:last-child { border-bottom: 0 }`
      # kills the divider on the last row).
      structural_state : String? = nil
      if @pending_last_child
        structural_state = "last-child"
      elsif @pending_first_child
        structural_state = "first-child"
      end
      @pending_last_child = @pending_first_child = false
      size_vars = keyframe_box_vars(
        @ctx.stylesheet.resolve_chain(style_chain_paths(style_class),
          structural_state))
      arg_chrome = !fill.nil? || !stroke.nil? || !stroke_sides.nil? ||
                   !stroke_width.as?(StyleBox).nil?
      sides = stroke_sides ||
              (sw = stroke_width.as?(StyleBox)) && stroke.try do |c|
                StrokeSides.new(
                  SideStroke.new(sw.top, c),
                  SideStroke.new(sw.right, c),
                  SideStroke.new(sw.bottom, c),
                  SideStroke.new(sw.left, c))
              end
      # `fill` may be a full CSS-like gradient (`<box fill="linear-
      # gradient(…)">` / `#box(fill: …)`): it rides the RectCmd's
      # gradient slot, the flat fill stays nil. A class `background`
      # (flat) / `background-gradient` feeds the same slots.
      grad = fill.as?(Gradient) || size_vars.gradient?("background-gradient")
      flat_fill = fill.as?(Color32) || size_vars.color?("background")
      stroke = stroke || size_vars.color?("stroke")
      # The effective uniform border width: an explicit argument over
      # the class chain's `stroke_width` (CSS border-width), 1.0 when
      # neither carries it. The old non-nil ARGUMENT default (1.0)
      # shadowed the class rule — the box always stroked 1.0.
      eff_width = stroke_width.as?(Float64) ||
                  size_vars.f64?("stroke_width") || 1.0
      if (sc = stroke) && sides.nil?
        # CSS border semantics for the per-side keys: an untouched
        # side falls back to the uniform width — the scalar argument
        # or the class `stroke_width` — and to 0 (CSS `border-style:
        # none`), NOT to the 1.0 uniform default, when neither spells
        # it: an ecss `stroke_width.bottom` underline must not frame
        # the whole box (the html layer's params.stroke_sides? applies
        # the same rule). Widget callers pass their own base.
        uniform = stroke_width.as?(Float64) || size_vars.f64?("stroke_width")
        sides = size_vars.stroke_sides?(sc, uniform || 0.0)
      end
      painted = flat_fill || grad || stroke || sides
      # A class `rounding` (CSS `border-radius`) beats the argument
      # default; the per-corner shorthand resolves against the ambient
      # region. `capsule` is the one spelling that needs the box's OWN
      # short side — the painted rect exists only after the content
      # runs, so the keyword defers to the paint sites below: resolving
      # it here against the ambient region degenerates to 0 for an
      # out-of-flow box in a flex cell (a `border-radius: 50%` pick
      # badge rendered square exactly so).
      capsule_rounding = corners.nil? && size_vars.str?("rounding") == "capsule"
      if size_vars.has_key?("rounding") && !capsule_rounding
        rounding = size_vars.rounding_px("rounding", @max_rect, rounding)
      end
      # CSS `width`/`height` (explicit argument or the box's class
      # chain), resolved BEFORE the out-of-flow branch: a definite
      # extent applies to absolutely positioned boxes too (CSS), and
      # #placed_box sizes the box by it instead of hugging the content.
      # The flow branch below consumes the same values.
      # A flex item's cell swaps the percentage base of its MAIN axis
      # for the flex container's content size (see
      # #flex_item_percent_base): `%` resolves against the container,
      # px/rem as always.
      pb = @flex_item_percent_base
      w_base = pb ? Rect.from_min_size(@max_rect.min,
        Vec2.new(pb.x, @max_rect.height)) : @max_rect
      h_base = pb ? Rect.from_min_size(@max_rect.min,
        Vec2.new(@max_rect.width, pb.y)) : @max_rect
      definite_w = box_extent(width, :x, w_base, font_size, font_family) ||
                   size_vars.length_px_in?("width", w_base, @ctx, :x)
      definite_h = box_extent(height, :y, h_base, font_size, font_family) ||
                   size_vars.length_px_in?("height", h_base, @ctx, :y)
      # The CSS box model, per side: `padding` insets the painted rect;
      # `margin.top/bottom` reserve flow space OUTSIDE it (unpainted —
      # CSS margins sit outside the border, unlike the historical
      # `margin` argument which behaves as padding); `margin.left`
      # shifts the slot (the percent/negative carrier the
      # indeterminate-bar @keyframes animate). An explicit `margin`
      # (the XML `padding` attr path) wins; a class-chrome box defaults
      # to no padding (a CSS div has none).
      ml = mr = mt = mb = 0.0
      if css_padding
        # CSS per-side padding (the html layer's inside insets) —
        # wins over the uniform `margin` argument
        ml = css_padding.left
        mr = css_padding.right
        mt = css_padding.top
        mb = css_padding.bottom
      elsif margin
        ml = margin.x
        mr = margin.x
        mt = margin.y
        mb = margin.y
      elsif (pb = size_vars.box?("padding"))
        ml = pb.left
        mr = pb.right
        mt = pb.top
        mb = pb.bottom
      elsif painted && arg_chrome
        wpad = style.spacing.window_padding
        ml = wpad.x
        mr = wpad.x
        mt = wpad.y
        mb = wpad.y
      end
      # CSS border-box: the border insets the CONTENT area — children
      # lay out inside the border and a percentage child (`width:100%`
      # img in a bordered div) resolves against the content box, not
      # the border box. The painted rect (`outer`) keeps its size: the
      # insets come back out at the `outer = child ± (ml, mt)/(mr, mb)`
      # tail, so the background pattern area (`bg_area` — outer shrunk
      # by the border) and the child region agree, like CSS padding-box
      # vs content-box.
      cb_pad_x = ml + mr
      cb_pad_y = mt + mb
      # the border widths (per-side over the uniform stroke), whatever
      # the chrome fold paints below — the containing-block geometry
      # needs them even for a box that paints nothing
      cb_border_x = 0.0
      cb_border_y = 0.0
      if sides
        ml += sides.left.width
        mr += sides.right.width
        mt += sides.top.width
        mb += sides.bottom.width
        cb_border_x = sides.left.width + sides.right.width
        cb_border_y = sides.top.width + sides.bottom.width
      elsif painted && stroke
        ml += eff_width
        mr += eff_width
        mt += eff_width
        mb += eff_width
        cb_border_x = eff_width * 2
        cb_border_y = eff_width * 2
      end
      # CSS class margins (separate from the historical `margin`
      # ARGUMENT, which behaves as padding — the XML `padding` attr
      # path): top/bottom reserve flow space OUTSIDE the painted rect,
      # left shifts the slot. `margin.right` only shrinks
      # `width: auto` boxes — a no-op in the block flow (the converter
      # reports it). The explicit `css_margin` argument (the HTML
      # declaration vocabulary) wins over the class-chain keys.
      mar_top = css_margin.try(&.top) ||
                margin_len(size_vars, "margin.top", :y) ||
                margin_len(size_vars, "margin", :y) || 0.0
      mar_bottom = css_margin.try(&.bottom) ||
                   margin_len(size_vars, "margin.bottom", :y) ||
                   margin_len(size_vars, "margin", :y) || 0.0
      ml_margin = css_margin.try(&.left) ||
                  margin_len(size_vars, "margin.left", :x) ||
                  margin_len(size_vars, "margin", :x) || 0.0
      mar_right = css_margin.try(&.right) ||
                  margin_len(size_vars, "margin.right", :x) ||
                  margin_len(size_vars, "margin", :x) || 0.0
      # CSS `margin.top`: the box (chrome and all) moves DOWN by the
      # margin — the space above reserved in the flow, outside the
      # painted rect, unlike padding — through the flow-gap mechanism
      # (#reserve_flow_margin / #apply_flow_gap below): the margin
      # COLLAPSES with the previous sibling's trailing margin (CSS
      # `max`, not a sum with the default item_spacing gap). Up-flowing
      # regions skip it.
      # CSS `position` (see #box_positioning): `absolute`/`fixed` take
      # the box out of the flow entirely (#placed_box); `relative`
      # shifts the in-flow rect (the `rel` offset threaded through the
      # child-rect sites below, space still reserved — siblings never
      # move). Values come from the explicit arguments over the box's
      # class chain, so `ui.box(style_class: "hud")` positions straight
      # from an ECSS `.hud { position: fixed; top: 10 }` rule — and
      # `ui.div` forwards the inline `style:` spellings the same way.
      positioning = box_positioning(style_class, position, top, right,
        bottom, left, z)
      if positioning.is_a?(BoxPlacement)
        # CSS: an out-of-flow box's percentage extents resolve against
        # the CONTAINING BLOCK (the positioned ancestor's box, else the
        # initial containing block) — not the ambient flow region,
        # whose height here is the unbounded flow remainder (a
        # `height: 50%` fixed box would read half of 1e6). px/rem keep
        # the values resolved above.
        pcb = positioning.containing
        w_base = Rect.from_min_size(@max_rect.min,
          Vec2.new(pcb.width, @max_rect.height))
        h_base = Rect.from_min_size(@max_rect.min,
          Vec2.new(@max_rect.width, pcb.height))
        definite_w = box_extent(width, :x, w_base, font_size, font_family) ||
                     size_vars.length_px_in?("width", w_base, @ctx, :x)
        definite_h = box_extent(height, :y, h_base, font_size, font_family) ||
                     size_vars.length_px_in?("height", h_base, @ctx, :y)
        return placed_box(positioning, direction, wrap, style_class,
          flat_fill, grad, stroke, sides, rounding, corners,
          Vec2.new({ml, mr}.max, {mt, mb}.max),
          eff_width, shadow, stroke_style: stroke_style,
          definite_w: definite_w, definite_h: definite_h,
          capsule_rounding: capsule_rounding, bg_image: bg_image,
          # CSS 10.1: the padding box (the border edge spanning the
          # padding + the content) — the containing block for the
          # box's absolutely positioned descendants
          cb_pad: Vec2.new(cb_pad_x, cb_pad_y),
          cb_border: Vec2.new(cb_border_x, cb_border_y),
          cb_margin: Vec2.new(ml_margin, mar_top),
          cb_margin_end: Vec2.new(mar_right, mar_bottom),
          # CSS static position (the auto offsets): the box sits where
          # its flow slot WOULD be — the previous sibling's trailing
          # margin still applies (the pending gap the flow branch
          # consumes via #apply_flow_gap; an out-of-flow box skips
          # that, so the offset rides along explicitly)
          static_dy: static_position_dy(mar_top), &block)
      end
      # CSS `margin` flow participation (see #reserve_flow_margin): the
      # leading side reserves the gap (collapsed with the previous
      # sibling's trailing margin), the trailing side is recorded for
      # the NEXT sibling at the tail below. In a HORIZONTAL parent the
      # left/right sides keep their historical spell — the `margin.left`
      # rel-shift below, `margin.right` the inline advance — so only the
      # trailing `margin.right` rides the flow state there. Out-of-flow
      # boxes (the return above) never touch the flow.
      if @layout.horizontal?
        reserve_flow_margin(StyleBox.new(0.0, mar_right, 0.0, 0.0)) if mar_right != 0.0
      else
        # CSS parent-first-child top margin collapse (see
        # `first_margin_top`): with no top padding/border (`mt == 0`
        # — the inset already folds the top border in), the box's
        # own margin-top collapses with the first block child's —
        # the collapsed margin rides entirely outside the border
        # box, nothing applies inside (the child Ui's
        # #margin_absorb below deducts the same value). No
        # collapsible first child → the box's own margin stands
        # alone (a NEGATIVE one must survive the old `.max` with
        # the implicit 0 — `margin-top: -10px` lifted the box up).
        eff_top = mt == 0.0 && first_margin_top ?
                    margin_collapse_pair(mar_top, first_margin_top) : mar_top
        if eff_top != 0.0 || mar_bottom != 0.0
          reserve_flow_margin(StyleBox.new(eff_top, mar_right, mar_bottom,
            ml_margin))
        end
        # CSS 10.3.3 (block-level, non-replaced, normal flow): a box
        # with a DEFINITE width leaves free space in its containing
        # block — the auto side margins split it (both auto → equal
        # halves, the `margin: 0 auto` centering; one auto → the whole
        # remainder, the `margin-left: auto` right-align). width:auto
        # keeps the auto margins at 0 — the free space belongs to the
        # width (the region computation below). Over-constrained
        # (negative remainder) → no shift, like the browser treating
        # the opposite-side auto as 0. Applied AFTER the flow-margin
        # reserve above: the split shifts THIS box's slot, siblings
        # stay untouched.
        if definite_w && (margin_left_auto || margin_right_auto)
          avail = {@max_rect.width - definite_w - ml - mr - ml_margin -
                   mar_right, 0.0}.max
          if margin_left_auto && margin_right_auto
            ml_margin += avail / 2.0
          elsif margin_left_auto
            ml_margin += avail
          else
            mar_right += avail
          end
        end
      end
      # CSS `direction: rtl` — this box's flow children resolve their
      # out-of-flow static position from the RIGHT edge (CSS 10.3.7).
      rtl = css_direction.try(&.strip.downcase) == "rtl"
      apply_flow_gap
      # CSS `position: sticky` (see #sticky_shift): the box keeps its
      # flow slot — space reserved, siblings never move — while the
      # painted/hit rect rides a scroll-viewport shift, the same
      # mechanism `relative` uses below. The bottom-sticky shift needs
      # the box's natural height, which exists only after the content
      # runs — last frame's measured size under a stable id (the
      # settle scheme; the first frame renders unshifted). The id is
      # minted here, before the child Ui, so the frame-to-frame
      # sequence stays deterministic.
      sticky_id : Id? = nil
      if positioning.is_a?(StickySpec)
        sticky_id = next_widget_id
        rel = sticky_shift(positioning, sticky_id)
      else
        rel = positioning || Vec2.zero
      end
      # A CSS `margin.left` rides the relative shift: the box moves
      # sideways (negative pulls it left of the slot — the
      # indeterminate bar slides out of its track) while the flow
      # keeps reserving the original slot, siblings never move.
      rel = rel + Vec2.new(ml_margin, 0.0) if ml_margin != 0.0
      # CSS `box-shadow`: explicit argument over the box's class chain
      # (the same resolve as `width`/`height` below — a `shadow.color`
      # rule on the box's class works without Crystal-side plumbing).
      sh = shadow || size_vars.shadow?
      # CSS `z-index` for FLOW boxes: a paint-order lift into a higher
      # painter layer — no layout change, the commands just draw after
      # their siblings'. A transformed box escaping its slot needs this
      # to paint OVER later content, like a browser's transformed
      # stacking context (`position: absolute/fixed` boxes have always
      # had their `z` — see #box_positioning). The lift covers the
      # chrome slots too, so the whole box rides the layer. The CSS
      # number shifts by one (n → n + 1): negative z paints BELOW the
      # ambient content layer (1 in a document — the canvas background
      # owns layer 0), 0 stays the ambient level.
      lift = z || size_vars.f64?("z").try(&.round.to_i)
      prev_layer = painter.layer
      lifted_base : Int64? = nil
      if lift
        # The z-index:auto/0 band (`DOC_BASE_Z + 2` — the html layer's
        # marker) nests past the enclosing positioned unit's slot by
        # THREE bands: a positioned child must paint above the unit's
        # own float (+1) and inline (+2) interior bands — CSS App E
        # paints the unit's static/float/inline interior at the unit's
        # slot, positioned children one slot past all of it
        # (abspos-overflow-011: the absolute sibling's white bg over
        # the static sibling's scrolled inline text). Positioned
        # SIBLINGS share one slot — tree order decides between them
        # (background-intrinsic-001: the red test tile, then the green
        # control over it). The base is the enclosing unit's slot
        # (`unit_slot`), NOT the walk-moment painter layer — an
        # inline-band flush lifts the latter temporarily, and a
        # blockified absolute placed inside it must not inherit the
        # band (absolute-replaced-height-007). Inside an EXPLICIT-z
        # unit (a real stacking context) and for explicit values
        # generally, the document-absolute mapping stands (CSS:
        # relative to the nearest REAL stacking context; the zindex/*
        # corpus hangs on it).
        base =
          if lift == DOC_PAINT_BASE_Z + 2 && !@unit_explicit
            {lift.to_i64 + 1, @unit_slot.to_i64 + 3}.max
          else
            lift.to_i64 + 1
          end
        painter.layer = base.clamp(Int32::MIN, Int32::MAX).to_i32
        lifted_base = base
      end
      # Outset paints UNDER the fill, inset OVER it (CSS); both stay
      # under the contents — slots reserved before/after the chrome
      # one, back-patched once `outer` exists (the #frame trick).
      sh_under = sh.try { |s| painter.add_noop unless s.inset? }
      bg_index = painter.add_noop
      # The CSS `background-image` layer slot: over the color fill,
      # under the contents — same reserve-now/patch-after-`outer`
      # trick as the chrome slots.
      bgi_index = bg_image && bg_image.texture != 0 ? painter.add_noop : nil
      sh_over = sh.try { |s| painter.add_noop if s.inset? }
      # CSS `::before` / `::after` pseudo-elements (see
      # #paint_pseudo_element): synthetic chrome boxes from the class
      # chain's pseudo state layers — `::before` under the contents,
      # `::after` over them (the switch knob, the selected thumb's
      # overlay). Geometry resolves against `outer`, so the slots are
      # reserved up front and back-patched later.
      # Rounded-clip bracket (see Painter#clip_apply): everything the
      # subtree paints is re-clipped to the box's ROUNDED outer rect
      # once it exists — scrolled/nested content cannot bleed past the
      # curved corners. Taken after the chrome slot so the background
      # itself (which paints the shape) is not re-clipped, but BEFORE
      # the `::before` slot: the pseudo element has no rounding of its
      # own (`.thumb.sel::before { inset: 0 }` is a square), and CSS
      # `overflow: hidden` + border-radius clips it to the owner's
      # shape — without the bracket the selected thumb's veil paints
      # square corners over the rounded tile. The bracket owner: a
      # static box says so right away (an absolute descendant escapes
      # it, Painter#abspos_exempt); a relative/sticky one mints its id
      # later and names itself then (clip_mark_owner below).
      clip_from = painter.clip_mark(positioning ? Painter::CLIP_OWNER_UNKNOWN : 0_u64)
      pseudo_paths = style_chain_paths(style_class)
      pseudo_before = pseudo_element_vars(pseudo_paths, "before")
      before_index = pseudo_before ? painter.add_noop : nil
      pseudo_after = pseudo_element_vars(pseudo_paths, "after")
      row = direction == :row

      # A column box inline in a HORIZONTAL row participates in the
      # row's line wrap (#wrap_x) like any widget: a box cannot know its
      # natural width before its content runs, so the break decision
      # uses the width measured last frame
      # (Memory#inline_box_widths, refreshed in the tail below) — when
      # it does not fit the remainder but fits a fresh line, break the
      # line BEFORE laying the content out (the same break as the wrap
      # branch of #allocate_space / #end_line).
      inline_row = @layout.horizontal? && !row
      inline_id : Id? = nil
      if inline_row
        inline_id = next_widget_id
        if (nat = @ctx.memory.inline_box_widths[inline_id]?)
          # LAYOUT_EPSILON: same coordinate dust as #allocate_space —
          # a box that exactly fills the remainder must not break the
          # line (see the wrap branch there).
          remaining = @max_rect.right - @cursor.x
          if @wrap_x && @cursor.x > @max_rect.min.x &&
             nat > remaining + LAYOUT_EPSILON &&
             nat <= @max_rect.width + style.spacing.item_spacing.x
            step = @row_h + flow_spacing.y
            @cursor = Pos2.new(@max_rect.min.x,
              @cursor.y + (@cross_up ? -step : step))
            @row_h = 0.0
          end
        end
      end
      Egui.finite_guard("Ui#box: max_rect", @max_rect.size, @max_rect) if Egui.strict_math?
      w = if inline_row
        # Measure against the FULL line width — the same rule a
        # wrap-capable label wraps by (its `wrap_base`, see Label#ui):
        # a sliver-bounded region would word-break the content and the
        # cache below would record the BROKEN width as "natural",
        # freezing the box out of the wrap decision (the wrapping-row
        # regression: a chip that did not fit stayed a squeezed
        # multi-line column forever). Content that fits the remainder
        # renders identically — only the wrap bound widens.
        {@max_rect.width - ml - mr - ml_margin, 0.0}.max
      else
        # The CSS containing block for this box's children: the region
        # minus the box's own chrome (padding/border insets `ml`/`mr`)
        # and its own flow margins on BOTH sides (`margin.left` shifts
        # the content origin, `margin.right` narrows the content — CSS
        # 10.3.3: width auto = containing block − margins)
        {@max_rect.right - @cursor.x - ml - mr - ml_margin - mar_right,
         0.0}.max
      end
      # CSS `width`/`height` — definite_w/definite_h are resolved above,
      # before the out-of-flow branch (see there); here a definite
      # extent replaces the flow remainder / content-driven 1e6 region.
      # `%` resolves against this Ui's region (the flow containing
      # block); `height` is what makes a column flex container's main
      # axis definite (see Flex).
      # A definite width also stops the block stretch below (CSS: an
      # explicit `width` overrides `width: auto` = 100% of containing
      # block).
      w = definite_w || w
      # CSS `aspect-ratio: W/H` (ecss key `aspect_ratio`, a plain
      # number): the known definite axis implies the other one — a
      # gallery thumb with `width: 100%` + `aspect-ratio: 1/1` is a
      # square without spelling `height` out. With NEITHER axis
      # definite, a stretched block's `width: auto` fills its
      # containing block (the flow region — or a grid/flex cell slot,
      # which #flex_cell declares a definite extent), so the region
      # width carries the transfer: a CSS grid thumb with no width at
      # all renders square. Measure cells (shrink-to-fit) and inline
      # rows keep the natural size.
      if (ar = size_vars.f64?("aspect_ratio")) && ar > 0.0
        if definite_w && !definite_h
          definite_h = definite_w / ar
        elsif definite_h && !definite_w
          definite_w = definite_h * ar
        elsif !definite_w && !definite_h && !@flex_item_measure &&
              !inline_row && @max_rect.width > 0.01 && @max_rect.width < 1e5
          definite_w = @max_rect.width
          definite_h = definite_w / ar
        end
      end
      # A flex item's grown/stretched cell: the slot is the definite
      # extent (see #flex_cell) — a nested flex gets a bounded main
      # axis, so justify-content centers from the first frame. Slots
      # never shrink below the natural size, so this can only bound
      # the 1e6 region from above, never squeeze content.
      h = definite_h ||
          (flex_cell && !@layout.bottom_up? ?
            {@max_rect.bottom - @cursor.y - mt - mb, 0.0}.max : 1e6)
      # Пул-выдача (m2-gc): Ui#box создаёт контентный регион на каждый
      # вызов — ~600 Б мусора на бокс на кадр (самый частый контейнер
      # exml/html). Тот же контракт, что и #pooled_child_ui: reset +
      # adopt_child, релиз в ensure в конце метода (min_rect/unit_slot
      # читаются ДО release).
      pool = @ctx.ui_pool
      child =
        if @layout.bottom_up?
          if row
            # Up flow: the row hugs the flow line from ABOVE (#horizontal)
            row_ui = pool.get
            row_ui.reset(@ctx, next_widget_id, Rect.new(
              Pos2.new(@cursor.x + ml + rel.x, @max_rect.min.y + rel.y),
              Pos2.new(@cursor.x + ml + w, @cursor.y - mt)),
              Layout.left_to_right)
            adopt_child(row_ui)
            row_ui.cross_up = true
            row_ui.cursor = Pos2.new(@cursor.x + ml + rel.x, @cursor.y - mt + rel.y)
            row_ui
          else
            c = pool.get
            c.reset(@ctx, next_widget_id, Rect.new(
              Pos2.new(@cursor.x + ml + rel.x, @cursor.y - mt - 1e6 + rel.y),
              Pos2.new(@cursor.x + ml + w, @cursor.y - mt)), Layout.bottom_up)
            adopt_child(c)
            c
          end
        else
          # A row inside a HORIZONTAL parent is a line-break block
          # (#horizontal): start on a fresh full-width line below.
          origin = if row && @layout.horizontal?
            Pos2.new(@max_rect.min.x,
              @cursor.y + @row_h + style.spacing.item_spacing.y)
          else
            @cursor
          end
          c = pool.get
          c.reset(@ctx, inline_id || next_widget_id,
            Rect.from_min_size(origin + Vec2.new(ml, mt) + rel,
              Vec2.new(w, h)),
            row ? Layout.left_to_right
              : (@layout.bottom_up? ? Layout.bottom_up : Layout.top_down))
          adopt_child(c)
          # The hug sizes by the children's MARGIN boxes (CSS 10.3.5):
          # the flow tail must not un-shift a child's `margin.left`
          # out of this box's extent (see the flow tail's shrink_ctx).
          c.shrink_ctx = true if inline_row
          c
        end
      begin
        # The lifted slot is this box's unit for its descendants (see
        # the lift above): explicit z opens a REAL stacking context,
        # the z-auto band does not.
        if (lb = lifted_base)
          child.unit_slot = lb.clamp(Int32::MIN, Int32::MAX).to_i32
          child.unit_explicit = !lift.nil? &&
                                lift.not_nil! > DOC_PAINT_BASE_Z + 2
        end
        # CSS parent-first-child margin collapse: with no top padding/
        # border in the way, the box's own top margin collapses with
        # the first child's leading margin (see #margin_absorb, and
        # `first_margin_top` above — the collapse may lift the box's
        # own margin to the child's)
        eff_top = mt == 0.0 ? {mar_top, first_margin_top || 0.0}.max : mar_top
        if absorb_child_margin && mt == 0.0 && eff_top > 0.0
          child.margin_absorb = eff_top
        end
        # CSS `direction: rtl` (see the `rtl` flag above)
        child.rtl_static = true if rtl

      # A `relative`/`sticky` box is the containing block for its
      # `absolute` descendants (CSS: sticky is a positioned value too).
      # The box's final rect exists only after the
      # children run, so the block rides the same settle scheme as
      # the out-of-flow branch: last frame's measured size under a
      # stable id (#box_pos_id); the width comes from the definite
      # flow region. `positioning` non-nil ⇒ relative or sticky here
      # (the absolute/fixed cases returned into #placed_box already).
      box_pos_id : Id? = nil
      if positioning
        box_pos_id = next_widget_id
        # The settle scheme (last frame's measured height) — except a
        # DEFINITE CSS `height` is known right away: the containing
        # block is correct on the FIRST frame (a headless reftest
        # renders a page once, and an absolute child of a
        # definite-height relative parent must not wait for settle).
        last_h = definite_h ? definite_h + mt + mb
          : (@ctx.memory.layer_sizes[box_pos_id]?.try(&.y) ||
             Overlay::ESTIMATE.y)
        child.pos_context = Rect.from_min_size(child.max_rect.min - Vec2.new(ml, mt),
          Vec2.new(child.max_rect.width + ml + mr, last_h))
        # the box joins the positioned-ancestor chain of its subtree and
        # names itself the owner of the clip bracket opened above — an
        # absolute child is clipped by it, an absolute grand-child whose
        # containing block lies above is not (#pos_chain_includes?)
        child.pos_own_id = box_pos_id
        painter.clip_mark_owner(clip_from[0], box_pos_id.value)
        @ctx.memory.use_id(box_pos_id)
      end

      # CSS `transform` (see Egui::CssTransform): the whole subtree —
      # children and the back-patched chrome — paints through a painter
      # affine bracket, PAINT-ONLY like the appear transitions below
      # (layout, clip rects and hit-testing stay in place). The box's
      # rect exists only after the children ran, so percentage
      # translations and `transform-origin` resolve at the pop; the
      # `transition.transform` lerp (Ui#css_transform_pop) rides the
      # same deferred slot. `size_vars` (the keyframe-merged bag): a
      # @keyframes track overlaying `transform` (rotate/translate)
      # replaces the static rule value here, frame by frame.
      tf = css_transform_of(style_class, transform, transform_origin,
        size_vars)
      # CSS `opacity` (0..1): paint-only alpha on the whole subtree —
      # the same transform bracket the appear transitions ride, with
      # identity geometry (`.thumb svg { opacity: .55 }`).
      box_opacity = size_vars.f64?("opacity")
      box_opacity = nil if box_opacity && box_opacity >= 1.0
      painter.push_transform(nil, 1.0, 1.0, 0.0, 0.0, box_opacity) if box_opacity
      # CSS `overflow` (`visible`/`hidden`): explicit argument over the
      # box's class chain. Controls the own-bracket skip below.
      ovf = overflow
      if ovf.nil? && (v = size_vars.str?("overflow"))
        ovf = :visible if v == "visible"
        ovf = :hidden if v == "hidden"
      end
      painter.push_affine(nil, Affine2.identity) if tf
      # CSS visible overflow on a DEFINITE-height box (10.6.7): the
      # extent is the declared height, but the CONTENT still lays out
      # at its natural height and paints below the box — the children
      # region must not clamp to the definite `h` (a clamped label
      # rect centers its galley on a zero-height cell and reads half a
      # line too high; background-root-023). `overflow: hidden` keeps
      # the clamp + clip bracket.
      child.v_overflow = true if definite_h && ovf != :hidden
      # Appear transition (plans/NATIVE_HTML_DEMO.md §3.2): the whole
      # subtree — children and the back-patched chrome — paints through
      # a painter transform while the run plays. The box's rect (the
      # pivot) exists only after the children have run, so the frame is
      # pushed with a deferred pivot and popped with `outer`'s center.
      xf = appear_transform(child, style_class, appear, appear_delay)
      painter.push_transform(nil, xf[:sx], xf[:sy], xf[:dx], xf[:dy],
        xf[:opacity]) if xf
      outer_rect : Rect? = nil
      # CSS `.tile:hover .tile-name`: a box whose class carries a
      # `:hover` state rule senses the pointer over its final rect and
      # gates the `:hover` state layer of everything in its subtree.
      # The rect exists only after the children run, so the verdict is
      # written into Memory's NEXT-frame map (the #interaction_state
      # previous-geometry pattern) while the id rides the child Ui for
      # the descendants' state resolution (Widget#vars_for).
      hover_sense_id : Id? = nil
      if (hsc = style_class) && !@ctx.pointer_coarse? &&
         @ctx.stylesheet.state_vars(hsc, "hover")
        hover_sense_id = child.id
        ids = child.scope_hover_ids.dup
        ids << hover_sense_id
        child.scope_hover_ids = ids
      end
      begin
        if row
          child.wrap_x = wrap
          # Assume something interactive on a row so short widgets share
          # a common center line (#horizontal's seeding).
          child.seed_row_height(style.spacing.interact_size.y)
        end
        if (sc = style_class)
          # m2-gc: без кложуры — см. #push_style_scope (замыкание
          # `{ |c| yield c }` тащило весь живой фрейм #box в heap-env).
          scope_prev = child.push_style_scope(sc)
          begin
            yield child
          ensure
            child.pop_style_scope(scope_prev)
          end
        else
          yield child
        end
        # `::after` paints OVER the contents — its slot goes at the
        # painter's END (after everything the subtree painted).
        after_index = pseudo_after ? painter.add_noop : nil

        outer = Rect.new(child.min_rect.min - Vec2.new(ml, mt),
          child.min_rect.max + Vec2.new(mr, mb))
        # A DEFINITE size beats shrink-to-fit content (an EMPTY inline
        # box must still occupy width: 44 — CSS): enforce the explicit
        # extents BEFORE the band bookkeeping below — the row-height
        # tracker, the natural-width cache and the cursor advance must
        # all see the final size, or the neighbors collide with the
        # (painted) box.
        if definite_w || definite_h
          # A DEFINITE size fixes the extent outright — CSS: the border
          # box starts at the (margin-)shifted slot and is EXACTLY
          # width/height + own insets; content that overflows or a
          # margin-shifted child never resizes or drags a definite box
          # (the indeterminate bar's -42%..100% margin slide rides on
          # exactly this: the track stays 132 wide and clips the bar
          # through `overflow: hidden`, which applies the bracket
          # against THIS rect). Overflowing content still paints —
          # past the rect, CSS `overflow: visible` semantics — the
          # clip bracket catches it only when the rule says hidden.
          # A definite size still beats shrink-to-fit content (an
          # EMPTY inline box occupies width: 44 — CSS), so the band
          # bookkeeping below sees the final size either way.
          anchor = Pos2.new(@cursor.x + rel.x, @cursor.y + rel.y)
          if definite_w
            outer = Rect.from_min_size(
              Pos2.new({outer.min.x, anchor.x}.max, outer.min.y),
              Vec2.new(definite_w + ml + mr, outer.height))
          end
          if definite_h
            # Inside a scroll region (`@v_overflow` — CSS overflow-y
            # content) a definite height acts as its MINIMUM: the box
            # must still cover children that overflow it, or the
            # scroller's extent never sees them and the overflow below
            # the fold becomes unreachable (CSS: the scrollable
            # overflow region includes overflowing descendants). In a
            # bounded region the definite size fixes the extent
            # outright — the behavior below.
            h = {@v_overflow ? outer.height : 0.0,
                 definite_h + mt + mb}.max
            outer = Rect.from_min_size(
              Pos2.new(outer.min.x, {outer.min.y, anchor.y}.max),
              Vec2.new(outer.width, h))
          end
        end
        if flex_cell && !@layout.bottom_up? && !inline_row
          # The grown/stretched slot IS the box's extent (CSS): stretch
          # the outer rect to the cell's content region so chrome (and
          # the flex content's main axis) fills the slot.
          outer = outer.union(child.max_rect)
        end
        # The flow rect — what the parent's bookkeeping sees. Equals the
        # painted rect until the else branch below un-shifts a CSS
        # `margin.left` (see there).
        flow_rect = outer
        if inline_row
          # Inline shrink-to-fit: instead of the block fill (expanding
          # to max_rect's right edge — a vertical-flow contract, kept in
          # the else branch) the box hugs its content and flows along
          # the line like any row widget, with the same band
          # bookkeeping as #allocate_space's horizontal branch (row
          # height tracker, full-band min_rect, cursor pinned at the far
          # edge).
          cid = inline_id.not_nil!
          # Natural-width cache refresh: the region above is the FULL
          # line width, so the measurement is the box's natural width
          # (a box wider than a whole line measured its wrapped extent
          # — it never fits a fresh line, and the break guard leaves
          # it on the current line, wrapped, like any oversized
          # widget).
          @ctx.memory.inline_box_widths[cid] = outer.width
          @row_h = {@row_h, outer.height}.max
          max_x = {@cursor.x + outer.width, @max_rect.right}.min
          if @cross_up
            frame_top = @v_overflow ? @cursor.y - @row_h
                                    : {@cursor.y - @row_h, @max_rect.min.y}.max
            @min_rect = @min_rect.union(
              Rect.new(Pos2.new(@cursor.x, {frame_top, @cursor.y}.min),
                Pos2.new(max_x, @cursor.y)))
          else
            frame_bottom = @v_overflow ? @cursor.y + @row_h
                                       : {@cursor.y + @row_h, @max_rect.bottom}.min
            @min_rect = @min_rect.union(
              Rect.new(@cursor, Pos2.new(max_x, {frame_bottom, @cursor.y}.max)))
          end
          @cursor = Pos2.new(
            {@cursor.x + outer.width + flow_spacing.x,
             @max_rect.right}.min, @cursor.y)
          # CSS `margin` flow tail (see #record_flow_trailing): the
          # trailing `margin.right` feeds the next inline sibling's gap.
          record_flow_trailing
        else
          # `relative` shifts the flow slot (`rel`): the clamp keeps a
          # plain box from starting left/up of its slot, so it must
          # compare against the SHIFTED slot, not the raw cursor —
          # otherwise the clamp eats the shift. The stretch to
          # @max_rect.right is the CSS `width: auto` block fill; a
          # definite width (explicit argument or class rule) opts out,
          # and so does a flex item's measure cell (see
          # #flex_item_measure — items shrink-to-fit).
          slot = Pos2.new(@cursor.x + rel.x, @cursor.y + rel.y)
          stretch = !definite_w && !@flex_item_measure
          # The auto-width block fill ends at the region's right minus
          # this box's own `margin.right` (CSS 10.3.3 — width auto =
          # containing block − margins; see the child-region width
          # above, the same contract for the box itself).
          fill_right = @max_rect.right - (stretch ? mar_right : 0.0)
          outer = Rect.new(
            Pos2.new({outer.min.x, slot.x}.min, {outer.min.y, slot.y}.min),
            Pos2.new(stretch ? {outer.max.x, fill_right}.max : outer.max.x,
              outer.max.y))
          # A CSS `margin.left` shift stays paint-only for the ANCESTORS
          # too: the flow reserves the ORIGINAL slot, so the parent's
          # bookkeeping (@min_rect → the parent's cover) and the cursor
          # advance below see the box's margin box — the border rect
          # with the left-margin shift undone — never the shifted
          # rect. Otherwise the indeterminate bar's -42%..100% margin
          # slide widens its auto-width track and every ancestor above
          # it (only a definite-width track + `overflow: hidden` was
          # safe before). The stretch fill edge (the region's right)
          # was never shifted, so only the definite/hugged max side
          # un-shifts.
          #
          # EXCEPT inside a shrink-to-fit context (the inline_row hug —
          # an inline-block column): CSS 10.3.5 sizes the hug by the
          # widest child MARGIN box, so the shift rides the extent —
          # without it an indented child (`margin-left: 3.25em`) hugs
          # 3.25em too narrow and the following inline siblings overlap
          # (the c414-flt-fit-003-ref corpus).
          if ml_margin != 0.0 && !@shrink_ctx
            flow_rect = Rect.new(
              Pos2.new({outer.min.x - ml_margin, slot.x - ml_margin}.min,
                outer.min.y),
              Pos2.new(stretch ? {outer.max.x, @max_rect.right}.max
                                : outer.max.x - ml_margin,
                outer.max.y))
          end
          # The flow sees the MARGIN box (flow_rect — outer with the
          # margin.left shift undone), never the shifted border rect:
          # unioning `outer` here let the indeterminate bar's animated
          # margin slide widen the parent's cover — the auto-width
          # track and every ancestor above it grew with the segment.
          min_rect_before = @min_rect
          min_rect = @min_rect.union(flow_rect)
          # `position: sticky`: the painted rect rides the scroll
          # shift, but the FLOW slot the box reserves is the NATURAL
          # one (the cursor position, shift undone). A plain column
          # reports that slot through the cursor advance below, but a
          # FLEX container sizes its content extent from this Ui's
          # min_rect (Flex pass 2 unions cell.min_rect — it never sees
          # the cell's cursor), so a bottom-sticky footer shifted up
          # into the viewport stopped extending the scroll content at
          # its slot's TOP: the scroller could never reach the slot,
          # the bar never settled after the content, and the last
          # rows stayed hidden behind it. Union the natural slot —
          # the scroll height always includes the reserved space.
          if sticky_id
            min_rect = min_rect.union(
              Rect.from_min_size(@cursor, flow_rect.size))
          end
          if row && @layout.horizontal?
            # A line-break row OWNS its line (the origin above broke to
            # a fresh one): the flow must continue BELOW the row —
            # #end_line semantics. A plain horizontal advance marches
            # the cursor right of a full-width block, and the next
            # line's break (row_h already reset) lands ON this row —
            # the second showcase row used to pile up exactly so.
            @cursor = @cross_up ?
              Pos2.new(@max_rect.min.x,
                outer.min.y - style.spacing.item_spacing.y) :
              Pos2.new(@max_rect.min.x,
                outer.max.y + style.spacing.item_spacing.y)
          else
            # `flow_gap` (the CSS document flow): block siblings stack
            # CONTIGUOUSLY — vertical space comes from margins only,
            # never the UI item spacing (nil = the historical gap).
            gap = flow_gap.nil? ?
              style.spacing.item_spacing :
              Vec2.new(style.spacing.item_spacing.x, flow_gap.not_nil!)
            @cursor = @layout.advance(@cursor, flow_rect.size, gap)
            # CSS `margin.bottom`: space below the box, outside the
            # painted rect — but not ADDED here (the historical sum
            # with the default gap): the trailing margin is recorded
            # for the NEXT sibling's gap correction
            # (#record_flow_trailing), so adjacent margins collapse
            # (CSS `max`), never stack.
            # A SELF-COLLAPSING box (zero outer height — no content,
            # no padding/border chrome) has adjoining top and bottom
            # margins: they all collapse into ONE (CSS 8.3.1) — the
            # leading gap this box consumed at its start rolls back
            # and the merged margin rides the next sibling's gap, so
            # `<div class=empty style="margin: 30 0 40">` between
            # blocks yields one 40px gap, not 70.
            pend = @flow_pending
            if !@layout.horizontal? && !@layout.bottom_up? &&
               flow_rect.height <= 0.0 && pend &&
               ((pend.top || 0.0) != 0.0 || (pend.bottom || 0.0) != 0.0)
              @cursor = Pos2.new(@cursor.x, @cursor.y - @flow_gap_applied)
              @flow_pending = nil
              merged = {(pend.top || 0.0), (pend.bottom || 0.0),
                        (@flow_gap_prev || 0.0)}.max
              @flow_prev_v = merged > 0.0 ? merged : nil
              @flow_started = true
              # the zero box leaves no cover either — the parent's
              # height can't grow over the (rolled back) gap space
              min_rect = min_rect_before
            else
              record_flow_trailing
            end
            # The last in-flow child's bottom margin collapses with
            # this box's own bottom margin (CSS 8.3.1 — adjoining
            # across a padding-less, border-less, auto-height bottom
            # edge): merge the child region's leftover trailing margin
            # into the record the NEXT sibling of this box reads.
            # With bottom chrome (padding or border) the bottom edge is
            # NOT adjoining, so nothing collapses: the child's margin
            # stands INSIDE the box and an auto-height box grows by it
            # (the border box encloses the child's margin box), and the
            # flow continues below the grown box.
            if (tail = child.try(&.flow_tail_margin)) && !definite_h &&
               !@layout.horizontal?
              if mb == 0.0
                @flow_prev_v = {(@flow_prev_v || 0.0), tail}.max
                @flow_started = true
              elsif tail > 0.0
                outer = Rect.new(outer.min,
                  Pos2.new(outer.max.x, outer.max.y + tail))
                flow_rect = Rect.new(flow_rect.min,
                  Pos2.new(flow_rect.max.x, flow_rect.max.y + tail))
                min_rect = min_rect.union(flow_rect)
                @cursor = @layout.advance(@cursor, Vec2.new(0.0, tail), Vec2.zero)
              end
            end
          end
          @min_rect = min_rect
        end
        @row_h = 0.0 if row && @layout.horizontal?
        # The relative box's measured size feeds next frame's
        # containing block (the settle scheme above). The flow rect —
        # not the margin-shifted painted one — so an animated
        # `margin.left` cannot oscillate the containing block. The
        # sticky box's measured size feeds next frame's sticky shift
        # (see #sticky_shift) — the NATURAL extent (shift undone): the
        # flow rect is the un-shifted slot's size either way.
        @ctx.memory.layer_sizes[box_pos_id] = flow_rect.size if box_pos_id
        @ctx.memory.layer_sizes[sticky_id] = flow_rect.size if sticky_id

        if capsule_rounding
          # `border-radius: capsule` against the box's own final rect
          # (resolved here, not against the ambient region — see the
          # resolve site above)
          rounding = {outer.width, outer.height}.min / 2.0
        end
        if painted
          painter.set(bg_index,
            RectCmd.new(painter.clip, outer, rounding, flat_fill, stroke,
              eff_width,
              nil, sides, corners,
              gradient: grad, stroke_style: stroke_style))
        end
        # The CSS `background-image` layer — over the fill, under the
        # contents (the slot was reserved before the children ran).
        # The pattern area is the padding box: the border insets it.
        if (bl = bg_image) && bl.texture != 0 && (idx = bgi_index)
          area = bg_area(outer, sides, stroke ? eff_width : 0.0)
          # `background-attachment: fixed`: the positioning area is the
          # viewport (screen), the box only clips
          base = bl.fixed ? @ctx.visible_screen : area
          tile = bl.intrinsic.try(&.tile_for(Vec2.new(base.width, base.height))) ||
                 Vec2.new(100.0, 100.0)
          painter.set(idx, ImageCmd.new(painter.clip, area,
            Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0)),
            bl.texture, Color32.new(255, 255, 255, 255),
            tile: tile, repeat: bl.repeat,
            tile_pos: Vec2.new(
              bl.ox ? bl.ox.not_nil!.resolve(self) || 0.0
                    : bl.position.x.clamp(0.0, 1.0) * (base.width - tile.x),
              bl.oy ? bl.oy.not_nil!.resolve(self) || 0.0
                    : bl.position.y.clamp(0.0, 1.0) * (base.height - tile.y)),
            tile_fixed: bl.fixed))
        end
        # The pseudo-element rects — `::before` (under contents) and
        # `::after` (over) — resolved against `outer` as the containing
        # block, absolute offsets included.
        if pseudo_before && (idx = before_index)
          paint_pseudo_element(idx.not_nil!, pseudo_before.not_nil!, outer)
        end
        if pseudo_after && (idx = after_index)
          paint_pseudo_element(idx.not_nil!, pseudo_after.not_nil!, outer)
        end
        if (s = sh)
          # The reserved slot on the right side of the fill (nil slot =
          # wrong-sided shadow was never reserved — nothing to paint).
          slot = s.inset? ? sh_over : sh_under
          painter.set(slot.not_nil!,
            ShadowCmd.new(painter.shadow_bake_clip, outer, rounding, s.blur,
              s.spread, s.offset, s.color, s.inset?))
        end
        # CSS `cursor` (HTML 1:1): a box with the class cursor —
        # `.iconbtn { cursor: pointer }` — flips the OS pointer while
        # it hovers the box, like a browser div. Buttons already do
        # this via Response#on_hover_cursor; this covers the plain-box
        # path (exml/html converts clickable divs to boxes).
        if (icon = size_vars.cursor?) &&
           (pos = @ctx.input.pointer_pos) && outer.contains?(pos)
          @ctx.set_cursor_icon(icon)
        end
        # The hover verdict of a `:hover`-ruled box (see
        # #hover_sense_id above): pointer inside the final rect (and
        # the ambient clip — a scrolled-out box is not hoverable) —
        # written for the NEXT frame's descendants.
        if (hsid = hover_sense_id)
          pos = @ctx.input.pointer_pos
          hovered = !pos.nil? && outer.contains?(pos) && @clip.contains?(pos)
          @ctx.memory.set_box_hover(hsid, hovered)
          # m2-gc, retained subtrees: записать сенс в лог захвата —
          # реплей пересчитает вердикт по транслированному ректу (сам
          # код бокса на реплее не работает).
          @ctx.note_box_sense(hsid, outer, @clip)
        end
        outer_rect = outer
      ensure
        painter.pop_transform(outer_rect.try(&.center) || @cursor) if box_opacity
        painter.pop_transform(outer_rect.try(&.center) || @cursor) if xf
        css_transform_pop(child, tf, outer_rect) if tf
      end
      # A non-zero border radius clips the subtree to the rounded
      # shape (engine-level `overflow: hidden` semantics — any nested
      # element, scroll content included, stays inside the curve).
      #
      # CSS `overflow` opts out — and a box carrying a CSS transform
      # skips its OWN bracket by default, matching the browser: the
      # transform moves the box itself, so its content must not be cut
      # by the UNtransformed rect (a scale(1.1) card would shave its
      # own edges otherwise). Ancestor brackets still apply — that is
      # exactly an `overflow: hidden` ancestor clipping the TRANSFORMED
      # position, like CSS. And only a box with VISIBLE chrome clips at
      # all: an invisible layout container (no fill/stroke, the default
      # rounding 6.0) has no rounded edge to clip against — browser
      # overflow: visible semantics for plain wrappers.
      #
      # An EXPLICIT `overflow: hidden` with a zero radius (or on an
      # unpainted box) is the CSS contract the rounded bracket does not
      # reach: the browser clips to the plain rect — so does the
      # rect-only sibling (the indeterminate bar's square track must
      # not let the bar bleed past its ends). The hidden branch of the
      # rounded gate above carries no `painted`/`tf` conditions; the
      # rect sibling mirrors that — only the curve is out of the game.
      radii = corners || CornerRadii.uniform(rounding)
      # An explicit `border-radius` (a class rule, or an argument other
      # than the historical 6.0 default) rounds an UNPAINTED box's
      # `overflow: hidden` clip too: a transparent container (the
      # two-part splitbar — the fills live on its children) clips the
      # children to the curve, exactly like a browser's `border-radius`
      # + `overflow: hidden`. Without `overflow: hidden` an unpainted
      # box still never clips (CSS `overflow: visible`), and the 6.0
      # engine default is not a CSS radius — an unpainted box carrying
      # only it keeps the plain rect clip below.
      rounding_explicit = size_vars.has_key?("rounding") || rounding != 6.0
      # CSS 11.1.1: an explicit `overflow: hidden` clips at the PADDING
      # box — the border box minus the box's own border widths (the
      # WPT ui/overflow-applies-to corpus: `XXXXX` at the exact padding
      # edge must clip flush, not keep a border-wide sliver visible).
      # The rounded-corner engine bracket (no explicit overflow) keeps
      # the border box — that is the painted curve's own edge.
      bw_l = sides ? sides.left.width : (stroke ? eff_width : 0.0)
      bw_r = sides ? sides.right.width : (stroke ? eff_width : 0.0)
      bw_t = sides ? sides.top.width : (stroke ? eff_width : 0.0)
      bw_b = sides ? sides.bottom.width : (stroke ? eff_width : 0.0)
      clip_rect = ovf == :hidden ? Rect.new(
        Pos2.new(outer_rect.not_nil!.min.x + bw_l,
          outer_rect.not_nil!.min.y + bw_t),
        Pos2.new(outer_rect.not_nil!.max.x - bw_r,
          outer_rect.not_nil!.max.y - bw_b)) : outer_rect.not_nil!
      own_clip = radii.max > 0.0 &&
                 (painted ? (ovf == :hidden ? true : tf.nil? && ovf != :visible)
                          : ovf == :hidden && rounding_explicit)
      if own_clip
        painter.clip_apply(clip_from, clip_rect, radii,
          cuts_shadows: ovf == :hidden)
      elsif ovf == :hidden
        painter.clip_apply_rect(clip_from, clip_rect)
      end
      painter.clip_release(clip_from[0])
      painter.layer = prev_layer if lift
      # The subtree's slot top raises this unit's floor (see the same
      # ratchet in #placed_box — #box propagates it up through static
      # ancestors the same way).
      @unit_slot = {@unit_slot, child.unit_slot}.max
      outer_rect.not_nil!
      ensure
        # Пул-регион (m2-gc): всё, что читалось из child выше, уже
        # прочитано — возвращаем объект в ui_pool.
        pool.release(child)
      end
    end

    # The flex-interception branch of #horizontal (see there; m2-gc —
    # env кложуры рождается здесь, только на flex-пути).
    private def horizontal_as_flex_item(f : Flex, wrap : Bool,
                                        seed : Float64?,
                                        &block : Ui ->) : Nil
      f.child { |cell| cell.horizontal(wrap: wrap, seed: seed, &block) }
    end

    # The flex-interception branch of #box (see there): `f.child`'s
    # closure re-calls #box with all the item's chrome arguments, so
    # it captures them all — the env is born HERE, on the flex path
    # only (m2-gc, see #box's comment).
    private def box_as_flex_item(f : Flex, direction : Symbol, wrap : Bool,
                                 fill : Color32 | Gradient?, stroke : Color32?,
                                 rounding : Float64, margin : Vec2?,
                                 stroke_width : Float64 | StyleBox | Nil,
                                 style_class : String?,
                                 stroke_sides : StrokeSides?,
                                 corners : CornerRadii?,
                                 stroke_style : Symbol,
                                 shadow : BoxShadowSpec?,
                                 appear : String | Symbol?,
                                 appear_delay : Float64?,
                                 transform : String | CssTransform | Affine2?,
                                 transform_origin : String?,
                                 overflow : Symbol?, position : Symbol?,
                                 top : Float64 | Int32 | String?,
                                 right : Float64 | Int32 | String?,
                                 bottom : Float64 | Int32 | String?,
                                 left : Float64 | Int32 | String?,
                                 z : Int32?,
                                 width : Float64 | Int32 | String?,
                                 height : Float64 | Int32 | String?,
                                 bg_image : BackgroundLayer?,
                                 css_margin : StyleBox?,
                                 &block : Ui ->) : Nil
      f.child do |cell|
        cell.box(direction: direction, wrap: wrap, fill: fill,
          stroke: stroke, rounding: rounding, margin: margin,
          stroke_width: stroke_width, style_class: style_class,
          stroke_sides: stroke_sides, corners: corners,
          stroke_style: stroke_style, shadow: shadow,
          appear: appear,
          appear_delay: appear_delay, transform: transform,
          transform_origin: transform_origin, overflow: overflow,
          position: position, top: top,
          right: right, bottom: bottom, left: left, z: z,
          width: width, height: height, bg_image: bg_image,
          css_margin: css_margin, &block)
      end
    end

    # Resolve and drive the box's appear transition (see AppearAnims):
    # the explicit `appear`/`appear_delay` arguments beat the cascade,
    # the cascade resolves the box's own class rule over the global
    # "*" rule (a theme-wide default). Returns the transform to paint
    # the subtree with, nil when there is nothing to play. The run is
    # keyed by the box's child-Ui id and marked used so end-frame
    # pruning keeps it while the box is emitted (a re-appearance after
    # the box was gone replays).
    # @keyframes overlay for CONTAINER boxes: widgets overlay their
    # class bags in `Widget#vars_for`, but a box resolves its class
    # chain directly (#box) — an `animation:`-declaring box class plays
    # its track over the resolved vars HERE (repaint keeps it ticking).
    # The run is keyed by a fresh widget id, minted only on the
    # animated path (plain boxes never pay a counter tick); stable
    # frame to frame because the emit order is. Resolved bags are
    # shared caches — the overlay merges into a COPY, never mutates.
    private def keyframe_box_vars(vars : StyleVars) : StyleVars
      return vars if @ctx.reduced_motion?
      spec = Keyframes::Spec.from_vars(vars)
      return vars unless spec
      track = @ctx.stylesheet.keyframe_track?(spec.name)
      return vars unless track && track.any?
      id = next_widget_id
      ev = @ctx.memory.keyframe_anims.evaluate(id, spec, @ctx.input.time)
      @ctx.request_repaint if ev.running
      return vars unless (prog = ev.progress)
      overlay = track.vars_at(prog)
      return vars if overlay.empty?
      merged = StyleVars.new
      merged.merge!(vars)
      merged.merge!(overlay)
      merged
    end

    # The merged pseudo-element vars for a box's class chain: the
    # "before"/"after" state layers of every path, nothing else (a
    # pseudo element has no base rule — every key comes from its
    # `::before`/`::after` rules). nil when the chain defines none.
    private def pseudo_element_vars(paths : Array(String),
                                    state : String) : StyleVars?
      # Fast nil (m2-gc): a fresh StyleVars (a Hash subclass) was
      # allocated on EVERY box for BOTH pseudo states — even when no
      # ::before/::after rule exists anywhere; the resolved state
      # layers are cached on the stylesheet, so probing them for
      # emptiness first (a Hash#empty? read each) skips the merge bag
      # and its Hash allocations on rule-less pages entirely.
      has_any = false
      paths.each do |path|
        unless @ctx.stylesheet.resolve_state_layer(path, state).empty?
          has_any = true
          break
        end
      end
      return nil unless has_any
      bag = StyleVars.new
      paths.each do |path|
        bag.merge!(@ctx.stylesheet.resolve_state_layer(path, state))
      end
      bag.empty? ? nil : bag
    end

    # Paint one pseudo-element box — CSS `::before`/`::after`: a
    # synthetic chrome rect absolutely positioned against `outer`
    # (the owner box = the containing block). Offsets follow CSS per
    # axis: BOTH sides set → stretch between them (`.thumb.sel::before
    # { inset: 0 }` covers the whole thumb); left/top + width/height →
    # the near-edge pin (the switch knob). `background` → fill,
    # `background-gradient` → the gradient fill (over the flat one),
    # `rounding` (incl. `capsule` = `border-radius: 50%`), `stroke`.
    # A CSS `transform` on the pseudo rule (incl. a @keyframes-
    # animated rotate — the `animation:` key sits in the same state
    # layer, the overlay runs HERE) rides the same deferred painter
    # bracket as Ui#box: the reserved slot sits below the bracket, so
    # the pop pass transforms it with the rest.
    private def paint_pseudo_element(index : Int32, vars : StyleVars,
                                      outer : Rect) : Nil
      # @keyframes: an `animation:` declared on the ::before/::after
      # rule itself overlays its track here (same shape as
      # #keyframe_box_vars — fresh ids, stable because the emit order
      # is; repaint while running keeps it ticking)
      vars = keyframe_box_vars(vars)
      bg = vars.color?("background")
      grad = vars.gradient?("background-gradient")
      stroke = vars.color?("stroke")
      return unless bg || stroke || grad
      l = vars.length_px_in?("left", outer, @ctx, :x)
      r = vars.length_px_in?("right", outer, @ctx, :x)
      t = vars.length_px_in?("top", outer, @ctx, :y)
      b = vars.length_px_in?("bottom", outer, @ctx, :y)
      w = vars.length_px_in?("width", outer, @ctx, :x)
      h = vars.length_px_in?("height", outer, @ctx, :y)
      # CSS static position: an abspos pseudo with NO offsets sits at
      # its static position — for a flex container's child that is
      # "as if it were the sole flex item" (justify/align centered in
      # the converted HTML case) → CENTER the sized rect on the owner
      # box per axis (top-left anchor otherwise). The rotating
      # HacktoberFest bar: 150x140% centered spins around the box
      # CENTER, like the browser's.
      if w && l.nil? && r.nil?
        l = (outer.width - w) / 2.0
      end
      if h && t.nil? && b.nil?
        t = (outer.height - h) / 2.0
      end
      x0 = outer.min.x + (l || 0.0)
      y0 = outer.min.y + (t || 0.0)
      x1 = r ? outer.max.x - r : x0 + (w || 0.0)
      y1 = b ? outer.max.y - b : y0 + (h || 0.0)
      return if x1 - x0 <= 0.0 || y1 - y0 <= 0.0
      rect = Rect.new(Pos2.new(x0, y0), Pos2.new(x1, y1))
      rounding = vars.rounding_px("rounding", rect, 0.0)
      css = vars["transform"]?.as?(CssTransform)
      css = nil if css.try(&.none?)
      origin = vars["transform-origin"]?.as?(TransformOrigin)
      painter.push_css_transform(css, origin) if css
      painter.set(index,
        RectCmd.new(painter.clip, rect, rounding, bg, stroke,
          stroke ? (vars.f64?("stroke_width") || 1.0) : 0.0,
          nil, nil, nil, gradient: grad))
      # percentages and the transform-origin point resolve against
      # `rect` at the pop (a css bracket is always deferred)
      painter.pop_transform(rect: rect) if css
    end

    # One `margin.*` side resolved to points for the box-model math:
    # numbers pass through, a StyleLength (`-42%`, `2rem`) resolves
    # against this Ui's region (the CSS containing block). Negative
    # values are legal — they shift, not clamp. nil = key unset.
    private def margin_len(vars : StyleVars, key : String,
                           axis : Symbol) : Float64?
      case v = vars[key]?
      when Float64     then v
      when Int32       then v.to_f64
      when StyleLength then v.resolve(self, axis)
      else nil
      end
    end

    private def appear_transform(child : Ui, style_class : String?,
                                 appear : String | Symbol?,
                                 appear_delay : Float64?) : NamedTuple(sx: Float64, sy: Float64,
                                                                        dx: Float64, dy: Float64,
                                                                        opacity: Float64)?
      return nil if @ctx.reduced_motion?
      vars : StyleVars? = nil
      if appear.nil?
        paths = ["*"] # the theme-global default, least specific
        paths << style_class if style_class
        vars = @ctx.stylesheet.resolve_chain(paths)
        name = vars.str?("appear")
      else
        name = appear.to_s
      end
      return nil if name.nil? || name == "none"
      kind = AppearAnims.kind?(name)
      return nil unless kind
      delay = appear_delay || (vars ? AppearAnims.delay_from(vars) : 0.0)
      xf = @ctx.memory.appear_anims.drive(child.id, kind, delay,
        @ctx.input.time)
      @ctx.memory.use_id(child.id)
      @ctx.request_repaint if xf
      xf
    end

    # Resolve the box's CSS `transform` source (see Egui::CssTransform):
    # the explicit `transform:`/`transform_origin:` arguments over the
    # box's class chain (`transform` / `transform-origin` /
    # `transition.transform` keys). Nil when nothing asks for one —
    # the common case costs nothing.
    private def css_transform_of(style_class : String?,
                                 transform : String | CssTransform | Affine2?,
                                 transform_origin : String?,
                                 vars : StyleVars = @ctx.stylesheet
                                   .resolve_chain(style_chain_paths(style_class)))
      css : CssTransform? =
        case t = transform
        when CssTransform then t
        when Affine2      then CssTransform.parse?(t.to_s) # matrix spelling
        when String       then CssTransform.parse?(t)
        else nil
        end
      css ||= vars["transform"]?.as?(CssTransform)
      return nil unless css
      return nil if css.none?
      origin = transform_origin.try { |s| TransformOrigin.parse?(s) } ||
                vars["transform-origin"]?.as?(TransformOrigin)
      dur_ms = vars.f64?("transition.transform") || vars.f64?("transition") || 0.0
      {css: css, origin: origin, dur_ms: dur_ms}
    end

    # Pop the box's CSS-transform bracket now that `outer_rect` exists:
    # resolve the percentage translations against the rect, lerp the
    # `transition.transform` animation towards the target (keyed by the
    # box's child-Ui id, so hover-driven retargeting never jumps), and
    # pivot at the `transform-origin` point (CSS default: center).
    private def css_transform_pop(child : Ui, tf : NamedTuple(css: CssTransform,
                                   origin: TransformOrigin?, dur_ms: Float64),
                                  outer_rect : Rect?) : Nil
      rect = outer_rect || Rect.from_min_size(@cursor, Vec2.zero)
      target = tf[:css].resolve(rect.width, rect.height)
      dur = tf[:dur_ms] / 1000.0
      xf : Affine2 = target
      animating = false
      if dur > 0.0 && !@ctx.reduced_motion?
        xf, animating = @ctx.memory.transform_anims.drive(child.id, target,
          dur, @ctx.input.time)
      end
      @ctx.memory.use_id(child.id)
      @ctx.request_repaint if animating
      pivot = tf[:origin].try(&.resolve(rect)) || rect.center
      painter.pop_transform(pivot, xf: xf)
    end

    # egui `Frame::show` — a padded, painted panel around a block of
    # contents: #box with column flow and the window padding default.
    def frame(fill : Color32? = nil, stroke : Color32? = nil,
              rounding : Float64 = 6.0, margin : Vec2? = nil,
              stroke_width : Float64 | StyleBox | Nil = nil,
              stroke_sides : StrokeSides? = nil, &block : Ui ->) : Rect
      box(:column, fill: fill, stroke: stroke, rounding: rounding,
        margin: margin || style.spacing.window_padding,
        stroke_width: stroke_width, stroke_sides: stroke_sides, &block)
    end

    # egui `ui.horizontal(|ui| …)`: a child Ui laying out left→right on
    # the rest of the current line; afterwards the parent cursor jumps
    # below the row's bounding box (like upstream's single-row shortcut).
    # Built through #child_ui so the row inherits the parent's layer and
    # clip rect — a horizontal row inside a window/scroll area must stay
    # in that layer's z-order and viewport clip.
    # egui `ui.horizontal` — a left-to-right row. WRAPS by default

    # (CSS `flex-wrap: wrap`): a widget that cannot fit the remaining
    # row width breaks onto a new line instead of collapsing at the
    # region edge — the mobile-safe default. `wrap: false` restores
    # the single-line behavior (fixed toolbars that prefer clipping).
    #
    # Inside a HORIZONTAL parent the row is a line-break block: it
    # starts on a fresh full-width line of the parent (its own width
    # is only known after the content runs — the parent's remaining
    # sliver must not cramp it) and the parent's flow continues below.
    def horizontal(wrap : Bool = true, seed : Float64? = nil,
                   tight : Bool = false, &block : Ui ->) : self
      # Flex interception (see #flex_capture): the row becomes one
      # flex item of the captured Flex. m2-gc: тело — в отдельном
      # методе (замыкание env строится компилятором до ветки — тот же
      # hoisting, что у #box; здесь env маленький, но на каждый
      # #horizontal без флексa).
      if (f = @flex_capture)
        horizontal_as_flex_item(f, wrap, seed, &block)
        return self
      end
      row_rect = if @layout.horizontal?
        Pos2.new(@max_rect.min.x,
          @cursor.y + @row_h + flow_spacing.y)
      else
        @cursor
      end
      if @layout.bottom_up?
        # Up flow: the row hugs the flow line from ABOVE — the region
        # is the remaining space above the cursor, the row's own cursor
        # starts on the line, and the row band grows upward (#cross_up)
        # so it never overlaps the widgets already rendered below.
        row = child_ui(Rect.new(
          Pos2.new(@cursor.x, @max_rect.min.y),
          Pos2.new(@max_rect.right, @cursor.y)),
          layout: Layout.left_to_right)
        row.wrap_x = wrap
        row.cross_up = true
        row.seed_row_height(seed || style.spacing.interact_size.y)
        row.cursor = Pos2.new(@cursor.x, @cursor.y)
        yield row
        @min_rect = @min_rect.union(row.min_rect)
        @cursor = Pos2.new(@max_rect.min.x,
          row.min_rect.top - flow_spacing.y)
        return self
      end
      row = child_ui(
        Rect.new(row_rect, Pos2.new(@max_rect.right, @max_rect.bottom)),
        layout: Layout.left_to_right)
      row.wrap_x = wrap
      row.tight_flow = tight || tight_flow?
      # Upstream seeds the row at `interact_size.y` ("assume there will
      # be something interactive on the horizontal layout") so short
      # widgets share a common center line before anything tall grows
      # the row — and a row of short widgets keeps a sane height. An
      # explicit `seed:` overrides (the HTML line box passes 0 — the
      # line hugs its inline boxes).
      row.seed_row_height(seed || style.spacing.interact_size.y)
      yield row
      @min_rect = @min_rect.union(row.min_rect)
      @cursor = Pos2.new(@max_rect.min.x,
        row.min_rect.bottom + flow_spacing.y)
      # The row block IS flow content: whatever follows is no longer
      # the parent's first child — a following box's leading margin
      # must not parent-absorb (#apply_flow_gap's `!@flow_started`
      # branch), it collapses against the row as a sibling. The same
      # record #record_flow_trailing makes for ordinary items.
      @flow_started = true
      # A horizontal parent continues on a fresh line below the row
      # block — its line-height tracker starts over.
      @row_h = 0.0 if @layout.horizontal?
      self
    end

    # CSS flexbox (see `Flex` — the full algorithm, all modes). The
    # chrome is #box's (fill/stroke/rounding/clip/appear/position);
    # the CONTENT lays out by flexbox instead of the cursor flow:
    # children are measured (a paint-discarded pass), then placed at
    # computed slots — exact from the first frame, no one-frame
    # settle. `direction`/`wrap`/`justify`/`align`/`align_content`/
    # `gap` default from the ECSS class chain (`flex-direction`,
    # `flex-wrap`, `justify-content`, `align-items`, `align-content`,
    # `gap`); explicit arguments win. Children declare per-child
    # `flex-grow`/`shrink`/`basis`/`order`/`align-self` at
    # `f.child(…)`. A child block runs TWICE per frame (measure +
    # real): response-gated callbacks fire once, anything else must be
    # idempotent or guard with `#measuring?`.
    #
    #   ui.flex(justify: :space_between) do |f|
    #     f.child { |ui| ui.label("left") }
    #     f.child(grow: 1) { |ui| ui.text_field(state, :q) }
    #   end
    def flex(direction : Symbol? = nil, wrap : Symbol? = nil,
             justify : Symbol? = nil, align : Symbol? = nil,
             align_content : Symbol? = nil,
             gap : Vec2 | Float64? = nil, id : String? = nil,
             columns : Int32? = nil,
             fill : Color32 | Gradient? = nil, stroke : Color32? = nil,
             rounding : Float64 = 6.0, margin : Vec2? = nil,
             stroke_width : Float64 | StyleBox | Nil = nil,
             style_class : String? = nil,
             stroke_sides : StrokeSides? = nil,
             corners : CornerRadii? = nil,
             appear : String | Symbol? = nil,
             appear_delay : Float64? = nil,
             position : Symbol? = nil,
             top : Float64 | Int32 | String? = nil,
             right : Float64 | Int32 | String? = nil,
             bottom : Float64 | Int32 | String? = nil,
             left : Float64 | Int32 | String? = nil,
             z : Int32? = nil,
             width : Float64 | Int32 | String? = nil,
             height : Float64 | Int32 | String? = nil,
             bg_image : BackgroundLayer? = nil,
             &block : Flex ->) : Rect
      vars = @ctx.stylesheet.resolve_chain(style_chain_paths(style_class))
      f = Flex.new(id || next_widget_id)
      f.direction = direction || Flex.parse_direction(vars.str?("flex-direction")) || :row
      f.wrap = wrap || Flex.parse_wrap(vars.str?("flex-wrap")) || :nowrap
      f.justify = justify || Flex.parse_justify(vars.str?("justify-content")) || :start
      f.align = align || Flex.parse_cross_align(vars.str?("align-items")) || :stretch
      f.align_content = align_content ||
                        Flex.parse_align_content(vars.str?("align-content")) || :stretch
      f.gap = case g = gap
              when Vec2     then g
              when Float64  then Vec2.new(g, g)
              else
                (n = vars.f64?("gap")) ? Vec2.new(n, n) : Vec2.zero
              end
      # CSS grid columns (`grid-template-columns: repeat(N, 1fr)`) —
      # equal tracks, N per line (see Flex#columns).
      f.columns = columns || vars.f64?("columns").try(&.round.to_i) || 0
      box(:column, wrap: false, fill: fill, stroke: stroke,
        rounding: rounding, margin: margin, stroke_width: stroke_width,
        style_class: style_class, stroke_sides: stroke_sides,
        corners: corners, appear: appear, appear_delay: appear_delay,
        position: position, top: top, right: right, bottom: bottom,
        left: left, z: z, width: width, height: height,
        bg_image: bg_image) do |inner|
        # Flex interception (see #flex_capture): while the declaration
        # block runs, widgets and containers added through THIS Ui
        # become flex items — the Html `div(style: "display:flex")`
        # path, where children are plain `ui.*` calls. The capture is
        # set after the container's own box was entered (no routing of
        # the flex itself) and cleared before #render (its cells are
        # clean, no recursion). A NESTED flex re-runs this body for
        # every ancestor pass — the previous pass's children are stale
        # duplicates (Flex#clear).
        f.clear
        prev_capture = @flex_capture
        @flex_capture = f
        begin
          block.call(f)
        ensure
          @flex_capture = prev_capture
        end
        f.render(inner)
      end
    end

    # The class-chain paths a box's style resolves through. A box
    # resolves its OWN class only — the ambient style scope is for the
    # WIDGETS inside it (".card.button" — Widget#class_paths), never
    # for the box itself: resolve() merges every dotted prefix's own
    # class vars, so a scoped path ("g1.g5") would leak the PARENT
    # box's padding/background onto the child box, and a mechanically
    # converted HTML div must not inherit its container's chrome (CSS
    # classes do not cascade that way).
    # The style_class string is the v2 class vocabulary: space-
    # separated class tokens plus `[attr=value]` tokens (the exml
    # data-* bridge) — the attr tokens expand into suffixed paths the
    # same way `Widget#class_paths` does (CssSelector.attr_forms, the
    # one expansion the rule side compiles against).
    # m2-gc: интерн, как Widget#class_paths — свежий ["*", cls] на
    # каждый #box на каждый кадр (3 аллокации; уловлено alloc-логом).
    # КОНТРАКТ: массив иммутабелен — потребители только читают
    # (resolve_chain хеширует его как ключ кэша). Attr-токены несут
    # интерполированные значения: после CAP такие строки не кэшируются.
    STYLE_CHAIN_STAR = ["*"] of String
    STYLE_CHAIN_CACHE = {} of String? => Array(String)
    private STYLE_CHAIN_ATTR_CAP = 8192

    private def style_chain_paths(style_class : String?) : Array(String)
      return STYLE_CHAIN_STAR unless style_class
      if style_class.includes?(' ') || style_class.includes?('[')
        if (cached = STYLE_CHAIN_CACHE[style_class]?)
          return cached
        end
        # v2 class list (`class="a b"` on a box): each class, then the
        # sorted combo — the canonical multi-class spelling (CssSelector
        # compiles `.a.b` to the same path). The raw spaced string is
        # NOT a valid path and never joins the chain. `[attr=value]`
        # tokens split out first and expand after the plain forms.
        tokens = style_class.split(' ').reject(&.empty?)
        attrs = tokens.select(&.includes?('['))
        plain = tokens.reject(&.includes?('['))
        paths = ["*"] + plain
        paths << plain.sort.join('.') if plain.size > 1
        paths.concat(CssSelector.attr_forms(paths, attrs)) unless attrs.empty?
        unless !attrs.empty? && STYLE_CHAIN_CACHE.size >= STYLE_CHAIN_ATTR_CAP
          STYLE_CHAIN_CACHE[style_class] = paths
        end
        paths
      else
        (STYLE_CHAIN_CACHE[style_class]? ||
          (STYLE_CHAIN_CACHE[style_class] = ["*", style_class]))
      end
    end

    # An explicit `width:`/`height:` box argument: a px number or a
    # StyleLength string ("50%", "12rem") resolved against `base`
    # (defaults to this Ui's region — the flow containing block; a
    # flex item cell passes the container-sized base, see
    # #flex_item_percent_base). `font_size`/`font_family` — the
    # ELEMENT's computed font (CSS): font-relative units (`1em`/`1ex`)
    # read it, not the Context default; nil keeps the historical
    # resolution (callers with no computed-font notion — the XML
    # vocabulary).
    private def box_extent(v : Float64 | Int32 | String?, axis : Symbol,
                           base : Rect? = nil, font_size : Float64? = nil,
                           font_family : String? = nil) : Float64?
      case e = v
      when Float64 then e
      when Int32   then e.to_f64
      when String
        l = StyleLength.parse?(e) || return e.to_f64?
        if (l.unit == :em || l.unit == :ex) && font_size
          # Font-relative extents measure the ELEMENT's computed font
          # (CSS): `width: 1ex` on a `font: 20px Ahem` div is that
          # family's x-height, not the Context default's
          fonts = font_family ? @ctx.fonts_for(font_family) : nil
          l.resolve_at(font_size, self, fonts)
        else
          l.resolve_in(base || @max_rect, @ctx, axis)
        end
      end
    end

    # The out-of-flow branch of #box (`position: absolute|fixed`), CSS
    # semantics: the cursor does not advance, the parent's bounds do
    # not grow — the content lays out ON TOP at the rect computed from
    # the offsets against the containing block (`fixed` → the
    # viewport, `absolute` → Ui#pos_context, the nearest positioned
    # ancestor). Offsets follow CSS per axis: BOTH sides set → stretch
    # between them; only `left`/`top` → pin the near edge (content
    # hugs its natural size below/right of it); neither → the static
    # position (the flow cursor's coordinate on that axis). One
    # deviation from retained-mode CSS, shared with Overlay: pinning
    # `right`/`bottom` alone needs the box's natural size BEFORE the
    # content runs, so it anchors on last frame's measured size
    # (Memory#layer_sizes) and settles the frame after the first
    # measure — the estimate is `Overlay::ESTIMATE`.
    #
    # `z` (argument or the class rule's `z` key) lifts the box into an
    # explicit layer, exactly like Overlay: later paint, stronger
    # hit-test. The content's paint scope (style_class) behaves as in
    # any box. The parent's scroll extent does NOT include the box
    # (fixed content ignores scroll, like CSS).
    private def placed_box(placement : BoxPlacement, direction : Symbol,
                           wrap : Bool, style_class : String?,
                           flat_fill : Color32?,
                           grad : Gradient?, stroke : Color32?,
                           sides : StrokeSides?, rounding : Float64,
                           corners : CornerRadii?, m : Vec2,
                           stroke_width : Float64 | StyleBox,
                           shadow : BoxShadowSpec? = nil,
                           stroke_style : Symbol = :solid,
                           definite_w : Float64? = nil,
                           definite_h : Float64? = nil,
                           capsule_rounding : Bool = false,
                           bg_image : BackgroundLayer? = nil,
                           static_dy : Float64 = 0.0,
                           cb_pad : Vec2 = Vec2.zero,
                           cb_border : Vec2 = Vec2.zero,
                           cb_margin : Vec2 = Vec2.zero,
                           cb_margin_end : Vec2 = Vec2.zero,
                           &block : Ui ->) : Rect
      ctx = @ctx
      ctx.memory.use_id(placement.id)
      # A definite CSS extent (explicit argument or class rule) pins
      # the box's size outright — CSS width/height apply to absolutely
      # positioned boxes; last frame's measured size only covers the
      # axes the rule leaves auto.
      measured = ctx.memory.layer_sizes[placement.id]?
      # CSS content-box: a definite extent sizes the CONTENT area, the
      # chrome insets (the m the caller passed — engine margin + border
      # widths) ride outside — the same contract the flow path keeps
      # (`outer = definite_w + ml + mr`). The offset pinning below
      # positions the OUTER (margin) box, so it reads the padded size.
      outer_w = definite_w.try { |w| w + 2 * m.x }
      outer_h = definite_h.try { |h| h + 2 * m.y }
      size = Vec2.new(outer_w || measured.try(&.x) || Overlay::ESTIMATE.x,
        outer_h || measured.try(&.y) || Overlay::ESTIMATE.y)

      cb = placement.containing
      # The offsets pin the box's MARGIN box (CSS 10.3.7: the offset is
      # the distance from the containing block edge to the margin edge),
      # so the painted border box insets by the element's own margins on
      # each anchored side (the static branch reads them pre-applied:
      # `static_dy` folds the collapsed leading margin in).
      mx = cb_margin.x
      my = cb_margin.y
      mx_end = cb_margin_end.x
      my_end = cb_margin_end.y
      x, x_edge =
        if (l = placement.left) && (r = placement.right)
          {cb.min.x + l + mx, cb.max.x - r - mx_end}
        elsif (l = placement.left)
          {cb.min.x + l + mx, cb.max.x}
        elsif (r = placement.right)
          {cb.max.x - r - mx_end - size.x, cb.max.x - r - mx_end}
        else
          # the static position: the would-be flow slot. In an rtl flow
          # (CSS 10.3.7) the static position pins the RIGHT margin edge
          # — the flow region's right edge — so the border box hangs
          # leftward of it by the box's width and right margin.
          x = if @rtl_static && !placement.left && !placement.right
            @max_rect.right - mx_end - size.x
          else
            @cursor.x + mx
          end
          {x, cb.max.x}
        end
      y, y_edge =
        if (t = placement.top) && (b = placement.bottom)
          {cb.min.y + t + my, cb.max.y - b - my_end}
        elsif (t = placement.top)
          {cb.min.y + t + my, cb.max.y}
        elsif (b = placement.bottom)
          {cb.max.y - b - my_end - size.y, cb.max.y - b - my_end}
        else
          # the static position: the would-be flow slot (see
          # #static_position_dy — the pending sibling gap rides in,
          # already carrying the collapsed own margin)
          {@cursor.y + static_dy, cb.max.y}
        end
      # The pinned point is the OUTER rect's top-left; the content
      # region insets by the chrome margin exactly like the normal box
      # path (#box lays content at origin + m and wraps the chrome
      # around it), so a right/bottom-pinned box settles precisely on
      # its offsets. Stretched axes bound the content; hugged axes
      # stay generous downward/rightward.
      stretch_x = !!(placement.left && placement.right)
      stretch_y = !!(placement.top && placement.bottom)
      content_min = Pos2.new(x + m.x, y + m.y)
      # A DEFINITE 0 extent stays 0 (CSS `width: 0` — the 019/020/021/
      # 022 containing-block corpus: a 0-wide padded abspos box hosts
      # rtl/ltr static-position children exactly at its content edge)
      content_w = definite_w ? {definite_w, 0.0}.max
                             : {x_edge - m.x - content_min.x, 1.0}.max
      content_h = definite_h ? {definite_h, 1.0}.max
                             : (stretch_y ? {y_edge - m.y - content_min.y, 1.0}.max : 1e6)

      layer = placement.z ?
        LayerId.new(@layer.order, placement.id,
          # the CSS z shifts one off the ambient — in the Int64 domain
          # then clamped: a parsed CSS extreme (`2147483647`) must not
          # overflow the Int32 layer ids. A z-auto/0 absolute (the html
          # layer's `DOC_BASE_Z + 2` marker) nests past the enclosing
          # positioned unit's slot by three bands — above the unit's
          # float/inline interior (the absolute sibling's white bg must
          # cover the static sibling's scrolled inline text:
          # abspos-overflow-011); the base is the unit slot (`unit_slot`
          # — the containing block's paint slot, not the walk-moment
          # painter layer: a blockified absolute placed inside an
          # inline-band flush must not inherit the band,
          # absolute-replaced-height-007). Inside an EXPLICIT-z unit
          # and for explicit values the document-absolute mapping
          # stands.
          z: (placement.z == DOC_PAINT_BASE_Z + 2 && !@unit_explicit ?
              [(placement.z.not_nil!.to_i64 + 1),
               (@unit_slot.to_i64 + 3)].max :
              placement.z.not_nil!.to_i64 + 1)
            .clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32) :
        @layer
      child = child_ui(Rect.from_min_size(content_min,
        Vec2.new(content_w, content_h)),
        layout: direction == :row ? Layout.left_to_right : nil)
      child.layer = layer
      # This box's slot is the unit for its own descendants.
      if (lz = layer) && placement.z
        child.unit_slot = lz.z
        child.unit_explicit = placement.z.not_nil! > DOC_PAINT_BASE_Z + 2
      end
      # The positioned box is the containing block for ITS absolute
      # descendants. The final rect exists only after the content
      # runs, so the block rides the same settle scheme as the
      # right/bottom pinning — last frame's measured size — while a
      # stretched axis is definite right away (the offsets give it).
      # CSS 10.1: the containing block for the box's absolutely
      # positioned descendants is the box's PADDING box — the border
      # edge (inset by the borders) spanning the padding + the
      # content; the box's own margins sit outside it.
      pc_min = Pos2.new(x + cb_border.x / 2.0, y + cb_border.y / 2.0)
      # `size` here is the OUTER box (the content + the chrome): the
      # padding box strips the borders back off
      pc_size = Vec2.new(stretch_x ? x_edge - x - cb_margin.x - cb_border.x
                                   : size.x - cb_border.x,
                         stretch_y ? y_edge - y - cb_margin.y - cb_border.y
                                   : size.y - cb_border.y)
      child.pos_context = Rect.from_min_size(pc_min, pc_size)
      child.pos_own_id = placement.id
      child.wrap_x = wrap if direction == :row

      # The chrome noop must be recorded INSIDE the box's layer (the
      # painter is global state, the command's layer is fixed at add
      # time): switch around the block like Overlay/#window do.
      painter = ctx.painter
      prev_layer = painter.layer
      prev_clip = painter.clip
      painter.layer = layer.z
      # The out-of-flow box's paint clip: ancestors between the box and
      # ITS containing block clip it (CSS) — when the containing block
      # is the initial one (the viewport: no positioned ancestor), an
      # enclosing scrollport's clip does NOT apply (the ICB sits above
      # the scroller), so the box paints by the screen; a box inside a
      # positioned ancestor keeps the chain clip.
      icb = placement.containing == ctx.visible_screen.rect
      painter.clip = icb ? placement.containing : @clip
      # CSS box-shadow slots — the same under-fill/over-fill scheme as
      # #box (explicit argument over the class chain).
      size_vars = @ctx.stylesheet.resolve_chain(style_chain_paths(style_class))
      sh = shadow || size_vars.shadow?
      # @keyframes overlay for OUT-OF-FLOW boxes (CSS `position:
      # absolute|fixed`): the flow path resolves the overlay in #box
      # before the box-model math; placed_box used to read its class
      # chain directly, so an `animation:`-declaring absolute box
      # (rotating ring, ripple) never played its track. Same two
      # paint-only brackets as #box: the css transform (deferred slot,
      # resolved at the pop against the final rect) and the subtree
      # opacity. Pushed BEFORE the chrome slots so the back-patched
      # RectCmd rides the bracket like in #box.
      size_vars = keyframe_box_vars(size_vars)
      tf = css_transform_of(style_class, nil, nil, size_vars)
      box_opacity = size_vars.f64?("opacity")
      box_opacity = nil if box_opacity && box_opacity >= 1.0
      painter.push_transform(nil, 1.0, 1.0, 0.0, 0.0, box_opacity) if box_opacity
      painter.push_affine(nil, Affine2.identity) if tf
      sh_under = sh.try { |s| painter.add_noop unless s.inset? }
      bg_index = painter.add_noop
      # The CSS `background-image` layer slot: over the color fill,
      # under the contents — same reserve-now/patch-after-`outer`
      # trick as the chrome slots.
      bgi_index = bg_image && bg_image.texture != 0 ? painter.add_noop : nil
      sh_over = sh.try { |s| painter.add_noop if s.inset? }
      clip_from = painter.clip_mark
      painter.clip_mark_owner(clip_from[0], placement.id.value)
      begin
        if (sc = style_class)
          # m2-gc: без кложуры — см. #push_style_scope (замыкание
          # `{ |c| yield c }` тащило весь живой фрейм #placed_box в
          # heap-env).
          scope_prev = child.push_style_scope(sc)
          begin
            yield child
          ensure
            child.pop_style_scope(scope_prev)
          end
        else
          yield child
        end
      ensure
        painter.layer = prev_layer
        painter.clip = prev_clip
      end
      # The subtree's slot top raises this unit's floor: a LATER
      # positioned sibling nests past the earlier subtree's whole
      # chain, like its tree-order slot in the shared band
      # (position-absolute-percentage-inherit-001: the green overlay
      # over the red child two positioned units deep).
      @unit_slot = {@unit_slot, child.unit_slot}.max

      outer = Rect.new(child.min_rect.min - m, child.min_rect.max + m)
      # CSS shrink-to-fit (10.3.7): the preferred extents of the
      # contents include their MARGIN boxes — but a flow child's own
      # margins never reach this Ui's min_rect (the paint-only
      # `margin.left` shift, the trailing margin riding the next
      # sibling's gap — see the #box flow tail). The out-of-flow
      # shrink-wrap adds the last flow child's trailing sides back on
      # the hugged axes (a stretched/definite axis overrides below).
      if (trail = child.flow_trailing)
        outer = Rect.new(outer.min,
          Pos2.new(outer.max.x + trail.left + trail.right,
            outer.max.y + trail.bottom))
      end
      # Both offsets on an axis STRETCH the box to span them (CSS
      # width/height from the offsets) — content hugs, the box (and
      # its paint) spans the full stretched rect.
      if placement.left && placement.right
        outer = Rect.new(outer.min, Pos2.new(x_edge, outer.max.y))
      end
      if placement.top && placement.bottom
        outer = Rect.new(outer.min, Pos2.new(outer.max.x, y_edge))
      end
      # A definite extent fixes the painted rect outright — the CONTENT
      # box is exactly width/height (CSS content-box), the chrome spans
      # outside it (the same outer the flow path paints: definite +
      # insets). The content may hug less (the 13×13 check glyph inside
      # a 22×22 pick badge), the chrome still covers the full box.
      if definite_w
        outer = Rect.from_min_size(outer.min,
          Vec2.new(definite_w + 2 * m.x, outer.height))
      end
      if definite_h
        outer = Rect.from_min_size(outer.min,
          Vec2.new(outer.width, definite_h + 2 * m.y))
      end
      if capsule_rounding
        # `border-radius: capsule` against the box's own final rect (see
        # the resolve site in #box)
        rounding = {outer.width, outer.height}.min / 2.0
      end
      painted = flat_fill || grad || stroke || sides
      if painted
        painter.set(bg_index,
          RectCmd.new(painter.clip, outer, rounding, flat_fill, stroke,
            stroke_width.as?(Float64) || 1.0, nil, sides, corners,
            gradient: grad, stroke_style: stroke_style))
      end
      # The CSS `background-image` layer — over the fill, under the
      # contents (the slot was reserved before the children ran).
      # The pattern area is the padding box: the border insets it.
      if (bl = bg_image) && bl.texture != 0 && (idx = bgi_index)
        area = bg_area(outer, sides, stroke ? stroke_width.as?(Float64) || 1.0 : 0.0)
        base = bl.fixed ? @ctx.visible_screen : area
        tile = bl.intrinsic.try(&.tile_for(Vec2.new(base.width, base.height))) ||
               Vec2.new(100.0, 100.0)
        painter.set(idx, ImageCmd.new(painter.clip, area,
          Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0)),
          bl.texture, Color32.new(255, 255, 255, 255),
          tile: tile, repeat: bl.repeat,
          tile_pos: Vec2.new(
            bl.ox ? bl.ox.not_nil!.resolve(self) || 0.0
                  : bl.position.x.clamp(0.0, 1.0) * (base.width - tile.x),
            bl.oy ? bl.oy.not_nil!.resolve(self) || 0.0
                  : bl.position.y.clamp(0.0, 1.0) * (base.height - tile.y)),
          tile_fixed: bl.fixed))
      end
      if (s = sh)
        slot = s.inset? ? sh_over : sh_under
        painter.set(slot.not_nil!,
          ShadowCmd.new(painter.shadow_bake_clip, outer, rounding, s.blur,
            s.spread, s.offset, s.color, s.inset?))
      end
      # Same rounded-subtree clip as #box (the absolute variant's
      # children ride `layer`; the mark recorded it) — plus the CSS
      # zero-radius `overflow: hidden` contract: the class chain's
      # explicit hidden with no radii clips to the plain rect (#box's
      # rect-only sibling; the explicit `overflow:` ARGUMENT stays a
      # flow-box feature — #placed_box has no such parameter).
      radii = corners || CornerRadii.uniform(rounding)
      # pop the @keyframes brackets (mirror of #box's ensure-pops):
      # the css transform resolves against the FINAL rect (percent
      # translations, transform-origin pivot), the opacity bracket
      # folds its alpha into every bracketed command.
      painter.pop_transform(outer.center) if box_opacity
      css_transform_pop(child, tf, outer) if tf
      if radii.max > 0.0
        painter.clip_apply(clip_from, outer, radii,
          cuts_shadows: size_vars.str?("overflow") == "hidden")
      elsif (v = size_vars.str?("overflow")) == "hidden"
        painter.clip_apply_rect(clip_from, outer)
      end
      painter.clip_release(clip_from[0])
      # CSS 2.1 §11.1.1 (Painter#abspos_exempt): the box's whole span
      # escapes every OPEN ancestor bracket whose owner is not on this
      # region's positioned-ancestor chain — the static containers
      # between the box and its containing block never clip it. A
      # `fixed` box (and an absolute one without a positioned ancestor:
      # its containing block is the viewport) is on no chain at all: it
      # escapes every ancestor bracket.
      icb = placement.containing == ctx.visible_screen.rect
      painter.abspos_exempt(sh_under || bg_index, painter.snapshot,
        clip_from[0]) do |owner|
        icb || !pos_chain_includes?(owner)
      end
      ctx.memory.layer_sizes[placement.id] = outer.size
      # The subtree's slot top raises this unit's floor — the same
      # ratchet #box applies (see there).
      @unit_slot = {@unit_slot, child.unit_slot}.max
      outer
    end

    # Resolve the box's CSS `position` from the explicit #box arguments
    # over the class chain (the same "*"/class/scoped paths the appear
    # cascade uses — #appear_transform). Returns a BoxPlacement for
    # `absolute`/`fixed` (containing block + resolved offsets + z + the
    # stable id the natural size is remembered under), a Vec2 shift for
    # `relative` (left-right / top-bottom; percent resolves against the
    # containing block — a pragmatic stand-in for CSS's percent-of-own-
    # size, which immediate mode cannot know before the content runs),
    # a StickySpec for `sticky` (the vertical insets the flow branch's
    # #sticky_shift consumes), nil for `static`/unset. Offset spellings:
    # numbers, or strings with units ("10%", "2vw", "1rem") — the
    # inline `style:` forms pass through here as strings.
    private def box_positioning(style_class : String?, position : Symbol?,
                                top : Float64 | Int32 | String?,
                                right : Float64 | Int32 | String?,
                                bottom : Float64 | Int32 | String?,
                                left : Float64 | Int32 | String?,
                                z : Int32?) : BoxPlacement | Vec2 | StickySpec | Nil
      paths = style_chain_paths(style_class)
      vars = @ctx.stylesheet.resolve_chain(paths)
      pos = position.try(&.to_s) || vars.str?("position")
      return nil unless {"relative", "absolute", "fixed", "sticky"}.includes?(pos)

      # The screen CSS absolute/fixed offsets resolve against — the
      # VISIBLE screen (Context#visible_screen), so a fixed bar sits
      # beside the system nav bar, not under it. Sticky insets resolve
      # against the nearest scroll viewport (CSS: the scrollport).
      viewport = @ctx.visible_screen.rect
      base = case pos
             when "fixed"  then viewport
             when "sticky" then @scroll_port.try(&.viewport) || viewport
             else               @pos_context || viewport
             end
      mk_off = ->(explicit : Float64 | Int32 | String?, key : String, axis : Symbol) {
        case e = explicit
        when Float64 then e
        when Int32   then e.to_f64
        when String
          (l = StyleLength.parse?(e)) ? l.resolve_in(base, @ctx, axis) : e.to_f64?
        when Nil then vars.length_px_in?(key, base, @ctx, axis)
        end
      }
      top_px = mk_off.call(top, "top", :y)
      right_px = mk_off.call(right, "right", :x)
      bottom_px = mk_off.call(bottom, "bottom", :y)
      left_px = mk_off.call(left, "left", :x)

      if pos == "relative"
        Vec2.new((left_px || 0.0) - (right_px || 0.0),
          (top_px || 0.0) - (bottom_px || 0.0))
      elsif pos == "sticky"
        # A sticky box with no vertical inset is statically positioned
        # (CSS): no spec, no shift. Horizontal insets are not spoken
        # by the static engine's sticky — ignored.
        return nil unless top_px || bottom_px
        StickySpec.new(top_px, bottom_px)
      else
        lift = z || vars.f64?("z").try(&.round.to_i)
        BoxPlacement.new(base, top_px, right_px, bottom_px, left_px,
          lift, next_widget_id)
      end
    end

    # The `position: sticky` shift (CSS, see #box's flow branch): the
    # box KEEPS its flow slot — space reserved, siblings never move —
    # but its painted/hit rect rides a scroll-viewport-derived shift,
    # the same mechanism `position: relative` uses. `bottom: B` keeps
    # the bottom edge B above the port's bottom while the natural
    # position hangs below it (a footer floats over the scrolling
    # content); `top: T` keeps the top edge T below the port's top
    # while the natural position scrolled past it (a header rides over
    # the content); each only while the natural position is on the
    # crossing side — the browser's clamp, so at the scroll ends the
    # box settles back into its flow slot.
    #
    # Natural geometry: the slot top is this Ui's cursor; the height
    # exists only after the content runs, so the bottom comes from
    # last frame's measured size under `id` (Memory#layer_sizes — the
    # settle scheme the relative/absolute boxes use; the first frame
    # renders unshifted, and the shift re-settles one frame after a
    # content size change). The scrollport doubles as the containing
    # block clamp — in the page-scroller case (a full-height flex
    # column inside the ScrollArea) it IS the sticky box's containing
    # block, so a stuck box never slides past the port's far edge.
    private def sticky_shift(spec : StickySpec, id : Id) : Vec2
      port = @scroll_port
      return Vec2.zero unless port
      v = port.viewport
      nat_top = @cursor.y
      @ctx.memory.use_id(id)
      h = @ctx.memory.layer_sizes[id]?.try(&.y)
      return Vec2.zero unless h && h > 0.0
      nat_bottom = nat_top + h
      shift = 0.0
      if (b = spec.bottom)
        shift = {(v.max.y - b) - nat_bottom, 0.0}.min
      end
      if (t = spec.top)
        shift = {(v.min.y + t) - nat_top, shift}.max
      end
      # containing-block clamp: a bottom-stuck box's top never passes
      # the port's top, a top-stuck box's bottom never passes its
      # bottom (the header slides away with the last content).
      shift = {shift, v.min.y - nat_top}.max if shift < 0.0
      shift = {shift, v.max.y - nat_bottom}.min if shift > 0.0
      Vec2.new(0.0, shift)
    end
  end

  # The scroll viewport a `position: sticky` box resolves against —
  # set by ScrollArea on its inner content Ui (Ui#scroll_port) and
  # inherited by every descendant: the visible port rect (screen
  # coords) and the scroll offset the current frame's layout is
  # translated by.
  struct ScrollPort
    getter viewport : Rect
    getter offset : Vec2

    def initialize(@viewport : Rect, @offset : Vec2)
    end
  end

  # A `position: sticky` box's resolved vertical insets (the
  # #box_positioning output Ui#box's flow branch consumes through
  # #sticky_shift): the sides with a non-auto offset — `top:` sticks
  # the box to the scrollport's top edge, `bottom:` to its bottom.
  struct StickySpec
    getter top : Float64?
    getter bottom : Float64?

    def initialize(@top : Float64?, @bottom : Float64?)
    end
  end

  # A `position: absolute|fixed` box's resolved placement (the
  # #box_positioning output Ui#box's out-of-flow branch consumes):
  # the containing block, the four side offsets in logical points
  # (nil = auto → static position on that axis), the explicit layer
  # lift and the stable id the box's natural size is remembered under
  # (Memory#layer_sizes — the `right:`/`bottom:`-only anchoring).
  struct BoxPlacement
    getter containing : Rect
    getter top : Float64?
    getter right : Float64?
    getter bottom : Float64?
    getter left : Float64?
    getter z : Int32?
    getter id : Id

    def initialize(@containing : Rect, @top : Float64?, @right : Float64?,
                   @bottom : Float64?, @left : Float64?, @z : Int32?,
                   @id : Id)
    end
  end
end
