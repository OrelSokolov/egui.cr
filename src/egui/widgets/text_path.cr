# SVG `<textPath>` for the widget layer — text set along a path,
# glyph-accurate like a browser: the run is measured through the real
# font stack (`Fonts#measure`, kerning and letter-spacing included),
# each glyph's baseline point is projected onto the path by arc length
# and rotated to the local tangent — one `TextCmd` per glyph with an
# `Affine2` (the tangent rotation about the glyph anchor). A wrapping
# box's animated `transform` composes on top through the painter's
# frame stamping (`stamp`: abs ∘ inner), so the classic «rotating ring
# of text» needs no per-letter CSS — one element, one animation.
#
# Path support: `M/m L/l H/h V/v A/a Z/z` — the grammar the circular
# `textPath` idiom uses (`M cx,cy m -r,0 a r,r 0 1,1 2r,0 …`). Arcs
# convert from SVG's endpoint form to center form (the F.6 appendix)
# and sample into the polyline; `C/Q/S/T` segments are NOT parsed (a
# warning fires once, nothing renders) — extend the walker when an
# artwork needs them.
#
# Sizing follows the Svg widget's contract: path coordinates live in
# the source viewBox; the art fits the allocated rect aspect-preserving
# and centered, so a `viewBox="0 0 200 200"` source renders 1:1 in a
# 200×200 box and scales cleanly anywhere else.
#
# `text_length` (SVG `textLength`) remaps the run's advances onto the
# given arc length; `length_adjust_glyphs` (`lengthAdjust="spacingAnd-
# Glyphs"`) also scales the glyph size by the same factor, `spacing`
# (the SVG default) stretches only the gaps.

module Egui
  class TextPath
    include Widget

    BLACK = Color32.rgb(0, 0, 0)

    # A parsed `d` attribute: a polyline with cumulative arc lengths.
    class Path
      struct Sample
        getter x : Float64
        getter y : Float64
        getter s : Float64 # cumulative arc length at this point
        def initialize(@x, @y, @s); end
      end

      getter samples : Array(Sample)
      getter length : Float64

      def initialize(d : String)
        @samples = [] of Sample
        @length = 0.0
        # pen / subpath-start / "a moveto happened, nothing drawn yet"
        @pen_x = 0.0
        @pen_y = 0.0
        @sx = 0.0
        @sy = 0.0
        @pending_start = true
        @drawn_any = false
        parse(d.strip)
      end

      # Point and unit tangent at arc length `s` (clamped): the tangent
      # points along the path's direction of travel.
      def point_at(s : Float64) : {Pos2, Vec2}
        pts = @samples
        return {Pos2.new(0.0, 0.0), Vec2.new(1.0, 0.0)} if pts.size < 2
        s = s.clamp(0.0, @length)
        lo = 0
        hi = pts.size - 1
        while lo < hi # first sample with s_i >= s
          mid = (lo + hi) // 2
          if pts[mid].s >= s
            hi = mid
          else
            lo = mid + 1
          end
        end
        i = lo.clamp(1, pts.size - 1)
        a = pts[i - 1]
        b = pts[i]
        seg = b.s - a.s
        t = seg <= 1e-9 ? 0.0 : (s - a.s) / seg
        dx = b.x - a.x
        dy = b.y - a.y
        n = Math.sqrt(dx * dx + dy * dy)
        tan = n <= 1e-9 ? Vec2.new(1.0, 0.0) : Vec2.new(dx / n, dy / n)
        {Pos2.new(a.x + dx * t, a.y + dy * t), tan}
      end

      # --- d-attribute walker ------------------------------------------
      private def parse(d : String)
        cmd = '\0'
        i = 0
        while i < d.size
          if d[i].ascii_letter?
            cmd = d[i]
            i += 1
          elsif cmd == '\0'
            return
          end
          rel = cmd.lowercase?
          case cmd.downcase
          when 'm'
            vals, i = read_n(d, i, 2)
            return unless vals
            nx, ny = vals.not_nil!
            @pen_x = rel ? @pen_x + nx : nx
            @pen_y = rel ? @pen_y + ny : ny
            moveto(@pen_x, @pen_y)
            cmd = rel ? 'l' : 'L' # implicit lineto after moveto
          when 'l'
            vals, i = read_n(d, i, 2)
            return unless vals
            nx, ny = vals.not_nil!
            emit(rel ? @pen_x + nx : nx, rel ? @pen_y + ny : ny)
          when 'h'
            vals, i = read_n(d, i, 1)
            return unless vals
            emit(rel ? @pen_x + vals.not_nil![0] : vals.not_nil![0], @pen_y)
          when 'v'
            vals, i = read_n(d, i, 1)
            return unless vals
            emit(@pen_x, rel ? @pen_y + vals.not_nil![0] : vals.not_nil![0])
          when 'z'
            emit(@sx, @sy)
            moveto(@sx, @sy) # Z parks the pen back at the subpath start
            i = skip_sep(d, i)
          when 'a'
            vals, i = read_n(d, i, 7)
            return unless vals
            rx, ry, rot, large, sweep, x2, y2 = vals.not_nil!
            ax = rel ? @pen_x + x2 : x2
            ay = rel ? @pen_y + y2 : y2
            arc(rx, ry, rot, large != 0.0, sweep != 0.0, ax, ay)
          else
            STDERR.puts "TextPath: unsupported d-segment '#{cmd}' — " \
                        "M/L/H/V/A/Z only; nothing renders"
            return
          end
          i = skip_sep(d, i)
        end
        @length = @samples.last?.try(&.s) || 0.0
      end

      # A moveto: the pen teleports without drawing. The next #emit
      # stamps the subpath's start first (see there).
      private def moveto(x : Float64, y : Float64) : Nil
        @pen_x = x
        @pen_y = y
        @sx = x
        @sy = y
        @pending_start = true
      end

      # A DRAWN point: the polyline's arc length grows by the segment
      # from the previous DRAWN point. A moveto since the last draw
      # opens a subpath: its start lands at the CURRENT cumulative
      # length (the inter-subpath hop contributes NOTHING — SVG
      # getTotalLength counts drawn segments only). Leading moveto
      # chains (M 100,100 m -75,0 …) carry the path's start along to
      # the last one: getPointAtLength(0) is the first DRAWN point.
      private def emit(x : Float64, y : Float64) : Nil
        if @pending_start
          s0 = @samples.last?.try(&.s) || 0.0
          if @drawn_any
            @samples << Sample.new(@pen_x, @pen_y, s0) # zero-length break
          else
            @samples = [Sample.new(@pen_x, @pen_y, 0.0)] # the start rides
          end
          @pending_start = false
        end
        dx = x - @pen_x
        dy = y - @pen_y
        seg = Math.sqrt(dx * dx + dy * dy)
        s0 = @samples.last?.try(&.s) || 0.0
        @samples << Sample.new(x, y, s0 + seg) unless seg <= 1e-9
        @pen_x = x
        @pen_y = y
        @drawn_any = true
      end

      private def push(x : Float64, y : Float64) : Nil
        if (prev = @samples.last?)
          dx = x - prev.x
          dy = y - prev.y
          seg = Math.sqrt(dx * dx + dy * dy)
          return if seg <= 1e-9 # duplicate point
          @samples << Sample.new(x, y, prev.s + seg)
        else
          @samples << Sample.new(x, y, 0.0)
        end
      end

      # SVG endpoint arc → center parameterization (F.6) → polyline.
      # The arc starts at the current pen and ends at (x1, y1).
      private def arc(rx, ry, rot, large, sweep, x1, y1) : Nil
        rx = rx.abs; ry = ry.abs
        if rx < 1e-9 || ry < 1e-9
          emit(x1, y1)
          return
        end
        phi = rot * Math::PI / 180.0
        cos_p = Math.cos(phi); sin_p = Math.sin(phi)
        # F.6.5: translate+rotate the endpoints to the unit-circle frame
        dx = (@pen_x - x1) / 2.0; dy = (@pen_y - y1) / 2.0
        x1p = cos_p * dx + sin_p * dy
        y1p = -sin_p * dx + cos_p * dy
        # F.6.6: out-of-range radii correction
        lam = x1p * x1p / (rx * rx) + y1p * y1p / (ry * ry)
        if lam > 1.0
          k = Math.sqrt(lam)
          rx *= k; ry *= k
        end
        sign = large != sweep ? 1.0 : -1.0
        num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
        den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
        co = den <= 1e-12 ? 0.0 : sign * Math.sqrt({num / den, 0.0}.max)
        cxp = co * rx * y1p / ry
        cyp = -co * ry * x1p / rx
        cx = cos_p * cxp - sin_p * cyp + (@pen_x + x1) / 2.0
        cy = sin_p * cxp + cos_p * cyp + (@pen_y + y1) / 2.0
        # F.6.7: start/end angles
        angle = ->(ax : Float64, ay : Float64) do
          a = Math.atan2(ay, ax)
          a += 2.0 * Math::PI if a < 0
          a
        end
        th0 = angle.call((x1p - cxp) / rx, (y1p - cyp) / ry)
        th1 = angle.call((-x1p - cxp) / rx, (-y1p - cyp) / ry)
        dth = th1 - th0
        if !sweep && dth > 0
          dth -= 2.0 * Math::PI
        elsif sweep && dth < 0
          dth += 2.0 * Math::PI
        end
        # ~4 samples per radius unit of arc, 8..720 clamped
        steps = {(dth.abs * {rx, ry}.max / 4.0).ceil.to_i, 8}.max.clamp(8..720)
        steps.times do |k|
          t = th0 + dth * (k + 1) / steps
          emit(cx + rx * Math.cos(t) * cos_p - ry * Math.sin(t) * sin_p,
               cy + rx * Math.cos(t) * sin_p + ry * Math.sin(t) * cos_p)
        end
      end

      # One number at `i` (separators skipped): value + past-index.
      private def read1(d : String, i : Int32) : {Float64?, Int32}
        i = skip_sep(d, i)
        start = i
        i += 1 if i < d.size && (d[i] == '-' || d[i] == '+')
        seen_digit = false
        while i < d.size && (d[i].ascii_number? || d[i] == '.')
          seen_digit = true if d[i].ascii_number?
          i += 1
        end
        return {nil, i} unless seen_digit
        {d[start...i].to_f64?, i}
      end

      # `n` numbers at `i` (separators skipped): values + past-index,
      # nil on a parse failure.
      private def read_n(d : String, i : Int32, n : Int32)
        vals = Array.new(n) { 0.0 }
        n.times do |k|
          f, i = read1(d, i)
          return {nil, i} unless f
          vals[k] = f.not_nil!
        end
        {vals, i}
      end

      private def skip_sep(d : String, i : Int32) : Int32
        j = i
        while j < d.size && (d[j].whitespace? || d[j] == ',')
          j += 1
        end
        j
      end
    end

    property size : Vec2
    @text : String
    @d : String
    @font_size : Float64
    @color : Color32
    @family : String?
    @start_offset : Float64
    @text_length : Float64?
    @length_adjust_glyphs : Bool
    @path : Path

    def initialize(@text : String, @d : String,
                   @size : Vec2 = Vec2.new(200.0, 200.0),
                   @font_size : Float64 = 16.0,
                   @color : Color32 = BLACK,
                   @family : String? = nil,
                   @start_offset : Float64 = 0.0,
                   @text_length : Float64? = nil,
                   @length_adjust_glyphs : Bool = false)
      @path = Path.new(@d)
    end

    def ui(ui : Ui) : Response
      rect = ui.allocate_at_least(@size)
      paint(ui, rect)
      ui.interact(rect, ui.next_widget_id, Sense.none)
    end

    def paint(ui : Ui, rect : Rect) : Nil
      return unless @path.length > 1e-9
      return if @text.empty? || @font_size <= 0.0
      painter = ui.painter
      fonts = ui.ctx.fonts_for(@family, false, false)
      # Font-metric layout: the cumulative advance of each prefix
      # (kerning + the stack's letter-spacing included); a glyph's own
      # advance is the prefix difference. O(n²) walks over a
      # textPath-sized run — a ring of ~60 glyphs is ~3k advances.
      total = fonts.measure(@text, @font_size).x
      return if total <= 1e-9
      k = @text_length ? {@text_length.not_nil! / total, 1e-3}.max : 1.0
      size_k = @length_adjust_glyphs ? k : 1.0
      asc, desc = fonts.metrics_at(@font_size * size_k)
      em_half = (asc + desc) / 2.0
      # viewBox fit (the Svg contract): uniform scale, centered.
      scale = {rect.width / {@size.x, 1e-9}.max,
               rect.height / {@size.y, 1e-9}.max}.min
      scale = 1.0 if scale.infinite? || scale.nan?
      ox = rect.left + (rect.width - @size.x * scale) / 2.0
      oy = rect.top + (rect.height - @size.y * scale) / 2.0
      # startOffset: percents (|v| > 1) are fractions of the path
      # length, SVG semantics; small values are plain arc lengths.
      so = @start_offset
      so = so * @path.length / 100.0 if @start_offset.abs > 1.0
      pre = 0.0
      @text.each_char_with_index do |ch, ci|
        nxt = fonts.measure(@text[0, ci + 1], @font_size).x
        w = nxt - pre
        pre = nxt
        next if w <= 1e-9 # combining marks / zero-advance glyphs
        # The glyph's midpoint (advance-center) projects onto the path
        # at start_offset + center·k; the baseline LEFT edge is half a
        # glyph back along the tangent, the em box rides the normal
        # ("up" is left of the tangent — outward on a CW circle).
        s = so + (nxt - w / 2.0) * k
        p, tan = @path.point_at(s)
        theta = Math.atan2(tan.y, tan.x)
        cos_t = Math.cos(theta)
        sin_t = Math.sin(theta)
        nx = tan.y
        ny = -tan.x
        bx = ox + (p.x - tan.x * w * k / 2.0) * scale
        by = oy + (p.y - tan.y * w * k / 2.0) * scale
        ax = bx + nx * em_half
        ay = by + ny * em_half
        # Tangent rotation about the anchor — a screen-space affine the
        # backends stamp onto the glyph quad; a wrapping box's animated
        # transform composes on top (painter frames: abs ∘ inner).
        xform = Affine2.new(cos_t, sin_t, -sin_t, cos_t,
          ax - (cos_t * ax - sin_t * ay), ay - (sin_t * ax + cos_t * ay))
        painter.add(TextCmd.new(painter.clip, Pos2.new(ax, ay), ch.to_s,
          @font_size * size_k, @color, @family, false, false,
          nil, nil, nil, xform))
      end
    end
  end
end
