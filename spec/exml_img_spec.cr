require "spec"
require "file_utils"
require "../src/egui"

# `<img>` specs: the framework image tag (exml_img.cr). Decode runs
# off-frame (image_loader.cr's Isolated-context POOL) through the
# pure-Crystal images.cr JPEG layer — headless, so the whole
# submit→decode→register→paint pipeline runs without a backend. The
# registry stand-in counts uploads (register_rgba is frame-side by
# contract). odd_7x5.jpg is 7×5 — odd dimensions on purpose;
# real_progressive.jpg (1510×2048) decodes slow enough in the dev
# spec runner to make the loading state (the spinner) deterministic.

IMG_FIXTURE = File.join(__DIR__, "dataset", "odd_7x5.jpg")
IMG_SLOW = File.join(__DIR__, "dataset", "real_progressive.jpg")
IMG_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(1200.0, 1200.0))

class ImgSpecRegistry < Egui::TextureRegistry
  property uploads = [] of Tuple(Int32, Int32)

  def graphical? : Bool
    true
  end

  def register_rgba(width, height, data) : UInt64
    @uploads << {width, height}
    (@uploads.size).to_u64
  end

  def create_stream(width, height) : UInt64
    0_u64
  end

  def update(id, width, height, data) : Nil
  end

  def destroy(id) : Nil
  end
end

describe "exml <img>" do
  it "decodes through the pure-Crystal images.cr layer headless, scaled to the box" do
    bytes = File.read(IMG_FIXTURE).to_slice
    Egui::ImageCodec.sniff(bytes).should eq(:jpeg)
    frame = Egui::ImageCodec.decode(bytes).not_nil!
    frame.width.should eq(7)
    frame.height.should eq(5)
    frame.rgba.size.should eq(7 * 5 * 4)
    size = Egui::ImageCodec.image_size(bytes).not_nil!
    size.should eq(Egui::Vec2.new(7.0, 5.0))

    # scaled decode: a box BELOW the source (4×3 vs 7×5) comes back
    # as the 1/2 component-space average, never undersized
    scaled = Egui::ImageCodec.decode(bytes, 4, 3).not_nil!
    scaled.width.should eq(4)
    scaled.height.should eq(3)
    scaled.rgba.size.should eq(4 * 3 * 4)
  end

  it "renders off-frame, cover-crops in uv, resolves src against the document" do
    # The document and the fixture share a directory: the relative
    # src exercises the doc-dir resolution (exml_img.cr #img_path).
    dir = File.join("/tmp", "exml_img_spec_#{Process.pid}")
    Dir.mkdir_p(dir)
    exml = File.join(dir, "page.exml")
    FileUtils.cp(IMG_SLOW, File.join(dir, "photo.jpg"))
    File.write(exml, %(<page id="main/root"><central>
      <img src="photo.jpg" width="755" height="800"/>
    </central></page>))
    begin
      registry = ImgSpecRegistry.new
      ctx = Egui::Context.new
      ctx.textures = registry
      doc = Egui::Exml::Document.load(exml)
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new

      # Pump frames until a worker's result lands (drained by the
      # tag's poll); 5 ms sleeps give the pool time to decode.
      first_frame_cmds = nil
      200.times do
        ctx.begin_frame(Egui::RawInput.new(IMG_SCREEN,
          [] of Egui::Event, 0.016))
        renderer.render_routes(ctx, doc, rt)
        ctx.end_frame
        first_frame_cmds ||= ctx.painter.commands.dup
        break if ctx.async_image_state(File.join(dir, "photo.jpg")) == :ready
        sleep 5.milliseconds
      end

      path = File.join(dir, "photo.jpg")
      ctx.async_image_state(path).should eq(:ready)
      # scaled decode: the declared box 755×800 caps the decode — the
      # 1510×2048 source comes back as its 1/2 average (755×1024),
      # never full-frame
      registry.uploads.should eq([{755, 1024}])
      ctx.async_image_size(path).should eq(Egui::Vec2.new(755.0, 1024.0))

      # loading state: the spinner arc (no background rect of its own
      # — folder_gallery's tile spinner), frames keep coming
      first_frame_cmds.not_nil!.select(Egui::ArcCmd).size.should eq(1)

      # cover: box 755×800, scaled source 755×1024 → scale 1, source
      # window 755×800, centered → uv (0, 0.109375, 1, 0.78125)
      cmd = ctx.painter.commands.select(Egui::ImageCmd).last
      cmd.should_not be_nil
      cmd.texture_id.should eq(1_u64)
      cmd.rect.width.should eq(755.0)
      cmd.rect.height.should eq(800.0)
      cmd.uv.min.x.should be_close(0.0, 1e-9)
      cmd.uv.min.y.should be_close(0.109375, 1e-6)
      cmd.uv.width.should be_close(1.0, 1e-9)
      cmd.uv.height.should be_close(0.78125, 1e-6)

      # steady state: no duplicate decode/upload for the same path
      ctx.load_image_async(path)
      registry.uploads.size.should eq(1)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rounding attr and ecss class clip the picture (replaced element)" do
    dir = File.join("/tmp", "exml_img_spec_round_#{Process.pid}")
    Dir.mkdir_p(dir)
    exml = File.join(dir, "page.exml")
    FileUtils.cp(IMG_FIXTURE, File.join(dir, "photo.jpg"))
    File.write(exml, %(<page id="main/root"><central>
      <img src="photo.jpg" width="40" height="30" rounding="12"/>
      <img src="photo.jpg" width="40" height="30" class="poster"/>
      <img src="photo.jpg" width="40" height="30" rounding="capsule"/>
    </central></page>))
    begin
      ctx = Egui::Context.new
      ctx.textures = ImgSpecRegistry.new
      ctx.stylesheet.rule("poster", Egui::StyleVars{"rounding" => 9.0})
      doc = Egui::Exml::Document.load(exml)
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      200.times do
        ctx.begin_frame(Egui::RawInput.new(IMG_SCREEN,
          [] of Egui::Event, 0.016))
        renderer.render_routes(ctx, doc, rt)
        ctx.end_frame
        break if ctx.async_image_state(File.join(dir, "photo.jpg")) == :ready
        sleep 5.milliseconds
      end
      cmds = ctx.painter.commands.select(Egui::ImageCmd)
      cmds.size.should eq(3)
      # `rounding` attr: the quad's clip carries the corner radii and
      # is cut to the img's own rect.
      attr = cmds[0]
      corners = attr.clip_corners.should_not be_nil
      corners.not_nil!.max.should be_close(12.0, 1e-9)
      attr.clip.min.x.should be >= attr.rect.min.x - 1e-9
      attr.clip.max.x.should be <= attr.rect.max.x + 1e-9
      # ecss class token: the rule's rounding rides the quad the same way
      cls = cmds[1]
      cls.clip_corners.not_nil!.max.should be_close(9.0, 1e-9)
      # "capsule" resolves to half the short side (30/2)
      cmds[2].clip_corners.not_nil!.max.should be_close(15.0, 1e-9)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "re-decodes for a LARGER box (quality upgrade), answers same/smaller from the cache" do
    dir = File.join("/tmp", "exml_img_spec_upgrade_#{Process.pid}")
    Dir.mkdir_p(dir)
    FileUtils.cp(IMG_SLOW, File.join(dir, "photo.jpg"))
    path = File.join(dir, "photo.jpg")
    begin
      registry = ImgSpecRegistry.new
      ctx = Egui::Context.new
      ctx.textures = registry
      # grid-tile box: the 1510×2048 source comes back 1/4 (378×512 —
      # the largest step that still covers 256×256)
      200.times do
        ctx.load_image_async(path, 256, 256)
        break if ctx.async_image_state(path) == :ready
        sleep 5.milliseconds
      end
      ctx.async_image_state(path).should eq(:ready)
      registry.uploads.should eq([{378, 512}])

      # same/smaller box — the cached slot answers, no new job
      ctx.load_image_async(path, 256, 256)
      ctx.load_image_async(path, 100, 100)
      registry.uploads.size.should eq(1)

      # LARGER box — the quality upgrade: the slot re-loads and, while
      # the bigger decode is in flight, still returns the ready
      # (smaller) texture id — progressive quality, never a blank slot
      ctx.load_image_async(path, 1200, 1200)
      ctx.async_image_state(path).should eq(:loading)
      ctx.load_image_async(path, 1200, 1200).should eq(1_u64)
      200.times do
        ctx.load_image_async(path, 1200, 1200)
        break if ctx.async_image_state(path) == :ready
        sleep 5.milliseconds
      end
      ctx.async_image_state(path).should eq(:ready)
      # 1/2 (755×1024) doesn't cover 1200×1200 → full frame
      registry.uploads.should eq([{378, 512}, {1510, 2048}])
      ctx.async_image_size(path).should eq(Egui::Vec2.new(1510.0, 2048.0))
      # steady state: resubmitting the same box decodes nothing
      sleep 20.milliseconds
      ctx.load_image_async(path, 1200, 1200)
      registry.uploads.size.should eq(2)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "caches a failed path and paints the gray placeholder" do
    dir = File.join("/tmp", "exml_img_spec_fail_#{Process.pid}")
    Dir.mkdir_p(dir)
    exml = File.join(dir, "page.exml")
    File.write(exml, %(<page id="main/root"><central>
      <img src="missing.jpg" width="10" height="10"/>
    </central></page>))
    begin
      ctx = Egui::Context.new
      ctx.textures = ImgSpecRegistry.new
      doc = Egui::Exml::Document.load(exml)
      rt = Egui::Exml::Runtime.new
      renderer = Egui::Exml::Renderer.new
      20.times do
        ctx.begin_frame(Egui::RawInput.new(IMG_SCREEN,
          [] of Egui::Event, 0.016))
        renderer.render_routes(ctx, doc, rt)
        ctx.end_frame
        sleep 5.milliseconds
      end
      ctx.async_image_state(File.join(dir, "missing.jpg")).should eq(:failed)
      ctx.painter.commands.select(Egui::ImageCmd).size.should eq(0)
      # failed → the gray placeholder (alt text never renders)
      ctx.painter.commands.select(Egui::RectCmd)
        .any? { |cmd| cmd.fill == Egui::Exml::IMG_PLACEHOLDER }.should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
