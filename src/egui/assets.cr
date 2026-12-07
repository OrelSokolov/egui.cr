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

require "file_utils"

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
      EMBED[path]? || EMBED[File.basename(path)]?
    end

    def self.read!(path : String) : String
      read?(path) ||
        raise "asset not found: #{path} — not on disk and not embedded (Egui::Assets.embed)"
    end

    # ---- packaged assets (octo asset_stage) --------------------------
    # Every builder packs <project>/assets into its artifact next to
    # OCTO_ASSET_INDEX (the relative file list — the NDK AAssetManager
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

    {% if flag?(:android) %}
      lib ApkBridge
        fun aasset_size = egui_cr_aasset_size(path : LibC::Char*) : LibC::Long
        fun aasset_read = egui_cr_aasset_read(path : LibC::Char*,
                                              buf : Void*, len : LibC::Long) : LibC::Int
      end

      # APK assets → the data dir. Index-driven (see ASSET_INDEX) and
      # idempotent: a file byte-identical to the packed one is kept
      # (restart, incremental install), anything missing or different
      # is re-extracted from the current APK. Content, not size, is
      # the test — same-length edits (e.g. min="5"→min="1") must land
      # too. Every step logs to STDERR (→ logcat tag egui_cr_io) so a
      # silent no-op can't hide the failure.
      def self.unpack : Nil
        n = ApkBridge.aasset_size(ASSET_INDEX)
        if n <= 0
          STDERR.puts "egui: apk assets: no #{ASSET_INDEX} (size=#{n}) — " \
                      "nothing packed or no asset manager"
          return
        end
        idx = Slice(UInt8).new(n.to_i)
        unless ApkBridge.aasset_read(ASSET_INDEX, idx, n) == 0
          STDERR.puts "egui: apk assets: index read failed"
          return
        end
        root = dir
        extracted = 0
        kept = 0
        String.new(idx).each_line do |rel|
          dst = File.join(root, rel)
          size = ApkBridge.aasset_size(rel)
          STDERR.puts "egui: apk assets: #{rel} size=#{size}" if size <= 0
          next if size <= 0
          buf = Slice(UInt8).new(size.to_i)
          unless ApkBridge.aasset_read(rel, buf, size) == 0
            STDERR.puts "egui: apk assets: #{rel} read failed"
            next
          end
          if File.exists?(dst) && same_bytes?(dst, buf)
            kept += 1
            next # identical to the packed copy (restart)
          end
          FileUtils.mkdir_p(File.dirname(dst))
          File.write(dst, buf)
          extracted += 1
        end
        STDERR.puts "egui: apk assets → #{root} (#{extracted} extracted, #{kept} kept)"
      end

      # True when the file on disk is byte-identical to the packed
      # buffer (the disk copy goes into a scratch slice — buf holds the
      # packed content the caller may still compare against). Unreadable
      # files count as different — the re-extract surfaces the real
      # error.
      private def self.same_bytes?(path : String, buf : Slice(UInt8)) : Bool
        return false unless File.file?(path)
        return false if File.size(path) != buf.size
        disk = Slice(UInt8).new(buf.size)
        File.open(path) { |f| f.read(disk) }
        disk == buf
      rescue
        false
      end
    {% else %}
      # Not a container platform — the artifact already carries the
      # assets as plain files; nothing to extract.
      def self.unpack : Nil
      end
    {% end %}
  end
end
