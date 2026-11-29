# tasksdown — the Taskdown viewer/kanban over plans/*.tasks.md
# (spec: ~/myshards/TASKDOWN.md, parser/validator: ~/myshards/taskdown.cr).
#
# Direct file mapping, no merge: the sidebar lists the *.tasks.md files,
# the board shows the selected file's milestones and tasks as a
# collapsible tree (status chip → id → title → markdown body).
# The status chip is live: click advances todo → doing → review → done
# (one-way flow, per the format); terminal statuses are edited in the
# file itself. Edits in a text editor show up live — the app re-parses
# on mtime changes.
#
#   rake build:dev[tasksdown] && ./bin/apps/tasksdown
#   TASKS_ROOT=/some/plans/dir ./bin/apps/tasksdown

{% unless env("EGUI_EMBEDDED") %}require "../src/egui/driver_selector"{% end %}
require "../../myshards/taskdown"

class TasksdownApp < Egui::App
  SIDE_SCROLL  = Egui::Id.from("tasksdown/side")
  BOARD_SCROLL = Egui::Id.from("tasksdown/board")

  SIDE_W = 250.0
  INDENT = 22.0

  STATUS_COLOR = {
    "todo"    => Egui::Color32.rgb(0x9E, 0x9E, 0x9E),
    "doing"   => Egui::Color32.rgb(0xE0, 0xB0, 0x41),
    "review"  => Egui::Color32.rgb(0x5F, 0xAF, 0xFF),
    "done"    => Egui::Color32.rgb(0x6C, 0xBF, 0x6C),
    "failed"  => Egui::Color32.rgb(0xE9, 0x50, 0x4C),
    "dropped" => Egui::Color32.rgb(0x60, 0x60, 0x68),
  }
  NEXT_STATUS = {"todo" => "doing", "doing" => "review", "review" => "done"}

  TEXT_MAIN = Egui::Color32.rgb(0xE6, 0xE6, 0xEA)
  TEXT_DIM  = Egui::Color32.rgb(0x8A, 0x8F, 0x9A)
  ERR_RED   = Egui::Color32.rgb(0xE9, 0x50, 0x4C)
  OK_GREEN  = Egui::Color32.rgb(0x6C, 0xBF, 0x6C)
  CHIP_BG   = Egui::Color32.rgb(0x1E, 0x22, 0x2A)
  SEL_BG    = Egui::Color32.rgb(0x3F, 0x46, 0x59)
  HOVER_BG  = Egui::Color32.rgb(0x2D, 0x32, 0x3E)

  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @rt = Egui::Exml::Runtime.new

  getter files = [] of String
  property selected : String? = nil
  @proj = Taskdown::Project.new
  @errors = [] of Taskdown::Issue
  @warnings = [] of Taskdown::Issue
  @open = Set(String).new
  @mtimes = {} of String => Int64
  @frame = 0
  @seeded = false

  def self.plans_dir : String
    [ENV["TASKS_ROOT"]?,
     File.join(Dir.current, "plans"),
     File.join(__DIR__, "..", "plans")].compact
      .find { |d| File.directory?(d) } || File.join(Dir.current, "plans")
  end

  def self.exml_path : String
    [ENV["TASKS_EXML"]?,
     File.join(__DIR__, "..", "assets", "tasksdown.exml"),
     File.join("assets", "tasksdown.exml")].compact
      .find { |f| File.file?(f) } || File.join("assets", "tasksdown.exml")
  end

  def initialize
    super
    ctx.theme = Egui::Theme.dark
    @exml = Egui::Exml::Document.load(self.class.exml_path)
    Egui::Exml.validate(@exml, known_custom: %w[tasksdown_ui])
      .each { |i| STDERR.puts "exml: #{i}" }
    @rt.actions["rescan"] = ->{ rescan(true); ctx.request_repaint }
    @renderer.on("tasksdown_ui") { |_n, ui, _c, _r, _x| render_root(ui) }
    rescan(true)
  end

  # ── Data ──────────────────────────────────────────────────────────────

  def rescan(force : Bool = false) : Nil
    dir = self.class.plans_dir
    files = Dir.glob(File.join(dir, "**", "*.tasks.md")).sort
    changed = force || files != @files || files.any? do |f|
      @mtimes[f]? != File.info(f).modification_time.to_unix
    end
    return unless changed

    @files = files
    files.each { |f| @mtimes[f] = File.info(f).modification_time.to_unix }
    proj = Taskdown::Project.new
    files.each { |f| Taskdown.parse_file(f, proj) }
    Taskdown.validate(proj)
    @proj = proj
    @errors = proj.errors
    @warnings = proj.warnings
    unless @seeded
      @open = Set.new(proj.tasks.select(&.level.==(1)).map(&.id))
      @seeded = true
    end
    @selected = files.first? unless @selected && files.includes?(@selected)
  end

  # One-way status flow: click advances the chip; the change is written
  # back into the .tasks.md file (the board and any editor stay in
  # sync through the file — the file IS the state).
  def advance_status(task : Taskdown::Task) : Nil
    return unless (nxt = NEXT_STATUS[task.status]?)
    lines = File.read_lines(task.path)
    i = task.line - 1
    return unless lines[i]?
    lines[i] = lines[i].sub(/\{#{task.status}(\||\})/) { |m| "{#{nxt}#{m[1]}" }
    File.write(task.path, lines.join("\n") + "\n")
    rescan(true)
    ctx.request_repaint
  end

  def update(ctx : Egui::Context) : Nil
    ctx.theme = Egui::Theme.dark
    @frame += 1
    @exml.reload_if_changed
    rescan if @frame % 30 == 0
    ctx.request_repaint
    @renderer.render_routes(ctx, @exml, @rt)
  end

  # ── Rendering ─────────────────────────────────────────────────────────

  private def render_root(ui : Egui::Ui) : Nil
    ui.horizontal(wrap: false) do |row|
      side_rect = row.allocate_space(Egui::Vec2.new(SIDE_W, row.available_height))
      render_sidebar(row.child_ui(side_rect, Egui::Id.from("td/side")))

      # hairline separator
      p = row.painter
      p.clip = row.clip
      p.line(Egui::Pos2.new(side_rect.right, side_rect.top),
        Egui::Pos2.new(side_rect.right, side_rect.bottom), 1.0,
        Egui::Color32.rgb(0x2A, 0x2E, 0x38))

      board_rect = row.allocate_space(
        Egui::Vec2.new(row.available_width, row.available_height))
      render_board(row.child_ui(board_rect, Egui::Id.from("td/board")))
    end
  end

  private def render_sidebar(side : Egui::Ui) : Nil
    side.rich(Egui::RichText.new("Plans").heading(side.style.font_size * 1.1))
    side.label(self.class.plans_dir, wrap: false)
    side.separator
    if @files.empty?
      side.label("no *.tasks.md files", wrap: false)
      return
    end
    Egui::ScrollArea.new(id: SIDE_SCROLL).show(side) do |scroll|
      @files.each { |f| render_file_row(scroll, f) }
    end
  end

  private def render_file_row(scroll : Egui::Ui, path : String) : Nil
    fs = scroll.style.font_size
    h = fs * 1.9
    ts = @proj.tasks.select(&.path.==(path))
    done = ts.count(&.status.==("done"))
    label = ts.empty? ? File.basename(path) :
                          "#{File.basename(path)}   #{done}/#{ts.size}"
    scroll.horizontal(wrap: false) do |row|
      rect = row.allocate_space(Egui::Vec2.new(row.available_width, h))
      resp = row.interact(rect, Egui::Id.from("td/file/#{path}"),
        Egui::Sense::Click)
      p = row.painter
      p.clip = row.clip
      sel = path == @selected
      if sel
        p.rect(rect, 4.0, fill: SEL_BG)
      elsif resp.hovered?
        p.rect(rect, 4.0, fill: HOVER_BG)
      end
      m = row.fonts.measure(label, fs)
      p.text(Egui::Pos2.new(rect.left + 10.0, rect.center.y), label, fs,
        sel ? TEXT_MAIN : TEXT_DIM, bold: sel)
      if resp.clicked?
        @selected = path
        ctx.request_repaint
      end
    end
  end

  private def render_board(board : Egui::Ui) : Nil
    if (f = @selected)
      board.horizontal(wrap: false) do |h|
        h.rich(Egui::RichText.new(File.basename(f)).heading(h.style.font_size * 1.05), wrap: false)
        h.label(File.dirname(f), wrap: false)
        spring = h.allocate_space(
          Egui::Vec2.new({h.available_width - 240.0, 8.0}.max, 0.0))
        h.rich(Egui::RichText.new(
          @errors.empty? ? "valid · #{@warnings.size} warning(s)" : "#{@errors.size} error(s)"
        ).color(@errors.empty? ? OK_GREEN : ERR_RED), wrap: false)
        if h.button("Rescan").clicked?
          rescan(true)
          ctx.request_repaint
        end
      end
      board.separator
    else
      board.label("no *.tasks.md under #{self.class.plans_dir}")
      return
    end

    Egui::ScrollArea.new(id: BOARD_SCROLL).show(board) do |scroll|
      unless @errors.empty?
        @errors.first(5).each { |e| scroll.label(e.to_s, wrap: false) }
        scroll.separator
      end

      entries = ([] of (Taskdown::Task | Taskdown::Milestone))
        .concat(@proj.tasks.select(&.path.==(f)))
        .concat(@proj.milestones.values.select(&.path.==(f)))
        .sort_by(&.line)
      entries.each do |e|
        case e
        when Taskdown::Milestone then render_milestone(scroll, e)
        when Taskdown::Task
          next if e.parent_id
          render_task_tree(scroll, e, 0)
        end
      end
    end
  end

  private def render_milestone(scroll : Egui::Ui, m : Taskdown::Milestone) : Nil
    mts = @proj.tasks.select(&.milestone_id.==(m.id))
    done = mts.count(&.status.==("done"))
    scroll.separator
    scroll.horizontal(wrap: false) do |h|
      h.rich(Egui::RichText.new(">#{m.id}< #{m.name}")
        .heading(h.style.font_size * 1.15), wrap: false)
      h.rich(Egui::RichText.new("  #{done}/#{mts.size}").color(TEXT_DIM), wrap: false)
    end
    unless m.body.empty?
      scroll.markdown(m.body, base_dir: File.dirname(m.path))
    end
  end

  private def render_task_tree(scroll : Egui::Ui, task : Taskdown::Task,
                               depth : Int32) : Nil
    children = @proj.tasks.select(&.parent_id.==(task.id)).sort_by(&.line)
    has_kids = !children.empty?
    open = @open.includes?(task.id)

    scroll.horizontal(wrap: false) do |row|
      fs = row.style.font_size
      h = fs * 1.9
      row.allocate_space(Egui::Vec2.new(INDENT * depth, 0.0))

      # 1. expander box (chevron for parents, dot for leaves)
      box = row.allocate_space(Egui::Vec2.new(h, h))
      chev_resp = has_kids ?
        row.interact(box, Egui::Id.from("td/chev/#{task.id}"), Egui::Sense::Click) : nil

      # 2. status chip
      chip_fs = fs * 0.85
      m_st = row.fonts.measure(task.status, chip_fs)
      chip = row.allocate_space(Egui::Vec2.new(m_st.x + 16.0, h))
      chip_resp = row.interact(chip, Egui::Id.from("td/chip/#{task.id}"),
        Egui::Sense::Click)

      # 3. id + title
      id_txt = ">#{task.id}<"
      m_id = row.fonts.measure(id_txt, fs)
      m_title = row.fonts.measure(task.title, fs)
      title = row.allocate_space(Egui::Vec2.new(m_id.x + 6.0 + m_title.x, h))
      title_resp = row.interact(title, Egui::Id.from("td/title/#{task.id}"),
        Egui::Sense::Click)

      # paint
      p = row.painter
      p.clip = row.clip
      if has_kids
        draw_chevron(p, box, open ? 0.0 : -Math::PI / 2, TEXT_DIM)
      else
        p.circle_filled(box.center, 2.5, TEXT_DIM)
      end
      col = STATUS_COLOR[task.status]? || TEXT_DIM
      p.rect(chip, h / 2.0, fill: CHIP_BG, stroke_color: col, stroke_width: 1.0)
      p.text(Egui::Pos2.new(chip.center.x - m_st.x / 2.0, chip.center.y),
        task.status, chip_fs, col, bold: true)
      p.text(Egui::Pos2.new(title.left, title.center.y), id_txt, fs, TEXT_DIM)
      p.text(Egui::Pos2.new(title.left + m_id.x + 6.0, title.center.y),
        task.title, fs, TEXT_MAIN)

      if (chev_resp.try(&.clicked?) || title_resp.clicked?)
        if open
          @open.delete(task.id)
        else
          @open.add(task.id)
        end
        ctx.request_repaint
      end
      advance_status(task) if chip_resp.clicked?
    end

    return unless open

    unless task.body.empty?
      scroll.horizontal(wrap: false) do |row|
        row.allocate_space(Egui::Vec2.new(INDENT * (depth + 1), 0.0))
        rect = row.allocate_space(
          Egui::Vec2.new(row.available_width, row.available_height))
        body = row.child_ui(rect, Egui::Id.from("td/body/#{task.id}"))
        body.markdown(task.body, base_dir: File.dirname(task.path))
      end
    end
    children.each { |c| render_task_tree(scroll, c, depth + 1) }
  end

  # The Expander chevron (chevron-down on a 24×24 grid) rotated around
  # the box center: 0 = points down (open), -π/2 = points right.
  private def draw_chevron(p : Egui::Painter, box : Egui::Rect,
                           angle : Float64, color : Egui::Color32) : Nil
    scale = {box.width, box.height}.min / 24.0
    cx, cy = box.center.x, box.center.y
    s = Math.sin(angle)
    c = Math.cos(angle)
    pts = [{6.0, 9.0}, {12.0, 15.0}, {18.0, 9.0}].map do |x, y|
      dx = (x - 12.0) * scale
      dy = (y - 12.0) * scale
      Egui::Pos2.new(cx + dx * c - dy * s, cy + dx * s + dy * c)
    end
    w = {2.0 * scale, 1.0}.max
    (1...pts.size).each { |i| p.line(pts[i - 1], pts[i], w, color) }
    r = w / 2.0
    pts.each { |pt| p.circle_filled(pt, r, color) }
  end
end

{% unless env("EGUI_EMBEDDED") %}
app = TasksdownApp.new
Egui.run(app, title: "Tasksdown — plan viewer", width: 1100, height: 720,
  inspector: :hidden)
{% end %}
