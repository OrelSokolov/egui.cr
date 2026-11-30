# egui-cr webview compare — the rendering-comparison demo: the same
# page twice, once through egui.cr's own declarative stack (exml
# markup + ecss styles — assets/webview_compare.exml/.ecss, HTML
# syntax collapsed onto exml by the custom tag vocabulary in
# webview_compare_components/html_tags.cr) and once through a real
# WKWebView (the opt-in driver "egui/driver/webview").
#
# The right half is the native browser view: fully interactive (type
# in the URL bar, click links, scroll the page) — the OS composites
# it above everything egui draws (the widget's z-order contract).
# The left half is the A/B oracle twin: markup and styles hot-reload
# (edit the .exml/.ecss and watch the egui side change live).
#
# Tool: [◀][▶][⭮] URL-field [Go]  — navigate anywhere.
# Status: page title + load progress while a navigation is in flight.

require "../src/egui/driver_selector"
require "../src/egui/driver/webview"
require "./webview_compare_components/html_tags"

# Real variant faces (repo-bundled Noto Sans, SemiBold = weight >= 600):
# the engine never EMULATES a weight — an ecss `font_weight: 700`
# routes through ctx.bold_fonts, which without an installed bold face
# silently renders the base cut. Without this line the demo's h1/card
# titles would look regular next to WebKit's real bold.
Egui::Driver::Sokol.install_bundled_fonts

# The WebKit half's document: the same body as
# assets/webview_compare.exml + the CSS twin of
# assets/webview_compare.ecss (engine spellings on the left, real CSS
# on the right — classes match). Keep the two in sync by hand.
DEMO_HTML = <<-HTML
  <!DOCTYPE html>
  <html>
  <head>
  <meta charset="utf-8">
  <style>
    body { font: 16px -apple-system, system-ui, sans-serif;
           margin: 0; padding: 24px; background: #fafafa; color: #222; }
    h1 { font-size: 28px; margin: 0 0 8px; }
    p.sub { color: #666; margin: 0 0 20px; }
    .cards { display: flex; gap: 12px; }
    .card { flex: 1; padding: 14px; border-radius: 10px;
            box-shadow: 0 1px 3px rgba(0,0,0,.15); background: #fff; }
    .card h3 { margin: 0 0 6px; font-size: 15px; }
    .card p { margin: 0; font-size: 13px; color: #555; }
    h3.c-blue   { color: #3584e4; }
    h3.c-green  { color: #33d17a; }
    h3.c-orange { color: #ff7800; }
    ul { margin: 20px 0 0; padding-left: 22px; }
    li { margin: 4px 0; }
  </style>
  </head>
  <body>
    <h1>egui.cr vs WebKit</h1>
    <p class="sub">The same document, two renderers — the A/B pair.</p>
    <div class="cards">
      <div class="card"><h3 class="c-blue">egui.cr</h3>
        <p>exml markup + ecss styles, flex layout — no browser, one process.</p></div>
      <div class="card"><h3 class="c-green">WKWebView</h3>
        <p>The system WebKit: the other half of the window is a real child view.</p></div>
      <div class="card"><h3 class="c-orange">You</h3>
        <p>Compare them: shadows, radii, spacing, type — and interact with both.</p></div>
    </div>
    <ul>
      <li>Drag the panel divider to rebalance the halves.</li>
      <li>Point the URL field anywhere and hit Go.</li>
      <li>Click into the page — it is a live, focusable browser.</li>
    </ul>
  </body>
  </html>
HTML

class WebViewCompareApp < Egui::App
  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @rt = Egui::Exml::Runtime.new
  @ecss : Egui::Ecss::Session? = nil
  @backend : Egui::WebView::Backend
  @url_field = "demo page"
  @loaded_demo = false

  def self.asset_path(name : String) : String
    root = File.dirname(__DIR__) # examples/ → корень проекта
    path = File.join(root, "assets", name)
    raise "assets/#{name} not found" unless File.exists?(path)
    path
  end

  def initialize
    super # App#initialize owns the Context
    @exml = Egui::Exml::Document.load(self.class.asset_path("webview_compare.exml"))
    HtmlTags.install(@renderer)
    # Created at app construction — the WKWebView itself attaches
    # lazily on the first frame (the shim's contract).
    @backend = Egui::WebView::Native.new
  end

  def update(ctx : Egui::Context) : Nil
    unless @ecss
      # Light theme — the demo document is a light-background page.
      ctx.theme = Egui::Theme.light
      @ecss = Egui::Ecss::Session.new(ctx,
        self.class.asset_path("webview_compare.ecss"))
    end

    # Routed (main/root): --headless --shots can raster the egui half
    # for verification without a window; the webview half needs the
    # real run (the native view does not exist headless).
    ctx.routes do |r|
      r.page "main/root" do
      toolbar(ctx)
        status(ctx)

        # Left half: the egui.cr twin — the exml page's children,
        # rendered into the panel through the HTML tag vocabulary.
        # Width: half the window — the halves start 50/50 (the drag
        # grip still rebalances them, and a dragged size persists).
        ctx.side_panel(:left, id: "egui_side",
                       width: ctx.available_rect.width / 2.0) do |ui|
          @exml.reload_if_changed
          # CSS body { padding: 24px }: the exml page renders inside a
          # padded block (the `margin:` ARGUMENT insets like padding —
          # see Ui#box). No style_class: the top-level tags keep their
          # own scope pairing ("h1.label", "p.label").
          ui.box(margin: Egui::Vec2.new(24.0, 24.0)) do |page|
            @exml.pages.first?.try &.children.each do |node|
              @renderer.render(node, page, ctx, @rt)
            end
          end
          # Load the demo document into the browser half once — after
          # the first frame so the lazy window attach has happened.
          unless @loaded_demo
            @backend.load_html(DEMO_HTML)
            @loaded_demo = true
          end
        end

        # Right half: the real browser.
        ctx.central_panel(id: "webview") do |ui|
          ui.webview(@backend)
        end
      end
    end
  end

  private def toolbar(ctx : Egui::Context) : Nil
    ctx.top_panel(id: "toolbar", height: 40.0, resizable: false) do |ui|
      if ui.button("◀").clicked?
        @backend.go_back
      end
      if ui.button("▶").clicked?
        @backend.go_forward
      end
      # ⭮ (U+2B6E): the classic reload glyphs ⟳/↻ are absent from the
      # bundled Noto faces; this one exists in NotoSansSymbols2.
      if ui.button("⭮").clicked?
        @backend.reload
      end
      ui.text_edit_singleline(@url_field, hint: "https://…") do |text|
        @url_field = text
      end
      if ui.button("Go").clicked? ||
         ui.ctx.input.consume_key(Egui::KeyCode::Enter)
        go
      end
    end
  end

  private def go : Nil
    url = @url_field.strip
    return if url.empty?
    if url.includes?("://") || url.starts_with?("about:")
      @backend.load_url(url)
    else
      @backend.load_url("https://#{url}")
    end
  end

  private def status(ctx : Egui::Context) : Nil
    ctx.bottom_panel(id: "status", height: 26.0, resizable: false) do |ui|
      if @backend.loading?
        ui.progress_bar(@backend.progress)
        ui.label("loading…")
      else
        ui.label(@backend.title || "—")
      end
    end
  end
end

Egui.run(WebViewCompareApp.new,
  title: "egui.cr — webview compare", width: 1280, height: 800)
