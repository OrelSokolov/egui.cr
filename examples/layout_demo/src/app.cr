# Приложение: стор, действия и привязка контроллеров к страницам —
# вся логическая половина; UI живёт в app/ (страницы — app/pages/*.exml,
# общий хром — app/layouts/). По AGENTS-конвенции код приложения —
# только стор и действия, painter'а здесь нет.
require "egui"

class LayoutDemoApp < Egui::App
  @count = 0
  @renderer = Egui::Exml::Renderer.new
  getter rt : Egui::Exml::Runtime
  @pages : Array(Egui::Exml::Document)

  # Документы страниц: каждый app/pages/*.exml регистрирует свои
  # страницы в роутере (render_routes принимает весь набор). В деве
  # читаем исходники в дереве (hot-reload редактирует ИХ), в сборке —
  # staged-копию рядом с бинарём (octo build кладёт её в bin/assets).
  def self.page_files : Array(String)
    root = File.dirname(__DIR__) # src/ → корень проекта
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
    # Раз в процесс: действия разметки + привязка контроллеров к
    # страницам (роутер живёт в контексте — как хранение actions).
    unless @rt.actions["inc"]?
      @rt.actions["inc"] = ->{ @count += 1 }
      ctx.router.page_controller("main/settings", SettingsController.new(self))
    end

    # Hot-reload документов страниц (layout-файл menubar.exml
    # рендерер перезагружает сам).
    @pages.each(&.reload_if_changed)

    @rt.strings["count"] = @count.to_s

    @renderer.render_routes(ctx, @pages, @rt)
  end
end

# Контроллеры — после класса приложения: типизированный
# AppPageController(LayoutDemoApp) ссылается на тип.
require "./controllers/settings"
