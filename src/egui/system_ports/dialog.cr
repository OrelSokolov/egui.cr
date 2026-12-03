# System ports OpenFileDialog / SaveFileDialog: native file pickers.
#
# Linux/BSD shell out to `zenity` (GNOME &c) or `kdialog` (KDE), the
# common toolkit-free way to get a native dialog; macOS shells out to
# `osascript` (AppleScript `choose file` / `choose file name`). Windows
# runs the WinForms picker through PowerShell (`System.Windows.Forms` —
# part of the OS, no extra dependency); the script travels base64-
# encoded (`-EncodedCommand`) so titles, filters and paths need no
# quoting gymnastics. iOS goes through UIDocumentPickerViewController
# (the system Files browser): open copies the pick into the sandbox, so
# the returned path needs no permissions; save moves a temp file to
# the chosen destination and returns that path; pick-folder returns a
# folder URL (security-scoped). Android runs the SAF pickers
# (ACTION_OPEN_DOCUMENT &c) through the sysport JNI bridge
# (system_ports/android.cr) — open picks are copied into the app's
# cache dir and delivered as local file paths (the desktop contract;
# a content:// URI arrives only as the copy-failure fallback).
# Save/tree results stay URIs: SAF URIs are never paths — route them
# through `SystemPorts::Storage` (resolve_pick + the proxied tree
# ops), which owns all non-app-dir storage access on Android.
#
# The call is NEVER blocking: `show` only starts a request and returns
# immediately. The dialog itself runs in its own fiber (`AsyncDialogs`)
# and the blocking `Process.run` suspends that fiber alone — the frame
# loop keeps rendering while the picker is open. The chosen path (or
# nil on cancel) arrives in the `on_done` callback on a later frame,
# dispatched by the backend's `AsyncDialogs.pump` before `app.update`,
# so callbacks always run in the main fiber and may touch app state.
#
# `OpenFileDialog.show_multiple` is the pick-several-files flavor: the
# backends transport the picks as ONE newline-joined string (the wire
# format of AsyncDialogs never changes) and the public wrapper splits
# it into an Array(String) before the callback.

module Egui
  module SystemPorts
    module OpenFileDialog
      # Start a non-blocking open-file dialog. Returns immediately;
      # `on_done` receives the chosen path, or nil on cancel / when no
      # dialog tool is available, on a later frame.
      #
      # * *title*   — dialog window title.
      # * *filters* — glob patterns, e.g. `["*.png", "*.jpg"]`; empty
      #               means all files.
      # * *directory* — where the dialog starts.
      def self.show(title : String = "Open file",
                    filters : Array(String) = [] of String,
                    directory : String? = nil,
                    &on_done : String? ->) : Nil
        cb = on_done # block args don't resolve through {% if %} branches
        {% if flag?(:android) %}
          # SAF picker (ACTION_OPEN_DOCUMENT); the Java side copies the
          # picked document into the app's cache dir (background thread)
          # and the pick arrives via the sysport ring as a LOCAL file
          # path — the same contract as the desktop dialog. A
          # content:// URI only ever arrives as the copy-failure
          # fallback. `directory` is not mappable to SAF
          # (EXTRA_INITIAL_URI needs a document tree grant) — ignored.
          req = AsyncDialogs.start_detached(cb)
          Android.saf_open(Android::SAF_OPEN, title,
                           Android.mime_for(filters), nil, req)
        {% else %}
          AsyncDialogs.start(->{ Dialogs.open(title, filters, directory) }, cb)
        {% end %}
      end

      # Split the newline-joined multi-pick wire format back into
      # paths; empty lines (a trailing separator from some dialog
      # tools) drop out. Empty / nil input is nil (cancel).
      def self.split_paths(joined : String?) : Array(String)?
        return nil unless joined
        paths = joined.split('\n').reject(&.empty?)
        paths.empty? ? nil : paths
      end

      # Start a non-blocking pick-SEVERAL-files dialog. Same async
      # contract as .show, but `on_done` receives the chosen paths as an
      # array (never empty — cancel / no dialog tool gives nil). The
      # backends transport the picks as one newline-joined string (the
      # AsyncDialogs wire format never changes); Android delivers
      # local cache-copy paths the same way, one per line.
      def self.show_multiple(title : String = "Open files",
                             filters : Array(String) = [] of String,
                             directory : String? = nil,
                             &on_done : Array(String)? ->) : Nil
        cb = on_done # block args don't resolve through {% if %} branches
        {% if flag?(:android) %}
          # SAF picker with EXTRA_ALLOW_MULTIPLE; the Java side copies
          # each picked document into the cache dir (background thread)
          # and the picks arrive via the sysport ring as newline-joined
          # LOCAL file paths.
          req = AsyncDialogs.start_detached(->(joined : String?) do
            cb.call(split_paths(joined))
          end)
          Android.saf_open(Android::SAF_OPEN_MULTI, title,
                           Android.mime_for(filters), nil, req)
        {% else %}
          AsyncDialogs.start(
            ->{ Dialogs.open_multiple(title, filters, directory) },
            ->(joined : String?) { cb.call(split_paths(joined)) })
        {% end %}
      end
    end

    module SaveFileDialog
      # Start a non-blocking save-file dialog. Returns immediately;
      # `on_done` receives the chosen path, or nil on cancel / when no
      # dialog tool is available, on a later frame.
      def self.show(title : String = "Save file",
                    filters : Array(String) = [] of String,
                    directory : String? = nil,
                    default_name : String? = nil,
                    &on_done : String? ->) : Nil
        cb = on_done # block args don't resolve through {% if %} branches
        {% if flag?(:android) %}
          # SAF ACTION_CREATE_DOCUMENT; `default_name` pre-fills the
          # suggested name (EXTRA_TITLE), `directory` — as above.
          req = AsyncDialogs.start_detached(cb)
          Android.saf_open(Android::SAF_SAVE, title,
                           Android.mime_for(filters), default_name, req)
        {% elsif flag?(:ios) %}
          # UIDocumentPickerViewController export mode: the system moves
          # an empty temp file named `default_name` to the chosen
          # destination — the callback receives that destination path
          # (later writes to it may need security scope).
          AsyncDialogs.start(->{ Ios.document_pick(Ios::PICK_SAVE, "",
                                                   default_name) }, cb)
        {% else %}
          AsyncDialogs.start(
            ->{ Dialogs.save(title, filters, directory, default_name) }, cb)
        {% end %}
      end
    end

    module PickFolderDialog
      # Start a non-blocking pick-a-DIRECTORY dialog. Returns
      # immediately; `on_done` receives the chosen folder's root handle,
      # or nil on cancel / no dialog tool / an unusable pick, on a later
      # frame. Same async contract as OpenFileDialog.show.
      #
      # The result is NOT a path: pass it through
      # `SystemPorts::Storage.resolve_pick` — on Android that turns the
      # SAF tree pick into a content:// root handle the Storage proxy
      # can read and write (scopes storage allows no POSIX paths
      # outside the app dirs); on desktop it validates the plain path.
      # Access the tree only through SystemPorts::Storage.
      #
      # * *title*     — dialog window title.
      # * *directory* — where the dialog starts.
      def self.show(title : String = "Choose folder",
                    directory : String? = nil,
                    &on_done : String? ->) : Nil
        cb = on_done # block args don't resolve through {% if %} branches
        {% if flag?(:android) %}
          # SAF ACTION_OPEN_DOCUMENT_TREE — a tree content:// URI
          # (the bridge takes the persistable grant right in
          # onActivityResult). resolve_pick/Storage consume it.
          req = AsyncDialogs.start_detached(cb)
          Android.saf_open(Android::SAF_TREE, title, "*/*", nil, req)
        {% elsif flag?(:ios) %}
          # UIDocumentPickerViewController with UTType.folder — a
          # folder URL (access needs a security-scoped bookmark).
          AsyncDialogs.start(->{ Ios.document_pick(Ios::PICK_FOLDER, "") }, cb)
        {% else %}
          AsyncDialogs.start(->{ Dialogs.pick_folder(title, directory) }, cb)
        {% end %}
      end
    end

    # Fiber-backed request registry behind the async dialogs.
    #
    # Delivery model: the worker fiber calls `on_done` itself the moment
    # `work` finishes (same thread, always BETWEEN frames — the backend
    # loop may be blocked in its scheduler wait, never mid-frame) and
    # bumps a delivered counter that the backend consumes as a
    # produce-a-frame trigger (`take_delivered`). With the detached
    # backend the scheduler runs fibers naturally, so completion also
    # knocks on the backend doorbell via `Egui::Driver::Base.current.wake`; with the
    # legacy single-thread backend (`sapp_run` never yields), the
    # backend gives the scheduler one bounded pass per frame
    # (`pump_pass`) — completions land during that pass and are counted
    # the same way.
    module AsyncDialogs
      # One in-flight dialog: its worker fiber and delivery callback.
      class Request
        def initialize(@on_done : String? ->)
        end

        property result : String? = nil
        property? done = false

        def complete : Nil
          @on_done.call(@result)
        end
      end

      @@pending = [] of Request
      @@delivered = 0

      # Start `work` in its own fiber; `on_done` fires when `work`
      # finishes (in that fiber — see the module comment).
      def self.start(work : -> String?, on_done : String? ->) : Request
        req = Request.new(on_done)
        @@pending << req
        spawn do
          req.result = work.call
          req.done = true
          @@pending.delete(req)
          @@delivered += 1
          begin
            req.complete
          rescue ex : Exception
            # on_done runs app code (open → play …) — a crash here must
            # reach the frame-path overlay (CrashReport), not die with a
            # bare stderr line: fibers don't propagate to their spawner.
            Egui::CrashReport.capture(ex)
          end
          Egui::Driver::Base.current.try &.wake
        end
        req
      end

      # Start a request whose result arrives from OUTSIDE a worker fiber:
      # a backend event drain (Android SAF — onActivityResult → native
      # ring → backend pump) calls #complete with the result between
      # frames. Desktop/dialog-tool paths never touch this.
      def self.start_detached(on_done : String? ->) : Request
        req = Request.new(on_done)
        @@pending << req
        req
      end

      # Deliver a detached request's result (idempotent per request).
      def self.complete(req : Request, result : String?) : Nil
        return if req.done?
        req.result = result
        req.done = true
        @@pending.delete(req)
        @@delivered += 1
        begin
          req.complete
        rescue ex : Exception
          # Same contract as the worker fiber: on_done is app code, and
          # the backend pumps run OUTSIDE the frame's update rescue.
          Egui::CrashReport.capture(ex)
        end
      end

      # Count an out-of-band port delivery — a completion that ran
      # outside a Request (the MessageBox confirm answers) — so the
      # backend's idle check still runs a full frame for it.
      def self.note_delivered : Nil
        @@delivered += 1
      end

      # True while at least one dialog is open — for spinners etc.
      def self.pending? : Bool
        !@@pending.empty?
      end

      # Legacy backend crutch: one bounded scheduler pass per frame so
      # worker fibers advance inside sapp_run's blocking C loop. The
      # detached backend never calls this — its fibers run between
      # frames on their own.
      def self.pump_pass : Nil
        unless @@pending.empty?
          select
          when timeout(1.milliseconds)
          end
        end
      end

      # Consume the completed-request count — their callbacks already
      # ran; the count only tells the backend a full frame must follow.
      def self.take_delivered : Int32
        n = @@delivered
        @@delivered = 0
        n
      end
    end

    # Dialog-tool plumbing shared by the dialog-based system ports:
    # zenity/kdialog on Linux/BSD, osascript (AppleScript) on macOS;
    # on Windows this module also hosts the PowerShell runner used by
    # the notification port and the headless (no-backend) fallback of
    # the file dialogs.
    module Dialogs
      @@tool : String?

      # Native file-dialog runner installed by the backend when it has
      # a platform picker (Win32 IFileDialog via the sokol shim thread —
      # instant, Explorer-native, no PowerShell/.NET startup cost;
      # UIDocumentPickerViewController on iOS — the system Files
      # browser, open only here: save and pick-folder go through
      # system_ports/ios.cr directly, they have no filter/directory
      # plumbing to share).
      # Called inside the AsyncDialogs worker fiber: it may block that
      # fiber alone. Installed only on win32 and iOS; nil = headless
      # build → the fail-fast/PowerShell fallbacks take over.
      # Args: save, multiple, title, filters, directory, default_name;
      # returns one path, or newline-JOINED paths when multiple.
      @@native : ((Bool, Bool, String, Array(String), String?, String?) -> String?)?

      def self.use_native_dialogs(&runner : Bool, Bool, String,
                                  Array(String), String?,
                                  String? -> String?) : Nil
        @@native = runner
      end

      # Drop an installed native runner — the subprocess fallback takes
      # over again. Spec hygiene; apps rarely need this.
      def self.use_native_dialogs : Nil
        @@native = nil
      end

      # First available dialog helper on PATH: "osascript" on macOS,
      # "zenity" or "kdialog" on Linux/BSD, or nil. Windows never needs
      # one — the ports go through PowerShell/Win32.
      def self.tool : String?
        {% if flag?(:win32) %}
          nil
        {% else %}
          @@tool ||=
            if {{ flag?(:darwin) }}
              which("osascript")
            else
              which("zenity") || which("kdialog")
            end
        {% end %}
      end

      # First entry on PATH named `name` that is executable, or nil.
      def self.which(name : String) : String?
        {% if flag?(:win32) %}
          # No execute bits on Windows: existence of name+PATHEXT in a
          # PATH directory is the "executable" test.
          exts = ENV["PATHEXT"]?.try(&.split(';')) || [".exe", ".bat", ".cmd"]
          ENV["PATH"]?.try &.split(';').each do |dir|
            next if dir.empty?
            exts.each do |ext|
              return name if File.file?(File.join(dir, "#{name}#{ext}"))
            end
          end
        {% else %}
          ENV["PATH"]?.try &.split(':').each do |dir|
            next if dir.empty?
            path = File.join(dir, name)
            return name if executable?(path)
          end
        {% end %}
      end

      EXEC_BITS = File::Permissions::OwnerExecute |
                  File::Permissions::GroupExecute |
                  File::Permissions::OtherExecute

      {% unless flag?(:win32) %}
        private def self.executable?(path : String) : Bool
          info = File.info?(path)
          !info.nil? && !(info.not_nil!.permissions & EXEC_BITS).to_i.zero?
        end
      {% end %}

      # The blocking dialog runners are protected: the only public path
      # is the fiber-backed `OpenFileDialog.show` / `SaveFileDialog.show`
      # — a dialog must never block the caller's fiber.

      protected def self.open(title : String, filters : Array(String),
                              directory : String?) : String?
        {% if flag?(:ios) %}
          # iOS: UIDocumentPickerViewController via the backend's native
          # runner (the system Files browser; the pick is copied into the
          # sandbox, so the returned path needs no extra permissions).
          # Headless builds (no runner installed) fail fast with nil.
          if (runner = @@native)
            runner.call(false, false, title, filters, directory, nil)
          else
            nil
          end
        {% else %}
        {% if flag?(:win32) %}
          if (runner = @@native)
            runner.call(false, false, title, filters, directory, nil)
          else
            ps_dialog("OpenFileDialog", title, filters, directory, nil, false)
          end
        {% elsif flag?(:darwin) %}
          mac_choose_file(title, filters, directory)
        {% else %}
          case tool
          when "zenity"
            args = ["--file-selection", "--title=#{title}"]
            args << "--file-filter=Files | #{filters.join(" ")}" unless filters.empty?
            args << "--filename=#{File.join(directory, "/")}" if directory
            run("zenity", args)
          when "kdialog"
            args = ["--getopenfilename", directory || Dir.current]
            args << filters.join(" ") unless filters.empty?
            args.concat(["--title", title])
            run("kdialog", args)
          end
        {% end %}
        {% end %}
      end

      # The multi-pick twin of .open: newline-joined paths, or nil on
      # cancel / when no dialog tool is available. Only the open flavor
      # exists — saving several files at once is not a platform idiom.
      protected def self.open_multiple(title : String, filters : Array(String),
                                       directory : String?) : String?
        {% if flag?(:ios) %}
          # iOS: same runner, multiple flag on (allowsMultipleSelection).
          if (runner = @@native)
            runner.call(false, true, title, filters, directory, nil)
          else
            nil
          end
        {% else %}
        {% if flag?(:win32) %}
          if (runner = @@native)
            runner.call(false, true, title, filters, directory, nil)
          else
            ps_dialog("OpenFileDialog", title, filters, directory, nil, true)
          end
        {% elsif flag?(:darwin) %}
          mac_choose_files(title, filters, directory)
        {% else %}
          # zenity/kdialog both take a switch for multi-select; a newline
          # separator keeps the output on the AsyncDialogs wire format
          # without a second round of escaping.
          case tool
          when "zenity"
            args = ["--file-selection", "--multiple", "--separator=\n",
                    "--title=#{title}"]
            args << "--file-filter=Files | #{filters.join(" ")}" unless filters.empty?
            args << "--filename=#{File.join(directory, "/")}" if directory
            run("zenity", args)
          when "kdialog"
            # (--seperator is kdialog's own historical misspelling; the
            # correctly spelled variant only exists in newer releases.)
            args = ["--getopenfilename", directory || Dir.current]
            args << filters.join(" ") unless filters.empty?
            args.concat(["--seperator", "\n", "--multiple", "--title", title])
            run("kdialog", args)
          end
        {% end %}
        {% end %}
      end

      protected def self.save(title : String, filters : Array(String),
                              directory : String?, default_name : String?) : String?
        {% if flag?(:ios) %}
          # iOS: same as open — fail fast with nil (cancel).
          nil
        {% else %}
        {% if flag?(:win32) %}
          if (runner = @@native)
            runner.call(true, false, title, filters, directory, default_name)
          else
            ps_dialog("SaveFileDialog", title, filters, directory, default_name, false)
          end
        {% elsif flag?(:darwin) %}
          mac_choose_file_name(title, directory, default_name)
        {% else %}
          case tool
          when "zenity"
            args = ["--file-selection", "--save", "--title=#{title}"]
            args << "--file-filter=Files | #{filters.join(" ")}" unless filters.empty?
            args << "--filename=#{File.join(directory || Dir.current, default_name || "")}"
            run("zenity", args)
          when "kdialog"
            start = File.join(directory || Dir.current, default_name || "")
            args = ["--getsavefilename", start]
            args << filters.join(" ") unless filters.empty?
            args.concat(["--title", title])
            run("kdialog", args)
          end
        {% end %}
        {% end %}
      end

      # Pick a directory (zenity `--directory`, kdialog
      # `--getexistingdirectory`, AppleScript `choose folder`, WinForms
      # FolderBrowserDialog on Windows): nil on cancel.
      protected def self.pick_folder(title : String, directory : String?) : String?
        {% if flag?(:ios) %}
          # iOS: same as open — fail fast with nil (cancel).
          nil
        {% else %}
        {% if flag?(:win32) %}
          script = String.build do |s|
            s << "Add-Type -AssemblyName System.Windows.Forms\n"
            s << "$d = New-Object System.Windows.Forms.FolderBrowserDialog\n"
            s << "$d.Description = " << ps_sq(title) << "\n"
            s << "$d.SelectedPath = " << ps_sq(directory) << "\n" if directory
            s << "if ($d.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { exit 1 }\n"
            s << "Write-Output $d.SelectedPath\n"
          end
          run_powershell(script)
        {% elsif flag?(:darwin) %}
          script = String.build do |sb|
            sb << "POSIX path of (choose folder with prompt \"#{as_quote(title)}\""
            sb << " default location (POSIX file \"#{as_quote(directory)}\")" if directory
            sb << ")"
          end
          run("osascript", ["-e", script])
        {% else %}
          case tool
          when "zenity"
            args = ["--file-selection", "--directory", "--title=#{title}"]
            args << "--filename=#{File.join(directory, "/")}" if directory
            run("zenity", args)
          when "kdialog"
            args = ["--getexistingdirectory", directory || Dir.current]
            args.concat(["--title", title])
            run("kdialog", args)
          end
        {% end %}
        {% end %}
      end

      # Run the dialog tool; nil unless it exited 0 with output.
      def self.run(name : String, args : Array(String)) : String?
        output = IO::Memory.new
        status = run_tool(name, args, output)
        return nil unless status.success?
        result = output.to_s.strip
        result.empty? ? nil : result
      end

      # Run a tool and report only whether it exited 0 (cancel → false).
      def self.run?(name : String, args : Array(String)) : Bool
        run_tool(name, args, IO::Memory.new).success?
      end

      {% if flag?(:darwin) %}
        # Spawn a dialog tool and wait WITHOUT the stdlib's signal-based
        # wake. Process#wait parks the calling fiber on a channel only
        # Crystal::System::SignalChildHandler.call delivers — from the
        # "signal-loop" fiber living in the DEFAULT execution context.
        # On the inverted macOS loop (driver/sokol.cr run_detached_mac)
        # the default context's only worker is the main thread, parked
        # inside AppKit's sapp_run for the whole app lifetime: the
        # signal loop never runs, the channel is never sent, and every
        # dialog worker fiber (AsyncDialogs → osascript here) sleeps
        # forever — the picker opens, the chosen path never arrives.
        #
        # Reap by POLLING waitpid(pid, WNOHANG) ourselves — same fix as
        # NanoSVG::FontStore's fc_match — so nothing depends on stdlib
        # internals: the pipes' copy fibers are caller-context evented
        # IO and work anywhere; a live signal loop (legacy loop,
        # EGUI_RENDER_THREAD=0) just wins the reap race and we see
        # ECHILD, in which case the exit status was delivered into the
        # stdlib's own channel and #wait collects it normally.
        private def self.run_tool(name : String, args : Array(String),
                                  output : IO) : Process::Status
          proc = Process.new(name, args, output: output,
            error: IO::Memory.new)
          loop do
            pid = LibC.waitpid(proc.pid, out exit_code, LibC::WNOHANG)
            if pid == proc.pid
              # reaped by us: the stdlib channel never got the code, so
              # do NOT #wait (that receive would park forever on the
              # inverted loop) — close the pipes and report directly
              proc.close
              return Process::Status.new(system_exit_status: exit_code)
            end
            if pid == -1 && Errno.value == Errno::ECHILD
              # a live signal loop reaped it underneath us — its exit
              # code is in the stdlib channel, #wait drains it fine
              return proc.wait
            end
            sleep 15.milliseconds
          end
        end
      {% else %}
        # Non-darwin: the detached loops run the A side on the main
        # thread (default context alive → signal loop alive), the
        # legacy loops pump the scheduler every frame — the stdlib's
        # blocking wait wakes fine as-is.
        private def self.run_tool(name : String, args : Array(String),
                                  output : IO) : Process::Status
          Process.run(name, args, output: output, error: IO::Memory.new)
        end
      {% end %}

      # Fire-and-forget process: launch without waiting and report only
      # whether it started. For launchers whose exit code means nothing
      # (explorer) and for work that must not block the frame.
      def self.spawn(name : String, args : Array(String)) : Bool
        Process.new(name, args, output: Process::Redirect::Close,
          error: Process::Redirect::Close)
        true
      rescue
        false
      end

      {% if flag?(:win32) %}
        # Run `script` in powershell.exe and return its trimmed stdout;
        # nil on non-zero exit (cancel) or empty output. The script is
        # passed as UTF-16LE base64 (`-EncodedCommand`), immune to
        # quoting in titles/filters/paths; `-STA` because WinForms
        # dialogs require a single-threaded apartment.
        def self.run_powershell(script : String) : String?
          encoded = Base64.strict_encode(script.encode("UTF-16LE"))
          output = IO::Memory.new
          status = Process.run("powershell",
            ["-NoProfile", "-NonInteractive", "-STA", "-EncodedCommand", encoded],
            output: output, error: IO::Memory.new)
          return nil unless status.success?
          result = output.to_s.strip
          result.empty? ? nil : result
        end

        # Fire-and-forget PowerShell: spawn without waiting and report
        # only whether the process launched (notifications must not
        # block the frame while the balloon shows).
        def self.spawn_powershell(script : String) : Bool
          encoded = Base64.strict_encode(script.encode("UTF-16LE"))
          spawn("powershell",
            ["-NoProfile", "-NonInteractive", "-EncodedCommand", encoded])
        end

        # A WinForms open/save picker: nil unless the user confirmed a
        # path (`kind` is the WinForms class name). With *multiple* the
        # OpenFileDialog allows MultiSelect and the result is the picked
        # FileNames joined with newlines (the AsyncDialogs multi wire
        # format).
        protected def self.ps_dialog(kind : String, title : String,
                                     filters : Array(String),
                                     directory : String?,
                                     default_name : String?,
                                     multiple : Bool) : String?
          script = String.build do |s|
            s << "Add-Type -AssemblyName System.Windows.Forms\n"
            s << "$d = New-Object System.Windows.Forms." << kind << "\n"
            s << "$d.Multiselect = $true\n" if multiple
            s << "$d.Title = " << ps_sq(title) << "\n"
            s << "$d.Filter = " << ps_sq(ps_filter(filters)) << "\n"
            s << "$d.InitialDirectory = " << ps_sq(directory) << "\n" if directory
            s << "$d.FileName = " << ps_sq(default_name) << "\n" if default_name
            s << "$d.RestoreDirectory = $true\n"
            s << "if ($d.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { exit 1 }\n"
            if multiple
              s << "Write-Output ($d.FileNames -join [char]10)\n"
            else
              s << "Write-Output $d.FileName\n"
            end
          end
          run_powershell(script)
        end

        # PowerShell single-quoted literal: only ' needs escaping ('').
        protected def self.ps_sq(value : String) : String
          "'#{value.gsub('\'', "''")}'"
        end

        # WinForms filter string from glob patterns; empty means all.
        protected def self.ps_filter(filters : Array(String)) : String
          if filters.empty?
            "All files (*.*)|*.*"
          else
            pats = filters.join(";")
            "Files (#{pats})|#{pats}|All files (*.*)|*.*"
          end
        end
      {% end %}

      {% if flag?(:darwin) %}
        # --- macOS (osascript / AppleScript) --------------------------------

        # Escape `s` for an AppleScript double-quoted string literal.
        def self.as_quote(s : String) : String
          s.gsub('\\', "\\\\").gsub('"', "\\\"")
        end

        # `choose file` → POSIX path of the pick, or nil on cancel. Only
        # simple `*.ext` filter patterns map to AppleScript `of type`.
        protected def self.mac_choose_file(title : String, filters : Array(String),
                                           directory : String?) : String?
          script = String.build do |sb|
            sb << "POSIX path of (choose file with prompt \"#{as_quote(title)}\""
            exts = filters.map { |f| f.starts_with?("*.") ? f[2..] : nil }.compact
            unless exts.empty?
              sb << " of type {#{exts.map { |e| "\"#{as_quote(e)}\"" }.join(", ")}}"
            end
            sb << " default location (POSIX file \"#{as_quote(directory)}\")" if directory
            sb << ")"
          end
          run("osascript", ["-e", script])
        end

        # The multi-pick twin: `choose file with multiple selections
        # allowed` returns a LIST of aliases — collect each POSIX path
        # onto its own line (a trailing linefeed survives; the callback
        # wrapper drops empty lines). Nil on cancel.
        protected def self.mac_choose_files(title : String, filters : Array(String),
                                            directory : String?) : String?
          script = String.build do |sb|
            sb << "set theChoice to (choose file with prompt \"#{as_quote(title)}\""
            exts = filters.map { |f| f.starts_with?("*.") ? f[2..] : nil }.compact
            unless exts.empty?
              sb << " of type {#{exts.map { |e| "\"#{as_quote(e)}\"" }.join(", ")}}"
            end
            sb << " default location (POSIX file \"#{as_quote(directory)}\")" if directory
            sb << " with multiple selections allowed)\n"
            sb << "set out to \"\"\n"
            sb << "repeat with f in theChoice\n"
            sb << "  set out to out & (POSIX path of f) & linefeed\n"
            sb << "end repeat\n"
            sb << "return out"
          end
          run("osascript", ["-e", script])
        end

        # `choose file name` (the save dialog) → POSIX path, or nil on
        # cancel.
        protected def self.mac_choose_file_name(title : String, directory : String?,
                                                default_name : String?) : String?
          script = String.build do |sb|
            sb << "POSIX path of (choose file name with prompt \"#{as_quote(title)}\""
            sb << " default name \"#{as_quote(default_name)}\"" if default_name
            sb << " default location (POSIX file \"#{as_quote(directory)}\")" if directory
            sb << ")"
          end
          run("osascript", ["-e", script])
        end

        # `display dialog` — the MessageBox substrate. One OK button, or
        # Cancel+OK when *confirm*: osascript exits 0 only for OK (Cancel
        # raises "User canceled" → nonzero), which `run?` maps to a Bool.
        protected def self.mac_display_dialog(message : String, title : String,
                                              icon : String, confirm : Bool) : Bool
          buttons = confirm ? %({"Cancel", "OK"}) : %({"OK"})
          script = %(display dialog "#{as_quote(message)}" with title "#{as_quote(title)}" ) +
                   %(buttons #{buttons} default button "OK" with icon #{icon})
          run?("osascript", ["-e", script])
        end
      {% end %}
    end
  end
end
