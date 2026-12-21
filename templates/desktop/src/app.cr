# The application: store + actions — the whole logic half. The UI is
# markup: every app/pages/*.exml file registers its pages with the
# router (render_routes takes the whole set), hot-reloaded on edit.

require "egui"

class TemplateApp < Egui::App
  @count = 0
  @renderer = Egui::Exml::Renderer.new
  getter rt : Egui::Exml::Runtime
  @pages : Array(Egui::Exml::Document)

  # The page documents. Dev reads the source tree (hot-reload edits
  # THEM); a packaged build reads the staged copy octo puts next to
  # the binary (bin/assets/app/pages).
  def self.page_files : Array(String)
    root = File.dirname(__DIR__) # src/ → project root
    dev = File.join(root, "app", "pages")
    return Dir.glob(File.join(dev, "*.exml")).sort if Dir.exists?(dev)
    staged = File.join(
      File.dirname(Process.executable_path || PROGRAM_NAME),
      "assets", "app", "pages")
    Dir.glob(File.join(staged, "*.exml")).sort
  end

  def initialize
    super
    @pages = self.class.page_files.map { |p| Egui::Exml::Document.load(p) }
    @rt = Egui::Exml::Runtime.new
  end

  def update(ctx : Egui::Context) : Nil
    # Once per process: the markup's actions (on_click="inc").
    unless @rt.actions["inc"]?
      @rt.actions["inc"] = ->{ @count += 1 }
    end

    @pages.each(&.reload_if_changed)

    # Store → markup: live values for {…}-interpolation.
    @rt.strings["count"] = @count.to_s

    @renderer.render_routes(ctx, @pages, @rt)
  end
end
