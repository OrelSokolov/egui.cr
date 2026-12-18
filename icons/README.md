# Icon providers

One folder per provider — an SVG icon set plus its LICENSE, resolved
at compile time by `Egui::Icon.from_file(provider, name)` (see
`src/egui/icon.cr`). Only the icons actually referenced by the code
are embedded into the binary; the folders on disk can hold the full
sets.

| Provider  | Folder       | License | Notes                                      |
|-----------|--------------|---------|--------------------------------------------|
| lucide    | `lucide/`    | ISC     | ~1850 stroke icons, 24×24 grid, 2px stroke |
| bootstrap | `bootstrap/` | MIT     | ~2000 fill icons, 16×16 viewBox (`fill="currentColor"`) |

## Usage

```crystal
# icons/lucide/save.svg — embedded at compile time, tinted with the
# theme foreground (the set's `currentColor`)
button = Egui::Button.new("Save")
  .icon(Egui::Icon.from_file(:lucide, :save, tint: ui.style.visuals.text_color))
```

Icon names map to file names with `_` → `-` (`:arrow_up` →
`arrow-up.svg`). The provider is always explicit; a missing icon is a
compile error. Adding a provider = adding a folder with `.svg` files
and its license file.

## Runtime packs (`provider:icon` specs)

`from_file` needs the icon name in the SOURCE CODE — a macro can only
embed what it sees as a literal. When names arrive as DATA (an exml
attribute value read from markup at runtime), use a registered pack
instead:

```crystal
# once, at startup: embed the whole lucide set (~0.75 MB of SVG
# source) and register it under the "lucide" prefix
Egui::Icon.register(Egui::Icon.pack(:lucide))

# then, at runtime — any name from the set, no per-icon macro:
svg = Egui::Icon.resolve("lucide:circle_play", tint)
svg = Egui::Icon.resolve("lucide:play")        # => Svg
Egui::Icon.resolve("lucide:nope")              # => nil (caller warns)
Egui::Icon.resolve("bootstrap:x")              # => nil (not registered)
```

- Spec format: `provider:icon` — the part before `:` selects the
  registered pack, the rest is the icon name (`_` → `-`, same as
  `from_file`). A spec without `:` or with an unknown
  provider/icon resolves to nil — warn-once and fall back on the
  caller's side.
- Packs are registered by the APP, not the framework: the framework
  only ships the folders. Nothing is resolved (or embedded) until
  `Icon.register(Icon.pack(:...))` runs.
- Whole set in the binary: lucide ~0.75 MB, bootstrap ~1 MB.
  `from_file` remains the lean path when the icon set is known at
  code time.

### Trimmed pack for release

`pack` can collect the icon list from the app's markup and validate
it at COMPILE time — a typo in a literal `icon="…"` value (or in
`only:`/`skip:` drift) breaks the build instead of rendering a
missing glyph:

```crystal
Egui::Icon.register(Egui::Icon.pack(:lucide,
  from_exml: {"assets/app.exml"},  # literal *icon*="…" values
  only: {"video"},                 # data-driven slot values ({h.kind}
                                   # interpolations are invisible to
                                   # the scan)
  skip: {"close", "chevron"},      # names resolved by the app's alias
                                   # dict — the pack skips them
  full: {{ !flag?(:release) }}))   # debug: validate + embed the whole
                                   # set; release: only the wanted files
```

The scan reads every attribute whose name contains `icon`;
`{slot}` values are skipped (their real values belong in `only:`);
`provider:name` values map to their provider, a foreign prefix
being a compile error. Validation (every wanted name must exist in
`icons/<provider>/`) runs in BOTH modes — debug keeps the full set
but still fails the build on an unknown name.

- Parsing and the (provider, name, tint) Svg cache live in
  `Egui::Icon` (`src/egui/icon.cr`) — a resolved icon is parsed once
  per tint, same as `from_file`.

## Updating lucide

```sh
rake download:lucide
```

(What it does: a blobless sparse clone of
<https://github.com/lucide-icons/lucide.git>, then a full re-sync of
`icons/*.svg` + `LICENSE` into `icons/lucide/` — stale files from
upstream renames are removed.)

## Updating bootstrap

```sh
rake download:bootstrap
```

Same shape, upstream <https://github.com/twbs/icons.git> (MIT). Note:
bootstrap icons are fill-based (no stroke), and the Svg widget has no
polygon tessellation yet — a filled path renders as its stroked
outline, so glyphs show as contours rather than solid shapes.
