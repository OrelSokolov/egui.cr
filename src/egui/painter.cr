# The paint-list half of egui_upstream/crates/egui/src/painter.rs.
#
# Commands are tagged with the current layer (Order); within a layer,
# insertion order == paint order == stacking. `commands_in_layer_order`
# flattens back-to-front for the backend (egui GraphicLayers::drain).
#
# `add_noop` + `set` reproduce egui's `Frame` trick: reserve an index,
# lay out children, then back-patch the window background under them.

module Egui
  # One side of a per-side border: width 0 means the side is off
  # (CSS `border-style: none` for that side).
  struct SideStroke
    getter width : Float64
    getter color : Color32

    def initialize(@width : Float64, @color : Color32)
    end

    def on? : Bool
      @width > 0.0
    end
  end

  # CSS per-side borders (`border-width: 1 0 0 3`, `border-top-color`):
  # each side carries its own width and color. Built by
  # `StyleVars#stroke_sides?` from the `stroke_width.*` / `stroke.*`
  # keys (the scalar `stroke_width`/`stroke` are the all-sides
  # fallbacks), or by hand for `Ui#box(stroke_sides:)`.
  struct StrokeSides
    getter top : SideStroke
    getter right : SideStroke
    getter bottom : SideStroke
    getter left : SideStroke

    def initialize(@top : SideStroke, @right : SideStroke,
                   @bottom : SideStroke, @left : SideStroke)
    end

    # The wider of two adjacent sides — what a rounded corner join
    # draws when the two sides disagree (backends pick its color too).
    def self.wider(a : SideStroke, b : SideStroke) : SideStroke
      a.width >= b.width ? a : b
    end
  end

  # CSS per-corner rounding (`border-radius: 10px 10px 4px 4px`):
  # each corner of a filled rect gets its own radius. The two-rect
  # border algorithm needs this on the INNER rect — its corner radius
  # is the outer radius minus the adjacent border width, so the inner
  # curve stays inside the outer arc with no clipping at all.
  struct CornerRadii
    getter top_left : Float64
    getter top_right : Float64
    getter bottom_right : Float64
    getter bottom_left : Float64

    def initialize(@top_left = 0.0, @top_right = 0.0,
                   @bottom_right = 0.0, @bottom_left = 0.0)
    end

    def self.uniform(v : Float64) : self
      new(v, v, v, v)
    end

    def uniform? : Bool
      @top_left == @top_right == @bottom_right == @bottom_left
    end

    def max : Float64
      {@top_left, @top_right, @bottom_right, @bottom_left}.max
    end

    # Every radius grown by `d` outwards — the radius of a rect
    # expanded by `d` (the focus ring hugging the box's curve).
    def expanded(d : Float64) : self
      CornerRadii.new(@top_left + d, @top_right + d,
        @bottom_right + d, @bottom_left + d)
    end

    # Re-anchor arcs positioned at `from`'s corners onto `to`'s
    # corners (`to` ⊆ `from`): a corner region the smaller rect does
    # not reach into keeps a STRAIGHT edge (the arc belongs to the
    # box's corner — an interior command never touches it), one it
    # reaches into keeps the arc shrunk by the inset (the bite the
    # corner circle takes out of the smaller rect's edge; max of the
    # two axes, exact at both extremes — full inset 0 keeps r, an
    # inset ≥ r zeroes it). The renderers apply clip corners AT the
    # clip rect's own corners (raster #rounded_clip_contains?, sokol
    # #rounded_shape's stencil mask, both fit/clamp the radius to the
    # clip's short side), so bracket rewrites MUST re-anchor: writing
    # the box's radii onto a small interior clip made the backend fit
    # clamp them to half the clip's height — every text line and
    # selection band inside a rounded card drew as a capsule (the
    # semicircle clips on the mock screens).
    def repositioned(from : Rect, to : Rect) : CornerRadii
      in_l = to.min.x - from.min.x
      in_r = from.max.x - to.max.x
      in_t = to.min.y - from.min.y
      in_b = from.max.y - to.max.y
      CornerRadii.new(
        {@top_left - {in_l, in_t}.max, 0.0}.max,
        {@top_right - {in_r, in_t}.max, 0.0}.max,
        {@bottom_right - {in_r, in_b}.max, 0.0}.max,
        {@bottom_left - {in_l, in_b}.max, 0.0}.max)
    end

    # Per-corner maximum — how nested rounded-clip brackets merge
    # (Painter#clip_apply): a command already clipped by an inner
    # rounded shape that lands in an outer bracket keeps the tighter
    # corner of the two. Exact when only one of the shapes has radii;
    # an approximation when both do (the true intersection of two
    # rounded rects is not a rounded rect).
    def merge(other : CornerRadii) : CornerRadii
      CornerRadii.new(
        {@top_left, other.top_left}.max,
        {@top_right, other.top_right}.max,
        {@bottom_right, other.bottom_right}.max,
        {@bottom_left, other.bottom_left}.max)
    end

    # The CSS `border-radius` shorthand: 1-4 space-separated radii
    # (`px` optional), expanded per the standard — 1 → every corner,
    # 2 → TL/BR + TR/BL, 3 → TL + TR/BL + BR, 4 → TL TR BR BL
    # (clockwise from top-left). nil for anything else: the
    # elliptical `a / b` form has no ellipse primitive here, and a
    # percentage needs the rect that only the reader knows.
    def self.parse?(s : String) : CornerRadii?
      return nil if s.includes?('/')
      parts = s.split
      return nil unless parts.size.in?(1..4)
      nums = parts.map do |p|
        p = p[0...p.size - 2] if p.ends_with?("px")
        n = p.to_f64?
        n && n >= 0.0 ? n : nil
      end
      return nil if nums.any?(&.nil?)
      tl, tr, br, bl = case nums.size
        when 1 then {nums[0], nums[0], nums[0], nums[0]}
        when 2 then {nums[0], nums[1], nums[0], nums[1]}
        when 3 then {nums[0], nums[1], nums[2], nums[1]}
        else        {nums[0], nums[1], nums[2], nums[3]}
      end
      CornerRadii.new(tl.not_nil!, tr.not_nil!, br.not_nil!, bl.not_nil!)
    end

    # CSS corner-conflict resolution (Backgrounds & Borders §5.5):
    # when adjacent radii overlap along a side, ALL radii scale by
    # f = min(side / adjacent pair sum). For an oversized uniform
    # radius that is exactly the capsule clamp (min(w,h)/2) the
    # backends apply anyway; per-corner values get the standard's
    # proportional shrink instead of an independent per-corner clamp.
    # (A zero pair sum divides into Infinity, i.e. no constraint.)
    def fit(rect : Rect) : CornerRadii
      f = {rect.width / (@top_left + @top_right),
           rect.width / (@bottom_left + @bottom_right),
           rect.height / (@top_left + @bottom_left),
           rect.height / (@top_right + @bottom_right)}.min
      return self if f >= 1.0
      CornerRadii.new(@top_left * f, @top_right * f,
        @bottom_right * f, @bottom_left * f)
    end

    # The CSS shorthand spelling: a uniform radius collapses to one
    # number, otherwise the four corners clockwise from top-left.
    def to_s(io : IO) : Nil
      fmt = ->(v : Float64) { v % 1 == 0 ? v.to_i64.to_s : v.to_s }
      if uniform?
        io << fmt.call(@top_left)
      else
        io << fmt.call(@top_left) << ' ' << fmt.call(@top_right) << ' ' <<
          fmt.call(@bottom_right) << ' ' << fmt.call(@bottom_left)
      end
    end
  end

  struct RectCmd
    getter clip : Rect
    getter rect : Rect
    getter rounding : Float64
    # Per-corner rounding for the FILL: when set, each corner arcs
    # with its own radius (overrides `rounding` for the fill; the
    # uniform stroke path is per-corner too — only the per-side
    # `stroke_sides` path still reads `rounding`).
    getter corners : CornerRadii?
    getter fill : Color32?
    # Optional second fill color: when set, the fill becomes a vertical
    # gradient from `fill` (top) to `fill2` (bottom) — the backend
    # interpolates per-vertex (Gouraud).
    getter fill2 : Color32?
    getter stroke_color : Color32?
    getter stroke_width : Float64
    # Per-side borders: when set, each side carries its own width/color
    # and the uniform stroke pair above is ignored (it still carries
    # the fallback base for consumers reading the cmd). Painting goes
    # through the standard two-rect overlay — see
    # `.border_overlay_layers`.
    getter stroke_sides : StrokeSides?
    # Blend-off fill: OVERWRITE dst (rgb AND alpha) instead of blending
    # — see Painter#rect_replace.
    getter? replace : Bool
    # 135° gradient: fill→fill2 along the top-left→bottom-right diagonal
    # (CSS linear-gradient(135deg)); vertical when false.
    getter? diag : Bool
    # A full CSS-like gradient (`background-gradient`): when set, the
    # fill paint evaluates it per pixel (CPU) / per vertex (Gouraud)
    # instead of the flat `fill`/`fill2` pair. Geometry is relative to
    # `rect` (see `Gradient#color_at`), so it survives transforms.
    getter gradient : Gradient?
    # CSS `border-style`: how the uniform stroke re-styles (`:dashed`,
    # `:dotted`, `:double`, `:groove`, `:ridge`, `:inset`, `:outset`,
    # `:none`; `:solid` = the plain stroke). See
    # `.styled_stroke_commands` — the decomposition every backend
    # paints before its solid paths. Per-side borders ignore it.
    getter stroke_style : Symbol
    # Rounded-clip corner radii carried next to `clip` (see
    # Painter#clip_apply): nil = a plain rect clip, otherwise the
    # backends clip to `clip` rounded by these per-corner radii.
    # Set by the painter's subtree-clip brackets, never by callers.
    getter clip_corners : CornerRadii?
    # Stamped subtree affine (see TransformFrame#stamp): nil = geometry
    # is already at its final screen position.
    getter xform : Affine2?

    def initialize(@clip : Rect, @rect : Rect, @rounding : Float64,
                   @fill : Color32?, @stroke_color : Color32?,
                   @stroke_width : Float64, @fill2 : Color32? = nil,
                   @stroke_sides : StrokeSides? = nil,
                   @corners : CornerRadii? = nil,
                   @replace : Bool = false, @diag : Bool = false,
                   @gradient : Gradient? = nil,
                   @stroke_style : Symbol = :solid,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    # Copy with a replaced clip (and its corner radii) — what
    # Painter#clip_apply and the transform pass rewrite subtrees with.
    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      RectCmd.new(clip, @rect, @rounding, @fill, @stroke_color,
        @stroke_width, @fill2, @stroke_sides, @corners, @replace, @diag,
        @gradient, @stroke_style, clip_corners, @xform)
    end
  end

  # The framework's standard border algorithm (the `clipping` demo's
  # LEFT case): a bordered background is a pure OVERLAY of nested
  # rounded fills — no stroke geometry, no clip masks. The outer rect
  # carries the border color; the background rect sits on top, inset
  # by each side's width, its corner radius = outer radius − the
  # widest adjacent border, so the invariant inner + borders = outer
  # holds per axis and the inner curve stays inside the outer arc (a
  # border wider than the radius collapses to a square corner, like
  # CSS). Per-side colors layer the same way: each side's color fills
  # everything not yet revealed, the next inset uncovers its band, the
  # background uncovers the last side.
  #
  # Returns the fill-only RectCmds back-to-front, or nil when there is
  # nothing to decompose: no background under the border, or no side
  # actually on (those keep the plain stroke path — the uniform band /
  # per-side ring the backends tessellate directly).
  #
  # The result lives in a shared scratch: every caller consumes the
  # layers synchronously (feeds each to its painter and drops the
  # array), so the buffer is reused frame to frame instead of being
  # reborn per bordered rect — a fresh `[] of RectCmd` here regrew
  # ~1320 B per frame in the steady empty frame (caught by the alloc
  # log). NOT reentrant: the fill-only layers never recurse back into
  # this method, but a future caller that decomposes while iterating
  # another decomposition's result must take its own array.
  @@overlay_scratch = [] of RectCmd

  def self.border_overlay_layers(cmd : RectCmd) : Array(RectCmd)?
    sides = cmd.stroke_sides
    if !sides && (sc = cmd.stroke_color) && cmd.stroke_width > 0.0
      w = cmd.stroke_width
      sides = StrokeSides.new(
        SideStroke.new(w, sc), SideStroke.new(w, sc),
        SideStroke.new(w, sc), SideStroke.new(w, sc))
    end
    return nil unless sides
    # A side participates only when it is both wide enough and not
    # transparent — an alpha-0 border must not push the background in.
    return nil unless (sides.top.on? && sides.top.color.a > 0) ||
                      (sides.right.on? && sides.right.color.a > 0) ||
                      (sides.bottom.on? && sides.bottom.color.a > 0) ||
                      (sides.left.on? && sides.left.color.a > 0)
    # Symmetric guard for the background: an alpha-0 fill is NO
    # background (CSS `background: transparent` under a border — the
    # ring shows the page through). Without this the outer border
    # plate stays visible as a filled disk.
    fill = cmd.fill.try { |c| c.a > 0 ? c : nil }
    fill2 = cmd.fill2.try { |c| c.a > 0 ? c : nil }
    return nil unless fill || fill2 || cmd.gradient

    base = cmd.corners || CornerRadii.uniform(cmd.rounding)
    rect = cmd.rect
    tl = base.top_left
    tr = base.top_right
    br = base.bottom_right
    bl = base.bottom_left
    layers = @@overlay_scratch
    layers.clear

    # Primitive loops, no intermediate arrays: `seq.select + map + uniq`
    # used to allocate three arrays per bordered rect per frame (the
    # SideStroke rows in the alloc log).
    seq = {sides.top, sides.right, sides.bottom, sides.left}
    n_on = 0
    first_color : Egui::Color32? = nil
    all_same = true
    seq.each do |s|
      next unless s.on? && s.color.a > 0
      n_on += 1
      c = s.color
      first_color ||= c
      all_same = false if c != first_color
    end
    mono = n_on > 0 && all_same
    if mono
      # One border color: a single outer plate, then inset every side.
      if (l = overlay_layer(cmd, rect, base, first_color.not_nil!, nil, nil, false))
        layers << l
      end
    end
    # Top → right → bottom → left. With per-side colors each side
    # first fills everything not yet revealed in its color; the next
    # inset then uncovers its band (the background below uncovers the
    # final side). Insetting moves the edge in by the side's width and
    # clamps its two corner radii to base − width — concentric with
    # the outer arc under a uniform border, the CSS r − w collapse
    # when the width reaches the radius.
    seq.each_with_index do |s, i|
      next unless s.on? && s.color.a > 0
      unless mono
        if (l = overlay_layer(cmd, rect,
              CornerRadii.new(tl, tr, br, bl), s.color, nil, nil, false))
          layers << l
        end
      end
      case i
      when 0 # top
        rect = Rect.new(Pos2.new(rect.min.x, rect.min.y + s.width), rect.max)
        tl = {tl, {base.top_left - s.width, 0.0}.max}.min
        tr = {tr, {base.top_right - s.width, 0.0}.max}.min
      when 1 # right
        rect = Rect.new(rect.min, Pos2.new(rect.max.x - s.width, rect.max.y))
        tr = {tr, {base.top_right - s.width, 0.0}.max}.min
        br = {br, {base.bottom_right - s.width, 0.0}.max}.min
      when 2 # bottom
        rect = Rect.new(rect.min, Pos2.new(rect.max.x, rect.max.y - s.width))
        br = {br, {base.bottom_right - s.width, 0.0}.max}.min
        bl = {bl, {base.bottom_left - s.width, 0.0}.max}.min
      when 3 # left
        rect = Rect.new(Pos2.new(rect.min.x + s.width, rect.min.y), rect.max)
        tl = {tl, {base.top_left - s.width, 0.0}.max}.min
        bl = {bl, {base.bottom_left - s.width, 0.0}.max}.min
      end
    end

    # The background: the original fill inside every border band, its
    # corner radii already shrunk by the adjacent insets above.
    if (l = overlay_layer(cmd, rect, CornerRadii.new(tl, tr, br, bl),
          cmd.fill, cmd.fill2, cmd.gradient, cmd.diag?))
      layers << l
    end
    layers.empty? ? nil : layers
  end

  # One overlay layer as a fill-only RectCmd (nil when degenerate).
  # A uniform radius rides the scalar `rounding` slot so every backend
  # takes its existing uniform path; per-corner values go via `corners`.
  private def self.overlay_layer(cmd : RectCmd, rect : Rect, c : CornerRadii,
                                 fill : Color32?, fill2 : Color32?,
                                 grad : Gradient?, diag : Bool) : RectCmd?
    return nil if rect.width <= 0.0 || rect.height <= 0.0
    if c.uniform?
      RectCmd.new(cmd.clip, rect, {c.top_left, 0.0}.max, fill, nil, 0.0,
        fill2, nil, nil, cmd.replace?, diag, gradient: grad)
    else
      RectCmd.new(cmd.clip, rect, 0.0, fill, nil, 0.0,
        fill2, nil, c, cmd.replace?, diag, gradient: grad)
    end
  end

  # CSS `border-style` — the styled uniform stroke decomposed into
  # paint primitives every backend already draws:
  #
  # * `dashed`/`dotted` walk the rounded perimeter as a dense polyline
  #   (corner arcs in short chords) — dashes become LineCmd segments
  #   (the browser's 3:1 dash:gap scaled by the border width), dots
  #   become CircleCmd discs (diameter = border width, period 2w);
  # * `double`/`groove`/`ridge`/`inset`/`outset` become stroke-only
  #   ring RectCmds at the CSS band positions (double: two w/3 lines
  #   with a w/3 gap; groove/ridge: outer/inner half-bands in the
  #   light/dark variants of the border color; inset/outset: one ring
  #   with light top/left and dark bottom/right sides — outset — or
  #   the reverse), painted by the backends' native solid/per-side
  #   stroke paths;
  # * `none` paints nothing but keeps the fill (an empty array).
  #
  # The line-style centerline sits w/2 inside the outline (the CSS
  # two-rect border model — the band between the outer edge and the
  # deflated background), corner radii shrink by the same inset
  # (collapsing to square like CSS when the width eats the radius).
  # Nil when there is nothing to decompose (solid style, per-side
  # borders, no stroke, or a stamped transform the raw segments would
  # lose) — the caller falls through to the solid stroke paths.
  def self.styled_stroke_commands(cmd : RectCmd) : Array(PaintCmd)?
    return nil unless cmd.stroke_sides.nil? && cmd.xform.nil?
    return nil unless (sc = cmd.stroke_color) && cmd.stroke_width > 0.0
    style = cmd.stroke_style
    return nil unless {:none, :hidden, :dashed, :dotted, :double,
                       :groove, :ridge, :inset, :outset}.includes?(style)
    return [] of PaintCmd if style.in?(:none, :hidden)
    w = cmd.stroke_width
    r = cmd.rect
    return nil if r.width <= w || r.height <= w
    base = cmd.corners || CornerRadii.uniform(cmd.rounding)

    case style
    when :dashed
      pts = border_centerline(r, base, w / 2.0)
      pattern_lines(pts, cmd.clip, 3.0 * w, w, w, sc)
        .map(&.as(PaintCmd))
    when :dotted
      pts = border_centerline(r, base, w / 2.0)
      dot_commands(pts, cmd.clip, w, sc)
    when :double
      [stroke_ring(cmd, base, w / 6.0, w / 3.0, sc),
       stroke_ring(cmd, base, 5.0 * w / 6.0, w / 3.0, sc)]
        .compact.map(&.as(PaintCmd))
    when :groove, :ridge
      # The 3D pair: two half-width bands in the light/dark variants
      # of the border color — groove carves (dark outer), ridge raises
      # (light outer).
      light = sc.lerp(Color32.rgb(255, 255, 255), 0.35)
      dark = sc.lerp(Color32.rgb(0, 0, 0), 0.35)
      outer, inner = style == :groove ? {dark, light} : {light, dark}
      [stroke_ring(cmd, base, w / 4.0, w / 2.0, outer),
       stroke_ring(cmd, base, 3.0 * w / 4.0, w / 2.0, inner)]
        .select(RectCmd).map(&.as(PaintCmd))
    else # :inset / :outset
      # One full-width ring, lit top/left and shadowed bottom/right —
      # outset raises, inset sunks (the button 3D pair).
      light = sc.lerp(Color32.rgb(255, 255, 255), 0.35)
      dark = sc.lerp(Color32.rgb(0, 0, 0), 0.35)
      tl, br = style == :outset ? {light, dark} : {dark, light}
      stroke_ring(cmd, base, w / 2.0, w, tl, br)
        .try { |ring| [ring.as(PaintCmd)] } || [] of PaintCmd
    end
  end

  # The rounded-rect perimeter at `inset` from the box edge — a
  # clockwise closed polyline starting on the top edge, corner arcs in
  # ≤2px chords: the shared centerline walker of the dashed/dotted
  # decomposition (a dash or dot crossing a corner becomes several
  # collinear pieces that render seamlessly).
  private def self.border_centerline(r : Rect, base : CornerRadii,
                                     inset : Float64) : Array(Pos2)
    ir = Rect.from_min_size(
      Pos2.new(r.min.x + inset, r.min.y + inset),
      Vec2.new(r.width - inset * 2.0, r.height - inset * 2.0))
    tl = {base.top_left - inset, 0.0}.max
    tr = {base.top_right - inset, 0.0}.max
    br = {base.bottom_right - inset, 0.0}.max
    bl = {base.bottom_left - inset, 0.0}.max
    pts = [] of Pos2
    arc = ->(cx : Float64, cy : Float64, rad : Float64,
             a0 : Float64, a1 : Float64) do
      steps = {((a1 - a0).abs * rad / 2.0).ceil.to_i, 2}.max
      (1..steps).each do |i|
        a = a0 + (a1 - a0) * i / steps
        pts << Pos2.new(cx + rad * Math.cos(a), cy + rad * Math.sin(a))
      end
    end
    pts << Pos2.new(ir.left + tl, ir.top)
    pts << Pos2.new(ir.right - tr, ir.top)
    arc.call(ir.right - tr, ir.top + tr, tr, -Math::PI / 2, 0.0)
    pts << Pos2.new(ir.right, ir.bottom - br)
    arc.call(ir.right - br, ir.bottom - br, br, 0.0, Math::PI / 2)
    pts << Pos2.new(ir.left + bl, ir.bottom)
    arc.call(ir.left + bl, ir.bottom - bl, bl, Math::PI / 2, Math::PI)
    pts << Pos2.new(ir.left, ir.top + tl)
    arc.call(ir.left + tl, ir.top + tl, tl, Math::PI, Math::PI * 1.5)
    pts << pts.first
    pts
  end

  # Walk a closed polyline with an on/off pattern, one LineCmd per
  # dash piece, every piece clipped to the segments it crosses.
  private def self.pattern_lines(pts : Array(Pos2), clip : Rect,
                                 dash : Float64, gap : Float64,
                                 width : Float64,
                                 color : Color32) : Array(LineCmd)
    segs = [] of LineCmd
    on = true
    remain = dash
    (pts.size - 1).times do |i|
      p1 = pts[i]
      p2 = pts[i + 1]
      dx = p2.x - p1.x
      dy = p2.y - p1.y
      len = Math.sqrt(dx * dx + dy * dy)
      next if len < 1e-9
      s0 = 0.0
      while s0 < len - 1e-9
        take = {remain, len - s0}.min
        if on && take > 1e-9
          segs << LineCmd.new(clip,
            Pos2.new(p1.x + dx * s0 / len, p1.y + dy * s0 / len),
            Pos2.new(p1.x + dx * (s0 + take) / len,
              p1.y + dy * (s0 + take) / len),
            width, color)
        end
        s0 += take
        remain -= take
        if remain <= 1e-9
          on = !on
          remain = on ? dash : gap
        end
      end
    end
    segs
  end

  # `border-style: dotted` — round discs of the border width spaced
  # one width apart (period 2w), placed along the closed polyline.
  private def self.dot_commands(pts : Array(Pos2), clip : Rect,
                                w : Float64, color : Color32) : Array(PaintCmd)
    spacing = 2.0 * w
    dots = [] of PaintCmd
    travelled = 0.0
    next_dot = 0.0
    (pts.size - 1).times do |i|
      p1 = pts[i]
      p2 = pts[i + 1]
      dx = p2.x - p1.x
      dy = p2.y - p1.y
      len = Math.sqrt(dx * dx + dy * dy)
      next if len < 1e-9
      while next_dot <= travelled + len + 1e-9
        t = ((next_dot - travelled) / len).clamp(0.0, 1.0)
        dots << CircleCmd.new(clip,
          Pos2.new(p1.x + dx * t, p1.y + dy * t),
          w / 2.0, color, nil, 0.0)
        next_dot += spacing
      end
      travelled += len
    end
    dots
  end

  # A stroke-only ring RectCmd at `d` inside the box edge, width `t`:
  # `br` nil = a uniform `tl`-colored ring (double/groove/ridge),
  # otherwise the 3D per-side split — top/left in `tl`, bottom/right
  # in `br` (inset/outset, painted by the backends' per-side path).
  # The rect deflates by `d`, corner radii shrink by the same inset
  # (collapsing to square, like CSS); nil when the deflated rect is
  # degenerate.
  private def self.stroke_ring(cmd : RectCmd, base : CornerRadii,
                               d : Float64, t : Float64,
                               tl : Color32, br : Color32? = nil) : RectCmd?
    r = cmd.rect
    return nil if r.width <= d * 2.0 || r.height <= d * 2.0
    inner = Rect.from_min_size(Pos2.new(r.min.x + d, r.min.y + d),
      Vec2.new(r.width - d * 2.0, r.height - d * 2.0))
    rad = CornerRadii.new({base.top_left - d, 0.0}.max,
      {base.top_right - d, 0.0}.max, {base.bottom_right - d, 0.0}.max,
      {base.bottom_left - d, 0.0}.max)
    sides = br ? StrokeSides.new(
      SideStroke.new(t, tl), SideStroke.new(t, br.not_nil!),
      SideStroke.new(t, br.not_nil!), SideStroke.new(t, tl)) : nil
    RectCmd.new(cmd.clip, inner, rad.uniform? ? rad.top_left : 0.0,
      nil, br ? nil : tl, t, stroke_sides: sides,
      corners: rad.uniform? ? nil : rad)
  end

  struct TextCmd
    getter clip : Rect
    getter pos : Pos2
    getter text : String
    getter size : Float64
    getter color : Color32
    # Named font family the text draws through
    # (`Context#fonts_for`): nil = the primary stack (so every
    # pre-existing command is unaffected), "monospace" → the mono
    # stack, any registered name (`Sokol.register_font`) → that stack.
    getter family : String?
    # Real variant faces: bold/italic shift the primary stack to its
    # installed variant (`Context#fonts_for` — a missing variant draws
    # the base face's own glyphs, no emulation).
    getter? bold : Bool
    getter? italic : Bool
    # Per-text tracking (CSS `letter-spacing`, px between glyphs): nil
    # inherits the font stack's global `letter_spacing` property, a
    # number overrides it for this one run. Measurement must pass the
    # same value (`Fonts#with_letter_spacing`) or centered/right-
    # aligned text drifts off its slot.
    getter letter_spacing : Float64?
    # Per-text word gap (CSS `word-spacing`, px after each space):
    # same nil/override contract as `letter_spacing`.
    getter word_spacing : Float64?
    getter clip_corners : CornerRadii?
    getter xform : Affine2?

    def initialize(@clip : Rect, @pos : Pos2, @text : String,
                   @size : Float64, @color : Color32, @family : String? = nil,
                   @bold : Bool = false, @italic : Bool = false,
                   @letter_spacing : Float64? = nil,
                   @word_spacing : Float64? = nil,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      TextCmd.new(clip, @pos, @text, @size, @color, @family, bold?,
        italic?, @letter_spacing, @word_spacing, clip_corners, @xform)
    end
  end

  # egui `epaint::CircleShape` — filled disc and/or stroked ring.
  struct CircleCmd
    getter clip : Rect
    getter center : Pos2
    getter radius : Float64
    getter fill : Color32?
    getter stroke : Color32?
    getter stroke_width : Float64
    getter clip_corners : CornerRadii?
    getter xform : Affine2?

    def initialize(@clip : Rect, @center : Pos2, @radius : Float64,
                   @fill : Color32?, @stroke : Color32?,
                   @stroke_width : Float64,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      CircleCmd.new(clip, @center, @radius, @fill, @stroke,
        @stroke_width, clip_corners, @xform)
    end
  end

  # egui `epaint::PathShape` reduced to a straight segment with a stroke
  # width (the tessellator turns strokes into quads; we do the same in
  # the backend).
  struct LineCmd
    getter clip : Rect
    getter p1 : Pos2
    getter p2 : Pos2
    getter width : Float64
    getter color : Color32
    getter clip_corners : CornerRadii?
    getter xform : Affine2?

    def initialize(@clip : Rect, @p1 : Pos2, @p2 : Pos2,
                   @width : Float64, @color : Color32,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      LineCmd.new(clip, @p1, @p2, @width, @color, clip_corners, @xform)
    end
  end

  # One filled triangle (egui `epaint::Mesh` reduced to a primitive):
  # the building block for shapes composed of straight edges — the
  # slider's pentagon handle paints its roof as one of these.
  struct TriCmd
    getter clip : Rect
    getter a : Pos2
    getter b : Pos2
    getter c : Pos2
    getter fill : Color32
    getter clip_corners : CornerRadii?
    getter xform : Affine2?

    def initialize(@clip : Rect, @a : Pos2, @b : Pos2, @c : Pos2,
                   @fill : Color32, @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      TriCmd.new(clip, @a, @b, @c, @fill, clip_corners, @xform)
    end
  end

  # Circular arc (egui `epaint` arc paths; used by Spinner and later the
  # color wheel). Angles in radians, clockwise from the +x axis.
  struct ArcCmd
    getter clip : Rect
    getter center : Pos2
    getter radius : Float64
    getter start_angle : Float64
    getter end_angle : Float64
    getter width : Float64
    getter color : Color32
    getter clip_corners : CornerRadii?
    getter xform : Affine2?

    def initialize(@clip : Rect, @center : Pos2, @radius : Float64,
                   @start_angle : Float64, @end_angle : Float64,
                   @width : Float64, @color : Color32,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      ArcCmd.new(clip, @center, @radius, @start_angle, @end_angle,
        @width, @color, clip_corners, @xform)
    end
  end

  # Textured quad (egui `epaint::ImageShape`): `rect` on screen, `uv`
  # maps into the texture (0..1, origin top-left), `tint` multiplies.
  # Texture handles come from a TextureRegistry (backend-owned).
  # `nearest` picks point sampling — pixel-art surfaces (a Paint
  # canvas) must not blur under fractional scaling.
  struct ImageCmd
    getter clip : Rect
    getter rect : Rect
    getter uv : Rect
    getter texture_id : UInt64
    getter tint : Color32
    getter? nearest : Bool
    # CSS `filter: blur(Rpt)`: Gaussian blur of the drawn picture (the
    # 9×9-tap kernel in the backends' blur pipelines; NOT
    # backdrop-filter — the framebuffer is never read back, the SOURCE
    # texture is what blurs). 0 = the plain image quad.
    getter blur : Float64
    getter clip_corners : CornerRadii?
    getter xform : Affine2?
    # CSS `background-image` tiling (the box background layer): `tile`
    # is the per-tile size in points — the cmd's `uv` window draws into
    # each tile rect, repeated per `repeat` (:repeat, :repeat_x,
    # :repeat_y, :no_repeat) across `rect`, clipped as always. nil =
    # the plain stretched quad (every other ImageCmd use); the GPU
    # backends ignore it until they learn the pattern — the CPU raster
    # (the WPT reference) expands it.
    getter tile : Vec2?
    getter repeat : Symbol
    # The pattern anchor in points from `rect`'s top-left (CSS
    # `background-position`: keywords/percentages resolve to
    # fraction*(area-tile) at the box, lengths pass through). With
    # `tile_fixed` the anchor is in SCREEN coordinates instead and the
    # tile grid maps in screen space — CSS
    # `background-attachment: fixed` (the pattern is viewport-anchored,
    # clipped to the box; the GPU backends ignore it until they learn
    # the pattern — the CPU raster, the WPT reference, expands it).
    getter tile_pos : Vec2
    getter? tile_fixed : Bool

    def initialize(@clip : Rect, @rect : Rect, @uv : Rect,
                   @texture_id : UInt64, @tint : Color32,
                   @nearest : Bool = false,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil,
                   @blur : Float64 = 0.0,
                   @tile : Vec2? = nil, @repeat : Symbol = :repeat,
                   @tile_pos : Vec2 = Vec2.zero,
                   @tile_fixed : Bool = false)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      ImageCmd.new(clip, @rect, @uv, @texture_id, @tint, nearest?,
        clip_corners, @xform, @blur, @tile, @repeat, @tile_pos, tile_fixed?)
    end
  end

  # Zero-copy video quad (Vulkan backend): `texture_id` comes from the
  # driver's video-texture seam (dmabuf-imported decode planes), drawn by
  # the YUV→RGB video pipeline with the frame's colorimetry. Rect in
  # points, aspect already resolved by the caller.
  struct VideoCmd
    getter clip : Rect
    getter rect : Rect
    getter texture_id : UInt64
    # Quarter-turns of the CONTENT clockwise (0..3). The quad stays the
    # axis-aligned rect — the caller aspect-fits the swapped dims for
    # 90/270 — only the uv corners rotate (see sh_draw_video).
    getter rot : Int32

    def initialize(@clip : Rect, @rect : Rect, @texture_id : UInt64,
                   @rot : Int32 = 0)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      # rounded clips on video are not wired (scissor only)
      VideoCmd.new(clip, @rect, @texture_id, @rot)
    end
  end

  # One batched 3D mesh (egui-cr native — the Viewport3D primitive):
  # SoA-packed vertices (`x,y,z` f32 + `r,g,b,a` u8, 16 bytes each)
  # drawn through a depth-tested sgl pipeline under `mvp`
  # (projection × view × model, column-major Float32) mapped onto
  # `viewport` (points). `primitive` is :triangles or :lines; `blend`
  # picks the no-depth-write translucent pipeline over the opaque one.
  # The backend restores the default 2D pixel-space state afterwards, so
  # ordinary UI painted later is unaffected.
  struct Mesh3DCmd
    getter clip : Rect
    getter viewport : Rect
    getter mvp : StaticArray(Float32, 16)
    getter data : Bytes
    getter primitive : Symbol
    getter? blend : Bool
    getter clip_corners : CornerRadii?

    def initialize(@clip : Rect, @viewport : Rect,
                   @mvp : StaticArray(Float32, 16), @data : Bytes,
                   @primitive : Symbol, @blend : Bool = false,
                   @clip_corners : CornerRadii? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      Mesh3DCmd.new(clip, @viewport, @mvp, @data, @primitive, blend?,
        clip_corners)
    end

    # Owns its own mvp — never stamped by a transform bracket.
    def xform : Affine2?
      nil
    end
  end

  struct VideoCmd
    # Shader-side placement (mvp from the rect) — no transform brackets.
    def xform : Affine2?
      nil
    end

    # Rounded clips are not wired for video (scissor only).
    def clip_corners : CornerRadii?
      nil
    end
  end

  # One quad painted by a custom GPU fragment shader (see
  # ShaderRegistry / shaders.cr): `id` comes from `ctx.shaders.create`,
  # `uniforms` is up to 36 floats packed as 9 vec4s (u_p0..u_p8) — the
  # app supplies every float itself, including res/time in u_p0. Rect in
  # points; drawn with straight-alpha blending at the rect's exact
  # z-order in the command stream.
  struct ShaderCmd
    getter clip : Rect
    getter rect : Rect
    getter id : UInt64
    getter uniforms : Array(Float32)

    def initialize(@clip : Rect, @rect : Rect, @id : UInt64,
                   @uniforms : Array(Float32))
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      # rounded clips on shader quads are not wired (scissor only)
      ShaderCmd.new(clip, @rect, @id, @uniforms)
    end

    # Shader-side placement (mvp from the rect) — no transform brackets.
    def xform : Affine2?
      nil
    end

    def clip_corners : CornerRadii?
      nil
    end
  end

  # CSS `box-shadow` (no upstream egui counterpart — upstream
  # `epaint::Shadow` has no inset and lives in the tessellator's
  # feathering instead): a blurred band around (outset) or inside
  # (inset) a rounded rect. `blur`/`spread` in points; `offset`
  # shifts the caster rect (outset) or pushes the band towards the
  # opposite edge, CSS-style (`inset 0 1px 0` — y+1 down — paints a
  # band along the TOP edge). The backend approximates the gaussian
  # falloff with per-vertex gradient bands (Gouraud) — the same
  # machinery as `fill2` gradients.
  struct ShadowCmd
    getter clip : Rect
    getter rect : Rect
    getter rounding : Float64
    getter blur : Float64
    getter spread : Float64
    getter offset : Vec2
    getter color : Color32
    getter? inset : Bool
    getter clip_corners : CornerRadii?
    getter xform : Affine2?

    def initialize(@clip : Rect, @rect : Rect, @rounding : Float64,
                   @blur : Float64, @spread : Float64, @offset : Vec2,
                   @color : Color32, @inset : Bool,
                   @clip_corners : CornerRadii? = nil,
                   @xform : Affine2? = nil)
    end

    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      ShadowCmd.new(clip, @rect, @rounding, @blur, @spread, @offset,
        @color, inset?, clip_corners, @xform)
    end
  end

  struct NoopCmd
    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      self
    end

    def xform : Affine2?
      nil
    end
  end

  # Composited-scroll bracket (plans/COMPOSITED_SCROLL.md — the
  # browser's compositor path for scrolling): everything emitted
  # between Painter#scroll_begin and #scroll_end is the CONTENT of a
  # scroll layer. The content is laid out and painted against the
  # BAND — `window` (the viewport ∩ ambient clip) expanded by the
  # overscan margin — because the ambient clip is the one thing every
  # culling consumer reads (galley rows, paint-cache replays, exml
  # subtrees), so band content survives below the fold. At replay the
  # backend brackets the ops with a present-time translate and
  # re-clips every scissor to `window`: the scroll offset becomes a
  # presentation-time parameter the render thread can change without
  # producing a frame (smooth under CPU starvation, like a browser
  # compositor). `offset` is what the recorded geometry already
  # bakes in; `max_offset`/`vertical`/`horizontal`/`speed` ride along
  # for the render thread's wheel handling (stage 2).
  #
  # `texture: true` (GPU scroll): the render thread rasterizes the
  # bracket's content ONCE into a persistent offscreen render target
  # sized to `content_size`, splices the content ops out of the
  # packet and presents a single textured quad with the uv window
  # shifted by the live offset — scrolling costs one quad per tick,
  # no op replay at all. `generation` is the content version: the
  # rasterization refreshes only when it changes (offset changes do
  # not bump it — the texture covers the whole content, independent
  # of the baked offset). See plans/completed/GPU_SCROLL.md.
  struct ScrollBracketCmd
    getter clip : Rect
    getter id : UInt64
    getter window : Rect
    getter offset : Vec2
    getter max_offset : Vec2
    getter band : Vec2
    getter scroll_speed : Float64
    getter z : Int32
    getter? vertical : Bool
    getter? horizontal : Bool
    getter? end : Bool
    getter clip_corners : CornerRadii?
    getter xform : Affine2?
    getter content_size : Vec2
    getter generation : UInt32
    getter? texture : Bool

    def initialize(@clip : Rect, @id : UInt64, @window : Rect,
                   @offset : Vec2, @max_offset : Vec2, @band : Vec2,
                   @scroll_speed : Float64, @z : Int32,
                   @vertical : Bool, @horizontal : Bool, @end : Bool,
                   @content_size : Vec2 = Vec2.zero,
                   @generation : UInt32 = 0_u32,
                   @texture : Bool = false)
    end

    # Brackets keep their identity through re-clip passes: the window
    # is the scroll layer's own geometry, not ambient paint state.
    def with_clip(clip : Rect, clip_corners : CornerRadii?) : self
      self
    end
  end

  alias PaintCmd = RectCmd | TextCmd | CircleCmd | LineCmd | TriCmd | ArcCmd | ImageCmd | VideoCmd | ShadowCmd | Mesh3DCmd | ScrollBracketCmd | ShaderCmd | NoopCmd

  class Painter
    # A bracketed subtree transform (plans/NATIVE_HTML_DEMO.md §3.2):
    # everything emitted between #push_transform/#push_affine and
    # #pop_transform is transformed around `pivot` and faded by
    # `opacity` — the immediate-mode counterpart of Raven's post-factum
    # `rvn_drawlist_transform` (widget/anim.c). Clip rects are NOT
    # transformed and neither is hit-testing: layout stays in place
    # from the first frame, only the emitted geometry moves (Raven's
    # appear semantics).
    #
    # The pivot may be DEFERRED: a caller that learns its rect only
    # after its children have run (`Ui#box`) pushes without one and
    # supplies it at #pop_transform; the frame then owns a bracket
    # [start, size) of the command list and transforms that range when
    # it pops — a pass scoped to the frame's own commands, never a
    # rewrite of the whole list. A frame pushed WITH a pivot transforms
    # each command as it is emitted. Frames nest; the transforms
    # compose inner-first either way.
    #
    # The linear part is the FULL 2x2 affine (see Affine2): an
    # axis-aligned linear (translate/scale, b = c = 0) rewrites each
    # command on the CPU exactly as it always did; a rotated/skewed
    # linear cannot be expressed by axis-aligned command geometry, so
    # it is STAMPED onto the command (`#xform`) and the backend applies
    # it as a modelview matrix at draw time (text rotates rigidly, GPU
    # side). A command already stamped (an inner rotated frame) always
    # takes the stamp path — the outer frame composes into the stamp.
    class TransformFrame
      getter a : Float64
      getter b : Float64
      getter c : Float64
      getter d : Float64
      getter offset_x : Float64
      getter offset_y : Float64
      getter opacity : Float64
      property pivot : Pos2?
      property start : Int32
      # True when the frame was pushed WITHOUT a pivot: its bracket is
      # transformed in one pass at #pop_transform (an immediate frame
      # transforms at emit time instead and its pop is a plain pop).
      getter? deferred : Bool
      # A CSS `transform` pushed UNRESOLVED (Ui#box): its percentages
      # and `transform-origin` need the box rect, which exists only at
      # #pop_transform(rect). Nil for resolved frames.
      getter css : CssTransform?
      getter origin : TransformOrigin?
      # `Painter#set` calls whose slot sits BELOW the frame's bracket
      # (a container's back-patched chrome, reserved before the push) —
      # transformed when the frame pops.
      getter deferred_sets : Array(Tuple(Int32, PaintCmd))

      def initialize(pivot : Pos2?, @start : Int32, @a : Float64,
                     @d : Float64, @offset_x : Float64,
                     @offset_y : Float64, @opacity : Float64,
                     @css : CssTransform? = nil,
                     @origin : TransformOrigin? = nil)
        @pivot = pivot
        @b = 0.0
        @c = 0.0
        @deferred = pivot.nil?
        @deferred_sets = [] of Tuple(Int32, PaintCmd)
      end

      def initialize(pivot : Pos2?, @start : Int32, xf : Affine2,
                     @opacity : Float64, @css : CssTransform? = nil,
                     @origin : TransformOrigin? = nil)
        @a = xf.a
        @b = xf.b
        @c = xf.c
        @d = xf.d
        @offset_x = xf.e
        @offset_y = xf.f
        @pivot = pivot
        @deferred = pivot.nil?
        @deferred_sets = [] of Tuple(Int32, PaintCmd)
      end

      # Reconfigure as the identity+translate replay frame (PaintCache's
      # replay scratch, m2-gc): a moved replay built a fresh TransformFrame
      # (~150 B) per widget/row per frame — the frame is transient and the
      # paint walk is single-fiber, so one scratch serves every replay.
      # deferred_sets stays empty: a replay frame never has sets patched
      # into it (it pops within the same statement).
      def reset_translation(dx : Float64, dy : Float64) : Nil
        @a = 1.0
        @b = 0.0
        @c = 0.0
        @d = 1.0
        @offset_x = dx
        @offset_y = dy
        @opacity = 1.0
        @pivot = Pos2.zero
        @start = 0
        @css = nil
        @origin = nil
        @deferred_sets.clear
      end

      def axis_aligned? : Bool
        @b.abs < 1e-9 && @c.abs < 1e-9
      end

      # Resolve the pending CssTransform against `rect` (a css frame is
      # always deferred — this runs once, at pop). The pivot is the
      # `transform-origin` point (CSS default: the center).
      def resolve_css(rect : Rect) : Nil
        if (css = @css)
          xf = css.resolve(rect.width, rect.height)
          @a, @b, @c, @d = xf.a, xf.b, xf.c, xf.d
          @offset_x += xf.e
          @offset_y += xf.f
        end
        @pivot = @origin.try(&.resolve(rect)) || rect.center
      end

      # Replace the whole affine (the transition-lerped value injected
      # at #pop_transform — see the `xf` override there).
      def override_affine(xf : Affine2) : Nil
        @a, @b, @c, @d = xf.a, xf.b, xf.c, xf.d
        @offset_x = xf.e
        @offset_y = xf.f
      end

      # The average axis scale — what radii, stroke widths, font sizes
      # and blurs scale by (the GPU would scale x and y apart; the CPU
      # transform approximates with one factor).
      def k : Float64
        axis_aligned? ? (@a + @d) / 2.0
                      : Math.sqrt((@a * @d - @b * @c).abs)
      end

      def x(px : Float64) : Float64
        @pivot.not_nil!.x + (px - @pivot.not_nil!.x) * @a + @offset_x
      end

      def y(py : Float64) : Float64
        @pivot.not_nil!.y + (py - @pivot.not_nil!.y) * @d + @offset_y
      end

      def pt(p : Pos2) : Pos2
        Pos2.new(x(p.x), y(p.y))
      end

      def scale_rect(r : Rect) : Rect
        Rect.new(pt(r.min), pt(r.max))
      end

      def fade(c : Color32) : Color32
        return c if @opacity >= 1.0
        Color32.new(c.r, c.g, c.b,
          (c.a.to_f64 * @opacity.clamp(0.0, 1.0)).round.to_u8)
      end

      def fade_opt(c : Color32?) : Color32?
        c && fade(c)
      end

      # The frame as an ABSOLUTE affine (linear around the pivot plus
      # the offsets) — the stamp written onto commands.
      def abs_affine : Affine2
        p = @pivot.not_nil!
        Affine2.new(@a, @b, @c, @d,
          p.x + @offset_x - (@a * p.x + @c * p.y),
          p.y + @offset_y - (@b * p.x + @d * p.y))
      end

      # Fade `cmd`'s colors and stamp/compose the affine — the rotated
      # path of #apply. Geometry stays untouched (the backend's
      # modelview matrix moves it, so text rotates rigidly and stays
      # crisp); an inner frame's existing stamp composes inner-first.
      private def stamp(cmd : PaintCmd) : PaintCmd
        abs = abs_affine
        merged = (inner = cmd.xform) ? abs.compose(inner) : abs
        case cmd
        when RectCmd
          sides = cmd.stroke_sides.try { |s|
            StrokeSides.new(
              SideStroke.new(s.top.width, fade(s.top.color)),
              SideStroke.new(s.right.width, fade(s.right.color)),
              SideStroke.new(s.bottom.width, fade(s.bottom.color)),
              SideStroke.new(s.left.width, fade(s.left.color)))
          }
          RectCmd.new(cmd.clip, cmd.rect, cmd.rounding,
            fade_opt(cmd.fill), fade_opt(cmd.stroke_color),
            cmd.stroke_width, fade_opt(cmd.fill2), sides, cmd.corners,
            cmd.replace?, cmd.diag?, gradient: cmd.gradient,
            stroke_style: cmd.stroke_style,
            clip_corners: cmd.clip_corners, xform: merged)
        when TextCmd
          TextCmd.new(cmd.clip, cmd.pos, cmd.text, cmd.size,
            fade(cmd.color), cmd.family, cmd.bold?, cmd.italic?,
            cmd.letter_spacing, cmd.word_spacing, cmd.clip_corners,
            merged)
        when CircleCmd
          CircleCmd.new(cmd.clip, cmd.center, cmd.radius,
            fade_opt(cmd.fill), fade_opt(cmd.stroke), cmd.stroke_width,
            cmd.clip_corners, merged)
        when LineCmd
          LineCmd.new(cmd.clip, cmd.p1, cmd.p2, cmd.width,
            fade(cmd.color), cmd.clip_corners, merged)
        when TriCmd
          TriCmd.new(cmd.clip, cmd.a, cmd.b, cmd.c, fade(cmd.fill),
            cmd.clip_corners, merged)
        when ArcCmd
          ArcCmd.new(cmd.clip, cmd.center, cmd.radius, cmd.start_angle,
            cmd.end_angle, cmd.width, fade(cmd.color), cmd.clip_corners,
            merged)
        when ImageCmd
          ImageCmd.new(cmd.clip, cmd.rect, cmd.uv, cmd.texture_id,
            fade(cmd.tint), cmd.nearest?, cmd.clip_corners, merged,
            cmd.blur, cmd.tile, cmd.repeat, cmd.tile_pos, cmd.tile_fixed?)
        when VideoCmd
          VideoCmd.new(cmd.clip, cmd.rect, cmd.texture_id, cmd.rot)
        when ShaderCmd
          ShaderCmd.new(cmd.clip, cmd.rect, cmd.id, cmd.uniforms)
        when ShadowCmd
          ShadowCmd.new(cmd.clip, cmd.rect, cmd.rounding, cmd.blur,
            cmd.spread, cmd.offset, fade(cmd.color), cmd.inset?,
            cmd.clip_corners, merged)
        else
          # Mesh3DCmd carries its own mvp, NoopCmd nothing — untouched.
          cmd
        end
      end

      def apply(cmd : PaintCmd) : PaintCmd
        # A rotated/skewed linear (or an already-stamped command — an
        # inner rotated frame) cannot be rewritten axis-aligned: stamp.
        return stamp(cmd) if cmd.xform || !axis_aligned?
        case cmd
        when RectCmd
          sides = cmd.stroke_sides.try { |s|
            StrokeSides.new(
              SideStroke.new(s.top.width * k, fade(s.top.color)),
              SideStroke.new(s.right.width * k, fade(s.right.color)),
              SideStroke.new(s.bottom.width * k, fade(s.bottom.color)),
              SideStroke.new(s.left.width * k, fade(s.left.color)))
          }
          corners = cmd.corners.try { |c|
            CornerRadii.new(c.top_left * k, c.top_right * k,
              c.bottom_right * k, c.bottom_left * k)
          }
          RectCmd.new(cmd.clip, scale_rect(cmd.rect), cmd.rounding * k,
            fade_opt(cmd.fill), fade_opt(cmd.stroke_color),
            cmd.stroke_width * k, fade_opt(cmd.fill2), sides, corners,
            cmd.replace?, cmd.diag?, gradient: cmd.gradient,
            stroke_style: cmd.stroke_style,
            clip_corners: cmd.clip_corners)
        when TextCmd
          TextCmd.new(cmd.clip, pt(cmd.pos), cmd.text, cmd.size * k,
            fade(cmd.color), cmd.family, cmd.bold?, cmd.italic?,
            cmd.letter_spacing, cmd.word_spacing, cmd.clip_corners)
        when CircleCmd
          CircleCmd.new(cmd.clip, pt(cmd.center), cmd.radius * k,
            fade_opt(cmd.fill), fade_opt(cmd.stroke), cmd.stroke_width * k,
            cmd.clip_corners)
        when LineCmd
          LineCmd.new(cmd.clip, pt(cmd.p1), pt(cmd.p2), cmd.width * k,
            fade(cmd.color), cmd.clip_corners)
        when TriCmd
          TriCmd.new(cmd.clip, pt(cmd.a), pt(cmd.b), pt(cmd.c),
            fade(cmd.fill), cmd.clip_corners)
        when ArcCmd
          ArcCmd.new(cmd.clip, pt(cmd.center), cmd.radius * k,
            cmd.start_angle, cmd.end_angle, cmd.width * k, fade(cmd.color),
            cmd.clip_corners)
        when ImageCmd
          # `uv` maps into the texture and stays — only the screen rect
          # moves (the same quad, resized).
          ImageCmd.new(cmd.clip, scale_rect(cmd.rect), cmd.uv,
            cmd.texture_id, fade(cmd.tint), cmd.nearest?, cmd.clip_corners,
            nil, cmd.blur, cmd.tile, cmd.repeat, cmd.tile_pos,
            cmd.tile_fixed?)
        when VideoCmd
          VideoCmd.new(cmd.clip, scale_rect(cmd.rect), cmd.texture_id, cmd.rot)
        when ShaderCmd
          ShaderCmd.new(cmd.clip, scale_rect(cmd.rect), cmd.id, cmd.uniforms)
        when ShadowCmd
          ShadowCmd.new(cmd.clip, scale_rect(cmd.rect), cmd.rounding * k,
            cmd.blur * k, cmd.spread * k,
            Vec2.new(cmd.offset.x * @a, cmd.offset.y * @d),
            fade(cmd.color), cmd.inset?, cmd.clip_corners)
        else
          # Mesh3DCmd carries its own mvp, NoopCmd nothing — untouched.
          cmd
        end
      end
    end

    getter commands : Array(PaintCmd)
    # The per-command layer tags (parallel to #commands) — paint-order
    # debugging and the backend replay path.
    getter layers : Array(Int32)
    # Damage tracking (FPS_OPTIMIZATION.md §2): union of the rects
    # whose paint-cache keys CHANGED this frame. Reset every #clear;
    # exact for a fully cache-keyed tree, a lower bound otherwise —
    # uncached widgets (panels, closures) run every frame but don't
    # register.
    @dirty : Rect? = nil

    def initialize
      @commands = [] of PaintCmd
      @layers = [] of Int32
      # Сортированный вывод (m2-gc >M2-T2): переиспользуемый буфер
      # counting-sort — раньше каждый несортированный кадр рождал
      # Array(PaintCmd).build(n) (~448 Б × n, окно+панель = ~13 KiB).
      # Контракт волатильности прежний: результат валиден до следующего
      # вызова (как и быстрый путь, возвращающий @commands).
      @sorted_commands = [] of PaintCmd
      @layer = Order::Background.z
      @clip = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
      @shadow_clip = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
      @xforms = [] of TransformFrame
      # Counting-sort scratch for #commands_in_layer_order — z is
      # clamped into [0, MAX_LAYER_Z] by both layer setters, so the
      # buckets fit a fixed array reused across frames.
      @z_counts = Array(Int32).new(MAX_LAYER_Z + 1, 0)
      @z_cursors = Array(Int32).new(MAX_LAYER_Z + 1, 0)
      # Bumped on every push/pop_transform: the paint cache captures
      # only spans with a stable epoch (a transform bracket inside the
      # span would double-transform the cached commands on replay).
      @xform_epoch = 0
      @scroll_layer_ids = [] of UInt64
      # Open rounded/overflow brackets of the running frame (see
      # #abspos_exempt): the command index each #clip_mark started at and
      # the bracket owner's positioned id — 0 for a static box,
      # CLIP_OWNER_UNKNOWN for a container that did not say (windows,
      # images, inspector thumbs: never escaped).
      @open_marks = [] of Int32
      @open_owners = [] of UInt64
      # Out-of-flow command spans exempt from an open bracket: (bracket
      # start, span from, span to) — see #abspos_exempt.
      @exempts = [] of Exempt
      @exempt_scratch = [] of Int32
    end

    def clear : Nil
      @commands.clear
      @layers.clear
      @layer = Order::Background.z
      @clip = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
      @shadow_clip = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
      @scroll_bracket = -1
      @scroll_mesh3d = false
      @scroll_layer_ids.clear
      @xforms.clear
      @dirty = nil
      @open_marks.clear
      @open_owners.clear
      @exempts.clear
    end

    # A bracket owner #clip_mark was not told about (the container is
    # neither a #box nor a #placed_box — a window, an image): an
    # out-of-flow descendant never escapes it (the pre-existing contract).
    CLIP_OWNER_UNKNOWN = UInt64::MAX

    # An out-of-flow span [from, to) exempt from the bracket that
    # started at `start` (see #abspos_exempt).
    struct Exempt
      getter start : Int32
      getter from : Int32
      getter to : Int32

      def initialize(@start : Int32, @from : Int32, @to : Int32)
      end
    end

    # Fold `rect` into this frame's damage region (see @dirty). Called
    # on every paint-cache miss — the widget's output changed, so its
    # pixels must re-render.
    def mark_dirty(rect : Rect) : Nil
      @dirty = @dirty.try(&.union(rect)) || rect
    end

    # The frame's damage region: the union of changed widgets' rects,
    # nil when nothing changed (an identical frame). This is the input
    # a future partial-present backend consumes (scissor + load-prev).
    def dirty : Rect?
      @dirty
    end

    # Which layer subsequently pushed commands belong to (egui
    # `Painter::with_layer_id`): either a named Order or an explicit
    # numeric z (see `LayerId`).
    def layer : Int32
      @layer
    end

    def layer=(order : Order)
      @layer = order.z
    end

    def layer=(z : Int32)
      # the z stays raw — the full Int32 domain is the layer axis
      # (CSS z-index in documents; the counting sort's dense window
      # is only an optimization, see #commands_in_layer_order)
      @layer = z
    end

    def clip=(rect : Rect)
      @clip = rect
    end

    def clip : Rect
      @clip
    end

    # Save the ambient layer/clip, install `z`/`clip` for the block and
    # restore them on exit (egui `Painter::with_layer_id`): the
    # container primitives (`#window`, `#modal`, `#embedded_window`,
    # `panel_ui`, …) bracket their subtree with this instead of
    # resetting to Background+infinite, so whatever the caller had —
    # and whatever runs after them in the same host — keeps its own
    # state. The restore chain naturally bottoms out at Background+
    # infinite: a frame starts there (see #clear).
    def with_layer(z : Int32, clip : Rect, &) : Nil
      prev_layer = @layer
      prev_clip = @clip
      @layer = z
      @clip = clip
      begin
        yield
      ensure
        @layer = prev_layer
        @clip = prev_clip
      end
    end

    # The z tag of command `index` — readable `@layers` for specs and
    # regression asserts (which layer a given command painted at).
    def layer_at(index : Int32) : Int32
      @layers[index]
    end

    # The clip box-shadows are baked with (see #box_shadow): the
    # intersection of the HARD clips only — scroll viewports
    # (ScrollArea) and overflow brackets (#clip_apply). Bounds-only
    # clips (a window/area/popup/modal/panel extent) do NOT restrict
    # shadows: in CSS nothing but `overflow`/scrollports cuts a
    # box-shadow, a plain container's edge never does — the browser
    # reference for this is examples/box_shadow.html (case A/C). Layers
    # at or above POPUP_LAYER_Z ignore it too (a menu's shadow must not
    # be cut by the host it floats above — the same exemption
    # #clip_apply gives popup layers).
    property shadow_clip : Rect = Rect.new(Pos2.new(-1e9, -1e9),
      Pos2.new(1e9, 1e9))

    # The clip a ShadowCmd baked NOW should carry: the hard shadow clip,
    # escaped entirely on popup layers.
    def shadow_bake_clip : Rect
      @layer >= POPUP_LAYER_Z ? Rect.infinite : @shadow_clip
    end

    # --- rounded subtree clip (border-radius content clipping) ----------
    #
    # A container with a non-zero border radius must clip everything its
    # subtree paints to the ROUNDED shape, not just the rect bounds —
    # scrolled content otherwise bleeds past the curved corners. The
    # clip cannot be baked while the children run: a #box learns its
    # final rect only after them (the same reason its chrome is
    # back-patched through #set). So the container MARKS the command
    # list before the children, and once the rect exists it re-clips
    # the bracketed range: every command's clip intersects the rect and
    # carries the corner radii (`clip_corners`), which the backends
    # enforce per pixel.
    #
    # Recursion is free by nesting: an inner bracket bakes its tighter
    # clip first, the outer pass then intersects again and merges the
    # radii per corner (CornerRadii#merge). Layers above the mark split
    # in two (see #clip_apply): a box's `z` lift stays clipped (CSS —
    # z-index does not escape `overflow: hidden`), while popups and
    # tooltips (POPUP_LAYER_Z and above) are left alone — a menu
    # opening inside a rounded card must not be cut by the card.

    def clip_mark(owner : UInt64 = CLIP_OWNER_UNKNOWN) : Tuple(Int32, Int32)
      @open_marks << @commands.size
      @open_owners << owner
      {@commands.size, @layer}
    end

    # Names the owner of the open bracket that started at `start` (the
    # #box relative branch mints its id after the mark): 0 for a static
    # box, its positioned id otherwise — see #abspos_exempt.
    def clip_mark_owner(start : Int32, owner : UInt64) : Nil
      if (i = @open_marks.rindex(start))
        @open_owners[i] = owner
      end
    end

    # The bracket that started at `start` is done — applied, or not
    # needed (no radii, no overflow): it leaves the open list, so an
    # out-of-flow descendant registers only against the brackets that
    # are still open — its real ancestors (#abspos_exempt).
    def clip_release(start : Int32) : Nil
      if (i = @open_marks.rindex(start))
        @open_marks.delete_at(i)
        @open_owners.delete_at(i)
      end
    end

    # CSS 2.1 §11.1.1: an out-of-flow box (`position: absolute|fixed`)
    # escapes the overflow clip of every ancestor that is not on its
    # root → containing block path — a plain static container never
    # clips an absolute child whose containing block lies above it,
    # whatever z-index the child carries (the z lift only orders the
    # paint; the bracket's "z stays inside" rule is for static/relative
    # children). The out-of-flow branch (Ui#placed_box) registers its
    # command span [from, to) here once its content ran; `escapes`
    # decides per OPEN ancestor bracket owner (a positioned id, 0 for a
    # static box). Only brackets opened BEFORE the box's own mark are
    # its ancestors — the box's own bracket (`own_from`) and the ones
    # opened inside its span are not, they clip as before; an unknown
    # owner is never escaped and not even asked.
    def abspos_exempt(from : Int32, to : Int32, own_from : Int32,
                      &escapes : UInt64 -> Bool) : Nil
      i = @open_marks.size - 1
      while i >= 0
        start = @open_marks[i]
        if start < own_from
          owner = @open_owners[i]
          unless owner == CLIP_OWNER_UNKNOWN
            @exempts << Exempt.new(start, from, to) if yield owner
          end
        end
        i -= 1
      end
    end

    # The exempt spans registered against the bracket that started at
    # `start` — flat (from, to) pairs, nil when none (the common frame:
    # zero cost). The scratch buffer is reused across calls.
    private def exempt_ranges(start : Int32) : Array(Int32)?
      return nil if @exempts.empty?
      scratch = @exempt_scratch
      scratch.clear
      limit = @commands.size
      i = 0
      n = @exempts.size
      while i < n
        e = @exempts[i]
        if e.start == start
          scratch << e.from
          # a measure-pass truncate may have cut into the span
          scratch << {e.to, limit}.min
        end
        i += 1
      end
      scratch.empty? ? nil : scratch
    end

    private def exempt_hit(ranges : Array(Int32), i : Int32) : Bool
      k = 0
      n = ranges.size
      while k < n
        return true if i >= ranges[k] && i < ranges[k + 1]
        k += 2
      end
      false
    end

    # `cuts_shadows`: an OUTSET box-shadow bleeds past its own rect by
    # design — in CSS nothing but an explicit overflow/scrollport cuts
    # one, a plain container curve never does. The rounded-subtree
    # scissor would otherwise square off the falloff: a round child
    # button's shadow ended in a hard 100×100 square edge. Inset
    # shadows stay under the bracket either way (they paint inside
    # the rect like any content). The explicit `overflow: hidden`
    # callers pass true — the CSS contract there DOES cut shadows.
    def clip_apply(mark : Tuple(Int32, Int32), rect : Rect,
                   corners : CornerRadii,
                   cuts_shadows : Bool = false) : Nil
      radii = corners.fit(rect)
      return if radii.max <= 0.0
      start, layer = mark
      ex = exempt_ranges(start)
      (start...@commands.size).each do |i|
        z = @layers[i]
        # Same layer — always clipped. HIGHER layers split in two: a
        # box's `z` lift (CSS z-index) stays INSIDE the ancestor's clip
        # — z-index does not escape `overflow: hidden` in CSS — while
        # popups/tooltips (POPUP_LAYER_Z and above) deliberately escape
        # (a menu opened inside a rounded card must not be cut by it).
        next unless z == layer || (z > layer && z < POPUP_LAYER_Z) ||
                    (z > layer && z >= DOC_PAINT_BASE_Z)
        # an out-of-flow box escaping this ancestor (#abspos_exempt)
        next if ex && exempt_hit(ex.not_nil!, i)
        cmd = @commands[i]
        next if cmd.is_a?(NoopCmd)
        next if cmd.is_a?(ShadowCmd) && !cmd.inset? && !cuts_shadows
        clip = cmd_clip(cmd)
        next unless clip.intersects?(rect)
        c = clip.intersect(rect)
        # The bracket's radii are arcs at the BOX's corners — re-anchor
        # them onto the command's (smaller) clip before writing them in
        # (see CornerRadii#repositioned): an interior command ends with
        # a plain rect clip, the box's own chrome keeps the full curve.
        own = radii.repositioned(rect, c)
        merged = (old = cmd_clip_corners(cmd)) ?
                   old.repositioned(clip, c).merge(own) : own
        @commands[i] = cmd.with_clip(c, merged)
      end
    end

    # Rect-only sibling of #clip_apply: CSS `overflow: hidden` with a
    # ZERO border radius still clips — to the plain rect (the rounded
    # bracket above degenerates to nothing without radii). The
    # subtree's commands are re-clipped to `rect` as a scissor;
    # rounded-clip corners a command already carries (an ancestor's
    # curve) survive, re-anchored onto the tighter clip (the arcs sit
    # at the clip's own corners for the renderers — see
    # CornerRadii#repositioned). The popup/tooltip layer split is
    # #clip_apply's, verbatim.
    def clip_apply_rect(mark : Tuple(Int32, Int32), rect : Rect) : Nil
      start, layer = mark
      ex = exempt_ranges(start)
      (start...@commands.size).each do |i|
        z = @layers[i]
        next unless z == layer || (z > layer && z < POPUP_LAYER_Z) ||
                    (z > layer && z >= DOC_PAINT_BASE_Z)
        # an out-of-flow box escaping this ancestor (#abspos_exempt)
        next if ex && exempt_hit(ex.not_nil!, i)
        cmd = @commands[i]
        next if cmd.is_a?(NoopCmd)
        clip = cmd_clip(cmd)
        next unless clip.intersects?(rect)
        c = clip.intersect(rect)
        merged = cmd_clip_corners(cmd).try(&.repositioned(clip, c))
        @commands[i] = cmd.with_clip(c, merged)
      end
    end

    private def cmd_clip(cmd : PaintCmd) : Rect
      case cmd
      when RectCmd     then cmd.clip
      when TextCmd     then cmd.clip
      when CircleCmd   then cmd.clip
      when LineCmd     then cmd.clip
      when TriCmd      then cmd.clip
      when ArcCmd      then cmd.clip
      when ImageCmd    then cmd.clip
      when VideoCmd    then cmd.clip
      when ShaderCmd   then cmd.clip
      when ShadowCmd   then cmd.clip
      when Mesh3DCmd   then cmd.clip
      when ScrollBracketCmd then Rect.infinite
      when NoopCmd     then Rect.infinite
      else                  Rect.infinite
      end
    end

    private def cmd_clip_corners(cmd : PaintCmd) : CornerRadii?
      case cmd
      when RectCmd     then cmd.clip_corners
      when TextCmd     then cmd.clip_corners
      when CircleCmd   then cmd.clip_corners
      when LineCmd     then cmd.clip_corners
      when TriCmd      then cmd.clip_corners
      when ArcCmd      then cmd.clip_corners
      when ImageCmd    then cmd.clip_corners
      when VideoCmd    then nil
      when ShadowCmd   then cmd.clip_corners
      when Mesh3DCmd   then cmd.clip_corners
      else                  nil
      end
    end

    def add(cmd : PaintCmd) : Int32
      cmd = emit_xform(cmd) unless @xforms.empty?
      # A 3D mesh owns its mvp, and a shader quad carries per-frame
      # uniforms — neither can ride a scroll bracket's present-time
      # replay (see #scroll_begin).
      if @scroll_bracket >= 0 &&
         (cmd.is_a?(Mesh3DCmd) || cmd.is_a?(ShaderCmd))
        @scroll_mesh3d = true
      end
      @commands << cmd
      @layers << @layer
      @commands.size - 1
    end

    # --- measure-pass bracket (see Context#measure) ---------------------
    #
    # A two-pass container (Flex) runs its children once to MEASURE —
    # paint emitted on that pass is provisional and must vanish. A
    # snapshot of the command-list length before the pass and a
    # truncate back to it after drops every command (and layer tag)
    # the pass added, while #set slots reserved BEFORE the snapshot
    # stay valid for the real pass. Index-based brackets taken inside
    # the pass (clip_mark, transform starts) live below the cut and
    # go with it.

    def snapshot : Int32
      @commands.size
    end

    def truncate_to(size : Int32) : Nil
      @commands.truncate(0...size)
      @layers.truncate(0...size)
      # The pass's own brackets and exempt spans go with its commands:
      # an open mark at or past the cut refers to nothing, a span that
      # starts there is gone (one straddling the cut keeps its head —
      # #exempt_ranges clamps its tail).
      while @open_marks.size > 0 && @open_marks.last >= size
        @open_marks.pop
        @open_owners.pop
      end
      @exempts.reject! { |e| e.from >= size }
    end

    # Reserve a slot now, fill it later (egui `Painter::set`).
    def add_noop : Int32
      add(NoopCmd.new)
    end

    # --- paint cache capture (see paint_cache.cr) ------------------------
    #
    # The frame's transform bracket churn counter (capture guard).
    getter xform_epoch : Int32

    # Snapshot the commands (and their layer tags) emitted since index
    # `start` — the paint-cache bucket of a widget span. nil when the
    # range was truncated away (a Flex measure pass cut into it) or
    # the list shrank below `start` for any other reason. COPIES: a
    # later back-patch (#set) inside the range cannot mutate what the
    # cache replays.
    def take_bucket(start : Int32) : Tuple(Array(PaintCmd), Array(Int32))?
      return nil if start > @commands.size
      cmds = Array(PaintCmd).new(@commands.size - start)
      layers = Array(Int32).new(@commands.size - start)
      (start...@commands.size).each do |i|
        cmds << @commands[i]
        layers << @layers[i]
      end
      {cmds, layers}
    end

    # Bound every command emitted since `start` by `clip` (in place).
    # Paint-cache captures run with the clip opened to infinite so the
    # bucket comes out complete (galley culling would empty it); the
    # FRAME's own copy must go back to bounded clips. Same shape as
    # #clip_apply's inner loop.
    def reclip_range(start : Int32, clip : Rect) : Nil
      (start...@commands.size).each do |i|
        cmd = @commands[i]
        next if cmd.is_a?(NoopCmd)
        # Shadows carry the hard-clip ambient, not the bounds clip (see
        # #shadow_clip) — re-clipping them by `clip` would undo exactly
        # what #box_shadow skipped. Popup layers escape it too.
        c = if cmd.is_a?(ShadowCmd)
              @layers[i] >= POPUP_LAYER_Z ? Rect.infinite : @shadow_clip
            else
              clip
            end
        want = PaintCache.intersect(cmd_clip(cmd), c)
        next if want == cmd_clip(cmd)
        @commands[i] = cmd.with_clip(want,
          cmd_clip_corners(cmd).try(&.repositioned(cmd_clip(cmd), want)))
      end
    end

    # The copy form of #reclip_range: a captured bucket re-clipped by
    # `clip` into a fresh array (the frame range and the stored bucket
    # can need different clips — see Ui#paint_cache_add). `layers` are
    # the bucket's layer tags (the popup-layer shadow exemption needs
    # them; nil means no ShadowCmd exemption can be checked).
    def reclip_commands(cmds : Array(PaintCmd), clip : Rect,
                        layers : Array(Int32)? = nil) : Array(PaintCmd)
      cmds.map_with_index do |cmd, i|
        next cmd if cmd.is_a?(NoopCmd)
        c = if cmd.is_a?(ShadowCmd)
              (layers && layers[i]? && layers[i] >= POPUP_LAYER_Z) ?
                Rect.infinite : @shadow_clip
            else
              clip
            end
        want = PaintCache.intersect(cmd_clip(cmd), c)
        next cmd if want == cmd_clip(cmd)
        cmd.with_clip(want,
          cmd_clip_corners(cmd).try(&.repositioned(cmd_clip(cmd), want)))
      end
    end

    # Re-emit a cached command at its recorded layer (paint-cache
    # replay): the layer tag is part of the cached state, so playback
    # restores it exactly even when the ambient layer moved on.
    def replay_add(z : Int32, cmd : PaintCmd) : Nil
      saved = @layer
      @layer = z
      add(cmd)
      @layer = saved
    end

    # --- composited scroll bracket (see ScrollBracketCmd) ----------------
    #
    # Open bracket state: the command index of the BEGIN and whether
    # the content forced a fallback (a Mesh3DCmd cannot ride the
    # present-time translate). Reset in #clear; unbalanced #scroll_end
    # (a dropped frame) is a no-op.
    @scroll_bracket : Int32 = -1
    @scroll_mesh3d : Bool = false
    @scroll_window : Rect = Rect.infinite
    @scroll_fallback_clip : Rect = Rect.infinite
    # Ids of the scroll layers opened this frame (the produce loop's
    # read-back list — see Sokol#adopt_composited_offsets).
    getter scroll_layer_ids : Array(UInt64)

    # Open a scroll-layer bracket around the content emitted until the
    # matching #scroll_end. `window` is the FIXED screen-space rect the
    # content must present inside (viewport ∩ ambient clip at record
    # time); the CALLER has already widened the painter clip to the
    # band so culling keeps overscan content alive. `offset` is the
    # scroll offset baked into the recorded geometry (what the content
    # was laid out against); the render thread's replay translates by
    # the delta from it. `texture: true` additionally passes the whole
    # content to the GPU-scroll path (one-time rasterization — see
    # ScrollBracketCmd).
    def scroll_begin(id : UInt64, window : Rect, offset : Vec2,
                     max_offset : Vec2, band : Vec2,
                     scroll_speed : Float64, vertical : Bool,
                     horizontal : Bool,
                     content_size : Vec2 = Vec2.zero,
                     generation : UInt32 = 0_u32,
                     texture : Bool = false) : Nil
      return if @scroll_bracket >= 0 # nesting inside one widget is a bug
      @scroll_mesh3d = false
      @scroll_window = window
      @scroll_fallback_clip = @clip
      @scroll_layer_ids << id
      @scroll_bracket = add(ScrollBracketCmd.new(@clip, id, window, offset,
        max_offset, band, scroll_speed, @layer, vertical, horizontal,
        false, content_size, generation, texture))
    end

    def scroll_end : Nil
      return if @scroll_bracket < 0
      idx = @scroll_bracket
      @scroll_bracket = -1
      if @scroll_mesh3d
        # Fallback: drop the bracket and bound the content back to the
        # window (the classic path's semantics — without a bracket the
        # band would present outside the viewport).
        @commands[idx] = NoopCmd.new
        reclip_range(idx + 1, @scroll_window)
      else
        add(ScrollBracketCmd.new(@scroll_fallback_clip, 0_u64,
          @scroll_window, Vec2.zero, Vec2.zero, Vec2.zero, 0.0, @layer,
          false, false, true))
      end
    end

    def set(index : Int32, cmd : PaintCmd) : Nil
      if (top = @xforms.last?)
        if top.pivot
          # Immediate frames transform at emit time.
          @commands[index] = emit_xform(cmd)
        elsif index >= top.start
          # Inside the deferred bracket: written raw, the pop pass
          # transforms it with the rest of the range.
          @commands[index] = cmd
        else
          # Below the bracket (this container's back-patched chrome) —
          # held until the pivot exists, transformed at pop.
          top.deferred_sets << {index, cmd}
        end
      else
        @commands[index] = cmd
      end
    end

    # --- subtree transform (see TransformFrame) -------------------------

    # Begin a transform bracket for everything emitted until the
    # matching #pop_transform. `pivot` may be nil to defer it to the
    # pop (the bracket range is transformed then); a frame pushed with
    # its pivot transforms every command at emit time.
    def push_transform(pivot : Pos2?, scale_x : Float64, scale_y : Float64,
                       offset_x : Float64, offset_y : Float64,
                       opacity : Float64) : Nil
      @xforms << TransformFrame.new(pivot, @commands.size, scale_x,
        scale_y, offset_x, offset_y, opacity)
      @xform_epoch += 1
    end

    # Begin a bracket for a RESOLVED full affine (rotate/skew — see
    # Affine2). Like #push_transform the pivot may be deferred to the
    # pop. Axis-aligned affines (translate/scale) take the existing CPU
    # rewrite path verbatim; rotated ones stamp the commands.
    def push_affine(pivot : Pos2?, xf : Affine2,
                    opacity : Float64 = 1.0) : Nil
      @xforms << TransformFrame.new(pivot, @commands.size, xf, opacity)
      @xform_epoch += 1
    end

    # Begin a bracket for a CSS `transform` value, UNRESOLVED — always
    # deferred: the percentages and `transform-origin` need the box
    # rect, supplied at #pop_transform(…, rect:) once the children ran.
    def push_css_transform(css : CssTransform,
                           origin : TransformOrigin? = nil,
                           opacity : Float64 = 1.0) : Nil
      @xforms << TransformFrame.new(nil, @commands.size, Affine2.identity,
        opacity, css, origin)
      @xform_epoch += 1
    end

    # End the innermost transform bracket. A deferred frame must be
    # given its `pivot` here; the commands of its bracket (and its
    # deferred sets) are transformed around it now. An immediate frame
    # already transformed at emit time and only pops. A CSS frame
    # (push_css_transform) resolves against `rect` instead — its pivot
    # is the transform-origin point and its percentage translation the
    # rect's size. `xf` OVERRIDES the frame's affine before the pass —
    # how Ui#box injects the transition-lerped value (it knows the box
    # rect, and thus the resolved target, only here at the pop).
    def pop_transform(pivot : Pos2? = nil, rect : Rect? = nil,
                      xf : Affine2? = nil) : Nil
      frame = @xforms.pop
      raise "pop_transform without a matching push_transform" unless frame
      if frame.css && rect
        frame.resolve_css(rect)
      end
      frame.override_affine(xf) if xf
      p = pivot || frame.pivot
      raise "pop_transform: a deferred frame needs its pivot here" unless p
      frame.pivot = p
      return unless frame.deferred?
      base = @xforms.size
      (frame.start...@commands.size).each do |i|
        @commands[i] = compose_below(base, frame.apply(@commands[i]))
      end
      frame.deferred_sets.each do |index, cmd|
        @commands[index] = compose_below(base, frame.apply(cmd))
      end
    end

    # Apply the consecutive IMMEDIATE frames from the top of the stack
    # (inner-first), stopping at the first deferred one — its bracket
    # pass catches the command later, and the composition order
    # inner-first stays correct either way.
    private def emit_xform(cmd : PaintCmd) : PaintCmd
      i = @xforms.size - 1
      while i >= 0 && (f = @xforms[i]) && f.pivot
        cmd = f.apply(cmd)
        i -= 1
      end
      cmd
    end

    # A deferred frame's pop pass transforms its range AFTER the frames
    # above it already did at emit time — the frames BELOW it (base =
    # stack size without them) still need their share, applied
    # inner-first, again stopping at the next deferred frame.
    private def compose_below(base : Int32, cmd : PaintCmd) : PaintCmd
      i = base - 1
      while i >= 0 && (f = @xforms[i]) && f.pivot
        cmd = f.apply(cmd)
        i -= 1
      end
      cmd
    end

    def rect(rect : Rect, rounding : Float64 = 0.0,
             fill : Color32? = nil, stroke_color : Color32? = nil,
             stroke_width : Float64 = 1.0,
             fill2 : Color32? = nil,
             stroke_sides : StrokeSides? = nil,
             corners : CornerRadii? = nil,
             gradient : Gradient? = nil) : Nil
      # CSS `border-radius` semantics: the radius is clamped to half
      # the rect's short side, so an oversized value renders the
      # capsule (the classic `border-radius: 9999px` pill trick)
      # instead of the degenerate geometry the raw radius would give
      # the stroke path. The style-system spelling of the same thing
      # is the "capsule" rounding keyword (`StyleVars#rounding_px`).
      r = {rounding, 0.0}.max
      r = {r, {rect.width, rect.height}.min / 2.0}.min
      add(RectCmd.new(@clip, rect, r, fill, stroke_color,
        stroke_width, fill2, stroke_sides, corners, gradient: gradient))
    end

    # Replace-blend rect: instead of blending over the destination, it
    # OVERWRITES it — rgb AND alpha — with `color` given straight
    # (non-premultiplied); the command carries it premultiplied, ready
    # for an alpha-composited (per-pixel-transparent) swapchain. This
    # is the primitive for a widget that must show the desktop through
    # an otherwise opaque UI (the terminal grid): it punches the exact
    # alpha into the framebuffer, no blending needed behind it. In a
    # normal opaque window it degenerates to a plain solid rect.
    def rect_replace(rect : Rect, color : Color32) : Nil
      a = color.a
      pre = Color32.new(
        (color.r.to_f64 * a / 255.0 + 0.5).floor.to_u8,
        (color.g.to_f64 * a / 255.0 + 0.5).floor.to_u8,
        (color.b.to_f64 * a / 255.0 + 0.5).floor.to_u8, a)
      add(RectCmd.new(@clip, rect, 0.0, pre, nil, 0.0, replace: true))
    end

    # CSS `box-shadow` — see `ShadowCmd`. Paint order is the caller's
    # business, mirroring CSS: an outset shadow goes UNDER the widget
    # (call before the fill rect), an inset one over it (after).
    # The baked clip is #shadow_clip (hard clips only — see there), NOT
    # the ambient bounds clip: a shadow must bleed past its container's
    # edge like in a browser.
    def box_shadow(rect : Rect, color : Color32, blur : Float64 = 4.0,
                   rounding : Float64 = 0.0, spread : Float64 = 0.0,
                   offset : Vec2 = Vec2.new(0.0, 0.0),
                   inset : Bool = false) : Nil
      return if blur <= 0.0 && spread <= 0.0 &&
                offset.x.abs < 0.5 && offset.y.abs < 0.5
      add(ShadowCmd.new(shadow_bake_clip, rect, rounding, blur, spread,
        offset, color, inset))
    end

    # Capsule (stadium): a rect whose ends are semicircles — the
    # rounding is half the short side (the painter/backends clamp to
    # exactly that, this only names the intent; the style-system form
    # is the "capsule" rounding keyword — see `StyleVars#rounding_px`).
    def capsule(rect : Rect, fill : Color32? = nil,
                stroke_color : Color32? = nil,
                stroke_width : Float64 = 1.0) : Nil
      rect(rect, {rect.width, rect.height}.min / 2.0, fill, stroke_color,
        stroke_width)
    end

    # Vertical gradient fill (top `c1` → bottom `c2`).
    def rect_gradient(rect : Rect, rounding : Float64, c1 : Color32,
                      c2 : Color32) : Nil
      rect(rect, rounding, fill: c1, fill2: c2)
    end

    # 135° diagonal gradient (`linear-gradient(135deg, c1, c2)`): c1 at
    # the top-left corner → c2 at the bottom-right, Gouraud per-vertex.
    def rect_gradient_diag(rect : Rect, rounding : Float64, c1 : Color32,
                           c2 : Color32) : Nil
      add(RectCmd.new(@clip, rect, rounding, c1, nil, 0.0, c2, diag: true))
    end

    # Draw text with `pos` as the LEFT-CENTER of the text bounding box
    # (upstream anchors at the galley's left edge + baseline; backends
    # convert using their font metrics — see src/egui/driver/sokol.cr#fontstash).
    # `family:` draws through that named stack (`Context#fonts_for`);
    # nil uses the primary one. `bold:`/`italic:` draw through the
    # primary stack's REAL variant faces (a missing variant degrades to
    # the base face — no emulation).
    #
    # `anchor:` re-anchors `pos` BEFORE the command is emitted:
    # :left (the default — the historic contract) keeps pos as the
    # left-center, :center treats it as the text CENTER, :right as the
    # right edge. The offset is resolved through the measure hook the
    # Context installs (`#text_measurer`, Fonts#measure), so TextCmd
    # and every backend keep the single left-center contract; without
    # a hook a non-:left anchor degrades to :left.
    #
    # The Ui's current default family (`#text_family`, nil = none) backs
    # up a nil `family:` argument — the EGUI_BENCH HUD tags its text
    # with its reserved family this way (see FrameBench).
    property text_family : String? = nil

    # The Context-installed (String, size, family, bold, italic) → width
    # hook `#text(anchor:)` resolves anchors through. Set once in
    # Context#initialize; nil on a bare Painter (bench/tests).
    property text_measurer : ((String, Float64, String?, Bool, Bool) -> Float64)?

    # The Context-installed (family, bold, italic) → Fonts hook
    # `#text(max_width:)` truncates through (Fonts#fit). Same install
    # point as `text_measurer`; nil on a bare Painter — a max_width
    # request without a resolver paints the text as given.
    property text_fonts : ((String?, Bool, Bool) -> Fonts)?

    def text(pos : Pos2, text : String, size : Float64, color : Color32,
             family : String? = nil, bold : Bool = false,
             italic : Bool = false,
             letter_spacing : Float64? = nil,
             word_spacing : Float64? = nil,
             anchor : Symbol = :left,
             max_width : Float64? = nil) : Nil
      return if text.empty? # nothing to rasterize (Fonts#fit gave up)
      family = @text_family unless family
      # CSS `text-overflow: ellipsis` for direct painter callers: cut
      # the string (with "…") to max_width through the resolved stack
      # BEFORE anchoring/measuring, so the anchor shifts by the FITTED
      # width (a :center/:right anchor on the uncut string would place
      # the glyphs off). Fonts#fit returns "" when not even the
      # ellipsis fits — nothing to rasterize then.
      if max_width && (resolver = @text_fonts)
        fonts = resolver.call(family, bold, italic)
        text = if letter_spacing && letter_spacing != 0.0
                 fonts.with_letter_spacing(letter_spacing) do
                   fonts.fit(text, size, max_width)
                 end
               else
                 fonts.fit(text, size, max_width)
               end
        return if text.empty?
      end
      if anchor != :left && (measure = @text_measurer)
        w = measure.call(text, size, family, bold, italic)
        pos = Pos2.new(pos.x - (anchor == :center ? w / 2.0 : w), pos.y)
      end
      add(TextCmd.new(@clip, pos, text, size, color, family, bold, italic,
        letter_spacing, word_spacing))
    end

    # Paint a laid-out Galley with `pos` as its top-left corner
    # (upstream `Painter::galley`). Emits one TextCmd per row run —
    # that's where per-run colors come from — plus underline lines.
    # `family:` is the stack the galley was laid out with, so the draw
    # commands hit the same font the measurement used; a run carrying
    # its OWN family (inline code) or variant flags (bold/italic)
    # overrides it per run — `resolve` (a `Context#fonts_for` closure)
    # supplies that stack for the underline/strike/chip width
    # measurement, exactly like `Fonts#layout` did for the wrap.
    #
    # `selection` paints per-row highlight strips (row index, x0, x1 in
    # galley coordinates) BETWEEN the chips and the glyphs — an opaque
    # chip painted over the highlight is what made selected inline code
    # look unselectable.
    #
    # `letter_spacing` (CSS `letter-spacing`, px) forwards to every
    # run's TextCmd AND the chip/underline width measurements, so the
    # painted advance matches the galley that was laid out under
    # `Fonts#with_letter_spacing`. `word_spacing` (CSS `word-spacing`,
    # px after each space) rides the same contract.
    def paint_galley(pos : Pos2, galley : Galley, fonts : Fonts,
                     default_color : Color32, family : String? = nil,
                     resolve : ((String?, Bool, Bool) -> Fonts)? = nil,
                     selection : Array(Tuple(Int32, Float64, Float64))? = nil,
                     selection_color : Color32? = nil,
                     row_align : Symbol? = nil,
                     letter_spacing : Float64? = nil,
                     word_spacing : Float64? = nil,
                     justify_width : Float64? = nil,
                     row_indent : Proc(Float64, Float64)? = nil) : Nil
      # Cull rows outside the clip rect: a scrolled textarea with a
      # multi-megabyte galley must not tessellate (and rasterize) every
      # row of the buffer each frame — only the visible window. Rows
      # are laid out top-to-bottom, so the scan can stop at the bottom.
      clip_top = @clip.min.y
      clip_bottom = @clip.max.y
      galley.rows.each_with_index do |row, ri|
        row_top = pos.y + row.y
        next if row_top + row.height < clip_top
        break if row_top > clip_bottom
        # Per-row horizontal alignment (CSS text-align semantics: each
        # LINE is placed by its own width inside the galley block) —
        # the Label#align plumbing passes :center/:right through here.
        dx = case row_align
             when :center then {galley.size.x - row.width, 0.0}.max / 2.0
             when :right  then {galley.size.x - row.width, 0.0}.max
             else              0.0
             end
        # CSS §9.5 float clearing per WRAPPED row (the run's
        # #float_indent hook): every row BELOW the first shifts to the
        # facing float-band edge at its own y — the galley's internal
        # wrap places every row at the galley origin, but the wrapped
        # line boxes beside floats each start at their own band edge
        # (either side of the origin: a line that passes a sunk float
        # moves LEFT of the first row's start).
        if ri > 0 && row_indent
          dx += row_indent.call(row_top) - pos.x
        end
        # `text-align: justify` (CSS Text §10.2): a WRAP-broken line
        # (never the last line, never one a '\n' closed) stretches to
        # the line box — the free width splits evenly over the line's
        # word gaps. The stretch rides the PAINTED word spacing: each
        # run draws as one TextCmd whose glyphs re-shape with
        # `word_spacing`, so a per-space bump moves every gap exactly
        # (the trailing line-end space gains too — nothing follows it,
        # so it stays invisible, like the browser's trimmed edge
        # space). `delta` targets the LAST non-space glyph's edge at
        # the line box's far edge.
        row_ws = word_spacing
        if row_align == :justify && row.wrap_break? &&
           ri < galley.rows.size - 1 && (jw = justify_width)
          stripped = row.text.rstrip(" ")
          gaps = stripped.count(' ')
          if gaps > 0 && row.width < jw
            cut = stripped.size # chars up to the last non-space glyph
            base = 0.0
            acc = 0
            row.runs.each do |run|
              run_fonts_j = resolve ? resolve.not_nil!.call(run.family,
                run.bold?, run.italic?) : fonts
              w = run_fonts_j.with_word_spacing(word_spacing || 0.0) do
                run_fonts_j.with_letter_spacing(letter_spacing || 0.0) do
                  run_fonts_j.measure(
                    acc + run.text.size <= cut ? run.text
                      : (acc < cut ? run.text[0, cut - acc] : ""), run.size).x
                end
              end
              base += w if acc < cut
              acc += run.text.size
            end
            row_ws = (word_spacing || 0.0) + (jw - base) / gaps
            dx = 0.0
          end
        end
        # The row's SHARED baseline (see Galley::Row#ascent): every run
        # aligns on it, whatever stack it draws through. Each run's
        # TextCmd still anchors the em-box CENTER (`#text` semantics the
        # terminal and other direct callers rely on), so the baseline
        # converts back per run through that run's own metrics — for a
        # single-stack row this is exactly the old row-center anchor.
        baseline = row_top + row.ascent
        # Pass 1: chips (backgrounded runs) — under everything else.
        row.runs.each do |run|
          next unless (bg = run.background)
          run_fonts = resolve ? resolve.not_nil!.call(run.family, run.bold?, run.italic?) : fonts
          asc, desc = run_fonts.metrics_at(run.size)
          w = run_fonts.with_letter_spacing(letter_spacing || 0.0) do
            run_fonts.measure(run.text, run.size).x
          end
          pad_x = run.size * 0.4
          chip_h = {run.size * 1.4, row.height}.min
          # The chip centers on the run's em-box (baseline-derived) and
          # clamps into the row box so it never bleeds into
          # neighboring lines or blocks; a roomier line_height (markdown
          # body: 1.5) leaves the leading the chip needs. `Fonts#layout`
          # reserved pad_x of advance on each side (add_margin), so the
          # chip's edges meet the neighbouring text without overlap.
          chip_cy = {baseline - (asc + desc) / 2.0,
                     row_top + row.height - chip_h / 2.0}.min
          chip_cy = {chip_cy, row_top + chip_h / 2.0}.max
          rect(Rect.from_min_size(
            Pos2.new(pos.x + dx + run.x - pad_x, chip_cy - chip_h / 2.0),
            Vec2.new(w + pad_x * 2.0, chip_h)),
            6.0, bg)
        end
        # Selection strips: over the chips, under the glyphs.
        if selection && (color = selection_color)
          selection.each do |sri, x0, x1|
            next unless sri == ri && x1 > x0
            rect(Rect.from_min_size(
              Pos2.new(pos.x + dx + x0, row_top + 1.0),
              Vec2.new(x1 - x0, row.height - 2.0)),
              0.0, color)
          end
        end
        # Pass 2: glyphs + decorations.
        row.runs.each do |run|
          run_fonts = resolve ? resolve.not_nil!.call(run.family, run.bold?, run.italic?) : fonts
          asc, desc = run_fonts.metrics_at(run.size)
          run_pos = Pos2.new(pos.x + dx + run.x, baseline - (asc + desc) / 2.0)
          color = run.color || default_color
          run_family = run.family || family
          text(run_pos, run.text, run.size, color, run_family,
            run.bold?, run.italic?, letter_spacing, row_ws)
          if run.underline?
            w = run_fonts.with_letter_spacing(letter_spacing || 0.0) do
              run_fonts.measure(run.text, run.size).x
            end
            underline_y = baseline + {1.5, run.size * 0.1}.max
            line(Pos2.new(run_pos.x, underline_y),
              Pos2.new(run_pos.x + w, underline_y), 1.0, color)
          end
          if run.strikethrough?
            w = run_fonts.with_letter_spacing(letter_spacing || 0.0) do
              run_fonts.measure(run.text, run.size).x
            end
            strike_y = baseline - run.size * 0.3
            line(Pos2.new(run_pos.x, strike_y),
              Pos2.new(run_pos.x + w, strike_y), 1.0, color)
          end
        end
      end
    end

    def circle(center : Pos2, radius : Float64, fill : Color32? = nil,
               stroke : Color32? = nil, stroke_width : Float64 = 1.0) : Nil
      add(CircleCmd.new(@clip, center, radius, fill, stroke, stroke_width))
    end

    def circle_filled(center : Pos2, radius : Float64, fill : Color32) : Nil
      circle(center, radius, fill: fill)
    end

    def circle_stroke(center : Pos2, radius : Float64, stroke : Color32,
                      stroke_width : Float64 = 1.0) : Nil
      circle(center, radius, stroke: stroke, stroke_width: stroke_width)
    end

    def line(p1 : Pos2, p2 : Pos2, width : Float64, color : Color32) : Nil
      add(LineCmd.new(@clip, p1, p2, width, color))
    end

    # One filled triangle.
    def triangle(a : Pos2, b : Pos2, c : Pos2, fill : Color32) : Nil
      add(TriCmd.new(@clip, a, b, c, fill))
    end

    def arc(center : Pos2, radius : Float64, start_angle : Float64,
            end_angle : Float64, width : Float64, color : Color32) : Nil
      add(ArcCmd.new(@clip, center, radius, start_angle, end_angle,
        width, color))
    end

    # Full quad of the texture by default; `nearest` requests point
    # sampling (pixel-art canvases).
    def image(rect : Rect, texture_id : UInt64,
              uv : Rect? = nil, tint : Color32 = Color32.new(255, 255, 255, 255),
              nearest : Bool = false) : Nil
      uv ||= Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0))
      add(ImageCmd.new(@clip, rect, uv, texture_id, tint, nearest))
    end

    # CSS `filter: blur(Rpt)`: the picture drawn Gaussian-blurred —
    # the backends' blur pipelines (see ImageCmd#blur: the SOURCE
    # texture blurs, not the framebuffer behind).
    def image_blur(texture_id : UInt64, rect : Rect, uv : Rect? = nil,
                   radius : Float64 = 8.0) : Nil
      uv ||= Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0))
      add(ImageCmd.new(@clip, rect, uv, texture_id,
        Color32.new(255, 255, 255, 255), blur: radius))
    end

    # Zero-copy video quad (Vulkan video texture id from the driver —
    # see VideoCmd). Aspect-fit the rect beforehand; `rot` quarter-turns
    # the frame content clockwise (the caller swaps the fit dims for
    # 90/270).
    def video(rect : Rect, texture_id : UInt64, rot : Int32 = 0) : Nil
      add(VideoCmd.new(@clip, rect, texture_id, rot))
    end

    # One custom GPU shader quad — see `ShaderCmd`. `id` comes from
    # `ctx.shaders.create`; `uniforms` packs up to 36 floats (9 vec4s,
    # u_p0..u_p8 — res/time in u_p0 are the app's job).
    def shader(rect : Rect, id : UInt64,
               uniforms : Array(Float32) = [] of Float32) : Nil
      add(ShaderCmd.new(@clip, rect, id, uniforms))
    end

    # One batched 3D mesh — see `Mesh3DCmd`. `data` is packed SoA
    # (16 bytes per vertex: x,y,z f32 + r,g,b,a u8); `viewport` is the
    # points-space rect the NDC cube maps onto.
    def mesh3d(viewport : Rect, mvp : Mat4, data : Bytes,
               primitive : Symbol = :triangles,
               blend : Bool = false) : Nil
      return if data.empty?
      packed = StaticArray(Float32, 16).new(0.0f32)
      16.times { |i| packed[i] = mvp.to_unsafe[i] }
      add(Mesh3DCmd.new(@clip, viewport, packed, data, primitive, blend))
    end

    # egui `GraphicLayers::drain(order)`: flatten per layer, back to
    # front — ascending z; within one z, push order (registration
    # order) decides, so a container's back-filled frame stays under
    # its contents.
    #
    # VOLATILITY CONTRACT: the returned array is only valid until the
    # next #commands_in_layer_order call — when the frame's layers
    # were pushed in non-decreasing z (the common case: content, then
    # overlays) the painter's own live command list is returned
    # as-is (a stable sort of sorted input is the identity
    # permutation, so no permuted copy is needed); the next frame's
    # Painter#clear empties it. Consumers that hold command lists
    # across frames (the sokol idle-frame cache, capybara
    # #texts/#screenshot) hold at most the LATEST result, which
    # stays valid until a new frame begins — the one-frame lifetime
    # they already assume. A mid-frame layer regression (a low-z
    # command AFTER a high-z one — e.g. the deferred central panel
    # flushing after an overlay was painted) falls through to a real
    # counting sort and a fresh array.
    def commands_in_layer_order : Array(PaintCmd)
      # Counting sort over the dense app window: count per z, prefix
      # the start offsets, then one stable placement pass — O(n + z),
      # the returned array the only allocation (the old scan was
      # O(layers × commands), see FPS_OPTIMIZATION.md §7). Layers
      # outside [0, MAX_LAYER_Z] (a document's CSS z-index spanning
      # the Int32 domain) take the comparison fallback — order-stable
      # sort by z, insertion order breaking ties.
      #
      # The hot scan is BLOCK-FREE on purpose (zero-alloc floor): a
      # block over @layers captures self, and a captured block
      # (sort!/map/Proc-args) boxes its closure in the method PROLOGUE
      # — the early returns below never got a chance. The two closure
      # fallbacks live in their own private methods, entered only when
      # the frame is actually unsorted.
      n = @commands.size
      return Array(PaintCmd).new(0) if n.zero?
      layers = @layers.to_unsafe
      sorted = true
      dense = true
      prev = -1
      i = 0
      while i < n
        z = layers[i]
        sorted = false if z < prev
        prev = z
        if z < 0 || z > MAX_LAYER_Z
          dense = false
        end
        i += 1
      end
      Egui::Bench.count(sorted ? "layers.sorted" : "layers.unsorted")
      return @commands if sorted
      return commands_in_layer_order_sparse unless dense
      commands_in_layer_order_dense(n)
    end

    # Comparison fallback (rare: CSS z-index outside [0, MAX_LAYER_Z]):
    # order-stable sort by z, insertion order breaking ties.
    private def commands_in_layer_order_sparse : Array(PaintCmd)
      n = @commands.size
      order = (0...n).to_a
      order.sort! do |a, b|
        r = @layers[a] <=> @layers[b]
        r.zero? ? a <=> b : r
      end
      commands = @commands.to_unsafe
      order.map { |i| commands[i] }
    end

    # Counting-sort path (unsorted but dense z window).
    private def commands_in_layer_order_dense(n : Int32) : Array(PaintCmd)
      @z_counts.fill(0)
      counts = @z_counts.to_unsafe
      cursors = @z_cursors.to_unsafe
      layers = @layers.to_unsafe
      n.times { |i| counts[layers[i]] += 1 }
      total = 0
      (0..MAX_LAYER_Z).each do |z|
        cursors[z] = total
        total += counts[z]
      end
      # Pointer pass (no bounds checks): a stable placement into the
      # prefixed buckets — for each z, ascending insertion order.
      # The output is the painter's own persistent buffer (m2-gc
      # >M2-T2: the old Array.build(n) allocated ~448 B × n every
      # unsorted frame — window-over-panel layouts regress layers
      # EVERY frame): grown to high-water, truncated to n, refilled.
      # Volatility contract: valid until the next call.
      out = @sorted_commands
      if out.size < n
        (out.size...n).each { out << NoopCmd.new }
      elsif out.size > n
        out.truncate(0...n)
      end
      commands = @commands.to_unsafe
      buffer = out.to_unsafe
      n.times do |i|
        z = layers[i]
        buffer[cursors[z]] = commands[i]
        cursors[z] += 1
      end
      out
    end
  end
end
