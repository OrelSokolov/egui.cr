# «Живые числа» без мусора в стационарном кадре (plans/m2-gc.tasks.md
# >M2-T4a): счётчики FPS/GC/аллокаций — лейблы, чей текст меняется
# каждый кадр. Новая строка каждый кадр = промах layout-кэша →
# перешейпинг + новая galley, плюс сами строки — основной мусор живого
# окна. LiveText вычисляет блок не чаще раза в `interval`; между
# обновлениями возвращается ТА ЖЕ строка — label с ней бьёт и в
# paint-кэш, и в layout-кэш, кадр без аллокаций.
#
# Блок хранится в объекте (замыкание создаётся один раз, в
# initialize), а не материализуется на каждый кадр вызовом.
#
#   @fps = Egui::LiveText.new(0.25) { "FPS: #{"%.1f" % ctx.fps}" }
#   ...
#   ui.label(@fps.text(ctx))

module Egui
  class LiveText
    def initialize(interval : Float64 = 0.25, &block : Context -> String)
      @interval = {interval, 0.05}.max
      @block = block
      @next_at = -1.0
      @text = ""
    end

    # Текущая строка: между обновлениями — та же (кэш-хиты), по
    # истечении интервала — перевычисление блока.
    def text(ctx : Context) : String
      now = ctx.input.time
      if now >= @next_at
        @text = @block.call(ctx)
        @next_at = now + @interval
        # Следующее обновление должно случиться: разбудить idle-цикл
        # (on-demand repaint иначе заморозит счётчик на неопределённый
        # срок — кадр не придёт, обновление не наступит).
        ctx.request_repaint
      end
      @text
    end
  end
end
