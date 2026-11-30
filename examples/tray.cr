# System tray demo — the SystemPorts::Tray port on every platform
# where a backend wires it (macOS: NSStatusItem; Windows:
# Shell_NotifyIconW; Linux: opt-in `require "egui/driver/tray_linux"`).
#
# The tray icon is created from update (the GUI thread); every click
# on the icon opens the menu, and item activations arrive between
# frames through take_clicks (on Windows the menu runs on the tray's
# own message-loop thread — same shape as the Linux GTK thread).
#
# The FRAMEWORK owns the default tail: Hide/Show app + separator +
# Quit. It is installed by Tray.create, always stays LAST in the
# menu, retitles itself with the live window state and its clicks are
# handled internally — the app never sees those ids in take_clicks.
# Here only the localization is set (default_titles) plus the app's
# own items: a checkable, a separator, a submenu (parent added
# BEFORE its children) and a dynamically re-titled item.
#
# Close-to-tray: while the tray icon is live the window's CLOSE
# BUTTON hides the window instead of quitting (Tray.hide_on_close,
# default on) — the process, this counter and every piece of state
# survive. The built-in "Показать приложение" (or a dock/taskbar
# click) brings it back; the built-in "Выход" is the real exit.
# VisibilityChanged fires on every transition — watch the label.

require "../src/egui/driver_selector"

# Linux's tray surface is opt-in (macOS/Windows are wired by sokol).
{% if flag?(:linux) && !flag?(:android) %}
  require "../src/egui/driver/tray_linux"
{% end %}

class TrayApp < Egui::App
  ID_TOGGLE  = 2
  ID_SEP     = 3
  ID_SUBMENU = 10
  ID_SUB_A   = 11
  ID_SUB_B   = 12
  ID_RENAME  = 20

  @created = false
  @last = "пока пусто"
  @toggled = true
  @rename_count = 0

  def update(ctx : Egui::Context) : Nil
    unless @created
      @created = true
      tray = Egui::SystemPorts::Tray
      if tray.supported?
        # Localize the built-in Hide/Show/Quit tail (optional —
        # English "Hide app"/"Show app"/"Quit" by default).
        tray.default_titles(hide: "Скрыть приложение",
          show: "Показать приложение", quit: "Выход")

        bytes = File.read("#{__DIR__}/../assets/icon.png").to_slice
        tray.create(Egui::SystemPorts::Tray::IconSource.png(bytes),
          tooltip: "egui-cr tray demo")

        # The app's own items — the framework keeps them ABOVE the
        # default tail whatever order they arrive in.
        tray.add_item(ID_TOGGLE, "Тумблер", checkable: true, checked: @toggled)
        tray.add_separator(ID_SEP)
        tray.add_item(ID_SUBMENU, "Подменю →")
        tray.add_item(ID_SUB_A, "Внутри A", parent_id: ID_SUBMENU)
        tray.add_item(ID_SUB_B, "Внутри B", parent_id: ID_SUBMENU)
        tray.add_item(ID_RENAME, "Переименуй меня")
      end
    end

    # System events: close-to-tray and the built-in toggle both fire
    # VisibilityChanged — the label tracks them; the Hide/Show item
    # retitles itself, no app code involved.
    Egui::SystemPorts::Events.take.each do |event|
      if event.is_a?(Egui::SystemPorts::Events::VisibilityChanged)
        @last = event.hidden ? "окно спрятано в трей" : "окно вернулось"
      end
    end

    # Drain the app's own menu activations (the built-in ids never
    # appear here — the framework handled them already).
    Egui::SystemPorts::Tray.take_clicks.each do |id|
      case id
      when ID_TOGGLE  then @toggled = !@toggled
      when ID_SUB_A   then @last = "клик: подменю A"
      when ID_SUB_B   then @last = "клик: подменю B"
      when ID_RENAME
        @rename_count += 1
        @last = "клик: переименован (#{@rename_count})"
        # Mutating the model re-renders the menu on its next open.
        Egui::SystemPorts::Tray.add_item(ID_RENAME,
          "Переименуй меня ×#{@rename_count}")
      end
    end

    ctx.window("Tray", Egui::Pos2.new(40.0, 40.0), width: 420.0) do |ui|
      if Egui::SystemPorts::Tray.supported?
        ui.heading("Системный трей")
        ui.label("иконка в трее — клик открывает меню")
        ui.label("встроенное меню: Скрыть/Показать + Выход (фреймворк)")
        ui.label("закрытие окна прячет его в трей (не выходит)")
        ui.separator
        ui.label("последнее действие: #{@last}")
        ui.label("тумблер из меню: #{@toggled ? "вкл" : "выкл"}")
      else
        ui.heading("Трей не поддержан на этой платформе")
        ui.label("(headless/no-op порт: supported? = false)")
      end
    end
  end
end

Egui.run(TrayApp.new, title: "egui-cr — tray", inspector: :hidden)
