# Device registry + discovery for the octo CLI — named deploy targets
# (`octo run POCO`, `octo deploy VIVO`) stored machine-locally in
# ~/.octo/devices.yml: devices belong to the machine, not to a project,
# so every octo project on this box targets the same names.
#
#   octo devices list              registry + live status + the built-ins
#   octo devices search            scan adb / simctl / devicectl for hardware
#   octo device add <addr> <name>  register: ip, adb serial or Apple UDID
#                                  (the platform is auto-detected)
#   octo device add android         wifi pairing wizard: asks for the
#                                  name, the pairing ip:port (mDNS
#                                  auto-detect when the pairing dialog
#                                  is open) and the one-time code one
#                                  by one — every answer is re-asked,
#                                  never a usage error; after pairing
#                                  it asks for the connect port (the
#                                  Wireless debugging screen's ip:port)
#   octo device add android <name> [ip:port] <code> [port]
#                                  the non-interactive spelling of the
#                                  same flow: `adb pair` with the code
#                                  from the phone's pairing dialog,
#                                  then register — same wifi network
#                                  only; a missing field falls back
#                                  into the wizard; the trailing port
#                                  (the Wireless debugging screen's
#                                  ip:port) is `adb connect`-ed right
#                                  after pairing instead of the slow
#                                  mDNS wait
#   octo device connect <name>     force the wifi reconnect flow for one
#                                  device (mDNS rediscovery + identity)
#   octo device rm <name>          forget a device
#   octo device serial <name>      print the resolved connection id (scripts)
#
# `octo run <name>` / `octo deploy <name>` resolve the name into the
# env pins the existing runners already honor (OCTO_ANDROID_SERIAL,
# OCTO_IOS_DEVICE, OCTO_IOS_SIMULATOR) — the runners stay untouched.
# Two built-in names need no registry entry and may legitimately be
# absent on a machine: android_simulator (the first booted emulator,
# else the first AVD gets booted) and ios_simulator (the first iPhone
# sim, booted when none runs).
#
# Wireless Android debugging rotates its port every session, so a wifi
# entry stores the HOST (plus the `model:` tag from `adb devices -l`)
# and — the one STABLE identity — the phone's `ro.serialno` under `id:`
# (captured at add/pair time via `adb -s <addr> shell getprop
# ro.serialno`, backfilled on the first successful resolve of an older
# entry): transports are ip:port or mDNS names and both die with the
# session, the serial never changes. resolve picks whatever transport
# that host (or identity, or model) currently carries — discovery is
# mDNS-based (adb's list merged with the system resolver: adb's own
# backend stays empty on many macOS hosts), and the last-known port is
# only an `adb connect` fallback.

require "yaml"
require "./shell"

module Egui
  module Cmd
    module Devices
      PATH = File.join(ENV["HOME"]? || ".", ".octo", "devices.yml")

      # `octo run <x>` treats these as platforms, never device names
      RESERVED = {"android", "ios", "iphone", "desktop", "host", "vagrant"}
      BUILTINS = {"android_simulator", "ios_simulator"}

      alias Transport = NamedTuple(serial: String, state: String, model: String?)
      alias Sim = NamedTuple(name: String, udid: String, state: String)
      alias Phone = NamedTuple(name: String, udid: String)
      alias Mdns = NamedTuple(name: String, type: String, addr: String)

      struct Entry
        getter name : String
        getter platform : String # "android" | "ios"
        getter serial : String?  # android: exact transport (USB serial / emulator / ip:port)
        getter ip : String?      # android: wifi host — resolved fresh each run (port rotates)
        getter port : String?    # android: last-known port, an `adb connect` fallback only
        getter model : String?   # android: `model:` from `adb devices -l` — ip-less fallback
        getter id : String?      # android wifi: the phone's ro.serialno — stable identity
        getter udid : String?    # ios: physical phone UDID (devicectl)
        getter sim : String?     # ios: simulator name (simctl boots by name)

        def initialize(@name : String, @platform : String,
                       @serial : String? = nil, @ip : String? = nil,
                       @port : String? = nil, @model : String? = nil,
                       @id : String? = nil, @udid : String? = nil,
                       @sim : String? = nil)
        end

        def addr : String
          serial || (ip ? "#{ip}#{port ? ":#{port}" : ""}" : nil) ||
            udid || sim || "?"
        end

        def desc : String
          sim ? "simulator #{sim}" : addr
        end
      end

      enum Kind
        Android      # adb flow (pinned serial, or the default emulator one)
        IosSimulator # simulator flow (pinned name, or the default sim one)
        IosDevice    # devicectl flow (pinned UDID)
      end

      record Resolved, kind : Kind, name : String, id : String?

      # -- registry -------------------------------------------------

      def self.load : Hash(String, Entry)
        return {} of String => Entry unless File.file?(PATH)
        raw = YAML.parse(File.read(PATH))
        devices = raw["devices"]?
        return {} of String => Entry unless devices
        entries = {} of String => Entry
        devices.as_h.each do |name, f|
          entries[name.to_s] = Entry.new(
            name: name.to_s,
            platform: f["platform"]?.try(&.to_s) || "android",
            serial: f["serial"]?.try(&.to_s),
            ip: f["ip"]?.try(&.to_s),
            port: f["port"]?.try(&.to_s),
            model: f["model"]?.try(&.to_s),
            id: f["id"]?.try(&.to_s),
            udid: f["udid"]?.try(&.to_s),
            sim: f["sim"]?.try(&.to_s),
          )
        end
        entries
      rescue ex : YAML::ParseException
        raise "bad registry #{PATH}: #{ex.message}"
      end

      def self.save(entries : Hash(String, Entry)) : Nil
        Dir.mkdir_p(File.dirname(PATH))
        File.write(PATH, String.build do |s|
          s << "# ~/.octo/devices.yml — machine-local device registry.\n"
          s << "# Managed by `octo device add/rm`; targets: octo run <name>,\n"
          s << "# octo deploy <name>. See: octo devices list / search.\n"
          if entries.empty?
            s << "devices: {}\n"
          else
            s << "devices:\n"
            entries.each do |name, e|
              s << "  #{name}:\n"
              s << "    platform: #{e.platform}\n"
              s << "    serial: #{e.serial}\n" if e.serial
              s << "    ip: #{e.ip}\n" if e.ip
              s << "    port: #{e.port}\n" if e.port
              s << "    model: #{e.model}\n" if e.model
              s << "    id: #{e.id}\n" if e.id
              s << "    udid: #{e.udid}\n" if e.udid
              s << "    sim: #{e.sim}\n" if e.sim
            end
          end
        end)
      end

      def self.known?(name : String) : Bool
        BUILTINS.includes?(name) || load.has_key?(name)
      end

      private def self.unknown(name : String) : NoReturn
        raise "unknown device: #{name} — see `octo devices list` (octo devices search → octo device add <addr> <name>)"
      end

      # -- resolve (octo run / deploy <name>) -----------------------

      # Resolve a name: sets the env pins the runners already honor and
      # returns the runner kind. Physical targets are verified (and wifi
      # androids re-resolved) HERE — a missing device must fail before
      # the multi-minute build, not after it.
      def self.resolve(name : String) : Resolved
        case name
        when "android_simulator"
          unless connected_emulators.any? || avds.any?
            raise "android_simulator: no emulator connected and no AVD found — create one (avdmanager) or see `octo devices list`"
          end
          Resolved.new(Kind::Android, name, nil)
        when "ios_simulator"
          raise "ios_simulator: no iPhone simulator found — create one in Xcode (Devices and Simulators)" if sims.empty?
          Resolved.new(Kind::IosSimulator, name, nil)
        else
          entry = load[name]? || unknown(name)
          case
          when entry.serial || entry.ip || entry.model
            serial = android_serial!(entry)
            ENV["OCTO_ANDROID_SERIAL"] = serial
            Resolved.new(Kind::Android, name, serial)
          when sim = entry.sim
            ENV["OCTO_IOS_SIMULATOR"] = sim
            Resolved.new(Kind::IosSimulator, name, sim)
          when u = entry.udid
            unless ios_devices.any? { |d| d[:udid] == u }
              raise "#{name} (#{u}) is not connected — plug/unlock/trust the phone, see `octo devices list`"
            end
            ENV["OCTO_IOS_DEVICE"] = u
            Resolved.new(Kind::IosDevice, name, u)
          else
            raise "device #{name} has no serial/ip/model/udid/sim — fix #{PATH}"
          end
        end
      end

      # The transport an android entry talks to today: exact serial →
      # the wifi reconnect flow below. A missing device must fail
      # before the multi-minute build, not after it.
      private def self.android_serial!(entry : Entry) : String
        if s = entry.serial
          connect_if_wifi(s)
          if (t = transports.find { |x| x[:serial] == s }) && t[:state] == "device"
            return s
          end
          raise "#{entry.name} (#{s}) is not connected — see `octo devices list`"
        end

        if (t = wifi_transport!(entry))
          return t[:serial]
        end
        raise "#{entry.name} (#{entry.addr}) is not connected — try `octo device connect #{entry.name}` (on the phone: Settings → Developer options → Wireless debugging, screen unlocked, same wifi network:\n  1) the toggle is OFF → turn it ON;\n  2) already ON → switch it OFF and ON again — a phone silently stops advertising its connect service after a while, the restart re-announces it; a sleeping phone does not advertise itself)#{stale_mdns_hint(entry)}"
      end

      # The full reconnect flow for a wifi android entry — what that
      # phone can be talked to on TODAY:
      #
      #   1. an attached transport: the stored host (the port rotated,
      #      the host usually did not) → the stored `id` (ro.serialno —
      #      catches a moved/mDNS-renamed transport even when DHCP gave
      #      the phone a new ip) → the model tag (last, it is not unique)
      #   2. mDNS (adb's list merged with the system resolver — adb's
      #      own backend stays empty on many macOS hosts): a paired
      #      phone advertises its CURRENT `_adb-tls-connect._tcp` port
      #      there, a classic tcpip-mode phone its fixed `_adb._tcp`
      #      :5555; `adb connect` it, verify the identity when the
      #      host is not the stored one
      #   3. `adb connect` on the last-known port, then the classic
      #      fixed :5555 (tcpip mode)
      #
      # A hit self-heals the registry: the fresh ip/port (and the id,
      # for pre-`id:` entries) are rewritten into ~/.octo/devices.yml,
      # so the next resolve is an instant host match.
      private def self.wifi_transport!(entry : Entry) : Transport?
        ts = transports
        if ip = entry.ip
          if (t = ts.find { |x| x[:serial] == ip || x[:serial].starts_with?("#{ip}:") }) && t[:state] == "device" && ours?(entry, t)
            remember!(entry, t)
            return t
          end
        end
        if id = entry.id
          # wifi-ish transports only (ip:port / mDNS names) — the getprop
          # probe is a shell round-trip and USB serials need no identity
          if (t = ts.find { |x| x[:state] == "device" && x[:serial] =~ /[:.]/ && wifi_id(x[:serial]) == id })
            remember!(entry, t)
            return t
          end
        end
        if m = entry.model
          if (t = ts.find { |x| x[:state] == "device" && x[:model] == m }) && ours?(entry, t)
            remember!(entry, t)
            return t
          end
        end
        mdns_services.each do |s|
          next unless s[:type] == "_adb-tls-connect._tcp" || s[:type] == "_adb._tcp"
          addr = s[:addr]
          next if ts.any? { |x| x[:serial] == addr } # already attached, but no match above
          host = addr.split(':', 2)[0]
          # known host, or any host the identity (id, else model) can verify
          next unless host == entry.ip || entry.id || entry.model
          connect_if_wifi(addr)
          if (t = transports.find { |x| x[:serial] == addr }) && t[:state] == "device"
            # not the stored host (or an id entry) — prove it is OUR phone
            next unless ours?(entry, t)
            next if !entry.id && entry.model && host != entry.ip && t[:model] != entry.model
            remember!(entry, t, addr)
            return t
          end
        end
        if ip = entry.ip
          ports = entry.port ? [entry.port.not_nil!, "5555"] : ["5555"]
          ports.uniq.each do |p|
            addr = "#{ip}:#{p}"
            connect_if_wifi(addr)
            if (t = transports.find { |x| x[:serial] == addr }) && t[:state] == "device" && ours?(entry, t)
              remember!(entry, t, addr)
              return t
            end
          end
        end
        nil
      end

      # True when the phone itself keeps answering mDNS with a port it
      # then refuses: HyperOS/MIUI can rotate the wireless-debugging
      # port (the toggle restarts adbd) without re-registering the
      # service — the mdns responder goes on serving the OLD record.
      # No Mac-side scan can learn the real port while that record
      # stands, and the plain "toggle OFF and ON" advice does not fix
      # it: the service must be re-registered (wifi restart / USB).
      private def self.stale_mdns?(entry : Entry) : Bool
        mdns_services.each do |s|
          next unless s[:type] == "_adb-tls-connect._tcp" || s[:type] == "_adb._tcp"
          next unless s[:addr].split(':', 2)[0] == entry.ip
          io = IO::Memory.new
          Process.run(adb, ["connect", s[:addr]], output: io)
          return true if io.to_s.includes?("failed to connect")
        end
        false
      end

      # The extra hint for the stale-record case, "" when the phone is
      # simply not advertising.
      private def self.stale_mdns_hint(entry : Entry) : String
        stale_mdns?(entry) ? "\n  the phone answers mDNS with its OLD port and refuses connections on it — the wireless-debugging service rotated half-way: on the phone turn wifi OFF and ON (the debug toggle alone is not enough), or plug USB once, then retry" : ""
      end

      # Does this transport really belong to the entry? The stored `id`
      # (ro.serialno) decides when it is known; entries without an id
      # keep the legacy weak matching (host/model only). A stale ip can
      # be re-assigned by DHCP to a different adb device, and a model
      # tag rotates too — neither may claim a phone on its own.
      private def self.ours?(entry : Entry, t : Transport) : Bool
        return true unless entry.id
        wifi_id(t[:serial]) == entry.id
      end

      # `ro.serialno` of a transport — the one identity of a phone that
      # survives port rotation, mDNS renames, DHCP and adb restarts.
      # Memoized: a resolve probes each candidate transport at most
      # once per process. nil when the transport is gone/unauthorized.
      @@wifi_ids = {} of String => String?

      private def self.wifi_id(serial : String) : String?
        unless @@wifi_ids.has_key?(serial)
          id = begin
            Cmd.capture(adb, "-s", serial, "shell", "getprop", "ro.serialno")
          rescue
            ""
          end.strip
          @@wifi_ids[serial] = (id.empty? || id.includes?("error")) ? nil : id
        end
        @@wifi_ids[serial]?
      end

      # Self-heal the registry after a wifi entry resolved: keep the
      # coordinates the connection actually went through (they rotate)
      # and capture the identity once. No-op unless something changed.
      # A transport that fails the stored identity is never written —
      # a stale ip or a rotated model tag must not rewrite the entry
      # into somebody else's phone.
      private def self.remember!(entry : Entry, t : Transport, addr : String? = nil) : Nil
        host = port = nil
        # the transport serial carries the fresh coordinates too (a
        # phone found by identity/model on a rotated ip) — the regex
        # only bites on dotted-ip:port, never on USB serials or mDNS
        # names
        if (a = addr || t[:serial]) && (m = a.match(/^((\d{1,3}\.){3}\d{1,3}):(\d+)$/))
          host = m[1]
          port = m[3]
        end
        id = entry.id || wifi_id(t[:serial])
        return if entry.id && id != entry.id
        model = t[:model] || entry.model
        return if id == entry.id && host == entry.ip && port == entry.port && model == entry.model
        entries = load
        if (e = entries[entry.name]?)
          entries[entry.name] = Entry.new(
            name: e.name, platform: e.platform, serial: e.serial,
            ip: host || e.ip, port: port || e.port,
            model: model, id: id, udid: e.udid, sim: e.sim)
          save(entries)
        end
      end

      # `adb connect` for a wifi serial that is not attached yet; USB
      # serials and already-connected transports pass through.
      private def self.connect_if_wifi(serial : String) : Nil
        return unless serial.includes?(":")
        return if transports.any? { |t| t[:serial] == serial }
        io = IO::Memory.new
        Process.run(adb, ["connect", serial], output: io)
        out = io.to_s.strip
        Cmd.log("adb connect #{serial} — #{out.empty? ? "no output" : out}")
      end

      # -- scanners -------------------------------------------------

      private def self.sdk_dir : String
        [ENV["ANDROID_SDK"]?,
         File.join(ENV["HOME"]? || ".", "Library", "Android", "sdk"),
         File.join(ENV["HOME"]? || ".", "android-sdk")].compact
          .find { |d| Dir.exists?(d) } || ""
      end

      private def self.adb : String
        path = File.join(sdk_dir, "platform-tools", "adb")
        return path if Cmd.executable(path)
        Cmd.which("adb") || "adb"
      end

      # `adb devices -l` rows: serial, state and the model: tag.
      def self.transports : Array(Transport)
        list = [] of Transport
        out = begin
          Cmd.capture(adb, "devices", "-l")
        rescue
          return list
        end
        out.each_line.to_a.skip(1).each do |line|
          parts = line.split(/\s+/).reject(&.empty?)
          next unless parts.size >= 2
          model = parts.find(&.starts_with?("model:")).try { |p| p.split(':', 2)[1]? }
          list << {serial: parts[0], state: parts[1], model: model}
        end
        list
      end

      # The mDNS services adb sees on this network: `_adb-tls-pairing._tcp`
      # while a phone shows its pairing dialog, `_adb-tls-connect._tcp`
      # for the (rotating) port a paired phone listens on, `_adb._tcp`
      # for classic tcpip-mode phones on the fixed :5555. Same wifi
      # network only. adb's own mDNS backend stays EMPTY on many macOS
      # hosts (the services are there — the system resolver sees them),
      # so its list is merged with a system-mDNS scan (dns-sd +
      # dscacheutil): rediscovery must not depend on which backend
      # happens to work on this box.
      def self.mdns_services : Array(Mdns)
        adb_mdns_services | dns_sd_services
      end

      private def self.adb_mdns_services : Array(Mdns)
        list = [] of Mdns
        out = begin
          Cmd.capture(adb, "mdns", "services")
        rescue
          return list
        end
        out.each_line do |line|
          parts = line.split(/\t|\s{2,}/).reject(&.empty?)
          next unless parts.size >= 3
          next unless parts[1] =~ /^_adb(-tls-(pairing|connect))?\._tcp$/
          next unless parts[2] =~ /^(\d{1,3}\.){3}\d{1,3}:\d+$/
          list << {name: parts[0], type: parts[1], addr: parts[2]}
        end
        list
      end

      # The same service types straight from the system mDNS resolver:
      # browse for the instances, resolve each to host:port, then the
      # host to an IPv4 (dscacheutil resolves .local names on macOS).
      def self.dns_sd_services : Array(Mdns)
        list = [] of Mdns
        {"_adb-tls-connect._tcp", "_adb._tcp", "_adb-tls-pairing._tcp"}.each do |type|
          dns_sd_browse(type).each do |instance|
            next unless hp = dns_sd_reachable(instance, type)
            next unless ip = dns_sd_ip(hp[0])
            list << {name: instance, type: type, addr: "#{ip}:#{hp[1]}"}
          end
        end
        list
      end

      private def self.dns_sd_browse(type : String) : Array(String)
        instances = [] of String
        dns_sd(["-B", type, "."]).each_line do |line|
          # "19:56:48.475  Add  2  12  local.  _adb._tcp.  adb-…"
          parts = line.split(/\s+/).reject(&.empty?)
          next unless parts.size >= 7 && parts[1] == "Add"
          instances << parts[6..].join(" ")
        end
        instances
      end

      private def self.dns_sd_reachable(instance : String, type : String) : {String, String}?
        dns_sd(["-L", instance, type, "."]).each_line do |line|
          # "… adb-…._adb._tcp.local. can be reached at Android-2.local.:5555 (interface 12)"
          if m = line.match(/can be reached at (.+?):(\d+)/)
            return {m[1].sub(/\.$/, ""), m[2]}
          end
        end
        nil
      end

      private def self.dns_sd_ip(host : String) : String?
        return host if host =~ /^(\d{1,3}\.){3}\d{1,3}$/
        dns_sd(["-G", "v4", host]).each_line do |line|
          parts = line.split(/\s+/).reject(&.empty?)
          next unless parts.size >= 5 && parts[1] == "Add"
          # the row ends with a TTL (120) sometimes, so the address is
          # not parts.last — take the ipv4-looking token instead
          parts.each do |tok|
            return tok if tok =~ /^(\d{1,3}\.){3}\d{1,3}$/
          end
        end
        nil
      end

      # dns-sd answers within a moment and then runs forever — spawn,
      # give it a couple of seconds, kill, return what it printed.
      # The output is read straight off the pipe (not pumped into an
      # IO): the pump fiber races p.wait and loses, an empty output
      # would make the whole scan flaky. Empty also when the tool is
      # missing (Linux): adb's list is then the only source.
      private def self.dns_sd(args : Array(String)) : String
        p = Process.new("dns-sd", args, output: Process::Redirect::Pipe,
          error: Process::Redirect::Close)
        sleep 1.5.seconds
        p.terminate
        data = p.output.gets_to_end
        p.wait
        data
      rescue
        ""
      end


      def self.connected_emulators : Array(String)
        transports.select { |t| t[:serial].starts_with?("emulator") && t[:state] == "device" }
          .map(&.[:serial])
      end

      def self.avds : Array(String)
        emulator = File.join(sdk_dir, "emulator", "emulator")
        return [] of String unless Cmd.executable(emulator)
        io = IO::Memory.new
        return [] of String unless Process.run(emulator, ["-list-avds"], output: io).success?
        io.to_s.each_line.map(&.strip).reject(&.empty?).to_a
      end

      def self.sims : Array(Sim)
        list = [] of Sim
        out = begin
          Cmd.capture("xcrun", "simctl", "list", "devices")
        rescue
          return list
        end
        out.each_line do |line|
          break if line.includes?("Unavailable") # the broken-simulator section
          if m = line.match(/^\s*(.+?)\s+\(([\w-]{8,})\)\s+\((.+?)\)\s*$/)
            list << {name: m[1].strip, udid: m[2], state: m[3]}
          end
        end
        list
      end

      def self.ios_devices : Array(Phone)
        list = [] of Phone
        out = begin
          Cmd.capture("xcrun", "devicectl", "list", "devices")
        rescue
          return list
        end
        out.each_line do |line|
          next unless line.includes?("connected")
          next if line.includes?("simulated")
          cols = line.split(/\s{2,}/)
          ident = cols.find(&.includes?("(UDID)"))
          next unless ident
          list << {name: cols.first?.try(&.strip) || "?", udid: ident.gsub(" (UDID)", "").strip}
        end
        list
      end

      # -- octo device add / rm / serial ----------------------------

      def self.add(addr : String, name : String) : Nil
        validate_name(name)
        entries = load
        if (old = entries[name]?)
          raise "device name already used: #{name} (#{old.desc}) — `octo device rm #{name}` first"
        end
        entry = detect(addr, name)
        entries[name] = entry
        save(entries)
        puts "added #{name}: #{entry.platform} #{entry.desc}"
        puts "  octo run #{name}    # build + install + launch"
        puts "  octo deploy #{name} # release build onto live hardware"
      end

      # `octo device add android <name> [<ip:port>] <code> [<port>]` —
      # pair a phone over wifi and register it. The pairing address:
      # the explicit one, else the single `_adb-tls-pairing._tcp`
      # service adb sees right now (the pairing dialog advertises it
      # via mDNS — same wifi network only). Pairing and connect ports
      # differ, so after `adb pair` the phone is waited for on its
      # current `_adb-tls-connect._tcp` port (`adb connect`), then
      # saved by host + model like any other wifi entry. The code is
      # one-time and is never stored. The optional connect port — the
      # port half of the ip:port line on the phone's Wireless
      # debugging main screen — is `adb connect`-ed right after
      # pairing, skipping the slow mDNS wait (adb's mDNS backend
      # stays empty on many macOS hosts, so the wait would time out).
      # The wizard supplies that port via a block asked AFTER pairing:
      # the pairing dialog covers the main screen until then, and the
      # one-time code should be consumed first; an explicit
      # connect_port always wins.
      def self.pair_add(name : String, pair_addr : String?, code : String, connect_port : String? = nil, ask_port : (-> String?)? = nil) : Nil
        validate_name(name)
        raise "bad pairing code: #{code.inspect} (the digits from the phone's pairing dialog)" unless code =~ /^\d{4,8}$/
        if addr = pair_addr
          raise "bad pairing address: #{addr} (expected the ip:port shown in the phone's pairing dialog)" unless addr =~ /^(\d{1,3}\.){3}\d{1,3}:\d+$/
        else
          addr = wait_for_pair_addr!
        end
        host = addr.split(':', 2)[0]
        entries = load
        if (old = entries[name]?)
          raise "device name already used: #{name} (#{old.desc}) — `octo device rm #{name}` first"
        end

        out_io = IO::Memory.new
        err_io = IO::Memory.new
        status = Process.run(adb, ["pair", addr, code], output: out_io, error: err_io)
        out = "#{out_io.to_s}\n#{err_io.to_s}".strip
        Cmd.log("adb pair #{addr} — #{out.presence || "exit #{status.exit_code}"}")
        unless out.includes?("Successfully paired")
          raise "pairing failed at #{addr} — #{out.presence || "exit #{status.exit_code}"} (the code is one-time: reopen the pairing dialog on the phone and retry)"
        end

        connect_port = ask_port.call if !connect_port && ask_port
        connect_if_wifi("#{host}:#{connect_port}") if connect_port
        transport = wait_for_wifi_transport!(host)
        entries[name] = Entry.new(name, "android", ip: host,
          port: transport[:serial].split(':', 2)[1]?, model: transport[:model],
          id: wifi_id(transport[:serial]))
        save(entries)
        puts "added #{name}: android #{entries[name].addr}#{transport[:model] ? " (#{transport[:model]})" : ""}"
        puts "  octo run #{name}    # build + install + launch"
        puts "  octo deploy #{name} # release build onto live hardware"
      end

      # The interactive form of pair_add — `octo device add android`
      # with a missing field. Three questions, one at a time, each
      # answer validated and re-asked (a wizard must never dead-end on
      # a usage error); the fields already given on the command line
      # are not asked again. Ctrl-D aborts with nothing saved. The
      # connect port is a fourth question, but it is asked by
      # pair_add AFTER pairing succeeds — the pairing dialog covers
      # the main screen carrying that port until it closes.
      def self.pair_wizard(name : String? = nil, pair_addr : String? = nil) : Nil
        puts "Wifi pairing. Keep the phone unlocked, on the same wifi"
        puts "network as this Mac: Settings → Developer options →"
        puts "Wireless debugging."
        puts
        name = ask_name unless name
        pair_addr = ask_pair_addr unless pair_addr
        code = ask_pair_code
        pair_add(name, pair_addr, code, ask_port: -> { ask_connect_port })
      end

      # One wizard question: the prompt, then the typed answer. EOF
      # (Ctrl-D / no tty) aborts — the registry is untouched.
      private def self.ask(prompt : String) : String
        print prompt
        STDOUT.flush
        line = STDIN.gets || raise "wizard cancelled (no input) — nothing was saved"
        line.strip
      end

      private def self.ask_name : String
        loop do
          name = ask("1/3  Device name for this phone (later `octo run <name>`),\n     e.g. POCO:\n> ")
          next puts Cmd.red("  type a name — letters/digits/-/_") if name.empty?
          begin
            validate_name(name)
          rescue e
            next puts Cmd.red("  #{e.message}")
          end
          if load[name]?
            next puts Cmd.red("  name already used: #{name} — `octo device rm #{name}` first or another name")
          end
          return name
        end
      end

      private def self.ask_pair_addr : String
        puts %(2/3  On the phone tap "Pair device with pairing code" — the)
        puts %(     dialog shows an ip:port and digits; keep it open.)
        loop do
          addr = ask("     Pairing address from that dialog (Enter = find the phone):\n> ")
          if addr.empty?
            if (found = scan_pair_addr?)
              puts "  found: #{Cmd.green(found)}"
              return found
            end
            next # scan_pair_addr? already said why it failed
          end
          return addr if addr =~ /^(\d{1,3}\.){3}\d{1,3}:\d+$/
          puts Cmd.red("  expected ip:port like 192.168.0.143:37123, got: #{addr}")
        end
      end

      private def self.ask_pair_code : String
        loop do
          code = ask("3/3  Pairing code — the digits from the same dialog:\n> ")
          return code if code =~ /^\d{4,8}$/
          puts Cmd.red("  expected the digits shown in the dialog, got: #{code.inspect}")
        end
      end

      # The connect port — the port half of the ip:port line on the
      # phone's Wireless debugging MAIN screen (a different one than
      # the pairing dialog's; it rotates every session). Asked AFTER
      # pairing: the pairing dialog covers that screen until it
      # closes, and the one-time code must be consumed first. mDNS
      # discovery of the port is unreliable (adb's backend stays
      # empty on many macOS hosts), so typing it skips the slow
      # post-pairing wait; Enter keeps the mDNS auto-detect.
      private def self.ask_connect_port : String?
        loop do
          port = ask("Paired. Port from the phone's Wireless debugging screen\n     (the top ip:port; Enter = detect):\n> ")
          return nil if port.empty?
          return port if port =~ /^\d{1,5}$/
          puts Cmd.red("  expected a port number, got: #{port.inspect}")
        end
      end

      # The mDNS scan behind the Enter answer of ask_pair_addr: the one
      # `_adb-tls-pairing._tcp` service visible right now. nil (with a
      # printed reason) when nothing or several phones advertise — the
      # caller falls back to a typed address. Scans are slow (each
      # dns-sd browse waits seconds), so a few attempts, not ten.
      private def self.scan_pair_addr? : String?
        print "  looking for the pairing service (mDNS, up to ~20s)…\n"
        STDOUT.flush
        3.times do |i|
          services = mdns_services.select { |s| s[:type] == "_adb-tls-pairing._tcp" }
          return services.first[:addr] if services.size == 1
          if services.size > 1
            puts Cmd.red("  several phones are pairing: #{services.map(&.[:addr]).join(", ")} — type the one to keep")
            return nil
          end
          sleep 1.seconds unless i == 2
        end
        puts Cmd.red("  no pairing service visible — the dialog is open? type its ip:port manually")
        nil
      end

      # The one pairing service visible right now, when no address was
      # passed — the phone's pairing dialog must be open. adb notices
      # the mDNS service a few seconds AFTER the dialog opens, so poll
      # instead of failing on the first, empty look.
      private def self.wait_for_pair_addr! : String
        Cmd.log("waiting for the phone's pairing service (mDNS) — open the pairing dialog on the phone if it is closed")
        10.times do |i|
          services = mdns_services.select { |s| s[:type] == "_adb-tls-pairing._tcp" }
          if services.size == 1
            return services.first[:addr]
          elsif services.size > 1
            raise "several phones are pairing right now: #{services.map(&.[:addr]).join(", ")} — pass the one to keep: octo device add android <name> <ip:port> <code>"
          end
          sleep 1.seconds unless i == 9
        end
        raise "no wifi pairing service visible after 10s — adb needs a few seconds after the dialog opens (same wifi network?); or pass the address from the dialog explicitly: octo device add android <name> <ip:port> <code>"
      end

      # The ip:port transport of a just-paired host: adb may already
      # carry it (auto-connect), else the phone's current connect port
      # is taken from mDNS and `adb connect`ed — that port rotates
      # every session, so a few seconds of polling is expected.
      private def self.wait_for_wifi_transport!(host : String) : Transport
        12.times do |i|
          if (t = transports.find { |x| x[:serial] == host || x[:serial].starts_with?("#{host}:") })
            raise "#{host} attached as #{t[:serial]} but is #{t[:state]} — see `octo devices list`" unless t[:state] == "device"
            return t
          end
          if (s = mdns_services.find { |x| x[:type] == "_adb-tls-connect._tcp" && x[:addr].starts_with?("#{host}:") })
            connect_if_wifi(s[:addr])
          end
          sleep 1.seconds unless i == 11
        end
        raise "paired, but #{host} never attached to adb — check Wireless debugging on the phone; the device was NOT saved (retry `octo device add android` with a fresh code)"
      end

      # What <addr> is: an ip/ip:port means a wifi android (matched
      # against the attached transports, else `adb connect`), an
      # attached adb serial means android, an Apple UDID means ios —
      # physical (devicectl) or simulator (simctl), whichever has it.
      private def self.detect(addr : String, name : String) : Entry
        if addr =~ /^(\d{1,3}\.){3}\d{1,3}(:\d+)?$/
          parts = addr.split(':', 2)
          host = parts[0]
          port = parts[1]?
          ts = transports
          t = ts.find { |x| x[:serial] == addr } ||
              ts.find { |x| x[:serial].starts_with?("#{host}:") }
          if t && t[:state] == "device"
            return Entry.new(name, "android", ip: host, port: port, model: t[:model],
              id: wifi_id(t[:serial]))
          end
          # not attached: classic fixed-port wireless debugging
          connect_if_wifi(addr)
          if (t = transports.find { |x| x[:serial] == addr }) && t[:state] == "device"
            return Entry.new(name, "android", ip: host, port: port, model: t[:model],
              id: wifi_id(t[:serial]))
          end
          raise "no android device at #{addr} — enable wireless debugging / pair it, or see `octo devices search`"
        end

        if (t = transports.find { |x| x[:serial] == addr })
          Cmd.warning("#{addr} is #{t[:state]}, not device — added anyway") unless t[:state] == "device"
          return Entry.new(name, "android", serial: addr, model: t[:model])
        end

        if (sim = sims.find { |s| s[:udid] == addr })
          return Entry.new(name, "ios", sim: sim[:name], udid: addr)
        end

        if ios_devices.any? { |d| d[:udid] == addr }
          return Entry.new(name, "ios", udid: addr)
        end

        raise "cannot tell what #{addr} is — run `octo devices search`, then add by serial/UDID, or use an ip for wireless adb"
      end

      private def self.validate_name(name : String) : Nil
        raise "bad device name: #{name.inspect} (letters/digits/-/_)" unless name =~ /^[A-Za-z][A-Za-z0-9_-]*$/
        raise "reserved name: #{name}" if RESERVED.includes?(name) || BUILTINS.includes?(name)
      end

      def self.remove(name : String) : Nil
        entries = load
        entry = entries.delete(name) || raise "unknown device: #{name} — see `octo devices list`"
        save(entries)
        puts "removed #{name} (#{entry.desc})"
      end

      # `octo device connect <name>` — force the reconnect flow for one
      # device (`devices list` stays a pure query): a wifi android goes
      # through the mDNS/identity/port dance and self-heals the
      # registry on success; everything else just reports its state.
      def self.connect(name : String) : Nil
        entry = load[name]? || unknown(name)
        case
        when entry.platform == "android" && (entry.ip || entry.model)
          if (t = wifi_transport!(entry))
            puts "connected #{name}: #{Cmd.green(t[:serial])}#{t[:model] ? " (#{t[:model]})" : ""}"
          else
            raise "#{name} (#{entry.addr}) is not reachable — on the phone: Settings → Developer options → Wireless debugging, screen unlocked, same wifi network:\n  1) the toggle is OFF → turn it ON;\n  2) already ON → switch it OFF and ON again — a phone silently stops advertising its connect service after a while, the restart re-announces it (a phone in deep sleep does not advertise itself)#{stale_mdns_hint(entry)}"
          end
        when s = entry.serial
          if (t = transports.find { |x| x[:serial] == s })
            puts "#{name}: #{t[:state]} (#{s})"
          else
            raise "#{name} (#{s}) is not attached — USB plugged in? see `octo devices list`"
          end
        when sim = entry.sim
          raise "simulators need no connect — `octo run #{name}` boots #{sim}"
        when u = entry.udid
          raise "ios phones connect over cable + trust — not an adb/wifi flow (#{u})"
        else
          raise "device #{name} has no serial/ip/model/udid/sim — fix #{PATH}"
        end
      end

      # Machine-readable connection id for scripts (Rakefile): the
      # transport the name resolves to RIGHT NOW (wifi entries resolve
      # fresh — the port rotates), the UDID, or the sim name. Built-ins
      # print the current best candidate; empty output = fall back to
      # the default flow.
      def self.print_id(name : String) : Nil
        case name
        when "android_simulator"
          if (e = connected_emulators.first?)
            puts e
          end
        when "ios_simulator"
          if (s = sims.find { |x| x[:state] == "booted" } || sims.first?)
            puts s[:name]
          end
        else
          puts resolve(name).id
        end
      end

      # -- octo devices list / search -------------------------------

      def self.cmd_list : Nil
        entries = load

        if entries.empty?
          puts "no named devices in #{PATH}"
          puts "  octo devices search            # see what is attached"
          puts "  octo device add <addr> <name>  # name one"
        else
          puts "named devices (#{PATH}):"
          entries.each do |name, e|
            status = status_of(e)
            printf "  %-16s %-8s %s\n", name, e.platform,
              status.sub(/^connected/, Cmd.green("connected"))
          end
        end

        puts "\nbuilt-ins:"
        printf "  %-16s %-8s %s\n", "android_simulator", "android",
          connected_emulators.first?.try { |s| "booted (#{s})" } ||
          avds.first?.try { |a| "available (AVD #{a}, not booted)" } ||
          "not found (no emulator connected, no AVD)"
        booted = sims.find { |s| s[:state] == "booted" }
        iphone = sims.find { |s| s[:name].starts_with?("iPhone") }
        printf "  %-16s %-8s %s\n", "ios_simulator", "ios",
          booted.try { |s| "booted (#{s[:name]})" } ||
          iphone.try { |s| "available (#{s[:name]}, not booted)" } ||
          "not found (no simulator)"

        unless (unnamed = unnamed_detected).empty?
          puts "\ndetected, not named yet — octo device add <addr> <name>:"
          unnamed.each { |line| puts "  #{line}" }
        end
      end

      private def self.status_of(e : Entry) : String
        if e.platform == "android" && (e.serial || e.ip || e.model)
          if (t = current_transport(e))
            return "connected (#{t[:serial]}#{t[:model] ? " #{t[:model]}" : ""})" if t[:state] == "device"
            return "#{t[:state]} (#{t[:serial]})"
          end
          hint = e.ip && !e.serial ? " — octo device connect #{e.name}" : ""
          return "not connected (#{e.addr})#{hint}"
        end
        # sim entries carry a udid too (their simctl UDID) — the
        # simulator status wins over the physical-phone one
        if sim = e.sim
          return sims.find { |s| s[:name] == sim }.try { |s| "simulator, #{s[:state]}" } ||
                 "simulator missing (#{sim})"
        end
        if u = e.udid
          return ios_devices.find { |d| d[:udid] == u }.try { |d| "connected (#{d[:name]})" } ||
                 "not connected (#{u})"
        end
        "no serial/ip/udid/sim in #{PATH}"
      end

      # The transport the android entry would use now — read-only,
      # no `adb connect` side effects (list must stay a query).
      private def self.current_transport(e : Entry) : Transport?
        ts = transports
        if s = e.serial
          return ts.find { |x| x[:serial] == s }
        end
        if ip = e.ip
          if (t = ts.find { |x| x[:serial] == ip || x[:serial].starts_with?("#{ip}:") })
            return t
          end
        end
        if m = e.model
          return ts.find { |x| x[:model] == m }
        end
        nil
      end

      # Attached hardware that no registry name covers.
      private def self.unnamed_detected : Array(String)
        entries = load
        named = entries.values.flat_map { |e| [e.serial, e.udid, e.model].compact }
        lines = [] of String
        transports.each do |t|
          next if t[:serial].starts_with?("emulator") # built-in android_simulator covers them
          next if named.includes?(t[:serial]) || named.includes?(t[:model])
          next if t[:serial].starts_with?("adb-") # mDNS mirror of a wifi phone already shown
          hint = t[:serial].includes?(".") ?
                 "octo device add #{t[:serial].split(':')[0]? || t[:serial]} <name>" :
                 "octo device add #{t[:serial]} <name>"
          lines << "android  #{t[:serial]} (#{t[:model] || "no model"}#{t[:state] == "device" ? "" : ", #{t[:state]}"})  → #{hint}"
        end
        ios_devices.each do |d|
          next if named.includes?(d[:udid])
          lines << "ios      #{d[:udid]} (#{d[:name]})  → octo device add #{d[:udid]} <name>"
        end
        lines
      end

      def self.cmd_search : Nil
        entries = load

        puts "adb devices (serial, model, state):"
        any = false
        transports.each do |t|
          any = true
          owner = entries.find { |n, e| e.serial == t[:serial] || e.model == t[:model] }
          tag = t[:serial].starts_with?("emulator") ? "built-in android_simulator" :
                (owner ? owner.not_nil![0] : "octo device add #{t[:serial].split(':')[0]? || t[:serial]} <name>")
          puts "  android  #{t[:serial]}  #{t[:model] || "-"}  #{t[:state]}  — #{tag}"
        end
        puts "  — none —" unless any
        puts "  wireless: octo device add <ip> <name>  (paired phones auto-connect via mDNS)"

        unless (pairings = mdns_services.select { |s| s[:type] == "_adb-tls-pairing._tcp" }).empty?
          puts "\nwifi pairing (the phone shows its pairing dialog right now):"
          pairings.each { |s| puts "  android  #{s[:addr]}  — octo device add android <name> #{s[:addr]} <code>" }
        end

        puts "\nios physical (devicectl):"
        any = false
        ios_devices.each do |d|
          any = true
          owner = entries.find { |n, e| e.udid == d[:udid] }
          tag = owner ? owner.not_nil![0] : "octo device add #{d[:udid]} <name>"
          puts "  ios  #{d[:udid]}  #{d[:name]}  — #{tag}"
        end
        puts "  — none —" unless any

        puts "\nios simulators (simctl):"
        any = false
        sims.each do |s|
          any = true
          owner = entries.find { |n, e| e.sim == s[:name] || e.udid == s[:udid] }
          tag = owner ? owner.not_nil![0] : "octo device add #{s[:udid]} <name>"
          puts "  ios-sim  #{s[:name]}  #{s[:udid]}  #{s[:state]}  — #{tag}"
        end
        puts "  — none —" unless any

        puts "\nandroid AVDs (not booted):"
        any = false
        avds.each do |a|
          any = true
          puts "  android  AVD #{a} — built-in android_simulator boots it"
        end
        puts "  — none —" unless any
      end
    end
  end
end
