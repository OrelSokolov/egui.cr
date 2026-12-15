# NativeHTML — the HTML element vocabulary (plans/NativeHTML.md §5).
#
# An OPT-IN module: `require "egui/html"` extends `Ui`/`Context` with
# the browser's element names as plain Crystal methods — `ui.div`,
# `ui.a`, `ui.h1` — mapped onto the engine's existing widgets. The
# core is untouched; every alias is a thin, documented delegation.
#
# Universal attributes (§5.4), accepted by every alias through
# `**attrs`:
#
#   classes:      String  — the style-class path (space-separated
#                           segments become the dotted path:
#                           "sidebar tab" → "sidebar.tab"; widgets
#                           chain it onto their element class, boxes
#                           style under it directly)
#   id:           String  — the widget's explicit id
#   style:        String  — inline overrides, CSS declaration syntax:
#                           "background: #3584e4; color: #fff"
#   title:        String  — a hover tooltip
#   disabled:     Bool    — render dimmed and non-interactive
#   hidden:       Bool    — skip rendering; an explicit `id:` keeps
#                           the widget's memory alive (HTML semantics)
#   data_testid:  String  — recorded in `Context#data_testids` for
#                           capybara selectors and the inspector
#   width:/height: Float64 — pin the element's size (as a pair; a
#                           lone axis is honored where the underlying
#                           widget sizes itself — img keeps aspect)
#
# Events are BLOCKS, never string callbacks: `ui.button("Save") {
# save }` is `onclick`, the Signal forms are `oninput`.
#
# Deliberately NOT wired (no engine semantics behind them — SPEC.md
# is the contract): `autocomplete` (a browser-remembered-values store,
# not a form/validation concern — an app-level keychain would be), `lang`
# (no fontchain effect), `role`/`aria-*` (no a11y layer yet),
# `tabindex` (Tab navigation not ported), `target:` (every link
# already opens through SystemPorts). `required`/`pattern` ARE wired
# — see `#input` and `#form` (the validation layer, form.cr).

require "../egui"

module Egui
  module Html
    # The CSS basic color keywords (CSS2's sixteen plus the common
    # `orange`/`grey` spellings). Checked before the hex grammar.
    NAMED_COLORS = {
      "aqua"     => Color32.rgb(0, 255, 255),
      "black"    => Color32.rgb(0, 0, 0),
      "blue"     => Color32.rgb(0, 0, 255),
      "fuchsia"  => Color32.rgb(255, 0, 255),
      "gray"     => Color32.rgb(128, 128, 128),
      "green"    => Color32.rgb(0, 128, 0),
      "lime"     => Color32.rgb(0, 255, 0),
      "maroon"   => Color32.rgb(128, 0, 0),
      "navy"     => Color32.rgb(0, 0, 128),
      "olive"    => Color32.rgb(128, 128, 0),
      "purple"   => Color32.rgb(128, 0, 128),
      "red"      => Color32.rgb(255, 0, 0),
      "silver"   => Color32.rgb(192, 192, 192),
      "teal"     => Color32.rgb(0, 128, 128),
      "white"    => Color32.rgb(255, 255, 255),
      "yellow"   => Color32.rgb(255, 255, 0),
      "grey"     => Color32.rgb(128, 128, 128),
      "orange"   => Color32.rgb(255, 165, 0),
    }

    # "#rgb", "#rrggbb" or "#rrggbbaa" → Color32; CSS basic keywords
    # ("green", "red", …) → the table. nil on anything else (the
    # declaration is skipped, not guessed).
    def self.color(s : String) : Color32?
      t = css_unescape(s.strip)
      return NAMED_COLORS[t.downcase] if NAMED_COLORS.has_key?(t.downcase)
      # CSS `transparent` — a fully transparent black (works as a
      # background fill, a border color, anything a color fits)
      return Color32.new(0, 0, 0, 0) if t.downcase == "transparent"
      return nil unless t.starts_with?('#')
      hex = t[1..]
      hex = hex.chars.map { |c| "#{c}#{c}" }.join if hex.size == 3
      return nil unless hex.size == 6 || hex.size == 8
      pair = ->(i : Int32) { hex[i, 2].to_u8?(16) }
      r = pair.call(0)
      g = pair.call(2)
      b = pair.call(4)
      a = hex.size == 8 ? pair.call(6) : 255_u8
      return nil unless r && g && b && a
      Color32.new(r, g, b, a)
    end

    # CSS escape sequences in a token (CSS Syntax 4.3.8, the "consume
    # escaped code point" rule): `\HHHH` reads 1-6 hex digits plus one
    # optional whitespace terminator as a code point, `\X` (any other
    # char) as the literal X — `g\re\45n` names the green keyword.
    def self.css_unescape(s : String) : String
      return s unless s.includes?('\\')
      String.build do |b|
        i = 0
        n = s.size
        while i < n
          ch = s[i]
          if ch == '\\' && (m = s[i..].match(/\A\\([0-9a-fA-F]{1,6})(\r\n|[ \t\r\n\f])?/))
            hex = m[1]
            cp = hex.to_i?(16) || 0xFFFD
            b << cp.chr unless cp.zero? || cp > 0x10FFFF ||
                                (0xD800..0xDFFF).includes?(cp)
            i += m[0].size
          elsif ch == '\\'
            i += 1
            if i < n
              b << s[i]
              i += 1
            end
          else
            b << ch
            i += 1
          end
        end
      end
    end

    # "key: value; key: value" → the parsed per-key pairs (empty
    # keys/values dropped). CSS error handling: an invalid declaration
    # is ignored, not guessed — `background-image` takes `none` or a
    # comma list of <image>s (url()/gradient() calls); anything else
    # riding on the value ("url(x.png) repeat" — a shorthand tail in
    # the wrong property) is a parse error and drops the whole
    # declaration.
    #
    # m2-gc: мемо по строке — inline `style:` парсится на КАЖДЫЙ
    # рендер контейнера (div парсит дважды: #box_style +
    # #computed_font), сплит/strip/downcase рождали массив и строки
    # каждый кадр. Декларации — чистая функция строки (браузер тоже
    # парсит style-атрибут один раз и кэширует): результат шарится и
    # должен быть read-only (все текущие вызовы только итерируют или
    # копируют — map/reject/to_h). Бюджет 1024 записи с простым
    # обрезанием головы: генератор стилей (html_doc/провайдер) не
    # обязан быть детерминированным.
    DECL_CACHE_LIMIT = 1024

    @@decl_cache = {} of String => Array({String, String})

    def self.declarations(style : String) : Array({String, String})
      if (cached = @@decl_cache[style]?)
        return cached
      end
      decls = style.split(';').map do |decl|
        key, _, val = decl.partition(':')
        {key.strip.downcase, val.strip}
      end.reject do |k, v|
        next true if k.empty? || v.empty?
        next true if k == "background-image" && !background_image_value?(v)
        # CSS error handling (3.1): an invalid declaration drops at
        # parse time — a bad `color` (`'red'`, `#red`) must not sit in
        # the cascade overriding the previous valid one
        # (colors/colors-007). The `!important` flag strips BEFORE the
        # check — `green!important` is a valid color plus a flag, not
        # junk (cascade-009's `color: green!important`)
        next true if k == "color" &&
                     !color_value?(v.sub(/!\s*important\s*\z/i, ""))
        false
      end
      @@decl_cache.shift if @@decl_cache.size >= DECL_CACHE_LIMIT
      @@decl_cache[style] = decls
    end

    # A valid `color` property value: a color keyword/hex/functional
    # spelling, currentColor, or the universal keywords.
    def self.color_value?(v : String) : Bool
      t = v.strip.downcase
      return true if {"inherit", "initial", "unset", "revert",
                      "currentcolor"}.includes?(t)
      # locals, not the inline `!x.nil? || !y` spelling — the inline
      # form mis-evaluates here (the callers saw `true` on junk)
      c = color(v)
      r = rgba_color?(v)
      !c.nil? || !r.nil?
    end

    # A valid `background-image` value: `none` or a comma list of
    # url()/gradient() calls — after stripping the calls with their
    # names, nothing remains but commas and whitespace.
    def self.background_image_value?(v : String) : Bool
      return true if {"none", "inherit", "initial", "unset", "revert"}
        .includes?(v.strip.downcase)
      rest = v
      # strip the image calls (two passes cover a nested rgb() inside
      # a gradient())
      2.times do
        rest = rest.gsub(
          /((?:repeating-)?(?:linear|radial|conic)-gradient|url)\([^()]*\)/i, "")
      end
      return false unless rest.gsub(/[\s,]/, "").empty?
      v.downcase.includes?("url(") || v.downcase.includes?("gradient(")
    end

    # "rgb(r, g, b)" / "rgba(r, g, b, a)" → Color32 (a as 0..1 float);
    # nil on anything else.
    def self.rgba_color?(s : String) : Color32?
      inner = s[/a?\((.*)\)/, 1]?
      return nil unless inner
      parts = inner.split(',').map(&.strip)
      return nil unless parts.size == 3 || parts.size == 4
      rgb = parts.first(3).map do |p|
        p.to_f64?.try { |f| f.clamp(0.0, 255.0).to_u8 }
      end
      return nil unless rgb.all?
      a = 1.0
      if (p4 = parts[3]?)
        f4 = p4.to_f64?
        return nil unless f4
        a = f4.clamp(0.0, 1.0)
      end
      Color32.new(rgb[0].not_nil!, rgb[1].not_nil!, rgb[2].not_nil!,
        (a * 255.0).round.to_u8)
    end

    # The CSS `box-shadow` shorthand → BoxShadowSpec: an optional
    # `inset`, a color (#hex like #color, or rgb()/rgba() — spaces
    # after commas kept) and 2-4 lengths (`px` optional): x y blur
    # spread. The color token may sit anywhere among them, like CSS.
    # `none` or anything unparsable → nil (the declaration is
    # skipped, not guessed).
    def self.shadow(val : String) : BoxShadowSpec?
      tokens = [] of String
      val.split.each do |tok|
        # Re-join a token with an unbalanced "(" — "rgba(0, 0, 0, .4)"
        # split apart by the whitespace pass.
        if tokens.any? { |t| t.count('(') > t.count(')') }
          tokens[-1] = "#{tokens.last} #{tok}"
        else
          tokens << tok
        end
      end
      return nil if tokens.empty? || tokens.first == "none"
      rgba = ->(s : String) { rgba_color?(s) }
      inset = false
      nums = [] of Float64
      color : Color32? = nil
      tokens.each do |tok|
        if tok == "inset"
          inset = true
        elsif (c = color(tok) || rgba.call(tok))
          color = c
        elsif (n = tok.delete("px").to_f64?)
          nums << n
        else
          return nil
        end
      end
      return nil unless color && nums.size >= 2 && nums.size <= 4
      BoxShadowSpec.new(color.not_nil!, nums[2]? || 0.0, nums[3]? || 0.0,
        Vec2.new(nums[0], nums[1]), inset)
    end

    # The `url(...)` token of a background declaration (quotes
    # optional); nil when none.
    def self.background_url(val : String) : String?
      m = val.match(/url\(\s*['"]?([^'")]+?)['"]?\s*\)/i)
      m.try(&.[1])
    end

    # The `repeat` keyword group of a background declaration → the
    # engine's repeat symbols; nil when no keyword present.
    def self.background_repeat(val : String) : Symbol?
      tokens = val.split.map(&.downcase)
      return :no_repeat if tokens.includes?("no-repeat")
      return :repeat_x if tokens.includes?("repeat-x")
      return :repeat_y if tokens.includes?("repeat-y")
      :repeat if tokens.includes?("repeat")
    end

    # CSS `background-attachment`: true when the `fixed` keyword is
    # present (the pattern anchors to the viewport; `scroll`/`local`
    # stay the engine default).
    def self.background_fixed?(val : String) : Bool
      val.split.map(&.downcase).includes?("fixed")
    end

    # The CSS `background-position` → {fraction axes, X length, Y
    # length}: keywords/percentages ride the fraction axis (the CSS
    # `%` model resolves against (area − tile) at paint), lengths stay
    # `StyleLength`s (`px`/`em`/`ex` — resolved at paint where the
    # ambient font size lives). Keywords/percentages sit on their axis,
    # the other stays centered (CSS one-value form); the first of two
    # values is X unless it is a vertical keyword (CSS `bottom 5px`).
    # nil axes fall back to the fraction; all-nil when nothing
    # position-like is present.
    def self.background_position_spec(val : String) : {Vec2?, StyleLength?, StyleLength?}
      pos = ->(tok : String) do
        if (p = tok.rchop("%").to_f64?) && tok.ends_with?("%")
          {:frac, p / 100.0}
        elsif KEYWORD_POS[tok]?
          {:frac, KEYWORD_POS[tok]}
        elsif (l = StyleLength.parse?(tok))
          {:len, l}
        else
          nil
        end
      end
      tokens = val.split.map(&.downcase).select do |t|
        {"left", "right", "top", "bottom", "center"}.includes?(t) ||
          t.ends_with?("%") || !StyleLength.parse?(t).nil?
      end
      return {nil, nil, nil} if tokens.empty? || tokens.size > 2
      if tokens.size == 1
        t = tokens[0]
        kind, v = pos.call(t).not_nil!
        if kind == :len
          # one length: X offset, Y stays centered (CSS)
          return {Vec2.new(0.0, 0.5), v.as(StyleLength), nil}
        end
        f = v.as(Float64)
        # one value: the X axis, unless the token is a vertical keyword
        # (percentages/lengths are horizontal; CSS one-value form)
        return {Vec2.new(0.5, f), nil, nil} \
          if {"top", "bottom"}.includes?(t)
        return {Vec2.new(f, 0.5), nil, nil}
      end
      # two values: X first, unless the first is a vertical keyword —
      # or an ambiguous `center` facing a horizontal keyword (`center
      # left`: center takes the axis left does not — the CSS keyword
      # pairing rule)
      a, b = tokens[0], tokens[1]
      a, b = b, a if ({"top", "bottom"}.includes?(a) &&
                      !{"top", "bottom"}.includes?(b)) ||
                     (a == "center" && {"left", "right"}.includes?(b))
      ka, va = pos.call(a).not_nil!
      kb, vb = pos.call(b).not_nil!
      fx = ka == :len ? nil : va.as(Float64)
      fy = kb == :len ? nil : vb.as(Float64)
      ox = ka == :len ? va.as(StyleLength) : nil
      oy = kb == :len ? vb.as(StyleLength) : nil
      fr = (fx || fy) ? Vec2.new(fx || 0.0, fy || 0.5) : nil
      {fr, ox, oy}
    end

    # The position keywords → their axis fractions.
    KEYWORD_POS = {
      "left" => 0.0, "top" => 0.0, "center" => 0.5,
      "right" => 1.0, "bottom" => 1.0,
    }

    # The CSS `background` shorthand → the paintable color: a token
    # list (paren re-joined, like #shadow) where the color may sit
    # anywhere among the image/repeat/attachment/position keywords.
    # Keywords and `url()` images are skipped (the image pipeline is
    # a later phase — the color underneath still paints, as CSS
    # layering implies); nil when no color is named.
    # m2-gc: набор ключевых слов — КОНСТАНТА (19 вставок в свежий
    # Set на каждый парс каждого div-стиля каждый кадр — уловлено
    # alloc-логом); read-only.
    BACKGROUND_KEYWORDS = Set{"none", "transparent", "scroll", "fixed",
                              "local", "repeat", "repeat-x", "repeat-y",
                              "no-repeat", "space", "round", "top",
                              "bottom", "left", "right", "center",
                              "border-box", "padding-box", "content-box"}

    def self.background_fill(val : String) : Color32?
      tokens = [] of String
      val.split.each do |tok|
        # Re-join a token with an unbalanced "(" — "url(bg.png)",
        # "rgba(0, 0, 0, .4)" split apart by the whitespace pass.
        if tokens.any? { |t| t.count('(') > t.count(')') }
          tokens[-1] = "#{tokens.last} #{tok}"
        else
          tokens << tok
        end
      end
      fill : Color32? = nil
      tokens.each do |tok|
        next if tok.starts_with?("url(") ||
                BACKGROUND_KEYWORDS.includes?(tok.downcase)
        if (c = rgba_color?(tok) || color(tok))
          fill = c
        end
      end
      fill
    end

    # CSS border side name → the engine's side symbol (StrokeSides
    # order: top right bottom left).
    SIDES = {"top" => :top, "right" => :right,
             "bottom" => :bottom, "left" => :left}

    # One length token of a border declaration ("3px", "1in", "2",
    # the `thin`/`medium`/`thick` keywords) → px — CSS absolute units
    # on the 96px/inch reference pixel; bare numbers read as px, like
    # the engine's other style spellings. The font-relative units
    # (`1em`, `6ex`) and `%` resolve against the ambient context when
    # the caller has one (`ui` + the element's computed `font_size`,
    # the element's own family stack `fonts` for `ex` — see
    # #box_style) — with none they stay unresolved (nil). A negative
    # length is an invalid border width (CSS §border-width) — nil,
    # like junk. nil when the token is no length (`solid`, a color…).
    def self.border_len(tok : String, ui : Ui? = nil,
                        font_size : Float64? = nil,
                        fonts : Fonts? = nil) : Float64?
      t = tok.strip.downcase
      {"thin" => 1.0, "medium" => 3.0, "thick" => 5.0}[t]? ||
        t.to_f64?.try { |v| v >= 0 ? v : nil } ||
        StyleLength.parse?(t).try do |sl|
          # A negative length is an INVALID border-width (CSS §8.5 —
          # the declaration is dropped, the side falls back to the
          # initial `medium`): the absolute spelling rejects it here,
          # same as the resolved-at path below. Only LENGTH units
          # apply (CSS §border-width: `<length> | thin | medium |
          # thick`) — a `%` (and the viewport/env spellings) is an
          # invalid value, not a resolvable one.
          next nil unless {:px, :em, :ex, :in, :cm, :mm, :pt, :pc}
                           .includes?(sl.unit)
          px = sl.absolute_px
          next nil if px && px < 0
          px || begin
            next nil unless ui && font_size
            px = sl.resolve_at(font_size, ui, fonts)
            px && px >= 0 ? px : nil
          end
        end
    end

    # One CSS length of a style declaration ("10", "10px", `1in` —
    # the absolute units) → px; nil for relative units and junk. The
    # bare-number and px spellings the padding keys take.
    def self.style_len_px(val : String) : Float64?
      t = val.strip.downcase
      t.to_f64? || StyleLength.parse?(t).try(&.absolute_px)
    end

    # A CSS font-family value → the one family name the engine
    # resolves (`"Fira Sans", sans-serif` → Fira Sans): quotes off,
    # the first name of the comma list.
    def self.css_family_name(val : String) : String
      val.strip.gsub('"', "").gsub('\'', "").split(',')[0].strip
    end

    BORDER_STYLE_KEYWORDS = {"solid", "dashed", "dotted", "double",
                             "groove", "ridge", "inset", "outset"}

    BORDER_STYLE_SYMBOLS = {"solid" => :solid, "dashed" => :dashed,
                            "dotted" => :dotted, "double" => :double,
                            "groove" => :groove, "ridge" => :ridge,
                            "inset" => :inset, "outset" => :outset}

    # The CSS `font` shorthand (`font: 25px/1 Ahem`,
    # `font: italic bold 100px/1.2 "Fira Sans", sans-serif`) expanded
    # into the longhands the style consumers already know: returns
    # {"font-size" => …, "font-family" => …} (+ "line-height" when the
    # `/height` slot is present). The keywords that carry no size
    # (`font: caption` system fonts) expand to nothing. The family —
    # the tail after the size — keeps quotes/comma list as written.
    # The CSS `font` shorthand slots: `<system>` spellings aside, the
    # size token is `<absolute-size> | <relative-size> | <length-
    # percentage>` — a UNIT-BEARING number or a keyword. A bare number
    # (`900`, the weight slot) is never the size: matching it would
    # eat the weight and drop the whole shorthand.
    FONT_SIZE_WORDS = {"xx-small", "x-small", "small", "medium", "large",
                       "x-large", "xx-large", "larger", "smaller"}

    def self.font_shorthand(val : String) : Hash(String, String)
      res = {} of String => String
      toks = val.split
      size_i = toks.index do |t|
        t =~ %r{^[0-9.]+(px|pt|pc|in|cm|mm|em|rem|ex|%)(/|$)}i ||
          FONT_SIZE_WORDS.includes?(t.downcase)
      end
      return res unless size_i
      size_t = toks[size_i]
      if (slash = size_t.index('/'))
        lh = size_t[(slash + 1)..]
        res["line-height"] = lh unless lh.empty? || lh == "normal"
        size_t = size_t[0...slash]
      end
      res["font-size"] = size_t
      family = toks[(size_i + 1)..].join(" ")
      res["font-family"] = family unless family.empty?
      res
    end

    # One CSS margin length: the absolute units plus `auto` (0 in the
    # block flow — auto margins center only in the flex layer). The
    # font-relative units (`1em`, `1ex`) resolve against the element's
    # computed font when the caller has one (`ui` + `font_size`, the
    # family stack `fonts` for `ex` — see #box_style); a `%` resolves
    # against the CONTAINING BLOCK's width — every side, including
    # top/bottom (CSS 8.3: percentage margins refer to the width) —
    # read off the resolving Ui's region. The ui-less spellings keep
    # the px-only historical parse. nil for junk — the declaration is
    # dropped.
    def self.css_margin_len(val : String, ui : Ui? = nil,
                            font_size : Float64? = nil,
                            fonts : Fonts? = nil) : Float64?
      t = val.strip.downcase
      return 0.0 if t == "auto"
      n = style_len_px(t)
      if n.nil? && ui && font_size &&
         (sl = StyleLength.parse?(t)) && {:em, :ex}.includes?(sl.unit)
        n = sl.resolve_at(font_size, ui, fonts)
      elsif n.nil? && ui &&
            (sl = StyleLength.parse?(t)) && sl.unit == :percent
        n = sl.resolve(ui, :x)
      end
      n
    end

    # One CSS padding length — the margin vocabulary minus the
    # shortcuts (`auto` is no padding value) and the negatives
    # (CSS §box: padding values are never negative, a negative length
    # is an invalid declaration — nil, the declaration drops).
    def self.css_padding_len(val : String, ui : Ui? = nil,
                             font_size : Float64? = nil,
                             fonts : Fonts? = nil) : Float64?
      t = val.strip.downcase
      n = style_len_px(t)
      if n.nil? && ui && font_size &&
         (sl = StyleLength.parse?(t)) && {:em, :ex}.includes?(sl.unit)
        n = sl.resolve_at(font_size, ui, fonts)
      end
      n && n >= 0 ? n : nil
    end

    # The CSS margin shorthand (1-4 lengths, the TRBL expansion —
    # `margin: 8px`, `margin: 0 auto`, `margin: 1px 2px 3px`). The
    # font-relative tokens resolve against the element's computed
    # font when the caller has one (see #css_margin_len).
    def self.margin_box(val : String, ui : Ui? = nil,
                        font_size : Float64? = nil,
                        fonts : Fonts? = nil) : StyleBox?
      vals = val.split.map { |s| css_margin_len(s, ui, font_size, fonts) }
      return nil if vals.empty? || vals.any?(&.nil?)
      v = vals.compact
      case v.size
      when 1 then StyleBox.new(v[0], v[0], v[0], v[0])
      when 2 then StyleBox.new(v[0], v[1], v[0], v[1])
      when 3 then StyleBox.new(v[0], v[1], v[2], v[1])
      else        StyleBox.new(v[0], v[1], v[2], v[3])
      end
    end

    # The widget-level `style:` vocabulary — exactly the WidgetStyle
    # fields (CSS spellings accepted alongside the engine keys).
    def self.widget_style(style : String) : WidgetStyle
      ws = WidgetStyle.new
      declarations(style).each do |key, val|
        case key
        when "background", "background-color"
          ws.background = color(val)
        when "color", "text-color", "text_color"
          ws.text_color = color(val)
        when "stroke", "border-color"
          ws.stroke = color(val)
        when "selection_fill"
          ws.selection_fill = color(val)
        when "separator-color", "separator_color"
          ws.separator_color = color(val)
        when "hyperlink-color", "hyperlink_color"
          ws.hyperlink_color = color(val)
        when "font-size", "font_size"
          ws.font_size = border_len(val) || val.to_f64?
        when "font-family", "font_family"
          ws.font_family = val
        when "font"
          # The CSS `font` shorthand — expanded to the longhands the
          # widget style carries.
          fs = font_shorthand(val)
          if (sz = fs["font-size"]?)
            ws.font_size = border_len(sz) || sz.to_f64?
          end
          if (fam = fs["font-family"]?)
            ws.font_family = fam.strip.gsub('"', "").gsub('\'', "")
              .split(',')[0].strip
          end
        end
      end
      ws
    end

    # The mutable box paint parameters an inline `style:` may touch
    # on a container (nil = keep the call-site default). The
    # `position`/offset fields stay RAW strings (unit spellings like
    # "10%" pass through) — `ui.div` forwards them to `Ui#box`, whose
    # #box_positioning resolves them against the containing block.
    class BoxParams
      include ReusableObject

      property fill : Color32?
      property stroke : Color32?
      # CSS `border-style` (and the `border:` shorthand) — how the box
      # stroke re-styles (RectCmd#stroke_style): `:dashed`, `:dotted`,
      # `:double`, `:groove`, `:ridge`, `:inset`, `:outset`;
      # `:solid` is the plain stroke.
      property stroke_style : Symbol = :solid
      # The `border: <width> …` shorthand's width (nil = the call-site
      # default 1.0).
      property stroke_width : Float64?
      # CSS per-side borders (`border-left: 3px solid #f00`,
      # `border-top-width: 0`): width/color per side. A side absent
      # from both reads the uniform `stroke_width`/`stroke` when
      # #stroke_sides? resolves them.
      property side_widths : Hash(Symbol, Float64) = {} of Symbol => Float64
      property side_colors : Hash(Symbol, Color32) = {} of Symbol => Color32
      # CSS `border-style` gate: the uniform border paints only when a
      # non-none style keyword is in play (the initial style is none —
      # width/color alone paint nothing, like a browser). `none`/
      # `hidden` resets it; the last declaration wins.
      property style_on : Bool = false
      # The legacy engine `stroke:` spelling (vs the CSS
      # `border-color`): it keeps painting the uniform border without
      # a style keyword — back-compat for the engine's own styles.
      property legacy_stroke : Bool = false
      # The per-side form of `style_on` (`border-bottom: none`,
      # `border-left-style: solid`) — a side unset here falls back to
      # the uniform gate when #stroke_sides? resolves.
      property side_styles : Hash(Symbol, Bool) = {} of Symbol => Bool
      property rounding : Float64?
      property corners : CornerRadii?
      property margin : Vec2?
      # CSS `margin` — the OUTSIDE flow box (`margin: 60px`,
      # `margin-left: 2em`), unlike the historical `margin` argument
      # which behaves as padding. Resolved px per side; forwarded to
      # `Ui#box`'s `css_margin` (the flow-gap mechanism).
      property css_margin : StyleBox?
      # The `auto` keyword per horizontal side (`margin-left: auto`,
      # `margin: 0 auto`): `Ui#box` splits the containing block's free
      # space between them (CSS 10.3.3 — the centering/right-align
      # spelling). The px value stays 0 here.
      property margin_left_auto : Bool = false
      property margin_right_auto : Bool = false
      # CSS `direction` (`rtl`/`ltr`, inherited): the out-of-flow
      # static-position resolution reads it — a `left/top: auto`
      # absolute child of an rtl block pins its RIGHT margin edge at
      # the static position (CSS 10.3.7).
      property css_direction : String?
      # The element's computed font (CSS): the size/family the
      # font-relative lengths (`width: 1em`, `height: 2ex`) resolve
      # against — `Ui#box`'s `font_size`/`font_family` arguments.
      property css_font_size : Float64?
      property css_font_family : String?
      # CSS `padding` — the INSIDE insets (per-side, `padding: 10px 0`
      # and `padding-bottom: 200px` spell them apart, unlike the
      # historical `margin` Vec2 whose y insets top AND bottom).
      # Forwarded to `Ui#box`'s `css_padding`; wins over `margin`.
      property css_padding : StyleBox?
      # CSS `float` (`left`/`right`/`none`): the minimal right-float
      # slice lives in the html layer (`Html::Document#render_float`);
      # the raw keyword rides here.
      property float : String?
      # CSS `z-index`, ALREADY MAPPED to the engine `z:` argument
      # (`Html::Document#z_overlays` resolves the CSS paint-order
      # semantics — negative escapes to the root stacking context,
      # `auto` positioned lifts into the positioned band — and appends
      # the mapped value; `box_style` parses it 1:1). An invalid value
      # (`2.5` — CSS takes integers only) drops the declaration: nil.
      # Applies to positioned elements only — `div` gates on the
      # resolved `position`.
      property z_index : Int32?
      property position : String?
      property top : String?
      property right : String?
      property bottom : String?
      property left : String?
      # `display: flex` — the container becomes a flexbox (Ui#flex):
      # the CSS mode spellings stay raw strings (Flex.parse_* maps
      # them); `width`/`height` are the definite extents (px or %).
      property flex : Bool = false
      property flex_direction : String?
      property flex_justify : String?
      property flex_align : String?
      property flex_wrap : String?
      property gap : Float64?
      property width : String?
      property height : String?
      # CSS `box-shadow` on the box itself (`Html.shadow` parses the
      # shorthand) — painted by `Ui#box` under (outset) or over (inset)
      # the fill.
      property shadow : BoxShadowSpec?
      # CSS `transform` on the box — raw string (`Html`/`CssTransform`
      # parses); paint-only, applied by `Ui#box` around the whole
      # subtree like the appear transitions.
      property transform : String?
      property transform_origin : String?
      # CSS `overflow` on the box: "visible" lets the subtree paint
      # past the rounded shape (browser default), "hidden" forces the
      # clip (the engine default whenever a border radius is set).
      property overflow : String?
      # CSS `background-image`: the image url (resolved against the
      # document base before it reaches here) + the `repeat` mode and
      # the position as fractions of (area - tile) per axis (the CSS
      # keyword/percentage model); length offsets ride `bg_ox`/`bg_oy`
      # (px from the area origin — a fraction can't know (area - tile)
      # at parse time).
      property bg_image : String?
      property bg_repeat : Symbol = :repeat
      property bg_position : Vec2 = Vec2.zero
      # CSS `background-position` length offsets per axis (nil = the
      # fraction axis of `bg_position` applies) — `StyleLength`s, the
      # `em`/`ex` resolve at paint (the ambient font size lives there).
      property bg_ox : StyleLength? = nil
      property bg_oy : StyleLength? = nil
      # CSS `background-attachment: fixed` — the pattern anchors to
      # the viewport, the box clips (see Ui::BackgroundLayer#fixed).
      property bg_fixed : Bool = false

      # ReusableObject (m2-gc): к состоянию .new — div берёт BoxParams
      # из пула на каждый рендер, поля парсинга затираются здесь.
      # Побочные Hash'и чистятся на месте (не пересоздаются).
      def clear! : Nil
        @fill = nil
        @stroke = nil
        @stroke_style = :solid
        @stroke_width = nil
        @side_widths.clear
        @side_colors.clear
        @side_styles.clear
        @style_on = false
        @legacy_stroke = false
        @rounding = nil
        @corners = nil
        @margin = nil
        @css_margin = nil
        @margin_left_auto = false
        @margin_right_auto = false
        @css_direction = nil
        @css_font_size = nil
        @css_font_family = nil
        @css_padding = nil
        @float = nil
        @z_index = nil
        @position = nil
        @top = nil
        @right = nil
        @bottom = nil
        @left = nil
        @flex = false
        @flex_direction = nil
        @flex_justify = nil
        @flex_align = nil
        @flex_wrap = nil
        @gap = nil
        @width = nil
        @height = nil
        @shadow = nil
        @transform = nil
        @transform_origin = nil
        @overflow = nil
        @bg_image = nil
        @bg_repeat = :repeat
        @bg_position = Vec2.zero
        @bg_ox = nil
        @bg_oy = nil
        @bg_fixed = false
      end

      def initialize(@fill = nil, @stroke = nil, @rounding = nil,
                     @corners = nil, @margin = nil,
                     @position = nil, @top = nil, @right = nil,
                     @bottom = nil, @left = nil)
      end

      # The per-side declarations resolved into the
      # `Ui#box(stroke_sides:)` form; nil when no `border-<side>` key
      # touched the params (the uniform stroke path). A side paints
      # only when its style gate is on (its own or the uniform one —
      # CSS initial `border-style: none`); an on side takes its width
      # from the per-side declaration or the uniform default, its
      # color from the per-side declaration or `default_color`.
      # `uniform_on`: a legacy engine `stroke:`/`border-color:` was
      # declared — untouched sides fall back to the uniform stroke
      # even though no `border-style` keyword turned the gate on.
      def stroke_sides?(default_width : Float64,
                        default_color : Color32, uniform_on : Bool = false) : StrokeSides?
        return nil if side_widths.empty? && side_colors.empty? &&
                      side_styles.empty?
        # m2-gc: без кложуры — свежий Proc на каждый бокс каждый кадр
        # (уловлено alloc-логом); сторона — приватный метод.
        StrokeSides.new(side_stroke(:top, default_width, default_color, uniform_on),
          side_stroke(:right, default_width, default_color, uniform_on),
          side_stroke(:bottom, default_width, default_color, uniform_on),
          side_stroke(:left, default_width, default_color, uniform_on))
      end

      # One side of #stroke_sides?: a side turned on with no per-side
      # width token takes the uniform width the caller resolved
      # (`border-width` scalar or the initial `medium` 3px — the
      # caller's `||= 3.0` supplies it when no width was declared at
      # all; CSS 8.5.4: the width slots reset to medium when the style
      # is set and no length is spelled; `-1pt` is invalid and drops to
      # it). The uniform gates (`style_on`/`uniform_on`) keep the
      # caller's scalar.
      private def side_stroke(s : Symbol, default_width : Float64,
                              default_color : Color32,
                              uniform_on : Bool) : SideStroke
        on = side_styles[s]? || style_on || uniform_on
        width = side_widths[s]? || default_width
        SideStroke.new(on ? width : 0.0, side_colors[s]? || default_color)
      end
    end

    # The CSS `position` keywords, inline `style:` spelling → the
    # `Ui#box(position:)` symbols ("static"/unset read as nil — the
    # plain flow path).
    def self.position_sym(s : String?) : Symbol?
      case s
      when "relative" then :relative
      when "absolute" then :absolute
      when "fixed"    then :fixed
      else nil
      end
    end

    # The CSS `overflow` keywords → the `Ui#box(overflow:)` symbols
    # (anything else — including CSS scroll/auto — reads as nil, the
    # engine default: clip whenever a border radius is set).
    def self.overflow_sym(s : String?) : Symbol?
      case s
      when "visible" then :visible
      when "hidden"  then :hidden
      else nil
      end
    end

    # The container-level `style:` vocabulary — the box (div) paint
    # parameters (CSS spellings accepted alongside the engine keys).
    # `ui` is the element's Ui (the ambient style): it carries the
    # inherited font-size the font-relative border widths resolve
    # against.
    # The element's computed font (CSS): the final `font-size` /
    # `font-family` / `font` shorthand over the ambient Ui size — the
    # font the element's own font-relative lengths (`1em`, `1ex` in
    # `width:`/`height:`/border widths) resolve against, regardless of
    # declaration order relative to the consuming declaration. The
    # family picks the stack `ex` measures through (the ambient Ui may
    # still carry the parent's family). Shared by #box_style (border
    # widths) and #div (the definite extents).
    def self.computed_font(style : String?, ui : Ui?) : {Float64?, String?}
      return {nil, nil} if style.nil? || style.empty?
      decls = declarations(style)
      font_size : Float64? = ui.try(&.style.font_size)
      font_family : String? = nil
      if font_size
        decls.each do |key, val|
          case key
          when "font-size"
            font_size = border_len(val, ui, font_size) || font_size
          when "font-family"
            font_family = css_family_name(val)
          when "font"
            fs = font_shorthand(val)
            if (sz = fs["font-size"]?)
              font_size = border_len(sz, ui, font_size) || font_size
            end
            if (fam = fs["font-family"]?)
              font_family = css_family_name(fam)
            end
          end
        end
      end
      {font_size, font_family}
    end

    def self.box_style(style : String, base : BoxParams,
                       ui : Ui? = nil) : BoxParams
      decls = declarations(style)
      # CSS computed font: the element's final font declarations
      # (`font-size`, `font-family`, the `font` shorthand) are what
      # the font-relative border widths (`1em`, `6ex`) resolve
      # against — regardless of declaration order relative to the
      # border declarations (see #computed_font).
      font_size, font_family = computed_font(style, ui)
      fonts = if ui && font_family
        ui.ctx.fonts_for(font_family)
      else
        nil
      end
      # The computed font rides on the params: `Ui#box` resolves the
      # element's font-relative extents against it (CSS computed
      # font-size is inherited — the ambient Ui's size is the value
      # when no declaration overrides it).
      base.css_font_size = font_size
      base.css_font_family = font_family if font_family
      # CSS `color` — the element's computed ink: `currentColor` is the
      # initial border-color, so a border shorthand omitting the color
      # slot resets it HERE (not to the theme ink — the element's own
      # cascade color, `.test { border: solid 1em }` over
      # `div { color: green }` paints green).
      ink : Color32? = nil
      decls.each do |key, val|
        if key == "color"
          ink = color(val) || ink
        end
      end
      fallback_ink = ink || ui.try(&.style.visuals.text_color)
      decls.each do |key, val|
        case key
        when "background"
          # The shorthand RESETS background-color to its initial value
          # (transparent), then applies whatever it spells: a shorthand
          # without a color clears a previously declared color
          # (`background-color: red; background: bottom fixed` paints
          # nothing), with one it wins by declaration order.
          base.fill = background_fill(val)
          background_url(val).try { |u| base.bg_image = u }
          background_repeat(val).try { |r| base.bg_repeat = r }
          frac, ox, oy = background_position_spec(val)
          base.bg_position = frac if frac
          base.bg_ox = ox if ox
          base.bg_oy = oy if oy
          base.bg_fixed = true if background_fixed?(val)
        when "background-color"
          if (c = color(val))
            base.fill = c
          end
        when "background-image"
          base.bg_image = val.strip.downcase == "none" ? nil : background_url(val)
        when "background-repeat"
          base.bg_repeat = background_repeat(val) || :repeat
        when "background-position"
          frac, ox, oy = background_position_spec(val)
          base.bg_position = frac if frac
          base.bg_ox = ox if ox
          base.bg_oy = oy if oy
        when "background-attachment"
          base.bg_fixed = background_fixed?(val)
        when "stroke"
          # The engine's legacy spelling: a lone `stroke:` keeps
          # painting the uniform border (back-compat) — unlike the CSS
          # `border-color`, which the style gate turns off.
          base.stroke = color(val)
          base.legacy_stroke = true
        when "border-color"
          # `inherit`/`currentColor`: CSS — the keyword (as of
          # css-color-3 inherited as a keyword, border-color-012)
          # resolves at THIS element: the computed ink
          # (`.inner {border-color: inherit; color: green}` paints
          # green, not the ambient ink)
          base.stroke = color(val) ||
                        ({"inherit", "currentcolor"}.includes?(
                           val.strip.downcase) ? fallback_ink : nil)
        when "border-style"
          # CSS `border-style`: the keyword re-styles the uniform
          # stroke (dashed/dotted/double/groove/ridge/inset/outset);
          # `none`/`hidden` turn the border off (the style gate —
          # width/color alone paint nothing). VALIDATE FIRST: an
          # invalid value drops the declaration — junk must not turn
          # the border off, only `none`/`hidden` do.
          v = val.strip.downcase
          if BORDER_STYLE_KEYWORDS.includes?(v)
            base.style_on = true
            base.stroke_style = BORDER_STYLE_SYMBOLS[v].not_nil!
          elsif {"none", "hidden"}.includes?(v)
            base.style_on = false
          end
        when "border-width"
          # The uniform width longhand (1-4 values, CSS slot order
          # top right bottom left): one value → the scalar, several →
          # per-side widths (their style gate falls back to the
          # uniform `border-style`). VALIDATE FIRST: any invalid token
          # (junk, a negative length, the `%` unit — CSS §border-width
          # takes lengths only) drops the whole declaration.
          toks = val.split
          lens = toks.map { |t| border_len(t, ui, font_size, fonts) }
          next unless lens.all? && !lens.empty?
          if (w = lens[0]?)
            if lens.size == 1
              base.stroke_width = w
            else
              base.side_widths[:top] = w
              base.side_widths[:right] = lens[1]? || w
              base.side_widths[:bottom] = lens[2]? || lens[0]? || w
              base.side_widths[:left] = lens[3]? || lens[1]? || lens[0]? || w
            end
          end
        when "border"
          # The `border: <width> <style> <color>` shorthand (any order,
          # like CSS): width/color take their slots, a style keyword
          # re-styles the stroke and turns the border on, `none` turns
          # it off (the style gate). VALIDATE FIRST — CSS drops the
          # whole declaration when any token is invalid (a negative
          # width, junk) or a slot repeats (`border: red solid 1px
          # red`): nothing applies, not even the parseable part. The
          # shorthand RESETS the color component to its initial
          # `currentColor` at its cascade position (CSS: the omitted
          # slot is set, not left alone).
          bwidth : Float64? = nil
          bcol : Color32? = nil
          bstyle : String? = nil
          boff = false
          n_width = n_color = 0
          valid = true
          val.split.each do |tok|
            case tok.downcase
            when "solid", "dashed", "dotted", "double",
                 "groove", "ridge", "inset", "outset"
              bstyle = tok.downcase
            when "none", "hidden"
              boff = true
            else
              if (c = color(tok) || rgba_color?(tok))
                n_color += 1
                bcol = c
              elsif (n = border_len(tok, ui, font_size, fonts))
                n_width += 1
                bwidth = n
              else
                valid = false
                break
              end
            end
          end
          if valid && n_width <= 1 && n_color <= 1
            base.stroke_style = BORDER_STYLE_SYMBOLS[bstyle].not_nil! if bstyle
            base.style_on = !boff
            base.stroke_width = bwidth if bwidth
            base.stroke = bcol || fallback_ink
          end
        when "border-top", "border-right", "border-bottom", "border-left"
          # The per-side shorthand `border-<side>: <width> <style>
          # <color>` (any order, like CSS): the tokens take that side's
          # slots, `none` turns the side off (width 0). The same
          # validate-first contract as the uniform `border` above —
          # an invalid token or a repeated slot drops the declaration.
          side = SIDES[key[7..]]?
          next unless side
          swidth : Float64? = nil
          scol : Color32? = nil
          sstyle : String? = nil
          soff = false
          n_width = n_color = 0
          valid = true
          val.split.each do |tok|
            case tok.downcase
            when "none", "hidden"
              soff = true
            when "solid", "dashed", "dotted", "double",
                 "groove", "ridge", "inset", "outset"
              sstyle = tok.downcase
            else
              if (c = color(tok) || rgba_color?(tok))
                n_color += 1
                scol = c
              elsif (n = border_len(tok, ui, font_size, fonts))
                n_width += 1
                swidth = n
              else
                valid = false
                break
              end
            end
          end
          next unless valid && n_width <= 1 && n_color <= 1
          if soff
            base.side_widths[side] = 0.0
            base.side_styles[side] = false
          elsif sstyle
            base.side_styles[side] = true
          end
          base.side_widths[side] = swidth if swidth
          # the omitted color slot resets to `currentColor` (the
          # element's computed ink) — only when an ink is known (the
          # ui-less box_style spellings keep the previous color)
          if (c = scol || fallback_ink)
            base.side_colors[side] = c
          end
        when /^border-(top|right|bottom|left)-(width|color|style)$/
          # The per-side longhands: `-width` a length, `-color` a
          # color, `-style` the side's gate (`none`/`hidden` off).
          side = SIDES[$1]?
          next unless side
          case $2
          when "width"
            if (n = border_len(val, ui, font_size, fonts))
              base.side_widths[side] = n
            end
          when "color"
            if (c = color(val) || rgba_color?(val))
              base.side_colors[side] = c
            end
          when "style"
            # VALIDATE FIRST (CSS: an invalid `border-style` value
            # drops the declaration — junk must not turn the side
            # off, only `none`/`hidden` do)
            if BORDER_STYLE_KEYWORDS.includes?(val.strip.downcase)
              base.side_styles[side] = true
            elsif {"none", "hidden"}.includes?(val.strip.downcase)
              base.side_widths[side] = 0.0
              base.side_styles[side] = false
            end
          end
        when "border-radius", "rounding"
          # The CSS shorthand (1-4 radii, `px` optional): multi-value
          # parses per-corner, a single value stays the scalar it
          # always was.
          if (c = CornerRadii.parse?(val))
            if c.uniform?
              base.rounding = c.top_left
            else
              base.corners = c
            end
          else
            base.rounding = val.to_f64?
          end
        when "padding"
          # CSS §box: the 1-4 value TRBL expansion (`padding: 10px 0`,
          # `padding: 2em`), font-relative tokens against the element's
          # computed font. Padding values are never negative — any
          # invalid token drops the whole declaration (the margin
          # shorthand's validate-first contract).
          toks = val.split
          lens = toks.map { |t| css_padding_len(t, ui, font_size, fonts) }
          next unless !lens.empty? && lens.all?
          v = lens.compact
          base.css_padding = case v.size
            when 1 then StyleBox.new(v[0], v[0], v[0], v[0])
            when 2 then StyleBox.new(v[0], v[1], v[0], v[1])
            when 3 then StyleBox.new(v[0], v[1], v[2], v[1])
            else        StyleBox.new(v[0], v[1], v[2], v[3])
            end
          # the legacy uniform Vec2 rides too (the flex container path
          # forwards only it — asymmetric sides degrade to the pair)
          base.margin = Vec2.new(v[1]? || v[0], v[0])
        when "padding-x", "padding-left", "padding-right"
          if (n = css_padding_len(val, ui, font_size, fonts))
            m = base.margin || Vec2.zero
            base.margin = Vec2.new(n, m.y)
            p = base.css_padding || StyleBox.new(0.0, 0.0, 0.0, 0.0)
            base.css_padding = case key
              when "padding-left"  then StyleBox.new(p.top, p.right, p.bottom, n)
              when "padding-right" then StyleBox.new(p.top, n, p.bottom, p.left)
              else                      StyleBox.new(p.top, n, p.bottom, n)
              end
          end
        when "padding-y", "padding-top", "padding-bottom"
          if (n = style_len_px(val)) && n >= 0
            m = base.margin || Vec2.zero
            base.margin = Vec2.new(m.x, n)
            p = base.css_padding || StyleBox.new(0.0, m.x, 0.0, m.x)
            base.css_padding = case key
              when "padding-top"    then StyleBox.new(n, p.right, p.bottom, p.left)
              when "padding-bottom" then StyleBox.new(p.top, p.right, n, p.left)
              else                       StyleBox.new(n, p.right, n, p.left)
              end
          end
        when "margin"
          if (b = margin_box(val, ui, font_size, fonts))
            base.css_margin = b
          end
          # the auto sides ride separately (CSS 10.3.3 — see
          # `Ui#box`'s free-space split): TRBL expansion of the
          # 1-4 value shorthand
          toks = val.split
          auto = ->(i : Int32) { toks[i]?.try(&.strip.downcase) == "auto" }
          case toks.size
          when 1 then base.margin_left_auto = base.margin_right_auto = auto.call(0)
          when 2
            base.margin_left_auto = base.margin_right_auto = auto.call(1)
          when 3
            base.margin_left_auto = base.margin_right_auto = auto.call(1)
          else
            base.margin_left_auto = auto.call(3)
            base.margin_right_auto = auto.call(1)
          end
        when "margin-top", "margin-right", "margin-bottom", "margin-left"
          if (n = css_margin_len(val, ui, font_size, fonts))
            b = base.css_margin || StyleBox.new
            base.css_margin = case key
              when "margin-top"    then StyleBox.new(n, b.right, b.bottom, b.left)
              when "margin-right"  then StyleBox.new(b.top, n, b.bottom, b.left)
              when "margin-bottom" then StyleBox.new(b.top, b.right, n, b.left)
              else                      StyleBox.new(b.top, b.right, b.bottom, n)
              end
          end
          base.margin_left_auto = true if key == "margin-left" &&
                                          val.strip.downcase == "auto"
          base.margin_right_auto = true if key == "margin-right" &&
                                           val.strip.downcase == "auto"
        when "direction"
          # CSS §10 text direction — `ltr`/`rtl` only, whitespace
          # tolerated; any other value drops the declaration (CSS
          # parsing rules)
          v = val.strip.downcase
          base.css_direction = v if {"ltr", "rtl"}.includes?(v)
        when "position"
          base.position = val
        when "z-index"
          # CSS §z-index: an optional sign followed by digits — an
          # integer. Anything else (`auto`, `2.5`, junk) is not a
          # number here: `auto`/`inherit` were already resolved (or
          # mapped) by the document walk, and an invalid value drops
          # the declaration (z_index stays nil). The mapped value
          # clamps to the Int32 range the engine layers use — CSS
          # extremes (`2147483648`, `-2147483649`) clamp like a
          # browser's computed-value clamp, order preserved.
          v = val.strip.downcase
          if v =~ /^[+-]?\d+$/
            n = v.to_i64
            base.z_index = n.clamp(Int32::MIN.to_i64 + 1,
              Int32::MAX.to_i64 - 3).to_i32
          end
        when "float"
          base.float = val.strip.downcase
        when "top"
          base.top = val
        when "right"
          base.right = val
        when "bottom"
          base.bottom = val
        when "left"
          base.left = val
        when "display"
          base.flex = val.strip.downcase == "flex"
        when "flex-direction"
          base.flex_direction = val
        when "justify-content"
          base.flex_justify = val
        when "align-items"
          base.flex_align = val
        when "flex-wrap"
          base.flex_wrap = val
        when "gap"
          base.gap = val.to_f64?
        when "width"
          base.width = val
        when "height"
          base.height = val
        when "box-shadow", "shadow"
          base.shadow = shadow(val)
        when "transform"
          base.transform = val
        when "transform-origin"
          base.transform_origin = val
        when "overflow"
          base.overflow = val
        end
      end
      base
    end
  end

  class WidgetStyle
    # Copy every non-nil field of `other` onto self — the inline
    # `style:` layering for widgets that already carry overrides.
    def overlay(other : WidgetStyle) : self
      @text_color = other.text_color if other.text_color
      @background = other.background if other.background
      @stroke = other.stroke if other.stroke
      @selection_fill = other.selection_fill if other.selection_fill
      @separator_color = other.separator_color if other.separator_color
      @hyperlink_color = other.hyperlink_color if other.hyperlink_color
      @font_size = other.font_size if other.font_size
      @font_family = other.font_family if other.font_family
      @button_padding = other.button_padding if other.button_padding
      self
    end
  end

  class Context
    # `data_testid:` registry (the HTML `data-testid` attribute):
    # testid → the widget's Id, last writer wins, stable across
    # frames while the widget lives. Populated by the html aliases;
    # capybara selectors and the inspector read it to address widgets
    # without knowing the id hierarchy.
    def data_testids : Hash(String, Id)
      @data_testids ||= {} of String => Id
    end
  end

  class Context
    # One open list (`<ul>`/`<ol>`) in the frame — the innermost list
    # is the stack's last entry, one per nesting level. `li` reads the
    # top entry: bullet marker for a `ul`, the next number of its own
    # `ol` for an `ol` (a nested `ol` restarts at its `start`, like
    # the browser — hierarchical "2.1." markers are CSS counters, not
    # HTML). Lives on the Context because list bodies render through
    # child Ui instances; a stack — not a single counter — is what
    # keeps nested lists independent: a `ul` inside an `ol` shows
    # glyphs, and closing the nested list restores the outer
    # numbering untouched.
    class HTMLListScope
      # The number shown by this list's most recent `li` (start - 1
      # before any li).
      property counter : Int32

      def initialize(@ordered : Bool, start : Int32)
        @counter = start - 1
      end

      def ordered? : Bool
        @ordered
      end
    end

    property html_list_scopes : Array(HTMLListScope) = Array(HTMLListScope).new

    # `data_testid:` registry (the HTML `data-testid` attribute):
    # testid → the widget's Id, last writer wins, stable across
    # frames while the widget lives. Populated by the html aliases;
    # capybara selectors and the inspector read it to address widgets
    # without knowing the id hierarchy.
    def data_testids : Hash(String, Id)
      @data_testids ||= {} of String => Id
    end
  end

  class Ui
    # === shared attribute plumbing (private) =========================

    private def html_str(attrs, key : Symbol) : String?
      attrs[key]?.as?(String)
    end

    private def html_f64(attrs, key : Symbol) : Float64?
      case v = attrs[key]?
      when Float64 then v
      when Int32   then v.to_f64
      else nil
      end
    end

    private def html_hidden?(attrs) : Bool
      attrs[:hidden]? == true
    end

    private def html_disabled?(attrs) : Bool
      attrs[:disabled]? == true
    end

    # `hidden: true` skips the element; an explicit id keeps its
    # memory cell alive (HTML display:none — state survives).
    private def html_skip(attrs) : Nil
      if (id = html_str(attrs, :id))
        ctx.memory.use_id(Id.from(id))
      end
    end

    # Space-separated classes → the dotted style path.
    private def html_class_path(attrs) : String?
      html_str(attrs, :classes).try do |c|
        c.strip.empty? ? nil : c.strip.gsub(' ', '.')
      end
    end

    # A block under an optional style scope ("card" makes inner
    # widgets chain "card.button" etc.).
    private def html_scope(classes : String?, &block : Ui ->)
      if classes && !classes.empty?
        with_style_scope(classes) { |ui| block.call(ui) }
      else
        block.call(self)
      end
    end

    # The common path of every widget alias: id → inline style →
    # classes scope → disabled → sizing → add → tooltip → testid.
    # Returns nil when hidden.
    private def html_widget(widget : Widget, attrs) : Response?
      return html_skip(attrs) if html_hidden?(attrs)
      if (id = html_str(attrs, :id))
        widget.with_id(id)
      end
      if (style = html_str(attrs, :style))
        parsed = Html.widget_style(style)
        widget.style { |ws| ws.overlay(parsed) }
      end
      w = html_f64(attrs, :width)
      h = html_f64(attrs, :height)
      response = nil
      html_scope(html_class_path(attrs)) do |ui|
        add_one = ->(u : Ui) do
          if w && h
            u.add_sized(Vec2.new(w, h), widget)
          else
            u.add(widget)
          end
        end
        if html_disabled?(attrs)
          ui.enabled(false) { |dis| response = add_one.call(dis) }
        else
          response = add_one.call(ui)
        end
      end
      resp = response.not_nil!
      resp = resp.on_hover_text(html_str(attrs, :title).not_nil!) if attrs[:title]?
      if (testid = html_str(attrs, :data_testid))
        ctx.data_testids[testid] = resp.id
      end
      resp
    end

    # The container twin of #html_widget for method-based elements
    # (panels, selects): scope + disabled + hidden; the block runs
    # with the prepared Ui. Returns nil when hidden. Pass
    # `scoped: false` when the element itself already scopes its
    # contents (box's `style_class:`) — scopes NEST by dots, so an
    # outer "card" around a box scoped "card" would chain
    # "card.card.button" instead of "card.button".
    private def html_block(attrs, scoped : Bool = true, &block : Ui ->)
      return html_skip(attrs) if html_hidden?(attrs)
      if scoped && (path = html_class_path(attrs))
        html_scope(path) { |ui| html_run(ui, attrs, &block) }
      else
        html_run(self, attrs, &block)
      end
    end

    private def html_run(ui : Ui, attrs, &block : Ui ->)
      if html_disabled?(attrs)
        ui.enabled(false) { |dis| block.call(dis) }
      else
        block.call(ui)
      end
    end

    # === block structure (§5.2 direct aliases) =======================

    # `<div>` — the plain block container: `ui.box` in column flow.
    # CSS box, not the engine's chrome box: zero padding unless the
    # style declares `padding:` (a painted arg-box's window-padding
    # default is exml-box behavior) and square corners unless
    # `border-radius` says otherwise. `classes:` styles the box under
    # the class path; inline `style:` touches the box paint
    # (background/border/padding/rounding) and
    # positioning — `position: fixed; top: 10; left: 10` (CSS §position,
    # `absolute`/`fixed` take the box out of the flow, `relative`
    # shifts it; offsets take units: `10`, `"10%"`, `"2vw"`).
    def div(first_margin_top : Float64? = nil,
            absorb_child_margin : Bool = true, **attrs,
            &block : Ui ->) : Rect?
      return html_skip(attrs) if html_hidden?(attrs)
      # m2-gc: BoxParams из пула (div — самый частый контейнер exml/html;
      # свежий объект + три пустых Hash'а на каждый div каждый кадр —
      # уловлено alloc-логом). Параметры живут только до конца
      # html_block — релиз в ensure; стейт между кадрами не переносится.
      bp_pool = ctx.pool_for(Html::BoxParams) { Html::BoxParams.new }
      params = bp_pool.get
      if (style = html_str(attrs, :style))
        Html.box_style(style, params, self)
      end
      begin
        rect = nil
        html_block(attrs, scoped: false) do |ui|
          # CSS `background-image`: the texture loads here (the engine's
          # image seam), the tile size resolves at paint time from the
          # CSS intrinsic spec against the positioning area
          # (`Ui::BgIntrinsic#tile_for`), the pattern paints under the
          # box's contents (`Ui#box` reserved slot).
          # the element's computed font: the font-relative definite
          # extents (`width: 1ex` measures the element's own family —
          # see #computed_font)
          bg = nil
          if (src = params.bg_image) && !src.empty?
            tex = ui.ctx.load_image(src)
            if tex != 0
              bg = Ui::BackgroundLayer.new(tex, ui.ctx.image_intrinsic(src),
                params.bg_repeat, params.bg_position,
                params.bg_ox, params.bg_oy, params.bg_fixed)
            end
          end
          # CSS border resolution: the paint gate is the style (see
          # BoxParams#style_on — width/color alone paint nothing). A
          # border that is on takes its color from the declaration or
          # falls back to currentColor (the text ink), its width to
          # `medium` (3px) when none was declared; the legacy engine
          # `stroke:`-only spelling keeps the 1.0 uniform default.
          border_color = params.stroke
          border_width = params.stroke_width
          side_gate = params.side_styles.any? { |_, v| v }
          if params.style_on || side_gate
            border_color ||= ui.style.visuals.text_color
            border_width ||= 3.0
          else
            # CSS: width/color alone paint nothing (the initial border
            # style is none) — a declared border-color stays in
            # `params.stroke` for the side gates but turns no border on;
            # the legacy engine `stroke:`-only spelling keeps the
            # uniform border.
            border_color = nil unless params.legacy_stroke
          end
          # CSS per-side borders (`border-left: 3px solid #f00`): a sides
          # build switches #box/#flex onto the StrokeSides path. Untouched
          # sides fall back to the uniform stroke — or to nothing (width
          # 0, CSS `border-style: none`) when no uniform border was
          # declared, like a browser's `border-left:`-only element.
          sides = params.stroke_sides?(
            border_width || (params.stroke ? 1.0 : 0.0),
            border_color || ui.style.visuals.window_stroke,
            params.legacy_stroke)
          rect = if params.flex
            # `display: flex` — the div lays out by flexbox (Ui#flex):
            # children added through the block's Ui (widgets, nested
            # divs/rows) become flex items via #flex_capture. Per-child
            # factors are the Crystal/EXML API's (`f.child(grow:)`);
            # the html layer covers the container modes.
            ui.flex(
              direction: Flex.parse_direction(params.flex_direction),
              wrap: Flex.parse_wrap(params.flex_wrap) || :nowrap,
              justify: Flex.parse_justify(params.flex_justify),
              align: Flex.parse_cross_align(params.flex_align),
              gap: params.gap.try { |g| Vec2.new(g, g) },
              fill: params.fill, stroke: border_color,
              stroke_width: border_width,
              rounding: params.rounding || params.corners.try(&.max) || 0.0,
              margin: params.margin || Vec2.zero, corners: params.corners,
              stroke_sides: sides,
              style_class: html_class_path(attrs),
              position: Html.position_sym(params.position),
              top: params.top, right: params.right,
              bottom: params.bottom, left: params.left,
              width: params.width, height: params.height,
              bg_image: bg) { |_f| block.call(ui) }
          else
            # CSS `z-index` rides only on POSITIONED elements (the
            # static box ignores it — the document walk appends the
            # mapped value; the position gate is here)
            z_arg = Html.position_sym(params.position) ? params.z_index : nil
            ui.box(
              style_class: html_class_path(attrs),
              fill: params.fill, stroke: border_color,
              rounding: params.rounding || params.corners.try(&.max) || 0.0,
              margin: params.css_padding ? Vec2.zero : (params.margin || Vec2.zero),
              # CSS per-side `padding` (inside insets) — beats the
              # historical uniform `margin` argument when declared
              css_padding: params.css_padding,
              stroke_width: border_width || 1.0,
              stroke_style: params.stroke_style,
              corners: params.corners,
              stroke_sides: sides,
              shadow: params.shadow,
              transform: params.transform,
              transform_origin: params.transform_origin,
              overflow: Html.overflow_sym(params.overflow),
              position: Html.position_sym(params.position),
              top: params.top, right: params.right,
              bottom: params.bottom, left: params.left,
              z: z_arg,
              width: params.width, height: params.height,
              bg_image: bg,
              # The element's computed font: `1em`/`1ex` extents resolve
              # against it (CSS), not the Context default
              font_size: params.css_font_size,
              font_family: params.css_font_family,
              # CSS parent-first-child top margin collapse — the caller
              # (the document walker) knows the first in-flow block
              # child's declared margin
              first_margin_top: first_margin_top,
              # CSS 8.3.1 root no-collapse (see #box): false for the html
              # box — its own margin must not absorb the body's
              absorb_child_margin: absorb_child_margin,
              # CSS `margin` — the outside flow box (the div's
              # declaration vocabulary), reserves/collapses through the
              # flow-gap mechanism
              css_margin: params.css_margin,
              # the `auto` horizontal sides (`margin: 0 auto` centering
              # — CSS 10.3.3, see #box's free-space split)
              margin_left_auto: params.margin_left_auto,
              margin_right_auto: params.margin_right_auto,
              # CSS `direction: rtl` — the static-position side for the
              # box's out-of-flow children (see #placed_box)
              css_direction: params.css_direction,
              # CSS block flow: divs stack contiguously (margins only)
              flow_gap: 0.0,
              &block
            )
          end
        end
      ensure
        bp_pool.release(params)
      end
      rect
    end

    # `<span>` — the inline container: a no-wrap horizontal row.
    def span(**attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs) do |ui|
        ui.horizontal(wrap: false) { |row| rect = block.call(row) }
      end
      rect
    end

    # `<header>` / `<footer>` / `<nav>` / `<aside>` / `<main>` — the
    # layout regions, delegating to the Context panels. `nav`/`aside`
    # take `side: :left|:right` (nav defaults left, aside right).
    def header(**attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs) do |ui|
        rect = ui.ctx.top_panel(id: html_str(attrs, :id) || "header",
          &block)
      end
      rect
    end

    def footer(**attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs) do |ui|
        rect = ui.ctx.bottom_panel(id: html_str(attrs, :id) || "footer",
          &block)
      end
      rect
    end

    def nav(side : Symbol = :left, **attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs) do |ui|
        rect = ui.ctx.side_panel(side,
          id: html_str(attrs, :id) || "nav", &block)
      end
      rect
    end

    def aside(side : Symbol = :right, **attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs) do |ui|
        rect = ui.ctx.side_panel(side,
          id: html_str(attrs, :id) || "aside", &block)
      end
      rect
    end

    def main(**attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs) do |ui|
        rect = ui.ctx.central_panel(id: html_str(attrs, :id) || "main",
          &block)
      end
      rect
    end

    # `<dialog>` — the modal card: `Context#modal`. Returns the
    # footer button clicked this frame (nil otherwise).
    def dialog(id : String = "dialog", width : Float64 = 480.0,
               title : String? = nil, buttons : Array(String) = [] of String,
               **attrs, &block : Ui ->) : String?
      ctx.modal(id: id, width: width, title: title, buttons: buttons,
        &block)
    end

    # `<iframe>` — an embedded floating window over the content:
    # `Context#embedded_window`.
    def iframe(id : String, title : String? = nil, width : Float64 = 460.0,
               frame : Symbol = :classic, **attrs, &block : Ui ->) : Bool
      ctx.embedded_window(id, title, width, frame, &block)
    end

    # === text (§5.3 sugar) ===========================================

    # `<p>` — a paragraph: a label with breathing room above and
    # below (the CSS UA default `1em` margins).
    def p(text : String, **attrs) : Response?
      allocate_space(Vec2.new(0.0, style.font_size))
      html_widget(Label.new(text), attrs).tap do
        allocate_space(Vec2.new(0.0, style.font_size))
      end
    end

    # `<h1>`..`<h6>` — the CSS heading scale (2em…0.67em, bold).
    {% for pair in { {1, 2.0}, {2, 1.5}, {3, 1.17},
                     {4, 1.0}, {5, 0.83}, {6, 0.67} } %}
      def h{{ pair[0].id }}(text : String, **attrs) : Response?
        html_widget(Label.new(RichText.new(text)
          .size(style.font_size * {{ pair[1] }}).bold), attrs)
      end
    {% end %}

    # `<strong>`/`<em>`/`<code>`/`<mark>`/`<small>`/`<sub>`/`<sup>` —
    # styled text runs (RichText). `mark` tints with the text
    # selection color; `sub`/`sup` shrink to 0.75em and shift the
    # baseline below/above the line (see #html_script_run).
    def strong(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text).bold), attrs)
    end

    def em(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text).italic), attrs)
    end

    # `<s>`/`<del>` — strikethrough runs (`<strike>` is the deprecated
    # spelling of `<s>`); `<u>` — underline. 1:1 with the browser's
    # inline text presentation.
    def s(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text).strikethrough), attrs)
    end

    def del(text : String, **attrs) : Response?
      s(text, **attrs)
    end

    def strike(text : String, **attrs) : Response?
      s(text, **attrs)
    end

    def u(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text).underline), attrs)
    end

    def code(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text).code), attrs)
    end

    def mark(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text)
        .color(ctx.style.visuals.text_selection)), attrs)
    end

    def small(text : String, **attrs) : Response?
      html_widget(Label.new(RichText.new(text)
        .small(style.font_size)), attrs)
    end

    # sub: baseline dropped 0.25em below the parent line's; sup:
    # raised 0.35em above it (browser ballpark for
    # `vertical-align: sub/super` at a 0.75em script size).
    def sub(text : String, **attrs) : Response?
      html_script_run(text, style.font_size * 0.25, attrs)
    end

    def sup(text : String, **attrs) : Response?
      html_script_run(text, -style.font_size * 0.35, attrs)
    end

    # sub/sup core: the 0.75em run on a FULL line-height rect (via
    # Label#line_height inflation), so the row's cross-axis centering
    # (#allocate_space centers every widget by its rect height)
    # aligns its em center with the sibling labels' — and the galley
    # shifted by the baseline delta: the parent line's baseline sits
    # (asc+desc)/2 below the row-box center (WrapState#emit_row's
    # shared-baseline formula), so the shift is that offset plus the
    # drop/raise, minus the small run's own em-center offset. In a
    # horizontal row the script also hugs its base letter: the row's
    # item_spacing.x is a WORD gap, an inline script box has none.
    private def html_script_run(text : String, drop : Float64,
                                attrs) : Response?
      size = style.font_size
      asc, desc = fonts.metrics_at(size)
      s_asc, s_desc = fonts.metrics_at(size * 0.75)
      label = Label.new(RichText.new(text).size(size * 0.75))
      label.line_height = Fonts::LINE_H_FACTOR / 0.75
      label.baseline_shift =
        (asc + desc) / 2.0 + drop - (s_asc + s_desc) / 2.0
      if layout.horizontal? && cursor.x > max_rect.min.x
        self.cursor = Pos2.new(
          cursor.x - style.spacing.item_spacing.x, cursor.y)
      end
      html_widget(label, attrs)
    end

    # `<pre>` — preformatted monospace text, no soft wrap, in its own
    # horizontal scroll region (`hbar: :bottom`). The height is the
    # text's own (one line height per source line, plus padding) — a
    # content-sized block like the browser's `<pre>`, NOT the full
    # available height a bare scroll area would take (in an unbounded
    # parent that would swallow the rest of the page).
    def pre(text : String, line_height : Float64? = nil,
            font_size : Float64? = nil, **attrs) : Rect?
      # the walk chain's font-size (CSS: `pre` inherits it — the UA
      # sheet only forces the monospace FAMILY, not the size); nil
      # keeps the ambient size
      fs = font_size || style.font_size
      # the Label multiplier (`1` = the font's own size per line); the
      # height estimate resolves it against the resolved font size
      lh_px = line_height ? line_height * fs : fs * Fonts::LINE_H_FACTOR
      height = text.count('\n') * lh_px + lh_px + 8.0
      # the pre owns a box (the `style:` margins — the UA `pre
      # {margin: 1em 0}` — reserve through the box's css_margin)
      rect = nil
      div(**attrs) do |ui|
        rect = ui.scroll_area(max_height: height, hbar: :bottom,
          show_bars: false) do |area|
          # `show_bars: false` (CSS `scrollbar-width: none`): the UA
          # `pre` never scrolls vertically (the box is its content's
          # own height) and no strips are reserved — the text takes
          # the full extent
          rt = RichText.new(text).code
          rt = rt.size(fs) if font_size
          # the cascade ink (`color: green` on the pre or an ancestor —
          # the c14-classes corpus): the code-grey only when no
          # declared color rides the style
          if (style = html_str(attrs, :style)) &&
             (c = Html.widget_style(style).text_color)
            rt = rt.color(c)
          end
          area.add(Label.new(rt, wrap: false,
            line_height: line_height))
        end
      end
      rect
    end

    # `<br>` — a hard wrap break: pushes the rest of the row to the
    # next line through #end_line, the requested-break layout
    # primitive (works in no-wrap rows like span, where the implicit
    # wrap of #allocate_space never fires). A no-op in vertical flow,
    # where every widget already starts its own line.
    def br : Nil
      end_line
    end

    # `<hr>` — the horizontal rule.
    def hr(**attrs) : Response?
      html_widget(Separator.new, attrs)
    end

    # `<blockquote>` — a quoted block: a padded frame with an accent
    # stroke on the LEFT edge only.
    def blockquote(**attrs, &block : Ui ->) : Rect?
      return html_skip(attrs) if html_hidden?(attrs)
      accent = style.visuals.selection_fill
      left = SideStroke.new(3.0, accent)
      none = SideStroke.new(0.0, accent)
      rect = nil
      html_block(attrs, scoped: false) do |ui|
        rect = ui.box(
          fill: ui.style.visuals.panel_fill,
          stroke_sides: StrokeSides.new(none, none, none, left),
          margin: Vec2.new(12.0, 8.0),
          style_class: html_class_path(attrs),
          &block
        )
      end
      rect
    end

    # `<fieldset>` — a framed group with its `<legend>` caption riding
    # the TOP border, the browser's geometry: the box's top side stays
    # off (width 0) and is redrawn manually as two segments around the
    # caption — bold text vertically centered on the border line. The
    # painter commands land after the box's, so the caption draws on
    # top of the frame. `fieldset { stroke: dim }` in the gallery's
    # ECSS: the frame is the theme's dim window stroke.
    def fieldset(legend : String, **attrs, &block : Ui ->) : Rect?
      rect = nil
      html_block(attrs, scoped: false) do |ui|
        stroke = ui.style.visuals.window_stroke
        off = SideStroke.new(0.0, stroke)
        on = SideStroke.new(1.0, stroke)
        legend_size = ui.ctx.fonts_for(nil, bold: true)
          .measure(legend, ui.style.font_size * 0.9)
        rect = ui.box(
          stroke_sides: StrokeSides.new(off, on, on, on),
          style_class: html_class_path(attrs),
          margin: Vec2.new(10.0, 8.0)) do |inner|
          # the caption's lower half hangs into the frame: content
          # clears it by half a legend line
          inner.allocate_space(Vec2.new(0.0, legend_size.y * 0.5))
          block.call(inner)
        end
        paint_legend_on_border(ui, rect.not_nil!, legend, legend_size, stroke)
      end
      rect
    end

    # The two top-border segments + the caption between them. The line
    # sits at edge + width/2 (the same centerline an ON top side would
    # occupy) and is shortened by the corner rounding like the sides.
    private def paint_legend_on_border(ui : Ui, frame : Rect, legend : String,
                                       legend_size : Vec2,
                                       stroke : Color32) : Nil
      gap = 4.0
      rad = 6.0
      y = frame.min.y + 0.5
      x0 = frame.min.x + 14.0
      x1 = x0 + legend_size.x
      left_end = x0 - gap
      right_start = x1 + gap
      seg_left = frame.min.x + rad
      seg_right = frame.max.x - rad
      if left_end > seg_left
        ui.painter.line(Pos2.new(seg_left, y), Pos2.new(left_end, y),
          1.0, stroke)
      end
      if right_start < seg_right
        ui.painter.line(Pos2.new(right_start, y), Pos2.new(seg_right, y),
          1.0, stroke)
      end
      ui.painter.text(Pos2.new(x0, y), legend,
        ui.style.font_size * 0.9, ui.style.visuals.text_color, bold: true)
    end

    # === lists (§5.3 — the one new primitive) ========================

    # `<ul>` — an indented list of `li` rows (bullet markers).
    def ul(**attrs, &block : Ui ->) : Rect?
      list_block(attrs, ordered: false, start: 1, &block)
    end

    # `<ol start: 1>` — a numbered list; `li` rows number themselves
    # through the list scope stack (a nested `ol` restarts at its own
    # `start`, like the browser).
    def ol(start : Int32 = 1, **attrs, &block : Ui ->) : Rect?
      list_block(attrs, ordered: true, start: start, &block)
    end

    # `<li>` — one list row: a marker (bullet or the `ol` counter)
    # plus the content. Text form and block form (nested lists).
    def li(text : String, **attrs) : Response?
      resp = nil
      li_row(attrs) do |ui|
        lbl = Label.new(text)
        # the cascade color/size reach the run (the c32-cascading
        # corpus styles `body *` — a bare `ui.label` ignored them)
        if (style = html_str(attrs, :style))
          parsed = Html.widget_style(style)
          lbl.style { |ws| ws.overlay(parsed) }
        end
        resp = ui.add(lbl)
      end
      resp
    end

    def li(**attrs, &block : Ui ->) : Rect?
      rect = nil
      li_row(attrs) { |ui| rect = block.call(ui) }
      rect
    end

    private def list_block(attrs, ordered, start, &block : Ui ->) : Rect?
      ctx.html_list_scopes.push(Context::HTMLListScope.new(ordered, start))
      begin
        rect = nil
        # the cascade margin over the UA reserve (`body * { margin: 0 }`
        # strips the list indent — the c32-cascading corpus); undeclared
        # sides keep the default
        margin = Vec2.new(14.0, 2.0)
        if (style = html_str(attrs, :style))
          decls = Html.declarations(style).to_h
          if (v = decls["margin-left"]?) && (n = Html.border_len(v))
            margin.x = n
          elsif (v = decls["margin"]?)
            toks = v.split.map { |t| Html.border_len(t) }
            if (t = toks[3]? || toks[1]? || toks[0]?)
              margin.x = t
            end
            if (t = toks[0]?)
              margin.y = t
            end
          end
        end
        html_block(attrs, scoped: false) do |ui|
          rect = ui.box(margin: margin,
            # CSS block flow: lists stack contiguously like divs —
            # margins only, no engine gap to the next sibling (the
            # c32-cascading corpus: `body * { margin: 0 }` must leave
            # the list flush with the following block)
            flow_gap: 0.0,
            style_class: html_class_path(attrs)) do |inner|
            block.call(inner)
          end
        end
        rect
      ensure
        ctx.html_list_scopes.pop
      end
    end

    # Marker-to-content gap, HTML style: a browser's outside marker
    # hugs the text (its right edge sits at the content box edge), so
    # the gap is a small fixed tab — not the layout's item_spacing.
    LI_MARKER_GAP = 5.0

    private def li_row(attrs, &block : Ui ->)
      # CSS `list-style: none` strips the marker (the c32-cascading
      # corpus — `body * { list-style: none }`)
      marker = li_marker
      if (style = html_str(attrs, :style)) &&
         Html.declarations(style).any? { |k, v|
           k == "list-style" || k == "list-style-type"
         } && Html.declarations(style).any? { |k, v|
           (k == "list-style" || k == "list-style-type") &&
           v.strip.downcase.in?("none")
         }
        marker = ""
      end
      html_scope(html_class_path(attrs)) do |ui|
        ui.horizontal(wrap: false) do |row|
          if marker.empty?
            # CSS `list-style: none` strips the marker: the content
            # opens flush at the LINE start (no marker, no gap — the
            # c32-cascading corpus: `body * { list-style: none }`)
            block.call(row)
            next
          end
          row.label(marker)
          # The label already advanced the cursor by item_spacing.x —
          # pull it back so the net gap is exactly LI_MARKER_GAP.
          row.cursor = row.layout.advance(row.cursor, Vec2.zero,
            Vec2.new(LI_MARKER_GAP - row.style.spacing.item_spacing.x, 0.0))
          block.call(row)
        end
      end
    end

    # The innermost open list decides the marker: a bullet in a `ul`
    # (or outside any list), otherwise that `ol`'s own counter —
    # plain HTML numbering, a nested list restarts at its `start`.
    private def li_marker : String
      scopes = ctx.html_list_scopes
      return "•" if scopes.empty? || !scopes.last.ordered?
      scopes.last.counter += 1
      "#{scopes.last.counter}."
    end

    # === links, media, forms (§5.2 direct aliases) ===================

    # `<a>` — a hyperlink. Two forms: `a("Docs", href: url)` and the
    # bare `a(href: url)` (the URL is the label). Every link opens
    # through SystemPorts (the browser's default target behavior).
    def a(text : String, href : String, **attrs) : Response?
      html_widget(Hyperlink.new(text, href), attrs)
    end

    def a(href : String, **attrs) : Response?
      a(href, href, **attrs)
    end

    # `<img src: alt:>` — an image file (decoded and cached per path
    # through `Context#load_image`); width/height default to the
    # image's pixel size (a lone axis keeps the aspect), `alt:` is
    # the tooltip fallback when `title:` is absent. An inline
    # `border-radius` clips the picture itself (CSS replaced-element
    # semantics — `#html_img_rounding`).
    def img(src : String, **attrs) : Response?
      return html_skip(attrs) if html_hidden?(attrs)
      natural = ctx.image_size(src) || Vec2.new(100.0, 100.0)
      w = html_f64(attrs, :width)
      h = html_f64(attrs, :height)
      # CSS `width`/`height` in the inline style (px, %…): the
      # attribute-less sizing path of a styled <img>. A `%` resolves
      # against the containing block's content extent — the SAME base
      # the `width`/`height` ATTRIBUTES use (#html_img_length), not the
      # row's spacing-adjusted percent base (a replaced element has no
      # sibling to share the line with: `img{width:100%}` fills the
      # block like `width="100%"`).
      if style = html_str(attrs, :style)
        Html.declarations(style).each do |key, val|
          case key
          when "width"
            w ||= if (pct = val.strip.rchop("%").to_f64?) &&
                      val.strip.ends_with?("%")
                    pct / 100.0 * available_width
                  else
                    StyleLength.parse?(val).try(&.resolve(self, :x))
                  end
          when "height"
            h ||= if (pct = val.strip.rchop("%").to_f64?) &&
                      val.strip.ends_with?("%")
                    pct / 100.0 * available_height
                  else
                    StyleLength.parse?(val).try(&.resolve(self, :y))
                  end
          end
        end
      end
      size = if w && h
               Vec2.new(w, h)
             elsif w
               Vec2.new(w, w / natural.x * natural.y)
             elsif h
               Vec2.new(h / natural.y * natural.x, h)
             else
               natural
             end
      texture = ctx.load_image(src)
      image = Image.new(texture, size)
      image.rounding = html_img_rounding(attrs, size)
      resp = html_widget(image, attrs)
      if resp && (tip = html_str(attrs, :title) || html_str(attrs, :alt))
        resp.on_hover_text(tip)
      end
      resp
    end

    # The inline `border-radius`/`rounding` of an `<img>`: the CSS
    # shorthand (1-4 radii, `px` optional), plus the two half-of-short-
    # side spellings — CSS `50%` (the avatar/circle idiom) and the
    # engine keyword "capsule". Resolved against the final size here
    # because a radius only means something once the size exists. nil
    # when the style names no radius.
    private def html_img_rounding(attrs, size : Vec2) : CornerRadii?
      style = html_str(attrs, :style) || return nil
      Html.declarations(style).each do |key, val|
        next unless {"border-radius", "rounding"}.includes?(key)
        v = val.strip
        return CornerRadii.uniform({size.x, size.y}.min / 2.0) \
          if v == "50%" || v == "capsule"
        return CornerRadii.parse?(v)
      end
      nil
    end

    # `<input>` — a text field (HTML `input[type=text]`):
    # `placeholder:` is the hint, `required: true`/`pattern:` the
    # constraint attributes (see `#form` — the `:invalid` state and
    # the submit gate). Buffer form (block = oninput) and Signal form
    # (write-back, no block).
    def input(buffer : String, **attrs, &on_change : String ->) : Response?
      edit = TextEdit.new(buffer, hint: html_str(attrs, :placeholder))
      edit.required if attrs[:required]? == true
      if (p = html_str(attrs, :pattern))
        edit.pattern(Regex.new(p)) # raises ArgumentError — app-side bug
      end
      resp = html_widget(edit, attrs)
      if resp && resp.changed? && (text = resp.widget_text)
        on_change.call(text)
      end
      resp
    end

    def input(sig : Signal(String), **attrs) : Response?
      edit = TextEdit.new(sig.value, hint: html_str(attrs, :placeholder))
      edit.required if attrs[:required]? == true
      if (p = html_str(attrs, :pattern))
        edit.pattern(Regex.new(p)) # raises ArgumentError — app-side bug
      end
      resp = html_widget(edit, attrs)
      if resp && resp.changed? && (text = resp.widget_text)
        sig.value = text
      end
      resp
    end

    # `<form>` — the validation scope, no server to submit to: the
    # block runs with the form pushed (inputs inside register their
    # validity), `form.submit_button` gates the submit on all of them
    # and a blocked attempt reveals every field's `:invalid` state
    # (browser submit semantics — see form.cr). No layout and no
    # paint: children flow in the parent like any other block alias.
    def form(id : String, **attrs, &block : Ui, Form ->) : Nil
      return html_skip(attrs) if html_hidden?(attrs)
      html_block(attrs) do |ui|
        form = Form.new(ui, Id.from(id))
        ui.ctx.push_form(form.id)
        begin
          block.call(ui, form)
        ensure
          ui.ctx.pop_form
        end
      end
    end

    # `<select>` — a dropdown. `selected:` the current option; the
    # block is `onchange`. Signal form writes the pick back.
    def select(id : String, selected : String, options : Array(String),
               **attrs, &on_select : String ->) : Bool?
      picked = false
      html_block(attrs) do |ui|
        picked = ui.combo_box(id, selected, options) do |opt|
          on_select.call(opt)
        end
      end
      picked
    end

    def select(id : String, sig : Signal(String),
               options : Array(String), **attrs) : Bool?
      picked = false
      html_block(attrs) do |ui|
        picked = ui.combo_box(id, sig, options)
      end
      picked
    end

    # `<progress>`/`<meter>` — the progress bar (0.0..1.0).
    def progress(fraction : Float64, text : String? = nil,
                 **attrs) : Response?
      html_widget(ProgressBar.new(fraction, text), attrs)
    end

    def meter(fraction : Float64, text : String? = nil,
              **attrs) : Response?
      progress(fraction, text, **attrs)
    end

    # `<details>` — a collapsible section; `summary:` is the header
    # line, `open:` the initial state. The block is the body.
    def details(summary : String, open : Bool = false, **attrs,
                &block : Ui ->) : Response?
      return html_skip(attrs) if html_hidden?(attrs)
      header = CollapsingHeader.new(summary, default_open: open)
      resp = nil
      html_scope(html_class_path(attrs)) do |ui|
        resp = header.show(ui) { |body| block.call(body) }
      end
      if (r = resp) && (title = html_str(attrs, :title))
        r = r.on_hover_text(title)
      end
      resp
    end
  end
end
