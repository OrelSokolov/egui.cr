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

require "yaml"
require "./shell"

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
    end
  end
end
