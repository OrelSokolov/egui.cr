# Port of egui_upstream/crates/egui/src/memory/ — the cross-frame system
# state. This is "what egui keeps" beyond app state:
#
#   data (IdTypeMap)   — persistent per-widget values (collapsing state,
#                        scroll offsets, …), pruned against used ids
#   areas (Areas)      — window positions + z-order
#   focus (Focus)      — keyboard focus with dead-man's switch
#   animations         — Id-keyed value animations
#   open_popups        — which popups are open + close-on-outside-click
#   interaction        — press candidates (click/drag), double-click
#                        classification, drag state machine
#   widget geometry    — this/previous frame rects+senses+layers (the
#                        previous frame is what hit-tests resolve against)
#
# hover/active/clicked are NOT stored — they are derived every frame
# from pointer + previous-frame geometry (the flicker lesson).

module Egui
  # Which system (soft) keyboard to show for a focused text widget —
  # mirrored by com.egui_cr.ime.EguiCrActivity on Android (kind/action
  # ints travel through egui_cr_android_ime_set_state).
  enum TextInputKind
    Plain     = 0
    Password  = 1
    Multiline = 2
    Number    = 3
  end

  enum TextInputAction
    None   = 0
    Done   = 1
    Go     = 2
    Search = 3
    Send   = 4
    Next   = 5
  end

  struct InteractionVerdict
    getter? hovered : Bool
    getter? clicked : Bool
    getter click_count : Int32
    getter? pressed : Bool
    getter? dragged : Bool
    getter? drag_started : Bool
    getter? drag_stopped : Bool
    getter drag_delta : Vec2
    getter? active : Bool

    def initialize(@hovered : Bool, @clicked : Bool, @click_count : Int32,
                   @pressed : Bool, @dragged : Bool, @drag_started : Bool,
                   @drag_stopped : Bool, @drag_delta : Vec2, @active : Bool)
    end
  end

  class Memory
    # egui InputOptions click classification defaults.
    DOUBLE_CLICK_TIME = 0.3
    CLICK_MAX_DIST    = 6.0
    # A FINGER can't hold still the way a mouse does: the touch twin of
    # CLICK_MAX_DIST for the click-vs-drag disambiguation (≈ Android
    # ViewConfiguration touch slop with headroom). Without it every tap
    # wobbles past 6px, engages drags instead of clicks, and cancels
    # the long-press.
    TOUCH_MAX_DIST    = 16.0
    # The touch twin of CLICK_MAX_DIST for DOUBLE-TAP pairing: the two
    # releases of a finger double-tap land tens of points apart (a
    # mouse lands twice on the same pixel). ≈ Android's double-tap
    # slop. Big enough that a real double-tap always pairs, small
    # enough that two taps on DIFFERENT widgets (adjacent tiles) stay
    # two clicks.
    TOUCH_DOUBLE_DIST = 36.0

    getter data : IdTypeMap
    getter areas : Areas
    getter focus : Focus
    # TV / D-pad navigation mode (Android TV remote, keyboard arrows on
    # the desktop): focus never rests — when nothing on screen holds it,
    # the first focusable takes it; Enter/Space on the focused
    # click-only focusable clicks it (the remote's OK); ScrollArea
    # brings the focused widget into view. Off by default — the desktop
    # keeps the egui focus semantics.
    property tv_navigation : Bool
    getter animations : AnimationManager
    # Cascade-driven transitions (`transition` style keys) — see
    # StyleAnimations (plans/animations.md Ур.1).
    getter style_animations : StyleAnimations
    # Appear-transition runs (`appear:`/`appear-delay:` style keys) —
    # see AppearAnims (plans/NATIVE_HTML_DEMO.md §3.2).
    getter appear_anims : AppearAnims
    # `transition.transform` lerps (CSS transform animation) — see
    # TransformAnims.
    getter transform_anims : TransformAnims
    # @keyframes playback state — see KeyframeAnims
    # (plans/NativeHTML.md §7).
    getter keyframe_anims : KeyframeAnims
    getter open_popups : Set(Id)
    getter duplicate_ids : Array(Id)
    # Tooltip hover-start times, kept outside IdTypeMap on purpose: the
    # map is pruned against widget ids, and a widget that stops being
    # hovered shouldn't forget when it started (egui tooltip delay).
    getter tooltip_starts : Hash(Id, Float64)
    # Pinned widget ids: IdTypeMap cells that must survive frames their
    # widget doesn't render — the scroll offset of a page COVERED by a
    # pushed route (the page renders nothing, its ids go unused,
    # keep_only would eat the offset, and the back nav would land at
    # the top). ScrollArea pins its id every frame it renders; PIN_TTL
    # bounds the map (a dynamic scroll id that stops rendering at all
    # dies with its pin).
    getter pinned : Hash(Id, Int64)
    # Which root menu is open (""/nil = none) — outside IdTypeMap for
    # the same pruning reason (MenuState in upstream Memory).
    property menu_open : String?
    # Container content sizes (modal dialog size for centering) — same
    # pruning exemption.
    getter layer_sizes : Hash(Id, Vec2)
    # Virtual-scroll row extents (ScrollArea `virtual:`, Ui#virtual_row):
    # per scroll-area id — {row-key hash → {height, id span}} plus the
    # viewport width the heights were measured at (a width change
    # invalidates them wholesale). Same pruning exemption: a SKIPPED
    # row mints no widget ids, so nothing else keeps these cells alive.
    getter virtual_rows : Hash(Id, Hash(UInt64, Tuple(Float64, UInt64)))
    getter virtual_row_widths : Hash(Id, Float64)
    # Natural widths of column boxes placed inline in horizontal rows
    # (Ui#box under a horizontal parent): a box cannot know its natural
    # width before its content runs, so the line-wrap decision uses the
    # width measured LAST frame — an unconstrained run records the real
    # width, a box that filled its region records the remainder plus a
    # hair ("at least this — break the line first"). Same pruning
    # exemption as layer_sizes: the key child-Ui id is minted before
    # any widget runs, so nothing else keeps these cells alive.
    getter inline_box_widths : Hash(Id, Float64)
    # Windows the user has grip-resized at least once: from then on the
    # size is fixed and content is clipped to the window rect (upstream
    # `Resize` inside `Window`) instead of auto-fitting the contents.
    # Same pruning exemption as layer_sizes.
    getter fixed_size_layers : Set(Id)
    # Screen rects of open popups, refreshed by Context#popup every frame
    # they render — the containment test of close-on-outside-click.
    getter popup_rects : Hash(Id, Rect)
    # Widget-generated texture cache (color picker gradients): named
    # ids so regenerated-once textures aren't re-uploaded every frame.
    getter texture_cache : Hash(String, UInt64)
    # Color picker hue cache (upstream `FixedCache<Rgba, Hsva>` keyed by
    # Id::NULL): maps an emitted color back to the Hsva it was produced
    # from. Hsva.from_color of a gray/white color loses the hue (chroma
    # 0 → hue 0 = red), so the picker consults this cache first to keep
    # the hue slider stable while dragging into the white corner.
    # Outside IdTypeMap on purpose: keyed by color, not by widget id,
    # so end-frame pruning must not touch it.
    getter color_cache : Hash(Color32, Hsva)

    # Scroll-sink viewports (id → sink) for scroll arbitration: scroll
    # areas, textareas and (draggable) plots register here; the top-most
    # sink containing the pointer (previous frame's geometry, like
    # widget hit-testing) owns this frame's scroll delta. `can_v`/`can_h`
    # carry SCROLL CHAINING (the browser rule): a sink that cannot
    # scroll the wheel's axis (content fits, or the axis is off) is
    # skipped and the sink UNDER it gets the delta instead.
    #
    # RECURSIVE chaining (browser overflow chaining): `chain` marks a
    # true scroll container (ScrollArea/TextArea/TreeView — a stepper
    # widget is a sink but never propagates). `room_up`/`room_down` —
    # the sink's headroom to the top/bottom edge in OFFSET points at
    # registration time (next frame's arbitration state): the wheel
    # delta is CUT along the containment chain under the pointer,
    # innermost first — each container consumes up to its room, the
    # remainder flows outward. See #wheel_share.
    record ScrollSink, rect : Rect, layer : LayerId,
                      can_v : Bool = true, can_h : Bool = true,
                      chain : Bool = false,
                      room_up : Float64 = 0.0, room_down : Float64 = 0.0

    getter scroll_rects : Hash(Id, ScrollSink)
    @prev_scroll_rects : Hash(Id, ScrollSink)
    @active_scroll : Id?

    # Recursive wheel chaining state (see #wheel_share): the per-frame
    # delta split across the containment chain, computed lazily on the
    # FIRST consumer's call (outer ScrollAreas render before inner ones
    # — the split lands before any kinetic scroller touches the delta).
    @wheel_shares : Hash(Id, Float64) = {} of Id => Float64
    @shares_done : Bool = false

    # Canvas drag-to-scroll (upstream egui touch semantics, works with
    # the mouse too): a press on empty space — no drag-sensing widget
    # under the pointer — drags the top-most scroll viewport under the
    # press instead. The owner is that viewport's scroll id (latched at
    # press, cleared at release); the delta is this frame's pointer
    # delta while the gesture lives. Drag-sensing widgets (sliders,
    # text selection, paint canvases) claim the gesture through the
    # normal widget drag machine; click-only widgets let the finger
    # swipe scroll — the standard mobile-list behavior.
    @canvas_drag_owner : Id?
    @canvas_drag_delta : Vec2 = Vec2.zero

    # Long-press (Android semantics): a primary press held stationary
    # for LONG_PRESS_TIME synthesizes a secondary press at the pointer —
    # the gesture every context menu opens on (Response#context_menu).
    # The original press's pending click/drag are cancelled (an Android
    # long-press never also clicks); the widget under the pointer keeps
    # seeing plain down/hover.
    LONG_PRESS_TIME = 0.5

    # Interaction epoch (m2-gc, #begin_frame): сетка квантования позиции
    # указателя в фолде — см. комментарий в #begin_frame.
    EPOCH_POS_QUANT = 4.0
    @long_press_done : Bool = false
    @long_press_fired : Bool = false
    @long_press_pos : Pos2? = nil

    # --- widget geometry: id slots (FPS_OPTIMIZATION.md §3, этап 1) ---
    # Per-widget frame data lives in parallel SoA arrays indexed by a
    # stable per-id SLOT, not in per-frame Hashes: #interact costs one
    # `id → slot` hash lookup instead of eight hash operations, and
    # frame rotation is an array swap — no rehashing, no per-frame
    # allocation. Validity is an absolute-generation stamp ("written
    # this frame" ⇔ stamp == @geo_gen), so rotation clears nothing.
    # @slot_order keeps REGISTRATION order (the iteration order the
    # old Hash model had): hit-test tie-breaks ("last registered wins
    # on equal z") and readers of #widget_rects.values depend on it.
    @slot_ids : Array(Id)           # slot → id (stale entries for freed slots)
    @slot_of : Hash(Id, Int32)      # id → slot (live ids only)
    @slot_free : Array(Int32)       # recycled slots (freed at end_frame)
    @geo_gen : Int32                # frame generation for stamps

    @cur_stamp : Array(Int32)       # interacted this frame ⇔ == @geo_gen
    @cur_used : Array(Int32)        # interacted OR #use_id this frame
    @cur_rects : Array(Rect)
    @cur_senses : Array(Sense)
    @cur_layers : Array(LayerId)
    @cur_clips : Array(Rect)
    @cur_order : Array(Int32)       # slots in this frame's registration order

    @prv_stamp : Array(Int32)       # valid prev geometry ⇔ == @geo_gen - 1
    @prv_rects : Array(Rect)
    @prv_senses : Array(Sense)
    @prv_layers : Array(LayerId)
    @prv_clips : Array(Rect)
    @prv_order : Array(Int32)       # last frame's registration order

    @used_ids : Set(Id)             # rebuilt in #end_frame from @cur_used

    # Lazy Hash views over the SoA arrays — the old public getters.
    # Rebuilt on first read after any write (@geo_version); the frame
    # itself never pays for Hash maintenance.
    @geo_version : Int32
    @rects_view : Hash(Id, Rect)
    @rects_view_at : Int32
    @prev_rects_view : Hash(Id, Rect)
    @prev_rects_view_at : Int32
    @prev_senses_view : Hash(Id, Sense)
    @prev_senses_view_at : Int32
    @prev_layers_view : Hash(Id, LayerId)
    @prev_layers_view_at : Int32

    # Interaction state machine (egui InteractionState + PointerState).
    @press_pos : Pos2?
    @press_time : Float64
    # Whether the current press came from a finger (InputState#
    # touch_pointer?, latched at press): picks the slop and the touch
    # gesture semantics for the whole press, even if pointer events of
    # the other kind arrive mid-gesture.
    @press_touch : Bool = false
    @potential_click_id : Id?
    @potential_drag_id : Id?
    @dragging_id : Id?
    @drag_started_id : Id?
    @drag_stopped_id : Id?
    @moved_too_much_for_click : Bool
    @clicked_id : Id?
    @clicked_count : Int32
    # Where a completed click gesture landed, even when no widget was
    # hit (empty space/label) — popup close-on-outside needs it.
    @any_click_pos : Pos2?
    @last_click_pos : Pos2?
    @last_click_time : Float64
    @last_click_count : Int32

    @pointer_pos : Pos2?
    @pointer_down : Bool
    @pointer_delta : Vec2

    # Hover occlusion (upstream `Context::interact`'s
    # `is_covered_by_another_layer`): the z of the topmost interactive
    # layer under the pointer, resolved against the previous frame's
    # geometry in #begin_frame. A widget is hovered only when its own
    # layer's z equals it — the button a dropdown menu covers must not
    # highlight through the menu.
    @hover_top_z : Int32?

    # Этап 6 (plans/responsive-mobile.md): the minimum finger-sized
    # hit zone (44pt × font scale) — Context#begin_frame sets it while
    # the pointer is coarse, 0 on a fine pointer. Applied at hit-test
    # time to click/drag rects: the paint/layout rect stays untouched,
    # only pointer containment widens (see #hit_rect).
    property hit_floor : Float64 = 0.0

    # The pointer-containment rect for a registered widget: the paint
    # rect, grown symmetrically to the hit floor when the widget senses
    # clicks or drags and the floor is armed. Clip containment is
    # checked separately by every caller, so a floor-widened zone never
    # reaches outside its container.
    private def hit_rect(rect : Rect, sense : Sense) : Rect
      return rect unless @hit_floor > 0.0 && (sense.click? || sense.drag?)
      grow_x = {0.0, (@hit_floor - rect.width) / 2.0}.max
      grow_y = {0.0, (@hit_floor - rect.height) / 2.0}.max
      Rect.new(Pos2.new(rect.min.x - grow_x, rect.min.y - grow_y),
        Pos2.new(rect.max.x + grow_x, rect.max.y + grow_y))
    end

    # Modal state (egui `InteractionSnapshot` blocking): while a modal
    # is open, widgets on layers below Foreground get no interaction.
    # The flag is latched one frame (set during rendering, effective
    # from the next begin_frame) so ordering within a frame doesn't
    # matter — same trick as Focus.
    @modal_open : Bool
    @modal_next : Bool

    def initialize
      @data = IdTypeMap.new
      @areas = Areas.new
      @focus = Focus.new
      @animations = AnimationManager.new
      @style_animations = StyleAnimations.new
      @appear_anims = AppearAnims.new
      @transform_anims = TransformAnims.new
      @keyframe_anims = KeyframeAnims.new
      @open_popups = Set(Id).new
      # Interaction epoch (m2-gc, #begin_frame): растёт при любом
      # изменении ввода/вердикт-входов — сворачивается в subtree-ключи
      # (см. комментарий в #begin_frame).
      @interact_epoch = 1_u64
      @interact_fold = 0_u64
    @popups_opened_this_frame = Set(Id).new
    @tooltip_starts = {} of Id => Float64
    @pinned = {} of Id => Int64
    @pin_gen = 0_i64
    @menu_open = nil
    @layer_sizes = {} of Id => Vec2
    @virtual_rows = {} of Id => Hash(UInt64, Tuple(Float64, UInt64))
    @virtual_row_widths = {} of Id => Float64
    @inline_box_widths = {} of Id => Float64
    @fixed_size_layers = Set(Id).new
    @popup_rects = {} of Id => Rect
    @texture_cache = {} of String => UInt64
    @color_cache = {} of Color32 => Hsva
    @scroll_rects = {} of Id => ScrollSink
    @prev_scroll_rects = {} of Id => ScrollSink
    @tv_navigation = false
    @canvas_drag_owner = nil
    @canvas_drag_delta = Vec2.zero
    # Offset histories feeding kinetic scrolling (see history.cr) —
    # keyed by the scroll area id, pruned with the rest.
    @scroll_histories = {} of Id => History
      @duplicate_ids = [] of Id

      @slot_ids = [] of Id
      @slot_of = {} of Id => Int32
      @slot_free = [] of Int32
      @geo_gen = 1
      @cur_stamp = [] of Int32
      @cur_used = [] of Int32
      @cur_rects = [] of Rect
      @cur_senses = [] of Sense
      @cur_layers = [] of LayerId
      @cur_clips = [] of Rect
      @cur_order = [] of Int32
      @prv_stamp = [] of Int32
      @prv_rects = [] of Rect
      @prv_senses = [] of Sense
      @prv_layers = [] of LayerId
      @prv_clips = [] of Rect
      @prv_order = [] of Int32
      @used_ids = Set(Id).new
      @geo_version = 1
      # CSS `.tile:hover .tile-name` — hover verdicts of scoped BOXES
      # (Ui#box with a `:hover` rule on its class): written during the
      # box's tail (the rect exists only after the children ran), read
      # the NEXT frame by the descendants' state resolution — the same
      # previous-frame geometry pattern #interaction_state uses.
      @box_hovers = {} of Id => Bool
      @box_hovers_next = {} of Id => Bool
      # Union-буфер hover-окклюзии begin_frame (переиспользуется)
      @hover_layer_rects = {} of LayerId => Rect
      @rects_view = {} of Id => Rect
      @rects_view_at = 0
      @prev_rects_view = {} of Id => Rect
      @prev_rects_view_at = 0
      @prev_senses_view = {} of Id => Sense
      @prev_senses_view_at = 0
      @prev_layers_view = {} of Id => LayerId
      @prev_layers_view_at = 0
      # Text-input widgets created this frame (id → soft-keyboard profile
      # + editor mirror). Registered every frame by the widget (like
      # senses); the backend reads the FOCUSED entry after the frame to
      # show/hide the Android IME and feed it editor state (see
      # Context#wants_text_input? / Sokol#sync_android_ime).
      @text_inputs = {} of Id => NamedTuple(kind: TextInputKind, action: TextInputAction,
                                            text: String, cursor: Int32, anchor: Int32)
      # Snapshot «фокус — в текстовом поле», снятый в #end_frame по
      # свежему реестру. Реестр чистится в #begin_frame и заполняется
      # по ходу кадра, так что читающий его в начале кадра (скролл-к-
      # фокусу ScrollArea) всегда видит пустоту; снапшот переносит
      # ответ на следующий кадр.
      @focus_is_text_input = false

      @press_pos = nil
      @press_time = 0.0
      @potential_click_id = nil
      @potential_drag_id = nil
      @dragging_id = nil
      @drag_started_id = nil
      @drag_stopped_id = nil
      @moved_too_much_for_click = false
      @long_press_done = false
      @long_press_fired = false
      @long_press_pos = nil
      @clicked_id = nil
      @clicked_count = 0
      @any_click_pos = nil
      @last_click_pos = nil
      @last_click_time = -1.0
      @last_click_count = 0

      @pointer_pos = nil
      @pointer_down = false
      @pointer_delta = Vec2.zero
      @focus_press_pos = nil
      @hover_top_z = nil
      @modal_open = false
      @modal_next = false
    end

    def begin_frame(input : InputState) : Nil
      @modal_open = @modal_next
      @modal_next = false
      @popups_opened_this_frame.clear

      # Rotate scroll viewports. The wheel OWNER is not decided here:
      # #active_scroll_area? routes lazily at consume time (see there) —
      # a begin_frame snapshot can diverge from the consumer's pipeline
      # phase (the scroll oracle caught begin reading a sink map the
      # same frame's render no longer saw, dropping live deltas).
      # Свап двух персистентных хешей — тот же паттерн, что у SoA-массивов
      # ниже: prev получает прошлый кадр, current — очищенный бывший prev.
      # Hash#clear сохраняет ёмкость, стационарный кадр не аллоцирует
      # (m2-gc: floor пустого кадра; раньше здесь рождался новый Hash
      # каждый кадр).
      @prev_scroll_rects, @scroll_rects = @scroll_rects, @prev_scroll_rects
      @scroll_rects.clear
      @last_input = input
      # New frame — the recursive wheel split recomputes lazily (the
      # first #wheel_share call of THIS frame re-reads the rotated
      # sink map and this frame's input).
      @wheel_shares.clear
      @shares_done = false
      # Rotate last frame's geometry/sense/layer into the prev_* slots so
      # pointer events hit-test against stable, complete information.
      # SoA rotation: swap the array pairs and bump the generation —
      # no copying, no clearing (validity is `stamp == @geo_gen`,
      # absolute generations, so stale entries invalidate themselves).
      @prv_stamp, @cur_stamp = @cur_stamp, @prv_stamp
      @prv_rects, @cur_rects = @cur_rects, @prv_rects
      @prv_senses, @cur_senses = @cur_senses, @prv_senses
      @prv_layers, @cur_layers = @cur_layers, @prv_layers
      @prv_clips, @cur_clips = @cur_clips, @prv_clips
      @prv_order, @cur_order = @cur_order, @prv_order
      @cur_order.clear
      @geo_gen += 1
      @geo_version += 1
      @text_inputs.clear
      @duplicate_ids.clear

      # Resolve this frame's hover occlusion: union the previous
      # frame's interactive widgets per layer, then take the highest-z
      # layer whose union covers the pointer. Layers with only
      # non-interactive widgets (labels, tooltips are paint-only) never
      # block what's under them.
      @hover_top_z = nil
      if pos = input.pointer_pos
        # Переиспользуемый union-буфер (кадр в кадр, clear вместо нового {})
        @hover_layer_rects.clear
        layer_rects = @hover_layer_rects
        @prv_order.each do |i|
          sense = @prv_senses[i]
          next if sense.none?
          layer = @prv_layers[i]
          next if @modal_open && !layer.order.foreground?
          rect = hit_rect(@prv_rects[i], sense)
          if (hit = layer_rects[layer]?)
            layer_rects[layer] = hit.union(rect)
          else
            layer_rects[layer] = rect
          end
        end
        layer_rects.each do |layer, rect|
          next unless rect.contains?(pos)
          @hover_top_z = layer.z if @hover_top_z.nil? || layer.z > @hover_top_z.not_nil!
        end
      end

      @focus.begin_frame
      @clicked_id = nil
      @clicked_count = 0
      @any_click_pos = nil
      @drag_started_id = nil
      @drag_stopped_id = nil
      @long_press_fired = false

      # --- press: record both candidates, like egui InteractionState ---
      if input.pointer_pressed?
        @press_pos = input.pointer_pos
        @press_time = input.time
        @press_touch = input.touch_pointer?
        @moved_too_much_for_click = false
        @long_press_done = false
        @long_press_pos = nil
        @potential_click_id = topmost_at(input.pointer_pos) { |s| s.click? }
        @potential_drag_id = topmost_at(input.pointer_pos) { |s| s.drag? }
        @dragging_id = nil
        # A widget that senses drag but not click has nothing to
        # disambiguate, so the drag starts on press — no movement
        # threshold (upstream interaction.rs: "just sensitive to drags,
        # so we can mark it as dragged right away"). This is what makes
        # clicking anywhere on a slider rail set the value immediately.
        if (candidate = @potential_drag_id) &&
           !(ci = @slot_of[candidate]?).try { |i| @prv_stamp[i] == @geo_gen - 1 && @prv_senses[i].click? }
          @dragging_id = candidate
          @drag_started_id = candidate
        end
      end

      # --- motion while pressed: decide click vs drag ---
      if (origin = @press_pos) && input.pointer_down? && (pos = input.pointer_pos)
        # Touch presses get the finger-sized slop (TOUCH_MAX_DIST): a
        # wobbling tap stays a tap, and the long-press timeout below
        # survives finger jitter.
        if (pos - origin).length >
           (@press_touch ? TOUCH_MAX_DIST : CLICK_MAX_DIST)
          @moved_too_much_for_click = true
          if @dragging_id.nil? && (candidate = @potential_drag_id)
            @dragging_id = candidate
            @drag_started_id = candidate
          end
        end
      end

      # --- release: click classification (single/double/triple) ---
      if input.pointer_released?
        # A multitouch TAKEOVER release (a second finger landed — the
        # pinch swallowed the pointer; InputState#pointer_cancelled?):
        # not the user lifting the finger. The press state clears, but
        # neither a click nor drag_stopped fires — the finger's velocity
        # at the takeover moment must not commit a swipe (a pinch
        # starting over a pager was paging the film strip).
        cancelled = input.pointer_cancelled?
        # A completed click gesture anywhere on screen — even when no
        # widget was hit (empty space), which is exactly the case
        # close-on-outside-click must catch. A release that ends a
        # LONG-PRESS is not a click: it must not act anywhere (not
        # close the menu it just opened, not press a button).
        @any_click_pos = input.pointer_pos if !cancelled &&
          !@moved_too_much_for_click && !@long_press_done
        click_id = @potential_click_id
        if !cancelled && click_id && !@moved_too_much_for_click &&
           !@long_press_done &&
           rect_contains?(click_id, input.pointer_pos)
          count = 1
          # The two taps of a FINGER double-tap land dozens of pixels
          # apart — the mouse-tight CLICK_MAX_DIST pairing radius (6pt)
          # split them into two singles ("double tap doesn't always
          # fire" on a phone). The touch twin pairs them (≈ Android
          # ViewConfiguration's double-tap slop, 100 density-px ≈ 36pt;
          # a mouse keeps the tight radius). touch_pointer? is latched
          # from this release's events — a finger just lifted here.
          pair_dist = input.touch_pointer? ? TOUCH_DOUBLE_DIST : CLICK_MAX_DIST
          if (last_pos = @last_click_pos) && @last_click_time >= 0.0 &&
             input.pointer_pos && (input.pointer_pos.not_nil! - last_pos).length <= pair_dist &&
             input.time - @last_click_time <= DOUBLE_CLICK_TIME
            count = @last_click_count >= 3 ? 1 : @last_click_count + 1
          end
          @clicked_id = click_id
          @clicked_count = count
          @last_click_pos = input.pointer_pos
          @last_click_time = input.time
          @last_click_count = count
        end
        @drag_stopped_id = @dragging_id if @dragging_id && !cancelled
        @dragging_id = nil
        @press_pos = nil
        @potential_click_id = nil
        @potential_drag_id = nil
      end

      # --- long-press → synthetic secondary press (context menus) ---
      # Fires once per press, only while the pointer stayed put (the
      # click-vs-drag threshold doubles as the wiggle room) and no
      # widget drag engaged. It must NOT disturb the press state:
      # hold-repeat widgets (NumberInput spin buttons) read `pressed?`
      # while held, and the drag candidate lets a long-press-then-drag
      # extend a text selection. The release CLICK is suppressed in
      # the release block below via `@long_press_done` instead (an
      # Android long-press never also clicks).
      if (origin = @press_pos) && input.pointer_down? &&
         !@long_press_done && !@moved_too_much_for_click &&
         @dragging_id.nil? &&
         input.time - @press_time >= LONG_PRESS_TIME
        @long_press_done = true
        @long_press_fired = true
        @long_press_pos = input.pointer_pos
      end

      @pointer_down = input.pointer_down?
      @pointer_pos = input.pointer_pos
      @pointer_delta = input.pointer_delta

      # Canvas drag-to-scroll gesture bookkeeping (see the field comment
      # above): latch the owner scroll viewport at press — only when NO
      # drag-sensing widget was under the pointer (that widget would own
      # the gesture) and the press is inside a scroll viewport (previous
      # frame's registration, like every hit-test here); accumulate the
      # per-frame pointer delta while the pointer stays down.
      @canvas_drag_delta = Vec2.zero
      if input.pointer_pressed? && @potential_drag_id.nil? &&
         (pos = input.pointer_pos)
        @canvas_drag_owner = topmost_scroll_at(pos)
      elsif !input.pointer_down?
        @canvas_drag_owner = nil
      elsif @canvas_drag_owner
        @canvas_drag_delta = @pointer_delta
      end
      # A press this frame: checked at end_frame against the focused
      # widget's rect (see #end_frame — the click-outside-clears-focus
      # rule, upstream egui behavior).
      @focus_press_pos = input.pointer_pos if input.pointer_pressed?

      # --- interaction epoch (m2-gc, subtree-ключи) -----------------------
      # Всё, от чего зависит #interaction_state КАКОГО УГОДНО id (позиция
      # и кнопки указателя, окклюзия hover_top_z, модальность, зажатый
      # клик-кандидат, drag, глубина disabled/force_state), сворачивается
      # в один UInt64; изменение ЛЮБОГО входа = эпоха выросла. Свернув
      # эпоху в ключи subtree-кэша, получаем: хендлер, минтящий СВОИ id
      # (слайдер, степпер — id вне зоны видимости key-машины), после
      # любого изменения ввода прогоняется заново, кадр оседает. На
      # статичном кадре без ввода эпоха стабильна → реплей. Over-
      # инвалидация (один лишний полный кадр) дёшево; under-инвалидация
      # (замороженный кадр) — единственная настоящая опасность дефолтного
      # кэширования, её эта эпоха и закрывает.
      #
      # ПОЗИЦИЯ КВАНТУЕТСЯ (сетка EPOCH_POS_QUANT пт): точная позиция в
      # фолде делала каждый кадр движения мыши новым ключом КАЖДОГО
      # subtree → лавина записей под меняющимися ключами → периодический
      # clear-по-бюджету paint-кэша → визуальный фликер и потерянные
      # клики (живое приложение). Сетка ограничивает живой набор записей
      # (STALE=3 кадра выметает хвост), hover-лаг bounded ≤4 пт
      # движения — незаметен; жёсткие гейты (нажатие/драг/фокус) точны
      # покадрово. (Константа сетки — EPOCH_POS_QUANT, на уровне класса.)
      #
      # hover_top_z СОЗНАТЕЛЬНО НЕ В ФОЛДЕ: он вычисляется из прошлого
      # кадра и зависит от того, ЧТО реплеилось — fold→ключ→entry→
      # регистрации→hz→fold замыкалось в петлю (припаркованный указатель:
      # hz осциллировал nil↔0, эпоха росла каждый кадр, курсор мерцал
      # Pointer/Default, промахи +10/кадр). Его вердикт-следствия видны
      # ключам через fold_hover_states (hover-вердикты узлов) и через
      # pointer/press-входы; новый слой-окклюдер меняет hover-вердикты →
      # фолд → ключ — той же петли не возникает, вердикт первичен.
      fold = 0xcbf29ce484222325_u64
      if (pos = @pointer_pos)
        fold = (fold &* 31 &+
          ((pos.x / EPOCH_POS_QUANT).floor.to_i64.unsafe_as(UInt64))) &* 31 &+
          ((pos.y / EPOCH_POS_QUANT).floor.to_i64.unsafe_as(UInt64))
      end
      fold = fold &* 31 &+ @pointer_down.unsafe_as(UInt64)
      fold = fold &* 31 &+ @modal_open.unsafe_as(UInt64)
      fold = fold &* 31 &+ (@potential_click_id.try(&.value) || UInt64::MAX)
      fold = fold &* 31 &+ (@dragging_id.try(&.value) || UInt64::MAX)
      fold = fold &* 31 &+ @disabled_depth.to_u64!
      fold = fold &* 31 &+ @forced_state.size.to_u64!
      @interact_epoch += 1 if fold != @interact_fold
      @interact_fold = fold

      navigate_focus(input)
    end

    def end_frame : Nil
      # Snapshot for focus-driven scrolling (ScrollArea): was the
      # focused widget a text input THIS frame — the registry below is
      # cleared in #begin_frame and refilled while widgets draw, so a
      # mid-frame reader (ScrollArea renders before its children
      # re-register) always sees it empty. Take the answer HERE, with
      # the full frame's registry.
      @focus_is_text_input = !!@focus.id.try { |fid| @text_inputs[fid]? }
      # Rebuild the used-id set from the slot stamps (registration
      # order), free the slots of widgets absent this frame, compact
      # when recycling has left too many holes. The freed slots' prev
      # data may still be pending in the arrays — that is exactly the
      # hash model's semantics (a widget's geometry stays hit-testable
      # for one frame after it disappears), and the stamps keep it
      # readable until the next rotation makes it stale.
      @used_ids.clear
      @slot_ids.each_with_index do |id, i|
        if @cur_used[i] == @geo_gen
          @used_ids.add(id)
        elsif @slot_of[id]? == i
          # Free ONLY when this slot is the id's live mapping AND the
          # slot went unused. A recycled slot keeps its PREVIOUS id in
          # @slot_ids while that id now lives at another index; matching
          # on the id alone would delete the live mapping and re-push
          # the already-free index into @slot_free — one slot handed to
          # two ids, a ghost @slot_of entry, and (after the next
          # compact_slots shrink) an out-of-bounds index in #use_id.
          @slot_of.delete(id)
          @slot_free << i
        end
      end
      compact_slots if @slot_free.size > @slot_ids.size // 2
      # Rotate the box-hover verdicts: what the boxes wrote during this
      # frame's tails becomes what the descendants read next frame.
      # Boxes with a `:hover` rule rewrite their entry every frame
      # they render, so the swap also prunes boxes that vanished.
      # Оба хэша переиспользуются (swap + clear, не новые {}). 
      @box_hovers, @box_hovers_next = @box_hovers_next, @box_hovers
      @box_hovers_next.clear
      # Pinned ids (see #pin): exempt from the prune below — the scroll
      # offset of a page covered by a pushed route survives the round
      # trip. The pin map itself is TTL-evicted a generation at a time.
      @pin_gen += 1
      @pinned.reject! { |_, t| @pin_gen - t > PIN_TTL }
      @pinned.each_key { |k| @used_ids.add(k) }
      # Prune per-widget state of widgets that no longer exist (egui
      # `Memory::end_pass(used_ids)`).
      @data.keep_only(@used_ids)
      @scroll_histories.select! { |id, _| @used_ids.includes?(id) }
      @appear_anims.select_used!(@used_ids)
      @transform_anims.select_used!(@used_ids)
      close_popups_if_clicked_elsewhere
      # egui: a pointer press that didn't land on the focused widget
      # drops keyboard focus — click/tap outside a text field and the
      # focus (and with it the mobile soft keyboard) goes away. A press
      # on ANOTHER focusable already re-requested focus during update
      # and its rect contains the press, so it survives.
      if (pos = @focus_press_pos) && (fid = @focus.id)
        rect = nil
        if (i = @slot_of[fid]?) && @cur_stamp[i] == @geo_gen
          rect = @cur_rects[i]
        end
        @focus.clear if rect.nil? || !rect.contains?(pos)
      end
      @focus_press_pos = nil
    end

    def modal_open? : Bool
      @modal_open
    end

    # CSS `.tile:hover .tile-name`: the hover verdict of a scoped box
    # (Ui#box with a `:hover` rule), read by the state resolution of
    # every widget in its subtree. Previous-frame geometry, like
    # #interaction_state — the box's rect exists only after its
    # children ran.
    def box_hover?(id : Id) : Bool
      @box_hovers[id]? || false
    end

    # The writer (Ui#box tail): `hovered` is the pointer-in-rect
    # verdict against this frame's final rect; it lands in the
    # readable map at the next #end_frame.
    def set_box_hover(id : Id, hovered : Bool) : Nil
      @box_hovers_next[id] = hovered
    end

    # Interaction epoch (m2-gc, сворачивается в subtree-ключи): растёт
    # в #begin_frame при любом изменении вердикт-входов.
    getter interact_epoch : UInt64

    # Debug (EGUI_HOVERDBG): строковое представление входов epoch-фолда
    # для диагностики нестабильных входов.
    def interact_fold_debug : String
      pos = @pointer_pos
      String.build do |io|
        io << "q=" << (pos ? "#{(pos.x / EPOCH_POS_QUANT).floor},#{(pos.y / EPOCH_POS_QUANT).floor}" : "nil")
        io << " hz=" << @hover_top_z.inspect
        io << " click=" << @potential_click_id.inspect
        io << " drag=" << @dragging_id.inspect
        io << " modal=" << @modal_open
        io << " dis=" << @disabled_depth
        io << " fs=" << @forced_state.size
        io << " fold=" << @interact_fold.to_s(16)
      end
    end

    # The state string ("hover"/"active"/nil) a widget's cascade will
    # resolve to THIS frame — a mirror of the verdict #interact is
    # about to produce, derived from the same sources (previous
    # frame's geometry, pointer, press state). Deterministic BEFORE
    # registration: the paint cache keys on it so a hover switch
    # changes the key (rebuild) while steady hover replays. Keep in
    # sync with #interact's hovered/pressed logic.
    def interaction_state(id : Id) : String?
      return nil if @disabled_depth > 0
      # ui.force_state pin: the nearest scope's value is the verdict;
      # a nil at the top falls through to the real pointer logic.
      if (fs = @forced_state.last?)
        return fs
      end
      if (p = @pointer_pos) && @pointer_down &&
         @potential_click_id == id && !@moved_too_much_for_click
        return "active"
      end
      return nil unless (p = @pointer_pos)
      if (i = @slot_of[id]?) && @prv_stamp[i] == @geo_gen - 1
        layer = @prv_layers[i]
        return nil if @modal_open && !layer.order.foreground?
        if (@hover_top_z.nil? || layer.z >= @hover_top_z.not_nil!) &&
           !@prv_senses[i].none? &&
           hit_rect(@prv_rects[i], @prv_senses[i]).contains?(p) &&
           @prv_clips[i].contains?(p)
          return "hover"
        end
      end
      nil
    end

    # Called by ScrollArea while rendering: registers this frame's
    # viewport for next frame's arbitration. The viewport/content ids
    # also count as "used" so their IdTypeMap cells (offset, content
    # size) survive end-frame pruning — they have no #interact call of
    # their own (the scrollbar's id does, via ui.interact).
    # Mark an id as used this frame so its IdTypeMap cell survives
    # end-frame pruning (for state keys that have no #interact call of
    # their own — e.g. Grid's persisted column widths).
    def use_id(id : Id) : Nil
      # Marks the slot used without registering geometry (use_id ids
      # must not appear in #widget_rects).
      i = ensure_slot(id)
      @cur_used[i] = @geo_gen
    end

    # Pin a widget's IdTypeMap cells past the end-frame prune (see
    # #pinned): the widget calls this every frame it renders; frames it
    # doesn't (a route covering its page), the cells survive up to
    # PIN_TTL after the last touch.
    PIN_TTL = 180_000_i64 # ~50 минут при 60 fps — стек роутов живёт долго
    def pin(id : Id) : Nil
      @pinned[id] = @pin_gen
    end

    # Register a scroll sink. `can_v`/`can_h` say which axes the sink
    # can actually scroll this frame (scroll chaining skips the rest —
    # see ScrollSink). Defaults keep every legacy sink always eligible.
    # `chain` + `room_up`/`room_down` opt the sink into RECURSIVE wheel
    # chaining (true scroll containers only — see ScrollSink, #wheel_share).
    def register_scroll_area(id : Id, rect : Rect, layer : LayerId,
                             can_v : Bool = true,
                             can_h : Bool = true,
                             chain : Bool = false,
                             room_up : Float64 = 0.0,
                             room_down : Float64 = 0.0) : Nil
      @scroll_rects[id] = ScrollSink.new(rect, layer, can_v, can_h,
        chain, room_up, room_down)
      # Via #use_id (slot stamp) — #end_frame rebuilds the used-id set
      # from the slots, so a direct set insert here would be wiped.
      use_id(id)
      use_id(id.child(0))
    end

    # The scroll area that owns this frame's scroll delta (nil = none).
    # Routed LAZILY at consume time against the previous frame's sinks:
    # consumers (ScrollArea, TextArea, wheel-spinning widgets) all read
    # this during render, where `@prev_scroll_rects`, the pointer and
    # the wheel are the same snapshot the verdict is computed over. A
    # begin_frame-cached verdict once diverged from the consumer's
    # pipeline phase and silently dropped wheel deltas (scroll oracle:
    # hit=nil while the same frame's render saw a valid, containing,
    # can_v sink under the pointer).
    def active_scroll_area? : Id?
      inp = @last_input || return nil
      pos = inp.pointer_pos || return nil
      shift = inp.modifiers.shift
      # Dominant-axis routing: a wheel with a VERTICAL component routes
      # to the vertical axis even when it carries a horizontal drift —
      # trackpad gestures are never perfectly axis-aligned (native
      # capture: most "vertical" events carry sx=±0.1..0.6 dust), and
      # requiring can_h for such frames silently dropped them on
      # v-only areas (the scroll oracle's frozen start). Horizontal
      # routing stays for pure-horizontal wheels and shift+wheel.
      wheel_v = !inp.scroll.y.zero? && !shift
      wheel_h = !wheel_v &&
        (!inp.scroll.x.zero? || (!inp.scroll.y.zero? && shift))
      topmost_scroll_at(pos, require_v: wheel_v, require_h: wheel_h)
    end

    # This sink's share of the frame's VERTICAL wheel delta, in the same
    # units as `input.scroll.y` (0 = consume nothing). RECURSIVE chaining
    # (the browser overflow rule): the delta is cut along the containment
    # chain of sinks under the pointer, innermost first — each container
    # consumes up to its registered headroom, the remainder flows outward.
    # What nobody can consume dies (everything at an edge — the browser
    # stops too). `scale` is the multiplier the consumer applies to
    # scroll units to get points (scroll_speed for notch wheels,
    # PRECISE_SCALE for trackpads); the split is computed in points and
    # converted back, so every consumer in the chain sees its exact cut.
    #
    # Computed once per frame, lazily on the first call: outer ScrollAreas
    # render before inner ones, so the split lands before any kinetic
    # scroller has touched the delta. Steppers (NumberInput, closed
    # SelectBox/ComboBox, Plot) are sinks but not `chain` — the FIRST
    # non-chain sink blocks the walk: the wheel spins the stepper, the
    # page under it stands still (the pre-chaining contract).
    def wheel_share(id : Id, scale : Float64) : Float64
      compute_wheel_shares(scale) unless @shares_done
      @wheel_shares[id]? || 0.0
    end

    private def compute_wheel_shares(scale : Float64) : Nil
      @shares_done = true
      inp = @last_input || return
      # Vertical unshifted wheels only: shift+wheel rides the horizontal
      # axis (legacy single-owner semantics there), pure-x wheels never
      # touch the vertical shares.
      return if inp.scroll.y.zero? || inp.modifiers.shift
      pos = inp.pointer_pos || return

      # The chain: sinks under the pointer, INNERMOST first. Nested
      # scrollables share the layer (child Uis don't bump z), so the
      # order is containment depth: how many other sinks' rects contain
      # this one (ties — the smaller viewport wins).
      sinks = @prev_scroll_rects.to_a.select do |_, s|
        s.rect.contains?(pos) && s.can_v &&
          (!@modal_open || s.layer.order.foreground?)
      end
      return if sinks.empty?
      sinks.sort_by! do |(sid, s)|
        depth = sinks.count { |(_, o)| o.rect.contains?(s.rect.center) }
        {-depth, s.rect.width * s.rect.height}
      end
      chain = [sinks.shift]
      if chain.first[1].chain
        sinks.each do |pair|
          break unless pair[1].chain
          chain << pair
        end
      end

      # Cut the delta (in points) along the chain: inner containers take
      # up to their headroom, the remainder flows outward.
      pts = inp.scroll.y * scale
      chain.each do |sid, s|
        room = pts > 0.0 ? s.room_down : s.room_up
        take = room >= pts.abs ? pts : pts.sign * room
        @wheel_shares[sid] = take / scale
        pts -= take
        break if pts.abs < 1e-9
      end
    end

    # Last frame's registered sink for `id` — oracle diagnostics only
    # (examples/egui_scroll.cr logs can_v/rect to explain dropped
    # wheel frames; the hash rotates in #begin_frame).
    def prev_scroll_sink(id : Id) : ScrollSink?
      @prev_scroll_rects[id]?
    end

    # The frame's input state, stashed by #begin_frame — the lazy
    # wheel routing in #active_scroll_area? reads pointer/wheel from
    # it at consume time.
    @last_input : InputState? = nil

    # Persistent offset history of a scrollable (kinetic scrolling).
    def scroll_history(id : Id) : History
      @scroll_histories[id] ||= History.new(2..128, 0.1)
    end

    # Called by Context#modal while rendering the modal this frame;
    # blocking takes effect from the next begin_frame.
    def mark_modal : Nil
      @modal_next = true
    end

    # --- ui.enabled(false) regions ---------------------------------------
    # Depth counter: while > 0 every #interact verdict is dead (widgets
    # still register, so their persistent state survives the gray-out).
    @disabled_depth = 0

    def push_disabled : Nil
      @disabled_depth += 1
    end

    def pop_disabled : Nil
      @disabled_depth = {0, @disabled_depth - 1}.max
    end

    def disabled? : Bool
      @disabled_depth > 0
    end

    # --- ui.force_state(state) regions ----------------------------------
    # A pinned interaction state ("hover"/"active") for every widget
    # rendered inside the scope — visual debugging without a pointer:
    # pin the state instead of chasing the widget with the mouse.
    # Synchronous render scope, exactly
    # like push_disabled. A nil at the stack top passes through to
    # the real pointer verdict; a value pins BOTH the state string
    # (#interaction_state) and the visual hovered/active flags of the
    # #interact verdict — clicks, drags and focus keep reporting the
    # actual input.
    @forced_state : Array(String?) = [] of String?

    def push_forced_state(state : String?) : Nil
      @forced_state.push(state)
    end

    def pop_forced_state : Nil
      @forced_state.pop
    end

    # The state the innermost ui.force_state scope pins (nil = none).
    def forced_state? : String?
      @forced_state.last?
    end

    # The interaction query every widget makes (egui `Context::interact`).
    # `clip` is the owning container's clip rect (panel/window/scroll
    # viewport): parts of a widget outside it are painted over by the
    # container below, so they must not be hit-tested either (upstream
    # `Context::interact` intersects with the layer's clip rect).
    def interact(id : Id, rect : Rect, sense : Sense,
                 layer : LayerId = LayerId.background,
                 clip : Rect = Rect.infinite) : InteractionVerdict
      # Duplicate ids are the classic immediate-mode bug: two widgets
      # minted the same id and fight over state. Record, don't crash.
      # One hash op (id → slot) instead of the eight the Hash model
      # paid (seen/used sets + four inserts + the duplicate probe).
      Egui::Phase.set "mem.slot"
      i = ensure_slot(id)
      if @cur_stamp[i] == @geo_gen
        @duplicate_ids << id unless @duplicate_ids.includes?(id)
      else
        @cur_stamp[i] = @geo_gen
        @cur_order << i
      end
      @cur_used[i] = @geo_gen
      @cur_rects[i] = rect
      @cur_senses[i] = sense
      @cur_layers[i] = layer
      @cur_clips[i] = clip
      @geo_version += 1

      # A modal blocks interaction with everything below its layer. The
      # inspector panels ride the Foreground ORDER (BaseInspector#layer)
      # and pass the gate — a debug tool is never blocked by the app.
      if @modal_open && !layer.order.foreground?
        return InteractionVerdict.new(false, false, 0, false, false,
          false, false, Vec2.zero, false)
      end

      # `ui.enabled(false)`: dead verdicts, but the widget's state (and
      # registration above) survives the gray-out.
      return InteractionVerdict.new(false, false, 0, false, false,
        false, false, Vec2.zero, false) if @disabled_depth > 0

      # Focus keep-alive (upstream: focusables register interest every
      # frame): the focused focusable re-requests focus so the
      # dead-man's switch only fires when the widget disappears.
      @focus.keep_alive(id) if sense.focusable? && @focus.id == id

      pos = @pointer_pos
      # Hover needs no strictly-higher layer under the pointer
      Egui::Phase.set "mem.hover"
      hovered = false
      # (@hover_top_z): rect containment alone would mark the button
      # under a popup as hovered too. When nothing interactive was under
      # the pointer last frame (fresh widget, empty frame), keep the
      # plain containment behavior (see #begin_frame).
      hovered = false
      if (p = pos) && (@hover_top_z.nil? || layer.z >= @hover_top_z.not_nil!) &&
         !sense.none?
        hovered = hit_rect(rect, sense).contains?(p) && clip.contains?(p)
      end

      clicked = sense.click? && @clicked_id == id
      click_count = clicked ? @clicked_count : 0
      # TV navigation (D-pad OK): Enter/Space on the focused click-only
      # focusable clicks it. Drag-sensing widgets (text areas, canvases,
      # sliders) are excluded — they read the keyboard themselves
      # (caret motion, Enter submits) and an extra synthetic click
      # would fight them.
      if @tv_navigation && !clicked && sense.click? && sense.focusable? &&
         !sense.drag? && @focus.id == id && (inp = @last_input) &&
         (inp.consume_key(KeyCode::Enter) || inp.consume_key(KeyCode::Space))
        clicked = true
        click_count = 1
      end
      pressed = sense.click? && @pointer_down && @potential_click_id == id &&
                !@moved_too_much_for_click
      dragged = sense.drag? && @dragging_id == id
      drag_started = dragged && @drag_started_id == id
      drag_stopped = sense.drag? && @drag_stopped_id == id
      # Drag engages only after the CLICK_MAX_DIST click-vs-drag
      # threshold; @pointer_delta on that engagement frame covers just
      # the last frame's motion, silently dropping the sub-threshold
      # distance. On a mouse that's imperceptible; on touch it reads as
      # "the window doesn't grab / lags" — a dead zone on every grab.
      # Backfill on the engagement frame: delta = press → current.
      drag_delta = if dragged
                     if drag_started && (origin = @press_pos) &&
                        (p = @pointer_pos)
                       p - origin
                     else
                       @pointer_delta
                     end
                   else
                     Vec2.zero
                   end
      active = pressed || dragged

      # ui.force_state pin: only the VISUAL flags move — a widget under
      # a forced scope paints as hovered/active while clicks, drags and
      # focus keep reporting the actual input (a debug gallery must not
      # fire the widgets it shows).
      if (fs = @forced_state.last?)
        hovered = true if fs == "hover" || fs == "active"
        active = true if fs == "active"
      end

      InteractionVerdict.new(hovered, clicked, click_count, pressed,
        dragged, drag_started, drag_stopped, drag_delta, active)
    end

    # --- popups (egui popups: open set + click-elsewhere closes) -------

    def open_popup(id : Id) : Nil
      @open_popups.add(id)
      @popups_opened_this_frame.add(id)
    end

    def close_popup(id : Id) : Nil
      @open_popups.delete(id)
      @popups_opened_this_frame.delete(id)
      @popup_rects.delete(id)
    end

    def close_all_popups : Nil
      @open_popups.clear
      @popup_rects.clear
    end

    private def close_popups_if_clicked_elsewhere : Nil
      return if @open_popups.empty?
      pos = @any_click_pos
      return unless pos
      @open_popups.dup.each do |pop_id|
        # A popup opened by this very click survives it (the open happens
        # during rendering, after the click was classified).
        next if @popups_opened_this_frame.includes?(pop_id)
        # A click inside the popup — including its non-interactive parts
        # (frame padding, the calendar header) — is not "elsewhere".
        next if @popup_rects[pop_id]?.try(&.contains?(pos))
        @open_popups.delete(pop_id)
        @popup_rects.delete(pop_id)
      end
      # Drop a stale menu state if its popup just closed (the menu bar's
      # hover-to-switch reads it).
      if (menu = @menu_open) && !@open_popups.includes?(Id.from("popup/#{menu}"))
        @menu_open = nil
      end
    end

    # --- internals ------------------------------------------------------

    # Slot bookkeeping (see the field comment at the SoA block). A
    # recycled slot needs no stamp poisoning: stamps are absolute
    # generations, and a generation is never re-issued, so stale data
    # fails every `stamp == @geo_gen` comparison on its own.
    private def ensure_slot(id : Id) : Int32
      if (i = @slot_of[id]?)
        # Never index the SoA arrays with an unvalidated cached index:
        # a ghost entry (see end_frame/compact_slots) can point past
        # the arrays after a shrink. Live mappings round-trip
        # (@slot_of[id] == i <=> @slot_ids[i] == id); anything else is
        # stale and gets dropped here.
        return i if i < @slot_ids.size && @slot_ids[i] == id
        @slot_of.delete(id)
      end
      if (i = @slot_free.pop?)
        @slot_ids[i] = id
      else
        i = @slot_ids.size
        @slot_ids.push(id)
        @cur_stamp.push(0)
        @prv_stamp.push(0)
        @cur_used.push(0)
        @cur_rects.push(Rect.zero)
        @prv_rects.push(Rect.zero)
        @cur_senses.push(Sense.none)
        @prv_senses.push(Sense.none)
        @cur_layers.push(LayerId.background)
        @prv_layers.push(LayerId.background)
        @cur_clips.push(Rect.infinite)
        @prv_clips.push(Rect.infinite)
      end
      @slot_of[id] = i
      i
    end

    # Drop freed slots wholesale and reindex (end_frame only, when
    # more than half the slots are holes): keeps the SoA arrays tight
    # for id-churning UIs (virtual lists). @prv_order is NOT remapped
    # on purpose — it is about to be cleared by the next rotation,
    # while @cur_order becomes the next frame's prev order and must
    # stay valid.
    private def compact_slots : Nil
      remap = Array(Int32).new(@slot_ids.size, -1)
      j = 0
      @slot_ids.each_with_index do |id, i|
        next unless @slot_of[id]? == i # freed slots were unmapped
        remap[i] = j
        if j != i
          @slot_ids[j] = id
          @slot_of[id] = j
          @cur_stamp[j] = @cur_stamp[i]
          @prv_stamp[j] = @prv_stamp[i]
          @cur_used[j] = @cur_used[i]
          @cur_rects[j] = @cur_rects[i]
          @prv_rects[j] = @prv_rects[i]
          @cur_senses[j] = @cur_senses[i]
          @prv_senses[j] = @prv_senses[i]
          @cur_layers[j] = @cur_layers[i]
          @prv_layers[j] = @prv_layers[i]
          @cur_clips[j] = @cur_clips[i]
          @prv_clips[j] = @prv_clips[i]
        end
        j += 1
      end
      return if j == @slot_ids.size
      drop = @slot_ids.size - j
      @slot_ids.pop(drop)
      @cur_stamp.pop(drop)
      @prv_stamp.pop(drop)
      @cur_used.pop(drop)
      @cur_rects.pop(drop)
      @prv_rects.pop(drop)
      @cur_senses.pop(drop)
      @prv_senses.pop(drop)
      @cur_layers.pop(drop)
      @prv_layers.pop(drop)
      @cur_clips.pop(drop)
      @prv_clips.pop(drop)
      @slot_free.clear
      # Purge ghost @slot_of entries — mappings whose slot was dropped
      # (or now belongs to another id). Nothing else removes them, and
      # a stale index past the shrunken arrays is an out-of-bounds
      # access in every SoA reader (#use_id, #interact,
      # #interaction_state).
      @slot_of.select! { |id, i| i < @slot_ids.size && @slot_ids[i] == id }
      @cur_order.map! { |i| remap[i] }
      @geo_version += 1
    end

    # --- lazy Hash views (the old public getters) -----------------------
    # Rebuilt on first read after any geometry write or rotation
    # (@geo_version); the frame path itself never pays for them.
    # Order follows registration order, like the Hash model's
    # insertion order (specs read #widget_rects.values positionally).

    def widget_rects : Hash(Id, Rect)
      if @rects_view_at != @geo_version
        @rects_view.clear
        @cur_order.each do |i|
          @rects_view[@slot_ids[i]] = @cur_rects[i] if @cur_stamp[i] == @geo_gen
        end
        @rects_view_at = @geo_version
      end
      @rects_view
    end

    def prev_widget_rects : Hash(Id, Rect)
      if @prev_rects_view_at != @geo_version
        @prev_rects_view.clear
        @prv_order.each do |i|
          @prev_rects_view[@slot_ids[i]] = @prv_rects[i] if @prv_stamp[i] == @geo_gen - 1
        end
        @prev_rects_view_at = @geo_version
      end
      @prev_rects_view
    end

    def prev_widget_senses : Hash(Id, Sense)
      if @prev_senses_view_at != @geo_version
        @prev_senses_view.clear
        @prv_order.each do |i|
          @prev_senses_view[@slot_ids[i]] = @prv_senses[i] if @prv_stamp[i] == @geo_gen - 1
        end
        @prev_senses_view_at = @geo_version
      end
      @prev_senses_view
    end

    def prev_widget_layers : Hash(Id, LayerId)
      if @prev_layers_view_at != @geo_version
        @prev_layers_view.clear
        @prv_order.each do |i|
          @prev_layers_view[@slot_ids[i]] = @prv_layers[i] if @prv_stamp[i] == @geo_gen - 1
        end
        @prev_layers_view_at = @geo_version
      end
      @prev_layers_view
    end

    # Keyboard focus navigation (upstream `Focus` + memory/mod.rs):
    # Tab / Shift+Tab cycles focusables in creation order; arrows move
    # geometrically to the nearest focusable in that direction, unless
    # the focused widget locked them (slider/drag value). Runs against
    # the previous frame's geometry, before any widget renders.
    # --- soft keyboard (Android IME) -------------------------------------
    # Widgets call #register_text_input while drawing (every frame, like
    # sense registration); the backend asks #focused_text_input after the
    # frame — non-nil means the system keyboard should be up. The editor
    # mirror (text/cursor/anchor) feeds the IME's editor queries and
    # selection updates — native-editor behavior Gboard's hold-to-delete
    # and autocorrect rely on.

    def register_text_input(id : Id, kind : TextInputKind,
                            action : TextInputAction, text : String,
                            cursor : Int32, anchor : Int32) : Nil
      @text_inputs[id] = {kind: kind, action: action, text: text,
                          cursor: cursor, anchor: anchor}
    end

    def focused_text_input : NamedTuple(kind: TextInputKind, action: TextInputAction,
                                        text: String, cursor: Int32, anchor: Int32)?
      @focus.id.try { |fid| @text_inputs[fid]? }
    end

    # End-frame snapshot of «the focused widget is a text input» — see
    # #end_frame. This is what focus-driven scrolling reads mid-frame.
    def focus_is_text_input? : Bool
      @focus_is_text_input
    end

    # Previous-frame rect of the focused widget, nil when nothing is
    # focused or the widget vanished — what focus-driven scrolling
    # (TV navigation) brings into view.
    def focused_rect? : Rect?
      fid = @focus.id || return nil
      fi = @slot_of[fid]? || return nil
      return nil unless @prv_stamp[fi] == @geo_gen - 1
      @prv_rects[fi]?
    end

    private def navigate_focus(input : InputState) : Nil
      # The focused widget claimed the whole keyboard (a terminal
      # passing Tab/arrows to its child): no focus navigation at all.
      return if @focus.lock_keyboard?

      # Zero-alloc floor: the focusables array used to be built every
      # frame even when nothing on screen is focusable (the empty
      # frame) or no navigation key is down. Scan first (block-free,
      # inlines), build the array only inside a branch that uses it.
      has_focusable = false
      j = 0
      order_size = @prv_order.size
      while j < order_size
        if @prv_senses[@prv_order.unsafe_fetch(j)].focusable?
          has_focusable = true
          break
        end
        j += 1
      end
      return unless has_focusable

      tab = input.key_pressed?(KeyCode::Tab) && !input.modifiers.alt &&
            !input.modifiers.ctrl

      # The arrow candidate (nil without a focusable rect in the
      # previous frame) — computed up front so the array is not built
      # for frames that only have arrows, and the arrows still work
      # when focus sits on a vanished widget (same rect guard as
      # before).
      key : KeyCode? = nil
      dir = Vec2.zero
      focused = @focus.id
      if focused && (fi = @slot_of[focused]?) &&
         @prv_stamp[fi] == @geo_gen - 1
        if !@focus.lock_h? && input.key_pressed?(KeyCode::Left)
          key, dir = KeyCode::Left, Vec2.new(-1.0, 0.0)
        elsif !@focus.lock_h? && input.key_pressed?(KeyCode::Right)
          key, dir = KeyCode::Right, Vec2.new(1.0, 0.0)
        elsif !@focus.lock_v? && input.key_pressed?(KeyCode::Up)
          key, dir = KeyCode::Up, Vec2.new(0.0, -1.0)
        elsif !@focus.lock_v? && input.key_pressed?(KeyCode::Down)
          key, dir = KeyCode::Down, Vec2.new(0.0, 1.0)
        end
      end
      return unless @tv_navigation || tab || key

      focusables = [] of Id
      @prv_order.each do |i|
        focusables << @slot_ids[i] if @prv_senses[i].focusable?
      end
      return if focusables.empty?

      # TV navigation: focus must always sit somewhere — grab the first
      # focusable when nothing on screen holds it (startup, page
      # switch, the focused widget disappeared).
      if @tv_navigation && !focusables.includes?(focused)
        @focus.request(focusables.first)
      end

      if tab
        input.consume_key(KeyCode::Tab)
        index = focusables.index(focused) || -1
        step = input.modifiers.shift ? -1 : 1
        @focus.request(focusables[(index + step) % focusables.size])
        return
      end

      return unless key && focused && (fi = @slot_of[focused]?) &&
                    @prv_stamp[fi] == @geo_gen - 1 &&
                    (from_rect = @prv_rects[fi])

      from = from_rect.center
      horizontal = dir.x != 0.0
      best : Id? = nil
      best_distance = Float64::INFINITY
      focusables.each do |id|
        next if id == focused
        delta = @prv_rects[@slot_of[id].not_nil!].center - from
        in_dir = delta.x * dir.x + delta.y * dir.y
        next unless in_dir > 0.0
        if horizontal
          next unless delta.x.abs >= delta.y.abs
        else
          next unless delta.y.abs >= delta.x.abs
        end
        if in_dir < best_distance
          best_distance = in_dir
          best = id
        end
      end

      if best_id = best
        input.consume_key(key.not_nil!)
        @focus.request(best_id)
      end
    end


    # Topmost widget containing `pos` whose sense satisfies the filter.
    # Layer z wins first (see `layer.cr`: paint order and hit-test
    # priority follow z — a popup on layer 99 always beats the panel
    # under it, even though the popup registers earlier in the frame);
    # within the same z the last registration (paint order) is on top.
    # Hit-tests resolve against the previous frame's geometry.
    # The topmost registered widget (any sense) at `pos`, against the
    # previous frame's geometry.
    def widget_at(pos : Pos2?) : Id?
      topmost_at(pos) { |_sense| true }
    end

    # EVERY registered widget (any sense) containing `pos`, against the
    # previous frame's geometry — outermost first (rect area descending).
    # The inspector's pick menu offers all of them so a composite widget
    # (Markdown and the RichLabels it is built from) is inspectable down
    # to its parts; `#widget_at` alone would always answer the root,
    # which interacts last and covers the whole body.
    def widgets_at(pos : Pos2?) : Array(Id)
      return [] of Id unless pos
      hits = [] of {Id, Float64}
      @prv_order.each do |i|
        rect = @prv_rects[i]
        next unless rect.contains?(pos)
        clip = @prv_clips[i]
        next if clip && !clip.contains?(pos)
        layer = @prv_layers[i]
        next if @modal_open && !layer.order.foreground?
        hits << {@slot_ids[i], rect.width * rect.height}
      end
      hits.sort_by! { |_, area| -area }
      hits.map(&.[0])
    end

    # Every widget whose VISIBLE rect (own rect ∩ clip) intersects the
    # region — `widgets_at`'s area twin for the review inspector's
    # selection: the same clip / layer / modal gates, the same
    # largest-first order. Returns id + the widget's own rect (the
    # review context lists the full geometry, not the clipped sliver).
    # `modal_gate: false` — for the caller that raised the modal
    # itself (the review inspector's selection scrim): on its mouse-up
    # frame @modal_open is still set and would filter every app widget.
    def widgets_in(region : Rect, modal_gate : Bool = true) : Array({Id, Rect})
      hits = [] of {Id, Rect, Float64}
      @prv_order.each do |i|
        rect = @prv_rects[i]
        next unless rect.intersects?(region)
        visible = (clip = @prv_clips[i]) ? rect.intersect(clip) : rect
        next unless visible.intersects?(region)
        layer = @prv_layers[i]
        next if modal_gate && @modal_open && !layer.order.foreground?
        area = visible.width * visible.height
        next unless area > 0.0
        hits << {@slot_ids[i], rect, area}
      end
      hits.sort_by! { |_, _, area| -area }
      hits.map { |id, rect, _| {id, rect} }
    end

    # --- long-press (see the field comment above) ----------------------

    # True on the frame the long-press timeout fired (one-frame flag —
    # the synthetic secondary press for context menus).
    def long_press_fired? : Bool
      @long_press_fired
    end

    # Where the long-press fired (the held pointer position).
    def long_press_pos : Pos2?
      @long_press_pos
    end

    # The current press came from a finger (see @press_touch): touch
    # slop and touch gesture semantics apply to this gesture.
    def press_touch? : Bool
      @press_touch
    end

    # The current gesture IS a completed long-press with the pointer
    # still held (press state lives until release): text fields let
    # movement now EXTEND the selection instead of scrolling.
    def long_press_active? : Bool
      !@press_pos.nil? && @long_press_done
    end

    # A press is still within the long-press window (pending): the
    # frame loop keeps frames coming so the timeout can fire without
    # any further input (touch holds generate no events).
    def long_press_armed? : Bool
      !@press_pos.nil? && !@long_press_done
    end

    # --- canvas drag-to-scroll (see the field comment above) ----------
    # True while the drag-to-scroll gesture is owned by scroll area
    # `id` (finger/mouse down on its empty canvas).
    def canvas_drag_active?(id : Id) : Bool
      @canvas_drag_owner == id
    end

    # This frame's pointer delta of the canvas drag owned by scroll
    # area `id` (zero for everyone else / while still).
    def canvas_drag_delta(id : Id) : Vec2
      @canvas_drag_owner == id ? @canvas_drag_delta : Vec2.zero
    end

    # The top-most scroll viewport (previous frame's registration)
    # containing `pos` — same arbitration as the wheel delta owner
    # (highest layer z wins; on a tie the last registered, i.e. the
    # inner-most viewport painted last).
    # The top-most sink containing `pos`. `require_v`/`require_h`:
    # skip sinks that cannot scroll the axis the wheel intends this
    # frame (both false — plain hit-test, e.g. the canvas-drag latch).
    private def topmost_scroll_at(pos : Pos2, require_v : Bool = false,
                                  require_h : Bool = false) : Id?
      hit : Id? = nil
      hit_z = 0
      @prev_scroll_rects.each do |id, sink|
        next unless sink.rect.contains?(pos)
        if @modal_open
          next unless sink.layer.order.foreground?
        end
        next if require_v && !sink.can_v
        next if require_h && !sink.can_h
        if hit.nil? || sink.layer.z >= hit_z
          hit = id
          hit_z = sink.layer.z
        end
      end
      hit
    end

    private def topmost_at(pos : Pos2?, &sense_filter : Sense -> Bool) : Id?
      return nil unless pos
      hit = nil
      hit_z = 0
      @prv_order.each do |i|
        rect = hit_rect(@prv_rects[i], @prv_senses[i])
        next unless rect.contains?(pos)
        next unless sense_filter.call(@prv_senses[i])
        clip = @prv_clips[i]
        next if clip && !clip.contains?(pos)
        layer = @prv_layers[i]
        if @modal_open
          next unless layer.order.foreground?
        end
        if hit.nil? || layer.z >= hit_z
          hit = @slot_ids[i]
          hit_z = layer.z
        end
      end
      hit
    end

    private def rect_contains?(id : Id, pos : Pos2?) : Bool
      return false unless pos
      if (i = @slot_of[id]?)
        # Previous frame's geometry wins (like the hash model's
        # `prev || current`); stamps decide which is valid.
        if @prv_stamp[i] == @geo_gen - 1
          rect = hit_rect(@prv_rects[i], @prv_senses[i])
          clip = @prv_clips[i]
        elsif @cur_stamp[i] == @geo_gen
          rect = hit_rect(@cur_rects[i], @cur_senses[i])
          clip = @cur_clips[i]
        else
          return false
        end
        return false unless rect.contains?(pos)
        return !clip || clip.contains?(pos)
      end
      false
    end
  end
end
