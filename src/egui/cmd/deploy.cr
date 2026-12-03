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
#
# `octo deploy example <name> <device>` — no project at all: an
# example from the framework's examples/ dir IS the app. The device is
# a mandatory named target (~/.octo/devices.yml — no "first connected
# phone wins" guesswork). The identity
# is derived on the fly (markdown → launcher label "Markdown", the
# letter+gradient icon from the label's first letter, package
# dev.egui.example_<name> so
# several examples coexist on the phone); the build flags are exactly
# the android app pipeline's.

require "./builder"
require "./android"
require "./ios"
require "./devices"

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

      # `octo deploy example <name> <device> [--release|--debug|--now]`
      # — push a framework example to a phone as a full app. argv is
      # everything after the word "example" (flags may sit anywhere —
      # `deploy now example …` arrives with --now prepended): the
      # first bare word is the example (examples/<name>.cr), the
      # second the named device (~/.octo/devices.yml) — MANDATORY: no
      # device arg → "device not set" right away, before any build
      # work (no "first connected phone" guess, no emulator fallback,
      # same as every deploy).
      #
      # No octo.yml is consulted: the Config is synthesized here —
      # launcher label from the example name on the fly (markdown →
      # "Markdown"), the letter+gradient icon (examples declare no
      # appicon, so the builders' no-appicon fallback picks the palette
      # by the label's first letter; the framework "E" shows only when
      # the host has no SVG rasterizer), package
      # dev.egui.example_<name>. project_dir is the framework
      # checkout itself (build/ and builds/ land next to examples/),
      # so the command works from any directory.
      def self.example(argv : Array(String)) : Nil
        release = true # same default as the rest of deploy
        now = false
        name : String? = nil
        device : String? = nil
        while (arg = argv.shift?)
          case arg
          when "--release" then release = true
          when "--debug"   then release = false
          when "--now", "now" then now = true
          else
            if name.nil?
              name = arg
            elsif device.nil?
              device = arg
            else
              raise "unexpected extra arg: #{arg}"
            end
          end
        end
        name ||= raise "usage: octo deploy example <name> <device> [--release|--debug|--now]"
        # an explicit named target is part of the command's contract —
        # no device arg is an error BEFORE any build work, not a
        # "first connected phone" guess discovered after the build
        device ||= raise "device not set — pass a named device: octo deploy example #{name} <device> (see `octo devices list`)"

        example_cr = File.join(FRAMEWORK_ROOT, "examples", "#{name}.cr")
        unless File.file?(example_cr)
          raise "no example at examples/#{name}.cr (see the framework's examples/ dir)"
        end

        title = name.split('_').reject(&.empty?).map(&.capitalize).join(' ')
        config = Config.new(
          name: "example_#{name}",
          display_name: title,
          version: "0.1.0",
          id: "dev.egui.example_#{name.gsub('-', '_')}",
          entry: "examples/#{name}.cr",
          framework: FRAMEWORK_ROOT,
          # the video example is FFmpeg-backed (minaudio + egui_video):
          # the Android link needs the FFmpeg statics etc/arm64-v8a/ffmpeg
          video: name == "video"
        )

        unless Devices.known?(device)
          raise "unknown device: #{device} — see `octo devices list` (octo devices search → octo device add <addr> <name>)"
        end
        resolved = Devices.resolve(device) # fails BEFORE the build when the phone is gone
        unless resolved.kind.android?
          raise "deploy example targets Android phones — #{device} is not one"
        end
        # Devices.resolve pinned OCTO_ANDROID_SERIAL, which
        # AndroidRunner honors (require_device refuses the emulator
        # fallback).

        artifact = now ? existing_artifact(File.join(FRAMEWORK_ROOT, "builds", "#{config.name}.apk")) :
                         AndroidBuilder.new(config, release, FRAMEWORK_ROOT).build
        AndroidRunner.new(config, FRAMEWORK_ROOT, require_device: true).run(artifact)
      end
    end
  end
end
