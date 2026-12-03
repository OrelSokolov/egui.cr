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

      # `base_dir` resolves relative `img src` paths (the directory
      # of the HTML file being rendered); nil = only absolute srcs.
      def initialize(source : String, @base_dir : String? = nil)
        doc = XML.parse_html(source)
        root = doc.root || raise ArgumentError.new("empty document")
        collect_styles(root)
        @body = find_body(root)
      end

      private def collect_styles(node : XML::Node) : Nil
        return unless node.element?
        if node.name == "style"
          @rules.concat(parse_stylesheet(node.content))
          return
        end
        node.children.each { |c| collect_styles(c) }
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
        return nil if parts.empty?
        resolve_urls(parts.join("; "))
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

      # Render the document into the given Ui (the browser's
      # scrollable page area — a central panel in practice).
      def show(ui : Ui) : Nil
        walk_children(ui, body.children)
      end

      # ── block flow ─────────────────────────────────────────────────

      # Walk a container's children: block children render into the
      # flow, each run of consecutive inline children is collected
      # into one wrapping row.
      private def walk_children(ui : Ui, nodes) : Nil
        run = [] of XML::Node
        nodes.each do |n|
          next if skip_node?(n)
          if block_node?(n)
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
        ui.horizontal(wrap: true) { |row| render_inline_nodes(row, run) }
      end

      private def skip_node?(node : XML::Node) : Bool
        return true if node.text? && node.content.strip.empty?
        node.element? && SKIP_TAGS.includes?(node.name)
      end

      private def block_node?(node : XML::Node) : Bool
        node.element? && BLOCK_TAGS.includes?(node.name)
      end

      private def render_block(ui : Ui, node : XML::Node) : Nil
        st = css_style(node)
        case node.name
        when "p"
          if (text = only_text(node))
            ui.p(text, style: st)
          else
            p_frame(ui) { walk_children(ui, node.children) }
          end
        when "div", "article", "section", "aside", "nav", "header",
             "footer", "main", "figure", "center", "hgroup",
             "figcaption", "form"
          ui.div(style: st) { |d| walk_children(d, node.children) }
        when "address"
          p_frame(ui) { walk_children(ui, node.children) }
        when "blockquote"
          ui.blockquote { |q| walk_children(q, node.children) }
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
            ui.li { |li| walk_children(li, node.children) }
          end
        when "dl"
          ui.div { |d| walk_children(d, node.children) }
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
          ui.div { |d| d.allocate_space(Vec2.new(18.0, 0.0))
            walk_children(d, node.children) }
        when "table"
          render_table(ui, node)
        when "tr", "td", "th" # stray outside a table: plain blocks
          ui.div { |d| walk_children(d, node.children) }
        when "details"
          summary = node.children.select(&.element?)
            .find(&.name.==("summary")).try { |s| only_text(s) } || ""
          ui.details(summary, open: !node["open"]?.nil?) do |b|
            walk_children(b, node.children)
          end
        when "summary" # rendered by <details> above
        when "fieldset"
          legend = node.children.select(&.element?)
            .find(&.name.==("legend")).try { |s| only_text(s) } || ""
          ui.fieldset(legend) { |f| walk_children(f, node.children) }
        else
          # unknown block-ish spelling: transparent container
          ui.div { |d| walk_children(d, node.children) }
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

      # `<table>` without table layout: each `tr` becomes a row of
      # cell boxes (approximation — the real table layout is a later
      # phase; the CONTENT and row structure still render).
      private def render_table(ui : Ui, node : XML::Node) : Nil
        ui.div(style: css_style(node)) do |t|
          node.children.select(&.element?).each do |child|
            case child.name
            when "tr", "td", "th" then render_table_row(t, child)
            when "thead", "tbody", "tfoot", "caption"
              walk_children(t, child.children)
            end
          end
        end
      end

      private def render_table_row(ui : Ui, tr : XML::Node) : Nil
        cells = tr.children.select(&.element?)
          .select { |c| {"td", "th"}.includes?(c.name) }
        if cells.empty?
          walk_children(ui, tr.children)
        else
          ui.horizontal(wrap: false) do |row|
            cells.each do |cell|
              row.div { |c| walk_children(c, cell.children) }
            end
          end
        end
      end

      # ── inline runs ────────────────────────────────────────────────

      # Formatting flags carried across nested inline elements
      # (`<b><i>x</i></b>` renders bold-italic), the inline-run twin
      # of the browser's inherited text properties. `color`/`size`
      # come from the matched CSS declarations of the enclosing
      # element(s) — the run-style slice of the cascade.
      record RunStyle, bold : Bool = false, italic : Bool = false,
        underline : Bool = false, strike : Bool = false,
        code : Bool = false, script : Float64 = 1.0,
        color : Color32? = nil, size : Float64? = nil

      private def render_inline_nodes(ui : Ui, nodes,
                                      s : RunStyle = RunStyle.new) : Nil
        nodes.each do |n|
          next if skip_node?(n)
          render_inline(ui, n, s)
        end
      end

      private def render_inline(ui : Ui, node : XML::Node,
                                s : RunStyle) : Nil
        if node.text?
          text = norm(node.content)
          return if text.empty?
          ui.add(label_run(text, s, ui.style.font_size))
          return
        end

        # the element's own matched declarations deepen the run style
        # (color/font-size inherit into the children, like CSS)
        s = html_run_style(ui, node, s)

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
        # browsers flatten it): keep the children inline
        render_inline_nodes(ui, node.children, s)
      end

      # The matched CSS of an inline element, layered onto the run
      # style: text color and font-size inherit inward, everything
      # else (background/border/…) is container paint the run path
      # doesn't carry.
      private def html_run_style(ui : Ui, node : XML::Node,
                                 s : RunStyle) : RunStyle
        st = css_style(node) || return s
        ws = Html.widget_style(st)
        s.copy_with(color: ws.text_color || s.color,
          size: ws.font_size || s.size)
      end

      private def label_run(text : String, s : RunStyle,
                            base_size : Float64) : Label
        Label.new(label_rich(text, s, base_size))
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
