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
  end
end
