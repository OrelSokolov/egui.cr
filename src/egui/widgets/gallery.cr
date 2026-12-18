# Gallery-набор стандартной библиотеки (Egui::Widgets) — агрегатор,
# двойник widgets/mobile.cr, но в дефолтную цепочку egui.cr НЕ входит:
# набор подключают слоем тегов `require "egui-cr/src/egui/exml_gallery"`
# (opt-in, как exml_mobile). Порт view-виджетов приложения-оракула
# ~/gallery (репо заморожен, перенос копией — plans/gallery-widgets).
#
# Здесь — общие швы набора (видео-признак, фабрика видео-страницы,
# кэш превью PreviewCache, диагностика ImgProf); сами виджеты — в
# gallery_grid/photo_view/film_scrollbar/select_box_button/
# mobile_select/gallery_icons.cr ниже по require.
module Egui::Widgets
  # Расширения видеофайлов (признак «строка — видео» без FFmpeg):
  # как VIDEO_EXT оракула. Полный видео-слой (плеер) — M4-T10.
  VIDEO_EXT = {"mp4", "m4v", "mov", "mkv", "webm", "3gp", "avi",
               "ts", "mts", "m2ts", "mpg", "mpeg", "ogv"}

  def self.video?(path : String) : Bool
    VIDEO_EXT.includes?(File.extname(path).downcase.lchop('.'))
  end

  # Видео-страница ленты просмотра: фабрика (page, path, id), которую
  # назначает видео-слой (M4-T10: `Egui::Widgets.add_video_page = ->(…)`).
  # Без неё видео-строка ленты — заглушка-плёнка (VideoStub): набор
  # не тянет FFmpeg в каждое подключившее приложение.
  class_property add_video_page : (Egui::Ui, String, String -> Nil)? = nil

  # Дисковый кэш превью — СТАНДАРТНАЯ часть набора, ДВЕ семьи
  # (preview_cache.cr / tile_cache.cr): экранная (MAX_SIDE 1440,
  # потребление через reopen Storage.thumbnail_bytes?, генерация после
  # приземления бокса просмотрщиком) и плиточная (256px: на Android
  # плитки закрывает loadThumbnail, на десктопе — наш LRU, генерит
  # лоадер через шов Storage.store_tile). PhotoView спрашивает
  # PreviewCache.cached? (бейдж кэша и upg-самолечение лестницы
  # качества) и греет кэш сам — приложение ничего не назначает;
  # настройка лимита/статистика — PreviewCache./TileCache.
  # limit_mb / .stats / .clear! / .apply_limit!.

  # Диагностика фототракта — ловец моргания (порт ImgProf оракула):
  # белая вспышка клетки/просмотра = кадр, где текстура пути, которая
  # только что рисовалась, отдалась нулём (или слот выгружен).
  # Редкая гонка — оставляем точный след: где (grid/photo), путь,
  # состояние слота в этот кадр. @@seen — последняя НЕнулевая
  # текстура пути; логируем только переход (спам загрузок не пишем).
  module ImgProf
    extend self

    @@seen = {} of String => UInt64
    @@mx = Mutex.new

    def track_blank(where : String, path : String, tex : UInt64,
                    state : Symbol) : Nil
      @@mx.synchronize do
        prev = @@seen[path]?
        if prev && prev > 0 && tex.zero?
          Egui::Log.yellow("imgprof BLANK #{where}: #{File.basename(path)} " \
                           "had tex #{prev}, state=#{state}")
        end
        @@seen[path] = tex if tex > 0
      end
    end
  end
end

require "./preview_cache"
require "./tile_cache"
require "./gallery_icons"
require "./gallery_grid"
require "./photo_view"
require "./film_scrollbar"
require "./select_box_button"
require "./mobile_select"
