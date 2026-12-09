# EXML `<hscroll>` / `<vscroll>` / `<gpuscroll>` — разметочные
# скролл-контейнеры: встроенный Egui::ScrollArea, выведенный в словарь
# разметки (тот же слой, что exml_svg/exml_mobile — глобальные `widget`-
# регистрации).
#
#   <hscroll id="strip" height="475" snap="360" bars="none">
#     …дети — в ленту…
#   </hscroll>
#
#   hscroll     горизонтальная ось (hbar: :bottom): карусели, ленты
#   vscroll     вертикальная ось (vbar: :right): колонки
#   gpuscroll   вертикальная ось в GPU-режиме (plans/completed/
#               GPU_SCROLL.md): контент РАЗ запекается в offscreen-
#               текстуру на render-потоке, прокрутка = один квад с uv
#               по offset — ни переигрывания ops, ни кадра Crystal на
#               тик колеса. Статичный контент (lorem-страницы,
#               галереи): интерактивные дети живут обычным путём,
#               растеризация перевыпекается при изменении контента
#               (gen). Фолбэк — путь vscroll (translate на R).
#   id          СТАБИЛЬНЫЙ идентификатор — контракт host-API
#               (Egui::ScrollArea.offset / .scroll_to / .content_size):
#               стрелки и контроллеры приложения достают скролл-состояние
#               без рендера; без id — путь узла
#   height      высота вьюпорта в точках (у hscroll — контентная высота
#               ленты; полоса прокрутки резервируется сверху только при
#               видимых барах)
#   snap        шаг scroll-snap в px (CSS scroll-snap-type, шаг-сетка):
#               на отпускании/конце выбега смещение доводится до
#               ближайшего кратного (хвост клэмпится в диапазон)
#   bars        "overlay" (дефолт) | "none" — scrollbar-width: none:
#               без полос и без резерва, вьюпорт на всю ширину
#
# Механику (драг/инерция/тачпад/снап/программный скролл) целиком ведёт
# ScrollArea; тег — только привязка. Дети рендерятся через render_each
# во внутренний Ui скролла.

require "./exml"

private def exml_scroll_f(node : Egui::Exml::Node, rt : Egui::Exml::Runtime,
                          key : String, fallback : Float64) : Float64
  rt.interpolate(node.attrs[key]? || "").try(&.to_f?) || fallback
end

widget "hscroll" do |node, ui, ctx, rt, r|
  id = Egui::Id.from(rt.interpolate(node.attrs["id"]? || node.path))
  height = exml_scroll_f(node, rt, "height", 200.0)
  snap = node.attrs["snap"]?.try { |s| rt.interpolate(s).to_f? }
  bars = rt.interpolate(node.attrs["bars"]? || "") != "none"
  reserve = bars ? Egui::ScrollArea::BAR_W : 0.0
  Egui::ScrollArea.new(height + reserve, :overlay, :right, :bottom,
    id, snap_step: snap, show_bars: bars).show(ui) do |inner|
    r.render_each(node, inner, ctx, rt)
  end
end

widget "vscroll" do |node, ui, ctx, rt, r|
  id = Egui::Id.from(rt.interpolate(node.attrs["id"]? || node.path))
  height = exml_scroll_f(node, rt, "height", 200.0)
  snap = node.attrs["snap"]?.try { |s| rt.interpolate(s).to_f? }
  bars = rt.interpolate(node.attrs["bars"]? || "") != "none"
  Egui::ScrollArea.new(height, :overlay, :right, nil,
    id, snap_step: snap, show_bars: bars).show(ui) do |inner|
    # Band-ход потока (NO_MUTATIONS, этап 4): таблица детей контента
    # + раскрытие монолита (обёртка `box.body` в appicon_gallery —
    # её дети индексируются вторым уровнем). render_each — прежний
    # полный ход, живёт в Renderer (EGUI_EXML_BAND=0 откатывает).
    r.render_flow(node, inner, ctx, rt)
  end
end

widget "gpuscroll" do |node, ui, ctx, rt, r|
  id = Egui::Id.from(rt.interpolate(node.attrs["id"]? || node.path))
  height = exml_scroll_f(node, rt, "height", 200.0)
  snap = node.attrs["snap"]?.try { |s| rt.interpolate(s).to_f? }
  bars = rt.interpolate(node.attrs["bars"]? || "") != "none"
  Egui::ScrollArea.new(height, :overlay, :right, nil,
    id, snap_step: snap, show_bars: bars, texture: true).show(ui) do |inner|
    # Полный контент (никакого band-куллинга) — всё должно попасть в
    # offscreen-текстуру render-потока.
    r.render_flow(node, inner, ctx, rt)
  end
end
