# WebView widget — a native web browser embedded as a child view of
# the egui window (WebKit on macOS; see driver/webview.cr).
#
# Usage:
#
#   # with the driver required (installs the default factory):
#   ui.webview
#   # or with an app-owned backend (created once, load content into it):
#   ui.webview(backend)
#
# Z-ORDER CONTRACT: the native view is composited by the OS ABOVE
# everything egui draws — egui content cannot cover it, and pointer
# events over the rect go to the browser (the responder chain), not
# to egui. Treat the rect as a hole in the egui UI.
#
# The backend is app/Repo-owned (the immediate-mode widget is rebuilt
# every frame; the native view must persist). When the widget stops
# rendering — a switched-away tab — a per-frame sweep hides any
# registered backend that no widget placed this frame (see #ui).
# LIMITATION: if NO webview widget renders at all, nothing drives the
# sweep — the last view stays on screen until the app calls
# `backend.place(..., visible: false)`/`close` itself.
#
# Headless (no driver, no factory): allocates the rect and paints a
# placeholder telling the user which require is missing — the widget
# itself compiles everywhere (specs, mobile).

module Egui
  class WebViewWidget
    include Widget

    # Backends whose widget was seen within this window of time stay
    # visible; older marks hide. 0.25s tolerates down to ~4 fps without
    # hide/show flicker; an idle app wakes with one stale frame before
    # the sweep catches up (dt is the pre-switch gap then).
    private HIDE_AFTER = 0.25

    @backend : WebView::Backend?

    def initialize(backend : WebView::Backend? = nil)
      @backend = backend
    end

    def ui(ui : Ui) : Response
      rect = ui.allocate_at_least(
        Vec2.new(ui.available_width, ui.available_height))
      backend = resolve_backend
      if backend
        sweep_stale(ui.ctx, keep: backend)
        backend.place(rect, true, ui.ctx.pixels_per_point)
        WebView::Repo.mark(backend, ui.ctx.input.time)
        # A load in flight keeps frames coming so the page appears
        # without a mouse move; the shim's KVO wake covers the rest.
        ui.ctx.request_repaint if backend.loading?
      else
        paint_placeholder(ui, rect)
      end
      ui.interact(rect, ui.next_widget_id, Sense.none)
    end

    private def resolve_backend : WebView::Backend?
      if (b = @backend)
        WebView::Repo.register(b)
        return b
      end
      if (factory = WebView::Repo.backend_factory)
        b = factory.call
        @backend = b
        WebView::Repo.register(b)
        b
      else
        nil
      end
    end

    # Hide backends whose widget has not placed them recently (tab
    # switch). Time-marked instead of frame-marked because the Context
    # exposes no frame counter — `keep` (placed THIS frame, right
    # below) and anything marked within the threshold stay visible.
    # Multiple webviews in one frame mark ~the same time, so they
    # never hide each other.
    private def sweep_stale(ctx : Context, keep : WebView::Backend) : Nil
      now = ctx.input.time
      WebView::Repo.backends.each do |b|
        next if b == keep
        mark = WebView::Repo.marks[b]?
        next if mark.nil? || now - mark <= HIDE_AFTER
        b.place(Rect.from_min_size(Pos2.zero, Vec2.zero), false,
                ctx.pixels_per_point)
      end
    end

    private def paint_placeholder(ui : Ui, rect : Rect) : Nil
      p = ui.painter
      p.rect(rect, 6.0, fill: ui.style.visuals.panel_fill)
      text = "WebView backend not loaded —\n" \
             "require \"egui/driver/webview\" (macOS/WebKit)"
      color = ui.style.visuals.text_color
      lines = text.split('\n')
      y = rect.center.y - lines.size * 10.0
      lines.each do |line|
        p.text(Pos2.new(rect.center.x, y + 10.0), line,
               ui.style.font_size, color)
        y += 20.0
      end
    end
  end
end

# Reopen Egui::Ui for the one-line entry.
class Egui::Ui
  # One-line entry: embed a native web view. `backend` may be nil —
  # then the Repo factory (installed by a driver require) is used, or
  # the placeholder paints.
  def webview(backend : Egui::WebView::Backend? = nil) : Egui::Response
    add(Egui::WebViewWidget.new(backend))
  end
end
