# Single-instance gate: a per-user UNIX-socket is both the LOCK and
# the BUS (the positron.cr deep-links scheme, minus its URL plugin
# plumbing).
#
#   Egui.run(app, title: "MyApp")       # gate ON by default
#   Egui.run(app, title: "MyApp", single_instance: false)  # explicit opt-out
#   EGUI_NO_SINGLE_INSTANCE=1           # env opt-out (tooling, A/B probes)
#
# The first copy binds egui-<id>.sock — $XDG_RUNTIME_DIR (Linux),
# %LOCALAPPDATA% (Win32, AF_UNIX on Win10+), $TMPDIR (macOS, the
# per-user /var/folders/… tree). Binding is the atomic claim: a second
# copy that finds the socket LIVE sends "focus" plus its ARGV lines to
# the first copy and exits — before any window/audio/camera init, so
# the driver calls #acquire at the very top of run. The refused copy
# prints an error to stderr before it exits (Egui::Log.error — the
# driver-side message; the module itself stays a silent primitive).
#
# Crash safety: a socket file survives its owner (the OS does not reap
# it), so #acquire probes an existing file and removes it when nobody
# answers — a crashed instance never locks the app out. Bind failures
# fail OPEN (warning, first instance): the feature must never block
# the app.
#
# The first copy's listener fiber (#listen) raises the window
# (SystemPorts::Window.focus — driver no-op headless) and parks the
# forwarded args in #take_second_launch_args for the app to poll in
# #update. Android/iOS skip the gate entirely: the OS itself enforces
# one app instance.

require "socket"

lib LibC
  fun getuid : UInt32
end

module Egui
  module SingleInstance
    @@server : UNIXServer? = nil
    @@app_id : String? = nil
    @@args : Array(String)? = nil

    # True when this process owns the instance slot: either it just
    # bound the socket, or the platform needs no gate (mobile). Call
    # once, before the driver builds anything; a false return means
    # "another copy is live — forward and exit".
    def self.acquire(app_id : String) : Bool
      @@app_id = app_id
      path = socket_path(app_id)
      return true unless path

      if File.exists?(path)
        return false if socket_alive?(path)
        # Stale: the owner died without cleanup. Nobody answers the
        # probe — the file is a corpse, safe to unlink.
        begin
          File.delete(path)
        rescue
        end
      end

      @@server = UNIXServer.new(path)
      true
    rescue ex
      Egui::Log.warn "single-instance: lock unavailable (#{ex.message}) — continuing"
      true
    end

    # Release the slot (specs; apps never need this — the OS probe
    # handles a dead owner). Idempotent.
    def self.release : Nil
      if (id = @@app_id) && (path = socket_path(id))
        begin
          File.delete(path)
        rescue
        end
      end
      if (server = @@server)
        begin
          server.close
        rescue
        end
      end
      @@server = nil
      @@app_id = nil
      @@args = nil
    end

    # Serve the bus: the first copy accepts "focus" (+ optional ARGV
    # lines) messages from later launches. The handler side effects
    # (window raise through the driver's command mailbox, args stash)
    # are safe from any thread. Call once after a successful #acquire.
    #
    # WHERE the loop runs matters as much as the loop itself. When the
    # driver parks the MAIN thread inside sapp_run for the app's whole
    # lifetime — every macOS loop flavor (the inverted detached loop,
    # the legacy one) and Linux/Win32's EGUI_RENDER_THREAD=0 legacy
    # fallback — the DEFAULT execution context's scheduler never turns
    # again, and a plain-spawned fiber here sleeps forever: the bus
    # never answers, the second copy's "focus" evaporates, the window
    # never raises. A dedicated Concurrent context owns its worker
    # thread, alive independently of the parked main one (the
    # run_detached_mac precedent — a raw Thread.new would die on its
    # first evented read under the EC runtime; Concurrent itself needs
    # no compile flag in a default Crystal build, only preview_mt/
    # without_mt conflict with it). The detached Linux/Win32 loop (the
    # default there) runs A — and the scheduler — on the main thread,
    # so the plain spawn stays. One lazily-created context is reused
    # across #listen calls (specs): no thread churn.
    # The Concurrent context is needed on the parked-main flavors only
    # (macOS non-iOS — see #listen below); the annotation is flag-scoped
    # because Crystal 1.20 (the iOS cross-compiler) gates
    # Fiber::ExecutionContext behind -Dpreview_mt/-Dexecution_context,
    # while 1.21 gates it behind !without_mt — the iOS/1.20 build and
    # the -Dwithout_mt android build must never reference the type.
    {% unless flag?(:ios) || flag?(:without_mt) %}
      @@listener_ctx : Fiber::ExecutionContext::Concurrent? = nil
    {% end %}

    def self.listen : Nil
      server = @@server
      return unless server

      parked_main = {% if flag?(:darwin) && !flag?(:ios) %}
                     true
                   {% else %}
                     ENV["EGUI_RENDER_THREAD"]? == "0"
                   {% end %}
      if parked_main
        {% if flag?(:ios) || flag?(:without_mt) %}
          # 1.20 iOS cross-compiler / -Dwithout_mt android build: no
          # Fiber::ExecutionContext (see the annotation note above) —
          # a plain spawn; parked-main is a desktop-macOS/legacy
          # concern, and android's render-thread pump keeps the
          # scheduler turning anyway.
          spawn { accept_loop(server) }
        {% else %}
          ctx = @@listener_ctx ||= Fiber::ExecutionContext::Concurrent.new("egui-si")
          ctx.spawn { accept_loop(server) }
        {% end %}
      else
        spawn { accept_loop(server) }
      end
    end

    private def self.accept_loop(server : UNIXServer) : Nil
      loop do
        client = begin
          server.accept? || break
        rescue
          break # closed under us (release): the bus is done
        end
        begin
          client.read_timeout = 2.seconds
          lines = [] of String
          while (line = client.gets.try(&.strip))
            break if line.empty? # blank line = end of message
            lines << line
          end
          client.close
          handle(lines) unless lines.empty?
        rescue
          begin
            client.close
          rescue
          end
        end
      end
    end

    # Args the most recent second copy forwarded, nil when none yet.
    # Consuming: the next call returns nil until a new message parks
    # fresh args — apps poll this in #update, like a mailbox.
    def self.take_second_launch_args : Array(String)?
      args = @@args
      @@args = nil
      args
    end

    # The second copy's half: deliver "focus" + args to the live
    # owner. Best effort — an owner dying between #acquire's probe and
    # this connect just means nobody raises a window; exit anyway.
    def self.forward(app_id : String, args : Array(String) = ARGV) : Nil
      path = socket_path(app_id)
      return unless path

      begin
        client = UNIXSocket.new(path)
        client.puts "focus"
        args.each { |a| client.puts a }
        client.flush
        client.close
      rescue
      end
    end

    # The socket path for this app id, nil when the platform needs no
    # gate. Public for specs (stale-socket fixtures poke it directly).
    def self.socket_path(app_id : String) : String?
      {% if flag?(:android) || flag?(:ios) %}
        nil
      {% else %}
        base = socket_dir
        name = capped_name(base, app_id)
        File.join(base, name)
      {% end %}
    end

    # AF_UNIX sun_path ceiling: 104 bytes incl NUL on macOS — the
    # strictest of the three desktops — so 103 usable for the whole
    # path. A slug that would push the joined path over it is SHRUNK
    # here instead of failing the bind: a long or localized app id
    # must not silently kill the gate with ENAMETOOLONG (the slug is
    # pure ASCII, so byte truncation cannot split a character).
    MAX_SOCKET_PATH = 103

    private def self.socket_dir : String
      {% if flag?(:win32) %}
        ENV["LOCALAPPDATA"]? || ENV["TEMP"]? || Dir.tempdir
      {% elsif flag?(:darwin) %}
        ENV["TMPDIR"]? || Dir.tempdir
      {% else %}
        # uid namespacing: the /tmp fallback (no XDG_RUNTIME_DIR —
        # containers, exotic init) is user-shared, unlike the
        # runtime dir, which systemd scopes per user.
        ENV["XDG_RUNTIME_DIR"]? ||
          File.join(Dir.tempdir, "egui-cr-#{LibC.getuid}")
      {% end %}
    end

    private def self.capped_name(base : String, app_id : String) : String
      name = "egui-#{slug(app_id)}.sock"
      overflow = File.join(base, name).bytesize - MAX_SOCKET_PATH
      return name if overflow <= 0
      keep = name.bytesize - overflow
      # Degenerate base (≥ the whole budget alone): a 1-char name; the
      # bind still fails and #acquire's rescue fails open — backstop.
      keep = 1 if keep < 1
      name[0, keep]
    end

    private def self.handle(lines : Array(String)) : Nil
      # "focus" rides first; the rest are the sender's ARGV lines.
      Egui::SystemPorts::Window.focus if lines.first? == "focus"
      args = lines.select(&.!= "focus")
      @@args = args unless args.empty?
    end

    # A live owner answers a connect; a corpse's file raises (ECONNREFUSED
    # et al) and reads as dead.
    private def self.socket_alive?(path : String) : Bool
      client = UNIXSocket.new(path)
      client.close
      true
    rescue
      false
    end

    private def self.slug(app_id : String) : String
      app_id.gsub(/[^a-zA-Z0-9_.-]/, "-")
    end
  end
end
