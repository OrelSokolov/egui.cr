# file_open live — демка системного порта (examples/file_open.cr):
# кадры гоняются capybara-сессией (шрифты фиктивные, без X; шаблон —
# mobile_gallery_exml_live_spec), клик по «Выбрать файл…» (пикер
# заглушен — osascript-диалог из спеки не поднимаем), затем клик по
# «Открыть» (FileOpen заглушен — внешнее приложение из спеки не
# поднимаем), сверяются слоты и тост. Запуск с EGUI_EMBEDDED=1 — вход
# примера (Egui.run) не компилируется в спеку-биндарь.
require "spec"
require "../src/egui"
require "./spec_helper"
require "../src/egui/capybara"
require "../src/egui/capybara/fonts"
require "../examples/file_open"

# Заглушки: реальный OpenFileDialog поднимает системный диалог, реальный
# FileOpen — внешнее приложение; из спеки не нужны. FileOpen — общий
# spy из spec_helper.cr (Egui::SpecSpy; два файла с собственным
# `def self.show` в одном спека-бинарнике оставили бы победителем
# последний), OpenFileDialog с колбеком PICKED — только здесь.
PICKED = "/tmp/file_open_pick.txt"
OPENED = Egui::SpecSpy::FILE_OPEN_PATHS
module Egui
  module SystemPorts
    module OpenFileDialog
      def self.show(title : String = "Open file",
                    filters : Array(String) = [] of String,
                    directory : String? = nil,
                    &on_done : String? ->) : Nil
        on_done.call(PICKED)
      end
    end
  end
end

def file_open_live_session
  app = FileOpenApp.new
  Egui::Capybara::Fonts.install!(app.ctx)
  OPENED.clear
  Egui::Capybara::Session.new(app, width: 340, height: 670)
end

describe FileOpenApp do
  it "первый кадр: единственная страница, обе кнопки на месте" do
    t = file_open_live_session
    t.idle(2)
    t.app.ctx.router.current.page_id.should eq "main/root"
    # заголовок карточки переносится на 2 строки — сверяем непереносимые
    # фрагменты (шаблон — download_folder_open_spec)
    t.expect_text("приложении")
    t.expect_text("файл не выбран")
    t.expect_text("Выбрать файл…")
  end

  it "клик по «Открыть» без файла: честный отказ, тост" do
    t = file_open_live_session
    t.idle(2)
    t.click("Открыть")
    t.idle(2)
    OPENED.size.should eq 0
    app = t.app.as(FileOpenApp)
    app.rt.string("status").should eq "сначала выберите файл"
    app.rt.bool("toast_on").should be_true
    t.expect_text("Файл не выбран")
  end

  it "пикер → «Открыть»: FileOpen по выбранному пути, статус и тост" do
    t = file_open_live_session
    t.idle(2)
    t.click("Выбрать файл…")
    t.idle(2)
    app = t.app.as(FileOpenApp)
    app.rt.string("picked").should eq PICKED
    t.click("Открыть")
    t.idle(2)
    OPENED.size.should eq 1
    OPENED.first.should eq PICKED
    app.rt.string("status").should eq "открыто: #{PICKED}"
    app.rt.bool("toast_on").should be_true
  end
end
