# file_open.cr — открыть выбранный файл во ВНЕШНЕМ приложении системы
# (поведение двойного клика: Preview/TextEdit на macOS, просмотрщик по
# MIME-типу на Android), кроссплатформенно. Разметка инлайном (не
# assets/): фреймворковый APK-конвейер (tmp/android/build_apk.sh,
# rake run:android:*) не пакует ассеты — с инлайном демка работает и на
# десктопе, и в APK без пушей; теги — словарь src/egui/exml_mobile.cr.
#
#   macOS/Windows/Linux: системный пикер файла → FileOpen по пути —
#     приложение по умолчанию для типа;
#   Android: SAF-пикер → content:// document uri → FileOpen
#     (ACTION_VIEW + MIME документа из ContentResolver, read-grant
#     передаётся просмотрщику); путь без content:// (app-каталог —
#     Android/data закрыт другим приложениям) портом отклоняется;
#   iOS: системного «открыть файл в приложении» для путей песочницы
#     нет — FileOpen возвращает false, тост честно сообщает.
#
# Запуск:  rake build:dev[file_open] && ./bin/apps/file_open
# Android: rake run:android:file_open

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"
{% end %}
require "../src/egui/exml_mobile"

class FileOpenApp < Egui::App
  # Слоты стора: {picked} — выбранный файл (путь/uri), {status} —
  # результат последней попытки, {toast}/{toast_on} — тост (гасится
  # таймером приложения: авто-хайд снackbar — обязанность приложения,
  # см. :snackbar в exml_mobile.cr).
  PAGE = <<-XML
    <exml>
      <page id="root/root">
        <screen>
          <app-bar title="Открыть файл"/>
          <screen-body>
            <card>
              <heading text="Открыть во внешнем приложении"/>
              <list-tile title="Системный пикер → приложение по типу"
                         subtitle="десктоп — Preview/TextEdit · Android — просмотрщик SAF-документа · iOS — нет аналога"/>
              <button text="Выбрать файл…" on_click="pick"/>
              <button text="Открыть" on_click="open"/>
              <label text="{picked}"/>
              <label text="{status}"/>
            </card>
          </screen-body>
          <snackbar text="{toast}" visible="{toast_on}" lift="24"/>
        </screen>
      </page>
    </exml>
  XML

  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  getter rt : Egui::Exml::Runtime
  @actions_registered = false
  @pick : String?

  def initialize
    super
    @exml = Egui::Exml::Document.parse(PAGE)
    @rt = Egui::Exml::Runtime.new
    rt.strings["picked"] = "(файл не выбран)"
    rt.strings["status"] = "Пикер запускается по кнопке «Выбрать файл…»"
    rt.strings["toast"] = ""
    rt.bools["toast_on"] = false
  end

  # ── кнопки ───────────────────────────────────────────────────────

  # Неблокирующий системный пикер (OpenFileDialog): путь/uri приходит
  # в колбэке на одном из следующих кадров (AsyncDialogs.pump до
  # app.update), поэтому стейт трогать можно.
  private def pick_file : Nil
    rt.strings["status"] = "Открываю пикер…"
    ctx.try(&.request_repaint)
    Egui::SystemPorts::OpenFileDialog.show(
      title: "Выберите файл",
      filters: [] of String
    ) do |path|
      if path
        @pick = path
        rt.strings["picked"] = path
        rt.strings["status"] = "выбран: #{Egui::SystemPorts::Storage.display_name(path)}"
      else
        rt.strings["status"] = "выбор отменён"
      end
      ctx.try(&.request_repaint)
    end
  end

  private def open_file : Nil
    pick = @pick
    if pick.nil?
      rt.strings["status"] = "сначала выберите файл"
      toast("Файл не выбран")
      return
    end
    ok = Egui::SystemPorts::FileOpen.show(pick)
    rt.strings["status"] = ok ? "открыто: #{pick}" : "не открыто: #{pick}"
    toast(ok ? "Файл открыт внешним приложением" :
                "Внешнее приложение недоступно")
  end

  private def toast(msg : String) : Nil
    rt.strings["toast"] = msg
    rt.bools["toast_on"] = true
    ctx.try(&.request_repaint)
    spawn do
      sleep 2.4.seconds
      rt.bools["toast_on"] = false
      ctx.try(&.request_repaint)
    end
  end

  # ── кадр ─────────────────────────────────────────────────────────

  def update(ctx : Egui::Context) : Nil
    unless @actions_registered
      @actions_registered = true
      rt.actions["pick"] = ->{ pick_file }
      rt.actions["open"] = ->{ open_file }
    end

    @renderer.render_routes(ctx, @exml, rt)
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(FileOpenApp.new, title: "file open", width: 340, height: 670,
  inspector: :hidden)
{% end %}
