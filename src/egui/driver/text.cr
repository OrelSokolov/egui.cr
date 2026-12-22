# Crystal text stack. This file holds the glyph-atlas infrastructure
# shared by the font backends:
#
#   * AtlasFonts — the `Egui::Fonts` base: a shared coverage (R8)
#     atlas that starts at 1024² and grows on demand (see GlyphAtlas),
#     a {glyph id, size} glyph cache and one
#     walk (fractional advances + kerning) used by both measure and draw.
#     Draw-side, glyph quads snap to whole screen pixels.
#   * CrystalFonts (src/egui/driver/crystalfonts.cr) — the primary backend: the
#     freetype-cr GitHub shard (SFNT + ttinterp hinter + ftgrays
#     rasterizer, pure Crystal). What release builds always run on.
#   * FreetypeFonts (src/egui/driver/freetype.cr) — a C-FFI binding of the system
#     libfreetype: real hinted bitmaps, used as a DEV-build accelerator
#     behind C_EXTENSIONS (debug codegen is 10-100x slower; the C library
#     is fast regardless of Crystal's flags).
#
# All bake coverage with the contrast curve upstream uses for dark mode:
# alpha = 2c - c^2 (FontColorTransferFunction::TwoCoverageMinusCoverageSq).

module Egui
  module Driver
    # C-accelerators (C-FFI FreeType, the C NanoSVG shim): a dev-only
    # convenience, off by default — a fresh clone builds a self-contained
    # pure-Crystal UI with no libfreetype. Enabled by `USE_C_EXTENSIONS=1`
    # in the repo root's .env (or in the build environment); --release
    # NEVER uses them. Compile-time, so the C code is not even linked
    # when off. (Must expand to a plain Bool literal: macro-`if` over a
    # non-literal constant would read back as an always-truthy AST node
    # from other files' `{% if %}`s.)
    {% begin %}
      {% cext = false %}
      {% unless flag?(:release) %}
        {% dotenv = read_file?(".env") || "" %}
        {% env_val = env("USE_C_EXTENSIONS") || "" %}
        # Line-anchored so the commented line in .env.example stays off.
        {% cext = (env_val == "1") ||
                   dotenv.starts_with?("USE_C_EXTENSIONS=1") ||
                   dotenv.includes?("\nUSE_C_EXTENSIONS=1") %}
      {% end %}
      C_EXTENSIONS = {{ cext }}
    {% end %}
    # A rasterized glyph: atlas rect + placement relative to the pen.
    # u0..v1 are normalized against the atlas size AT BAKE TIME — an
    # atlas GROWTH changes the normalization, so the draw paths emit
    # UVs from the pixel rect against the CURRENT size (sokol.cr); the
    # fields stay for specs/debug tooling.
    struct Glyph
      getter u0, v0, u1, v1 : Float32 # atlas UVs
      getter ax, ay : Int32           # atlas slot (px; 0,0 for blanks)
      getter w, h : Int32             # bitmap size (0 = blank glyph)
      getter xoff : Float64           # left bearing (px, fractional)
      getter ytop : Int32             # bitmap top over baseline (px)
      getter advance : Float64        # pen advance (px, fractional)

      def initialize(@u0 : Float32, @v0 : Float32, @u1 : Float32, @v1 : Float32,
                     @ax : Int32, @ay : Int32, @w : Int32, @h : Int32,
                     @xoff : Float64, @ytop : Int32, @advance : Float64)
      end
    end

    # The `Egui::Fonts` implementation shared by the font backends:
    # CrystalFonts (crystalfonts.cr, primary) and FreetypeFonts
    # (freetype.cr, C-FFI dev accelerator). One coverage atlas + glyph
    # cache, one walk (fractional advances + kerning) for both measure
    # and draw; a backend implements glyph production and metrics.
    abstract class AtlasFonts < Egui::Fonts
      # The atlas this stack bakes into: its OWN (constructor default —
      # specs, standalone tools) or a SHARED one (the Sokol registry
      # hands every stack it creates — `fonts_from_system` included —
      # one atlas, so five faces cost one texture, not five).
      getter atlas : GlyphAtlas
      @atlas_epoch : UInt32

      # See `Fonts#atlas_size` — the live size of the backing atlas.
      def atlas_size : Int32
        @atlas.size
      end

      def initialize(atlas : GlyphAtlas? = nil)
        @atlas = atlas || GlyphAtlas.new(ATLAS_START)
        @atlas_epoch = @atlas.epoch
        @glyphs = {} of {Int32, Int32} => Glyph # {glyph id, size*10} -> glyph
        @needs_reset = false
      end

      abstract def loaded? : Bool
      abstract def glyph_index(codepoint : Int32) : Int32
      # Kerning between two glyph ids (px) at the given size.
      abstract def kern_px(prev_gid : Int32, gid : Int32, size : Float64) : Float64
      # {ascender, descender} in px for a size (descender negative).
      abstract def metrics_at(size : Float64) : {Float64, Float64}
      protected abstract def build_glyph(gid : Int32, size : Float64) : Glyph

      # `letter_spacing` lives on `Egui::Fonts` (per-text tracking;
      # backends whose glyph placement reads tighter than their
      # reference open the global up — live-tunable: fontpreview
      # exposes it).

      # Pixels per point the draw path rasterizes at (set by the backend
      # each frame; 1.0 headless). Hinted advances are per-ppem, NOT
      # linear in size — SF Mono advances 7.0px at 14pt but 15px at the
      # retina draw size (28px) — so `measure` must walk the run at the
      # same physical size the glyphs will be drawn at and fold the
      # width back to points, or every widget lays out on advances the
      # painter then exceeds (in a terminal grid the cursor visibly
      # drifts off the text).
      property scale : Float64 = 1.0

      # --- Egui::Fonts -------------------------------------------------------

      def measure(text : String, size : Float64) : Egui::Vec2
        return Egui::Vec2.zero if text.empty? || !loaded?
        width = walk(text, size * @scale) { |_, _| } / @scale
        asc, desc = metrics_at(size)
        Egui::Vec2.new(width, asc - desc)
      end

      # Memoized `measure` for STATIC text (labels, captions, button
      # texts — strings that return frame after frame unchanged).
      # Anything the user types into (TextEdit/TextArea/…) keeps calling
      # #measure: its content churns per keystroke, and dead entries
      # would only pollute the map.
      #
      # The same (text, physical size, tracking) always walks to the
      # same width — advances and kerning are per-glyph constants of
      # the font — so no invalidation is ever needed for correctness:
      # every width input (draw size = size * scale, letter_spacing)
      # rides the key. Memory is bounded by TWO guards: a LENGTH filter
      # (unbounded distinct strings — buffer lines, caret prefixes —
      # must never land here) and a COUNT cap with clear-on-overflow
      # (every dropped entry rebuilds in one walk, cheaper than LRU
      # bookkeeping on every hit).
      MEASURE_CACHE_TEXT_MAX = 64
      MEASURE_CACHE_MAX      = 8192
      @measure_cache = {} of {String, Int32, Int32, Int32} => Float64

      def measure_cached(text : String, size : Float64) : Egui::Vec2
        return Egui::Vec2.zero if text.empty? || !loaded?
        asc, desc = metrics_at(size)
        key = {text, size_key(size * @scale), size_key(@letter_spacing),
               size_key(@word_spacing)}
        if (width = @measure_cache[key]?)
          Egui::Bench.count("fonts.measure_cached.hit")
          return Egui::Vec2.new(width, asc - desc)
        end
        Egui::Bench.count("fonts.measure_cached.miss")
        width = Egui::Bench.span("Fonts#measure_cached(miss)") do
          walk(text, size * @scale) { |_, _| } / @scale
        end
        @measure_cache.clear if @measure_cache.size >= MEASURE_CACHE_MAX
        @measure_cache[key] = width
        Egui::Vec2.new(width, asc - desc)
      end

      # Walk the run exactly like the draw path does (fractional advances +
      # kerning), yielding (pen_x, glyph) per char. Returns the final pen.
      # The arithmetic lives in #shape_run — its result is memoized, so a
      # static run pays one hash lookup per frame instead of a per-char
      # cmap + kern + cache sweep (see #shape_run).
      def walk(text : String, size : Float64, & : Float64, Glyph -> Nil) : Float64
        return 0.0 if text.empty? || !loaded?
        run = shape_run(text, size)
        ids = run.ids
        pens = run.pens
        i = 0
        n = ids.size
        while i < n
          yield pens[i], glyph(ids[i], size)
          i += 1
        end
        run.width
      end

      # One shaped run — the memoized body of #walk: glyph ids and pen
      # positions per char plus the final width. Shaping is a constant of
      # the immutable font file (advances and kerning are per-glyph
      # constants), so a (text, 0.1px size, tracking) always shapes to the
      # same numbers — no invalidation is ever needed for them, only for
      # the BAKED flag: an atlas reset wipes the pixels (and #glyph's
      # epoch check drops the UV cache); #shape_run re-bakes eagerly so
      # `touch` can never serve stale UVs. This is the hot path a static
      # frame's `touch` rides: re-touching unchanged text used to re-shape
      # every run per char (cmap probe + kern + glyph cache lookups, two
      # tuple allocations per glyph) just to learn everything was already
      # baked — now it collapses to one cache hit.
      #
      # Bounded like the kern cache: clear-on-overflow (a dropped entry
      # reshapes in one walk — cheaper than LRU bookkeeping on every hit)
      # and a length filter. The filter is looser than measure cache's
      # 64 chars: paragraphs are exactly where per-frame re-shaping hurt
      # most, and draw-side text is widget-rendered, not user churn.
      private class ShapeRun
        getter ids = [] of Int32
        getter pens = [] of Float64
        property baked = false
        property width : Float64

        def initialize(@width : Float64 = 0.0)
        end
      end

      SHAPE_CACHE_TEXT_MAX = 256
      SHAPE_CACHE_MAX      = 4096
      @shape_cache = {} of {String, Int32, Int32, Int32} => ShapeRun

      # Scratch run for the UNCACHED shape path. Nobody retains a
      # ShapeRun past its caller — #walk iterates and returns the
      # width, #touch bakes and returns nil; the cache holds the only
      # persistent copies — so a cache miss can fill ONE reusable run
      # instead of birthing (and regrowing) a fresh one per miss.
      # Without it, every uncached shape (long paragraphs, the HUD's
      # per-frame-changing strings) re-grew ids/pens from zero each
      # time (~2 KB/frame in the steady bench frame — caught by the
      # alloc log); with it the capacity stabilizes and the
      # stationary frame stops allocating. Safe because the fill loop
      # yields nothing and #glyph never shapes (no reentry).
      @scratch_run = ShapeRun.new

      # Codepoints already reported missing from this stack (see
      # #warn_missing_glyph): a label re-measured every frame must
      # not re-spam the log, so the dedupe is per codepoint per
      # process, not per shape-cache miss.
      @warned_missing = Set(Int32).new

      private def shape_run(text : String, size : Float64) : ShapeRun
        key = {text, size_key(size), size_key(@letter_spacing),
               size_key(@word_spacing)}
        if (run = @shape_cache[key]?)
          if run.baked && @atlas_epoch == @atlas.epoch
            return run # every glyph baked, UVs valid — nothing to do
          end
          if @atlas_epoch != @atlas.epoch
            # A (shared-)atlas reset wiped the pixels — the story #glyph
            # tells lazily, told here eagerly: drop the UV cache, re-bake
            # every glyph of the run on the spot.
            @atlas_epoch = @atlas.epoch
            @glyphs.clear
          end
          run.ids.each { |gid| glyph(gid, size) }
          run.baked = true
          return run
        end
        run = text.size <= SHAPE_CACHE_TEXT_MAX ? ShapeRun.new : @scratch_run
        run.ids.clear
        run.pens.clear
        run.baked = false
        pen = 0.0
        prev = 0
        text.each_char_with_index do |ch, idx|
          # Line separators are whitespace, never glyphs: #layout breaks
          # rows on them, but a direct measure/walk caller passing raw
          # multi-line text used to look U+000A up in the cmap — a
          # .notdef blank box plus a spurious "no glyph" warning.
          next if ch == '\n' || ch == '\r'
          gid = glyph_index(ch.ord)
          warn_missing_glyph(ch) if gid == 0
          pen += kern_at(prev, gid, size) if prev > 0
          pen += letter_spacing if idx > 0
          g = glyph(gid, size) # bakes on first sight
          run.ids << gid
          run.pens << pen
          pen += g.advance
          # CSS `word-spacing`: the extra advance rides AFTER each word
          # separator (U+0020 and U+00A0 — CSS Text's word-separator
          # characters), shifting the following words right.
          pen += @word_spacing if @word_spacing != 0.0 &&
                                 (ch == ' ' || ch == '\u{00A0}')
          prev = gid
        end
        run.width = pen
        run.baked = true # shape_run bakes every glyph it records
        if text.size <= SHAPE_CACHE_TEXT_MAX
          @shape_cache.clear if @shape_cache.size >= SHAPE_CACHE_MAX
          @shape_cache[key] = run
        end
        run
      end

      # A codepoint with no glyph anywhere in this stack (gid 0 =
      # .notdef) draws a blank box or nothing at all — and used to
      # fail silently. Warn ONCE per codepoint (deduped through
      # @warned_missing), naming the char we tried to render — the
      # character itself and its U+ codepoint — and the font it was
      # missing from. This is the shaping seam: both backends
      # (Crystal chain, C-FFI FreeType) and both consumers (measure
      # and paint) shape every run through #shape_run, so one hook
      # reports them all.
      private def warn_missing_glyph(ch : Char) : Nil
        return if @warned_missing.includes?(ch.ord)
        @warned_missing << ch.ord
        Egui::Log.warn "no glyph for #{ch.inspect} (U+#{"%04X" % ch.ord}) " \
                       "in #{font_label} — rendered as .notdef"
      end

      # What the missing-glyph warning names this stack by: the
      # primary face's file (both backends' from_system builders set
      # source_path), or the class when no file is known.
      protected def font_label : String
        (path = source_path) ? File.basename(path) : self.class.name
      end

      # Memoized kerning in front of the backend FFI: kerning is a
      # constant per (glyph pair, size) of the immutable font file, so
      # no invalidation is ever needed. Real text touches a few hundred
      # distinct pairs; the cap exists only as a hard bound (a sythetic
      # sweep over every glyph pair of a CJK font would be huge) —
      # clear-on-overflow like the measure cache.
      KERN_CACHE_MAX = 65_536
      @kern_cache = {} of {Int32, Int32, Int32} => Float64

      private def kern_at(prev_gid : Int32, gid : Int32, size : Float64) : Float64
        key = {prev_gid, gid, size_key(size)}
        if (k = @kern_cache[key]?)
          k
        else
          k = kern_px(prev_gid, gid, size)
          @kern_cache.clear if @kern_cache.size >= KERN_CACHE_MAX
          @kern_cache[key] = k
          k
        end
      end

      def glyph(gid : Int32, size : Float64) : Glyph
        # A reset of a SHARED atlas (another stack overflowed it — see
        # sokol.cr's registry-level reset) bumped its epoch: every cached
        # UV of ours now points at overwritten slots. Drop the whole
        # glyph cache; live glyphs re-bake on demand below.
        if @atlas_epoch != @atlas.epoch
          @atlas_epoch = @atlas.epoch
          @glyphs.clear
        end
        @glyphs[{gid, size_key(size)}] ||= build_glyph(gid, size)
      end

      # Allocate an atlas slot for a glyph bitmap, flagging the atlas as
      # exhausted when the packer refuses (sizes accumulate — a font-size
      # drag bakes a full glyph set per 0.1px step). The glyph itself is
      # still dropped for this frame; `reset_if_full` recovers before the
      # next one.
      protected def alloc_glyph(w : Int32, h : Int32) : {Int32, Int32}?
        @needs_reset = true unless slot = @atlas.alloc(w, h)
        slot
      end

      # Wipe the atlas and the glyph cache when a frame overflowed it
      # (fontstash's texture reset): everything visible re-bakes on
      # demand, so dropped letters come back instead of staying blank
      # forever (dropped glyphs are cached as blanks otherwise). Call
      # before `flush`, outside a render pass; a true result means the
      # caller should re-`touch` this frame's text commands. For stacks
      # on a SHARED atlas the registry resets the atlas itself and calls
      # #clear_overflow_flag instead (one wipe covers every stack; the
      # epoch bump invalidates the caches lazily in #glyph).
      def reset_if_full : Bool
        return false unless @needs_reset
        @needs_reset = false
        @atlas.reset
        @atlas_epoch = @atlas.epoch
        @glyphs.clear
        @shape_cache.clear # every run's baked flag is now a lie
        true
      end

      # Did a frame's baking overflow the atlas? (Registry-level reset
      # in sokol.cr polls this across every live stack.)
      def needs_reset? : Bool
        @needs_reset
      end

      # Acknowledge an overflow WITHOUT touching the atlas: the registry
      # already reset the SHARED atlas this stack bakes into — the epoch
      # mismatch invalidates the glyph cache lazily in #glyph.
      def clear_overflow_flag : Nil
        @needs_reset = false
      end

      # Coverage bytes of a baked glyph's atlas slot (specs/tests);
      # nil for blank glyphs.
      def glyph_coverage(g : Glyph) : Bytes?
        return nil if g.w == 0 || g.h == 0
        @atlas.debug_region(g)
      end

      # `Fonts#coverage_quads` — the walk that measure/draw share,
      # materializing each glyph's coverage from the atlas (blank
      # glyphs drop out; a stack without a rasterized atlas never gets
      # here — this override only exists on the atlas backends).
      def coverage_quads(text : String, size : Float64) : Array(GlyphCoverage)?
        return nil unless loaded?
        out = [] of GlyphCoverage
        walk(text, size) do |pen_x, g|
          next if g.w == 0 || g.h == 0
          out << GlyphCoverage.new(pen_x, g.xoff, g.ytop, g.w, g.h,
            @atlas.debug_region(g))
        end
        out
      end

      # Rasterized coverage bitmap as text (debug/tests) — works for
      # every backend: glyphs land in the shared atlas either way.
      def debug_bitmap(ch : Char, size : Float64) : Nil
        g = glyph(glyph_index(ch.ord), size)
        puts "#{ch.inspect}: w=#{g.w} h=#{g.h} ytop=#{g.ytop} adv=#{g.advance.round(2)}"
        return if g.w == 0
        cov = @atlas.debug_region(g)
        scale = " .:-=+*#%@"
        g.h.times do |row|
          line = String.build do |s|
            g.w.times do |col|
              a4 = cov[row * g.w + col]?
              s << scale[{(a4 ? a4.not_nil!.to_i32 * 10 // 256 : 0), 9}.min]
            end
          end
          puts "  #{line}"
        end
      end

      # Rasterize every glyph a text command needs. Called before the render
      # pass: sg_update_image is illegal inside a pass, so the atlas must be
      # uploaded first (see flush). `scale` = framebuffer pixels per point —
      # glyphs are rasterized at the physical size (crisp on retina); 1.0
      # for callers without a window (specs, fontpreview tabs).
      #
      # Memoized through #shape_run: on a static frame this used to
      # re-shape every command's text per char only to learn every glyph
      # was already baked; now the baked+epoch hit returns without
      # touching anything.
      def touch(cmd : Egui::TextCmd, scale : Float64 = 1.0) : Nil
        return if cmd.text.empty? || !loaded?
        shape_run(cmd.text, cmd.size * scale)
      end

      # Upload dirty atlas regions to the GPU. Must run outside a pass.
      def flush : Nil
        @atlas.flush
      end

      def atlas_view_id : UInt32
        @atlas.view_id
      end

      protected def size_key(size : Float64) : Int32
        (size * 10.0).round.to_i
      end
    end

    # --- atlas (shared by the font backends) -----------------------------------

    # The atlas starts small and DOUBLES when the shelves run out (up to
    # ATLAS_MAX): a text-light app never pays for the 4096² a retina CJK
    # document needs, and growth keeps every baked slot in place (only
    # the buffer grows), so nothing re-bakes. UV normalization happens
    # at EMIT time from the pixel rect, so live Glyph structs survive a
    # growth (see the Glyph#u0 note). Only at ATLAS_MAX does the packer
    # give up and the reset-and-rebake path takes over.
    ATLAS_START = 1024
    ATLAS_MAX   = 4096

    # Single-channel (coverage) glyph atlas with shelf packing. The
    # draw path uploads it as an R8 texture on backends that can
    # compile the coverage-sampling text shader (GL), expanding to RGBA
    # in the shim elsewhere (Vulkan's sgl shader is SPIR-V-only) — the
    # CPU side is always 1 byte per pixel either way.
    # Baked glyphs are never freed individually; when the shelves run
    # out (font-size drags bake a set per fractional size) the atlas
    # grows, and past ATLAS_MAX `reset` empties everything for a full
    # re-bake. The registry may share ONE atlas between many stacks
    # (see AtlasFonts#initialize); `epoch` lets each stack detect a
    # foreign reset and drop its stale UVs.
    class GlyphAtlas
      getter size : Int32
      getter max_size : Int32
      getter view_id = 0_u32
      # Bumped by every #reset: stacks sharing this atlas compare their
      # remembered epoch in AtlasFonts#glyph and invalidate on a drift.
      getter epoch = 0_u32
      @cov : Bytes
      @dirty = false
      @gpu_size = 0
      @shelf_x = 0
      @shelf_y = 0
      @shelf_h = 0

      def initialize(@size : Int32, @max_size : Int32 = ATLAS_MAX)
        @cov = Bytes.new(@size * @size)
      end

      # Shelf packer with a 1px border around every glyph so LINEAR
      # sampling never bleeds between neighbours. When the shelves run
      # out (or a glyph doesn't fit the current size) the atlas GROWS
      # first; nil only at max_size (the caller flags an overflow).
      def alloc(w : Int32, h : Int32) : {Int32, Int32}?
        return nil if w <= 0 || h <= 0
        loop do
          if w + 2 <= @size && h + 2 <= @size && (slot = shelf_alloc(w, h))
            return slot
          end
          return nil unless grow
        end
      end

      private def shelf_alloc(w : Int32, h : Int32) : {Int32, Int32}?
        if @shelf_x + w + 2 > @size
          @shelf_x = 0
          @shelf_y += @shelf_h
          @shelf_h = 0
        end
        return nil if @shelf_y + h + 2 > @size
        x = @shelf_x
        y = @shelf_y
        @shelf_x += w + 2
        @shelf_h = {@shelf_h, h + 2}.max
        {x, y}
      end

      # Double the atlas (up to max_size), keeping every baked slot at
      # its pixel position — the copy is row-by-row, the shelf state
      # stays as is. False at max_size.
      private def grow : Bool
        return false if @size >= @max_size
        new_size = {@size * 2, @max_size}.min
        grown = Bytes.new(new_size * new_size)
        @size.times do |row|
          (grown.to_unsafe + row * new_size)
            .copy_from(@cov.to_unsafe + row * @size, @size)
        end
        @size = new_size
        @cov = grown
        @dirty = true
        STDERR.puts "[atlas] grow -> #{@size} (epoch=#{@epoch})" if ENV["EGUI_ATLAS_DEBUG"]?
        true
      end

      def blit(x : Int32, y : Int32, w : Int32, h : Int32, cov : Bytes) : Nil
        h.times do |row|
          di = (y + row) * @size + x
          si = row * w
          w.times do |col|
            @cov[di + col] = cov[si + col]
          end
        end
        @dirty = true
      end

      # Empty the atlas: shelf state back to the origin, pixels zeroed.
      # Keeps the GPU texture/view id — the next `flush` re-uploads the
      # whole buffer. (fontstash's reset-and-rebake, invoked by
      # AtlasFonts#reset_if_full when the packer runs out of space, or
      # by the backend registry when ANY sharing stack overflowed.)
      def reset : Nil
        @shelf_x = 0
        @shelf_y = 0
        @shelf_h = 0
        @cov.fill(0_u8)
        @dirty = true
        @epoch += 1_u32
        STDERR.puts "[atlas] RESET at #{@size}" if ENV["EGUI_ATLAS_DEBUG"]?
      end

      # Create/update this atlas's GPU texture. Outside of a render
      # pass only. The shim keeps a per-instance registry keyed by the
      # view id, so several backends' atlases can coexist. A GROWN
      # atlas cannot update its fixed-size GPU image in place — the old
      # texture is destroyed and a bigger one takes its place.
      def flush : Nil
        if @view_id != 0 && @size != @gpu_size
          LibEguiCr.atlas_destroy(@view_id)
          @view_id = 0_u32
        end
        return if @view_id != 0 && !@dirty
        if @view_id == 0
          @view_id = LibEguiCr.atlas_create(@size, @size, @cov)
          @gpu_size = @size
        else
          LibEguiCr.atlas_update(@view_id, @size, @size, @cov)
        end
        @dirty = false
      end

      # The coverage bytes of a glyph's atlas slot (debug/tests).
      def debug_region(g : Glyph) : Bytes
        out = Bytes.new(g.w * g.h)
        g.h.times do |row|
          g.w.times do |col|
            out[row * g.w + col] = @cov[(g.ay + row) * @size +
              g.ax + col]
          end
        end
        out
      end
    end
  end
end
