# The pages inspector: a sidebar listing every page the app's router
# registered (Router#page_ids — the immediate-mode registry of the last
# routed frame) as a "main" window tree. Clicking a row navigates there
# (Router#navigate — modal targets open as overlays), so every page of
# the app can be browsed and switched to straight from the running app,
# without rebuilding it into a different state.
#
# Invoked through the «Inspect Pages» row the element inspector
# appends at the bottom of the widget context menu (next to its
# «Inspect …» picks — see Inspector#render_menu_tail / the standalone
# pick menu). Starts hidden; the panel appearance, layer and window
# resize arithmetic are the shared BaseInspector behavior.
#
# No router / no declared pages: the panel says so — an empty tree is
# information too ("this app never calls ctx.routes").

module Egui
  class PagesInspector < BaseInspector
    # The right-dock column: the tree rows plus the panel padding and
    # scrollbar strip the auto-scroll reserves.
    PANEL_W = 220.0
    # The bottom-dock strip height.
    PANEL_H = 300.0
    # Header geometry: the ✕ cell, right-pinned like the element
    # inspector's close button.
    CLOSE_W = 26.0
    CLOSE_H = 26.0

    def initialize(ctx : Context)
      super(ctx)
      # Hidden until invoked — unlike the element inspector there is
      # no F12 default; the context-menu row is the way in.
      @open = false
    end

    def panel_key : String
      "pages_inspector"
    end

    def panel_width : Float64
      PANEL_W
    end

    def panel_height : Float64
      PANEL_H
    end

    # The header row: the panel title with the registered page count,
    # the ✕ pinned to the right edge.
    def render_header(ui : Ui) : Nil
      ui.horizontal do |row|
        row.label("Pages")
        if (r = @ctx.router?) && !r.page_ids.empty?
          row.label("(#{r.page_ids.size})")
        end
        s = row.style.spacing.item_spacing.x
        gap = {row.available_width - CLOSE_W - s, 0.0}.max
        row.allocate_space(Vec2.new(gap, 0.0))
        if row.add_sized(Vec2.new(CLOSE_W, CLOSE_H),
             Button.new("", id: "pages_inspector_close")
               .icon(Icon.from_file(:lucide, :x,
                 tint: row.style.visuals.text_color))).clicked?
          self.open = false
        end
      end
    end

    # The body: one tree per window name (one window — "main" — today),
    # one leaf per registered page, the current route selected. The
    # registry groups by the WINDOW part of `window/page` ids so a
    # future multi-window app grows the tree, not this code. The tree
    # runs in the :immediate mode — a wheel/arrow step lands on a page
    # and activates it right away (no confirm ring).
    def render_body(ui : Ui) : Nil
      router = @ctx.router?
      pages = router.try(&.page_ids) || [] of String
      if pages.empty?
        ui.label("No pages — the app declared no ctx.routes this frame.")
        return
      end
      current = router.not_nil!.current.page_id
      fg = ui.style.visuals.text_color
      ui.tree_view("pages", scroll_mode: :immediate) do |tree|
        pages.map { |pid| pid.split('/', 2) }.group_by(&.[0]).each do |win, parts|
          tree.node(win, default_open: true,
            icon: Icon.from_file(:lucide, :folder, tint: fg),
            icon_open: Icon.from_file(:lucide, :folder_open, tint: fg)) do |sub|
            parts.map { |p| p[1]? || "" }.sort.uniq.each do |page|
              sub.leaf(page, selected: "#{win}/#{page}" == current,
                icon: Icon.from_file(:lucide, :file, tint: fg)) do
                router.not_nil!.route_to("#{win}/#{page}", internal: true)
              end
            end
          end
        end
      end
    end
  end
end
