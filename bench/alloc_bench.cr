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
require "../src/egui/driver/sokol"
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

# HUD-кадр (m2-gc: «сам худ добавляет мусора» — hello без HUD чист, с
# HUD churn измерим): EmptyApp + включённый FrameBench, show() в том же
# месте прод-петли (после update, до end_frame). Фазы показывают, что
# именно в HUD-кадре мусорит — раньше таблица строк/сортов, теперь
# видно остаток.
class HudApp < Egui::App
  def update(ctx : Egui::Context) : Nil
    ctx.central_panel { |_ui| }
  end
end

# hello-real (m2-gc): 1:1 с examples/hello.cr — routes/page + window
# + bottom_panel + LiveText-телеметрия. Харьковский «hello» (без
# routes) даёт 3.2 KiB — реальное приложение показывает ~140 KiB в
# update: изоляция виновника (страницы? панели? LiveText?).
class HelloRealApp < Egui::App
  @count = 0
  @fps_text : Egui::LiveText
  @gc_text : Egui::LiveText
  @gc_prev = GC.stats
  @gc_collections = 0

  def initialize
    super
    @fps_text = Egui::LiveText.new(0.25) do |ctx|
      "FPS: #{"%.1f" % ctx.fps}  (frame #{(ctx.input.dt * 1000).round(1)} ms)"
    end
    @gc_text = Egui::LiveText.new(0.25) do |ctx|
      st = GC.stats
      alloc = st.total_bytes - @gc_prev.total_bytes
      @gc_collections += 1 if st.bytes_since_gc < @gc_prev.bytes_since_gc
      @gc_prev = st
      "GC: #{@gc_collections} collections, #{"%.1f" % (alloc / 1024.0)} KiB/frame"
    end
  end

  def update(ctx : Egui::Context) : Nil
    ctx.routes do |r|
      r.page "root/root" do
        ctx.window("Hello egui-cr", Egui::Pos2.new(40.0, 40.0), width: 360.0) do |ui|
          ui.heading("Hello World!")
          ui.label("opened: —")
          Egui::CollapsingHeader.new("Demo", default_open: true).show(ui) do |body|
            body.label("Clicked #{@count} times")
          end
        end
        ctx.bottom_panel("fps") do |ui|
          ui.label(@fps_text.text(ctx))
          ui.label(@gc_text.text(ctx))
        end
      end
    end
  end
end

# Chat-флинг (m2-gc M2-T10, «alloc 300 КБ/кадр» из HUD на телефоне):
# живой ChatApp на NoHeapStore, окно прокручивается на 600 px каждый
# кадр — тот же поток контента, что при флинге: новые записи входят в
# видимую полку (layout-промахи + ре-рендер лейблов). Смещение пишется
# прямо в память скролла (id LOG_SCROLL) — без машинерии ввода, меряет
# именно рендер-путь. Прокрутка ВНИЗ от нуля: контент гарантированно
# свежий всё окно (600·200 = 120k px < высота лога).
require "../examples/apps/chat100k/src/chat_components/chat_app"

class ScrollChatApp < ChatApp
  def seed_log(entries : Int32) : Nil
    entries.times do |i|
      role = case i % 7
             when 0 then :user
             when 1 then :assistant
             when 2 then :tool_run
             when 3 then :tool_result
             when 4 then :think
             else        :ci
             end
      append(role,
        "Прокрутка лога ##{i}: добавь поле поиска в таблицу и почини валидацию формы")
    end
  end

  # px/кадр: 600 — экстремальный флинг (~10 экранов/с), 40 — реальный
  # (~2 экрана/с). ALLOC_FLY=40 отвечает на вопрос: churn
  # контент-зависимый (промахи только у новых записей) или
  # позиционный (каждый кадр ре-рендер всего видимого).
  FLY = (ENV["ALLOC_FLY"]? || "600").to_f64

  def update(ctx : Egui::Context) : Nil
    @fly += FLY
    ctx.memory.data.set_vec2(LOG_SCROLL, Egui::Vec2.new(0.0, @fly))
    super(ctx)
  end

  @fly = 0.0
end

SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(390.0, 844.0))
EVENTS = [] of Egui::Event

private def phase_bytes : Int64
  GC.stats.total_bytes.to_i64!
end

# Прогрев + N кадров под счётчиком. Возвращает Σ байт по фазам
# (begin / update / end) и число сборок за окно. `hud` — режим
# «кадр с HUD» (m2-gc: «сам худ добавляет мусора»): фазы обёрнуты в
# FrameBench.span, между update и end_frame зовётся FrameBench.show,
# после end — frame_done — ровно как в прод-петле (sokol.cr:3630+).
FB = Egui::Driver::Sokol::FrameBench

# gogc (GC=gogc-сборка, m3-recovery T03): контракт планировщика в
# headless-прогоне — setup после long-lived данных (лог чата
# засеян ДО measure), step(остаток бюджета) в конце кадра,
# idle_major раз в 300 кадров («смена экрана»). bdwgc-сборка:
# функции пустые, код того же бенча неизменен.
{% if flag?(:gogc) %}
  GOGC_SCHED = Gogc::Scheduler.default

  private def gogc_setup : Nil
    GOGC_SCHED.setup
  end

  private def gogc_tick(i : Int32) : Nil
    GOGC_SCHED.step(2.0)
    if (i + 1) % 300 == 0
      GOGC_SCHED.idle_major
    end
  end
{% else %}
  private def gogc_setup : Nil
  end

  private def gogc_tick(i : Int32) : Nil
  end
{% end %}

private def measure(app : Egui::App, frames : Int32, warmup : Int32,
                   hud : Bool = false)
  app.ctx.textures = Egui::Bench::GraphicalTextureRegistry.new
  gogc_setup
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

    if hud
      bt = Time.instant
      app.ctx.begin_frame(raw)
      FB.span("begin_frame", bt)
      bt = Time.instant
      app.update(app.ctx)
      FB.span("update", bt)
      bt = Time.instant
      FB.show(app.ctx)
      FB.span("bench.hud", bt)
      bt = Time.instant
      commands = app.ctx.end_frame
      FB.span("end_frame", bt)
      FB.frame_done(commands.size, nil, 0)
      gogc_tick(i)
    else
      app.ctx.begin_frame(raw)
      b1 = phase_bytes
      app.update(app.ctx)
      b2 = phase_bytes
      app.ctx.end_frame
      gogc_tick(i)
      b3 = phase_bytes
      if counting
        warm = {warm[0] + (b1 - b0), warm[1] + (b2 - b1), warm[2] + (b3 - b2)}
        collections += (GC.prof_stats.gc_no - gc_no0).to_i32
      end
      next
    end
    if counting
      b1 = phase_bytes
      warm = {warm[0] + (b1 - b0), 0_i64, 0_i64}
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
                         hud : Bool = false, &factory : -> Egui::App)
  warm, cols = measure(factory.call, frames, warmup, hud)
  kb = ->(b : Int64) { "%.1f" % (b.to_f64 / 1024.0 / frames) }
  puts "%-8s: total %s KiB/frame · begin %s · update %s · end %s · gc %d" %
       {name, kb.call(warm.sum), kb.call(warm[0]), kb.call(warm[1]),
        kb.call(warm[2]), cols}
end

run_scenario("empty", frames, warmup) { EmptyApp.new.as(Egui::App) }
run_scenario("window", frames, warmup) { WindowApp.new.as(Egui::App) }
run_scenario("hello", frames, warmup) { HelloApp.new.as(Egui::App) }
run_scenario("hello-real", frames, warmup) { HelloRealApp.new.as(Egui::App) }

# HUD-кадр: тот же empty, но с включённым FrameBench — меряет сам HUD
# (spans + show + frame_done, как в прод-петле).
FB.full = true
run_scenario("hud", frames, warmup, hud: true) { EmptyApp.new.as(Egui::App) }
FB.on = false

chat = ScrollChatApp.new
chat.seed_log((ENV["ALLOC_CHAT_N"]? || "20000").to_i)
run_scenario("chat-fling", frames, warmup) { chat.as(Egui::App) }

{% if flag?(:gogc) %}
  s = Gogc::Scheduler.default
  STDERR.puts "gogc: minors=#{s.minors} idle_majors=#{s.idle_majors} " \
              "inc_slices=#{s.inc_slices} heap=#{GC.stats.heap_size // 1024 // 1024}MB " \
              "wb_ring=#{Gcry::WriteBarrier.count}"
{% end %}
