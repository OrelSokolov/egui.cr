require "../../src/egui"

# BrowserChrome — the browser's two layout-panel tags, exml custom
# elements registered on the app's renderer (the Renderer#on pattern,
# see examples/webview_compare_components/html_tags.cr). The exml
# builtin vocabulary has central/statusbar but no top strip and no
# native-view tag — these two close the gap:
#
#   <toolbar height="40">  → ctx.top_panel (resizable: false), the
#                            children render left-to-right inside
#   <webview id="webview"> → ctx.central_panel + the native webview
#                            widget (the OS composites it above
#                            everything egui draws)
#
# The backend is captured by the handler closures — the app passes
# its Egui::WebView::Native instance at install time.

module BrowserChrome
  def self.install(r : Egui::Exml::Renderer,
                   backend : Egui::WebView::Backend) : Nil
    r.on("toolbar") do |node, ui, ctx, rt, ren|
      height = node.attrs["height"]?.try(&.to_f?) || 40.0
      ctx.top_panel(id: node.attrs["id"]? || "toolbar",
                    height: height, resizable: false) do |panel|
        node.children.each do |child|
          next if child.name == "#text" # межтеговый отступ — не айтем
          ren.render(child, panel, ctx, rt)
        end
      end
    end

    r.on("webview") do |node, ui, ctx, rt, ren|
      # No scroll_area (the builtin <central> default): the native
      # view scrolls the page itself — an egui scroll strip around it
      # would be dead chrome.
      ctx.central_panel(id: node.attrs["id"]? || "webview") do |panel|
        panel.webview(backend)
      end
    end
  end
end
