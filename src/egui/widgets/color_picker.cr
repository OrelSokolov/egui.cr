# Port of egui_upstream/crates/egui/src/widgets/color_picker.rs
# (simplified: SV square + hue bar + alpha bar + swatch; no hue wheel).
#
# The SV square and hue bar are small procedurally generated RGBA
# textures (created once via the TextureRegistry — GPU on the sokol
# backend, dummy ids in specs) drawn as ImageCmd and scaled up.
# The alpha bar is a cached white→transparent ramp texture tinted with
# the current RGB over a checkerboard. Dragging any control edits the
# Hsva; the result flows out through the Ui#color_edit32 block.
#
# The readout below the swatch is EDITABLE: the hex field (#RGB,
# #RRGGBB, #RRGGBBAA — a TextEdit, commits live while typing and on
# Enter / blur via #field_commit) shares its row with the alpha as a
# NumberInput spin box (0..100 percents — the "%" is a painted suffix,
# only the number is typed); the per-channel R / G / B NumberInput
# spin boxes (0..255) fill the row below — the updown arrows, Up/Down
# keys and the wheel step them, typing commits on Enter or blur, and
# the widget owns parsing/validation itself. The whole content is
# inset by PAD on every side so the picker reads as a framed panel.

module Egui
  class ColorPicker
    include Widget

    SV_SIZE  = 64
    HUE_W    = 64

    # Inner padding on every side (the picker doesn't hug the popup's
    # edge) and the gap between the R/G/B/A percent fields.
    PAD = 8.0
    GAP = 4.0

    def initialize(@color : Color32)
    end

    def ui(ui : Ui) : Response
      id = ui.next_widget_id
      # Upstream `color_cache_get`: prefer the Hsva this exact color was
      # produced from — from_color of a near-white color yields hue 0
      # (red), which would flip the square and the hue cursor to red as
      # soon as a drag crosses into the white corner.
      hsv = ui.ctx.memory.color_cache[@color]? || Hsva.from_color(@color)
      size = 180.0

      # --- SV square -----------------------------------------------------
      # PAD insets the whole content (square, bars, swatch, fields)
      # from the popup's edges.
      square = Rect.from_min_size(
        Pos2.new(ui.cursor.x + PAD, ui.cursor.y + PAD),
        Vec2.new(size, size))
      sv_tex = sv_texture(ui.ctx, hsv.h)
      ui.painter.image(square, sv_tex)

      sv_id = id.child(1)
      sv_resp = ui.interact(square, sv_id, Sense.click_and_drag | Sense::Focusable)
      hsv = drag_sv(ui, hsv, square) if sv_resp.dragged? || sv_resp.clicked?

      # cursor dot on the square
      cx = square.left + hsv.s * square.width
      cy = square.bottom - hsv.v * square.height
      ui.painter.circle_stroke(Pos2.new(cx, cy), 5.0,
        ui.style.visuals.text_color, 2.0)

      # --- hue bar -------------------------------------------------------
      bar_h = 16.0
      bar = Rect.from_min_size(
        Pos2.new(square.left, square.bottom + 6.0),
        Vec2.new(size, bar_h))
      hue_tex = hue_texture(ui.ctx)
      # The full rainbow across the bar; the cursor marks the current
      # hue (upstream `color_slider_1d` paints the whole gradient too).
      ui.painter.image(bar, hue_tex)

      hue_id = id.child(2)
      hue_resp = ui.interact(bar, hue_id, Sense.click_and_drag | Sense::Focusable)
      hsv = drag_hue(ui, hsv, bar) if hue_resp.dragged? || hue_resp.clicked?

      # hue cursor mark
      hx = bar.left + hsv.h * bar.width
      ui.painter.line(Pos2.new(hx, bar.top - 2.0),
        Pos2.new(hx, bar.bottom + 2.0), 2.0, ui.style.visuals.text_color)

      # --- alpha bar -----------------------------------------------------
      alpha = Rect.from_min_size(
        Pos2.new(square.left, bar.bottom + 6.0),
        Vec2.new(size, bar_h))
      paint_checkerboard(ui.painter, alpha)
      # The cached ramp is white with alpha 0→1; tinting with the opaque
      # version of the current color turns it into that color's alpha
      # gradient (ImageCmd tint multiplies per texel).
      tint = Hsva.new(hsv.h, hsv.s, hsv.v, 1.0).to_color
      ui.painter.image(alpha, alpha_texture(ui.ctx), tint: tint)

      alpha_id = id.child(3)
      alpha_resp = ui.interact(alpha, alpha_id,
        Sense.click_and_drag | Sense::Focusable)
      hsv = drag_alpha(ui, hsv, alpha) if alpha_resp.dragged? || alpha_resp.clicked?

      # alpha cursor mark
      ax = alpha.left + hsv.a * alpha.width
      ui.painter.line(Pos2.new(ax, alpha.top - 2.0),
        Pos2.new(ax, alpha.bottom + 2.0), 2.0, ui.style.visuals.text_color)

      # --- swatch ---------------------------------------------------------
      swatch = Rect.from_min_size(Pos2.new(bar.left, alpha.bottom + 6.0),
        Vec2.new(size, 12.0))
      paint_checkerboard(ui.painter, swatch)
      ui.painter.rect(swatch, 3.0, hsv.to_color,
        ui.style.visuals.button_stroke, 1.0)

      # --- name + hex / rgb / alpha inputs -------------------------------
      # Real TextEdit fields (caret, drag-select, clipboard): the color
      # name stays a bold Label; the hex value is a TextEdit (free-form
      # text, #field_commit); the R / G / B channels and the alpha are
      # NumberInput spin boxes — the updown arrows, the Up/Down keys
      # and the wheel step them, typing commits on Enter or blur, and
      # the widget owns parsing/validation (digits only, range-clamped)
      # itself. The alpha's "%" is a PAINTED suffix — only the number
      # is typed.
      color = hsv.to_color
      ui.cursor = Pos2.new(square.left, swatch.bottom + 4.0)
      name_resp = ui.add(Label.new(
        RichText.new(self.class.color_name(color)).bold, wrap: false))

      # Field widths are measured, not fixed: a field must FIT its
      # widest content ("#RRGGBBAA", "100%") with slack, so at large
      # font sizes the fields grow instead of clipping their values.
      # The hex field and the alpha spin box SHARE one row under the
      # name; R / G / B fill the row below.
      fonts = ui.ctx.fonts_for(ui.style.font_family)
      font_size = ui.style.font_size
      # TextEdit's horizontal inset (button padding + border), one per
      # side — see its own layout math.
      inset_x = (ui.style.spacing.button_padding.x + 2.0) * 2.0
      # NumberInput's spinner column (see its own layout).
      spin_w = 16.0
      fit_w = ->(text : String) do
        fonts.measure(text, font_size).x + inset_x + 6.0
      end
      alpha_w = fonts.measure("100%", font_size).x + inset_x + spin_w + 6.0
      hex_w = {size - alpha_w - GAP, fit_w.call("#RRGGBBAA")}.max

      # hex: #RGB / #RRGGBB / #RRGGBBAA
      hex_id = id.child(4)
      # The edit buffer lives in IdTypeMap under the picker id — mark
      # it used so end-frame pruning keeps the cell (it has no
      # #interact call of its own; see Memory#use_id).
      ui.ctx.memory.use_id(hex_id)
      hex_buf = ui.ctx.memory.data.get_string(hex_id, "")
      hex_row_y = name_resp.rect.bottom + 4.0
      ui.cursor = Pos2.new(square.left, hex_row_y)
      hex_resp = ui.add(TextEdit.new(
        hex_buf.empty? ? hex_text(color) : hex_buf,
        hint: "#RRGGBB", width: hex_w))
      if hex_resp.changed? &&
         (parsed = self.class.parse_hex?(hex_resp.widget_text.not_nil!))
        hsv = hsv_for(parsed, hsv)
      end
      if (text = field_commit(ui, hex_id, hex_resp))
        if (parsed = self.class.parse_hex?(text))
          hsv = hsv_for(parsed, hsv)
          ui.ctx.memory.data.set_string(hex_id, "")
        end
      end
      hex_buf = ui.ctx.memory.data.get_string(hex_id, "")
      unless hex_buf.empty? || self.class.parse_hex?(hex_buf)
        paint_invalid(ui, hex_resp.rect)
      end

      # alpha, in percents — a NumberInput spin box sharing the hex
      # row: 0..100, the "%" painted as the suffix
      alpha_value = (color.a.to_f64 / 255.0 * 100.0).round.to_i32
      ui.cursor = Pos2.new(hex_resp.rect.right + GAP, hex_row_y)
      alpha_resp = ui.add(
        NumberInput.new(alpha_value, range: 0..100, suffix: "%"))
      if alpha_resp.changed? && (v = alpha_resp.widget_value)
        hsv = Hsva.new(hsv.h, hsv.s, hsv.v, v / 100.0)
      end

      # R / G / B channels — NumberInput spin boxes (0..255) in the
      # row below, natural width
      row_y = {hex_resp.rect.bottom, alpha_resp.rect.bottom}.max + 4.0
      channels = [color.r.to_i32, color.g.to_i32, color.b.to_i32]
      channel_resps = [] of Response
      ch_x = square.left
      channels.each_index do |i|
        ui.cursor = Pos2.new(ch_x, row_y)
        resp = ui.add(NumberInput.new(channels[i], range: 0..255))
        if resp.changed? && (v = resp.widget_value)
          channels[i] = v.to_i32
          hsv = hsv_for(
            Color32.rgba(channels[0], channels[1], channels[2], color.a),
            hsv)
        end
        ch_x = resp.rect.right + GAP
        channel_resps << resp
      end

      outer = Rect.from_min_size(
        Pos2.new(square.left - PAD, square.top - PAD),
        Vec2.new({size + PAD * 2.0,
                  (channel_resps + [name_resp, hex_resp,
                                    alpha_resp]).max_of(&.rect.right) -
                    (square.left - PAD)}.max,
          channel_resps.last.rect.bottom - (square.top - PAD)))
      ui.min_rect = ui.min_rect.union(outer)
      ui.cursor = Pos2.new(ui.max_rect.min.x,
        outer.bottom + ui.style.spacing.item_spacing.y)

      response = ui.interact(outer, id, Sense.none)
      new_color = hsv.to_color
      if new_color != @color
        response.widget_color = new_color
        response.mark_changed
      end
      # Upstream `color_cache_set`: remember which Hsva this color came
      # from so the hue survives the next frame's from_color roundtrip.
      # Bounded like upstream's FixedCache (dropped wholesale at 1024).
      cache = ui.ctx.memory.color_cache
      cache.clear if cache.size >= 1024
      cache[new_color] = hsv
      response
    end

    private def drag_sv(ui : Ui, hsv : Hsva, rect : Rect) : Hsva
      pos = ui.ctx.input.pointer_pos.not_nil!
      s = ((pos.x - rect.left) / rect.width).clamp(0.0, 1.0)
      v = (1.0 - (pos.y - rect.top) / rect.height).clamp(0.0, 1.0)
      Hsva.new(hsv.h, s, v, hsv.a)
    end

    private def drag_hue(ui : Ui, hsv : Hsva, rect : Rect) : Hsva
      pos = ui.ctx.input.pointer_pos.not_nil!
      h = ((pos.x - rect.left) / rect.width).clamp(0.0, 0.9999)
      Hsva.new(h, hsv.s, hsv.v, hsv.a)
    end

    private def drag_alpha(ui : Ui, hsv : Hsva, rect : Rect) : Hsva
      pos = ui.ctx.input.pointer_pos.not_nil!
      a = ((pos.x - rect.left) / rect.width).clamp(0.0, 1.0)
      Hsva.new(hsv.h, hsv.s, hsv.v, a)
    end

    # `#RRGGBB` — the common 6-digit form; the 8-digit #RRGGBBAA form
    # also parses (the hex field accepts both).
    private def hex_text(color : Color32) : String
      "#%02X%02X%02X" % [color.r, color.g, color.b]
    end

    # --- parsers / validators (the editable readout fields) -----------

    # `#RGB`, `#RRGGBB`, `#RRGGBBAA` — the hash optional,
    # case-insensitive, `#RGB` expands each digit (CSS shorthand).
    # nil = not a color.
    def self.parse_hex?(text : String) : Color32?
      s = text.strip.downcase
      s = s[1..] if s.starts_with?('#')
      return nil unless {3, 6, 8}.includes?(s.size)
      return nil unless s.matches?(/\A[0-9a-f]+\z/)
      case s.size
      when 3
        Color32.rgb(s[0..0].to_i32(16) * 17,
          s[1..1].to_i32(16) * 17, s[2..2].to_i32(16) * 17)
      when 6
        Color32.rgb(s[0..1].to_i32(16), s[2..3].to_i32(16),
          s[4..5].to_i32(16))
      else
        Color32.rgba(s[0..1].to_i32(16), s[2..3].to_i32(16),
          s[4..5].to_i32(16), s[6..7].to_i32(16))
      end
    end

    # One R/G/B channel: an integer 0..255. nil = invalid.
    def self.parse_channel?(text : String) : Int32?
      v = text.strip.to_i32?
      return nil if v.nil?
      return nil unless v >= 0 && v <= 255
      v
    end

    # PERCENT validator: 0..100, the `%` optional, fractional ok;
    # returns the value scaled to 0.0..1.0. Out-of-range or non-numeric
    # text is nil (the field shows the danger stroke instead of
    # clamping).
    def self.parse_percent?(text : String) : Float64?
      s = text.strip
      s = s[0...-1] if s.ends_with?('%')
      v = s.to_f64?
      return nil if v.nil?
      return nil unless v >= 0.0 && v <= 100.0
      v / 100.0
    end

    # The commit protocol of the readout fields: while a field holds
    # focus its typed text lives in IdTypeMap under the picker id; on
    # the frame the user presses Enter — or the field loses focus —
    # the buffered text is returned for the caller to parse and apply.
    # A BLUR always drops the buffer (the display reverts to the
    # formatted value); Enter keeps it, so an INVALID value stays in
    # the field — fix the typo and press Enter again. The caller clears
    # the buffer itself when its parse succeeded (the display then
    # normalizes to the formatted value of the new color).
    private def field_commit(ui : Ui, buf_id : Id, resp : Response) : String?
      if resp.changed?
        ui.ctx.memory.data.set_string(buf_id, resp.widget_text.not_nil!)
      end
      if resp.has_focus? && ui.ctx.input.consume_key(KeyCode::Enter)
        ui.ctx.memory.data.get_string(buf_id, "")
      elsif resp.lost_focus?
        text = ui.ctx.memory.data.get_string(buf_id, "")
        ui.ctx.memory.data.set_string(buf_id, "")
        text
      end
    end

    # Recompute HSV from typed RGB; grays (s == 0) have no defined hue,
    # so the previous hue survives — the hue cursor doesn't jump to
    # red on every keystroke in a gray value.
    private def hsv_for(c : Color32, old : Hsva) : Hsva
      fresh = Hsva.from_color(c)
      Hsva.new(fresh.s < 1e-6 ? old.h : fresh.h, fresh.s, fresh.v,
        fresh.a)
    end

    # The danger ring around a field whose text doesn't parse — the
    # same red the default theme's `text_edit:invalid` rule uses.
    private def paint_invalid(ui : Ui, rect : Rect) : Nil
      ui.painter.rect(rect, 4.0, nil,
        DefaultTheme.invalid_stroke(ui.style.visuals.text_color), 1.5)
    end

    # Common CSS colors the readout names the swatch with: nearest match
    # in RGB space, so off-table colors show their closest name.
    COLOR_NAMES = {
      {"Black", Color32.rgb(0, 0, 0)},           {"White", Color32.rgb(255, 255, 255)},
      {"Gray", Color32.rgb(128, 128, 128)},      {"Silver", Color32.rgb(192, 192, 192)},
      {"Dark Gray", Color32.rgb(169, 169, 169)}, {"Light Gray", Color32.rgb(211, 211, 211)},
      {"Slate Gray", Color32.rgb(112, 128, 144)},
      {"Red", Color32.rgb(255, 0, 0)},           {"Dark Red", Color32.rgb(139, 0, 0)},
      {"Crimson", Color32.rgb(220, 20, 60)},     {"Firebrick", Color32.rgb(178, 34, 34)},
      {"Salmon", Color32.rgb(250, 128, 114)},    {"Pink", Color32.rgb(255, 192, 203)},
      {"Hot Pink", Color32.rgb(255, 105, 180)},  {"Magenta", Color32.rgb(255, 0, 255)},
      {"Orange", Color32.rgb(255, 165, 0)},      {"Dark Orange", Color32.rgb(255, 140, 0)},
      {"Coral", Color32.rgb(255, 127, 80)},      {"Tomato", Color32.rgb(255, 99, 71)},
      {"Gold", Color32.rgb(255, 215, 0)},        {"Yellow", Color32.rgb(255, 255, 0)},
      {"Khaki", Color32.rgb(240, 230, 140)},     {"Brown", Color32.rgb(165, 42, 42)},
      {"Saddle Brown", Color32.rgb(139, 69, 19)}, {"Chocolate", Color32.rgb(210, 105, 30)},
      {"Sandy Brown", Color32.rgb(244, 164, 96)}, {"Tan", Color32.rgb(210, 180, 140)},
      {"Beige", Color32.rgb(245, 245, 220)},     {"Maroon", Color32.rgb(128, 0, 0)},
      {"Olive", Color32.rgb(128, 128, 0)},       {"Dark Olive Green", Color32.rgb(85, 107, 47)},
      {"Yellow Green", Color32.rgb(154, 205, 50)}, {"Green Yellow", Color32.rgb(173, 255, 47)},
      {"Green", Color32.rgb(0, 128, 0)},         {"Dark Green", Color32.rgb(0, 100, 0)},
      {"Forest Green", Color32.rgb(34, 139, 34)}, {"Sea Green", Color32.rgb(46, 139, 87)},
      {"Spring Green", Color32.rgb(0, 255, 127)}, {"Lime", Color32.rgb(0, 255, 0)},
      {"Pale Green", Color32.rgb(152, 251, 152)}, {"Mint Cream", Color32.rgb(245, 255, 250)},
      {"Teal", Color32.rgb(0, 128, 128)},        {"Turquoise", Color32.rgb(64, 224, 208)},
      {"Aqua", Color32.rgb(0, 255, 255)},        {"Steel Blue", Color32.rgb(70, 130, 180)},
      {"Midnight Blue", Color32.rgb(25, 25, 112)}, {"Navy", Color32.rgb(0, 0, 128)},
      {"Blue", Color32.rgb(0, 0, 255)},          {"Royal Blue", Color32.rgb(65, 105, 225)},
      {"Cornflower Blue", Color32.rgb(100, 149, 237)}, {"Sky Blue", Color32.rgb(135, 206, 235)},
      {"Light Sky Blue", Color32.rgb(135, 206, 250)}, {"Dodger Blue", Color32.rgb(30, 144, 255)},
      {"Deep Sky Blue", Color32.rgb(0, 191, 255)},
      {"Indigo", Color32.rgb(75, 0, 130)},       {"Purple", Color32.rgb(128, 0, 128)},
      {"Violet", Color32.rgb(238, 130, 238)},    {"Dark Violet", Color32.rgb(148, 0, 211)},
      {"Blue Violet", Color32.rgb(138, 43, 226)}, {"Lavender", Color32.rgb(230, 230, 250)},
      {"Orchid", Color32.rgb(218, 112, 214)},    {"Plum", Color32.rgb(221, 160, 221)},
    }

    def self.color_name(color : Color32) : String
      COLOR_NAMES.min_by do |_, c|
        dr = color.r.to_i32 - c.r.to_i32
        dg = color.g.to_i32 - c.g.to_i32
        db = color.b.to_i32 - c.b.to_i32
        dr * dr + dg * dg + db * db
      end[0]
    end

    # One 64x64 texture: horizontal saturation, vertical value, baked
    # at a hue quantized to 1/60 steps — cached in Memory#texture_cache
    # so at most 60 small textures ever exist per picker.
    private def sv_texture(ctx : Context, hue : Float64) : UInt64
      step = (hue * 60.0).floor.to_i.clamp(0, 59)
      key = "color_picker/sv/#{step}"
      if (cached = ctx.memory.texture_cache[key]?) && !cached.zero?
        return cached
      end

      data = Bytes.new(SV_SIZE * SV_SIZE * 4)
      h = step.to_f64 / 60.0
      SV_SIZE.times do |y|
        SV_SIZE.times do |x|
          s = x.to_f64 / (SV_SIZE - 1)
          v = 1.0 - y.to_f64 / (SV_SIZE - 1)
          c = Hsva.new(h, s, v, 1.0).to_color
          i = (y * SV_SIZE + x) * 4
          data[i] = c.r
          data[i + 1] = c.g
          data[i + 2] = c.b
          data[i + 3] = 255_u8
        end
      end
      id = ctx.textures.register_rgba(SV_SIZE, SV_SIZE, data)
      ctx.memory.texture_cache[key] = id unless id.zero?
      id
    end

    # One 64x1 texture: hue gradient across the full strip (cached).
    private def hue_texture(ctx : Context) : UInt64
      key = "color_picker/hue"
      if (cached = ctx.memory.texture_cache[key]?) && !cached.zero?
        return cached
      end

      data = Bytes.new(HUE_W * 4)
      HUE_W.times do |x|
        c = Hsva.new(x.to_f64 / HUE_W, 1.0, 1.0, 1.0).to_color
        i = x * 4
        data[i] = c.r
        data[i + 1] = c.g
        data[i + 2] = c.b
        data[i + 3] = 255_u8
      end
      id = ctx.textures.register_rgba(HUE_W, 1, data)
      ctx.memory.texture_cache[key] = id unless id.zero?
      id
    end

    # One 64x1 texture: white with a straight-alpha ramp 0→255
    # (cached). The picker draws it tinted with the current RGB, so the
    # ramp itself is color-independent and never re-created.
    private def alpha_texture(ctx : Context) : UInt64
      key = "color_picker/alpha"
      if (cached = ctx.memory.texture_cache[key]?) && !cached.zero?
        return cached
      end

      data = Bytes.new(HUE_W * 4)
      HUE_W.times do |x|
        i = x * 4
        data[i] = 255_u8
        data[i + 1] = 255_u8
        data[i + 2] = 255_u8
        data[i + 3] = (x.to_f64 / (HUE_W - 1) * 255.0).round.to_u8
      end
      id = ctx.textures.register_rgba(HUE_W, 1, data)
      ctx.memory.texture_cache[key] = id unless id.zero?
      id
    end

    # Alternating gray squares behind semi-transparent fills (upstream
    # `paint_checkerboard`) — the alpha bar and the swatch use it so the
    # transparency is visible.
    private def paint_checkerboard(painter : Painter, rect : Rect) : Nil
      cell = 8.0
      light = Color32.rgb(152, 152, 152)
      dark = Color32.rgb(96, 96, 96)
      row = 0
      y = rect.top
      while y < rect.bottom
        col = 0
        x = rect.left
        while x < rect.right
          color = (row + col).even? ? light : dark
          w = {cell, rect.right - x}.min
          h = {cell, rect.bottom - y}.min
          painter.rect(Rect.from_min_size(Pos2.new(x, y), Vec2.new(w, h)),
            0.0, fill: color)
          x += cell
          col += 1
        end
        y += cell
        row += 1
      end
    end
  end
end
