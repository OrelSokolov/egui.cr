# Orientation demo — screen rotation end to end in one view: a huge
# "VERTICAL"/"HORIZONTAL" that flips the moment the device (or the desktop
# window) crosses the aspect, plus a live log of the RotationChanged events
# drained from SystemPorts::Events. The relayout itself needs no code from
# the app: the OS resizes the surface (RESIZED), the next frame lays out
# against the new screen_rect — this demo only READS the new state and
# paints it.
#
# Desktop:   rake orientation_demo   — resize the window across square and
#                                     watch the word + the row/stack flip.
# iOS:       rake run:ios:orientation_demo, then rotate the simulator in
#            Device Hub (Xcode 27 replaced Simulator.app with it —
#            open /Applications/Xcode.app/Contents/Applications/DeviceHub.app
#            for the GUI window with the booted device).
# Android:   rake run:android:orientation_demo, then rotate the emulator
#            (Ctrl+← / Ctrl+→ or the rotate button); on a device — enable
#            auto-rotate and turn the phone.

require "../src/egui/driver_selector"

class OrientationDemoApp < Egui::App
  @rotations = 0
  @log = [] of String # newest first, capped below
  @started = Time.instant

  def update(ctx : Egui::Context) : Nil
    # Frame-boundary drain: every RotationChanged (the OS orientation
    # report — device rotation on phones, the aspect crossing on desktop)
    # arrives here exactly once. Reading it is optional for the layout
    # (the resize already re-laid everything out) — the log proves the
    # event port fires.
    Egui::SystemPorts::Events.take.each do |event|
      case event
      when Egui::SystemPorts::Events::RotationChanged
        @rotations += 1
        push_log("RotationChanged → #{event.orientation.to_s.downcase}")
      end
    end

    rect = ctx.input.screen_rect
    # The live orientation: the OS report on mobile (recorded by the
    # bridge), the window aspect on desktop — nil only before the first
    # report, so fall back to the aspect like the sokol driver does.
    orientation = Egui::SystemPorts::Screen.orientation ||
      (rect.width >= rect.height ? Egui::Orientation::Landscape
                                  : Egui::Orientation::Portrait)
    portrait = orientation.portrait?

    ctx.top_panel("hud") do |ui|
      ui.label("viewport #{"%.0f" % rect.width}×#{"%.0f" % rect.height} — " \
               "#{portrait ? "portrait" : "landscape"}" \
               "#{" (OS report)" unless Egui::SystemPorts::Screen.orientation.nil?},  " \
               "rotations seen: #{@rotations}")
    end

    ctx.central_panel do |ui|
      # The screen-centering trick from fullscreen_demo: a flex container
      # pinned to all four edges has BOTH axes definite, so
      # justify/align :center place the column dead-center.
      ui.flex(position: :fixed, top: 0, right: 0, bottom: 0, left: 0,
        margin: Egui::Vec2.zero, gap: 28.0,
        direction: :column, justify: :center, align: :center) do |f|
        f.child do |ui|
          # The headline: huge type sized off the SHORT viewport side,
          # then FIT-TO-WIDTH: the galley is measured and the size is
          # scaled down when the word runs wider than the viewport
          # (glyph advances beat the /5.5 heuristic on narrow screens).
          # Color follows the orientation.
          word = portrait ? "VERTICAL" : "HORIZONTAL"
          min_side = {rect.width, rect.height}.min
          size = (min_side / 5.5).clamp(36.0, 140.0)
          measured = ctx.fonts_for(ctx.style.font_family)
            .measure(word, size)
          avail = rect.width - 32.0 # panel margins + side slack
          size *= avail / measured.x if measured.x > avail
          color = portrait ? Egui::Color32.rgb(64, 120, 255)
                           : Egui::Color32.rgb(235, 130, 32)
          ui.rich(Egui::RichText.new(word)
            .size(size).color(color))
        end

        f.child do |ui|
          # The relayout probe: same three chips, stacked in portrait and
          # spread in a row in landscape — the frame rebuilds the whole
          # subtree from the new screen_rect, so the flip is instant.
          ui.flex(gap: 12.0, margin: Egui::Vec2.zero,
            direction: portrait ? :column : :row, align: :center) do |f2|
            f2.child do |ui|
              ui.label("w: #{"%.0f" % rect.width}")
            end
            f2.child do |ui|
              ui.label("h: #{"%.0f" % rect.height}")
            end
            f2.child do |ui|
              ui.label("aspect: #{"%.2f" % (rect.width / rect.height)}")
            end
          end
        end

        f.child do |ui|
          if @log.empty?
            ui.label("waiting for a RotationChanged event — rotate the device")
          else
            @log.each do |line|
              ui.label(line)
            end
          end
        end
      end
    end
  end

  private def push_log(line : String) : Nil
    @log.unshift("#{"%.1f" % (Time.instant - @started).total_seconds}s  #{line}")
    @log.pop if @log.size > 3
  end
end

Egui.run(OrientationDemoApp.new,
  title: "egui-cr — orientation", inspector: :hidden)
