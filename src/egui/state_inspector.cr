# The states inspector: a right-dock TREE of the current page's exml
# markup — every element a row ("card: class=card-list"), the pages
# inspector's twin at widget level. The <state-*> branches are CLICKABLE
# leaves: a click writes the slot the render gate reads (the same
# Runtime, the same slot) — the debug path equals the production path.
# If a branch will not flip from the panel, it will not flip from a
# controller either, and the bug is right there to see.
#
# The tree comes from Exml::StateDebug (Renderer#render_routes fills it
# from a static subtree walk — branches under inactive state-gates
# included, so the panel can flip a parent and watch the hidden
# children appear). The ACTIVE branch row is selected-filled; the
# tree renders one frame late (it pumps before the app) — the same
# last-frame contract the pages inspector has with the router.
#
# Opened by the «Inspect States» row the element inspector appends to
# the widget context menu (Inspector#render_menu_tail, next to «Inspect
# Pages») or F11; hidden until then. Panel appearance/docking/resize
# math: BaseInspector.
module Egui
  class StateInspector < BaseInspector
    # The right-dock column (the pages inspector's tree is 220 wide).
    PANEL_W = 260.0
    # The bottom-dock strip height.
    PANEL_H = 260.0
    # Header geometry: the ✕ cell, right-pinned like the pages
    # inspector's close button.
    CLOSE_W = 26.0
    CLOSE_H = 26.0

    def initialize(ctx : Context)
      super(ctx)
      # Hidden until invoked — the context-menu row / F11 is the way in.
      @open = false
      # The last frame's page-set signature: a change means navigation,
      # the next panel frame force-expands the whole tree.
      @last_pages = nil.as(String?)
    end

    def panel_key : String
      "states_inspector"
    end

    def panel_width : Float64
      PANEL_W
    end

    def panel_height : Float64
      PANEL_H
    end

    # F11 flips the panel (the element inspector's F12 twin).
    def before_update : Nil
      self.open = !@open if @ctx.input.consume_key(KeyCode::F11)
      super
    end

    # The pick highlight lives exactly as long as the panel does:
    # closing (✕ / F11 / programmatic) drops the persistent
    # set_inspecting_element mark — otherwise the overlay would stay
    # lit over the app forever, with no panel around to explain it.
    def open=(value : Bool) : Bool
      was = @open
      @open = value
      @ctx.clear_inspecting if was && !value
      value
    end

    # The header row: the panel title with the stateful-component
    # count, the ✕ pinned to the right edge.
    def render_header(ui : Ui) : Nil
      ui.horizontal do |row|
        row.label("States")
        n = @ctx.state_debug.rows.size
        row.label("(#{n})") if n > 0
        s = row.style.spacing.item_spacing.x
        gap = {row.available_width - CLOSE_W - s, 0.0}.max
        row.allocate_space(Vec2.new(gap, 0.0))
        if row.add_sized(Vec2.new(CLOSE_W, CLOSE_H),
             Button.new("", id: "states_inspector_close")
               .icon(Icon.from_file(:lucide, :x,
                 tint: row.style.visuals.text_color))).clicked?
          self.open = false
        end
      end
    end

    # The body: the page's markup tree. Structural nodes collapse/
    # expand; a <state-*> branch is a LEAF — clicking it sets the state
    # slot to the branch's word, and the ACTIVE branch row carries the
    # selection fill (the gate's own fallback applies: an unset or
    # out-of-vocabulary slot reads as "present").
    #
    # Navigating to another page re-expands the WHOLE tree: the rows
    # are fresh markup, nothing the user collapsed on the previous
    # page matters anymore.
    def render_body(ui : Ui) : Nil
      dbg = @ctx.state_debug
      rt = dbg.rt
      if rt.nil? || dbg.trees.empty?
        ui.label("No exml markup — the current page declares no widgets.")
        @last_pages = nil
        return
      end

      sig = dbg.trees.map(&.text).join("|")
      page_changed = sig != @last_pages
      @last_pages = sig

      ui.tree_view("states", scroll_mode: :immediate) do |tree|
        # first thing in the block (the API contract): one frame of
        # force-open for every branch on a page transition
        tree.expand_all if page_changed
        dbg.trees.each do |page_tree|
          tree.node(page_tree.text, default_open: true) do |sub|
            render_tree_nodes(sub, page_tree.children, rt)
          end
        end
      end
    end

    private def render_tree_nodes(tree : Egui::TreeView,
                                  nodes : Array(Exml::StateDebug::TreeNode),
                                  rt : Exml::Runtime) : Nil
      nodes.each do |tn|
        # Row activation (click / Enter / cursor) lights the element up
        # on screen FIRST — then whatever the row itself does (a state
        # leaf flips the slot, a node toggles the branch).
        pick = ->{ inspect_element(tn, rt) }
        if (word = tn.word) && (slot = slot_of(tn, rt))
          # a state branch: always switchable — full-contrast row; a
          # PINNED slot (the debug override holds it) is marked
          row_text = tn.text
          if @ctx.state_debug.pins[slot]?
            row_text = "#{tn.text} (pin)"
          end
          raw = rt.string(slot)
          current = Egui::Exml::STATE_WORDS.includes?(raw) ? raw : "present"
          tree.leaf(row_text, selected: current == word,
                    menu: row_menu(tn, rt)) do
            pick.call
            set_state(rt, slot, word)
          end
        else
          # a structural row: gray when its subtree carries no state
          # markup — "nothing to switch here" reads at a glance
          dimmed = scopes_under(tn, rt).empty?
          tree.node(tn.text, default_open: true, dimmed: dimmed,
                    menu: row_menu(tn, rt), on_click: pick) do |sub|
            render_tree_nodes(sub, tn.children, rt)
          end
        end
      end
    end

    # The row's context menu (a secondary press over it): every state
    # transition reachable in its subtree — "devices: empty" rows, the
    # current one marked "* ". A row with no state markup in its
    # subtree shows a single grayed "unavailable" item: obvious that
    # there is nothing to switch, not a silent no-op.
    private def row_menu(tn : Exml::StateDebug::TreeNode,
                         rt : Exml::Runtime) : (Ui ->)
      ->(menu_ui : Ui) do
        entries = row_menu_entries(tn, rt)
        if entries.empty?
          menu_ui.menu_item("unavailable", enabled: false)
        else
          entries.each do |e|
            menu_ui.menu_item(e.label) { set_state(rt, e.slot, e.word) }
          end
        end
      end
    end

    # One clickable menu row: the label shown, the slot + word written
    # on a click.
    record MenuEntry, label : String, slot : String, word : String

    # The transitions a row offers: every distinct state scope its
    # subtree carries (its own branch included), each declared word as
    # "key: word" — the EFFECTIVE current value (the gate's fallback
    # applies) carries the "* " mark. Empty for stateless rows.
    def row_menu_entries(tn : Exml::StateDebug::TreeNode,
                         rt : Exml::Runtime) : Array(MenuEntry)
      entries = [] of MenuEntry
      scopes_under(tn, rt).each do |slot|
        row = @ctx.state_debug.rows[slot]?
        next unless row
        raw = rt.string(slot)
        current = Egui::Exml::STATE_WORDS.includes?(raw) ? raw : "present"
        row.words.each do |w|
          mark = w == current ? "* " : ""
          entries << MenuEntry.new("#{mark}#{row.label}: #{w}", slot, w)
        end
      end
      entries
    end

    # The distinct state slots below a tree node (its own branch
    # included), outermost first.
    private def scopes_under(tn : Exml::StateDebug::TreeNode,
                             rt : Exml::Runtime) : Array(String)
      scopes = [] of String
      visit = uninitialized Exml::StateDebug::TreeNode -> Nil
      visit = ->(n : Exml::StateDebug::TreeNode) do
        if n.word && (slot = slot_of(n, rt)) && !scopes.includes?(slot)
          scopes << slot
        end
        n.children.each { |c| visit.call(c) }
      end
      visit.call(tn)
      scopes
    end

    # Light the row's markup element up on screen (Context#
    # set_inspecting_element): its id string — the explicit id= attr
    # interpolated, else the element's path, exactly what the exml
    # renderers key widgets by. The overlay paints at THIS frame's
    # end (the panel renders before the app, and the element's REGION
    # is recorded during the app's render — same frame) and stays
    # until another pick replaces it — flip states, navigate, the
    # element stays lit wherever it renders; CLOSING the panel drops
    # it (see #open=).
    private def inspect_element(tn : Exml::StateDebug::TreeNode,
                                rt : Exml::Runtime) : Nil
      return unless open? # the pick only exists while the panel is open
      raw = tn.id_attr || tn.path
      id = rt.interpolate(raw)
      return if id.empty?
      @ctx.set_inspecting_element(id)
    end

    # The slot a branch's gate reads: `in="devices"` → "devices_state"
    # (interpolated against the live runtime — in= may be a {slot});
    # a bare branch → the page-level "state".
    private def slot_of(tn : Exml::StateDebug::TreeNode,
                        rt : Exml::Runtime) : String?
      if (raw_key = tn.key)
        key = rt.interpolate(raw_key)
        key.empty? ? nil : "#{key}_state"
      else
        "state"
      end
    end

    # Write a state slot — the leaf click's / menu item's action,
    # public so the spec (and any app embedding the panel) drives the
    # exact same path. The write also PINS the value (StateDebug#pins,
    # reapplied by the renderer after the app's per-frame publish): a
    # controller republishing the slot every frame would otherwise
    # mask it — the click would "do nothing". Picking the same word
    # again RELEASES the pin: the controller's value flows back.
    def set_state(rt : Exml::Runtime, slot : String, word : String) : Nil
      pins = @ctx.state_debug.pins
      if pins[slot]? == word
        pins.delete(slot)
      else
        pins[slot] = word
      end
      rt.strings[slot] = word # this frame sees it immediately
      @ctx.request_repaint
    end
  end
end