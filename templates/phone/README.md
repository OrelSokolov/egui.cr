# __NAME__

A phone app on [egui.cr](../../README.md) — created from the octo
`phone` template. The same code runs on desktop, Android and iOS.

## Commands

    octo build                # desktop debug build → bin/__NAME__
    octo build android        # APK → builds/__NAME__.apk
    octo build ios            # simulator .app → builds/__NAME__.app
    octo run android          # build + install + launch (device or emulator)
    octo run ios              # build + install + launch in the simulator

Android needs the SDK/NDK (see the framework's
ANDROID_SUPPORT_PLAN.md); iOS runs in the simulator first. Permissions
(camera, record_audio, notifications, vibrate, internet) are declared
in octo.yml — they map into the Android manifest at build time.

## Layout

The app IS the screen: edge-to-edge `central_panel(scroll: false)`
with an app bar on top, a scrolling tab body and bottom navigation.
`src/main.cr` is the whole app.

## Icon

`assets/icon.png` is the app icon, declared in shard.yml
(`assets: appicon:` — the carat key). `octo create` bakes it as the
project's own «letter + gradient» icon (the display name's first
letter); the template's placeholder "E" survives only when the host
has no SVG rasterizer. The Android build renders its
launcher mipmap + splash set from it, the iOS build the AppIcon PNGs;
replace it to rebrand. A PNG is expected (SVG has no rasterizer in
the CLI tooling).
