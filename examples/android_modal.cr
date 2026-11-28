# android_modal — Material 3 «modal bottom sheet»: модал, выезжающий
# от нижнего края экрана с полукруглым верхом (28dp, как в M3), поверх
# затемнённого scrim. Компонент — Egui::BottomSheet (containers/
# bottom_sheet.cr); это демо — референс его жестов и Material-стиля:
#
#  - открыть: экшн в app bar, FAB или тап по строке «файла»;
#  - закрыть: свайк вниз (за ручку или тело — флик >550 px/s или
#    вытяжка >30% высоты), тап по scrim или кнопка «Отмена» — все
#    уходы анимированы (шит уезжает вниз, caller зовёт #show, пока не
#    вернётся true);
#  - короткий рывок без флика — пружина возвращает шит на место.
#
# Палитра — baseline Material 3 light; стили через класс-каскад:
# bottom_sheet / app_bar / list_tile / fab. Приложение рисуется
# edge-to-edge на корневой поверхности, как в mobile_gallery.
#
# Desktop:       rake android_modal   (→ bin/apps/android_modal)
# Android:       rake run:android:android_modal

{% unless env("EGUI_EMBEDDED") %}require "../src/egui/driver_selector"{% end %}

class AndroidModalApp < Egui::App
  # Material 3 baseline (light).
  SURFACE       = Egui::Color32.rgb(253, 248, 254)
  SHEET_FILL    = Egui::Color32.rgb(247, 242, 250)
  PRIMARY       = Egui::Color32.rgb(103, 80, 164)
  ON_PRIMARY    = Egui::Color32.rgb(255, 255, 255)
  ON_SURFACE    = Egui::Color32.rgb(29, 27, 32)
  ON_SURFACE_VR = Egui::Color32.rgb(73, 69, 79)
  TONAL_BG      = Egui::Color32.rgb(232, 223, 248)
  ON_TONAL      = Egui::Color32.rgb(29, 25, 43)
  SCRIM         = Egui::Color32.rgba(0, 0, 0, 96)

  @files = [{"photo_0412.jpg", "2.4 МБ · вчера"},
            {"report_q3.pdf", "812 КБ · 3 дня назад"},
            {"voice_note.m4a", "1.1 МБ · на прошлой неделе"},
            {"backup.zip", "128 МБ · в этом месяце"}]

  @sheet_open = false
  @sheet = Egui::BottomSheet.new(id: "modal")
  @styled = false

  def initialize
    super
    @ctx.theme = Egui::Theme.light
  end

  def update(ctx : Egui::Context) : Nil
    style_once(ctx)

    # Оверлей — до центральной панели: закрытие отрабатывает здесь и
    # не переоткрывается под scrim'ом в том же кадре. Вызов идёт КАЖ-
    # ДЫЙ кадр, пока @sheet_open — включая кадры exit-анимации (она
    # играет «под ногами» вызывающего, пока #show не вернёт true).
    if @sheet_open
      closed = @sheet.show(ctx) do |body|
        body.heading("Поделиться")
        body.label("Потяните панель вниз, тапните по фону или «Отмена».")
        body.separator
        body.list_tile("Отправить в Telegram", leading_icon: :right)
        body.list_tile("Скопировать ссылку", leading_icon: :copy)
        body.list_tile("Скачать файл", leading_icon: :download)
        body.separator
        body.with_style_scope("sheet") do
          if body.add(Egui::Button.new("Отмена").part("cancel")).clicked?
            @sheet.dismiss
          end
        end
      end
      @sheet_open = false if closed
    end

    # Экран «и есть телефон»: app bar сверху, список файлов, FAB.
    ctx.central_panel(fill: SURFACE, scroll: false) do |ui|
      ui.app_bar("Modal bottom sheet", id: "bar") do |bar|
        bar.action(:copy) { open_sheet }
      end

      ui.label("Тап по файлу, по иконке в баре или по FAB — снизу " \
               "выезжает модал. Закрывается свайком вниз.")
      ui.separator

      @files.each_with_index do |(name, meta), i|
        if ui.list_tile(name, subtitle: meta, leading_icon: :download,
             id: "file#{i}").clicked?
          open_sheet
        end
      end

      ui.overlay(:bottom_right, margin: Egui::StyleBox.new(bottom: 24.0,
        right: 24.0), id: "fab") do |o|
        o.fab(:plus) { open_sheet }
      end
    end
  end

  private def open_sheet : Nil
    @sheet.open if !@sheet_open
    @sheet_open = true
  end

  # Material-стили демки — один раз, при первом кадре.
  private def style_once(ctx : Egui::Context) : Nil
    return if @styled
    s = ctx.stylesheet
    # Сам шит: 28dp-полукруг сверху, ручка 32×4, лёгкий undershoot
    # (damping 0.9) — характер M3 spring-движения.
    s.rule("bottom_sheet", Egui::StyleVars{
      "corner_radius"  => 28.0,
      "handle_width"   => 32.0,
      "handle_height"  => 4.0,
      "handle_color"   => ON_SURFACE_VR,
      "sheet_fill"     => SHEET_FILL,
      "scrim_color"    => SCRIM,
      "slide_response" => 0.32,
      "slide_damping"  => 0.9,
    })
    s.rule("app_bar", Egui::StyleVars{
      "background" => SURFACE,
      "text_color" => ON_SURFACE,
      "icon_color" => ON_SURFACE_VR,
    })
    s.rule("list_tile", Egui::StyleVars{
      "title_color"    => ON_SURFACE,
      "subtitle_color" => ON_SURFACE_VR,
      "leading_color"  => PRIMARY,
    })
    s.rule("fab", Egui::StyleVars{
      "color"      => PRIMARY,
      "text_color" => ON_PRIMARY,
    })
    # Кнопка «Отмена» в шите — M3 tonal-кнопка.
    s.rule("sheet.cancel", Egui::StyleVars{
      "background" => TONAL_BG,
      "text_color" => ON_TONAL,
    })
    @styled = true
  end
end

Egui.run(AndroidModalApp.new, title: "egui-cr — android modal",
  inspector: :hidden)
