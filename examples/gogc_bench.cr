# egui-cr demo: gogc_bench — живой стенд сборщика GoGC.
#
# Ворклоад как у accept_bench (~/gogc): live-набор (Msg-модель чата) +
# churn строками в кадре. STW-окна меряются хуком collection_event_hook
# (pre_stop_world → post_start_world): колбэк живёт под GC-локом и НЕ
# аллоцирует — кольцо предвыделено, как StwMeter в accept_bench.
# Кадровый цикл планировщика — врезка sokol.cr (sched.step(0.5) в конце
# каждого кадра, idle_major по долгу): приложение — честный потребитель
# движка, а не синтетический раннер.
#
# Режимы (чекбоксы; применяются при «запустить»):
#   conc-маркер  — G9: мажорный цикл дрейнит фоновый raw-pthread;
#   pacer        — G9-T05: Go-модель одного цикла (миноров нет);
#   без lib-корней — G8-T04: политика Go/cgo (не сканить 414 КБ
#                    статических корней чужих образов; ВНИМАНИЕ:
#                    soundness-политика — C-библиотека, держащая
#                    Crystal-указатель в своей статике, станет UAF).
#
# Контракт gogc: приложение НЕ требует gogc — GC=gogc-сборка обёрткой
# Rakefile (require "gogc" раньше приложения). Сборка:
#   GC=gogc GOGC_CRYSTAL=~/gogc/crystal/bin/crystal \
#     rake build:dev[gogc_bench] && ./bin/apps/gogc_bench_gogc
# (без GC=gogc собирается и показывает баннер + FPS-панель)

require "../src/egui/driver_selector"

# Кольцо STW-окон: колбек под GC-локом — только предвыделенные слайсы.
module StwMeter
  CAP = 8192
  T0 = Time.instant

  @@buf = Slice(Float64).new(CAP) # мс
  @@n = 0
  @@t = 0.0
  @@open = false

  def self.now_ns : Float64
    (Time.instant - T0).total_nanoseconds
  end

  def self.pre_stop : Nil
    @@t = now_ns
    @@open = true
  end

  def self.post_start : Nil
    if @@open && @@n < CAP
      @@buf[@@n] = (now_ns - @@t) / 1_000_000.0
      @@n += 1
    end
    @@open = false
  end

  def self.reset : Nil
    @@n = 0
    @@open = false
  end

  # Новые окна с индекса *from*: {штук, сумма мс} — атрибуция кадру
  # (окна шага планировщика читаются в СЛЕДУЮЩЕМ update).
  def self.since(from : Int32) : {Int32, Float64}
    return {0, 0.0} if @@n <= from
    sum = 0.0
    i = from
    while i < @@n
      sum += @@buf[i]
      i += 1
    end
    {@@n - from, sum}
  end

  def self.n : Int32
    @@n
  end

  def self.stops : Array(Float64)
    @@buf[0, @@n].to_a
  end

  def self.last : Float64
    @@n > 0 ? @@buf[@@n - 1] : 0.0
  end

  @@events = 0
  @@codes = Slice(Int32).new(16)
  @@codes_n = 0

  def self.tick : Nil
    @@events += 1
  end

  def self.note(code : Int32) : Nil
    if @@codes_n < 16
      @@codes[@@codes_n] = code
      @@codes_n += 1
    end
  end

  def self.codes : String
    @@codes[0, @@codes_n].join(",")
  end

  def self.events : Int32
    @@events
  end
end

class Msg
  getter id : Int32
  getter text : String

  def initialize(@id, @text)
  end
end

class GogcBenchApp < Egui::App
  TITLE_SIZE = 24.0
  NUMBER_SIZE = 56.0

  STALL_MS = 50.0          # кадр дольше — фриз
  FRAME_WINDOW = 300       # кадров в скользящем окне
  STATS_EVERY = 15         # пересчёт перцентилей раз в N кадров

  reactive live_mb    = 40.0 # live-набор, МБ
  reactive churn_mbps = 6.0  # churn, МБ/с (0 = выключен)
  reactive want_conc  = true  # G9: конкурентный маркер
  reactive want_pacer = true  # G9-T05: один цикл по pacer'у
  reactive want_no_lib_roots = false # G8-T04: политика Go/cgo

  @live = [] of Msg
  @sink = "" # пожиратель churn (держит последнюю строку живой)

  @armed = false
  @armed_note = "не запущен"
  @last_frame : Time::Span = Time.monotonic
  @last_delta_ms = 0.0
  @deltas = Array(Float64).new(FRAME_WINDOW)
  @stalls = 0
  @worst_stall_ms = 0.0

  # атрибуция кадров (окна прошлого шага читаются в этом update)
  @meter_before = 0
  @frames_with_gc = 0
  @frames = 0
  @frame_stw = Array(Float64).new(FRAME_WINDOW, 0.0)

  # кэш перцентилей (пересчёт раз в STATS_EVERY кадров — сортировка
  # кольца в каждом кадре стоила бы кадр целиком)
  @last_pause_ms = 0.0
  @st = {0.0, 0.0, 0.0, 0.0} # p50, p95, p99, max
  @st_frames = {0.0, 0.0, 0.0}
  @stats_tick = 0

  @last_gc_ms : Float64? = nil

  def initialize
    super
    STDERR.puts "gogc_bench: booted"
    {% if flag?(:gogc) %}
      install_meter
    {% end %}
  end

  def update(ctx : Egui::Context) : Nil
    ctx.request_repaint
    # GOGC_BENCH_AUTOSTART=1 — смоук/CI: ворклоад стартует с первым кадром
    # (те же режимы, что чекбоксы по умолчанию)
    {% if flag?(:gogc) %}
      arm! if !@armed && ENV["GOGC_BENCH_AUTOSTART"]? == "1"
    {% end %}
    now = Time.monotonic
    track_frame(now)
    churn if @armed

    ctx.central_panel(scroll: false) do |ui|
      {% if flag?(:gogc) %}
        render_header(ui, ctx)
        ui.separator
        render_stw(ui)
        ui.separator
        render_heap(ui)
        ui.separator
        render_controls(ui)
      {% else %}
        ui.rich(Egui::RichText.new("gogc_bench").size(TITLE_SIZE))
        ui.label("эта сборка — без gogc (bdwgc): замер STW-окон и "
                 "планировщик доступны только в GC=gogc-сборке")
        ui.label("GC=gogc GOGC_CRYSTAL=~/gogc/crystal/bin/crystal " \
                 "rake build:dev[gogc_bench]")
        ui.separator
        ui.label("FPS: %.1f | кадр: %.1f ms" % [ctx.fps, @last_delta_ms])
        stats = GC.stats
        ui.label("heap (bdwgc): %.1f МБ | сборок: %d" % [
          stats.heap_size / 1_048_576.0, GC.prof_stats.gc_no,
        ])
      {% end %}
    end
  end

  # ------------------------------------------------------------ gogc-панели

  {% if flag?(:gogc) %}
    def render_header(ui, ctx) : Nil
      ui.rich(Egui::RichText.new("GoGC · STW").size(TITLE_SIZE), wrap: false)
      ui.rich(Egui::RichText.new("%.3f" % @last_pause_ms).size(NUMBER_SIZE),
        wrap: false, align: :center)
      ui.label("мс — последняя пауза | FPS: %.1f | кадр: %.1f ms" % [
        ctx.fps, @last_delta_ms,
      ])
      ui.label("худший кадр за %d: %.1f ms | фризов >%.0f ms: %d | %s" % [
        @deltas.size, @deltas.max? || 0.0, STALL_MS, @stalls, @armed_note,
      ])
    end

    def render_stw(ui) : Nil
      p50, p95, p99, mx = @st
      f_avg, f_p99, f_max = @st_frames
      ui.label("окон STW: %d | p50 %.3f | p95 %.3f | p99 %.3f | max %.3f мс" % [
        StwMeter.n, p50, p95, p99, mx,
      ])
      ui.label("STW/кадр: ср %.3f | p99 %.3f | max %.3f мс | кадров с GC: %d/%d" % [
        f_avg, f_p99, f_max, @frames_with_gc, {@frames, 1}.max,
      ])
      verdict = p99 <= 0.3 ? "ДА" : "НЕТ (%.3f)" % p99
      ui.label("КОНТРАКТ p99 ≤ 0.3 мс: %s" % verdict)
    end

    def render_heap(ui) : Nil
      heap = Gcry.default_heap
      sched = Gogc::Scheduler.default
      stats = GC.stats
      ui.label("heap %.1f МБ | live %.1f МБ | с последней сборки %.1f МБ" % [
        stats.heap_size / 1_048_576.0, @live.size * 160.0 / 1_048_576.0,
        stats.bytes_since_gc / 1_048_576.0,
      ])
      ui.label("цикл открыт: %s | миноров %d | слайсов %d" % [
        heap.incremental_in_progress? ? "да" : "нет", sched.minors,
        sched.inc_slices,
      ])
      if heap.gogc_conc_mark?
        ui.label("conc-маркер: батчей %d | парковок %d | финишей %d | dead %s" % [
          heap.conc_batches, heap.conc_park_waits, heap.conc_finishes,
          heap.conc_dead? ? "ДА (фолбэк слайсами)" : "нет",
        ])
      end
    end

    def render_controls(ui) : Nil
      ui.checkbox(want_conc_signal, "conc-маркер (G9, конкурентный цикл)")
      ui.checkbox(want_pacer_signal, "pacer: один цикл, миноров нет (G9-T05)")
      ui.checkbox(want_no_lib_roots_signal,
        "без lib-корней — политика Go/cgo (soundness!)")
      ui.separator
      ui.slider(live_mb_signal, 5.0..200.0, text: "live, МБ")
      ui.slider(churn_mbps_signal, 0.0..50.0, text: "churn, МБ/с")

      if @armed
        if ui.button("стоп").clicked?
          @armed = false
          @armed_note = "остановлен"
        end
      else
        if ui.button("построить live и запустить").clicked?
          arm!
        end
      end
      if ui.button("GC.collect сейчас").clicked?
        t0 = Time.monotonic
        GC.collect
        @last_gc_ms = (Time.monotonic - t0).total_milliseconds
      end
      if @last_gc_ms
        ui.label("принудительный GC: %.1f ms" % @last_gc_ms)
      end
      ui.button("сбросить статистику").clicked? && reset_stats
    end

    # live → старые чанки, барьер/nursery/планировщик, режимы из чекбоксов
    # (ENV-руки GOGC_CONC_MARK/GOGC_PACER перекрываются чекбоксами).
    def arm! : Nil
      @armed = false
      Gcry::Platform.shared_lib_roots = false if want_no_lib_roots

      GC.collect # мусор билдапа — до включения замера
      build_live
      GC.collect # live → старые чанки

      sched = Gogc::Scheduler.default
      heap = Gcry.default_heap
      sched.setup # барьер + nursery + GC.disable (+ ENV-руки, если были)

      heap.gogc_conc_mark = want_conc
      sched.pacer = want_pacer && want_conc
      heap.nursery_threshold = sched.pacer ? UInt64::MAX // 4 : 2_u64 << 20

      GC.collect # init-минор вне замера
      StwMeter.reset
      reset_stats
      @armed = true
      STDERR.puts "gogc_bench: armed #{Time.monotonic.total_seconds.round(1)}s"
      @armed_note = String.build do |s|
        s << "запущен: " << (want_conc ? "conc" : "слайсы")
        s << (sched.pacer ? " + pacer" : "")
        s << (want_no_lib_roots ? " + без lib-корней" : "")
      end
    end

    def install_meter : Nil
      Gcry.default_heap.collection_event_hook = ->(ev : Gcry::Heap::CollectionEvent) do
        StwMeter.tick
        StwMeter.note(ev.value)
        if ev.value == 7 # PreStopWorld
          StwMeter.pre_stop
        elsif ev.value == 9 # PostStartWorld
          StwMeter.post_start
        end
      end
    end
  {% end %}

  # ------------------------------------------------------------ workload

  def churn : Nil
    burst = (churn_mbps * 1_048_576.0 * 16.6 / 1000.0 / 96).to_i
    return if burst <= 0
    chunk = "q" * 64
    i = 0
    while i < burst
      @sink = "churn-#{i}-#{chunk}"
      i += 1
    end
  end

  def build_live : Nil
    @live.clear
    n = (live_mb * 1_048_576 / 160).to_i
    base = "x" * 96
    i = 0
    while i < n
      @live << Msg.new(i.to_i32, "m#{i % 1000}-#{base}")
      i += 1
    end
  end

  # ------------------------------------------------------------ frame stats

  def track_frame(now : Time::Span) : Nil
    @last_delta_ms = (now - @last_frame).total_milliseconds
    @last_frame = now
    return if @last_delta_ms < 0.0 || @last_delta_ms > 5000.0 # пауза — не статистика

    @deltas << @last_delta_ms
    @deltas.shift if @deltas.size > FRAME_WINDOW
    if @last_delta_ms >= STALL_MS
      @stalls += 1
      @worst_stall_ms = {@worst_stall_ms, @last_delta_ms}.max
    end

    {% if flag?(:gogc) %}
      # окна STW, закрытые с прошлого update (шаг планировщика — в конце
      # прошлого кадра): атрибуция со сдвигом на один кадр
      cnt, sum = StwMeter.since(@meter_before)
      @meter_before = StwMeter.n
      @frame_stw << sum
      @frame_stw.shift if @frame_stw.size > FRAME_WINDOW
      if cnt > 0
        @frames_with_gc += 1
        @last_pause_ms = StwMeter.last
      end
    {% end %}

    @frames += 1
    @stats_tick += 1
    recompute_stats if (@stats_tick % STATS_EVERY).zero?
  end

  def recompute_stats : Nil
    {% if flag?(:gogc) %}
      stops = StwMeter.stops
      @st = {pct(stops, 0.5), pct(stops, 0.95), pct(stops, 0.99), pct(stops, 1.0)}
      @st_frames = {
        @frame_stw.sum / {@frame_stw.size, 1}.max,
        pct(@frame_stw, 0.99),
        @frame_stw.max? || 0.0,
      }
      # раз в ~1 с — строка диагностики в stderr (смоук-тест/CI видит,
      # что замер жив: окна, перцентили, heap)
      if @stats_tick % 60 == 0
        p50, p95, p99, mx = @st
        heap = Gcry.default_heap
        sched = Gogc::Scheduler.default
        STDERR.puts "gogc_bench: frames=%d stw=%d p99=%.3f heap=%.1fMB " \
                    "since_gc=%.1fMB thr=%.1fMB inc=%s ring=%d ev=%d col=%d id=%d" % [
          @frames, stops.size, p99, GC.stats.heap_size / 1_048_576.0,
          heap.bytes_since_gc / 1_048_576.0, heap.gc_threshold / 1_048_576.0,
          heap.incremental_in_progress? ? "yes" : "no",
          Gcry::WriteBarrier.count, StwMeter.events, heap.collections, heap.object_id,
        ]
      end
    {% end %}
  end

  def reset_stats : Nil
    @meter_before = StwMeter.n
    @deltas.clear
    @frame_stw.clear
    @frames_with_gc = 0
    @frames = 0
    @stalls = 0
    @worst_stall_ms = 0.0
    @last_pause_ms = 0.0
    @st = {0.0, 0.0, 0.0, 0.0}
    @st_frames = {0.0, 0.0, 0.0}
    @stats_tick = 0
    {% if flag?(:gogc) %}
      Gogc::Scheduler.default.reset_stats
    {% end %}
  end

  def pct(arr, q) : Float64
    return 0.0 if arr.empty?
    s = arr.sort
    i = ((s.size - 1) * q).round.to_i
    s[i]
  end
end

Egui.run(GogcBenchApp.new, title: "gogc_bench — GoGC STW-стенд",
  inspector: :hidden)
