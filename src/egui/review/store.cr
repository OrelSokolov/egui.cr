# Review store: the on-disk half of the review inspector
# (review_inspector.cr) — one JSON document per APPLICATION plus the
# area screenshots, under `reviews/` in the app's project root:
#
#   reviews/reviews.json                      — the document (schema v1)
#   reviews/shots/<page>/<review_id>.png      — area screenshots
#
# The directory resolves `ENV["EGUI_REVIEWS"]` → the parent of the
# binary's directory when it looks like an octo project (a dev binary
# lives in `<project>/bin/`, the project root one level up) → the
# cwd. Reviews belong to the APPLICATION (page ids collide across
# octo apps), never to the shared framework repo.
#
# A review is the AI-context quad the inspector captures: the widget
# list of the selected region (kind/class/id/label/rect), framework
# data (program/title/page + window/dpr), the area screenshot (PNG +
# pixel digest) and the human comment. `stale` marks a review whose
# REFRESH re-capture differed from the stored digest — the UI only
# allows deleting stale reviews (plus the page-wide clear).
#
# Dev-only machinery: reachable solely through the review inspector
# panel, which the driver gates behind `inspector_enabled` (off in
# release-shaped runs that never open a panel). The document loads
# lazily on first access and saves (atomically: tmp + rename) on
# every mutation; a corrupt file warns to STDERR and starts empty —
# the next save overwrites it, the price of a hand-edited file.

require "json"
require "random/secure"

module Egui
  module Review
    # One widget of the reviewed region, as the inspector saw it at
    # capture time (Inspector::WidgetMeta flattened; `kind` "?" and an
    # auto-id short label for widgets that never interacted).
    struct WidgetRef
      include JSON::Serializable

      getter kind : String
      # The most specific style class ("record.btn"); "" when none.
      getter klass : String
      # The explicit id, if the widget had one.
      getter id : String?
      getter label : String?
      getter x : Float64
      getter y : Float64
      getter w : Float64
      getter h : Float64

      def initialize(meta : Inspector::WidgetMeta?, rect : Rect)
        if meta
          @kind = meta.kind
          @klass = meta.display_class.to_s
          @id = meta.id_name
          @label = meta.label
        else
          # Rect-only hit: no interact this frame → no recorded meta.
          @kind = "?"
          @klass = ""
          @id = nil
          @label = nil
        end
        @x = rect.left
        @y = rect.top
        @w = rect.width
        @h = rect.height
      end

      # "button #save · Save · .record.btn" — the parts that exist.
      def display_name : String
        name = @id ? "#{@kind} ##{@id}" : @kind
        name += " · #{@label}" if (l = @label) && !l.empty?
        name += " · .#{@klass}" unless @klass.empty?
        name
      end

      def region : Rect
        Rect.from_min_size(Pos2.new(@x, @y), Vec2.new(@w, @h))
      end
    end

    # The framework half of the context: what app and what page the
    # region belonged to when captured.
    struct FrameworkInfo
      include JSON::Serializable

      getter program : String
      getter title : String
      getter page : String

      def initialize(@program, @title, @page)
      end
    end

    struct Review
      include JSON::Serializable

      getter id : String
      getter created_at : String
      property comment : String
      getter x : Float64
      getter y : Float64
      getter w : Float64
      getter h : Float64
      getter dpr : Float64
      getter window_w : Float64
      getter window_h : Float64
      getter stale : Bool
      # Path relative to the reviews dir ("shots/<page>/<id>.png").
      getter screenshot : String?
      # SHA1 hex of the captured region's RGBA bytes — REFRESH's
      # staleness oracle.
      getter digest : String?
      getter framework : FrameworkInfo
      getter widgets : Array(WidgetRef)

      def initialize(@comment, region : Rect, @dpr, window : Vec2,
                     @framework : FrameworkInfo, @widgets,
                     @screenshot = nil, @digest = nil)
        @id = "r_#{Time.utc.to_unix_ms.to_s(36)}_#{Random::Secure.hex(2)}"
        @created_at = Time.utc.to_rfc3339
        @x = region.left
        @y = region.top
        @w = region.width
        @h = region.height
        @window_w = window.x
        @window_h = window.y
        @stale = false
      end

      def region : Rect
        Rect.from_min_size(Pos2.new(@x, @y), Vec2.new(@w, @h))
      end

      # The stored screenshot path with the page-safe name baked in
      # (page "main/notes" → "main_notes"): set once the PNG lands.
      def screenshot_name : String
        "shots/#{FrameworkPage.safe_name(framework.page)}/#{id}.png"
      end

      def mark_stale(new_digest : String?) : Nil
        @stale = true
        @digest = new_digest
      end

      def attach_screenshot(digest : String) : Nil
        @screenshot = screenshot_name
        @digest = digest
      end

      # The agent-facing text (the panel's «Copy»): the review as a
      # markdown block for a pasting into an AI session — the screenshot
      # as its ABSOLUTE path, the agent reads the PNG itself.
      def to_prompt(screenshot_path : String?) : String
        String.build do |io|
          io << "## Review of " << framework.page << " (" << framework.program << ")\n"
          io << (comment.empty? ? "(no comment)" : comment) << '\n'
          io << "Region: " << w.round.to_i << "×" << h.round.to_i << " at (" \
            << x.round.to_i << ", " << y.round.to_i << ") · dpr " << dpr \
            << " · window " << window_w.round.to_i << "×" << window_h.round.to_i << '\n'
          io << "Stale: the current screen differs from the screenshot\n" if stale
          io << "Screenshot: " << screenshot_path << '\n' if screenshot_path
          if widgets.empty?
            io << "Widgets: none in the region\n"
          else
            io << "Widgets (" << widgets.size << "):\n"
            widgets.each do |w|
              io << "- " << w.display_name << " — " << w.w.round.to_i << "×" \
                << w.h.round.to_i << " @ (" << w.x.round.to_i << ", " \
                << w.y.round.to_i << ")\n"
            end
          end
        end
      end
    end

    # page helpers shared by the store paths
    module FrameworkPage
      # "main/notes" → "main_notes" — a filesystem-safe directory name.
      def self.safe_name(page_id : String) : String
        page_id.gsub('/', '_')
      end
    end

    class Store
      getter dir : String

      @pages = {} of String => Array(Review)
      @loaded = false

      def initialize(@dir)
      end

      # The reviews dir: `EGUI_REVIEWS` → the octo project root (the
      # binary's parent's parent, when `app/pages` sits there) → cwd.
      # Matches the ecss session's next-to-the-binary anchoring (a dev
      # binary lives in `<project>/bin/`) but resolves one level up,
      # so `reviews/` lands in the project ROOT, next to `app/`.
      def self.resolve_dir : String
        if (env = ENV["EGUI_REVIEWS"]?) && !env.empty?
          return env
        end
        bin_dir = File.dirname(File.expand_path(PROGRAM_NAME))
        parent = File.dirname(bin_dir)
        if File.directory?(File.join(parent, "app", "pages"))
          return File.join(parent, "reviews")
        end
        File.join(Dir.current, "reviews")
      end

      def self.default : Store
        new(resolve_dir)
      end

      # --- document I/O ------------------------------------------------------

      private def load : Nil
        return if @loaded
        @loaded = true
        path = json_path
        return unless File.file?(path)
        begin
          doc = JSON.parse(File.read(path))
          @pages = doc["pages"].as_h.each_with_object({} of String => Array(Review)) do |(k, v), acc|
            arr = [] of Review
            v.as_a.each { |r| arr << Review.from_json(r.to_json) }
            acc[k] = arr
          end
        rescue ex
          # A hand-edited or truncated document: warn, start empty. The
          # next save overwrites — dev tool, keep it simple.
          STDERR.puts "[review] #{path}: parse failed (#{ex.class}) — starting empty"
          @pages = {} of String => Array(Review)
        end
      end

      private def save : Nil
        Dir.mkdir_p(@dir)
        body = String.build do |io|
          JSON.build(io) do |json|
            json.object do
              json.field "version", 1
              json.field "pages" do
                json.object do
                  @pages.each do |page, reviews|
                    json.field page do
                      json.array { reviews.each(&.to_json(json)) }
                    end
                  end
                end
              end
            end
          end
        end
        tmp = "#{json_path}.tmp"
        File.write(tmp, body)
        File.rename(tmp, json_path)
      end

      private def json_path : String
        File.join(@dir, "reviews.json")
      end

      # --- the panel's API ---------------------------------------------------

      def for_page(page_id : String) : Array(Review)
        load
        @pages[page_id]? || [] of Review
      end

      def add(page_id : String, review : Review) : Review
        load
        (@pages[page_id] ||= [] of Review) << review
        save
        review
      end

      # REFRESH result: mark stale when the fresh digest differs.
      # Returns true if the review became stale, false if it stayed
      # fresh (equal digests), nil if the id is unknown.
      def mark_stale(page_id : String, id : String,
                     new_digest : String?) : Bool?
        load
        return nil unless (reviews = @pages[page_id]?)
        # Array of structs: `find` yields a copy — mutate through the
        # index or the mark never reaches the array.
        index = reviews.index(&.id.==(id))
        return nil unless index
        review = reviews[index]
        if review.digest == new_digest
          false
        else
          review.mark_stale(new_digest)
          reviews[index] = review
          save
          true
        end
      end

      def delete(page_id : String, id : String) : Bool
        load
        return false unless (reviews = @pages[page_id]?)
        return false unless (review = reviews.find(&.id.==(id)))
        reviews.delete(review)
        @pages.delete(page_id) if reviews.empty?
        if (path = screenshot_path(review))
          File.delete(path)
        end
        save
        true
      end

      def clear_page(page_id : String) : Nil
        load
        return unless (reviews = @pages.delete(page_id))
        reviews.each do |review|
          if (path = screenshot_path(review))
            File.delete(path)
          end
        end
        shots = File.join(@dir, "shots", FrameworkPage.safe_name(page_id))
        Dir.delete(shots) if Dir.empty?(shots)
        save
      end

      # Absolute path of a review's PNG (nil when it has none yet).
      def screenshot_path(review : Review) : String?
        review.screenshot.try { |rel| File.join(@dir, rel) }
      end

      # Where the capture writes a (not yet attached) review's PNG —
      # `review.screenshot_name` relative to the dir; mkdir_p the page
      # subdir so the PNG lands on the first try.
      def screenshot_path_for(review : Review) : String
        path = File.join(@dir, review.screenshot_name)
        Dir.mkdir_p(File.dirname(path))
        path
      end

      def attach(page_id : String, review : Review,
                 digest : String) : Nil
        # The PNG is already at screenshot_path_for; link it to the
        # review and persist.
        review.attach_screenshot(digest)
        save
      end

      # Drop a not-yet-saved review's PNG (the dialog's «Отмена»).
      def discard_screenshot(review : Review) : Nil
        path = File.join(@dir, review.screenshot_name)
        File.delete(path) if File.file?(path)
      end
    end
  end
end
