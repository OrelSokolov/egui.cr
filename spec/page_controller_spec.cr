# Page controller specs: the convention-over-configuration hooks —
# Router#page_controller binds a persistent app-level object to a page
# id, and the router fires on_show/on_hide when the BASE page
# (NavHistory.page, not the modal overlay) changes. Every transition
# source (push/back/forward/replace/reset/deep-link) passes through
# Router#render's diff, so these specs drive pages the way the
# router_spec ones do — through full routed frames.

require "spec"
require "../src/egui"

PAGE_HOOK_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

# The same three-page + one-modal app as router_spec's routed_app: the
# frame clock advances (nav gestures are time-based).
def page_hook_app(ctx : Egui::Context, ran : Hash(String, Bool)) : Nil
  ctx.begin_frame(Egui::RawInput.new(PAGE_HOOK_SCREEN, [] of Egui::Event,
    ctx.input.time + 0.016))
  ctx.routes do |r|
    r.page "main/root" do |ui|
      ran["root"] = true
      ui.label("home")
    end
    r.page "main/settings", title: "Settings" do |ui|
      ran["settings"] = true
      ui.label("settings")
    end
    r.page "main/help" do |ui|
      ran["help"] = true
      ui.label("help")
    end
    r.modal "main/confirm", title: "Sure?" do |ui|
      ran["confirm"] = true
      ui.label("confirm body")
    end
  end
  ctx.end_frame
end

# Logs the hook calls: "show:settings" / "hide:settings".
class HookLogController < Egui::PageController
  def initialize(@page : String, @log : Array(String))
  end

  def on_show : Nil
    @log << "show:#{@page}"
  end

  def on_hide : Nil
    @log << "hide:#{@page}"
  end
end

describe "page controller hooks" do
  it "fires on_show on the start page's frame, then on push/back/replace" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    log = [] of String
    ctx.router.page_controller("main/settings",
      HookLogController.new("settings", log))
    ctx.router.page_controller("main/help",
      HookLogController.new("help", log))

    page_hook_app(ctx, ran) # first frame at main/root — no controller, silent
    log.should be_empty

    ctx.router.route_to("main/settings")
    page_hook_app(ctx, ran) # push: settings becomes the base page
    log.should eq(["show:settings"])

    ctx.router.route_to("main/help")
    page_hook_app(ctx, ran) # push over it: hide fires before the new show
    log.should eq(["show:settings", "hide:settings", "show:help"])

    ctx.router.back
    page_hook_app(ctx, ran) # back: settings is the base page AGAIN
    log.should eq(["show:settings", "hide:settings", "show:help",
                   "hide:help", "show:settings"])

    # Idempotent re-route to the page the pointer already sits on —
    # the journal does not move, the hooks do not re-fire.
    ctx.router.route_to("main/settings")
    page_hook_app(ctx, ran)
    log.size.should eq(5)

    # replace swaps the entry under the pointer: settings leaves the
    # top (root takes it, root has no controller — no show logged).
    ctx.router.replace("main/root")
    page_hook_app(ctx, ran)
    log.should eq(["show:settings", "hide:settings", "show:help",
                   "hide:help", "show:settings", "hide:settings"])
  end

  it "stays silent while a modal overlays the base page" do
    ctx = Egui::Context.new
    ran = {} of String => Bool
    log = [] of String
    ctx.router.page_controller("main/settings",
      HookLogController.new("settings", log))

    page_hook_app(ctx, ran) # declares main/confirm as a modal
    ctx.router.route_to("main/settings")
    page_hook_app(ctx, ran)
    log.should eq(["show:settings"])

    ctx.router.route_to("main/confirm") # a modal is not navigation
    page_hook_app(ctx, ran)
    log.should eq(["show:settings"])

    ctx.router.back # dismiss the modal — the base page never changed
    page_hook_app(ctx, ran)
    log.should eq(["show:settings"])
  end

  it "AppPageController exposes the typed app" do
    app = TestApp.new
    ctrl = TestAppPage.new(app)
    ctrl.app.should be(app)
    ctrl.seen_app_class.should eq("TestApp")
  end
end

# A minimal concrete app: update is abstract in Egui::App.
class TestApp < Egui::App
  def update(ctx : Egui::Context) : Nil
  end
end

class TestAppPage < Egui::AppPageController(Egui::App)
  def seen_app_class : String
    app.class.name
  end
end
