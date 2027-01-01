# egui.cr-native container (no upstream counterpart): a full-window
# PAGE — the Win11 Notepad settings-page idiom, used for in-app
# routing ("an options screen as a page, not a modal").
#
#   # the app owns the route — the framework never manages navigation
#   reactive settings_open = false
#
#   def update(ctx)
#     if settings_open
#       ctx.page("settings", title: "Settings",
#         on_back: -> { self.settings_open = false; nil }) do |ui|
#         ui.label("…page content fills the window…")
#       end
#     else
#       …the normal UI (menu bar, tabs, central panel)…
#     end
#   end
#
# The page claims the WHOLE remainder below the window caption (the
# backend draws WindowFrame before app frames, so the caption strip
# with its drag area and control buttons is already excluded) and
# covers everything else — menu bar, tabs, panels — for the frame(s)
# it is shown in. It is NOT deferred like central_panel: a page is an
# alternative UI, not another panel in the same layout.
#
# Look (Win11 settings page): an opaque panel_fill surface, a 44pt
# header with a round 32×32 back button (Lucide chevron-left glyph,
# hover
# fill) and an 18pt title; the content block runs in a child Ui below
# the header. `title:`/`on_back:` are both optional — no header is
# drawn when neither is given. `mouse_back: false` (set by the router
# for routed pages) turns the X1 side-button handling off — the router
# fires back/forward itself and a routed page must not double-fire;
# standalone pages keep the default true.

module Egui
  class Page
    HEADER_H = 44.0 # header row (back button + title)
    BACK_D   = 32.0 # round back button diameter
    BACK_PAD = 8.0  # back button inset from the page's left edge
    TITLE_PT = 18.0 # page title font

    def self.show(ctx : Context, id : String, title : String? = nil,
                  on_back : (-> Nil)? = nil, fill : Color32? = nil,
                  mouse_back : Bool = true, scroll : Bool = true,
                  &block : Ui ->) : Rect
      rect = ctx.available_rect.dup
      return rect if rect.width <= 0.0 || rect.height <= 0.0

      pid, back_id = ctx.page_pid(id)
      painter = ctx.painter
      style = ctx.style
      visuals = style.visuals

      # Opaque surface, no stroke (a stroked strip reads as bright
      # lines — see the menu bar lesson).
      painter.layer = Order::Background
      painter.clip = rect
      painter.rect(rect, 0.0, fill || visuals.panel_fill, nil, 0.0)

      header_h = (title || on_back) ? HEADER_H : 0.0

      # Header: round back button + title, centered in the row.
      if header_h > 0.0
        cy = rect.top + header_h / 2.0
        if on_back
          back_rect = Rect.from_min_size(
            Pos2.new(rect.left + BACK_PAD, cy - BACK_D / 2.0),
            Vec2.new(BACK_D, BACK_D))
          back = ctx.interact(back_id,
            back_rect, Sense::Click,
            LayerId.new(Order::Middle, pid), back_rect)
          painter.layer = Order::Middle
          painter.clip = back_rect
          if back.hovered?
            painter.circle_filled(back_rect.center, BACK_D / 2.0,
              visuals.button_hovered)
          else
            painter.circle_stroke(back_rect.center, BACK_D / 2.0 - 1.0,
              visuals.window_stroke, 1.0)
          end
          icon = back_rect.shrink(BACK_D * 0.3)
          # Optical centering: a chevron's ink mass sits right of its
          # tip, so the geometrically centered glyph reads a touch too
          # far right in the round button — nudge it left.
          icon = Rect.from_min_size(
            Pos2.new(icon.left - 2.0, icon.top), icon.size)
          Icons.draw(painter, :left, icon, visuals.text_color, 2.0)
          # The mouse X1 ("back") side button fires on_back too — the
          # same hardware gesture browsers intercept. Only while the
          # page with a back button is open; fired on the press.
          # Routed pages pass mouse_back: false — the router owns the
          # side buttons there (back works at the root page and closes
          # modals, forward rides X2).
          mouse_back = ctx.input.extra1_pressed? && mouse_back
          on_back.call if back.clicked? || mouse_back
          ctx.request_repaint if back.clicked? || mouse_back
        end
        if (t = title)
          painter.layer = Order::Background
          painter.clip = rect
          tx = on_back ? rect.left + BACK_PAD + BACK_D + 12.0 :
                         rect.left + style.spacing.window_padding.x
          painter.text(Pos2.new(tx, cy), t, TITLE_PT, visuals.text_color)
        end
      end

      # Content: a child Ui over the rest of the page — из пула регионов
      # (m2-gc): Ui#new здесь стоил ~600 Б мусора на кадр у routed-приложений;
      # тот же контракт, что у #panel_ui — выдаём из ui_pool, рисуем,
      # возвращаем в ensure (после блока объект мёртв).
      #
      # CSS `overflow-y: auto` by default — the SAME contract as
      # #panel_ui: content that fits renders exactly as before (the
      # overlay bar appears only on overflow), taller content scrolls
      # (wheel + bar) instead of dying at the clipped fold. A page that
      # pins content to the viewport (a full-window canvas with
      # absolute-positioned overlays) passes scroll: false and owns
      # scrolling itself.
      pad = style.spacing.window_padding
      content = Rect.from_min_size(
        Pos2.new(rect.left, rect.top + header_h),
        Vec2.new(rect.width, rect.height - header_h))
      painter.clip = rect
      painter.layer = Order::Background
      # The page OWNS its header strip: claim the content area as the
      # remaining #available_rect, so ctx-level panels the block may
      # declare (menu bar, side/central panels — the "chrome-ful page"
      # idiom, like an app's home route) lay out BELOW the header
      # instead of painting over it. A headerless page claims the
      # identical rect (header_h == 0), so plain content pages are
      # unaffected. The claim is per-frame state, reset every
      # begin_frame; Context#page resets it below the page afterwards.
      ctx.claim_available_rect(content)
      ui = ctx.ui_pool.get
      ui.reset(ctx, pid, content.shrink(pad.x), Layout.top_down)
      ui.clip = content
      begin
        if scroll
          # Пул скроллов (m2-gc), идиома #panel_ui: дефолтный ScrollArea
          # страницы выдаётся из пула, reset, рендер, возврат.
          sa_pool = ctx.pool_for(ScrollArea) { ScrollArea.new }
          scroller = sa_pool.get
          # Overlay bar without a reserved gutter: the CSS
          # `overflow-y: auto` default — content that fits keeps the
          # full extent (the pre-scroll page layout, byte-for-byte),
          # the bar pins over the content edge only on overflow.
          scroller.reset(bar_gutter: false,
            # transparent wrapper: content ids chain from the page id
            inner_id: ui.id)
          begin
            scroller.show(ui) { |inner| yield inner }
          ensure
            sa_pool.release(scroller)
          end
        else
          yield ui
        end
      ensure
        ctx.ui_pool.release(ui)
      end

      painter.clip = Rect.new(Pos2.new(-1e9, -1e9), Pos2.new(1e9, 1e9))
      rect
    end
  end

  class Context
    # A full-window page below the caption (see `Egui::Page`). The
    # app owns navigation — this only renders the page it is asked
    # for. `title:` draws the header title; `on_back:` arms the round
    # back button and fires the callback on click. The page bites the
    # whole remainder, like any other panel — but only AFTER the
    # deferred central panel registered inside it is flushed, so a
    # page containing ctx-level panels behaves like a frame of its own.
    def page(id : String, title : String? = nil,
             on_back : (-> Nil)? = nil, fill : Color32? = nil,
             mouse_back : Bool = true, scroll : Bool = true,
             &block : Ui ->) : Rect
      rect = Page.show(ctx: self, id: id, title: title, on_back: on_back,
        fill: fill, mouse_back: mouse_back, scroll: scroll) { |ui| block.call(ui) }
      flush_central_panel
      @available_rect = Rect.new(
        Pos2.new(@available_rect.min.x, rect.bottom), @available_rect.max)
      rect
    end

    # Claim *rect* as the remaining #available_rect — Page.show uses it
    # to reserve the page's header strip, so ctx-level panels declared
    # inside the page block lay out below the header (see Page.show).
    # Per-frame state like every panel bite; begin_frame resets it.
    def claim_available_rect(rect : Rect) : Nil
      @available_rect = rect
    end
  end
end
