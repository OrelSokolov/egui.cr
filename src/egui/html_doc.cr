# NativeHTML documents — rendering real HTML source, as written.
#
# `require "egui/html_doc"` (pulls "egui/html"): an HTML document
# string is parsed at RUNTIME (libxml2 HTML parser through the stdlib
# `XML` module) and rendered natively — exactly what is written inside
# `<body>` comes out on screen, no converter, no exml step, no
# per-document codegen. This is the leg the browser test suites
# (web-platform-tests) plug into: a `.html`/`.xht` file goes in, the
# page comes out.
#
# First-pass contract (the full cascade — descendant/pseudo selectors,
# inheritance, @media — is still ahead):
#   * the `<html>`/`<head>` wrappers are skipped; `<script>`, `<link>`,
#     `<meta>` are ignored;
#   * `<style>` blocks ARE parsed: simple selectors (tag, `.class`,
#     `#id`, compounds like `div.card`, comma groups) match per element
#     and their declarations ride onto the element as if written in
#     its `style` attribute — document order, the inline attribute
#     last (the author-sheet → inline layering);
#   * `class`/`id` otherwise carry no visual effect;
#   * attributes with default-presentation semantics ARE honored:
#     `img src/width/height/alt`, `a href`, `ol start`, `li value`,
#     `hidden`, `pre` whitespace, `button/input value`.
#
# Block elements lay out in the column flow, runs of inline siblings
# in a wrapping row (`Ui#horizontal(wrap: true)`) — the engine's word
# gap stands in for inter-word spaces (whitespace runs between inline
# nodes are dropped, like the collapsed space of HTML).

require "./html"
require "xml"

module Egui
  module Html
    class Document
      # Elements that start their own block in the flow; everything
      # else (known or unknown — the HTML default for unknown tags)
      # renders inline.
      BLOCK_TAGS = Set{"p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                       "ul", "ol", "li", "dl", "dt", "dd", "pre",
                       "blockquote", "hr", "table", "tr", "td", "th",
                       "address", "article", "section", "aside", "nav",
                       "header", "footer", "main", "figure",
                       "figcaption", "form", "fieldset", "details",
                       "summary", "center", "hgroup"}

      # CSS `display` keywords that make the element participate in
      # the CSS table model (rendered by the real table layout, not
      # the div approximation).
      TABLE_DISPLAYS = Set{"table", "inline-table", "table-row-group",
                            "table-header-group", "table-footer-group",
                            "table-row", "table-cell",
                            "table-column-group", "table-column",
                            "table-caption"}

      # The table-row participation keywords — groups flatten into
      # their own paint box (a group background paints behind its
      # rows, like CSS).
      ROW_GROUP_DISPLAYS = Set{"table-row-group", "table-header-group",
                               "table-footer-group"}

      # Never rendered, anywhere in the tree.
      SKIP_TAGS = Set{"head", "script", "style", "link", "meta",
                      "title", "base"}

      getter body : XML::Node

      # ── the `<style>` cascade (first slice) ────────────────────────

      # One simple selector: the optional tag (`nil` = any, `*` = any),
      # its class list and id. A compound `div.card#x` fills all three.
      record SimpleSel, tag : String?, classes : Array(String), id : String?

      # One selector — compounds with their combinators. Each part
      # carries HOW it attaches to the part on its LEFT (`:root` for
      # the first): `div.card > p`, `a + b`, `h1 ~ p`, `ul li` parse
      # to `[{root, ul}, {space, li}]` etc.
      alias SelPart = {Symbol, SimpleSel}

      # One stylesheet rule: the selector group (ANY match hits) and
      # the raw declaration block text (parsed lazily by the style
      # consumers in html.cr).
      record StyleRule, selectors : Array(Array(SelPart)),
        declarations : String

      # Ordered rule list across ALL `<style>` blocks of the document
      # (head and body alike) — later rules win, like a browser's
      # author sheet.
      @rules = [] of StyleRule

      # One `@font-face` rule: the family it declares and the already
      # RESOLVED src (absolute local path, or an http(s) url for
      # WebFonts). Collected from `<style>` blocks and linked
      # stylesheets in document order.
      record FontFace, family : String, src : String
      @font_faces = [] of FontFace

      # The resolved declarations of the ancestors being walked
      # (innermost last) — the `inherit` keyword and the
      # default-inherited properties (`color`) resolve against it.
      @decl_stack = [] of Hash(String, String)

      # The placed right-floats' outer boxes of the current frame —
      # {outer_left, top, bottom} in canvas coordinates. A later right
      # float vertically overlapping one caps its right edge at the
      # earlier float's outer left edge (CSS §9.5.1: floats may not
      # overlap). Reset at the start of every frame (#show).
      @float_bands = [] of {Float64, Float64, Float64}

      # `base_dir` resolves relative `img src` paths (the directory
      # of the HTML file being rendered); nil = only absolute srcs.
      # `root_dir` resolves ROOT-ABSOLUTE urls (`/fonts/ahem.css` —
      # the WPT suite root); nil = they resolve against `base_dir`.
      def initialize(source : String, @base_dir : String? = nil,
                     @root_dir : String? = nil)
        # A document may carry bytes in an encoding the engine hasn't
        # decoded yet (@charset/BOM tests): scrub to valid UTF-8 so no
        # downstream regex raises mid-parse (the @charset decode phase
        # is ahead — undecodable bytes become U+FFFD, the browser's
        # replacement glyph).
        doc = XML.parse_html(source.scrub)
        root = doc.root || raise ArgumentError.new("empty document")
        collect_styles(root)
        @body = find_body(root)
      end

      private def collect_styles(node : XML::Node) : Nil
        return unless node.element?
        if node.name == "style"
          sheet(node.content, @base_dir)
          return
        end
        if node.name == "link" &&
           (node["rel"]?.try { |r| r.includes?("stylesheet") })
          if (href = node["href"]?) && (path = resolve_sheet_url(href))
            sheet(File.read(path), File.dirname(path))
          end
          return
        end
        node.children.each { |c| collect_styles(c) }
      end

      # One author sheet (`<style>` block or a linked stylesheet
      # file): the @font-face rules register, the rest joins the
      # cascade. `css_dir` resolves the sheet's own relative url()s.
      private def sheet(css : String, css_dir : String?) : Nil
        # Linked files and libxml2 style content can carry raw bytes of
        # an undeclared encoding — same scrub contract as the document
        # source (see #initialize).
        css = css.scrub
        css.scan(/@font-face\s*\{([^}]*)\}/m) do |m|
          body = m[1]
          fam = body[/font-family\s*:\s*['"]?([^;'"]+)['"]?\s*;/, 1]?
            .try(&.strip)
          src = body[/src\s*:\s*url\(\s*['"]?([^'")]+?)['"]?\s*\)/i, 1]?
            .try(&.strip)
          next unless fam && src && !src.empty?
          @font_faces << FontFace.new(fam, resolve_sheet_url(src, css_dir) || src)
        end
        @rules.concat(parse_stylesheet(css))
      end

      # A stylesheet/font url → local path: root-absolute (`/fonts/…`)
      # resolves against the suite root, relative against the given
      # dir (the sheet's dir, or the document's base dir); remote urls
      # pass through untouched. nil when the url is remote or no local
      # file exists.
      private def resolve_sheet_url(url : String, from : String? = nil) : String?
        return url if url.starts_with?("http://") || url.starts_with?("https://")
        base = url.starts_with?('/') ? (@root_dir || @base_dir) :
                 (from || @base_dir)
        return nil unless base
        # root-absolute urls (`/fonts/…`) JOIN with the suite root —
        # expand_path would discard the base for a leading `/`
        path = if url.starts_with?('/')
          File.join(base, url.lstrip('/'))
        else
          File.expand_path(url, base)
        end
        File.file?(path) ? path : nil
      end

      # `sel1, sel2 { decls }` blocks in source order; comments are
      # stripped, rules without a `{` (stray chunks, @media prelude
      # remains) are dropped.
      private def parse_stylesheet(css : String) : Array(StyleRule)
        rules = [] of StyleRule
        css = css.gsub(/\/\*.*?\*\//m, " ")
        # The XHTML serialization wraps style content in CDATA — the
        # HTML parser hands the markers through as text
        css = css.gsub("<![CDATA[", " ").gsub("]]>", " ")
        css.split('}') do |chunk|
          i = chunk.index('{') || next
          sels = chunk[0...i].split(',').map do |sel|
            parse_selector(sel.strip.downcase)
          end.compact
          decls = chunk[(i + 1)..].strip
          rules << StyleRule.new(sels, decls) unless sels.empty? ||
                                                    decls.empty?
        end
        rules
      end

      # One compound of a selector: `div`, `.card`, `#x`, `div.card#x`,
      # `*`. Anything with pseudo/attribute syntax (`:`/`[` leftovers)
      # parses to a tag name that can never match — those stay
      # unsupported without erroring.
      private def parse_compound(sel : String) : SimpleSel?
        return nil if sel.empty?
        tag : String? = nil
        classes = [] of String
        id : String? = nil
        sel.split(/(?=[.#])/).each do |part|
          if part.starts_with?('.')
            classes << part[1..]
          elsif part.starts_with?('#')
            id = part[1..]
          else
            tag = part
          end
        end
        SimpleSel.new(tag, classes, id)
      end

      # A full selector: compounds joined by the combinators — `ul li`
      # (descendant), `a > b` (child), `a + b` (adjacent), `a ~ b`
      # (general sibling). nil when nothing parses.
      private def parse_selector(sel : String) : Array(SelPart)?
        toks = sel.gsub("+", " + ").gsub("~", " ~ ")
          .gsub(">", " > ").split
        return nil if toks.empty?
        parts = [] of SelPart
        comb = :root
        toks.each do |t|
          case t
          when "+"    then comb = :adjacent
          when "~"    then comb = :sibling
          when ">"    then comb = :child
          when "<"    then comb = :child # stray `<` from CDATA leftovers
          else
            c = parse_compound(t) || return nil
            parts << {comb, c}
            comb = :space
          end
        end
        parts.empty? ? nil : parts
      end

      # The element's matched declarations, specificity order (the CSS
      # cascade: a higher-specificity selector wins regardless of its
      # source position — id count, then class count, then tag count;
      # source order breaks ties), plus the element's own `style`
      # attribute last (it wins). nil when nothing matches.
      private def css_style(node : XML::Node) : String?
        matched = [] of {Int32, Int32, Int32, Int32, String}
        @rules.each_with_index do |r, i|
          # the rule cascades at its best matching selector's weight
          # (a selector group is one rule per selector, CSS-wise)
          spec = r.selectors.compact_map { |s|
            rule_matches?(s, node) ? selector_specificity(s) : nil
          }.max?
          next unless spec
          matched << {spec[0], spec[1], spec[2], i, r.declarations}
        end
        matched.sort_by! { |e| {e[0], e[1], e[2], e[3]} }
        parts = matched.map(&.[4]).reject(&.empty?)
        if (own = node["style"]?) && !own.strip.empty?
          parts << own.strip
        end
        return nil if parts.empty? && inherited("color").nil?
        style = resolve_inherit(parts.join("; "))
        # The computed-value inheritance of `color`: an element without
        # its own declaration takes the enclosing one — block text
        # (`ui.p`, `li`, headings) reads it off the style string, the
        # same channel the inline runs use.
        if (c = inherited("color")) &&
           !Html.declarations(style).any? { |k, _| k == "color" }
          style = style.empty? ? "color: #{c}" : "#{style}; color: #{c}"
        end
        resolve_urls(resolve_current_color(style))
      end

      # CSS `currentColor` (and an `inherit` on `border-color` that no
      # ancestor declared — css-color-3 computes the initial
      # `border-color: currentColor` as a keyword that inherits as a
      # keyword and resolves at the USING element): the border paints
      # with the element's OWN color — `.inner {border-color: inherit;
      # color: green}` is a green border, not the ancestor's ink. The
      # last `border-color` declaration is rewritten to the computed
      # `color` of the same element (the style string carries it — the
      # inherited-`color` append above ran first).
      private def resolve_current_color(style : String) : String
        decls = Html.declarations(style)
        color = nil : String?
        decls.each { |k, v| color = v.strip if k == "color" }
        bc = decls.reverse_each.find { |k, _| k == "border-color" }
        return style unless color && bc
        return style unless {"currentcolor", "inherit"}.includes?(
          bc[1].strip.downcase)
        pos = style.rindex("border-color") || return style
        seg_end = style.index(';', pos) || style.size
        style[0...pos] + "border-color: #{color}" + style[seg_end..]
      end

      # Right-to-left compound walk (the browser's matcher): the last
      # compound must match the element, then each combinator steps
      # left — an ancestor (:space), the parent (:child), the nearest
      # previous element sibling (:adjacent), any previous element
      # sibling (:sibling). Greedy nearest-first; full CSS matching
      # may backtrack across candidates, the greedy walk covers the
      # reftest corpus.
      private def rule_matches?(parts : Array(SelPart), node : XML::Node) : Bool
        return false unless compound_matches?(parts.last[1], node)
        cur = node
        (parts.size - 1).downto(1) do |i|
          comb = parts[i][0]
          csel = parts[i - 1][1]
          case comb
          when :child
            p = cur.parent
            return false unless p && p.element? &&
                                compound_matches?(csel, p)
            cur = p
          when :adjacent
            s = prev_element(cur)
            return false unless s && compound_matches?(csel, s)
            cur = s
          when :sibling
            s = prev_element(cur)
            while s && !compound_matches?(csel, s)
              s = prev_element(s)
            end
            return false unless s
            cur = s
          else # :space
            a = cur.parent
            while a && a.element? && !compound_matches?(csel, a)
              a = a.parent
            end
            return false unless a && a.element?
            cur = a
          end
        end
        true
      end

      private def prev_element(node : XML::Node) : XML::Node?
        s = node.previous_sibling
        while s && !s.element?
          s = s.previous_sibling
        end
        s
      end

      private def compound_matches?(sel : SimpleSel, node : XML::Node) : Bool
        return false unless sel.tag.nil? || sel.tag == "*" ||
                            sel.tag == node.name.downcase
        return false if sel.id && sel.id != node["id"]?
        classes = (node["class"]? || "").split
        sel.classes.all? { |c| classes.includes?(c) }
      end

      # The CSS specificity triple (a, b, c): id, class and tag counts
      # summed over the selector's compounds (`*` adds nothing).
      private def selector_specificity(parts : Array(SelPart)) : {Int32, Int32, Int32}
        a = b = c = 0
        parts.each do |_, sel|
          a += 1 if sel.id
          b += sel.classes.size
          c += 1 if sel.tag && sel.tag != "*"
        end
        {a, b, c}
      end

      # `url(...)` values resolve against the document's base dir (the
      # background-image seam loads files by path); remote/data urls
      # pass through untouched.
      private def resolve_urls(style : String) : String
        style.gsub(/url\(\s*['"]?([^'")]+?)['"]?\s*\)/i) do
          src = $1
          if {"http://", "https://", "data:", "//"}.any? { |p| src.starts_with?(p) }
            $0
          elsif (base = @base_dir)
            "url(#{File.expand_path(src, base)})"
          else
            $0
          end
        end
      end

      private def find_body(root : XML::Node) : XML::Node
        return root if root.name == "body"
        if root.name == "html"
          body = root.children.select(&.element?).find(&.name.==("body"))
          return body if body
        end
        # a bare fragment — the root IS the content
        root
      end

      # ── the declaration chain (inherit + default inheritance) ──────

      # The element's matched declarations as a map (last per property
      # wins, inline style included).
      private def decl_map(node : XML::Node) : Hash(String, String)
        st = css_style(node) || return {} of String => String
        map = {} of String => String
        Html.declarations(st).each do |k, v|
          if k == "font"
            # The `font` shorthand expands into the longhands the
            # inherit chain and run styles read (`font: 50px/1 Ahem`
            # → size/line-height/family).
            Html.font_shorthand(v).each { |lk, lv| map[lk] = lv }
          else
            map[k] = v
          end
        end
        map
      end

      private def css_prop(node : XML::Node, prop : String) : String?
        decl_map(node)[prop]?
      end

      # Walk children with the element's resolved declarations on the
      # inherit chain (see #resolve_inherit, #inherited).
      private def with_decls(node : XML::Node, &) : Nil
        @decl_stack.push(decl_map(node))
        yield
        @decl_stack.pop
      end

      # `inherit` keyword substitution: the nearest enclosing declared
      # value on the walk chain (the CSS computed-value chain
      # approximated on declarations).
      private def resolve_inherit(style : String) : String
        return style if @decl_stack.empty?
        decls = Html.declarations(style)
        return style unless decls.any? { |_, v| v.strip.downcase == "inherit" }
        decls.map do |k, v|
          v.strip.downcase == "inherit" ? {k, inherited(k) || v} : {k, v}
        end.map { |k, v| "#{k}: #{v}" }.join("; ")
      end

      # The nearest enclosing declared value for a property.
      private def inherited(prop : String) : String?
        @decl_stack.reverse_each do |m|
          v = m[prop]?
          return v if v && v.strip.downcase != "inherit"
        end
        nil
      end

      # The effective display: the CSS `display` property over the
      # tag's UA default — the browser's model, not a tag-name table.
      private def display_of(node : XML::Node) : String
        if (d = css_prop(node, "display"))
          d = d.strip.downcase
          return d unless d.empty?
        end
        BLOCK_TAGS.includes?(node.name.downcase) ? "block" : "inline"
      end

      # Render the document into the given Ui (the browser's
      # scrollable page area — a central panel in practice). The
      # body's declarations open the inherit chain (canvas-level
      # `color` etc. reach every descendant). The @font-face rules
      # register first: local files synchronously (the deferred
      # family is usable THIS frame), remote urls through WebFonts.
      def show(ui : Ui) : Nil
        @float_bands.clear
        @font_faces.each do |face|
          ctx = ui.ctx
          if ctx.font_families.has_key?(face.family) ||
             ctx.deferred_font_paths.has_key?(face.family)
            next
          end
          if face.src.starts_with?("http://") || face.src.starts_with?("https://")
            Egui::WebFonts.load(ctx, face.family, face.src)
          elsif File.file?(face.src)
            ctx.register_deferred_font(face.family, [face.src])
            ctx.font_register.try &.call(face.family, [face.src])
            ctx.fonts_changed!
          end
        end
        # The root (`<html>`) declarations open the inherit chain —
        # CSS: inherited properties (`color`, `font-*`) propagate from
        # the root element into every descendant, `<body>` reads them
        # exactly like its children. The document walks in TIGHT flow
        # (the CSS layout model — gaps are margins, no engine item
        # spacing), restored after so panel siblings keep the widget
        # vocabulary's spaced flow.
        saved_tight = ui.tight_flow?
        ui.tight_flow = true
        # The document's layers: the canvas background (propagated
        # html/body image, below everything) owns layer 0, the content
        # ambient is layer 1 — CSS `z-index` shifts +1 off it (negative
        # z lands between the canvas and the flow). Restored after, so
        # panel siblings keep the app vocabulary's layering.
        prev_layer = ui.painter.layer
        canvas_background_image(ui)
        ui.painter.layer = 1
        # The Ui's own layer id must match the paint ambient: an
        # out-of-flow box (`position: absolute/fixed`) derives its paint
        # layer from `Ui#layer`'s z (#placed_box) — left at the default
        # background z (0), every absolute box in the document painted
        # UNDER the flow (z 1), the reverse of the CSS paint order
        # (positioned elements paint after their siblings). z 1 here =
        # the content ambient; CSS `z-index` still shifts off it.
        prev_layer_id = ui.layer
        ui.layer = LayerId.new(Order::Background, Id.from("html_doc"), z: 1)
        root = body.parent
        if root && root.element?
          with_decls(root) do
            # The root element's BOX: the CSS root box lays out like
            # any block — position/size/margin/border are the
            # element's own chrome (the WPT abspos-containing-block-
            # initial group hangs on exactly this); the background
            # stays with the canvas propagation (#canvas_box_style
            # strips it — a box painting it again would double-draw
            # over the propagated pattern). The body walk runs inside
            # the root box.
            ui.div(style: canvas_box_style(ui, root)) do |rui|
              with_decls(body) do
                walk_body(rui, body)
              end
            end
          end
        else
          with_decls(body) do
            walk_body(ui, body)
          end
        end
        ui.tight_flow = saved_tight
        ui.painter.layer = prev_layer
        ui.layer = prev_layer_id
      end

      # The body's box: the body element lays out like any block too —
      # its declared chrome (`position: absolute` body, borders, the
      # margin spellings) rides the same box vocabulary as the root's.
      private def walk_body(ui : Ui, body : XML::Node) : Nil
        ui.div(style: canvas_box_style(ui, body, ua_margin: true),
          # CSS parent-first-child margin collapse: the body's own top
          # margin collapses with its first block child's (`<p>`'s UA
          # `1em` — the MAX rides outside, the body border box moves
          # down; the child's leading margin absorbs inside)
          first_margin_top: first_child_margin_top(body, ui,
            ua_em: ui.style.font_size)) do |bui|
          walk_children(bui, body.children)
        end
      end

      # The box style of the html/body elements: the element's resolved
      # declarations minus the background group — the canvas propagation
      # owns those (#canvas_fill, #canvas_background_image): the root's
      # background paints the canvas (the body's rides when the root
      # spells none), a box painting it again would double-draw over the
      # propagated pattern. `ua_margin` seeds the UA `body {margin: 8px}`
      # default BEFORE the element's own declarations — the author's
      # margin spellings (later in the joined cascade) win over it.
      private def canvas_box_style(ui : Ui, el : XML::Node,
                                   ua_margin : Bool = false) : String?
        parts = [] of String
        parts << "margin: 8px" if ua_margin
        if (st = css_style(el)) && !st.empty?
          kept = Html.declarations(st).reject { |k, _|
            k == "background" || k.starts_with?("background-") }
          parts << kept.map { |k, v| "#{k}: #{v}" }.join("; ") unless kept.empty?
        end
        s = parts.reject(&.empty?).join("; ")
        s.empty? ? nil : s
      end

      # The CSS background propagation, the IMAGE leg (#canvas_fill is
      # the color leg): the root element's background paints the
      # canvas; with none there, the body's does. The pattern covers
      # the whole canvas, under everything — the command is the first
      # push of the document frame. Length positions resolve against
      # the source element's computed font-size (`ex` reads its font).
      private def canvas_background_image(ui : Ui) : Nil
        root = body.parent
        src : XML::Node? = nil
        {root, body}.each do |el|
          next unless el && el.element?
          decls = {"background", "background-image"}.map { |p|
            css_prop(el, p) || "" }.join(" ")
          if Html.background_url(decls)
            src = el
            break
          end
        end
        el = src || return
        # The source element's background vocabulary (the shorthand
        # plus the longhands).
        decls = {"background", "background-image", "background-repeat",
                 "background-position", "background-attachment"}.map { |p|
          css_prop(el, p) || "" }.join(" ")
        url = Html.background_url(decls) || return
        texture = ui.ctx.load_image(url)
        return if texture == 0
        fam = canvas_font_family(el)
        fonts = fam ? ui.ctx.fonts_for(fam, false, false) : ui.fonts
        fs = element_font_size(el, ui, fonts)
        frac, ox, oy = Html.background_position_spec(decls)
        fr = frac || Vec2.zero
        repeat = Html.background_repeat(decls) || :repeat
        screen = ui.ctx.visible_screen
        area = Vec2.new(screen.width, screen.height)
        intrinsic = ui.ctx.image_intrinsic(url)
        tile = intrinsic.try(&.tile_for(area)) ||
               Vec2.new(100.0, 100.0)
        # Length positions resolve at the SOURCE element's font (CSS:
        # the background's lengths read its computed style), `ex`
        # through that font's stack.
        ex = ->(l : StyleLength) do
          if l.unit == :ex
            l.value * fonts.x_height_at(fs)
          else
            l.resolve_at(fs, ui) || 0.0
          end
        end
        tile_pos = Vec2.new(
          ox ? ex.call(ox) : fr.x.clamp(0.0, 1.0) * (area.x - tile.x),
          oy ? ex.call(oy) : fr.y.clamp(0.0, 1.0) * (area.y - tile.y))
        # CSS: background-position 0 0 anchors at the SOURCE element's
        # box origin — its own margin shifts the pattern (`html
        # {margin: 1in}` pushes the repeat-x band down/right), and a
        # body-sourced pattern rides on the root box's margin too
        tile_pos += propagation_anchor(el)
        # CSS: the canvas pattern covers the whole viewport — its clip
        # is the screen, not the hosting panel's (the propagated
        # background bleeds over the body's margin frame edge to
        # edge, like a browser's canvas).
        screen_clip = Rect.from_min_size(Pos2.new(0.0, 0.0), area)
        ui.painter.add(ImageCmd.new(
          screen_clip, Rect.from_min_size(Pos2.new(0.0, 0.0), area),
          Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0)),
          texture, Color32.new(255, 255, 255, 255),
          tile: tile, repeat: repeat, tile_pos: tile_pos,
          tile_fixed: Html.background_fixed?(decls)))
      end

      # The canvas pattern's anchor offset: the ROOT element's own
      # margin box origin (an `html {margin: 1in}` pushes the whole
      # canvas pattern down/right — the browser's model, the root box
      # carries the canvas). The BODY's margin does NOT: a body-
      # propagated background positions against the canvas itself
      # (`background-position: 12.5ex 0` lands at 12.5ex from the
      # canvas edge, the body's 8px UA frame shifts the flow, not the
      # canvas pattern).
      private def propagation_anchor(el : XML::Node) : Vec2
        anchor = Vec2.zero
        cur : XML::Node? = el
        while cur && cur.element? && cur != body
          if (m = css_prop(cur, "margin")) && (b = Html.margin_box(m))
            anchor += Vec2.new(b.left, b.top)
          end
          cur = cur.parent
        end
        anchor
      end

      # The computed font-size of a canvas-propagation source element:
      # its own declaration (the `ex` unit reads the PARENT's font —
      # CSS font-size semantics) over the ambient default. Font-relative
      # units measure through the element's own font stack.
      private def element_font_size(el : XML::Node, ui : Ui,
                                    fonts : Egui::Fonts) : Float64
        parent = el.parent
        base = if parent && parent.element? && parent != body
          element_font_size(parent, ui,
            fonts_for_element(parent, ui, fonts))
        else
          ui.style.font_size
        end
        v = css_prop(el, "font-size") || return base
        s = v.strip.downcase
        if s.ends_with?("ex") && (n = s.rchop("ex").to_f64?)
          n * fonts.x_height_at(base)
        else
          css_px(s) || base
        end
      end

      # The font-family on the canvas chain (root → body): the nearest
      # declared family, the `font` shorthand expanded (see #decl_map).
      private def canvas_font_family(el : XML::Node) : String?
        cur : XML::Node? = el
        while cur && cur.element?
          if (f = css_prop(cur, "font-family"))
            return css_family(f)
          end
          cur = cur == body ? body.parent : cur.parent
        end
        nil
      end

      # The font stack an element's lengths measure through: its
      # declared family (the chain's nearest), else the caller's stack.
      private def fonts_for_element(el : XML::Node, ui : Ui,
                                    inherit : Egui::Fonts) : Egui::Fonts
        fam = canvas_font_family(el)
        fam ? ui.ctx.fonts_for(fam, false, false) : inherit
      end

      # The page canvas color: the `<html>` background, else the
      # `<body>` background (the CSS background propagation to the
      # canvas — the margins around a styled body are canvas too).
      def canvas_fill : Color32?
        root = body.parent
        root = nil unless root && root.element?
        if root
          {"background-color", "background"}.each do |prop|
            if (v = css_prop(root, prop)) && (c = Html.background_fill(v))
              return c
            end
          end
        end
        {"background-color", "background"}.each do |prop|
          if (v = css_prop(body, prop)) && (c = Html.background_fill(v))
            return c
          end
        end
        nil
      end

      # ── block flow ─────────────────────────────────────────────────

      # Walk a container's children: block children render into the
      # flow, each run of consecutive inline children is collected
      # into one wrapping row. Block vs inline is the element's
      # EFFECTIVE display (CSS `display` over the tag default), not
      # the tag name; `display: none` drops the subtree.
      private def walk_children(ui : Ui, nodes) : Nil
        run = [] of XML::Node
        nodes.each do |n|
          next if skip_node?(n)
          d = display_of(n)
          next if d == "none"
          if d == "block" || TABLE_DISPLAYS.includes?(d)
            flush_inline(ui, run)
            render_block(ui, n)
          elsif d == "inline" && block_in_inline?(n)
            # CSS2.1 9.2.1.1: the inline box breaks around its block
            # descendants — the whole-subtree inline render can't
            # happen (the blocks must hit the enclosing block flow).
            # Only a plain inline box splits: an atomic inline
            # (`inline-block`) keeps its internal blocks — it is its
            # own block container, never a break in this flow.
            flush_inline(ui, run)
            split_block_in_inline(ui, n, RunStyle.new)
          else
            run << n
          end
        end
        flush_inline(ui, run)
      end

      # Whether the inline-level node's subtree reaches a block-level
      # descendant through inline children (the block-in-inline break
      # predicate — same block test as #walk_children). The search
      # doesn't descend into atomic inlines (`inline-block`): their
      # internal blocks never break the enclosing flow.
      private def block_in_inline?(node : XML::Node) : Bool
        node.children.any? do |c|
          next false unless c.element?
          next false if SKIP_TAGS.includes?(c.name)
          d = display_of(c)
          next false if d == "none" || d == "inline-block"
          next true if d == "block" || TABLE_DISPLAYS.includes?(d)
          block_in_inline?(c)
        end
      end

      # The block-in-inline walk (CSS2.1 9.2.1.1): the inline element
      # renders as its CONTENT STREAM — runs of consecutive inline
      # children stay in the enclosing block flow (the anonymous
      # block boxes the CSS wraps around them are the empty runs'
      # absence here: an empty run paints nothing, and its margins
      # collapse through exactly like a self-collapsing anonymous
      # block), block children render as the flow's blocks. Nested
      # inline elements between this node and its block descendant
      # recurse with their run style deepened, like #nested_inline.
      private def split_block_in_inline(ui : Ui, node : XML::Node,
                                        s : RunStyle) : Nil
        with_decls(node) do
          s = html_run_style(ui, node, s)
          paint = inline_split_paint(node)
          run = [] of XML::Node
          node.children.each do |c|
            next if skip_node?(c)
            d = display_of(c)
            next if d == "none"
            if d == "block" || TABLE_DISPLAYS.includes?(d)
              flush_inline(ui, run, s, paint)
              render_block(ui, c)
            elsif d == "inline" && block_in_inline?(c)
              flush_inline(ui, run, s, paint)
              split_block_in_inline(ui, c, s)
            else
              run << c
            end
          end
          flush_inline(ui, run, s, paint)
        end
      end

      # The split inline's own paint that survives the break: CSS
      # paints the inline's background behind every fragment (each
      # fragment line here spans the full block width, like the
      # browser's broken-inline lines), while vertical margins don't
      # apply to inline boxes at all. Only the background declarations
      # ride the per-segment wrapper.
      private def inline_split_paint(node : XML::Node) : String?
        decls = decl_map(node)
        parts = [] of String
        {"background", "background-color"}.each do |k|
          parts << "#{k}: #{decls[k]}" if decls[k]?
        end
        parts.empty? ? nil : parts.join("; ")
      end

      private def flush_inline(ui : Ui, run : Array(XML::Node),
                               s : RunStyle = RunStyle.new,
                               paint : String? = nil) : Nil
        return if run.empty?
        # The run renders ONCE: clear as we take it — walk_children's
        # final flush would otherwise re-render the whole run after the
        # interrupting block, at the new cursor (the anonymous-block
        # case: "text <div>" painted its inline part twice).
        nodes = run.dup
        run.clear
        # The line box hugs its inline boxes (seed 0 — no egui
        # interact_size strut): a 15px `<img>` alone on the line sits
        # flush at the block edge, like the browser's replaced-element
        # line (the text runs carry their own ~1.2em line boxes).
        # `tight` — CSS line boxes stack flush: the line pitch is the
        # line height alone, no engine item spacing between lines.
        # The DECLARED line-height seeds the row band (the CSS strut —
        # a line is at least its block's line-height tall even when the
        # only inline content is shorter).
        strut = inline_strut(ui)
        # A leading flow margin reserved before the run (the mixed-
        # content `p` frame) is pending on THIS Ui while its content
        # lays out on the row's child Ui — flush it as direct space,
        # or the paragraph's top margin silently vanishes.
        ui.flush_flow_gap
        if paint
          # the broken inline's background behind this fragment's rows
          # (see #inline_split_paint)
          ui.div(style: paint) do |w|
            w.horizontal(wrap: true, seed: 0.0, tight: true) do |row|
              row.seed_row_height(strut) if strut
              render_inline_nodes(w, nodes, s)
            end
          end
        else
          ui.horizontal(wrap: true, seed: 0.0, tight: true) do |row|
            row.seed_row_height(strut) if strut
            render_inline_nodes(row, nodes, s)
          end
        end
      end

      # The declared line-height of the walk chain as a px strut (see
      # #flush_inline). nil when no line-height is in play — the text
      # runs' own line boxes pitch the line as before.
      private def inline_strut(ui : Ui) : Float64?
        lh = inherited("line-height") || return nil
        size = computed_font_size(ui, nil)
        (css_line_height(lh, size) || return nil) * size
      end

      private def skip_node?(node : XML::Node) : Bool
        return true if node.text? && node.content.strip.empty?
        node.element? && SKIP_TAGS.includes?(node.name)
      end

      # Whether the element declares box-model facts — the pure-text
      # label fast path can't carry them (see the `p` branch of
      # #render_block): box paint (background/border), the size pair,
      # padding and margin.
      private def p_box_styled?(node : XML::Node) : Bool
        decl_map(node).any? do |k, _|
          k.starts_with?("border") || k.starts_with?("padding") ||
          k.starts_with?("margin") ||
          {"height", "width", "background", "background-color",
           "background-image"}.includes?(k)
        end
      end

      private def render_block(ui : Ui, node : XML::Node) : Nil
        st = css_style(node)
        d = display_of(node)
        return render_table(ui, node, st) if d == "table" ||
                                              d == "inline-table"
        if d == "block" && (fl = decl_map(node)["float"]?) &&
           fl.strip.downcase == "right"
          # the minimal right-float slice (CSS §9.5.1): the box leaves
          # the flow and pins to the containing block's right content
          # edge, stacked against earlier right floats it would
          # overlap (`left` stays unsupported — out of the reftest
          # corpus for now)
          return render_float(ui, node, st)
        end
        case node.name
        when "p"
          # A paragraph walks its content like any block: the text run
          # path carries the CSS line-height (`font: 1em/1.25 serif` —
          # the line pitch is the CSS line box, not the label's
          # default) and the frame reserves the UA `1em` margins the
          # same collapsible flow way for every p spelling (pure text,
          # mixed inline content). A p carrying BOX-MODEL declarations
          # takes the box path: the label run carries no paint, and
          # `height`/`padding`/`background`/`border` are box facts
          # (the CSS p is a block box like any other).
          if p_box_styled?(node)
            with_decls(node) do
              p_frame(ui) do
                ui.div(style: st) do |d|
                  walk_children(d, node.children)
                end
              end
            end
          else
            with_decls(node) { p_frame(ui) { walk_children(ui, node.children) } }
          end
        when "div", "article", "section", "aside", "nav", "header",
             "footer", "main", "figure", "center", "hgroup",
             "figcaption", "form"
          with_decls(node) do
            ui.div(style: css_lengths_px(st, ui),
              first_margin_top: first_child_margin_top(node, ui)) do |dd|
              walk_children(dd, node.children)
            end
          end
        when "address"
          with_decls(node) { p_frame(ui) { walk_children(ui, node.children) } }
        when "blockquote"
          ui.blockquote do |q|
            with_decls(node) { walk_children(q, node.children) }
          end
        when "pre"
          ui.pre(pre_text(node), style: st)
        when "hr"
          ui.hr(style: st)
        when "img"
          # a blockified img (CSS `display:block`, `position:absolute`
          # — the CSS blockification of atomic/out-of-flow elements):
          # the same replaced-element render as the inline run path
          render_img(ui, node)
        when "h1" then render_heading(ui, node, 1, 2.0)
        when "h2" then render_heading(ui, node, 2, 1.5)
        when "h3" then render_heading(ui, node, 3, 1.17)
        when "h4" then render_heading(ui, node, 4, 1.0)
        when "h5" then render_heading(ui, node, 5, 0.83)
        when "h6" then render_heading(ui, node, 6, 0.67)
        when "ul"
          ui.ul { |l| list_items(l, node.children) }
        when "ol"
          start = node["start"]?.try(&.to_i?) || 1
          ui.ol(start: start) { |l| list_items(l, node.children) }
        when "li"
          if (text = only_text(node))
            ui.li(text, style: st)
          else
            ui.li do |li|
              with_decls(node) { walk_children(li, node.children) }
            end
          end
        when "dl"
          ui.div do |dd|
            with_decls(node) { walk_children(dd, node.children) }
          end
        when "dt"
          if (text = only_text(node))
            ui.rich(RichText.new(text).bold)
          else
            ui.horizontal(wrap: true) do |row|
              render_inline_nodes(row, node.children,
                RunStyle.new(bold: true))
            end
          end
        when "dd"
          ui.div do |dd|
            with_decls(node) do
              dd.allocate_space(Vec2.new(18.0, 0.0))
              walk_children(dd, node.children)
            end
          end
        when "table"
          render_table(ui, node, st)
        when "tr", "td", "th" # stray outside a table: plain blocks
          ui.div do |dd|
            with_decls(node) { walk_children(dd, node.children) }
          end
        when "details"
          summary = node.children.select(&.element?)
            .find(&.name.==("summary")).try { |s| only_text(s) } || ""
          ui.details(summary, open: !node["open"]?.nil?) do |b|
            with_decls(node) { walk_children(b, node.children) }
          end
        when "summary" # rendered by <details> above
        when "fieldset"
          legend = node.children.select(&.element?)
            .find(&.name.==("legend")).try { |s| only_text(s) } || ""
          ui.fieldset(legend) do |f|
            with_decls(node) { walk_children(f, node.children) }
          end
        else
          # unknown block-ish spelling (or an inline tag promoted to
          # `display: block`): a styled transparent container
          ui.div(style: st) do |dd|
            with_decls(node) { walk_children(dd, node.children) }
          end
        end
      end

      # `<h1>`..`<h6>`: pure text goes through the vocabulary alias
      # (the CSS heading scale), mixed content through sized bold
      # runs with the same paragraph breathing room.
      private def render_heading(ui : Ui, node : XML::Node, level : Int32,
                                 factor : Float64) : Nil
        if (text = only_text(node))
          style = css_style(node)
          case level
          when 1 then ui.h1(text, style: style)
          when 2 then ui.h2(text, style: style)
          when 3 then ui.h3(text, style: style)
          when 4 then ui.h4(text, style: style)
          when 5 then ui.h5(text, style: style)
          when 6 then ui.h6(text, style: style)
          end
        else
          p_frame(ui) do
            ui.horizontal(wrap: true) do |row|
              render_inline_nodes(row, node.children,
                RunStyle.new(bold: true, script: factor))
            end
          end
        end
      end

      # The vocabulary `p` margins around arbitrary block content
      # (the CSS UA default `1em`) — the leading side reserves as a
      # flow margin (collapses with a previous sibling's trailing
      # margin and the enclosing box's top margin, CSS max — see
      # #apply_flow_gap; #flush_flow_gap covers it when the content
      # opens with a wrapping row), the trailing side records into the
      # prev channel so a following box's own margin reserve can't
      # clobber it (`p + div {margin-top: 76px}` reads 76).
      private def p_frame(ui : Ui, &block : Ui ->) : Nil
        fs = ui.style.font_size
        ui.reserve_flow_margin(StyleBox.new(fs, 0.0, 0.0, 0.0))
        block.call(ui)
        ui.record_flow_trailing_margin(fs)
      end

      # `<ol>`/`<ul>` children: only `li` elements are rows (stray
      # non-element content between them is dropped, like a
      # browser's foster rule).
      private def list_items(list_ui : Ui, nodes) : Nil
        nodes.each do |n|
          next unless n.element?
          next if SKIP_TAGS.includes?(n.name)
          render_block(list_ui, n)
        end
      end

      # ── the CSS table model ────────────────────────────────────────

      # One collected cell: its DOM node with the col/row spans.
      record TableCell, node : XML::Node, colspan : Int32, rowspan : Int32
      # One collected row: the cells in source order; `node` is the
      # `tr`/display:table-row element (nil for anonymous rows).
      record TableRowRec, cells : Array(TableCell), node : XML::Node?
      # A run of rows under one row-group (nil = direct table level —
      # the anonymous group the CSS table model wraps stray rows in).
      record RowSegment, group : XML::Node?, rows : Array(TableRowRec)
      # One collected column: width hint, declarations, span, and
      # whether it leads its col/colgroup span (where the column box's
      # border-left paints — a group's border-left paints on the FIRST
      # member column only, not on every column under it).
      record TableCol, width : String?, decls : Hash(String, String),
        span : Int32, lead : Bool = true, group : XML::Node? = nil,
        own : Hash(String, String)? = nil

      # `<table>` / `display: table` — the CSS table model (the fixed
      # layout slice): rows collect through the anonymous table model
      # (row groups flatten into their own paint box, stray cells wrap
      # into anonymous rows), columns take width hints from
      # `<col>`/cells, each row renders as a horizontal of cell boxes.
      # Group/row/cell paint their own background like CSS; a
      # column's background rides onto the cells of its span that
      # declare none of their own; a cell's `vertical-align`
      # bottom/middle becomes the flex column's justify (content
      # pushed to the cell's bottom/center). Anonymous-cell content
      # width/height hints beyond the fixed algorithm are ahead.
      private def render_table(ui : Ui, node : XML::Node, st : String?) : Nil
        segments, cols = collect_table(node)
        rows = segments.flat_map(&.rows)
        return if rows.empty?

        ncols = {rows.map { |r| r.cells.sum(&.colspan) }.max || 1,
                 cols.sum(&.span)}.max

        # column width hints: `<col>` first, then the first cell
        # spelling a width for the column (top-down, like the fixed
        # layout's first-row rule generalized)
        hints = Array(String?).new(ncols, nil)
        ci = 0
        cols.each do |c|
          if (w = c.width)
            c.span.times { |k| hints[ci + k] ||= w if ci + k < ncols }
          end
          ci += c.span
        end
        rows.each do |r|
          ci = 0
          r.cells.each do |cell|
            if (w = css_prop(cell.node, "width") || cell.node["width"]?)
              hints[ci] ||= w if ci < ncols
            end
            ci += cell.colspan
          end
        end

        tw_px = (css_prop(node, "width") || node["width"]?)
          .try { |s| resolve_px(s, ui, :x) }
        th_px = (css_prop(node, "height") || node["height"]?)
          .try { |s| resolve_px(s, ui, :y) }
        colw = hints.map { |h| h.try { |s| resolve_px(s, ui, :x) } }
        distribute_columns(colw, tw_px, ui.available_width)
        # empty-table shrink-wrap: cells with no content give the CSS
        # table no min width — an all-auto table (width auto, no
        # column hints) shrinks around its borders instead of filling
        # the available width (the browser's shrink-to-fit; the WPT
        # apply-to squares hang on the border-box being the whole
        # visible box)
        shrink = tw_px.nil? && hints.all?(&.nil?) &&
                 rows.all? { |r| r.cells.all? { |c| cell_empty?(c.node) } }
        colw.fill(0.0) if shrink
        rowh = rows.map do |r|
          r.cells.map do |cell|
            (css_prop(cell.node, "height") || cell.node["height"]?)
              .try { |s| resolve_px(s, ui, :y) }
          end.compact.max?
        end
        distribute_rows(rowh, th_px)

        # auto-width table: shrink to the column sum (the fixed
        # layout's shrink-to-fit — hinted columns are the content
        # width; all-auto columns already fill the available width)
        if shrink
          style = append_decl(st, "width", "0")
        elsif tw_px.nil? && hints.any? { |h| h }
          style = append_decl(st, "width", px(colw.compact.sum))
        else
          style = st
        end

        # per-column declarations (a colgroup's paint rides onto its
        # span of columns)
        coldecls = Array(Hash(String, String)).new(ncols) do
          {} of String => String
        end
        # the leading column of each col/colgroup span — where the
        # group's/column's border-left paints (CSS collapsed borders:
        # a column box's left edge is the first cell's left edge; a
        # GROUP's paints on its FIRST member column only)
        col_starts = Set(Int32).new
        ci = 0
        cols.each do |c|
          col_starts << ci if c.lead
          c.span.times { |k| coldecls[ci + k] = c.decls if ci + k < ncols }
          ci += c.span
        end

        # CSS border-conflict resolution (collapsed tables): a
        # `hidden` border-style on a table box beats every other
        # border it touches — cells under a hidden table paint none.
        # The conflict model exists only under border-collapse.
        collapse = border_collapse?(node)
        table_hidden = collapse && border_hidden?(node)

        # grid placement: first-free-column per row, colspan/rowspan
        # occupancy
        placements = Array(Array(Tuple(TableCell, Int32))).new(rows.size) do
          [] of Tuple(TableCell, Int32)
        end
        occupied = Set(Tuple(Int32, Int32)).new
        rows.each_with_index do |r, ri|
          ci = 0
          r.cells.each do |cell|
            while occupied.includes?({ri, ci})
              ci += 1
            end
            cell.colspan.times do |k|
              cell.rowspan.times { |r2| occupied << {ri + r2, ci + k} }
            end
            placements[ri] << {cell, ci}
            ci += cell.colspan
          end
        end

        ui.div(style: style) do |t|
          # captions: block boxes above the grid, inside the table box
          # (a caption's width follows the table's — under #shrink the
          # caption's border-box is the whole visible square)
          node.children.each do |c|
            next unless c.element?
            next if skip_node?(c)
            if c.name.downcase == "caption" || display_of(c) == "table-caption"
              t.div(style: css_style(c)) do |cc|
                with_decls(c) { walk_children(cc, c.children) }
              end
            end
          end
          with_decls(node) do
            render_row_segments(t, segments, placements, rowh, colw,
              coldecls, col_starts, collapse, table_hidden)
          end
          render_column_borders(t, cols, colw, rowh) if collapse
        end
      end

      # A cell with no renderable content (blank text only — the WPT
      # apply-to corpus's empty boxes): under #shrink the CSS table
      # takes no min width from it.
      private def cell_empty?(node : XML::Node) : Bool
        node.children.all? do |c|
          !c.element? && c.content.strip.empty?
        end
      end

      # Collapsed column borders (CSS 17.6.2): a col/colgroup's own
      # border paints on the column box's edge — the box grows by the
      # border itself (a 1in border-right on an empty column paints a
      # 96px band rightward, the WPT apply-to squares), a group's
      # right border paints at its SPAN's right edge, its top border
      # across the span. The bands paint OVER the grid (the collapsed
      # border beats the cells it crosses). Solid style only — the
      # patterned styles' banding is ahead.
      private def render_column_borders(t : Ui, cols : Array(TableCol),
                                        colw : Array(Float64?),
                                        rowh : Array(Float64?)) : Nil
        h = rowh.all?(&.nil?) ? 0.0 : rowh.compact.sum
        # the bands paint straight onto the painter at the table's
        # content origin (the region's top-left): an out-of-flow div
        # here loses its paint (the shrink-wrapped table box carries
        # no region to place it in), while the collapsed border model
        # wants the bands OVER the grid anyway
        origin = t.max_rect.min
        band = ->(bx : Float64, by : Float64, bw : Float64,
                  bh : Float64, c : Color32) do
          t.painter.rect(
            Rect.from_min_size(Pos2.new(origin.x + bx, origin.y + by),
              Vec2.new(bw, bh)), 0.0, c, nil, 0.0)
        end
        # the entries' content boxes: x0 + the span's column sum; the
        # entry's OWN border-right extends its box rightward — the
        # column's own declarations only (a colgroup's border rides
        # every member's merged `decls`, its band paints once at the
        # span's trailing edge below)
        ci = 0
        x = 0.0
        boxes = cols.map do |c|
          x0 = x
          cw = c.span.times.sum do |k|
            (ci + k < colw.size ? colw[ci + k] : nil) || 0.0
          end
          ci += c.span
          own_r = col_side_border(c.own || c.decls, :right)
          x1 = x0 + cw + (own_r.try(&.[0]) || 0.0)
          x = x1
          {x0, cw, x1}
        end
        cols.each_with_index do |c, i|
          x0, cw, x1 = boxes[i]
          if (b = col_side_border(c.own || c.decls, :right))
            band.call(x1 - b[0], 0.0, b[0], h, b[1])
          end
          if (b = col_side_border(c.own || c.decls, :top))
            band.call(x0, 0.0, x1 - x0, b[0], b[1])
          end
          if h > 0 && (b = col_side_border(c.own || c.decls, :bottom))
            band.call(x0, h - b[0], x1 - x0, b[0], b[1])
          end
          # the group's borders paint at the SPAN's edges (its decls
          # ride every member — paint once, on the lead member); the
          # right border extends the span's box rightward, the
          # top/bottom bands cross the span's border-box width
          next unless c.lead && (g = c.group)
          gd = decl_map(g)
          if (b = col_side_border(gd, :right))
            band.call(x0 + cw, 0.0, b[0], h, b[1])
          end
          gbw = col_side_border(gd, :right).try(&.[0]) || 0.0
          if (b = col_side_border(gd, :top))
            band.call(x0, 0.0, cw + gbw, b[0], b[1])
          end
          if h > 0 && (b = col_side_border(gd, :bottom))
            band.call(x0, h - b[0], cw + gbw, b[0], b[1])
          end
        end
      end

      # One side's collapsed border of a col/colgroup: {width, color}
      # when a solid style is in play (longhands over the `border`/
      # `border-<side>` shorthands, the uniform longhands as
      # fallbacks), nil otherwise. Width falls to `medium` (the CSS
      # initial), color to the box's `color` (currentColor).
      private def col_side_border(decls : Hash(String, String),
                                  side : Symbol) : {Float64, Color32}?
        key = side.to_s
        width : Float64? = nil
        color : Color32? = nil
        style : String? = nil
        if (v = decls["border-#{key}-style"]?)
          style = v.strip.downcase
        end
        if (v = decls["border-#{key}-width"]?)
          width = border_len(v)
        end
        if (v = decls["border-#{key}-color"]?)
          color = Html.color(v) || Html.rgba_color?(v)
        end
        {"border-#{key}", "border"}.each do |sh|
          next unless (v = decls[sh]?)
          v.split.each do |tok|
            t = tok.downcase
            if BORDER_STYLE_SYMBOLS[t]?
              style = t
            elsif {"none", "hidden"}.includes?(t)
              style = t
            elsif (cc = Html.color(t) || Html.rgba_color?(t))
              color = cc
            elsif (n = border_len(t))
              width = n
            end
          end
        end
        idx = {"top" => 0, "right" => 1, "bottom" => 2, "left" => 3}[key]?
        if width.nil? && (v = decls["border-width"]?)
          toks = v.split
          width = toks[toks.size >= 3 ? (idx || 0) : 0]?.try { |t| border_len(t) }
        end
        if color.nil? && (v = decls["border-color"]?)
          toks = v.split
          color = toks[toks.size >= 3 ? (idx || 0) : 0]?
            .try { |t| Html.color(t) || Html.rgba_color?(t) }
        end
        if style.nil? && (v = decls["border-style"]?)
          toks = v.split
          style = toks[toks.size >= 3 ? (idx || 0) : 0]?.try(&.strip.downcase)
        end
        return nil if style.nil? || {"none", "hidden"}.includes?(style)
        return nil unless style == "solid"
        ink = decls["color"]?.try { |v| Html.color(v) || Html.rgba_color?(v) }
        {width || 3.0, color || ink || Color32.rgb(0, 0, 0)}
      end

      private def collect_table(table : XML::Node) : {Array(RowSegment), Array(TableCol)}
        segments = [] of RowSegment
        cols = [] of TableCol
        collect_cols(table.children, cols)
        collect_table_rows(segments, table.children, nil)
        {segments, cols}
      end

      private def collect_table_rows(segments : Array(RowSegment), nodes,
                                     group : XML::Node?) : Nil
        anon = [] of TableCell
        nodes.each do |n|
          next if skip_node?(n)
          d = display_of(n)
          next if d == "none"
          name = n.name.downcase
          if name == "tr" || d == "table-row"
            unless anon.empty?
              push_row(segments, group, TableRowRec.new(anon, nil))
              anon = [] of TableCell
            end
            push_row(segments, group, TableRowRec.new(collect_row(n), n))
          elsif name == "thead" || name == "tbody" || name == "tfoot" ||
                ROW_GROUP_DISPLAYS.includes?(d)
            unless anon.empty?
              push_row(segments, group, TableRowRec.new(anon, nil))
              anon = [] of TableCell
            end
            collect_table_rows(segments, n.children, n)
          elsif name == "caption" || d == "table-caption" ||
                name == "colgroup" || d == "table-column-group" ||
                name == "col" || d == "table-column"
            # captions render before the grid; columns are hints
          elsif name == "td" || name == "th" || d == "table-cell"
            anon << table_cell(n)
          else
            # stray table content: an anonymous cell around it (the
            # CSS anonymous table model, per node)
            anon << TableCell.new(n, 1, 1)
          end
        end
        push_row(segments, group, TableRowRec.new(anon, nil)) unless anon.empty?
      end

      # Rows append to the group's segment; a new group opens a new
      # segment (row groups are contiguous by construction).
      private def push_row(segments : Array(RowSegment),
                           group : XML::Node?, row : TableRowRec) : Nil
        if (seg = segments.last?) && seg.group == group
          seg.rows.push(row)
        else
          segments << RowSegment.new(group, [row])
        end
      end

      private def collect_cols(nodes, cols : Array(TableCol),
                               group_decls : Hash(String, String)? = nil,
                               lead : Bool = true) : Nil
        nodes.each do |n|
          next unless n.element?
          next if skip_node?(n)
          name = n.name.downcase
          d = display_of(n)
          if name == "colgroup" || d == "table-column-group"
            kids = n.children.select(&.element?)
            if kids.any? { |c| c.name.downcase == "col" ||
                           display_of(c) == "table-column" }
              # the group's own declarations ride its member columns;
              # only the FIRST member leads the group's span (the
              # group's border-left paints there — CSS collapsed
              # borders: a column box's left edge is that cell's)
              first = true
              kids.each do |k|
                next if skip_node?(k)
                kn = k.name.downcase
                next unless kn == "col" || display_of(k) == "table-column"
                cols << table_col(k, decl_map(n), first, n)
                first = false
              end
            else
              # a colgroup with only `span`: the group IS the column
              cols << table_col(n, group_decls, lead,
                group_decls ? nil : n)
            end
          elsif name == "col" || d == "table-column"
            cols << table_col(n, group_decls, lead)
          end
        end
      end

      # A column's declarations: its own over the enclosing group's
      # (a colgroup background paints the columns that spell none of
      # their own — the CSS paint order). `group` is the enclosing
      # colgroup node when the column is its member (the group's
      # collapsed border-right/top paint at the SPAN's edges — see
      # #render_column_borders).
      private def table_col(n : XML::Node,
                            group_decls : Hash(String, String)? = nil,
                            lead : Bool = true,
                            group : XML::Node? = nil) : TableCol
        span = (n["span"]?.try(&.to_i?) || 1).clamp(1, 1000)
        decls = decl_map(n)
        if group_decls
          merged = group_decls.dup
          decls.each { |k, v| merged[k] = v }
          decls = merged
        end
        width = css_prop(n, "width") || n["width"]?
        width ||= group_decls.try { |g| g["width"]? } if decls["width"]?.nil?
        TableCol.new(width, decls, span, lead, group, decl_map(n))
      end

      private def table_cell(n : XML::Node) : TableCell
        cs = (n["colspan"]?.try(&.to_i?) || 1).clamp(1, 1000)
        rs = (n["rowspan"]?.try(&.to_i?) || 1).clamp(1, 1000)
        TableCell.new(n, cs, rs)
      end

      private def collect_row(tr : XML::Node) : Array(TableCell)
        cells = [] of TableCell
        tr.children.each do |c|
          next if skip_node?(c)
          d = display_of(c)
          next if d == "none"
          name = c.name.downcase
          if name == "td" || name == "th" || d == "table-cell"
            cells << table_cell(c)
          elsif name == "caption" || name == "col" || name == "colgroup"
            # not cells
          else
            # stray row content: an anonymous cell around it
            cells << TableCell.new(c, 1, 1)
          end
        end
        cells
      end

      private def render_row_segments(t : Ui, segments : Array(RowSegment),
                                      placements : Array(Array(Tuple(TableCell, Int32))),
                                      rowh : Array(Float64?),
                                      colw : Array(Float64?),
                                      coldecls : Array(Hash(String, String)),
                                      col_starts : Set(Int32),
                                      collapse : Bool,
                                      table_hidden : Bool) : Nil
        ri = 0
        segments.each do |seg|
          idx = (ri...(ri + seg.rows.size)).to_a
          # the group's `hidden` rides onto its rows (CSS collapsed
          # border conflict: hidden beats everything it touches)
          hidden = table_hidden ||
                   (collapse && seg.group ? border_hidden?(seg.group) : false)
          if (g = seg.group)
            t.div(style: css_style(g)) do |gui|
              with_decls(g) do
                seg.rows.each_with_index do |row, k|
                  render_table_row(gui, row, placements[idx[k]],
                    rowh[idx[k]], colw, coldecls, col_starts, collapse,
                    hidden, ri + k == 0)
                end
              end
            end
          else
            seg.rows.each_with_index do |row, k|
              render_table_row(t, row, placements[idx[k]],
                rowh[idx[k]], colw, coldecls, col_starts, collapse,
                hidden, ri + k == 0)
            end
          end
          ri += seg.rows.size
        end
      end

      private def render_table_row(ui : Ui, row : TableRowRec,
                                   placed : Array(Tuple(TableCell, Int32)),
                                   rh : Float64?, colw : Array(Float64?),
                                   coldecls : Array(Hash(String, String)),
                                   col_starts : Set(Int32),
                                   collapse : Bool, hidden : Bool,
                                   first_row : Bool = false) : Nil
        style = row.node ? css_style(row.node.not_nil!) : nil
        style = append_decl(style, "height", px(rh)) if rh
        hidden ||= collapse && row.node ? border_hidden?(row.node.not_nil!) : false
        ui.div(style: style) do |rui|
          if row.node
            with_decls(row.node.not_nil!) do
              render_cells(rui, placed, rh, colw, coldecls, col_starts,
                collapse, hidden, first_row)
            end
          else
            render_cells(rui, placed, rh, colw, coldecls, col_starts,
              collapse, hidden, first_row)
          end
        end
      end

      private def render_cells(ui : Ui,
                               placed : Array(Tuple(TableCell, Int32)),
                               rh : Float64?, colw : Array(Float64?),
                               coldecls : Array(Hash(String, String)),
                               col_starts : Set(Int32),
                               collapse : Bool, hidden : Bool,
                               first_row : Bool = false) : Nil
        # a flex row, not a wrapping horizontal: the CSS table has no
        # inter-column gap (a horizontal row's item_spacing.x would
        # drive the cells apart)
        ui.flex(direction: :row, wrap: :nowrap) do
          placed.each do |cell, ci|
            w = cell.colspan.times.sum do |k|
              (ci + k < colw.size ? colw[ci + k] : nil) || 0.0
            end
            style = css_style(cell.node)
            decls = decl_map(cell.node)
            unless {"background", "background-color",
                    "background-image"}.any? { |k| decls.has_key?(k) }
              # a column's background paints the cells of its span
              # that spell none of their own (the CSS paint order) —
              # every background declaration rides along
              cd = ci < coldecls.size ? coldecls[ci] : {} of String => String
              cd.each do |k, v|
                style = append_decl(style, k, v) if k.starts_with?("background")
              end
            end
            unless !collapse || hidden || decls.has_key?("border-left")
              # a column/colgroup border-left paints on the leading
              # cell of its span (CSS collapsed borders — the column
              # box's left edge IS the cell's), unless the cell spells
              # its own
              cd = ci < coldecls.size ? coldecls[ci] : {} of String => String
              if col_starts.includes?(ci)
                cd.each do |k, v|
                  style = append_decl(style, k, v) if k.starts_with?("border-left")
                end
              end
            end
            if first_row && !hidden && !decls.has_key?("border-top")
              # a column/colgroup border-top paints on the FIRST
              # row's cells of its span (the collapsed column box's
              # top edge is the table's top edge — the WPT apply-to
              # green lines)
              cd = ci < coldecls.size ? coldecls[ci] : {} of String => String
              cd.each do |k, v|
                style = append_decl(style, k, v) if k.starts_with?("border-top")
              end
            end
            # CSS border-conflict resolution (collapsed tables): a
            # `hidden` border-style on an ancestor table box (or the
            # column the cell sits in) beats the cell's own border —
            # the cell paints none
            col_hidden = collapse && (ci < coldecls.size) &&
                         (coldecls[ci]["border-style"]?.try(&.strip.downcase) == "hidden")
            if hidden || col_hidden
              style = Html.declarations(style || "")
                .reject { |k, _| k.starts_with?("border") && k != "border-collapse" }
                .map { |k, v| "#{k}: #{v}" }.join("; ")
              style = nil if style.empty?
            end
            style = append_decl(style, "width", px(w))
            # CSS cell content height: the row height minus the
            # cell's own vertical borders (border-spacing 0) — for the
            # row-assigned fill only. A cell's OWN `height` is a
            # content-box minimum (CSS 17.5.3): the cell keeps it and
            # the row grows around it (a 96px cell with 4px borders is
            # 96 content + 8 chrome = 104 tall, not 88+8).
            if rh && decls["height"]?.nil?
              style = append_decl(style, "height",
                px(rh - cell_border_v(decls)))
            end
            # vertical-align on a cell: the content pushed to the
            # bottom/middle of the definite cell height (the flex
            # column's justify; the CSS vertical-align slice)
            case decls["vertical-align"]?.try(&.downcase)
            when "bottom", "middle", "center"
              va = decls["vertical-align"].not_nil!.downcase
              style = append_decl(style, "display", "flex")
              style = append_decl(style, "flex-direction", "column")
              style = append_decl(style, "justify-content",
                va == "bottom" ? "flex-end" : "center")
            end
            ui.div(style: style) do |c|
              with_decls(cell.node) do
                walk_children(c, cell.node.children)
              end
            end
          end
        end
      end

      # A whole px number as a declaration value.
      private def px(v : Float64) : String
        "#{v.round}px"
      end

      # One length token of a border declaration ("3px", "1in", "0")
      # → px; nil when the token is no length.
      private def border_len(tok : String) : Float64?
        Html.border_len(tok)
      end

      # CSS `border-collapse: collapse` on a box (the collapsed table
      # border model — conflict resolution applies).
      private def border_collapse?(node : XML::Node) : Bool
        (decl_map(node)["border-collapse"]? || "").strip.downcase == "collapse"
      end

      # A `hidden` border-style in the box's border declarations (CSS
      # collapsed borders: `hidden` beats every border it touches —
      # WPT's border-conflict reftests hang on this). The style
      # spellings: `border-*-style`/`border-style` longhands, the
      # `border`/`border-*` shorthands' style token.
      private def border_hidden?(node : XML::Node?) : Bool
        return false unless node
        decl_map(node).each do |k, v|
          if k == "border-style" ||
             (k.starts_with?("border-") && k.ends_with?("-style"))
            return true if v.strip.downcase == "hidden"
          elsif (k == "border" ||
                 {"border-top", "border-right", "border-bottom",
                  "border-left"}.includes?(k)) &&
                v.split.any? { |t| t.strip.downcase == "hidden" }
            return true
          end
        end
        false
      end

      # CSS border-conflict resolution helpers (collapsed tables): a
      # `hidden` border-style on a table box (table, group, row,
      # column) beats every other border it touches; the gate exists
      # only in the `border-collapse: collapse` model.
      private def border_hidden?(node : XML::Node) : Bool
        (css_prop(node, "border-style") || "").strip.downcase == "hidden"
      end

      private def border_collapse?(node : XML::Node) : Bool
        (css_prop(node, "border-collapse") || "").strip.downcase == "collapse"
      end

      # CSS parent-first-child top margin collapse: the declared
      # margin-top of the first in-flow BLOCK child (plain blocks only
      # — tables collapse no margins, and a `p` frame carries the UA
      # `1em` through its own reserve, not a declaration). nil when
      # the box opens with inline content or a non-collapsible child.
      # `Ui#box(first_margin_top:)` folds it into the box's leading
      # margin (the max), so nothing applies inside the border box.
      private def first_child_margin_top(node : XML::Node, ui : Ui? = nil,
                                         ua_em : Float64? = nil) : Float64?
        node.children.each do |c|
          next if skip_node?(c)
          d = display_of(c)
          return nil unless d == "block"
          # an out-of-flow child (`float`) is no margin-collapse
          # partner (CSS: the collapse runs with the first IN-FLOW
          # block child — the scan continues past it)
          next if decl_map(c)["float"]?.try { |v| v.strip.downcase != "none" }
          if c.name.downcase == "p" && !p_box_styled?(c)
            # the unstyled `p` frame reserves its UA `1em` leading
            # margin inside (#p_frame); the caller opts in (`ua_em` —
            # the body box) to collapse the parent's own top margin
            # with it (CSS parent-first-child), others keep the old
            # no-collapse behavior
            return ua_em
          end
          decls = decl_map(c)
          if (v = decls["margin-top"]?)
            # font-relative margins (`margin: 1em 0`) resolve against
            # the child's computed font (see #font_len_px); the ui-less
            # spelling keeps the px-only historical parse
            return ui ? (font_len_px(v, ui) || 0.0) :
                        (Html.css_margin_len(v) || 0.0)
          end
          if (v = decls["margin"]?)
            box = Html.margin_box(v)
            return box.try(&.top) ||
                   (ui && (tok = v.split[0]?) ? (font_len_px(tok, ui) || 0.0) : 0.0)
          end
          return 0.0
        end
        nil
      end

      # The minimal CSS right-float slice: the box leaves the flow and
      # pins to the containing block's right content edge at its
      # hypothetical flow position (`margin-left` pushes it off the
      # edge — its OUTER box is what later floats stack against); a
      # later right float that would vertically overlap an earlier one
      # caps its right edge at that float's outer left edge. Rendered
      # as an out-of-flow box at absolute canvas coordinates (the
      # containing block's Ui region — the content box — provides the
      # edges; `left` floats stay unsupported).
      private def render_float(ui : Ui, node : XML::Node, st : String?) : Nil
        decls = decl_map(node)
        ui.flush_flow_gap
        top = ui.cursor.y
        w = resolve_px(css_prop(node, "width") || "", ui, :x) || 0.0
        h = resolve_px(css_prop(node, "height") || "", ui, :y) || 0.0
        ml = decls["margin-left"]?.try { |v| Html.css_margin_len(v) } || 0.0
        outer_right = ui.max_rect.right
        @float_bands.each do |(left, ftop, fbottom)|
          if top < fbottom && (top + h) > ftop
            outer_right = {outer_right, left}.min
          end
        end
        outer_left = outer_right - w - ml
        border_left = outer_left + ml
        @float_bands << {outer_left, top, top + h}
        style = Html.declarations(st || "")
          .reject { |k, _| k == "float" }
          .map { |k, v| "#{k}: #{v}" }.join("; ")
        style = append_decl(style, "position", "absolute")
        style = append_decl(style, "left", px(border_left))
        style = append_decl(style, "top", px(top))
        with_decls(node) do
          ui.div(style: style) do |f|
            walk_children(f, node.children)
          end
        end
      end

      # The cell's vertical border extent (top+bottom) from its own
      # declarations — the CSS cell content height is the row height
      # minus this (border-spacing 0). Per-side longhand → per-side
      # shorthand → `border-width` (1-4 values) → `border` shorthand;
      # a `none`/`hidden` style zeroes the side (CSS initial style).
      private def cell_border_v(decls : Hash(String, String)) : Float64
        {"top", "bottom"}.sum do |side|
          none_style = false
          w : Float64? = nil
          if (v = decls["border-#{side}-width"]?)
            w = border_len(v)
          end
          if (v = decls["border-#{side}-style"]?)
            none_style = {"none", "hidden"}.includes?(v.strip.downcase)
          end
          if w.nil? && (v = decls["border-width"]?)
            # 1-4 values: `all`, `tb lr`, `top lr bottom`, `t r b l`
            toks = v.split
            idx = {"top" => 0, "bottom" => 2}[side]?
            vi = toks.size >= 3 ? (idx || 0) : 0
            w = toks[vi]?.try { |t| border_len(t) }
          end
          if (v = decls["border"]?)
            toks = v.split.map(&.downcase)
            w ||= toks.map { |t| border_len(t) }.compact.first?
            none_style ||= toks.includes?("none") ||
                           toks.includes?("hidden")
          end
          none_style ? 0.0 : (w || 0.0)
        end
      end

      # Append a declaration (last wins in the joined style string).
      private def append_decl(style : String?, key : String,
                              val : String) : String
        base = style.nil? || style.strip.empty? ? "" : style.rstrip(';') + "; "
        "#{base}#{key}: #{val}"
      end

      # A CSS length string → px against the ambient Ui (`%` heights
      # in unbounded regions resolve to nil).
      private def resolve_px(s : String, ui : Ui, axis : Symbol) : Float64?
        sl = StyleLength.parse?(s.strip) || return nil
        sl.resolve(ui, axis)
      end

      # The fixed layout slice for columns: hinted columns keep their
      # width, the rest shares what remains of a definite table width
      # (or of the available width when the table is auto).
      private def distribute_columns(colw : Array(Float64?), tw : Float64?,
                                     avail : Float64) : Nil
        fixed = colw.compact.sum
        free_idx = (0...colw.size).select { |i| colw[i].nil? }
        if free_idx.empty?
          return unless tw && fixed > 0
          scale = tw / fixed
          colw.map! { |w| w ? w * scale : nil }
        elsif tw
          budget = tw - fixed
          if budget >= 0
            each = budget / free_idx.size
            free_idx.each { |i| colw[i] = each }
          else
            scale = tw / fixed
            colw.map! { |w| w && w * scale }
          end
        else
          each = (avail - fixed) / free_idx.size
          each = 0.0 if each < 0.0
          free_idx.each { |i| colw[i] = each }
        end
      end

      # The same for rows against a definite table height (a hinted
      # row sum stretches to it; overflow keeps the hints).
      private def distribute_rows(rowh : Array(Float64?), th : Float64?) : Nil
        hinted = rowh.compact.sum
        return unless th && hinted < th
        free = rowh.count(nil)
        if free.zero?
          scale = th / hinted
          rowh.map! { |h| h && h * scale }
        else
          each = (th - hinted) / free
          rowh.each_index { |i| rowh[i] ||= each }
        end
      end

      # ── inline runs ────────────────────────────────────────────────

      # Formatting flags carried across nested inline elements
      # (`<b><i>x</i></b>` renders bold-italic), the inline-run twin
      # of the browser's inherited text properties. `color`/`size`/
      # `family` come from the matched CSS declarations of the
      # enclosing element(s) — the run-style slice of the cascade.
      record RunStyle, bold : Bool = false, italic : Bool = false,
        underline : Bool = false, strike : Bool = false,
        code : Bool = false, script : Float64 = 1.0,
        color : Color32? = nil, size : Float64? = nil,
        family : String? = nil, line_height : Float64? = nil

      private def render_inline_nodes(ui : Ui, nodes,
                                      s : RunStyle = RunStyle.new) : Nil
        nodes.each do |n|
          next if skip_node?(n)
          next if display_of(n) == "none"
          render_inline(ui, n, s)
        end
      end

      private def render_inline(ui : Ui, node : XML::Node,
                                s : RunStyle) : Nil
        if node.text?
          text = norm(node.content)
          return if text.empty?
          if s.color.nil? && (c = inherited("color"))
            s = s.copy_with(color: Html.color(c))
          end
          # font-size / font-family inherit inward (the CSS computed
          # values — `font: 50px/1 Ahem` on an ancestor sizes THIS run)
          if s.family.nil? && (fam = inherited("font-family"))
            s = s.copy_with(family: css_family(fam))
          end
          if s.size.nil?
            s = s.copy_with(size: computed_font_size(ui, s.family))
          end
          if s.line_height.nil? && (lh = inherited("line-height"))
            s = s.copy_with(line_height: css_line_height(lh, s.size))
          end
          ui.add(label_run(text, s, ui.style.font_size))
          return
        end

        # the element's own matched declarations deepen the run style
        # (color/font-size inherit into the children, like CSS)
        s = html_run_style(ui, node, s)

        case display_of(node)
        when "inline-block", "block", "table-caption"
          # the atomic inline (or a block squeezed into an inline run
          # — invalid-ish HTML, browsers flatten): a box in the run
          # whose content lays out as its own block flow. CSS
          # baseline: an inline-block with no in-flow line boxes of
          # its own sits with its bottom MARGIN EDGE on the line's
          # baseline — a box pinning to the band's bottom edge
          # (Ui#cross_align, the replaced-element hook). With text
          # inside, the last line box's baseline rules and the box
          # keeps the band's default placement.
          inline_content = node.children.any? do |c|
            next true if c.text? && !norm(c.content).empty?
            next false unless c.element?
            d = display_of(c)
            d != "none" && d != "block" && !TABLE_DISPLAYS.includes?(d)
          end
          ui.cross_align(:bottom) unless inline_content
          ui.div(style: css_style(node)) do |d|
            with_decls(node) { walk_children(d, node.children) }
          end
          return
        when "table", "inline-table"
          render_table(ui, node, css_style(node))
          return
        end

        case node.name
        when "b", "strong"     then nested_inline(ui, node, s.copy_with(bold: true))
        when "i", "em", "cite", "var", "dfn"
          nested_inline(ui, node, s.copy_with(italic: true))
        when "u"               then nested_inline(ui, node, s.copy_with(underline: true))
        when "s", "del", "strike"
          nested_inline(ui, node, s.copy_with(strike: true))
        when "tt", "code", "kbd", "samp"
          nested_inline(ui, node, s.copy_with(code: true))
        when "small", "sub", "sup"
          nested_inline(ui, node, s.copy_with(script: 0.75))
        when "big"             then nested_inline(ui, node, s.copy_with(script: 1.2))
        when "mark"
          text = only_text(node)
          return unless text
          ui.add(Label.new(label_rich(text, s, ui.style.font_size)
            .color(ui.ctx.style.visuals.text_selection)))
        when "a"
          href = node["href"]? || ""
          text = only_text(node) || href
          ui.add(Hyperlink.new(text, href))
        when "img"
          render_img(ui, node)
        when "br"
          ui.br
        when "button"
          ui.add(Egui::Button.new(only_text(node) || ""))
        when "input"
          value = node["value"]? || ""
          unless node["type"]? == "hidden"
            ui.input(value, placeholder: node["placeholder"]?) { }
          end
        when "span", "abbr", "bdo", "label", "ruby", "rt", "rp",
             "q", "time", "data", "ins", "nobr"
          nested_inline(ui, node, s)
        else
          # unknown inline spelling (HTML's default for unknown
          # tags): transparent, children inline
          nested_inline(ui, node, s)
        end
      end

      private def nested_inline(ui : Ui, node : XML::Node,
                                s : RunStyle) : Nil
        # CSS blockification: an absolutely positioned (or fixed)
        # inline element is OUT OF FLOW — a placed box at its
        # hypothetical static position (the current cursor), the
        # element's own box vocabulary (padding/border/size) applies
        # (the WPT hypothetical-inline group: an abspos span alone on
        # the next line draws at its own `padding-left`).
        if {"absolute", "fixed"}.includes?(
             css_prop(node, "position").try(&.strip.downcase))
          ui.div(style: css_style(node)) do |d|
            with_decls(node) { walk_children(d, node.children) }
          end
          return
        end
        # CSS inline padding: the left side shifts the run along the
        # line (the neighbors push out — the inline box grows), the
        # right reserves the trailing gap — the same allocation the
        # inline replaced element makes (see #render_img_inline).
        # Top/bottom paint outside the line box and don't affect flow.
        # The decls sit on the chain first so font-relative padding
        # (`padding-left: 2em`) reads the element's own font-size.
        @decl_stack.push(decl_map(node))
        pad_l = css_prop(node, "padding-left") || css_prop(node, "padding")
        if pad_l && (n = font_len_px(pad_l, ui)) && n > 0
          ui.allocate_space(Vec2.new(n, 0.0))
        end
        # a block child of an inline element (invalid-ish HTML but
        # browsers flatten it): keep the children inline; the
        # element's declarations sit on the inherit chain while they
        # render
        render_inline_nodes(ui, node.children, s)
        pad_r = css_prop(node, "padding-right")
        if pad_r && (n = font_len_px(pad_r, ui)) && n > 0
          ui.allocate_space(Vec2.new(n, 0.0))
        end
        @decl_stack.pop
      end

      # The matched CSS of an inline element, layered onto the run
      # style: text color and font-size inherit inward, everything
      # else (background/border/…) is container paint the run path
      # doesn't carry.
      private def html_run_style(ui : Ui, node : XML::Node,
                                 s : RunStyle) : RunStyle
        st = css_style(node) || return s
        ws = Html.widget_style(st)
        fam = ws.font_family
        s.copy_with(color: ws.text_color || s.color,
          size: ws.font_size || s.size,
          family: fam ? css_family(fam) : s.family)
      end

      # A CSS line-height value → the Label multiplier (relative to
      # font size): a bare number is the multiplier itself, `em`/`%`
      # read against the run size, a px length divides out.
      private def css_line_height(v : String, size : Float64?) : Float64?
        s = v.strip.downcase
        if (n = s.to_f64?)
          n
        elsif s.ends_with?("em")
          s.rchop("em").to_f64?
        elsif s.ends_with?("%")
          s.rchop("%").to_f64?.try { |p| p / 100.0 }
        elsif (px = Html.border_len(s)) && size && size > 0
          px / size
        end
      end

      # The computed font-size of the run's element (CSS: inherited
      # declared values resolved down the chain — relative units read
      # the enclosing computed size AND the family in effect at their
      # level (`ex` measures THAT font's x-height: html `20px Ahem` →
      # body `2.5ex` = 40px, even when the run itself is serif)).
      private def computed_font_size(ui : Ui, fam : String?) : Float64
        cur = ui.style.font_size
        family : String? = nil
        @decl_stack.each do |m|
          unless family
            if (f = m["font-family"]?)
              family = css_family(f)
            end
          end
          next unless (v = m["font-size"]?)
          s = v.strip.downcase
          if s.ends_with?("px") && (n = s.rchop("px").to_f64?)
            cur = n
          elsif s.ends_with?("pt") && (n = s.rchop("pt").to_f64?)
            cur = n * 96.0 / 72.0
          elsif s.ends_with?("rem") && (n = s.rchop("rem").to_f64?)
            cur = n * ui.style.font_size
          elsif s.ends_with?("em") && (n = s.rchop("em").to_f64?)
            cur = n * cur
          elsif s.ends_with?("ex") && (n = s.rchop("ex").to_f64?)
            use_fam = family || fam
            fonts = use_fam ? ui.ctx.fonts_for(use_fam, false, false)
                             : ui.fonts
            cur = n * fonts.x_height_at(cur)
          end
        end
        cur
      end

      # A CSS font-size value ("50px", "1.5em" → the em reads against
      # the default body size) → px.
      private def css_px(v : String) : Float64?
        s = v.strip.downcase
        if s.ends_with?("em") || s.ends_with?("rem")
          s.rchop("em").rchop("r").to_f64?.try { |n| n * 16.0 }
        elsif s.ends_with?("pt")
          s.rchop("pt").to_f64?.try { |n| n * 96.0 / 72.0 }
        else
          Html.border_len(s)
        end
      end

      # One CSS length of a box/inline declaration against the
      # element's computed font-size (CSS font-relative units: `em`
      # reads the element's own font, `ex` its x-height, `rem` the
      # root size). Absolute units and px via Html#style_len_px; nil
      # for %/auto/junk — those resolve later against the containing
      # block. Call inside `with_decls(node)` so the element's own
      # `font-size` counts.
      private def font_len_px(v : String, ui : Ui) : Float64?
        s = v.strip.downcase
        if s.ends_with?("rem") && (n = s.rchop("rem").to_f64?)
          n * ui.style.font_size
        elsif s.ends_with?("em") && (n = s.rchop("em").to_f64?)
          n * computed_font_size(ui, nil)
        elsif s.ends_with?("ex") && (n = s.rchop("ex").to_f64?)
          # `ex` measures the element's OWN family's x-height (CSS):
          # `width: 1ex` on a `font: 20px Ahem` div is that family's
          # x-height, not the ambient default stack's. The walk chain
          # carries the family (the `font` shorthand expands into
          # longhands — see decl_map); no family spelled → the
          # ambient stack.
          size = computed_font_size(ui, nil)
          family : String? = nil
          @decl_stack.each do |m|
            next if family
            family = css_family(m["font-family"]) if m["font-family"]?
          end
          fonts = family ? ui.ctx.fonts_for(family) : ui.fonts
          n * fonts.x_height_at(size)
        else
          Html.style_len_px(s)
        end
      end

      # The box-model declarations of a style string with
      # font-relative lengths resolved to px (see #font_len_px):
      # `width: 11.6em` under `font-size: 10px` is 116px, not the
      # ambient-size misread. Other keys pass through untouched.
      private def css_lengths_px(st : String?, ui : Ui) : String?
        return st if st.nil? || st.strip.empty?
        box = Set{"width", "height", "margin", "margin-top",
                  "margin-right", "margin-bottom", "margin-left",
                  "padding", "padding-top", "padding-right",
                  "padding-bottom", "padding-left"}
        Html.declarations(st).map do |k, v|
          if box.includes?(k)
            toks = v.split.map { |t|
              (n = font_len_px(t, ui)) ? "#{n.round}px" : t }
            "#{k}: #{toks.join(" ")}"
          else
            "#{k}: #{v}"
          end
        end.join("; ")
      end

      # A CSS font-family list ("Ahem", `"Fira Sans", sans-serif") →
      # the FIRST family, quotes stripped (the engine's family stack
      # routing needs the bare name; fallbacks re-resolve downstream).
      private def css_family(v : String) : String
        first = v.split(',')[0].strip
        first = first.gsub('"', "").gsub('\'', "")
        first.empty? ? v.strip : first
      end

      private def label_run(text : String, s : RunStyle,
                            base_size : Float64) : Label
        label = Label.new(label_rich(text, s, base_size))
        # CSS line-height (the `font: 50px/1 …` shorthand slot): a
        # multiplier over the run size (nil = the engine default).
        label.line_height = s.line_height if s.line_height
        label
      end

      private def label_rich(text : String, s : RunStyle,
                             base_size : Float64) : RichText
        rt = RichText.new(text)
        rt = rt.bold if s.bold
        rt = rt.italic if s.italic
        rt = rt.underline if s.underline
        rt = rt.strikethrough if s.strike
        rt = rt.code if s.code
        if (c = s.color)
          rt = rt.color(c)
        end
        base = s.size || base_size
        rt = rt.size(base * s.script) if s.script != 1.0 || s.size
        if (fam = s.family)
          rt = rt.family(fam)
        end
        rt
      end

      # `<img>`: a replaced inline element. `src` resolves against
      # the document's base dir; non-file urls and missing files
      # render a placeholder box (the image pipeline phase comes
      # with the CSS phase — both reftest legs get the same shape,
      # so comparisons stay honest).
      private def render_img(ui : Ui, node : XML::Node) : Nil
        # CSS `position: absolute/fixed` on the replaced element: the
        # img leaves the line — a placed box carries it (#placed_box
        # resolves the offsets against the containing block — or the
        # viewport for the initial containing block — and the
        # right/bottom pinning settles on the img's own size the frame
        # after, the engine's out-of-flow contract).
        case css_prop(node, "position").try(&.strip.downcase)
        when "absolute", "fixed"
          ui.div(style: css_style(node)) do |d|
            with_decls(node) { render_img_inline(d, node) }
          end
          return
        end
        with_decls(node) { render_img_inline(ui, node) }
      end

      # The inline replaced-element render (the line-box img) — the
      # body of #render_img for the in-flow spellings.
      private def render_img_inline(ui : Ui, node : XML::Node) : Nil
        src = node["src"]?
        path = src.try { |s| resolve_src(s) }
        w = html_img_length(node["width"]?, ui.available_width)
        h = html_img_length(node["height"]?, ui.available_height)
        md = decl_map(node)
        # CSS margins on the inline replaced element: the line box
        # grows by them, same as the padding sides (CSS 10.3.1 —
        # horizontal margins apply to inline replaced elements)
        mar_l_px = md["margin-left"]?.try { |v| font_len_px(v, ui) } ||
                   md["margin"]?.try { |v| Html.margin_box(v).try(&.left) }
        if mar_l_px && mar_l_px > 0
          ui.allocate_space(Vec2.new(mar_l_px, 0.0))
        end
        # CSS padding on the inline replaced element: the left side
        # shifts the img along the line (the neighbors push out — the
        # inline box grows), `padding-right` reserves the trailing gap
        pad_l = md["padding-left"]? || md["padding"]?
        if pad_l && (n = font_len_px(pad_l, ui)) && n > 0
          ui.allocate_space(Vec2.new(n, 0.0))
        end
        # CSS `vertical-align: bottom` on the inline replaced element:
        # the img pins to the line band's bottom edge (see
        # Ui#cross_align — the strut row makes the band the line box).
        # Set AFTER the padding allocations — the pending alignment is
        # consumed by the img's own placement
        if md["vertical-align"]?.try(&.strip.downcase) == "bottom"
          ui.cross_align(:bottom)
        end
        if path && File.file?(path)
          ui.img(path, width: w, height: h, alt: node["alt"]?,
            style: css_style(node))
        else
          # a missing/remote src still occupies its box (the alt text
          # would go here in the image pipeline phase)
          ui.allocate_space(Vec2.new(w || 32.0, h || 32.0))
        end
        pad_r = md["padding-right"]?
        if pad_r && (n = font_len_px(pad_r, ui)) && n > 0
          ui.allocate_space(Vec2.new(n, 0.0))
        end
        mar_r_px = md["margin-right"]?.try { |v| font_len_px(v, ui) } ||
                   md["margin"]?.try { |v| Html.margin_box(v).try(&.right) }
        if mar_r_px && mar_r_px > 0
          ui.allocate_space(Vec2.new(mar_r_px, 0.0))
        end
      end

      # HTML legacy length grammar for the img width/height
      # presentation attributes: pixels ("200", "200px") or a
      # percentage of the containing block ("100%").
      private def html_img_length(v : String?, container : Float64) : Float64?
        return nil unless v
        s = v.strip
        if s.ends_with?("%") && (pct = s.rchop("%").to_f64?)
          pct / 100.0 * container
        else
          s.to_f64?
        end
      end

      private def resolve_src(src : String) : String?
        return nil if {"http://", "https://", "data:", "//"}
          .any? { |p| src.starts_with?(p) }
        if (base = @base_dir)
          File.expand_path(src, base)
        else
          src
        end
      end

      # ── text helpers ───────────────────────────────────────────────

      # Whitespace collapse (HTML default): any run of whitespace →
      # one space; run-edge spaces are dropped (the layout's word
      # gap stands in for inter-word spaces).
      private def norm(s : String) : String
        s.gsub(/\s+/, " ").strip
      end

      # The whole subtree's text, whitespace-collapsed — for elements
      # that render as a single label (`p` without element children,
      # `a`, `dt`). nil when there is no visible text.
      private def only_text(node : XML::Node) : String?
        text = norm(node_text(node))
        text.empty? ? nil : text
      end

      private def node_text(node : XML::Node) : String
        String.build do |io|
          collect_text(node, io)
        end
      end

      private def collect_text(node : XML::Node, io : IO) : Nil
        if node.text?
          io << node.content
        else
          node.children.each { |c| collect_text(c, io) }
        end
      end

      # `<pre>`: whitespace verbatim, the browser's one leading
      # newline right after the tag dropped.
      private def pre_text(node : XML::Node) : String
        text = node_text(node)
        text = text[1..] if text.starts_with?('\n')
        text
      end
    end
  end
end
