# EXML `<img src alt width height fit blur>` — a picture FILE in markup,
# the folder_gallery tile contract 1:1 (off-frame decode included).
#
#   <img src="posters/moon.jpg" width="330" height="473" alt="Moon"/>
#
# `src` is a filesystem path — absolute as-is, relative resolved
# against the document's directory (HTML document semantics; the
# renderer tracks the file #render_routes renders). `width`/`height`
# are the box in points (interpolatable); when omitted the decoded
# pixel size is the box (100×100 until then — layout jumps once, the
# no-dimensions HTML behavior). `fit` is CSS object-fit's three
# useful values — `cover` (the default: central source crop in uv,
# the spaces_arena posters), `contain` (letterboxed sub-rect) and
# `fill` (stretch, the CSS default).
#
# Lifecycle states (Context#load_image_async — the Isolated-context
# worker of image_loader.cr; decoding NEVER runs on the frame fiber):
#
#   * loading — a rotating arc spinner, NO background (folder_
#     gallery's tile): 3 turns/s off input.time, the handler pumps
#     frames while the worker is busy (the inflight-loop contract —
#     the loop does not sleep until the image lands);
#   * failed — a flat gray placeholder (the HTML alt semantics
#     adapted: `alt` is accepted for converter parity, its TEXT is
#     never rendered);
#   * ready — the picture, object-fit into the box.
#
#   * `alt` — accepted (HTML parity), not rendered: failed shows the
#     gray placeholder, not the text.
#
# `blur="R"` or ecss `filter: blur(Rpx)` (the class-token chain — the
# CSS spelling of the same knob, parsed into the `blur` style key):
# the ready picture draws through
# the blur pipelines (Dual Kawase on the GPU — a down/up resolution
# pyramid, screen-anchored; the capybara CPU raster runs its own
# 9×9-tap kernel). The SOURCE texture blurs — this is not backdrop-filter
# (no framebuffer readback; see plans/todo/css-parity-scroll.md).
require "./exml"

module Egui
  module Exml
    # The `<img>` box: explicit attrs win; else the decoded pixel
    # size; else the 100×100 pending placeholder (same default shape
    # as `<svg>`'s 24 square).
    def self.img_box(node : Node, rt : Runtime,
                     intrinsic : Vec2?) : Vec2
      w = node.attrs["width"]?.try { |a| rt.interpolate(a).to_f? }
      h = node.attrs["height"]?.try { |a| rt.interpolate(a).to_f? }
      return Vec2.new(w || h || 100.0, h || w || 100.0) if w || h
      intrinsic || Vec2.new(100.0, 100.0)
    end

    # Resolve `src` against the document the renderer is walking.
    def self.img_path(src : String, renderer : Renderer) : String
      return src if src.starts_with?('/')
      if (base = renderer.doc_path) && !base.empty?
        File.expand_path(src, File.dirname(base))
      else
        src
      end
    end

    # The failed-path placeholder: flat light gray, no rounding (an
    # HTML img has no chrome of its own).
    IMG_PLACEHOLDER = Color32.rgb(0xD9, 0xD9, 0xDE)

    # The `<img>` rounding — CSS replaced-element `border-radius`: the
    # radius clips the PICTURE, not just an eventual chrome. Two
    # sources, first-wins:
    #
    #   * the `rounding` attr (engine spelling, store-interpolatable):
    #     a number, the 1-4 corner shorthand, or "capsule";
    #   * the element's ecss `class` tokens — their `rounding`/
    #     `border-radius` key (base state: an `<img>` has no
    #     interaction states), resolved through the cached
    #     StyleSheet#resolve_chain exactly like a widget's
    #     element_class chain.
    #
    # nil = no clipping (the plain quad). "capsule"/"50%" resolve to
    # half the box's short side — only here is the size known.
    def self.img_rounding(node : Node, rt : Runtime, ctx : Context,
                          rect : Rect) : CornerRadii?
      if (a = node.attrs["rounding"]?)
        v = rt.interpolate(a).strip
        return CornerRadii.uniform({rect.width, rect.height}.min / 2.0) \
          if v == "capsule" || v == "50%"
        return CornerRadii.parse?(v) || v.to_f64?.try { |n|
          CornerRadii.uniform(n) if n > 0.0
        }
      end
      raw = node.attrs["class"]?
      return nil unless raw && !raw.empty?
      cls = raw.includes?('{') ? rt.interpolate(raw) : raw
      tokens = cls.strip.split
      return nil if tokens.empty?
      vars = ctx.stylesheet.resolve_chain(tokens)
      if (c = vars.rounding_corners?("rounding", rect))
        c
      elsif (px = vars.rounding_px("rounding", rect, 0.0)) > 0.0
        CornerRadii.uniform(px)
      end
    end
    # The `<img>` blur radius — TWO sources, first-wins (the same
    # order #img_rounding uses):
    #
    #   * the `blur` attr (engine spelling, interpolatable);
    #   * the element's ecss `filter: blur(Rpx)` — parsed into the same
    #     `blur` key (see Ecss each_decl), read off the class-token
    #     chain through the cached StyleSheet#resolve_chain.
    #
    # 0 = the sharp picture.
    def self.img_blur(node : Node, rt : Runtime, ctx : Context) : Float64
      if (a = node.attrs["blur"]?)
        return (rt.interpolate(a).to_f? || 0.0)
      end
      raw = node.attrs["class"]?
      return 0.0 unless raw && !raw.empty?
      cls = raw.includes?('{') ? rt.interpolate(raw) : raw
      tokens = cls.strip.split
      return 0.0 if tokens.empty?
      ctx.stylesheet.resolve_chain(tokens).f64?("blur") || 0.0
    end
  end
end

widget "img" do |node, ui, ctx, rt, r|
  src = rt.interpolate(node.attrs["src"]? || "")
  next if src.empty?
  path = Egui::Exml.img_path(src, r)

  intrinsic = ctx.async_image_size(path)
  box = Egui::Exml.img_box(node, rt, intrinsic)
  rect = ui.allocate_at_least(box)
  painter = ui.painter
  # The rounded bracket wraps ALL painting states (picture, blur,
  # placeholder, spinner): CSS clips the whole element box, whatever
  # it currently shows.
  radii = Egui::Exml.img_rounding(node, rt, ctx, rect)
  mark = radii && radii.max > 0.0 ? painter.clip_mark : nil

  # scaled decode, ALWAYS: a declared box (×ppp, the texture must
  # stay crisp on a dense display) is the decode cap — a 48 MP photo
  # behind a 300 px tile never materializes full-frame. No box (no
  # width/height attrs) → the intrinsic size IS the box → full frame.
  declared = !node.attrs["width"]?.nil? || !node.attrs["height"]?.nil?
  box_w = declared ? (box.x * ctx.pixels_per_point).ceil.to_i32 : nil
  box_h = declared ? (box.y * ctx.pixels_per_point).ceil.to_i32 : nil

  # submit (the loader dedups per box — the same box is a no-op) +
  # drain-finished (the poll) + the cached texture id. The size and
  # state queries carry the SAME box: with a declared box they must
  # answer the box slot (a path can hold a landed full frame in its
  # own slot — a different decode, wrong aspect for this quad).
  tex = ctx.load_image_async(path, box_w, box_h)
  if tex > 0 && (sz = ctx.async_image_size(path, box_w, box_h))
    # `filter: blur(Rpt)` (CSS): the Gaussian blur pipeline — the
    # source texture blurs, the framebuffer is never read back. The
    # radius comes from the `blur` attr or the class's
    # `filter: blur(Rpx)` (Exml.img_blur).
    blur = Egui::Exml.img_blur(node, rt, ctx)
    case rt.interpolate(node.attrs["fit"]? || "cover")
    when "fill"
      # stretch, aspect ignored — the CSS object-fit default
      blur > 0.0 ? painter.image_blur(tex, rect, radius: blur) :
        painter.image(rect, tex)
    when "contain"
      # whole source, aspect kept — letterbox inside the box
      k = {box.x / sz.x, box.y / sz.y}.min
      dw = sz.x * k
      dh = sz.y * k
      inner = Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.min.x + (box.x - dw) / 2.0,
          rect.min.y + (box.y - dh) / 2.0),
        Egui::Vec2.new(dw, dh))
      blur > 0.0 ? painter.image_blur(tex, inner, radius: blur) :
        painter.image(inner, tex)
    else # "cover": fill the box, center-crop the source in uv
      scale = {box.x / sz.x, box.y / sz.y}.max
      vw = box.x / scale
      vh = box.y / scale
      uv = Egui::Rect.from_min_size(
        Egui::Pos2.new((sz.x - vw) / 2.0 / sz.x, (sz.y - vh) / 2.0 / sz.y),
        Egui::Vec2.new(vw / sz.x, vh / sz.y))
      blur > 0.0 ? painter.image_blur(tex, rect, uv, blur) :
        painter.image(rect, tex, uv)
    end
  elsif ctx.async_image_state(path, box_w, box_h) == :failed
    # alt semantics adapted: gray placeholder, no text
    painter.rect(rect, 0.0, Egui::Exml::IMG_PLACEHOLDER)
  else
    # loading: the folder_gallery tile spinner — a rotating arc, no
    # background; frames keep coming while the worker is busy
    ctx.request_repaint
    tau = 2.0 * Math::PI
    angle = (ctx.input.time * tau / 3.0) % tau
    radius = {box.x, box.y}.min * 0.16
    radius = {radius, 22.0}.min
    painter.arc(rect.center, radius, angle, angle + tau * 0.3, 3.0,
      ui.style.visuals.text_color)
  end
  painter.clip_apply(mark, rect, radii.not_nil!) if mark
end
