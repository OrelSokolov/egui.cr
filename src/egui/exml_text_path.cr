# EXML `<text-path text path width height font-size color family
# start-offset text-length length-adjust>` — text set along an SVG
# path (the `<textPath>` channel). The HTML converter emits it from
# inline `<svg><text><textPath href="#id">…</textPath></text></svg>`
# (the `<path id>` in `<defs>` resolves the `d`); hand-written markup
# works the same.
#
#   <text-path text="EXPLORE • EXPLORE • " path="M 100,100 m -75,0 …"
#              width="200" height="200" font-size="12" color="#36393a"
#              start-offset="0" text-length="471"
#              length-adjust="glyphs"/>
#
# `width`/`height` are the source viewBox in points (the TextPath
# widget fits them into the rect like the Svg widget). `text-length`
# is SVG `textLength`; `length-adjust` is `spacingAndGlyphs` ("glyphs"
# also scales the drawn glyphs, `spacing` — the SVG default — only the
# gaps). The tag renders nothing on an empty text or unparseable path.
require "./exml"

private def tp_f(s : String?) : Float64?
  s.try(&.to_f64?)
end

module Egui
  module Exml
    # TextPath widget from an exml `<text-path>` node's attrs, nil on
    # an empty text or missing `path`.
    def self.text_path_of(node : Node) : TextPath?
      text = rt_text(node)
      d = node.attrs["path"]? || ""
      return nil if text.empty? || d.empty?
      w = tp_f(node.attrs["width"]?) || 200.0
      h = tp_f(node.attrs["height"]?) || w
      size = tp_f(node.attrs["font-size"]?) || 16.0
      color = node.attrs["color"]?.try { |c|
        (r = c[0, 2].to_i?(16)) && (g = c[2, 2].to_i?(16)) &&
          (b = c[4, 2].to_i?(16)) ? Color32.rgb(r, g, b) : nil
      } || TextPath::BLACK
      # color spells "#rrggbb" (the converter writes hex); reject the
      # short forms by the digit guards above.
      TextPath.new(text, d, Vec2.new(w, h), size, color,
        node.attrs["family"]?, tp_f(node.attrs["start-offset"]?) || 0.0,
        tp_f(node.attrs["text-length"]?),
        node.attrs["length-adjust"]? == "glyphs")
    end

    # The node's text content: the `text` attr (the converter's
    # channel — `&nbsp;` already normalized to U+00A0 by the XML
    # parser).
    private def self.rt_text(node : Node) : String
      node.attrs["text"]? || ""
    end
  end
end

widget "text-path" do |node, ui, ctx, rt, r|
  next unless (tp = Egui::Exml.text_path_of(node))
  ui.add(tp)
end
