# CSS3-shaped selector parsing for ecss v2 (ECSS_v2.md): the parser
# accepts the standard selector syntax — `tag`, `.class`, `.a.b`, `#id`,
# descendant (space) and child (`>`) combinators, `:state`
# pseudo-classes, `::after` pseudo-elements, `,`-groups — and compiles
# it into the cascade's internal path form, so the runtime matcher
# (`StyleSheet` resolve + `Widget#class_paths`) stays unchanged.
#
# Compilation map (ECSS_v2.md §2.1):
#
#   tag          → path segment "tag"      (type selector)
#   .class       → path segment "class"    (the element class list)
#   .a.b         → "a.b"  — classes of ONE compound, SORTED (canonical
#                  order; `Widget#class_paths` sorts the element's
#                  class list the same way, both sides meet on a string)
#   tag.cls      → "tag.cls"
#   card .label  → "card.label" — descendant = the internal scope
#                  separator (a dotted path)
#   card > .label→ same path as descendant — the internal form cannot
#                  tell child from descendant at any depth (phase-1
#                  limitation, structural matching is the phase-4 plan)
#   #id          → an element-override target (no class path; `#id` in
#                  a multi-compound selector keeps only the id)
#   :hover       → the state overlay (leaf compound only; multiple
#                  pseudo-classes warn and keep the last)
#   ::after      → state "after" (the synthetic-box convention)
#   *            → the universal path "*"
#
# A v1 spelling compiles to the SAME internal path as before the
# migration: bare `foo` → "foo", `card.label` → "card.label",
# `sidebar.tab:selected` → {"sidebar.tab", "selected"} — old files,
# themes and inspector edits keep matching without conversion.
#
# The parser is lenient like the ecss parser: a broken selector warns
# on STDERR and is skipped (nil / partial result), never a crash.
module Egui
  module CssSelector
    # One compiled rule target of a selector (group): a class path with
    # an optional state overlay, or an element (`#id`) override. Either
    # side may be nil — `path` nil means "element rule", `id` nil means
    # "class rule".
    alias Compiled = NamedTuple(path: String?, state: String?, id: String?)

    # Parses a full `,`-grouped selector into compiled rule targets.
    # nil when nothing parses (the caller warns and drops the rule);
    # broken group members warn and drop individually, the rest apply.
    def self.compile(text : String) : Array(Compiled)?
      groups = text.split(',').map(&.strip).reject(&.empty?)
      return nil if groups.empty?
      out = [] of Compiled
      groups.each do |group|
        if (compiled = compile_complex?(group)) && !out.includes?(compiled)
          out << compiled
        end
      end
      out.empty? ? nil : out
    end

    # Internal class path → CSS selector text (`Doc#to_s`): every dotted
    # segment becomes a `.class` token joined by the descendant
    # combinator. Round-trips — parsing the result compiles back to the
    # same internal path.
    def self.path_to_css(path : String) : String
      return path if path == "*"
      path.split('.').map { |seg| seg == "*" ? "*" : ".#{seg}" }.join(' ')
    end

    # --- one complex selector (no ',') ----------------------------------

    # A compound's parsed shape — `tag.cls1.cls2#id:hover::after`, each
    # piece optional. The FIRST bare identifier is the tag (CSS: type
    # selectors lead the compound).
    class Compound
      property tag : String?
      property id : String?
      property pseudo_element : String?
      getter classes : Array(String) = [] of String
      getter states : Array(String) = [] of String

      def blank? : Bool
        @tag.nil? && @classes.empty? && @id.nil? &&
          @states.empty? && @pseudo_element.nil?
      end
    end

    private def self.compile_complex?(s : String) : Compiled?
      compounds = [] of Compound
      i = 0
      size = s.size
      expect_compound = true # a '>' must be followed by one
      while i < size
        i = skip_ws(s, i)
        break if i >= size
        if s[i] == '>'
          unless expect_compound
            expect_compound = true
            i += 1
            next
          end
          warn "'>' without a compound before it — #{s.inspect} ignored"
          return nil
        end
        comp, i = parse_compound(s, i)
        if comp.nil? || comp.blank?
          warn "unparseable selector #{s.inspect} — ignored"
          return nil
        end
        compounds << comp
        expect_compound = false
      end
      if compounds.empty? || expect_compound
        warn "trailing combinator — #{s.inspect} ignored" unless compounds.empty?
        return nil
      end

      # Element (#id) target: overrides are keyed by the widget's
      # explicit id alone — the id rides the LAST compound carrying one.
      if (idc = compounds.reverse_each.find(&.id))
        if compounds.size > 1
          warn "#{s.inspect}: #id inside a complex selector — only the \
id rule is honored, ancestor parts ignored"
        end
        if idc.tag || !idc.classes.empty?
          warn "#{s.inspect}: tag/classes on a #id selector are ignored"
        end
        return {path: nil, state: leaf_state(idc, s), id: idc.id}
      end

      # States on ANCESTOR compounds cannot be expressed internally (a
      # state belongs to the leaf's rule; containment-hover covers
      # `.tile:hover .name` through the tile's own rule) — warn, drop.
      compounds[0...-1].each do |comp|
        if !comp.states.empty? || comp.pseudo_element
          warn "#{s.inspect}: state on an ancestor compound — write it \
as the ancestor's own rule (`.tile:hover`), not on the descendant"
        end
      end

      segs = compounds.map { |c| segment(c) }
      if segs.any?(&.nil?)
        warn "#{s.inspect}: a compound without tag/class (states alone) \
— rule ignored"
        return nil
      end
      {path: segs.map(&.not_nil!).join('.'), state: leaf_state(compounds.last, s), id: nil}
    end

    # A compound → one path segment: the tag (or "*") plus the classes
    # SORTED (the canonical multi-class order — see module docs).
    # nil when the compound has neither (states alone).
    private def self.segment(comp : Compound) : String?
      parts = [] of String
      parts << comp.tag.not_nil! if comp.tag
      comp.classes.sort.each { |cl| parts << cl }
      parts.empty? ? nil : parts.join('.')
    end

    # The leaf compound's state key: pseudo-classes plus the
    # pseudo-element ("after"/"before" ride the same slot, the v1
    # `split_selector` convention). Multiple keys warn and keep the
    # LAST (v1 rindex-':' behavior).
    private def self.leaf_state(comp : Compound, s : String) : String?
      keys = comp.states.dup
      keys << comp.pseudo_element.not_nil! if comp.pseudo_element
      return nil if keys.empty?
      if keys.size > 1
        warn "#{s.inspect}: multiple pseudo-classes — only the last \
(#{keys.last.inspect}) is kept"
      end
      keys.last
    end

    # --- scanner ----------------------------------------------------------

    # Parses one compound starting at `pos`; returns the compound and
    # the position AFTER it (at whitespace, '>' or end). nil compound =
    # syntax error (already warned).
    private def self.parse_compound(s : String, start : Int32)
      comp = Compound.new
      i = start
      while i < s.size
        case c = s[i]
        when ' ', '\t', '>', ','
          break
        when '.'
          pair = read_token(s, i + 1, "empty .class name", s)
          return {nil, i} unless pair
          comp.classes << pair[0]
          i = pair[1]
        when '#'
          if comp.id
            warn "two #id parts — #{s.inspect} ignored"
            return {nil, i}
          end
          pair = read_token(s, i + 1, "empty #id name", s)
          return {nil, i} unless pair
          comp.id = pair[0]
          i = pair[1]
        when ':'
          two = s[i + 1]? == ':'
          pair = read_token(s, i + (two ? 2 : 1), "empty :state name", s)
          return {nil, i} unless pair
          if two
            comp.pseudo_element = pair[0]
          else
            comp.states << pair[0]
          end
          i = pair[1]
        when '*'
          if comp.tag || !comp.classes.empty? || comp.id
            warn "'*' must lead its compound — #{s.inspect} ignored"
            return {nil, i}
          end
          comp.tag = "*"
          i += 1
        else
          if ident_start?(c)
            if comp.tag || !comp.classes.empty? || comp.id
              warn "a tag must lead its compound — #{s.inspect} ignored"
              return {nil, i}
            end
            pair = read_token(s, i, "", s)
            return {nil, i} unless pair
            comp.tag = pair[0]
            i = pair[1]
          else
            warn "unexpected #{c.inspect} in a selector — #{s.inspect} \
ignored (functional pseudo-classes like :not(…) are not supported yet)"
            return {nil, i}
          end
        end
      end
      {comp, i}
    end

    # Reads an identifier at `pos`; nil (after warning `msg` when
    # non-empty) when nothing identifier-shaped starts there.
    private def self.read_token(s : String, pos : Int32, msg : String,
                                whole : String) : {String, Int32}?
      i = pos
      while i < s.size
        c = s[i]
        break unless c.ascii_letter? || c.number? || c == '-' || c == '_'
        i += 1
      end
      if i == pos
        warn "#{msg} — #{whole.inspect} ignored" unless msg.empty?
        return nil
      end
      {s[pos...i], i}
    end

    private def self.ident_start?(c : Char) : Bool
      c.ascii_letter? || c.number? || c == '-' || c == '_'
    end

    private def self.skip_ws(s : String, pos : Int32) : Int32
      while pos < s.size && (s[pos] == ' ' || s[pos] == '\t')
        pos += 1
      end
      pos
    end

    private def self.warn(msg : String) : Nil
      STDERR.puts "ecss selector: #{msg}"
    end
  end
end
