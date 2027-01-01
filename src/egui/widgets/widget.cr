# Port of egui `Widget` trait (egui_upstream/crates/egui/src/ui.rs:
# `pub trait Widget { fn ui(self, ui: &mut Ui) -> Response; }`).
#
# In Crystal this is a module with an abstract method; `Ui#add`
# (`ui.add(widget)` upstream) dispatches through it.
#
# The module also carries the styling and identity plumbing shared by
# every widget:
#
# * identity — an optional explicit id (`Button.new("OK", id: "save")`
#   or `.with_id("save")`), claimed per frame (a duplicate raises
#   `Egui::DuplicateWidgetIdError`); without one the widget keeps its
#   stable hierarchy-derived auto id (displayed as a random-looking
#   6-char name, `Id#short_label` — every widget HAS an id, so the
#   inspector can address any of them);
# * style — `#style` collects a `WidgetStyle` (nilable fields — nil =
#   inherit the theme), `effective_style` runs the full cascade
#   theme → class rules → inline `#style` → per-element inspector
#   override, and `#background_color` resolves the state-scoped
#   `background` key (element → inline → class → theme slots);
# * introspection — `#style_properties` declares which `StyleVars`
#   keys the widget actually reads; the inspector (and nothing else)
#   builds its editors from these declarations. An empty list means
#   "this widget reads no style keys".

module Egui
  module Widget
    abstract def ui(ui : Ui) : Response

    # Style keys the ENGINE machinery reads from any widget's bag
    # regardless of #style_properties: the Ui#box chrome
    # (background/stroke/rounding), the box model (padding/margin),
    # responsive sizing, the text plumbing and the animation family.
    # Everything else a bag may legally carry must be DECLARED in the
    # widget's #style_properties (that list is also the inspector's
    # editor set — an undeclared key would be uneditable AND unread).
    # A bag key outside both sets is dead weight — a typo or another
    # widget kind's property — warned once per key by
    # #warn_unread_style_keys.
    ENGINE_STYLE_KEYS = {
      # box chrome (Ui#box / placed_box / background paint)
      "background", "background2", "background-gradient",
      "rounding", "cursor", "visible", "opacity", "z", "z-index",
      "transform", "transform-origin", "blur",
      # border family (per-side spellings via the prefix set below)
      "stroke", "stroke_width",
      # responsive sizing (Widget#styled_size)
      "width", "height", "min_width", "min_height", "max_width",
      "max_height", "aspect_ratio",
      # animation / transition family
      "transition", "easing", "animation", "appear", "anchor",
      # layout keys (Ui#box flow)
      "overflow", "position", "flex-direction", "flex-wrap",
      "justify-content", "align-items", "align-content", "gap", "columns",
      # box model
      "padding", "margin",
      # text plumbing (StyleProps.textlike vocabulary — many widgets
      # read these without declaring them)
      "font_size", "font_family", "font_weight", "font_style",
      "text_color", "letter_spacing", "word_spacing", "text_transform",
      "text_decoration", "text_overflow", "text_align",
    }

    # Family spellings with a per-side/per-key suffix ("padding.top",
    # "transition.width", "before.shadow.color"): the token before the
    # first dot names the family.
    ENGINE_STYLE_KEY_PREFIXES = {"padding", "margin", "stroke",
      "stroke_width", "shadow", "transition", "animation",
      "before", "after"}

    @style_override : WidgetStyle?
    @id_name : String?
    @part_name : String?

    # Give the widget an explicit id (builder form of the `id:`
    # constructor parameter). Explicit ids are claimed once per frame —
    # a second widget claiming the same name raises.
    def with_id(name : String) : self
      @id_name = name
      self
    end

    # The explicit id name, if the widget was given one (nil = auto id).
    def id_name : String?
      @id_name
    end

    # CSS-like class this widget styles under in the global
    # `StyleSheet` (nil = not registered yet). Widgets adopt the class
    # system gradually; see `Button` and `containers/sidebar.cr` for
    # the reference wiring (base + state overlays).
    #
    # Class-level declaration spelling (macro, Rails `layout` style):
    # `style "card-tight"` / `style :card_tight` — expands to this
    # method, so the two spellings are interchangeable. Literal only;
    # a class picked at runtime (state-dependent variants) still
    # overrides the method.
    macro style(name)
      {% unless name.is_a?(StringLiteral) || name.is_a?(SymbolLiteral) || name.is_a?(NilLiteral) %}
        {% raise "style expects a String or Symbol literal (style \"card-tight\" / style :card_tight), got: #{name}" %}
      {% end %}
      def style_class : String?
        {{ name.is_a?(NilLiteral) ? nil : name.id.stringify }}
      end
    end

    def style_class : String?
      nil
    end

    # The stylable properties of THIS widget kind: the `StyleVars`
    # keys its `#ui` actually reads, declared here — not hardcoded in
    # the inspector. `StyleProps.textlike` / `.buttonlike` provide the
    # common sets. An empty list (the default) means the widget reads
    # no style keys and the inspector shows it as non-stylable.
    # The list doubles as the applicability vocabulary: an ecss key
    # outside it AND outside ENGINE_STYLE_KEYS is unread by this
    # widget and warned to the console (see #warn_unread_style_keys)
    # — every key the #ui reads should be declared here.
    def style_properties : Array(StyleProp)
      [] of StyleProp
    end

    # Short human label for the inspector (the button's text, a
    # label's text…); nil = no meaningful label.
    def inspector_label : String?
      nil
    end

    # The kind name shown in the inspector («Button», «Tab»…) — the
    # class name by default; `StyledPart` stand-ins override it with
    # their site-specific kind.
    def inspector_kind : String
      {{ @type.name.split("::").last }}
    end

    # The `inspecting` debug state: a translucent blue overlay painted
    # OVER this widget's drawing (Context#paint_inspecting_overlays at
    # end_frame) — " подсветить где этот виджет вообще находится".
    # Immediate-mode: the flag is per-instance per-frame, set on the
    # widget you build (`Label.new(...).tap(&.inspecting = true)`); the
    # CROSS-FRAME persistent twin (what the states panel's row pick
    # writes) is Context#set_inspecting, keyed by widget id.
    property? inspecting : Bool = false

    # Customize this widget's style; nil fields keep the theme value:
    #
    #   Button.new("OK").style { |s| s.fill = Color32.rgb(180, 40, 40) }
    def style(& : WidgetStyle ->) : self
      ws = (@style_override ||= WidgetStyle.new)
      yield ws
      self
    end

    # Name this widget's slot inside its container's style scope (see
    # `Ui#with_style_scope`): inside scope "sidebar" a
    # `Button.new("✕").part("close")` styles under BOTH "button" and
    # "sidebar.close" (a nameless widget uses its base class name:
    # "sidebar.button"). The scoped path is more specific and wins
    # per key.
    def part(name : String) : self
      @part_name = name
      self
    end

    # Retained paint (see paint_cache.cr): the id this frame's
    # #resolve_id WILL return, computed WITHOUT side effects — no id
    # claiming, no child-counter advance. Ui#add uses it to gate and
    # key the paint cache before the widget runs.
    def cache_id(ui : Ui) : Id
      if (name = @id_name)
        Id.from(name)
      else
        ui.peek_next_widget_id
      end
    end

    # Retained paint: the widget's memoization key — nil (the default)
    # opts out. Everything the widget's PAINT depends on must fold in:
    # content fields, the resolved style bags (pass the StyleVars
    # OBJECTS — their identity already encodes class set + state +
    # rule revisions) and the constraints it laid out under. Ui#add
    # adds the id, focus flag, font scale and ppp on top; hover and
    # active state enter through the state bag's identity. The return
    # is an already-folded UInt64 hash — the Ui-level wrapper then
    # hashes only the small outer tuple, not the whole nested key
    # (halves the per-widget key cost on hot paths).
    def paint_cache_key(ui : Ui)
      nil
    end

    # Called after a cache HIT replayed this widget's recorded paint:
    # re-run the side effects #ui would have done besides painting
    # (Button re-sets its hover cursor). Response is the fresh verdict
    # from the replayed interact registration.
    def cache_replay(ui : Ui, response : Response) : Response
      response
    end

    # CSS `margin` the widget reserves in the flow (see
    # Ui#reserve_flow_margin): nil (the default) = no margin keys, the
    # plain default gap. Margin-aware widgets override it (Label); the
    # retained-paint REPLAY path reads it too — Widget#ui never runs
    # there, so without this hook a cached frame would lose the
    # widget's flow margins.
    def flow_margin(ui : Ui) : StyleBox?
      nil
    end

    # The widget's id for this frame: the explicit one (claimed — a
    # duplicate raises) or the stable auto id. Widgets call this
    # instead of `ui.next_widget_id` directly.
    protected def resolve_id(ui : Ui) : Id
      if (name = @id_name)
        id = Id.from(name)
        ui.ctx.claim_widget_id(id, name, self.class.name)
        id
      else
        ui.next_widget_id
      end
    end

    # The class paths this widget styles under, least specific first:
    # the base `style_class` plus — inside a style scope
    # (`Ui#with_style_scope`) — the scoped path "{scope}.{part}"
    # ("button" → ["button", "sidebar.button"]). `#part` names the
    # scope segment explicitly; nil uses the base class name. Empty
    # when the widget has no class at all.
    #
    # `element_class` — the widget's OWN class (HTML `class=` on the
    # element, exml `<button class="buy">`): a bare rule name appended
    # LAST, the most specific layer before states. HTML parity: an
    # element class beats the ancestor scope for the same key. A
    # space-separated list (`class="btn primary"`) splits — every
    # class, the sorted combo and the tag+class forms join the chain
    # (`class_paths`); the rule side matches `.btn`, `.primary`,
    # `.btn.primary` and `button.btn` alike (CssSelector compiles the
    # compound the same way). The list may also carry `[attr=value]`
    # tokens (the exml data-* bridge): they expand into
    # attr-suffixed paths after the plain forms — `.buy` still matches,
    # `.buy[data-state=on]` additionally (ECSS_v2.md §2.1).
    property element_class : String? = nil

    # Интерн-кэш цепочек классов: immediate mode создаёт виджеты заново
    # каждый кадр, но их цепочки — маленькое множество, определяемое
    # разметкой (класс × scope × part × element_class). Кэш возвращает
    # ОБЩИЙ массив: ни Array, ни интерполированные строки на кадр не
    # аллоцируются (было 2–4 вызова на виджет на кадр = 8–12 Arrays +
    # ~6 строк × N). КОНТРАКТ: возвращаемый массив иммутабелен — только
    # чтение (все потребители: vars_for / resolve_chain / inspector
    # meta — читают, не мутируют). Attr-токены в element_class несут
    # интерполированные значения (data-state="{…}"): словарь состояний
    # мал, но неограниченных значений быть не должно — после CAP
    # attr-цепочки считаются без кэширования.
    private CLASS_PATHS_CACHE = {} of {String?, String?, String?, String?} => Array(String)
    private CLASS_PATHS_ATTR_CAP = 8192

    protected def class_paths(scope : String?) : Array(String)
      base = style_class
      part = @part_name || base
      ec = element_class
      key = {base, (scope.nil? || scope.empty?) ? nil : scope, part,
             (ec.nil? || ec.empty?) ? nil : ec}
      if (cached = CLASS_PATHS_CACHE[key]?)
        return cached
      end
      # v2 class lists (ECSS_v2.md §2.1): style_class/element_class may
      # carry a space-separated HTML class list (`class="a b"` on the
      # exml element). Tokens split; the SORTED combo ("a.b") and the
      # tag+class forms join the chain — sorting is canonical on BOTH
      # sides (CssSelector compiles `.a.b` sorted), so they meet on one
      # path string. A single-token base/part behaves exactly as v1.
      # `[attr=value]` tokens (the data-* bridge) stay OUT of the plain
      # forms and expand after them (CssSelector.attr_forms — the one
      # expansion the rule side compiles against).
      base_tokens = base ? base.split(' ').reject(&.empty?) : [] of String
      ec_tokens = ec ? ec.split(' ').reject(&.empty?) : [] of String
      ec_attr_tokens = ec_tokens.select(&.includes?('['))
      ec_tokens = ec_tokens.reject(&.includes?('['))
      ec_tokens.sort!
      part_tokens = part ? part.split(' ').reject(&.empty?) : [] of String
      base_token = base_tokens.size == 1 ? base_tokens.first : nil

      paths = [] of String
      paths << base_token if base_token
      if (s = key[1]) && !part_tokens.empty?
        # Two scoped spellings, least specific first (later chain
        # entries win per key — resolve_chain):
        #   "{nearest}.{part}" — CSS descendant semantics ("a.b" +
        #   "label" → "b.label"): a nested element's class pairs with
        #   its immediate container's class, at any depth.
        #   "{scope}.{part}" — the FULL chain ("video" + "slider"
        #   scope + part "seek" → "video.slider.seek"): what apps
        #   register for nested widget scopes (the video app's
        #   seek/volume rules) — the most specific spelling wins.
        #   A dotted path through #resolve_scoped lets every PREFIX
        #   pass only the INHERITED keys, so deep chains cannot leak
        #   box keys from outer scopes.
        # Both stay in the chain so either rule spelling matches. A
        # multi-token part (a class-list base inside a scope) gets the
        # per-token and combo spellings of the same forms.
        nearest_prefix = s.split('.').last
        part_tokens.each do |p|
          nearest = "#{nearest_prefix}.#{p}"
          paths << nearest unless paths.includes?(nearest)
        end
        if part_tokens.size > 1
          combo = part_tokens.sort.join('.')
          paths << "#{nearest_prefix}.#{combo}" unless paths.includes?("#{nearest_prefix}.#{combo}")
        end
        part_tokens.each do |p|
          scoped = "#{s}.#{p}"
          paths << scoped unless paths.includes?(scoped)
        end
        if part_tokens.size > 1
          combo = part_tokens.sort.join('.')
          scoped = "#{s}.#{combo}"
          paths << scoped unless paths.includes?(scoped)
        end
      end
      # A multi-class base (a `class="a b"` box) is its own element's
      # class list: singles first, then the combo (more specific).
      if base_tokens.size > 1
        base_tokens.each { |t| paths << t unless paths.includes?(t) }
        combo = base_tokens.sort.join('.')
        paths << combo unless paths.includes?(combo)
      end
      # The element-class expansion, ordered by growing specificity
      # (per-key later wins in resolve_chain): `.a`, `.b`, `.a.b`,
      # `button.a`, `button.a.b`, then the scoped forms `.card .a`,
      # `.card button.a` (the most specific — matches CSS, where
      # `.card .buy` outranks `button.buy` and `.buy`).
      unless ec_tokens.empty?
        ec_tokens.each { |t| paths << t unless paths.includes?(t) }
        ec_combo = ec_tokens.join('.')
        if ec_tokens.size > 1
          paths << ec_combo unless paths.includes?(ec_combo)
        end
        if base_token
          ec_tokens.each { |t| paths << "#{base_token}.#{t}" }
          if ec_tokens.size > 1
            paths << "#{base_token}.#{ec_combo}"
          end
        end
        if (s = key[1])
          nearest_prefix = s.split('.').last
          ec_tokens.each do |t|
            paths << "#{nearest_prefix}.#{t}" unless paths.includes?("#{nearest_prefix}.#{t}")
            paths << "#{s}.#{t}" unless paths.includes?("#{s}.#{t}")
          end
          if ec_tokens.size > 1
            paths << "#{nearest_prefix}.#{ec_combo}"
            paths << "#{s}.#{ec_combo}"
          end
          if base_token
            ec_tokens.each do |t|
              paths << "#{nearest_prefix}.#{base_token}.#{t}"
              paths << "#{s}.#{base_token}.#{t}"
            end
            if ec_tokens.size > 1
              paths << "#{nearest_prefix}.#{base_token}.#{ec_combo}"
              paths << "#{s}.#{base_token}.#{ec_combo}"
            end
          end
        end
      end
      # The attribute-suffixed forms of every plain path above (the
      # data-* bridge): bare `[a=v]` first, then each path with the
      # suffixes — the rule side compiles the same spellings
      # (CssSelector.attr_forms). The plain forms stay: an attr rule
      # ADDS a condition, it does not replace the class rules.
      unless ec_attr_tokens.empty?
        paths.concat(CssSelector.attr_forms(paths, ec_attr_tokens))
      end
      # Attr-carrying keys hold interpolated values — cache while the
      # vocabulary stays small, compute past the cap (a boundless slot
      # value must not grow the intern forever).
      unless ec_attr_tokens.empty? && CLASS_PATHS_CACHE.size >= CLASS_PATHS_ATTR_CAP
        CLASS_PATHS_CACHE[key] = paths
      end
      paths
    end

    # The widget's live class chain (base + scoped path) for the
    # inspector meta — reads the Context's scope mirror because
    # paint-in-place parts have no Ui at record time (the mirror is
    # kept equal to the Ui's scope by `Ui#with_style_scope`).
    def style_classes(ctx : Context) : Array(String)
      class_paths(ctx.current_style_scope)
    end

    # The merged raw-key vars of this widget's class chain (#
    # class_paths) with the optional state overlay and the per-element
    # inspector override merged ON TOP (into a copy — the sheet's
    # resolved bags are shared caches, read-only; the element layer is
    # state-keyed, base keys under the state overlay). Without an
    # override the cached shared bag comes back as-is, so widgets pay
    # nothing extra until the inspector actually touches them. Widgets
    # read their raw keys (`padding`, `rounding`, `shadow.*`, …)
    # through here — the chain (base class + style scope) is derived,
    # never hardcoded at the call site.
    # PUBLIC: app code outside the widget (a custom `widget` handler
    # attaching an icon) resolves through the SAME chain the paint
    # will use — e.g. an icon tint that follows the cascade's
    # text_color instead of a hardcoded color.
    def style_vars(ui : Ui, id : Id, state : String? = nil) : StyleVars
      vars_for(ui, id, class_paths(ui.style_scope), state)
    end

    # Explicit-path variant for sites that resolve one known class
    # path (a container's own root keys) — same per-element layer on
    # top as #style_vars.
    protected def style_vars_for(ui : Ui, id : Id, class_path : String?,
                                 state : String? = nil) : StyleVars
      vars_for(ui, id, class_path ? [class_path] : [] of String, state)
    end

    # The cascaded `background-gradient` (class rules + element
    # override + keyframes, state-scoped like `background` — see
    # #style_vars). nil = the plain fill path. NOT transition-animated
    # in v1: a state switch snaps to the new gradient (animating a
    # stop list is interpolation of variable-length structures —
    # deferred until the transition engine grows it).
    protected def background_gradient?(ui : Ui, id : Id,
                                       state : String?) : Gradient?
      style_vars(ui, id, state).gradient?("background-gradient")
    end

    private def vars_for(ui : Ui, id : Id, paths : Array(String),
                         state : String?) : StyleVars
      # Touch devices have no hover (Этап 6 of
      # plans/responsive-mobile.md): `:hover` overlays read as the
      # base state, so a finger tap leaves no stuck highlight.
      state = nil if state == "hover" && ui.ctx.pointer_coarse?
      # CSS `.tile:hover .tile-name`: a hovered scoped ancestor box
      # (Ui#box with a `:hover` rule — ids ride the Ui) flips the
      # whole subtree's state layer to `hover` — a containment-hover,
      # like the browser's. Own interaction state (a hovered button)
      # wins over the ambient one.
      scope_hovered = false
      if state.nil? && !ui.ctx.pointer_coarse? &&
         !(ids = ui.scope_hover_ids).empty? &&
         ids.any? { |i| ui.ctx.memory.box_hover?(i) }
        scope_hovered = true
      end
      bag = if scope_hovered
              ui.ctx.stylesheet.resolve_chain_hover(paths, ui.style_scope)
            else
              case paths.size
              when 0 then StyleVars.new
              when 1 then ui.ctx.stylesheet.resolve(paths.first, state)
              else        ui.ctx.stylesheet.resolve_chain(paths, state)
              end
            end
      bag = merge_element_override(ui.ctx, id, state, bag)
      bag = apply_keyframes(bag, ui, id)
      warn_unread_style_keys(bag, paths)
      bag
    end

    # Console warning for style keys nobody will read: the resolved
    # bag of this widget's class chain carries a key that neither the
    # engine machinery (ENGINE_STYLE_KEYS) nor this widget's
    # #style_properties declare — a typo ("meta_colr") or another
    # widget kind's property ("chip_size" on a Button). The
    # declaration applies to nothing and is silently ignored today;
    # now it says so, once per key (StyleVars#style_check_pending?
    # makes the check free after the first frame — resolved bags are
    # shared caches; `memo_kind: nil` opts out for StyledPart, whose
    # declarations vary per site).
    protected def warn_unread_style_keys(bag : StyleVars,
                                         paths : Array(String),
                                         memo_kind : String? = self.class.name) : Nil
      return if bag.empty?
      if (kind = memo_kind)
        return unless bag.style_check_pending?(kind)
      end
      declared = style_properties.map(&.key)
      bag.each_key do |key|
        next if declared.includes?(key)
        next if ENGINE_STYLE_KEYS.includes?(key)
        if (dot = key.index('.'))
          next if ENGINE_STYLE_KEY_PREFIXES.includes?(key[0...dot])
        end
        rule = paths.last? || "?"
        Egui.warn_style_once("#{rule}:#{key}",
          "rule '#{rule}' sets '#{key}' but widget '#{inspector_kind}' " \
          "has no such style property — the declaration is ignored")
      end
    end

    # The ONE per-element overlay merge (id rules over the class bag,
    # state value over base) — shared by `Widget#style_vars` and the
    # paint-in-place `StyledPart`s so both stack the layers identically.
    protected def merge_element_override(ctx : Context, id : Id,
                                         state : String?,
                                         bag : StyleVars) : StyleVars
      if (ov = ctx.id_style_state_vars(id, state))
        merged = StyleVars.new
        merged.merge!(bag)
        merged.merge!(ov)
        merged
      else
        bag
      end
    end

    # --- @keyframes (plans/NativeHTML.md §7) --------------------------
    #
    # A rule playing an `animation:*` overlays the track's
    # interpolated values on top of its class+id layers (the resolved
    # bag is cached, so the overlay goes onto a fresh copy — the
    # per-frame interpolation never poisons the cache). The inline
    # `#style` layer still outranks the overlay (a deliberate
    # deviation from CSS, where animations sit above normal inline
    # declarations — SPEC.md §5). `prefers-reduced-motion` skips the
    # overlay entirely. fill-mode is "none": during the delay and
    # after a finite run finishes, the base cascade values apply.
    private def apply_keyframes(bag : StyleVars, ui : Ui, id : Id) : StyleVars
      return bag if ui.ctx.reduced_motion?
      spec = Keyframes::Spec.from_vars(bag)
      return bag unless spec
      track = ui.ctx.stylesheet.keyframe_track?(spec.name)
      return bag unless track && track.any?
      ev = ui.ctx.memory.keyframe_anims.evaluate(id, spec, ui.ctx.input.time)
      ui.ctx.request_repaint if ev.running
      prog = ev.progress
      return bag unless prog
      overlay = track.vars_at(prog)
      return bag if overlay.empty?
      merged = StyleVars.new
      merged.merge!(bag)
      merged.merge!(overlay)
      merged
    end

    # Style-driven sizing (plans/responsive-mobile.md Этап 2): apply
    # the cascade's `width`/`min_width`/`max_width` (and the height
    # trio) to the widget's natural size. `width` overrides the axis
    # (content still centers inside), `min_*` floors, `max_*` caps;
    # values resolve through `StyleVars#length_px` — plain numbers are
    # points, `%` is the containing Ui, `vw/vh/vmin/vmax` the viewport,
    # `rem` the root font. Returns `natural` unchanged when no size
    # key is set; percent heights in unbounded regions stay unset (the
    # natural size applies). The allocation max-size rule clamps the
    # result to the region, so an oversized percent can never push
    # past the parent.
    protected def styled_size(natural : Vec2, vars : StyleVars,
                              ui : Ui, id : Id? = nil) : Vec2
      Vec2.new(
        styled_axis(natural.x, vars, ui, :x, id),
        styled_axis(natural.y, vars, ui, :y, id))
    end

    private def styled_axis(natural : Float64, vars : StyleVars, ui : Ui,
                            axis : Symbol, id : Id?) : Float64
      key = axis == :x ? "width" : "height"
      if (target = vars.length_px?(key, ui, axis))
        # An EXPLICIT size key: animate towards the new target when a
        # `transition` is declared (natural-size changes never
        # animate — CSS semantics; only declared properties do).
        v = id ? transition_scalar(key, target, vars, ui, id) : target
      else
        v = natural
      end
      if (mn = vars.length_px?("min_#{key}", ui, axis))
        v = {v, mn}.max
      end
      if (mx = vars.length_px?("max_#{key}", ui, axis))
        v = {v, mx}.min
      end
      v
    end

    # The class vars of this widget (class chain + element override),
    # sized with #styled_size — the one-liner first-wave widgets call
    # right before allocating.
    protected def styled_size(natural : Vec2, ui : Ui, id : Id) : Vec2
      styled_size(natural, style_vars(ui, id), ui, id)
    end

    # --- cascade transitions (plans/animations.md Ур.1) --------------
    #
    # `transition.<key>: <ms>` (or the `transition: <ms>` shorthand
    # for every key) animates a style value towards its new cascade
    # target. Duration in milliseconds; absent/0 = snap.

    # The declared transition duration for `key` in milliseconds
    # (0.0 = not transitioned). Per-key beats the shorthand.
    protected def transition_ms?(key : String, vars : StyleVars) : Float64
      (vars.f64?("transition.#{key}") || vars.f64?("transition") ||
       0.0).clamp(0.0, 10_000.0)
    end

    # The named easing curve for `key` (`easing.<key>` beats the
    # `easing` shorthand; nil = smoothstep). Values are quoted
    # strings: `easing.background: "ease-out"`.
    protected def transition_easing?(key : String, vars : StyleVars) : String?
      vars.str?("easing.#{key}") || vars.str?("easing")
    end

    # The declared spring spec for `key` (nil = the easing path
    # above): the `spring(…)` transition value — `transition.<key>:
    # spring(bouncy)` beats the `transition: spring(bouncy)` shorthand
    # (plans/NATIVE_HTML_DEMO.md §3.2). The vars carry the canonical
    # spelling as a String; numbers (the ms form) parse as nil. The
    # compound shorthand (`transition: width spring(…)`, which the
    # ecss parser rewrites to the per-key form) works here too, so
    # programmatic rules can use the same spelling.
    protected def transition_spring?(key : String,
                                     vars : StyleVars) : Spring::Spec?
      raw = vars.str?("transition.#{key}") || vars.str?("transition")
      return nil unless raw
      if (split = Spring::Spec.split_shorthand(raw)) && split[0] == key
        raw = split[1]
      end
      Spring::Spec.parse?(raw)
    end

    protected def transition_color(key : String, target : Color32,
                                   vars : StyleVars, ui : Ui,
                                   id : Id) : Color32
      if (spring = transition_spring?(key, vars))
        return ui.ctx.animate_style_color(id, key, target, 0.0,
          spring: spring)
      end
      ui.ctx.animate_style_color(id, key, target, transition_ms?(key, vars),
        transition_easing?(key, vars))
    end

    protected def transition_scalar(key : String, target : Float64,
                                     vars : StyleVars, ui : Ui,
                                     id : Id) : Float64
      if (spring = transition_spring?(key, vars))
        return ui.ctx.animate_style_scalar(id, key, target, 0.0,
          spring: spring)
      end
      ui.ctx.animate_style_scalar(id, key, target, transition_ms?(key, vars),
        transition_easing?(key, vars))
    end

    # The cascade's explicit value for `key` at this state, resolved
    # through the ONE layer order every key shares (the NativeHTML
    # cascade contract — the order never depends on the key):
    #
    #   1. the inline `#style` override (flat — CSS `style="…"`
    #      semantics: inline beats `:hover`);
    #   2. the per-element inspector override (`id_style_state_vars`,
    #      state value over base);
    #   3. the class chain's rules (`StyleSheet#resolve_chain`) — a
    #      `:hover`/`:active` rule beats the class base value, a
    #      scoped path beats the base class.
    # nil when only the theme slot applies — `#background_color` adds
    # the theme fallback and the `transition` animation for the
    # `background` key, callers add their own slot fallbacks.
    protected def cascade_color?(key : String, ui : Ui, id : Id,
                                 state : String?) : Color32?
      if (inline = inline_style_color?(key))
        inline
      elsif (oc = ui.ctx.id_style_state_vars(id, state).try(&.color?(key)))
        oc
      else
        paths = class_paths(ui.style_scope)
        paths.empty? ? nil :
          ui.ctx.stylesheet.resolve_chain(paths, state).color?(key)
      end
    end

    # Same as #cascade_color? with a theme-slot fallback rolled in —
    # the full inline → id → class → theme resolution in one call.
    protected def cascade_color(key : String, ui : Ui, id : Id,
                                state : String?,
                                fallback : Color32) : Color32
      cascade_color?(key, ui, id, state) || fallback
    end

    # The widget's inline `#style` value for a color key, mapped
    # through the same vocabulary `StyleVars#apply_over` uses (nil =
    # the key is not overridden inline).
    private def inline_style_color?(key : String) : Color32?
      ws = @style_override
      return nil unless ws
      case key
      when "background"      then ws.background
      when "stroke"          then ws.stroke
      when "text_color"      then ws.text_color
      when "selection_fill"  then ws.selection_fill
      when "separator_color" then ws.separator_color
      when "hyperlink_color" then ws.hyperlink_color
      else nil
      end
    end

    # Whether the cascade's STATE layer (a `button:hover`-style
    # rule, a media-gated state rule, or the inspector's state edit)
    # defines `background` for this widget — the switch between "use
    # the explicit state color" and "derive one from the resting
    # fill" in #background_color.
    private def state_layer_background?(ui : Ui, id : Id, state : String) : Bool
      return true unless ui.ctx.id_style_state_vars(id, state)
        .try(&.color?("background")).nil?
      paths = class_paths(ui.style_scope)
      return false if paths.empty?
      !ui.ctx.stylesheet.chain_state_vars(paths, state)
        .color?("background").nil?
    end

    protected def background_color(ui : Ui, id : Id, state : String?,
                                   hovered : Bool, active : Bool) : Color32
      c = cascade_color?("background", ui, id, state)
      # A state with NO background of its own in the cascade derives
      # one from the RESTING fill (Visuals#state_fill) instead of
      # snapping to a theme gray: an ecss-ported `background` keeps
      # its hue on hover the way a modern web button's brightness
      # shift does. An explicit `:hover`/`:active` rule (or the
      # inspector's state edit) still wins verbatim — only the
      # unstyled state derives.
      if c && state && !state_layer_background?(ui, id, state)
        c = ui.style.visuals.state_fill(c, active)
      end
      target = c || ui.style.visuals.button_fill(hovered, active)
      # `transition`/`transition.background` animates the fill towards
      # its new cascade target (duration in ms; absent = snap). The
      # duration rides the same state-aware bags the value came from.
      if c && !(paths = class_paths(ui.style_scope)).empty?
        vars = ui.ctx.stylesheet.resolve_chain(paths, state)
        if (ov = ui.ctx.id_style_state_vars(id, state))
          merged = StyleVars.new
          merged.merge!(vars)
          merged.merge!(ov)
          vars = merged
        end
        return transition_color("background", target, vars, ui, id)
      end
      target
    end

    # The effective Style with the full cascade applied:
    # theme → class rules (`class_vars`) → the inspector's per-element
    # override (`id`, `Context#id_style_overrides` — base keys only
    # here; the state-scoped `background` goes through
    # #background_color) → this widget's `#style` overrides (inline —
    # the top layer, CSS `style="…"` semantics). Every layer is a copy
    # — the theme is never mutated; widgets without any layer share
    # the theme object itself, no per-widget copying.
    protected def effective_style(ui : Ui, id : Id? = nil,
                                  class_vars : StyleVars? = nil) : Style
      # Each merge goes through the sheet's style-sharing cache — one
      # merged Style per distinct layer pair, not one clone per widget
      # per frame (the bags and bases are shared immutable objects, so
      # identity keys are exact; see StyleSheet#shared_apply).
      base = ui.style
      if class_vars && !class_vars.empty?
        base = ui.ctx.stylesheet.shared_apply(class_vars, base)
      end
      if id && (ov = ui.ctx.id_style_state_vars(id, nil))
        base = ui.ctx.stylesheet.shared_apply(ov, base)
      end
      if (ws = @style_override)
        base = ws.merge_over_shared(base, ui.ctx.stylesheet)
      end
      base
    end
  end
end
