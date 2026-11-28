# egui.cr-native router: page-based app architecture inside a window.
#
# An app is a set of PAGES addressed `window/page` (plus an optional
# `#fragment` naming a widget to focus). One window exists today, so
# the window part is always "main" (multi-window later); the default
# page — the navigation root of that window — is "main/root",
# notepad's settings are "main/settings". The legacy window name
# "root" still parses (aliased to "main") so old exml files and CLI
# invocations keep working:
#
#   bin/apps/notepad --page main/settings       # open straight into settings
#   bin/apps/notepad --page main/settings#theme # …and focus the theme field
#
# The route is framework state, not per-app flags: the same mechanism
# drives debugging, CLI deep links and (later) screenshot generation
# in arbitrary app states.
#
# Usage — declare the pages inside `update`, immediate-mode style; the
# router renders the route stack when the block ends:
#
#   def update(ctx)
#     ctx.routes do |r|
#       r.page "main/root" do |ui| …the home UI… end
#       r.page "main/settings", title: "Settings" do |ui| … end
#       r.modal "main/confirm-close", title: "Save changes?" do |ui| … end
#     end
#   end
#
# A `page` is a full-window opaque Egui::Page replacing everything
# below it in the stack; a `modal` is ALSO a page — an addressable
# overlay route rendered as the semi-transparent scrim + centered
# card (Context#modal look). Back buttons pop the stack; fragments
# land focus on widgets created with a matching `focus_id:`.
#
# History is browser-shaped: pages go into a back stack, #back moves
# the top page into a forward stack and #forward brings it back;
# #navigate to a page already in the back stack JUMPS there (the
# pages above become forward history), a fresh page clears the
# forward stack. MODALS ARE NOT HISTORY: showing a modal never
# touches the stacks, #back with a modal on top just dismisses it,
# #forward waits until the dialog is closed, and navigating to a
# page closes the modals riding on top of the stack.
#
# Navigation EVENTS come from the platform, handled in #render:
# the mouse X1/X2 ("back"/"forward") side buttons everywhere, the
# browser keyboard pair Alt+←/→ and Cmd/Ctrl+←/→ (only while no text
# widget holds focus), and on touch screens an edge-started pan
# (left edge → back, right edge → forward — the iOS-style gesture;
# see plans/todo/back_forward_events.md).
#
# Unknown addresses are a SOFT warning: one line on stderr plus a
# "Page not found" page with a back button — never a crash.
#
# Navigation can be frozen: `ctx.router.lock` (or the CLI pair
# `--page main/settings --lock`) pins the current route on screen
# forever — every stack mutation (navigate/back/replace, including a
# page that "auto-completes" by navigating away) becomes a soft
# warning, and the page keeps rendering. The same lock covers exml
# slot navigation (the renderer freezes the standard `page`/`tab`
# slots; see Exml::Runtime#freeze and Exml::Nav).

module Egui
  # One address in the `window/page#fragment` scheme.
  struct Route
    getter window : String
    getter page : String
    getter fragment : String?

    # The default address every routed app starts at.
    def self.root : Route
      new("main", "root")
    end

    def initialize(@window : String, @page : String,
                   @fragment : String? = nil)
    end

    # Parse `main/settings#widget` → window/page/fragment. A single
    # segment ("settings") means the main window. The legacy window
    # name "root" is an alias for "main". Nil for anything unparsable —
    # including windows other than "main" (one window today;
    # multi-window is a separate plan).
    def self.parse(address : String) : Route?
      hash_parts = address.split('#', 2)
      addr = hash_parts[0]?
      frag = hash_parts[1]?
      return nil if addr.nil? || addr.empty?
      case (parts = addr.split('/')).size
      when 1 then window, page = "main", parts[0]
      when 2 then window, page = parts[0], parts[1]
      else        return nil
      end
      window = "main" if window == "root" # legacy alias
      return nil if window != "main" || page.empty?
      new(window, page, frag.presence)
    end

    def ==(other : Route) : Bool
      window == other.window && page == other.page &&
        fragment == other.fragment
    end

    def hash(hasher)
      hasher = window.hash(hasher)
      hasher = page.hash(hasher)
      fragment.hash(hasher)
    end

    # The page identity without the fragment — the registry key.
    def page_id : String
      "#{window}/#{page}"
    end

    def to_s : String
      fragment ? "#{page_id}##{fragment}" : page_id
    end

    def to_s(io : IO) : Nil
      io << to_s
    end
  end

  # The route stack + per-frame page registry, drawn by `ctx.routes`.
  class Router
    getter ctx : Context

    class PageDecl
      property title : String?
      property width : Float64
      getter block : Proc(Ui, Nil)
      getter buttons : Array(String)
      getter on_button : Proc(String, Nil)?
      getter? modal : Bool

      def initialize(@block : Proc(Ui, Nil), @title : String?,
                     @modal : Bool, @width : Float64,
                     @buttons : Array(String) = [] of String,
                     @on_button : Proc(String, Nil)? = nil)
      end
    end

    @stack : Array(Route)
    # Pages popped by #back, ready for #forward. LIFO from the END:
    # the last entry is the next #forward target.
    @forward : Array(Route) = [] of Route
    # Page ids ever registered as modal (r.modal) — modals are
    # persistent knowledge, not per-frame: #navigate classifies its
    # target through this even before the first frame declared it.
    @known_modals : Set(String) = Set(String).new
    # A touch pan started in a screen edge zone: (start pos, from the
    # LEFT edge?) — see #process_nav_input.
    @nav_pan : Tuple(Pos2, Bool)? = nil
    # The route whose #fragment still owes a focus (set by navigate,
    # cleared when a widget with a matching focus_id takes it).
    @pending : Route?
    # The fragment of the page being rendered RIGHT NOW (nil while no
    # page block runs) — scopes focus names to their own page.
    @active_fragment : String? = nil
    @decls : Hash(String, PageDecl) = {} of String => PageDecl
    @warned : Set(String) = Set(String).new
    @locked : Bool = false

    def initialize(@ctx : Context)
      @stack = [Route.root]
      @pending = nil
    end

    # The address on top of the stack.
    def current : Route
      @stack.last
    end

    # The route the last routed frame was on (top of the stack, taken
    # BEFORE the pages render, so a hang inside a page block is
    # attributed to that page) — the freeze watchdog reads this from
    # its own thread to report which page the app hung on. Cross-thread
    # by design: the frame thread writes the reference, the watchdog
    # reads it; strings are immutable, so the worst case is one frame
    # of staleness — fine for diagnostics.
    @@last_page : String? = nil

    def self.last_page : String?
      @@last_page
    end

    # --- navigation lock -------------------------------------------------

    # Freeze the route stack: while locked, #navigate, #back and
    # #replace are soft no-ops (one warning per call), so the app
    # stays on #current forever. Everything that moves the stack
    # funnels through those three methods — the page back button, the
    # modal scrim click, modal buttons, CLI --page deep links — so one
    # guard covers them all. A page that "auto-completes" by calling
    # navigate keeps rendering instead of leaving.
    def lock : Nil
      @locked = true
    end

    # Release the navigation lock (#lock) — stack mutations work again.
    def unlock : Nil
      @locked = false
    end

    def locked? : Bool
      @locked
    end

    # Push an address ("main/settings#theme"). A MODAL target (a page
    # registered through r.modal) rides on top of the stack without
    # touching the history — modals are not navigation. A page target
    # already in the stack JUMPS to it: the pages above move into the
    # forward stack (nothing is lost); a fresh page clears the forward
    # stack, browser-style. Opening a page closes the modals on top of
    # the stack. The fragment (if any) is armed to focus a
    # `focus_id:`-named widget on the page. Unparsable addresses are a
    # soft warning, nothing changes.
    def navigate(address : String) : Nil
      return lock_warn("navigate(#{address})") if @locked
      unless (route = Route.parse(address))
        warn_once("page not found: #{address}")
        return
      end
      if @known_modals.includes?(route.page_id)
        # Idempotent: a page block re-navigating to its own open
        # modal every frame must not stack duplicates.
        @stack << route unless @stack.last.page_id == route.page_id
      else
        # A dialog never lingers below a page: navigate closes the
        # modals riding on top of the stack first.
        while @stack.size > 1 && @known_modals.includes?(@stack.last.page_id)
          @stack.pop
        end
        if (idx = @stack.rindex { |r| r.page_id == route.page_id })
          # Jump: the tail becomes forward history (LIFO from the
          # end — popped[0] is the next #forward).
          @forward.concat(@stack[(idx + 1)..].reverse)
          @stack = @stack[0..idx]
        else
          @forward.clear
          @stack << route
        end
      end
      arm_fragment(route)
      @ctx.request_repaint
    end

    # Pop to the previous page (the Page back button, X1, the touch
    # edge gesture). A modal on top is dismissed — it never enters
    # the history. Otherwise the page moves into the forward stack.
    def back : Nil
      return lock_warn("back") if @locked
      return unless @stack.size > 1
      if @known_modals.includes?(@stack.last.page_id)
        @stack.pop # a dismissed dialog leaves no history entry
      else
        @forward << @stack.pop
      end
      @pending = nil
      @ctx.request_repaint
    end

    # Bring back the page #back popped (the X2 side button, Alt+→,
    # the right-edge touch pan). While a modal is open it is a no-op —
    # back out of the dialog first.
    def forward : Nil
      return lock_warn("forward") if @locked
      return if @known_modals.includes?(@stack.last.page_id)
      return if @forward.empty?
      route = @forward.pop
      @stack << route
      arm_fragment(route)
      @ctx.request_repaint
    end

    # Is there anywhere to go back to (a page below, or a modal to
    # dismiss)?
    def can_back? : Bool
      @stack.size > 1
    end

    # Is forward history available (and no modal in the way)?
    def can_forward? : Bool
      !@known_modals.includes?(@stack.last.page_id) && !@forward.empty?
    end

    # Replace the top of the stack (no back entry left behind).
    def replace(address : String) : Nil
      return lock_warn("replace(#{address})") if @locked
      @stack.pop if @stack.size > 1
      navigate(address)
    end

    protected def arm_fragment(route : Route) : Nil
      @pending = route.fragment ? route : nil
    end

    # Called by Ui#named_id while a page renders: does this page owe
    # focus to the widget named `name`? Consumes the pending fragment
    # on a match.
    protected def fragment_armed?(name : String) : Bool
      if @active_fragment == name
        @active_fragment = nil
        @pending = nil
        true
      else
        false
      end
    end

    # --- per-frame declaration + render (Context#routes) ---------------

    # A full-window opaque page (renders via Context#page; the back
    # button pops the stack when a page sits below).
    def page(address : String, title : String? = nil,
             &block : Ui ->) : Nil
      register(Route.parse(address), title, modal: false, width: 0.0,
        buttons: [] of String, on_button: nil, block: block)
    end

    # A modal page: an addressable overlay route — the semi-transparent
    # scrim + centered card (Context#modal), focusable/deep-linkable
    # like any page. "A modal is just a page."
    #
    # `buttons:`/`on_button:` ride through to Context#modal's styled
    # footer band (equal-width stretched command buttons); `on_button`
    # fires with the clicked label, after the caller's block ran.
    def modal(address : String, title : String? = nil,
              width : Float64 = 480.0, buttons : Array(String) = [] of String,
              on_button : Proc(String, Nil)? = nil,
              &block : Ui ->) : Nil
      register(Route.parse(address), title, modal: true,
        width: width, buttons: buttons, on_button: on_button, block: block)
    end

    private def register(route : Route?, title : String?, modal : Bool,
                         width : Float64, buttons : Array(String),
                         on_button : Proc(String, Nil)?,
                         block : Proc(Ui, Nil)) : Nil
      return unless route
      @known_modals << route.page_id if modal
      @decls[route.page_id] =
        PageDecl.new(block, title, modal, width, buttons, on_button)
    end

    protected def begin_frame : Nil
      @decls.clear
    end

    # The pages the frame that just rendered declared — the registry
    # is immediate mode (rebuilt by every `ctx.routes` call), so
    # between frames this reads the LAST completed frame. The
    # --selftest page walk snapshots it once, right after the first
    # routed frame.
    def page_ids : Array(String)
      @decls.keys.dup
    end

    protected def render : Nil
      return if @decls.empty? # app declared no pages this frame
      process_nav_input
      @@last_page = @stack.last.to_s

      top = @stack.last
      if (decl = @decls[top.page_id]?)
        if decl.modal?
          render_stack_with_modal_base(top)
        else
          render_page(top, decl)
        end
      else
        render_not_found(top)
      end
    end

    # The top route is a modal: render the topmost full page below it,
    # then every modal route above that base, in stack order.
    private def render_stack_with_modal_base(top : Route) : Nil
      base_idx = @stack.rindex { |r|
        (d = @decls[r.page_id]?) && !d.modal?
      }
      if base_idx.nil?
        render_not_found(top)
        return
      end
      render_page(@stack[base_idx], @decls[@stack[base_idx].page_id].not_nil!)
      # Snapshot: a modal's buttons may pop the stack (router.back)
      # while this loop is still rendering the routes above the base.
      @stack[(base_idx + 1)..].dup.each do |route|
        if (d = @decls[route.page_id]?) && d.modal?
          render_modal(route, d)
        else
          # A non-modal or unregistered route above the base: nothing
          # sensible to draw for it — soft warn and skip.
          warn_once("page not found: #{route}")
        end
      end
    end

    private def render_page(route : Route, decl : PageDecl) : Nil
      on_back = @stack.size > 1 ? -> { self.back; nil } : nil
      @active_fragment = @pending == route ? route.fragment : nil
      # mouse_back: false — the router fires the X1 side button itself
      # (#process_nav_input), so a routed page must not double-fire.
      @ctx.page(route.page, title: decl.title, on_back: on_back,
        mouse_back: false) do |ui|
        decl.block.call(ui)
      end
      @active_fragment = nil
    end

    private def render_modal(route : Route, decl : PageDecl) : Nil
      # The scrim is the modal page's "back": a click on the dimmed
      # area outside the card pops the route (no back button — the
      # card is a content dialog, not a page with a header).
      clicked = @ctx.modal(route.page, width: decl.width, title: decl.title,
        buttons: decl.buttons,
        on_scrim_click: -> { self.back; nil }) do |ui|
        decl.block.call(ui)
      end
      decl.on_button.try &.call(clicked) if clicked
    end

    # The soft "page not found" page — the back button pops, or goes
    # home when there is nothing under the bad route.
    private def render_not_found(route : Route) : Nil
      warn_once("page not found: #{route}")
      on_back = @stack.size > 1 ? -> { self.back; nil } : nil
      @ctx.page("not_found", title: "Not found", on_back: on_back,
        mouse_back: false) do |ui|
        ui.label("Page not found: #{route}")
        if on_back.nil?
          if ui.button("Go to main/root").clicked?
            unless @locked
              # Nothing under the bad route: reset the stack to home.
              @stack = [Route.root]
              @pending = nil
              @ctx.request_repaint
            end
          end
        end
      end
    end

    # ── platform navigation events ─────────────────────────────────
    # Every routed frame, BEFORE the pages render: translate the
    # platform's back/forward affordances into stack moves. Routed
    # pages render with Page's own X1 handling off (mouse_back: false)
    # so nothing double-fires.

    # Touch edge-pan tuning: how close to the screen edge (points) a
    # pan must start, and how far it must travel before it commits.
    EDGE_W     = 24.0
    PAN_COMMIT = 48.0

    private def process_nav_input : Nil
      input = @ctx.input

      # Mouse side buttons — X1 back / X2 forward (routed pages only;
      # standalone Egui::Page keeps its own X1 → on_back).
      back if input.extra1_pressed?
      forward if input.extra2_pressed?

      # Keyboard, the browser pair: Alt+←/→, Cmd/Ctrl+←/→. Only while
      # no text widget holds focus — Option+← is word-navigation in
      # an editor and must not be stolen. Consume the key so keyboard
      # focus navigation does not also move.
      focus = @ctx.memory.focus
      unless focus.wants_text_input? || focus.lock_keyboard?
        mods = input.modifiers
        if (mods.alt || mods.command?) && !mods.shift
          if input.key_pressed?(KeyCode::Left)
            back if input.consume_key(KeyCode::Left)
          elsif input.key_pressed?(KeyCode::Right)
            forward if input.consume_key(KeyCode::Right)
          end
        end
      end

      # Touch: a pan STARTED in a screen edge zone (a finger, not the
      # mouse — a mouse drag from the edge is a selection, not a
      # gesture). Left edge dragging right → back; right edge dragging
      # left → forward. Fires once the commit distance is crossed; a
      # vertical-ish pan (scrolling) never qualifies.
      if input.pointer_pressed? && input.touch_pointer? &&
         (pos = input.pointer_pos)
        screen = input.screen_rect
        if pos.x <= screen.left + EDGE_W
          @nav_pan = {pos, true}
        elsif pos.x >= screen.right - EDGE_W
          @nav_pan = {pos, false}
        end
      end
      if (pan = @nav_pan)
        if input.pointer_down? && (pos = input.pointer_pos)
          dx = pos.x - pan[0].x
          dy = pos.y - pan[0].y
          if dx.abs > PAN_COMMIT && dx.abs > dy.abs * 2.0
            if pan[1]
              back if dx > 0.0
            else
              forward if dx < 0.0
            end
            @nav_pan = nil # fire once per gesture
          end
        else
          @nav_pan = nil # released / canceled — no navigation
        end
      end
    end

    private def lock_warn(what : String) : Nil
      warn_once("navigation locked — #{what} ignored")
    end

    private def warn_once(message : String) : Nil
      return if @warned.includes?(message)
      @warned << message
      Log.warn message
    end
  end

  class Context
    @router : Router? = nil

    # The app's route stack (see `Egui::Router`). Lazy: apps that never
    # call #routes never allocate one.
    def router : Router
      @router ||= Router.new(self)
    end

    def router? : Router?
      @router
    end

    # Declare this frame's pages and render the current route stack
    # when the block ends (see `Egui::Router`):
    #
    #   ctx.routes do |r|
    #     r.page "main/root" { |ui| … }
    #     r.modal "main/confirm", title: "Sure?" { |ui| … }
    #   end
    def routes(& : Router ->) : Nil
      r = router
      r.begin_frame
      yield r
      r.render
    end
  end
end
