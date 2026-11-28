# --headless: the windowless --selftest run — the same page walk, minus
# the window. No sokol_app, no GL, no display: the frame loop is pure
# Crystal (the spec/selftest_spec.cr contract, productionized), and with
# `--shots <dir>` every walked page is rasterized on the CPU
# (Capybara::Raster) as a CI artifact. The Docker leg:
#
#   bin/apps/notepad --selftest --headless
#   bin/apps/notepad --headless --shots tmp/shots
#
# (--headless implies --selftest: headless alone has nothing to render
# — there is no window to keep alive, the walk IS the workload.)
#
# Exit codes match the windowed run: 0 = clean walk, 1 = a crash (the
# backtrace and the failing page are already on STDERR from the capture
# site) or a walk that never finishes (the frame cap below — a stuck
# app must end in a verdict, not a hung CI job). A page-less app
# (no `ctx.routes` ever) is a 0: boot frames without a crash.
#
# Deliberately NOT wired here: the native system ports (clipboard, tray,
# camera, native dialogs) keep the core's defaults — a container has
# none of them anyway — and `--screenshot` stays a windowed flag (GL
# readback); `--shots` is the headless equivalent. `--pages` (see
# #run_pages) is the listing sibling of the walk: boot the app on the
# same windowless loop, print the registered page ids, quit.

require "../capybara/raster"
require "../capybara/fonts"

module Egui
  module Driver
    module Sokol
      # Hard frame cap for the headless walk (see #run_headless).
      HEADLESS_FRAME_CAP = 10_000

      # The windowless selftest loop. Called from #run before any
      # window/GL/port setup; `shots_dir` is the --shots value (nil =
      # walk only). Never returns normally — the verdict is an exit
      # code. Plain `exit` is safe here (the main thread, no AppKit/C
      # loop owns anything), so the at_exit chain runs cleanly.
      def self.run_headless(app : Egui::App, width : Int32, height : Int32,
                            shots_dir : String?) : Nil
        st = @@selftest.not_nil!
        ctx = app.ctx
        install_headless_fonts(ctx)
        screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
          Egui::Vec2.new(width.to_f64, height.to_f64))
        shots = shots_dir ? HeadlessShots.new(shots_dir.not_nil!) : nil
        time = 0.016
        frames = 0
        until st.finished?
          st.step
          break if st.finished?
          # on_frame_inner's between-frames contract: async completions
          # (dialogs, HTTP, MVC transport, PTY readers) land in a stable
          # frame state, never mid-frame.
          Egui::SystemPorts::AsyncDialogs.pump_pass
          Egui::Http.pump_pass
          Egui::Mvc.pump_pass
          Egui::Driver::Base.frame_scheduler_pass.try &.call
          crashed = false
          ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, time))
          ctx.inspector.before_update if ctx.inspector_enabled?
          Egui::WindowFrame.show(ctx, @@title, @@chrome_style) if @@chrome_active
          begin
            app.update(ctx)
          rescue ex : Exception
            # run_update's capture contract, minus the crash window:
            # nothing needs drawing after it — the next #step turns the
            # capture into the verdict.
            ex.inspect_with_backtrace(STDERR)
            Egui::CrashReport.capture(ex)
            crashed = true
          end
          commands = ctx.end_frame
          # Shots rasterize NOW — the Painter reuses its command list,
          # a reference held past the next begin_frame is empty.
          shots.try &.frame(st.current_page, commands, crashed, ctx,
            width, height)
          time += 1.0 / 60.0
          frames += 1
          if frames >= HEADLESS_FRAME_CAP
            STDERR.puts "selftest: FAILED — the walk did not finish " \
                        "within #{HEADLESS_FRAME_CAP} frames"
            STDERR.flush
            exit 1
          end
        end
        if st.failed?
          STDERR.puts "selftest: FAILED"
          STDERR.flush
          exit 1
        end
        exit 0
      end

      # Fonts — on_init's contract, minus the GPU atlas:
      # EGUI_NOFONTS=1 keeps the NOOP stub, an app's select_fonts
      # stack wins, else the repo-bundled faces through the
      # pure-Crystal FreeType port (deterministic in a container —
      # no system font scan). The install also hooks Raster's text
      # renderer, so shots carry real glyphs instead of extent boxes.
      private def self.install_headless_fonts(ctx : Egui::Context) : Nil
        if Egui::NoopFonts.selected?
          ctx.fonts = Egui::NoopFonts.instance
        elsif (pre = @@fonts)
          # A pre-run select_fonts stack: the primary plus its
          # variant/mono slots — select_fonts itself could not reach
          # the ctx (no @@app existed yet), so they propagate here.
          # The renderer hook rides along: without it shots draw text
          # as extent boxes.
          ctx.fonts = pre
          ctx.mono_fonts = @@mono_fonts
          ctx.bold_fonts = @@bold_fonts
          ctx.italic_fonts = @@italic_fonts
          ctx.bold_italic_fonts = @@bold_italic_fonts
          Egui::Capybara::Fonts.install_renderer!(ctx)
        else
          Egui::Capybara::Fonts.install!(ctx)
        end
      end

      # --pages: print the app's registered page ids and quit — the
      # listing sibling of the selftest walk, on the same windowless
      # frame loop (no walk, no shots). The registry is immediate
      # mode (rebuilt by every `ctx.routes` call), so the only honest
      # enumeration is to boot the app headless and read what the
      # routed frames declare — the same boot-state snapshot the
      # selftest collect takes (conditionally-registered pages stay
      # invisible, see egui/selftest.cr). One id per line on STDOUT,
      # for scripting and shell completion:
      #
      #   bin/apps/notepad --pages
      #   bin/apps/notepad --page $(bin/apps/notepad --pages | fzf)
      #
      # A page-less app (no `ctx.routes` ever) prints nothing and
      # exits 0 — a note on stderr says why. A crash before any pages
      # appear exits 1 with the backtrace already on STDERR. Bounded
      # by Selftest::BOOT_WAIT_FRAMES, so it cannot hang.
      def self.run_pages(app : Egui::App, width : Int32, height : Int32) : Nil
        ctx = app.ctx
        install_headless_fonts(ctx)
        screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
          Egui::Vec2.new(width.to_f64, height.to_f64))
        time = 0.016
        waited = 0
        loop do
          # on_frame_inner's between-frames contract: async completions
          # (dialogs, HTTP, MVC transport, PTY readers) land in a stable
          # frame state, never mid-frame.
          Egui::SystemPorts::AsyncDialogs.pump_pass
          Egui::Http.pump_pass
          Egui::Mvc.pump_pass
          Egui::Driver::Base.frame_scheduler_pass.try &.call
          ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, time))
          ctx.inspector.before_update if ctx.inspector_enabled?
          Egui::WindowFrame.show(ctx, @@title, @@chrome_style) if @@chrome_active
          begin
            app.update(ctx)
          rescue ex : Exception
            ex.inspect_with_backtrace(STDERR)
            STDERR.puts "pages: FAILED — the app crashed before declaring pages"
            STDERR.flush
            exit 1
          end
          ctx.end_frame
          if (router = ctx.router?) && !(ids = router.page_ids).empty?
            ids.each { |id| STDOUT.puts id }
            STDOUT.flush
            exit 0
          end
          waited += 1
          if waited > Egui::Selftest::BOOT_WAIT_FRAMES
            STDERR.puts "pages: no routed pages (single-screen app)"
            STDERR.flush
            exit 0
          end
          time += 1.0 / 60.0
        end
      end

      # One PNG per walked page — its LAST settle frame (the settled
      # state, not a mid-animation one; see Selftest::FRAMES_PER_PAGE).
      # A page that crashed mid-walk gets a fail_<page>.png of its last
      # frame instead. CPU raster is not free in a debug build, so the
      # per-page shot, not the per-frame one.
      private class HeadlessShots
        @page : String? = nil
        @n = 0

        def initialize(@dir : String)
        end

        # Called right after end_frame, while the command list is still
        # the painter's live one. `crashed` marks the frame that raised
        # (its partial output is the failure artifact).
        def frame(page : String?, commands : Array(Egui::PaintCmd),
                  crashed : Bool, ctx : Egui::Context, width : Int32,
                  height : Int32) : Nil
          @n = page == @page ? @n + 1 : 1
          @page = page
          return unless page
          if @n >= Egui::Selftest::FRAMES_PER_PAGE || crashed
            prefix = crashed ? "fail_" : ""
            write("#{prefix}#{page}", commands, ctx, width, height)
          end
        end

        private def write(name : String, commands : Array(Egui::PaintCmd),
                          ctx : Egui::Context, width : Int32,
                          height : Int32) : Nil
          slug = name.downcase.gsub(/[^a-z0-9]+/, "_").strip('_')
          raster = Egui::Capybara::Raster.new(width, height,
            ctx.style.visuals.panel_fill)
          raster.render(commands)
          Dir.mkdir_p(@dir)
          File.write(File.join(@dir, "#{slug}.png"), raster.to_png)
        end
      end
    end
  end
end
