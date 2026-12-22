# src/egui/driver/audio.cr — installs the SystemPorts::Audio and Microphone
# runners on top of the minaudio shard (OrelSokolov/minaudio.cr,
# vendored miniaudio). Opt-in: `require "egui/driver/audio"` — apps
# without it keep the headless no-op ports and link no audio code.
#
# Works everywhere miniaudio does: macOS/Windows/Linux desktops
# (static lib from the shard's `rake build`) and Android/iOS builds
# (per-target objects from `rake build:android` / `build:ios`, linked
# by the APK / iOS build scripts).

require "minaudio"

module Egui
  module Driver
    # One shared engine: opening a playback device per sound would
    # exhaust the device quickly. Lazy: the engine opens the default
    # device on first play. On Android OpenSL ES is pinned first and
    # AAudio is the fallback: on some vendor builds (seen on Xiaomi/
    # HyperOS) an AAudio stream opens fine and reports playing, but
    # delivers silence — OpenSL has no such failure mode. After both
    # fail the refusal is remembered for a short cooldown and
    # Audio.play returns false until then — retrying the device on
    # every click would thrash, but a permanent latch would disable
    # audio for the whole session over one bad moment (seen live: the
    # device refuses context creation while the app is backgrounded at
    # ring time, and works again seconds later).
    #
    # A live engine can also lose its DEVICE while running (route
    # change / vendor background manager at screen-off — Vivo): plays
    # through it fail forever (MA_NOT_INITIALIZED/MA_ERROR) unless the
    # engine is torn down. play_locked recycles on the first such
    # error and retries on a fresh engine, so recovery happens in the
    # same play, not after a process restart.
    #
    # Verbose route diagnostics (per-play probes, the audio_diag dump)
    # print only with EG_AUDIO_DEBUG set — the default frame loop stays
    # quiet.
    class AudioRunner
      include SystemPorts::Audio::Runner

      @engine : MinAudio::Engine?
      @failed_at : Time::Instant? = nil
      @sounds = {} of Int32 => MinAudio::Sound
      # sound id → the sample it plays through (release_sample stops
      # dependents before freeing the buffer's memory).
      @sample_of = {} of Int32 => Int32
      @samples = {} of Int32 => MinAudio::AudioBuffer
      @groups = {} of String => MinAudio::SoundGroup
      @next_id = 1
      @next_sample_id = 1
      @lock = Thread::Mutex.new
      @debug = !ENV["EG_AUDIO_DEBUG"]?.nil?

      {% if flag?(:android) %}
        # Audio route diagnostics (JNI → EguiCrActivity.audioDiag):
        # media-stream volume + ringer mode — the "play() true but
        # silent" case is almost always a zeroed media volume.
        lib LibAndroidAudioDiag
          fun audio_diag = egui_cr_android_audio_diag : UInt8*
          fun mem_free = egui_cr_mem_free(p : Void*) : Void
        end

        private def log_audio_route : Nil
          ptr = LibAndroidAudioDiag.audio_diag
          return if ptr.null?
          begin
            puts "[audio] route: #{String.new(ptr)}"
          ensure
            LibAndroidAudioDiag.mem_free(ptr.as(Void*))
          end
        end
      {% end %}

      private def open_engine : MinAudio::Engine?
        {% if flag?(:android) %}
          [{LibMinAudio::BACKEND_OPENSL, "opensl"},
           {LibMinAudio::BACKEND_AAUDIO, "aaudio"}].each do |backend, name|
            begin
              eng = MinAudio::Engine.new(backends: [backend.as(Int32)],
                android_stream: SystemPorts::Audio.alarm_stream? ? 1 : 0)
              SystemPorts::Audio.last_error = nil
              puts "[audio] engine up (#{name}): " \
                   "#{eng.channels}ch @ #{eng.sample_rate}Hz" if @debug
              log_audio_route if @debug
              return eng
            rescue ex : MinAudio::Error
              SystemPorts::Audio.last_error = "engine (#{name}): #{ex.message}"
              puts "[audio] engine init failed (#{name}): #{ex.message}"
            end
          end
          nil
        {% else %}
          begin
            eng = MinAudio::Engine.new
            SystemPorts::Audio.last_error = nil
            puts "[audio] engine up (default backends): " \
                 "#{eng.channels}ch @ #{eng.sample_rate}Hz" if @debug
            eng
          rescue ex : MinAudio::Error
            SystemPorts::Audio.last_error = "engine: #{ex.message}"
            puts "[audio] default engine init failed: #{ex.message}"
            nil
          end
        {% end %}
      end

      # Cooldown after a failed engine init — Audio.play keeps refusing
      # (with the reason in last_error) until it elapses, then the next
      # play retries the device.
      FAILED_RETRY_COOLDOWN = 2.seconds

      private def engine : MinAudio::Engine?
        return nil if failed_recently?
        @engine ||= begin
          eng = open_engine
          @failed_at = Time.instant unless eng
          eng
        end
      end

      private def failed_recently? : Bool
        (at = @failed_at) ? Time.instant < at + FAILED_RETRY_COOLDOWN : false
      end

      # Dead-engine recycling: an engine whose device died out from
      # under it (route change / vendor background manager while the
      # app was locked — seen live on Vivo: the ring fires, OpenSL
      # refuses with MA_NOT_INITIALIZED/MA_ERROR from then on) stays
      # broken forever, and since @engine is non-nil, open_engine never
      # runs again — audio stays dead until the process restarts. Every
      # play through the engine goes via play_locked: a MinAudio::Error
      # tears the engine down (close is idempotent; sounds/groups die
      # with it) and the second attempt opens a fresh one — the same
      # moment usually opens fine, the refusal was the stale device,
      # not the route.
      private def recycle_engine : Nil
        if (eng = @engine)
          @engine = nil
          @groups.clear
          begin
            eng.stop_all
          rescue ex : MinAudio::Error
          end
          begin
            eng.close
          rescue ex : MinAudio::Error
          end
        end
      end

      # Runner surface (Audio.reset_device): drop the engine and the
      # failure cooldown — the next play opens a fresh device even when
      # the previous open failed moments ago (the wake-and-ring caller
      # resets right before starting the ring).
      def reset_device : Nil
        @lock.synchronize do
          @failed_at = nil
          recycle_engine
        end
      end

      # The locked play core (callers hold @lock): up to two attempts —
      # the current engine, then (after an error-triggered recycle) a
      # fresh one. Returns the sound id (0 = refused; reason in
      # Audio.last_error). `sample_id` binds the sound to its buffer
      # (release_sample stops dependents before freeing the PCM).
      private def play_locked(sample_id : Int32 = 0,
                              &make_sound : MinAudio::Engine -> MinAudio::Sound) : Int32
        2.times do |attempt|
          unless (eng = engine)
            SystemPorts::Audio.last_error ||= "engine unavailable"
            puts "[audio] play refused: #{SystemPorts::Audio.last_error}"
            return 0
          end
          begin
            sound = make_sound.call(eng)
            id = register(sound, sample_id)
            SystemPorts::Audio.last_error = nil
            return id
          rescue ex : MinAudio::Error
            SystemPorts::Audio.last_error = ex.message.to_s
            puts "[audio] play attempt #{attempt} failed " \
                 "(#{ex.message}) — recycling engine"
            recycle_engine
          end
        end
        0
      end

      # The named bus, created on first use (nil = the master group).
      private def group_for(name : String?) : MinAudio::SoundGroup?
        return nil unless name
        eng = engine
        return nil unless eng
        @groups[name] ||= eng.group
      end

      # Register a started sound under a fresh id (locked by callers).
      private def register(sound : MinAudio::Sound,
                           sample_id : Int32 = 0) : Int32
        id = @next_id
        @next_id += 1
        @sounds[id] = sound
        @sample_of[id] = sample_id if sample_id > 0
        # Reap finished one-shots so long sessions don't accumulate.
        reap_locked
        id
      end

      private def reap_locked : Nil
        # Hash#reject! returns self (the SURVIVORS) — collecting the
        # doomed entries first is the only correct shape here. Close
        # them explicitly (deterministic ma_sound_uninit instead of GC
        # finalizers); Sound#close is idempotent.
        doomed = @sounds.select { |_, s| s.closed? || (!s.looping? && s.at_end?) }
        return if doomed.empty?
        doomed.each_key do |sid|
          @sounds.delete(sid)
          @sample_of.delete(sid)
        end
        doomed.each_value(&.close)
      end

      def play(path : String, volume : Float32, loop : Bool) : Int32
        play(path, volume, loop, false, nil)
      end

      def play(path : String, volume : Float32, loop : Bool,
               stream : Bool, bus : String?) : Int32
        @lock.synchronize do
          play_locked do |eng|
            eng.play(path, volume: volume, loop: loop,
              stream: stream, group: group_for(bus))
          end
        end
      end

      # Samples decode headless (ma_decoder only) — no playback device
      # is opened until something actually plays, so sample loading
      # works on machines without an output device too.
      def load_sample(path : String) : Int32
        @lock.synchronize do
          register_sample(MinAudio::AudioBuffer.from_file(path))
        end
      rescue ex : MinAudio::Error
        SystemPorts::Audio.last_error = ex.message.to_s
        puts "[audio] load_sample #{path.inspect} failed: #{ex.message}"
        0
      end

      def load_sample_bytes(data : Bytes) : Int32
        @lock.synchronize do
          register_sample(MinAudio::AudioBuffer.from_memory(data))
        end
      rescue ex : MinAudio::Error
        SystemPorts::Audio.last_error = ex.message.to_s
        puts "[audio] load_sample(bytes) failed: #{ex.message}"
        0
      end

      def play_sample(sid : Int32, volume : Float32, loop : Bool,
                      bus : String?) : Int32
        @lock.synchronize do
          buffer = @samples[sid]?
          unless buffer
            SystemPorts::Audio.last_error ||= "unknown sample id #{sid}"
            return 0
          end
          play_locked(sid) do |eng|
            sound = eng.sound(buffer, group: group_for(bus))
            sound.looping = true if loop
            sound.volume = volume unless volume == 1.0f32
            sound.start
            sound
          end
        end
      end

      def release_sample(sid : Int32) : Nil
        @lock.synchronize do
          buffer = @samples.delete(sid)
          next unless buffer
          # Stop and uninit every voice playing through the buffer
          # before freeing its memory (a live Sound reading freed PCM
          # would crash the audio thread). Collect first — mutating a
          # Hash inside #each is undefined in Crystal.
          doomed = @sample_of.select { |_, sample_id| sample_id == sid }
          doomed.each_key do |sound_id|
            if (s = @sounds.delete(sound_id))
              s.stop rescue nil
              s.close
            end
            @sample_of.delete(sound_id)
          end
          buffer.close
        end
      end

      def set_volume(id : Int32, volume : Float32) : Nil
        @lock.synchronize { @sounds[id]?.try(&.volume = volume) }
      end

      # ma_sound_stop keeps the cursor — start replays from it, i.e.
      # this is a real pause, not a reset.
      def pause(id : Int32) : Nil
        @lock.synchronize { @sounds[id]?.try { |s| s.stop rescue nil } }
      end

      def resume(id : Int32) : Nil
        @lock.synchronize { @sounds[id]?.try { |s| s.start rescue nil } }
      end

      def stop(id : Int32) : Nil
        @lock.synchronize do
          if (s = @sounds.delete(id))
            s.stop rescue nil
            s.close
          end
          @sample_of.delete(id)
        end
      end

      # The natural poll point for fire-and-forget sounds — reaping
      # here keeps @sounds bounded even when nothing new is played for
      # a long time.
      def playing?(id : Int32) : Bool
        @lock.synchronize do
          reap_locked
          @sounds[id]?.try(&.playing?) || false
        end
      end

      def cursor(id : Int32) : Float32
        @lock.synchronize { @sounds[id]?.try(&.cursor) || 0.0f32 }
      end

      def length(id : Int32) : Float32
        @lock.synchronize { @sounds[id]?.try(&.length) || 0.0f32 }
      end

      def bus_volume(name : String, volume : Float32) : Nil
        @lock.synchronize { group_for(name).try(&.volume = volume) }
      end

      def bus_paused(name : String, paused : Bool) : Nil
        @lock.synchronize do
          group_for(name).try { |g| paused ? g.stop : g.start }
        end
      end

      def bus_stop(name : String) : Nil
        @lock.synchronize { group_for(name).try(&.stop) }
      end

      def master_volume(volume : Float32) : Nil
        @lock.synchronize { engine.try(&.volume = volume) }
      end

      def pause_all : Nil
        @lock.synchronize { engine.try(&.pause) }
      end

      def resume_all : Nil
        @lock.synchronize { engine.try(&.resume) }
      end

      def stop_all : Nil
        @lock.synchronize do
          @sounds.each_value do |s|
            s.stop rescue nil
            s.close
          end
          @sounds.clear
          @sample_of.clear
        end
      end

      private def register_sample(buffer : MinAudio::AudioBuffer) : Int32
        sid = @next_sample_id
        @next_sample_id += 1
        @samples[sid] = buffer
        SystemPorts::Audio.last_error = nil
        sid
      end
    end

    # ── The Java backend (Android) ──────────────────────────────────────
    #
    # Every sound is a platform MediaPlayer in the EguiCrActivity pool
    # (see the audioPlay statics there, JNI-exposed by sokol_shim's
    # egui_cr_android_audio_*). Nothing of miniaudio/AAudio/OpenSL in
    # the playback path — the vendor quirks the MinAudio engine fights
    # (silent AAudio streams, background device teardown, dead-engine
    # recycling) simply don't exist here: MediaPlayer is what system
    # apps play through, and per-sound instances need no device
    # recovery at all (a finished or errored player releases itself;
    # the next play makes a fresh one).
    #
    # The full Runner surface maps like this:
    # - play/play_sample → pool id (0 = refused, Audio.last_error from
    #   the Java side); the alarm_stream lane picks USAGE_ALARM vs
    #   USAGE_MEDIA at play time (MediaPlayer has per-player
    #   attributes, no engine-wide lane to pin at open).
    # - samples: MediaPlayer has no in-memory reuse, so load_sample
    #   just records the path (bytes → a temp file in /tmp) and
    #   play_sample starts a fresh player per voice — honest overlaid
    #   replays, slightly heavier than ma_sound voices.
    # - volume math stays in Crystal: effective = base × bus × master,
    #   pushed down on play, set_volume, bus_volume and master_volume.
    # - buses: Crystal-side name → live ids map; pause/stop walk it.
    # - reset_device: nothing to recover — players are per-sound and
    #   self-releasing; the next play is always a fresh instance.
    {% if flag?(:android) %}
    class JavaAudioRunner
      include SystemPorts::Audio::Runner

      lib LibJavaAudio
        fun audio_play = egui_cr_android_audio_play(path : UInt8*,
          loop : Int32, usage : Int32) : Int32
        fun audio_stop = egui_cr_android_audio_stop(id : Int32) : Void
        fun audio_stop_all = egui_cr_android_audio_stop_all : Void
        fun audio_set_volume = egui_cr_android_audio_set_volume(id : Int32,
          v : Float32) : Void
        fun audio_pause = egui_cr_android_audio_pause(id : Int32) : Void
        fun audio_resume = egui_cr_android_audio_resume(id : Int32) : Void
        fun audio_playing = egui_cr_android_audio_playing(id : Int32) : Int32
        fun audio_cursor = egui_cr_android_audio_cursor(id : Int32) : Int32
        fun audio_length = egui_cr_android_audio_length(id : Int32) : Int32
        fun audio_last_error = egui_cr_android_audio_last_error : UInt8*
        fun mem_free = egui_cr_mem_free(p : Void*) : Void
      end

      # Per-id playback record: the Crystal-side volume bookkeeping.
      private record Play, volume : Float32, bus : String?, looping : Bool

      # A loaded sample: the source path (decoded by MediaPlayer per
      # voice), temp file to delete on release (load_sample_bytes).
      private record Sample, path : String, temp : Bool

      @sounds = {} of Int32 => Play
      @samples = {} of Int32 => Sample
      @buses = {} of String => Float32
      @master = 1.0f32
      @next_sample_id = 1
      @lock = Thread::Mutex.new

      # The last Java-side refusal (sAudioLastError), into the port's
      # diagnosable last_error.
      private def pull_error : String?
        if (ptr = LibJavaAudio.audio_last_error)
          err = String.new(ptr)
          LibJavaAudio.mem_free(ptr.as(Void*))
          SystemPorts::Audio.last_error = err
          err
        else
          SystemPorts::Audio.last_error = nil
          nil
        end
      end

      # The effective volume pushed to the player: base × bus × master.
      private def push_volume(id : Int32, play : Play) : Nil
        bus_v = play.bus.try { |b| @buses[b]? } || 1.0f32
        LibJavaAudio.audio_set_volume(id, play.volume * bus_v * @master)
      end

      private def play_locked(path : String, volume : Float32,
                              loop : Bool, bus : String?) : Int32
        t0 = Time.instant
        id = LibJavaAudio.audio_play(path, loop ? 1 : 0,
          SystemPorts::Audio.alarm_stream? ? 1 : 0)
        puts "[audio] java play #{id > 0 ? "id=#{id}" : "REFUSED"} in " \
             "#{(Time.instant - t0).total_milliseconds.round} ms " \
             "(#{File.basename(path)})"
        if id > 0
          play = Play.new(volume, bus, loop)
          @sounds[id] = play
          push_volume(id, play)
          pull_error
        else
          pull_error
          puts "[audio] java play refused: #{SystemPorts::Audio.last_error}"
        end
        id
      end

      def play(path : String, volume : Float32, loop : Bool) : Int32
        play(path, volume, loop, true, nil)
      end

      def play(path : String, volume : Float32, loop : Bool,
               stream : Bool, bus : String?) : Int32
        # MediaPlayer decodes in chunks — every play streams, whether
        # the caller asked for it or not (no up-front decode spike).
        @lock.synchronize { play_locked(path, volume, loop, bus) }
      end

      def load_sample(path : String) : Int32
        @lock.synchronize do
          unless File.exists?(path)
            SystemPorts::Audio.last_error = "файл не найден: #{path}"
            return 0
          end
          sid = @next_sample_id
          @next_sample_id += 1
          @samples[sid] = Sample.new(path, temp: false)
          SystemPorts::Audio.last_error = nil
          sid
        end
      end

      def load_sample_bytes(data : Bytes) : Int32
        # MediaPlayer eats only sources, not raw memory — the bytes go
        # through a temp file, deleted on release_sample.
        @lock.synchronize do
          begin
            tf = File.tempfile("egui_audio", ".mp3")
            tf.write(data)
            tf.flush
            sid = @next_sample_id
            @next_sample_id += 1
            @samples[sid] = Sample.new(tf.path, temp: true)
            SystemPorts::Audio.last_error = nil
            sid
          rescue ex : IO::Error | File::Error
            SystemPorts::Audio.last_error = "temp file: #{ex.message}"
            0
          end
        end
      end

      def play_sample(sid : Int32, volume : Float32, loop : Bool,
                      bus : String?) : Int32
        @lock.synchronize do
          sample = @samples[sid]?
          unless sample
            SystemPorts::Audio.last_error ||= "unknown sample id #{sid}"
            return 0
          end
          play_locked(sample.path, volume, loop, bus)
        end
      end

      def release_sample(sid : Int32) : Nil
        @lock.synchronize do
          if (sample = @samples.delete(sid)) && sample.temp
            File.delete(sample.path) rescue nil
          end
        end
      end

      def set_volume(id : Int32, volume : Float32) : Nil
        @lock.synchronize do
          if (play = @sounds[id]?)
            play = Play.new(volume, play.bus, play.looping)
            @sounds[id] = play
            push_volume(id, play)
          end
        end
      end

      def pause(id : Int32) : Nil
        @lock.synchronize { LibJavaAudio.audio_pause(id) }
      end

      def resume(id : Int32) : Nil
        @lock.synchronize { LibJavaAudio.audio_resume(id) }
      end

      def stop(id : Int32) : Nil
        @lock.synchronize do
          LibJavaAudio.audio_stop(id)
          @sounds.delete(id)
        end
      end

      # In-flight semantics (see audioPlaying on the Java side): true
      # while the player lives in the pool and isn't paused — including
      # the async-prepare window, so `play → playing?` holds from the
      # first frame (the app drives its STOP-icon state off this and
      # clears it on the first false).
      def playing?(id : Int32) : Bool
        LibJavaAudio.audio_playing(id) == 1
      end

      def cursor(id : Int32) : Float32
        ms = LibJavaAudio.audio_cursor(id)
        ms > 0 ? ms / 1000.0f32 : 0.0f32
      end

      def length(id : Int32) : Float32
        ms = LibJavaAudio.audio_length(id)
        ms > 0 ? ms / 1000.0f32 : 0.0f32
      end

      def bus_volume(name : String, volume : Float32) : Nil
        @lock.synchronize do
          @buses[name] = volume
          @sounds.each do |id, play|
            push_volume(id, play) if play.bus == name
          end
        end
      end

      def bus_paused(name : String, paused : Bool) : Nil
        @lock.synchronize do
          @sounds.each do |id, play|
            if play.bus == name
              paused ? LibJavaAudio.audio_pause(id) : LibJavaAudio.audio_resume(id)
            end
          end
        end
      end

      def bus_stop(name : String) : Nil
        @lock.synchronize do
          # Collect first — mutating a Hash inside #each is undefined
          # in Crystal (same shape as the minaudio runner's reap).
          doomed = @sounds.select { |_, play| play.bus == name }
          doomed.each_key do |id|
            LibJavaAudio.audio_stop(id)
            @sounds.delete(id)
          end
        end
      end

      def master_volume(volume : Float32) : Nil
        @lock.synchronize do
          @master = volume
          @sounds.each { |id, play| push_volume(id, play) }
        end
      end

      def pause_all : Nil
        @lock.synchronize { @sounds.each_key { |id| LibJavaAudio.audio_pause(id) } }
      end

      def resume_all : Nil
        @lock.synchronize { @sounds.each_key { |id| LibJavaAudio.audio_resume(id) } }
      end

      def stop_all : Nil
        @lock.synchronize do
          LibJavaAudio.audio_stop_all
          @sounds.clear
        end
      end

      # Nothing to recover: no shared device exists — per-sound players
      # release themselves and every play builds a fresh instance.
      def reset_device : Nil
      end
    end
    {% end %}

    # Microphone runner over MinAudio::Capture (ma_device + C ring:
    # the audio-thread callback never enters Crystal). Pull model —
    # read() is called from the frame loop, never blocks.
    #
    # On Android the RECORD_AUDIO gate mirrors the camera port: open
    # checks the permission through the JNI helper and requests it when
    # not yet granted; the first open returns 0 with a "requested — try
    # again" error, the next one (after the user answers the dialog)
    # succeeds.
    class MicRunner
      include SystemPorts::Microphone::Runner

      @captures = {} of Int32 => MinAudio::Capture
      @next_id = 1
      @lock = Thread::Mutex.new

      # egui_cr_mic_perm/egui_cr_mic_perm_request: the Android JNI
      # helpers (EguiCrActivity) and the macOS AVFoundation helpers
      # (sokol_shim.c) share the C names and the 1/0/-1 protocol. The
      # symbols live in libegui_cr_sokol — on macOS the gate compiles in
      # only when the sokol backend is part of the program, so headless
      # audio consumers (no window, no shim) still link; Android always
      # links the shim with the APK.
      {% if flag?(:android) || (flag?(:darwin) && !flag?(:ios) && @top_level.has_constant?("Egui::Driver::Sokol")) %}
        lib LibMicPerm
          fun perm = egui_cr_mic_perm : Int32
          fun perm_request = egui_cr_mic_perm_request : Void
        end
      {% end %}
      # The platform permission gate (no-op where TCC doesn't exist —
      # Windows/Linux desktops, and macOS builds without the sokol
      # backend). 1 granted / 0 not decided yet (request it; the first
      # open reports "try again" while the dialog is up) / -1 denied.
      # macOS: the request is a no-op for bare binaries — TCC would
      # abort the process — and the status carries the make_audio_app.sh
      # hint instead.
      private def permission_ok? : Bool
        {% if flag?(:android) || (flag?(:darwin) && !flag?(:ios) && @top_level.has_constant?("Egui::Driver::Sokol")) %}
          case LibMicPerm.perm
          when 1
            true
          when 0
            LibMicPerm.perm_request
            SystemPorts::Microphone.last_error =
              "разрешение микрофона запрошено — разрешите и нажмите снова " \
              "(macOS без бандла: scripts/make_audio_app.sh)"
            false
          else
            SystemPorts::Microphone.last_error =
              "микрофон запрещён (системные настройки → Конфиденциальность)"
            false
          end
        {% else %}
          true
        {% end %}
      end

      def open(sample_rate : Int32, channels : Int32,
               ring_frames : Int32) : Int32
        return 0 unless permission_ok?
        backends =
          {% if flag?(:android) %}
            [LibMinAudio::BACKEND_OPENSL, LibMinAudio::BACKEND_AAUDIO]
          {% else %}
            nil
          {% end %}
        cap = MinAudio::Capture.new(sample_rate: sample_rate,
          channels: channels, ring_frames: ring_frames, backends: backends)
        cap.start
        @lock.synchronize do
          id = @next_id
          @next_id += 1
          @captures[id] = cap
          SystemPorts::Microphone.last_error = nil
          id
        end
      rescue ex : MinAudio::Error
        SystemPorts::Microphone.last_error = ex.message.to_s
        puts "[audio] mic open failed: #{ex.message}"
        0
      end

      def read(id : Int32, buf : Bytes) : Int32
        @lock.synchronize { @captures[id]?.try(&.read(buf)) } || 0
      end

      def available_frames(id : Int32) : UInt64
        @lock.synchronize { @captures[id]?.try(&.available_frames) } || 0u64
      end

      def start(id : Int32) : Nil
        @lock.synchronize { @captures[id]?.try { |c| c.start rescue nil } }
      end

      def stop(id : Int32) : Nil
        @lock.synchronize { @captures[id]?.try { |c| c.stop rescue nil } }
      end

      def close(id : Int32) : Nil
        cap = @lock.synchronize { @captures.delete(id) }
        return unless cap
        cap.stop rescue nil
        cap.close
      end
    end

    # Installed at require time. DIAGNOSTIC BUILD (2025-12-07): the
    # Java (MediaPlayer) backend is installed as the primary runner to
    # rerun the background-alarm freeze repro with the prepareAsync
    # hardening in place. The miniaudio runner passed the full
    # background-ring scenario (2025-12-07 14:41, soft alarm in
    # background rang, process survived); the earlier FrameStuck crash
    # died in the RENDER path (destroyed-Surface FenceMonitor abort),
    # not audio — this build is to confirm the Java backend is clean
    # under the same scenario. To go back: AudioRunner.new below.
    SystemPorts::Audio.use(AudioRunner.new)
    SystemPorts::Microphone.use(MicRunner.new)
  end
end
