# `.ecss` — the egui.cr CSS: a debug-only style-diff file the runtime
# inspector writes live and the app re-loads on change, so interface
# tweaking happens in the running app and persists without copying
# anything by hand.
#
# An app opts in with the `enable_ecss` macro (bottom of this file):
#
#   class MyApp < Egui::App
#     enable_ecss "my_app"          # → <bin_dir>/style_my_app.ecss
#   end
#
# The macro expands only in debug builds (`flag?(:debug)`): release
# binaries never touch the file system for styles. `Sokol.run` starts
# the session (loading the file if present); from then on:
#
#   * every inspector edit (Class tab rules, Element tab overrides,
#     the color popup) is applied to the context AND recorded into the
#     session's document — nothing touches the disk until the header's
#     «Сохранить» button calls `#flush(force: true)`;
#   * `Context#begin_frame` stats the file: an external edit (a text
#     editor) reloads it live — hot reload in both directions;
#   * a theme swap re-applies the class rules (a new `Theme` brings a
#     fresh `StyleSheet`).
#
# The document holds ONLY the inspector's edits — the diff on top of
# the app's own theme/user-agent rules — never a dump of the whole
# `StyleSheet`, so later code changes to the theme are not shadowed.
#
# Format (see `Doc#to_s`, v2 — ECSS_v2.md): standard CSS3 selector
# spelling — `.class`, `.a.b`, `#id`, descendant/child combinators,
# `,`-groups, `:state` pseudo-classes, `::after` pseudo-elements
# (compiled by `Egui::CssSelector` into the cascade's internal class
# paths). The v2 grammar is STRICTLY dotted — a selector segment
# without its leading dot is the v1 spelling and v2 files reject it
# with a warning:
#
#   .button {
#     background: #3d3d3dff;
#     padding-top: 4;
#   }
#   .button:hover {
#     background: #5a5a5aff;
#   }
#   .card .label {
#     text_color: white;
#   }
#   #save:active {          /* element override, explicit widget id */
#     background: #ff8800ff;
#   }
#
# v1 files (declaring `@ecss v1;`) keep the old spellings — bare
# `button`, the scoped `card.label` dotted form, `padding.top` — they
# compile to the same internal paths/keys; `Doc#to_s` serializes only
# the canonical CSS form (PROPERTY_ALIASES).
# Border keys are four-sided like padding: the scalar `border-width`
# sets every side (with `border-color` the shared color), and the
# per-side `border-top/right/bottom/left-width` override one side —
# width 0 turns the side off (CSS `border-style: solid none none none`
# is `border-width: 1; border-right-width: 0; border-bottom-width: 0;
# border-left-width: 0`). Per-side colors ride
# `border-top/right/bottom/left-color`. The CSS `border:` shorthand
# (`border: 1 solid #E8EAF0`, token order free, per-side
# `border-top: …` too) expands at parse time into the same
# `stroke_width`/`stroke` keys — `none`/`hidden` spell width 0.
#
# `box-shadow` takes the CSS shorthand spelling — `box-shadow: 0 1 2
# #1118270A` (optional `inset` and spread, the color token may sit
# anywhere; `none` resets) — expanded at parse time into the flat
# `shadow.*` keys the cascade merges per key.
#
# Values: colors `#rgb`/`#rrggbb`/`#rrggbbaa` and the CSS named-color
# keywords (`green`, `tomato`, `transparent`, … — case-insensitive),
# numbers, `true`/`false`, quoted strings (`font-family: "Inter Semi"`),
# and the `spring(…)` transition value
# (`transition: background spring(bouncy)` / `transition: width
# spring(0.3, 0.8) 50ms`). The parser is deliberately lenient —
# a half-typed line in a live-edited file must cost a warning on
# STDERR, not a crash; only the declarations that fully parse apply.
# Auto-id (`#0x…`) element rules are filtered out with a warning: a
# raw auto id means nothing in another process, so only explicitly
# named widgets persist element overrides.

module Egui
  module Ecss
    # The .ecss format version this build speaks. Files carry the
    # version in the `@ecss vN;` directive (first line, written by
    # `Doc#to_s`); a file claiming a NEWER version parses with a loud
    # warning — unknown syntax of future versions is skipped leniently,
    # not a crash (files are live-edited in text editors). v2 (see
    # ECSS_v2.md) writes standard CSS selector spelling and is STRICTLY
    # dotted (a bare type selector is a v1 spelling, v2+ files reject
    # it with a warning); v1 files parse as today — the v1 spellings
    # compile to the same internal paths.
    ECSS_VERSION = 2

    # v2 canonical property spellings (ECSS_v2.md §2.2): the CSS name
    # on the left parses INTO the internal engine key on the right
    # (each_decl); the internal key serializes back OUT as the CSS name
    # (KEY_TO_CSS — `Doc#to_s` / `StyleSheet#dump`), so saved files
    # carry only the canonical CSS spelling. The engine-key spellings
    # (`padding.top`, `stroke_width`, …) stay accepted — the lenient
    # parse keeps every old file loadable.
    PROPERTY_ALIASES = {
      "padding-top"         => "padding.top",
      "padding-right"       => "padding.right",
      "padding-bottom"      => "padding.bottom",
      "padding-left"        => "padding.left",
      "margin-top"          => "margin.top",
      "margin-right"        => "margin.right",
      "margin-bottom"       => "margin.bottom",
      "margin-left"         => "margin.left",
      "border-radius"       => "rounding",
      "border-width"        => "stroke_width",
      "border-top-width"    => "stroke_width.top",
      "border-right-width"  => "stroke_width.right",
      "border-bottom-width" => "stroke_width.bottom",
      "border-left-width"   => "stroke_width.left",
      "border-color"        => "stroke",
      "border-top-color"    => "stroke.top",
      "border-right-color"  => "stroke.right",
      "border-bottom-color" => "stroke.bottom",
      "border-left-color"   => "stroke.left",
      # the text/font family — CSS kebab-case names (the engine keys
      # are snake_case); `color` is the CSS spelling of the engine's
      # text_color (nothing else claims the key)
      "font-size"           => "font_size",
      "font-weight"         => "font_weight",
      "font-family"         => "font_family",
      "font-style"          => "font_style",
      "color"               => "text_color",
      "letter-spacing"      => "letter_spacing",
      "word-spacing"        => "word_spacing",
      "line-height"         => "line_height",
      "text-align"          => "text_align",
      "text-transform"      => "text_transform",
      "text-overflow"       => "text_overflow",
      # the responsive sizing family (`Widget#styled_size` sizable
      # keys): engine keys are snake_case, CSS spells them with a dash
      "min-width"           => "min_width",
      "max-width"           => "max_width",
      "min-height"          => "min_height",
      "max-height"          => "max_height",
      # `aspect-ratio: W/H` — the sizable family's ratio key (ui.cr)
      "aspect-ratio"        => "aspect_ratio",
      # `cursor`, `background`, `width`, `height` — identical in both
      # spellings, no alias needed
    }

    # The serialization direction: internal key → canonical CSS
    # spelling (the inverse of PROPERTY_ALIASES). Keys without an entry
    # have no CSS analog (`font_size`, `selection_fill`, …) — engine
    # extensions over CSS, spelled as-is.
    KEY_TO_CSS = PROPERTY_ALIASES.invert

    # The canonical CSS property name of an internal key (identity for
    # engine-specific keys) — used by every ecss/stylesheet serializer.
    def self.css_key(key : String) : String
      KEY_TO_CSS.fetch(key, key)
    end

    # One element-override entry of the document: a widget with an
    # EXPLICIT id (serialized as `#save`) holding a base bag plus
    # per-state overlays, the same shape `StyleClass` gives class
    # rules. Auto-id widgets never make it into the document — their
    # raw values are meaningless in another process, so they are
    # filtered out on record AND on parse (with a warning).
    class ElementEntry
      getter id : Id
      getter name : String
      getter vars : StyleVars
      getter states : Hash(String, StyleVars)

      def initialize(@id, @name)
        @vars = StyleVars.new
        @states = {} of String => StyleVars
      end

      def target : String
        @name
      end

      def empty? : Bool
        @vars.empty? && @states.all? { |_st, bag| bag.empty? }
      end
    end

    # The parsed document: class rules (dotted paths → `StyleClass`)
    # plus element overrides (`Id` → `ElementEntry`) and media-gated
    # class rule blocks (`@media (…) { … }`). Built by `#record_*`
    # edits or `.parse`; written by `#to_s`.
    class Doc
      def initialize
        @classes = {} of String => StyleClass
        @elements = {} of UInt64 => ElementEntry
        # One bucket per DISTINCT media condition, declaration order —
        # same {path → StyleClass} shape as the unconditional rules.
        @media = [] of {MediaCond, Hash(String, StyleClass)}
        # Named @keyframes tracks (plans/NativeHTML.md §7) — kept
        # parsed; `Session#apply_doc` writes them into the stylesheet.
        @keyframes = {} of String => KeyframeTrack
        # The version this document was parsed from / will be written
        # as (`@ecss vN;`). Files without the directive parse as the
        # current version (v1 predates the directive).
        @version = ECSS_VERSION
      end

      getter classes : Hash(String, StyleClass)
      getter elements : Hash(UInt64, ElementEntry)
      getter media : Array({MediaCond, Hash(String, StyleClass)})
      getter keyframes : Hash(String, KeyframeTrack)
      # Written by .parse_version (the `@ecss vN;` directive) — outside
      # code reads it, only the parser sets it.
      getter version : Int32
      protected def version=(version : Int32)
        @version = version
      end

      def empty? : Bool
        @classes.all? { |_p, c| c.vars.empty? && c.states.all? { |_s, b| b.empty? } } &&
          @elements.all? { |_i, e| e.empty? } &&
          @media.all? do |_cond, classes|
            classes.all? { |_p, c| c.vars.empty? && c.states.all? { |_s, b| b.empty? } }
          end
      end

      # "button:hover" → {"button", "hover"}; "button" → {"button", nil}.
      # Delegates to `StyleSheet.split_selector` — the ONE splitter of
      # the cascade (this used to be a byte-identical copy).
      def self.split_selector(selector : String) : {String, String?}
        StyleSheet.split_selector(selector)
      end

      # Merge one key into a class rule (creating the class on first
      # touch, like `StyleSheet#rule`). With `media` the rule lands in
      # that condition's bucket instead (created on first touch).
      def set_class(path : String, state : String?, key : String,
                    value : StyleValue, media : String? = nil) : Nil
        if media && (cond = MediaCond.parse(media))
          classes = (@media.find { |c, _| c == cond } || begin
            bucket = {cond, {} of String => StyleClass}
            @media << bucket
            bucket
          end)[1]
          cls = (classes[path] ||= StyleClass.new(path))
          state ? cls.set(state, StyleVars{key => value}) : cls.set(StyleVars{key => value})
        else
          cls = (@classes[path] ||= StyleClass.new(path))
          state ? cls.set(state, StyleVars{key => value}) : cls.set(StyleVars{key => value})
        end
      end

      # Remove one key; true when the document changed. Drops the rule
      # entirely once every bag is empty, so the file never accumulates
      # `button { }` husks. With `media` only that condition's bucket
      # is touched.
      def unset_class(path : String, state : String?, key : String,
                      media : String? = nil) : Bool
        cond = media ? MediaCond.parse(media) : nil
        classes = cond ? @media.find { |c, _| c == cond }.try &.[1] : @classes
        return false unless classes && (cls = classes[path]?)
        if state
          cls.states[state]?.try &.delete(key)
          cls.states.delete(state) if cls.states[state]?.try &.empty?
        else
          cls.vars.delete(key)
        end
        if cls.vars.empty? && cls.states.all? { |_st, bag| bag.empty? }
          classes.delete(path)
        end
        if cond && classes.empty?
          @media.reject! { |c, _| c == cond }
        end
        true
      end

      # Merge one key into an element override (state-scoped like the
      # class rules). `name` fills the entry's explicit id name when it
      # was only known by its raw value so far.
      # Merge one key into an element override (state-scoped like the
      # class rules). `name` is required: only explicitly-named widgets
      # are addressable across restarts, so a nil-name (auto-id) edit
      # is silently not recorded — it still applies live through the
      # Context, it just never persists to the file.
      def set_element(id : Id, name : String?, state : String?,
                      key : String, value : StyleValue) : Nil
        return unless name
        entry = (@elements[id.value] ||= ElementEntry.new(id, name))
        bag = state ? (entry.states[state] ||= StyleVars.new) : entry.vars
        bag[key] = value
      end

      # Remove one key from an element rule; true when something was
      # actually dropped (empty bags and empty entries go away).
      def unset_element(id : Id, state : String?, key : String) : Bool
        return false unless (entry = @elements[id.value]?)
        if state
          entry.states[state]?.try &.delete(key)
          entry.states.delete(state) if entry.states[state]?.try &.empty?
        else
          entry.vars.delete(key)
        end
        @elements.delete(id.value) if entry.empty?
        true
      end

      # Wipe EVERY rule of one element (the inspector's "Reset all").
      def clear_element(id : Id) : Bool
        !!@elements.delete(id.value)
      end

      # Introspection for specs/tests: the base-or-state bag of a class
      # rule, nil when absent or empty.
      def class_vars(path : String, state : String?) : StyleVars?
        cls = @classes[path]?
        bag = state ? cls.try &.states[state]? : cls.try &.vars
        bag.try { |b| b.empty? ? nil : b }
      end

      def element(id : Id) : ElementEntry?
        @elements[id.value]?
      end

      # --- serialization -------------------------------------------------

      def to_s(io : IO) : Nil
        io << "@ecss v#{@version};\n"
        io << "/* egui.cr style diff (written by the inspector's save button) */\n"
        @classes.keys.sort.each do |path|
          cls = @classes[path]
          write_rule(io, css_text(path, nil), cls.vars)
          cls.states.keys.sort.each do |state|
            write_rule(io, css_text(path, state), cls.states[state])
          end
        end
        @media.each do |cond, classes|
          io << '\n' << "@media " << cond << " {\n"
          classes.keys.sort.each do |path|
            cls = classes[path]
            write_rule(io, css_text(path, nil), cls.vars, "  ")
            cls.states.keys.sort.each do |state|
              write_rule(io, css_text(path, state), cls.states[state], "  ")
            end
          end
          io << "}\n"
        end
        @keyframes.keys.sort.each do |name|
          track = @keyframes[name]
          io << '\n' << "@keyframes " << name << " {\n"
          track.stops.each do |pos, vars|
            label = pos <= 0.0 ? "from" : pos >= 1.0 ? "to"
              : "#{(pos * 100).round.to_i}%"
            write_rule(io, label, vars, "  ")
          end
          io << "}\n"
        end
        @elements.values.sort_by(&.target).each do |entry|
          write_rule(io, "##{entry.target}", entry.vars) unless entry.vars.empty?
          entry.states.keys.sort.each do |state|
            write_rule(io, "##{entry.target}:#{state}", entry.states[state])
          end
        end
      end

      # The v2 selector text for an internal class path (+ optional
      # state): every dotted segment becomes `.seg` joined by the
      # descendant combinator — `Doc#to_s` serializes, `CssSelector`
      # parses back to the same path (round-trip stable).
      private def css_text(path : String, state : String?) : String
        text = CssSelector.path_to_css(path)
        state ? "#{text}:#{state}" : text
      end

      private def write_rule(io : IO, selector : String, vars : StyleVars,
                             indent : String = "") : Nil
        return if vars.empty?
        io << '\n' << indent << selector << " {\n"
        vars.keys.sort.each do |key|
          if key.starts_with?("transition.")
            # The per-key transition serializes as the CSS shorthand
            # (`transition: background 150ms`) — the same spelling the
            # parser splits back into `transition.background` + ms.
            io << indent << "  " << "transition: " << key[11..] << " " \
              << transition_value(vars[key]) << ";\n"
          else
            io << indent << "  " << Ecss.css_key(key) << ": " \
              << Doc.format_value(vars[key]) << ";\n"
          end
        end
        io << indent << "}\n"
      end

      # The `transition: <key> <duration>` value: numeric durations
      # gain the `ms` unit (parse round-trips through
      # `transition_key_shorthand` back into a Float64), spring specs
      # and time spellings stay verbatim.
      private def transition_value(v : StyleValue) : String
        case v
        when Float64
          v % 1 == 0 ? "#{v.to_i64}ms" : "#{v}ms"
        when String
          v.starts_with?("spring") || Doc.time_value?(v) ? v : "#{v}ms"
        else
          Doc.format_value(v)
        end
      end

      # The value spelling: colors as `#rrggbbaa` (the same lowercase
      # hex `StyleSheet#dump` uses), whole numbers without the `.0`,
      # unit lengths as written (`50%`, `10vw`, `1.5rem`), per-corner
      # rounding as the CSS shorthand (`0 8 16 2`).
      def self.format_value(v : StyleValue) : String
        case v
        when Color32
          sprintf("#%02x%02x%02x%02x", v.r, v.g, v.b, v.a)
        when Gradient
          v.to_s
        when CornerRadii
          v.to_s
        when Float64
          v % 1 == 0 ? v.to_i64.to_s : v.to_s
        when StyleLength
          v.to_s
        when String
          v.inspect
        else
          v.to_s
        end
      end

      # --- parsing ---------------------------------------------------------

      # Lenient parse: whatever fully parses becomes a rule; everything
      # else is a one-line STDERR warning (the file is live-edited in
      # text editors — a half-typed declaration must not kill the app).
      # `@media (cond) { …rules… }` blocks gate every rule inside them;
      # nesting @media inside @media is a warning-and-ignore.
      def self.parse(text : String) : Doc
        doc = Doc.new
        pos = 0
        media : String? = nil # inside an @media block
        size = text.size
        loop do
          pos = skip_blank(text, pos)
          break if pos >= size
          if text[pos] == '}'
            pos += 1
            media = nil if media # the @media block's closing brace
            next
          end
          # `@ecss v1;` — the version directive, one line, no block.
          # Read to end-of-line before the '{' hunt (the directive
          # carries no brace of its own).
          if text[pos, 5].downcase == "@ecss"
            eol = text.index('\n', pos) || size
            parse_version(doc, text[pos...eol].strip)
            pos = eol
            next
          end
          brace = text.index('{', pos)
          if brace.nil?
            warn "trailing text with no '{' — ignored"
            break
          end
          selector = text[pos...brace].strip
          close = text.index('}', brace + 1)
          if close.nil?
            warn "missing '}' — the rest of the file is ignored"
            close = size
          end
          # `@keyframes name { from { … } to { … } }` — nested braces,
          # so the block ends at the MATCHING close, not the next one.
          if selector.downcase.starts_with?("@keyframes")
            kclose = match_brace(text, brace)
            if kclose.nil?
              warn "@keyframes block without matching '}' — ignored"
              break
            end
            parse_keyframes(doc, selector[10..].strip,
              text[(brace + 1)...kclose])
            break if kclose >= size
            pos = kclose + 1
            next
          end
          if selector.downcase.starts_with?("@media")
            cond = selector[6..].strip
            if (parsed = MediaCond.parse(cond))
              media = parsed.to_s
            else
              warn "@media #{cond.inspect} is not a supported media \
condition — block ignored"
              media = "@ignored" # swallow until the closing brace
            end
            # Step INSIDE the block: the inner rules parse as normal
            # top-level rules with the media context riding along, and
            # the block's own closing '}' (the standalone one) clears
            # it above.
            pos = brace + 1
            next
          elsif media != "@ignored"
            parse_rule(doc, selector, text[(brace + 1)...close], media)
          end
          break if close >= size
          pos = close + 1
        end
        doc
      end

      # `@ecss v1;` / `@ecss 2` — stamp the document version; a version
      # newer than this build warns (the lenient parse continues —
      # unknown future syntax is skipped, files are live-edited).
      # Index of the '}' matching the '{' at `open` (depth-counted);
      # nil when unclosed.
      private def self.match_brace(text : String, open : Int32) : Int32?
        depth = 0
        (open...text.size).each do |i|
          c = text[i]
          depth += 1 if c == '{'
          depth -= 1 if c == '}'
          return i if depth.zero? && c == '}'
        end
        nil
      end

      # The frames of an @keyframes block: "from"/"to"/"N%" selectors,
      # each with a plain declaration body.
      private def self.parse_keyframes(doc : Doc, name : String,
                                       body : String) : Nil
        if name.empty?
          warn "@keyframes without a name — ignored"
          return
        end
        pos = 0
        frames = {} of String => StyleVars
        size = body.size
        loop do
          pos = skip_blank(body, pos)
          break if pos >= size
          brace = body.index('{', pos)
          if brace.nil?
            warn "@keyframes #{name}: trailing text without '{' — ignored"
            break
          end
          label = body[pos...brace].strip
          close = body.index('}', brace + 1) || size
          vars = StyleVars.new
          each_decl(body[(brace + 1)...close]) { |k, v| vars[k] = v }
          frames[label] = vars unless label.empty? || vars.empty?
          break if close >= size
          pos = close + 1
        end
        if frames.empty?
          warn "@keyframes #{name}: no frames — ignored"
        else
          doc.keyframes[name] = KeyframeTrack.new(name, frames)
        end
      end

      private def self.parse_version(doc : Doc, directive : String) : Nil
        body = directive[5..].strip.rstrip(';').lstrip('v').strip
        if (v = body.to_i32?) && v > 0
          doc.version = v
          if v > ECSS_VERSION
            warn "@ecss v#{v} file, this build speaks v#{ECSS_VERSION} \
— unknown syntax may be skipped"
          end
        else
          warn "#{directive.inspect} is not an @ecss version — ignored"
        end
      end

      # One rule body under one (possibly `,`-grouped) selector. The
      # selector compiles through `Egui::CssSelector` — the v2 file
      # grammar is STRICTLY dotted (`.class`, `.a.b`, `.card .label`,
      # `#id`, groups; a bare identifier is the v1 type-selector
      # spelling — v2+ files reject it with a warning), v1-declaring
      # files keep the v1 spellings (bare `button`, dotted `card.label`)
      # — both compile to the same internal class paths. `#id` targets
      # become element overrides; they take no media condition in
      # v1/v2 — they apply unconditionally even inside an @media block.
      private def self.parse_rule(doc : Doc, selector : String,
                                  body : String, media : String? = nil) : Nil
        compiled = CssSelector.compile(selector, strict_classes: doc.version >= 2)
        if compiled.nil?
          warn "unparseable selector #{selector.inspect} — rule ignored"
          return
        end
        compiled.each do |target|
          if (name = target[:id])
            if name.empty?
              warn "empty element id — rule ignored"
              next
            end
            if name.starts_with?("0x")
              # Raw auto-id rules are useless in another process (an auto
              # id only means anything in the process that minted it) —
              # filter them out loudly so a stale file explains itself.
              warn "auto-id rule \##{name} ignored — give the widget an \
explicit id to persist element overrides"
              next
            end
            id = Id.from(name)
            each_decl(body) do |key, value|
              doc.set_element(id, name, target[:state], key, value)
            end
          else
            path = target[:path].not_nil!
            if path.empty?
              warn "empty selector — rule ignored"
              next
            end
            each_decl(body) do |key, value|
              doc.set_class(path, target[:state], key, value, media)
            end
          end
        end
      end

      # Yield every `key: value` pair of a rule body (';' separated,
      # quoting aware); broken values warn and drop their declaration.
      private def self.each_decl(body : String, & : String, StyleValue ->) : Nil
        strip_comments(body).split(';').each do |part|
          next if part.blank?
          ci = part.index(':')
          if ci.nil?
            warn "declaration without ':' — \"#{part.strip}\" ignored"
            next
          end
          key = part[0...ci].strip
          if key.empty?
            warn "empty property name — \"#{part.strip}\" ignored"
            next
          end
          # v2 canonical property spellings (ECSS_v2.md §2.2): the CSS
          # name maps onto the engine key (`padding-top` → `padding.top`,
          # `border-radius: 0 8 16 2` and `rounding: 0 8 16 2` are one
          # key). The engine-key spellings stay accepted.
          key = PROPERTY_ALIASES[key]? || key
          vs = part[(ci + 1)..].strip
          # `transition: background spring(bouncy)` — the CSS-shorthand
          # spelling: a bare leading identifier names the key the
          # spring applies to (recorded as the per-key
          # `transition.background`, exactly what the value reader
          # expects).
          if key == "transition" &&
             (split = Spring::Spec.split_shorthand(vs))
            key = "transition.#{split[0]}"
            vs = split[1]
          end
          # `transition: transform 250ms` — the plain-duration spelling
          # of the same per-key split (the spring branch above handles
          # `transition: background spring(bouncy)`).
          if key == "transition" &&
             (split = transition_key_shorthand(vs))
            key = "transition.#{split[0]}"
            vs = split[1]
          end
          # `box-shadow: 1 2 4 #1118270A` — the CSS shorthand of the
          # flat `shadow.*` family: expanded into the per-key
          # declarations `StyleVars#shadow?` already reads, so the
          # cascade keeps merging per key. Like every CSS shorthand
          # it resets the WHOLE family — unspecified parts land as
          # their defaults. Colors follow the ecss grammar (hex or a
          # CSS keyword — `rgb()/rgba()` functions are not ecss
          # values); `box-shadow: none` resets the family with a
          # transparent color (a shadow without visible color is
          # nothing, the #shadow? contract).
          if key == "box-shadow"
            if (spec = box_shadow_spec?(vs))
              yield "shadow.color", spec.color
              yield "shadow.blur", spec.blur
              yield "shadow.spread", spec.spread
              yield "shadow.x", spec.offset.x
              yield "shadow.y", spec.offset.y
              yield "shadow.inset", spec.inset?
            else
              warn "bad box-shadow \"#{vs}\" — ignored"
            end
            next
          end
          # `border: 1 solid #E8EAF0` (and the per-side
          # `border-top: 2 solid red`) — the CSS shorthand of the
          # `stroke_width`/`stroke` family, expanded at parse time like
          # `box-shadow`: the length token lands in `stroke_width`
          # (`.top`/… for the per-side spelling), the color in `stroke`.
          # The engine paints solid borders only — `solid` is a no-op,
          # the fancier style keywords degrade to it (warning);
          # `none`/`hidden` spell width 0, the ecss off-switch (see the
          # border-keys comment atop this file). Unlike `box-shadow`
          # the shorthand resets nothing: omitted slots keep whatever
          # the cascade already has (the engine keys carry no
          # currentColor). An invalid token — junk, a repeated slot, a
          # negative width — drops the whole declaration, like CSS.
          if (side = border_shorthand_side?(key))
            if (slots = border_shorthand(vs))
              width, color = slots
              yield "stroke_width#{side}", width if width
              yield "stroke#{side}", color if color
            else
              warn "bad border \"#{vs}\" — ignored"
            end
            next
          end
          # `filter: blur(Rpx)` — the CSS spelling of the img `blur`
          # key (the Gaussian blur pipeline, see exml_img). Only blur
          # exists — anything else warns and drops.
          if key == "filter"
            if (px = blur_filter_px?(vs))
              yield "blur", px
            else
              warn "bad filter \"#{vs}\" — only blur(<len>) is supported"
            end
            next
          end
          # `transform` / `transform-origin` — parsed here so the bag
          # carries the structs (see Egui::CssTransform).
          if key == "transform"
            if (t = CssTransform.parse?(vs))
              yield key, t
            else
              warn "bad transform \"#{vs}\" — ignored"
            end
            next
          end
          if key == "transform-origin"
            if (o = TransformOrigin.parse?(vs))
              yield key, o
            else
              warn "bad transform-origin \"#{vs}\" — ignored"
            end
            next
          end
          # `padding` / `margin` — the CSS box shorthands: expanded into
          # the per-side declarations `StyleVars#box` reads, so the
          # cascade keeps merging per key and declaration order decides
          # (a later shorthand resets the sides an earlier longhand set,
          # a later longhand beats an earlier shorthand). 1–4 numbers,
          # per the standard. The uniform form also keeps the scalar
          # twin: `StyleVars#f64("padding")` readers predate the
          # expansion, and `#box` prefers the side keys anyway.
          if (key == "padding" || key == "margin") &&
             (sides = box_shorthand_sides?(vs))
            yield key, sides[0] if sides.all? { |s| s == sides[0] }
            {"top", "right", "bottom", "left"}.each_with_index do |sd, i|
              yield "#{key}.#{sd}", sides[i]
            end
            next
          end
          # nil-check, not truthiness: `false` is a VALID StyleValue
          # (`visible: false`) — the truthy `if value` silently dropped
          # every false declaration from .ecss text.
          value = parse_value(vs)
          yield key, value unless value.nil?
        end
      end

      # The 1–4 number slots of the CSS box shorthands (`padding: 8 16`,
      # `margin: 12px`), expanded per the standard: 1 → all sides,
      # 2 → vertical | horizontal, 3 → top | horizontal | bottom,
      # 4 → top right bottom left. nil when any slot is not a plain
      # number/px length — the declaration then falls through to the
      # ordinary value parser.
      private def self.box_shorthand_sides?(s : String) : Array(Float64)?
        parts = s.split(' ', remove_empty: true)
        return nil if parts.empty? || parts.size > 4
        nums = parts.map do |p|
          n = p.ends_with?("px") ? p[0...-2].to_f64? : p.to_f64?
          return nil if n.nil?
          n
        end
        case nums.size
        when 1 then [nums[0]] * 4
        when 2 then [nums[0], nums[1], nums[0], nums[1]]
        when 3 then [nums[0], nums[1], nums[2], nums[1]]
        else        nums
        end
      end

      private def self.parse_value(s : String) : StyleValue?
        case
        when s.empty?         then nil
        when s == "true"      then true
        when s == "false"     then false
        when s.starts_with?('#') then parse_color(s)
        when s.starts_with?('"')
          parse_string(s)
        when s == "spring" || s.starts_with?("spring(")
          # The `spring(…)` transition value (plans/NATIVE_HTML_DEMO.md
          # §3.2) — stored as its canonical spelling, parsed by
          # `Widget#transition_spring?`.
          if (spec = Spring::Spec.parse?(s))
            spec.to_s
          else
            warn "bad spring \"#{s}\" — ignored"
            nil
          end
        when s.starts_with?("linear-gradient(") ||
             s.starts_with?("radial-gradient(")
          # The `background-gradient` value — a full CSS-like gradient
          # (see `Egui::Gradient`); parsed here so the bag carries the
          # struct, not a string.
          if (g = Gradient.parse?(s))
            g
          else
            warn "bad gradient \"#{s}\" — ignored"
            nil
          end
        else
          if s.includes?(' ') && (c = CornerRadii.parse?(s))
            # The CSS `border-radius` shorthand (`rounding: 0 8 16 2`):
            # 1-4 radii expanded per the standard (CornerRadii.parse?).
            c
          elsif (n = s.to_f64?)
            n
          elsif s.ends_with?("px") && (n = s[0...s.size - 2].to_f64?)
            n # px is the default unit — a plain number, back-compat
          elsif time_value?(s)
            s # a time spelling ("80ms", "0.08s") — kept raw; readers
              # like AppearAnims.delay_from parse it (plain numbers
              # elsewhere mean milliseconds)
          elsif (l = StyleLength.parse?(s))
            l
          elsif (c = named_color?(s))
            c # a CSS named color (`selection_fill: green`) — a Color32,
              # before the bare-keyword String fallback drops it silently
          elsif (kw = bare_keyword?(s))
            kw # CSS keywords are bare identifiers (`rounding: capsule`);
               # quoted strings remain the form for values with spaces
               # (font families)
          else
            warn "unparseable value \"#{s}\" — ignored"
            nil
          end
        end
      end

      private def self.parse_color(s : String) : Color32?
        hex = s[1..]
        # #rgb → #rrggbb, #rgba → #rrggbbaa (CSS short hex forms)
        if hex.size == 3 || hex.size == 4
          hex = hex.chars.map { |c| "#{c}#{c}" }.join
        end
        unless hex.size == 6 || hex.size == 8
          warn "bad color \"#{s}\" — ignored"
          return nil
        end
        r = hex_pair(hex, 0) || (return warn_color(s))
        g = hex_pair(hex, 2) || (return warn_color(s))
        b = hex_pair(hex, 4) || (return warn_color(s))
        a = hex.size == 8 ? (hex_pair(hex, 6) || return warn_color(s)) : 255_u8
        Color32.new(r, g, b, a)
      end

      private def self.warn_color(s : String) : Nil
        warn "bad color \"#{s}\" — ignored"
        nil
      end

      # The CSS named-color keywords (Color Module Level 4 list) as
      # 0xRRGGBB — `selection_fill: green` must land in the bag as a
      # Color32, not the bare-keyword String the typed getters silently
      # drop. `transparent` (rgba 0,0,0,0) rides along in #named_color?.
      NAMED_COLORS = {
        "aliceblue"            => 0xf0f8ff_u32,
        "antiquewhite"         => 0xfaebd7_u32,
        "aqua"                 => 0x00ffff_u32,
        "aquamarine"           => 0x7fffd4_u32,
        "azure"                => 0xf0ffff_u32,
        "beige"                => 0xf5f5dc_u32,
        "bisque"               => 0xffe4c4_u32,
        "black"                => 0x000000_u32,
        "blanchedalmond"       => 0xffebcd_u32,
        "blue"                 => 0x0000ff_u32,
        "blueviolet"           => 0x8a2be2_u32,
        "brown"                => 0xa52a2a_u32,
        "burlywood"            => 0xdeb887_u32,
        "cadetblue"            => 0x5f9ea0_u32,
        "chartreuse"           => 0x7fff00_u32,
        "chocolate"            => 0xd2691e_u32,
        "coral"                => 0xff7f50_u32,
        "cornflowerblue"       => 0x6495ed_u32,
        "cornsilk"             => 0xfff8dc_u32,
        "crimson"              => 0xdc143c_u32,
        "cyan"                 => 0x00ffff_u32,
        "darkblue"             => 0x00008b_u32,
        "darkcyan"             => 0x008b8b_u32,
        "darkgoldenrod"        => 0xb8860b_u32,
        "darkgray"             => 0xa9a9a9_u32,
        "darkgreen"            => 0x006400_u32,
        "darkgrey"             => 0xa9a9a9_u32,
        "darkkhaki"            => 0xbdb76b_u32,
        "darkmagenta"          => 0x8b008b_u32,
        "darkolivegreen"       => 0x556b2f_u32,
        "darkorange"           => 0xff8c00_u32,
        "darkorchid"           => 0x9932cc_u32,
        "darkred"              => 0x8b0000_u32,
        "darksalmon"           => 0xe9967a_u32,
        "darkseagreen"         => 0x8fbc8f_u32,
        "darkslateblue"        => 0x483d8b_u32,
        "darkslategray"        => 0x2f4f4f_u32,
        "darkslategrey"        => 0x2f4f4f_u32,
        "darkturquoise"        => 0x00ced1_u32,
        "darkviolet"           => 0x9400d3_u32,
        "deeppink"             => 0xff1493_u32,
        "deepskyblue"          => 0x00bfff_u32,
        "dimgray"              => 0x696969_u32,
        "dimgrey"              => 0x696969_u32,
        "dodgerblue"           => 0x1e90ff_u32,
        "firebrick"            => 0xb22222_u32,
        "floralwhite"          => 0xfffaf0_u32,
        "forestgreen"          => 0x228b22_u32,
        "fuchsia"              => 0xff00ff_u32,
        "gainsboro"            => 0xdcdcdc_u32,
        "ghostwhite"           => 0xf8f8ff_u32,
        "gold"                 => 0xffd700_u32,
        "goldenrod"            => 0xdaa520_u32,
        "gray"                 => 0x808080_u32,
        "green"                => 0x008000_u32,
        "greenyellow"          => 0xadff2f_u32,
        "grey"                 => 0x808080_u32,
        "honeydew"             => 0xf0fff0_u32,
        "hotpink"              => 0xff69b4_u32,
        "indianred"            => 0xcd5c5c_u32,
        "indigo"               => 0x4b0082_u32,
        "ivory"                => 0xfffff0_u32,
        "khaki"                => 0xf0e68c_u32,
        "lavender"             => 0xe6e6fa_u32,
        "lavenderblush"        => 0xfff0f5_u32,
        "lawngreen"            => 0x7cfc00_u32,
        "lemonchiffon"         => 0xfffacd_u32,
        "lightblue"            => 0xadd8e6_u32,
        "lightcoral"           => 0xf08080_u32,
        "lightcyan"            => 0xe0ffff_u32,
        "lightgoldenrodyellow" => 0xfafad2_u32,
        "lightgray"            => 0xd3d3d3_u32,
        "lightgreen"           => 0x90ee90_u32,
        "lightgrey"            => 0xd3d3d3_u32,
        "lightpink"            => 0xffb6c1_u32,
        "lightsalmon"          => 0xffa07a_u32,
        "lightseagreen"        => 0x20b2aa_u32,
        "lightskyblue"         => 0x87cefa_u32,
        "lightslategray"       => 0x778899_u32,
        "lightslategrey"       => 0x778899_u32,
        "lightsteelblue"       => 0xb0c4de_u32,
        "lightyellow"          => 0xffffe0_u32,
        "lime"                 => 0x00ff00_u32,
        "limegreen"            => 0x32cd32_u32,
        "linen"                => 0xfaf0e6_u32,
        "magenta"              => 0xff00ff_u32,
        "maroon"               => 0x800000_u32,
        "mediumaquamarine"     => 0x66cdaa_u32,
        "mediumblue"           => 0x0000cd_u32,
        "mediumorchid"         => 0xba55d3_u32,
        "mediumpurple"         => 0x9370db_u32,
        "mediumseagreen"       => 0x3cb371_u32,
        "mediumslateblue"      => 0x7b68ee_u32,
        "mediumspringgreen"    => 0x00fa9a_u32,
        "mediumturquoise"      => 0x48d1cc_u32,
        "mediumvioletred"      => 0xc71585_u32,
        "midnightblue"         => 0x191970_u32,
        "mintcream"            => 0xf5fffa_u32,
        "mistyrose"            => 0xffe4e1_u32,
        "moccasin"             => 0xffe4b5_u32,
        "navajowhite"          => 0xffdead_u32,
        "navy"                 => 0x000080_u32,
        "oldlace"              => 0xfdf5e6_u32,
        "olive"                => 0x808000_u32,
        "olivedrab"            => 0x6b8e23_u32,
        "orange"               => 0xffa500_u32,
        "orangered"            => 0xff4500_u32,
        "orchid"               => 0xda70d6_u32,
        "palegoldenrod"        => 0xeee8aa_u32,
        "palegreen"            => 0x98fb98_u32,
        "paleturquoise"        => 0xafeeee_u32,
        "palevioletred"        => 0xdb7093_u32,
        "papayawhip"           => 0xffefd5_u32,
        "peachpuff"            => 0xffdab9_u32,
        "peru"                 => 0xcd853f_u32,
        "pink"                 => 0xffc0cb_u32,
        "plum"                 => 0xdda0dd_u32,
        "powderblue"           => 0xb0e0e6_u32,
        "purple"               => 0x800080_u32,
        "rebeccapurple"        => 0x663399_u32,
        "red"                  => 0xff0000_u32,
        "rosybrown"            => 0xbc8f8f_u32,
        "royalblue"            => 0x4169e1_u32,
        "saddlebrown"          => 0x8b4513_u32,
        "salmon"               => 0xfa8072_u32,
        "sandybrown"           => 0xf4a460_u32,
        "seagreen"             => 0x2e8b57_u32,
        "seashell"             => 0xfff5ee_u32,
        "sienna"               => 0xa0522d_u32,
        "silver"               => 0xc0c0c0_u32,
        "skyblue"              => 0x87ceeb_u32,
        "slateblue"            => 0x6a5acd_u32,
        "slategray"            => 0x708090_u32,
        "slategrey"            => 0x708090_u32,
        "snow"                 => 0xfffafa_u32,
        "springgreen"          => 0x00ff7f_u32,
        "steelblue"            => 0x4682b4_u32,
        "tan"                  => 0xd2b48c_u32,
        "teal"                 => 0x008080_u32,
        "thistle"              => 0xd8bfd8_u32,
        "tomato"               => 0xff6347_u32,
        "turquoise"            => 0x40e0d0_u32,
        "violet"               => 0xee82ee_u32,
        "wheat"                => 0xf5deb3_u32,
        "white"                => 0xffffff_u32,
        "whitesmoke"           => 0xf5f5f5_u32,
        "yellow"               => 0xffff00_u32,
        "yellowgreen"          => 0x9acd32_u32,
      }

      # A CSS named-color keyword → Color32 (case-insensitive, like CSS);
      # `transparent` is fully transparent black. nil when `s` names no
      # color (the bare-keyword String path stays for real keywords).
      private def self.named_color?(s : String) : Color32?
        return Color32.rgba(0, 0, 0, 0) if s.downcase == "transparent"
        return nil unless (v = NAMED_COLORS[s.downcase]?)
        Color32.rgba(((v >> 16) & 0xff).to_i, ((v >> 8) & 0xff).to_i,
          (v & 0xff).to_i)
      end

      private def self.parse_string(s : String) : String?
        unless s.size >= 2 && s.ends_with?('"')
          warn "unterminated string #{s.inspect} — ignored"
          return nil
        end
        inner = s[1...-1]
        inner.gsub("\\\"", "\"").gsub("\\\\", "\\")
      end

      # A bare identifier value: letters/digits/dashes/underscores,
      # not starting with a digit (`capsule`, `ease-out`). Numbers,
      # colors, booleans and lengths are matched earlier, so what
      # reaches here used to be a warning — now it parses as a String
      # the typed getters ignore unless the key expects one.
      private def self.bare_keyword?(s : String) : String?
        return nil if s.empty? || s[0].number?
        s.each_char do |c|
          next if c.ascii_letter? || c.number? || c == '-' || c == '_'
          return nil
        end
        s
      end

      # "80ms" / "0.08s" — a number with a time unit (a bare number is
      # matched earlier and means milliseconds wherever a duration is
      # expected). Kept as the raw string spelling.
      # Public for `Doc#transition_value` (the shorthand serializer).
      def self.time_value?(s : String) : Bool
        return false unless s.ends_with?("ms") || s.ends_with?('s')
        body = s.ends_with?("ms") ? s[0...s.size - 2] : s[0...s.size - 1]
        !body.empty? && !body.to_f64?.nil?
      end

      # `transition: <key> <duration>` — e.g. "transform 250ms" or
      # "transform 0.25s" → {"transform", "250"} (the duration stored
      # as milliseconds, what the `transition.*` readers expect). nil
      # when the value is not that shape (a plain ms number or a
      # spring(…) — those keep their own spellings).
      private def self.transition_key_shorthand(s : String) : Tuple(String, String)?
        sp = s.index(' ')
        return nil unless sp
        name = s[0...sp].strip
        rest = s[(sp + 1)..].strip
        return nil if name.empty? || !name.each_char.all?(&.ascii_letter?)
        return nil unless rest.ends_with?("ms") || rest.ends_with?('s')
        body = rest.ends_with?("ms") ? rest[0...rest.size - 2] : rest[0...rest.size - 1]
        n = body.to_f64?
        return nil unless n
        ms = rest.ends_with?("ms") ? n : n * 1000.0
        {name, (ms % 1 == 0 ? ms.to_i64.to_s : ms.to_s)}
      end

      # `blur(15px)` / `blur(15)` / `blur(1.5pt)` → 15.0 (pt/px both map
      # to points — px is the engine's only length unit, exml's `blur=`
      # attr spells the same number). nil for anything else — other
      # filter functions or `none` (the caller warns).
      private def self.blur_filter_px?(s : String) : Float64?
        v = s.strip
        return nil unless v.starts_with?("blur(") && v.ends_with?(")")
        arg = v[5...v.size - 1].strip
        arg = arg[0...arg.size - 2] if arg.ends_with?("px") ||
                                       arg.ends_with?("pt")
        arg.to_f64?
      end

      # The `box-shadow` shorthand value → BoxShadowSpec: an optional
      # `inset`, 2-4 lengths (`px` optional, like every ecss length)
      # and a color (hex or CSS keyword — the color token may sit
      # anywhere among the lengths, like CSS; the color is REQUIRED,
      # a shadow without a color is nothing). `none` → a transparent
      # color. Multiple comma-separated shadows warn and keep the
      # first (the engine renders one). nil when the value is not
      # that shape (the caller warns).
      private def self.box_shadow_spec?(s : String) : BoxShadowSpec?
        return BoxShadowSpec.new(Color32.rgba(0, 0, 0, 0)) \
          if s.downcase == "none"
        parts = s.split(',')
        # `box-shadow:` with an empty value (a half-typed live-edited
        # line) — not a shadow, the lenient parse warns and drops.
        return nil if parts.empty?
        if parts.size > 1
          warn "multiple box-shadows \"#{s}\" — only the first is kept \
(the engine renders one)"
        end
        inset = false
        color : Color32? = nil
        nums = [] of Float64
        parts.first.split.each do |tok|
          if tok == "inset"
            inset = true
          elsif (c = tok.starts_with?('#') ? parse_color(tok) : named_color?(tok))
            color = c
          elsif tok.ends_with?("px") && (n = tok[0...tok.size - 2].to_f64?)
            nums << n
          elsif (n = tok.to_f64?)
            nums << n
          else
            return nil
          end
        end
        return nil if color.nil? || nums.size < 2 || nums.size > 4
        BoxShadowSpec.new(color.not_nil!, nums[2]? || 0.0, nums[3]? || 0.0,
          Vec2.new(nums[0], nums[1]), inset)
      end

      # The side suffix of a border-shorthand property key: "" for the
      # uniform `border:`, ".top"/".right"/".bottom"/".left" for the
      # per-side spellings; nil when the key is no border shorthand.
      private def self.border_shorthand_side?(key : String) : String?
        return "" if key == "border"
        key.match(/\Aborder-(top|right|bottom|left)\z/).try { |m| ".#{m[1]}" }
      end

      # The CSS `border-width` keywords (§8.5) → px.
      BORDER_WIDTH_WORDS = {"thin" => 1.0, "medium" => 3.0, "thick" => 5.0}

      # CSS border-style keywords beyond solid/none/hidden — the ecss
      # cascade has no stroke-style key, they degrade to solid.
      BORDER_STYLE_WORDS = {"dashed", "dotted", "double", "groove",
                             "ridge", "inset", "outset"}

      # The `border: <width> || <style> || <color>` shorthand value →
      # the two engine slots (nil = the slot was not spelled): token
      # order is free like CSS, `thin`/`medium`/`thick` map onto their
      # CSS px, `none`/`hidden` force width 0 even when a length is
      # also spelled (the style gate wins, CSS `border: 1px none`
      # paints nothing). The engine paints solid borders only, so
      # `solid` is a no-op and the other style keywords degrade to it
      # with a warning. nil when the value is not that shape — a junk
      # token, a repeated slot or a negative width (the caller warns,
      # the declaration drops).
      private def self.border_shorthand(s : String) : {Float64?, Color32?}?
        width : Float64? = nil
        color : Color32? = nil
        off = false
        s.split.each do |tok|
          case tok.downcase
          when "solid"
            # the engine's only border paint — nothing to record
          when "none", "hidden"
            off = true
          when "thin", "medium", "thick"
            return nil unless width.nil?
            width = BORDER_WIDTH_WORDS[tok.downcase]
          when .in?(BORDER_STYLE_WORDS)
            warn "border-style #{tok.downcase} is not supported in ecss \
— the border paints solid"
          else
            if (c = tok.starts_with?('#') ? parse_color(tok) : named_color?(tok))
              return nil unless color.nil?
              color = c
            elsif (n = border_width_px(tok))
              return nil unless width.nil?
              width = n
            else
              return nil
            end
          end
        end
        width = 0.0 if off
        {width, color}
      end

      # One width token of a border shorthand ("1", "2px"; "-1" → nil):
      # a non-negative plain number or px length (the ecss length
      # vocabulary — `em`/`%`/… are not ecss border widths).
      private def self.border_width_px(tok : String) : Float64?
        n = tok.to_f64? ||
            (tok.ends_with?("px") ? tok[0...tok.size - 2].to_f64? : nil)
        n.try { |v| v >= 0 ? v : nil }
      end

      private def self.hex_val(c : Char) : Int32?
        case c
        when '0'..'9' then c - '0'
        when 'a'..'f' then c - 'a' + 10
        when 'A'..'F' then c - 'A' + 10
        else               nil
        end
      end

      private def self.hex_pair(s : String, i : Int32) : UInt8?
        hi = hex_val(s[i]? || return) || return
        lo = hex_val(s[i + 1]? || return) || return
        (hi * 16 + lo).to_u8
      end

      # Whitespace and both comment styles (`// … \n`, `/* … */`).
      private def self.skip_blank(text : String, pos : Int32) : Int32
        while pos < text.size
          case text[pos]
          when ' ', '\t', '\n', '\r' then pos += 1
          when '/'
            if text[pos + 1]? == '/'
              pos = text.index('\n', pos) || text.size
            elsif text[pos + 1]? == '*'
              pos = (text.index("*/", pos + 2) || {text.size - 2, 0}.max) + 2
            else
              return pos
            end
          else
            return pos
          end
        end
        pos
      end

      private def self.strip_comments(s : String) : String
        out = String::Builder.new
        i = 0
        in_string = false
        while i < s.size
          c = s[i]
          if in_string
            out << c
            in_string = false if c == '"' && s[i - 1]? != '\\'
            i += 1
          elsif c == '"'
            out << c
            in_string = true
            i += 1
          elsif c == '/' && s[i + 1]? == '/'
            i = s.index('\n', i) || s.size
          elsif c == '/' && s[i + 1]? == '*'
            i = (j = s.index("*/", i + 2)) ? j + 2 : s.size
          else
            out << c
            i += 1
          end
        end
        out.to_s
      end

      private def self.warn(msg : String) : Nil
        STDERR.puts "ecss: #{msg}"
      end
    end

    # The live debug session: owns the document, mirrors every edit
    # into the `Context` (class rules → `StyleSheet#rule`, element
    # overrides → `Context#set_id_style`) and reloads the file when it
    # changes on disk (`Context#begin_frame`). Nothing is written to
    # disk automatically — saving is explicit, the inspector header's
    # «Сохранить» button (`#flush(force: true)`). Started by
    # `Sokol.run` in debug builds via `.enable`; the app opts in with
    # the `enable_ecss` macro.
    class Session
      getter path : String
      getter doc : Doc
      # ecss-файлы-слои ПОД основным (конвенция компонентов: стили виджета
      # живут в его папке, app-файл их перекрывает). Читаются тем же
      # Assets.read? (диск → встроенная копия), применяются ДО основного
      # документа — при совпадении селектора+ключа побеждает основной. В
      # @doc слои НЕ попадают: «Сохранить» инспектора и #flush пишут
      # только основной файл, слои на диск не сбрасываются.
      getter layers : Array(String)
      @ctx : Context
      @dirty : Bool
      @last_mtime : Time?
      @last_size : Int64
      # Разобранные документы слоёв (порядок применения = порядок @layers)
      # и их stat-журналы для горячего перечитывания (poll).
      @layer_docs = [] of Doc
      @layer_stats = [] of {Time?, Int64}
      # What is currently applied to the context, with the value each
      # key had BEFORE the session first wrote it — the un-apply
      # journal a reload plays back first so keys DELETED from the file
      # fall back to the theme (or app) value, not into the void: ecss
      # rules merge into the SAME class bags the theme uses, so a bare
      # key-delete would take the theme's own value down with it.
      @applied_class : Array({String, String?, String, String?, StyleValue?})
      @applied_element : Array({Id, String?, String})
      # @keyframes tracks this session applied, with the track the
      # stylesheet had before (nil = none) — the un-apply journal.
      @applied_keyframes : Array({String, KeyframeTrack?})

      def self.enable(ctx : Context, app_id : String) : Session
        # A FLAT file next to the binary — no per-app subdirectory: the
        # natural dir name (<bin_dir>/<app_id>) collides with the app's
        # own binary (bin/apps/notepad is a FILE), so the id rides in the
        # file name instead: style_<app_id>.ecss.
        dir = File.dirname(File.expand_path(PROGRAM_NAME))
        session = new(ctx, File.join(dir, "style_#{app_id}.ecss"))
        ctx.ecss = session
        session
      end

      def initialize(@ctx, @path, @layers = [] of String)
        @doc = Doc.new
        @dirty = false
        @last_mtime = nil
        @last_size = -1_i64
        @applied_class = [] of {String, String?, String, String?, StyleValue?}
        @applied_element = [] of {Id, String?, String}
        @applied_keyframes = [] of {String, KeyframeTrack?}
        # disk first (live edits), then the compile-time embedded copy
        # (Egui::Assets.embed — release builds without a file tree);
        # the mtime journal only tracks the real file, so an embedded
        # session simply never hot-reloads
        load_layers
        text = Assets.read?(@path)
        return unless text
        begin
          remember_stat
          @doc = Doc.parse(text)
          apply_all
        rescue e
          STDERR.puts "ecss: failed to load #{@path}: #{e}"
        end
      end

      # --- recording (the inspector write-through funnel) ------------------
      # Every sheet touch below goes to Context#app_stylesheet — the
      # APP's sheet, never the inspector panel's scoped DevTools theme
      # (the panel renders under Context#with_theme while these run;
      # session rules belong to the app either way).

      # One class-rule edit (selector "button" / "button:hover"):
      # applied to the stylesheet, recorded into the document, file
      # marked dirty — flushed to disk at the end of the frame.
      # `media` ("(min-width: 600px)") targets that media rule.
      def record_class(selector : String, key : String,
                       value : StyleValue, media : String? = nil) : Nil
        path, state = Doc.split_selector(selector)
        @doc.set_class(path, state, key, value, media)
        journal_class(path, state, key, media)
        @ctx.app_stylesheet.rule(selector, StyleVars{key => value}, media)
        @dirty = true
      end

      # One class-rule key removal; a no-op on the file when the key
      # was never part of the diff (un-setting an app-defined rule).
      def unset_class(selector : String, key : String,
                      media : String? = nil) : Nil
        path, state = Doc.split_selector(selector)
        if (i = journal_class_index(path, state, key, media))
          restore_class(@applied_class.delete_at(i))
        else
          @ctx.app_stylesheet.unset(selector, key, media)
        end
        @dirty = true if @doc.unset_class(path, state, key, media)
      end

      def record_element(id : Id, name : String?, key : String,
                         value : StyleValue, state : String? = nil) : Nil
        @ctx.set_id_style(id, key, value, state)
        # Auto-id widgets are not persistable (their raw value means
        # nothing in another process) — the edit applies live, but the
        # document (and the file) only ever hold explicit-id elements.
        return unless name
        @doc.set_element(id, name, state, key, value)
        unless @applied_element.includes?({id, state, key})
          @applied_element << {id, state, key}
        end
        @dirty = true
      end

      def unset_element(id : Id, key : String, state : String? = nil) : Nil
        @ctx.clear_id_style(id, key, state)
        @applied_element.reject! { |t| t[0] == id && t[1] == state && t[2] == key }
        @dirty = true if @doc.unset_element(id, state, key)
      end

      # The Element tab's "Reset all": every state, every key.
      def clear_element(id : Id) : Nil
        @ctx.clear_id_style(id)
        @applied_element.reject! { |t| t[0] == id }
        @dirty = true if @doc.clear_element(id)
      end

      # --- file lifecycle ----------------------------------------------------

      # Write the document to disk. The ONLY caller is the inspector
      # header's «Сохранить» button (`force: true`) — recording an edit
      # (`#record_*` / `#unset_*`) just marks the document dirty; the
      # file stays untouched until the user saves.
      def flush(force : Bool = false) : Nil
        return if !@dirty && !force
        begin
          Dir.mkdir_p(File.dirname(@path))
          File.write(@path, @doc.to_s)
          remember_stat
          @dirty = false
        rescue e
          STDERR.puts "ecss: failed to write #{@path}: #{e}"
        end
      end

      # Hot reload: stat the main file AND every layer; an mtime/size
      # change in any of them since the last load/write replays the
      # journal backwards (removing keys deleted from the files) and
      # applies the fresh documents.
      def poll : Nil
        reload if stats_changed?
      end

      # A theme swap replaced the whole `StyleSheet` — bring the class
      # rules over to the new sheet (element overrides live on the
      # Context and survive, re-applying them is an idempotent no-op).
      def reapply : Nil
        unapply
        apply_all
      end

      # --- internals -----------------------------------------------------------

      private def reload : Nil
        unapply
        load_layers
        @doc = Doc.parse(File.read(@path))
        apply_all
        @ctx.request_repaint
      rescue e
        STDERR.puts "ecss: failed to reload #{@path}: #{e}"
      end

      # mtime/size of any source (main or layer) changed since it was last
      # read — missing files never count (an embedded layer hot-reloads
      # exactly as little as an embedded main file).
      private def stats_changed? : Bool
        return true if changed?(@path, @last_mtime, @last_size)
        @layers.each_with_index do |path, i|
          stat = @layer_stats[i]?
          return true if changed?(path, stat.try(&.[0]), stat.try(&.[1]))
        end
        false
      end

      private def changed?(path : String, mtime : Time?, size : Int64?) : Bool
        return false unless File.exists?(path)
        File.info(path).modification_time != mtime || File.size(path) != size
      end

      # (Re-)read every layer file. Broken layers warn and drop — a
      # half-typed component file must not kill the app (same leniency
      # as the main file).
      private def load_layers : Nil
        @layer_docs.clear
        @layer_stats.clear
        @layers.each do |path|
          @layer_stats << layer_stat(path)
          text = Assets.read?(path)
          next unless text
          begin
            @layer_docs << Doc.parse(text)
          rescue e
            STDERR.puts "ecss: failed to load layer #{path}: #{e}"
          end
        end
      end

      private def layer_stat(path : String) : {Time?, Int64}
        return {nil, -1_i64} unless File.exists?(path)
        {File.info(path).modification_time, File.size(path)}
      end

      private def apply_all : Nil
        @layer_docs.each { |doc| apply_doc(doc) }
        apply_doc(@doc)
      end

      private def apply_doc(doc : Doc) : Nil
        doc.classes.each do |path, cls|
          apply_class(path, nil, cls.vars)
          cls.states.each do |state, vars|
            apply_class(path, state, vars)
          end
        end
        doc.media.each do |cond, classes|
          classes.each do |path, cls|
            apply_class(path, nil, cls.vars, cond.to_s)
            cls.states.each do |state, vars|
              apply_class(path, state, vars, cond.to_s)
            end
          end
        end
        doc.elements.each_value do |entry|
          apply_element(entry.id, nil, entry.vars)
          entry.states.each do |state, vars|
            apply_element(entry.id, state, vars)
          end
        end
        doc.keyframes.each do |name, track|
          unless @applied_keyframes.any? { |n, _| n == name }
            @applied_keyframes << {name, @ctx.app_stylesheet.keyframe_track?(name)}
          end
          @ctx.app_stylesheet.keyframes(name, track)
        end
      end

      private def apply_class(path : String, state : String?,
                              vars : StyleVars, media : String? = nil) : Nil
        return if vars.empty?
        selector = state ? "#{path}:#{state}" : path
        vars.each do |key, value|
          journal_class(path, state, key, media)
          @ctx.app_stylesheet.rule(selector, StyleVars{key => value}, media)
        end
      end

      private def apply_element(id : Id, state : String?,
                                vars : StyleVars) : Nil
        vars.each do |key, value|
          @ctx.set_id_style(id, key, value, state)
          unless @applied_element.any? { |t| t[0] == id && t[1] == state && t[2] == key }
            @applied_element << {id, state, key}
          end
        end
      end

      # Remember `key` at this scope, capturing the value the cascade
      # had BEFORE the session's first write of it (kept as-is on
      # re-writes — the original value is what an un-apply restores).
      # Media entries never capture a prev: the media layer did not
      # exist before this session, so un-apply is always an unset.
      private def journal_class(path : String, state : String?,
                                key : String, media : String? = nil) : Nil
        return if journal_class_index(path, state, key, media)
        prev = media ? nil : @ctx.app_stylesheet.resolve(path, state)[key]?
        @applied_class << {path, state, key, media, prev}
      end

      private def journal_class_index(path : String, state : String?,
                                      key : String,
                                      media : String? = nil) : Int32?
        @applied_class.index do |t|
          t[0] == path && t[1] == state && t[2] == key && t[3] == media
        end
      end

      # Put one journaled key back: the captured pre-session value when
      # there was one (a theme/app rule), a plain unset otherwise.
      private def restore_class(
          entry : {String, String?, String, String?, StyleValue?}) : Nil
        path, state, key, media, prev = entry
        selector = state ? "#{path}:#{state}" : path
        if prev
          @ctx.app_stylesheet.rule(selector, StyleVars{key => prev})
        else
          @ctx.app_stylesheet.unset(selector, key, media)
        end
      end

      private def unapply : Nil
        @applied_class.each { |entry| restore_class(entry) }
        @applied_element.each do |id, state, key|
          @ctx.clear_id_style(id, key, state)
        end
        @applied_keyframes.each do |name, prev|
          if prev
            @ctx.app_stylesheet.keyframes(name, prev)
          else
            @ctx.app_stylesheet.remove_keyframes(name)
          end
        end
        @applied_class.clear
        @applied_element.clear
        @applied_keyframes.clear
      end

      private def remember_stat : Nil
        if File.exists?(@path)
          @last_mtime = File.info(@path).modification_time
          @last_size = File.size(@path)
        end
      end
    end
  end
end

# The app opt-in (call inside an `Egui::App` subclass body):
#
#   class MyApp < Egui::App
#     enable_ecss "my_app"
#   end
#
# Debug builds get `#ecss_app_id`, which `Sokol.run` picks up to start
# the `.ecss` session (the diff file lives next to the binary as
# `style_<app_id>.ecss`). Release builds expand to nothing — no
# methods, no file access, no cost.
macro enable_ecss(app_id)
  {% if flag?(:debug) %}
    def ecss_app_id : String
      {{app_id}}
    end
  {% end %}
end
