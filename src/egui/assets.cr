# Compile-time asset embedding. A RELEASE binary must not depend on
# files living next to it: an installed Android/iOS app has no project
# tree around the executable, and the sandbox of a release Android
# build is not even reachable for an asset push (`run-as` needs a
# debuggable package). The app registers its exml/ecss (any text
# asset) at compile time; `read_file` in a macro resolves relative to
# the COMPILER'S CWD (not this file), so build the path from `__DIR__`
# — deterministic no matter which directory the build runs from:
#
#   # in the app's source, e.g. src/ui/app.cr → ../../assets/…
#   Egui::Assets.embed "quick_sync.exml", {{ read_file("#{__DIR__}/../../assets/quick_sync.exml") }}
#   Egui::Assets.embed "quick_sync.ecss", {{ read_file("#{__DIR__}/../../assets/quick_sync.ecss") }}
#
# `embed` inlines the content into the binary in RELEASE builds and in
# every Android build (debug or not — the device has no file tree);
# in desktop debug it is a no-op, so the edit-restart dev loop keeps
# reading the live file with no rebuild on every exml touch.
#
# Lookup (Assets.read?) prefers the file on disk (live edits and
# env-style asset-root overrides still win) and falls back to the
# embedded copy, matched by the full path OR by basename — an app on
# Android passes its sandbox path (files/assets/quick_sync.exml)
# while the embed key is whatever the app chose, so basename matching
# keeps both spellings working. Exml::Document.load and
# Ecss::Session route through here: an embedded asset simply keeps
# working when the file is absent, instead of the loader raising
# before the first frame ever renders.
#
# Android additionally packs <project>/assets into the APK and extracts
# them into the data dir at boot (Egui::Assets.unpack) — in two passes:
# small files before the window (the first frame never waits on a
# model), large ones behind the first frame under a progress overlay
# (see #unpack / #show_overlay). A restart with a valid stamp does
# nothing: the index carries each file's sha1 + size, so the check is
# a stat, not a byte compare.

require "file_utils"
require "digest"

module Egui
  module Assets
    EMBED = {} of String => String

    # Register a compile-time-inlined asset; no-op in a debug build on
    # the dev desktop (the disk file is the live source of truth
    # there). Android carries the copy in EVERY build mode — a device
    # never sees the project's file tree, debug included (the
    # edit-restart loop there goes through a rebuild + reinstall
    # anyway, so the copy cannot go stale behind the developer's back).
    macro embed(key, content)
      {% if flag?(:release) || flag?(:android) %}
        Egui::Assets::EMBED[{{ key }}] = {{ content }}
      {% end %}
    end

    def self.read?(path : String) : String?
      if File.file?(path)
        begin
          return File.read(path)
        rescue
          # unreadable (permissions) — fall through to the embedded copy
        end
      end
      EMBED[path]? || EMBED[File.basename(path)]? || apk_read_fallback(path)
    end

    def self.read!(path : String) : String
      read?(path) ||
        raise "asset not found: #{path} — not on disk and not embedded (Egui::Assets.embed)"
    end

    # ---- packaged assets (octo asset_stage) --------------------------
    # Every builder packs <project>/assets into its artifact next to
    # OCTO_ASSET_INDEX (the per-file manifest — the NDK AAssetManager
    # cannot enumerate directories): aapt -A on Android, a copy inside
    # the .app on iOS, a copy next to the binary on the desktop. The
    # resolution order below is the single contract apps use — no
    # per-app asset_path hand-rolling:
    #   1. EGUI_ASSETS env root (mockups / dev overrides)
    #   2. the platform canonical dir (see dir)
    #   3. Assets.read? (disk path or compile-time embedded copy)
    ASSET_INDEX = "OCTO_ASSET_INDEX"

    # The canonical packaged-assets directory for the platform: the
    # Android sandbox data dir (unpack extracts there) or the exe dir
    # on the rest (the artifact carries the assets copy beside it).
    def self.dir : String
      {% if flag?(:android) %}
        File.join(SystemPorts::UserDirs.data, "assets")
      {% else %}
        File.join(File.dirname(Process.executable_path || PROGRAM_NAME),
                  "assets")
      {% end %}
    end

    # Best-effort file path for a packaged asset; nil when neither the
    # env root nor the canonical dir carries it (the caller decides
    # whether the embedded fallback via read? is enough).
    def self.path(name : String) : String?
      if (env = ENV["EGUI_ASSETS"]?) && File.directory?(env)
        p = File.join(env, name)
        return p if File.file?(p)
      end
      p = File.join(dir, name)
      return p if File.file?(p)
      nil
    end

    # ---- the Android extractor's platform-neutral half ----------------
    # Pure functions over the index and the data dir, so the spec suite
    # drives them on the desktop without an AAssetManager.

    # Files above this size skip the boot pass: the window comes up
    # first, they unpack in the background under a progress overlay.
    # The first frame needs none of them (markup is embedded, fonts are
    # compiled in); the consumers that do need a path (a native model
    # loader) wait for the file — voicenotes' Stt already does.
    ESSENTIAL_MAX = 1_048_576_i64

    # Stamp in the assets dir: the index text of the last COMPLETE
    # unpack. A restart compares it plus per-file sizes (stat only) —
    # the old extractor byte-compared every file, hundreds of MB of I/O
    # before the first frame on every launch.
    STAMP = ".octo_assets_v1"

    # The BackgroundTasks id of the deferred pass (the overlay reads it).
    TASK_ID = "assets-unpack"

    # One index line: `<sha1> <size> <rel>` (octo writes it at stage
    # time — the content identity lets a copy be validated without
    # reading the APK). A legacy bare `<rel>` line has size -1 / no
    # digest: the Android boot pass asks the APK for the size.
    record Entry, rel : String, size : Int64, sha1 : String?

    def self.parse_index(text : String) : Array(Entry)
      entries = [] of Entry
      text.each_line do |line|
        line = line.strip
        next if line.empty?
        parts = line.split(' ', 3)
        sha = parts[0]? || ""
        if parts.size == 3 && sha.size == 40 &&
           sha.each_byte.all? { |b| b < 0x80 && b.chr.hex? } &&
           (size = parts[1].to_i64?)
          entries << Entry.new(parts[2], size, sha.downcase)
        else
          entries << Entry.new(line, -1_i64, nil)
        end
      end
      entries
    end

    # Chunked SHA-1 of a file (models run to hundreds of MB — no
    # whole-file String).
    def self.file_sha1(path : String) : String
      digest = Digest::SHA1.new
      File.open(path) do |f|
        buf = Bytes.new(1 << 20)
        while (n = f.read(buf)) > 0
          digest.update(buf[0, n])
        end
      end
      digest.final.hexstring
    end

    # The unpacked copy of `e` is current: same size and (when the
    # index carries one) same digest.
    def self.copy_current?(e : Entry, root : String) : Bool
      path = File.join(root, e.rel)
      return false unless File.file?(path) && File.size(path) == e.size
      (sha = e.sha1) ? file_sha1(path) == sha : true
    end

    # The restart shortcut: the stamp equals the current index text
    # (same build → same files) AND every listed file is on disk with
    # the listed size. Stats only.
    def self.stamp_fresh?(index_text : String, entries : Array(Entry),
                          root : String) : Bool
      stamp = File.join(root, STAMP)
      return false unless File.file?(stamp)
      return false unless File.read(stamp) == index_text
      entries.all? do |e|
        p = File.join(root, e.rel)
        File.file?(p) && File.size(p) == e.size
      end
    end

    def self.write_stamp(root : String, index_text : String) : Nil
      File.write(File.join(root, STAMP), index_text)
    end

    # Extract one entry into `root` from `read` (nil = the source has
    # no such file); a current copy is kept. True when written.
    def self.extract(e : Entry, root : String, &read : String -> Bytes?) : Bool
      return false if copy_current?(e, root)
      bytes = read.call(e.rel)
      unless bytes
        log("egui: apk assets: #{e.rel} read failed")
        return false
      end
      dst = File.join(root, e.rel)
      FileUtils.mkdir_p(File.dirname(dst))
      File.write(dst, bytes)
      true
    end

    {% if flag?(:android) %}
      lib ApkBridge
        fun aasset_size = egui_cr_aasset_size(path : LibC::Char*) : LibC::Long
        fun aasset_read = egui_cr_aasset_read(path : LibC::Char*,
                                              buf : Void*, len : LibC::Long) : LibC::Int
      end

      # Boot-time diagnostics go straight to logcat (tag egui_cr): the
      # stderr → egui_cr_io pipe is installed on the loop thread, which
      # starts AFTER the essential pass — a stderr line from boot is lost.
      private def self.log(msg : String) : Nil
        egui_android_log(msg)
      end

      @@pending = [] of Entry                 # heavy entries of the deferred pass
      @@index_text = ""                       # the stamp-to-be
      @@entries = [] of Entry                 # the whole index (the stamp check)
      @@by_name = {} of String => String      # basename → rel (read? fallback)
      @@started = false
      @@mutex = Thread::Mutex.new

      # Heavy files still waiting for the background pass.
      def self.pending? : Bool
        @@mutex.synchronize { !@@pending.empty? }
      end

      # A whole packed asset (nil — missing / short read).
      def self.apk_read(rel : String) : Bytes?
        n = ApkBridge.aasset_size(rel)
        return nil if n <= 0
        buf = Slice(UInt8).new(n.to_i)
        return nil unless ApkBridge.aasset_read(rel, buf, n) == 0
        buf
      end

      # read?'s last resort: the asset is packed but not yet unpacked
      # (the deferred pass runs behind the first frame) — stream it from
      # the APK by its index name.
      private def self.apk_read_fallback(path : String) : String?
        rel = @@mutex.synchronize { @@by_name[File.basename(path)]? }
        rel ? apk_read(rel).try { |b| String.new(b) } : nil
      end

      # APK assets → the data dir, in two passes. ESSENTIAL files (up to
      # ESSENTIAL_MAX: the index, markup, small graphics) extract here,
      # before the window exists — milliseconds. HEAVY files (models,
      # media) are deferred: the window comes up first, the driver starts
      # #unpack_pending behind the first frame and shows the progress
      # overlay (see #show_overlay). A restart with a valid stamp does
      # nothing at all. Every step goes to logcat (tag egui_cr) so a
      # silent no-op can't hide the failure.
      def self.unpack : Nil
        n = ApkBridge.aasset_size(ASSET_INDEX)
        if n <= 0
          log("egui: apk assets: no #{ASSET_INDEX} (size=#{n}) — " \
              "nothing packed or no asset manager")
          return
        end
        idx = Slice(UInt8).new(n.to_i)
        unless ApkBridge.aasset_read(ASSET_INDEX, idx, n) == 0
          log("egui: apk assets: index read failed")
          return
        end
        text = String.new(idx)
        entries = parse_index(text).map do |e|
          e.size < 0 ? Entry.new(e.rel, {ApkBridge.aasset_size(e.rel), 0_i64}.max, e.sha1) : e
        end
        read = ->(rel : String) { apk_read(rel) }
        @@mutex.synchronize do
          @@index_text = text
          @@entries = entries
          @@by_name = {} of String => String
          entries.each { |e| @@by_name[File.basename(e.rel)] = e.rel }
        end
        root = dir
        if stamp_fresh?(text, entries, root)
          log("egui: apk assets: stamp ok (#{entries.size} files kept)")
          return
        end
        extracted = 0
        kept = 0
        heavy = [] of Entry
        entries.each do |e|
          if e.size > ESSENTIAL_MAX
            heavy << e
          elsif extract(e, root, &read)
            extracted += 1
          else
            kept += 1
          end
        end
        if heavy.empty?
          write_stamp(root, text)
          log("egui: apk assets → #{root} (#{extracted} extracted, #{kept} kept)")
        else
          mb = heavy.sum(&.size) // 1_048_576
          @@mutex.synchronize { @@pending = heavy }
          log("egui: apk assets → #{root} (#{extracted} extracted, #{kept} kept; " \
              "#{heavy.size} large files, #{mb} MB — deferred past the first frame)")
        end
      end

      # Start the deferred pass (the driver calls it once the ports are
      # installed). Idempotent; a no-op without pending entries.
      def self.unpack_pending : Nil
        go = @@mutex.synchronize do
          next false if @@started || @@pending.empty?
          @@started = true
          true
        end
        return unless go
        Egui::Background.fire("assets-unpack") do
          begin
            unpack_pending_body
          rescue ex
            log("egui: apk assets: deferred pass crashed: #{ex}")
          end
        end
      end

      # The job-thread body: extract the heavy entries, report progress
      # into BackgroundTasks (the overlay + the Android surface read
      # it), stamp the dir when everything is in place, wake the loop.
      # The surface is best-effort: a refused (or broken) JNI start must
      # not cost the stamp — the files are the point.
      private def self.unpack_pending_body : Nil
        heavy, text = @@mutex.synchronize { {@@pending.dup, @@index_text} }
        root = dir
        read = ->(rel : String) { apk_read(rel) }
        total = heavy.sum(&.size)
        surface = true
        begin
          Egui::SystemPorts::BackgroundTasks.start(TASK_ID, "Распаковка файлов", total)
        rescue ex
          surface = false
          log("egui: apk assets: surface unavailable: #{ex}")
        end
        done = 0_i64
        failures = 0
        heavy.each do |e|
          begin
            extract(e, root, &read)
          rescue ex
            failures += 1
            log("egui: apk assets: #{e.rel}: #{ex}")
          end
          done += e.size
          if surface
            begin
              Egui::SystemPorts::BackgroundTasks.report(TASK_ID, done, total)
            rescue
              surface = false
            end
          end
        end
        @@mutex.synchronize { @@pending.clear }
        if failures.zero?
          write_stamp(root, text)
          log("egui: apk assets: deferred pass done " \
              "(#{heavy.size} files, #{total // 1_048_576} MB)")
        else
          log("egui: apk assets: deferred pass: #{failures} file(s) failed — no stamp")
        end
        if surface
          begin
            if failures.zero?
              Egui::SystemPorts::BackgroundTasks.finish(TASK_ID)
            else
              Egui::SystemPorts::BackgroundTasks.fail(TASK_ID, "#{failures} file(s) failed")
            end
          rescue
          end
        end
        Egui::Driver::Base.current.try(&.wake)
      end

      # Spec hygiene.
      def self.reset : Nil
        @@mutex.synchronize do
          @@pending.clear
          @@entries.clear
          @@by_name.clear
          @@index_text = ""
          @@started = false
        end
      end
    {% else %}
      # Not a container platform — the artifact already carries the
      # assets as plain files; nothing to extract.
      def self.unpack : Nil
      end

      def self.pending? : Bool
        false
      end

      def self.unpack_pending : Nil
      end

      private def self.apk_read_fallback(path : String) : String?
        nil
      end

      private def self.log(msg : String) : Nil
        STDERR.puts msg
      end
    {% end %}

    # The boot overlay: a dim over the app + a card «Готовлю
    # приложение…» with the unpack progress, drawn by the driver after
    # the app's frame while the deferred pass runs (platform-neutral:
    # it only reads the BackgroundTasks store). Input behind it is
    # swallowed (a Foreground blocker); the card is Middle, painted
    # after the dim.
    def self.show_overlay(ctx : Context) : Nil
      task = Egui::SystemPorts::BackgroundTasks.task(TASK_ID)
      return unless task && task.active?
      screen = ctx.input.screen_rect
      ctx.interact(Id.from("assets-overlay/block"), screen, Sense.click,
        LayerId.new(Order::Foreground, Id.from("assets-overlay")))
      prev = ctx.painter.layer
      ctx.painter.layer = Order::Middle
      ctx.painter.rect(screen, 0.0, Color32.new(0x11, 0x18, 0x27, 0xB3))
      ctx.painter.layer = prev
      w = {screen.width - 48.0, 320.0}.min
      pos = Pos2.new(screen.min.x + (screen.width - w) / 2.0, screen.center.y - 64.0)
      visuals = ctx.style.visuals
      ctx.area("assets-overlay", default_pos: pos, width: w) do |ui|
        ui.frame(fill: visuals.window_fill, stroke: visuals.window_stroke,
          rounding: 16.0, margin: Vec2.new(20.0, 18.0)) do |card|
          card.horizontal(wrap: false) do |row|
            row.add(Spinner.new(22.0))
            row.label("Готовлю приложение…")
          end
          card.label("Распаковка файлов: #{task.percent}%")
          card.add(ProgressBar.new(task.percent / 100.0))
        end
      end
      ctx.request_repaint
    end
  end
end
