# src/main.cr — Raven Music live: точка входа octo-проекта
# examples/apps/music (класс приложения —
# src/music_components/music_app.cr, разметка — app/pages/music.exml).
# Запуск: cd examples/apps/music && ../../../bin/octo build desktop
# && ./bin/music (дев-сборка, hot-reload разметки).
# MUSIC_TTFB=1 — печатать время старта (парсинг exml/ecss, конец первого
# update, момент после показа первого кадра) и выйти (MUSIC_TTFB_EXIT=1).
MUSIC_T0 = Time.instant
require "../../../../src/egui/driver_selector"
require "./music_components/music_app"

# обёртка с таймингом кадров для MUSIC_TTFB=1 (спекам класс нужен
# чистым — отсюда подкласс, а не код в MusicExmlApp#update)
class MusicExmlTimed < MusicExmlApp
  @frames = 0

  def update(ctx : Egui::Context) : Nil
    @frames += 1
    if @frames == 2
      # второй update начинается после present первого кадра
      STDERR.printf("ttfb presented  %8.1f ms\n",
        (Time.instant - MUSIC_T0).total_milliseconds)
      # quit!, не exit: exit() из фибера кадра запускает C-atexit
      # цепочку, которая дедлочит AppKit main thread (см.
      # selftest_poll в sokol.cr) — процесс виснет до watchdog'а.
      # quit! закрывает окно, Egui.run возвращается, процесс
      # завершается штатно с кодом 0.
      Egui::SystemPorts::Quit.quit! if ENV["MUSIC_TTFB_EXIT"]?
    end
    super
    if @frames == 1
      STDERR.printf("ttfb parse.exml %8.1f ms\n", MusicExmlApp.exml_parse_ms)
      STDERR.printf("ttfb parse.ecss %8.1f ms\n", MusicExmlApp.ecss_parse_ms)
      STDERR.printf("ttfb update#1   %8.1f ms\n",
        (Time.instant - MUSIC_T0).total_milliseconds)
      # без событий/repaint второго update не будет — просим кадр,
      # чтобы поймать момент «первый кадр показан» (начало update#2)
      ctx.request_repaint
    end
  end
end

if ENV["MUSIC_TTFB"]?
  Egui.run(MusicExmlTimed.new,
    title: "Raven Music — exml live",
    width: 1360, height: 860, inspector: :hidden)
else
  Egui.run(MusicExmlApp.new,
    title: "Raven Music — exml live",
    width: 1360, height: 860, inspector: :hidden)
end
