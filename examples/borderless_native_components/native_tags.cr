# native_tags.cr — кастомные теги демо «native chrome»
# (examples/borderless_native.cr). Разметке не хватает одного слова —
# drag-полосы поверх невидимого титлбара: <titlebar> регистрируется
# здесь (глобальный реестр `widget`, exml.cr §Extensibility) и рисует
# виджетами/painter только эту полосу — светофоры и ресайз отданы
# AppKit, движок их не касается.
require "../../src/egui"

module NativeTags
  # Ширина зоны светофоров (закрыть/свернуть/зум + отступ): клики там
  # обрабатывают сами NSThemeButton над контентом, но и со стороны egui
  # интерактивных виджетов там быть не должно.
  LIGHTS_W = 78.0

  # Стандартная высота полосы macOS-титлбара.
  BAR_H = 28.0
end

# <titlebar title="…"/> — drag-полоса нативного хрома: драг уводит окно
# в платформенный move-loop (машинерия титлбара жива —
# performWindowDragWithEvent), двойной клик — zoom. Текст по центру,
# 13pt полужирный, снизу волосяная линия — идиома macOS.
widget :titlebar do |node, ui, ctx, rt, r|
  ui.painter.clip = ui.clip
  title = node.attrs["title"]? || ""
  h = NativeTags::BAR_H
  rect = ui.allocate_space(Egui::Vec2.new(ui.available_width, h))

  # Зона взаимодействия — вся полоса, КРОМЕ зоны светофоров: id честные,
  # драг не стартует под кнопками AppKit.
  zone_w = {rect.width - NativeTags::LIGHTS_W, 0.0}.max
  zone = Egui::Rect.from_min_size(
    Egui::Pos2.new(rect.left + NativeTags::LIGHTS_W, rect.top),
    Egui::Vec2.new(zone_w, h))
  resp = ui.interact(zone, Egui::Id.from(node.path),
    Egui::Sense.click_and_drag)
  Egui::SystemPorts::Window.start_drag if resp.drag_started?
  Egui::SystemPorts::Window.maximize if resp.double_clicked?

  # macOS-look: центрированный заголовок и сепаратор-волосок снизу.
  color = ctx.style.visuals.text_color
  m = ui.fonts.measure(title, 13.0)
  ui.painter.text(Egui::Pos2.new(rect.center.x - m.x / 2.0, rect.center.y),
    title, 13.0, color, bold: true)
  hair = Egui::Color32.new(0, 0, 0, 40)
  ui.painter.line(Egui::Pos2.new(rect.left, rect.bottom - 0.5),
    Egui::Pos2.new(rect.right, rect.bottom - 0.5), 1.0, hair)
end
