# Device emulation — the app's default window size / aspect / density,
# Chrome-DevTools style: a DeviceType (desktop/phone/tablet/tv/car base
# size), a concrete Device preset (iPhone/Pixel/iPad — size + DPR, like
# the DevTools device toolbar) and a forced DPR ("retina mode"). At
# startup the environment can force any of it (EGUI_DEVICE_TYPE,
# EGUI_DEVICE, EGUI_DPR, EGUI_RETINA, EGUI_ORIENTATION); after that the
# values live as in-memory application state — nothing is written to
# disk — and stay changeable at runtime: the runtime inspector's dock
# menu (the ⚙ button) edits them globally (Inspector#render_dock_menu).
# A phone/tablet mode additionally emulates a touch-first pointer
# (Display#touch_first?) — the coarse-pointer engine semantics flip
# like on the real device.
# A forced mode drives the window through SystemPorts::Window and the
# frame's pixels_per_point through the backend (see Sokol.dpi_scale);
# the footprint is fitted to the host screen — filled when the mode's
# orientation matches the screen's, clamped when it exceeds it
# (Display#fit_to_screen). The runtime inspector's open right column /
# bottom strip rides BESIDE the viewport in the footprint
# (Display#chrome_width / #chrome_height) — the window grows by the
# panel so the app area keeps the mode's true size instead of shrinking
# under the panel.

module Egui
  # Window orientation. nil (AUTO) follows the mode's natural one —
  # portrait for phones/tablets, landscape for desktop/tv.
  enum Orientation
    Portrait
    Landscape

    # EGUI_ORIENTATION value → enum; the axis synonyms are accepted too.
    def self.parse(raw : String) : Orientation?
      case raw.downcase
      when "portrait", "vertical"    then Portrait
      when "landscape", "horizontal" then Landscape
      end
    end
  end

  # Device class — each type maps to a base window size (in the type's
  # natural orientation) when no concrete device preset is picked.
  enum DeviceType
    Desktop
    Phone
    Tablet
    Tv
    Car

    def base_size : Vec2
      case self
      in .desktop? then Vec2.new(1280.0, 800.0)
      # Типовой Android CSS-канвас (360 pt, 9:19) — портрет «телефона»
      # без конкретного пресета.
      in .phone?   then Vec2.new(360.0, 760.0)
      in .tablet?  then Vec2.new(820.0, 1180.0)
      in .tv?      then Vec2.new(1920.0, 1080.0)
      # car head-unit: широкий ландшафтный дисплей 16:9-ish
      in .car?     then Vec2.new(1280.0, 720.0)
      end
    end

    # The orientation the base size is stored in.
    def natural_orientation : Orientation
      desktop? || tv? || car? ? Orientation::Landscape : Orientation::Portrait
    end

    def self.parse(raw : String) : DeviceType?
      case raw.downcase
      when "desktop"         then Desktop
      when "phone", "mobile" then Phone
      when "tablet", "ipad"  then Tablet
      when "tv"              then Tv
      when "car", "cartablet", "car-tablet" then Car
      end
    end
  end

  # A concrete device preset — the Chrome DevTools device toolbar list:
  # viewport in POINTS (portrait form, like DevTools) + the device's
  # DPR. A picked preset drives the logical size AND the density.
  struct Device
    getter name : String
    getter size : Vec2
    getter dpr : Float64
    getter type : DeviceType

    def initialize(@name : String, @size : Vec2, @dpr : Float64,
                   @type : DeviceType)
    end

    # EGUI_DEVICE value → preset. The name matches case-insensitively,
    # underscores and spaces read as dashes.
    def self.find(raw : String) : Device?
      key = raw.downcase.strip.tr("_ ", "--").squeeze("-")
      ALL.find(&.name.==(key))
    end

    # Phones (Chrome DevTools viewport list), tablets, then the
    # desktop/tv bases. Extend here — every entry is menu-selectable in
    # the inspector and forceable through EGUI_DEVICE.
    ALL = [
      Device.new("iphone-se", Vec2.new(375.0, 667.0), 2.0,
        DeviceType::Phone),
      Device.new("iphone-15", Vec2.new(393.0, 852.0), 3.0,
        DeviceType::Phone),
      Device.new("iphone-15-pro-max", Vec2.new(430.0, 932.0), 3.0,
        DeviceType::Phone),
      Device.new("pixel-7", Vec2.new(412.0, 915.0), 2.625,
        DeviceType::Phone),
      Device.new("galaxy-s23", Vec2.new(360.0, 780.0), 3.0,
        DeviceType::Phone),
      Device.new("ipad-mini", Vec2.new(768.0, 1024.0), 2.0,
        DeviceType::Tablet),
      Device.new("ipad-air", Vec2.new(820.0, 1180.0), 2.0,
        DeviceType::Tablet),
      Device.new("ipad-pro", Vec2.new(1024.0, 1366.0), 2.0,
        DeviceType::Tablet),
      Device.new("desktop", Vec2.new(1280.0, 800.0), 1.0,
        DeviceType::Desktop),
      Device.new("tv", Vec2.new(1920.0, 1080.0), 1.0, DeviceType::Tv),
      Device.new("car-tablet", Vec2.new(1280.0, 720.0), 1.0, DeviceType::Car),
    ]
  end

  module Display
    @@device_type : DeviceType = DeviceType::Desktop
    @@orientation : Orientation? = nil
    @@device : Device? = nil
    @@dpr : Float64? = nil
    @@forced : Bool = false
    @@window_applied : Bool = false
    # Extra logical width / height the window carries BESIDE the emulated
    # viewport — the runtime inspector's open right column (width) and
    # bottom strip (height). Without them the panel bites the app's area
    # and the "emulated" viewport shrinks by the panel's size; with them
    # the app keeps the mode's true size. Synced every frame by the
    # inspector (open + right dock → the panel's width, open + bottom
    # dock → the panel's height, anything else → 0).
    @@chrome_width : Float64 = 0.0
    @@chrome_height : Float64 = 0.0

    class_getter device_type : DeviceType
    class_getter device : Device?

    # The effective forced DPR: the explicit override (EGUI_DPR /
    # EGUI_RETINA / the inspector's DPR row), else the device preset's
    # DPR. nil = follow the host's own scale (not forced).
    def self.dpr : Float64?
      @@dpr || @@device.try(&.dpr)
    end

    # The effective orientation: the explicit override, or the active
    # mode's natural one.
    def self.orientation : Orientation
      @@orientation || (@@device ? @@device.not_nil!.type
        : @@device_type).natural_orientation
    end

    # Touch-first emulation: the effective device class is a phone or
    # a tablet. Chrome-DevTools device-mode semantics — picking such a
    # mode flips the engine's coarse-pointer behavior (`(pointer:
    # coarse)` / `(hover: none)` media rules, the 44pt hit-target
    # floor, hover-less tooltips) exactly as a real touch would, and
    # switching back to desktop/tv restores the fine pointer. TV
    # (d-pad) and car (varies) stay fine — no host touch to emulate.
    def self.touch_first? : Bool
      t = @@device ? @@device.not_nil!.type : @@device_type
      t.phone? || t.tablet?
    end

    # The raw override — nil means AUTO (follow the mode). The
    # inspector's «Auto» item reads this.
    class_getter orientation_override : Orientation?

    # Back to the fresh-process state. Specs only: the suite runs its
    # examples in random order inside ONE process and the mode is a
    # process-wide singleton — a spec that forces a mode must restore
    # it on exit, or every later Context inherits it (the coarse-pointer
    # emulation, #touch_first?). Production code never calls this.
    def self.reset : Nil
      @@device_type = DeviceType::Desktop
      @@device = nil
      @@orientation = nil
      @@dpr = nil
      @@forced = false
      @@window_applied = false
      @@chrome_width = 0.0
      @@chrome_height = 0.0
    end

    # True when the mode was forced through the environment (or changed
    # at runtime) — a forced mode drives the window and the DPR.
    def self.forced? : Bool
      @@forced
    end

    # The extra logical width / height carried beside the emulated
    # viewport (the inspector's right column / bottom strip). A real
    # change re-fits a FORCED window's footprint; an unforced mode does
    # not own its window, so it stays untouched (the inspector grows
    # that window itself — Inspector#fit_free_window).
    class_getter chrome_width : Float64
    class_getter chrome_height : Float64

    def self.chrome_width=(width : Float64) : Float64
      changed = width != @@chrome_width
      @@chrome_width = width
      changed_resize(changed) if @@forced
      width
    end

    def self.chrome_height=(height : Float64) : Float64
      changed = height != @@chrome_height
      @@chrome_height = height
      changed_resize(changed) if @@forced
      height
    end

    # Startup: read EGUI_DEVICE / EGUI_DEVICE_TYPE / EGUI_DPR /
    # EGUI_RETINA / EGUI_ORIENTATION once (called from the GUI backend's
    # run). An unknown value warns and keeps the default; a known one
    # marks the mode FORCED. A concrete EGUI_DEVICE wins over
    # EGUI_DEVICE_TYPE (the preset implies its type).
    def self.load_env : Nil
      if (raw = ENV["EGUI_DEVICE"]?)
        if (d = Device.find(raw))
          @@device = d
          @@device_type = d.type
          @@forced = true
        else
          STDERR.puts "[egui] EGUI_DEVICE: unknown value #{raw.inspect} " \
                      "(known: #{Device::ALL.map(&.name).join(", ")})"
        end
      end
      unless @@device
        if (raw = ENV["EGUI_DEVICE_TYPE"]?)
          if (t = DeviceType.parse(raw))
            @@device_type = t
            @@forced = true
          else
            STDERR.puts "[egui] EGUI_DEVICE_TYPE: unknown value " \
                        "#{raw.inspect} (known: desktop, phone, tablet, tv, car)"
          end
        end
      end
      if (raw = ENV["EGUI_DPR"]?)
        if (v = raw.to_f64?) && v > 0.0
          @@dpr = v
          @@forced = true
        else
          STDERR.puts "[egui] EGUI_DPR: not a positive number " \
                      "#{raw.inspect}"
        end
      end
      if (raw = ENV["EGUI_RETINA"]?) && raw != "0"
        @@dpr = 2.0
        @@forced = true
      end
      if (raw = ENV["EGUI_ORIENTATION"]?)
        if (o = Orientation.parse(raw))
          @@orientation = o
          @@forced = true
        else
          STDERR.puts "[egui] EGUI_ORIENTATION: unknown value " \
                      "#{raw.inspect} (known: portrait, landscape)"
        end
      end
    end

    # Startup default from the app side (Egui.run's device_type: /
    # device: params): the same state the EGUI_DEVICE_TYPE /
    # EGUI_DEVICE env vars produce — minus the window resize, there is
    # no live window yet (the frame path snaps the exact pixel
    # footprint later, #apply_window_size). The env vars win: run()
    # only calls this while NOT forced.
    def self.set_default(device_type : DeviceType? = nil,
                         device : Device? = nil) : Nil
      if d = device
        @@device = d
        @@device_type = d.type
      elsif t = device_type
        @@device = nil
        @@device_type = t
      else
        return
      end
      @@forced = true
      @@window_applied = false
    end

    # The active mode's LOGICAL viewport in points (orientation
    # applied): the device preset's size, or the type's base size.
    def self.size : Vec2
      mode_type = @@device ? @@device.not_nil!.type : @@device_type
      base = @@device ? @@device.not_nil!.size : mode_type.base_size
      # Base sizes are stored in the type's NATURAL orientation —
      # a pick that differs from it swaps (phone/tablet bases are
      # portrait, desktop/tv landscape).
      orientation != mode_type.natural_orientation ?
        Vec2.new(base.y, base.x) : base
    end

    # The window footprint in the host's window units (points on
    # macOS, pixels on X11/Win32) for a host whose scale is
    # `host_scale`: logical (viewport + chrome) × DPR ÷ host. An
    # UNSET DPR follows the host scale — the frame's pixels-per-point
    # falls back to it too (see the backend), so the footprint lands at
    # exactly the mode's logical size. A forced DPR grows/shrinks the
    # footprint: the framebuffer (units × host) then carries logical ×
    # DPR pixels and the ppp-forced frame resolves the logical size back
    # out — on any host, retina or not.
    def self.pixel_size(host_scale : Float64) : {Int32, Int32}
      s = host_scale > 0.0 ? host_scale : 1.0
      d = dpr || s
      v = size
      {(v.x * d / s + chrome_width * d / s).round.to_i,
       (v.y * d / s + chrome_height * d / s).round.to_i}
    end

    # The backend's startup size: the mode's logical viewport when
    # forced, the app's own run(width:, height:) otherwise. Exact on 1x
    # hosts; a retina host corrects the pixel footprint on the first
    # frame (#apply_window_size).
    def self.apply(width : Int32, height : Int32) : {Int32, Int32}
      return {width, height} unless @@forced
      v = size
      {(v.x + chrome_width).round.to_i, (v.y + chrome_height).round.to_i}
    end

    # One-shot, called from the frame path on a forced mode: snap the
    # window to the mode's pixel footprint now that the HOST scale
    # (sapp_dpi_scale) is known — the startup size could only guess it.
    # Once. Later frames don't touch the window — the user resizes
    # freely after that; a runtime mode change re-sizes explicitly.
    def self.apply_window_size : Nil
      return if @@window_applied
      @@window_applied = true
      resize_live
    end

    # --- runtime changes (the inspector's dock menu, App#device= …) --

    def self.device_type=(type : DeviceType) : DeviceType
      changed = type != @@device_type || !@@device.nil?
      @@device_type = type
      @@device = nil # the type pick clears the concrete preset
      @@forced = true
      changed_resize(changed)
      type
    end

    def self.device=(device : Device?) : Device?
      changed = device != @@device
      @@device = device
      @@device_type = device.type if device
      @@forced = true
      changed_resize(changed)
      device
    end

    # The explicit DPR override — nil = AUTO (device preset's DPR, else
    # the host's own scale).
    def self.dpr=(dpr : Float64?) : Float64?
      changed = dpr != @@dpr
      @@dpr = dpr
      @@forced = true if dpr
      changed_resize(changed)
      dpr
    end

    def self.orientation=(orientation : Orientation?) : Orientation?
      changed = orientation != @@orientation
      @@orientation = orientation
      @@forced = true if orientation
      changed_resize(changed)
      orientation
    end

    # Re-size on a real change and mark the one-shot done — the frame
    # path must not re-fight an explicit runtime resize.
    private def self.changed_resize(changed : Bool) : Nil
      return unless changed
      @@window_applied = true
      resize_live
    end

    private def self.resize_live : Nil
      w, h = pixel_size(SystemPorts::Screen.dpi_scale)
      w, h = fit_to_screen(w, h)
      SystemPorts::Window.set_size(w, h)
      # The platform resize keeps the window's top-left corner — a
      # mode change that grew/shrunk the footprint must re-align, so
      # the emulated window sits centered on the screen.
      SystemPorts::Window.center
    end

    # Fit the emulated footprint to the host screen — same units as
    # the window (points on macOS, pixels on X11/Win32, matching
    # SystemPorts::Screen.size):
    #
    # * the mode's orientation MATCHES the screen's (landscape mode on
    #   a landscape desktop, portrait on a portrait device) → fill the
    #   whole screen — the window "maximizes" by size, no window-state
    #   dance (a later mismatched pick just sizes it back);
    # * orientation MISMATCHES (a portrait phone on a landscape
    #   desktop) → the emulated footprint, proportionally clamped down
    #   (aspect kept) when it exceeds the screen; never scaled up —
    #   the true logical size is the point of the emulation.
    #
    # Headless (no screen port): unchanged.
    private def self.fit_to_screen(w : Int32, h : Int32) : {Int32, Int32}
      scr = SystemPorts::Screen.size
      return {w, h} unless scr && scr.x > 0.0 && scr.y > 0.0
      return {w, h} unless w > 0 && h > 0
      landscape_mode = orientation.landscape?
      screen_landscape = scr.x > scr.y
      if landscape_mode == screen_landscape
        return {scr.x.round.to_i, scr.y.round.to_i}
      end
      scale = {1.0, scr.x / w.to_f64, scr.y / h.to_f64}.min
      {(w.to_f64 * scale).round.to_i, (h.to_f64 * scale).round.to_i}
    end
  end
end
