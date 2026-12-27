# Port of egui_upstream/crates/egui/src/context.rs.
#
# The Context owns the system state (Memory: data/areas/focus/
# animations/popups), the frame's input and painter, and drives the
# immediate-mode loop:
#
#   ctx.begin_frame(raw)   # derive InputState, rotate Memory geometry
#   app.update(ctx)        # widgets run top-to-bottom, push commands
#   ctx.end_frame          # → paint list for the backend (layer order)
#
# Containers: #window is the Area+Frame+Collapsed composite from
# upstream — movable via its title bar (drag through Areas state),
# stacked in the Middle layer; #popup rides the Foreground layer and
# closes on outside click; #bottom_panel pins to the screen bottom.

module Egui
  # Safe-area insets in points (CSS `env(safe-area-inset-*)` analog —
  # notch, status bar, home indicator). Backends set them from the OS
  # (`Context#safe_area=`); `Context#begin_frame` feeds them into
  # VisibleScreen — the app-facing transform of the raw screen — whose
  # #rect is the root region every panel lays out against, and `env()`
  # style lengths resolve to the same numbers.
  struct SafeArea
    getter top : Float64
    getter right : Float64
    getter bottom : Float64
    getter left : Float64

    def initialize(@top = 0.0, @right = 0.0, @bottom = 0.0, @left = 0.0)
    end

    def self.zero : SafeArea
      new(0.0, 0.0, 0.0, 0.0)
    end

    def zero? : Bool
      top <= 0.0 && right <= 0.0 && bottom <= 0.0 && left <= 0.0
    end

    def to_s(io : IO) : Nil
      io << "(" << top << ", " << right << ", " << bottom << ", " << left << ")"
    end
  end

  # A widget was created with an explicit id (`Button.new("OK", id:
  # "save")`) that another widget already claimed this frame — explicit
  # ids are the developer's addressing tool and must be unique.
  class DuplicateWidgetIdError < Exception
  end

  class Context
    getter memory : Memory
    # Document-wide text selection state (see TextSelection): driven
    # once per frame in #begin_frame, queried by the text widgets.
    getter text_selection : TextSelection = TextSelection.new
    getter input : InputState
    getter painter : Painter
    # Per-frame bump allocator, reset in #end_frame (frame_arena.cr —
    # FPS_OPTIMIZATION.md §3; stage-1 Memory slots build on it).
    getter frame_arena : FrameArena
    # Per-class widget pools (m2-gc): Reference-виджеты кадра, выдаваемые
    # через Ui-конвертирующие пути (Ui#label), после отрисовки
    # возвращаются в ObjectPool — new-на-кадр уходит из стационара.
    # Ключ — имя класса: Class запрещён как generic-аргумент в Crystal.
    getter widget_pools : Hash(String, PoolBase)
    # Retained paint cache (paint_cache.cr — FPS_OPTIMIZATION.md §1,
    # stage 2): memoized widget paint output replayed by Ui#add.
    getter paint_cache : PaintCache
    # Subtree capture (Ui#cached_subtree): while set, every real
    # interaction registration is appended here — the captured
    # subtree's Entry re-registers them translated on a hit.
    @interact_log : Array(PaintCache::Interact)? = nil
    # Box-hover-sense capture twin (see #swap_box_sense_log).
    @box_sense_log : Array(PaintCache::BoxSense)? = nil
    # Per-frame paint-cache telemetry (see #end_frame): widgets whose
    # keys changed (rebuilt) vs replayed from the cache.
    @frame_rebuilt = 0
    @frame_replayed = 0
    @last_real_misses = 0
    @last_paint_hits = 0
    # The app-global hotkey → action bindings (see `hotkeys.cr`).
    # Actions fired this frame (key press or `#fire_action`) live for
    # exactly one frame and are claimed with `#consume_action`.
    getter hotkeys : HotkeyMap
    # The active global theme. Widgets read its #style every frame, so
    # assigning a new theme (`ctx.theme = Theme.light`) restyles the
    # entire UI on the very next frame — an instant swap.
    getter theme : Theme
    property fonts : Fonts

    def fonts=(fonts : Fonts)
      # Renderer selection (EGUI_NOFONTS=1): the NOOP stack overrides
      # whatever the app/backend installs — the global
      # "measure, never render" mode (see NoopFonts).
      @fonts = NoopFonts.selected? ? NoopFonts.instance : fonts
      # The primary family name derives from the stack's source file —
      # a swapped stack (backend init, theme swap) re-derives it.
      @primary_family_name_set = false
      @primary_family_name = nil
      @fonts
    end

    # The monospace font stack (terminal grids, code) — nil means "same
    # as #fonts". The backend installs a second stack via
    # `Sokol.select_fonts(font, mono:)`; widgets that need mono METRICS
    # read #mono_font, never this nullable property.
    property mono_fonts : Fonts? = nil

    # The app's WINDOW title — what the driver got from
    # `Egui.run(app, title: …)`. The router reads it to build the
    # interactive title "App - Page" (see Router#sync_window_title);
    # nil in headless runs that never went through a driver, and then
    # the router leaves the platform title alone.
    property app_title : String? = nil

    # The BACK-exit hint (Android only): the system-toast text the
    # driver shows on the FIRST BACK at the bottom of the route stack —
    # the double-press-to-exit idiom (a second BACK within ~2s quits;
    # see Sokol's BACK_EXIT_WINDOW). Apps localize it; nil opts out
    # into the instant single-press quit.
    property android_back_exit_hint : String? =
      "Press back again to exit"

    # REAL variant faces of the primary stack — what bold/italic text
    # measures and draws through (`Sokol.select_fonts(bold:/italic:/`
    # `bold_italic:)`). Nil = the variant isn't installed: the text
    # serves through the base #fonts' own glyphs, never an emulated one.
    property bold_fonts : Fonts? = nil
    property italic_fonts : Fonts? = nil
    property bold_italic_fonts : Fonts? = nil

    # The active #with_fonts override (nil = none): resolvers serve it
    # from EVERY slot before the EGUI_NOFONTS selection, so must-have
    # text (the EGUI_BENCH HUD) keeps drawing under a NOOP frame.
    @fonts_override : Fonts? = nil

    # Serve `fonts` from every slot (primary, mono, family, bold/italic
    # variant) inside the block. The EGUI_NOFONTS renderer selection
    # and the backend-installed stacks both step aside: a bench HUD
    # that cannot render its own numbers is useless. The caller owns
    # the stack (FrameBench builds a private Noto one); nesting keeps
    # the innermost.
    def with_fonts(fonts : Fonts, &)
      saved_fonts, saved_override = @fonts, @fonts_override
      @fonts, @fonts_override = fonts, fonts
      begin
        yield
      ensure
        @fonts, @fonts_override = saved_fonts, saved_override
      end
    end

    # The font stack mono text measures/draws through: #mono_fonts when
    # the backend installed one, #fonts otherwise.
    def mono_font : Fonts
      return @fonts_override.not_nil! if @fonts_override
      # Renderer selection (EGUI_NOFONTS=1): no slot leaks a real
      # stack — mono included (see NoopFonts).
      return NoopFonts.instance if NoopFonts.selected?
      @mono_fonts || @fonts
    end

    # Named font families (upstream `FontDefinitions::families`): a
    # family name → font stack registry, so a GROUP of widgets can swap
    # fonts through the style cascade (`font_family` key). The backend
    # registers stacks via `Sokol.register_font`; two names are
    # reserved for the built-in slots — "system" → the primary #fonts
    # (whatever the backend loaded: the system face, a preselected
    # stack…), "monospace" → #mono_font.
    property font_families : Hash(String, Fonts) = {} of String => Fonts

    def register_font_family(name : String, fonts : Fonts) : Nil
      # Renderer selection: the NOOP stack wins over a registered
      # family too (EGUI_NOFONTS=1, see Context#fonts=).
      fonts = NoopFonts.instance if NoopFonts.selected?
      @font_families[name] = fonts
      @mono_fonts = fonts if name == "monospace"
      @fonts = fonts if name == "system"
    end

    # Font families whose stack is NOT loaded yet: family name → font
    # file paths (the system scan's output). Materialized into
    # #font_families by #fonts_for on FIRST USE through #font_loader —
    # startup pays for names only; the parse happens for the families
    # actually picked. The reserved names are not deferrable (they are
    # the built-in slots).
    property deferred_font_paths : Hash(String, Array(String)) = {} of String => Array(String)

    # The stack builder for #deferred_font_paths — the backend's
    # from_system chain, installed at on_init. Nil headless: a
    # deferred family degrades to the primary stack there.
    property font_loader : Proc(Array(String), Fonts?)?

    def register_deferred_font(name : String, paths : Array(String)) : Nil
      return if name == "system" || name == "monospace"
      @deferred_font_paths[name] = paths
    end

    # Draw-side twin of #register_deferred_font, installed by the
    # backend at on_init: a deferred family must be resolvable when a
    # TextCmd NAMES it, and the measure side (#fonts_for) alone
    # doesn't register anything the backend knows. Cut stacks created
    # lazily by #fonts_for_weight go through here too.
    property font_register : Proc(String, Array(String), Nil)? = nil

    # Register (once) the deferred stack for one font FILE and return
    # its family name — the "wght:<path>" cut stacks of the weight
    # axis measure through #fonts_for(name) and draw through the
    # backend's registry.
    def cut_stack(path : String) : String
      name = FontCuts.stack_name(path)
      unless @deferred_font_paths.has_key?(name) ||
             @font_families.has_key?(name)
        register_deferred_font(name, [path])
        @font_register.try &.call(name, [path])
      end
      name
    end

    # The REAL family name of the primary stack (read from its source
    # file's name table) — what the weight axis resolves a nil family
    # against. Nil headless / for synthetic stacks: no cuts then.
    def primary_family_name : String?
      return @primary_family_name if @primary_family_name_set
      @primary_family_name_set = true
      @primary_family_name = @fonts.source_path.try { |p|
        SystemPorts::Fonts.family_name(p)
      } || @fonts.source_path.try { |p|
        FontCuts.normalize_family(File.basename(p, ".ttf"))
      }
    end

    @primary_family_name : String?
    @primary_family_name_set = false

    # The weight axis a family REALLY has on this system — the
    # distinct roman cuts of its installed files (Thin 100 … Black
    # 900), empty for unknown families and the mono slot. This is
    # what the inspector's smart weight selector offers.
    def font_weight_axis(family : String?) : Array(Int32)
      fam = case family
            when nil, "system" then primary_family_name
            when "monospace"   then return [] of Int32
            else family
            end
      FontCuts.axis(fam)
    end

    # Resolve (family, weight, bold) to what a widget lays out and
    # draws its base text through — a REAL cut face when the family
    # has one for the target weight, else the family's own stack with
    # a bold flag (the primary's variant faces pick that up; a family
    # without variants degrades to its regular face, no emulation).
    # Returns {fonts, family-for-commands, bold-flag}.
    #
    # The target: the cascade weight when one is set (the inspector /
    # class-rule value beats a .bold RichText), else the CSS bold
    # slot 700 for bold markup, else 400. A target that lands on the
    # family's own regular file never substitutes — the curated
    # primary stack keeps serving unstyled text.
    def fonts_for_weight(family : String?, weight : Float64?,
                         bold : Bool) : {Fonts, String?, Bool}
      target = if weight
                 weight.round.to_i.clamp(100, 900)
               elsif bold
                 700
               else
                 400
               end
      fam = case family
            when nil, "system" then primary_family_name
            when "monospace"   then return {fonts_for(family), family, target >= 600}
            else family
            end
      if fam && (cut = FontCuts.closest(fam, target)) &&
         (base = FontCuts.closest(fam, 400)) && cut.path != base.path
        name = cut_stack(cut.path)
        return {fonts_for(name), name, false}
      end
      {fonts_for(family), family, target >= 600}
    end

    # The stack a `family`-tagged text measures/draws through: nil or
    # an unknown name → the primary #fonts (a typo degrades to the
    # default, CSS vibes), "system" → the primary, "monospace" →
    # #mono_font. A deferred family materializes HERE — the first
    # resolution parses the files, swaps the placeholder out of
    # #deferred_font_paths and never pays again.
    #
    # `bold`/`italic` shift the PRIMARY resolution to a real variant
    # face when one is installed (#bold_fonts & co — the measure-side
    # twin of the backend's #fonts_for_cmd); a missing variant degrades
    # to the nearest real face (bold+italic → bold → base), headless
    # Contexts included: #fonts serves everything there.
    def fonts_for(family : String?, bold : Bool = false,
                  italic : Bool = false) : Fonts
      return @fonts_override.not_nil! if @fonts_override
      # Renderer selection (EGUI_NOFONTS=1): every resolution —
      # family, mono, bold/italic variant — serves the NOOP stack, so
      # nothing measures or rasterizes through a real face.
      return NoopFonts.instance if NoopFonts.selected?
      base = fonts_for_family(family)
      return base unless base.same?(@fonts)
      if bold && italic
        @bold_italic_fonts || @bold_fonts || @italic_fonts || base
      elsif bold
        @bold_fonts || base
      elsif italic
        @italic_fonts || base
      else
        base
      end
    end

    private def fonts_for_family(family : String?) : Fonts
      return @fonts unless family
      case family
      when "monospace" then mono_font
      when "system"    then @fonts
      else
        if (fonts = @font_families[family]?)
          fonts
        elsif (paths = @deferred_font_paths[family]?)
          real = @font_loader.try &.call(paths)
          @deferred_font_paths.delete(family)
          if real
            @font_families[family] = real
          else
            @fonts # an unloadable family degrades to the primary
          end
        else
          # CSS font-family STACK (the HTML compat layer): a value may
          # name several families — quoted or bare, comma separated —
          # with the first resolvable name winning (CSS fallback
          # semantics). Unknown single names keep the old behavior:
          # the primary (a typo degrades, CSS vibes).
          css_family_stack(family)
        end
      end
    end

    # CSS generic/alias family names → the engine's two slots,
    # downcased (the stacks spell them variously: "-apple-system",
    # "SF Pro Text", "Segoe UI", "ui-monospace"…). On every platform
    # the primary stack IS the platform sans (SFNS on macOS, Segoe on
    # Windows, Roboto/Noto elsewhere), so the sans aliases land on it;
    # the mono aliases on the mono slot. An INSTALLED exact (or
    # case-insensitive) match wins over the alias — see
    # #css_family_stack; the alias is the last-resort fallback
    # ("fallback наше все").
    FONT_FAMILY_ALIASES = {
      "-apple-system" => :primary, "system-ui" => :primary,
      "ui-sans-serif" => :primary, "sans-serif" => :primary,
      "sans" => :primary, "segoe ui" => :primary, "sf pro" => :primary,
      "sf pro text" => :primary, "sf pro display" => :primary,
      "sf pro icons" => :primary, "roboto" => :primary,
      "helvetica" => :primary, "helvetica neue" => :primary,
      "arial" => :primary, "inter" => :primary, "noto sans" => :primary,
      "liberation sans" => :primary, "dejavu sans" => :primary,
      "tahoma" => :primary, "verdana" => :primary, "ubuntu" => :primary,
      "ui-serif" => :primary, "serif" => :primary,
      "times new roman" => :primary, "georgia" => :primary,
      "cursive" => :primary, "fantasy" => :primary,
      "system" => :primary, "ui-system" => :primary,
      "ui-monospace" => :mono, "monospace" => :mono, "mono" => :mono,
      "sf mono" => :mono, "menlo" => :mono, "consolas" => :mono,
      "courier" => :mono, "courier new" => :mono,
      "liberation mono" => :mono, "dejavu sans mono" => :mono,
      "noto sans mono" => :mono,
    } of String => Symbol

    # Resolve a CSS font-family list ("-apple-system, \"SF Pro
    # Text\", Roboto, sans-serif"): per name, an exact registered
    # stack, a case-insensitive registered/deferred match, then the
    # alias table. First hit wins; nothing resolves → the primary (the
    # CSS last-resort). A materializing deferred name caches into
    # #font_families exactly like the exact path does.
    private def css_family_stack(stack : String) : Fonts
      stack.split(',') do |raw|
        name = raw.strip
        if (name.starts_with?('"') && name.ends_with?('"')) ||
           (name.starts_with?('\'') && name.ends_with?('\''))
          name = name[1...-1].strip
        end
        next if name.empty?
        return mono_font if name == "monospace"
        return @fonts if name == "system"
        if (fonts = @font_families[name]?)
          return fonts
        elsif (paths = @deferred_font_paths[name]?)
          real = @font_loader.try &.call(paths)
          @deferred_font_paths.delete(name)
          if real
            @font_families[name] = real
            return real
          end
        else
          # Case-insensitive pass: CSS family matching is
          # case-insensitive, and HTML stacks spell installed names
          # in any case.
          dn = name.downcase
          if (hit = @font_families.find { |k, _| k.downcase == dn })
            return hit[1]
          elsif (dpaths = @deferred_font_paths.find { |k, _| k.downcase == dn })
            return fonts_for_family(dpaths[0]) # exact-path materialization
          elsif (slot = FONT_FAMILY_ALIASES[dn]?)
            return slot == :mono ? mono_font : @fonts
          end
        end
      end
      @fonts
    end

    # The catalog of family names a `font_family` style key can be set
    # to: every registered named stack, every deferred (not yet
    # materialized) family, plus the reserved "system" (the primary —
    # always resolvable, whatever the backend loaded) and "monospace"
    # (resolvable even when no mono stack is installed — it degrades
    # to the primary). Sorted; what a font picker offers. "unset the
    # key" is how a picker returns to the theme slot
    # (`Style#font_family`, nil by default → the primary).
    def font_family_catalog : Array(String)
      (@font_families.keys + @deferred_font_paths.keys +
        ["system", "monospace"]).uniq.sort
    end
    property textures : TextureRegistry
    # Custom GPU fragment shaders (backend-owned — see shaders.cr).
    property shaders : ShaderRegistry
    # Image-by-URL cache (Context#load_image_url) — one entry per URL,
    # holding the fetch/decode/upload state. Like @texture_cache it
    # lives for the Context's lifetime; a failed URL stays failed
    # (retry = restart the app or a new Context).
    getter url_images : Hash(String, Http::UrlImage)
    # Framebuffer pixels per UI point (retina: 2.0), set by the
    # backend each frame — 1.0 headless. Raster caches (Svg textures,
    # like the font atlas) bake at this scale so a 2x display gets
    # 2x-texel rasters, not upscaled blur.
    property pixels_per_point : Float64 = 1.0

    getter fps : Float64

    # The cursor the frame asked the integration to show (upstream
    # `PlatformOutput::cursor_icon`): reset to Default each
    # begin_frame, set by widgets via #set_cursor_icon / hover.
    getter cursor_icon : CursorIcon

    # Upstream `PlatformOutput::cursor_image`: when set, the
    # integration should display this RGBA bitmap as the OS cursor
    # instead of #cursor_icon (backends without support fall back to
    # the icon). Reset each begin_frame, set via #set_cursor_image.
    getter cursor_image : CustomCursorImage?

    # egui `Context::available_rect`: visible-screen area (see
    # #visible_screen) not yet claimed by panels. Reset each
    # begin_frame; every panel takes a bite; the central panel takes
    # what's left (panels must be added first — the upstream ordering
    # rule).
    getter available_rect : Rect

    # The screen area the APP owns this frame: #available_rect as it
    # stood right after the debug inspectors bit their panels — the
    # window minus any open inspector column/strip. App-level modal
    # overlays (BottomSheet, Dialog) anchor here instead of the raw
    # `#input.screen_rect`, so an open inspector is never dimmed,
    # covered or click-blocked by a modal: the sheet spans the app's
    # screen, not the window. The SAME rect is `#visible_screen.rect`
    # (the inspectors' footprint is carved into the transform as its
    # chrome), so every screen-anchored thing — popups, tooltips,
    # position:fixed/absolute, vw/vh — follows it too. Without
    # #pump_inspectors (no inspector enabled, or a bare harness) it
    # equals the whole visible window.
    getter app_screen_rect : Rect

    # Safe-area insets (see `SafeArea`): backends set them once per
    # frame from the OS (or on the fly when the device rotates); the
    # root region panels lay out against shrinks accordingly.
    def safe_area=(insets : SafeArea) : Nil
      @safe_area = insets
      # The transform follows the insets immediately — a mid-frame
      # manual setter (desktop opt-in) must not serve the next
      # reader a stale visible screen. begin_frame rebuilds from the
      # fresh RawInput anyway; pre-frame calls ride the last frame's
      # screen_rect (Rect.zero before the first frame).
      # chrome carved this frame survives the rebuild.
      @window_screen = VisibleScreen.new(@input.screen_rect, insets)
      @visible_screen = @window_screen.with_chrome(@visible_screen.chrome)
    end

    def safe_area : SafeArea
      @safe_area
    end

    # On-screen keyboard overlap with the screen, points (0 = hidden).
    # The backend detector (WindowInsets.Type.ime on Android, the
    # UIKeyboard notifications on iOS) feeds it every frame through
    # begin_frame; a manual setter is for desktop mocks/probes and stays
    # authoritative only where the platform does not report (desktops).
    def keyboard_height=(height : Float64) : Nil
      @keyboard_height = height
    end

    def keyboard_height : Float64
      @keyboard_height
    end

    def keyboard_shown? : Bool
      @keyboard_height > 0.0
    end

    # The app-facing screen — the raw screen transformed by the
    # system-bar insets AND the open inspector panels' footprint (see
    # VisibleScreen: #rect is the app's virtual screen, #window_rect the
    # whole window zone). Everything that lays out against «the screen»
    # goes through this, not through the raw `input.screen_rect`.
    getter visible_screen : VisibleScreen

    # The chrome-less transform (screen minus system bars only) the
    # frame starts from and the inspector panels bite out of; the debug
    # chrome's own rendering is scoped back to it
    # (#with_chrome_screen). Internal.
    getter window_screen : VisibleScreen

    # The app-screen transform of the LAST frame with chrome (the
    # object #visible_screen points at while a panel is open) — reused
    # frame to frame while nothing changes (m2-gc, the stationary-frame
    # floor: a new VisibleScreen only on a real change).
    @app_screen : VisibleScreen?

    @prev_time : Float64?
    @repaint_outstanding : Int32
    @media_active : Bool = false
    @frame_cache : Hash(String, IdTypeMap::Cell)
    @fired_actions : Array(HotkeyAction)
    @hotkey_capture : Bool
    # True between begin_frame and end_frame — reactive `Signal` writes
    # skip `request_repaint` inside a frame (the driving event already
    # bought the settle repaints).
    @in_frame : Bool
    # Explicit widget ids claimed this frame (duplicate → raise); see
    # `Widget#with_id` / `#claim_widget_id`.
    @claimed_ids : Set(Id)
    # Per-element style overrides set by the inspector (the top layer
    # of the style cascade — see `Widget#effective_style`). Runtime
    # debug state: never persisted, cleared from the inspector.
    @id_style_overrides : Hash(Id, Hash(String?, StyleVars))
    # The widget currently being run through `Ui#add` — recorded by
    # `Inspector#record_meta` in #interact when the inspector is on.
    @current_widget : Widget?
    # The inspector panels (nil-ish until first enabled — lazily
    # built): the element/style inspector and the pages inspector.
    # Shared appearance/resize behavior: `BaseInspector`
    # (base_inspector.cr); the frame plumbing: #pump_inspectors /
    # #sync_inspector_chrome.
    @inspector : Inspector?
    @pages_inspector : PagesInspector?
    @review_inspector : ReviewInspector?
    # The states panel (state_inspector.cr) + its per-frame <state-*>
    # registry filled by the exml renderer (Exml::StateDebug).
    @state_inspector : StateInspector?
    @state_debug : Exml::StateDebug?
    @inspector_enabled : Bool
    # Any popup opened this frame (app's own context menu etc.) — the
    # inspector yields to app menus when picking (see
    # `Inspector#after_update`).
    @popup_opened_this_frame : Bool
    # The debug-only `.ecss` style-diff session (see `egui/ecss.cr`),
    # started by `Sokol.run` when the app opted in via the
    # `enable_ecss` macro — nil (zero cost) in release builds.
    @ecss : Ecss::Session?
    property ecss : Ecss::Session?

    # The `inspecting` debug state (Widget#inspecting?): PERSISTENT
    # marks (what the states panel's row pick writes — survives
    # frames until replaced/cleared) plus the per-frame set Ui#add
    # collects from widget flags. #end_frame paints a translucent blue
    # overlay over each marked widget's rect. Two mark shapes: by
    # WIDGET ID (an id'd widget — Memory#widget_rects holds its rect)
    # and by ELEMENT string (a markup element's path or id= — the exml
    # renderer records its REGION, containers included).
    @inspecting = Set(UInt64).new
    @inspecting_elements = Set(String).new
    @frame_inspecting = Set(UInt64).new

    def initialize
      @memory = Memory.new
      @input = InputState.new(Rect.zero, nil, false, false, false,
        Vec2.zero, 0.0, 0.016)
      @painter = Painter.new
      # The anchor resolver for Painter#text(anchor:): measure through
      # the context's font stacks so a :center/:right anchor shifts pos
      # at emit time (TextCmd and every backend keep the left-center
      # contract — see Painter#text).
      @painter.text_measurer = ->(text : String, size : Float64,
                                   family : String?, bold : Bool,
                                   italic : Bool) do
        fonts_for(family, bold: bold, italic: italic).measure(text, size).x
      end
      # The Fonts-stack resolver for Painter#text(box_width:) — the
      # ellipsis fit goes through the same stack that will rasterize
      # the TextCmd (see Painter#text).
      @painter.text_fonts = ->(family : String?, bold : Bool,
                                italic : Bool) do
        fonts_for(family, bold: bold, italic: italic)
      end
      # Per-frame bump allocator, reset in #end_frame (see
      # frame_arena.cr — FPS_OPTIMIZATION.md §3, stage-1 foundation).
      @frame_arena = FrameArena.new
      # Per-class widget pools (см. #widget_pools).
      @widget_pools = {} of String => PoolBase
      # Id попапов по строковому имени (m2-gc, #popup_open?): Id.from
      # на каждый вызов — две интерполяции на лейбл на кадр в реплее.
      @popup_id_cache = {} of String => Id
      # Id контекст-меню-попапа по ЗНАЧЕНИЮ id виджета (m2-gc,
      # #context_menu_popup_open?): покадровый вопрос «открыто ли
      # контекст-меню» не строит строку вообще.
      @context_menu_popup_ids = {} of UInt64 => Id
      # Id окна и его resize-грипа по заголовку (m2-gc, #window): две
      # интерполяции "window/#{title}…" собирались заново каждый кадр.
      @window_ids = {} of String => Tuple(Id, Id)
      # Id панелей по строковому имени: интерполяция "panel/#{id}"
      # собиралась заново каждый кадр (47 Б/панель, m2-gc floor). Id
      # детерминирован байтами строки — кэш возвращает тот же Id без
      # аллокации; растёт до числа уникальных имён панелей приложения.
      @panel_ids = {} of String => Id
      # Id страницы и её back-кнопки по имени (m2-gc, #page_pid):
      # Page#show собирал "page/#{id}…" заново каждый кадр.
      @page_ids = {} of String => Tuple(Id, Id)
      # Retained paint output of widgets (see paint_cache.cr).
      @paint_cache = PaintCache.new
      @theme = Theme.dark
      # The debug panels' scoped theme override (#with_theme —
      # BaseInspector): nil = the app's own theme is active. The field
      # is swapped for the inspector's render and restored before any
      # app widget draws, so #theme= keeps meaning "the app's theme".
      @theme_override = nil
      @cursor_icon = CursorIcon::Default
      @cursor_image = nil
      @fonts = NoopFonts.selected? ? NoopFonts.instance : MonospaceFonts.new
      @textures = DummyTextureRegistry.new
      @shaders = DummyShaderRegistry.new
      @prev_time = nil
      @fps = 0.0
      @repaint_outstanding = 0
      @repaint_epoch = 0_u64
      @frame_cache = {} of String => IdTypeMap::Cell
      @available_rect = Rect.zero
      @app_screen_rect = Rect.zero
      @texture_cache = {} of String => UInt64
      @image_intrinsic_cache = {} of String => Ui::BgIntrinsic?
      @url_images = {} of String => Http::UrlImage
      # Off-frame file-image decoding (see image_loader.cr — the
      # folder_gallery worker, framework-side).
      @image_loader = ImageLoader.new
      @hotkeys = HotkeyMap.new
      @fired_actions = [] of HotkeyAction
      @hotkey_capture = false
      @in_frame = false
      @claimed_ids = Set(Id).new
      @id_style_overrides = {} of Id => Hash(String?, StyleVars)
      @current_widget = nil
      # Form validation (see the #form_* section below): the live
      # scope stack (pushed by `Ui#form` / `<form>` while their block
      # renders) and the per-frame input registry it feeds.
      @form_stack = [] of Id
      @form_inputs = {} of Id => Array({Id, Bool})
      # Composited scroll (plans/COMPOSITED_SCROLL.md): ids whose
      # offset the RENDER thread owns this frame (a live wheel/fling
      # gesture). Filled by the backend's produce-time read-back
      # (Sokol#adopt_composited_offsets) BEFORE begin_frame, so the
      # same frame's hit-testing runs against the adopted geometry;
      # ScrollArea skips its kinetic scroller for these ids — the
      # render thread's fling is the authority while the gesture lives.
      @composited_gesture_ids = Set(Id).new
      @inspector = nil
      @inspector_enabled = false
      @popup_opened_this_frame = false
      @ecss = nil
      # prefers-reduced-motion / OS font scale (see the transition
      # section below and StyleLength#resolve).
      @reduced_motion = false
      @font_scale = 1.0
      # Sticky "a real finger (or a manual flip) was seen once" — the
      # touch half of the effective coarse flag (see #pointer_coarse=).
      @touch_seen = false
      # Android gesture navigation owns the screen edges (the
      # system-gestures probe; nil on desktops/iOS) — see the accessor
      # docs below #reduced_motion?.
      @system_gesture_nav = false
      # Two-pass layout (Flex): >0 while a measure pass runs — see
      # #measuring? / #measure. Guards every interaction seam.
      @measure_depth = 0
      # Per-frame flex measure memo (two-pass layout, exponential
      # blow-up guard — see Flex#render): flex id → the available
      # width its children were measured at + their natural sizes.
      # Cleared every begin_frame; a flex rendering twice in one frame
      # (nested inside an ancestor's measure pass, then for real)
      # reuses the memo when the available width matches instead of
      # re-running the child blocks.
      @flex_measures = {} of Tuple(UInt64, Float64) => FlexMeasure
      @flex_memo_gen = 1
      # Safe-area insets in points (notch/status bar/home indicator —
      # Этап 4 of plans/responsive-mobile.md). Backends set them from
      # the OS; zero insets reproduce the pre-safe-area layout.
      @safe_area = SafeArea.zero
      # On-screen keyboard overlap with the screen, points (0 = hidden) —
      # the IME-insets / UIKeyboard probe in the backend feeds it every
      # frame; the canvas never resizes under the keyboard, so apps cut
      # their visible area and scroll focused inputs against THIS value.
      @keyboard_height = 0.0
      # The transform over the raw screen (rebuilt every frame in
      # begin_frame; Rect.zero + zero insets until the first frame):
      # the window zone, and the app's screen the inspectors' pump
      # carves their footprint out of (see #carve_inspector_chrome).
      @window_screen = VisibleScreen.new(Rect.zero, SafeArea.zero)
      @visible_screen = @window_screen
      @app_screen = nil
    end

    # Swap the interact-capture log (nil = not capturing); returns the
    # previous one so nested captures restore it. Ui#cached_subtree is
    # the only caller.
    def swap_interact_log(log : Array(PaintCache::Interact)?) : Array(PaintCache::Interact)?
      old = @interact_log
      @interact_log = log
      old
    end

    # The box-hover-sense twin of the interact log (m2-gc, retained
    # subtrees): Ui#box's `:hover`-sensing tail notes (id, rect, clip)
    # here while a subtree capture is open; the entry records them and
    # the replay re-runs the verdict (the box code itself never runs on
    # a replay). See PaintCache::BoxSense.
    def swap_box_sense_log(log : Array(PaintCache::BoxSense)?) : Array(PaintCache::BoxSense)?
      old = @box_sense_log
      @box_sense_log = log
      old
    end

    def note_box_sense(id : Id, rect : Rect, clip : Rect) : Nil
      @box_sense_log.try &.push(PaintCache::BoxSense.new(id, rect, clip))
    end

    # Subtree-cache gate: while ANY time-dependent animation runs
    # anywhere, a cached subtree must not replay (its content may be
    # mid-flight; a subtree spans ids it cannot enumerate, so the gate
    # is global — the leaf cache gates per widget id). All four checks
    # are liveness, not presence: a settled cell lingering in a hash
    # does not block.
    def subtree_animations_running? : Bool
      time = @input.time
      @memory.style_animations.any_running?(time) ||
        @memory.appear_anims.any_running? ||
        @memory.keyframe_anims.any_running?(time) ||
        @memory.animations.any_running?(time)
    end

    # Typed pool accessor: `ctx.pool_for(Label) { … }` → ObjectPool(Label).
    # Каст на боксе (дженерики инвариантны, см. PoolBox в object_pool.cr).
    # Фабрика — block-параметр, НЕ Proc-аргумент: раньше call-site боксил
    # замыкание (захват self — 16 Б) на каждом вызове, хотя фабрика нужна
    # один раз при создании пула. Lookup-first: на хите ветка с блоком не
    # исполняется, замыкание не материализуется (m2-gc floor).
    # Ленивый, единожды-созданный пул Ui (m2-gc): самый горячий пул
    # (панели, окна, внутренние регионы скроллов). Билдер вынесен в
    # отдельный метод (zero-alloc пол): литерал блока у вызова
    # pool_for — Proc-аргумент, замыкание боксится в ПРОЛОГЕ метода,
    # так что `@ui_pool ||= pool_for(Ui) { … }` платил 8 Б на КАЖДОМ
    # вызове ui_pool, даже на fast-path. Fast-path без блоков.
    @ui_pool : ObjectPool(Ui)?

    def ui_pool : ObjectPool(Ui)
      (pool = @ui_pool) || ui_pool_build
    end

    private def ui_pool_build : ObjectPool(Ui)
      @ui_pool = pool_for(Ui) { Ui.new(self, Id.from("pool"), Rect.zero) }
    end

    def pool_for(klass : T.class, &factory : -> T) : ObjectPool(T) forall T
      if (box = @widget_pools[klass.name]?)
        return box.as(PoolBox(T)).pool
      end
      box = PoolBox(T).new(factory)
      @widget_pools[klass.name] = box
      box.pool
    end

    def begin_frame(raw : RawInput) : Nil
      @in_frame = true
      # Реестр strip-прямоугольников полос — собирается заново каждый
      # кадр (ScrollArea#render), детект команд — на end_frame.
      Egui::ScrollArea.detect_begin_frame
      # Per-frame fractional-glyph latch (ScrollArea#subpixel_text!) —
      # set during update by a MOVING subpixel scroll area, consumed by
      # the backend's text paint, cleared here for the next frame.
      Egui::ScrollArea.subpixel_text_reset
      # Webfont materialization (egui/webfonts.cr): bytes parked by the
      # HTTP worker fiber BETWEEN frames become deferred font families
      # HERE, on the main thread — the stacks themselves parse lazily on
      # first use. No-op while nothing was asked to download.
      WebFonts.pump(self)
      # Form validation registry (see the #form_* methods): rebuilt
      # every frame — inputs register as they render, in DOM order.
      @form_stack.clear
      @form_inputs.clear
      # Composited-scroll gesture set: the backend's produce-time
      # read-back filled it BEFORE this call (Sokol#
      # adopt_composited_offsets); it lives exactly one frame.
      @input = InputState.build(raw, @input, @prev_time)
      @prev_time = raw.time
      # Platform safe-area insets (backend detector — see RawInput)
      # win over a manual setter: on a phone the OS is the authority.
      if (insets = raw.safe_area)
        @safe_area = insets
      end
      # Same authority for the OS accessibility prefs (Этап 5/6): the
      # backend detector's font scale (Dynamic Type / fontScale) and
      # reduced-motion flag override the manual setters; on desktops
      # RawInput carries nil and the manual value survives.
      if (os_scale = raw.font_scale)
        self.font_scale = os_scale
      end
      if (os_reduced = raw.reduced_motion)
        self.reduced_motion = os_reduced
      end
      # Android gesture navigation: same backend-wins authority — the
      # system-gestures probe overrides a manual setter; on desktops
      # RawInput carries nil and the manual value survives.
      if (os_gesture = raw.system_gesture_nav)
        @system_gesture_nav = os_gesture
      end
      # On-screen keyboard height (points, 0 = hidden): same backend-wins
      # authority — a negative probe is garbage-guarded to 0. A CHANGE
      # repaints: the lift of the sheet / the focus scroll must land the
      # frame the IME settles, not a second later (the idle gate).
      if (kh = raw.keyboard_height)
        request_repaint if (kh - @keyboard_height).abs > 0.5
        @keyboard_height = kh.positive? ? kh : 0.0
      end
      # Touch-first input (Этап 6): the first finger event flips the
      # pointer to coarse — sticky, it never flips back (see
      # StyleSheet#pointer_coarse=). Device emulation adds the same
      # semantics WITHOUT a real finger: a phone/tablet mode (the
      # inspector's device row / EGUI_DEVICE / run(device:)) rides
      # through Display#touch_first? — a switch back to a fine-pointer
      # mode restores hover, unless a real touch happened once. The
      # sheet is written directly: the public #pointer_coarse= LATCHES
      # the touch flag (manual override semantics), looping it through
      # here would make the emulation itself sticky.
      @touch_seen = true if @input.touch_pointer?
      @theme.sheet.pointer_coarse = @touch_seen || Display.touch_first?
      # Hit-target floor follows the coarse flag and the font scale:
      # 44pt (Apple HIG; Material's 48dp is the same idea) scaled by
      # the Этап-5 multiplier, 0 on a fine pointer.
      @memory.hit_floor = pointer_coarse? ? 44.0 * @font_scale : 0.0
      # The root region every panel bites out of — the WINDOW zone of
      # the visible screen: the raw screen transformed by VisibleScreen
      # (the Android nav-bar/status-bar/cutout strip carved out; the
      # desktop whole screen). The inspector panels bite their column /
      # strip out of it FIRST (#pump_inspectors) and only then does the
      # app's virtual screen exist (#visible_screen = the window minus
      # that chrome). Media conditions keep matching against the FULL
      # screen_rect below — a device's width class does not change
      # because of a notch.
      # VisibleScreen иммутабелен и зависит только от пары входов:
      # пересоздаём при смене экрана/инсетов, в стационарном кадре —
      # тот же объект (m2-gc, floor пустого кадра: был new каждый кадр).
      # Инспекторский хром сюда не входит — его выкусывает pump.
      ws = @window_screen
      @window_screen = if ws && ws.screen_rect == raw.screen_rect &&
                          ws.insets == @safe_area
        ws
      else
        VisibleScreen.new(raw.screen_rect, @safe_area)
      end
      @visible_screen = @window_screen
      @available_rect = @window_screen.rect
      # The app's screen starts as the whole visible screen;
      # #pump_inspectors re-captures it after the inspector
      # panels bite, so modal overlays never anchor to a raw window
      # that an open inspector has grown (see #app_screen_rect).
      @app_screen_rect = @available_rect
      # Media conditions match against the viewport (see
      # StyleSheet#viewport_width= / #viewport_height=).
      @theme.sheet.viewport_width = raw.screen_rect.width
      @theme.sheet.viewport_height = raw.screen_rect.height
      @cursor_icon = CursorIcon::Default
      @cursor_image = nil

      # Any event this frame means the UI may react to it — make sure
      # the backend runs a full update/paint pass (on-demand mode).
      request_repaint unless raw.events.empty?

      # Smoothed FPS (EMA) — read by apps to show in a bottom panel.
      if @input.dt > 0.0
        instantaneous = 1.0 / @input.dt
        @fps = @fps < 1.0 ? instantaneous : @fps * 0.9 + instantaneous * 0.1
      end

      @repaint_outstanding -= 1 if @repaint_outstanding > 0
      @frame_cache.clear

      # Global hotkey dispatch: run before Memory's focus navigation
      # so a hotkey's key press is claimed (`consume_key`) and no
      # widget reacts to it as well. Skipped while a HotkeyEdit is
      # capturing (the flag is set during the previous update —
      # #hotkey_capture_active!), so the combo being recorded cannot
      # fire an action. Список переиспользуется кадр в кадр (clear +
      # dispatch_into): не потреблённое действие живёт один кадр.
      if @hotkey_capture
        @fired_actions.clear
        @hotkey_capture = false
      else
        @hotkeys.dispatch(@input, @fired_actions)
      end

      @memory.begin_frame(@input)
      # Global text selection gesture + clipboard hotkeys — after Memory
      # (hover occlusion, focus state) and before widgets paint (they
      # read the fresh anchor/focus through #range_for).
      @text_selection.begin_frame(@input, @memory)
      # A touch hold generates no events of its own — keep frames coming
      # while a press sits inside the long-press window, or the timeout
      # could never fire (Memory#long_press_armed?).
      request_repaint if @memory.long_press_armed?
      @painter.clear
      @claimed_ids.clear
      @popup_opened_this_frame = false
      # Per-frame `inspecting` flags (Widget#inspecting?) start fresh;
      # the PERSISTENT marks (@inspecting) survive — see
      # #paint_inspecting_overlays.
      @frame_inspecting.clear
      # The flex measure memo persists ACROSS frames (a stationary
      # frame must not re-measure): entries age by @flex_memo_gen and
      # stale ones (≥ FLEX_MEMO_STALE frames unused) are pruned in
      # #end_frame. Flex#render drops a memo whose real pass saw a
      # paint-cache miss (content changed → naturals stale).
      @flex_memo_gen += 1
      @inspector.try &.begin_frame
      # Hot reload: an externally edited .ecss file re-applies here,
      # before this frame's widgets resolve their styles.
      @ecss.try &.poll
    end

    # Instant theme swap (see #theme) — takes effect next frame.
    # A font-family materialization (webfont — see egui/webfonts.cr):
    # every cached subtree/paint replay and flex measure memo still
    # carries the FALLBACK stack's metrics (the CSS family resolved
    # through the primary before the real face arrived), so the swap
    # wholesale-drops them — the same reasoning as a theme swap
    # (#theme=), or hover would flip frames between the two layouts.
    def fonts_changed! : Nil
      @paint_cache.clear
      @flex_measures.clear
      @flex_memo_gen += 1
      request_repaint
    end

    # Instant theme swap (see #theme) — takes effect next frame.
    # Idempotent: assigning the theme already in place (compared by
    # name) is a no-op and does not request a repaint, so an app may
    # re-assign unconditionally every frame.
    def theme=(theme : Theme) : Theme
      unless theme.name == @theme.name
        @theme = theme
        # Cached paint output references the old theme's style objects
        # — wholesale drop (keys would miss anyway; this frees memory
        # immediately).
        @paint_cache.clear
        # A new theme brings a fresh StyleSheet — the .ecss class-rule
        # diff must ride over to it (see Ecss::Session#reapply).
        @ecss.try &.reapply
        request_repaint
      end
      theme
    end

    # The active theme's style — what every un-overridden widget reads.
    # Honors the debug panels' scoped override (#with_theme).
    def style : Style
      (@theme_override || @theme).style
    end

    # The active theme's CSS-like class styles (see `StyleSheet`).
    # Honors the debug panels' scoped override (#with_theme): the
    # inspector's own chrome resolves against ITS sheet.
    def stylesheet : StyleSheet
      (@theme_override || @theme).sheet
    end

    # The APP's theme — the one #theme= set, ignoring the debug panels'
    # scoped override. The inspector's edit funnel (class-rule editing,
    # element chains, the .ecss write-through) must read and write
    # HERE: a value shown or stored for an APP widget belongs to the
    # app's sheet even while the panel itself renders DevTools-dark.
    def app_theme : Theme
      @theme
    end

    # The app's base Style (see #app_theme) — the theme-slot fallbacks
    # the inspector's editor rows display for unset keys.
    def app_style : Style
      @theme.style
    end

    # The app's StyleSheet (see #app_theme) — where class-rule edits
    # and the .ecss session apply, whatever panel is rendering.
    def app_stylesheet : StyleSheet
      @theme.sheet
    end

    # A scoped theme override for the debug panels (BaseInspector): the
    # block renders with `theme` FULLY active — style AND class rules —
    # so the panel's chrome keeps the DevTools look whatever palette
    # the app runs. Not #theme= bookkeeping on purpose: no paint-cache
    # drop, no .ecss reapply, no repaint — the swap is frame-scoped and
    # the panel keeps ONE Theme instance, so its cached paint keys stay
    # stable across frames. Data that must not follow the swap reads
    # #app_theme / #app_style / #app_stylesheet instead.
    def with_theme(theme : Theme, &) : Nil
      prev = @theme_override
      @theme_override = theme
      begin
        yield
      ensure
        @theme_override = prev
      end
    end

    # Widgets whose paint-cache keys changed this frame (ran for
    # real), and how many replayed from the cache — the damage
    # telemetry pair (see #end_frame). `frame_damage` is the spatial
    # version: the union of the rebuilt widgets' rects (nil = an
    # identical frame, nothing to re-render).
    getter frame_rebuilt : Int32
    getter frame_replayed : Int32

    def frame_damage : Rect?
      @painter.dirty
    end

    # --- composited scroll (plans/COMPOSITED_SCROLL.md) ------------------
    # True while the render thread owns this scroll area's offset (a
    # live wheel/fling gesture): the frame adopts the applied offset
    # and the area's kinetic scroller must not fight the render
    # thread's fling (see ScrollArea#render).
    def composited_gesture?(id : Id) : Bool
      @composited_gesture_ids.includes?(id)
    end

    # Backend hooks (Sokol#adopt_composited_offsets): reset + fill the
    # frame's gesture set before begin_frame.
    def clear_composited_gestures : Nil
      @composited_gesture_ids.clear
    end

    def add_composited_gesture(id : Id) : Nil
      @composited_gesture_ids << id
    end

    def end_frame : Array(PaintCmd)
      # The dead-page lint's frame tick (egui/redirects.cr): installs
      # the baked redirects table on the first call and reports dead
      # pages once, after the first routed frame. A macro call — the
      # table's compile-time collection has a closure-blindness limit
      # (see the redirects.cr file comment); href edges and
      # declare_code_edge are runtime-collected and order-independent.
      redirects_frame_check(self)
      # The central panel is DEFERRED: it renders here, after update
      # has declared every other panel, so it always gets the true
      # remainder of #available_rect — a bottom panel declared after
      # it (status bar idiom) can no longer paint over its content.
      # Rendered before Memory#end_frame so its widget ids survive
      # pruning, and while @in_frame is still set (reactive setters
      # inside it keep their in-frame semantics).
      flush_central_panel_spanned
      # Inspector overlays (pick menu, color popup, selection frame)
      # run AFTER all app content — the deferred central panel included
      # — so a widget's context menu opened there has already claimed
      # the press and the inspector yields to it (its «Inspect …» row
      # is that menu's last item, not a second popup). Under
      # #with_chrome_screen: the panels' own popups belong to the
      # window zone, not to the app's screen the chrome carved.
      if @inspector_enabled
        with_chrome_screen do
          @inspector.try &.after_update
          @review_inspector.try &.after_update
        end
      end
      paint_inspecting_overlays
      @in_frame = false
      # A frame closed — the layout cache's generations age by one (its
      # stale eviction runs on this clock; see Fonts#tick_layout_cache).
      @fonts.tick_layout_cache
      # Same clock for the paint cache's stale eviction.
      @paint_cache.tick
      gen = @flex_memo_gen
      @flex_measures.reject! { |_, m| gen - m.last_gen > 3 }
      # --- per-frame cache telemetry (FPS_OPTIMIZATION.md §2) ---------
      # Widgets rebuilt vs replayed THIS frame (paint-cache counters
      # are cumulative; the delta is the frame's). `frame_damage`
      # (Painter#dirty) is the spatial version — the union of the
      # changed widgets' rects. The "hover over 1000 icons rebuilds
      # two widgets" readiness metric reads these.
      @frame_rebuilt = @paint_cache.real_misses - @last_real_misses
      @frame_replayed = @paint_cache.hits - @last_paint_hits
      @last_real_misses = @paint_cache.real_misses
      @last_paint_hits = @paint_cache.hits
      @frame_rebuilt.times { Egui::Bench.count("paintcache.rebuilt") }
      Egui::Bench.span("Memory#end_frame") { @memory.end_frame }
      cmds = Egui::Bench.span("Painter#commands_in_layer_order") do
        @painter.commands_in_layer_order
      end
      # Детект на стороне команд: в стриме финальных команд каждая
      # скроллящаяся полоса обязана присутствовать (scroll_sweep.cr).
      Egui::ScrollArea.detect_in_commands(cmds)
      # Frame-scratch lifetime ends here: the command list above must
      # not reference arena memory (see FrameArena's scope note).
      @frame_arena.reset
      cmds
    end

    # --- hotkey actions (see hotkeys.cr) -----------------------------------

    # Actions fired this frame (hotkey presses + `#fire_action`),
    # oldest first. Read-only view of the frame's action events.
    def fired_actions : Array(HotkeyAction)
      @fired_actions.dup
    end

    # Was `action` fired this frame (hotkey or menu click)? Does not
    # claim it — use `#consume_action` for exactly-once handling.
    def action_fired?(action : HotkeyAction) : Bool
      @fired_actions.includes?(action)
    end

    # egui `consume_key` semantics for actions: the first caller claims
    # the fired action; later callers this frame see false. Actions
    # live for one frame — an unconsumed firing expires.
    def consume_action(action : HotkeyAction) : Bool
      @fired_actions.includes?(action) && !!@fired_actions.delete(action)
    end

    # Fire `action` programmatically this frame (what a menu-item click
    # does): the app's `#consume_action` handler sees it, wherever the
    # app polls actions from.
    def fire_action(action : HotkeyAction) : Nil
      @fired_actions << action
      request_repaint
    end

    # A HotkeyEdit is capturing the next key press: pause global
    # hotkey dispatch for the next frame so the combo being recorded
    # cannot trigger an action. Called every frame while capturing.
    def hotkey_capture_active! : Nil
      @hotkey_capture = true
    end

    # egui `Context::set_cursor_icon`: a widget requests the cursor
    # while hovered/dragged; the backend reads #cursor_icon after
    # end_frame.
    def set_cursor_icon(icon : CursorIcon) : Nil
      @cursor_icon = icon
      # Subtree capture (Ui#cached_subtree): the call follows the
      # widget's own #interact registration, so the LAST log entry is
      # that registration — stamp the icon so a subtree replay can
      # re-set it while hovered (replays don't run the widget). A
      # replay nested inside an OUTER capture pushes its translated
      # registration first, so the stamp lands on it and propagates
      # into the outer entry.
      if (log = @interact_log) && !log.empty?
        ia = log.last
        ia.cursor_icon = icon
        log[-1] = ia
      end
    end

    # --- two-pass layout (Flex) ------------------------------------------
    #
    # A flex container needs every child's natural size BEFORE it can
    # place anything (grow/shrink/justify distribution). The measure
    # pass runs the child blocks once inside this bracket:
    #
    #   * paint is provisional — #snapshot/#truncate_to drop it after;
    #   * #interact returns dead verdicts without registration, so
    #     response-gated callbacks (`if resp.clicked? …`) fire exactly
    #     once, in the real pass;
    #   * `#measuring?` lets app code guard side effects that are not
    #     response-gated (an unconditional `count += 1` in a child
    #     block runs twice — the documented contract of two-pass
    #     containers).
    #
    # Widget state (Memory) keyed by id is written by both passes with
    # the same inputs — idempotent, the second write is a no-op.

    def measuring? : Bool
      @measure_depth > 0
    end

    # --- flex measure memo (see @flex_measures) ---------------------------

    # Keyed by (id, rounded avail): a %-sized flex renders twice per
    # frame at different widths (a row's measure pass at full width,
    # the real pass at its resolved %) — one slot per width keeps both
    # stable instead of thrashing a single entry.
    def flex_measure(id : Id, avail : Float64) : FlexMeasure?
      if (m = @flex_measures[{id.value, avail.round(1)}]?)
        m.last_gen = @flex_memo_gen
        m
      end
    end

    def set_flex_measure(id : Id, avail : Float64,
                         measure : FlexMeasure) : FlexMeasure
      measure.last_gen = @flex_memo_gen
      @flex_measures[{id.value, avail.round(1)}] = measure
    end

    def drop_flex_measure(id : Id, avail : Float64) : Nil
      @flex_measures.delete({id.value, avail.round(1)})
    end

    # What one flex's measure pass produced: the available width the
    # children were laid out against (reuse needs the same bound) and
    # their natural sizes, in the ordered children order.
    class FlexMeasure
      property avail : Float64
      property naturals : Array(Vec2)
      # The children's minted cell ids — reused by the real pass so a
      # stationary frame mints no Id strings (800+/frame on a stress
      # flex).
      property ids : Array(Id)
      property last_gen : Int32 = 0
      # Per ordered child (nil = none): the CSS §4.5 automatic minimum
      # the item's widget recorded during the measure pass
      # (Ui#record_flex_item_min — a Button's label floor). Rides the
      # memo alongside #naturals: Child objects are re-declared every
      # frame, and a memo hit skips the runs that re-record them.
      property mins : Array(Vec2?) = [] of Vec2?
      # Per ordered child (0.0 = none): the main slot width an item
      # was RE-measured at (see Flex#re_measure_narrow_slots) — a
      # nowrap item whose natural stays wider than its slot would
      # otherwise re-measure every frame for an identical result.
      property re_slots : Array(Float64) = [] of Float64

      # Incremental layout (FPS_OPTIMization.md §5): the LAST real
      # pass's placement, memoized by an inputs hash (child params +
      # naturals + container axes). A stationary frame reuses the slots
      # and skips distribute + place entirely. Slots are RELATIVE to
      # max_rect.min (the flex translates for free when it moves).
      class FlexLayout
        getter inputs : UInt64
        getter slots : Array(Rect)
        # The slots' EXACT extents, parallel to #slots — what place()
        # built each Rect from (Child#exact_size). A Rect re-derives its
        # extent from the min/max coordinate pair and can drift an ULP;
        # reused layouts hand the canonical size back to the cells (see
        # Ui#definite_size) so a stationary frame never loses exactness.
        getter sizes : Array(Vec2)
        # The last REAL pass's content extent (min_rect relative to
        # max_rect.min, children overflow included). An off-screen cull
        # replays it into the flow without running the children — see
        # #render_uncached's cull block.
        property content : Rect?

        def initialize(@inputs, @slots, @sizes)
        end
      end

      property layout : FlexLayout?

      def initialize(@avail, @naturals, @ids)
      end
    end

    def measure(&block : -> _) : Nil
      mark = @painter.snapshot
      @measure_depth += 1
      begin
        yield
      ensure
        @measure_depth -= 1
        @painter.truncate_to(mark)
      end
    end

    # egui `Context::set_cursor_image`: display this RGBA bitmap as the
    # OS cursor for the frame, instead of the standard #cursor_icon —
    # the CSS `cursor: url(…)` equivalent. Backends without
    # bitmap-cursor support silently fall back to the icon. Pass nil to
    # clear. Reset each begin_frame.
    def set_cursor_image(image : CustomCursorImage?) : Nil
      @cursor_image = image
    end

    def interact(id : Id, rect : Rect, sense : Sense,
                 layer : LayerId = LayerId.background,
                 clip : Rect = Rect.infinite) : Response
      # Measure pass (two-pass layout, see #measure): a dead verdict,
      # with NONE of the registration side effects — no seen/used id
      # bookkeeping (the real pass registers), no duplicate-id flag
      # (every flex child would look duplicated), no hover cursor, no
      # clicks (a response-gated `resp.clicked?` callback must fire
      # exactly once, in the real pass).
      if measuring?
        return Response.new(self, id, rect, sense, false, false, 0,
          false, false, false, false, false, Vec2.zero)
      end
      if (insp = @inspector) && @inspector_enabled
        Egui::Phase.set "ctx.insp"
        insp.record_meta(id, @current_widget)
      end
      Egui::Phase.set "ctx.mem"
      v = @memory.interact(id, rect, sense, layer, clip)
      # Subtree capture (Ui#cached_subtree): record the registration
      # so a hit can re-register it translated without running the
      # block. Deduped by id when the capture closes (last wins — the
      # later registration is the z-meaningful one).
      Egui::Phase.set "ctx.ilog"
      @interact_log.try &.push(PaintCache::Interact.new(id, rect, sense,
        layer, clip))
      Egui::Phase.set "ctx.resp"
      response = Response.new(self, id, rect, sense, v.hovered?, v.clicked?,
        v.click_count, v.pressed?, v.active?, v.dragged?, v.drag_started?,
        v.drag_stopped?, v.drag_delta)
      # CSS `cursor: pointer` style (upstream `Visuals::interact_cursor`,
      # applied per-widget there — one hook here covers every clickable).
      if response.hovered? && sense.click? &&
         (icon = @theme.style.visuals.interact_cursor)
        @cursor_icon = icon
      end
      response
    end

    # --- animation / cache / repaint seams --------------------------------

    # egui `Context::animate_value_with_time`: smoothly move `value`
    # towards its new target; state keyed by widget id.
    def animate_value_with_time(id : Id, value : Float64,
                                duration : Float64 = 0.15) : Float64
      result = @memory.animations.animate(id, value, duration, @input.time)
      # Keep repainting while the easing still has ground to cover.
      request_repaint if @memory.animations.running?(id, @input.time)
      result
    end

    # --- cascade transitions (plans/animations.md Ур.1) --------------

    # Interpolate a style COLOR towards its new cascade target — the
    # `transition`/`transition.<key>` style keys hold the duration in
    # milliseconds (0/absent = snap, no state kept), `easing` /
    # `easing.<key>` name the curve (nil = smoothstep). A `spring`
    # spec (the `spring(…)` transition value, §3.2 of
    # plans/NATIVE_HTML_DEMO.md) replaces the duration+easing pair:
    # the value glides on its velocity across retargets. Keyed by
    # widget id + the key name, so several properties of one widget
    # animate independently. `reduced_motion=` snaps everything.
    def animate_style_color(id : Id, key : String, target : Color32,
                            ms : Float64, easing : String? = nil,
                            spring : Spring::Spec? = nil) : Color32
      return target if @reduced_motion
      salted = id.child(Id.from("style/#{key}").value)
      @memory.style_animations.adopt(salted, id)
      result = if spring
                 @memory.style_animations.spring_color(salted, target,
                   spring, @input.time)
               else
                 return target if ms <= 0.0
                 @memory.style_animations.color(salted, target,
                   ms / 1000.0, @input.time, easing)
               end
      request_repaint if @memory.style_animations.running?(salted,
        @input.time)
      result
    end

    # Same for a style SCALAR (a resolved px length, a rounding…).
    def animate_style_scalar(id : Id, key : String, target : Float64,
                             ms : Float64, easing : String? = nil,
                             spring : Spring::Spec? = nil) : Float64
      return target if @reduced_motion
      salted = id.child(Id.from("style/#{key}").value)
      @memory.style_animations.adopt(salted, id)
      result = if spring
                 @memory.style_animations.spring_scalar(salted, target,
                   spring, @input.time)
               else
                 return target if ms <= 0.0
                 @memory.style_animations.scalar(salted, target,
                   ms / 1000.0, @input.time, easing)
               end
      request_repaint if @memory.style_animations.running?(salted,
        @input.time)
      result
    end

    # `prefers-reduced-motion` (plans/animations.md Ур.2): when true,
    # every cascade transition snaps — targets apply instantly, no
    # animation state is kept. Backends set it from the OS
    # accessibility setting.
    def reduced_motion=(flag : Bool) : Nil
      @reduced_motion = flag
    end

    def reduced_motion? : Bool
      @reduced_motion
    end

    # Android gesture navigation: true while the OS's back/forward
    # gesture owns the screen edges (WindowInsets system-gestures side
    # insets — the probe lives in src/c_extensions/sokol_shim.c, pushed by
    # EguiCrActivity.probeRefresh). The Router's touch edge-pan stays
    # off then: the system intercepts edge pans anyway, and its BACK
    # already pops the stack through the driver's Escape arbitration.
    # Desktops/iOS never set it — the in-app edge gestures stay on.
    def system_gesture_nav=(flag : Bool) : Nil
      @system_gesture_nav = flag
    end

    def system_gesture_nav? : Bool
      @system_gesture_nav
    end

    # The OS font-size accessibility scale (Android `fontScale`, iOS
    # Dynamic Type — plans/responsive-mobile.md Этап 5): multiplies
    # the ROOT font size every `rem` resolves against, so rem-sized
    # paddings/icons/buttons scale with the user's preference while
    # pt-sized values stay put (CSS semantics).
    def font_scale=(scale : Float64) : Nil
      @font_scale = scale.clamp(0.5, 4.0)
    end

    def font_scale : Float64
      @font_scale
    end

    # Hand-rolled animation helpers over the same manager (Ур.4):
    # color/Vec2 counterparts of #animate_value_with_time.
    def animate_color_with_time(id : Id, target : Color32,
                                duration : Float64 = 0.15) : Color32
      return target if @reduced_motion
      result = @memory.style_animations.color(id, target, duration,
        @input.time)
      request_repaint if @memory.style_animations.running?(id, @input.time)
      result
    end

    def animate_vec2_with_time(id : Id, target : Vec2,
                               duration : Float64 = 0.15) : Vec2
      return target if @reduced_motion
      result = @memory.style_animations.vec2(id, target, duration,
        @input.time)
      request_repaint if @memory.style_animations.running?(id, @input.time)
      result
    end

    # egui CacheStorage-lite: memoize an expensive computation for the
    # current frame only (cleared in begin_frame).
    def frame_cache(key : String, &block : -> IdTypeMap::Cell) : IdTypeMap::Cell
      if (hit = @frame_cache[key]?)
        hit
      else
        value = block.call
        @frame_cache[key] = value
        value
      end
    end

    # egui `Context::load_texture`: decode an image file through the
    # ImageCodec seam and upload it, cached per path; 0 means
    # "couldn't load" (unreadable file, undecodable data or no codec
    # installed — the headless default).
    def load_image(path : String) : UInt64
      @texture_cache[path] ||= begin
        t0 = Time.instant
        result = read_image_bytes(path).try { |b| ImageCodec.decode_with_engine(b) }
        frame = result.try(&.frame)
        id = if (f = frame)
          @textures.register_rgba(f.width, f.height, f.rgba)
        else
          0_u64
        end
        Egui::ImageLoader::LOG_MX.synchronize do
          STDERR.puts("[img] sync #{File.basename(path)}: " \
                      "#{(Time.instant - t0).total_milliseconds.round(1)}ms " \
                      "(#{frame ? "#{frame.width}x#{frame.height}" : "undecodable"}" \
                      "#{result ? " — #{result.way}" : ""}) → tex #{id}") if Egui::ImageLoader.log?
        end
        id
      end
    end

    # Header-only probe through the same seam: pixel dimensions of an
    # image file without decoding the pixels (layout-side sizing).
    # nil = unknown.
    def image_size(path : String) : Vec2?
      read_image_bytes(path).try { |b| ImageCodec.image_size(b) }
    end

    # The CSS intrinsic dimensions of an image file (`Ui::BgIntrinsic`)
    # — the `background-image` tile sizing consumes them. Memoized per
    # path (the bytes re-read per frame otherwise); nil = unknown.
    def image_intrinsic(path : String) : Ui::BgIntrinsic?
      unless @image_intrinsic_cache.has_key?(path)
        @image_intrinsic_cache[path] =
          read_image_bytes(path).try { |b| ImageCodec.intrinsic(b) }
      end
      @image_intrinsic_cache[path]
    end

    # The off-frame counterpart of #load_image (image_loader.cr — the
    # folder_gallery worker): decoding NEVER runs on the frame fiber.
    #
    #   * unseen path → submits to the Isolated-context worker (its
    #     own OS thread) and returns 0;
    #   * finished-but-unregistered → registers RGBA NOW (frame-side
    #     by contract — a memcpy + GPU packet) and returns the id;
    #   * ready → the texture id, cached for the Context lifetime.
    #
    # 0 means "not ready YET or failed" — #async_image_state tells the
    # two apart (spinner vs broken placeholder). A headless registry
    # (non-graphical) never decodes: 0/:failed, like ImageView.
    #
    # `box_w/box_h` — the display box in px: pass it ALWAYS when the
    # caller knows it (the scaled-decode contract, image_loader.cr);
    # nil = full-frame. The two are SEPARATE loader slots: a box
    # submit answers from the path's box slot (a LARGER box
    # re-submits it — the quality upgrade, the old texture id keeps
    # returning until the bigger one lands), a nil-box submit hits
    # the path's full-frame slot and never displaces the tile. A
    # caller showing the full frame while it flies draws the box
    # slot's texture itself (the viewer's fallback).
    #
    # `thumb_only` — the OS thumbnail is the ONLY source (video tiles:
    # no image decoder for the file, and reading it is megabytes for
    # nothing): the job fails without a read when the OS has none.
    def load_image_async(path : String, box_w : Int32? = nil,
                         box_h : Int32? = nil, thumb_only : Bool = false) : UInt64
      return 0_u64 unless textures.graphical?
      loader = @image_loader
      loader.bind(self)
      loader.submit(path, box_w, box_h, thumb_only)
      loader.poll(self)
      if box_w && box_h
        loader.box_textures[path]? || 0_u64
      else
        loader.full_textures[path]? || 0_u64
      end
    end

    # Lifecycle of a #load_image_async slot: :loading (decode in
    # flight), :ready, :failed (unreadable/undecodable — cached, no
    # retry), or :idle for a path never asked for. Box args select
    # the BOX slot; without them the FULL-FRAME slot answers when
    # the path has one (the viewer's quality), else the box slot.
    def async_image_state(path : String, box_w : Int32? = nil,
                          box_h : Int32? = nil) : Symbol
      l = @image_loader
      if box_w && box_h
        l.box_state[path]? || :idle
      elsif (st = l.full_state[path]?)
        st
      else
        l.box_state[path]? || :idle
      end
    end

    # Decoded pixel size of a ready async image (the box for
    # object-fit); nil otherwise. Same slot routing as
    # #async_image_state: with box args the BOX slot answers, without
    # them a LANDED full frame wins (the best size known for the
    # path — the intrinsic-size callers) with the box slot as the
    # in-flight fallback.
    def async_image_size(path : String, box_w : Int32? = nil,
                         box_h : Int32? = nil) : Vec2?
      l = @image_loader
      if box_w && box_h
        l.box_sizes[path]?
      else
        l.full_sizes[path]? || l.box_sizes[path]?
      end
    end

    # Release a path's #load_image_async slots — BOTH the box decode
    # and the full frame: the textures are destroyed (end-of-frame on
    # graphical backends — a quad already emitted for the current
    # frame survives the pass), the caches drop, decodes still in
    # flight are discarded on landing. The next #load_image_async
    # re-decodes from scratch. Viewers leaving their page usually
    # want #unload_full_frame_async instead (keeps the tile).
    def unload_image_async(path : String) : Nil
      @image_loader.unload(path, self)
    end

    # Release ONLY the path's full-frame (nil-box) slot — the
    # viewer-exit sweep: the tens-of-MB frame goes, the BOX slot
    # (the grid's tile) stays ready, so the grid redraws without a
    # re-decode spinner. Callers sweeping #async_full_frame_paths
    # want exactly this.
    def unload_full_frame_async(path : String) : Nil
      @image_loader.unload_full(path, self)
    end

    # Paths with a full-frame (nil-box) slot — the viewer's quality
    # decodes; box slots (image tiles) are a separate family this
    # list never mentions. A viewer-exit sweep evicts exactly these
    # (see #unload_full_frame_async).
    def async_full_frame_paths : Array(String)
      @image_loader.full_frame_paths
    end

    # Decode buffer pool statistics (diagnostics/probes):
    # {out_fresh, out_recycles, in_fresh, in_recycles} — fresh counts
    # real allocations, recycles reuse from the pool. After warm-up
    # the fresh counters stop moving.
    def async_buffer_stats : {Int32, Int32, Int32, Int32}
      l = @image_loader
      {l.out_fresh, l.out_recycles, l.in_fresh, l.in_recycles}
    end

    # Idle-eviction TTL for box-decode slots (image tiles): seconds a
    # texture may stay undrawn (no box-side #load_image_async ping)
    # before the loader unloads it; 0 disables eviction (the
    # pre-eviction forever-cache). The full-frame family has no TTL —
    # the app's #async_full_frame_paths sweep owns those. A grid
    # re-pings its visible tiles every frame, so only tiles that
    # scrolled away (or whose page stopped rendering) age out; a
    # revisit re-decodes through the cheap thumbnail paths.
    def async_image_ttl=(seconds : Float64) : Nil
      @image_loader.idle_ttl = seconds
    end

    # The IO half of the codec seam (the codec takes bytes, the caller
    # reads them); nil = unreadable file.
    private def read_image_bytes(path : String) : Bytes?
      File.open(path) { |f| f.getb_to_end } rescue nil
    end

    # Fetch-decode-upload pipeline for a REMOTE image (the egui-cr
    # counterpart apps build themselves upstream). One fetch per URL
    # for the Context's lifetime:
    #
    #   * unseen URL → starts an `Http.get` worker fiber (the bytes
    #     land between frames — see Egui::Http) and returns 0;
    #   * fetched-but-undecoded → decodes NOW (ImageCodec) and uploads
    #     through TextureRegistry#register_rgba — the GPU work stays
    #     on the frame path, never in the fetch fiber;
    #   * ready → the texture id.
    #
    # 0 means "not ready YET or failed" — `url_image_state` tells the
    # two apart (spinner vs broken placeholder).
    def load_image_url(url : String) : UInt64
      img = @url_images[url] ||= begin
        started = Http::UrlImage.new
        Http.get(url) do |result|
          if result.error
            started.error = result.error
            started.state = :failed
          elsif !result.success?
            started.error = "HTTP #{result.status}"
            started.state = :failed
          else
            started.bytes = result.body
            started.state = :fetched
          end
          request_repaint
        end
        started
      end
      if img.state == :fetched && (bytes = img.bytes)
        img.bytes = nil
        if (decoded = ImageCodec.decode(bytes)) &&
           (id = @textures.register_rgba(decoded.width, decoded.height,
             decoded.rgba)) > 0_u64
          img.texture_id = id
          img.size = Vec2.new(decoded.width.to_f64, decoded.height.to_f64)
          img.state = :ready
        else
          img.error = "undecodable image data"
          img.state = :failed
        end
      end
      img.state == :ready ? img.texture_id : 0_u64
    end

    # Lifecycle of a #load_image_url slot: :loading (fetch in flight,
    # also :fetched pre-decode — see Http::UrlImage#loading?),
    # :ready, :failed, or :idle for a URL never asked for.
    def url_image_state(url : String) : Symbol
      @url_images[url]?.try(&.state) || :idle
    end

    # Decoded pixel size of a ready URL image; nil otherwise.
    def url_image_size(url : String) : Vec2?
      if (img = @url_images[url]?) && img.state == :ready
        img.size
      end
    end

    # egui repaint scheduling: an immediate request buys two repaints so
    # frame-delayed responses settle. The backend honors this — on an
    # idle frame (no events, no request, nothing animating) it skips
    # app.update/tessellation and re-emits the last paint commands.
    def request_repaint : Nil
      @repaint_outstanding = 2
      # Retained-subtree liveness (m2-gc): a monotonic epoch — a
      # capture that requested a repaint mid-block is self-animating
      # (the block's own request is what keeps its frames coming; a
      # replay never runs it), see Ui#cached_subtree's live_until gate.
      @repaint_epoch &+= 1
      # Between frames (a PTY reader fiber, an async dialog completing)
      # the request must also WAKE the backend loop — see
      # Egui::Driver::Base.current.wake. Inside a frame the driving loop re-checks
      # needs_repaint? on its own, so the doorbell is skipped.
      unless @in_frame
        Egui::Driver::Base.current.try &.wake
      end
    end

    # The monotonic count of #request_repaint calls (see there).
    def repaint_epoch : UInt64
      @repaint_epoch
    end

    def needs_repaint? : Bool
      @repaint_outstanding > 0
    end

    # Media playback flag (video/camera — anything realtime). The
    # backend's idle gate (IDLE_NOT_FOCUSED.md) throttles UNFOCUSED
    # windows to 1 fps; a playing stream must NOT be throttled — its
    # decode pump and audio feed live in app.update, so starving the
    # frame pipeline starves playback itself. The app asserts the
    # flag every frame (idempotent, crash-safe: no begin/end pairs to
    # leak). Animations keep the old 1 Hz treatment — this flag is for
    # streams only.
    def media_active=(v : Bool) : Nil
      @media_active = v
    end

    def media_active? : Bool
      @media_active
    end

    # The keyboard focus sits on a text-input widget (Memory registers
    # text widgets every frame). Backends with a soft keyboard (Android)
    # show/hide the system IME based on this.
    def wants_text_input? : Bool
      !@memory.focused_text_input.nil?
    end

    # True while the frame is being built (begin_frame…end_frame). The
    # reactive layer uses it to skip pointless repaint requests for
    # signal writes made during update.
    def in_frame? : Bool
      @in_frame
    end

    # --- inspector / explicit widget ids -----------------------------------

    # Claim `id` for a widget created with the explicit name `name`
    # (kind is the widget class, for the error message). Ids are
    # claimed once per frame; a second claim of the same id raises —
    # explicit ids are the developer's addressing tool and must be
    # unique. Auto ids skip this (their collisions stay on the silent
    # `Memory` duplicate accounting).
    #
    # A flex measure pass runs its children BEFORE the real pass —
    # the #interact measure branch already skips its bookkeeping for
    # exactly this reason ("every flex child would look duplicated"),
    # and the claim must too, or no flex block child could hold an
    # explicit-id widget at all. The real pass claims each id once.
    def claim_widget_id(id : Id, name : String, kind : String) : Nil
      return if measuring?
      if @claimed_ids.includes?(id)
        raise DuplicateWidgetIdError.new(
          "Duplicate widget id \"#{name}\" (#{kind}) — explicit ids must be unique")
      end
      @claimed_ids.add(id)
    end

    # Runtime per-element style overrides (the inspector's Element
    # tab). The top layer of the cascade — see `Widget#effective_style`.
    def id_style_overrides : Hash(Id, Hash(String?, StyleVars))
      @id_style_overrides
    end

    # Set one per-element style key (inspector Element tab), optionally
    # scoped to an interaction state ("hover"/"active"; nil = base —
    # applies to every state unless the same layer defines a state
    # value, CSS inline-style semantics). Applies on the next frame —
    # immediate mode needs no apply step.
    def set_id_style(id : Id, key : String, value : StyleValue,
                     state : String? = nil) : Nil
      states = (@id_style_overrides[id] ||= {} of String? => StyleVars)
      (states[state] ||= StyleVars.new)[key] = value
      request_repaint
    end

    # Remove one key (nil = wipe every key of every state) from a
    # per-element override; the slot goes back to inheriting the
    # cascade. Empty bags are dropped entirely.
    def clear_id_style(id : Id, key : String? = nil,
                       state : String? = nil) : Nil
      states = @id_style_overrides[id]?
      if states && key
        if (bag = states[state]?)
          bag.delete(key)
          states.delete(state) if bag.empty?
        end
        @id_style_overrides.delete(id) if states.empty?
      else
        @id_style_overrides.delete(id)
      end
      request_repaint
    end

    # The per-element override bag for `state`: base keys with the
    # state overlay merged on top (a fresh copy — safe to mutate).
    # Nil when the id has no overrides at all.
    def id_style_state_vars(id : Id, state : String?) : StyleVars?
      return nil unless states = @id_style_overrides[id]?
      merged = StyleVars.new
      merged.merge!(states[nil]) if states[nil]?
      merged.merge!(states[state]) if state && states[state]?
      merged.empty? ? nil : merged
    end

    # Mirror of the live `Ui#style_scope` (kept equal by
    # `Ui#with_style_scope`, the only writer): lets the inspector meta
    # and paint-in-place `StyledPart`s see the scope at record/resolve
    # time, where no `Ui` is at hand. Internal.
    property current_style_scope : String? = nil

    # --- forms (validation layer) -----------------------------------------
    # `Ui#form` (and EXML `<form>`) push the form's id around their
    # subtree; the TextEdit family registers its per-frame validity
    # against `#current_form_id` there. `Form#submit_button` gates the
    # submit on the registry (DOM order: fields must render before the
    # submit button, same rule as the browser). "Attempted" — a submit
    # was blocked at least once — is sticky per form id (memory cell),
    # so required-but-untouched fields reveal their errors.

    # The innermost form id, or nil outside any form scope.
    def current_form_id : Id?
      @form_stack.last?
    end

    def push_form(id : Id) : Nil
      @form_stack.push(id)
    end

    def pop_form : Nil
      @form_stack.pop
    end

    def register_form_input(form : Id, input : Id, invalid : Bool) : Nil
      (@form_inputs[form] ||= [] of {Id, Bool}) << {input, invalid}
    end

    # This frame's {input id, invalid} registrations of `form`.
    def form_inputs(form : Id) : Array({Id, Bool})
      @form_inputs[form]? || Array({Id, Bool}).new
    end

    def form_inputs_invalid?(form : Id) : Bool
      !!(@form_inputs[form]?.try &.any? { |_id, bad| bad })
    end

    # Attempted is stored under a child seed — a form named like a
    # widget must not collide with the widget's own memory cells.
    FORM_ATTEMPT_SEED = 0xF0A7_u64

    def mark_form_attempted(form : Id) : Nil
      cell = form.child(FORM_ATTEMPT_SEED)
      @memory.use_id(cell)
      @memory.data.set_int(cell, 1)
      request_repaint
    end

    def form_attempted?(form : Id) : Bool
      cell = form.child(FORM_ATTEMPT_SEED)
      @memory.use_id(cell)
      @memory.data.get_int(cell, 0) == 1
    end

    # The inspector state (built on first enable — zero cost while
    # off). The backend drives its frame hooks; see `inspector.cr`.
    def inspector : Inspector
      @inspector ||= Inspector.new(self)
    end

    def inspector? : Inspector?
      @inspector
    end

    # The pages inspector state (see `pages_inspector.cr`) — same lazy
    # rule as #inspector; #pump_inspectors drives its panel.
    def pages_inspector : PagesInspector
      @pages_inspector ||= PagesInspector.new(self)
    end

    def pages_inspector? : PagesInspector?
      @pages_inspector
    end

    # The review inspector panel (see `review_inspector.cr`) — same lazy
    # rule as #inspector; #pump_inspectors drives its panel.
    def review_inspector : ReviewInspector
      @review_inspector ||= ReviewInspector.new(self)
    end

    def review_inspector? : ReviewInspector?
      @review_inspector
    end

    # The states inspector panel (see `state_inspector.cr`) — same lazy
    # rule; F11 / the context-menu «Inspect States» row opens it.
    def state_inspector : StateInspector
      @state_inspector ||= StateInspector.new(self)
    end

    def state_inspector? : StateInspector?
      @state_inspector
    end

    # The states panel's data: the per-frame <state-*> registry the exml
    # renderer fills in Exml::Renderer#render_routes (nil = the app
    # never rendered exml markup, the panel says so).
    def state_debug : Exml::StateDebug
      @state_debug ||= Exml::StateDebug.new
    end

    def state_debug? : Exml::StateDebug?
      @state_debug
    end

    # ── the `inspecting` debug state (Widget#inspecting?) ────────────
    #
    # A translucent blue overlay over the marked widget's drawing —
    # "подсветить где этот виджет вообще находится". Two mark sources
    # converge at #end_frame: the PERSISTENT per-id marks below (the
    # states panel's row pick — the widget lights up every frame until
    # another pick replaces it) and the per-frame flags Ui#add
    # collected from widgets built with `.inspecting = true`.

    # Mark `id` as inspecting, REPLACING any previous mark (the states
    # panel's one-pick-at-a-time semantics). Repaints: the overlay
    # paints at this frame's end over the widget's last-known rect.
    def set_inspecting(id : Id) : Nil
      @inspecting.clear
      @inspecting_elements.clear
      @inspecting << id.value
      request_repaint
    end

    # The element-string twin (the states panel's row pick): `element`
    # is a markup element's path or id= — resolved at paint time
    # against the element's recorded REGION (Exml::StateDebug#
    # element_rects — containers included) with the widget-id fallback
    # (Memory#widget_rects — for id'd widgets).
    def set_inspecting_element(element : String) : Nil
      @inspecting.clear
      @inspecting_elements.clear
      @inspecting_elements << element
      request_repaint
    end

    # Drop every persistent inspecting mark (nil-safe).
    def clear_inspecting : Nil
      return if @inspecting.empty? && @inspecting_elements.empty?
      @inspecting.clear
      @inspecting_elements.clear
      request_repaint
    end

    # Does `id` carry the persistent inspecting mark?
    def inspecting?(id : Id) : Bool
      @inspecting.includes?(id.value)
    end

    # Does `element` (a markup path / id= string) carry the persistent
    # element mark? See #set_inspecting_element.
    def inspecting_element?(element : String) : Bool
      @inspecting_elements.includes?(element)
    end

    # Ui#add's funnel for per-frame widget flags — internal (set the
    # flag on the widget itself, Widget#inspecting?).
    def mark_frame_inspecting(id : Id) : Nil
      @frame_inspecting << id.value
    end

    # The overlay pass itself: after ALL app content (the deferred
    # central panel included — same rule as the inspector overlays), a
    # translucent blue rect over every marked widget. Rides z=60 —
    # above app windows (z=50), below the debug panels (z=98): the
    # tool that turned the mark on is never covered by it. A mark with
    # no THIS-frame rect (the widget left — a state gate closed over
    # it) paints nothing — no stale ghost box — but the mark survives
    # for when the element reappears.
    INSPECTING_Z      = 60
    INSPECTING_FILL   = Color32.rgba(86, 156, 255, 72)
    INSPECTING_STROKE = Color32.rgba(86, 156, 255, 208)

    private def paint_inspecting_overlays : Nil
      return if @inspecting.empty? && @frame_inspecting.empty? &&
                @inspecting_elements.empty?
      p = @painter
      prev_layer = p.layer
      prev_clip = p.clip
      p.layer = INSPECTING_Z
      p.clip = @input.screen_rect
      @inspecting.each do |v|
        next unless rect = @memory.widget_rects[Id.new(v)]?
        paint_inspecting_rect(p, rect)
      end
      @inspecting_elements.each do |s|
        # The element's region first (containers), the widget-id
        # fallback second (elements that ARE id'd widgets).
        rect = @state_debug.try(&.element_rects[s]?) ||
               @memory.widget_rects[Id.from(s)]?
        paint_inspecting_rect(p, rect) if rect
      end
      @frame_inspecting.each do |v|
        next if @inspecting.includes?(v)
        next unless rect = @memory.widget_rects[Id.new(v)]?
        paint_inspecting_rect(p, rect)
      end
      p.layer = prev_layer
      p.clip = prev_clip
    end

    private def paint_inspecting_rect(p : Painter, rect : Rect) : Nil
      p.rect(rect, 3.0, INSPECTING_FILL,
        stroke_color: INSPECTING_STROKE, stroke_width: 1.0)
    end

    # The drivers' pre-update inspector pump (was
    # `ctx.inspector.before_update`): every enabled inspector panel
    # bites #available_rect first — before the window chrome and the
    # app's own panels — in registry order (the element inspector's
    # right column before the pages sidebar). The panels render while
    # the visible screen is still the whole WINDOW zone (their own
    # inline popups are constrained by the window, not by the app).
    def pump_inspectors : Nil
      return unless @inspector_enabled
      # The panels bite from the WINDOW zone: inside a frame begin_frame
      # already left it there and nothing runs in between; an
      # out-of-frame pump (a spec's teardown closing a panel) must not
      # read the stale shrunken #available_rect of the last frame.
      @available_rect = @window_screen.rect
      @inspector.try &.before_update
      @pages_inspector.try &.before_update
      @state_inspector.try &.before_update
      @review_inspector.try &.before_update
      # Capture the app's screen AFTER the panels bit: the remainder
      # is what the app (and its modal overlays) owns this frame.
      carve_inspector_chrome
    end

    # The two window zones, settled once the inspector panels have
    # bitten theirs: what they left of #available_rect is the APP's
    # screen (#app_screen_rect), and the window minus that is their
    # footprint — carved into #visible_screen as its chrome. From here
    # to the end of the frame every screen-anchored thing the app does
    # (popups, tooltips, position:fixed/absolute, vw/vh, edge
    # gestures) resolves against the app's screen; the chrome's own
    # rendering opts back into the window zone through
    # #with_chrome_screen. Steady state reuses last frame's transform
    # object (m2-gc): a new one only when a panel opens, closes,
    # re-docks or the window changes.
    private def carve_inspector_chrome : Nil
      win = @window_screen.rect
      app = @available_rect
      chrome = SafeArea.new(
        top: {app.min.y - win.min.y, 0.0}.max,
        right: {win.max.x - app.max.x, 0.0}.max,
        bottom: {win.max.y - app.max.y, 0.0}.max,
        left: {app.min.x - win.min.x, 0.0}.max)
      @app_screen_rect = app
      @visible_screen = if (vs = @app_screen) &&
                           vs.screen_rect == @window_screen.screen_rect &&
                           vs.insets == @window_screen.insets && vs.chrome == chrome
        vs
      else
        @app_screen = @window_screen.with_chrome(chrome)
      end
    end

    # Scope for the DEBUG CHROME's own rendering — the inspectors'
    # popups, menus and overlays (Context#end_frame runs them after the
    # whole app, i.e. after the chrome was carved). Inside the block
    # the visible screen is the whole window zone again: a panel's
    # dock menu anchors to the panel's corner and is constrained by
    # the real window, never shoved into the app's column. Internal.
    def with_chrome_screen(&block : -> Nil) : Nil
      prev = @visible_screen
      @visible_screen = @window_screen
      begin
        yield
      ensure
        @visible_screen = prev
      end
    end

    # The SUM of every open inspector panel's footprint along its dock
    # axis — what a FORCED (device-emulated) window grows by, so the
    # app area keeps the mode's true size with any mix of panels open.
    # Synced from BaseInspector#before_update every frame; Internal.
    def sync_inspector_chrome : Nil
      return unless @inspector_enabled
      w = 0.0
      h = 0.0
      each_inspector do |i|
        next unless i.open?
        if i.dock == :right
          w += i.panel_width
        else
          h += i.panel_height
        end
      end
      Display.chrome_width = w
      Display.chrome_height = h
    end

    private def each_inspector(& : BaseInspector ->) : Nil
      @inspector.try { |i| yield i }
      @pages_inspector.try { |i| yield i }
      @state_inspector.try { |i| yield i }
      @review_inspector.try { |i| yield i }
    end

    # Touch-first input (phone/tablet) — flips the stylesheet's
    # `(pointer: coarse)` / `(hover: none)` media rules. Sticky:
    # a desktop pointer after a touch does not un-coarse the device.
    # The manual write latches the touch flag (the recomputation in
    # #begin_frame must not undo it); the effective value also
    # includes the emulated device class (Display#touch_first?).
    def pointer_coarse=(coarse : Bool) : Nil
      @touch_seen = coarse
      @theme.sheet.pointer_coarse = coarse
    end

    def pointer_coarse? : Bool
      @theme.sheet.pointer_coarse?
    end

    def inspector_enabled? : Bool
      @inspector_enabled
    end

    # Enable/disable the inspector at runtime (`Sokol.run(…,
    # inspector: :on)` flips this on before the first frame).
    def inspector_enabled=(flag : Bool) : Bool
      insp = inspector # build the state object
      @inspector_enabled = flag
      # Arming the metadata flow rides the switch: `enabled = true` is
      # the specs' contract (they read meta_values right after), so
      # recording follows it here; the lazy-record guard in
      # Inspector#record_meta still skips closed panels unless the
      # F12/pick flow needs them. Drivers and Capybara turn recording
      # OFF separately for production-shaped frames (the sokol :hidden
      # gate, Capybara's blanket enable).
      insp.recording = flag
      # Disabling stops the inspector's frame hooks, so its chrome
      # footprint would go stale on a forced window — drop it here, and
      # give the app the whole window back at once (the next pump would
      # not run to un-carve it).
      unless flag
        Display.chrome_width = 0.0
        Display.chrome_height = 0.0
        @visible_screen = @window_screen
      end
      request_repaint
      flag
    end

    # The widget currently running through `Ui#add` (set there, read
    # by #interact for inspector meta recording). Internal.
    def current_widget : Widget?
      @current_widget
    end

    def current_widget=(widget : Widget?) : Widget?
      @current_widget = widget
    end

    # Run the block with `widget` as the `current_widget` — the manual
    # twin of what `Ui#add` does around `widget.ui`. Paint-in-place
    # sites (menu rows, title-bar tab cards) wrap their direct
    # `#interact` calls in this so the inspector records meta for them;
    # with the inspector off it is a plain `yield` (zero cost).
    def with_inspector_widget(widget : Widget, & : -> _)
      if @inspector_enabled
        parent = @current_widget
        @current_widget = widget
        begin
          yield
        ensure
          @current_widget = parent
        end
      else
        yield
      end
    end

    # Did the app open a popup this frame (its own context menu)? The
    # inspector pick menu yields to app menus. Internal.
    def popup_opened_this_frame? : Bool
      @popup_opened_this_frame
    end

    # --- containers --------------------------------------------------------

    # A titled, movable, resizable window. egui order preserved:
    # reserve the background slot, interact with the title bar (drag →
    # Areas state moves the window; click/hover → bring to top), build
    # contents, back-fill the frame, title.
    WINDOW_MIN_SIZE = Vec2.new(120.0, 80.0)

    # The Win11 embedded-window caption band in the DARK palette — a
    # step BELOW the #202020 body (WindowFrame::Windows::BG), so the
    # frame is always darker than the window it frames (the light
    # palette gets that from #D6D6D6 over #F3F3F3 already).
    CAPTION_DARK = Color32.new(0x16, 0x16, 0x16, 255) # #161616

    # Upstream `Area` defaults to `constrain: true`: floating regions
    # never exceed the screen and are shifted back inside it
    # (`Context::constrain_window_rect_to_area`, area.rs). The width is
    # capped at the screen width, floored at `min_width` (the parent
    # widget for anchored popups — the floor wins, so a popup at the
    # right edge shifts left instead of shrinking below its parent),
    # then the position is clamped so the rect stays inside. Frames
    # without a screen (headless specs with a zero `screen_rect`) skip
    # the constraint.
    private def constrain_floating(pos : Pos2, size : Vec2,
                                   min_width : Float64? = nil,
                                   constrain_y : Bool = false) : {Pos2, Vec2}
      screen = @visible_screen.rect
      return {pos, size} if screen.width <= 0.0
      w = {size.x, screen.width}.min
      w = {w, min_width.not_nil!}.max if min_width
      x = pos.x.clamp(screen.left, {screen.right - w, screen.left}.max)
      y = constrain_y ?
        pos.y.clamp(screen.top, {screen.bottom - size.y, screen.top}.max) : pos.y
      {Pos2.new(x, y), Vec2.new(w, size.y)}
    end

    def window(title : String, default_pos : Pos2 = Pos2.new(24.0, 24.0),
               width : Float64 = 380.0, &block : Ui ->) : Nil
      # Id мемоизированы по заголовку (m2-gc): заголовки окон — константы
      # приложения, Id детерминирован байтами строки.
      win_id, grip_id = (@window_ids[title]? ||
        (@window_ids[title] = {Id.from("window/#{title}"),
                               Id.from("window/#{title}/resize_grip")}))
      layer = LayerId.new(Order::Middle, win_id)
      pad = style.spacing.window_padding
      title_size = style.title_font_size || (style.font_size * 1.1)
      # Keep the caption on the whole-pixel grid (a fractional band
      # height pushes every widget inside off the grid too).
      title_h = (title_size + style.title_padding).round

      pos = @memory.areas.pos_for(win_id, default_pos)
      size = @memory.layer_sizes[win_id]? || Vec2.new(width, 160.0)
      # Upstream `Window` + `Resize`: while never resized the window
      # auto-fits its contents (unbounded height); once the user drags
      # the grip the size is fixed and overflowing content is clipped
      # to the window rect.
      fixed = @memory.fixed_size_layers.includes?(win_id)

      # Title bar: drag moves the window, interaction brings it to top.
      title_rect = Rect.from_min_size(pos, Vec2.new(size.x, title_h))
      title_id = win_id.child(0_u64)
      title_resp = interact(title_id, title_rect, Sense.click_and_drag, layer)
      if title_resp.dragged?
        @memory.areas.move_by(win_id, title_resp.drag_delta)
        pos = @memory.areas.pos_for(win_id, default_pos)
      end
      if title_resp.hovered? || title_resp.pressed? || title_resp.dragged?
        @memory.areas.bring_to_top(layer)
      end

      # Constrain to the screen: the width never exceeds it, the
      # position shifts so the rect stays inside — a window can't be
      # dragged or sized off-screen.
      pos, size = constrain_floating(pos, size, WINDOW_MIN_SIZE.x, fixed)
      @memory.areas.set_pos(win_id, pos)
      content_min = pos + Vec2.new(pad.x, title_h + pad.y)
      # Auto-fit windows stop at the visible screen bottom (upstream
      # `Resize` max_size): content taller than the screen must live
      # inside a ScrollArea — not be painted past the edge where it
      # can't be reached. Dragging the window up moves the clip with
      # it, so unscrolled overflow stays reachable exactly as before.
      screen = @visible_screen.rect
      if fixed
        clip = Rect.from_min_size(pos, size)
        content_h = {size.y - title_h - 2 * pad.y, 1.0}.max
      elsif screen.height > 0.0
        auto_h = {screen.bottom - content_min.y - pad.y, 100.0}.max
        clip = Rect.from_min_size(pos,
          Vec2.new(size.x, auto_h + title_h + pad.y))
        content_h = auto_h
      else
        clip = Rect.from_min_size(pos, Vec2.new(size.x, 1e6))
        content_h = 1e6
      end
      content_size = Vec2.new(size.x - 2 * pad.x, content_h)

      # The window borrows the painter: save the caller's layer/clip and
      # restore them on exit (see #popup) — content painted after the
      # window in the same host keeps the host's state.
      prev_layer = @painter.layer
      prev_clip = @painter.clip
      @painter.layer = Order::Middle
      bg_index = @painter.add_noop
      @painter.clip = clip
      # Пул регионов (m2-gc): Ui окна живёт только блок + расчёт внешнего
      # габарита (min_rect после блока) — release сразу после чтения.
      win_pool = ui_pool
      ui = win_pool.get
      ui.reset(self, win_id, Rect.from_min_size(content_min, content_size))
      ui.layer = layer
      # Interaction stays inside the window's horizontal extent while
      # auto-fitting (the height caps at the screen bottom — see the
      # clip above); a fixed-size window clips to its rect on both axes.
      ui.clip = clip
      outer = nil
      begin
        yield ui
        outer = fixed ? Rect.from_min_size(pos, size) : Rect.new(
          pos,
          Pos2.new({ui.min_rect.right + pad.x, pos.x + size.x}.max,
            ui.min_rect.bottom + pad.y))
      ensure
        win_pool.release(ui)
      end
      outer = outer.not_nil!

      # Resize grip: drag the bottom-right corner (upstream `Resize`
      # wired into `Window`); size persists in Memory#layer_sizes, and
      # from the first drag on the window keeps a fixed, clipped size.
      grip_size = 12.0
      grip = Rect.from_min_size(
        Pos2.new(outer.max.x - grip_size, outer.max.y - grip_size),
        Vec2.new(grip_size, grip_size))
      grip_resp = interact(grip_id, grip, Sense.drag, layer)
      grip_resp.on_hover_and_drag_cursor(CursorIcon::NwseResize)
      if grip_resp.dragged?
        @memory.fixed_size_layers.add(win_id)
        size = size + grip_resp.drag_delta
        size = Vec2.new({size.x, WINDOW_MIN_SIZE.x}.max,
          {size.y, WINDOW_MIN_SIZE.y}.max)
        # Never past the visible screen edges (upstream `Resize`
        # max_size).
        screen = @visible_screen.rect
        if screen.width > 0.0
          size = size.min(Vec2.new(screen.right - pos.x, screen.bottom - pos.y))
        end
        outer = Rect.new(outer.min, outer.min + size)
      end
      @memory.layer_sizes[win_id] = outer.size

      @painter.clip = outer
      @painter.set(bg_index,
        RectCmd.new(outer, outer, style.visuals.window_rounding,
          style.visuals.window_fill,
          style.visuals.window_stroke, 1.0))
      # Title bar: by default the window fill itself (a flat bar); a
      # themed fill (classic navy Win95 bar) paints over it, still
      # under the title text. Inset INSIDE the frame's stroke ring
      # (the stroke draws inward from the window edge) so the band
      # never covers the border — without this the caption wiped the
      # top rim and read as a separate area pasted over the frame.
      band_stroke = 1.0 # the frame RectCmd's stroke width above
      @painter.rect(Rect.from_min_size(
        Pos2.new(pos.x + band_stroke, pos.y + band_stroke),
        Vec2.new(outer.width - 2 * band_stroke, title_h - band_stroke)),
        rounding: {style.visuals.window_rounding - band_stroke, 0.0}.max,
        fill: style.visuals.title_bar_fill)
      # Title text: centered when the theme asks (the default; a
      # classic left-inset title sets title_centered = false); the
      # centered x is floored at the pad inset so a title wider than
      # the window never slides past the left edge.
      title_x = pos.x + pad.x
      if style.title_centered
        title_w = @fonts.measure(title, title_size).x
        title_x = pos.x + {(outer.width - title_w) / 2.0, pad.x}.max
      end
      @painter.text(Pos2.new(title_x, pos.y + title_h / 2.0),
        title, title_size, style.visuals.title_color)
      # Grip: two small diagonal marks.
      (1..2).each do |i|
        o = grip_size - 4.0 * i
        @painter.line(
          Pos2.new(grip.max.x - o, grip.max.y - 4.0),
          Pos2.new(grip.max.x - 4.0, grip.max.y - o),
          2.0, style.visuals.separator_color)
      end
      @painter.layer = prev_layer
      @painter.clip = prev_clip
    end

    # egui `Area` (containers/area.rs) — an explicit positioned region
    # in its own Middle layer: the building block window/popup are made
    # of, exposed for custom floating content. Position persists in
    # Areas (bring-to-top on interaction, like a window without chrome).
    def area(id : String, default_pos : Pos2 = Pos2.zero,
             width : Float64 = 300.0, &block : Ui ->) : Nil
      area_id = Id.from("area/#{id}")
      layer = LayerId.new(Order::Middle, area_id)
      pos = @memory.areas.pos_for(area_id, default_pos)
      # Constrain to the screen like a window (upstream `Area`
      # constrain: true).
      pos, constrained = constrain_floating(pos, Vec2.new(width, 0.0))
      width = constrained.x
      @memory.areas.set_pos(area_id, pos)

      probe = Rect.from_min_size(pos, Vec2.new(width, 1.0))
      probe_resp = interact(area_id.child(0_u64), probe, Sense.click, layer)
      @memory.areas.bring_to_top(layer) if probe_resp.hovered? || probe_resp.pressed?

      # Like #popup: borrow the painter, restore the caller's layer/clip
      # on exit (an area declared inside another floating layer must not
      # demote the content painted after it).
      prev_layer = @painter.layer
      prev_clip = @painter.clip
      @painter.layer = Order::Middle
      @painter.clip = Rect.from_min_size(pos, Vec2.new(width, 1e6))
      ui = Ui.new(self, area_id,
        Rect.from_min_size(pos, Vec2.new(width, 1e6)))
      ui.layer = layer
      yield ui

      @painter.layer = prev_layer
      @painter.clip = prev_clip
    end

    # egui popup (containers/popup.rs): rides the Foreground layer,
    # closes when a click lands outside it (Memory#end_frame). `pad`
    # overrides the frame's inner padding (menus pass a zero vertical
    # pad so the frame hugs the first/last item). `style_class` names
    # an ecss class the FRAME reads (menus pass "menu.popup"):
    # `background`, `stroke` + `stroke_width`, `rounding` and
    # `shadow.*` (a CSS box-shadow under the frame); nil keeps the
    # Visuals frame (window_fill/window_stroke, 4pt rounding).
    # Dropdown anchor (upstream `popup::above_or_below`): the popup
    # opens below `button`, but flips above it when the button sits too
    # close to the screen's bottom for the popup's last measured height
    # (`Memory#layer_sizes`). The very first frame always opens below —
    # `#popup` measures the content, and from the next frame on the
    # side is re-picked every frame, so a button that moves (scroll,
    # window drag) flips back and forth as space allows.
    def dropdown_anchor(id : String, button : Rect) : Pos2
      height = @memory.layer_sizes[Id.from("popup/#{id}")]?.try(&.y) || 0.0
      screen = @visible_screen.rect
      return Pos2.new(button.left, button.bottom) if height <= 0.0 ||
                                                     screen.width <= 0.0
      space_below = screen.bottom - button.bottom
      space_above = button.top - screen.top
      if height > space_below && height <= space_above
        Pos2.new(button.left, button.top - height)
      else
        Pos2.new(button.left, button.bottom)
      end
    end

    def popup(id : String, anchor : Pos2, width : Float64 = 220.0,
              pad : Vec2? = nil, min_width : Float64? = nil,
              style_class : String? = nil, &block : Ui ->) : Nil
      pop_id = Id.from("popup/#{id}")
      return unless @memory.open_popups.includes?(pop_id)

      # Snap to last frame's measured size (like #modal): menus size
      # themselves from their items' natural widths (via Ui#min_rect),
      # so frame one opens at `width`, later frames hug the content.
      measured = @memory.layer_sizes[pop_id]?
      width = measured.try(&.x) || width

      # Keep inside the screen (upstream `Area` constrain): floor at the
      # parent widget's width (`min_width`, e.g. the ComboBox button) so
      # the popup is never narrower than what opened it, then shift the
      # anchor so the rect stays visible on BOTH axes — a popup at the
      # right edge opens fully visible, and one measured taller than the
      # window (frame two, once the height is known) parks at the
      # window's top edge instead of painting past its bottom.
      anchor, constrained = constrain_floating(anchor,
        Vec2.new(width, measured.try(&.y) || 0.0), min_width,
        constrain_y: true)
      width = constrained.x

      pad ||= style.spacing.window_padding

      # The popup borrows the painter: save the caller's layer/clip and
      # restore them on exit. Hardcoding Background here dropped
      # everything painted AFTER the popup in the same host (a wizard's
      # footer inside an embedded_window rides Foreground) below the
      # host's own fill — and the infinite clip let later content
      # (shadows, overflow) paint past the host's viewport.
      prev_layer = @painter.layer
      prev_clip = @painter.clip
      # A nested popup rides one NOTCH above its opener: one opened from
      # background/window content (z=0/50) stays at POPUP_LAYER_Z as
      # before, one opened from a modal/embedded window (99) or from
      # another popup lands at 100 — paint order AND hit-tests (they
      # follow z, see Memory#interact) put it above the opener right
      # away, with no insertion-order tricks.
      z = {prev_layer + 1, POPUP_LAYER_Z}.max.clamp(0, MAX_LAYER_Z)
      @painter.layer = z
      # The shadow slot goes under the frame slot: an outset box-shadow
      # paints beneath its box (CSS paint order).
      shadow_index = @painter.add_noop
      bg_index = @painter.add_noop
      @painter.clip = Rect.from_min_size(anchor, Vec2.new(width, 1e6))
      ui = Ui.new(self, pop_id,
        Rect.from_min_size(anchor + Vec2.new(pad.x, pad.y),
          Vec2.new(width - 2 * pad.x, 1e6)))
      ui.layer = LayerId.new(Order::Foreground, pop_id, z)
      clip_from = {@painter.commands.size, @painter.layer}
      yield ui

      outer = Rect.new(
        anchor,
        Pos2.new(ui.min_rect.right + pad.x, ui.min_rect.bottom + pad.y))
      # Memory keeps the NATURAL measured size: dropdown_anchor's
      # above/below flip needs the unclamped height to pick the roomier
      # side next frame. What gets painted and hit-tested is the frame
      # clamped to the window — the engine-level overflow rule: a popup
      # never paints past the window edge, the same two-axis clamp
      # tooltips and modals already live under.
      @memory.layer_sizes[pop_id] = outer.size
      screen = @visible_screen.rect
      outer = outer.intersect(screen) if screen.height > 0.0
      @memory.popup_rects[pop_id] = outer
      @painter.clip = outer
      # The frame: class-styled when `style_class` was given (each key
      # falls back to the Visuals frame, so an unset class renders
      # exactly the legacy popup), the Visuals frame otherwise.
      vars = style_class ? stylesheet.resolve(style_class) : nil
      fill = vars.try(&.color?("background")) || style.visuals.window_fill
      stroke = vars.try(&.color?("stroke")) || style.visuals.window_stroke
      stroke_w = vars.try(&.f64?("stroke_width")) || 1.0
      # Per-side borders (`stroke_width.top: 0` …) win over the uniform
      # pair when any per-side key is set.
      sides = vars.try(&.stroke_sides?(style.visuals.window_stroke, 1.0))
      # stroke_width 0 means NO border (CSS border-width: 0); the
      # shadow radius follows the frame's.
      stroke = nil if stroke_w <= 0.0
      rounding = vars.try(&.rounding_px("rounding", outer, 4.0)) || 4.0
      # Per-corner rounding (CSS `border-radius: a b c d`) rides the
      # same key; the shadow below keeps the scalar (largest corner).
      corners = vars.try(&.rounding_corners?("rounding", outer))
      @painter.set(bg_index,
        RectCmd.new(outer, outer, rounding, fill, stroke, stroke_w,
          stroke_sides: sides, corners: corners))
      if (spec = vars.try(&.shadow?)) && !spec.inset?
        # Wide clip: the shadow bleeds past the frame's own rect, and
        # the popup rides the Foreground layer anyway (no host viewport
        # to respect).
        wide = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
        @painter.set(shadow_index,
          ShadowCmd.new(wide, outer, rounding, spec.blur, spec.spread,
            spec.offset, spec.color, false))
      end
      # The popup frame's rounded corners clip its content (menus,
      # combo lists — the same engine-level rule as Ui#box).
      radii = corners || CornerRadii.uniform(rounding)
      @painter.clip_apply(clip_from, outer, radii) if radii.max > 0.0
      @painter.layer = prev_layer
      @painter.clip = prev_clip
    end

    def popup_open?(id : String) : Bool
      # Id мемоизирован по строке (m2-gc): Id.from("popup/#{id}")
      # собирался заново на каждый вызов — Label#paint_cache_key спрашивает
      # про контекст-меню каждый кадр (hit-путь реплея). Id детерминирован
      # байтами строки, кэш возвращает тот же Id.
      pid = (@popup_id_cache[id]? || (@popup_id_cache[id] = Id.from("popup/#{id}")))
      @memory.open_popups.includes?(pid)
    end

    # Context-menu twin of #popup_open? for the per-frame key path: the
    # widget's own Id in, the popup Id out — no "context_menu_#{…}"
    # string is built at all (m2-gc: pooled Label/RichLabel objects
    # rotate between widgets, so a per-OBJECT string memo missed every
    # frame; the Id memo lives here, keyed by the widget id value —
    # the string is paid once per widget, on the first lookup).
    def context_menu_popup_open?(id : Id) : Bool
      pid = (@context_menu_popup_ids[id.value]? ||
             (@context_menu_popup_ids[id.value] =
               Id.from("popup/context_menu_#{id.value}")))
      @memory.open_popups.includes?(pid)
    end

    def open_popup(id : String) : Nil
      @popup_opened_this_frame = true
      @memory.open_popup(Id.from("popup/#{id}"))
      request_repaint
    end

    def close_popup(id : String) : Nil
      @memory.close_popup(Id.from("popup/#{id}"))
      request_repaint
    end

    # egui modal (containers/modal.rs): dims the screen and blocks all
    # interaction below the Foreground layer (Memory#mark_modal).
    #
    # Windows 11 CONTENT-dialog look (no caption bar, no close button —
    # like the Settings/Explorer dialogs), TWO zones: the h1 title and
    # the caller's content as ONE block on the plain window fill, and a
    # raised footer band at most a quarter of the dialog tall carrying
    # the buttons as an equal-width stretched row. Returns the label of
    # the footer button clicked this frame (nil otherwise); `title:`
    # nil skips the h1, an empty `buttons` array skips the footer.
    # `on_scrim_click:` fires on a click on the dimmed area OUTSIDE the
    # card (modal pages use it as their "back" — the scrim IS the back
    # button; the card's own widgets are hit-tested above it).
    def modal(id : String = "modal", width : Float64 = 480.0,
              title : String? = nil, buttons : Array(String) = [] of String,
              on_scrim_click : (-> Nil)? = nil,
              &block : Ui ->) : String?
      @memory.mark_modal
      modal_id = Id.from("modal/#{id}")
      layer = LayerId.new(Order::Foreground, modal_id)
      # The APP's screen — the window minus any open inspector panel
      # (like Dialog / BottomSheet): the scrim and the card never cover
      # the debug panels, which stay clickable on their Foreground-order
      # layer (BaseInspector#layer).
      screen = @app_screen_rect
      v = style.visuals
      pad = style.spacing.window_padding
      h1_pt = 24.0    # h1 title size
      h1_line = 32.0  # h1 line box
      min_h = 220.0
      btn_h = 40.0    # footer button height
      btn_pad = 12.0  # footer vertical padding
      footer_h = buttons.empty? ? 0.0 : btn_h + 2 * btn_pad

      # The footer band fill: window_fill raised toward the text color
      # — the second zone's background, the visual split of the dialog.
      wf, t = v.window_fill, v.text_color
      f = 0.06
      footer_fill = Color32.rgba(
        (wf.r.to_i + (t.r.to_i - wf.r.to_i) * f).round.to_i,
        (wf.g.to_i + (t.g.to_i - wf.g.to_i) * f).round.to_i,
        (wf.b.to_i + (t.b.to_i - wf.b.to_i) * f).round.to_i, wf.a)

      # Never wider than the screen (upstream `Area` constrain).
      width = {width, screen.width}.min if screen.width > 0.0

      # The modal borrows the painter: save the caller's layer/clip and
      # restore them on exit (see #popup).
      prev_layer = @painter.layer
      prev_clip = @painter.clip

      # Dim everything below (theme-driven scrim — `Visuals#modal_dim`).
      @painter.layer = Order::Foreground
      @painter.clip = screen
      @painter.rect(screen, 0.0, v.modal_dim)

      # The scrim as a click target ("click outside to dismiss") —
      # declared BEFORE the card content, so the card's widgets are
      # hit-tested above it in the same Foreground layer.
      if on_scrim_click
        scrim = interact(Id.from("modal/#{id}/scrim"), screen,
          Sense::Click, layer, screen)
        if scrim.clicked?
          on_scrim_click.call
          request_repaint
        end
      end

      # Center using last frame's size.
      prev_size = @memory.layer_sizes[modal_id]? ||
        Vec2.new(width, {min_h, footer_h * 4.0}.max)
      pos = Pos2.new(screen.center.x - prev_size.x / 2.0,
        screen.center.y - prev_size.y / 2.0)

      # The card itself as a click claim, ABOVE the scrim (registered
      # later in the same layer): a click on blank card space dies on
      # the card instead of popping through to the scrim's "back".
      if on_scrim_click
        card_rect = Rect.from_min_size(pos, prev_size)
        interact(Id.from("modal/#{id}/card"), card_rect,
          Sense::Click, layer, card_rect)
      end

      # The dialog shell is back-painted at the end (bg_index below);
      # the stroke is window_stroke at low alpha — a full-strength
      # outline reads too harsh against the dialog fill.
      bg_index = @painter.add_noop
      @painter.clip = Rect.from_min_size(pos, Vec2.new(width, 1e6))

      # --- zone 1: h1 + the caller's content, one block ----------------
      @painter.text(Pos2.new(pos.x + pad.x, pos.y + pad.y + h1_line / 2.0),
        title, h1_pt, v.title_color) if title
      content_min = pos + Vec2.new(pad.x,
        pad.y + (title ? h1_line + 12.0 : 0.0))
      ui = Ui.new(self, modal_id,
        Rect.from_min_size(content_min, Vec2.new(width - 2 * pad.x, 1e6)))
      ui.layer = layer
      @painter.clip = Rect.from_min_size(pos, Vec2.new(width, 1e6))
      # A card taller than the screen pushes its footer (the buttons)
      # below the edge — nothing to click, a trap dialog. The card is
      # measured on the frame it first overflows; from the next frame
      # the body renders in a scroll_area with the leftover height and
      # the footer stays on screen (a plain dialog never enters this
      # path — identical layout; the one-frame settle matches the
      # centering's own, see prev_size above). In scroll mode the card
      # sits exactly AT the cap, so the test is "at or over", not
      # "over" — a strict `>` would flip back to plain next frame and
      # oscillate (overflow → scroll → overflow…).
      card_max_h = {screen.height - 2.0 * pad.y, min_h}.max
      title_h = title ? h1_line + 12.0 : 0.0
      body_max_h = {card_max_h - 2.0 * pad.y - title_h - footer_h, 80.0}.max
      if (@memory.layer_sizes[modal_id]?.try(&.y) || 0.0) >= card_max_h - 0.5
        ui.scroll_area(max_height: body_max_h, &block)
      else
        yield ui
      end

      # --- zone 2: the raised footer band with the buttons ------------
      clicked = nil
      outer_h = {ui.min_rect.bottom + pad.y - pos.y + footer_h,
        min_h, footer_h * 4.0}.max # footer never exceeds 25% of the dialog
      outer = Rect.new(pos,
        Pos2.new({ui.min_rect.right + pad.x, pos.x + width}.max,
          pos.y + outer_h))
      if footer_h > 0.0
        footer_top = outer.bottom - footer_h
        # bottom corners rounded like the shell, top edge squared: the
        # rounded band is drawn 8pt past the seam, a square patch then
        # fills its top rounding back to a straight edge
        @painter.clip = outer
        @painter.rect(Rect.from_min_size(
          Pos2.new(pos.x, footer_top - 8.0),
          Vec2.new(width, footer_h + 8.0)), 8.0, footer_fill, nil, 0.0)
        @painter.rect(Rect.from_min_size(
          Pos2.new(pos.x, footer_top - 1.0), Vec2.new(width, 2.0)),
          0.0, footer_fill, nil, 0.0)

        # buttons as an equal-width stretched row (block, not inline)
        n = buttons.size
        gap = style.spacing.item_spacing.x
        bw = (width - 2 * pad.x - (n - 1) * gap) / n
        row = Ui.new(self, Id.from("modal/#{id}/footer"),
          Rect.from_min_size(
            Pos2.new(pos.x + pad.x, footer_top + btn_pad),
            Vec2.new(width - 2 * pad.x, btn_h)),
          layout: Layout.left_to_right)
        row.layer = layer
        buttons.each do |label|
          resp = row.add(Button.new(label)
            .min_size(Vec2.new(bw, btn_h)))
          clicked = label if resp.clicked?
        end
      end

      @memory.layer_sizes[modal_id] = outer.size
      @painter.clip = outer
      @painter.set(bg_index,
        RectCmd.new(outer, outer, 8.0, v.window_fill,
          Color32.rgba(v.window_stroke.r, v.window_stroke.g,
            v.window_stroke.b, 90),
          1.0))
      @painter.layer = prev_layer
      @painter.clip = prev_clip
      clicked
    end

    # An embedded window — a MODAL window with chrome: what #modal is for
    # content dialogs, this is for an app's dialog WINDOWS (Settings,
    # Theme…): it blocks interaction below the Foreground layer
    # (Memory#mark_modal) while floating as a titled, DRAGGABLE window
    # with a ✕ — the caller keeps the open flag and drops it when this
    # returns true.
    #
    # Centered on the measured size every frame until the user drags the
    # window (the very first frame of a session uses a height estimate,
    # so the card settles once when its content is first measured),
    # auto-fits its content like #window without a resize grip (dialogs
    # are content-sized), stays on screen (#constrain_floating — the top
    # never goes above the screen, so a dialog taller than the screen
    # pins at the top). `title:` nil drops the title bar down to a slim
    # drag handle.
    #
    # Unlike #modal there is NO scrim: the background behind the window
    # is neither dimmed nor a click target. Returns true the frame the
    # user asked to close it — the ✕ ONLY (no scrim click, no Escape).
    #
    # `frame: :win11` swaps the chrome to a MINIATURE of the app's own
    # Windows 11 window (WindowFrame::Windows), 1:1: the #202020 dark /
    # #D6D6D6-over-#F3F3F3 light palettes, a 32pt caption with a 14pt
    # title at the 16pt inset, a 46×32 close button flush to the
    # corner with the Segoe-Fluent 1px glyph and the system-red hover
    # (#C42B1C) / press (#B3271E), and the 1px rim (#3A3A3A / #BEBEBE)
    # at 8px rounding. What Egui::EmbeddedWindow uses.
    def embedded_window(id : String, title : String? = nil,
                        width : Float64 = 460.0,
                        frame : Symbol = :classic,
                        &block : Ui ->) : Bool
      @memory.mark_modal
      win_id = Id.from("embedded/#{id}")
      card_id = Id.from("embedded/#{id}/card")
      close_id = Id.from("embedded/#{id}/close")
      title_id = win_id.child(0_u64)
      layer = LayerId.new(Order::Foreground, win_id)
      screen = @visible_screen.rect
      v = style.visuals
      pad = style.spacing.window_padding
      win11 = frame == :win11
      # The shell is a StyledPart (EmbeddedWindowPart): its interacts
      # record inspector meta and its look reads the "embedded_window"
      # cascade (class rules + per-element inspector overrides). The
      # Win11 values below stay as the per-key FALLBACKS, so an
      # unstyled frame is still the MINIATURE of the app's own chrome
      # (WindowFrame::Windows) — same palette, caption geometry and
      # glyph shapes, 1:1, only the window is small. Shell keys
      # (fill/border/rounding/caption band) resolve on the card id,
      # title keys on the title-bar id, close keys on the close id —
      # the piece the user picked is the piece an element edit
      # restyles.
      part = EmbeddedWindowPart.new(title)
      shell_vars = part.vars(self, card_id)
      title_vars = part.vars(self, title_id)
      if win11
        title_size = title_vars.f64("title_font_size",
          WindowFrame::Windows::TITLE_PT)
        title_h = title ?
          title_vars.f64("caption_height", WindowFrame::Windows::CAPTION_H) : 8.0
      else
        title_size = title_vars.f64("title_font_size",
          style.title_font_size || style.font_size * 1.1)
        title_h = title ? title_vars.f64("caption_height", title_size + pad.y) : 8.0
      end

      # Never wider than the screen (upstream `Area` constrain).
      width = {width, screen.width}.min if screen.width > 0.0

      # Closed by the ✕ only — no Escape, no click-outside dismiss.
      close = false

      # No scrim (unlike #modal): the background behind the window stays
      # fully visible and interactive-blocking comes from mark_modal.
      # The window borrows the painter: save the caller's layer/clip and
      # restore them on exit (see #popup).
      prev_layer = @painter.layer
      prev_clip = @painter.clip
      @painter.layer = Order::Foreground
      @painter.clip = screen

      # Size: last frame's measured size. Until the user drags the
      # window it re-centers on that measured size every frame; after a
      # drag the stored Areas position wins.
      size = @memory.layer_sizes[win_id]? || Vec2.new(width, 220.0)
      default_pos = Pos2.new(screen.center.x - size.x / 2.0,
        screen.center.y - size.y / 2.0)
      pos = @memory.areas.user_moved?(win_id) ?
        @memory.areas.pos_for(win_id, default_pos) : default_pos
      # constrain_y: a centered card taller than the screen pins at the
      # top instead of centering its top edge off-screen.
      pos, size = constrain_floating(pos, Vec2.new(size.x, size.y),
        WINDOW_MIN_SIZE.x, constrain_y: true)
      @memory.areas.set_pos(win_id, pos)

      # A click on blank card space dies on the card (never falls
      # through to the app below the modal layer).
      card_rect = Rect.from_min_size(pos, Vec2.new(size.x, 1e6))
      with_inspector_widget(part) do
        interact(card_id, card_rect, Sense::Click, layer, card_rect)
      end

      # Title bar: drag moves the window (Areas state), like #window.
      if title
        title_rect = Rect.from_min_size(pos, Vec2.new(size.x, title_h))
        title_resp = with_inspector_widget(part) {
          interact(title_id, title_rect, Sense.click_and_drag, layer) }
        if title_resp.dragged?
          @memory.areas.move_by(win_id, title_resp.drag_delta)
          pos = @memory.areas.pos_for(win_id, default_pos)
          pos, size = constrain_floating(pos, Vec2.new(size.x, size.y),
            WINDOW_MIN_SIZE.x)
          @memory.areas.set_pos(win_id, pos)
        end
      end

      # The dialog shell is back-painted at the end (bg_index below);
      # stroke at low alpha like #modal's card. The title band gets its
      # own reserved slot UNDER the title text: the band rect is only
      # known after the content is measured, but simply painting it at
      # the end would stack it OVER the title and the ✕ (within a
      # layer, insertion order == paint order).
      bg_index = @painter.add_noop
      band_index = title ? @painter.add_noop : nil
      clip = Rect.from_min_size(pos, Vec2.new(size.x, 1e6))
      @painter.clip = clip

      if title
        # The close target: the Win11 caption button (46×32, FLUSH to
        # the top-right corner, exactly like the app window's) or the
        # classic full-height square.
        close_rect = win11 ?
          Rect.from_min_size(
            Pos2.new(pos.x + size.x - WindowFrame::Windows::BTN_W, pos.y),
            Vec2.new(WindowFrame::Windows::BTN_W, title_h)) :
          Rect.from_min_size(
            Pos2.new(pos.x + size.x - title_h, pos.y),
            Vec2.new(title_h, title_h))
        close_resp = with_inspector_widget(part) {
          interact(close_id, close_rect, Sense::Click, layer, close_rect) }
        close = true if close_resp.clicked?

        if win11
          dark = v.dark
          fg = title_vars.color("title_color",
            dark ? WindowFrame::Windows::FG : WindowFrame::Windows::FG_LIGHT)
          # The caption button: the Win11 overlay states — the system
          # reds on close, solid colors exactly as the app window
          # paints them — restyled through the close id's
          # `close_background` (:hover/:active state overlays).
          fill = if close_resp.active? && close_resp.hovered?
            part.vars(self, close_id, "active")
              .color("close_background", WindowFrame::Windows::CLOSE_PRESSED)
          elsif close_resp.hovered?
            part.vars(self, close_id, "hover")
              .color("close_background", WindowFrame::Windows::CLOSE_HOVER)
          end
          @painter.rect(close_rect, 0.0, fill, nil, 0.0) if fill
          # Segoe-Fluent close glyph: two 1px strokes through a 10×10
          # box (same shape as WindowFrame::Windows#glyph).
          glyph_color = close_resp.hovered? || close_resp.active? ?
            WindowFrame::Windows::GLYPH_ON_RED : fg
          c = close_rect.center
          g = WindowFrame::Windows::GLYPH / 2.0
          @painter.line(Pos2.new(c.x - g, c.y - g), Pos2.new(c.x + g, c.y + g),
            1.0, glyph_color)
          @painter.line(Pos2.new(c.x + g, c.y - g), Pos2.new(c.x - g, c.y + g),
            1.0, glyph_color)
          # Caption title: 14pt at the 16pt inset, theme-following fg.
          @painter.text(
            Pos2.new(pos.x + WindowFrame::Windows::TITLE_PAD, pos.y + title_h / 2.0),
            title, title_size, fg)
        else
          tc = title_vars.color("title_color", v.title_color)
          @painter.text(Pos2.new(pos.x + pad.x, pos.y + title_h / 2.0),
            title, title_size, tc)
          @painter.text(Pos2.new(close_rect.center.x, close_rect.center.y),
            "✕", title_size, tc)
        end
      end

      content_min = pos + Vec2.new(pad.x, title_h + pad.y)
      # Пул регионов (m2-gc): как у первого window-сайта — release
      # сразу после чтения min_rect.
      win_pool = ui_pool
      ui = win_pool.get
      ui.reset(self, win_id,
        Rect.from_min_size(content_min, Vec2.new(size.x - 2 * pad.x, 1e6)))
      ui.layer = layer
      ui.clip = clip
      outer = nil
      begin
        yield ui
        outer = Rect.new(
          pos,
          Pos2.new({ui.min_rect.right + pad.x, pos.x + size.x}.max,
            ui.min_rect.bottom + pad.y))
      ensure
        win_pool.release(ui)
      end
      outer = outer.not_nil!
      @memory.layer_sizes[win_id] = outer.size
      @painter.clip = outer
      # Shell: the Win11 frame is the app window's own look scaled
      # down — card #202020 (dark, caption merges into the body) or
      # #F3F3F3 with a #D6D6D6 caption band (light, the Notepad
      # hierarchy), a crisp 1px rim (#3A3A3A / #BEBEBE) at 8px
      # rounding. The classic look keeps the theme fill + band. Every
      # value reads the "embedded_window" cascade first (see
      # EmbeddedWindowPart) — the constants are the fallbacks.
      @painter.set(bg_index,
        RectCmd.new(outer, outer,
          shell_vars.f64("rounding", win11 ? 8.0 : v.window_rounding),
          shell_vars.color("background",
            win11 ? (v.dark ? WindowFrame::Windows::BG : Color32.new(0xF3, 0xF3, 0xF3, 255))
                  : v.window_fill),
          shell_vars.color("stroke",
            win11 ? (v.dark ? WindowFrame::BORDER_DARK : WindowFrame::BORDER_LIGHT)
                  : Color32.rgba(v.window_stroke.r, v.window_stroke.g,
                    v.window_stroke.b, 90)), 1.0))
      if band_index
        # The caption band is ALWAYS darker than the window body — the
        # light palette carries that already (#D6D6D6 over #F3F3F3);
        # the dark one drops a step below the #202020 body so the
        # frame reads as a frame, never as body.
        band_fill = shell_vars.color("caption_fill",
          win11 ? (v.dark ? CAPTION_DARK : WindowFrame::Windows::BG_LIGHT)
                : v.title_bar_fill)
        @painter.set(band_index,
          RectCmd.new(outer, Rect.from_min_size(pos, Vec2.new(outer.width, title_h)),
            win11 ? 8.0 : v.window_rounding, band_fill, nil, 0.0))
      end
      @painter.layer = prev_layer
      @painter.clip = prev_clip
      close
    end

    # --- panels (egui containers/panel.rs) --------------------------------
    #
    # egui `TopBottomPanel`/`SidePanel`/`CentralPanel`: each panel takes
    # a bite out of #available_rect in the order it is added; the
    # central panel takes what's left. Upstream requires CentralPanel
    # to be added LAST (a later panel would eat into its rect); here
    # the central panel is DEFERRED to the end of the frame instead,
    # so it always renders into the true remainder regardless of
    # declaration order — panels can never overlap it.

    # The deferred central panel: {id, block, fill}, rendered in
    # #end_frame.
    @central_block : {String, Proc(Ui, Nil), Color32?, Bool} | Nil = nil

    # Panel resizing (egui `Panel::resizable`, default there too): a
# drag grip on the panel's inner edge grows/shrinks it, persisted per
# panel id in Memory. `height:`/`width:` become the INITIAL size.
    PANEL_GRIP     = 6.0    # draggable strip thickness around the edge
    PANEL_MIN_SIZE = 20.0   # the floor a drag grip cannot shrink past;
                            # also the minimum default panel extent
    PANEL_GRIP_SALT  = 0x9E51A1_u64 # grip interact id (away from content counters)
    PANEL_SIZE_SALT  = 0x51AB2E5_u64 # stored size key in IdTypeMap

    # Default height for a top/bottom strip with no *height*: one text
    # line plus the panel's vertical padding. #panel_ui shrinks a panel
    # by window_padding on EVERY side, so the flat PANEL_MIN_SIZE floor
    # (20px) leaves a zero-height interior — the strip's content then
    # spilled past the window edge (half-clipped status bars, the
    # 4bbf49b regression this restores the 7ff099d default for).
    private def default_strip_height : Float64
      {style.font_size * Fonts::LINE_H_FACTOR +
        2 * style.spacing.window_padding.y, PANEL_MIN_SIZE}.max
    end

    # *height* pins the strip height (nil → #default_strip_height); the
    # client-side window frame uses it for its caption.
    # *resizable* (default) adds the drag grip on the inner edge — the
    # size persists across frames and restarts-of-frame-loop; pass
    # false for fixed chrome strips (the window frame does).
    def top_panel(id : String = "top_panel", height : Float64? = nil,
                  resizable : Bool = true, &block : Ui ->) : Rect
      h = panel_size(id, height || default_strip_height, resizable)
      rect = Rect.from_min_size(@available_rect.min,
        Vec2.new(@available_rect.width, h))
      @available_rect = Rect.new(
        Pos2.new(rect.left, rect.bottom),
        @available_rect.max)
      panel_ui(id, rect, Layout.left_to_right,
        resizable: resizable, edge: :bottom, size: h, &block)
      rect
    end

    def bottom_panel(id : String = "bottom_panel", height : Float64? = nil,
                     resizable : Bool = true, layer : LayerId? = nil,
                     fill : Color32? = nil, &block : Ui ->) : Rect
      h = panel_size(id, height || default_strip_height, resizable)
      rect = Rect.from_min_size(
        Pos2.new(@available_rect.min.x, @available_rect.max.y - h),
        Vec2.new(@available_rect.width, h))
      @available_rect = Rect.new(@available_rect.min,
        Pos2.new(rect.right, rect.top))
      panel_ui(id, rect, Layout.left_to_right,
        resizable: resizable, edge: :top, size: h,
        layer: layer, fill: fill, &block)
      rect
    end

    def side_panel(side : Symbol, id : String = "side_panel",
                   width : Float64 = PANEL_MIN_SIZE, resizable : Bool = true,
                   layer : LayerId? = nil, fill : Color32? = nil,
                   &block : Ui ->) : Rect
      # The available-width bound is floored at PANEL_MIN_SIZE: a
      # window narrower than the panel shrinks the panel only down to
      # the floor (overflowing the screen edge and getting clipped),
      # never collapsing it to zero width.
      avail_w = {@available_rect.width, PANEL_MIN_SIZE}.max
      w = {panel_size(id, width, resizable), avail_w}.min
      rect = if side == :right
        Rect.from_min_size(
          Pos2.new(@available_rect.max.x - w, @available_rect.min.y),
          Vec2.new(w, @available_rect.height))
      else
        Rect.from_min_size(@available_rect.min,
          Vec2.new(w, @available_rect.height))
      end
      @available_rect = if side == :right
        Rect.new(@available_rect.min,
          Pos2.new(rect.left, @available_rect.max.y))
      else
        Rect.new(Pos2.new(rect.right, @available_rect.min.y),
          @available_rect.max)
      end
      panel_ui(id, rect, Layout.top_down,
        resizable: resizable,
        edge: side == :right ? :left : :right,
        size: w, layer: layer, fill: fill, &block)
      rect
    end

    # egui `CentralPanel::show` — the remainder. Returns its rect.
    #
    # *fill* overrides the panel background (nil → the style's
    # panel_fill) — `Color32.transparent` makes the central panel paint
    # nothing, so a widget that draws its own (possibly translucent)
    # background shows the desktop through a transparent window.
    #
    # DEFERRED (egui.cr fix, no upstream counterpart): the block does
    # not run here — #end_frame renders it after every other panel
    # has bitten #available_rect, so the central panel ends up with
    # the true remainder whatever order the app declared panels in
    # (a bottom status bar after the central panel used to paint OVER
    # its content). The return value is the remainder at CALL time —
    # exact when the central panel is declared last (the recommended
    # style), approximate if later panels still bite.
    #
    # `scroll: false` opts out of the panel's overflow-y auto-scroll
    # (see #panel_ui): a scaffold panel that pins widgets to the
    # region edges (a mobile screen's app bar / bottom nav / FAB)
    # must not scroll — the app scrolls its own body instead.
    def central_panel(id : String = "central_panel",
                      fill : Color32? = nil, scroll : Bool = true,
                      &block : Ui ->) : Rect
      rect = @available_rect
      @central_block = {id, block, fill, scroll}
      rect
    end

    # Render the deferred central panel NOW, into the current
    # #available_rect. Called from #end_frame — and from #page, so a
    # page's ctx-level panels (menu bar, status bar, central panel)
    # complete INSIDE the page, before the page bites the remainder
    # (otherwise the deferred central block would render after the
    # bite, into an empty rect — the routed-notepad lesson).
    private def flush_central_panel : Nil
      if (central = @central_block)
        @central_block = nil
        # Тело панели передаётся позиционной ссылкой (&proc): блок с
        # захватом central боксился в замыкание каждый кадр (m2-gc floor).
        panel_ui(central[0], @available_rect, Layout.top_down,
          central[2], scroll: central[3], &central[1])
      end
    end

    # Bench seam: the central panel is DEFERRED to end_frame (see
    # #end_frame), so a benchmark's "update" phase runs only the
    # panels declared before it — make the deferred render visible as
    # its own span instead of hiding it inside end_frame's total.
    private def flush_central_panel_spanned : Nil
      Egui::Bench.span("Context#central_panel(deferred)") { flush_central_panel }
    end

    # Id панели: `Id.from("panel/#{id}")` без интерполяции на каждый кадр —
    # см. @panel_ids (кэш детерминирован байтами строки, тот же Id).
    private def panel_pid(id : String) : Id
      (@panel_ids[id] ||= Id.from("panel/#{id}"))
    end

    # Id страницы и её back-кнопки по строковому имени (m2-gc, Page#show):
    # интерполяции "page/#{id}…" собирались заново каждый кадр.
    def page_pid(id : String) : Tuple(Id, Id)
      (@page_ids[id] ||= {Id.from("page/#{id}"), Id.from("page/#{id}/back")})
    end

    private def panel_ui(id : String, rect : Rect, layout : Layout,
                         fill : Color32? = nil, resizable : Bool = false,
                         edge : Symbol? = nil, size : Float64 = 0.0,
                         layer : LayerId? = nil, scroll : Bool = true,
                         &block : Ui ->) : Nil
      pad = style.spacing.window_padding

      # Normally panels ride the Background layer under everything;
      # `layer` hoists a panel above it (the inspector panels ride a
      # dedicated z=98 layer above app windows — see base_inspector.cr) —
      # paint AND interaction both follow the layer's z. The panel
      # borrows the painter: the caller's layer/clip come back on exit
      # (see #popup).
      prev_layer = @painter.layer
      prev_clip = @painter.clip
      @painter.layer = layer ? layer.z : Order::Background
      bg_index = @painter.add_noop
      @painter.clip = rect
      @painter.set(bg_index,
        RectCmd.new(rect, rect, 0.0, fill || style.visuals.panel_fill,
          style.visuals.window_stroke, 1.0))

      # Panel margin (upstream `Panel` margin, default
      # `Spacing::window_padding`): per-axis — x by window_padding.x,
      # y by window_padding.y. #default_strip_height sizes the default
      # strip for exactly this vertical padding; a scalar shrink by
      # pad.x stole 2px more per vertical side and left the interior
      # shorter than a text line (every fixed-height toolbar/status
      # strip then clamped its widgets — see the max-size rule).
      inner_rect = Rect.new(
        Pos2.new(rect.min.x + pad.x, rect.min.y + pad.y),
        Pos2.new(rect.max.x - pad.x, rect.max.y - pad.y))
      # Пул регионов (m2-gc): Ui панели живёт только этот блок —
      # выдаём из пула, рисуем, возвращаем (release в ensure — после
      # блока объект мёртв).
      pool = ui_pool
      ui = pool.get
      ui.reset(self, panel_pid(id), inner_rect, layout)
      ui.clip = rect
      ui.layer = layer if layer
      # Horizontal strips (top/bottom panels) wrap like #horizontal
      # rows — a strip that overflows the screen breaks lines instead
      # of cramming widgets into zero-width rects at the edge
      # (mobile-safe default, Этап 6/7 of plans/responsive-mobile.md).
      ui.wrap_x = true if layout.horizontal?
      # CSS `overflow-y: auto` by default for top-down panels (egui.cr
      # fix, no upstream counterpart): side/central panel content that
      # fits renders exactly as before — the overlay scrollbar only
      # appears on overflow — while taller content scrolls (wheel +
      # bar) instead of collapsing at the clipped bottom edge.
      # Horizontal top/bottom strips lay out a single row and keep
      # their old behavior (a panel that must scroll its body wraps
      # its own content in `ui.scroll_area` — see the Inspector).
      # `scroll: false` opts out entirely: the scaffold panel (a mobile
      # screen's central panel with a pinned app bar / bottom nav) must
      # NOT scroll — inside a scroll viewport `max_rect` lives in
      # content coordinates, so region-pinned widgets (BottomNav,
      # Overlay, Snackbar) would ride the scroll. The app scrolls its
      # own body instead (`ui.scroll_area` around the tab content).
      begin
        if layout.horizontal? || !scroll
          block.call(ui)
        else
          # Пул скроллов (m2-gc): дефолтный ScrollArea панели выдаётся
          # из пула, конфигурируется reset'ом, возвращается после рендера.
          sa_pool = pool_for(ScrollArea) { ScrollArea.new }
          scroll = sa_pool.get
          scroll.reset
          begin
            scroll.show(ui, &block)
          ensure
            sa_pool.release(scroll)
          end
        end
        panel_resize_grip(panel_pid(id), rect, edge, size, layer) if resizable && edge
      ensure
        pool.release(ui)
      end

      @painter.layer = prev_layer
      @painter.clip = prev_clip
    end

    # The stored panel size (the panel's `height:`/`width:` default
    # until the user drags the grip). Marked used every frame so
    # end-frame pruning keeps the cell. Explicit sizes are respected
    # as given (window-frame chrome strips pass their own exact
    # extents); only the drag grip enforces the PANEL_MIN_SIZE floor.
    private def panel_size(id : String, default : Float64,
                           resizable : Bool) : Float64
      key = panel_pid(id).child(PANEL_SIZE_SALT)
      @memory.use_id(key)
      @memory.data.get_f64(key, default)
    end

    # The drag grip on a panel's inner edge (egui `Panel::resizable`):
    # a PANEL_GRIP-tall strip straddling the edge, interacting with
    # Sense::drag this frame (the position is stable, so prev-frame
    # hit-testing finds it). Dragging maps the pointer delta onto the
    # grow axis (edge-dependent sign), clamps to [PANEL_MIN_SIZE,
    # 90% of the screen along the axis] and persists the new size —
    # the panel re-lays out on the next frame. Painted as a hairline
    # on the exact edge; hover/drag highlights it with the accent.
    private def panel_resize_grip(pid : Id, rect : Rect, edge : Symbol,
                                  size : Float64, layer : LayerId? = nil) : Nil
      half = PANEL_GRIP / 2.0
      grip = case edge
             when :top    then Rect.new(Pos2.new(rect.left, rect.top - half), Pos2.new(rect.right, rect.top + half))
             when :bottom then Rect.new(Pos2.new(rect.left, rect.bottom - half), Pos2.new(rect.right, rect.bottom + half))
             when :left   then Rect.new(Pos2.new(rect.left - half, rect.top), Pos2.new(rect.left + half, rect.bottom))
             when :right  then Rect.new(Pos2.new(rect.right - half, rect.top), Pos2.new(rect.right + half, rect.bottom))
             else              return
             end
      response = interact(pid.child(PANEL_GRIP_SALT), grip, Sense.drag,
        layer || LayerId.background, @input.screen_rect)

      vertical = edge == :top || edge == :bottom
      if response.hovered? || response.dragged?
        set_cursor_icon(vertical ? CursorIcon::NsResize : CursorIcon::EwResize)
      end

      v = style.visuals
      color = response.dragged? ? v.selection_fill :
              response.hovered? ? v.fade_color(v.selection_fill, 0.6) :
              v.separator_color
      if vertical
        y = edge == :top ? rect.top : rect.bottom
        @painter.line(Pos2.new(rect.left, y), Pos2.new(rect.right, y), 1.0, color)
      else
        x = edge == :left ? rect.left : rect.right
        @painter.line(Pos2.new(x, rect.top), Pos2.new(x, rect.bottom), 1.0, color)
      end

      return unless response.dragged?
      delta = response.drag_delta
      grow = vertical ? (edge == :top ? -delta.y : delta.y)
                      : (edge == :left ? -delta.x : delta.x)
      extent = vertical ? @visible_screen.height : @visible_screen.width
      new_size = (size + grow).clamp(PANEL_MIN_SIZE, extent * 0.9)
      @memory.data.set_f64(pid.child(PANEL_SIZE_SALT), new_size)
      request_repaint
    end
  end
end
