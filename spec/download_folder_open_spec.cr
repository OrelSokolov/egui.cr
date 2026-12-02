# download_folder_open live — демка системного порта (examples/
# download_folder_open.cr): кадры гоняются capybara-сессией (шрифты
# фиктивные, без X; шаблон — mobile_gallery_exml_live_spec), клик по
# кнопке «Открыть» (FileOpen заглушен — Finder из спеки не поднимаем),
# сверяются статус-слот и тост. Запуск с EGUI_EMBEDDED=1 — вход
# примера (Egui.run) не компилируется в спеку-биндарь.
require "spec"
require "../src/egui"
require "../src/egui/capybara"
require "../src/egui/capybara/fonts"
require "../examples/download_folder_open"

# Заглушка: реальный FileOpen запускает `open` — Finder из спеки не нужен.
DFOpened = [] of String
module Egui
  module SystemPorts
    module FileOpen
      def self.show(path : String) : Bool
        DFOpened << path
        true
      end
    end
  end
end

def live_session
  app = DownloadFolderOpenApp.new
  Egui::Capybara::Fonts.install!(app.ctx)
  Egui::Capybara::Session.new(app, width: 340, height: 670)
end

describe DownloadFolderOpenApp do
  it "первый кадр: единственная страница, кнопка на месте" do
    t = live_session
    t.idle(2)
    t.app.ctx.router.current.page_id.should eq "main/root"
    t.expect_text("Открыть папку загрузок")
    # длинный статус переносится на 2 строки — сверяем непереносимый хвост
    t.expect_text("UserDirs.downloads")
  end

  it "клик по «Открыть»: FileOpen на ~/Downloads, статус и тост" do
    t = live_session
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
