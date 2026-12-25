# Port of egui_upstream/crates/egui/src/data/input.rs + input_state.rs.
#
# `RawInput` is what a backend feeds into `Context#begin_frame`
# (events collected since the previous frame + viewport geometry).
# `InputState` is the derived, widget-facing view built from it.

module Egui
  enum PointerButton
    Primary
    Secondary
    Middle
    # X1/X2 — the side buttons ("back"/"forward") on many mice. X1 is
    # intercepted by pages (Egui::Page standalone, Egui::Router in
    # routed apps) as navigation-back and X2 as forward — the browser
    # hardware gesture pair.
    Extra1
    Extra2
  end

  # Keyboard codes — values match `sapp_keycode` exactly (USB HID:
  # letters 65..90, digits 48..57, function keys from 256) so the
  # backend passes them through untranslated.
  enum KeyCode
    Space      =  32
    Zero       =  48
    One        =  49
    Two        =  50
    Three      =  51
    Four       =  52
    Five       =  53
    Six        =  54
    Seven      =  55
    Eight      =  56
    Nine       =  57
    Comma      =  44 # SAPP_KEYCODE_COMMA (Win11-style "Ctrl+," bindings)
    Minus      =  45 # SAPP_KEYCODE_MINUS (font zoom "Ctrl+-" bindings)
    Equal      =  61 # SAPP_KEYCODE_EQUAL (its "Ctrl+=" zoom-in twin)
    A          =  65
    B          =  66
    C          =  67
    D          =  68
    E          =  69
    F          =  70
    G          =  71
    H          =  72
    I          =  73
    J          =  74
    K          =  75
    L          =  76
    M          =  77
    N          =  78
    O          =  79
    P          =  80
    Q          =  81
    R          =  82
    S          =  83
    T          =  84
    U          =  85
    V          =  86
    W          =  87
    X          =  88
    Y          =  89
    Z          =  90
    Escape     = 256
    Enter      = 257
    Tab        = 258
    Backspace  = 259
    Insert     = 260
    Delete     = 261
    Right      = 262
    Left       = 263
    Down       = 264
    Up         = 265
    PageUp     = 266
    PageDown   = 267
    Home       = 268
    End        = 269
    F1         = 290
    F2         = 291
    F3         = 292
    F4         = 293
    F5         = 294
    F6         = 295
    F7         = 296
    F8         = 297
    F9         = 298
    F10        = 299
    F11        = 300
    F12        = 301
    # Modifier keys (sokol 340..347). Forwarding them as real
    # key_pressed/key_released events is what lets InputState.modifiers
    # track a BARE held modifier — before, the state only refreshed on
    # the next non-modifier key event, so "hold Ctrl, hover, click"
    # (go-to-definition links) never saw Ctrl down at all.
    LeftShift    = 340
    LeftControl  = 341
    LeftAlt      = 342
    LeftSuper    = 343
    RightShift   = 344
    RightControl = 345
    RightAlt     = 346
    RightSuper   = 347

    def digit? : Bool
      value >= 48 && value <= 57
    end
  end

  # egui `Modifiers` — keyboard modifier state for an event/frame.
  struct Modifiers
    getter ctrl : Bool
    getter shift : Bool
    getter alt : Bool
    getter super_key : Bool

    def initialize(@ctrl = false, @shift = false, @alt = false,
                   @super_key = false)
    end

    # From the sapp modifier bitmask (SHIFT=0x1 CTRL=0x2 ALT=0x4 SUPER=0x8).
    def self.from_mask(mask : UInt32) : Modifiers
      Modifiers.new(
        ctrl: mask & 0x2 > 0,
        shift: mask & 0x1 > 0,
        alt: mask & 0x4 > 0,
        super_key: mask & 0x8 > 0)
    end

    # The shortcut modifier (upstream `Modifiers::command`): Ctrl on
    # Windows/Linux, Cmd (sokol SUPER) on macOS. Both are accepted
    # everywhere so copy/paste fire under either hand — checking
    # `ctrl` alone silently drops every Cmd+C on a Mac.
    def command? : Bool
      @ctrl || @super_key
    end
  end

  struct Event
    enum Type
      PointerMoved
      PointerButtonPressed
      PointerButtonReleased
      Scroll
      WindowResized
      KeyPressed
      KeyReleased
      TextInput
      DroppedFiles
      Zoom
    end

    getter type : Type
    getter pos : Pos2?
    getter button : PointerButton
    getter scroll : Vec2
    getter key : KeyCode
    getter text : String
    getter modifiers : Modifiers
    # Absolute paths of the files dropped onto the window this frame
    # (Type::DroppedFiles only).
    getter paths : Array(String)
    # Multiplicative zoom factor (Type::Zoom only): > 1 zooms in, < 1
    # out. Emitted by the touch backends' pinch mapping.
    getter zoom : Float64
    # True when the pointer event came from a FINGER (the touch shims
    # mark their synthesized MOUSE_* events; see the backend). Lets the
    # gesture layer apply touch semantics — bigger tap slop,
    # drag-to-scroll in text fields — without touching the mouse path.
    getter? from_touch : Bool
    # True when a SCROLL event carries precise (trackpad) pixel deltas:
    # a continuous stream the OS runs its own momentum on. Scroll sinks
    # apply such deltas directly — no kinetic extrapolation between
    # events (see KineticScroller#direct).
    getter? scroll_precise : Bool
    # Scroll-stream phase flags (macOS trackpad, the sokol modifier
    # bits): a precise delta belongs to the finger GESTURE (the fingers
    # are ON the glass — NSEvent.phase != 0), to the OS MOMENTUM tail
    # (fingers already lifted, deltas keep streaming ~1 s), or carries
    # the terminal ENDED/CANCELLED bit (the lift-off event itself).
    # Together they let a gesture widget hold its state through pauses
    # (a resting finger emits NO events) and release exactly on lift.
    getter? scroll_gesture : Bool
    getter? scroll_momentum : Bool
    getter? scroll_end : Bool
    # The FIRST gesture event of a new touch (NSEvent Began): a fresh
    # finger contact — it cancels any OS momentum in flight. Gesture
    # widgets use it to restart a consumed gesture (see NavGesture).
    getter? scroll_began : Bool
    # True when this RELEASE is a multitouch takeover, not the user
    # lifting the finger (the touch shims mark the synthesized MOUSE_UP
    # of a second finger landing — the pinch takes the gesture over;
    # see src/c_extensions/sokol_shim.c SH_MOD_TOUCH_CANCEL). The interaction
    # layer ends the drag without the release commit: no swipe flick
    # rides the finger's velocity, no click fires.
    getter? cancelled : Bool

    def initialize(@type : Type, @pos : Pos2? = nil,
                   @button : PointerButton = :primary,
                   @scroll : Vec2 = Vec2.zero,
                   @key : KeyCode = :escape,
                   @text : String = "",
                   @modifiers : Modifiers = Modifiers.new,
                   @paths : Array(String) = [] of String,
                   @zoom : Float64 = 1.0,
                   @from_touch : Bool = false,
                   @scroll_precise : Bool = false,
                   @scroll_gesture : Bool = false,
                   @scroll_momentum : Bool = false,
                   @scroll_end : Bool = false,
                   @scroll_began : Bool = false,
                   @cancelled : Bool = false)
    end

    def self.pointer_moved(pos : Pos2, from_touch : Bool = false) : Event
      new(:pointer_moved, pos: pos, from_touch: from_touch)
    end

    def self.pointer_pressed(pos : Pos2, button : PointerButton = :primary,
                             from_touch : Bool = false) : Event
      new(:pointer_button_pressed, pos: pos, button: button,
        from_touch: from_touch)
    end

    def self.pointer_released(pos : Pos2, button : PointerButton = :primary,
                              from_touch : Bool = false,
                              cancelled : Bool = false) : Event
      new(:pointer_button_released, pos: pos, button: button,
        from_touch: from_touch, cancelled: cancelled)
    end

    def self.scroll(delta : Vec2, precise : Bool = false,
                    gesture : Bool = false, momentum : Bool = false,
                    ended : Bool = false, began : Bool = false) : Event
      new(:scroll, scroll: delta, scroll_precise: precise,
        scroll_gesture: gesture, scroll_momentum: momentum,
        scroll_end: ended, scroll_began: began)
    end

    def self.key_pressed(key : KeyCode,
                         modifiers : Modifiers = Modifiers.new) : Event
      new(:key_pressed, key: key, modifiers: modifiers)
    end

    def self.key_released(key : KeyCode,
                          modifiers : Modifiers = Modifiers.new) : Event
      new(:key_released, key: key, modifiers: modifiers)
    end

    def self.text_input(text : String) : Event
      new(:text_input, text: text)
    end

    def self.dropped_files(paths : Array(String)) : Event
      new(:dropped_files, paths: paths)
    end

    # A pinch-zoom gesture step: `factor` is multiplicative (> 1 zooms
    # in), `pos` the gesture's focal point (the two-finger centroid) in
    # points.
    def self.zoom(factor : Float64, pos : Pos2? = nil) : Event
      new(:zoom, pos: pos, zoom: factor)
    end
  end

  class RawInput
    property events : Array(Event)
    property screen_rect : Rect
    property time : Float64
    # Safe-area insets reported by the platform detector (backend
    # shims: UIKit on iOS, WindowInsets via JNI on Android; nil on
    # desktops — the no-op). When present, `Context#begin_frame`
    # applies them (overriding a manual `Context#safe_area=`).
    property safe_area : SafeArea?
    # OS font scale (Dynamic Type / Configuration.fontScale; nil on
    # desktops — the no-op shim). When present, `Context#begin_frame`
    # applies it (overriding a manual `Context#font_scale=`).
    property font_scale : Float64?
    # OS reduced-motion flag (iOS Reduce Motion, Android
    # animator_duration_scale == 0; nil on desktops). Same override
    # semantics as `font_scale`.
    property reduced_motion : Bool?
    # On-screen keyboard overlap with the screen, in points (0 = hidden) —
    # the mobile backend probes (IME insets via JNI on Android, UIKeyboard
    # notifications on iOS); nil on desktops — the no-op shim. When
    # present, `Context#begin_frame` applies it (overriding a manual
    # `Context#keyboard_height=`).
    property keyboard_height : Float64?
    # System gesture navigation (Android: WindowInsets system-gestures
    # side insets > 0 — the OS back/forward gesture owns the screen
    # edges; nil on desktops/iOS — the no-op probe). When present,
    # `Context#begin_frame` applies it (overriding a manual
    # `Context#system_gesture_nav=`) and the Router keeps its touch
    # edge-pan off.
    property system_gesture_nav : Bool?

    def initialize(@screen_rect : Rect = Rect.zero,
                   @events : Array(Event) = [] of Event,
                   @time : Float64 = 0.0,
                   @safe_area : SafeArea? = nil,
                   @font_scale : Float64? = nil,
                   @reduced_motion : Bool? = nil,
                   @keyboard_height : Float64? = nil,
                   @system_gesture_nav : Bool? = nil)
    end
  end

  class InputState
    getter screen_rect : Rect
    getter pointer_pos : Pos2?
    getter pointer_delta : Vec2
    getter pointer_velocity : Vec2
    getter? pointer_down : Bool
    getter? pointer_pressed : Bool
    getter? pointer_released : Bool
    # Secondary (right) button: a press this frame and where it landed —
    # enough to open context menus on press without plumbing the full
    # per-button pointer state.
    getter? secondary_pressed : Bool
    getter secondary_pos : Pos2?
    # Secondary (right) button held state — the Paint-canvas idiom of
    # drawing with the background color needs drag + release, not just
    # the press event (which is all #secondary_pressed? carries).
    getter? secondary_down : Bool
    getter? secondary_released : Bool
    # X1 ("back") side button: a press this frame — enough for page
    # navigation, which fires on the press and holds no drag state.
    getter? extra1_pressed : Bool
    # X2 ("forward") side button: same shape — a press this frame.
    getter? extra2_pressed : Bool
    getter scroll : Vec2
    getter time : Float64
    getter dt : Float64
    # Keyboard: currently-held keys, this frame's press/release sets,
    # keys already eaten by a widget (`consume_key`), concatenated text
    # input, and the last-seen modifier state (egui InputState).
    getter keys_down : Set(KeyCode)
    getter keys_pressed : Set(KeyCode)
    getter keys_released : Set(KeyCode)
    getter consumed_keys : Set(KeyCode)
    # Press multiplicity per frame: the Android IME bridge can deliver
    # several backspaces in ONE frame (a composing-span rewrite is
    # "delete N, commit new text"); the Set above collapses those to a
    # single press. Consumers that need the count use consume_key_count.
    getter key_press_counts : Hash(KeyCode, Int32)
    getter text : String
    getter modifiers : Modifiers
    # Files dropped onto the window this frame (empty on every other).
    getter dropped_files : Array(String)
    # Pinch-zoom this frame: the product of all Event.zoom factors
    # (1.0 when none), with the gesture's focal point in `zoom_pos`
    # (nil when the backend didn't report one).
    getter zoom_delta : Float64
    getter zoom_pos : Pos2?
    # True when the most recent pointer event came from a finger (see
    # Event#from_touch). Latched from the previous frame when no pointer
    # events arrive, so it stays stable through a drag; a real mouse
    # move/press clears it. Hybrid touch+mouse devices thus switch modes
    # on whichever was touched last. On a touch-first platform (Android /
    # iOS — no mouse events will ever arrive) it STARTS true, so the
    # per-frame touch-semantics decisions (text selection vs
    # drag-to-scroll) hold from the very first frame, not only after
    # the first finger event.
    getter? touch_pointer : Bool

    # True when this frame's pointer release was a MULTITOUCH TAKEOVER
    # (a second finger landed; the touch shim released the pointer — see
    # Event#cancelled). The interaction layer skips the release
    # classification: the drag ends with no drag_stopped (no swipe
    # commit) and no click. A pinch starting over a pager must not page.
    getter? pointer_cancelled : Bool

    # Touch-first platform (the Android/iOS backends): the initial
    # touch_pointer seed — see the getter above.
    TOUCH_FIRST = {{ flag?(:android) || flag?(:ios) }}
    # True when this frame's wheel deltas are PRECISE (macOS trackpad /
    # touchpad pixel deltas — Event#scroll_precise?): a continuous
    # stream carrying the full motion, OS momentum included. Scroll
    # sinks apply such deltas directly and must not extrapolate between
    # them (KineticScroller#direct vs #input/#glide).
    getter? scroll_precise : Bool
    # Scroll-stream phase flags this frame (any SCROLL event carried the
    # bit — see Event#scroll_gesture?): gesture = fingers on the glass,
    # momentum = the OS tail after lift-off, end = the lift-off event.
    getter? scroll_gesture : Bool
    getter? scroll_momentum : Bool
    getter? scroll_end : Bool
    # The first gesture event of a NEW touch arrived this frame (see
    # Event#scroll_began?) — a fresh finger contact.
    getter? scroll_began : Bool
    # The frame's wheel sum from MOMENTUM-phase events ONLY (the
    # lift-off cluster merges the last finger delta + marker + first
    # tail delta into one input.scroll sum; the release path needs the
    # tail's part alone to latch its glide — see
    # KineticScroller#momentum_release).
    getter momentum_scroll : Vec2
    # The idle counter: seconds elapsed since the last USER activity —
    # pointer move/press/release, key, wheel, pinch, text input (in
    # EITHER direction: a release counts, so does a key-up). Framework
    # STATE, carried across frames on prev like the pointer state; any
    # activity resets it to 0, idle frames grow it by dt. The video
    # player's chrome auto-hide reads this: overlay off after N idle
    # seconds, back on the next mouse move.
    getter seconds_since_activity : Float64

    def initialize(@screen_rect : Rect, @pointer_pos : Pos2?, @pointer_down : Bool,
                   @pointer_pressed : Bool, @pointer_released : Bool, @scroll : Vec2,
                   @time : Float64, @dt : Float64,
                   @pointer_delta : Vec2 = Vec2.zero,
                   @pointer_velocity : Vec2 = Vec2.zero,
                   @keys_down : Set(KeyCode) = Set(KeyCode).new,
                   @keys_pressed : Set(KeyCode) = Set(KeyCode).new,
                   @keys_released : Set(KeyCode) = Set(KeyCode).new,
                   @key_press_counts : Hash(KeyCode, Int32) = Hash(KeyCode, Int32).new,
                   @text : String = "",
                   @modifiers : Modifiers = Modifiers.new,
                   @secondary_pressed : Bool = false,
                   @secondary_pos : Pos2? = nil,
                   @secondary_down : Bool = false,
                   @secondary_released : Bool = false,
                   @extra1_pressed : Bool = false,
                   @extra2_pressed : Bool = false,
                   @dropped_files : Array(String) = [] of String,
                   @zoom_delta : Float64 = 1.0,
                   @zoom_pos : Pos2? = nil,
                   @touch_pointer : Bool = TOUCH_FIRST,
                   @pointer_cancelled : Bool = false,
                   @seconds_since_activity : Float64 = 0.0,
                   @scroll_precise : Bool = false,
                   @scroll_gesture : Bool = false,
                   @scroll_momentum : Bool = false,
                   @scroll_end : Bool = false,
                   @scroll_began : Bool = false,
                   @momentum_scroll : Vec2 = Vec2.zero)
      @consumed_keys = Set(KeyCode).new
    end

    def key_pressed?(key : KeyCode) : Bool
      @keys_pressed.includes?(key) && !@consumed_keys.includes?(key)
    end

    def key_down?(key : KeyCode) : Bool
      @keys_down.includes?(key)
    end

    def key_released?(key : KeyCode) : Bool
      @keys_released.includes?(key)
    end

    # egui `InputState::consume_key`: a widget claims a pressed key;
    # subsequent widgets (and navigation) no longer see it.
    def consume_key(key : KeyCode) : Bool
      return false unless key_pressed?(key)
      @consumed_keys.add(key)
      true
    end

    # Like #consume_key but returns HOW MANY times the key was pressed
    # this frame (0 = not pressed). The Android IME bridge collapses a
    # composing-span rewrite into "N backspaces + new text" within a
    # single frame — the plain Set can't tell N presses from one.
    def consume_key_count(key : KeyCode) : Int32
      return 0 unless key_pressed?(key)
      @consumed_keys.add(key)
      @key_press_counts[key]? || 1
    end

    def any_modifier_down? : Bool
      @modifiers.ctrl || @modifiers.shift || @modifiers.alt || @modifiers.super_key
    end

    # Text-input filter (upstream `filters_out_shortcuts`): only real
    # shortcut modifiers — Ctrl / Cmd — drop typed characters. Shift is
    # how capitals are typed and must pass through (Shift held while
    # the letter arrives must NOT eat it), and Ctrl+Alt together is
    # Windows' AltGr, which also produces real characters.
    def shortcut_modifiers_down? : Bool
      (@modifiers.ctrl && !@modifiers.alt) || @modifiers.super_key
    end

    # egui `InputState::aim_radius` — how coarse the pointer aims (in
    # points); sliders pass ± this around the pointer position to
    # smart_aim. Upstream uses the physical pixel size; we use 2 points.
    def aim_radius : Float64
      2.0
    end

    # Derive this frame's input from RawInput **carried over the previous
    # frame's InputState** (upstream `PointerState` persistence): pointer
    # position and button state survive frames without move/press events.
    # Without this, hover/active flicker on eventless frames.
    #
    # m2-gc: с постоянным экземпляром (Context держит один InputState
    # навсегда) сборка идёт НА МЕСТЕ — коллекции (keys_down / pressed /
    # released / counts / dropped_files / consumed) переиспользуются с
    # capacity до high-water, сам объект не пересоздаётся. Скаляры prev
    # — это собственные поля объекта: читаем их в локали ДО перезаписи.
    def self.build(raw : RawInput, prev : InputState?, prev_time : Float64?) : InputState
      state = prev || InputState.new(Rect.zero, nil, false, false, false,
        Vec2.zero, 0.0, 0.0)
      state.rebuild!(raw, prev_time)
      state
    end

    def rebuild!(raw : RawInput, prev_time : Float64?) : Nil
      pos = @pointer_pos
      down = @pointer_down
      pressed = false
      released = false
      scroll = Vec2.zero

      # keys_down — носимое состояние, живёт в объекте: не очищается,
      # события мутируют его на месте (то, ради чего build делал dup).
      keys_pressed = @keys_pressed
      keys_pressed.clear
      keys_released = @keys_released
      keys_released.clear
      key_press_counts = @key_press_counts
      key_press_counts.clear
      text = ""
      modifiers = @modifiers
      secondary_pressed = false
      secondary_pos : Pos2? = nil
      secondary_down = @secondary_down
      secondary_released = false
      extra1_pressed = false
      extra2_pressed = false
      dropped_files = @dropped_files
      dropped_files.clear
      zoom_delta = 1.0
      zoom_pos : Pos2? = nil
      touch_pointer = @touch_pointer
      pointer_cancelled = false
      scroll_precise = false
      scroll_gesture = false
      scroll_momentum = false
      scroll_end = false
      scroll_began = false
      momentum_scroll = Vec2.zero
      moved = false

      raw.events.each do |e|
        case e.type
        in .pointer_moved?
          pos = e.pos unless e.pos.nil?
          touch_pointer = e.from_touch?
          moved = true
        in .pointer_button_pressed?
          touch_pointer = e.from_touch?
          if e.button.primary?
            down = true
            pressed = true
            pos = e.pos unless e.pos.nil?
          elsif e.button.secondary?
            secondary_pressed = true
            secondary_down = true
            secondary_pos = e.pos
          elsif e.button.extra1?
            extra1_pressed = true
          elsif e.button.extra2?
            extra2_pressed = true
          end
        in .pointer_button_released?
          touch_pointer = e.from_touch?
          if e.button.primary?
            down = false
            released = true
            pos = e.pos unless e.pos.nil?
            pointer_cancelled ||= e.cancelled?
          elsif e.button.secondary?
            secondary_down = false
            secondary_released = true
          end
        in .scroll?
          scroll = scroll + e.scroll
          scroll_precise ||= e.scroll_precise?
          scroll_gesture ||= e.scroll_gesture?
          scroll_momentum ||= e.scroll_momentum?
          scroll_end ||= e.scroll_end?
          scroll_began ||= e.scroll_began?
          momentum_scroll = momentum_scroll + e.scroll if e.scroll_momentum?
        in .window_resized?
          # handled via screen_rect
        in .key_pressed?
          modifiers = e.modifiers
          keys_pressed.add(e.key)
          key_press_counts[e.key] = (key_press_counts[e.key]? || 0) + 1
          @keys_down.add(e.key)
        in .key_released?
          modifiers = e.modifiers
          keys_released.add(e.key)
          @keys_down.delete(e.key)
        in .text_input?
          text += e.text
        in .dropped_files?
          dropped_files.concat(e.paths)
        in .zoom?
          zoom_delta *= e.zoom
          zoom_pos = e.pos unless e.pos.nil?
        end
      end

      # Per-frame motion delta and smoothed velocity (egui PointerState:
      # drag deltas, kinetic scrolling, momentum all read these).
      dt = prev_time ? (raw.time - prev_time).clamp(0.0, 1.0) : 0.016
      prev_pos = @pointer_pos
      delta = (pos && prev_pos) ? pos.not_nil! - prev_pos : Vec2.zero
      velocity = Vec2.zero
      if dt > 0.0
        v_inst = delta / dt
        velocity = @pointer_velocity * 0.8 + v_inst * 0.2
        # A press starts a NEW gesture: the EMA must not carry the
        # previous one's fling across the press. A tap released soon
        # after a swipe inherited the swipe's still-decaying velocity
        # (0.8/frame keeps it above a flick threshold for ~6 frames)
        # and released AS a flick. The new gesture starts at rest.
        velocity = Vec2.zero if pressed
      end

      # The idle counter: any user activity resets to 0, idle frames
      # grow by dt (see the #seconds_since_activity getter). Neither
      # window resize nor file drops count — those are not chrome-
      # revealing gestures. A POINTER_MOVED EVENT is the activity
      # signal — not the pos-vs-prev delta, which is zero for the very
      # first move of a session (no prev position yet).
      age = @seconds_since_activity
      active = moved || pressed || released ||
               secondary_pressed || secondary_released || extra1_pressed ||
               extra2_pressed ||
               scroll != Vec2.zero || !keys_pressed.empty? ||
               !keys_released.empty? || !text.empty? || zoom_delta != 1.0
      seconds_since_activity = active ? 0.0 : age + dt

      @screen_rect = raw.screen_rect
      @pointer_pos = pos
      @pointer_down = down
      @pointer_pressed = pressed
      @pointer_released = released
      @scroll = scroll
      @time = raw.time
      @dt = dt
      @pointer_delta = delta
      @pointer_velocity = velocity
      @key_press_counts = key_press_counts
      @text = text
      @modifiers = modifiers
      @secondary_pressed = secondary_pressed
      @secondary_pos = secondary_pos
      @secondary_down = secondary_down
      @secondary_released = secondary_released
      @extra1_pressed = extra1_pressed
      @extra2_pressed = extra2_pressed
      @dropped_files = dropped_files
      @zoom_delta = zoom_delta
      @zoom_pos = zoom_pos
      @touch_pointer = touch_pointer
      @pointer_cancelled = pointer_cancelled
      @seconds_since_activity = seconds_since_activity
      @scroll_precise = scroll_precise
      @scroll_gesture = scroll_gesture
      @scroll_momentum = scroll_momentum
      @scroll_end = scroll_end
      @scroll_began = scroll_began
      @momentum_scroll = momentum_scroll
      # Eaten by widgets last frame — new frame, fresh budget (build
      # раньше создавала Set заново).
      @consumed_keys.clear
    end
  end
end
