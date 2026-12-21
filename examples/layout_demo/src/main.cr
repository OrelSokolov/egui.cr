# layout_demo — точка входа: только require'ы и Egui.run.
# Запуск: cd examples/layout_demo && octo run
# (или octo build → bin/layout_demo).
require "egui/driver_selector"
require "./app"

Egui.run(LayoutDemoApp.new, title: "octo — layouts (yield)",
  inspector: :hidden)
