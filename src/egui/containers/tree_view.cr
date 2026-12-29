# TreeView — a hierarchical list (egui has no in-tree widget; upstream
# demos hand-roll one from `CollapsingHeader`, egui_extras has none
# either). Each `node` is a CollapsingHeader-style toggle row whose
# open/closed flag persists in `Memory#data` keyed by its path id, so
# tree state survives frames and needs no app-held state.
#
#   ui.tree_view("files") do |tree|
#     tree.node("src", default_open: true,
#               icon: Icon.from_file(:lucide, :folder, tint: fg),
#               icon_open: Icon.from_file(:lucide, :folder_open, tint: fg)) do |sub|
#       sub.leaf("main.cr", icon: Icon.from_file(:lucide, :file_text, tint: fg)) do
#         select("src/main.cr")
#       end
#     end
#     tree.leaf("README.md") { select("README.md") }
#   end
#
# `icon:`/`icon_open:` are optional `Svg`s drawn before the label
# (compile-time embedded via `Icon.from_file`; `icon_open` is the open
# branch twin — folder vs folder-open). The label tint is the caller's:
# pass `tint: ui.style.visuals.text_color` at the call site (the icon
# cache memoizes per color).
#
# Keyboard: clicking any row focuses the tree (one tree-level focus
# id, rows are click-only). While focused the tree owns its arrows
# (locked against geometric focus navigation) and walks the keyboard
# CURSOR — a highlight band distinct from the app's `selected:` fill:
#   Up/Down   — previous/next visible row (walk order = render order)
#   Home/End  — first/last visible row
#   Left      — close an open branch, else jump to the parent row
#   Right     — open a closed branch, else step to the next row
#   Enter/Space — activate the cursor row (toggle a node, click a leaf)
# The cursor row persists in `Memory#data` (hex of its path id), so it
# survives frames exactly like the open flags. `tree.expand_all` /
# `tree.collapse_all` (call first thing in the block) flip every branch
# rendered after the call — expand cascades down the same frame because
# opening a branch renders its children, which see the same flag;
# collapse only reaches visible branches (hidden ones keep their state,
# GTK-style).
#
# Scrolling: the root renders its rows through an internal scroll
# viewport (the host's remaining height; `max_height:` bounds it), so a
# tree taller than the window keeps every row reachable. The WHEEL
# pixel-scrolls the viewport whenever the rows overflow it — kinetic,
# the ScrollArea scheme (a notched wheel feeds `style.scroll_speed` px
# per notch and glides after the last one, a trackpad's precise stream
# applies 1:1); a fitting tree chains the wheel to whatever scrollable
# sits under it (browser rule). The keyboard CURSOR is navigation: the
# viewport reveals the cursor row when the walk moves it.
# `scroll_mode:` picks the cursor flavor (an option on #initialize /
# Ui#tree_view):
#   :default   — the cursor row is outlined with a DASHED ring that
#                GLIDES from row to row: the ring MARKS the FUTURE
#                active element, nothing activates by itself — Enter/
#                Space/click confirm (the classic keyboard behavior).
#                The viewport EASES to the cursor.
#   :immediate — no outline at all: the row the cursor lands on
#                ACTIVATES right away (the leaf turns selected/blue
#                instantly, like a click), and the viewport snaps.

module Egui
  class TreeView
    include Widget

    # The Widget-protocol content: `TreeView.new("id").content { … }`
    # + `ui.add(tree)` — the block form of `#show` (which returns the
    # container Response; `changed` marks any toggle/activation).
    @content : (TreeView ->)? = nil
    EMPTY_CONTENT = ->(_t : TreeView) { }

    def content(&block : TreeView ->) : self
      @content = block
      self
    end

    # The Widget-protocol entry: replay the `.content` proc and wrap the
    # union of the rows' rects in a passive container Response.
    def ui(ui : Ui) : Response
      render(ui, &(@content || EMPTY_CONTENT))
      container_response(ui)
    end

    def initialize(id : String, @depth : Int32 = 0,
                   @base_id : Id = Id.from("tree"),
                   @frame : Frame? = nil,
                   @scroll_mode : Symbol = :default,
                   @max_height : Float64? = nil)
      @base_id = Id.from("tree/#{id}") if @depth.zero?
    end

    # The internal scroll viewport (Rect, set by #render — nil on
    # nested children, which render through the root's viewport).
    @viewport : Rect? = nil

    # `show` returns the container Response (`changed` on any toggle,
    # cursor move or activation this frame).
    def show(ui : Ui, &block : self ->) : Response
      render(ui) { |t| yield t }
      container_response(ui)
    end

    # Per-frame traversal state, created by the ROOT's #render and
    # shared with every nested child created along the way: the
    # keyboard cursor, the latched navigation keys and the running row
    # bookkeeping (previous/last rendered row, bounds union).
    private class Frame
      # Ids the root owns (children reach them through the shared ref).
      getter focus_id : Id
      getter cursor_cell : Id
      # The root's internal-viewport id (offset/content cells, the
      # kinetic velocity and the gliding-ring cells hang off it) —
      # paint_row runs on nested child instances whose own @base_id is
      # a node id, not the root.
      getter scroll_id : Id

      def initialize(@focus_id : Id, @cursor_cell : Id, @scroll_id : Id)
      end

      # The keyboard cursor (the highlighted row's node id).
      property highlight : Id? = nil
      # True once the cursor's row rendered this frame (else the row
      # vanished — a branch closed above it — and the cursor is dropped).
      property highlight_seen = false
      # Row bookkeeping: the row rendered just before the current one
      # (the Up/Down walk steps between adjacent rendered rows) and the
      # last row overall (End).
      property prev_row : Id? = nil
      property last_row : Id? = nil
      property bounds : Rect? = nil
      # Row rects by node id value: the reveal and the ring glide need
      # the cursor row's rect.
      property row_rects = {} of UInt64 => Rect
      # The cursor moved this frame (a navigation key, the wheel or a
      # click) — the viewport reveal may run.
      property cursor_moved = false
      # The LEAF rows' activation handlers (click blocks), by node id
      # value — the :immediate walk activates the row it lands on. In
      # :default the ring only marks the future active row. Nodes
      # never auto-activate (their click toggles the branch).
      property handlers = {} of UInt64 => ->
      # The cursor ring renders dashed (the default scroll mode).
      property dashed_cursor = false
      # The tree holds keyboard focus this frame.
      property focused = false
      # Any cursor/branch state changed — one repaint request at the end.
      property changed = false
      # Pending navigation keys, latched at the root while focused and
      # consumed by the row that acts on them (the walk resolves rows
      # DURING traversal, top to bottom, so events are applied late).
      property up = false
      property down = false
      property left = false
      property right = false
      property home = false
      property end_key = false
      property enter = false
      property space = false
      # Set by #expand_all / #collapse_all before the rows render.
      property expand_all = false
      property collapse_all = false
    end

    # Expand every branch that renders after the call (cascades: an
    # opened branch renders its children, which see the same flag).
    def expand_all : Nil
      @frame.not_nil!.expand_all = true
    end

    # Collapse every branch that renders after the call. Only visible
    # branches are reached — state hidden under a closed ancestor
    # survives (GTK semantics).
    def collapse_all : Nil
      @frame.not_nil!.collapse_all = true
    end

    private def render(ui : Ui, &) : Nil
      @ui = ui
      @path_prefix = @base_id
      unless @depth.zero?
        yield self # nested child: frame already bound by the parent
        return
      end
      ctx = ui.ctx
      memory = ctx.memory

      # The internal scroll viewport: the tree takes the host's
      # remaining height (max_height: bounds it), the rows lay out in a
      # child Ui shifted by the offset and clipped to the window — the
      # scheme of a one-axis ScrollArea without the pixel wheel (the
      # wheel walks the cursor instead, see start_frame).
      height = {@max_height || ui.available_height, ui.available_height}.min
      viewport = Rect.from_min_size(ui.cursor,
        Vec2.new(ui.available_width, height))
      @viewport = viewport
      scroll_id = @base_id.child(SCROLL_SALT)
      offset = memory.data.get_vec2(scroll_id, Vec2.zero)
      prev_content = memory.data.get_vec2(scroll_id.child(0),
        Vec2.new(-1.0, -1.0))

      # Kinetic pixel scroll (the ScrollArea scheme, vertical-only): a
      # notched wheel feeds `style.scroll_speed` px per notch through
      # the scroller (the glide carries the last notches), a trackpad's
      # precise stream applies 1:1 like the scrollbar thumb, idle
      # frames glide the latched velocity out. The scroller starts from
      # the stored offset and hard-clamps (mouse input — no rubber
      # band).
      kin_id = scroll_id.child(VKIN_SALT)
      memory.use_id(kin_id)
      input = ctx.input
      max_v_prev = {prev_content.y - viewport.height, 0.0}.max
      v_kin = KineticScroller.new(offset.y,
        memory.data.get_f64(kin_id, 0.0), memory.scroll_history(scroll_id))
      # RECURSIVE wheel chaining: consume this sink's share (Memory cut
      # the delta along the containment chain — see #wheel_share); 0
      # when an inner sink ate the delta or nobody wheeled. The precise
      # stream is 1:1 here (see below) — scale 1.0.
      share = memory.wheel_share(scroll_id,
        input.scroll_precise? ? 1.0 : ui.style.scroll_speed)
      if !input.scroll.y.zero? && !share.zero?
        if input.scroll_precise?
          v_kin.direct(share, max_v_prev)
        else
          v_kin.input(share * ui.style.scroll_speed, input.time,
            max_v_prev, touch: false)
        end
      else
        v_kin.glide(input.dt, max_v_prev, ctx)
      end
      offset = Vec2.new(offset.x, v_kin.offset)
      memory.data.set_f64(kin_id, v_kin.velocity)

      # Wheel ownership (browser chaining rule): only a tree whose rows
      # overflow the viewport claims the wheel — a fitting one hands it
      # to whatever scrollable sits under it. register_scroll_area also
      # keeps the offset/content cells alive (it use_ids them).
      # RECURSIVE chaining: rooms to the edges ride along (see
      # Memory#wheel_share).
      can_v = prev_content.y < 0.0 ||
              prev_content.y - viewport.height > 0.5
      if can_v
        memory.register_scroll_area(scroll_id, viewport, ui.layer,
          can_v: true, can_h: false, chain: true,
          room_up: {offset.y, 0.0}.max,
          room_down: {max_v_prev - offset.y, 0.0}.max)
      else
        memory.use_id(scroll_id)
        memory.use_id(scroll_id.child(0))
      end

      # Draw offset on the physical pixel grid (the backend snaps glyph
      # quads; a fractionally gliding offset would wobble text against
      # the row chrome — see ScrollArea).
      ppp = ctx.pixels_per_point
      draw_off = (offset.y * ppp).round / ppp

      outer_clip = ui.painter.clip
      clip_min = Pos2.new({outer_clip.min.x, viewport.min.x}.max,
        {outer_clip.min.y, viewport.min.y}.max)
      clip_max = Pos2.new({outer_clip.max.x, viewport.max.x}.min,
        {outer_clip.max.y, viewport.max.y}.min)
      window = Rect.new(clip_min, clip_max)
      ui.painter.clip = window
      inner = ui.child_ui(
        Rect.from_min_size(
          Pos2.new(viewport.min.x, viewport.min.y - draw_off),
          Vec2.new(viewport.width, viewport.height)),
        id: scroll_id.child(1))
      inner.v_overflow = true
      # Tree rows sit flush one under another (a Finder/Xcode list) —
      # the flow item_spacing gap stays with the host layout.
      inner.tight_flow = true
      inner.layer = ui.layer
      inner.clip = window

      @frame = start_frame(inner)
      @ui = inner
      yield self
      finish_frame(ui, @frame.not_nil!)

      ui.painter.clip = outer_clip

      content_size = inner.min_rect.size
      max_v = {content_size.y - viewport.height, 0.0}.max
      offset = Vec2.new(offset.x, offset.y.clamp(0.0, max_v))
      memory.data.set_vec2(scroll_id, offset)
      memory.data.set_vec2(scroll_id.child(0), content_size)

      ui.min_rect = ui.min_rect.union(viewport)
      ui.cursor = ui.cursor +
        Vec2.new(0.0, height + ui.style.spacing.item_spacing.y)

      reveal_and_glide(ui, scroll_id) unless ui.measuring?
    end

    # After the rows rendered: bring the keyboard cursor row into the
    # viewport (the offset cell is ours to write now) and advance the
    # two default-mode animations — the eased reveal and the gliding
    # cursor ring.
    #
    #   :immediate — the offset and the ring snap to the cursor row.
    #   :default   — the offset chases a stored target (exponential
    #                approach, SMOOTH_RATE) and the dashed ring eases
    #                toward the row's rect (RING_RATE), repainting
    #                until both land.
    private def reveal_and_glide(ui : Ui, scroll_id : Id) : Nil
      ctx = ui.ctx
      memory = ctx.memory
      input = ctx.input
      f = @frame.not_nil!

      if f.cursor_moved && (vp = @viewport) && (hid = f.highlight) &&
         (rect = f.row_rects[hid.value]?)
        # Direct cursor control kills a wheel glide in flight.
        memory.data.set_f64(scroll_id.child(VKIN_SALT), 0.0)
        content = memory.data.get_vec2(scroll_id.child(0),
          Vec2.new(-1.0, -1.0))
        max_v = content.y >= 0.0 ? {content.y - vp.height, 0.0}.max : 0.0
        dy = 0.0
        dy = rect.max.y - vp.max.y if rect.max.y > vp.max.y
        dy = rect.min.y - vp.min.y if dy.zero? && rect.min.y < vp.min.y
        off = memory.data.get_vec2(scroll_id, Vec2.zero)
        goal = (off.y + dy).clamp(0.0, max_v)
        if @scroll_mode == :immediate || goal == off.y
          memory.data.set_f64(scroll_id.child(SMOOTH_SALT), Float64::NAN)
          memory.data.set_vec2(scroll_id, Vec2.new(off.x, goal))
        else
          memory.data.set_f64(scroll_id.child(SMOOTH_SALT), goal)
        end
      end

      # The eased reveal (default mode): step the offset toward the
      # stored target each frame.
      smooth_id = scroll_id.child(SMOOTH_SALT)
      memory.use_id(smooth_id)
      target = memory.data.get_f64(smooth_id, Float64::NAN)
      unless target.nan?
        off = memory.data.get_vec2(scroll_id, Vec2.zero)
        remain = target - off.y
        if remain.abs < 0.75
          memory.data.set_vec2(scroll_id, Vec2.new(off.x, target))
          memory.data.set_f64(smooth_id, Float64::NAN)
        else
          step = remain * (1.0 - Math.exp(-input.dt * SMOOTH_RATE))
          memory.data.set_vec2(scroll_id, Vec2.new(off.x, off.y + step))
        end
        ctx.request_repaint
      end

      # The gliding dashed ring (default mode): ease the stored rect
      # toward the cursor row's rect. In :immediate the cells stay at
      # the sentinel — paint_row draws the plain solid outline.
      if @scroll_mode == :default
        ring_min_id = scroll_id.child(RING_MIN_SALT)
        ring_size_id = scroll_id.child(RING_SIZE_SALT)
        memory.use_id(ring_min_id)
        memory.use_id(ring_size_id)
        if (hid = f.highlight) && (rect = f.row_rects[hid.value]?)
          cur = memory.data.get_vec2(ring_min_id, RING_NONE)
          if cur == RING_NONE
            # First appearance (or after reversion) — start on the row.
            memory.data.set_vec2(ring_min_id, Vec2.new(rect.min.x, rect.min.y))
            memory.data.set_vec2(ring_size_id, rect.size)
          else
            k = 1.0 - Math.exp(-input.dt * RING_RATE)
            size = memory.data.get_vec2(ring_size_id, rect.size)
            min_d = Vec2.new(rect.min.x - cur.x, rect.min.y - cur.y)
            size_d = Vec2.new(rect.size.x - size.x, rect.size.y - size.y)
            if min_d.x.abs < 0.75 && min_d.y.abs < 0.75 &&
               size_d.x.abs < 0.75 && size_d.y.abs < 0.75
              memory.data.set_vec2(ring_min_id, Vec2.new(rect.min.x, rect.min.y))
              memory.data.set_vec2(ring_size_id, rect.size)
            else
              memory.data.set_vec2(ring_min_id,
                Vec2.new(cur.x + min_d.x * k, cur.y + min_d.y * k))
              memory.data.set_vec2(ring_size_id,
                Vec2.new(size.x + size_d.x * k, size.y + size_d.y * k))
              ctx.request_repaint
            end
          end
        else
          # The cursor vanished — the ring re-appears on the row next
          # time one shows up (sentinel reset).
          memory.data.set_vec2(ring_min_id, RING_NONE)
        end
      end
    end

    # Latch the frame: read the cursor cell, and — while the tree holds
    # keyboard focus — the navigation keys. Claim the arrows for the
    # NEXT frame's focus navigation (the geometric walker would
    # otherwise hand them to whatever sits below the tree).
    private def start_frame(ui : Ui) : Frame
      ctx = ui.ctx
      focus_id = @base_id.child(FOCUS_SALT)
      cursor_cell = @base_id.child(CURSOR_SALT)
      # The cursor cell has no #interact of its own — mark it used or
      # end-frame pruning drops it every frame.
      ctx.memory.use_id(cursor_cell)
      frame = Frame.new(focus_id, cursor_cell, @base_id.child(SCROLL_SALT))
      frame.focused = ctx.memory.focus.has_focus?(focus_id)
      if frame.focused
        input = ctx.input
        frame.up = input.key_pressed?(KeyCode::Up)
        frame.down = input.key_pressed?(KeyCode::Down)
        frame.left = input.key_pressed?(KeyCode::Left)
        frame.right = input.key_pressed?(KeyCode::Right)
        frame.home = input.key_pressed?(KeyCode::Home)
        frame.end_key = input.key_pressed?(KeyCode::End)
        frame.enter = input.key_pressed?(KeyCode::Enter)
        frame.space = input.key_pressed?(KeyCode::Space)
        ctx.memory.focus.lock_arrows(horizontal: true, vertical: true)
      end
      cursor = ctx.memory.data.get_string(cursor_cell, "")
      frame.highlight = Id.new(cursor.to_u64(16)) unless cursor.empty?
      frame.dashed_cursor = @scroll_mode == :default
      frame
    end

    # Traverse bookkeeping after the block: End lands on the last row,
    # leftover owned keys are swallowed (a focused tree keeps them from
    # leaking into other widgets), a vanished cursor is dropped, and
    # the tree-level focus id is registered over the rows' union.
    private def finish_frame(ui : Ui, f : Frame) : Nil
      ctx = ui.ctx
      if f.end_key
        f.end_key = false
        ctx.input.consume_key(KeyCode::End)
        f.highlight = f.last_row
        f.highlight_seen = !f.last_row.nil?
        f.cursor_moved = true
        f.changed = true
        step_activation(ctx, f.last_row)
      end
      if f.focused
        ctx.input.consume_key(KeyCode::Up) if f.up
        ctx.input.consume_key(KeyCode::Down) if f.down
        ctx.input.consume_key(KeyCode::Left) if f.left
        ctx.input.consume_key(KeyCode::Right) if f.right
        ctx.input.consume_key(KeyCode::Home) if f.home
        ctx.input.consume_key(KeyCode::Enter) if f.enter
        ctx.input.consume_key(KeyCode::Space) if f.space
      end
      f.highlight = nil if f.highlight && !f.highlight_seen
      ctx.memory.data.set_string(f.cursor_cell,
        f.highlight.try(&.value.to_s(16)) || "")
      # Focusable-ONLY sense: never a click candidate (row clicks stay
      # with the rows), but it keeps the held focus alive through
      # end_frame's dead-man's switch and gives Tab/arrow focus
      # navigation a target rect.
      rect = f.bounds ||
             Rect.from_min_size(ui.cursor, Vec2.new(ui.available_width, 0.0))
      ui.interact(rect, f.focus_id, Sense::Focusable)
      ctx.request_repaint if f.changed
    end

    # A collapsible branch. Clicking the row (or Enter/Space on the
    # cursor) toggles it; `selected` paints the row with the selection
    # fill; the block lays out the children (already indented by
    # `style.spacing.indent`). `icon`/`icon_open` draw before the label
    # (closed/open look — folder vs folder-open). `menu`, when set,
    # opens it on a secondary press over the row (the states inspector
    # offers state switching on any widget row this way).
    def node(text : String, selected : Bool = false,
             default_open : Bool = false, icon : Svg? = nil,
             icon_open : Svg? = nil, menu : (Ui ->)? = nil,
             dimmed : Bool = false, on_click : (->)? = nil,
             &block : self ->) : Nil
      ui = @ui.not_nil!
      f = @frame.not_nil!
      ctx = ui.ctx
      node_id = @path_prefix.child(Id.from(text).value)

      open = ctx.memory.data.get_bool(node_id, default_open)
      if f.expand_all && !open
        open = true
        ctx.memory.data.set_bool(node_id, true)
        ctx.request_repaint
      elsif f.collapse_all && open
        open = false
        ctx.memory.data.set_bool(node_id, false)
        ctx.request_repaint
      end

      render_row(ui, node_id, text, icon, icon_open, open, selected,
        menu: menu, dimmed: dimmed) do
        ctx.memory.data.set_bool(node_id, !open)
        ctx.request_repaint
        # The caller's row-activation hook (the states inspector marks
        # the row's element as inspecting) — same triggers as a leaf's
        # click block: click and Enter/Space on the cursor row.
        on_click.try &.call
      end
      # The toggle (click/Enter, or Left/Right inside the row handler)
      # rewrote the cell — re-read before deciding to render children.
      open = ctx.memory.data.get_bool(node_id, open)

      if open
        child = TreeView.new("", @depth + 1, node_id, f)
        child.show_indented(ui)
        yield child
      end
    end

    # A leaf row — no children; the block is its click handler (fired
    # by a click and by Enter/Space on the cursor row). `icon` draws
    # before the label. `menu`, when set, opens it on a secondary press
    # over the row.
    def leaf(text : String, selected : Bool = false, icon : Svg? = nil,
             menu : (Ui ->)? = nil, dimmed : Bool = false,
             &on_click : ->) : Nil
      ui = @ui.not_nil!
      node_id = @path_prefix.child(Id.from(text).value)
      render_row(ui, node_id, text, icon, nil, nil, selected,
        leaf_row: true, menu: menu, dimmed: dimmed) do
        on_click.call
      end
    end

    # :nodoc: entry point for nested children (binds the parent Ui).
    def show_indented(ui : Ui) : Nil
      @ui = ui
      @path_prefix = @base_id
    end

    @ui : Ui?
    @path_prefix : Id = Id.from("tree")

    # The id of the row's enclosing node (nil for root-level rows) —
    # the child tree's path prefix IS the parent's node id.
    private def parent_row_id : Id?
      @depth.zero? ? nil : @path_prefix
    end

    # Shared row pipeline for nodes and leaves: layout + interact, the
    # keyboard walk, the click verdict, the paint, and the traversal
    # bookkeeping. `open` is nil for leaves; `on_activate` runs the
    # row's action (toggle / leaf click) on click or Enter/Space.
    private def render_row(ui : Ui, node_id : Id, text : String,
                           icon : Svg?, icon_open : Svg?, open : Bool?,
                           selected : Bool, leaf_row : Bool = false,
                           menu : (Ui ->)? = nil, dimmed : Bool = false,
                           &on_activate : ->) : Nil
      ctx = ui.ctx
      f = @frame.not_nil!

      line_h = {ui.style.font_size * Fonts::LINE_H_FACTOR,
        ui.style.spacing.interact_size.y}.max
      indent = @depth * ui.style.spacing.indent
      rect = ui.allocate_at_least(
        Vec2.new(ui.max_rect.width - indent, line_h))
      # The row BAND spans to the region's right edge whatever the
      # depth: indentation insets the CONTENT (arrow/icon/label), not
      # the selection/hover fill — a Finder/GTK list paints full-width
      # bands. The old `rect.width - indent` width made the band lose
      # one indent on the right per nesting level, so deep rows showed
      # a selection rectangle visibly shorter than the text.
      row = Rect.from_min_size(Pos2.new(rect.left + indent, rect.top),
        Vec2.new({ui.max_rect.right - (rect.left + indent), 0.0}.max,
          line_h))
      response = ui.interact(row, node_id, Sense.click)
      # The row's optional context menu: the same one-menu rule every
      # widget's Response#context_menu follows (a secondary press over
      # the row opens it at the pointer).
      response.context_menu { |menu_ui| menu.not_nil!.call(menu_ui) } if menu

      highlighted = f.highlight == node_id
      # The leaf's click handler, reachable by the key walk
      # (nodes never auto-activate — their click toggles the branch).
      f.handlers[node_id.value] = on_activate if leaf_row

      # The Down walk claims rows AFTER the cursor (the previously
      # rendered row): the row that follows the cursor takes it — and
      # the FIRST row claims it when there is no cursor yet.
      if f.down && f.prev_row == f.highlight
        f.down = false
        ctx.input.consume_key(KeyCode::Down)
        f.highlight = node_id
        highlighted = true
        f.cursor_moved = true
        f.changed = true
        step_activation(ctx, node_id)
      end
      # Home lands on the first rendered row.
      if f.home && f.prev_row.nil?
        f.home = false
        ctx.input.consume_key(KeyCode::Home)
        f.highlight = node_id
        highlighted = true
        f.cursor_moved = true
        f.changed = true
        step_activation(ctx, node_id)
      end

      activated = false
      if highlighted
        f.highlight_seen = true
        if f.up
          f.up = false
          ctx.input.consume_key(KeyCode::Up)
          if (prev = f.prev_row)
            f.highlight = prev
            f.cursor_moved = true
          end
          f.changed = true
          step_activation(ctx, f.highlight)
        elsif f.left
          f.left = false
          ctx.input.consume_key(KeyCode::Left)
          if open == true # open branch: close
            ctx.memory.data.set_bool(node_id, false)
          elsif (parent = parent_row_id) # leaf/closed: jump to parent
            f.highlight = parent
            f.cursor_moved = true
          end
          f.changed = true
        elsif f.right
          f.right = false
          ctx.input.consume_key(KeyCode::Right)
          if open == false # closed branch: open
            ctx.memory.data.set_bool(node_id, true)
          else # open branch or leaf: step to the next row
            f.down = true
          end
          f.changed = true
        elsif f.enter
          f.enter = false
          ctx.input.consume_key(KeyCode::Enter)
          activated = true
          f.changed = true
        elsif f.space
          f.space = false
          ctx.input.consume_key(KeyCode::Space)
          activated = true
          f.changed = true
        end
      end

      if response.clicked?
        ctx.memory.focus.request(f.focus_id)
        f.highlight = node_id
        f.highlight_seen = true # the row rendered — keep the new cursor
        f.cursor_moved = true
        activated = true
        f.changed = true
      end

      # A direct activation (click, Enter, Space) — the confirm path in
      # both modes.
      on_activate.call if activated

      glyph = case open
              when true then icon_open || icon
              else icon
              end
      paint_row(ui, row, text, glyph, open, highlighted, selected,
        response.hovered?, f.focused, f.dashed_cursor, dimmed)

      f.prev_row = node_id
      f.last_row = node_id
      f.row_rects[node_id.value] = row
      f.bounds = (b = f.bounds) ? b.union(row) : row
    end

    # The walk landed the cursor on `target`. In :immediate the row
    # ACTIVATES right away (its click handler — the leaf turns
    # selected/blue, like a click). In :default the ring only MARKS the
    # future active element — activation stays with Enter/Space/click
    # (the classic behavior); nodes never auto-activate in either mode
    # (their click toggles the branch). The mode comes from the shared
    # frame — render_row runs on nested child instances whose own
    # @scroll_mode is not the root's.
    private def step_activation(ctx : Context, target : Id?) : Nil
      return unless target
      f = @frame.not_nil!
      return if f.dashed_cursor
      if (h = f.handlers[target.value]?)
        h.call
        f.changed = true
      end
    end

    private def paint_row(ui : Ui, row : Rect, text : String, glyph : Svg?,
                          open : Bool?, highlighted : Bool, selected : Bool,
                          hovered : Bool, focused : Bool,
                          dashed : Bool = false, dimmed : Bool = false) : Nil
      ctx = ui.ctx
      f = @frame.not_nil!
      v = ui.style.visuals
      font_size = ui.style.font_size

      if selected
        ui.painter.rect(row, 3.0, v.selection_fill)
      elsif hovered
        ui.painter.rect(row, 3.0, v.fade_color(v.selection_fill, 0.4))
      end
      if highlighted
        if focused && dashed
          # The DASHED cursor ring (default mode) — GTK's focus outline
          # on the cursor row, gliding between rows. It marks the
          # FUTURE active element: the row activates only on Enter/
          # Space/click, never by itself.
          min = ctx.memory.data.get_vec2(
            f.scroll_id.child(RING_MIN_SALT), RING_NONE)
          ring = if min == RING_NONE
            row
          else
            size = ctx.memory.data.get_vec2(
              f.scroll_id.child(RING_SIZE_SALT), row.size)
            Rect.from_min_size(Pos2.new(min.x, min.y), size)
          end
          ui.painter.add(RectCmd.new(ui.painter.clip, ring, 3.0, nil,
            v.text_color, 1.0, stroke_style: :dashed))
        else
          # The plain cursor tint: the :immediate mode's whole cursor
          # look (the leaf itself turns selected/blue on activation),
          # and the default mode's row before the tree gains focus.
          ui.painter.rect(row, 3.0, v.fade_color(v.selection_fill, 0.25))
        end
      end

      # Toggle arrow (or a dot for leaves), optional icon, then label.
      # A dimmed row (no state switching under it — the states
      # inspector) paints the arrow + label in gray.
      text_color = dimmed ? v.fade_color(v.text_color, 0.45) : v.text_color
      arrow = open.nil? ? "•" : (open ? "▾" : "▸")
      family = ui.style.font_family
      ui.painter.text(Pos2.new(row.left + 2.0, row.center.y),
        arrow, font_size, text_color, family: family)
      x = row.left + 20.0
      if glyph
        isize = {font_size * 1.1, 12.0}.max
        glyph.paint(ui, Rect.from_min_size(
          Pos2.new(x, row.center.y - isize / 2.0), Vec2.new(isize, isize)))
        x += isize + 6.0
      end
      ui.painter.text(Pos2.new(x, row.center.y),
        text, font_size, text_color, family: family,
        # CSS `overflow: hidden` + `text-overflow: ellipsis` for the
        # row: a label longer than the band's remainder (the states
        # inspector's raw-markup rows are long) fits with an ellipsis
        # instead of painting past the selection rectangle.
        max_width: {row.right - x, 0.0}.max)
    end

    private def container_response(ui : Ui) : Response
      f = @frame.not_nil!
      resp = Response.container(ui.ctx, @base_id,
        f.bounds || Rect.from_min_size(Pos2.zero, Vec2.zero))
      resp.mark_changed if f.changed
      resp
    end

    FOCUS_SALT  = 0x7EE1_u64  # "tree"
    CURSOR_SALT = 0xC0_u64    # cursor
    SCROLL_SALT = 0x5C0_u64   # the internal viewport (offset/content)
    SMOOTH_SALT = 0x540B_u64  # eased-reveal target (NaN = none)
    VKIN_SALT   = 0x03_u64    # vertical kinetic velocity (px/s)
    RING_MIN_SALT  = 0x21_u64 # gliding ring: animated min corner
    RING_SIZE_SALT = 0x22_u64 # gliding ring: animated size
    # Sentinel "no ring stored" (Rect coordinates are always on-screen
    # positive; a NaN-less Vec2 needs an impossible value).
    RING_NONE = Vec2.new(-1.0e30, -1.0e30)
    # Default-mode easing rates (1/s): the viewport reveal and the
    # dashed-ring glide.
    SMOOTH_RATE = 12.0
    RING_RATE   = 18.0
  end
end
