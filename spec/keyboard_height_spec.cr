# On-screen keyboard height (Context#keyboard_height): backend-reported
# values win over the manual setter (RawInput path, as safe_area /
# font_scale), a nil report leaves the manual value alone (desktops /
# mocks), and a negative probe is garbage-guarded to 0. Consumers:
# BottomSheet lifts its anchor above the keyboard, ScrollArea scrolls
# the focused text input above the screen-bottom cut (the mobile
# counterpart of native scroll-into-view).

require "spec"
require "../src/egui"
require "../src/egui/containers/bottom_sheet"
require "../src/egui/containers/scroll_area"

KB_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(400.0, 600.0))

def kb_frame(ctx : Egui::Context, keyboard : Float64?, time : Float64 = 0.016, &)
  raw = Egui::RawInput.new(KB_SCREEN, [] of Egui::Event, time)
  raw.keyboard_height = keyboard
  ctx.begin_frame(raw)
  yield ctx
  ctx.end_frame
end

describe Egui::Context do
  it "starts hidden (0.0)" do
    ctx = Egui::Context.new
    ctx.keyboard_height.should eq(0.0)
    ctx.keyboard_shown?.should be_false
  end

  it "adopts a backend-reported height over the manual setter" do
    ctx = Egui::Context.new
    ctx.keyboard_height = 40.0 # manual (mock/probe)
    kb_frame(ctx, 260.0) { |_| }
    ctx.keyboard_height.should eq(260.0)
    ctx.keyboard_shown?.should be_true
  end

  it "keeps the manual value when the platform reports nothing" do
    ctx = Egui::Context.new
    ctx.keyboard_height = 260.0
    kb_frame(ctx, nil) { |_| }
    ctx.keyboard_height.should eq(260.0)
  end

  it "reports 0 when the backend reports a hidden keyboard" do
    ctx = Egui::Context.new
    ctx.keyboard_height = 260.0
    kb_frame(ctx, 0.0) { |_| }
    ctx.keyboard_height.should eq(0.0)
    ctx.keyboard_shown?.should be_false
  end

  it "clamps a negative probe to 0" do
    ctx = Egui::Context.new
    kb_frame(ctx, -50.0) { |_| }
    ctx.keyboard_height.should eq(0.0)
  end
end

describe Egui::BottomSheet do
  it "anchors above the keyboard and returns to the bottom edge on hide" do
    ctx = Egui::Context.new
    sheet = Egui::BottomSheet.new(id: "kb")
    sheet.open

    # Settle the entry slide with no keyboard: bottom edge = screen.
    80.times do |i|
      kb_frame(ctx, 0.0, time: (i + 1) * 0.016) do
        sheet.show(ctx) { |b| b.label("sheet body") }
      end
    end
    sheet.sheet_rect.not_nil!.bottom.should be_close(600.0, 1.0)

    # Keyboard up: the anchor lifts by its height, same frame.
    3.times do |i|
      kb_frame(ctx, 200.0, time: 1.5 + (i + 1) * 0.016) do
        sheet.show(ctx) { |b| b.label("sheet body") }
      end
    end
    sheet.sheet_rect.not_nil!.bottom.should be_close(400.0, 1.0)

    # Keyboard down: back to the screen bottom edge.
    3.times do |i|
      kb_frame(ctx, 0.0, time: 2.0 + (i + 1) * 0.016) do
        sheet.show(ctx) { |b| b.label("sheet body") }
      end
    end
    sheet.sheet_rect.not_nil!.bottom.should be_close(600.0, 1.0)
  end

  it "sits flush on the keyboard top with a bottom safe-area cut (no double subtraction)" do
    ctx = Egui::Context.new
    sheet = Egui::BottomSheet.new(id: "kb2")
    sheet.open

    80.times do |i|
      raw = Egui::RawInput.new(KB_SCREEN, [] of Egui::Event, (i + 1) * 0.016)
      raw.safe_area = Egui::SafeArea.new(0.0, 0.0, 24.0, 0.0)
      raw.keyboard_height = 200.0
      ctx.begin_frame(raw)
      sheet.show(ctx) { |b| b.label("sheet body") }
      ctx.end_frame
    end
    # Видимый низ = 576 (600 − 24 nav-среза), но IME накрывает и nav-зону:
    # её перекрытие с видимой областью = 200 − 24 = 176. Шит сидит на
    # верхней кромке IME: 576 − 176 = 400 — там же, где и без среза.
    sheet.sheet_rect.not_nil!.bottom.should be_close(400.0, 1.0)
  end
end

describe Egui::ScrollArea do
  it "scrolls the focused input above the keyboard cut" do
    ctx = Egui::Context.new
    texts = Array.new(30) { "" }
    focus_low = false

    draw = ->(c : Egui::Context) do
      c.central_panel do |ui|
        ui.scroll_area do |list|
          texts.each_with_index do |_, i|
            r = list.text_edit_singleline(texts[i], hint: "Input #{i}") do |t|
              texts[i] = t
            end
            r.request_focus if focus_low && i == 25
          end
        end
      end
    end

    # Layout settles; then focus a field well below the fold (30 fields
    # ≈ 3x the 600pt viewport) with NO keyboard — the offset stays put.
    8.times { |i| kb_frame(ctx, 0.0, time: (i + 1) * 0.016, &draw) }
    focus_low = true
    4.times { |i| kb_frame(ctx, 0.0, time: 1.0 + (i + 1) * 0.016, &draw) }
    fr = ctx.memory.focused_rect?.not_nil!
    fr.max.y.should be > 600.0 # the focused field sits below the fold

    # Keyboard up (250pt): the scroll converges within a couple of
    # frames — the focused input must clear the 350pt visible cut.
    5.times { |i| kb_frame(ctx, 250.0, time: 2.0 + (i + 1) * 0.016, &draw) }
    fr = ctx.memory.focused_rect?.not_nil!
    fr.max.y.should be <= 350.5
    fr.min.y.should be >= 0.0
  end
end
