# octo.yml — the whole per-application contract the builders need.
# Everything platform-specific (shims, static runtimes, manifests,
# Info.plists, icons) the framework knows itself; a project without
# its own C dependencies needs only this file.
#
#   name:          binary/.so/.app base name (also the output filename)
#   display_name:  human label (Android launcher, iOS springboard)
#   version:       Android versionName / iOS CFBundleShortVersionString
#   id:            Android package name AND iOS bundle id
#   entry:         the Crystal entry point
#   framework:     framework checkout to build with (octo create writes
#                  the path it was created from; defaults to the
#                  checkout that owns this octo binary)
#   permissions:   capability list mapped to the Android manifest
#                  (notifications, camera, record_audio, vibrate,
#                  internet, network_state, foreground_service,
#                  wake_lock, alarm); iOS needs none of these
#                  for v1
#   openssl:       true when the app uses OpenSSL (require "openssl"):
#                  the HOST build then provisions the static openssl
#                  into the framework (etc/host-libs — AppLibs) and
#                  links it, instead of relying on the system's brew/
#                  apt one; the Android/iOS builds link their
#                  provisioned stack unconditionally (unused archives
#                  pull no members), so the flag only matters on
#                  desktop
#   video:         true when the app is FFmpeg-backed (require "minaudio"
#                  + the egui_video pool, like examples/video): the
#                  Android build links the FFmpeg static libs
#                  (etc/arm64-v8a/ffmpeg — scripts/build_android_ffmpeg.sh)
#                  and the minaudio Android object into the .so
#   android_libs:  extra link inputs for the Android .so — paths of
#                  .o/.a files (static libs cross-built for
#                  aarch64-android) relative to the project root
#   ios_libs:      extra link inputs for the iOS executable — paths of
#                  .o/.a files (static libs cross-built for the target,
#                  simulator or device) relative to the project root
#   host_libs:     extra link inputs for the desktop (host) build —
#                  paths of .o/.a files relative to the project root
#                  (entries starting with "-" pass verbatim as linker
#                  flags); the host twin of android_libs/ios_libs (a
#                  project's own C ships on every platform)
#   c_extensions:  the project's own C sources (paths relative to the
#                  project root, e.g. c_extensions/foo.c): every
#                  builder compiles them for its own target — host cc
#                  for desktop, NDK-clang for Android, cc -target for
#                  iOS — and links the objects in. The replacement for
#                  hand-rolled per-platform shim recipes in a project
#                  Rakefile; prebuilt .a archives still go through
#                  host_libs/android_libs/ios_libs
#   ios_crystal:   the iOS-capable Crystal to cross-compile with
#                  (defaults to the framework's tmp/crystal-ios build;
#                  see Egui::Cmd::IosBuilder#find_crystal)
#   android_keystore / android_keystore_alias: the RELEASE keystore for
#                  `octo installer android` (a debug keystore is used
#                  otherwise); the keystore password comes from the
#                  OCTO_ANDROID_KEYSTORE_PASS env — never octo.yml
#   ios_identity / ios_profile: codesign identity + .mobileprovision
#                  path for real-device work (`octo deploy iphone`,
#                  `octo installer ios`); env OCTO_IOS_IDENTITY /
#                  OCTO_IOS_PROFILE override

require "yaml"
require "./shell"

module Egui
  module Cmd
    class Config
      getter name : String
      # display_name is recomputed by Create (dir names are snake_case)
      property display_name : String
      getter version : String
      getter id : String
      getter entry : String
      getter framework : String?
      getter permissions : Array(String)
      getter ios_crystal : String?
      getter android_keystore : String?
      getter android_keystore_alias : String?
      getter ios_identity : String?
      getter ios_profile : String?
      getter openssl : Bool
      getter video : Bool
      getter android_libs : Array(String)
      getter ios_libs : Array(String)
      getter host_libs : Array(String)
      getter c_extensions : Array(String)

      def initialize(@name : String, @display_name : String, @version : String,
                     @id : String, @entry : String, @framework : String?,
                     @permissions : Array(String) = [] of String,
                     @ios_crystal : String? = nil,
                     @android_keystore : String? = nil,
                     @android_keystore_alias : String? = nil,
                     @ios_identity : String? = nil,
                     @ios_profile : String? = nil,
                     @openssl : Bool = false,
                     @video : Bool = false,
                     @android_libs : Array(String) = [] of String,
                     @ios_libs : Array(String) = [] of String,
                     @host_libs : Array(String) = [] of String,
                     @c_extensions : Array(String) = [] of String)
      end

      # Defaults for a fresh project (octo create fills the same fields
      # into the generated octo.yml).
      def self.defaults(name : String) : Config
        new(
          name: name,
          display_name: name.gsub('_', ' ').capitalize,
          version: "0.1.0",
          id: "dev.egui.#{name.gsub('-', '_')}",
          entry: "src/main.cr",
          framework: nil,
          permissions: [] of String,
          ios_crystal: nil,
        )
      end

      # Load octo.yml from the current directory (the project root).
      # OCTO_CONFIG overrides the file path — several configs in one
      # repo (e.g. an app + its mockup skeleton). Raises with a hint
      # when missing — `octo build` must run inside a project.
      def self.load(dir : String = Dir.current) : Config
        path = ENV["OCTO_CONFIG"]? || File.join(dir, "octo.yml")
        unless File.file?(path)
          raise "no octo.yml in #{dir} — run inside an octo project, or create one with `octo create <name>`"
        end
        raw = YAML.parse(File.read(path))
        name = raw["name"]?.try(&.to_s) ||
               File.basename(File.expand_path(dir))
        permissions = raw["permissions"]?
          .try(&.as_a?.try(&.map(&.to_s))) || [] of String
        android_libs = raw["android_libs"]?
          .try(&.as_a?.try(&.map(&.to_s))) || [] of String
        ios_libs = raw["ios_libs"]?
          .try(&.as_a?.try(&.map(&.to_s))) || [] of String
        host_libs = raw["host_libs"]?
          .try(&.as_a?.try(&.map(&.to_s))) || [] of String
        c_extensions = raw["c_extensions"]?
          .try(&.as_a?.try(&.map(&.to_s))) || [] of String
        new(
          name: name,
          display_name: raw["display_name"]?.try(&.to_s) || name,
          version: raw["version"]?.try(&.to_s) || "0.1.0",
          id: raw["id"]?.try(&.to_s) || "dev.egui.#{name}",
          entry: raw["entry"]?.try(&.to_s) || "src/main.cr",
          framework: raw["framework"]?.try(&.to_s),
          permissions: permissions,
          ios_crystal: raw["ios_crystal"]?.try(&.to_s),
          android_keystore: raw["android_keystore"]?.try(&.to_s),
          android_keystore_alias: raw["android_keystore_alias"]?.try(&.to_s),
          ios_identity: raw["ios_identity"]?.try(&.to_s),
          ios_profile: raw["ios_profile"]?.try(&.to_s),
          openssl: raw["openssl"]?.try(&.to_s) == "true",
          video: raw["video"]?.try(&.to_s) == "true",
          android_libs: android_libs,
          ios_libs: ios_libs,
          host_libs: host_libs,
          c_extensions: c_extensions,
        )
      end

      # Signing secrets never live in octo.yml — env only.

      # The Android release keystore (installer): env OCTO_ANDROID_KEYSTORE
      # → octo.yml android_keystore.
      def android_keystore! : String
        ENV["OCTO_ANDROID_KEYSTORE"]? || android_keystore ||
          raise "no Android release keystore — set OCTO_ANDROID_KEYSTORE (env) or android_keystore (octo.yml); the password goes in OCTO_ANDROID_KEYSTORE_PASS"
      end

      # The keystore alias: env OCTO_ANDROID_KEY_ALIAS → octo.yml
      # android_keystore_alias → "key0".
      def android_keystore_alias! : String
        ENV["OCTO_ANDROID_KEY_ALIAS"]? || android_keystore_alias || "key0"
      end

      def android_keystore_pass! : String
        ENV["OCTO_ANDROID_KEYSTORE_PASS"]? ||
          raise "set OCTO_ANDROID_KEYSTORE_PASS (the release keystore password — env only, never octo.yml)"
      end

      # The codesign identity (iOS device work): env OCTO_IOS_IDENTITY →
      # octo.yml ios_identity.
      def ios_identity! : String
        ENV["OCTO_IOS_IDENTITY"]? || ios_identity ||
          raise "no iOS signing identity — set OCTO_IOS_IDENTITY (env) or ios_identity (octo.yml); list yours with: security find-identity -v -p codesigning"
      end

      # The provisioning profile path: env OCTO_IOS_PROFILE → octo.yml
      # ios_profile.
      def ios_profile! : String
        ENV["OCTO_IOS_PROFILE"]? || ios_profile ||
          raise "no provisioning profile — set OCTO_IOS_PROFILE (env) or ios_profile (octo.yml) to a .mobileprovision covering the bundle id #{id}"
      end

      # Serialize for the generated project (octo create).
      def to_yaml_string(framework_path : String) : String
        perms = permissions.empty? ? "[]" : permissions.inspect
        ios = ios_crystal ? "\nios_crystal: #{ios_crystal}" : ""
        <<-YAML
          # octo project file — see `octo` in the egui.cr framework.
          name: #{name}
          display_name: #{display_name}
          version: #{version}
          id: #{id}
          entry: #{entry}
          framework: #{framework_path}
          permissions: #{perms}#{ios}
          # Signing (octo installer / real-device deploy). Passwords stay
          # in the environment: OCTO_ANDROID_KEYSTORE_PASS, and the iOS
          # identity/profile can also come from OCTO_IOS_IDENTITY /
          # OCTO_IOS_PROFILE.
          # android_keystore: release.keystore
          # android_keystore_alias: key0
          # ios_identity: "Apple Development: you@example.com (XXXXXXXXXX)"
          # ios_profile: MyApp.mobileprovision
        YAML
      end
    end
  end
end
