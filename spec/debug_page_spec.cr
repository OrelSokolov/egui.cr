# The built-in debug page (egui/debug_page.cr): the nested
# main/settings/debug route parses, the engine declares the page in
# every routed frame (all apps get it by default), navigation lands on
# it, and a frame that declared nothing keeps the old no-pages
# behavior.

require "spec"
require "../src/egui"

DEBUG_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

describe Egui::Route do
  it "parses nested page paths (main/settings/debug)" do
    r = Egui::Route.parse("main/settings/debug#top").not_nil!
    r.window.should eq("main")
    r.page.should eq("settings/debug")
    r.fragment.should eq("top")
    r.page_id.should eq("main/settings/debug")
    r.to_s.should eq("main/settings/debug#top")

    # 2 segments = window/page: "settings/debug" is a foreign window.
    Egui::Route.parse("settings/debug").should be_nil
    Egui::Route.parse("main//debug").should be_nil
    Egui::Route.parse("main/settings//debug").should be_nil
  end
end

describe "built-in debug page" do
  it "is declared in every routed frame (page_ids)" do
    ctx = Egui::Context.new
    ctx.begin_frame(Egui::RawInput.new(DEBUG_SCREEN, [] of Egui::Event, 0.016))
    ctx.routes { |r| r.page("main/root") { |ui| ui.label("home") } }
    ctx.router.page_ids.should contain("main/settings/debug")
    ctx.end_frame
  end

  it "stays out of a frame that declared nothing" do
    ctx = Egui::Context.new
    ctx.begin_frame(Egui::RawInput.new(DEBUG_SCREEN, [] of Egui::Event, 0.016))
    # пустой блок деклараций: рендер не запускался и раньше (guard
    # @decls.empty? в Router#render) — движок не должен его «включать»
    ctx.routes { }
    ctx.router.page_ids.should be_empty
    ctx.end_frame
  end

  it "navigates and renders (no page-not-found)" do
    ctx = Egui::Context.new
    ctx.begin_frame(Egui::RawInput.new(DEBUG_SCREEN, [] of Egui::Event, 0.016))
    ctx.routes { |r| r.page("main/root") { |ui| ui.label("home") } }
    ctx.end_frame
    ctx.router.route_to("main/settings/debug")
    ctx.begin_frame(Egui::RawInput.new(DEBUG_SCREEN, [] of Egui::Event, 0.032))
    ctx.routes { |r| r.page("main/root") { |ui| ui.label("home") } }
    ctx.router.current.to_s.should eq("main/settings/debug")
    ctx.end_frame
    Egui::Router.last_page.should eq("main/settings/debug")
  end

  it "applies the «Режим оформления» as a forced media viewport" do
    ctx = Egui::Context.new
    Egui::DebugPage.apply_media_mode(ctx, "desktop")
    ctx.stylesheet.forced_media.should eq(Egui::DebugPage::DESKTOP_VIEWPORT)
    Egui::DebugPage.apply_media_mode(ctx, "mobile")
    ctx.stylesheet.forced_media.should eq(Egui::DebugPage::MOBILE_VIEWPORT)
    Egui::DebugPage.apply_media_mode(ctx, "auto")
    ctx.stylesheet.forced_media.should be_nil
  end
end
