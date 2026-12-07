# empty.cr — пустое окно: ни текста, ни виджетов, ни обхода контента.
# Эталон пола фреймворка: всё, что дороже этого кадра, — работа
# конкретного приложения/виджетов, а не движка.
# Запуск: rake build:dev[empty] && ./bin/apps/empty

{% unless env("EGUI_EMBEDDED") %}require "../src/egui/driver_selector"{% end %}

class EmptyApp < Egui::App
  def update(ctx : Egui::Context) : Nil
    # ничего — пустой central_panel без единого виджета
    ctx.central_panel do |ui|
    end
  end
end

Egui.run(EmptyApp.new, title: "empty", width: 390, height: 844,
  inspector: :hidden)
