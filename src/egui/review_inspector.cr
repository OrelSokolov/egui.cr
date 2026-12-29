# The review inspector: a right-dock panel listing the current page's
# REVIEWS — "this screen region is wrong, here is what the widgets
# in it are" records captured from the running app as AI context
# (egui/review/store.cr: the on-disk model). One panel, no sidebar
# twin (owner's decision): the «Select area» tool starts a selection
# mode, the list below shows every review of the router's current
# page with its area screenshot, the comment and the stale badge.
#
# Selection mode (the scrim): a fullscreen Foreground-layer dim over
# the app area with `mark_modal` blocking every app widget, the
# pointer drags a rubber-band rect (clamped to #app_screen_rect — the
# panel itself never enters the shot). Mouse-up:
#
#   1. `Memory#widgets_in(region, modal_gate: false)` — the same
#      frame (prev-frame geometry is the selection's), the modal gate
#      off because the scrim is ours;
#   2. `Review::Capture.request` — the readback lands NEXT frame, so
#      this frame paints no scrim/rect (the clean-frame contract) and
#      the dialog opens only once the PNG is written;
#   3. the comment modal: the thumbnail, the widget list, a textarea;
#      «Save» → Store#add, «Cancel» → the PNG is discarded.
#
# REFRESH re-captures the STORED rect against a clean frame and
# compares pixel digests: a diff marks the review stale (the UI
# unlocks «Delete» only for stale rows — plus the page-wide clear).
# Meta (kind/class/id/label) comes from the element inspector's
# recorded WidgetMeta, so the panel turns `recording` on while open.
#
# Invoked through the «Inspect Reviews» row the element inspector's
# context menus carry (Inspector#render_pages_entry) or the
# `--review-inspector` launch flag; hidden until then. Panel
# appearance / layer / resize math: BaseInspector.

module Egui
  class ReviewInspector < BaseInspector
    # The right-dock column: thumbnail + two text columns.
    PANEL_W = 340.0
    # The bottom-dock strip height.
    PANEL_H = 320.0
    CLOSE_W = 26.0
    CLOSE_H = 26.0
    # List thumbnail slot (logical px): ONE fixed box for every review
    # — narrow, so the comment column keeps the rest of the 340 px
    # dock. The shot is drawn object-fit: cover into it (scaled,
    # center-cropped in uv — the PNG is untouched), so a wide banner
    # and a tall strip take the same room and the column of cards
    # stays even. The dialog shows a larger, whole shot (the constants
    # below — small enough that the card fits the phone-sized app
    # screen even on its FIRST frame: ctx.modal centers on the
    # PREVIOUS frame's size (a default guess at first), so an over-tall
    # card pushes its footer (Save/Cancel) below the screen until a
    # re-center happens).
    THUMB_W = 96.0
    THUMB_H = 72.0
    THUMB_ROUND = 6.0
    DIALOG_THUMB_W = 200.0
    DIALOG_THUMB_H = 120.0
    # Widget lines shown in the dialog before "… and N more".
    DIALOG_WIDGET_LINES = 5
    # The comment dialog's custom card (see #render_draft_dialog).
    DRAFT_POP_ID  = "review_draft"
    DRAFT_W       = 440.0
    DRAFT_PAD     = 16.0
    DRAFT_ROUND   = 14.0
    DRAFT_WELL_PAD = 8.0
    DRAFT_BTN_W   = 140.0
    # The screen share the screenshot + list zone may take; the field
    # and the actions always fit below it.
    DRAFT_ZONE_BUDGET = 260.0
    # A drag shorter than this is a click — cancel, not a review.
    MIN_DRAG = 4.0
    # How long «Copy» reads «Copied» (frames, ~1.5 s at 60 fps).
    COPIED_FRAMES = 90
    CLEAR_POP = "review_clear"

    getter store : Review::Store
    # Public for specs / introspection.
    getter? selecting : Bool = false
    getter? draft : Review::Review?
    @drag_start : Pos2?
    @drag_cur : Pos2?
    # A readback in flight: the region, its widget refs, and — for
    # REFRESH — the existing review it re-shoots (nil = a new review).
    @capture : {Rect, Array(Review::WidgetRef), Review::Review?}?
    # The comment dialog's text being typed.
    @draft_text : String = ""
    # Frames each dialog has been open: the scrim-click "back" arms
    # only from the SECOND frame — a dialog renders on the very frame
    # its opening click is released (the selection's mouse-up, the
    # «Clear page» button), and that release would otherwise land on
    # the scrim and cancel the dialog it just opened.
    @draft_age : Int32 = 0
    @clear_age : Int32 = 0
    @draft_widgets : Array(Review::WidgetRef) = [] of Review::WidgetRef
    # The row whose details are open (one at a time).
    @expanded : String?
    @confirm_clear : Bool = false
    # «Copy» feedback: the copied row shows «Copied» for COPIED_FRAMES
    # frames (after_update keeps the frames coming while it counts).
    @copied_id : String?
    @copied_frames : Int32 = 0
    # Recording borrow while open. Tracked by its OWN flag, not by an
    # `@open` transition: the panel is opened by an external
    # `open = true` (menu row, launch flag) BEFORE before_update runs,
    # so reading `@open` on entry never sees the "was closed" side.
    @recording_on : Bool = false
    @recording_prev : Bool? = nil

    def initialize(ctx : Context)
      super(ctx)
      @open = false
      @store = Review::Store.default
    end

    def panel_key : String
      "review_inspector"
    end

    def panel_width : Float64
      PANEL_W
    end

    def panel_height : Float64
      PANEL_H
    end

    # BaseInspector#before_update + the recording borrow (the panel's
    # widget kinds need the element inspector's meta — see the file
    # comment). Restored on close so the `:hidden` run mode keeps its
    # no-recording steady frame.
    def before_update : Nil
      super
      if open? && !@recording_on
        @recording_prev = @ctx.inspector.recording?
        @ctx.inspector.recording = true
        @recording_on = true
      elsif !open? && @recording_on
        # `unless nil?`, not a truthiness check: the saved value IS
        # false in the `:hidden` run mode — a bare `if prev = …` would
        # skip the restore and leave recording on forever.
        unless (prev = @recording_prev).nil?
          @ctx.inspector.recording = prev
          @recording_prev = nil
        end
        @recording_on = false
        @selecting = false
        @draft = nil
        @copied_id = nil
      end
    end

    def current_page : String
      @ctx.router?.try(&.current.page_id) || "main"
    end

    # --- the panel's content (BaseInspector contract) --------------------

    def render_header(ui : Ui) : Nil
      ui.horizontal do |row|
        row.label("Reviews")
        row.label("(#{@store.for_page(current_page).size})")
        s = row.style.spacing.item_spacing.x
        gap = {row.available_width - CLOSE_W - s, 0.0}.max
        row.allocate_space(Vec2.new(gap, 0.0))
        if row.add_sized(Vec2.new(CLOSE_W, CLOSE_H),
             Button.new("", id: "review_inspector_close")
               .icon(Icon.from_file(:lucide, :x,
                 tint: row.style.visuals.text_color))).clicked?
          self.open = false
        end
      end
      ui.label(current_page)
    end

    def render_body(ui : Ui) : Nil
      v = ui.style.visuals
      unless Review::Capture.available?
        ui.rich(RichText.new("Screenshots unavailable — no readback backend.")
          .size(ui.style.font_size * 0.9).color(v.fade_color(v.text_color, 0.7)))
      end
      if ui.button(@selecting ? "Selecting… (Esc to cancel)" : "Select area",
                   id: "review_select_area").clicked? && !@selecting
        @selecting = true
        @drag_start = nil
        @ctx.request_repaint
      end

      reviews = @store.for_page(current_page)
      if reviews.empty?
        ui.rich(RichText.new("No reviews for this page yet.")
          .size(ui.style.font_size * 0.9).color(v.fade_color(v.text_color, 0.7)))
        return
      end
      reviews.each { |review| render_row(ui, review) }
      ui.separator
      if ui.button("Clear page", id: "review_clear_page").clicked?
        @confirm_clear = true
        @clear_age = 0
      end
    end

    # One list row: the FIXED thumbnail slot left, comment + meta
    # right (the meta breaks where it is written — the narrow column
    # never re-wraps it), the actions under them.
    private def render_row(ui : Ui, review : Review::Review) : Nil
      v = ui.style.visuals
      muted = v.fade_color(v.text_color, 0.7)
      ui.separator
      ui.horizontal(wrap: false) do |row|
        render_thumb(row, review)
        s = row.style.spacing.item_spacing.x
        row.allocate_space(Vec2.new(s, 0.0))
        row.scope do |col|
          small = col.style.font_size * 0.9
          col.label(review.comment.empty? ? "(no comment)" : review.comment, wrap: true)
          col.rich(RichText.new("#{review.w.round}×#{review.h.round} @ " \
            "(#{review.x.round}, #{review.y.round})").size(small).color(muted), wrap: false)
          col.rich(RichText.new("#{review.widgets.size} widgets · #{review.created_at[0, 10]}")
            .size(small).color(muted), wrap: false)
          if review.stale
            col.rich(RichText.new("stale — screenshot differs").size(small)
              .color(Color32.rgb(255, 170, 60)), wrap: false)
          end
          col.horizontal do |acts|
            if acts.button("Refresh", id: "review_refresh_#{review.id}").clicked?
              start_capture(review.region, [] of Review::WidgetRef, review)
            end
            # The whole review as text for an AI session — the
            # screenshot goes in as its path (store.cr: Review#to_prompt).
            copied = @copied_id == review.id
            if acts.button(copied ? "Copied" : "Copy", id: "review_copy_#{review.id}").clicked?
              SystemPorts::Clipboard.text =
                review.to_prompt(@store.screenshot_path(review))
              @copied_id = review.id
              @copied_frames = COPIED_FRAMES
              @ctx.request_repaint
            end
            # Delete unlocks only for a stale review (owner's rule).
            if review.stale &&
               acts.button("Delete", id: "review_delete_#{review.id}").clicked?
              @store.delete(current_page, review.id)
              @expanded = nil if @expanded == review.id
              @ctx.request_repaint
            end
            if review.id == @expanded
              acts.button("Hide details", id: "review_hide_#{review.id}")
            end
          end
        end
      end
      render_details(ui, review) if review.id == @expanded
    end

    # The list thumbnail: the FIXED slot (THUMB_W × THUMB_H — the same
    # box for every review). The stored PNG is only displayed, never
    # rewritten: the shot scales into the slot and is center-cropped
    # in uv (CSS object-fit: cover — Exml `<img fit="cover">`'s math),
    # so a tall strip and a wide banner occupy the same room. The
    # whole shot is in the dialog. The slot is an inset well (the
    # dialog's look, scaled down): it stays empty while the async
    # decode is in flight; a missing file or a headless registry
    # shows the placeholder.
    private def render_thumb(ui : Ui, review : Review::Review) : Nil
      v = ui.style.visuals
      rect = ui.allocate_space(Vec2.new(THUMB_W, THUMB_H))
      painter = ui.painter
      mark = painter.clip_mark
      painter.rect(rect, THUMB_ROUND,
        fill: v.fade_color(v.window_fill, 0.55),
        stroke_color: Color32.rgba(v.window_stroke.r, v.window_stroke.g,
          v.window_stroke.b, 140),
        stroke_width: 1.0)
      placeholder = false
      if (path = review.screenshot.try { @store.screenshot_path(review) })
        # Decoded for the slot × ppp, so the crop stays crisp on a
        # dense display. The loader fits the decode IN the box, so the
        # decoded size keeps the shot's aspect — the crop's source.
        dw = (THUMB_W * @ctx.pixels_per_point).ceil.to_i32
        dh = (THUMB_H * @ctx.pixels_per_point).ceil.to_i32
        tex = @ctx.load_image_async(path, dw, dh)
        if tex > 0 && (sz = @ctx.async_image_size(path, dw, dh)) && sz.x > 0 && sz.y > 0
          scale = {THUMB_W / sz.x, THUMB_H / sz.y}.max
          vw = THUMB_W / scale
          vh = THUMB_H / scale
          uv = Rect.from_min_size(
            Pos2.new((sz.x - vw) / 2.0 / sz.x, (sz.y - vh) / 2.0 / sz.y),
            Vec2.new(vw / sz.x, vh / sz.y))
          painter.image(rect, tex, uv)
        else
          placeholder = @ctx.async_image_state(path, dw, dh) == :failed
        end
      else
        placeholder = true
      end
      painter.rect(rect.shrink(1.0), THUMB_ROUND - 1.0, v.button_weak) if placeholder
      painter.clip_apply(mark, rect, CornerRadii.uniform(THUMB_ROUND))
    end

    # The DIALOG's shot size (the list slot is fixed — #render_thumb):
    # fit the shot's logical size (px / dpr) into the box; small
    # regions upscale up to 3× so a button-sized review stays visible.
    private def thumb_size(review : Review::Review, max_w : Float64,
                           max_h : Float64) : Vec2
      png = review.screenshot
      return Vec2.new(max_w, max_h) unless png && (path = @store.screenshot_path(review))
      dims = @ctx.image_size(path)
      return Vec2.new(max_w, max_h) unless dims
      lw = dims.x / {review.dpr, 0.01}.max
      lh = dims.y / {review.dpr, 0.01}.max
      return Vec2.new(max_w, max_h) if lw <= 0.0 || lh <= 0.0
      s = {max_w / lw, max_h / lh}.min.clamp(1.0, 3.0)
      Vec2.new((lw * s).round, (lh * s).round)
    end

    private def render_details(ui : Ui, review : Review::Review) : Nil
      v = ui.style.visuals
      muted = v.fade_color(v.text_color, 0.7)
      small = ui.style.font_size * 0.9
      ui.horizontal(wrap: false) do |row|
        row.allocate_space(Vec2.new(row.style.spacing.item_spacing.x * 2.0, 0.0))
        row.scope do |col|
          fw = review.framework
          col.rich(RichText.new("#{fw.program} · #{fw.title} · #{fw.page} · " \
            "dpr #{review.dpr} · window #{review.window_w.round}×#{review.window_h.round}")
            .size(small).color(muted))
          if review.widgets.empty?
            col.rich(RichText.new("no widgets in the region").size(small).color(muted))
          end
          review.widgets.each do |w|
            col.rich(RichText.new("#{w.display_name} — #{w.w.round}×#{w.h.round} " \
              "@ (#{w.x.round}, #{w.y.round})").size(small).color(muted))
          end
          if (path = @store.screenshot_path(review))
            col.rich(RichText.new(path).size(small).color(muted))
          end
        end
      end
    end

    # --- frame overlay: the selection scrim, the capture poll, dialogs --

    # After app.update (Context#end_frame): the scrim must paint over
    # everything, the readback poll runs once per frame, the modals
    # ride here like the element inspector's popups.
    def after_update : Nil
      handle_selection
      poll_capture
      # Esc closes either dialog as Cancel — never a trap modal.
      if @ctx.input.consume_key(KeyCode::Escape)
        if (review = @draft)
          cancel_draft(review)
        elsif @confirm_clear
          @confirm_clear = false
          @clear_age = 0
          @ctx.request_repaint
        end
      end
      render_draft_dialog
      render_clear_dialog
      # The «Copied» label reverts after its frames — keep repainting
      # while it is shown.
      if @copied_id
        @copied_id = nil if (@copied_frames -= 1) <= 0
        @ctx.request_repaint
      end
    end

    private def handle_selection : Nil
      return unless @selecting
      input = @ctx.input
      app = @ctx.app_screen_rect
      if input.consume_key(KeyCode::Escape)
        @selecting = false
        return
      end
      if input.pointer_pressed? && (pos = input.pointer_pos) && app.contains?(pos)
        @drag_start = pos
      end
      @drag_cur = input.pointer_pos if input.pointer_down?
      # Only a release WITH a started drag ends the selection: the
      # click that pressed «Select area» is itself a release on the
      # frame the mode turns on in (the panel renders in
      # before_update) — it must not cancel the mode it just started.
      if input.pointer_released? && (start = @drag_start)
        @selecting = false
        cur = @drag_cur
        @drag_start = nil
        @drag_cur = nil
        return unless cur
        region = Rect.new(
          Pos2.new({start.x, cur.x}.min, {start.y, cur.y}.min),
          Pos2.new({start.x, cur.x}.max, {start.y, cur.y}.max))
          .intersect(app)
        return if region.width < MIN_DRAG || region.height < MIN_DRAG
        # The app is still modal-blocked this frame (our own scrim's
        # flag) — the modal gate must come off or nothing is found.
        # Named widgets (kind/class/label) first, the "?" layout
        # containers after — the dialog shows the head of the list.
        hits = @ctx.memory.widgets_in(region, modal_gate: false).map do |id, rect|
          Review::WidgetRef.new(@ctx.inspector.meta_for(id), rect)
        end
        named, unnamed = hits.partition(&.kind.!=("?"))
        widgets = named + unnamed
        start_capture(region, widgets, nil)
        @ctx.request_repaint
        return
      end
      # Still selecting: raise the modal flag (next frame's gate) and
      # paint the scrim + the rubber band over the app area.
      @ctx.memory.mark_modal
      draw_scrim(app)
    end

    # The dim over the app area, the live rect cleared + outlined,
    # the hint line at the top.
    private def draw_scrim(app : Rect) : Nil
      p = @ctx.painter
      p.layer = Order::Foreground.z
      p.clip = app
      dim = @ctx.style.visuals.modal_dim
      p.rect(app, 0.0, dim)
      if (start = @drag_start) && (cur = @drag_cur)
        band = Rect.new(
          Pos2.new({start.x, cur.x}.min, {start.y, cur.y}.min),
          Pos2.new({start.x, cur.x}.max, {start.y, cur.y}.max)).intersect(app)
        p.rect(band, 2.0, stroke_color: Color32.rgb(255, 149, 0), stroke_width: 2.0)
        p.text(Pos2.new(band.left + 6.0, band.bottom + 6.0),
          "#{band.width.round}×#{band.height.round}", @ctx.style.font_size,
          Color32.rgb(255, 255, 255))
      end
      p.text(Pos2.new(app.left + 12.0, app.top + 12.0),
        "Drag a rectangle over the problem area — Esc cancels",
        @ctx.style.font_size, Color32.rgb(255, 255, 255))
      p.layer = Order::Background
      p.clip = Rect.infinite
    end

    # --- the capture pipeline ---------------------------------------------

    private def start_capture(region : Rect, widgets : Array(Review::WidgetRef),
                              existing : Review::Review?) : Nil
      unless Review::Capture.request
        # No backend / a capture in flight: still record the review
        # (widgets + comment), the screenshot stays empty.
        if existing
          @store.mark_stale(current_page, existing.id, nil)
        else
          open_draft(region, widgets, nil)
        end
        return
      end
      @capture = {region, widgets, existing}
    end

    private def poll_capture : Nil
      return unless (cap = @capture)
      shot = Review::Capture.poll(cap[0], @ctx.input.screen_rect)
      return unless shot
      @capture = nil
      region, widgets, existing = cap
      if existing
        # REFRESH: rewrite the PNG, compare digests, mark stale on diff.
        path = @store.screenshot_path_for(existing)
        File.write(path, shot.png) if shot.px_w > 0
        @ctx.unload_image_async(path)
        @store.mark_stale(current_page, existing.id, shot.digest)
        @ctx.request_repaint
      else
        open_draft(region, widgets, shot)
      end
    end

    private def open_draft(region : Rect, widgets : Array(Review::WidgetRef),
                           shot : Review::Capture::Shot?) : Nil
      page = current_page
      fw = Review::FrameworkInfo.new(
        File.basename(PROGRAM_NAME), @ctx.app_title.to_s, page)
      review = Review::Review.new("", region, shot.try(&.dpr) || 1.0,
        @ctx.input.screen_rect.size, fw, widgets)
      if shot
        review.attach_screenshot(shot.digest)
        File.write(@store.screenshot_path_for(review), shot.png) if shot.px_w > 0
      end
      @draft = review
      @draft_text = ""
      @draft_widgets = widgets
      @draft_age = 0
      @ctx.request_repaint
    end

    private def cancel_draft(review : Review::Review) : Nil
      @store.discard_screenshot(review)
      @draft = nil
      @ctx.request_repaint
    end

    # The comment dialog — a CUSTOM card, not ctx.modal: this dialog
    # is the feature's face (owner's call) and the generic shell crams
    # its zones together. Top to bottom: header (title + ✕), the
    # screenshot on its own inset surface, a muted meta line, the
    # widget list, the comment field, the actions — each block
    # separated by real gaps. Everything under the DevTools theme
    # (Context#with_theme, like the element inspector's popups): in
    # the app's light theme a light app screenshot melted into the
    # light modal. Scrim / outside click / ✕ / Esc = Cancel; the
    # click-to-cancel arms from the second frame (see @draft_age). The
    # screenshot + list zone scrolls once it outgrows its screen
    # budget, so the field and the buttons never leave the screen.
    private def render_draft_dialog : Nil
      return unless (review = @draft)
      first = @draft_age == 0
      @draft_age += 1
      @ctx.with_theme(BaseInspector::INSPECTOR_THEME) do
        render_draft_card(review, first)
      end
    end

    private def render_draft_card(review : Review::Review, first : Bool) : Nil
      v = @ctx.style.visuals
      muted = v.fade_color(v.text_color, 0.65)
      # The app area, not the raw screen: the scrim never dims the
      # inspector panels (like the selection scrim in #handle_selection).
      screen = @ctx.app_screen_rect
      pad = Vec2.new(DRAFT_PAD, DRAFT_PAD)
      width = {DRAFT_W, screen.width - 2.0 * DRAFT_PAD}.min
      pop_id = Id.from(DRAFT_POP_ID)
      layer = LayerId.new(Order::Foreground, pop_id)
      @ctx.memory.mark_modal
      # Centered on the last frame's size (the first frame estimates).
      prev_size = @ctx.memory.layer_sizes[pop_id]? || Vec2.new(width, 360.0)
      pos = Pos2.new(screen.center.x - prev_size.x / 2.0,
        screen.center.y - prev_size.y / 2.0)
      card_guess = Rect.from_min_size(pos, prev_size)

      p = @ctx.painter
      prev_layer = p.layer
      prev_clip = p.clip
      p.layer = Order::Foreground.z
      p.clip = screen
      p.rect(screen, 0.0, v.modal_dim)

      # Outside click = Cancel; the card claims its own clicks so a
      # press on blank card space dies there instead of popping
      # through to the scrim. Both registered BEFORE the card's own
      # widgets, which therefore hit-test above them.
      unless first
        scrim = @ctx.interact(Id.from("#{DRAFT_POP_ID}/scrim"), screen,
          Sense::Click, layer, screen)
        cancel_draft(review) if scrim.clicked?
        @ctx.interact(Id.from("#{DRAFT_POP_ID}/card"), card_guess,
          Sense::Click, layer, screen)
      end

      # The shell is back-painted at the end (bg_index); the shadow
      # goes first so it stays behind the fill.
      p.box_shadow(card_guess, Color32.rgba(0, 0, 0, 110), blur: 20.0,
        rounding: DRAFT_ROUND, offset: Vec2.new(0.0, 8.0))
      bg_index = p.add_noop
      p.clip = Rect.from_min_size(pos, Vec2.new(width, 1e6))

      ui = Ui.new(@ctx, pop_id,
        Rect.from_min_size(pos + pad, Vec2.new(width - 2.0 * pad.x, 1e6)))
      ui.layer = layer

      # Header: the title, the ✕ right-pinned.
      ui.horizontal(wrap: false) do |row|
        row.rich(RichText.new("New review").size(ui.style.font_size * 1.2))
        s = row.style.spacing.item_spacing.x
        gap = {row.available_width - CLOSE_W - s, 0.0}.max
        row.allocate_space(Vec2.new(gap, 0.0))
        if row.add_sized(Vec2.new(CLOSE_W, CLOSE_H),
             Button.new("", id: "review_draft_close")
               .icon(Icon.from_file(:lucide, :x, tint: muted))).clicked?
          cancel_draft(review)
        end
      end
      ui.allocate_space(Vec2.new(0.0, 12.0))

      # The screenshot + list zone: plain while it fits the budget, a
      # bounded scroll_area once it does not (the zone's height is
      # computable up front — image size + line count).
      budget = {screen.height - DRAFT_ZONE_BUDGET, 120.0}.max
      if draft_zone_height > budget
        zone = ->(b : Ui) { render_draft_zone(b, review) }
        ui.scroll_area(max_height: budget, &zone)
      else
        render_draft_zone(ui, review)
      end

      ui.allocate_space(Vec2.new(0.0, 12.0))
      ui.textarea(@draft_text, hint: "What is wrong here?", rows: 3) { |t| @draft_text = t }
      ui.allocate_space(Vec2.new(0.0, 14.0))

      # Actions, right-aligned: Cancel plain, Save the accent.
      ui.horizontal(wrap: false) do |row|
        btn = Vec2.new(DRAFT_BTN_W, 34.0)
        gap_w = {row.available_width - 2.0 * btn.x - row.style.spacing.item_spacing.x, 0.0}.max
        row.allocate_space(Vec2.new(gap_w, 0.0))
        if row.add(Button.new("Cancel", id: "review_draft_cancel").min_size(btn)).clicked?
          cancel_draft(review)
        end
        save = Button.new("Save review", id: "review_draft_save").min_size(btn)
          .gradient(v.selection_fill, Color32.rgb(64, 150, 230))
        if row.add(save).clicked?
          review.comment = @draft_text
          @store.add(review.framework.page, review)
          @draft = nil
          @ctx.request_repaint
        end
      end

      outer = Rect.from_min_size(pos,
        Vec2.new(width, ui.min_rect.bottom + pad.y - pos.y))
      @ctx.memory.layer_sizes[pop_id] = outer.size
      stroke = Color32.rgba(v.window_stroke.r, v.window_stroke.g,
        v.window_stroke.b, 110)
      p.set(bg_index,
        RectCmd.new(outer, outer, DRAFT_ROUND, v.window_fill, stroke, 1.0))
      p.layer = prev_layer
      p.clip = prev_clip
    end

    # The zone's height before rendering: the thumbnail box plus the
    # frame's margins, the meta line and the listed rows.
    private def draft_zone_height : Float64
      font = @ctx.style.font_size
      review = @draft.not_nil!
      size = thumb_size(review, DIALOG_THUMB_W, DIALOG_THUMB_H)
      lines = {@draft_widgets.size, DIALOG_WIDGET_LINES}.min +
              (@draft_widgets.size > DIALOG_WIDGET_LINES ? 1 : 0)
      size.y + 16.0 + 10.0 + font * 1.5 + 6.0 + lines * font * 1.6
    end

    private def render_draft_zone(ui : Ui, review : Review::Review) : Nil
      v = ui.style.visuals
      muted = v.fade_color(v.text_color, 0.65)
      accent = v.fade_color(v.selection_fill, 0.9)
      small = ui.style.font_size * 0.9
      if path = @store.screenshot_path(review)
        size = thumb_size(review, DIALOG_THUMB_W, DIALOG_THUMB_H)
        tex = @ctx.load_image_async(path, DIALOG_THUMB_W.round.to_i,
          DIALOG_THUMB_H.round.to_i)
        # The screenshot on its own inset surface — a well a shade
        # darker than the card with a hairline, sized to the SHOT
        # (not stretched to the card width: a wide empty well reads
        # as a layout bug) — so a shot never melts into the card,
        # whichever theme the app runs.
        well = ui.allocate_space(size + Vec2.new(2.0 * DRAFT_WELL_PAD,
          2.0 * DRAFT_WELL_PAD))
        ui.painter.rect(well, 10.0,
          fill: v.fade_color(v.window_fill, 0.55),
          stroke_color: Color32.rgba(v.window_stroke.r, v.window_stroke.g,
            v.window_stroke.b, 140),
          stroke_width: 1.0)
        shot = Rect.from_min_size(well.min + Vec2.new(DRAFT_WELL_PAD, DRAFT_WELL_PAD), size)
        ui.painter.image(shot, tex, tint: Color32.rgb(255, 255, 255)) unless tex.zero?
      end
      ui.allocate_space(Vec2.new(0.0, 10.0))
      ui.rich(RichText.new("#{review.w.round}×#{review.h.round} at " \
        "(#{review.x.round}, #{review.y.round}) · #{@draft_widgets.size} widgets")
        .size(small).color(muted))
      ui.allocate_space(Vec2.new(0.0, 6.0))
      @draft_widgets.first(DIALOG_WIDGET_LINES).each do |w|
        name = w.display_name
        name = name[0, 60] + "…" if name.size > 60
        ui.horizontal(wrap: false) do |row|
          row.rich(RichText.new("•").size(small).color(accent), wrap: false)
          row.rich(RichText.new(name).size(small), wrap: false)
          s = row.style.spacing.item_spacing.x
          gap = {row.available_width - 64.0 - s, 0.0}.max
          row.allocate_space(Vec2.new(gap, 0.0))
          row.rich(RichText.new("#{w.w.round}×#{w.h.round}").size(small)
            .color(muted), wrap: false)
        end
      end
      if @draft_widgets.size > DIALOG_WIDGET_LINES
        ui.rich(RichText.new("… and #{@draft_widgets.size - DIALOG_WIDGET_LINES} more")
          .size(small).color(muted))
      end
    end

    private def render_clear_dialog : Nil
      return unless @confirm_clear
      first = @clear_age == 0
      @clear_age += 1
      scrim = first ? nil : ->{ @confirm_clear = false; @clear_age = 0; @ctx.request_repaint }
      # The DevTools theme, like every inspector popup — never the app's.
      clicked = @ctx.with_theme(BaseInspector::INSPECTOR_THEME) do
        @ctx.modal(CLEAR_POP, width: 360, title: "Clear page",
          buttons: ["Clear", "Cancel"], on_scrim_click: scrim) do |ui|
          ui.label("Delete every review of #{current_page} and its screenshots?")
        end
      end
      case clicked
      when "Clear"
        @store.clear_page(current_page)
        @confirm_clear = false
        @clear_age = 0
        @ctx.request_repaint
      when "Cancel"
        @confirm_clear = false
        @clear_age = 0
      end
    end
  end
end
