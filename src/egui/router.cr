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
# App code NAVIGATES through the `redirect_to` macro (see
# egui/redirects.cr) — the one public door to the stack. It expands to
# Router#route_to and registers the literal address in the compile-time
# redirects table, which the dead-page lint (Egui::Redirects) reads to
# flag declared pages nothing can ever reach. A bare `router.navigate`
# no longer exists — bypassing the table is a compile error. Dynamic
# (computed) addresses use Router#route_to directly and pay a one-time
# "undeclared transition" runtime warning.
#
# A `page` is a full-window opaque Egui::Page replacing everything
# below it in the stack; a `modal` is ALSO a page — an addressable
# overlay route rendered as the semi-transparent scrim + centered
# card (Context#modal look). Back buttons pop the stack; fragments
# land focus on widgets created with a matching `focus_id:`.
#
# History is a JOURNAL (see Egui::NavHistory — global, mutex-guarded
# app state): every page transition truncates the entries above the
# pointer and appends to a ring of the last NavHistory::ROUTE_LIMIT
# routes — browser semantics (back keeps the forward entries
# reachable, a fresh route_to commits to a new branch); #back and
# #forward walk the pointer. MODALS ARE NOT JOURNAL ENTRIES: showing
# a modal
# never touches the journal, #back with a modal on top just dismisses
# it, #forward waits until the dialog is closed, and navigating to a
# page closes the overlays.
#
# Navigation EVENTS come from the platform, handled in #render:
# the mouse X1/X2 ("back"/"forward") side buttons everywhere, a
# two-finger horizontal TRACKPAD swipe (precise scroll — back to the
# left, forward to the right, with natural scrolling), the browser
# keyboard pair Alt+←/→ and Cmd/Ctrl+←/→ (only while no text widget
# holds focus), and on touch screens an edge-started pan (left edge
# → back, right edge → forward — the iOS-style gesture; see
# plans/todo/back_forward_events.md).
#
# Unknown addresses are a SOFT warning: one line on stderr plus a
# "Page not found" page with a back button — never a crash.
#
# The INTERACTIVE WINDOW TITLE: every routed frame the router composes
# the platform window title from the app title (Egui.run `title:` →
# Context#app_title) plus the showing page's name — the page's own
# `title:` declaration, or its I18n entry (Egui::I18n.page_title,
# "main/settings" → "Настройки"): a non-root page with a name reads
# "App - Page" ("Hello - Settings"); the root page and pages without
# one keep the plain app title. Back/forward move the journal, the
# next frame recomposes — no extra plumbing. Only the actual change
# goes through SystemPorts::Window.set_title (which also keeps the
# custom-chrome caption in sync).
#
# Navigation can be frozen: `ctx.router.lock` (or the CLI pair
# `--page main/settings --lock`) pins the current route on screen
# forever — every stack mutation (route_to/back/replace, including a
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

    # The page identity without the fragment — the registry key.
    # Precomputed at construction: the interpolation allocated a fresh
    # string on every call, and the router calls it several times per
    # page per frame (register, known_modals, decls key, render). With
    # #parse memoized a Route is constructed once per address ever,
    # so this is a one-time allocation; struct copies carry the value.
    getter page_id : String

    def initialize(@window : String, @page : String,
                   @fragment : String? = nil)
      @page_id = "#{@window}/#{@page}"
    end

    # Parse `main/settings#widget` → window/page/fragment. A single
    # segment ("settings") means the main window. The legacy window
    # name "root" is an alias for "main". The page part may itself be
    # a slash path — a nested page (`main/settings/debug`, e.g. the
    # engine's built-in debug page) parses with page "settings/debug",
    # page_id "main/settings/debug". Nil for anything unparsable —
    # including windows other than "main" (one window today;
    # multi-window is a separate plan).
    #
    # MEMOIZED (m2-gc): the addresses an app parses are a small static
    # set (the exml document's page ids, literal redirects) — but the
    # exml renderer re-registers every page EVERY frame, and each
    # parse was 2 splits + an Array + the page_id interpolation ≈ 5
    # allocations per page per frame (a 25-page document ≈ 125
    # allocations/frame, visible in the phone alloc log as the
    # Route::parse row). The memo returns the SAME Route (and the same
    # precomputed page_id string) for the same address. Bounded;
    # dynamic addresses (route_to with computed strings) just add
    # entries until the clear.
    def self.parse(address : String) : Route?
      if (hit = @@parse_memo[address]?)
        return hit
      end
      route = parse_uncached(address)
      @@parse_memo.clear if @@parse_memo.size >= 1024
      @@parse_memo[address] = route
      route
    end

    # Unparsable addresses memoize as nil — a warn-once address would
    # otherwise re-parse (and re-allocate its way to the same nil) on
    # every frame. `Hash#[]?` distinguishes "absent" from "cached nil"
    # here because the VALUE type is Route? — a present key with a nil
    # value still hits.
    @@parse_memo = {} of String => Route?

    private def self.parse_uncached(address : String) : Route?
      hash_parts = address.split('#', 2)
      addr = hash_parts[0]?
      frag = hash_parts[1]?
      return nil if addr.nil? || addr.empty?
      case (parts = addr.split('/')).size
      when 1 then window, page = "main", parts[0]
      when 2 then window, page = parts[0], parts[1]
      else        window, page = parts[0], parts[1..].join("/")
      end
      return nil if parts.any? &.empty?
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

    def to_s : String
      fragment ? "#{page_id}##{fragment}" : page_id
    end

    def to_s(io : IO) : Nil
      io << to_s
    end
  end

  # Convention-over-configuration page controller: an app-level object
  # bound to a page id (Router#page_controller). Its hooks fire on base
  # page transitions (Router#render): `on_show` when the page becomes
  # the journal's current page — push, back-to, forward-to, replace, or
  # the first routed frame (the start page) — and `on_hide` when
  # another page takes its place. Both are no-ops by default: a
  # controller that doesn't define a hook simply never reacts, so pages
  # without controllers cost nothing.
  #
  # Modals do not participate: an overlay on top of a page is not
  # navigation (the journal's page stays — see #route_to), so the base
  # page's hooks stay silent while a modal shows.
  #
  # The hooks run synchronously on the frame thread, BEFORE the new
  # page's render block — the same re-entrancy contract as a modal's
  # on_button: no navigation from inside a hook (route_to/back would
  # mutate the journal mid-render; the transition applies next frame).
  abstract class PageController
    # The page became the journal's current page.
    def on_show : Nil
    end

    # The page stopped being the journal's current page.
    def on_hide : Nil
    end

    # Rails-style LAYOUT — the CLASS-level declaration spelling (macro):
    # `layout :menubar` or `layout "menubar"` (nil disables and falls
    # back to the page's markup). Expands to the instance method below,
    # so the two spellings are interchangeable.
    macro layout(name)
      {% unless name.is_a?(StringLiteral) || name.is_a?(SymbolLiteral) || name.is_a?(NilLiteral) %}
        {% raise "layout expects a String or Symbol literal (layout \"menubar\" / layout :menubar), got: #{name}" %}
      {% end %}
      {% if name.is_a?(NilLiteral) %}
        def layout : String?
          nil
        end
      {% else %}
        def layout : String?
          {{ name.id.stringify }}
        end
      {% end %}
    end

    # Rails-style LAYOUT: the name of the exml wrapper this page's
    # content renders inside — a top-level <layout> in the same
    # document (id match) or a layout FILE resolved next to it, Rails
    # folder semantics ("menubar" → layouts/menubar.exml; "common/my"
    # → layouts/common/my.exml — the name is a path INTO the layouts
    # folder; then <name>.exml beside the document as the loose
    # fallback). The layout's <yield/> marks where the page's own
    # markup renders; everything around it is the shared chrome
    # (a menubar repeated on many pages lives THERE, once).
    # Nil (the default) renders the page bare. Overrides the page's
    # layout="..." attribute — the programmatic declaration wins,
    # like Rails' controller `layout` call. The class-level macro
    # above is the idiomatic spelling.
    def layout : String?
      nil
    end
  end

  # Typed page controller: holds the app instance so hooks reach its
  # state and actions. Subclass `Egui::AppPageController(MyApp)` and
  # the `app` getter is typed — no per-class constructor boilerplate.
  abstract class AppPageController(AppType) < PageController
    getter app : AppType

    def initialize(@app : AppType)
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
      # Draw the standard page header (round back button + title
      # band)? `header: false` — the page owns its header chrome.
      getter? header : Bool
      # CSS `overflow-y: auto` on the page body (see Page#show)? Pages
      # that pin content to the viewport (a full-window canvas) opt out
      # with `scroll: false`.
      getter? scroll : Bool

      def initialize(@block : Proc(Ui, Nil), @title : String?,
                     @modal : Bool, @width : Float64,
                     @buttons : Array(String) = [] of String,
                     @on_button : Proc(String, Nil)? = nil,
                     @header : Bool = true, @scroll : Bool = true)
      end
    end

    # The navigation journal lives in the global Egui::NavHistory (app
    # state, mutex-guarded — the last ROUTE_LIMIT transitions plus the
    # modal overlays). The router keeps only per-frame and
    # gesture-local state here.
    # Page ids ever registered as modal (r.modal) — modals are
    # persistent knowledge, not per-frame: #route_to classifies its
    # target through this even before the first frame declared it.
    @known_modals : Set(String) = Set(String).new
    # A touch pan started in a screen edge zone: (start pos, from the
    # LEFT edge?) — see #process_nav_input.
    @nav_pan : Tuple(Pos2, Bool)? = nil
    # The trackpad back/forward gesture — a STATEFUL widget fed by the
    # scroll phase bits (fingers-on-glass / momentum / lift-off). It
    # holds the displacement through finger pauses (a resting finger
    # emits no events), snaps back after a short release and commits
    # past the travel/velocity thresholds. See Egui::NavGesture.
    @nav_gesture : NavGesture = NavGesture.new
    # The edge indicator this frame (see #draw_nav_hint): which edge,
    # how far into the gesture (0..1, clamped) and at what height.
    # Nil when no navigation gesture is in progress OR the gesture's
    # direction has nowhere to go (see #process_nav_input).
    getter nav_hint : NamedTuple(side: Symbol, progress: Float64, y: Float64)? = nil
    # Apps with horizontally-scrollable routed content can turn the
    # trackpad swipe off — until the scroll-consumption plumbing lets
    # the router know a widget already took the deltas.
    property? trackpad_swipe : Bool = true
    # The route whose #fragment still owes a focus (set by route_to,
    # cleared when a widget with a matching focus_id takes it).
    @pending : Route?
    # The fragment of the page being rendered RIGHT NOW (nil while no
    # page block runs) — scopes focus names to their own page.
    @active_fragment : String? = nil
    @decls : Hash(String, PageDecl) = {} of String => PageDecl
    @warned : Set(String) = Set(String).new
    @locked : Bool = false
    # The last window title this router applied (nil = nothing yet) —
    # #sync_window_title calls the Window port only on an actual
    # change, so a routed frame costs one string compare while idle.
    @window_title : String? = nil
    # Page controllers by page id (Router#page_controller) — app-level
    # objects that persist for the app's lifetime, unlike @decls (the
    # per-frame render registry). Their on_show/on_hide fire on base
    # page transitions (see #render / #fire_page_hooks).
    @page_controllers : Hash(String, PageController) =
      Hash(String, PageController).new
    # The page id whose on_show last fired (nil = no routed frame yet).
    # The hook diff is idempotent per page, so a re-route to the page
    # already on top never re-fires.
    @hooked_page : String? = nil

    def initialize(@ctx : Context)
      # A new Router is a new app boot: the global journal starts
      # fresh at main/root (spec isolation rides the same rule).
      NavHistory.reset
      @pending = nil
    end

    # The address on screen — the top modal when one is open, the
    # journal page otherwise (see Egui::NavHistory).
    def current : Route
      NavHistory.current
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

    # Freeze the route stack: while locked, #route_to, #back and
    # #replace are soft no-ops (one warning per call), so the app
    # stays on #current forever. Everything that moves the stack
    # funnels through those three methods — the page back button, the
    # modal scrim click, modal buttons, CLI --page deep links — so one
    # guard covers them all. A page that "auto-completes" by calling
    # a navigating page keeps rendering instead of leaving.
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

    # App code never calls this directly — it is the expansion target
    # of the `redirect_to` macro (the one public navigation door; see
    # egui/redirects.cr). Framework internals (the CLI --page deep
    # link, the pages inspector) pass `internal: true` to skip the
    # undeclared-transition cross-check.
    #
    # Push an address ("main/settings#theme"). A MODAL target (a page
    # registered through r.modal) rides as an overlay without
    # touching the journal — modals are not navigation. A page
    # target truncates the forward entries above the pointer and
    # appends to the journal as a NEW entry (browser semantics: a
    # revisit is a new visit — the journal records the walk order),
    # capped at NavHistory::ROUTE_LIMIT (the oldest entry shifts
    # out). Idempotent for the page the pointer already sits on.
    # Navigating to a page closes the open overlays. The fragment
    # (if any) is armed to focus a `focus_id:`-named widget on the
    # page. Unparsable addresses are a soft warning, nothing changes.
    def route_to(address : String, *, internal : Bool = false) : Nil
      return lock_warn("route_to(#{address})") if @locked
      unless (route = Route.parse(address))
        warn_once("page not found: #{address}")
        return
      end
      Redirects.note_transition(route.page_id) unless internal
      from = NavHistory.current
      if @known_modals.includes?(route.page_id)
        NavHistory.show_modal(route)
        STDERR.puts "NAV #{from} → #{NavHistory.current} (modal)" \
          if from != NavHistory.current
      else
        NavHistory.go_to(route)
        if from != NavHistory.current
          STDERR.puts "NAV #{from} → #{NavHistory.current} " \
                      "(journal #{NavHistory.pos + 1}/#{NavHistory.journal.size})"
        end
      end
      arm_fragment(route)
      @ctx.request_repaint
    end

    # Pop to the previous page (the Page back button, X1, the touch
    # edge gesture). A modal on top is dismissed — it never enters
    # the journal. Otherwise the journal pointer steps back one
    # transition. A successful move logs
    # BACK_TO <from> → <to> on stderr — the one-line trace every
    # navigation source (button, key, gesture) funnels through.
    def back : Nil
      return lock_warn("back") if @locked
      from = NavHistory.current
      return unless NavHistory.back
      @pending = nil
      STDERR.puts "BACK_TO #{from} → #{NavHistory.current} " \
                  "(journal #{NavHistory.pos + 1}/#{NavHistory.journal.size})"
      @ctx.request_repaint
    end

    # Step the journal pointer forward (the X2 side button, Alt+→,
    # the right-edge touch pan). While a modal is open it is a no-op —
    # back out of the dialog first. Logs FORWARD_TO <from> → <to>.
    def forward : Nil
      return lock_warn("forward") if @locked
      from = NavHistory.current
      return unless NavHistory.forward
      route = NavHistory.current
      arm_fragment(route)
      STDERR.puts "FORWARD_TO #{from} → #{route} " \
                  "(journal #{NavHistory.pos + 1}/#{NavHistory.journal.size})"
      @ctx.request_repaint
    end

    # Is there anywhere to go back to (a journal entry below, or a
    # modal to dismiss)?
    def can_back? : Bool
      NavHistory.can_back?
    end

    # Is forward available (pointer not at the journal's end, no
    # modal in the way)?
    def can_forward? : Bool
      NavHistory.can_forward?
    end

    # Overwrite the journal entry under the pointer (no new
    # transition left behind) and close the overlays.
    def replace(address : String) : Nil
      return lock_warn("replace(#{address})") if @locked
      unless (route = Route.parse(address))
        warn_once("page not found: #{address}")
        return
      end
      if @known_modals.includes?(route.page_id)
        NavHistory.show_modal(route)
        arm_fragment(route)
      else
        NavHistory.replace_page(route)
        @pending = nil
      end
      @ctx.request_repaint
    end

    # Bind a page controller to a page id (convention over
    # configuration): the instance persists for the app's lifetime and
    # its on_show/on_hide fire on base page transitions (see #render).
    # Re-binding the same id replaces the controller. Register from app
    # init — `ctx.router.page_controller("main/gallery",
    # MyPage.new(app))`.
    def page_controller(page_id : String, controller : PageController) : Nil
      @page_controllers[page_id] = controller
    end

    # The controller bound to a page id, if any (see #page_controller) —
    # the renderer reads #layout from here when wrapping a page.
    def page_controller(page_id : String) : PageController?
      @page_controllers[page_id]?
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
    # button pops the stack when a page sits below). `header: false`
    # suppresses the standard page header — the round back button +
    # title band — for a page that draws its own header chrome; the
    # OS window title (#sync_window_title) and the keyboard/mouse/
    # trackpad back affordances keep working.
    def page(address : String, title : String? = nil, header : Bool = true,
             scroll : Bool = true, &block : Ui ->) : Nil
      register(Route.parse(address), title, modal: false, width: 0.0,
        buttons: [] of String, on_button: nil, header: header,
        scroll: scroll, block: block)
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
        width: width, buttons: buttons, on_button: on_button,
        header: true, scroll: true, block: block)
    end

    private def register(route : Route?, title : String?, modal : Bool,
                         width : Float64, buttons : Array(String),
                         on_button : Proc(String, Nil)?, header : Bool,
                         scroll : Bool, block : Proc(Ui, Nil)) : Nil
      return unless route
      @known_modals << route.page_id if modal
      @decls[route.page_id] =
        PageDecl.new(block, title, modal, width, buttons, on_button, header,
          scroll)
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

    # Any page declared this frame? Context#routes decides whether the
    # engine's built-in debug page is worth injecting — an app that
    # declared nothing this frame keeps the old "no pages → no render"
    # behavior (see Egui::DebugPage).
    def declared_pages? : Bool
      !@decls.empty?
    end

    # The window title the router last applied (see the file header —
    # "App - Page" while a named non-root page shows). Nil when the
    # driver never supplied an app title: the platform title is left
    # exactly as it booted.
    def window_title : String?
      @window_title
    end

    # Compose and apply the interactive window title (file header):
    # "App - Page" while a non-root page with a name shows — the
    # page's `title:` declaration or its I18n entry — plain app title
    # on the root page / a nameless page. A nil app title (headless
    # runs without a driver) opts out entirely.
    private def sync_window_title(base : Route, decl : PageDecl?) : Nil
      app_title = @ctx.app_title
      return if app_title.nil?
      page_title = unless base == Route.root
        decl.try(&.title) || I18n.page_title(base.page_id)
      end
      wanted = page_title ? "#{app_title} - #{page_title}" : app_title
      return if @window_title == wanted
      @window_title = wanted
      SystemPorts::Window.set_title(wanted)
    end

    protected def render : Nil
      return if @decls.empty? # app declared no pages this frame
      process_nav_input
      draw_nav_hint

      # Self-heal the pre-first-frame window: a modal addressed before
      # the app declared its pages sits in the journal as a page
      # (the modal registry was empty then) — move it to the overlays.
      if @known_modals.includes?(NavHistory.page.page_id)
        NavHistory.move_pointer_to_modals
      end

      @@last_page = NavHistory.current.to_s

      base = NavHistory.page
      fire_page_hooks(base)
      if (decl = @decls[base.page_id]?) && !decl.modal?
        sync_window_title(base, decl)
        render_page(base, decl)
      else
        sync_window_title(base, nil)
        render_not_found(base)
      end

      # Snapshot: a modal's buttons may move the stack (router.back) while
      # this loop is still rendering the overlays above the base.
      NavHistory.modals.each do |route|
        if (d = @decls[route.page_id]?) && d.modal?
          render_modal(route, d)
        else
          # An unregistered or non-modal overlay route: nothing
          # sensible to draw for it — soft warn and skip.
          warn_once("page not found: #{route}")
        end
      end
    end

    # Base-page transition hooks (PageController): the diff runs here —
    # the one place every routed frame passes through, AFTER the modal
    # self-heal — so push/back/forward/replace/reset/deep-links all
    # fire the same. on_hide of the page leaving the top runs before
    # on_show of the page taking it; pages without controllers are two
    # hash lookups. The new page's on_show fires BEFORE its render
    # block this frame (see #render).
    private def fire_page_hooks(base : Route) : Nil
      page_id = base.page_id
      return if @hooked_page == page_id
      if (old = @hooked_page) && (ctrl = @page_controllers[old]?)
        ctrl.on_hide
      end
      if (ctrl = @page_controllers[page_id]?)
        ctrl.on_show
      end
      @hooked_page = page_id
    end

    private def render_page(route : Route, decl : PageDecl) : Nil
      # header: false — the page draws its own header chrome: no
      # standard back button, no title band (the OS window title
      # still composes from decl.title in #sync_window_title).
      on_back = decl.header? && NavHistory.can_back? ? -> { self.back; nil } : nil
      title = decl.header? ? decl.title : nil
      @active_fragment = @pending == route ? route.fragment : nil
      # mouse_back: false — the router fires the X1 side button itself
      # (#process_nav_input), so a routed page must not double-fire.
      @ctx.page(route.page, title: title, on_back: on_back,
        mouse_back: false, scroll: decl.scroll?) do |ui|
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
    # home when the journal is already at its start.
    private def render_not_found(route : Route) : Nil
      warn_once("page not found: #{route}")
      on_back = NavHistory.can_back? ? -> { self.back; nil } : nil
      @ctx.page("not_found", title: "Not found", on_back: on_back,
        mouse_back: false) do |ui|
        ui.label("Page not found: #{route}")
        if on_back.nil?
          if ui.button("Go to main/root").clicked?
            unless @locked
              # Nothing under the bad route: reset the journal home.
              NavHistory.reset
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

    # Touch edge-pan tuning — DERIVED from the window width, not fixed
    # pixels: a 48pt commit distance tuned on a phone is a hair's
    # travel on a 27" window. The edge zone is 1/16 of the width
    # (clamped 20..64 so degenerate windows stay usable). The commit
    # distance is 30% of the width on EVERY screen (the user's spec):
    # the finger drags the indicator up to a third of the screen, and
    # RELEASING past that navigates — the indicator stops growing at
    # the threshold and a release short of it just snaps back.
    private def edge_w(width : Float64) : Float64
      (width / 16.0).clamp(20.0, 64.0)
    end

    private def pan_commit(width : Float64) : Float64
      width * 0.3
    end

    # Trackpad swipe tuning: the backend delivers precise deltas as
    # sapp units (points ×0.1 — sokol's hasPreciseScrollingDeltas
    # scaling), so the router scales them back to points. ScrollArea's
    # PRECISE_SCALE is a separate knob (its scroll SPEED multiplier)
    # and does NOT apply here: the back/forward gesture must commit on
    # physical finger travel. The commit thresholds live in
    # NavGesture (THRESHOLD / FLICK / RELEASE).
    SWIPE_SCALE = 10.0 # sapp units → points

    # Apply a gesture commit direction to the journal (with the debug
    # diagnostics when there is nowhere to go).
    private def nav_apply(action : Symbol?) : Nil
      case action
      when :back
        if can_back?
          back
        else
          STDERR.puts "[nav] back swipe fired — nowhere to go " \
                      "(already at the bottom of the stack)"
        end
      when :forward
        if can_forward?
          forward
        else
          STDERR.puts "[nav] forward swipe fired — the journal " \
                      "pointer is already at its end (back first)"
        end
      end
    end

    private def process_nav_input : Nil
      input = @ctx.input
      @nav_hint = nil # gestures below re-arm it for THIS frame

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

      # Trackpad: a two-finger horizontal swipe arrives as PRECISE
      # scroll with a dominant x delta, classified by the backend
      # phase bits (fingers-on-glass / momentum tail / lift-off —
      # Event#scroll_gesture?). NavGesture keeps the state, so the
      # edge indicator tracks the fingers DIRECTLY: it holds while
      # they rest on the glass (a pause emits no events), vanishes
      # the frame they lift short of a commit and commits past the
      # travel/velocity/toss thresholds. The user's convention — "swipe
      # left = back": with natural scrolling, fingers LEFT gives
      # positive scroll.x → back; fingers RIGHT → forward.
      # The indicator only arms when the swiped direction can actually
      # navigate — a dead end draws nothing.
      # router.trackpad_swipe = false opts out (for routed pages that
      # scroll horizontally). Notched wheels never qualify (imprecise).
      if trackpad_swipe?
        g = @nav_gesture
        s = input.scroll
        action : Symbol? = nil
        if s != Vec2.zero && input.scroll_precise? && s.x.abs > s.y.abs
          dx = (s.x * SWIPE_SCALE).to_f32
          action = if input.scroll_gesture?
                     g.drag(dx, fresh: input.scroll_began?)
                   else
                     g.momentum
                   end
        end
        # The lift-off event may carry a zero delta (sokol sends the
        # terminal NSEvent with empty scrollingDeltaX/Y) — evaluate
        # the release OUTSIDE the delta gate. A drag that committed
        # this same frame wins (the lift just exits :consumed).
        if input.scroll_end?
          lift_action = g.lift
          action ||= lift_action
        end
        g.tick(input.dt.to_f32)
        nav_apply(action)
        if ENV["EGUI_NAV_DEBUG"]? && g.phase != :idle
          STDERR.puts "[nav] %s x=%+.1f p=%.2f" %
            {g.phase, g.displacement, g.hint_progress}
        end
        if g.hint? && (g.hint_side == :left ? can_back? : can_forward?)
          vs = @ctx.visible_screen
          @nav_hint = {
            side: g.hint_side,
            progress: g.hint_progress.to_f64,
            y: input.pointer_pos.try(&.y) ||
               (vs.rect.top + vs.height / 2.0),
          }
        end
      end

      # Touch: a pan STARTED in a screen edge zone (a finger, not the
      # mouse — a mouse drag from the edge is a selection, not a
      # gesture). Left edge dragging right → back; right edge dragging
      # left → forward. The RELEASE is the verdict, browser-style:
      # a horizontal-dominant drag past 30% of the screen width
      # navigates, anything shorter snaps back (the indicator just
      # vanishes). A vertical-ish pan (scrolling) never qualifies.
      # Android gesture navigation: while the OS owns the edges
      # (@ctx.system_gesture_nav? — the system-gestures probe), its
      # back/forward gesture intercepts edge pans anyway; ours stays
      # off (it only drew the preview UI on top of the stolen
      # touches) — BACK itself arrives via the driver's Escape
      # arbitration and pops the stack there.
      if !@ctx.system_gesture_nav? && input.pointer_pressed? &&
         input.touch_pointer? && (pos = input.pointer_pos)
        # Edge zones live at the VISIBLE screen's edges (system bars
        # overlay the raw screen on Android) — pointer coordinates
        # share the space, only the zone bounds shrink.
        screen = @ctx.visible_screen.rect
        edge = edge_w(screen.width)
        if pos.x <= screen.left + edge
          @nav_pan = {pos, true}
        elsif pos.x >= screen.right - edge
          @nav_pan = {pos, false}
        end
      end
      if (pan = @nav_pan)
        commit = pan_commit(@ctx.visible_screen.width)
        if input.pointer_released? && (pos = input.pointer_pos)
          # The finger left the glass — evaluate the whole drag at
          # once: distance AND direction dominance.
          dx = pos.x - pan[0].x
          dy = pos.y - pan[0].y
          if dx.abs >= commit && dx.abs > dy.abs * 2.0
            if pan[1]
              back if dx > 0.0
            else
              forward if dx < 0.0
            end
          end
          @nav_pan = nil # the gesture is over either way
        elsif input.pointer_down? && (pos = input.pointer_pos)
          dx = pos.x - pan[0].x
          # The preview only shows where the gesture can actually go:
          # a drag toward a dead end (no journal entry that way) draws
          # nothing instead of teasing a transition that will not fire.
          if pan[1] && dx > 0.0 && can_back?
            # Left-edge drag to the right — the back preview. The
            # progress clamps at 1.0: past the commit distance the
            # indicator holds its size, it does not keep growing.
            @nav_hint = {side: :left,
                         progress: (dx / commit).clamp(0.0, 1.0),
                         y: pos.y}
          elsif !pan[1] && dx < 0.0 && can_forward?
            @nav_hint = {side: :right,
                         progress: (dx.abs / commit).clamp(0.0, 1.0),
                         y: pos.y}
          end
        else
          @nav_pan = nil # canceled / the pointer vanished — no navigation
        end
      end
    end

    # The navigation-gesture preview: a HILL growing from the screen
    # edge the navigation would come FROM — left edge + ‹ chevron for
    # back, right edge + › for forward — INTO the screen, the direction
    # of the drag (the browser/Android predictive-back affordance). The
    # Gaussian bell ("normal distribution") is the protrusion profile
    # ALONG the edge: deepest at the finger's height, decaying smoothly
    # to nothing above and below — ONE hill leaning into the drag, not
    # a shape mirrored around the gesture line. A BLACK hill (the
    # user's spec — was the hyperlink accent) with a white arrow so it
    # reads on any page, capped at 15% of the screen (depth vs width,
    # height vs height). Drawn in the Foreground layer so it rides
    # above whatever page is showing; nothing when no gesture is in
    # progress or the gesture's direction has nowhere to go.
    private def draw_nav_hint : Nil
      hint = @nav_hint
      return unless hint && hint[:progress] > 0.05

      painter = @ctx.painter
      screen = @ctx.visible_screen.rect

      left = hint[:side] == :left
      dir = left ? 1.0 : -1.0
      edge_x = left ? screen.left : screen.right
      # The hill's DEPTH — how far it protrudes from the edge into the
      # drag direction: the same 44→74pt growth with the gesture's
      # progress (the old disc radius), then capped at 15% of the
      # screen together with the bell's height.
      depth = 44.0 + 30.0 * hint[:progress]
      half_h = 0.8 * depth # 2.5 sigma — where the bell dies out
      scale = {1.0, screen.width * 0.15 / depth,
               screen.height * 0.15 / (2.0 * half_h)}.min
      depth *= scale
      half_h *= scale
      cy = hint[:y].clamp(screen.top + half_h + 2.0,
                          screen.bottom - half_h - 2.0)

      # The bell: the protrusion depth at dy above/below the gesture
      # height — max at the finger, a normal-distribution falloff to
      # ~4% of the depth at the bell's ends.
      sigma = 0.32 * depth
      bell = ->(dy : Float64) do
        depth * Math.exp(-(dy * dy) / (2.0 * sigma * sigma))
      end

      # Fade in over the first half of the gesture, then solid.
      ramp = ((hint[:progress] - 0.05) / 0.5).clamp(0.0, 1.0)
      fill = Color32.new(0, 0, 0,
        ((0.55 + 0.45 * ramp) * 255.0).round.to_u8)
      arrow = Color32.new(245, 245, 245,
        ((0.7 + 0.3 * ramp) * 255.0).round.to_u8)

      painter.layer = Order::Foreground
      painter.clip = screen

      # One triangle fan from the edge point at the gesture height: the
      # hill region is star-shaped from there (the profile is unimodal
      # in dy), so the fan fills it EXACTLY — one translucent shape, no
      # seams between slices. Both backends antialias it (the SDF
      # software raster / 4x MSAA).
      center = Pos2.new(edge_x, cy)
      segments = 24
      ring = [] of Pos2
      (segments + 1).times do |i|
        dy = -half_h + 2.0 * half_h * i / segments
        ring << Pos2.new(edge_x + dir * bell.call(dy), cy + dy)
      end
      ring.size.times do |i|
        j = (i + 1) % ring.size
        painter.triangle(center, ring[i], ring[j], fill)
      end

      # The chevron sits inside the hill's belly, past its tip.
      icon_d = depth * 0.55
      icon = Rect.from_min_size(
        Pos2.new(edge_x + dir * depth * 0.38 - icon_d / 2.0,
                 cy - icon_d / 2.0),
        Vec2.new(icon_d, icon_d))
      Icons.draw(painter, left ? :left : :right, icon, arrow, 2.5)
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
      # Встроенная страница «Отладка» (main/settings/debug) — доступна в
      # каждом приложении по умолчанию; только когда приложение вообще
      # объявило страницы (иначе сохраняем старое «нет страниц — нет
      # рендера»). Там же применяется сохранённый «Режим оформления»
      # (форс вьюпорта media-условий — с первого кадра). См.
      # egui/debug_page.cr.
      DebugPage.declare(r, self) if r.declared_pages?
      r.render
    end

    # Delegate for the `redirect_to` macro — the macro's target may be
    # a Context or a Router, both spell `route_to` (see egui/redirects.cr).
    def route_to(address : String) : Nil
      router.route_to(address)
    end
  end
end
