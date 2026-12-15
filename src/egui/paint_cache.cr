# Retained paint cache (FPS_OPTIMIZATION.md §1, stage 2): a widget's
# paint output — commands + layer tags — memoized by a key the widget
# computes from everything its output depends on (content, resolved
# style identity, constraints). The API stays immediate: `Ui#add`
# replays a hit transparently (allocate + interact + re-emit the
# recorded commands) and only runs the widget on a miss. A stationary
# frame rebuilds nothing; a hover changes two widgets' keys (the
# state bag identity changes with :hover/:active), everything else
# comes back from the cache — "retained paint under immediate API".
#
# Key identity is OBJECT identity wherever possible: the resolved
# StyleVars bags are shared immutable objects (one per class set ×
# state until a rule changes), the base Style is the theme/container
# object — so a style/rule/theme change issues fresh objects, misses
# every affected key, and NO explicit invalidation wiring is needed.
# The widget folds those objects (plus its content fields, the
# available size and the focus flag) into one UInt64 key hash; a
# 64-bit collision between two live keys replays wrong pixels with
# probability 2⁻⁶⁴ per pair — accepted (same trade as the Svg raster
# key).
#
# Replay correctness:
#   * ids — the cached entry records how many child ids the widget
#     minted; replay re-mints the same span so LATER widgets keep
#     their ids (an id shift would corrupt every Memory state);
#   * position — recorded commands are absolute; a moved widget
#     replays through a translate-only TransformFrame (scale 1);
#   * clip — each command's recorded clip is translated and
#     re-intersected with the ambient clip (`with_clip` exists on
#     every command struct);
#   * captures run with the painter's clip OPENED to infinite (the
#     bucket must be complete — galley culling would empty it for
#     off-screen widgets, see Ui#paint_cache_add). Contained captures
#     store the real ambient clip (unmoved replays skip re-clipping);
#     off-screen/straddling ones store the infinite sentinel, so
#     every replay re-clips into the frame's ambient clip;
#   * captures are only taken with NO transform frame active
#     (xform-emitted or deferred commands would double-transform on
#     replay) and discarded wholesale when a Flex measure pass
#     truncates into them.
module Egui
  class PaintCache
    # One interaction registration inside a captured subtree: replayed
    # (translated) on a subtree hit so hit-testing, hover and clicks
    # keep working when the block doesn't run. The clip rides along —
    # a replayed registration without it (an infinite clip) would let
    # scrolled/clipped-away widgets report hover they cannot show.
    struct Interact
      getter id : Id
      getter rect : Rect
      getter sense : Sense
      getter layer : LayerId
      getter clip : Rect
      # The hover cursor the widget declared right after this
      # registration (Context#set_cursor_icon stamps it during a
      # capture): a subtree replay re-sets it when the re-registered
      # interact is hovered — replays don't run the widget, so the
      # imperative Text/Grab/custom icons would otherwise degrade to
      # the generic click/Default one.
      property cursor_icon : CursorIcon? = nil

      def initialize(@id, @rect, @sense, @layer,
                     @clip : Rect = Rect.infinite,
                     @cursor_icon : CursorIcon? = nil)
      end
    end

    # A recorded box-hover SENSE (Ui#box's `:hover`-ruled class branch,
    # m2-gc): the box's own tail computes the verdict from the final
    # rect — code that never runs on a replay. The capture logs the
    # sense (id + rect + ambient clip); the replay re-runs the verdict
    # against the translated rect, so a retained subtree keeps sensing
    # (and the state fold below turns the flip into a re-render).
    record BoxSense, id : Id, rect : Rect, clip : Rect

    class Entry
      getter id : Id
      # Child-counter span the widget consumed (see replay above).
      getter ids_consumed : Int32
      getter size : Vec2
      getter sense : Sense
      # rect.min of the recorded frame — replay's translation origin.
      getter origin : Pos2
      # The painter's ambient clip at capture (per-command clips are
      # embedded in the commands themselves).
      getter ambient_clip : Rect
      getter commands : Array(PaintCmd)
      getter layers : Array(Int32)
      # Subtree entries (Ui#cached_subtree): the interaction
      # registrations the block made, and its layout effects on the Ui
      # (cursor + min_rect after the block) — replayed translated.
      # Leaf entries leave these empty/nil.
      getter interacts : Array(Interact)
      getter cursor : Pos2?
      getter min_rect : Rect?
      # The widget's interact rect relative to `origin`, when it differs
      # from the widget's own extent (Response#paint_rect): replay
      # registers the hit-test there, so `Response#rect` is identical on
      # a replay and on a real run. Nil = interact covered the whole
      # widget (the common case).
      getter sense_rect : Rect?
      # Retained-subtree volatile inputs (m2-gc): replay is valid only
      # while this fold of engine-side state holds — interaction states
      # of the recorded interact ids (hover/active flips would repaint),
      # box-hover verdicts of the recorded senses, and the Memory data
      # cells the block READ (scroll offsets and other widget-local
      # state; see IdTypeMap's read log). A lookup-time mismatch treats
      # the hit as a miss: re-render live under capture, refresh the
      # entry — the same invalidation recipe exml folds into its row
      # keys, computed automatically from the capture.
      getter state_fold : UInt64 = 0_u64
      getter read_ids : Array(Id) = [] of Id
      getter box_senses : Array(BoxSense) = [] of BoxSense
      # The signals/computeds the block READ during capture (see
      # ReactiveTracking's subtree read log) — their versions ride the
      # state fold: an app-state change re-renders the subtree, no app
      # key needed. Entry holds node references (bounded by the STALE
      # eviction like everything else here).
      getter reactive_reads : Array(ReactiveNode) = [] of ReactiveNode
      # Self-animating subtree (m2-gc): the block requested a repaint
      # during the capture — its own request is what keeps its frames
      # coming, and a replay never runs it. While the paint cache's
      # generation is at or below this stamp the entry does not replay
      # (one live frame per request; a settled one-shot re-stores clean
      # and replay resumes, a looping animation keeps extending).
      property live_until_gen : Int32 = 0
      property last_gen : Int32

      def initialize(@id : Id, @ids_consumed : Int32, @size : Vec2,
                     @sense : Sense, @origin : Pos2,
                     @ambient_clip : Rect, @commands : Array(PaintCmd),
                     @layers : Array(Int32), @last_gen : Int32,
                     @interacts : Array(Interact) = [] of Interact,
                     @cursor : Pos2? = nil, @min_rect : Rect? = nil,
                     @sense_rect : Rect? = nil,
                     @state_fold : UInt64 = 0_u64,
                     @read_ids : Array(Id) = [] of Id,
                     @box_senses : Array(BoxSense) = [] of BoxSense,
                     @reactive_reads : Array(ReactiveNode) =
                       [] of ReactiveNode,
                     @live_until_gen : Int32 = 0)
      end
    end

    # Command-count budget (≈ sizeof(PaintCmd) × 100k ≈ tens of MB
    # worst case; the working sets measured are far below — lucide
    # ~750 commands, html gallery ~4k). Overflow clears the cache
    # whole, like the measure cache's clear-on-overflow.
    BUDGET_COMMANDS = 100_000

    def initialize
      @entries = {} of UInt64 => Entry
      @gen = 1
      @hits = 0
      @misses = 0
      @real_misses = 0
    end

    # EGUI_NOCACHE=1: bypass the paint cache entirely — Ui#add runs
    # every widget for real, cached_subtree never captures, no keys
    # are built, hashed or stored (the "is the cache itself the cost?"
    # A/B switch; the fonts layout/measure caches stay — they are a
    # different subsystem). Read once per process.
    def self.disabled? : Bool
      @@disabled ||= (env = ENV["EGUI_NOCACHE"]?) ? env != "0" : false
    end

    def lookup(key : UInt64, measuring : Bool = false) : Entry?
      if (e = @entries[key]?)
        e.last_gen = @gen
        @hits += 1
        Egui::Bench.count("paintcache.hit")
        e
      else
        @misses += 1
        # Misses of MEASURE-only lookups (a Flex measure cell wider
        # than the real slot) are routine, not content changes — the
        # flex memo invalidates on REAL misses only.
        @real_misses += 1 unless measuring
        Egui::Bench.count("paintcache.miss")
        nil
      end
    end

    def store(key : UInt64, entry : Entry) : Nil
      @entries.clear if @entries.size >= BUDGET_COMMANDS
      # Свежесть от рождения: call sites исторически передают 0 (якобы
      # «инициализация»), а always-on sweep (см. #tick) выметает такую
      # запись на первом же тике — записи жили один кадр, каждый видимый
      # виджет ре-рендерился каждый кадр. Штампуем текущий ген здесь —
      # единственная точка, через которую проходят все сторы.
      entry.last_gen = @gen
      @entries[key] = entry
    end

    # Frame clock (Context#end_frame): stale entries (unused for
    # STALE frames) are evicted every frame, so a scrolled-away
    # screen doesn't pin memory. Sweeps run unconditionally — свежесть
    # записи штампуется в #store (last_gen = @gen), иначе всегда-включённый
    # sweep выметал бы свежие записи (записи жили один кадр — регрессия,
    # ловилась лестницей alloc_bench ALLOC_FLY 0/5/40: 21/82/90 KiB).
    STALE = 3

    def tick : Nil
      @gen += 1
      @entries.reject! { |_, e| @gen - e.last_gen > STALE }
    end

    # The frame generation (see #tick) — the live_until_gen clock of
    # self-animating subtree entries.
    getter gen : Int32

    def size : Int32
      @entries.size
    end

    getter hits : Int32
    getter misses : Int32
    getter real_misses : Int32

    def clear : Nil
      @entries.clear
    end

    # Reused translate-only frame for the replay paths (m2-gc): a moved
    # replay constructed a fresh TransformFrame per entry per frame —
    # see TransformFrame#reset_translation for the reuse contract.
    @@xlate_scratch : Painter::TransformFrame? = nil

    private def self.translate_frame(dx : Float64, dy : Float64) : Painter::TransformFrame
      f = (@@xlate_scratch ||= Painter::TransformFrame.new(
        Pos2.zero, 0, 1.0, 1.0, dx, dy, 1.0)).not_nil!
      f.reset_translation(dx, dy)
      f
    end

    # Re-emit an entry's commands at `rect` (translated, re-clipped
    # against the painter's current ambient clip, layers restored).
    def self.replay(entry : Entry, rect : Rect, painter : Painter) : Nil
      dx = rect.min.x - entry.origin.x
      dy = rect.min.y - entry.origin.y
      ambient = painter.clip
      moved = dx != 0.0 || dy != 0.0
      reclipped = moved || ambient != entry.ambient_clip
      frame = moved ? translate_frame(dx, dy) : nil
      entry.commands.each_with_index do |cmd, i|
        unless cmd.is_a?(NoopCmd)
          cmd = frame.try(&.apply(cmd)) || cmd
          if reclipped
            rec = cmd.clip
            # Shadows re-clip against the HARD ambient (Painter#
            # #shadow_clip), not the bounds clip — the same rule that
            # baked them (#box_shadow); popup layers escape it too.
            amb = if cmd.is_a?(ShadowCmd)
                    entry.layers[i] >= POPUP_LAYER_Z ? Rect.infinite :
                      painter.shadow_clip
                  else
                    ambient
                  end
            want = if moved
                     # The recorded clip moved with the widget; the
                     # ambient clip did not — intersect both.
                     shifted = Rect.new(Pos2.new(rec.min.x + dx, rec.min.y + dy),
                       Pos2.new(rec.max.x + dx, rec.max.y + dy))
                     intersect(shifted, amb)
                   else
                     intersect(rec, amb)
                   end
            # Clip-opened captures (off-screen/straddling widgets —
            # see Ui#paint_cache_add) may replay commands that land
            # entirely outside the frame's clip: drop them instead of
            # shipping degenerate-clipped commands to the backend.
            next if want.max.x <= want.min.x || want.max.y <= want.min.y
            cmd = cmd.with_clip(want, cmd.clip_corners) unless want == rec
          end
        end
        painter.replay_add(entry.layers[i], cmd)
      end
    end

    # Re-emit a SUBTREE entry's commands translated by (dx, dy) and
    # re-clipped against the painter's current ambient clip (the
    # Ui#cached_subtree replay path — no single widget rect, the whole
    # span moves together).
    def self.replay_subtree(entry : Entry, dx : Float64, dy : Float64,
                            painter : Painter) : Nil
      ambient = painter.clip
      moved = dx != 0.0 || dy != 0.0
      reclipped = moved || ambient != entry.ambient_clip
      frame = moved ? translate_frame(dx, dy) : nil
      entry.commands.each_with_index do |cmd, i|
        unless cmd.is_a?(NoopCmd)
          cmd = frame.try(&.apply(cmd)) || cmd
          if reclipped
            rec = cmd.clip
            amb = if cmd.is_a?(ShadowCmd)
                    entry.layers[i] >= POPUP_LAYER_Z ? Rect.infinite :
                      painter.shadow_clip
                  else
                    ambient
                  end
            want = if moved
                     shifted = Rect.new(Pos2.new(rec.min.x + dx, rec.min.y + dy),
                       Pos2.new(rec.max.x + dx, rec.max.y + dy))
                     intersect(shifted, amb)
                   else
                     intersect(rec, amb)
                   end
            cmd = cmd.with_clip(want, cmd.clip_corners) unless want == rec
          end
        end
        painter.replay_add(entry.layers[i], cmd)
      end
    end

    # Rect intersection (axis-aligned): nil-clip commands (infinite)
    # intersect to the ambient clip; disjoint to a degenerate empty
    # rect (matches the painter's clip arithmetic — containment tests
    # against an empty rect just fail). Public: Painter#reclip_range
    # and #reclip_commands share it.
    def self.intersect(a : Rect, b : Rect) : Rect
      min_x = {a.min.x, b.min.x}.max
      min_y = {a.min.y, b.min.y}.max
      max_x = {a.max.x, b.max.x}.min
      max_y = {a.max.y, b.max.y}.min
      if max_x < min_x
        min_x = max_x
      end
      if max_y < min_y
        min_y = max_y
      end
      Rect.new(Pos2.new(min_x, min_y), Pos2.new(max_x, max_y))
    end
  end
end
