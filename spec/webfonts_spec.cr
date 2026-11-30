require "spec"
require "../src/egui"

# WebFonts specs: транспорт фейкуется через Http.use_fetcher (сети в
# спеках нет), рабочий фибер прокручивается вручную (Fiber.yield — под
# реальным бэкендом это слот on_frame/pump_pass), материализация —
# напрямую WebFonts.pump (то же делает Context#begin_frame).

WF_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 300.0))

# 64 «байта шрифта» с magic TrueType (\x00\x01\x00\x00).
def wf_ttf : Bytes
  bytes = Bytes.new(64)
  bytes[1] = 1_u8
  bytes
end

def wf_woff : Bytes
  Bytes.new(64).tap { |b| b.copy_from("wOFF".to_slice) }
end

def wf_pump : Nil
  8.times { Fiber.yield }
end

def wf_begin(ctx : Egui::Context) : Nil
  ctx.begin_frame(Egui::RawInput.new(WF_SCREEN, [] of Egui::Event, 0.016))
end

def wf_tmpdir : String
  dir = File.join(Dir.tempdir, "egui_webfonts_spec_#{Random.rand(UInt32)}")
  Dir.mkdir_p(dir)
  dir
end

# Транспорт: маршрутизация по URL-суффиксу, без сети. Восстанавливает
# прежний fetcher после блока (спеки бегут одним процессом).
def wf_fake_fetch(& : String -> Egui::Http::Result) : Nil
  old = Egui::Http.fetcher
  Egui::Http.use_fetcher do |url, _headers|
    yield url
  end
  yield_again = old
  Egui::Http.use_fetcher(&yield_again)
end

describe Egui::WebFonts do
  it "downloads a font, caches it, registers a deferred family" do
    dir = wf_tmpdir
    ctx = Egui::Context.new
    registered = [] of {String, Array(String)}
    ctx.font_register = ->(name : String, paths : Array(String)) {
      registered << {name, paths}
    }
    bytes = wf_ttf
    old = Egui::Http.fetcher
    Egui::Http.use_fetcher do |url, _headers|
      url.should contain("one.ttf")
      Egui::Http::Result.new(200, bytes, nil)
    end

    Egui::WebFonts.load(ctx, "Spec One", "https://fonts.example/one.ttf",
      cache_dir: dir)
    Egui::WebFonts.state("Spec One").should eq(:loading)
    wf_pump
    # рабочий фибер припарковал байты между кадрами
    Egui::WebFonts.state("Spec One").should eq(:fetched)

    Egui::WebFonts.pump(ctx)
    Egui::WebFonts.state("Spec One").should eq(:ready)
    Egui::WebFonts.loaded?("Spec One").should be_true

    paths = ctx.deferred_font_paths["Spec One"]?
    paths.should_not be_nil
    path = paths.not_nil!.first
    File.exists?(path).should be_true
    File.read(path).bytes.should eq(bytes.to_a)
    ctx.font_families.should be_empty # стек парсится лениво, при первом use
    registered.should eq([{"Spec One", [path]}])
    Egui::Http.use_fetcher(&old)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "registers through the Context#begin_frame slot" do
    dir = wf_tmpdir
    ctx = Egui::Context.new
    old = Egui::Http.fetcher
    Egui::Http.use_fetcher do |_url, _headers|
      Egui::Http::Result.new(200, wf_ttf, nil)
    end
    Egui::WebFonts.load(ctx, "Spec Frame", "https://fonts.example/frame.ttf",
      cache_dir: dir)
    wf_pump
    wf_begin(ctx) # begin_frame делает материализацию сам
    ctx.deferred_font_paths.has_key?("Spec Frame").should be_true
    Egui::WebFonts.loaded?("Spec Frame").should be_true
    Egui::Http.use_fetcher(&old)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "rejects WOFF without registering" do
    dir = wf_tmpdir
    ctx = Egui::Context.new
    old = Egui::Http.fetcher
    Egui::Http.use_fetcher do |_url, _headers|
      Egui::Http::Result.new(200, wf_woff, nil)
    end
    Egui::WebFonts.load(ctx, "Spec Woff", "https://fonts.example/wo.woff2",
      cache_dir: dir)
    wf_pump
    Egui::WebFonts.pump(ctx)
    Egui::WebFonts.state("Spec Woff").should eq(:failed)
    Egui::WebFonts.loaded?("Spec Woff").should be_false
    ctx.deferred_font_paths.should be_empty
    Egui::Http.use_fetcher(&old)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "fails soft on a transport error" do
    dir = wf_tmpdir
    ctx = Egui::Context.new
    old = Egui::Http.fetcher
    Egui::Http.use_fetcher do |_url, _headers|
      Egui::Http::Result.new(0, Bytes.empty, "DNS failure")
    end
    Egui::WebFonts.load(ctx, "Spec Err", "https://fonts.example/err.ttf",
      cache_dir: dir)
    wf_pump
    Egui::WebFonts.pump(ctx)
    Egui::WebFonts.state("Spec Err").should eq(:failed)
    ctx.deferred_font_paths.should be_empty
    Egui::Http.use_fetcher(&old)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "parses a @font-face css and loads its 400-weight family" do
    dir = wf_tmpdir
    ctx = Egui::Context.new
    css = <<-CSS
      @font-face {
        font-family: 'Spec Face';
        font-style: normal;
        font-weight: 700;
        src: url(https://fonts.example/face-bold.ttf) format('truetype');
      }
      @font-face {
        font-family: 'Spec Face';
        font-style: normal;
        font-weight: 400;
        src: url(https://fonts.example/face-400.ttf) format('truetype');
      }
    CSS
    old = Egui::Http.fetcher
    Egui::Http.use_fetcher do |url, _headers|
      if url.ends_with?(".css")
        Egui::Http::Result.new(200, css.to_slice, nil)
      else
        url.should contain("face-400.ttf") # 400, не bold
        Egui::Http::Result.new(200, wf_ttf, nil)
      end
    end
    Egui::WebFonts.load_css(ctx, "https://fonts.example/face.css",
      cache_dir: dir)
    wf_pump
    Egui::WebFonts.pump(ctx) # css разобран → запущен load веса 400
    wf_pump
    Egui::WebFonts.pump(ctx) # шрифт скачан и материализован
    Egui::WebFonts.loaded?("Spec Face").should be_true
    paths = ctx.deferred_font_paths["Spec Face"]?
    paths.should_not be_nil
    path = paths.not_nil!.first
    path.should contain("spec_face")
    Egui::Http.use_fetcher(&old)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "does not refetch an already installed family" do
    dir = wf_tmpdir
    ctx = Egui::Context.new
    ctx.register_deferred_font("Spec Local", ["/system/SpecLocal.ttf"])
    Egui::WebFonts.load(ctx, "Spec Local", "https://fonts.example/local.ttf",
      cache_dir: dir)
    Egui::WebFonts.state("Spec Local").should be_nil # сеть не тронута
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
