# `octo create` — scaffold a working project from templates/phone or
# templates/desktop: a runnable app (window layout included), octo.yml,
# shard.yml with a path dependency on the framework checkout octo was
# run from (swap to the git dependency when the framework is
# published), README with the command cheat-sheet.

require "./config"
require "./appicon"

module Egui
  module Cmd
    module Create
      TARGETS = {"phone", "desktop"}

      def self.create(name : String, target : String,
                      framework_dir : String = FRAMEWORK_ROOT,
                      dest_root : String = Dir.current) : String
        unless TARGETS.includes?(target)
          raise "unknown target #{target} (known: #{TARGETS.join(", ")})"
        end
        unless name =~ /\A[a-z][a-z0-9_]*\z/i
          raise "project name must be alphanumeric/underscore (got: #{name})"
        end

        dest = File.expand_path(name, dest_root)
        if Dir.exists?(dest) && !Dir.empty?(dest)
          raise "#{dest} already exists and is not empty"
        end

        template = File.join(framework_dir, "templates", target)
        unless Dir.exists?(template)
          raise "template not found: #{template}"
        end

        Cmd.log("creating #{dest} (#{target} template)")
        Dir.mkdir_p(dest)
        config = Config.defaults(name)
        config.display_name = name.gsub('_', ' ').capitalize
        copy_tree(template, dest)

        # The template's assets/icon.png is the framework's placeholder
        # "E" — without this every scaffold would ship the same icon,
        # and shard.yml's appicon entry would pre-empt the «letter +
        # gradient» fallback in the builders. Regenerate it as this
        # project's own letter icon (the display name's first letter);
        # the template's E survives only when the host has no SVG
        # rasterizer (warned by gradient_png).
        assets_dir = File.join(dest, "assets")
        if png = AppIcon.gradient_png(config.display_name, assets_dir)
          File.rename(png, File.join(assets_dir, "icon.png"))
          File.delete(File.join(assets_dir, "appicon.svg"))
        end

        # __NAME__/__TITLE__/__ID__ substitution in the template's text
        # files (main.cr, app.cr, README.md, main.exml)
        subs = {"__NAME__" => name, "__TITLE__" => config.display_name,
                "__ID__" => config.id}
        Dir.glob(File.join(dest, "**", "*.{cr,md,exml}")).each do |path|
          next if File.directory?(path)
          text = File.read(path)
          subs.each { |k, v| text = text.gsub(k, v) }
          File.write(path, text)
        end

        # per-project files with tokens filled in
        File.write(File.join(dest, "octo.yml"),
          config.to_yaml_string(framework_dir))
        File.write(File.join(dest, "shard.yml"), shard_yml(name, framework_dir))
        dest
      end

      private def self.shard_yml(name : String, framework_dir : String) : String
        <<-YAML
          # octo project — build with the octo CLI from the egui.cr
          # framework (see octo.yml `framework:`).
          name: #{name}
          version: 0.1.0
          crystal: ">= 1.10.0"

          dependencies:
            # Path dependency for local development. When the framework
            # is published, swap to:
            #   github: OrelSokolov/egui.cr
            egui-cr:
              path: #{framework_dir}

          # The app icon — the carat key: carat uses it for desktop
          # launchers, octo renders the Android/iOS icon sets from it
          # (assets/icon.png ships with the template).
          assets:
            appicon: assets/icon.png
        YAML
      end

      # Plain copy (template files are already correct except the
      # generated octo.yml/shard.yml).
      private def self.copy_tree(src : String, dest : String) : Nil
        Dir.each_child(src) do |child|
          s = File.join(src, child)
          d = File.join(dest, child)
          if File.directory?(s) && !File.symlink?(s)
            Dir.mkdir_p(d)
            copy_tree(s, d)
          else
            File.copy(s, d)
          end
        end
      end
    end
  end
end
