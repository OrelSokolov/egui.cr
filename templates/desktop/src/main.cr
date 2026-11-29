# Desktop app template (octo create --target desktop).
#
# A routed app with one page: a movable window with a heading, a
# button and a counter — the smallest correct desktop layout (window
# inside the root surface, not fullscreen). Swap the page body for
# your UI; add pages with r.page "section/page" and navigate with
# ctx.navigate.

require "egui/driver_selector"

class TemplateApp < Egui::App
  @count = 0

  def update(ctx : Egui::Context) : Nil
    ctx.routes do |r|
      # The root page — the default address every routed app starts at.
      r.page "root/root" do
        ctx.window("__TITLE__", Egui::Pos2.new(60.0, 60.0), width: 380.0) do |ui|
          ui.heading("Hello from octo!")
          if ui.button("Click me").clicked?
            @count += 1
          end
          ui.label("Clicked #{@count} times")
        end
      end
    end
  end
end

Egui.run(TemplateApp.new, title: "__TITLE__",
  width: 1024, height: 700, inspector: :hidden)
