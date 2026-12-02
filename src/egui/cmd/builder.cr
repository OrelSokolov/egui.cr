# Builders — the cross-platform compile/link/pack pipelines behind
# `octo build`. Each subclass turns one octo.yml project into one
# artifact:
#
#   HostBuilder     → bin/<name>            (desktop, current OS)
#   AndroidBuilder  → builds/<name>.apk     (src/egui/cmd/android.cr)
#   IosBuilder      → builds/<name>.app     (src/egui/cmd/ios.cr)
#
# The framework checkout (backend/, vendor/, etc/, templates/) is
# resolved once here: octo.yml `framework:` when set, otherwise the
# checkout that owns this compiled octo binary. The apps themselves
# resolve `require "egui/..."` through the CRYSTAL_PATH the builders
# pass to the child crystal (framework src/ first, then the project's
# lib/ for other shard deps, then the host stdlib) — plain `crystal
# build` from a fresh checkout does not find the framework on its own.

require "./config"

module Egui
  module Cmd
    # The checkout owning this octo binary: src/egui/cmd → repo root.
    FRAMEWORK_ROOT = File.expand_path({{ __DIR__ }} + "/../../..")

    abstract class Builder
      getter config : Config
      getter project_dir : String
      getter release : Bool
      getter framework_dir : String

      def initialize(@config : Config, @release : Bool = false,
                     @project_dir : String = Dir.current)
        fw = @config.framework || FRAMEWORK_ROOT
        @framework_dir = File.expand_path(fw, @project_dir)
        unless File.file?(File.join(@framework_dir, "backend", "sokol_shim.c"))
          raise "framework not found at #{@framework_dir} (octo.yml framework:) — expected the egui.cr checkout"
        end
      end

      # Build the artifact; returns its path.
      abstract def build : String

      # Platform subdir under <project>/build (all intermediates).
      def build_root : String
        File.join(project_dir, "build")
      end

      # The CRYSTAL_PATH for child crystal processes: framework src/
      # (so `require "egui/..."` resolves), framework lib/ (the
      # framework's own shard deps — highlight_cr, freetype-cr, …),
      # "lib" (the project's shard deps, cwd-relative), then whatever
      # the host crystal reports (its stdlib). `crystal env` prints
      # CRYSTAL_PATH=lib:<stdlib>.
      def crystal_path : String
        default = Cmd.capture(Cmd.crystal, "env")
          .each_line.find(&.starts_with?("CRYSTAL_PATH="))
          .try { |l| l.split('=', 2)[1] } || ""
        entries = [File.join(framework_dir, "src"),
                   File.join(framework_dir, "lib"), "lib"] +
                  default.split(':').reject { |e| e.empty? || e == "lib" }
        entries.uniq.join(':')
      end

      def output_root : String
        File.join(project_dir, "builds")
      end

      def entry_path : String
        File.join(project_dir, config.entry)
      end

      # Rebuild `obj` when `src` (or any of `deps` — headers/includes)
      # is newer; skips otherwise. Cache-friendly without a build system.
      # Rebuild `obj` when `src` (or any of `deps` — headers/includes)
      # is newer; skips otherwise. Cache-friendly without a build system.
      def stale?(obj : String, src : String, deps : Array(String) = [] of String) : Bool
        return true unless File.file?(obj)
        newest = ([src] + deps)
          .select { |f| File.file?(f) }
          .map { |f| File.info(f).modification_time }
          .max?
        newest.nil? || File.info(obj).modification_time < newest
      end

      # Renders an asset template (src/egui/cmd/assets) with __TOKEN__
      # substitution.
      def render_template(path : String, subs : Hash(String, String)) : String
        text = File.read(path)
        subs.each { |k, v| text = text.gsub("__#{k}__", v) }
        text
      end

      def assets_dir : String
        File.join(framework_dir, "src", "egui", "cmd", "assets")
      end
    end

    # Desktop build for the host OS — the plain `crystal build` path
    # with the framework's host link flags (the Rakefile's
    # build_examples set: the native shim archive + the
    # sokol_app/Cocoa frameworks on macOS, -Dexecution_context there
    # for the detached AppKit loop). A bare binary is the desktop
    # artifact on purpose (console stdio, no bundle ceremony).
    class HostBuilder < Builder
      def build : String
        bin_path = File.join(project_dir, "bin", config.name)
        Dir.mkdir_p(File.dirname(bin_path))

        native = File.join(framework_dir, "lib", "libegui_cr_sokol.a")
        unless File.file?(native)
          Cmd.log("no #{native} — running rake build:native in the framework")
          Cmd.run("rake", "build:native", cwd: framework_dir)
        end

        args = ["build"]
        args << "--release" if release
        args << "-Dexecution_context" if macos?
        args << "-o" << bin_path << config.entry
        args << "--link-flags" << host_link_flags

        Cmd.run_args(Cmd.crystal, args, cwd: project_dir,
                     env: {"CRYSTAL_PATH" => crystal_path})
        bin_path
      end

      private def macos? : Bool
        {{ flag?(:darwin) }}
      end

      private def host_link_flags : String
        flags = [File.join(framework_dir, "lib", "libegui_cr_sokol.a"),
                 "-L#{File.join(framework_dir, "lib")}"]
        if macos?
          # The Rakefile's darwin set (metal default — see METAL.md):
          # Cocoa (sokol_app), the render backend framework (Metal +
          # CoreVideo; BACKEND=gl opts back to OpenGL), the camera
          # section's AVFoundation/CoreMedia, IOKit; /opt/homebrew/lib
          # covers the optional freetype accelerator's -L.
          metal = (ENV["BACKEND"]? || "metal").downcase != "gl"
          flags << "-L/opt/homebrew/lib" <<
                   "-framework Cocoa" <<
                   (metal ? "-framework Metal" : "-framework OpenGL") <<
                   "-framework QuartzCore" << "-framework AVFoundation" <<
                   "-framework CoreMedia" << "-framework IOKit"
          flags << "-framework CoreVideo" if metal
        end
        flags.join(" ")
      end
    end
  end
end
