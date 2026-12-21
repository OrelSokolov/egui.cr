# egui.cr-native container (no upstream counterpart): a client-side
# window frame drawn after the platform chrome of your choice — the
# default borderless look of `Egui::Driver::Sokol.run(decorations:
# false)` (see the `chrome:`/`chrome_style:` options there).
#
# Four styles (WindowFrame::Style):
#   * Windows — Windows 11: 32pt caption, 46×32 caption buttons, #C42B1C
#     close hover; the dark/light palette follows the app theme
#     (`ctx.theme`), like Win11's own dark/light mode.
#   * WindowsXp — the classic XP Luna look: blue gradient titlebar
#     with glossy rounded caption buttons (red close), app icon slot,
#     and a 2pt blue frame around the client area (the only
#     style that reserves border space — the others share a 1px
#     window outline);
#   * WindowsXpSilver — the Luna silver variant: the same chrome in
#     silver-grey, with the close button in a rose gradient
#     (#DFA1A6 → #913448) instead of Luna's saturated red.
#   * Ubuntu  — the classic Ambiance look (~2017): 28pt titlebar with a
#     vertical warm-grey gradient, centered title, round buttons at the
#     right edge (min, max, close — close in Ubuntu orange #E95420).
#   * Macos   — current macOS: light 28pt titlebar with a separator
#     hairline, centered title, traffic lights at the LEFT edge in
#     Apple order (close, minimize, zoom).
#
# Shared behavior: dragging hands off to the platform's native move
# loop (SystemPorts::Window.start_drag), double-click toggles maximize,
# and invisible 6pt grips along the rim hand resizes to the native
# resize loop.
#
# Caption content hook: `WindowFrame.caption(height:) { |ctx, area| … }`
# draws app content INTO the caption every frame — the Windows 11
# Notepad look, where the tab strip lives in the title bar next to the
# caption buttons (see TitleBarTabs). While content is installed the
# title text is not painted (Notepad shows tabs instead of a title),
# `height:` overrides the caption strip height, and `area` is the
# region the content may claim — the whole bar minus the caption
# buttons (Windows) or the whole bar (other styles). `WindowFrame.caption`
# with no block removes the content and restores the plain caption.
#
# exml: the frame is markup vocabulary too — `<window-frame>` (stock,
# one line) and `<window-frame-custom>` (an explicit `<window-button>`
# set plus arbitrary caption content — tabs, a search strip) render
# through `.show` / `.show_custom`; see src/egui/exml.cr.

module Egui
  class WindowFrame
    enum Style
      Windows
      WindowsXp
      WindowsXpSilver
      Ubuntu
      Macos
    end

    # The markup spellings of the styles — what exml `style=` (and
    # `Sokol.chrome_style=` callers reading a config value) take.
    STYLE_NAMES = {
      "windows"           => Style::Windows,
      "windows-xp"        => Style::WindowsXp,
      "windows-xp-silver" => Style::WindowsXpSilver,
      "ubuntu"            => Style::Ubuntu,
      "macos"             => Style::Macos,
    } of String => Style

    def self.parse_style?(name : String) : Style?
      STYLE_NAMES[name]?
    end

    EDGE = 6.0 # resize grip thickness (points)

    def self.show(ctx : Context, title : String,
                  style : Style = Style::Windows) : Nil
      frame = case style
              in Style::Windows         then Windows.new(ctx, title)
              in Style::WindowsXp       then WindowsXp.new(ctx, title)
              in Style::WindowsXpSilver then WindowsXpSilver.new(ctx, title)
              in Style::Ubuntu          then Ubuntu.new(ctx, title)
              in Style::Macos           then Macos.new(ctx, title)
              end
      frame.draw
    end

    # The composable entry (exml `<window-frame-custom>`): like `.show`,
    # but the button SET is explicit and the caption content comes from
    # the caller. `buttons` pairs each button's name ("minimize",
    # "maximize", "close") with `fire_default` — whether the NATIVE
    # action fires on click (false when markup carries `on_click=`, the
    # caller fires its own action off the returned Response). `content`
    # (when given) renders into the caption's content area instead of
    # the plain title; `height` overrides the caption strip height (the
    # `.caption` hook's `height:` — a taller bar for tab strips).
    # Returns the drawn buttons with their Responses.
    def self.show_custom(ctx : Context, title : String, style : Style,
                         height : Float64? = nil,
                         buttons : Array(Tuple(String, Bool)) = [] of Tuple(String, Bool),
                         content : (Context, Rect ->)? = nil) : Array(Tuple(String, Response))
      frame = case style
              in Style::Windows         then Windows.new(ctx, title)
              in Style::WindowsXp       then WindowsXp.new(ctx, title)
              in Style::WindowsXpSilver then WindowsXpSilver.new(ctx, title)
              in Style::Ubuntu          then Ubuntu.new(ctx, title)
              in Style::Macos           then Macos.new(ctx, title)
              end
      frame.draw_custom(height, buttons, content)
    end

    # Tracked locally (the ports cannot report the maximize state);
    # toggled by the caption buttons and the double-click. Shared by
    # every style.
    @@maximized = false

    def self.maximized? : Bool
      @@maximized
    end

    def self.toggle_maximize : Nil
      if @@maximized
        SystemPorts::Window.restore
        @@maximized = false
      else
        SystemPorts::Window.maximize
        @@maximized = true
      end
    end

    # --- caption content hook ------------------------------------------------
    #
    # App content drawn into the caption (see the class doc). Content
    # is a class-level proc because the backend calls #show before the
    # app's own update — the app installs it once (e.g. in initialize)
    # and it runs every frame while the chrome is active. Removing the
    # content (no block) also clears the height override: the taller
    # strip exists only while the content does.

    @@caption_content : (Context, Rect ->)? = nil
    @@caption_height : Float64? = nil

    # Install caption content; the optional `height` replaces the style's
    # caption height while the content is installed. `WindowFrame.caption!`
    # removes it and restores the plain caption.
    def self.caption(height : Float64? = nil,
                     &content : Context, Rect ->) : Nil
      @@caption_content = content
      @@caption_height = height
    end

    # Remove caption content (and the height override) — restores the
    # plain caption with its title.
    def self.caption! : Nil
      @@caption_content = nil
      @@caption_height = nil
    end

    # --- app icon slot (Windows style) ----------------------------------------
    #
    # The caption's left edge can carry the app icon (16×16, like the
    # Win11 title bar): `WindowFrame.icon = {rgba:, width:, height:}`
    # — the same tuple `Sokol.run(icon:)` takes, which feeds it here
    # automatically. While installed, the Windows style paints it at
    # the left edge and the title / caption content (tabs) start only
    # AFTER the icon slot. No icon → the layout is unchanged.

    @@icon : NamedTuple(rgba: Bytes, width: Int32, height: Int32)? = nil
    @@icon_texture : UInt64 = 0

    def self.icon=(icon : NamedTuple(rgba: Bytes, width: Int32,
                                     height: Int32)?) : Nil
      @@icon = icon
      @@icon_texture = 0_u64 # force re-registration on next draw
    end

    def self.icon? : NamedTuple(rgba: Bytes, width: Int32, height: Int32)?
      @@icon
    end

    # The icon's texture id, registered lazily (once) on the context.
    def self.icon_texture(ctx : Context) : UInt64
      if (@@icon_texture.zero?) && (icon = @@icon)
        @@icon_texture = ctx.textures.register_rgba(
          icon[:width], icon[:height], icon[:rgba])
      end
      @@icon_texture
    end

    def self.caption_content? : (Context, Rect ->)?
      @@caption_content
    end

    def self.caption_height? : Float64?
      @@caption_height
    end

    getter ctx : Context
    getter title : String

    def initialize(@ctx : Context, @title : String)
    end

    # Draw the frame for this frame. Call BEFORE the app's own panels —
    # the caption is a top panel, so everything the app adds lands
    # below it.
    def draw : Nil
      screen = @ctx.input.screen_rect

      # Grips first: created earlier on the Background layer, panel
      # widgets over the rim win hit-tests against them.
      self.class.resize_grips(@ctx, screen)

      # Caption-content hook reads go through WindowFrame-level
      # accessors — @@vars live per-class in Crystal, and #draw runs
      # on a STYLE SUBCLASS instance whose own copies stay nil.
      h = WindowFrame.caption_height? || caption_height
      bar = @ctx.top_panel("window_frame/caption", height: h, resizable: false) { }
      reserve_border(bar)
      handle_drag(bar)
      paint_caption(bar)
      paint_icon(bar)
      if (content = WindowFrame.caption_content?) && (area = content_area(bar))
        # App caption content (e.g. TitleBarTabs) replaces the title
        # while installed — Win11 Notepad shows tabs, not a title.
        content.call(@ctx, area)
      else
        paint_title(bar)
      end
      paint_buttons(bar)
      paint_border(screen)
    end

    # The composable draw (`.show_custom`): same skeleton as #draw, but
    # the button set is the caller's (laid out by #button_rects) and
    # the caption content is the caller's proc instead of the class
    # caption hook. Returns the drawn buttons with their Responses.
    def draw_custom(height : Float64?,
                    buttons : Array(Tuple(String, Bool)),
                    content : (Context, Rect ->)?) : Array(Tuple(String, Response))
      screen = @ctx.input.screen_rect
      self.class.resize_grips(@ctx, screen)
      h = height || caption_height
      bar = @ctx.top_panel("window_frame/caption", height: h, resizable: false) { }
      reserve_border(bar)
      handle_drag(bar)
      paint_caption(bar)
      paint_icon(bar)
      if (c = content) && (area = content_area(bar))
        c.call(@ctx, area)
      else
        paint_title(bar)
      end
      rects = button_rects(buttons.map(&.[0]), bar)
      drawn = [] of Tuple(String, Response)
      buttons.each_with_index do |(name, fire_default), i|
        drawn << {name,
          draw_button(name, rects[i]? || Rect.zero, i, fire_default)}
      end
      paint_border(screen)
      drawn
    end

    # --- composable button API (per style) -----------------------------------
    #
    # #button_rects lays out a button SET (the markup's <window-button>
    # list, listed left→right) in the style's cluster idiom; #draw_button
    # interacts + paints ONE button — the stock #paint_buttons is these
    # two over the style's default set. `index` disambiguates widget ids
    # when a custom set repeats a name; `fire_default: false` suppresses
    # the native action (the caller fires its own off the Response).

    # Base defaults — only style subclasses draw (see `.show`).
    def button_rects(names : Array(String), bar : Rect) : Array(Rect)
      Array(Rect).new(names.size) { Rect.zero }
    end

    def draw_button(name : String, rect : Rect, index : Int32 = 0,
                    fire_default : Bool = true) : Response
      click_action(rect, name, fire_default, index)
    end

    # The caption region app content may claim (#caption hook): the
    # whole bar by default; the Windows style overrides it to exclude
    # the caption buttons.
    def content_area(bar : Rect) : Rect?
      bar
    end

    # The app icon at the caption's left edge (Windows idiom) — see
    # `.icon=`. No-op by default; the Windows styles paint it.
    def paint_icon(bar : Rect) : Nil
    end

    # Reserve non-caption frame space (side/bottom borders) as panels
    # so app content lays out INSIDE the frame. No-op by default; the
    # WindowsXp style reserves its thick blue border here.
    def reserve_border(bar : Rect) : Nil
    end

    # --- style hooks (overridden per style) ---------------------------------

    def caption_height : Float64
      32.0
    end

    # The caption background. Win11 has NO separator under the caption;
    # macOS has one. Fills grow 1pt past the strip and ride z=1 (panels
    # paint at z=0, the deferred central panel later) so no panel
    # stroke can bleed through at the seam.
    def paint_caption(bar : Rect) : Nil
    end

    def paint_title(bar : Rect) : Nil
    end

    # Interact + paint the caption buttons (Middle layer, z=50, so they
    # win hit-tests over the drag strip at z=0).
    def paint_buttons(bar : Rect) : Nil
    end

    # The window outline — shared by every style except WindowsXp
    # (which overrides this with its thick blue border): four
    # pixel-aligned 1px solid bars, painted above every panel (z just
    # under the popup layer) so the central panel's fill cannot cover
    # them. The color follows the app theme (dark / light rim).
    BORDER_DARK  = Color32.new(58, 58, 58, 255)    # 1px outline, dark theme
    BORDER_LIGHT = Color32.new(190, 190, 190, 255) # 1px outline, light theme

    def border_color : Color32
      @ctx.theme.dark? ? BORDER_DARK : BORDER_LIGHT
    end

    def paint_border(screen : Rect) : Nil
      painter.layer = POPUP_LAYER_Z - 1
      painter.clip = screen
      border = border_color
      w = screen.width
      h = screen.height
      painter.rect(Rect.from_min_size(screen.min, Vec2.new(w, 1.0)),
        0.0, border, nil, 0.0)
      painter.rect(Rect.from_min_size(
        Pos2.new(screen.left, screen.bottom - 1.0), Vec2.new(w, 1.0)),
        0.0, border, nil, 0.0)
      painter.rect(Rect.from_min_size(screen.min, Vec2.new(1.0, h)),
        0.0, border, nil, 0.0)
      painter.rect(Rect.from_min_size(
        Pos2.new(screen.right - 1.0, screen.top), Vec2.new(1.0, h)),
        0.0, border, nil, 0.0)
    end

    # --- shared pieces --------------------------------------------------------

    # Drag strip on the Background layer: drag start hands the move to
    # the native window-move loop, double-click toggles maximize — the
    # two things a system title bar does.
    private def handle_drag(bar : Rect) : Nil
      drag = @ctx.interact(Id.from("window_frame/drag"), bar,
        Sense.click_and_drag, LayerId.background, bar)
      if drag.drag_started?
        SystemPorts::Window.start_drag
      end
      if drag.double_clicked?
        WindowFrame.toggle_maximize
      end
    end

    private def painter : Painter
      @ctx.painter
    end

    private def click_action(rect : Rect, name : String,
                             fire_default : Bool = true,
                             index : Int32 = 0) : Response
      id = index.zero? ? Id.from("window_frame/btn/#{name}")
        : Id.from("window_frame/btn/#{index}/#{name}")
      resp = @ctx.interact(id, rect, Sense::Click,
        LayerId.new(Order::Middle, Id.from("window_frame/buttons")), rect)
      # An on_click= override in markup suppresses the native action —
      # the caller fires its own off the returned Response.
      if fire_default
        case name
        when "minimize" then SystemPorts::Window.minimize if resp.clicked?
        when "maximize" then WindowFrame.toggle_maximize if resp.clicked?
        when "close"    then SystemPorts::Quit.quit! if resp.clicked?
        end
      end
      resp
    end

    # Grips along the window rim: hover/drag set the resize cursor,
    # drag start hands the resize to the native loop (the compositor
    # does the tracking, same rationale as the title-bar drag).
    # macOS exception: the native hand-off (performWindowResizeWith-
    # Event:) needs a LIVE mouse-down NSEvent, but the drag start is
    # detected frames after the press was consumed — AppKit gets a
    # stale event and zooms the window to its remembered user frame
    # instead of tracking the pointer (winit refuses to implement
    # programmatic drag-resize on macOS for exactly this reason). So
    # there the resize runs client-side: a ClientResize session
    # re-derives the window rect from the pointer every frame and
    # applies it through the Window port. Events keep flowing (no
    # native loop swallows them), so the frame pipeline repaints live
    # at each new size — the same redraw flow as any programmatic
    # resize, just driven by the drag.
    def self.resize_grips(ctx : Context, screen : Rect) : Nil
      e = EDGE
      grips = {
        {CursorIcon::EwResize,   Rect.from_min_size(screen.min,
                                   Vec2.new(e, screen.height)), :left},
        {CursorIcon::EwResize,   Rect.from_min_size(
                                   Pos2.new(screen.right - e, screen.top),
                                   Vec2.new(e, screen.height)), :right},
        {CursorIcon::NsResize,   Rect.from_min_size(screen.min,
                                   Vec2.new(screen.width, e)), :top},
        {CursorIcon::NsResize,   Rect.from_min_size(
                                   Pos2.new(screen.left, screen.bottom - e),
                                   Vec2.new(screen.width, e)), :bottom},
        {CursorIcon::NwseResize, Rect.from_min_size(
                                   Pos2.new(screen.right - e * 2, screen.bottom - e * 2),
                                   Vec2.new(e * 2, e * 2)), :bottom_right},
        {CursorIcon::NwseResize, Rect.from_min_size(screen.min,
                                   Vec2.new(e * 2, e * 2)), :top_left},
        {CursorIcon::NeswResize, Rect.from_min_size(
                                   Pos2.new(screen.right - e * 2, screen.top),
                                   Vec2.new(e * 2, e * 2)), :top_right},
        {CursorIcon::NeswResize, Rect.from_min_size(
                                   Pos2.new(screen.left, screen.bottom - e * 2),
                                   Vec2.new(e * 2, e * 2)), :bottom_left},
      }

      grips.each_with_index do |(icon, rect, edge), i|
        resp = ctx.interact(Id.from("window_frame/resize/#{i}"),
          rect, Sense::Drag, LayerId.background, rect)
        resp.on_hover_and_drag_cursor(icon)
        if resp.drag_started?
          {% if flag?(:darwin) %}
            ClientResize.begin(edge)
          {% else %}
            SystemPorts::Window.start_resize(edge)
          {% end %}
        end
      end
      {% if flag?(:darwin) %}
        ClientResize.tick(ctx)
      {% end %}
    end

    {% if flag?(:darwin) %}
      # The macOS client-side edge-resize session (see .resize_grips).
      # All math is in POINTS: on macOS the Window port's position/size
      # speak AppKit points and ctx.input's pointer is points too, so
      # no ppp conversion anywhere. The applied frame is cached — the
      # port GETs are synchronous mailbox roundtrips (fine once per
      # session, too slow every frame) — and pointer-local + applied
      # origin = pointer on screen with no feedback loop: the origin
      # only ever moves when THIS session moves it.
      class ClientResize
        # The floor while dragging: the dragged edge stops this far
        # from the anchored one (a borderless NSWindow has no system
        # minimum, the session must provide its own).
        MIN_W = 200.0
        MIN_H = 150.0

        # {edge, rect actually applied last} — the rect the window is
        # at right now, so the next frame's anchor edges and pointer
        # translation both read the truth.
        @@session : {Symbol, Rect}? = nil

        # Drop any in-flight session (specs; a decorations toggle
        # mid-drag would otherwise leave it orphaned).
        def self.reset : Nil
          @@session = nil
        end

        def self.begin(edge : Symbol) : Nil
          return if SystemPorts::Window.fullscreen?
          pos = SystemPorts::Window.position
          size = SystemPorts::Window.size
          return unless pos && size && size.x > 0.0 && size.y > 0.0
          frame = Rect.from_min_size(Pos2.new(pos.x, pos.y), size)
          @@session = {edge, frame}
        end

        # Pumped from .resize_grips every frame (the grips run each
        # frame while the chrome is up): while the button is held,
        # the dragged edges follow the pointer and the opposite edges
        # stay anchored. A button release (or a fullscreen toggle
        # under the drag) ends the session.
        def self.tick(ctx : Context) : Nil
          session = @@session
          return unless session
          edge, applied = session
          input = ctx.input
          if !input.pointer_down? || SystemPorts::Window.fullscreen?
            @@session = nil
            return
          end
          local = input.pointer_pos
          return unless local
          # Pointer in screen points (see the class comment).
          px = applied.min.x + local.x
          py = applied.min.y + local.y

          left = edge == :left || edge == :top_left || edge == :bottom_left
          right = edge == :right || edge == :top_right || edge == :bottom_right
          top = edge == :top || edge == :top_left || edge == :top_right
          bottom = edge == :bottom || edge == :bottom_left || edge == :bottom_right

          x1 = left ? px : applied.min.x
          x2 = right ? px : applied.max.x
          y1 = top ? py : applied.min.y
          y2 = bottom ? py : applied.max.y
          # The anchored edge wins the minimum: the dragged edge is
          # blocked, never pushed through the anchor (growing the
          # window away from the mouse).
          x1 = {x1, x2 - MIN_W}.min if left
          x2 = {x2, x1 + MIN_W}.max if right
          y1 = {y1, y2 - MIN_H}.min if top
          y2 = {y2, y1 + MIN_H}.max if bottom

          return if x1 == applied.min.x && y1 == applied.min.y &&
                    x2 == applied.max.x && y2 == applied.max.y

          # Integer coordinates (the port takes Int32): round the
          # origin, then derive the size from it so the ANCHORED edge
          # keeps its position within a rounding of a point.
          nx = x1.round.to_i32
          ny = y1.round.to_i32
          nw = (x2 - x1).round.to_i32
          nh = (y2 - y1).round.to_i32
          # Position first (moves, keeps the size), then size (resizes,
          # keeps the top-left) — the pair lands the exact rect, and
          # both ride the same mailbox batch, applied back-to-back on
          # the main thread before the next present.
          SystemPorts::Window.set_position(nx, ny) if nx != applied.min.x ||
                                                      ny != applied.min.y
          SystemPorts::Window.set_size(nw, nh) if nw != applied.width.round ||
                                                  nh != applied.height.round
          @@session = {edge, Rect.new(
            Pos2.new(nx.to_f64, ny.to_f64),
            Pos2.new(nx.to_f64 + nw, ny.to_f64 + nh))}
        end
      end
    {% end %}

    # ==========================================================================
    # Windows 11 (dark & light, follows ctx.theme)
    # ==========================================================================
    class Windows < WindowFrame
      CAPTION_H = 32.0 # Win11 caption height (px @ 100%)
      BTN_W     = 46.0 # caption button width
      GLYPH     = 10.0 # caption glyph box (Segoe Fluent icons, 1px)
      TITLE_PAD = 16.0 # title text inset from the left edge
      TITLE_PT  = 14.0 # caption font
      ICON_SIZE = 16.0 # app icon box (Win11 title bar)
      ICON_PAD  = 10.0 # app icon inset from the left edge
      ICON_GAP  = 8.0  # air between the icon and title/tabs

      # Windows 11 dark palette. The hover/press overlays and the window
      # outline are SOLID colors (6.1%/3.8% white over #202020, what DWM
      # composites) — no alpha blending at draw time, so they render
      # identically on every backend path.
      BG            = Color32.new(32, 32, 32, 255)      # #202020 caption
      FG            = Color32.new(255, 255, 255, 255)   # title + glyphs
      HOVER_FILL    = Color32.new(46, 46, 46, 255)      # 6% white on #202020
      PRESSED_FILL  = Color32.new(40, 40, 40, 255)      # 4% white on #202020
      CLOSE_HOVER   = Color32.new(196, 43, 28, 255)     # #C42B1C
      CLOSE_PRESSED = Color32.new(179, 39, 30, 255)     # #B3271E

      # Windows 11 light palette (same overlays, black on #D6D6D6). The
      # caption sits DARKER than the theme's panel_fill (#F3F3F3) so
      # the tab cards and the menu bar below read against it — the
      # Win11 Notepad light hierarchy: gray titlebar, lighter content.
      BG_LIGHT           = Color32.new(214, 214, 214, 255) # #D6D6D6 caption
      FG_LIGHT           = Color32.new(32, 32, 32, 255)    # #202020 title + glyphs
      HOVER_FILL_LIGHT   = Color32.new(202, 202, 202, 255) # #CACACA hover on #D6D6D6
      PRESSED_FILL_LIGHT = Color32.new(208, 208, 208, 255) # #D0D0D0 press on #D6D6D6
      # The close hover/press red is shared by both palettes; its glyph
      # stays WHITE over the red (what Win11 does in light mode too).
      GLYPH_ON_RED = Color32.new(255, 255, 255, 255)

      # The theme-picked palette: dark or light, following ctx.theme.
      def bg : Color32
        @ctx.theme.dark? ? BG : BG_LIGHT
      end

      def fg : Color32
        @ctx.theme.dark? ? FG : FG_LIGHT
      end

      private def hover_fill : Color32
        @ctx.theme.dark? ? HOVER_FILL : HOVER_FILL_LIGHT
      end

      private def pressed_fill : Color32
        @ctx.theme.dark? ? PRESSED_FILL : PRESSED_FILL_LIGHT
      end

      def caption_height : Float64
        CAPTION_H
      end

      # Caption content (e.g. TitleBarTabs) claims everything LEFT of
      # the three caption buttons — and, with an icon installed, only
      # AFTER the icon slot (tabs follow the icon, Win11 order).
      def content_area(bar : Rect) : Rect?
        left = WindowFrame.icon? ? ICON_PAD + ICON_SIZE + ICON_GAP : 0.0
        Rect.from_min_size(
          Pos2.new(bar.left + left, bar.top),
          Vec2.new({bar.width - left - 3 * BTN_W, 0.0}.max, bar.height))
      end

      # The caption background: #202020 grown 1pt past the strip on
      # the TOP and SIDES (so the window outline seam never bleeds
      # through), but EXACT at the bottom — the old 1pt overshoot
      # covered the menu bar's top pixel with a #202020 line that
      # broke the active-tab/menu-bar merge (they share panel_fill).
      def paint_caption(bar : Rect) : Nil
        painter.layer = 1
        grown = Rect.from_min_size(
          Pos2.new(bar.left - 1.0, bar.top - 1.0),
          Vec2.new(bar.width + 2.0, bar.height + 1.0))
        painter.clip = grown
        painter.rect(grown, 0.0, bg, nil, 0.0)
      end

      def paint_title(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        # With an icon installed the title starts after the icon slot
        # (Win11 order: icon, then title).
        x = bar.left + TITLE_PAD
        x += ICON_PAD + ICON_SIZE + ICON_GAP if WindowFrame.icon?
        painter.text(Pos2.new(x, bar.center.y), title, TITLE_PT, fg)
      end

      # The app icon (see `.icon=`): 16×16 at the left edge, centered
      # against the TAB CARDS (TitleBarTabs geometry: below its top
      # gap) when the caption is tall; in a plain caption — in the
      # whole bar.
      def paint_icon(bar : Rect) : Nil
        return unless WindowFrame.icon?
        texture = WindowFrame.icon_texture(@ctx)
        return if texture.zero?
        top = if bar.height > CAPTION_H
                bar.top + TitleBarTabs::TAB_TOP_GAP +
                  (bar.height - TitleBarTabs::TAB_TOP_GAP - ICON_SIZE) / 2.0
              else
                bar.top + (bar.height - ICON_SIZE) / 2.0
              end
        rect = Rect.from_min_size(
          Pos2.new(bar.left + ICON_PAD, top), Vec2.new(ICON_SIZE, ICON_SIZE))
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        painter.image(rect, texture)
      end

      # Cluster idiom: 46pt-wide squares flush to the right edge, the
      # listed order left→right (stock: min, max, close).
      def button_rects(names : Array(String), bar : Rect) : Array(Rect)
        n = names.size
        names.each_with_index.map do |_, i|
          Rect.from_min_size(
            Pos2.new(bar.right - BTN_W * (n - i), bar.top),
            Vec2.new(BTN_W, CAPTION_H))
        end.to_a
      end

      def paint_buttons(bar : Rect) : Nil
        names = ["minimize", "maximize", "close"]
        button_rects(names, bar).each_with_index do |rect, i|
          draw_button(names[i], rect)
        end
      end

      # A square caption button: hover/press fill (Win11 overlay
      # colors) + the glyph. Buttons live in the TOP standard strip
      # (CAPTION_H tall) — a taller caption (tabs in the title bar)
      # extends the strip BELOW them, exactly like Windows extends the
      # title bar under fixed caption buttons.
      def draw_button(name : String, rect : Rect, index : Int32 = 0,
                      fire_default : Bool = true) : Response
        resp = click_action(rect, name, fire_default, index)
        painter.layer = Order::Middle
        painter.clip = rect
        fill = if resp.active? && resp.hovered?
          name == "close" ? CLOSE_PRESSED : pressed_fill
        elsif resp.hovered?
          name == "close" ? CLOSE_HOVER : hover_fill
        end
        painter.rect(rect, 0.0, fill, nil, 0.0)
        # The close glyph goes white over the red hover/press fill in
        # BOTH palettes (Win11 keeps it white in light mode too).
        glyph(name, rect, name == "close" && resp.hovered? ? GLYPH_ON_RED : fg)
        resp
      end

      # The Win11 caption glyphs, 10×10 centered, 1px strokes (the Segoe
      # Fluent icon shapes rebuilt from painter primitives).
      private def glyph(name : String, rect : Rect, color : Color32) : Nil
        painter.layer = Order::Middle
        painter.clip = rect
        c = rect.center
        g = GLYPH / 2.0
        case name
        when "minimize"
          # a filled 1px bar (pixel-aligned: a LineCmd would straddle the
          # pixel boundary and render half-strength)
          y = (c.y - 0.5).round
          painter.rect(Rect.from_min_size(
            Pos2.new(c.x - g, y), Vec2.new(GLYPH, 1.0)), 0.0, color, nil, 0.0)
        when "maximize"
          if WindowFrame.maximized?
            # restore: two overlapping square outlines, back sheet offset
            # up-right of the front one
            back = Rect.from_min_size(
              Pos2.new(c.x - g + 3.0, c.y - g - 3.0), Vec2.new(GLYPH, GLYPH))
            painter.rect(back, 1.0, nil, color, 1.0)
            painter.line(Pos2.new(c.x - g, c.y - g + 3.0),
              Pos2.new(c.x - g, c.y + g), 1.0, color)
            painter.line(Pos2.new(c.x - g, c.y + g),
              Pos2.new(c.x + g - 3.0, c.y + g), 1.0, color)
          else
            box = Rect.from_min_size(
              Pos2.new(c.x - g, c.y - g), Vec2.new(GLYPH, GLYPH))
            painter.rect(box, 1.0, nil, color, 1.0)
          end
        when "close"
          painter.line(Pos2.new(c.x - g, c.y - g), Pos2.new(c.x + g, c.y + g),
            1.0, color)
          painter.line(Pos2.new(c.x + g, c.y - g), Pos2.new(c.x - g, c.y + g),
            1.0, color)
        end
      end
    end

    # ==========================================================================
    # Windows XP — the classic Luna theme (~2002): blue gradient
    # titlebar with glossy rounded caption buttons (red close), the app
    # icon slot, and a 2pt blue frame around the client area —
    # the only style that reserves border space (#reserve_border).
    # ==========================================================================
    class WindowsXp < WindowFrame
      CAPTION_H = 42.0 # Luna titlebar height
      BORDER_W  = 2.0  # blue frame thickness (XP default halved, 2px)
      BTN       = 25.0 # glossy caption button box
      BTN_GAP   = 2.0  # gap between buttons
      BTN_INSET = 4.0  # button inset from the right window edge
      TITLE_PAD = 8.0  # title text inset from the left edge
      TITLE_PT  = 16.0 # Tahoma-ish caption font
      ICON_SIZE = 16.0 # app icon box (same slot as the Win11 style)
      ICON_PAD  = 6.0
      ICON_GAP  = 4.0

      # Luna blue titlebar, measured off a genuine XP screenshot (the
      # Security Center SP2 shot on Wikipedia, lossless PNG): a bright
      # band over the top quarter, and a body that LIGHTENS toward the
      # bottom (not the other way round) before the inner hairline.
      CAP_LIGHT     = Color32.new(0, 104, 254, 255)   # #0068FE band peak
      CAP_MID       = Color32.new(2, 53, 206, 255)    # #0235CE body top
      CAP_DEEP      = Color32.new(50, 101, 254, 255)  # #3265FE body bottom (lighter!)
      FG            = Color32.new(255, 255, 255, 255) # title + glyphs
      TITLE_SHADOW  = Color32.new(0, 40, 130, 255)    # soft drop shadow

      # The frame: the real Luna border is a beveled deep blue (#0342C6
      # with #688EDD highlight rows) — solid average ≈ #2F5AC9, with a
      # near-black-blue outer line and a light bevel at the client edge.
      FRAME       = Color32.new(47, 90, 201, 255)     # #2F5AC9
      FRAME_OUTER = Color32.new(0, 32, 164, 255)      # #0020A4
      FRAME_INNER = Color32.new(104, 142, 221, 255)   # #688EDD

      # Glossy caption buttons: blue min/max, red close — gradient
      # stops plus a darker ring and hover/press variants.
      BTN_TOP      = Color32.new(94, 158, 245, 255)
      BTN_BOTTOM   = Color32.new(33, 82, 204, 255)
      BTN_RING     = Color32.new(23, 51, 143, 255)
      BTN_HOT_TOP  = Color32.new(130, 185, 255, 255)
      BTN_HOT_BOT  = Color32.new(58, 110, 228, 255)
      BTN_DOWN_TOP = Color32.new(52, 104, 196, 255)
      BTN_DOWN_BOT = Color32.new(18, 52, 158, 255)

      CLOSE_TOP      = Color32.new(245, 130, 92, 255)
      CLOSE_BOTTOM   = Color32.new(202, 44, 10, 255)
      CLOSE_RING     = Color32.new(127, 29, 6, 255)
      CLOSE_HOT_TOP  = Color32.new(255, 160, 120, 255)
      CLOSE_HOT_BOT  = Color32.new(222, 66, 24, 255)
      CLOSE_DOWN_TOP = Color32.new(190, 60, 24, 255)
      CLOSE_DOWN_BOT = Color32.new(150, 26, 6, 255)

      # Palette hooks: the Luna colors above, routed through instance
      # methods so the Silver variant (WindowsXpSilver) can recolor the
      # whole chrome without duplicating the painting code. The button
      # methods return the gradient/hover/press tuples #paint_buttons
      # hands to #glossy_button.
      def cap_light : Color32
        CAP_LIGHT
      end

      def cap_mid : Color32
        CAP_MID
      end

      def cap_deep : Color32
        CAP_DEEP
      end

      def fg : Color32
        FG
      end

      def title_shadow : Color32
        TITLE_SHADOW
      end

      def frame_color : Color32
        FRAME
      end

      def frame_outer : Color32
        FRAME_OUTER
      end

      def frame_inner : Color32
        FRAME_INNER
      end

      def btn_fill : {Color32, Color32}
        {BTN_TOP, BTN_BOTTOM}
      end

      def btn_hot : {Color32, Color32}
        {BTN_HOT_TOP, BTN_HOT_BOT}
      end

      def btn_down : {Color32, Color32}
        {BTN_DOWN_TOP, BTN_DOWN_BOT}
      end

      def btn_ring : Color32
        BTN_RING
      end

      def close_fill : {Color32, Color32}
        {CLOSE_TOP, CLOSE_BOTTOM}
      end

      def close_hot : {Color32, Color32}
        {CLOSE_HOT_TOP, CLOSE_HOT_BOT}
      end

      def close_down : {Color32, Color32}
        {CLOSE_DOWN_TOP, CLOSE_DOWN_BOT}
      end

      def close_ring : Color32
        CLOSE_RING
      end

      # The close glyph color — white over the red in Luna; the Silver
      # close fill is dark enough to keep a white glyph too.
      def close_glyph : Color32
        FG
      end

      @border_top = 0.0 # where the blue frame starts (caption bottom)

      def caption_height : Float64
        CAPTION_H
      end

      # The thick blue frame: side/bottom panels bite the rim so app
      # content lays out INSIDE the frame — a real XP client area, not
      # content overdrawn by the border.
      def reserve_border(bar : Rect) : Nil
        @border_top = bar.bottom
        @ctx.side_panel(:left, "window_frame/border/left",
          width: BORDER_W, resizable: false) { }
        @ctx.side_panel(:right, "window_frame/border/right",
          width: BORDER_W, resizable: false) { }
        @ctx.bottom_panel("window_frame/border/bottom",
          height: BORDER_W, resizable: false) { }
      end

      def paint_caption(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        grown = bar.shrink(-1.0)
        painter.rect_gradient(grown, 0.0, cap_mid, cap_deep)
        # the bright Luna band over the top quarter of the titlebar
        band_h = {bar.height * 0.25, 2.0}.max
        painter.rect_gradient(Rect.from_min_size(
          Pos2.new(grown.left, grown.top),
          Vec2.new(grown.width, band_h)), 0.0, cap_light, cap_mid)
      end

      def paint_title(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        x = WindowFrame.icon? ? ICON_PAD + ICON_SIZE + ICON_GAP : TITLE_PAD
        pos = Pos2.new(bar.left + x, bar.center.y)
        painter.text(Pos2.new(pos.x + 1.0, pos.y + 1.0), title, TITLE_PT,
          title_shadow)
        painter.text(pos, title, TITLE_PT, fg)
      end

      def paint_icon(bar : Rect) : Nil
        return unless WindowFrame.icon?
        texture = WindowFrame.icon_texture(@ctx)
        return if texture.zero?
        rect = Rect.from_min_size(
          Pos2.new(bar.left + ICON_PAD,
            bar.top + (bar.height - ICON_SIZE) / 2.0),
          Vec2.new(ICON_SIZE, ICON_SIZE))
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        painter.image(rect, texture)
      end

      # Caption content (the #caption hook) claims everything left of
      # the caption buttons — and, with an icon installed, only after
      # the icon slot.
      def content_area(bar : Rect) : Rect?
        left = WindowFrame.icon? ? ICON_PAD + ICON_SIZE + ICON_GAP : 0.0
        Rect.from_min_size(
          Pos2.new(bar.left + left, bar.top),
          Vec2.new(
            {bar.width - left - 3 * BTN - 2 * BTN_GAP - BTN_INSET, 0.0}.max,
            bar.height))
      end

      # Cluster idiom: glossy 25pt boxes inset from the right edge,
      # the listed order left→right (stock: min, max, close).
      def button_rects(names : Array(String), bar : Rect) : Array(Rect)
        n = names.size
        y = bar.top + (CAPTION_H - BTN) / 2.0
        names.each_with_index.map do |_, i|
          x = bar.right - BTN_INSET - BTN * (n - i) - BTN_GAP * (n - 1 - i)
          Rect.from_min_size(Pos2.new(x, y), Vec2.new(BTN, BTN))
        end.to_a
      end

      # Buttons pinned to the TOP standard strip — a taller caption
      # (content hook) extends the bar below them.
      def paint_buttons(bar : Rect) : Nil
        names = ["minimize", "maximize", "close"]
        button_rects(names, bar).each_with_index do |rect, i|
          draw_button(names[i], rect)
        end
      end

      # A glossy Luna caption button: rounded gradient fill with a
      # darker ring, brighter on hover, deeper on press — the palette
      # picked per name (blue min/max, red close) through the palette
      # hooks (the Silver variant recolors them).
      def draw_button(name : String, rect : Rect, index : Int32 = 0,
                      fire_default : Bool = true) : Response
        close = name == "close"
        resp = click_action(rect, name, fire_default, index)
        painter.layer = Order::Middle
        painter.clip = rect
        fill   = close ? close_fill : btn_fill
        hover  = close ? close_hot : btn_hot
        down   = close ? close_down : btn_down
        ring   = close ? close_ring : btn_ring
        glyph_color = close ? close_glyph : fg
        top, bottom = if resp.active? && resp.hovered?
          down
        elsif resp.hovered?
          hover
        else
          fill
        end
        painter.rect(rect, 3.0, top, ring, 1.0, bottom)
        glyph(name, rect, glyph_color)
        resp
      end

      # The Luna glyphs: white, a touch bolder than the Win11 ones.
      private def glyph(name : String, rect : Rect, color : Color32) : Nil
        painter.layer = Order::Middle
        painter.clip = rect
        c = rect.center
        case name
        when "minimize"
          # a 2px bar near the bottom of the button box
          painter.rect(Rect.from_min_size(
            Pos2.new(c.x - 4.5, c.y + 3.0), Vec2.new(9.0, 2.0)),
            0.0, color, nil, 0.0)
        when "maximize"
          if WindowFrame.maximized?
            # restore: two overlapping square outlines, back sheet
            # offset up-right of the front one
            back = Rect.from_min_size(
              Pos2.new(c.x - 3.0, c.y - 6.0), Vec2.new(9.0, 9.0))
            painter.rect(back, 1.0, nil, color, 1.5)
            painter.line(Pos2.new(c.x - 4.5, c.y - 3.0),
              Pos2.new(c.x - 4.5, c.y + 4.5), 1.5, color)
            painter.line(Pos2.new(c.x - 4.5, c.y + 4.5),
              Pos2.new(c.x + 2.0, c.y + 4.5), 1.5, color)
          else
            box = Rect.from_min_size(
              Pos2.new(c.x - 4.5, c.y - 4.5), Vec2.new(9.0, 9.0))
            painter.rect(box, 1.0, nil, color, 1.5)
          end
        when "close"
          painter.line(Pos2.new(c.x - 4.5, c.y - 4.5),
            Pos2.new(c.x + 4.5, c.y + 4.5), 1.5, color)
          painter.line(Pos2.new(c.x + 4.5, c.y - 4.5),
            Pos2.new(c.x - 4.5, c.y + 4.5), 1.5, color)
        end
      end

      # The thick blue Luna frame (space reserved by #reserve_border):
      # the rim strips filled solid blue, a navy outline around the
      # window and a light hairline where the frame meets the client
      # area.
      def paint_border(screen : Rect) : Nil
        painter.layer = POPUP_LAYER_Z - 1
        painter.clip = screen
        left = Rect.from_min_size(
          Pos2.new(screen.left, @border_top),
          Vec2.new(BORDER_W, screen.bottom - @border_top))
        right = Rect.from_min_size(
          Pos2.new(screen.right - BORDER_W, @border_top),
          Vec2.new(BORDER_W, screen.bottom - @border_top))
        bottom = Rect.from_min_size(
          Pos2.new(screen.left, screen.bottom - BORDER_W),
          Vec2.new(screen.width, BORDER_W))
        painter.rect(left, 0.0, frame_color, nil, 0.0)
        painter.rect(right, 0.0, frame_color, nil, 0.0)
        painter.rect(bottom, 0.0, frame_color, nil, 0.0)

        # navy outline around the window + inner hairline around the
        # client opening (the same four-bar shape as the 1px outline)
        w = screen.width
        h = screen.height
        painter.rect(Rect.from_min_size(screen.min, Vec2.new(w, 1.0)),
          0.0, frame_outer, nil, 0.0)
        painter.rect(Rect.from_min_size(
          Pos2.new(screen.left, screen.bottom - 1.0), Vec2.new(w, 1.0)),
          0.0, frame_outer, nil, 0.0)
        painter.rect(Rect.from_min_size(screen.min, Vec2.new(1.0, h)),
          0.0, frame_outer, nil, 0.0)
        painter.rect(Rect.from_min_size(
          Pos2.new(screen.right - 1.0, screen.top), Vec2.new(1.0, h)),
          0.0, frame_outer, nil, 0.0)

        client = Rect.new(
          Pos2.new(screen.left + BORDER_W, @border_top),
          Pos2.new(screen.right - BORDER_W, screen.bottom - BORDER_W))
        painter.rect(client, 0.0, nil, frame_inner, 1.0)
      end
    end

    # ==========================================================================
    # Windows XP Silver — the Luna silver look: the exact same chrome,
    # geometry and layout as WindowsXp, recolored silver-grey (frame
    # included). Only the close button is rose — a #DFA1A6 → #913448
    # gradient with a white glyph.
    # ==========================================================================
    class WindowsXpSilver < WindowsXp
      # The Silver palette — same names as the Luna constants they
      # replace (the palette hook methods below resolve to these).
      # Silver titlebar gradient — the same band-over-body layout as
      # Luna blue: a bright band over a grey body that lightens toward
      # the bottom.
      CAP_LIGHT    = Color32.new(255, 255, 255, 255)  # #FFFFFF band peak
      CAP_MID      = Color32.new(195, 200, 210, 255)  # #C3C8D2 body top
      CAP_DEEP     = Color32.new(224, 227, 234, 255)  # #E0E3EA body bottom
      FG           = Color32.new(31, 47, 105, 255)    # #1F2F69 navy title + glyphs
      TITLE_SHADOW = Color32.new(255, 255, 255, 255)  # white drop shadow

      # The frame: solid silver with a dark outer line and a white
      # hairline where it meets the client area.
      FRAME       = Color32.new(204, 208, 216, 255)   # #CCD0D8
      FRAME_OUTER = Color32.new(123, 130, 145, 255)   # #7B8291
      FRAME_INNER = Color32.new(255, 255, 255, 255)   # #FFFFFF

      # Glossy silver min/max buttons.
      BTN_TOP      = Color32.new(252, 252, 253, 255)
      BTN_BOTTOM   = Color32.new(199, 203, 213, 255)
      BTN_RING     = Color32.new(139, 146, 163, 255)  # #8B92A3
      BTN_HOT_TOP  = Color32.new(255, 255, 255, 255)
      BTN_HOT_BOT  = Color32.new(218, 222, 231, 255)
      BTN_DOWN_TOP = Color32.new(221, 224, 231, 255)
      BTN_DOWN_BOT = Color32.new(180, 186, 199, 255)

      # The close button: a soft rose gradient — #DFA1A6 top, #913448
      # bottom — with a darker ring, brighter hover and deeper press,
      # white glyph.
      CLOSE_TOP      = Color32.new(223, 161, 166, 255) # #DFA1A6
      CLOSE_BOTTOM   = Color32.new(145, 52, 72, 255)   # #913448
      CLOSE_RING     = Color32.new(107, 36, 52, 255)   # #6B2434
      CLOSE_HOT_TOP  = Color32.new(242, 184, 188, 255) # #F2B8BC
      CLOSE_HOT_BOT  = Color32.new(169, 74, 93, 255)   # #A94A5D
      CLOSE_DOWN_TOP = Color32.new(194, 128, 135, 255) # #C28087
      CLOSE_DOWN_BOT = Color32.new(122, 42, 60, 255)   # #7A2A3C

      def cap_light : Color32
        CAP_LIGHT
      end

      def cap_mid : Color32
        CAP_MID
      end

      def cap_deep : Color32
        CAP_DEEP
      end

      def fg : Color32
        FG
      end

      def title_shadow : Color32
        TITLE_SHADOW
      end

      def frame_color : Color32
        FRAME
      end

      def frame_outer : Color32
        FRAME_OUTER
      end

      def frame_inner : Color32
        FRAME_INNER
      end

      def btn_fill : {Color32, Color32}
        {BTN_TOP, BTN_BOTTOM}
      end

      def btn_hot : {Color32, Color32}
        {BTN_HOT_TOP, BTN_HOT_BOT}
      end

      def btn_down : {Color32, Color32}
        {BTN_DOWN_TOP, BTN_DOWN_BOT}
      end

      def btn_ring : Color32
        BTN_RING
      end

      def close_fill : {Color32, Color32}
        {CLOSE_TOP, CLOSE_BOTTOM}
      end

      def close_hot : {Color32, Color32}
        {CLOSE_HOT_TOP, CLOSE_HOT_BOT}
      end

      def close_down : {Color32, Color32}
        {CLOSE_DOWN_TOP, CLOSE_DOWN_BOT}
      end

      def close_ring : Color32
        CLOSE_RING
      end

      def close_glyph : Color32
        Color32.new(255, 255, 255, 255) # white over the dark blue-grey
      end
    end

    # ==========================================================================
    # Ubuntu — classic Ambiance (~2017): gradient titlebar, centered
    # title, round buttons at the right edge, close in Ubuntu orange.
    # ==========================================================================
    class Ubuntu < WindowFrame
      CAPTION_H = 28.0  # Ambiance titlebar height
      BTN_D     = 18.0  # round button diameter
      BTN_GAP   = 6.0   # gap between button bounding boxes
      INSET     = 8.0   # inset of the rightmost button from the edge
      TITLE_PT  = 14.0

      # The warm-grey vertical gradient of the Ambiance titlebar.
      BG_TOP    = Color32.new(60, 59, 55, 255)
      BG_BOTTOM = Color32.new(41, 40, 37, 255)
      FG        = Color32.new(255, 255, 255, 255)   # title + glyphs
      # Round buttons: close in Ubuntu orange, the rest dark grey with
      # a lighter hover.
      CLOSE      = Color32.new(233, 84, 32, 255)    # #E95420
      CLOSE_HOT  = Color32.new(245, 105, 50, 255)
      CLOSE_DOWN = Color32.new(210, 70, 22, 255)
      BTN        = Color32.new(64, 62, 58, 255)
      BTN_HOT    = Color32.new(84, 82, 77, 255)
      BTN_DOWN   = Color32.new(50, 48, 45, 255)

      def caption_height : Float64
        CAPTION_H
      end

      def paint_caption(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        painter.rect_gradient(bar.shrink(-1.0), 0.0, BG_TOP, BG_BOTTOM)
      end

      # Ambiance centered the window title.
      def paint_title(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        w = @ctx.fonts.measure(title, TITLE_PT).x
        painter.text(Pos2.new(bar.center.x - w / 2.0, bar.center.y),
          title, TITLE_PT, FG)
      end

      # Cluster idiom: round buttons at the right edge (INSET from it),
      # the listed order left→right (stock: min, max, close).
      def button_rects(names : Array(String), bar : Rect) : Array(Rect)
        n = names.size
        cy = bar.top + CAPTION_H / 2.0
        names.each_with_index.map do |_, i|
          cx = bar.right - INSET - BTN_D / 2.0 - (n - 1 - i) * (BTN_D + BTN_GAP)
          Rect.from_min_size(Pos2.new(cx - BTN_D / 2.0, cy - BTN_D / 2.0),
            Vec2.new(BTN_D, BTN_D))
        end.to_a
      end

      # Centered in the TOP standard strip (a taller caption extends
      # the bar below the buttons, they stay pinned up top).
      def paint_buttons(bar : Rect) : Nil
        names = ["minimize", "maximize", "close"]
        button_rects(names, bar).each_with_index do |rect, i|
          draw_button(names[i], rect)
        end
      end

      # A round Ambiance button: dark grey (Ubuntu orange for close),
      # lighter on hover, deeper on press, a 1px white glyph inside.
      def draw_button(name : String, rect : Rect, index : Int32 = 0,
                      fire_default : Bool = true) : Response
        fill, hover, down = name == "close" ?
          {CLOSE, CLOSE_HOT, CLOSE_DOWN} : {BTN, BTN_HOT, BTN_DOWN}
        resp = click_action(rect, name, fire_default, index)
        painter.layer = Order::Middle
        painter.clip = rect
        c = rect.center
        circle_fill = if resp.active? && resp.hovered?
          down
        elsif resp.hovered?
          hover
        else
          fill
        end
        painter.circle_filled(c, BTN_D / 2.0, circle_fill)

        # 1px white glyphs inside the circles
        color = FG
        case name
        when "minimize"
          y = (c.y - 0.5).round
          painter.rect(Rect.from_min_size(
            Pos2.new(c.x - 4.0, y), Vec2.new(8.0, 1.0)), 0.0, color, nil, 0.0)
        when "maximize"
          box = Rect.from_min_size(Pos2.new(c.x - 4.0, c.y - 4.0),
            Vec2.new(8.0, 8.0))
          painter.rect(box, 1.0, nil, color, 1.0)
        when "close"
          painter.line(Pos2.new(c.x - 4.0, c.y - 4.0),
            Pos2.new(c.x + 4.0, c.y + 4.0), 1.0, color)
          painter.line(Pos2.new(c.x + 4.0, c.y - 4.0),
            Pos2.new(c.x - 4.0, c.y + 4.0), 1.0, color)
        end
        resp
      end
    end

    # ==========================================================================
    # macOS (current): light titlebar with a separator hairline,
    # centered title, traffic lights at the LEFT edge — close, minimize,
    # zoom in Apple's order.
    # ==========================================================================
    class Macos < WindowFrame
      CAPTION_H  = 28.0 # macOS titlebar height
      LIGHT_D    = 14.0 # traffic light diameter
      LIGHT_GAP  = 8.0  # gap between lights
      FIRST_CX   = 20.0 # first light center x from the left edge
      TITLE_PT   = 17.0

      BG_TOP     = Color32.new(243, 243, 243, 255)  # subtle titlebar gradient
      BG_BOTTOM  = Color32.new(233, 233, 233, 255)
      SEPARATOR  = Color32.new(201, 201, 201, 255)  # hairline under the bar
      FG         = Color32.new(60, 60, 64, 255)      # title

      CLOSE = Color32.new(255, 95, 87, 255)   # #FF5F57
      MIN   = Color32.new(254, 188, 46, 255)  # #FEBC2E
      ZOOM  = Color32.new(40, 200, 64, 255)   # #28C840
      # Each light carries a slightly darker ring + a still darker
      # pressed shade (what the real traffic lights do).
      CLOSE_RING = Color32.new(224, 71, 65, 255)   # #E04741
      MIN_RING   = Color32.new(222, 160, 24, 255)
      ZOOM_RING  = Color32.new(34, 170, 55, 255)
      CLOSE_DOWN = Color32.new(214, 55, 49, 255)
      MIN_DOWN   = Color32.new(214, 152, 20, 255)
      ZOOM_DOWN  = Color32.new(28, 158, 50, 255)
      # Glyph shades (macOS darkens the symbols inside the lights).
      CLOSE_GLYPH = Color32.new(130, 0, 0, 255)
      MIN_GLYPH   = Color32.new(150, 95, 0, 255)
      ZOOM_GLYPH  = Color32.new(9, 90, 23, 255)

      def caption_height : Float64
        CAPTION_H
      end

      def paint_caption(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        painter.rect_gradient(bar.shrink(-1.0), 0.0, BG_TOP, BG_BOTTOM)
        # macOS titlebars end in a separator hairline
        painter.rect(Rect.from_min_size(
          Pos2.new(bar.left, bar.bottom), Vec2.new(bar.width, 1.0)),
          0.0, SEPARATOR, nil, 0.0)
      end

      def paint_title(bar : Rect) : Nil
        painter.layer = 1
        painter.clip = bar.shrink(-1.0)
        w = @ctx.fonts.measure(title, TITLE_PT).x
        painter.text(Pos2.new(bar.center.x - w / 2.0, bar.center.y),
          title, TITLE_PT, FG)
      end

      # Cluster idiom: traffic lights from the LEFT edge (FIRST_CX),
      # the listed order left→right (stock: close, minimize, zoom —
      # Apple's order).
      def button_rects(names : Array(String), bar : Rect) : Array(Rect)
        cy = bar.top + CAPTION_H / 2.0
        step = LIGHT_D + LIGHT_GAP
        names.each_with_index.map do |_, i|
          cx = FIRST_CX + i * step
          Rect.from_min_size(
            Pos2.new(cx - LIGHT_D / 2.0, cy - LIGHT_D / 2.0),
            Vec2.new(LIGHT_D, LIGHT_D))
        end.to_a
      end

      # One traffic light — pinned to the TOP standard strip (a taller
      # caption extends the bar below it, like a macOS toolbar area
      # under the titlebar). Each light reacts to its OWN hover only —
      # the glyph appears in the hovered circle alone (real macOS
      # reveals the group; per-button is what actually reads clean at
      # this DPI).
      def paint_buttons(bar : Rect) : Nil
        names = ["close", "minimize", "maximize"]
        button_rects(names, bar).each_with_index do |rect, i|
          draw_button(names[i], rect)
        end
      end

      def draw_button(name : String, rect : Rect, index : Int32 = 0,
                      fire_default : Bool = true) : Response
        fill, ring, down, glyph_color = case name
          when "close"    then {CLOSE, CLOSE_RING, CLOSE_DOWN, CLOSE_GLYPH}
          when "minimize" then {MIN, MIN_RING, MIN_DOWN, MIN_GLYPH}
          else                 {ZOOM, ZOOM_RING, ZOOM_DOWN, ZOOM_GLYPH}
        end
        resp = click_action(rect, name, fire_default, index)
        painter.layer = Order::Middle
        painter.clip = rect
        painter.circle(rect.center, LIGHT_D / 2.0,
          resp.active? && resp.hovered? ? down : fill, ring, 1.0)
        light_glyph(rect, name, glyph_color) if resp.hovered?
        resp
      end

      private def light_glyph(rect : Rect, name : String,
                              glyph_color : Color32) : Nil
        painter.layer = Order::Middle
        painter.clip = rect
        c = rect.center
        case name
        when "close"
          painter.line(Pos2.new(c.x - 3.5, c.y - 3.5),
            Pos2.new(c.x + 3.5, c.y + 3.5), 1.0, glyph_color)
          painter.line(Pos2.new(c.x + 3.5, c.y - 3.5),
            Pos2.new(c.x - 3.5, c.y + 3.5), 1.0, glyph_color)
        when "minimize"
          y = (c.y - 0.5).round
          painter.rect(Rect.from_min_size(
            Pos2.new(c.x - 3.5, y), Vec2.new(7.0, 1.0)), 0.0, glyph_color,
            nil, 0.0)
        when "maximize"
          # the zoom symbol: two small triangles pointing outward
          painter.line(Pos2.new(c.x - 2.0, c.y - 3.5),
            Pos2.new(c.x - 4.5, c.y), 1.0, glyph_color)
          painter.line(Pos2.new(c.x - 4.5, c.y),
            Pos2.new(c.x - 2.0, c.y + 3.5), 1.0, glyph_color)
          painter.line(Pos2.new(c.x + 2.0, c.y - 3.5),
            Pos2.new(c.x + 4.5, c.y), 1.0, glyph_color)
          painter.line(Pos2.new(c.x + 4.5, c.y),
            Pos2.new(c.x + 2.0, c.y + 3.5), 1.0, glyph_color)
        end
      end

    end
  end
end
