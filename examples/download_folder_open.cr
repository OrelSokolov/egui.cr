# download_folder_open.cr — ОДНА кнопка, открывающая папку загрузок
# в системном файловом менеджере, кроссплатформенно. Разметка инлайном
# (не assets/): фреймворковый APK-конвейер (tmp/android/build_apk.sh,
# rake run:android:*) не пакует ассеты — с инлайном демка работает и на
# десктопе, и в APK без пушей; теги — словарь src/egui/exml_mobile.cr.
#
#   macOS/Windows/Linux: FileOpen на каталоге → Finder/Проводник/
#     файловый менеджер окружения;
#   Android: RevealInFolder по SAF document-uri → системные «Файлы»
#     стоят на папке; путь без content:// (app-каталог — Android/data
#     закрыт файловым менеджерам с Android 11) портом отклоняется,
#     фолбэк — системный экран «Загрузки»
#     (DownloadManager.ACTION_VIEW_DOWNLOADS);
#   iOS: системного «показать папку» для путей песочницы нет —
#     FileOpen возвращает false, тост честно сообщает.
#
# Запуск:  rake build:dev[download_folder_open] &&
#          ./bin/apps/download_folder_open
# Android: rake run:android:download_folder_open

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"
{% end %}
require "../src/egui/exml_mobile"

class DownloadFolderOpenApp < Egui::App
  # Слоты стора: {status} — результат последней попытки, {toast}/
  # {toast_on} — тост (гасится таймером приложения: авто-хайд
  # снackbar — обязанность приложения, см. :snackbar в exml_mobile.cr).
  PAGE = <<-XML
    <exml>
      <page id="root/root">
        <screen>
          <app-bar title="Папка загрузок"/>
          <screen-body>
            <card>
              <heading text="Открыть папку загрузок"/>
              <list-tile title="Системный файловый менеджер"
                         subtitle="десктоп — проводник · Android — «Файлы»/«Загрузки» · iOS — нет аналога"
                         leading_icon="download"/>
              <button text="Открыть" on_click="open"/>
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

  def initialize
    super
    @exml = Egui::Exml::Document.parse(PAGE)
    @rt = Egui::Exml::Runtime.new
    rt.strings["status"] = "UserDirs.downloads резолвится по кнопке"
    rt.strings["toast"] = ""
    rt.bools["toast_on"] = false
  end

  # ── кнопка ───────────────────────────────────────────────────────

  private def open_downloads : Nil
    dir = Egui::SystemPorts::UserDirs.downloads ||
          Egui::SystemPorts::UserDirs.home
    ok = {% if flag?(:android) %}
      # app-каталог (Android/data/<pkg>/…) системному «Files» не виден:
      # RevealInFolder отклонит путь без content:// — тот же фолбэк,
      # что и в основном приложении quick-sync (open_node_external)
      Egui::SystemPorts::RevealInFolder.show(dir) ||
        Egui::SystemPorts::Android.view_downloads
    {% else %}
      # macOS/Win/Linux: FileOpen на каталоге = проводник на папке.
      # iOS сюда же: FileOpen вернёт false — тост снизу скажет как есть
      Egui::SystemPorts::FileOpen.show(dir)
    {% end %}
    rt.strings["status"] = ok ? "открыто: #{dir}" : "не открыто: #{dir}"
    toast(ok ? "Папка загрузок открыта" :
                "Системный файловый менеджер недоступен")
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
      rt.actions["open"] = ->{ open_downloads }
    end

    @renderer.render_routes(ctx, @exml, rt)
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(DownloadFolderOpenApp.new, title: "download folder open",
  width: 340, height: 670, inspector: :hidden)
{% end %}
