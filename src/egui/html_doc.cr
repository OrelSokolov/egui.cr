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

      # The element's matched declarations, document order, plus the
      # element's own `style` attribute last (it wins). nil when
      # nothing matches.
      private def css_style(node : XML::Node) : String?
        return nil if @rules.empty?
        tag = node.name.downcase
        classes = (node["class"]? || "").split
        matched = @rules.select { |r| r.selectors.any? { |s|
          rule_matches?(s, node) } }.map(&.declarations)
        parts = matched.reject(&.empty?)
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
        resolve_urls(style)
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
        # exactly like its children.
        root = body.parent
        if root && root.element?
          with_decls(root) do
            with_decls(body) do
              walk_children(ui, body.children)
            end
          end
        else
          with_decls(body) do
            walk_children(ui, body.children)
          end
        end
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
          else
            run << n
          end
        end
        flush_inline(ui, run)
      end

      private def flush_inline(ui : Ui, run : Array(XML::Node)) : Nil
        return if run.empty?
        # The line box hugs its inline boxes (seed 0 — no egui
        # interact_size strut): a 15px `<img>` alone on the line sits
        # flush at the block edge, like the browser's replaced-element
        # line (the text runs carry their own ~1.2em line boxes).
        ui.horizontal(wrap: true, seed: 0.0) do |row|
          render_inline_nodes(row, run)
        end
      end

      private def skip_node?(node : XML::Node) : Bool
        return true if node.text? && node.content.strip.empty?
        node.element? && SKIP_TAGS.includes?(node.name)
      end

      private def render_block(ui : Ui, node : XML::Node) : Nil
        st = css_style(node)
        d = display_of(node)
        return render_table(ui, node, st) if d == "table" ||
                                              d == "inline-table"
        case node.name
        when "p"
          if (text = only_text(node))
            ui.p(text, style: st)
          else
            with_decls(node) { p_frame(ui) { walk_children(ui, node.children) } }
          end
        when "div", "article", "section", "aside", "nav", "header",
             "footer", "main", "figure", "center", "hgroup",
             "figcaption", "form"
          ui.div(style: st) do |dd|
            with_decls(node) { walk_children(dd, node.children) }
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

      # The vocabulary `p` margins around arbitrary block content.
      private def p_frame(ui : Ui, &block : Ui ->) : Nil
        line_h = ui.style.font_size * Fonts::LINE_H_FACTOR
        ui.allocate_space(Vec2.new(0.0, line_h * 0.35))
        block.call(ui)
        ui.allocate_space(Vec2.new(0.0, line_h * 0.35))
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
      # One collected column: width hint, declarations, span.
      record TableCol, width : String?, decls : Hash(String, String),
        span : Int32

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

        # captions: block boxes above the grid
        node.children.each do |c|
          next unless c.element?
          next if skip_node?(c)
          if c.name.downcase == "caption" || display_of(c) == "table-caption"
            ui.div(style: css_style(c)) do |cc|
              with_decls(c) { walk_children(cc, c.children) }
            end
          end
        end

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
        if tw_px.nil? && hints.any? { |h| h }
          style = append_decl(st, "width", px(colw.compact.sum))
        else
          style = st
        end

        # per-column declarations (a colgroup's paint rides onto its
        # span of columns)
        coldecls = Array(Hash(String, String)).new(ncols) do
          {} of String => String
        end
        ci = 0
        cols.each do |c|
          c.span.times { |k| coldecls[ci + k] = c.decls if ci + k < ncols }
          ci += c.span
        end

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
          with_decls(node) do
            render_row_segments(t, segments, placements, rowh, colw,
              coldecls)
          end
        end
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
                               group_decls : Hash(String, String)? = nil) : Nil
        nodes.each do |n|
          next unless n.element?
          next if skip_node?(n)
          name = n.name.downcase
          d = display_of(n)
          if name == "colgroup" || d == "table-column-group"
            kids = n.children.select(&.element?)
            if kids.any? { |c| c.name.downcase == "col" ||
                           display_of(c) == "table-column" }
              collect_cols(kids, cols, decl_map(n))
            else
              # a colgroup with only `span`: the group IS the column
              cols << table_col(n, group_decls)
            end
          elsif name == "col" || d == "table-column"
            cols << table_col(n, group_decls)
          end
        end
      end

      # A column's declarations: its own over the enclosing group's
      # (a colgroup background paints the columns that spell none of
      # their own — the CSS paint order).
      private def table_col(n : XML::Node,
                            group_decls : Hash(String, String)? = nil) : TableCol
        span = (n["span"]?.try(&.to_i?) || 1).clamp(1, 1000)
        decls = decl_map(n)
        if group_decls
          merged = group_decls.dup
          decls.each { |k, v| merged[k] = v }
          decls = merged
        end
        width = css_prop(n, "width") || n["width"]?
        width ||= group_decls.try { |g| g["width"]? } if decls["width"]?.nil?
        TableCol.new(width, decls, span)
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
                                      coldecls : Array(Hash(String, String))) : Nil
        ri = 0
        segments.each do |seg|
          idx = (ri...(ri + seg.rows.size)).to_a
          if (g = seg.group)
            t.div(style: css_style(g)) do |gui|
              with_decls(g) do
                seg.rows.each_with_index do |row, k|
                  render_table_row(gui, row, placements[idx[k]],
                    rowh[idx[k]], colw, coldecls)
                end
              end
            end
          else
            seg.rows.each_with_index do |row, k|
              render_table_row(t, row, placements[idx[k]],
                rowh[idx[k]], colw, coldecls)
            end
          end
          ri += seg.rows.size
        end
      end

      private def render_table_row(ui : Ui, row : TableRowRec,
                                   placed : Array(Tuple(TableCell, Int32)),
                                   rh : Float64?, colw : Array(Float64?),
                                   coldecls : Array(Hash(String, String))) : Nil
        style = row.node ? css_style(row.node.not_nil!) : nil
        style = append_decl(style, "height", px(rh)) if rh
        ui.div(style: style) do |rui|
          if row.node
            with_decls(row.node.not_nil!) do
              render_cells(rui, placed, rh, colw, coldecls)
            end
          else
            render_cells(rui, placed, rh, colw, coldecls)
          end
        end
      end

      private def render_cells(ui : Ui,
                               placed : Array(Tuple(TableCell, Int32)),
                               rh : Float64?, colw : Array(Float64?),
                               coldecls : Array(Hash(String, String))) : Nil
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
            style = append_decl(style, "width", px(w))
            # CSS cell content height: the row height minus the
            # cell's own vertical borders (border-spacing 0)
            style = append_decl(style, "height",
              px(rh - cell_border_v(decls))) if rh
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
          if s.size.nil? && (fs = inherited("font-size"))
            s = s.copy_with(size: css_px(fs))
          end
          if s.family.nil? && (fam = inherited("font-family"))
            s = s.copy_with(family: css_family(fam))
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
          # whose content lays out as its own block flow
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
        # a block child of an inline element (invalid-ish HTML but
        # browsers flatten it): keep the children inline; the
        # element's declarations sit on the inherit chain while they
        # render
        @decl_stack.push(decl_map(node))
        render_inline_nodes(ui, node.children, s)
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
        src = node["src"]?
        path = src.try { |s| resolve_src(s) }
        w = html_img_length(node["width"]?, ui.available_width)
        h = html_img_length(node["height"]?, ui.available_height)
        if path && File.file?(path)
          ui.img(path, width: w, height: h, alt: node["alt"]?,
            style: css_style(node))
        else
          # a missing/remote src still occupies its box (the alt text
          # would go here in the image pipeline phase)
          ui.allocate_space(Vec2.new(w || 32.0, h || 32.0))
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
