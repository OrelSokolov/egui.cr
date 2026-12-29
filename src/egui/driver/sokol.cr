# Sokol backend: sokol_app window + sokol_gfx (via sokol_gl) rendering + a
# Crystal text stack (src/egui/driver/crystalfonts.cr primary — the freetype-cr
# pure-Crystal port; src/egui/driver/freetype.cr C-FFI dev accelerator behind
# C_EXTENSIONS; shared glyph atlas). The
# eframe-equivalent run loop:
#
#   sapp events → RawInput → begin_frame → app.update → end_frame →
#   rasterize glyphs + upload atlas → paint list → sgl quads + text quads
#   → sgl_draw → sg_commit
#
# On Linux and Win32 the loop is detached (loop_redesign.md): the sokol
# window/GL/swap runs on a C render thread while this side keeps the
# Crystal scheduler and produces FramePackets (see #run_detached); macOS
# stays on the single-threaded legacy loop.

require "../../egui"
require "./text"
require "./crystalfonts"
require "./camera"
require "./headless"      # --headless windowless selftest loop (no GL)
require "../capybara/png" # --screenshot PNG encode
# Win32 detached loop: the doorbell's A-side end is an overlapped socket
# (see run_detached) — Socket comes from the stdlib, egui itself never
# needs it elsewhere.
{% if flag?(:win32) %}
  require "socket"
{% end %}
{% if flag?(:android) %}
  # TEMP DIAGNOSTIC (phase 3): logcat breadcrumbs through the boot path.
  @[Link("log")]
  lib LibEguiCrDbg
    # varargs C function: fmt must be a literal — a dynamic message goes
    # through "%s" (a raw pass would printf-interpret any %XX inside,
    # e.g. the %3A/%2F of a SAF document id turn into float garbage).
    fun __android_log_print(prio : Int32, tag : UInt8*, fmt : UInt8*, ...) : Int32
  end

  def egui_android_log(msg)
    LibEguiCrDbg.__android_log_print(4, "egui_cr", "%s", msg)
  end
{% end %}

# Android: exported bootstrap the C shim's sokol_main calls (see
# src/c_extensions/sokol_shim.c and ANDROID_SUPPORT_PLAN.md).
{% if flag?(:android) %}
  require "./android_boot"
  # MobileTray surface: the ongoing-notification-over-FGS bridge (the
  # tray's mobile twin, driver/mobile_tray_android.cr).
  require "./mobile_tray_android"
  require "./background_tasks_android"
  # Alarm ring runner: AlarmManager arming + the EguiCrAlarmService FGS
  # (driver/alarm_android.cr, system_ports/alarm.cr is the port).
  require "./alarm_android"
{% end %}
# macOS: the system-tray adapter (NSStatusBar/NSStatusItem through
# the minimal ObjC runtime layer). iOS has no status bar concept —
# the port keeps its headless no-op default there and elsewhere.
{% if flag?(:darwin) && !flag?(:ios) %}
  require "./objc"
  require "./tray_darwin"
  require "./motion_darwin"
{% end %}
# Windows: the system-tray adapter (Shell_NotifyIconW + TrackPopupMenu
# on a dedicated message-loop thread).
{% if flag?(:win32) %}
  require "./tray_windows"
{% end %}
# DEV-build bake accelerators (fonts + SVG): without --release the
# Crystal port's hot loops run 10-100x slower (no regalloc/inlining,
# bounds checks on every array access), while the C code is cc -O2
# regardless of Crystal's flags. Enabled per-backend by C_EXTENSIONS
# (USE_C_EXTENSIONS=1 in .env); release builds stay pure Crystal
# (byte-identical output, so dev and release render the same).
{% if Egui::Driver::C_EXTENSIONS %}
  # Fonts: system libfreetype through the C FFI (src/egui/driver/freetype.cr).
  require "./freetype"
  # SVG: the C NanoSVG shim (src/egui/driver/nanosvg.cr).
  require "./nanosvg"
  rasterizer = ->Egui::Driver::NanoSvg.rasterize(String, Egui::Color32, Int32, Int32)
  Egui::Svg.external_rasterizer = rasterizer
{% end %}
# OS video thumbnails on the desktop (macOS QuickLook / Windows
# thumbcache): the shim's egui_cr_desktop_media_thumbnail behind the
# Storage port — wired here, not in storage.cr, so the headless core
# (specs) links without native code. JPEG bytes are copied out of the
# shim's malloc before the free (the android.cr media_thumbnail pattern).
{% unless flag?(:android) %}
  Egui::SystemPorts::Storage.desktop_thumbnail = ->(path : String, w : Int32, h : Int32) : Bytes? do
    out_len = 0_i64
    ptr = LibEguiCr.desktop_media_thumbnail(path.to_unsafe, w, h, pointerof(out_len))
    if ptr.null?
      nil
    else
      begin
        buf = Bytes.new(out_len.to_i32)
        buf.copy_from(ptr.as(Pointer(UInt8)), buf.size) if buf.size > 0
        buf
      ensure
        LibEguiCr.mem_free(ptr.as(Void*))
      end
    end
  end
{% end %}

@[Link("egui_cr_sokol")]
{% if flag?(:win32) %}
  # sokol_app/Win32 + WGL: windowing/GDI and the GL context live in the
  # system DLLs — no X11 stack, no dl/pthread/m (MSVC CRT is implicit).
  @[Link("opengl32")]
  @[Link("gdi32")]
  @[Link("user32")]
  @[Link("shell32")]
{% elsif flag?(:darwin) %}
  # sokol_app/macOS = Cocoa + NSOpenGL (default) or CAMetalLayer
  # (BACKEND=metal, see METAL.md). Frameworks are passed by the
  # Rakefile's --link-flags (-framework Cocoa/OpenGL-or-Metal/
  # QuartzCore), and brew's libfreetype resolves through
  # -L/opt/homebrew/lib — no -l links are needed here.
{% else %}
  @[Link("GL")]
  @[Link("X11")]
  @[Link("Xi")]
  @[Link("Xcursor")]
  @[Link("Xext")]
  @[Link("dl")]
  @[Link("pthread")]
  @[Link("m")]
{% end %}
# Immediate process termination for the --selftest failure verdict
# (see Sokol.selftest_poll): stdlib's LibC is reopened because exit()
# from the produce thread deadlocks the C atexit chain on the AppKit
# main thread.
lib LibC
  fun _exit(status : Int32) : NoReturn
end

lib LibEguiCr
  alias InitCb = ->
  alias FrameCb = ->
  alias CleanupCb = ->
  alias EventCb = Int32, Float32, Float32, Float32, Float32, UInt32, UInt32, UInt32, UInt32 ->

  # shim
  fun sapp_run = egui_cr_sapp_run(init : InitCb, frame : FrameCb, event : EventCb,
                                  cleanup : CleanupCb, title : UInt8*,
                                  width : Int32, height : Int32,
                                  borderless : Int32, transparent : Int32,
                                  msaa : Int32, swap_interval : Int32)
  # фактическое MSAA свопчейна (Android: решается boot-файлом до Crystal,
  # см. DebugPage «MSAA 4×» и sh_android_msaa_pref в шиме)
  fun sapp_sample_count = sapp_sample_count : Int32
  # A-тред внутри produce_frame прямо сейчас (PERFECT_SCROLL:
  # R ждёт пакет на cv ≤2мс, чтобы опоздавший на волос produce не
  # пропускал тик — см. g_a_producing в шиме)
  fun a_producing = egui_cr_a_producing(on : Int32)
  fun gfx_init = egui_cr_gfx_init
  fun begin_pass = egui_cr_begin_pass(w : Int32, h : Int32)
  fun end_pass = egui_cr_end_pass
  fun set_clear_color = egui_cr_set_clear_color(r : Float32, g : Float32,
                                                b : Float32, a : Float32)
  fun present_clear = egui_cr_present_clear

  # freeze watchdog, two tiers (src/c_extensions/sokol_shim.c, EGUI_WATCHDOG /
  # EGUI_WATCHDOG_ABORT): tier 1 is the Crystal fiber on its own thread
  # (default 5 s, see #spawn_frame_watchdog in the driver) — it captures
  # an Egui::FrameStuckError into the standard crash report, no kill.
  # Tier 2 is the C pthread in the shim (default 10 s — the last resort
  # for when tier 1 is dead too: fiber starvation, a wedged scheduler,
  # a stuck GC): SIGABRT, so the OS crash dump carries the stuck
  # thread's stack. These brackets mark the A-side produce_frame;
  # no-ops where the C watchdog doesn't build.
  fun watchdog_produce_begin = egui_cr_wd_produce_begin
  fun watchdog_produce_end = egui_cr_wd_produce_end
  # Accumulated system suspend time in ns (Linux: CLOCK_BOOTTIME −
  # CLOCK_MONOTONIC; macOS: mach_continuous − mach_absolute; 0 where
  # the C watchdog doesn't build). The tier-1 fiber polls it to tell a
  # system nap from a real hang — see #spawn_frame_watchdog.
  fun watchdog_sleep_ns = egui_cr_wd_sleep_ns : Int64

  # Runtime frame pacing (floating_fps.md): the divisor divides the
  # monitor refresh (2 = half rate), applied live where the platform
  # allows; refresh_rate queries the monitor in Hz (60 fallback).
  fun set_frame_divisor = egui_cr_set_frame_divisor(n : Int32)
  fun refresh_rate = egui_cr_refresh_rate : Int32

  # EGUI_PRESENT_LOG instrumentation (src/c_extensions/sokol_shim.c): stamp the
  # packet being produced with an app-chosen marker (the scroll offset
  # under measurement); the render thread logs (tick, stamp) per
  # present — the visible staircase from the screen side.
  fun pkt_stamp_set = egui_cr_pkt_stamp_set(v : Float64)

  # The sokol-side bar graph's runtime toggle (EGUI_BENCH_GRAPH's
  # runtime half, see sh_bench_on / sh_rt_frame_cb in
  # src/c_extensions/sokol_shim.c): records the request; the render thread
  # applies it at its next tick boundary. FrameBench.graph= wraps it —
  # the graph is its own flag, EGUI_BENCH/the Crystal HUD don't touch
  # it.
  fun bench_set = egui_cr_bench_set(on : Int32)

  # FRAME_OVERLAY's data source (shim): the REAL screen frame counter —
  # frames the compositor actually took, not loop ticks. On Android one
  # increment per accepted eglSwapBuffers (vsync-paced at swap-interval
  # 1; the idle path's skipped swaps don't advance it), elsewhere one
  # per loop tick = one per present (uint64 → Int64). Read by
  # FrameBench's frame-count overlay every shown frame.
  fun frame_count = egui_cr_frame_count : Int64
  fun poll_fd = egui_cr_poll_fd(fd : Int64, timeout_ms : Int32) : Int32

  # FRAME_OVERLAY's big number (shim): frames sokol drew with NEW data —
  # a fresh packet on the detached path, a live app paint on the direct
  # path. The second buffer-refresh replay, the 1 s unfocused-cadence
  # replay and the boot clear passes redraw the same content and don't
  # count: the number is the content frame rate, not the sg-commit rate.
  fun new_frame_count = egui_cr_new_frame_count : Int64

  # --logfps silent sampling (shim): turn the GPU timer query on for
  # the app's own pass (the DIRECT path — macOS legacy loop; on the
  # detached path the tick sampler already covers it), and fetch the
  # per-frame GPU times (seconds, oldest→newest) for the report file
  # (see sh_b_sample / egui_cr_bench_gpu in src/c_extensions/sokol_shim.c).
  fun bench_sample = egui_cr_bench_sample(on : Int32)
  fun bench_gpu = egui_cr_bench_gpu(out : Float64*, max : Int32) : Int32

  # Boost the CALLING thread to USER_INTERACTIVE QoS (Apple only,
  # -1 elsewhere). The detached A worker inherits its creator's QoS —
  # under the Metal loop that parks it on efficiency cores and the
  # whole Crystal frame cost triples; a_loop calls this at startup.
  fun thread_qos_boost = egui_cr_thread_qos_boost : Int32

  # detached render loop (shim, Linux + Win32 + macOS): the render
  # thread (on Linux/Win32 a C pthread; on macOS the AppKit main thread
  # in the inverted loop) presents FramePackets; the Crystal loop gets a
  # doorbell handle (a pipe fd on Linux/macOS, an overlapped socket on
  # Win32); events arrive through a ring (#events_pop), frames leave
  # through the packet builder (#begin_pass/#end_pass route there
  # automatically).
  {% if flag?(:linux) || flag?(:win32) || flag?(:darwin) %}
    fun start = egui_cr_start(title : UInt8*, width : Int32, height : Int32,
                              borderless : Int32, transparent : Int32,
                              msaa : Int32, swap_interval : Int32) : Int64
    fun join = egui_cr_join
    fun wake_main = egui_cr_wake_main
    fun set_ppp = egui_cr_set_ppp(ppp : Float32)
    # Non-blocking drain of the doorbell into buf (up to cap bytes);
    # returns the byte count — same contract for the pipe and the socket.
    fun doorbell_drain = egui_cr_doorbell_drain(handle : Int64, buf : UInt8*,
                                                cap : Int32) : Int32
    {% if flag?(:win32) %}
      # Hand R's doorbell write end (a Crystal-created TCPSocket's fd) to
      # the shim before #start — see run_detached for why the pair must be
      # Crystal-made on Win32.
      fun doorbell_set_peer = egui_cr_doorbell_set_peer(fd : Int64)
    {% end %}

    # One input event as the render thread flattened it (src/c_extensions/
    # sokol_shim.c sh_event_rec_t). `payload` carries the dropped-files
    # path list for FILES_DROPPED (free with #drop_payload_free).
    struct EventRecord
      type : Int32
      mx, my, sx, sy : Float32
      mods, mouse_button, key_code, char_code : UInt32
      payload : Void*
    end

    fun events_pop = egui_cr_events_pop(out : EventRecord*, cap : Int32) : Int32
    fun drop_payload_free = egui_cr_drop_payload_free(payload : Void*)
  {% end %}

  # sokol_app (window title/clipboard/fullscreen/quit go through shim
  # wrappers: on the detached path they must be marshalled to the
  # render thread's X connection)
  fun sapp_width : Int32
  fun sapp_height : Int32
  fun sapp_dpi_scale : Float32
  # Android-only: sapp_dpi_scale() is hardcoded to 1.0 on Android, so
  # the shim's egui_cr_dpi_scale exposes the AConfiguration density
  # probe instead. Only referenced under flag?(:android) — desktop
  # binaries link the prebuilt libegui_cr_sokol.a, which may predate
  # the symbol (see #dpi_scale below).
  fun android_dpi_scale = egui_cr_dpi_scale : Float32
  {% if flag?(:android) %}
    # IME bridge (src/c_extensions/sokol_shim.c): records queued by the Java
    # InputConnection on the UI thread, drained here on sokol's loop
    # thread; focus → show/hide goes back through set_state.
    struct ImeRec
      type : Int32
      count : Int32
      action : Int32
      text : UInt8[96]
    end

    fun android_ime_pop = egui_cr_android_ime_pop(out : ImeRec*, cap : Int32) : Int32
    fun android_ime_set_state = egui_cr_android_ime_set_state(show : Int32, kind : Int32, action : Int32) : Void
    # Editor-state mirror: focused field's utf8 text + cursor/anchor
    # (codepoint indexes) → Java cache + imm.updateSelection.
    fun android_ime_set_editor = egui_cr_android_ime_set_editor(text : UInt8*, cursor : Int32, anchor : Int32) : Void
    # BACK-key arbitration counter (sokol_app.h): BACK arrives as an
    # Escape KEY event and bumps this — once per press (the header
    # counts only the initial non-repeat ACTION_DOWN; UP and repeats
    # flow on as Escape events); the frame loop below decides
    # handled-vs-quit after the frame.
    fun android_back_count = egui_cr_android_back_count : Int32
    # System gesture navigation flag (EguiCrActivity.probeRefresh →
    # shPushProbes → sh_pv_gesture): 1 while Android's gesture
    # navigation owns the side edges — the Router's touch edge-pan
    # stays off (the OS back/forward gesture intercepts them; BACK
    # flows through the Escape arbitration above).
    fun android_system_gesture_nav = egui_cr_android_system_gesture_nav : Int32
    # The BACK-exit hint toast (the driver's double-press-to-exit
    # arbitration): 0 short / 1 long duration.
    fun android_toast = egui_cr_android_toast(text : UInt8*, duration : Int32) : Void
    # Idle-swap skip (sokol_app.h patch): set on the idle path so the
    # vsync tick skips eglSwapBuffers instead of presenting the stale
    # back buffer (the MiTV full-rate flicker).
    fun android_skip_swap_set = egui_cr_android_skip_swap_set(v : Int32) : Void
    # FULL_DETACHED phase 2 — the detached Android boot (src/c_extensions/
    # sokol_shim.c sh_android_detached_boot): the mode flag the C side
    # decided BEFORE the boot pthread started (EGUI_RENDER_THREAD=0 keeps
    # the legacy single-thread loop), and A's doorbell end (the pair was
    # opened C-side — the mode cannot fail after the boot began).
    fun android_detached = egui_cr_android_detached : Int32
    fun android_doorbell = egui_cr_android_doorbell : Int64
  {% end %}
  # Idle display-link pause (GLKViewController.paused, GL backend):
  # stops the 60 Hz drawRect train while idle; ios_wake unpauses from
  # any thread (main-queue dispatch inside the shim).
  {% if flag?(:ios) %}
    fun ios_pause = egui_cr_ios_pause(v : Int32) : Void
    fun ios_wake = egui_cr_ios_wake : Void
  {% end %}
  fun request_quit = egui_cr_request_quit
  fun show_keyboard = egui_cr_show_keyboard(shown : Int32)
  # Safe-area insets in points (src/c_extensions/sokol_shim.c detector: UIKit
  # on iOS, WindowInsets via JNI on Android). Only referenced under
  # the mobile flags — desktop binaries link the prebuilt
  # libegui_cr_sokol.a, which may predate the symbol.
  {% if flag?(:ios) || flag?(:android) %}
    fun safe_area = egui_cr_safe_area(top : Float32*, right : Float32*,
                                      bottom : Float32*, left : Float32*) : Void
    # OS font scale + reduced-motion flag (Dynamic Type + Reduce Motion
    # on iOS, Configuration.fontScale + animator_duration_scale on
    # Android). Same prebuilt-library caveat as safe_area above.
    fun system_prefs = egui_cr_system_prefs(font_scale : Float32*,
                                            reduced_motion : Int32*) : Void
    # On-screen keyboard height in points (0 = hidden) — IME insets via
    # JNI on Android, the UIKeyboard notifications on iOS. Same
    # prebuilt-library caveat as safe_area above.
    fun keyboard_height = egui_cr_keyboard_height : Float32
  {% end %}
  fun fullscreen_q = egui_cr_fullscreen_q : Int32
  # R-local read (no roundtrip) — sync_fullscreen polls it every frame
  # from inside the frame callback, where a roundtrip self-deadlocks to
  # its 2 s deadline (see egui_cr_fullscreen_q_rt in the shim).
  fun fullscreen_q_rt = egui_cr_fullscreen_q_rt : Int32
  fun toggle_fullscreen = egui_cr_toggle_fullscreen
  fun set_window_title = egui_cr_set_window_title(title : UInt8*)
  fun clipboard_set = egui_cr_clipboard_set(str : UInt8*)
  fun clipboard_get = egui_cr_clipboard_get : UInt8*
  fun sapp_get_num_dropped_files = sapp_get_num_dropped_files : Int32
  fun sapp_get_dropped_file_path = sapp_get_dropped_file_path(index : Int32) : UInt8*

  # window management (shim: X11 / Win32)
  fun set_window_size = egui_cr_set_window_size(w : Int32, h : Int32)
  fun window_center = egui_cr_window_center
  fun set_window_position = egui_cr_set_window_position(x : Int32, y : Int32)
  fun set_decorations = egui_cr_set_decorations(decorated : Int32)
  # decorations: :native — the macOS "authored app" chrome (see
  # egui_cr_set_decorations mode 2); a plain flag write before the
  # loop starts, applied in init_cb.
  fun run_native_titlebar = egui_cr_run_native_titlebar(on : Int32)
  fun set_window_opacity = egui_cr_set_window_opacity(opacity : Float32)
  fun window_position = egui_cr_window_position(x : Int32*, y : Int32*) : Int32
  fun window_size = egui_cr_window_size(w : Int32*, h : Int32*) : Int32
  fun window_drag_start = egui_cr_window_drag_start
  fun window_resize_start = egui_cr_window_resize_start(direction : Int32)
  fun image_alpha_mask = egui_cr_image_alpha_mask(path : UInt8*, w : Int32*,
                                                  h : Int32*) : UInt8*
  fun set_window_shape = egui_cr_set_window_shape(mask : UInt8*, w : Int32,
                                                  h : Int32)
  fun mem_free = egui_cr_mem_free(p : Void*)
  fun desktop_media_thumbnail = egui_cr_desktop_media_thumbnail(
    path : LibC::Char*, w : Int32, h : Int32, out_len : Int64*) : UInt8*
  fun window_minimize = egui_cr_window_minimize
  fun window_maximize = egui_cr_window_maximize
  fun window_restore = egui_cr_window_restore
  fun window_focus = egui_cr_window_focus
  fun window_hide = egui_cr_window_hide
  fun window_show = egui_cr_window_show
  # Close-to-tray policy flag (src/c_extensions/sokol_shim.c g_hide_on_close):
  # 1 = QUIT_REQUESTED hides the window instead of quitting.
  fun set_hide_on_close = egui_cr_set_hide_on_close(flag : Int32)
  # Refuse-quit policy flag (src/c_extensions/sokol_shim.c g_block_quit): 1 =
  # QUIT_REQUESTED is cancelled — background tasks keep the process
  # alive when there is no tray to hide into.
  fun set_block_quit = egui_cr_set_block_quit(flag : Int32)
  fun screen_size = egui_cr_screen_size(w : Int32*, h : Int32*)
  fun set_window_icon = egui_cr_set_window_icon(rgba : UInt8*, w : Int32, h : Int32)

  # native file dialogs (shim: Win32 IFileDialog on its own thread; the
  # start/done/result/free handle protocol is polled from a fiber).
  # multiple: multi-select open — the result is the picked paths joined
  # with newlines (utf-16); ignored for save.
  fun file_dialog_start = egui_cr_file_dialog_start(save : Int32,
                                                    multiple : Int32,
                                                    title : UInt16*,
                                                    filter : UInt16*,
                                                    directory : UInt16*,
                                                    file_name : UInt16*) : Void*
  fun file_dialog_done = egui_cr_file_dialog_done(handle : Void*) : Int32
  fun file_dialog_result = egui_cr_file_dialog_result(handle : Void*) : UInt16*
  fun file_dialog_free = egui_cr_file_dialog_free(handle : Void*)

  {% if flag?(:ios) %}
    # UIDocumentPickerViewController (shim): the system Files browser —
    # mode 0 open / 1 save (export) / 2 pick folder / 3 open with
    # multiple selection (the picks come back newline-joined). Same
    # polled-from-a-fiber protocol as the Win32 dialogs above.
    fun docpick_start = egui_cr_docpick_start(mode : Int32, comma_exts : UInt8*, default_name : UInt8*) : Int32
    fun docpick_done = egui_cr_docpick_done : Int32
    fun docpick_take = egui_cr_docpick_take : UInt8*
    fun docpick_free = egui_cr_docpick_free(path : UInt8*)

    # Soft-keyboard profile (TextInputKind / TextInputAction — the iOS
    # counterpart of the Android IME bridge): applied before the
    # keyboard comes up so the layout and return key match the widget.
    fun ios_kb_profile = egui_cr_ios_kb_profile(kind : Int32, action : Int32)

    # Local notification (UNUserNotificationCenter; the iOS counterpart
    # of notify-send / osascript).
    fun notify = egui_cr_notify(title : UInt8*, body : UInt8*) : Int32

    # Badge: the home-screen icon number (system_ports/badge.cr).
    fun ios_badge_set = egui_cr_ios_badge_set(count : Int32)
  {% end %}

  # Desktop system ports (shim, per-platform sections at the bottom of
  # sokol_shim.c): display wake lock + dock badge. On Linux both are
  # stubs returning 0 — the WakeLock port falls back to D-Bus there.
  fun wakelock_acquire = egui_cr_wakelock_acquire(reason : UInt8*) : Int32
  fun wakelock_release = egui_cr_wakelock_release
  fun badge_set = egui_cr_badge_set(count : Int32)
  fun badge_supported = egui_cr_badge_supported : Int32

  # sokol_gl (shim wrappers: on the detached path these become packet
  # ops replayed on the render thread; pass-throughs otherwise)
  fun sgl_viewport = egui_cr_sgl_viewport(x : Int32, y : Int32, w : Int32, h : Int32, origin_top_left : Bool)
  fun sgl_matrix_mode_projection = egui_cr_sgl_matrix_mode_projection
  fun sgl_matrix_mode_modelview = egui_cr_sgl_matrix_mode_modelview
  fun sgl_load_identity = egui_cr_sgl_load_identity
  fun sgl_ortho = egui_cr_sgl_ortho(l : Float32, r : Float32, b : Float32, t : Float32, n : Float32, f : Float32)
  fun sgl_scissor_rectf = egui_cr_sgl_scissor_rectf(x : Float32, y : Float32, w : Float32, h : Float32, origin_top_left : Bool)
  fun sgl_begin_quads = egui_cr_sgl_begin_quads
  fun sgl_end = egui_cr_sgl_end
  fun sgl_v2f_c4b = egui_cr_sgl_v2f_c4b(x : Float32, y : Float32, r : UInt8, g : UInt8, b : UInt8, a : UInt8)
  fun sgl_v2f_t2f_c4b = egui_cr_sgl_v2f_t2f_c4b(x : Float32, y : Float32, u : Float32, v : Float32,
                                                r : UInt8, g : UInt8, b : UInt8, a : UInt8)
  # One tessellated quad bracket: nverts vertices of 6 floats (x, y,
  # r, g, b, a — colors float-cast u8) cross the FFI once, instead of
  # one wrapper call per vertex (the quad-fan twin of text_quads).
  fun quad_fan = egui_cr_quad_fan(v : Float32*, nverts : Int32)
  # One image quad: the whole per-image bracket (texture bind, alpha
  # pipeline, begin/4 textured verts/end, texture off) crosses the FFI
  # once — the ~11 wrapper calls per ImageCmd it replaces were the
  # last per-vertex emit path (see egui_cr_image_quad).
  fun image_quad = egui_cr_image_quad(view_id : UInt32,
                                      x0 : Float32, y0 : Float32, x1 : Float32, y1 : Float32,
                                      u0 : Float32, v0 : Float32, u1 : Float32, v1 : Float32,
                                      r : UInt8, g : UInt8, b : UInt8, a : UInt8, nearest : Int32)
  # 3D mesh (Viewport3D): one batched SoA mesh under `mvp` (16 floats,
  # column-major) mapped onto the framebuffer-pixel viewport rect;
  # primitive 0 = triangles, 1 = lines. Self-contained: pushes a
  # depth-tested pipeline, draws, and restores the default 2D state.
  fun mesh3d = egui_cr_mesh3d(mvp : Float32*, blend : Bool, primitive : Int32,
                              x : Int32, y : Int32, w : Int32, h : Int32,
                              count : Int32, verts : UInt8*)
  # 2D affine bracket (a command's `xform` stamp): pushes sgl's matrix
  # stack and loads the modelview — everything until #xform_pop draws
  # under it (geometry only; scissors/stencils unaffected). `m` is 16
  # floats, column-major.
  fun xform_push = egui_cr_xform_push(m : Float32*)
  fun xform_pop = egui_cr_xform_pop
  # SDF rounded-rect batch (EGUI_SDF=1, off by default): `count` instances of 28 floats
  # each — geometry in POINTS (center.x/y, quad half_w/h, radii
  # tl/tr/br/bl, then shape half_w/h, kind, blur), colors straight
  # alpha 0..1 (fill, fill2, stroke), then stroke_w (points), ppp, 0, 0.
  # `clip` is x,y,w,h in FRAMEBUFFER pixels (points × ppp — same
  # numbers #apply_scissor computes); the shim scales it like every
  # packet clip.
  fun text_quads = egui_cr_text_quads(view_id : UInt32, glyphs : Float32*,
                                      count : Int32)
  fun sdf_batch = egui_cr_sdf_batch(view : UInt32, clip : Float32*,
                                    instances : Float32*, count : Int32)
  # Whether the shim's backend can run the instanced SDF batch shader
  # at all (GLCore/GLES3 — runtime GLSL; Metal — MSL twins; Vulkan/
  # D3D11/WGPU report 0 — see #sdf_live?): a compile-time answer, safe
  # to call from any thread.
  fun sdf_supported = egui_cr_sdf_supported : Int32

  # Rounded content clip (border-radius): open/close a stencil mask
  # bracket around a run of commands sharing one rounded clip shape.
  # x..h in framebuffer px (like #scissor_rect), radii in POINTS,
  # `ppp` pixels per point. No-ops without a stencil attachment.
  fun clip_mask = egui_cr_clip_mask(x : Float32, y : Float32, w : Float32,
                                    h : Float32, rtl : Float32,
                                    rtr : Float32, rbr : Float32,
                                    rbl : Float32, ppp : Float32)
  fun clip_unmask = egui_cr_clip_unmask(x : Float32, y : Float32,
                                        w : Float32, h : Float32,
                                        ppp : Float32)

  # Composited-scroll bracket (plans/COMPOSITED_SCROLL.md): opens a
  # scroll-layer span in the packet opstream and registers its
  # descriptor — `window` is the fixed present-time clip (points),
  # `offset` what the recorded geometry bakes in, `max` the scroll
  # range, `speed` points per wheel notch, `z` the paint layer for the
  # render thread's wheel hit-test. The render thread replays the span
  # under a translate of (applied - offset) and re-clips every scissor
  # inside to `window`.
  fun pkt_scroll_begin = egui_cr_pkt_scroll_begin(id : UInt64,
                                                  wx : Float32, wy : Float32, ww : Float32, wh : Float32,
                                                  ox : Float32, oy : Float32, mx : Float32, my : Float32,
                                                  band_x : Float32, band_y : Float32, speed : Float32, z : Float32,
                                                  vertical : Int32, horizontal : Int32,
                                                  cw : Float32, ch : Float32, gen : UInt32,
                                                  texture : Int32)
  fun pkt_scroll_end = egui_cr_pkt_scroll_end
  # A non-composited scroll sink (textarea, terminal, …) under this
  # packet's layers: the render thread forwards wheel events over it
  # to A instead of consuming them for a scroll layer.
  fun pkt_blocker = egui_cr_pkt_blocker(x : Float32, y : Float32,
                                        w : Float32, h : Float32, z : Float32, can_v : Int32,
                                        can_h : Int32)
  # Read-back of the render thread's applied offsets (points): per-id
  # x/y pair, NAN in both when the id has no live gesture.
  fun scroll_offsets = egui_cr_scroll_offsets(ids : UInt64*,
                                              offs : Float64*, n : Int32) : Int32
  # Clear-on-read: the render thread scrolled since the last adoption.
  fun scroll_dirty = egui_cr_scroll_dirty : Int32
  # A-side fling handoff (touch): seed the render thread's applied
  # offsets with the release point and hand it the velocity — the tail
  # advances R-side per presented tick (translated replay) instead of a
  # full A frame per tick. Android touch paths only; desktop wheels
  # never call it (R consumes wheels directly).
  fun scroll_fling = egui_cr_scroll_fling(id : UInt64, ox : Float64,
                                          oy : Float64, vx : Float64,
                                          vy : Float64)

  # textures (shim)
  fun make_texture = egui_cr_make_texture(w : Int32, h : Int32, data : UInt8*) : UInt32
  fun make_stream_texture = egui_cr_make_stream_texture(w : Int32, h : Int32) : UInt32
  fun update_texture = egui_cr_update_texture(view_id : UInt32, w : Int32,
                                              h : Int32, data : UInt8*)
  fun destroy_texture = egui_cr_destroy_texture(view_id : UInt32)
  # zero-copy video (Vulkan shim section): dmabuf planes → sg images,
  # drawn via egui_cr_pkt_video with stream colorimetry
  fun video_supported = egui_cr_video_supported : Int32
  fun video_create = egui_cr_video_create : UInt32
  fun video_destroy = egui_cr_video_destroy(id : UInt32)
  fun video_failed = egui_cr_video_failed : Int32
  fun video_plane_upload_ms = egui_cr_video_plane_upload_ms : Float64
  fun video_last_fd = egui_cr_video_last_fd : Int32
  fun video_frame = egui_cr_video_frame(id : UInt32, fd : Int32, size : Int32,
                                        w : Int32, h : Int32, pitch_y : Int32, pitch_uv : Int32, off_y : Int32,
                                        off_uv : Int32, modifier : UInt64, fc_y : UInt32, fc_uv : UInt32,
                                        cmat : Float32*, range : Float32*)
  # macOS fast path (GL shim section): VideoToolbox copy-back NV12/P010
  # planes → GL stream images, drawn via the same video pipeline
  fun video_frame_nv12 = egui_cr_video_frame_nv12(id : UInt32, w : Int32,
                                                  h : Int32, y : UInt8*, y_stride : Int32, uv : UInt8*, uv_stride : Int32,
                                                  tenbit : Int32, cmat : Float32*, range : Float32*)
  # macOS Metal fast path (shim section): CVPixelBuffer IOSurface planes
  # wrapped zero-copy as MTLTextures via CVMetalTextureCache
  fun video_zc_supported = egui_cr_video_zc_supported : Int32
  fun video_clear_fail = egui_cr_video_clear_fail
  fun video_frame_cvpixelbuffer = egui_cr_video_frame_cvpixelbuffer(
    id : UInt32, cvb : Void*, w : Int32, h : Int32, tenbit : Int32,
    cmat : Float32*, range : Float32*,
  )
  # Windows fast path (DXZC shim section): the VP output ring slot's
  # shared D3D11 texture pointer → GL samples it via WGL_NV_DX_interop2
  fun video_frame_dx = egui_cr_video_frame_dx(id : UInt32, tex : Void*,
                                              w : Int32, h : Int32)
  fun pkt_video = egui_cr_pkt_video(x : Float32, y : Float32, w : Float32,
                                    h : Float32, cx : Float32, cy : Float32, cw : Float32, ch : Float32,
                                    vid : UInt32, rot : Int32)
  fun pkt_blur = egui_cr_pkt_blur(x : Float32, y : Float32, w : Float32,
                                  h : Float32, cx : Float32, cy : Float32, cw : Float32, ch : Float32,
                                  view : UInt32, u0 : Float32, v0 : Float32, u1 : Float32, v1 : Float32,
                                  radius : Float32)
  # custom runtime-GLSL shader quads (GL shim section — see shaders.cr)
  fun shader_create = egui_cr_shader_create(body : UInt8*) : UInt32
  fun shader_destroy = egui_cr_shader_destroy(id : UInt32)
  fun shader_quad = egui_cr_shader_quad(id : UInt32, x : Float32, y : Float32,
                                        w : Float32, h : Float32, cx : Float32, cy : Float32, cw : Float32,
                                        ch : Float32, u : Float32*, ucount : Int32)
  fun sgl_bind_texture = egui_cr_sgl_texture(view_id : UInt32)
  fun sgl_bind_texture_nearest = egui_cr_sgl_texture_nearest(view_id : UInt32)
  fun sgl_enable_texture = egui_cr_sgl_enable_texture
  fun sgl_disable_texture = egui_cr_sgl_disable_texture

  # in-memory image decode (the C side of the Egui::ImageCodec seam —
  # see src/c_extensions/sokol_shim.c; mem_free releases the decode buffer)
  fun decode_rgba_mem = egui_cr_decode_rgba_mem(bytes : UInt8*, len : Int32,
                                                w : Int32*, h : Int32*) : UInt8*
  fun image_info_mem = egui_cr_image_info_mem(bytes : UInt8*, len : Int32,
                                              w : Int32*, h : Int32*) : Int32

  # text pipeline + glyph atlas (Crystal text stack). Atlases are
  # per-instance: atlas_create returns its own view, atlas_update
  # addresses it by view id, atlas_destroy releases one (atlas
  # growth) — multiple font backends can coexist. The atlas DATA is
  # single-channel coverage (R8); the shim expands to RGBA only on
  # backends without a coverage-sampling text shader (Vulkan).
  fun text_pipeline_init = egui_cr_text_pipeline_init
  fun text_pipeline_push = egui_cr_text_pipeline_push
  fun text_pipeline_pop = egui_cr_text_pipeline_pop
  fun alpha_pipeline_push = egui_cr_alpha_pipeline_push
  fun alpha_pipeline_pop = egui_cr_alpha_pipeline_pop
  fun replace_pipeline_push = egui_cr_replace_pipeline_push
  fun replace_pipeline_pop = egui_cr_replace_pipeline_pop
  fun atlas_create = egui_cr_atlas_create(w : Int32, h : Int32, data : UInt8*) : UInt32
  fun atlas_update = egui_cr_atlas_update(view_id : UInt32, w : Int32, h : Int32,
                                          data : UInt8*)
  fun atlas_destroy = egui_cr_atlas_destroy(view_id : UInt32)

  # cursor (shim): `name` is a CSS cursor keyword
  fun set_cursor = egui_cr_set_cursor(name : UInt8*)
  # one-shot --screenshot (see egui_cr_screenshot_request in the shim):
  # request at startup, poll from the frame loop, free after encoding
  fun screenshot_request = egui_cr_screenshot_request(path : UInt8*)
  fun screenshot_capture = egui_cr_screenshot_capture
  fun screenshot_poll = egui_cr_screenshot_poll(w : Int32*, h : Int32*) : UInt8*
  fun screenshot_free = egui_cr_screenshot_free
  # cursor (shim): straight-alpha RGBA bitmap cursor (CSS
  # `cursor: url(…)`); (hx, hy) is the hotspot from the top-left
  fun set_cursor_image = egui_cr_set_cursor_image(rgba : UInt8*, w : Int32,
                                                  h : Int32, hx : Int32,
                                                  hy : Int32)
end

# Review inspector's region capture (egui/review/capture.cr): the
# shim's readback machine, exposed to the core as two procs. The poll
# COPIES the stashed frame out and frees the shim's buffer in the same
# call — the core never touches C memory. A null poll (Vulkan / iOS
# Metal stubs, or the frame not landed yet) is nil = "keep waiting";
# on those platforms `available?` stays true but every request lands
# as a 0×0 shot — the panel shows the missing screenshot, the review
# data is still recorded.
Egui::Review::Capture.install(
  ->do
    LibEguiCr.screenshot_capture
  end,
  ->do
    w = 0_i32
    h = 0_i32
    ptr = LibEguiCr.screenshot_poll(pointerof(w), pointerof(h))
    if ptr.null?
      nil
    else
      bytes = Bytes.new(w * h * 4)
      bytes.copy_from(ptr, bytes.size) unless bytes.empty?
      LibEguiCr.screenshot_free
      {w, h, bytes}
    end
  end
)

module Egui
  module Driver
    # The sokol_gfx rendering backend (eframe/glow_integration role).
    module Sokol
      class_getter app : Egui::App?
      @@events = [] of Egui::Event
      # Постоянный RawInput кадра + ротация двух массивов событий (m2-gc):
      # handoff — накопленный массив уезжает в raw (begin_frame его
      # потребляет через InputState#rebuild!), запасной очищается и
      # становится новым аккумулятором; отданный очищается на СЛЕДУЮЩЕМ
      # handoff — строго после потребления. Остальные поля — properties,
      # перезаписываются каждый кадр (nil-сброс в #take_raw_input гасит
      # стейл с прошлого кадра).
      @@spare_events = [] of Egui::Event
      @@raw_input = Egui::RawInput.new

      private def self.take_raw_input(screen_rect : Egui::Rect,
                                      time : Float64) : Egui::RawInput
        raw = @@raw_input
        raw.screen_rect = screen_rect
        raw.time = time
        raw.safe_area = nil
        raw.font_scale = nil
        raw.reduced_motion = nil
        raw.keyboard_height = nil
        raw.system_gesture_nav = nil
        raw.events = @@events
        acc = @@spare_events
        acc.clear
        @@events = acc
        @@spare_events = raw.events
        raw
      end

      # Detached-loop fact for the Driver::Base contract: true while
      # this thread owns the Crystal scheduler (fibers run on their
      # own between frames — no per-frame scheduler crutches needed).
      @@natural_scheduler = false
      # True while on_frame runs (Driver::Base#gui_context? guard).
      @@in_frame = false
      # Window focus/minimize state (IDLE_NOT_FOCUSED.md): FOCUSED/
      # UNFOCUSED/ICONIFIED/RESTORED events from sokol. An unfocused or
      # minimized window paints (and, detached, produces frames) at
      # most 1 fps instead of every vsync tick.
      @@focused = true # optimistic default until the first focus event
      @@iconified = false
      # Close-to-tray state: the window was hidden by the intercepted
      # close (QUIT_REQUESTED with the tray gate on). Cleared by an
      # explicit Window.show or a FOCUSED event (a hidden window cannot
      # be focused — dock/taskbar restores land there).
      @@window_hidden = false
      # Wall clock of the last actually-painted frame — the legacy loop's
      # 1 fps unfocused gate (see on_frame). Nil until the first frame.
      @@last_frame_done : Time::Instant? = nil
      # Driver::Base#run_on_main queue — drained at frame start, on the
      # drawing thread, before any pump.
      @@main_queue = [] of ->

      # Phase telemetry for the detached produce loop — see
      # egui/phase.cr: Bench.span entries (deepest wins) plus the
      # coarse produce_frame markers below, reported by a co-scheduler
      # ticker fiber when an open frame stops advancing.

      private def self.phase_ticker : Nil
        loop do
          sleep 0.25.seconds
          if (line = Egui::Phase.stuck_line)
            STDERR.puts line
          end
        end
      end

      def self.in_frame? : Bool
        @@in_frame
      end

      def self.natural_scheduler? : Bool
        @@natural_scheduler
      end

      # Фактический MSAA свопчейна (сэмплов на пиксель, 1 = выкл):
      # EGL-конфиг выбирается до Crystal-рана (Android — boot-файлом
      # files/egui/msaa из DebugPage «MSAA 4×», см. sh_android_msaa_pref
      # в шиме); чузер синхронизирует desc с фактическим числом сэмплов.
      def self.sample_count : Int32
        LibEguiCr.sapp_sample_count
      end

      # The window is on-screen and key: the 1 fps idle gate
      # (IDLE_NOT_FOCUSED.md) keys off this. Minimized implies unfocused
      # in practice, but ICONIFIED also arrives while another window of
      # the same app keeps focus — track it explicitly.
      def self.window_focused? : Bool
        @@focused && !@@iconified
      end

      # Driver::Base#run_on_main entry point (Handle#run_on_main): the
      # queue is drained at frame start, on the drawing thread.
      def self.queue_on_main(block : ->) : Nil
        @@main_queue << block
      end

      # The Driver::Base handle registered at #run: the five-method
      # contract over Sokol's class-level machinery. The legacy loop
      # ticks every vsync by itself, so its #wake is a no-op; the
      # detached loop forwards to the render-thread doorbell.
      class Handle < Egui::Driver::Base
        def run : Nil
          # Re-entry into the loop (contract #run): this process already
          # owns the single-instance slot — re-gating would probe its own
          # live socket, read "another copy" and exit.
          Sokol.run(Sokol.app.not_nil!, single_instance: false)
        end

        def stop : Nil
          LibEguiCr.request_quit
        end

        def wake : Nil
          # Idle display-link pause (iOS, on_frame_inner / the detached
          # a_loop): a repaint requested between frames (fiber
          # completion, dialog answer) must bring the link back —
          # egui_cr_ios_wake dispatches to the main queue (and, on the
          # detached loop, rings A's doorbell), so this is safe from any
          # thread.
          {% if flag?(:ios) %}
            LibEguiCr.ios_wake
          {% end %}
          # The doorbell exists in the detached-loop builds (Linux/Win32
          # and the inverted macOS/iOS/Android loops — see run_detached /
          # run_detached_android; on Android sh_wake_a writes into the
          # very pipe g_android_a_fd reads). Elsewhere the loop ticks
          # every vsync on its own and wake is a no-op; the Android
          # legacy single-thread loop (EGUI_RENDER_THREAD=0) keeps
          # natural_scheduler? false, so the guard holds there too.
          {% if flag?(:linux) || flag?(:win32) || flag?(:darwin) %}
            LibEguiCr.wake_main if Sokol.natural_scheduler?
          {% end %}
        end

        def gui_context? : Bool
          Sokol.in_frame?
        end

        def run_on_main(&block : ->) : Nil
          Sokol.queue_on_main(block)
          wake
        end

        def natural_scheduler? : Bool
          Sokol.natural_scheduler?
        end

        # Composited scroll (plans/COMPOSITED_SCROLL.md): the detached
        # render thread (Linux/Win32 pthread, or the AppKit main thread
        # in the inverted macOS loop) can translate a scroll bracket at
        # replay time. Android rides the same detached shape (R = the
        # choreographer/loop thread replaying packets) and the same
        # shared opstream translation (SH_OP_SCROLL: scr_dx/dy applied
        # to geometry/video/blur/shader ops — platform-neutral C), so
        # the gate now includes it; the offsets only change A-side
        # today (touch deltas go to A as POINTER events, no R-side
        # wheel consumption), so the R translation engages between
        # produces. Off on the legacy loop (EGUI_RENDER_THREAD=0, no
        # render thread), under EGUI_SDF (SDF instances draw outside
        # the modelview bracket), via the EGUI_COMPOSITED_SCROLL=0
        # kill-switch, and on iOS (MTKView/GLKView path unvalidated).
        def composited_scroll? : Bool
          {% if (flag?(:linux) && !flag?(:android)) || flag?(:win32) ||
                  (flag?(:darwin) && !flag?(:ios)) || flag?(:android) %}
            return false if ENV["EGUI_COMPOSITED_SCROLL"]? == "0"
            Sokol.natural_scheduler? && !Sokol.sdf?
          {% else %}
            false
          {% end %}
        end

        # The A→R fling handoff behind the capability flag above: the
        # core's composited-fling branch (scroll_area.cr) routes here
        # through the Driver::Base contract — the headless core never
        # touches LibEguiCr (see the fun declaration up top).
        def scroll_fling(id : UInt64, ox : Float64, oy : Float64,
                         vx : Float64, vy : Float64) : Nil
          LibEguiCr.scroll_fling(id, ox, oy, vx, vy)
        end
      end

      # On-screen keyboard state (iOS): text focus → show/hide, edge-
      # triggered so sapp_show_keyboard is only called on transitions.
      @@kb_shown = false
      # Last soft-keyboard profile pushed to the shim ({kind, action}).
      @@kb_profile = {TextInputKind::Plain, TextInputAction::Done}
      @@fonts : Egui::Driver::AtlasFonts?
      # The monospace stack (TextCmd family "monospace"); nil = primary only.
      @@mono_fonts : Egui::Driver::AtlasFonts? = nil
      # Real variant faces of the PRIMARY stack (TextCmd bold/italic
      # flags): registered via select_fonts(bold:/italic:/bold_italic:).
      # nil = that variant isn't installed — the text draws through the
      # base stack's real glyphs (never an emulated variant).
      @@bold_fonts : Egui::Driver::AtlasFonts? = nil
      @@italic_fonts : Egui::Driver::AtlasFonts? = nil
      @@bold_italic_fonts : Egui::Driver::AtlasFonts? = nil
      # THE glyph atlas every stack the backend itself creates bakes
      # into — and, since the shared-atlas default, every stack an APP
      # creates through `fonts_from_system` too: one GPU texture, one
      # CPU buffer, however many faces/families the app registers (five
      # faces used to cost five separate atlases). An explicit `atlas:`
      # argument still bakes privately (specs, standalone tools) —
      # mixed ownership is fine, each side resets its own.
      @@shared_atlas : GlyphAtlas? = nil
      # Extra named stacks (`Sokol.register_font`) — what a widget group
      # draws through when its style sets `font_family` (see
      # `Context#font_families` / `Fonts` resolution in #fonts_for_cmd).
      @@named_fonts = {} of String => Egui::Driver::AtlasFonts
      # System-scan families not yet loaded (`register_deferred_font`):
      # name → font file paths, materialized on first use. Names came
      # cheap (name-table read only); the parse is paid per pick.
      @@deferred_fonts = {} of String => Array(String)
      # Materialized deferred stacks, memoized by file path — ONE
      # parse per family, shared by the ctx measure side
      # (`Context#font_loader`) and #fonts_for_cmd here. A nil value
      # (unloadable file) is remembered too: no re-parse per frame.
      # Capped by LRU eviction (see #evict_stale_stacks): a font
      # selector walking 1500 families must not accumulate 1500 stacks
      # of .ttf data + glyph caches.
      @@materialized = {} of String => Egui::Driver::AtlasFonts?
      # LRU bookkeeping for the materialized stacks: frame counter and
      # the frame each stack last drew in (see #evict_stale_stacks).
      @@frame_counter = 0_u64
      @@stack_frames = {} of Egui::Driver::AtlasFonts => UInt64
      # paint_frame's text-command grouping, REUSED frame to frame (a
      # fresh Hash + fresh per-stack arrays every frame re-grew the
      # text batches from zero — ~40 KB/frame of reallocs in the
      # steady bench frame; caught by the alloc log). Values are
      # cleared in place — capacity survives — so the stationary
      # frame appends without allocating. Stacks that stop appearing
      # linger as EMPTY arrays; the map is pruned wholesale past
      # BY_STACK_PRUNE (fontbrowser-scale materialized catalogs).
      @@by_stack = {} of Egui::Driver::AtlasFonts => Array(Egui::TextCmd)
      BY_STACK_PRUNE = 64
      @@icon : NamedTuple(rgba: Bytes, width: Int32, height: Int32)? = nil
      # True once a Sokol loop (detached or legacy) has been entered —
      # the at_exit CrashReport launcher (driver_selector.cr) must NOT
      # boot a second loop over a live window/GL context; in-loop
      # raises go through frame_crash/run_update instead.
      @@loop_started = false

      def self.loop_started? : Bool
        @@loop_started
      end

      # On-demand repaint: the last painted command list (re-emitted
      # verbatim on idle frames) and the framebuffer size it matched.
      @@last_commands : Array(Egui::PaintCmd)?
      @@last_fb_w = 0
      @@last_fb_h = 0
      @@start = Time.instant
      # Fix Your Timestep (gafferongames.com/post/fix_your_timestep/):
      # the frame clock advances on a fixed grid of 1/refresh quanta.
      # Real elapsed time feeds an accumulator; the frame's simulation
      # time (raw.time → ctx.input.time → input.dt) consumes it in
      # whole quanta, so input.dt is always 1/2/3… quanta — never the
      # raw 21–41 ms produce spacing. Every dt consumer (kinetics,
      # springs, animations) then steps in exact quanta and motion
      # speed is correct at ANY produce rate: a slow dev-build frame
      # just samples the grid less often. The backlog clamp is the
      # spiral-of-death guard — after a stall (fonts, debugger) one
      # frame absorbs at most GRID_MAX_QUANTA and the rest is dropped
      # (the sim slows momentarily instead of catching up in a burst).
      #
      # The rate itself comes from the system (egui_cr_refresh_rate:
      # CGDisplay / EnumDisplaySettings; 0 = unknown → 60) and is
      # re-queried every GRID_RECHECK_S so dragging the window to a
      # display with a different refresh picks the new grid up.
      GRID_DT_FALLBACK = 1.0 / 60.0
      GRID_MAX_QUANTA  = 4.0
      GRID_RECHECK_S   = 2.0
      @@grid_real : Float64? = nil
      @@grid_acc : Float64 = 0.0
      @@grid_t : Float64 = 0.0
      @@grid_dt : Float64 = GRID_DT_FALLBACK
      @@grid_rate_checked : Float64 = -1e9

      # The current grid quantum (s) — 1/system-refresh, 60 fallback.
      def self.grid_dt : Float64
        now = (Time.instant - @@start).total_seconds
        if now - @@grid_rate_checked >= GRID_RECHECK_S
          @@grid_rate_checked = now
          hz = LibEguiCr.refresh_rate
          @@grid_dt = 1.0 / hz if hz >= 30 && hz <= 500
          if @@frame_debug
            STDERR.puts "[grid] display refresh: #{hz > 0 ? hz : "?"} Hz " \
                        "(dt #{(@@grid_dt * 1000.0).round(2)} ms)"
          end
        end
        @@grid_dt
      end

      # The frame's simulation time on the fixed grid — both loop
      # flavors call this where they used to read the raw clock
      # (produce_frame / on_frame_inner). PAUSE freezes it at 5.0.
      # min_quanta: an ACK-driven produce (a_loop, present-ack pacing)
      # passes 1 — the ack IS a frame boundary (vsync-locked), so the
      # quantum is consumed even when wall time hasn't quite rolled it
      # (wake jitter). The difference is borrowed: grid_acc goes
      # NEGATIVE and the next wall-quantum wait pays it back — the
      # sim stays 1 quantum per ack, i.e. per presented frame, with no
      # drift. Without it an ack arriving a hair before the wall
      # rollover would defer the produce a whole tick (0/2× judder).
      private def self.frame_clock(min_quanta : Int32 = 0) : Float64
        real = (Time.instant - @@start).total_seconds
        return 5.0 if @@pause
        dt = grid_dt
        if (last = @@grid_real)
          frame = (real - last).clamp(0.0, 0.25) # Fiedler's stall clamp
          @@grid_acc += frame
          quanta = (@@grid_acc / dt).floor
          if quanta > GRID_MAX_QUANTA
            quanta = GRID_MAX_QUANTA
            @@grid_acc = 0.0 # drop the backlog: slow down, don't spiral
          else
            quanta = min_quanta.to_f64 if quanta < min_quanta
            @@grid_acc -= quanta * dt # ack-borrow may go negative, self-repaying
          end
          @@grid_t += quanta * dt
        end
        @@grid_real = real
        @@grid_t
      end

      # Read-only twin of #frame_clock: the grid time a produce would
      # land on RIGHT NOW, without consuming the accumulator. The
      # detached A loop gates production on it — one frame per grid
      # quantum (Chromium's input framing: events arriving mid-quantum
      # coalesce into the next tick's frame instead of publishing a
      # zero-dt twin packet that would race the moved one in the
      # latest-wins mailbox — visible as every-other-tick freezes).
      private def self.frame_clock_peek : Float64
        return 5.0 if @@pause
        dt = grid_dt
        t = @@grid_t
        if (last = @@grid_real)
          frame = ((Time.instant - @@start).total_seconds - last).clamp(0.0, 0.25)
          quanta = ((@@grid_acc + frame) / dt).floor
          quanta = GRID_MAX_QUANTA if quanta > GRID_MAX_QUANTA
          t += quanta * dt
        end
        t
      end

      # The grid time the last produce landed on (post-frame_clock).
      def self.grid_time : Float64
        @@grid_t
      end

      @@cursor : Egui::CursorIcon? = nil
      # Last applied bitmap cursor — holds the object alive too, so the
      # buffer pointer #same? dedupes against can't be GC-recycled.
      @@cursor_image : Egui::CustomCursorImage? = nil
      # Last applied scissor (framebuffer px, x/y/w/h) — see #apply_scissor.
      @@last_scissor : Tuple(Float64, Float64, Float64, Float64)? = nil
      # Open rounded-clip group ({clip rect, fitted radii}) — see
      # #sync_clip_group; nil = no stencil bracket open.
      @@clip_shape : Tuple(Egui::Rect, Egui::CornerRadii)? = nil
      # EGUI_SDF: analytic SDF rounded rects (see #sdf_try). OFF by
      # default — the instanced GLSL path proved driver-fragile (Intel
      # Arc/Mesa rendered stray vertical stripes in filled areas;
      # EGUI_SDF=0 output is pixel-identical where the driver behaves,
      # see tmp/twinshot). EGUI_SDF=1 opts back in (the tessellated
      # path stays byte-for-byte the same).
      @@sdf : Bool = ENV["EGUI_SDF"]? ? ENV["EGUI_SDF"] == "1" : false

      # Reader for the Handle#composited_scroll? gate.
      def self.sdf? : Bool
        @@sdf
      end

      # @@sdf AND a backend that can actually run the batches: GLCore/
      # GLES3 (runtime GLSL) and Metal (MSL twins) can; Vulkan/D3D11/
      # WGPU can't, and sh_draw_sdf would drop every batch at draw time
      # (g_sdf_state -1) — the EGUI_SDF=1 blank frame (see tmp/sdftest).
      # An unsupported backend keeps the tessellated path for the whole
      # frame, byte-identical to EGUI_SDF=0 — what the sdftest parity
      # legs compare. Cached: the answer never changes at runtime.
      @@sdf_live : Bool? = nil

      def self.sdf_live? : Bool
        @@sdf_live ||= @@sdf && LibEguiCr.sdf_supported != 0
      end

      # PAUSE=1: детерминированные скриншоты — время кадра заморожено
      # (on_frame_inner), так что mesh-дрейф, визуализатор и appear-
      # анимации стоят; любые два запуска (напр. EGUI_SDF=1 vs
      # EGUI_SDF=0) рисуют попиксельно один и тот же кадр.
      @@pause : Bool = ENV["PAUSE"]? ? ENV["PAUSE"] != "0" : false

      # Reader for app/example-owned live meters: PAUSE=1 means
      # deterministic screenshots (see above) — anything run-to-run
      # variance would move (GC counters, heap bytes) must freeze too,
      # or two legs of a pixel-identity test (tmp/sdftest) never match.
      def self.paused? : Bool
        @@pause
      end

      # SDF batch accumulation: instance buffer (40 floats × 2048, the
      # shim's per-batch cap — see SH_SDF_INST_FLOATS for the layout).
      # The CLIP and the atlas UV ride each instance, so batches merge
      # freely across clip groups; only a TEXTURE change or a fallback
      # to the sgl path flushes.
      SDF_MAX_INSTANCES = 2048
      SDF_INST_FLOATS   =   48
      @@sdf_buf = Slice(Float32).new(SDF_INST_FLOATS * SDF_MAX_INSTANCES)
      # Gradient ramp registry (GRADIENT_SHADERS.md): one RGBA8 texture,
      # 256 texels along the t axis per row, a row per unique gradient.
      # Row 0 stays white — plain fills ride the same view so fill
      # batches never flap atlas↔ramp views. Cache key is the gradient's
      # canonical spelling (Gradient#to_s); 64 rows in, the registry
      # epoch-resets like the glyph atlas (cache clear, lazy re-bake).
      SDF_RAMP_W    = 256
      SDF_RAMP_ROWS =  64
      @@ramp_pixels = Slice(UInt8).new(SDF_RAMP_W * SDF_RAMP_ROWS * 4, 255_u8)
      @@ramp_rows = 1 # row 0 = white, reserved
      @@ramp_cache = {} of String => Int32
      @@ramp_view : UInt32? = nil
      @@ramp_dirty = false
      # Glyph-quad staging for #paint_text's one-FFI-per-run batches
      # (12 floats per glyph: corners, uv, rgba — see sh_text_run).
      TEXT_BUF_GLYPHS = 8192
      @@text_buf = Slice(Float32).new(12 * TEXT_BUF_GLYPHS)
      # Quad-fan staging for the tessellated paint paths (rounded-rect
      # fills, gradient rings, strokes): 6 floats per vertex (x, y,
      # rgba float-cast u8), one FFI per bracket instead of one per
      # vertex — the same trick as @@text_buf, for untextured quads
      # (see egui_cr_quad_fan). FAN_VERTS is a multiple of 4 so a
      # chunked mid-bracket flush never splits a quad.
      FAN_VERTS = 16384
      @@fan_buf = Slice(Float32).new(6 * FAN_VERTS)
      @@fan_n = 0
      @@sdf_n = 0
      @@sdf_view : UInt32? = nil
      # --screenshot <path>: parsed in #run before the loop starts,
      # consumed by the frame-loop poll (see egui_cr_screenshot_request).
      @@screenshot_path : String? = nil
      # --selftest runner (egui/selftest.cr): non-nil while the
      # built-in integration smoke test walks the app's pages.
      @@selftest : Egui::Selftest? = nil
      # Framebuffer height of the frame being emitted — the per-instance
      # clip is Y-flipped into gl_FragCoord's bottom-up space.
      @@sdf_fb_h = 1.0
      # Transparent window mode (run(transparent: true)): clear to
      # alpha 0 and blend UI quads premultiplied.
      @@transparent = false
      # Framebuffer pixels per UI point (retina: 2.0). UI layout and paint
      # commands stay in points; text is rasterized at the physical size.
      @@pixels_per_point : Float64 = 1.0

      # --- frame-flow debug (EGUI_FRAME_DEBUG=1) ------------------------
      # Logs idle/full frame transitions, a heartbeat while idle and
      # input-event counts — enough to tell "the loop stopped calling
      # frames" (C watchdog: OUTSIDE) from "the app decided nothing
      # changed" (idle) from "a frame never finished" (watchdog: INSIDE)
      # when chasing freezes. The C side adds per-phase [loop] lines
      # (x11_events / frame_cb+commit / glx_swap / xflush).
      @@frame_debug : Bool = ENV["EGUI_FRAME_DEBUG"]? ? true : false

      # --- live bench HUD (EGUI_BENCH / EGUI_BENCH_GRAPH) ----------------
      # "Where do the frame's milliseconds go" — TWO overlays, each with
      # its OWN flag (the bar graph is opt-in separately: an app that
      # wants a plain fps readout — quick-sync's «show fps» settings
      # toggle — does not pay for the C sampling and GPU timer
      # queries):
      #   * Crystal side (this HUD, painted by egui itself between
      #     app.update and end_frame) — EGUI_BENCH=<any non-"0">: the
      #     Crystal pipeline phases:
      #     begin_frame / update / end_frame — the egui pipeline proper
      #     paint.fonts / paint.emit — the backend split inside
      #       paint_frame: glyph rasterize + atlas upload vs the per-op
      #       FFI emission run (one call per sgl op, per vertex)
      #     bench.hud — this HUD's own draw cost (honest: it IS frame
      #       work; if it dwarfs the phases, the HUD is lying about the
      #       app)
      #     frame — begin_frame through end_pass, the full CPU frame
      #     Runtime #full= flips the whole table (quick-sync's «show
      #     fps» settings toggle — the only entry point on a phone,
      #     where F-keys don't exist); #on= alone shows just the
      #     counter pill. F10 is the framework-standard desktop hotkey
      #     (#toggle_key, wired into run_update): full table on, off
      #     again — every sokol app gets it, no wiring.
      #   * sokol side (render thread, C) — a stacked frame-time bar
      #     graph painted over the replayed packet in C
      #     (sh_bench_overlay in src/c_extensions/sokol_shim.c): texture uploads
      #     / replay / vsync+swap per tick, plus the GPU execution time
      #     of the sokol_gfx frame itself (GL_TIME_ELAPSED, the purple
      #     segment — "is the GPU the bottleneck"). Its OWN flag:
      #     EGUI_BENCH_GRAPH=<any non-"0"> (or FrameBench.graph= at
      #     runtime); EGUI_BENCH does NOT enable it.
      #   * FRAME_OVERLAY — a single LARGE frame counter pill
      #     (EGUI_FRAME_OVERLAY=<any non-"0">, or FrameBench.overlay=
      #     at runtime): the new-frame count (#new_frame_count — frames
      #     sokol drew with fresh data; same-content replays don't
      #     count), space-grouped ("999 999"), with the present/tick
      #     count as a small line under it. Dumb on purpose — no
      #     phases, no ms; a number big enough to read in a screen
      #     recording, for frame-by-frame video analysis (dropped/
      #     repeated frames show up directly).
      #   * REAL_FPS overlay — a pill with the live content frame rate
      #     (EGUI_REAL_FPS=<any non-"0">, or FrameBench.realfps= at
      #     runtime): Δ of the new-frame counter ÷ wall clock over
      #     REAL_WINDOW_S (#real_fps) — how many frames with new data
      #     actually reached the screen, not the loop tick rate and
      #     not the Crystal-side frame count (R can drop packets the
      #     A loop produced, e.g. the unfocused 1 Hz throttle).
      # Phase spans are captured unconditionally (two clock reads each)
      # so the loop code stays single-path.
      module FrameBench
        HISTORY =  240 # frames kept per phase for the p50/p95 columns
        PT      = 12.0 # row font size (points)
        LINE    = 15.0 # row pitch

        # The HUD's reserved TextCmd family: the backend resolves it to
        # its own private Noto stack (Sokol#bench_hud_stack), BEFORE
        # the EGUI_NOFONTS selection — the HUD keeps its numbers on
        # screen in every renderer mode, like the C-side overlay's
        # baked font (src/c_extensions/bench_font.h).
        FONT_FAMILY = "egui.bench"
        # The face both sides build from — the same file the C-side
        # bake script renders (scripts/make_bench_font.py).
        FONT_PATH = File.expand_path("../../../assets/fonts/NotoSans-Regular.ttf",
          __DIR__)
        # The gc-budget row's LABEL carries the GC runtime flavor (the
        # verbose "GC: bdwgc · mk 3" / "GC: gogc (gcry)" wording stays in
        # the --logfps dump — gc_budget_line, no width budget): in the
        # line itself that suffix measured 373 pt at 11 pt Noto against
        # the panel's 312 pt column, blowing the line past the right
        # edge. The line keeps only its own "mk N" / "gogc" tail.
        GC_LABEL = {% if flag?(:gogc) %}
          "gc · gogc"
        {% else %}
          "gc · bdwgc"
        {% end %}

        # Opt-in everywhere: EGUI_BENCH=<any non-"0"> enables the
        # Crystal-side HUD (the full table), unset/0 keeps it off;
        # runtime opt-ins: F10 (the standard hotkey, #toggle_key) and
        # #on=/#full=. Android apps see no shell env, so the device
        # reads the same switch from a SYSTEM PROPERTY:
        #   adb shell setprop debug.egui.bench 1
        # (set BEFORE launch; cleared with 0). Without it the HUD is
        # unreachable on a device — and per-frame numbers could only
        # be read through the alloc-log hook, never side by side with
        # the desktop's.
        @@on : Bool = {% if flag?(:android) %}
          begin
            prop = uninitialized UInt8[16]
            Egui::SystemPorts::Android.prop_get("debug.egui.bench", prop.to_unsafe, 16)
            prop.to_unsafe[0] == '1'
          end
        {% else %}
          ENV["EGUI_BENCH"]? ? ENV["EGUI_BENCH"] != "0" : false
        {% end %}
        # Table vs the compact counter: EGUI_BENCH boots the dev HUD
        # (table); a runtime #on= without #full= — quick-sync's «show
        # fps» settings toggle — gets the counter pill (the table's
        # "≈ N fps CPU" line alone).
        @@full : Bool = ENV["EGUI_BENCH"]? ? ENV["EGUI_BENCH"] != "0" : false
        # The sokol-side bar graph: its OWN flag, independent of @@on —
        # an app showing just the fps readout doesn't pay for the C
        # per-tick sampling and the GL timer queries.
        # EGUI_BENCH_GRAPH / #graph= at runtime; EGUI_BENCH doesn't
        # enable it.
        @@graph : Bool = ENV["EGUI_BENCH_GRAPH"]? ? ENV["EGUI_BENCH_GRAPH"] != "0" : false
        # FRAME_OVERLAY: the large frame-counter pill (the new-frame count,
        # #new_frame_count — frames sokol drew with fresh data, present
        # count under it). Its OWN flag like the graph —
        # showing just the counter costs one FFI read + one text op per
        # shown frame, none of the HUD's bookkeeping. An app-level
        # settings toggle (quick-sync's «счётчик кадров») flips it at
        # runtime through #overlay=.
        @@overlay : Bool = ENV["EGUI_FRAME_OVERLAY"]? ? ENV["EGUI_FRAME_OVERLAY"] != "0" : false
        # REAL_FPS overlay: the live content frame rate pill (Δ new-frame
        # counter ÷ wall clock, see #real_fps). Its OWN flag like the
        # graph/counter — the pill paints one FFI-backed number per shown
        # frame; #realfps= flips it at runtime.
        @@realfps : Bool = ENV["EGUI_REAL_FPS"]? ? ENV["EGUI_REAL_FPS"] != "0" : false
        @@ns = {} of String => Array(Int64)
        # Per-phase max over the LAST PEAK_WINDOW_S seconds: samples
        # are (stamp, ns) pairs, pruned on every record — a spike ages
        # out of the window and the max column falls back to the
        # current steady state instead of holding the process's worst
        # moment forever.
        PEAK_WINDOW_S = 10.0
        @@peaks = {} of String => Array({Time::Instant, Int64})
        @@frames = 0
        # The REAL average, over the LAST REAL_WINDOW_S seconds: Δ of
        # the C-side new-frame counter (LibEguiCr.new_frame_count —
        # frames sokol actually drew with fresh data) ÷ the wall span it
        # filled. The old loop-stamp average overcounted: the Crystal
        # side records a full frame even when R drops the packet (the
        # unfocused 1 Hz throttle) — this metric is what hit the screen.
        # Sampled from #show (the overlay/HUD repaint chain), read by
        # the table's avg line, the --logfps dump and the REAL_FPS pill.
        REAL_WINDOW_S = 5.0
        # Deque (ring buffer): push+shift on a plain Array re-resized
        # its backing store every time the sliding window's tail caught
        # up with the buffer end — periodic multi-KB reallocs, one of
        # the recurring HUD alloc-line spikes. Deque never reallocates.
        @@real_win = Deque({Time::Instant, Int64}).new

        # Cache hit/miss counters: the framework's Bench.count calls
        # (paintcache.*, fonts.layout.*, style.resolve.*, svg.raster.*,
        # …) accumulate monotonically in Egui::Bench.counters in EVERY
        # frame; the HUD shows DELTAS over a sliding window of
        # CACHE_WINDOW full frames — the current miss rate, not an
        # all-time average. A negative delta (Bench.reset from
        # PerfOverlay/Bench.run running alongside) clamps to absent.
        CACHE_WINDOW = 60 # full frames per cache-rate window
        @@cache_snap = {} of String => Int32
        @@cache_win = {} of String => Int32
        @@cache_frames = 0

        # GC attribution: frames whose span contained Boehm collections
        # (produce_frame/on_frame_inner pass the gc_no delta). A slow
        # frame in the ring is a GC pause, not layout cost — the same
        # evidence as the "GC×N" markers in the [A-frame] log lines.
        @@gc_ms = [] of Float64
        @@gc_total = 0

        # GC-бюджет (точный): bdwgc событийные колбэки — длительность
        # КАЖДОЙ STW-паузы, из них «вызовов/с» и «мс/с». Колбэк исполняется
        # ВНУТРИ коллекции: любой GC.malloc там — реэнтрантная сборка
        # (крэш), поэтому только предвыделенная Pointer-память и
        # арифметика, никаких Crystal-значений (Time.instant / boxing).
        # Биндинг — штатный LibGC (boehm.cr); прежний обработчик чейним,
        # как это делает сам Crystal под flag?(:tracing).
        # Два вида пауз: полная коллекция (START→END — stop world + mark +
        # reclaim под аллок-локом) и «честное» окно STOP_WORLD→START_WORLD,
        # в инкрементальном режиме — то, что реально замирает мир (mark
        # докрашивается порциями из malloc-пути, см. #enable_gc_incremental).
        # Внутри полной коллекции STOP-окно не считаем — его покрывает её
        # START→END (иначе двойной счёт).
        private GC_T0  = Pointer(Int64).malloc(1)
        private GC_NS  = Pointer(Int64).malloc(1) # Σ пауз, ns
        private GC_CNT = Pointer(Int64).malloc(1) # число сборок
        private GC_MAX = Pointer(Int64).malloc(1) # худшая пауза, ns (all-time)
        private GC_TS  = Pointer(LibC::Timespec).malloc(1)
        # QPC ticks/сек (win32-ветка now_ns; запрашивается один раз и
        # кэшируется — колбэк не должен аллоцировать, см. выше)
        private GC_QPF = Pointer(Int64).malloc(1)
        private GC_ON  = Pointer(Int32).malloc(1)
        private GC_STW = Pointer(Int64).malloc(1) # STOP_WORLD t0 (нс)
        private GC_FULL = Pointer(Int32).malloc(1) # 1 = внутри START..END
        @@gc_prev_event : LibGC::OnCollectionEventProc? = nil

        private def self.now_ns : Int64
          {% if flag?(:win32) %}
            # В Windows CRT нет clock_gettime — монотонные часы это QPC.
            # ticks→ns через divmod: произведение ticks·10⁹ переполнило бы
            # Int64 при большом аптайме, а остаток (rem < qpf) — не может.
            if GC_QPF.value == 0
              LibC.QueryPerformanceFrequency(GC_QPF)
            end
            LibC.QueryPerformanceCounter(out ticks)
            qpf = GC_QPF.value
            ticks.tdiv(qpf) &* 1_000_000_000 &+
              (ticks.remainder(qpf) &* 1_000_000_000) // qpf
          {% else %}
            LibC.clock_gettime(LibC::CLOCK_MONOTONIC, GC_TS)
            GC_TS.value.tv_sec.to_i64 &* 1_000_000_000 &+ GC_TS.value.tv_nsec.to_i64
          {% end %}
        end

        # Идемпотентная установка колбэка (первый полный кадр).
        private def self.install_gc_counter : Nil
          return if GC_ON.value == 1
          GC_ON.value = 1
          @@gc_prev_event = LibGC.get_on_collection_event
          LibGC.set_on_collection_event ->(event : LibGC::EventType) do
            if event.start?
              GC_T0.value = now_ns
              GC_FULL.value = 1
            elsif event.end?
              pause = now_ns - GC_T0.value
              GC_NS.value += pause
              GC_CNT.value += 1
              GC_MAX.value = pause if pause > GC_MAX.value
              GC_FULL.value = 0
            elsif event.pre_stop_world?
              GC_STW.value = now_ns
            elsif event.post_start_world?
              # Только вне полной коллекции (см. комментарий выше).
              if GC_FULL.value == 0 && GC_STW.value != 0
                pause = now_ns - GC_STW.value
                GC_NS.value += pause
                GC_CNT.value += 1
                GC_MAX.value = pause if pause > GC_MAX.value
                GC_STW.value = 0
              end
            end
            @@gc_prev_event.try(&.call(event))
          end
        end

        # Скользящее окно монотонных значений счётчиков (PEAK_WINDOW_S):
        # «вызовов/с» и «мс/с» — дельты по краям окна ÷ стены окна.
        # Deque for the same no-realloc reason as @@real_win.
        @@gc_budget = Deque({Time::Instant, Int64, Int64}).new

        # Окно аллокаций (те же CACHE_WINDOW кадров): байты, рождённые
        # кадром, — прямой корм триггера сборок bdwgc (порог N/divisor
        # считается от ПОТОКА мусора, а не от заполненности хипа; см.
        # gc_budget_line выше). GC.stats.total_bytes монотонен, дельта
        # по краям окна = аллокации окна. Показывает, ЧТО резать, чтобы
        # сборки «не были нужны»: не divisor, а ре-рендер-промахи и пр.
        @@alloc_t0_bytes = 0_u64
        @@alloc_t0 : Time::Instant? = nil
        @@alloc_kb_frame : Float64? = nil
        @@alloc_mb_s = 0.0
        # Счётчик закрытых аллокационных окон (первое пропускается —
        # boot-бурст, см. #frame_done).
        @@alloc_windows = 0

        # Строка бюджета HUD/dump: "gc 2.0/s · 41.3 ms/s (STW) · max 18 ms ·
        # heap 92 MiB · mk 3" — сколько кадрового времени в секунду съедает
        # сборщик, худшая ЕДИНИЧНАЯ пауза (all-time — отделяет «много мелких»
        # от «мало больших») и число маркер-потоков bdwgc (GC_parallel+1:
        # mk 1 = mark однопоточный — на телефонах без посторонних потоков
        # bdwgc их не поднимает вовсе, см. m2-gc.tasks.md). nil, пока данных
        # не набралось. gogc: вместо mk — «gogc» (маркер-потоков нет,
        # планировщик нарезает сам).
        def self.gc_budget_line : String?
          return nil unless @@gc_budget.size > 1
          first = @@gc_budget.first
          last = @@gc_budget.last
          wall = (last[0] - first[0]).total_seconds
          return nil if wall <= 0.0
          calls = (last[1] - first[1]).to_f64 / wall
          ms = (last[2] - first[2]).to_f64 / 1_000_000.0 / wall
          {% if flag?(:gogc) %}
            "gc %.1f/s · %.1f ms/s (STW) · max %.0f ms · heap %.0f MiB · gogc" %
              {calls, ms, GC_MAX.value / 1_000_000.0,
               GC.stats.heap_size / 1024 / 1024}
          {% else %}
            "gc %.1f/s · %.1f ms/s (STW) · max %.0f ms · heap %.0f MiB · bdwgc · mk %d" %
              {calls, ms, GC_MAX.value / 1_000_000.0,
               GC.stats.heap_size / 1024 / 1024, LibGCExtra.gc_parallel}
          {% end %}
        end

        # bdwgc-чтение поверх stdlib LibGC: число маркер-потоков bdwgc
        # (GC_parallel = маркер-потоки минус инициирующий; 0 — mark идёт
        # однопоточно, телефонный диагноз).
        private lib LibGCExtra
          fun gc_parallel = GC_get_parallel : Int32
        end

        private def self.record_peak(name : String, v : Int64) : Nil
          now = Time.instant
          a = (@@peaks[name] ||= [] of {Time::Instant, Int64})
          a << {now, v}
          while (now - a.first[0]).total_seconds > PEAK_WINDOW_S
            a.shift
          end
        end

        # The window's max — nil when nothing was sampled in it yet
        # (the caller falls back to the HISTORY ring's own max).
        private def self.peak(name : String) : Int64?
          a = @@peaks[name]?
          return nil if a.nil? || a.empty?
          # без a.map (m2-gc: HUD без мусора) — ручной максимум
          max = a.unsafe_fetch(0)[1]
          i = 1
          n = a.size
          while i < n
            v = a.unsafe_fetch(i)[1]
            max = v if v > max
            i += 1
          end
          max
        end

        def self.on? : Bool
          @@on
        end

        # Runtime toggle of THIS HUD (the counter level): flips @@on,
        # resets history so p50/p95/max start clean. Pure Crystal — the
        # sokol side (the bar graph) is NOT touched, it has its own flag
        # (#graph=). Runs on the A thread, the same one the spans and
        # #show read @@on on — safe mid-frame. #full= upgrades the
        # counter to the phase table.
        def self.on=(on : Bool) : Bool
          return @@on if on == @@on
          @@on = on
          @@ns.clear
          @@peaks.clear
          @@frames = 0
          @@real_win.clear
          @@cache_snap.clear
          @@cache_win.clear
          @@cache_frames = 0
          @@gc_ms.clear
          @@gc_budget.clear
          @@on
        end

        # Phase table vs the compact counter. Turning it on implies the
        # HUD itself (@@on); turning it off keeps @@on as-is — the
        # caller decides whether the counter stays (quick-sync restores
        # it to its settings preference).
        def self.full=(full : Bool) : Bool
          @@on = true if full
          @@full = full
        end

        def self.full? : Bool
          @@full
        end

        # F10 — the framework-standard runtime toggle of this HUD, next
        # to F11/F12 (state inspector / inspector): off → the full phase
        # table (the same level EGUI_BENCH= boots with), on (no matter
        # how it got turned on — the hotkey, the env, or an app's
        # runtime #full=/#on=) → off. Consumed by run_update BEFORE
        # app.update, so app-level key bindings never see F10: every
        # sokol app gets the hotkey by default, nothing to wire.
        def self.toggle_key(ctx : Context) : Nil
          return unless ctx.input.consume_key(KeyCode::F10)
          if @@on
            self.full = false
            self.on = false # also resets the history rings
          else
            @@ns.clear
            @@peaks.clear
            @@frames = 0
            @@real_win.clear
            @@cache_snap.clear
            @@cache_win.clear
            @@cache_frames = 0
            @@gc_ms.clear
            @@gc_budget.clear
            self.full = true
            # The HUD paints from recorded frames (show's @@frames > 0
            # guard) — kick one so an idle app shows it immediately;
            # #show then keeps the chain going.
            ctx.request_repaint
          end
        end

        # The sokol-side bar graph: forwards to the shim (the render
        # thread applies the request at its next tick boundary, never
        # mid-pass, and resets the bar history there) — its own flag,
        # independent of @@on.
        def self.graph=(graph : Bool) : Bool
          LibEguiCr.bench_set(graph ? 1 : 0)
          @@graph = graph
        end

        def self.graph? : Bool
          @@graph
        end

        # FRAME_OVERLAY's runtime switch (an app settings toggle; the
        # env boots the default, this overrides it either way). Pure
        # Crystal — one flag, nothing to reset: the pill holds no
        # history.
        def self.overlay=(overlay : Bool) : Bool
          @@overlay = overlay
        end

        def self.overlay? : Bool
          @@overlay
        end

        # REAL_FPS overlay's runtime switch (the env boots the default,
        # this overrides it either way). Pure Crystal — the pill reads
        # the shared #real_fps window, nothing to reset on flip.
        def self.realfps=(on : Bool) : Bool
          @@realfps = on
        end

        def self.realfps? : Bool
          @@realfps
        end

        # Record one phase sample, t0 → now (a no-op when off — the
        # spans in the loop still run their two clock reads).
        def self.span(name : String, t0 : Time::Instant) : Nil
          return unless @@on
          a = (@@ns[name] ||= [] of Int64)
          v = (Time.instant - t0).total_nanoseconds.to_i64
          a << v
          a.shift if a.size > HISTORY
          record_peak(name, v)
        end

        # EGUI_ALLOC_DEBUG=1 (m2-gc): пословная атрибуция аллокаций
        # РЕАЛЬНОЙ прод-петли — дельты GC.stats.total_bytes по фазам
        # (харнесс alloc_bench не зовёт paint/инпут-машинерию, а
        # живые приложения показывали 300+ КБ/кадр, которых харнесс не
        # видел). Печать в STDERR (десктоп) / logcat (Android), только
        # ненулевые дельты.
        ALLOC_DEBUG = ENV["EGUI_ALLOC_DEBUG"]? == "1"

        def self.alloc_mark : UInt64
          ALLOC_DEBUG ? GC.stats.total_bytes : 0_u64
        end

        def self.alloc_report(tag : String, b0 : UInt64) : Nil
          return unless ALLOC_DEBUG
          d = GC.stats.total_bytes - b0
          STDERR.printf("[allocdbg] %-10s +%8.1f KiB\n",
            tag, d.to_f64 / 1024.0) if d > 0
        end

        # End-of-full-frame bookkeeping (command count rides the same
        # rings as a "phase"). `frame_ns` (the loop's bt0→now span,
        # always measured) feeds the --logfps all-time stats when that
        # flag is on — one class-var read and a handful of adds when
        # it's not.
        def self.frame_done(commands : Int32, frame_ns : Int64? = nil,
                            gc_hits : Int32 = 0) : Nil
          install_gc_counter
          if gc_hits > 0
            ms_v = (frame_ns || 0_i64) / 1_000_000.0
            @@gc_ms << ms_v
            @@gc_ms.shift if @@gc_ms.size > HISTORY
            @@gc_total += gc_hits
          end
          if @@on
            # Окно бюджета (см. gc_budget_line): дельты монотонных
            # счётчиков по краям окна ÷ стены окна.
            now = Time.instant
            @@gc_budget << {now, GC_CNT.value, GC_NS.value}
            while (now - @@gc_budget.first[0]).total_seconds > PEAK_WINDOW_S
              @@gc_budget.shift
            end
          end
          record_frame(frame_ns) if frame_ns
          return unless @@on
          a = (@@ns["cmds"] ||= [] of Int64)
          a << commands
          a.shift if a.size > HISTORY
          record_peak("cmds", commands.to_i64)
          @@frames &+= 1
          # (The real-average bookkeeping moved to #show: it samples the
          # C-side new-frame counter, not the loop's own stamps.)
          # Cache-rate window (see CACHE_WINDOW): snapshot the
          # monotonic counters once per window, keep the deltas.
          @@cache_frames += 1
          if @@cache_frames >= CACHE_WINDOW
            c = Egui::Bench.counters
            win = {} of String => Int32
            c.each do |k, v|
              d = v - (@@cache_snap[k]? || 0)
              win[k] = d if d > 0
            end
            @@cache_win = win
            @@cache_snap = c.dup
            @@cache_win_ver &+= 1  # флип окна → cache_rows пересоберётся
            # Аллокационное окно (см. @@alloc_kb_frame): те же
            # CACHE_WINDOW кадров, дельта total_bytes → KB/кадр и МБ/с.
            # ПЕРВОЕ окно не семплится (m2-gc): boot-бурст — загрузка
            # шрифтов/фейсов/атласа/HUD-стека, ~26 МиБ на старте —
            # размазывался на 60 кадров и HUD показывал «400-500
            # KB/frame» в первые секунды, хотя steady-кадр ~25-40 КиБ
            # (html_gallery; пользовательский репорт). Окно стартует
            # со ВТОРОЙ границы — к ней boot уже утих.
            tb = GC.stats.total_bytes
            anow = Time.instant
            t0 = @@alloc_t0
            @@alloc_windows &+= 1
            if @@alloc_windows > 1 && t0.is_a?(Time::Instant) &&
               tb >= @@alloc_t0_bytes
              d = (tb - @@alloc_t0_bytes).to_f64
              @@alloc_kb_frame = d / CACHE_WINDOW / 1024.0
              secs = (anow - t0).total_seconds
              @@alloc_mb_s = secs > 0.0 ? d / (1024.0 * 1024.0) / secs : 0.0
            end
            @@alloc_t0_bytes = tb
            @@alloc_t0 = anow
            @@cache_frames = 0
          end
        end

        # Pair the window's *.hit / *.miss counter deltas into
        # per-cache rows (base, hits, misses), noisiest (most misses)
        # first. Мемоизировано между флипами окна (m2-gc: HUD без
        # мусора — раньше сортировка+массивы собирались КАЖДЫЙ кадр,
        # хотя данные меняются раз в CACHE_WINDOW).
        @@cache_win_ver = 0_i64
        @@cache_rows_at = -1_i64
        @@cache_rows_v = [] of {String, Int32, Int32}

        private def self.cache_rows : Array({String, Int32, Int32})
          if @@cache_rows_at != @@cache_win_ver
            @@cache_rows_at = @@cache_win_ver
            rows = @@cache_rows_v
            rows.clear
            @@cache_win.each do |k, v|
              next unless k.ends_with?(".hit")
              base = k[0...-4]
              rows << {base, v, @@cache_win[base + ".miss"]? || 0}
            end
            @@cache_win.each do |k, v|
              next unless k.ends_with?(".miss")
              base = k[0...-5]
              next if rows.any? { |(b, _, _)| b == base }
              rows << {base, 0, v}
            end
            rows.sort_by! { |(_, _, m)| -m }
          end
          @@cache_rows_v
        end

        # --logfps: the ALWAYS-ON half of the HUD's data (see cli.cr).
        # While EGUI_BENCH paints an overlay (and forces repaints, so
        # its own 0.3ms dev cost sits inside the number it displays),
        # --logfps collects silently: the frame span each full frame
        # feeds all-time best/worst/p50/p95/mean + produced fps, and
        # #write_report drops/refreshes the report file — by default
        # `.<program>_fps` in the working directory, rewritten every
        # second while the app runs (so `timeout 3s ./app --logfps`
        # leaves data behind even when the process is killed) and once
        # more at exit. No HUD, no request_repaint — the measurement
        # does not perturb the app (an idle on-demand app will simply
        # produce few samples; pair with EGUI_BENCH when you want
        # frames flooding in).
        @@logfps = false
        @@logfps_path : String? = nil
        @@ft_count = 0_u64
        @@ft_sum_ns = 0_u64
        @@ft_min_ns = UInt64::MAX
        @@ft_max_ns = 0_u64
        @@ft_t0 : Time::Instant? = nil
        @@ft_t1 : Time::Instant? = nil
        @@ft_flushed : Time::Instant? = nil
        # 8 buckets per octave of microseconds (bit_length + the three
        # bits under the leading one): ~9% resolution, 256 slots cover
        # 1µs…16ms and beyond — an O(1) insert and all-time percentiles
        # without storing per-frame samples (a 60fps hour-long session
        # would be 216k of them).
        FT_HIST    = 256
        FT_FLUSH_S = 1.0
        @@ft_hist = Array(Int32).new(FT_HIST, 0)

        def self.logfps? : Bool
          @@logfps
        end

        # Turn the collection on (idempotent) and arm the exit write.
        # `path` = the explicit report file; nil picks the default
        # `.<program>_fps` dotfile. Called from Sokol#run's CLI/env
        # wiring.
        #
        # ВРЕМЕННО выключен целиком: #write_report переписывает файл
        # каждые FT_FLUSH_S (1.0 c) прямо на кадровом потоке
        # (record_frame) — String.build + Slice + File.write + rename
        # дают ритмичный спайк ~раз в секунду (на Android FS это >10 мс),
        # читаемый в бенче как GC-глюк. Вернуть, когда флаж переедет с
        # кадрового потока (фоновый fiber + channel).
        def self.logfps_enable(path : String? = nil) : Nil
          return
          return if @@logfps
          @@logfps = true
          @@logfps_path = path
          # GPU timer query around every pass (GL builds; no-op where
          # the backend has no timer queries — the report then has no
          # gpu line). Silent: no overlay, no per-tick graph.
          LibEguiCr.bench_sample(1)
          at_exit { FrameBench.write_report }
        end

        # One full frame observed (the loop's "frame" span, ns).
        private def self.record_frame(ns : Int64) : Nil
          return unless @@logfps
          now = Time.instant
          @@ft_t0 ||= now
          @@ft_t1 = now
          # Clamp into the histogram's range, then split into
          # octave×8 buckets (see FT_HIST).
          us = (ns // 1000).clamp(1_i64, 1_i64 << 28)
          e = us.bit_length - 1
          f = e >= 3 ? ((us >> (e - 3)) & 7) : ((us << (3 - e)) & 7)
          b = e * 8 + f
          @@ft_hist[b] += 1 if b < FT_HIST
          v = ns.to_u64
          @@ft_count += 1
          @@ft_sum_ns += v
          @@ft_min_ns = v if v < @@ft_min_ns
          @@ft_max_ns = v if v > @@ft_max_ns
          # Refresh the report ~1Hz: a `timeout Ns` kill still leaves
          # the stats collected so far in the file.
          if (last = @@ft_flushed).nil? ||
             (now - last).total_seconds >= FT_FLUSH_S
            @@ft_flushed = now
            write_report
          end
        end

        # Percentile from the histogram (bucket midpoint) — good to
        # the bucket width, which is what "all-time p95" needs.
        private def self.ft_percentile(q : Float64) : Float64
          return 0.0 if @@ft_count.zero?
          target = q * @@ft_count
          acc = 0_u64
          @@ft_hist.each_with_index do |count, b|
            next if count.zero?
            acc += count
            if acc >= target
              e = b // 8
              f = (b % 8).to_f64
              mid_us = (1_i64 << e).to_f64 * (1.0 + (2.0 * f + 1.0) / 16.0)
              return mid_us * 1000.0
            end
          end
          0.0
        end

        # The --logfps report: all-time frame stats (+ the last
        # 240-frame phase table when the HUD collected anything), to
        # the explicit path or `.<program>_fps` in the working
        # directory. Written via .tmp + rename so a concurrent reader
        # never sees a half file.
        def self.write_report : Nil
          return unless @@logfps && @@ft_count > 0
          path = @@logfps_path || begin
            exe = File.basename(Process.executable_path || "app")
            ".#{exe}_fps"
          end
          t0 = @@ft_t0.not_nil!
          t1 = @@ft_t1.not_nil!
          wall = (t1 - t0).total_seconds
          tmp = "#{path}.tmp"
          File.write(tmp, String.build { |io|
            io << "egui.cr --logfps — frame-time report\n"
            io << "  app: " << (Sokol.app.try(&.class.name) || "?") << '\n'
            io << "  frames " << @@ft_count
            io << " over #{"%.1f" % wall}s"
            io << " → #{"%.1f" % (@@ft_count / {wall, 1e-9}.max)} fps produced\n"
            io << "  frame ms: best #{"%.2f" % (@@ft_min_ns / 1_000_000.0)}"
            io << " · p50 #{"%.2f" % (ft_percentile(0.50) / 1_000_000.0)}"
            io << " · p95 #{"%.2f" % (ft_percentile(0.95) / 1_000_000.0)}"
            io << " · worst #{"%.2f" % (@@ft_max_ns / 1_000_000.0)}"
            io << " · mean #{"%.2f" % (@@ft_sum_ns.to_f64 / @@ft_count / 1_000_000.0)}\n"
            io << "  (full frames only — idle replay frames are free)\n"
            # GPU frame time (GL timer query, C side — the bench
            # graph's purple bar as text; samples where the query
            # retired, zeros = unsupported/gaps).
            buf = Slice(Float64).new(240)
            if (n = LibEguiCr.bench_gpu(buf, buf.size)) > 0
              vals = buf[0, n].select { |v| v > 0.0 }
              unless vals.empty?
                vals.sort!
                gpu_p50 = vals[vals.size // 2] * 1000.0
                gpu_p95 = vals[(vals.size * 0.95).to_i.clamp(0, vals.size - 1)] * 1000.0
                gpu_max = vals.last * 1000.0
                gpu_mean = vals.sum / vals.size * 1000.0
                io << "  gpu frame ms: p50 #{"%.2f" % gpu_p50}" \
                      " · p95 #{"%.2f" % gpu_p95}" \
                      " · worst #{"%.2f" % gpu_max}" \
                      " · mean #{"%.2f" % gpu_mean}" \
                      " (#{vals.size} samples, GL timer query)\n"
              end
            end
            # Where inside the frame it went, when the HUD was on too.
            dump(io) if @@on && !@@ns.empty?
          })
          File.rename(tmp, path)
        rescue err
          STDERR.puts "--logfps: report failed: #{err}"
        end

        # Сортировка процентилей без аллокаций (m2-gc: HUD не должен
        # мусорить сам — «alloc» в HUD и поймал это): раньше a.sort
        # копировал 240-элементное кольцо ДВАЖДЫ на строку таблицы
        # (p50+p95 × 7 строк ≈ 27 КБ/кадр только копиями).
        @@pct_buf = [] of Int64

        private def self.pct(a : Array(Int64), q : Float64) : Float64
          return 0.0 if a.empty?
          buf = @@pct_buf
          buf.clear
          buf.concat(a)
          buf.sort!
          buf[(q * (buf.size - 1)).to_i.clamp(0, buf.size - 1)].to_f64
        end

        # The HUD's own measure stack (the CRYSTAL side — right-column
        # alignment etc.): the same Noto face the backend bakes, so the
        # measure matches the draw. Under EGUI_NOFONTS the app serves
        # the NOOP renderer, but a bench HUD that cannot render its own
        # numbers is useless — Context#with_fonts serves this stack
        # inside the HUD paint, and the reserved family routes the draw
        # to Sokol#bench_hud_stack. Built lazily once; nil = the
        # bundled face is missing (degrade to whatever is installed).
        @@hud_fonts : Egui::Fonts? = nil

        private def self.hud_fonts : Egui::Fonts?
          @@hud_fonts ||= Egui::Driver::CrystalFonts.from_system([FONT_PATH])
        end

        # Paint the HUD, top-left (below the client-side caption when
        # chrome is active; inside the safe area on Android/iOS). Painter-
        # only — no layout participation, same trick as WindowFrame's
        # outline/buttons. @@full picks the form: the phase table or the
        # counter pill.
        def self.show(ctx : Context) : Nil
          # DEBUG MODE badge — BEFORE the early return: unlike the bench
          # HUD (opt-in), it is unconditional in every debug-built app
          # and every frame; a --release build compiles the call away.
          {% unless flag?(:release) %}
            show_debug_badge(ctx)
          {% end %}
          hud = @@on && @@frames > 0
          return unless hud || @@overlay || @@realfps
          # Keep full frames coming while an overlay is up — an idle
          # on-demand app would freeze the numbers at the frame that
          # enabled it (same contract as PerfOverlay.frame).
          ctx.request_repaint
          # Sample the real-FPS window FIRST — every metric below reads
          # it (the table's avg line, the REAL_FPS pill).
          real_fps_sample
          painter = ctx.painter
          saved_family = painter.text_family
          painter.text_family = FONT_FAMILY
          begin
            if Egui::NoopFonts.selected? && (hf = hud_fonts)
              ctx.with_fonts(hf) do
                hud ? (@@full ? show_table(ctx) : show_fps(ctx)) : nil
                show_frame_count(ctx) if @@overlay
                show_real_fps(ctx) if @@realfps
              end
            else
              hud ? (@@full ? show_table(ctx) : show_fps(ctx)) : nil
              show_frame_count(ctx) if @@overlay
              show_real_fps(ctx) if @@realfps
            end
          ensure
            painter.text_family = saved_family
          end
        end

        # FRAME_OVERLAY: the large frame-counter pill, big enough to read in
        # a screen recording played back frame by frame. The BIG number is
        # the new-frame count (#new_frame_count — frames sokol drew with
        # fresh data: a new packet from the app, not the same-content
        # buffer-refresh/cadence replays), with the compositor-present
        # count (#frame_count) as a small line underneath: the big number
        # is the content frame rate, the small one the present/tick rate.
        # Space-grouped ("999 999"). Painted top-left like the other
        # overlays, above everything (POPUP_LAYER_Z − 1); the FFI reads
        # are trivial global fetches on the C side.
        FRAME_PT = 64.0 # counter font size — video-recording grade
        FRAME_SUB_PT = 18.0 # the presented-count line under it

        private def self.show_frame_count(ctx : Context) : Nil
          screen = ctx.input.screen_rect
          painter = ctx.painter
          painter.layer = POPUP_LAYER_Z - 1
          painter.clip = screen
          frames = group_digits(LibEguiCr.new_frame_count)
          sub = "presented #{group_digits(LibEguiCr.frame_count)}"
          w = {hud_width(ctx, frames, FRAME_PT),
               hud_width(ctx, sub, FRAME_SUB_PT)}.max
          insets = ctx.safe_area
          x0 = screen.min.x + 8.0 + insets.left
          y0 = screen.min.y + (Sokol.chrome_active? ? 44.0 : 8.0 + insets.top)
          pad_x = 20.0
          pad_y = 14.0
          pill_h = pad_y + FRAME_PT + 6.0 + FRAME_SUB_PT + pad_y
          painter.rect(Rect.from_min_size(Pos2.new(x0, y0),
            Vec2.new(w + pad_x * 2, pill_h)), 10.0,
            Color32.rgba(16, 16, 24, 208), Color32.rgba(90, 90, 110, 255), 1.0)
          painter.text(Pos2.new(x0 + pad_x, y0 + pad_y + FRAME_PT * 0.8),
            frames, FRAME_PT, Color32.rgba(120, 220, 160, 255), bold: true)
          painter.text(Pos2.new(x0 + pad_x, y0 + pad_y + FRAME_PT + 6.0 + FRAME_SUB_PT * 0.8),
            sub, FRAME_SUB_PT, Color32.rgba(150, 150, 165, 255))
        end

        # REAL_FPS — the live content frame rate pill: Δ of the C-side
        # new-frame counter ÷ wall clock over REAL_WINDOW_S (see
        # #real_fps). Blue to tell it from the CPU estimate (white,
        # show_fps) and the frame counter (green). Drawn under the
        # FRAME_OVERLAY pill when both are up, alone at its anchor
        # otherwise.
        REAL_PT = 26.0

        private def self.show_real_fps(ctx : Context) : Nil
          screen = ctx.input.screen_rect
          painter = ctx.painter
          painter.layer = POPUP_LAYER_Z - 1
          painter.clip = screen
          fps = real_fps
          text = fps ? "#{fps.round(1)} real fps" : "… real fps"
          w = hud_width(ctx, text, REAL_PT)
          insets = ctx.safe_area
          x0 = screen.min.x + 8.0 + insets.left
          y0 = screen.min.y + (Sokol.chrome_active? ? 44.0 : 8.0 + insets.top)
          # Under the frame pill: its height (pad 14 + 64 + 6 + 18 +
          # pad 14) plus a 6 gap — see show_frame_count.
          y0 += 122.0 if @@overlay
          pad_x = 16.0
          pad_y = 10.0
          painter.rect(Rect.from_min_size(Pos2.new(x0, y0),
            Vec2.new(w + pad_x * 2, REAL_PT + pad_y * 2)), 8.0,
            Color32.rgba(16, 16, 24, 208), Color32.rgba(90, 90, 110, 255), 1.0)
          painter.text(Pos2.new(x0 + pad_x, y0 + pad_y + REAL_PT * 0.8),
            text, REAL_PT, Color32.rgba(90, 200, 250, 255), bold: true)
        end

        # DEBUG MODE badge — the compile-time build marker: every app
        # built WITHOUT --release wears a small amber pill in the
        # TOP-CENTER, always, in every frame. The debug binary
        # looks and quacks like the release one on the phone, but is
        # a different animal (unoptimized codegen: numeric loops run
        # 10-20× slower, an APK deployed from builds/ by `octo deploy
        # --now` carries no visible sign) — the badge is that sign.
        # Release builds compile the call out (see #show). Amber to
        # tell it from the HUD pills (all top-left): blue real-fps,
        # green frame counter, white CPU estimate. The pill's black
        # fill is translucent so whatever it floats over (app
        # captions, menus) stays readable through it.
        DEBUG_PT = 15.0

        private def self.show_debug_badge(ctx : Context) : Nil
          screen = ctx.input.screen_rect
          painter = ctx.painter
          painter.layer = POPUP_LAYER_Z - 1
          painter.clip = screen
          text = "DEBUG MODE"
          w = hud_width(ctx, text, DEBUG_PT)
          insets = ctx.safe_area
          # top-center — same chrome/safe-area insets as the HUD pills'
          # top-left anchor, but horizontally centered on the screen so
          # it never sits on the HUD pills (top-left) or app controls
          # (top-right corners).
          y0 = screen.min.y + (Sokol.chrome_active? ? 44.0 : 8.0 + insets.top)
          pad_x = 10.0
          pad_y = 6.0
          pill_h = DEBUG_PT + pad_y * 2
          # TextCmd#pos.y is the em-box CENTER, not a baseline — paint_text
          # derives the baseline as pos.y + (asc+desc)/2 (desc NEGATIVE).
          # The big HUD pills' "PT * 0.8" anchor assumes baseline
          # semantics and sits an all-caps line LOW; anchor by ink
          # instead: center the CAP band (≈0.72em, an all-caps string
          # has no descenders) on the pill — baseline = pill center +
          # cap/2, then back up the em-center by (asc+desc)/2 (the same
          # expression paint_text uses; real face metrics via
          # Fonts#metrics_at).
          asc, desc = ctx.fonts.metrics_at(DEBUG_PT)
          baseline = y0 + pill_h / 2.0 + DEBUG_PT * 0.36
          yc = baseline - (asc + desc) / 2.0
          # #show sets the bench font family around the HUD pills; the
          # badge runs before that switch — render with whatever the
          # app's default stack is (measure and paint use the same
          # ctx.fonts, so the box fits the text either way).
          saved_family = painter.text_family
          painter.text_family = nil
          begin
            pill_w = w + pad_x * 2
            x0 = screen.min.x + (screen.width - pill_w) / 2.0
            pill = Rect.from_min_size(Pos2.new(x0, y0), Vec2.new(pill_w, pill_h))
            # Fill and stroke as SEPARATE commands. A fill+stroke rect
            # decomposes via .border_overlay_layers into an opaque
            # border plate UNDER the inset background — a translucent
            # fill would composite over that plate and the pill would
            # read as solid (measured: fill 0,0,0,128 over the 90,90,
            # 110 plate = 45,45,55, fully opaque). A fill-only rect
            # blends with the app content below; the stroke rides its
            # own stroke-only rect (a thin ring, no plate) on top.
            painter.rect(pill, 6.0, fill: Color32.rgba(0, 0, 0, 128))
            painter.rect(pill, 6.0,
              stroke_color: Color32.rgba(90, 90, 110, 255), stroke_width: 1.0)
            painter.text(Pos2.new(x0 + pad_x, yc),
              text, DEBUG_PT, Color32.rgba(255, 170, 30, 255), bold: true)
          ensure
            painter.text_family = saved_family
          end
        end

        # "999 999" — a space every three digits, left to right.
        private def self.group_digits(n : Int64) : String
          n.to_s.gsub(/(\d)(?=(\d{3})+$)/, "\\1 ")
        end

        # The counter pill — the level the runtime #on= toggle shows
        # (quick-sync's «show fps»): the REAL EGUI_BENCH counter, the
        # table's "≈ N fps CPU" line alone (1000 / p50 frame ms, same
        # number the full table's header shows), plus the ms it comes
        # from. Same @@ns rings as the table — no separate metric.
        private def self.show_fps(ctx : Context) : Nil
          screen = ctx.input.screen_rect
          painter = ctx.painter
          frame_ms = ms(@@ns["frame"]?, 0.5)
          fps = 1000.0 / [frame_ms, 0.001].max
          text = "≈ #{fps.round.to_i} fps CPU · #{frame_ms.round(1)} ms"
          w = hud_width(ctx, text, PT)
          # The same top-left anchor as the table: the raw canvas starts
          # at the glass, the pill adds the safe-area / chrome insets
          # itself (see show_table).
          insets = ctx.safe_area
          x0 = screen.min.x + 8.0 + insets.left
          y0 = screen.min.y + (Sokol.chrome_active? ? 44.0 : 8.0 + insets.top)
          painter.layer = POPUP_LAYER_Z - 1
          painter.clip = screen
          painter.rect(Rect.from_min_size(Pos2.new(x0, y0),
            Vec2.new(w + 16.0, LINE + 10.0)), 6.0,
            Color32.rgba(16, 16, 24, 208), Color32.rgba(90, 90, 110, 255), 1.0)
          painter.text(Pos2.new(x0 + 8.0, y0 + 5.0 + LINE / 2), text, PT,
            Color32.rgba(235, 235, 245, 255))
        end

        # Zero-allocation HUD line (m2-gc): a String of fixed capacity
        # whose BYTES are rewritten in place (LibC.snprintf onto
        # .to_unsafe — Crystal Strings are immutable by convention, but
        # the memory is ours and the length is constant). The tail
        # pads with spaces (a NUL would render .notdef). Identity is
        # stable frame to frame → measure/paint caches key-hit; the
        # numbers update only at the table's TABLE_HZ tick, and even
        # that allocates nothing — snprintf writes straight into the
        # buffer. The live per-frame sprintf rows (alloc, gc budget,
        # real fps — each a fresh interpolated String every frame, the
        # HUD's own alloc-row feed) ride the same lines.
        class FmtLine
          getter str : String
          getter ptr : UInt8*
          getter cap : Int32
          @len = 0

          def initialize(@cap : Int32)
            # Two traps of mutating a Crystal String's bytes in place,
            # both hit by this class:
            #
            # 1. " " * cap caches the char count at creation (@length =
            #    cap); " " * cap vs String.build was the first .notdef
            #    round — String.build leaves @length lazy, which only
            #    DELAYED the poisoning (see 2).
            #
            # 2. String#size caches its result in @length ONCE, and
            #    String#each_char takes the single-byte fast path when
            #    bytesize == size — yielding U+FFFD per non-ASCII BYTE.
            #    The HUD paints a line every frame but writes it only
            #    at the 6 Hz tick: a frame can shape the still-unwritten
            #    buffer (e.g. the gc line once @@gc_budget fills mid-
            #    window), caching @length = cap, and every later '·'
            #    renders as a PAIR of ⍰ diamonds (bytes valid, decoder
            #    byte-wise — the "encoding mismatch" that wasn't one).
            #
            # The seed '·' at the tail: one multi-byte char makes
            # @length ≠ bytesize no matter when the first .size lands,
            # so the single-byte fast path is unreachable for this
            # string's whole life. The first pad overwrites the seed
            # along with the rest of the tail.
            @str = String.build { |io|
              (cap - 2).times { io << ' ' }
              io << '·'
            }
            @ptr = @str.to_unsafe
            @sig = ""
          end

          # The significant bytes (0...@len — the written prefix, no
          # tail padding) as a plain String, REBUILT ONLY IN #pad (the
          # 6 Hz tick): right-edge alignment measures THIS, never #str —
          # the padding spaces are real advances (~3 pt each at 11 pt),
          # so measuring #str shifted every right-aligned line left by
          # its padding width. Between ticks the same object rides the
          # measure cache; the copy per tick is a few dozen bytes.
          getter sig : String

          # Pad the tail after a snprintf return value (spaces, not
          # NULs — a NUL byte draws .notdef). n is the WOULD-BE
          # length: when the format ran past cap (the gc line's
          # numbers regularly did), snprintf truncated to cap-1
          # bytes and dropped its NUL exactly at byte cap-1 — where
          # the old clamp(0, cap) fill never reached, so the NUL
          # stayed and rendered .notdef. Fill from min(n, cap-1) so
          # the terminator is always overwritten. A byte loop: cap
          # is a few dozen bytes, at a 6 Hz tick.
          def pad(n : Int32) : Nil
            sp = ' '.ord.to_u8!
            i = n.clamp(0, cap - 1)
            @len = i
            while i < cap
              @ptr[i] = sp
              i += 1
            end
            sanitize_utf8
            @sig = String.new(Slice.new(@ptr, @len))
          end

          # Significant bytes after the last #pad (0 = the line was
          # never written / cleared — the caller's "show this row"
          # gate, see the HUD table's tbl_* lines).
          def empty? : Bool
            @len.zero?
          end

          # The same truncation can cut a multi-byte UTF-8 char
          # ('·', '—') in half — snprintf counts bytes, not chars —
          # and an orphaned lead byte (or a stray continuation)
          # renders .notdef too. Blank any invalid sequence back to
          # spaces. Whole-buffer walk: cap is a few dozen bytes at
          # the 6 Hz tick, and everything before the cut was written
          # whole, so this only ever fires on the tail.
          private def sanitize_utf8 : Nil
            sp = ' '.ord.to_u8!
            i = 0
            while i < cap
              b = @ptr[i]
              if b < 0x80
                i += 1
                next
              end
              len = case b
                    when 0xC2..0xDF then 2
                    when 0xE0..0xEF then 3
                    else                 0
                    end
              ok = len > 0 && i + len <= cap
              k = i + 1
              while ok && k < i + len
                ok = (@ptr[k] & 0xC0) == 0x80
                k += 1
              end
              if ok
                i += len
              else
                @ptr[i] = sp
                i += 1
              end
            end
          end
        end

        # Пересборка строк таблицы HUD — раз в TABLE_HZ кадров (~10 Гц
        # при 60 fps, m2-gc): между пересборками контент тех же строк
        # → layout/measure-кэши хитятся, живые числа не перешейпливаются
        # каждый кадр (M2-T4 «HUD сам капает стрингами» — на телефоне
        # это была измеримая доля alloc-строки). Диагностике 10 Гц
        # достаточно; fps-пилюля и кадровые оверлеи остаются живыми.
        TABLE_HZ = 6
        # Static header of the caches section (zero-alloc floor): the
        # `"... #{CACHE_WINDOW} ..."` interpolation was re-evaluated on
        # every frame the section rendered.
        CACHES_HEADER = "caches — last #{CACHE_WINDOW} frames"
        # Live lines as FmtLines (zero-alloc, see FmtLine): the
        # formatting moved into #refresh_table_strings — the 6 Hz tick.
        @@alloc_line = FmtLine.new(256)
        # 112: the realistic worst case ("gc 999.9/s · 999.9 ms/s (STW)
        # · max 999 ms · heap 99999 MiB · GC: bdwgc · mk 99") is ~80
        # bytes — 72 (размер под старый "mk N"-хвост без префикса GC)
        # переполнялся snprintf'ом с версионным суффиксом: pad писал
        # терминатор за границей и рендер строки разваливался
        # (chat100k: глифы строки в кучу на ОБОИХ сборщиках).
        @@gc_line = FmtLine.new(512)
        # gogc: вторая половина gc-строки (max/heap) — строка целиком
        # не помещается в панель HUD одним рядом
        @@gc_line2 = FmtLine.new(256)
        @@fps_line = FmtLine.new(256)
        @@tbl_at = -1
        # The WHOLE table is FmtLines (zero-alloc refresh): the "%6.2f"
        # cells used to be fresh sprintf Strings at every TABLE_HZ tick
        # (~5-6 KB of garbage per tick — the HUD feeding its own alloc
        # line). Now the bytes are overwritten in place; between ticks
        # the content (and its hash) is stable, so the measure/paint
        # caches key-hit, and a tick only re-shapes the cells that
        # actually changed. 7 phase rows x 4 numeric columns; the name
        # column is the row tuple's own String literals (constants).
        CELL_CAP = 8 # "%6.2f" plus headroom
        @@cells = Array(FmtLine).new(7 * 4) { FmtLine.new(CELL_CAP) }
        @@tbl_fps = FmtLine.new(24)
        # "paint cmds/frame mean 999 · max 999" — 38 bytes worst case
        @@tbl_cmds = FmtLine.new(256)
        # "×999 · last 999.9 ms · max 999.9 ms (of 240)" — 47 bytes
        @@tbl_gc = FmtLine.new(256)
        # Cache rows: the base label is the memoized cache_rows string
        # (stable for the whole CACHE_WINDOW), the text is one cell per
        # row, preallocated — see @@cells.
        CACHE_CELLS = 6
        @@cache_cells = Array(FmtLine).new(CACHE_CELLS) { FmtLine.new(24) }
        @@tbl_caches = [] of {String, FmtLine, Bool} # base, ячейка, hot

        private def self.refresh_table_strings(rows : Tuple) : Nil
          @@tbl_at = @@frames // TABLE_HZ
          # Everything below formats via LibC.snprintf into the FmtLine
          # buffers — no String objects born on the tick (see the
          # @@cells comment).
          n = LibC.snprintf(@@tbl_fps.ptr, @@tbl_fps.cap,
            "≈ %d fps CPU".to_unsafe,
            (1000.0 / [ms(@@ns["frame"]?, 0.5), 0.001].max).round.to_i)
          @@tbl_fps.pad(n)
          cells = @@cells
          rows.each_with_index do |name, r|
            a = @@ns[name]?
            base = r * 4
            if a && !a.empty?
              n0 = LibC.snprintf(cells[base].ptr, cells[base].cap,
                "%6.2f".to_unsafe, a.last / 1_000_000.0)
              cells[base].pad(n0)
              n1 = LibC.snprintf(cells[base + 1].ptr, cells[base + 1].cap,
                "%6.2f".to_unsafe, pct(a, 0.5) / 1_000_000.0)
              cells[base + 1].pad(n1)
              n2 = LibC.snprintf(cells[base + 2].ptr, cells[base + 2].cap,
                "%6.2f".to_unsafe, pct(a, 0.95) / 1_000_000.0)
              cells[base + 2].pad(n2)
              n3 = LibC.snprintf(cells[base + 3].ptr, cells[base + 3].cap,
                "%6.2f".to_unsafe, (peak(name) || a.max) / 1_000_000.0)
              cells[base + 3].pad(n3)
            else
              k = 0
              while k < 4
                cells[base + k].pad(0)
                k += 1
              end
            end
          end
          if (cmds = @@ns["cmds"]?) && !cmds.empty?
            n = LibC.snprintf(@@tbl_cmds.ptr, @@tbl_cmds.cap,
              "paint cmds/frame mean %d · max %d".to_unsafe,
              (cmds.sum / cmds.size).round.to_i32,
              (peak("cmds") || cmds.max).to_i32)
            @@tbl_cmds.pad(n)
          else
            @@tbl_cmds.pad(0)
          end
          if @@gc_ms.empty?
            @@tbl_gc.pad(0)
          else
            n = LibC.snprintf(@@tbl_gc.ptr, @@tbl_gc.cap,
              "×%d · last %.1f ms · max %.1f ms (of %d)".to_unsafe,
              @@gc_total, @@gc_ms.last, @@gc_ms.max, HISTORY)
            @@tbl_gc.pad(n)
          end
          # Кэш-строки: значения живут окно (CACHE_WINDOW), текст — в
          # тех же переиспользуемых ячейках; индексный цикл вместо
          # first(6) (тот резал новый массив на каждый тик).
          tc = @@tbl_caches
          tc.clear
          cr = cache_rows
          idx = 0
          while idx < CACHE_CELLS && idx < cr.size
            base, hits, misses = cr.unsafe_fetch(idx)
            total = hits + misses
            hit_pct = total.zero? ? 100.0 : hits.to_f64 * 100.0 / total
            cell = @@cache_cells.unsafe_fetch(idx)
            n = LibC.snprintf(cell.ptr, cell.cap,
              "%5.1f%% hit · %4.1f m/f".to_unsafe,
              hit_pct, misses.to_f64 / CACHE_WINDOW)
            cell.pad(n)
            tc << {base, cell, hit_pct < 95.0}
            idx += 1
          end
          # Живые строки (alloc/gc-бюджет/real-fps) — в те же FmtLine
          # буферы, тем же 6 Гц тактом (байты, не объекты).
          if (kb = @@alloc_kb_frame)
            n = LibC.snprintf(@@alloc_line.ptr, @@alloc_line.cap,
              "%.1f KB/frame · %.1f MB/s".to_unsafe, kb, @@alloc_mb_s)
            @@alloc_line.pad(n)
          end
          if @@gc_budget.size > 1
            first = @@gc_budget.first
            last = @@gc_budget.last
            wall = (last[0] - first[0]).total_seconds
            if wall > 0.0
              calls = (last[1] - first[1]).to_f64 / wall
              ms = (last[2] - first[2]).to_f64 / 1_000_000.0 / wall
              n =
                {% if flag?(:gogc) %}
                  LibC.snprintf(@@gc_line.ptr, @@gc_line.cap,
                    "gc %.1f/s · %.1f ms/s (STW) · gogc".to_unsafe,
                    calls, ms)
                {% else %}
                  LibC.snprintf(@@gc_line.ptr, @@gc_line.cap,
                    "gc %.1f/s · %.1f ms/s (STW) · bdwgc · mk %d".to_unsafe,
                    calls, ms, LibGCExtra.gc_parallel)
                {% end %}
              @@gc_line.pad(n)
              n = LibC.snprintf(@@gc_line2.ptr, @@gc_line2.cap,
                "max %.0f ms · heap %.0f MiB".to_unsafe,
                GC_MAX.value / 1_000_000.0,
                GC.stats.heap_size / 1024 / 1024)
              @@gc_line2.pad(n)
            end
          end
          if (rfps = real_fps)
            w = @@real_win
            dt = (w.last[0] - w.first[0]).total_seconds
            frames = w.last[1] - w.first[1]
            n = LibC.snprintf(@@fps_line.ptr, @@fps_line.cap,
              "real %.1f fps avg (last %ds) — %d new frames / %.1f s".to_unsafe,
              frames.to_f / dt, REAL_WINDOW_S.to_i, frames, dt)
            @@fps_line.pad(n)
          end
        end

        private def self.show_table(ctx : Context) : Nil
          screen = ctx.input.screen_rect
          painter = ctx.painter
          painter.layer = POPUP_LAYER_Z - 1
          painter.clip = screen

          rows = {"begin_frame", "update", "end_frame", "paint.fonts",
                  "paint.emit", "bench.hud", "frame"}
          if @@tbl_at != @@frames // TABLE_HZ
            refresh_table_strings(rows)
          end
          panel_w = 332.0
          panel_h = LINE + 22.0 + LINE + rows.size * LINE + LINE + 8.0
          panel_h += LINE + @@tbl_caches.size * LINE unless @@tbl_caches.empty?
          panel_h += LINE if @@fps_line.str.starts_with?("real")
          panel_h += LINE unless @@tbl_gc.empty?
          panel_h += LINE if @@on && @@gc_budget.size > 1
          # gogc: вторая строка GC (max/heap) — ряд в панели
          panel_h += LINE if @@on && @@gc_budget.size > 1
          # The raw canvas starts at the glass: on Android/iOS the status
          # bar / notch covers the top strip. The app's own panels get
          # the inset through VisibleScreen; this HUD anchors to the RAW
          # screen and must add it itself (begin_frame has already fed
          # ctx.safe_area from the backend detector this frame). Desktop
          # insets are zero, and chrome keeps its 44pt caption offset.
          insets = ctx.safe_area
          x0 = screen.min.x + 8.0 + insets.left
          y0 = screen.min.y + (Sokol.chrome_active? ? 44.0 : 8.0 + insets.top)
          painter.rect(Rect.from_min_size(Pos2.new(x0, y0),
            Vec2.new(panel_w, panel_h)), 6.0,
            Color32.rgba(16, 16, 24, 228), Color32.rgba(90, 90, 110, 255), 1.0)

          white = Color32.rgba(235, 235, 245, 255)
          dim = Color32.rgba(150, 150, 165, 255)
          accent = Color32.rgba(120, 220, 160, 255)
          hot = Color32.rgba(240, 160, 120, 255)

          y = y0 + 6.0
          painter.text(Pos2.new(x0 + 10.0, y + LINE / 2),
            "egui.cr bench — Crystal side", 12.0, white, bold: true)
          painter.text(Pos2.new(hud_right(ctx, @@tbl_fps.sig, 11.0, x0 + panel_w - 10.0),
            y + LINE / 2), @@tbl_fps.sig, 11.0, accent)
          y += LINE + 6.0

          painter.text(Pos2.new(x0 + 10.0, y + LINE / 2), "phase ms", 11.0, dim)
          col_x = {x0 + 166.0, x0 + 222.0, x0 + 278.0, x0 + 322.0}
          {"last", "p50", "p95", "max"}.each_with_index do |h, i|
            painter.text(Pos2.new(hud_right(ctx, h, 11.0, col_x[i]), y + LINE / 2),
              h, 11.0, dim)
          end
          y += LINE

          cells = @@cells
          rows.each_with_index do |name, r|
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2), name, PT,
              name == "frame" ? accent : white)
            base = r * 4
            i = 0
            while i < 4
              text = cells.unsafe_fetch(base + i).sig
              painter.text(Pos2.new(hud_right(ctx, text, PT, col_x.unsafe_fetch(i)),
                y + LINE / 2), text, PT, white)
              i += 1
            end
            y += LINE
          end

          unless @@tbl_cmds.empty?
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2),
              @@tbl_cmds.str, 11.0, dim)
          end

          # Cache hit rates over the last completed window — hot
          # (orange) once a cache misses more than 5% of lookups.
          unless @@tbl_caches.empty?
            y += LINE
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2),
              CACHES_HEADER, 11.0, dim)
            y += LINE
            @@tbl_caches.each do |base, cell, is_hot|
              color = is_hot ? hot : white
              painter.text(Pos2.new(x0 + 10.0, y + LINE / 2), base, PT, color)
              painter.text(Pos2.new(hud_right(ctx, cell.sig, PT, x0 + panel_w - 10.0),
                y + LINE / 2), cell.sig, PT, color)
              y += LINE
            end
          end

          # GC attribution (see @@gc_ms): a hit ring entry is a frame
          # that contained a Boehm collection — the pause candidate.
          unless @@tbl_gc.empty?
            y += LINE
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2), "gc", PT, hot)
            painter.text(Pos2.new(hud_right(ctx, @@tbl_gc.sig, PT, x0 + panel_w - 10.0),
              y + LINE / 2), @@tbl_gc.sig, PT, hot)
          end

          # GC-бюджет: точные вызовы/с и STW-мс/с — FmtLine (байты
          # перезаписываются в 6 Гц такт, объект тот же).
          if @@on && @@gc_budget.size > 1
            y += LINE
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2), GC_LABEL, PT, hot)
            painter.text(Pos2.new(
              hud_right(ctx, @@gc_line.sig, 11.0, x0 + panel_w - 10.0),
              y + LINE / 2), @@gc_line.sig, 11.0, hot)
            # gogc: вторая строка GC (max/heap) — целиком в панель одним
            # рядом не помещается
            y += LINE
            painter.text(Pos2.new(
              hud_right(ctx, @@gc_line2.sig, 11.0, x0 + panel_w - 10.0),
              y + LINE / 2), @@gc_line2.sig, 11.0, hot)
          end

          # Аллокации: мусор, рождаемый кадром (окно CACHE_WINDOW) —
          # корм триггера сборок; режется не divisor'ом, а генераторами
          # (ре-рендер промахов кэша и пр.). FmtLine: sprintf каждый
          # кадр был сам себе корм (alloc-строка HUD'а).
          if @@on && @@alloc_kb_frame
            y += LINE
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2), "alloc", PT, hot)
            painter.text(Pos2.new(
              hud_right(ctx, @@alloc_line.sig, 11.0, x0 + panel_w - 10.0),
              y + LINE / 2), @@alloc_line.sig, 11.0, hot)
          end

          # The last line of the table: the honest all-time average —
          # FmtLine (бывший avg_fps_line, свежая строка на кадр).
          if @@fps_line.str.starts_with?("real")
            y += LINE
            painter.text(Pos2.new(x0 + 10.0, y + LINE / 2),
              @@fps_line.str, PT, accent)
          end
        end

        # Right-edge x for a HUD label (zero-alloc floor): a closure
        # literal here captured ctx and boxed its env in show_table's
        # PROLOGUE — every frame, even with the table fully cached.
        private def self.hud_right(ctx : Context, text : String,
                                   size : Float64, x : Float64) : Float64
          x - hud_width(ctx, text, size)
        end

        # The width a HUD text will PAINT at: measured through the SAME
        # stack fonts_for_cmd resolves for the reserved family
        # (bench_hud_stack — the bundled Noto face), never ctx.fonts.
        # ctx.fonts is the APP's face (SFNS on a default macOS app,
        # Roboto on Android): its widths run ~10% off the HUD's Noto,
        # and the drift ACCUMULATES per char — the gc line (the panel's
        # longest) measured 314 pt but painted 351 pt, blowing 40 pt
        # past the panel's right edge. The stack's ppem must match the
        # draw (paint_text walks cmd.size·ppp; hinted advances are
        # per-ppem, see AtlasFonts#scale). A nil stack (device: the
        # build-host font paths don't exist) degrades exactly like the
        # draw — fonts_for_cmd falls back to the primary face, and
        # ctx.fonts IS the primary there.
        private def self.hud_width(ctx : Context, text : String,
                                   size : Float64) : Float64
          if (stack = Sokol.bench_hud_stack)
            stack.scale = ctx.pixels_per_point
            stack.measure_cached(text, size).x
          else
            ctx.fonts.measure_cached(text, size).x
          end
        end

        private def self.ms(a : Array(Int64)?, q : Float64) : Float64
          return 0.0 unless a && !a.empty?
          pct(a, q) / 1_000_000.0
        end

        # Sample the C-side new-frame counter into the #real_fps window
        # (called from #show each frame an overlay/HUD is on — the sample
        # chain is the repaint loop the overlays themselves keep going).
        private def self.real_fps_sample : Nil
          now = Time.instant
          @@real_win << {now, LibEguiCr.new_frame_count}
          while (now - @@real_win.first[0]).total_seconds > REAL_WINDOW_S
            @@real_win.shift
          end
        end

        # The real content frame rate: Δ new-frame counter ÷ Δ wall over
        # the REAL_WINDOW_S window. nil until the window spans time.
        private def self.real_fps : Float64?
          w = @@real_win
          return nil unless w.size > 1
          dt = (w.last[0] - w.first[0]).total_seconds
          return nil if dt <= 0.0
          (w.last[1] - w.first[1]).to_f / dt
        end

        # The REAL average line for the table/dump: Δ new-frame counter ÷
        # Δ wall over the last REAL_WINDOW_S seconds — frames sokol
        # actually drew with fresh data, not the loop's own full frames.
        # nil until the window spans time.
        private def self.avg_fps_line : String?
          w = @@real_win
          return nil unless w.size > 1
          dt = (w.last[0] - w.first[0]).total_seconds
          return nil if dt <= 0.0
          frames = w.last[1] - w.first[1]
          "real %.1f fps avg (last #{REAL_WINDOW_S.to_i}s) — %d new frames / %.1f s" %
            {frames.to_f / dt, frames, dt}
        end

        # The built-in debug page (Egui::DebugPage) reads the same
        # numbers: the live content frame rate and the CPU-side frame
        # estimate (last frame's 1000/ms). nil until sampled.
        def self.real_fps? : Float64?
          real_fps
        end

        def self.cpu_fps : Int32?
          a = @@ns["frame"]?
          return nil if a.nil? || a.empty?
          frame_ms = a.last / 1_000_000.0
          return nil if frame_ms <= 0.001
          (1000.0 / frame_ms).round.to_i
        end

        # The same phase table as show_table, but to an IO — for devices
        # where the HUD is awkward to read (logcat over adb). One line
        # per phase: last/p50/p95/max ms + the "≈ N fps CPU" header, the
        # identical numbers the on-screen table shows.
        def self.dump(io : IO) : Nil
          rows = {"begin_frame", "update", "end_frame", "paint.fonts",
                  "paint.emit", "bench.hud", "frame"}
          frame_ms = ms(@@ns["frame"]?, 0.5)
          fps = (1000.0 / [frame_ms, 0.001].max).round.to_i
          io << "bench: ≈ #{fps} fps CPU · frame p50 #{frame_ms.round(2)} ms"
          io << " · frames #{@@frames}" unless @@frames.zero?
          io << '\n'
          rows.each do |name|
            a = @@ns[name]?
            io << "bench: %-12s" % name
            if a && !a.empty?
              last = a.last
              p50 = pct(a, 0.5)
              p95 = pct(a, 0.95)
              peak = (peak(name) || a.max)
              io << " last %.2f p50 %.2f p95 %.2f max %.2f" %
                    {last / 1_000_000.0, p50 / 1_000_000.0,
                     p95 / 1_000_000.0, peak / 1_000_000.0}
            else
              io << " (no samples)"
            end
            io << '\n'
          end
          if (cmds = @@ns["cmds"]?) && !cmds.empty?
            io << "bench: paint cmds/frame mean #{(cmds.sum / cmds.size).round} · max #{cmds.max}\n"
          end
          caches = cache_rows.first(6)
          unless caches.empty?
            io << "bench: caches (last #{CACHE_WINDOW} frames):\n"
            caches.each do |base, hits, misses|
              total = hits + misses
              pct = total.zero? ? 100.0 : hits.to_f64 * 100.0 / total
              io << "bench:   %-24s %5.1f%% hit · %4.1f misses/frame\n" %
                    {base, pct, misses.to_f64 / CACHE_WINDOW}
            end
          end
          unless @@gc_ms.empty?
            io << "bench: gc — ×#{@@gc_total} all-time · last %.1f ms · max %.1f ms" %
                  {@@gc_ms.last, @@gc_ms.max}
            io << " (of last #{@@gc_ms.size} gc frames)\n"
          end
          if @@on && (budget = gc_budget_line)
            io << "bench: " << budget << '\n'
          end
          if @@on && (kb = @@alloc_kb_frame)
            io << "bench: alloc — %.1f KB/frame · %.1f MB/s (last " %
                  {kb, @@alloc_mb_s}
            io << CACHE_WINDOW << " frames)\n"
          end
          if (avg = avg_fps_line)
            io << "bench: " << avg << '\n'
          end
        end
      end

      # Win32 detached loop: R's doorbell write end. Pinned in a class var
      # so the GC can never collect (and finalize) the TCPSocket whose fd
      # the shim now owns — run_detached hands it over before #start and
      # C closes it in egui_cr_join.
      {% if flag?(:win32) %}
        @@doorbell_peer : TCPSocket? = nil
      {% end %}
      # Detached loop state shared between the setup (main thread) and
      # the A loop (worker thread on the inverted macOS/iOS loops): the
      # doorbell pair and the worker itself (joined after sapp_run
      # returns).
      {% if flag?(:linux) || flag?(:win32) || flag?(:darwin) %}
        @@detached_pipe : {TCPSocket | IO::FileDescriptor, Int64}? = nil
      {% end %}
      # The A loop's execution context (inverted macOS/iOS loops only —
      # Linux/Win32 run the A loop on the process main thread).
      {% if flag?(:darwin) %}
        @@detached_worker : Fiber::ExecutionContext? = nil
      {% end %}
      # Debug-clock epoch (Time::Instant — the monotonic clock has no
      # absolute seconds, only differences; #dbg_now spans from here).
      @@dbg_t0 = Time.instant
      @@dbg_kind : String? = nil
      @@dbg_idle_since : Float64 = 0.0
      @@dbg_beat : Float64 = 0.0
      @@dbg_moves = 0
      @@dbg_last_entry : Float64 = 0.0
      # EGUI_SCROLL_DEBUG: wall clock of the last MOUSE_SCROLL event
      # (inter-event gap in the log lines).
      @@scroll_dbg_last : Float64 = 0.0
      @@a_last_scroll : Float64 = -1e9
      @@replay_pinned = false

      # Seconds on the debug clock (since @@dbg_t0).
      private def self.dbg_now : Float64
        (Time.instant - @@dbg_t0).total_seconds
      end

      # The detail line is a BLOCK on purpose: the call sites
      # interpolate ("moves=#{…} repaint=#{…}") and a plain String
      # argument would build that string on EVERY frame with the
      # debug log off — the alloc log caught exactly that (3 allocs,
      # ~172 B per stationary frame of the empty app). The guard must
      # sit ahead of the interpolation; `yield` runs only under
      # @@frame_debug.
      private def self.dbg_frame(kind : String, &) : Nil
        return unless @@frame_debug
        now = dbg_now
        # EGUI_FRAME_DEBUG=2: verbose — one line per frame (event counts,
        # move counts, timestamps for gap math). Diagnosing touch-scroll
        # pacing needs the per-frame stream, not just kind transitions.
        if ENV["EGUI_FRAME_DEBUG"]? == "2"
          STDERR.puts "[frame] %8.3f #{kind}  #{yield}" % now
        elsif kind != @@dbg_kind
          STDERR.puts "[frame] %8.3f #{kind}  #{yield}" % now
          @@dbg_kind = kind
          @@dbg_idle_since = now if kind == "idle"
          @@dbg_beat = now
        elsif kind == "idle" && now - @@dbg_beat >= 2.0
          STDERR.puts "[frame] %8.3f still idle (%.1fs)  #{yield}" %
                      {now, now - @@dbg_idle_since}
          @@dbg_beat = now
        elsif kind == "full" && now - @@dbg_beat >= 5.0
          # A run of full frames is the healthy state while a session
          # is alive — one line per 5 s proves frames keep flowing.
          STDERR.puts "[frame] %8.3f full frames flowing  #{yield}" % now
          @@dbg_beat = now
        end
        @@dbg_moves = 0
      end

      # Client-side chrome (the `chrome:` run option): while the window
      # is borderless, Egui::WindowFrame — the Windows 11 dark-theme
      # look — is drawn before every app frame. `chrome_enabled` is the
      # app's standing choice; `chrome_active` is the per-frame state
      # (follows the decorations toggle at runtime).
      @@title = "egui-cr"
      @@chrome_enabled = false
      @@chrome_active = false
      @@chrome_style : WindowFrame::Style = WindowFrame::Style::Windows

      def self.title : String
        @@title
      end

      def self.title=(title : String) : String
        @@title = title
      end

      def self.chrome_enabled? : Bool
        @@chrome_enabled
      end

      def self.chrome_active? : Bool
        @@chrome_active
      end

      def self.chrome_active=(flag : Bool) : Bool
        @@chrome_active = flag
      end

      def self.chrome_style : WindowFrame::Style
        @@chrome_style
      end

      # Live-switch the client-side frame style (Windows/Ubuntu/Macos).
      def self.chrome_style=(style : WindowFrame::Style) : WindowFrame::Style
        @@chrome_style = style
      end

      # System port Quit → sokol_app `sapp_quit`: closes the window on
      # every backend platform and leaves the run loop.
      class QuitPort < Egui::SystemPorts::Quit::Implementation
        def quit : Nil
          LibEguiCr.request_quit
        end
      end

      # ImageCodec provider → the shim's mem-based stb_image entry
      # points (egui_cr_decode_rgba_mem / egui_cr_image_info_mem): the
      # single decoder for now — a future pure-Crystal codec set
      # installs through the same seam without touching consumers.
      class StbImageCodec < Egui::ImageCodec::Implementation
        def decode(bytes : Bytes) : Egui::ImageCodec::Frame?
          w = uninitialized Int32
          h = uninitialized Int32
          ptr = LibEguiCr.decode_rgba_mem(bytes.to_unsafe, bytes.size,
            pointerof(w), pointerof(h))
          return nil if ptr.null? || w <= 0 || h <= 0
          # memcpy, НЕ Bytes.new { |i| ptr[i] }: блочная инициализация
          # звала блок на КАЖДЫЙ байт — 80 млн вызовов на фото 12 Мп
          # (секунды на кадр, окно получало beach ball). Один copy_from
          # делает то же самое за миллисекунды.
          size = w.to_i64 * h.to_i64 * 4
          rgba = Bytes.new(size)
          rgba.to_unsafe.copy_from(ptr, size)
          LibEguiCr.mem_free(ptr)
          Egui::ImageCodec::Frame.new(width: w, height: h, rgba: rgba)
        end

        def image_size(bytes : Bytes) : Egui::Vec2?
          w, h = 0, 0
          if LibEguiCr.image_info_mem(bytes.to_unsafe, bytes.size,
               pointerof(w), pointerof(h)) == 1 &&
             w > 0 && h > 0
            Egui::Vec2.new(w.to_f, h.to_f)
          end
        end
      end

      # System port Window → sokol_app (title, fullscreen) + shim
      # (resize/move/minimize/maximize: X11 core + _NET_WM_STATE, Win32).
      class WindowPort < Egui::SystemPorts::Window::Implementation
        def set_title(title : String) : Nil
          title.to_unsafe # ensure a contiguous buffer
          LibEguiCr.set_window_title(title.to_unsafe)
          Sokol.title = title # keep the client-side caption in sync
        end

        def set_size(width : Int32, height : Int32) : Nil
          LibEguiCr.set_window_size(width, height)
        end

        # Center the window on its screen (keeps the size) — the shim's
        # resize keeps the top-left corner, so a grown/shrunk window
        # re-aligns instead of hanging off the edge it started at.
        def center : Nil
          LibEguiCr.window_center
        end

        def set_position(x : Int32, y : Int32) : Nil
          LibEguiCr.set_window_position(x, y)
        end

        def minimize : Nil
          LibEguiCr.window_minimize
        end

        def maximize : Nil
          LibEguiCr.window_maximize
        end

        def restore : Nil
          LibEguiCr.window_restore
        end

        # Raise + focus (the single-instance second-launch message lands
        # here). Thread-safe from any fiber: the shim routes through the
        # command mailbox when called off the render thread.
        def focus : Nil
          LibEguiCr.window_focus
        end

        # Close-to-tray pair (X11 unmap / Win32 SW_HIDE / macOS NSApp
        # hide — see src/c_extensions/sokol_shim.c). The core port records the
        # hidden state; the sokol driver's quit interception lands in
        # the same C entry point.
        def hide : Nil
          LibEguiCr.window_hide
        end

        def show : Nil
          LibEguiCr.window_show
        end

        def toggle_fullscreen : Nil
          LibEguiCr.toggle_fullscreen
        end

        # sokol exposes only a toggle; gate it on the live mode so
        # #set_fullscreen is idempotent (a repeated `true` is a no-op).
        def set_fullscreen(fullscreen : Bool) : Nil
          LibEguiCr.toggle_fullscreen if fullscreen != (LibEguiCr.fullscreen_q != 0)
        end

        def fullscreen? : Bool
          LibEguiCr.fullscreen_q != 0
        end

        def set_icon(rgba : Bytes, width : Int32, height : Int32) : Nil
          LibEguiCr.set_window_icon(rgba, width, height)
        end

        # Borderless toggle (shim): X11 _MOTIF_WM_HINTS, Win32 window
        # styles + SWP_FRAMECHANGED, macOS NSWindowStyleMaskTitled.
        # The default client-side chrome follows the state: it shows
        # while the window is borderless and hides when the system
        # frame comes back.
        def set_decorations(decorated : Bool) : Nil
          LibEguiCr.set_decorations(decorated ? 1 : 0)
          Sokol.chrome_active = !decorated && Sokol.chrome_enabled?
        end

        # macOS "authored app" chrome (shim mode 2 — see the run doc):
        # transparent titlebar over full-size content, native traffic
        # lights and edge resize kept. No-op elsewhere — the mode has
        # no equivalent on X11/Win32 (there the WindowFrame path IS
        # the custom-chrome story), and a stray 2 would read as
        # "decorated" in their bool-typed branches.
        def set_native_titlebar(native : Bool = true) : Nil
          {% if flag?(:darwin) %}
            LibEguiCr.set_decorations(native ? 2 : 1)
          {% end %}
        end

        def position : Egui::Vec2?
          x = uninitialized Int32
          y = uninitialized Int32
          return nil if LibEguiCr.window_position(pointerof(x), pointerof(y)) == 0
          Egui::Vec2.new(x.to_f64, y.to_f64)
        end

        # The window's FRAME size in the units #set_size expects (the
        # X11 window size / Win32 window rect / NSWindow frame — title
        # bar included, unlike the sokol content area).
        def size : Egui::Vec2?
          w = uninitialized Int32
          h = uninitialized Int32
          return nil if LibEguiCr.window_size(pointerof(w), pointerof(h)) == 0
          return nil if w <= 0 || h <= 0
          Egui::Vec2.new(w.to_f64, h.to_f64)
        end

        # Native move/resize: X11 _NET_WM_MOVERESIZE, Win32
        # WM_NCLBUTTONDOWN, macOS performWindowDrag/ResizeWithEvent:.
        # Direction codes are the X11 convention (0..7), shared by the
        # shim's Win32 HT* mapping.
        RESIZE_EDGES = {:top_left => 0, :top => 1, :top_right => 2,
                        :right => 3, :bottom_right => 4, :bottom => 5,
                        :bottom_left => 6, :left => 7}

        def start_drag : Nil
          LibEguiCr.window_drag_start
          hand_off_release
        end

        def start_resize(edge : Symbol) : Nil
          code = RESIZE_EDGES[edge]?
          if code
            LibEguiCr.window_resize_start(code)
            hand_off_release
          end
        end

        # The native move/resize loop consumes the button release (its
        # own pointer grab), so egui would keep the button "pressed"
        # until the next real click — inject a synthetic release into
        # the next frame's input to close the interaction cleanly.
        private def hand_off_release : Nil
          pos = Egui::Driver::Sokol.last_pointer_pos
          Egui::Driver::Sokol.inject_event(
            Egui::Event.pointer_released(pos))
        end

        # X11 XShape / Win32 SetWindowRgn, built from scanline runs of
        # the opaque mask pixels (see the shim). macOS no-op — the
        # window's own alpha composites natively there.
        def set_shape(mask : Bytes, width : Int32, height : Int32) : Nil
          return if width <= 0 || height <= 0
          LibEguiCr.set_window_shape(mask.to_unsafe, width, height)
        end

        # Whole-window opacity (shim): X11 _NET_WM_WINDOW_OPACITY,
        # Win32 WS_EX_LAYERED + LWA_ALPHA, macOS NSWindow.alphaValue.
        def set_opacity(alpha : Float64) : Nil
          LibEguiCr.set_window_opacity(alpha.clamp(0.0, 1.0).to_f32)
        end
      end

      # System port Screen → sokol dpi scale + primary monitor size (shim).
      class ScreenPort < Egui::SystemPorts::Screen::Implementation
        def size : Egui::Vec2?
          w = uninitialized Int32
          h = uninitialized Int32
          LibEguiCr.screen_size(pointerof(w), pointerof(h))
          return nil if w <= 0 || h <= 0
          Egui::Vec2.new(w.to_f64, h.to_f64)
        end

        def dpi_scale : Float64
          Sokol.dpi_scale.to_f64
        end

        # The window aspect as the orientation answer — the same
        # derivation #sync_orientation records on every RESIZED (a
        # mobile bridge's recorded report wins over this; see
        # SystemPorts::Screen.orientation).
        def orientation : Egui::Orientation?
          w = LibEguiCr.sapp_width
          h = LibEguiCr.sapp_height
          return nil if w <= 0 || h <= 0
          w >= h ? Egui::Orientation::Landscape : Egui::Orientation::Portrait
        end
      end

      # System port Clipboard → sokol_app set/get clipboard string. The
      # get goes through the shim's mailbox on the detached path (the X
      # connection lives on the render thread) and returns a malloc'd
      # copy that we free after building the String. On Android and iOS
      # sokol has no clipboard — the sysport bridges take over
      # (ClipboardManager with a listener-fed native cache /
      # UIPasteboard).
      class ClipboardPort < Egui::SystemPorts::Clipboard::Implementation
        # The last text WE set: when the X read fails (a stalled
        # compositor path), fall back to it — the same owner shortcut
        # sapp has (`XGetSelectionOwner == self → return the buffer`).
        @last_set : String? = nil

        def set(text : String) : Nil
          {% if flag?(:android) %}
            @last_set = text
            Egui::SystemPorts::Android.clipboard_set(text)
          {% elsif flag?(:ios) %}
            @last_set = text
            Egui::SystemPorts::Ios.clipboard_set(text)
          {% else %}
            text.to_unsafe # ensure a contiguous buffer
            @last_set = text
            LibEguiCr.clipboard_set(text.to_unsafe)
          {% end %}
        end

        def get : String?
          {% if flag?(:android) %}
            Egui::SystemPorts::Android.clipboard_get || @last_set
          {% elsif flag?(:ios) %}
            Egui::SystemPorts::Ios.clipboard_get || @last_set
          {% else %}
            ptr = LibEguiCr.clipboard_get
            return @last_set if ptr.null?
            begin
              String.new(ptr)
            ensure
              LibEguiCr.mem_free(ptr)
            end
          {% end %}
        end
      end

      # sapp_event_type values (sokol_app.h)
      KEY_DOWN       =  1
      KEY_UP         =  2
      CHAR           =  3
      MOUSE_DOWN     =  4
      MOUSE_UP       =  5
      MOUSE_SCROLL   =  6
      MOUSE_MOVE     =  7
      RESIZED        = 14
      ICONIFIED      = 15
      RESTORED       = 16
      FOCUSED        = 17
      UNFOCUSED      = 18
      QUIT_REQUESTED = 21
      FILES_DROPPED  = 23
      # The shim's synthesized pinch-zoom event (src/c_extensions/sokol_shim.c,
      # SH_EVENT_PINCH) — not a sapp_event_type value. mx/my = centroid
      # in framebuffer pixels, sx = multiplicative zoom factor.
      PINCH = 100
      # The mods bit the touch shims set on the synthesized MOUSE_UP of a
      # multitouch takeover (src/c_extensions/sokol_shim.c, SH_MOD_TOUCH_CANCEL):
      # a second finger landed and the pinch swallowed the pointer — the
      # "release" is not the user lifting the finger, so no swipe commit
      # may ride the finger's velocity (Event#cancelled → InputState
      # #pointer_cancelled?).
      TOUCH_CANCEL_MOD = 0x1000_u32

      # ---- runtime frame pacing (floating_fps.md) ---------------------
      # The present-rate lever: divide the monitor refresh instead of
      # running every loop tick at full vsync. Applied live by the shim
      # (Metal display link re-rate, D3D11 per-Present read; WGL/EGL/
      # Vulkan consume the divisor at window/context creation only).

      # Monitor refresh rate in Hz, queried once from the shim; 60 when
      # the platform can't tell (Wayland, unknown display mode).
      def self.refresh_rate : Int32
        @@refresh_rate = LibEguiCr.refresh_rate if @@refresh_rate == 0
        @@refresh_rate
      end

      # Divide the monitor refresh: 2 = half rate (30 fps on 60 Hz,
      # 72 on 144). Live — no restart. EGUI_FPS_DIVISOR=N does the same
      # from the environment (the shim applies it before the loop
      # starts), same pattern as EGUI_MSAA.
      def self.set_frame_divisor(n : Int32) : Nil
        LibEguiCr.set_frame_divisor(n.clamp(1, 60))
      end

      # Energy presets over the divisor (floating_fps.md):
      # * `:saving` — the divisor that stays nearest 30 fps on this
      #   monitor (60→2, 90→3, 120→4, 144→5 (28.8), 160→5 (32)) — a
      #   true vsync divisor, no frame-skip judder;
      # * `:normal` / `:game` — interval 1 (full monitor rate; `:game`
      #   is the same knob, kept as a named preset for UI parity).
      def self.energy_mode=(mode : Symbol) : Nil
        case mode
        when :saving
          set_frame_divisor(((refresh_rate + 15) // 30).clamp(1, 60))
        when :normal, :game
          set_frame_divisor(1)
        else
          raise ArgumentError.new(
            "unknown energy mode: #{mode.inspect} " \
            "(expected :saving, :normal or :game)")
        end
        @@energy_mode = mode
      end

      # The mode set by `energy_mode=` (:normal until changed).
      def self.energy_mode : Symbol
        @@energy_mode
      end

      @@energy_mode : Symbol = :normal
      @@refresh_rate : Int32 = 0

      # eframe::run_native — blocks until the window closes.
      #
      # * *icon* — window icon as straight RGBA8 pixels (`width`×
      #   `height`), applied right after the window exists. Win32 only
      #   today (WM_SETICON); a no-op elsewhere.
      # * *decorations* — `false` creates a borderless window (no system
      #   title bar / frame) so the app can draw its own chrome; it can
      #   still be toggled at runtime via SystemPorts::Window.
      #   `:native` (macOS) is the "authored app" recipe: the title-bar
      #   machinery stays — real traffic lights, native edge resize,
      #   native drag — but the bar itself turns invisible and the
      #   content covers the whole window (NSFullSizeContentView +
      #   transparent titlebar, the Xcode/Notes look). The app draws
      #   its own top strip and keeps the top-left ~78×28 pt clear of
      #   interactive widgets (the lights live there). On other
      #   platforms `:native` degrades to the plain system chrome.
      # * *transparent* — per-pixel window transparency: pixels left at
      #   alpha 0 show the desktop through (splash screens, custom
      #   chrome). The backdrop is cleared to fully transparent and UI
      #   quads blend into a premultiplied swapchain; on Linux this also
      #   drops MSAA (the ARGB visuals are single-sample).
      # * *msaa* — multisample count for the swapchain: `false` disables
      #   it, `true` is the classic 4x, and an `Int32` requests that
      #   exact count (`msaa: 0` off, `msaa: 8` eight samples; sokol
      #   falls back to what the platform offers). MSAA smooths
      #   circle/arc/line edges, but on HighDPI each extra sample
      #   multiplies the swapchain's graphics memory (~100 MB of the
      #   process footprint on a retina macOS window) — plain UI-heavy
      #   apps may prefer it off. Implied off by `transparent: true`.
      #   The `EGUI_MSAA` environment variable overrides the parameter
      #   at startup (live experiments: `EGUI_MSAA=0 crystal run
      #   examples/hello.cr`), like `EGUI_NOVSYNC`.
      #   The swapchain's depth/stencil side has an env-only experiment
      #   knob too: `EGUI_DEPTH=none|depth|stencil` (default
      #   DEPTH_STENCIL — the stencil carries the rounded content clip;
      #   measured cost of the whole depth+stencil pair: ~17 MB, see
      #   plans/todo/memory_optimization.md, step 1).
      # * *chrome* — the client-side frame for a borderless window:
      #   `Egui::WindowFrame` drawn by the backend before every app
      #   frame, including edge resize grips. `nil` (default) = on for
      #   borderless opaque windows, off for transparent ones
      #   (splash-style apps draw their own shape); `false` opts out for
      #   fully custom chrome. A runtime `Window.set_decorations`
      #   toggle shows/hides it in step.
      # * *chrome_style* — which chrome look to draw: Windows 11 dark
      #   (default), Windows XP Luna (blue gradient titlebar + thick
      #   blue frame), Windows XP Silver (same chrome silver-grey,
      #   rose #DFA1A6→#913448 close button), classic Ubuntu Ambiance (gradient +
      #   round orange close) or macOS (traffic lights left, close
      #   first). Switchable live via `Sokol.chrome_style=`.
      # * *inspector* — `:on` enables the runtime widget inspector
      # (right-click any widget → «Inspect»; F12 toggles the bottom
      # panel — see `egui/inspector.cr`) with the panel visible from
      # the start; `:hidden` enables it the same way but starts with
      # the panel closed (invoked via F12 or «Inspect»). Off by
      # default. The launch flags --style-inspector / --page-inspector
      # override this choice from the command line (see egui/cli.cr).
      # A --release build ignores all of it: the whole inspector
      # subsystem is compiled off, the flag is only parsed.
      # * *device_type* / *device* — стартовый режим эмуляции устройств
      #   (см. egui/display.cr): приложение объявляет свой дефолтный
      #   device_type ("desktop" / "phone" / "tablet" / "tv" / "car") или
      #   конкретный пресет (device: "pixel-7" — список в
      #   Egui::Device::ALL), и окно стартует с базового размера типа /
      #   пресета (Display#apply ниже) вместо голых width/height.
      #   Перекрывается env-переменными EGUI_DEVICE / EGUI_DEVICE_TYPE —
      #   они форсят режим сильнее; меняется в рантайме через меню
      #   инспектора.
      def self.run(app : Egui::App, title : String = "egui-cr",
                   width : Int32 = 800, height : Int32 = 600,
                   device : String? = nil,
                   device_type : String | Symbol? = nil,
                   icon : NamedTuple(rgba: Bytes, width: Int32,
                     height: Int32)? = nil,
                   decorations : Bool | Symbol = true,
                   transparent : Bool = false,
                   msaa : Bool | Int32 = true,
                   chrome : Bool? = nil,
                   chrome_style : WindowFrame::Style = WindowFrame::Style::Windows,
                   inspector : Symbol = :off,
                   vsync : Bool = true,
                   single_instance : Bool | String = true) : Nil
        # Android stage log: breadcrumbs for `adb logcat -s egui_cr`.
        {% if flag?(:android) %}
          egui_android_log("run: entered")
          # APK assets → the data dir (Egui::Assets.path reads from
          # there) — BEFORE app init: Exml::Document.load and the
          # app's own boot (deploy_sounds) run inside it. Two passes:
          # the small files land here (milliseconds), the large ones
          # start behind the window once the ports are installed (see
          # Assets.unpack_pending below) under a progress overlay.
          Egui::Assets.unpack
        {% end %}
        # Single-instance gate (egui/single_instance.cr) — FIRST, before
        # any display/fonts/GL init: a second copy must exit before it
        # opens a window, grabs the camera or spins audio. ON by default:
        # `single_instance: false` opts out explicitly (EGUI_NO_SINGLE_
        # INSTANCE=1 does the same from the environment — tooling that
        # runs copies side by side). `true` keys the lock on the BINARY
        # name (File.basename(PROGRAM_NAME) — short, ASCII, stable however
        # the binary is invoked; the ecss session precedent). The title
        # is NOT a key: it is display copy, often dynamic (the chat100k app
        # embeds its N, other apps set_title at runtime) and long
        # localized titles overflow the OS socket-path limit. Pass a
        # String for an explicit app id (renamed/copied binaries share
        # one slot — the same app). A second copy forwards "focus" +
        # its ARGV to the first, prints an error to stderr and exits 0.
        si = single_instance
        si = false if ENV["EGUI_NO_SINGLE_INSTANCE"]? == "1"
        if si
          app_id = case si
                   when String then si
                   else             File.basename(PROGRAM_NAME)
                   end
          unless Egui::SingleInstance.acquire(app_id)
            Egui::SingleInstance.forward(app_id, ARGV)
            Egui::Log.error "single-instance: '#{app_id}' is already running — focused the existing window, exiting"
            exit 0
          end
          Egui::SingleInstance.listen
        end
        # Device emulation (EGUI_DEVICE / EGUI_DEVICE_TYPE / EGUI_DPR /
        # EGUI_RETINA / EGUI_ORIENTATION — see egui/display.cr): a mode
        # forced through the environment overrides the run size below.
        Egui::Display.load_env
        # App-declared device mode (device_type: / device: params) — the
        # app's DEFAULT: the window starts at the mode's base size
        # (Display#apply below) instead of the raw width/height. The
        # EGUI_* env vars win — a mode forced through the environment
        # skips this.
        unless Egui::Display.forced?
          if (raw = device) && (preset = Egui::Device.find(raw))
            Egui::Display.set_default(device: preset)
          elsif (raw = device_type) &&
                (t = Egui::DeviceType.parse(raw.to_s))
            Egui::Display.set_default(device_type: t)
          elsif device || device_type
            STDERR.puts "[egui] run: unknown device/device_type " \
                        "#{(device || device_type).inspect} — known types: " \
                        "desktop, phone, tablet, tv, car; presets: " \
                        "#{Egui::Device::ALL.map(&.name).join(", ")}"
          end
        end
        # `decorations: :native` → the macOS transparent-titlebar mode
        # (see the doc above); the flag reaches the shim before the
        # window exists and init_cb applies it pre-first-paint. After
        # this the option is a plain Bool — :native keeps the title-bar
        # machinery ON, so the client-side WindowFrame stays off and
        # the platform's own traffic lights/resize/drag do the work.
        native_chrome = decorations == :native
        if native_chrome
          {% if flag?(:darwin) %}
            LibEguiCr.run_native_titlebar(1)
          {% end %}
        end
        decorations = case decorations
                      when false then false
                      else             true
                      end
        width, height = Egui::Display.apply(width, height)
        @@app = app
        @@icon = icon
        @@transparent = transparent
        @@title = title
        # The router's interactive window title ("App - Page") reads
        # the app title through the Context (headless core has no
        # driver globals to peek at).
        app.ctx.app_title = title
        # Normalize msaa to a sample count for the shim (Bool keeps its
        # old meaning: true = 4x, false = off). EGUI_MSAA can still
        # override this in the shim — this is just the parameter path.
        msaa = case msaa
               in Bool  then msaa ? 4 : 0
               in Int32 then msaa
               end
        @@chrome_enabled = chrome.nil? ? !decorations && !transparent : chrome.not_nil!
        @@chrome_active = @@chrome_enabled && !decorations
        @@chrome_style = chrome_style
        {% if flag?(:android) || flag?(:ios) || flag?(:release) %}
          # The inspector is OFF entirely on mobile platforms: there is
          # no F12 and no right-click to ever open the panel, and its
          # frame hooks (metadata, before/after_update) would run as
          # dead weight in every production frame. The same for
          # --release builds: whatever `inspector:` the app passes (the
          # octo templates spell `:hidden`), no F11/F12, no right-click
          # «Inspect …» rows and no launch flags reach a delivery binary.
          app.ctx.inspector_enabled = false
        {% else %}
          if inspector == :on || inspector == :hidden
            app.ctx.inspector_enabled = true
            # :hidden = invocable (F12 / right-click → «Inspect»), panel
            # closed until then — and the metadata recording OFF until
            # then: recording full per-widget metadata for a panel
            # nobody looks at was the #1 steady-frame allocator (~130
            # KB/frame in hello; F12/pick re-arm it per frame, see
            # Inspector#record_meta).
            if inspector == :hidden
              app.ctx.inspector.open = false
              app.ctx.inspector.recording = false
            end
          else
            app.ctx.inspector_enabled = false
          end
        {% end %}
        {% if flag?(:debug) %}
          # The debug-only .ecss style-diff session (see egui/ecss.cr):
          # apps opt in with the `enable_ecss` macro — the methods only
          # exist in debug builds, so release binaries never touch the
          # file system for styles.
          if app.responds_to?(:ecss_app_id)
            Egui::Ecss::Session.enable(app.ctx, app.ecss_app_id)
          end
        {% end %}
        # Framework CLI: pull --page out of ARGV (in place, so the app's
        # own file/flag parsing still works) and deep-link the router.
        # Validation is soft — an unknown page renders the "Page not
        # found" warning page (see Egui::Router). The deep link is an
        # ENTRY page for the dead-page lint (Egui::Redirects).
        cli = Egui::CLI.parse(ARGV)
        if (route = cli[:route])
          Route.parse(route).try { |parsed| Redirects.note_entry(parsed) }
          app.ctx.router.route_to(route, internal: true)
        end
        # --lock: freeze the route stack (with --page: right after the
        # deep link) — the current page stays on screen forever,
        # nothing navigates away (Egui::Router#lock).
        app.ctx.router.lock if cli[:lock]
        # --logfps [path] (EGUI_LOGFPS=1/=path): always-on all-time
        # frame stats + the `.<program>_fps` report, refreshed ~1Hz
        # while running (see FrameBench — no HUD, no forced repaints).
        # Parsed before anything branches so every run mode sees it.
        if cli[:logfps] || (env_lf = Egui::CLI.logfps) ||
           (env_lf = ENV["EGUI_LOGFPS"]?.try(&.presence))
          path = cli[:logfps_path] ||
                 (env_lf.is_a?(String) && env_lf != "1" ? env_lf : nil)
          FrameBench.logfps_enable(path)
        end
        # EGUI_SCROLL_SWEEP=1 (шаг EGUI_SCROLL_SWEEP_STEP=<px>, 10):
        # на выходе — свип скроллбара по оффсетам с отчётом
        # .<program>_scroll (см. scroll_sweep.cr).
        ScrollSweep.install(app)
        # --style-inspector / --page-inspector: force the corresponding
        # inspector panel open at launch, overriding the app's
        # run(inspector:) choice (a `inspector: :hidden` app launches
        # with the panel visible — no code change). Enabling the
        # subsystem also turns the right-click «Inspect …» picks on.
        # The flags survive an app's own pre-parse
        # (CLI.style_inspector? / CLI.page_inspector?). Parsed in every
        # build, but honored in debug ones only — see the release gate
        # on the `inspector:` switch above.
        {% unless flag?(:release) %}
          if cli[:style_inspector] || Egui::CLI.style_inspector?
            app.ctx.inspector_enabled = true
            app.ctx.inspector.open = true
          end
          if cli[:page_inspector] || Egui::CLI.page_inspector?
            app.ctx.inspector_enabled = true
            app.ctx.pages_inspector.open = true
          end
          # --review-inspector: the review panel (egui/review_inspector.cr)
          # — the same forced-open contract.
          if cli[:review_inspector] || Egui::CLI.review_inspector?
            app.ctx.inspector_enabled = true
            app.ctx.review_inspector.open = true
          end
        {% end %}
        # --pages: print the app's registered page ids and quit — the
        # windowless listing mode (see egui/driver/headless.cr).
        # Branched before --headless and any window/port setup, like
        # everything that never opens a window; the flag survives an
        # app's own pre-parse like --selftest below.
        return run_pages(app, width, height) if cli[:pages] || Egui::CLI.pages?
        # --headless (driver/headless.cr): the windowless CI mode —
        # the same --selftest walk driven on a pure-Crystal frame loop,
        # no sokol window/GL/display. Implies --selftest (headless
        # alone has nothing to render); `--shots <dir>` drops one
        # CPU-rasterized PNG per walked page. The flag survives an
        # app's own pre-parse like --selftest below. Must branch
        # BEFORE any window/port setup.
        headless = cli[:headless] || Egui::CLI.headless?
        # --selftest: the built-in integration smoke test (see
        # egui/selftest.cr) — the frame entries poll it each frame; a
        # crash on the walk exits 1, a clean finish quits 0. The flag
        # survives an app's own pre-parse (CLI.selftest? — notepad
        # calls CLI.parse before Egui.run).
        @@selftest = Egui::Selftest.new(app.ctx) if headless || cli[:selftest] || Egui::CLI.selftest?
        if headless
          return run_headless(app, width, height,
            cli[:shots] || Egui::CLI.shots_path)
        end
        # --screenshot <path> (or --screenshot=<path>): after ~1 s of
        # runtime the committed frame is read back (see
        # egui_cr_screenshot_request in the shim), written as a PNG and
        # the app quits — deterministic single-widget shots for the
        # twinshot oracles, no screen grabber involved. Pulled out of
        # ARGV in place, like --page above.
        if (idx = ARGV.index("--screenshot")) && (shot = ARGV[idx + 1]?)
          ARGV.delete_at(idx, 2)
          @@screenshot_path = shot
        elsif (shot = ARGV.find(&.starts_with?("--screenshot=")))
          ARGV.delete(shot)
          @@screenshot_path = shot["--screenshot=".size..]
        end
        if (path = @@screenshot_path)
          LibEguiCr.screenshot_request(path.to_unsafe)
        end
        # The native (Win32) icon above + the client-side caption's
        # icon slot show the same pixels.
        Egui::WindowFrame.icon = icon if icon
        Egui::SystemPorts::Quit.use(QuitPort.new)
        Egui::SystemPorts::Window.use(WindowPort.new)
        Egui::SystemPorts::Screen.use(ScreenPort.new)
        Egui::SystemPorts::Clipboard.use(ClipboardPort.new)
        {% if flag?(:darwin) && !flag?(:ios) %}
          # System tray: NSStatusItem surface (driver/tray_darwin.cr).
          # Linux's AppIndicator surface is opt-in per app (driver/
          # tray_linux.cr); other platforms keep the port's no-op
          # default.
          Egui::SystemPorts::Tray.use(Driver::DarwinTray.new)
          # prefers-reduced-motion: NSWorkspace accessibility flag
          # (driver/motion_darwin.cr) — polled per frame below.
          Egui::SystemPorts::Motion.use(Driver::DarwinMotion.new)
        {% end %}
        {% if flag?(:win32) %}
          # System tray: Shell_NotifyIconW surface (driver/
          # tray_windows.cr) — hidden window + GetMessage loop on a
          # dedicated thread; clicks drain via take_clicks from update.
          Egui::SystemPorts::Tray.use(Driver::WindowsTray.new)
        {% end %}
        {% if flag?(:android) %}
          # MobileTray: the ongoing-notification-over-FGS surface (the
          # tray's mobile twin, driver/mobile_tray_android.cr); clicks
          # arrive through Android.pump → take_clicks from update.
          Egui::SystemPorts::MobileTray.use(Driver::AndroidMobileTray.new)
          # Alarm ring: the OS-level scheduler that survives a frozen
          # process (driver/alarm_android.cr) — AlarmManager arming,
          # delivery through Android.pump → Alarm.fire.
          Egui::SystemPorts::Alarm.use(Driver::AndroidAlarmRunner.new)
          # BackgroundTasks: the job-progress FGS riding the tray
          # service (driver/background_tasks_android.cr) — job fibers
          # push progress through the JNI worker with the frame loop
          # parked; «Стоп» clicks arrive through Android.pump (routed
          # to the surface owner, see owns_surface?).
          Egui::SystemPorts::BackgroundTasks.use(
            Driver::AndroidBackgroundTasks.new)
          # The heavy half of Assets.unpack (models, media) runs behind
          # the window: start it now — GL init overlaps the first file,
          # the first frame shows the progress overlay (#show_overlay in
          # the loops) instead of a black screen.
          Egui::Assets.unpack_pending
        {% end %}
        Egui::ImageCodec.use(StbImageCodec.new)
        {% if flag?(:darwin) || flag?(:android) || flag?(:linux) || flag?(:win32) %}
          # Native camera capture (AVFoundation on macOS and iOS,
          # camera2 NDK / V4L2 / Media Foundation — src/egui/driver/camera.cr);
          # the desktops without a shim keep the core default "not
          # implemented" implementation.
          Egui::Camera.use(Driver::NativeCam.new)
        {% end %}
        {% if (flag?(:darwin) && !flag?(:ios)) || flag?(:win32) %}
          # Desktop native WakeLock/Badge (IOPMAssertion +
          # SetThreadExecutionState / dockTile; the shim's desktop
          # system-ports section). Linux keeps the port's D-Bus
          # fallback — its shim stubs report unsupported.
          Egui::SystemPorts::WakeLock.use_runner(
            ->(reason : String) {
              LibEguiCr.wakelock_acquire(reason.to_unsafe) == 1
            },
            -> { LibEguiCr.wakelock_release })
          Egui::SystemPorts::Badge.use_runner do |count|
            LibEguiCr.badge_set(count)
          end
        {% end %}
        {% if flag?(:win32) %}
          Egui::SystemPorts::Dialogs.use_native_dialogs do |save, multiple, title, filters, dir, name|
            native_file_dialog(save, multiple, title, filters, dir, name)
          end
        {% elsif flag?(:ios) %}
          # UIDocumentPickerViewController: open only for now — the save
          # flow needs the export picker + security-scope writes.
          Egui::SystemPorts::Dialogs.use_native_dialogs do |save, multiple, title, filters, dir, name|
            save ? nil : ios_document_picker(filters, multiple)
          end
          # UNUserNotificationCenter local notifications (the osascript
          # tool path obviously does not exist on iOS).
          Egui::SystemPorts::Notification.use_native do |summary, body|
            LibEguiCr.notify(summary.to_unsafe, body.to_unsafe) == 1
          end
          # Home-screen icon badge (UIApplication).
          Egui::SystemPorts::Badge.use_runner do |count|
            LibEguiCr.ios_badge_set(count)
          end
        {% end %}

        # Backdrop from the first tick: push the initial theme's panel
        # fill to the backend before the window exists, so the freshly
        # mapped window shows the theme's color (X11: the pre-map
        # background pixel; detached: the render thread's pre-packet
        # clear pass; Win32/macOS legacy: egui_cr_present_clear) instead
        # of an uninitialized black framebuffer during font loading and
        # the first-frame glyph bake.
        bg = app.ctx.style.visuals.panel_fill
        LibEguiCr.set_clear_color(
          bg.r.to_f32 / 255.0f32, bg.g.to_f32 / 255.0f32,
          bg.b.to_f32 / 255.0f32, bg.a.to_f32 / 255.0f32)

        # FULL_DETACHED.md, фаза 0: брекет петлевого файбера вокруг
        # C-колбэков легаси-петли (на detached-путях эти проки не
        # зовутся — там C-петля вообще не заходит в Crystal). Внутри
        # брекета блокирующее IO кидает LoopGuard::BlockingIOError.
        init = -> { Egui::LoopGuard.bracket { on_init } }
        frame = -> { Egui::LoopGuard.bracket { on_frame } }
        event = ->(t : Int32, mx : Float32, my : Float32, sx : Float32, sy : Float32, mods : UInt32, btn : UInt32, key : UInt32, chr : UInt32) {
          Egui::LoopGuard.bracket do
            translate_event(t, mx, my, sx, sy, mods, btn, key, chr,
              Pointer(Void).null)
          end
        }
        cleanup = -> {
          Egui::LoopGuard.bracket do
            # Release the tray's native surface (status item, menu) before
            # the process tears down AppKit.
            Egui::SystemPorts::Tray.quit
          end
        }

        # Keep proc objects referenced (GC) and enter the sapp loop.
        @@cbs = {init, frame, event, cleanup}

        # Register the Driver contract handle (both loop flavors enter
        # below): core fibers (Http, MVC transport, dialogs) get their
        # wake doorbell through Egui::Driver::Base.current.
        Egui::Driver::Base.current = Handle.new

        # Freeze watchdog tier 1 (every loop flavor below brackets its
        # frames — legacy #on_frame / detached #produce_frame).
        spawn_frame_watchdog

        # Parallel mark (GC readout "mk N"): на Android/iOS bdwgc иначе
        # никогда не поднимет маркер-потоки — см. #start_gc_mark_threads.
        # gogc (сборка -Dgogc с gcry-рантаймом): bdwgc-функции не линкуются.
        {% unless flag?(:gogc) %}
          start_gc_mark_threads

          # Incremental (EGUI_GC_MODE=incremental): см. #enable_gc_incremental —
          # по умолчанию full (замер на chat100k показал регрессию), ручка
          # оставлена для A/B будущих bdwgc.
          enable_gc_incremental

          # Частота сборок (Android — реже): см. #tune_gc_frequency.
          tune_gc_frequency
        {% end %}

        # Linux/Win32: the detached render loop (loop_redesign.md) —
        # sokol's window/GL/swap cycle runs on a C thread while THIS
        # thread keeps the Crystal scheduler, producing FramePackets.
        # macOS (inverted): AppKit keeps the main thread (the C side
        # replays packets in its display-link tick) while the Crystal
        # A loop runs on a worker thread — run_detached_mac. iOS: the
        # same inverted shape (UIKit's CADisplayLink keeps the main
        # thread) — run_detached_ios, FULL_DETACHED.md phase 1. Android:
        # run_detached_android, FULL_DETACHED.md phase 2 — the C loop was
        # already started by ANativeActivity before Crystal booted, so
        # the shape differs slightly (no sapp_run descent; the C side's
        # mode flag drives it).
        # Disable with EGUI_RENDER_THREAD=0 (bisecting / regression
        # hunting) — every platform then falls back to the legacy loop:
        # sapp_run on the root fiber (Android: the loop thread runs the
        # whole runtime, the historical shape). Note flag?(:linux) is
        # true on the aarch64-linux-android target (the triple's
        # vendor), so it must be excluded explicitly below.
        {% if flag?(:android) %}
          # The C side decides the mode (sh_init_cb reads EGUI_RENDER_
          # THREAD before spawning the boot pthread) — asking it back
          # keeps both sides in agreement by construction.
          if LibEguiCr.android_detached != 0
            @@loop_started = true
            run_detached_android(init, frame, event, cleanup)
            return
          end
        {% end %}
        {% if (flag?(:linux) && !flag?(:android)) || flag?(:win32) %}
          if ENV["EGUI_RENDER_THREAD"]? != "0"
            @@loop_started = true
            run_detached(title, width, height, decorations, transparent,
              msaa, vsync)
            return
          end
        {% elsif flag?(:darwin) && !flag?(:ios) %}
          if ENV["EGUI_RENDER_THREAD"]? != "0"
            @@loop_started = true
            return if run_detached_mac(title, width, height, decorations,
                        transparent, msaa, vsync, init, frame, event, cleanup)
            # start failed — fall through to the legacy loop below
          end
        {% elsif flag?(:ios) %}
          if ENV["EGUI_RENDER_THREAD"]? != "0"
            @@loop_started = true
            return if run_detached_ios(title, width, height, decorations,
                        transparent, msaa, vsync, init, frame, event, cleanup)
            # start failed — fall through to the legacy loop below
          end
        {% end %}

        @@loop_started = true
        {% if flag?(:android) %} egui_android_log("run: before sapp_run") {% end %}
        LibEguiCr.sapp_run(init, frame, event, cleanup, title.to_unsafe,
          width, height, decorations ? 0 : 1, transparent ? 1 : 0,
          msaa, vsync ? 1 : 0)
      end

      {% if flag?(:linux) || flag?(:win32) || flag?(:darwin) %}
        # Doorbell acquisition: Win32 needs a Crystal-made loopback pair
        # (IOCP can't adopt a foreign socket), Linux/macOS take the fd
        # the C side opens. Returns nil when #start failed.
        private def self.detached_pipe(title : String, width : Int32,
                                       height : Int32, decorations : Bool,
                                       transparent : Bool, msaa : Int32,
                                       vsync : Bool) : {TCPSocket | IO::FileDescriptor, Int64}?
          {% if flag?(:win32) %}
            # Win32 doorbell: the C-made loopback pair's A end can't be
            # adopted by Crystal's IOCP scheduler — an evented read on it
            # never completes (INIT sat in the socket buffer forever:
            # black window). Create the pair Crystal-side instead: the
            # accepted socket is IOCP-native, and its peer fd becomes R's
            # write end (plain send(), no overlapped needed there).
            server = TCPServer.new("127.0.0.1", 0)
            @@doorbell_peer = TCPSocket.new("127.0.0.1",
              server.local_address.port)
            pipe = server.accept
            server.close
            LibEguiCr.doorbell_set_peer(@@doorbell_peer.not_nil!.fd.to_i64!)
            handle = LibEguiCr.start(title.to_unsafe, width, height,
              decorations ? 0 : 1, transparent ? 1 : 0, msaa,
              vsync ? 1 : 0)
            return nil if handle < 0
            # A's end for the C-side non-blocking drains (FIONREAD + recv).
            handle = pipe.fd.to_i64!
          {% else %}
            handle = LibEguiCr.start(title.to_unsafe, width, height,
              decorations ? 0 : 1, transparent ? 1 : 0, msaa,
              vsync ? 1 : 0)
            return nil if handle < 0
            pipe = IO::FileDescriptor.new(handle.to_i32)
          {% end %}
          {pipe, handle}
        end

        # The A loop (the produce half of the detached cycle): block on
        # the doorbell (an evented read — the scheduler keeps serving
        # PTY readers and dialog fibers while we wait), translate input
        # from the event ring, and produce frames into the packet
        # mailbox whenever input / repaint requests / texture evictions
        # demand one. The render side replays the last packet on its
        # own, so idle frames need no work here at all. Returns on QUIT
        # (or a dead doorbell); ends with #join.
        private def self.a_loop : Nil
          pipe, handle = @@detached_pipe.not_nil!
          doorbell = Bytes.new(256)
          records = Pointer(LibEguiCr::EventRecord).malloc(64)

          # The render side signals INIT once the window + GL context
          # exist (the C-side init does sg/sgl setup — GL work belongs
          # to R). Only then may Crystal build fonts and draw. A QUIT
          # (or a closed doorbell) here means the window died at birth
          # — no INIT will ever come.
          tag = drain_pipe_once(pipe, doorbell)
          while tag != :init
            return if tag.nil? || tag == :quit
            tag = drain_pipe_once(pipe, doorbell)
          end
          # This worker is the UI producer: it must run at interactive
          # QoS, not whatever the creating context inherited (the
          # Metal-side loop parks it on efficiency cores otherwise —
          # the whole Crystal frame cost triples; see
          # egui_cr_thread_qos_boost). produce_frame re-pins per frame
          # in case the fiber migrated to a fresh pool thread.
          {% if flag?(:darwin) %}
            rc = LibEguiCr.thread_qos_boost
            STDERR.puts "[qos] a_loop boost rc=#{rc}" if ENV["EGUI_QOS_DEBUG"]?
          {% end %}
          on_init_detached
          # Phase ticker: same scheduler context as produce_frame —
          # see #phase_ticker.
          spawn phase_ticker

          app = @@app.not_nil!
          # Frame pacing: production is paced by the render thread's
          # present-acks (one wake byte per presented frame — the FPS
          # reads the display rate, like the legacy loop ticked by its
          # own swap). While a repaint run is active but acks starve
          # (swap stall, occluded window), a 60 Hz fallback keeps
          # app.update/PTY running; input doorbells always produce
          # immediately. The fallback drops to 1 Hz when the window is
          # unfocused/minimized (IDLE_NOT_FOCUSED.md — recomputed per
          # iteration inside the loop).
          last_produce = Time.instant - 1.second
          last_grid = -1e9
          busy = false
          # A present-ack doorbell (SH_WAKE_PRESENT=4) arrived since the
          # last produce — the ack-pace gate's input (see the produce
          # block below): one ack = one frame boundary, vsync-locked.
          ack_seen = false
          {% if flag?(:win32) %}
            # Win32: the doorbell read must NOT carry a read timeout.
            # Crystal 1.21's IOCP runtime cancels a timed-out overlapped
            # read with CancelIoEx, but when the completion slipped in
            # just before the cancel (ERROR_NOT_FOUND) it does not wait
            # for the already-queued completion packet — the fiber-stack
            # OVERLAPPED is then reused by the next read while the OS
            # still holds it. The stale packet later reaches the IOCP
            # forwarder thread, which panics the process
            # ("PostQueuedCompletionStatus failed … ERROR_INVALID_HANDLE",
            # silent exit seconds into a busy frame run). Same class of
            # race as the C-side drain one below (drain_doorbells_raw).
            # So the read below is untimed, and the 60 Hz fallback
            # deadline is served by this watchdog fiber: it sleeps until
            # the deadline the main loop armed and injects a tag-5
            # doorbell byte through the peer socket (untimed one-byte
            # write; like the ack/event tags, 5 is ignored by the loop
            # and only serves as a wake).
            fallback_mu = Thread::Mutex.new
            fallback_due : Time::Instant? = nil
            spawn do
              peer = @@doorbell_peer.not_nil!
              loop do
                due = fallback_mu.synchronize { fallback_due }
                nap = due ? due - Time.instant : 50.milliseconds
                if nap > Time::Span::ZERO
                  sleep(nap)
                else
                  fallback_mu.synchronize { fallback_due = nil }
                  begin
                    peer.write(Bytes[5_u8])
                  rescue IO::Error | Socket::Error
                    # R is gone — the main read returns 0 and the loop exits
                  end
                end
              end
            end
          {% end %}
          loop do
            # Wait for a doorbell: indefinitely when nothing is pending,
            # until the fallback deadline while a repaint run is active.
            # IDLE_NOT_FOCUSED.md: the fallback itself drops to 1 Hz when
            # the window is unfocused/minimized — a hidden window must
            # not keep app.update + packet production at 60 Hz. Media
            # playback keeps the full rate regardless of focus: the
            # stream's decode pump and audio feed run inside
            # app.update, throttling them stalls playback. Background
            # jobs (BackgroundTasks.running?) get a middle cadence —
            # and, below, the evented park instead of the C poll: a
            # job fiber (hashing, transfers) runs on THIS context's
            # only worker, so a C-blocked poll throttles it to the
            # poll timeout (the observed "hashing crawls when the app
            # goes background": 1 chunk per 1 s fallback). The evented
            # read suspends the loop fiber and the worker returns to
            # the scheduler — the job free-runs at full speed between
            # wakes, the 0.1 s fallback just keeps the tray/status
            # slices fresh.
            jobs = Egui::SystemPorts::BackgroundTasks.running?
            fallback = if Egui::Driver::Sokol.window_focused? ||
                          app.ctx.media_active?
                         grid_dt
                       elsif jobs
                         0.1
                       else
                         1.0
                       end
            {% if flag?(:win32) %}
              fallback_mu.synchronize do
                fallback_due = busy ? last_produce + fallback.seconds : nil
              end
              n = pipe.read(doorbell)
              break if n.zero?                          # R died
              tg = doorbell_tags(doorbell, n)
              break if tg[:quit]                         # QUIT
              ack_seen ||= tg[:present]                  # PRESENT-ack
            {% else %}
            # The park deadline is the same jobs rule: busy OR jobs —
            # a jobs-only wake (no repaint pending) still produces at
            # the fallback cadence (the tray/status slices), while a
            # no-jobs idle keeps the 1-hour park.
            wait = busy || jobs ?
              (last_produce + fallback.seconds - Time.instant) : 1.hour
              # Replay schedule: wake exactly when the next injected
              # event is due, even from a parked idle loop.
              if (next_in = ScrollRecorder.replay_next_in)
                wait = {wait, next_in.seconds + 1.millisecond}.min
              end
              # The doorbell's static type through the class-var union
              # widens to IO+ (the tuple's first element unions with
              # win32's TCPSocket) and IO itself has no read_timeout —
              # pin the concrete flavor this platform actually builds
              # (non-win32 doorbells are always pipe FileDescriptors).
              fd = pipe.as(IO::FileDescriptor)
              if busy && !jobs
                # Busy run: the shim's poll (egui_cr_poll_fd) — acks and
                # input doorbells wake it instantly, and a timeout just
                # falls through and produces below (no IO::TimeoutError
                # churn — the zero-alloc floor, m2-gc M2-T12). But
                # poll(2) BLOCKS THE THREAD, and a Concurrent context
                # runs ONE worker: a C-blocked a_loop starves every
                # fiber spawned onto egui-a — MVC deliveries (unpark_
                # requests respawns apps' parked constructor requests
                # HERE — quick_sync's /boot on splash), AsyncJob, PTY
                # and Http readers. Hand the scheduler a pass every
                # iteration: Fiber#yield is zero-alloc, deliveries run
                # between frames.
                timeout_ms = {wait.total_milliseconds.ceil, 0.0}.max
                timeout_ms = timeout_ms.clamp(0.0..Int32::MAX.to_f64).to_i32
                readable = LibEguiCr.poll_fd(handle, timeout_ms)
                if readable == 1
                  n = fd.read(doorbell)
                  break if n.zero?                        # R died
                  tg = doorbell_tags(doorbell, n)
                  break if tg[:quit]                       # QUIT
                  ack_seen ||= tg[:present]                # PRESENT-ack
                end
                Fiber.yield
              else
                # Evented park — the idle case, and the background-jobs
                # case (see the fallback comment above): SUSPEND the
                # fiber on the evented read — the worker thread returns
                # to the scheduler, which services egui-a fibers while
                # we nap, and R's doorbell write wakes us with zero
                # latency. A C-level poll here parked the context's
                # only worker for the whole idle window and starved it
                # (the 70dbe85 shape; Concurrent: "a blocking fiber
                # blocks the entire context"). With jobs running this
                # is not just cheaper — it is the FIX: the busy-path
                # C poll would block the worker for the whole fallback
                # window and throttle the job fiber to one pass per
                # window; parked evented, the job free-runs between
                # wakes. The read's timeout fires once per idle window
                # — an hour with no doorbell, the 0.1 s jobs cadence,
                # or the next replay tick — never on the frame path.
                fd.read_timeout = {wait, 1.millisecond}.max
                begin
                  n = fd.read(doorbell)
                  break if n.zero?                        # R died
                  tg = doorbell_tags(doorbell, n)
                  break if tg[:quit]                       # QUIT
                  ack_seen ||= tg[:present]                # PRESENT-ack
                rescue IO::TimeoutError
                  # fall through to the fallback produce below
                end
              end
            {% end %}
            # Keep doorbells from filling the pipe during busy runs.
            tg = drain_doorbells_raw(handle, doorbell)
            break if tg[:quit]
            ack_seen ||= tg[:present]
            events_n = drain_events(records)
            # Scroll-oracle replay (scroll_recorder.cr): inject the
            # loaded foreign recording's due events into the same bus
            # real wheel input uses, so the egui offset response is
            # recorded against an identical event sequence.
            if (due_replay = ScrollRecorder.replay_due) && !due_replay.empty?
              # Record the injection itself: the saved events channel
              # must reflect the input egui actually received this run
              # (the injected schedule, at injection time), so the
              # offset curve has its input curve alongside. Touch mode
              # records the raw px stream back (points × dpr), matching
              # the native MotionEvent capture's coordinate space.
              if ScrollRecorder.kind == :touch
                scale = input_scale
                due_replay.each do |ev|
                  p = ev.pos.not_nil!
                  action = if ev.type.pointer_button_pressed?
                             ScrollRecorder::TOUCH_DOWN
                           elsif ev.type.pointer_button_released?
                             ScrollRecorder::TOUCH_UP
                           else
                             ScrollRecorder::TOUCH_MOVE
                           end
                  ScrollRecorder.record_touch_event(p.x * scale, p.y * scale,
                    action, injected: true)
                end
              else
                due_replay.each do |ev|
                  ScrollRecorder.record_event(-ev.scroll.y, ev.scroll.x,
                    ev.scroll_precise?, ev.scroll_momentum?, ev.scroll_gesture?,
                    injected: true)
                end
              end
              @@events.concat(due_replay)
              events_n += due_replay.size
            end
            # Schedule just ran out and the final batch is recorded
            # above — stop the capture here, not inside #replay_due
            # (it returned the batch BEFORE the recording happened).
            ScrollRecorder.replay_capture_stop
            # Replay pointer pin: the wheel delta goes to the sink under
            # the pointer, and during a replay the physical pointer
            # usually sits on the toolbar — outside the oracle scroll
            # area, so every injected delta would be dropped. Park the
            # pointer at the window center (inside the area) for the
            # duration, restoring live behavior when the replay ends.
            if ScrollRecorder.replaying? && ScrollRecorder.kind != :touch
              unless @@replay_pinned
                @@replay_pinned = true
                ppp = Egui::Display.dpr || dpi_scale.to_f64
                @@events << Egui::Event.pointer_moved(Egui::Pos2.new(
                  LibEguiCr.sapp_width.to_f64 / 2.0 / ppp,
                  LibEguiCr.sapp_height.to_f64 / 2.0 / ppp))
              end
            else
              @@replay_pinned = false
            end
            # Tray clicks are user input arriving between frames (the
            # tray's own thread posts the wake doorbell before this) —
            # they produce immediately, bypassing the unfocused idle
            # gate like any other input. Zeroing read, so apps that
            # never drain take_clicks cannot spin the loop. Jobs add a
            # third way in: their wake has no input and often no
            # pending repaint (the hasher fiber is the busy one, not
            # the UI), but the fallback-deadline produce below must
            # still run — that is what keeps the tray/status fresh
            # while the job free-runs on the parked worker.
            tray_input = Egui::SystemPorts::Tray.take_arrivals > 0
            if tray_input || frame_pending?(app) || jobs
              # Unfocused gate: real input (any event) produces a frame
              # immediately — hover-wheel scroll must stay responsive;
              # background repaint runs (animations) wait out the 1 Hz
              # fallback cadence instead of running at 60 Hz. A running
              # --selftest bypasses the gate: CI/headless windows are
              # unfocused, the walk must not throttle to 1 Hz.
              due = selftest_active? ||
                    Egui::Driver::Sokol.window_focused? || events_n > 0 ||
                    tray_input ||
                    (Time.instant - last_produce) >= fallback.seconds
              if due
                # One produce per grid quantum (Fix Your Timestep —
                # Chromium's input framing): event wakes inside an
                # already-produced quantum defer to the next tick —
                # their deltas stay in @@events and coalesce into that
                # frame. A mid-quantum produce would publish a dt=0
                # twin packet (the frame clock didn't advance — the
                # scroll offset can't move) that the latest-wins
                # mailbox can put LAST before the present: the screen
                # then shows a frozen offset on a tick that had motion
                # (the every-other-tick judder). PAUSE bypasses: the
                # frozen clock never advances, gating would stall.
                #
                # ACK PACE: a present-ack (SH_WAKE_PRESENT — R finished
                # a tick) is itself a frame boundary, vsync-locked to
                # the render grid. Producing on it (not on the wall
                # quantum, whose phase drifts against the present grid
                # — the 0/2× on-screen judder, PERFECT_SCROLL
                # 2026-12-17) publishes at a fixed phase before the
                # next R tick; frame_clock takes the quantum on credit
                # (min_quanta=1) so a wake landing a hair before the
                # wall rollover can't defer the produce a whole tick.
                if @@pause || ack_seen || frame_clock_peek > last_grid
                  last_produce = Time.instant
                  # Watchdog bracket: a hang inside produce_frame (update,
                  # layout, rasterize — the logos-free class of bug) is
                  # invisible to Crystal — see #spawn_frame_watchdog.
                  # A-produce flag: R's packet take waits ≤2 ms for the
                  # publish when this is set (the produce window is
                  # marginal against the tick — g_a_producing in the shim).
                  LibEguiCr.a_producing(1)
                  wd_frame_begin
                  LibEguiCr.watchdog_produce_begin
                  Egui::Phase.produce_open!
                  begin
                    produce_frame(ack_seen ? 1 : 0)
                  rescue ex : Exception
                    frame_crash(ex)
                  ensure
                    Egui::Phase.produce_close!
                    LibEguiCr.watchdog_produce_end
                    wd_frame_end
                    LibEguiCr.a_producing(0)
                  end
                  ack_seen = false # consumed by this produce
                  last_grid = grid_time
                  busy = app.ctx.needs_repaint?
                else
                  # Deferred to the next quantum — the present-ack (or
                  # the busy fallback deadline) wakes us into it.
                  ack_seen = false # stale: a fresh ack re-fires within a tick
                  busy = true
                end
              else
                ack_seen = false # throttled — the ack will re-fire
                busy = true # throttled — retry on the 1 Hz deadline
              end
            else
              ack_seen = false # idle: acks keep arriving, none pending
              busy = false
              dbg_frame("idle") { "moves=#{@@dbg_moves} repaint=#{app.ctx.needs_repaint?}" }
              {% if flag?(:ios) %}
                # Idle display-link pause — the legacy on_frame_inner
                # contract, now from the A worker (egui_cr_ios_pause hops
                # to the main queue): a paused CADisplayLink stops the
                # replay ticks AND the present-acks, so only pause with
                # nothing pending at all; every wake path (input events,
                # repaint requests, msgbox/orientation completions via
                # egui_cr_ios_wake) un-pauses again.
                if !Egui::Http.pending? &&
                   !Egui::SystemPorts::AsyncDialogs.pending? &&
                   !Egui::Mvc.pending? &&
                   Egui::Driver::Base.frame_scheduler_pass.nil?
                  LibEguiCr.ios_pause(1)
                end
              {% end %}
            end
          end
          LibEguiCr.join
        end

        # Linux/Win32: THIS thread (the process main) runs the A loop;
        # the render side is a C pthread inside the shim.
        private def self.run_detached(title : String, width : Int32,
                                      height : Int32, decorations : Bool,
                                      transparent : Bool, msaa : Int32,
                                      vsync : Bool) : Nil
          return unless (pair = detached_pipe(title, width, height,
            decorations, transparent, msaa, vsync))
          @@detached_pipe = pair
          detached_flags
          a_loop
        end

        # The produce-side flags both loop flavors need before frames
        # flow: the scheduler runs naturally between doorbell waits
        # (the Driver::Base#wake doorbell forwards to the render-side
        # one — see Handle#wake), and composited scroll is live (the
        # Handle gate's hot-loop cache — see adopt_composited_offsets):
        # the render side can consume wheel events and the produce
        # handshake runs.
        private def self.detached_flags : Nil
          @@natural_scheduler = true
          @@composited = Egui::Driver::Base.current.try(&.composited_scroll?) || false
        end

        # macOS, inverted threads: AppKit owns the main thread, so the
        # C side replays packets in its display-link tick (the shim's
        # egui_cr_sapp_run detached branch installs the R callbacks)
        # while THIS worker thread runs the A loop. Returns true when
        # the detached cycle ran (sapp_run returned = the app quit);
        # false when #start failed — the caller falls back to the
        # legacy loop.
        private def self.run_detached_mac(title, width, height, decorations,
                                          transparent, msaa, vsync,
                                          init, frame, event, cleanup) : Bool
          return false unless (pair = detached_pipe(title, width, height,
            decorations, transparent, msaa, vsync))
          @@detached_pipe = pair
          detached_flags
          # The A loop runs in a CONCURRENT execution context — a worker
          # thread with a cooperative fiber pool (a raw Thread has no
          # execution context; its first evented pipe read dies with a
          # NilAssertionError under the EC runtime). Concurrent, NOT
          # Isolated: Isolated forwards ::spawn to the DEFAULT context,
          # whose single worker is the main thread — parked inside
          # AppKit's sapp_run for the whole app lifetime — so every
          # worker fiber spawned from the A side (MVC transport
          # requests, AsyncJob jobs, Http/PTY readers) would starve
          # (observed as the system monitor's dead sampling auto-start).
          # Concurrent keeps those spawns in THIS context: the doorbell
          # read suspends the loop fiber and the scheduler services
          # them between frames — the same cooperative contract the
          # Linux detached loop gets by running A on the main thread.
          quit = Channel(Nil).new
          @@detached_worker = Fiber::ExecutionContext::Concurrent.new("egui-a")
          @@detached_worker.not_nil!.spawn do
            a_loop
            quit.close
          end
          LibEguiCr.sapp_run(init, frame, event, cleanup, title.to_unsafe,
            width, height, decorations ? 0 : 1, transparent ? 1 : 0,
            msaa, vsync ? 1 : 0)
          quit.receive # a_loop saw QUIT and finished — nothing left to do
          true
        end

        # iOS, inverted threads — the twin of run_detached_mac (FULL_DETACHED
        # phase 1): UIApplicationMain owns the main thread (sapp_run descends
        # into it and never returns; the R callbacks — init/frame/event —
        # run on UIKit's CADisplayLink tick there), while THIS worker thread
        # runs the A loop. The root fiber stays parked in raw C forever: the
        # thread owning the OS C loop never executes Crystal code, so the
        # scheduler can never migrate the loop. Returns true when the
        # detached cycle ran; false when #start failed — the caller falls
        # back to the legacy loop.
        private def self.run_detached_ios(title, width, height, decorations,
                                          transparent, msaa, vsync,
                                          init, frame, event, cleanup) : Bool
          return false unless (pair = detached_pipe(title, width, height,
            decorations, transparent, msaa, vsync))
          @@detached_pipe = pair
          detached_flags
          # Concurrent, NOT Isolated — same reasoning as run_detached_mac
          # (MVC/AsyncJob/Http spawns from the A side must live in this
          # context; the DEFAULT worker is the main thread, parked inside
          # UIApplicationMain).
          quit = Channel(Nil).new
          @@detached_worker = Fiber::ExecutionContext::Concurrent.new("egui-a")
          @@detached_worker.not_nil!.spawn do
            a_loop
            quit.close
          end
          LibEguiCr.sapp_run(init, frame, event, cleanup, title.to_unsafe,
            width, height, decorations ? 0 : 1, transparent ? 1 : 0,
            msaa, vsync ? 1 : 0)
          quit.receive
          true
        end

        # Android, inverted threads — the third twin (FULL_DETACHED.md
        # phase 2). The C event loop (sokol's _sapp_android_loop) was
        # started by ANativeActivity_onCreate long before Crystal booted
        # and plays the R role (sh_frame_cb/sh_event_cb branch on the
        # shim's detached flag: packet replay / event ring); the Crystal
        # runtime booted on a dedicated raw pthread — THIS thread, whose
        # DEFAULT context it hijacked — and the A loop runs on a worker
        # of the Concurrent "egui-a" context. The boot thread's root
        # fiber parks in the quit.receive below for the app's lifetime:
        # the thread stays a DEFAULT worker for app fibers, and the OS C
        # loop thread never executes Crystal code, so the scheduler can
        # never migrate the loop (the ANR class FULL_DETACHED documents).
        # No failure path: the doorbell was opened C-side before the boot
        # pthread started — egui_cr_android_detached != 0 implies it.
        private def self.run_detached_android(init, frame, event, cleanup) : Nil
          # Registration only: on Android egui_cr_sapp_run installs
          # g_init/g_frame/g_event/g_cleanup (the legacy loop's callbacks)
          # and returns — no sapp_run descent (ANativeActivity owns the
          # loop; the static desc from sokol_main drives it).
          LibEguiCr.sapp_run(init, frame, event, cleanup, "".to_unsafe,
            0, 0, 0, 0, 0, 0)
          handle = LibEguiCr.android_doorbell
          pipe = IO::FileDescriptor.new(handle.to_i32)
          @@detached_pipe = {pipe, handle}
          detached_flags
          # Concurrent, NOT Isolated — same reasoning as
          # run_detached_mac/run_detached_ios (MVC/AsyncJob/Http spawns
          # from the A side must live in this context; the DEFAULT worker
          # is the boot thread, parked in quit.receive below).
          quit = Channel(Nil).new
          @@detached_worker = Fiber::ExecutionContext::Concurrent.new("egui-a")
          @@detached_worker.not_nil!.spawn do
            a_loop
            quit.close
          end
          # R already ran its init (gfx_init on the C loop thread, woken
          # with the INIT doorbell before this thread even existed — the
          # byte waits in the pipe); A's on_init_detached runs as soon as
          # its first doorbell read drains it.
          # Park the root fiber: __crystal_main never returns while the
          # app lives, so the boot thread never exits — it keeps serving
          # DEFAULT-context fibers (app boot spawns, at_exit at quit).
          quit.receive
        end

        # One blocking read of the doorbell; returns the highest tag seen
        # this pass (nil when nothing arrived / the handle closed).
        private def self.drain_pipe_once(pipe : IO, buf : Bytes) : Symbol?
          n = pipe.read(buf)
          return nil if n.zero?
          tag = nil
          n.times do |i|
            case buf[i]
            when 2 then tag = :init
            when 3 then tag = :quit
            end
          end
          tag
        end

        # Raw non-blocking drain loop: while producing frames back-to-back
        # the blocking #read never runs, so doorbell bytes would pile up
        # and eventually silence R's writes.
        # Win32 exception: the drain's plain recv() on the IOCP-registered
        # socket races Crystal's overlapped reads (a stale OVERLAPPED
        # completion then panics the IOCP forwarder thread — silent exit
        # after seconds). The loop's own #read consumes every pending byte
        # each iteration there anyway (TCP buffer pressure is not a
        # concern at ~60 one-byte acks/s), so the C drain stays off.
        # Tags in one doorbell read (QUIT=3 / PRESENT-4): the a_loop's
        # ack-pace gate needs to SEE present-acks, not just QUIT — one
        # ack per R tick is the vsync-locked frame boundary produces
        # ride on (see the produce gate in #a_loop).
        private def self.doorbell_tags(buf : Bytes, n : Int32) : NamedTuple(quit: Bool, present: Bool)
          quit = false
          present = false
          n.times do |i|
            case buf[i]
            when 3_u8 then quit = true    # QUIT
            when 4_u8 then present = true # PRESENT-ack
            end
          end
          {quit: quit, present: present}
        end

        private def self.drain_doorbells_raw(handle : Int64, buf : Bytes) : NamedTuple(quit: Bool, present: Bool)
          {% if flag?(:win32) %}
            {quit: false, present: false}
          {% else %}
            quit = false
            present = false
            loop do
              n = LibEguiCr.doorbell_drain(handle, buf, buf.size)
              break if n <= 0
              n.times do |i|
                case buf[i]
                when 3_u8 then quit = true    # QUIT
                when 4_u8 then present = true # PRESENT-ack (R tick done)
                end
              end
            end
            {quit: quit, present: present}
          {% end %}
        end

        # True when the event ring / repaint flags / texture evictions
        # or a resize make a new frame necessary. Idle frames are R's
        # business alone (it replays the last packet every tick).
        private def self.frame_pending?(app : Egui::App) : Bool
          # A pending --screenshot must keep producing frames: the
          # delivery poll runs in #produce_frame, so an app that never
          # requests repaints (a static probe) would otherwise stall
          # right after the shot is stashed — never writing, never
          # quitting.
          return true if @@screenshot_path
          # A running --selftest walks the app's pages on its own
          # schedule: frames must flow with no input and no repaints
          # (the walk's steps ARE the work), like a pending screenshot.
          return true if selftest_active?
          return true unless @@events.empty?
          return true if app.ctx.needs_repaint?
          return true if app.ctx.textures.pending_destroys?
          # Async completions between frames (dialogs, HTTP fetch
          # fibers, MVC request fibers): their callbacks already ran
          # and only bumped the delivered counters — the wake alone
          # re-checks this predicate, the counters are what forces the
          # produce. Same sum the legacy on_frame pump consumes (see
          # on_frame_inner).
          return true if Egui::SystemPorts::AsyncDialogs.take_delivered +
                         Egui::Http.take_delivered +
                         Egui::Mvc.take_delivered > 0
          # Undrained system events (rotation…) — the app drains them
          # from update, so the frame that follows their arrival must
          # be full.
          return true if Egui::SystemPorts::Events.pending?
          {% if flag?(:android) %}
            # Undelivered sysport records (a SAF pick that arrived while
            # the loop was parked): its wake doorbell re-checks THIS
            # predicate, so the record must force the produce — the
            # pump that delivers it runs inside produce_frame.
            return true if Egui::SystemPorts::Android::LibAndroidSys
                             .sys_pending != 0
          {% end %}
          # Composited scroll: the render thread applied deltas A has
          # not adopted — produce a catch-up frame (clear-on-read).
          return true if @@composited && LibEguiCr.scroll_dirty != 0
          LibEguiCr.sapp_width != @@last_fb_w ||
            LibEguiCr.sapp_height != @@last_fb_h
        end

        # Pop the render thread's event ring into @@events through the
        # shared translation (same code the legacy callback used).
        # Returns the number of events translated — the run loop's
        # unfocused gate lets real input produce a frame immediately
        # even while repaint runs are throttled to 1 Hz.
        private def self.drain_events(records : Pointer(LibEguiCr::EventRecord)) : Int32
          count = 0
          while (n = LibEguiCr.events_pop(records, 64)) > 0
            n.times do |i|
              r = records[i]
              translate_event(r.type, r.mx, r.my, r.sx, r.sy, r.mods,
                r.mouse_button, r.key_code, r.char_code, r.payload)
              count += 1
            end
          end
          count
        end

        # #on_init minus the GL setup (the render thread's init callback
        # owns sg/sgl/pipelines on the detached path).
        private def self.on_init_detached : Nil
          on_init(skip_gl: true)
        end

        # The frame production half of the loop: input → update →
        # tessellate → publish. Painting is #paint_frame unchanged —
        # every draw call it makes lands in the packet builder instead
        # of GL (see the shim's routing).
        private def self.produce_frame(min_quanta : Int32 = 0) : Nil
          return if screenshot_delivery?
          selftest_poll
          # Self-healing QoS: the produce fiber may migrate between the
          # Concurrent pool's worker threads (each new worker inherits
          # its creator's QoS — under the Metal loop that's efficiency
          # cores, tripling the Crystal frame cost). One pthread call
          # per frame re-pins whichever thread we landed on.
          LibEguiCr.thread_qos_boost
          dbg_frame("full") { "events=#{@@events.size} moves=#{@@dbg_moves}" }
          frame_t0 = Time.instant if @@frame_debug
          bt0 = Time.instant # FrameBench "frame" span (see on_frame_inner)
          gc0 = GC.prof_stats.gc_no

          # MVC-транспорт: доставки, припаркованные до старта петли
          # (запросы из конструкторов приложений), переспавниваются
          # здесь на живом контексте A-петли — аналог pump_pass в
          # on_frame_inner (сам насос не нужен: между ожиданиями
          # doorbell планировщик этого контекста крутится сам).
          Egui::Phase.set "mvc.unpark"
          Egui::Mvc.unpark_requests
          # Device emulation (egui/display.cr): a forced DPR (EGUI_DPR /
          # EGUI_RETINA / a device preset) overrides the host's scale.
          Egui::Phase.set "dpr"
          ppp = Egui::Display.dpr || dpi_scale.to_f64
          @@pixels_per_point = ppp > 0.0 ? ppp : 1.0
          # One-shot window snap: the startup size could only guess the
          # HOST scale — now that sapp reports it, land the mode's
          # exact pixel footprint (once; see Display#apply_window_size).
          Egui::Display.apply_window_size if Egui::Display.forced?
          LibEguiCr.set_ppp(@@pixels_per_point.to_f32)
          set_stack_scales
          fb_w = LibEguiCr.sapp_width
          fb_h = LibEguiCr.sapp_height
          @@sdf_fb_h = fb_h.to_f64

          app = @@app.not_nil!
          app.ctx.pixels_per_point = @@pixels_per_point
          # prefers-reduced-motion: sync the OS accessibility flag every
          # frame (SystemPorts::Motion, plans/animations.md Ур.2) — a
          # mid-run System Settings toggle takes effect at once.
          app.ctx.reduced_motion = Egui::SystemPorts::Motion.reduced?
          # Texture bookkeeping first (see on_frame): the per-frame
          # update set resets before update/paint can touch textures.
          app.ctx.textures.begin_frame
          Egui::Phase.set "adopt_scroll"

          # Composited scroll (plans/COMPOSITED_SCROLL.md): adopt the
          # render thread's applied offsets BEFORE begin_frame — the
          # frame's geometry (and its hit-testing) then matches what
          # the screen already shows, so clicks land on the right
          # widgets; the gesture set keeps ScrollArea's kinetic
          # scroller from fighting the render thread's fling.
          adopt_composited_offsets(app)

          # Fixed-timestep grid clock (see #frame_clock): input.dt is a
          # whole grid quantum multiple, never the raw produce spacing.
          # min_quanta=1 comes from the ack-driven produce path (the
          # ack is a frame boundary — see a_loop).
          time = frame_clock(min_quanta)
          {% if flag?(:android) %}
            # IME records queued by the Java InputConnection (UI thread) —
            # the #on_frame_inner twin: must land in @@events BEFORE the
            # raw input is built so typing always drives a full frame.
            drain_android_ime
          {% end %}
          # Постоянный RawInput + ротация массивов (m2-gc, см.
          # #take_raw_input): массив уезжает в raw, spare очищается под
          # новый аккумулятор — new-на-кадр нет ни у объекта, ни у
          # массивов.
          ab = FrameBench.alloc_mark
          raw = take_raw_input(
            Egui::Rect.from_min_size(Egui::Pos2.zero,
              Egui::Vec2.new(fb_w.to_f64 / @@pixels_per_point,
                fb_h.to_f64 / @@pixels_per_point)), time)
          raw.safe_area = poll_safe_area
          raw.keyboard_height = poll_keyboard_height
          raw.system_gesture_nav = poll_system_gesture_nav
          if (prefs = poll_system_prefs)
            raw.font_scale = prefs[0]
            raw.reduced_motion = prefs[1]
          end
          FrameBench.alloc_report("input", ab)

          # Fullscreen state sync — same slot as in #on_frame_inner: before
          # begin_frame, so the frame the mode changed in already reads the
          # new Window.fullscreen? and carries the FullscreenChanged event
          # into update. Without this the DETACHED loop (macOS run loop)
          # never polls the mode: the legacy path's per-frame sync is the
          # only wiring, and it doesn't run here.
          sync_fullscreen
          # Close-to-tray flag sync (same per-frame slot): the shim's
          # quit interception must see the tray gate before the user
          # ever clicks close.
          sync_hide_on_close
          sync_block_quit
          # Built-in tray tail (Hide/Show + Quit): retitle the toggle
          # when visibility changed through the intercepted close or a
          # dock/taskbar click.
          Egui::SystemPorts::Tray.sync_default_items
          {% if flag?(:ios) %}
            # MessageBox confirm answers + orientation reports queued by
            # the UIKit run loop (the legacy loop drains them in
            # #on_frame_inner — same contract here, from the A worker).
            Egui::SystemPorts::Ios.pump
          {% end %}
          {% if flag?(:android) %}
            # SAF picks / confirm answers queued by the Java UI thread —
            # the #on_frame_inner twin (a completion forces this frame to
            # be full, like the fiber deliveries below).
            Egui::SystemPorts::Android.pump
          {% end %}

          Egui::Phase.set "begin_frame"
          bt = Time.instant
          ab = FrameBench.alloc_mark
          app.ctx.begin_frame(raw)
          FrameBench.span("begin_frame", bt)
          FrameBench.alloc_report("begin", ab)
          ab = FrameBench.alloc_mark
          Egui::Phase.set "update"
          bt = Time.instant
          app.ctx.pump_inspectors
          FrameBench.alloc_report("u.pump", ab)
          ab = FrameBench.alloc_mark
          Egui::WindowFrame.show(app.ctx, @@title, @@chrome_style) if @@chrome_active
          FrameBench.alloc_report("u.chrome", ab)
          ab = FrameBench.alloc_mark
          run_update(app)
          FrameBench.alloc_report("u.app", ab)
          {% if flag?(:android) %}
            # The asset-unpack progress card over the app (no-op unless
            # the deferred pass is running).
            Egui::Assets.show_overlay(app.ctx)
          {% end %}
          FrameBench.span("update", bt)
          Egui::Phase.set "bench.hud"
          bt = Time.instant
          ab = FrameBench.alloc_mark
          FrameBench.show(app.ctx)
          Egui::Bench::PerfOverlay.frame(app.ctx)
          FrameBench.span("bench.hud", bt)
          FrameBench.alloc_report("hud", ab)
          Egui::Phase.set "end_frame"
          bt = Time.instant
          ab = FrameBench.alloc_mark
          commands = app.ctx.end_frame
          FrameBench.span("end_frame", bt)
          FrameBench.alloc_report("end_frame", ab)

          # EGUI_HOVERDBG=1 (диагностика фликера указателя): покадрово —
          # позиция/кнопки указателя, эпоха, вердикт-входы, состояние
          # кэша. Одна строка на кадр, только при включённом env.
          if (hoverdbg = ENV["EGUI_HOVERDBG"]?) && hoverdbg != "0"
            pc = app.ctx.paint_cache
            pos = app.ctx.input.pointer_pos
            mem = app.ctx.memory
            STDERR.printf(
              "[hoverdbg] pos=%s down=%s epoch=%d cursor=%s pcache h=%d m=%d size=%d | %s\n",
              pos.try { |p| "#{p.x.round(1)},#{p.y.round(1)}" } || "nil",
              app.ctx.input.pointer_down?, mem.interact_epoch,
              app.ctx.cursor_icon, pc.hits, pc.misses, pc.size,
              mem.interact_fold_debug)
          end

          Egui::Phase.set "scroll_blockers"
          # Non-composited scroll sinks (textareas, terminals, plots)
          # ride the packet as blockers: the render thread forwards
          # wheel events over them instead of consuming them for a
          # scroll layer (see sh_scroll_consume).
          push_scroll_blockers(app.ctx)

          {% if flag?(:ios) %}
            # Text focus drives the on-screen keyboard — the same IME
            # sync #on_frame_inner does on the legacy loop (it lives
            # there only, so the detached produce path must carry its
            # own copy or the keyboard never appears: the hidden
            # UITextField never becomes first responder). egui_cr_show_
            # keyboard / egui_cr_ios_kb_profile hop to the main queue
            # from this worker (see the shim).
            if (ti = app.ctx.memory.focused_text_input)
              profile = {ti[:kind], ti[:action]}
              if profile != @@kb_profile
                @@kb_profile = profile
                LibEguiCr.ios_kb_profile(ti[:kind].value, ti[:action].value)
              end
            end
            want_kb = app.ctx.memory.focus.wants_text_input?
            if want_kb != @@kb_shown
              @@kb_shown = want_kb
              LibEguiCr.show_keyboard(want_kb ? 1 : 0)
            end
          {% end %}

          {% if flag?(:android) %}
            # Android IME sync + BACK arbitration — the #on_frame_inner
            # twins (they lived only on the legacy loop; the detached
            # produce path carries its own copy): egui_cr_android_ime_
            # set_state/editor hop through the JNI worker (thread-safe
            # from the A worker — see sh_jni_run in the shim).
            sync_android_ime(app.ctx)
            if (n = LibEguiCr.android_back_count) != @@back_count_seen
              @@back_count_seen = n
              unless app.ctx.input.consumed_keys.includes?(KeyCode::Escape)
                if (router = app.ctx.router?) && router.can_back?
                  router.back
                else
                  hint = app.ctx.android_back_exit_hint
                  armed = @@back_exit_at &&
                          (Time.instant - @@back_exit_at.not_nil!)
                            .total_seconds < BACK_EXIT_WINDOW
                  if armed || hint.nil?
                    LibEguiCr.request_quit
                  else
                    @@back_exit_at = Time.instant
                    LibEguiCr.android_toast(hint.to_unsafe, 1)
                    egui_android_log("back: exit armed (double-press window)")
                  end
                end
              end
            end
          {% end %}

          @@last_commands = commands
          @@last_fb_w = fb_w
          @@last_fb_h = fb_h

          Egui::Phase.set "paint_frame"
          ab = FrameBench.alloc_mark
          paint_frame(app.ctx, fb_w, fb_h, commands, touch_fonts: true)
          FrameBench.alloc_report("paint", ab)
          gc_hits = (GC.prof_stats.gc_no - gc0).to_i32!
          FrameBench.span("frame", bt0)
          ab = FrameBench.alloc_mark
          FrameBench.frame_done(commands.size,
            (Time.instant - bt0).total_nanoseconds.to_i64, gc_hits)
          FrameBench.alloc_report("frame_done", ab)
          {% if flag?(:gogc) %}
            # gogc: дедлайн-шаг планировщика в КОНЦЕ кадра (бюджет 0.5 мс —
            # остаток до vsync), нарезка major — по долгу (idle-слот)
            begin
              sched = Gogc::Scheduler.default
              sched.step(0.5)
              sched.idle_major if sched.pending_major? &&
                                   !Gcry.default_heap.incremental_in_progress?
            end
          {% end %}
          Egui::Phase.clear

          if (t0 = frame_t0) &&
             (slow_ms = (Time.instant - t0).total_milliseconds) > 100.0
            STDERR.puts "[frame] %8.3f SLOW full frame: %.0fms#{gc_hits > 0 ? " GC×#{gc_hits}" : ""}" %
              {dbg_now, slow_ms}
          elsif @@frame_debug && (t1 = frame_t0) &&
                (wheel_ms = (Time.instant - t1).total_milliseconds) >= 2.0 &&
                dbg_now - @@a_last_scroll < 0.5
            # Every full-frame duration (A-side worker): the wheel path
            # can only update content at 1/duration Hz, so anything
            # over the vsync period shows up as scroll judder. Only
            # wheel-driven frames log — mouse-move frames would flood.
            # Over-budget frames print red (missed 60 Hz), near-budget
            # yellow, so bad stretches are visible while scrolling.
            # GC×N — Boehm collections fired inside this frame's span:
            # a slow frame marked with it is a GC pause, not layout cost.
            if wheel_ms > 16.6
              Log.red "[A-frame] %8.3f full: %.1fms#{gc_hits > 0 ? " GC×#{gc_hits}" : ""}" % {dbg_now, wheel_ms}
            elsif wheel_ms > 8.0
              Log.yellow "[A-frame] %8.3f full: %.1fms#{gc_hits > 0 ? " GC×#{gc_hits}" : ""}" % {dbg_now, wheel_ms}
            else
              STDERR.puts "[A-frame] %8.3f full: %.1fms#{gc_hits > 0 ? " GC×#{gc_hits}" : ""}" % {dbg_now, wheel_ms}
            end
          end
        end

        # Composited scroll, resolved once per process (the Handle
        # gate re-checks env per call; this is the hot-loop cache for
        # the produce-time handshake below).
        @@composited : Bool = false

        # Adopt the render thread's applied scroll offsets into Memory
        # (before begin_frame — see produce_frame). Ids come from the
        # LAST frame's brackets (Painter#scroll_layer_ids): brackets
        # not rendered this frame simply don't adopt (their gesture
        # died with the layer). The velocity cells (id.child(3)/
        # child(6)) zero out so the Crystal-side glide can't fight the
        # render thread's fling.
        private def self.adopt_composited_offsets(app : Egui::App) : Nil
          ctx = app.ctx
          ctx.clear_composited_gestures
          return unless @@composited
          ids = ctx.painter.scroll_layer_ids
          return if ids.empty?
          offs = Slice(Float64).new(ids.size * 2)
          LibEguiCr.scroll_offsets(ids.to_unsafe, offs.to_unsafe, ids.size)
          ids.each_with_index do |v, i|
            x = offs[i * 2]
            y = offs[i * 2 + 1]
            next if x.nan? || y.nan?
            id = Egui::Id.new(v)
            ctx.memory.data.set_vec2(id, Egui::Vec2.new(x, y))
            ctx.memory.data.set_f64(id.child(3), 0.0)
            ctx.memory.data.set_f64(id.child(6), 0.0)
            ctx.add_composited_gesture(id)
          end
        end

        # Publish the frame's NON-composited scroll sinks as packet
        # blockers (rect/z in points; the render thread's wheel
        # hit-test forwards over them — textareas, terminals, plots).
        private def self.push_scroll_blockers(ctx : Egui::Context) : Nil
          return unless @@composited
          layers = ctx.painter.scroll_layer_ids
          ctx.memory.scroll_rects.each do |id, sink|
            next if layers.includes?(id.value)
            r = sink.rect
            LibEguiCr.pkt_blocker(r.min.x.to_f32, r.min.y.to_f32,
              r.width.to_f32, r.height.to_f32, sink.layer.z.to_f32,
              sink.can_v ? 1 : 0, sink.can_h ? 1 : 0)
          end
        end
      {% end %}

      # Win32 IFileDialog through the shim: the picker runs on its own
      # thread (own STA); this fiber sleep-polls it, so the scheduler
      # keeps serving the frame loop while the dialog is open — the
      # AsyncDialogs contract. Nil when the thread failed to start or
      # the user cancelled (empty path).
      private def self.native_file_dialog(save : Bool, multiple : Bool,
                                          title : String,
                                          filters : Array(String),
                                          directory : String?,
                                          default_name : String?) : String?
        # "name\0pattern\0" pairs, double-NUL terminated (shim format).
        filter = String.build do |s|
          unless filters.empty?
            pats = filters.join(";")
            s << "Files (#{pats})\0#{pats}\0"
          end
          s << "All files\0*.*\0"
        end
        handle = LibEguiCr.file_dialog_start(
          save ? 1 : 0, multiple ? 1 : 0,
          title.to_utf16, filter.to_utf16,
          (directory || "").to_utf16, (default_name || "").to_utf16)
        return nil if handle.null?
        begin
          until LibEguiCr.file_dialog_done(handle) != 0
            sleep 15.milliseconds
          end
          ptr = LibEguiCr.file_dialog_result(handle)
          len = 0
          while ptr[len] != 0
            len += 1
          end
          len.zero? ? nil : String.from_utf16(Slice.new(ptr, len))
        ensure
          LibEguiCr.file_dialog_free(handle)
        end
      end

      {% if flag?(:ios) %}
        # UIDocumentPickerViewController through the shim: present the
        # system Files browser (asCopy — the pick lands in the sandbox,
        # no security scope needed), then sleep-poll THIS fiber; Crystal
        # sleep yields the fiber only, and on_frame's pump_pass keeps
        # advancing it between frames, so the frame loop keeps rendering
        # while the picker is up. Called from the AsyncDialogs worker
        # fiber — blocking it alone is the contract. With *multiple* the
        # picker allows several picks and the result is newline-joined
        # paths (the multi wire format).
        private def self.ios_document_picker(filters : Array(String),
                                             multiple : Bool = false) : String?
          exts = filters.map { |f| f.starts_with?("*.") ? f[2..] : nil }.compact.join(",")
          mode = multiple ? 3 : 0
          return nil if LibEguiCr.docpick_start(mode, exts.to_unsafe, "".to_unsafe) != 0
          until LibEguiCr.docpick_done != 0
            sleep 20.milliseconds
          end
          ptr = LibEguiCr.docpick_take
          return nil if ptr.null?
          begin
            String.new(ptr)
          ensure
            LibEguiCr.docpick_free(ptr)
          end
        end
      {% end %}

      protected def self.on_init(skip_gl : Bool = false) : Nil
        {% if flag?(:android) %} egui_android_log("on_init: start") {% end %}
        # sg_setup + sgl_setup + the text pipelines are GL work: on the
        # detached path they belong to the render thread's init callback
        # (already run by the time we get here).
        unless skip_gl
          LibEguiCr.gfx_init
          LibEguiCr.text_pipeline_init
          # Present the backdrop before anything heavy runs (font
          # parsing, first app update + glyph bake): the mapped window
          # must not sit on an uninitialized framebuffer for the whole
          # startup. No-op on the detached path — the render thread
          # clears every pre-packet tick.
          LibEguiCr.present_clear
        end
        # Window icon first thing after the window exists (taskbar and
        # caption pick it up before the first paint).
        if (icon = @@icon) && !icon[:rgba].empty?
          Egui::SystemPorts::Window.set_icon(icon[:rgba], icon[:width], icon[:height])
        end
        app = @@app.not_nil!
        # Font backend: prefer FreeType (real hinting), fall back to the
        # built-in monospace stub. Candidates come from the Fonts system
        # port (per-platform). A font installed via select_fonts BEFORE
        # run (e.g. an app's monospace face) wins — don't clobber it
        # with the default.
        if Egui::NoopFonts.selected?
          # Renderer selection (EGUI_NOFONTS=1): skip the scan/load —
          # the Context serves the NOOP stack for every slot anyway
          # (see NoopFonts and Context#fonts_for).
          app.ctx.fonts = Egui::NoopFonts.instance
        elsif (preselected = @@fonts)
          app.ctx.fonts = preselected
          # A pre-run select_fonts picked variant/mono slots it could
          # not install anywhere (no @@app existed yet): propagate
          # them into the ctx now — the measure side (Context#fonts_for)
          # reads them here, the draw side off the registry's own slots.
          app.ctx.mono_fonts = @@mono_fonts
          app.ctx.bold_fonts = @@bold_fonts
          app.ctx.italic_fonts = @@italic_fonts
          app.ctx.bold_italic_fonts = @@bold_italic_fonts
        else
          # The system scan's text faces ship none of the symbols the
          # UI draws (✕ in captions/dialogs, ✓ ▾ in widgets) — chain
          # the bundled symbol faces behind them, the same fallback
          # #materialize_font gives one-file deferred stacks. Empty on
          # a device with no assets/fonts: the scan stays as-is.
          font_paths = Egui::SystemPorts::Fonts.search_paths +
                        symbol_fallback_faces
          if font = fonts_from_system(font_paths, shared_atlas)
            @@fonts = font
            @@all_stacks_cache = nil
            app.ctx.fonts = font
          else
            STDERR.puts "egui-cr: no system font found (tried #{font_paths.first} …)"
            app.ctx.fonts = Egui::MonospaceFonts.new
          end
        end
        # Named stacks registered before #run land in the Context now.
        @@named_fonts.each do |name, fonts|
          app.ctx.register_font_family(name, fonts)
        end
        # System font families: names from a cheap name-table scan (no
        # font parsing at startup — see SystemPorts::Fonts), the stacks
        # themselves deferred until a family is first picked. The ctx
        # measure side and the draw side share one materialized stack
        # per family through materialize_font's memo.
        app.ctx.font_loader = ->(paths : Array(String)) : Egui::Fonts? {
          materialize_font(paths)
        }
        # Cut stacks (the CSS weight axis) register at runtime, long
        # after this scan — route them into the backend registry too
        # so TextCmds naming them resolve (see Context#cut_stack).
        app.ctx.font_register = ->(name : String, paths : Array(String)) {
          register_deferred_font(name, paths)
        }
        Egui::SystemPorts::Fonts.installed_families.each do |name, path|
          next if @@named_fonts.has_key?(name) ||
                  @@deferred_fonts.has_key?(name)
          register_deferred_font(name, [path])
        end
        app.ctx.textures = SokolTextureRegistry.new
        app.ctx.shaders = SokolShaderRegistry.new
      end

      # Default font-backend chain, shared by on_init, examples and
      # benches: the freetype-cr port (pure Crystal, what release
      # ships). Dev builds with C_EXTENSIONS enabled accelerate through
      # the C-FFI FreeType first — same glyphs, faster bake under debug
      # codegen. `atlas` nil — the default — bakes into the registry's
      # SHARED glyph atlas: one GPU texture for every stack the process
      # creates (five app faces used to cost five separate atlases).
      # An explicit atlas bakes privately (specs, standalone tools).
      def self.fonts_from_system(paths : Array(String),
                                 atlas : GlyphAtlas? = nil) : AtlasFonts?
        atlas = shared_atlas unless atlas
        {% if Egui::Driver::C_EXTENSIONS %}
          FreetypeFonts.from_system(paths, atlas) ||
            CrystalFonts.from_system(paths, atlas)
        {% else %}
          CrystalFonts.from_system(paths, atlas)
        {% end %}
      end

      # The EGUI_BENCH HUD's backend stack (see #fonts_for_cmd): the
      # bundled Noto face, riding the registry's shared atlas like any
      # other stack — the atlas is registry-owned, so the HUD survives
      # EGUI_NOFONTS and app font swaps regardless. Built lazily on the
      # first HUD text command. Public because FrameBench's MEASURE side
      # (hud_width) resolves the same stack the draw does — measure must
      # equal draw, see there.
      @@bench_hud_stack : AtlasFonts? = nil

      def self.bench_hud_stack : AtlasFonts?
        # Cache-first INCLUDING THE FAILURE: the face paths are
        # BUILD-HOST paths baked at compile time — on a device
        # (Android/iOS: the sandbox carries no framework font dir) the
        # load RETURNS NIL, and a success-only cache re-attempted it on
        # EVERY text command forever — File.dirname/File.join/CrystalFonts
        # parse per TextCmd per frame, ~1270 calls and ~70 KB per
        # steady window on the phone (caught by the alloc log; the
        # desktop never sees it because the load succeeds once — THE
        # desktop/android behavior difference). One attempt, then the
        # nil stands (fonts_for_cmd degrades to the primary stack).
        # The 0→1 latch is an Int32: an uninitialized Bool read is UB
        # the optimizer may fold (a Bool memo silently never fired —
        # the storm survived the first fix); the Int read is stable,
        # the same trick as AllocLog's @@state.
        if @@bench_hud_state == 0
          @@bench_hud_state = 1
          # Same fallback faces as install_bundled_fonts chains: the
          # HUD's own text uses ≈ (the fps lines) — the text face
          # ships no math operators, so without the chain the overlay
          # logs .notdef.
          dir = File.dirname(FrameBench::FONT_PATH)
          @@bench_hud_stack = fonts_from_system([FrameBench::FONT_PATH,
                                                 File.join(dir, "NotoSansSymbols2-Regular.ttf"),
                                                 File.join(dir, "NotoSansMath-Arrows-Regular.ttf")])
        end
        @@bench_hud_stack
      end

      @@bench_hud_state = uninitialized Int32

      # The one glyph atlas the backend's stacks bake into (see
      # @@shared_atlas) — created lazily so a headless use of this
      # module (specs) never allocates even the 1 MiB starting buffer;
      # it grows on demand (see GlyphAtlas).
      private def self.shared_atlas : GlyphAtlas
        @@shared_atlas ||= GlyphAtlas.new(ATLAS_START)
      end

      # Every stack the registry knows: the primary/mono/variant slots,
      # the app-registered named stacks and every materialized deferred
      # family. What the registry-level atlas reset and the per-frame
      # scale sync iterate. CACHED (zero-alloc floor): the concat chain
      # ([slots].concat(named.values).concat(materialized.values.compact))
      # built ~8 arrays of garbage every frame; the cache is dropped
      # (nil) at every registry mutation — select_fonts, the init slot
      # pick, register_font, the deferred materialize/re-pick paths and
      # evict_stale_stacks.
      @@all_stacks_cache : Array(Egui::Driver::AtlasFonts)? = nil

      private def self.all_stacks : Array(Egui::Driver::AtlasFonts)
        (cache = @@all_stacks_cache) || rebuild_all_stacks
      end

      private def self.rebuild_all_stacks : Array(Egui::Driver::AtlasFonts)
        @@all_stacks_cache = [@@fonts, @@mono_fonts, @@bold_fonts,
          @@italic_fonts, @@bold_italic_fonts].concat(@@named_fonts.values)
          .concat(@@materialized.values.compact).compact
      end

      # Swap the active font backend at runtime (e.g. a preview app
      # toggling between the C FreeType and the Crystal port). The new
      # backend's atlas is uploaded and bound on the next frame.
      # `mono:` optionally installs a SECOND stack (Context#mono_fonts)
      # for TextCmd family "monospace" — terminal grids, code. Nil
      # (default) keeps mono text on the primary stack.
      # `bold:`/`italic:`/`bold_italic:` install the primary stack's REAL
      # variant faces (Context#bold_fonts & co) — what TextCmd bold /
      # italic flags draw and measure through. A nil variant is no
      # emulation: the base stack's real glyphs serve the text.
      def self.select_fonts(font : AtlasFonts, mono : AtlasFonts? = nil,
                            bold : AtlasFonts? = nil,
                            italic : AtlasFonts? = nil,
                            bold_italic : AtlasFonts? = nil) : Nil
        @@fonts = font
        @@mono_fonts = mono
        @@bold_fonts = bold
        @@italic_fonts = italic
        @@bold_italic_fonts = bold_italic
        @@all_stacks_cache = nil
        app = @@app
        return unless app
        app.ctx.fonts = font
        app.ctx.mono_fonts = mono
        app.ctx.bold_fonts = bold
        app.ctx.italic_fonts = italic
        app.ctx.bold_italic_fonts = bold_italic
      end

      # The repo-bundled faces (assets/fonts — Noto Sans, SIL OFL) as
      # the app's primary stack with REAL variant faces: SemiBold
      # serves every CSS font_weight >= 600, the oblique cuts the
      # italic runs. NotoSansSymbols2 rides every stack as a FALLBACK
      # face (the chain scan in CrystalFonts/FreetypeFonts): the text
      # faces cover Latin/Cyrillic/Greek but none of the geometric
      # shapes the widgets draw — tree/collapsing arrows ▾ U+25BE /
      # ▸ U+25B8, ✓, ° — which used to render as .notdef. A second
      # fallback, the Arrows+Math subset of NotoSansMath (U+2190–
      # U+22FF, ↑ ↓ → … plus the Mathematical Operators block —
      # ≈ ≤ ≥ ≠ ∑ √ ∞), covers the blocks neither the text faces nor
      # Symbols2 ship. The engine
      # never emulates a weight — without an installed bold face the
      # whole UI renders one cut (the plain system scan on macOS picks
      # a lone SFNS.ttf). One line an app calls BEFORE #run (on_init
      # and the headless shots both pick a pre-selected stack up
      # first). A missing regular file keeps the driver's default
      # system-scan stack; a missing variant or symbols file degrades
      # to the base/text-only faces (see #select_fonts).
      def self.install_bundled_fonts : Nil
        dir = File.expand_path("../../../assets/fonts", __DIR__)
        symbols = File.join(dir, "NotoSansSymbols2-Regular.ttf")
        arrows = File.join(dir, "NotoSansMath-Arrows-Regular.ttf")
        regular = fonts_from_system(
          [File.join(dir, "NotoSans-Regular.ttf"), symbols, arrows])
        unless regular
          STDERR.puts "egui-cr: assets/fonts/NotoSans-Regular.ttf not found — keeping the system font"
          return
        end
        bold = fonts_from_system(
          [File.join(dir, "NotoSans-SemiBold.ttf"), symbols, arrows])
        italic = fonts_from_system(
          [File.join(dir, "NotoSans-Italic.ttf"), symbols, arrows])
        bold_italic = fonts_from_system(
          [File.join(dir, "NotoSans-SemiBoldItalic.ttf"), symbols, arrows])
        select_fonts(regular, bold: bold, italic: italic,
          bold_italic: bold_italic)
      end

      # Register a NAMED font stack (`Context#font_families`): a widget
      # group whose style sets `font_family: name` measures and draws
      # through it. Callable before #run (the name lands in the class
      # registry here and in the Context once the app exists). The
      # names "monospace" and "system" are reserved — they install the
      # mono/primary slots instead of an extra stack.
      def self.register_font(name : String, fonts : AtlasFonts) : Nil
        @@named_fonts[name] = fonts
        @@all_stacks_cache = nil
        @@app.try &.ctx.register_font_family(name, fonts)
      end

      # Register a system-scan family: the NAME lands in the catalogs
      # now (Context#deferred_font_paths / #font_family_catalog and the
      # backend's own registry); the stack parses on first use. The
      # reserved names are not deferrable.
      def self.register_deferred_font(name : String, paths : Array(String)) : Nil
        return if name == "system" || name == "monospace"
        @@deferred_fonts[name] = paths
        @@app.try &.ctx.register_deferred_font(name, paths)
      end

      # Materialize a deferred family's stack through the standard
      # backend chain, memoized per file (see @@materialized) and baked
      # into the registry's shared glyph atlas. Evictable by LRU (see
      # #evict_stale_stacks) — a re-pick simply re-parses the file.
      #
      # A ONE-FILE stack rides the bundled symbol fallback faces behind
      # it — the same two #install_bundled_fonts chains into its app
      # stacks. Cut stacks ("wght:<path>", what a .bold RichText
      # resolves through on the weight axis) and the one-file system
      # families carry no chain of their own, so the symbols the UI
      # draws (the braille spinner ⠋, tree arrows ▾, ✓) would render as
      # .notdef through them — a bold spinner logged one warning per
      # braille codepoint. Metrics still come from the stack's own
      # primary face; the fallbacks only fill the glyphs it lacks.
      private def self.materialize_font(paths : Array(String)) : Egui::Driver::AtlasFonts?
        key = paths.first? || return nil
        unless @@materialized.has_key?(key)
          stack = paths
          if paths.size == 1 &&
             !(extra = symbol_fallback_faces.reject { |p| p == paths.first }).empty?
            stack = paths + extra
          end
          @@materialized[key] = fonts_from_system(stack, shared_atlas)
          @@all_stacks_cache = nil
        end
        @@materialized[key]
      end

      # The bundled symbol faces a one-file deferred stack chains (see
      # #materialize_font). Empty on a device whose sandbox ships no
      # assets/fonts (Android) — stacks stay exactly as registered.
      @@symbol_fallback_faces : Array(String)? = nil

      private def self.symbol_fallback_faces : Array(String)
        @@symbol_fallback_faces ||= begin
          dir = File.expand_path("../../../assets/fonts", __DIR__)
          ["NotoSansSymbols2-Regular.ttf", "NotoSansMath-Arrows-Regular.ttf"]
            .map { |f| File.join(dir, f) }
            .select { |p| File.exists?(p) }
        end
      end

      # The stack a TextCmd's family resolves to (the backend twin of
      # `Context#fonts_for`): nil or the reserved "system" → primary,
      # "monospace" → the mono stack, a registered name → that stack,
      # a deferred name → its materialized stack (loaded right here on
      # first draw), anything else → primary (a typo degrades to the
      # default). The primary then shifts to a REAL variant face when
      # the cmd is bold/italic and one is installed (nil variants are
      # no emulation — the base stack's own glyphs serve the text).
      private def self.fonts_for_cmd(cmd : Egui::TextCmd) : AtlasFonts?
        # The EGUI_BENCH HUD's reserved family: its own stack, built
        # lazily from the bundled Noto face (the same file the C-side
        # bake uses — scripts/make_bench_font.py), on a PRIVATE atlas.
        # Resolved BEFORE the EGUI_NOFONTS check so the HUD keeps its
        # numbers on screen in every renderer mode. The face is a
        # BUILD-HOST path baked at compile time — on a device (Android:
        # framework dir absent, the sandbox only carries pushed assets)
        # it can't load; a nil stack here used to silently DROP every
        # HUD text command (the panel painted, the numbers didn't —
        # "text not rendering in the overlay"). Degrade to the primary
        # stack instead: measured (Context#fonts_for) and drawn through
        # the same face, so the HUD stays readable on every platform.
        return bench_hud_stack || @@fonts if cmd.family == FrameBench::FONT_FAMILY
        # Renderer selection (EGUI_NOFONTS=1): nil — every other text
        # command rasterizes and emits nothing (paint_text returns on
        # a nil stack, the touch pass skips it).
        return nil if Egui::NoopFonts.selected?
        stack = case family = cmd.family
                when nil
                  @@fonts
                when "monospace"
                  # select_fonts installs the mono SLOT; register_font may
                  # instead register "monospace" as a NAMED family — honor
                  # both before degrading to the primary face.
                  @@mono_fonts || @@named_fonts["monospace"]? || @@fonts
                when "system"
                  @@fonts
                else
                  # A single name or a CSS font-family STACK
                  # ("Poppins, sans-serif"): the first name that
                  # resolves wins — #resolve_cmd_family, the backend
                  # twin of Context#css_family_stack. nil = the
                  # primary, the CSS last-resort.
                  resolve_cmd_family(family) || @@fonts
                end
        # Variant faces exist for the PRIMARY stack only: named stacks
        # (fontbrowser rows, app-registered families) are exact files
        # and draw as loaded, whatever flags the run carries.
        return stack unless stack.same?(@@fonts) || stack.nil?
        if cmd.bold? && cmd.italic?
          @@bold_italic_fonts || @@bold_fonts || @@italic_fonts || stack
        elsif cmd.bold?
          @@bold_fonts || stack
        elsif cmd.italic?
          @@italic_fonts || stack
        else
          stack
        end
      end

      # The stack a TextCmd's family string names: a single family or a
      # CSS font-family stack ("Poppins, sans-serif"). Per
      # comma-separated name (quotes stripped): an exact registry hit,
      # a deferred family (materialized right here), a
      # case-insensitive pass over both registries, then the shared CSS
      # alias table (Context::FONT_FAMILY_ALIASES — sans/serif → the
      # primary, mono → the mono slot). The first hit wins; a name that
      # fails to materialize falls through to the next one (CSS
      # fallback semantics); nothing resolves → nil (the caller's
      # primary). Mirrors Context#css_family_stack on the draw side —
      # the two must stay in sync, a stack that only the measure side
      # parses draws in the primary while measuring wide.
      # Font-family resolution memo (m2-gc): the family STRING of a
      # TextCmd is identical frame after frame, but the CSS-list parse
      # below (split/strip/quote-unwrapping/downcase + the linear
      # case-insensitive scans) allocates on EVERY call — that was
      # ~200k allocations / ~13 MB per run on the phone (the #1 engine
      # allocator of the android alloc log; desktop pays it too, just
      # fewer visible rows). Two maps: resolved stacks, and known-nil
      # strings (a nil resolution must also be memoized or every miss
      # re-parses forever). Materialization side effects stay in the
      # miss path — a memoized hit returns the same stack.
      @@family_memo = {} of String => Egui::Driver::AtlasFonts
      @@family_nil_memo = Set(String).new

      private def self.resolve_cmd_family(family : String) : AtlasFonts?
        if (hit = @@family_memo[family]?)
          return hit
        end
        return nil if @@family_nil_memo.includes?(family)
        resolved = resolve_cmd_family_uncached(family)
        if resolved
          @@family_memo.clear if @@family_memo.size >= 4096
          @@family_memo[family] = resolved
        else
          @@family_nil_memo.clear if @@family_nil_memo.size >= 4096
          @@family_nil_memo << family
        end
        resolved
      end

      private def self.resolve_cmd_family_uncached(family : String) : AtlasFonts?
        family.split(',') do |raw|
          name = raw.strip
          if (name.starts_with?('"') && name.ends_with?('"')) ||
             (name.starts_with?('\'') && name.ends_with?('\''))
            name = name[1...-1].strip
          end
          next if name.empty?
          if (named = @@named_fonts[name]?)
            return named
          elsif (paths = @@deferred_fonts[name]?)
            if (real = materialize_font(paths))
              @@named_fonts[name] = real
              @@all_stacks_cache = nil
              return real
            end
            @@deferred_fonts.delete(name)
          else
            dn = name.downcase
            if (hit = @@named_fonts.find { |k, _| k.downcase == dn })
              return hit[1]
            elsif (dpaths = @@deferred_fonts.find { |k, _| k.downcase == dn })
              if (real = materialize_font(dpaths[1]))
                @@named_fonts[dpaths[0]] = real
                @@all_stacks_cache = nil
                return real
              end
              @@deferred_fonts.delete(dpaths[0])
            elsif (slot = Egui::Context::FONT_FAMILY_ALIASES[dn]?)
              return slot == :mono ? (@@mono_fonts || @@fonts) : @@fonts
            end
          end
        end
        nil
      end

      # Last pointer position reported to egui (window-local points);
      # zero before any pointer event. Ports use it when they need to
      # synthesize input (see WindowPort#hand_off_release).
      def self.last_pointer_pos : Egui::Pos2
        @@app.try &.ctx.input.pointer_pos || Egui::Pos2.zero
      end

      # 8-bit alpha mask of an image file (255 = opaque pixel), the
      # input for SystemPorts::Window.set_shape (e.g. the splash PNG).
      # Nil when the file cannot be decoded. The C-side buffer is
      # copied into a Crystal Bytes and freed.
      def self.image_alpha_mask(path : String) : NamedTuple(mask: Bytes, width: Int32, height: Int32)?
        w = uninitialized Int32
        h = uninitialized Int32
        ptr = LibEguiCr.image_alpha_mask(path.to_unsafe, pointerof(w), pointerof(h))
        return nil unless ptr
        count = (w.to_i64 * h.to_i64).to_i32
        mask = Bytes.new(count) { |i| ptr[i] }
        LibEguiCr.mem_free(ptr)
        {mask: mask, width: w, height: h}
      end

      # Queue a synthetic input event for the next frame's RawInput
      # (ports that take over the event stream — native window drags —
      # use it to close interactions the platform no longer reports).
      def self.inject_event(event : Egui::Event) : Nil
        @@events << event
      end

      protected def self.on_event(type : Int32, mx : Float32, my : Float32,
                                  sx : Float32, sy : Float32, mods : UInt32,
                                  btn : UInt32, key : UInt32,
                                  chr : UInt32) : Nil
        translate_event(type, mx, my, sx, sy, mods, btn, key, chr, nil)
      end

      # sokol event tuple → Egui::Event, shared by the legacy callback
      # (#on_event) and the detached loop's ring drain (#drain_events).
      # `payload` carries the dropped-files path list on the detached
      # path; nil on legacy (the paths are queried through sapp then).
      # The backend's pixels_per_point source: sokol's dpi scale on
      # desktop, the shim's density probe on Android (sokol returns 1.0
      # there, which would render the UI at mdpi size on 400+dpi panels).
      # Flag-conditional so desktop binaries keep referencing only
      # sapp_dpi_scale — the prebuilt libegui_cr_sokol.a may not contain
      # the newer egui_cr_dpi_scale symbol.
      protected def self.dpi_scale : Float32
        {% if flag?(:android) %}
          LibEguiCr.android_dpi_scale
        {% else %}
          LibEguiCr.sapp_dpi_scale
        {% end %}
      end

      # The event bus's px→points scale — exactly what the event
      # delivery path divides by (see on_event). Touch-replay
      # injections (ScrollRecorder touch_pos, and the pump's
      # record-back) must use this, NOT Display.dpr: on android dpr is
      # nil and raw px would land outside the points UI.
      def self.input_scale : Float64
        dpi_scale.to_f64
      end

      # Platform safe-area insets in points for this frame — the
      # src/c_extensions/sokol_shim.c detector (UIKit safeAreaInsets on iOS,
      # WindowInsets via JNI on Android). nil on desktops: the no-op
      # there, RawInput.safe_area stays unset and Context keeps a
      # manual value (or the zero default).
      private def self.poll_safe_area : Egui::SafeArea?
        {% if flag?(:ios) || flag?(:android) %}
          t = uninitialized Float32; r = uninitialized Float32
          b = uninitialized Float32; l = uninitialized Float32
          LibEguiCr.safe_area(pointerof(t), pointerof(r),
            pointerof(b), pointerof(l))
          Egui::SafeArea.new(t.to_f64, r.to_f64, b.to_f64, l.to_f64)
        {% else %}
          nil
        {% end %}
      end

      # On-screen keyboard height in points for this frame (0 = hidden) —
      # the backend probe (src/c_extensions/sokol_shim.c: IME insets via JNI on
      # Android, UIKeyboard notifications on iOS). nil on desktops: the
      # no-op there leaves RawInput.keyboard_height unset and a manual
      # Context#keyboard_height= stays authoritative.
      private def self.poll_keyboard_height : Float64?
        {% if flag?(:ios) || flag?(:android) %}
          LibEguiCr.keyboard_height.to_f64
        {% else %}
          nil
        {% end %}
      end

      # OS accessibility prefs for this frame (src/c_extensions/sokol_shim.c
      # detector). nil on desktops: the no-op there leaves
      # RawInput.font_scale/reduced_motion unset and a manual
      # Context#font_scale= / #reduced_motion= stays authoritative.
      private def self.poll_system_prefs : {Float64, Bool}?
        {% if flag?(:ios) || flag?(:android) %}
          s = uninitialized Float32; rm = uninitialized Int32
          LibEguiCr.system_prefs(pointerof(s), pointerof(rm))
          {s.to_f64, rm != 0}
        {% else %}
          nil
        {% end %}
      end

      # Android gesture navigation for this frame: true while the OS
      # owns the side edges (the system-gestures probe push). nil on
      # everything else: RawInput.system_gesture_nav stays unset and a
      # manual Context#system_gesture_nav= stays authoritative.
      private def self.poll_system_gesture_nav : Bool?
        {% if flag?(:android) %}
          LibEguiCr.android_system_gesture_nav != 0
        {% else %}
          nil
        {% end %}
      end

      protected def self.translate_event(type : Int32, mx : Float32,
                                         my : Float32, sx : Float32,
                                         sy : Float32, mods : UInt32,
                                         btn : UInt32, key : UInt32,
                                         chr : UInt32,
                                         payload : Void*) : Nil
        # iOS idle pause: any input brings the display link back BEFORE the
        # frame that processes it — UIKit delivers touches while the link is
        # paused, the frames do not. On the legacy loop this callback runs
        # on the main thread (the event delivery thread) and the pause-off
        # is direct; on the detached loop it runs on the A worker — the C
        # side hops to the main queue (and sh_rt_event_cb has unpaused
        # synchronously already).
        {% if flag?(:ios) %}
          LibEguiCr.ios_pause(0)
        {% end %}
        # Live touch recording (scroll-oracle): capture the finger
        # stream in RAW screen px — the native MotionEvent capture's
        # coordinate space — BEFORE the points division below. Only
        # finger events (the SH_EVENT_TOUCH_BASE marker); the injected
        # replay events are recorded by the A-loop pump instead.
        if ScrollRecorder.recording? && ScrollRecorder.kind == :touch &&
           type >= 200
          action = case type - 200
                   when MOUSE_DOWN then ScrollRecorder::TOUCH_DOWN
                   when MOUSE_UP   then ScrollRecorder::TOUCH_UP
                   when MOUSE_MOVE then ScrollRecorder::TOUCH_MOVE
                   else                 -1
                   end
          if action >= 0
            ScrollRecorder.record_touch_event(mx.to_f64, my.to_f64, action)
          end
        end
        # sokol reports pointer positions in framebuffer pixels (macOS
        # multiplies by the backing scale); the UI works in points
        # (sapp_width), like upstream egui's pixels_per_point conversion.
        if (scale = dpi_scale) > 1.0f32
          mx /= scale
          my /= scale
        end
        # The touch shims re-emit finger events as MOUSE_* with the
        # SH_EVENT_TOUCH_BASE marker (200) added to the type — strip it
        # and flag the Event so gesture routing can tell finger from
        # mouse (slop, drag-vs-scroll; see InputState#touch_pointer?).
        from_touch = type >= 200
        type -= 200 if from_touch
        if @@frame_debug && type != MOUSE_MOVE
          STDERR.puts "[event] %8.3f type=#{type} btn=#{btn} key=#{key} chr=#{chr}" %
                      dbg_now
        end
        case type
        when MOUSE_MOVE
          @@dbg_moves += 1 if @@frame_debug
          # A --screenshot capture ignores the real pointer: the window pops
          # up under the cursor and the widget beneath it gets a hover, so
          # the shot would depend on where the mouse happened to be (the
          # checkpoint compare caught a sidebar row lit in one run and not
          # in the next). The pointer stays at its initial position.
          unless @@screenshot_path
            @@events << Egui::Event.pointer_moved(Egui::Pos2.new(mx, my),
              from_touch: from_touch)
          end
        when MOUSE_DOWN
          # sapp mouse_button: 0 = left, 1 = right, 2 = middle, 3/4 =
          # X1/X2 side buttons (mouse back/forward — the egui-cr sokol
          # patch maps X11 buttons 8/9 onto them). Secondary drives
          # context menus (Response#context_menu); middle and X1/X2
          # carry no primary-click role (InputState ignores middle;
          # X1 is the page-back navigation gesture).
          button = case btn
                   when 1 then PointerButton::Secondary
                   when 2 then PointerButton::Middle
                   when 3 then PointerButton::Extra1
                   when 4 then PointerButton::Extra2
                   else        PointerButton::Primary
                   end
          @@events << Egui::Event.pointer_pressed(Egui::Pos2.new(mx, my), button,
            from_touch: from_touch)
        when MOUSE_UP
          button = case btn
                   when 1 then PointerButton::Secondary
                   when 2 then PointerButton::Middle
                   when 3 then PointerButton::Extra1
                   when 4 then PointerButton::Extra2
                   else        PointerButton::Primary
                   end
          @@events << Egui::Event.pointer_released(Egui::Pos2.new(mx, my), button,
            from_touch: from_touch,
            cancelled: (mods & TOUCH_CANCEL_MOD) != 0)
        when MOUSE_SCROLL
          # sapp reports scroll_y > 0 for wheel-up; egui.cr's convention
          # is positive = content scrolls down → negate. The shim marks
          # precise deltas (0x10), the gesture phase (0x40) and the OS
          # momentum tail (0x20). Every precise event — gesture or
          # momentum — is applied 1:1 with no kinetic extrapolation:
          # macOS already emits a complete, vsync-paced stream and
          # cancels the tail itself on the next touch, so native-style
          # inertia and instant reversals both come for free. Discrete
          # notch wheels (Windows/Linux, USB mice) keep the kinetic
          # path; EGUI_SCROLL_MOMENTUM=0 drops the tail for a
          # stop-on-lift feel.
          momentum = (mods & 0x20) != 0
          gesture = (mods & 0x40) != 0
          precise = (mods & 0x10) != 0
          ScrollRecorder.record_event(sy, sx, precise, momentum, gesture)
          @@a_last_scroll = dbg_now
          if ENV["EGUI_SCROLL_DEBUG"]?
            marker = gesture ? " (phase)" : (momentum ? " (momentum)" : "")
            puts "SCROLL sy=#{sy} sx=#{sx}#{marker}"
            now = dbg_now
            gap = now - (@@scroll_dbg_last || 0.0)
            STDERR.puts "[scroll] %8.3f sy=%+.4f sx=%+.4f gap=%.1fms%s" %
                        {now, sy, sx, gap * 1000.0, marker}
            @@scroll_dbg_last = now
          end
          return if momentum && !gesture && ENV["EGUI_SCROLL_MOMENTUM"]? == "0"
          @@events << Egui::Event.scroll(Egui::Vec2.new(sx, -sy), precise,
            gesture: gesture, momentum: momentum,
            ended: (mods & 0x80) != 0, began: (mods & 0x800) != 0)
        when PINCH
          # The shim's touch pinch mapping: mx/my = the two-finger
          # centroid (fb px → points above), sx = the zoom factor.
          @@events << Egui::Event.zoom(sx.to_f64, Egui::Pos2.new(mx, my))
        when KEY_DOWN, KEY_UP
          # sapp fires KEY_* plus a separate CHAR event for text. The
          # modifier keys (sokol 340..347) are forwarded TOO — they are
          # KeyCode members, and their events carry the fresh modifier
          # mask, so a bare Ctrl/Shift press updates
          # InputState.modifiers immediately (hover affordances like
          # go-to-definition links key off it). Modifier presses
          # produce no CHAR, so nothing double-fires.
          code = Egui::KeyCode.from_value?(key)
          return unless code
          modifiers = Egui::Modifiers.from_mask(mods)
          if type == KEY_DOWN
            @@events << Egui::Event.key_pressed(code, modifiers)
            {% if flag?(:ios) %}
              # sokol's on-screen keyboard reports Space only as
              # KEY_DOWN (its textfield delegate skips the CHAR event
              # for c <= 32) — synthesize the text event so focused
              # text widgets insert the space.
              @@events << Egui::Event.text_input(" ") if key == 32
            {% end %}
          else
            @@events << Egui::Event.key_released(code, modifiers)
          end
        when CHAR
          # sapp char_code is a Unicode codepoint; skip surrogates.
          # Control chars (including DEL) are dropped as well: the macOS
          # keyDown path reports Enter/Backspace here as \r / \x7F while
          # the KEY_DOWN event already carries them (win32/x11 filter
          # these out) — keeping the text copy would make focused
          # consumers like the terminal double-fire the key.
          if (chr >= 0x20 && chr != 0x7F && chr < 0xD800) ||
             (chr >= 0xE000 && chr < 0x110000)
            @@events << Egui::Event.text_input(chr.unsafe_chr.to_s)
          end
        when FILES_DROPPED
          if payload
            # Detached path: the render thread copied the paths out of
            # sokol's drop buffer; layout is {int count; char* paths[8]}.
            count = payload.as(Int32*).value
            base = (payload.as(UInt8*) + 8).as(Pointer(Pointer(UInt8)))
            paths = Array(String).new(count) do |i|
              p = base[i]
              p ? String.new(p) : ""
            end
            @@events << Egui::Event.dropped_files(paths)
            {% if flag?(:linux) || flag?(:win32) || (flag?(:darwin) && !flag?(:ios)) %}
              LibEguiCr.drop_payload_free(payload)
            {% end %}
          else
            # sokol_app collects the paths before the event fires; query
            # them through the sapp drop API (valid until the next drop).
            count = LibEguiCr.sapp_get_num_dropped_files
            paths = Array(String).new(count) do |i|
              ptr = LibEguiCr.sapp_get_dropped_file_path(i)
              ptr ? String.new(ptr) : ""
            end
            @@events << Egui::Event.dropped_files(paths)
          end
        when RESIZED
          # screen_rect is rebuilt from sapp_width/height each active
          # frame; the event just marks the frame non-idle. The aspect
          # crossing (portrait ↔ landscape) is the desktop's rotation
          # event — synthesized here so the Events port works on every
          # platform; mobile bridges report the OS's exact value
          # through their pumps instead.
          @@events << Egui::Event.new(:window_resized)
          sync_orientation
        when FOCUSED
          @@focused = true
          # A hidden window cannot hold focus — FOCUSED means the window
          # is back on screen (a dock/taskbar click after close-to-tray,
          # on paths that bypass Window.show). Clear the recorded state
          # and notify, exactly like an explicit #show. Window.show
          # (the built-in tray toggle, an app call) already recorded and
          # reported the transition — only the bypassing paths raise
          # the event here.
          if @@window_hidden
            @@window_hidden = false
            if Egui::SystemPorts::Window.hidden?
              Egui::SystemPorts::Window.hidden = false
              Egui::SystemPorts::Events.enqueue(
                Egui::SystemPorts::Events::VisibilityChanged.new(false))
            end
          end
          # no-op otherwise — the IME state was reset on the matching
          # UNFOCUSED
        when UNFOCUSED
          @@focused = false
          {% if flag?(:android) %}
            # The system hides the soft keyboard when the window loses
            # focus (app switch, home, a dialog on top) — reset the IME
            # bridge so it matches reality: drop the show/hide debounce
            # (otherwise a tap into the SAME field never re-fires show),
            # clear the shim's shown flag (BACK arbitration) and drop
            # the widget's keyboard focus — native apps also require a
            # fresh tap on the field after coming back.
            @@ime_last = {false, TextInputKind::Plain, TextInputAction::Done}
            @@ime_ed_last = {"", 0, -1}
            LibEguiCr.android_ime_set_state(0, 0, 0)
            @@app.try &.ctx.memory.focus.clear
          {% end %}
        when ICONIFIED
          @@iconified = true
        when RESTORED
          @@iconified = false
        when QUIT_REQUESTED
          # Close-to-tray: the shim swallowed the quit and hid the
          # window SYNCHRONOUSLY in the event callback (sapp_cancel_
          # quit only works there — see sh_intercept_close) when the
          # tray gate is on; this drained event is then the "window
          # was hidden" notification, not a quitting app's last gasp.
          # Without the tray the app is exiting anyway — nothing to
          # record.
          if hide_on_close_effective?
            @@window_hidden = true
            Egui::SystemPorts::Window.hidden = true
            Egui::SystemPorts::Events.enqueue(
              Egui::SystemPorts::Events::VisibilityChanged.new(true))
          elsif @@block_quit_synced
            # Refuse-quit (see sync_block_quit): the shim cancelled the
            # quit — background tasks keep the process alive. Tell the
            # app the close was refused so it can explain; pending?
            # forces the full frame that drains the event.
            Egui::SystemPorts::Events.enqueue(
              Egui::SystemPorts::Events::QuitRefused.new)
          end
        end
      end

      # Re-derive the Screen orientation from the window aspect; the
      # portrait ↔ landscape crossing enqueues a RotationChanged (the
      # first report only records state — no event for "initial").
      private def self.sync_orientation : Nil
        w = LibEguiCr.sapp_width
        h = LibEguiCr.sapp_height
        return if w <= 0 || h <= 0
        orientation = w >= h ? Egui::Orientation::Landscape : Egui::Orientation::Portrait
        return if Egui::SystemPorts::Screen.orientation == orientation
        Egui::SystemPorts::Screen.orientation = orientation
        Egui::SystemPorts::Events.enqueue(
          Egui::SystemPorts::Events::RotationChanged.new(orientation))
      end

      # Poll the live fullscreen mode into the Window port's recorded
      # state; the crossing enqueues a FullscreenChanged. Polled EVERY
      # frame, not just on RESIZED: native toggles (Esc out of macOS
      # fullscreen, a WM hotkey) bypass this port entirely, so the live
      # answer is the only source of truth. Same first-report contract
      # as #sync_orientation: the initial value records state only.
      private def self.sync_fullscreen : Nil
        fs = LibEguiCr.fullscreen_q_rt != 0
        return if @@last_fullscreen == fs
        first = @@last_fullscreen.nil?
        @@last_fullscreen = fs
        Egui::SystemPorts::Window.fullscreen = fs
        unless first
          Egui::SystemPorts::Events.enqueue(
            Egui::SystemPorts::Events::FullscreenChanged.new(fs))
          # The crossing needs one more frame even when no further native
          # events arrive (macOS can fire the last RESIZED of the
          # animation before windowDidEnterFullScreen flips the flag) —
          # otherwise the UI keeps the pre-toggle label until the next
          # input wakes the loop.
          @@app.try(&.ctx.request_repaint)
        end
      end

      @@last_fullscreen : Bool? = nil

      # The effective close-to-tray gate — the same predicate the shim
      # applies when QUIT_REQUESTED arrives. Polled, not event-driven:
      # the tray icon can be created/torn down at any frame, from
      # update, on either loop.
      private def self.hide_on_close_effective? : Bool
        Egui::SystemPorts::Tray.hide_on_close? &&
          Egui::SystemPorts::Tray.supported? &&
          Egui::SystemPorts::Tray.active?
      end

      # Sync the close-to-tray policy into the shim (g_hide_on_close):
      # the flag must be in place BEFORE the user clicks close, and it
      # rides the A→R mailbox on the detached loop (the shim's event
      # callback reads it on the loop thread). Cached — the write only
      # happens on transitions. Desktop-only C call: mobile backends
      # have no tray and no quit interception, and their prebuilt
      # egui_cr_sokol archives may predate the symbol (same caveat as
      # egui_cr_android_dpi_scale above).
      private def self.sync_hide_on_close : Nil
        flag = hide_on_close_effective?
        return if @@hide_on_close_synced == flag
        @@hide_on_close_synced = flag
        {% if (flag?(:darwin) && !flag?(:ios)) || flag?(:win32) || flag?(:linux) %}
          LibEguiCr.set_hide_on_close(flag ? 1 : 0)
        {% end %}
      end

      @@hide_on_close_synced = false

      # Refuse-quit: while the BackgroundTasks port has active tasks
      # (its store works headless on every platform), a window close
      # with NO tray to hide into is CANCELLED instead of quitting —
      # the job fibers keep the process alive. The shim's quit
      # interception (g_block_quit) reads the synced flag; the drained
      # QUIT_REQUESTED event turns into Events::QuitRefused so the app
      # can explain the dead close button. With a live tray the
      # close-to-tray gate above wins (the window hides, the same jobs
      # survive) — block_quit only covers the no-tray desktops.
      private def self.sync_block_quit : Nil
        flag = Egui::SystemPorts::BackgroundTasks.running? &&
               !hide_on_close_effective?
        return if @@block_quit_synced == flag
        @@block_quit_synced = flag
        {% if (flag?(:darwin) && !flag?(:ios)) || flag?(:win32) || flag?(:linux) %}
          LibEguiCr.set_block_quit(flag ? 1 : 0)
        {% end %}
      end

      @@block_quit_synced = false

      # Frame entry (sapp's frame_cb / the detached produce path): the
      # @@in_frame guard behind Driver::Base#gui_context? wraps the
      # whole frame, full or idle.
      protected def self.on_frame : Nil
        # IDLE_NOT_FOCUSED.md: an unfocused or minimized window paints
        # at most 1 fps. Skipped ticks do no egui work at all — sokol
        # re-presents the unchanged previous buffer (AppKit still calls
        # drawRect on its ~1 ms timer; the empty pass is its business).
        # Regaining focus bypasses the gate on the next tick. Pending
        # input bypasses it too — same rule as the detached run loop's
        # `events_n > 0` (wheel-scroll over an unfocused window must
        # paint immediately, not wait out the 1 Hz deadline; without
        # this the scroll start stutters for up to a second).
        # Media playback bypasses it entirely: the stream's decode
        # pump and audio feed run inside app.update — a 1 fps gate
        # would stall playback itself, not just the redraws. So do
        # background jobs: their fibers run on this loop's thread (the
        # cooperative contract), and a 1 fps gate throttles the hashing/
        # transfers with the redraws — the a_loop's jobs fix in twin.
        if @@app && !window_focused? && @@events.empty? &&
           !@@app.try(&.ctx.media_active?) &&
           !Egui::SystemPorts::BackgroundTasks.running?
          done = @@last_frame_done
          return if done && (Time.instant - done) < 1.second
        end
        @@in_frame = true
        wd_frame_begin # watchdog tier 1 bracket — see #spawn_frame_watchdog
        begin
          # Texture bookkeeping first: the per-frame update set must be
          # empty before anything below can call TextureRegistry#update
          # (sokol: one sg_update_image per image and frame).
          @@app.try(&.ctx.textures.begin_frame)
          on_frame_inner
          @@last_frame_done = Time.instant
        rescue ex : Exception
          frame_crash(ex)
        ensure
          wd_frame_end
          @@in_frame = false
        end
      end

      # A raise ANYWHERE in frame construction — most often from a
      # deferred `central_panel` block running inside `ctx.end_frame`,
      # AFTER run_update's own rescue (the block escapes update and
      # surfaces at end_frame). Capture the exception, skip painting
      # this half-built frame and let the next frame's run_update draw
      # the CrashReport panel (egui/crash_report.cr).
      private def self.frame_crash(ex : Exception) : Nil
        ex.inspect_with_backtrace(STDERR)
        Egui::CrashReport.capture(ex)
        @@app.not_nil!.ctx.request_repaint
      end

      # --- freeze watchdog, tier 1 (Crystal fiber, default 5 s) --------
      # A frame stuck > 5 s is reported through the STANDARD bug-report
      # flow: a FrameStuckError captured into Egui::CrashReport (the
      # crash window every following frame draws — same path as a raise
      # inside update). The stuck thread itself can't be interrupted
      # (Crystal has no thread interruption, and an unwind across C
      # frames is UB), so the window appears on the first frame that
      # DOES run after the hang — and if none ever runs, the C tier
      # (egui_cr_wd_* in src/c_extensions/sokol_shim.c, 10 s) aborts as the last
      # resort, its OS crash dump carrying the stuck thread's stack.
      # The watchdog fiber runs on a dedicated Isolated execution
      # context (its own OS thread): it must not share a scheduler
      # with the frame thread — cooperative fibers starve together
      # with a spinning frame, which is why no other Crystal-side code
      # ever notices the freeze.
      # System sleep is NOT a hang: a nap freezes this fiber too, and
      # Time.instant's clock (CLOCK_MONOTONIC_RAW on Darwin) ticks
      # while macOS is suspended — on wake the open bracket would look
      # 5+ minutes stale. The fiber therefore polls the suspend clock
      # the C tier exports (LibEguiCr.watchdog_sleep_ns) and shifts
      # the open bracket past the nap, mirroring egui_cr_wd_thread's
      # re-arm. Android's PROCESS freezer is the third case: the
      # system stays awake (no suspend jump) while every thread of a
      # backgrounded app is frozen — detected below via this fiber's
      # own overslept 1 s poll and handled the same shift way, but as
      # the distinct (swallowed) Egui::AppFrozenError, never a
      # FrameStuckError.
      # Frame brackets: #wd_frame_begin / #wd_frame_end around both
      # frame entries (the legacy #on_frame and the detached
      # #produce_frame). EGUI_WATCHDOG=0 disables both tiers;
      # EGUI_WATCHDOG_ABORT=<secs> overrides both thresholds (0 = the
      # report only, the C tier never aborts).
      WD_EPOCH = Time.instant
      # Monotonic ns since WD_EPOCH; 0 = no frame in flight. Atomic:
      # written by the frame thread, polled by the watchdog thread.
      @@wd_frame_ns = Atomic(Int64).new(0_i64)
      @@wd_spawned = false

      private def self.wd_frame_begin : Nil
        @@wd_frame_ns.set((Time.instant - WD_EPOCH).total_nanoseconds.to_i64!)
      end

      private def self.wd_frame_end : Nil
        @@wd_frame_ns.set(0_i64)
      end

      # EGUI_WATCHDOG_ABORT when well-formed (0 included: report only,
      # the C tier never aborts), else the tier default — a typo must
      # not silently kill the tier.
      private def self.wd_threshold_ms(default_ms : Int32) : Int32
        if (raw = ENV["EGUI_WATCHDOG_ABORT"]?) && !raw.empty?
          raw.to_i? || default_ms
        else
          default_ms
        end
      end

      # Spawned once from #run, before any loop flavor is entered.
      private def self.spawn_frame_watchdog : Nil
        return if @@wd_spawned || ENV["EGUI_WATCHDOG"]? == "0"
        @@wd_spawned = true
        threshold_ms = wd_threshold_ms(5000)
        # Isolated execution contexts are 1.21+ — the patched 1.20-based
        # cross compilers (iOS, armv7-Android) and the -Dwithout_mt
        # android build (1.21 gates the whole Fiber::ExecutionContext
        # hierarchy behind !without_mt) build without the watchdog
        # tier instead of failing on the missing constant.
        {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
          Fiber::ExecutionContext::Isolated.new("egui-wd") do
            reported = false
            stuck_reported = false
            slept_at = LibEguiCr.watchdog_sleep_ns
            loop do
              slept_from = Time.instant
              sleep 1.second
              # System-sleep awareness — the same trick the C tier's
              # re-arm plays (egui_cr_wd_thread in sokol_shim.c): a
              # jump in accumulated suspend time means the elapsed on
              # an open bracket is the nap, not a hang (Time.instant's
              # clock — CLOCK_MONOTONIC_RAW on Darwin — ticks while
              # suspended). Shift the bracket past the nap (CAS: a
              # concurrently closed bracket stays closed) and re-arm
              # the one-shot flags; a frame genuinely stuck AFTER the
              # wake reports again from scratch.
              slept_now = LibEguiCr.watchdog_sleep_ns
              nap_ns = slept_now - slept_at
              slept_at = slept_now
              if nap_ns > 500_000_000_i64
                started = @@wd_frame_ns.get
                @@wd_frame_ns.compare_and_set(started, started + nap_ns) unless started.zero?
                reported = false
                stuck_reported = false
                next
              end
              # Process-freeze awareness (Android): the cached-app
              # freezer (and vendor freezers like vivo's) parks every
              # thread of a backgrounded app while the SYSTEM stays
              # awake — no suspend-clock jump above, yet this fiber's
              # own 1 s sleep oversleeps by the whole frozen stretch,
              # and CLOCK_MONOTONIC ages an open bracket through it
              # all. On thaw the frame thread simply finishes the
              # interrupted frame: nothing hung, so a FrameStuckError
              # here would be a false positive. Raise the distinct
              # Egui::AppFrozenError and swallow it with an EMPTY
              # handler — the exception happens, but it's OK — and
              # shift the bracket past the frozen gap like a nap. A
              # frame genuinely stuck after the thaw reports afresh.
              frozen_ns = (Time.instant - slept_from).total_nanoseconds.to_i64! - 1_000_000_000_i64
              if frozen_ns > 500_000_000_i64
                begin
                  raise Egui::AppFrozenError.new((frozen_ns // 1_000_000).to_i32)
                rescue Egui::AppFrozenError
                  # OK — frozen by the OS, not a hang; nothing to do.
                end
                started = @@wd_frame_ns.get
                @@wd_frame_ns.compare_and_set(started, started + frozen_ns) unless started.zero?
                reported = false
                stuck_reported = false
                next
              end
              started = @@wd_frame_ns.get
              next if started.zero?
              elapsed_ms = ((Time.instant - WD_EPOCH).total_nanoseconds.to_i64! - started) // 1_000_000
              if elapsed_ms > 3000 && !reported
                reported = true
                STDERR.puts "[watchdog:crystal] frame stuck for #{elapsed_ms} ms " \
                            "(threshold #{threshold_ms}; EGUI_WATCHDOG_ABORT=0 disables the abort)" \
                            "#{(page = Egui::Router.last_page) ? "; page: #{page}" : ""}" \
                            "#{(input = Egui::InputLog.last_description) ? "; input: #{input}" : ""}"
              end
              if threshold_ms > 0 && elapsed_ms >= threshold_ms && !stuck_reported
                stuck_reported = true
                # Router.last_page / InputLog.last_description — which
                # route the app hung on/under and what the user last
                # pressed (nil for page-less/click-less apps; strings
                # snapshot by the frame thread — see Router#render and
                # egui/input_log.cr).
                ex = Egui::FrameStuckError.new(elapsed_ms.to_i32,
                  Egui::Router.last_page, Egui::InputLog.last_description)
                STDERR.puts ex # the standard STDERR line; the window shows it too
                # Don't clobber a genuine crash already captured — the
                # stuck frame may itself be the crash window's draw.
                Egui::CrashReport.capture(ex) unless Egui::CrashReport.captured?
              end
            end
          end
        {% end %}
      end

      # bdwgc parallel-mark (m2-gc.tasks.md): PARALLEL_MARK вшит во все
      # libgc тулчейна (etc/*/libgc.a), но bdwgc заводит маркер-потоки сам
      # только при старте первого постороннего потока ОС — а Android/iOS
      # сборки (без_mt, вотчдог вырезан) таких не порождают вовсе, mark
      # шёл однопоточно на маленьком ядре (телефонные STW-паузы).
      # Идемпотентно: на десктопе потоки уже есть, вызов — no-op. Число
      # маркеров решает bdwgc по числу ядер (env GC_MARKERS до инициализации
      # переопределяет). Вызов ПОСЛЕ GC.init — до run все аллокации
      # рантайма уже прошли. Читалка состояния — в FrameBench (#LibGCExtra).
      private lib LibGCStart
        fun start_mark_threads = GC_start_mark_threads : Nil
      end

      private def self.start_gc_mark_threads : Nil
        LibGCStart.start_mark_threads
      end

      # bdwgc incremental (m2-gc.tasks.md, телефонные STW-паузы chat100k):
      # в сборках тулчейна вшит PARALLEL_MARK, а с ним bdwgc ставит
      # GC_time_limit = GC_TIME_UNLIMITED (alloc.c) — «настоящего»
      # инкрементального режима нет: КАЖДАЯ сборка = полный stop-the-world
      # mark (замер GC_PRINT_STATS на chat100k: mark = ~90% паузы,
      # sweep+finalize ~0.5 мс). Пауза ∝ ЖИВОМУ набору (chat100k: 41 МБ
      # уже после старта — модель 100k + шрифты), на телефонных ядрах
      # 15-20 мс даже с параллельным mark; zero-alloc режет ЧАСТОТУ, не
      # стоимость.
      # Замер включения (эмулятор, arm64, скролл): РЕГРЕССИЯ — с time
      # limit bdwgc рубит parallel mark (докраски однопоточные, паузы до
      # 32 мс), mprotect-VDB даёт fault-шторм на пишущих кадрах (frame
      # p50 1.0 → 11.3 мс, STW 20 → 120 мс/с). Поэтому ПО УМОЛЧАНИЮ full
      # на всех платформах; EGUI_GC_MODE=incremental — A/B-ручка для
      # будущих bdwgc (в 8.2.2 связка incremental+parallel не работает).
      # На iOS MPROTECT_VDB отсутствует — enable_incremental там no-op.
      private lib LibGCPause
        fun enable_incremental = GC_enable_incremental : Nil
        fun set_time_limit = GC_set_time_limit(value : LibC::ULong) : Nil
        fun set_free_space_divisor = GC_set_free_space_divisor(
          value : LibC::ULong) : Nil
      end

      # Лимит одной STW-паузы в инкрементальном режиме (мс) — только для
      # EGUI_GC_MODE=incremental.
      GC_PAUSE_LIMIT_MS = 2

      private def self.enable_gc_incremental : Nil
        return if LibGC.is_disabled != 0
        mode = ENV["EGUI_GC_MODE"]? || "full"
        return if mode == "full"
        LibGCPause.enable_incremental
        LibGCPause.set_time_limit(LibC::ULong.new(GC_PAUSE_LIMIT_MS))
      end

      # Частота сборок (m2-gc M2-T10, телефонный p95): после упаковки live
      # в NoHeap-блоки пауза = фиксированная цена корней/стеков (~10 мс на
      # телефоне; live добавляет копейки). Дефолтный bdwgc divisor 3
      # собирает каждые ~N/3 аллоцированных байт (N ≈ 2·traced + untraced +
      # корни) — при скролле это 3-4 сборки/с, каждая в кадре на 60 Гц
      # рвёт p95: сборки попадают ровно в верхние процентилем кадры.
      # Divisor 1 на Android: сборки ~3× реже (хип свободнее, ~+30 МБ RSS),
      # p95 сходит с GC-кадров; длина паузы не меняется — корни как
      # сканировались, так и сканируются. EGUI_GC_DIVISOR=N переопределяет
      # (=3 — прежнее поведение). Десктоп не трогаем: там паузы малы и хип
      # дороже.
      private def self.tune_gc_frequency : Nil
        return if LibGC.is_disabled != 0
        default = {% if flag?(:android) %} 1 {% else %} 3 {% end %}
        divisor = ENV["EGUI_GC_DIVISOR"]?.try(&.to_i?) || default
        LibGCPause.set_free_space_divisor(LibC::ULong.new(divisor))
      end

      # --screenshot delivery: the shim stashed the back buffer after a
      # commit (≥1 s of runtime — fonts baked). Encode, write, quit.
      # True = shot taken, the caller should skip the rest of the frame.
      # Called from both frame entries (the legacy on_frame_inner and the
      # detached produce_frame).
      private def self.screenshot_delivery? : Bool
        path = @@screenshot_path
        return false unless path
        begin
          w = uninitialized Int32
          h = uninitialized Int32
          if (px = LibEguiCr.screenshot_poll(pointerof(w), pointerof(h)))
            begin
              bytes = Slice.new(px, w.to_i32 * h.to_i32 * 4)
              File.write(path,
                Egui::Capybara::PNG.encode_rgba(bytes, w.to_i32, h.to_i32))
              STDERR.puts "screenshot: #{path} (#{w}x#{h})"
            ensure
              LibEguiCr.screenshot_free
            end
            @@screenshot_path = nil
            LibEguiCr.request_quit
            return true
          end
        rescue ex
          STDERR.puts "screenshot failed: #{ex.message}"
          @@screenshot_path = nil
          LibEguiCr.request_quit
          return true
        end
        false
      end

      # True while the --selftest walk is still running — forces frame
      # production (frame_pending?, the unfocused gate) regardless of
      # focus, input or repaint flags: the walk's own steps are the
      # work.
      private def self.selftest_active? : Bool
        (st = @@selftest) ? !st.finished? : false
      end

      # --selftest polling: one #step per frame entry (both loop
      # flavors), before begin_frame — the page registry the previous
      # frame declared is what the walk navigates by. Finish → quit
      # (exit 0); fail → exit 1: the crash window's keep-running loop
      # must not swallow the verdict, and run_update already put the
      # backtrace on STDERR when it captured the crash.
      private def self.selftest_poll : Nil
        return unless selftest_active?
        st = @@selftest.not_nil!
        st.step
        return unless st.finished?
        if st.failed?
          STDERR.puts "selftest: FAILED"
          STDERR.flush
          # _exit, not exit: plain exit() from the produce thread runs
          # the C atexit chain, which deadlocks the AppKit main thread
          # (observed: the process lingers for minutes on the crash
          # window, then dies with the WRONG code). The verdict must
          # be immediate and exact.
          LibC._exit(1)
        end
        LibEguiCr.request_quit
      end

      # App#update with the engine crash window (egui/crash_report.cr):
      # a raise mid-update is captured — STDERR keeps the classic
      # unhandled-exception report — and every following frame draws
      # CrashReport instead, so the loop keeps running and the report
      # can be scrolled/copied. Used by both loop flavors.
      private def self.run_update(app : Egui::App) : Nil
        # F10 → the EGUI_BENCH HUD: the framework-standard hotkey (see
        # FrameBench.toggle_key), before app.update so the app never
        # sees the key. Used by both loop flavors.
        FrameBench.toggle_key(app.ctx)
        if (crash = Egui::CrashReport.captured)
          Egui::CrashReport.draw(app.ctx, crash)
          return
        end
        app.update(app.ctx)
      rescue ex : Exception
        ex.inspect_with_backtrace(STDERR)
        Egui::CrashReport.capture(ex)
        Egui::CrashReport.draw(app.ctx, ex)
      end

      protected def self.on_frame_inner : Nil
        return if screenshot_delivery?
        selftest_poll
        # Driver::Base#run_on_main deliveries — the drawing thread, so
        # GPU/GL context work is legal here. Before every pump: a
        # queued block may itself enqueue repaints.
        until @@main_queue.empty?
          @@main_queue.shift.call
        end
        # Advance async system ports (file dialogs) — one bounded
        # scheduler pass, then deliver completed requests. Must run
        # before begin_frame so callbacks land in a stable frame state.
        {% if flag?(:android) %}
          # SAF picks / confirm answers queued by the Java UI thread —
          # delivered here so a completion forces this frame to be full
          # (same contract as the fiber deliveries below).
          Egui::SystemPorts::Android.pump
        {% end %}
        {% if flag?(:ios) %}
          # MessageBox confirm answers queued by the UIKit run loop —
          # same contract as the Android ring drain above.
          Egui::SystemPorts::Ios.pump
        {% end %}
        Egui::SystemPorts::AsyncDialogs.pump_pass
        # Same contract for the HTTP fetch fibers (image-by-URL etc.)
        # — no-op with nothing in flight, and never needed under the
        # detached loop where the scheduler runs naturally.
        Egui::Http.pump_pass
        # Same contract for the app-backend request fibers (MVC
        # transport — plans/frontend-backend-split.md §5); no-op with
        # nothing in flight.
        Egui::Mvc.pump_pass
        # Same slot for native reader fibers (PTY sessions) — nil (a
        # no-op) unless src/egui/driver/pty was required, and a no-op under the
        # detached loop where the scheduler runs naturally.
        Egui::Driver::Base.frame_scheduler_pass.try &.call
        {% if (flag?(:android) || flag?(:ios)) && !flag?(:qs_no_park) %}
          # Android/iOS stay on the legacy loop (sokol/UIKit owns the
          # event loop), so bounded per-frame passes here are the ONLY
          # time the Crystal scheduler AND its event loop run. The pumps
          # above are inflight-gated — a fiber parked on a socket
          # (FTP-сервер, discovery, redis) with nothing in flight
          # would never wake. One unconditional bounded pass per frame
          # lets the event loop poll IO/timers and resume such fibers.
          # iOS had the same deadlock WITHOUT the crash: the display
          # link drives on_frame from the UIKit run loop, event loop
          # never polls between frames, and the app's boot fiber
          # (Kiq's inline-redis connect) parked forever — splash hang.
          # qs_no_park: bisect build — the park off, boot hangs, but
          # frames keep rendering (crash test for the frame path).
          select
          when timeout(1.millisecond)
          end
        {% end %}
        # Fullscreen state sync — before begin_frame, so the frame the
        # mode changed in already reads the new Window.fullscreen? and
        # carries the FullscreenChanged event into update.
        sync_fullscreen
        # Close-to-tray flag sync (same per-frame slot — see
        # produce_frame's twin).
        sync_hide_on_close
        sync_block_quit
        # Built-in tray tail (Hide/Show + Quit): retitle the toggle when
        # visibility changed through the intercepted close or a
        # dock/taskbar click (produce_frame's twin).
        Egui::SystemPorts::Tray.sync_default_items
        delivered = Egui::SystemPorts::AsyncDialogs.take_delivered +
                    Egui::Http.take_delivered +
                    Egui::Mvc.take_delivered

        if @@frame_debug
          # Wall-clock gap between on_frame entries: anything way over
          # the vsync period (~16 ms) is time spent OUTSIDE Crystal —
          # sapp_commit / glXSwapBuffers / X11 stall (sokol swaps after
          # frame_cb returns).
          now = dbg_now
          if (@@dbg_last_entry > 0.0) &&
             (gap = now - @@dbg_last_entry) > 0.15
            STDERR.puts "[frame] %8.3f frame GAP %.0fms (swap/C-loop stall)" %
                        {now, gap * 1000.0}
          end
          @@dbg_last_entry = now
        end

        # Device emulation (egui/display.cr): a forced DPR (EGUI_DPR /
        # EGUI_RETINA / a device preset) overrides the host's scale.
        ppp = Egui::Display.dpr || dpi_scale.to_f64
        @@pixels_per_point = ppp > 0.0 ? ppp : 1.0
        # One-shot window snap: the startup size could only guess the
        # HOST scale — now that sapp reports it, land the mode's
        # exact pixel footprint (once; see Display#apply_window_size).
        Egui::Display.apply_window_size if Egui::Display.forced?
        set_stack_scales
        fb_w = LibEguiCr.sapp_width
        fb_h = LibEguiCr.sapp_height
        # SDF per-instance clips flip Y through the framebuffer height
        # (sdf_slot) — this frame path (iOS/Android/Win32-Linux sapp
        # loops) must refresh it just like the detached produce loop
        # does, or the glyph/fill batch clips against a stale 1.0 and
        # discards everything (EGUI_SDF=1 on iOS rendered a black
        # screen).
        @@sdf_fb_h = fb_h.to_f64

        app = @@app.not_nil!
        # Raster caches (Svg textures — the font-atlas analogue) bake
        # at the physical pixel scale, like AtlasFonts#scale above.
        app.ctx.pixels_per_point = @@pixels_per_point
        # prefers-reduced-motion: sync the OS accessibility flag every
        # frame (SystemPorts::Motion, plans/animations.md Ур.2).
        app.ctx.reduced_motion = Egui::SystemPorts::Motion.reduced?

        # On-demand repaint: sokol_app's loop swaps every vsync tick
        # regardless, but an idle frame (no events, no repaint request,
        # nothing animating, same window size, no dialog just delivered)
        # skips app.update + tessellation and simply re-emits the last
        # paint commands — the visuals are identical, the CPU cost is
        # not. Any input, resize or dialog callback switches right back
        # to a full frame.
        # ANDROID EXCEPTION: no re-emit at all. Replaying the packet on
        # every vsync (144 Hz on a tablet) keeps the choreographer/looper
        # thread saturated, and ALooper_pollOnce stops servicing the
        # AInputQueue fd — the input dispatcher then flags the window
        # "not responding (waited 10000ms for MotionEvent UP)" and touch
        # events never reach the app (observed on MIUI/Android 14). The
        # idle path ALSO skips sokol's eglSwapBuffers (sokol_app.h patch)
        # so the compositor keeps the last latched buffer — a swap would
        # present the stale back buffer, which drivers that scrub
        # recycled buffers turn into a full-rate flicker (MiTV). A fresh
        # surface (resume) always produces RESUMED/FOCUSED events, which
        # force a full frame before this branch can run.
        # IME records queued by the Java InputConnection (UI thread) —
        # must land in @@events BEFORE the idle check so typing always
        # forces a full frame.
        {% if flag?(:android) %}
          drain_android_ime
        {% end %}
        if (cache = @@last_commands) &&
           delivered.zero? && @@events.empty? &&
           !Egui::SystemPorts::Events.pending? &&
           !app.ctx.needs_repaint? &&
           !app.ctx.textures.pending_destroys? &&
           fb_w == @@last_fb_w && fb_h == @@last_fb_h
          dbg_frame("idle") { "moves=#{@@dbg_moves} repaint=#{app.ctx.needs_repaint?}" }
          # Skip the swap too (sokol_app.h patch): sokol's vsync tick
          # still eglSwapBuffers's after frame_cb returns, presenting the
          # stale back buffer — drivers that scrub recycled buffers
          # strobe garbage (the MiTV flicker). Skipping keeps the last
          # presented frame latched.
          {% if flag?(:android) %}
            LibEguiCr.android_skip_swap_set(1)
          {% end %}
          # iOS joins Android's no-re-emit: GLKView's drawRect ticks at
          # 60 Hz via CADisplayLink no matter what, and replaying the
          # whole command buffer per tick pins a core even with nothing
          # on screen changing (95%+ CPU in the simulator, the "idle
          # app eats a whole core" report). The CAEAGLLayer keeps the
          # last presented frame, so skipping the re-emit leaves the
          # visuals identical; any event or repaint request takes the
          # full path on the very next tick (≤16 ms).
          {% if flag?(:ios) %}
            # One step further: with no async work in flight the display
            # link itself is paused — GLKView's per-tick resolve+blit
            # costs a core even with an EMPTY drawRect (software blit in
            # the simulator). Http/Mvc/dialog fibers and the PTY
            # scheduler pass only run inside frames, so they gate the
            # pause; wake paths (events, request_repaint, the shim's
            # msgbox/orientation completions) bring the link back.
            if !Egui::Http.pending? &&
               !Egui::SystemPorts::AsyncDialogs.pending? &&
               !Egui::Mvc.pending? &&
               Egui::Driver::Base.frame_scheduler_pass.nil?
              LibEguiCr.ios_pause(1)
            end
          {% end %}
          {% unless flag?(:android) || flag?(:ios) %}
            paint_frame(app.ctx, fb_w, fb_h, cache, touch_fonts: false)
          {% end %}
          return
        end
        dbg_frame("full") { "events=#{@@events.size} moves=#{@@dbg_moves} repaint=#{app.ctx.needs_repaint?} delivered=#{delivered}" }
        frame_t0 = Time.instant if @@frame_debug
        bt0 = Time.instant # FrameBench "frame" span (see produce_frame)
        gc0 = GC.prof_stats.gc_no

        time = frame_clock
        # PAUSE=1: константное время — все анимации (mesh, vis, appear)
        # замирают на воспроизводимой фазе, кадр не зависит от момента
        # запуска (5 с — appear-волны карточек уже закончились).
        # Постоянный RawInput + ротация массивов (m2-gc) — twin
        # produce_frame (см. #take_raw_input).
        raw = take_raw_input(
          Egui::Rect.from_min_size(Egui::Pos2.zero,
            Egui::Vec2.new(fb_w.to_f64 / @@pixels_per_point,
              fb_h.to_f64 / @@pixels_per_point)), time)
        raw.safe_area = poll_safe_area
        raw.keyboard_height = poll_keyboard_height
        raw.system_gesture_nav = poll_system_gesture_nav
        if (prefs = poll_system_prefs)
          raw.font_scale = prefs[0]
          raw.reduced_motion = prefs[1]
        end

        bt = Time.instant
        app.ctx.begin_frame(raw)
        FrameBench.span("begin_frame", bt)
        # The inspector panels bite the bottom edge FIRST (before the
        # chrome bar and the app's panels) so they sit under everything.
        app.ctx.pump_inspectors
        # Default client-side chrome first: the caption is a top panel,
        # so the app's own panels land below it.
        Egui::WindowFrame.show(app.ctx, @@title, @@chrome_style) if @@chrome_active
        bt = Time.instant
        run_update(app)
        {% if flag?(:android) %}
          Egui::Assets.show_overlay(app.ctx)
        {% end %}
        # Safety net: an app that never drains the Events port must not
        # pin the idle gate (`pending?`) on forever — whatever it left
        # unconsumed dies at the frame boundary, like `@@events`.
        Egui::SystemPorts::Events.take
        FrameBench.span("update", bt)
        bt = Time.instant
        FrameBench.show(app.ctx)
        Egui::Bench::PerfOverlay.frame(app.ctx)
        FrameBench.span("bench.hud", bt)
        bt = Time.instant
        # Inspector overlays (pick menu, color popup, selection frame)
        # run inside #end_frame — AFTER the deferred central panel, so a
        # widget's context menu opened there has already claimed the
        # press and the inspector yields to it (no second popup; the
        # «Inspect …» row rides as that menu's last item instead).
        commands = app.ctx.end_frame
        FrameBench.span("end_frame", bt)

        {% if flag?(:ios) %}
          # Text focus drives the on-screen keyboard (sokol's hidden
          # UITextField → CHAR / KEY events), with the focused widget's
          # profile (kind/action — same registry the Android IME sync
          # reads) applied first so the keyboard layout and return key
          # match the field. NOTE: the canvas does NOT shrink under the
          # keyboard — sokol_app's scene-based resize path measures the
          # screen, not the view frame — so keep text fields near the
          # top of the screen.
          if (ti = app.ctx.memory.focused_text_input)
            profile = {ti[:kind], ti[:action]}
            if profile != @@kb_profile
              @@kb_profile = profile
              LibEguiCr.ios_kb_profile(ti[:kind].value, ti[:action].value)
            end
          end
          want_kb = app.ctx.memory.focus.wants_text_input?
          if want_kb != @@kb_shown
            @@kb_shown = want_kb
            LibEguiCr.show_keyboard(want_kb ? 1 : 0)
          end
        {% end %}

        @@last_commands = commands
        @@last_fb_w = fb_w
        @@last_fb_h = fb_h

        paint_frame(app.ctx, fb_w, fb_h, commands, touch_fonts: true)
        gc_hits = (GC.prof_stats.gc_no - gc0).to_i32!
        FrameBench.span("frame", bt0)
        FrameBench.frame_done(commands.size,
          (Time.instant - bt0).total_nanoseconds.to_i64, gc_hits)
        {% if flag?(:gogc) %}
          # gogc: дедлайн-шаг планировщика в КОНЦЕ кадра (бюджет 0.5 мс),
          # нарезка major — по долгу (idle-слот)
          begin
            sched = Gogc::Scheduler.default
            sched.step(0.5)
            sched.idle_major if sched.pending_major? &&
                                 !Gcry.default_heap.incremental_in_progress?
          end
        {% end %}

        # Focus sits on / left a text widget → show/hide the Android soft
        # keyboard (debounced against the last request). After the frame:
        # Memory's text-input registry is complete for this frame.
        {% if flag?(:android) %}
          sync_android_ime(app.ctx)

          # BACK-key arbitration (sokol_app.h patch): BACK was delivered
          # as an Escape KEY event this frame and counted — ONCE per
          # press (the header notes only the initial non-repeat
          # ACTION_DOWN; the UP's Escape flows to the app without a
          # count, so a single press can't arbitrate twice — pop on the
          # DOWN and exit-hint arming on the UP). The app had
          # the whole update to consume it (close a popup, cancel an
          # edit); unconsumed → the ROUTER takes it: can_back? pops the
          # stack (Router#back — page back or a modal dismiss, the same
          # thing the in-app back button does). At the bottom of the
          # stack it's the phone-era "BACK exits" — but DOUBLE-PRESS:
          # the first press only arms a toast hint (Context#
          # android_back_exit_hint), the second within
          # BACK_EXIT_WINDOW quits. hint = nil opts out into the
          # instant quit.
          if (n = LibEguiCr.android_back_count) != @@back_count_seen
            @@back_count_seen = n
            unless app.ctx.input.consumed_keys.includes?(KeyCode::Escape)
              if (router = app.ctx.router?) && router.can_back?
                router.back
              else
                hint = app.ctx.android_back_exit_hint
                armed = @@back_exit_at &&
                        (Time.instant - @@back_exit_at.not_nil!)
                          .total_seconds < BACK_EXIT_WINDOW
                if armed || hint.nil?
                  LibEguiCr.request_quit
                else
                  @@back_exit_at = Time.instant
                  LibEguiCr.android_toast(hint.to_unsafe, 1)
                  egui_android_log("back: exit armed (double-press window)")
                end
              end
            end
          end
        {% end %}

        if (t0 = frame_t0) &&
           (ms = (Time.instant - t0).total_milliseconds) > 100.0
          # The whole slow frame, phase by phase. On the legacy path the
          # swap happens right after this callback returns — a slow
          # frame here plus a frame GAP line at the next entry means the
          # present path, not the app.
          STDERR.puts "[frame] %8.3f SLOW full frame: %.0fms" % {dbg_now, ms}
        end
      end

      {% if flag?(:android) %}
        # Last IME request sent to the shim: {shown, kind, action} —
        # egui_cr_android_ime_set_state hops to the UI thread, so debounce.
        @@ime_last = {false, TextInputKind::Plain, TextInputAction::Done}
        # Last editor mirror pushed ({text, cursor, anchor}).
        @@ime_ed_last = {"", 0, -1}
        # BACK-key arbitration: the shim counter value already processed
        # (see the frame loop's BACK check).
        @@back_count_seen = 0
        # When the exit toast was shown (Time::Instant?) — the
        # double-press window's anchor. Nil/BACK_EXIT_WINDOW-stale =
        # not armed.
        @@back_exit_at : Time::Instant? = nil
        # The double-press-to-exit window: a second BACK at the bottom
        # of the stack within this many seconds quits, the first only
        # toasts the hint. 2s — the convention's common value.
        BACK_EXIT_WINDOW = 2.0

        # Translate queued IME records (commit / delete / editor action)
        # from the shim ring into plain egui events. Composing text
        # arrives as repeated commits — the Java side already deletes the
        # previous span (SDL-style bookkeeping), so the widget just sees
        # plain edits.
        private def self.drain_android_ime : Nil
          recs = Pointer(LibEguiCr::ImeRec).malloc(16)
          while (n = LibEguiCr.android_ime_pop(recs, 16)) > 0
            n.times do |i|
              r = recs[i]
              egui_android_log("ime drain type=#{r.type} count=#{r.count} text='#{String.new(r.text.to_unsafe)}'")
              case r.type
              when 1 # commit text
                text = String.new(r.text.to_unsafe)
                if text == "\n"
                  # Multiline keyboards report Enter as committed text;
                  # the egui pipeline expects the key.
                  press_and_release(Egui::KeyCode::Enter)
                else
                  @@events << Egui::Event.text_input(text)
                end
              when 2 # deleteSurroundingText → backspaces
                r.count.times { press_and_release(Egui::KeyCode::Backspace) }
              when 3 # performEditorAction → Enter / Done / …
                press_and_release(Egui::KeyCode::Enter)
              end
            end
          end
        end

        private def self.press_and_release(key : Egui::KeyCode) : Nil
          # Soft keyboards have no hold semantics; press+release in the
          # same frame keeps InputState#keys_down clean (nothing ever
          # releases them otherwise).
          @@events << Egui::Event.key_pressed(key)
          @@events << Egui::Event.key_released(key)
        end

        private def self.sync_android_ime(ctx : Egui::Context) : Nil
          if (ti = ctx.memory.focused_text_input)
            state = {true, ti[:kind], ti[:action]}
          else
            state = {false, TextInputKind::Plain, TextInputAction::Done}
          end
          if state != @@ime_last
            @@ime_last = state
            LibEguiCr.android_ime_set_state(
              state[0] ? 1 : 0, state[1].value, state[2].value)
          end
          # Editor mirror: text/cursor/anchor of the focused field → the
          # IME's editor queries + updateSelection (native editors do
          # this continuously; Gboard's hold-to-delete stalls without
          # it). Debounced — pushes only on actual changes.
          if (ti = ctx.memory.focused_text_input)
            ed = {ti[:text], ti[:cursor], ti[:anchor]}
            if ed != @@ime_ed_last
              @@ime_ed_last = ed
              ti[:text].to_unsafe # ensure a contiguous buffer
              LibEguiCr.android_ime_set_editor(ti[:text].to_unsafe,
                ti[:cursor], ti[:anchor])
            end
          end
        end
      {% end %}

      # measure() must see the draw-path ppem (see AtlasFonts#scale) —
      # set it before begin_frame so this frame's layout agrees with
      # what paint_text will actually emit. Every stack that can draw
      # this frame, named ones included, plus the deferred stacks
      # materialized so far (they reach @@named_fonts only once a
      # TextCmd resolves to them — a family only MEASURED still needs
      # the right scale). Iterates the cached #all_stacks (zero-alloc
      # floor — see the cache comment there).
      private def self.set_stack_scales : Nil
        all_stacks.each do |f|
          f.try &.scale = @@pixels_per_point
        end
      end

      # Emit a frame to the GPU. `touch_fonts` is false on idle frames —
      # the cached commands reference glyphs that are already in the
      # atlas, so no rasterization/upload work is needed.
      private def self.paint_frame(ctx : Egui::Context, fb_w : Int32,
                                   fb_h : Int32,
                                   commands : Array(Egui::PaintCmd),
                                   touch_fonts : Bool) : Nil
        # The scissor dedupe is per-frame: on the detached path every
        # packet is replayed from a fresh sgl state, so the first clip
        # of each frame must always be emitted.
        @@last_scissor = nil
        # egui `PlatformOutput::cursor_icon` / `cursor_image`: apply
        # whichever changed — a bitmap cursor wins over the CSS keyword,
        # which the shim maps onto the platform cursors (Xcursor theme
        # / Win32 IDC_*). Both sides dedupe (buffer identity here, bytes
        # in the shim), so re-pushing the same request is free.
        if (image = ctx.cursor_image)
          unless @@cursor_image.try &.same?(image)
            @@cursor_image = image
            LibEguiCr.set_cursor_image(image.rgba.to_unsafe, image.width,
              image.height, image.hotspot_x, image.hotspot_y)
          end
          # Force the icon path to re-apply once the bitmap goes away
          # (the egui-winit `current_cursor_icon` resync contract).
          @@cursor = nil
        else
          @@cursor_image = nil
          icon = ctx.cursor_icon
          if icon != @@cursor
            @@cursor = icon
            LibEguiCr.set_cursor(icon.to_css.to_unsafe)
          end
        end

        w = fb_w.to_f64 / @@pixels_per_point
        h = fb_h.to_f64 / @@pixels_per_point
        # Backdrop follows the theme (its base surface color) so edges
        # never flash the stale palette after a theme swap — except in a
        # transparent window, where the backdrop is fully transparent
        # and the swapchain alpha becomes the window alpha.
        if @@transparent
          LibEguiCr.set_clear_color(0.0f32, 0.0f32, 0.0f32, 0.0f32)
        else
          bg = ctx.style.visuals.panel_fill
          LibEguiCr.set_clear_color(
            bg.r.to_f32 / 255.0f32, bg.g.to_f32 / 255.0f32,
            bg.b.to_f32 / 255.0f32, bg.a.to_f32 / 255.0f32)
        end

        # Rasterize every glyph this frame's text needs (at the PHYSICAL
        # pixel size — see paint_text) and upload the atlas BEFORE the
        # render pass — sg_update_image is illegal inside a pass. An
        # overflowed atlas (font-size drags bake a glyph set per
        # fractional size) is wiped and re-baked here, so the pass never
        # rasterizes and no glyph stays blank-cached. Commands are
        # grouped per stack in ONE pass (fonts_for_cmd resolves — and on
        # first use materializes — the family of every command anyway).
        tb = Time.instant
        ab = FrameBench.alloc_mark
        if touch_fonts
          Egui::Phase.set "paint.fonts"
          @@frame_counter += 1
          by_stack = @@by_stack
          if by_stack.size > BY_STACK_PRUNE
            by_stack.clear
          else
            by_stack.each_value(&.clear)
          end
          commands.each do |cmd|
            next unless cmd.is_a?(Egui::TextCmd)
            next unless stack = fonts_for_cmd(cmd)
            (by_stack[stack] ||= [] of Egui::TextCmd) << cmd
          end
          by_stack.each do |stack, cmds|
            next if cmds.empty?
            cmds.each { |cmd| stack.touch(cmd, @@pixels_per_point) }
            @@stack_frames[stack] = @@frame_counter
          end
          # Registry-level overflow recovery. Every stack here bakes
          # into ONE shared atlas, so a reset by any stack invalidates
          # EVERYONE's cached UVs: reset the atlas once (the epoch bump
          # makes each stack drop its glyph cache lazily, in #glyph),
          # acknowledge the flags, then re-touch ALL of this frame's
          # text — not just the overflowing stack's slice. Stacks on a
          # private atlas (app-registered before #run) keep the local
          # reset_if_full semantics.
          if by_stack.any? { |stack, cmds| !cmds.empty? && stack.needs_reset? }
            if (shared = @@shared_atlas)
              shared.reset
              all_stacks.each do |stack|
                if stack.atlas.same?(shared)
                  stack.clear_overflow_flag
                else
                  stack.reset_if_full
                end
              end
            else
              by_stack.each do |stack, cmds|
                stack.reset_if_full unless cmds.empty?
              end
            end
            by_stack.each do |stack, cmds|
              next if cmds.empty?
              cmds.each { |cmd| stack.touch(cmd, @@pixels_per_point) }
            end
          end
          # One upload for the shared atlas (first flush wins, the rest
          # see it clean), one per private atlas.
          by_stack.each do |stack, cmds|
            stack.flush unless cmds.empty?
          end
          evict_stale_stacks
        end
        FrameBench.span("paint.fonts", tb) if touch_fonts
        FrameBench.alloc_report("p.fonts", ab)

        # Gradient ramps (GRADIENT_SHADERS.md): every RectCmd gradient
        # this frame gets its ramp row staged and the texture uploaded
        # BEFORE the pass — the emission below only reads row v coords.
        # Idle replay frames skip this: the texture persists.
        if sdf_live?
          Egui::Phase.set "paint.ramps"
          tb = Time.instant
          commands.each do |cmd|
            next unless cmd.is_a?(Egui::RectCmd)
            ramp_row_for(cmd.gradient.not_nil!) if cmd.gradient
          end
          ramp_flush
          FrameBench.span("paint.ramps", tb)
        end

        Egui::Phase.set "paint.pass"
        tb = Time.instant
        ab = FrameBench.alloc_mark
        LibEguiCr.begin_pass(fb_w, fb_h)

        # Ortho stays in POINTS; the framebuffer-sized viewport scales them
        # up on retina, so all geometry (rects/lines/circles/images) renders
        # at native resolution without per-command changes.
        LibEguiCr.sgl_viewport(0, 0, fb_w, fb_h, true)
        LibEguiCr.sgl_matrix_mode_projection
        LibEguiCr.sgl_load_identity
        LibEguiCr.sgl_ortho(0.0f32, w.to_f32, h.to_f32, 0.0f32, -1.0f32, 1.0f32)
        LibEguiCr.sgl_matrix_mode_modelview
        LibEguiCr.sgl_load_identity

        # Every UI quad blends (rgb: src*a + dst*(1-a),
        # a: a + dst_a*(1-a)): translucent fills (the modal scrim,
        # shadows) composite over what's below, and transparent windows
        # receive a correctly premultiplied image; opaque quads are
        # unaffected. Without this the sokol_gl default pipeline (no
        # blending) makes any alpha<255 fill overwrite dst — the modal
        # scrim rendered as solid black.
        LibEguiCr.alpha_pipeline_push
        # Rounded-clip groups: a run of commands sharing one rounded
        # clip shape draws between a stencil mask and its unmask (see
        # egui_cr_clip_mask). Reset per frame — a dangling group from a
        # dropped frame must not bleed its mask into this one.
        @@clip_shape = nil
        if sdf_live?
          # SDF path: runs of plain filled RectCmds accumulate into
          # instanced batches (grouped by clip); everything else — and
          # every RectCmd the shader cannot express — paints as before,
          # in stream order (a batch flushes before any fallback).
          commands.each do |cmd|
            next paint(cmd) if cmd.is_a?(Egui::ScrollBracketCmd)
            sync_clip_group(cmd)
            unless sdf_try(cmd)
              sdf_flush
              paint(cmd)
            end
          end
          sdf_flush
        else
          commands.each do |cmd|
            next paint(cmd) if cmd.is_a?(Egui::ScrollBracketCmd)
            sync_clip_group(cmd)
            paint(cmd)
          end
        end
        clip_groups_finish
        LibEguiCr.alpha_pipeline_pop

        LibEguiCr.end_pass
        FrameBench.span("paint.emit", tb) if touch_fonts
        FrameBench.alloc_report("p.emit", ab)

        # Raster-cache evictions queued mid-frame (Svg#paint's
        # TextureRegistry#destroy_later) run now, after every
        # ImageCmd referencing them has been drawn. A real flush
        # invalidates the idle-frame cache — the cached commands may
        # reference the destroyed ids, and replaying them would hit
        # sg_apply_bindings with a dead view.
        Egui::Phase.set "paint.evict"
        if ctx.textures.pending_destroys?
          ctx.textures.flush_destroys
          @@last_commands = nil
        end
      end

      # Cap on simultaneously live materialized stacks (the shared
      # atlas removes the GPU-side pressure; this caps the CPU side —
      # .ttf data + glyph/kern/measure caches per family, a few MiB
      # each). Above it, the least-recently-drawn stacks are dropped.
      MAX_LIVE_STACKS = 64

      # LRU eviction of materialized deferred stacks (the font-selector
      # leak): drop the oldest stacks from @@materialized and the
      # deferred-origin @@named_fonts entries pointing at them, and
      # roll the app's Context back to the deferred state for those
      # families (its #fonts_for caches resolved stacks forever —
      # without that, the ctx reference would keep the "evicted" stack
      # alive and measure/draw would diverge: ctx measuring the old
      # object while fonts_for_cmd re-materializes a new one). A re-pick
      # simply re-parses the file. Primary/mono slots and app-registered
      # named stacks are never evicted; atlas slots recycle on the next
      # registry reset (glyphs are never freed individually — upstream
      # egui works the same way).
      private def self.evict_stale_stacks : Nil
        # Fast path (zero-alloc floor): runs from #paint_frame EVERY
        # frame, while the uniq'ed live array is needed only when
        # eviction can actually fire. @@materialized.size bounds the
        # live count from above (a nil entry only shrinks it), so the
        # common frame bails before building anything.
        return if @@materialized.size <= MAX_LIVE_STACKS
        live = @@materialized.values.compact.uniq
        overflow = live.size - MAX_LIVE_STACKS
        return unless overflow > 0
        candidates = live.reject { |s| s.same?(@@fonts) || s.same?(@@mono_fonts) }
          .sort_by! { |s| @@stack_frames[s]? || 0_u64 }
        ctx = @@app.try &.ctx
        candidates.first(overflow).each do |victim|
          @@materialized.reject! { |_path, stack| !stack.nil? && stack.same?(victim) }
          @@all_stacks_cache = nil
          @@deferred_fonts.each do |name, paths|
            next unless @@named_fonts[name]?.same?(victim)
            @@named_fonts.delete(name)
            if ctx
              ctx.font_families.delete(name)
              ctx.register_deferred_font(name, paths)
            end
          end
          @@stack_frames.delete(victim)
        end
      end

      def self.paint(cmd : Egui::PaintCmd) : Nil
        # A stamped 2D affine (rotate/skew — see Egui::Affine2): draw
        # the command under a modelview matrix. Geometry only — the GL
        # scissor and stencil masks (rounded clips) stay axis-aligned,
        # which is exactly the CSS semantics (an ancestor's clip cuts
        # the TRANSFORMED geometry).
        if (xf = cmd.xform)
          m = xf.mat4
          LibEguiCr.xform_push(m.to_unsafe)
          paint_plain(cmd)
          LibEguiCr.xform_pop
        else
          paint_plain(cmd)
        end
      end

      private def self.paint_plain(cmd : Egui::PaintCmd) : Nil
        case cmd
        when Egui::RectCmd
          paint_rect(cmd)
        when Egui::TextCmd
          paint_text(cmd)
        when Egui::CircleCmd
          paint_circle(cmd)
        when Egui::LineCmd
          paint_line(cmd)
        when Egui::TriCmd
          paint_tri(cmd)
        when Egui::ArcCmd
          paint_arc(cmd)
        when Egui::ShadowCmd
          paint_shadow(cmd)
        when Egui::ImageCmd
          paint_image(cmd)
        when Egui::VideoCmd
          paint_video(cmd)
        when Egui::ShaderCmd
          paint_shader(cmd)
        when Egui::Mesh3DCmd
          paint_mesh3d(cmd)
        when Egui::ScrollBracketCmd
          # The bracket rides the opstream itself (SH_OP_SCROLL_*); the
          # packet builder routes it. Never reaches here on the legacy
          # path — Handle#composited_scroll? gated the emission.
          if cmd.end?
            LibEguiCr.pkt_scroll_end
          else
            LibEguiCr.pkt_scroll_begin(cmd.id,
              cmd.window.min.x.to_f32, cmd.window.min.y.to_f32,
              cmd.window.width.to_f32, cmd.window.height.to_f32,
              cmd.offset.x.to_f32, cmd.offset.y.to_f32,
              cmd.max_offset.x.to_f32, cmd.max_offset.y.to_f32,
              cmd.band.x.to_f32, cmd.band.y.to_f32,
              cmd.scroll_speed.to_f32, cmd.z.to_f32,
              cmd.vertical? ? 1 : 0, cmd.horizontal? ? 1 : 0,
              cmd.content_size.x.to_f32, cmd.content_size.y.to_f32,
              cmd.generation, cmd.texture? ? 1 : 0)
          end
        end
      end

      # The framebuffer-pixel scissor rect for a point-space clip:
      # floor the min corner, ceil the max, so every partially-covered
      # pixel row/column stays inside (sg_apply_scissor_rectf truncates
      # x/y/w/h to ints independently — trunc(y) + trunc(h) can land a
      # full pixel above trunc(y + h), clipping away an edge stroke),
      # then clamp to the framebuffer: "infinite" clip sentinels
      # (Rect ±1e9 in points — e.g. the painter reset after
      # Context#popup) scale past the int32 range once ppp > 2.14 (a
      # 400 dpi phone is 2.5), and the float→int casts down in
      # sgl_scissor_rectf / sg_apply_scissor_rectf are UB for
      # out-of-range values: ARM64 saturates them to INT_MIN,
      # glScissor rejects the negative sizes with GL_INVALID_VALUE and
      # keeps the STALE (popup-sized) scissor — every widget painted
      # after an open popup disappears. Intersecting with the pass
      # covers the same pixels with in-range values.
      def self.scissor_rect(clip : Egui::Rect)
        s = @@pixels_per_point
        x = (clip.min.x * s).floor
        y = (clip.min.y * s).floor
        w = {(clip.max.x * s).ceil - x, 1.0}.max
        h = {(clip.max.y * s).ceil - y, 1.0}.max
        fb_w = LibEguiCr.sapp_width.to_f64
        fb_h = LibEguiCr.sapp_height.to_f64
        x = x.clamp(0.0, fb_w)
        y = y.clamp(0.0, fb_h)
        w = {(x + w).clamp(0.0, fb_w) - x, 0.0}.max
        h = {(y + h).clamp(0.0, fb_h) - y, 0.0}.max
        {x, y, w, h}
      end

      def self.apply_scissor(clip : Egui::Rect) : Nil
        x, y, w, h = scissor_rect(clip)
        # sgl_scissor_rect emits a command UNCONDITIONALLY (no
        # same-rect dedupe in sokol_gl), and a scissor between two
        # begin/end blocks breaks sgl's consecutive-draw merging — so
        # a painted SVG stroke (one LineCmd per segment, one scissor
        # each) used to mint two commands per segment and blow past
        # sgl's command budget, silently dropping everything after
        # it. Skip the no-op emit instead; identical state lets sgl
        # merge the draws.
        return if @@last_scissor == {x, y, w, h}
        @@last_scissor = {x, y, w, h}
        LibEguiCr.sgl_scissor_rectf(
          x.to_f32, y.to_f32, w.to_f32, h.to_f32, true)
      end

      # --- SDF rounded-rect batching (EGUI_SDF=1) --------------------------
      #
      # Runs of plain filled RectCmds (fill ± vertical gradient,
      # per-corner rounding), outset ShadowCmds and CircleCmds become
      # one instanced SDF batch per clip group — see egui_cr_sdf_batch
      # in the shim. Anything the shader cannot express (replace
      # blends, stroke-only rects, inset shadows) falls back to the
      # tessellated #paint path. Bordered backgrounds ride the batch
      # too: they decompose into plain fills (`.border_overlay_layers`),
      # one instance each. Instances of one batch render in issue
      # order (a single instanced draw), so a shadow followed by the
      # content fill in the SAME batch keeps painter order exactly.

      # A command the SDF path can take: RectCmd with a fill (fill2 /
      # per-corner radii all map onto the 28-float instance — a border
      # decomposes into fill-only instances), an outset ShadowCmd or a
      # CircleCmd. Replace blends, stroke-only rects and inset shadows
      # keep the tessellated path.
      def self.sdf_try(cmd : Egui::PaintCmd) : Bool
        case cmd
        when Egui::RectCmd   then sdf_try_rect(cmd)
        when Egui::ShadowCmd then sdf_try_shadow(cmd)
        when Egui::CircleCmd then sdf_try_circle(cmd)
        else                      false
        end
      end

      # Reserve one instance slot, flushing on overflow first, and
      # write the per-instance clip (the #scissor_rect tuple, fb px
      # top-down → gl_FragCoord bottom-up). The caller fills the rest
      # of the 40 floats and bumps @@sdf_n — EXCEPT d[27] (v_ext.w):
      # that's the framebuffer height the Metal FS needs to flip the
      # clip (its [[position]] is y-down, gl_FragCoord is bottom-up;
      # the GLSL FS ignores .w).
      private def self.sdf_slot(clip : Tuple(Float64, Float64, Float64, Float64))
        sdf_flush if @@sdf_n >= SDF_MAX_INSTANCES
        d = @@sdf_buf.to_unsafe + @@sdf_n * SDF_INST_FLOATS
        x, y, w, h = clip
        d[27] = @@sdf_fb_h.to_f32
        d[28] = x.to_f32
        d[29] = (@@sdf_fb_h - (y + h)).to_f32
        d[30] = (x + w).to_f32
        d[31] = (@@sdf_fb_h - y).to_f32
        d[32] = d[33] = d[34] = d[35] = 0.0f32
        d
      end

      # A slot under the batch's current texture: glyph instances bind
      # the atlas, so the batch flushes when the texture changes. The
      # view is (re)established AFTER #sdf_slot returns — a flush
      # inside it clears the field, and the glyph about to take this
      # slot must not lose it: the batch would later flush viewless
      # (view 0 = the white 1×1 fallback texture, t.a == 1) and the
      # LAST glyph of every text run drew as a solid rectangle.
      # A viewless OPEN batch holds fills — close it too: fills and
      # glyphs want DIFFERENT fragment execution under MSAA (per-sample
      # vs per-pixel — see sh_draw_sdf), so a batch stays homogeneous.
      private def self.sdf_slot_tex(
        clip : Tuple(Float64, Float64, Float64, Float64), view : UInt32,
      )
        sdf_flush if @@sdf_n > 0 && @@sdf_view != view
        d = sdf_slot(clip)
        @@sdf_view = view
        d
      end

      # A plain-fill slot (rect/shadow/circle): closes an open GLYPH
      # batch first — same homogeneity rule as above, from the other
      # side of the transition. Fill instances ride the ramp texture's
      # view (row 0 is white — the FS fill branch never samples when the
      # gradient kind is 0), so a run of plain and gradient fills merges
      # into one batch instead of flapping views per rect.
      private def self.sdf_fill_slot(
        clip : Tuple(Float64, Float64, Float64, Float64),
      )
        sdf_slot_tex(clip, @@ramp_view || 0_u32)
      end

      # The ramp row (as the instance's v coordinate) baking `grad`'s
      # stop colors — Gradient#eval per texel, the same sRGB piecewise
      # lerp the tessellated path uses. Pixels are staged in
      # @@ramp_pixels; the actual upload happens in #ramp_flush BEFORE
      # begin_pass (sg_update_image is illegal inside a pass).
      private def self.ramp_row_for(grad : Egui::Gradient) : Float32
        key = grad.to_s
        if (row = @@ramp_cache[key]?)
          return ((row + 0.5) / SDF_RAMP_ROWS).to_f32
        end
        if @@ramp_rows >= SDF_RAMP_ROWS
          # Epoch reset: row 0 (white) survives, everything re-bakes
          # lazily on the next frame's prepare scan.
          @@ramp_cache.clear
          @@ramp_rows = 1
        end
        row = @@ramp_rows
        base = row * SDF_RAMP_W * 4
        SDF_RAMP_W.times do |x|
          c = grad.eval(x.to_f64 / (SDF_RAMP_W - 1))
          i = base + x * 4
          @@ramp_pixels[i] = c.r
          @@ramp_pixels[i + 1] = c.g
          @@ramp_pixels[i + 2] = c.b
          @@ramp_pixels[i + 3] = c.a
        end
        @@ramp_rows += 1
        @@ramp_cache[key] = row
        @@ramp_dirty = true
        ((row + 0.5) / SDF_RAMP_ROWS).to_f32
      end

      # Upload staged ramp rows (create the texture on first use). Runs
      # in paint_frame before begin_pass — every emission this frame
      # only reads row v coordinates assigned here.
      private def self.ramp_flush : Nil
        return unless @@ramp_dirty
        @@ramp_view ||= LibEguiCr.make_stream_texture(SDF_RAMP_W, SDF_RAMP_ROWS)
        if (v = @@ramp_view) && v != 0
          LibEguiCr.update_texture(v, SDF_RAMP_W, SDF_RAMP_ROWS,
            @@ramp_pixels)
        end
        @@ramp_dirty = false
      end

      # Straight-alpha 0..1 rgba write into the instance at `at`.
      private def self.sdf_rgba8(d : Pointer(Float32), c : Egui::Color32,
                                 at : Int32) : Nil
        d[at] = c.r.to_f32 / 255.0f32
        d[at + 1] = c.g.to_f32 / 255.0f32
        d[at + 2] = c.b.to_f32 / 255.0f32
        d[at + 3] = c.a.to_f32 / 255.0f32
      end

      # Fill placeholder for stroke-only circles: alpha 0, the shader's
      # stroke band covers the ring and the interior blends nothing.
      TRANSPARENT_FILL = Egui::Color32.rgba(0, 0, 0, 0)

      def self.sdf_try_rect(cmd : Egui::RectCmd) : Bool
        return false if cmd.replace?
        # A full CSS Gradient rides the SDF batch as an analytic
        # gradient (GRADIENT_SHADERS.md): kind + precomputed axis params
        # in the instance's spare slots, stop colors via the shared ramp
        # texture — one texelFetch in the FS, no CPU tessellation.
        # EGUI_NOGRADIENTS=1 keeps the old A/B leg: the gradient drops
        # and the rect falls through to the tessellated path.
        if cmd.gradient
          return false if Egui.no_gradients?
          return sdf_try_gradient(cmd, cmd.gradient.not_nil!)
        end
        return false if Egui.no_gradients? && cmd.fill2
        # The SDF shader evaluates in screen space — it cannot express
        # a rotated/skewed rect (the xform stamp), which falls through
        # to the tessellated path under a modelview matrix.
        return false if cmd.xform
        # The standard border algorithm rides the batch too: a bordered
        # background decomposes into fill-only rects (outer border
        # plate(s) + the inset background), each one plain instance —
        # issue order keeps painter order. Stroke-only rects (no
        # background under the border) keep the tessellated stroke
        # path: a fill instance cannot punch the interior out. All
        # layers batch or none does (a half-batched cmd would double
        # paint in the tessellated fallback).
        if cmd.stroke_sides || (cmd.stroke_color && cmd.stroke_width > 0)
          overlay = Egui.border_overlay_layers(cmd)
          return false unless overlay && overlay.all?(&.fill)
          overlay.each { |sub| sdf_try_rect(sub) }
          return true
        end
        fill = cmd.fill || return false
        r = cmd.rect
        return false if r.width <= 0.0 || r.height <= 0.0

        d = sdf_fill_slot(scissor_rect(cmd.clip))
        hw = r.width / 2.0
        hh = r.height / 2.0
        d[0] = ((r.min.x + r.max.x) / 2.0).to_f32
        d[1] = ((r.min.y + r.max.y) / 2.0).to_f32
        # The QUAD grows past the shape by the sample-margin: on Metal the
        # FS runs per pixel and integrates the shape over the fixed MSAA
        # pattern — alpha = coverage-fraction × fill.alpha must blend into
        # ALL 4 samples of every edge pixel, or the quad-covered fraction
        # attenuates it a second time (the separator rendered one MSAA
        # step darker than the tessellated leg). Pixels the extra margin
        # adds evaluate k=0 → alpha 0 → blend no-op. Shape half (d[20/21])
        # stays the true rect.
        margin = 1.5 / @@pixels_per_point
        d[2] = (hw + margin).to_f32
        d[3] = (hh + margin).to_f32
        # Radii pre-clamped onto the half-size (capsule semantics); the
        # shader clamps again defensively.
        clamp = ->(v : Float64) { {v.clamp(0.0, {hw, hh}.min), 0.0}.max.to_f32 }
        if corners = cmd.corners
          d[4] = clamp.call(corners.top_left)
          d[5] = clamp.call(corners.top_right)
          d[6] = clamp.call(corners.bottom_right)
          d[7] = clamp.call(corners.bottom_left)
        else
          rad = clamp.call(cmd.rounding)
          d[4] = d[5] = d[6] = d[7] = rad
        end
        sdf_rgba8(d, fill, 8)
        sdf_rgba8(d, cmd.fill2 || fill, 12)
        # No border on the instance itself — bordered backgrounds
        # decompose into plain fills at the top of this method.
        d[16] = d[17] = d[18] = d[19] = 0.0f32 # alpha 0 = no border
        d[24] = 0.0f32
        # Shape half == quad half; kind 0 (rect), no blur.
        d[20] = hw.to_f32
        d[21] = hh.to_f32
        d[22] = 0.0f32
        d[23] = 0.0f32
        d[25] = @@pixels_per_point.to_f32
        d[26] = cmd.diag? ? 1.0f32 : 0.0f32
        d[36] = 0.0f32 # gradient kind 0 — the buffer slots are reused
        @@sdf_n += 1
        true
      end

      # A full CSS Gradient (linear/radial, any stops) as ONE instance:
      # the FS computes t analytically from the pixel position and
      # fetches the stop colors from the ramp row — no tessellation.
      # Params (GRADIENT_SHADERS.md), all in the FS's v_p space
      # (center-relative points): d[36] kind, d[37] ramp row v,
      # linear d[38..40] = kx, ky, off (t = dot(p, k) + off, off is the
      # CSS +0.5 — t_raw's (x − center) projection IS v_p),
      # radial d[38..41] = cx, cy (relative), 1/rx, 1/ry.
      def self.sdf_try_gradient(cmd : Egui::RectCmd, grad : Egui::Gradient) : Bool
        r = cmd.rect
        return false if r.width <= 0.0 || r.height <= 0.0

        ramp_v = ramp_row_for(grad)
        d = sdf_slot_tex(scissor_rect(cmd.clip), @@ramp_view || 0_u32)
        hw = r.width / 2.0
        hh = r.height / 2.0
        d[0] = ((r.min.x + r.max.x) / 2.0).to_f32
        d[1] = ((r.min.y + r.max.y) / 2.0).to_f32
        margin = 1.5 / @@pixels_per_point
        d[2] = (hw + margin).to_f32
        d[3] = (hh + margin).to_f32
        clamp = ->(v : Float64) { {v.clamp(0.0, {hw, hh}.min), 0.0}.max.to_f32 }
        if corners = cmd.corners
          d[4] = clamp.call(corners.top_left)
          d[5] = clamp.call(corners.top_right)
          d[6] = clamp.call(corners.bottom_right)
          d[7] = clamp.call(corners.bottom_left)
        else
          rad = clamp.call(cmd.rounding)
          d[4] = d[5] = d[6] = d[7] = rad
        end
        # fill/fill2 are unused by the gradient branch; first stop rides
        # d[8..11] so a stroke-less debug path still shows something.
        sdf_rgba8(d, grad.stops.first.color, 8)
        sdf_rgba8(d, grad.stops.last.color, 12)
        d[16] = d[17] = d[18] = d[19] = 0.0f32
        d[20] = hw.to_f32
        d[21] = hh.to_f32
        d[22] = 0.0f32
        d[23] = 0.0f32
        d[24] = 0.0f32
        d[25] = @@pixels_per_point.to_f32
        d[26] = 0.0f32
        if grad.kind == :radial
          px = r.left + grad.cx * r.width
          py = r.top + grad.cy * r.height
          rx, ry = grad.radial_radii(r)
          return false if rx <= 0.0 || ry <= 0.0
          d[36] = 2.0f32
          d[37] = ramp_v
          # v_p in the FS is CENTER-RELATIVE (±half, points) — the radial
          # center rides in the same space.
          d[38] = (px - r.center.x).to_f32
          d[39] = (py - r.center.y).to_f32
          d[40] = (1.0 / rx).to_f32
          d[41] = (1.0 / ry).to_f32
        else
          radian = grad.angle_deg * Math::PI / 180.0
          dx = Math.sin(radian)
          dy = -Math.cos(radian)
          len = r.width * dx.abs + r.height * dy.abs
          d[36] = 1.0f32
          d[37] = ramp_v
          if len > 0.0
            k = 1.0 / len
            d[38] = (dx * k).to_f32
            d[39] = (dy * k).to_f32
          else
            d[38] = 0.0f32
            d[39] = 0.0f32
          end
          # v_p is rect-center-relative — exactly t_raw's (x − center)
          # projection, so the offset is the CSS +0.5 by itself.
          d[40] = 0.5f32
        end
        @@sdf_n += 1
        true
      end

      # Outset box-shadow: the caster is the rect translated by
      # `offset` and grown by `spread` (corner radius grows with it —
      # the same shape #paint_shadow_outset builds); the shader fades
      # alpha outward from that silhouette, HALF the color alpha at the
      # edge and 0 at 1.5·blur (CSS: the gaussian, σ = blur/2, is
      # centered ON the edge). Inset shadows need
      # per-side depths one uniform SDF cannot express — they keep the
      # tessellated path.
      def self.sdf_try_shadow(cmd : Egui::ShadowCmd) : Bool
        return false if cmd.inset?
        return false if cmd.color.a.zero?
        return false if cmd.xform # screen-space shader — see sdf_try_rect
        base = cmd.rect.translate(cmd.offset).expand(cmd.spread)
        return false if base.width <= 0.0 || base.height <= 0.0

        d = sdf_fill_slot(scissor_rect(cmd.clip))
        blur = {cmd.blur, 0.0}.max
        hw = base.width / 2.0
        hh = base.height / 2.0
        d[0] = ((base.min.x + base.max.x) / 2.0).to_f32
        d[1] = ((base.min.y + base.max.y) / 2.0).to_f32
        # The quad covers the whole falloff (t=1 at d=1.5*blur — the
        # gaussian's tail ends there) plus one AA px, so the zero-
        # coverage rim never cuts the curve.
        margin = blur * 1.5 + 1.5 / @@pixels_per_point
        d[2] = (hw + margin).to_f32
        d[3] = (hh + margin).to_f32
        rad = {cmd.rounding + cmd.spread, {hw, hh}.min, 0.0}.max.to_f32
        d[4] = d[5] = d[6] = d[7] = rad
        sdf_rgba8(d, cmd.color, 8)
        sdf_rgba8(d, cmd.color, 12) # no gradient on shadows
        d[16] = d[17] = d[18] = d[19] = 0.0f32
        # Shape half == the caster's; kind 1 (shadow), blur in points.
        d[20] = hw.to_f32
        d[21] = hh.to_f32
        d[22] = 1.0f32
        d[23] = blur.to_f32
        d[24] = 0.0f32
        d[25] = @@pixels_per_point.to_f32
        d[26] = 0.0f32
        d[36] = 0.0f32 # gradient kind 0 — the buffer slots are reused
        @@sdf_n += 1
        true
      end

      # A circle is the capsule edge case of sd_round_box: every corner
      # radius clamps onto min(half) = radius. Fill and stroke ride the
      # same instance — the shader's stroke band sits at radius ±
      # stroke_w/2, like #paint_circle's #paint_ring.
      def self.sdf_try_circle(cmd : Egui::CircleCmd) : Bool
        r = cmd.radius
        return false if r <= 0.0
        return false if cmd.xform # screen-space shader — see sdf_try_rect
        fill = cmd.fill
        stroke = cmd.stroke if cmd.stroke_width > 0
        return false unless fill || stroke

        d = sdf_fill_slot(scissor_rect(cmd.clip))
        d[0] = cmd.center.x.to_f32
        d[1] = cmd.center.y.to_f32
        # The quad covers the disc plus the stroke overhang and one AA
        # px; the shape itself stays a radius-sized square.
        margin = (stroke ? cmd.stroke_width / 2.0 : 0.0) + 1.5 / @@pixels_per_point
        d[2] = (r + margin).to_f32
        d[3] = (r + margin).to_f32
        d[4] = d[5] = d[6] = d[7] = r.to_f32
        sdf_rgba8(d, fill || TRANSPARENT_FILL, 8)
        sdf_rgba8(d, fill || TRANSPARENT_FILL, 12)
        if stroke
          sdf_rgba8(d, stroke, 16)
          d[24] = cmd.stroke_width.to_f32
        else
          d[16] = d[17] = d[18] = d[19] = 0.0f32
          d[24] = 0.0f32
        end
        # Shape half == radius (a square with full rounding); kind 0.
        d[20] = r.to_f32
        d[21] = r.to_f32
        d[22] = 0.0f32
        d[23] = 0.0f32
        d[25] = @@pixels_per_point.to_f32
        d[26] = 0.0f32
        d[36] = 0.0f32 # gradient kind 0 — the buffer slots are reused
        @@sdf_n += 1
        true
      end

      def self.sdf_flush : Nil
        return if @@sdf_n == 0
        # No seg scissor — every instance clips itself; the seg rect
        # stays the full frame (strip passes / debug prints want A rect).
        clip = StaticArray(Float32, 4).new(0.0f32)
        clip[2] = Float32::MAX
        clip[3] = Float32::MAX
        LibEguiCr.sdf_batch(@@sdf_view || 0_u32, clip.to_unsafe,
          @@sdf_buf.to_unsafe, @@sdf_n)
        @@sdf_n = 0
        @@sdf_view = nil
      end

      # --- rounded-clip groups (see egui_cr_clip_mask) ---------------------
      #
      # Consecutive commands carrying the same rounded clip shape
      # (clip rect + clip_corners) draw inside ONE stencil bracket:
      # entering the run writes the rounded-rect mask, leaving it
      # clears the stencil over the bbox. The shim picks
      # stencil-testing pipeline twins while the bracket is open, so
      # text, images and tessellated shapes are all cut by the curve.

      # {clip rect, fitted radii} of the cmd's rounded clip, nil for a
      # plain rect clip. "Infinite" clips (popups) never group.
      private def self.rounded_shape(cmd : Egui::PaintCmd) : Tuple(Rect, CornerRadii)?
        return nil if cmd.is_a?(Egui::NoopCmd)
        corners = case cmd
                  when Egui::RectCmd   then cmd.clip_corners
                  when Egui::TextCmd   then cmd.clip_corners
                  when Egui::CircleCmd then cmd.clip_corners
                  when Egui::LineCmd   then cmd.clip_corners
                  when Egui::TriCmd    then cmd.clip_corners
                  when Egui::ArcCmd    then cmd.clip_corners
                  when Egui::ImageCmd  then cmd.clip_corners
                  when Egui::ShadowCmd then cmd.clip_corners
                  else                      nil
                  end
        return nil unless corners && corners.max > 0.0
        clip = case cmd
               when Egui::RectCmd   then cmd.clip
               when Egui::TextCmd   then cmd.clip
               when Egui::CircleCmd then cmd.clip
               when Egui::LineCmd   then cmd.clip
               when Egui::TriCmd    then cmd.clip
               when Egui::ArcCmd    then cmd.clip
               when Egui::ImageCmd  then cmd.clip
               when Egui::ShadowCmd then cmd.clip
               else                      return nil
               end
        return nil if clip.width >= 1e8 || clip.height >= 1e8
        {clip, corners.fit(clip)}
      end

      def self.sync_clip_group(cmd : Egui::PaintCmd) : Nil
        shape = rounded_shape(cmd)
        return if shape == @@clip_shape
        sdf_flush # a batch must not straddle a mask edge
        if (old = @@clip_shape)
          r = old[0]
          x, y, w, h = scissor_rect(r)
          LibEguiCr.clip_unmask(x.to_f32, y.to_f32, w.to_f32, h.to_f32,
            @@pixels_per_point.to_f32)
        end
        if shape
          clip, radii = shape
          x, y, w, h = scissor_rect(clip)
          LibEguiCr.clip_mask(x.to_f32, y.to_f32, w.to_f32, h.to_f32,
            radii.top_left.to_f32, radii.top_right.to_f32,
            radii.bottom_right.to_f32, radii.bottom_left.to_f32,
            @@pixels_per_point.to_f32)
        end
        # The raw mask draws moved the GL scissor behind sgl's back —
        # same cure as #sdf_flush.
        @@last_scissor = nil
        @@clip_shape = shape
      end

      def self.clip_groups_finish : Nil
        sdf_flush
        if (old = @@clip_shape)
          r = old[0]
          x, y, w, h = scissor_rect(r)
          LibEguiCr.clip_unmask(x.to_f32, y.to_f32, w.to_f32, h.to_f32,
            @@pixels_per_point.to_f32)
          @@last_scissor = nil
        end
        @@clip_shape = nil
      end

      def self.paint_image(cmd : Egui::ImageCmd) : Nil
        return if cmd.texture_id.zero? # failed loads paint nothing
        if cmd.blur > 0.0
          apply_scissor(cmd.clip)
          paint_image_blur(cmd)
          return
        end
        apply_scissor(cmd.clip)

        r = cmd.rect
        uv = cmd.uv
        t = cmd.tint
        # The whole bracket — texture bind, alpha pipeline, begin/4
        # textured verts/end, texture off — crosses the FFI once
        # (egui_cr_image_quad). The semantics are unchanged from the
        # per-call sequence it replaces (kept verbatim in the comment
        # block of the C twin): the bind must sit OUTSIDE begin/end;
        # sgl_texture alone does not enable texturing, so the quad is
        # bracketed by enable/disable; and the ALPHA pipeline (not the
        # text one — its shader samples the R8 atlas' red channel)
        # blends an RGBA texture's soft edges instead of boxing them.
        LibEguiCr.image_quad(cmd.texture_id.to_u32!,
          r.min.x.to_f32, r.min.y.to_f32, r.max.x.to_f32, r.max.y.to_f32,
          uv.min.x.to_f32, uv.min.y.to_f32, uv.max.x.to_f32, uv.max.y.to_f32,
          t.r, t.g, t.b, t.a, cmd.nearest? ? 1 : 0)
      end

      # `filter: blur(Rpt)` — the Gaussian blur quad (the backend's
      # kind-4 segment; see egui_cr_pkt_blur). Radius converts to
      # framebuffer px with the frame's ppp.
      def self.paint_image_blur(cmd : Egui::ImageCmd) : Nil
        return if cmd.texture_id.zero?
        r = cmd.rect
        uv = cmd.uv
        c = cmd.clip
        ppp = @@pixels_per_point
        LibEguiCr.pkt_blur(
          r.min.x.to_f32, r.min.y.to_f32, r.width.to_f32, r.height.to_f32,
          c.min.x.to_f32, c.min.y.to_f32, c.width.to_f32, c.height.to_f32,
          cmd.texture_id.to_u32!,
          uv.min.x.to_f32, uv.min.y.to_f32, uv.max.x.to_f32, uv.max.y.to_f32,
          (cmd.blur * ppp).to_f32)
      end

      # Zero-copy video quad: the rect/clip ride the opstream as one
      # SH_OP_VIDEO (points, like every painter op); the render thread
      # stashes it as an sgl-layer segment and draws it through the
      # video pipeline with the frame's colorimetry. GL builds record
      # nothing (the player never emits VideoCmd there — the video seam
      # answers 0).
      def self.paint_video(cmd : Egui::VideoCmd) : Nil
        return if cmd.texture_id.zero?
        r = cmd.rect
        c = cmd.clip
        LibEguiCr.pkt_video(r.min.x.to_f32, r.min.y.to_f32,
          r.width.to_f32, r.height.to_f32,
          c.min.x.to_f32, c.min.y.to_f32,
          c.width.to_f32, c.height.to_f32,
          cmd.texture_id.to_u32!, cmd.rot)
      end

      # Custom GPU shader quad: same rect/clip flow as the video quad —
      # points ride the opstream, the shim stashes an sgl-layer segment
      # and draws it through the shader's lazily-compiled pipeline.
      # Uniform floats pack as 9 vec4s; `create` returning 0 (Vulkan,
      # empty body) draws nothing.
      def self.paint_shader(cmd : Egui::ShaderCmd) : Nil
        return if cmd.id.zero?
        r = cmd.rect
        c = cmd.clip
        u = cmd.uniforms
        LibEguiCr.shader_quad(cmd.id.to_u32!,
          r.min.x.to_f32, r.min.y.to_f32,
          r.width.to_f32, r.height.to_f32,
          c.min.x.to_f32, c.min.y.to_f32,
          c.width.to_f32, c.height.to_f32,
          (u.empty? ? Pointer(Float32).null : u.to_unsafe),
          u.size.clamp(0, 36))
      end

      # One batched 3D mesh (Viewport3D): clip to the widget's rect,
      # map the NDC cube onto it (framebuffer pixels — same ppp scaling
      # as the scissor), and hand the packed SoA vertices + column-major
      # mvp to the shim. The shim restores the default 2D state on
      # return, so later commands are unaffected.
      def self.paint_mesh3d(cmd : Egui::Mesh3DCmd) : Nil
        apply_scissor(cmd.clip)
        s = @@pixels_per_point
        v = cmd.viewport
        x = (v.min.x * s).floor.to_i
        y = (v.min.y * s).floor.to_i
        w = {(v.max.x * s).ceil.to_i - x, 1}.max
        h = {(v.max.y * s).ceil.to_i - y, 1}.max
        count = cmd.data.size // 16
        prim = cmd.primitive == :lines ? 1 : 0
        LibEguiCr.mesh3d(cmd.mvp.to_unsafe, cmd.blend?, prim,
          x, y, w, h, count, cmd.data.to_unsafe)
      end

      def self.paint_rect(cmd : Egui::RectCmd) : Nil
        apply_scissor(cmd.clip)

        # Replace rects draw with blending OFF (the fill is already
        # premultiplied and must overwrite dst alpha — see
        # Painter#rect_replace); everything else blends normally.
        if cmd.replace?
          LibEguiCr.replace_pipeline_push
          paint_rect_body(cmd)
          LibEguiCr.replace_pipeline_pop
        else
          paint_rect_body(cmd)
        end
      end

      def self.paint_rect_body(cmd : Egui::RectCmd) : Nil
        # CSS `border-style` (dashed/dotted/double/groove/ridge/inset/
        # outset): the styled stroke decomposes into primitives
        # (Egui.styled_stroke_commands) — the fill (if any) paints
        # first WITHOUT the solid border plate, the pieces ride the
        # plain line/circle/solid-stroke paths.
        if (parts = Egui.styled_stroke_commands(cmd))
          if cmd.fill || cmd.fill2 || cmd.gradient
            fill_only = Egui::RectCmd.new(cmd.clip, cmd.rect, cmd.rounding,
              cmd.fill, nil, 0.0, cmd.fill2, nil, cmd.corners, cmd.replace?,
              cmd.diag?, gradient: cmd.gradient)
            paint_rect_body(fill_only)
          end
          parts.each do |pc|
            case pc
            when Egui::LineCmd   then paint_line(pc)
            when Egui::CircleCmd then paint_circle(pc)
            when Egui::RectCmd   then paint_rect_body(pc)
            end
          end
          return
        end

        # The standard border algorithm: a bordered background paints
        # as the overlay of nested fills (`.border_overlay_layers`) —
        # outer border plate(s) + the inset background, all through
        # the plain fill branches below (no stroke geometry at all).
        # Stroke-only rects (no background under the border) fall
        # through to the tessellated stroke path at the end.
        if (overlay = Egui.border_overlay_layers(cmd))
          overlay.each { |sub| paint_rect_body(sub) }
          return
        end

        # EGUI_NOGRADIENTS=1: gradient-carrying fills paint nothing —
        # both the full background-gradient and the two-color
        # fill/fill2 pair (the border plates above keep drawing).
        return if Egui.no_gradients? && (cmd.gradient || cmd.fill2)

        r = cmd.rect
        round = cmd.rounding

        if (grad = cmd.gradient)
          # background-gradient: the general path — perimeter polygon
          # (uniform or per-corner rounding) + exact linear bands /
          # radial rings (see #gradient_fill). Wins over fill/fill2.
          pts = (c = cmd.corners) ? corners_perimeter(r, c) : rounded_perimeter(r, round)
          gradient_fill(r, pts, grad)
        elsif (fill = cmd.fill) && (corners = cmd.corners)
          # Per-corner rounding (the inner rect of the two-rect border
          # algorithm): each corner arcs with its own radius.
          rounded_rect_fill_corners(r, corners, fill, cmd.fill2)
        elsif (fill = cmd.fill) && (fill2 = cmd.fill2) && cmd.diag?
          # 135° diagonal gradient (linear-gradient(135deg)): Gouraud by
          # (x+y) along the TL→BR diagonal.
          if round > 0.5
            rounded_rect_fill(r, round, fill, fill2, diag: true)
          else
            tl = grad_color_diag(fill, fill2, r.min.x, r.min.y, r)
            tr = grad_color_diag(fill, fill2, r.max.x, r.min.y, r)
            br = grad_color_diag(fill, fill2, r.max.x, r.max.y, r)
            bl = grad_color_diag(fill, fill2, r.min.x, r.max.y, r)
            quads_begin
            fan_vert(r.min.x, r.min.y, tl)
            fan_vert(r.max.x, r.min.y, tr)
            fan_vert(r.max.x, r.max.y, br)
            fan_vert(r.min.x, r.max.y, bl)
            quads_end
          end
        elsif (fill = cmd.fill) && (fill2 = cmd.fill2)
          # Vertical gradient: per-vertex colors, interpolated by the
          # rasterizer (Gouraud) — top verts c1, bottom verts c2.
          if round > 0.5
            rounded_rect_fill(r, round, fill, fill2)
          else
            quads_begin
            fan_vert(r.min.x, r.min.y, fill)
            fan_vert(r.max.x, r.min.y, fill)
            fan_vert(r.max.x, r.max.y, fill2)
            fan_vert(r.min.x, r.max.y, fill2)
            quads_end
          end
        elsif fill
          if round > 0.5
            rounded_rect_fill(r, round, fill)
          else
            quads_begin
            quad(r, fill)
            quads_end
          end
        end

        if (sides = cmd.stroke_sides)
          if round > 0.5
            paint_rect_stroke_rounded_sides(r, round, sides, cmd.clip)
          else
            quads_begin
            # top / bottom / left / right bars, each its own width/color
            # (a side with width 0 — CSS `border-style: none` — draws
            # nothing).
            if sides.top.on?
              bar(Egui::Rect.from_min_size(r.min,
                Egui::Vec2.new(r.width, sides.top.width)), sides.top.color)
            end
            if sides.bottom.on?
              bar(Egui::Rect.from_min_size(
                Egui::Pos2.new(r.min.x, r.max.y - sides.bottom.width),
                Egui::Vec2.new(r.width, sides.bottom.width)),
                sides.bottom.color)
            end
            if sides.left.on?
              bar(Egui::Rect.from_min_size(r.min,
                Egui::Vec2.new(sides.left.width, r.height)), sides.left.color)
            end
            if sides.right.on?
              bar(Egui::Rect.from_min_size(
                Egui::Pos2.new(r.max.x - sides.right.width, r.min.y),
                Egui::Vec2.new(sides.right.width, r.height)), sides.right.color)
            end
            quads_end
          end
        elsif (stroke = cmd.stroke_color) && cmd.stroke_width > 0
          w = cmd.stroke_width
          if (cs = cmd.corners)
            # Per-corner stroke (CSS `border-radius: a b c d`): each
            # corner ring follows its own radius.
            paint_rect_stroke_rounded_corners(r, cs, w, stroke, cmd.clip)
          elsif round > 0.5
            paint_rect_stroke_rounded(r, round, w, stroke, cmd.clip)
          else
            quads_begin
            # top / bottom / left / right bars
            bar(Egui::Rect.from_min_size(r.min, Egui::Vec2.new(r.width, w)), stroke)
            bar(Egui::Rect.from_min_size(Egui::Pos2.new(r.min.x, r.max.y - w),
              Egui::Vec2.new(r.width, w)), stroke)
            bar(Egui::Rect.from_min_size(r.min, Egui::Vec2.new(w, r.height)), stroke)
            bar(Egui::Rect.from_min_size(Egui::Pos2.new(r.max.x - w, r.min.y),
              Egui::Vec2.new(w, r.height)), stroke)
            quads_end
          end
        end
      end

      # Rounded-corner stroke: four shortened bars + four quarter-arc
      # rings (the epaint tessellator produces the same shape as a
      # stroked rounded path). The uniform case of the per-corner form
      # below.
      def self.paint_rect_stroke_rounded(r : Egui::Rect, round : Float64,
                                         w : Float64, stroke : Egui::Color32,
                                         clip : Egui::Rect) : Nil
        paint_rect_stroke_rounded_corners(r,
          Egui::CornerRadii.new(round, round, round, round), w, stroke, clip)
      end

      # Per-corner rounded stroke (CSS `border-radius: a b c d` with a
      # uniform border): every side's bars are shortened by the two
      # adjacent radii, every corner sweeps a ring of its own radius.
      # Angles clockwise-from-+x in y-down screen space:
      # π..1.5π = top-left, 1.5π..2π = top-right, 0..0.5π =
      # bottom-right, 0.5π..π = bottom-left.
      def self.paint_rect_stroke_rounded_corners(r : Egui::Rect,
                                                 c : Egui::CornerRadii,
                                                 w : Float64,
                                                 stroke : Egui::Color32,
                                                 clip : Egui::Rect) : Nil
        lim = {r.width, r.height}.min / 2.0
        tl = {c.top_left, lim}.min
        tr = {c.top_right, lim}.min
        br = {c.bottom_right, lim}.min
        bl = {c.bottom_left, lim}.min
        quads_begin
        bar(Egui::Rect.from_min_size(Egui::Pos2.new(r.min.x + tl, r.min.y),
          Egui::Vec2.new(r.width - tl - tr, w)), stroke)
        bar(Egui::Rect.from_min_size(Egui::Pos2.new(r.min.x + bl, r.max.y - w),
          Egui::Vec2.new(r.width - bl - br, w)), stroke)
        bar(Egui::Rect.from_min_size(Egui::Pos2.new(r.min.x, r.min.y + tl),
          Egui::Vec2.new(w, r.height - tl - bl)), stroke)
        bar(Egui::Rect.from_min_size(Egui::Pos2.new(r.max.x - w, r.min.y + tr),
          Egui::Vec2.new(w, r.height - tr - br)), stroke)
        quads_end

        rad = Math::PI
        ring = ->(ccx : Float64, ccy : Float64, cr : Float64, a0 : Float64) do
          radius = {cr - w / 2.0, 0.0}.max
          paint_ring(Egui::Pos2.new(ccx, ccy), radius, a0, a0 + rad * 0.5,
            w, stroke, clip)
        end
        ring.call(r.min.x + tl, r.min.y + tl, tl, rad)
        ring.call(r.max.x - tr, r.min.y + tr, tr, rad * 1.5)
        ring.call(r.max.x - br, r.max.y - br, br, 0.0)
        ring.call(r.min.x + bl, r.max.y - bl, bl, rad * 0.5)
      end

      # Rounded-corner stroke with per-side widths/colors — the CSS
      # border model, tessellated: the border is the region between
      # the OUTER rounded rect (radius `round`) and the inner one
      # (rect deflated by the side widths, corner radius `round - w`)
      # — what a browser paints as two rects (border-color outer +
      # background inner). Bars sit inside the edges, shortened by
      # `round`; every corner touched by at least ONE on side takes a
      # ring band [round - w, round] (the join's width/color = the
      # wider adjacent side) — a lone top border still sweeps the
      # rounded corners, like CSS `border-top` with border-radius.
      def self.paint_rect_stroke_rounded_sides(r : Egui::Rect, round : Float64,
                                               sides : Egui::StrokeSides,
                                               clip : Egui::Rect) : Nil
        quads_begin
        if sides.top.on?
          bar(Egui::Rect.from_min_size(
            Egui::Pos2.new(r.min.x + round, r.min.y),
            Egui::Vec2.new(r.width - 2 * round, sides.top.width)),
            sides.top.color)
        end
        if sides.bottom.on?
          bar(Egui::Rect.from_min_size(
            Egui::Pos2.new(r.min.x + round, r.max.y - sides.bottom.width),
            Egui::Vec2.new(r.width - 2 * round, sides.bottom.width)),
            sides.bottom.color)
        end
        if sides.left.on?
          bar(Egui::Rect.from_min_size(
            Egui::Pos2.new(r.min.x, r.min.y + round),
            Egui::Vec2.new(sides.left.width, r.height - 2 * round)),
            sides.left.color)
        end
        if sides.right.on?
          bar(Egui::Rect.from_min_size(
            Egui::Pos2.new(r.max.x - sides.right.width, r.min.y + round),
            Egui::Vec2.new(sides.right.width, r.height - 2 * round)),
            sides.right.color)
        end
        quads_end

        rad = Math::PI
        corner = ->(a : Egui::SideStroke, b : Egui::SideStroke, cx : Float64, cy : Float64, a0 : Float64) do
          # The wider adjacent side defines the join; both off = no
          # corner at all (that side's neighbor is width 0 too).
          j = Egui::StrokeSides.wider(a, b)
          if j.on?
            radius = {round - j.width / 2.0, 0.0}.max
            paint_ring(Egui::Pos2.new(cx, cy), radius, a0, a0 + rad * 0.5,
              j.width, j.color, clip)
          end
        end
        # Same clockwise-from-+x quarter angles as above:
        # π..1.5π TL, 1.5π..2π TR, 0..0.5π BR, 0.5π..π BL.
        corner.call(sides.top, sides.left,
          r.min.x + round, r.min.y + round, rad)
        corner.call(sides.top, sides.right,
          r.max.x - round, r.min.y + round, rad * 1.5)
        corner.call(sides.bottom, sides.right,
          r.max.x - round, r.max.y - round, 0.0)
        corner.call(sides.bottom, sides.left,
          r.min.x + round, r.max.y - round, rad * 0.5)
      end

      # Filled rounded rect: perimeter fan (degenerate quads from the
      # center), like a disc but with a rounded-rect rim. When `fill2`
      # is set the fill is a vertical gradient: each vertex color is
      # lerp(fill, fill2, y / height), interpolated across triangles.
      def self.rounded_rect_fill(r : Egui::Rect, round : Float64,
                                 fill : Egui::Color32,
                                 fill2 : Egui::Color32? = nil,
                                 diag : Bool = false) : Nil
        pts = rounded_perimeter(r, round)
        return if pts.size < 3

        center = r.center
        quads_begin
        if (c2 = fill2)
          # Per-vertex gradient colors with the extent math hoisted out
          # of the loop: Rect#width/#height run a finite_guard each, and
          # a gradient cover hits this 4× per edge × ~30 edges/frame.
          col = gouraud_color_fn(r, fill, c2, diag)
          pts.each_with_index do |p, i|
            q = pts[(i + 1) % pts.size]
            fan_vert(center.x, center.y, col.call(center.x, center.y))
            fan_vert(center.x, center.y, col.call(center.x, center.y))
            fan_vert(p.x, p.y, col.call(p.x, p.y))
            fan_vert(q.x, q.y, col.call(q.x, q.y))
          end
        else
          pts.each_with_index do |p, i|
            q = pts[(i + 1) % pts.size]
            quad_pts(center, center, p, q, fill)
          end
        end
        quads_end
      end

      # Per-corner rounding: the same perimeter fan, but every corner
      # arcs with its own radius (CSS `border-radius: a b c d`). Used
      # by the inner rect of the two-rect border algorithm, whose
      # corner radius = outer radius − adjacent border width.
      def self.rounded_rect_fill_corners(r : Egui::Rect, c : Egui::CornerRadii,
                                         fill : Egui::Color32,
                                         fill2 : Egui::Color32? = nil) : Nil
        pts = corners_perimeter(r, c)
        return if pts.size < 3

        center = r.center
        quads_begin
        if (c2 = fill2)
          col = gouraud_color_fn(r, fill, c2, false)
          pts.each_with_index do |p, i|
            q = pts[(i + 1) % pts.size]
            fan_vert(center.x, center.y, col.call(center.x, center.y))
            fan_vert(center.x, center.y, col.call(center.x, center.y))
            fan_vert(p.x, p.y, col.call(p.x, p.y))
            fan_vert(q.x, q.y, col.call(q.x, q.y))
          end
        else
          pts.each_with_index do |p, i|
            q = pts[(i + 1) % pts.size]
            quad_pts(center, center, p, q, fill)
          end
        end
        quads_end
      end

      # The fill→fill2 Gouraud ramp as a closure with the rect's min
      # corner and reciprocal extent captured once (the hot-loop form
      # of #grad_color_diag — same channel math, vertical or diagonal).
      private def self.gouraud_color_fn(r : Egui::Rect, c1 : Egui::Color32,
                                        c2 : Egui::Color32, diag : Bool)
        mx = r.min.x
        my = r.min.y
        den = diag ? {r.max.x - mx + r.max.y - my, 1e-9}.max : {r.max.y - my, 1e-9}.max
        inv = 1.0 / den
        ->(x : Float64, y : Float64) do
          t = ((diag ? x - mx + (y - my) : y - my) * inv).clamp(0.0, 1.0)
          Egui::Color32.new(
            (c1.r.to_f + (c2.r.to_f - c1.r.to_f) * t).round.to_u8,
            (c1.g.to_f + (c2.g.to_f - c1.g.to_f) * t).round.to_u8,
            (c1.b.to_f + (c2.b.to_f - c1.b.to_f) * t).round.to_u8,
            (c1.a.to_f + (c2.a.to_f - c1.a.to_f) * t).round.to_u8)
        end
      end

      # Arc tessellation density: segments per quarter chosen so the
      # chord sagitta stays under ~1/20 px — invisible under MSAA×4
      # (sample spacing ~0.5px), still cheap for the CPU fan (≤64
      # segments per quarter). The former 0.002px target was the SDF
      # parity oracle (EGUI_SDF=1) — 3-5× the vertices for a chord
      # error no sample can see; SDF twins re-tighten locally if
      # pixel parity ever demands it.
      def self.arc_segments(rad : Float64) : Int32
        return 8 if rad <= 0.5
        theta = 2.0 * Math.acos({1.0 - 0.05 / rad, -1.0}.max)
        return 64 if theta <= 0.0
        (Math::PI / 2.0 / theta).ceil.to_i.clamp(8, 64)
      end

      # Shared vertex scratch for the perimeter family
      # (#rounded_perimeter / #corners_perimeter /
      # #perimeter_corners): every consumer iterates the polygon into
      # vertex emission synchronously and drops it, so ONE reused
      # buffer replaces the reborn-per-command arrays — their
      # regrowth was the last ~1.3 KB/frame of the steady empty
      # frame (caught by the alloc log). Not reentrant: no fill path
      # builds a second perimeter while iterating one.
      @@perim_scratch = [] of Egui::Pos2

      # Arc points into `pts` (the closure-free form of the old
      # `corner = ->(…)` literals — each captured round/nseg/pts and
      # paid a ~24 B env malloc per call, 11+ per steady frame; the
      # tessellation paths call this hundreds of times per frame).
      private def self.arc_into(pts : Array(Egui::Pos2), cx : Float64,
                                cy : Float64, rad : Float64, nseg : Int32,
                                a0 : Float64) : Nil
        nseg.times do |i|
          a = a0 + (Math::PI / 2.0) * i / (nseg - 1).to_f
          pts << Egui::Pos2.new(cx + rad * Math.cos(a),
            cy + rad * Math.sin(a))
        end
      end

      # The rounded-rect perimeter polygon (corner arcs) — extracted from
      # #rounded_rect_fill for the gradient path to share.
      def self.rounded_perimeter(r : Egui::Rect, round : Float64) : Array(Egui::Pos2)
        return perimeter_corners(r) if round <= 0.5
        pts = @@perim_scratch
        pts.clear
        round = {round, r.width / 2.0, r.height / 2.0}.min
        nseg = arc_segments(round)
        arc_into(pts, r.min.x + round, r.min.y + round, round, nseg, Math::PI)        # top-left
        arc_into(pts, r.max.x - round, r.min.y + round, round, nseg, Math::PI * 1.5)  # top-right
        arc_into(pts, r.max.x - round, r.max.y - round, round, nseg, 0.0)             # bottom-right
        arc_into(pts, r.min.x + round, r.max.y - round, round, nseg, Math::PI / 2.0)  # bottom-left
        pts
      end

      # Per-corner perimeter (CSS `border-radius: a b c d`) — extracted
      # from #rounded_rect_fill_corners. Closure-free like
      # #rounded_perimeter (see #arc_into).
      def self.corners_perimeter(r : Egui::Rect, c : Egui::CornerRadii) : Array(Egui::Pos2)
        lim = {r.width, r.height}.min / 2.0
        tl = {c.top_left, lim}.min
        tr = {c.top_right, lim}.min
        br = {c.bottom_right, lim}.min
        bl = {c.bottom_left, lim}.min
        pts = @@perim_scratch
        pts.clear
        arc_into(pts, r.min.x + tl, r.min.y + tl, tl, arc_segments(tl), Math::PI)        # top-left
        arc_into(pts, r.max.x - tr, r.min.y + tr, tr, arc_segments(tr), Math::PI * 1.5)  # top-right
        arc_into(pts, r.max.x - br, r.max.y - br, br, arc_segments(br), 0.0)             # bottom-right
        arc_into(pts, r.min.x + bl, r.max.y - bl, bl, arc_segments(bl), Math::PI / 2.0)  # bottom-left
        pts
      end

      # A degenerate-corner zero radius still needs a polygon — the
      # plain four-corner outline.
      def self.perimeter_corners(r : Egui::Rect) : Array(Egui::Pos2)
        pts = @@perim_scratch
        pts.clear
        pts << r.min << Egui::Pos2.new(r.max.x, r.min.y) << r.max <<
          Egui::Pos2.new(r.min.x, r.max.y)
        pts
      end

      # General gradient fill (`background-gradient`).
      #
      # LINEAR is exact: the axis position t is affine in (x,y), so the
      # perimeter polygon is sliced into bands by the stop positions
      # (each band = the polygon clipped by two parallel stop lines —
      # Sutherland–Hodgman), and per-vertex colors make Gouraud
      # reproduce the piecewise ramp with zero error inside a band.
      #
      # RADIAL approximates: t is not affine, so the perimeter fan is
      # subdivided into concentric rings (one ring per stop plus evenly
      # spaced intermediates) — the same concentric-circles idea the
      # apps hand-rolled before the engine had gradients.
      def self.gradient_fill(r : Egui::Rect, pts : Array(Egui::Pos2),
                             grad : Egui::Gradient) : Nil
        return if pts.size < 3 || r.width < 1.0 || r.height < 1.0
        quads_begin
        if grad.kind == :radial
          px = r.left + grad.cx * r.width
          py = r.top + grad.cy * r.height
          fr = grad.stops.map(&.pos)
          # Ring intermediates: ~3 per stop segment is plenty for the
          # smooth falloffs this path serves (CSS radial blobs/spots)
          # — the stops themselves already sample the profile; the
          # former 8-per-stop subdivision tripled the geometry for a
          # Gouraud difference under 1/255 alpha on soft blurs.
          n = (grad.stops.size * 3).clamp(12, 32)
          (0..n).each { |k| fr << k.to_f64 / n }
          fr = fr.sort.uniq
          # A ring point at fraction f sits at axis position f·t_p
          # (the radial projection scales linearly from the center),
          # so each edge's ring colors precompute as ONE eval per
          # (point, ring) — the per-vertex color_at calls of the old
          # path spent four of those plus a Pos2 allocation per ring.
          cp = Array(Egui::Color32).new(fr.size)
          cq = Array(Egui::Color32).new(fr.size)
          pts.each_with_index do |p, i|
            q = pts[(i + 1) % pts.size]
            tp = grad.t_raw(p.x, p.y, r)
            tq = grad.t_raw(q.x, q.y, r)
            cp.clear
            fr.each { |f| cp << grad.eval(f * tp) }
            cq.clear
            fr.each { |f| cq << grad.eval(f * tq) }
            pdx = p.x - px
            pdy = p.y - py
            qdx = q.x - px
            qdy = q.y - py
            (fr.size - 1).times do |k|
              f0 = fr[k]
              f1 = fr[k + 1]
              fan_vert(px + pdx * f0, py + pdy * f0, cp[k])
              fan_vert(px + pdx * f1, py + pdy * f1, cp[k + 1])
              fan_vert(px + qdx * f1, py + qdy * f1, cq[k + 1])
              fan_vert(px + qdx * f0, py + qdy * f0, cq[k])
            end
          end
        else
          rad = grad.angle_deg * Math::PI / 180.0
          dx = Math.sin(rad)
          dy = -Math.cos(rad)
          # |W·sin| + |H·cos| ≥ ~0.7·min(W,H) for any angle — never
          # degenerate once the w/h ≥ 1 guard above passed.
          len = r.width * dx.abs + r.height * dy.abs
          ctr = r.center
          edges = ([0.0] + grad.stops.map(&.pos) + [1.0]).sort.uniq
          edges.each_cons(2) do |pair|
            ta, tb = pair
            next if tb - ta < 1e-6
            band = clip_halfplane(pts, ctr.x, ctr.y, dx, dy, (ta - 0.5) * len)
            band = clip_halfplane(band, ctr.x, ctr.y, -dx, -dy, (0.5 - tb) * len)
            next if band.size < 3
            anchor = band[0]
            ac = grad.color_at(anchor.x, anchor.y, r)
            1.upto(band.size - 2) do |i|
              fan_vert(anchor.x, anchor.y, ac)
              fan_vert(anchor.x, anchor.y, ac)
              fan_vert(band[i].x, band[i].y, grad.color_at(band[i].x, band[i].y, r))
              fan_vert(band[i + 1].x, band[i + 1].y, grad.color_at(band[i + 1].x, band[i + 1].y, r))
            end
          end
        end
        quads_end
      end

      # Sutherland–Hodgman clip of a polygon against the half-plane
      # n·(p − o) ≥ offset (n unit or not — the sign is all that
      # matters).
      def self.clip_halfplane(pts : Array(Egui::Pos2), ox : Float64,
                              oy : Float64, nx : Float64, ny : Float64,
                              offset : Float64) : Array(Egui::Pos2)
        out = [] of Egui::Pos2
        n = pts.size
        n.times do |i|
          a = pts[i]
          b = pts[(i + 1) % n]
          da = (a.x - ox) * nx + (a.y - oy) * ny - offset
          db = (b.x - ox) * nx + (b.y - oy) * ny - offset
          if da >= 0.0
            out << a
            if db < 0.0 # edge exits the half-plane
              f = da / (da - db)
              out << Egui::Pos2.new(a.x + (b.x - a.x) * f,
                a.y + (b.y - a.y) * f)
            end
          elsif db >= 0.0 # edge enters
            f = da / (da - db)
            out << Egui::Pos2.new(a.x + (b.x - a.x) * f,
              a.y + (b.y - a.y) * f)
          end
        end
        out
      end

      # 135°-gradient color at (x, y) within `r`: t by the top-left →
      # bottom-right diagonal (CSS linear-gradient(135deg)).
      def self.grad_color_diag(c1 : Egui::Color32, c2 : Egui::Color32,
                               x : Float64, y : Float64, r : Egui::Rect) : Egui::Color32
        t = (((x - r.min.x) + (y - r.min.y)) /
             {r.width + r.height, 1e-9}.max).clamp(0.0, 1.0)
        Egui::Color32.new(
          (c1.r.to_f + (c2.r.to_f - c1.r.to_f) * t).round.to_u8,
          (c1.g.to_f + (c2.g.to_f - c1.g.to_f) * t).round.to_u8,
          (c1.b.to_f + (c2.b.to_f - c1.b.to_f) * t).round.to_u8,
          (c1.a.to_f + (c2.a.to_f - c1.a.to_f) * t).round.to_u8)
      end

      @@text_dbg_n : Int32 = 0

      def self.paint_text(cmd : Egui::TextCmd) : Nil
        fonts = fonts_for_cmd(cmd)
        return unless fonts

        # The unified instanced path (EGUI_SDF=1): glyphs ride the SAME
        # batch as rect fills — kind 2, clip and atlas uv per instance,
        # so text no longer breaks sgl runs, switches pipelines or
        # touches the scissor. Same-batch rects don't sample the atlas
        # (kind 0/1), one texture binding serves the whole batch.
        if sdf_live?
          view = fonts.atlas_view_id
          return if view.zero?
          ppp = @@pixels_per_point
          # UVs normalize against the atlas's CURRENT size — it grows on
          # demand, and a Glyph baked before a growth carries bake-time
          # UVs (see Glyph#u0).
          inv_uv = 1.0f32 / fonts.atlas_size.to_f32
          draw_size = cmd.size * ppp
          asc, desc = fonts.metrics_at(draw_size)
          # Fractional placement while a subpixel scroll area moves
          # (ScrollArea.subpixel_text?): the atlas is sampled linearly,
          # so a fractional quad is a blended edge, not a pop. At rest
          # the round keeps glyphs crisp.
          frac = Egui::ScrollArea.subpixel_text?
          baseline = (cmd.pos.y + (asc + desc) / 2.0 / ppp) * ppp
          baseline = baseline.round unless frac
          color = cmd.color
          x_origin = cmd.pos.x * ppp
          saved_spacing = fonts.letter_spacing
          fonts.letter_spacing = (cmd.letter_spacing || saved_spacing) * ppp
          saved_word = fonts.word_spacing
          fonts.word_spacing = (cmd.word_spacing || saved_word) * ppp
          clip = scissor_rect(cmd.clip)
          fonts.walk(cmd.text, draw_size) do |pen, g|
            next if g.w == 0 || g.h == 0
            xq = x_origin + pen + g.xoff
            x0 = ((frac ? xq : xq.round) / ppp).to_f32
            y0 = ((baseline - g.ytop.to_f32) / ppp).to_f32
            x1 = (x0 + g.w.to_f32 / ppp).to_f32
            y1 = (y0 + g.h.to_f32 / ppp).to_f32
            d = sdf_slot_tex(clip, view)
            d[0] = (x0 + x1) * 0.5f32
            d[1] = (y0 + y1) * 0.5f32
            d[2] = (x1 - x0) * 0.5f32
            d[3] = (y1 - y0) * 0.5f32
            d[4] = d[5] = d[6] = d[7] = 0.0f32
            sdf_rgba8(d, color, 8)
            sdf_rgba8(d, color, 12)
            d[16] = d[17] = d[18] = d[19] = 0.0f32
            d[20] = d[2]
            d[21] = d[3]
            d[22] = 2.0f32 # kind 2: textured glyph quad
            d[23] = 0.0f32
            d[24] = 0.0f32
            d[25] = ppp.to_f32
            d[26] = 0.0f32
            d[32] = g.ax * inv_uv
            d[33] = g.ay * inv_uv
            d[34] = (g.ax + g.w) * inv_uv
            d[35] = (g.ay + g.h) * inv_uv
            @@sdf_n += 1
          end
          fonts.letter_spacing = saved_spacing
          fonts.word_spacing = saved_word
          return
        end

        apply_scissor(cmd.clip)

        # Text is the one thing that must be rasterized at PHYSICAL
        # resolution: at 1x-on-retina every coverage edge goes soft after
        # the compositor upscale. Metrics are linear in size, so all
        # positions below are simply the point-space ones times `ppp`;
        # the glyph quads then snap to whole framebuffer pixels (rounded
        # pen + rounded baseline) like upstream egui's pixel snapping —
        # EXCEPT while a subpixel scroll area is moving (the frame's
        # subpixel_text latch): the quads land at their fractional
        # positions and the bilinearly-sampled atlas blends the edges,
        # the browser's motion treatment (snap at rest, glide in motion).
        ppp = @@pixels_per_point
        draw_size = cmd.size * ppp

        # TextCmd.pos anchors the LEFT-CENTER of the text box; convert to a
        # baseline using the font's ascender/descender.
        asc, desc = fonts.metrics_at(draw_size)
        frac = Egui::ScrollArea.subpixel_text?
        if ENV["EGUI_TEXT_DBG"]? && ((@@text_dbg_n += 1) % 60).zero?
          STDERR.puts "[textdbg] paint_text: frac=#{frac} " \
                      "pos.y frac=#{(cmd.pos.y % 1.0).round(3)}"
        end
        baseline = (cmd.pos.y + (asc + desc) / 2.0 / ppp) * ppp
        baseline = baseline.round unless frac
        baseline = baseline.to_f32

        view = fonts.atlas_view_id
        return if view.zero?

        color = cmd.color
        x_origin = cmd.pos.x * ppp
        inv = (1.0 / ppp).to_f32 # emit in points; the viewport scales back
        # UVs normalize against the atlas's CURRENT size — it grows on
        # demand, and a Glyph baked before a growth carries bake-time
        # UVs (see Glyph#u0).
        inv_uv = 1.0f32 / fonts.atlas_size.to_f32
        # Bold/italic cmds already draw through a REAL variant face
        # resolved in #fonts_for_cmd (a missing variant degrades to the
        # base face — never an emulated one), so the quads below are
        # plain: one pass, no shear, no double strike.
        # letter_spacing is absolute px — widen it with the draw size so
        # the tracking reads the same at 2x as at 1x. A per-text value
        # (TextCmd) replaces the stack's global for this run.
        saved_spacing = fonts.letter_spacing
        fonts.letter_spacing = (cmd.letter_spacing || saved_spacing) * ppp
        saved_word = fonts.word_spacing
        fonts.word_spacing = (cmd.word_spacing || saved_word) * ppp
        # The glyph quads ride ONE float slice and cross the FFI once
        # per RUN (egui_cr_text_quads → sh_text_run draws them as one
        # sgl bracket) — the per-vertex path spent ~5 wrapper calls per
        # glyph, the single largest emit cost of a text-heavy frame.
        buf = @@text_buf
        n = 0
        fonts.walk(cmd.text, draw_size) do |pen, g|
          next if g.w == 0 || g.h == 0
          xq = x_origin + pen + g.xoff
          x0 = (frac ? xq : xq.round).to_f32
          y0 = baseline - g.ytop.to_f32
          x1 = x0 + g.w.to_f32
          y1 = y0 + g.h.to_f32
          d = buf.to_unsafe + n * 12
          d[0] = x0 * inv
          d[1] = y0 * inv
          d[2] = x1 * inv
          d[3] = y1 * inv
          d[4] = g.ax * inv_uv
          d[5] = g.ay * inv_uv
          d[6] = (g.ax + g.w) * inv_uv
          d[7] = (g.ay + g.h) * inv_uv
          d[8] = color.r.to_f32
          d[9] = color.g.to_f32
          d[10] = color.b.to_f32
          d[11] = color.a.to_f32
          n += 1
          if n == TEXT_BUF_GLYPHS # chunk: one FFI call per buffer-load
            LibEguiCr.text_quads(view, buf.to_unsafe, n)
            n = 0
          end
        end
        LibEguiCr.text_quads(view, buf.to_unsafe, n) if n > 0
        fonts.letter_spacing = saved_spacing
        fonts.word_spacing = saved_word
      end

      # ── quad-fan staging (egui_cr_quad_fan) ─────────────────────────
      # Tessellated untextured quads (fills, gradient rings, strokes)
      # stage in @@fan_buf and cross the FFI once per bracket:
      # #quads_begin opens a bracket, the vertex helpers append, and
      # #quads_end flushes — same order semantics as the sgl begin/end
      # pair it replaces (a mid-bracket overflow chunk-flushes; sgl
      # merges consecutive same-state draws, so the split is free).
      def self.quads_begin : Nil
        @@fan_n = 0
      end

      def self.quads_end : Nil
        return if @@fan_n == 0
        LibEguiCr.quad_fan(@@fan_buf.to_unsafe, @@fan_n)
        @@fan_n = 0
      end

      def self.fan_vert(x : Float64, y : Float64, c : Egui::Color32) : Nil
        if @@fan_n == FAN_VERTS
          LibEguiCr.quad_fan(@@fan_buf.to_unsafe, @@fan_n)
          @@fan_n = 0
        end
        d = @@fan_buf.to_unsafe + @@fan_n * 6
        d[0] = x.to_f32
        d[1] = y.to_f32
        d[2] = c.r.to_f32
        d[3] = c.g.to_f32
        d[4] = c.b.to_f32
        d[5] = c.a.to_f32
        @@fan_n += 1
      end

      def self.quad(r : Egui::Rect, c : Egui::Color32) : Nil
        fan_vert(r.min.x, r.min.y, c)
        fan_vert(r.max.x, r.min.y, c)
        fan_vert(r.max.x, r.max.y, c)
        fan_vert(r.min.x, r.max.y, c)
      end

      # A quad from four arbitrary points (what the egui tessellator
      # produces for thick lines, rings and arcs — stroke geometry is
      # just quads in epaint too).
      def self.quad_pts(p1 : Egui::Pos2, p2 : Egui::Pos2, p3 : Egui::Pos2,
                        p4 : Egui::Pos2, c : Egui::Color32) : Nil
        fan_vert(p1.x, p1.y, c)
        fan_vert(p2.x, p2.y, c)
        fan_vert(p3.x, p3.y, c)
        fan_vert(p4.x, p4.y, c)
      end

      TAU = (2.0 * Math::PI)

      # Full-circle tessellation segment count, using the same radius
      # cutoffs as upstream epaint (`Tessellator::add_circle`: 8/16/
      # 32/64/128). Small circles stay cheap, big ones stay round; the
      # MSAA framebuffer (src/c_extensions/sokol_shim.c, `msaa:`/EGUI_MSAA — 4x
      # by default) smooths the edges.
      def self.circle_segments(radius : Float64) : Int32
        if radius <= 2.0
          8
        elsif radius <= 5.0
          16
        elsif radius < 18.0
          32
        elsif radius < 50.0
          64
        else
          128
        end
      end

      def self.paint_circle(cmd : Egui::CircleCmd) : Nil
        apply_scissor(cmd.clip)

        if fill = cmd.fill
          quads_begin
          segments = circle_segments(cmd.radius)
          segments.times do |i|
            a0 = TAU * i / segments
            a1 = TAU * (i + 1) / segments
            v0 = Egui::Pos2.new(cmd.center.x + cmd.radius * Math.cos(a0),
              cmd.center.y + cmd.radius * Math.sin(a0))
            v1 = Egui::Pos2.new(cmd.center.x + cmd.radius * Math.cos(a1),
              cmd.center.y + cmd.radius * Math.sin(a1))
            # degenerate quad == triangle (c, c, v0, v1)
            quad_pts(cmd.center, cmd.center, v0, v1, fill)
          end
          quads_end
        end

        if (stroke = cmd.stroke) && cmd.stroke_width > 0
          paint_ring(cmd.center, cmd.radius, 0.0, TAU, cmd.stroke_width, stroke, cmd.clip)
        end
      end

      def self.paint_line(cmd : Egui::LineCmd) : Nil
        apply_scissor(cmd.clip)

        p1 = cmd.p1
        p2 = cmd.p2
        # Snap axis-aligned lines to the pixel grid: a width-1 line
        # centered on a pixel boundary antialiases across two rows
        # (looks 2px); centered on k+0.5 it covers exactly one. The
        # snap lives in PHYSICAL pixels — (floor(y·ppp)+0.5)/ppp — the
        # same grid the glyph quads round onto; a point-space floor is
        # twice as coarse on retina (ppp=2), so a pixel-snapped scroll
        # stepping one physical pixel (half a point) left the line
        # alternating a full point up/down against its text (the
        # scroll_anim underline wobble).
        #
        # While a subpixel scroll area is MOVING (ScrollArea.subpixel_text?,
        # the fractional-glyph latch) the snap is skipped: the stroke
        # glides fractionally with the glyphs and rect chrome instead of
        # stepping the point grid — underlines/blockquote bars stay
        # glued to their rows in motion too.
        ppp = @@pixels_per_point
        frac = Egui::ScrollArea.subpixel_text?
        if (p2.y - p1.y).abs < 1e-9 # horizontal
          unless frac
            y = (p1.y * ppp).floor
            y = (y + 0.5) / ppp
            p1 = Egui::Pos2.new(p1.x, y)
            p2 = Egui::Pos2.new(p2.x, y)
          end
        elsif (p2.x - p1.x).abs < 1e-9 # vertical
          unless frac
            x = (p1.x * ppp).floor
            x = (x + 0.5) / ppp
            p1 = Egui::Pos2.new(x, p1.y)
            p2 = Egui::Pos2.new(x, p2.y)
          end
        end
        d = p2 - p1
        len = d.length
        return if len < 1e-9
        # perpendicular unit vector scaled to half the stroke width
        n = Egui::Vec2.new(-d.y / len, d.x / len) * (cmd.width / 2.0)
        quads_begin
        quad_pts(p1 - n, p2 - n, p2 + n, p1 + n, cmd.color)
        quads_end
      end

      def self.paint_arc(cmd : Egui::ArcCmd) : Nil
        clip = cmd.clip
        paint_ring(cmd.center, cmd.radius, cmd.start_angle, cmd.end_angle,
          cmd.width, cmd.color, clip)
      end

      # A filled triangle as a degenerate quad (a, a, b, c) — the same
      # trick the circle fan in #paint_circle uses.
      def self.paint_tri(cmd : Egui::TriCmd) : Nil
        apply_scissor(cmd.clip)
        quads_begin
        quad_pts(cmd.a, cmd.a, cmd.b, cmd.c, cmd.fill)
        quads_end
      end

      # The shared geometry of stroked circles and arcs: a strip of quads
      # between radius - width/2 and radius + width/2.
      def self.paint_ring(center : Egui::Pos2, radius : Float64,
                          start_angle : Float64, end_angle : Float64,
                          width : Float64, color : Egui::Color32,
                          clip : Egui::Rect) : Nil
        apply_scissor(clip)

        r0 = {radius - width / 2.0, 0.0}.max
        r1 = radius + width / 2.0
        span = end_angle - start_angle
        segments = Math.max(8,
          (circle_segments(r1) * span.abs / TAU).ceil.to_i)

        quads_begin
        segments.times do |i|
          a0 = start_angle + span * i / segments
          a1 = start_angle + span * (i + 1) / segments
          c0 = Math.cos(a0)
          s0 = Math.sin(a0)
          c1 = Math.cos(a1)
          s1 = Math.sin(a1)
          quad_pts(
            Egui::Pos2.new(center.x + r0 * c0, center.y + r0 * s0),
            Egui::Pos2.new(center.x + r1 * c0, center.y + r1 * s0),
            Egui::Pos2.new(center.x + r1 * c1, center.y + r1 * s1),
            Egui::Pos2.new(center.x + r0 * c1, center.y + r0 * s1),
            color)
        end
        quads_end
      end

      # --- box-shadow (CSS) --------------------------------------------------
      #
      # A blurred band around (outset) or inside (inset) a rounded rect,
      # built from gradient bands: each band is a quad strip between two
      # offsets of the rect's rounded perimeter, per-vertex alpha from a
      # gaussian-ish falloff table — Gouraud interpolation does the
      # smoothing, the same machinery as the fill2 vertical gradients.
      # Upstream egui blurs shadows the same way conceptually (tessellator
      # `feathering` widened to `blur_width`), but has no inset at all.

      # One point of a rounded-rect perimeter: position, INWARD unit
      # normal (edge normals axis-aligned, corner normals aimed at the
      # corner center) and the (one or two) sides the point belongs to —
      # inset band depths differ per side, corner points blend the two.
      alias PerimPt = {Egui::Pos2, Egui::Vec2, Symbol, Symbol}

      # Walk the rounded perimeter clockwise: top edge → TR arc → right
      # edge → BR arc → bottom edge → BL arc → left edge → TL arc.
      # Straight edges carry only their endpoints — alpha never varies
      # along an edge, so one quad per band spans it. (`_sided` keeps it
      # apart from the plain Array(Pos2) #rounded_perimeter the fill
      # paths use — same name+signature would silently shadow it.)
      # Same reuse contract as @@perim_scratch: the sided perimeter's
      # consumers (stroke tessellation) iterate synchronously.
      @@perim_sided_scratch = [] of PerimPt

      # Sided twin of #arc_into — closure-free like the plain
      # perimeters (see #arc_into): the old `corner = ->(…)` literal
      # paid an env malloc per call.
      private def self.sided_arc_into(pts : Array(PerimPt), cx : Float64,
                                      cy : Float64, radius : Float64,
                                      a0 : Float64, s1 : Symbol,
                                      s2 : Symbol) : Nil
        6.times do |i|
          a = a0 + (Math::PI / 2.0) * i / 5.0
          dir = Egui::Vec2.new(Math.cos(a), Math.sin(a))
          pts << {Egui::Pos2.new(cx + radius * dir.x, cy + radius * dir.y),
                  dir * -1.0, s1, s2}
        end
      end

      def self.rounded_perimeter_sided(r : Egui::Rect, radius : Float64) : Array(PerimPt)
        radius = {radius, r.width / 2.0, r.height / 2.0}.min
        pts = @@perim_sided_scratch
        pts.clear
        pts << {Egui::Pos2.new(r.min.x + radius, r.min.y),
                Egui::Vec2.new(0.0, 1.0), :top, :top}
        sided_arc_into(pts, r.max.x - radius, r.min.y + radius, radius, Math::PI * 1.5, :top, :right)
        pts << {Egui::Pos2.new(r.max.x, r.min.y + radius),
                Egui::Vec2.new(-1.0, 0.0), :right, :right}
        sided_arc_into(pts, r.max.x - radius, r.max.y - radius, radius, 0.0, :right, :bottom)
        pts << {Egui::Pos2.new(r.max.x - radius, r.max.y),
                Egui::Vec2.new(0.0, -1.0), :bottom, :bottom}
        sided_arc_into(pts, r.min.x + radius, r.max.y - radius, radius, Math::PI / 2.0, :bottom, :left)
        pts << {Egui::Pos2.new(r.min.x, r.max.y - radius),
                Egui::Vec2.new(1.0, 0.0), :left, :left}
        sided_arc_into(pts, r.min.x + radius, r.min.y + radius, radius, Math::PI, :left, :top)
        pts
      end

      # Gaussian-ish falloff for one band stop. `t` is the distance
      # from the caster edge in units of the falloff reach (1 = rim);
      # `peak` is the coverage at the edge itself — 1.0 for an inset
      # shadow (full alpha at the wall), 0.5 for an outset one (CSS
      # centers the gaussian, σ = blur/2, ON the silhouette, so just
      # outside the edge only half the declared alpha shows). exp(-2t²)
      # is that gaussian's tail, renormalized to hit exactly 0 at the
      # rim (t=1) so the band's inner edge never steps. `inner` flips
      # the ramp to the INSIDE of the silhouette: the same centered
      # gaussian accumulates coverage inward too — 1 − peak·g, i.e.
      # half the alpha at the edge rising to full at the reach inside
      # (the browser's smooth ramp; a solid interior read as an extra
      # hard-edged shadow on the offset/spread strip).
      def self.shadow_stop(color : Egui::Color32, t : Float64,
                           peak : Float64 = 1.0, inner : Bool = false) : Egui::Color32
        g = (Math.exp(-2.0 * t * t) - Math.exp(-2.0)) / (1.0 - Math.exp(-2.0))
        a = color.a.to_f64 * (inner ? 1.0 - peak * g : peak * g)
        a = (a + 0.5).floor.to_u8
        Egui::Color32.new(color.r, color.g, color.b, a)
      end

      # Emit the band quads between perimeter offset `t0 * depth` and
      # `t1 * depth` (depth is per-point — sides can differ for inset
      # shadows); outward when `sign` is -1, inward when +1.
      def self.shadow_band(pts : Array(PerimPt),
                           depths : Array(Float64), t0 : Float64, t1 : Float64,
                           color : Egui::Color32, sign : Float64,
                           peak : Float64 = 1.0, inner : Bool = false) : Nil
        c0 = shadow_stop(color, t0, peak, inner)
        c1 = shadow_stop(color, t1, peak, inner)
        pts.each_with_index do |(p, n, _, _), i|
          q = pts[(i + 1) % pts.size]
          qn = q[1]
          p0 = p + n * (sign * depths[i] * t0)
          p1 = q[0] + qn * (sign * depths[i + 1 == pts.size ? 0 : i + 1] * t0)
          p0b = p + n * (sign * depths[i] * t1)
          p1b = q[0] + qn * (sign * depths[i + 1 == pts.size ? 0 : i + 1] * t1)
          sgl_quad_colors(p0, p1, p1b, p0b, c0, c1)
        end
      end

      def self.sgl_quad_colors(p0 : Egui::Pos2, p1 : Egui::Pos2,
                               p2 : Egui::Pos2, p3 : Egui::Pos2,
                               c_edge : Egui::Color32,
                               c_inner : Egui::Color32) : Nil
        fan_vert(p0.x, p0.y, c_edge)
        fan_vert(p1.x, p1.y, c_edge)
        fan_vert(p2.x, p2.y, c_inner)
        fan_vert(p3.x, p3.y, c_inner)
      end

      def self.paint_shadow(cmd : Egui::ShadowCmd) : Nil
        return if cmd.color.a.zero?
        apply_scissor(cmd.clip)

        if cmd.inset?
          paint_shadow_inset(cmd)
        else
          paint_shadow_outset(cmd)
        end
      end

      # Outset: the caster is the rect translated by `offset` and
      # expanded by `spread` (corner radius grows with both, like
      # upstream `Shadow::as_shape`); `blur` fades outward from there.
      # A ~zero blur leaves the plain offset/spread silhouette.
      def self.paint_shadow_outset(cmd : Egui::ShadowCmd) : Nil
        base = cmd.rect.translate(cmd.offset).expand(cmd.spread)
        radius = cmd.rounding + cmd.spread
        blur = cmd.blur

        if blur <= 0.5
          if cmd.spread > 0.5 || cmd.offset.x.abs >= 0.5 || cmd.offset.y.abs >= 0.5
            rounded_rect_fill(base, radius, cmd.color)
          end
          return
        end

        # CSS falloff on BOTH sides of the caster silhouette: the
        # gaussian (σ = blur/2) is centered on the edge, so coverage
        # ramps INWARD as well — half the color alpha at the edge
        # rising to full at 1.5·blur inside (inner bands + the solid
        # core beyond the reach). The old solid silhouette showed the
        # offset/spread strip at full alpha — an extra hard-edged
        # shadow no browser paints.
        pts = rounded_perimeter_sided(base, radius)
        # Bands cover the falloff's reach (1.5·blur — same tail as the
        # SDF shader), ~1px each (alpha stops follow the gaussian,
        # interpolated linearly INSIDE a band — coarser bands read as
        # visible steps on large blurs); capped at 24 (the finer the
        # bands, the closer the piecewise-linear CPU falloff converges
        # to the SDF shader's smooth gaussian — the twinshot html
        # parity threshold). Peak 0.5: the gaussian is centered on the
        # edge (see #shadow_stop).
        reach = blur * 1.5
        bands = {reach.ceil.to_i, 1}.max.clamp(1..24)
        # The solid core (deep inside the reach, where the centered
        # gaussian has saturated) paints FIRST — #rounded_rect_fill
        # opens its own begin/end block, so it must NOT sit inside the
        # bands' one below.
        inner = {reach, base.width / 2.0, base.height / 2.0}.min
        if inner > 0.5
          rounded_rect_fill(base.expand(-inner), {radius - inner, 0.0}.max,
            cmd.color)
        else
          # Caster smaller than the reach: the ramp saturates before
          # the center — full fill is the deep-inside limit.
          rounded_rect_fill(base, radius, cmd.color)
        end
        quads_begin
        if inner > 0.5
          depths_in = Array.new(pts.size, inner)
          bands.times do |k|
            shadow_band(pts, depths_in, k.to_f64 / bands,
              (k + 1).to_f64 / bands, cmd.color, 1.0, peak: 0.5, inner: true)
          end
        end
        depths = Array.new(pts.size, reach)
        bands.times do |k|
          shadow_band(pts, depths, k.to_f64 / bands,
            (k + 1).to_f64 / bands, cmd.color, -1.0, peak: 0.5)
        end
        quads_end
      end

      # Inset: the band lives INSIDE the rect, per-side depth ≈ 0.7×blur
      # (the measured Chrome/Skia inset reach) plus the offset's push
      # towards that side (CSS `inset 0 1px` — y+1 is down — deepens the
      # TOP band, thins the bottom one to nothing) and `spread`
      # everywhere. The gaussian is centered on
      # the wall (same rule as the outset edge): HALF the color alpha
      # at the wall fading inward — peak 0.5 on #shadow_band. Depths
      # clamp to half the rect's small side so opposing bands never
      # cross the center; CORNER points additionally clamp to the
      # corner radius (past it the inner corner is sharp in CSS — the
      # collapsed arc points approximate that diagonal), but the
      # straight edges take the full depth: clamping them too capped
      # every deep blur at `rounding` px (blur 16 and 32 rendered
      # identically).
      def self.paint_shadow_inset(cmd : Egui::ShadowCmd) : Nil
        r = cmd.rect
        b = cmd.blur * 0.7 + cmd.spread
        d_top = {b + cmd.offset.y, 0.0}.max
        d_bottom = {b - cmd.offset.y, 0.0}.max
        d_left = {b + cmd.offset.x, 0.0}.max
        d_right = {b - cmd.offset.x, 0.0}.max
        return if d_top <= 0.0 && d_bottom <= 0.0 &&
                  d_left <= 0.0 && d_right <= 0.0

        pts = rounded_perimeter_sided(r, cmd.rounding)
        radius = {cmd.rounding, r.width / 2.0, r.height / 2.0}.min
        side = {r.width, r.height}.min / 2.0
        corner_cap = {radius - 0.25, 0.0}.max
        depths = pts.map do |(_, _, s1, s2)|
          d = (side_depth(s1, d_top, d_bottom, d_left, d_right) +
               side_depth(s2, d_top, d_bottom, d_left, d_right)) / 2.0
          # radius - 0.25 keeps the inner corner non-inverted; the
          # max(0) collapses bands at near-sharp corners instead of
          # flipping them outward.
          cap = s1 == s2 ? side : {corner_cap, side}.min
          {d, cap}.min
        end
        max_depth = depths.max
        return if max_depth <= 0.0

        bands = {max_depth.ceil.to_i, 1}.max.clamp(1..12)
        quads_begin
        bands.times do |k|
          shadow_band(pts, depths, k.to_f64 / bands,
            (k + 1).to_f64 / bands, cmd.color, 1.0, peak: 0.5)
        end
        quads_end
      end

      def self.side_depth(side : Symbol, d_top : Float64, d_bottom : Float64,
                          d_left : Float64, d_right : Float64) : Float64
        case side
        when :top    then d_top
        when :bottom then d_bottom
        when :left   then d_left
        else              d_right
        end
      end

      def self.bar(r : Egui::Rect, c : Egui::Color32) : Nil
        quad(r, c)
      end

      # GPU textures via the shim (sg_make_image/sampler/view); the
      # core sees opaque UInt64 handles only.
      class SokolTextureRegistry < Egui::TextureRegistry
        # Real GPU textures — Svg#paint engages its raster-texture
        # cache on this flag.
        def graphical? : Bool
          true
        end

        # Evictions queued during #destroy_later die after the pass —
        # see the base-class comment.
        @pending_destroys = [] of UInt64

        # Guards for caller mistakes that would otherwise be sokol
        # VALIDATION panics and abort the whole process: #update is
        # only legal on a live stream texture, at its create-time
        # size, once per frame (VALIDATE_UPDIMG_ONCE). A dropped
        # update just shows one frame later — the callers are video /
        # camera feeds, never authoritative UI state.
        @streams = {} of UInt64 => {Int32, Int32}
        @frame_updated = Set(UInt64).new
        @warned = Set(Symbol).new

        private def warn_once(kind : Symbol, msg : String) : Nil
          return if @warned.includes?(kind)
          @warned << kind
          STDERR.puts("egui: textures: #{msg} (further occurrences silent)")
        end

        def begin_frame : Nil
          @frame_updated.clear
        end

        def destroy_later(id : UInt64) : Nil
          @pending_destroys << id unless id.zero?
        end

        def pending_destroys? : Bool
          !@pending_destroys.empty?
        end

        def flush_destroys : Nil
          @pending_destroys.each do |id|
            destroy(id)
          end
          @pending_destroys.clear
        end

        def register_rgba(width : Int32, height : Int32,
                          data : Bytes) : UInt64
          # a short buffer would be an out-of-bounds read inside the shim
          return 0_u64 if width <= 0 || height <= 0 ||
                          data.size < width * height * 4
          id = LibEguiCr.make_texture(width, height,
            data.to_unsafe).to_u64
          # sokol may hand a destroyed stream id back out — a recycled
          # handle is no longer a stream texture
          @streams.delete(id)
          id
        end

        def create_stream(width : Int32, height : Int32) : UInt64
          return 0_u64 if width <= 0 || height <= 0
          id = LibEguiCr.make_stream_texture(width, height).to_u64
          @streams[id] = {width, height} unless id.zero?
          id
        end

        def update(id : UInt64, width : Int32, height : Int32,
                   data : Bytes) : Nil
          return if id.zero?
          if (dims = @streams[id]?)
            if width != dims[0] || height != dims[1] ||
               data.size != width * height * 4
              warn_once(:bad_size, "update of stream texture #{id} with " \
                                   "#{width}x#{height}/#{data.size}B dropped (created " \
                                   "#{dims[0]}x#{dims[1]})")
              return
            end
            if @frame_updated.includes?(id)
              warn_once(:twice, "second update of texture #{id} in one " \
                                "frame dropped (sokol: one sg_update_image per image " \
                                "and frame)")
              return
            end
          else
            warn_once(:not_stream, "update of unknown or static " \
                                   "texture #{id} dropped")
            return
          end
          @frame_updated << id
          LibEguiCr.update_texture(id.to_u32!, width, height,
            data.to_unsafe)
        end

        def destroy(id : UInt64) : Nil
          return if id.zero?
          @streams.delete(id)
          @frame_updated.delete(id)
          LibEguiCr.destroy_texture(id.to_u32!)
        end
      end

      # Custom GPU fragment shaders via the shim's runtime-GLSL section
      # (GL builds only — Vulkan answers 0 and nothing draws).
      class SokolShaderRegistry < Egui::ShaderRegistry
        def graphical? : Bool
          true
        end

        def create(body : String) : UInt64
          id = LibEguiCr.shader_create(body.to_unsafe).to_u64
          id
        end

        def destroy(id : UInt64) : Nil
          return if id.zero?
          LibEguiCr.shader_destroy(id.to_u32!)
        end
      end

      @@cbs : {LibEguiCr::InitCb, LibEguiCr::FrameCb, LibEguiCr::EventCb, LibEguiCr::CleanupCb}?
    end
  end
end
