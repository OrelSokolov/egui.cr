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
    # The document paint-order base (the flat CSS paint model, see
    # Html::Document#z_overlays): the document's content ambient rides
    # at DOC_BASE_Z — well above the app's panel fill (layer 0) the
    # page renders over — with the float band one above it and the
    # positioned band two above. Negative CSS z-index interpolates
    # into the gap between the canvas background (layer 1) and the
    # content ambient, order preserved.
    DOC_BASE_Z = 1_000_000_000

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

      # CSS border-style values that turn a border's paint on (the
      # initial `none`/`hidden` stay off).
      BORDER_STYLE_VALUES = {"solid", "dashed", "dotted", "double",
                             "groove", "ridge", "inset", "outset"}

      # The `font-weight` values the run's bold face carries (the CSS
      # keywords and the ladder's upper half — 600+ maps to bold).
      RUN_BOLD_WEIGHTS = {"bold", "bolder", "600", "700", "800", "900"}

      # The inline container tags #inline_phantom? may drop from a run
      # when the whole subtree is empty — the transparent containers
      # and the pure-text formatting tags (the nested_inline
      # vocabulary minus the atomic/content-bearing spellings: `a`
      # renders its href, `mark` its selection paint).
      PHANTOM_INLINE_TAGS = Set{"span", "abbr", "bdo", "label", "ruby",
                                "rt", "rp", "q", "time", "data", "ins",
                                "nobr", "b", "strong", "i", "em", "u",
                                "s", "del", "strike", "small", "big",
                                "sub", "sup", "code", "tt", "kbd",
                                "samp", "var", "cite", "dfn"}

      getter body : XML::Node

      # ── the `<style>` cascade (first slice) ────────────────────────

      # One simple selector: the optional tag (`nil` = any, `*` = any),
      # its class list, id, attribute tests and the pseudo spellings.
      # A compound `div.card#x[title]` fills them all.
      record AttrSel, name : String, op : Symbol, value : String, ci : Bool
      record SimpleSel, tag : String?, classes : Array(String), id : String?,
        pseudo : String? = nil, pclass : String? = nil,
        attrs : Array(AttrSel) = [] of AttrSel

      # The legacy single-colon pseudo-ELEMENT spellings (CSS 2.1);
      # everything else after `:` parses as a pseudo-CLASS — an
      # unknown one invalidates the selector (CSS 4: matches nothing).
      PSEUDO_ELEMENTS = {"first-letter", "first-line", "before", "after"}
      PSEUDO_CLASSES  = {"first-child", "last-child", "only-child", "empty"}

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

      # The wrapped-run line-box pass: pass 1 records every run item's
      # visual-line origin and the band after it (a measure bracket
      # re-runs #emit_row), pass 2 bakes the per-line paint shifts and
      # bumps the row band to each line's union height at the line's
      # last item — the wrap then advances by the union (the CSS line
      # stacking) instead of the tallest allocation.
      @line_measure_rec : Array({Float64, Float64, Float64})? = nil
      @pending_line_bumps : Hash(Int32, Float64)? = nil

      # The resolved declarations of the ancestors being walked
      # (innermost last) — the `inherit` keyword and the
      # default-inherited properties (`color`) resolve against it.
      @decl_stack = [] of Hash(String, String)
      # The element each stack entry belongs to (see #push_decls — the
      # duplicate push of the SAME element flattens to one entry).
      @decl_stack_nodes = [] of XML::Node?

      # CSS soft wrap opportunities across inline runs (see
      # #render_inline): true while the inline run on the current line
      # ended WITHOUT a whitespace boundary, so the next run glues to
      # it — no line break between `<span>a</span><span>b</span>`.
      # Reset when a run ends in whitespace, at a whitespace-only text
      # node, at every atomic inline, and at every fresh inline row
      # (#flush_inline).
      @inline_glue = false

      # One-shot suppression of the leading-space re-attach (see
      # #render_inline's text branch): a dropped space BEFORE a boxed
      # inline renders OUTSIDE its box — allocated by #nested_inline's
      # boxed branch at the OUTER run's font, never glued inside the
      # box's own run where it would paint the box's background (the
      # c43-rpl-ibx-000 corpus: the space between the img and the red
      # span showed a red strip). Consumed by the box's first text run.
      @no_leading_space_attach = false

      # The row's float hoist phase (see #flush_inline): :normal —
      # items render in place; :floats — the hoisted-float front pass
      # (only float nodes render, via explicit #render_inline calls);
      # :content — the main pass, floated nodes SKIP (they already
      # painted in the front pass).
      @row_float_phase = :normal

      # CSS `unicode-bidi: bidi-override` (UAX#9 X1): the inline run
      # renders in strict visual order — the character sequence (and
      # with it the inline ITEM sequence) reverses, borders/padding/
      # margins stay on their physical sides. Set on the block
      # container whose content reverses (#render_block) and on an
      # inline element declaring it (#render_inline); #flush_inline
      # reverses the collected item order and #render_inline mirrors
      # each text node (edge spaces swap sides — white space
      # processing runs on the LOGICAL text, before the reordering).
      @bidi_override = false

      # CSS `text-indent`: the block container whose FIRST line box is
      # being opened (see #flush_inline — the slot is consumed by that
      # first flush; wrapped lines and sibling blocks' lines never see
      # it). Set by #render_block / the inline-block branch.
      @text_indent_node : XML::Node? = nil

      # One placed float's outer box — {left, right, top, bottom, side}
      # in canvas coordinates. A later float vertically overlapping a
      # band caps its own edge at the band's facing edge (CSS §9.5.1:
      # floats may not overlap). Reset at the start of every frame
      # (#show).
      private record FloatBand,
        left : Float64, right : Float64, top : Float64,
        bottom : Float64, side : Symbol,
        # the BORDER box inside the margin box: floats may not
        # OVERLAP borders (margins between floats may — CSS 9.5.1),
        # the hit tests run on these
        bord_left : Float64, bord_right : Float64,
        bord_top : Float64, bord_bottom : Float64

      @float_bands = [] of FloatBand
      # The active ::first-letter declarations (the block chain's
      # merged pseudo cascade) — consumed by the first letter the
      # walk renders, nil once taken.
      @first_letter : Array(Hash(String, String))? = nil
      # The active ::first-line declarations (the block chain's merged
      # pseudo cascade) — consumed by the block's FIRST line box (the
      # first #flush_inline under the declaring block).
      @first_line : Array(Hash(String, String))? = nil
      # The flushing line box closes with an ::after box — the last
      # run's trailing space renders before it (see #trailing_space?).
      @after_closes_line = false
      # the walk's Ui (set at #show): the parent-font resolution for
      # computed-value inheritance (#resolve_inherit) needs it
      @walk_ui : Ui? = nil
      # The float box widths as painted last frame (the settle cache —
      # an auto-width float's band takes its true shrink-wrap width).
      @float_painted = {} of UInt64 => Vec2
      # The float-body nesting depth: line boxes INSIDE a float clear
      # no bands (the float's own band must not indent its content —
      # see #place_line_beside_floats).
      @float_depth = 0
      # The generated-content state: the quote depth (CSS 12.3.1 —
      # open-quote deepens, close-quote pops), the counter table
      # (counter-reset/increment on the walk), and the pending
      # ::before/::after specs the next line box consumes.
      @quote_depth = 0
      @counters = {} of String => Int32
      @pseudo_before : {String, Array(Hash(String, String))}? = nil
      @pseudo_after : {String, Array(Hash(String, String))}? = nil

      # The paint layer z of the enclosing STACKING CONTEXTS (the
      # root document context first, value 1 — the content ambient;
      # innermost last). Each positioned element with a non-auto
      # z-index opens one at its paint layer: a descendant's negative
      # z-index is held just above that context's background instead
      # of escaping below the flow (CSS2.1 Appendix E). Reset at the
      # start of every frame (#show).
      @z_ctx = [1]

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
        collect_stylesheet(css, rules, 0)
        rules
      end

      # The stylesheet text's rules into `out` — `@import` statements
      # load their sheets inline (the imported rules cascade BEFORE
      # the importing sheet's own, CSS 6.3); the depth guard caps the
      # import cycles.
      private def collect_stylesheet(css : String, rules : Array(StyleRule),
                                     depth : Int32) : Nil
        css = css.gsub(/\/\*.*?\*\//m, " ")
        # The XHTML serialization wraps style content in CDATA — the
        # HTML parser hands the markers through as text. An @charset
        # at-rule (the imported files' encoding tag) drops here too —
        # the engine reads every sheet as UTF-8.
        css = css.gsub("<![CDATA[", " ").gsub("]]>", " ")
          .gsub(/@charset\s+['"][^'"]*['"]\s*;/i, " ")
          # CDO/CDC (`<!--`, `-->`) are ignored tokens at the
          # stylesheet's top level (CSS 4.1.9) — the HTML-comment
          # spelling around style content must not glue into
          # selectors (css1 c11-import-000)
          .gsub("<!--", " ").gsub("-->", " ")
        chunk = String::Builder.new
        seen_rule = false
        pending = false # non-whitespace garbage accumulated since the last rule end
        depth = 0
        i = 0
        n = css.size
        while i < n
          ch = css[i]
          if ch == '{'
            depth += 1
          elsif ch == '}'
            depth -= 1
            # an INVALID ruleset (no selector parses) is dropped, not
            # a rule — it does not block a following @import (CSS
            # 6.3: the rule must precede every VALID rule)
            added = parse_rules_chunk(chunk.to_s, rules)
            seen_rule = true if added
            chunk = String::Builder.new
            pending = false
            i += 1
            next
          end
          # CSS 6.3: @import stands at the stylesheet's TOP LEVEL and
          # BEFORE every valid rule — inside a block, after a rule, or
          # after garbage in the pending prelude it is invalid and
          # ignored (the garbage ruleset swallows it — at-import-011)
          if depth == 0 && !seen_rule && ch == '@' && !pending &&
             css[i..].size >= 7 && css[i..].downcase.starts_with?("@import")
            j = css.index(';', i) || n
            import_url(css[i...j], depth, rules)
            i = j + 1
            next
          end
          # a top-level blockless at-rule (`@media;`, `@page;`,
          # `@charset;`) is syntactically valid and ignored — it does
          # not block a following @import (at-import-009); skip its
          # statement so it doesn't pile up as pending garbage
          if depth == 0 && ch == '@'
            j = css.index(';', i)
            k = css.index('{', i)
            if j && (!k || j < k)
              i = j + 1
              next
            end
          end
          pending = true unless ch.whitespace?
          chunk << ch
          i += 1
        end
        parse_rules_chunk(chunk.to_s, rules)
      end

      # One @import statement: the url spelling (`url("...")`) or the
      # bare string; a trailing media query reads as `all` (the
      # engine applies the sheet unconditionally).
      private def import_url(stmt : String, depth : Int32,
                             rules : Array(StyleRule)) : Nil
        # an unterminated statement (the EOF corpus: no closing quote
        # or semicolon) parses no url
        url = stmt[/url\(\s*['"]?([^'")]+?)['"]?\s*\)/i, 1]? ||
              stmt[/@import\s+['"]([^'"]+)['"]/i, 1]?
        return unless url
        # a trailing media list qualifies the import (CSS 6.3): the
        # engine renders screen media — an empty/`all`/`screen` term
        # applies the sheet, anything print-ish or unsatisfiable skips
        # it (a comma list applies if ANY term matches)
        media = stmt.sub(/@import\s+/, "").sub(/url\(\s*['"]?([^'")]+?)['"]?\s*\)/i, "")
          .sub(/['"][^'"]*['"]/, "").sub(";", "").strip
        ok = media.empty? || media.split(',').any? do |term|
          t = term.strip.downcase
          t == "all" || t == "screen"
        end
        return unless ok
        u = url.strip
        return if {"http://", "https://", "data:", "//"}.any? { |p|
          u.starts_with?(p) }
        return unless (base = @base_dir)
        path = File.expand_path(u, base)
        return unless File.file?(path)
        # the engine reads every sheet as UTF-8 — an encoded sheet's
        # bytes scrub to replacement chars (the at-charset corpus)
        collect_stylesheet(File.read(path).scrub, rules, depth + 1)
      end

      # The `selector { declarations }` chunks of one stylesheet
      # segment (between @import statements). Returns whether any rule
      # was kept (a valid selector list) — an invalid ruleset reports
      # false, the @import ordering check must not see it as a rule.
      private def parse_rules_chunk(css : String, rules : Array(StyleRule)) : Bool
        added = false
        css.split('}') do |chunk|
          i = chunk.index('{') || next
          sels = chunk[0...i].split(',').map do |sel|
            # the tag folds to lowercase (HTML tag names are
            # case-insensitive) — classes and ids keep their case
            # (CSS attribute matching is case-sensitive)
            parse_selector(sel.strip)
          end.compact
          decls = chunk[(i + 1)..].strip
          next if sels.empty? || decls.empty?
          rules << StyleRule.new(sels, decls)
          added = true
        end
        added
      end

      # One compound of a selector: `div`, `.card`, `#x`, `div.card#x`,
      # `*`, attribute tests (`[id=id1]`, `[title="t"]`, `[href^="h"]`)
      # and the pseudo spellings — pseudo-ELEMENTS (first-letter/
      # first-line/before/after, the legacy single-colon too) and the
      # structural pseudo-classes. Anything else after `:` parses to a
      # selector that can never match — those stay unsupported without
      # erroring.
      private def parse_compound(sel : String) : SimpleSel?
        return nil if sel.empty?
        pseudo : String? = nil
        pclass : String? = nil
        attrs : Array(AttrSel) = [] of AttrSel
        # the `[...]` tests pull out first (a value may itself carry
        # `.`/`#`/`:` punctuation)
        while (m = sel.match(/\[([^\[\]]+)\]/))
          a = parse_attr_sel(m[1]) || return nil
          attrs << a
          sel = sel.sub(m[0], " ")
        end
        sel = sel.strip
        while (i = sel.index(':'))
          tail = sel[(i + (sel[i + 1]? == ':' ? 2 : 1))..]
          return nil if tail.empty?
          # the pseudo names run to the compound's end — a compound may
          # STACK them (`div:first-child:first-line`): each spelling
          # parses in turn, the pseudo-element (only one per compound,
          # CSS Selectors) and the pseudo-class ride their own fields
          tail.gsub("::", ":").split(':').each do |nm|
            return nil if nm.empty?
            name = nm.downcase
            if PSEUDO_ELEMENTS.includes?(name)
              pseudo = name
            else
              return nil unless PSEUDO_CLASSES.includes?(name)
              pclass = name
            end
          end
          sel = sel[0...i]
        end
        tag : String? = nil
        classes = [] of String
        id : String? = nil
        sel.split(/(?=[.#])/).each do |part|
          next if part.empty?
          if part.starts_with?('.')
            return nil if part.size < 2 # bare `.` — invalid selector
            # CSS ident syntax: a class name cannot start with a digit
            # (unescaped) — `.1` is an invalid selector, the rule drops
            # (css1 c14-classes-000)
            return nil if part[1].number?
            classes << part[1..]
          elsif part.starts_with?('#')
            return nil if part.size < 2 # bare `#` — invalid selector
            return nil if part[1].number?
            id = part[1..]
          else
            tag = part.downcase
          end
        end
        SimpleSel.new(tag, classes, id, pseudo, pclass, attrs)
      end

      # One `[...]` compound piece: `[attr]`, `[attr=val]`, `[attr~=w]`,
      # `[attr|=p]`, `[attr^=s]`, `[attr$=s]`, `[attr*=s]` — the value
      # may be quoted; a trailing ` i` flag (CSS Selectors 4) matches
      # case-insensitively. Attribute names fold to lowercase (HTML
      # attribute names are case-insensitive), values stay verbatim.
      private def parse_attr_sel(text : String) : AttrSel?
        m = text.strip.match(/\A([-\w]+)\s*(\~=|\|=|\^=|\$=|\*=|=)?\s*(.*?)\s*\z/)
        return nil unless m
        name = m[1].downcase
        op = m[2]? || ""
        val = m[3]? || ""
        ci = false
        if val.match(/\s[iIsS]\z/) && (val =~ /\A["']/)
          ci = val[-1..].downcase == "i"
          val = val[0...-1].rstrip
        end
        if (q = val.match(/\A(["'])(.*)\1\z/))
          val = q[2]
        end
        sym = case op
              when ""    then :presence
              when "="   then :eq
              when "~=" then :word
              when "|=" then :dash
              when "^=" then :prefix
              when "$=" then :suffix
              else            :substr
              end
        AttrSel.new(name, sym, val, ci)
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
        important = [] of {Int32, Int32, Int32, Int32, String}
        @rules.each_with_index do |r, i|
          # the rule cascades at its best matching selector's weight
          # (a selector group is one rule per selector, CSS-wise)
          spec = r.selectors.compact_map { |s|
            rule_matches?(s, node) ? selector_specificity(s) : nil
          }.max?
          next unless spec
          # the !important flag splits the rule's declarations — the
          # important bucket cascades ABOVE every normal declaration
          # (CSS 6.4.4: author important > author normal > the inline
          # style attribute)
          norm, imp = split_importance(r.declarations)
          matched << {spec[0], spec[1], spec[2], i, norm} unless norm.empty?
          important << {spec[0], spec[1], spec[2], i, imp} unless imp.empty?
        end
        matched.sort_by! { |e| {e[0], e[1], e[2], e[3]} }
        important.sort_by! { |e| {e[0], e[1], e[2], e[3]} }
        parts = matched.map(&.[4]).reject(&.empty?)
        if (own = node["style"]?) && !own.strip.empty?
          parts << own.strip
        end
        important.each { |e| parts << e[4] }
        return nil if parts.empty? && inherited("color").nil?
        # CSS error handling (3.1): an invalid declaration drops at
        # parse time — re-parse through the validating splitter so a
        # bad `color` (`'red'`, `#red`) never overrides the earlier
        # valid one in the cascade (colors/colors-007)
        style = resolve_inherit(Html.declarations(parts.join("; "))
          .map { |k, v| "#{k}: #{v}" }.join("; "))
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

      # The rule's declarations split by the !important flag (CSS
      # 6.3): the flag strips off the value, the two halves cascade in
      # separate buckets.
      private def split_importance(decls : String) : {String, String}
        norm = [] of String
        imp = [] of String
        Html.declarations(decls).each do |k, v|
          if v.downcase.gsub(/\s+/, "").ends_with?("!important")
            val = v.sub(/!\s*important\s*\z/i, "").strip
            imp << "#{k}: #{val}"
          else
            norm << "#{k}: #{v}"
          end
        end
        {norm.join("; "), imp.join("; ")}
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

      # The ::first-letter/:first-letter declarations matching the
      # element (CSS 12.2): rules whose selector carries the pseudo on
      # its subject compound, matched by that compound WITHOUT the
      # pseudo (the pseudo styles the block's first letter, the
      # element selector still selects the block). Source order.
      private def first_letter_decls(node : XML::Node) : Array(Hash(String, String))
        first_pseudo_decls(node, "first-letter")
      end

      # The block-scoped ::first-letter state: the block's own pseudo
      # cascade deepens the pending chain (a descendant without own
      # rules passes the ancestor's on — CSS 12.2 applies onto the
      # first formatted line whatever block holds it), the pre-block
      # state returns on exit.
      private def with_first_letter(node : XML::Node, &) : Nil
        saved = @first_letter
        own = first_letter_decls(node)
        @first_letter = own.empty? ? saved
          : (saved || [] of Hash(String, String)) + own
        begin
          yield
        ensure
          @first_letter = saved
        end
      end

      # The ::first-line/:first-line declarations matching the element
      # (CSS 12.1): the shared pseudo cascade, kind "first-line".
      private def first_line_decls(node : XML::Node) : Array(Hash(String, String))
        first_pseudo_decls(node, "first-line")
      end

      # The block-scoped ::first-line state: the block's own pseudo
      # cascade deepens the pending chain (a descendant block without
      # own rules passes the ancestor's on — CSS 12.1's inherited
      # pseudo properties propagate into the first line's inline
      # descendants), the pre-block state returns on exit.
      private def with_first_line(node : XML::Node, &) : Nil
        saved = @first_line
        own = first_line_decls(node)
        @first_line = own.empty? ? saved
          : (saved || [] of Hash(String, String)) + own
        begin
          yield
        ensure
          @first_line = saved
        end
      end

      # The ::before/::after declarations matching the element (CSS
      # 12.1): rules whose subject compound carries the pseudo, matched
      # by that compound WITHOUT it, source order.
      private def pseudo_decls(node : XML::Node, kind : String) : Array(Hash(String, String))
        first_pseudo_decls(node, kind)
      end

      # The shared ::first-letter/::before/::after cascade: the rules
      # whose subject compound carries the pseudo, matched by that
      # compound WITHOUT it. The cascade is specificity order (the
      # best matching selector's weight; source order breaks ties),
      # the !important bucket cascades above EVERY normal declaration
      # (CSS 6.4.4) — `p:after` (0,0,2) beats `div :after` (0,0,2)'s
      # earlier position only via the tie-break.
      private def first_pseudo_decls(node : XML::Node,
                                     kind : String) : Array(Hash(String, String))
        matched = [] of {Int32, Int32, Int32, Int32, Hash(String, String)}
        important = [] of {Int32, Int32, Int32, Int32, Hash(String, String)}
        @rules.each_with_index do |r, i|
          hit = r.selectors.any? do |parts|
            parts.any? { |_, sel| sel.pseudo == kind } &&
              rule_matches?(parts.map { |comb, sel|
                {comb, SimpleSel.new(sel.tag, sel.classes, sel.id)}
              }, node)
          end
          next unless hit
          # the rule cascades at its best matching selector's weight —
          # the subject compound's pseudo stays IN the specificity
          # (the pseudo-element is the styled box)
          spec = r.selectors.compact_map { |s|
            parts = s.map { |comb, sel|
              {comb, SimpleSel.new(sel.tag, sel.classes, sel.id, sel.pseudo,
                sel.pclass, sel.attrs)}
            }
            parts.any? { |_, sel| sel.pseudo == kind } &&
              rule_matches?(parts.map { |comb, sel|
                {comb, SimpleSel.new(sel.tag, sel.classes, sel.id)}
              }, node) ? selector_specificity(parts) : nil
          }.max?
          spec ||= {0, 0, 0}
          norm, imp = split_importance(r.declarations)
          matched << {spec[0], spec[1], spec[2], i,
                      Html.declarations(norm).to_h} unless norm.empty?
          important << {spec[0], spec[1], spec[2], i,
                        Html.declarations(imp).to_h} unless imp.empty?
        end
        matched.sort_by! { |e| {e[0], e[1], e[2], e[3]} }
        important.sort_by! { |e| {e[0], e[1], e[2], e[3]} }
        norms = {} of String => String
        imps = {} of String => String
        matched.each { |e| norms.merge!(e[4]) }
        important.each { |e| imps.merge!(e[4]) }
        out = [] of Hash(String, String)
        {norms, imps}.each do |bucket|
          bucket.each do |k, v|
            h = {} of String => String
            h[k] = v
            out << h
          end
        end
        out
      end

      # A pseudo with a block-ish `display` renders as its own box
      # (CSS 12.1 — the pseudo behaves like a real element inserted
      # inside its associated element); inline spellings ride the
      # element's line box.
      GENERATING_KEYS = {"content", "quotes", "counter-reset",
                         "counter-increment"}
      PSEUDO_BLOCK_DISPLAYS = Set{"block", "table", "flex", "grid",
                                  "list-item", "flow-root"}

      private def pseudo_block_display?(decls_list :
          Array(Hash(String, String))) : Bool
        d = nil : String?
        decls_list.reverse_each { |h| (v = h["display"]?) && (d = v) }
        d.try { |v| PSEUDO_BLOCK_DISPLAYS.includes?(v.strip.downcase) } ||
          false
      end

      # The block pseudo box: the pseudo's own declarations as the
      # div's style, the generated text as its line (the cascade sits
      # on the inherit chain while it renders).
      private def render_pseudo_block(ui : Ui, node : XML::Node,
                                      spec : {String,
                                      Array(Hash(String, String))}) : Nil
        text, decls_list = spec
        style = String.build do |b|
          decls_list.each do |h|
            h.reject { |k, _| GENERATING_KEYS.includes?(k) }
              .each { |k, v| b << "#{k}: #{v}; " }
          end
        end
        merged = {} of String => String
        decls_list.each { |h| merged.merge!(h) }
        ui.div(style: style.empty? ? nil : style) do |d|
          push_decls_raw(merged)
          s0 = RunStyle.new
          if (c = inherited("color"))
            s0 = s0.copy_with(color: Html.color(c) || Html.rgba_color?(c))
          end
          if (fam = inherited("font-family"))
            s0 = s0.copy_with(family: css_family(fam))
          end
          s0 = s0.copy_with(size: computed_font_size(d, s0.family))
          d.add(label_run(text, style_from_decls(d, s0, decls_list),
            d.style.font_size))
          pop_decls_raw
        end
      end

      # The generated-content spec for a pseudo-element: the resolved
      # `content` text plus the pseudo's own declarations (its
      # cascaded style). nil when no rules match or the content
      # computes to none.
      private def pseudo_spec(node : XML::Node,
                              kind : Symbol) : {String, Array(Hash(String, String))}?
        decls = pseudo_decls(node, kind.to_s)
        return nil if decls.empty?
        return nil if decls.any? { |h|
          h["display"]?.try(&.strip.downcase) == "none" }
        # the content resolves FIRST against the pre-pseudo counter
        # state: `content: none` generates no box, and an element
        # generating no box carries NO counter effects (CSS 12/G)
        content = nil : String?
        decls.each do |h|
          if (v = h["content"]?)
            content = resolve_content(v, node, kind)
          end
        end
        return nil if content.nil?
        # a generating box applies its own counter state; the content
        # re-resolves with the updated counters (a ::before counter()
        # sees ITS increment)
        decls.each do |h|
          if (v = h["counter-reset"]?)
            apply_counter_reset(v)
          end
        end
        decls.each do |h|
          if (v = h["counter-increment"]?)
            apply_counter_increment(v)
          end
        end
        decls.each do |h|
          if (v = h["content"]?) &&
             !(h["counter-reset"]? || h["counter-increment"]?).nil?
            content = resolve_content(v, node, kind)
          end
        end
        {content.not_nil!, decls}
      end

      # The CSS `content` value → the generated text: quoted strings
      # (with the CSS escapes), the quote keywords (`quotes` cascade —
      # the depth stack below), `attr(X)`, `counter(name)` /
      # `counters(name, sep)` over the walk's counters. Space-separated
      # tokens concatenate; `none`/`normal` generate nothing.
      private def resolve_content(v : String, node : XML::Node,
                                  kind : Symbol) : String?
        t = v.strip
        return nil if {"none", "normal", ""}.includes?(t.downcase)
        out = String.build do |b|
          content_tokens(t).each do |tok|
            s = tok
            if s.starts_with?('"')
              b << unescape_css_string(s[1...-1])
            elsif s.downcase == "open-quote"
              b << quote_mark(node, true)
            elsif s.downcase == "close-quote"
              b << quote_mark(node, false)
            elsif {"no-open-quote", "no-close-quote"}.includes?(s.downcase)
              # CSS 12.3.1: renders nothing, the depth stands
            elsif s.downcase.starts_with?("attr(") &&
                  (name = s[/attr\(([^)]+)\)/i, 1]?)
              b << node[name.strip]? || ""
            elsif s.downcase.starts_with?("counter(") ||
                  s.downcase.starts_with?("counters(")
              b << counter_text(s, node)
            else
              b << s
            end
          end
        end
        out.empty? ? "" : out
      end

      # The `content` value's space-separated tokens, quoted strings
      # and parenthesized function calls held together (`counters(test,
      # ".", none)` is ONE token — the commas live inside it).
      private def content_tokens(v : String) : Array(String)
        toks = [] of String
        cur : String? = nil
        depth = 0
        in_quote = false
        v.each_char do |ch|
          if depth == 0 && !in_quote && ch.whitespace?
            toks << cur if cur
            cur = nil
            next
          end
          cur = (cur || "") + ch
          if in_quote
            in_quote = false if ch == '"'
          elsif ch == '"'
            in_quote = true
          elsif ch == '('
            depth += 1
          elsif ch == ')'
            depth -= 1
          end
        end
        toks << cur if cur
        toks
      end

      # CSS escape sequences in a quoted string: `\A` newline, hex
      # codepoints (`\201C`), the backslash-off for any other char.
      private def unescape_css_string(s : String) : String
        s.gsub(/\\([0-9a-fA-F]{1,6})[ \t]?/) do
          (hex = $1?.try(&.to_i?(16))) ? hex.chr.to_s : ""
        end.gsub(/\\(.)/m) { $1? ? $1.to_s : "" }
      end

      # The quote mark for open-quote/close-quote (CSS 12.3.1): the
      # `quotes` cascade's value — space-separated pairs; the depth
      # picks the pair, opening deepens, closing pops. No `quotes` or
      # an exhausted depth renders nothing (the `none` computed value).
      private def quote_mark(node : XML::Node, open : Bool) : String
        q = inherited("quotes")
        return "" unless q
        marks = q.strip.scan(/"([^"]*)"|'([^']*)'/).map { |m|
          m[1]? || m[2]? || "" }
        return "" if marks.size < 2
        pairs : Int32 = (marks.size / 2).to_i32
        if open
          i = @quote_depth < pairs ? @quote_depth : pairs
          @quote_depth += 1
          idx = i * 2
          idx < marks.size ? marks[idx] : ""
        else
          d = @quote_depth - 1
          d = 0 if d < 0
          i = d < pairs ? d : pairs - 1
          idx = i * 2 + 1
          idx < marks.size ? marks[idx] : ""
        end
      end

      # counter(name) / counters(name, sep): the walk's counter table
      # (see the reset/increment application in #walk_children).
      private def counter_text(spec : String, node : XML::Node) : String
        name = spec[/\(([^),]+)/, 1]?.try(&.strip) || ""
        # the counter style argument: `none` renders the empty string
        # (CSS 12 — the counter value spells through the style, none
        # generates nothing)
        style = spec[/,(?:\s*)"?([^")]+)"?\)/, 1]?.try(&.strip)
        return "" if style && style.downcase == "none"
        v = @counters[name]? || 0
        v.to_s
      end

      # The first-letter cluster (CSS 12.2): the letter with the
      # punctuation hugging it — leading marks lift into the cluster
      # (the `"«` quotes), trailing marks hang on (`don'`). nil when
      # the text opens no letter (whitespace, pure punctuation).
      private def first_letter_split(text : String) : {String, String}?
        j = text.index(/\S/) || return nil
        i = text.index(/\p{L}|\p{Nd}/, j) || return nil
        e = i + 1
        while e < text.size && (c = text[e]) &&
              !(c.whitespace? || c.letter? || c.number?)
          e += 1
        end
        {text[j...e], text[0...j] + text[e..]}
      end

      # The pseudo's declarations deepened onto the run style (the
      # first letter's ink/size/face — the font properties the
      # corpus styles the drop letter with).
      private def first_letter_style(ui : Ui, s : RunStyle) : RunStyle
        style_from_decls(ui, s, @first_letter || [] of Hash(String, String))
      end

      # A declarations list deepened onto the run style (the font
      # properties the generated content/first-letter corpora style
      # their runs with).
      private def style_from_decls(ui : Ui, s : RunStyle,
                                   decls_list : Array(Hash(String, String))) : RunStyle
        s2 = s
        decls_list.each do |decls|
          decls.each do |k, v|
            case k
            when "color"
              if (c = Html.color(v) || Html.rgba_color?(v))
                s2 = s2.copy_with(color: c)
              end
            when "font-size"
              if (px = font_len_px(v, ui))
                s2 = s2.copy_with(size: px)
              end
            when "font-family"
              s2 = s2.copy_with(family: css_family(v))
            when "font-weight"
              s2 = s2.copy_with(bold: {"bold", "bolder", "600", "700",
                                       "800", "900"}.includes?(v.strip.downcase))
            when "font-style"
              s2 = s2.copy_with(italic: v.strip.downcase == "italic")
            when "text-decoration"
              d = v.strip.downcase
              s2 = s2.copy_with(underline: d.includes?("underline"),
                                strike: d.includes?("line-through"))
            when "line-height"
              # the unitless number rides as-is (the run's factor);
              # px/em/% resolve and divide back by the letter's size
              t = v.strip
              if t =~ /\A[\d.]+\z/
                s2 = s2.copy_with(line_height: t.to_f64?)
              elsif (px = font_len_px(t, ui)) &&
                    (base = s2.size || ui.style.font_size) && base > 0
                s2 = s2.copy_with(line_height: px / base)
              end
            end
          end
        end
        s2
      end

      private def compound_matches?(sel : SimpleSel, node : XML::Node) : Bool
        # a pseudo-element compound never matches in the normal cascade
        # (the ::first-letter styles the letter, not the block —
        # #first_letter_decls strips the pseudo before matching)
        return false if sel.pseudo
        return false unless sel.tag.nil? || sel.tag == "*" ||
                            sel.tag == node.name.downcase
        return false if sel.id && sel.id != node["id"]?
        classes = (node["class"]? || "").split
        return false unless sel.classes.all? { |c| classes.includes?(c) }
        return false unless pclass_matches?(sel.pclass, node)
        sel.attrs.all? { |a| attr_matches?(a, node) }
      end

      # The structural pseudo-classes (`:first-child` etc.) read off
      # the element tree: the parent's ELEMENT children only (text and
      # comments don't count — CSS Selectors).
      private def pclass_matches?(name : String?, node : XML::Node) : Bool
        return true unless name
        parent = node.parent
        return false unless parent
        elems = parent.children.select(&.element?)
        case name
        when "first-child"
          elems.first? == node
        when "last-child"
          elems.last? == node
        when "only-child"
          elems.size == 1 && elems.first? == node
        when "empty"
          node.children.none? do |c|
            c.element? || (c.text? && !c.content.empty?)
          end
        else false
        end
      end

      # One attribute test against the element's attributes (CSS
      # Selectors 3.3): presence, equality, the word/dash/prefix/
      # suffix/substring operators — the case-insensitive flag folds
      # both sides.
      private def attr_matches?(a : AttrSel, node : XML::Node) : Bool
        v = node[a.name]?
        if v.nil?
          node.attributes.each do |x|
            if x.name.downcase == a.name
              v = x.content
              break
            end
          end
        end
        return !v.nil? if a.op == :presence
        return false unless v
        val = a.ci ? a.value.downcase : a.value
        hay = a.ci ? v.downcase : v
        case a.op
        when :eq     then hay == val
        when :word   then hay.split.includes?(val)        # [attr~=w]
        when :dash   then hay == val ||
                          hay.starts_with?("#{val}-")     # [attr|=p]
        when :prefix then !val.empty? && hay.starts_with?(val)
        when :suffix then !val.empty? && hay.ends_with?(val)
        when :substr then !val.empty? && hay.includes?(val)
        else              false
        end
      end

      # The CSS specificity triple (a, b, c): id, class and tag counts
      # summed over the selector's compounds (`*` adds nothing; the
      # attribute tests and pseudo-classes count as classes; a
      # pseudo-ELEMENT counts as an element ON TOP of the compound's
      # tag — `div:first-line` is (0,0,2), CSS Selectors 3.6).
      private def selector_specificity(parts : Array(SelPart)) : {Int32, Int32, Int32}
        a = b = c = 0
        parts.each do |_, sel|
          a += 1 if sel.id
          b += sel.classes.size + sel.attrs.size + (sel.pclass ? 1 : 0)
          c += 1 if sel.tag && sel.tag != "*"
          c += 1 if sel.pseudo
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
          elsif k == "margin-inline" || k == "padding-inline"
            # CSS logical properties (LTR engine): the inline-axis
            # shorthand's slots map to the physical sides — one value
            # both sides, two values start/end (CSS Logical 2.2)
            slots = v.split
            if (s0 = slots[0]?)
              map["#{k.split("-")[0]}-left"] = s0
              map["#{k.split("-")[0]}-right"] = slots[1]? || s0
            end
          elsif k == "margin-inline-start" || k == "padding-inline-start"
            map["#{k.split("-")[0]}-left"] = v
          elsif k == "margin-inline-end" || k == "padding-inline-end"
            map["#{k.split("-")[0]}-right"] = v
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
      # The element's declarations join the walk chain, WITH the owner
      # node tracked: the same element can sit on the chain twice
      # (nested_inline pushes before its padding/margin allocations,
      # the rel-bracket pushes again, the block-in-inline-001 corpus
      # needs the entry through the whole bracket) — readers that
      # must not double-count an element's own declaration
      # (#computed_font_size's font-size steps) dedup by the owner.
      private def push_decls(node : XML::Node) : Nil
        @decl_stack.push(decl_map(node))
        @decl_stack_nodes.push(node)
      end

      private def pop_decls(node : XML::Node) : Nil
        return if @decl_stack_nodes.last? != node
        @decl_stack.pop
        @decl_stack_nodes.pop
      end

      # A non-element entry (the pseudo merge, the embedded-page
      # height): rides the chain without an owner, popped by pair.
      private def push_decls_raw(h : Hash(String, String)) : Nil
        @decl_stack.push(h)
        @decl_stack_nodes.push(nil)
      end

      private def pop_decls_raw : Nil
        @decl_stack.pop
        @decl_stack_nodes.pop
      end

      private def with_decls(node : XML::Node, &) : Nil
        push_decls(node)
        begin
          yield
        ensure
          pop_decls(node)
        end
      end

      # `inherit` keyword substitution: the nearest enclosing declared
      # value on the walk chain (the CSS computed-value chain
      # approximated on declarations). A font-relative inherited
      # length (`border-width: 1em` under a `font-size: 2em` child)
      # resolves to px HERE — the parent's computed value, not the
      # child's re-resolution (CSS 6.2.1: inherit takes the computed
      # value); the decl stack at #css_style time IS the parent chain,
      # so #font_len_px resolves against the parent's font.
      private def resolve_inherit(style : String, ui : Ui? = nil) : String
        ui ||= @walk_ui
        return style if @decl_stack.empty?
        decls = Html.declarations(style)
        return style unless decls.any? { |_, v| v.strip.downcase == "inherit" }
        decls.map do |k, v|
          next {k, v} unless v.strip.downcase == "inherit"
          par = inherited(k) || v
          if ui && (px = font_len_px(par, ui))
            par = "#{px}px" # the parent's computed length (inherit-computed-002)
          end
          # `border: inherit` takes the parent's computed border — its
          # color slot is the parent's COMPUTED `color` (CSS Color 3:
          # currentColor computes to the color value), not the using
          # element's own ink (inherit-computed-001: `em {color: red;
          # border: inherit}` paints the paragraph's black frame)
          if k == "border" && par.split.none? { |t| Html.color(t) }
            ink = inherited("color")
            if ink
              par = "#{par} #{ink.strip}"
            elsif ui
              dc = ui.style.visuals.text_color
              par = "#{par} #{sprintf("#%02x%02x%02x", dc.r, dc.g, dc.b)}"
            end
          end
          {k, par}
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

      # Whether the text node's content ends with a collapsible space
      # run AND an inline element follows on the same line — the one
      # run-edge space the browser keeps rendering (see the CSS Text
      # note in #render_inline). The scan follows the siblings of the
      # text node and, when it is the last child, of each enclosing
      # INLINE ancestor (`<span>x </span><span>x</span>` — the space
      # lives at the span's inner edge, its next content is the
      # sibling span).
      # Whether the inherit chain declares a whitespace-PRESERVING
      # `white-space` value (`pre`/`pre-wrap`/`break-spaces` — CSS
      # Text's phase-1 collapsing skips these).
      private def preserved_whitespace?(ui : Ui) : Bool
        case inherited("white-space").try(&.strip.downcase)
        when "pre", "pre-wrap", "break-spaces" then true
        else false
        end
      end

      private def trailing_space?(node : XML::Node) : Bool
        return false unless node.content =~ /[ \t\r\n\f\v]\z/
        cur = node
        while cur
          sib = cur.next_sibling
          while sib
            if sib.element?
              return false if SKIP_TAGS.includes?(sib.name)
              d = display_of(sib)
              # an `inline-table` is an atomic inline — the line
              # continues through it (the display-007 corpus), unlike
              # the block-level table spellings
              return false if d == "none" || d == "block" ||
                              (TABLE_DISPLAYS.includes?(d) &&
                               d != "inline-table")
              return true
            end
            sib = sib.next_sibling
          end
          # Ascend only through INLINE parents: a block parent's line
          # has ended — the browser trims the run-edge space there.
          # A generating ::after is the exception: the pseudo's box
          # continues the line, the space before it renders
          # (specificity-011: `This test has: ` + `p:after`).
          parent = cur.parent
          return @after_closes_line unless parent &&
                                          parent.element? &&
              (d = display_of(parent)) && d != "block" &&
              !TABLE_DISPLAYS.includes?(d)
          cur = parent
        end
        @after_closes_line
      end

      # Does this inline element render NOTHING? Every text descendant
      # is collapsible whitespace and every element descendant is empty
      # the same way — the dropped `<span> </span>` sibling must not
      # anchor a line-start space (see #leading_space?). Atomic boxes
      # (`inline-block`, floats, replaced content) render a box even
      # with no text — they anchor.
      private def renders_nothing?(node : XML::Node) : Bool
        return false unless node.element?
        return false if display_of(node) != "inline" || floated?(node)
        # only the transparent CONTAINER tags can render nothing — a
        # children-less replaced element (`<img>`) renders its box and
        # anchors the line (the vacuous `all?` below would lie)
        return false unless PHANTOM_INLINE_TAGS.includes?(node.name.downcase)
        node.children.all? do |c|
          next true if skip_node?(c)
          if c.text?
            c.content.gsub(/[ \t\r\n\f\v]/, "").empty?
          elsif c.element?
            renders_nothing?(c)
          else
            false
          end
        end
      end

      # What collapsible space precedes this node on the line box:
      # :none (a line edge, or no whitespace in the source), :ws_node
      # (a whitespace-only text node the walk drops — its collapsed
      # space renders attached to the FOLLOWING run, `</div> <div>` —
      # the display-001 corpus; `<th>Filler</th> <td>text</td>` — the
      # display-018 one), :own (the node's own leading whitespace —
      # `</strong> text`). The suppressed cases: the previous text run
      # already carries its trailing space (the #trailing_space?
      # re-attach — adjacent collapsible spaces merge into one). The
      # line edge trims: the walk ascent stops at a block parent or an
      # atomic inline box (those own their internal line start).
      private def leading_space?(node : XML::Node) : Symbol
        own = node.text? && node.content =~ /^[ \t\r\n\f\v]/
        cur = node
        passed_ws = false
        crossed_float = false
        while cur
          sib = cur.previous_sibling
          while sib
            if sib.element?
              return :none if SKIP_TAGS.includes?(sib.name)
              # a `<br>` between the run and its carrier is a forced
              # line break: the collapsible spaces sit at the START of
              # a line — CSS white-space processing removes them (the
              # `above<br/>␊  below` corpus: "below" opens flush)
              return :none if sib.name.downcase == "br"
              d = display_of(sib)
              return :none if d == "none" || d == "block" ||
                              TABLE_DISPLAYS.includes?(d)
              # an inline sibling that renders NOTHING (a
              # whitespace-only subtree — the dropped
              # `<span> </span>`): its space merges with this run's
              # own collapsible space — keep walking past it (one
              # space total; at a LINE START the merged space trims,
              # CSS white-space processing — the c16-descendant-001
              # corpus: `<li><span> </span> text` opens flush)
              if renders_nothing?(sib)
                passed_ws = true
                sib = sib.previous_sibling
                next
              end
              # a carrier found ABOVE a floated ancestor belongs to the
              # OUTER line — the float's content doesn't inherit it
              # (the float box itself is out of flow; the floats-036
              # corpus: the space between two spans must not shift the
              # floated span's text)
              return :none if crossed_float
              return :ws_node if passed_ws
              return own ? :own : :none
            elsif sib.text?
              c = sib.content
              content = c.gsub(/[ \t\r\n\f\v]/, "")
              if content.empty?
                # a whitespace-only sibling (dropped by the walk): the
                # space carrier — keep walking to what precedes it
                passed_ws = true
              else
                # a text run ending in whitespace already renders its
                # trailing space (the re-attach) — one space total
                return :none if c =~ /[ \t\r\n\f\v]\z/
                return :none if crossed_float
                return :ws_node if passed_ws
                return own ? :own : :none
              end
            end
            sib = sib.previous_sibling
          end
          # Ascend only through INLINE parents: a block parent's line
          # has ended — the browser trims the line-edge space there.
          parent = cur.parent
          return :none unless parent && parent.element? &&
                              (d = display_of(parent)) && d != "block" &&
                              d != "inline-block" &&
                              !TABLE_DISPLAYS.includes?(d)
          crossed_float = true if floated?(parent)
          cur = parent
        end
        :none
      end

      # A CSS spacing length (`word-spacing`: <length> | normal) → px:
      # `normal` is 0, units resolve through #font_len_px (px/pt/pc/
      # cm/mm/in absolute, em/ex font-relative — the element's own
      # computed font-size off the walk chain). nil for junk.
      private def css_spacing_px(v : String, ui : Ui) : Float64?
        s = v.strip.downcase
        return 0.0 if s == "normal"
        font_len_px(s, ui)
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
        @walk_ui = ui
        @float_bands.clear
        @first_letter = nil
        @first_line = nil
        @pseudo_before = nil
        @pseudo_after = nil
        @quote_depth = 0
        @counters.clear
        @z_ctx = [1]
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
        # html/body image) paints just above the app panel fill and
        # beneath EVERYTHING else the document can produce — CSS
        # negative `z-index` boxes interpolate above it (CSS2.1
        # Appendix E step 2, see #z_overlays); the content ambient is
        # DOC_BASE_Z. Restored after, so panel siblings keep the app
        # vocabulary's layering.
        prev_layer = ui.painter.layer
        ui.painter.layer = 1
        canvas_slot = canvas_background_image(ui)
        ui.painter.layer = DOC_BASE_Z
        # The Ui's own layer id must match the paint ambient: an
        # out-of-flow box (`position: absolute/fixed`) derives its paint
        # layer from `Ui#layer`'s z (#placed_box) — the ambient is the
        # content band; CSS `z-index` still maps off it (#z_overlays).
        prev_layer_id = ui.layer
        ui.layer = LayerId.new(Order::Background, Id.from("html_doc"),
          z: DOC_BASE_Z)
        root = body.parent
        root_rect : Rect? = nil
        if root && root.element? && display_of(root) == "none"
          # CSS 9.2.4 `display: none` on the ROOT element: it generates
          # no box, the body (its in-flow content) doesn't render
          # either; the canvas keeps the propagated background
          # (#canvas_fill/#canvas_background_image read the root
          # declarations directly — the root-box-003 corpus:
          # `html {display:none; background:green}` is a green page).
        elsif root && root.element?
          with_decls(root) do
            # The root element's BOX: the CSS root box lays out like
            # any block — position/size/margin/border are the
            # element's own chrome (the WPT abspos-containing-block-
            # initial group hangs on exactly this); the background
            # stays with the canvas propagation (#canvas_box_style
            # strips it — a box painting it again would double-draw
            # over the propagated pattern). The body walk runs inside
            # the root box.
            root_rect = ui.div(style: canvas_box_style(ui, root),
              absorb_child_margin: false) do |rui|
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
        # CSS: the canvas pattern's positioning area is the ROOT
        # element's padding box — for the body propagation too (the
        # body's used values ride to the root "as if specified on the
        # root element", css-backgrounds §2.2: Chrome-measured — the
        # 012a/024/019 corpus hangs on this). `bottom right` on a
        # short page lands at the root box's corner, "the end of the
        # line", not the viewport corner; `fixed` stays
        # viewport-anchored. The root box exists only after the walk —
        # the slot patches here; the provisional viewport-anchored tile
        # drawn at slot time covers the frame's first paint.
        if (slot = canvas_slot) && root_rect &&
           root_rect.is_a?(Rect) && root && root.element?
          rr = root_rect
          inset = border_widths(root, ui)
          area_pos = Vec2.new(rr.min.x + inset[0], rr.min.y + inset[3])
          area_size = Vec2.new(
            rr.width - inset[3] - inset[1],
            rr.height - inset[0] - inset[2])
          ox, oy = slot.ox, slot.oy
          tile_pos = Vec2.new(
            ox ? slot.ex.call(ox)
               : slot.fr.x.clamp(0.0, 1.0) * (area_size.x - slot.tile.x),
            oy ? slot.ex.call(oy)
               : slot.fr.y.clamp(0.0, 1.0) * (area_size.y - slot.tile.y)
          ) + area_pos
          ui.painter.set(slot.index, ImageCmd.new(
            slot.clip, slot.paint_area,
            Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0)),
            slot.texture, Color32.new(255, 255, 255, 255),
            tile: slot.tile, repeat: slot.repeat, tile_pos: tile_pos,
            tile_fixed: slot.tile_fixed))
        end
      end

      # The body's box: the body element lays out like any block too —
      # its declared chrome (`position: absolute` body, borders, the
      # margin spellings) rides the same box vocabulary as the root's.
      private def walk_body(ui : Ui, body : XML::Node) : Nil
        ui.div(style: canvas_box_style(ui, body, ua_margin: true,
          strip_background: body_background_propagates?),
          # CSS parent-first-child margin collapse: the body's own top
          # margin collapses with its first block child's (`<p>`'s UA
          # `1em` — the MAX rides outside, the body border box moves
          # down; the child's leading margin absorbs inside)
          first_margin_top: first_child_margin_top(body, ui,
            ua_em: ui.style.font_size)) do |bui|
          walk_children(bui, body)
        end
      end

      # A nested document viewport (`<object type="text/html"
      # data=…>`, the root-canvas-001 corpus): the embedded document
      # renders INSIDE the object box — its canvas fill covers the
      # box, its root box hosts the body walk, the content clips to
      # the box (the browser's nested browsing context: at most one
      # viewport per canvas, and this is a second canvas). The box's
      # definite height rides the decl chain so the embedded
      # `height: 100%` chain resolves against it (CSS 10.5).
      def show_embedded(ui : Ui, width : Float64, height : Float64) : Nil
        root = body.parent
        return unless root && root.element?
        style = "position: relative; overflow: hidden; " \
                "width: #{px(width)}; height: #{px(height)}"
        if (fill = canvas_fill)
          style += "; background: " + "#%02x%02x%02x" %
            {fill.r, fill.g, fill.b}
        end
        ui.div(style: style) do |oui|
          push_decls_raw({"height" => px(height)} of String => String)
          saved_tight = oui.tight_flow?
          oui.tight_flow = true
          with_decls(root) do
            oui.div(style: canvas_box_style(oui, root),
              absorb_child_margin: false) do |rui|
              with_decls(body) { walk_body(rui, body) }
            end
          end
          oui.tight_flow = saved_tight
          pop_decls_raw
        end
      end

      # The box style of the html/body elements: the element's resolved
      # declarations minus the background group — for the ROOT, which
      # is a propagation source (the root's background paints the
      # canvas, #canvas_fill/#canvas_background_image, a box painting
      # it again would double-draw over the propagated pattern), and
      # for the BODY when its background propagates (`strip_background`
      # — CSS css-backgrounds §2.2: the body's used background values
      # are the initial ones, only the canvas copy paints). `ua_margin`
      # seeds the UA `body {margin: 8px}` default BEFORE the element's
      # own declarations — the author's margin spellings (later in the
      # joined cascade) win over it.
      private def canvas_box_style(ui : Ui, el : XML::Node,
                                   ua_margin : Bool = false,
                                   strip_background : Bool = false) : String?
        parts = [] of String
        parts << "margin: 8px" if ua_margin
        if (st = css_style(el)) && !st.empty?
          root = el == body.parent && el.element?
          kept = Html.declarations(st).reject { |k, _|
            (root || strip_background) &&
              (k == "background" || k.starts_with?("background-")) }
          parts << kept.map { |k, v| "#{k}: #{v}" }.join("; ") unless kept.empty?
        end
        s = parts.reject(&.empty?).join("; ")
        s.empty? ? nil : s
      end

      # The canvas pattern slot: everything the ROOT-sourced scroll
      # patch needs once the root box's rect exists (see the patch in
      # #show — `bottom right` resolves against the root box, the
      # provisional command at slot time was viewport-anchored).
      private record CanvasPattern, index : Int32, texture : UInt64,
        tile : Vec2, repeat : Symbol, tile_fixed : Bool, clip : Rect,
        paint_area : Rect, fr : Vec2, ox : StyleLength?, oy : StyleLength?,
        ex : Proc(StyleLength, Float64)

      # The CSS background propagation, the IMAGE leg (#canvas_fill is
      # the color leg): the root element's background paints the
      # canvas; with `background: transparent` there (no image, no
      # color — CSS css-backgrounds §2.2), the body's does. The
      # pattern covers the whole canvas, under everything — the
      # command is the first push of the document frame. Length
      # positions resolve against the source element's computed
      # font-size (`ex` reads its font); the ACCURATE position lands
      # in the post-walk patch (the source box's padding box is the
      # CSS positioning area — see #show), the slot-time one is a
      # viewport-anchored provisional for the frame's first paint.
      # Returns the patch slot (nil — nothing to patch).
      private def canvas_background_image(ui : Ui) : CanvasPattern?
        root = body.parent
        src : XML::Node? = nil
        if root && root.element?
          decls = {"background", "background-image"}.map { |p|
            css_prop(root, p) || "" }.join(" ")
          src = root if Html.background_url(decls)
        end
        unless src
          return nil unless body_background_propagates?
          decls = {"background", "background-image"}.map { |p|
            css_prop(body, p) || "" }.join(" ")
          src = body if Html.background_url(decls)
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
        tile_pos += propagation_anchor(el, ui, fs, fonts)
        # CSS: the canvas pattern covers the whole viewport — its clip
        # is the screen, not the hosting panel's (the propagated
        # background bleeds over the body's margin frame edge to
        # edge, like a browser's canvas).
        screen_clip = Rect.from_min_size(Pos2.new(0.0, 0.0), area)
        paint_area = Rect.from_min_size(Pos2.new(0.0, 0.0), area)
        tile_fixed = Html.background_fixed?(decls)
        index = ui.painter.add(ImageCmd.new(
          screen_clip, paint_area,
          Rect.from_min_size(Pos2.new(0.0, 0.0), Vec2.new(1.0, 1.0)),
          texture, Color32.new(255, 255, 255, 255),
          tile: tile, repeat: repeat, tile_pos: tile_pos,
          tile_fixed: tile_fixed))
        # The patch after the walk re-anchors to the root element's
        # padding box (the CSS positioning area — for the body
        # propagation too, see the #show patch); `fixed` stays
        # viewport-anchored, final at slot time.
        return nil if tile_fixed
        CanvasPattern.new(index, texture, tile, repeat, tile_fixed,
          screen_clip, paint_area, fr, ox, oy, ex)
      end

      # Whether the BODY's background propagates to the canvas: only
      # when the root spells `background: transparent` — no image AND
      # a transparent (or absent) color (CSS css-backgrounds §2.2).
      # When it does, the body's used background values are the
      # initial ones: the box paints nothing, the canvas carries it
      # (#canvas_fill, #canvas_background_image, and the background
      # strip in #canvas_box_style).
      private def body_background_propagates? : Bool
        root = body.parent
        return false unless root && root.element?
        decls = {"background", "background-color"}.map { |p|
          css_prop(root, p) || "" }.join(" ")
        return false if Html.background_url(decls)
        Html.background_fill(decls).nil?
      end

      # The canvas pattern's PROVISIONAL anchor offset (the patch is
      # the accurate one — see #show): the SOURCE element's own margin
      # box origin (`html {margin: 1in}` pushes the whole canvas
      # pattern down/right — the browser's model, the root box carries
      # the canvas). The BODY's margin does not ride here: a body-
      # propagated pattern anchors to the body's padding box in the
      # patch, and until the body box exists the provisional stays
      # viewport-anchored.
      private def propagation_anchor(el : XML::Node, ui : Ui? = nil,
                                     font_size : Float64? = nil,
                                     fonts : Fonts? = nil) : Vec2
        anchor = Vec2.zero
        cur : XML::Node? = el
        while cur && cur.element? && cur != body
          if (m = css_prop(cur, "margin")) &&
             (b = Html.margin_box(m, ui, font_size, fonts))
            anchor += Vec2.new(b.left, b.top)
          end
          cur = cur.parent
        end
        anchor
      end

      # The element's border widths (top, right, bottom, left) in px:
      # the CSS padding box = the border box minus these — the canvas
      # pattern's positioning area origin/size (see the #show patch).
      private def border_widths(el : XML::Node, ui : Ui) : Tuple(Float64, Float64, Float64, Float64)
        fs = element_font_size(el, ui, ui.fonts)
        fonts = fonts_for_element(el, ui, ui.fonts)
        width = ->(side : String) do
          none = false
          styled = false
          w : Float64? = nil
          if v = css_prop(el, "border-#{side}-width")
            w = Html.border_len(v, ui, fs, fonts)
          end
          if v = css_prop(el, "border-#{side}-style")
            none = {"none", "hidden"}.includes?(v.strip.downcase)
            styled = !none
          end
          if w.nil? && (v = css_prop(el, "border-#{side}"))
            toks = v.split.map(&.downcase)
            w = toks.map { |t| Html.border_len(t, ui, fs, fonts) }.compact.first?
            none ||= toks.includes?("none") || toks.includes?("hidden")
            styled ||= toks.any? { |t|
              {"solid", "dashed", "dotted", "double", "groove", "ridge",
               "inset", "outset"}.includes?(t) }
          end
          if w.nil? && (v = css_prop(el, "border-width"))
            toks = v.split
            idx = {"top" => 0, "right" => 1, "bottom" => 2, "left" => 3}[side]?
            vi = toks.size >= 3 ? (idx || 0) : (idx || 0) & 1
            w = toks[vi]?.try { |t| Html.border_len(t, ui, fs, fonts) }
          end
          if w.nil? && (v = css_prop(el, "border"))
            toks = v.split.map(&.downcase)
            w = toks.map { |t| Html.border_len(t, ui, fs, fonts) }.compact.first?
            none ||= toks.includes?("none") || toks.includes?("hidden")
            styled ||= toks.any? { |t|
              {"solid", "dashed", "dotted", "double", "groove", "ridge",
               "inset", "outset"}.includes?(t) }
          end
          # CSS: the initial border-width is `medium` (3px) — a styled
          # side with no length token (`border: solid blue`) paints 3px
          return 0.0 if none
          w || (styled ? 3.0 : 0.0)
        end
        {width.call("top"), width.call("right"),
         width.call("bottom"), width.call("left")}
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
        elsif s.ends_with?("em") && (n = s.rchop("em").to_f64?)
          # CSS: an `em` font-size resolves against the PARENT's
          # computed size (`td { font: 1em/1 monospace }` → 1em of the
          # td's inherited size — the block-in-inline-007 corpus)
          n * base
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
      # One `counter-reset` value: `name [int]` pairs — the integer
      # resets to, its absence to 0.
      private def apply_counter_reset(v : String) : Nil
        toks = v.split
        i = 0
        while i < toks.size
          name = toks[i]
          inc = toks[i + 1]?.try(&.to_i?)
          @counters[name] = inc || 0
          i += inc.nil? ? 1 : 2
        end
      end

      # One `counter-increment` value: `name [int]` pairs — the
      # integer adds, its absence adds 1.
      private def apply_counter_increment(v : String) : Nil
        toks = v.split
        i = 0
        while i < toks.size
          name = toks[i]
          inc = toks[i + 1]?.try(&.to_i?)
          @counters[name] = (@counters[name]? || 0) + (inc || 1)
          i += inc.nil? ? 1 : 2
        end
      end

      private def walk_children(ui : Ui, node : XML::Node) : Nil
        # CSS 14.2/12: the walk chain's counter state — reset applies
        # at this element, increment adds (before the pseudo content
        # reads the value: a ::before counter sees the increment).
        if (v = css_prop(node, "counter-reset"))
          apply_counter_reset(v)
        end
        if (v = css_prop(node, "counter-increment"))
          apply_counter_increment(v)
        end
        # quotes reset at the element declaring them (the depth lives
        # inside the element's content)
        @quote_depth = 0 if css_prop(node, "quotes")
        # the plain walk items' ink, resolved HERE (the enclosing
        # cascade) — the split's deferred flush renders them inside
        # the split element's decl chain (its strut/line-height must
        # apply), which would otherwise bleed the split element's own
        # color onto this content
        plain = RunStyle.new
        if (c = inherited("color"))
          plain = plain.copy_with(color: Html.color(c))
        end
        run = [] of RunItem
        pb = pseudo_spec(node, :before)
        if pb && pseudo_block_display?(pb[1])
          render_pseudo_block(ui, node, pb)
        else
          @pseudo_before = pb
        end
        node.children.each do |n|
          next if skip_node?(n)
          d = display_of(n)
          next if d == "none"
          # an `inline-table` is an ATOMIC inline (CSS 9.2.4) — it
          # stays in the line's pending run, no line break around it
          # (the display-007 corpus: the inline-table joins the
          # "Filler text" line it sits in)
          if d == "block" ||
             (TABLE_DISPLAYS.includes?(d) && d != "inline-table")
            flush_inline(ui, run)
            render_block(ui, n)
          elsif d == "inline" && block_in_inline?(n)
            # CSS2.1 9.2.1.1: the inline box breaks around its block
            # descendants — the whole-subtree inline render can't
            # happen (the blocks must hit the enclosing block flow).
            # Only a plain inline box splits: an atomic inline
            # (`inline-block`) keeps its internal blocks — it is its
            # own block container, never a break in this flow. The
            # pending run rides along: the split's LEADING fragment
            # joins this line box (the anonymous block 1 — its inline
            # content shares the line with whatever preceded), the
            # TRAILING one returns here for the same reason.
            split_block_in_inline(ui, n, run, plain)
          else
            run << {n, plain} unless inline_phantom?(n)
          end
        end
        pa = pseudo_spec(node, :after)
        if pa && pseudo_block_display?(pa[1])
          flush_inline(ui, run)
          render_pseudo_block(ui, node, pa)
        else
          @pseudo_after = pa
          flush_inline(ui, run)
        end
      end

      # Whether the inline element renders NOTHING (no renderable
      # content in the subtree, no box chrome): the CSS phantom line
      # box — an empty `<span></span>` contributes no line box, so the
      # enclosing block neither inflates nor blocks a margin collapse
      # through it. Only the transparent container tags participate
      # (atomic inlays — `img`, `br`, `input` — always render; a tag
      # with box paint or size keeps its box).
      private def inline_phantom?(node : XML::Node) : Bool
        return false unless node.element?
        return false unless PHANTOM_INLINE_TAGS.includes?(node.name.downcase)
        decls = decl_map(node)
        return false if decls.any? do |k, _|
          k.starts_with?("border") || k.starts_with?("padding") ||
            k.starts_with?("margin") || k.starts_with?("background") ||
            {"width", "height", "position", "float"}.includes?(k)
        end
        node.children.all? do |c|
          next true if skip_node?(c)
          next false if c.text? &&
                        !c.content.gsub(/[ \t\r\n\f\v]/, "").empty?
          inline_phantom?(c)
        end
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
          next true if d == "block" ||
                       (TABLE_DISPLAYS.includes?(d) && d != "inline-table")
          block_in_inline?(c)
        end
      end

      # Whether the inline-level node declares `float: left/right` —
      # the row's hoist predicate (see #render_inline_items).
      private def floated?(node : XML::Node) : Bool
        node.element? && !SKIP_TAGS.includes?(node.name) &&
          display_of(node) != "none" &&
          {"left", "right"}.includes?(
            decl_map(node)["float"]?.try(&.strip.downcase) || "")
      end

      # The hoisted floats of a line box (see #flush_inline): the
      # run's DIRECT floated items and the floated descendants of
      # plain inline boxes (the float hoist is a LINE BOX affair —
      # CSS §9.5 pins the float to the line's far edge whatever span
      # wraps it in the source). Atomic inlines (inline-block, table)
      # are skipped — their floats belong to their own formatting
      # context; subtrees with block descendants ride the split
      # machinery, untouched.
      private def collect_row_floats(items : Array(RunItem),
                                     found : Array(RunItem)) : Nil
        items.each do |n, s|
          next unless n.element? && !SKIP_TAGS.includes?(n.name) &&
                      display_of(n) != "none"
          if floated?(n)
            found << {n, s}
          elsif display_of(n) == "inline" && !block_in_inline?(n)
            collect_row_floats(n.children.map { |c| {c, s} }, found)
          end
        end
      end

      # The block-in-inline walk (CSS2.1 9.2.1.1): the inline element
      # renders as its CONTENT STREAM — runs of consecutive inline
      # children stay in the enclosing block flow (the anonymous
      # block boxes the CSS wraps around them are the empty runs'
      # absence here: an empty run paints nothing, and its margins
      # collapse through exactly like a self-collapsing anonymous
      # block), block children render as the flow's blocks. The
      # fragments at the EDGES (before the first / after the last
      # block child) join the ENCLOSING walk's pending run — the
      # anonymous blocks 1 and N wrap them together with the
      # surrounding inline content on ONE line box, not on fresh
      # lines. The shift split: what renders INSIDE the relative
      # bracket (the block children, the middle fragment flushes,
      # the leading fragment's join flush) takes the offset from the
      # bracket's affine; what renders AFTER it (the trailing items
      # the enclosing walk flushes later) bakes it into the run item
      # (#RunStyle paint_dx/dy).
      private def split_block_in_inline(ui : Ui, node : XML::Node,
                                        parent_run : Array(RunItem),
                                        s : RunStyle) : Nil
        s = html_run_style(ui, node, s)
        paint = inline_split_paint(node)
        # The fragment chrome (CSS 8.6): a bordered split inline keeps
        # its LEFT side on the leading fragment and its RIGHT side on
        # the trailing one (the sides facing the break drop — see
        # #inline_split_chrome). The leading chrome rides only when the
        # flush owns the whole line box (`own`): a shared line (the
        # enclosing content precedes) keeps the chrome-free flush.
        lead_chrome = inline_split_chrome(node, ui, s, true)
        trail_chrome = inline_split_chrome(node, ui, s, false)
        # the `position: relative` offset resolves on the element's own
        # cascade (font-relative `left: 2em` reads the chain WITH the
        # element's declarations); phase 1 below stays OUTSIDE the decl
        # chain — its flush renders the row's plain items (the
        # enclosing walk's content) under the ENCLOSING cascade
        dx = 0.0
        dy = 0.0
        with_decls(node) do
          dx, dy = inline_rel_offsets(ui, node)
        end
        lead_s = s.copy_with(paint_dx: s.paint_dx + dx,
          paint_dy: s.paint_dy + dy)
        # the pending run before the split arrived: when the split
        # owns the whole run (nothing preceded), its background
        # paints behind the leading fragment's join flush too
        own = parent_run.empty?
        kids = node.children.reject { |c| skip_node?(c) }
        i = 0
        # ── phase 1: the leading fragment (everything before the
        # first block descendant) joins the enclosing line box —
        # OUTSIDE the relative bracket below, so the row shares its
        # unshifted content; the offset bakes into the fragment items
        while i < kids.size
          c = kids[i]
          d = display_of(c)
          break if d != "none" &&
                   (d == "block" || TABLE_DISPLAYS.includes?(d) ||
                    d == "inline" && block_in_inline?(c))
          i += 1
          next if d == "none"
          parent_run << {c, lead_s} unless inline_phantom?(c)
        end
        # flush the joined line box (the split's background covers it
        # only when the split owns the whole run) — INSIDE the split
        # element's decl chain: its strut/line-height (`span
        # {line-height: 200px}`) pitches this line box. The plain
        # (enclosing-walk) items carry their resolved color on the
        # item, so the chain's own ink doesn't bleed onto them.
        with_decls(node) do
          flush_inline(ui, parent_run, own ? s : RunStyle.new,
            own ? paint : nil, own ? lead_chrome : nil)
        end
        # ── phase 2: everything after the first block descendant
        # renders inside the relative bracket — the blocks and the
        # middle fragment lines take the offset from the bracket's
        # affine. The split element's decls OWN the bracket (CSS 9.2.1.1
        # anonymous blocks inherit through the inline's chain: a block
        # child inside `span.inline` inherits the SPAN's color/font,
        # not the enclosing block container's — the block-in-inline-001
        # corpus: `div {color: black}` inside `td {color: red}
        # span.inline {color: black}` paints black, not red)
        run = [] of RunItem
        inline_rel_bracket(ui, node) do
          with_decls(node) do
            while i < kids.size
              c = kids[i]
              i += 1
              d = display_of(c)
              next if d == "none"
              if d == "block" || TABLE_DISPLAYS.includes?(d)
                flush_inline(ui, run, s, paint)
                render_block(ui, c)
              elsif d == "inline" && block_in_inline?(c)
                flush_inline(ui, run, s, paint)
                split_block_in_inline(ui, c, run, s)
              else
                run << {c, s} unless inline_phantom?(c)
              end
            end
          end
        end
        # ── the trailing fragment (after the last block) returns to
        # the enclosing run for the same line-join — outside the
        # bracket above, so THIS split's offset stays baked into the
        # items. A fragment background keeps its own line instead
        # (the paint wrapper can't cross into the enclosing run).
        if paint.nil? && trail_chrome.nil?
          # the deferred fragment's items carry the split element's
          # line-height (the enclosing flush renders them outside this
          # decl chain — the strut wouldn't see `line-height: 200px`):
          # each label's own galley row takes the height, keeping the
          # fragment's line box tall without a row-level strut
          lh : NamedTuple(value: Float64, unitless: Bool)? = nil
          with_decls(node) { lh = declared_line_height(ui) }
          m = lh && (lh[:unitless] ? lh[:value]
                                    : lh[:value] / ui.style.font_size)
          run.each do |n, is|
            baked = m ? is.copy_with(
              paint_dx: is.paint_dx + dx, paint_dy: is.paint_dy + dy,
              line_height: is.line_height || m) : is.copy_with(
              paint_dx: is.paint_dx + dx, paint_dy: is.paint_dy + dy)
            parent_run << {n, baked}
          end
        else
          with_decls(node) { flush_inline(ui, run, s, paint, trail_chrome) }
        end
      end

      # The `position: relative` paint offset of the split element
      # (the #inline_rel_bracket math): {left - right, top - bottom}.
      # Zero when the element isn't relative. The font-relative lengths
      # resolve on the walk chain's computed font (#font_len_px — the
      # inherited `font: 20px/1` sizes `left: 2em`), the absolute and
      # %-spellings fall back to #resolve_px.
      private def inline_rel_offsets(ui : Ui, node : XML::Node) : {Float64, Float64}
        d = decl_map(node)
        pos = d["position"]?.try(&.strip.downcase)
        return {0.0, 0.0} unless pos == "relative"
        dx = (font_len_px(d["left"]? || "", ui) ||
              resolve_px(d["left"]? || "", ui, :x) || 0.0) -
             (font_len_px(d["right"]? || "", ui) ||
              resolve_px(d["right"]? || "", ui, :x) || 0.0)
        dy = (font_len_px(d["top"]? || "", ui) ||
              resolve_px(d["top"]? || "", ui, :y) || 0.0) -
             (font_len_px(d["bottom"]? || "", ui) ||
              resolve_px(d["bottom"]? || "", ui, :y) || 0.0)
        {dx, dy}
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

      private def flush_inline(ui : Ui, run : Array(RunItem),
                               s : RunStyle = RunStyle.new,
                               paint : String? = nil,
                               chrome : FragPaint? = nil) : Nil
        return if run.empty? && @pseudo_before.nil? && @pseudo_after.nil?
        # The run renders ONCE: clear as we take it — walk_children's
        # final flush would otherwise re-render the whole run after the
        # interrupting block, at the new cursor (the anonymous-block
        # case: "text <div>" painted its inline part twice).
        items = run.dup
        run.clear
        # CSS 12.1 ::first-line: the block's FIRST line box deepens its
        # inline runs with the pseudo's cascade — consumed HERE (a
        # wrapped second line and the later flushes of the same block
        # render plain). The background decls ride the row wrapper (the
        # line box paints full-width, like the browser's first-line
        # background).
        first_line = @first_line
        @first_line = nil
        # the ::first-line background fill (nil = the line carries no
        # pseudo background)
        fl_fill : Color32? = nil
        if first_line
          items = items.map { |(n, is)| {n, style_from_decls(ui, is, first_line)} }
          bg = [] of String
          first_line.each do |h|
            h.each do |k, v|
              bg << "#{k}: #{v}" if {"background", "background-color",
                                     "background-image"}.includes?(k)
            end
          end
          # the fill color rides a dedicated branch below (the bar
          # hugs the line's content, not the containing block width)
          fl_fill = Html.widget_style(bg.join("; ")).background if !bg.empty?
        end
        # A fresh line box: no glue carries across rows (CSS — a soft
        # wrap opportunity resets at the break; the next run starts its
        # own line boundary bookkeeping).
        @inline_glue = false
        # CSS `text-indent` (16.1): the block container's FIRST line
        # box opens with the indent — this is that first flush. The
        # slot is consumed here, so wrapped lines and later runs of
        # the same block stay flush-left; the value reads off the walk
        # chain (the block's own declaration over the inherited one —
        # CSS inheritance) with the block's font resolving em/ex.
        # The indent allocates INSIDE the line box's row Ui below —
        # the row cursor starts at its own origin, an allocation on
        # the outer block Ui would land behind it.
        text_indent = if @text_indent_node &&
                           (v = inherited("text-indent"))
          font_len_px(v, ui)
        end
        @text_indent_node = nil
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
        # CSS §9.5: the line box's height for the float-clear overlap
        # window — the strut ALONE lies for a `line-height: 0` block
        # carrying tall replaced content (the c414-flt-fit corpus: the
        # 100px img's line must clear the 100px float bands). The
        # pending run's replaced items contribute their natural height.
        line_est = strut || 0.0
        line_w = 0.0
        items.each do |(n, _)|
          next unless n.element? && n.name.downcase == "img"
          src = n["src"]?
          path = src ? resolve_src(src) : nil
          next unless path && (isz = ui.ctx.image_size(path))
          base = line_est || 0.0
          line_est = base > isz.y ? base : isz.y
          line_w = {line_w, isz.x}.max
        end
        # CSS 10.8.1: the line-box union and the baseline slot — the
        # pre-pass classifies the run's inline boxes and votes the
        # baseline union. A SINGLE-line run bakes per-item paint_dy and
        # seeds the row band with the union height; a run that WRAPS
        # takes the two-pass per-line path (pass 1 after #emit_row is
        # built, pass 2 = the real row below — the line unions ride the
        # #pending_line_bumps advance).
        st = line_strut_terms(ui, strut)
        recs = classify_line_items(ui, items, strut, st)
        # the two-pass per-line union is staged behind this flag: its
        # line structure matches the browser only once a run-edge
        # trailing space is trimmed BEFORE the row wrap decision (the
        # attached space widens the first label past the line, the
        # galley folds it internally and the whole wrap structure
        # shifts — the c44 corpus). Until that trim lands the
        # wrapped runs keep the legacy geometry: net-positive single
        # line boxes, no c414-flt-fit regressions.
        wrapped = !ENV["EGUI_LINE_WRAPPED"]?.nil? &&
                  !recs.empty? && line_wraps?(ui, recs)
        if wrapped
          union_h = 0.0 # per-line unions ride the bumps
        else
          items, union_h = bake_line_vertical(ui, items, recs, st, strut)
        end
        # A leading flow margin reserved before the run (the mixed-
        # content `p` frame) is pending on THIS Ui while its content
        # lays out on the row's child Ui — flush it as direct space,
        # or the paragraph's top margin silently vanishes.
        ui.flush_flow_gap
        # CSS paint order (Appendix E): inline content paints ABOVE
        # the floats band regardless of tree order — the run's
        # commands ride two layers above the ambient paint layer
        # (blocks DOC_BASE, floats DOC_BASE+1, inline DOC_BASE+2).
        prev_layer = ui.painter.layer
        ui.painter.layer = prev_layer + 2
        # the generated-content runs (the ::before text opens the
        # line box, the ::after text closes it — the same line box
        # the element's own content shares)
        pb = @pseudo_before
        @pseudo_before = nil
        pa = @pseudo_after
        @pseudo_after = nil
        # the ::after box continues the line: the last run's trailing
        # space renders before it (see #trailing_space?)
        @after_closes_line = !pa.nil?
        # The hoisted floats of THIS line box (the whole run tree —
        # nested inline spans included): they paint in a front pass so
        # the line's content lays out beside them (see
        # #render_inline_items on the browser model).
        row_floats = [] of RunItem
        collect_row_floats(items, row_floats)
        emit_row = ->(row : Ui) do
          row.seed_row_height(union_h) if union_h > 0
          row.allocate_space(Vec2.new(text_indent || 0.0, 0.0))
          if row_floats.any?
            @row_float_phase = :floats
            row_floats.each { |(n, fs)| render_inline(row, n, fs) }
            @row_float_phase = :content
          end
          emit_pseudo(row, pb, s) if pb
          render_inline_items(row, @bidi_override ? items.reverse : items,
            @bidi_override)
          emit_pseudo(row, pa, s) if pa
          @row_float_phase = :normal
        end
        # CSS `text-align: right/center`: the line box's content
        # shifts within the line box (CSS 16.2). Immediate-mode rows
        # place items left-to-right without knowing the line width,
        # so the shift goes TWO-PASS (the Flex measure-pass pattern,
        # `Context#measure` — paint discarded, interaction dead): pass
        # 1 lays the row out blind at its natural origin and measures
        # the content extent; pass 2 re-lays it with the origin moved
        # by the free slack. Only a SINGLE-LINE row shifts (per-line
        # alignment of a wrapped row needs the per-line machinery —
        # the whole-block shift would stack the lines wrongly); wider
        # rows keep the flush-left layout.
        align = inherited("text-align").try(&.strip.downcase)
        # CSS 16.2: the initial text-align acts as `start` — the RIGHT
        # edge in an rtl block (no explicit text-align; `direction:
        # rtl`, the direction-002 corpus). An explicit value —
        # `text-align: left` in an rtl block included — always wins.
        if align.nil? && inherited("direction").try(&.strip.downcase) == "rtl"
          align = "right"
        end
        if align == "right" || align == "center"
          # document state the measure pass would dirty — float bands,
          # the settle memo, counters (a float inside the row appends
          # a band, walk_children counters increment): restore after,
          # the real pass re-applies everything.
          bands0 = @float_bands.dup
          painted0 = @float_painted.dup
          counters0 = @counters.dup
          cur0 = ui.cursor
          min0 = ui.min_rect
          row_h0 = ui.row_h
          flow0 = ui.flow_started
          shift = 0.0
          ui.ctx.measure do
            mrow = ui.child_ui(Rect.new(
              Pos2.new(ui.max_rect.min.x,
                ui.cursor.y + ui.row_h + ui.flow_spacing.y),
              Pos2.new(ui.max_rect.right, ui.max_rect.bottom)),
              layout: Layout.left_to_right)
            mrow.wrap_x = true
            mrow.tight_flow = true
            emit_row.call(mrow)
            # single line ⇔ the row cursor never dropped (a wrap moves
            # cursor.y down); the content extent is the pen past the
            # row's left edge (the indent included — CSS 16.1: the
            # first line's indent is part of the line's content).
            if mrow.cursor.y == mrow.max_rect.min.y
              slack = mrow.max_rect.width -
                      (mrow.cursor.x - mrow.max_rect.left)
              shift = align == "center" ? slack / 2.0 : slack
              shift = 0.0 if shift < 0.0
            end
          end
          ui.cursor = cur0
          ui.min_rect = min0
          ui.row_h = row_h0
          ui.flow_started = flow0
          @float_bands = bands0
          @float_painted = painted0
          @counters = counters0
          ui.horizontal(wrap: true, seed: 0.0, tight: true) do |row|
            row.cursor = Pos2.new(row.cursor.x + shift, row.cursor.y) if shift > 0.0
            emit_row.call(row)
          end
        elsif fl_fill
          # CSS 12.1 ::first-line: the background bar hugs the line's
          # inline content (the pseudo's inline box — the
          # c25-pseudo-elmnt corpus), not the containing block's
          # width. A blind measure pass sizes the content extent (the
          # text-align pattern), the real pass paints the fill BEHIND
          # the row's commands — the slot was added first and rides one
          # layer below the inline content.
          bands0 = @float_bands.dup
          painted0 = @float_painted.dup
          counters0 = @counters.dup
          cur0 = ui.cursor
          min0 = ui.min_rect
          row_h0 = ui.row_h
          flow0 = ui.flow_started
          origin = Pos2.new(ui.max_rect.min.x,
            ui.cursor.y + ui.row_h + ui.flow_spacing.y)
          extent = 0.0
          band = 0.0
          ui.ctx.measure do
            mrow = ui.child_ui(Rect.new(origin,
              Pos2.new(ui.max_rect.right, ui.max_rect.bottom)),
              layout: Layout.left_to_right)
            mrow.wrap_x = true
            mrow.tight_flow = true
            emit_row.call(mrow)
            extent = mrow.min_rect.width
            band = mrow.min_rect.height
          end
          ui.cursor = cur0
          ui.min_rect = min0
          ui.row_h = row_h0
          ui.flow_started = flow0
          @float_bands = bands0
          @float_painted = painted0
          @counters = counters0
          painter = ui.painter
          fill_slot = painter.add_noop
          ui.horizontal(wrap: true, seed: 0.0, tight: true) do |row|
            emit_row.call(row)
          end
          if extent > 0 && band > 0
            painter.layer = prev_layer + 1
            painter.set(fill_slot, RectCmd.new(painter.clip,
              Rect.new(origin, Pos2.new(origin.x + extent, origin.y + band)),
              0.0, fl_fill, nil, 0.0))
            painter.layer = prev_layer
          end
        elsif paint || chrome
          # The broken inline's per-segment paint: the background
          # style behind this fragment's rows (see #inline_split_paint)
          # and — on a bordered split (#inline_split_chrome) — the
          # fragment's chrome strips around the fill box (CSS 8.6: the
          # sides facing the break drop, the outer sides survive; the
          # strips paint OUTSIDE the box's rect, the css margin band
          # carried them, like the boxed-inline path of #nested_inline)
          style = chrome ? chrome.style : paint
          if chrome
            # The fragment box HUGS its content (the strips wrap the
            # content, not the containing block's width — a bordered
            # broken inline is not a full-width block). The extent is
            # unknowable before layout, so a blind measure pass (the
            # text-align pattern) sizes the box and the real pass
            # renders under the measured width. The state the pass
            # would dirty (float bands, counters, the flow cursor)
            # restores after — the real pass re-applies everything.
            bands0 = @float_bands.dup
            painted0 = @float_painted.dup
            counters0 = @counters.dup
            cur0 = ui.cursor
            min0 = ui.min_rect
            row_h0 = ui.row_h
            flow0 = ui.flow_started
            extent = 0.0
            ui.ctx.measure do
              mrow = ui.child_ui(Rect.new(
                Pos2.new(ui.max_rect.min.x,
                  ui.cursor.y + ui.row_h + ui.flow_spacing.y),
                Pos2.new(ui.max_rect.right, ui.max_rect.bottom)),
                layout: Layout.left_to_right)
              mrow.wrap_x = true
              mrow.tight_flow = true
              emit_row.call(mrow)
              extent = mrow.min_rect.width
            end
            ui.cursor = cur0
            ui.min_rect = min0
            ui.row_h = row_h0
            ui.flow_started = flow0
            @float_bands = bands0
            @float_painted = painted0
            @counters = counters0
            style = append_decl(style, "width", "#{extent}px") if extent > 0
          end
          painter = ui.painter
          top_slot = painter.add_noop
          bottom_slot = painter.add_noop
          left_slot = painter.add_noop
          right_slot = painter.add_noop
          r = ui.div(style: style) do |w|
            w.horizontal(wrap: true, seed: 0.0, tight: true) do |row|
              emit_row.call(row)
            end
          end
          if chrome && (rr = r)
            painter.set(top_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(rr.min.x - chrome.bl, rr.min.y - chrome.bt),
                Pos2.new(rr.max.x + chrome.br, rr.min.y)),
              0.0, chrome.btc, nil, 0.0)) if chrome.bt > 0
            painter.set(bottom_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(rr.min.x, rr.max.y),
                Pos2.new(rr.max.x + chrome.br, rr.max.y + chrome.bb)),
              0.0, chrome.bbc, nil, 0.0)) if chrome.bb > 0
            painter.set(left_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(rr.min.x - chrome.bl, rr.min.y),
                Pos2.new(rr.min.x, rr.max.y + chrome.bb)),
              0.0, chrome.blc, nil, 0.0)) if chrome.bl > 0
            painter.set(right_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(rr.max.x, rr.min.y),
                Pos2.new(rr.max.x + chrome.br, rr.max.y + chrome.bb)),
              0.0, chrome.brc, nil, 0.0)) if chrome.br > 0
          end
        else
          # the wrapped run's pass 1: the row layout re-runs in a
          # measure bracket with the per-item recording on — the line
          # unions and paint shifts plan off it, pass 2 (the real row
          # below) bakes them and bumps each line's band to its union
          run_wrapped_line_pass(ui, items, recs, st, strut, emit_row) if wrapped
          ui.horizontal(wrap: true, seed: 0.0, tight: true) do |row|
            place_line_beside_floats(ui, row, line_est, line_w)
            emit_row.call(row)
          end
          @pending_line_bumps = nil
        end
        @after_closes_line = false
        ui.painter.layer = prev_layer
      end

      # ── CSS 10.8.1: the line-box union, the baseline slot and the
      # vertical-align anchors (the flush's pre-pass) ──────────────
      #
      # The line box is the UNION of its inline boxes' extents; every
      # baseline-aligned box shares ONE baseline (the strut's); the
      # rest pins per `vertical-align`. Immediate-mode rows can't know
      # any of that while placing items, so the pass runs up front:
      # measure each item's box, vote the baseline union, then bake a
      # per-item paint_dy (the #render_inline_items transform) so the
      # PAINT lands on the CSS slots. The row band still centers every
      # allocation — but against the UNION height (the return value
      # pre-seeds row_h), which also makes the row advance by the
      # union height: `min_rect.bottom` reads row_h, so a line whose
      # boxes hang ABOVE the slot (a `vertical-align: text-bottom`
      # img taller than the strut) advances by the full union, the
      # hang repainting over the previous line — the CSS stacking.
      #
      # The strut decomposes by its line-height box: a DECLARED
      # `line-height` pitches the css box ((pitch − em)/2 leading
      # each side); an undeclared one contests with the em box only
      # (the Chrome `normal` strut — asc above the baseline, desc
      # below), while the ink keeps the galley's own 1.3 leading (the
      # engine's default line pitch — a strut-only line must keep its
      # glyphs EXACTLY where they are today, so the css slot and the
      # galley leading deliberately disagree there and cancel: the
      # slot arithmetic returns 0 dy for every strut-only line).
      #
      # The paint shift is exact for single-row runs; a label that
      # wraps internally is its own line stack (its galley spans
      # several rows) and is approximated by its first-row metrics.
      # The strut's line-box terms for the flush's walk cascade: the
      # vote ascent/descent, the css/galley leading pair and the anchor
      # set (`text-top` aligns to THIS em box, `middle` to half ITS
      # x-height). A DECLARED line-height pitches the css box at the
      # declared pitch ((pitch − em)/2 leading each side); an
      # undeclared one decomposes by the GALLEY box — the engine's 1.3
      # pitch is the engine's `normal`, so the slot arithmetic folds
      # into an identity: every strut-only line is an exact no-op (the
      # ink keeps the galley position it has today).
      private def line_strut_terms(ui : Ui, strut : Float64?)
        size = computed_font_size(ui, nil)
        fam = inherited("font-family").try { |f| css_family(f) }
        fw = inherited("font-weight").try(&.strip.downcase) || ""
        fs = inherited("font-style").try(&.strip.downcase) || ""
        fonts = ui.ctx.fonts_for(fam, RUN_BOLD_WEIGHTS.includes?(fw),
          {"italic", "oblique"}.includes?(fs))
        asc, desc = fonts.metrics_at(size)
        gal_h = strut || size * 1.3
        gal_lead = (gal_h - asc + desc) / 2.0
        vote_a, vote_d, css_lead = if strut
          lead = (strut - asc + desc) / 2.0
          {lead + asc, strut - lead - asc, lead}
        else
          va_ = (gal_h + asc + desc) / 2.0
          {va_, gal_h - va_, gal_lead}
        end
        {size: size, fam: fam, fonts: fonts, asc: asc, desc: desc,
         gal_h: gal_h, gal_lead: gal_lead, vote_a: vote_a,
         vote_d: vote_d, css_lead: css_lead}
      end

      # The run items' line-box records, INDEX-ALIGNED with `items`:
      # kind (:text/:boxed/:replaced/:pinned/:skip), the galley height
      # (band pitch), the baseline vote ascent (nil = doesn't vote),
      # the vote's descent, the vertical-align value and the
      # ink/galley leading pair for the slot mapping. Non-participants
      # (floats, br, out-of-flow, atomic inlays, whitespace) ride as
      # :skip — they allocate but never vote or shift.
      private def classify_line_items(ui : Ui, items : Array(RunItem),
                                      strut : Float64?, st)
        recs = [] of {RunItem, Symbol, Float64, Float64?, Float64,
                      String?, Float64, Float64, Float64, Float64}
        items.each do |(n, is)|
          pair = {n, is}
          if skip_node?(n)
            recs << {pair, :skip, 0.0, nil, 0.0, nil, 0.0, 0.0, 0.0, 0.0}
            next
          end
          if n.text? || n.type.cdata_section_node?
            if n.text? && n.content.gsub(/[ \t\r\n\f\v]/, "").empty? &&
               !preserved_whitespace?(ui)
              recs << {pair, :skip, 0.0, nil, 0.0, nil, 0.0, 0.0, 0.0, 0.0}
              next
            end
            recs << { {n, is}, :text, st[:gal_h], st[:vote_a],
                     st[:vote_d], nil, st[:css_lead], st[:gal_lead],
                     st[:gal_h], 0.0 }
            next
          end
          d = display_of(n)
          if d == "none" || floated?(n) ||
             {"absolute", "fixed"}.includes?(
               css_prop(n, "position").try(&.strip.downcase)) ||
             n.name.downcase == "br"
            # display:none / a float / an out-of-flow box (the line
            # loses the slot) / a line break — no vote, no extent
            recs << {pair, :skip, 0.0, nil, 0.0, nil, 0.0, 0.0, 0.0, 0.0}
            next
          end
          if n.name.downcase == "img"
            # the STAGED replaced line model works in MARGIN boxes (CSS
            # 10.8.1: vertical-align anchors the margin edges — the union
            # votes the margin box, the paint targets the border box
            # inside it). The legacy single-line union keeps the css box:
            # its arithmetic was tuned on it (bb = h, mt = 0 collapse the
            # paint math to the legacy form).
            staged = !ENV["EGUI_LINE_WRAPPED"]?.nil?
            mb_h, bb_h, mt = line_img_boxes(ui, n)
            h = staged ? mb_h : line_img_height(ui, n)
            bb = staged ? bb_h : h
            mtop = staged ? mt : 0.0
            va = decl_map(n)["vertical-align"]?.try(&.strip.downcase)
            if va == "top" || va == "bottom"
              # the band-edge pins ride the allocation (#cross_align —
              # top = the union's top edge, bottom = its bottom edge)
              recs << { {n, is}, :pinned, h, nil, 0.0, va, 0.0, 0.0,
                bb, mtop }
            else
              recs << { {n, is}, :replaced, h, h, 0.0, va, 0.0, 0.0,
                bb, mtop }
            end
            next
          end
          if d == "inline-block" || d == "inline-table" ||
             TABLE_DISPLAYS.includes?(d)
            # atomic inlays: their own box vocabulary, untouched
            recs << {pair, :skip, 0.0, nil, 0.0, nil, 0.0, 0.0, 0.0, 0.0}
            next
          end
          # a span-like inline: its own cascade deepens the strut's —
          # resolved UNDER the node's decls (the draw path: the em
          # font-size reads the element's own chain, `.b > span
          # {font-size: 3.75em}` = 60px, not the walk 16px)
          s2 = html_run_style(ui, n, is)
          size = 0.0
          fam : String? = nil
          asc = 0.0
          desc = 0.0
          gal_mult = 1.3
          pitch : Float64? = nil
          with_decls(n) do
            size = s2.size || computed_font_size(ui, s2.family)
            fam = s2.family || st[:fam]
            asc, desc = ui.ctx.fonts_for(fam, s2.bold || false,
              s2.italic || false).metrics_at(size)
            gal_mult = s2.line_height || strut_line_mult(ui, n)
            pitch = strut_item_pitch(ui, n, size)
          end
          em = asc - desc
          gal_h = size * gal_mult
          gal_lead = (gal_h - em) / 2.0
          css_lead = pitch.try { |p| (p - em) / 2.0 } || gal_lead
          vote_a = pitch ? css_lead.not_nil! + asc
                         : (gal_h + asc + desc) / 2.0
          vote_d = pitch ? pitch - vote_a : gal_h - vote_a
          boxed = inline_box_paint?(n) && !inline_box_splits?(n)
          va = decl_map(n)["vertical-align"]?.try(&.strip.downcase)
          recs << { {n, is}, boxed ? :boxed : :text, gal_h, vote_a,
            vote_d, va, css_lead || 0.0, gal_lead, gal_h, 0.0 }
        end
        recs
      end

      # The line's baseline union and height off its records: strut +
      # baseline-aligned votes; the vertical-align-relative boxes don't
      # vote for the baseline — but their extents still shape the
      # union, so their offsets from the baseline join the same max.
      # The STRAT's own desc never extends the band (the line pitch
      # stays the tallest allocation / the declared pitch).
      private def line_union_of(ui : Ui, recs, st, strut : Float64?,
                                from : Int32, to : Int32)
        s_asc, s_desc = st[:asc], st[:desc]
        textish = false
        b_offset = 0.0
        b_bottom = 0.0
        pitch = strut || 0.0
        # the strut's own vote (the undeclared text's css box = the
        # galley-pitch artifact — vote/vote_d equal the strut terms) and
        # the tallest baseline-aligned replaced margin box: the strut
        # YIELDS the B contest to it. A browser's default-font strut
        # (Times: asc 0.891em + half-lead ≈ 0.91em) sits below a 15px
        # img, so va:top pins ON the img's top edge (the c43 corpus);
        # the engine's Noto-primary strut (asc 1.069em, galley pitch
        # 1.3em ⇒ vote 1.04em) would push the line top above the
        # replaced box. The replaced margin box is exact geometry, the
        # strut's box an engine default — the baseline defers to it.
        strut_vote = 0.0
        r_base = 0.0
        (from..to).each do |i|
          _, kind, h, vote, vote_d, va, _, _, _, _ = recs[i]
          next if kind == :skip || kind == :pinned
          case kind
          when :text, :boxed
            textish = true
            if vote == st[:vote_a] && vote_d == st[:vote_d]
              strut_vote = {strut_vote, vote.not_nil!}.max
            else
              b_offset = {b_offset, vote.not_nil!}.max
            end
            b_bottom = {b_bottom, vote_d}.max
            pitch = {pitch, h}.max
          when :replaced
            pitch = {pitch, h}.max
            case va
            when nil, "baseline"
              b_offset = {b_offset, h}.max # bottom margin edge on B
              r_base = {r_base, h}.max
            when "text-top"
              b_offset = {b_offset, s_asc}.max
              b_bottom = {b_bottom, h - s_asc}.max
            when "text-bottom"
              b_offset = {b_offset, h + s_desc}.max
              b_bottom = {b_bottom, -s_desc}.max
            when "middle"
              xh = st[:fonts].x_height_at(st[:size])
              b_offset = {b_offset, h / 2.0 + xh / 2.0}.max
              b_bottom = {b_bottom, h / 2.0 - xh / 2.0}.max
            else
              # <length> raises above the baseline, <percentage> of the
              # strut's line box (the element's inherited line-height)
              len = strut_va_length(ui, va, strut, st[:gal_h])
              b_offset = {b_offset, h + len}.max
              b_bottom = {b_bottom, -len}.max
            end
          end
        end
        strut_vote = r_base if r_base > 0.0 && strut_vote > r_base
        b_offset = {b_offset, strut_vote}.max
        b_offset = st[:vote_a] if textish && b_offset == 0.0
        union = {pitch, b_offset + b_bottom}.max
        {b_offset, b_bottom, union, textish}
      end

      # The single-line bake: per-item paint_dy off the line's union
      # and baseline slot; the row band pre-seeds the union (the row
      # advances by it — min_rect.bottom reads row_h).
      private def bake_line_vertical(ui : Ui, items : Array(RunItem),
                                     recs, st, strut : Float64?) : {Array(RunItem), Float64}
        return {items, strut || 0.0} if recs.empty?
        b_offset, _, union_h, _ = line_union_of(ui, recs, st, strut, 0,
          recs.size - 1)
        if ENV["EGUI_DEBUG_LINE"]?
          STDERR.puts "LINE single items=#{recs.size} " \
            "b_off=#{b_offset.round(2)} union=#{union_h.round(2)} " \
            "strut=#{strut.inspect} strut_va=#{st[:vote_a].round(2)} " \
            "sasc=#{st[:asc].round(2)} sdesc=#{st[:desc].round(2)}"
        end

        # bake the paint shifts
        out = items.map_with_index do |pair, i|
          _, kind, h, vote, _, va, ink_lead, gal_lead, bb_h, mt = recs[i]
          dy = 0.0
          case kind
          when :text, :boxed
            slot_css = b_offset - vote.not_nil!
            slot_eng = slot_css + ink_lead - gal_lead
            if kind == :boxed
              # the box hug sits at the cursor (top-aligned); its css
              # slot rides the baseline union, `top` pins to the union's
              # top edge (the c43 corpus: the va:top span == the img)
              dy = va == "top" ? 0.0 : slot_css
            else
              dy = slot_eng - (union_h - h) / 2.0
            end
          when :replaced
            target = case va
                     when "text-top"    then b_offset - st[:asc]
                     when "text-bottom" then b_offset - st[:desc] - h
                     when "middle"
                       b_offset - st[:fonts].x_height_at(st[:size]) / 2.0 - h / 2.0
                     else
                      len = strut_va_length(ui, va, strut, st[:gal_h])
                      b_offset - len - h
                     end
            # the paint box is the border box inside the margin box: the
            # target names the margin box top, the margin-top insets the
            # border box, and the row centered the BORDER-box allocation
            dy = target + mt - (union_h - bb_h) / 2.0
          end
          if ENV["EGUI_DEBUG_LINE"]?
            STDERR.puts "  item#{i} kind=#{kind} h=#{h.round(2)} " \
              "va=#{va.inspect} dy=#{dy.round(3)} " \
              "node=#{pair[0].name}/#{pair[0].text? ? pair[0].content[0, 12].inspect : "-"}"
          end
          next pair if dy == 0.0
          {pair[0], pair[1].copy_with(paint_dy: pair[1].paint_dy + dy)}
        end
        {out, union_h}
      end

      # The WRAPPED run's two-pass per-line union: pass 1 re-runs the
      # row in a measure bracket with #line_measure_rec on (every item
      # logs its visual-line origin and the band before/after itself),
      # then each visual line votes its own union and bakes its items'
      # paint shifts; pass 2 (the caller's real row) bumps the band to
      # the line's union at the line's last item (#pending_line_bumps)
      # — the wrap advances by the union height, the CSS line stacking
      # (a `text-bottom` img hanging above the slot repaints over the
      # previous line's area, the c44 corpus).
      private def run_wrapped_line_pass(ui : Ui, items : Array(RunItem),
                                        recs, st, strut : Float64?,
                                        emit_row) : Nil
        rec = Array({Float64, Float64, Float64}).new(items.size) do
          {0.0, 0.0, 0.0}
        end
        @line_measure_rec = rec
        bands0 = @float_bands.dup
        painted0 = @float_painted.dup
        counters0 = @counters.dup
        cur0 = ui.cursor
        min0 = ui.min_rect
        row_h0 = ui.row_h
        flow0 = ui.flow_started
        ui.ctx.measure do
          mrow = ui.child_ui(Rect.new(
            Pos2.new(ui.max_rect.min.x,
              ui.cursor.y + ui.row_h + ui.flow_spacing.y),
            Pos2.new(ui.max_rect.right, ui.max_rect.bottom)),
            layout: Layout.left_to_right)
          mrow.wrap_x = true
          mrow.tight_flow = true
          emit_row.call(mrow)
        end
        ui.cursor = cur0
        ui.min_rect = min0
        ui.row_h = row_h0
        ui.flow_started = flow0
        @float_bands = bands0
        @float_painted = painted0
        @counters = counters0
        @line_measure_rec = nil

        # per visual line: the votes, the union and the paint shifts
        bumps = Hash(Int32, Float64).new
        dy = Array(Float64).new(items.size, 0.0)
        line_from = 0
        while line_from < items.size
          y0 = rec[line_from][0]
          line_to = line_from
          while line_to + 1 < items.size && rec[line_to + 1][0] == y0
            line_to += 1
          end
          b_offset, _, union_h, _ = line_union_of(ui, recs, st, strut,
            line_from, line_to)
          (line_from..line_to).each do |i|
            _, kind, h, vote, _, va, ink_lead, gal_lead, bb_h, mt = recs[i]
            # the item's pass-1 natural slot inside its line band (the
            # band height after the item itself allocated)
            # replaced/pinned items allocate their BORDER box (the paint
            # wrapper's box), text/boxed their galley box — the natural
            # centering reads the box the row actually saw
            natural = (rec[i][2] - (kind == :text || kind == :boxed ? h : bb_h)) / 2.0
            case kind
            when :text
              slot_css = b_offset - vote.not_nil!
              dy[i] = slot_css + ink_lead - gal_lead - natural
            when :boxed
              # the box hug sits at the cursor (top-aligned); its css
              # slot rides the line's baseline union, `top` pins to the
              # union's top edge
              dy[i] = va == "top" ? 0.0 - natural : b_offset -
                vote.not_nil!
            when :replaced
              target = case va
                       when "text-top"    then b_offset - st[:asc]
                       when "text-bottom" then b_offset - st[:desc] - h
                       when "middle"
                         b_offset - st[:fonts].x_height_at(st[:size]) / 2.0 - h / 2.0
                       else
                         len = strut_va_length(ui, va, strut, st[:gal_h])
                         b_offset - len - h
                       end
              dy[i] = target + mt - natural
            when :pinned
              # the band-edge pins (CSS 'top'/'bottom' anchor the MARGIN
              # box edges to the union's edges — the border box rides
              # inside, inset by the margin-top)
              dy[i] = va == "bottom" ? union_h - h + mt - natural : mt - natural
            end
          end
          bumps[line_to] = union_h
          line_from = line_to + 1
        end
        if ENV["EGUI_DEBUG_LINE"]?
          STDERR.puts "LINE wrapped lines=#{bumps.size} " \
            "unions=#{bumps.values.map { |u| u.round(2) }.inspect}"
        end
        # bake the paint shifts
        @pending_line_bumps = bumps
        items.map_with_index! do |pair, i|
          next pair if dy[i] == 0.0
          {pair[0], pair[1].copy_with(paint_dy: pair[1].paint_dy + dy[i])}
        end
        nil
      end

      # The strut cascade's line-height multiplier at the flush context
      # (the walk chain's declaration; nil = the engine default 1.3).
      private def strut_line_mult(ui : Ui, node : XML::Node) : Float64
        if (v = decl_map(node)["line-height"]?)
          t = v.strip
          return t.to_f64? || 1.3 if t.matches?(/\A[\d.]+\z/)
          if (px = font_len_px(t, ui)) &&
             (base = computed_font_size(ui, nil)) > 0
            return px / base
          end
          return 1.3
        end
        # the `font` shorthand's line-height slot (`font: 15px/1 Ahem`)
        if (f = decl_map(node)["font"]?) &&
           (slot = Html.font_shorthand(f)["line-height"]?)
          t = slot.strip
          return t.to_f64? || 1.3 if t.matches?(/\A[\d.]+\z/)
          px = font_len_px(t, ui)
          base = computed_font_size(ui, nil)
          if px && base && base > 0
            return px / base
          end
        end
        if (lh = declared_line_height(ui))
          base = computed_font_size(ui, nil)
          return lh[:unitless] ? lh[:value] : base && base > 0 ? lh[:value] / base : 1.3
        end
        1.3
      end

      # The item's declared css line-height pitch in px (nil =
      # undeclared — the em box contests). The element's own
      # declaration wins; the walk chain's declared one inherits.
      private def strut_item_pitch(ui : Ui, node : XML::Node,
                                   size : Float64) : Float64?
        own = decl_map(node)["line-height"]?
        if own.nil?
          if (f = decl_map(node)["font"]?) &&
             (slot = Html.font_shorthand(f)["line-height"]?)
            own = slot
          end
        end
        if own.nil?
          lh = declared_line_height(ui)
          return nil unless lh
          return lh[:unitless] ? lh[:value] * size : lh[:value]
        end
        t = own.strip
        return t.to_f64?.try { |m| m * size } if t.matches?(/\A[\d.]+\z/)
        px = nil : Float64?
        with_decls(node) do
          px = font_len_px(t, ui) || resolve_px(t, ui, :y)
        end
        px
      end

      # The replaced element's css box height for the line model: the
      # css declaration (font-relative lengths resolve on the walk
      # chain), then the HTML attribute, then the image's natural size.
      private def line_img_height(ui : Ui, node : XML::Node) : Float64
        if (hv = css_prop(node, "height"))
          # with_decls returns Nil — capture the resolution through the
          # outer variable (the em base reads the img's own chain)
          v = nil : Float64?
          with_decls(node) do
            v = font_len_px(hv, ui) || resolve_px(hv, ui, :y)
          end
          return v if v
        end
        if (attr = node["height"]?) && (v = html_img_length(attr, ui.available_height))
          return v
        end
        src = node["src"]?
        path = src.try { |s| resolve_src(s) }
        (path && ui.ctx.image_size(path)).try(&.y) || 15.0
      end

      # The replaced element's three vertical boxes for the line model
      # (CSS 10.8.1 anchors MARGIN edges): {margin box, border box,
      # margin-top}. The border box = the paint wrapper's allocation
      # (content + vertical padding + vertical borders); the margin box
      # adds the vertical margins — the union's vote, while the border
      # box is what the row centers.
      private def line_img_boxes(ui : Ui, node : XML::Node) : {Float64, Float64, Float64}
        content = line_img_height(ui, node)
        bb = content
        mt = 0.0
        mv = 0.0
        with_decls(node) do
          md = decl_map(node)
          bb += pad_side(md, "top", node) + pad_side(md, "bottom", node)
          sb = RunStyle.new
          bb += inline_border_side(md, "top", ui, sb)[0] +
                inline_border_side(md, "bottom", ui, sb)[0]
          mt = md["margin-top"]?.try { |v| font_len_px(v, ui) } ||
               md["margin"]?.try do |v|
                 Html.margin_box(v, ui, computed_font_size(ui, nil)).try(&.top)
               end || 0.0
          mb = md["margin-bottom"]?.try { |v| font_len_px(v, ui) } ||
               md["margin"]?.try do |v|
                 Html.margin_box(v, ui, computed_font_size(ui, nil)).try(&.bottom)
               end || 0.0
          mv = mt + mb
        end
        {bb + mv, bb, mt}
      end

      # The single-line gate: the union model computes ONE line box
      # per flush, so a run that wraps into several visual lines must
      # keep the legacy geometry (its per-line unions differ). Rough
      # widths — collapsed text through the strut stack, css/attribute
      # widths for replaced, text-content widths for span-likes — and
      # one collapsed space between the items.
      private def line_wraps?(ui : Ui, recs) : Bool
        return false if recs.size < 2
        available = ui.max_rect.width
        return true unless available > 0.0
        strut_size = computed_font_size(ui, nil)
        strut_fam = inherited("font-family").try { |f| css_family(f) }
        fonts = ui.ctx.fonts_for(strut_fam, false, false)
        space_w = fonts.measure(" ", strut_size).x
        total = 0.0
        recs.each do |(item, kind, h, _, _, _, _, _, _, _)|
          n = item[0]
          if n.text?
            total += fonts.measure(norm(n.content), strut_size).x
          elsif kind == :replaced || kind == :pinned
            total += line_img_width(ui, n)
          else
            total += fonts.measure(only_text(n) || "", strut_size).x
          end
          total += space_w
        end
        total > available
      end

      # The replaced element's css box width for the wrap gate (the
      # height twin of #line_img_height).
      private def line_img_width(ui : Ui, node : XML::Node) : Float64
        if (wv = css_prop(node, "width")) &&
           (v = font_len_px(wv, ui) || resolve_px(wv, ui, :x))
          return v
        end
        if (attr = node["width"]?) && (v = html_img_length(attr, ui.available_width))
          return v
        end
        src = node["src"]?
        path = src.try { |s| resolve_src(s) }
        (path && ui.ctx.image_size(path)).try(&.x) || 32.0
      end

      # A `<length>` / `<percentage>` vertical-align value in px
      # (keyword input → 0): percentages read against the strut's line
      # box (the element's inherited line-height).
      private def strut_va_length(ui : Ui, va : String?,
                                  strut : Float64?,
                                  strut_gal : Float64) : Float64
        return 0.0 unless va
        if (px = font_len_px(va, ui) || resolve_px(va, ui, :y))
          return px
        end
        if va.ends_with?("%") && (pct = va.rchop("%").to_f64?)
          return pct / 100.0 * (strut || strut_gal)
        end
        0.0
      end

      # CSS §9.5: the line box flows BESIDE the floats it overlaps —
      # its inline content starts at the facing band edge (a left
      # float pushes the line right). The line's height estimate
      # `est` windows the overlap test; WRAPPED lines re-query the
      # bands at their own y through the row's #wrap_line_left hook.
      # Suppressed inside a FLOAT's body: the float's own band (and
      # its siblings') must not indent the float's own line boxes —
      # they lay out inside its border box.
      private def place_line_beside_floats(ui : Ui, row : Ui,
                                           est : Float64?,
                                           content_w : Float64 = 0.0) : Nil
        return if @float_bands.empty? || @float_depth > 0
        h = est && est > 0.0 ? est : ui.style.font_size * 1.3
        outer_left = row.max_rect.min.x
        row.wrap_line_floor = outer_left
        bound = ->(y : Float64) do
          left = outer_left
          @float_bands.each do |band|
            next unless band.side == :left
            left = {left, band.right}.max if band.top < y + h && band.bottom > y
          end
          left
        end
        # the wrap hook: the fresh line's (x, y) — the line SINKS
        # below the bands its content cannot fit beside (CSS §9.5.1:
        # no horizontal room → move down until it fits; the est-height
        # window keeps the overlap test honest for tall replaced
        # content)
        bound_and_sink = ->(y : Float64, w : Float64) do
          cy = y
          while true
            left = bound.call(cy)
            break if w <= row.max_rect.right - left
            sink = cy
            @float_bands.each do |band|
              next unless band.side == :left
              sink = {sink, band.bottom}.max if cy < band.bottom &&
                                                 band.top < cy + h
            end
            break if sink <= cy
            cy = sink
          end
          {bound.call(cy), cy}
        end
        row.wrap_line_left = bound_and_sink
        left, ly = bound_and_sink.call(row.cursor.y, content_w)
        row.cursor = Pos2.new(left, ly)
        # The band window IS the line box: the row's region shrinks to
        # it, so the wrap-capable runs wrap against the window (the
        # label's wrap decision reads the region width — a run wider
        # than the window must wrap, not extend)
        if left > row.max_rect.min.x
          row.max_rect = Rect.from_min_size(
            Pos2.new(left, row.max_rect.min.y),
            Vec2.new(row.max_rect.right - left, row.max_rect.height))
        end
      end

      # CSS §9.5 float clearing for a wrap-capable run label: the
      # galley's wrapped rows shift to the facing band edge at their
      # own y (the line-box level lives in #place_line_beside_floats;
      # this is the INSIDE-the-label continuation). Suppressed inside
      # a float body.
      private def float_row_indent(ui : Ui, est : Float64) : Proc(Float64, Float64)?
        return nil if @float_bands.empty? || @float_depth > 0
        floor = ui.wrap_line_floor || ui.max_rect.min.x
        # the strict NEXT-TO interval (see #place_line_beside_floats):
        # a degenerate margin box clears nothing
        ->(row_top : Float64) do
          left = floor
          @float_bands.each do |band|
            next unless band.side == :left
            next unless {band.top, row_top}.max <
                        {band.bottom, row_top + est}.min
            left = {left, band.right}.max
          end
          left
        end
      end

      # The ::before/::after text run in the line box (the pseudo's
      # own cascade over the run's inherited style). The inherited
      # text facts (color, family, size, line-height) resolve off the
      # walk chain like the text-node branch of #render_inline — the
      # pseudo rides the ELEMENT's computed font (`font: 16px
      # monospace` on the host styles its ::before, CSS inheritance);
      # the pseudo's own declarations win over the inherited values.
      # The pseudo border map with the cascade order restored: a
      # per-side declaration (`border-top: solid teal`) overrides the
      # `border` shorthand's slot for ITS side no matter the merge
      # order (specificity-011: `p:after {border: none}` loses its top
      # slot to `div :after {border-top: solid teal}`).
      private def resolve_border_cascade(decls_list :
          Array(Hash(String, String))) : Hash(String, String)
        flat = decls_list.reject(&.empty?).map(&.to_a).flatten
        keys = flat.map(&.[0])
        resolved = {} of String => String
        flat.each_with_index do |(k, v), idx|
          if k == "border" || k == "border-width" || k == "border-style" ||
             k == "border-color"
            kind = k == "border" ? "" : "-#{k.split('-')[1]}"
            {"top", "right", "bottom", "left"}.each do |sd|
              base = "border-#{sd}#{kind}"
              later = keys[(idx + 1)..].any? { |k2| k2 == base ||
                k2.starts_with?("#{base}-") }
              resolved[base] = v unless later
            end
          else
            resolved[k] = v
          end
        end
        resolved
      end

      private def emit_pseudo(ui : Ui, spec : {String,
          Array(Hash(String, String))}, s : RunStyle) : Nil
        text, decls_list = spec
        return if text.empty?
        s = style_from_decls(ui, s, decls_list)
        if s.color.nil? && (c = inherited("color"))
          s = s.copy_with(color: Html.color(c))
        end
        if s.family.nil? && (fam = inherited("font-family"))
          s = s.copy_with(family: css_family(fam))
        end
        if s.size.nil?
          s = s.copy_with(size: computed_font_size(ui, s.family))
        end
        if s.line_height.nil? && (lh = declared_line_height(ui))
          base = s.size || ui.style.font_size
          s = s.copy_with(line_height: lh[:unitless] ? lh[:value]
                                                     : lh[:value] / base)
        end
        # CSS 12.1: the pseudo's box chrome — a generated run carrying
        # border paint renders like the boxed-inline path of
        # #nested_inline: a bare hug-content box for the text, the
        # border strips painted OUTSIDE its rect (specificity-011: the
        # `div :after` content carries `border-top`/`border-bottom`).
        map = resolve_border_cascade(decls_list)
        bl, blc = inline_border_side(map, "left", ui, s)
        br, brc = inline_border_side(map, "right", ui, s)
        bt, btc = inline_border_side(map, "top", ui, s)
        bb, bbc = inline_border_side(map, "bottom", ui, s)
        label = label_run(text, s, ui.style.font_size)
        if bt > 0 || bb > 0 || bl > 0 || br > 0
          # the content style: the pseudo's declarations minus the
          # border vocabulary; the border widths ride as css margins
          # (the strips' band — the inline's vertical chrome hangs
          # outside the line box, CSS 10.8.1)
          fill = decls_list.map(&.reject { |k, _| k.starts_with?("border") })
            .select { |h| !h.empty? }
            .map { |h| h.map { |k, v| "#{k}: #{v}" }.join("; ") }
            .join("; ")
          fill = append_decl(fill, "margin",
            "#{px(bt)} #{px(br)} #{px(bb)} #{px(bl)}")
          painter = ui.painter
          top_slot = painter.add_noop
          bottom_slot = painter.add_noop
          left_slot = painter.add_noop
          right_slot = painter.add_noop
          rect : Rect? = nil
          rect = ui.div(style: css_lengths_px(fill.empty? ? nil : fill, ui)) do |d|
            d.add(label)
          end
          if (r = rect)
            painter.set(top_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(r.min.x - bl, r.min.y - bt),
                Pos2.new(r.max.x + br, r.min.y)),
              0.0, btc, nil, 0.0)) if bt > 0
            painter.set(bottom_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(r.min.x, r.max.y),
                Pos2.new(r.max.x + br, r.max.y + bb)),
              0.0, bbc, nil, 0.0)) if bb > 0
            painter.set(left_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(r.min.x - bl, r.min.y),
                Pos2.new(r.min.x, r.max.y + bb)),
              0.0, blc, nil, 0.0)) if bl > 0
            painter.set(right_slot, RectCmd.new(painter.clip,
              Rect.new(Pos2.new(r.max.x, r.min.y),
                Pos2.new(r.max.x + br, r.max.y + bb)),
              0.0, brc, nil, 0.0)) if br > 0
          end
        else
          ui.add(label)
        end
        @inline_glue = false
      end

      # The declared line-height of the walk chain as a px strut (see
      # #flush_inline). nil when no line-height is in play — the text
      # runs' own line boxes pitch the line as before.
      private def inline_strut(ui : Ui) : Float64?
        lh = declared_line_height(ui) || return nil
        if lh[:unitless]
          lh[:value] * computed_font_size(ui, nil)
        else
          lh[:value]
        end
      end

      private def skip_node?(node : XML::Node) : Bool
        # ASCII whitespace only: a lone U+00A0 is real content (the
        # browser renders it — see #norm's non-collapsible NBSP).
        return true if node.text? &&
                       node.content.gsub(/[ \t\r\n\f\v]/, "").empty?
        # A comment renders nothing (HTML: comments are not content) —
        # walked as a run item it would open an empty line box (the
        # c412-blockw corpus: `<!-- … -->` before the first `p`).
        return true if node.comment?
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
        # CSS `text-indent`: this block's first line box inherits the
        # indent slot (see #flush_inline) — nested blocks overwrite it
        # on entry and the pre-block value returns on exit.
        saved_ti = @text_indent_node
        @text_indent_node = node
        # CSS `unicode-bidi: bidi-override` on a block container: its
        # whole inline flow reverses (see @bidi_override).
        saved_bo = @bidi_override
        @bidi_override = bidi_override?(node)
        # CSS 12.2: the block's ::first-letter cascade deepens the
        # pending chain (a descendant block without own rules passes
        # the ancestor's on — the first letter of the first formatted
        # line styles through); the pre-block state returns on exit.
        with_first_letter(node) do
          with_first_line(node) do
            begin
              render_block_inner(ui, node)
            ensure
              @bidi_override = saved_bo
              @text_indent_node = saved_ti
            end
          end
        end
      end

      # The element's own `unicode-bidi: bidi-override` declaration.
      private def bidi_override?(node : XML::Node) : Bool
        v = decl_map(node)["unicode-bidi"]?
        return true if v && v.strip.downcase == "bidi-override"
        # `unicode-bidi` does not inherit (CSS) — an explicit `inherit`
        # consults the chain for the nearest declared value (#inherited
        # skips the keyword itself, the unicode-bidi-004 corpus).
        return inherited("unicode-bidi").try { |iv|
          iv.strip.downcase == "bidi-override" } || false if v &&
                                                              v.strip.downcase == "inherit"
        false
      end

      private def render_block_inner(ui : Ui, node : XML::Node) : Nil
        st = css_style(node)
        d = display_of(node)
        # the float slice (CSS §9.5.1 + §9.7): 'float' blockifies — a
        # floated box (block, table, inline-table, table-caption, a
        # table-row-group the spec downgrades to block) leaves the
        # flow and pins to its side of the containing block, stacked
        # against earlier floats it would overlap (a replaced element
        # has no children for #render_float to walk — the img body
        # floats; a floated table renders its innards inside the
        # float box). Checked BEFORE #render_table: the float wins
        # over the table slicing (float-applies-to-013..015/001a/004a).
        if (fl = decl_map(node)["float"]?) &&
           (side = fl.strip.downcase) && {"left", "right"}.includes?(side)
          return render_img(ui, node) if node.name.downcase == "img"
          body = d == "table" || d == "inline-table" ? :table : :children
          return render_float(ui, node, st, side == "left" ? :left : :right,
            body: body)
        end
        return render_table(ui, node, st) if d == "table" ||
                                              d == "inline-table"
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
              p_frame(ui, node) do
                z_style(node, css_lengths_px(css_105_height(st), ui)) do |zst|
                  ui.div(style: zst) do |d|
                    walk_children(d, node)
                  end
                end
              end
            end
          else
            with_decls(node) do
              p_frame(ui, node) { walk_children(ui, node) }
            end
          end
        when "div", "article", "section", "aside", "nav", "header",
             "footer", "main", "figure", "center", "hgroup",
             "figcaption", "form"
          with_decls(node) do
            z_style(node, css_lengths_px(css_105_height(st), ui)) do |zst|
              ui.div(style: zst,
                first_margin_top: first_child_margin_top(node, ui)) do |dd|
                walk_children(dd, node)
              end
            end
          end
        when "address"
          with_decls(node) do
            p_frame(ui, node) { walk_children(ui, node) }
          end
        when "blockquote"
          ui.blockquote do |q|
            with_decls(node) { walk_children(q, node) }
          end
        when "pre"
          # the UA `pre { margin: 1em 0 }` default (the browser's UA
          # sheet): an author margin on the element wins, undeclared
          # sides keep the UA reserve — the font resolves off the walk
          # chain (`font: 1em/1` on an ancestor sizes the em)
          decls = decl_map(node)
          st2 = st
          unless decls.has_key?("margin-top") || decls.has_key?("margin")
            st2 = append_decl(st2, "margin-top",
              "#{font_len_px("1em", ui)}px")
          end
          unless decls.has_key?("margin-bottom") || decls.has_key?("margin")
            st2 = append_decl(st2, "margin-bottom",
              "#{font_len_px("1em", ui)}px")
          end
          # the declared line-height of the walk chain (`td { font:
          # 1em/1 monospace }` — the pre inherits the computed value,
          # CSS) pitches the pre's lines; nil keeps the legacy factor
          lh = declared_line_height(ui)
          pre_lh = lh && (lh[:unitless] ? lh[:value]
                                        : lh[:value] / ui.style.font_size)
          # the chain's computed font-size (CSS 10.2: `pre` inherits —
          # the UA sheet forces only the monospace FAMILY); `1em` on an
          # ancestor resolves against ITS font (the td's `font: 1em/1`
          # sizes the pre's letters — block-in-inline-007 corpus)
          pre_fs = element_font_size(node, ui,
            fonts_for_element(node, ui, ui.fonts))
          ui.pre(pre_text(node), style: css_lengths_px(st2, ui),
            line_height: pre_lh, font_size: pre_fs)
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
          # the ul's declarations ride the inherit chain (the marker's
          # `list-style-type` inherits onto the li — c16-descendant)
          with_decls(node) do
            ui.ul(style: st) { |l| list_items(l, node.children) }
          end
        when "ol"
          start = node["start"]?.try(&.to_i?) || 1
          with_decls(node) do
            ui.ol(start: start, style: st) { |l| list_items(l, node.children) }
          end
        when "li"
          # CSS `list-style-type` inherits — the ul's sheet rule (or a
          # `body *` shorthand) reaches the li through the cascade (the
          # c16-descendant corpus pairs a `li {list-style: none}` test
          # with an `ul {list-style-type: none}` ref). The resolved
          # value rides the li's style for the marker.
          lst = decl_map(node)["list-style"]? ||
                decl_map(node)["list-style-type"]? ||
                inherited("list-style-type") ||
                inherited("list-style")
          st = append_decl(st, "list-style", lst.strip) if lst &&
                                                          !lst.strip.empty?
          # the pure-text fast path only when the li holds no ELEMENT
          # children (only_text concatenates through spans — the span
          # cascade would never apply, the c32-cascading corpus styles
          # each span individually)
          if !node.children.any?(&.element?) && (text = only_text(node))
            ui.li(text, style: st)
          elsif block_in_inline?(node)
            ui.li(style: st) do |li|
              with_decls(node) do
                # The li's content rides a nested BLOCK container: the
                # marker row is horizontal, but block descendants (the
                # nested `ul`) must stack BELOW the first line box —
                # walked straight in the marker row they bent the line
                # boxes (the run flushed one row down, the nested
                # list's flow reserve padded the li line — the
                # c32-cascading corpus). `flow_gap: 0` — the same
                # contiguous block flow a `div` walks in (CSS: the li
                # is a block box like any other).
                li.box(flow_gap: 0.0) { |inner| walk_children(inner, node) }
              end
            end
          else
            # inline-only content renders as RUNS (the span cascade —
            # per-span colors, the c32-cascading corpus styles the
            # spans individually) inside the marker row; a block
            # descendant needs the full walk (it breaks the line)
            ui.li(style: st) do |li|
              with_decls(node) { render_inline_nodes(li, node.children) }
            end
          end
        when "dl"
          ui.div do |dd|
            with_decls(node) { walk_children(dd, node) }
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
              walk_children(dd, node)
            end
          end
        when "table"
          render_table(ui, node, st)
        when "tr", "td", "th" # stray outside a table: plain blocks
          ui.div do |dd|
            with_decls(node) { walk_children(dd, node) }
          end
        when "details"
          summary = node.children.select(&.element?)
            .find(&.name.==("summary")).try { |s| only_text(s) } || ""
          ui.details(summary, open: !node["open"]?.nil?) do |b|
            with_decls(node) { walk_children(b, node) }
          end
        when "summary" # rendered by <details> above
        when "fieldset"
          legend = node.children.select(&.element?)
            .find(&.name.==("legend")).try { |s| only_text(s) } || ""
          ui.fieldset(legend) do |f|
            with_decls(node) { walk_children(f, node) }
          end
        else
          # unknown block-ish spelling (or an inline tag promoted to
          # `display: block`): a styled transparent container
          ui.div(style: css_105_height(st)) do |dd|
            with_decls(node) { walk_children(dd, node) }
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
      private def p_frame(ui : Ui, node : XML::Node? = nil,
                          &block : Ui ->) : Nil
        # The UA `1em` paragraph margins are defaults — the element's
        # own margin declarations replace them per side (the CSS
        # cascade: an author `margin: 0` beats the UA sheet, and the
        # `margin` shorthand resets all four longhands). The em rides
        # the ELEMENT's computed font (CSS: margin lengths read the
        # element's own style — a `font: 2em` body doubles its p's UA
        # frame; the WPT bidi/background corpora hang on this). The
        # declared sides ride the box's own css_margin below; only the
        # undeclared sides keep the UA reserve.
        md = node ? decl_map(node) : Hash(String, String).new
        fs = node ? computed_font_size(ui, nil) : ui.style.font_size
        top_ua = md.has_key?("margin") || md.has_key?("margin-top") ?
                 0.0 : fs
        bottom_ua = md.has_key?("margin") || md.has_key?("margin-bottom") ?
                    0.0 : fs
        ui.reserve_flow_margin(StyleBox.new(top_ua, 0.0, bottom_ua, 0.0)) \
          if top_ua != 0.0 || bottom_ua != 0.0
        block.call(ui)
        ui.record_flow_trailing_margin(bottom_ua) if bottom_ua != 0.0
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
        # CSS 9.7: a floated table part (caption, row group, row)
        # blockifies and LEAVES the table flow — it renders as a float
        # box pinned to its side (float-applies-to-001a/004a/015); the
        # table slices the rest. The partition keeps the SAME wrapper
        # objects — the excluded ones never reach the slicing.
        part_floats = [] of XML::Node
        parts = [] of XML::Node
        node.children.each do |c|
          if c.element? && !SKIP_TAGS.includes?(c.name) && floated?(c)
            part_floats << c
          else
            parts << c
          end
        end
        part_floats.each do |c|
          fl = decl_map(c)["float"]?.try(&.strip.downcase)
          render_float(ui, c, css_style(c), fl == "left" ? :left : :right)
        end
        segments, cols = collect_table(node,
          part_floats.any? ? parts : nil)
        # CSS `direction: rtl` on the table box mirrors the column
        # order — the first source column paints at the RIGHT edge
        # (the direction-applies-to-013/014 corpus). Reversing the
        # collected `<col>` list and each row's cell list flips the
        # grid indices the same way, so the downstream colspan
        # bookkeeping stays consistent.
        if (css_prop(node, "direction") || inherited("direction"))
           .try(&.strip.downcase) == "rtl"
          cols = cols.reverse
          segments.each { |s| s.rows.each { |r| r.cells.reverse! } }
        end
        # CSS 17.3.2: header groups render before ALL rows, footer
        # groups after — the source order doesn't matter (the
        # display-010 corpus: the footer-group span precedes the
        # row-group in the source and must render last).
        if segments.any? { |s| s.group.try { |g| group_band(g) != 0 } }
          heads = [] of RowSegment
          mid = [] of RowSegment
          foots = [] of RowSegment
          segments.each do |s|
            case s.group ? group_band(s.group.not_nil!) : 0
            when -1 then heads << s
            when 1  then foots << s
            else         mid << s
            end
          end
          segments = heads + mid + foots
        end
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
        # the `cellpadding` presentation attribute → the cells' default
        # padding (author CSS wins, the UA 1px loses to it)
        cellpad = node["cellpadding"]?.try(&.to_f64?)
        rows.each do |r|
          ci = 0
          r.cells.each do |cell|
            if (w = css_prop(cell.node, "width") || cell.node["width"]?) &&
               ci < ncols && hints[ci].nil?
              # a cell's specified width is its CONTENT box (CSS
              # 17.5.2 — the browser's auto-layout model under the
              # default `box-sizing`): the column extent adds the
              # hinting cell's horizontal padding and borders. (`<col>`
              # width spells the column extent — the border-box.)
              decls = decl_map(cell.node)
              chrome = cell_pad_h(decls, cell.node, cellpad) +
                       cell_border_h(decls)
              wpx = resolve_px(w, ui, :x)
              hints[ci] = chrome > 0.0 && wpx ? px(wpx + chrome) : w
            end
            ci += cell.colspan
          end
        end

        tw_px = (css_prop(node, "width") || node["width"]?)
          .try { |s| resolve_px(s, ui, :x) }
        th_px = (css_prop(node, "height") || node["height"]?)
          .try { |s| resolve_px(s, ui, :y) }
        # CSS 17.5.2: the table's `width` spans the BORDER box (HTML
        # tables size border-box) — the column distribution and the
        # table box's content width run INSIDE the table's own padding
        # and border (the c414-flt-fit ref: `width: 16.375em` +
        # `padding: 1em` + `border: solid blue` leaves the grid exactly
        # the hinted 5em+5em+4em)
        tbl_params = Html::BoxParams.new
        Html.box_style(css_style(node) || "", tbl_params, ui)
        tbl_pad_h = tbl_params.css_padding.try { |p| p.left + p.right } || 0.0
        tbl_border_on = tbl_params.style_on ||
                        tbl_params.side_styles.any? { |_, v| v }
        tbl_border_h = {"left", "right"}.sum do |sd|
          tbl_params.side_widths[sd]? ||
            (tbl_border_on ? (tbl_params.stroke_width || 3.0) : 0.0)
        end
        # the cell spacing (CSS separate-borders model): the table's
        # border-spacing — the engine hosts it as the table box's
        # padding (the spacing edges belong to the table box, the
        # grid inside keeps the cells' margins)
        spacing = table_spacing(node)
        # CSS 17.6.2 collapsed borders: the winner border at each
        # outer edge insets the grid by its HALF (the declared table
        # width spans the grid line centers — the border-applies-to
        # squares), while a col/colgroup-declared edge band paints
        # fully OUTSIDE the grid and expands the box (the padding
        # hosts it — see #render_column_borders)
        collapse = border_collapse?(node)
        half_l = collapse ? collapse_edge_width(cols, rows, :left) / 2 : 0.0
        half_r = collapse ? collapse_edge_width(cols, rows, :right) / 2 : 0.0
        band_l, band_r, band_t, band_b =
          collapse ? collapse_edge_bands(cols) : {0.0, 0.0, 0.0, 0.0}
        colw = hints.map { |h| h.try { |s| resolve_px(s, ui, :x) } }
        # The table's specified width: a REAL <table> element spans its
        # BORDER box (the HTML table model — the c414-flt-fit ref: the
        # author's own math spells `16.375em = 14em content + 2em
        # padding + 6px borders`); a `display: table` on other elements
        # keeps the plain content-box reading (the
        # background-position-applies-to corpus: `width: 1in` + medium
        # borders hugs the 1in+2×medium div ref).
        real_table = node.name.downcase == "table"
        col_budget = if real_table
          tw_px.try { |w| {w - tbl_pad_h - tbl_border_h - 2 * spacing, 0.0}.max }
        else
          tw_px
        end
        distribute_columns(colw, col_budget, ui.available_width, spacing)
        # empty-table shrink-wrap: cells with no content give the CSS
        # table no min width — an all-auto table (width auto, no
        # column hints) shrinks around its BORDER-BOXES instead of
        # filling the available width (the browser's shrink-to-fit;
        # the WPT apply-to squares hang on the border-box being the
        # whole visible box). A column's floor is the widest cell
        # border-box in it — a `border-right: 60px` on one cell gives
        # its column the 60px the browser gives (the WPT apply-to b
        # corpus: the red square must land under the green cell).
        shrink = tw_px.nil? && hints.all?(&.nil?) &&
                 rows.all? { |r| r.cells.all? { |c| cell_empty?(c.node) } }
        if shrink
          mins = column_mins(rows, ncols, cellpad)
          ncols.times { |i| colw[i] = mins[i] }
        end
        # CSS 17.6.2 grid insets: each column's content insets by HALF
        # of the collapsed border at each of its edges; the halves open
        # a gap on shared edges — the collapsed band paints there and
        # the flex row skips it with a margin (see #render_table_row).
        # edge[i] = the band at the grid edge left of grid column i
        # (the table's outer edges carry the #collapse_edge_width
        # winners; an interior edge carries the wider of the two
        # neighbouring columns' own borders — a GROUP's border bands
        # only at its span's outer edges, not every member boundary).
        edge = Array.new(ncols + 1, 0.0)
        edge[0] = half_l * 2
        edge[ncols] = half_r * 2
        ci = 0
        cols.each do |c|
          start = ci
          fin = start + c.span - 1
          if start < ncols
            edge[start] = {edge[start],
              col_side_border(c.own || c.decls, :left).try(&.[0]) || 0.0}.max
          end
          if fin + 1 <= ncols && fin >= start
            edge[fin + 1] = {edge[fin + 1],
              col_side_border(c.own || c.decls, :right).try(&.[0]) || 0.0}.max
          end
          if c.lead && (g = c.group)
            gd = decl_map(g)
            j = ci
            gfin = start
            while j < cols.size && cols[j].group.same?(g)
              gfin += cols[j].span
              j += 1
            end
            gfin -= 1
            if start < ncols
              edge[start] = {edge[start],
                col_side_border(gd, :left).try(&.[0]) || 0.0}.max
            end
            if gfin + 1 <= ncols
              edge[gfin + 1] = {edge[gfin + 1],
                col_side_border(gd, :right).try(&.[0]) || 0.0}.max
            end
          end
          ci += c.span
        end
        gaps_sum = (1...ncols).sum { |i| edge[i] }
        unless shrink
          ncols.times do |i|
            w = (colw[i] || 0.0) - edge[i] / 2 - edge[i + 1] / 2
            colw[i] = w > 0.0 ? w : 0.0
          end
        end
        # CSS 17.5.2 auto table width: shrink-to-fit — the table box
        # hugs its content, taking its preferred (max-content) width
        # when that fits the available width (the display corpus: the
        # two "Filler text" cells sit side by side, not spread across
        # the container). A preferred width wider than the available
        # keeps the fill distribution (the columns squeeze under the
        # overflow).
        fit = false
        if tw_px.nil? && hints.all?(&.nil?) && !shrink
          maxs = column_maxs(rows, ncols, cellpad, ui)
          ncols.times do |i|
            w = maxs[i] - edge[i] / 2 - edge[i + 1] / 2
            maxs[i] = w > 0.0 ? w : 0.0
          end
          pref = maxs.sum + spacing * (ncols - 1) + gaps_sum
          pref += band_l + band_r if collapse
          # `white-space: nowrap` content cannot fold: the max-content
          # columns are also the minimums — the table keeps them and
          # overflows the container (the table-anonymous-objects
          # mono-grid corpus; body nowrap + a wide table must not
          # squeeze the cells into wrapped text)
          unshrinkable = inherited("white-space").try(&.strip.downcase) ==
                         "nowrap"
          if pref > 0.0 && (pref <= ui.available_width || unshrinkable)
            maxs.each_with_index { |w, i| colw[i] = w }
            fit = true
          end
        end
        rowh = rows.map do |r|
          # the row's own `height` (CSS 17.5.3: a row's specified height
          # is a minimum — the tr's 72px holds even when the cells are
          # empty), over the cells' declared heights
          own = r.node.try do |n|
            (css_prop(n, "height") || n["height"]?)
              .try { |s| resolve_px(s, ui, :y) }
          end
          from_cells = r.cells.map do |cell|
            (css_prop(cell.node, "height") || cell.node["height"]?)
              .try { |s| resolve_px(s, ui, :y) }
          end.compact.max?
          if own.nil?
            from_cells
          elsif from_cells.nil?
            own
          else
            {own, from_cells}.max
          end
        end
        distribute_rows(rowh, th_px)

        # auto-width table: shrink to the column sum (the fixed
        # layout's shrink-to-fit — hinted columns are the content
        # width; all-auto columns already fill the available width).
        # The cell spacing rides as the table box's padding: the
        # declared content width is the grid plus the INNER spacing,
        # the edges live in the padding (the CSS content box includes
        # them — the engine box sums to the same border box). A
        # definite table width already carries the spacing in CSS —
        # the engine content gives the edges up.
        inner = spacing * (ncols - 1)
        if collapse
          # the collapsed box: the halved grid plus the interior gaps
          # and the edge bands — the padding hosts them (CSS 17.6.2:
          # the grid line centers live half a border inside the box
          # edges, the full bands hang outside the grid)
          style = append_decl(st, "width",
            "#{colw.compact.sum + inner + gaps_sum + band_l + band_r}px")
          if band_l + band_r + band_t + band_b > 0.0
            style = append_decl(style, "padding",
              "#{px(band_t)} #{px(band_r)} #{px(band_b)} #{px(band_l)}")
          end
        elsif shrink
          style = append_decl(st, "width",
            "#{colw.compact.sum + inner}px")
        elsif tw_px.nil? && hints.any? { |h| h }
          style = append_decl(st, "width",
            "#{colw.compact.sum + inner}px")
        elsif tw_px && real_table && (tbl_pad_h + tbl_border_h > 0.0)
          # the border-box width: the box's content extent subtracts
          # the table's own padding and border (see the column budget
          # above)
          w = if spacing > 0.0
            tw_px - tbl_pad_h - tbl_border_h - 2 * spacing
          else
            tw_px - tbl_pad_h - tbl_border_h
          end
          style = append_decl(st, "width", px(w))
        elsif tw_px && spacing > 0.0
          style = append_decl(st, "width", px(tw_px - 2 * spacing))
        else
          style = fit ? append_decl(st, "width", px(colw.compact.sum + inner)) : st
        end
        if spacing > 0.0
          style = append_decl(style, "padding", px(spacing))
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

        # a column/column-group background paints ONCE over the span
        # box (the CSS column box spans the whole grid height), not per
        # cell — an absolute overlay div under the grid when every row
        # height is definite (the overlay's geometry resolves against
        # the table box). Without definite heights the per-cell
        # distribution stays.
        rowh_def = rowh.all? { |h| h }
        # border-only rows' natural heights are computable (the max
        # cell border-box extent) — the overlay can span them too
        # (the WPT apply-to element tables: empty cells, border boxes
        # only)
        eff = rowh.map_with_index do |h, i|
          h || row_border_height(rows[i], cellpad)
        end
        rowh_def = eff.all? { |h| h } if !rowh_def
        colx = Array(Float64).new(ncols + 1, 0.0)
        ncols.times { |i| colx[i + 1] = colx[i] + (colw[i] || 0.0) }
        overlay_cols = Set(Int32).new
        col_overlays = [] of Tuple(Float64, Float64, Hash(String, String))
        if rowh_def
          # CSS: the abs anchor is the containing block's PADDING box —
          # the table's own border insets the overlays, the spacing's
          # leading edge + the cells' own margins shift the columns
          tdecls = decl_map(node)
          ins_x = col_side_border(tdecls, :left).try(&.[0]) || 0.0
          ci = 0
          while ci < cols.size
            c = cols[ci]
            if c.lead && (g = c.group)
              # the group's span: the lead member through the last
              j = ci
              span = 0
              while j < cols.size && cols[j].group == g
                span += cols[j].span
                j += 1
              end
              gd = decl_map(g)
              if col_bg_image?(gd)
                x1 = {ci + span, ncols}.min
                col_overlays << {span_x0(ci, x1, colx, ncols, spacing, ins_x),
                                 span_w(ci, x1, colx, ncols, spacing), gd}
                (ci...x1).each { |i| overlay_cols << i }
              end
              ci = j
            elsif col_bg_image?(c.own || c.decls)
              d = c.own || c.decls
              x1 = {ci + c.span, ncols}.min
              col_overlays << {span_x0(ci, x1, colx, ncols, spacing, ins_x),
                               span_w(ci, x1, colx, ncols, spacing), d}
              (ci...x1).each { |i| overlay_cols << i }
              ci += 1
            else
              ci += 1
            end
          end
        end
        if col_overlays.any?
          # the overlays anchor to the table box — it becomes the
          # containing block
          style = append_decl(style, "position", "relative")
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
                with_decls(c) { walk_children(cc, c) }
              end
            end
          end
          # a column/column-group's background overlay: under the grid
          # (its slots were allocated before the rows'), over the table
          # fill — the CSS paint order (cells above their column box).
          # The vertical spacing rides below the overlay's top edge
          # (the rows' margin-top) — the box spans the grid plus it.
          tdecls = decl_map(node)
          ins_y = col_side_border(tdecls, :top).try(&.[0]) || 0.0
          vspan = spacing * (rows.size - 1)
          col_overlays.each do |x0, w, gd|
            ostyle = "position: absolute; left: #{px(x0)}; " \
                     "top: #{px(ins_y + spacing)}; " \
                     "width: #{px(w)}; height: #{px(eff.compact.sum + vspan)}"
            gd.each do |k, v|
              ostyle = append_decl(ostyle, k, v) if k.starts_with?("background")
            end
            t.div(style: ostyle) { }
          end
          with_decls(node) do
            render_row_segments(t, segments, placements, rowh, colw,
              coldecls, col_starts, collapse, table_hidden, overlay_cols,
              spacing, cellpad, edge)
          end
          render_column_borders(t, cols, colw, rowh, edge) if collapse
        end
      end

      # A cell with no renderable content (blank text only — the WPT
      # apply-to corpus's empty boxes): under #shrink the CSS table
      # takes no min width from it.
      private def cell_empty?(node : XML::Node) : Bool
        node.children.all? do |c|
          # ASCII whitespace only — a lone U+00A0 is content (the
          # browser gives the cell its line box for it)
          !c.element? &&
            c.content.gsub(/[ \t\r\n\f\v]/, "").empty?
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
                                        rowh : Array(Float64?),
                                        edge : Array(Float64)) : Nil
        h = rowh.all?(&.nil?) ? 0.0 : rowh.compact.sum
        # the bands paint straight onto the painter at the table's
        # content origin (the region's top-left — the padding chrome
        # included): an out-of-flow div here loses its paint (the
        # shrink-wrapped table box carries no region to place it in),
        # while the collapsed border model wants the bands OVER the
        # grid anyway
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
          x += cw
          # the span's trailing edge gap (the collapsed band the two
          # sides' halves opened) — the band paints at the span's
          # content end, the next column starts past it
          if ci + c.span < edge.size - 1
            x += edge[ci + c.span]
          end
          x1 = x
          ci += c.span
          {x0, cw, x1}
        end
        cols.each_with_index do |c, i|
          x0, cw, x1 = boxes[i]
          if (b = col_side_border(c.own || c.decls, :right))
            band.call(x1 - b[0], 0.0, b[0], h, b[1])
          end
          od = c.own || c.decls
          ol = col_side_border(od, :left).try(&.[0]) || 0.0
          # the column's own left band hangs leftward OUTSIDE its box;
          # a literal border-left rides the lead cell instead (see
          # #render_table_row) — the band would double it
          unless od.keys.any?(&.starts_with?("border-left"))
            if (b = col_side_border(od, :left))
              band.call(x0 - b[0], 0.0, b[0], h, b[1])
            end
          end
          # top/bottom bands ride the grid's outer edges: a top band
          # spans UP from the grid (the box padding hosts it), a
          # bottom band DOWN from the rows' end — even over a
          # 0-height grid (the empty-cell corpus paints the line at
          # the table's top edge). The band's span crosses the box's
          # own side bands (the ref squares' corners); a literal
          # border-top rides the first row's cells — no band then.
          top_rides = od.keys.any?(&.starts_with?("border-top"))
          if !top_rides && (b = col_side_border(od, :top))
            band.call(x0 - ol, -b[0], x1 - x0 + ol, b[0], b[1])
          end
          if (b = col_side_border(od, :bottom))
            band.call(x0 - ol, h, x1 - x0 + ol, b[0], b[1])
          end
          # the group's borders paint at the SPAN's edges (its decls
          # ride every member — paint once, on the lead member): the
          # right/left bands hang outside the span's edge, the top/
          # bottom bands cross the span plus its side bands
          next unless c.lead && (g = c.group)
          gd = decl_map(g)
          j = i
          while j < cols.size && cols[j].group.same?(g)
            j += 1
          end
          gx1 = boxes[j - 1][2]
          gbl = col_side_border(gd, :left).try(&.[0]) || 0.0
          gbr = col_side_border(gd, :right).try(&.[0]) || 0.0
          if (b = col_side_border(gd, :right))
            band.call(gx1, 0.0, b[0], h, b[1])
          end
          unless c.decls.keys.any?(&.starts_with?("border-left"))
            if (b = col_side_border(gd, :left))
              band.call(x0 - b[0], 0.0, b[0], h, b[1])
            end
          end
          unless c.decls.keys.any?(&.starts_with?("border-top"))
            if (b = col_side_border(gd, :top))
              band.call(x0 - gbl, -b[0], gx1 - x0 + gbl + gbr, b[0], b[1])
            end
          end
          if (b = col_side_border(gd, :bottom))
            band.call(x0 - gbl, h, gx1 - x0 + gbl + gbr, b[0], b[1])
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

      # The collapsed winner width at the table's LEFT/RIGHT outer
      # edge (CSS 17.6.2 conflict resolution — the widest solid wins):
      # the edge column/colgroup's border against the edge cell's own.
      # Half of the winner insets the grid — the declared table width
      # spans the grid line centers (the border-applies-to squares).
      # The table's own border is no contender: it paints as the box
      # border outside the grid.
      private def collapse_edge_width(cols : Array(TableCol),
                                      rows : Array(TableRowRec),
                                      side : Symbol) : Float64
        w = 0.0
        c = side == :left ? cols.first? : cols.last?
        if c
          w = {w, col_side_border(c.decls, side).try(&.[0]) || 0.0}.max
        end
        row = rows.first?
        cell = side == :left ? row.try(&.cells.first?) : row.try(&.cells.last?)
        if cell
          w = {w, col_side_border(decl_map(cell.node), side).try(&.[0]) || 0.0}.max
        end
        w
      end

      # The col/colgroup-declared band widths at the table's outer
      # edges {left, right, top, bottom} — the collapsed box's padding
      # chrome (the bands paint fully outside the grid, see
      # #render_column_borders). A border owned by a cell bands not:
      # the cell paints it itself.
      private def collapse_edge_bands(cols : Array(TableCol)) : {Float64, Float64, Float64, Float64}
        return {0.0, 0.0, 0.0, 0.0} if cols.empty?
        # a group's declarations ride every member's merged `decls` —
        # the group's edge border IS the member column's edge border.
        # A LITERAL border-left/top rides the leading/first-row cells
        # instead (#render_table_row) — those paint INSIDE the grid,
        # the box hosts no band and no padding for them.
        fl = cols.first.decls
        bl = fl.keys.any?(&.starts_with?("border-left")) ? 0.0 :
          col_side_border(fl, :left).try(&.[0]) || 0.0
        br = col_side_border(cols.last.decls, :right).try(&.[0]) || 0.0
        bt = cols.max_of do |c|
          c.decls.keys.any?(&.starts_with?("border-top")) ? 0.0 :
            (col_side_border(c.decls, :top).try(&.[0]) || 0.0)
        end
        bb = cols.max_of { |c| col_side_border(c.decls, :bottom).try(&.[0]) || 0.0 }
        {bl, br, bt, bb}
      end

      private def collect_table(table : XML::Node,
                                kids : Array(XML::Node)? = nil) : {Array(RowSegment), Array(TableCol)}
        segments = [] of RowSegment
        cols = [] of TableCol
        parts = kids || table.children
        collect_cols(parts, cols)
        collect_table_rows(segments, parts, nil)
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
                                      table_hidden : Bool,
                                      overlay_cols : Set(Int32),
                                      spacing : Float64 = 0.0,
                                      cellpad : Float64? = nil,
                                      edge : Array(Float64) = Array(Float64).new(1, 0.0)) : Nil
        ri = 0
        segments.each do |seg|
          idx = (ri...(ri + seg.rows.size)).to_a
          # the group's `hidden` rides onto its rows (CSS collapsed
          # border conflict: hidden beats everything it touches)
          hidden = table_hidden ||
                   (collapse && seg.group ? border_hidden?(seg.group) : false)
          if (g = seg.group)
            t.div(style: sans_overflow(css_style(g))) do |gui|
              with_decls(g) do
                seg.rows.each_with_index do |row, k|
                  render_table_row(gui, row, placements[idx[k]],
                    rowh[idx[k]], colw, coldecls, col_starts, collapse,
                    hidden, ri + k == 0, overlay_cols, spacing, cellpad,
                    edge)
                end
              end
            end
          else
            seg.rows.each_with_index do |row, k|
              render_table_row(t, row, placements[idx[k]],
                rowh[idx[k]], colw, coldecls, col_starts, collapse,
                hidden, ri + k == 0, overlay_cols, spacing, cellpad,
                edge)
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
                                   first_row : Bool = false,
                                   overlay_cols : Set(Int32) = Set(Int32).new,
                                   spacing : Float64 = 0.0,
                                   cellpad : Float64? = nil,
                                   edge : Array(Float64) = Array(Float64).new(1, 0.0)) : Nil
        style = row.node ? sans_overflow(css_style(row.node.not_nil!)) : nil
        style = append_decl(style, "height", px(rh)) if rh
        # the row spacing (CSS `border-spacing`'s vertical axis): the
        # table box's top padding covers the first row's edge
        if spacing > 0.0 && !first_row
          style = append_decl(style, "margin-top", px(spacing))
        end
        hidden ||= collapse && row.node ? border_hidden?(row.node.not_nil!) : false
        ui.div(style: style) do |rui|
          if row.node
            with_decls(row.node.not_nil!) do
              render_cells(rui, placed, rh, colw, coldecls, col_starts,
                collapse, hidden, first_row, overlay_cols, spacing, cellpad,
                edge)
            end
          else
            render_cells(rui, placed, rh, colw, coldecls, col_starts,
              collapse, hidden, first_row, overlay_cols, spacing, cellpad,
              edge)
          end
        end
      end

      private def render_cells(ui : Ui,
                               placed : Array(Tuple(TableCell, Int32)),
                               rh : Float64?, colw : Array(Float64?),
                               coldecls : Array(Hash(String, String)),
                               col_starts : Set(Int32),
                               collapse : Bool, hidden : Bool,
                               first_row : Bool = false,
                               overlay_cols : Set(Int32) = Set(Int32).new,
                               spacing : Float64 = 0.0,
                               cellpad : Float64? = nil,
                               edge : Array(Float64) = Array(Float64).new(1, 0.0)) : Nil
        # a flex row, not a wrapping horizontal: the CSS table has no
        # inter-column gap (a horizontal row's item_spacing.x would
        # drive the cells apart)
        ui.flex(direction: :row, wrap: :nowrap) do
          first_cell = true
          placed.each do |cell, ci|
            w = cell.colspan.times.sum do |k|
              (ci + k < colw.size ? colw[ci + k] : nil) || 0.0
            end
            style = css_style(cell.node)
            decls = decl_map(cell.node)
            # the assigned column width is the cell's BORDER-BOX in the
            # separate-borders model: the cell's own horizontal borders
            # and padding ride inside it (CSS content-box cell — the
            # browser's column width model). The collapsed-borders
            # model paints the shared edges as bands over the grid —
            # the column width stays the cell's content box (the
            # engine's collapse geometry, tuned by the WPT collapse
            # corpus)
            unless collapse
              # the flex cell's declared width hosts its PADDING (the
              # padding insets the content inside the declared width);
              # its own horizontal BORDERS ride outside the declaration
              # — the column width is the border-box (the browser's
              # column width model). Collapse keeps the legacy
              # content-box math: the collapsed edges paint as bands
              # over the grid (tuned by the WPT collapse corpus)
              w = (w - cell_border_h(decls)).clamp(0.0, w)
              # the UA sheet's `td, th {padding: 1px}` — a TAG rule (a
              # display:table-cell div gets none), the `cellpadding`
              # attribute rides over it; an author padding declaration
              # (shorthand or longhand) wins over both
              unless decls.keys.any?(&.starts_with?("padding")) ||
                     !{"td", "th"}.includes?(cell.node.name.downcase)
                style = append_decl(style, "padding", px(cellpad || 1.0))
              end
            end
            unless {"background", "background-color",
                    "background-image"}.any? { |k| decls.has_key?(k) }
              # a column's background paints the cells of its span
              # that spell none of their own (the CSS paint order) —
              # every background declaration rides along; a column
              # whose span box carries the overlay skips it (the image
              # paints once over the whole span, not per cell)
              cd = ci < coldecls.size ? coldecls[ci] : {} of String => String
              cd.each do |k, v|
                if k.starts_with?("background") && !overlay_cols.includes?(ci)
                  style = append_decl(style, k, v)
                end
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
            # the cell spacing (CSS `border-spacing`'s horizontal
            # axis): a margin on every cell but the row's first (the
            # table box's left padding covers the leading edge)
            if spacing > 0.0 && !first_cell
              style = append_decl(style, "margin-left", px(spacing))
            end
            # a collapsed interior band opens a gap between the cells
            # (each side insets half the border) — the flex row skips
            # it so the band paints into empty space, not over a cell
            if collapse && ci > 0 && ci < edge.size && edge[ci] > 0.0
              style = append_decl(style, "margin-left", px(edge[ci]))
            end
            style = append_decl(style, "width", px(w))
            # CSS cell content height: the row height minus the
            # cell's own vertical borders (border-spacing 0) — for the
            # row-assigned fill only. A cell's OWN `height` is a
            # content-box minimum (CSS 17.5.3): the cell keeps it and
            # the row grows around it (a 96px cell with 4px borders is
            # 96 content + 8 chrome = 104 tall, not 88+8).
            if rh && decls["height"]?.nil?
              pad_v = collapse ? 0.0 : cell_pad_v(decls, cell.node, cellpad)
              style = append_decl(style, "height",
                px(rh - cell_border_v(decls) - pad_v))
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
              with_first_letter(cell.node) do
                with_first_line(cell.node) do
                  with_decls(cell.node) do
                    walk_children(c, cell.node)
                  end
                end
              end
            end
            first_cell = false
          end
        end
      end

      # A whole px number as a declaration value.
      private def px(v : Float64) : String
        "#{v.round}px"
      end

      # CSS: `overflow` applies to block containers only — a table row
      # group / row box never clips its content (the WPT ui/overflow-
      # applies-to corpus: `overflow: hidden` declared on the
      # structural boxes must be a no-op while the table box itself
      # still clips).
      private def sans_overflow(style : String?) : String?
        return style if style.nil?
        filtered = Html.declarations(style)
          .reject { |k, _| k == "overflow" }
          .map { |k, v| "#{k}: #{v}" }.join("; ")
        filtered.empty? ? nil : filtered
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
      # — tables collapse no margins; `p`/`pre` carry the UA `1em`
      # through their own reserve, not a declaration). nil when
      # the box opens with inline content or a non-collapsible child.
      # `Ui#box(first_margin_top:)` folds it into the box's leading
      # margin (the max), so nothing applies inside the border box.
      private def first_child_margin_top(node : XML::Node, ui : Ui? = nil,
                                         ua_em : Float64? = nil) : Float64?
        # the UA `1em` p reserve defaults to the ambient font size —
        # every nesting level folds the same UA margin (the body call
        # spells it explicitly, the plain block levels pick it up)
        ua_em ||= ui.try(&.style.font_size)
        node.children.each do |c|
          next if skip_node?(c)
          d = display_of(c)
          return nil unless d == "block"
          # an out-of-flow child (`float`) is no margin-collapse
          # partner (CSS: the collapse runs with the first IN-FLOW
          # block child — the scan continues past it)
          next if decl_map(c)["float"]?.try { |v| v.strip.downcase != "none" }
          decls = decl_map(c)
          own = if {"p", "pre"}.includes?(c.name.downcase)
            # the UA `1em` paragraph/pre margin survives an author
            # margin that doesn't spell the top side (`p { margin-
            # bottom: … }` — the top reserve still collapses with the
            # parent's own, CSS: the UA sheet under the author cascade)
            if (v = decls["margin-top"]?)
              # font-relative margins (`margin: 1em 0`) resolve against
              # the child's computed font (see #font_len_px); the
              # ui-less spelling keeps the px-only historical parse
              ui ? (font_len_px(v, ui) || 0.0) :
                  (Html.css_margin_len(v) || 0.0)
            elsif (v = decls["margin"]?)
              box = ui ? Html.margin_box(v, ui, computed_font_size(ui, nil)) :
                         Html.margin_box(v)
              box.try(&.top) ||
                (ui && (tok = v.split[0]?) ? (font_len_px(tok, ui) || 0.0) : 0.0)
            else
              ua_em
            end
          elsif (v = decls["margin-top"]?)
            ui ? (font_len_px(v, ui) || 0.0) : (Html.css_margin_len(v) || 0.0)
          elsif (v = decls["margin"]?)
            box = ui ? Html.margin_box(v, ui, computed_font_size(ui, nil)) :
                       Html.margin_box(v)
            box.try(&.top) ||
              (ui && (tok = v.split[0]?) ? (font_len_px(tok, ui) || 0.0) : 0.0)
          else
            0.0
          end
          # the adjoining fold (CSS 8.3.1): the child's own top margin
          # collapses further with its first block child's — the max
          # lifts to the outermost border box (`body > div > p`)
          if top_margins_adjoining?(decls)
            inner = first_child_margin_top(c, ui, ua_em)
            own = {own || 0.0, inner || 0.0}.max if inner
          end
          return own
        end
        nil
      end

      # Whether the element's top margin stays ADJOINING its first
      # child's top margin: nothing separates them — no top
      # padding/border, no BFC-establishing overflow/position. The
      # block-display and float gates live in the caller.
      private def top_margins_adjoining?(decls : Hash(String, String)) : Bool
        ov = decls["overflow"]?
        return false if ov && ov.strip.downcase != "visible"
        pos = decls["position"]?
        return false if pos && {"absolute", "fixed", "sticky"}.includes?(
          pos.strip.downcase)
        # a top padding separates (a zero one doesn't — adjoining
        # margins need no border/padding in between); the px-only
        # length parse stands in for the font-resolved one (the
        # collapse gate only cares about zero vs non-zero)
        if (v = decls["padding-top"]?) ||
           (v = decls["padding"]?.try { |s| s.split[0]? })
          return false if (px = Html.css_margin_len(v)) && px > 0
        end
        # a top border separates when its declaration turns a style on
        ["border-top", "border"].each do |k|
          next unless (v = decls[k]?)
          return false if v.split.any? { |t|
            Html::BORDER_STYLE_KEYWORDS.includes?(t.downcase) }
        end
        true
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
      # ── CSS z-index / paint order (the flat-layer approximation) ───

      # The CSS paint steps flatten onto the integer layer axis above
      # `DOC_BASE_Z` (the app's panel fill sits at 0, the document
      # canvas at 1): in-flow block content owns the ambient band
      # (DOC_BASE_Z), floats one band above (the `z-index: DOC_BASE_Z`
      # the float path appends — Appendix E paints floats after the
      # flow's block backgrounds), inline content two above
      # (#flush_inline's +2 bracket — inline paints above floats
      # REGARDLESS of tree order), and positioned elements above
      # both: `auto` lifts into the positioned band (`zarg`
      # DOC_BASE_Z+2 → layer DOC_BASE_Z+3), an explicit `0` shares it
      # (tree order decides, CSS step 6), a positive n paints at
      # DOC_BASE_Z+3+n (above floats/inline/auto/0 — step 7), and a
      # negative n interpolates into the gap between the canvas (1)
      # and the ambient (DOC_BASE_Z), order preserved (step 2) UNLESS
      # a stacking context holds it: then it paints just above that
      # context's background (its layer — tree order puts it after
      # the context's own paint).

      # The element's engine `z:` argument and the layer its own
      # stacking context paints at: {zarg, ctx_layer} — ctx_layer nil
      # when the element opens none. `force_positioned` covers the
      # float path (out-of-flow by construction, its declarations
      # never spell `position`). An invalid z-index value (`2.5`)
      # drops the declaration (CSS parsing rules) — reads as auto.
      private def z_overlays(node : XML::Node,
                             force_positioned : Bool = false) : {Int32?, Int32?}
        d = decl_map(node)
        zv = d["z-index"]?
        pos = d["position"]?.try(&.strip.downcase)
        positioned = force_positioned ||
                     {"relative", "absolute", "fixed"}.includes?(pos)
        return {nil, nil} unless positioned
        raw : Int32? = nil
        if zv
          v = zv.strip.downcase
          if v =~ /^[+-]?\d+$/
            raw = v.to_i64.clamp(Int32::MIN.to_i64 + 1,
              Int32::MAX.to_i64 - 3).to_i32
          end
        end
        if raw.nil?
          # `auto`: every positioned element lifts into the positioned
          # band — CSS step 8 paints the z-auto/0 positioned descendants
          # as ONE tree-ordered group above floats/inline, so a later
          # `relative` sibling covers an earlier `absolute` one and
          # neither sinks under the flow's inline content
          # (background-intrinsic-001: `.control` absolute, then `.test`
          # relative — the test's bg image paints over the control). The
          # lift stays element-scoped (#box scopes it to the chrome).
          return {DOC_BASE_Z + 2, nil}
        end
        if raw >= 0
          # Int64 math: DOC_BASE_Z + a large raw z overflows Int32
          # before any clamp could run
          layer = raw.zero? ? DOC_BASE_Z + 3 : (DOC_BASE_Z.to_i64 + 3 + raw)
            .clamp(Int32::MIN.to_i64, Int32::MAX.to_i64 - 1).to_i32
          return {layer - 1, layer}
        end
        ctx = @z_ctx.last
        return {neg_z_layer(raw) - 1, nil} if ctx == 1
        {ctx - 1, nil}
      end

      # The paint layer of a ROOT-context negative z-index: linear
      # interpolation of the raw CSS value's Int32 span into the gap
      # (canvas 1, ambient DOC_BASE_Z) — order preserved, distinct
      # values stay distinct (Int64 math, the product fits: the
      # numerator ≤ 2^31 × DOC_BASE_Z < 2^61).
      private def neg_z_layer(raw : Int32) : Int32
        t = raw.to_i64 + Int32::MAX.to_i64
        span = DOC_BASE_Z - 4
        (2 + t * span // (Int32::MAX.to_i64 - 1)).to_i32
      end

      # The element's z handling around a subtree render: appends the
      # mapped `z-index` to the style string (the box parse reads it
      # 1:1) and opens the element's stacking context for the walk
      # (yield receives the finished style).
      private def z_style(node : XML::Node, st : String?,
                          force_positioned : Bool = false, &) : Nil
        zarg, ctx = z_overlays(node, force_positioned)
        st = append_decl(st, "z-index", zarg.to_s) if zarg
        @z_ctx.push(ctx) if ctx
        yield st
        @z_ctx.pop if ctx
      end

      # The Nth side of a CSS `margin` shorthand value (0=top, 1=right,
      # 2=bottom, 3=left; 1-4 tokens — the missing sides mirror per
      # CSS §8.3: 3 tokens → right = left, 4 spell all sides). nil
      # when the value is absent.
      private def margin_shorthand_side(val : String?, idx : Int32) : String?
        return nil unless val
        toks = val.split
        case toks.size
        when 1 then toks[0]
        when 2 then idx.odd? ? toks[1] : toks[0]
        when 3 then idx == 1 ? toks[1] : (idx == 3 ? toks[1] : toks[idx % 2])
        else        toks[idx]?
        end
      end

      # The element's text content, whitespace-collapsed (the
      # shrink-wrap measurement input).
      private def collect_text(node : XML::Node, b : IO) : Nil
        node.children.each do |c|
          next if skip_node?(c) || display_of(c) == "none"
          if c.text? || c.type.cdata_section_node?
            t = norm(c.content)
            b << t unless t.empty?
          elsif c.element?
            collect_text(c, b)
          end
        end
      end

      private def render_float(ui : Ui, node : XML::Node, st : String?,
                               side : Symbol = :right,
                               pen_x : Float64? = nil,
                               body : Symbol = :children) : Nil
        decls = decl_map(node)
        ui.flush_flow_gap
        top = ui.cursor.y
        # the settle pass: the band needs the width the float's box
        # actually painted last frame (the shrink-wrap truth — text
        # estimates miss replaced content, the img-body floats) BEFORE
        # the placement decisions below
        painted = @float_painted[node.object_id]?
        # the float's own leading margin rides its static position
        # (CSS §9.5.1: a negative margin-top lifts the border box
        # above the would-be flow slot — the stack-floats trick). The
        # `margin` shorthand (1-4 tokens, top/right/bottom/left) and
        # the longhand both feed it.
        mt = decls["margin-top"]? ||
             margin_shorthand_side(decls["margin"]?, 0)
        mt_v = mt.try { |v| font_len_px(v, ui) } || 0.0
        mb_v = (decls["margin-bottom"]? ||
                margin_shorthand_side(decls["margin"]?, 2))
          .try { |v| font_len_px(v, ui) } || 0.0
        top += mt_v
        # the float's own extents resolve against the element's
        # COMPUTED font (the walk chain — `5em` inside a `font: 20px
        # Ahem` container is 100px, not the root default)
        w = font_len_px(css_prop(node, "width") || "", ui) || 0.0
        h = font_len_px(css_prop(node, "height") || "", ui) || 0.0
        ml = decls["margin-left"]?.try { |v| font_len_px(v, ui) } ||
             margin_shorthand_side(decls["margin"]?, 3)
               .try { |v| font_len_px(v, ui) } || 0.0
        mr = decls["margin-right"]?.try { |v| font_len_px(v, ui) } ||
             margin_shorthand_side(decls["margin"]?, 1)
               .try { |v| font_len_px(v, ui) } || 0.0
        # CSS 10.3.5: an auto-width float SHRINK-WRAPS its content —
        # the unwrapped text run measured at the float's computed font
        # (the band stack needs the box width before the paint; the
        # floats corpus spells short words side by side)
        if w <= 0.0
          size = font_len_px(css_prop(node, "font-size") || "", ui) ||
                 computed_font_size(ui, css_family(css_prop(node,
                   "font-family") || ""))
          txt = String.build do |b|
            collect_text(node, b)
          end
          unless txt.empty?
            w = ui.fonts.measure_cached(txt, size).x
            {"padding-left", "padding-right", "border-left-width",
             "border-right-width"}.each do |k|
              w += decls[k]?.try { |v| font_len_px(v, ui) } || 0.0
            end
          end
        end
        # CSS 10.6.2: an auto-HEIGHT float shrink-wraps its content —
        # the one-line estimate at the computed font (the band stack
        # needs a real height: a 0-height band overlaps nothing, so
        # the next same-side float stacks ON the last one instead of
        # beside it — the c414-flt-fit corpus). The settled painted
        # width wins over the estimate (the img-body floats: the text
        # measure sees nothing).
        if h <= 0.0
          size = font_len_px(css_prop(node, "font-size") || "", ui) ||
                 computed_font_size(ui, css_family(css_prop(node,
                   "font-family") || ""))
          h = size * 1.3
          {"padding-top", "padding-bottom", "border-top-width",
           "border-bottom-width"}.each do |k|
            h += decls[k]?.try { |v| font_len_px(v, ui) } || 0.0
          end
        end
        w = painted.try(&.x) || w
        # the band height rides the settled painted height too (an
        # img-body float is 100px tall — the text estimate sees one
        # 1.3em line, the band would end 80px early and the sunk
        # floats' rows would mis-clear)
        painted_h = painted.try(&.y)
        # the float's outer box pins to its side of the containing
        # block (CSS §9.5.1), stacked against earlier SAME-side floats
        # it would overlap (floats may not overlap each other)
        # CSS 10.3.2/10.6.2: a replaced element with auto extents uses
        # its intrinsic size — iframe has none in this engine, so it
        # takes the DEFAULT OBJECT SIZE 300x150 (the float-replaced
        # corpus: the 2:1 rectangle ≤ 150px)
        if node.name.downcase == "iframe"
          w = 300.0 if w <= 0.0
          h = 150.0 if h <= 0.0
        end
        # the band/placement run on the float's OUTER boxes: a declared
        # `width` is the CONTENT extent — padding and border ride
        # outside it (`div p {width: 7em; padding: 0.25em; border}` —
        # the band needs the full margin-box footprint, CSS 10.3.5)
        bp = Html::BoxParams.new
        Html.box_style(css_style(node) || "", bp, ui)
        pad_h = bp.css_padding.try { |p| p.left + p.right } || 0.0
        border_on = bp.style_on || bp.side_styles.any? { |_, v| v }
        border_h = {"left", "right"}.sum do |sd|
          bp.side_widths[sd]? ||
            (border_on ? (bp.stroke_width || 3.0) : 0.0)
        end
        declared_w = font_len_px(css_prop(node, "width") || "", ui) || 0.0
        w = if declared_w > 0.0
          declared_w + pad_h + border_h
        else
          painted.try(&.x) || w # the shrink-wrap estimate carries pad+border
        end
        fleft = 0.0
        fright = 0.0
        if side == :right
          # the right edge caps at earlier RIGHT floats' left edge —
          # LEFT floats bound the right float from BELOW its right
          # edge (its left edge must clear their right edge, CSS
          # §9.5.1 — capping at a left band's left edge pushed the box
          # off-canvas, the c414-flt-fit-002 corpus)
          outer_right = ui.max_rect.right
          @float_bands.each do |band|
            next unless band.side == :right
            if top - mt_v < band.bottom && (top + h + mb_v) > band.top
              outer_right = {outer_right, band.left}.min
            end
          end
          # `fleft` — the float's MARGIN-box left edge (the style pins
          # the margin box, placed_box insets the element's margins)
          fleft = outer_right - w - ml - mr
          # the LEFT floats it would overlap bound it from the left:
          # no horizontal room beside them → the float sinks below
          # (its top only sinks, like the left-branch rule)
          if !pen_x
            while true
              floor = ui.max_rect.left
              @float_bands.each do |band|
                next unless band.side == :left
                if top - mt_v < band.bottom && (top + h + mb_v) > band.top
                  floor = {floor, band.right}.max
                end
              end
              break if fleft + ml >= floor
              sink = top
              @float_bands.each do |band|
                sink = {sink, band.bottom}.max if top - mt_v < band.bottom &&
                                              band.top < top + h + mb_v
              end
              break if sink <= top
              top = sink + mt_v
              outer_right = ui.max_rect.right
              @float_bands.each do |band|
                next unless band.side == :right
                if top - mt_v < band.bottom && (top + h + mb_v) > band.top
                  outer_right = {outer_right, band.left}.min
                end
              end
              fleft = outer_right - w - ml - mr
            end
          end
        else
          outer_left = ui.max_rect.left
          @float_bands.each do |band|
            next unless band.side == :left
            if top - mt_v < band.bottom && (top + h + mb_v) > band.top
              outer_left = {outer_left, band.right}.max
            end
          end
          # A float mid-line (the inline path passes the pen): CSS
          # §9.5.1 — the box may not overlap the inline content already
          # on the line box, so its left edge starts at the pen (the
          # would-be flow slot), never left of it; an earlier float it
          # would overlap pushes it further right.
          fleft = pen_x ? {pen_x, outer_left}.max : outer_left
          # CSS §9.5.1 placement (block floats): the candidate may not
          # overlap ANY earlier float's border box (left AND right
          # floats — the c414-flt-fit-002 corpus: A3 beside A1 would
          # cross the B2 right float's band → row 2) and must fit the
          # containing block's width (the c414-flt-fit corpus: three
          # 5em floats in a 14em container — the third lands one line
          # down). Each violation sinks the float ONE row step (the
          # nearest band bottom); the re-tests repeat — sinking can
          # open neither room nor new overlaps until a clear row.
          if !pen_x
            while true
              changed = false
              while fleft + w + ml + mr > ui.max_rect.right
                sink = nil
                @float_bands.each do |band|
                  next unless band.side == :left
                  b = band.bottom
                  next unless top - mt_v < b && b > top
                  sink = b if sink.nil? || b < sink
                end
                break if sink.nil?
                top = sink + mt_v
                outer_left = ui.max_rect.left
                @float_bands.each do |band|
                  next unless band.side == :left
                  if top - mt_v < band.bottom && (top + h + mb_v) > band.top
                    outer_left = {outer_left, band.right}.max
                  end
                end
                fleft = outer_left
                changed = true
              end
              hit = false
              @float_bands.each do |band|
                next unless top < band.bord_bottom &&
                            (top + h) > band.bord_top
                next unless fleft + ml < band.bord_right &&
                            fleft + ml + w > band.bord_left
                hit = true
                break
              end
              if hit
                sink = nil
                @float_bands.each do |band|
                  next unless top - mt_v < band.bottom &&
                              (top + h + mb_v) > band.top
                  b = band.bottom
                  next unless b > top
                  sink = b if sink.nil? || b < sink
                end
                unless sink.nil?
                  top = sink + mt_v
                  outer_left = ui.max_rect.left
                  @float_bands.each do |band|
                    next unless band.side == :left
                    if top - mt_v < band.bottom &&
                       (top + h + mb_v) > band.top
                      outer_left = {outer_left, band.right}.max
                    end
                  end
                  fleft = outer_left
                  changed = true
                end
              end
              break unless changed
            end
          end
        end
        band_h = painted_h || h
        # the band spans the MARGIN box as-is — a negative vertical
        # margin folds the outer edge INSIDE the border box (the
        # stack-floats trick, `margin-bottom: -5em`), the band goes
        # degenerate and the line boxes beside the float STOP
        # shortening: the in-flow content flows UNDER the float and
        # paints above it (CSS 9.5 + App E, the stack-floats corpus)
        @float_bands << FloatBand.new(fleft, fleft + w + ml + mr,
          top - mt_v, top + band_h + mb_v, side,
          fleft + ml, fleft + ml + w, top, top + band_h)
        # The style pins the float's MARGIN box (placed_box insets the
        # anchored sides by the element's own margins — the same CSS
        # 10.3.7 contract as every out-of-flow box): `fleft` is the
        # margin-box left edge in both branches, `top - mt` the
        # margin-box top (the leading margin rides outside the border
        # box, CSS §9.5.1 — negative margin-top lifts the border box).
        style = Html.declarations(css_lengths_px(st, ui) || "")
          .reject { |k, _| k == "float" }
          .map { |k, v| "#{k}: #{v}" }.join("; ")
        # an EMPTY float (the replaced-iframe kind: no body to shrink
        # against) pins to its computed size — the auto extents would
        # hug nothing (a 0x0 box) and the border would paint as a
        # stray 6x6 ring (CSS 10.3.2: the default object size rides
        # the computed w/h above)
        if node.children.empty?
          # an EMPTY float (the replaced-iframe kind: no body to frame)
          # paints as the bare placeholder WITHOUT chrome — the border
          # around a 0x0 body pokes a red sliver past the following
          # positioned cover (the engine paints floats above z-auto
          # positioned boxes, unlike the browser's Appendix E order)
          style = Html.declarations(style)
            .reject { |k, _| k.starts_with?("border") }
            .map { |k, v| "#{k}: #{v}" }.join("; ")
          style = append_decl(style, "width", px(w))
          style = append_decl(style, "height", px(h))
        end
        style = append_decl(style, "position", "absolute")
        # the offsets: CB-RELATIVE (CSS 10.6.3 absolute box: the static
        # position inside the containing block's padding box) when a
        # positioned ancestor carries the CB (@z_ctx > 1 — the walk
        # Ui's region IS that padding box; the float-replaced corpus:
        # the float's box must coincide with the following positioned
        # cover's border box), document-absolute otherwise (the CB =
        # the ICB, whose padding box sits at (0, 0))
        cb_rel = @z_ctx.size > 1
        # An INLINE float (the pen path) keeps the EXACT line top: the
        # line box's y is often fractional (the ~1.2 line-height pitch)
        # and the row text renders at that fraction — a rounded float
        # top would drop its content a whole px below the line's
        # glyphs (floats-036/float-applies-to-008). The BLOCK path
        # keeps the same fraction now too: the flow slot itself is
        # fractional (the border/padding stack), and rounding it moved
        # the float's line a sub-pixel off the neighboring table row
        # (the c414-flt-fit corpus).
        place = ->(v : Float64) { "#{v}px" }
        style = append_decl(style, "left",
          place.call(cb_rel ? fleft - ui.max_rect.left : fleft))
        style = append_decl(style, "top",
          place.call(top - (mt.try { |v| font_len_px(v, ui) } || 0.0) -
            (cb_rel ? ui.max_rect.top : 0.0)))
        with_decls(node) do
          if decls.has_key?("z-index")
            # an explicit z-index maps through the positioned path
            # (a positive value lifts past the positioned band, a
            # negative one sinks per its stacking context)
            z_style(node, style, force_positioned: true) do |zst|
              rect = nil
              @float_depth += 1
              begin
                rect = ui.div(style: zst) do |f|
                  render_float_body(f, node, st, body)
                end
              ensure
                @float_depth -= 1
              end
              @float_painted[node.object_id] = Vec2.new(rect.width,
                rect.height) if rect
            end
          else
            # the float band: one above the flow's block backgrounds,
            # under the positioned band and the inline bracket (CSS
            # paint order, Appendix E)
            style = append_decl(style, "z-index", DOC_BASE_Z.to_s)
            rect = nil
            @float_depth += 1
            begin
              rect = ui.div(style: style) do |f|
                render_float_body(f, node, st, body)
              end
            ensure
              @float_depth -= 1
            end
            if ENV["EGUI_DBG"]?
              Egui::Log.warn("FLOATRECT node=#{node.name} style=#{style.inspect} rect=#{rect.inspect}")
            end
            @float_painted[node.object_id] = Vec2.new(rect.width,
              rect.height) if rect
          end
        end
        # The line box flows BESIDE the float (CSS §9.5): a left float
        # on the current line shortens the line — the following inline
        # content starts at the float's outer (margin-box) right edge,
        # like the would-be flow slot the box vacated.
        if pen_x && side == :left
          ui.cursor = Pos2.new(fleft + w + ml + mr, ui.cursor.y)
        end
      end

      # The float box's content: the walk (the default), or the table
      # slicing for a floated table/inline-table — the CSS table box
      # keeps its model under 'float' (§9.7), the plain walk would
      # stack the rows' cells vertically (float-applies-to-013/014).
      private def render_float_body(ui : Ui, node : XML::Node,
                                    st : String?, body : Symbol) : Nil
        if body == :table
          render_table(ui, node, st)
        else
          with_first_letter(node) do
            with_first_line(node) { walk_children(ui, node) }
          end
        end
      end

      # The per-column floor widths (px): the widest cell border-box
      # extent in the column — the CSS min-content column width for
      # content-free cells (their borders are the only extent). A
      # colspan spreads its border extent evenly over the span.
      private def column_mins(rows : Array(TableRowRec),
                              ncols : Int32,
                              cellpad : Float64? = nil) : Array(Float64)
        mins = Array(Float64).new(ncols, 0.0)
        rows.each do |r|
          r.cells.each do |cell|
            d = decl_map(cell.node)
            ext = cell_border_h(d) + cell_pad_h(d, cell.node, cellpad)
            next if ext <= 0.0
            cs = cell.colspan.clamp(1, ncols)
            share = ext / cs
            cs.times do |k|
              col = cell_start(r, cell) + k
              # the widest border-box in the column is its floor
              mins[col] = {mins[col], share}.max if col < ncols
            end
          end
        end
        mins
      end

      # A cell's first column index in its row's placement order
      # (colspans before it consume columns left-to-right).
      private def cell_start(row : TableRowRec, cell : TableCell) : Int32
        idx = 0
        row.cells.each do |c|
          return idx if c == cell
          idx += c.colspan
        end
        idx
      end

      # The header/footer band of a row-group node: -1 a header group
      # (renders before all rows), 1 a footer group (after), 0 an
      # ordinary group or an anonymous segment (see #render_table).
      private def group_band(group : XML::Node) : Int32
        name = group.name.downcase
        d = display_of(group)
        return -1 if name == "thead" || d == "table-header-group"
        return 1 if name == "tfoot" || d == "table-footer-group"
        0
      end

      # The columns' preferred widths (CSS 17.5.2 max-content): each
      # cell's unwrapped content measure plus its horizontal chrome —
      # text on one line at the cell's font, inline children summed,
      # block children's max, a nested table at its own preferred
      # width. A colspan cell splits its share evenly over its span
      # (the equal-share distribution; the hint/fill paths handle the
      # spanning corpora).
      private def column_maxs(rows : Array(TableRowRec), ncols : Int32,
                              cellpad : Float64?, ui : Ui) : Array(Float64)
        maxs = Array(Float64).new(ncols, 0.0)
        rows.each do |r|
          r.cells.each do |cell|
            d = decl_map(cell.node)
            ext = cell_border_h(d) + cell_pad_h(d, cell.node, cellpad)
            cs = cell.colspan.clamp(1, ncols)
            share = (box_max_content(cell.node, ui) + ext) / cs
            cs.times do |k|
              col = cell_start(r, cell) + k
              maxs[col] = {maxs[col], share}.max if col < ncols
            end
          end
        end
        maxs
      end

      # An element's max-content width (the CSS preferred-width
      # recursion): inline-level children sum along the line,
      # block-level children take the max.
      private def box_max_content(node : XML::Node, ui : Ui) : Float64
        kids = node.children.reject do |c|
          skip_node?(c) || (c.element? && display_of(c) == "none")
        end
        return 0.0 if kids.empty?
        if kids.all? { |c| !c.element? || inline_level?(c) }
          kids.sum { |c| inline_max_width(c, ui) }
        else
          kids.map { |c| c.element? ? box_max_content(c, ui) : 0.0 }.max
        end
      end

      # Inline-level for the preferred-width recursion: everything but
      # the block spellings (`inline-table` is atomic inline-level).
      private def inline_level?(node : XML::Node) : Bool
        return true unless node.element?
        d = display_of(node)
        d != "block" && !(TABLE_DISPLAYS.includes?(d) && d != "inline-table")
      end

      private def inline_max_width(node : XML::Node, ui : Ui) : Float64
        unless node.element?
          parent = node.parent
          fonts = parent && parent.element? ? fonts_for_element(parent, ui, ui.fonts) : ui.fonts
          fs = parent && parent.element? ? element_font_size(parent, ui, fonts) : ui.style.font_size
          # `pre` (and a declared `white-space: pre*`) measures its
          # LONGEST LINE — white space is preserved there, the
          # collapsed-unwrapped measure would read the whole content as
          # one word (the block-in-inline-007 corpus: the pre cells'
          # preferred width is one letter, not "A B C D E F G")
          pre_like = parent && parent.element? &&
                     (parent.name.downcase == "pre" ||
                      (css_prop(parent, "white-space") || "")
                        .strip.downcase.starts_with?("pre"))
          if pre_like
            return node.content.split('\n').max_of do |line|
              fonts.measure_cached(line, fs).x
            end
          end
          txt = norm(node.content)
          return 0.0 if txt.empty?
          return fonts.measure_cached(txt, fs).x
        end
        return 0.0 if display_of(node) == "none"
        case node.name.downcase
        when "br"
          return 0.0
        when "img"
          w = html_img_length(node["width"]?, ui.available_width) ||
              font_len_px(css_prop(node, "width") || "", ui) ||
              html_img_length(css_prop(node, "width"), ui.available_width) ||
              line_img_width(ui, node)
          return w
        end
        d = display_of(node)
        if d == "table" || d == "inline-table"
          return nested_table_pref(node, ui) + elem_chrome_h(node)
        end
        kids = node.children.reject do |c|
          skip_node?(c) || (c.element? && display_of(c) == "none")
        end
        inner = if kids.all? { |c| !c.element? || inline_level?(c) }
          kids.sum { |c| inline_max_width(c, ui) }
        else
          kids.map { |c| c.element? ? box_max_content(c, ui) : 0.0 }.max
        end
        inner + elem_chrome_h(node)
      end

      # The element's own horizontal chrome (padding + border) from its
      # declarations — the preferred-width add-on around the content.
      private def elem_chrome_h(node : XML::Node) : Float64
        d = decl_map(node)
        cell_pad_h(d, node) + cell_border_h(d)
      end

      # A nested table's preferred width: the widest row's cell content
      # sum plus chrome, with the border-spacing between the columns.
      private def nested_table_pref(node : XML::Node, ui : Ui) : Float64
        segments, cols = collect_table(node)
        rows = segments.flat_map(&.rows)
        return 0.0 if rows.empty?
        ncols = {rows.map { |r| r.cells.sum(&.colspan) }.max || 1,
                 cols.sum(&.span)}.max
        cellpad = node["cellpadding"]?.try(&.to_f64?)
        w = rows.max_of do |r|
          r.cells.sum do |c|
            box_max_content(c.node, ui) + elem_chrome_h(c.node) +
              cell_pad_h(decl_map(c.node), c.node, cellpad)
          end
        end
        w + table_spacing(node) * (ncols - 1)
      end

      # The cell's horizontal border extent (left+right) — see
      # #cell_border_v for the declaration grammar.
      private def cell_border_h(decls : Hash(String, String)) : Float64
        {"left", "right"}.sum do |side|
          none_style = false
          styled = false
          w : Float64? = nil
          if (v = decls["border-#{side}-width"]?)
            w = border_len(v)
          end
          if (v = decls["border-#{side}-style"]?)
            none_style = {"none", "hidden"}.includes?(v.strip.downcase)
            styled = !none_style
          end
          if w.nil? && (v = decls["border-#{side}"]?)
            # the per-side shorthand (`border-right: green solid 60px`)
            toks = v.split.map(&.downcase)
            w = toks.map { |t| border_len(t) }.compact.first?
            none_style ||= toks.includes?("none") || toks.includes?("hidden")
            styled ||= toks.any? { |t| BORDER_STYLE_VALUES.includes?(t) }
          end
          if w.nil? && (v = decls["border-width"]?)
            # 1-4 values: `all`, `tb lr`, `top lr bottom`, `t r b l`
            toks = v.split
            idx = {"left" => 1, "right" => 3}[side]?
            vi = toks.size >= 2 ? (idx || 0) : 0
            vi = 0 if toks.size == 2 && side == "right" # `tb lr` → lr
            w = toks[vi]?.try { |t| border_len(t) }
          end
          if (v = decls["border"]?)
            toks = v.split.map(&.downcase)
            w ||= toks.map { |t| border_len(t) }.compact.first?
            none_style ||= toks.includes?("none") ||
                           toks.includes?("hidden")
            styled ||= toks.any? { |t| BORDER_STYLE_VALUES.includes?(t) }
          end
          # CSS: a styled side with no width token is `medium` (the
          # initial border-width — the box paint path's own default,
          # `border: solid black` reserves 3px per side)
          none_style ? 0.0 : w || (styled ? 3.0 : 0.0)
        end
      end

      # The UA-default cell padding: the browser's UA sheet spells
      # `td, th {padding: 1px}` — a TAG rule, so `display: table-cell`
      # divs get none. The `cellpadding` presentation attribute rides
      # over the UA default; an author padding declaration (shorthand
      # or longhand) wins over both.
      private def cell_pad_h(decls : Hash(String, String),
                             node : XML::Node,
                             cellpad : Float64? = nil) : Float64
        pad_side(decls, "left", node, cellpad) +
          pad_side(decls, "right", node, cellpad)
      end

      private def cell_pad_v(decls : Hash(String, String),
                             node : XML::Node,
                             cellpad : Float64? = nil) : Float64
        pad_side(decls, "top", node, cellpad) +
          pad_side(decls, "bottom", node, cellpad)
      end

      private def pad_side(decls : Hash(String, String), side : String,
                           node : XML::Node, cellpad : Float64? = nil) : Float64
        if (v = decls["padding-#{side}"]?)
          return border_len(v) || 0.0
        end
        if (v = decls["padding"]?)
          # 1-4 values: `all`, `tb lr`, `top lr bottom`, `t r b l`
          toks = v.split
          idx = {"top" => 0, "right" => 1, "bottom" => 2, "left" => 3}[side]?
          vi = toks.size >= 3 ? (idx || 0) : (toks.size == 2 ? (idx || 0) & 1 : 0)
          return toks[vi]?.try { |t| border_len(t) } || 0.0
        end
        {"td", "th"}.includes?(node.name.downcase) ? (cellpad || 1.0) : 0.0
      end

      # CSS `border-spacing` (the separate-borders model): the last
      # VALID author declaration's single length (the horizontal of a
      # pair) — an invalid declaration is dropped at parse time (an
      # earlier `border-spacing: 0px` survives a later `20%`); else the
      # `cellspacing` presentation attribute; else the UA sheet's
      # `table {border-spacing: 2px}`, again a TAG rule (a `display:
      # table` div's initial spacing is 0). Collapsed tables have no
      # cell spacing.
      private def table_spacing(node : XML::Node) : Float64
        return 0.0 if border_collapse?(node)
        val : String? = nil
        Html.declarations(css_style(node) || "").each do |k, v|
          if k == "border-spacing" && (t = v.split.first?) && border_len(t)
            val = t
          end
        end
        return border_len(val) || 0.0 if val
        if (attr = node["cellspacing"]?.try(&.to_f64?))
          return attr
        end
        node.name.downcase == "table" ? 2.0 : 0.0
      end

      # A background IMAGE in the declarations (the `background`
      # shorthand's url token over the `background-image` longhand) —
      # the column-box overlay only exists for image layers.
      private def col_bg_image?(decls : Hash(String, String)) : Bool
        return true if decls["background-image"]?.try(&.includes?("url("))
        (decls["background"]? || "").includes?("url(")
      end

      # A content-free row's natural height (px): the tallest cell
      # border-box — computable without layout, so the column-box
      # overlay can span border-only grids. nil when any cell carries
      # content (the natural height needs the flow).
      private def row_border_height(row : TableRowRec,
                                    cellpad : Float64? = nil) : Float64?
        return nil unless row.cells.all? { |c| cell_empty?(c.node) }
        # an empty row (cells stripped at collect) has no border extent
        return 0.0 if row.cells.empty?
        row.cells.map do |c|
          d = decl_map(c.node)
          cell_border_v(d) + cell_pad_v(d, c.node, cellpad)
        end.max
      end

      # A column span's overlay left edge (px from the abs anchor): the
      # spacing's leading edge, the span's preceding cells' own spacing
      # margins, then the column offsets.
      private def span_x0(a : Int32, x1 : Int32, colx : Array(Float64),
                          ncols : Int32, spacing : Float64,
                          ins_x : Float64) : Float64
        ins_x + spacing * (a + 1) + colx[a]
      end

      # A column span's overlay width: through the span's cells (their
      # spacing margins included) — the box ends at the last cell's
      # right edge (the trailing spacing stays outside the column box,
      # the browser's tbody/columns union geometry).
      private def span_w(a : Int32, x1 : Int32, colx : Array(Float64),
                         ncols : Int32, spacing : Float64) : Float64
        right = spacing * x1 + colx[x1]
        right - (spacing * (a + 1) + colx[a])
      end

      # One vertical side's border extent — the #cell_border_v
      # declaration grammar (longhand → per-side shorthand →
      # `border-width` (1-4 values) → `border`; a `none`/`hidden`
      # style zeroes the side, a styled side without a width token is
      # the `medium` default). The inline-box chrome math uses the
      # single sides (see the nested_inline boxed path).
      private def border_side_v(decls : Hash(String, String),
                                side : String) : Float64
        none_style = false
        styled = false
        w : Float64? = nil
        if (v = decls["border-#{side}-width"]?)
          w = border_len(v)
        end
        if (v = decls["border-#{side}-style"]?)
          none_style = {"none", "hidden"}.includes?(v.strip.downcase)
          styled = !none_style
        end
        if w.nil? && (v = decls["border-#{side}"]?)
          # the per-side shorthand (`border-bottom: green solid 60px`)
          toks = v.split.map(&.downcase)
          w = toks.map { |t| border_len(t) }.compact.first?
          none_style ||= toks.includes?("none") || toks.includes?("hidden")
          styled ||= toks.any? { |t| BORDER_STYLE_VALUES.includes?(t) }
        end
        if (v = decls["border-style"]?)
          # the UNIFORM border-style styles every side (the implicit
          # `medium` width — `.inner {border-style: solid}` sides take
          # 3px, CSS 8.5.4 initial border-width); a per-side width
          # still wins above
          toks = v.split.map(&.downcase)
          none_style ||= toks.includes?("none") || toks.includes?("hidden")
          styled ||= toks.any? { |t| BORDER_STYLE_VALUES.includes?(t) }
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
          styled ||= toks.any? { |t| BORDER_STYLE_VALUES.includes?(t) }
        end
        # CSS `medium` default on a styled side (see #cell_border_h)
        none_style ? 0.0 : w || (styled ? 3.0 : 0.0)
      end

      # The cell's vertical border extent (top+bottom) from its own
      # declarations — the CSS cell content height is the row height
      # minus this (border-spacing 0).
      private def cell_border_v(decls : Hash(String, String)) : Float64
        border_side_v(decls, "top") + border_side_v(decls, "bottom")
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
      # (or of the available width when the table is auto) — the cell
      # spacing's full run (edges included) comes off the budget first
      # (the CSS table content box hosts the spacing).
      private def distribute_columns(colw : Array(Float64?), tw : Float64?,
                                     avail : Float64,
                                     spacing : Float64 = 0.0) : Nil
        fixed = colw.compact.sum
        free_idx = (0...colw.size).select { |i| colw[i].nil? }
        if free_idx.empty?
          # CSS 17.5.2.1 fixed layout: hinted columns KEEP their widths
          # — the leftover table width stays as slack at the right (the
          # c414-flt-fit corpus: 5em+5em+4em inside 16.375em - 2em
          # padding = exactly the hint sum; scaling the hints up moved
          # every column). Only a SQUEEZE (sum over the budget) scales.
          return unless tw && fixed > tw && fixed > 0
          scale = tw / fixed
          colw.map! { |w| w ? w * scale : nil }
        elsif tw
          budget = tw - fixed - spacing * (colw.size + 1)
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
        family : String? = nil, line_height : Float64? = nil,
        # A paint-only shift for the run item (the split inline's
        # `position: relative` offset baked onto the deferred
        # fragments — see #split_block_in_inline): the item renders
        # under a painter translate, the flow slot stays.
        paint_dx : Float64 = 0.0, paint_dy : Float64 = 0.0

      # One pending-run item: the DOM node plus the base run style it
      # renders with. The block-in-inline fragments ride explicit
      # styles: their split element's cascade (color and the relative
      # shift) applies even though they render on the enclosing walk's
      # line box (the anonymous-block-1/3 join, CSS 9.2.1.1).
      alias RunItem = Tuple(XML::Node, RunStyle)

      private def render_inline_nodes(ui : Ui, nodes,
                                      s : RunStyle = RunStyle.new,
                                      bidi_reverse : Bool = false) : Nil
        # Under `bidi-override` the caller hands the run's items in
        # VISUAL order (logical reversed); each text node mirrors its
        # edge spaces (see #render_inline) and the whole character
        # stream reverses.
        nodes.each do |n|
          if n.text? && n.content.gsub(/[ \t\r\n\f\v]/, "").empty?
            # An ASCII-whitespace-only text node collapses to one
            # breakable space (CSS white-space processing): the next
            # run starts after a soft wrap opportunity. A lone U+00A0
            # is NOT whitespace (strip/\s are Unicode-aware and would
            # eat it — skip_node? keeps the node, so does this gate).
            # Under a whitespace-PRESERVING `white-space` the node is
            # real content (spaces, tabs, line breaks) — it renders.
            unless preserved_whitespace?(ui)
              @inline_glue = false
              next
            end
          end
          # skip_node? drops whitespace-only text nodes (they collapse
          # to nothing under the default `white-space`) — under a
          # preserving value they are content (the lone space between
          # two inline elements in `pre`).
          next if skip_node?(n) &&
                  !(n.text? && preserved_whitespace?(ui))
          next if display_of(n) == "none"
          render_inline(ui, n, s, bidi_reverse)
        end
      end

      # The pending-run render: per-item styles (the block-in-inline
      # fragments) with the paint shift bracketed per item — a
      # fragment shifted by its split element's `position: relative`
      # moves under a painter translate, the flow slot stays (the
      # same mechanism #inline_rel_bracket applies around a whole
      # subtree). The whitespace gates mirror #render_inline_nodes.
      private def render_inline_items(ui : Ui, items : Array(RunItem),
                                      bidi_reverse : Bool = false) : Nil
        # the wrapped-run line-box pass hooks: pass 1 records every
        # item's visual-line origin and the band before/after itself,
        # pass 2 bumps the band to the line's union at the line's last
        # item (the wrap then advances by the union — see
        # #run_wrapped_line_pass)
        rec = @line_measure_rec
        bumps = @pending_line_bumps
        items.each_with_index do |(n, item_s), i|
          if (r = rec)
            r[i] = {ui.cursor.y, ui.row_h, ui.row_h}
          end
          if (b = bumps) && (u = b[i]?)
            # the line is complete: its union height takes the band
            # over (the next allocation's wrap advances by it)
            ui.row_h = {ui.row_h, u}.max
            b.delete(i)
          end
          if n.text? && n.content.gsub(/[ \t\r\n\f\v]/, "").empty? &&
             !preserved_whitespace?(ui)
            @inline_glue = false
            next
          end
          next if skip_node?(n) &&
                  !(n.text? && preserved_whitespace?(ui))
          next if display_of(n) == "none"
          if item_s.paint_dx != 0.0 || item_s.paint_dy != 0.0
            painter = ui.painter
            # a DEFERRED frame: the row's labels reserve noop slots and
            # back-patch their real commands — an immediate frame
            # transforms at BOTH emit and back-patch (the shift lands
            # twice), a deferred one writes raw and transforms its
            # whole bracket once at the pop
            painter.push_transform(nil, 1.0, 1.0, item_s.paint_dx,
              item_s.paint_dy, 1.0)
            render_inline(ui, n, item_s.copy_with(paint_dx: 0.0, paint_dy: 0.0),
              bidi_reverse)
            painter.pop_transform(Pos2.zero)
          else
            render_inline(ui, n, item_s, bidi_reverse)
          end
          if (r = rec)
            r[i] = {r[i][0], r[i][1], ui.row_h}
          end
        end
        if (b = bumps) && !b.empty?
          # the last line has no wrappee to consume its bump — the
          # final band takes its union (the row's frame bottom reads it)
          ui.row_h = {ui.row_h, b.values.max}.max
          b.clear
        end
      end

      private def render_inline(ui : Ui, node : XML::Node,
                                s : RunStyle, bidi_reverse : Bool = false) : Nil
        if node.text? || node.type.cdata_section_node?
          raw = node.content
          pre = preserved_whitespace?(ui)
          # CSS `white-space: pre/pre-wrap`: phase-1 whitespace
          # processing doesn't run — document white space renders
          # verbatim (runs of spaces, tabs, newlines; the newline
          # right after a start tag is dropped, the `<pre>` tag's own
          # rule — the same cut #pre_text makes). Everything else
          # collapses (#norm).
          text = pre ? raw.sub(/\A\n/, "") : norm(raw)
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
          if s.line_height.nil? && (lh = declared_line_height(ui))
            # px/em/% inherit absolute (the declaring element's size
            # already folded in); a unitless number rides as-is and
            # re-resolves at each run's own size (CSS inheritance)
            base = s.size || ui.style.font_size
            s = s.copy_with(line_height: lh[:unitless] ? lh[:value]
                                                       : lh[:value] / base)
          end
          # CSS inherited font emphasis: `font-weight`/`font-style`
          # inherit down the chain like the other font properties (the
          # c13-inheritance corpus: `span.a1 {font-style: italic}` —
          # the run reads its own class rule or an ancestor's). The
          # declaration beats the UA tag emphasis (`<b>` inside
          # `font-weight: normal` renders normal — author > UA sheet).
          if (fw = inherited("font-weight"))
            s = s.copy_with(bold: RUN_BOLD_WEIGHTS.includes?(fw.strip.downcase))
          end
          if (fst = inherited("font-style"))
            s = s.copy_with(italic: {"italic", "oblique"}.includes?(
              fst.strip.downcase))
          end
          # CSS 12.2 ::first-letter: the pending cluster renders as its
          # own run under the pseudo's cascade, the rest plain (the
          # bidi-overridden run keeps its one-piece reversal).
          if !bidi_reverse && @first_letter && !text.empty? &&
             (split = first_letter_split(text))
            head, tail = split
            unless head.empty?
              ui.add(label_run(head, first_letter_style(ui, s),
                ui.style.font_size))
            end
            @first_letter = nil
            text = tail
            return if text.empty?
          end
          # CSS Text: a collapsible space at a text-node edge still
          # renders while inline content follows on the line — only
          # line-END spaces trim. #norm's edge strip drops it (the
          # engine's word gap stands in for the BETWEEN-tags spaces),
          # so `<span>x </span><span>x</span>` would lose the inter-
          # word space: re-attach one space when an inline element
          # sibling follows. Under `pre` the run keeps its real edge
          # spaces — nothing to re-attach.
          # CSS white-space processing: the dropped whitespace-only
          # text node's collapsed space attaches to the FOLLOWING run
          # (see #leading_space? — the `</div> <div>` boundary).
          # CSS white-space processing: the dropped whitespace-only
          # text node's collapsed space attaches to the FOLLOWING run
          # (see #leading_space? — the `</div> <div>` boundary) —
          # unless a boxed inline already allocated the space OUTSIDE
          # its box (#nested_inline's boxed branch sets the one-shot
          # flag; the space must not paint the box's own background).
          if @no_leading_space_attach
            @no_leading_space_attach = false
          elsif !pre && leading_space?(node) != :none
            text = " " + text
          end
          text += " " if !pre && trailing_space?(node)
          if bidi_reverse && !pre
            # `bidi-override` (see @bidi_override): white space
            # processing ran on the LOGICAL text, the visual stream
            # reverses — so the edge spaces swap sides. The boundary
            # spaces already ride the re-attach above (`</span> tsriF`:
            # the leading space becomes the run's visual TRAILING
            # space; `abc ` becomes visually leading) — the reversal
            # is the whole job, no extra boundary space here (a second
            # one would double the inter-word gap, the box-model-013
            # corpus).
            text = text.reverse
          end
          label = label_run(text, s, ui.style.font_size)
          # CSS §9.5: the run's WRAPPED galley rows clear the float
          # bands at their own y (the label's internal wrap places
          # every row at the galley origin — the per-row shift is the
          # float-clearing line placement)
          lh = s.line_height || 1.3
          label.float_indent = float_row_indent(ui,
            lh * (s.size || ui.style.font_size))
          # CSS `letter-spacing`/`word-spacing` inherit down the chain
          # like the other text properties (`normal` = 0).
          if (ls = inherited("letter-spacing")) &&
             (px = css_spacing_px(ls, ui))
            label.letter_spacing = px
          end
          if (ws = inherited("word-spacing")) &&
             (px = css_spacing_px(ws, ui))
            label.word_spacing = px
          end
          # CSS `text-align`: the html run path's labels don't see the
          # style chain (the class_vars bag is empty on this path) —
          # the block's declaration rides the run directly, like the
          # spacing properties above.
          case inherited("text-align").try(&.strip.downcase)
          when "justify" then label.align = :justify
          when "center"  then label.align = :center
          when "right"   then label.align = :right
          end
          # CSS soft wrap opportunities: adjacent inline runs with no
          # whitespace between them form one unbreakable sequence —
          # no line break before this run (the WPT overflow-applies-to
          # corpus: `<span>XXXXX</span><span>XXXXX</span>` overflows
          # the line as one run instead of wrapping at the element
          # boundary).
          ui.no_line_break_before if @inline_glue
          ui.add(label)
          # the run's trailing whitespace opens the next soft wrap
          # opportunity (a whitespace boundary between the runs)
          @inline_glue = raw.rstrip.size == raw.size
          return
        end

        # the element's own matched declarations deepen the run style
        # (color/font-size inherit into the children, like CSS)
        parent_s = s
        s = html_run_style(ui, node, s)
        # UA sheet `th { font-weight: bold }`: the HTML presentational
        # default — an author font-weight on the element wins (the
        # display-018 corpus renders th words against strong refs)
        if !s.bold && node.name.downcase == "th" &&
           !decl_map(node).has_key?("font-weight")
          s = s.copy_with(bold: true)
        end

        # CSS 9.7: a floated inline blockifies — the box leaves the
        # flow and pins to its side of the containing block
        # (#render_float's band model), the rest of the line flows
        # beside it
        if (fl = decl_map(node)["float"]?.try(&.strip.downcase)) &&
           {"left", "right"}.includes?(fl)
          @inline_glue = false
          # the hoist phases (see #flush_inline): the content pass
          # skips floats (they painted in the front pass); a float
          # met out of a row (:normal — e.g. #render_inline_nodes'
          # fragment walks) renders in place as before
          return if @row_float_phase == :content
          side = fl == "left" ? :left : :right
          return render_img_float(ui, node, side) if node.name.downcase == "img"
          # the pen rides along (see #render_float's pen_x): the float
          # pins to the current line's flow slot, the rest of the line
          # flows beside it
          return render_float(ui, node, css_style(node), side,
            pen_x: ui.cursor.x)
        end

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
          @inline_glue = false
          inline_atomic_gap(ui, node, parent_s)
          inline_content = node.children.any? do |c|
            next true if c.text? && !norm(c.content).empty?
            next false unless c.element?
            d = display_of(c)
            d != "none" && d != "block" && !TABLE_DISPLAYS.includes?(d)
          end
          ui.cross_align(:bottom) unless inline_content
          z_style(node, css_style(node)) do |zst|
            ui.div(style: zst) do |d|
              # An inline-block is its own block container: its first
              # line box opens the text-indent slot (see #flush_inline).
              saved_ti = @text_indent_node
              @text_indent_node = node
              with_first_letter(node) do
                with_first_line(node) do
                  with_decls(node) { walk_children(d, node) }
                end
              end
              @text_indent_node = saved_ti
            end
          end
          return
        when "table", "inline-table"
          @inline_glue = false
          inline_atomic_gap(ui, node, parent_s)
          render_table(ui, node, css_style(node))
          return
        end

        case node.name
        when "b", "strong"     then nested_inline(ui, node, s.copy_with(bold: true), bidi_reverse, parent_s)
        when "i", "em", "cite", "var", "dfn"
          nested_inline(ui, node, s.copy_with(italic: true), bidi_reverse, parent_s)
        when "u"               then nested_inline(ui, node, s.copy_with(underline: true), bidi_reverse, parent_s)
        when "s", "del", "strike"
          nested_inline(ui, node, s.copy_with(strike: true), bidi_reverse, parent_s)
        when "tt", "code", "kbd", "samp"
          nested_inline(ui, node, s.copy_with(code: true), bidi_reverse, parent_s)
        when "small", "sub", "sup"
          nested_inline(ui, node, s.copy_with(script: 0.75), bidi_reverse, parent_s)
        when "big"             then nested_inline(ui, node, s.copy_with(script: 1.2), bidi_reverse, parent_s)
        when "mark"
          text = only_text(node)
          return unless text
          ui.add(Label.new(label_rich(text, s, ui.style.font_size)
            .color(ui.ctx.style.visuals.text_selection)))
          @inline_glue = false
        when "a"
          href = node["href"]? || ""
          text = only_text(node) || href
          ui.add(Hyperlink.new(text, href))
          @inline_glue = false
        when "img"
          # CSS `position: relative` on the replaced element shifts it
          # bodily (paint-only — the flow slot stays; the ref pairs'
          # `img + img {left: 2px}` fine-shift lives here). No decl push
          # here: #render_img's own render paths push (the float path
          # included — see #render_img_float), and a caller-side push
          # on top of those doubled the element's em font-size (the
          # c43-rpl-ibx-000 corpus: height: 1em resolved 225px).
          inline_atomic_gap(ui, node, parent_s)
          inline_rel_bracket(ui, node) { render_img(ui, node) }
          @inline_glue = false
        when "br"
          ui.br
          @inline_glue = false
        when "button"
          inline_atomic_gap(ui, node, parent_s)
          ui.add(Egui::Button.new(only_text(node) || ""))
          @inline_glue = false
        when "input"
          inline_atomic_gap(ui, node, parent_s)
          value = node["value"]? || ""
          unless node["type"]? == "hidden"
            ui.input(value, placeholder: node["placeholder"]?) { }
          end
          @inline_glue = false
        when "span", "abbr", "bdo", "label", "ruby", "rt", "rp",
             "q", "time", "data", "ins", "nobr"
          nested_inline(ui, node, s, bidi_reverse, parent_s)
        when "object"
          render_object(ui, node, s, bidi_reverse)
        else
          # unknown inline spelling (HTML's default for unknown
          # tags): transparent, children inline
          nested_inline(ui, node, s, bidi_reverse, parent_s)
        end
      end

      # `<object>`: an embedded document slot. `type="text/html"` with
      # a local `data` file renders the EMBEDDED document inside the
      # object box (the browser's nested browsing context — see
      # #show_embedded); anything else keeps the fallback content (the
      # element's children — the replaced-element fallback model).
      private def render_object(ui : Ui, node : XML::Node, s : RunStyle,
                                bidi_reverse : Bool = false) : Nil
        type = (node["type"]? || "").strip.downcase
        path = object_local_path(node["data"]? || "")
        if type.includes?("text/html") && path && File.file?(path)
          w = css_prop(node, "width").try { |v|
            font_len_px(v, ui) || resolve_px(v, ui, :x) } ||
              node["width"]?.try { |v| resolve_px(v, ui, :x) } || 300.0
          h = css_prop(node, "height").try { |v|
            font_len_px(v, ui) || resolve_px(v, ui, :y) } ||
              node["height"]?.try { |v| resolve_px(v, ui, :y) } || 150.0
          begin
            sub = Document.new(File.read(path), @base_dir, @root_dir)
            sub.show_embedded(ui, w, h)
          rescue
            nested_inline(ui, node, s, bidi_reverse)
          end
        else
          nested_inline(ui, node, s, bidi_reverse)
        end
      end

      # `<object data=…>` → the local file path: relative urls resolve
      # against the document's directory (#base_dir), root-absolute
      # against #root_dir; a url() wrapper and the query/fragment ride
      # off; non-local schemes (http, data:) give nil — the fallback.
      private def object_local_path(data : String) : String?
        url = data.strip
        url = url.sub(/^url\(/i, "").sub(/\)$/, "").strip
        url = (url.split("?").first? || url).split("#").first? || url
        return nil if url.empty? || url.matches?(/^[a-z][a-z0-9+.-]*:/i)
        dir = url.starts_with?("/") ? @root_dir : @base_dir
        dir ? File.join(dir, url) : nil
      end

      # CSS `position: relative` on an INLINE element (the WPT
      # stacking-context group): the fragments shift bodily —
      # paint-only, the flow slot stays — and a declared z-index lifts
      # the subtree into its paint band above the surrounding content.
      # The bracket wraps the subtree render; the offset is
      # {left - right, top - bottom} (CSS §relative). A no-op bracket
      # when the element declares no relative positioning.
      private def inline_rel_bracket(ui : Ui, node : XML::Node, &) : Nil
        # NO decl push here: the callers own it (nested_inline pushes
        # before its padding/margin allocations; the split paths wrap
        # their fragments in #with_decls). A bracket-side push put the
        # element's declarations on the chain TWICE — an em font-size
        # applied twice (3.75em → 225px glyphs, the c43-rpl-ibx-000
        # corpus) — while the #computed_font_size per-owner dedup that
        # masks that also shifted the block-in-inline split fragments
        # (218px → 1954px). One push, one owner.
        d = decl_map(node)
        pos = d["position"]?.try(&.strip.downcase)
        return yield unless pos == "relative"
        # the offset resolves on the walk chain's computed font (the
        # inherited `font: 20px/1` sizes `left: 2em` — the same base
        # the box-model lengths use, #font_len_px)
        dx = (font_len_px(d["left"]? || "", ui) ||
              resolve_px(d["left"]? || "", ui, :x) || 0.0) -
             (font_len_px(d["right"]? || "", ui) ||
              resolve_px(d["right"]? || "", ui, :x) || 0.0)
        dy = (font_len_px(d["top"]? || "", ui) ||
              resolve_px(d["top"]? || "", ui, :y) || 0.0) -
             (font_len_px(d["bottom"]? || "", ui) ||
              resolve_px(d["bottom"]? || "", ui, :y) || 0.0)
        zarg, ctx = z_overlays(node)
        painter = ui.painter
        prev_layer = painter.layer
        painter.layer = (zarg.not_nil!.to_i64 + 1)
          .clamp(Int32::MIN, Int32::MAX).to_i32 if zarg
        @z_ctx.push(ctx) if ctx
        if dx != 0.0 || dy != 0.0
          # a DEFERRED frame (pivot at the pop): the row labels
          # reserve noop slots and back-patch their real commands —
          # an immediate frame transforms at BOTH emit and back-patch
          # (the shift lands twice), a deferred one writes raw and
          # transforms the whole bracket once at the pop
          painter.push_transform(nil, 1.0, 1.0, dx, dy, 1.0)
          yield
          painter.pop_transform(Pos2.zero)
        else
          yield
        end
        @z_ctx.pop if ctx
        painter.layer = prev_layer if zarg
      end

      # The collapsed space between the previous inline content and an
      # ATOMIC inline box (see #leading_space?): the dropped
      # whitespace text node has no following text run to carry it —
      # the space renders as its own one-space label (the display-007
      # corpus: the inline-table joins the "Filler text" line with its
      # word space). Plain inline elements don't take this — their
      # first text run carries the space on the text path.
      private def inline_atomic_gap(ui : Ui, node : XML::Node,
                                    s : RunStyle) : Nil
        return if preserved_whitespace?(ui)
        return if leading_space?(node) == :none
        ui.add(label_run(" ", s, ui.style.font_size))
        @inline_glue = true
      end

      private def nested_inline(ui : Ui, node : XML::Node,
                                s : RunStyle, bidi_reverse : Bool = false,
                                outer_s : RunStyle? = nil) : Nil
        # CSS blockification: an absolutely positioned (or fixed)
        # inline element is OUT OF FLOW — a placed box at its
        # hypothetical static position (the current cursor), the
        # element's own box vocabulary (padding/border/size) applies
        # (the WPT hypothetical-inline group: an abspos span alone on
        # the next line draws at its own `padding-left`).
        if {"absolute", "fixed"}.includes?(
             css_prop(node, "position").try(&.strip.downcase))
          @inline_glue = false
          z_style(node, css_lengths_px(css_style(node), ui)) do |zst|
            ui.div(style: zst) do |d|
              with_decls(node) { walk_children(d, node) }
            end
          end
          return
        end
        # CSS inline padding: the left side shifts the run along the
        # line (the neighbors push out — the inline box grows), the
        # right reserves the trailing gap — the same allocation the
        # inline replaced element makes (see #render_img_inline).
        # Top/bottom paint outside the line box and don't affect flow.
        # The enclosing flow's computed font — resolved BEFORE this
        # element's own declarations join the chain (the dropped-space
        # label of the boxed branch renders at the PARENT's font, the
        # c42-ibx-ht corpus: the div's `font: 10px/12px Ahem` makes
        # the gap a 10px Ahem advance, not the root 16px sans one).
        outer_size = computed_font_size(ui, nil)
        outer_family = nil : String?
        @decl_stack.reverse_each do |m|
          if (f = m["font-family"]?)
            outer_family = css_family(f)
          elsif (v = m["font"]?)
            outer_family = Html.font_shorthand(v)["font-family"]?
          end
          break if outer_family
        end
        outer_font = RunStyle.new.copy_with(size: outer_size,
          family: outer_family)
        # The decls sit on the chain first so font-relative padding
        # (`padding-left: 2em`) reads the element's own font-size.
        push_decls(node)
        # CSS 12.1: the inline element's ::before/::after content —
        # the pseudo's cascade resolves on the element's chain (the
        # quotes cascade reads here), the labels join the same line
        # box, styled on the element's own deepened run style.
        pb = pseudo_spec(node, :before)
        pa = pseudo_spec(node, :after)
        s_span = pb || pa ? html_run_style(ui, node, s) : s
        # CSS 8.4/14.1: the inline box paints its own chrome — border
        # and background — around its fragment (see the render below).
        # A `br`-split inline renders PER-FRAGMENT chrome (CSS 8.6:
        # the sides facing the break drop — see #render_chrome_fragment);
        # any other split grammar (a block descendant, a nested split)
        # keeps the chrome-free fallback.
        paints = inline_box_paint?(node)
        boxed = paints && !inline_box_splits?(node)
        frags = paints && !boxed ? br_fragments(node) : nil
        pad_l = boxed || frags ? nil : css_prop(node, "padding-left") ||
                                       css_prop(node, "padding")
        if pad_l && (n = font_len_px(pad_l, ui)) && n > 0
          ui.allocate_space(Vec2.new(n, 0.0))
        end
        # CSS inline margin: the same two-sided line reservation as
        # padding (CSS 8.3 — horizontal margins apply to inline non-
        # replaced elements; `margin-left: 96px` on a span indents the
        # run along the line, `margin-right` reserves the trailing
        # gap). The `margin` shorthand's slots ride (see
        # #inline_margin_px); negative lengths stay unmodeled.
        mar_l = inline_margin_px(node, "left", ui)
        if mar_l > 0
          ui.allocate_space(Vec2.new(mar_l, 0.0))
        end
        # a block child of an inline element (invalid-ish HTML but
        # browsers flatten it): keep the children inline; the
        # element's declarations sit on the inherit chain while they
        # render. A relative span shifts/lifts bodily around its
        # content (#inline_rel_bracket). The element's own
        # `unicode-bidi: bidi-override` reverses its subtree's
        # character stream (CSS: the override embeds at the element).
        saved_bo = @bidi_override
        @bidi_override = bidi_override?(node) if bidi_override?(node)
        inline_rel_bracket(ui, node) do
          emit_pseudo(ui, pb, s_span) if pb
          if boxed
            # CSS 8.4/14.1 + 10.8.1: the inline box's chrome (border,
            # padding, background) paints AROUND its content, and the
            # VERTICAL extents hang outside the line box without
            # growing it (the line contributes the content line only)
            # or moving the glyphs. The engine's content renders in a
            # bare hug-content box (border/padding vocabulary
            # stripped), and the chrome paints as strips around the
            # content rect — top/bottom bands over the neighboring
            # flow, left/right inside the line (the same strips the
            # border-overlay path paints for blocks).
            decls = decl_map(node)
            bl, blc = inline_border_side(decls, "left", ui, s)
            br, brc = inline_border_side(decls, "right", ui, s)
            bt, btc = inline_border_side(decls, "top", ui, s)
            bb, bbc = inline_border_side(decls, "bottom", ui, s)
            pl = pad_side(decls, "left", node)
            pr = pad_side(decls, "right", node)
            pt = pad_side(decls, "top", node)
            pbm = pad_side(decls, "bottom", node)
            # the content box: the style minus the border vocabulary,
            # PLUS the chrome as css padding (inside: the background
            # covers it, the content insets — CSS §8.4 the padding box)
            # and css margin (outside: the border strips' band — CSS
            # 10.8.1: an inline's VERTICAL chrome hangs outside the
            # line box without growing it or moving the glyphs; the
            # horizontal chrome rides the line like a browser's)
            fill_style = Html.declarations(css_style(node) || "")
              .reject { |k, _| k.starts_with?("border") }
              .map { |k, v| "#{k}: #{v}" }.join("; ")
            fill_style = append_decl(fill_style, "padding",
              "#{px(pt)} #{px(pr)} #{px(pbm)} #{px(pl)}")
            fill_style = append_decl(fill_style, "margin",
              "#{px(bt)} #{px(br)} #{px(pbm)} #{px(bl)}")
            painter = ui.painter
            top_slot = painter.add_noop
            bottom_slot = painter.add_noop
            left_slot = painter.add_noop
            right_slot = painter.add_noop
            rect : Rect? = nil
            # The run style carries the span's COMPUTED size into the
            # box: fill_style re-applies the element's font-size on the
            # div's own font (3.75em → 60px), and the children's text
            # would re-walk the same declaration on the decl stack
            # (computed_font_size) — 3.75em twice → 225px glyphs (the
            # c43-rpl-ibx-000 corpus). Resolving the size here pins the
            # run style; the children skip the re-resolution.
            s_box = s.size ? s : s.copy_with(
              size: computed_font_size(ui, s.family))
            # A dropped space BEFORE this box renders OUTSIDE it, at
            # the OUTER run's font — the box's background must not
            # paint behind it (the c43-rpl-ibx-000 corpus). The gap
            # rides the same one-space label the atomic gap uses
            # (#inline_atomic_gap — identical advance, the ref pages'
            # `img <img>` pairs render through it too); :own (the
            # box's own text starts with space) stays inside.
            if leading_space?(node) == :ws_node
              # the OUTER run's font — the element's own deepened style
              # here is 60px in the c43 .b paragraph and the gap would
              # eat a whole em; the space belongs to the enclosing
              # flow, its font is the parent's
              ui.add(label_run(" ", outer_font, outer_size))
              @inline_glue = true
              @no_leading_space_attach = true
            end
            z_style(node, css_lengths_px(
              fill_style.empty? ? nil : fill_style, ui)) do |zst|
              rect = ui.div(style: zst) do |d|
                render_inline_nodes(d, node.children, s_box,
                  bidi_reverse || @bidi_override)
              end
              if ENV["EGUI_DEBUG_LINE"]? && (r = rect)
                STDERR.puts "  BOXED #{node.name} rect #{r.min.x.round(2)}," \
                  "#{r.min.y.round(2)}..#{r.max.x.round(2)},#{r.max.y.round(2)} " \
                  "row_h=#{ui.row_h.round(2)}"
              end
            end
            @no_leading_space_attach = false
            # the border strips: OUTSIDE the box's rect (the box =
            # the padding box; the margin band carried them), painted
            # over the neighboring flow like a browser's bordered span
            if (r = rect)
              painter.set(top_slot, RectCmd.new(painter.clip,
                Rect.new(Pos2.new(r.min.x - bl, r.min.y - bt),
                  Pos2.new(r.max.x + br, r.min.y)),
                0.0, btc, nil, 0.0)) if bt > 0
              painter.set(bottom_slot, RectCmd.new(painter.clip,
                Rect.new(Pos2.new(r.min.x, r.max.y),
                  Pos2.new(r.max.x + br, r.max.y + bb)),
                0.0, bbc, nil, 0.0)) if bb > 0
              painter.set(left_slot, RectCmd.new(painter.clip,
                Rect.new(Pos2.new(r.min.x - bl, r.min.y),
                  Pos2.new(r.min.x, r.max.y + bb)),
                0.0, blc, nil, 0.0)) if bl > 0
              painter.set(right_slot, RectCmd.new(painter.clip,
                Rect.new(Pos2.new(r.max.x, r.min.y),
                  Pos2.new(r.max.x + br, r.max.y + bb)),
                0.0, brc, nil, 0.0)) if br > 0
            end
          else
            if frags
              # the br-split fragments: each fragment in its own
              # chrome box, the `br` boundaries re-emitted between
              # them (the sides facing a break drop — CSS 8.6)
              frags.each_with_index do |kids, fi|
                ui.br if fi > 0
                render_chrome_fragment(ui, node, s, kids,
                  bidi_reverse || @bidi_override,
                  fi.zero?, fi == frags.size - 1)
              end
            else
              render_inline_nodes(ui, node.children, s,
                bidi_reverse || @bidi_override)
            end
          end
          emit_pseudo(ui, pa, s_span) if pa
        end
        @bidi_override = saved_bo
        mar_r = inline_margin_px(node, "right", ui)
        if mar_r > 0
          ui.allocate_space(Vec2.new(mar_r, 0.0))
        end
        if boxed
          # the right-side chrome pushes the following line content
          # out (CSS 8.3: horizontal margins/padding/borders of an
          # inline grow the inline box along the line) — a DIRECT
          # cursor shift (see the leading side above)
          brr, _ = inline_border_side(decl_map(node), "right", ui, s)
          prr = pad_side(decl_map(node), "right", node)
          if brr + prr > 0
            ui.cursor = Pos2.new(ui.cursor.x + brr + prr, ui.cursor.y)
          end
        elsif frags.nil?
          pad_r = css_prop(node, "padding-right")
          if pad_r && (n = font_len_px(pad_r, ui)) && n > 0
            ui.allocate_space(Vec2.new(n, 0.0))
          end
        end
        pop_decls(node)
      end

      # One horizontal/vertical side of an INLINE box's border: the
      # width and color the boxed-inline chrome paints (the strips
      # around the content — see #nested_inline). The declaration
      # grammar mirrors #border_side_v (per-side longhands, the per-side
      # shorthand, the uniform `border-width`/`border-style`/`border`);
      # the color falls back to the run's own ink (CSS `currentColor`).
      private def inline_border_side(decls : Hash(String, String),
                                     side : String, ui : Ui,
                                     s : RunStyle) : {Float64, Color32?}
        none_style = false
        styled = false
        w : Float64? = nil
        col : Color32? = nil
        if (v = decls["border-#{side}-width"]?)
          w = border_len(v)
        end
        if (v = decls["border-#{side}-style"]?)
          none_style = {"none", "hidden"}.includes?(v.strip.downcase)
          styled = !none_style
        end
        if (v = decls["border-#{side}-color"]?)
          col = Html.color(v)
        end
        if (v = decls["border-#{side}"]?)
          toks = v.split
          toks.each do |t|
            td = t.downcase
            if (n = border_len(td))
              w ||= n
            elsif (c = Html.color(td))
              col ||= c
            elsif BORDER_STYLE_VALUES.includes?(td)
              styled = true
            elsif {"none", "hidden"}.includes?(td)
              none_style = true
            end
          end
        end
        if (v = decls["border-color"]?)
          col ||= Html.color(v.split[0]? || "")
        end
        if (v = decls["border-style"]?)
          # 1-4 values per the CSS 8.5.4 TRBL slot order — a per-side
          # `none` kills only ITS side (`border-style: solid none solid
          # solid` keeps the styled sides)
          toks = v.split.map(&.downcase)
          idx = {"top" => 0, "right" => 1, "bottom" => 2, "left" => 3}[side]?
          vi = case toks.size
               when 1 then 0
               when 2 then (idx || 0) & 1
               when 3 then (idx || 0) == 2 ? 2 : (idx || 0) == 0 ? 0 : 1
               else (idx || 0)
               end
          if (t = toks[vi]?)
            none_style ||= {"none", "hidden"}.includes?(t)
            styled ||= BORDER_STYLE_VALUES.includes?(t)
          end
        end
        if w.nil? && (v = decls["border-width"]?)
          # 1-4 values: `all`, `tb lr`, `top lr bottom`, `t r b l`
          # (CSS 8.5.4 slot order — a single value is every side)
          toks = v.split
          idx = {"top" => 0, "right" => 1, "bottom" => 2, "left" => 3}[side]?
          vi = case toks.size
               when 1 then 0
               when 2 then (idx || 0) & 1
               when 3 then (idx || 0) == 2 ? 2 : (idx || 0) == 0 ? 0 : 1
               else (idx || 0)
               end
          w = toks[vi]?.try { |t| border_len(t) }
        end
        if (v = decls["border"]?)
          toks = v.split.map(&.downcase)
          toks.each do |t|
            if (n = border_len(t))
              w ||= n
            elsif (c = Html.color(t))
              col ||= c
            elsif BORDER_STYLE_VALUES.includes?(t)
              styled = true
            elsif {"none", "hidden"}.includes?(t)
              none_style = true
            end
          end
        end
        cc = col || s.color || ui.style.visuals.text_color
        return {0.0, cc} if none_style
        {w || (styled ? 3.0 : 0.0), styled ? cc : nil}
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
        s = s.copy_with(color: ws.text_color || s.color,
          size: ws.font_size || s.size,
          family: fam ? css_family(fam) : s.family)
        # CSS `text-decoration` does NOT inherit — only the element's
        # own declaration decorates its runs (the `u`/`s` UA spellings
        # stay on the tag branches).
        if (td = decl_map(node)["text-decoration"]?)
          t = td.strip.downcase
          s = s.copy_with(underline: s.underline || t.includes?("underline"),
            strike: s.strike || t.includes?("line-through"))
        end
        s
      end

      # Whether the inline element declares box chrome the run path
      # must paint: a border (the paint gate is the style — width and
      # color alone stay off) or a background.
      private def inline_box_paint?(node : XML::Node) : Bool
        decls = decl_map(node)
        if decls.any? { |k, _| k == "background" ||
                               k == "background-color" ||
                               k == "background-image" }
          return true
        end
        # a border paints when a border-ish declaration carries a style
        # keyword IN ITS VALUE — the uniform spellings (`border-style`,
        # `border`) and the per-side shorthands (`border-top: 2em solid
        # black`, the style slot rides the value) alike; width/color
        # alone stay off
        decls.any? do |k, v|
          k.starts_with?("border") &&
            v.split.any? { |t| BORDER_STYLE_VALUES.includes?(t.downcase) }
        end
      end

      # Whether the inline box will BREAK across line boxes (CSS 8.4
      # bidi box model: a broken inline drops its border/padding/margin
      # at the break edges). A `br`, or a block child flattening the
      # run (the box/ltr-* corpus), means a split. The caller renders
      # the split's chrome per fragment where the grammar allows: a
      # `br`-partitionable subtree rides #br_fragments +
      # #render_chrome_fragment (first fragment keeps its left side,
      # last its right), a block-in-inline split rides
      # #inline_split_chrome through #flush_inline; any other split
      # grammar keeps the chrome-free fallback (a full box around the
      # whole run is strictly worse than no chrome at every break
      # edge). Atomic inlines (inline-block/tables) keep their own
      # boxes — they don't split the outer line.
      private def inline_box_splits?(node : XML::Node) : Bool
        node.children.each do |c|
          next unless c.element? && !SKIP_TAGS.includes?(c.name)
          d = display_of(c)
          next if {"inline-block", "inline-table", "table",
                   "table-caption"}.includes?(d)
          return true if d == "none"
          return true if c.name.downcase == "br"
          return true if d == "block" || d == "table-row" ||
                         d == "table-row-group" || BLOCK_TAGS.includes?(c.name.downcase)
          return true if inline_box_splits?(c)
        end
        false
      end

      # One margin side (px) of an inline box: the longhand, else the
      # `margin` shorthand's per-side slot (1-4 TRBL values, the
      # `margin: 0 60px 0 30px` grammar — the #margin_box expansion,
      # the same read the inline img path makes). `auto` reads 0
      # (CSS 8.3 in the flow). Negative lengths return as-is — the
      # callers gate them (negatives stay unmodeled on the run path).
      private def inline_margin_px(node : XML::Node, side : String,
                                   ui : Ui) : Float64
        md = decl_map(node)
        n = md["margin-#{side}"]?.try { |v| font_len_px(v, ui) } ||
            md["margin"]?.try do |v|
              Html.margin_box(v, ui, computed_font_size(ui, nil)).try do |m|
                side == "left" ? m.left : m.right
              end
            end
        n || 0.0
      end

      # The br-split partition of a chrome-carrying inline's children:
      # arrays of children between TOP-LEVEL `br` boundaries. nil when
      # the split grammar is beyond the partition — a block descendant,
      # a nested split deeper in, a leading/trailing empty fragment —
      # the caller keeps its chrome-free fallback (see #nested_inline).
      private def br_fragments(node : XML::Node) : Array(Array(XML::Node))?
        frags = [[] of XML::Node]
        node.children.each do |c|
          next if skip_node?(c)
          if c.element?
            d = display_of(c)
            next if d == "none"
            if c.name.downcase == "br" && d == "inline"
              return nil if frags.last.empty?
              frags << [] of XML::Node
              next
            end
            return nil if d != "inline" ||
                          TABLE_DISPLAYS.includes?(d) ||
                          inline_box_splits?(c)
          end
          frags.last << c
        end
        return nil if frags.size < 2 || frags.last.empty?
        frags
      end

      # One chrome fragment of a br-split inline box (see #br_fragments,
      # CSS 8.6): the fragment renders in its own hug-content box (the
      # element's non-border declarations with the padding/margin
      # overrides), the border chrome paints as strips around the rect.
      # `left`/`right` cut the sides AT THE BREAK EDGES — the first
      # fragment keeps its left side only, the last its right only, a
      # middle one neither (the browser's broken-inline lines). The
      # construction mirrors the boxed-inline path of #nested_inline.
      private def render_chrome_fragment(ui : Ui, node : XML::Node,
                                         s : RunStyle,
                                         kids : Array(XML::Node),
                                         bidi_reverse : Bool,
                                         left : Bool, right : Bool) : Nil
        decls = decl_map(node)
        bl, blc = left ? inline_border_side(decls, "left", ui, s) : {0.0, nil}
        br, brc = right ? inline_border_side(decls, "right", ui, s) : {0.0, nil}
        bt, btc = inline_border_side(decls, "top", ui, s)
        bb, bbc = inline_border_side(decls, "bottom", ui, s)
        pl = left ? pad_side(decls, "left", node) : 0.0
        pr = right ? pad_side(decls, "right", node) : 0.0
        pt = pad_side(decls, "top", node)
        pbm = pad_side(decls, "bottom", node)
        fill_style = Html.declarations(css_style(node) || "")
          .reject { |k, _| k.starts_with?("border") }
          .map { |k, v| "#{k}: #{v}" }.join("; ")
        fill_style = append_decl(fill_style, "padding",
          "#{px(pt)} #{px(pr)} #{px(pbm)} #{px(pl)}")
        fill_style = append_decl(fill_style, "margin",
          "#{px(bt)} #{px(br)} #{px(pbm)} #{px(bl)}")
        painter = ui.painter
        top_slot = painter.add_noop
        bottom_slot = painter.add_noop
        left_slot = painter.add_noop
        right_slot = painter.add_noop
        rect : Rect? = nil
        z_style(node, css_lengths_px(
          fill_style.empty? ? nil : fill_style, ui)) do |zst|
          rect = ui.div(style: zst) do |d|
            render_inline_nodes(d, kids, s, bidi_reverse)
          end
        end
        # the strips: OUTSIDE the box's rect (the box = the padding
        # box; the margin band carried them), like the boxed path
        if (r = rect)
          painter.set(top_slot, RectCmd.new(painter.clip,
            Rect.new(Pos2.new(r.min.x - bl, r.min.y - bt),
              Pos2.new(r.max.x + br, r.min.y)),
            0.0, btc, nil, 0.0)) if bt > 0
          painter.set(bottom_slot, RectCmd.new(painter.clip,
            Rect.new(Pos2.new(r.min.x, r.max.y),
              Pos2.new(r.max.x + br, r.max.y + bb)),
            0.0, bbc, nil, 0.0)) if bb > 0
          painter.set(left_slot, RectCmd.new(painter.clip,
            Rect.new(Pos2.new(r.min.x - bl, r.min.y),
              Pos2.new(r.min.x, r.max.y + bb)),
            0.0, blc, nil, 0.0)) if bl > 0
          painter.set(right_slot, RectCmd.new(painter.clip,
            Rect.new(Pos2.new(r.max.x, r.min.y),
              Pos2.new(r.max.x + br, r.max.y + bb)),
            0.0, brc, nil, 0.0)) if br > 0
        end
        # the right-side chrome pushes the following line content out
        # (see #nested_inline's boxed path)
        if right && br + pr > 0
          ui.cursor = Pos2.new(ui.cursor.x + br + pr, ui.cursor.y)
        end
      end

      # The per-fragment chrome of a BLOCK-in-inline split (CSS 8.6,
      # see #split_block_in_inline): the border sides the fragment
      # KEEPS (the leading fragment its left side, the trailing one
      # its right — the sides facing the break drop), the padding
      # riding the same sides, the fragment's own margin side folded
      # into the fill box's css margin, and the fill style (the
      # element's non-border declarations) the fragment box renders
      # under. nil when the element declares no border — the
      # background-only split keeps the plain per-segment paint
      # (#inline_split_paint). The font-relative lengths resolve
      # upfront (#css_lengths_px), the flush renders the style raw.
      private record FragPaint, style : String?,
        bl : Float64 = 0.0, blc : Color32? = nil,
        br : Float64 = 0.0, brc : Color32? = nil,
        bt : Float64 = 0.0, btc : Color32? = nil,
        bb : Float64 = 0.0, bbc : Color32? = nil

      private def inline_split_chrome(node : XML::Node, ui : Ui,
                                      s : RunStyle,
                                      lead : Bool) : FragPaint?
        decls = decl_map(node)
        bordered = decls.any? do |k, v|
          k.starts_with?("border") &&
            v.split.any? { |t| BORDER_STYLE_VALUES.includes?(t.downcase) }
        end
        return nil unless bordered
        bl, blc = lead ? inline_border_side(decls, "left", ui, s) : {0.0, nil}
        br, brc = lead ? {0.0, nil} : inline_border_side(decls, "right", ui, s)
        bt, btc = inline_border_side(decls, "top", ui, s)
        bb, bbc = inline_border_side(decls, "bottom", ui, s)
        pl = lead ? pad_side(decls, "left", node) : 0.0
        pr = lead ? 0.0 : pad_side(decls, "right", node)
        ml = lead ? inline_margin_px(node, "left", ui) : 0.0
        mr = lead ? 0.0 : inline_margin_px(node, "right", ui)
        pt = pad_side(decls, "top", node)
        pbm = pad_side(decls, "bottom", node)
        fill_style = Html.declarations(css_style(node) || "")
          .reject { |k, _| k.starts_with?("border") }
          .map { |k, v| "#{k}: #{v}" }.join("; ")
        fill_style = append_decl(fill_style, "padding",
          "#{px(pt)} #{px(pr)} #{px(pbm)} #{px(pl)}")
        # the css margin: the HORIZONTAL border strips' band (the
        # strips paint OUTSIDE the fragment box's rect — see the
        # boxed-inline path) with the fragment's own margin side
        # folded in. The vertical sides stay zero: as a BLOCK child
        # the fragment's margin bands would grow the flow (the boxed
        # path's bands only work on a row item) — the vertical strips
        # hang outside the box instead (CSS 10.8.1).
        fill_style = append_decl(fill_style, "margin",
          "0 #{px(br + mr)} 0 #{px(bl + ml)}")
        FragPaint.new(style: css_lengths_px(
          fill_style.empty? ? nil : fill_style, ui),
          bl: bl, blc: blc, br: br, brc: brc,
          bt: bt, btc: btc, bb: bb, bbc: bbc)
      end

      # A CSS line-height value → the Label multiplier (relative to
      # font size): a bare number is the multiplier itself, `em`/`%`
      # read against the run size, a px length divides out.
      # A CSS line-height value → the Label multiplier (relative to
      # font size): a bare number is the multiplier itself, `em`
      # reads against the run size, `%` divides out, a px length
      # divides out, `ex` measures the element's font x-height (the
      # multiplier is x-height/size — the strut multiplies back).
      private def css_line_height(v : String, size : Float64?,
                                  ui : Ui? = nil) : Float64?
        s = v.strip.downcase
        if (n = s.to_f64?)
          n
        elsif s.ends_with?("em")
          s.rchop("em").to_f64?
        elsif s.ends_with?("%")
          s.rchop("%").to_f64?.try { |p| p / 100.0 }
        elsif (exn = s.rchop("ex").to_f64?) && ui && size && size > 0
          # the element's OWN family's x-height (CSS), the same walk
          # #font_len_px's ex branch uses
          family : String? = nil
          @decl_stack.each do |m|
            next if family
            family = css_family(m["font-family"]) if m["font-family"]?
          end
          fonts = family ? ui.ctx.fonts_for(family) : ui.fonts
          exn * fonts.x_height_at(size) / size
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
        # one font-size step per ELEMENT: the same node's declarations
        # can sit on the chain twice (nested_inline's push + the
        # rel-bracket's, the block-in-inline-001 corpus needs the
        # entry present through the bracket) — a font-size on them
        # applies ONCE, the CSS computed-value walk is per element
        prev_owner : XML::Node? = nil
        idx = 0
        @decl_stack.each do |m|
          owner = @decl_stack_nodes[idx]?
          idx += 1
          unless family
            if (f = m["font-family"]?)
              family = css_family(f)
            end
          end
          next unless (v = m["font-size"]?)
          if owner && owner == prev_owner
            prev_owner = owner
            next
          end
          prev_owner = owner
          cur = computed_size_step(v, cur, family || fam, ui)
        end
        cur
      end

      # One CSS font-size value against the enclosing computed size
      # (the step #computed_font_size walks its chain with).
      private def computed_size_step(v : String, cur : Float64,
                                     fam : String?, ui : Ui) : Float64
        s = v.strip.downcase
        # a NEGATIVE font-size is an invalid declaration (CSS 15.7:
        # font-size takes non-negative values) — the step keeps the
        # enclosing computed size (c526-font-sz-003's `-0.5in`)
        return cur if s.starts_with?('-')
        if s.ends_with?("px") && (n = s.rchop("px").to_f64?)
          n
        elsif s.ends_with?("pt") && (n = s.rchop("pt").to_f64?)
          n * 96.0 / 72.0
        elsif s.ends_with?("pc") && (n = s.rchop("pc").to_f64?)
          n * 16.0 # 1pc = 12pt = 16px at the 96dpi reference
        elsif s.ends_with?("in") && (n = s.rchop("in").to_f64?)
          n * 96.0
        elsif s.ends_with?("cm") && (n = s.rchop("cm").to_f64?)
          n * 96.0 / 2.54
        elsif s.ends_with?("mm") && (n = s.rchop("mm").to_f64?)
          n * 96.0 / 25.4
        elsif s.ends_with?("%") && (n = s.rchop("%").to_f64?)
          n * cur / 100.0
        elsif s.ends_with?("rem") && (n = s.rchop("rem").to_f64?)
          n * ui.style.font_size
        elsif s.ends_with?("em") && (n = s.rchop("em").to_f64?)
          n * cur
        elsif s.ends_with?("ex") && (n = s.rchop("ex").to_f64?)
          fonts = fam ? ui.ctx.fonts_for(fam, false, false) : ui.fonts
          n * fonts.x_height_at(cur)
        else
          cur
        end
      end

      # The computed line-height of the walk chain (CSS inheritance:
      # px/em/% values resolve at the DECLARING element's own computed
      # font-size and inherit as absolute px; a unitless number
      # inherits the multiplier itself — every element re-resolves it
      # against its own size). The NEAREST declaration wins (the
      # computed-value chain). {value, unitless}; nil = none in play.
      private def declared_line_height(ui : Ui) : NamedTuple(value: Float64, unitless: Bool)?
        # per-level computed sizes, outermost → innermost (the size
        # an element's own line-height resolves against)
        sizes = [ui.style.font_size]
        family : String? = nil
        @decl_stack.each do |m|
          unless family
            if (f = m["font-family"]?)
              family = css_family(f)
            end
          end
          step = m["font-size"]?
          if step
            sizes << computed_size_step(step, sizes.last, family, ui)
          else
            sizes << sizes.last
          end
        end
        # nearest declaration first (innermost map = last of the stack;
        # its own font-size applies BEFORE its line-height resolves —
        # sizes[i+1] is map i's computed size)
        n = sizes.size - 1
        n.times do |k|
          i = n - 1 - k
          m = @decl_stack[i]
          next unless (lh = m["line-height"]?)
          size = sizes[i + 1]
          s = lh.strip.downcase
          if (mult = s.to_f64?)
            return {value: mult, unitless: true}
          end
          px = (css_line_height(s, size, ui) || return nil) * size
          return {value: px, unitless: false}
        end
        nil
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
        elsif s.ends_with?("ch") && (n = s.rchop("ch").to_f64?)
          # `ch` — the same family walk, the "0" advance width
          # (Fonts#ch_width_at); `family` reuses the ex branch's var
          # (one scope — no second declaration)
          size2 = computed_font_size(ui, nil)
          family = nil
          @decl_stack.each do |m|
            next if family
            family = css_family(m["font-family"]) if m["font-family"]?
          end
          fonts2 = family ? ui.ctx.fonts_for(family) : ui.fonts
          n * fonts2.ch_width_at(size2)
        else
          Html.style_len_px(s)
        end
      end

      # CSS 10.5 percentage-height gate: a percentage 'height' on an
      # in-flow element computes to 'auto' when the containing block's
      # height depends on content. Definiteness walks the @decl_stack
      # from the parent up (the element's own map sits on top): a
      # length is definite (the chain stops there), a percentage
      # recurses to the ancestor above, an auto/missing height is
      # indefinite — percentages below it resolve to nothing. Past the
      # walk root the initial containing block (the viewport) bounds a
      # percentage chain, so an all-percentage chain stays definite.
      private def percent_height_definite? : Bool
        (@decl_stack.size - 2).downto(0) do |i|
          h = @decl_stack[i]["height"]?
          return false if h.nil? || h.strip.downcase == "auto"
          next if h.strip.ends_with?("%")
          return true
        end
        true
      end

      # The style string with the percentage 'height' declarations
      # dropped under an indefinite chain (the box hugs its content,
      # a replaced element falls back to its intrinsic size + ratio —
      # CSS 10.5 «computed to 'auto'»). Definite chains and styles
      # without a percentage height pass untouched.
      private def css_105_height(st : String?) : String?
        return st if st.nil? || percent_height_definite?
        # `position: absolute/fixed` takes the box out of the flow: the
        # percentage resolves against the CONTAINING BLOCK (the
        # positioned ancestor, else the initial containing block —
        # CSS 10.5), not the static chain — keep the declaration.
        own = @decl_stack.last?
        return st if own && {"absolute", "fixed"}.includes?(
          own["position"]?.try(&.strip.downcase))
        decls = Html.declarations(st).reject do |k, v|
          k == "height" && v.strip.ends_with?("%")
        end
        decls.empty? ? nil : decls.map { |k, v| "#{k}: #{v}" }.join("; ")
      end

      # The box-model declarations of a style string with
      # font-relative lengths resolved to px (see #font_len_px):
      # `width: 11.6em` under `font-size: 10px` is 116px, not the
      # ambient-size misread. The `position` offset keys ride along —
      # the engine's `Ui#box_positioning` has no per-element style and
      # would read `em` against the Context default (CSS: the offsets
      # resolve against the element's OWN computed font-size). Other
      # keys pass through untouched.
      private def css_lengths_px(st : String?, ui : Ui) : String?
        return st if st.nil? || st.strip.empty?
        box = Set{"width", "height", "margin", "margin-top",
                  "margin-right", "margin-bottom", "margin-left",
                  "padding", "padding-top", "padding-right",
                  "padding-bottom", "padding-left",
                  "top", "right", "bottom", "left",
                  # the border vocabulary rides too: its font-relative
                  # lengths resolve on the walk chain's computed font
                  # (the inherited `font: 20px/1` sizes `border-left:
                  # 2em` — the same base the margins/widths use)
                  "border", "border-top", "border-right",
                  "border-bottom", "border-left",
                  "border-width", "border-top-width",
                  "border-right-width", "border-bottom-width",
                  "border-left-width"}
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
        # CSS 16.6 `white-space: nowrap`: the run never wraps — it
        # rides the line's overflow continuation past the box edge
        # (the table-anonymous-objects mono-grid corpus: nowrap cell
        # text must not fold when the table outgrows the container)
        if inherited("white-space").try(&.strip.downcase) == "nowrap"
          label.wrap = false
        end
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
      # A floated replaced element: #render_float's geometry (the
      # side pinning, the band stack) with the img body — #render_float
      # itself walks children, a replaced element has none. The line
      # box loses the slot: the float renders as a placed box, the
      # run adds nothing.
      private def render_img_float(ui : Ui, node : XML::Node,
                                   side : Symbol) : Nil
        decls = decl_map(node)
        ui.flush_flow_gap
        # the img's own declarations ride the walk chain for the
        # em-length resolutions below (the margin/extent spellings —
        # the other #render_img paths push; the float path owns it here
        # since the rel bracket no longer does)
        with_decls(node) do
          render_img_float_inner(ui, node, side, decls)
        end
      end

      private def render_img_float_inner(ui : Ui, node : XML::Node,
                                         side : Symbol,
                                         decls : Hash(String, String)) : Nil
        top = ui.cursor.y
        mt = decls["margin-top"]? ||
             margin_shorthand_side(decls["margin"]?, 0)
        top += mt.try { |v| font_len_px(v, ui) } || 0.0
        # CSS extents resolve against the computed font first (`height:
        # 7em` under a 16px font is 112 — html_img_length only knows
        # px/%/attr numbers), the attribute spellings fall through
        w = html_img_length(node["width"]?, ui.available_width) ||
            font_len_px(css_prop(node, "width") || "", ui) ||
            html_img_length(css_prop(node, "width"), ui.available_width) ||
            0.0
        h = html_img_length(node["height"]?, ui.available_height) ||
            font_len_px(css_prop(node, "height") || "", ui) ||
            html_img_length(css_prop(node, "height"), ui.available_height) ||
            0.0
        ml = decls["margin-left"]?.try { |v| font_len_px(v, ui) } || 0.0
        mr = decls["margin-right"]?.try { |v| font_len_px(v, ui) } || 0.0
        # the settle pass (see #render_float): the band takes the size
        # the float's box painted last frame; an attribute-less img
        # floats at its INTRINSIC size (CSS 10.3.2 — auto extents use
        # the replaced element's intrinsic size)
        painted = @float_painted[node.object_id]?
        w = painted.try(&.x) || w
        painted_h = painted.try(&.y)
        # the settled height rides the placement math too — the CSS
        # `height: 7em` em-resolution can leave the estimate 0 (the
        # c414-flt-wrap-001 corpus: a 0-height extent overlaps no band,
        # the right float never sinks below the 1px left float)
        h = painted_h if painted_h && painted_h > 0.0
        if w <= 0.0 || h <= 0.0
          if (src = node["src"]?) && (isz = ui.ctx.image_size(src))
            w = isz.x if w <= 0.0
            h = isz.y if h <= 0.0
          end
        end
        fleft = 0.0
        if side == :right
          outer_right = ui.max_rect.right
          @float_bands.each do |band|
            next unless band.side == :right
            if top < band.bord_bottom && (top + h) > band.bord_top
              outer_right = {outer_right, band.left}.min
            end
          end
          fleft = outer_right - w - ml
          # LEFT floats bound the right float from the left: its left
          # edge must clear their right edge, or the float sinks below
          # (CSS §9.5.1 rules 2-4 — the c414-flt-wrap-001 corpus: a 1px
          # left float leaves 239px of a 240px line, the 15em right
          # float drops one line down, top = the left float's bottom).
          while true
            floor = ui.max_rect.left
            @float_bands.each do |band|
              next unless band.side == :left
              if top < band.bord_bottom && (top + h) > band.bord_top
                floor = {floor, band.bord_right}.max
              end
            end
            break if fleft + ml >= floor
            sink = top
            @float_bands.each do |band|
              if top < band.bord_bottom && band.bord_top < top + h
                sink = {sink, band.bord_bottom}.max
              end
            end
            break if sink <= top
            top = sink
            outer_right = ui.max_rect.right
            @float_bands.each do |band|
              next unless band.side == :right
              if top < band.bord_bottom && (top + h) > band.bord_top
                outer_right = {outer_right, band.left}.min
              end
            end
            fleft = outer_right - w - ml
          end
        else
          outer_left = ui.max_rect.left
          @float_bands.each do |band|
            next unless band.side == :left
            if top < band.bord_bottom && (top + h) > band.bord_top
              outer_left = {outer_left, band.bord_right}.max
            end
          end
          fleft = outer_left
        end
        band_h = painted_h || h
        img_mt = mt.try { |v| font_len_px(v, ui) } || 0.0
        img_mb = (decls["margin-bottom"]? ||
                  margin_shorthand_side(decls["margin"]?, 2))
          .try { |v| font_len_px(v, ui) } || 0.0
        @float_bands << FloatBand.new(fleft, fleft + w + ml + mr,
          top - img_mt, top + band_h + img_mb, side,
          fleft + ml, fleft + ml + w, top, top + band_h)
        # The style pins the float's MARGIN box (placed_box insets the
        # anchored sides by the element's own margins — the same CSS
        # 10.3.7 contract as every out-of-flow box): `fleft` is the
        # margin-box left edge, `top - mt` the margin-box top (the
        # leading margin rides outside the border box, CSS §9.5.1).
        style = Html.declarations(css_lengths_px(css_style(node), ui) || "")
          .reject { |k, _| k == "float" }
          .map { |k, v| "#{k}: #{v}" }.join("; ")
        style = append_decl(style, "position", "absolute")
        # CB-relative offsets when a positioned ancestor carries the
        # CB (see #render_float's left/top above)
        cb_rel = @z_ctx.size > 1
        style = append_decl(style, "left",
          px(cb_rel ? fleft - ui.max_rect.left : fleft))
        style = append_decl(style, "top",
          px(top - (mt.try { |v| font_len_px(v, ui) } || 0.0) -
            (cb_rel ? ui.max_rect.top : 0.0)))
        style = append_decl(style, "z-index", DOC_BASE_Z.to_s)
        rect = ui.div(style: style) do |d|
          with_decls(node) do
            render_img_inline(d, node, inline_margins: false)
          end
        end
        @float_painted[node.object_id] = Vec2.new(rect.width,
          rect.height) if rect
      end

      private def render_img(ui : Ui, node : XML::Node) : Nil
        # CSS `position: absolute/fixed` on the replaced element: the
        # img leaves the line — a placed box carries it (#placed_box
        # resolves the offsets against the containing block — or the
        # viewport for the initial containing block — and the
        # right/bottom pinning settles on the img's own size the frame
        # after, the engine's out-of-flow contract).
        case css_prop(node, "position").try(&.strip.downcase)
        when "absolute", "fixed"
          ui.div(style: css_lengths_px(css_style(node), ui)) do |d|
            with_decls(node) { render_img_inline(d, node) }
          end
          return
        end
        # CSS 9.7: a float blockifies the element — the replaced box
        # pins to its side of the containing block, the line box loses
        # its slot (#render_float's band model, the img body)
        if (fl = decl_map(node)["float"]?.try(&.strip.downcase)) &&
           {"left", "right"}.includes?(fl)
          render_img_float(ui, node, fl == "left" ? :left : :right)
          return
        end
        # The BLOCK-level replaced element (CSS `display: block`): a
        # block box's margins are flow facts (CSS 10.3.2 — the box
        # shifts by `margin-left`, the vertical sides ride the flow
        # reserve), not line-box allocations — the wrapper div's
        # css_margin vocabulary carries them, the line allocations
        # inside skip the margins.
        if display_of(node) == "block"
          md = decl_map(node)
          style = {"margin", "margin-left", "margin-right", "margin-top",
                   "margin-bottom"}.select { |k| md[k]? }
            .map { |k| "#{k}: #{md[k]}" }.join("; ")
          ui.div(style: style.empty? ? nil : style) do |d|
            with_decls(node) do
              render_img_inline(d, node, inline_margins: false)
            end
          end
          return
        end
        with_decls(node) { render_img_inline(ui, node) }
      end

      # The inline replaced-element render (the line-box img) — the
      # body of #render_img for the in-flow spellings. `inline_margins`
      # gates the line's margin allocations (false on the block path —
      # the wrapper div carries the margins as css_margin flow facts).
      private def render_img_inline(ui : Ui, node : XML::Node,
                                    inline_margins : Bool = true) : Nil
        src = node["src"]?
        path = src.try { |s| resolve_src(s) }
        w = html_img_length(node["width"]?, ui.available_width)
        h = html_img_length(node["height"]?, ui.available_height)
        md = decl_map(node)
        # CSS margins on the inline replaced element: the line box
        # grows by them, same as the padding sides (CSS 10.3.1 —
        # horizontal margins apply to inline replaced elements)
        mar_l_px = inline_margins ?
                   (md["margin-left"]?.try { |v| font_len_px(v, ui) } ||
                     md["margin"]?.try do |v|
                       Html.margin_box(v, ui, computed_font_size(ui, nil))
                         .try(&.left)
                     end) : nil
        if mar_l_px && mar_l_px > 0
          ui.allocate_space(Vec2.new(mar_l_px, 0.0))
        elsif mar_l_px && mar_l_px < 0
          # a negative left margin pulls the box over the preceding
          # content (CSS 8.3) — a direct cursor shift before the
          # allocation (the line's manual model)
          ui.cursor = Pos2.new(ui.cursor.x + mar_l_px, ui.cursor.y)
        end
        staged = !ENV["EGUI_LINE_WRAPPED"]?.nil?
        img_widget = ->(u : Ui) do
          if path && File.file?(path)
            # font-relative CSS extents resolve HERE (css_lengths_px) —
            # against the img's computed font (the walk chain): `height:
            # 1em` under `.b { font-size: 3.75em }` is 60px, not the raw
            # `1em` misread by the widget style parser against the
            # ambient font (the c43-rpl-bbx-002 corpus)
            u.img(path, width: w, height: h, alt: node["alt"]?,
              style: css_lengths_px(css_105_height(css_style(node)), ui))
          else
            # a missing/remote src still occupies its box (the alt text
            # would go here in the image pipeline phase)
            u.allocate_space(Vec2.new(w || 32.0, h || 32.0))
          end
        end
        va_kw = md["vertical-align"]?.try(&.strip.downcase)
        if !staged
          # the legacy line path: the padding sides ride manual line
          # allocations, the img widget allocates bare (the single-line
          # union's arithmetic was tuned on this shape). The cross-align
          # pin reads AFTER the leading allocations — the pending
          # alignment is consumed by the img's own placement.
          pad_l = md["padding-left"]? || md["padding"]?
          if pad_l && (n = font_len_px(pad_l, ui)) && n > 0
            ui.allocate_space(Vec2.new(n, 0.0))
          end
          case va_kw
          when "bottom" then ui.cross_align(:bottom)
          when "top"    then ui.cross_align(:top)
          end
          img_widget.call(ui)
          pad_r = md["padding-right"]?
          if pad_r && (n = font_len_px(pad_r, ui)) && n > 0
            ui.allocate_space(Vec2.new(n, 0.0))
          end
        else
          # The staged paint wrapper: the img's chrome (CSS 8.4
          # padding/border) paints around the picture and the row's
          # allocation reads the BORDER box — the line model's vote is
          # the margin box (#line_img_boxes), the paint_dy places the
          # border box inside it. The border color falls back to
          # currentColor (the walk chain's ink — the c44 corpus: the
          # div's `color: white` paints the img's white border).
          case va_kw
          when "bottom" then ui.cross_align(:bottom)
          when "top"    then ui.cross_align(:top)
          end
          chrome = {"padding", "padding-top", "padding-right",
                    "padding-bottom", "padding-left", "border",
                    "border-width", "border-style", "border-color",
                    "border-top", "border-right", "border-bottom",
                    "border-left"}.select { |k| md[k]? }
            .map { |k| "#{k}: #{md[k]}" }.join("; ")
          if !chrome.empty? && !md.has_key?("border-color") &&
             !md.has_key?("border") && (cc = inherited("color"))
            chrome = append_decl(chrome, "border-color", cc)
          end
          # The wrapper's definite height (the border box): a hug box in
          # a row fills the whole band, which would eat the pending
          # cross-align pin (#cross_align — va:top/bottom pins the img to
          # the band edge, the bg-position corpus) and strand the
          # picture at the band's other edge. The css height pins the
          # box to its border box, the pin then places it like the bare
          # img was.
          if !chrome.empty?
            chrome = append_decl(chrome, "height", px(line_img_height(ui, node)))
          end
          if chrome.empty?
            img_widget.call(ui)
          else
            ui.div(style: chrome) { |d| img_widget.call(d) }
          end
          # a negative right margin pulls the following content INTO the
          # box (CSS 8.3 — the inline box's advance shrinks): a direct
          # cursor shift, the same shape #nested_inline's right chrome
          # uses
          mar_r_px = inline_margins ?
                     (md["margin-right"]?.try { |v| font_len_px(v, ui) } ||
                       md["margin"]?.try do |v|
                         Html.margin_box(v, ui, computed_font_size(ui, nil))
                           .try(&.right)
                       end) : nil
          if mar_r_px && mar_r_px < 0
            ui.cursor = Pos2.new(ui.cursor.x + mar_r_px, ui.cursor.y)
          end
        end
        # The trailing margin: positive reserves the gap after the box
        # (CSS 8.3 — the inline box's advance grows)
        mar_r_px = inline_margins ?
                   (md["margin-right"]?.try { |v| font_len_px(v, ui) } ||
                     md["margin"]?.try do |v|
                       Html.margin_box(v, ui, computed_font_size(ui, nil))
                         .try(&.right)
                     end) : nil
        if mar_r_px && mar_r_px > 0
          ui.allocate_space(Vec2.new(mar_r_px, 0.0))
        elsif staged && mar_r_px && mar_r_px < 0
          ui.cursor = Pos2.new(ui.cursor.x + mar_r_px, ui.cursor.y)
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
        # ASCII whitespace only: both the collapse class and the edge
        # strip — PCRE's `\s` is Unicode-aware and would eat U+00A0,
        # and `String#strip` would too. A lone `&nbsp;` is real
        # content (the CSS white-space model keeps it — the cell/line
        # it anchors must not collapse to zero).
        s.gsub(/[ \t\r\n\f\v]+/, " ").strip(" \t\r\n\f\v")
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
