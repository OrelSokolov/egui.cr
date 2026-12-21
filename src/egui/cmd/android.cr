# Android build + run — the productized ANDROID_SUPPORT_PLAN.md pipeline
# (the one tmp/android/build_apk.sh and perevodilka/android/
# build_android.sh ran by hand):
#
#   crystal --cross-compile (aarch64-linux-android)
#     → NDK-clang shims → link libegui_cr_android.so (the name is
#       fixed: EguiCrActivity's System.loadLibrary hardcodes it and the
#       manifest's android.app.lib_name matches)
#     → javac+d8 the IME bridge → aapt/zipalign/apksigner
#     → builds/<name>.apk
#
# The launcher/splash icon set renders from shard.yml `assets:appicon:`
# (stage_res); without one the letter+gradient icon (src/octo/gradients.cr,
# AppIcon.gradient_png), and the framework's "E" only when the host has
# no SVG rasterizer at all.
#
# `octo run android` (AndroidRunner) installs on a connected device or
# boots an emulator when none is attached, then launches the activity.

require "file_utils"
require "./builder"
require "./appicon"

module Egui
  module Cmd
    class AndroidBuilder < Builder
      API     = 33                       # NDK r25 tops out at API 33
      TRIPLE  = "aarch64-linux-android"

      getter sdk_dir : String
      getter ndk_dir : String
      getter build_tools : String
      getter d8 : String
      getter platform_jar : String
      getter cc : String
      getter release_keystore : String?

      def initialize(config : Config, release : Bool = false,
                     project_dir : String = Dir.current,
                     @release_keystore : String? = nil)
        super(config, release, project_dir)
        @sdk_dir = find_sdk
        @ndk_dir = find_ndk
        prebuilt = host_tag == "darwin-x86_64" ? "darwin-x86_64" : "linux-x86_64"
        # NDK r25 ships only darwin-x86_64/linux-x86_64 prebuilds; an
        # arm64 mac runs the x86_64 toolchain through Rosetta fine.
        @cc = File.join(ndk_dir, "toolchains", "llvm", "prebuilt", prebuilt, "bin", "clang")
        unless Cmd.executable(@cc)
          raise "no NDK clang at #{@cc} — install NDK 25.2.9519653 into #{sdk_dir}/ndk (see ANDROID_SUPPORT_PLAN.md)"
        end
        @build_tools = pick_build_tools { |d| d == "34.0.0" } ||
                       raise("no build-tools in #{sdk_dir} (sdkmanager \"build-tools;34.0.0\")")
        @d8 = File.join(pick_build_tools { |d| d == "35.0.0" } || @build_tools, "d8")
        @platform_jar = File.join(sdk_dir, "platforms", "android-34", "android.jar")
        unless File.file?(@platform_jar)
          raise "no platforms/android-34 in #{sdk_dir} (sdkmanager \"platforms;android-34\")"
        end
      end

      def build : String
        # GC=gogc: no fork-compiler cross targets (gogc.cr) — the
        # desktop HostBuilder is the only gogc path.
        if Gogc.enabled?
          raise "GC=gogc: android cross builds are bdwgc-only (no gogc cross targets) — run octo build desktop for the gogc binary"
        end
        bdir = File.join(build_root, "android")
        stage = File.join(bdir, "apk")
        Dir.mkdir_p(File.join(stage, "lib", "arm64-v8a"))
        Dir.mkdir_p(output_root)

        # 0) the default static stack — openssl/sqlite/yaml/minaudio/
        #    evp_shim, cross-built ONCE into the framework's
        #    etc/arm64-v8a/android-libs (the ffmpeg precedent), linked
        #    into every app .so
        statics = provision_statics

        # 1) cross-compile the app object (host crystal, framework src
        #    on CRYSTAL_PATH; no -Dwithout_openssl — the stdlib OpenSSL
        #    bindings compile everywhere and link the framework's
        #    provisioned statics, see provision_statics)
        # NO -Dwithout_mt (FULL_DETACHED.md phase 2): the detached loop
        #    is the Android default now and needs Fiber::ExecutionContext
        #    (the A loop runs in the Concurrent "egui-a" context; A-side
        #    spawns — MVC/AsyncJob/Http — live there too). without_mt
        #    compiles ExecutionContext out entirely. The GL/JNI
        #    thread-affinity problems the flag papered over (fibers on
        #    pool workers with no EGL context / ART-unwalkable stacks)
        #    are gone by construction under the detached split: A never
        #    touches GL, JNI rides its dedicated worker (sh_jni_run), and
        #    the OS C loop thread runs pure C. The legacy fallback
        #    (EGUI_RENDER_THREAD=0) is still available for bisects.
        app_o = File.join(bdir, "app.o")
        args = ["build", "--cross-compile", "--target=#{TRIPLE}",
                "-Duse_pcre2", "-Dexecution_context"]
        # ALLOC_TRACER=1: GC allocation tracer (dev profiling, the
        # allocations_tracer.cr shard; gate/log on the device — system
        # property debug.alloc_tracer + files/alloc.log, see the
        # shard's README). Same env as the desktop rake build:dev.
        # NOTE: ENV#[] RAISES on a missing key — the nil-safe `?` is
        # what keeps builds without the env working.
        args << "-Dalloc_tracer" if ENV["ALLOC_TRACER"]?
        # NO -Dwithout_openssl: the stdlib OpenSSL bindings compile
        # everywhere now — the .so links the static libssl/libcrypto
        # (see provision_statics), so pg/digest/SSL apps work by
        # default. Apps that never touch openssl pull no members from
        # the archives.
        args << "--release" if release
        args << "-o" << app_o << config.entry
        args.concat(app_sources) # app/ code after the entry (see Builder#app_sources)
        # PKG_CONFIG_PATH at the ANDROID openssl: the stdlib's
        # compile-time version probe then detects the SAME openssl the
        # .so links (3.3.2) and binds matching symbol names. Probe
        # fails (no pkg-config on PATH)? The evp_shim object restores
        # the old macro-alias names — either way dlopen resolves.
        crystal_env = {"CRYSTAL_PATH" => crystal_path,
                       "ANDROID_PLATFORM" => API.to_s}
        pc = File.join(android_libs_dir, "openssl", "lib", "pkgconfig")
        crystal_env = crystal_env.merge({"PKG_CONFIG_PATH" => pc}) if File.directory?(pc)
        Cmd.run_args(Cmd.crystal, args, cwd: project_dir, env: crystal_env)

        # 2) C shims (GLES3; sokol_app owns ANativeActivity_onCreate on
        #    Android — no separate native_app_glue object)
        sokol_o = File.join(bdir, "sokol_shim_android.o")
        nanosvg_o = File.join(bdir, "nanosvg_shim_android.o")
        sokol_c = File.join(framework_dir, "backend", "sokol_shim.c")
        nanosvg_c = File.join(framework_dir, "backend", "nanosvg_shim.c")
        if stale?(sokol_o, sokol_c)
          Cmd.run(cc, "--target=#{TRIPLE}#{API}", "-O2", "-fPIC",
                  "-I#{File.join(framework_dir, "vendor", "sokol")}",
                  "-I#{File.join(framework_dir, "vendor", "fontstash")}",
                  "-I#{File.join(framework_dir, "vendor")}",
                  "-c", sokol_c, "-o", sokol_o)
        end
        if stale?(nanosvg_o, nanosvg_c)
          Cmd.run(cc, "--target=#{TRIPLE}#{API}", "-O2", "-fPIC",
                  "-I#{File.join(framework_dir, "vendor", "nanosvg")}",
                  "-c", nanosvg_c, "-o", nanosvg_o)
        end

        # 2b) the video stack (octo.yml video: true — the FFmpeg-backed
        #     player shape, examples/video): the egui_video pool helper
        #     (backend/video_pool.c; its VAAPI/D3D11 hw paths compile out
        #     on Android — sw decode only) and the FFmpeg static libs.
        #     The system-FFmpeg desktop link has no Android counterpart:
        #     without these the .so dlopens with ~40 undefined av*
        #     symbols. (minaudio is provisioned for EVERY app —
        #     provision_statics, sounds are the default — only FFmpeg is
        #     opt-in.)
        video_inputs = [] of String
        ffmpeg = File.join(framework_dir, "etc", "arm64-v8a", "ffmpeg")
        if config.video
          unless File.file?(File.join(ffmpeg, "lib", "libavcodec.a"))
            raise "video stack: no Android FFmpeg in #{ffmpeg} — run scripts/build_android_ffmpeg.sh first"
          end
          vp_o = File.join(bdir, "video_pool_android.o")
          vp_c = File.join(framework_dir, "backend", "video_pool.c")
          if stale?(vp_o, vp_c)
            Cmd.run(cc, "--target=#{TRIPLE}#{API}", "-O2", "-fPIC",
                    "-I#{File.join(ffmpeg, "include")}",
                    "-c", vp_c, "-o", vp_o)
          end
          video_inputs << vp_o
        end

        # 3) link the shared library — the fixed name (see class doc).
        #    android_libs (octo.yml): app-owned cross-built .o/.a inputs
        #    — paths relative to the project. The default static stack
        #    (openssl/sqlite/yaml/miniaudio/evp_shim) is provisioned by
        #    the framework and linked into EVERY app — unused archives
        #    pull no members.
        so = File.join(stage, "lib", "arm64-v8a", "libegui_cr_android.so")
        extra_libs = config.android_libs.map do |l|
          File.expand_path(l, project_dir).tap do |path|
            raise "android_libs entry not found: #{path}" unless File.file?(path)
          end
        end
        # FFmpeg statics: dependents before dependencies (the linker pulls
        # archive members left-to-right)
        ffmpeg_libs = config.video ?
          ["-L#{File.join(ffmpeg, "lib")}", "-lavformat", "-lavcodec",
           "-lavfilter", "-lswscale", "-lswresample", "-lavutil"] : [] of String
        Cmd.run_args(cc, ["--target=#{TRIPLE}#{API}", "-shared",
                "-u", "ANativeActivity_onCreate",
                "-o", so, app_o, sokol_o, nanosvg_o] + statics +
                extra_libs + video_inputs + [
                "-L#{File.join(framework_dir, "etc", "arm64-v8a")}",
                "-lgc", "-lpcre2-8", "-levent",
                "-llog", "-landroid", "-lEGL", "-lGLESv3", "-lz",
                "-lcamera2ndk", "-lmediandk", "-laaudio", "-lOpenSLES",
                "-lm"] + ffmpeg_libs)

        # 4) IME bridge → classes.dex (javac --release 8; d8 from
        #    build-tools 35 when present — the 34 R8 crashes on some
        #    anonymous-class shapes). javac runs as an ABSOLUTE path
        #    (see #javac): Process.run resolves bare names through the
        #    PARENT octo's PATH, so a bare "javac" would silently pick
        #    whatever the caller's shell has first, ignoring the env
        #    we pass here.
        classes = File.join(bdir, "classes")
        Dir.mkdir_p(classes)
        java_src = File.join(assets_dir, "android", "java")
        java_env = self.java_env
        Cmd.run_args(javac, ["--release", "8", "-nowarn", "-cp", platform_jar,
                        "-d", classes] + Dir.glob(File.join(java_src, "**", "*.java")),
                     env: java_env)
        Cmd.run_args(d8, ["--release", "--lib", platform_jar, "--output", stage] +
                     Dir.glob(File.join(classes, "**", "*.class")), env: java_env)

        # 5) manifest from the template
        manifest = File.join(bdir, "AndroidManifest.xml")
        File.write(manifest, render_manifest)

        # 6) keystore + package + sign. `release_keystore` (octo
        #    installer android): sign with the project's RELEASE key —
        #    alias/password from the env (see Config#android_*!). The
        #    default is the auto-generated debug keystore (ADT-standard
        #    password) for run/deploy builds.
        ks_path, ks_pass, ks_alias =
          if (rks = release_keystore)
            rks = File.expand_path(rks, project_dir)
            unless File.file?(rks)
              raise "release keystore not found: #{rks}"
            end
            {rks, "pass:#{config.android_keystore_pass!}",
             config.android_keystore_alias!}
          else
            keystore = File.join(bdir, "debug.keystore")
            unless File.file?(keystore)
              Cmd.run(keytool, "-genkeypair", "-keystore", keystore,
                      "-storepass", "android", "-keypass", "android",
                      "-alias", "androiddebugkey",
                      "-dname", "CN=Android Debug,O=Android,C=US",
                      "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000",
                      env: java_env)
            end
            {keystore, "pass:android", "androiddebugkey"}
          end
        unaligned = File.join(bdir, "app.unaligned.apk")
        apk = File.join(output_root, "#{config.name}.apk")
        res = stage_res(bdir)
        aapt_args = ["package", "-f",
                     "-M", manifest, "-S", res]
        # Project assets → the APK (aapt -A). Must precede -I/-F: aapt
        # parses option values positionally and chokes on -A after the
        # input dirs. The staged dir carries the OCTO_ASSET_INDEX
        # manifest; the boot-time extractor (Egui::Assets.unpack)
        # unpacks the APK assets into the app's data dir from that list.
        if (astage = asset_stage("android"))
          # aapt (v1) rejects non-ASCII filenames outright ("Invalid
          # filename. Unable to add.") — e.g. assets/music/«Северный
          # поворот».mp3 kills EVERY android build of a project whose
          # assets carry localized names. Drop them with a log note and
          # rewrite the ASSET_INDEX so the runtime extractor doesn't
          # chase ghosts; the iOS/host stages keep everything (those
          # delivery paths handle UTF-8 names fine).
          dropped = 0
          Dir.glob(File.join(astage, "**", "*")).sort.reverse.each do |f|
            rel = f[(astage.size + 1)..]
            next if rel.each_byte.all? { |b| b < 0x80 }
            FileUtils.rm_rf(f)
            dropped += 1
          end
          if dropped > 0
            Cmd.log("android assets: dropped #{dropped} non-ASCII path(s) — aapt v1 cannot pack them")
            files = Dir.glob(File.join(astage, "**", "*"))
              .select { |f| File.file?(f) && File.basename(f) != ASSET_INDEX }
              .map { |f| f[(astage.size + 1)..] }
            File.write(File.join(astage, ASSET_INDEX), files.sort.join('\n') + "\n")
          end
          aapt_args << "-A" << astage
        end
        aapt_args += ["-I", platform_jar, "-F", unaligned, stage]
        Cmd.run_args(aapt, aapt_args)
        Cmd.run(zipalign, "-f", "4", unaligned, apk)
        Cmd.run(apksigner, "sign", "--ks", ks_path,
                "--ks-pass", ks_pass, "--ks-key-alias", ks_alias,
                apk, env: java_env)
        if release_keystore
          Cmd.run(apksigner, "verify", "--print-certs", apk, env: java_env)
          Cmd.log("APK: #{apk} (release-signed with #{ks_path})")
        else
          Cmd.log("APK: #{apk}")
        end
        apk
      end

      # res/ for aapt: the framework's tree, or that tree staged into
      # the build dir with the project's appicon (shard.yml
      # `assets: appicon:`) rendered over it — legacy mipmap PNGs at
      # the 48dp sizes, the adaptive-icon foreground as a full-bleed
      # bitmap at the 108dp sizes (the launcher mask crops the
      # corners — the same silhouette the legacy PNGs give) and the
      # Android 12+ splash icon. Without a project icon the framework's
      # default "E" set passes through unchanged.
      private def stage_res(bdir : String) : String
        framework_res = File.join(assets_dir, "android", "res")
        icon = AppIcon.resolve(project_dir) ||
               AppIcon.gradient_png(config.display_name, bdir)
        return framework_res unless icon

        res = File.join(bdir, "res")
        FileUtils.rm_rf(res) # an older build may carry a stale icon set
        FileUtils.cp_r(framework_res, res)

        # legacy launcher PNGs + the adaptive foreground, per density
        {"mdpi" => 1.0, "hdpi" => 1.5, "xhdpi" => 2.0,
         "xxhdpi" => 3.0, "xxxhdpi" => 4.0}.each do |density, scale|
          dir = File.join(res, "mipmap-#{density}")
          Dir.mkdir_p(dir)
          AppIcon.resize(icon, (48 * scale).round.to_i,
                         File.join(dir, "ic_launcher.png"))
          AppIcon.resize(icon, (108 * scale).round.to_i,
                         File.join(dir, "ic_launcher_fg.png"))
        end

        # adaptive icon (anydpi-v26, always wins at minSdk 28): the
        # bitmap foreground instead of the framework's vector E
        adaptive = File.join(res, "mipmap-anydpi-v26", "ic_launcher.xml")
        File.write(adaptive, File.read(adaptive)
          .gsub("@drawable/ic_launcher_foreground", "@mipmap/ic_launcher_fg"))

        # Android 12+ splash: the app's icon instead of the E monogram;
        # the blue icon-background tile is dropped (the framework blue
        # belongs to the E artwork, not to an arbitrary app icon)
        styles = File.join(res, "values-v31", "styles.xml")
        lines = File.read(styles).lines
          .reject(&.includes?("windowSplashScreenIconBackgroundColor"))
          .map(&.gsub("@drawable/ic_splash_e", "@mipmap/ic_launcher_fg"))
        File.write(styles, "#{lines.join('\n')}\n")

        Cmd.log("ICON: #{icon} → launcher + splash mipmaps")
        res
      end

      # The javac for the IME-bridge classes — an ABSOLUTE path on
      # purpose: Crystal's Process.run resolves bare program names
      # through the PARENT octo's PATH, NOT the child env we pass
      # (`octo deploy` from a shell with a brew JDK on PATH would
      # otherwise compile with THAT javac and silently swap the
      # compiler; the macOS /usr/bin/javac stub instead honors the
      # JAVA_HOME we set — resolution must not depend on which kind
      # of binary happens to be first).
      #
      # Candidates are probed in order and the first version-good one
      # wins (major ≤ MAX_JAVAC): build-tools 34's d8 (R8 8.2.2)
      # NPEs on class files from javac 21+ ("String.length() … null",
      # e.g. on EguiCrActivity$15) even with --release 8 — it's the
      # emitted metadata that differs, not the bytecode version.
      # Candidates: JAVA_HOME → the JDK downloaded into the
      # framework's tmp/android/dl (mac bundle layout Contents/Home,
      # then the flat linux layout) → a working real javac on PATH
      # (the macOS /usr/bin/java stub errors at -version). When only
      # too-new javacs exist, the best one is used with a warning —
      # sdkmanager "build-tools;35.0.0" or a JDK ≤ 17 silences it.
      MAX_JAVAC = 17

      @javac : String?

      def javac : String
        @javac ||= resolve_javac
      end

      private def resolve_javac : String
        candidates = [] of String
        if (home = ENV["JAVA_HOME"]?) && Cmd.executable(File.join(home, "bin", "javac"))
          candidates << File.join(home, "bin", "javac")
        end
        if (home = find_downloaded_jdk)
          candidates << File.join(home, "bin", "javac")
        end
        if (sys = Cmd.which("javac")) && Cmd.working?("javac")
          candidates << sys
        end

        candidates.each do |candidate|
          return candidate if javac_good?(candidate)
        end

        if (best = candidates.first?)
          Cmd.warning("javac #{javac_version(best)} is > #{MAX_JAVAC} — build-tools 34's d8 crashes on its class files (sdkmanager \"build-tools;35.0.0\" or a JDK ≤ 17 fixes it)")
          return best
        end
        raise "no working JDK — install one, set JAVA_HOME, or put a JDK into #{File.join(framework_dir, "tmp", "android", "dl")}"
      end

      # Env for the JDK tools (d8/keytool/apksigner): PATH of the
      # resolved javac's bin dir, JAVA_HOME of its JDK home.
      private def java_env : Hash(String, String)
        bin = File.dirname(javac)
        home = File.dirname(bin)
        if Cmd.executable(File.join(home, "bin", "java"))
          {"JAVA_HOME" => home,
           "PATH" => "#{bin}:#{ENV["PATH"]? || ""}"}
        else
          {"PATH" => "#{bin}:#{ENV["PATH"]? || ""}"}
        end
      end

      # keytool sits next to javac in the same JDK bin.
      private def keytool : String
        File.join(File.dirname(javac), "keytool")
      end

      # javac -version output ("javac 21.0.11", "javac 1.8.0_392");
      # "?" when the probe fails.
      private def javac_version(javac : String) : String
        io = IO::Memory.new
        begin
          Process.run(javac, ["-version"], output: io, error: io)
        rescue
          return "?"
        end
        io.to_s.strip
      end

      private def javac_good?(javac : String) : Bool
        if (m = javac_version(javac).match(/(\d+)/))
          m[1].to_i <= MAX_JAVAC
        else
          true # unprobeable → don't second-guess it
        end
      end

      private def find_downloaded_jdk : String?
        dl = File.join(framework_dir, "tmp", "android", "dl")
        Dir.glob(File.join(dl, "jdk-*")).sort.each do |jdk|
          [File.join(jdk, "Contents", "Home"), jdk].each do |home|
            return home if Cmd.executable(File.join(home, "bin", "javac"))
          end
        end
        nil
      end

      # The launcher activity — the IME bridge class (full name, not
      # relative to the app package).
      def activity : String
        "com.eguicr.ime.EguiCrActivity"
      end

      private def render_manifest : String
        perms = config.permissions.map { |p| permission_lines(p) }
        # keep the camera/microphone optional-feature lines with their
        # permissions (hardware may be absent on the device)
        render_template(
          File.join(assets_dir, "android", "AndroidManifest.xml"),
          {
            "PACKAGE"      => config.id,
            "LABEL"        => config.display_name,
            "VERSION_NAME" => config.version,
            "PERMISSIONS"  => perms.join('\n'),
            "DEBUGGABLE"   => release ? "false" : "true",
          }
        )
      end

      # octo.yml capabilities → manifest lines. Unknown names raise —
      # a typo'd permission must not silently vanish from the APK.
      private def permission_lines(name : String) : String
        case name
        when "notifications"
          "  <uses-permission android:name=\"android.permission.POST_NOTIFICATIONS\" />"
        when "camera"
          "  <uses-permission android:name=\"android.permission.CAMERA\" />\n" \
          "  <uses-feature android:name=\"android.hardware.camera\" android:required=\"false\" />"
        when "record_audio"
          "  <uses-permission android:name=\"android.permission.RECORD_AUDIO\" />\n" \
          "  <uses-feature android:name=\"android.hardware.microphone\" android:required=\"false\" />"
        when "vibrate"
          "  <uses-permission android:name=\"android.permission.VIBRATE\" />"
        when "internet"
          "  <uses-permission android:name=\"android.permission.INTERNET\" />"
        when "media_images"
          # MediaStore (SystemPorts::Android.media_images): индекс
          # медиатеки — READ_MEDIA_IMAGES с API 33, старым устройствам
          # READ_EXTERNAL_STORAGE (maxSdk 32, дальше его не выдаёт сам
          # магазин). Runtime-грант — как у камеры/микрофона.
          "  <uses-permission android:name=\"android.permission.READ_MEDIA_IMAGES\" />\n" \
          "  <uses-permission android:name=\"android.permission.READ_EXTERNAL_STORAGE\" android:maxSdkVersion=\"32\" />"
        when "media_video"
          # Видео в индексе MediaStore (SystemPorts::Android.media_images
          # перечисляет и видео): READ_MEDIA_VIDEO с API 33 — без него
          # MediaProvider отфильтровывает видеостроки; старым устройствам
          # READ_EXTERNAL_STORAGE (тот же maxSdk 32, что у media_images).
          # Runtime-грант — request_media_video_perm.
          "  <uses-permission android:name=\"android.permission.READ_MEDIA_VIDEO\" />\n" \
          "  <uses-permission android:name=\"android.permission.READ_EXTERNAL_STORAGE\" android:maxSdkVersion=\"32\" />"
        when "network_state"
          "  <uses-permission android:name=\"android.permission.ACCESS_NETWORK_STATE\" />\n" \
          "  <uses-permission android:name=\"android.permission.ACCESS_WIFI_STATE\" />"
        when "foreground_service"
          "  <uses-permission android:name=\"android.permission.FOREGROUND_SERVICE\" />\n" \
          "  <uses-permission android:name=\"android.permission.FOREGROUND_SERVICE_SPECIAL_USE\" />"
        when "wake_lock"
          "  <uses-permission android:name=\"android.permission.WAKE_LOCK\" />"
        when "battery_exemption"
          # Soft recommendation surface for alarm apps (dontkillmyapp):
          # lets the app ask for the Doze/OEM-killer exemption via
          # ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS. Availability
          # varies per ROM — advice, never a gate.
          "  <uses-permission android:name=\"android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS\" />"
        when "alarm"
          # The alarm-clock bundle (system_ports/alarm.cr SoundAlarm):
          # exact scheduling — USE_EXACT_ALARM is the auto-granted twin
          # on Android 13+; SCHEDULE_EXACT_ALARM covers Android 12
          # (granted at install there, user-revocable; its settings page
          # is what the runner's request opens when revoked), a CPU hold
          # across the ring, the lock-screen alarm activity, and the
          # mediaPlayback FGS type the ring service runs under
          # (declared unconditionally in the manifest template — an
          # unstopped service is inert).
          "  <uses-permission android:name=\"android.permission.USE_EXACT_ALARM\" />\n" \
          "  <uses-permission android:name=\"android.permission.SCHEDULE_EXACT_ALARM\" />\n" \
          "  <uses-permission android:name=\"android.permission.WAKE_LOCK\" />\n" \
          "  <uses-permission android:name=\"android.permission.USE_FULL_SCREEN_INTENT\" />\n" \
          "  <uses-permission android:name=\"android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK\" />"
        else
          raise "unknown octo.yml permission: #{name} (known: notifications, camera, record_audio, vibrate, internet, network_state, foreground_service, wake_lock, battery_exemption, alarm)"
        end
      end

      private def find_sdk : String
        [ENV["ANDROID_SDK"]?,
         File.join(ENV["HOME"]? || ".", "Library", "Android", "sdk"),
         File.join(ENV["HOME"]? || ".", "android-sdk")].compact
          .find { |d| Dir.exists?(d) } ||
          raise("Android SDK not found — set ANDROID_SDK or install to ~/Library/Android/sdk")
      end

      private def find_ndk : String
        pinned = File.join(sdk_dir, "ndk", "25.2.9519653")
        return pinned if Dir.exists?(pinned)
        first = Dir[File.join(sdk_dir, "ndk", "*")].sort.first
        first || raise("no NDK in #{sdk_dir}/ndk — install 25.2.9519653 (see ANDROID_SUPPORT_PLAN.md)")
      end

      # Prefer the version the block asks for, else the highest
      # installed; build-tools 34 (aapt/zipalign/apksigner) and 35 (d8)
      # both exist on this machine.
      private def pick_build_tools(&block : String -> Bool) : String?
        dirs = Dir[File.join(sdk_dir, "build-tools", "*")].sort
        dirs.find { |d| yield File.basename(d) } || dirs.last?
      end

      private def host_tag : String
        sys = Cmd.capture("uname", "-s").strip
        sys == "Darwin" ? "darwin-x86_64" : "linux-x86_64"
      end

      private def aapt : String
        File.join(build_tools, "aapt")
      end

      private def zipalign : String
        File.join(build_tools, "zipalign")
      end

      private def apksigner : String
        File.join(build_tools, "apksigner")
      end
      # ── the default static stack ──────────────────────────────────
      # The APK ships no C libraries, yet crystal apps routinely link
      # them: openssl (pg's digest/md5 — and the stdlib OpenSSL
      # bindings compile everywhere now, see #build), libsqlite3
      # (sqlite3 shard / active_record_cr), libyaml (the stdlib YAML
      # emitter active_record_cr pulls in), miniaudio (the sounds
      # stack) and the evp_shim deprecated-alias restore. All are
      # cross-built once into the framework's
      # etc/arm64-v8a/android-libs (the ffmpeg precedent — build-time
      # cache, not per-project Rakefiles) and linked into EVERY .so:
      # unused archives pull no members, so an app that never touches
      # them pays only file size.
      private def android_libs_dir : String
        File.join(framework_dir, "etc", "arm64-v8a", "android-libs")
      end

      # Returns the link inputs (shim object + static archives + the
      # miniaudio object), provisioning what is missing. Idempotent:
      # an existing artifact skips its whole recipe.
      private def provision_statics : Array(String)
        libs = android_libs_dir
        dl = File.join(framework_dir, "tmp", "android", "dl")
        Dir.mkdir_p(libs)
        Dir.mkdir_p(dl)
        cc_dir = File.dirname(cc)
        ar = File.join(cc_dir, "llvm-ar")

        # SQLite (amalgamation): one translation + ar
        sqlite_a = File.join(libs, "libsqlite3.a")
        unless File.file?(sqlite_a)
          amalg = Dir[File.join(dl, "sqlite-amalgamation-*", "sqlite3.c")].sort.last?
          unless amalg
            Cmd.run("sh", "-c",
              "cd #{dl} && curl -sL -o sqlite.zip " \
              "https://sqlite.org/2026/sqlite-amalgamation-3540100.zip && unzip -q sqlite.zip")
            amalg = Dir[File.join(dl, "sqlite-amalgamation-*", "sqlite3.c")].sort.last?
          end
          raise "sqlite amalgamation download failed" unless amalg
          sqlite_o = File.join(dl, "sqlite3_android.o")
          Cmd.run(cc, "--target=#{TRIPLE}#{API}", "-O2", "-fPIC",
                  "-c", amalg, "-o", sqlite_o)
          Cmd.run(ar, "rcs", sqlite_a, sqlite_o)
        end

        # OpenSSL: Configure android-arm64 + build_libs + install_sw
        ossl_prefix = File.join(libs, "openssl")
        unless File.file?(File.join(ossl_prefix, "lib", "libcrypto.a"))
          tree = Dir[File.join(dl, "openssl-*")].select { |d| File.directory?(d) }.sort.last?
          unless tree
            Cmd.run("sh", "-c",
              "cd #{dl} && curl -sL -o openssl.tar.gz " \
              "https://github.com/openssl/openssl/releases/download/openssl-3.3.2/openssl-3.3.2.tar.gz " \
              "&& tar xzf openssl.tar.gz")
            tree = Dir[File.join(dl, "openssl-*")].select { |d| File.directory?(d) }.sort.last?
          end
          raise "openssl download failed" unless tree
          env = {"ANDROID_NDK_ROOT" => ndk_dir,
                 "PATH" => "#{cc_dir}:#{ENV["PATH"]}"}
          Cmd.run_args("perl", ["Configure", "android-arm64", "no-shared",
                          "no-tests", "no-apps",
                          "-D__ANDROID_API__=#{API}",
                          "--prefix=#{File.expand_path(ossl_prefix)}"],
                       cwd: tree, env: env)
          Cmd.run_args("make", ["-j8", "build_libs"], cwd: tree, env: env)
          Cmd.run_args("make", ["install_sw"], cwd: tree, env: env)
        end

        # libyaml (the stdlib YAML emitter): autotools against the NDK,
        # only src/*.o (the tests cannot cross-link), archived manually
        yaml_a = File.join(libs, "libyaml.a")
        unless File.file?(yaml_a)
          tree = File.join(dl, "yaml-0.2.5")
          unless File.directory?(tree)
            Cmd.run("sh", "-c",
              "cd #{dl} && curl -sL -o libyaml.tar.gz " \
              "https://github.com/yaml/libyaml/releases/download/0.2.5/yaml-0.2.5.tar.gz " \
              "&& tar xzf libyaml.tar.gz")
          end
          raise "libyaml download failed" unless File.directory?(tree)
          Cmd.run("./configure", "--host=aarch64-linux-android",
            "CC=#{cc}", "--disable-shared", "--enable-static",
            "CFLAGS=--target=#{TRIPLE}#{API} -O2 -fPIC", cwd: tree)
          objs = %w[api.o dumper.o emitter.o loader.o parser.o reader.o
                    scanner.o writer.o]
          Cmd.run("sh", "-c",
            "cd #{File.join(tree, "src")} && make #{objs.join(' ')} " \
            "&& #{ar} rcs #{File.expand_path(yaml_a)} #{objs.join(' ')}")
        end

        # miniaudio (the sounds stack): the framework shard's own
        # android rake target
        ma_o = File.join(framework_dir, "lib", "minaudio", "ext",
                         "miniaudio_android.o")
        unless File.file?(ma_o)
          Cmd.run("rake", "build:android",
                  cwd: File.join(framework_dir, "lib", "minaudio"),
                  env: {"ANDROID_NDK" => ndk_dir, "API" => API.to_s})
        end

        # evp_shim: the deprecated-alias restore (backend/evp_shim.c) —
        # EVP_MD_size / SSL_get_peer_certificate back on top of the new
        # names, weak-imported so macro_run subcompiles link without
        # -lcrypto
        shim_o = File.join(libs, "evp_shim_android.o")
        shim_c = File.join(framework_dir, "backend", "evp_shim.c")
        if stale?(shim_o, shim_c)
          Cmd.run(cc, "--target=#{TRIPLE}#{API}", "-O2", "-fPIC",
                  "-I#{File.join(ossl_prefix, "include")}",
                  "-c", shim_c, "-o", shim_o)
        end

        ossl_lib = File.join(ossl_prefix, "lib")
        [shim_o,
         File.join(ossl_lib, "libssl.a"),
         File.join(ossl_lib, "libcrypto.a"),
         sqlite_a, yaml_a, ma_o]
      end
    end

    # `octo run android` — install + launch on a connected device, or
    # boot an emulator when none is attached (first AVD, or
    # OCTO_ANDROID_AVD to pick one).
    class AndroidRunner
      getter config : Config
      getter project_dir : String
      getter require_device : Bool

      # require_device: `octo deploy android` — a LIVE phone must be
      # attached, no emulator is booted as a fallback (adb counts an
      # emulator as a device, so deploy would silently install there).
      def initialize(@config : Config, @project_dir : String = Dir.current,
                     @require_device : Bool = false)
      end

      def run(apk : String) : Nil
        if require_device
          raise "no Android PHONE connected (an emulator doesn't count for deploy) — plug the phone in, unlock it, enable USB debugging (see: #{adb} devices)" if physical_devices.empty?
        else
          ensure_device
        end
        serial = target_serial
        install_apk(serial, apk)
        Cmd.log("launching #{config.id}/#{activity_name}")
        Cmd.run(adb, "-s", serial, "shell", "am", "start", "-n", "#{config.id}/#{activity_name}")
        puts "logs: octo logs <device>  (raw: #{adb} -s #{serial} logcat -s egui_cr)"
      end

      # `adb install` fails while the phone's screen is locked (the
      # device cannot show its install confirmation), so it is retried
      # with an exponential backoff — the yellow warning asks the user
      # to unlock the screen. 4 retries: 1s, 2s, 4s, 8s.
      private def install_apk(serial : String, apk : String) : Nil
        backoff = {1, 2, 4, 8}
        attempt = 1
        backoff.each do |delay|
          return if install_once(serial, apk)
          attempt += 1
          Cmd.warning("install failed — please unlock the screen on the phone; retry #{attempt}/#{backoff.size + 1} in #{delay}s")
          sleep delay.seconds
        end
        return if install_once(serial, apk)
        raise "install failed on #{serial} after #{backoff.size + 1} attempts — unlock the screen / see the adb diagnostics above and retry"
      end

      # One install attempt: true on success. adb's own output ("Success"
      # or the failure reason) passes through, so diagnostics stay
      # visible. Some devices exit 0 even on a failed install, so the
      # output is checked for adb's "failed to install"/pm "Failure" too.
      private def install_once(serial : String, apk : String) : Bool
        Cmd.log("adb -s #{serial} install -r #{apk}")
        out_io = IO::Memory.new
        err_io = IO::Memory.new
        status = Process.run(adb, ["-s", serial, "install", "-r", apk],
          output: out_io, error: err_io)
        adb_out = "#{out_io.to_s}\n#{err_io.to_s}".strip
        puts adb_out unless adb_out.empty?
        status.success? && !adb_out.matches?(/[Ff]ail/)
      end

      # The device the runner talks to: the OCTO_ANDROID_SERIAL pin →
      # (deploy) the first physical phone → (run) the first connected
      # device. adb with several transports attached (a phone over
      # wifi + tls, an emulator) refuses bare commands with "more
      # than one device", so install/launch always carry -s.
      private def target_serial : String
        devices = connected_devices
        if pin = ENV["OCTO_ANDROID_SERIAL"]?
          return pin if devices.includes?(pin)
          raise "OCTO_ANDROID_SERIAL=#{pin} is not connected (#{adb} devices lists: #{devices.join(", ")})"
        end
        if require_device
          physical_devices.first
        else
          devices.first
        end
      end

      private def activity_name : String
        "com.eguicr.ime.EguiCrActivity"
      end

      private def adb : String
        path = File.join(sdk_dir, "platform-tools", "adb")
        Cmd.executable(path) ? path : "adb"
      end

      private def sdk_dir : String
        [ENV["ANDROID_SDK"]?,
         File.join(ENV["HOME"]? || ".", "Library", "Android", "sdk"),
         File.join(ENV["HOME"]? || ".", "android-sdk")].compact
          .find { |d| Dir.exists?(d) } || "adb-default"
      end

      # A device/emulator in state "device" — or boot one. The emulator
      # process is spawned detached (its window stays open); boot
      # completion is polled via sys.boot_completed.
      private def ensure_device : Nil
        return unless connected_devices.empty?

        emulator = File.join(sdk_dir, "emulator", "emulator")
        avds = [] of String
        io = IO::Memory.new
        if Cmd.executable(emulator) &&
           Process.run(emulator, ["-list-avds"], output: io).success?
          avds = io.to_s.each_line.map(&.strip).reject(&.empty?).to_a
        end
        if avds.empty?
          raise "no Android device connected and no AVD found — connect a device (#{adb} devices) or create an AVD (avdmanager)"
        end
        avd = ENV["OCTO_ANDROID_AVD"]? || avds.first
        Cmd.log("no device connected — booting emulator #{avd}")
        Process.new(emulator, ["-avd", avd])
        Cmd.run(adb, "wait-for-device")
        180.times do
          booted = begin
            Cmd.capture(adb, "shell", "getprop", "sys.boot_completed")
          rescue
            ""
          end
          break if booted.strip == "1"
          sleep 1.seconds
        end
      end

      private def connected_devices : Array(String)
        devices_out = Cmd.capture(adb, "devices")
        devices_out.each_line.skip(1).map(&.strip).select(&.ends_with?("device"))
          .map(&.split('\t')[0]).to_a
      end

      # Serials starting with "emulator" are virtual transports
      # (emulator-5554 etc.); a live phone has a hardware serial. Used
      # by deploy to refuse the silent-emulator fallback.
      private def physical_devices : Array(String)
        connected_devices.reject(&.starts_with?("emulator"))
      end

    end
  end
end
