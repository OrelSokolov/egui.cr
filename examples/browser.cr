# egui-cr browser — a minimal but real web browser on the opt-in
# WKWebView driver ("egui/driver/webview", macOS for now — see the
# driver's header for the Windows/Linux plan).
#
# The chrome is EXML: assets/browser.exml (hot-reloaded on external
# edits), rendered through the store/action pattern (the notepad-exml
# frame): the app publishes the backend's state snapshot into named
# slots every frame and registers the actions the markup fires.
# The two layout panels the exml vocabulary has no builtin tag for
# are custom elements: <toolbar>/<webview> (browser_components/
# chrome.cr).
#
# Behavior: back/forward/reload/home, a URL bar that doubles as a
# search field (bare domain → https://, anything else → DuckDuckGo),
# ⏎ in the bar navigates (hotkey="enter"), load progress, the page
# title in the status bar, and the current URL synced back into the
# bar after in-page navigations — but never while the bar has focus
# (the renderer ref "url_field" carries the frame's Response).

require "../src/egui/driver_selector"
require "../src/egui/driver/webview"
require "./browser_components/chrome"

# Real variant faces (repo-bundled Noto Sans, SemiBold = weight >= 600):
# without this the toolbar buttons would render the base cut next to
# WebKit's real bold page content.
Egui::Driver::Sokol.install_bundled_fonts

# The start page (Home): local HTML, no network. base_url nil —
# relative links would not resolve, so the tiles use absolute URLs.
START_HTML = <<-HTML
  <!DOCTYPE html>
  <html>
  <head>
  <meta charset="utf-8">
  <style>
    body { font: 16px -apple-system, system-ui, sans-serif;
           margin: 0; padding: 48px 24px; background: #fafafa; color: #222;
           text-align: center; }
    h1 { font-size: 26px; margin: 0 0 4px; }
    p.sub { color: #666; margin: 0 0 32px; }
    .tiles { display: flex; flex-wrap: wrap; gap: 12px;
             max-width: 560px; margin: 0 auto; }
    a.tile { flex: 1 1 160px; display: block; padding: 16px 12px;
             text-decoration: none; color: #222; border-radius: 10px;
             background: #fff; box-shadow: 0 1px 3px rgba(0,0,0,.15);
             font-size: 14px; }
    a.tile:hover { box-shadow: 0 2px 8px rgba(0,0,0,.25); }
    a.tile b { display: block; font-size: 16px; margin-bottom: 4px; }
  </style>
  </head>
  <body>
    <h1>egui.cr browser</h1>
    <p class="sub">a WKWebView in a native egui.cr window</p>
    <div class="tiles">
      <a class="tile" href="https://example.com"><b>example</b>the classic</a>
      <a class="tile" href="https://news.ycombinator.com"><b>Hacker News</b>orange site</a>
      <a class="tile" href="https://en.wikipedia.org"><b>Wikipedia</b>the encyclopedia</a>
      <a class="tile" href="https://crystal-lang.org"><b>Crystal</b>the language</a>
      <a class="tile" href="https://developer.apple.com"><b>Apple dev</b>docs</a>
      <a class="tile" href="https://github.com"><b>GitHub</b>code hosting</a>
    </div>
  </body>
  </html>
HTML

class BrowserApp < Egui::App
  # The parsed markup document (hot-reloaded on external edits).
  @exml : Egui::Exml::Document
  # One renderer across frames — the "url_field" ref (the input's
  # Response) is what the URL sync checks for focus.
  @renderer = Egui::Exml::Renderer.new
  # The store + action registry the markup binds to.
  @rt = Egui::Exml::Runtime.new

  @backend : Egui::WebView::Native
  @loaded_start = false
  @synced_url = ""
  @themed = false

  # Locate the markup: EGUI_EXML=env override, then the repo checkout
  # (__DIR__/../assets), then the working directory — in that order.
  def self.exml_path : String
    candidates = [
      ENV["EGUI_EXML"]?,
      File.join(__DIR__, "..", "assets", "browser.exml"),
      File.join("assets", "browser.exml"),
    ].compact
    candidates.each do |c|
      return c if File.file?(c)
    end
    candidates.last # Document.load reports the missing file itself
  end

  # Vocabulary lint: the document's elements/attrs against the widget
  # vocabulary, plus this app's custom elements. Silent when clean;
  # issues land in the console with document paths (startup + every
  # hot reload).
  private def lint_exml : Nil
    Egui::Exml.validate(@exml,
      known_custom: %w(toolbar webview))
      .each { |i| STDERR.puts "exml: #{i}" }
  end

  def initialize
    super # App#initialize owns the Context
    @exml = Egui::Exml::Document.load(self.class.exml_path)
    lint_exml
    # The WKWebView attaches lazily on the first frame (the shim's
    # contract) — creating the backend here is fine.
    @backend = Egui::WebView::Native.new
    BrowserChrome.install(@renderer, @backend)
    register_actions
  end

  # The markup's named actions → backend calls. The "go" action is
  # fired by the Go button AND by hotkey="enter" on the URL input.
  private def register_actions : Nil
    a = @rt.actions
    a["back"]    = ->{ @backend.go_back if @backend.can_back? }
    a["forward"] = ->{ @backend.go_forward if @backend.can_forward? }
    a["reload"]  = ->{ @backend.reload }
    a["home"]    = ->{ @backend.load_html(START_HTML) }
    a["go"]      = ->{ go }
  end

  def update(ctx : Egui::Context) : Nil
    unless @themed
      # Light theme — most pages are light-background.
      ctx.theme = Egui::Theme.light
      @themed = true
    end

    # Hot reload the markup on external edits (stat-on-frame, the
    # ECSS session pattern). Surviving widget paths keep their state.
    if @exml.reload_if_changed
      lint_exml
    end

    # Publish the backend's state snapshot to the store — the markup's
    # only view of the world (written every frame; the KVO-fed wake
    # repaints on load-finished so the status bar follows the page).
    sync_store

    # The whole interface: the document's pages registered with the
    # router, the current route's markup tree rendered.
    @renderer.render_routes(ctx, @exml, @rt)

    # Load the start page once — after the first frame so the lazy
    # window attach (the webview widget's first place()) has happened.
    unless @loaded_start
      @backend.load_html(START_HTML)
      @loaded_start = true
    end
  end

  # Backend state → store slots. Names are the markup's binding
  # vocabulary: url (two-way — the input writes it, the sync below
  # writes it), loading, load_progress, status.
  private def sync_store : Nil
    s = @rt.strings
    b = @rt.bools
    b["loading"] = @backend.loading?
    @rt.floats["load_progress"] = @backend.progress
    if @backend.loading?
      s["status"] = "loading…"
    else
      # about:blank is what load_html reports as its URL — show the
      # friendlier spelling for the start page instead.
      url = @backend.url
      s["status"] = if url == "about:blank"
        @backend.title || "egui start page"
      else
        @backend.title || url || "—"
      end
    end

    # Sync the bar with the page: only when the field is unfocused
    # (never clobber typing — the renderer ref carries its Response)
    # and the URL actually changed (a link click, a redirect,
    # back/forward). The input picks the slot up on the next frame.
    if !@renderer.ref("url_field").try(&.has_focus?) &&
       (page_url = @backend.url) && !page_url.empty? &&
       page_url != @synced_url
      s["url"] = page_url
      @synced_url = page_url
    end
  end

  # Address or search: an explicit scheme goes as-is, a bare
  # domain-looking string gets https://, anything else is a search
  # query (DuckDuckGo — plain HTML-friendly, no JS wall).
  private def go : Nil
    url = @rt.string("url").strip
    return if url.empty?
    if url.includes?("://") || url.starts_with?("about:")
      @backend.load_url(url)
    elsif url.includes?(".") && !url.includes?(" ")
      @backend.load_url("https://#{url}")
    else
      @backend.load_url(
        "https://duckduckgo.com/?q=#{URI.encode_www_form(url)}")
    end
    @backend.focus
  end
end

Egui.run(BrowserApp.new,
  title: "egui.cr — browser", width: 1200, height: 800)
