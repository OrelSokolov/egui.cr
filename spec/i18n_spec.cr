# Interactive window title specs: the router composes the platform
# title from the app title + the showing page's name — the page's
# `title:` declaration or its I18n entry ("main/settings" →
# "Настройки") — as "App - Page"; the root page and nameless pages
# keep the plain app title. A nil app title opts out entirely.

require "spec"
require "../src/egui"

I18N_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

# One routed frame over the two-page app below (the router_spec
# pattern): begin_frame → ctx.routes → end_frame.
def i18n_frame(ctx : Egui::Context) : Nil
  ctx.begin_frame(Egui::RawInput.new(I18N_SCREEN,
    [] of Egui::Event, ctx.input.time + 0.016))
  ctx.routes do |r|
    r.page "main/root" do |ui|
      ui.label("home")
    end
    r.page "main/settings", title: "Settings" do |ui|
      ui.label("settings body")
    end
    r.page "main/about" do |ui|
      ui.label("about body")
    end
  end
  ctx.end_frame
end

def i18n_app(ctx : Egui::Context, app_title : String?) : Nil
  ctx.app_title = app_title
  i18n_frame(ctx)
end

describe Egui::I18n do
  it "looks page titles up by locale" do
    Egui::I18n.reset
    Egui::I18n.page_title("main/settings").should be_nil

    Egui::I18n.register("en", {"main/settings" => "Settings"})
    Egui::I18n.locale.should eq("en")
    Egui::I18n.page_title("main/settings").should eq("Settings")

    Egui::I18n.register("ru", {"main/settings" => "Настройки"})
    Egui::I18n.page_title("main/settings").should eq("Settings")
    Egui::I18n.locale = "ru"
    Egui::I18n.page_title("main/settings").should eq("Настройки")
    Egui::I18n.page_title("main/nope").should be_nil

    # re-register merges, never clears
    Egui::I18n.register("ru", {"main/about" => "О программе"})
    Egui::I18n.page_title("main/settings").should eq("Настройки")
    Egui::I18n.page_title("main/about").should eq("О программе")
    Egui::I18n.reset
    Egui::I18n.page_title("main/settings").should be_nil
  end
end

describe "interactive window title" do
  it "composes 'App - Page' and restores the plain title on the root" do
    Egui::I18n.reset
    ctx = Egui::Context.new
    i18n_app(ctx, "Hello")
    ctx.router.window_title.should eq("Hello") # root: no suffix

    ctx.router.route_to("main/settings")
    i18n_frame(ctx)
    ctx.router.window_title.should eq("Hello - Settings")

    ctx.router.back
    i18n_frame(ctx)
    ctx.router.window_title.should eq("Hello")
  end

  it "falls back to the I18n entry when the page declares no title" do
    Egui::I18n.reset
    Egui::I18n.register("en", {"main/about" => "About"})
    ctx = Egui::Context.new
    i18n_app(ctx, "Hello")
    ctx.router.window_title.should eq("Hello")

    ctx.router.route_to("main/about")
    i18n_frame(ctx)
    ctx.router.window_title.should eq("Hello - About")
    Egui::I18n.reset
  end

  it "keeps the plain title for a nameless page and without an app title" do
    Egui::I18n.reset
    ctx = Egui::Context.new
    i18n_app(ctx, "Hello")
    ctx.router.route_to("main/about") # no title:, no I18n entry
    i18n_frame(ctx)
    ctx.router.window_title.should eq("Hello")

    # No driver ever set the app title: the router must not touch
    # (nor invent) a window title.
    ctx2 = Egui::Context.new
    i18n_app(ctx2, nil)
    ctx2.router.window_title.should be_nil
    ctx2.router.route_to("main/settings")
    i18n_frame(ctx2)
    ctx2.router.window_title.should be_nil
  end
end
