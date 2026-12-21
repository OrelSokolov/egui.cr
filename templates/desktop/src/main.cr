# Desktop app template (octo create --target desktop).
#
# The entry point ONLY: requires + Egui.run. The app class lives in
# src/app.cr, the UI in app/pages/*.exml — the Rails-shaped structure
# every octo application uses.

require "egui/driver_selector"
require "./app"

Egui.run(TemplateApp.new, title: "__TITLE__",
  width: 1024, height: 700, inspector: :hidden)
