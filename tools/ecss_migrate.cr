# ecss_migrate — the v1 → v2 text converter (ECSS_v2.md §4, фаза 3).
#
# Rewrites a v1 `.ecss` file into the canonical v2 spelling WITHOUT
# re-parsing through the document model (comments and layout survive
# textually):
#
#   * selector lines — the v1 dotted scope path becomes the CSS
#     descendant combinator with a class dot on EVERY segment
#     (`card.label {` → `.card .label {`; the bare type-selector
#     spelling is v1-only, the v2 grammar rejects it); `#id`/
#     `:state`/`::after`/`*`/`[attr=value]` untouched;
#   * declarations — engine-key spellings become the canonical CSS
#     names (`padding.top:` → `padding-top:`, `stroke_width:` →
#     `border-width:`, `rounding:` → `border-radius:`, …), and
#     `transition.<key>: <ms>` becomes the shorthand
#     `transition: <key> <ms>ms`;
#   * `@ecss v1;` → `@ecss v2;` (a missing directive is prepended).
#
# @media headers, @keyframes blocks (frame labels are NOT selectors)
# and comments pass through unchanged. Selectors are validated through
# `Egui::CssSelector` after the rewrite — a broken one keeps its
# original text (with a warning).
#
# Usage:
#   crystal run tools/ecss_migrate.cr -- file.ecss [more.ecss …]
#   crystal run tools/ecss_migrate.cr -- --write file.ecss   # in place

require "../src/egui"

module EcssMigrate
  SELECTOR_RE = /\A(\s*)([^{\/\n]+?)(\s*\{)(.*)\z/
  DECL_RE     = /\A(\s*)([A-Za-z][\w-]*[.\w-]*?)(\s*:\s*)([^;]*)(;.*)\z/

  # `card.label` → `.card .label` (the v1 scope dot → descendant); EVERY
  # segment carries its class dot in v2 — the first included (the bare
  # type-selector spelling is v1-only, the v2 file grammar rejects it).
  # `#id`, `:state`, `::after`, `*` and `[attr=value]` parts carry no
  # class dot.
  private def self.rewrite_selector(sel : String) : String
    body = sel.strip
    lead = body.starts_with?('.') ? "." : ""
    body = body[1..] if lead == "."
    tokens = body.gsub('.', ' ').split(' ').reject(&.empty?)
    return body if tokens.empty? # e.g. a stray comment line
    first = tokens.shift
    rest = tokens.map { |t| dot_prefix(t) }
    rewritten = ([dot_prefix(first, lead)] + rest).join(' ')
    # Sanity: the result must parse (a broken v1 selector keeps its
    # original spelling with a warning).
    if Egui::CssSelector.compile(rewritten).nil?
      STDERR.puts "ecss_migrate: #{sel.inspect} does not parse after the \
rewrite — kept as-is"
      return sel.strip
    end
    rewritten
  end

  # One selector token: `#id`, `*` and `[attr=value]` parts stay as
  # written, a class name gains its dot (`lead` is a leading dot already
  # present in the source — never doubled).
  private def self.dot_prefix(token : String, lead : String = "") : String
    return token if token.starts_with?('#') || token.starts_with?('*') ||
                    token.starts_with?('[')
    token.starts_with?('.') ? token : "#{lead}.#{token}"
  end

  # One declaration line: the key remaps through the ecss v2 table
  # (engine key → CSS name) and `transition.<key>` flattens into the
  # shorthand. Value and trailing comment ride along untouched.
  private def self.rewrite_decl(line : String) : String
    m = line.match(DECL_RE)
    return line unless m
    indent, key, colon, value, rest = m[1], m[2], m[3], m[4], m[5]
    if key.starts_with?("transition.")
      name = key[11..]
      val = value.strip
      val = "#{val}ms" if val.to_f64? # a bare number means ms
      return "#{indent}transition: #{name} #{val}#{rest}"
    end
    if (css_key = Egui::Ecss::KEY_TO_CSS[key]?)
      return "#{indent}#{css_key}#{colon}#{value}#{rest}"
    end
    line
  end

  def self.convert(text : String) : String
    out = [] of String
    saw_version = false
    in_body = false      # between a selector's '{' and its '}'
    in_comment = false   # inside a multi-line /* */ comment
    kf_depth = 0         # inside an @keyframes block: lines pass as-is
    text.each_line do |raw|
      stripped = raw.strip
      # Multi-line block comment: a continuation line may contain '{'
      # and must never be mistaken for a selector.
      if in_comment
        in_comment = false if stripped.includes?("*/")
        out << raw
        next
      end
      # @keyframes blocks: labels ("from"/"50%") are not selectors —
      # pass everything through until the braces balance back out.
      if kf_depth > 0
        kf_depth += raw.count('{') - raw.count('}')
        out << raw
        next
      end
      if stripped.starts_with?("@keyframes")
        # Header's own '{' already counts via the difference; a header
        # WITHOUT a brace (body on following lines) still needs depth 1
        # — hence the floor, NOT a +1 (a +1 double-counted the header
        # brace and swallowed everything after the block).
        kf_depth = raw.count('{') - raw.count('}')
        kf_depth = 1 if kf_depth <= 0
        out << raw
        next
      end
      if stripped.starts_with?("@ecss")
        saw_version = true
        out << "@ecss v2;"
        next
      end
      if stripped.starts_with?("@media") || stripped.starts_with?("//") ||
         stripped.starts_with?("/*") || stripped.empty?
        # An unclosed /* opens a multi-line comment.
        if stripped.starts_with?("/*") && !stripped[2..].includes?("*/")
          in_comment = true
        end
        out << raw
        next
      end
      if stripped == "}"
        in_body = false # a rule (or @media block) closed
        out << raw
        next
      end
      if !in_body && (m = raw.match(SELECTOR_RE))
        out << "#{m[1]}#{rewrite_selector(m[2])}#{m[3]}#{m[4]}"
        in_body = true unless m[4].includes?('}')
        next
      end
      if in_body
        out << rewrite_decl(raw)
        in_body = false if stripped.ends_with?('}')
        next
      end
      out << raw
    end
    text_out = out.join('\n')
    # each_line/join drops a trailing newline the source had — keep it.
    text_out += '\n' if text.ends_with?('\n') && !text_out.ends_with?('\n')
    unless saw_version
      text_out = "@ecss v2;\n#{text_out}"
    end
    text_out
  end

  def self.run(args : Array(String)) : Nil
    write = false
    files = [] of String
    args.each do |a|
      if a == "--write"
        write = true
      else
        files << a
      end
    end
    if files.empty?
      STDERR.puts "usage: crystal run tools/ecss_migrate.cr -- [--write] \
file.ecss [more.ecss …]"
      exit 1
    end
    files.each do |f|
      text = File.read(f)
      converted = convert(text)
      if write
        File.write(f, converted)
        puts "#{f}: rewritten in place"
      else
        puts converted
      end
    end
  end
end

EcssMigrate.run(ARGV)
