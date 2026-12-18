# `octo screens` — конвейер HTML-мокапов (машинерия во фреймворке:
# tools/screens/gen.rb, Ruby ERB). `octo mock gen` — универсальный
# конвертер фрагментов в exml-каркас (tools/screens/html2exml.cr,
# проекту не нужна дизайн-система). Контент живёт в проекте —
# <project>/screens/: screens.rb (конфиг: SCREENS/ICONS/APP_LOGO/
# APP_NAME/ROOT_SCREEN_ID), partials/ (экраны + виджеты, стейты —
# суффиксами _<state>), templates/ (оформление витрины — копируется
# при init, дальше проектное). Конвенции (словарь состояний,
# fragments/, контракт «appbody = только виджеты») держит фреймворк —
# они обязаны эволюционировать вместе с egui.cr.
#
#   octo screens init   scaffold screens/ в текущем каталоге (cwd = проект)
#   octo screens gen    partials → screens/html (витрина + fragments/)
#   octo mock gen       fragments → assets/mock2 (exml + ecss + slots.tsv)
#
# mock gen читает display_name из octo.yml для заголовка витрины
# (env HTML2E_APP); octo.yml при этом не обязателен — имя падает
# обратно в «App».

module Egui
  module Cmd
    module Screens
      def self.init(dest_root : String = Dir.current,
                    framework_dir : String = Cmd::FRAMEWORK_ROOT) : Nil
        dest = File.expand_path("screens", dest_root)
        raise "#{dest} already exists" if Dir.exists?(dest)
        src = File.join(framework_dir, "tools", "screens")
        scaffold = File.join(src, "scaffold")
        templates = File.join(src, "templates")
        {scaffold, templates}.each do |d|
          raise "screens tooling incomplete: #{d} not found" unless Dir.exists?(d)
        end

        Cmd.log("scaffolding #{dest}")
        Dir.mkdir_p(dest)
        copy_tree(scaffold, dest)                       # screens.rb + примеры
        templates_dest = File.join(dest, "templates")
        Dir.mkdir_p(templates_dest)
        copy_tree(templates, templates_dest)
        puts "created: #{dest} (screens.rb, partials/, templates/)"
        puts "  octo screens gen  →  screens/html/index.html"
      end

      def self.gen(framework_dir : String = Cmd::FRAMEWORK_ROOT) : Nil
        raise "not a screens project: screens/screens.rb missing (octo screens init)" \
          unless File.exists?(File.join("screens", "screens.rb"))
        ruby = Cmd.which("ruby") ||
          raise "ruby not found — install Ruby or set PATH"
        Cmd.run_args(ruby, [File.join(framework_dir, "tools", "screens", "gen.rb")])
      end

      def self.mock_gen(framework_dir : String = Cmd::FRAMEWORK_ROOT) : Nil
        raise "no fragments: run `octo screens gen` first" \
          unless Dir.exists?(File.join("screens", "html", "fragments"))
        conv = File.join(framework_dir, "tools", "screens", "html2exml.cr")
        raise "screens tooling incomplete: #{conv} not found" unless File.exists?(conv)
        args = ["run", conv]
        # libxml2 из brew (агентские шеллы без PATH юзера — см. shell.cr)
        args << "--link-flags=-L/opt/homebrew/lib" if Dir.exists?("/opt/homebrew/lib")
        env = {"HTML2E_APP" => app_name}
        Cmd.log(([Cmd.crystal] + args).join(" ") + "  (HTML2E_APP=#{app_name})")
        # inherited stdio (см. Shell.run): ошибки компилятора конвертера
        # должны быть видны до raise, а не проглочены пайпом по умолчанию
        status = Process.run(Cmd.crystal, args, env: env,
          output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
        unless status.success?
          raise "command failed (exit #{status.exit_code}): #{([Cmd.crystal] + args).join(" ")}"
        end
      end

      # display_name из octo.yml, если есть; иначе — «App» (конвертер
      # видит тот же дефолт через env). octo.yml не обязателен.
      private def self.app_name : String
        path = ENV["OCTO_CONFIG"]? || File.join(Dir.current, "octo.yml")
        return "App" unless File.file?(path)
        raw = YAML.parse(File.read(path))
        raw["display_name"]?.try(&.to_s) || "App"
      end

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
