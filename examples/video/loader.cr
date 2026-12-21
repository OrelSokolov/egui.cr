# VideoLoader — off-frame video session opening (the ImageLoader
# contract, src/egui/image_loader.cr, applied to VideoPlayer; lives
# with the player in examples/video — the engine's video stack home).
# VideoPlayer#open's heavy half was the frame thread's: 150-600 ms
# measured on real phones (the binder fd-bridge + two demuxer probes
# through FUSE + decoder init + the audio device + the first frame) —
# landed right inside the pager's settle animation and froze it.
#
# The contract:
#
#   * the frame thread submits paths and adopts finished sessions
#     (#submit / #poll) — #poll runs VideoPlayer#open_attach, the GPU
#     half (the stream texture / video id / the first frame's upload),
#     because the shim's texture and video ops write the CURRENT BUILD
#     — A-thread state. Bounded work: one frame's ship;
#   * each request runs #open_prepare on its OWN thread (spawned by
#     #submit): the resolve hook (Android content:// →
#     /proc/self/fd/N — a binder round trip), both demuxer probes, the
#     decoder init (MediaCodec NDK — pure native, thread-safe by
#     design), the audio device, the demux/decode threads and the
#     first frame decoded CPU-side. One thread per request, NOT one
#     persistent worker: a prepare can block inside a native call
#     FOREVER (MediaCodec dequeue on a stream the chip refuses — a
#     corrupt 6K HEVC, measured on a real phone: the single worker
#     hung and every later open in the app died with it). A stuck
#     thread leaks itself; the next request runs regardless. The
#     first-frame wait is bounded (VideoPlayer::FIRST_FRAME_TIMEOUT)
#     and a timed-out session marks the player stuck — its #close
#     takes the no-join abandon path, so closing it (discard, the
#     app's own close) never blocks anyone;
#   * a finished session wakes the loop (Context#request_repaint — the
#     thread-safe doorbell, the image loader's path), so the first
#     frame appears on the NEXT frame after it lands;
#   * seq supersession: every #submit moves the sequence; a request
#     thread checks it after its prepare and discards its half-built
#     session (a prepare-only player owns no GPU objects — teardown is
#     thread-neutral), #poll discards a session superseded between
#     delivery and adoption. A prepare blocked inside a native call is
#     not interruptible — its result is dropped when/if it returns.
#
# The fd the resolve hook pins (the play path) belongs to the SESSION:
# the app releases it through the release hook when IT closes an
# adopted player; the loader releases it when IT discards one. The
# two VideoPlayers alive during a video→video swap (the old one pauses
# and holds its frame until the new session attaches) share no GPU/
# session state — the hw pix-fmt class var is per device type, the
# same for both.

require "./player"

class VideoLoader
  # Finished session crossing worker→frame. `ready` — prepare AND
  # attach both succeeded. A FAILED session is delivered all the same:
  # its player carries #error / open? — that IS the app's page state,
  # and re-submitting the same path must stay a no-op until the app
  # closes the player (a failed open is not retried every frame).
  record Session, player : VideoPlayer, path : String, play_path : String?,
                   seq : Int64, ready : Bool

  # ctx — whose loop the finished session wakes; resolve — handle →
  # playable path (nil = provider refused; runs on the WORKER, keep it
  # off anything frame-thread-bound); release — give a discarded
  # session's play path back; log — optional breadcrumb hook (the
  # gallery's glog: step-wise lines for native-crash localization).
  def initialize(@ctx : Egui::Context,
                 @resolve : Proc(String, String | Nil)? = nil,
                 @release : Proc(String, Nil)? = nil,
                 @log : Proc(String, Nil)? = nil)
  end

  @mx = Thread::Mutex.new
  @seq = 0_i64
  @inbox : Session? = nil

  # Request `path` open. Non-blocking; supersedes anything in flight.
  # Every request runs on its OWN Isolated execution context (an OS
  # thread with its own scheduler — the image loader's worker pattern):
  # a bare Thread.new cannot host the request's work — Crystal's IO
  # raises `Thread#execution_context cannot be nil` off a fiber-less
  # thread (measured: the log hook killed the thread silently), and
  # a prepare stuck inside a native call (MediaCodec dequeue on a bad
  # file — measured on a real device, the whole gallery's video died
  # with the single worker) must never take the loader down — a stuck
  # request leaks itself and its result (the seq check discards it if
  # it ever wakes), the NEXT request runs regardless. Concurrent
  # prepares are bounded by the swipe rate (the pager commits one page
  # per release).
  def submit(path : String) : Nil
    my = @mx.synchronize do
      @seq += 1
      @seq
    end
    Fiber::ExecutionContext::Isolated.new("egui-video-open") do
      prepare_one(path, my)
    end
  end

  # Frame-side completion, once per frame: adopt the finished session
  # (running its GPU half — #open_attach — right here) or discard one
  # superseded before adoption. nil — nothing landed.
  def poll : Session?
    s = @mx.synchronize { @inbox }
    return nil unless s
    @mx.synchronize { @inbox = nil }
    if @mx.synchronize { @seq } != s.seq
      discard(s)
      return nil
    end
    ready = s.player.open_attach
    Session.new(s.player, s.path, s.play_path, s.seq, ready)
  end

  # Drop a pending request and any undelivered session (the viewer
  # left). A prepare already running discards itself at its next stage
  # boundary — the sequence moved under it. No thread is joined: a
  # STUCK one (see #submit) keeps leaking on its own, a healthy one
  # closes itself via the seq check.
  def cancel : Nil
    s = @mx.synchronize do
      @seq += 1
      inbox = @inbox
      @inbox = nil
      inbox
    end
    discard(s) if s
  end

  # A session nobody will adopt: close the player (prepare-only — no
  # GPU objects; a stuck decoder takes the no-join abandon path inside
  # VideoPlayer#close, so this is frame-thread-safe) and give the
  # pinned path fd back.
  private def discard(s : Session) : Nil
    s.player.close
    if (pp = s.play_path) && (r = @release)
      r.call(pp)
    end
  end

  private def prepare_one(path : String, my : Int64) : Nil
    @log.try &.call("video: worker prepare #{File.basename(path)}")
    player = VideoPlayer.new(@ctx)
    play : String | Nil = nil
    ok = false
    begin
      play = @resolve.try &.call(path)
      ok = play ? player.open_prepare(play.not_nil!) : false
    rescue ex
      # воркер не имеет права умирать: молчаливая смерть потока = видео
      # больше не открываются ВООБЩЕ (симптом: «управление сломано
      # полностью»). Сессия приходит нерабочей, страница покажет ошибку
      @log.try &.call("video: worker EX #{ex.class}: #{ex.message.inspect}")
      player.close rescue nil
      player.error = "open crashed: #{ex.class}"
      ok = false
    end
    if @mx.synchronize { @seq != my }
      # superseded while we worked — nobody will adopt this one
      @log.try &.call("video: worker discard #{File.basename(path)}")
      discard(Session.new(player, path, play, my, ok))
      return
    end
    @log.try &.call("video: worker prepared ok=#{ok} err=#{player.error.inspect}")
    @mx.synchronize { @inbox = Session.new(player, path, play, my, ok) }
    # wake the loop: the session lands on the next frame
    @ctx.request_repaint
  end
end
