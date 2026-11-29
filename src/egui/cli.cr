# Framework CLI options for apps launched through Backend.run: today
# the deep-link flag,
#
#   --page main/settings#theme
#
# which navigates the router straight to a page (and optionally focuses
# a widget) — how screenshots capture apps in specific states and how
# you jump into a debug state without clicking there. Its companion,
#
#   --lock
#
# freezes the router right after that deep link (Egui::Router#lock):
# the opened page stays on screen forever — nothing navigates away,
# not even a page that "auto-completes" by itself (screenshot/observing
# mode). Covers the exml slot idiom too (the standard `page`/`tab`
# store slots freeze — nav=/back=/bind= writes become no-ops).
# Without --page it just locks the current route. The inspector
# launch pair,
#
#   --style-inspector   # the element/style panel on from the start
#   --page-inspector    # the pages sidebar on from the start
#
# forces the corresponding inspector panel open at launch (see
# base_inspector.cr / pages_inspector.cr), overriding the app's
# `Egui.run(inspector:)` choice — a `inspector: :hidden` app can be
# launched with either panel visible without a code change. They
# imply the inspector subsystem (right-click «Inspect …» picks work
# too). And the integration smoke-test flags,
#
#   --selftest
#
# which walks every page the app registers, in turn, quitting 0 on a
# clean walk (an app that registers no pages passes vacuously) and
# exiting 1 on a crash (see egui/selftest.cr), plus its
# windowless CI/Docker mode,
#
#   --headless [--shots dir]
#
# which drives the same walk on a pure-Crystal frame loop — no sokol
# window, no GL, no display (see egui/driver/headless.cr). `--shots`
# writes one CPU-rasterized PNG per walked page as CI artifacts, and
# the listing flag,
#
#   --pages
#
# which prints every page the app registers (modals included), one
# id per line on STDOUT, and quits — collected on the same windowless
# frame loop, no walk (see egui/driver/headless.cr).
# Everything else (file arguments, app-specific flags like notepad's
# `--theme`) passes through untouched, so apps keep their own ARGV
# parsing.
#
# The scan is hand-rolled on purpose: OptionParser delivers an unknown
# flag to BOTH the invalid_option callback and the leftover args, which
# duplicates it in the pass-through list.

module Egui
  module CLI
    # The selftest flag survives an app's own pre-parse: routed apps
    # (notepad) call CLI.parse at their entry point BEFORE Egui.run,
    # which consumes ARGV in place — a purely framework-internal flag
    # must still reach the Backend.run parse. (--page deliberately
    # does NOT get this: apps consume the route themselves.) The
    # --headless/--shots pair and --pages get the same survival for
    # the same reason.
    @@selftest = false
    @@headless = false
    @@shots_path : String? = nil
    @@pages = false
    # The inspector launch pair gets the same pre-parse survival.
    @@style_inspector = false
    @@page_inspector = false

    # True when --selftest was seen by ANY CLI.parse this process —
    # the framework's run reads this in addition to its own parse.
    def self.selftest? : Bool
      @@selftest
    end

    # True when --headless was seen by ANY CLI.parse this process —
    # the windowless CI mode flag (see egui/driver/headless.cr).
    def self.headless? : Bool
      @@headless
    end

    # The --shots directory from ANY CLI.parse (nil = no artifacts) —
    # only meaningful together with --headless.
    def self.shots_path : String?
      @@shots_path
    end

    # True when --pages was seen by ANY CLI.parse this process — the
    # windowless page-listing mode flag (see egui/driver/headless.cr).
    def self.pages? : Bool
      @@pages
    end

    # True when --style-inspector was seen by ANY CLI.parse this
    # process — the element inspector panel launch flag.
    def self.style_inspector? : Bool
      @@style_inspector
    end

    # True when --page-inspector was seen by ANY CLI.parse this
    # process — the pages inspector panel launch flag.
    def self.page_inspector? : Bool
      @@page_inspector
    end

    # Spec hook: isolate test cases from each other's parses.
    def self.reset : Nil
      @@selftest = false
      @@headless = false
      @@shots_path = nil
      @@pages = false
      @@style_inspector = false
      @@page_inspector = false
    end

    # Extract the framework flags from `argv` (usually ARGV):
    # {route: "--page" value or nil, selftest: the --selftest flag,
    #  headless: the --headless flag, shots: the --shots value or nil,
    #  pages: the --pages flag, lock: the --lock flag,
    #  style_inspector: the --style-inspector flag,
    #  page_inspector: the --page-inspector flag,
    #  argv: the remaining arguments}. Parses
    # in place — ARGV is left holding only the app's own args (notepad's
    # file list still works). The LAST --page/--shots wins; a bare
    # `--page` or `--shots` with no value is dropped (value stays nil).
    # `--selftest=0` / `--headless=0` / `--pages=0` / `--lock=0` /
    # `--style-inspector=0` / `--page-inspector=0`
    # explicitly disable.
    # The selftest/headless/shots/pages/inspector flags are also
    # remembered module-wide (#selftest?, #headless?, #shots_path,
    # #pages?, #style_inspector?, #page_inspector?), so a later
    # framework-side re-parse still sees them.
    def self.parse(argv : Array(String)) : NamedTuple(route: String?,
      selftest: Bool, headless: Bool, shots: String?, pages: Bool,
      lock: Bool, style_inspector: Bool, page_inspector: Bool,
      argv: Array(String))
      route : String? = nil
      selftest = false
      selftest_seen = false
      headless = false
      headless_seen = false
      shots : String? = nil
      shots_seen = false
      pages = false
      pages_seen = false
      lock = false
      style_inspector = false
      style_inspector_seen = false
      page_inspector = false
      page_inspector_seen = false
      rest = [] of String
      only_args = false
      i = 0
      while i < argv.size
        arg = argv[i]
        if only_args
          rest << arg
        elsif arg == "--"
          only_args = true
        elsif arg == "--page" && (value = argv[i + 1]?)
          route = value
          i += 1
        elsif arg.starts_with?("--page=")
          route = arg.split('=', 2)[1]
        elsif arg == "--selftest"
          selftest = true
          selftest_seen = true
        elsif arg.starts_with?("--selftest=")
          selftest = arg.split('=', 2)[1] != "0"
          selftest_seen = true
        elsif arg == "--headless"
          headless = true
          headless_seen = true
        elsif arg.starts_with?("--headless=")
          headless = arg.split('=', 2)[1] != "0"
          headless_seen = true
        elsif arg == "--shots" && (value = argv[i + 1]?)
          shots = value
          shots_seen = true
          i += 1
        elsif arg.starts_with?("--shots=")
          shots = arg.split('=', 2)[1]
          shots_seen = true
        elsif arg == "--pages"
          pages = true
          pages_seen = true
        elsif arg.starts_with?("--pages=")
          pages = arg.split('=', 2)[1] != "0"
          pages_seen = true
        elsif arg == "--lock"
          lock = true
        elsif arg.starts_with?("--lock=")
          lock = arg.split('=', 2)[1] != "0"
        elsif arg == "--style-inspector"
          style_inspector = true
          style_inspector_seen = true
        elsif arg.starts_with?("--style-inspector=")
          style_inspector = arg.split('=', 2)[1] != "0"
          style_inspector_seen = true
        elsif arg == "--page-inspector"
          page_inspector = true
          page_inspector_seen = true
        elsif arg.starts_with?("--page-inspector=")
          page_inspector = arg.split('=', 2)[1] != "0"
          page_inspector_seen = true
        else
          rest << arg
        end
        i += 1
      end
      argv.clear
      rest.each { |a| argv << a }
      # Remember only when the flag was seen: a later framework-side
      # re-parse of the cleaned ARGV must not clear what the app's
      # pre-parse saw.
      @@selftest = selftest if selftest_seen
      @@headless = headless if headless_seen
      @@shots_path = shots if shots_seen
      @@pages = pages if pages_seen
      @@style_inspector = style_inspector if style_inspector_seen
      @@page_inspector = page_inspector if page_inspector_seen
      {route: route, selftest: selftest, headless: headless, shots: shots,
        pages: pages, lock: lock, style_inspector: style_inspector,
        page_inspector: page_inspector, argv: rest}
    end
  end
end
