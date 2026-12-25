# double_scroll_dbg — репродукция баги взаимного клипинга вложенных
# скроллов (шов Page#show × vscroll: внешний скролл тела + внутренние
# скроллы секций). Сцена — «страница» как в приложениях: бежевое тело
# со скроллом, внутри — 5 секций-карточек; каждая карточка обведена
# AMBER-рамкой и несёт СВОЙ внутренний ScrollArea с голубыми
# пронумерованными плитками (S<n>·<nn>). Рамка читается как граница
# клипа: плитка/фрагмент, нарисованный ЗА рамкой (или за краем
# бежевого тела) — тот самый протёкший контент; номер на плитке
# показывает, ЧТО именно протекло.
#
# Управление (кроме колеса/жестов):
#   AUTO     — качели: каждый кадр двигает оффсеты внешнего и всех
#              внутренних скроллов синусоидами (сразу видно протечки
#              без ручной прокрутки); тумблер в тулбаре;
#   внеш ±200 / внутр ±100 — ручной сдвиг оффсетов через host-API
#              (ScrollArea.set_offset_y), репро без жестов;
#   строка статуса — живые оффсеты всех скроллов.
#
# Сборка: rake build:dev[double_scroll_dbg] → bin/dbg/double_scroll_dbg

require "../src/egui/driver_selector"

module DoubleScroll
  BACKDROP = Egui::Color32.rgb(0xf6, 0xf1, 0xe7) # беж: тело «страницы»
  FRAME_BG = Egui::Color32.rgb(0xff, 0xfd, 0xf7) # карточка секции
  AMBER    = Egui::Color32.rgb(0xb4, 0x53, 0x09) # рамка = граница клипа
  BLUE     = Egui::Color32.rgb(0x3b, 0x82, 0xf6) # плитка
  INK      = Egui::Color32.rgb(0x1f, 0x24, 0x30) # заголовок
  MUTED    = Egui::Color32.rgb(0x8a, 0x83, 0x75) # подписи
  WHITE    = Egui::Color32.rgb(0xff, 0xff, 0xff)

  SECTIONS = 5    # карточек: страница гарантированно выше окна
  TILES    = 9    # плиток в секции: контент ~2× вьюпорта
  TILE_W   = 300.0
  TILE_H   = 120.0
  INNER_H  = 200.0 # вьюпорт внутреннего скролла секции

  OUTER_ID = Egui::Id.from("ds_outer")
  INNER_IDS = (1..SECTIONS).map { |i| Egui::Id.from("ds_inner_#{i}") }

  ZERO = Egui::Vec2.new(0.0, 0.0)

  def self.tile_label(s : Int32, t : Int32) : String
    "S#{s} · #{sprintf("%02d", t)}"
  end
end

class DoubleScrollDbgApp < Egui::App
  @auto = true
  @t = 0.0

  def update(ctx : Egui::Context) : Nil
    auto_drive(ctx) if @auto
    # живой dbg: строка статуса читает оффсеты каждый кадр
    ctx.request_repaint

    ctx.central_panel("ds_body", fill: DoubleScroll::BACKDROP,
      scroll: false) do |ui|
      header(ui)
      toolbar(ui, ctx)
      ui.allocate_space(Egui::Vec2.new(0.0, 10.0))

      # внешний скролл — «тело страницы»: всё, что уехало за его край,
      # должно резаться о бежевый фон (он и есть clip-фон сцены)
      Egui::ScrollArea.new(id: DoubleScroll::OUTER_ID).show(ui) do |inner|
        DoubleScroll::SECTIONS.times do |s|
          inner.allocate_space(Egui::Vec2.new(0.0, 12.0)) if s > 0
          section(inner, s + 1)
        end
        inner.rich(Egui::RichText.new(
          "— конец страницы: дальше ничего рисоваться не должно —")
          .color(DoubleScroll::MUTED).size(13.0))
        inner.allocate_space(Egui::Vec2.new(0.0, 6.0))
      end
    end
  end

  # ── шапка: заголовок + пояснение критерия ─────────────────────────
  private def header(ui : Egui::Ui) : Nil
    ui.rich(Egui::RichText.new("Double Scroll — демо клипинга")
      .color(DoubleScroll::INK).size(24.0).bold)
    ui.rich(Egui::RichText.new(
      "Внешний скролл — тело страницы, внутренние — секции в рамках. " \
      "Рамка = граница клипа: плитка за рамкой = баг.")
      .color(DoubleScroll::MUTED).size(14.0))
  end

  # ── тулбар: качели + ручной сдвиг + живые оффсеты ─────────────────
  private def toolbar(ui : Egui::Ui, ctx : Egui::Context) : Nil
    ui.flex(direction: :row, wrap: :wrap, gap: 8.0,
      align: :center) do |_f|
      if ui.button(@auto ? "AUTO: вкл" : "AUTO: выкл").clicked?
        @auto = !@auto
      end
      if ui.button("внеш −200").clicked?
        shift_outer(ctx, -200.0)
      end
      if ui.button("внеш +200").clicked?
        shift_outer(ctx, 200.0)
      end
      if ui.button("внутр −100").clicked?
        DoubleScroll::INNER_IDS.each do |id|
          shift_inner(ctx, id, -100.0)
        end
      end
      if ui.button("внутр +100").clicked?
        DoubleScroll::INNER_IDS.each do |id|
          shift_inner(ctx, id, 100.0)
        end
      end
      ui.rich(Egui::RichText.new(status(ctx))
        .color(DoubleScroll::MUTED).size(13.0))
    end
  end

  # ── секция: рамка-карточка + внутренний скролл с плитками ────────
  private def section(ui : Egui::Ui, s : Int32) : Nil
    ui.box(direction: :column, fill: DoubleScroll::FRAME_BG,
      stroke: DoubleScroll::AMBER, stroke_width: 2.0, rounding: 12.0,
      margin: Egui::Vec2.new(10.0, 10.0)) do |b|
      b.rich(Egui::RichText.new("СЕКЦИЯ #{s} · внутренний vscroll")
        .color(DoubleScroll::MUTED).size(12.0).bold)
      b.allocate_space(Egui::Vec2.new(0.0, 6.0))
      Egui::ScrollArea.new(DoubleScroll::INNER_H,
        id: DoubleScroll::INNER_IDS[s - 1]).show(b) do |tiles|
        tiles.flex(direction: :row, wrap: :wrap, gap: 10.0) do |_grid|
          DoubleScroll::TILES.times do |t|
            tile(tiles, DoubleScroll.tile_label(s, t + 1))
          end
        end
      end
    end
  end

  # Плитка: фиксированный размер, голубая заливка, номер по центру —
  # протечку видно и по цвету (синие пиксели вне рамки), и по номеру.
  private def tile(ui : Egui::Ui, label : String) : Nil
    ui.flex(direction: :row, justify: :center, align: :center,
      width: DoubleScroll::TILE_W, height: DoubleScroll::TILE_H,
      fill: DoubleScroll::BLUE, rounding: 12.0) do |_t|
      ui.rich(Egui::RichText.new(label)
        .color(DoubleScroll::WHITE).size(17.0).bold)
    end
  end

  # ── AUTO: качели оффсетов (внешний — медленная синусоида,
  # внутренние — быстрые косинусы со сдвигом фазы по секции) ─────────
  private def auto_drive(ctx : Egui::Context) : Nil
    @t += ctx.input.dt
    max = Egui::ScrollArea.max_offset_y(ctx, DoubleScroll::OUTER_ID)
    y = (Math.sin(@t * 0.6) * 0.5 + 0.5) * max
    Egui::ScrollArea.set_offset_y(ctx, DoubleScroll::OUTER_ID, y)
    DoubleScroll::INNER_IDS.each_with_index do |id, i|
      m = Egui::ScrollArea.max_offset_y(ctx, id)
      v = (Math.cos(@t * 1.1 + i * 0.7) * 0.5 + 0.5) * m
      Egui::ScrollArea.set_offset_y(ctx, id, v)
    end
  end

  private def shift_outer(ctx : Egui::Context, dy : Float64) : Nil
    y = Egui::ScrollArea.offset(ctx, DoubleScroll::OUTER_ID).y
    Egui::ScrollArea.set_offset_y(ctx, DoubleScroll::OUTER_ID, y + dy)
  end

  private def shift_inner(ctx : Egui::Context, id : Egui::Id,
                          dy : Float64) : Nil
    y = Egui::ScrollArea.offset(ctx, id).y
    Egui::ScrollArea.set_offset_y(ctx, id, y + dy)
  end

  private def status(ctx : Egui::Context) : String
    parts = ["внеш %.0f" % Egui::ScrollArea.offset(
      ctx, DoubleScroll::OUTER_ID).y.round]
    DoubleScroll::INNER_IDS.each_with_index do |id, i|
      parts << "s#{i + 1}=%.0f" % Egui::ScrollArea.offset(ctx, id).y.round
    end
    parts.join("  ")
  end
end

Egui.run(DoubleScrollDbgApp.new, title: "egui.cr — double_scroll dbg",
  width: 1180, height: 820, inspector: :hidden)
