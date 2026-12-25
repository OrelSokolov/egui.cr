# __NAME__

A desktop app on [egui.cr](../../../README.md) — created from the octo
`desktop` template.

## Commands

    octo build            # debug build → bin/__NAME__
    octo build --release  # release build
    octo run              # build + launch

Plain `crystal build` also works when the framework is on
CRYSTAL_PATH (`octo build` passes it automatically — see octo.yml
`framework:`).

## Layout

The Rails-shaped project structure:

- `src/main.cr` — the entry (requires + `Egui.run`);
- `src/app.cr` — the application class: store + actions;
- `app/pages/main.exml` — the routed pages (one file per page group,
  hot-reloaded on edit);
- `app/layouts/` — shared page chrome (`<layout>` + `<yield/>`,
  referenced as `layout="…"` / `layout :…`);
- `app/components/` — component classes + their templates;
- `assets/` — static files (the icon).

The template app: one routed page with a movable window (heading +
button + counter). Add pages as `app/pages/<name>.exml` files and
navigate with `href="main/<name>"` in markup or `redirect_to` in code.

## Icon

`assets/icon.png` is the app icon, declared in shard.yml
(`assets: appicon:` — the carat key, so a carat install of this shard
uses the same file for desktop launchers). `octo create` bakes it as
the project's own «letter + gradient» icon (the display name's first
letter); the template's placeholder "E" survives only when the host
has no SVG rasterizer. Replace it to rebrand; a
PNG is expected (SVG has no rasterizer in the CLI tooling).
