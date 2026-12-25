require "spec"
require "../src/egui"
require "file_utils"

# Egui::Assets — the Android extractor's platform-neutral half: the
# index format, the stamp shortcut (stat, not a byte compare), the
# extract/keep decision, and the progress overlay the driver draws
# while the deferred pass runs.

describe Egui::Assets do
  it "parses the index: sha1+size lines, legacy bare paths, blanks" do
    sha = "a" * 40
    idx = "#{sha} 225250603 models/encoder_int8.onnx\n" \
          "pages/main.exml\n\n  \n" \
          "#{sha.upcase} 12 x.txt\n"
    es = Egui::Assets.parse_index(idx)
    es.size.should eq(3)
    es[0].rel.should eq("models/encoder_int8.onnx")
    es[0].size.should eq(225250603_i64)
    es[0].sha1.should eq(sha) # lowercased
    es[1].rel.should eq("pages/main.exml")
    es[1].size.should eq(-1_i64) # legacy: the APK is asked at boot
    es[1].sha1.should be_nil
    es[2].sha1.should eq(sha)
  end

  it "extract writes a missing file and keeps a current copy" do
    root = File.join(Dir.tempdir, "egui_assets_spec_#{rand(9999)}")
    FileUtils.mkdir_p(root)
    begin
      src = {"a/big.bin" => Bytes.new(2_000_000) { |i| (i % 251).to_u8 }}
      read = ->(rel : String) { src[rel]? }
      # the digest through the same helper the builder uses
      tmp = File.join(root, "src.bin")
      File.write(tmp, src["a/big.bin"].not_nil!)
      e = Egui::Assets::Entry.new("a/big.bin", 2_000_000_i64,
        Egui::Assets.file_sha1(tmp))
      File.delete(tmp)

      Egui::Assets.extract(e, root, &read).should be_true
      File.size(File.join(root, "a/big.bin")).should eq(2_000_000)
      # second run: current → kept, the reader is never asked
      asked = false
      Egui::Assets.extract(e, root) { |_rel| asked = true; nil }.should be_false
      asked.should be_false
      # a missing source is a failure, not a crash
      Egui::Assets.extract(Egui::Assets::Entry.new("a/gone.bin", 3_i64, nil), root) { nil }
        .should be_false
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "stamp: fresh on a matching restart, stale on change" do
    root = File.join(Dir.tempdir, "egui_assets_spec_#{rand(9999)}")
    FileUtils.mkdir_p(root)
    begin
      content = "hello asset"
      File.write(File.join(root, "s.tmp"), content)
      sha = Egui::Assets.file_sha1(File.join(root, "s.tmp"))
      File.delete(File.join(root, "s.tmp"))
      e = Egui::Assets::Entry.new("s/small.txt", content.size.to_i64, sha)
      idx = "#{sha} #{content.size} s/small.txt\n"
      Egui::Assets.stamp_fresh?(idx, [e], root).should be_false # nothing yet
      Egui::Assets.extract(e, root) { |_r| content.to_slice }
      Egui::Assets.stamp_fresh?(idx, [e], root).should be_false # no stamp yet
      Egui::Assets.write_stamp(root, idx)
      Egui::Assets.stamp_fresh?(idx, [e], root).should be_true
      # a changed size on disk → stale (stats only, no read)
      File.write(File.join(root, "s/small.txt"), "hello asset!")
      Egui::Assets.stamp_fresh?(idx, [e], root).should be_false
      # a new build (other index text) → stale
      File.write(File.join(root, "s/small.txt"), content)
      Egui::Assets.stamp_fresh?(idx + "x 1 y\n", [e], root).should be_false
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "show_overlay draws the card while the task is active, nothing after" do
    Egui::SystemPorts::BackgroundTasks.clear
    Egui::SystemPorts::BackgroundTasks.start(Egui::Assets::TASK_ID, "Распаковка файлов", 200_i64)
    Egui::SystemPorts::BackgroundTasks.report(Egui::Assets::TASK_ID, 100_i64, 200_i64)
    screen = Egui::Rect.from_min_size(Egui::Pos2.new(0.0, 0.0), Egui::Vec2.new(400.0, 600.0))
    ctx = Egui::Context.new
    ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
    Egui::Assets.show_overlay(ctx)
    ctx.end_frame
    texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
    texts.should contain("Готовлю приложение…")
    texts.should contain("Распаковка файлов: 50%")
    ctx.painter.commands.select(Egui::ArcCmd).size.should eq(1) # the spinner

    # finished → no overlay, no dim
    Egui::SystemPorts::BackgroundTasks.finish(Egui::Assets::TASK_ID)
    ctx = Egui::Context.new
    ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
    Egui::Assets.show_overlay(ctx)
    ctx.end_frame
    ctx.painter.commands.select(Egui::TextCmd).should be_empty
  ensure
    Egui::SystemPorts::BackgroundTasks.clear
  end
end
