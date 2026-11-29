# `octo installer <platform>` — SHIPPABLE artifacts, always signed where
# signing exists (the difference from `octo build`: build produces a
# testable binary, installer produces something you hand to a user):
#
#   octo installer android   # release APK signed with the RELEASE keystore
#   octo installer ios       # development-signed .ipa (Payload/…, ready to ship)
#
# Desktop packages are planned, each a real packager (not just the
# binary): windows (installer exe — later), macos (a .app bundle in a
# .dmg), debian (.deb), arch (.pkg.tar.zst), fedora (.rpm) …
#
#   octo installer windows / macos / debian / arch / fedora
#     → "not implemented yet" (explicit stub — a wrong exit beats a
#       half-fake artifact)

require "./builder"
require "./android"
require "./ios"

module Egui
  module Cmd
    module Installer
      # Shipped today; the rest are recognized-but-pending.
      PACKAGED = {"android", "ios"}
      PLANNED  = {"macos", "debian", "arch", "fedora", "windows"}

      def self.install(platform : String, config : Config,
                       project_dir : String = Dir.current) : Nil
        case platform
        when "android"
          apk = AndroidBuilder.new(config, true, project_dir,
                                   release_keystore: config.android_keystore!).build
          puts "installer: #{apk} (release-signed)"
        when "ios"
          app_dir = IosBuilder.new(config, true, project_dir, device: true).build
          ipa = pack_ipa(app_dir, config)
          puts "installer: #{ipa} (development-signed)"
        when .in?(PLANNED)
          raise "octo installer #{platform} — not implemented yet (planned: a real package, not just the binary)"
        else
          raise "unknown installer platform: #{platform} (shipped: #{PACKAGED.join(", ")}; planned: #{PLANNED.join(", ")})"
        end
      end

      # .ipa = Payload/<App>.app zipped from the build dir (the .app
      # itself stays on disk — devicctl wants the bundle, testers want
      # the ipa).
      private def self.pack_ipa(app_dir : String, config : Config) : String
        ipa = File.join(app_dir, "..", "#{config.name}.ipa")
        stage = File.join(app_dir, "..", "ipa-staging")
        rm_rf(stage)
        Dir.mkdir_p(File.join(stage, "Payload"))
        Cmd.run("cp", "-R", app_dir, File.join(stage, "Payload"))
        Cmd.run("zip", "-q", "-r", "-y", File.expand_path(ipa),
                "Payload", cwd: stage)
        rm_rf(stage)
        ipa
      end

      private def self.rm_rf(path : String) : Nil
        return unless Dir.exists?(path)
        Dir.children(path).each { |c| rm_rf(File.join(path, c)) }
        Dir.delete(path)
      end
    end
  end
end
