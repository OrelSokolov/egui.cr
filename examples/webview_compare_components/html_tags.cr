# HtmlTags — HTML-словарь для exml (rendering-comparison demo:
# examples/webview_compare.cr). Разметка assets/webview_compare.exml —
# обычный HTML-синтаксис (h1/p/div/ul/li), каждый тег схлопывается в
# хендлер, стилизуемый через assets/webview_compare.ecss (движковые
# ключи). Это и есть «exml схлопывается в HTML»: словарь открыт
# (Renderer#on), кастомные имена — обычные HTML-теги.
#
#   h1 / h3 / p   текстовые теги: Label под стайл-скоупом тега/класса
#                 (правило ecss "h1.label { font_size: 28; … }")
#   div           блочный контейнер: ui.box со style_class; flex="true"
#                 превращает его во флекс-контейнер (gap= между
#                 элементами, grow= на детях — CSS display:flex)
#   ul / li       список: ul — блочный контейнер со style_class "ul"
#                 (маржин/отступ слева — как CSS ul { margin/padding }),
#                 li — строка-бокс «диск + текст»: маржины li живут на
#                 боксе (CSS li { margin: 4px 0 }), маркер рисуется
#                 геометрическим кругом (WebKit рисует list-marker
#                 disc'и именно так; глиф «•» в Noto Sans заметно
#                 мельче браузерного маркера)
#
# Скоуп-механика (Widget#class_paths): ближайший сегмент скоупа
# парится с классом виджета — Label внутри скоупа "card" стилизуется
# правилом "card.label", h3 с классом — "c-blue.label". Поэтому
# текстовый тег вносит свой сегмент ТОЛЬКО когда он один: тег с
# классом вносит класс ("c-blue"), голый тег без внешнего скоупа —
# имя тега ("p"), голый тег ВНУТРИ скоупа ничего не вносит —
# контейнерный скоуп парится с label ("card.label" = CSS ".card p").
# Префиксы скоупа НЕ мержатся в путь, поэтому цветовые правила несут
# и размер/вес (см. ecss).

module HtmlTags
  def self.install(r : Egui::Exml::Renderer) : Nil
    r.on("h1") { |node, ui, ctx, rt, ren| text_tag(node, ui, "h1") }
    r.on("h3") { |node, ui, ctx, rt, ren| text_tag(node, ui, "h3") }
    r.on("p")  { |node, ui, ctx, rt, ren| text_tag(node, ui, "p") }
    r.on("div") { |node, ui, ctx, rt, ren| div_tag(node, ui, ctx, rt, ren) }
    r.on("ul") { |node, ui, ctx, rt, ren|
      # Блочный контейнер (CSS ul): маржин сверху и отступ слева —
      # из ecss-правила "ul", движковые box-механика маржина/паддинга.
      ui.box(style_class: "ul") do |inner|
        node.children.each { |c| ren.render(c, inner, ctx, rt) }
      end
    }
    r.on("li") { |node, ui, ctx, rt, ren| li_tag(node, ui) }
  end

  # "card blue" → "card" (демо держит по одному классу на элемент —
  # скоуп-чейнинг парит только ближайший сегмент).
  private def self.scope_class(node) : String?
    node.attrs["class"]?.try { |c| c.split.first? }
  end

  # Текстовое содержимое тега: #text-дети (парсер вешает голый текст
  # между тегами как Kind::Label-ноды с attrs["text"]).
  private def self.text_of(node) : String
    node.children.select(&.name.==("#text"))
      .map { |c| c.attrs["text"]? || "" }.join(' ').strip
  end

  private def self.text_tag(node, ui : Egui::Ui, tag : String) : Nil
    text = text_of(node)
    return if text.empty?
    if (cls = scope_class(node))
      # Тег с классом: сегмент — класс ("c-blue.label").
      ui.with_style_scope(cls) { |s| s.add(Egui::Label.new(text)) }
    elsif (outer = ui.style_scope) && !outer.empty?
      # Голый тег внутри контейнера со скоупом: своего сегмента нет —
      # ближайшим сегментом остаётся контейнер ("card.label" = ".card p").
      ui.add(Egui::Label.new(text))
    else
      # Топ-уровень: сегмент — имя тега ("p.label", "h1.label").
      ui.with_style_scope(tag) { |s| s.add(Egui::Label.new(text)) }
    end
  end

  private def self.div_tag(node, ui : Egui::Ui, ctx : Egui::Context,
                           rt : Egui::Exml::Runtime,
                           ren : Egui::Exml::Renderer) : Nil
    cls = scope_class(node)
    if node.attrs["flex"]? == "true"
      gap = node.attrs["gap"]?.try(&.to_f?) || 0.0
      ui.flex(direction: :row, gap: Egui::Vec2.new(gap, gap),
              style_class: cls) do |f|
        node.children.each do |c|
          next if c.name == "#text" # межтеговый пробел — не айтем
          grow = c.attrs["grow"]?.try(&.to_f?) || 0.0
          f.child(grow: grow) do |cell|
            if cls
              cell.with_style_scope(cls) { |s| ren.render(c, s, ctx, rt) }
            else
              ren.render(c, cell, ctx, rt)
            end
          end
        end
      end
    else
      ui.box(style_class: cls) do |inner|
        if cls
          inner.with_style_scope(cls) { |s| children(node, s, ctx, rt, ren) }
        else
          children(node, inner, ctx, rt, ren)
        end
      end
    end
  end

  private def self.children(node, ui : Egui::Ui, ctx : Egui::Context,
                            rt : Egui::Exml::Runtime,
                            ren : Egui::Exml::Renderer) : Nil
    node.children.each { |c| ren.render(c, ui, ctx, rt) }
  end

  private def self.li_tag(node, ui : Egui::Ui) : Nil
    text = text_of(node)
    return if text.empty?
    # li — строка-бокс (CSS list-item): маржины li несёт сам бокс
    # (ecss "li { margin: 4 }"), маркер+текст — его строка.
    ui.box(direction: :row, wrap: false,
           style_class: scope_class(node) || "li") do |row|
      # Маркер-диск как в браузере: геометрический круг ~0.4em, в цвет
      # текста, по центру строки — не глиф «•» (в Noto Sans он мелкий).
      style = row.style
      d = style.font_size * 0.4
      line_h = style.font_size * Egui::Fonts::LINE_H_FACTOR
      rect = row.allocate_space(
        Egui::Vec2.new(d + style.spacing.item_spacing.x, line_h))
      row.painter.circle_filled(
        Egui::Pos2.new(rect.left + d / 2.0, rect.top + line_h * 0.45),
        d / 2.0, style.visuals.text_color)
      row.add(Egui::Label.new(text))
    end
  end
end
