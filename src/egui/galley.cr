# Simplified port of epaint's `Galley`/`LayoutJob` — laid-out text as
# rows of positioned run slices. Built by `Fonts#layout`; consumed by
# `Painter#paint_galley` (and later by TextEdit for caret geometry).

module Egui
  # One styled chunk of text (upstream `LayoutJob` section + format).
  # `family` routes the chunk through another font stack (`nil` = the
  # stack the galley is laid out with); `bold`/`italic` route to the
  # primary stack's REAL variant faces (`Context#fonts_for` — a missing
  # variant degrades to the nearest real face, never an emulation);
  # `strikethrough` paints a line through the row (like `underline`);
  # `background` paints a rounded chip BEHIND the run (inline code).
  class TextRun
    getter text : String
    getter size : Float64
    getter color : Color32?
    getter? underline : Bool
    getter? strikethrough : Bool
    getter family : String?
    getter? bold : Bool
    getter? italic : Bool
    getter background : Color32?

    def initialize(@text : String, @size : Float64,
                   @color : Color32? = nil, @underline : Bool = false,
                   @family : String? = nil, @bold : Bool = false,
                   @italic : Bool = false, @strikethrough : Bool = false,
                   @background : Color32? = nil)
    end

    # Value identity: two runs spelling the same text in the same style
    # ARE the same run. The paint cache keys on preset arrays that are
    # REBUILT every frame (markdown's HTML path) — identity hashing
    # would never hit, value hashing does.
    def hash : UInt64
      h = @text.hash &* 1_000_003_u64 &+ @size.hash
      h = h &* 1_000_003_u64 &+ @color.hash
      h = h &* 1_000_003_u64 &+ @underline.hash
      h = h &* 1_000_003_u64 &+ @family.hash
      h = h &* 1_000_003_u64 &+ @bold.hash
      h = h &* 1_000_003_u64 &+ @italic.hash
      h = h &* 1_000_003_u64 &+ @strikethrough.hash
      h &* 1_000_003_u64 &+ @background.hash
    end

    # The hasher protocol (Array#hash walks elements through it): the
    # default Reference#hash(hasher) keys on object_id, and the preset
    # runs are REBUILT every frame (markdown's HTML path) — without
    # this override `Array(TextRun)#hash` would churn per frame and the
    # RichLabel/Label preset keys would miss the paint cache forever
    # (the scrolled-away frame rebuilt every preset label each tick).
    def hash(hasher)
      hasher = @text.hash(hasher)
      hasher = @size.hash(hasher)
      hasher = @color.hash(hasher)
      hasher = @underline.hash(hasher)
      hasher = @family.hash(hasher)
      hasher = @bold.hash(hasher)
      hasher = @italic.hash(hasher)
      hasher = @strikethrough.hash(hasher)
      @background.hash(hasher)
      hasher
    end

    def ==(other : TextRun) : Bool
      text == other.text && size == other.size && color == other.color &&
        underline? == other.underline? && family == other.family &&
        bold? == other.bold? && italic? == other.italic? &&
        strikethrough? == other.strikethrough? &&
        background == other.background
    end
  end

  class Galley
    # A run sliced into a row: same style, positioned by x offset.
    class RowRun
      getter text : String
      getter x : Float64
      getter size : Float64
      getter color : Color32?
      getter? underline : Bool
      getter? strikethrough : Bool
      getter family : String?
      getter? bold : Bool
      getter? italic : Bool
      getter background : Color32?

      def initialize(@text : String, @x : Float64, @size : Float64,
                     @color : Color32?, @underline : Bool,
                     @family : String? = nil, @bold : Bool = false,
                     @italic : Bool = false,
                     @strikethrough : Bool = false,
                     @background : Color32? = nil)
      end
    end

    class Row
      getter runs : Array(RowRun)
      getter width : Float64
      getter height : Float64
      getter y : Float64
      # Baseline offset from the row's TOP — the SHARED baseline every
      # run in the row aligns on, computed by `Fonts#layout` from the
      # union em-box of the row's stacks (see WrapState#emit_row).
      # `Painter#paint_galley` converts it back into each run's
      # left-center anchor through that run's own metrics.
      getter ascent : Float64
      # True when a '\n' in the source text immediately precedes this
      # row (blank-line preservation and byte-offset mapping in
      # TextArea — wrap-broken rows are not preceded by a newline).
      getter? newline_before : Bool
      # True when the row was closed by a WRAP flush (the next word
      # didn't fit) rather than a '\n' or the end of the text —
      # `text-align: justify` stretches exactly these rows at paint
      # time (see Painter#paint_galley).
      getter? wrap_break : Bool

      def initialize(@runs : Array(RowRun), @width : Float64,
                     @height : Float64, @y : Float64, @ascent : Float64,
                     @newline_before : Bool = false,
                     @wrap_break : Bool = false)
      end

      # Joined row text, computed once — callers ask for it several
      # times a frame (row starts, caret geometry), and re-joining per
      # call allocates the whole buffer again on big galleys.
      @text_cache : String?

      def text : String
        @text_cache ||= @runs.map(&.text).join
      end
    end

    getter rows : Array(Row)
    getter size : Vec2
    # Character offset of each row start (see row_char_starts), lazily
    # built — mapping caret indexes is O(rows) and ran every frame
    # before, which pinned big galleys to a per-frame full scan.
    @row_starts : Array(Int32)?

    def initialize(@rows : Array(Row))
      width = @rows.map(&.width).max? || 0.0
      height = @rows.empty? ? 0.0 : @rows.last.y + @rows.last.height
      @size = Vec2.new(width, height)
    end

    # Character offset of each row start (size rows+1: the extra entry
    # is the phantom row after a trailing newline). A wrap break
    # consumes no character, a newline break consumes one.
    def row_char_starts : Array(Int32)
      @row_starts ||= begin
        starts = [0]
        @rows.each_with_index do |row, i|
          consumed = row.text.size
          consumed += 1 if @rows[i + 1]?.try(&.newline_before?) || false
          starts << starts[i] + consumed
        end
        starts
      end
    end

    # Character x-offset inside a row (caret geometry for TextEdit):
    # with a `resolve` closure each run's slice measures through ITS
    # stack (mono code, bold faces) at ITS size — the drawn widths; the
    # fallback measures the whole prefix with the row's dominant size
    # on one stack (callers whose rows are single-font: TextEdit,
    # TextArea). An empty galley has no rows — the caret sits at x=0.
    # Chip margins (Fonts#layout's add_margin) reserve advance width a
    # plain prefix measurement misses: each crossed chip contributes
    # its side paddings back, so the caret tracks the DRAWN positions.
    def x_at(row_index : Int32, char_index : Int32,
             fonts : Fonts,
             resolve : ((String?, Bool, Bool) -> Fonts)? = nil) : Float64
      row = @rows[row_index]?
      return 0.0 unless row
      chars = {char_index, row.text.size}.min
      if resolve
        x = 0.0
        consumed = 0
        row.runs.each do |run|
          break if consumed >= chars
          take = {chars - consumed, run.text.size}.min
          stack = resolve.call(run.family, run.bold?, run.italic?)
          x += stack.measure(run.text[0, take], run.size).x
          consumed += take
        end
      else
        size = row.runs.map(&.size).max? || fonts_default
        x = fonts.measure(row.text[0, chars], size).x
      end
      consumed = 0
      row.runs.each do |run|
        len = run.text.size
        if run.background
          if consumed + len <= char_index
            x += 2 * run.size * 0.4 # whole chip crossed: both pads
          elsif consumed < char_index
            x += run.size * 0.4     # caret inside the chip: left pad
          end
        end
        consumed += len
      end
      x
    end

    private def fonts_default : Float64
      16.0
    end
  end
end
