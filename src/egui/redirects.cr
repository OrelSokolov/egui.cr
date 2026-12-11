# redirects.cr — the transitions table and the dead-page lint.
#
# Navigation from Crystal code goes through ONE public door: the
# `redirect_to` macro (used anywhere an app moves the router — a
# button handler, a menu action, an exml action closure):
#
#   redirect_to ctx, "main/settings"     # ctx or router — both work
#
# At RUNTIME it expands to `ctx.route_to("main/settings")` — the
# router's internal entry (Router#route_to; a bare `router.navigate`
# no longer exists, so bypassing the table does not compile). At
# COMPILE TIME the literal address is appended to
# `Egui::REDIRECTS_TABLE` — a macro-mutated array that persists
# across macro expansions (verified in tmp/nav_macro_probe1..7.cr).
#
# Together with the literal `href="main/page"` attributes of exml
# `<button>`/`<menu-item>` markup (scanned statically by the exml
# renderer) the table is the app's declared EDGE SET. The dead-page
# lint is set arithmetic, run once after the first routed frame:
#
#   P      = declared pages  (Router#page_ids: r.page/r.modal in
#             Crystal, <page>/<modal> in exml documents)
#   E_cr   = redirect_to targets  (compile-time REDIRECTS_TABLE)
#   E_xml  = literal href= targets (exml static scan)
#   Entry  = {"main/root"} ∪ the CLI --page deep link
#
#   DEAD = P \ (E_cr ∪ E_xml ∪ Entry)   → one STDERR line per page,
#   never a crash. An exml page marked `disabled` never joins P at all
#   (it is not registered — see Exml::Renderer#render_routes), so the
#   lint stays quiet about it: unreachable by design. Two runtime
#   guards keep the contract honest:
#   Router#route_to warns once per address that is NOT in the table
#   ("undeclared transition" — a dynamic address, or a forgotten
#   declaration), and an empty edge set with pages declared warns
#   that the check is blind (macro expansion order broke).
#
# WHY THE TABLE IS READ WHERE IT IS: `macro finished` hooks run
# BEFORE method bodies are semantically analyzed, so a hook would
# always see an empty table (probes 3/4). Inline macro calls expand
# when their enclosing method is analyzed; every driver's frame loop
# calls `app.update` and then `Context#end_frame` in the same body,
# so the `redirects_frame_check` call inside end_frame is analyzed
# AFTER the whole app update tree — the read happens last and the
# table is complete.

module Egui
  # The compile-time accumulation target. Macro calls append literal
  # addresses here during semantic analysis; `redirects_frame_check`
  # reads it back from Context#end_frame (see the file comment).
  # Dedup happens at the read (a Set), duplicates in the array are
  # harmless.
  REDIRECTS_TABLE = [] of String

  # Runtime half of the contract: the installed copy of the compile
  # table, the exml href scan, the entry points and the lint itself.
  # Global process state, mutex-free — everything happens on the
  # frame thread, like the rest of the router bookkeeping.
  module Redirects
    # The compile-time table as of the first frame check (nil until
    # the redirects_frame_check call in end_frame installs it).
    @@baked : Set(String)? = nil
    # Literal href= targets from exml markup (declared by the
    # renderer's static scan; hot reload only ever ADDS entries).
    @@markup : Set(String) = Set(String).new
    # Entry pages: the navigation root plus CLI --page deep links.
    # Nobody navigates TO an entry page, so they are exempt from the
    # dead-page math by definition.
    @@entries : Set(String) = Set{"main/root"}
    # Addresses already warned about (warn_once semantics).
    @@warned : Set(String) = Set(String).new
    # The lint ran (one dead-page report per process).
    @@done : Bool = false

    def self.reset : Nil
      # Spec isolation: the whole module is process-global state.
      @@baked = nil
      @@markup.clear
      @@entries = Set{"main/root"}
      @@warned.clear
      @@done = false
    end

    # The compile table arrives here, once, from the
    # redirects_frame_check expansion inside Context#end_frame.
    def self.install(table : Enumerable(String)) : Nil
      @@baked = Set(String).new(table)
    end

    def self.installed? : Bool
      !@@baked.nil?
    end

    # A literal `href="…"` target found by the exml static scan.
    # Unparsable values are skipped (Route.parse already warned the
    # app at runtime); interpolated hrefs cannot be declared
    # statically — their transitions cross-check at runtime instead.
    def self.declare_markup(address : String) : Nil
      @@markup << address
    end

    # An entry page: the router's start route or a CLI --page deep
    # link (the driver notes it before the first frame).
    def self.note_entry(route : Route) : Nil
      @@entries << route.page_id
    end

    # The runtime guard: Router#route_to reports every transition
    # here. True when the address was NOT declared anywhere — the
    # warning went to STDERR exactly once (return value for specs).
    # Only active when the compile table was non-empty at bake: the
    # guard exists to catch bypasses in apps that USE redirect_to —
    # a compilation with no redirect_to sites (specs, pure-exml
    # apps) has nothing to cross-check against.
    def self.note_transition(page_id : String) : Bool
      return false unless baked = @@baked
      return false if baked.empty?
      return false if @@warned.includes?(page_id)
      return false if baked.includes?(page_id) ||
                      @@markup.includes?(page_id) ||
                      @@entries.includes?(page_id)
      @@warned << page_id
      STDERR.puts "REDIRECT undeclared transition: #{page_id} — " \
                  "declare it with redirect_to (or href= in markup)"
      true
    end

    # The per-frame tick from Context#end_frame: installs the baked
    # table on the first call, waits for the first routed frame
    # (page registry non-empty), then runs the dead-page lint once.
    # The table comes in through the BLOCK so the array literal
    # bakes into the expansion but is only built while the check has
    # not run yet — a settled frame costs one class-var read.
    # Returns the dead page ids (empty when nothing was checked).
    #
    # A compilation that declared NO transitions anywhere (an empty
    # table and no markup edges — spec harnesses, a transition-free
    # app) skips the lint silently: there is nothing to subtract.
    #
    # Early returns hand out EMPTY, not a fresh `[] of String` — the
    # tick runs every frame and a per-frame array literal was part of
    # the empty-frame allocation floor (zero-alloc stationary frame).
    EMPTY = [] of String

    def self.tick(ctx : Context, &table : -> Array(String)) : Array(String)
      return EMPTY if @@done
      install(table.call) if @@baked.nil?
      router = ctx.router?
      return EMPTY if router.nil? || router.page_ids.empty?
      @@done = true
      return EMPTY if @@baked.not_nil!.empty? && @@markup.empty?
      check(ctx)
    end

    # The lint itself — separated from #tick so specs can drive it
    # through #tick with an explicit table. Prints the report,
    # returns the dead page ids (specs assert on the value).
    private def self.check(ctx : Context) : Array(String)
      pages = ctx.router.not_nil!.page_ids
      declared = @@baked.not_nil!.dup
      declared.concat(@@markup)
      declared.concat(@@entries)
      dead = pages.reject { |p| declared.includes?(p) }
      dead.each do |page|
        Log.red "DEAD PAGE #{page} — declared but no transition " \
                "targets it (redirect_to / href=); unreachable"
      end
      dead
    end

    # The literal href= targets the exml renderer's static scan has
    # declared so far (specs read this; runtime code goes through
    # #declare_markup).
    def self.markup_edges : Array(String)
      @@markup.to_a
    end

    # The installed copy of the compile-time table (specs read this
    # after driving #tick or the redirects_frame_check macro).
    def self.baked : Set(String)?
      @@baked
    end
  end
end

# The ONE public navigation entry for app code. `target` is a Context
# or a Router; `address` must be a page-address STRING LITERAL —
# compile-time registration is the whole point. A dynamic (computed)
# address does not compile: use Router#route_to on purpose and accept
# the one-time "undeclared transition" runtime warning.
macro redirect_to(target, address)
  {% unless address.is_a?(StringLiteral) %}
    {% raise "redirect_to needs a literal page address (got: #{address}) — " \
             "a computed address cannot be registered in the redirects " \
             "table; use router.route_to(#{address}) deliberately" %}
  {% end %}
  {% Egui::REDIRECTS_TABLE << address %}
  {{ target }}.route_to({{ address }})
end

# The late read of Egui::REDIRECTS_TABLE. Expanded ONCE inside
# Context#end_frame (see the file comment for why that call site):
# after every driver has analyzed `app.update`, so by expansion time
# every redirect_to call site in the app has registered. An empty
# table still needs a typed literal — a bare `[]` does not infer.
macro redirects_frame_check(ctx)
  Egui::Redirects.tick({{ ctx }}) do
    {% if Egui::REDIRECTS_TABLE.empty? %} [] of String {% else %} {{ Egui::REDIRECTS_TABLE }} {% end %}
  end
end
