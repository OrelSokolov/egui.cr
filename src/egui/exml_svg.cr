# EXML `<svg source width height color>` — inline vector markup.
#
# Renders raw SVG source (the full `<svg>…</svg>` document, escaped as
# one attribute value) through `Egui::Svg` (NanoSVG raster). The HTML
# converter pipeline emits it 1:1 from inline `<svg>` nodes; hand-
# written markup works the same.
#
#   <svg source="<svg viewBox='0 0 24 24'>…</svg>" width="20" height="20"
#        color="#374151"/>
#
# `width`/`height` are points (default 24 square). `color` (#rrggbb)
# resolves `currentColor` inside the source — icon sets are
# monochrome. The tag renders nothing on an empty/unparseable source
# (Egui::Svg itself degrades to a 100×100 box).
require "./exml"

# `#rrggbb` / `#rgba` / `#rrggbbaa` — the color-attr spellings the
# converter writes. Shared by the `<svg>` tag, the button icon
# channel and the `icon-color` button attribute.
module Egui
  module Exml
    def self.svg_color(s : String?) : Egui::Color32?
      return nil unless s && s.starts_with?('#')
      hex = s.not_nil![1..]
      case hex.size
      when 3, 4 then hex = hex.chars.map { |c| "#{c}#{c}" }.join
      when 6, 8 then # as-is
      else           return nil
      end
      r = hex[0, 2].to_i?(16)
      g = hex[2, 2].to_i?(16)
      b = hex[4, 2].to_i?(16)
      a = hex.size >= 8 ? hex[6, 2].to_i?(16) : 255
      return nil unless r && g && b && a
      Egui::Color32.rgba(r, g, b, a)
    end
  end
end

private def exml_svg_color(s : String?) : Egui::Color32?
  Egui::Exml.svg_color(s)
end

module Egui
  module Exml
    # Svg from an exml `<svg>` node's attrs (source/width/height/color),
    # nil on an empty source. Shared by the standalone `<svg>` tag and
    # the button icon channel (`<button><svg/>…</button>` → `Button#icon`).
    def self.svg_of(node : Node) : Svg?
      source = node.attrs["source"]? || ""
      return nil if source.empty?
      w = (node.attrs["width"]? || "24").to_f? || 24.0
      h = (node.attrs["height"]? || node.attrs["width"]? || "24").to_f? || w
      color = exml_svg_color(node.attrs["color"]?) || Svg::BLACK
      Svg.new(source, Vec2.new(w, h), color)
    end
  end
end

widget "svg" do |node, ui, ctx, rt, r|
  next unless (svg = Egui::Exml.svg_of(node))
  ui.add(svg)
end
