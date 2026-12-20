# CrashReport — the engine's built-in crash window. Apps die in two
# places, both covered here:
#
# * *Startup* — a raise before/inside the first frames (typically the
#   App constructor: a missing asset, a bad path, a rejected file)
#   escapes `Egui.run` before any window exists. The runtime prints it
#   to STDERR and exits — invisible when launched from a file manager
#   or desktop entry, so the binary just "doesn't open". The at_exit
#   hook in driver_selector.cr catches it and boots a standalone
#   report window (CrashReportApp) instead.
# * *Mid-frame* — a raise inside `App#update` is rescued by the
#   driver's frame loop (both loop flavors, see Sokol.run_update):
#   every following frame draws the report instead of the crashed
#   update, and the loop keeps running so the report can be scrolled
#   and copied.
#
# EGUI_NO_CRASH_UI=1 opts out (CI runs, bisects): the process then
# dies with the plain unhandled-exception exit, as before.

module Egui
  # Raised-ish by the driver's freeze watchdog (tier 1, Crystal fiber):
  # a frame bracket never closed — app logic stuck inside
  # update/layout/rasterize for longer than the threshold (5 s default,
  # EGUI_WATCHDOG_ABORT). "Raised-ish" because the stuck thread cannot
  # be interrupted (no thread interruption in Crystal, no unwinding
  # across C frames): the watchdog CAPTURES the exception into
  # CrashReport from its own thread, so the next frame that runs draws
  # the standard crash window. If no frame ever runs again, the C-side
  # watchdog (10 s) aborts the process — the OS crash dump then carries
  # the stuck thread's stack. No backtrace on purpose: this stack is
  # the watchdog's poll loop; the stuck stack lives in the crash dump.
  # When the app is routed, `page` names the route the last frame was
  # on (Router.last_page); `input` is the last click from the global
  # input history (InputLog) — the "what did the user press" trail
  # every crash report carries.
  class FrameStuckError < Exception
    def initialize(ms : Int32, page : String? = nil, input : String? = nil)
      super("frame stuck for #{ms} ms — the frame thread never " \
            "finished (an update/layout/rasterize hang)." \
            "#{page ? " Last page: #{page}." : ""}" \
            "#{input ? " Last input: #{input}." : ""} " \
            "If the app died with SIGABRT, the stuck thread's stack " \
            "is in the OS crash dump (C watchdog, 10 s).")
    end
  end

  # The freeze-watchdog twin of FrameStuckError for the case the hang
  # isn't a hang at all: the PROCESS was frozen by the OS — the
  # Android cached-app freezer (and the vendor freezers layered on it:
  # vivo's FreezeResourceManager, "setFrozenStatus <pkg> to true")
  # parks every thread of a backgrounded app for minutes at a time
  # while the system stays awake. CLOCK_MONOTONIC keeps ticking
  # through a process freeze and the suspend clock
  # (watchdog_sleep_ns) shows no nap, so an in-flight frame bracket
  # would age by the whole frozen stretch and be misreported as
  # FrameStuckError — a false positive the moment the app thaws (it
  # just finishes the interrupted frame; nothing is stuck). The
  # watchdog detects the freeze via its own overslept 1 s poll,
  # raises THIS class — and immediately swallows it with an empty
  # handler: the exception happens, but it's OK, and the bracket is
  # shifted past the frozen gap exactly like a system-sleep nap. A
  # class of its own (never captured into CrashReport) so a freeze
  # stays distinguishable from a hang in logs and monitoring.
  class AppFrozenError < Exception
    def initialize(ms : Int32)
      super("** APP: #{PROGRAM_NAME} is frozen! ** (frozen for #{ms} ms " \
            "— the process was frozen by the OS, not a hang; distinct " \
            "from FrameStuckError, which never fires for a freeze)")
    end
  end

  module CrashReport
    # The mid-frame capture; nil until an update raised.
    @@captured : Exception? = nil

    def self.captured? : Bool
      !@@captured.nil?
    end

    def self.captured : Exception?
      @@captured
    end

    def self.capture(ex : Exception) : Nil
      @@captured = ex
    end

    # Clear the mid-frame capture — the spec hook that lets each test
    # case start from a clean slate. Clears the InputLog trail too:
    # one call, one clean slate.
    def self.reset : Nil
      @@captured = nil
      InputLog.reset
    end

    # A raise inside a spawned fiber (egui/fiber_crash.cr wraps every
    # spawned block to land here, before stdlib's Fiber#run rescue
    # prints and swallows it). The classic STDERR report stays
    # (logcat greppability), and the exception enters the standard
    # crash flow: captured here, drawn by the next frame — the green
    # bug + full backtrace, exactly like a mid-update raise.
    # The first crash wins: a later fiber crash (often fallout of the
    # first) still prints to STDERR but must not clobber the report
    # the window is already showing.
    def self.on_fiber_exception(ex : Exception, name : String?) : Nil
      STDERR.puts(name ?
        "Unhandled exception in spawn(name: #{name}) — showing the crash window:" :
        "Unhandled exception in spawn — showing the crash window:")
      ex.inspect_with_backtrace(STDERR)
      capture(ex) unless captured?
      # Ring the driver doorbell (the same one async completions use):
      # a background fiber crashing between frames must force a frame,
      # or the report waits for the next user input. Without a driver
      # (headless, pre-boot) the capture stays pending — the first
      # frame of a later Egui.run picks it up.
      Egui::Driver::Base.current.try &.run_on_main { }
    end

    # The full text report (class, message, backtrace, cause chain)
    # plus the input context (last page, last input, the recent-click
    # trail — see egui/input_log.cr) — one string for the clipboard
    # button.
    def self.report_text(ex : Exception) : String
      String.build do |io|
        format_exception(io, ex)
        InputLog.format(io)
      end
    end

    def self.format_exception(io : IO, ex : Exception) : Nil
      io << ex.class.name << ": " << ex.message.to_s << '\n'
      if (bt = ex.backtrace?) && !bt.empty?
        io << "  from " << bt.join("\n  from ") << '\n'
      end
      if (cause = ex.cause)
        io << "Caused by:\n"
        format_exception(io, cause)
      end
    end

    # The report UI — a full-window central panel. Up top a flex row:
    # the crash bug icon large in the first (content-sized) cell, the
    # heading, the exception class and the action buttons stacked in
    # the second cell RIGHT AFTER it (icons/crash/crash-bug.svg,
    # compile-time embedded — every app ships it, ~1.3 KiB). Below,
    # the whole report (message, backtrace, cause chain) in ONE
    # readonly textarea filling the remainder — a real text view you
    # can scroll, select and copy from, not a wall of labels. Drawn in
    # place of the crashed `App#update` (mid-frame) or as the whole
    # app of the standalone report window (startup path).
    ICON_SIZE = 96.0

    def self.draw(ctx : Context, ex : Exception) : Nil
      ctx.central_panel do |ui|
        ui.flex(direction: :row, align: :start, gap: 16.0) do |f|
          f.child do |cell|
            icon_rect = cell.allocate_at_least(Vec2.new(ICON_SIZE, ICON_SIZE))
            Icon.from_file(:crash, :crash_bug).paint(cell, icon_rect)
          end
          f.child do |col|
            col.heading("Application crashed")
            col.rich(RichText.new(ex.class.name)
              .code
              .color(Color32.rgba(220, 60, 60)))
            col.horizontal do |h|
              if h.button("Copy report").clicked?
                SystemPorts::Clipboard.text = report_text(ex)
              end
              if h.button("Quit").clicked?
                Process.exit(1)
              end
            end
          end
        end
        ui.separator
        # The textarea fills the panel remainder (Ui#fill_child — the
        # fill-editor pattern; the manual allocate+child_ui idiom sized
        # rows:100 past the fold and never scrolled, see fill_child).
        editor = ui.fill_child(Id.from("crash_report/text"))
        editor.add(TextArea.new(report_text(ex), rows: 100,
          readonly: true))
      end
    end
  end

  # The standalone report window for the startup-crash path: a
  # minimal App whose whole UI is CrashReport.draw — run by the
  # at_exit hook in driver_selector.cr.
  class CrashReportApp < App
    def initialize(@exception : Exception)
      super()
    end

    def update(ctx : Context) : Nil
      CrashReport.draw(ctx, @exception)
    end
  end
end
