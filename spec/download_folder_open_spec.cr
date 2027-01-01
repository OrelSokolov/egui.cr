# download_folder_open live — демка системного порта (examples/
# download_folder_open.cr): кадры гоняются capybara-сессией (шрифты
# фиктивные, без X; шаблон — mobile_gallery_exml_live_spec), клик по
# кнопке «Открыть» (FileOpen заглушен — Finder из спеки не поднимаем),
# сверяются статус-слот и тост. Запуск с EGUI_EMBEDDED=1 — вход
# примера (Egui.run) не компилируется в спеку-биндарь.
require "spec"
require "../src/egui"
require "./spec_helper"
require "../src/egui/capybara"
require "../src/egui/capybara/fonts"
require "../examples/download_folder_open"

# Заглушка FileOpen — общая, живёт в spec_helper.cr (Egui::SpecSpy:
# два файла с собственным `def self.show` в одном спека-бинарнике
# оставили бы победителем последний). Читаем общий список.
DFOpened = Egui::SpecSpy::FILE_OPEN_PATHS

def dl_live_session
  app = DownloadFolderOpenApp.new
  Egui::Capybara::Fonts.install!(app.ctx)
  DFOpened.clear
  Egui::Capybara::Session.new(app, width: 340, height: 670)
end

describe DownloadFolderOpenApp do
  it "первый кадр: единственная страница, кнопка на месте" do
    t = dl_live_session
    t.idle(2)
    t.app.ctx.router.current.page_id.should eq "main/root"
    t.expect_text("Открыть папку загрузок")
    # длинный статус переносится на 2 строки — сверяем непереносимый хвост
    t.expect_text("UserDirs.downloads")
  end

  it "клик по «Открыть»: FileOpen на ~/Downloads, статус и тост" do
    t = dl_live_session
    t.idle(2)
    t.click("Открыть")
    t.idle(2)
    downloads = Egui::SystemPorts::UserDirs.downloads
    downloads.should_not be_nil
    DFOpened.size.should eq 1
    DFOpened.first.should eq downloads
    app = t.app.as(DownloadFolderOpenApp)
    app.rt.string("status").should eq "открыто: #{downloads}"
    app.rt.bool("toast_on").should be_true
    t.expect_text("Папка загрузок открыта")
  end
end
