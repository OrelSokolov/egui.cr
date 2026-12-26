# Process plumbing for the octo CLI (tools/octo.cr): every external
# tool call (crystal, clang, aapt, adb, simctl, …) goes through here so
# the builders stay one-liners and a failure aborts the build with a
# real exit code. Deliberately stdlib-only — the CLI must build and run
# without the native backend (no libegui_cr_sokol.a needed to build
# bin/octo itself).
#
# Nothing in this tree is required by src/egui.cr: applications never
# load the build tooling.

module Egui
  module Cmd
    # Magenta ▶ line — the repo scripts' log style (build_android.sh).
    def self.log(msg : String) : Nil
      printf "\e[1;35m▶ %s\e[0m\n", msg
    end

    # Green text — the "connected" state in `octo devices list`.
    def self.green(msg : String) : String
      "\e[32m#{msg}\e[0m"
    end

    # Red text — fatal errors (`error: …` must always stand out in the
    # build log, the counterpart of the yellow ▲ warning).
    def self.red(msg : String) : String
      "\e[31m#{msg}\e[0m"
    end

    # Yellow ▲ line — non-fatal problems: the build continues with a
    # documented fallback (e.g. an unusable assets:appicon).
    def self.warning(msg : String) : Nil
      printf "\e[1;33m▲ %s\e[0m\n", msg
    end

    # Run to completion with inherited stdio (the user sees compiler
    # diagnostics live). Raises on a non-zero exit. NOTE: Process.run
    # PIPES (and discards) the child's stdout/stderr by default — the
    # redirects below are what actually makes the stdio inherited; a
    # failing crystal/clang/aapt must print WHY it failed before the
    # raise fires.
    def self.run(*cmd : String, cwd : String? = nil,
                 env : Hash(String, String)? = nil, echo : Bool = true) : Nil
      log(cmd.join(" ")) if echo
      status = Process.run(cmd[0], cmd[1..], chdir: cwd, env: env,
        output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      unless status.success?
        raise "command failed (exit #{status.exit_code}): #{cmd.join(" ")}"
      end
    end

    # Array-args variant for commands assembled at runtime (splat call
    # sites require literal tuples). Same inherited stdio as #run.
    def self.run_args(cmd : String, args : Array(String),
                      cwd : String? = nil,
                      env : Hash(String, String)? = nil) : Nil
      log(([cmd] + args).join(" "))
      status = Process.run(cmd, args, chdir: cwd, env: env,
        output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
      unless status.success?
        raise "command failed (exit #{status.exit_code}): #{([cmd] + args).join(" ")}"
      end
    end

    # Run to completion quietly; false on a non-zero exit (probing for
    # emulators/keystores/… — never fatal).
    def self.run?(*cmd : String, cwd : String? = nil,
                  env : Hash(String, String)? = nil) : Bool
      Process.run(cmd[0], cmd[1..], chdir: cwd, env: env).success?
    end

    # Capture stdout (stderr passes through — error: STDERR below;
    # Process.run would otherwise pipe and discard it). Raises on a
    # non-zero exit.
    def self.capture(*cmd : String, cwd : String? = nil) : String
      out_io = IO::Memory.new
      status = Process.run(cmd[0], cmd[1..], chdir: cwd, output: out_io, error: STDERR)
      unless status.success?
        raise "command failed (exit #{status.exit_code}): #{cmd.join(" ")}"
      end
      out_io.to_s
    end

    # Dir.glob with a normalized pattern: Crystal's glob matches '/'
    # separators only, while File.join emits '\' on Windows — the raw
    # pattern silently matches NOTHING there (the whole cmd tree walks
    # directories through glob, so every call site goes through this).
    def self.glob(pattern : String) : Array(String)
      Dir.glob(pattern.gsub('\\', "/"))
    end

    # Locate an executable on PATH, plus the two brew prefixes (the
    # agent shells often run without the user's PATH; /usr/bin/java on
    # macOS is a stub that only errors at -version, so probe that too
    # where it matters).
    def self.which(bin : String) : String?
      # Windows PATH entries are ';'-separated (':' appears inside
      # drive letters, "C:\…") — splitting on ':' leaves one garbage
      # "directory" and nothing is ever found.
      sep = {{ flag?(:windows) ? ";" : ":" }}
      dirs = (ENV["PATH"]? || "").split(sep)
      dirs << "/opt/homebrew/bin" << "/usr/local/bin"
      dirs.each do |d|
        next if d.empty?
        # Windows binaries carry an extension (crystal.exe, rake.bat) —
        # CreateProcess/PATHEXT resolves them, a bare File.join does not.
        candidates = {{ flag?(:windows) ? %w[.exe .bat .cmd] + [""] : [""] }}
        candidates.each do |ext|
          candidate = File.join(d, bin + ext)
          return candidate if executable(candidate)
        end
      end
      nil
    end

    # The Crystal compiler: CRYSTAL env override, then PATH + the brew
    # prefixes (agent shells often run without the user's PATH).
    def self.crystal : String
      ENV["CRYSTAL"]? || which("crystal") ||
        raise "crystal not found — install Crystal or set CRYSTAL/PATH"
    end

    # File::Info.executable? — the non-deprecated 1.21 spelling
    # (File.executable? warns).
    def self.executable(path : String) : Bool
      File::Info.executable?(path)
    end

    # True when `bin --version` actually works (macOS /usr/bin/java is
    # a launcher stub that fails without a JDK).
    def self.working?(bin : String) : Bool
      path = which(bin) || return false
      run?(path, "--version")
    end

    # Replace this process with `cmd` — used by `octo run desktop` so
    # the app owns the terminal (Ctrl-C, stdio) directly.
    def self.exec(cmd : String, args : Array(String) = [] of String,
                  cwd : String? = nil) : Nil
      path = which(cmd) || cmd
      Process.exec(path, args, chdir: cwd)
    end
  end
end
