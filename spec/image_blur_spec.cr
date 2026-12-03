# `filter: blur(R)` — гауссов блюр картинки: ImageCmd#blur через
# painter#image_blur, растровое зеркало (capybara/images.cr) гоняет
# тот же 9×9-таповый кернел, что шейдер бэкенда. Спецификация через
# двухцветный источник: вертикальная граница под блюром становится
# СМЕСЬЮ — ни чистый верх, ни чистый низ.

require "spec"
require "../src/egui"
require "../src/egui/capybara"
require "../src/egui/capybara/images"

BLUR_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(60.0, 40.0))

def px_at(r : Egui::Capybara::Raster, x : Int32, y : Int32)
  i = (y * r.width + x) * 4
  {r.pixels[i], r.pixels[i + 1], r.pixels[i + 2], r.pixels[i + 3]}
end

def blur_frame(ctx : Egui::Context, tex : UInt64, blur : Float64) : Nil
  ctx.begin_frame(Egui::RawInput.new(BLUR_SCREEN, [] of Egui::Event, 0.016))
  rect = Egui::Rect.from_min_size(Egui::Pos2.new(0.0, 0.0),
    Egui::Vec2.new(60.0, 40.0))
  if blur > 0.0
    ctx.painter.image_blur(tex, rect, radius: blur)
  else
    ctx.painter.image(rect, tex)
  end
  ctx.end_frame
end

describe "painter image blur" do
  it "a blurred two-tone image mixes the boundary (the raster kernel)" do
    ctx = Egui::Context.new
    ctx.textures = Egui::DummyTextureRegistry.new
    Egui::Capybara::Images.install!(ctx) # ImageCmds растерятся по-настоящему
    # источник 8×8: верх красный, низ синий
    rgba = Bytes.new(8 * 8 * 4)
    (0...8).each do |y|
      (0...8).each do |x|
        i = (y * 8 + x) * 4
        if y < 4
          rgba[i] = 255u8; rgba[i + 1] = 0u8; rgba[i + 2] = 0u8
        else
          rgba[i] = 0u8; rgba[i + 1] = 0u8; rgba[i + 2] = 255u8
        end
        rgba[i + 3] = 255u8
      end
    end
    tex = ctx.textures.register_rgba(8, 8, rgba)
    tex.should_not eq(0_u64)

    # покой: центр границы — чистые цвета
    blur_frame(ctx, tex, 0.0)
    plain = Egui::Capybara::Raster.new(60, 40, Egui::Color32.new(0, 0, 0, 0))
    plain.render(ctx.painter.commands)
    top = px_at(plain, 30, 10)
    bot = px_at(plain, 30, 30)
    top[0].should eq(255) # красный
    top[2].should eq(0)
    bot[2].should eq(255) # синий
    bot[0].should eq(0)

    # блюр 3pt (radius_px 3): строка границы — смесь
    blur_frame(ctx, tex, 3.0)
    raster = Egui::Capybara::Raster.new(60, 40, Egui::Color32.new(0, 0, 0, 0))
    raster.render(ctx.painter.commands)
    mid = px_at(raster, 30, 20)
    mid[0].should be > 0       # красный втянулся вниз
    mid[0].should be < 255     # но не чистый
    mid[2].should be > 0       # синий втянулся вверх
    mid[2].should be < 255
    # и симметрия смеси: кернел симметричен — R на строке ниже
    # границы равен B на строке выше (центры 3.6/3.4 текселя)
    above = px_at(raster, 30, 19)
    below = px_at(raster, 30, 20)
    below[0].should eq(above[2]) # красный ниже = синий выше
  end
end
