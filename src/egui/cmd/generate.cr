# `octo generate model` — the model generator. Rails-shaped on purpose:
# the field grammar matches Rails/crails (`name:type`, `:index`/`:uniq`
# suffixes, `{limit}` / `{precision,scale}` modifiers, `references`), so
# skills transfer between the CLIs and migrations land in the same
# shape the crails generators emit.
#
#   octo g model Cat name:string weight:float owner:references
#
# Output (octo project conventions — the quick-sync layout):
#   db/migrate/<stamp>_create_cats.cr   migration (t.timestamps always,
#                                       references carry foreign_key)
#   src/models/cat.cr                   AR stub (belongs_to for refs)
#   src/models.cr                       barrel: require "active_record_cr"
#                                       + require "./models/*"
#   <entry>                             the octo.yml entry patched with
#                                       `require "<relative>/models"`
#   shard.yml                           active_record_cr dep added when
#                                       missing (then `shards install`)
#
# The DB wiring stays app code — establish_connection and the
# automigrate at boot (the quick-sync splash pattern) are not the
# generator's business.

require "./config"

module Egui
  module Cmd
    module Generate
      # ── inflection ─────────────────────────────────────────────────
      # The active_support.cr minimal slice, ported verbatim so octo and
      # crails tableize identically (stdlib-only: the CLI must not
      # require the shard).
      module Inflector
        PLURAL_RULES = {
          /(s)tudy$/              => "\\1tudies",
          /(matr)ix$/             => "\\1ices",
          /(vert|ind)ex$/         => "\\1ices",
          /(x|ch|ss|sh)$/         => "\\1es",
          /([^aeiouy]|qu)y$/      => "\\1ies",
          /(?:([^f])fe|([lr])f)$/ => "\\1\\2ves",
          /(hive)$/               => "\\1s",
          /([^o])o$/              => "\\1oes",
          /(.*)$/                 => "\\1s",
        }
        SINGULAR_RULES = {
          /(matr)ices$/        => "\\1ix",
          /(vert|ind)ices$/    => "\\1ex",
          /(x|ch|ss|sh)es$/    => "\\1",
          /([^aeiouy]|qu)ies$/ => "\\1y",
          /(hive)s$/           => "\\1",
          /([^o])oes$/         => "\\1o",
          /(tive)s$/           => "\\1",
          /([lr])ves$/         => "\\1f",
          /(^analy)ses$/       => "\\1sis",
          /(analy)ses$/        => "\\1sis",
          /s$/                 => "",
        }
        UNCOUNTABLES = %w(equipment information rice money species series fish sheep jeans police)
        IRREGULARS   = {
          "person" => "people",
          "man"    => "men",
          "child"  => "children",
          "sex"    => "sexes",
          "move"   => "moves",
        }

        def self.pluralize(word : String) : String
          lower = word.downcase
          return word if UNCOUNTABLES.includes?(lower)
          if irregular = IRREGULARS[lower]?
            return word.ends_with?(word.capitalize) ? irregular.capitalize : irregular
          end
          PLURAL_RULES.each do |rule, replacement|
            next unless word.matches?(rule)
            return word.sub(rule, replacement)
          end
          word + "s"
        end

        def self.singularize(word : String) : String
          lower = word.downcase
          return word if UNCOUNTABLES.includes?(lower)
          IRREGULARS.each do |singular, plural|
            if lower == plural
              return word.ends_with?(word.capitalize) ? singular.capitalize : singular
            end
          end
          SINGULAR_RULES.each do |rule, replacement|
            next unless word.matches?(rule)
            return word.sub(rule, replacement)
          end
          word
        end

        def self.underscore(camel : String) : String
          camel.gsub("::", "/")
            .gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2")
            .gsub(/([a-z\d])([A-Z])/, "\\1_\\2")
            .tr("-", "_")
            .downcase
        end

        def self.camelize(term : String) : String
          term.split("/").map do |part|
            part.split(/[_\-]/).map(&.capitalize).join
          end.join("::")
        end
      end

      # ── field grammar (Rails GeneratedAttribute) ────────────────────
      struct Field
        getter name : String
        getter type : String
        getter limit : Int32?
        getter precision : Int32?
        getter scale : Int32?
        getter? index : Bool
        getter? uniq : Bool
        getter? polymorphic : Bool

        def initialize(@name : String, @type : String, @limit : Int32? = nil,
                       @precision : Int32? = nil, @scale : Int32? = nil,
                       @index : Bool = false, @uniq : Bool = false,
                       @polymorphic : Bool = false)
        end

        def reference? : Bool
          {"references", "belongs_to"}.includes?(@type)
        end
      end

      module Fields
        # The active_record.cr TableDefinition DSL types + the
        # references/belongs_to pseudo-types.
        VALID_TYPES = %w(string text integer bigint float decimal boolean
                         datetime time date json jsonb uuid binary
                         references belongs_to)

        # `title:string{40}:index` → Field; a bare word is `name:string`.
        # Raises with the Rails error text on an unknown type.
        def self.parse(raw : String) : Field
          name, rest = raw.split(":", 2)
          rest ||= "string"
          unless name =~ /\A[a-z_][a-z0-9_]*\z/
            raise "invalid field name '#{name}' (in '#{raw}')"
          end

          index = false
          uniq = false
          if rest.ends_with?(":index")
            rest = rest[0..-7]
            index = true
          elsif rest.ends_with?(":uniq")
            rest = rest[0..-6]
            uniq = true
          end

          limit = precision = scale = nil
          polymorphic = false
          brace = rest.rindex('{')
          if brace && rest.ends_with?('}')
            mods_raw = rest[(brace + 1)..-2]? || ""
            rest = rest[0...brace]
            nums = [] of Int32
            mods_raw.split(',').each do |mod|
              if mod == "polymorphic"
                polymorphic = true
              elsif mod.includes?(':') || mod.empty?
                # unsupported modifier ({default: x}, {null}) — ignored
              else
                n = mod.to_i?
                nums << n if n
              end
            end
            if nums.size == 1
              limit = nums[0]
            elsif nums.size >= 2
              precision, scale = nums[0], nums[1]
            end
          end

          unless VALID_TYPES.includes?(rest)
            raise "could not generate field '#{name}' with unknown type " \
                  "'#{rest}' (valid: #{VALID_TYPES.join(", ")})"
          end
          Field.new(name, rest, limit, precision, scale, index, uniq, polymorphic)
        end
      end

      # ── migration body ──────────────────────────────────────────────
      # The crails MigrationBuilder shape trimmed to create-table (the
      # model generator's only migration).
      module MigrationBuilder
        def self.build(class_name : String, table : String,
                       fields : Array(Field)) : String
          cols = fields.reject(&.reference?).map { |f| "      #{column_line(f)}\n" }.join
          refs = fields.select(&.reference?).map { |f| "      #{reference_line(f)}\n" }.join
          indexes = (fields.select(&.index?) + fields.select(&.uniq?))
            .map { |f| index_line(table, f) }.compact
            .map { |l| "    #{l}\n" }.join

          body = "    create_table :#{table} do |t|\n"
          body += cols
          body += "\n" unless cols.empty? || refs.empty?
          body += refs
          body += "\n" if !cols.empty? || !refs.empty?
          body += "      t.timestamps\n"
          body += "    end\n"
          body += indexes

          "# #{class_name} — created by `octo g model` (fields: " \
          "#{fields.map(&.name).join(", ")}).\n" \
          "class #{class_name} < ActiveRecord::Migration\n" \
          "  def change\n#{body}  end\nend\n"
        end

        def self.column_line(f : Field) : String
          mods = [] of String
          mods << "limit: #{f.limit}" if f.limit
          if p = f.precision
            mods << "precision: #{p}"
            mods << "scale: #{f.scale}" if f.scale
          end
          suffix = mods.empty? ? "" : ", #{mods.join(", ")}"
          "t.#{f.type} :#{f.name}#{suffix}"
        end

        def self.reference_line(f : Field) : String
          mods = [] of String
          mods << "polymorphic: true" if f.polymorphic?
          mods << "null: false"
          mods << "foreign_key: true" unless f.polymorphic?
          "t.references :#{f.name}, #{mods.join(", ")}"
        end

        def self.index_line(table : String, f : Field) : String?
          return nil unless f.index? || f.uniq?
          suffix = f.uniq? ? ", unique: true" : ""
          "add_index :#{table}, :#{f.name}#{suffix}"
        end
      end

      # octo g model <Name> [field:type ...]
      def self.model(name : String, raw_attrs : Array(String)) : Nil
        config = Config.load
        fields = raw_attrs.map { |raw| Fields.parse(raw) }

        unless name =~ /\A[A-Za-z][A-Za-z0-9_]*\z/
          raise "model name must be alphanumeric/underscore (got: #{name})"
        end
        class_name = Inflector.camelize(Inflector.singularize(Inflector.underscore(name)))
        file_name  = Inflector.underscore(class_name)
        table      = Inflector.pluralize(file_name)

        model_path = File.join("src", "models", "#{file_name}.cr")
        if File.exists?(model_path)
          raise "#{model_path} already exists — #{class_name} was generated before"
        end

        # Migration (skipped with a warning when one already creates the
        # table — new columns go through a new migration).
        Dir.mkdir_p(File.join("db", "migrate"))
        suffix = "create_#{table}"
        if Dir.glob(File.join("db", "migrate", "*_#{suffix}.cr")).any?
          Cmd.warning("db/migrate/*_#{suffix}.cr already exists — migration skipped")
        else
          path = File.join("db", "migrate", "#{migration_filename}_#{suffix}.cr")
          write "create", path,
            MigrationBuilder.build("Create#{Inflector.camelize(table)}", table, fields)
        end

        # Model stub.
        Dir.mkdir_p(File.join("src", "models"))
        write "create", model_path, model_body(class_name, fields)

        # Barrel (first model only): the AR require + a glob the new
        # files fall out of.
        barrel = File.join("src", "models.cr")
        first = !File.exists?(barrel)
        if first
          write "create", barrel, barrel_body
        end

        patch_entry(config.entry)
        ensure_active_record

        if first
          puts "      (models are inert until the app establishes a DB " \
               "connection and migrates at boot — the quick-sync splash pattern)"
        end
      end

      # ── plumbing ────────────────────────────────────────────────────

      private def self.model_body(class_name : String, fields : Array(Field)) : String
        assoc = fields.select(&.reference?).map do |f|
          poly = f.polymorphic? ? ", polymorphic: true" : ""
          "  belongs_to :#{f.name}#{poly}\n"
        end.join
        header = <<-COMMENT
          # #{class_name} — Active Record model (the columns come from the
          # schema at boot, after establish_connection; validations, scopes
          # and extra associations belong here).
          COMMENT
        "#{header}\nclass #{class_name} < ActiveRecord::Base\n#{assoc}end\n"
      end

      private def self.barrel_body : String
        <<-CODE + "\n"
          # Generated models (octo g model …) — one require from the app
          # entry; columns resolve from the schema at boot.
          require "active_record_cr"
          require "./models/*"
          CODE
      end

      # Timestamp bumped past every existing migration version: two
      # same-second runs never share a version and generation order is
      # the migration order (the crails deviation — the migrator sorts
      # strictly by version).
      private def self.migration_filename : String
        ts = Time.utc.to_s("%Y%m%d%H%M%S").to_i64
        Dir.glob(File.join("db", "migrate", "*.cr")).each do |path|
          next unless digits = File.basename(path).match(/\A\d+/)
          next unless n = digits[0].to_i64?
          ts = n + 1 if n >= ts
        end
        ts.to_s
      end

      # Insert `require "<rel>/models"` into the entry after its last
      # require (idempotent; a warning when the entry file is missing —
      # a custom layout wires the barrel by hand).
      private def self.patch_entry(entry : String) : Nil
        unless File.exists?(entry)
          Cmd.warning(%(#{entry} not found — add `require "#{entry_require(entry)}"` yourself))
          return
        end
        src = File.read(entry)
        req = %(require "#{entry_require(entry)}")
        return if src.includes?(req)
        # split/join (String#lines chomps — a join would eat the file's
        # newlines and collapse it to one line)
        lines = src.split("\n")
        insert_at = lines.size
        lines.each_with_index do |line, i|
          insert_at = i + 1 if line.starts_with?("require ")
        end
        insert_at = lines.size - 1 if insert_at == lines.size && lines.last? == ""
        lines.insert(insert_at, req)
        say "patch", entry, req
        File.write(entry, lines.join("\n"))
      end

      # src/main.cr → "./models"; src/app/main.cr → "../models".
      private def self.entry_require(entry : String) : String
        ups = File.dirname(entry).split("/").size - 1
        "#{ups > 0 ? "../" * ups : "./"}models"
      end

      # Add the active_record_cr dependency when shard.yml has none
      # (idempotent; the user then runs `shards install`).
      private def self.ensure_active_record : Nil
        path = "shard.yml"
        return unless File.exists?(path)
        src = File.read(path)
        return if src.includes?("active_record_cr")
        lines = src.split("\n")
        idx = lines.index { |l| l.strip == "dependencies:" }

        # Match the block's existing child indentation (the template
        # shard.yml is uniformly 2-space shifted; a sibling at a wrong
        # indent would parse as a root key).
        child_indent = nil
        if idx
          base = lines[idx].size - lines[idx].strip.size
          ((idx + 1)...lines.size).each do |i|
            line = lines[i]
            next if line.strip.empty? || line.lstrip.starts_with?('#')
            ind = line.size - line.lstrip.size
            child_indent = ind > base ? " " * ind : nil
            break
          end
        end
        child_indent ||= (idx ? " " * (lines[idx].size - lines[idx].strip.size) : "") + "  "

        dep = [
          "#{child_indent}# Models (octo g model) — Active Record:",
          "#{child_indent}active_record_cr:",
          "#{child_indent}  github: OrelSokolov/active_record.cr",
        ]
        if idx
          out = [] of String
          lines.each_with_index do |line, i|
            out << line
            out.concat(dep) if i == idx
          end
          lines = out
        else
          lines = lines + (["dependencies:"] + dep)
        end
        say "patch", path, "active_record_cr — run `shards install`"
        File.write(path, lines.join("\n"))
      end

      # thor-style output line (the crails generators' shape).
      private def self.say(kind : String, path : String, note : String? = nil) : Nil
        line = note ? "#{path}  (#{note})" : path
        printf "      \e[1;32m%s\e[0m  %s\n", kind.ljust(7), line
      end

      private def self.write(kind : String, path : String, content : String) : Nil
        say kind, path
        File.write(path, content)
      end
    end
  end
end
