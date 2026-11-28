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
                   @frame : Frame? = nil)
      @base_id = Id.from("tree/#{id}") if @depth.zero?
    end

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

      def initialize(@focus_id : Id, @cursor_cell : Id)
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
      if @depth.zero?
        @frame = start_frame(ui)
        yield self
        finish_frame(ui, @frame.not_nil!)
      else
        yield self # nested child: frame already bound by the parent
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
      frame = Frame.new(focus_id, cursor_cell)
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
        f.changed = true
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
    # (closed/open look — folder vs folder-open).
    def node(text : String, selected : Bool = false,
             default_open : Bool = false, icon : Svg? = nil,
             icon_open : Svg? = nil, &block : self ->) : Nil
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

      render_row(ui, node_id, text, icon, icon_open, open, selected) do
        ctx.memory.data.set_bool(node_id, !open)
        ctx.request_repaint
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
    # before the label.
    def leaf(text : String, selected : Bool = false, icon : Svg? = nil,
             &on_click : ->) : Nil
      ui = @ui.not_nil!
      node_id = @path_prefix.child(Id.from(text).value)
      render_row(ui, node_id, text, icon, nil, nil, selected) do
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
                           selected : Bool, &on_activate : ->) : Nil
      ctx = ui.ctx
      f = @frame.not_nil!

      line_h = {ui.style.font_size * Fonts::LINE_H_FACTOR,
        ui.style.spacing.interact_size.y}.max
      indent = @depth * ui.style.spacing.indent
      rect = ui.allocate_at_least(
        Vec2.new(ui.max_rect.width - indent, line_h))
      row = Rect.from_min_size(Pos2.new(rect.left + indent, rect.top),
        Vec2.new({rect.width - indent, 0.0}.max, line_h))
      response = ui.interact(row, node_id, Sense.click)

      highlighted = f.highlight == node_id

      # The Down walk claims rows AFTER the cursor (the previously
      # rendered row): the row that follows the cursor takes it — and
      # the FIRST row claims it when there is no cursor yet.
      if f.down && f.prev_row == f.highlight
        f.down = false
        ctx.input.consume_key(KeyCode::Down)
        f.highlight = node_id
        highlighted = true
        f.changed = true
      end
      # Home lands on the first rendered row.
      if f.home && f.prev_row.nil?
        f.home = false
        ctx.input.consume_key(KeyCode::Home)
        f.highlight = node_id
        highlighted = true
        f.changed = true
      end

      activated = false
      if highlighted
        f.highlight_seen = true
        if f.up
          f.up = false
          ctx.input.consume_key(KeyCode::Up)
          f.highlight = f.prev_row if f.prev_row
          f.changed = true
        elsif f.left
          f.left = false
          ctx.input.consume_key(KeyCode::Left)
          if open == true # open branch: close
            ctx.memory.data.set_bool(node_id, false)
          elsif (parent = parent_row_id) # leaf/closed: jump to parent
            f.highlight = parent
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
        activated = true
        f.changed = true
      end

      on_activate.call if activated

      glyph = case open
              when true then icon_open || icon
              else icon
              end
      paint_row(ui, row, text, glyph, open, highlighted, selected,
        response.hovered?, f.focused)

      f.prev_row = node_id
      f.last_row = node_id
      f.bounds = (b = f.bounds) ? b.union(row) : row
    end

    private def paint_row(ui : Ui, row : Rect, text : String, glyph : Svg?,
                          open : Bool?, highlighted : Bool, selected : Bool,
                          hovered : Bool, focused : Bool) : Nil
      v = ui.style.visuals
      font_size = ui.style.font_size

      if selected
        ui.painter.rect(row, 3.0, v.selection_fill)
      elsif hovered
        ui.painter.rect(row, 3.0, v.fade_color(v.selection_fill, 0.4))
      end
      if highlighted
        if focused
          # The cursor ring (GTK: a focus outline on the cursor row).
          ui.painter.rect(row, 3.0, nil, v.text_color, 1.0)
        else
          ui.painter.rect(row, 3.0, v.fade_color(v.selection_fill, 0.25))
        end
      end

      # Toggle arrow (or a dot for leaves), optional icon, then label.
      arrow = open.nil? ? "•" : (open ? "▾" : "▸")
      family = ui.style.font_family
      ui.painter.text(Pos2.new(row.left + 2.0, row.center.y),
        arrow, font_size, v.text_color, family: family)
      x = row.left + 20.0
      if glyph
        isize = {font_size * 1.1, 12.0}.max
        glyph.paint(ui, Rect.from_min_size(
          Pos2.new(x, row.center.y - isize / 2.0), Vec2.new(isize, isize)))
        x += isize + 6.0
      end
      ui.painter.text(Pos2.new(x, row.center.y),
        text, font_size, v.text_color, family: family)
    end

    private def container_response(ui : Ui) : Response
      f = @frame.not_nil!
      resp = Response.container(ui.ctx, @base_id,
        f.bounds || Rect.from_min_size(Pos2.zero, Vec2.zero))
      resp.mark_changed if f.changed
      resp
    end

    FOCUS_SALT  = 0x7EE1_u64 # "tree"
    CURSOR_SALT = 0xC0_u64   # cursor
  end
end
