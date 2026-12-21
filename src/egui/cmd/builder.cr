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

require "file_utils"
require "./config"
require "./gogc"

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

      # The app/ tree is code as much as markup (asset_stage below
      # already packs its .exml/.ecss): every .cr under <project>/app
      # joins the crystal invocation as a programfile AFTER the entry
      # (all three builders). Crystal processes programfiles in
      # command-line order and DEFERS a `require` that points at a
      # listed programfile to its list position — so the whole entry
      # tree (src/) is typed first, then the app/ files. Order within
      # app/: by directory depth, then path — the components
      # convention puts shared bases directly in the namespace dir
      # (app/components/buttons/btn_icon.cr) and components in
      # subdirs (buttons/chip_button/chip_button.cr), so include/
      # superclass resolve with zero requires inside app/. Projects
      # that require app/ files from src/ themselves lose nothing:
      # a programfile reached through require is a no-op. Paths are
      # project_dir-relative, like config.entry.
      def app_sources : Array(String)
        app = File.join(project_dir, "app")
        return [] of String unless Dir.exists?(app)
        Dir.glob(File.join(app, "**", "*.cr"))
          .map { |f| f[(project_dir.size + 1)..] }
          .sort_by { |rel| {rel.count('/'), rel} }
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

      # The manifest file name inside a staged assets dir: the runtime
      # extractor reads the relative path list from it (the NDK
      # AAssetManager cannot enumerate directories, so the APK-packed
      # assets are unpacked from this list, not by walking).
      ASSET_INDEX = "OCTO_ASSET_INDEX"

      # The common packaging step every builder calls before packaging
      # its artifact. <project>/assets is staged verbatim into the
      # platform build dir and the ASSET_INDEX manifest is written
      # alongside. The app/ MARKUP joins it (app/pages/*.exml,
      # app/layouts/, component templates — everything .exml/.ecss
      # under app/): a packaged build must carry the UI tree, while
      # the .cr halves are already compiled in. Returns the staged
      # path, or nil when the project has neither an assets nor an
      # app dir. Delivery is the only platform-specific bit:
      #   AndroidBuilder → aapt -A <stage>    (APK assets/)
      #   IosBuilder     → copy next to the .app binary
      #   HostBuilder    → copy next to the artifact (bin/)
      # so every platform carries the SAME asset set + manifest.
      def asset_stage(platform : String) : String?
        src = File.join(project_dir, "assets")
        app = File.join(project_dir, "app")
        return nil unless Dir.exists?(src) || Dir.exists?(app)
        stage = File.join(build_root, platform, "assets")
        FileUtils.rm_rf(stage)
        Dir.mkdir_p(File.dirname(stage))
        FileUtils.cp_r(src, stage) if Dir.exists?(src)
        if Dir.exists?(app)
          Dir.glob(File.join(app, "**", "*.{exml,ecss}")).each do |f|
            rel = f[(project_dir.size + 1)..]
            dst = File.join(stage, rel)
            FileUtils.mkdir_p(File.dirname(dst))
            FileUtils.cp(f, dst)
          end
        end
        files = Dir.glob(File.join(stage, "**", "*"))
          .select { |f| File.file?(f) && File.basename(f) != ASSET_INDEX }
          .map { |f| f[(stage.size + 1)..] }
        File.write(File.join(stage, ASSET_INDEX), files.sort.join('\n') + "\n")
        stage
      end
    end

    # Desktop build for the host OS — the plain `crystal build` path
    # with the framework's host link flags (the Rakefile's
    # build_examples set: the native shim archive + the
    # sokol_app/Cocoa frameworks on macOS, -Dexecution_context there
    # for the detached AppKit loop). A bare binary is the desktop
    # artifact on purpose (console stdio, no bundle ceremony).
    # GC=gogc swaps the compiler (the GOGC_CRYSTAL fork), compiles
    # through the gcry-first wrapper and suffixes the binary _gogc —
    # see gogc.cr.
    class HostBuilder < Builder
      def build : String
        gogc = Gogc.enabled?
        bin_path = File.join(project_dir, "bin",
                             gogc ? "#{config.name}_gogc" : config.name)
        Dir.mkdir_p(File.dirname(bin_path))

        native = File.join(framework_dir, "lib", "libegui_cr_sokol.a")
        unless File.file?(native)
          Cmd.log("no #{native} — running rake build:native in the framework")
          Cmd.run("rake", "build:native", cwd: framework_dir)
        end

        args = ["build"]
        args << "--release" if release
        args << "-Dexecution_context" if macos?
        args.concat(Gogc::FLAGS) if gogc
        args << "-o" << bin_path
        # GC=gogc: the app compiles through the generated wrapper (gcry
        # required before the app) — the entry itself stays unchanged.
        args << (gogc ? Gogc.wrapper(project_dir, config.entry) : config.entry)
        args.concat(app_sources) # app/ code after the entry (see app_sources)
        args << "--link-flags" << host_link_flags

        env = gogc ? Gogc.build_env(framework_dir, project_dir)
                   : {"CRYSTAL_PATH" => crystal_path}
        Cmd.run_args(gogc ? Gogc.crystal : Cmd.crystal, args, cwd: project_dir,
                     env: env)
        # Assets ride with the artifact (Egui::Assets.path resolves
        # <exe dir>/assets) — the desktop twin of the APK/bundle pack.
        if (stage = asset_stage("host"))
          dst = File.join(File.dirname(bin_path), "assets")
          FileUtils.rm_rf(dst)
          FileUtils.cp_r(stage, dst)
        end
        bin_path
      end

      private def macos? : Bool
        {{ flag?(:darwin) }}
      end

      private def host_link_flags : String
        flags = [File.join(framework_dir, "lib", "libegui_cr_sokol.a"),
                 "-L#{File.join(framework_dir, "lib")}"]
        # The project's own C (octo.yml host_libs): host twin of
        # android_libs/ios_libs. Entries starting with "-" pass
        # verbatim (linker flags — e.g. -l/-L for the project's
        # libraries); everything else is a path relative to the
        # project root, expanded ABSOLUTE (crystal spawns the final
        # cc from a different cwd — the android_libs lesson) and
        # checked. -l/-L belong here too when a host_libs object
        # needs its shared libs: the flags reach the compile-time
        # macro_run sublinks, which get --link-flags but NOT the
        # pkg-config auto-adds the final binary gets.
        config.host_libs.each do |l|
          if l.starts_with?("-")
            flags << l
          else
            path = File.expand_path(l, project_dir)
            raise "host_libs entry not found: #{path}" unless File.file?(path)
            flags << path
          end
        end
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
