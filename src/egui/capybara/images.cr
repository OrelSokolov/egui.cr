# Optional Capybara image leg: real pixels in headless screenshots.
#
# Composites ImageCmds through the Context's TextureRegistry pixel
# backup (DummyTextureRegistry keeps the uploaded RGBA bytes; the GPU
# backend keeps none) — bilinear sampling of the cmd's uv window with
# its tint (nearest when the cmd asks for point sampling), src-over
# like every other primitive. Without this file ImageCmds draw the
# checker placeholder.
#
# This leg only RASTERIZES already-uploaded textures; decoding image
# FILES stays the ImageCodec seam's business — install a provider
# alongside (the sokol backend's StbImageCodec when the shim is
# linked) or `Context#load_image` keeps answering 0:
#
#   require "egui/capybara"
#   require "egui/capybara/images"
#   Egui::Capybara::Images.install!(ctx)

module Egui
  module Capybara
    module Images
      # Hook `Raster`'s image renderer onto `ctx`'s texture registry.
      def self.install!(ctx : Egui::Context) : Nil
        Egui::Capybara::Raster.image_renderer = ->(cmd : ImageCmd,
          raster : Egui::Capybara::Raster) do
          raster.draw_texture(cmd, ctx)
        end
      end

      # Convenience for Sessions/suites: install into the app's context.
      def self.install_for!(app : Egui::App) : Nil
        install!(app.ctx)
      end
    end
  end
end

# The texture compositor, re-opened onto Raster (kept out of the core
# rasterizer: it needs the live Context's TextureRegistry).
class Egui::Capybara::Raster
  def draw_texture(cmd : Egui::ImageCmd, ctx : Egui::Context) : Nil
    tw, th, rgba = begin
      ctx.textures.pixels(cmd.texture_id) ||
        (return placeholder_image(cmd))
    end

    r = cmd.rect
    return if r.width <= 0.0 || r.height <= 0.0
    # Browser pixel snapping, the same as the rect path: an image's
    # paint rect lands on the device-pixel grid (crisp edges, exact
    # tile rows), layout stays float.
    r = Rect.new(Pos2.new(r.min.x.round, r.min.y.round),
      Pos2.new(r.max.x.round, r.max.y.round))
    tint = cmd.tint
    tinted = tint.r != 255 || tint.g != 255 || tint.b != 255 ||
             tint.a != 255

    # `filter: blur(Rpt)`: the CPU raster's own 9×9-tap gaussian
    # kernel (spacing R/2, sigma 2 grid units → the effective screen σ
    # is R — CSS filter semantics; box-shadow's σ = R/2 does not apply
    # here), offsets in TEXTURE pixels. The GPU path is the Dual
    # Kawase chain (σ = blur, see src/c_extensions/sokol_shim.c) — the raster's
    # ppp is 1, so texture == screen pixels there and the results stay
    # visually comparable.
    blur = cmd.blur
    if blur > 0.0
      radius_px = blur # the raster's pixels-per-point is 1
      taps = [] of {Float64, Float64, Float64}
      (-4..4).each do |j|
        (-4..4).each do |i|
          w = Math.exp(-(i * i + j * j).to_f64 / 8.0)
          taps << {i * radius_px / 2.0 / tw, j * radius_px / 2.0 / th, w}
        end
      end
      wsum = taps.sum(&.[2])
      (r.top.to_i...r.bottom.to_i).each do |y|
        (r.left.to_i...r.right.to_i).each do |x|
          u = (x + 0.5 - r.min.x) / r.width
          v = (y + 0.5 - r.min.y) / r.height
          ar = ag = ab = 0.0
          taps.each do |du, dv, w|
            cr, cg, cb, _ca = sample(rgba, tw, th, cmd, u + du, v + dv)
            ar += cr * w
            ag += cg * w
            ab += cb * w
          end
          blend_px(x, y,
            Egui::Color32.rgba((ar / wsum).round.to_u8,
              (ag / wsum).round.to_u8, (ab / wsum).round.to_u8, 255u8),
            1.0, cmd.clip, corners: cmd.clip_corners)
        end
      end
      return
    end

    # CSS `background-image` tiling (`ImageCmd#tile`): each tile draws
    # the cmd's uv window; pixels past the pattern (a `repeat-x` row's
    # empty rest, `no-repeat`'s single tile) stay unpainted. The
    # per-pixel mod maps the screen point back into the tile.
    if (tile = cmd.tile) && tile.x > 0.0 && tile.y > 0.0
      # `background-attachment: fixed`: the tile grid maps in SCREEN
      # space (the viewport is the pattern's positioning area), the
      # box only clips — `tile_pos` is already a screen offset.
      bx = cmd.tile_fixed? ? 0.0 : r.min.x
      by = cmd.tile_fixed? ? 0.0 : r.min.y
      # the pattern anchor snaps to the device-pixel grid like the
      # paint rect above: a fractional anchor (`bottom right` against
      # a fractional root-box height) would bilinear-blend every tile
      # edge into a half-transparent halo an integer-aligned drawing
      # never shows
      off = Vec2.new(cmd.tile_pos.x.round, cmd.tile_pos.y.round)
      (r.top.to_i...r.bottom.to_i).each do |y|
        (r.left.to_i...r.right.to_i).each do |x|
          dx = x + 0.5 - bx
          dy = y + 0.5 - by
          case cmd.repeat
          when :repeat_x
            # one tile row, anchored at the position offset
            next if dy < off.y || dy >= off.y + tile.y
            fx = (dx - off.x) % tile.x
            fy = dy - off.y
          when :repeat_y
            next if dx < off.x || dx >= off.x + tile.x
            fx = dx - off.x
            fy = (dy - off.y) % tile.y
          when :no_repeat
            next if dx < off.x || dy < off.y ||
                    dx >= off.x + tile.x || dy >= off.y + tile.y
            fx = dx - off.x
            fy = dy - off.y
          else
            # the pattern fills the whole area, aligned so a tile
            # origin lands on the offset (CSS repeat semantics — tiles
            # also cover the region above/left of the anchor)
            fx = (dx - off.x) % tile.x
            fy = (dy - off.y) % tile.y
            fx += tile.x if fx < 0
            fy += tile.y if fy < 0
          end
          u = fx / tile.x
          v = fy / tile.y
          cr, cg, cb, ca = sample(rgba, tw, th, cmd, u, v)
          next if ca <= 0
          if tinted
            cr = cr * tint.r // 255
            cg = cg * tint.g // 255
            cb = cb * tint.b // 255
            ca = ca * tint.a // 255
            next if ca <= 0
          end
          blend_px(x, y, Egui::Color32.rgba(cr, cg, cb, ca),
            ca.to_f64 / 255.0, cmd.clip, corners: cmd.clip_corners)
        end
      end
      return
    end

    (r.top.to_i...r.bottom.to_i).each do |y|
      (r.left.to_i...r.right.to_i).each do |x|
        # screen → uv window (0..1) → texture space
        u = (x + 0.5 - r.min.x) / r.width
        v = (y + 0.5 - r.min.y) / r.height
        cr, cg, cb, ca = sample(rgba, tw, th, cmd, u, v)
        next if ca <= 0
        if tinted
          cr = cr * tint.r // 255
          cg = cg * tint.g // 255
          cb = cb * tint.b // 255
          ca = ca * tint.a // 255
          next if ca <= 0
        end
        blend_px(x, y, Egui::Color32.rgba(cr, cg, cb, ca),
          ca.to_f64 / 255.0, cmd.clip, corners: cmd.clip_corners)
      end
    end
  end

  # One texel pull, point-sampled (`nearest` — pixel-art) or bilinear
  # over straight-alpha rgba (the GPU default). Coordinates are clamped
  # at the edges like a sampler with CLAMP_TO_EDGE.
  private def sample(rgba : Bytes, tw : Int32, th : Int32,
                     cmd : Egui::ImageCmd, u : Float64, v : Float64)
    fu = (cmd.uv.min.x + u * cmd.uv.width) * tw - 0.5
    fv = (cmd.uv.min.y + v * cmd.uv.height) * th - 0.5
    if cmd.nearest?
      x = fu.round.clamp(0.0, (tw - 1).to_f64).to_i
      y = fv.round.clamp(0.0, (th - 1).to_f64).to_i
      i = (y * tw + x) * 4
      return rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]
    end

    x0 = fu.floor.to_i
    y0 = fv.floor.to_i
    fx = fu - x0
    fy = fv - y0
    x0 = x0.clamp(0, tw - 1); x1 = (x0 + 1).clamp(0, tw - 1)
    y0 = y0.clamp(0, th - 1); y1 = (y0 + 1).clamp(0, th - 1)
    i00 = (y0 * tw + x0) * 4; i10 = (y0 * tw + x1) * 4
    i01 = (y1 * tw + x0) * 4; i11 = (y1 * tw + x1) * 4

    out = StaticArray(Int32, 4).new(0)
    4.times do |c|
      # Int32 math: channel deltas go both ways, UInt8 - UInt8 underflows
      top = rgba[i00 + c].to_i32 +
        ((rgba[i10 + c].to_i32 - rgba[i00 + c].to_i32) * fx).round.to_i
      bot = rgba[i01 + c].to_i32 +
        ((rgba[i11 + c].to_i32 - rgba[i01 + c].to_i32) * fx).round.to_i
      out[c] = top + ((bot - top) * fy).round.to_i
    end
    {out[0], out[1], out[2], out[3]}
  end
end
