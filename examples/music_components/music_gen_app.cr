# music_gen_app.cr — Raven Music на ВШИТОЙ разметке (кодоген,
# plans/NativeHTML.md §6 Route A): rake build перед crystal build
# прогоняет egui-gen (scripts/egui_gen.cr) — парсер один раз читает
# app/pages/music.exml octo-проекта и эмитит литералы Node-дерева во временный
# music_gen.cr, который компилятор вшивает в бинарь. Рендерер тот же,
# что у проекта (один на оба фронта), расхождение невозможно по
# построению. Бинарь НЕ читает .exml в рантайме — литералы всегда;
# живой файл грузится только явным дев-оверрайдом (MUSIC_EXML=…,
# hot-reload как у проекта). Дев-версия с живой разметкой —
# octo-проект examples/apps/music.
require "../apps/music/src/music_components/music_app"
require "./music_gen"

class MusicGenApp < MusicExmlApp
  # путь для ecss_path (тема): env или разметка octo-проекта
  # examples/apps/music, как у родителя
  def self.exml_path : String
    ENV["MUSIC_EXML"]? ||
      File.join(File.dirname(__DIR__), "apps", "music",
                "app", "pages", "music.exml")
  end

  # Разметка: всегда вшитые литералы — exml-парса в рантайме нет.
  # MUSIC_EXML (существующий файл) — единственный обходной путь для
  # дев-экспериментов: живой файл с hot-reload, как у проекта.
  def self.load_document : Egui::Exml::Document
    if (env = ENV["MUSIC_EXML"]?) && File.exists?(env)
      Egui::Exml::Document.load(env)
    else
      MusicUi.document
    end
  end
end
