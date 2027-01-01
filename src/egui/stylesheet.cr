# CSS-like class styling for egui.cr (no upstream counterpart — the
# closest analogues upstream are `Style` + per-widget `WidgetStyle`).
#
# A `StyleSheet` is a global tree of style classes addressed by dotted
# paths ("sidebar.tab"), each holding a bag of style variables
# (`StyleVars` — a Hash subclass, mergeable per key) for the base state
# plus overlays for interaction states (`:hover`, `:selected`, …):
#
#   ctx.stylesheet.rule("sidebar.tab", StyleVars{
#     "padding"    => Egui::Vec2.new(12.0, 6.0),
#     "text_color" => Egui::Color32.rgb(235, 235, 235),
#   })
#   ctx.stylesheet.rule("sidebar.tab:selected", StyleVars{
#     "background" => Egui::Color32.rgb(0, 122, 204),
#   })
#
# Resolution (`#resolve`) works in two layers, like the CSS cascade:
# first every matching class rule root→leaf (classes are *defaults*,
# more specific classes win), then every matching state rule root→leaf
# on top — a state always overrides any class value, and within the
# state layer the leaf (`sidebar.tab:hover`) beats the ancestor
# (`sidebar:hover`). Merged bags are cached and shared across frames —
# nothing is rebuilt per frame; defining or tweaking a rule drops the
# cache.
#
# Media conditions (CSS `@media (min-width: 600px)`): rules declared
# with a `media:` condition live in a parallel list evaluated against
# the viewport width (`#viewport_width=`, set from `screen_rect` by
# `Context#begin_frame`) — or the forced `#forced_media=` pair when
# the debug «Режим оформления» override is on. Matching media rules
# merge BETWEEN the class and state layers — a media rule beats the
# class defaults, but a pseudo-class rule still beats a media class
# rule (CSS: media queries gate rules, they don't add specificity).
# `px` = logical point.
#
# Style scopes (`Ui#with_style_scope`) chain a widget's base class with
# a scoped path — a Button inside scope "sidebar" reads BOTH "button"
# and "sidebar.button" through `#resolve_chain` (class layers first,
# state layers on top, so `button:hover` still beats
# `sidebar.button`). See `Widget#class_paths` for how the chain is
# derived.
#
# Introspection: `#classes` / `#selectors` list what is defined, and
# `#dump(io)` (or `puts ctx.stylesheet`) prints the whole tree with
# every key per class/state — for logs or a runtime style editor.
#
# The sheet lives on the `Theme` (`Theme#sheet`, so `ctx.theme = …`
# swaps class styles together with the palette); the complete default
# theme — palette AND element class rules — is defined in
# `default_theme.cr` (`DefaultTheme`).

module Egui
  # The closed vocabulary of stylable values (keeps `StyleVars` a plain
  # mergeable hash while still type-safe at the getter level).
  alias StyleValue = Color32 | Float64 | Int32 | Bool | String | StyleLength | Gradient | CornerRadii | CssTransform | TransformOrigin

  # A length with a unit (CSS-like responsive sizing): `50%`, `10vw`,
  # `4vmin`, `1.5rem`. A plain `Float64` in a `StyleVars` bag stays a
  # point value (`px`), so pre-unit themes keep working untouched.
  #
  # Resolution (`#resolve`) happens against the widget's containing
  # `Ui` — immediate mode needs no widget tree:
  #   %    — the Ui's `max_rect` side (minus one `item_spacing` on the
  #          flow axis of horizontal rows, so a pair of 50% widgets
  #          splits the row exactly); vertical percents resolve to nil
  #          in unbounded top-down regions (frames/scroll contents
  #          grow downward with content — there is no definite height
  #          to be a percent OF, the caller's fallback applies);
  #   vw/vh/vmin/vmax — the Context's `screen_rect`;
  #   rem  — the root `Style#font_size` (logical points).
  struct StyleLength
    getter value : Float64
    getter unit : Symbol

    def initialize(@value : Float64, @unit : Symbol)
    end

    # "50%" / "10vw" / "1.5rem" / "12px" / "2em" / "6.25ex" — nil when
    # the string is not a number with a known unit suffix. No suffix is
    # a suffix of another, so iteration order never matters. The bare
    # `env(top)` forms carry an implicit 1.0 multiplier. The unitless
    # zero is a valid length everywhere in CSS.
    UNITS = {"%" => :percent, "vmin" => :vmin, "vmax" => :vmax,
             "rem" => :rem, "em" => :em, "ex" => :ex, "ch" => :ch,
             "vw" => :vw, "vh" => :vh, "px" => :px,
             "in" => :in, "cm" => :cm, "mm" => :mm, "pt" => :pt,
             "pc" => :pc,
             "env(safe-area-inset-top)" => :safe_top,
             "env(safe-area-inset-right)" => :safe_right,
             "env(safe-area-inset-bottom)" => :safe_bottom,
             "env(safe-area-inset-left)" => :safe_left}

    def self.parse?(s : String) : StyleLength?
      # signed unitless zero: `+0` / `-0` are numbers (the CSS grammar)
      # and zero carries no unit — a valid length everywhere
      return new(0.0, :px) if s == "0" || s == "+0" || s == "-0"
      UNITS.each do |suffix, unit|
        next unless s.ends_with?(suffix)
        num_s = s[0...s.size - suffix.size]
        # `env(top)` alone = the full inset; `0.5env(top)` scales it.
        num = num_s.empty? ? 1.0 : num_s.to_f64?
        return num ? new(num, unit) : nil
      end
      nil
    end

    def resolve(ui : Ui, axis : Symbol = :x) : Float64?
      if @unit == :percent
        base = axis == :x ? percent_base_x(ui) : percent_base_y(ui)
        base ? @value / 100.0 * base : nil
      elsif @unit == :em || @unit == :ex || @unit == :ch
        # The font-relative units read the AMBIENT style (the CSS
        # computed `font-size` of the element resolving the length).
        resolve_font_relative(ui.style.font_size, ui)
      else
        resolve_ctx(ui.ctx, axis)
      end
    end

    # The font-relative units: `em` multiplies the given size, `ex`
    # reads the font stack's x-height (CSS `ex`). Shared by #resolve
    # (the Ui's own style) and #resolve_in/#resolve_ctx (the Context
    # default — the caller has no per-element style there).
    private def resolve_font_relative(size : Float64, ui : Ui? = nil,
                                      ctx : Context? = nil,
                                      fonts : Fonts? = nil) : Float64
      if @unit == :em
        @value * size
      elsif @unit == :ch
        # the `ch` advance measures the same stack `ex` does
        f = fonts || ui.try(&.fonts) || ctx.not_nil!.fonts
        @value * f.ch_width_at(size)
      elsif fonts
        @value * fonts.x_height_at(size)
      elsif ui
        @value * ui.fonts.x_height_at(size)
      else
        @value * ctx.not_nil!.fonts.x_height_at(size)
      end
    end

    # Resolve against an EXPLICIT font size (the CSS computed
    # font-size of the element the length belongs to): font-relative
    # units read it, everything else resolves as in #resolve. The
    # background-propagation path (canvas paint, before the element
    # boxes exist) rides it. `fonts` overrides the stack the `ex` unit
    # measures through — the element's own family stack (the caller's
    # Ui may still carry the PARENT's ambient family).
    def resolve_at(size : Float64, ui : Ui, fonts : Fonts? = nil) : Float64?
      if @unit == :em || @unit == :ex || @unit == :ch
        resolve_font_relative(size, ui, fonts: fonts)
      else
        resolve(ui, :x)
      end
    end

    # The same resolution against an EXPLICIT containing block (the
    # `position` offset keys: their `%` is a percent of the block, not
    # of the ambient Ui's region — see Ui#box_positioning). Every
    # non-percent unit resolves against the Context exactly as in
    # #resolve.
    def resolve_in(base : Rect, ctx : Context, axis : Symbol = :x) : Float64?
      if @unit == :percent
        @value / 100.0 * (axis == :x ? base.width : base.height)
      else
        resolve_ctx(ctx, axis)
      end
    end

    # The absolute-length spellings (`px`/`in`/`cm`/`mm`/`pt`/`pc`)
    # → px (the 96px/inch reference pixel), nil for every relative
    # unit — the `%`/viewport family has no meaning at parse sites
    # with no Ui/Context to resolve against (inline border widths).
    def absolute_px : Float64?
      case @unit
      when :px   then @value
      when :in   then @value * 96.0
      when :cm   then @value * 96.0 / 2.54
      when :mm   then @value * 96.0 / 25.4
      when :pt   then @value * 96.0 / 72.0
      when :pc   then @value * 96.0 / 6.0
      else            nil
      end
    end

    # Every Context-derived unit (`px`, `rem`, `em`/`ex` (the Context
    # default size — resolve(ui) reads the ambient style instead),
    # `vw`/`vh`/`vmin`/`vmax`, `env()` insets) — shared by #resolve and
    # #resolve_in.
    private def resolve_ctx(ctx : Context, axis : Symbol) : Float64?
      case @unit
      when :px, :in, :cm, :mm, :pt, :pc then absolute_px
      when :rem  then @value * ctx.style.font_size * ctx.font_scale
      when :em, :ex, :ch then resolve_font_relative(
        ctx.style.font_size * ctx.font_scale, ctx: ctx)
      when :vw   then @value / 100.0 * ctx.visible_screen.width
      when :vh   then @value / 100.0 * ctx.visible_screen.height
      when :vmin
        s = ctx.visible_screen.size
        @value / 100.0 * {s.x, s.y}.min
      when :vmax
        s = ctx.visible_screen.size
        @value / 100.0 * {s.x, s.y}.max
      when :safe_top    then @value * ctx.safe_area.top
      when :safe_right  then @value * ctx.safe_area.right
      when :safe_bottom then @value * ctx.safe_area.bottom
      when :safe_left   then @value * ctx.safe_area.left
      else nil
      end
    end

    def to_s(io : IO) : Nil
      # Whole numbers print without the trailing ".0" — the spelling
      # files are hand-written with ("50%", not "50.0%"). The bare
      # `env()` form round-trips as `1env(...)` — equivalent.
      io << (@value % 1 == 0 ? @value.to_i64.to_s : @value.to_s) << suffix
    end

    private def suffix : String
      case @unit
      when :percent     then "%"
      when :safe_top    then "env(safe-area-inset-top)"
      when :safe_right  then "env(safe-area-inset-right)"
      when :safe_bottom then "env(safe-area-inset-bottom)"
      when :safe_left   then "env(safe-area-inset-left)"
      else @unit.to_s
      end
    end

    # The horizontal containing-block width. In a horizontal row one
    # `item_spacing` is subtracted: two `50%` widgets then split the
    # row exactly (each (W−s)/2, the second's remaining space is the
    # same number — see plans/responsive-mobile.md Этап 1).
    private def percent_base_x(ui : Ui) : Float64
      base = ui.max_rect.width
      base -= ui.style.spacing.item_spacing.x if ui.layout.horizontal?
      {base, 0.0}.max
    end

    # The vertical base — nil in unbounded regions (a definite height
    # is what a percent needs to be a percent OF). Frames and scroll
    # contents hand out ~1e6-high inner rects; 1e5 separates them from
    # any real panel/viewport height.
    private def percent_base_y(ui : Ui) : Float64?
      h = ui.max_rect.height
      h < 1e5 ? h : nil
    end
  end

  # CSS box model for paddings/margins/any four-sided spacing: every
  # side is its own key (`padding.top/left/right/bottom`), with the
  # scalar shorthand (`padding` → all sides) as fallback per side.
  # Border widths use the same scheme (`stroke_width.<side>` — see
  # `StyleVars#stroke_sides?`).
  struct StyleBox
    getter top : Float64
    getter right : Float64
    getter bottom : Float64
    getter left : Float64

    def initialize(@top = 0.0, @right = 0.0, @bottom = 0.0, @left = 0.0)
    end

    def vertical : Float64
      top + bottom
    end

    def horizontal : Float64
      left + right
    end

    def to_s(io : IO) : Nil
      io << "(" << top << ", " << right << ", " << bottom << ", " << left << ")"
    end
  end

  # A resolved CSS `box-shadow`: `color` plus geometry. Built from flat
  # `shadow.*` style keys by `StyleVars#shadow?` (see there).
  struct BoxShadowSpec
    getter color : Color32
    getter blur : Float64
    getter spread : Float64
    getter offset : Vec2
    getter? inset : Bool

    def initialize(@color : Color32, @blur : Float64 = 0.0,
                   @spread : Float64 = 0.0, @offset : Vec2 = Vec2.new(0.0, 0.0),
                   @inset : Bool = false)
    end
  end

  # A stylable property declaration: the `StyleVars` key a widget
  # actually reads, plus how to edit it. Widgets declare their own
  # lists (`Widget#style_properties`) — the inspector is generic and
  # builds its editors purely from these declarations.
  struct StyleProp
    getter key : String
    # :color | :number | :box | :bool | :string | :weight | :enum |
    # :gradient — picks the inspector editor (:enum renders a SelectBox
    # over #options, "не в списке" values still display; :gradient is a
    # free-text editor parsed by `Gradient.parse?`).
    getter kind : Symbol
    getter label : String
    # True when the key also makes sense as a `:hover`/`:active` state
    # overlay (button fills, bevels, shadows) — the inspector then
    # offers the base/hover/active switch for it.
    getter? states : Bool
    # The widget's own hardcoded default for the key (what #ui passes
    # to `vars.f64(key, …)` when neither class rules nor theme define
    # it) — the inspector shows it as the value while unset, instead
    # of a bogus 0.
    getter fallback : StyleValue?
    # Lower bound for :number keys the value makes no sense below
    # (font_size, rounding, blur…): the inspector's number editor
    # clamps edits to it. nil = unclamped (offsets, spreads —
    # negatives are legitimate CSS there).
    getter min : Float64?
    # The pick list for :enum keys (the editor's SelectBox options).
    # nil for every other kind.
    getter options : Array(String)?

    def initialize(@key : String, @kind : Symbol, label : String? = nil,
                   @states : Bool = false, @fallback : StyleValue? = nil,
                   @min : Float64? = nil,
                   @options : Array(String)? = nil)
      @label = label || @key
    end

    # Same declaration with a different fallback — how a widget seeds
    # its live painted values as the display default (a built-in
    # `Button#gradient` fills both stops' fallbacks).
    def with_fallback(v : StyleValue) : StyleProp
      StyleProp.new(@key, @kind, @label, @states, v, @min, @options)
    end
  end

  # Ready-made declaration sets shared by several widgets (widgets
  # return their OWN array — treat the results as read-only).
  module StyleProps
    # Text-carrying widgets: color + size + weight + family + the
    # run-level CSS text properties (see `Label#ui` for the plumbing).
    # `font_size` floors at 0 — a negative size is meaningless (the
    # inspector clamps); `font_weight` is the CSS 100..900 ladder
    # edited from a list (>= 600 synthesizes bold — see
    # `Style#font_weight`).
    def self.textlike : Array(StyleProp)
      [StyleProp.new("text_color", :color),
       StyleProp.new("font_size", :number, min: 0.0),
       StyleProp.new("font_weight", :weight),
       StyleProp.new("font_family", :string),
       # CSS `letter-spacing` (px, may be negative): extra tracking
       # between glyphs — measurement and rasterization both fold it
       # (`Fonts#letter_spacing` / `TextCmd`).
       StyleProp.new("letter_spacing", :number),
       # CSS `word-spacing` (px, may be negative): extra advance after
       # each inter-word space — the same fold contract as
       # letter_spacing (`Fonts#word_spacing` / `TextCmd`).
       StyleProp.new("word_spacing", :number),
       # CSS `text-transform` (`uppercase`/`lowercase`/`capitalize`,
       # default `none`): the text is recased before layout.
       StyleProp.new("text_transform", :string),
       # CSS `font-style` (`italic`; default `normal`): routes to the
       # real italic variant face, like `RichText#italic`.
       StyleProp.new("font_style", :string),
       # CSS `text-decoration` (`underline`/`line-through`, may combine
       # — "underline line-through"; default `none`): the runs get the
       # decoration flags (Label#ui, `apply_text_css`) — HTML `<s>`/
       # `<del>`/`<u>` ride it through the html2exml converter.
       StyleProp.new("text_decoration", :string),
       # CSS `text-overflow` (`ellipsis`; default `clip`): a nowrap
       # label truncates with "…" against its available width.
       StyleProp.new("text_overflow", :string)]
    end

    # Widgets painted as a filled box (buttons & friends). ONE CSS-like
    # `background` key — per-state values come from state rules
    # (`button:hover { … }`) and are resolved automatically from the
    # widget's live interaction state (see `Widget#background_color`).
    def self.buttonlike : Array(StyleProp)
      textlike + [
        StyleProp.new("background", :color, states: true),
        # The second stop of a vertical gradient fill (`background` is
        # the top, this the bottom); unset = the solid `background`
        # fill. Editable per state like `background` itself.
        StyleProp.new("background2", :color, states: true,
          label: "background 2 (gradient)"),
        # A full CSS-like gradient — linear/radial, any angle, any
        # number of stops (`linear-gradient(135deg, #a, #b 60%)` …).
        # A deliberate ECSS deviation from CSS (which packs gradients
        # into `background-image` layers): here it is a property of its
        # own, and it WINS over background/background2 when set.
        StyleProp.new("background-gradient", :gradient, states: true),
        StyleProp.new("stroke", :color, states: true),
        # Border thickness, per-side box (`stroke_width.top: 0` hides
        # one side — CSS `border-style: solid none none none`). Shared
        # base color above; per-side colors come from `stroke.<side>`.
        StyleProp.new("stroke_width", :box),
      ]
    end

    # Responsive sizing keys every widget understands (applied by
    # `Widget#styled_size`): `width`/`min_width`/`max_width` and the
    # height trio, values in points or responsive units (`%`, `vw`,
    # `vh`, `vmin`, `vmax`, `rem` — see `StyleLength`). `transition`
    # (ms) animates size keys towards new targets (per-key
    # `transition.width` beats the shorthand).
    def self.sizable : Array(StyleProp)
      props = [%w[width min_width max_width],
               %w[height min_height max_height]].flat_map do |keys|
        keys.map { |k| StyleProp.new(k, :number, min: 0.0) }
      end
      props + [StyleProp.new("transition", :number, label: "transition (ms)",
        min: 0.0)]
    end
  end

  # Console style diagnostics (warn-once): a bag key nobody will ever
  # read (Widget#warn_unread_style_keys) and a typed getter hitting a
  # value of the wrong kind (the #color?/#f64?/... warnings below)
  # both degrade SILENTLY by design — ecss files are live-edited, a
  # typo must not take the render down. But silent is also invisible:
  # the declaration just stops applying. So each diagnostic prints
  # once per `once_key` and then keeps quiet until the process
  # restarts (a hot-reloaded stylesheet builds fresh bags, so the
  # applicability warning re-fires and confirms the fix).
  @@style_warn_once = Set(String).new

  def self.warn_style_once(once_key : String, message : String) : Nil
    return if @@style_warn_once.includes?(once_key)
    @@style_warn_once << once_key
    STDERR.puts "style: #{message}"
  end

  # A mergeable bag of style variables: `Hash(String, StyleValue)` with
  # typed getters (untyped keys simply stay invisible to a getter, so
  # typos degrade to "unset", never to a crash). Bags produced by
  # `StyleSheet#resolve` are shared caches — treat them as read-only.
  class StyleVars < Hash(String, StyleValue)
    # Derived-box memo (m2-gc): #box/#box? built four interpolated
    # side-key strings per call — per label per frame on the paint-cache
    # hit path (Widget#flow_margin, Label#ui). Resolved bags are shared
    # and read-only in practice, so the memo lives with the bag; the
    # in-place mutators bust it so a style change can't serve a stale
    # box.
    @box_memo : Hash(String, StyleBox?)? = nil
    # Widget kinds that already ran the applicability check
    # (Widget#warn_unread_style_keys) against THIS bag — resolved bags
    # are shared across frames, the flag makes the check free after
    # the first frame. Merged copies (element override / keyframes
    # overlay) lose the flag and re-run the check; the global
    # warn-once (Egui.warn_style_once) keeps them silent.
    @checked_kinds : Set(String)? = nil

    def []=(key : String, value : StyleValue) : StyleValue
      @box_memo = nil
      super
    end

    def merge!(other : Hash(String, StyleValue)) : self
      @box_memo = nil
      super
    end

    def delete(key : String) : StyleValue?
      @box_memo = nil
      super
    end

    def clear : self
      @box_memo = nil
      super
    end

    # First call for this widget kind against THIS bag? (marks the
    # kind as checked — see @checked_kinds.) The applicability warning
    # runs once per (widget kind, bag); a hot-reloaded stylesheet
    # builds fresh bags, so an edited file re-warns until fixed.
    def style_check_pending?(kind : String) : Bool
      set = (@checked_kinds ||= Set(String).new)
      return false if set.includes?(kind)
      set << kind
      true
    end

    def color?(key : String) : Color32?
      case v = self[key]?
      when Color32 then v
      when nil     then nil
      else
        Egui.warn_style_once("type:color:#{key}",
          "'#{key}' holds a #{v.class}, expected a color — the default is used")
        nil
      end
    end

    def color(key : String, fallback : Color32) : Color32
      color?(key) || fallback
    end

    # A gradient value (`background-gradient`): nil when the key is
    # unset or holds something else (typos degrade to "unset").
    def gradient?(key : String) : Gradient?
      case v = self[key]?
      when Gradient then v
      when nil      then nil
      else
        Egui.warn_style_once("type:gradient:#{key}",
          "'#{key}' holds a #{v.class}, expected a gradient " \
          "(linear-gradient(...)) — ignored")
        nil
      end
    end

    # Integers coerce (CSS vibes: `{"height" => 24}` reads as 24.0).
    # Strings/StyleLength/CornerRadii stay SILENT: several keys are
    # dual-typed by design — `transition: 80ms`/`spring(...)` spell as
    # strings, `rounding: 0 8 16 2` carries CornerRadii, lengths ride
    # keys other readers resolve — not a widget's type mistake.
    def f64?(key : String) : Float64?
      case v = self[key]?
      when Float64 then v
      when Int32   then v.to_f64
      when nil, String, StyleLength, CornerRadii then nil
      else
        Egui.warn_style_once("type:f64:#{key}",
          "'#{key}' holds a #{v.class}, expected a number — the default is used")
        nil
      end
    end

    def f64(key : String, fallback : Float64) : Float64
      f64?(key) || fallback
    end

    # A corner-rounding key resolved against the rect being painted
    # (only there is the size known): a number is points; the string
    # keyword "capsule" (a bare identifier in ecss — `rounding:
    # capsule`) resolves to half the rect's short side, i.e. the
    # stadium shape macOS paints on switch tracks, progress fills and
    # pill inputs. The backends clamp any radius to min(w,h)/2 anyway,
    # so the keyword just names that limit instead of hardcoding a px
    # value that breaks the moment the widget resizes. A per-corner
    # value (the CSS `border-radius: a b c d` shorthand) reads as its
    # largest corner (already fit to the rect). Any other value (or
    # none) falls back like #f64.
    def rounding_px(key : String, rect : Rect, fallback : Float64) : Float64
      case v = self[key]?
      when Float64     then v
      when Int32       then v.to_f64
      when CornerRadii then v.fit(rect).max
      when String
        if v == "capsule"
          {rect.width, rect.height}.min / 2.0
        else
          Egui.warn_style_once("type:rounding:#{key}:#{v}",
            "'#{key}: #{v}' — unknown rounding keyword (a number or " \
            "\"capsule\"), the default is used")
          fallback
        end
      else                  fallback
      end
    end

    # The per-corner form of #rounding_px (the CSS `border-radius: a b
    # c d` shorthand): a CornerRadii value resolves against the rect
    # via `CornerRadii#fit` (the standard's corner-conflict rule);
    # scalars and "capsule" behave exactly like #rounding_px. nil when
    # the key holds no per-corner value — callers that only ever set a
    # scalar keep their uniform path untouched.
    def rounding_corners?(key : String, rect : Rect) : CornerRadii?
      case v = self[key]?
      when CornerRadii then v.fit(rect)
      else nil
      end
    end

    # A CSS `cursor` keyword (`cursor: pointer`): parsed into the
    # matching CursorIcon, nil for unknown names/absent key (typos
    # degrade to the platform default). Boxes and widgets with the
    # class set the OS cursor while the pointer is over them — the
    # HTML 1:1 path (every clickable div in the mock).
    def cursor?(key : String = "cursor") : CursorIcon?
      case v = self[key]?
      when String  then CursorIcon.parse?(v)
      else              nil
      end
    end

    # #rounding_corners? with the scalar fallbacks of #rounding_px
    # resolved — the one-call form for paint sites that pass
    # `corners:` straight to `Painter#rect` (uniform values come back
    # as a uniform CornerRadii).
    def rounding_corners(key : String, rect : Rect,
                         fallback : Float64) : CornerRadii
      rounding_corners?(key, rect) ||
        CornerRadii.uniform(rounding_px(key, rect, fallback))
    end

    # A length key resolved to logical points against the widget's
    # containing `Ui` (see `StyleLength#resolve`): plain numbers pass
    # through (Int32 coerces), `%`/`vw`/`vh`/`vmin`/`vmax`/`rem`
    # resolve per their unit. nil when the key is unset, holds a
    # non-length value, or the unit's base is undefined (percent
    # height in an unbounded region) — callers apply their fallback.
    # The allocation max-size rule clamps the result to the region,
    # so an oversized percent can never push past the parent.
    def length_px?(key : String, ui : Ui, axis : Symbol = :x) : Float64?
      case v = self[key]?
      when Float64    then v
      when Int32      then v.to_f64
      when StyleLength then v.resolve(ui, axis)
      when nil        then nil
      else
        Egui.warn_style_once("type:length:#{key}",
          "'#{key}' holds a #{v.class}, expected a length — the default is used")
        nil
      end
    end

    def length_px(key : String, ui : Ui, fallback : Float64,
                  axis : Symbol = :x) : Float64
      length_px?(key, ui, axis) || fallback
    end

    # #length_px? against an explicit containing block: plain numbers
    # pass through, `%` resolves to the BLOCK's side (not the ambient
    # Ui's region — the `position` offset keys, see Ui#box_positioning),
    # every other unit resolves against the Context as usual. nil when
    # the key is unset or holds a non-length.
    def length_px_in?(key : String, base : Rect, ctx : Context,
                      axis : Symbol = :x) : Float64?
      case v = self[key]?
      when Float64     then v
      when Int32       then v.to_f64
      when StyleLength then v.resolve_in(base, ctx, axis)
      else nil
      end
    end

    # String values (font families, class names…). Numbers stay SILENT
    # (`transition: 250` is read both as ms and as a spring-spec
    # string by different readers) — colors/bools are always a typo.
    def str?(key : String) : String?
      case v = self[key]?
      when String    then v
      when nil       then nil
      when Float64, Int32 then nil
      else
        Egui.warn_style_once("type:str:#{key}",
          "'#{key}' holds a #{v.class}, expected a string/keyword — the default is used")
        nil
      end
    end

    # The four-sided box under `prefix` ("padding", "margin", …):
    # `prefix.top/left/right/bottom`, each side falling back to the
    # scalar `prefix` shorthand (CSS `padding: 12px` sets all sides),
    # missing sides to 0. Negative sides clamp to 0 — this layout
    # engine has no notion of "padding pulling content outside the
    # widget", so a negative value only made text overflow its rect.
    # Memoized per prefix (see @box_memo): the bag is shared/read-only,
    # the four side-key strings are built once per prefix per bag.
    def box(prefix : String) : StyleBox
      if (m = @box_memo) && m.has_key?(prefix)
        m[prefix].not_nil!
      else
        all = f64?(prefix)
        side = ->(k : String) { {(f64?(k) || all || 0.0), 0.0}.max }
        result = StyleBox.new(
          side.call("#{prefix}.top"),
          side.call("#{prefix}.right"),
          side.call("#{prefix}.bottom"),
          side.call("#{prefix}.left"))
        ((@box_memo ||= {} of String => StyleBox?).not_nil!)[prefix] = result
        result
      end
    end

    # Same, but nil when no box key is set at all (callers fall back to
    # their own default, e.g. `Spacing#button_padding`). The nil answer
    # rides the same memo as #box — the has_key? probe below is paid
    # once per prefix per bag.
    def box?(prefix : String) : StyleBox?
      if (m = @box_memo) && m.has_key?(prefix)
        m[prefix]?
      else
        result = has_key?(prefix) ||
                 has_key?("#{prefix}.top") || has_key?("#{prefix}.right") ||
                 has_key?("#{prefix}.bottom") || has_key?("#{prefix}.left") ?
                 box(prefix) : nil
        ((@box_memo ||= {} of String => StyleBox?).not_nil!)[prefix] = result
        result
      end
    end

    # The CSS `box-shadow` under `prefix` ("shadow" by default):
    # requires `shadow.color` (a shadow without a color is nothing),
    # everything else defaults — blur/spread/offset 0, outset. Flat
    # scalar keys like #box?, so the mergeable-bag cascade works per
    # key: a `button:active` rule may flip only `shadow.inset` and the
    # class defaults fill in the rest.
    # m2-gc: ключи — литералы дефолтного префикса (интерполяции
    # "#{prefix}.…" собирались на каждый #box каждый кадр; префикс
    # отличает от "shadow" только ::before/::after-пути).
    def shadow?(prefix : String = "shadow") : BoxShadowSpec?
      if prefix == "shadow"
        return nil unless (color = color?("shadow.color"))
        return BoxShadowSpec.new(color,
          f64("shadow.blur", 0.0),
          f64("shadow.spread", 0.0),
          Vec2.new(f64("shadow.x", 0.0), f64("shadow.y", 0.0)),
          bool("shadow.inset", false))
      end
      return nil unless (color = color?("#{prefix}.color"))
      BoxShadowSpec.new(color,
        f64("#{prefix}.blur", 0.0),
        f64("#{prefix}.spread", 0.0),
        Vec2.new(f64("#{prefix}.x", 0.0), f64("#{prefix}.y", 0.0)),
        bool("#{prefix}.inset", false))
    end

    # The CSS per-side border under the same key scheme as #box:
    # widths read `stroke_width.<side>` with the scalar `stroke_width`
    # as fallback, colors read `stroke.<side>` with the scalar `stroke`
    # as fallback (`stroke_width.top: 0` = `border-style: none` on the
    # top side). nil when no per-side key is set at all — callers keep
    # their uniform-stroke path, so widgets without the new keys render
    # exactly as before. Negative widths clamp to 0.
    # m2-gc: без кложуры и интерполяции — кложура + 8 свежих строк
    # ключей на каждый вызов (TextArea#ui спрашивает каждый кадр) —
    # уловлено alloc-логом; ключи — константы, сайд — приватный метод.
    def stroke_sides?(base_color : Color32, base_width : Float64) : StrokeSides?
      return nil unless SIDE_STROKE_KEYS.any? do |_, keys|
        keys.any? { |k| has_key?(k) }
      end
      StrokeSides.new(side_stroke(:top, base_color, base_width),
        side_stroke(:right, base_color, base_width),
        side_stroke(:bottom, base_color, base_width),
        side_stroke(:left, base_color, base_width))
    end

    private SIDE_STROKE_KEYS = {
      :top    => {"stroke_width.top", "stroke.top"},
      :right  => {"stroke_width.right", "stroke.right"},
      :bottom => {"stroke_width.bottom", "stroke.bottom"},
      :left   => {"stroke_width.left", "stroke.left"},
    }

    private def side_stroke(s : Symbol, base_color : Color32,
                            base_width : Float64) : SideStroke
      width_key, color_key = SIDE_STROKE_KEYS[s]
      w = {(f64?(width_key) || f64?("stroke_width") ||
            base_width), 0.0}.max
      c = color?(color_key) || color?("stroke") || base_color
      SideStroke.new(w, c)
    end

    def bool?(key : String) : Bool?
      case v = self[key]?
      when Bool then v
      when nil  then nil
      else
        Egui.warn_style_once("type:bool:#{key}",
          "'#{key}' holds a #{v.class}, expected true/false — the default is used")
        nil
      end
    end

    def bool(key : String, fallback : Bool) : Bool
      # An explicit `false` must not fall through (`false || fallback`
      # and `if (v = bool?(key))` both drop it).
      v = bool?(key)
      v.nil? ? fallback : v
    end

    # Apply this bag onto a copy of `base` (the same key vocabulary
    # `WidgetStyle#merge_over` uses), mapping keys onto their `Style`
    # slots. `background` and `background2` are deliberately NOT mapped
    # here: they are state-scoped, so state-painted widgets read them
    # from the state-merged bag through `Widget#background_color` (and
    # the widget's own `background2` lookup) instead of a flat Style
    # slot. Skips cloning for empty bags.
    def apply_over(base : Style) : Style
      return base if empty?
      merged = base.clone
      v = merged.visuals
      if (c = color?("text_color"))
        v.text_color = c
      end
      if (c = color?("stroke"))
        v.button_stroke = c
      end
      if (c = color?("selection_fill"))
        v.selection_fill = c
      end
      if (c = color?("separator_color"))
        v.separator_color = c
      end
      if (c = color?("hyperlink_color"))
        v.hyperlink_color = c
      end
      if (f = f64?("font_size"))
        # Floor at 0: a negative size is meaningless in every consumer
        # (layout, rasterization) no matter how it got in — inspector,
        # .ecss file or a code-side rule.
        merged.font_size = {f, 0.0}.max
      end
      if (f = f64?("font_weight"))
        # Clamp to the CSS ladder 100..900 (see `Style#font_weight`).
        merged.font_weight = f.clamp(100.0, 900.0)
      end
      if (f = str?("font_family"))
        merged.font_family = f
      end
      merged
    end
  end

  # A CSS media query: a comma-separated OR list of AND-conjunctions —
  # `(min-width: 600px) and (orientation: portrait)`, `(pointer:
  # coarse)`, `screen, print and (width > 600px)`. Media types are
  # real members: `screen`/`all` match always (egui.cr renders on a
  # screen), `print` never (there is no print pipeline) — a bare
  # `@media screen { }` block is valid and always on, like in CSS.
  # The MQ4 range syntax parses too: `(width >= 600px)`,
  # `(600px < width <= 900px)`, `(width = 600px)`. `aspect-ratio` and
  # the `any-pointer`/`any-hover` aliases ride the engine's single
  # coarse flag (one pointing device — any-* ≡ the plain feature).
  # A malformed comma-branch degrades to `not all` (never matches —
  # CSS error recovery keeps the rest of the list alive); a text
  # where NOTHING parses returns nil — the caller warns and drops
  # the rule. Strict length units: a bare number or `Npx` (logical
  # points); `em`/`dpi`-style suffixes do not parse. `(pointer:
  # none)` (no pointing device at all) matches nothing — every
  # backend egui.cr runs on has at least one pointer.
  struct MediaCond
    # One comparison side of a length/ratio test; `exclusive` keeps
    # the strictness of `(width > 600px)` apart from `(min-width: 600px)`.
    struct Bound
      getter value : Float64
      getter? exclusive : Bool

      def initialize(@value : Float64, @exclusive : Bool = false)
      end

      # A lower bound: `>` vs `>=`.
      def includes?(x : Float64) : Bool
        @exclusive ? x > @value : x >= @value
      end

      # An upper bound: `<` vs `<=`.
      def admits?(x : Float64) : Bool
        @exclusive ? x < @value : x <= @value
      end
    end

    # One comma-branch: an optional `not`/`only` modifier, an optional
    # media type, then the feature conjunction. `only` is dropped at
    # parse time (the historical hide-from-MQ1 hack); `not` negates
    # the WHOLE branch (type and features), per CSS.
    struct Query
      property type : Symbol? = nil # :screen | :print | :all
      property negate = false
      property min_width : Bound? = nil
      property max_width : Bound? = nil
      property min_height : Bound? = nil
      property max_height : Bound? = nil
      property min_ratio : Bound? = nil
      property max_ratio : Bound? = nil
      property orientation : Symbol? = nil # :portrait | :landscape
      property pointer : Symbol? = nil     # :coarse | :fine | :none
      property hover : Symbol? = nil       # :hover | :none
      # One pointing device per backend — the any-* aliases ride the
      # same single flag as their plain forms.
      property any_pointer : Symbol? = nil
      property any_hover : Symbol? = nil
    end

    getter queries : Array(Query)

    def initialize(@queries = [] of Query)
    end

    # Parse the text after `@media` — nil when nothing supported is
    # there; the caller decides whether to warn and drop the rule.
    # Strict units: a bare number or `Npx` (logical points); `600em`
    # -style garbage no longer silently parses as 600.
    def self.parse(text : String) : MediaCond?
      queries = [] of Query
      supported = false
      text.split(',').each do |branch|
        if (q = parse_query?(branch.strip))
          queries << q
          supported = true
        else
          queries << not_all # the branch goes inert, the list survives
        end
      end
      supported ? new(queries) : nil
    end

    # "not all" — CSS's own spelling for a never-matching branch.
    private def self.not_all : Query
      q = Query.new
      q.type = :all
      q.negate = true
      q
    end

    private def self.parse_query?(text : String) : Query?
      return nil if text.empty?
      low = text.downcase
      negate = false
      if low.starts_with?("not ")
        negate = true
        low = low[4..].strip
      elsif low.starts_with?("only ")
        low = low[5..].strip
      end
      toks = low.split(/\s+and\s+/).map(&.strip).reject(&.empty?)
      return nil if toks.empty?
      q = Query.new
      q.negate = negate
      # A leading bare word (outside parens) is the media type; every
      # other token must be a parenthesized feature.
      unless toks.first.starts_with?('(')
        case toks.first
        when "screen" then q.type = :screen
        when "print"  then q.type = :print
        when "all"    then q.type = :all
        else               return nil # tv/projection/… — unknown type
        end
        toks.shift
      end
      toks.each do |tok|
        return nil unless tok.starts_with?('(') && tok.ends_with?(')')
        q = parse_feature?(tok[1...-1].strip, q)
        return nil unless q
      end
      q
    end

    # "(min-width: 600px)" — or the MQ4 range forms "(width >= 600px)",
    # "(600px < width <= 900px)". Query is a struct: every helper
    # returns the UPDATED copy, the caller reassigns.
    private def self.parse_feature?(body : String, q : Query) : Query?
      if body.includes?(':')
        key, _, val = body.partition(':')
        traditional?(key.strip, val.strip, q)
      else
        range?(body, q)
      end
    end

    private def self.traditional?(key : String, val : String,
                                  q : Query) : Query?
      case key
      when "min-width", "max-width", "width", "min-height", "max-height",
           "height"
        b = len_bound?(val)
        return nil unless b
        case key
        when "min-width"  then q.min_width = b
        when "max-width"  then q.max_width = b
        when "width"      then q.min_width = b; q.max_width = b
        when "min-height" then q.min_height = b
        when "max-height" then q.max_height = b
        else                   q.min_height = b; q.max_height = b
        end
        q
      when "min-aspect-ratio", "max-aspect-ratio", "aspect-ratio"
        b = ratio_bound?(val)
        return nil unless b
        case key
        when "min-aspect-ratio" then q.min_ratio = b
        when "max-aspect-ratio" then q.max_ratio = b
        else                         q.min_ratio = b; q.max_ratio = b
        end
        q
      when "orientation"
        return nil unless {"portrait", "landscape"}.includes?(val)
        q.orientation = val == "portrait" ? :portrait : :landscape
        q
      when "pointer", "any-pointer"
        return nil unless {"coarse", "fine", "none"}.includes?(val)
        v = val == "coarse" ? :coarse : (val == "fine" ? :fine : :none)
        if key == "pointer"
          q.pointer = v
        else
          q.any_pointer = v
        end
        q
      when "hover", "any-hover"
        return nil unless {"hover", "none"}.includes?(val)
        v = val == "hover" ? :hover : :none
        if key == "hover"
          q.hover = v
        else
          q.any_hover = v
        end
        q
      else nil # resolution/prefers-*/… — not supported
      end
    end

    private def self.len_bound?(val : String) : Bound?
      n = val.ends_with?("px") ? val[0...-2].to_f64? : val.to_f64?
      n ? Bound.new(n) : nil
    end

    private def self.ratio_bound?(val : String) : Bound?
      r = nil
      if val.includes?('/')
        a, _, b = val.partition('/')
        x = a.strip.to_f64?
        y = b.strip.to_f64?
        if x && y && y > 0
          r = x / y
        end
      else
        r = val.to_f64?
      end
      r ? Bound.new(r) : nil
    end

    # MQ4 ranges: "width >= 600px", "600px <= width",
    # "600px < width <= 900px", "width = 600px".
    private def self.range?(body : String, q : Query) : Query?
      parts = body.split(/\s*([<>]=?|=)\s*/)
      return nil unless parts.size == 3 || parts.size == 5
      if parts.size == 5
        v1, op1, name, op2, v2 = parts
        return nil unless ranged?(name)
        # The feature sits in the middle: v1 <|<= name <|<= v2.
        return nil unless {"<", "<="}.includes?(op1) &&
                          {"<", "<="}.includes?(op2)
        return nil unless (lo = operand?(name, v1)) &&
                          (hi = operand?(name, v2))
        q = set_min(q, name, Bound.new(lo, op1 == "<"))
        q = set_max(q, name, Bound.new(hi, op2 == "<"))
        q
      else
        a, op, b = parts
        if ranged?(a) && !ranged?(b)
          forward?(a, op, b, q)
        elsif ranged?(b) && !ranged?(a)
          reversed?(b, op, a, q)
        else
          nil
        end
      end
    end

    private def self.ranged?(name : String) : Bool
      {"width", "height", "aspect-ratio"}.includes?(name)
    end

    # The operand parser of the feature: a length for width/height,
    # a `16/9`-style ratio for aspect-ratio.
    private def self.operand?(name : String, v : String) : Float64?
      if name == "aspect-ratio"
        return v.to_f64? unless v.includes?('/')
        a, _, b = v.partition('/')
        x = a.strip.to_f64?
        y = b.strip.to_f64?
        return nil unless x && y && y > 0
        x / y
      else
        v.ends_with?("px") ? v[0...-2].to_f64? : v.to_f64?
      end
    end

    # "name op value" — the operator reads from the feature's side.
    private def self.forward?(name : String, op : String, v : String,
                              q : Query) : Query?
      return nil unless (x = operand?(name, v))
      case op
      when ">", ">=" then q = set_min(q, name, Bound.new(x, op == ">"))
      when "<", "<=" then q = set_max(q, name, Bound.new(x, op == "<"))
      else                q = set_exact(q, name, x)
      end
      q
    end

    # "value op name" — flipped: "600px <= width" reads "width >= 600px".
    private def self.reversed?(name : String, op : String, v : String,
                               q : Query) : Query?
      return nil unless (x = operand?(name, v))
      case op
      when ">", ">=" then q = set_max(q, name, Bound.new(x, op == ">"))
      when "<", "<=" then q = set_min(q, name, Bound.new(x, op == "<"))
      else                q = set_exact(q, name, x)
      end
      q
    end

    private def self.set_exact(q : Query, name : String,
                               x : Float64) : Query
      b = Bound.new(x)
      set_max(set_min(q, name, b), name, b)
    end

    private def self.set_min(q : Query, name : String, b : Bound) : Query
      case name
      when "width"   then q.min_width = b
      when "height"  then q.min_height = b
      else                q.min_ratio = b
      end
      q
    end

    private def self.set_max(q : Query, name : String, b : Bound) : Query
      case name
      when "width"   then q.max_width = b
      when "height"  then q.max_height = b
      else                q.max_ratio = b
      end
      q
    end

    def matches?(width : Float64?, height : Float64? = nil,
                 pointer_coarse : Bool = false) : Bool
      @queries.any? { |q| query_matches?(q, width, height, pointer_coarse) }
    end

    private def query_matches?(q : Query, width : Float64?,
                               height : Float64?, coarse : Bool) : Bool
      # screen/all (and the implicit type) always match — egui.cr
      # renders on a screen; print never does (no print pipeline).
      ok = q.type != :print
      if (b = q.min_width)
        ok &= width ? b.includes?(width) : false
      end
      if (b = q.max_width)
        ok &= width ? b.admits?(width) : false
      end
      if (b = q.min_height)
        ok &= height ? b.includes?(height) : false
      end
      if (b = q.max_height)
        ok &= height ? b.admits?(height) : false
      end
      if q.min_ratio || q.max_ratio
        r = nil
        if width && height && height > 0
          r = width / height
        end
        ok &= r ? ratio_ok?(q, r) : false
      end
      if (o = q.orientation)
        if width && height
          ok &= (o == :landscape) == (width >= height)
        else
          ok &= false
        end
      end
      if (p = q.pointer)
        ok &= (coarse ? :coarse : :fine) == p
      end
      if (p = q.any_pointer)
        ok &= (coarse ? :coarse : :fine) == p
      end
      if (h = q.hover)
        ok &= (coarse ? :none : :hover) == h
      end
      if (h = q.any_hover)
        ok &= (coarse ? :none : :hover) == h
      end
      q.negate ? !ok : ok
    end

    private def ratio_ok?(q : Query, r : Float64) : Bool
      ok = true
      if (b = q.min_ratio)
        ok &= b.includes?(r)
      end
      if (b = q.max_ratio)
        ok &= b.admits?(r)
      end
      ok
    end

    def to_s(io : IO) : Nil
      if @queries.empty?
        io << "not all"
        return
      end
      first = true
      @queries.each do |q|
        io << ", " unless first
        first = false
        write_query(io, q)
      end
    end

    private def write_query(io : IO, q : Query) : Nil
      feats = query_features(q)
      io << "not " if q.negate
      io << q.type if q.type
      if feats.empty?
        io << "all" unless q.type
        return
      end
      io << " and " if q.type
      io << feats.join(" and ")
    end

    private def query_features(q : Query) : Array(String)
      parts = [] of String
      dim_features(parts, q.min_width, q.max_width, "width", "px")
      dim_features(parts, q.min_height, q.max_height, "height", "px")
      dim_features(parts, q.min_ratio, q.max_ratio, "aspect-ratio", "")
      parts << "(orientation: #{q.orientation})" if q.orientation
      parts << "(pointer: #{q.pointer})" if q.pointer
      parts << "(any-pointer: #{q.any_pointer})" if q.any_pointer
      parts << "(hover: #{q.hover})" if q.hover
      parts << "(any-hover: #{q.any_hover})" if q.any_hover
      parts
    end

    private def dim_features(parts : Array(String), mn : Bound?,
                             mx : Bound?, name : String,
                             unit : String) : Nil
      if mn && mx
        if mn.value == mx.value && !mn.exclusive? && !mx.exclusive?
          parts << "(#{name}: #{fmt(mn.value)}#{unit})"
        else
          parts << "(#{fmt(mn.value)}#{unit} #{mn.exclusive? ? "<" : "<="} " \
                   "#{name} #{mx.exclusive? ? "<" : "<="} #{fmt(mx.value)}#{unit})"
        end
      elsif mn
        if mn.exclusive?
          parts << "(#{name} > #{fmt(mn.value)}#{unit})"
        else
          parts << "(min-#{name}: #{fmt(mn.value)}#{unit})"
        end
      elsif mx
        if mx.exclusive?
          parts << "(#{name} < #{fmt(mx.value)}#{unit})"
        else
          parts << "(max-#{name}: #{fmt(mx.value)}#{unit})"
        end
      end
    end

    # Whole numbers print without the trailing ".0" — the same spelling
    # files are hand-written with ("600px", not "600.0px").
    private def fmt(w : Float64) : String
      w % 1 == 0 ? w.to_i64.to_s : w.to_s
    end
  end

  # One class in the tree: base-state vars plus per-state overlays.
  class StyleClass
    getter path : String
    property vars : StyleVars
    getter states : Hash(String, StyleVars)

    def initialize(@path)
      @vars = StyleVars.new
      @states = {} of String => StyleVars
    end

    # Merge `vars` into the base state (per-key override).
    def set(vars : Hash(String, StyleValue)) : self
      @vars.merge!(vars)
      self
    end

    # Merge `vars` into the given state overlay (:hover, :selected…).
    def set(state : String, vars : Hash(String, StyleValue)) : self
      (@states[state] ||= StyleVars.new).merge!(vars)
      self
    end
  end

  class StyleSheet
    # One media-gated rule entry: the condition plus the selector it
    # was declared with (path + optional state) and its vars. Kept in
    # declaration order — CSS source order decides between two active
    # media rules touching the same key.
    struct MediaRuleEntry
      getter cond : MediaCond
      getter path : String
      getter state : String?
      getter vars : StyleVars

      def initialize(@cond, @path, @state, @vars)
      end
    end

    def initialize
      @classes = {} of String => StyleClass
      @resolved = {} of {String, String?} => StyleVars
      # resolve_scoped() bags (the inheritance-filtered chain layer),
      # cleared wherever @resolved is.
      @resolved_scoped = {} of String => StyleVars
      # Chain/state caches (zero-alloc hot path): keyed by the SHARED
      # paths Array — Widget#class_paths interns one Array per chain,
      # so a hash lookup needs no join String, no Tuple with a heap key,
      # no split — unlike @resolved's joined-string keys. Cleared
      # wherever @resolved is.
      @resolved_chain = {} of {Array(String), String?} => StyleVars
      @resolved_chain_hover = {} of {Array(String), String?} => StyleVars
      @resolved_state = {} of {String, String} => StyleVars
      @resolved_chain_state = {} of {Array(String), String} => StyleVars
      # Style epoch: bumps wherever the resolve caches drop (a rule
      # change, a touch, a media flip) — the exml subtree-key
      # memoization folds it, so a re-styled tree always re-folds.
      @version = 0u64
      # Style-sharing cache (FPS_OPTIMIZATION.md §3, этап 1):
      # memoized `StyleVars#apply_over` results, keyed by the IDENTITY
      # of (bag, base). Both are contractually immutable shared objects
      # (resolve returns cached bags; base styles are theme/container
      # objects), so all widgets of one class set share ONE merged
      # Style instead of cloning per widget per frame. Keys are held
      # strongly — a cached key cannot be GC'd and its address reused —
      # and it is cleared wherever @resolved is (a rule change issues
      # fresh bags, making old entries unreachable anyway).
      @shared_styles = {} of Tuple(StyleVars, Style) => Style
      # Value-keyed counterpart for the inline `WidgetStyle` layer
      # (immediate-mode widgets are fresh objects each frame — only
      # value identity dedupes them; see WidgetStyle#merge_over_shared).
      @shared_inline_styles = {} of Tuple(WidgetStyle, Style) => Style
      @media_rules = [] of MediaRuleEntry
      # Named @keyframes tracks (see KeyframeTrack) — read-time
      # overlays, never part of the #resolve cache.
      @keyframes = {} of String => KeyframeTrack
      # The viewport width the media conditions match against, in
      # logical points — set by `Context#begin_frame` from
      # `screen_rect` (headless tests set it directly).
      @viewport_width = nil
      @viewport_height = nil
      # True when the input device is touch-first (a phone/tablet):
      # `(pointer: coarse)` and `(hover: none)` conditions match.
      # Backends flip this through `Context#pointer_coarse=`.
      @pointer_coarse = false
      # The debug «Режим оформления» override: when set, media conditions
      # match against THIS viewport pair instead of the live one — the
      # whole @media layer (DefaultTheme breakpoints and app ecss alike)
      # flips as if the window were this size. nil = live viewport
      # (see `#forced_media=`).
      @forced_media = nil
      # The per-rule match bits at the last viewport update — a flip
      # (a condition boundary crossed) drops the resolve cache.
      @media_bits = [] of Bool
    end

    # The class for `path`, created on first touch (defining a child
    # never requires defining its ancestors first).
    def [](path : String) : StyleClass
      @classes[path] ||= StyleClass.new(path)
    end

    # Bumped with every resolve-cache drop — see @version.
    getter version : UInt64

    private def drop_resolve_cache! : Nil
      @version &+= 1u64
      @resolved.clear
      @resolved_scoped.clear
      @resolved_chain.clear
      @resolved_chain_hover.clear
      @resolved_state.clear
      @resolved_chain_state.clear
      @shared_styles.clear
      @shared_inline_styles.clear
    end

    def []?(path : String) : StyleClass?
      @classes[path]?
    end

    # Define/extend a rule CSS-style: the selector may carry v2 syntax
    # (`.class`, `tag`, `.a.b`, `card .label`, `,`-groups — compiled by
    # `Egui::CssSelector`) or the v1 spellings (`button`,
    # `sidebar.tab:selected`) — both compile to the same internal class
    # path + state, so a CSS-shaped stylesheet loads unchanged. Merges
    # into whatever the selector already holds (per-key override) and
    # drops the resolve cache. `#id` selectors are element overrides —
    # not the sheet's model (they apply through the ecss session /
    # `Context#set_id_style`) — they warn and drop here. With `media`
    # ("(min-width: 600px)") the rule lands in the media-gated list
    # instead — applied only while the viewport matches (see
    # `#viewport_width=`).
    def rule(selector : String,
             vars : Hash(String, StyleValue), media : String? = nil) : self
      compiled = CssSelector.compile(selector)
      if compiled.nil?
        STDERR.puts "stylesheet: unparseable selector " \
                    "#{selector.inspect} — rule ignored"
        return self
      end
      vars = expand_box_shorthand(vars)
      compiled.each do |target|
        path, state = target[:path], target[:state]
        if path.nil?
          STDERR.puts "stylesheet: #id selector #{selector.inspect} — \
element overrides apply through the ecss session (Context#set_id_style), \
rule ignored"
          next
        end
        if media
          if (cond = MediaCond.parse(media))
            @media_rules << MediaRuleEntry.new(cond, path, state,
              StyleVars.new.merge!(vars))
            refresh_media_matches
          else
            STDERR.puts "stylesheet: unsupported media condition " \
                        "#{media.inspect} — rule #{selector.inspect} ignored"
          end
        else
          cls = self[path]
          state ? cls.set(state, vars) : cls.set(vars)
        end
      end
      drop_resolve_cache!
      self
    end

    # The CSS box shorthands (`padding`, `margin`) expand into the
    # per-side keys the cascade merges (`StyleVars#box` reads
    # `padding.left` etc.), in declaration order — otherwise side keys
    # of an earlier rule would structurally beat the shorthand of a
    # later one, regardless of cascade order (CSS: a later declaration
    # wins, shorthand or longhand alike). The scalar stays in the bag
    # too: `StyleVars#f64("padding")` readers (and the `tree` dump)
    # predate the expansion, and `#box` only consults the scalar as a
    # per-side fallback, so a side key always wins over it — keeping it
    # cannot flip a box result.
    private def expand_box_shorthand(
        vars : Hash(String, StyleValue)) : Hash(String, StyleValue)
      return vars unless vars.has_key?("padding") || vars.has_key?("margin")
      out = StyleVars.new
      vars.each do |k, v|
        if (k == "padding" || k == "margin") && v.is_a?(Float64)
          out[k] = v
          {"top", "right", "bottom", "left"}.each do |sd|
            out["#{k}.#{sd}"] = v
          end
        else
          out[k] = v
        end
      end
      out
    end

    # The class+state vars, merged in two cascade layers and cached:
    # the returned bag is the same object frame after frame until a
    # `rule` changes something — read it, do not mutate it.
    #
    #   1. class layer (defaults): ancestor vars root→leaf — the more
    #      specific class wins per key;
    #   2. media class layer: every matching media condition's class
    #      rules, declaration order (see `#viewport_width=`);
    #   3. state layer: every matching state overlay root→leaf, merged
    #      on top — states ALWAYS override class defaults, and the leaf
    #      state wins among states (CSS: classes are defaults,
    #      pseudo-class rules beat them — even media-gated ones);
    #   4. media state layer: matching media conditions' state rules.
    def resolve(path : String, state : String? = nil) : StyleVars
      key = {path, state}
      if (cached = @resolved[key]?)
        Egui::Bench.count("style.resolve.hit")
        return cached
      end
      Egui::Bench.count("style.resolve.miss")

      bag = StyleVars.new
      chain = ancestors(path)
      chain.each do |ancestor|
        bag.merge!(@classes[ancestor].vars) if (cls = @classes[ancestor]?)
      end
      merge_media_class(bag, path)
      if state
        chain.each do |ancestor|
          if (cls = @classes[ancestor]?) && (overlay = cls.states[state]?)
            bag.merge!(overlay)
          end
        end
        merge_media_state(bag, path, state)
      end
      @resolved[key] = bag
      bag
    end

    # Memoized `StyleVars#apply_over` — the style-sharing cache (see
    # @shared_styles). Widgets with the same (class bag, base style)
    # get the same merged Style object: one cascade merge per class
    # set, not one per widget per frame.
    def shared_apply(bag : StyleVars, base : Style) : Style
      return base if bag.empty?
      key = {bag, base}
      if (cached = @shared_styles[key]?)
        Egui::Bench.count("style.share.hit")
        return cached
      end
      Egui::Bench.count("style.share.miss")
      merged = bag.apply_over(base)
      @shared_styles[key] = merged
      merged
    end

    # Read access for WidgetStyle#merge_over_shared (same sharing
    # discipline, value-keyed).
    getter shared_inline_styles : Hash(Tuple(WidgetStyle, Style), Style)

    # The class-chain counterpart of #resolve: merges every path's
    # resolved bag in CSS cascade order — later paths are more
    # specific and win per key (`.sidebar .button` beats `button`), but
    # the STATE layer of ANY path beats the class layer of ANY path
    # (`button:hover` still wins over `sidebar.button`). Cached like
    # #resolve (the joined paths form the cache key), so chains resolve
    # once and the bag is shared across frames until a rule changes.

    def resolve_chain(paths : Array(String), state : String? = nil) : StyleVars
      return resolve(paths.first, state) if paths.size == 1
      # Ключ — общая Array из интерна class_paths: lookup без аллокаций
      # (раньше здесь был paths.join на КАЖДЫЙ вызов, включая hit).
      if (cached = @resolved_chain[{paths, state}]?)
        Egui::Bench.count("style.resolve.hit")
        return cached
      end
      Egui::Bench.count("style.resolve.miss")
      bag = StyleVars.new
      # 1. class layer (defaults), least specific first. Each path
      # resolves through #resolve_scoped: a PREFIX class of a dotted
      # path passes down only the INHERITED keys (CSS inheritance);
      # #resolve() keeps the full prefix merge — its contract.
      paths.each { |path| bag.merge!(resolve_scoped(path)) }
      # 2. state layer on top — always beats class values
      if state
        paths.each { |path| bag.merge!(resolve_state_layer(path, state)) }
      end
      @resolved_chain[{paths, state}] = bag
      bag
    end

    # CSS inheritance split for the chain's class layer: a PREFIX
    # class of a dotted path ("g24" of "g24.label") passes down only
    # the INHERITED keys (fonts, color, alignment — the CSS properties
    # that inherit, plus the engine's text_overflow convention); box-
    # model keys (padding, background, stroke…) never flow down. The
    # container box applies those itself around the widget — merging
    # them into the widget's bag would double-count: a label inside
    # `<box class="g24">` would measure the box's padding on top of
    # Ui#box's own inset (the badge-width bug on the mockup devices
    # page). #resolve() keeps the full prefix merge (its spec'd
    # contract); only the widget cascade — the chain form — applies
    # the inheritance rule.
    INHERITED_KEYS = %w[font_size font_weight font_family font_style
                        text_color letter_spacing word_spacing line_height
                        text_align text_transform text_overflow cursor]

    private def resolve_scoped(path : String) : StyleVars
      # Cache first, THEN split — the hit path (every widget × every
      # frame) pays no `split` Array: dot presence is a scan, not an
      # allocation.
      if (cached = @resolved_scoped[path]?)
        Egui::Bench.count("style.resolve.hit")
        return cached
      end
      return resolve(path) unless path.includes?('.')
      Egui::Bench.count("style.resolve.miss")
      parts = path.split('.')
      bag = StyleVars.new
      # prefixes root→leaf: inherited keys only, the leaf wins per key
      parts.each_with_index do |_, i|
        next if i == parts.size - 1
        prefix = parts[0...i + 1].join('.')
        if (cls = @classes[prefix]?)
          cls.vars.each do |k, v|
            bag[k] = v if INHERITED_KEYS.includes?(k)
          end
        end
      end
      # the path's own rule: all keys
      bag.merge!(@classes[path].vars) if (cls = @classes[path]?)
      merge_media_class(bag, path)
      @resolved_scoped[path] = bag
      bag
    end

    # The state layer of #resolve alone: every matching ancestor's
    # `state` overlay merged root→leaf, with NO class values — what
    # resolve_chain needs to keep a pseudo-class rule above the class
    # layer of a more specific chain path. Includes the media state
    # entries on top (media gating never trumps pseudo-class rules).
    # Cached (it sat bare before — a fresh StyleVars Hash + ancestors
    # split/join per call per stateful widget per frame); the shared
    # bag is read-only by the cascade's contract.
    def resolve_state_layer(path : String, state : String) : StyleVars
      key = {path, state}
      return @resolved_state[key] if (cached = @resolved_state[key]?)
      bag = StyleVars.new
      ancestors(path).each do |ancestor|
        if (cls = @classes[ancestor]?) && (overlay = cls.states[state]?)
          bag.merge!(overlay)
        end
      end
      merge_media_state(bag, path, state)
      @resolved_state[key] = bag
      bag
    end

    # The scope-hover resolution (CSS `.tile:hover .tile-name`, any
    # depth): the widget's own chain resolved with the `hover` state
    # layer PLUS the hover overlays of every PREFIX of the accumulated
    # style scope — a label two boxes deep under a hovered `.tile` box
    # picks up the `tile:hover` rule although its class path only
    # pairs with the NEAREST scope segment (see Widget#class_paths).
    # Cached like #resolve_chain (the shared paths array + scope form
    # the key — no join String per call), so steady hover costs one
    # hash read per widget.
    def resolve_chain_hover(paths : Array(String), scope : String?) : StyleVars
      key = {paths, (scope.nil? || scope.empty?) ? nil : scope}
      if (cached = @resolved_chain_hover[key]?)
        Egui::Bench.count("style.resolve.hit")
        return cached
      end
      Egui::Bench.count("style.resolve.miss")
      # 1. class layer through #resolve_scoped — the SAME discipline
      #    as #resolve_chain: a PREFIX class of a dotted path passes
      #    down only the INHERITED keys (CSS inheritance). This used
      #    to merge the FULL base vars of every prefix (`#resolve`),
      #    so a hovered scoped box (`.tile:hover`) leaked its layout
      #    keys (min-height!) into every descendant of the subtree —
      #    a `.tile:hover` rule resized the whole tile's children.
      bag = StyleVars.new
      paths.each { |path| bag.merge!(resolve_scoped(path)) }
      # 2. the widget's own chain's hover state layer on top
      paths.each { |path| bag.merge!(resolve_state_layer(path, "hover")) }
      # 3. the hovered scoped ancestor's hover overlays (CSS
      #    `.tile:hover .tile-name`, any depth)
      if (s = key[1])
        ancestors(s).each do |prefix|
          if (cls = @classes[prefix]?) && (overlay = cls.states["hover"]?)
            bag.merge!(overlay)
          end
        end
        merge_media_state(bag, s, "hover")
      end
      @resolved_chain_hover[key] = bag
      bag
    end

    # The merged STATE layer of a whole class chain (every path's
    # `:state` overlays, media-gated states included, NO class
    # values) — the "did any state rule set this key" query behind
    # the derived state fills (see Widget#background_color /
    # Visuals#state_fill). Cached like resolve_state_layer — it sat
    # bare before, minting a fresh StyleVars per call.
    def chain_state_vars(paths : Array(String), state : String) : StyleVars
      key = {paths, state}
      return @resolved_chain_state[key] if (cached = @resolved_chain_state[key]?)
      bag = StyleVars.new
      paths.each { |path| bag.merge!(resolve_state_layer(path, state)) }
      @resolved_chain_state[key] = bag
      bag
    end

    # The raw (unmerged) state overlay defined for one class+state —
    # the state layer of the cascade, applied on top of the class
    # layer but under widget `#style` overrides.
    def state_vars(path : String, state : String) : StyleVars?
      @classes[path]?.try &.states[state]?
    end

    # Remove one key from a class/state rule (the inspector's "reset"):
    # the slot goes back to inheriting the theme. Unset keys and
    # unknown selectors are no-ops. The selector accepts the v2 syntax
    # (`CssSelector.compile`, `,`-groups included — every target's key
    # is removed). With `media` the key is removed from that media rule
    # instead (same spelling as `#rule`).
    def unset(selector : String, key : String, media : String? = nil) : self
      unset_targets(selector).each do |path, state|
        if media
          if (cond = MediaCond.parse(media))
            @media_rules.each do |entry|
              next unless entry.cond == cond && entry.path == path &&
                          entry.state == state
              entry.vars.delete(key)
            end
            @media_rules.reject! { |entry| entry.vars.empty? }
            refresh_media_matches
          end
        elsif (cls = @classes[path]?)
          if state
            cls.states[state]?.try &.delete(key)
          else
            cls.vars.delete(key)
          end
        end
      end
      drop_resolve_cache!
      self
    end

    # Cancel rules declared for `selector` — the mirror of `#rule`:
    # drop the inherited declaration instead of re-declaring it with
    # local values (a platform theme removing a default-theme media
    # rule it disagrees with, e.g. GNOME dropping the touch-metrics
    # button rule so the 34pt bezel holds at any width). With `media`
    # only that condition's rules go; without it, every declaration of
    # the selector (base, states and media-gated) is removed.
    def cancel_rule(selector : String, media : String? = nil) : self
      unset_targets(selector).each do |path, state|
        if media
          if (cond = MediaCond.parse(media))
            @media_rules.reject! do |entry|
              entry.cond == cond && entry.path == path && entry.state == state
            end
            refresh_media_matches
          else
            STDERR.puts "stylesheet: unsupported media condition " \
                        "#{media.inspect} — cancel #{selector.inspect} ignored"
          end
        else
          if (cls = @classes[path]?)
            state ? cls.states.delete(state) : @classes.delete(path)
          end
          @media_rules.reject! { |e| e.path == path && e.state == state }
          refresh_media_matches
        end
      end
      drop_resolve_cache!
      self
    end

    # The compiled {path, state} targets of a selector for the mutating
    # APIs (#unset / #cancel_rule): v2 and v1 spellings both go through
    # `CssSelector.compile` (the same targets #rule writes); `#id`
    # targets drop with a warning (element overrides leave through
    # `Context#clear_id_style`, not the sheet).
    private def unset_targets(selector : String) : Array({String, String?})
      compiled = CssSelector.compile(selector)
      if compiled.nil?
        STDERR.puts "stylesheet: unparseable selector " \
                    "#{selector.inspect} — nothing to unset"
        return [] of {String, String?}
      end
      out = [] of {String, String?}
      compiled.each do |target|
        if (path = target[:path])
          out << {path, target[:state]}
        else
          STDERR.puts "stylesheet: #id selector #{selector.inspect} — \
element overrides clear through Context#clear_id_style, ignored here"
        end
      end
      out
    end

    # Drop the cached merges manually (after mutating a StyleClass
    # directly through `[]`; `rule` does this itself).
    def touch : self
      drop_resolve_cache!
      self
    end

    # The viewport width the media conditions match against, in
    # logical points — set by `Context#begin_frame` from
    # `screen_rect` (headless tests set it directly). A width change
    # only drops the resolve cache when it flips some condition's
    # match state; mere resizes inside a breakpoint band keep the
    # cache.
    def viewport_width=(width : Float64?) : Nil
      return if width == @viewport_width
      @viewport_width = width
      refresh_media_matches
    end

    def viewport_width : Float64?
      @viewport_width
    end

    # The viewport height for `(min-height:…)`/`(orientation:…)`
    # conditions — set alongside the width by `Context#begin_frame`.
    def viewport_height=(height : Float64?) : Nil
      return if height == @viewport_height
      @viewport_height = height
      refresh_media_matches
    end

    def viewport_height : Float64?
      @viewport_height
    end

    # Touch-first input (phone/tablet): flips `(pointer: coarse)` /
    # `(hover: none)` rules. Sticky — a desktop pointer after a touch
    # does not un-coarse the device.
    def pointer_coarse=(coarse : Bool) : Nil
      return if coarse == @pointer_coarse
      @pointer_coarse = coarse
      refresh_media_matches
    end

    def pointer_coarse? : Bool
      @pointer_coarse
    end

    # Force the media layer to a synthetic viewport (the debug «Режим
    # оформления» switch): media rules match against `size` regardless
    # of the real screen — a narrow window can show the desktop layer
    # and vice versa. nil restores the live viewport. Flipping drops
    # the resolve cache exactly like crossing a real breakpoint.
    def forced_media=(size : Tuple(Float64, Float64)?) : Nil
      return if size == @forced_media
      @forced_media = size
      refresh_media_matches
    end

    def forced_media : Tuple(Float64, Float64)?
      @forced_media
    end

    # The viewport media conditions evaluate against: the forced pair
    # when the debug override is on, the live one otherwise.
    private def media_viewport : Tuple(Float64?, Float64?)
      forced = @forced_media
      forced ? {forced[0], forced[1]} : {@viewport_width, @viewport_height}
    end

    # Recompute the per-rule match bits; a flip (a condition crossed)
    # invalidates every cached merge.
    private def refresh_media_matches : Nil
      w, h = media_viewport
      bits = @media_rules.map do |entry|
        entry.cond.matches?(w, h, @pointer_coarse)
      end
      if bits != @media_bits
        drop_resolve_cache!
      end
      @media_bits = bits
    end

    # Media class rules for `path` (entry.path ∈ ancestors-or-self),
    # matching conditions only, declaration order.
    private def merge_media_class(bag : StyleVars, path : String) : Nil
      w, h = media_viewport
      @media_rules.each do |entry|
        next if entry.state
        next unless entry.cond.matches?(w, h, @pointer_coarse)
        bag.merge!(entry.vars) if applies_to?(entry.path, path)
      end
    end

    # Media state rules on top of the state layer.
    private def merge_media_state(bag : StyleVars, path : String,
                                  state : String) : Nil
      w, h = media_viewport
      @media_rules.each do |entry|
        next unless entry.state == state
        next unless entry.cond.matches?(w, h, @pointer_coarse)
        bag.merge!(entry.vars) if applies_to?(entry.path, path)
      end
    end

    # "button" applies to "button" and "sidebar.button"; the reverse
    # does not hold.
    private def applies_to?(entry_path : String, path : String) : Bool
      path == entry_path || path.starts_with?("#{entry_path}.")
    end

    # Introspection: every defined class path, tree order.
    def classes : Array(String)
      @classes.keys.sort
    end

    # Introspection: every defined selector — "class" and "class:state".
    def selectors : Array(String)
      out = [] of String
      @classes.each do |path, cls|
        out << path
        cls.states.each_key { |state| out << "#{path}:#{state}" }
      end
      out.sort
    end

    # Introspection: print the whole tree (classes → states → keys with
    # values) — `puts ctx.stylesheet` or log it to see every key.
    def dump(io : IO) : Nil
      classes.each do |path|
        cls = @classes[path]
        indent = "  " * (path.split('.').size - 1)
        io << indent << path.split('.').last << '\n'
        dump_vars(io, cls.vars, indent + "  ")
        cls.states.each do |state, vars|
          io << indent << "  :" << state << '\n'
          dump_vars(io, vars, indent + "    ")
        end
      end
    end

    def to_s(io : IO) : Nil
      dump(io)
    end

    # The "user-agent stylesheet" lives in `default_theme.cr`
    # (`DefaultTheme`) — the complete default theme (base palette +
    # element class rules) is defined there.

    private def dump_vars(io : IO, vars : StyleVars, indent : String) : Nil
      vars.keys.sort.each do |key|
        # Canonical CSS spelling (the ecss v2 key table) — `padding-top`,
        # not `padding.top`; engine-specific keys stay as-is.
        io << indent << Ecss.css_key(key) << ": " << format_value(vars[key]) << '\n'
      end
    end

    private def format_value(v : StyleValue) : String
      case v
      when Color32
        sprintf("#%02x%02x%02x%02x", v.r.to_i, v.g.to_i, v.b.to_i, v.a.to_i)
      else
        v.to_s
      end
    end

    # "sidebar.tab" → ["sidebar", "sidebar.tab"].
    private def ancestors(path : String) : Array(String)
      parts = path.split('.')
      parts.each_with_index.map { |_, i| parts[0..i].join('.') }.to_a
    end

    # "sidebar.tab:hover" → {"sidebar.tab", "hover"}; "sidebar::after"
    # → {"sidebar", "after"} — a pseudo-ELEMENT state (the synthetic
    # box `Ui#box` paints against its own rect — `.switch::after`'s
    # knob); single-`:` spellings stay pseudo-class states
    # (`:hover`, `:last-child`). The ONE selector splitter of the
    # cascade (the ecss `Doc` delegates here — no parallel
    # implementation).
    #
    # CSS-style leading dots (`.card`, `.card.label`, `.card:hover`) are
    # accepted: the cascade keys classes WITHOUT the dot, so a
    # CSS-shaped stylesheet loads unchanged. Inner dots stay — they are
    # the scope separator (`card.label` = the label scoped to `card`).
    def self.split_selector(selector : String) : {String, String?}
      if (i = selector.rindex("::"))
        path, state = selector[0...i], selector[(i + 2)..]
      elsif (i = selector.rindex(':'))
        path, state = selector[0...i], selector[(i + 1)..]
      else
        path, state = selector, nil
      end
      path = path[1..] if path.starts_with?('.')
      {path, state}
    end

    # --- @keyframes (plans/NativeHTML.md §7) --------------------------
    #
    # A named track of keyframe stops; rules reference it through the
    # `animation:*` keys and widgets overlay the interpolated values
    # on top of the cascade (see `Widget#vars_for`).

    # Define a track by named stops ("from"/"to"/"N%" — from = 0%,
    # to = 100%). Redefining a name replaces it whole.
    def keyframes(name : String, frames : Hash(String, StyleVars)) : self
      @keyframes[name] = KeyframeTrack.new(name, frames)
      self
    end

    # The ecss path: an already-built track (Doc keeps them parsed).
    def keyframes(name : String, track : KeyframeTrack) : self
      @keyframes[name] = track
      self
    end

    def keyframe_track?(name : String) : KeyframeTrack?
      @keyframes[name]?
    end

    # Drop a track; returns the previous one (the ecss un-apply
    # journal restores it). Tracks never feed #resolve, so no cache
    # invalidation is needed.
    def remove_keyframes(name : String) : KeyframeTrack?
      @keyframes.delete(name)
    end

    # Introspection: every defined track name.
    def keyframe_names : Array(String)
      @keyframes.keys.sort
    end
  end

  # One `@keyframes` track: stops at normalized positions (0.0..1.0)
  # with a StyleVars bag each, sorted by position. Interpolation at
  # `#vars_at`: colors and numbers lerp, everything else switches at
  # the halfway point (CSS discrete animation).
  class KeyframeTrack
    getter name : String
    getter stops : Array({Float64, StyleVars})

    def initialize(@name : String, frames : Hash(String, StyleVars))
      @stops = frames.map do |key, vars|
        pos = case key.downcase
              when "from", "0%"   then 0.0
              when "to", "100%"   then 1.0
              else
                raw = key.rstrip('%')
                (raw.to_f64? || -1.0) / 100.0
              end
        {pos, vars}
      end.select { |pos, _| pos >= 0.0 && pos <= 1.0 }
        .sort_by(&.[0])
    end

    def any? : Bool
      !@stops.empty?
    end

    # The interpolated vars at track position `t` (clamped to 0..1).
    def vars_at(t : Float64) : StyleVars
      bag = StyleVars.new
      return bag if @stops.empty?
      return bag.merge!(@stops.first[1]) if t <= 0.0 || @stops.size == 1
      return bag.merge!(@stops.last[1]) if t >= 1.0
      hi_idx = @stops.index { |pos, _| pos > t } || (@stops.size - 1)
      lo = @stops[{hi_idx - 1, 0}.max]
      hi = @stops[hi_idx]
      span = hi[0] - lo[0]
      u = span > 0.0 ? (t - lo[0]) / span : 1.0
      (lo[1].keys | hi[1].keys).each do |key|
        a = lo[1][key]?
        b = hi[1][key]?
        bag[key] = Egui::Keyframes.interpolate(a, b, u)
      end
      bag
    end
  end

  # The `animation:*` rule vocabulary: what a class rule declares to
  # play a @keyframes track (durations in the rule are milliseconds).
  module Keyframes
    record Eval, running : Bool, progress : Float64?

    # One animation declaration, parsed off a rule's vars. Value
    # equality — the per-id runner restarts when the spec changes
    # (a re-declared duration or easing restarts the track, like a
    # CSS animation name/duration change does).
    struct Spec
      getter name : String
      getter duration : Float64 # seconds
      getter delay : Float64    # seconds
      getter iterations : Float64 # -1 = infinite
      getter direction : String   # normal|reverse|alternate|alternate-reverse
      getter paused : Bool
      getter easing : String?

      def initialize(@name, @duration, @delay, @iterations, @direction,
                     @paused, @easing)
      end

      # Value equality IGNORING the play state and the easing curve —
      # toggling `animation.play_state` (or retuning the curve) must
      # not restart the run; only name/timing/direction changes do
      # (CSS semantics).
      def same_run?(other : self) : Bool
        name == other.name && duration == other.duration &&
          delay == other.delay && iterations == other.iterations &&
          direction == other.direction
      end

      # nil when the rule declares no animation. The `animation`
      # shorthand speaks the CSS grammar — "<name> <duration>
      # <easing> <delay> <iterations> <direction> <fill-mode>
      # <play-state>", tokens in any order (times pair up as duration
      # then delay, keywords match by name, the first unmatched token
      # names the track); `animation: none` declares NO animation.
      # `animation.<key>` entries refine and override it.
      DIRECTIONS = {"normal", "reverse", "alternate", "alternate-reverse"}
      EASINGS    = {"linear", "ease", "ease-in", "ease-out", "ease-in-out",
                    "step-start", "step-end"}

      def self.from_vars(vars : StyleVars) : Spec?
        if (sh = vars.str?("animation")) && sh.strip == "none"
          return nil
        end
        name = vars.str?("animation.name")
        duration = duration_of(vars["animation.duration"]?)
        delay = duration_of(vars["animation.delay"]?)
        iterations : Float64? = nil
        direction : String? = nil
        easing : String? = vars.str?("animation.easing")
        paused = vars.str?("animation.play_state") == "paused"
        if (shorthand = vars.str?("animation"))
          times = [] of Float64
          shorthand.split.each do |tok|
            if (d = parse_duration(tok))
              times << d
            elsif tok == "infinite"
              iterations = -1.0
            elsif tok.matches?(/^\d+(\.\d+)?$/)
              iterations = tok.to_f64
            elsif DIRECTIONS.includes?(tok)
              direction = tok
            elsif EASINGS.includes?(tok)
              easing = tok
            elsif tok == "paused"
              paused = true
            elsif tok == "running"
              paused = false
            elsif {"none", "forwards", "backwards", "both"}.includes?(tok)
              # fill-mode keywords — fill-mode is "none" here, skipped
            elsif name.nil? || name.empty?
              name = tok
            end
          end
          duration = times[0]? || duration
          delay = times[1]? || delay
        end
        return nil if name.nil? || name.empty?
        it = iterations
        if it.nil?
          v = vars["animation.iterations"]?
          it = if v.is_a?(String) && v == "infinite"
                 -1.0
               else
                 case v
                 when String then v.to_f64? || 1.0
                 when Float64 then v
                 when Int32 then v.to_f64
                 else 1.0
                 end
               end
        end
        new(name,
          (duration || 0.0) / 1000.0,
          (delay || 0.0) / 1000.0,
          it,
          direction || vars.str?("animation.direction") || "normal",
          paused,
          easing)
      end

      # "300ms"/"2s"/"300" → milliseconds; nil when absent/unknown.
      private def self.parse_duration(token : String?) : Float64?
        return nil if token.nil? || token.empty?
        t = token.downcase
        if t.ends_with?("ms")
          t[0...-2].to_f64?
        elsif t.ends_with?('s')
          (t[0...-1].to_f64? || return nil) * 1000.0
        else
          t.to_f64?
        end
      end

      private def self.duration_of(v : StyleValue?) : Float64?
        case v
        when String then parse_duration(v)
        when Float64 then v
        when Int32 then v.to_f64
        else nil
        end
      end
    end

    # Interpolate one key between stops: colors and numbers lerp,
    # other values switch at the halfway point (CSS discrete
    # animation). A key present on ONE stop snaps to it at u >= 0.5.
    def self.interpolate(a : StyleValue?, b : StyleValue?,
                         u : Float64) : StyleValue
      case {a, b}
      when {Color32, Color32} then a.lerp(b, u)
      when {Float64, Float64} then a + (b - a) * u
      when {Int32, Int32}     then (a + (b - a) * u).round.to_i32
      when {StyleLength, StyleLength}
        # Unit lengths lerp numerically, unit kept ("-42%" → "100%"
        # animates through every percent in between — the
        # indeterminate-bar margin carrier). Mixed units stay discrete.
        if a.unit == b.unit
          StyleLength.new(a.value + (b.value - a.value) * u, a.unit)
        else
          u < 0.5 ? a : b
        end
      when {CornerRadii, CornerRadii}
        # Per-corner rounding lerps corner-wise (a `rounding` key
        # animating between two border-radius shorthands).
        CornerRadii.new(a.top_left + (b.top_left - a.top_left) * u,
          a.top_right + (b.top_right - a.top_right) * u,
          a.bottom_right + (b.bottom_right - a.bottom_right) * u,
          a.bottom_left + (b.bottom_left - a.bottom_left) * u)
      when {CssTransform, CssTransform}
        # A `transform` key animating entry-wise (rotate/translate/
        # scale — see CssTransform#lerp; different shapes switch).
        a.lerp(b, u)
      else
        u < 0.5 ? (a || b).not_nil! : (b || a).not_nil!
      end
    end
  end
end
