# The runtime widget inspector (no upstream counterpart; the closest
# egui has is `ctx.debug_on_hover`). Chrome-DevTools-lite, scoped to
# exactly two edit targets:
#
# * the "Element" tab — per-element style overrides
#   (`Context#id_style_overrides`, the top cascade layer; state bags
#   exactly like class rules — the same Base/Hover/Active switch);
# * the "Class" tab — the class rules of the active `StyleSheet`
#   (`StyleSheet#rule`, persistable by the app).
#
# No widget tree, no parents: a widget's identity is its `Id` — the
# explicit one (`Button.new("OK", id: "save")`) or the silent auto id
# every widget gets (displayed as a random-looking 6-char name,
# `Id#short_label`).
#
# Which properties exist is declared by the widgets themselves
# (`Widget#style_properties`) — this file is generic: it renders
# whatever the declarations say, and shows "no stylable properties"
# for widgets that declare none.
#
# Frame hooks (driven by the backend / Context#end_frame):
#
#   begin_frame → #before_update   (F12 + pick detect; the panel
#                                  placement / window resize arithmetic
#                                  is the shared BaseInspector behavior)
#   app.update
#   Context#end_frame → #after_update  (pick menu, dock menu, color
#                                      popup, highlight) — after ALL
#                                      app content, the deferred central
#                                      panel included, so the pick
#                                      decision sees every context menu
#                                      the app opened this frame.
#
# The panel's appearance, layer, dock state and resize math live in
# BaseInspector (base_inspector.cr) — the pages inspector
# (pages_inspector.cr) inherits the same behavior.

module Egui
  class Inspector < BaseInspector
    # Everything the inspector needs to know about a widget that
    # interacted this frame — recorded from `Context#interact` (the
    # `current_widget` set by `Ui#add`).
    class WidgetMeta
      getter id : Id                 # the interact id the meta was recorded for
      getter kind : String           # short class name ("Button")
      # The widget's live class chain (base + scoped path, most
      # specific last — see `Widget#style_classes`): rules of EVERY
      # path apply, so edits to "button" reach a button in a sidebar
      # through "sidebar.button".
      getter style_classes : Array(String)
      # The most specific class (chain head) — what the pick menu and
      # the Element→Class jump show.
      getter display_class : String?
      getter props : Array(StyleProp)
      getter id_name : String?      # explicit id, if any
      getter label : String?        # text-ish human label

      def initialize(@id : Id, widget : Widget, ctx : Context)
        @kind = widget.inspector_kind
        @style_classes = widget.style_classes(ctx)
        @display_class = @style_classes.last?
        @props = widget.style_properties
        @id_name = widget.id_name
        @label = widget.inspector_label
      end
    end

    # The StyledPart behind the panel's own header tab cells (see
    # widgets/styled_part.cr): the cells are paint-in-place — fixed-size
    # rects + painter calls, not `Ui#add` — so without a part the
    # inspector records no meta for them and a right-click pick opened
    # an EMPTY menu. The part gives the cells a kind, the
    # `inspector.tab` class and its keys, read through the same cascade
    # (class rules + per-element overrides) as real widgets.
    class TabPart < StyledPart
      def initialize(label : String)
        super("InspectorTab", TAB_CLASS, [
          StyleProp.new("background", :color, states: true),
          StyleProp.new("text_color", :color),
          StyleProp.new("underline_color", :color),
        ], label)
      end

      # The cells resolve their class rules against the APP's sheet:
      # the customization contract is the app-facing
      # `ctx.stylesheet.rule("inspector.tab", …)`, which must keep
      # working even though the panel's chrome renders under
      # #INSPECTOR_THEME (Context#with_theme swaps the ACTIVE sheet to
      # the DevTools one while the panel draws).
      protected def vars_bag(ctx : Context, id : Id, scope : String?,
                             state : String?) : StyleVars
        if (path = effective_class(scope))
          ctx.app_stylesheet.resolve(path, state)
        else
          StyleVars.new
        end
      end
    end

    # The color popup's edit target: which key of which scope (element
    # override — optionally state-scoped — or class rule) the open
    # ColorPicker writes to.
    private struct ColorTarget
      getter prop : StyleProp
      getter element_id : Id?
      getter element_state : String?
      getter class_path : String?
      getter class_state : String?

      def initialize(@prop, @element_id = nil, @element_state = nil,
                     @class_path = nil, @class_state = nil)
      end
    end

    PICK_MENU  = "inspector_pick"
    # The StyleSheet class of the panel's own header tab cells — they are
    # paint-in-place (see TabPart below), and the class keeps them
    # restylable like any app widget: `ctx.stylesheet.rule("inspector.tab", …)`.
    TAB_CLASS  = "inspector.tab"
    COLOR_POP  = "inspector_color"
    EXPORT_POP = "inspector_export"
    DOCK_MENU  = "inspector_dock"
    # The bottom strip: the header's FOUR rows (actions / Type / Device
    # / tabs) plus a usable slice of the tab body — the body scrolls,
    # the rows stay pinned.
    PANEL_H    = 270.0
    # Default width of the right column (the bottom strip is PANEL_H):
    # wide enough for the header's action cluster (tabs + Export + ⚙ +
    # ✕ + gaps) even after the panel padding and the scrollbar strip
    # the panel's auto-scroll reserves. Exact budget: interior =
    # PANEL_W − 2×10 window padding − 8 reserved scrollbar strip; the
    # header needs 2×TAB_W + 2 tab gaps + EXPORT_W + MENU_W + CLOSE_W +
    # 3 cluster gaps (+8 item spacing each) = 402 → 430 leaves the
    # spacer's gap non-negative (one notch tighter and the ✕ cell wraps
    # to the next row).
    PANEL_W    = 430.0
    # The width with a live .ecss session: the header adds the «Сохранить»
    # button (SAVE_W + its item-spacing gap) before Export.
    PANEL_W_SAVE = 538.0
    LABEL_W    = 130.0
    # Header geometry: equal-width tab cells (the "Class"/"Element"
    # pair reads as one control) and the right-pinned action cluster.
    TAB_W      = 80.0
    TAB_H      = 26.0
    SAVE_W     = 100.0
    EXPORT_W   = 150.0
    MENU_W     = 26.0
    CLOSE_W    = 26.0
    # Property table geometry: fixed columns keep every row aligned —
    # the override marker, the property name, then the editor cells.
    MARK_W     = 22.0
    ROW_H      = 20.0
    # Content inset from a table rule (the TableView idiom,
    # table_view.cr): the rules ride the cell boundaries' gap and every
    # cell's content stands PAD_X away from the rule it faces — text
    # can never touch a border. The old table captured flow-cursor
    # positions mid-row and painted the rules right ON them: the name
    # text sat flush on the vertical rule (0 px), the header titles on
    # their own magic +2 px.
    PAD_X      = 6.0
    # The header's "Value" title cell — wide enough for the title, its
    # x is what matters (it pins the value column's content edge).
    VALUE_W    = 120.0
    # The device-emulation row between the actions and the tabs: the
    # Type select fits "Desktop", the Device select fits
    # "iphone-15-pro-max" plus the dropdown arrow.
    TYPE_SEL_W   = 100.0
    DEVICE_SEL_W = 160.0
    # The inspector panel rides its own layer above app windows —
    # see BaseInspector::PANEL_Z and #layer; this class keeps only the
    # HIGHLIGHT layer constants below.
    # The orange selection outline. It rides a layer ABOVE app windows
    # (z=50) so a selected widget is clearly marked, but BELOW the
    # inspector panel (z=98), popups/modals (99) and tooltips (100) —
    # the outline must never paint over the very tools that edit the
    # widget (the panel itself, the color picker, the export modal).
    HIGHLIGHT_Z     = 60
    HIGHLIGHT_COLOR = Color32.rgb(255, 149, 0)

    getter selected : Id?
    property tab : Symbol                 # :class | :element | :store
    # The exml store to expose on the Store tab (velour-components.md,
    # этап 7): slots with live editing (a write bumps the slot version —
    # the этап-3 auto-repaint shows the edit the next frame), computed
    # slots read-only, and the last lint run's lines mentioning each
    # slot (who reads/writes it). The app attaches its runtime:
    # `ctx.inspector.store = rt`.
    property store : Egui::Exml::Runtime? = nil
    # dock / open live in BaseInspector (the shared panel behavior);
    # closing here additionally drops the selection (see #open=).
    property? export_open : Bool
    property export_text : String

    # Recording switch (see #record_meta): specs and `inspector: :on`
    # keep the default; the sokol driver turns it OFF for production
    # `inspector: :hidden` apps — the "panel on F12" mode must not pay
    # for metadata nobody reads. F12, a right-click pick and the pick's
    # menus while they stay open re-enable the flow per frame
    # (#before_update runs before the frame's widgets, so both are
    # known when the records would happen).
    property? recording : Bool = true

    # nil = this frame recorded nothing (the :hidden steady frame):
    # materialized lazily by #record_meta, rotated into @prev_meta by
    # #begin_frame.
    @prev_meta : Hash(Id, WidgetMeta)? = nil
    @meta : Hash(Id, WidgetMeta)? = nil
    @pending_pick : {Array(Id), Pos2}?
    @pick_targets : Array(Id) = [] of Id
    # The context menu the current @pick_targets belong to (see
    # #render_menu_tail): keeps the «Inspect …» tail stable across the
    # frames a menu stays open, and stops a stale list from an earlier
    # pick leaking into a freshly opened one.
    @tail_menu : String? = nil
    @last_selected_meta : WidgetMeta?
    # The "Class" tab's selected class. Linked to the Element tab:
    # switching to Class jumps to the LAST SELECTED element's class
    # (see #class_sel=), so "pick the element → edit its class" is one
    # motion, not a manual hunt through the class combo.
    property class_sel : String?
    @class_state : String?
    @element_state : String?
    @color_target : ColorTarget?
    @color_anchor : Pos2
    @dock_rect : Rect    # last frame's dock-menu button rect (popup anchor)

    def initialize(@ctx : Context)
      super
      # Class tab by default: rules are the usual edit target, elements
      # only after an explicit pick (which flips the tab — see #selected=).
      @tab = :class
      @export_open = false
      @export_text = ""
      @color_anchor = Pos2.zero
      @dock_rect = Rect.from_min_size(Pos2.zero, Vec2.zero)
    end

    # --- frame hooks -------------------------------------------------------

    def begin_frame : Nil
      @prev_meta = @meta
      @meta = nil
      @pending_pick = nil
    end

    # Record (id → widget) while the frame runs. LAZY on purpose: the
    # unconditional recording was the #1 steady-frame allocator in
    # production apps (~130 KB/frame in hello — WidgetMeta +
    # style_classes + a ~4.6 KB style_properties array per widget per
    # frame; caught by the alloc log). The data has exactly two
    # consumers, both decided BEFORE the frame's widgets run: the open
    # panel (F12 flips it in #before_update) and the right-click pick
    # (detected in #before_update) — the pick's menus stay a consumer
    # for as long as they are OPEN (#pick_menu_open?): meta_for looks
    # one frame back only, so the «Inspect …» rows of a menu that
    # stopped recording vanished two frames after the press. Frames
    # with none of the three record nothing; the `recording?` flag
    # keeps the specs' plain `inspector_enabled = true` contract
    # recording.
    def record_meta(id : Id, widget : Widget?) : Nil
      return unless widget
      return unless recording? || open? || @pending_pick || pick_menu_open?
      (@meta ||= {} of Id => WidgetMeta)[id] = WidgetMeta.new(id, widget, @ctx)
    end

    # The standalone pick menu, or a widget's own context menu carrying
    # the «Inspect …» tail (see #render_menu_tail), is showing.
    private def pick_menu_open? : Bool
      return true if @ctx.popup_open?(PICK_MENU)
      tm = @tail_menu
      tm ? @ctx.popup_open?(tm) : false
    end

    # Before app.update: F12 and the right-click pick detect are this
    # inspector's own; the panel placement, chrome footprint and window
    # re-fit are the shared BaseInspector behavior (`super`). The panel
    # must bite #available_rect first (right column or bottom strip),
    # before the app's own panels take their share.
    def before_update : Nil
      self.open = !@open if @ctx.input.consume_key(KeyCode::F12)
      super
      if @ctx.input.secondary_pressed? && (pos = @ctx.input.secondary_pos) &&
         !(hits = @ctx.memory.widgets_at(pos)).empty?
        @pending_pick = {hits, pos}
      end
    end

    # --- the panel's identity / geometry (BaseInspector contract) -----

    def panel_key : String
      "inspector"
    end

    # The panel's column width: wider with a live .ecss session (the
    # header's extra «Сохранить» button).
    def panel_width : Float64
      @ctx.ecss ? PANEL_W_SAVE : PANEL_W
    end

    # The bottom strip height — PANEL_H (see the constant's comment).
    def panel_height : Float64
      PANEL_H
    end


    # After app.update — called from Context#end_frame once ALL app
    # content has rendered, including the DEFERRED central panel (a
    # widget's context menu attached there opens its popup only at
    # that point, so the pick decision below must run after it): open
    # the pick menu only when NO popup answered the press — a widget
    # with its own context menu gets the «Inspect …» row appended as
    # that menu's last item instead (see #render_menu_tail). Then the
    # overlays that must paint above everything.
    def after_update : Nil
      if (pk = @pending_pick) && !@ctx.popup_opened_this_frame?
        pop_id = Id.from("popup/#{PICK_MENU}")
        @ctx.memory.areas.set_pos(pop_id, pk[1])
        @ctx.open_popup(PICK_MENU)
        @pick_targets = pk[0]
      end
      @pending_pick = nil
      # Гейты на входе (zero-alloc пол): каждый render_* держит литерал
      # блока для ctx.popup/modal (Proc-аргумент) — замыкание боксится
      # в ПРОЛОГЕ метода, так что ранний `return unless …` внутри всё
      # равно платил 8 Б на кадр. Условия — те же самые первые строки
      # методов; render_color_popup чистит @color_target на промахе —
      # это сохранено (guard `|| @color_target`).
      # The popups ride the panel's own DevTools theme (#with_theme) —
      # the tools must read at night whatever the app's palette is.
      # Data edits inside already route through #app_stylesheet.
      @ctx.with_theme(INSPECTOR_THEME) do
        render_pick_menu if @ctx.popup_open?(PICK_MENU)
        render_dock_menu if @ctx.popup_open?(DOCK_MENU)
        render_color_popup if @ctx.popup_open?(COLOR_POP) || @color_target
        render_export_modal if @export_open
      end
      highlight_selected
    end

    # --- public query API (specs / app introspection) ----------------------

    def meta_for(id : Id) : WidgetMeta?
      @meta.try(&.[id]?) || @prev_meta.try(&.[id]?)
    end

    # Every meta recorded this frame (specs / introspection).
    def meta_values : Array(WidgetMeta)
      @meta.try(&.values) || [] of WidgetMeta
    end

    def selected=(id : Id?) : Id?
      @selected = id
      @last_selected_meta = id ? meta_for(id) : nil
      # A fresh selection starts at the base state — a stale Hover (with
      # every non-state row filtered out) would read as an empty table.
      @element_state = nil
      # Picking stays on the Class tab (the default edit target): the
      # selector jumps to the picked widget's most specific class, so
      # pick → edit its rules in one motion. The Element tab stays a
      # manual switch.
      if (m = @last_selected_meta) && (dc = m.display_class)
        @class_sel = dc
      end
      id
    end

    # Panel visibility (F12 flips it). The backend's `inspector: :hidden`
    # starts closed — enabled but invoked on demand. Closing the panel
    # also drops the selection: the orange outline belongs to the tool,
    # it must not outlive the tool being on screen.
    def open=(flag : Bool) : Bool
      @open = flag
      self.selected = nil unless flag
      flag
    end

    def open? : Bool
      @open
    end

    # Select `id` AND show the panel — the pick menu's action. Picking
    # a widget with the panel hidden must reveal it, not just set the
    # selection (F12 is not the only way back).
    def inspect_widget(id : Id) : Nil
      self.selected = id
      @open = true
    end

    # --- pick menu ----------------------------------------------------------

    # The «Inspect …» rows appended to a widget's OWN context menu — the
    # one-menu rule: a widget never gets two context menus, so while
    # the inspector is enabled its entries ride along as the LAST items
    # of whatever menu the widget already opens (`Response#context_menu`)
    # instead of opening a second popup beside it. On the opening press
    # the rows cover EVERY widget under the pointer (the same list the
    # standalone pick menu shows — right-clicked markdown offers the
    # Markdown root and the RichLabel the clicked block is made of);
    # later frames of the open menu reuse the captured list. The
    # standalone pick menu below only exists for widgets WITHOUT a
    # menu of their own.
    def render_menu_tail(ui : Ui, id : Id, menu_id : String) : Nil
      if (pk = @pending_pick)
        @pick_targets = pk[0]
        @tail_menu = menu_id
        # A popup answered this press — the standalone pick menu must
        # not open on top of it (mirrors the #after_update guard).
        @pending_pick = nil
      end
      targets = @tail_menu == menu_id && !@pick_targets.empty? ? @pick_targets : [id]
      ui.separator
      targets.each do |tid|
        next unless m = meta_for(tid)
        ui.menu_item("Inspect #{m.kind} · #{display_name(tid, m)}") do
          inspect_widget(tid)
        end
      end
      render_pages_entry(ui)
    end

    # The tool-revealing rows appended after the «Inspect …» picks at
    # the bottom of both menus (the widget's own tail and the standalone
    # pick menu): «Inspect Pages» reveals the pages sidebar
    # (pages_inspector.cr) — the app's registered pages as a tree;
    # «Inspect States» reveals the states panel (state_inspector.cr) —
    # every stateful component of the current page with its slot;
    # «Inspect Reviews» reveals the review panel
    # (review_inspector.cr) — the current page's captured reviews.
    private def render_pages_entry(ui : Ui) : Nil
      ui.menu_item("Inspect Pages") do
        @ctx.pages_inspector.open = true
        @ctx.request_repaint
      end
      ui.menu_item("Inspect States") do
        @ctx.state_inspector.open = true
        @ctx.request_repaint
      end
      ui.menu_item("Inspect Reviews") do
        @ctx.review_inspector.open = true
        @ctx.request_repaint
      end
    end

    # One row per widget under the pick point, outermost first: the
    # composite root (Markdown) on top, then its parts (RichLabel,
    # Label, …) — each opens the Element tab for its own id.
    private def render_pick_menu : Nil
      return unless @ctx.popup_open?(PICK_MENU)
      pop_id = Id.from("popup/#{PICK_MENU}")
      anchor = @ctx.memory.areas.pos_for(pop_id, Pos2.zero)
      @ctx.popup(PICK_MENU, anchor, width: 260) do |ui|
        ui.menu_popup_key = PICK_MENU
        @pick_targets.each do |id|
          next unless m = meta_for(id)
          ui.menu_item("Inspect #{m.kind} · #{display_name(id, m)}") do
            inspect_widget(id)
          end
        end
        render_pages_entry(ui)
      end
    end

    # --- export (Copy the live edits into app-ready code) --------------------

    # Build the snippet for the ACTIVE tab and open the modal.
    def open_export : Nil
      @export_text = @tab == :class ? export_class_snippet : export_element_snippet
      @export_open = true
      @ctx.request_repaint
    end

    # The "Element" export: the per-id overrides as the exact
    # `Context#set_id_style` calls that reproduce them — base keys
    # first, then each state overlay. Widgets with an explicit id
    # export the stable `Id.from("…")` form; auto ids export the raw
    # value plus a hint to assign an explicit id in code.
    def export_element_snippet : String
      id = @selected
      return "# Nothing selected — right-click a widget → \"Inspect\"." unless id
      m = meta_for(id) || @last_selected_meta
      return "# Widget not found (no data)." unless m
      id_src = m.id_name ? "Egui::Id.from(#{m.id_name.inspect})" :
                           "Egui::Id.new(0x#{id.value.to_s(16)}_u64)"
      states = @ctx.id_style_overrides[id]?
      String.build do |s|
        s << "# Element style: #{m.kind}"
        s << " «#{m.label}»" if m.label
        s << "\n"
        unless m.id_name
          s << "# (auto id — assign the widget an explicit id: \"…\" to address it in code)\n"
        end
        if states.nil? || states.all? { |_st, bag| bag.empty? }
          s << "# (no per-element edits)\n"
        else
          states.keys.sort_by { |st| st ? 1 : 0 }.each do |st|
            bag = states[st]?
            next if bag.nil? || bag.empty?
            bag.keys.sort.each do |key|
              s << "ctx.set_id_style(#{id_src}, #{key.inspect}, " \
                   "#{style_value_source(bag[key])}"
              s << ", state: #{st.inspect}" if st
              s << ")\n"
            end
          end
        end
      end
    end

    # The "Class" export: the class's own base rule plus every state
    # overlay, as `StyleSheet#rule` calls ready to paste into the app.
    # Selectors come out in the v2 CSS spelling (`.card .label`).
    def export_class_snippet : String
      path = @class_sel || @ctx.app_stylesheet.classes.first?
      return "# No classes." unless path
      String.build do |s|
        s << "# Class style: #{path}\n"
        if (cls = @ctx.app_stylesheet[path]?) && !cls.vars.empty?
          append_rule(s, css_selector(path, nil), cls.vars)
        else
          s << "# (no base rule set — everything inherits from the theme)\n"
        end
        cls.try &.states.each do |state, vars|
          append_rule(s, css_selector(path, state), vars) unless vars.empty?
        end
      end
    end

    # The internal class path (+ optional state) as a v2 CSS selector —
    # `rule()` accepts the spelling and compiles it back to the path.
    private def css_selector(path : String, state : String?) : String
      text = CssSelector.path_to_css(path)
      state ? "#{text}:#{state}" : text
    end

    private def append_rule(io : IO, selector : String, vars : StyleVars) : Nil
      io << "ctx.stylesheet.rule(" << selector.inspect << ", Egui::StyleVars{\n"
      vars.keys.sort.each do |key|
        io << "  " << key.inspect << " => " << style_value_source(vars[key]) << ",\n"
      end
      io << "})\n"
    end

    private def style_value_source(v : StyleValue) : String
      case v
      when Color32 then "Egui::Color32.rgb(#{v.r}, #{v.g}, #{v.b})"
      when Gradient
        %(Egui::Gradient.parse?(#{v.to_s.inspect}).not_nil!)
      when String  then v.inspect
      else              v.to_s
      end
    end

    private def render_export_modal : Nil
      return unless @export_open
      clicked = @ctx.modal(EXPORT_POP, width: 560, title: "Export style",
        buttons: ["Copy", "Close"]) do |ui|
        ui.textarea(@export_text, rows: 14) { |t| @export_text = t }
      end
      case clicked
      when "Copy"
        Egui::SystemPorts::Clipboard.text = @export_text
      when "Close"
        @export_open = false
      end
    end

    # --- selection highlight -------------------------------------------------

    private def highlight_selected : Nil
      return unless id = @selected
      return unless rect = @ctx.memory.prev_widget_rects[id]? ||
                       @ctx.memory.widget_rects[id]?
      p = @ctx.painter
      p.layer = HIGHLIGHT_Z
      p.clip = @ctx.input.screen_rect
      marked = Rect.new(rect.min - Vec2.new(2.0, 2.0),
        rect.max + Vec2.new(2.0, 2.0))
      p.rect(marked, 4.0,
        stroke_color: HIGHLIGHT_COLOR, stroke_width: 1.5)
      p.layer = Order::Background
      p.clip = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
    end

    # --- the panel's content (BaseInspector contract) --------------------
    # The panel placement itself (DevTools fill, dock, layer, the
    # bottom strip's scroll wrap) lives in BaseInspector#render_panel.

    # The tab body below the header (the header itself is #render_header
    # just below). In the bottom dock BaseInspector wraps this in the
    # panel's scroll_area; in the right dock the panel's own auto-scroll
    # takes the overflow.
    def render_body(ui : Ui) : Nil
      case @tab
      when :class    then render_class_tab(ui)
      when :element  then render_element_tab(ui)
      when :store    then render_store_tab(ui)
      else                render_class_tab(ui)
      end
    end

    # The DevTools-style header shared by both docks — four rows: the
    # action cluster first (with a live .ecss session also «Сохранить»,
    # then Export with the download icon, the settings dock menu, ✕ —
    # right-pinned through a spacer), then the Type and Device
    # emulation rows (selects — egui/display.cr), then the tab cells.
    def render_header(ui : Ui) : Nil
      session = @ctx.ecss
      # Row 1 — the actions pinned to the panel's RIGHT edge: the
      # spacer eats the leftover width so the cluster's LAST item (✕)
      # ends flush at the panel's right edge. Each item_spacing gap
      # after the spacer (spacer→save, save→export, export→cog, cog→✕)
      # is part of the cluster's footprint.
      ui.horizontal do |row|
        s = row.style.spacing.item_spacing.x
        extra = session ? SAVE_W + s : 0.0
        cluster = EXPORT_W + MENU_W + CLOSE_W + 3 * s + extra
        gap = {row.available_width - cluster, 0.0}.max
        row.allocate_space(Vec2.new(gap, 0.0))
        if session &&
           row.add_sized(Vec2.new(SAVE_W, TAB_H),
             Button.new("Сохранить", id: "inspector_save_btn")
               .icon(Icon.from_file(:lucide, :save,
                 tint: row.style.visuals.text_color))).clicked?
          # Edits live in the session's document and apply to the UI
          # immediately — the FILE is written only by this button, on
          # demand (never per change).
          session.flush(force: true)
        end
        if row.add_sized(Vec2.new(EXPORT_W, TAB_H),
             Button.new("Export Style", id: "inspector_export_btn")
               .icon(:download)).clicked?
          open_export
        end
        render_dock_menu_button(row)
        # ✕ uses the Lucide X glyph, tinted like the neighboring
        # settings icon (`Icon.from_file` — compile-time embedded,
        # parsed once per tint).
        self.open = false if row.add_sized(Vec2.new(CLOSE_W, TAB_H),
          Button.new("", id: "inspector_close")
            .icon(Icon.from_file(:lucide, :x,
              tint: row.style.visuals.text_color))).clicked?
      end
      # Rows 2-3 — the device-emulation knobs (see egui/display.cr).
      render_device_row(ui)
      # Row 4 — the tab cells.
      ui.horizontal do |row|
        if render_tab(row, "Class", @tab == :class)
          @tab = :class
          # Element → Class linkage: jumping to the Class tab targets
          # the LAST SELECTED element's class (also done right at pick
          # time in #selected= — kept here for the manual tab switch).
          if (sc = @last_selected_meta.try &.display_class)
            @class_sel = sc
          end
        end
        if render_tab(row, "Element", @tab == :element)
          @tab = :element
        end
        # Store tab — only where an app attached an exml runtime
        if @store && render_tab(row, "Store", @tab == :store)
          @tab = :store
        end
      end
    end

    # Rows 2-3 of the header: the global device-emulation knobs of
    # egui/display.cr as always-visible selects — the DeviceType row,
    # then the concrete Device preset row ("(none)" = the type's base
    # size). A preset pick implies its type; a type pick clears the
    # preset (`Display#device_type=`). A phone/tablet pick also flips
    # the coarse-pointer semantics (Display#touch_first?): hover,
    # tooltips and the 44pt hit floor behave like on the real device.
    # The DPR / orientation / dock-position knobs stay in the settings
    # dropdown (render_dock_menu).
    private def render_device_row(ui : Ui) : Nil
      preset = Display.device
      ui.horizontal do |row|
        row.label("Type:")
        current = preset ? preset.type.to_s : Display.device_type.to_s
        row.select_box("insp_dev_type", current,
          DeviceType.values.map(&.to_s), TYPE_SEL_W) do |opt|
          Display.device_type = DeviceType.parse(opt).not_nil!
        end
      end
      ui.horizontal do |row|
        row.label("Device:")
        selected = preset ? preset.name : "(none)"
        row.select_box("insp_dev", selected,
          ["(none)"] + Device::ALL.map(&.name), DEVICE_SEL_W) do |opt|
          Display.device = opt == "(none)" ? nil : Device.find(opt)
        end
      end
    end

    # One header tab: a fixed-size clickable cell (equal widths keep
    # the "Class"/"Element" pair reading as one control). The active
    # tab gets the DevTools treatment — a soft fill plus an accent
    # underline along the bottom edge. Colors run through the TabPart
    # cascade (class rules + per-element overrides) with the DevTools
    # look as fallbacks, so the panel's own tabs are restylable like
    # app tabs. Returns true when clicked.
    private def render_tab(row : Ui, label : String, active : Bool) : Bool
      v = row.style.visuals
      rect = row.allocate_space(Vec2.new(TAB_W, TAB_H))
      part = TabPart.new(label)
      id = row.next_widget_id
      resp = row.ctx.with_inspector_widget(part) {
        row.interact(rect, id, Sense.click) }
      state = active ? "selected" : (resp.hovered? ? "hover" : nil)
      vars = part.vars(row, id, state)
      if active
        row.painter.rect(rect, 4.0, vars.color("background", v.button_weak))
        row.painter.line(Pos2.new(rect.left, rect.bottom - 1.0),
          Pos2.new(rect.right, rect.bottom - 1.0), 2.0,
          vars.color("underline_color", v.selection_fill))
      elsif resp.hovered?
        row.painter.rect(rect, 4.0,
          vars.color("background", v.fade_color(v.button_weak, 0.5)))
      end
      font = row.style.font_size
      w = row.ctx.fonts.measure(label, font).x
      color = vars.color("text_color",
        active ? v.text_color : v.fade_color(v.text_color, 0.6))
      row.painter.text(Pos2.new(rect.center.x - w / 2.0, rect.center.y),
        label, font, color)
      resp.clicked?
    end

    # The settings-gear dock switcher: a fixed-size icon
    # button opening a dropdown with the dock choices. Hand-rolled like
    # #render_tab — the shared Ui#menu_button stretches to the row's
    # full height. The open/close bookkeeping rides the same
    # Memory#menu_open + popup pair menu_button uses (a click elsewhere
    # closes the popup and clears menu_open in Memory#end_frame).
    private def render_dock_menu_button(row : Ui) : Nil
      v = row.style.visuals
      rect = row.allocate_space(Vec2.new(MENU_W, TAB_H))
      @dock_rect = rect
      resp = row.interact(rect, row.next_widget_id, Sense.click)
      mine_open = @ctx.memory.menu_open == DOCK_MENU
      if resp.clicked?
        if mine_open
          @ctx.memory.menu_open = nil
          @ctx.close_popup(DOCK_MENU)
        else
          @ctx.memory.menu_open = DOCK_MENU
          @ctx.open_popup(DOCK_MENU)
        end
      end
      if mine_open
        row.painter.rect(rect, 4.0, v.button_active)
      elsif resp.hovered?
        row.painter.rect(rect, 4.0, v.button_hovered)
      end
      # The settings gear comes straight from the vendored Lucide set
      # (`icons/lucide/settings.svg`) through `Icon.from_file` — compile-time
      # embedded, parsed once per tint.
      Icon.from_file(:lucide, :settings, tint: v.text_color).paint(row,
        Rect.from_min_size(
          Pos2.new(rect.center.x - 7.0, rect.center.y - 7.0),
          Vec2.new(14.0, 14.0)))
    end

    # The settings dropdown: where the panel lives — and the DPR /
    # orientation device-emulation knobs (egui/display.cr; the Device /
    # Type picks are the header's always-visible device row). A check
    # marks the current choice; picking re-docks the panel / re-fits
    # the window on the next frame.
    private def render_dock_menu : Nil
      return unless @ctx.popup_open?(DOCK_MENU)
      anchor = @ctx.dropdown_anchor(DOCK_MENU, @dock_rect)
      @ctx.popup(DOCK_MENU, anchor, width: 210.0) do |ui|
        ui.menu_popup_key = DOCK_MENU
        ui.menu_item("Right", icon: @dock == :right ? :check : nil) do
          @dock = :right
        end
        ui.menu_item("Bottom", icon: @dock == :bottom ? :check : nil) do
          @dock = :bottom
        end
        # Device emulation (see egui/display.cr): the EGUI_DPR /
        # EGUI_ORIENTATION knobs, editable at runtime — a pick stores
        # the state and re-fits the live window (Window#set_size).
        ui.separator
        ui.label("DPR:")
        ui.menu_item("Auto", icon: Display.dpr ? nil : :check) do
          Display.dpr = nil
        end
        {1.0, 2.0, 3.0}.each do |d|
          ui.menu_item(d.to_s, icon: Display.dpr == d ? :check : nil) do
            Display.dpr = d
          end
        end
        ui.label("Orientation:")
        ui.menu_item("Auto",
          icon: Display.orientation_override ? nil : :check) do
          Display.orientation = nil
        end
        Orientation.values.each do |o|
          ui.menu_item(o.to_s,
            icon: Display.orientation_override == o ? :check : nil) do
            Display.orientation = o
          end
        end
      end
    end

    # --- the "Class" tab: edits `StyleSheet` rules ----------------------------

    private def render_class_tab(ui : Ui) : Nil
      classes = class_choices
      if classes.empty?
        ui.label("No classes yet — widgets haven't drawn a frame.")
        return
      end
      @class_sel = classes.includes?(@class_sel.to_s) ? @class_sel : classes.first
      path = @class_sel.not_nil!

      ui.horizontal do |row|
        row.label("Class:")
        # Searchable select (SelectBox): the class list grows with the
        # app's scopes ("sidebar.button", "notepad.toolbar.tab", …) —
        # typing a substring beats scanning the combo linearly.
        row.select_box("insp_class", path, classes, 180.0) do |c|
          @class_sel = c
        end
      end

      props = class_props(path)
      if props.empty?
        ui.label("No widgets of class \"#{path}\" in the frame — properties unknown.")
        return
      end

      if props.any?(&.states?)
        render_state_switch(ui, @class_state) { |st| @class_state = st }
      end

      state = @class_state
      sel = state ? "#{path}:#{state}" : path
      # The tab edits the APP's sheet even though the panel itself
      # renders DevTools-dark (#with_theme) — every read/write below
      # goes to #app_stylesheet, never the swapped-in panel theme.
      vars = @ctx.app_stylesheet.resolve(path, state)
      set_here = ->(k : String) do
        if (st = state)
          !!@ctx.app_stylesheet.state_vars(path, st).try(&.has_key?(k))
        else
          !!@ctx.app_stylesheet[path]?.try(&.vars.has_key?(k))
        end
      end
      set = ->(k : String, v : StyleValue) do
        @ctx.app_stylesheet.rule(sel, StyleVars{k => v})
        # ECSS write-through: the edit lands in the session's document
        # (saved to disk ONLY by the header's «Сохранить» button — see
        # egui/ecss.cr); no session, no recording.
        @ctx.ecss.try &.record_class(sel, k, v)
        @ctx.request_repaint
      end
      unset = ->(k : String) do
        @ctx.app_stylesheet.unset(sel, k)
        @ctx.ecss.try &.unset_class(sel, k)
        @ctx.request_repaint
      end

      render_table_header(ui)
      props.each do |prop|
        next if state && !prop.states?
        render_prop_row(ui, prop, vars, set_here.call(prop.key),
          setter: set, unsetter: unset,
          color_target: ColorTarget.new(prop, class_path: path,
            class_state: state),
          theme_state: state)
      end
    end

    # The "Base / Hover / Selected / Active" switch shared by both
    # tabs — the element layer stores per-state bags exactly like
    # class rules.
    private def render_state_switch(ui : Ui, current : String?,
                                    &set : String? ->) : Nil
      ui.horizontal do |row|
        row.label("State:")
        {"Base" => nil, "Hover" => "hover", "Selected" => "selected",
         "Active" => "active"}.each do |label, st|
          row.selectable(current == st, label) { |_| set.call(st) }
        end
      end
    end

    # --- the "Element" tab: edits per-id overrides ----------------------------

        # The Store tab (velour-components.md, этап 7): every exml store
    # slot with live editing — a write lands in the slot, bumps its
    # version and the этап-3 auto-repaint draws the new value the next
    # frame (the «мёртвый тогл» debugger). Computed slots (этап 4) are
    # read-only — the engine derives them. Under each slot with lint
    # findings, the first issue line from the last `Exml.validate` run
    # (who reads/writes it, per the этап-0 lint data).
    private def render_store_tab(ui : Ui) : Nil
      rt = @store
      unless rt
        ui.label("exml store is not attached — set Inspector#store = rt")
        return
      end
      issues = Egui::Exml.last_issues
      hint = ->(slot : String) do
        issues.find { |i| i.includes?("\"#{slot}\"") || i.includes?("{#{slot}}") }
      end

      ui.horizontal do |row|
        row.label("strings")
        row.label("(#{rt.strings.size})")
      end
      rt.strings.to_a.sort_by(&.[0]).each do |k, v|
        ui.horizontal do |row|
          row.add_sized(Vec2.new(180.0, 18.0), Label.new(k))
          row.text_edit_singleline(v) { |t| rt.strings[k] = t }
        end
        if (i = hint.call(k)) && !i.empty?
          ui.add(Label.new(i).style do |st|
            st.text_color = ui.style.visuals.fade_color(
              ui.style.visuals.text_color)
          end)
        end
      end

      ui.horizontal do |row|
        row.label("floats")
        row.label("(#{rt.floats.size})")
      end
      rt.floats.to_a.sort_by(&.[0]).each do |k, v|
        ui.horizontal do |row|
          row.add_sized(Vec2.new(180.0, 18.0), Label.new(k))
          row.text_edit_singleline(v.to_s) do |t|
            if (f = t.to_f?)
              rt.floats[k] = f
            end
          end
        end
        if (i = hint.call(k)) && !i.empty?
          ui.add(Label.new(i).style do |st|
            st.text_color = ui.style.visuals.fade_color(
              ui.style.visuals.text_color)
          end)
        end
      end

      ui.horizontal do |row|
        row.label("bools")
        row.label("(#{rt.bools.size})")
      end
      rt.bools.to_a.sort_by(&.[0]).each do |k, v|
        ui.horizontal do |row|
          row.add_sized(Vec2.new(180.0, 18.0), Label.new(k))
          row.checkbox(v, "", id: "insp_store_#{k}") { |b| rt.bools[k] = b }
        end
        if (i = hint.call(k)) && !i.empty?
          ui.add(Label.new(i).style do |st|
            st.text_color = ui.style.visuals.fade_color(
              ui.style.visuals.text_color)
          end)
        end
      end

      names = rt.computed_names
      unless names.empty?
        ui.horizontal do |row|
          row.label("computed")
          row.label("(#{names.size}) — derived, read-only")
        end
        names.sort.each do |k|
          ui.horizontal do |row|
            row.add_sized(Vec2.new(180.0, 18.0), Label.new(k))
            row.label(rt.lookup(k) || "")
          end
        end
      end

      ui.label("rows: #{rt.rows.size} · lists: #{rt.lists.size} · " \
               "dicts: #{rt.dicts.size} · actions: #{rt.actions.size}")
    end

    private def render_element_tab(ui : Ui) : Nil
      id = @selected
      if id.nil?
        ui.label("Nothing selected — right-click a widget → \"Inspect\". F12 toggles the panel.")
        return
      end
      m = meta_for(id) || @last_selected_meta
      if m.nil?
        ui.label("Widget not found (no data).")
        return
      end
      @last_selected_meta = m

      ui.horizontal do |row|
        row.label("#{m.kind} · #{display_name(id, m)}")
        if rect = @ctx.memory.prev_widget_rects[id]? ||
                   @ctx.memory.widget_rects[id]?
          row.label("#{"%.0f" % rect.width} × #{"%.0f" % rect.height}")
        end
        unless @meta.try(&.has_key?(id))
          row.label("(not in this frame)")
        end
        if row.button("Reset all", id: "insp_reset_all").clicked?
          @ctx.clear_id_style(id)
          @ctx.ecss.try &.clear_element(id)
        end
      end

      # An auto-id element cannot persist: its raw value means nothing
      # in another process, so .ecss records only explicit ids. Edits
      # still apply live — this says so before the user wonders why a
      # save didn't keep them.
      if @ctx.ecss && m.id_name.nil?
        v = ui.style.visuals
        ui.rich(RichText.new(
          "⚠ auto-id — правки не сохранятся в .ecss (задайте виджету явный id)"
        ).color(v.hyperlink_color))
      end

      if m.props.empty?
        ui.label("Widget has no stylable properties.")
        return
      end

      # The same Base/Hover/Active switch as the Class tab: the
      # element layer stores per-state bags (`Context#set_id_style`
      # with a state), so a single `background` key covers every
      # state — no separate per-state properties.
      if m.props.any?(&.states?)
        render_state_switch(ui, @element_state) { |st| @element_state = st }
      end
      state = @element_state

      vars = element_vars(id, m, state)
      overrides = @ctx.id_style_state_vars(id, state)
      set = ->(k : String, v : StyleValue) do
        @ctx.set_id_style(id, k, v, state)
        @ctx.ecss.try &.record_element(id, m.id_name, k, v, state)
      end
      unset = ->(k : String) do
        @ctx.clear_id_style(id, k, state)
        @ctx.ecss.try &.unset_element(id, k, state)
      end

      render_table_header(ui)
      m.props.each do |prop|
        next if state && !prop.states?
        set_here = !!overrides.try(&.has_key?(prop.key)) ||
                   (prop.kind == :box && box_set?(overrides, prop.key))
        render_prop_row(ui, prop, vars, set_here,
          setter: set, unsetter: unset,
          color_target: ColorTarget.new(prop, element_id: id,
            element_state: state),
          theme_state: state)
      end
    end

    # --- shared property row ---------------------------------------------------

    # One property row of the table: [override marker] [name] [editor].
    # The marker checkbox IS the override switch — ✓ sets the value at
    # this scope (seeded from what's on screen), untick removes the
    # override so the property falls back to its inherited value.
    # `vars` is the merged display source (class rules + override); the
    # procs write/unset at the row's own scope (element id or class rule).
    private def render_prop_row(ui : Ui, prop : StyleProp, vars : StyleVars,
                                set_here : Bool,
                                setter : Proc(String, StyleValue, Nil),
                                unsetter : Proc(String, Nil),
                                color_target : ColorTarget,
                                theme_state : String? = nil) : Nil
      y0 = ui.cursor.y
      col_x = 0.0
      ui.horizontal do |row|
        # Pin the row height upfront: the marker checkbox is the SHORTEST
        # thing here (14px icon) and arrives FIRST — centered in the
        # generic 18px row seed it would sit 1px above the row's true
        # center once the 20px name cell grows the row, and every taller
        # item (text, editors) would read as hanging below it.
        row.seed_row_height(ROW_H)
        # The override marker in a FIXED-size cell — the same cell the
        # header allocates, so the name/value columns start at the same
        # x in the header and every row (by construction, not by luck).
        resp = row.add_sized(Vec2.new(MARK_W, ROW_H), Checkbox.new(set_here, ""))
        if resp.changed?
          if !set_here
            # Turning the override on starts from the current display
            # value, so the editor opens on what's already visible.
            case prop.kind
            when :color  then setter.call(prop.key, display_color_value(prop, vars, theme_state))
            when :number
              v = display_number(prop, vars)
              v = {v, prop.min.not_nil!}.max if prop.min
              setter.call(prop.key, v)
            when :weight
              # Seeding the CSS weight ladder starts from the current
              # display value (a set 400 override is legitimate — it
              # unbolds a .bold label).
              setter.call(prop.key, display_number(prop, vars))
            when :bool   then setter.call(prop.key, display_bool(prop, vars))
            when :string
              # Seeding an empty string (an unset family) would store a
              # meaningless "" override — leave the row inherited.
              unless (s = display_string(prop, vars)).empty?
                setter.call(prop.key, s)
              end
            when :enum
              # Same as :string — an empty value stays inherited.
              unless (s = display_string(prop, vars)).empty?
                setter.call(prop.key, s)
              end
            when :gradient
              # Seeding starts from the current display spelling; an
              # unset gradient has nothing to copy — leave inherited.
              seed = vars.gradient?(prop.key) || theme_gradient(prop, theme_state)
              unless seed.nil?
                setter.call(prop.key, seed)
              end
            when :box
              b = display_box(prop, vars)
              setter.call("#{prop.key}.top", b.top)
              setter.call("#{prop.key}.right", b.right)
              setter.call("#{prop.key}.bottom", b.bottom)
              setter.call("#{prop.key}.left", b.left)
            end
          else
            unset_prop(prop, unsetter)
          end
        end
        # The name cell's content x — ONE coordinate both the header
        # title and every row's label use; paint_table_row derives the
        # vertical rule from it (PAD_X to the left), so text can never
        # sit on the border.
        col_x = row.cursor.x
        row.add_sized(Vec2.new(LABEL_W - PAD_X, ROW_H), Label.new(prop.label))

        case prop.kind
        when :bool
          row.checkbox(display_bool(prop, vars), "") do |v|
            setter.call(prop.key, v)
          end
        when :color
          color = display_color_value(prop, vars, theme_state)
          swatch = row.allocate_space(Vec2.new(20.0, 14.0))
          resp = row.interact(swatch, row.next_widget_id, Sense.click)
          row.painter.rect(swatch, 3.0, color,
            @ctx.style.visuals.button_stroke, 1.0)
          if resp.clicked?
            @color_target = color_target
            @color_anchor = Pos2.new(swatch.left, swatch.bottom + 2.0)
            pop_id = Id.from("popup/#{COLOR_POP}")
            @ctx.memory.areas.set_pos(pop_id, @color_anchor)
            @ctx.open_popup(COLOR_POP)
          end
        when :number
          value = display_number(prop, vars)
          row.drag_value(value, speed: prop_speed(prop.key)) do |v|
            # A `min`-bounded key never stores below the bound (a
            # negative font_size or blur is meaningless).
            v = {v, prop.min.not_nil!}.max if prop.min
            setter.call(prop.key, v)
          end
        when :box
          b = display_box(prop, vars)
          {"top" => b.top, "right" => b.right,
           "bottom" => b.bottom, "left" => b.left}.each do |side, v|
            row.drag_value(v, speed: 1.0, prefix: side[0].upcase.to_s) do |nv|
              # Same clamp as StyleVars#box — keep the stored sheet value
              # sane, not just the read side.
              setter.call("#{prop.key}.#{side}", {nv, 0.0}.max)
            end
          end
        when :weight
          # The SMART weight selector: options are the cuts the
          # widget's family REALLY has (the system scan's axis —
          # "Thin 100" … "Black 900"), so a picked value always draws
          # through a real face (`Context#fonts_for_weight`). Families
          # without variants fall back to the plain CSS ladder —
          # values degrade to the nearest face / the primary's bold
          # variant, never an emulation. The zero option
          # («(наследуется)») UNSETS the key (back to the theme 400).
          wfam = vars.str?("font_family") || theme_string("font_family")
          axis = @ctx.font_weight_axis(wfam)
          fmt = axis.size > 1 ?
              ->(w : Int32) { "#{w} #{Egui::FontCuts.weight_name(w)}" } :
              ->(w : Int32) { w.to_s }
          options = axis.size > 1 ?
              axis.map { |w| fmt.call(w) } :
              (100..900).step(100).map { |w| fmt.call(w) }.to_a
          cur = vars.f64?(prop.key)
          current = cur ? fmt.call(cur.round.to_i.clamp(100, 900)) : ""
          options = [current] + options unless current.empty? ||
                                               options.includes?(current)
          row.select_box("insp_weight", current, options, 110.0,
            label: "(наследуется)") do |opt|
            if opt.empty?
              unset_prop(prop, unsetter)
            else
              setter.call(prop.key, opt.split.first.to_f64)
            end
          end
        when :string
          # Font families edit from the CATALOG of loaded faces, not
          # free text: a searchable `SelectBox` over
          # `Context#font_family_catalog` (the reserved
          # "system"/"monospace" + every `Sokol.register_font` /
          # `#register_font_family` stack + the system-scan deferred
          # families — potentially thousands of names, hence the
          # search). The zero option (label «(наследуется)») UNSETS the
          # key — back to the inherited theme family. A value not in
          # the catalog (a typo set from code) still displays,
          # prepended to the list.
          if prop.key == "font_family"
            value = display_string(prop, vars)
            catalog = @ctx.font_family_catalog
            options = value.empty? || catalog.includes?(value) ?
              catalog : [value] + catalog
            row.select_box("insp_family", value, options, 150.0,
              label: "(наследуется)") do |opt|
              if opt.empty?
                unset_prop(prop, unsetter)
              else
                setter.call(prop.key, opt)
              end
            end
          else
            # Free-text editor for other string keys; empty means
            # "unset" for keys whose fallback is the theme slot.
            value = display_string(prop, vars)
            row.text_edit_singleline(value) do |text|
              setter.call(prop.key, text)
            end
          end
        when :gradient
          # Free-text editor over the CSS-like spelling; the commit
          # parses through `Gradient.parse?` — invalid text never
          # reaches the sheet. Empty unsets (back to the plain
          # background fill).
          value = vars.gradient?(prop.key).try(&.to_s) ||
                  theme_gradient(prop, theme_state).try(&.to_s) || ""
          row.text_edit_singleline(value) do |text|
            t = text.strip
            if t.empty?
              unset_prop(prop, unsetter)
            elsif (g = Gradient.parse?(t))
              setter.call(prop.key, g)
            end
            # else: keep the old value — the text stays in the editor
            # for another try; the sheet is never poisoned.
          end
        when :enum
          # A SelectBox over the declaration's fixed option list (the
          # `anchor` positions, …) — free text can't produce a valid
          # pick. The zero option «(наследуется)» UNSETS the key; a
          # value not in the list (set from code) still displays,
          # prepended like font_family does.
          value = display_string(prop, vars)
          options = prop.options || [] of String
          options = [value] + options unless value.empty? ||
                                             options.includes?(value)
          row.select_box("insp_enum_#{prop.key}", value, options, 150.0,
            label: "(наследуется)") do |opt|
            if opt.empty?
              unset_prop(prop, unsetter)
            else
              setter.call(prop.key, opt)
            end
          end
        end
      end
      paint_table_row(ui, y0, col_x)
    end

    # The table's header row: "Property | Value" over the SAME cell
    # sequence the property rows use (marker cell, name cell, value
    # cell) — the columns line up by construction, not by parallel
    # magic numbers.
    private def render_table_header(ui : Ui) : Nil
      v = ui.style.visuals
      muted = v.fade_color(v.text_color, 0.45)
      font = ui.style.font_size
      y0 = ui.cursor.y
      col_x = 0.0
      ui.horizontal do |row|
        row.seed_row_height(ROW_H)
        row.allocate_space(Vec2.new(MARK_W, ROW_H))
        col_x = row.cursor.x
        name = row.allocate_space(Vec2.new(LABEL_W - PAD_X, ROW_H))
        row.painter.text(Pos2.new(name.left, name.center.y),
          "Property", font, muted)
        value = row.allocate_space(Vec2.new(VALUE_W, ROW_H))
        row.painter.text(Pos2.new(value.left, value.center.y),
          "Value", font, muted)
      end
      paint_table_row(ui, y0, col_x, header: true)
    end

    # The table grid: a horizontal rule under every row and a vertical
    # rule between the marker and name columns (per row — the segments
    # stack into continuous table borders). Called after the row's
    # `horizontal` block, when the cursor sits just below the row.
    # `col_x` is the NAME cell's CONTENT x (captured in the row/header);
    # the vertical rule is derived from it — PAD_X to the left, in the
    # middle of the inter-cell gap — so neither the name text nor the
    # marker checkbox ever touches the line (the old code drew the rule
    # right on the content x: 0 px padding).
    # The horizontal rule rides the MIDDLE of the inter-row gap, not the
    # row's bottom edge: the eye reads the band BETWEEN two rules as the
    # row, and with the rule at the bottom edge the whole item_spacing
    # gap lands above the next row — its content then sits ~3px below
    # the band's centerline and every row reads as sagging downward.
    private def paint_table_row(ui : Ui, y0 : Float64, col_x : Float64,
                                header : Bool = false) : Nil
      v = ui.style.visuals
      spacing = ui.style.spacing.item_spacing.y
      bottom = ui.cursor.y - spacing / 2.0
      left = ui.cursor.x
      right = left + ui.available_width
      row_color = v.fade_color(v.separator_color, 0.5)
      ui.painter.line(Pos2.new(left, bottom), Pos2.new(right, bottom), 1.0,
        header ? v.fade_color(v.text_color, 0.3) : row_color)
      ui.painter.line(Pos2.new(col_x - PAD_X, y0 - spacing / 2.0),
        Pos2.new(col_x - PAD_X, bottom), 1.0, row_color)
    end

    # Remove one property's override at the row's scope. Box props are
    # stored per side ("padding.top" …) plus the scalar key, so all
    # five variants must go for the row to read as inherited again.
    private def unset_prop(prop : StyleProp,
                           unsetter : Proc(String, Nil)) : Nil
      if prop.kind == :box
        {"", ".top", ".right", ".bottom", ".left"}.each do |sfx|
          unsetter.call("#{prop.key}#{sfx}")
        end
      else
        unsetter.call(prop.key)
      end
    end

    # The open color popup: a ColorPicker over the pending target.
    # The popup block lives in its own method ON PURPOSE: Crystal
    # materializes a captured block's closure when the enclosing
    # method runs — with the block inline, a ~200 B closure was
    # allocated at the method's prologue EVERY frame, before the
    # closed-popup guard could return (caught by the alloc log; the
    # disassembly shows the malloc ahead of the popup_open? call).
    # Splitting the guard out keeps the closed frame allocation-free.
    private def render_color_popup : Nil
      if !@ctx.popup_open?(COLOR_POP)
        @color_target = nil
        return
      end
      render_color_popup_open
    end

    private def render_color_popup_open : Nil
      t = @color_target
      pop_id = Id.from("popup/#{COLOR_POP}")
      anchor = @ctx.memory.areas.pos_for(pop_id, @color_anchor)
      @ctx.popup(COLOR_POP, anchor, width: 220) do |ui|
        if t.nil?
          ui.label("(target lost)")
          next
        end
        current = display_color(t)
        ui.color_edit32(current) do |c|
          if (id = t.element_id)
            @ctx.set_id_style(id, t.prop.key, c, t.element_state)
            name = (meta_for(id) || @last_selected_meta).try &.id_name
            @ctx.ecss.try &.record_element(id, name, t.prop.key, c,
              t.element_state)
          elsif (path = t.class_path)
            sel = t.class_state ? "#{path}:#{t.class_state}" : path
            @ctx.app_stylesheet.rule(sel, StyleVars{t.prop.key => c})
            @ctx.ecss.try &.record_class(sel, t.prop.key, c)
            @ctx.request_repaint
          end
        end
        if ui.button("Remove override").clicked?
          if (id = t.element_id)
            @ctx.clear_id_style(id, t.prop.key, t.element_state)
            @ctx.ecss.try &.unset_element(id, t.prop.key, t.element_state)
          elsif (path = t.class_path)
            sel = t.class_state ? "#{path}:#{t.class_state}" : path
            @ctx.app_stylesheet.unset(sel, t.prop.key)
            @ctx.ecss.try &.unset_class(sel, t.prop.key)
            @ctx.request_repaint
          end
          @ctx.close_popup(COLOR_POP)
        end
      end
    end

    # --- helpers ---------------------------------------------------------------

    # --- display-value resolution ---------------------------------------------
    #
    # A key's effective value comes from three places, and the editor
    # rows must show the REAL one, not a bogus 0/gray: the merged vars
    # bag (class rules + override) → the WIDGET'S OWN fallback
    # (`StyleProp#fallback` — what #ui actually passes to
    # `vars.f64(key, …)`/`vars.color(key, …)` when unset; the terminal
    # grid's 14pt or #16161e beats the generic theme slot) → the theme
    # slot the key maps onto (`StyleVars#apply_over` vocabulary —
    # font_size lives in the theme Style, not in any class rule) → 0.

    private def display_number(prop : StyleProp, vars : StyleVars) : Float64
      if (v = vars.f64?(prop.key))
        return v
      end
      # A per-corner rounding value (CSS `border-radius: 0 8 16 2`)
      # shows as its largest corner — the scalar editor edits that;
      # storing rewrites the key to the typed number.
      if (c = vars[prop.key]?.as?(CornerRadii))
        return c.max
      end
      if (f = prop.fallback)
        case f
        when Float64 then return f
        when Int32   then return f.to_f64
        end
      end
      theme_number(prop.key) || 0.0
    end

    # Bool props have no theme layer — unset reads as the widget's own
    # fallback (`StyleProp#fallback`, e.g. ToggleButton sync_with_text).
    private def display_bool(prop : StyleProp, vars : StyleVars) : Bool
      vars.bool?(prop.key) || prop.fallback.as?(Bool) || false
    end

    # String props (font families): the merged vars → the widget's own
    # default ("monospace" for the terminal grid — what it really draws
    # when unset) → the theme slot (`Style#font_family`). Empty string
    # renders as an unset value.
    private def display_string(prop : StyleProp, vars : StyleVars) : String
      vars.str?(prop.key) || prop.fallback.as?(String) ||
        theme_string(prop.key) || ""
    end

    private def display_color_value(prop : StyleProp, vars : StyleVars,
                                    theme_state : String? = nil) : Color32
      if (c = vars.color?(prop.key))
        return c
      end
      # The widget's own default wins over the theme slot — it is what
      # the widget actually paints when nothing is set (the terminal
      # background vs the generic `button_weak` theme slot).
      if (f = prop.fallback.as?(Color32))
        return f
      end
      theme_color(prop.key, theme_state) || Color32.rgb(120, 120, 120)
    end

    private def display_box(prop : StyleProp, vars : StyleVars) : StyleBox
      vars.box?(prop.key) ||
        (if prop.key == "padding"
           # Buttons/checkboxes fall back to the theme's symmetric
           # button padding when the class leaves it unset.
           bp = @ctx.app_style.spacing.button_padding
           StyleBox.new(bp.y, bp.x, bp.y, bp.x)
         else
           StyleBox.new
         end)
    end

    # The theme slot behind a color key (the reverse of the
    # `StyleVars#apply_over` key→slot mapping). `background` is
    # state-scoped: its theme fallback is the Visuals slot OF that
    # state — the user-agent pseudo-class rules, CSS-style. The APP's
    # slots (#app_style), not the panel's DevTools ones: the editor
    # shows what the APP's widget would fall back to.
    private def theme_color(key : String, state : String? = nil) : Color32?
      v = @ctx.app_style.visuals
      case key
      when "background"
        case state
        when "hover"    then v.button_hovered
        when "selected" then v.selection_fill
        when "active"   then v.button_active
        else                 v.button_weak
        end
      when "text_color"       then v.text_color
      when "stroke"           then v.button_stroke
      when "selection_fill"   then v.selection_fill
      when "hyperlink_color"  then v.hyperlink_color
      when "separator_color"  then v.separator_color
      else                         nil
      end
    end

    private def theme_number(key : String) : Float64?
      case key
      when "font_size"   then @ctx.app_style.font_size
      when "font_weight" then @ctx.app_style.font_weight
      else                    nil
      end
    end

    # The theme slot behind a string key (see #theme_color).
    private def theme_string(key : String) : String?
      case key
      when "font_family" then @ctx.app_style.font_family
      else                    nil
      end
    end

    # The theme-slot gradient for a key — the built-in `#gradient`
    # buttons seed their display default this way. nil for every key
    # the theme has no gradient for.
    private def theme_gradient(prop : StyleProp,
                               theme_state : String?) : Gradient?
      prop.fallback.as?(Gradient)
    end

    private def display_name(id : Id, m : WidgetMeta) : String
      m.id_name || id.short_label
    end

    private def display_color(t : ColorTarget) : Color32
      if (id = t.element_id) && (m = meta_for(id) || @last_selected_meta)
        display_color_value(t.prop, element_vars(id, m, t.element_state),
          t.element_state)
      elsif (path = t.class_path)
        display_color_value(t.prop,
          @ctx.app_stylesheet.resolve(path, t.class_state), t.class_state)
      else
        @ctx.app_style.visuals.text_color
      end
    end

    # Merged display source for the Element tab: the class-chain rules
    # (with the state overlay) plus the per-element override of the same
    # state (mirrors `Widget#style_vars`).
    private def element_vars(id : Id, m : WidgetMeta,
                             state : String? = nil) : StyleVars
      vars = m.style_classes.empty? ? StyleVars.new :
        @ctx.app_stylesheet.resolve_chain(m.style_classes, state)
      if (ov = @ctx.id_style_state_vars(id, state))
        merged = StyleVars.new
        merged.merge!(vars)
        merged.merge!(ov)
        merged
      else
        vars
      end
    end

    # A box prop counts as "set" when any side or the scalar is set.
    private def box_set?(overrides : StyleVars?, key : String) : Bool
      return false unless ov = overrides
      {"", ".top", ".right", ".bottom", ".left"}.any? do |suffix|
        ov.has_key?("#{key}#{suffix}")
      end
    end

    private def class_choices : Array(String)
      seen = ((@meta.try(&.values) || [] of WidgetMeta) +
              (@prev_meta.try(&.values) || [] of WidgetMeta))
        .flat_map(&.style_classes).uniq
      (seen + @ctx.app_stylesheet.classes).uniq.sort
    end

    # Union of the property declarations of every widget of this class
    # seen in the last two frames (deduped by key).
    private def class_props(path : String?) : Array(StyleProp)
      return [] of StyleProp unless path
      out = [] of StyleProp
      ((@meta.try(&.values) || [] of WidgetMeta) +
       (@prev_meta.try(&.values) || [] of WidgetMeta)).each do |m|
        next unless m.style_classes.includes?(path)
        m.props.each do |p|
          out << p unless out.any? { |e| e.key == p.key }
        end
      end
      out
    end

    private def prop_speed(key : String) : Float64
      case key
      when "font_size"       then 0.5
      when "shadow.blur"     then 1.0
      when .includes?("blur") then 1.0
      else 0.25
      end
    end
  end
end
