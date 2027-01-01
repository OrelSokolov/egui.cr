# UnlockSlider — «slide to unlock»: a drag-to-the-end slider that
# fires `on_unlock` once the knob crosses `threshold` (default 1.0 —
# the full travel) and springs back when released early. Dragging the
# unlocked knob back below the threshold re-locks it.
#
# Built from the regular high-level blocks, not raw painter calls: the
# track, the progress fill and the knob are `Ui#box` elements (chrome
# comes from the ECSS cascade, absolute positioning inside the track
# places fill/knob/caption), the phase caption is a `Ui#label`. The
# only primitive-level draws are the knob's vector glyph
# (`Icons.draw` — the same primitive Button icons use) — there is no
# text glyph widget, and the caption follows `Slider`'s precedent of
# resolving fonts through the widget's own cascade.
#
# Configuration — constructor / exml attrs:
#   * `welcome`         — resting caption («Slide to unlock»); may be
#                         absent (then the slider is empty);
#   * `in_progress`     — caption while the knob is being dragged
#                         («Till the end…»); absent → `welcome` stays;
#   * `unlocked_message`— caption after unlock; absent → no caption;
#   * `verifying`       — caption while an async verification runs
#                         (the knob glyph becomes a spinner); absent →
#                         no caption (the spinner still shows when the
#                         verify flow is on);
#   * `verified_message`— caption once verified; absent →
#                         `unlocked_message` stays;
#   * `verify`          — the async-verify flow switch (exml: implied
#                         by `verifying`/`verified` being present);
#                         unlock enters the verifying phase instead of
#                         settling in unlocked;
#   * `verified`        — the app-side flag (exml: interpolated from
#                         the store, `verified="{flag}"` — the app sets
#                         the bool true when its async check passes;
#                         false by default); flips verifying →
#                         verified (the knob shows `icon_unlock`);
#   * `label_pos`       — :inside (default), :top or :bottom;
#   * `icon`/`icon_unlock` — a knob glyph from `Icons::NAMES`
#                         (:right, :check …), swapped at unlock;
#   * `threshold`       — 0..1, the progress that unlocks (default 1);
#   * `on_unlock`       — the block / exml action fired on unlock (the
#                         verify flow's kickoff: start the async check
#                         here and set the store flag when it passes).
#
# Styling — the `unlock_slider` class (plus the element class from the
# exml `class` attr, so one markup tree carries unrelated skins):
#   width, height, rounding          — the track box;
#   background / background_unlock   — track fill, locked / unlocked;
#   fill / fill_unlock               — the progress strip;
#   knob_width, knob_height, knob_radius, knob_color, knob_color_unlock;
#   icon_color / icon_color_unlock   — the knob glyph tint;
#   visual_padding                   — side inset of the KNOB's travel
#                                      (left AND right subtracted); the
#                                      progress fill ignores it and
#                                      always spans 0..100% of the
#                                      track. Default = the fill
#                                      overshoot;
#   textlike keys                    — the phase caption.
# Sub-elements carry their own element classes for inspector picks and
# extra rules: `unlock_slider.track`, `unlock_slider.fill`,
# `unlock_slider.knob`.
#
# State (progress/unlocked) lives in a per-id class hash — the widget
# is constructed fresh every frame (the exml path does exactly that)
# and keeps its phase. `UnlockSlider.reset(id)` re-locks programmatically.

module Egui
  class UnlockSlider
    include Widget

    # Caption ↔ track gap, reserved in flow for :top/:bottom captions.
    CAPTION_GAP = 4.0
    DEFAULT_TRACK_H = 52.0
    DEFAULT_KNOB_W = 64.0
    # Resting shapes are plain nested rectangles (the knob_radius /
    # rounding keys reshape them — 9999 makes a capsule/knob circle).
    DEFAULT_RADIUS = 4.0
    # Knob ease: glued to the finger while dragging, springs back on
    # release (the snap-back also carries the knob to the far end at
    # unlock).
    FOLLOW_S = 0.05
    SNAP_BACK_S = 0.25
    # Locked↔unlocked color cross-fade (background/knob/icon/fill).
    PHASE_MS = 150.0
    # How far the fill's leading edge peeks past the knob's middle.
    FILL_OVERSHOOT = 3.0

    LABEL_POS = [:inside, :top, :bottom]

    def initialize(@welcome : String? = nil, @in_progress : String? = nil,
                   @unlocked_message : String? = nil,
                   @verifying : String? = nil,
                   @verified_message : String? = nil,
                   @label_pos : Symbol = :inside,
                   @icon : Symbol? = nil, @icon_unlock : Symbol? = nil,
                   @threshold : Float64 = 1.0,
                   @verify : Bool = false, @verified : Bool = false,
                   id : String? = nil, &@on_unlock : -> Nil)
      @id_name = id
      unless LABEL_POS.includes?(@label_pos)
        raise ArgumentError.new(
          "UnlockSlider label_pos: #{@label_pos} (expected one of " +
          LABEL_POS.map(&.to_s).join(", ") + ")")
      end
      unless @threshold >= 0.0 && @threshold <= 1.0
        raise ArgumentError.new(
          "UnlockSlider threshold: #{@threshold} (expected 0..1)")
      end
      {@icon, @icon_unlock}.each do |ic|
        next if ic.nil? || Icons::NAMES.includes?(ic)
        raise ArgumentError.new(
          "UnlockSlider icon: #{ic} (expected one of " +
          Icons::NAMES.map(&.to_s).join(", ") + ")")
      end
    end

    # exml spellings: label_pos="top|bottom|inside" (default inside).
    def self.parse_label_pos(s : String) : Symbol
      case s.strip
      when "top"    then :top
      when "bottom" then :bottom
      else               :inside
      end
    end

    # exml spellings: "right", ":right"; unknown names degrade to nil
    # (a warn, not a crash — the slider just loses its glyph).
    def self.parse_icon(s : String?) : Symbol?
      return nil if s.nil? || s.strip.empty?
      name = s.strip.lstrip(':')
      sym = Icons::NAMES.find { |n| n.to_s == name }
      return sym if sym
      Log.warn "unlock_slider icon: #{s} is not in Icons::NAMES — ignored"
      nil
    end

    # Per-id drag phase (see the header — why it is not an ivar).
    private class State
      property progress : Float64 = 0.0
      property unlocked = false
      # The async-verify flow: unlock with `verify` on enters
      # `verifying` (spinner in the knob); the app-side `verified`
      # flag flips it to `verified` (the `icon_unlock` glyph).
      property verifying = false
      property verified = false
    end

    @@states = {} of UInt64 => State

    # Re-lock a slider by id (the exml path ids slides by node path).
    def self.reset(id_name : String) : Nil
      @@states.delete(Id.from(id_name).value)
    end

    # Re-lock every slider (an app-wide lifecycle event — a session
    # restart or re-arm must not inherit the previous unlocked phase).
    def self.reset_all : Nil
      @@states.clear
    end

    def self.unlocked?(id_name : String) : Bool
      st = @@states[Id.from(id_name).value]?
      st ? st.unlocked : false
    end

    def self.verifying?(id_name : String) : Bool
      st = @@states[Id.from(id_name).value]?
      st ? st.verifying : false
    end

    def self.verified?(id_name : String) : Bool
      st = @@states[Id.from(id_name).value]?
      st ? st.verified : false
    end

    def style_class : String?
      "unlock_slider"
    end

    def style_properties : Array(StyleProp)
      StyleProps.textlike + StyleProps.sizable + [
        StyleProp.new("background", :color),
        StyleProp.new("background_unlock", :color),
        StyleProp.new("fill", :color),
        StyleProp.new("fill_unlock", :color),
        StyleProp.new("knob_width", :number, min: 0.0),
        StyleProp.new("knob_height", :number, min: 0.0),
        StyleProp.new("knob_radius", :number, min: 0.0),
        StyleProp.new("knob_color", :color),
        StyleProp.new("knob_color_unlock", :color),
        StyleProp.new("icon_color", :color),
        StyleProp.new("icon_color_unlock", :color),
        StyleProp.new("rounding", :number, min: 0.0),
        StyleProp.new("visual_padding", :number, min: 0.0),
      ]
    end

    def inspector_label : String?
      @welcome || @unlocked_message || "slide to unlock"
    end

    def ui(ui : Ui) : Response
      id = resolve_id(ui)
      vars = style_vars(ui, id)
      style = effective_style(ui, id, vars)
      visuals = style.visuals
      st = @@states[id.value] ||= State.new

      track = styled_size(Vec2.new(ui.available_width, DEFAULT_TRACK_H),
        vars, ui, id)
      track_w = {track.x, 1.0}.max
      track_h = {track.y, 1.0}.max
      knob_w = vars.f64("knob_width", DEFAULT_KNOB_W).clamp(0.0, track_w)
      knob_h = vars.f64("knob_height", track_h - 2 * DEFAULT_RADIUS)
                  .clamp(0.0, track_h)
      knob_r = vars.f64("knob_radius", DEFAULT_RADIUS)
      track_r = vars.f64("rounding", DEFAULT_RADIUS)
      knob_y = (track_h - knob_h) / 2.0
      travel = track_w - knob_w
      # Visual side inset (ECSS `visual_padding`) — the KNOB's travel
      # only: both the left and the RIGHT padding are subtracted, so
      # the knob stops inside the inset on both ends. The progress fill
      # ignores it entirely — it always spans 0..100% of the track.
      pad = vars.f64("visual_padding", FILL_OVERSHOOT)
      draw_travel = (track_w - 2 * pad - knob_w).clamp(0.0, travel)

      # The phase caption and its fonts, resolved through this widget's
      # cascade (same stack Slider resolves its label with). The
      # caption is a pure function of the phase STATE (not the live
      # drag verdict): the :top row lays out before the track's
      # interact runs, so a state-driven caption keeps one timing for
      # all three label_pos values (the first drag frame still shows
      # the welcome text — a 16ms nuance).
      cap_size = vars.f64("font_size", style.font_size)
      cap_family = vars.str?("font_family") || style.font_family
      cap_weight = vars.f64?("font_weight") || style.font_weight
      cap_fonts, cap_face, cap_bold = ui.ctx.fonts_for_weight(
        cap_family, cap_weight, false)
      cap_color = vars.color("text_color",
        visuals.fade_color(visuals.text_color, 0.6))
      # The app-side verify flag flips verifying → verified BEFORE the
      # caption is built, so the caption switches in the same frame the
      # store slot does (mark_changed rides on the interact response
      # below).
      just_verified = false
      if st.verifying && !st.verified && @verified
        st.verified = true
        st.verifying = false
        just_verified = true
      end
      caption = caption_text(st)
      dragging = false

      resp : Response? = nil
      ui.box(direction: :column, width: track_w) do |col|
        if @label_pos == :top && caption
          col.rich(caption_rich(caption.not_nil!, cap_size, cap_color,
            cap_face), align: :center)
        end

        # Layered paint, the CSS idiom: the track box is the containing
        # block (`position: relative`), and the fill, the inside caption
        # and the knob are ITS out-of-flow layers in z-order — the
        # progress runs on the layer UNDER the knob, up to the knob's
        # middle, and the knob paints on top, exactly like a progressbar
        # with a thumb.
        #
        # `margin: Vec2.zero` on every chrome box: a box with an
        # explicit fill and no margin/class padding falls back to the
        # window padding (Ui#box's arg_chrome default) — the track would
        # paint 20/16pt oversized, and (more importantly here) the
        # padding skews the containing block the absolute layers resolve
        # against, overlaying them at the panel origin.
        col.box(direction: :row, width: track_w, height: track_h,
                fill: vars.color("background", visuals.separator_color),
                rounding: track_r, margin: Vec2.zero,
                position: :relative,
                style_class: "unlock_slider.track") do |t|
          base = t.max_rect.min
          resp = t.interact(
            Rect.from_min_size(base, Vec2.new(track_w, track_h)), id,
            Sense.click_and_drag)
          r = resp.not_nil!
          {% if env("US_DBG") %}
          STDERR.puts "us dbg: dragged=#{r.dragged?} stopped=#{r.drag_stopped?} progress=#{st.progress.round(3)} unlocked=#{st.unlocked} id=#{id.value.to_s(16)}"
          {% end %}
          r.on_hover_and_drag_cursor(CursorIcon::Grab)
          dragging = r.dragged?
          r.mark_changed if just_verified

          # Phase machine: the pointer maps through the travel while
          # dragging (stateless, like Slider); release past `threshold`
          # locks in the unlocked phase and fires once; an early
          # release snaps back; dragging an unlocked knob back below
          # the threshold re-locks.
          if dragging && (pos = ui.ctx.input.pointer_pos)
            raw = if travel > 0.0
              ((pos.x - base.x - knob_w / 2.0) / travel).clamp(0.0, 1.0)
            else
              0.0
            end
            st.progress = raw
            if st.unlocked && raw < @threshold
              # Dragging an unlocked/verifying/verified knob back
              # re-locks the whole phase machine.
              st.unlocked = false
              st.verifying = false
              st.verified = false
            end
          end
          if r.drag_stopped?
            if st.progress >= @threshold
              unless st.unlocked
                st.unlocked = true
                # Verify flow on: unlock parks in the verifying phase
                # (spinner) until the app-side flag lands.
                st.verifying = @verify
                @on_unlock.try(&.call)
                r.mark_changed
              end
            else
              st.progress = 0.0
            end
          end
          st.progress = 1.0 if st.unlocked
          # Response is a VALUE type (m2-gc): `r` is a copy of `resp`,
          # and the mark_changed calls above landed on the copy — write
          # it back so `#ui` returns the mutated verdict (with a class
          # Response this was one object, the write-back was free).
          resp = r

          # Painted positions ride the eased value: glued to the finger
          # while dragging, animated on snap-back and at unlock.
          disp = ui.ctx.animate_value_with_time(id.child(1),
            st.progress, dragging ? FOLLOW_S : SNAP_BACK_S)
          knob_x = pad + disp * draw_travel

          unlocked = st.unlocked
          bg = phase_color(ui, id.child(2), unlocked,
            vars.color("background", visuals.separator_color),
            vars.color?("background_unlock"))
          fill = phase_color(ui, id.child(3), unlocked,
            vars.color("fill", visuals.selection_fill),
            vars.color?("fill_unlock"))
          knob_c = phase_color(ui, id.child(4), unlocked,
            vars.color("knob_color", visuals.selection_fill),
            vars.color?("knob_color_unlock"))
          icon_c = phase_color(ui, id.child(5), unlocked,
            vars.color("icon_color", visuals.text_color),
            vars.color?("icon_color_unlock"))

          # LAYER 1 (bottom): the progress fill — runs UNDER the knob
          # (covering the knob's whole area on this layer) and peeks out
          # past its RIGHT edge by FILL_OVERSHOOT, from the very start.
          # The larger branch (progress × full width) wins at high
          # travel, so the fill always reaches the track's right edge at
          # 100% no matter how big the knob's visual padding is.
          fill_len = Math.max(knob_x + knob_w + FILL_OVERSHOOT,
            disp * track_w).clamp(0.0, track_w)
          if fill_len > 0.5
            t.box(position: :absolute, left: 0.0, top: 0.0,
                  width: fill_len, height: track_h, fill: fill,
                  rounding: track_r, margin: Vec2.zero,
                  style_class: "unlock_slider.fill") { }
          end

          # LAYER 2: the inside caption — the knob covers the text as it
          # slides over it.
          if @label_pos == :inside && caption
            m = cap_fonts.measure(caption.not_nil!, cap_size)
            ui.painter.text(
              Pos2.new(base.x + (track_w - m.x) / 2.0,
                       base.y + track_h / 2.0),
              caption.not_nil!, cap_size, cap_color,
              family: cap_face, bold: cap_bold)
          end

          # LAYER 3 (top): the knob. Verifying replaces the glyph with
          # a Spinner-grade arc (same 3 turns/s, same repaint contract
          # — frames only while the track meets the clip).
          t.box(position: :absolute, left: knob_x, top: knob_y,
                width: knob_w, height: knob_h, fill: knob_c,
                rounding: knob_r, margin: Vec2.zero,
                style_class: "unlock_slider.knob") do |k|
            if st.verifying
              isz = {knob_w, knob_h}.min * 0.55
              center = Rect.from_min_size(
                Pos2.new(base.x + knob_x + (knob_w - isz) / 2.0,
                         base.y + knob_y + (knob_h - isz) / 2.0),
                Vec2.new(isz, isz)).center
              tau = 2.0 * Math::PI
              angle = (ui.ctx.input.time * tau) % tau
              k.painter.arc(center, isz / 2.0 - 1.5, angle,
                angle + tau * 0.3, 2.0, icon_c)
            else
              icon = unlocked ? (@icon_unlock || @icon) : @icon
              if icon
                isz = {knob_w, knob_h}.min * 0.55
                Icons.draw(k.painter, icon,
                  Rect.from_min_size(
                    Pos2.new(base.x + knob_x + (knob_w - isz) / 2.0,
                             base.y + knob_y + (knob_h - isz) / 2.0),
                    Vec2.new(isz, isz)), icon_c)
              end
            end
          end
          if st.verifying && t.clip.intersects?(t.max_rect)
            ui.ctx.request_repaint
          end
        end

        if @label_pos == :bottom && caption
          col.rich(caption_rich(caption.not_nil!, cap_size, cap_color,
            cap_face), align: :center)
        end
      end

      response = resp.not_nil!
      response.widget_value = st.progress
      response
    end

    # Which caption this frame shows; a phase without a message shows
    # nothing (dragging falls back to the welcome text; verifying and
    # verified fall back to the unlocked message). State-driven — see
    # the call site comment.
    private def caption_text(st : State) : String?
      if st.verified
        @verified_message || @unlocked_message
      elsif st.verifying
        @verifying || @unlocked_message
      elsif st.unlocked
        @unlocked_message
      elsif st.progress > 0.0
        @in_progress || @welcome
      else
        @welcome
      end
    end

    private def caption_rich(text : String, size : Float64,
                             color : Color32, family : String?) : RichText
      rt = RichText.new(text).size(size).color(color)
      family ? rt.family(family) : rt
    end

    # Locked/unlocked color pair, cross-faded over PHASE_MS (keyed per
    # slot id). The `_unlock` key missing means "stay on the base".
    private def phase_color(ui : Ui, id : Id, unlocked : Bool,
                            base : Color32, unlock : Color32?) : Color32
      target = unlocked ? (unlock || base) : base
      ui.ctx.animate_style_color(id, "phase", target, PHASE_MS)
    end
  end
end

class Egui::Ui
  # `ui.unlock_slider("Slide to unlock") { … }` — the block fires on
  # unlock; `Response#changed?` reports the same. The verify flow:
  # `verify: true` + per-frame `verified:` flag — unlock parks in the
  # verifying phase (spinner) until the flag flips true.
  def unlock_slider(welcome : String? = nil,
                    in_progress : String? = nil,
                    unlocked_message : String? = nil,
                    verifying : String? = nil,
                    verified_message : String? = nil,
                    label_pos : Symbol = :inside,
                    icon : Symbol? = nil, icon_unlock : Symbol? = nil,
                    threshold : Float64 = 1.0,
                    verify : Bool = false, verified : Bool = false,
                    id : String? = nil,
                    &on_unlock : -> Nil) : Response
    add(UnlockSlider.new(welcome, in_progress, unlocked_message,
      verifying, verified_message, label_pos, icon, icon_unlock,
      threshold, verify, verified, id, &on_unlock))
  end

  def unlock_slider(welcome : String? = nil,
                    in_progress : String? = nil,
                    unlocked_message : String? = nil,
                    verifying : String? = nil,
                    verified_message : String? = nil,
                    label_pos : Symbol = :inside,
                    icon : Symbol? = nil, icon_unlock : Symbol? = nil,
                    threshold : Float64 = 1.0,
                    verify : Bool = false, verified : Bool = false,
                    id : String? = nil) : Response
    add(UnlockSlider.new(welcome, in_progress, unlocked_message,
      verifying, verified_message, label_pos, icon, icon_unlock,
      threshold, verify, verified, id) { })
  end
end

# <unlock_slider> — the exml face of UnlockSlider: every option is an
# attribute (interpolated from the store like any markup value), the
# unlock event is `on_unlock="action"`, skins come through the `class`
# attr (ECSS rules on that element class — see the demo
# examples/unlock_slider.cr). NOT cacheable: drag/animation state.
widget :unlock_slider do |node, ui, ctx, rt, r|
  attr = ->(key : String) : String? do
    (raw = node.attrs[key]?) ? rt.interpolate(raw) : nil
  end
  num = ->(key : String, fallback : Float64) do
    attr.call(key).try(&.to_f?) || fallback
  end
  verifying = attr.call("verifying")
  verified_flag = attr.call("verified")
  w = Egui::UnlockSlider.new(
    welcome: attr.call("welcome"),
    in_progress: attr.call("in_progress"),
    unlocked_message: attr.call("unlocked"),
    verifying: verifying,
    verified_message: attr.call("verified_message"),
    label_pos: Egui::UnlockSlider.parse_label_pos(
      attr.call("label_pos") || "inside"),
    icon: Egui::UnlockSlider.parse_icon(attr.call("icon")),
    icon_unlock: Egui::UnlockSlider.parse_icon(attr.call("icon_unlock")),
    threshold: num.call("threshold", 1.0),
    # The verify flow is implied by the attrs that drive it (the store
    # bool spells "true"/"false" through interpolation, the exml
    # convention — `rt.interpolate(...) == "true"`).
    verify: !verifying.nil? || !verified_flag.nil?,
    verified: verified_flag == "true",
    id: node.path,
  ) do
    if (act = attr.call("on_unlock"))
      rt.fire(act)
    end
  end
  w.element_class = node.attrs["class"]?
  ui.add(w)
end
