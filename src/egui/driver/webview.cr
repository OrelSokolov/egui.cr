# WKWebView bindings + Native — the macOS WebView::Backend.
#
# OPT-IN: apps require this file explicitly
#   require "egui/driver/webview"
# and everything else links neither the archive nor WebKit — the
# @[Link]s below are what keep them out (the egui_cr_pty split).
#
# The shim (src/c_extensions/webview_shim.m, archived into its own
# libegui_cr_webview.a) hosts the WKWebView as a child view of the
# egui window: the OS composites it above everything egui draws, and
# AppKit routes input over its rect to the page (the widget's
# z-order contract). Every entry point marshals onto the main queue —
# the macOS loop is inverted (run_detached_mac), update code runs on
# a worker — and the state snapshot is KVO-fed under a mutex, polled
# per frame by #poll. KVO changes ring #wake (egui_cr_wake_main via
# the function pointer the driver installs below) so a finished load
# repaints without a mouse move.
#
# The WKWebView attaches LAZILY: create() is a plain struct — the
# view itself materializes on the first place() with a live window,
# so creating backends during app construction is fine.
#
# PLATFORMS: macOS only for now. Windows (WebView2 via LoadLibrary)
# and Linux (webkit2gtk via dlopen) follow the same Backend seam —
# fail the build loudly here instead of dying at link time.
{% if flag?(:android) || flag?(:ios) %}
  {% raise "egui-cr: driver/webview is not available on mobile — the platform webviews (iOS embeddable WKWebView, Android WebView) are a separate port. The widget itself compiles; feed it a custom WebView::Backend." %}
{% end %}
{% unless flag?(:darwin) %}
  {% raise "egui-cr: driver/webview (WKWebView) is macOS-only. Windows (WebView2) and Linux (webkit2gtk) drivers are planned — the widget itself compiles everywhere." %}
{% end %}

@[Link("egui_cr_webview")]
@[Link(framework: "WebKit")]
lib LibWv
  type Wv = Void*

  fun create = egui_cr_wv_create : Wv
  fun set_wake = egui_cr_wv_set_wake(cb : (->)) : Void
  fun load_html = egui_cr_wv_load_html(wv : Wv, html : UInt8*,
                                       base_url : UInt8*) : Void
  fun load_url = egui_cr_wv_load_url(wv : Wv, url : UInt8*) : Void
  fun eval = egui_cr_wv_eval(wv : Wv, js : UInt8*) : Void
  fun reload = egui_cr_wv_reload(wv : Wv) : Void
  fun back = egui_cr_wv_back(wv : Wv) : Void
  fun forward = egui_cr_wv_forward(wv : Wv) : Void
  fun focus = egui_cr_wv_focus(wv : Wv) : Void
  # Window-point rect, TOP-LEFT origin (the shim flips Y into
  # AppKit's bottom-left space); visible 0/1.
  fun place = egui_cr_wv_place(wv : Wv, x : Float32, y : Float32,
                               w : Float32, h : Float32,
                               visible : Int32) : Void
  fun state = egui_cr_wv_state(wv : Wv, loading : Int32*,
                               progress : Float64*, url : UInt8*,
                               url_cap : Int32, title : UInt8*,
                               title_cap : Int32, can_back : Int32*,
                               can_forward : Int32*) : Void
  fun destroy = egui_cr_wv_destroy(wv : Wv) : Void
end

# sokol_app entry points the conversion below needs. No @[Link]: the
# app already links libegui_cr_sokol.a through its driver; this only
# references two of its existing symbols.
lib LibWvSokol
  fun sapp_dpi_scale : Float32
  fun wake_main = egui_cr_wake_main : Void
end

module Egui
  module WebView
    class Error < Exception; end

    # The native WKWebView backend (see the file header for the
    # threading/attachment contract).
    class Native < Backend
      URL_CAP = 2048
      TITLE_CAP = 512

      @handle : LibWv::Wv
      @url_buf = Bytes.new(URL_CAP)
      @title_buf = Bytes.new(TITLE_CAP)
      @closed = false

      def initialize
        @handle = LibWv.create
        raise Error.new("webview create failed") if @handle.null?
      end

      def load_html(html : String, base_url : String? = nil) : Nil
        return if @closed
        base = base_url.try &.to_unsafe || Pointer(UInt8).null
        LibWv.load_html(@handle, html.to_unsafe, base)
      end

      def load_url(url : String) : Nil
        return if @closed
        LibWv.load_url(@handle, url.to_unsafe)
      end

      def eval_js(js : String) : Nil
        return if @closed
        LibWv.eval(@handle, js.to_unsafe)
      end

      def reload : Nil
        return if @closed
        LibWv.reload(@handle)
      end

      def go_back : Nil
        return if @closed
        LibWv.back(@handle)
      end

      def go_forward : Nil
        return if @closed
        LibWv.forward(@handle)
      end

      def focus : Nil
        return if @closed
        LibWv.focus(@handle)
      end

      # egui logical (top-left) → window points: egui units map to
      # window points as pixels_per_point / dpi_scale (identity in the
      # normal case; a forced EGUI_DPR turns egui units into
      # framebuffer pixels, rescaling them against the window).
      def place(rect : Rect, visible : Bool,
                pixels_per_point : Float64) : Nil
        return if @closed
        dpi = LibWvSokol.sapp_dpi_scale
        factor = dpi > 0.0 ? pixels_per_point / dpi : 1.0
        LibWv.place(@handle,
          (rect.min.x * factor).to_f32, (rect.min.y * factor).to_f32,
          (rect.width * factor).to_f32, (rect.height * factor).to_f32,
          visible ? 1 : 0)
      end

      def loading? : Bool
        poll[0] != 0
      end

      def progress : Float64
        poll[1]
      end

      def url : String?
        s = poll
        s[4].empty? ? nil : s[4]
      end

      def title : String?
        s = poll
        s[5].empty? ? nil : s[5]
      end

      def can_back? : Bool
        poll[2] != 0
      end

      def can_forward? : Bool
        poll[3] != 0
      end

      def close : Nil
        return if @closed
        @closed = true
        LibWv.destroy(@handle)
        WebView::Repo.forget(self)
      end

      # One state poll: {loading, progress, can_back, can_forward,
      # url, title}. A mutex pass + two fixed-size copies — cheap
      # enough for the per-frame getters.
      private def poll : {Int32, Float64, Int32, Int32, String, String}
        return {0, 0.0, 0, 0, "", ""} if @closed
        loading = uninitialized Int32
        progress = uninitialized Float64
        can_back = uninitialized Int32
        can_forward = uninitialized Int32
        LibWv.state(@handle, pointerof(loading), pointerof(progress),
          @url_buf, URL_CAP, @title_buf, TITLE_CAP,
          pointerof(can_back), pointerof(can_forward))
        {loading, progress, can_back, can_forward,
         cstr(@url_buf), cstr(@title_buf)}
      end

      private def cstr(buf : Bytes) : String
        len = buf.index(0_u8) || buf.size
        String.new(buf.to_unsafe, len)
      end
    end
  end
end

# KVO changes (a finished load, a title landing) must wake the parked
# detached loop — egui_cr_wake_main is a thread-safe doorbell write.
# Installed at require time so the shim never links sokol symbols.
LibWv.set_wake(->{ LibWvSokol.wake_main })

# Default factory (the TerminalRepo.session_factory pattern, but
# installed by the driver itself — Native.new takes no arguments).
# The .as keeps the declared Proc(Backend) type.
Egui::WebView::Repo.backend_factory =
  ->{ Egui::WebView::Native.new.as(Egui::WebView::Backend) }
