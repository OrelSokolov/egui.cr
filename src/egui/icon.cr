# Compile-time SVG icon embedding, organized as providers.
#
# A provider is a named folder under `icons/` holding one icon set
# plus its LICENSE (`icons/lucide` — Lucide, ISC license, ~1850
# stroke icons on a 24×24 grid; `icons/bootstrap` — Bootstrap Icons,
# MIT license, ~2000 fill icons on a 16×16 grid).
# `Icon.from_file(:lucide, :save)`
# resolves `icons/lucide/save.svg` AT COMPILE TIME through the macro
# `read_file`, so only the icons actually referenced are embedded in
# the binary — the provider folder on disk can hold thousands. A
# typo in the provider or icon name is a compile error, not a
# runtime surprise. Icon names map to file names with `_` → `-`
# (`:arrow_up` → arrow-up.svg).
#
# Runtime packs: `Icon.register(Icon.pack(:lucide))` embeds the
# whole set once, then `Icon.resolve("lucide:save")` resolves names
# at runtime — for icon names that arrive as data (exml attribute
# values) and cannot go through a per-name macro. A miss returns
# nil (the caller warns); the cost is the full set in the binary
# (~0.75 MB for lucide).
#
# `tint:` resolves the set's `currentColor` (black by default); the
# parsed shapes are cached per (provider, name, tint), so a
# `from_file` call in a per-frame widget path parses each icon once
# per color, not once per frame.

module Egui
  module Icon
    @@cache = {} of Tuple(String, String, Color32) => Svg

    # The runtime half of `from_file`: memoize the parsed icon per
    # (provider, name, tint). A miss (fresh parse) happens once per
    # key for the life of the process. The key is a tuple — no string
    # is built or hashed per call (FPS_OPTIMIZATION.md §7). `grid` is
    # the set's nominal box (24 for lucide, 16 for bootstrap) — the
    # intrinsic viewBox is parsed from the source anyway.
    def self.cached(provider : String, name : String, tint : Color32?,
                    source : String, grid : Float64 = 24.0) : Svg
      Egui::Bench.span("Icon.cached") do
        resolved = tint || Color32.rgb(0, 0, 0)
        @@cache[{provider, name, resolved}] ||= Svg.new(source,
          Vec2.new(grid, grid), resolved)
      end
    end

    # Embed `icons/<provider>/<name>.svg` at the call site. The
    # provider is always explicit — there is no default set.
    macro from_file(provider, name, tint = nil)
      {% p = provider.id.stringify %}
      {% n = name.id.stringify.gsub(/_/, "-") %}
      {% file = __DIR__ + "/../../icons/" + p + "/" + n + ".svg" %}
      {% source = read_file(file) %}
      Egui::Icon.cached({{ p }}, {{ n }}, {{ tint }}, {{ source }})
    end

    # A registered icon pack: `name` is the prefix used in specs
    # ("lucide" in "lucide:play"), `sources` maps the dash-form icon
    # name ("circle-play") to its SVG source. Packs are registered by
    # the APP (Icon.register) — the framework only ships the folders
    # (`icons/lucide`, `icons/bootstrap`); what is not registered
    # stays on disk. Resolution is RUNTIME (Icon.resolve): the icon
    # name is data (an exml attribute value), so it cannot go through
    # a per-name macro — the whole pack is embedded instead. The
    # per-name `from_file` macro remains the lean path when the set
    # of icons is known at compile time.
    class Provider
      getter name : String

      def initialize(@name : String, @sources : Hash(String, String),
                     @grid : Float64 = 24.0)
      end

      def includes?(icon : String) : Bool
        @sources.has_key?(icon)
      end

      # Parsed+tinted glyph for a dash-form icon name the pack holds;
      # nil for a name it does not (the caller warns, the renderer
      # falls back).
      def svg(icon : String, tint : Color32?) : Svg?
        source = @sources[icon]?
        return nil unless source
        Icon.cached(@name, icon, tint, source, @grid)
      end
    end

    @@providers = {} of String => Provider

    # Register a pack under its provider name; the last registration
    # of a name wins.
    def self.register(provider : Provider) : Provider
      @@providers[provider.name] = provider
    end

    def self.provider?(name : String) : Provider?
      @@providers[name]?
    end

    # Spec → dash-form icon name ("lucide:circle_play" →
    # "circle-play"), memoized: the per-frame exml button path
    # resolves the same specs every frame and must not re-`gsub`
    # them (FPS_OPTIMIZATION.md §7).
    @@spec_icons = {} of String => String

    # Resolve a "provider:icon" spec at runtime through the
    # registered packs. `icon` accepts underscores (mapped to `-`,
    # like from_file's names). nil — unknown provider, unknown icon
    # or a spec without `:`; warning on a miss is the caller's job
    # (apps have their own warn-once channel).
    def self.resolve(spec : String, tint : Color32? = nil) : Svg?
      idx = spec.index(':')
      return nil unless idx
      provider = @@providers[spec[0...idx]]?
      return nil unless provider
      icon = @@spec_icons[spec] ||= spec[(idx + 1)..].gsub('_', "-")
      provider.svg(icon, tint)
    end

    # Embed the WHOLE provider folder (`icons/<provider>/*.svg`) as
    # a runtime-resolvable pack — see Provider. One macro call per
    # app (the embedding itself is unavoidable compile-time work);
    # everything after registration is runtime lookups:
    #
    #   Egui::Icon.register(Egui::Icon.pack(:lucide))
    #   Egui::Icon.resolve("lucide:play", tint) # => Svg
    #
    # Cost: every SVG of the set lands in the binary (~0.75 MB for
    # lucide, ~1 MB for bootstrap). TODO: a trimmed pack (only the
    # icons an app's markup actually references) instead of the full
    # folder.
    macro pack(provider)
      {% p = provider.id.stringify %}
      {% grid = p == "bootstrap" ? 16.0 : 24.0 %}
      {% dir = __DIR__ + "/../../icons/" + p %}
      {% files = `ls -1 #{dir}/*.svg`.strip.split("\n") %}
      Egui::Icon::Provider.new({{ p }}, {
        {% for f in files %}
          {{ f.gsub(/\A.*\//, "").gsub(/\.svg\z/, "") }} => {{ read_file(f) }},
        {% end %}
      }, {{ grid }})
    end
  end
end
