# Layouts (the Rails layout for exml pages): a top-level <layout> is a
# WRAPPER whose <yield/> splices the page's own markup in place — the
# shared-chrome idiom (one menubar, many pages). Declared through
# `<page layout="…">` or PageController#layout (the programmatic
# declaration wins, Rails rule); a name resolves to an inline layout of
# the same document or a layout FILE next to it.

require "spec"
require "../src/egui"

EXML_LAYOUT_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(800.0, 600.0))

# One routed frame: the renderer registers the document's pages with
# the router and renders the current route (render_routes wraps
# ctx.routes itself, like the production apps).
def exmllayout_layout_frame(ctx : Egui::Context, doc : Egui::Exml::Document,
                 rt : Egui::Exml::Runtime, renderer : Egui::Exml::Renderer,
                 time : Float64 = 0.016) : Nil
  ctx.begin_frame(Egui::RawInput.new(EXML_LAYOUT_SCREEN, [] of Egui::Event, time))
  renderer.render_routes(ctx, doc, rt)
  ctx.end_frame
end

def layout_texts(ctx : Egui::Context) : Array(String)
  ctx.painter.commands.select(Egui::TextCmd).map(&.text)
end

# A controller whose #layout is the constructor argument.
class NamedLayoutController < Egui::PageController
  def initialize(@layout_name : String?)
  end

  def layout : String?
    @layout_name
  end
end

# The Rails class-level macro spellings: layout :menubar (symbol) /
# layout "sidebar" (string) / layout nil (explicit no-opinion).
class MacroSymbolController < Egui::PageController
  layout :menubar
end

class MacroStringController < Egui::PageController
  layout "sidebar"
end

class MacroNilController < Egui::PageController
  layout nil
end

INLINE_MARKUP = %(
  <exml>
    <layout id="menubar">
      <menubar><menu label="Chrome"/></menubar>
      <yield/>
    </layout>
    <layout id="sidebar">
      <column><label text="Side chrome"/></column>
      <yield/>
    </layout>
    <page id="main/root" layout="menubar">
      <label text="root content"/>
    </page>
    <page id="main/plain">
      <label text="plain content"/>
    </page>
  </exml>
)

describe "exml layouts" do
  it "collects top-level <layout> wrappers, <yield> parses" do
    doc = Egui::Exml.parse(INLINE_MARKUP)
    doc.layouts.keys.should contain("menubar")
    doc.layouts.keys.should contain("sidebar")
    yield_node = doc.layouts["menubar"].children.last
    yield_node.kind.yield?.should be_true
    yield_node.children.empty?.should be_true
    # the page's layout= attribute is a plain field
    doc.page("main/root").try(&.layout_attr).should eq("menubar")
    doc.page("main/plain").try(&.layout_attr).should be_nil
    # Document#layout: id match first, then the first (file) layout
    doc.layout("menubar").should eq(doc.layouts["menubar"])
  end

  it "wraps the page's markup around <yield/> (layout= attribute)" do
    doc = Egui::Exml.parse(INLINE_MARKUP)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    exmllayout_layout_frame(ctx, doc, rt, renderer)
    texts = layout_texts(ctx)
    # the layout's chrome AND the page's content, one frame
    texts.should contain("Chrome")
    texts.should contain("root content")

    # a page without layout renders bare — no chrome
    ctx.router.route_to("main/plain")
    exmllayout_layout_frame(ctx, doc, rt, renderer, time: 0.032)
    texts = layout_texts(ctx)
    texts.should contain("plain content")
    texts.should_not contain("Chrome")
  end

  it "PageController#layout overrides the markup attribute" do
    doc = Egui::Exml.parse(INLINE_MARKUP)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.router.page_controller("main/root", NamedLayoutController.new("sidebar"))

    exmllayout_layout_frame(ctx, doc, rt, renderer)
    texts = layout_texts(ctx)
    texts.should contain("Side chrome")
    texts.should contain("root content")
    texts.should_not contain("Chrome")
  end

  it "a controller without #layout falls back to the attribute" do
    doc = Egui::Exml.parse(INLINE_MARKUP)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.router.page_controller("main/root", NamedLayoutController.new(nil))

    exmllayout_layout_frame(ctx, doc, rt, renderer)
    texts = layout_texts(ctx)
    texts.should contain("Chrome")
    texts.should contain("root content")
  end

  it "the class-level macro layout :menubar / layout \"sidebar\" / nil" do
    MacroSymbolController.new.layout.should eq("menubar")
    MacroStringController.new.layout.should eq("sidebar")
    MacroNilController.new.layout.should be_nil

    # the macro form drives the renderer exactly like the method form
    doc = Egui::Exml.parse(INLINE_MARKUP)
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new
    ctx.router.page_controller("main/root", MacroStringController.new)

    exmllayout_layout_frame(ctx, doc, rt, renderer)
    texts = layout_texts(ctx)
    texts.should contain("Side chrome")
    texts.should_not contain("Chrome")
  end

  it "a missing layout is soft: warn once, render the page bare" do
    doc = Egui::Exml.parse(%(
      <exml>
        <page id="main/root" layout="ghost">
          <label text="survivor"/>
          <yield/>
        </page>
      </exml>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    exmllayout_layout_frame(ctx, doc, rt, renderer)
    exmllayout_layout_frame(ctx, doc, rt, renderer, time: 0.032)
    layout_texts(ctx).should contain("survivor")
  end

  it "resolves a layout FILE (layouts/<name>.exml) next to the document and hot-reloads it" do
    dir = "/tmp/exml_layout_spec_#{Process.pid}"
    FileUtils.mkdir_p("#{dir}/layouts")
    main_path = "#{dir}/app.exml"
    layout_path = "#{dir}/layouts/menubar.exml"
    File.write(main_path, %(
      <page id="main/root" layout="menubar">
        <label text="page body"/>
      </page>
    ))
    File.write(layout_path, %(
      <layout>
        <menubar><menu label="File chrome"/></menubar>
        <yield/>
      </layout>
    ))
    begin
      doc = Egui::Exml::Document.load(main_path)
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new

      exmllayout_layout_frame(ctx, doc, rt, renderer)
      texts = layout_texts(ctx)
      texts.should contain("File chrome")
      texts.should contain("page body")

      # the layout file's literal href= edges join the redirects table
      sleep 5.milliseconds
      File.write(layout_path, %(
        <layout>
          <menubar><menu label="Edited chrome"/></menubar>
          <yield/>
        </layout>
      ))
      exmllayout_layout_frame(ctx, doc, rt, renderer, time: 0.048)
      texts = layout_texts(ctx)
      texts.should contain("Edited chrome")
      texts.should contain("page body")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # Rails folder semantics: the name is a path INTO the layouts
  # folder — "common/my" → layouts/common/my.exml.
  it "resolves a NESTED layout name (common/my → layouts/common/my.exml)" do
    dir = "/tmp/exml_layout_spec_#{Process.pid}"
    FileUtils.mkdir_p("#{dir}/layouts/common")
    File.write("#{dir}/app.exml", %(
      <page id="main/root" layout="common/my">
        <label text="nested page body"/>
      </page>
    ))
    File.write("#{dir}/layouts/common/my.exml", %(
      <layout>
        <column><label text="nested chrome"/></column>
        <yield/>
      </layout>
    ))
    begin
      doc = Egui::Exml::Document.load("#{dir}/app.exml")
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new

      exmllayout_layout_frame(ctx, doc, rt, renderer)
      texts = layout_texts(ctx)
      texts.should contain("nested chrome")
      texts.should contain("nested page body")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # The octo project shape: pages in app/pages/, layouts in
  # app/layouts/ — the root is the nearest octo.yml ancestor.
  it "resolves app/layouts through the octo.yml project root" do
    dir = "/tmp/exml_layout_spec_#{Process.pid}"
    FileUtils.mkdir_p("#{dir}/app/pages")
    FileUtils.mkdir_p("#{dir}/app/layouts")
    File.write(File.join(dir, "octo.yml"), "name: spec\n")
    File.write(File.join(dir, "app", "pages", "main.exml"), %(
      <page id="main/root" layout="menubar">
        <label text="app pages body"/>
      </page>
    ))
    File.write(File.join(dir, "app", "layouts", "menubar.exml"), %(
      <layout>
        <column><label text="app layout chrome"/></column>
        <yield/>
      </layout>
    ))
    begin
      doc = Egui::Exml::Document.load(
        File.join(dir, "app", "pages", "main.exml"))
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new

      exmllayout_layout_frame(ctx, doc, rt, renderer)
      texts = layout_texts(ctx)
      texts.should contain("app layout chrome")
      texts.should contain("app pages body")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # app/pages convention: several exml files, one routed frame —
  # every document's pages register together.
  it "render_routes takes a SET of page documents (app/pages/*.exml)" do
    main_doc = Egui::Exml.parse(%(
      <page id="main/root"><label text="from main"/></page>
      <page id="main/plain"><label text="plain page"/></page>
    ))
    settings_doc = Egui::Exml.parse(%(
      <page id="main/settings"><label text="from settings file"/></page>
    ))
    docs = [main_doc, settings_doc]
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    ctx.begin_frame(Egui::RawInput.new(EXML_LAYOUT_SCREEN, [] of Egui::Event, 0.016))
    renderer.render_routes(ctx, docs, rt)
    ctx.end_frame
    layout_texts(ctx).should contain("from main")

    ctx.router.route_to("main/settings")
    ctx.begin_frame(Egui::RawInput.new(EXML_LAYOUT_SCREEN, [] of Egui::Event, 0.032))
    renderer.render_routes(ctx, docs, rt)
    ctx.end_frame
    layout_texts(ctx).should contain("from settings file")

    ctx.router.route_to("main/plain")
    ctx.begin_frame(Egui::RawInput.new(EXML_LAYOUT_SCREEN, [] of Egui::Event, 0.048))
    renderer.render_routes(ctx, docs, rt)
    ctx.end_frame
    layout_texts(ctx).should contain("plain page")
  end

  it "<window> renders a movable floating window with its children" do
    doc = Egui::Exml.parse(%(
      <page id="main/root">
        <window title="Demo" x="60" y="60" width="380">
          <heading text="inside the window"/>
          <label text="window body"/>
        </window>
      </page>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    ctx = Egui::Context.new

    exmllayout_layout_frame(ctx, doc, rt, renderer)
    texts = layout_texts(ctx)
    texts.should contain("inside the window")
    texts.should contain("window body")
    # the window is not the whole screen: children lay out at x > 0
    cmd = ctx.painter.commands.select(Egui::TextCmd)
      .find { |c| c.text == "window body" }.not_nil!
    cmd.pos.x.should be > 60.0
  end

  it "a layout file without a top-level <layout> renders the page bare" do
    dir = "/tmp/exml_layout_spec_#{Process.pid}"
    FileUtils.mkdir_p(dir)
    main_path = "#{dir}/app.exml"
    File.write(main_path, %(<page id="main/root" layout="menubar"><label text="bare body"/></page>))
    File.write("#{dir}/menubar.exml", %(<menubar><menu label="File"/></menubar>))
    begin
      doc = Egui::Exml::Document.load(main_path)
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      ctx = Egui::Context.new

      exmllayout_layout_frame(ctx, doc, rt, renderer)
      texts = layout_texts(ctx)
      texts.should contain("bare body")
      texts.should_not contain("File")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "lints the vocabulary: page layout=, <yield>, <layout id>" do
    issues = Egui::Exml.validate(Egui::Exml.parse(INLINE_MARKUP))
    issues.select { |i| i.includes?("layout") || i.includes?("yield") }
      .should be_empty
  end

  it "codegen carries inline layouts into the generated module" do
    doc = Egui::Exml.parse(INLINE_MARKUP)
    src = Egui::Exml.emit_crystal(doc, source: "app.exml")
    src.should contain("layouts = {")
    src.should contain(%q{"menubar" =>})
    # a document without layouts keeps the old two-argument emit
    bare = Egui::Exml.parse(%(<page id="p"><label text="x"/></page>))
    Egui::Exml.emit_crystal(bare, source: "a.exml")
      .should_not contain("layouts = {")
  end
end

describe "Router#page_controller" do
  it "reads back the bound controller" do
    ctx = Egui::Context.new
    ctrl = NamedLayoutController.new("menubar")
    ctx.router.page_controller("main/root", ctrl)
    ctx.router.page_controller("main/root").should be(ctrl)
    ctx.router.page_controller("main/other").should be_nil
  end
end
