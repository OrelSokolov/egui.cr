# --selftest: the framework's built-in integration smoke test — the
# app walks its own registered UI and must not die anywhere on the
# walk. Launched through the backend:
#
#   bin/apps/notepad --selftest
#
# (or, CI/Docker, windowless — no GL, no display:
#
#   bin/apps/notepad --headless [--shots dir]
#
# — see egui/driver/headless.cr; --headless implies --selftest.)
# Today one stage runs:
#
# * *pages* — every page the app declares in `ctx.routes` (including
#   `r.modal` overlays — "a modal is just a page") is navigated to in
#   turn and rendered for a few frames. A raise anywhere on the walk
#   fails the run: the driver exits 1 instead of falling into the
#   crash window's keep-running loop. An app that declares no pages
#   at all still passes: many apps are single-screen with no router
#   use, and "booted and rendered without a crash" is all the walk
#   can honestly prove for them (see BOOT_WAIT_FRAMES).
#
# Later stages (menu walk, button clicks) slot in as siblings of the
# page walk in #step — the runner sequences stages, each stage owns
# its own walk. It is deliberately NOT a random/monkey test: no
# synthetic input, no pixel assertions — only "the app did not crash
# doing what it declares".
#
# Caveat by design: pages registered conditionally (only with a
# document open, after an async load) are invisible to the snapshot
# the runner takes right after the first routed frame — the walk
# covers the app's boot-state registry. That is exactly the "the app
# boots and every page it declares renders" contract.
#
# The runner is pure frame-stepped logic (#step), polled by the
# sokol driver at the top of each frame entry; the specs drive it
# without a window (spec/selftest_spec.cr).

module Egui
  class Selftest
    # Frames rendered per page: one to render, two to settle (fragment
    # focus, appear animations, lazy texture loads).
    FRAMES_PER_PAGE = 3

    # Frames to wait for the app's first `ctx.routes` declaration
    # before concluding there are no pages — which PASSES the run:
    # the boot frames rendered without a crash are the whole contract
    # for a page-less app (the long-term answer is an architecture
    # where every app has at least an implicit main page; until then
    # "it runs" is an honest pass, not a vacuous one).
    BOOT_WAIT_FRAMES = 10

    getter? finished : Bool = false
    getter? failed : Bool = false

    @pages : Array(String)? = nil
    @page_idx = 0
    @settle = 0
    @waited = 0

    def initialize(@ctx : Context)
    end

    # One frame's worth of the run. Called BEFORE the frame it counts
    # (the driver polls at the frame entry), so the page registry read
    # here is the one the PREVIOUS frame declared — immediate mode
    # rebuilds it on every `ctx.routes` call.
    def step : Nil
      return if finished?
      # A mid-frame raise was captured by run_update: the page the
      # walk is on is the culprit. The backtrace is already on STDERR
      # from the capture site; only the verdict line is printed here.
      if CrashReport.captured
        page = current_page
        Log.red "selftest: ❌ #{page || "startup frames"} — crash (backtrace above)"
        @failed = true
        @finished = true
        return
      end
      collect_pages
      return if @pages.nil?
      walk
    end

    # The page the walk is on — `pages[idx - 1]` because #walk
    # advances the index when it navigates; nil before the walk
    # starts (a crash in the boot frames).
    def current_page : String?
      if (pages = @pages) && @page_idx > 0 && @page_idx <= pages.size
        pages[@page_idx - 1]
      end
    end

    private def collect_pages : Nil
      return unless @pages.nil?
      if (router = @ctx.router?) && !(ids = router.page_ids).empty?
        @pages = ids
        STDERR.puts "selftest: pages: #{ids.size} registered"
        return
      end
      @waited += 1
      if @waited > BOOT_WAIT_FRAMES
        # No routes ever declared: the app is page-less (single-screen,
        # no router use). The boot frames rendered without a crash —
        # pass; a crash in them was already caught by #step's
        # CrashReport check before this line.
        Log.green "selftest: ✅ no routed pages — booted, no crash (nothing to walk)"
        @finished = true
      end
    end

    private def walk : Nil
      pages = @pages.not_nil!
      if @settle.zero?
        # The previous page's frames are complete and it did not
        # crash — the checkmark is earned here, not on navigation.
        if @page_idx > 0
          Log.green "selftest: ✅ #{pages[@page_idx - 1]}"
        end
        if @page_idx >= pages.size
          # Stage "pages" complete — later stages (menus, buttons)
          # sequence here as siblings.
          Log.green "selftest: pages: all #{pages.size} rendered, no failures"
          @finished = true
          return
        end
        @ctx.router.replace(pages[@page_idx])
        @page_idx += 1
      end
      @settle += 1
      @settle = 0 if @settle >= FRAMES_PER_PAGE
    end
  end
end
