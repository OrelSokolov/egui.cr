# The project's app icon — the carat contract (`assets: appicon:` in
# shard.yml) extended to the platform builds: a project declares its
# icon once and every octo artifact renders from it (Android mipmap
# set, iOS AppIcon PNGs) instead of the framework's fallback "E".
# carat itself is desktop-only (launchers, .ico/.icns); octo covers
# the mobile targets with the SAME key, so a shard installed through
# carat and an app built through octo agree on one icon source.
#
# PNG only: the rescale runs through the host tools (sips on macOS,
# ImageMagick on Linux) — the CLI is stdlib-only and carries no SVG
# rasterizer, so an SVG appicon warns and the builders fall back to
# the framework icon (carat's Linux desktop can still use the SVG).
#
# The no-appicon fallback is the «letter + gradient» icon (the curated
# uiGradients set in src/octo/gradients.cr): the first letter of the
# app's display name on a fixed gradient — see gradient_png.

require "yaml"
require "./shell"
require "../../octo/gradients"

module Egui
  module Cmd
    module AppIcon
      PNG_SIG = Bytes[137, 80, 78, 71, 13, 10, 26, 10]

      # Resolve shard.yml `assets: appicon:` in the project: the
      # absolute path of a PNG icon, or nil when the project declares
      # none (or the entry is unusable — warned, the build continues
      # with the framework icon).
      def self.resolve(project_dir : String) : String?
        shard = File.join(project_dir, "shard.yml")
        return nil unless File.file?(shard)
        rel = YAML.parse(File.read(shard))["assets"]?
          .try(&.["appicon"]?).try(&.to_s)
        return nil if rel.nil? || rel.empty?
        src = Path[rel].absolute? ? rel : File.expand_path(rel, project_dir)
        unless File.file?(src)
          Cmd.warning("shard.yml assets:appicon not found: #{rel} — building with the framework icon")
          return nil
        end
        return src if png?(src)
        Cmd.warning("shard.yml assets:appicon must be a PNG (#{rel}) — building with the framework icon")
        nil
      end

      def self.png?(path : String) : Bool
        File.open(path) do |f|
          head = Bytes.new(8)
          f.read(head) == 8 && head == PNG_SIG
        end
      end

      # Rescale a PNG to px×px into `out` with the host tool: sips
      # (macOS, ships with the OS), else ImageMagick (convert, magick —
      # Linux hosts). Raises when nothing is available — the icon is
      # part of the artifact, not an optional garnish.
      def self.resize(src : String, px : Int32, dest : String) : Nil
        if {{ flag?(:darwin) }} && Cmd.which("sips")
          Cmd.run("sips", "-z", px.to_s, px.to_s, src, "--out", dest, echo: false)
        elsif tool = Cmd.which("convert") || Cmd.which("magick")
          Cmd.run(tool, src, "-resize", "#{px}x#{px}", dest, echo: false)
        else
          raise "no PNG rescaler for the app icon (tried sips, convert, magick) — install ImageMagick"
        end
      end

      # The «letter + gradient» fallback for apps without an
      # `assets: appicon:`: the palette is picked by the first letter
      # of the display name (Octo::Gradients.for_name), baked to a
      # 512px PNG and cached as <bdir>/appicon.png. The SVG→PNG
      # rasterization is best-effort with the host tools (qlmanage on
      # macOS, rsvg-convert / inkscape / ImageMagick elsewhere — the
      # CLI stays stdlib-only, no NanoSVG); nil when the host has no
      # rasterizer and the caller keeps the framework "E" (warned).
      def self.gradient_png(display_name : String, bdir : String) : String?
        Dir.mkdir_p(bdir)
        svg = File.join(bdir, "appicon.svg")
        png = File.join(bdir, "appicon.png")
        svg_text = Octo::Gradients.svg(Octo::Gradients.for_name(display_name), 512)
        File.write(svg, svg_text) unless File.file?(svg) && File.read(svg) == svg_text
        return png if File.file?(png) &&
                      File.info(png).modification_time > File.info(svg).modification_time
        return png if rasterize_svg(svg, png, 512)
        Cmd.warning("no SVG rasterizer for the gradient app icon (tried qlmanage, rsvg-convert, inkscape, magick, convert) — building with the framework icon")
        nil
      end

      # Bake an SVG to px×px PNG with the first working host tool
      # (qlmanage writes <svg>.png next to the source — renamed into
      # place). True when a valid PNG sits at `png` afterwards.
      private def self.rasterize_svg(svg : String, png : String, px : Int32) : Bool
        candidates = [] of Tuple(String, Array(String))
        if {{ flag?(:darwin) }} && (ql = Cmd.which("qlmanage"))
          candidates << {ql, ["-t", "-s", px.to_s, "-o", File.dirname(svg), svg]}
        end
        if rsvg = Cmd.which("rsvg-convert")
          candidates << {rsvg, ["-w", px.to_s, "-h", px.to_s, "-o", png, svg]}
        end
        if inkscape = Cmd.which("inkscape")
          candidates << {inkscape, ["--export-type=png",
                                    "--export-filename=#{png}",
                                    "--export-width=#{px}", svg]}
        end
        if magick = Cmd.which("magick") || Cmd.which("convert")
          candidates << {magick, [svg, "-resize", "#{px}x#{px}", png]}
        end
        candidates.each do |tool, args|
          next unless Process.run(tool, args, output: IO::Memory.new).success?
          thumb = "#{svg}.png"
          File.rename(thumb, png) if File.file?(thumb)
          return png?(png) if File.file?(png)
        end
        false
      end
    end
  end
end
