# Driver entry point for apps: compiles the default (sokol) driver in
# and exposes the driver-agnostic `Egui.run` facade (upstream eframe's
# role). Apps require THIS file instead of a concrete driver, so a
# future second driver (WebView, …) swaps here — once — and no app
# changes.
#
# Vocabulary (plans/frontend-backend-split.md §2): the former
# `backend/` is the DRIVER — window, frame loop, GPU, input. The word
# "backend" now belongs to the application-logic layer (`egui/mvc/`).
#
# The headless core (`require "egui"`) stays driver-free: specs and
# library consumers never pull native code through this file.

require "./driver/scroll_recorder"
require "./driver/loop_guard"
require "./driver/sokol"

# Allocation profiling (the allocations_tracer.cr shard): compiled in
# ONLY under
# `-Dalloc_tracer` (ALLOC_TRACER=1 rake build:dev[<name>]). The shard
# redefines GC.malloc/malloc_atomic/realloc — every allocation, from
# runtime init on, logs kind/size/backtrace to stderr. Flag off — the
# default, including library consumers — the shard isn't even
# resolved, dev-dependency or not.
{% if flag?(:alloc_tracer) %}
  require "allocations_tracer"
{% end %}

module Egui
  # Run an app under the compiled-in driver. All options forward to
  # the driver (`Driver::Sokol.run` stays public for sokol-specific
  # knobs — chrome styles, detached-mode env).
  #
  # Spec binaries: a live spec (file_open_spec, download_folder_open_spec,
  # mobile_gallery_exml_live_spec, …) requires whole single-file examples,
  # whose top-level `Egui.run` then executes at require time — a real
  # window would pop up mid-suite and block it until closed. When the
  # program was compiled with `require "spec"` in it (EGUI_EMBEDDED unset —
  # that env keeps the driver out of the spec binary entirely), Egui.run
  # is a no-op instead: requiring an example from a spec never opens
  # windows.
  def self.run(app : App, **opts) : Nil
    {% if @top_level.has_constant?("Spec") %}
      # spec binary — no-op (see above)
    {% else %}
      Driver::Sokol.run(app, **opts)
    {% end %}
  end

  # Runtime frame pacing (floating_fps.md) — thin delegates to the
  # driver. `energy_mode=` takes :saving / :normal / :game; the divisor
  # form applies raw (2 = half the monitor refresh).
  def self.set_frame_divisor(n : Int32) : Nil
    Driver::Sokol.set_frame_divisor(n)
  end

  # Monitor refresh rate in Hz (60 when the platform can't tell).
  def self.refresh_rate : Int32
    Driver::Sokol.refresh_rate
  end

  def self.energy_mode=(mode : Symbol) : Nil
    Driver::Sokol.energy_mode = mode
  end

  def self.energy_mode : Symbol
    Driver::Sokol.energy_mode
  end
end

# The built-in debug page's bench bridge (egui/debug_page.cr): the
# headless core is driver-free, so the page reads/writes the bench
# flags through the seam — here the sokol side wires them to
# FrameBench. Semantics copied from the apps' settings toggles:
# «Показывать FPS» = full HUD (full= also enables the overlay itself,
# off also clears @@on); the rest are their own flags.
class Egui::DebugPage::SokolBench < Egui::DebugPage::BenchBridge
  def hud? : Bool
    Egui::Driver::Sokol::FrameBench.full?
  end

  def hud=(v : Bool) : Nil
    Egui::Driver::Sokol::FrameBench.full = v
    Egui::Driver::Sokol::FrameBench.on = false unless v
  end

  def realfps? : Bool
    Egui::Driver::Sokol::FrameBench.realfps?
  end

  def realfps=(v : Bool) : Nil
    Egui::Driver::Sokol::FrameBench.realfps = v
  end

  def overlay? : Bool
    Egui::Driver::Sokol::FrameBench.overlay?
  end

  def overlay=(v : Bool) : Nil
    Egui::Driver::Sokol::FrameBench.overlay = v
  end

  def graph? : Bool
    Egui::Driver::Sokol::FrameBench.graph?
  end

  def graph=(v : Bool) : Nil
    Egui::Driver::Sokol::FrameBench.graph = v
  end

  def real_fps : Float64?
    Egui::Driver::Sokol::FrameBench.real_fps?
  end

  def cpu_fps : Int32?
    Egui::Driver::Sokol::FrameBench.cpu_fps
  end

  # Фактический MSAA свопчейна: EGL-конфиг выбирается в sokol_main до
  # Crystal (Android — boot-файл files/egui/msaa, см. DebugPage
  # «MSAA 4×»); фактическое число сэмплов синхронизирует чузер.
  def sample_count : Int32
    Egui::Driver::Sokol.sample_count
  end
end

Egui::DebugPage.bench = Egui::DebugPage::SokolBench.new

# Startup-crash report (egui/crash_report.cr): a raise before the
# frame loop exists — typically the App constructor, e.g. a missing
# asset when launched from a file manager with a foreign cwd —
# escapes Egui.run before any window opens; the runtime prints it to
# STDERR (invisible for GUI launches) and exits. Catch it here and
# show the engine's crash window with the message + backtrace
# instead. EGUI_NO_CRASH_UI=1 opts out (CI, bisects), spec binaries
# and headless sessions (no DISPLAY/WAYLAND_DISPLAY) keep the plain
# exit — the exception is already on STDERR there.
at_exit do |code, ex|
  next if ex.nil? || ENV["EGUI_NO_CRASH_UI"]? == "1"
  # A live Sokol loop owns the window/GL context — a second run here
  # would crash it; in-loop raises are handled per-frame instead.
  next if Egui::Driver::Sokol.loop_started?
  {% if flag?(:spec) %}
    next
  {% end %}
  {% if flag?(:linux) && !flag?(:android) %}
    next unless ENV["DISPLAY"]? || ENV["WAYLAND_DISPLAY"]?
  {% end %}
  begin
    Egui.run(Egui::CrashReportApp.new(ex),
      title: "egui-cr — crash report",
      width: 680, height: 520,
      # The report window is not "a second copy" — never gate it (the
      # crashing app may still own its slot when this at_exit fires).
      single_instance: false)
  rescue
    # The report window itself failed (no GL, torn driver state) —
    # the runtime already printed the exception to STDERR.
  end
end
