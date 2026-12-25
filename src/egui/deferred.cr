# Egui::Deferred — единый движковый контракт «тяжёлая работа вне
# кадра, приём — следующим кадром». Паттерн, который до этого
# воплощался руками дважды (ImageLoader для пикселей плиток,
# examples/video/loader.cr для видеосессий): запрос на кадре никогда
# не блокирует — подготовка живёт на изолированных контекстах,
# результат возвращается на границе кадра. Контракт:
#
#   * submit(request) — на кадре, неблокирующе; суперседирует всё
#     полётное (seq: новый запрос сбрасывает старый, устаревший
#     результат выбрасывается на любой стадии);
#   * подготовка (prepare-хук) — на СВОЁМ изолированном контексте на
#     запрос (OS-тред со своим планировщиком: IO- и GC-безопасно;
#     голый Thread.new в Crystal не может в IO —
#     Thread#execution_context nil). Подготовка, застрявшая в
#     нативном вызове навсегда, изолирована: её контекст протекает
#     сам по себе, следующий запрос идёт мимо;
#   * готовность будит петлю (Context#request_repaint —
#     потокобезопасный дверной звонок) — результат принимается
#     СЛЕДУЮЩИМ кадром;
#   * poll — на кадре: finish-хук дорабатывает результат (GPU-половина
#     — реестр текстур/пакеты шима принадлежат кадровому потоку),
#     poll возвращает его; устаревшее уходит в discard-хук;
#   * cancel — сбросить запрос и непринятый результат (уход со
#     страницы): полётная подготовка выбросит себя по seq.
#
# Res — «сессия»: владение ресурсами (fd, буферы, decoder) несёт
# результат, discard-хук — путь освобождения для непринятых.
# Исключение в prepare не убивает контекст запроса (молчаливая
# смерть воркера = сервис молчит навсегда) — залогируется, результата
# не будет; подготовка, которой нужна семантика «упавшей сессии»
# (страница ошибки), ловит свои исключения сама и возвращает
# нерабочий Res.

module Egui
  class Deferred(Req, Res)
    def initialize(ctx : Context, @prepare : Proc(Req, Res),
                   @finish : Proc(Res, Res)? = nil,
                   @discard : Proc(Res, Nil)? = nil,
                   @log : Proc(String, Nil)? = nil,
                   name : String = "egui-deferred")
      @ctx = ctx
      @name = name
    end

    @mx = Thread::Mutex.new
    @seq = 0_i64
    @inbox : Tuple(Res, Int64)? = nil

    # Запрос: неблокирующе, супередирует полётное
    def submit(req : Req) : Nil
      my = @mx.synchronize do
        @seq += 1
        @seq
      end
      Fiber::ExecutionContext::Isolated.new(@name) do
        run(req, my)
      end
    end

    # Приём на кадре: finish дорабатывает (GPU-половина), результат —
    # наружу. nil — ничего не прилетело или устарело (выброшено)
    def poll : Res?
      slot = @mx.synchronize { @inbox }
      return nil unless slot
      @mx.synchronize { @inbox = nil }
      res, seq = slot
      if @mx.synchronize { @seq } != seq
        @discard.try &.call(res)
        return nil
      end
      if (f = @finish)
        f.call(res)
      else
        res
      end
    end

    # Сброс: запрос и непринятый результат никому не нужны (уход со
    # страницы). Полётная подготовка выбросит себя по seq
    def cancel : Nil
      slot = @mx.synchronize do
        @seq += 1
        inbox = @inbox
        @inbox = nil
        inbox
      end
      if slot
        @discard.try &.call(slot[0])
      end
    end

    private def run(req : Req, my : Int64) : Nil
      begin
        res = @prepare.call(req)
      rescue ex
        @log.try &.call("deferred: prepare EX #{ex.class}: " \
                        "#{ex.message.inspect}")
        return
      end
      if @mx.synchronize { @seq != my }
        @log.try &.call("deferred: discard (superseded)")
        @discard.try &.call(res)
        return
      end
      @mx.synchronize { @inbox = {res, my} }
      # будим петлю: результат приземлится следующим кадром
      @ctx.request_repaint
    end
  end
end
