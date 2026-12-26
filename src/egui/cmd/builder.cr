# Builders — the cross-platform compile/link/pack pipelines behind
# `octo build`. Each subclass turns one octo.yml project into one
# artifact:
#
#   HostBuilder     → bin/<name>            (desktop, current OS)
#   AndroidBuilder  → builds/<name>.apk     (src/egui/cmd/android.cr)
#   IosBuilder      → builds/<name>.app     (src/egui/cmd/ios.cr)
#
# The framework checkout (src/c_extensions/, vendor/, etc/, templates/) is
# resolved once here: octo.yml `framework:` when set, otherwise the
# checkout that owns this compiled octo binary. The apps themselves
# resolve `require "egui/..."` through the CRYSTAL_PATH the builders
# pass to the child crystal (framework src/ first, then the project's
# lib/ for other shard deps, then the host stdlib) — plain `crystal
# build` from a fresh checkout does not find the framework on its own.

require "file_utils"
require "digest"
require "./config"
require "./gogc"
require "./provision"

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
        unless File.file?(File.join(@framework_dir, "src", "c_extensions", "sokol_shim.c"))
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
        # Windows joins CRYSTAL_PATH entries with ';' (':' lives inside
        # drive letters) — split/join with the host separator.
        sep = {{ flag?(:windows) ? ";" : ":" }}
        default = Cmd.capture(Cmd.crystal, "env")
          .each_line.find(&.starts_with?("CRYSTAL_PATH="))
          .try { |l| l.split('=', 2)[1].delete('"') } || ""
        entries = [File.join(framework_dir, "src"),
                   File.join(framework_dir, "lib"), "lib"] +
                  default.split(sep).reject { |e| e.empty? || e == "lib" }
        entries.uniq.join(sep)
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
        Cmd.glob(File.join(app, "**", "*.cr"))
          .map { |f| f[(project_dir.size + 1)..] }
          .sort_by { |rel| {rel.count('/'), rel} }
      end

      # Compile the project's C sources (octo.yml c_extensions) into
      # build/<platform>/c_ext/*.o. The compile lambda supplies the
      # toolchain and its flags (host cc for desktop, NDK-clang for
      # Android, cc -target -isysroot for iOS — plus any -I the
      # target's openssl headers live under); objects are cached on
      # mtime (stale?). Returns the object paths in list order.
      def compile_c_extensions(platform : String,
                               &compile : Array(String) -> Nil) : Array(String)
        bdir = File.join(build_root, platform, "c_ext")
        config.c_extensions.map do |rel|
          src = File.expand_path(rel, project_dir)
          raise "c_extensions entry not found: #{src}" unless File.file?(src)
          o = File.join(bdir, File.basename(rel).sub(/\.c$/, "") + ".o")
          Dir.mkdir_p(bdir)
          compile.call(["-c", src, "-o", o]) if stale?(o, src)
          o
        end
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
      #
      # Line format: `<sha1> <size> <rel>` — the content identity lets the
      # runtime validate an already-unpacked copy by STAMP (the index text
      # stored in the data dir) plus a per-file stat, instead of re-reading
      # hundreds of megabytes on every launch (the old byte-compare).
      ASSET_INDEX = "OCTO_ASSET_INDEX"

      # Write the manifest for `files` (relative paths) into `stage`.
      def write_asset_index(stage : String, files : Array(String)) : Nil
        lines = files.sort.map do |rel|
          path = File.join(stage, rel)
          "#{file_sha1(path)} #{File.size(path)} #{rel}"
        end
        File.write(File.join(stage, ASSET_INDEX), lines.join('\n') + "\n")
      end

      # Chunked SHA-1 of a file (models run to hundreds of MB — no
      # whole-file String on the build host either).
      def file_sha1(path : String) : String
        digest = Digest::SHA1.new
        File.open(path) do |f|
          buf = Bytes.new(1 << 20)
          while (n = f.read(buf)) > 0
            digest.update(buf[0, n])
          end
        end
        digest.final.hexstring
      end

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
          Cmd.glob(File.join(app, "**", "*.{exml,ecss}")).each do |f|
            rel = f[(project_dir.size + 1)..]
            dst = File.join(stage, rel)
            FileUtils.mkdir_p(File.dirname(dst))
            FileUtils.cp(f, dst)
          end
        end
        files = Cmd.glob(File.join(stage, "**", "*"))
          .select { |f| File.file?(f) && File.basename(f) != ASSET_INDEX }
          .map { |f| f[(stage.size + 1)..] }
        write_asset_index(stage, files)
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

        native = native_lib
        unless File.file?(native)
          Cmd.log("no #{native} — running rake build:native in the framework")
          Cmd.run("rake", "build:native", cwd: framework_dir)
        end

        # openssl: true — the host static stack, provisioned into the
        # framework's etc/host-libs/<os-arch> by the AppLibs recipes
        # (the android/ios builders link their stacks into EVERY
        # artifact — unused archives pull no members; the desktop
        # default stays zero-dependency, so this is opt-in). Static
        # linking removes the brew/apt runtime dependency, and the
        # absolute .a paths reach the compile-time macro_run sublinks
        # too (they see --link-flags but not pkg-config auto-adds).
        host_statics = [] of String
        ossl_inc : String? = nil
        ossl_libdir : String? = nil
        pc_path : String? = nil
        if config.openssl
          {% if flag?(:windows) %}
            raise "openssl: true on the Windows host is not supported yet — build the libs with vcpkg and pass them through host_libs (-L/-l entries pass verbatim)"
          {% else %}
            spec = AppLibs.host_spec(framework_dir)
            host_statics = AppLibs.provision(framework_dir, spec,
                                             only: %w[openssl evp_shim])
            ossl_inc = File.join(spec.libs_dir, "openssl", "include")
            ossl_libdir = File.join(spec.libs_dir, "openssl", "lib")
            pc = File.join(spec.libs_dir, "openssl", "lib", "pkgconfig")
            pc_path = pc if File.directory?(pc)
          {% end %}
        end

        # the project's own C (octo.yml c_extensions): compiled with
        # the host cc right here — the android/ios builders
        # cross-compile the same list with their own toolchains. The
        # openssl -I matters for shims calling into the provisioned
        # stack (the quick-sync cert-generation pattern).
        inc = ossl_inc
        evp_linked = !host_statics.empty?
        c_ext = compile_c_extensions("host") do |args|
          flags = ["-O2", "-fPIC"] of String
          # EGUI_EVP_SHIM_LINKED: the evp_shim object ships with the
          # provisioned statics — app C must NOT define the same
          # deprecated aliases (duplicate symbol).
          flags << "-DEGUI_EVP_SHIM_LINKED" if evp_linked
          flags << "-I#{inc}" if inc
          Cmd.run_args("cc", flags + args)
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
        args << "--link-flags" << host_link_flags(host_statics + c_ext, ossl_libdir)

        env = gogc ? Gogc.build_env(framework_dir, project_dir)
                   : {"CRYSTAL_PATH" => crystal_path}
        # PKG_CONFIG_PATH at the provisioned openssl (the android
        # contract): the stdlib's compile-time version probe then
        # binds the SAME openssl the binary links, and its auto-link
        # flags resolve inside the static-only prefix.
        env = env.merge({"PKG_CONFIG_PATH" => pc_path}) if pc_path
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

      # The native shim archive: MSVC consumes only .lib-style archives
      # (the Rakefile's NATIVE_LIB naming) — the .a name is a GNU ar
      # archive link.exe cannot read.
      private def native_lib : String
        File.join(framework_dir, "lib", {{ flag?(:windows) ? "egui_cr_sokol.lib" : "libegui_cr_sokol.a" }})
      end

      private def host_link_flags(extra : Array(String) = [] of String,
                                  ossl_libdir : String? = nil) : String
        # MSVC resolves library search dirs from /LIBPATH:, not -L
        # (the Rakefile's build_examples lesson).
        path_flag = {{ flag?(:windows) ? "/LIBPATH:" : "-L" }}
        flags = [native_lib, "#{path_flag}#{File.join(framework_dir, "lib")}"]
        # The provisioned openssl FIRST in the -L order: the stdlib's
        # pkg-config fallback emits plain -lssl/-lcrypto, and the
        # static-only prefix must win the search before /opt/homebrew/
        # lib (below) hands out brew's current dylib.
        flags << "-L#{ossl_libdir}" if ossl_libdir
        # The provisioned static stack (openssl: true) + the compiled
        # c_extensions objects — absolute paths, dependents before
        # dependencies (evp_shim before libssl/libcrypto).
        flags.concat(extra)
        # The project's PREBUILT C (octo.yml host_libs): host twin of
        # android_libs/ios_libs. Entries starting with "-" pass
        # verbatim (linker flags — e.g. -l/-L for the project's
        # libraries); everything else is a path relative to the
        # project root, expanded ABSOLUTE (crystal spawns the final
        # cc from a different cwd — the android_libs lesson) and
        # checked. -l/-L belong here too when a host_libs object
        # needs its shared libs: the flags reach the compile-time
        # macro_run sublinks, which get --link-flags but NOT the
        # pkg-config auto-adds the final binary gets. For C SOURCES
        # use c_extensions instead — the builder compiles those.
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
