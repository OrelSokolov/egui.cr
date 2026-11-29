# inputs_oracle — egui.cr двойник нативного Android-оракула
# oracle/android/inputs-oracle: 50 инпутов в скролле и кнопка снизу,
# открывающая modal bottom sheet с полем ввода (M3: 28dp-полукруг
# сверху, ручка 32×4, scrim, drag/flink-to-dismiss — Egui::BottomSheet).
# OK показывает «entered: …» снекбаром-тостом на 2 секунды, как
# нативный Toast. Приложение — референс для сравнения с оракулом на
# POCO: фокус/IME, автоскролл к сфокусированному полю, жесты шита.
#
# Desktop:   rake inputs_oracle            (→ bin/apps/inputs_oracle)
# Android:   rake run:android:inputs_oracle

{% unless env("EGUI_EMBEDDED") %}require "../src/egui/driver_selector"{% end %}

class InputsOracleApp < Egui::App
  # Material 3 baseline (light) — палитра нативного оракула.
  SURFACE       = Egui::Color32.rgb(253, 248, 254)
  SHEET_FILL    = Egui::Color32.rgb(247, 242, 250)
  PRIMARY       = Egui::Color32.rgb(103, 80, 164)
  ON_PRIMARY    = Egui::Color32.rgb(255, 255, 255)
  ON_SURFACE_VR = Egui::Color32.rgb(73, 69, 79)
  TONAL_BG      = Egui::Color32.rgb(232, 223, 248)
  ON_TONAL      = Egui::Color32.rgb(29, 25, 43)
  FIELD_FILL    = Egui::Color32.rgb(231, 224, 236) # surfaceVariant
  SCRIM         = Egui::Color32.rgba(0, 0, 0, 97)  # 38% чёрного

  INPUTS = 50

  @inputs = Array(String).new(INPUTS) { "" }
  @modal_input = ""
  @sheet_open = false
  @sheet = Egui::BottomSheet.new(id: "modal")
  # Toast («entered: …»), авто-скрытие через 2с — как в нативе.
  @snack : String? = nil
  @snack_at = 0.0_f64
  @styled = false

  def initialize
    super
    @ctx.theme = Egui::Theme.light
  end

  def update(ctx : Egui::Context) : Nil
    style_once(ctx)

    # Оверлей-шит — до центральной панели (как в android_modal): закрытие
    # отрабатывает здесь и не переоткрывается под scrim'ом в том же кадре.
    if @sheet_open
      closed = @sheet.show(ctx) do |body|
        body.heading("Modal")
        body.text_edit_singleline(@modal_input, hint: "Modal input") do |t|
          @modal_input = t
        end
        body.flex(justify: :end, gap: 8.0, margin: Egui::Vec2.new(0, 16)) do |f|
          f.child do |c|
            c.with_style_scope("sheet") do
              if c.add(Egui::Button.new("Cancel").part("cancel")).clicked?
                @sheet.dismiss
              end
            end
          end
          f.child do |c|
            c.with_style_scope("sheet") do
              if c.add(Egui::Button.new("OK").part("ok")).clicked?
                show_toast(ctx, "entered: #{@modal_input}")
                @sheet.dismiss
              end
            end
          end
        end
      end
      @sheet_open = false if closed
    end

    # Контент: app bar, скролл 50 инпутов, кнопка снизу.
    ctx.central_panel(fill: SURFACE, scroll: false) do |ui|
      ui.app_bar("Inputs Oracle", id: "bar")
      ui.label("50 инпутов · кнопка снизу открывает модал-шит")
      ui.separator

      # Скролл занимает всё, кроме кнопки внизу (запас: кнопка + отступы).
      body_h = {ui.available_height - 96.0, 1.0}.max
      ui.scroll_area(max_height: body_h) do |list|
        @inputs.each_with_index do |_, i|
          list.text_edit_singleline(@inputs[i], hint: "Input #{i + 1}") do |t|
            @inputs[i] = t
          end
        end
      end

      ui.separator
      ui.with_style_scope("primary") do
        if ui.add(Egui::Button.new("Open modal with input")).clicked?
          open_sheet
        end
      end

      # Тост поверх контента, авто-скрытие 2с (снекбар stateless).
      if (text = @snack)
        if ctx.input.time - @snack_at < 2.0
          ui.snackbar("inputs_toast", text, true) { @snack = nil }
        else
          @snack = nil
        end
      end
    end
  end

  private def open_sheet : Nil
    @sheet.open if !@sheet_open
    @sheet_open = true
  end

  private def show_toast(ctx : Egui::Context, text : String) : Nil
    @snack = text
    @snack_at = ctx.input.time
  end

  # Material-стили демки — один раз, при первом кадре.
  private def style_once(ctx : Egui::Context) : Nil
    return if @styled
    s = ctx.stylesheet
    # Шит: M3 modal bottom sheet — 28dp сверху, ручка, лёгкий undershoot.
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
      "text_color" => Egui::Color32.rgb(29, 27, 32),
      "icon_color" => ON_SURFACE_VR,
    })
    # Инпуты: M3 filled text field (surfaceVariant, 4dp).
    s.rule("text_edit", Egui::StyleVars{
      "fill"          => FIELD_FILL,
      "rounding"      => 4.0,
      "padding.top"    => 12.0,
      "padding.bottom" => 12.0,
      "padding.left"   => 16.0,
      "padding.right"  => 16.0,
    })
    # Главная кнопка — M3 filled, в шите — tonal (Cancel) и filled (OK).
    s.rule("primary.button", Egui::StyleVars{
      "background" => PRIMARY,
      "text_color" => ON_PRIMARY,
    })
    s.rule("sheet.cancel", Egui::StyleVars{
      "background" => TONAL_BG,
      "text_color" => ON_TONAL,
    })
    s.rule("sheet.ok", Egui::StyleVars{
      "background" => PRIMARY,
      "text_color" => ON_PRIMARY,
    })
    @styled = true
  end
end

Egui.run(InputsOracleApp.new, title: "egui-cr — inputs oracle",
  inspector: :hidden)
