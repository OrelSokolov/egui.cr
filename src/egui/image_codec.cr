# Image decode seam (no upstream counterpart — egui apps arrive with
# pre-decoded textures; here the core owns the pipeline).
#
# The core never knows WHO decodes PNG/JPEG/…: widgets, markdown and
# the cursor-image path see only decoded RGBA8 frames. The interface
# is bytes-in — the caller owns file/network IO:
#
#   * `ImageCodec.decode(bytes)`     — full-frame straight-alpha RGBA8
#   * `ImageCodec.image_size(bytes)` — header-only probe for
#     layout-side sizing (the provider parses the header only)
#
# `sniff` is pure Crystal (magic bytes) and provider-independent: it
# answers "which format is this" without decoding. Bitmap decoding
# runs through TWO layers: the pure-Crystal images.cr shard (JPEG —
# a zune-jpeg port; no C shim, so it works headless, on every
# cross-compile target and from the off-frame ImageLoader thread)
# and the installable provider (stb_image on the sokol backend —
# JPEG/PNG/GIF/BMP), installed with `ImageCodec.use`, exactly like
# SystemPorts. The crystal layer (images-decode shard) covers PNG/
# QOI/BMP/GIF too, so headless builds see identical answers. SVG is
# the third, shared fallback (NanoSvgCr).
#
# Layer ORDER is a compile-time switch (`-Degui_img_c`, set by the
# dev build in the Rakefile): with it the C provider answers FIRST —
# an unoptimized pure-Crystal JPEG decode is 10-100x slower and the
# gallery crawls in dev binaries, while stb is fast at any opt level.
# Release and headless builds keep the images.cr layer first (JPEG
# without a backend shim, identical answers on every target).
#
# The core stays headless: with no provider installed, JPEG, PNG,
# QOI, BMP, GIF and SVG still decode (the images-decode and NanoSvgCr
# layers need no backend).

require "images-decode"

module Egui
  module ImageCodec
    # One decoded frame: `width`×`height` straight-alpha RGBA8 pixels
    # (`rgba.size == width * height * 4`).
    record Frame, width : Int32, height : Int32, rgba : Bytes

    # A decode answer plus the layer that produced it — the [img] log
    # lines say "crystal way" / "C way" so the engine is visible
    # straight from a run's STDERR. `engine` is `:crystal` (the
    # pure-Crystal images.cr JPEG layer) or `:c` (the installed
    # provider or the NanoSvgCr shim).
    record Decoded, frame : Frame, engine : Symbol do
      def way : String
        @engine == :c ? "C way" : "Crystal way"
      end
    end

    class_getter implementation : Implementation = Implementation.new

    # Install a decode provider (called by the backend).
    def self.use(implementation : Implementation) : Nil
      @@implementation = implementation
    end

    # Decode a full frame; nil = undecodable (unknown format, corrupt
    # data). Layer order: the pure-Crystal images.cr set (JPEG — it
    # needs no backend shim, so the answer is identical headless and
    # cross-compiled), then the installed provider (stb: PNG/GIF/BMP),
    # then the NanoSvgCr SVG fallback at the SVG's intrinsic size.
    #
    # `box_w/box_h` — the DISPLAY box in px, when the caller knows it:
    # the images.cr layer decodes SCALED to it — the largest 1/2..1/8
    # step that still COVERS the box (a texture never comes back
    # smaller than what is on screen), so a 48 MP photo behind a
    # 300 px tile never materializes full-frame. Pass the box ALWAYS
    # when one exists (the scaled-decode contract). Layers without
    # scaled decode (stb, SVG) ignore the box and decode full-frame.
    def self.decode(bytes : Bytes, box_w : Int32? = nil,
                    box_h : Int32? = nil) : Frame?
      decode_with_engine(bytes, box_w, box_h).try(&.frame)
    end

    # Same decode, reporting WHICH layer answered (see `Decoded`) —
    # the logging callers (ImageLoader, Context#load_image) tag their
    # [img] lines with it. Layer order: images.cr first by default
    # (see the file header), C provider first under -Degui_img_c (dev
    # builds — stb's JPEG at any opt level; the images.cr layer stays
    # the fallback for dev-headless runs without a provider).
    def self.decode_with_engine(bytes : Bytes, box_w : Int32? = nil,
                                box_h : Int32? = nil) : Decoded?
      {% if flag?(:egui_img_c) %}
      if (frame = implementation.decode(bytes))
        return Decoded.new(frame, :c)
      end
      if (frame = images_decode(bytes, box_w, box_h))
        return Decoded.new(frame, :crystal)
      end
      {% else %}
      if (frame = images_decode(bytes, box_w, box_h))
        return Decoded.new(frame, :crystal)
      end
      if (frame = implementation.decode(bytes))
        return Decoded.new(frame, :c)
      end
      {% end %}
      if (frame = svg_decode(bytes))
        return Decoded.new(frame, :c)
      end
    end

    # Pixel dimensions without decoding the pixels — nil = unknown.
    # Same layer order as #decode (the images-decode probe is
    # header-only, pure Crystal).
    def self.image_size(bytes : Bytes) : Vec2?
      images_size(bytes) || implementation.image_size(bytes) || svg_image_size(bytes)
    end

    # The images-decode layer: pure-Crystal bitmap decoding — JPEG
    # (the zune-jpeg port) plus PNG/QOI/BMP/GIF since 0.2.0 — so
    # headless builds (no sokol shim → no stb provider) decode
    # raster images too: the WPT runner's support PNGs, specs and
    # screenshot tools. The box goes to decode_at_least — the scaled
    # step that still covers it.
    private def self.images_decode(bytes : Bytes, box_w : Int32?,
                                   box_h : Int32?) : Frame?
      frame = if box_w && box_h
        Images.decode_at_least(bytes, box_w, box_h)
      else
        Images.decode(bytes)
      end
      if frame
        Frame.new(width: frame.width, height: frame.height, rgba: frame.rgba)
      end
    end

    private def self.images_size(bytes : Bytes) : Vec2?
      if (size = Images.probe(bytes))
        Vec2.new(size.width.to_f64, size.height.to_f64)
      end
    end

    # An SVG payload: `<svg` within the head (an optional <?xml?/doctype/
    # comment prolog may precede it; bitmaps never match).
    private def self.svg?(bytes : Bytes) : Bool
      head = String.new(bytes[0, {bytes.size, 1024}.min])
      head.includes?("<svg") || head.includes?("<SVG")
    end

    # SVG → RGBA at the viewBox's intrinsic size (the caller scales);
    # `currentColor` resolves to black, like an <img> with no CSS color.
    # nil for sources NanoSVG cannot size.
    private def self.svg_decode(bytes : Bytes) : Frame?
      return nil unless svg?(bytes)
      source = String.new(bytes)
      img = NanoSvgCr.image(source, Color32.new(0, 0, 0))
      return nil unless img
      w = {img.width.ceil.to_i, 1}.max
      h = {img.height.ceil.to_i, 1}.max
      rgba = NanoSvgCr.rasterize(source, Color32.new(0, 0, 0), w, h)
      rgba ? Frame.new(width: w, height: h, rgba: rgba) : nil
    end

    private def self.svg_image_size(bytes : Bytes) : Vec2?
      return nil unless svg?(bytes)
      img = NanoSvgCr.image(String.new(bytes), Color32.new(0, 0, 0))
      return nil unless img
      Vec2.new(img.width.to_f, img.height.to_f)
    end

    # Magic-byte sniffer: which image format these bytes are, or nil
    # for "not a recognized image" / too short. Pure Crystal — it never
    # consults the provider, so it works headless and stays correct
    # across providers. Note the images.cr layer decodes :jpeg and the
    # stb provider :png/:jpeg/:gif/:bmp — sniffing :webp/:ico/:tiff
    # says what the data IS, not that a layer can decode it.
    def self.sniff(bytes : Bytes) : Symbol?
      return nil if bytes.size < 12
      case
      when bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E &&
           bytes[3] == 0x47 && bytes[4] == 0x0D && bytes[5] == 0x0A &&
           bytes[6] == 0x1A && bytes[7] == 0x0A
        :png
      when bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
        :jpeg
      when bytes[0] == 'G'.ord && bytes[1] == 'I'.ord && bytes[2] == 'F'.ord
        :gif
      when bytes[0] == 'B'.ord && bytes[1] == 'M'.ord
        :bmp
      when bytes[0] == 'R'.ord && bytes[1] == 'I'.ord && bytes[2] == 'F'.ord &&
           bytes[3] == 'F'.ord && bytes[8] == 'W'.ord && bytes[9] == 'E'.ord &&
           bytes[10] == 'B'.ord && bytes[11] == 'P'.ord
        :webp
      when bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1 && bytes[3] == 0
        :ico
      when (bytes[0] == 'I'.ord && bytes[1] == 'I'.ord && bytes[2] == 0x2A &&
            bytes[3] == 0) ||
           (bytes[0] == 'M'.ord && bytes[1] == 'M'.ord && bytes[2] == 0 &&
            bytes[3] == 0x2A)
        :tiff
      else
        nil
      end
    end

    # Provider seam; the default is the headless no-op.
    class Implementation
      # Full-frame straight-alpha RGBA8 decode; nil = undecodable.
      def decode(bytes : Bytes) : Frame?
        nil
      end

      # Header-only pixel-size probe; nil = unknown.
      def image_size(bytes : Bytes) : Vec2?
        nil
      end
    end
  end
end
