#!/usr/bin/env crystal
# octo — the egui.cr project CLI: scaffolding and cross-platform
# builds without crosspack. The command logic lives in the framework
# (src/egui/cmd/*, a stdlib-only library — nothing here pulls the
# native backend in); this file is just the entry point.
#
#   octo create <name> [--target phone|desktop]   new project from a template
#   octo generate model <Name> [field:type ...]   migration + AR model stub
#   octo build [desktop|android|ios] [--release]  build the octo.yml project
#   octo run [desktop|android|ios] [--release]    build + install + launch
#   octo run <device> [--release]                 …on a named device
#   octo deploy <android|iphone|vagrant>          release build onto LIVE hardware
#   octo deploy <device>                          …addressed by name
#   octo deploy example <name> <device>         a framework example as an app
#   octo deploy now <platform|device>             install + launch the LAST build (no rebuild)
#   octo logs <device>                            stream THIS app's logcat (pid-filtered; the
#                                                 egui_cr tag when the app is not running)
#   octo installer <android|ios|macos|…>          shippable signed artifacts
#   octo devices list / search                    ~/.octo/devices.yml + live scan
#   octo device add <ip|serial|udid> <name>       register a named device
#   octo device add android                       wifi pairing wizard (asks
#                                                 name / ip:port / code one
#                                                 by one, mDNS auto-detect)
#   octo device add android <name> [ip:port] <code> the same, non-interactive
#   octo device connect <name>                    reconnect a wifi android
#                                                 (mDNS rediscovery + ro.serialno)
#
# build/run default to desktop. android: APK on the connected device
# (or a booted emulator — one is started when none is attached).
# ios: simulator .app. deploy = real phone (release build, no emulator
# fallback); installer = signed, hand-to-a-user artifacts (release
# keystore / .ipa; desktop packagers are planned). See docs in each
# src/egui/cmd/*.cr module.

require "../src/egui/cmd/shell"
require "../src/egui/cmd/config"
require "../src/egui/cmd/builder"
require "../src/egui/cmd/android"
require "../src/egui/cmd/ios"
require "../src/egui/cmd/create"
require "../src/egui/cmd/deploy"
require "../src/egui/cmd/installer"
require "../src/egui/cmd/logs"
require "../src/egui/cmd/screens"
require "../src/egui/cmd/devices"
require "../src/egui/cmd/generate"
# Набор градиентов для иконок-букв (src/octo/gradients.cr): ревью
# завершено, данные заморожены; билдеры запекают их в PNG
# (AppIcon.gradient_png), когда у проекта нет своего appicon.
require "../src/octo/gradients"

module Egui
  module Cmd
    # Баннер вывода помощи (src/egui/cmd/assets/octo_banner.txt: осьминог
    # красным + «TEXT», оба брайлем; ANSI-коды — в самом файле). Встраивается
    # при компиляции макросом read_file — правится как ассет, не в коде.
    BANNER = {{ read_file("#{__DIR__}/../src/egui/cmd/assets/octo_banner.txt") }}

    USAGE = <<-TEXT
      octo — egui.cr project CLI

        octo create <name> [--target phone|desktop]   scaffold a project
        octo generate model <Name> [field:type ...]   migration + AR model stub
        octo g model …                                (short alias; Rails field
                                                       grammar: name:type,
                                                       :index/:uniq, {40}, references)
        octo build [desktop|android|ios] [--release]  build for a platform
        octo run [desktop|android|ios] [--release]    build, install, launch
        octo run <device> [--release]                 …on a named device
        octo deploy <android|iphone|vagrant>          release onto live hardware
        octo deploy <device>                          …addressed by name
        octo deploy example <name> <device>         a framework example as an
                                                       app (title from the name,
                                                       default icon) on a phone
        octo deploy now <platform|device>             install+launch the last build
        octo logs <device>                            stream THIS app's logcat from the
                                                       device (pid-filtered; the egui_cr
                                                       tag when the app is not running)
        octo installer <android|ios|macos|debian|…>   signed installable artifact
        octo devices list                             named devices + status + built-ins
        octo devices search                           scan adb/simctl/devicectl for hardware
        octo device add <ip|serial|udid> <name>       register in ~/.octo/devices.yml
        octo device add android                       wifi pairing wizard (3 questions:
                                                       name, ip:port, one-time code)
        octo device add android <name> [ip:port] <code> the same, non-interactive
        octo device connect <name>                    reconnect a wifi android (mDNS + id)
        octo device rm <name> / serial <name>         forget one / print its id
        octo screens init                             scaffold screens/ mockup sources
        octo screens gen                              partials → screens/html (+ fragments)
        octo mock gen                                 fragments → assets/mock2 exml skeleton

      create defaults to --target desktop. build/run default to
      desktop; android installs on the connected device (boots an
      emulator when none is attached), ios runs in the simulator.
      deploy targets a LIVE phone (release build; no emulator fallback
      — vagrant/VM targets are a planned stub). `deploy now <target>`
      (or `<target> --now`) skips the build and installs the artifact
      of the previous one. installer always signs:
      android uses the release keystore (OCTO_ANDROID_KEYSTORE /
      _ALIAS / _KEYSTORE_PASS), ios packs a development-signed .ipa
      (OCTO_IOS_IDENTITY / OCTO_IOS_PROFILE); desktop packagers
      (windows/macos/debian/arch/…) are planned.
      Device names come from ~/.octo/devices.yml (octo device add)
      plus the built-ins android_simulator / ios_simulator — which may
      be missing on a machine without an AVD/simulator (see `octo
      devices list`).
      Platform overrides: OCTO_ANDROID_AVD (emulator image),
      OCTO_IOS_SIMULATOR (simulator name), OCTO_IOS_CRYSTAL.
    TEXT

    def self.main(argv : Array(String)) : Nil
      command = argv.shift? || usage
      case command
      when "create"    then create_cmd(argv)
      when "build"     then build_cmd(argv)
      when "run"       then run_cmd(argv)
      when "deploy"    then deploy_cmd(argv)
      when "logs"      then logs_cmd(argv)
      when "installer" then installer_cmd(argv)
      when "generate", "g" then generate_cmd(argv)
      when "screens"   then screens_cmd(argv)
      when "mock"      then mock_cmd(argv)
      when "devices"   then devices_cmd(argv)
      when "device"    then device_cmd(argv)
      when "help", "--help", "-h" then print_help
      else
        STDERR.puts Cmd.red("error: unknown command: #{command}\n\n#{USAGE}")
        exit 1
      end
    rescue e : Exception
      STDERR.puts Cmd.red("error: #{e.message}")
      # OCTO_TRACE=1 octo … — the backtrace for internal failures
      if ENV["OCTO_TRACE"]?
        e.backtrace?.try(&.each { |l| STDERR.puts l })
      else
        STDERR.puts Cmd.red("set OCTO_TRACE=1 for a backtrace")
      end
      exit 1
    end

    private def self.create_cmd(argv : Array(String)) : Nil
      name = argv.shift? || raise "usage: octo create <name> [--target phone|desktop]"
      target = "desktop"
      rest = [] of String
      while (arg = argv.shift?)
        case arg
        when "--target", "-t" then target = argv.shift? || raise "--target needs a value (phone|desktop)"
        else rest << arg
        end
      end
      raise "unexpected extra args: #{rest.join(" ")}" unless rest.empty?
      dest = Create.create(name, target)
      puts "created: #{dest}"
      puts "  cd #{name}"
      puts "  octo build && octo run"
    end

    # Shared argv parsing for build/run: [platform] [--release|--debug]
    private def self.platform_and_flags(argv : Array(String)) : {String, Bool}
      platform = "desktop"
      release = false
      while (arg = argv.shift?)
        case arg
        when "desktop", "android", "ios", "host" then platform = arg == "host" ? "desktop" : arg
        when "--release" then release = true
        when "--debug"   then release = false
        else raise "unknown option: #{arg}"
        end
      end
      {platform, release}
    end

    private def self.build_cmd(argv : Array(String)) : Nil
      platform, release = platform_and_flags(argv)
      config = Config.load
      artifact = case platform
                 when "desktop" then HostBuilder.new(config, release).build
                 when "android" then AndroidBuilder.new(config, release).build
                 when "ios"     then IosBuilder.new(config, release).build
                 else raise "unreachable"
                 end
      puts "built: #{artifact}"
    end

    private def self.run_cmd(argv : Array(String)) : Nil
      # `octo run <device-name>`: resolve the name (the ~/.octo/devices.yml
      # registry or the built-in simulators) into the env pins, then run
      # the platform it points at.
      if (first = argv.first?) && Devices.known?(first)
        name = argv.shift.not_nil!
        resolved = Devices.resolve(name)
        release = release_flag(argv)
        config = Config.load
        case resolved.kind
        when .android?      then run_android(config, release)
        when .ios_simulator? then run_ios_sim(config, release)
        when .ios_device?   then run_ios_device(config, release)
        end
        return
      end
      platform, release = platform_and_flags(argv)
      config = Config.load
      case platform
      when "desktop" then run_desktop(config, release)
      when "android" then run_android(config, release)
      when "ios"     then run_ios_sim(config, release)
      end
    end

    private def self.run_desktop(config : Config, release : Bool) : Nil
      artifact = HostBuilder.new(config, release).build
      Cmd.log("running #{artifact}")
      Cmd.exec(artifact)
    end

    private def self.run_android(config : Config, release : Bool) : Nil
      artifact = AndroidBuilder.new(config, release).build
      AndroidRunner.new(config).run(artifact)
    end

    private def self.run_ios_sim(config : Config, release : Bool) : Nil
      artifact = IosBuilder.new(config, release).build
      IosRunner.new(config).run(artifact)
    end

    private def self.run_ios_device(config : Config, release : Bool) : Nil
      artifact = IosBuilder.new(config, release, device: true).build
      IosDeviceRunner.new(config).run(artifact)
    end

    # --release/--debug only (the device-name path of `octo run`).
    private def self.release_flag(argv : Array(String)) : Bool
      release = false
      while (arg = argv.shift?)
        case arg
        when "--release" then release = true
        when "--debug"   then release = false
        else raise "unknown option: #{arg}"
        end
      end
      release
    end

    # deploy <platform|device-name> [flags] — argv[0] is the target (a
    # platform name, or a device from ~/.octo/devices.yml; it is not
    # optional, unlike build/run which default to desktop). `deploy
    # now <target>` is the flag-first spelling of `<target> --now`.
    private def self.deploy_cmd(argv : Array(String)) : Nil
      target = argv.shift? || raise "usage: octo deploy <android|iphone|vagrant|device-name> [--now] / octo deploy example <name> <device>"
      if target == "example"
        Deploy.example(argv) # no octo.yml — the example itself is the app
        return
      end
      if target == "now"
        target = argv.shift? || raise "usage: octo deploy now <android|iphone|device-name>"
        argv.unshift("--now")
      end
      config = Config.load
      if Devices.known?(target)
        resolved = Devices.resolve(target)
        platform = case resolved.kind
                   when .android?    then "android"
                   when .ios_device? then "iphone"
                   else
                     raise "deploy targets LIVE hardware — #{target} is a simulator, use `octo run #{target}`"
                   end
        Deploy.deploy(platform, argv, config)
      else
        Deploy.deploy(target, argv, config)
      end
    end

    # octo logs <device> — logcat текущего приложения (octo.yml id)
    # на именованном устройстве / первом подключённом.
    private def self.logs_cmd(argv : Array(String)) : Nil
      device = argv.shift? || raise "usage: octo logs <device> — see `octo devices list` (or `octo logs android` for the first attached device)"
      raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
      config = Config.load
      Logs.stream(device, config)
    end

    private def self.installer_cmd(argv : Array(String)) : Nil
      platform = argv.shift? || raise "usage: octo installer <android|ios|macos|…>"
      config = Config.load
      Installer.install(platform, config)
    end

    # octo generate <model> … (alias: g) — кодогенераторы.
    private def self.generate_cmd(argv : Array(String)) : Nil
      what = argv.shift? || raise "usage: octo generate model <Name> [field:type ...]"
      case what
      when "model"
        name = argv.shift? || raise "usage: octo generate model <Name> [field:type ...]"
        Generate.model(name, argv)
      else raise "unknown generator: #{what} (available: model)"
      end
    end

    # octo screens <init|gen> — HTML-мокапы (машинерия tools/screens/).
    private def self.screens_cmd(argv : Array(String)) : Nil
      sub = argv.shift? || raise "usage: octo screens <init|gen>"
      case sub
      when "init" then raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
                     Screens.init
      when "gen"  then raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
                     Screens.gen
      else raise "unknown screens subcommand: #{sub} (init|gen)"
      end
    end

    # octo mock <gen> — fragments → assets/mock2 (exml-каркас).
    private def self.mock_cmd(argv : Array(String)) : Nil
      sub = argv.shift? || raise "usage: octo mock <gen>"
      case sub
      when "gen" then raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
                   Screens.mock_gen
      else raise "unknown mock subcommand: #{sub} (gen)"
      end
    end

    # octo devices <list|search> — именованные цели деплоя и их поиск.
    private def self.devices_cmd(argv : Array(String)) : Nil
      sub = argv.shift? || "list"
      case sub
      when "list"   then raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
                     Devices.cmd_list
      when "search" then raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
                     Devices.cmd_search
      else raise "unknown devices subcommand: #{sub} (list|search)"
      end
    end

    # octo device <add|rm|serial> — управление реестром ~/.octo/devices.yml.
    private def self.device_cmd(argv : Array(String)) : Nil
      sub = argv.shift? || raise "usage: octo device <add|rm|serial> …"
      case sub
      when "add"
        # `octo device add android …` — wifi pairing (adb pair) with the
        # one-time code from the phone's pairing dialog. The full
        # spelling `<name> <ip:port> <code> [<connect-port>]` (and the
        # historical `<name> <code>` with mDNS auto-detect) stays
        # non-interactive; any missing field drops into the wizard
        # instead of a usage error — bare `octo device add android`
        # asks for everything.
        if argv.first? == "android"
          argv.shift
          name = argv.shift?
          case
          when name.nil? then Devices.pair_wizard
          when argv.empty?
            Devices.pair_wizard(name: name)
          when argv.size == 1
            arg = argv[0]
            if arg =~ /^\d{4,8}$/
              Devices.pair_add(name, nil, arg)
            elsif arg =~ /^(\d{1,3}\.){3}\d{1,3}:\d+$/
              Devices.pair_wizard(name: name, pair_addr: arg)
            else
              raise "expected the pairing code (digits) or ip:port after <name>, got: #{arg.inspect} — or just `octo device add android` for the wizard"
            end
          when argv.size == 2
            Devices.pair_add(name, argv[0], argv[1])
          when argv.size == 3
            port = argv[2]
            raise "expected the connect port (digits from the phone's Wireless debugging screen), got: #{port.inspect}" unless port =~ /^\d{1,5}$/
            Devices.pair_add(name, argv[0], argv[1], port)
          else
            raise "unexpected extra args: #{argv.skip(3).join(" ")}"
          end
        elsif argv.first? == "ios"
          raise "ios devices have no pairing code — add by UDID: octo device add <udid> <name>"
        else
          addr = argv.shift? || raise "usage: octo device add <ip|serial|udid> <name> — wifi pairing: `octo device add android` (wizard)"
          name = argv.shift? || raise "usage: octo device add <ip|serial|udid> <name>"
          raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
          Devices.add(addr, name)
        end
      when "rm"
        name = argv.shift? || raise "usage: octo device rm <name>"
        raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
        Devices.remove(name)
      when "connect"
        name = argv.shift? || raise "usage: octo device connect <name>"
        raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
        Devices.connect(name)
      when "serial", "id"
        name = argv.shift? || raise "usage: octo device #{sub} <name>"
        raise "unexpected extra args: #{argv.join(" ")}" unless argv.empty?
        Devices.print_id(name)
      else raise "unknown device subcommand: #{sub} (add|rm|connect|serial)"
      end
    end

    private def self.usage : Nil
      print_help
      exit 1
    end

    private def self.print_help : Nil
      puts BANNER
      puts USAGE
    end
  end
end

Egui::Cmd.main(ARGV)
