# Port of egui's Response (response.rs): what every widget returns —
# id/rect/sense plus this frame's interaction verdicts and focus state.
# Everything here is derived per frame; nothing is stored.

module Egui
  # VALUE-тип (как Response в Rust-egui): вердикты кадра, копируются по
  # значению — интеракция больше не рождает объект на куче (m2-gc:
  # пол виджетов, ~207 Б/виджет/кадр ушли). Хранение в ivar/замыкании
  # боксирует как любую структуру — кросс-кадровое хранение и так было
  # вне контракта («derived per frame; nothing is stored»).
  struct Response
    getter ctx : Context
    getter id : Id
    getter rect : Rect
    getter sense : Sense
    getter? hovered : Bool
    getter? clicked : Bool
    getter click_count : Int32
    getter? pressed : Bool
    getter? active : Bool
    getter? dragged : Bool
    getter? drag_started : Bool
    getter? drag_stopped : Bool
    getter drag_delta : Vec2
    # egui `Response::changed` (response.rs): set by stateful widgets
    # (checkbox, slider, …) when the underlying data changed this frame.
    @changed : Bool
    # Value widgets (Slider, DragValue) publish their freshly computed
    # value here so the Ui block-form helpers can hand it back to the
    # app (`ui.slider(v, range) { |new_v| … }`).
    property widget_value : Float64?
    # The widget's full outer rect, when `#rect` (the interact rect) is
    # only a SUB-rect of what it allocated and painted — Slider: the
    # rail row under the label/tips. The paint cache records and
    # replays the widget through this (entry size + origin + damage
    # region), while `#rect` stays the interact rect callers see. Nil
    # (= the vast majority: interact rect == allocation) reads back as
    # `#rect`.
    @paint_rect : Rect? = nil
    # Text widgets (TextEdit) publish the edited buffer the same way
    # (`ui.text_edit_singleline(buf) { |new| … }`).
    property widget_text : String?
    # Color widgets (ColorPicker) publish the picked color
    # (`ui.color_edit32(color) { |c| … }`).
    property widget_color : Color32?
    # Validation (TextEdit `required`/`pattern`): true when the field
    # is invalid AND the error may show (touched, or a blocked form
    # submit — browser `:invalid` UI semantics). The `:invalid` state
    # of the widget's style class is what paints.
    property? invalid : Bool = false

    def initialize(@ctx : Context, @id : Id, @rect : Rect, @sense : Sense,
                   @hovered : Bool, @clicked : Bool, @click_count : Int32,
                   @pressed : Bool, @active : Bool, @dragged : Bool,
                   @drag_started : Bool, @drag_stopped : Bool,
                   @drag_delta : Vec2, @changed : Bool = false)
    end

    def changed? : Bool
      @changed
    end

    def paint_rect : Rect
      @paint_rect || @rect
    end

    def paint_rect=(rect : Rect) : Nil
      @paint_rect = rect
    end

    # A passive container Response: containers migrating onto the
    # Widget protocol (`#ui`) wrap their aggregate rect in this —
    # Sense.none, no interaction verdicts, `rect` = the container's
    # outer geometry. The `show(ui)` sugar keeps its legacy return
    # (Rect/Bool/Nil per container, documented at each).
    def self.container(ctx : Context, id : Id, rect : Rect) : self
      new(ctx, id, rect, Sense.none, false, false, 0, false, false,
        false, false, false, Vec2.zero, false)
    end

    # egui `Response::mark_changed` — widgets call this after mutating
    # the value they view.
    def mark_changed : Nil
      @changed = true
    end

    # Internal — the flex interception (Ui#flex_capture): a widget
    # added inside a `display: flex` container returns a PLACEHOLDER
    # Response at declaration time (its slot exists only after the
    # measure pass); each Flex pass absorbs its real verdicts into
    # the placeholder, so reads AFTER the container block (the normal
    # `r = ui.button(…)` … `r.clicked?` later, or after end_frame)
    # see the real state. Reads BETWEEN the add and the container's
    # close see the measure pass's dead verdicts.
    def absorb(other : Response) : Nil
      @id = other.id
      @rect = other.rect
      @sense = other.sense
      @hovered = other.hovered?
      @clicked = other.clicked?
      @click_count = other.click_count
      @pressed = other.pressed?
      @active = other.active?
      @dragged = other.dragged?
      @drag_started = other.drag_started?
      @drag_stopped = other.drag_stopped?
      @drag_delta = other.drag_delta
      @changed = other.changed?
      @widget_value = other.widget_value
      @widget_text = other.widget_text
      @widget_color = other.widget_color
    end

    def clicked(&block : self ->) : self
      yield self if @clicked
      self
    end

    def dragged(&block : self ->) : self
      yield self if @dragged
      self
    end

    def hovered(&block : self ->) : self
      yield self if @hovered
      self
    end

    def double_clicked? : Bool
      @clicked && @click_count == 2
    end

    def triple_clicked? : Bool
      @clicked && @click_count == 3
    end

    # --- focus (egui Response::has_focus / lost_focus / gained_focus) ---

    def has_focus? : Bool
      @ctx.memory.focus.has_focus?(@id)
    end

    def gained_focus? : Bool
      @ctx.memory.focus.gained_focus?(@id)
    end

    def lost_focus? : Bool
      @ctx.memory.focus.lost_focus?(@id)
    end

    def request_focus : Nil
      @ctx.memory.focus.request(@id)
    end

    # egui `clicked_elsewhere`: a primary press happened this frame
    # somewhere that is not this widget — the classic "tap outside the
    # text field surrenders focus" (which drops the on-screen keyboard
    # on touch platforms).
    def clicked_elsewhere? : Bool
      @ctx.input.pointer_pressed? && !pressed? && !clicked?
    end

    # egui focus highlight: a ring around the focused widget (upstream
    # draws it in the widget's own stroke; a dedicated ring is simpler
    # here). Widgets call this right after painting themselves.
    def paint_focus_ring(rounding : Float64 = 4.0) : Nil
      return unless has_focus?
      @ctx.painter.rect(@rect.expand(2.0), rounding, nil,
        @ctx.style.visuals.selection_fill, 2.0)
    end

    def on_hover_text(text : String) : self
      show_tooltip(text) if hovered?
      self
    end

    # egui `Response::on_hover_cursor` — when hovered, use this icon
    # for the mouse cursor.
    def on_hover_cursor(cursor : CursorIcon) : self
      @ctx.set_cursor_icon(cursor) if hovered?
      self
    end

    # egui `Response::on_hover_and_drag_cursor` — same, but also while
    # dragging (sliders, resize grips).
    def on_hover_and_drag_cursor(cursor : CursorIcon) : self
      @ctx.set_cursor_icon(cursor) if hovered? || dragged?
      self
    end

    # Bitmap-cursor twins of the two above (`Context#set_cursor_image`):
    # show a `CustomCursorImage` (e.g. a paint-bucket sprite) instead of
    # a standard icon while hovered / dragged.
    def on_hover_cursor_image(cursor : CustomCursorImage) : self
      @ctx.set_cursor_image(cursor) if hovered?
      self
    end

    def on_hover_and_drag_cursor_image(cursor : CustomCursorImage) : self
      @ctx.set_cursor_image(cursor) if hovered? || dragged?
      self
    end

    # egui tooltip (containers/tooltip.rs): appears in the Tooltip
    # layer at the pointer + offset, after the widget has been hovered
    # for a short delay (hover-start time is per-widget system state).
    TOOLTIP_DELAY = 0.5

    private def show_tooltip(text : String) : Nil
      painter = @ctx.painter
      memory = @ctx.memory
      now = @ctx.input.time

      start_key = @id
      unless (start = memory.tooltip_starts[start_key]?) && start > 0.0
        memory.tooltip_starts[start_key] = now
        @ctx.request_repaint
        return
      end
      return if now - start < TOOLTIP_DELAY

      pos = @ctx.input.pointer_pos.not_nil! + Vec2.new(16.0, 16.0)
      paint_tooltip_bubble(text, pos)
    end

    # The browser's form-validation bubble (Chrome's :invalid
    # tooltip): the message anchored UNDER this widget's rect — no
    # pointer, no hover delay. Shown while the widget is FOCUSED and
    # its error state is live (the caller decides; see TextEdit's
    # required/pattern handling). The bubble keeps the tooltip shape
    # but goes danger-red: DefaultTheme.invalid_fill under white text,
    # with the `:invalid` stroke tying it to the field's border.
    def show_validation_tooltip(text : String) : Nil
      paint_tooltip_bubble(text,
        Pos2.new(@rect.left, @rect.bottom + 6.0), danger: true)
    end
    # One bubble, two callers: the hover tooltip (at the pointer, idle
    # stroke) and the validation bubble (widget-anchored, danger
    # stroke). Painted in the Tooltip layer, clamped on-screen.
    private def paint_tooltip_bubble(text : String, pos : Pos2,
                                     danger : Bool = false) : Nil
      painter = @ctx.painter
      style = @ctx.style
      font_size = style.font_size * 0.9
      text_size = @ctx.fonts.measure(text, font_size)
      margin = Vec2.new(6.0, 4.0)
      size = text_size + margin * 2.0

      # Keep inside the screen: flip back left/up at the right/bottom
      # edge so the tooltip is always fully visible.
      screen = @ctx.visible_screen.rect
      if screen.width > 0.0
        pos = Pos2.new(
          { {pos.x, screen.right - size.x}.min, screen.left }.max,
          { {pos.y, screen.bottom - size.y}.min, screen.top }.max)
      end

      # Save the ambient layer/clip and restore them afterwards: the
      # painter is SHARED, so resetting the clip to infinite here would
      # leak into every widget painted later in the frame — e.g. the
      # sidebar rows below a hovered git icon would stop scissoring at
      # the panel edge and their text would stick out past it.
      saved_layer = painter.layer
      saved_clip = painter.clip
      painter.layer = Order::Tooltip
      painter.clip = Rect.from_min_size(pos, size)
      painter.rect(Rect.from_min_size(pos, size), 4.0,
        danger ? DefaultTheme.invalid_fill : style.visuals.window_fill,
        danger ? danger_stroke : style.visuals.window_stroke, 1.0)
      # Painter#text anchors the LEFT-CENTER of the text box, so pass the
      # center of the inner (margin-padded) area — pos + margin alone
      # would shift the glyphs up by half a line, under the top border.
      # The validation bubble writes WHITE on its red fill (the ambient
      # text color would vanish on light themes).
      painter.text(Pos2.new(pos.x + margin.x, pos.y + margin.y + text_size.y / 2.0),
        text, font_size,
        danger ? DefaultTheme.invalid_text : style.visuals.text_color)
      painter.layer = saved_layer
      painter.clip = saved_clip
    end

    # The danger red of the validation bubble's border — the ONE
    # definition the default theme's `text_edit:invalid` rule uses
    # (DefaultTheme.invalid_stroke), so the bubble's border and the
    # field's own stroke can't drift apart.
    def danger_stroke : Color32
      DefaultTheme.invalid_stroke(@ctx.style.visuals.text_color)
    end
  end
end
