# Region capture for the review inspector: the frame readback seam
# between the core (headless specs link it without a driver) and the
# native backbuffer grab. The driver installs two procs —
# `request` (arm a readback of the NEXT committed frame) and `poll`
# (take the stashed RGBA frame, or nil while in flight) — the core
# crops the region, PNG-encodes it and digests the pixels.
#
# The crop scales by dpr: widget rects live in logical points, the
# readback comes in framebuffer pixels (dpr = fb_w / screen.width at
# capture time). The caller owns the clean-frame contract: the frame
# after `request` must paint no review chrome (selection rect, scrim,
# dialog) — the inspector suppresses its overlays for that frame and
# opens the dialog only once the poll lands.
#
# Unavailable (no driver, Vulkan/iOS stubs): `available?` is false and
# `request` is a no-op — the panel says screenshots are off and still
# records widget data + comment.

require "digest/sha1"
require "../capybara/png"

module Egui
  module Review
    class Capture
      # The pixel frame the driver stashed: (fb width, fb height, RGBA
      # top-down bytes — the caller must copy out before `free`).
      alias Frame = {Int32, Int32, Bytes}

      class_getter? request_fn : Proc(Nil)? = nil
      class_getter? poll_fn : Proc(Frame?)? = nil

      def self.install(request : Proc(Nil), poll : Proc(Frame?)) : Nil
        @@request_fn = request
        @@poll_fn = poll
      end

      def self.available? : Bool
        !@@request_fn.nil? && !@@poll_fn.nil?
      end

      # In-flight marker: one capture at a time (the shim's state
      # machine is single-slot; a second request while pending would
      # be refused by the shim anyway — this keeps the core honest).
      class_getter? pending : Bool = false

      # Frames waited for the readback so far: the shim needs one
      # committed frame (Metal: two — the first call only retains the
      # drawable). A platform stub (Vulkan, iOS Metal) never answers;
      # after MAX_WAIT frames the capture gives up as an empty shot.
      MAX_WAIT = 4
      @@wait = 0

      def self.request : Bool
        return false unless fn = @@request_fn
        return false if @@pending
        fn.call
        @@wait = 0
        @@pending = true
        true
      end

      # A landed capture: the cropped region's PNG + pixel digest and
      # the dpr it was taken at.
      struct Shot
        getter png : Bytes
        getter digest : String
        getter dpr : Float64
        getter px_w : Int32
        getter px_h : Int32

        def initialize(@png, @digest, @dpr, @px_w, @px_h)
        end
      end

      # Call every frame while `pending?`: nil until the frame lands
      # (the shim needs one committed frame after the request), then
      # the cropped Shot. `region` is in logical points, `screen` is
      # the logical screen rect (the dpr reference).
      def self.poll(region : Rect, screen : Rect) : Shot?
        return nil unless @@pending
        return nil unless poll = @@poll_fn
        unless (frame = poll.call)
          # Not landed yet — or never will (a platform stub).
          if (@@wait += 1) >= MAX_WAIT
            @@pending = false
            return Shot.new(Capybara::PNG.encode_rgba(Bytes.empty, 0, 0),
              Digest::SHA1.hexdigest(Bytes.empty), 1.0, 0, 0)
          end
          return nil
        end
        fb_w, fb_h, px = frame
        @@pending = false
        dpr = screen.width > 0.0 ? fb_w.to_f64 / screen.width : 1.0
        # Clamp the logical region to the screen before scaling so a
        # drag past the edge can't read outside the buffer.
        clipped = region.intersect(screen)
        x0 = ((clipped.min.x * dpr).round.to_i.clamp(0, fb_w))
        y0 = ((clipped.min.y * dpr).round.to_i.clamp(0, fb_h))
        x1 = ((clipped.max.x * dpr).round.to_i.clamp(0, fb_w))
        y1 = ((clipped.max.y * dpr).round.to_i.clamp(0, fb_h))
        w = x1 - x0
        h = y1 - y0
        if w <= 0 || h <= 0
          return Shot.new(Capybara::PNG.encode_rgba(Bytes.empty, 0, 0),
            Digest::SHA1.hexdigest(Bytes.empty), dpr, 0, 0)
        end
        # Row-wise copy: the source is packed fb_w-wide, the crop is
        # its own w-wide buffer.
        crop = Bytes.new(w * h * 4)
        h.times do |row|
          dst = crop.to_unsafe + row * w * 4
          src = px.to_unsafe + ((y0 + row) * fb_w + x0) * 4
          dst.copy_from(src, w * 4)
        end
        Shot.new(Capybara::PNG.encode_rgba(crop, w, h),
          Digest::SHA1.hexdigest(crop), dpr, w, h)
      end
    end
  end
end
