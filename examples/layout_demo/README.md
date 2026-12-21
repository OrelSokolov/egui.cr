# Layout Demo

A desktop app on [egui.cr](../../../README.md) — the Rails-style
layouts demo as a full **octo project** (the canonical structure).

## Commands

```bash
octo run             # build + launch (desktop debug build)
octo build           # debug build → bin/layout_demo
octo build --release # release build
octo build android   # APK → builds/layout_demo.apk
```

## What it shows

Three pages in two files share one menubar through a **layout** —
`app/layouts/menubar.exml`, with `<yield/>` marking where each page's
own markup renders:

- `main/root` (app/pages/main.exml) — the layout comes from the
  markup: `<page layout="menubar">`;
- `main/settings` (app/pages/settings.exml) — the layout comes from
  the controller: `src/controllers/settings.cr` declares
  `layout :menubar` (the programmatic declaration wins, Rails rule);
- `main/plain` (app/pages/main.exml) — no layout, renders bare for
  contrast.

The layout file is hot-reloadable — edit the menubar while the app
runs and the chrome changes live.
