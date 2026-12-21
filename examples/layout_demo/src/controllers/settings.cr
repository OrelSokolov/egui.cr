# Контроллер страницы main/settings — чистый, как в Rails: имя
# называет страницу, layout — декларация внутри (перекрывает layout=
# разметки; layout nil отключает, базовый класс молчит и страница
# живёт по разметке).
class SettingsController < Egui::AppPageController(LayoutDemoApp)
  layout :menubar
end
