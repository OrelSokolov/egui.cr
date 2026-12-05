# wpt_runner — run web-platform-tests reftests against the native
# HTML renderer (src/egui/html_doc.cr). One line per test, green or
# red; `rake wpt:verify` wraps this.
#
# A reftest passes in a browser when its page renders IDENTICALLY to
# its match page. The same contract here: both files go through the
# engine's own HTML parse → DOM walk → layout → paint → CPU raster
# (Capybara::Raster, bundled Noto glyphs + a full-coverage system tail
# — see Capybara::Fonts#coverage_paths; no window, no GL), and the
# two RGBA buffers are compared pixel by pixel.
#
#   crystal build --release tools/wpt_runner.cr -o bin/wpt_runner
#   ./bin/wpt_runner                      # wpt/css/CSS2, all match tests
#   ./bin/wpt_runner --filter bidi        # substring on test path
#   ./bin/wpt_runner --limit 50           # first 50 discovered
#   ./bin/wpt_runner --shots tmp/wpt      # dump test/ref PNGs for EVERY test
#                                         # (without it, only FAILs are dumped,
#                                         # always into tmp/wpt_shots)
#   ./bin/wpt_runner --fuzzy 0.5          # fail at >0.5% differing px
#   ./bin/wpt_runner --save-fails tmp/wpt_fails.txt   # red list out
#   ./bin/wpt_runner --from-file tmp/wpt_fails.txt --offset 100
#                                        # re-run saved reds, shard slice
#   ./bin/wpt_runner --json tmp/wpt_report.json    # structured report
#                                        # (JSON) instead of just stdout
#
# wpt-ignore.yaml (repo root): tests never run. JavaScript is out of
# scope for the renderer, so every discoverable test containing
# <script> is listed there. Entries are paths relative to the test
# root — a directory ignores the whole group, a file path a single
# test. Override with --ignore FILE, disable with --no-ignore.
#
# Parallel work: one full run saves the red list (rake wpt:verify
# does this into tmp/wpt_fails.txt); workers then slice it with
# offset+limit — the file keeps the original order, so slices never
# overlap:
#   --from-file f --offset 0   --limit 100   # worker 1
#   --from-file f --offset 100 --limit 100   # worker 2, …
#
# Ctrl+C: the current test finishes, then the partial summary prints
# (percent pass/fail/crash, how much of the suite was not reached)
# and the process exits 130; a second Ctrl+C stops immediately. A
# Ctrl+C'd run saves no red list — a partial list would silently
# shrink the master list it overwrites.
#
# Exit code: 0 = every test green, 130 = interrupted, 1 = any red
# (fail, crash or TIMEOUT).
#
# Timeout: every test renders in a persistent worker child process
# (a second copy of this binary, --child-job/--child-status) with a
# 10 s limit. A test still rendering after that: the child is
# killed, a fresh one spawns for the next test, and the test is
# reported TIMEOUT — a red: it lands in the red list and the JSON
# report's crashes, the exit code is 1. A hard engine death
# (segfault, OOM) kills only the child — recorded CRASH, the run
# continues.
#
# Inline styles and simple-selector `<style>` rules (tag/.class/#id,
# compounds, comma groups) are applied by the document renderer as if
# inline (see html_doc.cr); complex selectors (descendant/pseudo),
# @media and inheritance into block containers are still ahead —
# tests hinging on those may pass without proving CSS conformance.
# The full cascade phase tightens that.

require "../src/egui"
require "../src/egui/html_doc"
require "../src/egui/capybara/fonts"
require "../src/egui/capybara/raster"
require "../src/egui/capybara/images"
require "signal"
require "yaml"
require "json"

WIDTH  = 800
HEIGHT = 600

# Every FAIL leaves its test/ref PNG pair here even without --shots —
# debugging a red never re-runs the suite, the evidence is on disk.
FAIL_SHOTS = "tmp/wpt_shots"

# Per-test status line colors — only when writing to a terminal, so
# redirected logs stay plain.
module Stat
  GREEN  = STDOUT.tty? ? "\e[32m" : ""
  RED    = STDOUT.tty? ? "\e[31m" : ""
  YELLOW = STDOUT.tty? ? "\e[33m" : ""
  DIM    = STDOUT.tty? ? "\e[2m" : ""
  RESET  = STDOUT.tty? ? "\e[0m" : ""
end

class WptRunner
  record MatchLink, test : String, ref : String

  getter passes = [] of String
  # passes with visible content on the page (see #inked?)
  getter inked_passes = [] of String
  getter fails = [] of {String, String}
  getter crashes = [] of {String, String}
  # Ctrl+C seen — the run loop stops after the current test and the
  # summary reports the partial state (see #run's SIGINT trap).
  getter interrupted = false

  @fuzzy_pct : Float64 = 0.0
  @shots : String? = nil
  # `--save-fails PATH`: the red list (fails + crashes) written after
  # a finished (non-interrupted) run — the input of `--from-file`.
  @save_fails : String? = nil
  # `--from-file PATH`: the test list comes from a saved red list
  # (one test path per line, relative to root) instead of discovery;
  # `--offset N` skips the first N of the selected list — parallel
  # workers slice the red list with offset+limit.
  @from_file : String? = nil
  @offset : Int32 = 0
  # `--workers N --worker I`: this process runs slice I of N — the
  # selected list is cut into N contiguous chunks after discovery,
  # filter and ignore (slices never overlap; an out-of-range I runs
  # nothing). The rake `wpt:par` task spawns the N processes and
  # concatenates their per-worker red lists in worker order.
  @workers : Int32 = 0
  @worker_i : Int32 = 0
  # `--json PATH`: structured run report (worker, totals, passes,
  # fails+diffs, crashes, interrupted flag, wall seconds) — the rake
  # parallel task reads these and does the aggregate statistics.
  @json : String? = nil
  # Ignore list (default: wpt-ignore.yaml when it exists). Entries —
  # paths relative to the test root, see the header comment.
  @ignore_file : String? = "wpt-ignore.yaml"
  @ignore_entries = [] of String

  def initialize(@root : String)
  end

  def fuzzy=(pct : Float64)
    @fuzzy_pct = pct
  end

  def shots=(dir : String)
    @shots = dir
    Dir.mkdir_p(dir)
  end

  def save_fails=(path : String)
    @save_fails = path
  end

  def from_file=(path : String)
    @from_file = path
  end

  def offset=(n : Int32)
    @offset = n
  end

  def workers=(n : Int32)
    @workers = n
  end

  def worker_i=(n : Int32)
    @worker_i = n
  end

  def json_output=(path : String)
    @json = path
  end

  def ignore_file=(path : String)
    abort "wpt: ignore file not found: #{path}" unless File.file?(path)
    @ignore_file = path
  end

  def no_ignore : Nil
    @ignore_file = nil
  end

  # The font stack is built ONCE and its objects shared into every
  # page's Context (the glyph atlas lives in the AtlasFonts objects,
  # not the ctx): rebuilding per page parsed the TTFs thousands of
  # times. The first install also hooks Raster's text renderer with
  # that ctx — the hook only consults the font stacks, which every
  # page shares, so the closure stays valid for all pages.
  @@font_proto : Egui::Context? = nil

  private def setup_fonts(ctx : Egui::Context) : Nil
    if (proto = @@font_proto)
      ctx.fonts = proto.fonts
      ctx.mono_fonts = proto.mono_fonts
      ctx.bold_fonts = proto.bold_fonts
      ctx.italic_fonts = proto.italic_fonts
      ctx.bold_italic_fonts = proto.bold_italic_fonts
    else
      Egui::Capybara::Fonts.install!(ctx)
      @@font_proto = ctx
    end
    # The glyph compositor hook must point at THIS page's ctx: the
    # first install! bound `Raster.text_renderer` to the proto ctx
    # forever, so a family registered by a later page (@font-face —
    # Ahem in the WPT sheets) painted through a ctx that never heard
    # of it — fallback glyphs on every page after the first.
    Egui::Capybara::Fonts.install_renderer!(ctx)
    # The deferred-family stack builder (Context#fonts_for): without
    # it a webfont (@font-face → register_deferred_font) degrades to
    # the primary stack — the headless twin of the sokol backend's
    # on_init loader. Every page's ctx needs it.
    ctx.font_loader = ->(paths : Array(String)) do
      Egui::Driver::CrystalFonts.from_system(paths).as(Egui::Fonts?)
    end
  end

  # One page → RGBA raster. A fresh Context per page: state (memory
  # ids, list scopes, image cache) must never leak across pages.
  def render(path : String) : Egui::Capybara::Raster
    ctx = Egui::Context.new
    ctx.theme = Egui::Theme.light
    # the browser's default page color: white, not the theme's panel
    ctx.style.visuals.panel_fill = Egui::Color32.rgb(255, 255, 255)
    # the browser viewport: content starts at the document edge — no
    # panel chrome padding (the UA `body` margin is the page's own
    # inset, the document flow carries it)
    ctx.style.spacing.window_padding = Egui::Vec2.zero
    setup_fonts(ctx)
    # the texture compositor: ImageCmds composite real pixels (the
    # checker placeholder otherwise)
    Egui::Capybara::Images.install!(ctx)
    # the document parses BEFORE the frame: the canvas background and
    # the UA default ink are page facts (the html/body background
    # propagates to the whole canvas — CSS background propagation;
    # the canvas text default is black, not the theme's UI ink)
    doc = Egui::Html::Document.new(File.read(path).scrub,
      base_dir: File.dirname(File.expand_path(path)),
      root_dir: Dir.exists?("wpt") ? "wpt" : nil)
    if (canvas = doc.canvas_fill)
      ctx.style.visuals.panel_fill = canvas
    end
    # The viewport has no panel chrome: the theme's 1px frame stroke
    # would survive as a ring wherever the document doesn't paint over
    # it (a body background paints its box, so the ring shows only on a
    # bare canvas). Match the fill — the harness already zeroes the
    # window padding for the same reason.
    ctx.style.visuals.window_stroke = ctx.style.visuals.panel_fill
    ctx.style.visuals.text_color = Egui::Color32.rgb(0, 0, 0)
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(WIDTH.to_f64, HEIGHT.to_f64))
    ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
    begin
      # Two frames: settle-dependent layout (the relative box's
      # containing block, sticky shifts — Memory#layer_sizes from last
      # frame) needs a prior pass, like a browser's steady state. The
      # raster comes from the SECOND frame.
      commands = nil
      2.times do |i|
        # Iteration 0 reuses the frame begun above; later iterations
        # begin their own. A new frame must NOT be begun after the
        # last capture: #end_frame hands out the painter's LIVE
        # command list — the next #begin_frame resets it (a dangling
        # begin here blanked every page).
        ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016)) if i > 0
        # scroll: false — the browser's ICB has no scrollbar gutter
        # (overlay scrollbars): the document flow region is the full
        # viewport (800px), percentages resolve against it. The
        # ScrollArea's reserved strip shrank the region to 792 and
        # broke exactly that (html %-extents vs fixed-div refs).
        ctx.central_panel(scroll: false) do |ui|
          doc.show(ui)
        end
        commands = ctx.end_frame
      end
      raster = Egui::Capybara::Raster.new(WIDTH, HEIGHT,
        Egui::Color32.rgb(255, 255, 255))
      raster.render(commands.not_nil!)
      raster
    ensure
      # async decoders/HTTP the img path may have started: don't let
      # them linger into the next page
      Egui::Http.pump_pass
      Egui::SystemPorts::AsyncDialogs.pump_pass
    end
  end

  # test vs ref pixel comparison. Returns nil when identical (within
  # the fuzzy budget), else a short diff description.
  def compare(test : Egui::Capybara::Raster, ref : Egui::Capybara::Raster) : String?
    return "size mismatch" unless test.width == ref.width &&
                                  test.height == ref.height
    a, b = test.pixels, ref.pixels
    diffs = 0
    max_channel = 0
    i = 0
    while i < a.size
      if a[i] != b[i] || a[i + 1] != b[i + 1] ||
         a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3]
        diffs += 1
        max_channel = {max_channel,
                       (a[i].to_i16 - b[i].to_i16).abs,
                       (a[i + 1].to_i16 - b[i + 1].to_i16).abs,
                       (a[i + 2].to_i16 - b[i + 2].to_i16).abs}.max
      end
      i += 4
    end
    return nil if diffs == 0
    pct = diffs * 100.0 / (test.width * test.height)
    return nil if pct <= @fuzzy_pct
    "#{diffs}px (#{pct.round(3)}%) differ, max channel Δ#{max_channel}"
  end

  # Visible-content check: pages whose entire payload was positioned/
  # hidden by (ignored) CSS render as blank white — a pass on them
  # proves nothing about the HTML leg. `true` = something is painted.
  def inked?(raster : Egui::Capybara::Raster) : Bool
    i = 0
    p = raster.pixels
    while i < p.size
      return true if p[i] < 250 # not white-ish on any channel
      i += 4
    end
    false
  end

  # All files under root with a <link rel="match">, paired with their
  # reference page (refs themselves excluded — they match nothing).
  def discover : Array(MatchLink)
    links = [] of MatchLink
    files = Dir[File.join(@root, "**", "*.xht")] +
            Dir[File.join(@root, "**", "*.html")]
    files.sort.each do |f|
      next if f.includes?("/ref.") || f.includes?("-ref.") ||
              f.includes?("/support/")
      src = File.read(f).scrub
      m = src.match(/<link[^>]*rel=["']match["'][^>]*href=["']([^"']+)["']/) ||
          src.match(/<link[^>]*href=["']([^"']+)["'][^>]*rel=["']match["']/)
      next unless m
      ref = File.expand_path(m[1], File.dirname(f))
      links << MatchLink.new(f, ref) if File.file?(ref)
    end
    links
  end

  # A saved red list (see #discover, then --save-fails) back into
  # test/ref pairs: the file keeps the ORIGINAL run's order, so
  # offset/limit slicing stays stable across parallel workers.
  # Entries no longer discoverable (renamed upstream) are skipped.
  def from_file(path : String) : Array(MatchLink)
    wanted = File.read(path).split("\n").map(&.strip)
      .reject { |l| l.empty? || l.starts_with?('#') }
    index = discover.index_by(&.test)
    links = wanted.map { |w| index[File.join(@root, w)]? }.compact
    skipped = wanted.size - links.size
    STDERR.puts "wpt: #{skipped} red-list entr#{skipped == 1 ? "y" : "ies"} " \
                "no longer discoverable (skipped)" if skipped > 0
    links
  end

  # Entry = path relative to the test root: a directory ignores the
  # whole group, a file path ignores a single test.
  private def ignored?(rel : String) : Bool
    @ignore_entries.any? { |e| rel == e || rel.starts_with?(e + "/") }
  end

  def run(filter : String?, limit : Int32?) : Nil
    i0 = Time.instant
    if (ig = @ignore_file) && File.file?(ig)
      entries = Array(String).from_yaml(File.read(ig))
        .map(&.strip.rstrip('/')).reject(&.empty?)
      @ignore_entries = entries
    end
    links = @from_file ? from_file(@from_file.not_nil!) : discover
    links = links.select { |l| l.test.includes?(filter) } if filter
    skipped = 0
    unless @ignore_entries.empty?
      ignored, links = links.partition { |l| ignored?(l.test.sub("#{@root}/", "")) }
      skipped = ignored.size
    end
    if @offset > 0
      links = @offset < links.size ? links[@offset..] : [] of MatchLink
    end
    if @workers > 0
      chunk = (links.size + @workers - 1) // @workers
      start = @worker_i * chunk
      links = start < links.size ? links[start, chunk] : [] of MatchLink
    end
    links = links.first(limit) if limit
    total = links.size
    origin = @from_file ? " (from #{@from_file}" \
                          "#{@offset > 0 ? ", offset #{@offset}" : ""})" : ""
    skipnote = skipped > 0 ? ", #{skipped} skipped (wpt-ignore)" : ""
    wnote = @workers > 0 ? ", worker #{@worker_i + 1}/#{@workers}" : ""
    # Parallel run: tag every line with the part number — stdout is
    # interleaved and the part index matches the .N.part red-list file.
    tag = @workers > 0 ? "[##{@worker_i}] " : ""
    puts "wpt reftests: #{total} test(s) under #{@root}#{origin}#{skipnote}#{wnote}"

    # Ctrl+C: finish the current test, then stop and report the
    # partial summary (percent pass/fail, how much of the suite was
    # not reached). A second Ctrl+C stops immediately.
    Signal::INT.trap do
      if @interrupted
        exit 130
      end
      @interrupted = true
      STDERR.puts "\nCtrl+C — finishing the current test, " \
                  "partial summary follows"
    end

    links.each_with_index do |l, idx|
      # CPU-bound body never releases the main fiber — the event
      # loop would never dispatch a pending SIGINT to the trap
      # handler. One yield per test keeps Ctrl+C latency at "the
      # current test finishes".
      Fiber.yield
      break if @interrupted
      name = l.test.sub("#{@root}/", "")
      at = "#{idx + 1} of #{total}"
      run_one(l, name, at, tag, idx)
    end
    stop_child

    puts
    verdict = @fails.empty? && @crashes.empty? ? Stat::GREEN : Stat::RED
    ran = @passes.size + @fails.size + @crashes.size
    puts "#{tag}summary: #{verdict}#{@passes.size} pass " \
         "(#{pct(@passes.size, total)}%), " \
         "#{@fails.size} fail (#{pct(@fails.size, total)}%), " \
         "#{@crashes.size} crash (#{pct(@crashes.size, total)}%) — " \
         "#{ran}/#{total} (#{pct(ran, total)}%) run, " \
         "#{total - ran} not run, " \
         "#{@inked_passes.size} passes with visible content" \
         "#{@interrupted ? " — interrupted (Ctrl+C)" : ""}" \
         "#{Stat::RESET}"

    # The red list of THIS run, for the next `--from-file` round. An
    # interrupted run saves nothing — a partial list would silently
    # shrink the master red list it overwrites.
    if (path = @save_fails) && !@interrupted
      reds = @fails.map(&.first) + @crashes.map(&.first)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, reds.join("\n") + "\n")
      puts "#{tag}red list: #{reds.size} test(s) → #{path}"
    end

    # Structured report for the rake-side aggregator (`--json`): the
    # full verdict machine-readably — unlike the red list it is
    # written even on Ctrl+C, flagged interrupted, so the parent sees
    # the partial numbers instead of a missing file.
    if (path = @json)
      report = JSON.build do |json|
        json.object do
          json.field "worker", @worker_i
          json.field "total", total
          json.field "ran", ran
          json.field "skipped", skipped
          json.field "interrupted", @interrupted
          json.field "seconds", (Time.instant - i0).total_seconds.round(1)
          json.field "passes", @passes
          json.field "inked_passes", @inked_passes
          json.field "fails" do
            json.array do
              @fails.each do |name, diff|
                json.object do
                  json.field "name", name
                  json.field "diff", diff
                end
              end
            end
          end
          json.field "crashes" do
            json.array do
              @crashes.each do |name, error|
                json.object do
                  json.field "name", name
                  json.field "error", error
                end
              end
            end
          end
        end
      end
      Dir.mkdir_p(File.dirname(path))
      File.write(path, report)
    end
  end

  # Per-test limit: a test whose render exceeds this many seconds is
  # killed and reported TIMEOUT — a red, same bucket as crashes (it
  # lands in the red list and the exit code is 1).
  TIMEOUT = 10.0

  # Worker child (`--child-job/--child-status` twin of this binary):
  # one persistent render process — the render is pure CPU in a
  # single fiber, there is no I/O point inside the engine to
  # interrupt it from within the runner process, so a hung page would
  # hang the whole suite. The parent feeds one test at a time through
  # a job file and reads the verdict from a status file; on a
  # TIMEOUT kill or a hard death (engine segfault) the child is
  # re-spawned for the next test and the test goes into the red
  # list. The parent owns every printed line and every counter.
  @child : Process? = nil
  @child_death : Channel(Process::Status)? = nil
  @child_job : String = ""
  @child_status : String = ""

  private def ensure_child : Nil
    return if @child
    @child_job = "tmp/wpt_job.#{Process.pid}.json"
    @child_status = "tmp/wpt_status.#{Process.pid}"
    child = Process.new(PROGRAM_NAME,
      ["--child-job", @child_job, "--child-status", @child_status])
    # The reaper fiber: wait(2) blocks, so it lives on its own fiber —
    # it reaps the child whenever it exits (normally, killed, or
    # segfaulted) and delivers the status through the channel. The
    # channel is buffered so a death nobody selects on (run's end)
    # can't strand the fiber.
    death = Channel(Process::Status).new(1)
    spawn do
      death.send(child.wait)
    end
    @child = child
    @child_death = death
  end

  private def stop_child : Nil
    if (child = @child)
      child.terminate
      @child = nil
      @child_death = nil
    end
    File.delete(@child_job) if !@child_job.empty? && File.file?(@child_job)
    # status files are removed as they are read; sweep the stragglers
    # anyway (a garbled one, a race with a killed child)
    Dir.glob("#{@child_status}.*.json").each { |f| File.delete(f) }
  end

  # One test: hand it to the worker child, wait TIMEOUT seconds for
  # the verdict — a verdict, a dead child or the deadline wins,
  # whichever comes first.
  def run_one(l : MatchLink, name : String, at : String, tag : String,
              idx : Int32) : Nil
    ensure_child
    status_file = "#{@child_status}.#{idx}.json"
    File.delete(status_file) if File.file?(status_file)
    write_job(l, name, idx)
    child = @child.not_nil!
    death = @child_death.not_nil!
    deadline = Time.instant + TIMEOUT.seconds
    died = false
    loop do
      break if File.file?(status_file)
      select
      when death.receive
        died = true
      when timeout(50.milliseconds)
      end
      break if died || Time.instant >= deadline
    end
    result = nil
    if File.file?(status_file)
      begin
        result = JSON.parse(File.read(status_file))
      rescue
        result = nil
      end
      File.delete(status_file)
    end
    if result
      apply_verdict(result, name, at, tag)
    elsif died
      # the reaper reaped it, no verdict — engine segfault/OOM; the
      # run continues on a fresh child
      @child = nil
      @child_death = nil
      @crashes << {name, "child died hard (no result)"}
      puts "#{tag}#{Stat::RED}CRASH#{Stat::RESET} #{at}  #{name} — " \
           "child died hard (no result)"
    else
      child.terminate(graceful: false)
      @child = nil
      @child_death = nil
      @crashes << {name, "TIMEOUT: exceeded #{TIMEOUT.to_i}s, killed"}
      puts "#{tag}#{Stat::RED}TIMEOUT#{Stat::RESET} #{at}  #{name} — " \
           "exceeded #{TIMEOUT.to_i}s, killed"
    end
  end

  # Verdict JSON → counters + the printed line. Written by the child
  # in its `ensure` (a crash must still be reported).
  private def apply_verdict(result : JSON::Any, name : String,
                            at : String, tag : String) : Nil
    case result["status"].as_s
    when "pass"
      @passes << name
      if result["inked"].as_bool
        @inked_passes << name
        puts "#{tag}#{Stat::GREEN}PASS#{Stat::RESET}  #{at}  #{name}"
      else
        # blank page on both legs — the payload lived in (ignored)
        # CSS; matching whites prove nothing about the HTML leg
        puts "#{tag}#{Stat::DIM}pass#{Stat::RESET}  #{at}  #{name} " \
             "(blank — CSS-only payload)"
      end
    when "fail"
      diff = result["diff"].as_s
      @fails << {name, diff}
      puts "#{tag}#{Stat::RED}FAIL#{Stat::RESET}  #{at}  #{name} — #{diff}"
    else
      error = result["error"].as_s
      @crashes << {name, error}
      puts "#{tag}#{Stat::RED}CRASH#{Stat::RESET} #{at}  #{name} — #{error}"
      result["trace"].as_a.each { |bt| puts "#{tag}      #{bt.as_s}" }
    end
  end

  # The job file: one test for the worker child. Written to a temp
  # name and renamed — the child polls for the file, it must never
  # see a half-written JSON.
  private def write_job(l : MatchLink, name : String, idx : Int32) : Nil
    tmp = "#{@child_job}.part"
    File.write(tmp, JSON.build do |json|
      json.object do
        json.field "i", idx
        json.field "name", name
        json.field "test", l.test
        json.field "ref", l.ref
      end
    end)
    File.rename(tmp, @child_job)
  end

  # The worker child body (--child-job/--child-status): poll for a
  # job file, render one test per job, write the verdict JSON, wait
  # for the next job. Runs until killed — the parent owns the
  # lifecycle (timeout → SIGKILL → respawn) and every printed line.
  def child_loop(job_path : String, status_base : String) : Nil
    Signal::INT.trap { exit 130 }
    loop do
      if File.file?(job_path)
        job = nil
        begin
          job = JSON.parse(File.read(job_path))
        rescue
          job = nil
        end
        if job
          File.delete(job_path)
          one_child(job["test"].as_s, job["ref"].as_s, job["name"].as_s,
            "#{status_base}.#{job["i"].as_i}.json")
        end
      end
      sleep 10.milliseconds
    end
  end

  # One job of the worker child: render test+ref, compare, dump shots
  # (--shots dir for every test, FAIL_SHOTS for a fail) and write the
  # verdict JSON. The verdict file is the only channel back, so it is
  # written in `ensure` (a crash must still be reported) and via
  # temp+rename (the parent must never see a half-written JSON).
  private def one_child(test : String, ref : String, name : String,
                        status_file : String) : Nil
    status = "crash"
    diff = ""
    error = "unknown"
    trace = [] of String
    inked = false
    begin
      test_r = render(test)
      ref_r = render(ref)
      if (d = compare(test_r, ref_r))
        status = "fail"
        diff = d
      else
        status = "pass"
        inked = inked?(test_r)
      end
      if (dir = @shots)
        dump_shots(dir, name, test_r, ref_r)
      elsif d
        dump_shots(FAIL_SHOTS, name, test_r, ref_r)
      end
    rescue ex : Exception
      status = "crash"
      error = "#{ex.class}: #{ex.message}"
      trace = ex.backtrace.try(&.first(6)) || [] of String
    ensure
      tmp = "#{status_file}.part"
      File.write(tmp, JSON.build do |json|
        json.object do
          json.field "status", status
          json.field "diff", diff
          json.field "error", error
          json.field "inked", inked
          json.field "trace", trace
        end
      end)
      File.rename(tmp, status_file)
    end
  end

  # Test/ref PNG pair for one test — `--shots DIR` dumps every run,
  # failures without --shots land in FAIL_SHOTS automatically.
  private def dump_shots(dir : String, name : String, test_r, ref_r) : Nil
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "test_#{File.basename(name)}.png"),
      test_r.to_png)
    File.write(File.join(dir, "ref_#{File.basename(name)}.png"),
      ref_r.to_png)
  end

  # The percent of `n` over `total`, one decimal, never NaN.
  private def pct(n : Int32, total : Int32) : String
    total.zero? ? "0.0" : (n * 100.0 / total).round(1).to_s
  end
end

root = "wpt/css/CSS2"
filter = nil
limit = nil
child_job = nil
runner = WptRunner.new(root)
argv = ARGV.dup
while (arg = argv.shift?)
  case arg
  when "--root"       then runner = WptRunner.new(argv.shift.not_nil!)
  when "--filter"     then filter = argv.shift
  when "--limit"      then limit = argv.shift.not_nil!.to_i
  when "--shots"      then runner.shots = argv.shift.not_nil!
  when "--fuzzy"      then runner.fuzzy = argv.shift.not_nil!.to_f64
  when "--save-fails" then runner.save_fails = argv.shift.not_nil!
  when "--from-file"  then runner.from_file = argv.shift.not_nil!
  when "--offset"     then runner.offset = argv.shift.not_nil!.to_i
  when "--workers"    then runner.workers = argv.shift.not_nil!.to_i
  when "--worker"     then runner.worker_i = argv.shift.not_nil!.to_i
  when "--json"       then runner.json_output = argv.shift.not_nil!
  when "--ignore"     then runner.ignore_file = argv.shift.not_nil!
  when "--no-ignore"  then runner.no_ignore
  when "--child-job"  then child_job = argv.shift.not_nil!
    # internal: the per-test worker child spawned by the parent runner
  when "--child-status" then child_status = argv.shift.not_nil!
  when "--help", "-h"
    puts "usage: wpt_runner [--root DIR] [--filter SUBSTR] " \
         "[--limit N] [--offset N] [--workers N --worker I] " \
         "[--shots DIR] [--fuzzy PCT] " \
         "[--save-fails FILE] [--from-file FILE] [--json FILE]"
    puts "  every test is capped at #{WptRunner::TIMEOUT.to_i}s — a test still" \
         " rendering after that is killed and reported TIMEOUT (red)"
    puts "  --workers N --worker I  run slice I of N of the selected list " \
         "(rake wpt:par spawns the processes)"
    puts "  --json FILE       structured run report (worker, totals, " \
         "passes, fails+diffs, crashes, interrupted flag)"
    puts "  --save-fails FILE  write the red list (fails+crashes) after the run"
    puts "  --from-file FILE   run a saved red list (paths relative to root)"
    puts "  --offset N         skip the first N tests of the selected list " \
         "(shard slicing)"
    puts "  --ignore FILE      ignore list (default: wpt-ignore.yaml if present)"
    puts "  --no-ignore        run every discovered test"
    exit 0
  else
    STDERR.puts "unknown arg #{arg} (see --help)"
    exit 2
  end
end
if child_job
  runner.child_loop(child_job, child_status.not_nil!)
  exit 0
end
runner.run(filter, limit)
exit 130 if runner.interrupted
exit (runner.fails.empty? && runner.crashes.empty?) ? 0 : 1
