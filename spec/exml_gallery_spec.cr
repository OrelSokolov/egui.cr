# exml_gallery — контракты gallery-набора стандартной библиотеки
# (M4, plans/gallery-widgets.tasks.md): теги регистрируются и
# валидируются, сетка кликается (тап → on_open/_i, долгий тап →
# on_click/_i, конец ленты → on_end), бейдж-реестр рисуется по
# колонкам строк, selectboxbutton выбирает и пишет bind-слот,
# mobile-select разворачивает детей. Визуальная сверка с оракулом —
# глазами (examples/gallery_widgets.cr), здесь — логика.
require "spec"
require "../src/egui"
require "../src/egui/exml_gallery"

include Egui

# Top-level constants are file-prefixed on purpose (see
# exml_mobile_spec.cr): `crystal spec` compiles the whole directory
# as ONE program.
GALLERY_SPEC_SCREEN = Rect.from_min_size(Pos2.new(0.0, 0.0),
  Vec2.new(400.0, 600.0))

def gallery_frame(doc : Exml::Document, rt : Exml::Runtime,
                  events : Array(Event) = [] of Event,
                  ctx : Context = Context.new, time : Float64 = 0.016,
                  renderer : Exml::Renderer = Exml::Renderer.new)
  ctx.begin_frame(RawInput.new(GALLERY_SPEC_SCREEN, events, time))
  # scroll: true — реальный вьюпорт-клип (как screen-body приложения):
  # near_end сетки считается против него
  ctx.central_panel do |ui|
    doc.pages.each { |p| renderer.render(p, ui, ctx, rt) }
  end
  ctx.end_frame
  ctx
end

def gallery_session : {Context, Exml::Renderer}
  {Context.new, Exml::Renderer.new}
end

# settle-кадры до тапа: хиттест читает ПРЕДЫДУЩИЙ кадр (см.
# exml_mobile_spec.cr)
def gallery_tap(ctx : Context, renderer : Exml::Renderer,
                doc : Exml::Document, rt : Exml::Runtime,
                pos : Pos2) : Nil
  2.times { gallery_frame(doc, rt, [] of Event, ctx, renderer: renderer) }
  gallery_frame(doc, rt, [Event.pointer_pressed(pos)], ctx, 0.032, renderer)
  gallery_frame(doc, rt, [Event.pointer_released(pos)], ctx, 0.048, renderer)
end

def grid_rows(n : Int32, extra : Hash(String, String)? = nil) : Array(Hash(String, String))
  (0...n).map do |i|
    row = {"id" => i.to_s, "fill" => "#4F46E5"}
    extra.try { |e| row.merge!(e) }
    row
  end
end

describe "exml_gallery" do
  it "registers the vocabulary: tags are known custom elements" do
    Egui::Exml.widgets.keys.should contain("gallery-grid")
    Egui::Exml.widgets.keys.should contain("photo-view")
    Egui::Exml.widgets.keys.should contain("selectboxbutton")
    Egui::Exml.widgets.keys.should contain("mobile-select")
  end

  it "grid: tap fires on_open with the cell index in «_i»" do
    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items" on_open="open_act" on_click="click_act"/>
      </page>
    ))
    Exml.validate(doc, known_custom: Egui::Exml.widgets.keys).should be_empty
    rt = Exml::Runtime.new
    rt.rows["items"] = grid_rows(9)
    fired = [] of String
    rt.actions["open_act"] = ->{ fired << "open:#{rt.string("_i")}" }
    rt.actions["click_act"] = ->{ fired << "click:#{rt.string("_i")}" }
    ctx, rend = gallery_session
    # 400pt / 4 колонки → клетка ~97,5pt; центр второй клетки 1-й строки
    gallery_tap(ctx, rend, doc, rt, Pos2.new(146.0, 52.0))
    fired.should eq(["open:1"])
  end

  it "grid: double tap fires on_double; the pair's second tap is not a single click" do
    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items" on_open="open_act" on_double="double_act"/>
      </page>
    ))
    rt = Exml::Runtime.new
    rt.rows["items"] = grid_rows(9)
    fired = [] of String
    rt.actions["open_act"] = ->{ fired << "open:#{rt.string("_i")}" }
    rt.actions["double_act"] = ->{ fired << "double:#{rt.string("_i")}" }
    ctx, rend = gallery_session
    # пара тапов по клетке 0 (спаривание — DOUBLE_CLICK_TIME движка):
    # первый тап — одиночный клик (on_open), второй — двойной
    # (on_double), одиночный на второй подаче не дублируется
    pos = Pos2.new(50.0, 50.0)
    2.times { gallery_frame(doc, rt, [] of Event, ctx, renderer: rend) }
    gallery_frame(doc, rt, [Event.pointer_pressed(pos)], ctx, 0.032, rend)
    gallery_frame(doc, rt, [Event.pointer_released(pos)], ctx, 0.048, rend)
    gallery_frame(doc, rt, [Event.pointer_pressed(pos)], ctx, 0.080, rend)
    gallery_frame(doc, rt, [Event.pointer_released(pos)], ctx, 0.096, rend)
    fired.should eq(["open:0", "double:0"])
  end

  it "grid: without on_open the tap goes to on_click (picker mode)" do
    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items" on_click="click_act"/>
      </page>
    ))
    rt = Exml::Runtime.new
    rt.rows["items"] = grid_rows(9)
    fired = [] of String
    rt.actions["click_act"] = ->{ fired << rt.string("_i") }
    ctx, rend = gallery_session
    gallery_tap(ctx, rend, doc, rt, Pos2.new(50.0, 50.0))
    fired.should eq(["0"])
  end

  it "grid: long press fires on_click (selection), not on_open" do
    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items" on_open="open_act" on_click="click_act"/>
      </page>
    ))
    rt = Exml::Runtime.new
    rt.rows["items"] = grid_rows(9)
    fired = [] of String
    rt.actions["open_act"] = ->{ fired << "open:#{rt.string("_i")}" }
    rt.actions["click_act"] = ->{ fired << "click:#{rt.string("_i")}" }
    ctx, rend = gallery_session
    pos = Pos2.new(50.0, 50.0)
    2.times { gallery_frame(doc, rt, [] of Event, ctx, renderer: rend) }
    gallery_frame(doc, rt, [Event.pointer_pressed(pos)], ctx, 0.032, rend)
    gallery_frame(doc, rt, [] of Event, ctx, 0.400, rend)
    ctx.memory.long_press_fired?.should be_false
    gallery_frame(doc, rt, [] of Event, ctx, 0.700, rend)
    ctx.memory.long_press_fired?.should be_true
    gallery_frame(doc, rt, [Event.pointer_released(pos)], ctx, 0.716, rend)
    fired.should eq(["click:0"])
  end

  it "grid: section headers render and stick near the clip top" do
    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items"/>
      </page>
    ))
    rt = Exml::Runtime.new
    # две секции по 4 строки: заголовки «Январь» / «Февраль»
    rows = [] of Hash(String, String)
    8.times { |i| rows << {"id" => i.to_s, "fill" => "#4F46E5",
      "sect" => i < 4 ? "01" : "02",
      "sect_label" => i < 4 ? "Январь" : "Февраль"} }
    rt.rows["items"] = rows
    ctx, rend = gallery_session
    ctx = gallery_frame(doc, rt, ctx: ctx, renderer: rend)
    texts = ctx.painter.commands.select(TextCmd).map(&.text)
    texts.should contain("Январь")
    texts.should contain("Февраль")
  end

  it "grid: on_end fires when the belt bottom approaches the viewport" do
    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items" on_end="end_act"/>
      </page>
    ))
    rt = Exml::Runtime.new
    end_count = 0
    rt.actions["end_act"] = ->{ end_count += 1 }
    ctx, rend = gallery_session
    # 4 плитки = одна строка: низ ленты сразу у края → on_end каждый
    # кадр (дедупликацию повторов держит контроллер хоста, не виджет)
    rt.rows["items"] = grid_rows(4)
    3.times { gallery_frame(doc, rt, ctx: ctx, renderer: rend) }
    end_count.should be > 0
    # 200 плиток — лента далеко за сгибом: on_end молчит
    end_count = 0
    rt.rows["items"] = grid_rows(200)
    3.times { gallery_frame(doc, rt, ctx: ctx, renderer: rend) }
    end_count.should eq(0)
  end

  it "badges: registry specs render for row columns (sync/cache)" do
    Egui::Widgets::GridBadge.register("sync", {
      "done"    => Egui::Widgets::GridBadge::Spec.new(:cloud_check),
      "syncing" => Egui::Widgets::GridBadge::Spec.new(:cloud),
    })
    Egui::Widgets::GridBadge.register("cache", {
      "on" => Egui::Widgets::GridBadge::Spec.new(:cache),
    })
    (Egui::Widgets::GridBadge::REGISTRY["sync"]?.try &.["done"]?.try &.icon)
      .should eq(:cloud_check)

    doc = Exml.parse(%(
      <page id="root/root">
        <gallery-grid in="items"/>
      </page>
    ))
    rt = Exml::Runtime.new
    ctx, rend = gallery_session
    # без бейдж-колонок — базовое число команд отрисовки клетки
    rt.rows["items"] = grid_rows(4)
    ctx = gallery_frame(doc, rt, ctx: ctx, renderer: rend)
    plain = ctx.painter.commands.size
    # колонки заказывают бейджи → команд больше (пилюля + иконка)
    rt.rows["items"] = grid_rows(4,
      {"sync" => "done", "cache" => "on"})
    ctx = gallery_frame(doc, rt, ctx: ctx, renderer: rend)
    ctx.painter.commands.size.should be > plain
  end

  it "selectboxbutton: option pick writes the bind slot" do
    doc = Exml.parse(%(
      <page id="root/root">
        <box height="200"/>
        <selectboxbutton bind="filter" options="Все|Фото|Видео"
                         on_change="changed" icon="filter"/>
      </page>
    ))
    Exml.validate(doc, known_custom: Egui::Exml.widgets.keys).should be_empty
    rt = Exml::Runtime.new
    rt.strings["filter"] = "Все"
    rt.actions["changed"] = ->{ } # акция — идемпотентная у хоста
    ctx, rend = gallery_session
    # кнопка 38×38 под боксом-спейсером (место снизу — меню не
    # переворачивается вверх); тап открывает его
    btn = Pos2.new(29.0, 216.0)
    2.times { gallery_frame(doc, rt, [] of Event, ctx, renderer: rend) }
    gallery_frame(doc, rt, [Event.pointer_pressed(btn)], ctx, 0.100, rend)
    gallery_frame(doc, rt, [Event.pointer_released(btn)], ctx, 0.120, rend)
    # reveal 0,18 с (clip-reveal): ждём, строки меню прорисуются
    t = 0.2
    4.times { gallery_frame(doc, rt, [] of Event, ctx, t += 0.1, rend) }
    texts = ctx.painter.commands.select(TextCmd)
    texts.map(&.text).should contain("Все")
    # тап по «Видео» — по позиции текста строки меню
    vid = texts.find { |c| c.text == "Видео" }.not_nil!
    pick = Pos2.new(vid.pos.x + 5.0, vid.pos.y + 5.0)
    gallery_frame(doc, rt, [Event.pointer_pressed(pick)], ctx, 0.400, rend)
    gallery_frame(doc, rt, [Event.pointer_released(pick)], ctx, 0.416, rend)
    rt.string("filter").should eq("Видео")
  end

  it "mobile-select: tap expands the children (list tiles render)" do
    doc = Exml.parse(%(
      <page id="root/root">
        <mobile-select title="Просмотр" value="По месяцам">
          <label text="По месяцам"/>
          <label text="По датам"/>
        </mobile-select>
      </page>
    ))
    rt = Exml::Runtime.new
    ctx, rend = gallery_session
    ctx = gallery_frame(doc, rt, ctx: ctx, renderer: rend)
    ctx.painter.commands.select(TextCmd).map(&.text)
      .should contain("Просмотр")
    # свёрнут: детей нет (клип нулевой, слайд ещё не начался)
    ctx.painter.commands.select(TextCmd).map(&.text)
      .should_not contain("По датам")
    # тап по строке-заголовку разворачивает (высота 60, центр)
    gallery_tap(ctx, rend, doc, rt, Pos2.new(200.0, 30.0))
    4.times { |i| gallery_frame(doc, rt, [] of Event, ctx,
      0.1 + i * 0.1, rend) } # слайд 0,2 с долетает
    texts = ctx.painter.commands.select(TextCmd).map(&.text)
    texts.should contain("По месяцам")
    texts.should contain("По датам")
  end

  it "photo-view: renders pages for rows without path (passive)" do
    doc = Exml.parse(%(
      <page id="root/root">
        <photo-view in="items" index="0" on_swipe="swiped"/>
      </page>
    ))
    Exml.validate(doc, known_custom: Egui::Exml.widgets.keys).should be_empty
    rt = Exml::Runtime.new
    rt.rows["items"] = [{"id" => "a"}, {"id" => "b"}, {"id" => "c"}]
    swiped = 0
    rt.actions["swiped"] = ->{ swiped += 1 }
    ctx, rend = gallery_session
    ctx = gallery_frame(doc, rt, ctx: ctx, renderer: rend)
    # без path страницы пассивны, пейджер и FilmScrollbar не падают
    ctx.painter.commands.size.should be > 0
    swiped.should eq(0)
  end

  it "film scrollbar: chrome alpha fades the track, ~0 drops the widget" do
    rows = [{"id" => "a"}, {"id" => "b"}, {"id" => "c"}]
    doc = Exml.parse(%(
      <page id="root/root">
        <photo-view in="items" index="0"/>
      </page>
    ))
    rt = Exml::Runtime.new
    rt.rows["items"] = rows
    ctx, rend = gallery_session
    ctx = gallery_frame(doc, rt, ctx: ctx, renderer: rend)
    # alpha 1 (без атрибута): трек и бегунок непрозрачны
    track = ctx.painter.commands.select(RectCmd)
      .select { |c| c.rect.width < 5.0 && c.rect.height > 50.0 }
    track.should_not be_empty
    track.each { |c| c.fill.not_nil!.a.should eq(255) }

    # chrome_alpha="0.5": цвета погашены вдвое (гашение хрома хоста)
    doc2 = Exml.parse(%(
      <page id="root/root">
        <photo-view in="items" index="0" chrome_alpha="{chrome_alpha_slot}"/>
      </page>
    ))
    rt2 = Exml::Runtime.new
    rt2.rows["items"] = rows
    rt2.strings["chrome_alpha_slot"] = "0.5"
    ctx2, rend2 = gallery_session
    ctx2 = gallery_frame(doc2, rt2, ctx: ctx2, renderer: rend2)
    faded = ctx2.painter.commands.select(RectCmd)
      .select { |c| c.rect.width < 5.0 && c.rect.height > 50.0 }
    faded.should_not be_empty
    faded.each { |c| c.fill.not_nil!.a.should be < 200 }

    # chrome_alpha="0": полосу не добавляют вовсе — RectCmd тонких
    # вертикалей нет
    rt2.strings["chrome_alpha_slot"] = "0"
    ctx2 = gallery_frame(doc2, rt2, ctx: ctx2, renderer: rend2)
    ctx2.painter.commands.select(RectCmd)
      .select { |c| c.rect.width < 5.0 && c.rect.height > 50.0 }
      .should be_empty
  end
end
