# Синтетический GC-бенчмарк рендер-цикла: gogc vs bdwgc (m2-gc).
#
# Идея: сравнивать сборщик не «вообще», а ОТНОСИТЕЛЬНО скорости
# памяти. RAM_MBPS задаёт синтетическую скорость памяти ПРИЛОЖЕНИЯ:
# governor темпит все операции памяти мутатора (аллокации кадра,
# обход деревьев, мутации) до заданного темпа — скорость можно
# занижать и смотреть, как меняется доля GC. Сборщик работает на
# реальной скорости железа: меряем его паузы/бюджет при данном
# предложенном темпе. Потолок честного сравнения — две линейки:
# B_linear (memcpy, ГБ/с) и B_walk (обход предвыделенного дерева,
# ГБ/с — pointer-chase, им же занят mark). Успех сборщика — кадр
# в бюджете при RAM_MBPS, близком к линейкам, и малый tax:
#   floor_ms = (байты приложения)/RAM_MBPS
#   tax = frame_ms - floor_ms
#
# Кадр: build (ALLOC_MB «дерева кадра», write-трафик payload) →
# walk (обход кадра с touch каждого узла) → mutate (MUT_KB
# young-подвеса в old-лес — write-barrier трафик) → сброс корней
# (mortality: SURVIVE-доля доживает один кадр). LIVE_MB — live-лес,
# построенный ДО горячего цикла (old-поколение; приложением не
# обходится — его ходит только GC, как настоящий retained store).
#
# gogc: конец кадра — Gogc::Scheduler.step(остаток бюджета), каждые
# MAJOR_EVERY кадров idle_major («смена экрана»). bdwgc: работает
# как обычно (сборка на аллокациях). Сборщики сравниваются каждый
# в своём штатном режиме.
#
# STW-паузы: watchdog-нить (spin, порог 100 мкс) — внешний
# мутаторский взгляд, одинаковый для обоих сборщиков. GC-доля CPU:
# bdwgc — GC_get_full_GC_get_full_gc_total_time (мс, performance measurement),
# gogc — сумма длительностей step()/idle_major(), замеренная самим
# бенчем. Плюс внутренние счётчики (gogc: minors/idle_majors/slices
# и перцентили шага из ring-буфера планировщика).
#
# Сборка (CPU-bound — только --release, как wpt_runner):
#   crystal build --release bench/gc_synth_bench.cr \
#     -o bin/benchmarks/gc_synth_bench
# gogc-бинарь — через rake gc:build (обёртка + форк-компилятор).
# Прогон/сравнение: rake gc:bench (свип RAM_MBPS, таблица + JSON).
#
# Параметры (env): MODE(frame|load) RAM_MBPS ALLOC_MB LIVE_MB
# MUT_KB SURVIVE LIVE_WALK FRAMES WARMUP BUDGET_MS DURATION_S
# MAJOR_EVERY NURSERY_MB JSON_OUT.
# bdwgc-кнопки пробрасываются как обычно: GC_INITIAL_HEAP_SIZE,
# GC_MAXIMUM_HEAP_SIZE, GC_MARKERS, GC_FREE_SPACE_DIVISOR.

require "json"
require "deque"

GOGC = {{ flag?(:gogc) }}
GC_NAME = GOGC ? "gogc" : "bdwgc"

def env_f(name, default)
  v = ENV[name]?; v ? v.to_f64 : default
end

def env_i(name, default)
  v = ENV[name]?; v ? v.to_i : default
end

MODE         = ENV["MODE"]? || "frame" # frame | load
RAM_MBPS     = env_f("RAM_MBPS", 1024.0)
ALLOC_MB     = env_f("ALLOC_MB", 4.0)
LIVE_MB      = env_f("LIVE_MB", 64.0)
MUT_KB       = env_f("MUT_KB", 256.0)
SURVIVE      = env_f("SURVIVE", 0.05)
LIVE_WALK    = env_f("LIVE_WALK", 0.0) > 0 # app обходит live-лес (retained repaint)
FRAMES       = env_i("FRAMES", 600)
WARMUP       = env_i("WARMUP", 100)
BUDGET_MS    = env_f("BUDGET_MS", 16.6)
DURATION_S   = env_f("DURATION_S", 10.0) # load mode
MAJOR_EVERY  = env_i("MAJOR_EVERY", 300)  # gogc: idle_major каждые N кадров
JSON_OUT     = ENV["JSON_OUT"]?

# --- workload --------------------------------------------------------------

class Node
  FANOUT = 4

  property payload : StaticArray(UInt8, 64)
  property children = Array(Node).new(0)

  def initialize(seed : Int32 = 0)
    @payload = StaticArray(UInt8, 64).new(0)
    p = @payload.to_unsafe
    64.times { |i| p[i] = ((seed &+ i) & 0xff).to_u8! }
  end
end

# --- governor: RAM_SPEED как параметр --------------------------------------

# Token-бакет по времени: после каждого чанка байт ждём, пока
# накопленные байты/время не сравняются с целевой скоростью.
class Governor
  def initialize(@bps : Float64)
    @start = Time.instant
    @done = 0.0
  end

  def advance(bytes : Int32) : Nil
    @done += bytes
    target_ns = (@done / @bps * 1e9)
    loop do
      elapsed = (Time.instant - @start).total_nanoseconds
      break if elapsed >= target_ns
      left_ms = (target_ns - elapsed) / 1e6
      if left_ms > 2.0
        sleep Time::Span.new(nanoseconds: ((left_ms - 1.0) * 1e6).to_i64)
      else
        while (Time.instant - @start).total_nanoseconds < target_ns
        end
      end
    end
  end
end

# --- watchdog: внешние STW-паузы -------------------------------------------

# Spin-нить без аллокаций: во время stop-the-world её останавливает
# сборщик → дыра между соседними замерами = пауза. Порог отсеивает
# шум планировщика ОС.
class Watchdog
  CAP    = 131_072
  THRESH = 100_000.0 # нс

  @gaps = Slice(Float64).new(CAP)
  @n = 0
  @running = false
  @th : Thread?

  def start
    @running = true
    @n = 0
    @th = Thread.new do
      prev = Time.instant
      while @running
        now = Time.instant
        gap = (now - prev).total_nanoseconds
        if gap >= THRESH && @n < CAP
          @gaps[@n] = gap.to_f64!
          @n += 1
        end
        prev = now
      end
    end
  end

  def stop
    @running = false
    @th.try(&.join)
  end

  def gaps : Array(Float64)
    @gaps[0, @n].to_a.sort
  end
end

def pct(sorted : Array(Float64), q : Float64) : Float64
  return 0.0 if sorted.empty?
  sorted[((sorted.size - 1) * q).round.to_i]
end

T0 = Time.instant

def now_ns : Float64
  (Time.instant - T0).total_nanoseconds
end

# bytes/node калибруется по дельте GC.stats.total_bytes (честный
# учёт всего, что выделяет workload, включая children-массивы).
NODE_BYTES = Atomic(Int32).new(0)

def build_tree(nodes_total : Int32, gov : Governor?) : Node
  root = Node.new
  queue = Array(Node).new(nodes_total // Node::FANOUT + 16)
  queue << root
  made = 1
  chunk = 0
  seed = 0
  qi = 0
  while made < nodes_total && qi < queue.size
    parent = queue[qi]
    qi += 1
    room = {Node::FANOUT, nodes_total - made}.min
    room.times do
      c = Node.new(seed &+ 1)
      seed += 1
      parent.children << c
      queue << c
      made += 1
      chunk += 1
      if gov && chunk >= 64
        gov.advance(chunk * NODE_BYTES.get)
        chunk = 0
      end
    end
  end
  gov.advance(chunk * NODE_BYTES.get) if gov && chunk > 0
  root
end

def walk_tree(root : Node, gov : Governor?) : UInt64
  sum = 0_u64
  stack = Array(Node).new(1024)
  stack << root
  chunk = 0
  while n = stack.pop?
    p = n.payload.to_unsafe
    64.times { |i| sum &+= p[i] }
    n.children.each { |c| stack << c }
    chunk += 1
    if gov && chunk >= 64
      gov.advance(chunk * NODE_BYTES.get)
      chunk = 0
    end
  end
  gov.advance(chunk * NODE_BYTES.get) if gov && chunk > 0
  sum
end

# --- линейки скорости памяти ------------------------------------------------

def ruler_linear_gbps : Float64
  n = 128 * 1024 * 1024
  a = Pointer(UInt8).malloc(n)
  b = Pointer(UInt8).malloc(n)
  a.clear
  b.copy_from(a, n) # прогрев
  best = Float64::INFINITY
  3.times do
    t0 = now_ns
    b.copy_from(a, n)
    dt = now_ns - t0
    best = dt if dt < best
  end
  (2.0 * n) / best # байт/нс = ГБ/с (чтение + запись)
end

def ruler_walk_gbps(roots : Array(Node), total_nodes : Int64) : Float64
  best = Float64::INFINITY
  3.times do
    t0 = now_ns
    roots.each { |r| walk_tree(r, nil) }
    dt = now_ns - t0
    best = dt if dt < best
  end
  (total_nodes * NODE_BYTES.get.to_f64) / best # байт/нс = ГБ/с
end

# --- приложение -------------------------------------------------------------

class App
  getter csum = 0_u64
  getter roots = Array(Node).new(0)

  @leaves = Array(Node).new(0)
  @mut_ring = Deque({Node, Node}).new
  @survivor : Node? = nil
  @live_actual = 0_i64
  @young_nodes = 21
  @mut_cap = 0_i64

  def initialize(live_mb : Float64, mut_kb : Float64)
    live_nodes = (live_mb * 1024 * 1024 / NODE_BYTES.get).to_i
    per_root = live_nodes // 16
    16.times do
      root = build_tree(per_root, nil)
      collect_leaves(root)
      @roots << root
    end
    @live_actual = 16_i64 * per_root
    # young-подвес: 3-уровневое дерево 1+4+16 = 21 узлов (~3 КБ)
    @mut_cap = mut_kb > 0 ? ((mut_kb * 1024) / (@young_nodes * NODE_BYTES.get)).ceil.to_i64 : 0
  end

  def collect_leaves(n : Node)
    if n.children.empty?
      @leaves << n
    else
      n.children.each { |c| collect_leaves(c) }
    end
  end

  # Кадр: build → walk → mutate → сброс корней (mortality). Корень
  # обнуляется ДО возврата: консервативный стек сборщика иначе
  # удержит мёртвое дерево до следующей сборки (floating garbage).
  def frame(alloc_mb : Float64, gov : Governor?) : Nil
    nodes = (alloc_mb * 1024 * 1024 / NODE_BYTES.get).to_i
    root : Node? = build_tree(nodes, gov)
    @csum &+= walk_tree(root.not_nil!, gov)
    if LIVE_WALK
      @roots.each { |r| @csum &+= walk_tree(r, gov) }
    end
    mutate(gov)
    @survivor = rand < SURVIVE ? root : nil
    root = nil
  end

  # Old→young подвес: ring ограничен mut_cap → каждый young-подвес
  # живёт ~кадр и вымывается заменой (барьерный трафик, live ≈ const).
  def mutate(gov : Governor?)
    return if @mut_cap == 0
    while @mut_ring.size >= @mut_cap
      parent, child = @mut_ring.shift
      idx = parent.children.index { |c| c.same?(child) }
      parent.children.delete_at(idx) if idx
    end
    @mut_cap.times do
      parent = @leaves.sample
      young = build_tree(@young_nodes, nil)
      parent.children << young
      @mut_ring.push({parent, young})
      gov.advance(@young_nodes * NODE_BYTES.get) if gov
    end
  end

  def walk_live : Nil
    @roots.each { |r| walk_tree(r, nil) }
  end

  def live_nodes : Int64
    @live_actual
  end
end

# --- метрики bdwgc ----------------------------------------------------------

{% unless flag?(:gogc) %}
  lib LibGCPerf
    fun start = GC_start_performance_measurement : Nil
    fun total_time = GC_get_full_gc_total_time : LibC::ULong
  end

  def gc_time_ms : Float64
    LibGCPerf.total_time.to_f64
  end

  def collections_delta(before : UInt64) : Int64
    (GC.prof_stats.gc_no - before).to_i64
  end
{% end %}

# --- прогон -----------------------------------------------------------------

# Калибровка bytes/node по дельте total_bytes — до всего остального.
cal0 = GC.stats.total_bytes
build_tree(4096, nil)
NODE_BYTES.set({((GC.stats.total_bytes - cal0) / 4096).to_i, 64}.max)

app = App.new(LIVE_MB, MUT_KB)

linear = ruler_linear_gbps
walk = ruler_walk_gbps(app.roots, app.live_nodes)

gogc_cpu = 0_f64   # нс step()+idle_major(), замер бенча (gogc)
gogc_steps = 0_i64

# Контроль: реальная (непасуемая) скорость приложения — governor не
# должен молчать, если железо не тянет RAM_MBPS.
app.walk_live
t0 = now_ns
app.frame(ALLOC_MB, nil)
app.frame(ALLOC_MB, nil)
hw_frame_ms = (now_ns - t0) / 1e6 / 2
app_bytes_per_frame = ((ALLOC_MB + (LIVE_WALK ? LIVE_MB : 0.0)) * 1024 * 1024 +
                       (MUT_KB * 1024)).to_i
floor_ms = app_bytes_per_frame / (RAM_MBPS * 1e6) * 1e3

STDERR.puts "gc_synth: #{GC_NAME} · mode=#{MODE} · RAM=#{RAM_MBPS} MB/s " \
            "· alloc=#{ALLOC_MB} MB/frame · live=#{LIVE_MB} MB · mut=#{MUT_KB} KB"
STDERR.puts "  node=#{NODE_BYTES.get}B live_nodes=#{app.live_nodes} " \
            "· rulers: memcpy #{linear.round(2)} GB/s, walk #{walk.round(2)} GB/s"
STDERR.puts "  hw frame (unpaced) #{hw_frame_ms.round(2)} ms · floor #{floor_ms.round(2)} ms"

# warmup: выводим heap на high-water ДО окна замера
WARMUP.times { app.frame(ALLOC_MB, Governor.new(RAM_MBPS * 4e6)) }

{% if flag?(:gogc) %}
  sched = Gogc::Scheduler.default
  n = ENV["NURSERY_MB"]?
  sched.nursery_bytes = (n.to_f * 1024 * 1024).to_u64 if n
  # GOGC_FIXED_NURSERY=1: замеры с фиксированным порогом (адаптация
  # выключена) — свипы и A/B; по умолчанию контроллер сам сходится
  # под устройство/churn (границы nursery_min/nursery_max).
  sched.adaptive_nursery = false if ENV["GOGC_FIXED_NURSERY"]? == "1"
  iw = ENV["INC_WORK"]?
  sched.incremental_work = iw.to_i if iw
  sched.setup # после long-lived данных, до горячего цикла (контракт)
{% end %}

wd = Watchdog.new
frame_times = Slice(Float64).new(FRAMES)
gc0 = {% if flag?(:gogc) %} 0_i64 {% else %} GC.prof_stats.gc_no {% end %}
{% unless flag?(:gogc) %} LibGCPerf.start {% end %}
wd.start

iterations = 0
t_start = now_ns

if MODE == "load"
  deadline = t_start + DURATION_S * 1e9
  while now_ns < deadline
    app.frame(ALLOC_MB, Governor.new(RAM_MBPS * 1e6))
    {% if flag?(:gogc) %}
      ts = now_ns
      sched.step(2.0)
      gogc_cpu += now_ns - ts
      gogc_steps += 1
      if (iterations + 1) % MAJOR_EVERY == 0
        ti = now_ns
        sched.idle_major
        gogc_cpu += now_ns - ti
      end
    {% end %}
    iterations += 1
  end
else
  FRAMES.times do |i|
    tf = now_ns
    app.frame(ALLOC_MB, Governor.new(RAM_MBPS * 1e6))
    {% if flag?(:gogc) %}
      minors0 = sched.minors
      ts = now_ns
      sched.step({BUDGET_MS - (now_ns - tf) / 1e6, 0.1}.max)
      gogc_cpu += now_ns - ts
      gogc_steps += 1
      # Диагностика фаз минора (GOGC_PHASES=1): раскладка последней
      # сборки — где сидят наши 200 мс (drain кольца / mark от корней /
      # sweep). Тайминги — готовые геттеры gcry, без правки рантайма.
      if ENV["GOGC_PHASES"]? == "1" && sched.minors > minors0
        h = Gcry.default_heap
        ms = ->(ns : UInt64) { (ns.to_f64 / 1e6).round(2) }
        STDERR.printf("minor #%d (%.1f ms): stw_stop %s flush %s clear %s roots %s " \
                      "static %s stacks %s mark %s sweep %s wait %s · wb ring %d " \
                      "comp_bar %s gapped %s nursery_old_scan %s\n",
          sched.minors, (now_ns - ts) / 1e6, ms.call(h.last_phase_stw_stop_ns),
          ms.call(h.last_phase_flush_ns), ms.call(h.last_phase_clear_ns),
          ms.call(h.last_phase_roots_ns), ms.call(h.last_phase_static_ns),
          ms.call(h.last_phase_stacks_ns), ms.call(h.last_phase_mark_ns),
          ms.call(h.last_phase_sweep_ns), ms.call(h.last_phase_post_stw_wait_ns),
          Gcry::WriteBarrier.count, h.gogc_compiler_barrier, h.gogc_wb_gapped,
          h.nursery_old_scan)
      elsif ENV["GOGC_PHASES"]? == "1" && (now_ns - ts) / 1e6 > 1.5
        h = Gcry.default_heap
        ms = ->(ns : UInt64) { (ns.to_f64 / 1e6).round(2) }
        STDERR.printf("step no-minor %.1f ms · inc stop %s mark %s finish %s total %s (in_progress %s)\n",
          (now_ns - ts) / 1e6, ms.call(h.last_inc_stop_ns), ms.call(h.last_inc_mark_ns),
          ms.call(h.last_inc_finish_ns), ms.call(h.last_inc_total_ns),
          h.incremental_in_progress?)
      end
      if (i + 1) % MAJOR_EVERY == 0
        ti = now_ns
        sched.idle_major
        gogc_cpu += now_ns - ti
        if ENV["GOGC_PHASES"]? == "1" && (now_ns - ti) / 1e6 > 1.0
          STDERR.printf("idle_major: %.1f ms (inc_in_progress %s)\n",
            (now_ns - ti) / 1e6, Gcry.default_heap.incremental_in_progress?)
        end
      end
    {% end %}
    frame_times[i] = (now_ns - tf) / 1e6
  end
end

t_end = now_ns
wd.stop

wall_ms = (t_end - t_start) / 1e6
heap_mb = GC.stats.heap_size.to_f64 / 1024 / 1024

ft = frame_times[0, MODE == "load" ? 0 : FRAMES].to_a.sort
gaps = wd.gaps

json = JSON.build do |j|
  j.object do
    j.field "gc", GC_NAME
    j.field "mode", MODE
    j.field "params" do
      j.object do
        j.field "ram_mbps", RAM_MBPS
        j.field "alloc_mb", ALLOC_MB
        j.field "live_mb", LIVE_MB
        j.field "mut_kb", MUT_KB
        j.field "survive", SURVIVE
        j.field "live_walk", LIVE_WALK
        j.field "frames", MODE == "load" ? iterations : FRAMES
        j.field "warmup", WARMUP
        j.field "budget_ms", BUDGET_MS
      end
    end
    j.field "rulers" do
      j.object do
        j.field "linear_gbps", linear.round(3)
        j.field "walk_gbps", walk.round(3)
        j.field "hw_frame_ms", hw_frame_ms.round(3)
        j.field "floor_ms", floor_ms.round(3)
      end
    end
    if MODE == "frame"
      j.field "frames_ms" do
        j.object do
          j.field "p50", pct(ft, 0.50).round(3)
          j.field "p95", pct(ft, 0.95).round(3)
          j.field "p99", pct(ft, 0.99).round(3)
          j.field "max", (ft.last? || 0.0).round(3)
          j.field "over_budget_pct", (ft.count { |x| x > BUDGET_MS }.to_f64 * 100 / FRAMES).round(2)
          j.field "tax_p50_ms", (pct(ft, 0.50) - floor_ms).round(3)
        end
      end
    else
      j.field "load" do
        j.object do
          j.field "offered_alloc_mbps", (ALLOC_MB * iterations / (wall_ms / 1e3)).round(1)
          j.field "iterations", iterations
        end
      end
    end
    j.field "pause_ms" do
      j.object do
        j.field "count", gaps.size
        j.field "p50", (pct(gaps, 0.50) / 1e6).round(3)
        j.field "p95", (pct(gaps, 0.95) / 1e6).round(3)
        j.field "p99", (pct(gaps, 0.99) / 1e6).round(3)
        j.field "max", ((gaps.last? || 0.0) / 1e6).round(3)
      end
    end
    {% if flag?(:gogc) %}
      j.field "gogc" do
        j.object do
          j.field "minors", sched.minors
          j.field "idle_majors", sched.idle_majors
          j.field "inc_slices", sched.inc_slices
          j.field "steps", gogc_steps
          j.field "cpu_ms", (gogc_cpu / 1e6).round(1)
          j.field "cpu_share", (gogc_cpu / 1e6 / wall_ms).round(4)
          j.field "nursery_mb", (sched.nursery_bytes.to_f64 / 1024 / 1024).round(2)
          j.field "nursery_shrinks", sched.nursery_shrinks
          j.field "nursery_grows", sched.nursery_grows
          heap = Gcry.default_heap
          j.field "wb" do
            j.object do
              j.field "hits", Gcry::WriteBarrier.hits
              j.field "young_skips", Gcry::WriteBarrier.young_skips
              j.field "ring", Gcry::WriteBarrier.count
              j.field "cap", Gcry::WriteBarrier::CAP
              j.field "overflowed", Gcry::WriteBarrier.overflowed?
              j.field "gapped", heap.gogc_wb_gapped
              j.field "drain_nursery_misses", heap.gogc_drain_nursery_misses
              j.field "miss_small", heap.gogc_miss_small
              j.field "miss_large", heap.gogc_miss_large
              j.field "young_published", heap.gogc_young_published
              j.field "miss_coll_cur", Gcry::WriteBarrier.miss_coll_cur
              j.field "miss_stale", Gcry::WriteBarrier.miss_stale
              j.field "miss_addr", Gcry::WriteBarrier.miss_addr
              j.field "verify_fail", [heap.gogc_young_verify_fail, heap.gogc_young_verify_addr, heap.gogc_young_verify_ystate, heap.gogc_young_verify_slotval]
              j.field "trusted_minor", heap.gogc_trusted_minor
            end
          end
          sp = sched.step_percentiles
          if sp
            j.field "step_ms" do
              j.object do
                j.field "p50", sp[0].round(3)
                j.field "p95", sp[1].round(3)
                j.field "p99", sp[2].round(3)
                j.field "max", sp[3].round(3)
              end
            end
          end
        end
      end
    {% else %}
      j.field "bdwgc" do
        j.object do
          j.field "collections", collections_delta(gc0)
          j.field "gc_cpu_ms", gc_time_ms.round(1)
          j.field "cpu_share", (gc_time_ms / wall_ms).round(4)
        end
      end
    {% end %}
    j.field "heap_mb", heap_mb.round(1)
    j.field "wall_ms", wall_ms.round(0)
  end
end

if JSON_OUT
  File.write(JSON_OUT.not_nil!, json + "\n")
else
  puts json
end
STDERR.puts "done: wall #{wall_ms.round} ms · heap #{heap_mb.round} MB · " \
            "pauses #{gaps.size} (max #{((gaps.last? || 0.0) / 1e6).round(2)} ms)"
