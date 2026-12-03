# style_tag_demo live — демо-приложение inline-стилей через
# capybara-сессию (шаблон — music_exml_live_spec): проверяет, что
# <style>-блоки assets/style_tag_demo.exml доезжают до stylesheet
# (классы, :hover, #id, @media, @keyframes), кадр реально красится и
# действия разметки работают.
require "spec"
require "../src/egui"
require "../src/egui/capybara"
require "../src/egui/capybara/fonts"

# класс без Egui.run (guard в самом примере)
ENV["EGUI_NO_RUN"] = "1"
require "../examples/style_tag_demo"

describe StyleTagDemoApp do
  it "первый кадр: <style>-правила применены, контент покрашен" do
    app = StyleTagDemoApp.new
    Egui::Capybara::Fonts.install!(app.ctx)
    t = Egui::Capybara::Session.new(app, width: 640, height: 720)
    t.idle(5)

    # класс .card из <style> — в stylesheet через render_routes
    app.ctx.stylesheet.resolve("card").color?("background")
      .should eq(Egui::Color32.rgb(0x1e, 0x24, 0x30))
    # :hover оверлей
    app.ctx.stylesheet.resolve("card", "hover").color?("background")
      .should eq(Egui::Color32.rgb(0x2a, 0x32, 0x42))
    # элементный override по явному id
    app.ctx.id_style_state_vars(Egui::Id.from("counter"), nil).not_nil!
      .color?("text_color").should eq(Egui::Color32.rgb(255, 99, 71))
    # @keyframes-трек зарегистрирован
    app.ctx.stylesheet.keyframe_track?("pulse").should_not be_nil
    # окно 640 < 900: media-правило уплотнило карточку и спрятало хинт
    app.ctx.stylesheet.resolve("card").f64?("padding").should eq(6.0)
    app.ctx.stylesheet.resolve("hide-narrow").bool?("visible")
      .should be_false

    # кадр покрашен: заголовок, кнопка, счётчик
    t.expect_text("<style>", partial: true)
    t.expect_text("Click me")
    t.expect_text("Clicked 0 times", partial: true)
    # а media-спрятанная строка НЕ красится
    t.expect_no_text("Сожми окно")
  end

  it "действие разметки: клик по .cta кнопке пишет стор" do
    app = StyleTagDemoApp.new
    Egui::Capybara::Fonts.install!(app.ctx)
    t = Egui::Capybara::Session.new(app, width: 640, height: 720)
    t.idle(3)

    t.click("Click me")
    t.idle(3)
    t.expect_text("Clicked 1 times", partial: true)
  end
end
