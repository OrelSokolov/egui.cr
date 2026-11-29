# Phone app template (octo create --target phone) — the mobile
# scaffold: the app IS the screen (edge-to-edge central_panel, no
# window chrome), an app bar on top, a scrolling tab body, bottom
# navigation. Builds and runs on desktop, Android and iOS as-is.
#
# Layout contract (see examples/mobile_gallery.cr for the full widget
# tour): central_panel(scroll: false) keeps the scaffold pinned — only
# the tab body scrolls; the bottom-nav slot is cut out of the body
# height BEFORE the scroll_area (available_height still reaches the
# screen bottom).
#
# Icon glyphs are the framework's built-in set (Icons::NAMES: check,
# close, left/right/up/down, plus/minus, copy, paste, trash, download,
# bluetooth, wifi, monitor); BottomNav holds 3–5 items.

require "egui/driver_selector"

class TemplateApp < Egui::App
  @tab = 0
  @checked = false
  @snack : String? = nil
  @snack_shown_at = -1.0_f64
  @nav_items = [
    Egui::BottomNav::Item.new(:check, "Home"),
    Egui::BottomNav::Item.new(:copy, "Notes"),
    Egui::BottomNav::Item.new(:monitor, "Settings"),
  ]

  def update(ctx : Egui::Context) : Nil
    ctx.central_panel(scroll: false) do |ui|
      # Top app bar (+ one action on the right).
      ui.app_bar("__TITLE__") do |bar|
        bar.action(:monitor) { @tab = 2 }
      end

      # The only scrolling part, between the fixed bars.
      nav_h = 80.0 # BottomNav ROOT height default
      body_h = {ui.available_height - nav_h, 1.0}.max
      ui.scroll_area(max_height: body_h) do
        case @tab
        when 0 then home_tab(ui, ctx)
        when 1 then notes_tab(ui)
        else        settings_tab(ui)
        end
      end

      ui.bottom_nav(@nav_items, @tab, id: "nav") { |i| @tab = i }

      # Toast pinned above the nav bar; auto-hides after 2s.
      if (text = @snack)
        ui.snackbar("toast", text, true, lift: 88.0) { @snack = nil }
      end
    end
  end

  private def home_tab(ui : Egui::Ui, ctx : Egui::Context) : Nil
    if @snack && (t = @snack_shown_at) >= 0.0 && ctx.input.time - t > 2.0
      @snack = nil
    end
    ui.card(id: "welcome") do |c|
      c.heading("Hello from octo!")
      c.label("A phone app: app bar + tabs + bottom nav.")
    end
    ui.separator
    ui.card(id: "row_card") do |c|
      c.list_tile("Show a toast", leading_icon: :wifi, id: "row_toast") do |row|
        row.switch(@checked, id: "sw") do |v|
          @checked = v
          @snack = v ? "Switched on" : "Switched off"
          @snack_shown_at = ctx.input.time
        end
      end
    end
  end

  private def notes_tab(ui : Egui::Ui) : Nil
    ui.card(id: "notes") do |c|
      c.heading("Notes")
      c.label("Empty for now — this is a template.")
    end
  end

  private def settings_tab(ui : Egui::Ui) : Nil
    ui.card(id: "about") do |c|
      c.heading("Settings")
      c.list_tile("Nothing here yet", leading_icon: :copy, id: "row_empty")
    end
  end
end

Egui.run(TemplateApp.new, title: "__TITLE__",
  width: 402, height: 874, inspector: :hidden)
