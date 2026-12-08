# egui-cr demo: GC vs FPS — «GC_AND_FPS_counter».
#
# Раз в `период` секунд аллокатор создаёт байтовый чанк размером
# `размер` МБ (по умолчанию 10), трогает каждую страницу (иначе
# резидентность — и стоимость сборки — откладывается до первого GC),
# и либо сразу отпускает его в мусор (кольцо на 1 чанк — GC работа
# каждый тик), либо держит живым (кольцо на 16 — heap растёт, GC
# маркирует больше живого).
#
# Сверху — счётчик FPS (EMA движка) рядом с сырым временем кадра:
# любой кадр дольше 50 ms попадает в счётчик «фризов». Вопрос примера:
# создаёт ли такой темп аллокаций фризы, и сколько длятся.
#
#   rake build:dev[gc_and_fps_counter] && ./bin/apps/gc_and_fps_counter

require "../src/egui/driver_selector"

class GcAndFpsCounterApp < Egui::App
  TITLE_SIZE = 24.0
  NUMBER_SIZE = 72.0

  FRAME_WINDOW  = 300   # кадров в скользящем окне «худшего кадра»
  STALL_MS      = 50.0  # кадр дольше — фриз
  RETAIN_CHUNKS = 16    # размер кольца при «держать живыми»

  reactive enabled  = true  # аллокатор включён
  reactive retain   = false # держать чанки живыми
  reactive chunk_mb = 10.0  # размер чанка, МБ
  reactive period_s = 1.0   # раз в сколько секунд создавать чанк

  @live : Array(Bytes) = [] of Bytes

  @last_frame : Time::Span = Time::Span.zero
  @last_alloc : Time::Span = Time::Span.zero
  @last_delta_ms = 0.0
  @deltas = Array(Float64).new(FRAME_WINDOW)

  @chunks = 0
  @total_bytes = 0_u64
  @last_alloc_ms = 0.0
  @last_gc_ms : Float64? = nil
  @gc_no_start : UInt64 = 0

  @stalls = 0
  @last_stall_ms = 0.0
  @worst_stall_ms = 0.0

  def initialize
    super
    @last_frame = Time.monotonic
    @last_alloc = @last_frame
    @gc_no_start = GC.prof_stats.gc_no
  end

  def update(ctx : Egui::Context) : Nil
    ctx.request_repaint

    now = Time.monotonic
    track_frame(now)
    maybe_alloc(now)

    ctx.central_panel(scroll: false) do |ui|
      ui.rich(Egui::RichText.new("FPS").size(TITLE_SIZE),
        wrap: false, align: :center)
      ui.rich(Egui::RichText.new("%.1f" % ctx.fps).size(NUMBER_SIZE),
        wrap: false, align: :center)

      ui.separator
      ui.label("кадр: %.1f ms | худший за %d кадров: %.1f ms | фризов >%.0f ms: %d" % [
        @last_delta_ms, @deltas.size, worst_frame_ms, STALL_MS, @stalls,
      ])
      ui.label("последний фриз: %s | худший фриз: %s" % [
        @last_stall_ms > 0.0 ? "%.1f ms" % @last_stall_ms : "—",
        @worst_stall_ms > 0.0 ? "%.1f ms" % @worst_stall_ms : "—",
      ])

      ui.separator
      stats = GC.stats
      prof = GC.prof_stats
      ui.label("heap: %.1f МБ | с последней сборки: %.1f МБ | сборок: %d (+%d)" % [
        mb(stats.heap_size), mb(stats.bytes_since_gc),
        prof.gc_no, prof.gc_no - @gc_no_start,
      ])
      ui.label("чанков создано: %d (%.1f МБ всего) | живых: %d | последний чанк за %.1f ms" % [
        @chunks, mb(@total_bytes), @live.size, @last_alloc_ms,
      ])
      ui.label("следующий чанк через: %.1f s | %s" % [
        next_alloc_in(now),
        @last_gc_ms ? "принудительный GC: %.1f ms" % @last_gc_ms : "принудительный GC: ещё не вызывался",
      ])

      ui.separator
      ui.checkbox(enabled_signal, "аллоцировать")
      ui.checkbox(retain_signal, "держать живыми (кольцо на #{RETAIN_CHUNKS} чанков)")
      ui.slider(chunk_mb_signal, 1.0..64.0, text: "размер чанка, МБ")
      ui.slider(period_s_signal, 0.1..5.0, text: "период, с")

      if ui.button("GC.collect сейчас").clicked?
        t0 = Time.monotonic
        GC.collect
        @last_gc_ms = (Time.monotonic - t0).total_milliseconds
      end
      ui.button("сбросить счётчики фризов").clicked? && reset_stalls
    end
  end

  private def track_frame(now : Time::Span) : Nil
    @last_delta_ms = (now - @last_frame).total_milliseconds
    @last_frame = now
    return if @last_delta_ms < 0.0 || @last_delta_ms > 5000.0 # пауза — не статистика

    @deltas << @last_delta_ms
    @deltas.shift if @deltas.size > FRAME_WINDOW

    if @last_delta_ms >= STALL_MS
      @stalls += 1
      @last_stall_ms = @last_delta_ms
      @worst_stall_ms = {@worst_stall_ms, @last_delta_ms}.max
    end
  end

  private def reset_stalls : Nil
    @deltas.clear
    @stalls = 0
    @last_stall_ms = 0.0
    @worst_stall_ms = 0.0
  end

  private def worst_frame_ms : Float64
    @deltas.max? || 0.0
  end

  private def next_alloc_in(now : Time::Span) : Float64
    (period_s - (now - @last_alloc).total_seconds).clamp(0.0, period_s)
  end

  private def maybe_alloc(now : Time::Span) : Nil
    return unless enabled
    return unless (now - @last_alloc).total_seconds >= period_s
    @last_alloc = now

    bytes = chunk_mb.to_i * 1_048_576
    return if bytes <= 0

    t0 = Time.monotonic
    chunk = Bytes.new(bytes)
    i = 0
    while i < bytes # трогаем каждую страницу
      chunk[i] = (i % 251).to_u8
      i += 4096
    end
    @last_alloc_ms = (Time.monotonic - t0).total_milliseconds

    @live << chunk
    cap = retain ? RETAIN_CHUNKS : 1
    while @live.size > cap
      @live.shift
    end

    @chunks += 1
    @total_bytes += bytes
  end

  private def mb(bytes : UInt64) : Float64
    bytes / 1_048_576.0
  end
end

Egui.run(GcAndFpsCounterApp.new, title: "egui-cr — GC/FPS counter",
  inspector: :hidden)
