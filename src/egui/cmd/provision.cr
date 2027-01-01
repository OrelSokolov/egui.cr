# AppLibs — the hardcoded static-lib stack every octo target provisions
# on demand (the "app libs"): OpenSSL (libssl/libcrypto — TLS apps like
# quick-sync's FTPS), SQLite (active_record), libyaml (the stdlib YAML
# emitter) and the evp_shim deprecated-alias restore. The Android
# builder grew this first (AndroidBuilder#provision_statics); the same
# recipes now serve iOS (simulator + device) and the host build, so a
# fresh project needs NO rake recipes of its own — `octo build` fetches
# and cross-builds the stack under the framework, then links it.
#
#   ONE download cache      tmp/app-libs/dl/<tree>       (tarballs, shared)
#   per-target build trees  tmp/app-libs/<id>/src/<tree> (configured copies)
#   per-target artifacts    <target libs_dir>            (.o/.a, gitignored)
#
# Recipes are idempotent — an existing artifact skips its whole block
# (first provision of a target ~2 min, later builds free). The set is
# hardcoded per the octo contract (versions pinned below, no checksums
# yet — a declarative list is a later step). The Android target keeps
# its historical artifact dir (etc/arm64-v8a/android-libs) so caches on
# live machines stay valid; iOS lands in
# etc/aarch64-apple-ios{-device}/app-libs, the host in
# etc/host-libs/<os-arch>.
#
# Cross-build trees are fresh COPIES of the dl tree with *.o/*.a
# removed: make treats a copied object with a live mtime as up-to-date
# and would skip recompiling it into the target archive (android-ELF
# into a mach-o .a — the quick-sync rake ios:libs lesson). OpenSSL for
# Apple targets builds with no-asm: its generated arm asm is
# ELF-syntax (.type sym,%function), which the Apple assembler rejects;
# plain C is fine for debug-grade builds.

require "file_utils"
require "./shell"

module Egui
  module Cmd
    module AppLibs
      SQLITE_URL  = "https://sqlite.org/2026/sqlite-amalgamation-3540100.zip"
      OPENSSL_URL = "https://github.com/openssl/openssl/releases/download/openssl-3.3.2/openssl-3.3.2.tar.gz"
      YAML_URL    = "https://github.com/yaml/libyaml/releases/download/0.2.5/yaml-0.2.5.tar.gz"
      # The Android static runtimes (-lgc -lpcre2-8 -levent): the
      # historical etc/arm64-v8a caches came from these sources (the
      # tmp/android/build_deps_mac.sh recipe). Provisioned for the
      # android target only (fresh checkouts — CI).
      GC_URL        = "https://github.com/bdwgc/bdwgc/releases/download/v8.2.2/gc-8.2.2.tar.gz"
      ATOMIC_OPS_URL = "https://github.com/bdwgc/libatomic_ops/releases/download/v7.6.14/libatomic_ops-7.6.14.tar.gz"
      PCRE2_URL     = "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.42/pcre2-10.42.tar.gz"
      LIBEVENT_SHA  = "8f47d8de281b877450474734594fdc0a60ee35d1"
      LIBEVENT_URL  = "https://github.com/libevent/libevent/archive/#{LIBEVENT_SHA}.tar.gz"

      # One target's build parameters: where artifacts and build trees
      # live, which compiler/archiver to drive and with which flags,
      # the openssl Configure target (+ extra flags, + env for perl/
      # make), and the autotools --host for libyaml (nil = native).
      class TargetSpec
        getter id : String
        getter libs_dir : String
        getter src_dir : String
        getter cc : String
        getter ar : String
        getter cflags : Array(String)
        getter ossl_configure : Array(String)
        getter ossl_flags : Array(String)
        getter ossl_env : Hash(String, String)?
        getter yaml_host : String?
        # The NDK cross-target extras (gc/pcre2/libevent — the -lgc
        # -lpcre2-8 -levent runtimes the .so link pulls): android only,
        # nil elsewhere (the iOS/host stacks don't link them).
        getter ndk_dir : String?
        getter api : String?
        getter abi : String?

        def initialize(@id : String, @libs_dir : String, @src_dir : String,
                       @cc : String, @ar : String,
                       @cflags : Array(String),
                       @ossl_configure : Array(String),
                       @ossl_flags : Array(String) = [] of String,
                       @ossl_env : Hash(String, String)? = nil,
                       @yaml_host : String? = nil,
                       @ndk_dir : String? = nil, @api : String? = nil,
                       @abi : String? = nil)
        end
      end

      # The Android target: NDK-clang, artifacts in the historical
      # etc/arm64-v8a/android-libs (pre-existing caches stay valid).
      def self.android_spec(framework_dir : String, cc : String, ar : String,
                             ndk_dir : String, api : Int32,
                             triple : String) : TargetSpec
        TargetSpec.new(
          "android",
          File.join(framework_dir, "etc", "arm64-v8a", "android-libs"),
          File.join(framework_dir, "tmp", "app-libs", "android", "src"),
          cc, ar,
          ["--target=#{triple}#{api}"],
          ["android-arm64"],
          ["-D__ANDROID_API__=#{api}"],
          {"ANDROID_NDK_ROOT" => ndk_dir,
           "PATH" => "#{File.dirname(cc)}:#{ENV["PATH"]? || ""}"},
          triple, ndk_dir, api.to_s, "arm64-v8a"
        )
      end

      # The iOS target: cc with -target/-isysroot (the SDK the caller
      # already resolved), simulator or device flavor.
      def self.ios_spec(framework_dir : String, sdk : String,
                        device : Bool) : TargetSpec
        triple = device ? "arm64-apple-ios17.0" : "arm64-apple-ios17.0-simulator"
        TargetSpec.new(
          device ? "ios-device" : "ios-sim",
          File.join(framework_dir, "etc",
                    device ? "aarch64-apple-ios-device" : "aarch64-apple-ios",
                    "app-libs"),
          File.join(framework_dir, "tmp", "app-libs",
                    device ? "ios-device" : "ios-sim", "src"),
          "cc", "ar",
          ["-target", triple, "-isysroot", sdk],
          device ? ["ios64-xcrun"] : ["iossimulator-arm64-xcrun"],
          ["no-asm"],
          nil,
          "aarch64-apple-ios"
        )
      end

      # The host target: native cc, no cross flags. Windows is not
      # provisioned yet — the caller (HostBuilder) raises the vcpkg
      # hint before reaching here, but guard anyway.
      def self.host_spec(framework_dir : String) : TargetSpec
        {% if flag?(:windows) %}
          raise "AppLibs: the Windows host stack is not supported yet (vcpkg via host_libs in the meantime)"
        {% end %}
        os = Cmd.capture("uname", "-s").strip
        arch = Cmd.capture("uname", "-m").strip
        ossl = case {os, arch}
               when {"Darwin", "arm64"}   then "darwin64-arm64"
               when {"Darwin", "x86_64"}  then "darwin64-x86_64"
               when {"Linux", "x86_64"}   then "linux-x86_64"
               when {"Linux", "aarch64"}  then "linux-aarch64"
               else raise "AppLibs: unsupported host #{os}/#{arch}"
               end
        id = "#{os.downcase}-#{arch}"
        TargetSpec.new(
          "host-#{id}",
          File.join(framework_dir, "etc", "host-libs", id),
          File.join(framework_dir, "tmp", "app-libs", "host-#{id}", "src"),
          "cc", "ar",
          [] of String,
          [ossl]
        )
      end

      # Provision the stack for one target; returns the link inputs
      # in DEPENDENT-BEFORE-DEPENDENCIES order (the linker pulls
      # archive members left-to-right): evp_shim, libssl, libcrypto,
      # libsqlite3, libyaml. `only` restricts the recipes (the host
      # build asks for openssl+evp_shim alone — its sqlite/yaml come
      # from the system, the crystal toolchain's own deps).
      def self.provision(framework_dir : String, target : TargetSpec,
                         only : Array(String)? = nil) : Array(String)
        want = ->(name : String) { only.nil? || only.includes?(name) }
        dl = File.join(framework_dir, "tmp", "app-libs", "dl")
        Dir.mkdir_p(dl)
        Dir.mkdir_p(target.libs_dir)
        Dir.mkdir_p(target.src_dir)

        # SQLite (amalgamation): one translation + ar
        sqlite_a = File.join(target.libs_dir, "libsqlite3.a")
        if want.call("sqlite") && !File.file?(sqlite_a)
          amalg = ensure_sqlite(dl)
          sqlite_o = File.join(target.libs_dir, "sqlite3_#{target.id}.o")
          Cmd.run_args(target.cc, target.cflags + ["-O2", "-fPIC", "-c", amalg, "-o", sqlite_o])
          Cmd.run(target.ar, "rcs", sqlite_a, sqlite_o)
        end

        # OpenSSL: Configure + build_libs + install_sw into the target
        # prefix. The tree is a fresh copy of the dl checkout (see the
        # module header) — a failed build leaves no half-configured
        # state the next run would trust.
        ossl_prefix = File.join(target.libs_dir, "openssl")
        if want.call("openssl") &&
           !File.file?(File.join(ossl_prefix, "lib", "libcrypto.a"))
          tree = fresh_copy(dl, target, "openssl-3.3.2", "openssl.tar.gz", OPENSSL_URL)
          Cmd.run_args("perl", ["Configure"] + target.ossl_configure +
                        ["no-shared", "no-tests", "no-apps"] + target.ossl_flags +
                        ["--prefix=#{File.expand_path(ossl_prefix)}"],
                       cwd: tree, env: target.ossl_env)
          Cmd.run_args("make", ["-j8", "build_libs"], cwd: tree, env: target.ossl_env)
          Cmd.run_args("make", ["install_sw"], cwd: tree, env: target.ossl_env)
        end

        # libyaml: autotools against the target, only src/*.o (tests
        # cannot cross-link), archived manually
        yaml_a = File.join(target.libs_dir, "libyaml.a")
        if want.call("yaml") && !File.file?(yaml_a)
          tree = fresh_copy(dl, target, "yaml-0.2.5", "libyaml.tar.gz", YAML_URL)
          conf = ["--disable-shared", "--enable-static",
                  "CC=#{target.cc}",
                  "CFLAGS=#{(target.cflags + ["-O2", "-fPIC"]).join(' ')}"]
          conf = ["--host=#{target.yaml_host}"] + conf if target.yaml_host
          Cmd.run_args("./configure", conf, cwd: tree)
          objs = %w[api.o dumper.o emitter.o loader.o parser.o
                    reader.o scanner.o writer.o]
          src = File.join(tree, "src")
          Cmd.run_args("make", objs, cwd: src)
          Cmd.run_args(target.ar, ["rcs", File.expand_path(yaml_a)] + objs, cwd: src)
        end

        # evp_shim: the deprecated-alias restore
        # (src/c_extensions/evp_shim.c) — EVP_MD_size /
        # SSL_get_peer_certificate back on top of the new names,
        # weak-imported so macro_run subcompiles link without
        # -lcrypto. Rebuilt when the source changes.
        shim_o = File.join(target.libs_dir, "evp_shim_#{target.id}.o")
        shim_c = File.join(framework_dir, "src", "c_extensions", "evp_shim.c")
        if want.call("evp_shim") &&
           (!File.file?(shim_o) ||
            File.info(shim_c).modification_time > File.info(shim_o).modification_time)
          Cmd.run_args(target.cc, target.cflags + ["-O2", "-fPIC",
                       "-I#{File.join(ossl_prefix, "include")}",
                       "-c", shim_c, "-o", shim_o])
        end

        # gc: bdwgc 8.2.2 + the BUNDLED libatomic_ops (a ../ sibling
        # symlink, exactly the tmp/android/build_deps_mac.sh shape) —
        # autotools against the target.
        gc_a = File.join(target.libs_dir, "libgc.a")
        if want.call("gc") && target.ndk_dir && !File.file?(gc_a)
          ensure_tree(dl, "libatomic_ops-7.6.14",
            "libatomic_ops-7.6.14.tar.gz", ATOMIC_OPS_URL)
          ao_tree = ensure_tree(dl, "libatomic_ops-7.6.14",
            "libatomic_ops-7.6.14.tar.gz", ATOMIC_OPS_URL)
          tree = fresh_copy(dl, target, "gc-8.2.2", "gc-8.2.2.tar.gz", GC_URL)
          link = File.join(tree, "libatomic_ops")
          File.delete(link) if File.symlink?(link) || File.file?(link)
          # ABSOLUTE: the bundled-ops tree lives in the dl cache, the
          # build tree in the per-target src dir — different parents.
          File.symlink(File.expand_path(ao_tree), link)
          conf = ["--disable-shared", "--enable-static", "--disable-docs",
                  "--disable-gcj-support", "ac_cv_func_memcpy=yes",
                  "CC=#{target.cc}",
                  "CFLAGS=#{(target.cflags + ["-O2", "-fPIC"]).join(' ')}"]
          conf = ["--host=#{target.yaml_host}"] + conf if target.yaml_host
          Cmd.run_args("./configure", conf, cwd: tree)
          Cmd.run_args("make", ["-j8"], cwd: tree)
          # .libs is a HIDDEN dir — Crystal's ** glob does not descend
          # into it, so the libtool artifact is probed explicitly
          built = (Dir[File.join(tree, ".libs", "libgc.a")] +
                   Dir[File.join(tree, "**", "libgc.a")]).sort
          raise "gc build produced no libgc.a" if built.empty?
          FileUtils.cp(built.last, gc_a)
        end

        # pcre2 10.42: 8-bit + unicode + jit (the -Duse_pcre2 contract).
        pcre2_a = File.join(target.libs_dir, "libpcre2-8.a")
        if want.call("pcre2") && target.ndk_dir && !File.file?(pcre2_a)
          tree = fresh_copy(dl, target, "pcre2-10.42", "pcre2-10.42.tar.gz", PCRE2_URL)
          conf = ["--disable-shared", "--enable-static", "--enable-jit",
                  "--enable-unicode", "--disable-pcre2-16", "--disable-pcre2-32",
                  "CC=#{target.cc}",
                  "CFLAGS=#{(target.cflags + ["-O2", "-fPIC"]).join(' ')}"]
          conf = ["--host=#{target.yaml_host}"] + conf if target.yaml_host
          Cmd.run_args("./configure", conf, cwd: tree)
          Cmd.run_args("make", ["-j8"], cwd: tree)
          built = (Dir[File.join(tree, ".libs", "libpcre2-8.a")] +
                   Dir[File.join(tree, "**", "libpcre2-8.a")]).sort
          raise "pcre2 build produced no libpcre2-8.a" if built.empty?
          FileUtils.cp(built.last, pcre2_a)
        end

        # libevent @ 8f47d8de (that commit fixes its Android build):
        # cmake through the NDK toolchain file, static, everything
        # optional disabled.
        event_a = File.join(target.libs_dir, "libevent.a")
        if want.call("event") && target.ndk_dir && !File.file?(event_a)
          ndk = target.ndk_dir
          api = target.api
          abi = target.abi
          raise "event recipe: not an NDK target" unless ndk && api && abi
          cmake = Cmd.which("cmake") ||
                  raise "event recipe: no cmake on PATH (brew install cmake / apt-get install cmake)"
          tree = fresh_copy(dl, target, "libevent-#{LIBEVENT_SHA}",
            "#{LIBEVENT_SHA}.tar.gz", LIBEVENT_URL)
          bdir = File.join(target.src_dir, "b-libevent-#{target.id}")
          FileUtils.rm_rf(bdir)
          Dir.mkdir_p(bdir)
          Cmd.run_args(cmake, [tree, "-G", "Unix Makefiles",
            "-DCMAKE_TOOLCHAIN_FILE=#{File.join(ndk, "build", "cmake", "android.toolchain.cmake")}",
            "-DANDROID_ABI=#{abi}", "-DANDROID_PLATFORM=android-#{api}",
            "-DCMAKE_BUILD_TYPE=Release",
            # the pinned libevent predates cmake 4: the runner's cmake
            # removed the <3.5 compatibility (its own suggested opt-in)
            "-DCMAKE_POLICY_VERSION_MINIMUM=3.5",
            "-DCMAKE_INSTALL_PREFIX=#{File.expand_path(File.join(target.src_dir, "libevent-install"))}",
            "-DBUILD_SHARED_LIBS=OFF", "-DEVENT__LIBRARY_TYPE=STATIC",
            "-DEVENT__DISABLE_OPENSSL=ON", "-DEVENT__DISABLE_MBEDTLS=ON",
            "-DEVENT__DISABLE_TESTS=ON", "-DEVENT__DISABLE_SAMPLES=ON",
            "-DEVENT__DISABLE_REGRESS=ON", "-DEVENT__DISABLE_BENCHMARK=ON"],
            cwd: bdir)
          Cmd.run_args("make", ["-j8", "install"], cwd: bdir)
          built = Dir[File.join(target.src_dir, "libevent-install",
                                "**", "libevent.a")].sort
          raise "libevent build produced no libevent.a" if built.empty?
          FileUtils.cp(built.last, event_a)
        end

        # fixed link order, whatever subset was requested
        result = [] of String
        result << shim_o if want.call("evp_shim")
        if want.call("openssl")
          result << File.join(ossl_prefix, "lib", "libssl.a")
          result << File.join(ossl_prefix, "lib", "libcrypto.a")
        end
        result << sqlite_a if want.call("sqlite")
        result << yaml_a if want.call("yaml")
        result
      end

      # ── sources ─────────────────────────────────────────────────

      private def self.ensure_sqlite(dl : String) : String
        amalg = Dir[File.join(dl, "sqlite-amalgamation-*", "sqlite3.c")].sort.last?
        unless amalg
          Cmd.run("sh", "-c",
            "cd #{dl} && curl -sL -o sqlite.zip #{SQLITE_URL} && unzip -q sqlite.zip")
          amalg = Dir[File.join(dl, "sqlite-amalgamation-*", "sqlite3.c")].sort.last?
        end
        raise "sqlite amalgamation download failed" unless amalg
        amalg
      end

      # A downloaded-and-extracted source tree in the shared dl cache
      # (extraction is once; targets build in copies).
      private def self.ensure_tree(dl : String, tree_name : String,
                                   archive : String, url : String) : String
        tree = File.join(dl, tree_name)
        unless File.directory?(tree)
          Cmd.run("sh", "-c",
            "cd #{dl} && curl -sL -o #{archive} #{url} && tar xzf #{archive}")
        end
        raise "#{tree_name} download failed" unless File.directory?(tree)
        tree
      end

      # A FRESH copy of the dl tree for one target: the copy is
      # re-created (not reused) so a failed configure/make leaves
      # nothing make would consider up-to-date, and every *.o/*.a from
      # the dl tree (another target's objects, live mtimes) is removed.
      private def self.fresh_copy(dl : String, target : TargetSpec,
                                  tree_name : String, archive : String,
                                  url : String) : String
        src = ensure_tree(dl, tree_name, archive, url)
        dst = File.join(target.src_dir, tree_name)
        FileUtils.rm_rf(dst)
        FileUtils.cp_r(src, dst)
        FileUtils.rm_f(Cmd.glob(File.join(dst, "**", "*.o")))
        FileUtils.rm_f(Cmd.glob(File.join(dst, "**", "*.a")))
        # Autotools timestamp stamping: cp_r makes configure/Makefile.in
        # OLDER than the freshly-extracted aclocal.m4, and make then
        # tries to REGENERATE them (maintainer mode) — `aclocal` is not
        # installed on a CI runner (Error 127). Freeze the generated
        # files newer than their sources; make runs the plain build.
        gen = %w[aclocal.m4 configure config.h.in Makefile.in]
        now = Time.local
        gen.each do |f|
          p = File.join(dst, f)
          File.utime(now, now, p) if File.file?(p)
        end
        dst
      end
    end
  end
end
