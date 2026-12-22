# iOS build + run — the productized phase-3/4 pipeline (the one
# tmp/ios/phase4/build*.sh ran by hand), two targets:
#
#   simulator (default): crystal --cross-compile
#     (arm64-apple-ios17.0-simulator) → clang shims → link against
#     etc/aarch64-apple-ios → bundle <name>.app (unsigned, simctl)
#
#   device (device: true — `octo deploy iphone` / `octo installer
#     ios`): arm64-apple-ios17.0 against the iphoneos SDK, linked with
#     etc/aarch64-apple-ios-device, then DEVELOPER-signed: the
#     provisioning profile is embedded, entitlements are extracted
#     from it, and codesign signs the executable. Install on a live
#     phone through devicectl (IosDeviceRunner); `octo installer ios`
#     packs the same signed .app into a .ipa.
#
# Cross-compiling needs the specially-built Crystal in the framework's
# tmp/crystal-ios (brew crystal does not carry the iOS entry-point
# conventions); override with the OCTO_IOS_CRYSTAL env or the
# ios_crystal: octo.yml field. The static runtime deps come from
# scripts/build_ios_deps.sh → etc/aarch64-apple-ios{,-device}
# (gitignored — rebuild on a fresh checkout). The app static stack
# (openssl/sqlite/yaml/evp_shim — the android twin) is provisioned
# automatically into etc/aarch64-apple-ios{,-device}/app-libs by the
# AppLibs recipes (src/egui/cmd/provision.cr): no per-project rake
# recipes needed.

require "./builder"
require "./appicon"
require "./provision"

module Egui
  module Cmd
    class IosBuilder < Builder
      TARGET_SIM = "arm64-apple-ios17.0-simulator"
      TARGET_DEV = "arm64-apple-ios17.0"

      getter crystal : String
      getter device : Bool

      def initialize(config : Config, release : Bool = false,
                     project_dir : String = Dir.current,
                     @device : Bool = false)
        super(config, release, project_dir)
        @crystal = find_crystal
      end

      def target : String
        device ? TARGET_DEV : TARGET_SIM
      end

      def build : String
        # GC=gogc: no fork-compiler cross targets (gogc.cr) — the
        # desktop HostBuilder is the only gogc path.
        if Gogc.enabled?
          raise "GC=gogc: ios cross builds are bdwgc-only (no gogc cross targets) — run octo build desktop for the gogc binary"
        end
        sdk = Cmd.capture("xcrun", "--sdk", device ? "iphoneos" : "iphonesimulator",
                           "--show-sdk-path").strip
        # fail fast: signing inputs are validated BEFORE the multi-minute
        # cross-compile, not after (Config#ios_*! raise the how-to)
        if device
          config.ios_identity!
          profile = File.expand_path(config.ios_profile!, project_dir)
          unless File.file?(profile)
            raise "provisioning profile not found: #{profile}"
          end
        end
        bdir = File.join(build_root, device ? "ios-device" : "ios")
        Dir.mkdir_p(bdir)
        app_dir = File.join(output_root, "#{config.name}.app")
        # a signed device bundle must be rebuilt clean (codesign stamps
        # the exact files); the simulator one can be refreshed in place
        Dir.mkdir_p(app_dir)
        Dir.mkdir_p(output_root)

        # 0) the default static stack — openssl/sqlite/yaml/evp_shim,
        #    provisioned by the shared AppLibs recipes into
        #    etc/aarch64-apple-ios{-device}/app-libs (the android
        #    twin: etc/arm64-v8a/android-libs), linked into every
        #    executable. Idempotent: first provision ~2 min.
        app_libs = File.join(framework_dir, "etc",
                             device ? "aarch64-apple-ios-device" : "aarch64-apple-ios",
                             "app-libs")
        statics = AppLibs.provision(framework_dir,
          AppLibs.ios_spec(framework_dir, sdk, device))

        # 0b) the project's own C (octo.yml c_extensions), compiled
        #     with the iOS toolchain — the host twin runs in
        #     HostBuilder, the android one in AndroidBuilder. -I at
        #     the provisioned openssl (same headers the executable
        #     links).
        ci = File.join(app_libs, "openssl", "include")
        c_ext = compile_c_extensions(device ? "ios-device" : "ios") do |args|
          # EGUI_EVP_SHIM_LINKED: the framework's evp_shim object is
          # linked into every executable — app C must NOT define the
          # same deprecated aliases (duplicate symbol).
          Cmd.run_args("cc", ["-O2", "-target", target, "-isysroot", sdk,
                  "-DGLES_SILENCE_DEPRECATION", "-DEGUI_EVP_SHIM_LINKED",
                  "-I#{ci}"] + args)
        end

        # 1) cross-compile (iOS crystal; stdlib = its own src, so
        #    CRYSTAL_PATH is rebuilt rather than prepended).
        #    NO -Dwithout_openssl (the android contract): the stdlib
        #    OpenSSL bindings compile everywhere and the bundle links
        #    the framework's provisioned statics — an app that never
        #    touches them pulls no archive members.
        app_o = File.join(bdir, "app.o")
        args = ["build", "--cross-compile", "--target=#{target}"]
        # ALLOC_TRACER=1: GC allocation tracer (dev profiling, the
        # allocations_tracer.cr shard; on a simulator the log lands on
        # the app's stderr — capture with `simctl launch --console-std`).
        # Same env as the desktop rake build:dev / android build.
        # NOTE: ENV#[] RAISES on a missing key — the nil-safe `?` is
        # what keeps builds without the env working.
        args << "-Dalloc_tracer" if ENV["ALLOC_TRACER"]?
        # The detached iOS loop (FULL_DETACHED phase 1) runs its A loop in
        # a Fiber::ExecutionContext::Concurrent on a worker thread while
        # main is parked in UIApplicationMain — the iOS Crystal (1.20)
        # still gates EC behind these flags (desktop macOS gets them from
        # the 1.21 compiler / build_examples).
        args.concat(["-Dpreview_mt", "-Dexecution_context"])
        args << "--release" if release
        args << "-o" << app_o << config.entry
        args.concat(app_sources) # app/ code after the entry (see Builder#app_sources)
        # PKG_CONFIG_PATH at the provisioned openssl (the android
        # contract, android.cr): the stdlib's compile-time version
        # probe then detects the SAME openssl the bundle links (3.3.2)
        # and binds matching symbol names.
        crystal_env = {"CRYSTAL_PATH" => ios_crystal_path}
        pc = File.join(app_libs, "openssl", "lib", "pkgconfig")
        crystal_env = crystal_env.merge({"PKG_CONFIG_PATH" => pc}) if File.directory?(pc)
        # LIBRARY_PATH: the compile-time macro_run sublinks (codegen
        # active_record_cr) link on the HOST with -lyaml, and brew's
        # libyaml is outside ld's default search in non-interactive
        # shells (the old rake ios wrapper's workaround, now octo's).
        if {{ flag?(:darwin) }}
          crystal_env = crystal_env.merge({"LIBRARY_PATH" =>
            ["/opt/homebrew/lib", ENV["LIBRARY_PATH"]?].compact.join(':')})
        end
        Cmd.run_args(crystal, args, cwd: project_dir, env: crystal_env)

        # 2) native shims (sokol as Objective-C — the UIKit backend)
        shim_a = File.join(bdir, "libegui_cr_sokol_ios.a")
        sokol_o = File.join(bdir, "sokol_shim_ios.o")
        nanosvg_o = File.join(bdir, "nanosvg_shim_ios.o")
        sokol_c = File.join(framework_dir, "src", "c_extensions", "sokol_shim.c")
        nanosvg_c = File.join(framework_dir, "src", "c_extensions", "nanosvg_shim.c")
        cc_args = ["-O2", "-target", target, "-isysroot", sdk, "-DGLES_SILENCE_DEPRECATION"]
        if stale?(sokol_o, sokol_c)
          Cmd.run_args("cc", cc_args + ["-x", "objective-c",
                  "-I#{File.join(framework_dir, "vendor", "sokol")}",
                  "-I#{File.join(framework_dir, "vendor", "fontstash")}",
                  "-I#{File.join(framework_dir, "vendor")}",
                  "-c", sokol_c, "-o", sokol_o])
        end
        if stale?(nanosvg_o, nanosvg_c)
          Cmd.run_args("cc", cc_args +
                  ["-I#{File.join(framework_dir, "vendor", "nanosvg")}",
                   "-c", nanosvg_c, "-o", nanosvg_o])
        end
        if stale?(shim_a, sokol_o, [nanosvg_o])
          Cmd.run("ar", "rcs", shim_a, sokol_o, nanosvg_o)
        end

        # 3) link — the phase-4 shape: main.c bootstrap + app.o +
        #    shims + static runtimes + the provisioned static stack
        #    + the UIKit/Metal frameworks.
        #    ios_libs (octo.yml): app-owned cross-built .o/.a inputs
        #    (paths relative to the project) — for libraries OUTSIDE
        #    the default stack; the stack itself is provisioned.
        exec_path = File.join(app_dir, config.name)
        deps = File.join(framework_dir, "etc",
                         device ? "aarch64-apple-ios-device" : "aarch64-apple-ios")
        unless File.file?(File.join(deps, "libgc.a"))
          raise "no iOS static deps in #{deps} — run scripts/build_ios_deps.sh #{device ? "device" : "sim"} (see src/egui/cmd/ios.cr header)"
        end
        extra_libs = config.ios_libs.map do |l|
          File.expand_path(l, project_dir).tap do |path|
            raise "ios_libs entry not found: #{path}" unless File.file?(path)
          end
        end
        Cmd.run_args("cc", ["-O2", "-target", target, "-isysroot", sdk,
                "-DGLES_SILENCE_DEPRECATION",
                File.join(assets_dir, "ios", "main.c"), app_o, shim_a,
                File.join(deps, "libgc.a"), File.join(deps, "libpcre2-8.a")] +
                statics + c_ext + extra_libs + [
                "-liconv", "-lz",
                "-framework", "UIKit", "-framework", "Foundation",
                "-framework", "Metal",
                "-framework", "QuartzCore", "-framework", "CoreGraphics",
                "-framework", "UniformTypeIdentifiers",
                "-framework", "UserNotifications",
                "-framework", "AVFoundation", "-framework", "CoreMedia",
                "-framework", "CoreVideo",
                "-o", exec_path])

        # 4) bundle: Info.plist from the template + home-screen icons
        File.write(File.join(app_dir, "Info.plist"),
          render_template(
            File.join(assets_dir, "ios", "Info.plist"),
            {
              "BUNDLE_ID" => config.id,
              "EXEC"      => config.name,
              "NAME"      => config.display_name,
              "VERSION"   => config.version,
            }
          ))
        # home-screen icon: the project's appicon (shard.yml
        # `assets: appicon:` — the carat key), else the letter+gradient
        # icon (AppIcon.gradient_png), else the framework's "E"
        icon_src = AppIcon.resolve(project_dir) ||
                   AppIcon.gradient_png(config.display_name, build_root) ||
                   File.join(framework_dir, "assets", "icon.png")
        icons(icon_src, app_dir)
        # Assets ride inside the bundle next to the binary
        # (Egui::Assets.path resolves <exe dir>/assets) — must land
        # BEFORE codesign, which stamps the bundle contents.
        if (stage = asset_stage("ios"))
          dst = File.join(app_dir, "assets")
          FileUtils.rm_rf(dst)
          FileUtils.cp_r(stage, dst)
        end

        # 5) device: embed the provisioning profile + codesign
        sign(app_dir) if device

        Cmd.log("APP: #{app_dir}#{device ? " (signed)" : ""}")
        app_dir
      end

      # Development-sign a device bundle: embed the provisioning
      # profile, derive entitlements from it (a mismatch between the
      # two is what "app installation failed" diagnostics almost always
      # mean), then codesign the executable and verify.
      private def sign(app_dir : String) : Nil
        identity = config.ios_identity!
        profile = File.expand_path(config.ios_profile!, project_dir)
        unless File.file?(profile)
          raise "provisioning profile not found: #{profile}"
        end

        # entitlements = the profile's Entitlements dict
        decoded = Cmd.capture("security", "cms", "-D", "-i", profile)
        profile_plist = File.join(build_root, "ios-device", "profile.plist")
        File.write(profile_plist, decoded)
        entitlements = File.join(build_root, "ios-device", "Entitlements.plist")
        Cmd.run("plutil", "-extract", "Entitlements", "xml1", "-o", entitlements,
                profile_plist)

        File.copy(profile, File.join(app_dir, "embedded.mobileprovision"))
        Cmd.run("codesign", "-f", "-s", identity,
                "--entitlements", entitlements,
                File.join(app_dir, config.name))
        Cmd.run("codesign", "--verify", "--verbose=2", app_dir)
      end

      private def icons(src : String, app_dir : String) : Nil
        return unless File.file?(src)
        {"AppIcon60x60@2x" => 120, "AppIcon60x60@3x" => 180}.each do |name, px|
          icon_out = File.join(app_dir, "#{name}.png")
          next unless stale?(icon_out, src) # re-render when the icon changes
          AppIcon.resize(src, px, icon_out)
        end
      end

      # The iOS-capable Crystal: OCTO_IOS_CRYSTAL env → octo.yml
      # ios_crystal: → the framework's tmp/crystal-ios build.
      private def find_crystal : String
        candidate = ENV["OCTO_IOS_CRYSTAL"]? || config.ios_crystal ||
                    File.join(framework_dir, "tmp", "crystal-ios", ".build", "crystal")
        unless Cmd.executable(candidate)
          raise "no iOS-capable Crystal at #{candidate} — build tmp/crystal-ios (plans/IOS_SUPPORT_PLAN.md), or set OCTO_IOS_CRYSTAL"
        end
        File.expand_path(candidate)
      end

      # CRYSTAL_PATH for the iOS crystal: framework src/ + framework
      # lib/ (the framework's shard deps) + project lib/ + the iOS
      # crystal's own stdlib (its default path would be its src —
      # spelling it out keeps the override explicit).
      private def ios_crystal_path : String
        ios_stdlib = File.expand_path(File.join(File.dirname(File.dirname(crystal)), "src"))
        [File.join(framework_dir, "src"), File.join(framework_dir, "lib"),
         File.join(project_dir, "lib"), ios_stdlib].join(':')
      end
    end

    # `octo run ios` — install + launch in a booted simulator, booting
    # one when none is running (first booted device, else the first
    # iPhone on the list; OCTO_IOS_SIMULATOR picks a name).
    class IosRunner
      getter config : Config
      getter project_dir : String

      def initialize(@config : Config, @project_dir : String = Dir.current)
      end

      def run(app_dir : String) : Nil
        sim = booted_device || boot_device
        Cmd.run("xcrun", "simctl", "uninstall", sim, config.id) rescue nil
        Cmd.run("xcrun", "simctl", "install", sim, app_dir)
        Cmd.log("launching #{config.id} on #{sim}")
        Cmd.run("xcrun", "simctl", "launch", sim, config.id)
        # Show the Simulator window when it was booted headlessly.
        Cmd.run?("open", "-a", "Simulator")
        puts "logs:    xcrun simctl spawn #{sim} log stream --predicate 'process == \"#{config.name}\"'"
      end

      private def booted_device : String?
        devices.each do |line|
          # "iPhone 17 Pro (ABCD-...) (booted)"
          if line.includes?("(booted)")
            match = line[/^(.*?)\s+\(/, 1]
            return match ? match.strip : nil
          end
        end
        nil
      end

      private def boot_device : String
        wanted = ENV["OCTO_IOS_SIMULATOR"]?
        name = if wanted
                 wanted
               else
                 devices.map { |l| l[/^(.*?)\s+\(/, 1] }
                   .compact.map(&.strip).uniq.find(&.starts_with?("iPhone")) ||
                   raise("no iPhone simulator found — create one in Xcode (Window → Devices and Simulators)")
               end
        Cmd.log("no booted simulator — booting #{name}")
        Cmd.run("xcrun", "simctl", "boot", name) rescue nil
        # wait for the boot state
        60.times do
          break if booted_device == name
          sleep 1.seconds
        end
        name
      end

      # simctl list devices — the plain text form: "iPhone 17 Pro
      # (UDID) (state)" lines under "-- iOS ... --" headers; the
      # unavailable ones (~/Library/Developer/CoreSimulator mismatch)
      # are skipped.
      private def devices : Array(String)
        list_out = Cmd.capture("xcrun", "simctl", "list", "devices")
        list_out.each_line.map(&.strip).select { |l| l =~ /^iPhone.*\(/ }.to_a
      end
    end

    # `octo deploy iphone` — install + launch a signed device build on
    # a LIVE phone through devicctl (Xcode 15+). One phone per machine
    # is the assumed setup: the first connected physical device wins;
    # OCTO_IOS_DEVICE overrides with a UDID.
    class IosDeviceRunner
      getter config : Config
      getter project_dir : String

      def initialize(@config : Config, @project_dir : String = Dir.current)
      end

      def run(app_dir : String) : Nil
        udid = physical_device
        Cmd.log("installing #{app_dir} on #{udid}")
        Cmd.run("xcrun", "devicectl", "device", "install", "app",
                "--device", udid, app_dir)
        Cmd.log("launching #{config.id} on #{udid}")
        Cmd.run("xcrun", "devicectl", "device", "process", "launch",
                "--device", udid, config.id)
      end

      # `xcrun devicctl list devices` prints a table:
      #
      #   Name   Hostname   Identifier                    State    Model   Reality
      #   iPhone 17 Pro      F360AEC8-...-389EDE13C1A1 (UDID)  connected  ...  simulated
      #
      # Simulators carry Reality=simulated — a physical phone is a
      # connected row without it. OCTO_IOS_DEVICE pins a UDID.
      private def physical_device : String
        if pinned = ENV["OCTO_IOS_DEVICE"]?
          return pinned
        end
        out = Cmd.capture("xcrun", "devicctl", "list", "devices")
        out.each_line do |line|
          next unless line.includes?("connected")
          next if line.includes?("simulated")
          cols = line.split(/\s{2,}/)
          ident = cols.find(&.includes?("(UDID)"))
          if ident
            return ident.gsub(" (UDID)", "").strip
          end
        end
        raise "no connected iPhone found — plug the phone in, unlock it and trust this computer (see: xcrun devicctl list devices)"
      end
    end
  end
end
