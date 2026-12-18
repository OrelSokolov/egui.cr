# Off-frame file-image decoding (the folder_gallery worker, framework
# side). Decoding is ALWAYS out of the frame path: a cooperative
# fiber on the loop's thread would starve together with it (a 300 ms
# decode = a 300 ms frozen frame), so the loader owns a POOL of
# Isolated execution contexts — each its own OS thread (examples/
# folder_gallery.cr's single worker, multiplied; the sokol watchdog
# uses the same spawn). Pool size: half the CPUs — decode is pure
# CPU, the other half stays for the frame thread and the system.
#
# The contract, mirror of the gallery:
#
#   * the frame thread submits paths and polls finished work
#     (`#submit` / `#poll`) — register_rgba is frame-side by
#     construction (the texture registry and the render packets are
#     loop state; a memcpy + GPU packet, ~8 per frame is free);
#   * every free worker takes the next path off the shared queue and
#     decodes it through ImageCodec (the images.cr JPEG layer is pure
#     Crystal and stateless per call; stb is stateless on call) —
#     everything heavy lives there, several images in parallel;
#   * every finished result wakes the loop (Context#request_repaint,
#     the PTY/HTTP doorbell path — a bare Driver#wake produces no
#     frame without @repaint_outstanding), so the image appears on
#     the next frame after it lands. No ordering: results land
#     through the mailbox in completion order.
#
# Builds without Fiber::ExecutionContext (pre-1.21 cross compilers,
# -Dwithout_mt) keep the same state machine but decode inside #poll —
# one image per frame, the legacy in-frame budget.

module Egui
  class ImageLoader
    # Finished work crossing worker→frame. w == 0 marks a failure
    # (unreadable file / undecodable data) — the path caches as
    # :failed, never retried. `seq` — the submit GENERATION the
    # result answers: #poll validates it against the path's newest
    # submit (a newer submit superseded it, or #unload released the
    # slot — the pixels never land either way). `back` — the POOLED
    # output buffer the frame's rgba is a view into (nil when the
    # frame self-allocated): #poll returns it to the buffer pool
    # after register_rgba consumed the pixels — on every exit path.
    record Finished, path : String, w : Int32, h : Int32, rgba : Bytes,
                    box_w : Int32?, box_h : Int32?, seq : Int64,
                    back : Bytes? = nil

    # Frame-side registration budget — a memcpy + GPU packet each,
    # sub-millisecond (folder_gallery's REGISTER_BUDGET).
    REGISTER_BUDGET = 8

    # Photo-camera files can be huge; read caps the buffer.
    READ_CAP = 64 * 1024 * 1024

    # Decode thread pool: half the CPUs (decode is pure CPU; the other
    # half keeps the frame thread and the system breathing), at least
    # one.
    WORKERS = {System.cpu_count // 2, 1}.max

    # STDERR is written from every pool thread AND the frame thread
    # (poll/sync logs): an unguarded fd shared by OS threads tears and
    # duplicates lines (file offset races) — one lock serializes the
    # [img] lines. Shared with Context#load_image's sync log.
    LOG_MX = Mutex.new

    # The [img] lines are opt-in (EGUI_IMG_LOG=1): engine visibility
    # when debugging images, pure noise everywhere else (a WPT run
    # syncs two textures per test — hundreds of lines per page).
    def self.log? : Bool
      ENV["EGUI_IMG_LOG"]? == "1"
    end

    # TWO slot families per path, deliberately separate:
    #
    #   * the BOX slot — a scaled decode for a display box (a grid
    #     tile's 256px, an exml <img>'s declared box). One per path;
    #     a submit with a LARGER box upgrades it (the quality
    #     upgrade), a same-or-smaller box answers from it;
    #   * the FULL-FRAME slot — the nil-box decode, the viewer's
    #     quality (the whole original, tens of MB). Own maps, own
    #     texture: a viewer NEVER upgrades the box slot, and the
    #     app's viewer-exit sweep (#unload_full, #full_frame_paths)
    #     releases exactly these — the grid's tile survives a viewer
    #     round-trip untouched (no re-decode, no spinner).
    #
    # path → lifecycle of the BOX slot: :loading (in flight),
    # :ready, :failed. Touched only by the frame thread
    # (submit/poll) — the workers communicate through the
    # mutex-guarded mailboxes.
    getter box_state = {} of String => Symbol
    # path → texture id (ready box decodes).
    getter box_textures = {} of String => UInt64
    # path → decoded pixel size (ready box decodes — the SCALED
    # size when the submit carried a box, see #submit).
    getter box_sizes = {} of String => Vec2
    # path → the display box the path's CURRENT box decode targets.
    # Latest submit wins — the quality upgrade: a :ready/:loading
    # slot asked for a LARGER box re-decodes (an <img> growing its
    # declared box); the smaller texture keeps drawing until the
    # bigger one lands. Frame-thread-only, like the three maps
    # above.
    @boxes = {} of String => {Int32?, Int32?}
    # The same four, the FULL-FRAME family (nil box only). No
    # upgrades here — nothing is larger than a full frame; one
    # decode per path until #unload_full releases it.
    getter full_state = {} of String => Symbol
    getter full_textures = {} of String => UInt64
    getter full_sizes = {} of String => Vec2
    @full_latest = {} of String => Int64
    # path → seq of the path's NEWEST submitted job (the box slot's
    # jobs; @full_latest mirrors it for the full-frame family).
    # Every submit bumps the global @seq and stamps the job; #poll
    # accepts a result only when its seq IS the newest — this one
    # map replaces both the old box-supersede heuristic and the
    # unload mark:
    #   * a quality upgrade re-submits → the old job's result is
    #     stale (seq mismatch) exactly like before;
    #   * #unload deletes the entry → any in-flight result for the
    #     released slot is discarded, and a RE-SUBMITTED job (the
    #     grid asking its 256px tile back after a TTL eviction)
    #     carries a NEW seq, so its result registers — the old
    #     path-mark approach ate that first result and parked the
    #     tile in :loading forever.
    # Frame-thread-only.
    @latest = {} of String => Int64
    @seq : Int64 = 0_i64

    # A decode job: the path plus the DISPLAY box (px, optional) —
    # the scaled-decode bound (see ImageCodec.decode). nil = unknown
    # box → full-frame decode. `seq` — the generation stamp.
    # `thumb_only` — the OS thumbnail is the ONLY source (a video tile:
    # no image decoder for it, and the file is megabytes): nil from
    # the port fails the job before any read.
    record Job, path : String, box_w : Int32?, box_h : Int32?, seq : Int64,
                   thumb_only : Bool = false

    @mx = Mutex.new
    @queue = Deque(Job).new
    @finished = [] of Finished
    # Set from the frame thread before the workers start; used only to
    # ring request_repaint (Int32/Bool writes, atomic on arm64 — the
    # same cross-thread pattern as folder_gallery's App#ctx).
    @ctx : Context?
    @started = false

    # ── idle box-slot eviction ────────────────────────────────────────
    #
    # Every box #submit pings the path (the grid re-submits its VISIBLE
    # tiles every frame), so "no ping for TTL seconds" means nobody is
    # drawing the texture anymore. Box slots idle past the TTL are
    # unloaded (texture destroyed, maps dropped): without this, a long
    # scroll retains EVERY tile it passed — a thousand-photo camera
    # roll parks hundreds of MB of GPU/native memory that never comes
    # back (the viewer's full frames are swept by the app; the tiles
    # had no owner). A revisit re-decodes through the cheap paths (OS
    # thumbnail / EXIF preview) while the spinner arc holds the cell.
    # The full-frame family is a separate set of maps this sweep never
    # sees — the app's own sweep owns those (see #full_frame_paths) —
    # and the eviction is #unload_box, so an aged-out tile leaves a
    # live full frame (its path is in a viewer right now) alone.
    #
    # Frame-thread-only state, like the maps above.
    property idle_ttl = 15.0 # seconds; 0 disables eviction
    @last_ping = {} of String => Time::Instant
    @sweep_at : Time::Instant? = nil
    # Paths the PREVIOUS sweep found idle — eviction requires two
    # consecutive idle sweeps (guards the first frame after a park:
    # that frame re-pings its visible tiles one by one, and a sweep
    # running between the pings must not evict tiles about to be
    # re-pinged).
    @idle_marks = Set(String).new

    # ── reusable decode buffers (the m2-gc / object_pool.cr contract,
    # applied to the two MB-scale allocations of every decode) ──────
    #
    # The JPEG plane/block scratch was always pooled (decoder.cr's
    # @@plane_pool); what still fed the GC per decoded image were the
    # OUTPUT RGBA buffer (up to tens of MB on a full frame) and the
    # INPUT compressed bytes (IO::Memory + to_slice copy in
    # read_bytes). Both are high-water pools now: a worker TAKES a
    # buffer (smallest fitting — a 256px tile never grabs the 48 MB
    # viewer buffer), the frame carries a VIEW until register_rgba
    # memcpy'd the pixels to the GPU, #poll GIVES the buffer back —
    # on every exit path (registered, failed, dropped, stale). After
    # warm-up (the largest frame seen) decoding allocates ZERO bytes:
    # the bdwgc heap stops ratcheting on every viewed photo.
    #
    # Cross-thread: workers take, the frame thread gives — one mutex.
    @buf_mx = Mutex.new
    @in_pool = [] of Bytes  # compressed file bytes (stat.size-sized)
    @out_pool = [] of Bytes # decode output (full frame / box-covered)

    # Пул-статистика (диагностика/пробы, инкременты под buf_mx):
    # fresh — новых аллокаций, recycles — выдач из пула.
    getter out_fresh = 0
    getter out_recycles = 0
    getter in_fresh = 0
    getter in_recycles = 0

    # The smallest pooled output buffer that fits `need`; none — a
    # fresh one (the pool grows to the high-water mark, then
    # stabilizes).
    private def take_out(need : Int32) : Bytes
      @buf_mx.synchronize do
        best = -1
        @out_pool.each_with_index do |b, i|
          next if b.size < need
          best = i if best < 0 || b.size < @out_pool[best].size
        end
        if best >= 0
          @out_recycles += 1
          return @out_pool.delete_at(best)
        end
      end
      @out_fresh += 1
      Bytes.new(need)
    end

    private def give_out(buf : Bytes) : Nil
      @buf_mx.synchronize { @out_pool << buf }
    end

    # Same take for the INPUT (compressed) buffer.
    private def take_in(need : Int32) : Bytes
      @buf_mx.synchronize do
        best = -1
        @in_pool.each_with_index do |b, i|
          next if b.size < need
          best = i if best < 0 || b.size < @in_pool[best].size
        end
        if best >= 0
          @in_recycles += 1
          return @in_pool.delete_at(best)
        end
      end
      @in_fresh += 1
      Bytes.new(need)
    end

    private def give_in(buf : Bytes) : Nil
      @buf_mx.synchronize { @in_pool << buf }
    end

    # The pooled OUTPUT buffer for a job, when one can be sized up
    # front: JPEG only (the into-API lives there). Full frame — the
    # probed w×h×4; a box decode — the covered box doubled per side
    # (the DCT step granularity: the scaled output that still covers
    # the box is under 2×box + 16 per axis). nil — not poolable here
    # (non-JPEG, unknown size): the frame self-allocates as before.
    private def pooled_out?(bytes : Bytes, box_w : Int32?,
                            box_h : Int32?) : Bytes?
      return nil unless ImageCodec.sniff(bytes) == :jpeg
      need = if box_w && box_h
               (box_w * 2 + 16) * (box_h * 2 + 16) * 4
             else
               ImageCodec.image_size(bytes)
                 .try { |s| (s.x * s.y * 4).to_i }
             end
      need.try { |n| take_out(n) }
    end

    # Remember the Context the results must wake. Called from the
    # frame thread, before the first #submit — the workers start
    # after, so the reference is stable from their point of view.
    def bind(ctx : Context) : Nil
      @ctx = ctx
    end

    # Ask for a path (frame thread). A box (both sides in px) → the
    # path's BOX slot; nil box → the path's FULL-FRAME slot — a
    # SEPARATE slot, so a viewer never displaces the grid's tile
    # decode (see the two-family comment above). `thumb_only` is
    # meaningful for box jobs only (nil-box ignores it — see Job).
    def submit(path : String, box_w : Int32? = nil,
               box_h : Int32? = nil, thumb_only : Bool = false) : Nil
      if box_w && box_h
        submit_box(path, box_w, box_h, thumb_only)
      else
        submit_full(path)
      end
    end

    # The BOX slot. One decode per path per box: :loading/:ready/
    # :failed answers itself — resubmitting a path for the SAME (or
    # smaller) box is a no-op — UNLESS the new box asks for MORE
    # pixels than the one in flight/ready: a quality upgrade that
    # re-decodes (an <img> growing its declared box). The old
    # texture keeps drawing until the bigger one lands (a slot the
    # upgrade left :loading still returns its ready texture id).
    # :failed is final — no retry storm. `box_w/box_h` — the DISPLAY
    # box in pixels: the decode runs SCALED to it (images.cr's
    # 1/2..1/8 component-space averaging — the step that still covers
    # the box, never a smaller texture) whenever the source is
    # larger; ALWAYS pass a box when one is known — never decode a
    # full 48 MP frame to show a 300 px tile. `thumb_only` — the OS
    # thumbnail is the only source (video tiles: see Job).
    private def submit_box(path : String, box_w : Int32, box_h : Int32,
                           thumb_only : Bool) : Nil
      # The "still in use" ping — BEFORE the early returns, so a
      # :ready/:failed no-op resubmit counts as use (idle eviction,
      # see #sweep_idle). Box submits only: the TTL owns the box
      # family; full-frame slots have no TTL (the app's sweep owns
      # those).
      @last_ping[path] = Time.instant
      if (cur = @boxes[path]?)
        return if @box_state[path]? == :failed
        return unless box_larger?(box_w, box_h, cur)
      end
      @seq += 1
      @box_state[path] = :loading
      @boxes[path] = {box_w, box_h}
      @latest[path] = @seq
      @mx.synchronize { @queue << Job.new(path, box_w, box_h, @seq, thumb_only) }
      wake_workers
    end

    # The FULL-FRAME slot (nil box — the viewer's quality): one
    # decode per path until #unload_full releases it (:failed is
    # final). Separate from the box slot on purpose — the sweep that
    # releases viewer memory (#unload_full) must not touch tiles.
    private def submit_full(path : String) : Nil
      return if @full_state[path]?
      @seq += 1
      @full_state[path] = :loading
      @full_latest[path] = @seq
      @mx.synchronize { @queue << Job.new(path, nil, nil, @seq) }
      wake_workers
    end

    # Workers start lazily on the first job. The no-worker build leg
    # (pre-1.21 / -Dwithout_mt) has no #start_workers — its #poll
    # drains the queue synchronously.
    private def wake_workers : Nil
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
      start_workers
      {% end %}
    end

    # Release BOTH of a path's slots (frame thread): the box decode
    # and the full frame — textures destroyed (end-of-frame on
    # graphical backends — #destroy_later, the smaller quad may sit
    # in already-emitted commands), the maps drop — including the
    # seq maps, so decodes still in flight are discarded in #poll.
    # The next #submit re-decodes from scratch.
    def unload(path : String, ctx : Context) : Nil
      unload_box(path, ctx)
      unload_full(path, ctx)
    end

    # Release the path's BOX slot only. The idle TTL (#sweep_idle)
    # uses this: an aged-out tile must not take a live full frame
    # (the viewer showing it) down with it.
    def unload_box(path : String, ctx : Context) : Nil
      if (id = @box_textures.delete(path)) && id > 0
        ctx.textures.destroy_later(id)
      end
      @box_sizes.delete(path)
      @box_state.delete(path)
      @boxes.delete(path)
      @latest.delete(path)
      @last_ping.delete(path)
      @idle_marks.delete(path)
    end

    # Release the path's FULL-FRAME slot only — the viewer-exit
    # sweep's tool: the box slot (the grid's tile) is NOT touched,
    # so the grid redraws its tile from the cache, no spinner. A
    # full decode still in flight is discarded on landing (its seq
    # no longer tracked). The next entry into a viewer re-decodes.
    def unload_full(path : String, ctx : Context) : Nil
      if (id = @full_textures.delete(path)) && id > 0
        ctx.textures.destroy_later(id)
      end
      @full_sizes.delete(path)
      @full_state.delete(path)
      @full_latest.delete(path)
    end

    # Paths with a FULL-FRAME slot (any state — loading, ready,
    # failed; their box-slot twins are a different family this list
    # never mentions). A caller sweeping viewer memory evicts
    # exactly these.
    def full_frame_paths : Array(String)
      @full_state.keys
    end

    # Drain finished decodes into textures (frame thread; the caller
    # owns the Context). Registration failures (a headless registry)
    # cache as :failed — no retry storm.
    def poll(ctx : Context) : Nil
      budget = REGISTER_BUDGET
      {% if compare_versions(Crystal::VERSION, "1.21.0") < 0 || flag?(:without_mt) %}
      # Sync fallback leg: decode here, one per call.
      if (job = @mx.synchronize { @queue.shift? })
        @finished << (decode(job) ||
          Finished.new(job.path, 0, 0, Bytes.empty, job.box_w, job.box_h,
                       job.seq))
        budget = 1
      end
      {% end %}
      budget.times do
        res = @mx.synchronize { @finished.shift? }
        break unless res
        # GENERATION check: a result answers only the path's newest
        # submit. A newer #submit superseded it (the quality upgrade),
        # or an #unload released the slot — the pixels never land; the
        # pooled buffer it carries goes home. (Replaces both the old
        # box-supersede heuristic and the unload path-mark: the mark
        # ate the FIRST result of a re-submitted slot — the grid
        # asking its 256px tile back after a TTL eviction — parking
        # the tile in :loading forever.)
        full = res.box_w.nil? || res.box_h.nil?
        latest = full ? @full_latest[res.path]? : @latest[res.path]?
        unless latest == res.seq
          give_out(res.back.not_nil!) if res.back
          next
        end
        if res.w > 0
          t0 = Time.instant
          id = ctx.textures.register_rgba(res.w, res.h, res.rgba)
          # the upload IS the render-side cost: memcpy into the
          # sokol texture + GPU packet (the per-frame draw of a ready
          # image is one quad — noise)
          LOG_MX.synchronize do
            STDERR.puts("[img] upload #{File.basename(res.path)}: " \
                        "#{(Time.instant - t0).total_milliseconds.round(2)}ms " \
                        "(#{res.w}x#{res.h}) → tex #{id}") if ImageLoader.log?
          end
          if id > 0_u64
            if full
              @full_textures[res.path] = id
              @full_sizes[res.path] = Vec2.new(res.w.to_f64, res.h.to_f64)
              @full_state[res.path] = :ready
            else
              # Quality upgrade landing: the slot's PREVIOUS texture (the
              # smaller box decode) is orphaned by the overwrite — destroy
              # it (end-of-frame; the old quad may sit in already-emitted
              # commands), or every upgraded tile leaks its predecessor.
              if (old = @box_textures[res.path]?) && old > 0 && old != id
                ctx.textures.destroy_later(old)
              end
              @box_textures[res.path] = id
              @box_sizes[res.path] = Vec2.new(res.w.to_f64, res.h.to_f64)
              @box_state[res.path] = :ready
            end
          else
            (full ? @full_state : @box_state)[res.path] = :failed
          end
          # register_rgba consumed the pixels (memcpy is synchronous,
          # the headless registry dups) — the pooled buffer is free.
          give_out(res.back.not_nil!) if res.back
        else
          LOG_MX.synchronize do
            STDERR.puts("[img] failed #{File.basename(res.path)}: " \
                        "unreadable or undecodable") if ImageLoader.log?
          end
          (full ? @full_state : @box_state)[res.path] = :failed
        end
      end
      sweep_idle(ctx)
    end

    # Evict box slots nobody has drawn for longer than #idle_ttl (see
    # the eviction block above). Cadence 2 s; a path must be idle at
    # TWO consecutive sweeps (the @idle_marks two-pass) — see the
    # first-frame-after-park guard. @boxes holds the BOX family only
    # (full-frame slots are separate maps the TTL never sees), and
    # the eviction is #unload_box: a tile ages out without taking a
    # live full frame down. Called from #poll only, so it runs on
    # the frame thread with the same ownership as the maps.
    private def sweep_idle(ctx : Context) : Nil
      return if @idle_ttl <= 0.0
      now = Time.instant
      if (sw = @sweep_at) && (now - sw).total_seconds < 2.0
        return
      end
      @sweep_at = now
      idle = [] of String
      @boxes.each do |path, _box|
        next unless (ping = @last_ping[path]?) &&
                    (now - ping).total_seconds > @idle_ttl
        idle << path
      end
      evict = idle.select { |p| @idle_marks.includes?(p) }
      @idle_marks = idle.to_set
      evict.each do |path|
        LOG_MX.synchronize do
          STDERR.puts("[img] evict #{File.basename(path)}: idle " \
                      "> #{@idle_ttl}s") if ImageLoader.log?
        end
        unload_box(path, ctx)
      end
    end

    {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
    # The decode pool: WORKERS Isolated contexts, each its own OS
    # thread and scheduler, all pulling off the shared queue. Empty
    # queue — sleep 20 ms (a busy poll would burn the core); each
    # finished result rings request_repaint, which wakes the loop
    # between frames (the doorbell is thread-safe — driver/sokol.cr).
    private def start_workers : Nil
      return if @started
      @started = true
      WORKERS.times do |i|
        Fiber::ExecutionContext::Isolated.new("egui-image-decode-#{i}") do
          loop do
            job = @mx.synchronize { @queue.shift? }
            if job.nil?
              sleep 20.milliseconds
              next
            end
            finished = decode(job) ||
                       Finished.new(job.path, 0, 0, Bytes.empty,
                                    job.box_w, job.box_h, job.seq)
            @mx.synchronize { @finished << finished }
            @ctx.try(&.request_repaint)
          end
        end
      end
    end
    {% end %}

    # IO + decode — the heavy half, always off the frame thread
    # on EC builds, scaled to the job's display box when one was
    # given. IO goes through SystemPorts::Storage (a plain path on
    # desktop, a content:// SAF handle on Android — the same port
    # the folder gallery scans through). nil = unreadable/oversized/
    # undecodable (cached as :failed by the caller, never retried).
    # Times hit STDERR (read and decode separately — the two halves
    # have different fixers).
    private def decode(job : Job) : Finished?
      t0 = Time.instant
      # OS-thumbnail fast path: the MediaProvider cache on Android
      # (loadThumbnail — the old DCIM/.thumbnails successor), QuickLook /
      # the shell cache on the desktop for thumb_only (video) jobs —
      # JPEG bytes at the display box. No full SAF read (megabytes
      # through IPC), no full-frame entropy decode. nil — not a media
      # uri / provider refused: the full path below — except a
      # thumb_only job: the OS thumbnail was its only source (a video
      # tile — the file read below would be megabytes for nothing), it
      # fails here, the caller's :failed holds the cell.
      if job.box_w && job.box_h
        thumb = if job.thumb_only
                  Egui::SystemPorts::Storage.video_thumbnail_bytes?(job.path,
                    job.box_w.not_nil!, job.box_h.not_nil!)
                else
                  Egui::SystemPorts::Storage.thumbnail_bytes?(job.path,
                    job.box_w.not_nil!, job.box_h.not_nil!)
                end
        if (thumb)
          out_buf = pooled_out?(thumb, job.box_w, job.box_h)
          result = ImageCodec.decode_with_engine(thumb, job.box_w,
                                                 job.box_h, out_buf)
          give_out(out_buf.not_nil!) if out_buf &&
            !(result && result.frame.rgba.to_unsafe == out_buf.to_unsafe)
          if result
            frame = result.frame
            back = out_buf if out_buf &&
                              frame.rgba.to_unsafe == out_buf.to_unsafe
            LOG_MX.synchronize do
              STDERR.puts("[img] thumb #{File.basename(job.path)}: " \
                          "#{(Time.instant - t0).total_milliseconds.round(1)}ms " \
                          "(#{frame.width}x#{frame.height}" \
                          "#{back ? " · pooled" : ""}) — #{result.way}") if ImageLoader.log?
            end
            return Finished.new(job.path, frame.width, frame.height,
                                frame.rgba, job.box_w, job.box_h,
                                job.seq, back)
          end
        end
      end
      return nil if job.thumb_only
      stat = Egui::SystemPorts::Storage.stat(job.path)
      return nil unless stat && !stat.dir && stat.size <= READ_CAP
      # INPUT — into a pooled buffer (read_bytes_into: no IO::Memory,
      # no to_slice copy); the view dies with the decode, the buffer
      # goes straight back to the pool after it.
      in_buf = take_in({stat.size.to_i32, 1}.max)
      bytes = Egui::SystemPorts::Storage.read_bytes_into(job.path, in_buf)
      t_read = Time.instant
      if bytes.nil?
        give_in(in_buf)
        return nil
      end
      # OUTPUT — a pooled buffer when sizeable up front (see
      # #pooled_out?); the frame is a VIEW into it, carried by the
      # Finished record (`back`) until register_rgba memcpy'd the
      # pixels — #poll returns it to the pool.
      out_buf = pooled_out?(bytes, job.box_w, job.box_h)
      result = ImageCodec.decode_with_engine(bytes, job.box_w, job.box_h,
                                             out_buf)
      give_in(in_buf)
      if result
        frame = result.frame
        back = out_buf if out_buf &&
                          frame.rgba.to_unsafe == out_buf.to_unsafe
        give_out(out_buf.not_nil!) if out_buf && !back
        dt = Time.instant
        LOG_MX.synchronize do
          STDERR.puts("[img] decode #{File.basename(job.path)}: " \
                      "read #{(t_read - t0).total_milliseconds.round(1)}ms, " \
                      "decode #{(dt - t_read).total_milliseconds.round(1)}ms " \
                      "(#{frame.width}x#{frame.height}" \
                      "#{job.box_w ? " scaled for box #{job.box_w}x#{job.box_h}" : ""}" \
                      "#{back ? " · pooled" : ""})" \
                      " — #{result.way}") if ImageLoader.log?
        end
        # полный декод бокс-джобы = быстрый путь #thumbnail_bytes?
        # мимо (миниатюры ОС не было) — кандидат в дисковый кэш
        # плиток (шов Storage.store_tile: дефолт no-op, gallery-набор
        # кладёт 256px LRU): следующий холодный старт/TTL-ревалид
        # прочитает килобайты вместо полного кадра. Энкод ~мс здесь —
        # воркер лоадера, офреймово by construction; frame.rgba ещё
        # жив (буфер вернётся в пул только в #poll)
        Egui::SystemPorts::Storage.store_tile(job.path, stat.mtime,
          frame.rgba, frame.width, frame.height, job.box_w, job.box_h)
        Finished.new(job.path, frame.width, frame.height, frame.rgba,
                     job.box_w, job.box_h, job.seq, back)
      else
        give_out(out_buf.not_nil!) if out_buf
        nil
      end
    end

    # ── quality-upgrade comparison ──────────────────────────────────

    # Box area in pixels; a nil side = full-frame decode — larger than
    # any box, ties only with another nil. (Mixed nil/px boxes don't
    # occur: callers pass both sides or neither.)
    private def box_area(w : Int32?, h : Int32?) : Float64?
      return nil if w.nil? || h.nil?
      w.to_f64 * h.to_f64
    end

    # Does the (w,h) box ask for MORE pixels than `cur`? Strictly
    # greater area wins — equal/smaller answers from the cache.
    private def box_larger?(w : Int32?, h : Int32?,
                            cur : {Int32?, Int32?}) : Bool
      new = box_area(w, h)
      old = box_area(*cur)
      return true if new.nil? && !old.nil?
      return false if new.nil? || old.nil?
      new > old
    end
  end
end
