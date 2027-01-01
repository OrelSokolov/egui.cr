# Port of egui_upstream/crates/egui/src/widgets/button.rs.
#
# Upstream `Button::ui` in five moves, kept in the same order here:
#   1. sense = Sense::click()
#   2. size = text size + 2 * button_padding
#   3. (rect, response) = ui.allocate_at_least(size)
#   4. re-interact: ui.interact(rect, id, sense)
#   5. paint: bg rect (state-colored) + centered text; return response
#
# egui.cr extras: `#gradient(c1, c2)` paints a vertical gradient fill,
# `#icon(name)` draws a vector icon left of the text (a `Symbol` from
# `Icons::NAMES` or an `Svg`, e.g. `Icon.from_file(:lucide, :save)`);
# `#vertical` stacks the icon ABOVE the text (both centered — the
# square-tile idiom of home-screen mode buttons), with `#icon_size`
# scaling the icon independently of the label's line height.

module Egui
  class Button
    include Widget
    # Пул кадровых виджетов (m2-gc, Context#pool_for): Button рождается
    # и умирает в пределах одного Ui#button — выдаётся из ObjectPool,
    # reset конфигурирует на месте, release после отрисовки. Контракт:
    # после pool.get ОБЯЗАТЕЛЬНО reset(...).
    include ReusableObject

    getter text : String

    @gradient : Tuple(Color32, Color32)?
    @icon : Symbol?
    @icon_svg : Svg?
    @image_texture : UInt64?
    @cursor : CursorIcon?
    @vertical = false
    @icon_trailing = false
    @icon_size : Float64?
    @class_name : String?

    # style: имя класса каскада ВМЕСТО движкового "button" (виджет сам
    # знает свой класс — как HTML-элемент с классом, а не с тегом).
    # Цепочка class_paths строится ОТ него: правила/медиа движкового
    # класса (тема button: text_color, mobile padding 14) НЕ попадают
    # в каскад через синтетические compound-пути «button.<ec>» и не
    # затирают правила класса автора, идущие позже в цепочке.
    def initialize(@text : String, id : String? = nil, style : String? = nil)
      @id_name = id
      @class_name = style
    end

    # Конфигурация выданного из пула экземпляра — поле в поле повторяет
    # initialize ПЛЮС полный сброс fluent-хвостов (gradient/icon/cursor/
    # min_size/rounding/vertical/icon_trailing/icon_size/image_texture).
    def reset(text : String, id : String? = nil, style : String? = nil) : Nil
      @text = text
      @id_name = id
      @class_name = style
      @gradient = nil
      @icon = nil
      @icon_svg = nil
      @image_texture = nil
      @cursor = nil
      @vertical = false
      @icon_trailing = false
      @icon_size = nil
      @min_size = nil
      @rounding = nil
    end

    # ReusableObject: симметрично reset — все поля в дефолт.
    def clear! : Nil
      reset("", nil)
    end

    # egui `Button::min_size` — the button never shrinks below this
    # (text stays centered inside); the hook behind `Ui#big_button`.
    def min_size(size : Vec2) : self
      @min_size = size
      self
    end

    @min_size : Vec2?
    @rounding : Float64?

    # Corner rounding override (points); nil keeps the class default
    # (4 px). `height / 2` turns the button into a pill/oval.
    def rounding(r : Float64) : self
      @rounding = r
      self
    end

    def style_class : String?
      @class_name || "button"
    end

    # Every key #ui reads: the common button set plus the box-model
    # and 3D-bevel/shadow extras (see `default_theme.cr` for the
    # defaults). Declared here — the inspector renders what it's told.
    def style_properties : Array(StyleProp)
      props = StyleProps.buttonlike + StyleProps.sizable + [
        StyleProp.new("padding", :box),
        StyleProp.new("rounding", :number, fallback: 4.0, min: 0.0),
        # CSS-transform-like zoom (state-aware, transition/spring
        # animated — see #ui): the painted box and its content grow or
        # shrink around the rect's center; the interact rect (hit area)
        # keeps its logical size.
        StyleProp.new("scale", :number, fallback: 1.0, min: 0.1,
          states: true),
        StyleProp.new("bevel_light", :color, states: true),
        StyleProp.new("bevel_dark", :color, states: true),
        StyleProp.new("shadow.color", :color, states: true),
        StyleProp.new("shadow.blur", :number, min: 0.0),
        StyleProp.new("shadow.x", :number),
        StyleProp.new("shadow.y", :number),
        StyleProp.new("shadow.inset", :bool, states: true),
      ]
      # A built-in `#gradient` is the live default of BOTH stops: the
      # inspector shows (and seeds edits from) the colors actually
      # painted while the cascade leaves the keys unset — the fallback
      # beats the generic theme slot.
      if (g = @gradient)
        props = props.map do |p|
          case p.key
          when "background"  then p.with_fallback(g[0])
          when "background2" then p.with_fallback(g[1])
          else                    p
          end
        end
      end
      props
    end

    def inspector_label : String?
      @text
    end

    # CSS `cursor` style for this button — the icon the mouse shows
    # while hovering it (default: `style.visuals.interact_cursor`).
    def cursor(icon : CursorIcon) : self
      @cursor = icon
      self
    end

    # Vertical gradient fill (top c1 → bottom c2); overrides the plain
    # state fill.
    def gradient(c1 : Color32, c2 : Color32) : self
      @gradient = {c1, c2}
      self
    end

    # Vertical layout: the icon sits above the label (both centered in
    # the button) — the square-tile idiom; in this mode the icon takes
    # its size from `#icon_size` when given, else the label's line
    # height (the horizontal default).
    def vertical(flag : Bool = true) : self
      @vertical = flag
      self
    end

    # Explicit icon size in points; without it the icon is a
    # glyph-height square (the text's line height).
    def icon_size(s : Float64) : self
      @icon_size = s
      self
    end

    # A vector icon from `Icons::NAMES`, drawn left of the text.
    def icon(name : Symbol) : self
      @icon = name
      self
    end

    # An SVG icon (e.g. `Icon.from_file(:lucide, :save, tint: fg)`),
    # drawn left of the text; takes precedence over the `Symbol`
    # vector icon, below a raster texture.
    def icon(svg : Svg) : self
      @icon_svg = svg
      self
    end

    # An SVG icon drawn RIGHT of the text — the trailing-arrow idiom
    # ("Next ›"). Overrides `#icon`'s leading icon.
    def icon_trailing(svg : Svg) : self
      @icon_svg = svg
      @icon_trailing = true
      self
    end

    # A raster icon: texture drawn left of the text (phase 6; takes
    # precedence over the vector icon).
    def image_texture(texture_id : UInt64) : self
      @image_texture = texture_id
      self
    end

    # Retained paint (see paint_cache.cr): everything Button#ui's
    # output depends on — content fields, the resolved style bags
    # (identity: class set, state, rule revisions), the base style,
    # the inline WidgetStyle (value hash) and the constraint the
    # label truncates against (available width; `fonts.fit`). Hover
    # and active enter via the state bag chosen from
    # Memory#interaction_state — the deterministic mirror of this
    # frame's verdict.
    def paint_cache_key(ui : Ui)
      id = cache_id(ui)
      state = ui.ctx.memory.interaction_state(id)
      base = style_vars(ui, id)
      stated = state.nil? ? base : style_vars(ui, id, state)
      ({"button", @text, @icon, @icon_trailing, @vertical, @min_size,
       @rounding, @gradient, @cursor, @icon_size, @image_texture,
       @icon_svg.try(&.object_id), @style_override.try(&.hash),
       ui.available_width, base.object_id, stated.object_id,
       ui.style.object_id}).hash
    end

    # The one non-paint side effect of #ui: the hover cursor.
    def cache_replay(ui : Ui, response : Response) : Response
      if response.hovered? && (cursor = @cursor)
        ui.ctx.set_cursor_icon(cursor)
      end
      response
    end

    def ui(ui : Ui) : Response
      sense = Sense.click | Sense::Focusable
      id = resolve_id(ui)

      # Full cascade (theme → button class rules → per-widget `#style`
      # → inspector per-element override): see `default_theme.cr` for
      # the class defaults. Sizing uses the state-less style; the
      # state only picks colors, re-resolved after the interaction
      # verdict.
      class_vars = Egui::Bench.span("Button#style") { style_vars(ui, id) }
      style = Egui::Bench.span("Button#style") do
        effective_style(ui, id, class_vars)
      end

      # Per-side padding box; falls back to Spacing#button_padding
      # (symmetric) when the class leaves it unset.
      bp = style.spacing.button_padding
      pad = class_vars.box?("padding") ||
            StyleBox.new(bp.y, bp.x, bp.y, bp.x)

      font_size = style.font_size
      # Weight goes through the real axis (a cut face when the family
      # has one) — measure and draw share the resolved stack.
      fonts, face_family, face_bold = ui.ctx.fonts_for_weight(
        style.font_family, style.font_weight, false)
      text_size = Egui::Bench.span("Button#measure") do
        fonts.measure_cached(@text, font_size)
      end
      # An icon-only button (empty label) still needs a glyph-height
      # box: `measure("")` is zero and would collapse the icon to
      # nothing. Fall back to the estimated line height.
      glyph_h = text_size.y > 0.0 ? text_size.y : font_size * Fonts::LINE_H_FACTOR
      # Icon presence up front: the natural size (both layouts) and the
      # content block below share it. The icon is a square of the
      # explicit `#icon_size`, else the label's line height.
      has_icon = ((tex0 = @image_texture) && !tex0.zero?) ||
                 @icon_svg.is_a?(Svg) ||
                 ((name0 = @icon) && Icons::NAMES.includes?(name0))
      icon_h = has_icon ? (@icon_size || glyph_h) : 0.0
      # The icon→text gap exists only between a real icon and a
      # non-empty label — without an icon there is nothing to gap, and
      # a phantom advance would push the text off-center.
      gap = has_icon && !@text.empty? ? style.spacing.icon_spacing : 0.0
      if @vertical
        # Square tile: the icon stacks ABOVE the label, so the icon
        # grows the HEIGHT and the width is the wider of the two.
        size = Vec2.new({text_size.x, icon_h}.max + pad.horizontal,
          icon_h + gap + {text_size.y, glyph_h}.max + pad.vertical)
      else
        size = Vec2.new(text_size.x + icon_h + gap + pad.horizontal,
          {text_size.y, glyph_h}.max + pad.vertical)
      end
      # Size floor: the button's own `min_size:` when given, else the
      # global default (Ui::DEFAULT_WIDGET_SIZE) — content may grow the
      # button larger, but its size never collapses to zero.
      ms = @min_size || Vec2.new(Ui::DEFAULT_WIDGET_SIZE, Ui::DEFAULT_WIDGET_SIZE)
      size = Vec2.new({size.x, ms.x}.max, {size.y, ms.y}.max)

      # Responsive size keys (`width`/`min_width`/`max_width`… —
      # points, `%` of the containing Ui, vw/vh/vmin/vmax, rem) are
      # the last word on each axis, after content and min_size floor.
      # `transition.width` animates the declared size between targets.
      size = styled_size(size, class_vars, ui, id)

      # CSS flexbox §4.5 automatic minimum: the label never reflows,
      # so this pre-allocation size is the item's shrink floor — the
      # flex distribution reads it off the measure cell and never
      # hands the button a slot too small for its content (the row
      # overflows instead, like a browser). See Ui#record_flex_item_min.
      ui.record_flex_item_min(size)

      rect = ui.allocate_at_least(size)
      response = Egui::Bench.span("Button#interact") { ui.interact(rect, id, sense) }
      if response.hovered? && (cursor = @cursor)
        ui.ctx.set_cursor_icon(cursor)
      end

      # CSS-like state resolution: ONE `background` key whose value for
      # the widget's live state comes from the cascade (inline `#style`
      # → element override → class base/:hover/:active rules → theme
      # slots) — see `Widget#background_color`. The stroke rides the
      # SAME order (`Widget#cascade_color`): inline beats a
      # `button:hover { stroke }` rule like CSS `style="…"`.
      state = response.active? ? "active" : response.hovered? ? "hover" : nil
      state_vars = Egui::Bench.span("Button#state") { style_vars(ui, id, state) }
      # CSS-transform-like `scale` (state-aware, animated by a
      # `transition`/spring in the same bag): everything PAINTED zooms
      # around the rect's center — the background box, the icon box and
      # the text position (glyphs keep their baked size). The interact
      # rect (hit area) keeps its logical size, so a zoomed button never
      # steals clicks from its neighbors.
      scale = transition_scalar("scale", state_vars.f64("scale", 1.0),
        state_vars, ui, id)
      saved_clip = ui.painter.clip
      if scale != 1.0
        c = rect.center
        hw = rect.width * scale / 2.0
        hh = rect.height * scale / 2.0
        box = Rect.new(Pos2.new(c.x - hw, c.y - hh), Pos2.new(c.x + hw, c.y + hh))
        ui.painter.clip = saved_clip.expand(
          {(rect.width * (scale - 1.0)).abs,
           (rect.height * (scale - 1.0)).abs}.max / 2.0)
      else
        box = rect
      end
      fill = Egui::Bench.span("Button#state") do
        background_color(ui, id, state,
          response.hovered?, response.active?)
      end
      stroke_color = cascade_color("stroke", ui, id, state,
        style.visuals.button_stroke)
      stroke_color = transition_color("stroke", stroke_color,
        state_vars, ui, id)
      # Per-side borders (`stroke_width.top: 0`, `stroke.left: 3` …)
      # from the same state bag; nil keeps the uniform 1px stroke.
      sides = state_vars.stroke_sides?(stroke_color, 1.0)
      # 3D bevel (Win95-style raised box): `bevel_light`/`bevel_dark`
      # keys, read from the SAME state bag as the fill — a
      # `button:active` rule swapping the two colors sinks the box.
      # The class `rounding` key replaces the hardcoded 4 px default;
      # the "capsule" keyword (ecss) gives the pill look at any size
      # (`StyleVars#rounding_px`). With a `scale` the rounding zooms
      # with the box (a circle stays a circle).
      # The `shadow.*` keys (a CSS box-shadow, `StyleVars#shadow?`) draw
      # through the state overlay too: outset UNDER the fill, inset over
      # it — `button:active { shadow.inset }` is the bootstrap pressed
      # look.
      rounding = (@rounding ||
                  state_vars.rounding_px("rounding", rect, 4.0)) * scale
      # Per-corner rounding (CSS `border-radius: 0 8 16 2`): rides the
      # same key — nil keeps the uniform path (and the shadow below on
      # `rounding`, the largest fit corner).
      corners = @rounding ? nil : state_vars.rounding_corners?("rounding", box)
      shadow = state_vars.shadow?
      if shadow && !shadow.inset?
        ui.painter.box_shadow(box, shadow.color, blur: shadow.blur,
          rounding: rounding, spread: shadow.spread, offset: shadow.offset)
      end
      bevel_light = state_vars.color?("bevel_light")
      bevel_dark = state_vars.color?("bevel_dark")
      # `background-gradient` (a full CSS-like gradient — linear/radial,
      # any angle, any stops) has PRIORITY over background2 and the
      # built-in `#gradient(c1, c2)`: it is the explicit sheet value.
      # Not transition-animated in v1 — a state switch snaps.
      if (bg_grad = state_vars.gradient?("background-gradient"))
        ui.painter.rect(box, rounding: rounding, gradient: bg_grad,
          stroke_color: stroke_color, stroke_width: 1.0,
          stroke_sides: sides, corners: corners)
      # The legacy vertical gradient — the second stop has two sources:
      # an explicit `background2` in the state bag (class rule or
      # inspector override, per state like `background`), or the
      # built-in `#gradient(c1, c2)` whose stops are the DEFAULTS (a
      # class rule must not recolor its top — the user-agent theme
      # itself sets `button { background }` and would wash the top stop
      # out for every gradient button; the built-in also yields to the
      # plain state fill while pressed).
      elsif (bg2 = state_vars.color?("background2"))
        ui.painter.rect(box, rounding: rounding, fill: fill, fill2: bg2,
          stroke_color: stroke_color, stroke_width: 1.0,
          stroke_sides: sides, corners: corners)
      elsif (grad = @gradient) && !response.active?
        own = @style_override.try(&.background) ||
              ui.ctx.id_style_state_vars(id, state)
                .try(&.color?("background"))
        top = own ? fill : grad[0]
        ui.painter.rect(box, rounding: rounding, fill: top, fill2: grad[1],
          stroke_color: stroke_color, stroke_width: 1.0,
          stroke_sides: sides, corners: corners)
      elsif bevel_light && bevel_dark
        ui.painter.rect(box, rounding: rounding, fill: fill,
          corners: corners)
        # Raised bevel: light on the top/left, dark on the bottom/right.
        ui.painter.line(box.min + Vec2.new(0.0, 0.5),
          Pos2.new(box.max.x, box.min.y + 0.5), 1.0, bevel_light)
        ui.painter.line(box.min + Vec2.new(0.5, 0.0),
          Pos2.new(box.min.x + 0.5, box.max.y), 1.0, bevel_light)
        ui.painter.line(Pos2.new(box.max.x - 0.5, box.min.y),
          Pos2.new(box.max.x - 0.5, box.max.y), 1.0, bevel_dark)
        ui.painter.line(Pos2.new(box.min.x, box.max.y - 0.5),
          Pos2.new(box.max.x, box.max.y - 0.5), 1.0, bevel_dark)
      else
        ui.painter.rect(box, rounding: rounding, fill: fill,
          stroke_color: stroke_color, stroke_width: 1.0,
          stroke_sides: sides, corners: corners)
      end
      if shadow && shadow.inset?
        ui.painter.box_shadow(box, shadow.color, blur: shadow.blur,
          rounding: rounding, spread: shadow.spread, offset: shadow.offset,
          inset: true)
      end

      # Content: optional icon + centered text. Horizontal layout packs
      # the block [icon | gap | label] left-to-right and centers it in
      # the content box; `#vertical` stacks it [icon / gap / label]
      # top-to-bottom instead. When the cell is TIGHTER than the
      # natural size (#add_sized hard-clamps to the region's max rect
      # — e.g. a fixed-size tile at a panel edge), the block centers in
      # the whole rect so the glyph stays inside instead of spilling
      # past the edge into the clip. A host clamp may also force the
      # label to truncate (`fonts.fit`) to what fits.
      max_text_w = if @vertical
        {rect.width - pad.horizontal, 0.0}.max
      else
        {rect.width - pad.horizontal - icon_h - gap, 0.0}.max
      end
      label = @text.empty? ? @text : fonts.fit(@text, font_size, max_text_w)
      label_size = label.same?(@text) ? text_size :
                   fonts.measure_cached(label, font_size)

      icon_box : Rect? = nil
      pos : Pos2
      if @vertical
        block_h = icon_h + gap + label_size.y
        slack = (rect.height - pad.vertical) - block_h
        block_top = slack >= 0.0 ? rect.top + pad.top + slack / 2.0
                                 : rect.top + (rect.height - block_h) / 2.0
        cx = rect.center.x
        if has_icon
          icon_box = Rect.from_min_size(
            Pos2.new(cx - icon_h / 2.0, block_top),
            Vec2.new(icon_h, icon_h))
        end
        pos = Pos2.new(cx - label_size.x / 2.0,
          block_top + icon_h + gap + label_size.y / 2.0)
      else
        block_w = icon_h + gap + label_size.x
        slack = (rect.width - pad.horizontal) - block_w
        block_left = if slack >= 0.0
          rect.left + pad.left + slack / 2.0
        else
          rect.left + (rect.width - block_w) / 2.0
        end
        if has_icon && @icon_trailing
          # Trailing icon: label first, the glyph after it.
          icon_box = Rect.from_min_size(
            Pos2.new(block_left + label_size.x + gap,
              rect.center.y - icon_h / 2.0),
            Vec2.new(icon_h, icon_h))
          pos = Pos2.new(block_left, rect.center.y)
        else
          if has_icon
            icon_box = Rect.from_min_size(
              Pos2.new(block_left, rect.center.y - icon_h / 2.0),
              Vec2.new(icon_h, icon_h))
          end
          pos = Pos2.new(block_left + icon_h + gap, rect.center.y)
        end
      end
      if scale != 1.0
        # Content zooms around the rect's center with the box: the icon
        # box grows (glyphs and boxes scale geometrically — an Svg
        # re-rasterizes at any size), the text ANCHOR shifts but its
        # galley keeps the baked glyph size.
        c = rect.center
        if (b = icon_box)
          icon_box = Rect.from_min_size(
            Pos2.new(c.x + (b.min.x - c.x) * scale,
                     c.y + (b.min.y - c.y) * scale),
            Vec2.new(b.width * scale, b.height * scale))
        end
        pos = Pos2.new(c.x + (pos.x - c.x) * scale,
                       c.y + (pos.y - c.y) * scale)
      end
      if (b = icon_box) && (tex = @image_texture) && !tex.zero?
        ui.painter.image(b, tex)
      elsif (b = icon_box) && (svg = @icon_svg)
        svg.paint(ui, b)
      elsif (b = icon_box) && (name = @icon) && Icons::NAMES.includes?(name)
        Icons.draw(ui.painter, name, b, style.visuals.text_color)
      end
      # The label color rides the SAME cascade as the stroke
      # (`Widget#cascade_color`: inline `#style` → element override →
      # class rules → theme) — a `#style { text_color }` beats a class
      # rule like CSS `style="…"`.
      text_color = cascade_color("text_color", ui, id, state,
        style.visuals.text_color)
      ui.painter.text(pos, label, font_size, text_color,
        family: face_family, bold: face_bold)
      # A `scale` zoom opened a wider clip so the grown box paints past
      # the cell edge — close it back before anything else draws.
      ui.painter.clip = saved_clip

      response.paint_focus_ring
      response
    end
  end
end
