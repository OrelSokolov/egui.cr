<p align="center">
  <img src="assets/icon.png" width="160" alt="egui-cr logo">
</p>

# egui.cr — Easy crossplatform GUI on pure Crystal

**[► WATCH DEMO](DEMO.md)** — screenshots of everything below.

| macOS | Windows | Linux | Android | iOS |
|---|---|---|---|---|
| ✓ | ✓ | ✓ | ✓ | ✓ |

One framework, one `update(ctx)` — five platforms. Desktop builds are a
plain `crystal build` (Cocoa / Win32 / X11 through sokol_app); Android
and iOS run the same core on the mobile toolchains (JNI / UIKit
bridges) with the full system-port surface: soft keyboard (IME
kind/action), clipboard, native file pickers, message boxes,
notifications, URL opening and user directories. See
[Android](#android) and [iOS](#ios) below.

**Beautiful UI is already here.** A framework for beautiful UIs in
Crystal — inspired by [egui](https://github.com/emilk/egui)'s
architecture (Rust) and its ideas, not a port of it.

| Feature | Description  |
|---|---|
| **Reactive** | signals, memoized computeds, one-line widget bindings — no manual repaint plumbing |
| **Immediate mode** | egui-style per-frame UI: declare widgets every frame, state lives in your app |
| **CSS cascade** | dotted-path style classes (`sidebar.tab`) with state overlays (`:hover`, `:selected`), resolved like the CSS cascade |
| **Widget Inspector** | right-click any widget to restyle it live — per-element overrides and class rules with `:hover`/`:active` states — then export the tweaks as `ctx.set_id_style(...)` / `ctx.stylesheet.rule(...)` snippets |
| **System ports** | clipboard, file dialogs (Explorer / Files / SAF), message boxes, notifications, OpenUrl, user dirs — native per OS: Win32, osascript, JNI, UIKit |
| **Font renderer** | [freetype.cr](https://github.com/OrelSokolov/freetype.cr) — our pure-Crystal FreeType port (SFNT, TrueType hinting, ftgrays) |
| **SVG renderer** | [nanosvg.cr](https://github.com/OrelSokolov/nanosvg.cr) — our pure-Crystal NanoSVG port (fills, gradients, transforms, dashes) |
| **Lottie (opt-in)** | animated vector assets through vendored rlottie (MIT) — `LOTTIE=1` build flag + `require "egui/driver/rlottie"`; pure-Crystal player planned |
| **Rendering backend** | [sokol_gfx](https://github.com/floooh/sokol) — window + GPU; the only native dependency |

Everything between the backend and your app is pure Crystal — no
libfreetype and no C font or icon code in shipped binaries; C
accelerators exist only as a dev convenience behind
`USE_C_EXTENSIONS=1` — see `.env.example`.

## Build & run

```bash
crosspack deps                    # verify/install build deps (crystal, GL, X11, xcursor)
crosspack run hello               # build if needed, launch the demo
```

Or manually:

```bash
rake spec                  # headless core specs
rake build:examples        # vendor C + crystal build
./bin/apps/hello
```

## octo — the project CLI

`octo` is the native tool for building *applications* on the framework
(no crosspack needed): it scaffolds a project from a template and
cross-builds it for desktop/Android/iOS, taking the whole pipeline
(shims, static runtimes, manifest, Info.plist, icons, signing) from
the framework itself — a project without its own C dependencies needs
only an `octo.yml` (name, id, entry, permissions).

```bash
rake build:cli             # compile bin/octo (from tools/octo.cr)
bin/octo create myapp --target phone   # or desktop — a runnable template
octo g model Cat name:string          # migration + src/models/cat.cr:
                                      # Rails field grammar (:index/:uniq,
                                      # {40}, references); also wires the
                                      # require + active_record_cr dep
cd myapp
octo build                 # desktop debug build  → bin/myapp
octo build android         # APK                 → builds/myapp.apk
octo build ios             # simulator .app      → builds/myapp.app
octo run android           # build + install + launch on the device
octo run ios               # … or in the simulator (boots one when none runs)
octo run                   # build + launch the desktop binary
octo deploy android        # release build → LIVE phone (first non-emulator device)
octo deploy iphone         # signed device build → live iPhone (devicectl)
octo deploy vagrant        # VM deploy — planned, stub for now
octo installer android     # SIGNED release APK → builds/<name>-release.apk
octo installer ios         # signed .app → builds/<name>.ipa
octo installer windows     # installer packages (windows/macos/debian/arch…) —
octo installer macos       #   planned, stubs for now (not just the binary)
octo screens init          # scaffold screens/ HTML-mockup sources (cwd = project)
octo screens gen           # partials → screens/html showcase + fragments/
octo mock gen              # fragments → assets/mock2 exml skeleton (universal
                           #   converter — no design system needed)
octo devices list          # named deploy targets + live status + the built-ins
octo devices search        # scan adb / simctl / devicectl for hardware
octo device add <ip|serial|udid> <name>   # register in ~/.octo/devices.yml
octo device connect <name>   # reconnect a wifi android (mDNS + ro.serialno id)
octo run POCO              # build + install + launch on the named device
octo deploy POCO           # release build onto that live hardware
octo logs POCO             # stream THIS app's logcat from the device
```

The app icon comes from the project's `shard.yml`
(`assets: appicon: <path>` — the carat key): `octo build android/ios`
renders the launcher mipmap/splash and AppIcon sets from that PNG
(carat, the desktop-only installer, uses the same key for its
launchers). Without the key the builds fall back to the «letter +
gradient» icon of the app's display name; `octo create` scaffolds
that same letter icon into the new project's `assets/icon.png`, so
the appicon entry resolves from day one (the framework's "E" only
when the host has no SVG rasterizer).

`deploy` targets the one *physical* phone assumed to be plugged in
(Android: the first `adb` device whose serial is not an emulator, pin
with `OCTO_ANDROID_SERIAL`; iPhone: the first connected row in
`devicectl list devices`, pin with `OCTO_IOS_DEVICE`). Named devices
(`octo run <name>` / `octo deploy <name>`) resolve through the
machine-local registry `~/.octo/devices.yml` — see `octo devices` —
which also carries the built-ins `android_simulator`/`ios_simulator`;
a named device that is not reachable fails before the build starts.
`installer`
always produces a signed/distributable artifact: Android signs with a
release keystore (`OCTO_ANDROID_KEYSTORE`/`_KEY_ALIAS`/`_KEY_PASS`, or
a fresh debug-grade keystore is generated under `build/`), iOS needs a
development identity + provisioning profile (`OCTO_IOS_IDENTITY`,
`OCTO_IOS_PROFILE` or `ios_identity`/`ios_profile` in octo.yml) —
signing inputs are validated before the multi-minute compile.

The same binary ships through carat (`binaries: octo` in shard.yml —
stdlib-only, no native backend), so `carat install` puts an `octo` on
PATH without the `rake build:native` link step.

`octo run android` installs on a connected device, booting an emulator
(`OCTO_ANDROID_AVD` to pick the image) when none is attached; `octo run
ios` boots a simulator (`OCTO_IOS_SIMULATOR`). The command logic is a
stdlib-only library in `src/egui/cmd/` — builders/runners are
requireable outside the CLI. Android needs the SDK/NDK (see
ANDROID_SUPPORT_PLAN.md; JDK discovery falls back to
`tmp/android/dl`), iOS cross-compiles through the iOS-capable Crystal
in `tmp/crystal-ios` (`OCTO_IOS_CRYSTAL` to override) and its static
deps are rebuilt by `scripts/build_ios_deps.sh` →
`etc/aarch64-apple-ios{,-device}` (simulator/device respectively).

### Optimized iteration: `-O3` instead of `--release`

`crystal build --release` merges the whole program into a single LLVM
module (`Compiler#release!` sets `single_module = true`) so LLVM can
inline across the stdlib⇄shard⇄app boundaries. Side effect: the
compiler's per-unit object cache (units = files of the require graph,
keyed by each unit's generated bitcode) is defeated — any code edit
re-runs `-O3` over everything, stdlib and shards included.

`crystal build -O3` (no `--release`) sets the optimization level
without the single-module merge, so the cache works: editing app code
recompiles only the touched units and reuses the rest. Measured on the
nanosvg benchmark app (Crystal 1.21, this repo's machine):

| rebuild after an edit | `--release` | `-O3` |
|---|---|---|
| time                  | ~9.5 s (full re-opt) | ~2.1 s (405/406 units reused) |

The trade-off: without the single-module merge there is no
cross-module inlining, and the hot stdlib⇄shard boundary pays for it —
the nanosvg rasterizer benchmarks run 2–3x slower than a true
`--release` binary (and the binary is ~50% larger). So `-O3` is for
fast iteration with optimized-ish code; ship the final binary from
`--release`. Plain dev builds remain the fastest loop (~1.8 s, no LLVM
optimization at all).

### C extensions for dev builds

Crystal cannot — architecturally — produce optimal binaries through a
fast cached path: the single-module merge that makes `--release` code
fast defeats the incremental cache (see above), and unoptimized dev
codegen (no regalloc/inlining, bounds checks on every array access)
runs the hot rasterizer loops up to ~10x slower than the same
algorithm in C. In a dev build that gap makes the UI lag; in
`--release` Crystal code is on par with — or faster than — the C
equivalents, so shipped binaries gain nothing from C.

The escape hatch: route the two hot bakes through C extensions of the
Crystal libraries while iterating — font rasterization via the system
libfreetype (C FFI) and SVG rasterization via the C NanoSVG shim.
Output is byte-identical to the pure-Crystal paths, so dev and release
render exactly the same. Enable with `USE_C_EXTENSIONS=1` in `.env`
(copy from `.env.example`) or in the build environment — off by
default (a fresh clone is self-contained pure Crystal), and never
active in `--release` builds.

### Windows

The same rake targets work on Windows. Requirements:

- [Crystal](https://crystal-lang.org/install/) for Windows (`x86_64-pc-windows-msvc`)
- Visual Studio 2022 (or its Build Tools) with the *Desktop development
  with C++* workload — the vendor C code is built with `cl.exe`, and
  Crystal's msvc target links against the MSVC/Windows-SDK runtimes
- Ruby + rake (`gem install rake`)

The FFmpeg-dependent `video` example is skipped automatically on a clean
install (no FFmpeg dev headers): `rake build:examples` builds everything
else and prints a notice; an explicit `rake build:dev[video]` fails with
instructions. To build it, vendor the pinned FFmpeg 7.1 dev SDK
(`rake download:ffmpeg` — win64 shared, lands in `vendor\ffmpeg`, DLLs
copied next to `bin\apps\video`), or install FFmpeg dev
(`vcpkg install ffmpeg`) and set `FFMPEG_DIR` to the SDK root (the dir
containing `include\` and `lib\`).

```bat
rake spec             &:: headless core specs
rake build:examples   &:: vendor C (cl.exe) + crystal build -> bin\
bin\hello
```

`crosspack deps` / `crosspack build` also work on Windows (host
target `windows-11.0`; the matrix entry lands exes + DLLs into
`builds\windows\11.0\x86_64`).

Differences from the Linux build:

- the native library is `lib\egui_cr_sokol.lib` (MSVC resolves
  `@[Link("egui_cr_sokol")]` to exactly that name; no `lib` prefix),
  and the examples pass the lib dir via `/LIBPATH:`, not `-L`
- the Windows system ports are native: file dialogs are the Explorer
  IFileDialog (COM) on a dedicated shim thread (PowerShell+WinForms
  stays as the headless, no-backend fallback), MessageBox calls
  `MessageBoxW` (user32) owned by the app window, OpenUrl uses
  `ShellExecuteW` (shell32), reveal is `explorer /select`, the window
  icon comes from RGBA pixels (`WM_SETICON`, no-op elsewhere),
  notifications are NotifyIcon balloons, and user dirs come from
  `%APPDATA%`/`%LOCALAPPDATA%` + `SHGetKnownFolderPath`; Linux keeps
  the `zenity`/`kdialog`/`xdg-open` subprocess ports

### macOS

The same commands work on macOS (host target `macos`; artifacts land in
`builds/macos/aarch64` on Apple Silicon). Requirements:

- [Crystal](https://crystal-lang.org/install/) for macOS (`brew install crystal`)
- Xcode Command Line Tools (`xcode-select --install`) — X11/xcursor
  are not needed, sokol_app uses Cocoa there

Differences from the Linux build:

- the vendor C shim is compiled as Objective-C (`cc -x objective-c`) and
  linked against the Cocoa/OpenGL/QuartzCore frameworks
- system ports shell out to `osascript`/`open` (dialogs, message
  boxes, notifications, URL opening, user dirs) and manage the window
  through AppKit (NSWindow/NSScreen from the ObjC shim)

### Android

The same core runs as an Android NativeActivity app: sokol's GLES
backend on a Java activity (`tmp/android/java/…/EguiCrActivity.java`)
with a JNI bridge for everything the OS delivers — soft keyboard (IME
kind/action profiles), clipboard, SAF file pickers (single/multi
open, save, folder, results land between frames through a mutex ring
drained by
the frame loop), AlertDialog message boxes with async confirm,
NotificationManager notifications, ACTION_VIEW URL opening and the
user directories. Canvas drag-to-scroll follows the finger (upstream
egui touch semantics).

```bash
rake run:android:android_demo   # cross-compile → APK → adb install → launch
rake run:android                # list the examples with an Android pipeline
```

The manual path (what the task runs): cross-compile with the host
Crystal, pack the APK with the vendor shim objects, install and launch
on a connected device/emulator —

```bash
crystal build --cross-compile --target=aarch64-linux-android \
  -Duse_pcre2 -Dwithout_openssl -o android_demo.o examples/android_demo.cr
tmp/android/build_apk.sh android_demo.o \
  tmp/android/obj/sokol_shim_android.o tmp/android/obj/nanosvg_shim.o
adb install -r tmp/android/app.apk
adb shell am start -n com.egui_cr.hello/com.eguicr.ime.EguiCrActivity
```

`examples/android_demo.cr` exercises every port on one scrollable
sheet (it builds and runs on the desktop too). The port was
device-verified on real hardware; the full story lives in
`ANDROID_SUPPORT_PLAN.md`.

### iOS

The UIKit counterpart: sokol's GLES3 backend on a UIScene with a
patched iOS Crystal toolchain (`tmp/crystal-ios`). The system ports
mirror Android one-to-one through a UIKit bridge
(`src/egui/system_ports/ios.cr`): soft keyboard with kind/action
profiles, UIPasteboard clipboard, UIDocumentPickerViewController
dialogs (open copies into the sandbox; save moves a temp file to the
chosen destination; folder pick via `public.folder`),
UIAlertController message boxes with between-frames confirm answers,
UNUserNotificationCenter notifications (shown even while the app is
foreground), UIApplication URL opening, and the sandbox user dirs.

```bash
# simulator app bundle (cr.egui.iosdemo) — build, install, launch
rake run:ios:ios_demo           # or tmp/ios/phase4/build_demo.sh directly
rake run:ios                    # list the examples with an iOS pipeline
```

`examples/ios_demo.cr` mirrors the Android demo section by section.
Verified end-to-end in the iOS simulator (iPhone 17 Pro): every port
above, tap-free e2e harness included; signing and on-device packaging
notes live in `plans/IOS_SUPPORT_PLAN.md`.

## Application structure — the Rails shape

An octo project IS the framework's Rails analog on the desktop: markup
in `app/`, logic in `src/`, shared page chrome in `app/layouts/`,
controllers binding behavior to routed pages, models behind `octo g
model`. This is the layout every supported piece expects today —
`octo create --target desktop` scaffolds exactly it, and
`examples/layout_demo` is a live, minimal instance:

```
myapp/
├── octo.yml                # the project contract: name, id, entry,
│                           # platform keys (permissions, libs…)
├── shard.yml               # deps (egui-cr) + optional appicon
├── README.md
├── src/                    # the application (compiled Crystal)
│   ├── main.cr             # entry point: requires + Egui.run(App)
│   ├── app.cr              # the App class — store + actions, the
│   │                       #   logic half of the UI
│   ├── controllers/        # PageControllers: `layout :menubar`,
│   │                       #   on_show/on_hide page hooks
│   ├── components/         # Exml::Component classes (compiled SFCs)
│   └── models/             # Active Record models + db/migrate/ —
│       └── models.cr       #   generated by `octo g model Cat …`
├── app/                    # the UI (declarative, hot-reloaded)
│   ├── pages/              # the routed pages — one exml file per
│   │   ├── main.exml       #   page group; main.exml is the home
│   │   └── settings.exml   #   page; render_routes takes the set
│   ├── layouts/            # shared page chrome — the Rails layouts
│   │   └── menubar.exml    #   folder: `layout="menubar"` /
│   │                       #   `layout "common/my"` resolve here;
│   │                       #   <yield/> marks the content hole
│   └── components/         # component templates (paired with the
│                           #   src/ classes — or colocated .cr+.ecss)
├── assets/                 # static files: the icon, fonts, media
├── db/migrate/             # migrations (octo g model)
├── screens/                # HTML mockup sources (octo screens init)
├── bin/                    # desktop binary + staged assets (octo build)
├── build/                  # intermediates
└── builds/                 # artifacts: .apk / .app
```

Only `octo.yml`, the entry (`src/main.cr` by default) and `app/pages/`
are structural — the dirs inside `src/` are the Rails-flavored
convention (`octo g model` writes `src/models/`, controllers and
components are plain `require`s). Every exml/ecss file hot-reloads
from the tree in dev, and `octo build` stages the whole UI (the
markup under `app/` plus everything in `assets/`) next to the artifact
for delivery. The older flat layout (markup in `assets/`) keeps
working — layout resolution checks both homes — but new projects come
out in the `app/` shape.

## Screenshots

The full gallery lives in **[DEMO.md](DEMO.md)** — notepad in both
themes, the four borderless window frames, the widget gallery (default
and custom-stylesheet), and paint. All shots are script-generated;
regenerate the set for a new release (Linux/X11):

```bash
python3 scripts/make_screenshots.py        # builds + shoots + rewrites DEMO.md
```

## Styling — a CSS cascade

Looks are declarative, like CSS: a global tree of style classes
addressed by dotted paths, each holding style variables for the base
state plus overlays for interaction states — resolved exactly like the
CSS cascade (more specific classes win, states always override
classes, leaves beat ancestors). Merged styles are cached across
frames; editing a rule drops the cache.

```crystal
ctx.stylesheet.rule("sidebar.tab", StyleVars{
  "padding"    => Egui::Vec2.new(12.0, 6.0),
  "text_color" => Egui::Color32.rgb(235, 235, 235),
})
ctx.stylesheet.rule("sidebar.tab:selected", StyleVars{
  "background" => Egui::Color32.rgb(0, 122, 204),
})
```

The sheet rides on the `Theme` (`ctx.theme = …` swaps class styles
together with the palette); the default theme's rules live in
`default_theme.cr`.

## Icons — SVG sets, compile-time or runtime

Icon sets live in `icons/` as provider folders (lucide, ~1850 stroke
icons, ISC; bootstrap, ~2000 fill icons, MIT — see
[`icons/README.md`](icons/README.md)). Two ways to use them:

```crystal
# 1. per-icon, compile time: only referenced icons are embedded,
#    a typo is a compile error (needs the name in the source code)
Egui::Icon.from_file(:lucide, :save, tint: color)

# 2. whole pack, runtime: names that arrive as data (exml attribute
#    values) resolve through registered providers — spec "provider:icon"
Egui::Icon.register(Egui::Icon.pack(:lucide))
Egui::Icon.resolve("lucide:play", tint)  # => Svg (nil on a miss)
```

## Declarative layouts — `.exml`

Structure can be declarative too, like style: an `.exml` document
(`src/egui/exml.cr`) describes pages, menus, panels and widgets as
markup, the binary owns the logic. The two talk through a store of
named values (bindings, `{interpolation}`) and named actions
(`on_click="save"` → registered procs) — no interpreter, the per-frame
cost is a tree walk dispatching to the regular widgets. Editing the
file hot-reloads in the running app; widget state (caret, scroll)
survives via stable document-path ids. Named `<partial>` blocks and
`<use partial="…">` compose the document at parse time — plain
splicing, no parameters — and `Exml.validate` lints the markup
against the widget vocabulary (attribute names/shapes, required
attrs) so drift is caught by the spec suite, not in the render. See
`examples/notepad_with_exml.cr` + `assets/notepad.exml`: the whole
notepad interface — menus, editor, status bar, settings page, the
unsaved-changes modal — is markup, hot-reloaded live.

The vocabulary is open per application: any element name outside the
built-in set parses as a custom node and dispatches to a handler the
app registers — domain widgets and custom containers without
touching the module. The top-level `widget` sugar registers one
every renderer sees (an instance `Renderer#on` of the same name
overrides it):

```crystal
widget :cpu_graph do |node, ui, ctx, rt, renderer|
  ctx.request_repaint
  rect = ui.allocate_space(Egui::Vec2.new(ui.available_width, 160.0))
  MyGraph.draw(ui.painter, rect, rt.floats["cpu"] || 0.0)
end
```

```xml
<cpu_graph/>
```

And components — the Vue SFC shape with the script half in **compiled
Crystal** (no VM to embed): template + logic in one class, `<counter/>`
in markup renders it. `setup` seeds the store once, `update` publishes
live values each frame, actions are plain procs:

```crystal
class Counter < Egui::Exml::Component
  exml "assets/components/counter.exml"  # template: embedded at compile
                                         # time, live-file wins (hot reload)

  def setup(rt)                          # const count = ref(0)
    rt.floats["count"] = 0
    rt.actions["inc"] = ->bump
  end

  def bump : Nil                         # @click="count++"
    rt.not_nil!.floats["count"] += 1
  end
end

renderer.component(Counter.new)          # → <counter/> anywhere in markup
```

List UIs are the Vue v-for: rows published as a store list slot, one
scope per row (fields interpolate as `{item.field}`), `key=` keeps
widget identities across reorders, and an action fired from a row
lands its index in the root store as `_i`:

```xml
<repeat for="doc" in="docs" key="name">
  <row><label text="{doc.name} — {doc.pages}p"/><button text="×" on_click="remove"/></row>
</repeat>
```

Porting Vue templates? The directive spellings parse as aliases and
desugar to the canonical attributes above — `v-if`/`v-show` → `if=`,
`v-model` → `bind=`, `v-text` → `text=`, `@click`/`v-on:click` →
`on_click=`, `:title`/`v-bind:title` → `title="{title}"`,
`v-for="item in items"` (+`:key="item.id"`, the `(item, i)` index) →
a synthesized `<repeat>`, `v-else` → the sibling's inverted
condition. The values stay ours — a bare slot/action name, never a JS
expression (`v-if="count > 0"` warns at parse). SPEC.md §7 carries
the full subset table.

Components take props from their use-site attributes (seeded into the
scope before `setup`, interpolated against the app store), and any
widget with `id="name"` registers its `Response` for the frame —
`renderer.ref("name")` gives the app the rect/clicked?/hovered? of a
markup widget (`<markdown text="…"/>` is in the vocabulary too).

## Reactive state

On top of the immediate-mode core sits a thin reactive layer
(`src/egui/reactive.cr`, see `egui-reactive.md` for the design):
mutable state cells with change notification, memoized derivations
and one-line widget bindings — no manual `request_repaint`, no
`if changed?; @field = value` plumbing.

```crystal
class MyApp < Egui::App
  reactive count = 0                      # literal default: type inferred
  reactive name = "world"
  reactive items : Array(String) = [] of String  # otherwise: explicit type

  computed greeting : String = "Hello, #{name}!"  # memoized; re-runs
  computed total : Int32 = count + items.size     # only when inputs change

  def update(ctx)
    ctx.window("demo") do |ui|
      ui.label(greeting)
      ui.text_field(name_signal)     # bound widgets: display + write-back
      ui.checkbox(flag_signal, "On")
      self.count += 1 if ui.button("+1").clicked?
    end
  end
end
```

- `reactive x = default` wraps a field in a `Signal(T)`: a real write
  (same value → no-op) bumps a version, dirties dependent computeds
  and — outside a frame — requests a repaint, so mutations from
  timers/fibers/dialog callbacks wake the UI by themselves.
- `computed name : Type = expr` is lazy and memoized; reads performed
  while it evaluates register as dependencies (a computed may read
  other computeds). Writing an unrelated signal does not dirty it.
- Bound widget forms on `Ui`: `slider(sig, range, text)`,
  `drag_value(sig, …)`, `checkbox(sig, text)`, `toggle_button`,
  `selectable`, `text_field(sig, hint)`, `textarea(sig, rows)`,
  `combo_box(id, sig, options)`. They take the signal itself — the
  generated `*_signal` accessor (`name_signal`) hands it out; the
  plain getter returns the value.
- Writes inside your own methods need an explicit receiver
  (`self.count += 1`) — a bare `count += 1` would create a local.
- Plain fields stay idiomatic for state only touched by input
  handlers (input events already drive repaints); use `reactive` for
  out-of-frame mutations and `computed` inputs.

Runnable demo: `bin/apps/counter_reactive` (fiber-driven ticking signal,
computed run counters in the status panel).

## Routing (pages, modals, deep links)

An app is a set of PAGES addressed `window/page` with an optional
`#widget` fragment (`src/egui/router.cr`). One window exists today
(`main`); every routed app starts at `main/root` — the window is
`main`, the page is the navigation root. The legacy window name `root`
still parses as an alias for `main`, so old exml files and CLI flags keep
working:

```crystal
class MyApp < Egui::App
  def update(ctx)
    ctx.routes do |r|
      r.page "main/root" do |ui| …the home UI… end
      r.page "main/settings", title: "Settings" do |ui| … end
      r.modal "main/confirm-close", title: "Save changes?" do |ui| … end
    end
  end
end
```

- `r.page` — a full-window opaque page (an `Egui::Page`); the round
  back button pops the route stack (`redirect_to` from code — the one
  public navigation door, it registers the transition in the
  compile-time redirects table; `router.route_to` / `back` /
  `replace` stay internal), menus, hotkeys.
- `r.modal` — a modal is just a page: an addressable overlay route
  rendered as the semi-transparent scrim + centered card over the base
  page, blocking input below it. No back button — the scrim IS the
  back: a click on the dimmed area outside the card pops the route
  (clicks on the card itself never do).
- Pages are declared every frame, immediate-mode style; the router
  renders the current stack when the `ctx.routes` block ends.
- exml markup navigates too: `<button href="main/settings"/>` (and
  `<item href=…/>` menu rows) route the click — href targets are
  scanned statically into the same transitions table.
- Dead pages are linted at startup: a declared page no
  `redirect_to`/`href=` can ever reach (and not an entry) is reported
  to STDERR — one line per page, never a crash
  (`Egui::Redirects`, src/egui/redirects.cr).
- `--page main/settings#search` on the command line opens the app
  straight at a page — and lands keyboard focus on the widget created
  with `focus_id: "search"` (`text_edit_singleline`, `TextEdit`,
  `TextArea`, `NumberInput`). Everything else in ARGV passes through
  to the app untouched.
- `--lock` freezes navigation everywhere: the router pins the current
  route (with `--page`, the one it just deep-linked to) and every
  stack mutation — `navigate`/`back`/`replace`, the page back button,
  the modal scrim, modal buttons — becomes a soft no-op. The page
  stays on screen forever, even one that "auto-completes" by
  navigating away. The same switch covers exml slot navigation
  (velour/ios style): the renderer freezes the standard `page`/`tab`
  slots, so `nav=`/`back=` rows, tab bars and `bind=` write-backs are
  no-ops too, and any other slot can be frozen by hand
  (`rt.freeze("screen")`). From code the same lever is
  `ctx.router.lock` / `#unlock`.
- `--pages` prints every page the app registers (modals included),
  one id per line on stdout, and exits — the boot-state registry the
  selftest walk covers, collected on a windowless frame run (no
  window, no GL). A page-less app prints nothing (a note on stderr);
  a boot crash exits 1. Shell completion into `--page`:
  `bin/apps/notepad --page $(bin/apps/notepad --pages | pick)`.
- `--selftest` is the built-in integration smoke test: the app walks
  every page it registers (modals included), a few frames each — a
  clean walk quits with exit 0, a crash on any page prints the
  backtrace plus the failing page on stderr and exits 1; an app that
  registers no pages passes on its boot frames alone (the walk covers
  the app's boot-state registry, and "booted, no crash" is all it can
  honestly prove for a page-less app). Today one
  stage runs (pages); menu/button walks slot in later. See
  `egui/selftest.cr`. `rake selftest` runs every built binary
  through this mode windowless (`--headless`, the CI/Docker default)
  and reports the failures (logs in `selftests/<app>.log`);
  `rake selftest:gui` does the same with real windows.
- `--headless` runs the same selftest walk without a window: no GL,
  no display — the CI/Docker leg (see `egui/driver/headless.cr`).
  `--headless` implies `--selftest`; `--shots <dir>` additionally
  writes one CPU-rasterized PNG per walked page (`fail_<page>.png`
  for one that crashed) as CI artifacts. Exit codes match the
  windowed run. The binary still links the windowing/GL shared
  libraries — a container image needs them present (Debian:
  `libgl1 libx11-6`), just not a running display or GPU.
- Unknown addresses are a soft warning: one stderr line and a
  "Page not found" page with a back button — never a crash.

The same mechanism drives debugging and (later) screenshot generation
in arbitrary app states. Runnable demos: `bin/apps/hello` (`main/root`),
`bin/apps/notepad --page main/settings#search` (editor, settings page and
a modal confirm-close page). Demo screenshots for those states:
`python3 scripts/make_notepad_screenshots.py` (Linux/X11 — launches
the app, deep-links each route, drives the modal with synthetic
XTEST input and captures the window into `screenshots/`).

## Terminal

`egui/terminal` is a cross-platform terminal emulator built on the
same core (see `docs/TERMINAL.md` for the full picture): a pure-Crystal
VT500 engine (parser, grid with scrollback, SGR, selection, key
encoding), the `TermView` widget (`ui.terminal(session)`), and a
native PTY — POSIX ptys on Linux/macOS, ConPTY on Windows — compiled
from `src/c_extensions/pty_shim.c` into the existing native library by
`rake build:native`. `./bin/apps/terminal` is a tabbed terminal: per-tab
shells, OSC-driven tab titles, closable tabs, mouse selection and
scrollback. The engine is headless-spec'd (`spec/terminal_spec.cr`,
`spec/terminal_widget_spec.cr`).

## WebView (opt-in, macOS)

A native web browser embedded as a child view of the egui window:
fully interactive (clicks, keyboard, gestures go to the page), composited
by the OS above everything egui draws — treat the widget rect as a hole
in the UI. The browser engine itself is never compiled or vendored:
macOS links the system WebKit framework, and only when the app opts in —

```crystal
require "egui/driver/webview"     # WKWebView — WebKit joins the link line

ui.webview                        # backend from the driver's factory
backend.load_url("https://…")     # or an app-owned WebView::Native
```

Apps that don't require the driver link no WebKit at all (the
`egui_cr_pty` split: the shim lives in its own `libegui_cr_webview.a`,
built by `rake build:native`). The widget + `WebView::Backend` seam
compile everywhere — headless specs drive it with a fake, other
platforms later (Windows: WebView2, Linux: webkit2gtk). Runnable demo:
`./bin/apps/webview_compare` — the same document rendered side by side
by egui.cr's declarative stack (an `.exml` page written in plain HTML
syntax + `.ecss` styles, hot-reloading) and by WebKit, with a URL bar;
the A/B oracle pair for the HTML/CSS engine.

## 3D

`Viewport3D` is a depth-tested 3D viewport widget: meshes draw through
sokol_gl's matrix stack inside the normal paint stream (no offscreen
pass), clipped by the widget rect, with a built-in orbit camera (drag
rotates, wheel zooms) and a `Frame3D#project` helper for anchoring
ordinary text labels to 3D points. Geometry is packed SoA (x,y,z f32 +
rgba u8 per vertex) and rides the same paint commands / detached
packets as everything else (`Painter#mesh3d`); the math lives in
`egui/math3d.cr` (`Vec3`, column-major `Mat4`). Runnable demo:
`./bin/apps/crystal3d` — a flat-shaded crystal spinning around its axis,
with speed/wireframe controls.

## Status

Cross-platform core, shipped: frame loop (RawInput → begin_frame →
app update → end_frame → paint), `Id`/`Memory` interaction tracking,
`Ui` with vertical/horizontal layout, the full widget set (text edit
with context menu, textarea, sliders, combos, menus, scroll areas
with kinetic drag, tables, terminal, 3D viewport, …), the reactive
layer, the CSS cascade, routing/modals, and the pure-Crystal text
stack (freetype-cr with TrueType hinting; C-FFI FreeType as an opt-in
dev accelerator). Desktop: Linux/X11, Windows/Win32, macOS/Cocoa.
Mobile: Android (GLES, JNI system ports) and iOS (GLES3, UIKit system
ports) — the same core, the same system-port surface, five platforms
in total. See `docs/ANALYSIS.md` for the upstream map and what is next.

## License

Dual-licensed — the Qt / MySQL model. **Closed-source projects are
fully allowed; there is no requirement to open your code.**

The model in short:

* **Haven't earned 2× the license price** over the product's
  lifetime — **you owe nothing.**
* **Earned more — pay within 30 days** ($49 indie / $499 per
  product for a company).
* **Paid upfront by choice — no refunds**; the license is
  perpetual.
* Or open-source your project under AGPL-3.0 and pay nothing ever,
  at any revenue.

Every payment goes back into the framework — maintenance, bug fixes,
and platform testing — which is what keeps quality high for everyone
building on it, commercial users first of all.

- **Commercial license** (closed source) — no upfront payment. You
  owe nothing until a product's lifetime gross revenue exceeds 2×
  the license price; failed projects pay nothing. One-time, no
  subscriptions, no per-seat counting:

  | Who | Price |
  |---|---|
  | Indie — individual developer | **$49** one-time, unlimited own products — due once any product earns **$98** |
  | Company | **$499** one-time per product — due once the product earns **$998** (up to $100k revenue; +$100 per each further $100k) |

- **AGPL-3.0** (open source, see [LICENSE](LICENSE)) — the forever-
  free option: if you license your own project under AGPL-3.0, you
  owe nothing at any revenue. The Affero clause extends this to
  network services: a service built on egui.cr must offer its
  source to users.

Full terms and payment details: **[PRICING.md](PRICING.md)** — card
and crypto (USDT) accepted, contact
Oleg Orlov <orelcokolov@gmail.com>.

Vendored third-party code (`vendor/`) keeps its upstream licenses.
