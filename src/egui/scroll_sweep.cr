# Свип скроллбара на выходе приложения — проверка «полоса не мигает»:
# EGUI_SCROLL_SWEEP=1 (шаг EGUI_SCROLL_SWEEP_STEP=<px>, 10 по
# умолчанию). На выходе каждый зарегистрированный ScrollArea
# прогоняется по оффсетам 0..max с шагом; на каждом кадре фиксируется
# факт отрисовки полосы (track+thumb — см. ScrollArea#bar_seen).
# Отчёт .<program>_scroll: построчно o=<px> bar=0|1 и FLAG-строки —
# 10px-диапазоны, где полоса не отрисовалась. Для скроллируемого
# контента полоса обязана быть на КАЖДОМ оффсете: любой пропуск —
# флаг.
#
# Кадры свипа — чистый кристалловский конвейер (begin_frame → update →
# end_frame, без бэкенда — как Egui::Bench.run), band-таблицы
# проходят через него же: свип ловит мигание и band-пути.
#
# Установлен в Egui::Driver::Sokol#run рядом с --logfps.

module Egui
  module ScrollSweep
    @@step = 10.0

    def self.install(app : Egui::App) : Nil
      return unless ENV["EGUI_SCROLL_SWEEP"]?.try { |v| v != "0" }
      @@step = ENV["EGUI_SCROLL_SWEEP_STEP"]?.try(&.to_f?) || 10.0
      ScrollArea.sweep_arm!
      program = File.basename(PROGRAM_NAME)
      at_exit { run(app, program) }
    end

    private def self.run(app : Egui::App, program : String) : Nil
      ids = ScrollArea.sweep_ids
      return if ids.empty?
      ctx = app.ctx
      screen = ctx.input.screen_rect
      time = ctx.input.time
      path = ".#{program}_scroll"
      File.open(path, "w") do |io|
        io << "# .#{program}_scroll — свип скроллбара, шаг #{@@step}px\n"
        ids.each do |id|
          content = ScrollArea.content_size(ctx, id)
          viewport = ScrollArea.viewport_size(ctx, id)
          # Вертикальный диапазон: content.y − viewport.y (max_offset —
          # горизонтальный c.x − v.x).
          max = content && viewport ? {content.y - viewport.y, 0.0}.max : 0.0
          io << "# id=#{id} content=#{content.try(&.y.round(1))} " \
               "viewport=#{viewport.try(&.y.round(1))} max=#{max.round(1)}\n"
          if max <= 0.0
            io << "# контент вмещается — полоса не ожидается\n"
            next
          end
          missing = [] of Float64
          o = 0.0
          while o <= max + @@step
            ScrollArea.begin_sweep_frame
            ctx.memory.data.set_vec2(id, Egui::Vec2.new(0.0, o))
            ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, time))
            app.update(ctx)
            ctx.end_frame
            time += 1.0 / 60.0
            seen = ScrollArea.bar_seen.includes?(id)
            io << "o=#{o.round(1)} bar=#{seen ? 1 : 0}\n"
            missing << o unless seen
            o += @@step
          end
          # FLAG: 10px-диапазоны, где полоса не отрисовалась
          unless missing.empty?
            io << "# FLAG: полоса не отрисовалась на #{missing.size} " \
                 "оффсетах:\n"
            missing.each do |mo|
              io << "#   FLAG o=#{mo.round(1)} " \
                    "(диапазон #{mo.round(1)}..#{(mo + @@step).round(1)})\n"
            end
          else
            io << "# FLAG: нет — полоса отрисована на всех оффсетах\n"
          end
        end
      end
      STDERR.puts "scroll sweep: #{path}"
    end
  end
end
