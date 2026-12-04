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
    # :failed, never retried.
    record Finished, path : String, w : Int32, h : Int32, rgba : Bytes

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

    # path → lifecycle: :loading (in flight), :ready, :failed.
    # Touched only by the frame thread (submit/poll) — the workers
    # communicate through the mutex-guarded mailboxes.
    getter state = {} of String => Symbol
    # path → texture id (ready images).
    getter textures = {} of String => UInt64
    # path → decoded pixel size (ready images — SCALED size when the
    # submit carried a box, see #submit).
    getter sizes = {} of String => Vec2

    # A decode job: the path plus the DISPLAY box (px, optional) —
    # the scaled-decode bound (see ImageCodec.decode). nil = unknown
    # box → full-frame decode.
    record Job, path : String, box_w : Int32?, box_h : Int32?

    @mx = Mutex.new
    @queue = Deque(Job).new
    @finished = [] of Finished
    # Set from the frame thread before the workers start; used only to
    # ring request_repaint (Int32/Bool writes, atomic on arm64 — the
    # same cross-thread pattern as folder_gallery's App#ctx).
    @ctx : Context?
    @started = false

    # Remember the Context the results must wake. Called from the
    # frame thread, before the first #submit — the workers start
    # after, so the reference is stable from their point of view.
    def bind(ctx : Context) : Nil
      @ctx = ctx
    end

    # Ask for a path (frame thread). One job per path for the
    # loader's lifetime: :loading/:ready/:failed answers itself —
    # resubmitting a finished path is a no-op. `box_w/box_h` — the
    # DISPLAY box in pixels: the decode runs SCALED to it (images.cr's
    # 1/2..1/8 component-space averaging — the step that still covers
    # the box, never a smaller texture) whenever the source is
    # larger; ALWAYS pass a box when one is known — never decode a
    # full 48 MP frame to show a 300 px tile.
    def submit(path : String, box_w : Int32? = nil,
               box_h : Int32? = nil) : Nil
      return if @state.has_key?(path)
      @state[path] = :loading
      @mx.synchronize { @queue << Job.new(path, box_w, box_h) }
      # Without execution contexts there are no worker threads: the
      # queue is drained synchronously in #poll.
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
      start_workers
      {% end %}
    end

    # Drain finished decodes into textures (frame thread; the caller
    # owns the Context). Registration failures (a headless registry)
    # cache as :failed — no retry storm.
    def poll(ctx : Context) : Nil
      budget = REGISTER_BUDGET
      {% if compare_versions(Crystal::VERSION, "1.21.0") < 0 || flag?(:without_mt) %}
      # Sync fallback leg: decode here, one per call.
      if (job = @mx.synchronize { @queue.shift? })
        @finished << (decode(job) || Finished.new(job.path, 0, 0, Bytes.empty))
        budget = 1
      end
      {% end %}
      budget.times do
        res = @mx.synchronize { @finished.shift? }
        break unless res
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
            @textures[res.path] = id
            @sizes[res.path] = Vec2.new(res.w.to_f64, res.h.to_f64)
            @state[res.path] = :ready
          else
            @state[res.path] = :failed
          end
        else
          LOG_MX.synchronize do
            STDERR.puts("[img] failed #{File.basename(res.path)}: " \
                        "unreadable or undecodable") if ImageLoader.log?
          end
          @state[res.path] = :failed
        end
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
                       Finished.new(job.path, 0, 0, Bytes.empty)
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
      stat = Egui::SystemPorts::Storage.stat(job.path)
      return nil unless stat && !stat.dir && stat.size <= READ_CAP
      bytes = Egui::SystemPorts::Storage.read_bytes(job.path, cap: READ_CAP)
      t_read = Time.instant
      return nil unless bytes
      if (result = ImageCodec.decode_with_engine(bytes, job.box_w, job.box_h))
        frame = result.frame
        dt = Time.instant
        LOG_MX.synchronize do
          STDERR.puts("[img] decode #{File.basename(job.path)}: " \
                      "read #{(t_read - t0).total_milliseconds.round(1)}ms, " \
                      "decode #{(dt - t_read).total_milliseconds.round(1)}ms " \
                      "(#{frame.width}x#{frame.height}" \
                      "#{job.box_w ? " scaled for box #{job.box_w}x#{job.box_h}" : ""})" \
                      " — #{result.way}") if ImageLoader.log?
        end
        Finished.new(job.path, frame.width, frame.height, frame.rgba)
      end
    end
  end
end
