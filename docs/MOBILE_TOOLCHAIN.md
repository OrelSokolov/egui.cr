# Mobile builds from scratch: crystal-mobile → octo iOS/Android

How to take a fresh machine (or a wiped `tmp/`) to working `octo build
ios` / `octo build android`. The companion pieces: the private repo
`OrelSokolov/crystal-mobile` (backup of the patched compiler) and the
two static-dep scripts under `scripts/` and `tmp/android/`.

## What lives where

| Piece | Role |
|---|---|
| `OrelSokolov/crystal-mobile` (PRIVATE, branch `ios-support`) | Backup repo of the patched Crystal 1.20.2: iOS target triples, 32-bit Android (`arm-linux-androideabi`), LLVM 23 fixes (`084fd45`). |
| `<framework>/tmp/crystal-ios/` | The working clone of that repo **plus the built compiler binary** `.build/crystal`. Required for iOS builds — brew Crystal cannot cross-compile to iOS. |
| `etc/aarch64-apple-ios{,-device}/` (gitignored) | iOS static deps: `libgc.a`, `libpcre2-8.a` (+ auto-provisioned `app-libs/`). |
| `etc/arm64-v8a/` (gitignored) | Android static deps: `libgc.a`, `libpcre2-8.a`, `libevent.a` (+ auto-provisioned `android-libs/`, optional `ffmpeg/`). |

Compiler discovery (octo): `OCTO_IOS_CRYSTAL` env → `ios_crystal:` in
octo.yml → `<framework>/tmp/crystal-ios/.build/crystal`
(`src/egui/cmd/ios.cr`, `IosBuilder#find_crystal`). Android does NOT use
the patched compiler: `AndroidBuilder` cross-compiles with the host
Crystal (`CRYSTAL` env or `crystal` on PATH) — aarch64 works on stock
Crystal; the armv7 patches in `ios-support` are only needed for the
32-bit target.

## 1. Host tools

macOS (the reference machine):

- Xcode with the iOS SDK + a created iPhone simulator
  (`xcrun simctl list devices`) — for iOS.
- Homebrew Crystal (`brew install crystal`) — the bootstrap compiler
  that builds the patched one; also the compiler Android builds use.
- `brew install cmake` — the iOS deps script needs it.
- Android Studio / `sdkmanager` with:
  - NDK **25.2.9519653** (`sdk/ndk/25.2.9519653`),
  - build-tools **34.0.0** (aapt/zipalign/apksigner) and **35.0.0** (d8),
  - platforms **android-34**.
- A JDK with `javac` major ≤ 17 (build-tools 34's d8 crashes on newer
  class files); set `JAVA_HOME` or drop the JDK into
  `tmp/android/dl/jdk-*` (mac bundle layout `Contents/Home` works).

## 2. The patched compiler (iOS only)

Clone into the exact default path octo looks at:

```sh
cd <framework-checkout>            # the egui.cr checkout named in octo.yml `framework:`
git clone -b ios-support git@github.com:OrelSokolov/crystal-mobile.git tmp/crystal-ios
cd tmp/crystal-ios
make crystal LLVM_CONFIG=/opt/homebrew/opt/llvm@23/bin/llvm-config
bin/crystal --version              # → Crystal 1.20.2 [570de2e]
```

- `make crystal` bootstraps with the host `crystal` on PATH and builds
  `src/compiler/crystal/crystal.cr` → `.build/crystal` (the `bin/crystal`
  wrapper prefers it). Slow: a full compiler build, ~15–30 min.
- LLVM: the reference build used brew `llvm@23` (23.1.7); any version in
  `src/llvm/ext/llvm-versions.txt` works — `LLVM_CONFIG` is optional if
  `llvm-config` is already on PATH.
- Verify the patches are in: `git log --oneline -3` → `084fd45` (LLVM 23
  fixes), `570de2e` (32-bit Android), `131bb93` (iOS triples).

Restore path if `tmp/crystal-ios` is ever deleted: these two commands —
the repo keeps the source, the binary is rebuilt from it.

## 3. Target static deps (gitignored — rebuild per machine)

```sh
cd <framework-checkout>

# iOS: libgc.a + libpcre2-8.a for BOTH targets (simulator + device).
# Needs Xcode + cmake. Sources cached in tmp/ios/dl.
scripts/build_ios_deps.sh

# Android: libgc.a + libpcre2-8.a + libevent.a → etc/arm64-v8a.
# Needs the SDK + NDK (paths inside the script). Sources in tmp/android/dl.
tmp/android/build_deps_mac.sh
```

Everything else provisions itself on the first octo build
(`src/egui/cmd/provision.cr`, ~2 min once):

- the app static stack — openssl/sqlite/yaml/evp_shim — into
  `etc/aarch64-apple-ios{,-device}/app-libs` and
  `etc/arm64-v8a/android-libs` (plus miniaudio per target);
- `video: true` projects additionally need the Android FFmpeg statics:
  `scripts/build_android_ffmpeg.sh` → `etc/arm64-v8a/ffmpeg`.

## 4. Build and run with octo

Inside an octo project (one with `octo.yml`; `octo create <name>
--target phone` scaffolds one):

```sh
# iOS simulator (builds <name>.app, boots a simulator, installs, launches)
octo run ios
#   pick a simulator: OCTO_IOS_SIMULATOR="iPhone 17 Pro"
#   just build:       octo build ios   → build output: <name>.app

# Android (device, or boots the first AVD when nothing is attached)
octo run android
#   pin a device:     OCTO_ANDROID_SERIAL=<serial> / OCTO_ANDROID_AVD=<name>
#   just build:       octo build android → builds/<name>.apk
```

Live hardware and shipping artifacts:

```sh
octo deploy android                 # release build onto a connected PHONE (no emulator fallback)
octo deploy iphone                  # signed build onto a connected phone (devicectl)

octo installer ios                  # signed .ipa
octo installer android              # release-signed APK
```

Signing inputs never live in octo.yml — env only:

- iOS device/installer: `OCTO_IOS_IDENTITY` + `OCTO_IOS_PROFILE`
  (or `ios_identity:` / `ios_profile:` in octo.yml for the non-secret
  parts); list identities with
  `security find-identity -v -p codesigning`.
- Android installer: `OCTO_ANDROID_KEYSTORE` + `OCTO_ANDROID_KEYSTORE_PASS`
  (alias: `OCTO_ANDROID_KEY_ALIAS`, default `key0`). Without them the
  default build signs with an auto-generated debug keystore.

Handy env overrides:

- `OCTO_IOS_CRYSTAL=/path/to/crystal` — use another iOS-capable Crystal
  instead of `tmp/crystal-ios/.build/crystal`;
- `CRYSTAL` — the host Crystal the Android cross-compile uses;
- `ANDROID_SDK` — SDK root (else `~/Library/Android/sdk`).

## Troubleshooting quick hits

- `no iOS-capable Crystal at …` → step 2 missing or `tmp/` wiped; rebuild.
- `no iOS static deps in etc/aarch64-apple-ios` → step 3, `scripts/build_ios_deps.sh`.
- `no NDK clang at …` → NDK 25.2.9519653 not installed under `sdk/ndk`.
- `no working JDK` → `javac` > 17 or absent; `sdkmanager "build-tools;35.0.0"`
  also silences the d8 crash warning.
- First `octo build android|ios` after a fresh clone sits in
  provisioning for ~2 min — that's AppLibs building openssl/sqlite/yaml;
  subsequent builds skip it.
