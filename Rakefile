require "fileutils"
require "etc"
require "monitor"
require "open3"

WINDOWS    = Gem.win_platform?
DARWIN     = RUBY_PLATFORM.include?("darwin")
# Render backend for the native lib: "metal" is the macOS default
# (see METAL.md — Cocoa + CAMetalLayer; measured on arm64: the GL
# build's GL→Metal translation doubles GPU frame time and the metal
# CPU path is at parity, so native Metal wins both columns).
# "gl" everywhere else; "vulkan" (Linux only, see VULKAN.md — X11
# window + Vulkan swapchain, immune to the NVIDIA GLX userspace/kernel
# skew that breaks glXCreateContextAttribsARB after an apt upgrade).
# Windows (WGL) stays GL regardless. Opt back out on macOS with
#   BACKEND=gl    rake build:release
#   BACKEND=vulkan rake build:release   (Linux)
BACKEND    = ENV.fetch("BACKEND", DARWIN ? "metal" : "gl").downcase
unless %w[gl vulkan metal].include?(BACKEND)
  raise "BACKEND must be gl, vulkan or metal (got: #{BACKEND})"
end
if BACKEND == "vulkan" && (WINDOWS || DARWIN)
  raise "BACKEND=vulkan is Linux-only (macOS/Windows have no Vulkan sokol_app path here)"
end
if BACKEND == "metal" && !DARWIN
  raise "BACKEND=metal is macOS-only (Linux/Windows keep GL/Vulkan)"
end
VULKAN     = BACKEND == "vulkan"
METAL      = BACKEND == "metal"
# MSVC resolves @[Link("egui_cr_sokol")] to exactly egui_cr_sokol.lib —
# no lib prefix, no -l rewriting like cc (egui_cr_pty.lib likewise).
NATIVE_LIB = WINDOWS ? "lib/egui_cr_sokol.lib" : "lib/libegui_cr_sokol.a"
PTY_LIB    = WINDOWS ? "lib/egui_cr_pty.lib"   : "lib/libegui_cr_pty.a"
# Lottie examples — a live A/B PAIR running the same chat-emoji demo:
# `lottie_crystal` (the pure lottie.cr shard — no flag, no C code, the
# default ui.lottie backend) and `lottie_native` (the rlottie C shim,
# the reference half — needs `LOTTIE=1`). Run both binaries side by
# side; the flag is dev-only: it builds the rlottie shim + archive
# (the vendor tree lands via `rake download:rlottie`, network, once).
LOTTIE_FEATURE = ENV["LOTTIE"] == "1"
# GC backend (compile-time): default bdwgc — the stock Crystal compiler
# (nothing to configure). GC=gogc builds examples through the FORK
# COMPILER — GOGC_CRYSTAL=… points at the fork's crystal binary (its
# stdlib is derived from the binary location); no default, no ~/gogc
# guessing — plus the gogc/gcry runtime AS A SHARD: gogc (github
# OrelSokolov/gogc, with its gcry dependency — the fork of
# sdogruyol/gcry carrying the gogc fixes) sits in lib/ like every
# other shard, resolved through the ordinary CRYSTAL_PATH. The
# app-side contract (the chat100k integration): gcry must be required
# BEFORE the app, and no example carries that require — so GC=gogc
# compiles each example through a GENERATED wrapper
# (tmp/gcwrap/<name>.cr) doing `require "gogc"` (the shard requires
# gcry first) before the app. Binaries gain a _gogc suffix, so the
# bdwgc builds in bin/ stay untouched.
GOGC        = ENV.fetch("GC", "bdwgc").downcase == "gogc"
GOGC_CRYSTAL = ENV["GOGC_CRYSTAL"] ? File.expand_path(ENV["GOGC_CRYSTAL"]) : nil
GOGC_FLAGS  = "-Dgogc -Dgc_none -Dgcry_block_headers -Dgc_write_barrier"
# bin/ is class-partitioned: every example builds into bin/<class>/<name>
# (the same paths the shard.yml `binaries:` carat keys spell).
#   apps/    standalone demos and tools
#   html/    CSS-feature and component proofs (box-shadow, flex, …)
#   clones/  replicas of third-party UIs (the oracle galleries, Raven Music)
#   dbg/     debug probes
# Benchmarks (bench/*.cr) build manually into bin/benchmarks/ — see the
# header comment of each bench file.
BIN_APPS   = %w[
  hello widgets_gallery openfiledialog font_lab logos
  counter_reactive chat notepad notepad_with_exml borderless
  borderless_native
  splash terminal win_properties_demo video inspector_demo icons_browser
  svg_rasterizer paint system_monitor markdown formulas
  crystal3d rounded_window evil_eye tableview text_input ios_demo multitouch_demo
  responsive_demo camera device_api audio remote_image tray voice_echo
  wizard lottie_crystal hello_exml stress_scroll search1m crash_demo
  logs_viewer mobile_gallery mobile_gallery_exml ios_settings ios_settings_exml
  egui_scroll fullscreen_demo android_modal back_forward_demo tv_demo
  inputs_oracle context_menu webfonts download_folder_open file_open
  folder_gallery scroll_anim appicon_gallery style_tag_demo
  unlock_slider very_long_scroll empty
  gallery_widgets
  pingpong
  cosmic_planet
  gc_and_fps_counter
  gpu_scroll
]
BIN_HTML   = %w[
  html_gallery html_positions box_shadow box_shadow_showcase
  box_shadow_wrapper partial_border css_showcase form_validation
  flex_demo transform_showcase
]
BIN_CLONES = %w[theme_gallery music_gen music_widgets_manual spaces_arena]
BIN_DBG    = %w[resize_dbg glyph_dbg double_scroll_dbg]
# WebKit driver examples — macOS-only (the driver raises on other
# platforms; the archive below is not built there either).
BIN_APPS << "webview_compare" if DARWIN
BIN_APPS << "swipe_tabs_compare" if DARWIN
BIN_APPS << "browser" if DARWIN
BIN_DIR    = (BIN_APPS.product(["apps"]) + BIN_HTML.product(["html"]) +
              BIN_CLONES.product(["clones"]) + BIN_DBG.product(["dbg"])).to_h
EXAMPLES   = BIN_APPS + BIN_HTML + BIN_CLONES + BIN_DBG
if LOTTIE_FEATURE
  EXAMPLES << "lottie_native"
  BIN_DIR["lottie_native"] = "apps"
end

# ── exml-кодоген как билд-степ (plans/NativeHTML.md §6, Route A) ──────
# Приложение, собираемое из разметки: перед crystal build rake прогоняет
# egui-gen — парсер один раз читает .exml и эмитит литералы Node-дерева
# во ВРЕМЕННЫЙ файл (gitignored), который компилятор вшивает в бинарь.
# Бинарь не читает .exml в рантайме — литералы всегда; живой файл
# (hot-reload) — только явный дев-оверрайд MUSIC_EXML=…, а дев-версия
# на живой разметке — octo-проект examples/apps/music. Ручной запуск:
#   crystal run scripts/egui_gen.cr -- examples/apps/music/app/pages/music.exml out.cr --module X
#   name => [разметка, генерируемый файл, имя модуля]
EXML_APPS = {
  "music_gen" => ["examples/apps/music/app/pages/music.exml",
                  "examples/music_components/music_gen.cr", "MusicUi"],
  "mobile_gallery_exml" => ["assets/mobile_gallery.exml",
                            "examples/mobile_components/mobile_gallery_gen.cr",
                            "MobileGalleryUi"],
}

def gen_exml!(names)
  (names & EXML_APPS.keys).each do |name|
    markup, out, mod = EXML_APPS[name]
    puts "▶ egui-gen #{markup} → #{out}"
    unless system("crystal", "run", "scripts/egui_gen.cr", "--",
                  markup, out, "--module", mod)
      raise "egui-gen failed for #{name} (#{markup})"
    end
  end
end

# Run `script` (cl/lib) inside the MSVC x64 environment. Crystal's
# windows-msvc target links against the MSVC/Windows-SDK runtimes, so the
# vendor C code must be built with cl.exe too — not MinGW gcc.
def msvc(script)
  vswhere = "C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe"
  unless File.exist?(vswhere)
    raise "vswhere.exe not found — install Visual Studio 2022 (or its Build " \
          "Tools) with the \"Desktop development with C++\" workload"
  end
  vs = %x{"#{vswhere}" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath}.strip
  raise "MSVC C++ tools not found (vswhere returned nothing)" if vs.empty?
  vcvars = File.join(vs, "VC", "Auxiliary", "Build", "vcvars64.bat")
  sh %Q{cmd /c ""#{vcvars}" >nul && #{script}"}
end

# Incremental native build: each shim object rebuilds only when its .c or
# the vendor headers it includes change, and the archive only when an
# object does. Plain tasks here would recompile everything on every
# `rake build:native` / `rake build:examples` (the latter depends on the
# former — crosspack runs both, so the shims were built twice per run).
OBJ_EXT = WINDOWS ? ".obj" : ".o"

# Backend stamp for the sokol shim object: the .o path is shared between
# the gl and vulkan builds, and timestamps alone can't see a -D change —
# a flip would silently link the old backend's object into the new
# archive. So a mismatching stamp drops both the stamp and the object,
# forcing a full recompile/re-archive through the normal file rules.
NATIVE_BACKEND_STAMP = "lib/.native-backend"
stamped = begin
  File.read(NATIVE_BACKEND_STAMP).strip
rescue StandardError
  nil
end
if stamped != BACKEND
  # drop the archive too: nothing may link a stale object of the OTHER
  # backend (build:dev/spec would otherwise silently pick it up)
  FileUtils.rm_f([NATIVE_BACKEND_STAMP, "lib/sokol_shim#{OBJ_EXT}", NATIVE_LIB])
end
file NATIVE_BACKEND_STAMP do
  FileUtils.mkdir_p("lib")
  File.write(NATIVE_BACKEND_STAMP, BACKEND)
end

# Headers each shim pulls in (see its #include block) — an edited vendor
# header must trigger a recompile, not just an edited src/c_extensions/*.c.
SHIM_HEADERS = {
  "sokol_shim" => %w[
    src/c_extensions/bench_font.h
    src/c_extensions/shaders/video_quad_spv.h
    src/c_extensions/shaders/sdf_mask_spv.h
    vendor/sokol/sokol_app.h
    vendor/sokol/sokol_gfx.h
    vendor/sokol/sokol_glue.h
    vendor/sokol/sokol_log.h
    vendor/sokol/util/sokol_gl.h
    vendor/fontstash/fontstash.h
    vendor/stb_image.h
    vendor/sokol/util/sokol_fontstash.h
  ],
  "nanosvg_shim" => %w[
    vendor/nanosvg/nanosvg.h
    vendor/nanosvg/nanosvgrast.h
  ],
  "pty_shim" => [],
}

# LOTTIE=1: the rlottie C shim (needs the vendored upstream tree). Its
# archive is separate — like the PTY lib, so apps that never require
# "egui/driver/rlottie" link no C++ runtime.
if LOTTIE_FEATURE
  SHIM_HEADERS["rlottie_shim"] = %w[
    vendor/rlottie/inc/rlottie_capi.h
    vendor/rlottie/inc/rlottiecommon.h
  ]
end

SHIM_HEADERS.each do |shim, headers|
  obj = "lib/#{shim}#{OBJ_EXT}"
  # the backend stamp gates the sokol shim: a BACKEND flip recompiles it
  prereqs = ["src/c_extensions/#{shim}.c"] + headers
  prereqs << NATIVE_BACKEND_STAMP if shim == "sokol_shim"
  file obj => prereqs do    FileUtils.mkdir_p("lib")
    if WINDOWS
      includes = case shim
        when "sokol_shim"        then "/Ivendor\\sokol /Ivendor\\fontstash /Ivendor"
        when "nanosvg_shim"      then "/Ivendor\\nanosvg"
        when "rlottie_shim"      then "/Ivendor\\rlottie\\inc"
        else ""
      end
      msvc(
        # /MD: match Crystal's windows-msvc binaries (dynamic CRT) — avoids
        # the LNK4098 LIBCMT clash and two-CRT havoc at runtime.
        # /experimental:c11atomics: MSVC's /std:c11 ships <stdatomic.h>
        # behind this opt-in — without it the shim's atomic_llong sh_rr_hz
        # watchdog slots die with C1189 "C atomic support is not enabled".
        "cl /nologo /O2 /MD /std:c11 /experimental:c11atomics /c src\\c_extensions\\#{shim}.c #{includes} " \
        "/Fo#{obj.tr('/', '\\')}"
      )
    else
      # macOS: sokol_app's backend is Objective-C (Cocoa/NSOpenGL), so the
      # shim must be compiled as ObjC even though it is a .c file.
      args = case shim
        when "sokol_shim"
          "#{DARWIN ? "-x objective-c" : ""} -Ivendor/sokol -Ivendor/fontstash -Ivendor -Isrc/c_extensions/shaders " \
          "#{" -DSOKOL_VULKAN" if VULKAN}#{" -DSOKOL_METAL" if METAL}"
        when "nanosvg_shim"      then "-Ivendor/nanosvg"
        when "rlottie_shim"      then "-Ivendor/rlottie/inc"
        else ""
      end
      sh "cc -O2 #{args} -c src/c_extensions/#{shim}.c -o #{obj}"
    end
  end
end

# FFmpeg dev headers (<libavutil/hwcontext.h>): the only consumers are
# the video example and its C pool — everything else builds clean without
# them, and a fresh Windows box has no FFmpeg at all. Probe order:
# pkg-config (Linux/macOS), FFMPEG_DIR (SDK root or include dir) and the
# default vcpkg tree (Windows). Returns the -I flag, or nil when absent.
# Vendored FFmpeg dev SDK (vendor/ffmpeg — win64 shared, populated by
# `rake download:ffmpeg`): an FFMPEG_DIR-shaped SDK root whose ABI matches
# examples/video/ffmpeg.cr's hand-rolled struct offsets (libavformat 61 /
# libavcodec 61 / libavutil 59 — FFmpeg 7.1.x; never point these probes
# at a newer major). The desktop link may still resolve to a newer
# system FFmpeg (Homebrew: 9.x) — the fields whose offsets drift between
# majors are read through the C accessors in src/c_extensions/video_pool.c
# (LibVideoPool.frame_*/cctx_*), the rest of the structs stay 7.1-pinned
# and unused fields must stay unused. Also holds the avformat/avcodec/...
# import libs the video example's @[Link]s resolve against, and the
# runtime DLLs.
VENDORED_FFMPEG_SDK = "vendor/ffmpeg"

def ffmpeg_include_flag
  inc = %x{pkg-config --cflags-only-I libavutil 2>/dev/null}.strip unless WINDOWS
  return inc unless inc.nil? || inc.empty?
  dirs = []
  dirs.concat([ENV["FFMPEG_DIR"], File.join(ENV["FFMPEG_DIR"], "include")]) if ENV["FFMPEG_DIR"]
  dirs.concat(%w[/opt/homebrew/include /usr/local/include /usr/include])
  dirs.concat([VENDORED_FFMPEG_SDK, File.join(VENDORED_FFMPEG_SDK, "include")]) if WINDOWS
  dirs.concat(Dir["C:/vcpkg/installed/*/include"]) if WINDOWS
  dir = dirs.compact.find { |d| File.exist?(File.join(d, "libavutil", "hwcontext.h")) }
  dir ? "-I#{dir}" : nil
end

# Video-pool helper archive (src/c_extensions/video_pool.c): avutil-linked C kept
# out of the core shim — only the video example links it (see the link
# flags in #build_examples). The libva export/sync bodies are Linux-only
# (#ifdef'd in the source); on macOS/Windows the generic hwcontext pool
# helpers remain and the VAAPI entry points answer -1.
VIDEO_POOL_OBJ = "lib/video_pool#{OBJ_EXT}"
# MSVC finds <name>.lib only (no lib-prefix fallback — unlike the
# POSIX ld -l form below), and Crystal's .lib locate check matches:
# drop the prefix like the other Windows archives (egui_cr_sokol.lib).
VIDEO_POOL_LIB = WINDOWS ? "lib/egui_video.lib" : "lib/libegui_video.a"
file VIDEO_POOL_OBJ => ["src/c_extensions/video_pool.c"] do
  FileUtils.mkdir_p("lib")
  inc = ffmpeg_include_flag || ""
  if WINDOWS
    msvc("cl /nologo /O2 /MD /std:c11 /c src\\c_extensions\\video_pool.c #{inc} " \
         "/Fo#{VIDEO_POOL_OBJ.tr('/', '\\')}")
  else
    sh "cc -O2 #{inc} -c src/c_extensions/video_pool.c -o #{VIDEO_POOL_OBJ}"
  end
end
file VIDEO_POOL_LIB => [VIDEO_POOL_OBJ] do
  FileUtils.mkdir_p("lib")
  FileUtils.rm_f(VIDEO_POOL_LIB)
  if WINDOWS
    msvc("lib /NOLOGO /OUT:#{VIDEO_POOL_LIB.tr('/', '\\')} " \
         "#{VIDEO_POOL_OBJ.tr('/', '\\')}")
  else
    sh "ar rcs #{VIDEO_POOL_LIB} #{VIDEO_POOL_OBJ}"
  end
end

# Which shim objects go into which archive. The PTY shim gets its own
# library so terminal embedders that never open a window link no
# sokol/GL/X11; nanosvg stays with sokol (sokol.cr itself requires it
# as the dev-only C rasterizer behind C_EXTENSIONS). Audio playback
# lives in the minaudio shard (lib/minaudio after `shards install`) —
# see the build:minaudio task below.
# The rlottie shim archive (LOTTIE=1): its own library so embedders
# that never require "egui/driver/rlottie" link no C++ runtime — the
# egui_cr_pty split applied to Lottie.
RLOTTIE_LIB = WINDOWS ? "lib/egui_cr_rlottie.lib" : "lib/libegui_cr_rlottie.a"
# WKWebView shim (src/c_extensions/webview_shim.m): its own archive so apps
# that never require "egui/driver/webview" link no WebKit — the
# egui_cr_pty split applied to the browser view. macOS-only: the
# archive is not built on Linux/Windows (no example references it
# there either).
WEBVIEW_OBJ = "lib/webview_shim.o"
WEBVIEW_LIB = "lib/libegui_cr_webview.a"
if DARWIN
  file WEBVIEW_OBJ => ["src/c_extensions/webview_shim.m"] do
    FileUtils.mkdir_p("lib")
    # -fobjc-arc: blocks + associated objects; the webview's lifetime
    # is its superview (see the shim header).
    sh "cc -O2 -fobjc-arc -x objective-c " \
       "-c src/c_extensions/webview_shim.m -o #{WEBVIEW_OBJ}"
  end
  file WEBVIEW_LIB => [WEBVIEW_OBJ] do
    FileUtils.mkdir_p("lib")
    FileUtils.rm_f(WEBVIEW_LIB)
    sh "ar rcs #{WEBVIEW_LIB} #{WEBVIEW_OBJ}"
  end
end
ARCHIVES = {
  NATIVE_LIB => %w[sokol_shim nanosvg_shim],
  PTY_LIB    => %w[pty_shim],
}
ARCHIVES[RLOTTIE_LIB] = %w[rlottie_shim] if LOTTIE_FEATURE

# minaudio.cr's static library (SystemPorts::Audio). Built by the
# shard's own Rakefile from its vendored single-header C; apps opt in
# with require "egui/driver/audio", the @[Link] attributes live in
# the shard. Plain `rake` there is incremental, so this is cheap.
# minaudio.cr builds libminaudio.a on POSIX toolchains and miniaudio.lib
# under MSVC (its own Rakefile switches on Gem.win_platform?).
MINAUDIO_LIB = WINDOWS ? "lib/minaudio/lib/miniaudio.lib" : "lib/minaudio/lib/libminaudio.a"
file MINAUDIO_LIB do
  sh "cd lib/minaudio && rake build"
end

# The upstream rlottie static library (LOTTIE=1), built by its own
# CMake from vendor/rlottie. Threads/cache off: render() runs
# synchronously on the UI thread and memoization lives on the Crystal
# side (the NanoSvgCr pattern). Artifact copied to a fixed path so the
# @[Link("rlottie")] + -Llib/rlottie link line never depends on the
# generator's layout (single-config Makefiles/Ninja put it directly in
# the build dir, multi-config ones under Release/).
RLOTTIE_A = WINDOWS ? "lib/rlottie/rlottie.lib" : "lib/rlottie/librlottie.a"
file RLOTTIE_A => ["src/c_extensions/rlottie_stb_glue.c"] do
  unless File.directory?("vendor/rlottie")
    raise "vendor/rlottie missing — run `rake download:rlottie` first"
  end
  FileUtils.mkdir_p("lib/rlottie")
  built = WINDOWS ? "lib/rlottie/build/rlottie.lib" : nil
  if WINDOWS
    # Static rlottie defaults to /MT (CMakeLists), but the rest of the
    # vendor code is /MD — match it to avoid the LNK4098 two-CRT clash.
    msvc("cmake -G \"NMake Makefiles\" -S vendor\\rlottie -B lib\\rlottie\\build " \
         "-DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DLOTTIE_MODULE=OFF " \
         "-DLOTTIE_THREAD=OFF -DLOTTIE_CACHE=OFF -DLOTTIE_TEST=OFF " \
         "-DCMAKE_CXX_FLAGS_RELEASE=\"/MD\" && " \
         "cmake --build lib\\rlottie\\build --target rlottie")
    # Strip rlottie's embedded jpeg/png-only stb_image (sokol_shim.obj
    # carries the full build — duplicate symbols otherwise) and splice
    # in the forwarding glue (src/c_extensions/rlottie_stb_glue.c).
    msvc("cl /nologo /O2 /MD /std:c11 /c src\\c_extensions\\rlottie_stb_glue.c " \
         "/Fo#{File.join('lib', 'rlottie_stb_glue.obj').tr('/', '\\')} && " \
         "lib /nologo /REMOVE:stb_image.cpp.o lib\\rlottie\\build\\rlottie.lib")
    FileUtils.cp(built, RLOTTIE_A)
    sh "lib /nologo #{RLOTTIE_A.tr('/', '\\')} #{File.join('lib', 'rlottie_stb_glue.obj').tr('/', '\\')}"
  else
    # -U__ARM_NEON__: rlottie's arm64 path is broken upstream — the
    # NEON C++ helper (vdrawhelper_neon.cpp) calls 32-bit-only pixman
    # asm that its CMake never assembles (the guard variable ARCH is
    # set nowhere), and the asm itself is .arch armv7a anyway. Undefine
    # __ARM_NEON__ for the whole library so the generic draw helpers in
    # vdrawhelper.cpp compile in instead (their #if matches).
    sh "cmake -S vendor/rlottie -B lib/rlottie/build -DCMAKE_BUILD_TYPE=Release " \
       "-DBUILD_SHARED_LIBS=OFF -DLOTTIE_MODULE=OFF -DLOTTIE_THREAD=OFF " \
       "-DLOTTIE_CACHE=OFF -DLOTTIE_TEST=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 " \
       "-DCMAKE_CXX_FLAGS=\"-U__ARM_NEON__\""
    sh "cmake --build lib/rlottie/build --target rlottie"
    built = Dir.glob("lib/rlottie/build/**/librlottie.a").first
    # Strip rlottie's embedded jpeg/png-only stb_image — sokol_shim.o
    # already carries the full build, and the duplicate stbi_* symbols
    # are a hard error for Mach-O ld. The glue object re-provides
    # rlottie's lottie_image_* entry points by forwarding to the sokol
    # shim's stb (so GIF/PIC-bearing lotties decode too).
    sh "cc -O2 -c src/c_extensions/rlottie_stb_glue.c -o lib/rlottie_stb_glue.o"
    sh "ar d #{built} stb_image.cpp.o"
    sh "ar r #{built} lib/rlottie_stb_glue.o"
    FileUtils.cp(built, RLOTTIE_A)
  end
end

ARCHIVES.each do |lib, shims|
  objs = shims.map { |shim| "lib/#{shim}#{OBJ_EXT}" }
  file lib => objs do
    FileUtils.mkdir_p("lib")
    # Recreate from scratch: `ar rcs` only adds/replaces members, so a
    # dropped shim would linger in an existing archive forever.
    FileUtils.rm_f(lib)
    if WINDOWS
      if lib == NATIVE_LIB
        # FreeType import lib + dll (scripts/fetch_freetype.bat is a no-op
        # once lib/freetype.lib and bin/freetype.dll are in place).
        sh "scripts\\fetch_freetype.bat"
      end
      msvc("lib /nologo /OUT:#{lib.tr('/', '\\')} #{objs.join(' ').tr('/', '\\')}")
    else
      sh "ar rcs #{lib} #{objs.join(' ')}"
    end
  end
end

desc "Build vendor C code into #{NATIVE_LIB} (sokol) + #{PTY_LIB} (pty shim) + minaudio shard lib"
task "build:native" => ARCHIVES.keys + [MINAUDIO_LIB] +
  (LOTTIE_FEATURE ? [RLOTTIE_A] : []) + (VULKAN ? ["shaders"] : []) +
  (DARWIN ? [WEBVIEW_LIB] : [])

# The octo CLI is pure Crystal (stdlib-only — no native backend link),
# so its build is a plain crystal build of tools/octo.cr.
desc "Compile bin/octo (from tools/octo.cr)"
task "build:cli" do
  # bin/ is gitignored — a fresh checkout (CI) has no bin/ for ld to
  # write bin/octo into.
  FileUtils.mkdir_p("bin")
  sh "crystal build tools/octo.cr -o bin/octo"
end


# Video-quad shaders → SPIR-V → C header (src/c_extensions/shaders/video_quad_spv.h).
# Vulkan has no runtime GLSL: the blobs are compiled here and included by
# src/c_extensions/sokol_shim.c under SOKOL_VULKAN. glslang-tools provides the
# compiler; the GL backends keep runtime-compiled source twins in the shim.
#
# Generates a SPIR-V blob header from src/c_extensions/shaders/<base>.{vert,frag}:
# `rake shaders` drives every pair below through it.
def spv_header(base, sym_vs, sym_fs, guard, comment)
  hdr = "src/c_extensions/shaders/#{base}_spv.h"
  file hdr => ["src/c_extensions/shaders/#{base}.vert",
               "src/c_extensions/shaders/#{base}.frag"] do
    %w[vert frag].each do |stage|
      sh "glslangValidator -V --target-env vulkan1.1 " \
         "-o src/c_extensions/shaders/#{base}_#{stage}.spv " \
         "src/c_extensions/shaders/#{base}.#{stage}"
    end
    blobs = %w[vert frag].map do |stage|
      words = File.read("src/c_extensions/shaders/#{base}_#{stage}.spv", mode: "rb")
        .unpack("V*")
      [words, stage == "vert" ? sym_vs : sym_fs]
    end
    header =
      "// GENERATED by `rake shaders` (glslangValidator) from\n" \
      "// src/c_extensions/shaders/#{base}.{vert,frag} — do not edit by hand.\n" \
      "// #{comment}\n" \
      "#ifndef #{guard}\n" \
      "#define #{guard}\n" \
      "#include <stddef.h>\n" \
      "#include <stdint.h>\n\n"
    body = blobs.map do |words, name|
      rows = words.each_slice(6)
        .map { |row| "    " + row.map { |w| format("0x%08x", w) }.join(", ") }
      "static const uint32_t #{name}[] = {\n#{rows.join(",\n")},\n};\n" \
      "static const size_t #{name}_len = #{words.size * 4};\n"
    end.join("\n")
    File.write(hdr, header + body + "\n#endif // #{guard}\n")
  end
  hdr
end

VIDEO_SPV_HDR  = spv_header("video_quad", "sh_video_vs_spv", "sh_video_fs_spv",
  "EGUI_VIDEO_QUAD_SPV_H", "SPIR-V (Vulkan 1.1) for the zero-copy video quad pipeline.")
SDF_MASK_SPV_HDR = spv_header("sdf_mask", "sh_sdf_mask_vs_spv",
  "sh_sdf_mask_fs_spv", "EGUI_SDF_MASK_SPV_H",
  "SPIR-V (Vulkan 1.1) for the rounded-clip mask (g_sdf_mask_pip twins).")

desc "Compile Vulkan shaders to SPIR-V headers (video quad, rounded-clip mask)"
task "shaders" => [VIDEO_SPV_HDR, SDF_MASK_SPV_HDR]

# --- GC=gogc plumbing (see the GOGC comment at the top) ------------------

# Validate the fork compiler (GOGC_CRYSTAL — explicit, no default) and
# derive its stdlib (…/crystal/bin/crystal → …/crystal/src). Returns
# the CRYSTAL_PATH the fork-compiler child processes need: framework
# src/ + lib/ (where the gogc/gcry shards live like every other dep)
# and the fork's own stdlib last — never the host crystal's (the
# fork's codegen expects its own).
def gogc_prepare!
  unless GOGC_CRYSTAL
    raise "GC=gogc: GOGC_CRYSTAL is not set — point it at the fork compiler binary (e.g. GOGC_CRYSTAL=~/gogc/crystal/bin/crystal)"
  end
  unless File.executable?(GOGC_CRYSTAL)
    raise "GC=gogc: no fork compiler at #{GOGC_CRYSTAL} (GOGC_CRYSTAL)"
  end
  stdlib = File.expand_path("src", File.dirname(File.dirname(GOGC_CRYSTAL)))
  unless Dir.exist?(stdlib)
    raise "GC=gogc: no fork stdlib at #{stdlib} (expected next to the GOGC_CRYSTAL binary)"
  end
  [File.expand_path("src"), File.expand_path("lib"), stdlib].join(":")
end

# GC=gogc: the wrapper an example compiles through. The gogc shard
# must be required BEFORE the app (its src/gogc.cr requires gcry first
# — the same contract the chat100k project's src/main.cr follows
# (examples/apps/chat100k)), and examples
# carry no gogc require of their own: the runtime is a shard, the app
# opts in. The example's own relative requires (../src/egui/…) resolve
# against the example file, not the wrapper — the require is
# transparent to it.
def gogc_wrapper(name)
  dir = "tmp/gcwrap"
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "#{name}.cr")
  File.write(path, <<~CR)
    # GENERATED by the Rakefile (GC=gogc) — do not edit. The gogc
    # runtime is required BEFORE the app (the shard requires gcry
    # first); the example itself follows unchanged.
    {% if flag?(:gogc) %}
      require "gogc"
    {% end %}

    require "../../examples/#{name}"
  CR
  path
end

# GC=gogc: the env the fork-compiler child processes get on top of the
# worker's cache dir. PATH: the stdlib's OpenSSL version probe shells
# out to `pkg-config --modversion libssl` at compile time — without
# pkg-config in PATH it takes the pre-3.0 branch and references
# EVP_MD_size, which brew's openssl@4 removed → link error. Only
# prepended when pkg-config is not already reachable.
def gogc_build_env(cache, gogc_path)
  env = {"CRYSTAL_CACHE_DIR" => cache, "CRYSTAL_PATH" => gogc_path}
  path = ENV.fetch("PATH", "")
  unless path.split(File::PATH_SEPARATOR).any? { |d| File.executable?(File.join(d, "pkg-config")) }
    env["PATH"] = "/opt/homebrew/bin:#{path}"
  end
  env
end

# --- gc_synth_bench: bdwgc vs gogc, RAM_SPEED как параметр ------------------
# Синтетический рендер-цикл (bench/gc_synth_bench.cr): governor темпит
# память приложения до RAM_MBPS, сборщики сравниваются каждый в своём
# штатном режиме. Подробности — шапка bench/gc_synth_bench.cr.
GC_SYNTH_SRC  = "bench/gc_synth_bench.cr"
GC_SYNTH_BIN  = "bin/benchmarks/gc_synth_bench"
GC_SYNTH_GOGC = "bin/benchmarks/gc_synth_bench_gogc"

desc "Build gc_synth_bench binaries: bdwgc always, gogc when GOGC_CRYSTAL is set"
task "gc:build" do
  FileUtils.mkdir_p("bin/benchmarks")
  sh "crystal build --release #{GC_SYNTH_SRC} -o #{GC_SYNTH_BIN}"
  if GOGC_CRYSTAL
    gogc_path = gogc_prepare!
    wrap = File.join("tmp", "gcwrap", "gc_synth_bench.cr")
    File.write(wrap, <<~CR)
      # GENERATED by the Rakefile (gc:build) — do not edit. The gogc
      # runtime is required BEFORE the app (the shard requires gcry
      # first); the bench itself carries no gogc require of its own.
      {% if flag?(:gogc) %}
        require "gogc"
      {% end %}

      require "../../bench/gc_synth_bench"
    CR
    env = gogc_build_env("tmp/gogc-cache-bench", gogc_path)
    sh env, "#{GOGC_CRYSTAL} build --release #{wrap} -o #{GC_SYNTH_GOGC} #{GOGC_FLAGS}"
  else
    puts "gc:build: GOGC_CRYSTAL not set — bdwgc binary only " \
         "(GOGC_CRYSTAL=#{File.expand_path("~/gogc/crystal/bin/crystal")} для gogc-бинаря)"
  end
end

# Свип RAM_MBPS по обоим бинарям: таблица + tmp/gc_synth/*.json.
# Нагрузка/сценарии переопределяются env: ALLOC_MB LIVE_MB MUT_KB
# FRAMES WARMUP MODE; сетка — GC_SYNTH_RATES (МБ/с, запятая).
desc "Run gc_synth_bench RAM_MBPS sweep for bdwgc and gogc, print table"
task "gc:bench" => "gc:build" do
  require "json"
  rates = (ENV["GC_SYNTH_RATES"] || "64,128,256,512,1024").split(",").map(&:strip)
  common = {
    "ALLOC_MB" => ENV.fetch("ALLOC_MB", "1"),
    "LIVE_MB"  => ENV.fetch("LIVE_MB", "8"),
    "MUT_KB"   => ENV.fetch("MUT_KB", "64"),
    "FRAMES"   => ENV.fetch("FRAMES", "300"),
    "WARMUP"   => ENV.fetch("WARMUP", "30"),
    "MODE"     => ENV.fetch("MODE", "frame"),
  }
  bins = [[GC_SYNTH_BIN, "bdwgc"]]
  bins << [GC_SYNTH_GOGC, "gogc"] if File.executable?(GC_SYNTH_GOGC)
  # Go-эталон (bench/gc_synth_bench.go): тот же workload/методология —
  # конкурентный mark рантайма Go как ориентир latency-контракта.
  go_bin = File.join("bin", "benchmarks", "gc_synth_bench_go")
  bins << [go_bin, "go"] if File.executable?(go_bin)
  out_dir = File.join("tmp", "gc_synth")
  FileUtils.mkdir_p(out_dir)

  rows = []
  bins.each do |bin, name|
    rates.each do |rate|
      json_path = File.join(out_dir, "#{name}_r#{rate}.json")
      env = common.merge("RAM_MBPS" => rate, "JSON_OUT" => json_path)
      unless system(env, bin)
        puts "#{RED}run failed: #{name} RAM=#{rate}#{RESET}"
        next
      end
      j = JSON.parse(File.read(json_path))
      rows << [name, rate, j]
    end
  end

  puts "\n%-6s %6s | %8s %8s %8s %5s | %7s %7s | %7s %6s | %8s" %
       ["gc", "ram", "p50", "p99", "max", "ov%", "pause99", "pauseMax",
        "gcCPU%", "heapMB", "taxP50"]
  rows.sort_by { |n, r, _| [r.to_i, n] }.each do |name, rate, j|
    fm, pm = j["frames_ms"], j["pause_ms"]
    gcm = j["gogc"] || j["bdwgc"] || (j["go"] || {})
    puts "%-6s %6s | %8.3f %8.3f %8.3f %5.1f | %7.3f %7.3f | %7.2f %6d | %8.3f" %
         [name, rate, fm["p50"], fm["p99"], fm["max"], fm["over_budget_pct"],
          pm["p99"], pm["max"], gcm["cpu_share"] * 100, j["heap_mb"], fm["tax_p50_ms"]]
  end
  agg = File.join(out_dir, "report.json")
  File.write(agg, JSON.pretty_generate(
    rates: rates, workload: common,
    runs: rows.map { |n, r, j| { "gc" => n, "ram_mbps" => r.to_i }.merge(j) }
  ) + "\n")
  puts "\nJSON: #{agg} · per-run: #{out_dir}/<gc>_r<mbps>.json"
end

# Warm ONE compiler cache with a single small build, then clone it into
# every empty worker slot. On a fresh clone (or after a cache wipe) the
# parallel build would otherwise compile the whole dependency tree —
# egui core + the nanosvg shard — once PER WORKER (~30s each, release).
# The C shim's compile-once-.o analogy, done with CRYSTAL_CACHE_DIR:
# the warm-up pays the full compile once, the workers then mostly link
# (a cold logos build is ~30s, a warm one ~4s). No-op when every slot
# is already populated. gogc_path (GC=gogc): warm through the FORK
# compiler + the hello wrapper + the gogc flags — the stock warm would
# fill the slots with the homebrew compiler's units.
def warm_compiler_caches(jobs, opt_flags, lib_flag, gogc_path = nil)
  slots = (0...jobs).map { |i| File.expand_path(".crystal-cache/j#{i % 8}") }
  return if slots.all? { |d| Dir.exist?(d) && !Dir.empty?(d) }
  warm = slots.first
  if gogc_path
    puts "▶ cache warm-up (hello, gogc #{opt_flags.empty? ? "dev" : opt_flags.strip})"
    env = gogc_build_env(warm, gogc_path)
    cmd = "#{GOGC_CRYSTAL} build #{gogc_wrapper("hello")} -o tmp/cache_warm #{opt_flags}#{GOGC_FLAGS} --link-flags \"#{lib_flag}\""
  else
    puts "▶ cache warm-up (hello, #{opt_flags.empty? ? "dev" : opt_flags.strip})"
    env = {"CRYSTAL_CACHE_DIR" => warm}
    cmd = "crystal build examples/hello.cr -o tmp/cache_warm #{opt_flags}--link-flags \"#{lib_flag}\""
  end
  FileUtils.mkdir_p("tmp")
  system(env, cmd) or return
  slots.drop(1).each do |dst|
    next if Dir.exist?(dst) && !Dir.empty?(dst) # worker already warm
    FileUtils.rm_rf(dst) # half-empty clone target from an aborted run
    FileUtils.cp_r(warm, dst)
  end
ensure
  FileUtils.rm_f("tmp/cache_warm")
end

# Результаты сборки (build_examples): зелёный — успех, красный — провал;
# без ANSI, когда stdout не терминал (CI-логи, пайпы).
GREEN = $stdout.tty? ? "\e[32m" : ""
RED   = $stdout.tty? ? "\e[31m" : ""
RESET = $stdout.tty? ? "\e[0m" : ""

# Shared worker-pool build: concurrent `crystal build` processes scale
# ~N wall-clock (a --release build is effectively one CPU — frontend +
# LLVM opt run in one process), each with its own persistent
# CRYSTAL_CACHE_DIR (.crystal-cache/jN, reused across runs): concurrent
# compilers race on the shared ~/.cache/crystal (tmp-file renames).
# opt_flags: "" (dev), "-O3 " (optimized iteration), "--release ".
def build_examples(names, opt_flags, label)
  gen_exml!(names) # exml-кодоген: временные литералы до crystal build
  FileUtils.mkdir_p(BIN_DIR.values.uniq.map { |c| File.join("bin", c) })
  libdir = File.expand_path("lib")
  # MSVC Crystal resolves library search dirs from /LIBPATH:, not -L.
  # lib/minaudio/lib: the audio shard's static lib (only pulled in when
  # an example requires "egui/driver/audio" — its @[Link] does the rest).
  ma_dir = File.join(libdir, "minaudio", "lib")
  lib_flag = WINDOWS ? "/LIBPATH:#{libdir} /LIBPATH:#{ma_dir}" : "-L#{libdir} -L#{ma_dir}"
  # GNU ld.bfd resolves a static archive's undefined symbols (X11, GL,
  # vulkan) only from libraries placed AFTER it, but Crystal emits the
  # @[Link("egui_cr_sokol")] -l flag after the -lX11/-lGL group — so the
  # archive is passed explicitly, before the shared libs. The later -l
  # stays harmless: its members are already pulled in by then.
  if !WINDOWS && !DARWIN
    lib_flag = "#{File.expand_path(NATIVE_LIB)} #{lib_flag}"
  end
  # examples that need the video-pool helper archive (avutil-linked C,
  # kept out of the core shim): link it explicitly after the shim
  if LOTTIE_FEATURE
    # lib/rlottie: upstream librlottie.a + the C++ standard library it
    # needs (rlottie itself is -fno-exceptions -fno-rtti, but std::vector
    # / std::string still pull the runtime). Only the lottie example's
    # @[Link]s actually drag the archive in.
    lib_flag += " /LIBPATH:#{File.join(libdir, 'rlottie')}" if WINDOWS
    lib_flag += " -L#{File.join(libdir, 'rlottie')}" unless WINDOWS
    lib_flag += DARWIN ? " -lc++" : " -lstdc++" unless WINDOWS
  end
  if DARWIN
    # sokol_app needs the Cocoa frameworks; FreeType lives in the brew
    # prefix (-L only — @[Link("freetype")] already adds -lfreetype).
    # AVFoundation/CoreMedia: the shim's camera section (one big object)
    # references them, so every macOS example link pulls them in. The 3D API
    # framework follows the backend: NSOpenGL (GL) or CAMetalLayer/Metal;
    # Metal also wants CoreVideo (the zero-copy video path's
    # CVMetalTextureCache lives there).
    ft_libs = %x{pkg-config --libs-only-L freetype2 2>/dev/null}.strip
    ft_libs = "-L/opt/homebrew/lib" if ft_libs.empty?
    # FFmpeg is keg-only (brew: /opt/homebrew/opt/ffmpeg/lib — outside
    # ld's default search); the video example's @[Link]s need the -L.
    ff_libs = %x{pkg-config --libs-only-L libavutil 2>/dev/null}.strip
    ff_libs = "-L/opt/homebrew/opt/ffmpeg/lib" if ff_libs.empty?
    gfx_fw = METAL ? "Metal" : "OpenGL"
    cv_fw = METAL ? " -framework CoreVideo" : ""
    lib_flag = "#{lib_flag} #{ft_libs} #{ff_libs} -framework Cocoa " \
               "-framework #{gfx_fw} -framework QuartzCore " \
               "-framework AVFoundation -framework CoreMedia " \
               "-framework IOKit#{cv_fw}"
  end
  # Vulkan backend (BACKEND=vulkan, Linux): sokol_app calls into
  # libvulkan directly — every example link needs it.
  lib_flag = "#{lib_flag} -lvulkan" if VULKAN
  # Capped at 8 to bound peak RAM (~1-2 GB per compiler); override with JOBS=.
  jobs = Integer(ENV.fetch("JOBS", [Etc.nprocessors, names.size, 8].min))
  # the video example links the helper archive — build it first. The pool
  # compiles avutil-linked C, so without FFmpeg dev headers there is
  # nothing to build against: a full-set build skips the example with a
  # notice, an explicit `rake build:dev[video]` fails with instructions.
  if names.include?("video") && ffmpeg_include_flag.nil?
    msg = "no FFmpeg dev headers (libavutil/hwcontext.h) — install FFmpeg dev " \
          "(Windows: rake download:ffmpeg, vcpkg install ffmpeg, or point " \
          "FFMPEG_DIR at the SDK root)"
    raise "video example: #{msg}" if names == ["video"]
    names -= ["video"]
    puts "⚠ #{msg} — skipping the video example"
  end
  Rake::Task[VIDEO_POOL_LIB].invoke if names.include?("video")
  # GC=gogc: validate the fork compiler — before the pool (FileUtils
  # from worker threads would race).
  gogc_path = GOGC ? gogc_prepare! : nil
  label = "#{label}#{label.empty? ? "gogc" : " gogc"}" if GOGC
  warm_compiler_caches(jobs, opt_flags, lib_flag, gogc_path)
  queue = names.dup
  queue.extend(MonitorMixin) # pop from worker threads
  failures = []
  lock = Thread::Mutex.new
  Array.new(jobs) do |i|
    Thread.new do
      cache = File.expand_path(".crystal-cache/j#{i % 8}")
      env = gogc_path ? gogc_build_env(cache, gogc_path) : {"CRYSTAL_CACHE_DIR" => cache}
      loop do
        name = queue.synchronize { queue.empty? ? nil : queue.shift }
        break unless name
        out = "bin/#{BIN_DIR.fetch(name)}/#{name}"
        # GC=gogc: the example compiles through the generated wrapper
        # (gcry required before the app) with the fork compiler and the
        # gogc flags; the _gogc suffix keeps the bdwgc binary intact.
        crystal = "crystal"
        src = "examples/#{name}.cr"
        gflags = ""
        if GOGC
          out = "#{out}_gogc"
          crystal = GOGC_CRYSTAL
          src = gogc_wrapper(name)
          gflags = "#{GOGC_FLAGS} "
        end
        puts "▶ #{File.basename(crystal)} build #{name} → #{out}#{label.empty? ? "" : " (#{label})"}"
        # video-pool helper archive (src/c_extensions/video_pool.c, avutil-linked
        # C kept out of the core shim) — only the video example pulls it.
        # libva: egui_video_sync_surface (the per-frame vaSyncSurface
        # barrier) lives there; versioned soname — libva-dev is not
        # installed (Linux only; macOS/Windows bodies are #ifdef'd out)
        flags = lib_flag.dup
        if name == "video"
          # VIDEO_POOL_LIB: .lib on Windows (MSVC cannot consume a .a),
          # .a elsewhere. FFMPEG_DIR also holds the avformat/avcodec/...
          # import libs the ffmpeg.cr @[Link]s resolve against.
          flags << " " << File.expand_path(VIDEO_POOL_LIB)
          flags << " /LIBPATH:#{File.join(ENV.fetch('FFMPEG_DIR'), 'lib')}" if WINDOWS && ENV["FFMPEG_DIR"]
          # the Windows zero-copy path (DXZC) allocates GL texture names
          # (glGenTextures — an opengl32.dll export; sokol itself loads
          # GL dynamically and never imports it)
          flags << " opengl32.lib" if WINDOWS
          if WINDOWS && Dir.exist?(File.join(VENDORED_FFMPEG_SDK, "lib"))
            flags << " /LIBPATH:#{File.expand_path(File.join(VENDORED_FFMPEG_SDK, 'lib'))}"
          end
          flags << " -l:libva.so.2" unless WINDOWS || DARWIN
        end
        # search1m/logs_viewer run their ring filter as a parallel
        # map over an ExecutionContext::Parallel pool — the flag
        # (Crystal 1.21) turns the spawns into real threads; other
        # examples keep the classic single-threaded build.
        # macOS detached loop needs it too: the A loop runs on a worker
        # thread (run_detached_mac) parked in AppKit on main — without
        # EC the PTY/dialog/HTTP fibers would live on the parked main
        # context and starve.
        # macOS detached loop needs it too: the A loop runs on a worker
        # thread (run_detached_mac) while main is parked in AppKit —
        # without EC the PTY/dialog/HTTP fibers would live on the
        # parked main context and starve. (iOS cross-builds don't go
        # through build_examples.)
        dflags = %w[search1m logs_viewer].include?(name) || DARWIN ?
                 " -Dexecution_context " : ""
        # ALLOC_TRACER=1: compile the GC allocation tracer in
        # (-Dalloc_tracer → require "allocations_tracer" in
        # src/egui/driver_selector.cr; разбор лога — resolve.rb
        # шарда allocations_tracer.cr). Без env — стоковая сборка.
        dflags += " -Dalloc_tracer " if ENV["ALLOC_TRACER"]
        cmd = "#{crystal} build #{src} -o #{out} #{opt_flags}#{dflags}#{gflags}--link-flags \"#{flags}\""
        # Вывод компилятора буферизуется: параллельные сборки не
        # перемешивают строки, а результат красится целиком (зелёный
        # чекмарк / красный крест с ошибками).
        output, status = Open3.capture2e(env, cmd)
        lock.synchronize do
          if status.success?
            puts "#{GREEN}✓ #{name} → #{out}#{label.empty? ? "" : " (#{label})"}#{RESET}"
          else
            puts "#{RED}✗ #{name}#{RESET}"
            puts "#{RED}#{output}#{RESET}" unless output.empty?
            failures << name
          end
        end
      end
    end
  end.each(&:join)
  raise "example build failed: #{failures.sort.join(', ')}" unless failures.empty?
end

def example_names_for(args)
  # Bracket form (rake build:dev[macos_gallery]) arrives via args; the
  # space form (rake build:dev macos_gallery) lands in ARGV and is picked
  # up here — the bare name resolves to the per-example shorthand task
  # below, so rake doesn't treat it as an unknown task.
  # .uniq: the bare form (rake markdown) delivers the name through BOTH
  # channels (the shorthand invokes build:dev with it AND rake put it in
  # ARGV) — without the dedup the example compiled twice.
  names = ([args[:name]] + ARGV.select { |a| EXAMPLES.include?(a) }).compact.uniq
  # A typo'd bare word (rake build:dev vido) is neither an example nor a
  # defined task: the ARGV scan above silently drops it, names comes up
  # empty and the fallback below builds EVERYTHING — rake's own "unknown
  # task" fires only after that full build. Reject such words up front.
  # Tokens with "[" (build:dev[vido]) are the bracket form — the check
  # below reports those with a cleaner message; "=" and "-" are env
  # assignments and rake's own flags.
  stray = ARGV.reject do |a|
    a.include?("=") || a.include?("[") || a.start_with?("-") ||
      EXAMPLES.include?(a) || Rake::Task.task_defined?(a)
  end
  raise "unknown example(s): #{stray.sort.join(', ')}" unless stray.empty?
  names = EXAMPLES if names.empty?
  unknown = names - EXAMPLES
  raise "unknown example(s): #{unknown.sort.join(', ')}" unless unknown.empty?
  names
end

# --release: these are the shipped demo binaries; a debug build is
# 10-100x slower (the notepad-on-big-files lesson).
desc "Build all examples into bin/ class subdirs (--release)"
task "build:examples" => ["build:native"] do
  build_examples(EXAMPLES, "--release ", "")
end

# Debug build for iteration: same link flags as build:examples but without
# --release, so codegen is parallel and ~3x faster to compile (the release
# LLVM -O3 pass runs single-threaded over the whole ~22k-line src/egui).
# Runtime is 10-100x slower — for shipped binaries use build:release.
# OPT=-O3 is the middle ground ("Optimized iteration" in the README):
# per-unit LLVM opt keeps the shard/stdlib object cache alive across app
# edits (unlike --release's single-module merge), rebuilds stay ~2s while
# running only 2-3x slower than release.
#   rake build:dev[hello]       # one example
#   rake build:dev hello        # one example (space form)
#   rake build:dev              # all examples
#   OPT=-O3 rake build:dev      # optimized iteration
#   GC=gogc GOGC_CRYSTAL=~/gogc/crystal/bin/crystal \
#      rake build:dev[hello]   gogc runtime (shard lib/gogc + gcry,
#                              fork compiler; binary → bin/…/hello_gogc)
# Dev build flags ("-O3 -Degui_img_c " with OPT=-O3): shared by build:dev
# and the checkpoint freshness rebuild, so both hit the same compiler cache
# units. Dev binaries decode bitmaps through the C provider: -Degui_img_c
# flips ImageCodec's layer order (stb first, the pure-Crystal images-decode
# layer as fallback) — an unoptimized Crystal JPEG decode is 10-100x slower
# and folder_gallery crawls. Release and headless builds keep the
# images-decode layer first.
def dev_build_flags
  # Empty for dev, e.g. "-O3 " for the optimized-iteration mode; passed to
  # the cache warm-up too — o3 units live under different cache names
  # (*.o3.o), so a dev-warmed slot does not warm them.
  opt = ENV.fetch("OPT", "").strip
  opt = "#{opt} " unless opt.empty?
  "#{opt}-Degui_img_c "
end

desc "Build example(s) into bin/ without --release (fast iteration; OPT=-O3 for optimized; GC=gogc for the gcry runtime)"
task "build:dev", [:name] => ["build:native"] do |_, args|
  opt = dev_build_flags
  build_examples(example_names_for(args), opt,
                 "dev#{opt.empty? ? "" : " #{opt.strip}"}")
end

# Release build scoped to what you need — the same --release path as
# build:examples, but one example when only one binary is wanted
# (a full release sweep is ~30s/warm example, one is ~30s cold).
#   rake build:release          # all examples
#   rake build:release[paint]   # one example
#   GC=gogc GOGC_CRYSTAL=… rake build:release[paint]  release gogc binary (…_gogc)
desc "Build example(s) into bin/ with --release (shipped binaries)"
task "build:release", [:name] => ["build:native"] do |_, args|
  build_examples(example_names_for(args), "--release ", "")
end

# Per-example shorthands: `rake macos_gallery` dev-builds one example,
# and `rake build:dev macos_gallery` (the space form of
# `rake build:dev[macos_gallery]`) needs the bare name to resolve to a
# task — build:dev already did the work via the ARGV scan in
# example_names_for, so the invoke below is a no-op there (rake tasks
# run once).
EXAMPLES.each do |name|
  desc "Dev-build examples/#{name}.cr into bin/#{BIN_DIR[name]}/ (rake build:dev[#{name}])"
  task name => ["build:native"] do
    Rake::Task["build:dev"].invoke(name)
  end
end

# --- SDF pixel-identity tests (EGUI_SDF=0 vs EGUI_SDF=1) ---
#
# Every example is captured twice (--screenshot, PAUSE=1 freezes frame
# time so both runs paint the same frame) and the two PNGs are compared
# with the twinshot gem: the SDF instanced path (sdf1 = EGUI_SDF=1) must
# match the tessellated path (sdf0 = EGUI_SDF=0, the shipped default)
# within a small pixel-diff ratio. Layout per app (paths in twinshot.yml
# resolve
# against the yml's own folder):
#
#   tmp/sdftest/<app>/twinshot.yml   sdf0/ sdf1/  twinshot-report/default/
#
#   rake sdftest:hello        one app (bin/ binary must exist)
#   rake sdftest:all          every build:dev example, sequential
#   rake sdftest              alias of sdftest:all — prints the failing
#                             apps and fails the task if any
SDFTEST_DIR = "tmp/sdftest"

# The twinshot CLI runs under a ruby that has the gem + deps (vips,
# colorize, nokogiri). Prefer the Homebrew ruby (where the gem is
# installed here), fall back to the rake ruby.
def twinshot_cli
  @twinshot_cli ||= begin
    ruby = ["/opt/homebrew/bin/ruby", RbConfig.ruby].uniq.find do |r|
      system(r, "-e", "require \"twinshot\"", out: File::NULL, err: File::NULL)
    end
    raise "twinshot gem not found (gem install twinshot)" unless ruby
    [ruby, "-e", "require \"twinshot\"; exit Twinshot::CLI.new(ARGV).call"]
  end
end

# One app: capture both legs from the existing bin/ binary, twinshot-
# compare. True = within max_diff_ratio (0.5%). No building — the binaries are
# expected on disk (rake build:dev beforehand).
def sdftest_one(name)
  dir = File.join(SDFTEST_DIR, name)
  bin = "bin/#{BIN_DIR.fetch(name)}/#{name}"
  raise "sdftest #{name}: no binary at #{bin} (rake build:dev[#{name}] first)" unless File.executable?(bin)
  %w[sdf0 sdf1].each do |leg|
    shot = File.join(dir, leg, "#{name}.png")
    FileUtils.mkdir_p(File.dirname(shot))
    FileUtils.rm_f(shot)
    env = { "EGUI_SDF" => (leg == "sdf0" ? "0" : "1"), "PAUSE" => "1" }
    puts "--- sdftest #{name}: #{leg} (#{env["EGUI_SDF"]})"
    unless system(env, bin, "--screenshot", shot)
      puts "sdftest #{name}: FAILED to run with EGUI_SDF=#{env["EGUI_SDF"]}"
      return false
    end
  end
  File.write(File.join(dir, "twinshot.yml"), <<~YML)
    oracle:
      path: sdf0
    current:
      path: sdf1
    png:
      max_diff_ratio: 0.005
  YML
  ok = system(*twinshot_cli, "compare", "--no-open", "-c",
              File.join(dir, "twinshot.yml"))
  puts ok ? "sdftest #{name}: OK" : "sdftest #{name}: DIFF (see #{dir}/twinshot-report/default/)"
  ok
end

desc "SDF pixel-identity test of every already-built example (tmp/sdftest/)"
task "sdftest:all" do
  failed = EXAMPLES.reject { |name| sdftest_one(name) }
  if failed.empty?
    puts "sdftest: all #{EXAMPLES.size} examples are pixel-identical"
  else
    puts "sdftest: FAILED #{failed.size}/#{EXAMPLES.size}:"
    failed.each { |name| puts "  - #{name}" }
    raise "sdftest failed: #{failed.sort.join(', ')}"
  end
end

desc "SDF pixel-identity test of every example — alias of sdftest:all"
task "sdftest" => "sdftest:all"

EXAMPLES.each do |name|
  desc "SDF pixel-identity test of #{name} (EGUI_SDF 0 vs 1, twinshot)"
  task "sdftest:#{name}" do
    sdftest_one(name) or raise "sdftest:#{name} failed"
  end
end

# --- Screenshot checkpoints of the demo apps (twinshot gem ≥ 1.4) ---
#
# A named, immutable set of screenshots of every demo app is the baseline;
# each later capture is compared against it pixel-by-pixel — a diff means
# the UI moved since the checkpoint: a regression, or a change that
# deserves a new checkpoint. Layout (oracle/screenshots/twinshot.yml, paths
# resolve against the yml's folder):
#
#   oracle/screenshots/checkpoints/<name>/<app>.png   one frozen baseline
#   oracle/screenshots/checkpoints/current → <name>   the active one = oracle
#   oracle/screenshots/current/<app>.png              the fresh capture
#   oracle/screenshots/twinshot-report/default/       diff images, reports
#
#   rake checkpoint:create[name]   capture → freeze as `name` (default: a
#                                  timestamp) → make it the baseline
#   rake checkpoint                capture → compare with the baseline; fails
#                                  listing the apps that drifted (checkpoint:verify)
#   rake checkpoint:use[name]      another baseline     rake checkpoint:list
#   rake checkpoint:drop[name]     delete a checkpoint rake checkpoint:capture
#
# APPS=hello,notepad limits a run to those apps (the default is the
# CHECKPOINT_APPS whitelist). Every capture runs fresh binaries only: one
# older than the last commit (or than an uncommitted source edit) is
# rebuilt first, with the build:dev flags.
CHECKPOINT_HOME = "oracle/screenshots"
CHECKPOINT_YML  = File.join(CHECKPOINT_HOME, "twinshot.yml")

# The sweep is a whitelist: every app here is a deliberate baseline, so a
# new example joins the checkpoints by being added to this list — and a
# removed one by being deleted from it. Out of it, and why:
#   live input / live content — no two captures agree, so no baseline:
#     camera voice_echo (mic/camera feed), video (a playing file),
#     browser (a web page), system_monitor (CPU graphs),
#     gc_and_fps_counter search1m logs_viewer svg_rasterizer (FPS/timing
#     readouts in their default UI), evil_eye (follows the cursor),
#     cosmic_planet (rotates), lottie_crystal (Lottie on real time)
#   network — the shot depends on what the wire delivered in time:
#     remote_image webfonts
#   galleries — widgets_gallery gallery_widgets theme_gallery appicon_gallery
#     html_gallery mobile_gallery mobile_gallery_exml folder_gallery: showcase
#     walls of every widget (html_gallery's async Canvas2D bakes, a folder's
#     contents), not app screens — out of the baseline by decision.
#   stress_scroll: NOT non-determinism — segfaults under --screenshot on
#   the current tree (Invalid memory access in the `label` case proc,
#   examples/stress_scroll.cr:26 — the phantom-NaN family); parked out
#   only until the crash is fixed, then it goes back into the list.
# (The real pointer is not a factor: --screenshot drops pointer moves, so
# no hover under the cursor.)
CHECKPOINT_APPS = %w[
  hello openfiledialog font_lab logos counter_reactive chat notepad notepad_with_exml
  borderless borderless_native splash terminal win_properties_demo inspector_demo
  icons_browser paint markdown formulas crystal3d rounded_window tableview text_input
  ios_demo multitouch_demo responsive_demo device_api audio tray wizard hello_exml
  crash_demo ios_settings ios_settings_exml egui_scroll fullscreen_demo android_modal
  back_forward_demo tv_demo inputs_oracle context_menu download_folder_open file_open
  scroll_anim style_tag_demo unlock_slider very_long_scroll empty pingpong gpu_scroll
  webview_compare swipe_tabs_compare html_positions box_shadow box_shadow_showcase
  box_shadow_wrapper partial_border css_showcase form_validation flex_demo
  transform_showcase music_gen music_widgets_manual spaces_arena resize_dbg glyph_dbg
  double_scroll_dbg
].freeze

def checkpoint_apps
  apps = ENV["APPS"]&.split(",")&.map(&:strip)&.reject(&:empty?) || CHECKPOINT_APPS
  unknown = apps - EXAMPLES
  raise "unknown example(s): #{unknown.sort.join(', ')}" unless unknown.empty?
  apps
end

# A demo binary must not be older than this (unix time): the HEAD commit,
# and — on a dirty tree — the newest of the modified/untracked source files
# (a binary built before an uncommitted edit is stale even though it is
# newer than the commit). oracle/ is never a build input (reference trees,
# twinshot configs) — editing a yml there must not rebuild the world.
def checkpoint_freshness_floor
  floor = Integer(`git log -1 --format=%ct`.strip)
  `git status --porcelain --untracked-files=all`.each_line do |line|
    path = line[3..].to_s.strip
    next if path.start_with?("oracle/")
    next unless path.match?(/\.(cr|ecss|exml|c|h|yml)\z/) && File.file?(path)

    floor = [floor, File.mtime(path).to_i].max
  end
  floor
rescue ArgumentError # no git here (a tarball): binaries are taken as they are
  0
end

# Rebuilds (build:dev flags) every app whose binary is missing or older than
# the freshness floor — all in one build_examples pass, so the compiler
# cache warms once.
def checkpoint_ensure_fresh(apps)
  floor = checkpoint_freshness_floor
  stale = apps.reject do |name|
    bin = "bin/#{BIN_DIR.fetch(name)}/#{name}"
    File.executable?(bin) && File.mtime(bin).to_i >= floor
  end
  return if stale.empty?

  puts "--- checkpoint: #{stale.size} of #{apps.size} binaries older than " \
       "#{Time.at(floor).strftime("%Y-%m-%d %H:%M")} — rebuilding: #{stale.join(' ')}"
  Rake::Task["build:native"].invoke
  opt = dev_build_flags
  build_examples(stale, opt, "dev#{opt.empty? ? "" : " #{opt.strip}"}")
end

# The capture: each app's first committed frame (the --screenshot readback,
# ~1 s in) into <tree>/<app>.png. PAUSE=1 freezes frame time and EGUI_SDF=0
# pins the shipped tessellated path, so no run depends on the shell env.
# An app that crashes or quits without a shot doesn't stop the sweep — all
# such apps are reported at the end and the task fails (a baseline with
# holes would fail every later compare structurally).
def checkpoint_capture(apps, tree)
  FileUtils.mkdir_p(tree)
  # A capture is the whole sweep: a shot left behind by an earlier, wider
  # run would otherwise ride along into the next checkpoint.
  wanted = apps.to_h { |name| [File.join(tree, "#{name}.png"), true] }
  (Dir[File.join(tree, "*.png")] - wanted.keys).each { |stale| FileUtils.rm_f(stale) }
  failed = apps.reject do |name|
    shot = File.join(tree, "#{name}.png")
    FileUtils.rm_f(shot)
    bin = "bin/#{BIN_DIR.fetch(name)}/#{name}"
    puts "--- checkpoint: #{name}"
    ok = system({ "PAUSE" => "1", "EGUI_SDF" => "0" }, bin, "--screenshot", shot)
    ok &&= File.exist?(shot)
    puts "checkpoint: #{name} FAILED — no screenshot (#{bin} --screenshot exited #{$?.exitstatus})" unless ok
    ok
  end
  raise "checkpoint: no screenshot from #{failed.size} app(s): #{failed.join(', ')}" unless failed.empty?
end

# Runs the twinshot CLI (the ruby that has the gem) on oracle/screenshots/
# twinshot.yml; false from the CLI fails the task with its exit code.
def checkpoint_twinshot(*args)
  ok = system(*twinshot_cli, *args.compact, "-c", CHECKPOINT_YML)
  ok || raise("twinshot #{args.compact.join(' ')} failed (exit #{$?.exitstatus})")
end

namespace "checkpoint" do
  # The current.generate leg of twinshot.yml — twinshot runs it (checkpoint
  # create, review) from the yml's folder, hence the `cd` in the yml.
  desc "Capture every demo app into #{CHECKPOINT_HOME}/current/ (fresh binaries, PAUSE=1, --screenshot)"
  task "capture" do
    apps = checkpoint_apps
    checkpoint_ensure_fresh(apps)
    checkpoint_capture(apps, File.join(CHECKPOINT_HOME, "current"))
  end

  desc "Freeze a new checkpoint NAME (default: timestamp) and make it the baseline"
  task "create", [:name] do |_, args|
    name = args[:name].to_s
    checkpoint_twinshot("checkpoint", "create", name.empty? ? nil : name)
  end

  desc "Capture and compare with the active checkpoint — fails listing the apps that drifted"
  task "verify" do
    link = File.join(CHECKPOINT_HOME, "checkpoints", "current")
    raise "no active checkpoint — rake checkpoint:create[name] first" unless File.symlink?(link)
    checkpoint_twinshot("review", "--no-open")
  end

  desc "Make checkpoint NAME the active baseline (re-points checkpoints/current)"
  task "use", [:name] do |_, args|
    raise "usage: rake checkpoint:use[name]" if args[:name].to_s.empty?
    checkpoint_twinshot("checkpoint", "use", args[:name])
  end

  desc "Delete checkpoint NAME (never the active one)"
  task "drop", [:name] do |_, args|
    raise "usage: rake checkpoint:drop[name]" if args[:name].to_s.empty?
    checkpoint_twinshot("checkpoint", "drop", args[:name])
  end

  desc "List the checkpoints (the active one marked *)"
  task "list" do
    checkpoint_twinshot("checkpoint", "list")
  end
end

desc "Screenshot checkpoints of the demo apps — capture + compare with the active checkpoint (checkpoint:verify)"
task "checkpoint" => "checkpoint:verify"

# --- Mobile run: examples with dedicated iOS/Android pipelines ---
#
# The mobile builds live outside the desktop toolchain: Android
# cross-compiles through the NDK and packs an APK (tmp/android/
# build_apk.sh), iOS goes through the patched iOS Crystal
# (tmp/crystal-ios) + the phase-3 native libs and runs in the
# simulator. Full stories: ANDROID_SUPPORT_PLAN.md, plans/IOS_SUPPORT_PLAN.md.
#
#   rake run:android:android_demo   # cross-compile → APK → install → launch
#   rake run:ios:ios_demo           # cross-compile → .app → install → launch

# iOS: one build script per example (each bundles its own Info.plist:
# bundle id, usage descriptions, scene manifest). A script cross-compiles
# when stale, links, installs into the booted "iPhone 17 Pro" simulator
# and launches.
IOS_RUN_SCRIPTS = {
  "hello"           => "tmp/ios/phase4/build.sh",
  "ios_demo"        => "tmp/ios/phase4/build_demo.sh",
  "text_input"      => "tmp/ios/phase4/build_text.sh",
  "multitouch_demo" => "tmp/ios/multitouch/build.sh",
  "responsive_demo" => "tmp/ios/responsive/build.sh",
  "camera"          => "tmp/ios/camera/build.sh",
  "device_api"      => "tmp/ios/device_api/build.sh",
  "fps"             => "tmp/ios/fps/build.sh",
  "openfiledialog"  => "tmp/ios/phase4/build_ofd.sh",
  "context_menu"    => "tmp/ios/phase4/build_contextmenu.sh",
}.freeze

# Android examples run through the shared APK pipeline; the ones that
# require "egui/driver/audio" additionally link the shard's Android
# object (lib/minaudio, `rake build:android` there — see its README).
ANDROID_RUN_EXAMPLES   = %w[android_demo multitouch_demo camera device_api audio voice_echo android_modal tv_demo inputs_oracle fps openfiledialog context_menu download_folder_open file_open].freeze
ANDROID_AUDIO_EXAMPLES = %w[device_api audio voice_echo].freeze
# Vendor objects every APK link needs: the sokol shim built for GLES3
# (on Android it owns ANativeActivity_onCreate itself — sokol_app's
# native_app_glue is vendored inside, a separate glue .o duplicates the
# symbol) and the nanosvg shim. From the Android port, see
# ANDROID_SUPPORT_PLAN.md «Сборочный конвейер».
ANDROID_SHIM_OBJS = %w[
  tmp/android/obj/sokol_shim_android.o
  tmp/android/obj/nanosvg_shim.o
].freeze
# The fixed APK identity (tmp/android/AndroidManifest.xml) — one package
# and launcher activity for every example APK.
ANDROID_APK_PACKAGE  = "com.egui_cr.hello"
ANDROID_APK_ACTIVITY = "com.eguicr.ime.EguiCrActivity"

def android_sdk_dir
  [ENV["ANDROID_SDK"], File.expand_path("~/android-sdk"),
   File.expand_path("~/Library/Android/sdk")]
    .compact.find { |d| Dir.exist?(d) } ||
    raise("Android SDK not found — set ANDROID_SDK (same lookup as tmp/android/build_apk.sh)")
end

namespace "run" do
  desc "List the examples with a dedicated iOS pipeline (rake run:ios:<name>)"
  task "ios" do
    puts "iOS examples: #{IOS_RUN_SCRIPTS.keys.sort.join(', ')}"
  end
  namespace "ios" do
    IOS_RUN_SCRIPTS.each do |name, script|
      desc "Build, install and launch examples/#{name}.cr in the iOS simulator"
      task name do
        raise "#{script} not found — see plans/IOS_SUPPORT_PLAN.md" unless File.exist?(script)
        sh "zsh #{script}"
      end
    end
  end

  desc "List the examples with a dedicated Android pipeline (rake run:android:<name>)"
  task "android" do
    puts "Android examples: #{ANDROID_RUN_EXAMPLES.sort.join(', ')}"
  end
  namespace "android" do
    ANDROID_RUN_EXAMPLES.each do |name|
      desc "Cross-compile, pack, install and launch examples/#{name}.cr on Android"
      task name do
        # Shims and the Java IME bridge live as staging copies under
        # tmp/android/ — the build_apk.sh pipeline consumes them as-is,
        # so a src/c_extensions/sokol_shim.c or cmd/assets java edit must land
        # there BEFORE the APK is packed (an edit today surfaced as
        # "cannot locate symbol egui_cr_…" at dlopen and a Java side
        # one release behind). The octo pipeline (src/egui/cmd/
        # android.cr) rebuilds through the same stale? contract.
        ndk = File.join(android_sdk_dir, "ndk", "25.2.9519653")
        cc = File.join(ndk, "toolchains", "llvm", "prebuilt",
                       DARWIN ? "darwin-x86_64" : "linux-x86_64", "bin", "clang")
        shims = {
          "tmp/android/obj/sokol_shim_android.o" =>
            ["src/c_extensions/sokol_shim.c", %w[vendor/sokol vendor/fontstash vendor]],
          "tmp/android/obj/nanosvg_shim.o" =>
            ["src/c_extensions/nanosvg_shim.c", %w[vendor/nanosvg]],
        }
        shims.each do |obj, (src, incs)|
          next if File.exist?(obj) && File.mtime(obj) > File.mtime(src)
          FileUtils.mkdir_p(File.dirname(obj))
          sh "#{cc} --target=aarch64-linux-android34 -O2 -fPIC " \
             "#{incs.map { |i| "-I#{i}" }.join(' ')} -c #{src} -o #{obj}"
        end
        java_src = "src/egui/cmd/assets/android/java"
        java_dst = "tmp/android/java"
        if File.exist?(java_src)
          Dir[File.join(java_src, "**", "*.java")].each do |s|
            d = s.sub(java_src, java_dst)
            next if File.exist?(d) && File.mtime(d) >= File.mtime(s)
            FileUtils.mkdir_p(File.dirname(d))
            FileUtils.cp(s, d)
          end
        end
        missing = ANDROID_SHIM_OBJS.reject { |o| File.exist?(o) }
        raise "missing shim objects: #{missing.join(', ')} — see ANDROID_SUPPORT_PLAN.md" unless missing.empty?
        extras = ANDROID_SHIM_OBJS.dup
        if ANDROID_AUDIO_EXAMPLES.include?(name)
          ma = "lib/minaudio/ext/miniaudio_android.o"
          sh "cd lib/minaudio && rake build:android" unless File.exist?(ma)
          extras << ma
        end
        # -Dwithout_openssl: src/egui.cr requires ./egui/http (since the
        # RemoteImage landing), which drags the stdlib OpenSSL bindings
        # into every app object — the APK link has no libssl, and dlopen
        # would fail on the first BIO_* symbol. None of the mobile demos
        # use TLS; the flag degrades HTTP honestly instead.
        sh "crystal build --cross-compile --target=aarch64-linux-android " \
           "-Duse_pcre2 -Dwithout_openssl -o tmp/android/obj/#{name}.o examples/#{name}.cr"
        sh "tmp/android/build_apk.sh tmp/android/obj/#{name}.o #{extras.join(' ')}"
        adb = File.join(android_sdk_dir, "platform-tools", "adb")
        adb = "adb" unless File.exist?(adb)
        sh "#{adb} install -r tmp/android/app.apk"
        sh "#{adb} shell am start -n #{ANDROID_APK_PACKAGE}/#{ANDROID_APK_ACTIVITY}"
      end
    end
  end
end

desc "Vendor rlottie (Samsung, MIT — animated vector/Lottie player) for LOTTIE=1 builds"
task "download:rlottie" do
  src = "/tmp/rlottie-src"
  FileUtils.rm_rf(src)
  system("git", "clone", "--no-checkout", "https://github.com/Samsung/rlottie.git", src) or abort "clone failed"
  # Pinned master commit — see vendor/VENDORED.md.
  system("git", "-C", src, "checkout", "--detach",
    "ea06d2f29ba01b8d06c00a838d107f5e484ae59b") or abort "checkout failed"
  dest = "vendor/rlottie"
  FileUtils.rm_rf(dest)
  FileUtils.mkdir_p(dest)
  # What the CMake build reaches: example/ is referenced by the root
  # CMakeLists (add_subdirectory), test/wasm are not. .git stays behind.
  %w[CMakeLists.txt cmake inc src example rlottie.pc.in rlottie.expmap
     LICENSE README.md]
    .each { |e| p = File.join(src, e); FileUtils.cp_r(p, dest) if File.exist?(p) }
  puts "vendor/rlottie: populated @ ea06d2f (MIT)"
end

# The video example's FFmpeg dev SDK on Windows: pinned BtbN win64 shared
# autobuild — FFmpeg 7.1.5, i.e. libavformat 61 / libavcodec 61 /
# libavutil 59, the exact ABI examples/video/ffmpeg.cr probes its struct
# offsets against (8.x/9.x shift them). Unpacked as an SDK root
# (include/, lib/ import libs, bin/ runtime DLLs) that ffmpeg_include_flag
# accepts; the DLLs the example pulls in land in bin/apps/ next to it.
FFMPEG_SDK_URL = "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases" \
                 "/download/autobuild-2026-06-30-13-34/" \
                 "ffmpeg-n7.1.5-1-g7d0e842004-win64-gpl-shared-7.1.zip"

desc "Vendor FFmpeg 7.1 dev SDK (win64 shared) into vendor/ffmpeg — video example, Windows"
task "download:ffmpeg" do
  raise "the vendored SDK is a win64 build — POSIX boxes use their package manager" unless WINDOWS
  zip = "tmp/ffmpeg-sdk.zip"
  FileUtils.mkdir_p("tmp")
  system("curl", "-L", "-o", zip, FFMPEG_SDK_URL) or abort "download failed"
  stage = "tmp/ffmpeg-sdk"
  FileUtils.rm_rf(stage)
  # Expand-Archive: the bundled PowerShell zip extractor, no unzip dep
  system("powershell", "-NoProfile", "-Command",
    "Expand-Archive -Path '#{zip}' -DestinationPath '#{stage}' -Force") or abort "unzip failed"
  inner = Dir[File.join(stage, "*")].find { |p| File.directory?(p) }
  raise "unexpected zip layout" unless inner
  FileUtils.rm_rf(VENDORED_FFMPEG_SDK)
  FileUtils.mkdir_p(File.dirname(VENDORED_FFMPEG_SDK))
  FileUtils.mv(inner, VENDORED_FFMPEG_SDK)
  FileUtils.rm_rf(stage)
  # runtime DLLs next to the built video.exe. postproc: avfilter (the
  # buffersrc/scale graph) imports it in the gpl build — without it the
  # loader fails with 0xC0000135 before main.
  dlls = Dir[File.join(VENDORED_FFMPEG_SDK, "bin", "*.dll")].select do |d|
    File.basename(d) =~ /\A(avcodec|avformat|avutil|avfilter|swscale|swresample|postproc)-/
  end
  FileUtils.mkdir_p("bin/apps")
  FileUtils.cp_r(dlls, "bin/apps")
  puts "vendor/ffmpeg: FFmpeg 7.1.5 win64 shared SDK (license: vendor/ffmpeg/LICENSE.txt)"
end

desc "Run the spec suite (headless — no GPU needed; EGUI_EMBEDDED=1" \
  " keeps the window driver out of spec binaries — live specs require" \
  " single-file examples whose top-level Egui.run would otherwise open" \
  " a window)"
task spec: ["build:native"] do
  sh "EGUI_EMBEDDED=1 crystal spec"
end

desc "Sparse-clone web-platform-tests into wpt/ (css/CSS2 reftests," \
  " ~84MB on disk; no-op when already cloned)"
task "wpt:clone" do
  if File.directory?("wpt/css/CSS2")
    puts "wpt: clone already present (wpt/css/CSS2)"
  else
    sh "git clone --depth 1 --filter=blob:none --sparse " \
      "https://github.com/web-platform-tests/wpt.git wpt"
    sh "git -C wpt sparse-checkout set css/CSS2"
  end
end

# Shared build+run plumbing of the wpt:* tasks.
WPT_FAILS = "tmp/wpt_fails.txt"

# The runner is a batch CPU benchmark: a debug binary costs ~7× on the
# per-pixel raster (measured: 18.3 s → 2.7 s for 15 abspos tests). The
# stamp proves the binary came from THIS release recipe — a manual
# `crystal build` without --release is newer than the source by mtime,
# yet rake would otherwise keep it forever.
WPT_BUILD_STAMP = "bin/.wpt_runner_release"

def wpt_compile
  sh "crystal build --release tools/wpt_runner.cr -o bin/wpt_runner"
  File.write(WPT_BUILD_STAMP, Time.now.utc.to_s)
end

task "wpt:build" do
  # The runner links the whole engine — any src/egui/**/*.cr (or
  # shard.lock) newer than the stamp means a stale binary, same as an
  # edited tools/wpt_runner.cr (a src/-only edit used to slip through).
  newest_src = Dir["src/**/*.cr"].push("shard.lock")
    .map { |f| File.mtime(f) }.max || Time.unix(0)
  if !File.exist?("bin/wpt_runner") || !File.exist?(WPT_BUILD_STAMP) ||
     File.mtime("tools/wpt_runner.cr") > File.mtime(WPT_BUILD_STAMP) ||
     newest_src > File.mtime(WPT_BUILD_STAMP)
    wpt_compile
  end
end

desc "Rebuild bin/wpt_runner unconditionally (release, refreshes the stamp)"
task "wpt:forcebuild" do
  wpt_compile
end

# The runner reports its own verdict (summary line, exit code): red
# runs and Ctrl+C (exit 130) must not be buried under rake's abort
# backtrace. The INT trap keeps rake itself alive — the runner
# catches the same signal, prints the partial summary and exits on
# its own.
def wpt_run(args)
  cmd = ["bin/wpt_runner"].concat(args).join(" ")
  puts cmd
  trap("INT") { }
  system(cmd)
  code = $?.exitstatus
  exit code if code && code != 0
end

desc "Run WPT reftests through the native HTML renderer — one line" \
  " per test, green or red (exit 1 on any red). Every test is" \
  " capped at 10s: a still-rendering test is killed → TIMEOUT" \
  " (red). The red list (fails+crashes+timeouts) is saved to" \
  " #{WPT_FAILS} for wpt:lastfails," \
  " test/ref PNGs of every fail to tmp/wpt_shots — debugging a" \
  " red never re-runs the suite. Runner args via WPT_ARGS:" \
  " WPT_ARGS='--filter bidi --limit 20'" \
  " rake wpt:verify (also --shots tmp/wpt, --fuzzy 0.5). Slicing" \
  " for parallel workers: rake 'wpt:verify[100]' runs tests" \
  " 100..199 (limit 100), the second arg widens the window —" \
  " rake 'wpt:verify[0,300]' covers 0..299 in one run … Ctrl+C" \
  " prints the partial percent summary and exits 130 (saving no" \
  " red list). Release build: the suite is thousands of CPU" \
  " rasters, debug is ~10x slower"
task "wpt:verify", [:slice, :limit] => ["wpt:clone", "wpt:build"] do |_, args|
  argv = (ENV["WPT_ARGS"] || "").split
  unless argv.include?("--save-fails")
    argv.concat(["--save-fails", WPT_FAILS])
  end
  if slice = args[:slice]
    argv.concat(["--offset", slice, "--limit", args[:limit] || "100"])
  end
  wpt_run(argv)
end

desc "Re-run the tests that were red in the last wpt:verify" \
  " (#{WPT_FAILS}), in the saved order — after engine fixes the" \
  " greens stay green, the rest is the work list. Sharding for" \
  " PARALLEL workers via WPT_ARGS (slices never overlap):" \
  " WPT_ARGS='--offset 0   --limit 100' rake wpt:lastfails" \
  " WPT_ARGS='--offset 100 --limit 100' rake wpt:lastfails …" \
  " Full re-run: WPT_ARGS='--offset 0' rake wpt:lastfails"
task "wpt:lastfails" => ["wpt:build"] do
  unless File.exist?(WPT_FAILS)
    abort "wpt: no #{WPT_FAILS} — run rake wpt:verify first"
  end
  reds = File.readlines(WPT_FAILS).map(&:strip)
    .reject { |l| l.empty? || l.start_with?("#") }
  puts "wpt: #{reds.size} red test(s) from #{WPT_FAILS}"
  args = (ENV["WPT_ARGS"] || "").split
  wpt_run(["--from-file", WPT_FAILS].concat(args))
end

# Shared body of the parallel wpt tasks: N worker processes, one
# interleaved stdout stream, per-worker red lists concatenated into
# WPT_FAILS in worker order.
def wpt_par_run(n)
  n = n.to_i
  abort "wpt: worker count must be >= 1" if n < 1
  argv = (ENV["WPT_ARGS"] || "").split
  # Per-worker red lists: the runner refuses to save an interrupted
  # run, so a missing part means that worker never finished cleanly —
  # the master list is then left untouched.
  parts = (0...n).map { |i| "#{WPT_FAILS}.#{i}.part" }
  puts "wpt: #{n} parallel worker(s), stdout interleaved"
  trap("INT") { }
  # --workers N --worker I: without --workers the runner never slices
  # (@workers stays 0) and every process would run the whole list.
  pids = (0...n).map do |i|
    Process.spawn("bin/wpt_runner", *argv, "--workers", n.to_s,
      "--worker", i.to_s, "--save-fails", parts[i])
  end
  statuses = pids.map { |pid| Process.waitpid2(pid)[1] }
  reds = parts.flat_map do |p|
    File.file?(p) ? File.readlines(p).map(&:strip).reject(&:empty?) : []
  end
  unless reds.empty?
    File.write(WPT_FAILS, reds.join("\n") + "\n")
    puts "wpt: red list: #{reds.size} test(s) → #{WPT_FAILS}"
  end
  parts.each { |p| FileUtils.rm_f(p) }
  code = 130 if statuses.any? { |s| s.exitstatus == 130 }
  code ||= statuses.all?(&:success?) ? 0 : 1
  exit code
end

desc "Run WPT reftests on N parallel worker processes (default: all" \
  " CPUs) — one interleaved stdout stream, per-worker summary lines," \
  " red lists concatenate into #{WPT_FAILS} in worker order." \
  " rake wpt:par            # all CPUs" \
  " rake wpt:par[10]        # 10 workers" \
  " WPT_ARGS='--filter bidi' rake wpt:par[8] … Ctrl+C reaches the" \
  " workers (partial summaries, no red list saved)"
task "wpt:par", [:workers] => ["wpt:clone", "wpt:build"] do |_, args|
  require "etc"
  wpt_par_run(args[:workers] || ENV["WPT_WORKERS"] || Etc.nprocessors)
end

desc "Run WPT reftests on 10 parallel worker processes — workers" \
  " report JSON (tmp/wpt_report.N.json), rake sums the reports and" \
  " prints the aggregate statistics; red list (fails+crashes) is" \
  " rebuilt into #{WPT_FAILS} in worker order, exit 1 on any red." \
  " WPT_ARGS='--filter bidi' rake wpt:verify_async …"
task "wpt:verify_async" => ["wpt:clone", "wpt:build"] do
  require "json"
  n = 10
  reports = (0...n).map { |i| "tmp/wpt_report.#{i}.json" }
  argv = (ENV["WPT_ARGS"] || "").split
  puts "wpt:verify_async: #{n} worker(s), JSON reports → rake summary"
  trap("INT") { }
  # --workers N --worker I: without --workers the runner never slices
  # (@workers stays 0) and every process would run the whole list.
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  pids = (0...n).map do |i|
    Process.spawn("bin/wpt_runner", *argv, "--workers", n.to_s,
      "--worker", i.to_s, "--json", reports[i])
  end
  statuses = pids.map { |pid| Process.waitpid2(pid)[1] }
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

  # Ruby-side runner: sum the per-worker JSON reports into one
  # verdict. A missing report means that worker died before writing
  # one (segfault, OOM) — counted as crashed work, exit stays red.
  total = ran = passes = fails = crashes = 0
  skipped = nil
  interrupted = false
  reds = []
  reports.each_with_index do |path, i|
    unless File.file?(path)
      puts "wpt:verify_async: worker ##{i} left no report (process died?)"
      crashes += 1
      next
    end
    r = JSON.parse(File.read(path))
    total += r["total"]
    ran += r["ran"]
    passes += r["passes"].size
    fails += r["fails"].size
    crashes += r["crashes"].size
    interrupted |= r["interrupted"]
    skipped ||= r["skipped"]
    (r["fails"] + r["crashes"]).each { |e| reds << e["name"] }
  end
  pct = ->(part, whole) { whole > 0 ? (100.0 * part / whole).round(1) : 0.0 }
  puts "wpt:verify_async: #{n} worker(s) in #{elapsed.round(1)}s — " \
    "#{total} test(s), #{skipped} skipped (wpt-ignore)"
  puts "  pass:   #{passes} (#{pct.call(passes, total)}%)"
  puts "  fail:   #{fails} (#{pct.call(fails, total)}%)"
  puts "  crash:  #{crashes} (#{pct.call(crashes, total)}%)"
  puts "  not run: #{total - ran}" if total > ran
  unless reds.empty?
    File.write(WPT_FAILS, reds.join("\n") + "\n")
    puts "wpt:verify_async red list: #{reds.size} test(s) → #{WPT_FAILS}"
  end
  code = 130 if interrupted || statuses.any? { |s| s.exitstatus == 130 }
  code ||= statuses.all?(&:success?) && crashes.zero? && fails.zero? ? 0 : 1
  exit code
end

desc "Refresh icons/bootstrap from upstream (SVG set + MIT license)"
task "download:bootstrap" do
  src = "/tmp/bootstrap-src"
  FileUtils.rm_rf(src)
  system("git", "clone", "--depth", "1", "--filter=blob:none", "--sparse",
    "https://github.com/twbs/icons.git", src) or abort "clone failed"
  system("git", "-C", src, "sparse-checkout", "set", "icons") or abort "sparse checkout failed"
  dest = "icons/bootstrap"
  FileUtils.mkdir_p(dest)
  # Full re-sync: upstream renames/removals must not leave stale SVGs.
  FileUtils.rm(Dir.glob("#{dest}/*.svg"))
  FileUtils.cp(Dir.glob("#{src}/icons/*.svg"), dest)
  FileUtils.cp(File.join(src, "LICENSE"), File.join(dest, "LICENSE"))
  puts "icons/bootstrap: #{Dir.glob("#{dest}/*.svg").size} SVGs refreshed"
end

desc "Refresh icons/lucide from upstream (SVG set + ISC license)"
task "download:lucide" do
  src = "/tmp/lucide-src"
  FileUtils.rm_rf(src)
  system("git", "clone", "--depth", "1", "--filter=blob:none", "--sparse",
    "https://github.com/lucide-icons/lucide.git", src) or abort "clone failed"
  system("git", "-C", src, "sparse-checkout", "set", "icons") or abort "sparse checkout failed"
  dest = "icons/lucide"
  FileUtils.mkdir_p(dest)
  # Full re-sync: upstream renames/removals must not leave stale SVGs.
  FileUtils.rm(Dir.glob("#{dest}/*.svg"))
  FileUtils.cp(Dir.glob("#{src}/icons/*.svg"), dest) # .json sidecars stay behind
  FileUtils.cp(File.join(src, "LICENSE"), File.join(dest, "LICENSE"))
  puts "icons/lucide: #{Dir.glob("#{dest}/*.svg").size} SVGs refreshed"
end

task default: ["build:examples"]
