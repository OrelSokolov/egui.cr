# Pages Inspector demo — routed app + `Egui.run(…, inspector: :on)`.
#
# Right-click any widget → «Inspect Pages» (внизу меню, рядом с
# «Inspect …») открывает сайдбар со списком зарегистрированных
# страниц: дерево main → root/settings/about, текущая выделена, клик
# по строке навигирует. Панель наследует поведение абстрактного
# инспектора (BaseInspector): док-панель на собственном слое,
# подгонка размера окна.

require "../src/egui/driver_selector"

class PagesInspectorDemoApp < Egui::App
  @speed = 0.4

  def update(ctx : Egui::Context) : Nil
    ctx.routes do |r|
      r.page "main/root" do |ui|
        ui.heading("Pages inspector demo")
        ui.label("Правый клик → «Inspect Pages» — сайдбар со списком страниц.")
        ui.separator
        if ui.button("Настройки", id: "go_settings").clicked?
          ctx.router.navigate("main/settings")
        end
      end
      r.page "main/settings", title: "Settings" do |ui|
        ui.heading("Settings")
        ui.slider(@speed, 0.0..2.0, "Скорость") { |v| @speed = v }
        if ui.button("Назад", id: "back").clicked?
          ctx.router.back
        end
      end
      r.page "main/about", title: "About" do |ui|
        ui.heading("About")
        ui.label("egui.cr — pages inspector demo")
        if ui.button("Назад", id: "back").clicked?
          ctx.router.back
        end
      end
    end
  end
end

Egui.run(PagesInspectorDemoApp.new,
  title: "egui-cr — pages inspector demo", inspector: :on)
