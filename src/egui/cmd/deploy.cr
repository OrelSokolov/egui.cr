# `octo deploy <platform>` — build + install + launch on LIVE hardware
# (or, for vagrant, a VM — a stub for now). One device per platform is
# the assumed setup: the first connected phone wins, environment pins
# override (OCTO_ANDROID_AVD is NOT consulted — deploy never falls
# back to an emulator).
#
#   octo deploy android   # release build → adb install on the phone → launch
#   octo deploy iphone    # signed device build → devicctl install → launch
#   octo deploy vagrant   # stub — VM targets are planned
#
# deploy defaults to --release (a phone is a deliverable target, not a
# debug loop — pass --debug for the fast build); the distinction from
# `octo run` is exactly that: run boots an emulator for you, deploy
# insists on real hardware.
#
# `now` (octo deploy now <platform> / octo deploy <platform> --now)
# skips the build entirely: the artifact of the previous build in
# builds/ is installed and launched as-is — the fast re-deploy loop
# when only on-device testing is needed, not recompilation.

require "./builder"
require "./android"
require "./ios"

module Egui
  module Cmd
    module Deploy
      PLATFORMS = {"android", "iphone", "ios", "vagrant"}

      def self.deploy(platform : String, argv : Array(String), config : Config,
                      project_dir : String = Dir.current) : Nil
        release = true # deploy = deliverable on real hardware
        now = false
        while (arg = argv.shift?)
          case arg
          when "--release"   then release = true
          when "--debug"     then release = false
          when "--now", "now" then now = true
          else raise "unknown option: #{arg}"
          end
        end

        case platform
        when "android"
          artifact = now ? existing_artifact(File.join(project_dir, "builds", "#{config.name}.apk")) :
                           AndroidBuilder.new(config, release, project_dir).build
          AndroidRunner.new(config, project_dir, require_device: true).run(artifact)
        when "iphone", "ios"
          # a real phone runs only signed code — identity + profile are
          # mandatory (Config#ios_*! carries the how-to in the error)
          artifact = now ? existing_artifact(File.join(project_dir, "builds", "#{config.name}.app")) :
                           IosBuilder.new(config, release, project_dir, device: true).build
          IosDeviceRunner.new(config, project_dir).run(artifact)
        when "vagrant"
          raise "octo deploy vagrant — not implemented yet (VM deploy targets are planned)"
        else
          raise "unknown deploy platform: #{platform} (known: android, iphone, vagrant)"
        end
      end

      # The artifact a previous build left in builds/ — `deploy --now`
      # must not "install" a path that isn't there.
      private def self.existing_artifact(path : String) : String
        unless File.exists?(path)
          raise "now: no previously built artifact at #{path} — run `octo deploy <platform>` (a full build) first"
        end
        Cmd.log("now: #{path} (no rebuild)")
        path
      end
    end
  end
end
