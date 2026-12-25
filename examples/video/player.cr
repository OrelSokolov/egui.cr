require "minaudio"

@[Link("egui_video")]
lib LibVideoPool
  # backend/video_pool.c — fixed VAAPI surface pool creation (returns
  # an AVBufferRef* owned by the caller; 0 = failure)
  fun pool_create = egui_video_pool_create(device_ref : UInt8*,
                                           format : Int32,
                                           sw_format : Int32, w : Int32,
                                           h : Int32,
                                           pool_size : Int32) : UInt8*
  # AVBufferRef* → ->data (the pointed-at context) — pool identity checks
  fun ref_data = egui_video_ref_data(ref : UInt8*) : UInt8*
  # Direct per-surface dmabuf export (see backend/video_pool.c for the
  # out[12] layout). Returns 0 on success; out[0] is an OWNED fd.
  fun export_surface = egui_video_export_surface(device_ref : UInt8*,
                                                 surface : UInt32,
                                                 out : Int64*) : Int32
  # vaSyncSurface through the VAAPI device context — the per-frame
  # decode-write barrier (what av_hwframe_map did implicitly)
  fun sync_surface = egui_video_sync_surface(device_ref : UInt8*,
                                             surface_id : UInt32) : Int32
  # Windows D3D11VA zero-copy (see backend/video_pool.c): the D3D11VA
  # device ref over the shim's shared D3D11 device; one frame → VP
  # NV12/P010→RGBA into the ring slot, EVENT-fenced (out: [0] texture
  # pointer, [1] w, [2] h); pipeline teardown for #close
  fun dx_device_create = egui_video_dx_device_create : UInt8*
  fun dx_frame = egui_video_dx_frame(device_ref : UInt8*,
                                     frame : Void*, bt709 : Int32,
                                     full : Int32, out : Int64*) : Int32
  fun dx_pipeline_free = egui_video_dx_pipeline_free
  # Display (anamorphic) size of a decoded frame — crop + SAR, computed
  # against the linked libavutil ABI (see backend/video_pool.c)
  fun frame_disp = egui_video_frame_disp(frame : Void*,
                                         dw : Int32*, dh : Int32*)
  # Container rotation (display matrix): quarter-turns CW, 0..3 — the
  # "shot vertically" flag phone cameras write into the file
  fun stream_rotation = egui_video_stream_rotation(stream : Void*) : Int32
  # ── ABI-drifting field accessors (see the C block in video_pool.c) ──
  # The hand-rolled structs in ffmpeg.cr pin FFmpeg 7.1 (libavutil 59 /
  # libavcodec 61); the desktop link may resolve to a newer ABI
  # (Homebrew ships FFmpeg 9), where these fields sit elsewhere. Read
  # them ONLY through here — compiled against the linked headers.
  # AVFrame.pts (offset 136) is stable across 59→61 and stays direct.
  fun frame_best_pts = egui_video_frame_best_pts(frame : Void*) : Int64
  fun frame_hwctx = egui_video_frame_hwctx(frame : Void*) : UInt8*
  fun cctx_width = egui_video_cctx_width(cctx : Void*) : Int32
  fun cctx_height = egui_video_cctx_height(cctx : Void*) : Int32
  fun cctx_colorspace = egui_video_cctx_colorspace(cctx : Void*) : Int32
  fun cctx_color_range = egui_video_cctx_color_range(cctx : Void*) : Int32
  # MediaCodec hw decode availability (Android; 0 on goldfish/ranchu
  # emulators whose c2 codecs deadlock ffmpeg's wrapper)
  {% if flag?(:android) %}
    fun mc_available = egui_video_mc_available : Int32
  {% end %}
end

class VideoPlayer
  enum State
    Closed
    Playing
    Paused
    Eof
  end

  # A run of interleaved-f32 PCM with its media pts (seconds) — the unit
  # the audio feeder queues, drops (stale) and pads (gaps) with.
  struct AudioChunk
    getter pts : Float64
    getter pcm : Bytes
    getter frames : Int32

    def initialize(@pts : Float64, @pcm : Bytes, @frames : Int32)
    end

    def dur(rate : Int32) : Float64
      @frames.to_f64 / rate
    end

    def advance(n : Int32, channels : Int32, rate : Int32) : AudioChunk
      AudioChunk.new(@pts + n.to_f64 / rate,
        @pcm + (n * channels * 4), @frames - n)
    end
  end

  # export-once-per-surface entry (the gstvaallocator model): the
  # geometry of one pool surface's dmabuf plus the exported fd WE keep
  # open for the surface's whole life. No frame refs: the fd pins the
  # dmabuf, the surface returns to the decode pool, and when the pool
  # recycles it the SAME dmabuf carries the new frame (the R-side
  # VkImage reads fresh content by inode identity).
  struct ZcExport
    getter fd : Int32
    getter size : Int32
    getter w : Int32
    getter h : Int32
    getter pitch_y : Int32
    getter pitch_uv : Int32
    getter off_y : Int32
    getter off_uv : Int32
    getter modifier : UInt64
    getter fc_y : UInt32
    getter fc_uv : UInt32

    def initialize(@fd : Int32, @size : Int32, @w : Int32, @h : Int32,
                   @pitch_y : Int32, @pitch_uv : Int32, @off_y : Int32,
                   @off_uv : Int32, @modifier : UInt64, @fc_y : UInt32,
                   @fc_uv : UInt32)
    end
  end

  getter state : State = State::Closed
  getter width : Int32 = 0
  getter height : Int32 = 0
  # display (anamorphic) dims — visible pixels unsqueezed to square
  # pixels (crop + SAR); what the app must FIT to. 0 = not decoded yet
  # (readers fall back to the storage #width/#height)
  @disp_w : Int32 = 0
  @disp_h : Int32 = 0
  # container rotation: quarter-turns CW (0..3), read at #open from the
  # display-matrix side data — phone "vertical video" files are
  # landscape storage + 90/270 here
  getter rotation : Int32 = 0
  # the app's fit dims: display size once a frame set it, storage before
  def disp_w : Int32
    @disp_w > 0 ? @disp_w : @width
  end

  def disp_h : Int32
    @disp_h > 0 ? @disp_h : @height
  end

  # "shot vertically": the DISPLAYED picture is portrait — odd rotation
  # swaps the display dims
  def vertical? : Bool
    rotation.odd? ? disp_w > disp_h : disp_h > disp_w
  end

  # refresh @disp_w/@disp_h from a decoded frame (crop + SAR — the
  # C helper is compiled against the linked libavutil, so the AVFrame
  # offsets are ABI-correct). Call BEFORE av_frame_unref: it resets
  # crop/SAR.
  private def update_display_dims(frame : LibFF::AVFrame*) : Nil
    dw = 0
    dh = 0
    LibVideoPool.frame_disp(frame, pointerof(dw), pointerof(dh))
    @disp_w = dw
    @disp_h = dh
  end

  getter duration : Float64 = 0.0
  getter texture_id : UInt64 = 0_u64
  getter error : String? = nil

  # аварийная запись ошибки сессии (VideoLoader's rescue path — воркер
  # поймал исключение в open_prepare): страница должна показать причину
  def error=(msg : String?) : Nil
    @error = msg
  end
  getter path : String? = nil
  getter audio_rate : Int32 = 0
  getter audio_channels : Int32 = 0
  getter audio_codec : String? = nil
  getter video_codec : String? = nil
  # nominal frame rate from the stream's avg_frame_rate metadata (the
  # same source as @frame_dur); 0 = unknown (rate metadata missing)
  getter fps : Float64 = 0.0
  # why audio is silent despite an audio stream (no device, decode fail)
  getter audio_note : String? = nil

  @fmt : LibFF::AVFormatContext*? = nil
  @codec_ctx : LibFF::AVCodecContext*? = nil
  @frame : LibFF::AVFrame*? = nil
  @packet : LibFF::AVPacket*? = nil
  @sws : Void*? = nil
  @rgba : Bytes = Bytes.empty
  @stream_index : Int32 = -1
  @time_base : LibFF::AVRational = LibFF::AVRational.new(num: 0, den: 1)
  # stream start offset (MPEG-TS etc. start at 1.4 s, not 0): every media
  # time the app sees is start-relative — positions, durations, seeks
  @start_off : Float64 = 0.0
  @frame_dur : Float64 = 1.0 / 30.0
  # PTS of the frame currently shown (decode frontier for pacing), and
  # of the next one to decode. @display_pts tracks the newest CONVERTED
  # frame (what is actually on screen — debug/A-V sync metric; decode
  # can run a LEAD ahead of it feeding audio).
  @shown_pts : Float64 = 0.0
  @display_pts : Float64 = 0.0
  @next_pts : Float64 = 0.0
  # wall-clock fallback master: video seconds at @clock_origin monotonic s
  @clock_origin : Float64 = 0.0
  @frame_count : Int32 = 0
  # real decode rate: frames per WALL second (the old media-time
  # accumulator always printed the nominal fps — useless as a
  # "keeping up" signal)
  @fps_frames : Int32 = 0
  @fps_wall : Float64 = 0.0
  @pending_blit : Bool = false
  # the decoder (or reader) thread is stuck inside a native call that
  # never returns (MediaCodec dequeue on a stream the chip refuses —
  # one bad file on a real device). Set by #dec_wait_first's timeout;
  # #close then takes the abandon path — no joins, the thread-owned
  # contexts leak deliberately.
  @dec_stuck : Bool = false

  def dec_stuck? : Bool
    @dec_stuck
  end

  # Диагностические крошки стадий open_prepare (VideoLoader ставит
  # свой лог-хук): при нативном зависании последняя строка журнала —
  # шаг, на котором застряли. nil — тихо.
  def stage_log=(hook : Proc(String, Nil)?)
    @stage_log = hook
  end
  @stage_log : Proc(String, Nil)? = nil

  private def stage(msg : String) : Nil
    @stage_log.try &.call(msg)
  end
  # open_prepare succeeded, open_attach not run yet (the VideoLoader
  # handoff: prepare runs on its worker, attach on the frame thread)
  @attach_pending : Bool = false
  getter decode_fps : Float64 = 0.0

  # --- audio ---
  @a_fmt : LibFF::AVFormatContext*? = nil
  # Video demuxer read-ahead: the UI tick never touches the file. A
  # thread owns the VIDEO AVFormatContext and keeps a packet queue
  # filled; #decode_next_frame pops from it. Android: every
  # av_read_frame through the fd bridge (/proc/self/fd → FUSE) is a
  # round trip — 3 ms avg, 10-19 ms worst — and 5-9 of those a second
  # inside the tick each cost a vsync (50 real fps at a 6 ms frame).
  # Seek/close stop the thread (join ≤ one read), the seek itself runs
  # on the UI side, then the thread restarts on the new position.
  @ra_q : Deque(LibFF::AVPacket*) = Deque(LibFF::AVPacket*).new
  @ra_mx = Thread::Mutex.new
  # Two wake-ups: the reader parks while the queue is FULL and must be
  # woken by every pop (one cv for both sides let the reader sleep
  # through the drain — the queue emptied in ~2 s and the tick starved
  # for good); the UI's open/seek pop parks while the queue is EMPTY
  # and is woken by every push.
  @ra_cv_full = Thread::ConditionVariable.new
  @ra_cv_empty = Thread::ConditionVariable.new
  @ra_thread : Thread? = nil
  @ra_stop = false   # under @ra_mx
  @ra_eof = false    # under @ra_mx: demuxer hit EOF, queue may still hold packets
  RA_MAX_PACKETS = 120 # ~2 s at 60 fps, a few MB of compressed video
  # Android decode thread: the MediaCodec wrapper blocks INSIDE
  # avcodec_send_packet/receive_frame (full input → wait for an output
  # buffer; 2 ms avg, 8-13 ms worst per frame — inside the tick each
  # worst case cost a vsync). So the thread owns the AVCodecContext:
  # packets from the read-ahead queue → decoded frames (refcounted, no
  # pixel copy) into this queue; the tick takes the frames that are due
  # and ships the newest. Depth 6 paces the decoder ~100 ms ahead.
  @dec_q : Deque(LibFF::AVFrame*) = Deque(LibFF::AVFrame*).new
  @dec_mx = Thread::Mutex.new
  @dec_cv_full = Thread::ConditionVariable.new
  @dec_cv_empty = Thread::ConditionVariable.new
  @dec_thread : Thread? = nil
  @dec_stop = false  # under @dec_mx
  @dec_eof = false   # under @dec_mx: decoder drained, no more frames
  DEC_MAX_FRAMES = 6
  @a_codec_ctx : LibFF::AVCodecContext*? = nil
  @a_frame : LibFF::AVFrame*? = nil
  @a_packet : LibFF::AVPacket*? = nil
  @a_index : Int32 = -1
  @a_time_base : LibFF::AVRational = LibFF::AVRational.new(num: 0, den: 1)
  @a_start_off : Float64 = 0.0
  @ring : MinAudio::PlaybackRing? = nil
  @a_frames : Array(AudioChunk) = [] of AudioChunk
  @a_next_pts : Float64 = Float64::NAN # media pts at the backlog tail
  @a_eof : Bool = false
  # audio clock anchor: media pts at @a_base_consumed played frames
  @a_base_pts : Float64 = 0.0
  @a_base_consumed : UInt64 = 0_u64
  # Wall-clock extrapolation of the audio clock between device
  # callbacks (ffplay's get_clock). consumed_frames only moves inside
  # the audio callback, whose period is the device burst — ~10 ms on
  # macOS, 85+ ms on Android (AAudio). A stepwise clock jumps 5-6
  # video frames at once: #advance decodes the whole batch and #blit
  # shows only the last one — 60 decoded fps, ~11 SHOWN fps (measured
  # on the Android emulator: 50 of 60 UI ticks advanced the clock by
  # 0 frames, 11 ticks by 5-6). Between two readings the device plays
  # at the sample rate, so the clock advances linearly by wall time;
  # every new reading re-anchors the line (a few ms of correction).
  # The extrapolation is capped: a device that stops delivering
  # callbacks (route change, error) freezes the clock after the cap
  # instead of running the video away from the stalled audio.
  @a_clk_pts : Float64 = 0.0      # consumed-based clock at the last reading
  @a_clk_wall : Float64 = 0.0     # when that reading was taken
  @a_clk_consumed : UInt64 = 0_u64
  @a_clk_live : Bool = false      # anchor valid (nil-able flag)
  CLOCK_EXTRAP_CAP = 0.25
  # Smoothing of the master clock. The raw line above STEPS on every
  # re-anchor: the callback period on Android is tens of ms (85+ on
  # AAudio), the anchor lands at OBSERVATION time (a UI tick AFTER the
  # callback ran — the extrapolated value overshoots by that delay), and
  # burst delivery bunches consumed by whole periods. Measured on a
  # 60 fps clip over a steady 60 Hz loop (Huawei): 2-4 ticks/s where
  # the clock jumps 25+ ms — the decode gate opens for two frames, #blit
  # shows only the newest, the skipped frame is the visible judder.
  # The smooth line chases the raw one: advance by wall time with a
  # speed offset (slew) aimed at the residual error, clamped to
  # ±CLOCK_SLEW — the correction spreads over seconds (±1% of speed,
  # below perception) and the clock itself never steps. Residuals past
  # CLOCK_RESYNC snap instead of chasing (a real discontinuity —
  # seek/play re-anchor, a device that died — must not turn into
  # minutes of drift).
  @a_sm_pts : Float64 = 0.0  # smooth line at @a_sm_wall
  @a_sm_wall : Float64 = 0.0 # when the smooth line was last advanced
  @a_sm_slew : Float64 = 0.0 # chase speed offset, ±CLOCK_SLEW
  @a_sm_live : Bool = false  # smooth line valid (nil-able flag)
  CLOCK_SLEW = 0.01          # max chase speed offset: ±1% of realtime
  CLOCK_RESYNC = 0.08        # snap threshold: a real discontinuity
  @video_eof : Bool = false
  # output volume (applies to the ring; re-applied when a new ring opens)
  @volume : Float32 = 1.0f32

  # how much decoded audio to keep ahead of the clock (s), and the ring
  # capacity (s) absorbing UI-frame hiccups
  AUDIO_LEAD  = 0.30
  AUDIO_RING  = 1.00
  # drop/pad tolerance for discontinuities (s)
  AUDIO_EPS   = 0.02
  @@a_written : Int32 = 0  # debug counter
  @@a_dropped : Int32 = 0
  @@a_padded  : Int32 = 0

  CLOCK_START = Time.instant

  private def now_sec : Float64
    (Time.instant - CLOCK_START).total_seconds
  end

  def initialize(@ctx : Egui::Context)
    LibFF.av_log_set_level(
      (ENV["EGUI_VIDEO_AVLOG"]?.try &.to_i?) || LibFF::AV_LOG_ERROR)
  end

  def playing? : Bool
    @state == State::Playing
  end

  # Volume 0..1 — straight to the playback device, remembered for the
  # next open (files without audio simply store it).
  def volume=(v : Float32) : Nil
    @volume = v.clamp(0.0f32, 1.0f32)
    @ring.try(&.volume = @volume)
  end

  def volume : Float32
    @volume
  end

  def open? : Bool
    @state != State::Closed
  end

  # True while the adaptive pipeline DOWNSCALES below the native source
  # resolution (quality traded for frame rate) — the UI marks it.
  def downscaled? : Bool
    return false if @lad.empty?
    native = @lad[0]
    (@lad[@li]? || native) < native
  end

  def audio? : Bool
    !@ring.nil?
  end

  # The audio master clock: media seconds corresponding to the frame the
  # device is playing right now (underrun silence keeps it contiguous).
  # Linear by wall time between device readings (see @a_clk_pts), then
  # slew-limited smoothing of that line (see @a_sm_pts).
  private def audio_clock : Float64
    ring = @ring
    return @shown_pts unless ring
    consumed = ring.consumed_frames
    # A fresh ring (reopen) starts at 0 while the anchor still holds the
    # previous session's count — the UInt64 delta would underflow. Clamp;
    # #play re-anchors the clock before the device runs.
    delta = consumed >= @a_base_consumed ? consumed - @a_base_consumed : 0_u64
    pts = @a_base_pts + delta.to_f64 / @audio_rate
    now = now_sec
    unless @a_clk_live && consumed == @a_clk_consumed
      @a_clk_live = true
      @a_clk_consumed = consumed
      @a_clk_pts = pts
      @a_clk_wall = now
    end
    # the raw line: reading + capped wall extrapolation (the clock of the
    # pre-smoothing design — the chase target)
    raw = @a_clk_pts + {(now - @a_clk_wall), CLOCK_EXTRAP_CAP}.min
    unless @a_sm_live
      @a_sm_live = true
      @a_sm_pts = raw
      @a_sm_wall = now
      @a_sm_slew = 0.0
      return raw
    end
    pred = @a_sm_pts + (now - @a_sm_wall) * (1.0 + @a_sm_slew)
    if (raw - pred).abs > CLOCK_RESYNC ||
       ((now - @a_clk_wall) >= CLOCK_EXTRAP_CAP && pred >= raw)
      # discontinuity beyond the chase budget, or a device that stopped
      # delivering callbacks (the raw line is pinned at the cap and the
      # smooth one has caught up — freeze with it): snap, stop chasing
      @a_sm_pts = raw
      @a_sm_wall = now
      @a_sm_slew = 0.0
      return raw
    end
    # chase: keep the wall-time advance, re-aim the slew at the residual
    # error (clamped — the correction lands over err/CLOCK_SLEW seconds)
    @a_sm_pts = pred
    @a_sm_wall = now
    @a_sm_slew = (raw - pred).clamp(-CLOCK_SLEW, CLOCK_SLEW)
    pred
  end

  # Drop the extrapolation anchor: the next #audio_clock reading
  # re-anchors from the (new) base — play/seek/pause re-position the
  # clock, a stale line would extrapolate from the old position.
  private def reset_audio_clock_anchor : Nil
    @a_clk_live = false
    @a_sm_live = false
  end

  # Current playback position in seconds (audio clock while playing with
  # audio, wall clock without, shown frame otherwise).
  def position : Float64
    return @shown_pts unless playing?
    t = @ring ? audio_clock : now_sec - @clock_origin
    t.clamp(0.0, duration > 0 ? duration : Float64::MAX)
  end

  # open = prepare + attach, back to back for synchronous callers (the
  # examples/video app, probes). The gallery goes through VideoLoader
  # (loader.cr): #open_prepare on its worker thread, #open_attach from
  # #poll on the frame thread.
  def open(path : String) : Bool
    open_prepare(path) && open_attach
  end

  # The heavy half of #open, safe OFF the frame thread (VideoLoader's
  # worker runs it): the fd-bridge resolve, both demuxer probes, the
  # decoder init (MediaCodec NDK / VideoToolbox / VAAPI / D3D11 — all
  # thread-neutral), the audio device, the demux/decode threads and —
  # except the GPU-import fast paths — the first frame DECODED.
  # Everything touching A-thread state (the stream texture, the video
  # id, plane uploads) is deferred to #open_attach, so a prepare-only
  # player owns no GPU objects and closes thread-neutrally (every
  # teardown path guards on the still-zero ids).
  def open_prepare(path : String) : Bool
    close
    fmt_ptr = Pointer(LibFF::AVFormatContext).null
    code = LibFF.avformat_open_input(pointerof(fmt_ptr), path.to_unsafe, nil, nil)
    if code < 0 || fmt_ptr.null?
      @error = "open failed: #{FF.error_string(code)}"
      return false
    end
    @fmt = fmt_ptr
    if LibFF.avformat_find_stream_info(fmt_ptr, nil) < 0
      @error = "no stream info"
      close
      return false
    end

    dec_ptr = Pointer(Void).null
    idx = LibFF.av_find_best_stream(fmt_ptr, LibFF::AVMEDIA_TYPE_VIDEO,
      -1, -1, pointerof(dec_ptr), 0)
    if idx < 0
      @error = "no video stream"
      close
      return false
    end
    st = fmt_ptr.value.streams[idx]
    par = st.value.codecpar.value
    @stream_index = st.value.index
    @time_base = st.value.time_base
    @rotation = LibVideoPool.stream_rotation(st)
    @video_codec = FF.codec_name(par.codec_id)
    st_start = st.value.start_time
    if st_start != LibFF::NOPTS && st_start > 0
      @start_off = st_start.to_f64 * @time_base.num / @time_base.den
    else
      @start_off = 0.0
    end

    codec = dec_ptr
    codec = LibFF.avcodec_find_decoder(par.codec_id) if codec.null?
    if codec.null?
      @error = "no decoder for codec #{FF.codec_name(par.codec_id)}"
      close
      return false
    end
    # Android's hw decode lives in ffmpeg's *_mediacodec WRAPPER decoders
    # (avcodec_find_decoder returns the software one). ON for real
    # hardware (bench: Xiaomi Pad 6S Pro decodes 5952x3968 HEVC at 34 fps
    # where software crawls at 2.45); the emulator's goldfish codecs
    # deadlock the wrapper, so egui_video_mc_available gates them out.
    # EGUI_VIDEO_HW=0 forces software. The wrapper needs no hw_device or
    # get_format — with no output surface it runs MediaCodec in
    # byte-buffer copy-back mode and hands the decoder NV12 frames to
    # the regular sws path.
    sw_codec = Pointer(Void).null
    {% if flag?(:android) %}
      if ENV["EGUI_VIDEO_HW"]? != "0" && LibVideoPool.mc_available != 0
        sw_codec = codec
        if (mc = mediacodec_decoder_for(par.codec_id)) && !mc.null?
          codec = mc
          @mc = true
        end
      end
    {% end %}
    cctx = LibFF.avcodec_alloc_context3(codec)
    if LibFF.avcodec_parameters_to_context(cctx, st.value.codecpar) < 0
      @error = "decoder init failed"
      LibFF.avcodec_free_context(pointerof(cctx))
      close
      return false
    end
    cctx.value.pkt_timebase = @time_base
    if (dn = FF.decoder_name(codec)).starts_with?("vp8") || dn.starts_with?("libvpx")
      cctx.value.thread_count = 1
      cctx.value.thread_type = 0
    else
      if {{ flag?(:windows) }}
        # D3D11VA + frame threading corrupts the hw frame buffer list
        # (flaky C0000005 inside av_frame_replace / av_hwframe_get_buffer
        # once ~16 workers race the shared-device VP blit) — single
        # thread is stable and plenty for hw decode (the GPU does the
        # heavy lifting; EGUI_VIDEO_THREADS=t:type overrides).
        cctx.value.thread_count = 1
        cctx.value.thread_type = 0
      else
        cctx.value.thread_count = 0
        # FF_THREAD_FRAME (1): what mpv/ffplay use — H264/HEVC decode
        # scales near-linearly with cores. Slice threading (2) splits ONE
        # frame and stalls at 2-3× on big resolutions; frame threading
        # decodes several frames at once, which is what heavy 4K/6K files
        # need to keep up with realtime.
        cctx.value.thread_type = 1
      end
    end
    if (t = ENV["EGUI_VIDEO_THREADS"]?)
      count, _, ttype = t.partition(':')
      cctx.value.thread_count = count.to_i? || 0
      cctx.value.thread_type = ttype.to_i? || 0
    end
    # hw decode BEFORE open2: hw_device_ctx must be attached when the
    # decoder initializes (get_format then offers the hw pix fmt).
    # par.format = the container's pix_fmt hint — the VT 4:2:2 gate
    # (see setup_hw) turns non-4:2:0 streams away from VideoToolbox
    hw = setup_hw(cctx, codec, par.format)
    darwin = {{ flag?(:darwin) }}
    if hw && (darwin ? !@@nv12_dead : !@@zc_dead) &&
       LibEguiCr.video_supported != 0 && ENV["EGUI_VIDEO_ZC"]? != "0"
      if darwin
        # macOS fast path. Metal first: VideoToolbox decodes straight into
        # CVPixelBuffers whose IOSurface planes the shim wraps as
        # MTLTextures — no transfer, no copy (see #vt_zc_frame). The GL
        # fallback (and the Metal upload fallback after a mid-session
        # wrap failure) keeps the copy-back NV12/P010 model (see
        # #vt_frame): av_hwframe_transfer_data is the per-frame barrier.
        if LibEguiCr.video_zc_supported != 0 && !@@mtl_dead &&
           ENV["EGUI_VIDEO_MTL"]? != "0"
          @mtl_zc = true
          STDERR.puts("video: fast path (Metal zero-copy)") if ENV["EGUI_VIDEO_DEBUG"]?
        else
          @nv12 = true
          STDERR.puts("video: fast path (VideoToolbox + GPU YUV)") if ENV["EGUI_VIDEO_DEBUG"]?
        end
        # the video ring id itself is #open_attach's (frame thread) —
        # only the fast-path FLAG is decided here
      elsif {{ flag?(:windows) }} && (dev = @hw_device)
        # Windows zero-copy: D3D11VA decodes into the fixed pool (one
        # array texture), each frame runs through the hardware
        # VideoProcessor into a small RGBA ring, and GL samples the ring
        # through WGL_NV_DX_interop2 — no pixel crosses to the CPU (see
        # #dx_frame). The pool must match what the DECODER will output:
        # the probe is the same one the Linux zc path runs.
        sw_fmt, pw, ph = probe_hw_params(path, codec) ||
                         {par.format == 62 ? 158 : 23, # P010LE / NV12
                          @width > 0 ? @width : par.width,
                          @height > 0 ? @height : par.height}
        unless (fref = LibVideoPool.pool_create(dev, @@hw_pix_fmt,
                 sw_fmt, pw, ph, 34)).null?
          # GStreamer-style FIXED surface pool (gstvaallocator) — the
          # same reasoning as the VAAPI one below; one Texture2D ARRAY
          # (34 slices) with BIND_DECODER|SHADER_RESOURCE (set in C).
          cctx.value.hw_frames_ctx = LibFF.av_buffer_ref(fref)
          cctx.value.extra_hw_frames = 8
          @zc_frames = fref
          # the get_format callback re-attaches this ref on the decoding
          # context (ffmpeg strips the pre-open2 attach — see HW_GET_FORMAT)
          @@hw_pool_ref = fref
          @zc = true
          @dx = true
          STDERR.puts("video: zero-copy path (D3D11VA + VP), fixed pool") if ENV["EGUI_VIDEO_DEBUG"]?
        end
      elsif !{{ flag?(:android) }} && (dev = @hw_device)
        # The pool must match what the DECODER will output: probe it by
        # decoding one frame (see #probe_hw_params) — a wrong sw_format
        # guess makes ffmpeg drop our fixed pool for a dynamic one.
        sw_fmt, pw, ph = probe_hw_params(path, codec) ||
          {par.format == 62 ? 158 : 23, # P010LE / NV12 (container hint)
           @width > 0 ? @width : par.width,
           @height > 0 ? @height : par.height}
        unless (fref = LibVideoPool.pool_create(dev, @@hw_pix_fmt,
                 sw_fmt, pw, ph, 34)).null?
          # GStreamer-style FIXED surface pool (gstvaallocator): surfaces
          # pre-allocated once, recycled by the decoder forever — the
          # dynamic pool allocated a NEW surface per frame (unique dmabuf
          # inodes → export+import churn → the ~700-frame degradation).
          # Struct writes live in C (backend/video_pool.c) — Crystal-side
          # offsets kept drifting. ONLY under zc: the copy-back fallback
          # needs the decoder's own pool (scale_vaapi refuses ours).
          cctx.value.hw_frames_ctx = LibFF.av_buffer_ref(fref)
          cctx.value.extra_hw_frames = 8
          @zc_frames = fref
          # the get_format callback re-attaches this ref on the decoding
          # context (ffmpeg strips the pre-open2 attach — see HW_GET_FORMAT)
          @@hw_pool_ref = fref
          @zc = true
          STDERR.puts("video: zero-copy path (Vulkan), fixed pool") if ENV["EGUI_VIDEO_DEBUG"]?
        end
      end
    end
    if LibFF.avcodec_open2(cctx, codec, nil) < 0
      detach_hw(cctx) if hw # hw may be why open failed — retry software
      if hw && LibFF.avcodec_open2(cctx, codec, nil) < 0
        hw = false
      end
      {% if flag?(:android) %}
        # The mediacodec wrapper refused (device, size or profile) —
        # rebuild the context on the plain software decoder before
        # giving up; detaching hw alone cannot turn a wrapper sw.
        if !hw && !sw_codec.null? && codec != sw_codec
          LibFF.avcodec_free_context(pointerof(cctx))
          codec = sw_codec
          cctx = LibFF.avcodec_alloc_context3(codec)
          sw_ok = false
          unless cctx.null?
            sw_ok = LibFF.avcodec_parameters_to_context(
              cctx, st.value.codecpar) >= 0
            if sw_ok
              cctx.value.pkt_timebase = @time_base
              cctx.value.thread_count = 0
              cctx.value.thread_type = 1
              sw_ok = LibFF.avcodec_open2(cctx, codec, nil) >= 0
            end
          end
          unless sw_ok
            @error = "decoder init failed"
            LibFF.avcodec_free_context(pointerof(cctx)) unless cctx.null?
            close
            return false
          end
        end
      {% end %}
      unless hw
        @error = "decoder init failed"
        LibFF.avcodec_free_context(pointerof(cctx))
        close
        return false
      end
    end
    @codec_ctx = cctx
    stage("video: codec open (mc=#{@mc})")
    if ENV["EGUI_VIDEO_DEBUG"]? && @zc
      still = cctx.value.hw_frames_ctx == @zc_frames ||
              LibVideoPool.ref_data(cctx.value.hw_frames_ctx) ==
              LibVideoPool.ref_data(@zc_frames.not_nil!)
      STDERR.puts("video: zc pool on cctx after open2: #{still}")
    end
    {% if flag?(:android) %}
      # MediaCodec copy-back hands the decoder CPU NV12 frames: ship the
      # planes straight to the video shader (R8/RG8 upload, YUV→RGB on
      # the GPU) — no sws, no RGBA buffer, native resolution. The RGBA
      # stream texture materializes only if the path falls back.
      if @mc && LibEguiCr.video_supported != 0 && !@@nv12_dead &&
         ENV["EGUI_VIDEO_NV12"]? != "0"
        @nv12 = true
      end
    {% end %}

    @frame = LibFF.av_frame_alloc
    @packet = LibFF.av_packet_alloc

    @width = par.width > 0 ? par.width : LibVideoPool.cctx_width(cctx)
    @height = par.height > 0 ? par.height : LibVideoPool.cctx_height(cctx)
    dur = st.value.duration
    # st.duration / fmt.duration are start-relative (end − start), unlike
    # frame pts — no @start_off subtraction here
    if dur > 0
      @duration = dur.to_f64 * @time_base.num / @time_base.den
    elsif fmt_ptr.value.duration > 0
      @duration = fmt_ptr.value.duration / 1_000_000.0
    else
      @duration = 0.0
    end
    avg = st.value.avg_frame_rate
    if avg.num > 0 && avg.den > 0
      @frame_dur = avg.den.to_f64 / avg.num
      @fps = avg.num.to_f64 / avg.den
    else
      @frame_dur = 1.0 / 30.0
      @fps = 0.0
    end

    unless @zc || @nv12 || @mtl_zc # fast paths own no CPU pixels — the
                                  # copy-back texture materializes lazily
                                  # on fallback
      # prepare-side: the CPU buffer only; the stream texture (the
      # registry is A-thread state) is #open_attach's
      @rgba = Bytes.new(@width * @height * 4)
    end

    open_audio(path)
    stage("video: audio #{@ring ? "ring" : (@audio_note || "none")}")

    @path = path
    @error = nil
    @frame_count = 0
    if ENV["EGUI_VIDEO_DEBUG"]? && @zc
      m2 = LibVideoPool.ref_data(@codec_ctx.not_nil!.value.hw_frames_ctx) ==
           LibVideoPool.ref_data(@zc_frames.not_nil!)
      STDERR.puts("video: zc pool before first decode: #{m2} " \
                  "(raw=#{@codec_ctx.not_nil!.value.hw_frames_ctx.address})")
    end
    ra_start # the demuxer is the reader's from here (see @ra_q)
    {% if flag?(:android) %}
      dec_start # and the codec the decoder's (see @dec_q)
    {% end %}
    # First frame: DECODED here, SHIPPED in #open_attach. The Android
    # decode thread: wait for the frame to APPEAR in the queue
    # (#dec_wait_first) — the pop and the plane upload are the frame
    # thread's. The GPU-import fast paths (zc/mtl/nv12) ship inside
    # the decode, which is A-thread state — their whole first decode
    # moves to attach. Plain software: decode under @batch_hold — the
    # frame parks in @hold_frame by reference, no pixels convert;
    # #flush_hold in attach converts and blits.
    if @dec_thread
      stage("video: first frame: waiting")
      ok = dec_wait_first
      stage("video: first frame: #{ok ? "ok" : "TIMEOUT"}")
    elsif @zc || @nv12 || @mtl_zc
      ok = true
    else
      @batch_hold = true
      ok = decode_next_frame
      stage("video: first frame: sw #{ok ? "ok" : "none"}")
    end
    unless ok
      {% if flag?(:android) %}
        dec_stop_and_join
      {% end %}
      ra_stop_and_join
      return false
    end
    @attach_pending = true
    true
  end

  # The frame-side half of #open (VideoLoader#poll runs it): the GPU
  # objects and the first frame's SHIP. A-thread only — the shim's
  # texture and video ops write the CURRENT BUILD. Bounded work: one
  # frame's upload and the audio prebuffer.
  def open_attach : Bool
    return false unless @attach_pending
    @attach_pending = false
    if @zc || @nv12 || @mtl_zc
      # fast paths: the video ring id — every upload below rides this
      # thread with it
      @video_id = LibEguiCr.video_create
      @video_texture_id = @video_id.to_u64
    else
      @texture_id = @ctx.textures.create_stream(@width, @height)
      if @texture_id.zero?
        @error = "texture creation failed"
        close
        return false
      end
    end
    if @hold_pending
      # the software frame decoded (and held) in prepare → pixels +
      # stream texture
      flush_hold(nil)
    else
      unless decode_next_frame # Android pops the warmed queue; the
        # GPU-import paths decode+import here — the codec is open either way
        {% if flag?(:android) %}
          dec_stop_and_join
        {% end %}
        ra_stop_and_join
        return false
      end
    end
    blit
    prebuffer_audio(@shown_pts)
    @state = State::Paused
    play
    true
  end

  # Best audio stream + decoder + the playback ring. Fully degradable:
  # no audio stream / no decoder / no device → video-only, wall clock.
  #
  # Audio demuxes through its OWN AVFormatContext on the same file: one
  # shared demuxer would couple the streams' pacing (feeding audio LEAD
  # ahead means reading video packets early — and frames pulled past
  # their display moment are gone forever). Two independent contexts
  # read/seek/EOF on their own timelines; both report time in seconds,
  # so the streams stay on one clock.
  private def open_audio(path : String) : Nil
    afmt_ptr = Pointer(LibFF::AVFormatContext).null
    code = LibFF.avformat_open_input(pointerof(afmt_ptr), path.to_unsafe, nil, nil)
    if code < 0 || afmt_ptr.null?
      @audio_note = "audio open failed: #{FF.error_string(code)}"
      return
    end
    if LibFF.avformat_find_stream_info(afmt_ptr, nil) < 0
      LibFF.avformat_close_input(pointerof(afmt_ptr))
      @audio_note = "no audio stream info"
      return
    end
    @a_fmt = afmt_ptr

    dec_ptr = Pointer(Void).null
    idx = LibFF.av_find_best_stream(afmt_ptr, LibFF::AVMEDIA_TYPE_AUDIO,
      -1, -1, pointerof(dec_ptr), 0)
    if idx < 0
      @audio_note = "no audio stream"
      close_audio
      return
    end
    st = afmt_ptr.value.streams[idx]
    par = st.value.codecpar.value
    codec = dec_ptr
    codec = LibFF.avcodec_find_decoder(par.codec_id) if codec.null?
    if codec.null?
      @audio_note = "no decoder for codec #{FF.codec_name(par.codec_id)}"
      close_audio
      return
    end
    cctx = LibFF.avcodec_alloc_context3(codec)
    if LibFF.avcodec_parameters_to_context(cctx, st.value.codecpar) < 0 ||
       LibFF.avcodec_open2(cctx, codec, nil) < 0
      LibFF.avcodec_free_context(pointerof(cctx))
      @audio_note = "audio decoder init failed"
      close_audio
      return
    end
    cctx.value.pkt_timebase = st.value.time_base
    cctx.value.thread_count = 1
    @a_codec_ctx = cctx
    @a_frame = LibFF.av_frame_alloc
    @a_packet = LibFF.av_packet_alloc
    @a_index = st.value.index
    @a_time_base = st.value.time_base
    a_start = st.value.start_time
    if a_start != LibFF::NOPTS && a_start > 0
      @a_start_off = a_start.to_f64 * @a_time_base.num / @a_time_base.den
    else
      @a_start_off = 0.0
    end
    @audio_rate = par.sample_rate
    @audio_channels = {par.ch_nb_channels, 1}.max
    @audio_codec = FF.codec_name(par.codec_id)

    if @audio_rate <= 0 || @audio_channels <= 0
      @audio_note = "bad audio parameters"
      close_audio
      return
    end
    begin
      @ring = MinAudio::PlaybackRing.new(
        @audio_rate, @audio_channels,
        ring_frames: (@audio_rate * AUDIO_RING).to_i32)
      @ring.not_nil!.volume = @volume
    rescue ex : MinAudio::Error
      @audio_note = "audio device: #{ex.message}"
      close_audio
    end
  end

  def play : Nil
    return unless @state == State::Paused || @state == State::Eof
    if @state == State::Eof
      return unless seek(0.0)
    end
    if (ring = @ring)
      # (re)anchor the audio clock at the shown frame, then run the
      # device — consumed counts from this anchor.
      @a_base_pts = @shown_pts
      @a_base_consumed = ring.consumed_frames
      reset_audio_clock_anchor
      ring.start
    end
    @clock_origin = now_sec - @shown_pts
    @state = State::Playing
  end

  def pause : Nil
    return unless @state == State::Playing
    @shown_pts = position
    # ma_device_stop freezes the callback — the audio clock freezes with
    # it, so resume continues exactly where pause left off.
    @ring.try(&.stop)
    reset_audio_clock_anchor
    @state = State::Paused
  end

  def toggle : Nil
    playing? ? pause : play
  end

  # Frame stepping (paused only). Forward: decode exactly one frame and
  # show it (clock = nil forces the convert — pacing must not swallow a
  # manually requested frame). Back: keyframe seek + forward decode to
  # the previous frame boundary — heavier than forward, but that is the
  # codec's nature (frames past the previous keyframe are not stored).
  # Stepping back out of Eof returns to Paused, so Play continues from
  # the stepped-to frame instead of restarting the file.
  def step_forward : Bool
    return false unless open? && !playing?
    ok = decode_next_frame(nil)
    blit
    @state = State::Paused if ok && @state == State::Eof
    ok
  end

  # Pass 1 of #step_back: keyframe seek + decode forward to the first
  # frame AT/PAST `shown`; returns the pts of the frame immediately
  # before it (the one-real-frame-back target). nil when `shown` sits at
  # the first frame — nothing before it. Every frame up to the break is
  # converted (clock = nil), so the display already shows the frame at
  # `shown`; the caller re-lands on the returned pts.
  private def prev_frame_pts(shown : Float64) : Float64?
    fmt = @fmt
    return nil unless fmt
    # metadata frame_dur is only a BACKWARD seek hint here — landing
    # exactness comes from the pts-threshold break below
    hint = {shown - @frame_dur, 0.0}.max
    ts = ((hint + @start_off) * 1_000_000).to_i64
    return nil if LibFF.avformat_seek_file(fmt, -1, Int64::MIN, ts, Int64::MAX,
      LibFF::AVSEEK_FLAG_BACKWARD) < 0
    LibFF.avcodec_flush_buffers(@codec_ctx.not_nil!) if @codec_ctx
    hw_graph_reset
    @video_eof = false
    eps = 0.001
    prev : Float64? = nil
    guard = 600
    while guard > 0
      break unless decode_next_frame(nil)
      break if @shown_pts >= shown - eps
      prev = @shown_pts
      guard -= 1
    end
    prev
  end

  # Pass 2 of #step_back: decode forward to EXACTLY the frame with pts
  # `t` — a real frame boundary taken from a decoded frame. The break is
  # pts-based (`>= t - eps`), not dur-tolerance based, so the landing is
  # metadata-free: with monotonic pts the first frame satisfying it IS t.
  # Returns false when the demuxer seek fails.
  private def land_exact(t : Float64) : Bool
    fmt = @fmt
    return false unless fmt
    ts = ((t + @start_off) * 1_000_000).to_i64
    return false if LibFF.avformat_seek_file(fmt, -1, Int64::MIN, ts, Int64::MAX,
      LibFF::AVSEEK_FLAG_BACKWARD) < 0
    LibFF.avcodec_flush_buffers(@codec_ctx.not_nil!) if @codec_ctx
    hw_graph_reset
    @video_eof = false
    eps = 0.001
    guard = 600
    while guard > 0
      break unless decode_next_frame(nil)
      break if @shown_pts >= t - eps
      guard -= 1
    end
    true
  end

  # Stepping scans decode with the DISPLAY PUSH suspended (@land_target):
  # frames strictly before the target are bookkeeping-only — no GPU push,
  # no pixel conversion — so the keyframe-to-target walk is invisible on
  # screen (it would otherwise read as a fast-forward scrub past the
  # viewer). The first frame at/past the target clears the target and
  # goes through the full push path — it IS the landed frame. INFINITY
  # suspends everything (pass 1 of #step_back). nil = normal playback.
  @land_target : Float64? = nil

  private def push_suspended?(pts0 : Int64) : Bool
    t = @land_target || return false
    return true if pts0_to_sec(pts0) < t - 0.001
    @land_target = nil # the landed frame — push it
    false
  end

  private def pts0_to_sec(pts0 : Int64) : Float64
    pts0 != LibFF::NOPTS && pts0 >= 0 ? pts_to_seconds(pts0) : @shown_pts + @frame_dur
  end

  # One bookkeeping-only decoded frame: pts advances, nothing displays.
  private def scan_frame_only(frame : LibFF::AVFrame*, pts0 : Int64) : Nil
    LibFF.av_frame_unref(frame)
    @shown_pts = pts0_to_sec(pts0)
    @next_pts = @shown_pts + @frame_dur
    @frame_count += 1
  end

  def step_back : Bool
    return false unless open? && !playing?
    prev = nil
    begin
      # pass 1: pure pts scan with the display push suspended (INFINITY
      # suspends everything) — the screen keeps showing the current
      # frame while the decoder walks back to the keyframe and forward.
      # The threshold rides the DISPLAYED frame (@display_pts), not the
      # decode frontier: pause freezes shown_pts at the audio clock,
      # which can sit a frame PAST the picture — a step back must undo a
      # VISIBLE frame.
      @land_target = Float64::INFINITY
      shown = @display_pts < @shown_pts ? @display_pts : @shown_pts
      prev = prev_frame_pts(shown)
      STDERR.puts("video: step_back shown_old=#{shown.round(3)} prev=#{prev.try &.round(3)}") if ENV["EGUI_VIDEO_DEBUG"]?
      return false unless prev
      # pass 2: decode forward; exactly the frame at `prev` pushes
      @land_target = prev
      land_exact(prev)
      STDERR.puts("video: step_back landed=#{@shown_pts.round(3)}") if ENV["EGUI_VIDEO_DEBUG"]?
    ensure
      @land_target = nil
    end
    seek_audio(prev)
    blit
    @next_pts = @shown_pts + @frame_dur
    @state = State::Paused if @state == State::Eof
    true
  end

  def stop : Nil
    close
  end

  # Release everything and go back to the placeholder state.
  def close : Nil
    if @dec_stuck
      close_abandoned
      return
    end
    @ctx.media_active = false # drivers resume their idle gates
    close_audio
    zc_disable
    nv12_disable
    mtl_teardown
    if (f = @zc_frames)
      fp = f
      LibFF.av_buffer_unref(pointerof(fp))
      @zc_frames = nil
      @@hw_pool_ref = nil # never re-attach a dying pool
    end
    hw_graph_reset
    if (sws = @sws)
      LibFF.sws_free_context(sws)
      @sws = nil
    end
    if @sw_frame
      swf = @sw_frame.not_nil!
      LibFF.av_frame_free(pointerof(swf))
      @sw_frame = nil
    end
    if @hold_frame
      hf = @hold_frame.not_nil!
      LibFF.av_frame_free(pointerof(hf))
      @hold_frame = nil
    end
    @hold_pending = false
    # an aborted first-frame decode leaves @batch_hold armed — a later
    # open would hold EVERY frame and never convert. @attach_pending: a
    # closed player must not attach (a superseded session polls after
    # its discard)
    @batch_hold = false
    @attach_pending = false
    if @packet
      pkt = @packet.not_nil!
      LibFF.av_packet_free(pointerof(pkt))
      @packet = nil
    end
    if @frame
      frame = @frame.not_nil!
      LibFF.av_frame_free(pointerof(frame))
      @frame = nil
    end
    if @codec_ctx
      cctx = @codec_ctx.not_nil!
      detach_hw(cctx)
      LibFF.avcodec_free_context(pointerof(cctx))
      @codec_ctx = nil
    end
    {% if flag?(:android) %}
      dec_stop_and_join # the decoder owns the codec context until here
    {% end %}
    ra_stop_and_join # the reader owns the demuxer until here
    if @fmt
      fmt = @fmt.not_nil!
      LibFF.avformat_close_input(pointerof(fmt))
      @fmt = nil
    end
    unless @texture_id.zero?
      @ctx.textures.destroy(@texture_id)
      @texture_id = 0_u64
    end
    @state = State::Closed
    @path = nil
    @shown_pts = @display_pts = @next_pts = 0.0
    @frame_count = 0
    @disp_w = @disp_h = 0
    @fps = 0.0
    @rotation = 0
    @video_eof = false
    # adaptation state: a fresh open re-runs the size search
    @lad.clear
    @li = @search_lo = @search_hi = 0
    @adapt_on = @adapt_locked = false
    @pipe_ms = 0.0
    @probe_n = 0
    @mc = false
  end

  # Разбор застрявшей сессии (см. @dec_stuck): стоп-флаги БЕЗ join'ов —
  # поток не вернётся, join ждал бы вечно и утянул вызывающего (воркера
  # лоадера или кадровый поток). Аудио-контексты никому не принадлежат
  # (аудио кормится кадровым потоком, его тут нет) — освобождаются;
  # демуксер и кодек УМЫШЛЕННО УТЕКАЮТ: их владелец всё ещё внутри
  # нативного вызова. Утечка ограничена одним кодеком на битый файл; поток,
  # если всё же оживёт, увидит стоп-флаг и выйдет сам.
  private def close_abandoned : Nil
    @ctx.media_active = false
    @ra_mx.synchronize do
      @ra_stop = true
      @ra_cv_full.broadcast
      @ra_cv_empty.broadcast
    end
    @dec_mx.synchronize do
      @dec_stop = true
      @dec_cv_full.broadcast
      @dec_cv_empty.broadcast
    end
    close_audio
    @state = State::Closed
    @path = nil
  end

  private def close_audio : Nil
    if (ring = @ring)
      ring.stop rescue nil
      ring.close
      @ring = nil
    end
    @a_frames.clear
    @a_eof = false
    @a_next_pts = Float64::NAN
    if @a_packet
      pkt = @a_packet.not_nil!
      LibFF.av_packet_free(pointerof(pkt))
      @a_packet = nil
    end
    if @a_frame
      frame = @a_frame.not_nil!
      LibFF.av_frame_free(pointerof(frame))
      @a_frame = nil
    end
    if @a_codec_ctx
      cctx = @a_codec_ctx.not_nil!
      LibFF.avcodec_free_context(pointerof(cctx))
      @a_codec_ctx = nil
    end
    if @a_fmt
      afmt = @a_fmt.not_nil!
      LibFF.avformat_close_input(pointerof(afmt))
      @a_fmt = nil
    end
    @a_index = -1
    @audio_rate = 0
    @audio_channels = 0
    @audio_codec = nil
    # the clock anchor rides the ring — a fresh ring starts at 0, a stale
    # anchor would underflow the consumed-frames delta (#audio_clock)
    @a_base_pts = 0.0
    @a_base_consumed = 0_u64
  end

  # Called every UI frame while a file is open. Audio mode: feed the
  # audio context to its LEAD window, flush the ring, then decode video
  # frames DUE at the audio clock (the device timeline is the truth).
  # Wall-clock mode (no ring): the original pacing, with a resync when
  # decode falls behind.
  # zc import died mid-play (software Vulkan, driver refusal): a
  # same-process reopen crashed in the decoder teardown (heap
  # corruption inside avcodec_free_context — the pool-owning close is
  # not reentrant mid-advance), so the safe fallback is a CLEAN STOP:
  # playback pauses with a status line; the user reopens the file,
  # which now takes the copy-back path (the zc latch is set). On real
  # GPUs imports succeed and this path never runs.
  @zc_reopen : String?

  def advance : Nil
    # keep the driver's media-bypass flag in sync with the state (the
    # 1 fps focus gate would stall the decode/audio pumps)
    @ctx.media_active = @state == State::Playing
    if (rp = @zc_reopen)
      @zc_reopen = nil
      @error = "zero-copy import failed — reopen the file (copy-back)"
      @state = State::Eof
      @ring.try(&.stop)
      STDERR.puts("video: zc import died — stopped, reopen for copy-back") if ENV["EGUI_VIDEO_DEBUG"]?
      return
    end
    return unless playing?
    if @ring
      ta = Time.instant
      feed_audio(audio_clock)
      pump_audio
      @@dbg_audio_ms += (Time.instant - ta).total_milliseconds
      @@dbg_audio_n += 1
      # zc: every decode carries a SYNCHRONOUS vaSyncSurface (the map
      # waits for the VPP job). A catch-up burst of 8 stacks 8 GPU syncs
      # into one UI tick — the multi-second freezes. Two per tick keeps
      # the ring fed (60 ticks/s × 2 = 4× realtime headroom) while the
      # syncs spread out; copy-back keeps its 8 (its syncs are cheap).
      budget = @zc ? 2 : 8
      @batch_hold = true # several frames may fall due: convert the newest only
      while budget > 0 && !@video_eof &&
            @next_pts <= audio_clock + @frame_dur * 0.6
        break unless decode_next_frame(audio_clock)
        budget -= 1
      end
      flush_hold(audio_clock)
      mark_eof if @video_eof && audio_drained?
    else
      now = now_sec
      budget = @zc ? 2 : 8
      @batch_hold = true
      while budget > 0 && @next_pts <= now - @clock_origin
        break unless decode_next_frame
        budget -= 1
      end
      flush_hold(nil)
      if budget.zero?
        @clock_origin = now - @shown_pts
      end
      mark_eof if @video_eof
    end
    blit
    # copy-back ladder: one sample per tick — convert + upload of this
    # tick's displayed frame (the per-frame sample used to miss the
    # upload and, under batching, saw only the hold's av_frame_ref)
    if @tick_conv_ms > 0.0 && (@hw_transfer || @mc) && @land_target.nil?
      adapt_tick(@tick_conv_ms + @tick_blit_ms)
    end
    @tick_conv_ms = 0.0
    @tick_blit_ms = 0.0
    debug_tick
  end

  # Every played frame (device-side) drained, backlog empty.
  private def audio_drained? : Bool
    ring = @ring
    return true unless ring
    @a_eof && @a_frames.empty? && ring.buffered_frames.zero?
  end

  # EGUI_VIDEO_DEBUG=1: one stderr line per second — the smoke test's
  # window into decode pacing and A/V sync without screenshot tooling.
  # Called from #advance while playing AND from the app while paused (the
  # clock freezing on pause is exactly what the line should show).
  @@debug_last : Float64 = -1.0
  @@advance_calls : Int32 = 0
  @@decode_calls : Int32 = 0

  # DEBUG(pipe): per-frame cost split of #decode_next_frame, read and
  # zeroed by the app through #debug_pipe_reset — the decoder wait
  # (avcodec_receive_frame: a synchronous hw wrapper such as Android's
  # MediaCodec blocks here for the whole decode latency when it is fed
  # one packet per frame) against transfer + sws convert. Everything
  # runs inside the UI tick: a recv over the vsync budget is a dropped
  # screen frame per decoded frame.
  @@dbg_recv_ms : Float64 = 0.0
  @@dbg_recv_max : Float64 = 0.0
  @@dbg_conv_ms : Float64 = 0.0
  @@dbg_pipe_n : Int32 = 0

  # Texture-upload (sg_update_image) total ms since the previous call;
  # resets the counter. The other half of the copy-back tick cost.
  def self.debug_blit_reset : Float64
    s = @@blit_ms
    @@blit_ms = 0.0
    s
  end

  # DEBUG(audio): the audio feed (#feed_audio + #pump_audio — demuxer
  # reads through the fd bridge, AAC decode, ring writes) runs inside
  # the UI tick too. Total ms and tick count since the previous call.
  @@dbg_audio_ms : Float64 = 0.0
  @@dbg_audio_n : Int32 = 0

  def self.debug_audio_reset : {Float64, Int32}
    s = {@@dbg_audio_ms, @@dbg_audio_n}
    @@dbg_audio_ms = 0.0
    @@dbg_audio_n = 0
    s
  end

  # DEBUG(read): video demuxer packet reads (#decode_next_frame's hungry
  # path) — total ms, worst ms, read count since the previous call.
  @@dbg_read_ms : Float64 = 0.0
  @@dbg_read_max : Float64 = 0.0
  @@dbg_read_n : Int32 = 0

  def self.debug_read_reset : {Float64, Float64, Int32}
    s = {@@dbg_read_ms, @@dbg_read_max, @@dbg_read_n}
    @@dbg_read_ms = 0.0
    @@dbg_read_max = 0.0
    @@dbg_read_n = 0
    s
  end

  # DEBUG(send): avcodec_send_packet — total ms, worst ms, count since
  # the previous call. On Android the MediaCodec wrapper's send waits
  # for a free codec input buffer.
  @@dbg_send_ms : Float64 = 0.0
  @@dbg_send_max : Float64 = 0.0
  @@dbg_send_n : Int32 = 0

  def self.debug_send_reset : {Float64, Float64, Int32}
    s = {@@dbg_send_ms, @@dbg_send_max, @@dbg_send_n}
    @@dbg_send_ms = 0.0
    @@dbg_send_max = 0.0
    @@dbg_send_n = 0
    s
  end

  # Shim-side plane upload (sg_update_image of Y/UV) total ms since the
  # previous call — it lands in begin_pass, outside #advance.
  def self.debug_plane_upload_ms : Float64
    LibEguiCr.video_plane_upload_ms
  end

  # Decoder-wait total ms, convert total ms, worst decoder wait ms and
  # the frame count since the previous call; resets the counters.
  def self.debug_pipe_reset : {Float64, Float64, Float64, Int32}
    s = {@@dbg_recv_ms, @@dbg_conv_ms, @@dbg_recv_max, @@dbg_pipe_n}
    @@dbg_recv_ms = 0.0
    @@dbg_recv_max = 0.0
    @@dbg_conv_ms = 0.0
    @@dbg_pipe_n = 0
    s
  end

  def debug_tick : Nil
    @@advance_calls += 1
    return unless ENV["EGUI_VIDEO_DEBUG"]?
    if now_sec - @@debug_last >= 1.0
      @@debug_last = now_sec
      r, g, b, a = {@rgba[0]?, @rgba[1]?, @rgba[2]?, @rgba[3]?}
      ar = avg_channel(0); ag = avg_channel(1); ab = avg_channel(2)
      upd_ms, upd_n = VideoApp.take_update_stats
      astat = if (ring = @ring)
                "clock=%.2f buf=%d/%d backlog=%d wr=%d drop=%d pad=%d" % {
                  audio_clock, ring.buffered_frames, ring.ring_frames,
                  @a_frames.size, @@a_written, @@a_dropped, @@a_padded}
              else
                "no-audio(#{@audio_note || "none"})"
              end
      fd_n = begin
        list = Dir.children("/proc/self/fd").map(&.to_i).sort
        "#{list.size}(max #{list.last})"
      rescue
        "-1"
      end
      last_dup = LibEguiCr.video_last_fd
      dup_open = last_dup >= 0 &&
                 File.symlink?("/proc/self/fd/#{last_dup}") ? 1 : 0
      hwstat = if @hw_transfer
                 size = @lad[@li]? || 0
                 zc = @zc ? "zc " : @mtl_zc ? "mtl-zc " : @nv12 ? "nv12 " : ""
                 locked = @adapt_locked ? "=" : "~"
                 pool = if @zc
                         pm = @zc_pool_match
                         " pool=#{pm.nil? ? "?" : pm ? "ours" : "THEIRS"}" \
                         " exp=#{@zc_exports.size}"
                       else
                         ""
                       end
                 " hw=#{locked}#{size}/#{width}x#{height}" \
                 "#{zc}#{pool}#{@pipe_ms > 0 ? " pipe=#{@pipe_ms.round(1)}/#{@budget_ms.round(1)}ms" : ""}" \
                 " sync=#{@@zc_sync_n > 0 ? (@@zc_sync_ms / @@zc_sync_n).round(1) : 0}ms/#{@@zc_sync_n} fds=#{fd_n}"
               else
                 ""
               end
      STDERR.printf("video: %-7s pts=%6.2f frames=%-5d fps=%.1f px0=%d,%d,%d,%d avg=%d,%d,%d adv=%d dec=%d blit=%.0fms upd=%.0fms/%d%s a[%s]\n",
        @state.to_s.downcase, @display_pts, @frame_count, @decode_fps,
        r || -1, g || -1, b || -1, a || -1, ar, ag, ab,
        @@advance_calls, @@decode_calls, @@blit_ms, upd_ms, upd_n, hwstat, astat)
      @@advance_calls = 0
      @@decode_calls = 0
      @@blit_ms = 0.0
      @@a_written = 0
      @@a_dropped = 0
      @@a_padded = 0
    end
  end

  # Average of one RGBA channel over a 1/64 pixel subsample.
  private def avg_channel(idx : Int32) : Int32
    return 0 if @rgba.empty?
    step = 64 * 4
    sum = 0
    n = 0
    i = idx
    while i < @rgba.size
      sum += @rgba[i]
      n += 1
      i += step
    end
    n > 0 ? sum // n : 0
  end

  # Seek to a position in seconds: jump to the previous keyframe, then
  # decode forward to the target (video and audio — the demuxer serves
  # both, packets route by stream). Returns false on failure.
  def seek(target : Float64) : Bool
    fmt = @fmt
    return false unless fmt
    target = target.clamp(0.0, duration > 0 ? duration : target)
    ts = ((target + @start_off) * 1_000_000).to_i64
    # the demuxer is the reader's and the codec the decoder's: park both
    # (join ≤ one read / one decode), seek + flush on our side, restart
    # them on the new position before the decode-forward loop — that
    # loop pops with wait=true and needs both alive
    {% if flag?(:android) %}
      dec_stop_and_join
    {% end %}
    ra_stop_and_join
    code = LibFF.avformat_seek_file(fmt, -1,
      Int64::MIN, ts, Int64::MAX, LibFF::AVSEEK_FLAG_BACKWARD)
    if code < 0
      @error = "seek failed: #{FF.error_string(code)}"
      ra_start
      {% if flag?(:android) %}
        dec_start
      {% end %}
      return false
    end
    if (cctx = @codec_ctx)
      LibFF.avcodec_flush_buffers(cctx)
    end
    hw_graph_reset # the decoder restarts on a fresh hw frame pool
    @video_eof = false
    ra_start
    {% if flag?(:android) %}
      dec_start
    {% end %}
    seek_audio(target)
    # decode up to the target (or the nearest earlier frame)
    guard = 600
    while guard > 0
      break unless decode_next_frame
      break if @shown_pts + @frame_dur * 0.5 >= target
      guard -= 1
    end
    while (f = @a_frames.first?) && f.pts + f.dur(@audio_rate) <= target - AUDIO_EPS
      @a_frames.shift
      @@a_dropped += f.frames if ENV["EGUI_VIDEO_DEBUG"]?
    end
    blit
    # anchor both clocks at the new position (the audio anchor only
    # matters when the device is running — play() re-anchors otherwise)
    if playing?
      @clock_origin = now_sec - @shown_pts
      if (ring = @ring)
        @a_base_pts = @shown_pts
        @a_base_consumed = ring.consumed_frames
        reset_audio_clock_anchor
      end
    end
    true
  end

  # Re-position the audio context to `target`: seek its demuxer, flush
  # its decoder, drop the backlog and ring, decode forward to the target
  # (feed_audio's LEAD window reads past it; chunks before the target are
  # dropped by the caller). Failure keeps the old position — audio then
  # resyncs at the next underrun-drop.
  private def seek_audio(target : Float64) : Nil
    afmt = @a_fmt
    return unless afmt && @a_codec_ctx
    ts = ((target + @a_start_off) * 1_000_000).to_i64
    code = LibFF.avformat_seek_file(afmt, -1,
      Int64::MIN, ts, Int64::MAX, LibFF::AVSEEK_FLAG_BACKWARD)
    return if code < 0
    LibFF.avcodec_flush_buffers(@a_codec_ctx.not_nil!)
    @a_eof = false
    @a_next_pts = Float64::NAN
    @a_frames.clear
    @ring.try(&.clear)
    feed_audio(target)
  end

  # --- hardware decode (VAAPI copy-back, the mpv `--hwdec=vaapi-copy`
  # model): the fixed-function decoder offloads H264/HEVC (a 6K camera
  # file decodes at ~4× realtime where software crawls at 0.5×); the
  # decoded surface is copied back to a CPU frame (NV12) and sws_scale
  # converts it as before. Everything degrades to software when VAAPI
  # is missing (no render node / headless / EGUI_VIDEO_HW=0).

  # AVBufferRef* of the VAAPI device (nil = software decode)
  @hw_device : UInt8*? = nil
  # Android MediaCodec wrapper decoder engaged (byte-buffer copy-back:
  # frames arrive as software NV12 — the sws ladder guards the convert)
  @mc : Bool = false
  # transfer target for copy-back frames (freed in #close)
  @sw_frame : LibFF::AVFrame*? = nil
  # Batch convert: when several frames fall due inside ONE UI tick (a
  # 90 fps clip on a 60 Hz loop: 1-2 extra frames per tick), only the
  # newest can be shown — #blit uploads once per tick. The decoder must
  # still decode every frame (reference chain), but the sws convert of
  # the stale ones is pure waste (phone: 5-6 ms each, inside the tick).
  # While @batch_hold is set each received frame is ref'd here instead
  # of being converted; #flush_hold converts the survivor once the
  # decode loop ends.
  @hold_frame : LibFF::AVFrame*? = nil
  @hold_pending : Bool = false
  @batch_hold : Bool = false
  # GPU scale pipeline (scale_vaapi → hwdownload): decoding stays at
  # native res on the fixed-function unit, the frame DOWNSCALES on the
  # GPU too, and only the small NV12 copy crosses back to the CPU — a
  # full-res 6K download crawls (~0.2× realtime), a 1080p one is free.
  @hw_transfer : Bool = false
  @filter_graph : Void*? = nil
  @buffersrc : Void*? = nil
  @buffersink : Void*? = nil

  # --- adaptive output scale ----------------------------------------------
  # Budget: the hw pipeline (VPP scale + hwdownload + sws) must sustain
  # the video's native fps ×1.5, measured per decoded frame (EMA over a
  # 6-frame window per candidate). Binary search over the ladder of
  # long-side sizes — index 0 is NATIVE (no scaling): small files never
  # scale at all. After the search locks, runtime drift (compositor
  # load, thermal) steps DOWN one size at a time — quality degrades,
  # playback never stalls. EGUI_VIDEO_HW_SCALE=<n> pins a size and
  # disables adaptation.
  @lad : Array(Int32) = [] of Int32
  @li : Int32 = 0
  @search_lo : Int32 = 0
  @search_hi : Int32 = 0
  @graph_target : {Int32, Int32}? = nil
  @adapt_on : Bool = false
  @adapt_locked : Bool = false
  @budget_ms : Float64 = 0.0
  @pipe_ms : Float64 = 0.0
  # This tick's copy-back pipeline cost: the sws convert(s) plus the
  # texture upload (#blit). Both run inside the UI tick, so the ladder
  # must size against their SUM — a convert that fits the budget alone
  # still blows the frame when the upload of its RGBA buffer lands on
  # top (phone: 1080x2400 → conv 20 + upload ~12 ms per tick).
  @tick_conv_ms : Float64 = 0.0
  @tick_blit_ms : Float64 = 0.0
  @probe_n : Int32 = 0
  @skip_sample : Bool = false

  # get_format callback: pick the hw pix fmt (VAAPI on Linux,
  # VideoToolbox on macOS) when the decoder offers it, else the first
  # software format (a decoder without an hw config simply never offers
  # it). Class-level: a C callback cannot capture, and the pix fmt value
  # is runtime (av_get_pix_fmt).
  @@hw_pix_fmt : Int32 = -1
  # VideoToolbox copy-back formats (setup_hw on darwin): NV12 (8-bit)
  # and P010LE (10-bit) — everything else falls back to sws.
  @@nv12_fmt : Int32 = -1
  @@p010_fmt : Int32 = -1
  # VideoToolbox-decodable decoder output formats (the 4:2:0 family,
  # full + jpeg range; see the sw_hint gate in setup_hw)
  @@yuv420_fmt : Int32 = -1
  @@yuvj420_fmt : Int32 = -1
  @@yuv420p10_fmt : Int32 = -1
  # OUR fixed pool, re-attached BY this callback: ffmpeg 7.1's
  # ff_get_format starts every iteration with ff_hwaccel_uninit, which
  # unconditionally unrefs avctx->hw_frames_ctx — a pool attached before
  # open2 is stripped BEFORE the hwaccel init asks for it, and vaapi
  # falls back to its own DYNAMIC pool (a fresh VA surface per frame).
  # The callback runs between the uninit and hwaccel_init — the only
  # window where the re-attach sticks.
  @@hw_pool_ref : Pointer(UInt8)? = nil

  HW_GET_FORMAT = ->(ctx : LibFF::AVCodecContext*, fmts : Int32*) : Int32 do
    i = 0
    while (f = fmts[i]) != -1 # AV_PIX_FMT_NONE-terminated list
      if f == @@hw_pix_fmt
        if (ref = @@hw_pool_ref) && ctx.value.hw_frames_ctx.null?
          ctx.value.hw_frames_ctx = LibFF.av_buffer_ref(ref)
        end
        return f
      end
      i += 1
    end
    fmts[0]
  end

  # Attach the hw device + get_format to a fresh codec context.
  # True = attached (hw transfer engages), false = software.
  # sw_hint is the container's codecpar pix_fmt (or -1 when it gave
  # none): macOS: VideoToolbox decodes h264/hevc 4:2:0 ONLY — a High
  # 4:2:2 file (yuv422p10le out of Panasonic/Canon cameras) otherwise
  # engages the hwaccel and fails on EVERY picture ("hardware
  # accelerator failed to decode picture" until send_packet errors and
  # the open dies); a non-4:2:0 hint keeps the whole open software.
  # macOS: VideoToolbox (no device path — the session is implicit; the
  # hw pix fmt comes from the decoder's hw config — ffmpeg's pix-fmt
  # name table has no "videotoolbox" entry on this build).
  # Android needs NONE of this: the *_mediacodec wrapper decoder (picked
  # in #open) runs MediaCodec in byte-buffer copy-back mode without an
  # output surface — frames arrive as ordinary software NV12 and flow
  # through the regular sws conversion.
  # Linux: VAAPI through the DRM render node.
  # Windows: D3D11VA on the shim's shared D3D11 device (egui_cr_dx_device
  # — the ONE device GL samples through WGL_NV_DX_interop2; no
  # cross-device sharing, no keyed mutexes, see backend/video_pool.c).
  {% if flag?(:android) %}
    # The ffmpeg *_mediacodec wrapper decoder for an AVCodecID (hw
    # MediaCodec decode), or nil when the codec has no wrapper / the
    # build left it out.
    private def mediacodec_decoder_for(codec_id : Int32) : Void*?
      name = case FF.codec_name(codec_id)
             when "h264"       then "h264_mediacodec"
             when "hevc"       then "hevc_mediacodec"
             when "mpeg4"      then "mpeg4_mediacodec"
             when "mpeg2video" then "mpeg2_mediacodec"
             when "vp8"        then "vp8_mediacodec"
             when "vp9"        then "vp9_mediacodec"
             end
      return nil unless name
      dec = LibFF.avcodec_find_decoder_by_name(name.to_unsafe)
      dec.null? ? nil : dec
    end
  {% end %}

  private def setup_hw(cctx : LibFF::AVCodecContext*, codec : Void*,
                       sw_hint : Int32) : Bool
    return false if ENV["EGUI_VIDEO_HW"]? == "0"
    if {{ flag?(:darwin) }}
      hwfmt = -1
      i = 0
      while !(conf = LibFF.avcodec_get_hw_config(codec, i)).null?
        if conf.value.device_type == LibFF::AV_HWDEVICE_TYPE_VIDEOTOOLBOX
          hwfmt = conf.value.pix_fmt
          break
        end
        i += 1
      end
      return false if hwfmt < 0
      @@hw_pix_fmt = hwfmt
      # sw formats av_hwframe_transfer_data lands for VT frames
      @@nv12_fmt = LibFF.av_get_pix_fmt("nv12".to_unsafe)
      @@p010_fmt = LibFF.av_get_pix_fmt("p010le".to_unsafe)
      @@yuv420_fmt = LibFF.av_get_pix_fmt("yuv420p".to_unsafe)
      @@yuvj420_fmt = LibFF.av_get_pix_fmt("yuvj420p".to_unsafe)
      @@yuv420p10_fmt = LibFF.av_get_pix_fmt("yuv420p10le".to_unsafe)
      # VT gate: only the 4:2:0 family is hw-decodable. Unknown hint
      # (-1: mkv & co) still tries hw — the get_format list is the
      # decoder's to offer, hw failure there is the old behavior.
      if sw_hint >= 0 && sw_hint != @@yuv420_fmt && sw_hint != @@yuvj420_fmt &&
         sw_hint != @@nv12_fmt && sw_hint != @@yuv420p10_fmt && sw_hint != @@p010_fmt
        STDERR.puts("video: sw decode (VT can't decode pix fmt #{sw_hint})") \
          if ENV["EGUI_VIDEO_DEBUG"]?
        return false
      end
      dev = Pointer(UInt8).null
      code = LibFF.av_hwdevice_ctx_create(pointerof(dev),
        LibFF::AV_HWDEVICE_TYPE_VIDEOTOOLBOX, Pointer(UInt8).null, nil, 0)
      return false if code < 0 || dev.null?
      @hw_device = dev
      @hw_transfer = true
      cctx.value.hw_device_ctx = dev
      cctx.value.get_format = HW_GET_FORMAT
      STDERR.puts("video: hw decode via videotoolbox (pix fmt #{hwfmt})") if ENV["EGUI_VIDEO_DEBUG"]?
      return true
    end
    if {{ flag?(:windows) }}
      hwfmt = LibFF.av_get_pix_fmt("d3d11".to_unsafe)
      return false if hwfmt < 0
      # the interop device ref (AVBufferRef*, caller owns): 0 = no
      # interop / no D3D11 — the copy-back stays software
      dev = LibVideoPool.dx_device_create
      return false if dev.null?
      @@hw_pix_fmt = hwfmt
      @hw_device = dev
      @hw_transfer = true
      cctx.value.hw_device_ctx = dev
      cctx.value.get_format = HW_GET_FORMAT
      STDERR.puts("video: hw decode via D3D11VA (shared interop device)") if ENV["EGUI_VIDEO_DEBUG"]?
      return true
    end
    dev_path = ENV["EGUI_VIDEO_HW_DEVICE"]? || "/dev/dri/renderD128"
    return false unless File.exists?(dev_path)
    hwfmt = LibFF.av_get_pix_fmt("vaapi".to_unsafe)
    return false if hwfmt < 0
    dev = Pointer(UInt8).null
    code = LibFF.av_hwdevice_ctx_create(pointerof(dev),
      LibFF::AV_HWDEVICE_TYPE_VAAPI, dev_path.to_unsafe, nil, 0)
    return false if code < 0 || dev.null?
    @@hw_pix_fmt = hwfmt
    @hw_device = dev
    @hw_transfer = true
    cctx.value.hw_device_ctx = dev
    cctx.value.get_format = HW_GET_FORMAT
    STDERR.puts("video: hw decode via VAAPI") if ENV["EGUI_VIDEO_DEBUG"]?
    true
  end

  # Ask the decoder itself what hw frames it needs: a throwaway
  # demuxer+decoder on the same path (sharing our VA device) decodes
  # ONE frame and we read ITS hw_frames_ctx. codecpar carries no bit
  # depth (a 10-bit HEVC in MOV probes as format=-1) — a wrong
  # sw_format guess makes ffmpeg silently discard our fixed pool and
  # run its own DYNAMIC one (fresh VA surface per frame: the
  # export/import churn that killed big files). {sw_format, w, h}?
  private def probe_hw_params(path : String, codec : Void*) : {Int32, Int32, Int32}?
    pf = Pointer(LibFF::AVFormatContext).null
    return nil if LibFF.avformat_open_input(pointerof(pf),
        path.to_unsafe, nil, nil) < 0 || pf.null?
    pidx = LibFF.av_find_best_stream(pf, LibFF::AVMEDIA_TYPE_VIDEO,
        -1, -1, nil, 0)
    result = nil
    if pidx >= 0 && !(pst = pf.value.streams[pidx]).null? &&
       !(ppar = pst.value.codecpar).null?
      pcctx = LibFF.avcodec_alloc_context3(codec)
      if pcctx && LibFF.avcodec_parameters_to_context(pcctx, ppar) >= 0
        pcctx.value.hw_device_ctx = LibFF.av_buffer_ref(@hw_device.not_nil!)
        pcctx.value.get_format = HW_GET_FORMAT
        if LibFF.avcodec_open2(pcctx, codec, nil) >= 0
          ppkt = LibFF.av_packet_alloc
          pfrm = LibFF.av_frame_alloc
          while ppkt && pfrm
            code = LibFF.av_read_frame(pf, ppkt)
            break if code < 0 # EOF included — nothing decodable
            if ppkt.value.stream_index == pidx
              LibFF.avcodec_send_packet(pcctx, ppkt)
              LibFF.av_packet_unref(ppkt)
              loop do
                code = LibFF.avcodec_receive_frame(pcctx, pfrm)
                break if code == LibFF::AVERROR_EAGAIN || code < 0
                if pfrm.value.format == @@hw_pix_fmt &&
                   !(hwctx = LibVideoPool.frame_hwctx(pfrm)).null? &&
                   (fctx = LibVideoPool.ref_data(hwctx))
                  fc = fctx.as(LibFF::AVHWFramesContext*)
                  if fc.value.sw_format > 0 && fc.value.width > 0
                    result = {fc.value.sw_format, fc.value.width,
                              fc.value.height}
                  end
                end
                LibFF.av_frame_unref(pfrm)
                break if result
              end
              break if result
            else
              LibFF.av_packet_unref(ppkt)
            end
          end
          LibFF.av_packet_free(pointerof(ppkt)) if ppkt
          LibFF.av_frame_free(pointerof(pfrm)) if pfrm
        end
        LibFF.avcodec_free_context(pointerof(pcctx))
      end
    end
    pf2 = pf
    LibFF.avformat_close_input(pointerof(pf2))
    if result && ENV["EGUI_VIDEO_DEBUG"]?
      STDERR.puts("video: zc pool probed sw=#{result[0]} #{result[1]}x#{result[2]}")
    end
    result
  end

  # Drop the hw attachment (open2-with-hw failed fallback, close).
  private def detach_hw(cctx : LibFF::AVCodecContext*) : Nil
    @hw_transfer = false
    cctx.value.hw_device_ctx = Pointer(UInt8).null
    if (dev = @hw_device)
      dev_ptr = dev
      LibFF.av_buffer_unref(pointerof(dev_ptr))
      @hw_device = nil
    end
  end

  # Build the scale_vaapi graph around the FIRST decoded hw frame (its
  # hw_frames_ctx is what scale_vaapi needs). True = graph is live.
  # Only DOWNSCALING engages: small frames transfer full-res directly.
  private def hw_graph_ensure(first : LibFF::AVFrame*) : Bool
    return true if @buffersrc
    src_w = first.value.width
    src_h = first.value.height
    # Adaptive output scale: candidate long-side sizes, largest first
    # (index 0 = native — no scaling at all). The first hw frame seeds
    # the ladder; EGUI_VIDEO_HW_SCALE pins one size and disables
    # adaptation.
    native = {src_w, src_h}.max
    if @lad.empty?
      if @zc
        # Zero-copy pays no CPU tax — quality stays. One fixed slot
        # (native capped at 2560 keeps VPP cost sane on 6K+ sources);
        # no probing, no drift: the adaptation ladder exists to protect
        # the copy-back pipeline, not the GPU one.
        @lad = [{native, 2560}.min]
        @adapt_on = false
        @adapt_locked = true
      else
        seed_ladder(native)
      end
    end
    scale = @lad[@li]? || native
    return false if scale >= native && !@zc
    if src_w >= src_h
      tw = scale
      th = {src_h * scale // src_w, 2}.max & ~1
    else
      th = scale
      tw = {src_w * scale // src_h, 2}.max & ~1
    end
    return true if @graph_target == {tw, th} && @buffersrc
    hw_graph_reset
    @graph_target = {tw, th}

    graph = LibFF.avfilter_graph_alloc
    src = LibFF.avfilter_graph_alloc_filter(graph,
      LibFF.avfilter_get_by_name("buffer"), "src")
    sink = LibFF.avfilter_graph_alloc_filter(graph,
      LibFF.avfilter_get_by_name("buffersink"), "sink")
    if graph.null? || src.null? || sink.null?
      STDERR.puts("video: hw graph: alloc failed graph=#{graph.null?} src=#{src.null?} sink=#{sink.null?}") if ENV["EGUI_VIDEO_DEBUG"]?
      LibFF.avfilter_graph_free(pointerof(graph)) unless graph.null?
      return false
    end
    par = LibFF.av_buffersrc_parameters_alloc
    par.value.format = first.value.format
    par.value.width = src_w
    par.value.height = src_h
    par.value.time_base = @time_base
    par.value.hw_frames_ctx = LibVideoPool.frame_hwctx(first)
    LibFF.av_buffersrc_parameters_set(src, par)
    LibFF.av_free(par)
    # init with NULL args: the parameters above ARE the config
    if LibFF.avfilter_init_str(src, nil_wire) < 0 ||
       LibFF.avfilter_init_str(sink, nil_wire) < 0
      STDERR.puts("video: hw graph: init_str failed") if ENV["EGUI_VIDEO_DEBUG"]?
      LibFF.avfilter_graph_free(pointerof(graph))
      return false
    end

    outputs = LibFF.avfilter_inout_alloc
    inputs = LibFF.avfilter_inout_alloc
    outputs.value.name = LibFF.av_strdup("in")
    outputs.value.filter_ctx = src
    inputs.value.name = LibFF.av_strdup("out")
    inputs.value.filter_ctx = sink
    chain = @zc ? "scale_vaapi=#{tw}:#{th},format=vaapi" # anchor the sink (hw frames stay on the GPU)
                # NO format=nv12: 10-bit full-range quantized on a
                # LIMITED ladder comes out washed (twinshot mean 93 vs
                # 0.7 through P010 + sws).
                : "scale_vaapi=#{tw}:#{th},hwdownload,format=p010le"
    code = LibFF.avfilter_graph_parse_ptr(graph, chain,
      pointerof(inputs), pointerof(outputs), nil)
    LibFF.avfilter_inout_free(pointerof(inputs))
    LibFF.avfilter_inout_free(pointerof(outputs))
    if code < 0
      STDERR.puts("video: hw graph: parse failed: #{FF.error_string(code)}") if ENV["EGUI_VIDEO_DEBUG"]?
      LibFF.avfilter_graph_free(pointerof(graph))
      return false
    end
    code = LibFF.avfilter_graph_config(graph, nil)
    if code < 0
      STDERR.puts("video: hw graph: config failed: #{FF.error_string(code)}") if ENV["EGUI_VIDEO_DEBUG"]?
      LibFF.avfilter_graph_free(pointerof(graph))
      return false
    end
    @filter_graph = graph
    @buffersrc = src
    @buffersink = sink
    STDERR.puts("video: hw scale_vaapi #{src_w}x#{src_h}→#{tw}x#{th}") if ENV["EGUI_VIDEO_DEBUG"]?
    true
  end

  private def nil_wire : UInt8*
    Pointer(UInt8).null
  end

  # Seed the copy-back adaptation ladder (native first, then the fixed
  # long-side steps down; budget = frame time / 1.5 — decode+convert of
  # one frame must fit it). Shared by the VAAPI graph path (#hw_graph_
  # ensure) and the sws copy-back path (#convert_frame — platforms
  # without a GPU scale filter: Android MediaCodec byte-buffer
  # copy-back). EGUI_VIDEO_HW_SCALE pins one size and disables
  # adaptation.
  private def seed_ladder(native : Int32) : Nil
    @lad = [native, 3840, 2560, 1920, 1600, 1280, 1024, 854, 640]
      .select { |s| s < native }.uniq.sort.reverse.unshift(native)
    # The transfer + convert runs INSIDE the UI tick (#decode_next_frame
    # → sws → #blit), so its cost must fit the display cadence — not the
    # video's own frame interval. frame_dur/1.5 alone gives a 25 fps
    # clip a 26 ms "budget", and a 20 ms convert passes it while blowing
    # every UI frame it lands on (phone: 1080x2400 HEVC, conv 16-21 ms
    # → 23-40 real fps, ladder locked at native). The cadence floor is
    # 60 fps — a 120 Hz panel is served every other vsync by this CPU
    # pipeline anyway (half ITS period would downscale 1080p60 for
    # nothing). Reserve the rest of the frame (update + paint + GPU ≈
    # 5-6 ms on a phone) by halving the 60 fps period; keep the frame-
    # interval bound too.
    vsync_ms = begin
      {1000.0 / Egui::Driver::Sokol.refresh_rate, 16.67}.max
    rescue
      16.7
    end
    @budget_ms = Math.min(1000.0 * @frame_dur / 1.5, vsync_ms * 0.5)
    @search_lo = 0
    @search_hi = @lad.size - 1
    @li = 0
    @adapt_on = true
    if (pin = ENV["EGUI_VIDEO_HW_SCALE"]?)
      pin_i = pin.to_i? || 1920
      best = @lad.index { |s| s <= pin_i } || @lad.size - 1
      @li = best
      @adapt_on = false
      @adapt_locked = true
    end
  end

  # Long-side ladder size → target (w, h) for a source frame: 0 scale or
  # scale ≥ native means passthrough. Even dims (chroma subsampling).
  private def ladder_target(fw : Int32, fh : Int32) : {Int32, Int32}
    native = {fw, fh}.max
    scale = @lad[@li]? || native
    return {fw, fh} if scale >= native
    if fw >= fh
      tw = scale
      th = {fh * scale // fw, 2}.max & ~1
    else
      th = scale
      tw = {fw * scale // fh, 2}.max & ~1
    end
    {tw, th}
  end

  # One decoded hw frame's pipeline cost feeds the adaptation. Windows
  # of 6 frames per candidate; binary search between @search_lo/hi
  # finds the LARGEST size whose EMA fits @budget_ms.
  private def adapt_tick(ms : Float64) : Nil
    return unless @adapt_on
    # first sample after a (re)build carries the graph-config cost —
    # it says nothing about steady-state pipeline speed
    if @skip_sample
      @skip_sample = false
      return
    end
    @pipe_ms = @pipe_ms.zero? ? ms : 0.7 * @pipe_ms + 0.3 * ms
    @probe_n += 1
    # window: 6 frames, or an instant fail when a candidate blows 3×
    # the budget (native 6K transfer is ~150 ms/frame)
    blown = !@adapt_locked && @pipe_ms > @budget_ms * 3.0
    return if @probe_n < 6 && !blown
    @probe_n = 0
    pass = !blown && @pipe_ms <= @budget_ms
    if @adapt_locked
      # runtime drift — only ever DOWN (quality degrades, never stalls)
      if !pass && @li < @lad.size - 1
        old = @pipe_ms
        @li += 1
        hw_graph_reset
        @pipe_ms = 0.0
        STDERR.puts("video: hw scale → #{@lad[@li]} " \
                    "(drift #{old.round(1)}ms > budget #{@budget_ms.round(1)}ms)") if ENV["EGUI_VIDEO_DEBUG"]?
      end
      return
    end
    if pass
      @search_hi = @li
    else
      @search_lo = @li + 1
    end
    if @search_lo >= @search_hi
      idx = {@search_hi, @lad.size - 1}.min
      @adapt_locked = true
      @li = idx
      @pipe_ms = 0.0
      @probe_n = 0
      STDERR.puts("video: hw scale locked at #{@lad[idx]} " \
                  "(budget #{@budget_ms.round(1)}ms)") if ENV["EGUI_VIDEO_DEBUG"]?
    else
      @li = (@search_lo + @search_hi) // 2
      hw_graph_reset
      @pipe_ms = 0.0
      STDERR.puts("video: hw scale probing #{@lad[@li]}") if ENV["EGUI_VIDEO_DEBUG"]?
    end
  end

  # Drop the scale graph (seek flush / adaptation step / close): the
  # decoder restarts on a fresh hw frame pool, the graph must be rebuilt
  # from the next one — at the CURRENT ladder size (@graph_target
  # cleared so hw_graph_ensure rebuilds).
  private def hw_graph_reset : Nil
    @graph_target = nil
    @probe_n = 0
    @skip_sample = true
    if (g = @filter_graph)
      gp = g
      LibFF.avfilter_graph_free(pointerof(gp))
      @filter_graph = nil
      @buffersrc = nil
      @buffersink = nil
    end
  end

  # VAAPI copy-back: push the hw surface through the scale graph and
  # take the downscaled NV12 frame back to the CPU. Without the graph
  # (small frames / graph failure) a full-res transfer runs instead.
  # Software decode passes the frame through untouched. Nil on failure.
  # --- zero-copy path (Vulkan backend) ----------------------------------
  # hw decode → scale_vaapi (GPU) → av_hwframe_map → dmabuf descriptor →
  # egui_cr_video_frame: the render thread imports the planes as VkImages
  # and draws through the video pipeline. No pixels cross to the CPU —
  # the copy-back pipeline stays as the fallback (GL backends, import
  # failures).
  @zc : Bool = false
  # Windows sub-flavor of @zc (D3D11VA + VideoProcessor on the shared
  # device, GL samples the ring via WGL_NV_DX_interop2): routes the
  # frame path to #dx_frame and the teardown to dx_pipeline_free
  @dx : Bool = false
  @nv12 : Bool = false          # macOS fast path (VideoToolbox + GPU YUV)
  @mtl_zc : Bool = false        # macOS Metal: CVPixelBuffer zero-copy wrap
  @video_id : UInt32 = 0_u32
  getter video_texture_id : UInt64 = 0_u64
  @zc_frames : UInt8*? = nil      # OUR fixed VA surface pool
  @zc_holds : Array(LibFF::AVFrame*)? # display hold ring (see #zc_hold_frame)
  # export-once-per-surface (the gstvaallocator model): the fixed pool
  # cycles ~20 surfaces, so ~20 exports TOTAL instead of one per frame —
  # the per-frame map leaked one dmabuf fd per frame inside ffmpeg 7.1's
  # VA→DRM export, and the R-side dup of a per-frame fd leaked another
  # from OUR side (both died with this cache).
  # Key: the AVFrame's pool-buffer identity (buf[0] pointer value). The
  # cached fd stays valid while WE hold it; the surface returns to the
  # decode pool, and when the pool recycles it the SAME dmabuf carries
  # the new frame (the R-side VkImage reads fresh content by inode
  # identity). The per-frame decode-write barrier is an explicit
  # vaSyncSurface now — the map ran it only as a side effect.
  @zc_exports = {} of UInt64 => ZcExport
  # per-frame check: does the decoded frame come from OUR fixed pool?
  @zc_pool_match : Bool? = nil
  # latch: once an import pipeline died in this process, never retry zc
  # (prevents reopen loops on drivers without dmabuf import)
  @@zc_dead = false
  # same latch for the macOS plane-upload path (a failed plane-image
  # creation stays failed for the process lifetime)
  @@nv12_dead = false
  # same latch for the macOS Metal zero-copy wrap (CVMetalTextureCache
  # failure stays failed — downgrade ladder: mtl-zc → nv12 upload → sws)
  @@mtl_dead = false
  @@dbg_n : Int32 = 0
  @@zc_sync_ms : Float64 = 0.0 # vaSyncSurface time (diagnostics)
  @@zc_sync_n : Int32 = 0

  AV_HWDEVICE_TYPE_DRM = 8

  # CPU-side colorimetry (bt709/601 × full/limited): rows of the YUV→RGB
  # matrix (the limited ladders carry their 255/219 scale in the rows;
  # `range` carries the offsets only — the shader does raw*scale+bias).
  private def compute_colorimetry(cctx : LibFF::AVCodecContext*, tenbit : Bool) : Nil
    full = LibVideoPool.cctx_color_range(cctx) == 2
    bt709 = LibVideoPool.cctx_colorspace(cctx) != 5 # 5 = bt470bg (601); 0/unspec → 709 (HD default)
    rows = if bt709 && full
            {1.0, 0.0, 1.5748, 1.0, -0.1873, -0.4681, 1.0, 1.8556, 0.0}
          elsif bt709
            {1.1644, 0.0, 1.7927, 1.1644, -0.2132, -0.5329, 1.1644, 2.1124, 0.0}
          elsif full
            {1.0, 0.0, 1.402, 1.0, -0.3441, -0.7141, 1.0, 1.772, 0.0}
          else
            {1.1644, 0.0, 1.596, 1.1644, -0.3918, -0.813, 1.1644, 2.0172, 0.0}
          end
    # normalized-sample offsets: 10-bit planes normalize v10/1023,
    # 8-bit v/255. Chroma is ALWAYS bipolar around its mid (512/1023,
    # 128/255) — full vs limited only moves the LUMA ladder (64..940 /
    # 0..1023); forgetting the chroma center stains everything magenta.
    y_off = full ? 0.0 : (tenbit ? 64.0 / 1023.0 : 16.0 / 255.0)
    c_off = tenbit ? 512.0 / 1023.0 : 128.0 / 255.0
    # std140 mat3: 3 columns × vec4 slots (float c*4+r), zero-padded —
    # the shader reads a 12-float block, not 9 packed
    @zc_cmat = StaticArray(Float32, 12).new(0.0f32)
    3.times do |r|
      3.times do |c|
        @zc_cmat.not_nil![c * 4 + r] = rows[r * 3 + c].to_f32
      end
    end
    @zc_range = StaticArray(Float32, 4).new(0.0f32)
    @zc_range.not_nil![0] = 1.0f32
    @zc_range.not_nil![1] = y_off.to_f32 * -1.0f32
    @zc_range.not_nil![2] = 1.0f32
    @zc_range.not_nil![3] = c_off.to_f32 * -1.0f32
  end

  @zc_cmat : StaticArray(Float32, 12)?
  @zc_range : StaticArray(Float32, 4)?

  # Display-hold backpressure (the gstva sink model): keep the last
  # ZC_HOLD_DEPTH frames' pool checkouts alive, releasing the oldest as
  # each new frame is queued. Releasing the surface immediately let the
  # decoder overwrite it (a FUTURE frame) while the render thread had
  # not sampled the current import yet — on-screen that read as torn
  # half-frames / a "second video" flickering a few times a second. The
  # render thread can lag the produce thread by a couple of frames (the
  # texop mailbox coalesces to the newest op), so one held frame was not
  # enough; four covers the lag with pool headroom to spare.
  ZC_HOLD_DEPTH = 4
  @zc_holds : Array(LibFF::AVFrame*)?
  @zc_hold_i : Int32 = 0

  private def zc_hold_frame(frame : LibFF::AVFrame*) : Nil
    holds = (@zc_holds ||=
             Array.new(ZC_HOLD_DEPTH) { LibFF.av_frame_alloc })
    slot = holds[@zc_hold_i % ZC_HOLD_DEPTH]
    @zc_hold_i += 1
    LibFF.av_frame_unref(slot)      # release the frame DEPTH frames ago
    LibFF.av_frame_ref(slot, frame) # pin this one
    LibFF.av_frame_unref(frame)
  end

  # One hw frame → dmabuf op. False = failure (caller falls back).
  private def zc_frame(frame : LibFF::AVFrame*) : Bool
    if LibEguiCr.video_failed != 0 && !@zc_reopen
      # import pipeline dead — the graph cannot run over OUR pool
      # (scale_vaapi: invalid VADisplay), so a clean reopen in
      # copy-back mode is the only working fallback
      @zc_reopen = @path
      zc_disable_quiet
      return false
    end

    # pts BEFORE any unref — the frame dies on both paths below
    pts0 = frame.value.pts
    pts0 = LibVideoPool.frame_best_pts(frame) if pts0 == LibFF::NOPTS || pts0 < 0
    if push_suspended?(pts0)
      scan_frame_only(frame, pts0)
      return true
    end
    # the pool slot identity AND the vaSyncSurface argument: the
    # VASurfaceID in data[3] (buf[0] is NOT a stable key — the pool
    # wraps each checkout in a fresh AVBufferRef, probed on ffmpeg 7.1)
    surface = frame.value.data[3].address
    # pool identity: a frame's hw_frames_ctx is a per-checkout
    # AVBufferRef WRAPPER — compare the ->data both refs point at (raw
    # AVHWFramesContext field reads through the ref are garbage)
    frame_ctx = LibVideoPool.ref_data(LibVideoPool.frame_hwctx(frame))
    ours_ctx = LibVideoPool.ref_data(@zc_frames.not_nil!)
    @zc_pool_match = frame_ctx == ours_ctx
    if ENV["EGUI_VIDEO_DEBUG"]? && (@@dbg_n += 1) <= 4
      STDERR.printf("[zc] pool=%s frame_ctx=%x ours=%x | sid=%x exports=%d\n",
        @zc_pool_match ? "OURS" : "THEIRS", frame_ctx.address,
        ours_ctx.address, surface, @zc_exports.size)
    end

    # decode-write barrier FIRST: the decoder's job for THIS surface
    # must finish before the render thread samples the import. The old
    # path got this implicitly from av_hwframe_map; with export-once
    # the map runs too rarely to order anything.
    t_sync = Time.instant
    if LibVideoPool.sync_surface(@hw_device.not_nil!, surface.to_u32) != 0
      @error = "zc: vaSyncSurface failed"
      LibFF.av_frame_unref(frame)
      return false
    end
    @@zc_sync_ms += (Time.instant - t_sync).total_milliseconds
    @@zc_sync_n += 1

    if exp = @zc_exports[surface]?
      # known surface: no map, no export — the cached fd pins the same
      # dmabuf, whose inode the R side already imported. The shim's fd
      # contract is OWNED (its op closes or consumes it), so the cache's
      # long-lived fd never crosses the boundary — each frame hands the
      # shim a fresh dup of it (the gstvaallocator model: the pool keeps
      # its dmabufs forever, consumers take their own references).
      zc_hold_frame(frame)
      fd = LibFF.dup_fd(exp.fd)
      size_i = exp.size
      w = exp.w
      h = exp.h
      pitch_y = exp.pitch_y
      pitch_uv = exp.pitch_uv
      off_y = exp.off_y
      off_uv = exp.off_uv
      modifier = exp.modifier
      fc_y = exp.fc_y
      fc_uv = exp.fc_uv
    else
      # first sight of this pool surface: export ONCE via a direct
      # vaExportSurfaceHandle (backend/video_pool.c) and keep the fd for
      # the surface's whole life. This REPLACES ffmpeg's derived-DRM-ctx
      # + av_hwframe_map path — that one checked out an EXTRA VA surface
      # from our pool per map (the derived ctx's get_buffer pulls its
      # own), bloating the decoder's working set from ~3 to ~25 surfaces
      # and starving the pool (repro: tools/zc_probe.c pin=3 vs pin=1);
      # it also leaked one fd per map inside ffmpeg 7.1.
      xfer = StaticArray(Int64, 12).new(0_i64)
      if LibVideoPool.export_surface(@hw_device.not_nil!, surface.to_u32,
                                     xfer.to_unsafe) != 0
        @error = "zc: export sid #{surface}"
        LibFF.av_frame_unref(frame)
        return false
      end
      zc_hold_frame(frame)

      keep_fd = xfer[0].to_i32     # the cache's fd — lives forever
      fd = LibFF.dup_fd(keep_fd)  # the op's fd — owned by the shim
      size_i = xfer[1].to_i32
      w = xfer[2].to_i32
      h = xfer[3].to_i32
      pitch_y = xfer[4].to_i32
      pitch_uv = xfer[5].to_i32
      off_y = xfer[6].to_i32
      off_uv = xfer[7].to_i32
      modifier = xfer[8].to_u64!
      fc_y = xfer[10].to_u32!
      fc_uv = xfer[11].to_u32!

      @zc_exports[surface] = ZcExport.new(keep_fd, size_i, w, h,
        pitch_y, pitch_uv, off_y, off_uv, modifier, fc_y, fc_uv)
    end

    compute_colorimetry(@codec_ctx.not_nil!,
      tenbit: fc_y == 0x20363152u32) # 'R16 '
    LibEguiCr.video_frame(@video_id, fd, size_i, w, h,
      pitch_y, pitch_uv, off_y, off_uv, modifier,
      fc_y, fc_uv,
      @zc_cmat.not_nil!.to_unsafe, @zc_range.not_nil!.to_unsafe)

    @shown_pts = pts0 != LibFF::NOPTS && pts0 >= 0 ? pts_to_seconds(pts0) : @shown_pts + @frame_dur
    @display_pts = @shown_pts
    @next_pts = @shown_pts + @frame_dur
    update_display_dims(frame)
    @width = w
    @height = h
    @frame_count += 1
    @fps_frames += 1
    if @fps_frames == 1
      @fps_wall = now_sec
    elsif (dt = now_sec - @fps_wall) >= 1.0
      @decode_fps = @fps_frames / dt
      @fps_frames = 0
    end
    true
  end

  # One hw frame → D3D11 VideoProcessor NV12/P010→RGBA, zero-copy
  # (Windows fast path). The C side (backend/video_pool.c) blits into a
  # small shared RGBA ring and fences the GPU queue (the vaSyncSurface
  # twin) before returning; the slot's texture pointer rides the op to
  # the render thread, which samples it as a plain RGB GL texture
  # (WGL_NV_DX_interop2). No avfilter graph: the VP does the ≤2560
  # downscale too. False = failure (the caller latches to copy-back).
  private def dx_frame(frame : LibFF::AVFrame*) : Bool
    if LibEguiCr.video_failed != 0 && !@zc_reopen
      # import pipeline dead — the blit cannot run (device removed,
      # interop lost): a clean reopen in copy-back mode is the only
      # working fallback (same contract as the Linux #zc_frame)
      @zc_reopen = @path
      zc_disable_quiet
      LibFF.av_frame_unref(frame)
      return false
    end

    # pts BEFORE any unref — the frame dies on both paths below
    pts0 = frame.value.pts
    pts0 = LibVideoPool.frame_best_pts(frame) if pts0 == LibFF::NOPTS || pts0 < 0
    if push_suspended?(pts0)
      scan_frame_only(frame, pts0)
      return true
    end
    cctx = @codec_ctx.not_nil!
    bt709 = LibVideoPool.cctx_colorspace(cctx) != 5 # 5 = bt470bg (601); 0/unspec → 709
    full = LibVideoPool.cctx_color_range(cctx) == 2
    # pool identity diagnostics (the same ref->data compare as the
    # Linux zc: a frame's hw_frames_ctx is a per-checkout AVBufferRef
    # WRAPPER — compare the ->data both refs point at)
    frame_ctx = LibVideoPool.ref_data(LibVideoPool.frame_hwctx(frame))
    ours_ctx = LibVideoPool.ref_data(@zc_frames.not_nil!)
    @zc_pool_match = frame_ctx == ours_ctx

    xfer = StaticArray(Int64, 4).new(0_i64)
    if LibVideoPool.dx_frame(@hw_device.not_nil!, frame,
        bt709 ? 1 : 0, full ? 1 : 0, xfer.to_unsafe) != 0
      @error = "zc: dx vpblit failed"
      LibFF.av_frame_unref(frame)
      return false
    end
    LibFF.av_frame_unref(frame) # fence ran inside — surface free to recycle

    tex = Pointer(Void).new(xfer[0].to_u64!)
    w = xfer[1].to_i32
    h = xfer[2].to_i32
    LibEguiCr.video_frame_dx(@video_id, tex, w, h)

    @shown_pts = pts0 != LibFF::NOPTS && pts0 >= 0 ? pts_to_seconds(pts0) : @shown_pts + @frame_dur
    @display_pts = @shown_pts
    @next_pts = @shown_pts + @frame_dur
    @disp_w = w # the VP ring slots are already display-sized (dx_blit
    @disp_h = h # applies crop + SAR on the Windows side)
    @width = w
    @height = h
    @frame_count += 1
    @fps_frames += 1
    if @fps_frames == 1
      @fps_wall = now_sec
    elsif (dt = now_sec - @fps_wall) >= 1.0
      @decode_fps = @fps_frames / dt
      @fps_frames = 0
    end
    true
  end

  # Release zero-copy resources WITHOUT the copy-back ladder surgery —
  # used by the reopen fallback (close/open rebuilds everything).
  private def zc_disable_quiet : Nil
    @zc = false
    @dx = false
    @video_texture_id = 0_u64
    unless @video_id.zero?
      LibEguiCr.video_destroy(@video_id)
      @video_id = 0_u32
    end
    if (holds = @zc_holds)
      holds.each { |h| hp = h; LibFF.av_frame_free(pointerof(hp)) }
      @zc_holds = nil
      @zc_hold_i = 0
    end
    # the export cache pins one fd per pool surface — release them (the
    # R side holds its own refs where it still samples the import)
    @zc_exports.each_value { |e| LibFF.close(e.fd) }
    @zc_exports.clear
    LibVideoPool.dx_pipeline_free if {{ flag?(:windows) }}
  end

  # Drop the zero-copy path mid-play: back to copy-back (GL / import
  # failure). The scale graph rebuilds with hwdownload on the next frame.
  private def zc_disable : Nil
    return unless @zc
    @@zc_dead = true
    zc_disable_quiet
    @video_texture_id = 0_u64
    # Back to copy-back: its CPU cost is resolution-sensitive, so the
    # adaptive ladder wakes up again (staying at the zc fixed size
    # would stall the produce thread — the copy-back pipeline cannot
    # sustain it).
    native = {@width, @height}.max
    @lad = [native, 3840, 2560, 1920, 1600, 1280, 1024, 854, 640]
      .select { |s| s <= native }.uniq.sort.reverse
    @search_lo = 0
    @search_hi = @lad.size - 1
    cur = {(@lad[0] == native ? native : native), @lad[@li]? || native}.min
    @li = @lad.index { |s| s <= (@lad[@li]? || native) } ||
          {@lad.size // 2, @lad.size - 1}.min
    @adapt_on = true
    @adapt_locked = false
    @pipe_ms = 0.0
    @probe_n = 0
    hw_graph_reset
    @sws = nil
  end

  # Drop the macOS fast path mid-play: back to the sws copy-back
  # pipeline (plane upload failed — unsupported format, image creation
  # failure). The latch only sets when the RENDER side reported failure;
  # a plain close (file switch) retries the fast path on the next open.
  private def nv12_disable : Nil
    return unless @nv12
    @@nv12_dead = true if LibEguiCr.video_failed != 0
    @nv12 = false
    @video_texture_id = 0_u64
    unless @video_id.zero?
      LibEguiCr.video_destroy(@video_id)
      @video_id = 0_u32
    end
  end

  # Android MediaCodec copy-back frame → plane upload. The wrapper already
  # moved the pixels: the frame is an ordinary CPU NV12/P010 AVFrame, so
  # unlike #vt_frame there is no av_hwframe_transfer_data — the planes
  # go to the shim as they are (it packs them into the pending slot; the
  # flush uploads R8/RG8 and the shader does YUV→RGB). Returns :ok when
  # a frame was shipped, :skip when it was consumed without a ship
  # (stepping scan / ahead of the clock), :fallback when the output
  # format is not biplanar — the session relatches to sws copy-back.
  private def nv12_cpu_frame(frame : LibFF::AVFrame*, clock : Float64?) : Symbol
    if LibEguiCr.video_failed != 0
      nv12_disable
      return :fallback
    end
    if @@nv12_fmt < 0
      @@nv12_fmt = LibFF.av_get_pix_fmt("nv12".to_unsafe)
      @@p010_fmt = LibFF.av_get_pix_fmt("p010le".to_unsafe)
    end
    fmt = frame.value.format
    unless fmt == @@nv12_fmt || fmt == @@p010_fmt
      nv12_disable
      return :fallback
    end
    pts0 = frame.value.pts
    pts0 = LibVideoPool.frame_best_pts(frame) if pts0 == LibFF::NOPTS || pts0 < 0
    if push_suspended?(pts0)
      scan_frame_only(frame, pts0)
      return :skip
    end
    pts_sec = pts0 != LibFF::NOPTS && pts0 >= 0 ? pts_to_seconds(pts0) : @shown_pts + @frame_dur
    # ahead of the clock (packets read ahead to keep audio fed): pts
    # bookkeeping only — the displayed planes stay untouched, like the
    # sws path's due check
    if clock && pts_sec > clock + @frame_dur * 0.6
      @shown_pts = pts_sec
      @next_pts = @shown_pts + @frame_dur
      @frame_count += 1
      return :skip
    end
    tenbit = fmt == @@p010_fmt
    compute_colorimetry(@codec_ctx.not_nil!, tenbit)
    w = frame.value.width
    h = frame.value.height
    update_display_dims(frame)
    LibEguiCr.video_frame_nv12(@video_id, w, h,
      frame.value.data[0], frame.value.linesize[0],
      frame.value.data[1], frame.value.linesize[1],
      tenbit ? 1 : 0,
      @zc_cmat.not_nil!.to_unsafe, @zc_range.not_nil!.to_unsafe)
    @shown_pts = pts_sec
    @display_pts = @shown_pts
    @next_pts = @shown_pts + @frame_dur
    @width = w
    @height = h
    @frame_count += 1
    @fps_frames += 1
    if @fps_frames == 1
      @fps_wall = now_sec
    elsif (dt = now_sec - @fps_wall) >= 1.0
      @decode_fps = @fps_frames / dt
      @fps_frames = 0
    end
    :ok
  end

  # One hw frame → CPU NV12/P010 → plane upload (macOS fast path).
  # VideoToolbox surfaces live in the decoder's own pool; the transfer
  # IS the decode-write barrier (synchronous GPU→CPU copy — mpv's
  # --hwdec=videotoolbox-copy model). The shim packs the planes and
  # uploads them at the next begin_pass; YUV→RGB happens in the video
  # quad shader. False = failure (caller falls back to sws copy-back).
  private def vt_frame(frame : LibFF::AVFrame*) : Bool
    if LibEguiCr.video_failed != 0
      nv12_disable
      LibFF.av_frame_unref(frame)
      return false
    end
    # pts BEFORE any unref — the frame dies on both paths below
    pts0 = frame.value.pts
    pts0 = LibVideoPool.frame_best_pts(frame) if pts0 == LibFF::NOPTS || pts0 < 0
    if push_suspended?(pts0)
      scan_frame_only(frame, pts0)
      return true
    end
    dst = (@sw_frame ||= LibFF.av_frame_alloc)
    LibFF.av_frame_unref(dst)
    code = LibFF.av_hwframe_transfer_data(dst, frame, 0)
    # av_hwframe_transfer_data moves only pixels — crop/SAR live on the
    # HW frame, read them before it goes back to the decoder's pool
    update_display_dims(frame)
    LibFF.av_frame_unref(frame) # surface back to the decoder's pool
    if code < 0
      @error = "vt frame transfer failed: #{FF.error_string(code)}"
      return false
    end
    fmt = dst.value.format
    unless fmt == @@nv12_fmt || fmt == @@p010_fmt
      # exotic transfer format (BGRA and friends) — the plane-upload
      # model does not cover it; hand the CPU frame to sws and continue
      # on the copy-back pipeline from here on
      nv12_disable
      convert_frame(dst, nil)
      return true
    end
    tenbit = fmt == @@p010_fmt
    compute_colorimetry(@codec_ctx.not_nil!, tenbit)
    w = dst.value.width
    h = dst.value.height
    LibEguiCr.video_frame_nv12(@video_id, w, h,
      dst.value.data[0], dst.value.linesize[0],
      dst.value.data[1], dst.value.linesize[1],
      tenbit ? 1 : 0,
      @zc_cmat.not_nil!.to_unsafe, @zc_range.not_nil!.to_unsafe)
    @shown_pts = pts0 != LibFF::NOPTS && pts0 >= 0 ? pts_to_seconds(pts0) : @shown_pts + @frame_dur
    @display_pts = @shown_pts
    @next_pts = @shown_pts + @frame_dur
    @width = w
    @height = h
    LibFF.av_frame_unref(dst)
    @frame_count += 1
    @fps_frames += 1
    if @fps_frames == 1
      @fps_wall = now_sec
    elsif (dt = now_sec - @fps_wall) >= 1.0
      @decode_fps = @fps_frames / dt
      @fps_frames = 0
    end
    true
  end

  # Metal zero-copy teardown: drop the wrap entry (its CFRetains pin the
  # decoder surfaces) and, mid-session, hand the session to the NV12
  # upload path (a FRESH entry — the failed one stays poisoned on the C
  # side). The failure latch is cleared after reading so the fallback
  # starts clean; a real upload failure re-sets it and nv12_disable
  # drops to sws. Ladder: mtl-zc → nv12 upload → sws copy-back.
  private def mtl_teardown : Nil
    return unless @mtl_zc
    @@mtl_dead = true if LibEguiCr.video_failed != 0
    @mtl_zc = false
    @video_texture_id = 0_u64
    unless @video_id.zero?
      LibEguiCr.video_destroy(@video_id)
      @video_id = 0_u32
    end
    LibEguiCr.video_clear_fail
  end

  private def mtl_fallback : Nil
    mtl_teardown
    return if @@nv12_dead
    @nv12 = true
    @video_id = LibEguiCr.video_create
    @video_texture_id = @video_id.to_u64
  end

  # One hw frame → CVPixelBuffer → Metal, zero-copy (macOS/Metal fast
  # path). VideoToolbox decoded straight into the IOSurface; the shim's
  # flush wraps its planes as MTLTextures via CVMetalTextureCache — no
  # av_hwframe_transfer_data, no CPU pixel traffic. The C side takes its
  # own CFRetain synchronously, so the surface may return to the decode
  # pool as soon as the call returns. False = failure (caller's ladder
  # downgrades to the nv12 upload path).
  private def vt_zc_frame(frame : LibFF::AVFrame*) : Bool
    if LibEguiCr.video_failed != 0 || frame.value.data[3].null?
      mtl_fallback
      LibFF.av_frame_unref(frame)
      return false
    end
    pts0 = frame.value.pts
    pts0 = LibVideoPool.frame_best_pts(frame) if pts0 == LibFF::NOPTS || pts0 < 0
    if push_suspended?(pts0)
      scan_frame_only(frame, pts0)
      return true
    end
    # 10-bit hint for the colorimetry offsets: the frame pool's
    # sw_format is p010le exactly when the surfaces carry 10-bit planes
    # (the C side re-derives it from the buffer's pixel format anyway)
    tenbit = false
    unless (hwctx = LibVideoPool.frame_hwctx(frame)).null?
      if (fc = LibVideoPool.ref_data(hwctx))
        tenbit = fc.as(LibFF::AVHWFramesContext*).value.sw_format == @@p010_fmt
      end
    end
    compute_colorimetry(@codec_ctx.not_nil!, tenbit)
    w = frame.value.width
    h = frame.value.height
    LibEguiCr.video_frame_cvpixelbuffer(@video_id, frame.value.data[3],
                                        w, h,
                                        tenbit ? 1 : 0,
                                        @zc_cmat.not_nil!.to_unsafe,
                                        @zc_range.not_nil!.to_unsafe)
    update_display_dims(frame) # before unref: it resets crop/SAR
    LibFF.av_frame_unref(frame) # the C-side CFRetain keeps the surface
    @shown_pts = pts0 != LibFF::NOPTS && pts0 >= 0 ? pts_to_seconds(pts0) : @shown_pts + @frame_dur
    @display_pts = @shown_pts
    @next_pts = @shown_pts + @frame_dur
    @width = w
    @height = h
    @frame_count += 1
    @fps_frames += 1
    if @fps_frames == 1
      @fps_wall = now_sec
    elsif (dt = now_sec - @fps_wall) >= 1.0
      @decode_fps = @fps_frames / dt
      @fps_frames = 0
    end
    true
  end

  private def maybe_transfer(frame : LibFF::AVFrame*) : LibFF::AVFrame*?
    return frame unless @hw_transfer
    # the scale_vaapi graph is VAAPI-only (Linux); VideoToolbox frames
    # always take the direct full-res transfer — macOS needs no scaling
    # hop, the upload path pays no per-pixel CPU cost. Windows too: the
    # zero-copy path scales inside the VideoProcessor, and a copy-back
    # fallback would find no avfilter hw filter for d3d11 anyway.
    # Android likewise: no vaapi filters — direct transfer (NV12).
    graph_capable = !{{ flag?(:darwin) }} && !{{ flag?(:windows) }} &&
                    !{{ flag?(:android) }}
    if graph_capable && frame.value.format == @@hw_pix_fmt &&
       hw_graph_ensure(frame) &&
       (src = @buffersrc) && (sink = @buffersink)
      code = LibFF.av_buffersrc_add_frame_flags(src, frame, 0)
      LibFF.av_frame_unref(frame) # surface back to the decoder's pool
      return nil if code < 0
      dst = (@sw_frame ||= LibFF.av_frame_alloc)
      LibFF.av_frame_unref(dst)
      code = LibFF.av_buffersink_get_frame(sink, dst)
      @error = "hw frame pipeline failed: #{FF.error_string(code)}" if code < 0
      return nil if code < 0
      # a graph built for zero-copy (vaapi sink) has no CPU pixels —
      # never hand it to the conversion path
      return nil if dst.value.format == @@hw_pix_fmt
      return dst
    end
    if frame.value.format == @@hw_pix_fmt
      dst = (@sw_frame ||= LibFF.av_frame_alloc)
      LibFF.av_frame_unref(dst)
      # av_hwframe_transfer_data moves pixels only: pts stays NOPTS on
      # the CPU copy (7.1 and 9 alike), the pts-less read then falls to
      # best_effort (NOPTS too) and paces by the nominal frame_dur —
      # which drifts on VFR sources. Carry the hw frame's pts over.
      pts0 = frame.value.pts
      code = LibFF.av_hwframe_transfer_data(dst, frame, 0)
      if code < 0
        @error = "hw frame transfer failed: #{FF.error_string(code)}"
        LibFF.av_frame_unref(frame)
        return nil
      end
      dst.value.pts = pts0
      LibFF.av_frame_unref(frame) # surface back to the decoder's pool
      return dst
    end
    # A hw frame with no working transfer path must die HERE — feeding
    # it onward makes sws_get_context return NULL and sws_scale(NULL)
    # segfault (the seek crash: "vaapi is not supported as input")
    return nil if frame.value.format == @@hw_pix_fmt
    frame
  end

  # --- internals ----------------------------------------------------------

  # Land in the Eof state: freeze at the end position (Play restarts
  # from the beginning from there).
  private def mark_eof : Nil
    return if @state == State::Eof
    @state = State::Eof
    @shown_pts = duration > 0 ? duration : @shown_pts
    @ring.try(&.stop) # clock freezes with the last played frame
    STDERR.puts("video: eof") if ENV["EGUI_VIDEO_DEBUG"]?
  end

  private def pts_to_seconds(pts : Int64) : Float64
    pts.to_f64 * @time_base.num / @time_base.den - @start_off
  end

  private def a_pts_to_seconds(pts : Int64) : Float64
    pts.to_f64 * @a_time_base.num / @a_time_base.den - @a_start_off
  end

  # Decode the next video frame, converting it to RGBA when it is DUE at
  # `clock` (nil = always — open/seek paths); frames arriving early keep
  # the displayed pixels untouched. Returns false at EOF or error.
  # ── video demuxer read-ahead (see @ra_q) ─────────────────────────

  # Start the reader on the current demuxer position (fresh open, or a
  # seek that just ran on the UI side). The queue must be empty.
  private def ra_start : Nil
    fmt = @fmt
    return unless fmt && !@ra_thread
    @ra_mx.synchronize do
      @ra_stop = false
      @ra_eof = false
    end
    si = @stream_index
    @ra_thread = Thread.new { read_ahead_body(fmt, si) }
  end

  # Stop the reader and drop the queue. Safe to call twice; after it the
  # demuxer belongs to the UI side again (seek / avformat_close_input).
  private def ra_stop_and_join : Nil
    t = @ra_thread
    if t
      @ra_mx.synchronize do
        @ra_stop = true
        @ra_cv_full.broadcast
        @ra_cv_empty.broadcast
      end
      t.join
      @ra_thread = nil
    end
    @ra_mx.synchronize { ra_clear_locked }
  end

  private def ra_clear_locked : Nil
    until @ra_q.empty?
      pkt = @ra_q.shift
      LibFF.av_packet_free(pointerof(pkt))
    end
    @ra_eof = false
  end

  # The reader: demux → queue (video stream only). Parks while the queue
  # is full; on EOF parks for good until a stop (the UI drains what is
  # left, then flushes the decoder).
  private def read_ahead_body(fmt : LibFF::AVFormatContext*, si : Int32) : Nil
    loop do
      @ra_mx.synchronize do
        while @ra_q.size >= RA_MAX_PACKETS && !@ra_stop
          @ra_cv_full.wait(@ra_mx) # woken by every ra_pop
        end
        return if @ra_stop
      end
      pkt = LibFF.av_packet_alloc
      if pkt.null?
        @ra_mx.synchronize { @ra_eof = true; @ra_cv_empty.broadcast }
        return
      end
      code = LibFF.av_read_frame(fmt, pkt)
      if code < 0
        LibFF.av_packet_free(pointerof(pkt))
        @ra_mx.synchronize do
          @ra_eof = true
          @ra_cv_empty.broadcast
          until @ra_stop
            @ra_cv_full.wait(@ra_mx)
          end
        end
        return
      end
      if pkt.value.stream_index == si
        @ra_mx.synchronize do
          @ra_q << pkt
          @ra_cv_empty.signal
        end
      else
        LibFF.av_packet_unref(pkt)
        LibFF.av_packet_free(pointerof(pkt))
      end
    end
  end

  # Next queued packet (caller owns: av_packet_free after use), or nil
  # when the queue is empty and the demuxer is at EOF. `wait` blocks on
  # the reader (open/seek paths — not during playback: a starved tick
  # just retries on the next one). A pop wakes a reader parked on a
  # full queue.
  private def ra_pop(wait : Bool) : LibFF::AVPacket*?
    @ra_mx.synchronize do
      while @ra_q.empty? && !@ra_eof && wait && !@ra_stop
        @ra_cv_empty.wait(@ra_mx)
      end
      pkt = @ra_q.shift?
      @ra_cv_full.signal if pkt
      pkt
    end
  end

  # Tick side of the decode thread (Android): take the due frames and
  # ship the newest — the plane upload (GPU YUV→RGB) or, for an exotic
  # wrapper output, the sws copy-back. The stepping scan (seek) keeps
  # its pts-only contract inside #nv12_cpu_frame. Returns whether a
  # frame was consumed; demuxer + decoder EOF (queue drained) raises
  # @video_eof. The tick never waits on the codec: a frame that is not
  # decoded yet simply lands next tick.
  private def decode_next_frame_threaded(clock : Float64?) : Bool
    shipped = false
    loop do
      f = dec_pop_due(clock)
      break unless f
      fr = f.not_nil!
      t0 = Time.instant
      # without the plane path engaged (unsupported / fell back) the
      # frame goes to sws; #convert_frame keeps the stepping-scan contract
      r = @nv12 ? nv12_cpu_frame(fr, clock) : :fallback
      convert_frame(fr, clock) if r == :fallback
      LibFF.av_frame_free(pointerof(fr))
      @@dbg_conv_ms += (Time.instant - t0).total_milliseconds
      @@dbg_pipe_n += 1
      shipped = true
      # open/seek step: ONE batch per call, like the sync decoder's one
      # frame — looping here with clock nil would block on every next
      # batch and walk the whole file to EOF inside a single open()
      break if clock.nil?
    end
    if !shipped
      eof = @dec_mx.synchronize { @dec_eof && @dec_q.empty? }
      if eof
        @video_eof = true
        return false
      end
      return false if @error
    end
    shipped
  end

  # ── Android decode thread (see @dec_q) ──────────────────────────

  # Start the decoder on the codec's current state (fresh open, or a
  # seek that just flushed it). The frame queue must be empty.
  private def dec_start : Nil
    return if @dec_thread || !@mc
    cctx = @codec_ctx
    return unless cctx
    @dec_mx.synchronize do
      @dec_stop = false
      @dec_eof = false
    end
    @dec_thread = Thread.new { decode_body(cctx) }
  end

  # Stop the decoder and drop the frame queue; afterwards the codec
  # context belongs to the UI side again (flush / free).
  private def dec_stop_and_join : Nil
    t = @dec_thread
    if t
      @dec_mx.synchronize do
        @dec_stop = true
        @dec_cv_full.broadcast
        @dec_cv_empty.broadcast
      end
      t.join
      @dec_thread = nil
    end
    @dec_mx.synchronize do
      until @dec_q.empty?
        f = @dec_q.shift
        LibFF.av_frame_free(pointerof(f))
      end
      @dec_eof = false
    end
  end

  # The decoder: read-ahead queue → codec → frame queue. Blocks on the
  # demuxer (ra_pop) when starved and on a full frame queue (paced by the
  # tick's consumption). Demuxer EOF → flush the codec, drain, park
  # until stop. A codec error ends the stream like EOF, with @error set.
  private def decode_body(cctx : LibFF::AVCodecContext*) : Nil
    frame = LibFF.av_frame_alloc
    if frame.null?
      @dec_mx.synchronize { @dec_eof = true; @dec_cv_empty.broadcast }
      return
    end
    finished = false
    until finished
      pkt = ra_pop(true)
      if pkt
        p = pkt.not_nil!
        send = LibFF.avcodec_send_packet(cctx, p)
        LibFF.av_packet_free(pointerof(p))
        if send < 0 && send != LibFF::AVERROR_EAGAIN && send != LibFF::AVERROR_EOF
          @error = "send failed: #{FF.error_string(send)}"
          finished = true
        end
      else
        eof = @ra_mx.synchronize { @ra_stop || @ra_eof }
        finished = true unless eof
        break if finished
        LibFF.avcodec_send_packet(cctx, nil) # drain the decoder
      end
      break if finished
      loop do
        code = LibFF.avcodec_receive_frame(cctx, frame)
        if code == 0
          f = LibFF.av_frame_alloc
          if f.null? || LibFF.av_frame_ref(f, frame) < 0
            LibFF.av_frame_free(pointerof(f)) unless f.null?
            @error = "frame ref failed"
            LibFF.av_frame_unref(frame)
            finished = true
            break
          end
          LibFF.av_frame_unref(frame)
          unless dec_push(f) # stopped while parked on a full queue
            finished = true
            break
          end
          next
        end
        if code == LibFF::AVERROR_EOF
          @dec_mx.synchronize do
            @dec_eof = true
            @dec_cv_empty.broadcast
            until @dec_stop
              @dec_cv_full.wait(@dec_mx)
            end
          end
          finished = true
          break
        end
        if code != LibFF::AVERROR_EAGAIN
          @error = "decode failed: #{FF.error_string(code)}"
          @dec_mx.synchronize { @dec_eof = true; @dec_cv_empty.broadcast }
          finished = true
          break
        end
        break # hungry: next packet
      end
    end
    LibFF.av_frame_free(pointerof(frame))
  end

  # Queue one decoded frame (caller transfers ownership). false = stop
  # requested while parked on a full queue (the frame is freed here).
  private def dec_push(f : LibFF::AVFrame*) : Bool
    ok = false
    @dec_mx.synchronize do
      while @dec_q.size >= DEC_MAX_FRAMES && !@dec_stop
        @dec_cv_full.wait(@dec_mx)
      end
      if @dec_stop
        LibFF.av_frame_free(pointerof(f))
      else
        @dec_q << f
        @dec_cv_empty.signal
        ok = true
      end
    end
    ok
  end

  # media seconds of a decoded frame (best pts, NOPTS → nil)
  private def frame_pts_sec(frame : LibFF::AVFrame*) : Float64?
    pts = frame.value.pts
    pts = LibVideoPool.frame_best_pts(frame) if pts == LibFF::NOPTS || pts < 0
    pts != LibFF::NOPTS && pts >= 0 ? pts_to_seconds(pts) : nil
  end

  # Take the due frames (pts ≤ clock + 0.6 frame — the displayed-pixels
  # contract of #convert_frame) and return the newest; the ones it
  # supersedes are freed (they could not have been shown). nil = nothing
  # due. clock nil (open/seek): block for the next frame, take all.
  private def dec_pop_due(clock : Float64?) : LibFF::AVFrame*?
    taken = nil.as(LibFF::AVFrame*)
    @dec_mx.synchronize do
      if clock.nil?
        while @dec_q.empty? && !@dec_eof && !@dec_stop
          @dec_cv_empty.wait(@dec_mx)
        end
        until @dec_q.empty?
          g = @dec_q.shift
          LibFF.av_frame_free(pointerof(taken)) unless taken.null?
          taken = g
        end
      else
        due = clock + @frame_dur * 0.6
        while (g = @dec_q.first?)
          pts = frame_pts_sec(g)
          break if pts && pts > due
          g = @dec_q.shift
          LibFF.av_frame_free(pointerof(taken)) unless taken.null?
          taken = g
        end
      end
      @dec_cv_full.signal unless taken.null?
    end
    taken.null? ? nil : taken
  end

  # open_prepare's first-frame wait: block until the decode thread has
  # produced a frame (or failed/EOFed/stopped) WITHOUT popping — the
  # pop and the plane upload are #open_attach's, on the frame thread.
  # BOUNDED: a MediaCodec wrapper can block forever inside a native
  # dequeue on a stream the chip refuses (a corrupt 6K HEVC on a real
  # phone — measured: the loader worker hung and every later open died
  # with it). On timeout the player is marked @dec_stuck, the session
  # fails, and #close routes to the no-join abandon path.
  # 6 с (замер на устройстве: типичная подготовка 0.5-0.9 с; VideoLoader
  # повторяет зависшую попытку свежей сессией — см. prepare_one)
  FIRST_FRAME_TIMEOUT = (ENV["EGUI_VIDEO_FF_TIMEOUT"]?.try &.to_f?) || 6.0

  private def dec_wait_first : Bool
    deadline = now_sec + FIRST_FRAME_TIMEOUT
    @dec_mx.synchronize do
      until !@dec_q.empty? || @dec_eof || @dec_stop
        remain = deadline - now_sec
        if remain <= 0.0
          @dec_stuck = true
          @error = "first frame timeout (decoder stuck)"
          return false
        end
        @dec_cv_empty.wait(@dec_mx, remain.seconds) { }
      end
      !@dec_q.empty?
    end
  end

  private def decode_next_frame(clock : Float64? = nil) : Bool
    @@decode_calls += 1
    {% if flag?(:android) %}
      return decode_next_frame_threaded(clock) if @dec_thread
    {% end %}
    cctx = @codec_ctx.not_nil!
    frame = @frame.not_nil!

    loop do
      tr = Time.instant
      code = LibFF.avcodec_receive_frame(cctx, frame)
      if code == 0
        t0 = Time.instant
        recv_ms = (t0 - tr).total_milliseconds
        @@dbg_recv_ms += recv_ms
        @@dbg_recv_max = recv_ms if recv_ms > @@dbg_recv_max
        if @mc && @nv12
          # MediaCodec copy-back: a CPU NV12 frame goes to the plane
          # upload (GPU YUV→RGB) — no sws. :fallback drops to the copy-
          # back ladder below (exotic wrapper output).
          r = nv12_cpu_frame(frame, clock)
          if r != :fallback
            @@dbg_conv_ms += (Time.instant - t0).total_milliseconds
            @@dbg_pipe_n += 1
            return true
          end
        end
        if (@zc || @nv12 || @mtl_zc) && @hw_transfer && frame.value.format == @@hw_pix_fmt
          ok = @zc ? (@dx ? dx_frame(frame) : zc_frame(frame))
              : @mtl_zc ? vt_zc_frame(frame) : vt_frame(frame)
          if !ok && LibEguiCr.video_failed != 0
            zc_disable if @zc
            nv12_disable if @nv12
            mtl_teardown if @mtl_zc
            return false
          end
          adapt_tick((Time.instant - t0).total_milliseconds) if @hw_transfer && @land_target.nil?
          return ok
        end
        ok = false
        if (cpu = maybe_transfer(frame))
          if @batch_hold
            # keep the newest by reference; the loop's survivor converts
            # in #flush_hold (a reference, no pixel copy)
            hf = (@hold_frame ||= LibFF.av_frame_alloc)
            LibFF.av_frame_unref(hf) if @hold_pending
            LibFF.av_frame_ref(hf, cpu)
            @hold_pending = true
            note_decoded_pts(cpu)
          else
            convert_frame(cpu, clock)
            @tick_conv_ms += (Time.instant - t0).total_milliseconds
          end
          ok = true
        end
        unless @batch_hold
          # batched survivors are measured in #flush_hold; the ladder
          # is fed once per tick, after #blit (see #advance)
          @@dbg_conv_ms += (Time.instant - t0).total_milliseconds
          @@dbg_pipe_n += 1
        end
        return ok
      end
      if code == LibFF::AVERROR_EOF
        @video_eof = true
        return false
      end
      if code != LibFF::AVERROR_EAGAIN
        @error = "decode failed: #{FF.error_string(code)}"
        return false
      end

      # decoder is hungry: feed it the next video packet from the
      # read-ahead queue (audio demuxes through its own context; the
      # reader thread filters to our stream). nil = demuxer at EOF and
      # the queue drained → flush the decoder and go back to receive
      # (the drained frames come out there, then AVERROR_EOF ends the
      # stream); a starved queue (not EOF) → retry next tick — playback
      # never waits on I/O, open/seek do (ra_pop's wait).
      tread = Time.instant
      qpkt = ra_pop(clock.nil?)
      rms = (Time.instant - tread).total_milliseconds
      @@dbg_read_ms += rms
      @@dbg_read_max = rms if rms > @@dbg_read_max
      @@dbg_read_n += 1
      unless qpkt
        eof = @ra_mx.synchronize { @ra_eof }
        if eof
          LibFF.avcodec_send_packet(cctx, nil)
          next
        end
        return false
      end
      pkt = qpkt.not_nil!
      # the wrapper's send: MediaCodec dequeueInputBuffer (+ waiting for
      # a free input buffer) — the one decode call outside the recv timer
      ts0 = Time.instant
      send = LibFF.avcodec_send_packet(cctx, pkt)
      sms = (Time.instant - ts0).total_milliseconds
      @@dbg_send_ms += sms
      @@dbg_send_max = sms if sms > @@dbg_send_max
      @@dbg_send_n += 1
      LibFF.av_packet_free(pointerof(pkt))
      if send < 0 && send != LibFF::AVERROR_EAGAIN && send != LibFF::AVERROR_EOF
        @error = "send failed: #{FF.error_string(send)}"
        return false
      end
      # packet sent — back to receive
    end
  end

  # --- audio pipeline ------------------------------------------------------

  # Pull packets from the AUDIO context until the decoder frontier covers
  # its LEAD window (or its demuxer hits EOF, which flushes the decoder).
  # The audio context is independent — video pacing never starves it and
  # vice versa.
  private def feed_audio(clock : Float64) : Nil
    afmt = @a_fmt
    return unless afmt && @a_codec_ctx
    pkt = @a_packet.not_nil!
    guard = 100
    while guard > 0
      break if @a_eof
      break unless @a_next_pts.nan? || @a_next_pts < clock + AUDIO_LEAD
      code = LibFF.av_read_frame(afmt, pkt)
      if code == LibFF::AVERROR_EOF
        flush_audio_decoder
        break
      end
      break if code < 0
      dispatch_audio_packet(pkt) if pkt.value.stream_index == @a_index
      LibFF.av_packet_unref(pkt) # the audio context serves audio only
      guard -= 1
    end
  end

  # Open-time prebuffer: decode AUDIO_LEAD of PCM past `target`, then fill
  # the ring before the device runs.
  private def prebuffer_audio(target : Float64) : Nil
    return unless @ring && @a_codec_ctx
    feed_audio(target)
    pump_audio_prestart(target)
  end

  # Feed the ring before the device runs: the clock is the anchor pts.
  private def pump_audio_prestart(target : Float64) : Nil
    ring = @ring
    return unless ring
    # drop stale, flush the backlog
    while (f = @a_frames.first?) && f.pts + f.dur(@audio_rate) <= target - AUDIO_EPS
      @a_frames.shift
    end
    if (f = @a_frames.first?) && f.pts > target + AUDIO_EPS
      pad = ((f.pts - target) * @audio_rate).to_i32
      if pad > 0
        @a_frames.unshift(AudioChunk.new(target, Bytes.new(pad * @audio_channels * 4), pad))
        @@a_padded += pad if ENV["EGUI_VIDEO_DEBUG"]?
      end
    end
    flush_audio_ring
  end

  # One audio packet → decoder → backlog chunks. Keeps the decoder
  # drained (send EAGAIN would stall the demux loop otherwise).
  private def dispatch_audio_packet(pkt : LibFF::AVPacket*) : Nil
    actx = @a_codec_ctx
    return unless actx
    send = LibFF.avcodec_send_packet(actx, pkt)
    if send == LibFF::AVERROR_EAGAIN
      receive_audio_frames(false) # drain fully, then retry once
      send = LibFF.avcodec_send_packet(actx, pkt)
    end
    receive_audio_frames(true)
  end

  # Send end-of-stream to the audio decoder and collect what remains.
  private def flush_audio_decoder : Nil
    actx = @a_codec_ctx
    return unless actx
    LibFF.avcodec_send_packet(actx, nil)
    receive_audio_frames(false)
    @a_eof = true
  end

  # Pull decoded audio frames into the backlog. `paced` limits the run to
  # AUDIO_LEAD ahead of the clock (the steady state); unpaced drains
  # whatever the decoder holds (flush / send-EAGAIN recovery).
  private def receive_audio_frames(paced : Bool) : Nil
    actx = @a_codec_ctx
    frame = @a_frame
    return unless actx && frame
    loop do
      if paced
        clock = @ring ? audio_clock : @shown_pts
        break unless @a_next_pts.nan? || @a_next_pts < clock + AUDIO_LEAD
      end
      code = LibFF.avcodec_receive_frame(actx, frame)
      break if code == LibFF::AVERROR_EAGAIN || code == LibFF::AVERROR_EOF
      if code < 0
        @audio_note = "audio decode failed: #{FF.error_string(code)}"
        break
      end
      append_audio_frame(frame)
      LibFF.av_frame_unref(frame)
    end
  end

  # Convert one decoded audio frame to an f32-interleaved chunk, minding
  # the timeline: gaps pad with silence, stale frames drop (underrun
  # recovery — the clock already played past them).
  private def append_audio_frame(frame : LibFF::AVFrame*) : Nil
    n = frame.value.nb_samples
    return if n <= 0
    pts = frame.value.pts
    if pts != LibFF::NOPTS && pts >= 0
      pts_sec = a_pts_to_seconds(pts)
    else
      pts_sec = @a_next_pts.nan? ? @shown_pts : @a_next_pts
    end
    if @a_next_pts.nan?
      @a_next_pts = pts_sec
    elsif pts_sec > @a_next_pts + AUDIO_EPS
      pad = ((pts_sec - @a_next_pts) * @audio_rate).to_i32
      if pad > 0
        @a_frames << AudioChunk.new(@a_next_pts,
          Bytes.new(pad * @audio_channels * 4), pad)
        @@a_padded += pad if ENV["EGUI_VIDEO_DEBUG"]?
        @a_next_pts += pad.to_f64 / @audio_rate
      end
    end
    pcm = audio_frame_to_f32(frame, n)
    if pcm
      @a_frames << AudioChunk.new(@a_next_pts, pcm, n)
      @a_next_pts += n.to_f64 / @audio_rate
    else
      @audio_note = "unsupported sample format #{frame.value.format}"
    end
  end

  # Interleave one frame of any common AVSampleFormat into f32 bytes.
  # Interleave one frame of any common AVSampleFormat into f32 bytes
  # (nil for formats outside the set). NOTE: the branches write through
  # `dst` — the case's value is the branches' Nil, so `bytes` must be the
  # explicit tail expression, not the case.
  private def audio_frame_to_f32(frame : LibFF::AVFrame*, n : Int32) : Bytes?
    fmt = frame.value.format
    ch = @audio_channels
    bytes = Bytes.new(n * ch * 4)
    dst = bytes.to_unsafe.as(Float32*)
    data = frame.value.data
    case fmt
    when LibFF::AV_SAMPLE_FMT_FLT
      data[0].to_slice(n * ch * 4).copy_to(bytes)
    when LibFF::AV_SAMPLE_FMT_S16
      src = data[0].as(Int16*)
      (n * ch).times { |i| dst[i] = src[i].to_f32 / 32768.0f32 }
    when LibFF::AV_SAMPLE_FMT_S32
      src = data[0].as(Int32*)
      (n * ch).times { |i| dst[i] = src[i].to_f32 / 2147483648.0f32 }
    when LibFF::AV_SAMPLE_FMT_U8
      src = data[0].as(UInt8*)
      (n * ch).times { |i| dst[i] = (src[i].to_f32 - 128.0f32) / 128.0f32 }
    when LibFF::AV_SAMPLE_FMT_FLTP
      (n * ch).times do |i|
        dst[i] = data[i % ch].as(Float32*)[i // ch]
      end
    when LibFF::AV_SAMPLE_FMT_S16P
      (n * ch).times do |i|
        dst[i] = data[i % ch].as(Int16*)[i // ch].to_f32 / 32768.0f32
      end
    when LibFF::AV_SAMPLE_FMT_S32P
      (n * ch).times do |i|
        dst[i] = data[i % ch].as(Int32*)[i // ch].to_f32 / 2147483648.0f32
      end
    when LibFF::AV_SAMPLE_FMT_U8P
      (n * ch).times do |i|
        dst[i] = (data[i % ch].as(UInt8*)[i // ch].to_f32 - 128.0f32) / 128.0f32
      end
    else
      return nil
    end
    bytes
  end

  # The per-UI-frame audio tick: decode ahead to the LEAD window, drop
  # stale chunks, pad a leading gap with silence, flush into the ring.
  private def pump_audio : Nil
    ring = @ring
    return unless ring
    receive_audio_frames(true)
    clock = audio_clock
    while (f = @a_frames.first?) && f.pts + f.dur(@audio_rate) <= clock - AUDIO_EPS
      @a_frames.shift
      @@a_dropped += f.frames if ENV["EGUI_VIDEO_DEBUG"]?
    end
    if (f = @a_frames.first?) && f.pts > clock + AUDIO_EPS && ring.buffered_frames.zero?
      pad = ((f.pts - clock) * @audio_rate).to_i32
      if pad > 0
        @a_frames.unshift(AudioChunk.new(clock,
          Bytes.new(pad * @audio_channels * 4), pad))
        @@a_padded += pad if ENV["EGUI_VIDEO_DEBUG"]?
      end
    end
    flush_audio_ring
  end

  # Move backlog chunks into the ring until it refuses more.
  private def flush_audio_ring : Nil
    ring = @ring
    return unless ring
    while (f = @a_frames.first?)
      accepted = ring.write(f.pcm)
      @@a_written += accepted if ENV["EGUI_VIDEO_DEBUG"]?
      if accepted >= f.frames
        @a_frames.shift
      elsif accepted > 0
        @a_frames[0] = f.advance(accepted, @audio_channels, @audio_rate)
      else
        break # ring full — retry next UI frame
      end
    end
  end

  # End of a batched decode loop: convert the held (newest) frame and
  # release the reference. Frames it superseded were decoded but never
  # converted — they could not have been shown anyway.
  private def flush_hold(clock : Float64?) : Nil
    @batch_hold = false
    return unless @hold_pending
    @hold_pending = false
    if (hf = @hold_frame)
      t0 = Time.instant
      convert_frame(hf, clock)
      LibFF.av_frame_unref(hf)
      ms = (Time.instant - t0).total_milliseconds
      @tick_conv_ms += ms
      @@dbg_conv_ms += ms
      @@dbg_pipe_n += 1
    end
  end

  # pts bookkeeping of a decoded frame whose pixels are NOT converted
  # (batch hold) — the stepping-scan contract from #convert_frame: the
  # displayed pixels stay untouched, @next_pts advances so the loop
  # progresses. The survivor is counted once, by #convert_frame itself.
  private def note_decoded_pts(frame : LibFF::AVFrame*) : Nil
    pts = frame.value.pts
    pts = LibVideoPool.frame_best_pts(frame) if pts == LibFF::NOPTS || pts < 0
    @shown_pts = pts != LibFF::NOPTS && pts >= 0 ? pts_to_seconds(pts) : @shown_pts + @frame_dur
    @next_pts = @shown_pts + @frame_dur
  end

  # sws_scale the decoded frame into @rgba when it is DUE at `clock`
  # (nil = always — the open/seek paths); frames arriving early (video
  # packets read ahead to keep the audio fed) keep the displayed pixels
  # untouched. GPU-side: none — the upload is batched per UI frame (see
  # #blit), because sokol allows ONE sg_update_image per image and frame,
  # and the catch-up decode can produce several frames between two
  # repaints. Only the newest frame's pixels are displayed, so batching is
  # also cheaper.
  private def convert_frame(frame : LibFF::AVFrame*, clock : Float64? = nil) : Nil
    return if frame.value.format == @@hw_pix_fmt # hw frames have no CPU pixels
    pts = frame.value.pts
    pts = LibVideoPool.frame_best_pts(frame) if pts == LibFF::NOPTS || pts < 0
    @shown_pts = pts != LibFF::NOPTS && pts >= 0 ? pts_to_seconds(pts) : @shown_pts + @frame_dur
    # stepping scan: pts only, no pixel conversion (invisible; the landed
    # frame converts on the push that clears @land_target)
    if push_suspended?(pts)
      @next_pts = @shown_pts + @frame_dur
      @frame_count += 1
      return
    end
    if clock.nil? || @shown_pts <= clock + @frame_dur * 0.6
      fw = frame.value.width
      fh = frame.value.height
      # Copy-back downscale ladder for platforms without a GPU scale
      # filter (Android MediaCodec byte-buffer copy-back): sws_scale
      # itself converts to the ladder size — the RGBA buffer, texture
      # upload and blit all shrink quadratically, the GPU upscales on
      # draw. The vaapi graph path seeds the same ladder in
      # hw_graph_ensure; pure software decode stays native (the DECODE
      # dominates there — downscaling the convert buys nothing).
      seed_ladder({fw, fh}.max) if (@hw_transfer || @mc) && @lad.empty?
      tw, th = ladder_target(fw, fh)
      if tw != @width || th != @height || @sws.nil? ||
         (@texture_id.zero? && !@zc)
        @width = tw
        @height = th
        update_display_dims(frame)
        if (sws = @sws)
          LibFF.sws_free_context(sws)
        end
        @rgba = Bytes.new(tw * th * 4)
        unless @texture_id.zero?
          @ctx.textures.destroy(@texture_id)
        end
        @texture_id = @ctx.textures.create_stream(tw, th)
        @sws = nil
        @pending_blit = false
      end
      unless (sws = @sws)
        dst_fmt = LibFF.av_get_pix_fmt("rgba".to_unsafe)
        sws = LibFF.sws_get_context(fw, fh, frame.value.format,
          tw, th, dst_fmt, LibFF::SWS_BILINEAR, nil, nil, nil)
        @sws = sws
      end
      src = frame.value.data
      src_stride = frame.value.linesize
      dst_ptr = @rgba.to_unsafe
      dst_stride = tw * 4
      LibFF.sws_scale(sws, src.to_unsafe, src_stride.to_unsafe, 0, fh,
        pointerof(dst_ptr), pointerof(dst_stride))
      if ENV["EGUI_VIDEO_DEBUG"]? && @frame_count.zero?
        y, u, v = src[0]?, src[1]?, src[2]?
        ys = y ? y.to_slice(8).map(&.to_s).join(",") : "null"
        us = u ? u.to_slice(4).map(&.to_s).join(",") : "null"
        vs = v ? v.to_slice(4).map(&.to_s).join(",") : "null"
        STDERR.puts("convert f1: #{fw}x#{fh} fmt=#{frame.value.format} " \
                    "Y=#{ys} U=#{us} V=#{vs} rgba0=#{@rgba[0]},#{@rgba[1]},#{@rgba[2]},#{@rgba[3]}")
      end
      @pending_blit = true
      @display_pts = @shown_pts
    end
    @next_pts = @shown_pts + @frame_dur
    @frame_count += 1

    @fps_frames += 1
    if @fps_frames == 1
      @fps_wall = now_sec
    elsif (dt = now_sec - @fps_wall) >= 1.0
      @decode_fps = @fps_frames / dt
      @fps_frames = 0
    end
  end

  # Push the newest converted frame to the GPU — at most once per UI
  # frame (sokol: one sg_update_image per image and frame).
  @@blit_ms : Float64 = 0.0

  private def blit : Nil
    return unless @pending_blit
    t0 = Time.instant
    @ctx.textures.update(@texture_id, @width, @height, @rgba) unless @texture_id.zero?
    ms = (Time.instant - t0).total_milliseconds
    @@blit_ms += ms
    @tick_blit_ms = ms
    @pending_blit = false
  end
end
