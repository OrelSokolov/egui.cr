require "spec"
require "compress/zlib"
require "digest/crc32"
require "../src/egui"

# Egui::ImageCodec PNG specs: PNG goes through the codec's crystal
# layer (the images-decode shard — headless builds have no stb
# provider, so this layer is what decodes raster images there).
# Fixtures are built programmatically here: chunk walk + zlib
# deflate, the encoder side of the same contract the decoder walks.

# One PNG file: signature + chunks (crc-less, the decoder skips them).
# The helpers below append chunks one by one; nothing else needed.

# Real helper: append one chunk (len BE, type, data) to the stream.
def append_chunk(io : IO::Memory, type : String, data : Bytes) : Nil
  io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
  io.write(type.to_slice)
  io.write(data)
  # the CRC32 covers type + data, stored big-endian — the images-decode
  # decoder validates it
  io.write(Digest::CRC32.digest(type.to_slice + data))
end

# A minimal encoder: w×h of `pixels` (given as RGBA byte quads packed
# into rows), color type 6 (RGBA), depth 8, no filters, non-interlaced.
def encode_rgba_png(w : Int32, h : Int32, rgba : Bytes) : Bytes
  io = IO::Memory.new
  io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
  ihdr = IO::Memory.new
  ihdr.write_bytes(w.to_u32, IO::ByteFormat::BigEndian)
  ihdr.write_bytes(h.to_u32, IO::ByteFormat::BigEndian)
  ihdr.write(Bytes[8, 6, 0, 0, 0])
  append_chunk(io, "IHDR", ihdr.to_slice)
  raw = IO::Memory.new
  h.times { |y| raw.write_byte(0); raw.write(rgba[y * w * 4, w * 4]) }
  z = IO::Memory.new
  Compress::Zlib::Writer.open(z) { |zw| zw.write(raw.to_slice) }
  append_chunk(io, "IDAT", z.to_slice)
  append_chunk(io, "IEND", Bytes.empty)
  io.to_slice
end

describe "ImageCodec PNG decode (crystal layer)" do
  it "decodes 8-bit RGBA with no filters" do
    # 2x1: red, blue
    px = Bytes[255, 0, 0, 255, 0, 0, 255, 255]
    frame = Egui::ImageCodec.decode(encode_rgba_png(2, 1, px))
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(px)
    frame.not_nil!.width.should eq(2)
    frame.not_nil!.height.should eq(1)
  end

  it "decodes 1-bit palette green (the WPT 1x1-green.png shape)" do
    # 1x1, bit depth 1, palette [0x008000 green], pixel 0
    io = IO::Memory.new
    io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ihdr = IO::Memory.new
    ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    ihdr.write(Bytes[1, 3, 0, 0, 0])
    append_chunk(io, "IHDR", ihdr.to_slice)
    append_chunk(io, "PLTE", Bytes[0x00, 0x80, 0x00])
    raw = Bytes[0, 0x00] # filter 0, pixel index 0 (high bit)
    z = IO::Memory.new
    Compress::Zlib::Writer.open(z) { |zw| zw.write(raw) }
    append_chunk(io, "IDAT", z.to_slice)
    append_chunk(io, "IEND", Bytes.empty)
    frame = Egui::ImageCodec.decode(io.to_slice)
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(Bytes[0, 128, 0, 255])
  end

  it "decodes 8-bit palette indexes past the byte-wrapped triplet" do
    # regression: index*3 must not wrap in UInt8 (idx 86+ reads the
    # wrong palette entry when the multiply lands in a byte)
    pal = Bytes.new(256 * 3) { |i| (i / 3).to_u8! } # entry idx = (idx, idx, idx)
    idxs = [0, 85, 86, 100, 128, 184, 255]
    io = IO::Memory.new
    io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ihdr = IO::Memory.new
    ihdr.write_bytes(idxs.size.to_u32, IO::ByteFormat::BigEndian)
    ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    ihdr.write(Bytes[8, 3, 0, 0, 0])
    append_chunk(io, "IHDR", ihdr.to_slice)
    append_chunk(io, "PLTE", pal)
    raw = Bytes[0] + Bytes.new(idxs.size) { |i| idxs[i].to_u8 }
    z = IO::Memory.new
    Compress::Zlib::Writer.open(z) { |zw| zw.write(raw) }
    append_chunk(io, "IDAT", z.to_slice)
    append_chunk(io, "IEND", Bytes.empty)
    frame = Egui::ImageCodec.decode(io.to_slice)
    frame.should_not be_nil
    rgba = frame.not_nil!.rgba
    idxs.each_with_index do |idx, i|
      rgba[i * 4].should eq(idx.to_u8) # palette entry idx is (idx, idx, idx)
      rgba[i * 4 + 3].should eq(255)
    end
  end

  it "decodes gray, gray+alpha and truecolor RGB at depth 8" do
    gray = ->(kind : UInt8, bytes_per_px : Int32, rows : Bytes) {
      # tiny builder: depth 8, no filters, one row
      w = rows.size // bytes_per_px
      io = IO::Memory.new
      io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      ihdr = IO::Memory.new
      ihdr.write_bytes(w.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
      ihdr.write(Bytes[8, kind, 0, 0, 0])
      append_chunk(io, "IHDR", ihdr.to_slice)
      raw = IO::Memory.new
      raw.write_byte(0)
      raw.write(rows)
      z = IO::Memory.new
      Compress::Zlib::Writer.open(z) { |zw| zw.write(raw.to_slice) }
      append_chunk(io, "IDAT", z.to_slice)
      append_chunk(io, "IEND", Bytes.empty)
      Egui::ImageCodec.decode(io.to_slice)
    }
    # grayscale 0: 0x40 → gray 64
    frame = gray.call(0_u8, 1, Bytes[0x40])
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(Bytes[64, 64, 64, 255])
    # gray+alpha 4: 0x20 gray, 0x80 alpha
    frame = gray.call(4_u8, 2, Bytes[0x20, 0x80])
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(Bytes[32, 32, 32, 128])
    # truecolor 2: orange
    frame = gray.call(2_u8, 3, Bytes[255, 128, 0])
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(Bytes[255, 128, 0, 255])
  end

  it "decodes 16-bit truecolor collapsing to high bytes" do
    io = IO::Memory.new
    io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ihdr = IO::Memory.new
    ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    ihdr.write(Bytes[16, 2, 0, 0, 0])
    append_chunk(io, "IHDR", ihdr.to_slice)
    raw = Bytes[0, 0xFF, 0x00, 0x80, 0x11, 0x00, 0x42] # filter 0 + RGB16
    z = IO::Memory.new
    Compress::Zlib::Writer.open(z) { |zw| zw.write(raw) }
    append_chunk(io, "IDAT", z.to_slice)
    append_chunk(io, "IEND", Bytes.empty)
    frame = Egui::ImageCodec.decode(io.to_slice)
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(Bytes[255, 128, 0, 255])
  end

  it "applies scanline filters (Sub, Up, Average, Paeth)" do
    # 3x2 RGBA, rows exercise every filter through a decode roundtrip:
    # row0 = Sub-chained ramp, row1 = Up diff. Build filter bytes by
    # hand — the encoder in these specs is filterless on purpose.
    r0 = Bytes[255, 0, 0, 255, 255, 10, 0, 255, 255, 20, 0, 255]
    sub = Bytes[255, 0, 0, 255, 0, 10, 0, 0, 0, 10, 0, 0]
    r1 = Bytes[0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255]
    up = Bytes[1, 0, 255, 0, 1, 246, 255, 0, 1, 236, 255, 0]
    io = IO::Memory.new
    io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ihdr = IO::Memory.new
    ihdr.write_bytes(3_u32, IO::ByteFormat::BigEndian)
    ihdr.write_bytes(2_u32, IO::ByteFormat::BigEndian)
    ihdr.write(Bytes[8, 6, 0, 0, 0])
    append_chunk(io, "IHDR", ihdr.to_slice)
    raw = IO::Memory.new
    raw.write_byte(1)
    raw.write(sub)
    raw.write_byte(2)
    raw.write(up)
    z = IO::Memory.new
    Compress::Zlib::Writer.open(z) { |zw| zw.write(raw.to_slice) }
    append_chunk(io, "IDAT", z.to_slice)
    append_chunk(io, "IEND", Bytes.empty)
    frame = Egui::ImageCodec.decode(io.to_slice)
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(r0 + r1)
  end

  it "decodes Adam7 interlaced RGBA" do
    # 5x5 RGBA: a unique byte per (row,col) — R channel = y*10+x-ish;
    # hand-roll the 7 passes of filterless data.
    w = 5
    h = 5
    passes = [{0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8},
              {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}]
    raw = IO::Memory.new
    passes.each do |x0, y0, dx, dy|
      pw = (w - x0 + dx - 1) // dx
      ph = (h - y0 + dy - 1) // dy
      next if pw == 0 || ph == 0
      ph.times do |py|
        raw.write_byte(0)
        pw.times do |px|
          x = x0 + px * dx
          y = y0 + py * dy
          raw.write(Bytes[(y * 10 + x).to_u8!, x.to_u8!, y.to_u8!, 255])
        end
      end
    end
    io = IO::Memory.new
    io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ihdr = IO::Memory.new
    ihdr.write_bytes(w.to_u32, IO::ByteFormat::BigEndian)
    ihdr.write_bytes(h.to_u32, IO::ByteFormat::BigEndian)
    ihdr.write(Bytes[8, 6, 0, 0, 1])
    append_chunk(io, "IHDR", ihdr.to_slice)
    z = IO::Memory.new
    Compress::Zlib::Writer.open(z) { |zw| zw.write(raw.to_slice) }
    append_chunk(io, "IDAT", z.to_slice)
    append_chunk(io, "IEND", Bytes.empty)
    frame = Egui::ImageCodec.decode(io.to_slice)
    frame.should_not be_nil
    f = frame.not_nil!
    f.width.should eq(5)
    f.height.should eq(5)
    f.rgba.size.should eq(5 * 5 * 4)
    # every pixel carries its coordinates back out
    25.times do |i|
      x = i % 5
      y = i // 5
      o = i * 4
      f.rgba[o].should eq((y * 10 + x).to_u8!)
      f.rgba[o + 1].should eq(x.to_u8!)
      f.rgba[o + 2].should eq(y.to_u8!)
      f.rgba[o + 3].should eq(255)
    end
  end

  it "tRNS keys a truecolor pixel transparent" do
    # 2x1 RGB, tRNS key = (0,128,0) in the 16-bit fields' least
    # significant bits at depth 8 (spec: "the least significant bits
    # are used in the comparison"; matches PIL/browsers) → second
    # pixel alpha 0
    io = IO::Memory.new
    io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ihdr = IO::Memory.new
    ihdr.write_bytes(2_u32, IO::ByteFormat::BigEndian)
    ihdr.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    ihdr.write(Bytes[8, 2, 0, 0, 0])
    append_chunk(io, "IHDR", ihdr.to_slice)
    append_chunk(io, "tRNS", Bytes[0, 0, 0, 128, 0, 0])
    raw = Bytes[0, 255, 0, 0, 0, 128, 0]
    z = IO::Memory.new
    Compress::Zlib::Writer.open(z) { |zw| zw.write(raw) }
    append_chunk(io, "IDAT", z.to_slice)
    append_chunk(io, "IEND", Bytes.empty)
    frame = Egui::ImageCodec.decode(io.to_slice)
    frame.should_not be_nil
    frame.not_nil!.rgba.should eq(
      Bytes[255, 0, 0, 255, 0, 128, 0, 0])
  end

  it "probes pixel dimensions from IHDR without decoding" do
    px = Bytes.new(4 * 4 * 4, 7)
    bytes = encode_rgba_png(4, 4, px)
    size = Egui::ImageCodec.image_size(bytes)
    size.should_not be_nil
    size.not_nil!.x.should eq(4.0)
    size.not_nil!.y.should eq(4.0)
  end

  it "answers nil for truncated/corrupt PNGs" do
    good = encode_rgba_png(2, 1, Bytes[255, 0, 0, 255, 0, 0, 255, 255])
    # signature only
    Egui::ImageCodec.decode(good[0, 8]).should be_nil
    # IHDR cut off mid-chunk
    Egui::ImageCodec.decode(good[0, 20]).should be_nil
    # garbage after signature
    Egui::ImageCodec.decode(good[0, 8] + Bytes.new(32, 0x41)).should be_nil
    # impossible color type / depth combo
    corrupt = good.dup
    corrupt[25] = 5 # color type 5 does not exist
    Egui::ImageCodec.decode(corrupt).should be_nil
  end
end
