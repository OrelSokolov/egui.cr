# __NAME__

A desktop app on [egui.cr](../../README.md) — created from the octo
`desktop` template.

## Commands

    octo build            # debug build → bin/__NAME__
    octo build --release  # release build
    octo run              # build + launch

Plain `crystal build` also works when the framework is on
CRYSTAL_PATH (`octo build` passes it automatically — see octo.yml
`framework:`).

## Layout

The template app: one routed page with a movable window (heading +
button + counter). `src/main.cr` is the whole app; `Egui.run` at the
bottom carries the window title/size.

## Icon

`assets/icon.png` is the app icon, declared in shard.yml
(`assets: appicon:` — the carat key, so a carat install of this shard
uses the same file for desktop launchers). Replace it to rebrand; a
PNG is expected (SVG has no rasterizer in the CLI tooling).
