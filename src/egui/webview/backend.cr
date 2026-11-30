# WebView backend seam: everything the WebViewWidget needs from a
# native browser view. `Native` (driver/webview.cr — WKWebView on
# macOS) is the implementation; headless specs drive a fake, and
# without any driver the widget renders its placeholder.
#
# The native view is a CHILD VIEW of the egui window (not pixels in
# the egui scene): the OS composites it above everything egui draws,
# so nothing egui-side can cover it, and input over the rect goes to
# the browser (AppKit's responder chain), not to egui. The widget
# positions the view every frame through #place.

module Egui
  module WebView
    abstract class Backend
      # Load an HTML document (about:blank semantics when base_url is
      # nil; a base_url makes relative resources resolve).
      abstract def load_html(html : String, base_url : String? = nil) : Nil

      abstract def load_url(url : String) : Nil

      # Run JavaScript in the page (fire-and-forget — no result
      # callback yet).
      abstract def eval_js(js : String) : Nil

      abstract def reload : Nil
      abstract def go_back : Nil
      abstract def go_forward : Nil

      # Make the page the keyboard focus (clicks focus it natively
      # already — this is the programmatic path).
      abstract def focus : Nil

      # Position the native view over the widget's rect. `rect` is in
      # egui logical coordinates (top-left origin); `pixels_per_point`
      # comes from the widget's Context so the driver can convert into
      # window points. Called EVERY frame while the widget renders;
      # `visible: false` hides the view (tab switch — the OS view must
      # not linger over a UI that stopped showing it).
      abstract def place(rect : Rect, visible : Bool,
                         pixels_per_point : Float64) : Nil

      # Load-in-flight state for repaints/progress UI. Poll per frame.
      abstract def loading? : Bool
      abstract def progress : Float64
      abstract def url : String?
      abstract def title : String?
      abstract def can_back? : Bool
      abstract def can_forward? : Bool

      # Exactly-once teardown. No call after this.
      abstract def close : Nil
    end

    # Driver seam (the TerminalRepo pattern): the widget's lazy
    # backend factory. A driver requires itself into the app with
    #   require "egui/driver/webview"
    # and installs its default factory here at require time; apps may
    # override. Without a driver the widget renders its placeholder
    # (headless builds, mobile, missing platform support).
    module Repo
      class_property backend_factory : Proc(Backend)? = nil

      # Backends seen by the widget pass — the sweep that hides views
      # whose widget stopped rendering walks this list.
      class_property backends : Array(Backend) = Array(Backend).new

      # Last time each backend's widget placed it (input.time — the
      # Context exposes no frame counter). The widget marks on every
      # placement; the sweep hides older marks.
      class_property marks : Hash(Backend, Float64) =
        {} of Backend => Float64

      def self.register(backend : Backend) : Nil
        backends << backend unless backends.includes?(backend)
      end

      def self.mark(backend : Backend, time : Float64) : Nil
        marks[backend] = time
      end

      def self.forget(backend : Backend) : Nil
        backends.delete(backend)
        marks.delete(backend)
      end
    end

  end
end
