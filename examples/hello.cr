# egui-cr slice 1: Hello World — button + label + label change.
#
# The Rust egui equivalent:
#
#   egui::CentralPanel::default().show(ctx, |ui| {
#       ui.label("Hello World!");
#       if ui.button("Click me").clicked() {
#           count += 1;
#       }
#       ui.label(format!("count: {}", count));
#   });

require "../src/egui/driver_selector"

class HelloApp < Egui::App
  @count = 0
  @opened : String? = nil
  @opened_many = [] of String

  # Живые числа без мусора (m2-gc >M2-T4a, Egui::LiveText): строка
  # перевычисляется 4 раза в секунду, между обновлениями лейбл бьёт в
  # paint/layout-кэш — стационарный кадр без аллокаций. Раньше каждый
  # кадр рождал новые строки + galley (промах layout-кэша).
  @fps_text : Egui::LiveText
  @gc_text : Egui::LiveText

  # GC telemetry: allocation delta per frame + collection counter
  # (GC.stats has no collection count, so detect a GC run by the
  # bytes_since_gc counter resetting between frames).
  @gc_prev = GC.stats
  @gc_collections = 0

  def initialize
    super
    @fps_text = Egui::LiveText.new(0.25) do |ctx|
      "FPS: #{"%.1f" % ctx.fps}  (frame #{(ctx.input.dt * 1000).round(1)} ms)"
    end
    @gc_text = Egui::LiveText.new(0.25) do |ctx|
      st = GC.stats
      alloc = st.total_bytes - @gc_prev.total_bytes
      @gc_collections += 1 if st.bytes_since_gc < @gc_prev.bytes_since_gc
      @gc_prev = st
      if Egui::Driver::Sokol.paused?
        "GC: telemetry paused"
      else
        "GC: #{@gc_collections} collections, #{"%.1f" % (alloc / 1024.0)} KiB/frame, " \
          "heap #{"%.1f" % (st.heap_size / 1024.0 / 1024.0)} MiB (#{"%.0f" % (st.free_bytes / 1024.0)} KiB free)"
      end
    end
  end

  def update(ctx : Egui::Context) : Nil
    # The routed app: hello world IS the root page (root/root) — the
    # default address every routed app starts at.
    ctx.routes do |r|
      r.page "root/root" do
        # Movable window: drag the title bar (window position is system
        # state — Areas), the body content sits below it.
        ctx.window("Hello egui-cr", Egui::Pos2.new(40.0, 40.0), width: 360.0) do |ui|
          ui.heading("Hello World!")

          # System ports demo: native dialogs + cross-platform exit. The
          # dialog call never blocks the frame — the picker runs in its own
          # fiber (AsyncDialogs) and the path arrives in the callback on a
          # later frame; meanwhile the UI keeps rendering ("opening…" row).
          if ui.button("Open file…").clicked?
            @opened = nil
            Egui::SystemPorts::OpenFileDialog.show(
              filters: ["*.png", "*.jpg"]) { |path| @opened = path }
          end
          if ui.button("Open files…").clicked?
            @opened_many.clear
            Egui::SystemPorts::OpenFileDialog.show_multiple(
              filters: ["*.png", "*.jpg"]) { |paths| @opened_many = paths || [] of String }
          end
          if Egui::SystemPorts::AsyncDialogs.pending?
            ui.label("opening…")
          else
            ui.label("opened: #{@opened || "—"}")
            unless @opened_many.empty?
              ui.label("opened many: #{@opened_many.size} — #{@opened_many.first}")
            end
          end

          if ui.button("Quit").clicked?
            Egui::SystemPorts::Quit.quit!
          end

          # CollapsingHeader: open/closed flag is system state (IdTypeMap),
          # not app state — try collapsing and watch it survive.
          Egui::CollapsingHeader.new("Demo", default_open: true).show(ui) do |body|
            if body.button("Click me").clicked?
              @count += 1
            end
            body.label("Clicked #{@count} times")
          end
        end

        # FPS + GC telemetry panel pinned to the bottom of the screen.
        # LiveText обновляет строки 4 Гц; между обновлениями кадр
        # без аллокаций (repaint будит LiveText сам, по расписанию —
        # прежний request_repaint на каждый кадр держал полный рендер
        # непрерывно).
        ctx.bottom_panel("fps") do |ui|
          ui.label(@fps_text.text(ctx))
          ui.label(@gc_text.text(ctx))
        end
      end
    end
  end
end

Egui.run(HelloApp.new, title: "egui-cr — hello",
  inspector: :hidden)
