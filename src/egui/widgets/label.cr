# Port of egui_upstream/crates/egui/src/widgets/label.rs.
#
# A Label reserves its text size and paints the text. Accepts a String
# or RichText. `wrap` is tri-state (upstream `MaybeWrap`): nil (default)
# wraps a label on its own line in a vertical layout against the
# available width, `true` wraps always, `false` never. Wrapping is
# greedy by words, with a per-character fallback when a single word
# is longer than the whole width.
#
# Selectable text — the tri-state `userselect` (upstream
# `interaction.selectable_labels`): `nil` (the default) is AUTO — the
# label registers its galley as a cell of the DOCUMENT-WIDE text
# selection (see TextSelection — the browser model) while the pointer
# is a mouse: press places the caret, dragging selects across
# widgets, double-click selects a word, triple-click the whole label,
# Shift+click extends, Ctrl/Cmd+C copies the selection, Ctrl/Cmd+A
# selects all and a secondary press (right click) or long-press opens a
# Copy / Select all context menu. Under a touch finger the auto label
# goes INERT: a selectable cell senses drag and would claim the
# finger, blocking the scroll's drag-to-scroll gesture (the mobile
# markdown/list case), so on touch the label paints only and the
# swipe scrolls. `userselect: true` forces the selectable behavior on
# touch too (a text-viewer opt-in); `false` reverts to the inert
# paint-only label (upstream `Sense::hover()`) everywhere.
#
# CSS-wise the label styles under the "label" class and reads the
# box-model `padding` (per-side `padding.top/…` or the scalar shorthand):
# padding grows the allocated rect and offsets the text into the
# content box, and a wrapping label wraps against the width minus the
# horizontal padding. `text_align` ("left"/"center"/"right") places
# the galley inside the rect; the `align:` parameter does the same
# per widget. The box-model `margin` (per-side or scalar) is FLOW
# space outside the text: `margin.top/bottom` reserve the gap to the
# adjacent flow items (collapsing with their margins, CSS `max` — see
# Ui#reserve_flow_margin), `margin.left` indents the text in a
# vertical flow (and narrows the wrap width together with
# `margin.right`). Margins never grow the label's own rect.

module Egui
  class Label
    include Widget
    # Пул кадровых виджетов (m2-gc, Context#pool_for): Label рождается
    # и умирает в пределах одного add (см. Ui#label) — выдаётся из
    # ObjectPool и возвращается в него, new-на-кадр исчезает из
    # стационара. Контракт: после pool.get ОБЯЗАТЕЛЬНО reset(...)
    # (см. #pool_bootstrap ниже).
    include ReusableObject

    getter rich : RichText
    getter wrap : Bool?

    # CSS 16.6 `white-space: nowrap` (the html run path): forces the
    # tri-state to `false` — the run extends past the line box edge
    # (the overflow continuation), never folds.
    def wrap=(v : Bool?) : Nil
      @wrap = v
    end
    getter userselect : Bool?
    # Line-height multiplier for the galley (nil = Fonts::LINE_H_FACTOR).
    # Paragraph-style labels (markdown body) pass a roomier factor so
    # decorated runs (the inline-code chip) fit inside the line box.
    property line_height : Float64?

    # CSS §9.5 float clearing for a wrap-capable run: the hook takes
    # a galley row's absolute top and returns the row's absolute left
    # bound — the facing edge of the float bands that line overlaps.
    # paint_galley shifts each wrapped row right to it (the first row
    # usually sits there already, the shift is a no-op for it).
    property float_indent : Proc(Float64, Float64)? = nil
    # Preset layout runs (markdown syntax highlighting: one TextRun per
    # token). When set they replace `rich.runs` verbatim — the RichText
    # only carries the plain text (selection/measure fallback).
    getter preset_runs : Array(TextRun)?
    # Horizontal placement of the text inside the allocated rect:
    # nil/:left hugs the content box's left edge (upstream default),
    # :center/:right shift the galley by the free slack. Also stylable
    # as the CSS-like `text_align` key ("left" / "center" / "right")
    # — the explicit parameter wins.
    property align : Symbol?
    # Vertical offset of the galley inside the allocated rect
    # (positive = down) — the sub/sup baseline shift: the label keeps
    # its flow-driven rect (a full line height) and the TEXT moves
    # within it, so a horizontal row still centers it like any
    # sibling label while the glyphs sit below/above the line's
    # baseline.
    property baseline_shift : Float64 = 0.0
    # CSS `word-spacing` (px after each inter-word space) set by the
    # HTML engine's run path (the class-chain `word_spacing` style key
    # is the other channel — see #ui). nil = unset.
    property word_spacing : Float64? = nil
    # Ключ контекст-меню (m2-gc): "context_menu_#{id.value}" собирался
    # на каждый кадр в #paint_cache_key. Лейбл из пула живёт кадрами —
    # строка мемоизирована и перевычисляется только при смене id.
    @cm_key : String? = nil
    @cm_key_for : UInt64? = nil
    # CSS `letter-spacing` (px between glyphs) — the same two channels
    # as `word_spacing` (the class-chain `letter_spacing` key is read
    # first, see #ui). nil = unset.
    property letter_spacing : Float64? = nil

    def initialize(text : String, size : Float64? = nil, wrap : Bool? = nil,
                   userselect : Bool? = nil, id : String? = nil,
                   line_height : Float64? = nil, align : Symbol? = nil)
      @rich = RichText.new(text)
      @rich.size(size) if size
      @wrap = wrap
      @userselect = userselect
      @id_name = id
      @line_height = line_height
      @preset_runs = nil
      @align = align
    end

    # Pool bootstrap (ObjectPool(T) зовёт T.new): пустой каркас, годный
    # только после reset(...). Text пуст, настроек нет — использовать
    # напрямую нельзя, только через пул с последующим reset.
    def initialize
      @rich = RichText.new("")
      @wrap = nil
      @userselect = nil
      @id_name = nil
      @line_height = nil
      @preset_runs = nil
      @align = nil
    end

    # Конфигурация выданного из пула экземпляра — поле в поле повторяет
    # initialize(text, ...). RichText переиспользуется на месте
    # (RichText#clear!), а не пересоздаётся.
    def reset(text : String, size : Float64? = nil, wrap : Bool? = nil,
              userselect : Bool? = nil, id : String? = nil,
              line_height : Float64? = nil, align : Symbol? = nil) : Nil
      @rich.clear!(text)
      @rich.size(size) if size
      @wrap = wrap
      @userselect = userselect
      @id_name = id
      @line_height = line_height
      @preset_runs = nil
      @align = align
      @baseline_shift = 0.0
      @word_spacing = nil
      @letter_spacing = nil
      # @cm_key НЕ чистится: гарант @cm_key_for == id.value перевычислит
      # строку при смене id — очистка на каждый reset убивала мемо
      # (пул зовёт reset каждый кадр).
    end

    # ReusableObject: полная реинициализация к состоянию .new —
    # симметрична reset (все поля, включая установленные мимо
    # параметров: baseline_shift, word/letter_spacing).
    def clear! : Nil
      reset("", nil, nil, nil, nil, nil, nil)
    end

    def initialize(@rich : RichText, wrap : Bool? = nil,
                   userselect : Bool? = nil, id : String? = nil,
                   @preset_runs : Array(TextRun)? = nil,
                   line_height : Float64? = nil, align : Symbol? = nil)
      @wrap = wrap
      @userselect = userselect
      @id_name = id
      @line_height = line_height
      @align = align
    end

    # Мемо "context_menu_#{id.value}" (см. @cm_key): строка та же, пока
    # id виджета тот же (пул переиспользует объект под другие лейблы).
    private def context_menu_key(id : Id) : String
      if (k = @cm_key) && @cm_key_for == id.value
        k
      else
        @cm_key_for = id.value
        @cm_key = "context_menu_#{id.value}"
      end
    end

    # The tri-state `userselect` resolved for THIS frame: nil (the
    # default) is auto — selectable while the pointer is a mouse, inert
    # under a touch finger (an inert label does not sense drag, so the
    # scroll's canvas drag owns the gesture; see the class comment).
    # true/false force it either way.
    def selectable?(ctx : Context) : Bool
      case @userselect
      in true  then true
      in false then false
      in nil   then !ctx.input.touch_pointer?
      end
    end

    # Text-decoration chainables (the `Hyperlink#underline` parity):
    # a line under / through the WHOLE label's text.
    def underline : Label
      @rich.underline
      self
    end

    def strikethrough : Label
      @rich.strikethrough
      self
    end

    # "left" / "center" / "right" (case-insensitive) → the symbol;
    # anything else (nil included) = the default left alignment.
    private def parse_align(value : String?) : Symbol?
      case value.try(&.downcase)
      when "center" then :center
      when "right"  then :right
      when "left"   then :left
      when "justify" then :justify
      else               nil
      end
    end

    def style_class : String?
      "label"
    end

    # Retained paint (see paint_cache.cr): content = text + formatting
    # (BY VALUE — immediate-mode apps build a fresh Label every
    # frame). Selectable labels cache too, but not while their context
    # menu is open (its popup must render through #paint_selectable).
    # A live GLOBAL selection does NOT opt out: the cell's own slice
    # of the highlight is folded into the key, so the strips are baked
    # into the captured paint and replay with the widget — steady
    # frames (scrolling under a selection) replay like any other
    # frame, a slice change misses and repaints through
    # #paint_selectable. The gesture itself lives in TextSelection
    # (Context#begin_frame), so press/drag frames replay fine: a
    # collapsed caret paints nothing.
    # A `wrap: false` label without responsive width keys is
    # WIDTH-INDEPENDENT (the galley is natural, `fit` is a no-op in an
    # unclamped cell) — its key drops the width terms, which is what
    # lets a flex MEASURE cell (full container width) hit the entry
    # the real (slot-width) pass stored.
    def paint_cache_key(ui : Ui)
      return nil if @preset_runs
      id = cache_id(ui)
      ctx = ui.ctx
      # Resolved per frame (nil = auto): a touch finger flips it, and
      # the key must flip with it — a cached mouse-mode galley must
      # not replay as selectable geometry (or vice versa).
      selectable = selectable?(ctx)
      sel = nil
      if selectable
        # SECONDARY presses open the context menu; primary and
        # secondary buttons carry separate press state.
        return nil if ctx.input.secondary_pressed? ||
                      ctx.input.secondary_down? ||
                      ctx.input.secondary_released?
        return nil if ctx.popup_open?(context_menu_key(id))
        if ctx.text_selection.any_selection?
          # This cell's slice of the selection rides the key — the
          # baked strips make the selection part of the cached paint.
          # An unregistered cell can't resolve its slice yet: run for
          # real once so it registers (a replay never registers, and
          # the cell would stay unresolved forever).
          return nil unless ctx.text_selection.cell_registered?(id)
          sel = ctx.text_selection.range_for(id)
        end
      end
      state = ctx.memory.interaction_state(id)
      base = style_vars(ui, id)
      stated = state.nil? ? base : style_vars(ui, id, state)
      # A @keyframes-animated bag opts OUT of retained paint: the
      # keyframe overlay merges into a FRESH bag object every animated
      # frame, so the object_id the key folds is a throwaway address —
      # once the GC recycles it, a later frame's key COLLIDES with a
      # stored entry and replays a stale frame (the color-animation
      # flicker: one frame of 0.7s-old color, then fresh). The output
      # is time-dependent — the same opt-out rule the transition and
      # appear gates apply in Ui#paint_cache_usable?.
      {base, stated}.each do |bag|
        if (spec = Keyframes::Spec.from_vars(bag)) &&
           ctx.stylesheet.keyframe_track?(spec.name)
          return nil
        end
      end
      # The font family rides the resolved style: a bag's
      # "font_family" key beats the base Style's field (the same
      # merge order as #ui's `style`). Fold it BY VALUE — a family
      # swap (`ctx.style.font_family = …`) mutates the SHARED Style
      # in place, so object identity alone would replay the old
      # face's baked glyphs after the cut switch.
      family = stated.str?("font_family") || base.str?("font_family") ||
               ui.style.font_family
      # Width terms only when the output depends on the width:
      # wrapping labels, responsive-sized ones, and ellipsis-truncated
      # nowrap labels (the cut point rides the available width).
      width_terms = @wrap != false ||
                    base.f64?("width") || base.str?("width") ||
                    base.f64?("min_width") || base.str?("min_width") ||
                    base.f64?("max_width") || base.str?("max_width") ||
                    base.str?("text_overflow") == "ellipsis"
      if width_terms
        ({"label", @rich.text, @rich.size, @rich.color, @rich.bold?,
         @rich.italic?, @rich.underline?, @rich.strikethrough?,
         @wrap, @align, selectable, @line_height, @word_spacing,
         @letter_spacing, sel,
         ui.layout.vertical?, ui.wrap_x, ui.max_rect.width,
         ui.available_width, base.object_id, stated.object_id,
         ui.style.object_id, @style_override.try(&.hash),
         family}).hash
      else
        ({"label", @rich.text, @rich.size, @rich.color, @rich.bold?,
         @rich.italic?, @rich.underline?, @rich.strikethrough?,
         @wrap, @align, selectable, @line_height, @word_spacing,
         @letter_spacing, sel,
         ui.layout.vertical?, ui.wrap_x, base.object_id,
         stated.object_id, ui.style.object_id,
         @style_override.try(&.hash), family}).hash
      end
    end

    # #ui's non-paint side effects on the selectable path: the text
    # cursor over hovered labels and the cell's re-registration — a
    # paint-cache replay must keep the galley hit-testable for the
    # global selection gesture (TextSelection#reregister refreshes the
    # geometry from the replayed Response#rect).
    def cache_replay(ui : Ui, response : Response) : Nil
      return unless selectable?(ui.ctx)
      ui.ctx.set_cursor_icon(Egui::CursorIcon::Text) if response.hovered?
      # response.id, NOT cache_id(ui) — the replay minted this widget's
      # id span already, so peeking the next id would hand back the
      # SIBLING below.
      ui.ctx.text_selection.reregister(response.id, response.rect)
    end

    def style_properties : Array(StyleProp)
      StyleProps.textlike + StyleProps.sizable +
        [StyleProp.new("padding", :box),
         # CSS `margin` — flow space outside the text (see the class
         # comment): top/bottom reserve the sibling gap, left indents.
         StyleProp.new("margin", :box),
         # A flat fill behind the text (CSS `background` on a text
         # element) — resolved through the one cascade order in
         # Label#ui, painted only when a layer actually sets it.
         StyleProp.new("background", :color),
         StyleProp.new("text_align", :string)]
    end

    def inspector_label : String?
      @rich.text
    end

    def ui(ui : Ui) : Response
      id = resolve_id(ui)
      class_vars = style_vars(ui, id)
      style = effective_style(ui, id, class_vars)
      # CSS `letter-spacing` (px, may be negative): tracking between
      # glyphs. Measurement and rasterization must agree — layout and
      # the ellipsis fit run under `Fonts#with_letter_spacing`, the
      # painted galley carries the value on every run's TextCmd. The
      # class-chain key wins over the HTML run path's property.
      tracking = class_vars.f64?("letter_spacing") || @letter_spacing
      # CSS `word-spacing` (px after each space): the class-chain key
      # over the HTML run path's direct property (#word_spacing).
      word_gap = class_vars.f64?("word_spacing") || @word_spacing
      # CSS `text-overflow: ellipsis` + nowrap: truncate with "…"
      # against the room the label owns (single-run labels — rich
      # text clips, like before).
      ellipsis = class_vars.str?("text_overflow") == "ellipsis"
      # CSS `padding` box (per-side, default 0 — an unpadded label keeps
      # its exact upstream sizing).
      pad = class_vars.box?("padding") || StyleBox.new
      # CSS `margin` box (per-side, default none — no rule, no flow
      # change; see the class comment). StyleVars#box? clamps negative
      # sides to 0 — a label's margins are spacing, not the animated
      # negative slide the box's `margin.left` supports.
      mar = class_vars.box?("margin")
      # A font_size that arrived through the cascade (a "label" class
      # rule or the inspector's per-element override — both live in
      # `class_vars`) beats the RichText's own explicit .size; without
      # one the RichText size keeps winning (upstream behavior). The
      # override matters on sized labels (headings, `.size(...)`),
      # where the inspector edit used to be a silent no-op.
      run_size = class_vars.f64?("font_size").try { |s| {s, 0.0}.max }
      # font_weight rides the same cascade: a set value beats the
      # RichText's own .bold. Resolution goes through the REAL weight
      # axis — a family with cut files (Noto Sans Thin…Black) draws
      # through the actual face; without one it degrades to the bold
      # flag (the primary's variant faces), never an emulation.
      weight = class_vars.f64?("font_weight")
      fonts, face_family, face_bold = ui.ctx.fonts_for_weight(
        style.font_family, weight, @rich.bold?)
      run_bold = weight.nil? ? nil : face_bold
      # CSS `color`/`text_color`: the class chain (incl. a @keyframes
      # overlay — an animated color rides class_vars, the fresh merged
      # bag) over the inline layer, the theme slot as the fallback.
      # Plain labels historically drew the theme slot only, so the
      # ecss `text_color` key (and its keyframe animation) was a
      # silent no-op on them.
      text_color = class_vars.color?("text_color") ||
                   cascade_color?("text_color", ui, id, nil) ||
                   style.visuals.text_color
      # Horizontal placement: the #align parameter or the `text_align`
      # style key — resolved once, before sizing (an aligned label in
      # a vertical layout stretches, see below).
      align = self.align || parse_align(class_vars.str?("text_align"))
      if (preset = @preset_runs)
        # Preset runs (syntax-highlighted code): colors already baked
        # in — the no-mono-stack retint would erase them.
        runs = preset
      else
        runs = @rich.runs(style.font_size, text_color,
          run_size, run_bold)
        # Code blocks share the inline-code fallback: without a mono
        # stack they draw in the proportional font — retint them.
        runs = RichText.fade_code_runs(runs, style.visuals) if ui.ctx.mono_fonts.nil?
      end
      # CSS `text-transform` / `font-style` reshape the runs (recase
      # the text / route to the italic variant face).
      runs = apply_text_css(runs, class_vars)
      # Runs may carry their own family (RichText#code — code blocks):
      # resolve those through ctx.fonts_for for BOTH measuring and
      # drawing; the base runs measure through the weight-resolved
      # stack (`fonts` above — a real cut face when one matched).
      resolve = ->(family : String?, bold : Bool, italic : Bool) { ui.ctx.fonts_for(family, bold, italic) }
      # Default (nil): wrap where the label owns the rest of the line
      # — a vertical layout (upstream `TextWrapMode::Wrap`), the same
      # rule a TextArea wraps by (against the region width). In a
      # WRAP-CAPABLE horizontal row (#horizontal / wrap strips) a
      # label stays inline (`Extend`) unless even a FRESH line cannot
      # hold it (unwrapped text wider than the whole row) — then it
      # wraps against the row width and the row machinery breaks it
      # onto a full line of its own. In a single-line row
      # (`wrap: false`) there is NO fresh line to break to: the
      # default extends (clipped at the region edge, like upstream)
      # — wrapping there meant wrapping against the end-of-row
      # sliver, char-breaking the text into a one-glyph-wide column.
      # A zero remaining width would char-break every glyph onto its
      # own row — treat it as unbounded instead.
      wrap = @wrap
      if wrap.nil?
        if ui.layout.vertical?
          wrap = true
        elsif ui.wrap_x
          natural = layout_with_tracking(fonts, runs, nil, resolve,
            tracking, word_gap).size.x
          # LAYOUT_EPSILON: `max_rect.width` is re-derived from the
          # min/max coordinate pair and can sit an ULP below the room
          # the layout meant — an exactly-fitting label must stay on
          # its line (the splash-tag dust, row flavor).
          wrap = natural + pad.horizontal > ui.max_rect.width + LAYOUT_EPSILON
        else
          wrap = false
        end
      end
      available = ui.available_width
      # The width the label can actually count on when wrapping: in a
      # WRAP-CAPABLE horizontal row (#horizontal / wrap strips) a
      # label that outgrows the remainder moves to a fresh FULL line —
      # wrap against that, never against the sliver (a room of one
      # glyph char-breaks the text into a vertical column). In a
      # single-line row only an EXPLICIT `wrap: true` ever wraps, and
      # the sliver is the space the label owns there.
      wrap_base = ui.layout.horizontal? && ui.wrap_x ? ui.max_rect.width
                                                      : available
      # The horizontal margins narrow the wrap width too (CSS: the
      # content box sits inside the margin box).
      mhor = mar ? mar.left + mar.right : 0.0
      room = (wrap ? wrap_base : available) - pad.horizontal - mhor
      max_width = wrap && room > 0.0 ? room : nil
      # `text-overflow: ellipsis` on a nowrap label: cut the text (with
      # "…") to the room it owns BEFORE layout — the galley then
      # measures exactly what will be painted. Single-run labels only
      # (rich text keeps the old clip behavior).
      if ellipsis && !wrap && room > 0.0 && runs.size == 1 &&
         (run = runs.first)
        fitted = tracking || word_gap ? fonts.with_word_spacing(word_gap || 0.0) do
          fonts.with_letter_spacing(tracking || 0.0) do
            fonts.fit(run.text, run.size, room)
          end
        end : fonts.fit(run.text, run.size, room)
        unless fitted == run.text
          runs = [TextRun.new(fitted, run.size, run.color, run.underline?,
            run.family, run.bold?, run.italic?, run.strikethrough?,
            run.background)]
        end
      end
      galley = layout_with_tracking(fonts, runs, max_width, resolve,
        tracking, word_gap, justify: align == :justify)

      size = galley.size + Vec2.new(pad.horizontal, pad.vertical)
      # A :center/:right/:justify label is BLOCK-LEVEL in a vertical
      # layout (CSS `text-align` semantics): it stretches to the
      # available width so the alignment has room to act — hugging its
      # content there would make center/right/justify a silent no-op
      # (justify needs the full line box for the stretched rows).
      # Horizontal rows keep the hugging size (the row cell sizes it).
      if (align == :center || align == :right || align == :justify) &&
         ui.layout.vertical?
        size = Vec2.new({size.x, available}.max, size.y)
      end
      # Responsive size keys are the last word on each axis (width
      # overrides the wrapped galley width; text centers in the rect).
      size = styled_size(size, class_vars, ui, id)
      # CSS `margin` (see the class comment): the leading side shifts
      # the flow cursor (the gap correction inside #allocate_space —
      # collapsing with the previous sibling's trailing margin), the
      # trailing side feeds the NEXT sibling's gap. The label's own
      # rect is never grown by a margin.
      ui.reserve_flow_margin(mar)
      rect = ui.allocate_at_least(size)
      selectable = selectable?(ui.ctx)
      response = ui.interact(rect, id,
        selectable ? Sense.click_and_drag : Sense.none)

      # CSS `background` on a text element: a value resolved through
      # the one cascade order (inline `style:` → the inspector's
      # per-element override → the class chain) paints a flat rect
      # over the whole allocated box, behind the text. Nothing in the
      # default themes sets it, so an ordinary label never paints one
      # — this is the NativeHTML swatch idiom
      # (`ui.p(" ", style: "background: …", width:, height:)`).
      if (bg = cascade_color?("background", ui, id, nil))
        ui.painter.rect(rect, 0.0, bg)
      end

      # The text lives in the content box (rect minus padding),
      # vertically centered. A host may clamp the rect below the
      # galley's height (the max-size rule at a region edge — a status
      # strip shorter than the label): top-aligning from the padding
      # then spills the text past the panel's clip and cuts its
      # descenders, so the row centers in the WHOLE rect instead — the
      # same too-tight-cell fallback Button uses. The fit test carries
      # a half-pixel tolerance: the unclamped case computes room as
      # (galley_h + pad) - pad, a float round-trip that can land a hair
      # under galley_h and would falsely take the fallback.
      room = rect.height - pad.vertical
      if room + 0.5 >= galley.size.y
        slack = {room - galley.size.y, 0.0}.max
        text_top = rect.min.y + pad.top + slack / 2.0
      else
        text_top = rect.center.y - galley.size.y / 2.0
      end
      text_top += @baseline_shift
      # Horizontal placement (#align, or the `text_align` style key):
      # the galley shifts by the free slack of the content box — a
      # label stretched by a width key (or sharing a row with taller
      # widgets) centers/right-aligns inside the rect it was given.
      slack_x = {rect.width - pad.horizontal - galley.size.x, 0.0}.max
      slack_x = case align
                when :center then slack_x / 2.0
                when :right  then slack_x
                else              0.0
                end
      content = Rect.from_min_size(
        Pos2.new(rect.min.x + pad.left + (mar ? mar.left : 0.0) + slack_x,
          text_top), galley.size)
      if selectable
        paint_selectable(ui, response, id, content, galley, fonts,
          face_family, style, align, tracking, text_color, word_gap,
          align == :justify ? max_width : nil)
      else
        ui.painter.paint_galley(content.min, galley, fonts,
          text_color, face_family, resolve, nil, nil,
          align, tracking, word_gap,
          align == :justify ? max_width : nil,
          @float_indent)
      end

      response
    end

    # The flow-margin box for the retained-paint replay path (the live
    # path resolves the same bag inside #ui and calls
    # Ui#reserve_flow_margin directly — the two must agree or a cached
    # frame loses the gaps). cache_id PEEKS the id — no mint, the
    # replay re-mints the widget's id span itself.
    def flow_margin(ui : Ui) : StyleBox?
      style_vars(ui, cache_id(ui)).box?("margin")
    end

    # `Fonts#layout` under the CSS `letter-spacing`/`word-spacing`
    # (nil/0 = the plain call): the stack's tracking/word gap fold
    # into measurement, and the layout cache keys on them
    # (Fonts#layout), so spaced and unspaced galleys never alias.
    # `justify` threads CSS `text-align: justify` into the wrap
    # (non-final rows stretch to `max_width` — see WrapState).
    private def layout_with_tracking(fonts : Fonts, runs : Array(TextRun),
                                     max_width : Float64?,
                                     resolve : ((String?, Bool, Bool) -> Fonts)?,
                                     tracking : Float64?,
                                     word_gap : Float64? = nil,
                                     justify : Bool = false) : Galley
      if (tracking && tracking != 0.0) || (word_gap && word_gap != 0.0)
        fonts.with_word_spacing(word_gap || 0.0) do
          fonts.with_letter_spacing(tracking || 0.0) do
            fonts.layout(runs, max_width, resolve, @line_height, justify)
          end
        end
      else
        fonts.layout(runs, max_width, resolve, @line_height, justify)
      end
    end

    # CSS `text-transform` / `font_style` / `text_decoration`
    # (stylesheet keys): recase the run text (`uppercase`/`lowercase`/
    # `capitalize`), force the italic variant face, and/or raise the
    # underline/strikethrough decoration flags (`line-through`/
    # `underline`, combinable — HTML `<s>`/`<del>`/`<u>`). Runs are
    # immutable — rebuild the changed ones; preset runs (code) pass
    # through the same map.
    private def apply_text_css(runs : Array(TextRun),
                               vars : StyleVars) : Array(TextRun)
      transform = vars.str?("text_transform")
      italic = vars.str?("font_style") == "italic"
      deco = vars.str?("text_decoration").try(&.downcase)
      underline = !!deco.try(&.includes?("underline"))
      strike = !!deco.try(&.includes?("line-through"))
      return runs unless transform || italic || underline || strike
      runs.map do |r|
        text = css_case(r.text, transform)
        if text == r.text && (!italic || r.italic?) &&
           (!underline || r.underline?) && (!strike || r.strikethrough?)
          r
        else
          TextRun.new(text, r.size, r.color, underline || r.underline?, r.family,
            r.bold?, italic || r.italic?, strike || r.strikethrough?, r.background)
        end
      end
    end

    # CSS `text-transform` case mapping. `capitalize` uppercases the
    # first letter of each word and leaves the rest untouched (the
    # standard's rule — `"fooBar"` → `"FooBar"`, unlike
    # `String#capitalize`).
    private def css_case(text : String, transform : String?) : String
      case transform.try(&.downcase)
      when "uppercase" then text.upcase
      when "lowercase" then text.downcase
      when "capitalize"
        text.split(' ', remove_empty: true).map do |word|
          word.empty? ? word : word[0...1].upcase + word[1..]
        end.join(' ')
      else text
      end
    end

    # Text selection — the document-wide model (Context#text_selection):
    # this widget registers its galley as a selectable cell and paints
    # whatever slice of the global selection covers it. The gesture,
    # hotkeys and copy text all live in TextSelection; here only the
    # highlight strips (per row, behind the glyphs — same as TextEdit)
    # and the context menu remain.
    private def paint_selectable(ui : Ui, response : Response, id : Id,
                                 rect : Rect, galley : Galley,
                                 fonts : Fonts, face_family : String?,
                                 style : Style,
                                 align : Symbol? = nil,
                                 tracking : Float64? = nil,
                                 text_color : Color32? = nil,
                                 word_gap : Float64? = nil,
                                 justify_width : Float64? = nil) : Nil
      ctx = ui.ctx
      # Run stacks for caret/selection geometry: x_at must measure
      # each run's slice through ITS stack (code blocks draw mono
      # preset runs) or the highlight drifts off the drawn glyphs.
      resolve = ->(family : String?, bold : Bool, italic : Bool) {
        ctx.fonts_for(family, bold, italic)
      }

      flat = galley.rows.map(&.text).join
      row_starts = [] of Int32
      start = 0
      galley.rows.each do |row|
        row_starts << start
        start += row.text.size
      end

      ctx.set_cursor_icon(CursorIcon::Text) if response.hovered?

      ctx.text_selection.register(id, response.rect, rect, galley, fonts,
        resolve, align, flat, @rich.text, @rich.text.includes?('\n'))

      # Selection strips (index, x0, x1) — paint_galley lays them
      # between backgrounds and glyphs. x_at measures with the same
      # tracking the glyphs draw under, or the strips drift.
      segs = nil
      if (range = ctx.text_selection.range_for(id))
        sel_min, sel_max = range
        segs = [] of Tuple(Int32, Float64, Float64)
        measure = ->(row_i : Int32, col : Int32) do
          if (tracking && tracking != 0.0) || (word_gap && word_gap != 0.0)
            fonts.with_word_spacing(word_gap || 0.0) do
              fonts.with_letter_spacing(tracking || 0.0) do
                galley.x_at(row_i, col, fonts, resolve)
              end
            end
          else
            galley.x_at(row_i, col, fonts, resolve)
          end
        end
        galley.rows.each_with_index do |row, i|
          row_start = row_starts[i]
          lo = {sel_min, row_start}.max
          hi = {sel_max, row_start + row.text.size}.min
          if lo < hi
            segs << {i, measure.call(i, lo - row_start),
                     measure.call(i, hi - row_start)}
          end
        end
        segs = nil if segs.empty?
      end

      # Mouse copy: a secondary press (right-click) or a touch
      # long-press over the label opens Copy / Select all — acting on
      # the GLOBAL selection (a drag may span several labels). Copy
      # reads the selection text when the item is CLICKED (the menu
      # block runs only while the popup is open — computing it while
      # the label paints would cost an O(cells) pass per label per
      # frame); Select all re-points the global anchor/focus at this
      # cell.
      response.context_menu do |menu|
        menu.enabled(ctx.text_selection.any_selection?) do |m|
          m.menu_item("Copy", nil, :copy, "Ctrl+C") do
            Egui::SystemPorts::Clipboard.text = ctx.text_selection.selected_text
          end
        end
        menu.enabled(!flat.empty?) do |m|
          m.menu_item("Select all", nil, nil, "Ctrl+A") do
            ctx.text_selection.select_cell(id, flat)
          end
        end
      end

      visuals = style.visuals
      ui.painter.paint_galley(rect.min, galley, fonts,
        text_color || visuals.text_color,
        face_family, resolve, segs, visuals.text_selection, align, tracking,
        word_gap, justify_width, @float_indent)
    end
  end
end
