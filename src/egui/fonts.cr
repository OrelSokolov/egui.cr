# egui's font/text-measurement seam (fonts.rs upstream): the core needs
# `measure` to size widgets; the backend installs a real font
# (fontstash) while specs run headless with the monospace estimate.
#
# `layout` (epaint `Fonts::layout_job` → Galley) is a template method
# on top of `measure`: greedy word-wrap, newlines break rows, over-long
# words hard-break by character.

module Egui
  # One rasterized glyph for CPU-side text blending (Canvas2D#fill_text):
  # the coverage bitmap and its placement relative to the pen origin.
  # `pen_x`/`xoff` are fractional px, `ytop` is the bitmap top over the
  # baseline, `coverage` is w×h alpha bytes.
  struct GlyphCoverage
    getter pen_x : Float64
    getter xoff : Float64
    getter ytop : Int32
    getter w : Int32
    getter h : Int32
    getter coverage : Bytes

    def initialize(@pen_x, @xoff, @ytop, @w, @h, @coverage)
    end
  end

  abstract class Fonts
    # Estimated line height as a font-size factor (matches MonospaceFonts;
    # used by containers that need a row height before measuring).
    LINE_H_FACTOR = 1.3

    # Source font FILE this stack was built from (nil for synthetic
    # stacks) — `Context#primary_family_name` reads the weight axis
    # family through it. Set by the backends' from_system builders.
    property source_path : String? = nil

    # The backing atlas's current edge in px (1 for atlas-less stacks —
    # NoopFonts/synthetic). Draw paths normalize glyph pixel rects
    # against THIS (the atlas grows at runtime; baked Glyph UVs are a
    # bake-time snapshot).
    def atlas_size : Int32
      1
    end

    abstract def measure(text : String, size : Float64) : Vec2

    # Extra tracking between glyphs (px) — CSS `letter-spacing`. The
    # ATLAS backends fold it into `#measure`/`#walk` (added BETWEEN
    # glyphs, never after the last, so widths stay exact); headless
    # estimate stacks ignore it. Per-text overrides ride `TextCmd` and
    # temporarily swap this property (`#with_letter_spacing`) so
    # measurement and painting agree.
    property letter_spacing : Float64 = 0.0

    # Run `block` with the stack's tracking temporarily set to `ls`
    # (points) — measure/fit a spaced run exactly as `TextCmd` will
    # rasterize it. Restores the previous value afterwards.
    def with_letter_spacing(ls : Float64, &)
      saved = @letter_spacing
      @letter_spacing = ls
      begin
        yield
      ensure
        @letter_spacing = saved
      end
    end

    # Extra advance after each inter-word space (px) — CSS
    # `word-spacing`. Folds into measure/walk exactly like
    # `letter_spacing` (added AFTER a space glyph, so the following
    # words shift right); headless estimate stacks ignore it.
    property word_spacing : Float64 = 0.0

    # Run `block` with the stack's word gap temporarily set to `ws`
    # (px) — measure a spaced run exactly as the painted `TextCmd`
    # will rasterize it. Restores the previous value afterwards.
    def with_word_spacing(ws : Float64, &)
      saved = @word_spacing
      @word_spacing = ws
      begin
        yield
      ensure
        @word_spacing = saved
      end
    end

    # {ascender, descender} in px at a size (descender negative) — the
    # baseline geometry `#layout` bakes into each row. The estimate here
    # (em = 1.3×size) matches MonospaceFonts#measure's height; real
    # stacks override it with the face's metrics (AtlasFonts).
    def metrics_at(size : Float64) : {Float64, Float64}
      {size, -size * 0.3}
    end

    # The x-height in px at a size (the CSS `ex` unit): stacks with
    # face metrics (OS/2 `sxHeight`) override; the default here is the
    # engines' classic no-metrics fallback, 0.5em.
    def x_height_at(size : Float64) : Float64
      size * 0.5
    end

    # The `ch` unit (CSS): the advance width of "0" in the stack at
    # `size`. The generic measure covers every backend; stacks with a
    # cached glyph table may override.
    def ch_width_at(size : Float64) : Float64
      measure("0", size).x
    end

    # Memoized `measure` for STATIC text (label-like widgets — see
    # AtlasFonts#measure_cached for the cache design). The base class
    # and every non-AtlasFonts backend just measure; only the real
    # font stacks gain a cache, so headless specs see identical
    # behavior either way.
    def measure_cached(text : String, size : Float64) : Vec2
      measure(text, size)
    end

    # CPU-side glyph readback for text that must land in a software
    # buffer (Canvas2D#fill_text blends these through): pen positions
    # and coverage bitmaps at `size`. Stacks without a rasterized
    # atlas (synthetic headless ones) return nil — text painting is
    # a no-op there.
    def coverage_quads(text : String, size : Float64) : Array(GlyphCoverage)?
      nil
    end

    # Truncate `text` with an ellipsis so it measures at most
    # `max_width` (upstream's galley truncation). Returns the text
    # unchanged when it already fits, "…" when only the ellipsis
    # fits, "" when not even that does. Binary-searches the prefix
    # length through `measure_cached`, so a squeezed widget pays
    # O(log n) measures.
    def fit(text : String, size : Float64, max_width : Float64) : String
      # Sub-pixel tolerance: anchored/centered rects carry float dust
      # (a 0.5 anchoring factor makes a 92.8-wide cell 92.79999999999998)
      # — a fraction of a pixel of overflow must not cost the whole
      # last word to the ellipsis.
      return text if measure_cached(text, size).x <= max_width + 0.5
      ell = "…"
      return "" if measure_cached(ell, size).x > max_width
      chars = text.chars
      lo = 0
      hi = chars.size
      best = ell
      while lo < hi
        mid = (lo + hi) // 2
        candidate = chars[0, mid].join + "…"
        if measure_cached(candidate, size).x <= max_width
          best = candidate
          lo = mid + 1
        else
          hi = mid
        end
      end
      best
    end

    # Memoized layouts (upstream caches galleys in Fonts too): a
    # widget re-layouts its text every frame, so the cache must hold
    # the WHOLE on-screen working set (a real screen shows hundreds of
    # distinct texts — the html gallery holds ~400 galleys / ~200 KiB)
    # or nearly every frame is a full re-wrap.
    #
    # Bounded by a BYTE budget, not an entry count: entries range from
    # ~0.1 KiB (a label) to megabytes (one big document galley), so an
    # entry-count cap would either starve small texts or admit a
    # handful of huge ones. Eviction is generational (epaint
    # GalleyCache policy + the byte budget upstream lacks): entries
    # not used for LAYOUT_STALE_FRAMES frames go first, oldest first;
    # if still over budget the coldest go regardless of age; both
    # down to 3/4 of the budget (hysteresis, no boundary thrash). The
    # purge runs only when over budget — a frame that fits costs
    # nothing. `Context#end_frame` ticks the frame generation.
    LAYOUT_STALE_FRAMES = 3
    LAYOUT_MAX_ENTRIES  = 65_536
    DEFAULT_LAYOUT_BUDGET = 4 * 1024 * 1024 # 4 MiB — 20× a 4K text screen

    # The whole key a galley bakes in (see #layout): run style rides
    # the key because it is baked into the rows — a recolor of the
    # same text must never hit the differently-styled entry
    # (spec/layout_cache_spec.cr).
    struct LayoutKey
      getter text : String
      getter size : Float64
      getter max_width : Float64?
      getter color : Color32?
      getter? underline : Bool
      # strike must ride the key like underline: a struck galley
      # replaying for a plain (or vice versa) run paints the stale
      # decoration line (the galley's runs carry the flag)
      getter? strikethrough : Bool
      getter family : String?
      getter? bold : Bool
      getter? italic : Bool
      getter line_height : Float64?
      getter letter_spacing : Float64
      getter word_spacing : Float64
      # `text-align: justify`: stretched rows differ from the natural
      # ones — the flag must ride the key like the spacing values.
      getter justify : Bool

      def initialize(@text, @size, @max_width, @color, @underline,
                     @strikethrough, @family, @bold, @italic, @line_height,
                     @letter_spacing = 0.0, @word_spacing = 0.0,
                     @justify = false)
      end
    end

    private class LayoutCacheEntry
      getter galley : Galley
      getter bytes : Int64
      property last_used : UInt32

      def initialize(@galley, @bytes, @last_used)
      end
    end

    # Multi-run jobs (rich text, preset-run labels): the whole run list
    # folded into one UInt64 (text/size/color/decorations/family/flags
    # per run, plus the RESOLVED font stack's identity — a re-materialized
    # stack has different metrics) alongside the wrap width and the line
    # height. Fresh-but-equal run arrays hit the same entry; the single-
    # run cache above stays on its fine-grained struct key.
    struct MultiLayoutKey
      getter runs_hash : UInt64
      getter max_width : Float64?
      getter line_height : Float64?
      getter letter_spacing : Float64
      getter word_spacing : Float64
      getter justify : Bool

      def initialize(@runs_hash, @max_width, @line_height,
                     @letter_spacing = 0.0, @word_spacing = 0.0,
                     @justify = false)
      end
    end

    @layout_cache = {} of LayoutKey => LayoutCacheEntry
    @multi_layout_cache = {} of MultiLayoutKey => LayoutCacheEntry
    @layout_bytes = 0_i64
    @layout_gen = 0_u32
    # Byte budget of the layout cache (EGUI_LAYOUT_CACHE_BYTES overrides).
    property layout_cache_budget : Int64 = Fonts.default_layout_cache_budget

    # Cache stats (tests, the inspector, EGUI_LAYOUT_DEBUG reports).
    def layout_cache_entries : Int32
      @layout_cache.size + @multi_layout_cache.size
    end

    def layout_cache_bytes : Int64
      @layout_bytes
    end

    @@default_budget : Int64? = nil

    def self.default_layout_cache_budget : Int64
      @@default_budget ||= ENV["EGUI_LAYOUT_CACHE_BYTES"]?.try(&.to_i64?) ||
                            DEFAULT_LAYOUT_BUDGET.to_i64
    end

    # One more frame passed (Context#end_frame ticks this) — the age
    # basis for stale eviction.
    def tick_layout_cache : Nil
      @layout_gen &+= 1
    end

    # Lay styled runs out into rows. `max_width` nil = never wrap.
    # `resolve` maps a run's `family` + bold/italic flags to its font
    # stack (a `Context#fonts_for` closure) so runs tagged with another
    # family (inline monospace code) or a real variant face MEASURE
    # through that stack; nil measures everything through `self` (the
    # historical behavior — fine when no run carries a family/variant).
    # `line_height` nil = the LINE_H_FACTOR default; a paragraph-style
    # label passes a roomier factor (markdown body: 1.5) so decorated
    # runs (the inline-code chip) fit inside the line box.
    #
    # Single-run jobs (labels, textareas — the frame's volume) go
    # through the cache; multi-run jobs (rich text) share the same
    # budget through the folded MultiLayoutKey (their LayoutKey would
    # span runs — the fold is that key).
    def layout(runs : Array(TextRun),
               max_width : Float64? = nil,
               resolve : ((String?, Bool, Bool) -> Fonts)? = nil,
               line_height : Float64? = nil,
               justify : Bool = false) : Galley
      if runs.size == 1
        run = runs.first
        key = LayoutKey.new(run.text, run.size, max_width, run.color,
          run.underline?, run.strikethrough?, run.family, run.bold?,
          run.italic?, line_height, @letter_spacing, @word_spacing, justify)
        if (entry = @layout_cache[key]?)
          entry.last_used = @layout_gen
          Egui::Bench.count("fonts.layout.hit")
          return entry.galley
        end
        Egui::Bench.count("fonts.layout.miss")
        galley = Egui::Bench.span("Fonts#layout(miss)") do
          build_galley(runs, max_width, resolve, line_height, justify)
        end
        {% if env("EGUI_LAYOUT_DEBUG") %}
          STDERR.puts "layout MISS bytes=#{run.text.bytesize} size=#{run.size} mw=#{max_width} " \
                      "entries=#{@layout_cache.size} cache=#{@layout_bytes}"
        {% end %}
        bytes = galley_bytes(galley)
        @layout_cache[key] = LayoutCacheEntry.new(galley, bytes, @layout_gen)
        @layout_bytes += bytes
        purge_layout_cache
        galley
      elsif runs.empty?
        build_galley(runs, max_width, resolve, line_height, justify)
      else
        key = multi_run_key(runs, max_width, line_height, resolve, justify)
        if (entry = @multi_layout_cache[key]?)
          entry.last_used = @layout_gen
          Egui::Bench.count("fonts.layout.multi.hit")
          return entry.galley
        end
        Egui::Bench.count("fonts.layout.multi.miss")
        galley = Egui::Bench.span("Fonts#layout_multi(miss)") do
          build_galley(runs, max_width, resolve, line_height, justify)
        end
        bytes = galley_bytes(galley)
        @multi_layout_cache[key] = LayoutCacheEntry.new(galley, bytes, @layout_gen)
        @layout_bytes += bytes
        purge_layout_cache
        galley
      end
    end

    # The whole run list folded into one hash: per-run value fields plus
    # the identity of the font stack each run measures through (nil
    # family resolves through `self`; a re-materialized stack changes
    # identity and misses — its metrics may differ). The stack's current
    # `letter_spacing` rides the key too: `Fonts#with_letter_spacing`
    # mutates the SAME stack object, so identity alone can't tell a
    # spaced layout from an unspaced one.
    private def multi_run_key(runs : Array(TextRun), max_width : Float64?,
                              line_height : Float64?,
                              resolve : ((String?, Bool, Bool) -> Fonts)?,
                              justify : Bool = false) : MultiLayoutKey
      h = 0xcbf29ce484222325_u64
      runs.each do |r|
        stack = resolve ? resolve.call(r.family, r.bold?, r.italic?) : self
        rh = {r.text, r.size, r.color, r.underline?, r.strikethrough?,
              r.family, r.bold?, r.italic?, r.background,
              stack.object_id}.hash
        h = (h ^ rh) &* 0x100000001b3
      end
      MultiLayoutKey.new(h, max_width, line_height, @letter_spacing,
        @word_spacing, justify)
    end

    # Estimated heap cost of a cached galley (Boehm, 16-byte blocks):
    # String ≈ 48+bytes, Array ≈ 40+cap·8, Row ≈ 88, RowRun ≈ 112.
    # The order matters, not the exact byte.
    private def galley_bytes(galley : Galley) : Int64
      bytes = 112_i64 + galley.rows.size * 8
      galley.rows.each do |row|
        bytes += 88 + row.runs.size * 8
        row.runs.each { |r| bytes += 112 + r.text.bytesize }
      end
      bytes
    end

    # Over budget: stale (unused for LAYOUT_STALE_FRAMES) entries out
    # first, oldest first; then the coldest whatever their age — both
    # down to 3/4 of the budget so the boundary does not thrash.
    private def purge_layout_cache : Nil
      return if @layout_bytes <= @layout_cache_budget &&
                @layout_cache.size + @multi_layout_cache.size < LAYOUT_MAX_ENTRIES
      stale_then_cold(@layout_cache) { |k| evict_layout(k) }
      if @layout_bytes > @layout_cache_budget * 3 // 4
        stale_then_cold(@multi_layout_cache) { |k| evict_multi_layout(k) }
      end
    end

    # Stale entries (unused for LAYOUT_STALE_FRAMES) first, oldest
    # first; the block evicts — the loop breaks once the budget target
    # is met.
    private def stale_then_cold(cache : Hash(K, V),
                                &evict : K ->) forall K, V
      target = @layout_cache_budget * 3 // 4
      gen = @layout_gen.to_i32
      cache.select { |_k, e| gen - e.last_used.to_i32 >= LAYOUT_STALE_FRAMES }
        .to_a.sort_by! { |_k, e| e.last_used }
        .each do |k, _e|
          break if @layout_bytes <= target
          evict.call(k)
        end
      if @layout_bytes > target
        cache.to_a.sort_by! { |_k, e| e.last_used }
          .each do |k, _e|
            break if @layout_bytes <= target
            evict.call(k)
          end
      end
    end

    private def evict_layout(key : LayoutKey) : Nil
      if (entry = @layout_cache.delete(key))
        @layout_bytes -= entry.bytes
        Egui::Bench.count("fonts.layout.evict")
      end
    end

    private def evict_multi_layout(key : MultiLayoutKey) : Nil
      if (entry = @multi_layout_cache.delete(key))
        @layout_bytes -= entry.bytes
        Egui::Bench.count("fonts.layout.evict")
      end
    end

    # protected (not private): NoopFonts overrides this to fake the
    # shaping while inheriting #layout's galley cache — an overridden
    # #layout would bypass the cache and re-allocate every galley every
    # frame, making the EGUI_NOFONTS A/B leg measure allocator churn,
    # not "everything except fonts".
    protected def build_galley(runs : Array(TextRun),
                               max_width : Float64?,
                               resolve : ((String?, Bool, Bool) -> Fonts)?,
                               line_height : Float64?,
                               justify : Bool = false) : Galley
      state = WrapState.new(self, max_width, resolve, line_height, justify,
        @letter_spacing, @word_spacing)

      # Chip padding boundaries: entering a backgrounded-run streak
      # reserves its left pad (sized by the chip run), leaving reserves
      # the right pad (sized by the LAST chip run — the chip's size,
      # not the following prose's). A streak running to EOF owes its
      # right margin after the loop.
      prev_bg = false
      last_bg_run : TextRun? = nil
      tokenize(runs).each do |text, run, kind|
        bg = !run.background.nil?
        if bg != prev_bg
          margin_run = bg ? run : last_bg_run
          state.add_margin(margin_run.not_nil!) if margin_run
          last_bg_run = bg ? run : nil
          prev_bg = bg
        end
        case kind
        when :break  then state.break_row
        when :space  then state.add_space(text, run)
        when :word   then state.add_word(text, run)
        end
      end
      state.add_margin(last_bg_run.not_nil!) if last_bg_run
      state.flush

      Galley.new(state.rows)
    end

    # Greedy word-wrap accumulator: collects (text, style, width)
    # tokens into rows, merging same-style neighbours. Each token
    # carries the width it was measured at — build_row just sums them
    # instead of re-measuring every token (measure is the expensive
    # call; wrap already paid for it once). Tokens keep the whole
    # source TextRun for style: measuring goes through the run's
    # family stack (see #stack_for), and build_row copies its
    # size/color/underline/family/bold/italic into the RowRun.
    #
    # The `>` thresholds compare with the layout epsilon
    # (`LAYOUT_EPSILON`, see math.cr) — the standard layout-engine
    # policy for line breaking (Blink/WebKit do the same). The room a
    # wrapped label lays out against can carry sub-pixel float dust:
    # `Rect` stores min+max, so a room read back through coordinates
    # (`(min + w) − min`) can land an ULP (~1e-13) BELOW the galley's
    # exact width — and a strict `>` then costs the whole last word to
    # that hair (an exactly-fitting flex-centered caption wrapped onto
    # a second line: the splash-tag bug on 392.727…pt phone screens).
    # Genuinely wider text still wraps.
    private class WrapState
      alias Token = Tuple(String, TextRun, Float64)

      getter rows = [] of Galley::Row
      property tokens = [] of Token
      property width = 0.0
      property height = 0.0
      property y = 0.0
      # Union em-box of the tokens buffered for the row to be emitted:
      # max ascent / deepest descent across their stacks. Empty row →
      # {0, 0} → ascent = height/2 (the old row-center anchor).
      property asc = 0.0
      property desc = 0.0
      # Whether the row to be emitted sits right after a '\n' break
      # (blank lines emit empty rows so byte offsets stay mappable).
      property newline_before = false
      # CSS `text-align: justify`: non-final lines (the ones closed by
      # a WRAP flush, not by '\n' or the end of the text) stretch to
      # `max_width` — the free space distributes over the line's word
      # gaps, line-end spaces trim first (see #emit_row).
      property? justify : Bool = false
      # Whether the row being buffered was closed by a wrap flush (the
      # add_word overflow) — the justify trigger. Explicit newlines and
      # the final flush leave it false (CSS: the line before a forced
      # break and the last line stay start-aligned).
      property wrap_flush = false

      def initialize(@fonts : Fonts, @max_width : Float64?,
                     @resolve : ((String?, Bool, Bool) -> Fonts)?,
                     @line_height : Float64?, justify : Bool = false,
                     @tracking : Float64 = 0.0, @word_gap : Float64 = 0.0)
        @justify = justify
      end

      # The stack a token measures through: the run's family + variant
      # flags resolved through the caller's resolver (Context#fonts_for),
      # `self` for family-less runs or when nobody resolved (headless
      # callers).
      private def stack_for(family : String?, bold : Bool,
                            italic : Bool) : Fonts
        if family.nil? && !bold && !italic
          @fonts
        elsif (r = @resolve)
          r.call(family, bold, italic)
        else
          @fonts
        end
      end

      # A token measurement through its stack. `self` already carries
      # the outer `with_letter_spacing`/`with_word_spacing` (Label#ui
      # wraps the whole layout); a RESOLVED stack (another family or a
      # variant face — Ahem via `font:` on the run) is a different
      # object with zero spacing of its own — the outer values must
      # ride it or the wrap measures narrower than the paint (the
      # painted TextCmd carries the values per-run, glyphs shifted
      # past the galley's own row width — a wrap test wrapping too
      # early/late).
      private def measure_token(stack : Fonts, text : String,
                                size : Float64) : Float64
        if stack.same?(@fonts)
          stack.measure(text, size).x
        else
          stack.with_word_spacing(@word_gap) do
            stack.with_letter_spacing(@tracking) do
              stack.measure(text, size).x
            end
          end
        end
      end

      def flush : Nil
        # A trailing '\n' still owes an empty final row; a wrap flush
        # with nothing buffered owes nothing.
        return if @tokens.empty? && !@newline_before
        emit_row
      end

      def break_row : Nil
        # A newline always ends the current line — even an empty one.
        emit_row
        @newline_before = true
      end

      private def emit_row : Nil
        # The wrap-break flag rides the row: `text-align: justify`
        # stretches exactly these rows, at PAINT time (the painted run
        # re-shapes its merged text through the stack's spacing — a
        # layout-time stretch would be clobbered by that re-shape).
        wrap_break = @wrap_flush
        @wrap_flush = false
        # CSS text processing: a line-END space is removed from the
        # line box. A wrap flush leaves the boundary space token on
        # the row (the row text — caret/selection byte offsets — stays
        # intact), but its advance must not count toward the row
        # width, or the galley — and with it every block box that
        # hugs its wrapped content — inflates by the space's width
        # (the background-root-010 corpus: the body box grew ~4px past
        # its containing block).
        if wrap_break
          trim = 0.0
          @tokens.reverse_each do |text, _, w|
            break unless !text.empty? && text.each_char.all? &.==(' ')
            trim += w
          end
          @width -= trim if trim > 0.0
        end
        height = (@height > 0 ? @height : 16.0) *
                 (@line_height || LINE_H_FACTOR)
        # Shared baseline of the row, from the union em-box (max ascent
        # to deepest descent over the row's runs): the em box CENTERS
        # in the row box, so the baseline sits (asc+desc)/2 — the
        # em-center-to-baseline offset — below the row center. That is
        # exactly the legacy `TextCmd` row-center anchor (its baseline
        # conversion is pos.y + (asc+desc)/2, NOT + em/2: em/2 would
        # drop every row by |desc| and read as top padding inside
        # bordered fields). An explicit line_height only grows the row
        # box, so the extra leading splits half above / half below the
        # em box (CSS half-leading) with no separate formula. Either
        # way mixed rows (inline code) align on ONE baseline instead of
        # per-font centers.
        ascent = (height + @asc + @desc) / 2.0
        @rows << build_row(@tokens, @y, height, ascent, @newline_before,
          wrap_break, row_width: @width)
        @y += height
        @tokens = [] of Token
        @width = 0.0
        @height = 0.0
        @asc = 0.0
        @desc = 0.0
        @newline_before = false
      end

      def add_space(text : String, run : TextRun) : Nil
        stack = stack_for(run.family, run.bold?, run.italic?)
        w = measure_token(stack, text, run.size)
        @tokens << {text, run, w}
        @width += w
        @height = {@height, run.size}.max
        asc, desc = stack.metrics_at(run.size)
        @asc = {@asc, asc}.max
        @desc = {@desc, desc}.min
      end

      # Reserve horizontal room for a chip's padding (a backgrounded
      # run): an EMPTY token of pad width, so the chip — which extends
      # run.size*0.4 beyond its glyphs on each side — never overlaps
      # the neighbouring text's advances (CSS inline padding takes
      # horizontal space; the empty token keeps the row text, and with
      # it caret/selection indexes, unchanged).
      def add_margin(run : TextRun) : Nil
        w = run.size * 0.4
        @tokens << {"", run, w}
        @width += w
      end

      def add_word(word : String, run : TextRun) : Nil
        stack = stack_for(run.family, run.bold?, run.italic?)
        w = measure_token(stack, word, run.size)
        if (mw = @max_width) && !@tokens.empty? &&
           @width + w > mw + LAYOUT_EPSILON
          @wrap_flush = true
          flush
        end
        # Metrics land AFTER the wrap-flush: emit_row zeroed the union
        # em-box when it closed the previous row, and the flushed word
        # belongs to the NEW one. Setting them before the flush fed the
        # old row this word's metrics and left the new row's box empty —
        # a single-word wrap row (the last line breaking alone) then
        # emitted ascent = height/2 and drew its glyphs |desc| too high.
        @height = {@height, run.size}.max
        asc, desc = stack.metrics_at(run.size)
        @asc = {@asc, asc}.max
        @desc = {@desc, desc}.min
        # CSS `overflow-wrap: normal` (the initial value): a word longer
        # than the whole line is NOT broken — it overflows the line box
        # (a break inside a word needs `overflow-wrap`/`word-break`,
        # which the engine doesn't implement). The WPT ui/overflow-
        # applies-to corpus hangs on this: `XXXXX` at 20px Ahem in a
        # 90px cell must stay one 100px unbreakable unit.
        @tokens << {word, run, w}
        @width += w
      end

      private def build_row(tokens : Array(Token), y : Float64,
                            height : Float64, ascent : Float64,
                            newline : Bool, wrap_break : Bool = false,
                            row_width : Float64? = nil) : Galley::Row
        runs = [] of Galley::RowRun
        x = 0.0
        tokens.each do |text, run, width|
          # An EMPTY token (a chip side margin — see #add_margin) is
          # pure advance width: no run, so a following same-style run
          # starts after the margin instead of merging back over it.
          if text.empty?
            x += width
            next
          end
          last = runs.last?
          if last && last.size == run.size && last.color == run.color &&
             last.underline? == run.underline? &&
             last.strikethrough? == run.strikethrough? &&
             last.background == run.background &&
             last.family == run.family &&
             last.bold? == run.bold? && last.italic? == run.italic?
            runs[-1] = Galley::RowRun.new(last.text + text, last.x,
              run.size, run.color, run.underline?, run.family,
              run.bold?, run.italic?, run.strikethrough?, run.background)
          else
            runs << Galley::RowRun.new(text, x, run.size, run.color,
              run.underline?, run.family, run.bold?, run.italic?,
              run.strikethrough?, run.background)
          end
          x += width
        end
        # The trimmed row width (line-end spaces excluded — see
        # #emit_row); nil keeps the token-sum for every other caller.
        Galley::Row.new(runs, row_width || x, height, y, ascent, newline,
          wrap_break)
      end
    end

    # Byte-wise tokenizer: word = maximal run of non-space non-newline
    # bytes, spaces = one merged run, '\n' = a break each. Cutting on
    # byte offsets is UTF-8-safe (space/newline are ASCII, multibyte
    # sequences never contain them) and avoids the per-character string
    # building the old loop did — that was quadratic in word length and
    # re-ran over the whole buffer on every layout.
    private def tokenize(runs : Array(TextRun)) : Array(Tuple(String, TextRun, Symbol))
      tokens = [] of Tuple(String, TextRun, Symbol)
      runs.each do |run|
        text = run.text
        bytes = text.to_unsafe
        size = text.bytesize
        i = 0
        while i < size
          case bytes[i]
          when 0x0A # '\n'
            tokens << {"\n", run, :break}
            i += 1
          when 0x20 # ' '
            j = i + 1
            while j < size && bytes[j] == 0x20
              j += 1
            end
            tokens << {text.byte_slice(i, j - i), run, :space}
            i = j
          else
            j = i + 1
            while j < size && bytes[j] != 0x20 && bytes[j] != 0x0A
              j += 1
            end
            tokens << {text.byte_slice(i, j - i), run, :word}
            i = j
          end
        end
      end
      tokens
    end
  end

  # Headless fallback: fixed-ratio monospace metrics. Deterministic —
  # specs rely on layout being identical across frames.
  class MonospaceFonts < Fonts
    CHAR_W = 0.6
    LINE_H = LINE_H_FACTOR

    def measure(text : String, size : Float64) : Vec2
      # Allocation-free scan (the old split-per-call added up on big
      # layouts): count lines and the widest line's characters.
      lines = 1
      widest = 0
      current = 0
      text.each_char do |ch|
        if ch == '\n'
          lines += 1
          widest = current if current > widest
          current = 0
        else
          current += 1
        end
      end
      widest = current if current > widest
      Vec2.new(widest * size * CHAR_W, lines * size * LINE_H)
    end
  end

  # NOOP font renderer — the "render nothing" choice of the renderer
  # selection (`EGUI_NOFONTS=1` installs it globally, see
  # Context#fonts=; a bench can also assign it directly). Measurement
  # is the same allocation-free character estimate as MonospaceFonts,
  # so layout GEOMETRY (label rects, row heights) stays comparable —
  # but `build_galley` never shapes glyphs or builds a real galley:
  # every text becomes one empty-run row of the estimated size, so
  # paint_galley emits nothing and no atlas/raster work ever happens.
  # The frame cost this isolates is everything-except-fonts.
  class NoopFonts < MonospaceFonts
    # One shared empty run list — rows are immutable once built.
    EMPTY_RUNS = [] of Galley::RowRun

    # EGUI_NOFONTS=1 selects this stack globally: Context#fonts= (and
    # the constructor default) swap it in whatever the app/backend
    # installs, and the Context resolvers (#fonts_for, #mono_font)
    # short-circuit to it, so NO slot (mono, bold/italic variants,
    # named families) leaks a real stack. Read once per process.
    def self.selected? : Bool
      @@selected ||= (env = ENV["EGUI_NOFONTS"]?) ? env != "0" : false
    end

    # The shared instance the resolvers hand out (#measure is pure;
    # #layout's galley cache lives on it — one per process).
    def self.instance : NoopFonts
      @@instance ||= new
    end

    # Overriding #layout here would bypass the inherited galley cache
    # (every call re-allocating a Galley+Row and re-scanning the text —
    # hundreds of labels/frame of allocator churn). Instead only the
    # shaping is faked: #layout's cache machinery stays, and a MISS
    # builds one empty-run row of the estimated size, so paint_galley
    # emits nothing and no atlas/raster work ever happens.
    protected def build_galley(runs : Array(TextRun),
                               max_width : Float64?,
                               resolve : ((String?, Bool, Bool) -> Fonts)?,
                               line_height : Float64?,
                               justify : Bool = false) : Galley
      first = runs.first?
      text = first ? (runs.size == 1 ? first.text : runs.map(&.text).join) : ""
      size = first.try(&.size) || 16.0
      row = Galley::Row.new(EMPTY_RUNS, measure(text, size).x,
        size * (line_height || LINE_H), 0.0, size)
      Galley.new([row])
    end
  end
end
