# WebView widget (driver-free half): the placeholder paints without a
# backend, a resolved backend gets placed every frame, and the stale
# sweep hides a backend whose widget stopped rendering. The WKWebView
# driver itself is macOS-only native code — not specable headless;
# these specs pin the widget's side of the Backend contract.

require "spec"
require "../src/egui"

WEBVIEW_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

def webview_frame(ctx : Egui::Context,
                  events : Array(Egui::Event) = [] of Egui::Event,
                  time : Float64 = 0.016, &)
  ctx.begin_frame(Egui::RawInput.new(WEBVIEW_SCREEN, events, time))
  yield ctx
  ctx.end_frame
end

# Records #place calls; fakes the loading flag for the repaint check.
class FakeWebviewBackend < Egui::WebView::Backend
  property placements = [] of {Egui::Rect, Bool, Float64}
  property loading = false

  def load_html(html : String, base_url : String? = nil) : Nil
  end

  def load_url(url : String) : Nil
  end

  def eval_js(js : String) : Nil
  end

  def reload : Nil
  end

  def go_back : Nil
  end

  def go_forward : Nil
  end

  def focus : Nil
  end

  def place(rect : Egui::Rect, visible : Bool,
            pixels_per_point : Float64) : Nil
    placements << {rect, visible, pixels_per_point}
  end

  def loading? : Bool
    loading
  end

  def progress : Float64
    0.0
  end

  def url : String?
    nil
  end

  def title : String?
    nil
  end

  def can_back? : Bool
    false
  end

  def can_forward? : Bool
    false
  end

  def close : Nil
    Egui::WebView::Repo.forget(self)
  end
end

describe Egui::WebViewWidget do
  before_each do
    Egui::WebView::Repo.backend_factory = nil
    Egui::WebView::Repo.backends.clear
    Egui::WebView::Repo.marks.clear
  end

  it "paints the placeholder without a backend or factory" do
    ctx = Egui::Context.new
    rect = nil
    webview_frame(ctx) do
      ctx.central_panel(id: "main") do |ui|
        rect = ui.webview.rect
      end
    end
    # The rect is allocated (the hole in the UI) — the central panel's
    # content width minus its side margins; nothing was placed.
    rect.not_nil!.width.should be > 700.0
    Egui::WebView::Repo.backends.should be_empty
  end

  it "places an explicit backend every frame at its rect" do
    ctx = Egui::Context.new
    backend = FakeWebviewBackend.new
    rect = nil
    2.times do
      webview_frame(ctx) do
        ctx.window("demo") do |ui|
          rect = ui.webview(backend).rect
        end
      end
    end
    backend.placements.size.should eq(2)
    placed, visible, ppp = backend.placements.last
    placed.should eq(rect.not_nil!)
    visible.should be_true
    # Headless Context default: 1 logical unit = 1 point.
    ppp.should eq(1.0)
  end

  it "resolves the backend through the Repo factory (the driver path)" do
    ctx = Egui::Context.new
    backend = FakeWebviewBackend.new
    Egui::WebView::Repo.backend_factory = ->{ backend.as(Egui::WebView::Backend) }
    webview_frame(ctx) do
      ctx.window("demo") do |ui|
        ui.webview
      end
    end
    backend.placements.size.should eq(1)
    backend.placements.last[1].should be_true
  end

  it "hides a backend whose widget stopped rendering (tab switch)" do
    ctx = Egui::Context.new
    a = FakeWebviewBackend.new
    b = FakeWebviewBackend.new
    # Frame 1: A's widget renders, marking A.
    webview_frame(ctx, time: 1.0) do
      ctx.window("demo") do |ui|
        ui.webview(a)
      end
    end
    # A later frame (past the 0.25s hide threshold): only B renders —
    # A's view must be hidden by the sweep.
    webview_frame(ctx, time: 2.0) do
      ctx.window("demo") do |ui|
        ui.webview(b)
      end
    end
    a.placements.last[1].should be_false
    b.placements.last[1].should be_true
  end

  it "keeps two backends rendered in the same frame visible" do
    ctx = Egui::Context.new
    a = FakeWebviewBackend.new
    b = FakeWebviewBackend.new
    webview_frame(ctx, time: 1.0) do
      ctx.window("a") { |ui| ui.webview(a) }
      ctx.window("b") { |ui| ui.webview(b) }
    end
    a.placements.last[1].should be_true
    b.placements.last[1].should be_true
  end
end
