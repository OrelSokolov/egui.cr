# Alloc harness (plans/m2-gc.tasks.md >M2-T1<): B/frame стационарного
# кадра, порезанный по фазам — дельты GC.stats.total_bytes вокруг
# begin_frame / update / end_frame. Headless — та же форма, что у
# Egui::Bench.run (bench/lucide_bench.cr), но фазы замеряются порознь.
#
#   crystal build bench/alloc_bench.cr -o bin/benchmarks/alloc_bench \
#     --link-flags "-L$(pwd)/lib" && ./bin/benchmarks/alloc_bench
#
# Реальный шрифт-стек обязателен (как в lucide_bench): headless-
# monospace сделал бы measure() бесплатным и измерил бы другую
# программу. Сценарии — по разрезу m2-gc: пол empty, окно+заголовок,
# hello-lite (окно с лейблами/кнопкой/collapsing — тот же состав, что
# в замере 30–32 KiB/frame, без диалогов и телеметрии).
#
# Каждый сценарий: warmup (прогрев кэшей/атласов до high-water), затем
# N кадров под счётчиком; сборки за окно — по дельте GC.prof_stats.gc_no.

require "../src/egui"
require "../src/egui/driver/crystalfonts"

class EmptyApp < Egui::App
  def update(ctx : Egui::Context) : Nil
    ctx.central_panel { |_ui| }
  end
end

class WindowApp < Egui::App
  def update(ctx : Egui::Context) : Nil
    ctx.window("bench", Egui::Pos2.new(40.0, 40.0), width: 360.0) do |ui|
      ui.heading("Hello World!")
    end
  end
end

class HelloApp < Egui::App
  @count = 0

  def update(ctx : Egui::Context) : Nil
    ctx.window("Hello bench", Egui::Pos2.new(40.0, 40.0), width: 360.0) do |ui|
      ui.heading("Hello World!")
      ui.label("static line one")
      ui.label("static line two")
      ui.button("Click me")
      ui.label("Clicked #{@count} times")
      Egui::CollapsingHeader.new("Demo", default_open: true).show(ui) do |body|
        body.label("body line")
      end
    end
  end
end

SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(390.0, 844.0))
EVENTS = [] of Egui::Event

private def phase_bytes : Int64
  GC.stats.total_bytes.to_i64!
end

# Прогрев + N кадров под счётчиком. Возвращает Σ байт по фазам
# (begin / update / end) и число сборок за окно.
private def measure(app : Egui::App, frames : Int32, warmup : Int32)
  app.ctx.textures = Egui::Bench::GraphicalTextureRegistry.new
  time = 0.0
  warm = {0_i64, 0_i64, 0_i64}
  collections = 0
  # Как прод-драйвер (m2-gc): постоянный RawInput + постоянный массив
  # событий — new-на-кадр в замер не попадает, харнесс меряет движок.
  raw = Egui::RawInput.new(SCREEN, EVENTS, 0.0)
  (warmup + frames).times do |i|
    counting = i >= warmup
    gc_no0 = GC.prof_stats.gc_no
    b0 = phase_bytes

    time += 1.0 / 60.0
    raw.time = time

    app.ctx.begin_frame(raw)
    b1 = phase_bytes
    app.update(app.ctx)
    b2 = phase_bytes
    app.ctx.end_frame
    b3 = phase_bytes

    if counting
      warm = {warm[0] + (b1 - b0), warm[1] + (b2 - b1), warm[2] + (b3 - b2)}
      collections += (GC.prof_stats.gc_no - gc_no0).to_i32
    end
  end
  {warm, collections}
end

# Реальный шрифт-стек — как Sokol#on_init (см. lucide_bench).
paths = Egui::SystemPorts::Fonts.search_paths
font = Egui::Driver::CrystalFonts.from_system(paths)
abort "fonts: NONE — настоящий стек обязателен, замер был бы враньём" unless font

frames = (ENV["ALLOC_FRAMES"]? || "200").to_i
warmup = (ENV["ALLOC_WARMUP"]? || "30").to_i
puts "alloc bench: #{frames} frames after #{warmup} warmup · fonts #{font.class.name}"

private def run_scenario(name : String, frames : Int32, warmup : Int32,
                         &factory : -> Egui::App)
  warm, cols = measure(factory.call, frames, warmup)
  kb = ->(b : Int64) { "%.1f" % (b.to_f64 / 1024.0 / frames) }
  puts "%-8s: total %s KiB/frame · begin %s · update %s · end %s · gc %d" %
       {name, kb.call(warm.sum), kb.call(warm[0]), kb.call(warm[1]),
        kb.call(warm[2]), cols}
end

run_scenario("empty", frames, warmup) { EmptyApp.new.as(Egui::App) }
run_scenario("window", frames, warmup) { WindowApp.new.as(Egui::App) }
run_scenario("hello", frames, warmup) { HelloApp.new.as(Egui::App) }
