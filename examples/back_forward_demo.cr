# Back/forward navigation demo — plans/todo/back_forward_events.md.
#
# A routed page chain (root + page1..page4). Click Next/Prev, the jump
# buttons and the modal — but the interesting part is the PLATFORM
# input the router translates into stack moves:
#   mouse side buttons   X1 = back, X2 = forward
#   keyboard             Alt+← / Alt+→ (Cmd/Ctrl+←/→ too)
#   touch screens        pan from the left edge = back,
#                        from the right edge = forward
# The modal is NOT part of the history: back dismisses it, forward
# does nothing while it is open, and navigating to a page closes it.

require "../src/egui/driver_selector"

class BackForwardApp < Egui::App
  PAGES = (1..4).map { |i| "page#{i}" }

  def update(ctx : Egui::Context) : Nil
    router = ctx.router

    ctx.routes do |r|
      r.page "main/root" do |ui|
        ui.heading("Back / Forward")
        ui.label("Жмякай кнопки и ходи по страницам. Навигация — журнал " \
                 "последних 10 переходов, как в браузере: back/forward ходят " \
                 "по нему, новый переход срезает forward-записи и " \
                 "дописывается в конец.")
        ui.separator
        ui.label("Ввод платформы (роутер ловит сам):")
        ui.label("  • мышь: боковые кнопки X1 = назад, X2 = вперёд")
        ui.label("  • тачпад: свайп двумя пальцами влево = назад, вправо = вперёд")
        ui.label("  • клавиатура: Alt+← / Alt+→ (Cmd/Ctrl тоже)")
        ui.label("  • тач: пан от края, отпускание за 30% ширины экрана — " \
                 "назад (левый край) / вперёд (правый)")
        ui.label("Модалка не попадает в историю: back её закрывает.")
        ui.separator
        if ui.button("Start → page1").clicked?
          redirect_to router, "main/page1"
        end
      end

      PAGES.each_with_index do |page, i|
        r.page "main/#{page}" do |ui|
          render_numbered(ctx, ui, i + 1)
        end
      end

      r.modal "main/confirm", title: "Модалка — вне истории",
        buttons: ["Закрыть"],
        on_button: ->(_label : String) { ctx.router.back } do |ui|
        ui.label("Эта модалка не оставляет записей в истории:")
        ui.label("back (X1 / Alt+← / край) просто закрывает её,")
        ui.label("forward, пока она открыта, — no-op.")
        ui.label("Клик по затемнению тоже закрывает — как обычно.")
      end
    end
  end

  private def render_numbered(ctx : Egui::Context, ui : Egui::Ui,
                              index : Int32) : Nil
    router = ctx.router
    next_page = index < PAGES.size ? PAGES[index] : "page1"

    ui.heading("Page #{index}")
    ui.label("route: main/page#{index}")
    ui.separator

    ui.horizontal do |h|
      if h.button("← Prev (history back)").clicked?
        router.back
      end
      if h.button("Next → #{next_page}").clicked?
        # Динамический адрес — осознанный обход таблицы переходов
        # (redirect_to требует литерал; здесь будет один runtime-warn).
        router.route_to("main/#{next_page}")
      end
      if h.button("Модалка").clicked?
        redirect_to router, "main/confirm"
      end
    end

    ui.separator
    ui.label("Прыжки:")
    ui.horizontal do |h|
      PAGES.each_with_index do |page, i|
        if h.button(page).clicked?
          # Динамический адрес — обход таблицы (как выше, runtime-warn).
          router.route_to("main/#{page}")
        end
      end
      if h.button("root").clicked?
        redirect_to router, "main/root"
      end
    end

    ui.separator
    if ui.button("Back ‹").clicked?
      router.back
    end
    if ui.button("› Forward").clicked?
      router.forward
    end

    ui.separator
    ui.label("current: #{router.current}   " \
             "back: #{router.can_back? ? "доступен" : "—"}   " \
             "forward: #{router.can_forward? ? "доступен" : "—"}   " \
             "журнал: #{Egui::NavHistory.pos + 1}/#{Egui::NavHistory.journal.size}")
  end
end

Egui.run(BackForwardApp.new, title: "egui.cr — back/forward",
  inspector: :hidden)
