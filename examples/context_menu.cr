# Context menu demo: ONE code path, TWO platform gestures.
#
# The same `.context_menu` attachment serves desktop and touch: on
# desktop the menu opens on a secondary (right) mouse press at the
# pointer; on a touch screen the framework synthesizes the long-press
# into the same trigger (Memory#long_press_fired? — the touch-hold
# fires once per press, the release click is suppressed). The demo
# code never branches on platform — only this explanation label does,
# via Context#pointer_coarse? (a finger has been seen).
#
# Run from the repo root: crystal run examples/context_menu.cr
#   rake build:dev[context_menu]            desktop binary (bin/apps/)
#   rake run:android:context_menu           Android device/emulator
#   rake run:ios:context_menu               iOS simulator

require "../src/egui/driver_selector"

class ContextMenuDemo < Egui::App
  @last = "nothing yet"

  def update(ctx : Egui::Context) : Nil
    ctx.central_panel do |ui|
      ui.heading("Context menu")
      # The hint follows the active pointer (coarse = a finger was
      # seen); the menu code below is identical on every platform.
      ui.label(ctx.pointer_coarse? ?
        "Press and HOLD the button — the menu opens on long-press." :
        "Right-click the button — the menu opens at the pointer.")

      # The button, centered in the remaining space: skip half the
      # leftover height, then shift the cursor to the horizontal center
      # of the button's natural width (top_down keeps cursor.y).
      btn_h = ui.style.spacing.interact_size.y
      ui.allocate_space(Egui::Vec2.new(
        0.0, {(ui.available_height - btn_h) / 2.0, 0.0}.max))
      label = "Click on me"
      text_w = ui.fonts.measure(label, ui.style.font_size).x
      pad = ui.style.spacing.button_padding
      btn_w = {text_w + pad.x * 2.0, 160.0}.max
      left = ui.cursor.x
      ui.cursor = Egui::Pos2.new(
        left + (ui.available_width - btn_w) / 2.0, ui.cursor.y)
      # Same attachment everywhere: desktop right-click / touch
      # long-press — the framework picks the gesture.
      ui.button(label)
        .context_menu do |menu|
          menu.menu_item("Option 1") { @last = "Option 1" }
          menu.menu_item("Option 2") { @last = "Option 2" }
          menu.menu_item("Option 3") { @last = "Option 3" }
        end
      ui.cursor = Egui::Pos2.new(left, ui.cursor.y)

      ui.label("last fired: #{@last}")
    end
  end
end

Egui.run(ContextMenuDemo.new, title: "egui.cr — context menu",
  inspector: :hidden)
