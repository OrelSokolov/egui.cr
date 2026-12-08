# Widget pool (m2-gc): Label выдаётся из ObjectPool через Ui#label,
# состояние между выдачами не протекает, рисованный результат
# совпадает с fresh-путём.
require "spec"
require "../src/egui"

WP_SCREEN = Egui::Rect.from_min_size(
  Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

private def wp_frame(ctx : Egui::Context, &app : Egui::Context ->)
  raw = Egui::RawInput.new(WP_SCREEN, [] of Egui::Event, 0.016)
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

describe "widget pool (Ui#label)" do
  it "pooled label draws identically to a fresh one" do
    ctx = Egui::Context.new
    fresh_rect = nil
    wp_frame(ctx) do |c|
      c.central_panel do |ui|
        fresh_rect = ui.label("sample text").rect
      end
    end
    pooled_rect = nil
    # Второй кадр: пул прогрет — экземпляр из первого кадра переиспользуется.
    wp_frame(ctx) do |c|
      c.central_panel do |ui|
        pooled_rect = ui.label("sample text").rect
      end
    end
    pooled_rect.should eq fresh_rect
    pool = ctx.pool_for(Egui::Label, ->{ Egui::Label.new })
    pool.recycled.should be > 0
    pool.live.should eq 0
  end

  it "get→release→get returns the same instance" do
    ctx = Egui::Context.new
    pool = ctx.pool_for(Egui::Label, ->{ Egui::Label.new })
    a = pool.get
    pool.release(a)
    b = pool.get
    b.should be a # тождество: память та же, new-а не было
    pool.release(b)
  end

  it "reset configures identically to Label.new" do
    ctx = Egui::Context.new
    pool = ctx.pool_for(Egui::Label, ->{ Egui::Label.new })
    fresh = Egui::Label.new("x", wrap: true, userselect: false, align: :center)
    recycled = pool.get
    recycled.reset("x", wrap: true, userselect: false, align: :center)
    recycled.rich.text.should eq fresh.rich.text
    recycled.rich.size.should eq fresh.rich.size
    recycled.wrap.should eq fresh.wrap
    recycled.userselect.should eq fresh.userselect
    recycled.align.should eq fresh.align
    pool.release(recycled)
  end

  it "clear! wipes fields set outside reset's parameters" do
    ctx = Egui::Context.new
    pool = ctx.pool_for(Egui::Label, ->{ Egui::Label.new })
    a = pool.get
    a.baseline_shift = 4.0
    a.word_spacing = 2.0
    a.letter_spacing = 1.0
    pool.release(a)
    b = pool.get
    b.baseline_shift.should eq 0.0
    b.word_spacing.should be_nil
    b.letter_spacing.should be_nil
    pool.release(b)
  end

  it "no state leaks between sequential labels in one frame" do
    ctx = Egui::Context.new
    wp_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.label("first", align: :center)
        ui.label("second") # тот же экземпляр из пула — align не должен протечь
      end
    end
    pool = ctx.pool_for(Egui::Label, ->{ Egui::Label.new })
    probe = pool.get
    probe.align.should be_nil # очищено release'ом первой метки
    pool.release(probe)
  end

  it "flex capture path still uses Label.new (deferred add)" do
    # Flex-путь добавляет виджет из замыкания после закрытия контейнера —
    # пул там отключён. Регрессия: flex-лейблы рисуются и не ломают пул.
    ctx = Egui::Context.new
    wp_frame(ctx) do |c|
      c.central_panel do |ui|
        ui.flex { |_f| ui.label("flex item") }
      end
    end
    ctx.pool_for(Egui::Label, ->{ Egui::Label.new }).live.should eq 0
  end
end
