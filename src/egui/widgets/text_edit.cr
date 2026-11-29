# Port of egui_upstream/crates/egui/src/widgets/text_edit/ (stage 2:
# single-line WITH selection and clipboard; multi-line and IME follow
# later).
#
# Max-width mode `scroll`: the field never grows past the remaining
# width of its region (the Ui max-size rule bounds the rect); the
# text scrolls horizontally inside the fixed box instead, the offset
# stored per-id and auto-following the caret so typing at either end
# always keeps the caret (and thus the edit point) in view.
#
# Cursor position and selection anchor are system state (Int32
# CHARACTER indexes under the widget id; anchor -1 = no selection) —
# they survive
# IdTypeMap pruning like every widget cell. While focused: text edits
# at the cursor (replacing the selection when one exists), Backspace/
# Delete edit around it, Left/Right/Home/End move it (Shift extends the
# selection, Ctrl+A selects everything), Ctrl+C/X/V go through the
# Clipboard system port, Escape drops focus. Clicking places the cursor
# via Galley#x_at, double-clicking selects a word, dragging selects a
# range. The new buffer flows out through Response#widget_text.
#
# Password mode (`password: true`): the galley is laid out on a masked
# copy of the text — one BULLET (MASK_CHAR) per character — so the field
# shows circles instead of what was typed. Cursor, selection, edits
# and clipboard keep operating on the real text. The masked galley
# has exactly one circle per character, so display geometry and edit
# state share the same CHARACTER-COUNT space (Crystal String#[]/.size
# count characters, not bytes) — no byte↔char translation, only a
# clamp against the text length for stray indexes (a stale cell, a
# click mapped onto the longer hint galley).

module Egui
  class TextEdit
    include Widget

    # U+2022 BULLET — present in the bundled Noto Sans cuts (U+25CF
    # BLACK CIRCLE is NOT: app.cr installs assets/fonts via
    # install_bundled_fonts, and a missing glyph renders tofu).
    MASK_CHAR = "•"

    # Id seed for the "touched" validation flag (the user edited the
    # field or gave up focus at least once — when `:invalid` may show).
    TOUCH_SEED = 0x70CC_u64

    def initialize(@text : String, @hint : String? = nil,
                   @password : Bool = false, @focus_id : String? = nil,
                   @frame : Bool = true,
                   @cursor_style : Symbol = :line,
                   @cursor_blinks : Bool = true,
                   @width : Float64? = nil,
                   @leading_icon : Svg? = nil,
                   @required : Bool = false,
                   @pattern : Regex? = nil)
    end

    # HTML `required`: an empty field is invalid. The error surface is
    # the `:invalid` state of the `text_edit` class (`text_edit:invalid
    # { stroke: … }` in ECSS) — shown only once the user TOUCHED the
    # field (an edit, or focus given up) or a form submit was blocked
    # (`Context#form_attempted?`), browser semantics. A field inside a
    # `Ui#form` scope also registers its per-frame validity there (see
    # Form — the submit gate).
    def required(flag : Bool = true) : self
      @required = flag
      self
    end

    # HTML `pattern`: a non-empty value must match. An empty value
    # passes (only `required` catches empties — HTML constraint
    # validation rules).
    def pattern(re : Regex) : self
      @pattern = re
      self
    end

    # Fixed field width (points): native-style forms set it so the
    # field doesn't hug its text (macOS fields have a set width).
    # nil = content-sized, clamped to the region width.
    def width(w : Float64) : self
      @width = w
      self
    end

    # An SVG drawn INSIDE the field's left padding zone (an
    # NSSearchField lens — `Icon.from_file(:lucide, :search, …)`); the
    # text inset grows past the glyph so content never overlaps it.
    def leading_icon(svg : Svg) : self
      @leading_icon = svg
      self
    end

    # Styled through the `text_edit` class: `fill`, `stroke`, `rounding`
    # keys (unset keys keep the Visuals slots — see default_theme.cr).
    def style_class : String?
      "text_edit"
    end

    def style_properties : Array(StyleProp)
      StyleProps.textlike + [
        StyleProp.new("fill", :color),
        StyleProp.new("stroke", :color, states: true),
        # Per-side border widths (`stroke_width.top: 0` …) on top of
        # the shared `stroke` color.
        StyleProp.new("stroke_width", :box),
        StyleProp.new("rounding", :number, fallback: 4.0, min: 0.0),
        StyleProp.new("padding", :box)]
    end

    def ui(ui : Ui) : Response
      id = @focus_id ? ui.named_id(@focus_id.not_nil!) : ui.next_widget_id
      # Class rules through the full cascade (like TextArea): the
      # textlike keys (`text_color`, `font_*`) land in the effective
      # Style; the box keys (`fill`, `stroke`, `rounding`) are read
      # raw from the same bag at the paint sites.
      vars = style_vars(ui, id)
      style = effective_style(ui, id, vars)
      font_size = style.font_size
      fonts = ui.ctx.fonts_for(style.font_family)
      anchor_id = id.child(0x5EED_u64)
      scroll_id = id.child(0x5C20_u64)
      # The anchor cell has no #interact of its own — mark it used or
      # end-frame pruning drops the selection every frame.
      ui.ctx.memory.use_id(anchor_id)
      ui.ctx.memory.use_id(scroll_id)
      touch_id = id.child(TOUCH_SEED)
      ui.ctx.memory.use_id(touch_id)
      focused_at_start = ui.ctx.memory.focus.has_focus?(id)

      cursor = ui.ctx.memory.data.get_int(id, @text.size).clamp(0, @text.size)
      # A stale anchor cell (the buffer shrank since the selection was
      # made — an app replaced it, a combo cleared its filter) must not
      # survive past the current length: sel_max would index past the
      # string and crash the first edit.
      anchor = ui.ctx.memory.data.get_int(anchor_id, -1)
      anchor = {anchor, @text.size}.min if anchor > @text.size
      new_text = @text
      changed = false

      # Keyboard BEFORE layout: an edit made this frame must size the
      # field this frame. Sizing from a pre-edit galley leaves the rect
      # one frame behind the text, and the caret auto-follow then scrolls
      # against that stale view — while typing at the end the field keeps
      # growing yet the text slides left (and snaps back once typing
      # pauses), which reads as the field jittering. Focus is read
      # straight from memory so the edit lands before the galley exists
      # (a focusing click types from the next frame on).
      if ui.ctx.memory.focus.has_focus?(id)
        ui.ctx.memory.focus.lock_arrows(horizontal: true, vertical: true)
        ui.ctx.memory.focus.text_input! # raises the on-screen keyboard
        new_text, cursor, anchor, changed =
          handle_keyboard(ui.ctx, @text, cursor, anchor)
        ui.ctx.request_repaint if @cursor_blinks # caret blink
      end
      # Clipboard context menu commands (TextEditMenu — long-press /
      # secondary): applied after the keyboard pass; the returned flag
      # ORs in so a menu edit keeps the changed pipeline alive.
      new_text, cursor, anchor, menu_changed =
        TextEditMenu.apply(ui.ctx, id, new_text, cursor, anchor,
          single_line: true)
      changed |= menu_changed

      # Password mode replaces every character with MASK_CHAR for
      # display; the masked galley has exactly one bullet per
      # character, so display geometry and edit state share the same
      # CHARACTER-COUNT space (see the header comment). The lambdas
      # clamp stray indexes so they never reach the string slices as
      # out-of-bounds.
      display = new_text
      display = String.build { |b| new_text.each_char { b << MASK_CHAR } } if @password
      n_chars = new_text.size
      # Edit-state index → galley index, and cursor_at result →
      # edit-state index: identity, bounded to the text length.
      d_idx = ->(i : Int32) { i.clamp(0, n_chars) }
      r_idx = d_idx

      shown = new_text.empty? && (hint = @hint) ? hint : display
      galley = fonts.layout([TextRun.new(shown, font_size)])

      # `padding` class box (falls back to Spacing#button_padding) —
      # a platform theme sets tight macOS metrics (26pt field, ~8pt
      # text inset) without moving the default.
      bp = style.spacing.button_padding
      pad = style_vars(ui, id).box?("padding") ||
            StyleBox.new(bp.y, bp.x, bp.y, bp.x)
      # The border stroke is drawn INSIDE the rect (backend inset), so
      # the layout reserves it on every side: text, selection and caret
      # start past it (upstream expands the frame inner_margin the same
      # way). Reserved at the focused width so focusing doesn't jitter.
      border = 2.0
      # Leading icon: a font-size square in the left padding zone, the
      # text inset advances past it (icon + the standard icon gap).
      icon_side = @leading_icon ? font_size : 0.0
      icon_w = @leading_icon ? icon_side + style.spacing.icon_spacing : 0.0
      inset = Vec2.new(pad.left + border + icon_w, pad.bottom + border)
      # An empty field with no hint lays out to a zero-height galley
      # (no rows) — fall back to the line height, the same one the
      # caret uses, so the field keeps its height before the first
      # character gives the galley a real row.
      line_h = {galley.size.y, font_size * Fonts::LINE_H_FACTOR}.max
      # Max-width mode `scroll`: natural width clamped to what the
      # region has left — the field never grows past its parent's
      # right edge, long text scrolls inside instead.
      natural_w = {galley.size.x, style.spacing.interact_size.x}.max +
                  inset.x * 2.0
      size = Vec2.new(@width || {natural_w, ui.available_width}.min,
        {line_h, style.spacing.interact_size.y}.max + inset.y * 2.0)
      size = styled_size(size, style_vars(ui, id), ui, id)
      rect = ui.allocate_at_least(size)
      view_w = {rect.width - inset.x * 2.0, 0.0}.max
      scroll = ui.ctx.memory.data.get_f64(scroll_id, 0.0)
      response = ui.interact(rect, id,
        Sense::Click | Sense::Drag | Sense::Focusable)
      # Upstream: text caret cursor over the edit field.
      ui.ctx.set_cursor_icon(CursorIcon::Text) if response.hovered?

      # Press places the caret immediately (real input); a synthetic
      # same-frame press+release arrives classified as a click and does
      # the same on release. Double-click selects a word. The touch
      # LONG-PRESS focuses and places the caret too — the context menu
      # it opens (TextEditMenu below) works on a live caret.
      lp_fired = ui.ctx.memory.long_press_fired? &&
                 (lpos = ui.ctx.memory.long_press_pos) &&
                 rect.contains?(lpos) ? true : false
      if response.pressed? || response.clicked? || lp_fired
        response.request_focus
        if (pos = ui.ctx.input.pointer_pos)
          # Long-press selects the WORD under the finger (Android
          # semantics) — same as double-click — so Copy/Cut in the
          # menu it opens are live.
          if response.double_clicked? || lp_fired
            cursor, anchor = word_range(new_text,
              r_idx.call(cursor_at(fonts, galley, rect, inset, scroll, pos.x)))
          else
            cursor = r_idx.call(cursor_at(fonts, galley, rect, inset, scroll, pos.x))
            anchor = cursor
          end
        end
      end
      # egui: a press outside the field surrenders focus (this is what
      # lowers the on-screen keyboard on touch platforms).
      if response.has_focus? && response.clicked_elsewhere?
        ui.ctx.memory.focus.clear
      end
      # Drag-select: the anchor stays where the press put it, the caret
      # follows the pointer (a drag with no prior press anchors here).
      if response.drag_started? && (pos = ui.ctx.input.pointer_pos) && anchor == -1
        anchor = r_idx.call(cursor_at(fonts, galley, rect, inset, scroll, pos.x))
      end
      if response.dragged? && (pos = ui.ctx.input.pointer_pos)
        cursor = r_idx.call(cursor_at(fonts, galley, rect, inset, scroll, pos.x))
      end

      ui.ctx.memory.data.set_int(id, cursor)
      ui.ctx.memory.data.set_int(anchor_id, anchor)

      # Caret auto-follow: while focused, shift the horizontal scroll
      # so the caret stays inside the view (typing at either end,
      # Home/End, clicks past the visible edge). Re-clamped against
      # the content so shrinking text pulls the offset back.
      max_scroll = {galley.size.x - view_w, 0.0}.max
      scroll = scroll.clamp(0.0, max_scroll)
      if response.has_focus?
        caret_x = galley.x_at(0, d_idx.call(cursor), fonts)
        if caret_x < scroll
          scroll = caret_x
        elsif caret_x + 1.0 > scroll + view_w
          scroll = caret_x + 1.0 - view_w
        end
        scroll = scroll.clamp(0.0, max_scroll)
      end
      ui.ctx.memory.data.set_f64(scroll_id, scroll)

      visuals = style.visuals
      # --- validation (`required`/`pattern`, HTML semantics) ----------
      # Touched: the user edited the field once, or gave up focus after
      # holding it — either way `:invalid` may show from now on. A
      # blocked form submit (attempted) reveals errors in untouched
      # fields too, like the browser's submit-time validity pass.
      touched = ui.ctx.memory.data.get_int(touch_id, 0) == 1
      touched = true if changed || (focused_at_start && !response.has_focus?)
      ui.ctx.memory.data.set_int(touch_id, 1) if touched &&
        ui.ctx.memory.data.get_int(touch_id, 0) == 0
      # HTML constraint order: `required` catches empties, `pattern`
      # only judges non-empty values.
      invalid = (@required && new_text.empty?) ||
                ((p = @pattern) && !new_text.empty? && !new_text.matches?(p)) ? true : false
      form_id = ui.ctx.current_form_id
      if form_id
        ui.ctx.register_form_input(form_id, id, invalid)
        invalid &&= touched || ui.ctx.form_attempted?(form_id)
      else
        invalid &&= touched
      end
      # `text_edit` class keys (fill/stroke/rounding) fall back to the
      # browser's DEFAULT input look: window_fill field (white in the
      # light theme), gray border, accent border on focus — so an
      # unstyled field matches the HTML the markup came from. An
      # invalid-and-shown field resolves the `:invalid` state bag
      # instead (the default theme paints a danger stroke there).
      te_vars = invalid ? style_vars(ui, id, "invalid") : vars
      # The browser's validation bubble (Chrome's :invalid tooltip):
      # while the error is live and the field is FOCUSED, the standard
      # message rides in a bubble under the field — no hover delay,
      # the way Chrome pops it on an invalid field.
      if invalid && response.has_focus?
        response.show_validation_tooltip(
          @required && new_text.empty? ?
            "Please fill out this field" :
            "Please match the requested format")
      end
      bg = te_vars.color?("fill") || visuals.window_fill
      # `frame: false` (an embedded field — SelectBox's search entry):
      # the host owns the frame, the edit draws content only.
      if @frame
        # Focus ring, native-style: an accent ring riding OUTSIDE the
        # bezel on a rect expanded past the box (NSTextField paints it
        # around the field, not inside it) — painted BEFORE the box so
        # the bezel's own fill/border stay untouched. A fat INSIDE
        # stroke is wrong twice: the backends draw a rect stroke
        # fully inward, and past ~half the corner radius the corner
        # arcs collapse into the straight bars (a clipped, squarish
        # ring). 3pt wide, corner radius +3 to hug the box's curve.
        if response.has_focus?
          box_round = te_vars.rounding_px("rounding", rect, 4.0)
          corners = te_vars.rounding_corners?("rounding", rect)
          ui.painter.rect(rect.expand(3.0), box_round + 3.0, nil,
            visuals.focus_ring, 3.0, corners: corners.try(&.expanded(3.0)))
        end
        stroke_color = te_vars.color?("stroke") ||
                       (response.has_focus? ? visuals.selection_fill : visuals.button_stroke)
        ui.painter.rect(rect, te_vars.rounding_px("rounding", rect, 4.0),
          bg, stroke_color, 1.0,
          stroke_sides: te_vars.stroke_sides?(stroke_color, 1.0),
          corners: te_vars.rounding_corners?("rounding", rect))
      end

      inner = rect.min + inset

      # Leading icon before the content pass: vertically centered in
      # the field, left of the text inset (its zone is outside the
      # content clip set below, so it paints under the outer clip).
      if (lens = @leading_icon)
        lens.paint(ui, Rect.from_min_size(
          Pos2.new(rect.min.x + pad.left + border,
            rect.center.y - icon_side / 2.0),
          Vec2.new(icon_side, icon_side)))
      end
      # The content row centers in the field's inner box (rect minus
      # the border + padding inset). A host may clamp the rect below
      # the natural height (the max-size rule at a region edge — the
      # 44px toolbar strip in the tableview demo): the inner box is
      # then shorter than the row, and top-aligning from #inner spills
      # the text past the field's bottom border. Center in the whole
      # rect instead — the same too-tight-cell fallback Button uses.
      # The fit test carries a half-pixel tolerance: the unclamped
      # case computes inner_h as (line_h + 2*inset) - 2*inset, a float
      # round-trip that can land a hair under line_h and would
      # falsely take the fallback (and its looser content clip).
      inner_h = rect.height - inset.y * 2.0
      tight = inner_h + 0.5 < line_h
      text_top = if tight
        rect.center.y - line_h / 2.0
      else
        inner.y + {inner_h - line_h, 0.0}.max / 2.0
      end
      color = if new_text.empty? && @hint
                visuals.fade_color(visuals.text_color, 0.55)
              else
                visuals.text_color
              end

      # Content (selection, text, caret) is painted shifted by the
      # horizontal scroll and clipped to the field's INNER rect (inside
      # the border + padding) — a scrolled row must cut at the content
      # edge, never paint over the padding/border zone (a wide mask
      # glyph bleeding into the border reads as misaligned). When the
      # rect was clamped below the natural height the inner box is
      # shorter than the row itself — clip to the whole rect there so
      # the centered row is not cut top AND bottom (see #text_top).
      clip_top = tight ? rect.min.y : rect.min.y + inset.y
      clip_bottom = tight ? rect.max.y : rect.max.y - inset.y
      outer_clip = ui.painter.clip
      content_clip = Rect.new(
        Pos2.new({outer_clip.min.x, rect.min.x + inset.x}.max,
          {outer_clip.min.y, clip_top}.max),
        Pos2.new({outer_clip.max.x, rect.max.x - inset.x}.min,
          {outer_clip.max.y, clip_bottom}.min))
      ui.painter.clip = content_clip

      # Selection highlight behind the text (the galley is laid out on
      # the actual text, never the hint).
      sel_min = {cursor, anchor}.min
      sel_max = {cursor, anchor}.max
      if anchor >= 0 && anchor != cursor && !new_text.empty?
        x0 = galley.x_at(0, d_idx.call(sel_min), fonts)
        x1 = galley.x_at(0, d_idx.call(sel_max), fonts)
        top = text_top + 1.0
        height = {galley.size.y - 2.0, 2.0}.max
        ui.painter.rect(
          Rect.from_min_size(Pos2.new(inner.x + x0 - scroll, top),
            Vec2.new(x1 - x0, height)),
          0.0, visuals.text_selection)
      end

      ui.painter.paint_galley(
        Pos2.new(inner.x - scroll, text_top), galley, fonts, color,
        style.font_family)

      ui.painter.clip = outer_clip

      # Caret while focused — a 1px line by default, or a vim-style
      # BLOCK with `cursor_style: :block`; it BLINKS (1s period) unless
      # `cursor_blinks: false` holds it steady (a steady caret needs no
      # repaints of its own). Painted AFTER the content clip is
      # restored: auto-follow can
      # park it exactly on the inner edge, where the half-pixel of its
      # centered stroke would otherwise be scissored away. The block
      # fills the cell of the character under the caret and re-draws
      # that character in the field's background color (inverse
      # video); past the last character it falls back to a space-width
      # cell. The glyph repaint goes through the CONTENT clip (like
      # the galley itself) so a caret parked at the edge cuts its
      # glyph at the same line.
      if response.has_focus? &&
         (@cursor_blinks ? (ui.ctx.input.time % 1.0) < 0.6 : true)
        if @cursor_style == :block
          col = d_idx.call(cursor)
          caret_x = galley.x_at(0, col, fonts)
          w = galley.x_at(0, col + 1, fonts) - caret_x
          w = {fonts.measure(" ", font_size).x, font_size * 0.5}.max if w <= 0.0
          ui.painter.rect(
            Rect.from_min_size(Pos2.new(inner.x + caret_x - scroll, text_top + 1.0),
              Vec2.new(w, line_h - 2.0)), 0.0, visuals.text_color)
          if (ch = display[col]?)
            glyph_bg = @frame ? bg : visuals.window_fill
            row_h = galley.rows[0]?.try(&.height) || line_h
            ui.painter.clip = content_clip
            ui.painter.text(
              Pos2.new(inner.x + caret_x - scroll, text_top + row_h / 2.0),
              ch.to_s, font_size, glyph_bg, family: style.font_family)
            ui.painter.clip = outer_clip
          end
        else
          caret_x = inner.x + galley.x_at(0, d_idx.call(cursor), fonts) - scroll
          top = text_top + 1.0
          bottom = text_top + line_h - 1.0
          ui.painter.line(Pos2.new(caret_x, top), Pos2.new(caret_x, bottom),
            1.0, visuals.text_color)
        end
      end

      response.widget_text = new_text
      response.invalid = invalid
      response.mark_changed if changed
      # Clipboard context menu (Copy/Cut/Paste/Select All) — long-press
      # on touch, secondary press on the mouse.
      TextEditMenu.show(ui, id, response, new_text, cursor, anchor)
      # Soft-keyboard profile + editor mirror: focus here → the Android
      # IME opens in the matching mode (masked input, DONE as Enter), and
      # the focused field's text/cursor feed the IME's editor queries
      # (native-editor behavior; registered AFTER the keyboard pass so
      # this frame's edits are already reflected).
      ui.ctx.memory.register_text_input(
        id,
        @password ? TextInputKind::Password : TextInputKind::Plain,
        TextInputAction::Done, new_text, cursor, anchor)
      response
    end

    # Maps a pointer x to a caret index — the CHARACTER count into the
    # row (the state keeps character indexes too; password mode's
    # masked galley has one circle per character, so the count maps
    # straight through). `scroll` shifts the text origin left, so the
    # probe compares against the VISIBLE text position, not the
    # layout origin.
    private def cursor_at(fonts : Fonts, galley : Galley, rect : Rect,
                          pad : Vec2, scroll : Float64,
                          pointer_x : Float64) : Int32
      row = galley.rows[0]?
      text = row.try(&.text) || ""
      origin = rect.left + pad.x - scroll
      return text.size if pointer_x >= origin + galley.size.x

      best = 0
      text.each_char_with_index do |_, i|
        x = galley.x_at(0, i, fonts)
        best = i
        break if origin + x >= pointer_x
      end
      best
    end

    # Word around `pos` for double-click selection: ASCII letters and
    # digits group together (character indexes, like the rest of the
    # widget).
    private def word_range(text : String, pos : Int32) : {Int32, Int32}
      return {0, text.size} if text.empty?
      pos = pos.clamp(0, text.size - 1)
      l = pos
      while l > 0 && same_word_class?(text[l - 1], text[pos])
        l -= 1
      end
      r = pos
      while r < text.size - 1 && same_word_class?(text[r], text[r + 1])
        r += 1
      end
      {l, r + 1}
    end

    private def same_word_class?(a : Char, b : Char) : Bool
      word_char?(a) && word_char?(b) || !word_char?(a) && !word_char?(b) &&
        a == b # punctuation splits per character
    end

    private def word_char?(ch : Char) : Bool
      ch.ascii_letter? || ch.ascii_number?
    end

    # Returns {text, cursor, anchor, changed}.
    private def handle_keyboard(ctx : Context, text : String, cursor : Int32,
                                anchor : Int32)
      input = ctx.input
      new_text = text
      new_cursor = cursor
      new_anchor = anchor
      changed = false
      has_sel = anchor >= 0 && anchor != cursor
      sel_min = {cursor, anchor}.min
      sel_max = {cursor, anchor}.max

      if input.consume_key(KeyCode::Escape)
        ctx.memory.focus.clear
        return {text, cursor, anchor, false}
      end

      # Clipboard through the system port; single-line paste strips
      # line breaks. With Ctrl/Cmd held no other key has meaning here.
      if input.modifiers.command?
        if input.consume_key(KeyCode::C)
          if has_sel
            Egui::SystemPorts::Clipboard.text = text[sel_min...sel_max]
          end
        elsif input.consume_key(KeyCode::X)
          if has_sel
            Egui::SystemPorts::Clipboard.text = text[sel_min...sel_max]
            new_text = text[0...sel_min] + text[sel_max..]
            new_cursor = new_anchor = sel_min
            changed = true
          end
        elsif input.consume_key(KeyCode::V)
          if (paste = Egui::SystemPorts::Clipboard.text)
            # Single-line field: line breaks become spaces (upstream
            # single_line_textedit behavior).
            paste = paste.gsub(/\r\n|\r|\n/, " ")
            insert_at = has_sel ? sel_min : cursor
            tail = has_sel ? text[sel_max..] : text[cursor..]
            new_text = text[0...insert_at] + paste + tail
            new_cursor = new_anchor = insert_at + paste.size
            changed = true
          end
        elsif input.consume_key(KeyCode::A)
          new_anchor = 0
          new_cursor = text.size
        end
        return {new_text, new_cursor, new_anchor, changed}
      end

      # Selection-aware edits. SEQUENTIAL, not elsif: a frame can carry a
      # delete AND an insert — the Android IME rewrites a composing span
      # as "backspace the old span, commit the new text" and both land in
      # the same frame (upstream egui applies events in order the same
      # way). Each step reads the buffer/cursor the previous one left;
      # backspaces arrive with a COUNT (several presses in one frame).
      if (bs = input.consume_key_count(KeyCode::Backspace)) > 0
        bs.times do
          if new_anchor >= 0 && new_anchor != new_cursor
            a = {new_cursor, new_anchor}.min
            b = {new_cursor, new_anchor}.max
            new_text = new_text[0...a] + new_text[b..]
            new_cursor = new_anchor = a
          elsif new_cursor > 0
            new_text = new_text[0...(new_cursor - 1)] + new_text[new_cursor..]
            new_cursor = new_anchor = new_cursor - 1
          end
        end
        changed = new_text != text
      end
      if input.consume_key(KeyCode::Delete)
        if has_sel
          new_text = text[0...sel_min] + text[sel_max..]
          new_cursor = new_anchor = sel_min
        elsif new_cursor < new_text.size
          new_text = new_text[0...new_cursor] + new_text[(new_cursor + 1)..]
          new_anchor = new_cursor
        end
        changed = new_text != text
      end
      if !input.text.empty? && !input.shortcut_modifiers_down?
        sel = new_anchor >= 0 && new_anchor != new_cursor
        insert_at = sel ? {new_cursor, new_anchor}.min : new_cursor
        tail = sel ? new_text[{new_cursor, new_anchor}.max..] : new_text[new_cursor..]
        new_text = new_text[0...insert_at] + input.text + tail
        new_cursor = new_anchor = insert_at + input.text.size
        changed = true
      end

      # Cursor movement (after edits so the caret lands correctly);
      # Shift extends the selection by pinning the anchor, plain arrows
      # collapse it — entering a selected range from its near edge
      # (upstream semantics: plain Left on a selection goes to the
      # start edge, Right to the end edge, without moving past it).
      if input.consume_key(KeyCode::Left)
        if input.modifiers.shift
          new_anchor = new_cursor if new_anchor == -1
          new_cursor = (new_cursor - 1).clamp(0, new_text.size)
        elsif new_anchor >= 0 && new_anchor != new_cursor
          new_cursor = new_anchor = {new_cursor, new_anchor}.min
        else
          new_cursor = (new_cursor - 1).clamp(0, new_text.size)
          new_anchor = new_cursor
        end
      elsif input.consume_key(KeyCode::Right)
        if input.modifiers.shift
          new_anchor = new_cursor if new_anchor == -1
          new_cursor = (new_cursor + 1).clamp(0, new_text.size)
        elsif new_anchor >= 0 && new_anchor != new_cursor
          new_cursor = new_anchor = {new_cursor, new_anchor}.max
        else
          new_cursor = (new_cursor + 1).clamp(0, new_text.size)
          new_anchor = new_cursor
        end
      elsif input.consume_key(KeyCode::Home) ||
            input.consume_key(KeyCode::Up)
        new_anchor = new_cursor if new_anchor == -1 && input.modifiers.shift
        new_cursor = 0
        new_anchor = new_cursor unless input.modifiers.shift
      elsif input.consume_key(KeyCode::End) ||
            input.consume_key(KeyCode::Down)
        new_anchor = new_cursor if new_anchor == -1 && input.modifiers.shift
        new_cursor = new_text.size
        new_anchor = new_cursor unless input.modifiers.shift
      end

      {new_text, new_cursor, new_anchor, changed}
    end
  end
end
