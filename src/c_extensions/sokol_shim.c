// egui-cr sokol shim: single translation unit that implements all sokol
// libraries and exposes a small, FFI-friendly C surface for Crystal.
//
// Callback structs (sapp_desc, sg_pass_action, sfons_desc_t) are built
// here with designated initializers so Crystal never has to mirror the
// full sokol structs.

// pipe2/pthread extensions for the detached render loop below; must be
// set before any system header.
#if !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

// Platform backends:
// - Apple: iOS (simulator + device) uses sokol_app's UIKit backend with
//   METAL (CAMetalLayer + CADisplayLink). The simulator's GLES/EAGL
//   translation stack is deprecated and software-presented (6 fps on a
//   trivial app, Xcode 27/iOS 26.5 sim), while Metal maps to the host
//   GPU — the same path SwiftUI takes (60 fps). Everything
//   window-manager-ish (AppKit NSWindow/NSCursor) is macOS-only, the
//   SH_IOS branches below fall back to the same no-op stubs the "other
//   backends" path provides. macOS renders through NSOpenGL
//   (SOKOL_GLCORE) or, with BACKEND=metal (see METAL.md), through
//   CAMetalLayer (SOKOL_METAL, -D'd by the Rakefile — never define it
//   here, GL is the default).
// - Android: sokol_app owns ANativeActivity_onCreate and calls sokol_main()
//   synchronously on the activity thread; SOKOL_NO_ENTRY/sapp_run are not
//   supported there (sokol_app.h:1158). The desc registered by Crystal's
//   egui_cr_sapp_run is handed over from our sokol_main below.
#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#define SOKOL_METAL
#define SH_IOS 1
#elif !defined(SOKOL_METAL)
#define SOKOL_GLCORE
#endif
#elif defined(__ANDROID__)
#define SOKOL_GLES3
#elif defined(SOKOL_VULKAN)
// Linux option (BACKEND=vulkan in the Rakefile): sokol_app creates the
// VkInstance/device and the X11/XWayland window itself, sokol_gfx renders
// through Vulkan, and the UI shader is sokol_gl's embedded SPIR-V. Immune
// to the GLX userspace/kernel skew that breaks glXCreateContextAttribsARB
// after an NVIDIA driver upgrade (see VULKAN.md).
#else
#define SOKOL_GLCORE
#endif

#if defined(SOKOL_VULKAN)
#define SH_VIDEO_ZC 1
// iOS stays out for now: its GLES3 build had no SH_VIDEO at all, and the
// MTL zero-copy section below is written against the macOS video stack —
// enabling it on iOS is a separate step, not part of the Metal port.
#elif defined(SOKOL_METAL) && defined(__APPLE__) && !defined(SH_IOS)
#define SH_VIDEO_MTL 1
#elif defined(SOKOL_GLCORE) && defined(__APPLE__)
#define SH_VIDEO_NV12 1
#elif defined(SOKOL_GLES3) && defined(__ANDROID__)
// Android: MediaCodec (ffmpeg's *_mediacodec wrapper, byte-buffer
// copy-back) hands the decoder CPU NV12 frames — the plane-upload path
// (R8/RG8, YUV→RGB in the video shader) needs no platform plumbing
// beyond sokol's, and the shader already carries a #version 300 es
// twin. sws + RGBA upload per frame inside the UI tick could not hold
// 60 fps on a 120 Hz phone (conv 20 ms + upload 12 ms per frame).
#define SH_VIDEO_NV12 1
#elif defined(_WIN32)
// Windows zero-copy: D3D11VA decodes on the ONE D3D11 device the GL
// context reaches through WGL_NV_DX_interop2; the ID3D11VideoProcessor
// converts/scales NV12/P010 → RGBA and GL samples the VP output
// textures directly (see the DXZC section at the video plumbing).
#define SH_VIDEO_DXZC 1
#endif
#if defined(SH_VIDEO_ZC) || defined(SH_VIDEO_MTL) || \
    defined(SH_VIDEO_NV12) || defined(SH_VIDEO_DXZC)
#define SH_VIDEO 1
#endif
#if defined(SH_VIDEO)
// MSVC's C mode has no _Atomic without /experimental:c11atomics — a
// volatile int covers the video latches/handshakes (aligned single-word
// loads/stores are atomic on x64; volatile bars caching across calls).
#if defined(_MSC_VER) && !defined(__clang__)
typedef int volatile SH_ATOMIC_INT;
#else
typedef _Atomic int SH_ATOMIC_INT;
#endif
#endif
#if defined(SH_VIDEO_NV12) || defined(SH_VIDEO_MTL)
#define SH_VIDEO_UPLOAD 1 // CPU NV12/P010 plane upload fallback
#endif
#if defined(SH_VIDEO_MTL)
// Zero-copy VideoToolbox→Metal: wrap the decoder's CVPixelBuffer planes
// as MTLTextures through CVMetalTextureCache (no pixel copy).
#include <CoreVideo/CVPixelBuffer.h>
#include <CoreVideo/CVMetalTexture.h>
#endif

// Not on Android: there sokol_app owns the entry (ANativeActivity_onCreate
// calls our sokol_main directly) and SOKOL_NO_ENTRY is a hard #error there.
#if !defined(__ANDROID__)
#define SOKOL_NO_ENTRY // we drive sapp_run from Crystal's main
#endif
#define SOKOL_IMPL
#if !defined(__APPLE__) && !defined(_WIN32) && !defined(__ANDROID__)
#include <X11/Xlib.h>
#include <X11/Xcursor/Xcursor.h>
#endif
#include "sokol_app.h"
#include "sokol_gfx.h"
#define SOKOL_GLCUE_IMPL
#include "sokol_glue.h"
#define SOKOL_LOG_IMPL
#include "sokol_log.h"
#define SOKOL_GL_IMPL
#include "util/sokol_gl.h"
#define FONTSTASH_IMPLEMENTATION
#include "fontstash.h"
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#include <stdlib.h> // getenv/strtol (EGUI_MSAA, EGUI_NOVSYNC overrides)
#include <stdatomic.h> // atomic_int (sh_rr_hz — Android refresh sampler)
#if !defined(_WIN32)
#include <poll.h> // poll (egui_cr_poll_fd — A-loop doorbell wait)
#endif
#if defined(__APPLE__)
#include <pthread.h>
#include <pthread/qos.h> // pthread_set_qos_class_self_np (egui_cr_thread_qos_boost)
#endif
#define SOKOL_FONTSTASH_IMPL
#include "util/sokol_fontstash.h"

typedef void (*cr_init_cb)(void);
typedef void (*cr_frame_cb)(void);
typedef void (*cr_cleanup_cb)(void);
typedef void (*cr_event_cb)(int type, float mx, float my, float sx, float sy,
                            unsigned mods, unsigned mouse_button,
                            unsigned key_code, unsigned char_code);

// Doorbell tags (the one-byte R→A wake channel, defined with the doorbell
// section below). Up here because egui_cr_sapp_run's detached branch sends
// SH_WAKE_QUIT and the early forward declarations reference them.
#define SH_WAKE_EVENTS 1
#define SH_WAKE_INIT   2
#define SH_WAKE_QUIT   3
#define SH_WAKE_PRESENT 4 // R completed a render tick (≈ one present)

// The doorbell writer. Forward-declared here (not only in the detached
// section below) because the JNI SAF-result callback near the top calls
// it long before either platform definition; without this clang treats
// that call as an implicit non-static declaration and the later static
// prototype/definition errors out ("static declaration follows
// non-static declaration"). Both definitions (pipe and Win32 socket)
// are static with this exact signature.
static void sh_wake_a(unsigned char tag);

#if defined(__ANDROID__)
// Implemented in Crystal (src/egui/src/egui/driver/android_boot.cr); called from
// sh_init_cb — on the LEGACY loop it boots the runtime on the loop thread
// itself; under the detached boot (sh_android_detached_boot below) it runs
// on the dedicated raw boot pthread instead.
extern void egui_cr_android_boot(void);
// FULL_DETACHED.md phase 2 — the detached Android boot (defined with the
// detached section below): decides the mode (EGUI_RENDER_THREAD=0 keeps
// the legacy single-thread loop), opens the doorbell, spawns the boot
// pthread and runs the R-side GL init. Returns 1 when the detached loop
// owns the app — sh_init_cb then returns without running any Crystal.
static int sh_android_detached_boot(void);

#include <android/configuration.h>
#include <android/native_activity.h>

// Phase 5 (ANDROID_SUPPORT_PLAN.md): sokol's sapp_dpi_scale() is fixed
// at 1.0 on Android, so the UI would render at mdpi size on a 400+dpi
// panel. Probe the real density once at init (AConfiguration from the
// activity's asset manager): pixels_per_point = density_dpi / 160,
// like upstream egui. Exposed to Crystal via egui_cr_dpi_scale().
static float g_android_ppp = 1.0f;

static void sh_android_init_ppp(void) {
    ANativeActivity* act =
        (ANativeActivity*)sapp_android_get_native_activity();
    if (!act || !act->assetManager) return;
    AConfiguration* cfg = AConfiguration_new();
    if (!cfg) return;
    AConfiguration_fromAssetManager(cfg, act->assetManager);
    int32_t dpi = AConfiguration_getDensity(cfg);
    AConfiguration_delete(cfg);
    // 120..640 spans ldpi..xxxhdpi; ACONFIGURATION_DENSITY_NONE/ANY
    // and friends are ≤0 sentinels — keep the 1.0 fallback for those.
    if (dpi >= 120 && dpi <= 640) g_android_ppp = (float)dpi / 160.0f;
}

// ---- APK assets passthrough (octo packs <project>/assets via
// aapt -A, see AndroidBuilder#asset_stage) --------------------------
// The Crystal boot (Egui::Assets.unpack) extracts them into the app's
// data dir so the file-based flows (Exml::Document.load,
// Audio.play_stream) keep reading plain files. Two calls per file
// (size, then read into a caller-provided buffer) keep buffer
// ownership on the Crystal side — no malloc/free pairing across the
// shim boundary.
static AAssetManager* sh_aasset(void) {
    ANativeActivity* act =
        (ANativeActivity*)sapp_android_get_native_activity();
    return (act && act->assetManager) ? act->assetManager : NULL;
}

long egui_cr_aasset_size(const char* path) {
    AAssetManager* mgr = sh_aasset();
    if (!mgr) return -1;
    AAsset* a = AAssetManager_open(mgr, path, AASSET_MODE_BUFFER);
    if (!a) return -1;
    long n = (long)AAsset_getLength64(a);
    AAsset_close(a);
    return n;
}

int egui_cr_aasset_read(const char* path, void* buf, long len) {
    AAssetManager* mgr = sh_aasset();
    if (!mgr) return -1;
    AAsset* a = AAssetManager_open(mgr, path, AASSET_MODE_BUFFER);
    if (!a) return -1;
    long n = (long)AAsset_read(a, buf, (size_t)len);
    AAsset_close(a);
    return (n == len) ? 0 : -1;
}

// ---- IME bridge (phase 5, ANDROID_SUPPORT_PLAN.md) ----------------------
// The system keyboard talks to com.eguicr.ime.EguiCrActivity's
// InputConnection (tmp/android/java/…, built to classes.dex). Its
// native* methods run on the Java UI thread and must NOT touch Crystal —
// the runtime lives on sokol's loop thread. They push records into this
// mutex-guarded ring; Sokol#on_frame drains it through
// egui_cr_android_ime_pop and translates to Egui::Events. Showing /
// hiding goes the other way: egui_cr_android_ime_set_state (sokol thread,
// JNI attach-once) calls the activity's static helpers, which hop to the
// UI thread themselves.
#include <jni.h>
#include <pthread.h>
#include <string.h>
#include <android/log.h>

enum {
    EGUI_IME_COMMIT = 1, // text[]: committed/composing utf8 text
    EGUI_IME_DELETE = 2, // count: backspaces (IME deleteSurroundingText)
    EGUI_IME_ACTION = 3, // action: IME editor action (Enter / Done / …)
};
typedef struct {
    int type;
    int count;
    int action;
    char text[96];
} egui_ime_rec_t;

#define EGUI_IME_RING 64
static egui_ime_rec_t g_ime_ring[EGUI_IME_RING];
static volatile int g_ime_head, g_ime_tail;
static pthread_mutex_t g_ime_mu = PTHREAD_MUTEX_INITIALIZER;
static JavaVM* g_ime_jvm;
static ANativeActivity* g_ime_act;
static int g_ime_attached;          // sokol loop thread attached once
static volatile int g_ime_shown;    // BACK-key arbitration (sokol_app.h)
static volatile int g_back_count;   // BACK-key arbitration (sokol_app.h):

static void sh_ime_push(const egui_ime_rec_t* rec) {
    pthread_mutex_lock(&g_ime_mu);
    int next = (g_ime_head + 1) % EGUI_IME_RING;
    if (next != g_ime_tail) { // full → drop (a 60fps drain never hits this)
        g_ime_ring[g_ime_head] = *rec;
        g_ime_head = next;
    }
    pthread_mutex_unlock(&g_ime_mu);
}

// Sokol-loop-thread drain (Sokol#on_frame → Egui::Event translation).
int egui_cr_android_ime_pop(egui_ime_rec_t* out, int cap) {
    int n = 0;
    pthread_mutex_lock(&g_ime_mu);
    while (n < cap && g_ime_tail != g_ime_head) {
        out[n++] = g_ime_ring[g_ime_tail];
        g_ime_tail = (g_ime_tail + 1) % EGUI_IME_RING;
    }
    pthread_mutex_unlock(&g_ime_mu);
    return n;
}

// --- Editor-state mirror (native editor fidelity) ------------------------
// Native editors continuously tell the IME the cursor/selection
// (InputMethodManager.updateSelection) and serve getSelectedText /
// getTextBeforeCursor / getTextAfterCursor from the real buffer. Gboard
// needs both for hold-to-delete: without cursor updates its repeat
// state machine stalls after the first deletion, and word-accelerated
// delete needs the surrounding text. egui.cr pushes the focused field's
// state each (changed) frame via egui_cr_android_ime_set_editor; the
// Java side caches it and the InputConnection getters serve from it.
#define EGUI_IME_ED_MAX 8192
static JNIEnv* sh_ime_env(void) {
    JNIEnv* env = NULL;
    if ((*g_ime_jvm)->GetEnv(g_ime_jvm, (void**)&env, JNI_VERSION_1_6) != JNI_OK) {
        if ((*g_ime_jvm)->AttachCurrentThread(g_ime_jvm, &env, NULL) != JNI_OK)
            return NULL;
        g_ime_attached = 1;
    }
    return env;
}

// The editor-state mirror runs on the JNI worker (sh_jni_run): it is
// called from MVC fibers whose stacks ART's transition-frame checks
// cannot walk. The utf8→UTF-16 conversion below is pure C and stays on
// the caller; only the Java call crosses over.
// sh_jni_run (defined below): run a JNI job on the dedicated worker.
static int sh_jni_run(void (*fn)(JNIEnv*, void*), void* ctx);

typedef struct {
    unsigned short buf[EGUI_IME_ED_MAX];
    int len, sel_start, sel_end;
} sh_ime_ed_t;

static void sh_ime_ed_run(JNIEnv* env, void* ctx) {
    sh_ime_ed_t* j = (sh_ime_ed_t*)ctx;
    jstring js = (*env)->NewString(env, (const jchar*)j->buf, (jsize)j->len);
    if (!js) {
        (*env)->ExceptionClear(env);
        return;
    }
    jclass cls = (*env)->GetObjectClass(env, g_ime_act->clazz);
    jmethodID m = (*env)->GetStaticMethodID(env, cls,
        "editorStateChanged", "(Ljava/lang/String;II)V");
    if (m) {
        (*env)->CallStaticVoidMethod(env, cls, m, js, (jint)j->sel_start,
                                     (jint)j->sel_end);
    }
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    (*env)->DeleteLocalRef(env, js);
}

void egui_cr_android_ime_set_editor(const char* utf8, int cursor_cp,
                                    int anchor_cp) {
    if (!g_ime_jvm) return; // keyboard never shown — nothing mirrors yet
    if (!utf8) return; // editor mirror rides the JNI worker (fiber-proof)
    sh_ime_ed_t j;
    memset(&j, 0, sizeof(j));
    // utf8 → UTF-16 jstring; cursor/anchor are CODEPOINT indexes, convert
    // to UTF-16 offsets on the way (supplementary codepoints take 2).
    unsigned short buf[EGUI_IME_ED_MAX];
    int len = 0, cp = 0;
    int sel_start = -1, sel_end = -1;
    const unsigned char* p = (const unsigned char*)utf8;
    while (*p && len < EGUI_IME_ED_MAX - 2) {
        if (cp == cursor_cp) sel_start = len;
        if (cp == anchor_cp) sel_end = len;
        unsigned c;
        if (p[0] < 0x80) {
            c = p[0]; p += 1;
        } else if ((p[0] & 0xE0) == 0xC0) {
            c = ((p[0] & 0x1F) << 6) | (p[1] & 0x3F); p += 2;
        } else if ((p[0] & 0xF0) == 0xE0) {
            c = ((p[0] & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F);
            p += 3;
        } else {
            c = ((p[0] & 0x07) << 18) | ((p[1] & 0x3F) << 12) |
                ((p[2] & 0x3F) << 6) | (p[3] & 0x3F);
            p += 4;
        }
        if (c < 0x10000) {
            buf[len++] = (unsigned short)c;
        } else {
            c -= 0x10000;
            buf[len++] = (unsigned short)(0xD800 + (c >> 10));
            buf[len++] = (unsigned short)(0xDC00 + (c & 0x3FF));
        }
        cp++;
    }
    if (cp == cursor_cp) sel_start = len;
    if (cp == anchor_cp) sel_end = len;
    if (sel_start < 0) sel_start = len;
    if (sel_end < 0) sel_end = len;
    // Selection span (anchor != cursor) or plain caret.
    if (anchor_cp >= 0 && anchor_cp != cursor_cp) {
        int a = sel_start, b = sel_end;
        sel_start = a < b ? a : b;
        sel_end = a < b ? b : a;
    } else {
        sel_start = sel_end = sel_start;
    }
    j.len = len;
    j.sel_start = sel_start;
    j.sel_end = sel_end;
    memcpy(j.buf, buf, (size_t)len * sizeof(unsigned short));
    sh_jni_run(sh_ime_ed_run, &j);
}

// --- Java UI thread (InputConnection natives): queue only ---
// JNI strings use MODIFIED UTF-8: supplementary code points (emoji,
// U+10000+) arrive as CESU-8 surrogate pairs — invalid UTF-8 for
// Crystal. Decode from UTF-16 instead, combining surrogate pairs.
static void sh_ime_jstr_utf8(JNIEnv* env, jstring s, char* out, size_t cap) {
    const jchar* u16 = (*env)->GetStringChars(env, s, NULL);
    if (!u16) {
        (*env)->ExceptionClear(env);
        return;
    }
    const jsize n = (*env)->GetStringLength(env, s);
    size_t o = 0;
    for (jsize i = 0; i < n && o + 4 < cap; i++) {
        unsigned c = (unsigned)u16[i];
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < n &&
            u16[i + 1] >= 0xDC00 && u16[i + 1] <= 0xDFFF) {
            // surrogate pair → code point
            c = 0x10000 + ((c - 0xD800) << 10) + ((unsigned)u16[++i] - 0xDC00);
        } else if (c >= 0xD800 && c <= 0xDFFF) {
            continue; // lone surrogate: drop
        }
        if (c < 0x80) {
            out[o++] = (char)c;
        } else if (c < 0x800) {
            out[o++] = (char)(0xC0 | (c >> 6));
            out[o++] = (char)(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            out[o++] = (char)(0xE0 | (c >> 12));
            out[o++] = (char)(0x80 | ((c >> 6) & 0x3F));
            out[o++] = (char)(0x80 | (c & 0x3F));
        } else {
            out[o++] = (char)(0xF0 | (c >> 18));
            out[o++] = (char)(0x80 | ((c >> 12) & 0x3F));
            out[o++] = (char)(0x80 | ((c >> 6) & 0x3F));
            out[o++] = (char)(0x80 | (c & 0x3F));
        }
    }
    out[o] = 0;
    (*env)->ReleaseStringChars(env, s, u16);
}

JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeCommitText(JNIEnv* env, jclass cls,
                                                     jstring s) {
    (void)cls;
    egui_ime_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_IME_COMMIT;
    sh_ime_jstr_utf8(env, s, rec.text, sizeof(rec.text));
    __android_log_print(4, "egui_cr", "ime: commit '%s'", rec.text);
    sh_ime_push(&rec);
}

JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeDeleteText(JNIEnv* env, jclass cls,
                                                     jint count) {
    (void)env; (void)cls;
    egui_ime_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_IME_DELETE;
    rec.count = (int)count;
    __android_log_print(4, "egui_cr", "ime: delete %d", rec.count);
    sh_ime_push(&rec);
}

JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeEditorAction(JNIEnv* env, jclass cls,
                                                       jint action) {
    (void)env; (void)cls;
    egui_ime_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_IME_ACTION;
    rec.action = (int)action;
    sh_ime_push(&rec);
}

// --- Sokol-loop-thread side: focus → show/hide the system keyboard ---
// Runs on the JNI worker (sh_jni_run) — the caller is an MVC fiber.
static void sh_ime_call_java_run(JNIEnv* env, void* ctx) {
    int show = ((int*)ctx)[0];
    int kind = ((int*)ctx)[1];
    int action = ((int*)ctx)[2];
    // FindClass on a manually-attached thread resolves through the SYSTEM
    // classloader — classes.dex app classes are invisible there. The
    // activity object (ANativeActivity->clazz) is a global ref valid from
    // any thread; GetObjectClass yields com.egui_cr.ime.EguiCrActivity.
    jclass cls = (*env)->GetObjectClass(env, g_ime_act->clazz);
    if (!cls) {
        __android_log_print(4, "egui_cr", "ime: GetObjectClass failed");
        (*env)->ExceptionClear(env);
        return;
    }
    if (show) {
        jmethodID m = (*env)->GetStaticMethodID(env, cls, "showKeyboard", "(II)V");
        if (m) {
            (*env)->CallStaticVoidMethod(env, cls, m, (jint)kind, (jint)action);
            __android_log_print(4, "egui_cr", "ime: show kind=%d action=%d", kind, action);
        } else {
            __android_log_print(4, "egui_cr", "ime: showKeyboard not found");
        }
    } else {
        jmethodID m = (*env)->GetStaticMethodID(env, cls, "hideKeyboard", "()V");
        if (m) {
            (*env)->CallStaticVoidMethod(env, cls, m);
            __android_log_print(4, "egui_cr", "ime: hide");
        } else {
            __android_log_print(4, "egui_cr", "ime: hideKeyboard not found");
        }
    }
    if ((*env)->ExceptionCheck(env)) {
        __android_log_print(4, "egui_cr", "ime: java exception cleared");
        (*env)->ExceptionClear(env);
    }
}

static void sh_ime_call_java(int show, int kind, int action) {
    if (!g_ime_jvm) {
        // NativeActivity dlopens us directly (no System.loadLibrary), so
        // JNI_OnLoad never runs — take the VM from the activity.
        ANativeActivity* act =
            (ANativeActivity*)sapp_android_get_native_activity();
        if (!act || !act->vm) {
            __android_log_print(4, "egui_cr", "ime: no activity/vm");
            return;
        }
        g_ime_jvm = act->vm;
        g_ime_act = act;
    }
    int args[3] = { show, kind, action };
    sh_jni_run(sh_ime_call_java_run, args);
}

void egui_cr_android_ime_set_state(int show, int kind, int action) {
    // Flag first: a BACK press right after show must already see it.
    g_ime_shown = show ? 1 : 0;
    sh_ime_call_java(show, kind, action);
}

int egui_cr_android_ime_shown(void) { return g_ime_shown; }
void egui_cr_android_ime_hide(void) { egui_cr_android_ime_set_state(0, 0, 0); }

// BACK-key arbitration (Android TV): sokol_app.h turns BACK into an
// Escape KEY event and notes it here; the sokol driver reads the count
// after the frame to decide quit-vs-handled.
void egui_cr_android_back_note(void) { g_back_count++; }
int egui_cr_android_back_count(void) { return g_back_count; }

// Presented-frame counter (Android): incremented only when eglSwapBuffers
// actually queued a buffer to the compositor (sokol_app.h patch calls this
// right after an accepted swap; the idle path's skipped swaps don't count).
// Swap-interval 1 paces every accepted swap to a display vsync, so this
// moves once per screen frame, never per loop tick. FRAME_OVERLAY's data
// source via egui_cr_frame_count — the REAL screen frame counter.
static unsigned long long g_present_count;
void egui_cr_present_note(void) { g_present_count++; }

// Idle-swap skip (Android): on an idle frame (nothing painted) sokol_app
// still eglSwapBuffers's the stale back buffer every vsync. Compositors
// that keep the recycled buffer's contents make that invisible (MIUI);
// drivers that scrub the released buffer strobe garbage at the full
// refresh rate (observed on a MiTV: "сильно моргает"). The driver sets
// this on its idle path; sokol_app polls right before the swap.
static volatile int g_skip_swap;
void egui_cr_android_skip_swap_set(int v) { g_skip_swap = v; }
int egui_cr_android_skip_swap_poll(void) {
    if (g_skip_swap) { g_skip_swap = 0; return 1; }
    return 0;
}

// ---- System-ports bridge (ANDROID_SUPPORT_PLAN.md, phase 7) --------------
// Same pattern as the IME bridge above, for the rest of the system ports:
// Crystal (sokol loop thread) calls static helpers on EguiCrActivity
// through egui_cr_android_* below; results the OS delivers on the Java
// UI thread (SAF picker onActivityResult, MessageBox confirm buttons,
// clipboard changes) land in this mutex ring, drained by Sokol#on_frame
// via egui_cr_android_sys_pop → SystemPorts::Android.pump.
//
// Clipboard reads are pull-only from the sokol thread, but the system
// clipboard can only be read on the UI thread — so the Java side owns
// the text: an OnPrimaryClipChangedListener pushes every change here
// (nativeClipboardChanged), and our own sets update the cache too.
// EGUI_SYS_TRAY: MobileTray action button (EguiCrTrayService) — the
// id travels in value; the body tap never lands here (opening the app
// is the service's built-in content intent).
// EGUI_SYS_ALARM: alarm fire (EguiCrAlarmService after AlarmManager
// delivery, possibly a freshly woken Doze process) — the port id
// ("main:soft" &c) travels in path; the wake is what turns the
// delivery into the frame whose pump hands it to SystemPorts::Alarm.
enum { EGUI_SYS_SAF = 1, EGUI_SYS_MSGBOX = 2, EGUI_SYS_ORIENT = 3,
       EGUI_SYS_TRAY = 4, EGUI_SYS_ALARM = 5 };
typedef struct {
    int type;        // EGUI_SYS_*
    int seq;         // SAF: request id (Crystal's registry key)
    int value;       // SAF: 1 = picked; MSGBOX: 1 = confirmed
    char path[4096]; // SAF: open picks = local cache-copy path; tree/save
                     // = content:// uri (newline-JOINED for a multi pick
                     // — still truncated, not lost)
} egui_sys_rec_t;

#define EGUI_SYS_RING 32
static egui_sys_rec_t g_sys_ring[EGUI_SYS_RING];
static volatile int g_sys_head, g_sys_tail;
static pthread_mutex_t g_sys_mu = PTHREAD_MUTEX_INITIALIZER;

static void sh_sys_push(const egui_sys_rec_t* rec) {
    pthread_mutex_lock(&g_sys_mu);
    int next = (g_sys_head + 1) % EGUI_SYS_RING;
    if (next != g_sys_tail) {
        g_sys_ring[g_sys_head] = *rec;
        g_sys_head = next;
    }
    pthread_mutex_unlock(&g_sys_mu);
}

int egui_cr_android_sys_pop(egui_sys_rec_t* out, int cap) {
    int n = 0;
    pthread_mutex_lock(&g_sys_mu);
    while (n < cap && g_sys_tail != g_sys_head) {
        out[n++] = g_sys_ring[g_sys_tail];
        g_sys_tail = (g_sys_tail + 1) % EGUI_SYS_RING;
    }
    pthread_mutex_unlock(&g_sys_mu);
    return n;
}

// Undelivered sys records (SAF picks that arrived while the loop was
// parked — the a_loop's frame_pending? polls this so the record's wake
// doorbell actually produces the frame whose pump drains it; without
// the check the loop wakes, finds no pending work and parks again).
int egui_cr_android_sys_pending(void) {
    pthread_mutex_lock(&g_sys_mu);
    int n = (g_sys_head - g_sys_tail + EGUI_SYS_RING) % EGUI_SYS_RING;
    pthread_mutex_unlock(&g_sys_mu);
    return n;
}

// The system-clipboard text as last seen (malloc'd utf8, NULL = empty).
static pthread_mutex_t g_clip_mu = PTHREAD_MUTEX_INITIALIZER;
static char* g_clip_cache;

static void sh_clip_cache_set(const char* utf8) {
    char* copy = (utf8 && utf8[0]) ? strdup(utf8) : NULL;
    pthread_mutex_lock(&g_clip_mu);
    char* old = g_clip_cache;
    g_clip_cache = copy;
    pthread_mutex_unlock(&g_clip_mu);
    free(old);
}

// Lazy JavaVM/activity grab shared by the sys calls (sh_ime_call_java
// keeps its own inline copy — it predates this section).
static int sh_jvm_ready(void) {
    if (g_ime_jvm) return 1;
    ANativeActivity* act =
        (ANativeActivity*)sapp_android_get_native_activity();
    if (!act || !act->vm) return 0;
    g_ime_jvm = act->vm;
    g_ime_act = act;
    return 1;
}

static JNIEnv* sh_sys_env(void) {
    if (!sh_jvm_ready()) return NULL;
    JNIEnv* env = NULL;
    if ((*g_ime_jvm)->GetEnv(g_ime_jvm, (void**)&env, JNI_VERSION_1_6) != JNI_OK) {
        if ((*g_ime_jvm)->AttachCurrentThread(g_ime_jvm, &env, NULL) != JNI_OK)
            return NULL;
        g_ime_attached = 1;
    }    return env;
}

static jclass sh_act_class(JNIEnv* env) {
    return (*env)->GetObjectClass(env, g_ime_act->clazz);
}

// ---- Fullscreen (SystemPorts::Window, Android branch) --------------------
// sokol_app.h's _sapp_android_toggle_fullscreen flips _sapp.fullscreen (the
// state sapp_is_fullscreen reports) and calls this; the actual bar work is
// EguiCrActivity.setFullscreen — a UI-thread Java call. Rides the JNI worker
// like every other sys call: the toggle command can execute on the sokol
// loop thread's mailbox drain or, in the legacy single-thread mode, on a
// Crystal fiber stack, and neither may hold JNI transition frames (see the
// worker section below).
static void sh_fs_java_run(JNIEnv* env, void* ctx) {
    int on = *(int*)ctx;
    jclass cls = (*env)->GetObjectClass(env, g_ime_act->clazz);
    if (!cls) {
        (*env)->ExceptionClear(env);
        return;
    }
    jmethodID m = (*env)->GetStaticMethodID(env, cls, "setFullscreen", "(I)V");
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)on);
    if ((*env)->ExceptionCheck(env)) {
        __android_log_print(4, "egui_cr", "fs: setFullscreen java exception cleared");
        (*env)->ExceptionClear(env);
    }
}

void egui_cr_android_apply_fullscreen(int on) {
    if (!sh_jvm_ready()) {
        __android_log_print(4, "egui_cr", "fs: no activity/vm");
        return;
    }
    sh_jni_run(sh_fs_java_run, &on);
}

// ---- Probe push (UI thread → C globals; no render-thread JNI) ---------
// EguiCrActivity.probeRefresh (a Handler on the Java main thread) used
// to expose insets / keyboard px / font scale / reduced motion / net
// flags through static getters that the render thread pulled via JNI —
// per frame, and the net poll once a second straight from an MVC fiber
// (a fiber stack). That attaches the sokol thread to ART permanently;
// once attached, ART's concurrent GC walks the thread's stack through
// its JNI transition frames, and a call made from a fiber stack lives
// outside the thread's registered native stack — the walk corrupts and
// the process dies (SIGILL/SIGABRT "invalid JNI transition frame",
// SIGSEGV mid-swap). The push model keeps every Java touch on the UI
// thread: the values below arrive as plain memory through the exported
// shPushProbes native method; the render-side probes only READ them.
// `net` mirrors EguiCrActivity.netState() bit flags (1 Wi-Fi / 2 radio
// / 4 online); -1 until the first push — the port maps that to Unknown.
// `gesture` mirrors EguiCrActivity.pSysGesture — 1 while the OS gesture
// navigation owns the side edges (systemGesture insets, probeRefresh).
static volatile int sh_pv_l, sh_pv_t, sh_pv_r, sh_pv_b; // insets, px
static volatile int sh_pv_kbd;                          // kbd overlap, px
static volatile float sh_pv_font = 1.0f;                // font scale
static volatile int sh_pv_rm;                           // reduced motion
static volatile int sh_pv_net = -1;                     // netState flags
static volatile int sh_pv_gesture;                      // OS owns the edges

JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_shPushProbes(JNIEnv* env, jclass cls,
        jint l, jint t, jint r, jint b, jint kbd, jint font_pct,
        jint net, jint rm, jint gesture) {
    (void)env; (void)cls;
    sh_pv_l = (int)l; sh_pv_t = (int)t; sh_pv_r = (int)r; sh_pv_b = (int)b;
    sh_pv_kbd = (int)kbd;
    sh_pv_font = font_pct > 0 ? (float)font_pct / 100.0f : 1.0f;
    sh_pv_rm = (int)rm;
    sh_pv_net = (int)net;
    sh_pv_gesture = gesture ? 1 : 0;
}

// ---- JNI worker thread --------------------------------------------------
// ART validates JNI transition frames against the calling thread's
// pthread stack, and concurrent GC walks every attached thread's
// stack. The MVC fibers the scheduler runs on the sokol thread live on
// malloc'd fiber stacks outside those bounds: any JNI call issued from
// a fiber (the indexer's tree VFS, the IME bridge, clipboard…) corrupts
// that bookkeeping — CheckJNI aborts the process ("jstring is an
// invalid JNI transition frame reference"), the GC walk segfaults
// mid-frame. The per-frame probes and the net poll moved to the
// UI-thread push above; every remaining sys call executes on this
// worker instead — a plain pthread with its own native stack, attached
// once. The calling fiber blocks on a condvar for the microseconds the
// call takes: the worker depends on nothing from the caller's thread,
// so the brief block cannot deadlock — the sokol frame just jitters
// by the call duration.
typedef struct sh_jni_job {
    void (*fn)(JNIEnv*, void*);
    void* ctx;
    int done;
    struct sh_jni_job* next;
} sh_jni_job_t;

static pthread_t g_jni_thr;
static pthread_mutex_t g_jni_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_jni_cv = PTHREAD_COND_INITIALIZER;   // worker: job
static pthread_cond_t g_jni_done = PTHREAD_COND_INITIALIZER; // caller: done
static sh_jni_job_t* g_jni_q;
static JNIEnv* g_jni_env; // worker's env (attached once)

static void* sh_jni_worker_main(void* arg) {
    (void)arg;
    JNIEnv* env = NULL;
    if ((*g_ime_jvm)->AttachCurrentThread(g_ime_jvm, &env, NULL) != JNI_OK)
        return NULL;
    g_jni_env = env;
    pthread_mutex_lock(&g_jni_mu);
    for (;;) {
        while (!g_jni_q) pthread_cond_wait(&g_jni_cv, &g_jni_mu);
        sh_jni_job_t* j = g_jni_q;
        g_jni_q = j->next;
        pthread_mutex_unlock(&g_jni_mu);
        j->fn(g_jni_env, j->ctx);
        pthread_mutex_lock(&g_jni_mu);
        j->done = 1;
        pthread_cond_broadcast(&g_jni_done);
    }
    return NULL; // unreachable
}

// Run fn(env, ctx) on the worker, waiting for completion. A job body
// calling back into another marshalled function runs it inline (same
// thread). 0 = ran; -1 = no JavaVM/activity yet — callers pre-fill
// their result with the failure default and just return it.
static int sh_jni_run(void (*fn)(JNIEnv*, void*), void* ctx) {
    if (!sh_jvm_ready()) return -1;
    if (g_jni_thr && pthread_equal(pthread_self(), g_jni_thr)) {
        fn(g_jni_env, ctx);
        return 0;
    }
    sh_jni_job_t job = { fn, ctx, 0, NULL };
    pthread_mutex_lock(&g_jni_mu);
    if (!g_jni_thr) {
        if (pthread_create(&g_jni_thr, NULL, sh_jni_worker_main, NULL) != 0) {
            pthread_mutex_unlock(&g_jni_mu);
            return -1;
        }
    }
    sh_jni_job_t** tail = &g_jni_q;
    while (*tail) tail = &(*tail)->next;
    *tail = &job;
    pthread_cond_signal(&g_jni_cv);
    while (!job.done) pthread_cond_wait(&g_jni_done, &g_jni_mu);
    pthread_mutex_unlock(&g_jni_mu);
    return 0;
}

// utf8 → Java String through explicit UTF-16: NewStringUTF wants MODIFIED
// utf8 (4-byte sequences invalid). UTF-16 units never exceed the utf8
// byte count, so strlen+1 jchars always fit.
static jstring sh_utf8_to_jstr(JNIEnv* env, const char* utf8) {
    if (!utf8) return NULL;
    size_t n = strlen(utf8);
    unsigned short* buf = (unsigned short*)malloc((n + 1) * sizeof(unsigned short));
    if (!buf) return NULL;
    size_t len = 0;
    const unsigned char* p = (const unsigned char*)utf8;
    while (*p) {
        unsigned c;
        if (p[0] < 0x80) {
            c = p[0]; p += 1;
        } else if ((p[0] & 0xE0) == 0xC0) {
            c = ((p[0] & 0x1F) << 6) | (p[1] & 0x3F); p += 2;
        } else if ((p[0] & 0xF0) == 0xE0) {
            c = ((p[0] & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F); p += 3;
        } else {
            c = ((p[0] & 0x07) << 18) | ((p[1] & 0x3F) << 12) |
                ((p[2] & 0x3F) << 6) | (p[3] & 0x3F); p += 4;
        }
        if (c < 0x10000) {
            buf[len++] = (unsigned short)c;
        } else {
            c -= 0x10000;
            buf[len++] = (unsigned short)(0xD800 + (c >> 10));
            buf[len++] = (unsigned short)(0xDC00 + (c & 0x3FF));
        }
    }
    jstring js = (*env)->NewString(env, (const jchar*)buf, (jsize)len);
    free(buf);
    if (!js) (*env)->ExceptionClear(env);
    return js;
}

// The one-argument shapes used by the sys calls; every helper clears a
// pending Java exception so a missing OS feature degrades to "refused"
// instead of crashing the VM. All of them run on the JNI worker
// (sh_jni_run): the sys port is called from MVC fibers whose stacks
// ART's JNI transition-frame checks cannot walk.
typedef struct { const char* s; const char* mname; int ok; } sh_str2b_t;

static void sh_str2b_run(JNIEnv* env, void* ctx) {
    sh_str2b_t* j = (sh_str2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring js = j->s ? sh_utf8_to_jstr(env, j->s) : NULL;
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, j->mname,
                                                  "(Ljava/lang/String;)Z") : NULL;
    if (m && js) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m, js) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
    if (js) (*env)->DeleteLocalRef(env, js);
}

int egui_cr_android_open_url(const char* url) {
    sh_str2b_t j = { url, "openUrl", 0 };
    sh_jni_run(sh_str2b_run, &j);
    return j.ok;
}

// RevealInFolder: ACTION_VIEW + the directory MIME type through
// EguiCrActivity.viewDir — the system DocumentsUI opens the folder.
int egui_cr_android_view_dir(const char* uri) {
    sh_str2b_t j = { uri, "viewDir", 0 };
    sh_jni_run(sh_str2b_run, &j);
    return j.ok;
}

// FileOpen: ACTION_VIEW with the document's MIME type (resolved by the
// ContentResolver inside EguiCrActivity.viewFile) — the default app for
// the type opens the file; the read grant is forwarded to the viewer.
int egui_cr_android_view_file(const char* uri) {
    sh_str2b_t j = { uri, "viewFile", 0 };
    sh_jni_run(sh_str2b_run, &j);
    return j.ok;
}

// The system "Downloads" screen (DownloadManager UI) — the fallback
// for folders the file manager cannot reach.
typedef struct { int ok; } sh_void2b_t;

static void sh_view_dl_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "viewDownloads",
                                                  "()Z") : NULL;
    if (m) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_view_downloads() {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_view_dl_run, &j);
    return j.ok;
}

// MobileTray stop: no-arg → boolean static call (mobileTrayStop —
// false when the service was not live; the caller ignores it).
static void sh_tray_stop_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "mobileTrayStop",
                                                  "()Z") : NULL;
    if (m) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

// 2-String → void static call (showNotification / toast &c).
typedef struct { const char* a, *b; const char* mname; } sh_2str_v_t;

static void sh_2str_v_run(JNIEnv* env, void* ctx) {
    sh_2str_v_t* j = (sh_2str_v_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ja = j->a ? sh_utf8_to_jstr(env, j->a) : NULL;
    jstring jb = j->b ? sh_utf8_to_jstr(env, j->b) : NULL;
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, j->mname,
        "(Ljava/lang/String;Ljava/lang/String;)V") : NULL;
    if (m && ja) (*env)->CallStaticVoidMethod(env, cls, m, ja, jb);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (ja) (*env)->DeleteLocalRef(env, ja);
    if (jb) (*env)->DeleteLocalRef(env, jb);
}

void egui_cr_android_notify(const char* title, const char* body) {
    sh_2str_v_t j = { title, body, "showNotification" };
    sh_jni_run(sh_2str_v_run, &j);
}

// MobileTray (SystemPorts::MobileTray): the ongoing-notification-over-
// FGS surface (EguiCrTrayService). The whole visible state travels as
// one bundle — title, text, and the actions as "id:title" lines; the
// service rebuilds its notification from it. Start/update report
// liveness as a boolean (0 = refused, e.g. missing FGS permission).
typedef struct { const char* a, *b, *c; const char* mname; int ok; } sh_3str_b_t;

static void sh_3str_b_run(JNIEnv* env, void* ctx) {
    sh_3str_b_t* j = (sh_3str_b_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ja = j->a ? sh_utf8_to_jstr(env, j->a) : NULL;
    jstring jb = j->b ? sh_utf8_to_jstr(env, j->b) : NULL;
    jstring jc = j->c ? sh_utf8_to_jstr(env, j->c) : NULL;
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, j->mname,
        "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Z") : NULL;
    if (m && ja && jb && jc)
        j->ok = (*env)->CallStaticBooleanMethod(env, cls, m, ja, jb, jc) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
    if (ja) (*env)->DeleteLocalRef(env, ja);
    if (jb) (*env)->DeleteLocalRef(env, jb);
    if (jc) (*env)->DeleteLocalRef(env, jc);
}

int egui_cr_android_tray_start(const char* title, const char* text,
                               const char* actions) {
    sh_3str_b_t j = { title, text, actions, "mobileTrayStart", 0 };
    sh_jni_run(sh_3str_b_run, &j);
    return j.ok;
}

void egui_cr_android_tray_update(const char* title, const char* text,
                                 const char* actions) {
    sh_3str_b_t j = { title, text, actions, "mobileTrayUpdate", 0 };
    sh_jni_run(sh_3str_b_run, &j);
}

void egui_cr_android_tray_stop(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_tray_stop_run, &j);
    (void)j.ok;
}

#if defined(__ANDROID__)
// Clean-exit path shared by the engine-death guards (the sh_init_cb
// re-created-activity latch below and sokol_app's MSG_DESTROY patch):
// the tray FGS (EguiCrTrayService — also the BGT job-progress surface)
// may be live, and a process dying with a STARTED foreground service
// makes the system re-deliver the service start into the NEXT process
// with the must-call-startForeground deadline already expired —
// ForegroundServiceDidNotStartInTimeException then kills every relaunch
// within moments (the crash loop observed after each engine death: the
// app boots its tray, so the service is essentially always live). Stop
// the service first — mobileTrayStop's stopService binder round-trip
// tears the ServiceRecord down before it returns (a no-op when the
// service is not running; EguiCrActivity.instance lives until GC, so
// it also works mid-destroy) — give the system a beat, then exit the
// way the engine's Android exit always does: hard, no atexit.
void egui_cr_android_exit_clean(void) {
    egui_cr_android_tray_stop();
    usleep(200 * 1000);
    _exit(0);
}
#endif

// 1-int → void static call (mobileTrayLockVisibility &c).
typedef struct { int v; const char* mname; } sh_int_v_t;

static void sh_int_v_run(JNIEnv* env, void* ctx) {
    sh_int_v_t* j = (sh_int_v_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, j->mname,
                                                  "(I)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)j->v);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

// MobileTray lock-screen visibility (raw Notification.VISIBILITY_*):
// the Java static stores it and re-posts the block when live — the
// channel is rebuilt, because channels are immutable once created.
void egui_cr_android_tray_lock_visibility(int v) {
    sh_int_v_t j = { v, "mobileTrayLockVisibility" };
    sh_jni_run(sh_int_v_run, &j);
}

// Alarm ring (SystemPorts::Alarm SoundAlarm via EguiCrAlarmService):
// arm/cancel ride the JNI worker like every sys call (the caller can
// be the alarm port's scheduler thread — a fiber/worker stack must not
// hold JNI transition frames). Arm: (String id, long atMs, boolean
// sound) → boolean; the rest are (String) → boolean / () → int /
// () → boolean statics on EguiCrActivity.
typedef struct { const char* id; long long at_ms; int sound; int ok; }
    sh_alarm_arm_t;

static void sh_alarm_arm_run(JNIEnv* env, void* ctx) {
    sh_alarm_arm_t* j = (sh_alarm_arm_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring jid = j->id ? sh_utf8_to_jstr(env, j->id) : NULL;
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmArm",
        "(Ljava/lang/String;JZ)Z") : NULL;
    if (m && jid)
        j->ok = (*env)->CallStaticBooleanMethod(env, cls, m, jid,
            (jlong)j->at_ms, (jboolean)(j->sound ? 1 : 0)) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
    if (jid) (*env)->DeleteLocalRef(env, jid);
}

int egui_cr_android_alarm_arm(const char* id, long long at_ms, int sound) {
    sh_alarm_arm_t j = { id, at_ms, sound, 0 };
    sh_jni_run(sh_alarm_arm_run, &j);
    return j.ok;
}

// cancel rides the generic String→boolean runner (alarmCancel(String)).
int egui_cr_android_alarm_cancel(const char* id) {
    sh_str2b_t j = { id, "alarmCancel", 0 };
    sh_jni_run(sh_str2b_run, &j);
    return j.ok;
}

static void sh_alarm_status_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmStatus",
        "()I") : NULL;
    if (m) j->ok = (*env)->CallStaticIntMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_alarm_status(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_alarm_status_run, &j);
    return j.ok;
}

static void sh_alarm_request_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmRequest",
        "()Z") : NULL;
    if (m) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_alarm_request(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_alarm_request_run, &j);
    return j.ok;
}

static void sh_alarm_complete_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmComplete",
        "()Z") : NULL;
    if (m) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_alarm_complete(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_alarm_complete_run, &j);
    return j.ok;
}

// The ring sound (the service's own MediaPlayer, USAGE_ALARM — see
// EguiCrAlarmService.playSound): play/stop/playing through dedicated
// no-arg/String statics on EguiCrActivity.
static void sh_alarm_sound_stop_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmStopSound",
        "()Z") : NULL;
    if (m) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_alarm_play(const char* path) {
    sh_str2b_t j = { path, "alarmPlaySound", 0 };
    sh_jni_run(sh_str2b_run, &j);
    return j.ok;
}

// Prime the ring sound path (EguiCrActivity.alarmSetSoundPath →
// EguiCrAlarmService.setSoundPath): the app publishes the file the
// service must play at delivery — fire-and-forget, the FGS rings on
// its own in onStartCommand.
int egui_cr_android_alarm_sound_path(const char* path) {
    sh_str2b_t j = { path, "alarmSetSoundPath", 0 };
    sh_jni_run(sh_str2b_run, &j);
    return j.ok;
}

// Battery optimization exemption (SOFT recommendation surface, see
// EguiCrActivity.batteryIgnored): batteryIgnored ()I mirrors
// alarmStatus, batteryRequest ()Z mirrors alarmRequest.
static void sh_battery_ignored_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "batteryIgnored",
        "()I") : NULL;
    if (m) j->ok = (*env)->CallStaticIntMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_battery_ignored(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_battery_ignored_run, &j);
    return j.ok;
}

static void sh_battery_request_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "batteryRequest",
        "()Z") : NULL;
    if (m) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_battery_request(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_battery_request_run, &j);
    return j.ok;
}

int egui_cr_android_alarm_sound_stop(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_alarm_sound_stop_run, &j);
    return j.ok;
}

static void sh_alarm_sound_playing_run(JNIEnv* env, void* ctx) {
    sh_void2b_t* j = (sh_void2b_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmSoundPlaying",
        "()I") : NULL;
    if (m) j->ok = (*env)->CallStaticIntMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
}

int egui_cr_android_alarm_sound_playing(void) {
    sh_void2b_t j = { 0 };
    sh_jni_run(sh_alarm_sound_playing_run, &j);
    return j.ok;
}

// The last playSound failure reason (EguiCrAlarmService.lastSoundError,
// "alarmLastError" ()Ljava/lang/String;): malloc'd UTF-8, ownership to
// the caller (Crystal frees via egui_cr_mem_free); NULL = no error.
static void sh_alarm_last_error_run(JNIEnv* env, void* ctx) {
    char** out = (char**)ctx;
    *out = NULL;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "alarmLastError",
                                                  "()Ljava/lang/String;") : NULL;
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (!m) return;
    jstring s = (*env)->CallStaticObjectMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); s = NULL; }
    if (!s) return;
    jsize n = (*env)->GetStringLength(env, s);
    char* buf = (char*)malloc((size_t)n * 4 + 1);
    if (buf) {
        buf[0] = 0;
        sh_ime_jstr_utf8(env, s, buf, (size_t)n * 4 + 1);
        *out = buf;
    }
    (*env)->DeleteLocalRef(env, s);
}

char* egui_cr_android_alarm_last_error(void) {
    char* out = NULL;
    sh_jni_run(sh_alarm_last_error_run, &out);
    return out;
}

// Haptics (SystemPorts::Haptics): style 0 light / 1 medium / 2 heavy /
// 3 selection, ms > 0 for a plain timed buzz. Fire-and-forget.
typedef struct { int style, ms; } sh_vib_t;

static void sh_vib_run(JNIEnv* env, void* ctx) {
    sh_vib_t* j = (sh_vib_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "vibrate",
                                                  "(II)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)j->style, (jint)j->ms);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_vibrate(int style, int ms) {
    sh_vib_t j = { style, ms };
    sh_jni_run(sh_vib_run, &j);
}

// BACK-exit hint (the driver's double-press-to-exit arbitration): a
// plain system toast — "press back again to exit". duration: 0 short
// / 1 long (Toast.LENGTH_*). Fire-and-forget.
typedef struct { const char* text; int duration; } sh_toast_t;

static void sh_toast_run(JNIEnv* env, void* ctx) {
    sh_toast_t* j = (sh_toast_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring jt = sh_utf8_to_jstr(env, j->text);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "toast",
        "(Ljava/lang/String;I)V") : NULL;
    if (m && jt) (*env)->CallStaticVoidMethod(env, cls, m, jt,
                                              (jint)j->duration);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (jt) (*env)->DeleteLocalRef(env, jt);
}

void egui_cr_android_toast(const char* text, int duration) {
    sh_toast_t j = { text, duration };
    sh_jni_run(sh_toast_run, &j);
}

// Share (SystemPorts::Share): ACTION_SEND text/plain chooser. Returns
// 1 when the intent was dispatched.
typedef struct { const char* subject, *text; int ok; } sh_share_t;

static void sh_share_run(JNIEnv* env, void* ctx) {
    sh_share_t* j = (sh_share_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring js = sh_utf8_to_jstr(env, j->subject);
    jstring jt = sh_utf8_to_jstr(env, j->text);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "shareText",
        "(Ljava/lang/String;Ljava/lang/String;)Z") : NULL;
    if (m && jt) j->ok = (*env)->CallStaticBooleanMethod(env, cls, m, js, jt) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { j->ok = 0; (*env)->ExceptionClear(env); }
    if (js) (*env)->DeleteLocalRef(env, js);
    if (jt) (*env)->DeleteLocalRef(env, jt);
}

int egui_cr_android_share(const char* subject, const char* text) {
    sh_share_t j = { subject, text, 0 };
    sh_jni_run(sh_share_run, &j);
    return j.ok;
}

// WakeLock (SystemPorts::WakeLock): FLAG_KEEP_SCREEN_ON on/off — no
// permission needed, unlike the full-screen wake lock.
typedef struct { int on; } sh_wake_t;

static void sh_wake_run(JNIEnv* env, void* ctx) {
    int on = ((sh_wake_t*)ctx)->on;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "keepScreenOn",
                                                  "(Z)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m,
                                        on ? JNI_TRUE : JNI_FALSE);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_keep_screen_on(int on) {
    sh_wake_t j = { on };
    sh_jni_run(sh_wake_run, &j);
}

// Audio route diagnostics (SystemPorts::Audio): media stream volume +
// ringer mode as a malloc'd utf8 string (free with egui_cr_mem_free),
// or NULL when the service refuses — the "play() true but silent" case.
typedef struct { char* out; } sh_audio_diag_t;

static void sh_audio_diag_run(JNIEnv* env, void* ctx) {
    sh_audio_diag_t* j = (sh_audio_diag_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioDiag",
        "()Ljava/lang/String;") : NULL;
    if (!m) { if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env); return; }
    jstring s = (jstring)(*env)->CallStaticObjectMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); return; }
    if (s) {
        const char* utf = (*env)->GetStringUTFChars(env, s, NULL);
        if (utf) { j->out = strdup(utf); (*env)->ReleaseStringUTFChars(env, s, utf); }
        (*env)->DeleteLocalRef(env, s);
    }
}

char* egui_cr_android_audio_diag(void) {
    sh_audio_diag_t j = { NULL };
    sh_jni_run(sh_audio_diag_run, &j);
    return j.out;
}

// ── Java audio backend (SystemPorts::Audio, Android) ────────────────
// The playback pool on EguiCrActivity (see JavaAudioRunner in
// egui/driver/audio.cr): platform MediaPlayer per sound — the vendor
// AAudio/OpenSL quirks of native-activity audio never enter the path.
// usage: 0 media / 1 alarm. Every call rides the JNI worker like the
// rest of the sys surface; player events (completion/errors) go to
// the main looper (the worker has none).
typedef struct { const char* path; int loop, usage, id; } sh_audio_play_t;

static void sh_audio_play_run(JNIEnv* env, void* ctx) {
    sh_audio_play_t* j = (sh_audio_play_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring js = sh_utf8_to_jstr(env, j->path);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioPlay",
        "(Ljava/lang/String;II)I") : NULL;
    if (m && js)
        j->id = (*env)->CallStaticIntMethod(env, cls, m, js,
                                            (jint)j->loop, (jint)j->usage);
    if ((*env)->ExceptionCheck(env)) { j->id = 0; (*env)->ExceptionClear(env); }
    if (js) (*env)->DeleteLocalRef(env, js);
}

int egui_cr_android_audio_play(const char* path, int loop, int usage) {
    sh_audio_play_t j = { path, loop, usage, 0 };
    sh_jni_run(sh_audio_play_run, &j);
    return j.id;
}

static void sh_audio_stop_run(JNIEnv* env, void* ctx) {
    int id = *(int*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioStop",
                                                  "(I)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)id);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_audio_stop(int id) {
    sh_jni_run(sh_audio_stop_run, &id);
}

static void sh_audio_stop_all_run(JNIEnv* env, void* ctx) {
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioStopAll",
                                                  "()V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_audio_stop_all(void) {
    sh_jni_run(sh_audio_stop_all_run, NULL);
}

typedef struct { int id; float v; } sh_audio_vol_t;

static void sh_audio_set_volume_run(JNIEnv* env, void* ctx) {
    sh_audio_vol_t* j = (sh_audio_vol_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioSetVolume",
                                                  "(IF)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)j->id,
                                        (jfloat)j->v);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_audio_set_volume(int id, float v) {
    sh_audio_vol_t j = { id, v };
    sh_jni_run(sh_audio_set_volume_run, &j);
}

static void sh_audio_pause_run(JNIEnv* env, void* ctx) {
    int id = *(int*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioPause",
                                                  "(I)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)id);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_audio_pause(int id) {
    sh_jni_run(sh_audio_pause_run, &id);
}

static void sh_audio_resume_run(JNIEnv* env, void* ctx) {
    int id = *(int*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioResume",
                                                  "(I)V") : NULL;
    if (m) (*env)->CallStaticVoidMethod(env, cls, m, (jint)id);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
}

void egui_cr_android_audio_resume(int id) {
    sh_jni_run(sh_audio_resume_run, &id);
}

// The (I)I probes: 1/0 playing, ms cursor/length (-1 = unknown).
typedef struct { int id, out; } sh_audio_probe_t;

#define SH_AUDIO_PROBE_RUN(FN, METHOD)                                        \
    static void FN(JNIEnv* env, void* ctx) {                                  \
        sh_audio_probe_t* j = (sh_audio_probe_t*)ctx;                         \
        jclass cls = sh_act_class(env);                                       \
        jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, METHOD,       \
                                                      "(I)I") : NULL;         \
        if (m) j->out = (*env)->CallStaticIntMethod(env, cls, m, (jint)j->id);\
        if ((*env)->ExceptionCheck(env)) { j->out = -1;                       \
            (*env)->ExceptionClear(env); }                                    \
    }

SH_AUDIO_PROBE_RUN(sh_audio_playing_run, "audioPlaying")
SH_AUDIO_PROBE_RUN(sh_audio_cursor_run, "audioCursor")
SH_AUDIO_PROBE_RUN(sh_audio_length_run, "audioLength")

int egui_cr_android_audio_playing(int id) {
    sh_audio_probe_t j = { id, 0 };
    sh_jni_run(sh_audio_playing_run, &j);
    return j.out;
}

int egui_cr_android_audio_cursor(int id) {
    sh_audio_probe_t j = { id, -1 };
    sh_jni_run(sh_audio_cursor_run, &j);
    return j.out;
}

int egui_cr_android_audio_length(int id) {
    sh_audio_probe_t j = { id, -1 };
    sh_jni_run(sh_audio_length_run, &j);
    return j.out;
}

// The last audioPlay failure reason (EguiCrActivity.sAudioLastError):
// malloc'd UTF-8, ownership to the caller (Crystal frees via
// egui_cr_mem_free); NULL = no error.
static void sh_audio_last_error_run(JNIEnv* env, void* ctx) {
    char** out = (char**)ctx;
    *out = NULL;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "audioLastError",
                                                  "()Ljava/lang/String;") : NULL;
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (!m) return;
    jstring s = (*env)->CallStaticObjectMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); s = NULL; }
    if (!s) return;
    jsize n = (*env)->GetStringLength(env, s);
    char* buf = (char*)malloc((size_t)n * 4 + 1);
    if (buf) {
        buf[0] = 0;
        sh_ime_jstr_utf8(env, s, buf, (size_t)n * 4 + 1);
        *out = buf;
    }
    (*env)->DeleteLocalRef(env, s);
}

char* egui_cr_android_audio_last_error(void) {
    char* out = NULL;
    sh_jni_run(sh_audio_last_error_run, &out);
    return out;
}


// level: 0 info / 1 warning / 2 error / 3 question; confirm=1 → yes/no
// buttons whose answer arrives via nativeMsgboxResult.
typedef struct { int level, confirm; const char* title, *msg; } sh_msgbox_t;

static void sh_msgbox_run(JNIEnv* env, void* ctx) {
    sh_msgbox_t* j = (sh_msgbox_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring jt = sh_utf8_to_jstr(env, j->title);
    jstring jm = sh_utf8_to_jstr(env, j->msg);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "showMessageBox",
        "(ILjava/lang/String;Ljava/lang/String;Z)V") : NULL;
    if (m && jt && jm)
        (*env)->CallStaticVoidMethod(env, cls, m, (jint)j->level, jt, jm,
                                     j->confirm ? JNI_TRUE : JNI_FALSE);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (jt) (*env)->DeleteLocalRef(env, jt);
    if (jm) (*env)->DeleteLocalRef(env, jm);
}

void egui_cr_android_msgbox(int level, const char* title, const char* msg,
                            int confirm) {
    sh_msgbox_t j = { level, confirm, title, msg };
    sh_jni_run(sh_msgbox_run, &j);
}

typedef struct { const char* utf8; } sh_clip_set_t;

static void sh_clip_set_run(JNIEnv* env, void* ctx) {
    const char* utf8 = ((sh_clip_set_t*)ctx)->utf8;
    jclass cls = sh_act_class(env);
    jstring jt = sh_utf8_to_jstr(env, utf8);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "setClipboardText",
                                                  "(Ljava/lang/String;)V") : NULL;
    if (m && jt) (*env)->CallStaticVoidMethod(env, cls, m, jt);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (jt) (*env)->DeleteLocalRef(env, jt);
}

void egui_cr_android_clipboard_set(const char* utf8) {
    sh_clip_cache_set(utf8);
    sh_clip_set_t j = { utf8 };
    sh_jni_run(sh_clip_set_run, &j);
}

// malloc'd copy (free with egui_cr_mem_free); NULL when empty/unknown.
// Pulls fresh text through the UI thread first (bounded wait — see
// pullClipboardText): OEM builds (Huawei EMUI &c.) don't reliably fire
// the clip-change listener, so the cache alone under-reports there.
static void sh_clip_get_run(JNIEnv* env, void* ctx) {
    (void)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "pullClipboardText",
                                                  "()Ljava/lang/String;") : NULL;
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (m) {
        jstring s = (*env)->CallStaticObjectMethod(env, cls, m);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); s = NULL; }
        if (s) {
            jsize n = (*env)->GetStringLength(env, s);
            char* buf = (char*)malloc((size_t)n * 4 + 1);
            if (buf) {
                buf[0] = 0;
                sh_ime_jstr_utf8(env, s, buf, (size_t)n * 4 + 1);
            }
            (*env)->DeleteLocalRef(env, s);
            if (buf) {
                sh_clip_cache_set(buf[0] ? buf : NULL);
                free(buf);
            }
        }
    }
}

char* egui_cr_android_clipboard_get(void) {
    sh_jni_run(sh_clip_get_run, NULL);
    pthread_mutex_lock(&g_clip_mu);
    char* r = g_clip_cache ? strdup(g_clip_cache) : NULL;
    pthread_mutex_unlock(&g_clip_mu);
    return r;
}

// which: 0 files(config/data) / 1 cache / 2 home / 3 documents /
// 4 downloads / 5 pictures / 6 music / 7 videos.
typedef struct { int which; char* out; int cap, ok; } sh_dir_t;

static void sh_dir_run(JNIEnv* env, void* ctx) {
    sh_dir_t* j = (sh_dir_t*)ctx;
    jclass cls = sh_act_class(env);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "sysDir",
                                                  "(I)Ljava/lang/String;") : NULL;
    if (!m) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        return;
    }
    jstring s = (*env)->CallStaticObjectMethod(env, cls, m, (jint)j->which);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); return; }
    if (s) {
        j->out[0] = 0;
        sh_ime_jstr_utf8(env, s, j->out, (size_t)j->cap);
        j->ok = j->out[0] != 0;
        (*env)->DeleteLocalRef(env, s);
    }
}

int egui_cr_android_dir(int which, char* out, int cap) {
    sh_dir_t j = { which, out, cap, 0 };
    sh_jni_run(sh_dir_run, &j);
    return j.ok;
}

// kind: 1 ACTION_OPEN_DOCUMENT / 2 ACTION_CREATE_DOCUMENT /
// 3 ACTION_OPEN_DOCUMENT_TREE / 4 ACTION_OPEN_DOCUMENT with
// EXTRA_ALLOW_MULTIPLE (the picks arrive newline-joined). Returns 1
// when launched; the pick (or cancel) arrives as a nativeSafResult
// record for `seq`.
typedef struct {
    int seq, kind;
    const char* title, *mime, *name;
    int ok;
} sh_saf_t;

static void sh_saf_run(JNIEnv* env, void* ctx) {
    sh_saf_t* j = (sh_saf_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring jt = sh_utf8_to_jstr(env, j->title);
    jstring jm = sh_utf8_to_jstr(env, j->mime);
    jstring jn = sh_utf8_to_jstr(env, j->name);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "safStart",
        "(IILjava/lang/String;Ljava/lang/String;Ljava/lang/String;)V") : NULL;
    if (m && jt && jm)
        (*env)->CallStaticVoidMethod(env, cls, m, (jint)j->seq, (jint)j->kind,
                                     jt, jm, jn);
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    else j->ok = 1;
    if (jt) (*env)->DeleteLocalRef(env, jt);
    if (jm) (*env)->DeleteLocalRef(env, jm);
    if (jn) (*env)->DeleteLocalRef(env, jn);
}

int egui_cr_android_saf_start(int seq, int kind, const char* title,
                              const char* mime, const char* default_name) {
    sh_saf_t j = { seq, kind, title, mime, default_name, 0 };
    sh_jni_run(sh_saf_run, &j);
    return j.ok;
}

// Up to ~64 KB of a content-resolved document as utf8 (malloc'd, free
// with egui_cr_mem_free); NULL when unreadable.
typedef struct { const char* uri; char* out; } sh_read_uri_t;

static void sh_read_uri_run(JNIEnv* env, void* ctx) {
    sh_read_uri_t* j = (sh_read_uri_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ju = sh_utf8_to_jstr(env, j->uri);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "readUriText",
        "(Ljava/lang/String;)Ljava/lang/String;") : NULL;
    if (!m || !ju) { if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env); return; }
    jstring s = (*env)->CallStaticObjectMethod(env, cls, m, ju);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); s = NULL; }
    if (ju) (*env)->DeleteLocalRef(env, ju);
    if (!s) return;
    jsize n = (*env)->GetStringLength(env, s);
    j->out = (char*)malloc((size_t)n * 4 + 1);
    if (j->out) {
        j->out[0] = 0;
        sh_ime_jstr_utf8(env, s, j->out, (size_t)n * 4 + 1);
    }
    (*env)->DeleteLocalRef(env, s);
}

char* egui_cr_android_read_uri_text(const char* uri) {
    sh_read_uri_t j = { uri, NULL };
    sh_jni_run(sh_read_uri_run, &j);
    return j.out;
}

// SystemPorts::Network (EguiCrActivity.netState): connectivity flags —
// 1 Wi-Fi connected / 2 Wi-Fi radio on / 4 online (any network).
// Computed on the UI thread (probeRefresh) and pushed here — the
// render thread reads plain memory. -1 until the first push — the
// port maps that to Unknown rather than Offline.
int egui_cr_android_net_state(void) {
    // Push model: netState() runs on the UI thread inside
    // EguiCrActivity.probeRefresh and lands in sh_pv_net; reading it
    // here is plain memory — no JNI from the render thread / fibers.
    return sh_pv_net;
}

// Router's touch edge-pan gate: 1 while the OS gesture navigation owns
// the side edges (WindowInsets.Type.systemGestures() insets non-zero
// left/right, read in EguiCrActivity.probeRefresh and pushed like the
// other probes). While set, the system's back/forward gesture
// intercepts edge pans — the in-app twin must stay off (it only drew
// its preview UI over the stolen touches; BACK still arrives through
// the Escape arbitration in sokol_app.h).
int egui_cr_android_system_gesture_nav(void) {
    return sh_pv_gesture;
}

// --- SystemPorts::Storage: SAF tree VFS (EguiCrActivity tree* docs) ------
// One static String→String call; malloc'd utf8 (free with
// egui_cr_mem_free), or NULL on failure. `b` NULL selects the 1-arg form.
static char* sh_tree_call_str2(JNIEnv* env, jclass cls, const char* name,
                               jstring a, jstring b) {
    if (!cls) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "tree: no activity class for %s", name);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        return NULL;
    }
    jmethodID m = (*env)->GetStaticMethodID(env, cls, name,
        b ? "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;"
          : "(Ljava/lang/String;)Ljava/lang/String;");
    if (!m) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "tree: java method %s not found", name);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        return NULL;
    }
    jstring s = b ? (*env)->CallStaticObjectMethod(env, cls, m, a, b)
                  : (*env)->CallStaticObjectMethod(env, cls, m, a);
    if ((*env)->ExceptionCheck(env)) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "tree %s: pending java exception:", name);
        (*env)->ExceptionDescribe(env); // stack → stderr → logcat
        (*env)->ExceptionClear(env);
        s = NULL;
    }
    if (!s) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "tree %s: java returned null", name);
        return NULL;
    }
    jsize n = (*env)->GetStringLength(env, s);
    char* out = (char*)malloc((size_t)n * 4 + 1);
    if (out) {
        out[0] = 0;
        sh_ime_jstr_utf8(env, s, out, (size_t)n * 4 + 1);
    }
    (*env)->DeleteLocalRef(env, s);
    return out;
}

// The tree VFS runs on the JNI worker (sh_jni_run): the indexer calls
// it from MVC fibers, and every call passes jstrings — fiber-stack JNI
// transition frames are exactly what CheckJNI/GC cannot walk. One job
// shape covers the 1-2-String static methods returning a String.
typedef struct {
    const char* a, *b;      // caller strings (borrowed)
    const char* mname;      // static method name
    char* out;              // malloc'd result (caller frees)
} sh_tree_str_t;

static void sh_tree_str_run(JNIEnv* env, void* ctx) {
    sh_tree_str_t* j = (sh_tree_str_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ja = j->a ? sh_utf8_to_jstr(env, j->a) : NULL;
    jstring jb = j->b ? sh_utf8_to_jstr(env, j->b) : NULL;
    j->out = (cls && ja && (!j->b || jb))
        ? sh_tree_call_str2(env, cls, j->mname, ja, jb) : NULL;
    if (ja) (*env)->DeleteLocalRef(env, ja);
    if (jb) (*env)->DeleteLocalRef(env, jb);
}

char* egui_cr_android_tree_root(const char* uri) {
    if (!uri) return NULL;
    sh_tree_str_t j = { uri, NULL, "treeRoot", NULL };
    sh_jni_run(sh_tree_str_run, &j);
    return j.out;
}

char* egui_cr_android_tree_stat(const char* uri) {
    if (!uri) return NULL;
    sh_tree_str_t j = { uri, NULL, "treeStat", NULL };
    sh_jni_run(sh_tree_str_run, &j);
    return j.out;
}

char* egui_cr_android_tree_list(const char* uri) {
    if (!uri) return NULL;
    sh_tree_str_t j = { uri, NULL, "treeList", NULL };
    sh_jni_run(sh_tree_str_run, &j);
    return j.out;
}

char* egui_cr_android_tree_rename(const char* uri, const char* name) {
    if (!uri || !name) return NULL;
    sh_tree_str_t j = { uri, name, "treeRename", NULL };
    sh_jni_run(sh_tree_str_run, &j);
    return j.out;
}

// --- SystemPorts::Android.media_images*: MediaStore list + permission gate ----
// The gallery's fast list: ONE indexed query instead of the SAF walk
// (treeList per folder + a FUSE stat per file = seconds on a phone).
// Own job shapes (same section as the tree VFS, no shared state): the
// perm gates follow the camera/mic poll-request pattern, the list call
// takes an int and returns a malloc'd utf8 wire (free with
// egui_cr_mem_free); NULL = no permission / query failed.

typedef struct { int r; } sh_media_perm_t;

static void sh_media_perm_run(JNIEnv* env, void* ctx) {
    sh_media_perm_t* j = (sh_media_perm_t*)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    jmethodID m = (*env)->GetStaticMethodID(env, cls,
        "hasMediaImagesPermission", "()Z");
    if (!m) return;
    j->r = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
}

int egui_cr_media_perm(void) {
    sh_media_perm_t j = { -1 };
    sh_jni_run(sh_media_perm_run, &j);
    return j.r;
}

static void sh_media_perm_req_run(JNIEnv* env, void* ctx) {
    (void)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    jmethodID m = (*env)->GetStaticMethodID(env, cls,
        "requestMediaImagesPermission", "()V");
    if (!m) return;
    (*env)->CallStaticVoidMethod(env, cls, m);
}

void egui_cr_media_perm_request(void) {
    sh_jni_run(sh_media_perm_req_run, NULL);
}

typedef struct { int limit; int sort; char* out; } sh_media_list_t;

static void sh_media_list_run(JNIEnv* env, void* ctx) {
    sh_media_list_t* j = (sh_media_list_t*)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    jmethodID m = (*env)->GetStaticMethodID(env, cls, "mediaImages",
        "(II)Ljava/lang/String;");
    if (!m) return;
    jstring s = (jstring)(*env)->CallStaticObjectMethod(env, cls, m,
        (jint)j->limit, (jint)j->sort);
    if ((*env)->ExceptionCheck(env)) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "mediaImages: pending java exception:");
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        s = NULL;
    }
    if (!s) { j->out = NULL; return; }
    jsize n = (*env)->GetStringLength(env, s);
    char* out = (char*)malloc((size_t)n * 4 + 1);
    if (out) {
        out[0] = 0;
        sh_ime_jstr_utf8(env, s, out, (size_t)n * 4 + 1);
    }
    (*env)->DeleteLocalRef(env, s);
    j->out = out;
}

// sort — Storage::MediaSort value (0 newest, 1 largest, 2 smallest);
// the Java side maps it to the MediaStore ORDER BY.
char* egui_cr_android_media_images(int limit, int sort) {
    sh_media_list_t j = { limit, sort, NULL };
    sh_jni_run(sh_media_list_run, &j);
    return j.out;
}

// Row count of the media index (same selection as the list) — the
// gallery's "shown X of Y". -1 = no permission / query failed.
typedef struct { int r; } sh_media_count_t;

static void sh_media_count_run(JNIEnv* env, void* ctx) {
    sh_media_count_t* j = (sh_media_count_t*)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    jmethodID m = (*env)->GetStaticMethodID(env, cls, "mediaCount", "()I");
    if (!m) return;
    j->r = (int)(*env)->CallStaticIntMethod(env, cls, m);
    if ((*env)->ExceptionCheck(env)) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "mediaCount: pending java exception:");
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        j->r = -1;
    }
}

int egui_cr_android_media_count(void) {
    sh_media_count_t j = { -1 };
    sh_jni_run(sh_media_count_run, &j);
    return j.r;
}

// READ_MEDIA_VIDEO gate (API 33+; on older devices the images gate
// covers video too — the Java side answers for both). Same poll-request
// pair as the images gate; an app that only lists images never calls it.
typedef struct { int r; } sh_media_vperm_t;

static void sh_media_vperm_run(JNIEnv* env, void* ctx) {
    sh_media_vperm_t* j = (sh_media_vperm_t*)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    jmethodID m = (*env)->GetStaticMethodID(env, cls,
        "hasMediaVideoPermission", "()Z");
    if (!m) return;
    j->r = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
}

int egui_cr_media_video_perm(void) {
    sh_media_vperm_t j = { -1 };
    sh_jni_run(sh_media_vperm_run, &j);
    return j.r;
}

static void sh_media_vperm_req_run(JNIEnv* env, void* ctx) {
    (void)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    jmethodID m = (*env)->GetStaticMethodID(env, cls,
        "requestMediaVideoPermission", "()V");
    if (!m) return;
    (*env)->CallStaticVoidMethod(env, cls, m);
}

void egui_cr_media_video_perm_request(void) {
    sh_jni_run(sh_media_vperm_req_run, NULL);
}

// openMediaFd(uri) → a DETACHED read fd for a content uri (-1 =
// refused). The app owns the fd — a file-path player opens
// "/proc/self/fd/<n>" while it lives; closed with close(2) from Crystal
// (Storage#release_playback_path), Java never touches it again.
typedef struct { const char* uri; int fd; } sh_media_fd_t;

static void sh_media_fd_run(JNIEnv* env, void* ctx) {
    sh_media_fd_t* j = (sh_media_fd_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ju = sh_utf8_to_jstr(env, j->uri);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "openMediaFd",
        "(Ljava/lang/String;)I") : NULL;
    if (m && ju) {
        jint fd = (*env)->CallStaticIntMethod(env, cls, m, ju);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); fd = -1; }
        j->fd = (int)fd;
    } else {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }
    if (ju) (*env)->DeleteLocalRef(env, ju);
}

int egui_cr_android_media_fd(const char* uri) {
    sh_media_fd_t j = { uri, -1 };
    sh_jni_run(sh_media_fd_run, &j);
    return j.fd;
}

// mediaThumbnail(uri, w, h, out_len): JPEG bytes of the OS's cached
// miniature (loadThumbnail; malloc'd, free with egui_cr_mem_free);
// NULL = none (not a media uri / provider refused) — the caller falls
// back to the full file read.
typedef struct {
    const char* uri;
    int w, h;
    char* out;
    long long out_len;
} sh_media_thumb_t;

static void sh_media_thumb_run(JNIEnv* env, void* ctx) {
    sh_media_thumb_t* j = (sh_media_thumb_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ju = sh_utf8_to_jstr(env, j->uri);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "mediaThumbnail",
        "(Ljava/lang/String;II)[B") : NULL;
    if (m && ju) {
        jbyteArray arr = (*env)->CallStaticObjectMethod(env, cls, m, ju,
            (jint)j->w, (jint)j->h);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); arr = NULL; }
        if (arr) {
            jsize n = (*env)->GetArrayLength(env, arr);
            j->out = (char*)malloc((size_t)(n > 0 ? n : 1));
            if (j->out) {
                if (n > 0)
                    (*env)->GetByteArrayRegion(env, arr, 0, n, (jbyte*)j->out);
                j->out_len = (long long)n;
            }
            (*env)->DeleteLocalRef(env, arr);
        }
    } else {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }
    if (ju) (*env)->DeleteLocalRef(env, ju);
}

char* egui_cr_android_media_thumbnail(const char* uri, int w, int h,
                                      long long* out_len) {
    if (out_len) *out_len = 0;
    if (!uri) return NULL;
    sh_media_thumb_t j = { uri, w, h, NULL, 0 };
    sh_jni_run(sh_media_thumb_run, &j);
    if (out_len) *out_len = j.out_len;
    return j.out;
}

// treeCreate(parentUri, name, mime): 3-String form — own job shape.
typedef struct { const char* a, *b, *c; char* out; } sh_tree3_t;

static void sh_tree3_run(JNIEnv* env, void* ctx) {
    sh_tree3_t* j = (sh_tree3_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ja = j->a ? sh_utf8_to_jstr(env, j->a) : NULL;
    jstring jb = j->b ? sh_utf8_to_jstr(env, j->b) : NULL;
    jstring jc = j->c ? sh_utf8_to_jstr(env, j->c) : NULL;
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "treeCreate",
        "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;") : NULL;
    if (m && ja && jb && jc) {
        jstring s = (*env)->CallStaticObjectMethod(env, cls, m, ja, jb, jc);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); s = NULL; }
        if (s) {
            jsize n = (*env)->GetStringLength(env, s);
            j->out = (char*)malloc((size_t)n * 4 + 1);
            if (j->out) {
                j->out[0] = 0;
                sh_ime_jstr_utf8(env, s, j->out, (size_t)n * 4 + 1);
            }
            (*env)->DeleteLocalRef(env, s);
        }
    } else {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }
    if (ja) (*env)->DeleteLocalRef(env, ja);
    if (jb) (*env)->DeleteLocalRef(env, jb);
    if (jc) (*env)->DeleteLocalRef(env, jc);
}

char* egui_cr_android_tree_create(const char* parent, const char* name,
                                  const char* mime) {
    if (!parent || !name || !mime) return NULL;
    sh_tree3_t j = { parent, name, mime, NULL };
    sh_jni_run(sh_tree3_run, &j);
    return j.out;
}

// treeDelete(uri): 1 on success.
typedef struct { const char* uri; int ok; } sh_tree_del_t;

static void sh_tree_del_run(JNIEnv* env, void* ctx) {
    sh_tree_del_t* j = (sh_tree_del_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ju = sh_utf8_to_jstr(env, j->uri);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "treeDelete",
        "(Ljava/lang/String;)Z") : NULL;
    if (m && ju)
        j->ok = (*env)->CallStaticBooleanMethod(env, cls, m, ju) ? 1 : 0;
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); j->ok = 0; }
    if (ju) (*env)->DeleteLocalRef(env, ju);
}

int egui_cr_android_tree_delete(const char* uri) {
    if (!uri) return 0;
    sh_tree_del_t j = { uri, 0 };
    sh_jni_run(sh_tree_del_run, &j);
    return j.ok;
}

// treeWrite(uri, bytes, len, append): 1 on success.
typedef struct { const char* uri, *bytes; int len, append, ok; } sh_tree_wr_t;

static void sh_tree_wr_run(JNIEnv* env, void* ctx) {
    sh_tree_wr_t* j = (sh_tree_wr_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ju = sh_utf8_to_jstr(env, j->uri);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "treeWrite",
        "(Ljava/lang/String;[BZ)Z") : NULL;
    if (m && ju) {
        jbyteArray arr = (*env)->NewByteArray(env, (jsize)j->len);
        if (arr) {
            (*env)->SetByteArrayRegion(env, arr, 0, (jsize)j->len, (const jbyte*)j->bytes);
            j->ok = (*env)->CallStaticBooleanMethod(env, cls, m, ju, arr,
                                                    j->append ? JNI_TRUE : JNI_FALSE) ? 1 : 0;
            (*env)->DeleteLocalRef(env, arr);
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); j->ok = 0; }
    if (ju) (*env)->DeleteLocalRef(env, ju);
}

int egui_cr_android_tree_write(const char* uri, const char* bytes, int len,
                               int append) {
    if (!uri || !bytes || len < 0) return 0;
    sh_tree_wr_t j = { uri, bytes, len, append, 0 };
    sh_jni_run(sh_tree_wr_run, &j);
    return j.ok;
}

// treeRead(uri, offset, len, out_len): malloc'd byte buffer of *out_len
// bytes (free with egui_cr_mem_free; *out_len 0 = EOF), NULL = error.
typedef struct {
    const char* uri;
    long long offset;
    int len;
    char* out;
    long long out_len;
} sh_tree_rd_t;

static void sh_tree_rd_run(JNIEnv* env, void* ctx) {
    sh_tree_rd_t* j = (sh_tree_rd_t*)ctx;
    jclass cls = sh_act_class(env);
    jstring ju = sh_utf8_to_jstr(env, j->uri);
    jmethodID m = cls ? (*env)->GetStaticMethodID(env, cls, "treeRead",
        "(Ljava/lang/String;JI)[B") : NULL;
    if (m && ju) {
        jbyteArray arr = (*env)->CallStaticObjectMethod(env, cls, m, ju,
                                                        (jlong)j->offset, (jint)j->len);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); arr = NULL; }
        if (arr) {
            jsize n = (*env)->GetArrayLength(env, arr);
            j->out = (char*)malloc((size_t)(n > 0 ? n : 1));
            if (j->out) {
                if (n > 0)
                    (*env)->GetByteArrayRegion(env, arr, 0, n, (jbyte*)j->out);
                j->out_len = (long long)n;
            }
            (*env)->DeleteLocalRef(env, arr);
        }
    } else {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }
    if (ju) (*env)->DeleteLocalRef(env, ju);
}

char* egui_cr_android_tree_read(const char* uri, long long offset, int len,
                                long long* out_len) {
    if (out_len) *out_len = 0;
    if (!uri || len <= 0) return NULL;
    sh_tree_rd_t j = { uri, offset, len, NULL, 0 };
    sh_jni_run(sh_tree_rd_run, &j);
    if (out_len) *out_len = j.out_len;
    return j.out;
}

// --- Java UI thread → sokol loop thread (results) --------------------------
// SAF results may arrive from the COPY thread (open picks are copied
// into the cache dir in the background — see EguiCrActivity) well after
// the activity resumed, when the loop has parked in its doorbell read.
// Push + wake: the byte makes the loop produce a frame, and that frame's
// sysport pump drains the record (without it the pick sits in the ring
// until the next input event).
JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeSafResult(JNIEnv* env, jclass cls,
                                                   jint seq, jint ok,
                                                   jstring uri) {
    (void)cls;
    egui_sys_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_SYS_SAF;
    rec.seq = (int)seq;
    rec.value = ok ? 1 : 0;
    if (uri) sh_ime_jstr_utf8(env, uri, rec.path, sizeof(rec.path));
    sh_sys_push(&rec);
    sh_wake_a(SH_WAKE_EVENTS);
}

JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeMsgboxResult(JNIEnv* env, jclass cls,
                                                      jint value) {
    (void)env; (void)cls;
    egui_sys_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_SYS_MSGBOX;
    rec.value = value ? 1 : 0;
    sh_sys_push(&rec);
}

// Screen rotation (EguiCrActivity.onConfigurationChanged, UI thread):
// value 1 portrait / 2 landscape — mirrors the Java constant mapping.
JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeOrientationChanged(JNIEnv* env,
                                                           jclass cls,
                                                           jint value) {
    (void)env; (void)cls;
    egui_sys_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_SYS_ORIENT;
    rec.value = value == 2 ? 2 : 1;
    sh_sys_push(&rec);
}

// MobileTray action click (EguiCrTrayService, its own UI thread):
// wake included — the click lands whenever the user feels like it,
// the loop may be parked on the doorbell read.
JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeTrayClick(JNIEnv* env, jclass cls,
                                                   jint id) {
    (void)env; (void)cls;
    egui_sys_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_SYS_TRAY;
    rec.value = (int)id;
    sh_sys_push(&rec);
    sh_wake_a(SH_WAKE_EVENTS);
}

// Alarm fire (EguiCrAlarmService, its UI thread, after the ring FGS is
// up): the delivery can arrive with the loop parked in its doorbell
// read — a freshly woken Doze process included — so push + wake, like
// the tray click. The port id travels in path (EGUI_SYS_ALARM).
JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeAlarmFire(JNIEnv* env, jclass cls,
                                                   jstring id) {
    (void)cls;
    egui_sys_rec_t rec;
    memset(&rec, 0, sizeof(rec));
    rec.type = EGUI_SYS_ALARM;
    if (id) sh_ime_jstr_utf8(env, id, rec.path, sizeof(rec.path));
    sh_sys_push(&rec);
    sh_wake_a(SH_WAKE_EVENTS);
}

JNIEXPORT void JNICALL
Java_com_eguicr_ime_EguiCrActivity_nativeClipboardChanged(JNIEnv* env,
                                                          jclass cls,
                                                          jstring text) {
    (void)cls;
    if (!text) { sh_clip_cache_set(NULL); return; }
    jsize n = (*env)->GetStringLength(env, text);
    char* buf = (char*)malloc((size_t)n * 4 + 1);
    if (!buf) return;
    buf[0] = 0;
    sh_ime_jstr_utf8(env, text, buf, (size_t)n * 4 + 1);
    sh_clip_cache_set(buf);
    free(buf);
}
#endif

// egui_cr_desktop_media_thumbnail(path, w, h, out_len): JPEG bytes of
// the OS's thumbnail for a desktop file (malloc'd, free with
// egui_cr_mem_free); NULL = none (the OS refused / no thumbnail / not a
// desktop build) — the image loader parks the path as :failed and never
// reads the file (a video tile's job is thumbnail-only). The desktop
// twin of egui_cr_android_media_thumbnail: the OS's own cache instead
// of a video decode of our own.
//   macOS  — QuickLook (QLThumbnailGenerator: the Finder cache; a miss
//            is generated through quicklookd and cached). The framework
//            is dlopen'd and its classes looked up BY NAME: the shim is
//            one big object, a hard reference would make every macOS
//            link need -framework QuickLookThumbnailing. JPEG through
//            AppKit. Blocks the calling thread (an image-loader worker)
//            on a semaphore; a 5s wait bounds a stuck quicklookd.
//   Windows — the Shell thumbnail cache (IThumbnailCache: the
//            thumbcache_*.db Explorer fills; a miss is extracted by the
//            shell's own provider and cached), HBITMAP → BGRA through
//            GetDIBits → JPEG through WIC. The COM interfaces are
//            spelled out like the dialog's GUIDs: no uuid.lib, no
//            windowscodecs.lib in the final link.
// Linux/iOS — NULL.
#if defined(_SAPP_MACOS)

#import <objc/message.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>

char* egui_cr_desktop_media_thumbnail(const char* path, int w, int h,
                                      long long* out_len) {
    if (out_len) *out_len = 0;
    if (!path || !*path) return NULL;
    // The framework is not linked (one big shim object): load it before
    // the class lookup, or NSClassFromString finds nothing (0 ms, nil).
    static int loaded = 0;
    if (!loaded) {
        loaded = 1;
        if (!dlopen("/System/Library/Frameworks/QuickLookThumbnailing.framework/QuickLookThumbnailing",
                    RTLD_LAZY | RTLD_LOCAL))
            return NULL;
    }
    Class gen_cls = NSClassFromString(@"QLThumbnailGenerator");
    Class req_cls = NSClassFromString(@"QLThumbnailGenerationRequest");
    if (!gen_cls || !req_cls) return NULL;
    @autoreleasepool {
        @try {
            id gen = ((id (*)(id, SEL))objc_msgSend)(
                gen_cls, sel_registerName("sharedGenerator"));
            NSURL* url = [NSURL fileURLWithPath:
                [NSString stringWithUTF8String:path]];
            CGSize size = CGSizeMake((double)w, (double)h);
            // Thumbnail only (1 << 2): no file-type icon fallback — a
            // nil representation means "no frame", the tile keeps its glyph.
            id req = ((id (*)(id, SEL, id, CGSize, CGFloat, NSUInteger))objc_msgSend)(
                [req_cls alloc],
                sel_registerName("initWithFileAtURL:size:scale:representationTypes:"),
                url, size, (CGFloat)1.0, (NSUInteger)(1 << 2));
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block CGImageRef img = NULL;
            ((void (*)(id, SEL, id, void*))objc_msgSend)(
                gen, sel_registerName("generateBestRepresentationForRequest:completionHandler:"),
                req,
                ^(id rep, NSError* err) {
                    if (rep)
                        img = ((CGImageRef (*)(id, SEL))objc_msgSend)(
                            rep, sel_registerName("CGImage"));
                    if (img) CFRetain(img); // outlives the representation
                    dispatch_semaphore_signal(sem);
                });
            long r = dispatch_semaphore_wait(sem,
                dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            dispatch_release(sem);
            [req release];
            if (r != 0 || !img) return NULL;
            NSBitmapImageRep* brep =
                [[NSBitmapImageRep alloc] initWithCGImage:img];
            CFRelease(img);
            if (!brep) return NULL;
            NSData* jpeg = [brep representationUsingType:NSBitmapImageFileTypeJPEG
                properties:@{NSImageCompressionFactor: @0.9}];
            [brep release];
            if (!jpeg || ![jpeg length]) return NULL;
            char* out = (char*)malloc([jpeg length]);
            if (out) {
                memcpy(out, [jpeg bytes], [jpeg length]);
                if (out_len) *out_len = (long long)[jpeg length];
            }
            return out;
        } @catch (NSException* e) {
            return NULL;
        }
    }
}

#elif defined(_WIN32)

// COM + the shell item first: the LEAN windows.h from sokol_app.h above
// keeps IShellItem/SHCreateItemFromParsingName out (mingw ships the
// pre-split shobjidl.h umbrella, MSVC the _core one — same pair as the
// file-dialog section below).
#ifndef __MINGW32__
#include <shobjidl_core.h>
#else
#include <shobjidl.h>
#endif

// IThumbnailCache / ISharedBitmap (thumbcache.h's Vista layout — the
// first two / five methods are all a caller needs; Windows 7 appends
// behind them, never in front).
typedef enum sh_WTS_FLAGS {
    SH_WTS_EXTRACT = 0x0 // extract through the shell when not cached, cache it
} sh_WTS_FLAGS;
typedef struct { BYTE rgbKey[16]; } sh_WTS_THUMBNAILID;
typedef struct sh_IThumbnailCacheVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void* This, REFIID riid, void** ppv);
    ULONG (STDMETHODCALLTYPE *AddRef)(void* This);
    ULONG (STDMETHODCALLTYPE *Release)(void* This);
    HRESULT (STDMETHODCALLTYPE *GetThumbnail)(void* This, IShellItem* item,
        UINT size, sh_WTS_FLAGS flags, void** bitmap, int* out_flags,
        sh_WTS_THUMBNAILID* id);
    HRESULT (STDMETHODCALLTYPE *GetThumbnailByID)(void* This,
        sh_WTS_THUMBNAILID id, UINT size, void** bitmap, int* out_flags);
} sh_IThumbnailCacheVtbl;
typedef struct { sh_IThumbnailCacheVtbl* lpVtbl; } sh_IThumbnailCache;
typedef struct sh_ISharedBitmapVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void* This, REFIID riid, void** ppv);
    ULONG (STDMETHODCALLTYPE *AddRef)(void* This);
    ULONG (STDMETHODCALLTYPE *Release)(void* This);
    // The cache's own handle: read-only, NOT ours to DeleteObject.
    HRESULT (STDMETHODCALLTYPE *GetSharedBitmap)(void* This, HBITMAP* phbm);
} sh_ISharedBitmapVtbl;
typedef struct { sh_ISharedBitmapVtbl* lpVtbl; } sh_ISharedBitmap;

static const CLSID sh_CLSID_ThumbnailCache =
    {0x50ef4544,0xac9f,0x4a8e,{0xb2,0x1b,0x8a,0x26,0x18,0x0d,0xb1,0x3f}};
static const IID sh_IID_IThumbnailCache =
    {0xf676c15d,0x596a,0x4ce2,{0x82,0x34,0x33,0x99,0x6f,0x44,0x5d,0xb1}};
// also used by the file-dialog section below — single definition, the
// earliest of the two Windows COM sections
static const IID sh_IID_IShellItem =
    {0x43826d1e,0xe718,0x42ee,{0xbc,0x55,0xa1,0xe2,0x61,0xc3,0x7b,0xfe}};
static const CLSID sh_CLSID_WICImagingFactory =
    {0xcacaf262,0x9370,0x4615,{0xa1,0x3b,0x9f,0x55,0x39,0xda,0x4c,0x0a}};
static const IID sh_IID_IWICImagingFactory =
    {0xec5ec8a9,0xc395,0x4314,{0x9c,0x77,0x54,0xd7,0xa9,0x35,0xff,0x70}};
static const GUID sh_GUID_ContainerFormatJpeg =
    {0x19e4a5aa,0x5662,0x4fc5,{0xa0,0xc0,0x17,0x58,0x02,0x8e,0x10,0x57}};
static const GUID sh_GUID_WICPixelFormat32bppBGRA =
    {0x6fddc324,0x4e03,0x4bfe,{0xb1,0x85,0x3d,0x77,0x76,0x8d,0xc9,0x0f}};
static const GUID sh_GUID_WICPixelFormat24bppBGR =
    {0x6fddc324,0x4e03,0x4bfe,{0xb1,0x85,0x3d,0x77,0x76,0x8d,0xc9,0x0c}};

#include <wincodec.h>

// BGRA (top-down, opaque) → JPEG bytes in a HGLOBAL stream.
static char* sh_wic_jpeg_bgra(const BYTE* px, UINT w, UINT h, long long* out_len) {
    IWICImagingFactory* fac = NULL;
    IStream* stm = NULL;
    IWICBitmapEncoder* enc = NULL;
    IWICBitmapFrameEncode* frame = NULL;
    char* out = NULL;
    if (FAILED(CoCreateInstance(&sh_CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                                &sh_IID_IWICImagingFactory, (void**)&fac)) || !fac) goto done;
    if (FAILED(CreateStreamOnHGlobal(NULL, TRUE, &stm)) || !stm) goto done;
    if (FAILED(fac->lpVtbl->CreateEncoder(fac, &sh_GUID_ContainerFormatJpeg, NULL, &enc)) || !enc) goto done;
    if (FAILED(enc->lpVtbl->Initialize(enc, stm, WICBitmapEncoderNoCache))) goto done;
    if (FAILED(enc->lpVtbl->CreateNewFrame(enc, &frame, NULL)) || !frame) goto done;
    if (FAILED(frame->lpVtbl->Initialize(frame, NULL))) goto done;
    if (FAILED(frame->lpVtbl->SetSize(frame, w, h))) goto done;
    WICPixelFormatGUID fmt = sh_GUID_WICPixelFormat32bppBGRA;
    frame->lpVtbl->SetPixelFormat(frame, &fmt); // may be swapped for one the encoder takes
    // IsEqualGUID takes GUID pointers in C mode (the SDK macro is a
    // plain memcmp(rguid1, rguid2, ...) over REFGUIDs)
    if (IsEqualGUID(&fmt, &sh_GUID_WICPixelFormat32bppBGRA)) {
        if (FAILED(frame->lpVtbl->WritePixels(frame, h, w * 4, w * h * 4, (BYTE*)px))) goto done;
    } else if (IsEqualGUID(&fmt, &sh_GUID_WICPixelFormat24bppBGR)) {
        BYTE* bgr = (BYTE*)malloc((size_t)w * h * 3);
        if (!bgr) goto done;
        for (UINT i = 0; i < w * h; i++) {
            bgr[i * 3 + 0] = px[i * 4 + 0];
            bgr[i * 3 + 1] = px[i * 4 + 1];
            bgr[i * 3 + 2] = px[i * 4 + 2];
        }
        HRESULT hr = frame->lpVtbl->WritePixels(frame, h, w * 3, w * h * 3, bgr);
        free(bgr);
        if (FAILED(hr)) goto done;
    } else {
        goto done;
    }
    if (FAILED(frame->lpVtbl->Commit(frame))) goto done;
    if (FAILED(enc->lpVtbl->Commit(enc))) goto done;
    HGLOBAL hg = NULL;
    if (FAILED(GetHGlobalFromStream(stm, &hg)) || !hg) goto done;
    SIZE_T n = GlobalSize(hg);
    void* p = n ? GlobalLock(hg) : NULL;
    if (p) {
        out = (char*)malloc(n);
        if (out) {
            memcpy(out, p, n);
            if (out_len) *out_len = (long long)n;
        }
        GlobalUnlock(hg);
    }
done:
    if (frame) frame->lpVtbl->Release(frame);
    if (enc) enc->lpVtbl->Release(enc);
    if (stm) stm->lpVtbl->Release(stm);
    if (fac) fac->lpVtbl->Release(fac);
    return out;
}

char* egui_cr_desktop_media_thumbnail(const char* path, int w, int h,
                                      long long* out_len) {
    if (out_len) *out_len = 0;
    if (!path || !*path || w <= 0 || h <= 0) return NULL;
    int wl = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
    if (wl <= 0) return NULL;
    wchar_t* wpath = (wchar_t*)malloc((size_t)wl * sizeof(wchar_t));
    if (!wpath) return NULL;
    MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, wl);
    // The caller is an image-loader worker: nothing initialized COM on
    // it yet. MTA (no hidden window); S_FALSE = already up, balanced
    // the same way; RPC_E_CHANGED_MODE = the thread is STA — leave it be.
    HRESULT hr_init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    IShellItem* item = NULL;
    sh_IThumbnailCache* cache = NULL;
    sh_ISharedBitmap* sb = NULL;
    HBITMAP hbmp = NULL;
    BYTE* px = NULL;
    HDC hdc = NULL;
    char* out = NULL;
    if (FAILED(SHCreateItemFromParsingName(wpath, NULL, &sh_IID_IShellItem, (void**)&item)) || !item) goto done;
    if (FAILED(CoCreateInstance(&sh_CLSID_ThumbnailCache, NULL, CLSCTX_INPROC_SERVER,
                                &sh_IID_IThumbnailCache, (void**)&cache)) || !cache) goto done;
    {
        sh_WTS_THUMBNAILID tid;
        int cf = 0;
        if (FAILED(cache->lpVtbl->GetThumbnail(cache, item, (UINT)w, SH_WTS_EXTRACT,
                                               (void**)&sb, &cf, &tid)) || !sb) goto done;
    }
    if (FAILED(sb->lpVtbl->GetSharedBitmap(sb, &hbmp)) || !hbmp) goto done;
    {
        BITMAP bm;
        if (!GetObject(hbmp, sizeof(bm), &bm) || bm.bmWidth <= 0 || bm.bmHeight <= 0) goto done;
        UINT bw = (UINT)bm.bmWidth, bh = (UINT)bm.bmHeight;
        BITMAPINFO bi;
        ZeroMemory(&bi, sizeof(bi));
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bi.bmiHeader.biWidth = (LONG)bw;
        bi.bmiHeader.biHeight = -(LONG)bh; // top-down: row 0 first
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        px = (BYTE*)malloc((size_t)bw * bh * 4);
        hdc = CreateCompatibleDC(NULL);
        if (!px || !hdc) goto done;
        if (GetDIBits(hdc, hbmp, 0, bh, px, &bi, DIB_RGB_COLORS) != bh) goto done;
        // A thumbnail is opaque RGB; a 24-bpp source leaves alpha at 0 —
        // force it, JPEG drops the channel anyway.
        for (UINT i = 3; i < bw * bh * 4; i += 4) px[i] = 0xFF;
        out = sh_wic_jpeg_bgra(px, bw, bh, out_len);
    }
done:
    if (hdc) DeleteDC(hdc);
    free(px);
    if (sb) sb->lpVtbl->Release(sb);
    if (cache) cache->lpVtbl->Release(cache);
    if (item) item->lpVtbl->Release(item);
    if (SUCCEEDED(hr_init)) CoUninitialize();
    free(wpath);
    return out;
}

#else

char* egui_cr_desktop_media_thumbnail(const char* path, int w, int h,
                                      long long* out_len) {
    (void)path; (void)w; (void)h;
    if (out_len) *out_len = 0;
    return NULL;
}

#endif

static cr_init_cb   g_init;
static cr_frame_cb  g_frame;
static cr_cleanup_cb g_cleanup;
// Set when sokol_gfx is shut down (render-thread / legacy cleanup):
// texture and atlas entry points no-op past this — Crystal-side
// finalizers may run after (GC at exit) and must not touch dead pools.
static int g_sg_down;
static cr_event_cb  g_event;

// from egui_cr_sapp_run: strip the system window chrome in init_cb,
// before the first frame paints (custom title bar apps draw their own).
static int g_borderless;
// from egui_cr_run_native_titlebar / egui_cr_sapp_run decorations mode
// 2 (macOS): apply the "authored app" chrome — invisible titlebar over
// full-size content, native traffic lights and edge resize kept — in
// init_cb, before the first frame paints. See egui_cr_set_decorations.
static int g_native_titlebar;
// from egui_cr_sapp_run: make the window per-pixel transparent (the
// swapchain alpha becomes the window alpha — splash screens, custom
// chrome).
static int g_transparent;
// from egui_cr_sapp_run/egui_cr_start: MSAA sample count for the
// swapchain (0/1 = off, 4 = the classic default). Memory-heavy on
// HighDPI (each sample multiplies the framebuffer), so apps can trade
// edge smoothness for a ~100 MB smaller footprint.
static int g_msaa = 1;
#if defined(SOKOL_METAL)
// Metal-only: swap_interval was 0 (vsync off / EGUI_NOVSYNC) and got
// clamped to 1 — the desc routes the "uncapped" intent into the Metal
// layer's displaySyncEnabled instead (see egui_cr_sapp_run).
static bool g_mtl_no_vsync;
#endif

// New-frame counter: sg_commits that drew FRESH data — a fresh packet
// on the detached path (R replayed a packet A just published), a live
// app paint on the direct path. The second buffer-refresh replay, the
// 1 s unfocused-cadence replay and the boot clear passes draw the SAME
// content and don't count. This is FRAME_OVERLAY's big number: it
// answers "how many frames of new content did sokol draw". Callers arm
// the flag before the draw's commit path; sh_draw_note consumes it.
static unsigned long long g_new_count;
static int g_new_frame;
static void sh_new_frame_arm(int v) { g_new_frame = v; }
static void sh_draw_note(void) {
    if (g_new_frame) g_new_count++;
    g_new_frame = 0;
}

// ---- runtime frame pacing (floating_fps.md) -------------------------------------
// Runtime swap-interval ("frame divisor") + monitor refresh-rate query.
// The divisor divides the monitor refresh (2 = half rate) and applies
// live where the platform allows: the Metal display link re-rates
// immediately, D3D11 re-reads the interval at every Present, GLX takes
// the setter directly; WGL/EGL consume it at context (re)creation and
// Vulkan at swapchain creation (a true mid-session change on the
// detached Linux/Win32 render thread would need a routed packet — out
// of scope here). EGUI_FPS_DIVISOR=N seeds it at start, same pattern
// as EGUI_MSAA above.

// Platform re-apply after the sokol global changed. Runs on the
// calling thread — on macOS legacy that IS the AppKit main thread; on
// Linux/Win32 legacy (EGUI_RENDER_THREAD=0) it is the GL thread too.
static void sh_frame_divisor_apply(int n) {
#if defined(_SAPP_MACOS) && defined(SOKOL_METAL)
    // The live display link: preferredFrameRateRange = refresh / n.
    // Paused links re-rate on the next start (see the sokol patch).
    if (_sapp.mtl.display_link != nil) {
        const NSInteger max_fps = _sapp_macos_max_fps();
        const float preferred_fps = max_fps / n;
        const CAFrameRateRange frame_rate_range = { preferred_fps, preferred_fps, preferred_fps };
        _sapp.mtl.display_link.preferredFrameRateRange = frame_rate_range;
    }
#elif defined(_SAPP_MACOS) && defined(SOKOL_GLCORE)
    // NSOpenGLContext swap interval is ignored since macOS 13 — best
    // effort; the GL timer path keeps its own cadence regardless.
    if (_sapp.macos.view != nil) {
        NSOpenGLContext* ctx = [_sapp.macos.view openGLContext];
        if (ctx != nil) {
            GLint interval = n;
            [ctx setValues:&interval forParameter:NSOpenGLContextParameterSwapInterval];
        }
    }
#elif defined(_SAPP_GLX)
    // glXSwapIntervalEXT takes the drawable explicitly — no current
    // context needed, safe from any thread with the X display up.
    if (_sapp.x11.display) _sapp_glx_swapinterval(n);
#elif defined(_SAPP_EGL)
    (void)n; // consumed at context (re)creation (see the sokol patch)
#elif defined(_SAPP_WGL)
    (void)n; // consumed at context (re)creation (see the sokol patch)
#else
    (void)n; // D3D11 and the iOS display links re-read the global per frame
#endif
}

void egui_cr_set_frame_divisor(int n) {
    if (n < 1) n = 1;
    if (n > 60) n = 60; // sanity cap: 1 fps would be a different feature
    _sapp_egui_rt_interval = n;
    sh_frame_divisor_apply(n);
}

// Monitor refresh rate in Hz; 60 when the platform can't tell (or the
// mode reports 0/1 — some drivers do for variable refresh).
// Android: MEASURED, from the Choreographer tick cadence — the R
// thread's frame_cb entries (sh_rr_tick, called unconditionally at the
// top of sh_rt_frame_cb: the choreographer callback re-posts itself,
// so ticks keep arriving at the display's CURRENT rate even while the
// idle gate skips swaps). The A loop's fixed-timestep grid keys off
// this number (sokol.cr FrameBench.grid_dt); the old hardcoded 60 ran
// the produce grid at half the display's 120 Hz — content updated
// every 2nd refresh with a drifting produce phase, reading on screen
// as trembling scroll while every average stayed green. Measuring the
// tick interval also tracks MIUI's DynamicFPS idle/active switches
// (60↔120) with no Java: the grid ends up locked to exactly what the
// display is actually doing this second. 0 until 16 samples warm up
// (→ the 60 fallback); intervals > 50 ms (pause/resume gaps) are
// excluded, the median over the last 33 resists short stalls.
static atomic_int sh_rr_hz = 0;
int egui_cr_refresh_rate(void) {
#if defined(__ANDROID__)
    int hz = atomic_load(&sh_rr_hz);
    return (hz >= 30 && hz <= 500) ? hz : 60;
#elif defined(_SAPP_MACOS)
    const NSInteger fps = _sapp_macos_max_fps();
    return fps > 1 ? (int)fps : 60;
#elif defined(_WIN32)
    DEVMODEW dm;
    memset(&dm, 0, sizeof(dm));
    dm.dmSize = sizeof(dm);
    if (EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &dm) &&
        (dm.dmFields & DM_DISPLAYFREQUENCY) && dm.dmDisplayFrequency > 1) {
        return (int)dm.dmDisplayFrequency;
    }
    return 60;
#elif defined(__linux__) && !defined(__ANDROID__)
    // X11 Xrandr via dlopen — no hard -lXrandr dependency (and no
    // Xrandr headers in this TU); Wayland returns the 60 fallback.
    void* xrr = dlopen("libXrandr.so.2", RTLD_LAZY | RTLD_LOCAL);
    if (!xrr) xrr = dlopen("libXrandr.so", RTLD_LAZY | RTLD_LOCAL);
    if (xrr && _sapp.x11.display) {
        typedef void* (*xrr_get_info_t)(void*, unsigned long);
        typedef short (*xrr_rate_t)(void*);
        typedef void (*xrr_free_t)(void*);
        xrr_get_info_t get_info = (xrr_get_info_t)dlsym(xrr, "XRRGetScreenInfo");
        xrr_rate_t rate = (xrr_rate_t)dlsym(xrr, "XRRConfigCurrentRate");
        xrr_free_t free_info = (xrr_free_t)dlsym(xrr, "XRRFreeScreenConfigInfo");
        if (get_info && rate && free_info) {
            void* cfg = get_info(_sapp.x11.display,
                                 (unsigned long)DefaultRootWindow(_sapp.x11.display));
            if (cfg) {
                const short r = rate(cfg);
                free_info(cfg);
                if (r > 1) return (int)r;
            }
        }
    }
    return 60;
#else
    return 60;
#endif
}

// EGUI_FPS_DIVISOR=N (>=1): runtime divisor seeded before the loop
// starts — live experiments without touching app code, same pattern
// as EGUI_MSAA / EGUI_NOVSYNC.
static void sh_env_divisor(void) {
    const char* env = getenv("EGUI_FPS_DIVISOR");
    if (env && *env) {
        char* end = NULL;
        long v = strtol(env, &end, 10);
        if (end != env && v >= 1) egui_cr_set_frame_divisor((int)v);
    }
}

// The msaa parameter arrives from Crystal as a sample count (Bool was
// normalized there: true → 4, false → 0). EGUI_MSAA overrides it for
// live experiments (EGUI_MSAA=0/2/4/8/16 crystal run examples/…), the
// same pattern as EGUI_NOVSYNC. Values outside [0,16] clamp; the
// transparent-window paths force single-sample regardless (see the
// sample_count comments below).
static int sh_msaa_resolve(int msaa) {
    const char* env = getenv("EGUI_MSAA");
    if (env && *env) {
        char* end = NULL;
        long v = strtol(env, &end, 10);
        if (end != env) {
            if (v < 0) v = 0;
            if (v > 16) v = 16;
            msaa = (int)v;
        }
    }
    return msaa;
}

// The default swapchain format is DEPTH_STENCIL (stencil carries the
// rounded content clip, egui_cr_clip_mask; transparent windows keep
// depth-only — the scarce ARGB fbconfigs must not gain a stencil
// constraint). EGUI_DEPTH=none|depth overrides the non-transparent
// default for live memory experiments (memory_optimization.md step 1:
// eframe/glutin requests depth_buffer=0/stencil_buffer=0 — measure what
// the depth+stencil attachments actually cost before changing any
// default). Both overrides degrade gracefully: the stencil clip falls
// back to the plain rect scissor (sh_stencil_ok), and sokol_gl's 2D
// pipelines run depth-ALWAYS/no-write with format NONE.
static sapp_pixel_format sh_depth_resolve(int transparent) {
    if (transparent) return SAPP_PIXELFORMAT_DEPTH;
    const char* env = getenv("EGUI_DEPTH");
    if (env && *env) {
        if (0 == strcmp(env, "none")) return SAPP_PIXELFORMAT_NONE;
        if (0 == strcmp(env, "depth")) return SAPP_PIXELFORMAT_DEPTH;
    }
    return SAPP_PIXELFORMAT_DEPTH_STENCIL;
}

// Detached-render-loop routing (see the section at the end of this
// file): on Linux, Win32 and macOS, paint/texture/window entry points
// called off the render thread are forwarded to the packet builder /
// command mailbox. Everywhere else (and before egui_cr_start)
// everything runs direct.
// The detached-path entry points are declared unconditionally: the
// routing prologues below call them on every platform, but on non-
// detached ones sh_run_direct() always succeeds so the stubs
// at the bottom of this block are never reached.
typedef enum {
    SH_TEX_CREATE, SH_TEX_UPDATE, SH_TEX_DESTROY, SH_TEX_VIDEOFRAME,
    SH_TEX_VIDEODX
} sh_texop_kind;
static int sh_run_direct(void);
// SDF deferred-interleave state (defined with the SDF section below;
// begin/end_pass and the sdf entry points drive it)
static void sh_sdf_reset(void);
#if defined(SH_VIDEO_UPLOAD)
// VideoToolbox plane flush / Metal zero-copy wrap (defined with the video
// section; called from egui_cr_begin_pass — before it, in file order)
static void sh_video_flush(void);
#endif
static void sh_sdf_stash(int apply_clip, float cx, float cy, float cw,
                         float ch, const float* inst, int count, int copy,
                         int stencil, uint32_t view);
static void sh_sdf_frame(float w_pts, float h_pts);
// The kawase blur chain phase (kind-4 segments): runs every stashed
// chain with NO pass open — before the frame's swapchain pass begins
// (detached: sh_replay; legacy: egui_cr_end_pass suspends the frame
// pass around it). See the blur section for why the swapchain pass
// must never be suspended on Metal. Vulkan has no blur pipeline —
// the stubs keep the call sites compiling (segments stay sharp).
#if !defined(SOKOL_VULKAN)
static void sh_blur_chains_run(float w_pts, float h_pts);
static int sh_blur_pending(void);
#else
static void sh_blur_chains_run(float w_pts, float h_pts) { (void)w_pts; (void)h_pts; }
static int sh_blur_pending(void) { return 0; }
#endif
// one-shot --screenshot readback (defined with the SDF section below)
static void sh_screenshot_try(int w, int h);
// pixels-per-point scale. Detached platforms: set from Crystal via
// egui_cr_set_ppp every produced frame. Direct path (macOS): set_ppp is
// never called, so egui_cr_begin_pass refreshes it from sapp_dpi_scale()
// instead — sh_draw_mesh3d divides by it to restore the 2D ortho after a
// 3D draw, and a stale 0 made that matrix NaN (every 2D draw after the
// first mesh3d in a frame silently vanished; macOS-only bug).
static float g_pkt_ppp;
// EGUI_PRESENT_LOG instrumentation: the A side stamps every produced
// frame with an app-chosen marker (the scroll offset being measured);
// the stamp rides the packet to the render thread, which logs
// (tick time, stamp) per present tick — the visible staircase, seen
// from the screen side. Plain double: a single A thread writes it.
static double g_pkt_stamp;
void egui_cr_pkt_stamp_set(double v) { g_pkt_stamp = v; }
static void egui_cr_pkt_pipe(int kind);
static void egui_cr_pkt_pipe_pop(void);
static void egui_cr_pkt_xform(const float* m);
static void egui_cr_pkt_xform_pop(void);
static void sh_texop_queue(sh_texop_kind kind, uint32_t id, int w, int h,
                           int stream, const void* data, size_t size,
                           int r8);
#if defined(SH_VIDEO_DXZC)
// D3D11 + WGL_NV_DX_interop2 probe (render thread; defined with the
// video section) — sh_init_cb probes before any A-side open can ask.
static void sh_dxi_ensure(void);
static int sh_dxi_wait_probe(void);
#endif
static uint32_t sh_tex_make_detached(int w, int h, const void* rgba8,
                                     int stream, int r8);
// packet builder API (see the detached section)
static void egui_cr_pkt_begin(int fb_w, int fb_h);
static void egui_cr_pkt_publish(void);
static void egui_cr_pkt_scissor(float x, float y, float w, float h);
static void egui_cr_pkt_tex(uint32_t id, int nearest);
static void egui_cr_pkt_tex_on(void);
static void egui_cr_pkt_tex_off(void);
static void egui_cr_pkt_begin_quads(void);
static void egui_cr_pkt_end_quads(void);
static void egui_cr_pkt_v(float x, float y, unsigned r, unsigned g,
                          unsigned b, unsigned a);
static void egui_cr_pkt_vt(float x, float y, float u, float v, unsigned r,
                           unsigned g, unsigned b, unsigned a);
static void egui_cr_pkt_mesh3d(const float* mvp, int blend, int prim,
                               int x, int y, int w, int h, int count,
                               const unsigned char* verts);
static void egui_cr_pkt_shader(uint32_t id, float x, float y, float w,
                               float h, float cx, float cy, float cw,
                               float ch, const float* u, int ucount);
static void egui_cr_pkt_sdf(uint32_t view, const float* clip4,
                            const float* instances, int count,
                            int stencil);
static void egui_cr_pkt_text(uint32_t view_id, const float* v, int count,
                             int stencil);
static void sh_text_run(uint32_t view_id, const float* v, int count,
                        int stencil);
static void egui_cr_pkt_clip_mask(float x, float y, float w, float h,
                                  float rtl, float rtr, float rbr,
                                  float rbl, float ppp);
static void egui_cr_pkt_clip_unmask(float x, float y, float w, float h,
                                    float ppp);
// composited-scroll bracket (plans/COMPOSITED_SCROLL.md): opens a
// scroll-layer span in the opstream and registers its descriptor (the
// render thread replays the span under a live translate, re-clipping
// to the fixed `w*` window)
void egui_cr_pkt_scroll_begin(uint64_t id, float wx, float wy,
                              float ww, float wh, float ox, float oy,
                              float mx, float my, float band_x,
                              float band_y, float speed, float z,
                              int vertical, int horizontal,
                              float cw, float ch, unsigned gen,
                              int texture);
void egui_cr_pkt_scroll_end(void);
// A non-composited scroll sink under this packet's layers (rect in
// points, layer z): the render thread forwards wheel events over it
// to A instead of consuming them for a scroll layer.
void egui_cr_pkt_blocker(float x, float y, float w, float h, float z,
                         int can_v, int can_h);
// The applied offsets R holds for `n` ids (points). Per-index fill:
// NAN in both components when that id has no live gesture (A's own
// offset leads). Returns the number of live ones.
int egui_cr_scroll_offsets(const uint64_t* ids, double* offs, int n);
// Clear-on-read: R applied a scroll delta A has not adopted yet.
int egui_cr_scroll_dirty(void);
#if defined(_SAPP_LINUX) || defined(_SAPP_WIN32) || defined(_SAPP_MACOS) || \
    defined(_SAPP_IOS) || defined(_SAPP_ANDROID)
#if defined(_SAPP_MACOS) || defined(_SAPP_IOS) || defined(_SAPP_ANDROID)
// macOS/iOS/Android inverted loop: the OS UI framework keeps the main
// thread (AppKit's display link / UIKit's CADisplayLink tick) — or, on
// Android, the ANativeActivity C loop is already running on its own
// thread — and that thread plays the R role: the callbacks the render
// thread installs on Linux/Win32 (defined near the end of this file)
// are installed on the C loop's thread instead (egui_cr_sapp_run's
// detached branch / the static desc's mode flag). Forward decls so the
// branches above their definitions compile; sh_wake_a is the doorbell
// writer, sh_mac_pinch the detached-aware trackpad-pinch emitter (both
// defined with the doorbell/ring section).
static void sh_rt_init_cb(void);
static void sh_rt_frame_cb(void);
static void sh_rt_event_cb(const sapp_event* ev);
static void sh_rt_cleanup_cb(void);
static void sh_wake_a(unsigned char tag);
#if !defined(SH_IOS)
static void sh_mac_pinch(float factor);
#endif
// Detached state the sapp_run branch touches. The real definitions with
// initializers live in the detached section below — same types on this
// arm (sh_atom_i = _Atomic int), the later definitions supersede these
// tentative ones.
static int sh_detached(void);
static void sh_ai_store(_Atomic int* v, int x);
static _Atomic int g_app_dead;
static _Thread_local int sh_on_render_thread;
#endif
// window-management forwarding (command mailbox wrappers, defined in the
// detached section; called from the routing prologues below)
static void sh_post_window_size(int w, int h);
static void sh_post_window_center(void);
static void sh_post_window_position(int x, int y);
static void sh_post_decorations(int decorated);
static void sh_post_window_opacity(float opacity);
static void sh_post_window_minimize(void);
static void sh_post_window_maximize(void);
static void sh_post_window_restore(void);
static void sh_post_window_focus(void);
static void sh_post_window_hide(void);
static void sh_post_window_show(void);
static void sh_post_screen_size(int* w, int* h);
static int sh_post_window_position_get(int* x, int* y);
static int sh_post_window_size_get(int* w, int* h);
static void sh_post_drag_start(void);
static void sh_post_resize_start(int dir);
static void sh_post_window_shape(const unsigned char* mask, int w, int h);
static void sh_post_cursor(const char* name);
static void sh_post_cursor_image(const unsigned char* rgba, int w, int h,
                                 int hx, int hy);
static void sh_post_clear_color(void);
#else
static int sh_run_direct(void) { return 1; }
// no-op stubs for the detached-path entry points declared above — never
// reached (sh_run_direct() always succeeds), they only let the routing
// prologues compile on non-detached platforms
static void egui_cr_pkt_begin(int fb_w, int fb_h) { (void)fb_w; (void)fb_h; }
static void egui_cr_pkt_publish(void) {}
static void egui_cr_pkt_scissor(float x, float y, float w, float h) {
    (void)x; (void)y; (void)w; (void)h;
}
static void egui_cr_pkt_tex(uint32_t id, int nearest) { (void)id; (void)nearest; }
static void egui_cr_pkt_tex_on(void) {}
static void egui_cr_pkt_tex_off(void) {}
static void egui_cr_pkt_begin_quads(void) {}
static void egui_cr_pkt_end_quads(void) {}
static void egui_cr_pkt_v(float x, float y, unsigned r, unsigned g,
                          unsigned b, unsigned a) {
    (void)x; (void)y; (void)r; (void)g; (void)b; (void)a;
}
static void egui_cr_pkt_vt(float x, float y, float u, float v, unsigned r,
                           unsigned g, unsigned b, unsigned a) {
    (void)x; (void)y; (void)u; (void)v; (void)r; (void)g; (void)b; (void)a;
}
static void egui_cr_pkt_mesh3d(const float* mvp, int blend, int prim,
                               int x, int y, int w, int h, int count,
                               const unsigned char* verts) {
    (void)mvp; (void)blend; (void)prim; (void)x; (void)y; (void)w; (void)h;
    (void)count; (void)verts;
}
static void egui_cr_pkt_shader(uint32_t id, float x, float y, float w,
                               float h, float cx, float cy, float cw,
                               float ch, const float* u, int ucount) {
    (void)id; (void)x; (void)y; (void)w; (void)h; (void)cx; (void)cy;
    (void)cw; (void)ch; (void)u; (void)ucount;
}
static void egui_cr_pkt_sdf(uint32_t view, const float* clip4,
                            const float* instances, int count,
                            int stencil) {
    (void)view; (void)clip4; (void)instances; (void)count; (void)stencil;
}
static void egui_cr_pkt_clip_mask(float x, float y, float w, float h,
                                  float rtl, float rtr, float rbr,
                                  float rbl, float ppp) {
    (void)x; (void)y; (void)w; (void)h; (void)rtl; (void)rtr; (void)rbr;
    (void)rbl; (void)ppp;
}
static void egui_cr_pkt_clip_unmask(float x, float y, float w, float h,
                                    float ppp) {
    (void)x; (void)y; (void)w; (void)h; (void)ppp;
}
void egui_cr_pkt_scroll_begin(uint64_t id, float wx, float wy,
                              float ww, float wh, float ox, float oy,
                              float mx, float my, float band_x,
                              float band_y, float speed, float z,
                              int vertical, int horizontal,
                              float cw, float ch, unsigned gen,
                              int texture) {
    (void)id; (void)wx; (void)wy; (void)ww; (void)wh; (void)ox; (void)oy;
    (void)mx; (void)my; (void)band_x; (void)band_y; (void)speed; (void)z;
    (void)vertical; (void)horizontal; (void)cw; (void)ch; (void)gen;
    (void)texture;
}
void egui_cr_pkt_scroll_end(void) {}
void egui_cr_pkt_blocker(float x, float y, float w, float h, float z,
                         int can_v, int can_h) {
    (void)x; (void)y; (void)w; (void)h; (void)z; (void)can_v; (void)can_h;
}
static void egui_cr_pkt_pipe(int kind) { (void)kind; }
static void egui_cr_pkt_pipe_pop(void) {}
static void sh_texop_queue(sh_texop_kind kind, uint32_t id, int w, int h,
                           int stream, const void* data, size_t size,
                           int r8) {
    (void)kind; (void)id; (void)w; (void)h; (void)stream; (void)data;
    (void)size; (void)r8;
}
static uint32_t sh_tex_make_detached(int w, int h, const void* rgba8,
                                     int stream, int r8) {
    (void)w; (void)h; (void)rgba8; (void)stream; (void)r8;
    return 0;
}
#endif

// window management (defined in the section below)
void egui_cr_set_decorations(int decorated);
int egui_cr_window_position(int* x, int* y);
int egui_cr_window_size(int* w, int* h);
void egui_cr_set_transparent(void);

// vendor/sokol GLX patch hook: 1 = restrict fbconfigs to depth-32 ARGB
// visuals (per-pixel window transparency).
int egui_cr_glx_want_argb(void);

#if defined(_SAPP_LINUX)
// forward: X11 resize synchronization (defined with the other X11
// helpers below, after the sokol headers).
static void sh_x11_sync_request_init(void);
static void sh_x11_sync_request_confirm(int presented_w, int presented_h);
#endif

#if defined(__ANDROID__)
// Forward the process stdout/stderr into logcat (tag egui_cr_io).
// Android apps have both fds pointing at /dev/null, so Crystal's crash
// handler (Exception::CallStack.setup_crash_handler → stderr) and any
// STDERR.puts diagnostics silently vanish — the single biggest blind
// spot when debugging on real devices.
#include <unistd.h>
#include <pthread.h>
static int sh_logcat_read_fd = -1;
static void* sh_logcat_thread(void* unused) {
    (void)unused;
    char buf[4096];
    char line[4096];
    size_t line_len = 0;
    ssize_t n;
    while ((n = read(sh_logcat_read_fd, buf, sizeof(buf))) > 0) {
        for (ssize_t i = 0; i < n; i++) {
            char c = buf[i];
            if (c == '\n') {
                line[line_len] = 0;
                if (line_len) __android_log_print(ANDROID_LOG_INFO, "egui_cr_io", "%s", line);
                line_len = 0;
            } else if (line_len + 1 < sizeof(line)) {
                line[line_len++] = c;
            }
        }
    }
    return NULL;
}
static void sh_redirect_stdio_to_logcat(void) {
    int fds[2];
    if (pipe(fds) != 0) return;
    dup2(fds[1], STDOUT_FILENO);
    dup2(fds[1], STDERR_FILENO);
    close(fds[1]);
    sh_logcat_read_fd = fds[0];
    pthread_t t;
    if (pthread_create(&t, NULL, sh_logcat_thread, NULL) == 0)
        pthread_detach(t);
    else
        close(fds[0]);
}
#endif

// Process-lifetime latch: sh_init_cb has already run once in THIS
// process (see the re-created-activity guard inside it).
static int g_engine_booted;

static void sh_init_cb(void) {
#if defined(__ANDROID__)
    // A re-created activity in a LIVE process: the system can destroy a
    // backgrounded/frozen app's activity without delivering onDestroy
    // (WMS skips lifecycle calls into frozen processes), while the
    // cached process survives. The next launch re-hosts a NEW activity
    // in that process — ANativeActivity_onCreate runs again, _sapp_clear
    // wipes the sokol state, and this fresh loop thread would boot a
    // SECOND engine over the live one: egui_cr_gfx_init → sg_setup
    // asserts !_sg.valid (SIGABRT; seen right after a hash-queue stop —
    // the queue's FGS kept the process cached, its cancellation demoted
    // the process and the frozen activity was destroyed server-side).
    // One process hosts ONE engine (one _sapp, one Crystal runtime, one
    // boot thread — same reasoning as the MSG_DESTROY patch in
    // vendor/sokol/sokol_app.h). Exit cleanly instead: the system
    // cold-restarts the app, an ordinary splash start — no fatal.
    if (g_engine_booted) {
        __android_log_print(ANDROID_LOG_WARN, "egui_cr_io",
            "activity re-created in live process — cold restart");
        egui_cr_android_exit_clean();
    }
    g_engine_booted = 1;
    // First code sokol runs on its event-loop thread: make stdout/stderr
    // visible (logcat), then boot the Crystal program. FULL_DETACHED.md
    // phase 2 — the detached boot: a dedicated raw pthread runs the
    // Crystal runtime (the scheduler hijacks IT, never this thread), so
    // the thread owning the OS C loop stays pure C forever — ALooper and
    // the input queue can never be carried away by a fiber migration.
    // Falls back to the legacy inline boot (runtime on the loop thread)
    // when EGUI_RENDER_THREAD=0 or the boot machinery fails.
    sh_redirect_stdio_to_logcat();
    // Symbolized exception backtraces (Exception::CallStack reads this
    // at startup): the .so ships with debug info, but on Android dladdr
    // alone yields '??' frames without it.
    setenv("CRYSTAL_LOAD_DEBUG_INFO", "1", 1);
    sh_android_init_ppp();
    if (sh_android_detached_boot()) {
        // R role from here on: sh_frame_cb/sh_event_cb take their
        // detached branches (replay/ring), and this thread never calls
        // into Crystal again.
        return;
    }
    egui_cr_android_boot();
#endif
    // X11 borderless is applied before the window is mapped (the
    // egui_cr_x11_pre_map_hook sokol patch); other platforms undecorate
    // here, once the window exists.
    if (g_native_titlebar) egui_cr_set_decorations(2);
    else if (g_borderless) egui_cr_set_decorations(0);
    if (g_transparent) egui_cr_set_transparent();
#if defined(_SAPP_LINUX)
    sh_x11_sync_request_init();
#endif
#if defined(SH_VIDEO_DXZC)
    // Render-thread probe: create the shared D3D11 device and open the
    // interop while the GL context is current — before any A-side open
    // can ask for the device (egui_cr_dx_device waits on this).
    sh_dxi_ensure();
#endif
    g_init();
}

// ---- freeze watchdog (EGUI_WATCHDOG / EGUI_WATCHDOG_ABORT) ---------
// Tier 2 of the freeze ladder — the LAST resort. Tier 1 is the
// Crystal-side watchdog in src/egui/driver/sokol.cr: at 5 s it
// captures an Egui::FrameStuckError into the standard crash report
// (no kill). This tier is a detached pthread observing two "phases" while the app runs:
//   frame   — the C frame callback (the legacy loop's g_frame, or the
//             render thread's replay tick on detached loops);
//   produce — the Crystal A-side produce_frame (the app-logic half:
//             update, layout, rasterization), bracketed from Crystal
//             via egui_cr_wd_produce_begin/end.
// "stuck INSIDE" = a phase began and never ended — an infinite loop or
//   a blocking call on the frame path. Nothing on the Crystal side can
//   see this: exceptions only fire on raise (an infinite loop raises
//   nothing), and fibers are cooperative, so a spinning frame thread
//   starves any Crystal-side observer. The watchdog is therefore a
//   real OS thread; past the abort threshold it calls abort() — the
//   process dies loudly (Crash Reporter / core dump / CI non-zero
//   exit, with every thread's stack captured) instead of silently
//   freezing with a dead-looking window.
// "stuck OUTSIDE" (frame phase only) = the loop stopped calling frame
//   callbacks at all — an X11/GL/driver stall. Logged once per stall,
//   never aborts: on-demand repaint idles are legitimate no-callback
//   periods. Logs the frame thread's kernel wait channel on Linux.
// System sleep: a suspended process freezes this thread too, so naive
//   wall-clock math would abort right after wake (macOS
//   CLOCK_MONOTONIC ticks while suspended). Sleep is detected (Linux:
//   CLOCK_BOOTTIME minus CLOCK_MONOTONIC; macOS: mach_continuous_time
//   minus mach_absolute_time — both gaps grow by the suspend time):
//   in-flight bracket timestamps are shifted past the nap
//   (egui_cr_wd_shift, so a nap with an open bracket neither reports
//   nor aborts) and the stall counters are re-armed. The same sleep
//   clock is exported (egui_cr_wd_sleep_ns) for the Crystal tier 1
//   fiber, which shifts its own bracket the same way.
// EGUI_WATCHDOG=0 disables the whole thing (default: on for desktop
//   builds; Android keeps the old opt-in — an aborting Play-store app
//   is a support case, a logged freeze is a logcat line). iOS/Windows
//   build the no-op stubs below. EGUI_WATCHDOG_ABORT=<secs> overrides
//   the abort threshold of BOTH tiers (default here 10 s; 0 = log
//   only, never abort).
#if defined(__linux__) || (defined(__APPLE__) && !defined(SH_IOS))
#include <stdatomic.h>
#include <unistd.h>
#include <fcntl.h>
#include <pthread.h>
#if defined(__linux__)
#include <sys/syscall.h>
#include <sys/prctl.h>
#else
#include <mach/mach_time.h>
#endif

#define SH_WD_REPORT_NS 3000000000ll   /* first INSIDE/OUTSIDE log   */
#define SH_WD_ABORT_DEFAULT_MS 10000ll /* EGUI_WATCHDOG_ABORT=0 → off */

static atomic_llong g_wd_frame_start_ns = 0;
static atomic_llong g_wd_frame_done_ns  = 0;
static atomic_llong g_wd_produce_start_ns = 0;
static int g_wd_enabled = -1;   /* -1 = unchecked, set on first frame */
static long long g_wd_abort_ms = -1; /* -1 = unchecked */
static int g_wd_frame_tid = 0;

static long long egui_cr_wd_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000000ll + ts.tv_nsec;
}

/* Accumulated suspend time in ns (the brackets' CLOCK_MONOTONIC units,
 * so a delta can be ADDED to an in-flight bracket to skip the nap): a
 * jump since the last poll means the SYSTEM slept, so a "long" stall
 * was the nap, not the app. Exported for the Crystal tier 1 fiber. */
long long egui_cr_wd_sleep_ns(void) {
#if defined(__linux__)
    struct timespec boot, mono;
    clock_gettime(CLOCK_BOOTTIME, &boot);
    clock_gettime(CLOCK_MONOTONIC, &mono);
    return (boot.tv_sec - mono.tv_sec) * 1000000000ll +
           (boot.tv_nsec - mono.tv_nsec);
#else
    /* Same tick rate for both clocks: the difference is sleep ticks;
     * the timebase converts them to the ns the brackets live in. */
    static mach_timebase_info_data_t tb;
    static int tb_ready = 0;
    if (!tb_ready) { mach_timebase_info(&tb); tb_ready = 1; }
    long long ticks = (long long)(mach_continuous_time() - mach_absolute_time());
    return tb.denom == tb.numer ? ticks : ticks * tb.numer / tb.denom;
#endif
}

/* Skip a detected nap in an in-flight bracket: bump its timestamp by
 * the suspend time. CAS — a bracket the frame thread just closed
 * (stored 0) or re-stamped must not be resurrected. */
static void egui_cr_wd_shift(atomic_llong *slot, long long nap_ns) {
    long long v = atomic_load(slot);
    if (v != 0)
        atomic_compare_exchange_strong(slot, &v, v + nap_ns);
}

static void egui_cr_wd_report(const char* where, long long since_ns,
                              int want_wchan) {
    char wchan[64] = "?";
#if defined(__linux__)
    if (want_wchan && g_wd_frame_tid) {
        char path[96];
        snprintf(path, sizeof path, "/proc/self/task/%d/wchan", g_wd_frame_tid);
        int fd = open(path, O_RDONLY);
        if (fd >= 0) {
            ssize_t n = read(fd, wchan, sizeof wchan - 1);
            if (n < 0) n = 0;
            wchan[n] = '\0';
            for (ssize_t i = 0; i < n; i++)
                if (wchan[i] == '\n') { wchan[i] = '\0'; break; }
            close(fd);
        }
    }
#endif
    char buf[256];
    long long ms = (egui_cr_wd_now_ns() - since_ns) / 1000000ll;
    int len = snprintf(buf, sizeof buf,
        "[watchdog] UI stuck %s for %lld ms (frame thread wchan=%s)\n",
        where, ms, wchan);
    if (len > 0) {
        ssize_t n = write(STDERR_FILENO, buf, len);
        (void)n; /* best-effort diagnostics; nothing to do on partial write */
    }
}

/* The loud death: report, then SIGABRT. The OS crash dump carries every
 * thread's stack — including the one stuck inside the frame — which is
 * the whole point: a freeze you can post-mortem, not a silent hang. */
static void egui_cr_wd_abort(const char* where, long long since_ns) {
    char buf[256];
    long long ms = (egui_cr_wd_now_ns() - since_ns) / 1000000ll;
    int len = snprintf(buf, sizeof buf,
        "[watchdog] abort: stuck %s for %lld ms (threshold %lld ms). "
        "EGUI_WATCHDOG_ABORT=0 disables the abort.\n",
        where, ms, g_wd_abort_ms);
    if (len > 0) {
        ssize_t n = write(STDERR_FILENO, buf, len);
        (void)n;
    }
    abort();
}

static void* egui_cr_wd_thread(void* unused) {
    (void)unused;
    long long reported_inside = 0, reported_outside = 0, reported_produce = 0;
    long long sleep_clock = egui_cr_wd_sleep_ns();
    for (;;) {
        struct timespec ts = {1, 0};
        nanosleep(&ts, 0);
        long long now = egui_cr_wd_now_ns();
        long long sleep_now = egui_cr_wd_sleep_ns();
        long long nap_ns = sleep_now - sleep_clock;
        int slept = nap_ns > 500000000ll;
        sleep_clock = sleep_now;
        if (slept) {
            /* The box was suspended — shift any in-flight bracket past
             * the nap (elapsed then excludes it) and re-arm the report
             * markers. Without the shift, the abort check below would
             * fire one poll after wake on a bracket that only LOOKS
             * stale: CLOCK_MONOTONIC counted the nap. */
            egui_cr_wd_shift(&g_wd_frame_start_ns, nap_ns);
            egui_cr_wd_shift(&g_wd_frame_done_ns, nap_ns);
            egui_cr_wd_shift(&g_wd_produce_start_ns, nap_ns);
            reported_inside = atomic_load(&g_wd_frame_start_ns);
            reported_outside = atomic_load(&g_wd_frame_done_ns);
            reported_produce = atomic_load(&g_wd_produce_start_ns);
            continue;
        }
        long long start = atomic_load(&g_wd_frame_start_ns);
        long long done  = atomic_load(&g_wd_frame_done_ns);
        if (start != 0 && now - start > SH_WD_REPORT_NS &&
            reported_inside != start) {
            reported_inside = start;
            egui_cr_wd_report("INSIDE the frame callback", start, 1);
        }
        if (start != 0 && g_wd_abort_ms > 0 &&
            now - start > g_wd_abort_ms * 1000000ll)
            egui_cr_wd_abort("INSIDE the frame callback", start);
        if (done != 0 && now - done > SH_WD_REPORT_NS &&
            reported_outside != done) {
            reported_outside = done;
            egui_cr_wd_report("OUTSIDE (no frame callbacks)", done, 1);
        }
        long long pstart = atomic_load(&g_wd_produce_start_ns);
        if (pstart != 0 && now - pstart > SH_WD_REPORT_NS &&
            reported_produce != pstart) {
            reported_produce = pstart;
            egui_cr_wd_report("INSIDE produce_frame (app update)", pstart, 0);
        }
        if (pstart != 0 && g_wd_abort_ms > 0 &&
            now - pstart > g_wd_abort_ms * 1000000ll)
            egui_cr_wd_abort("INSIDE produce_frame (app update)", pstart);
    }
    return 0;
}

/* One-shot setup on the first frame/produce begin (either thread may
 * get there first — the CAS makes it run exactly once). Desktop
 * defaults ON; Android keeps the EGUI_WATCHDOG opt-in (see the block
 * comment). */
static atomic_int g_wd_setup_done = 0;
static void egui_cr_wd_setup(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_wd_setup_done, &expected, 1))
        return;
    const char* e = getenv("EGUI_WATCHDOG");
#if defined(__ANDROID__)
    g_wd_enabled = (e && strcmp(e, "0") != 0) ? 1 : 0;
#else
    g_wd_enabled = (e && strcmp(e, "0") == 0) ? 0 : 1;
#endif
    if (!g_wd_enabled) return;
    const char* a = getenv("EGUI_WATCHDOG_ABORT");
    g_wd_abort_ms = SH_WD_ABORT_DEFAULT_MS;
    if (a && *a) {
        char* end = 0;
        long v = strtol(a, &end, 10);
        /* well-formed values (incl. 0 = log only) apply; garbage keeps
         * the default — a typo must not silently disable the abort */
        if (end && *end == '\0' && v >= 0) g_wd_abort_ms = v * 1000;
    }
#if defined(__linux__)
    g_wd_frame_tid = (int)syscall(SYS_gettid);
    /* Debug runs want gdb -p to work when the UI is frozen;
     * yama ptrace_scope=1 blocks attaching to a non-child. */
    prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY);
#endif
    pthread_t t;
    if (pthread_create(&t, 0, egui_cr_wd_thread, 0) == 0)
        pthread_detach(t);
}

static void egui_cr_wd_on_frame_begin(void) {
    if (g_wd_enabled < 0) egui_cr_wd_setup();
    atomic_store(&g_wd_frame_start_ns, egui_cr_wd_now_ns());
}

static void egui_cr_wd_on_frame_end(void) {
    atomic_store(&g_wd_frame_done_ns, egui_cr_wd_now_ns());
    atomic_store(&g_wd_frame_start_ns, 0);
}

/* Crystal-side brackets around produce_frame (the A loop's app-logic
 * half — on detached loops this code runs on a different thread than
 * the frame callbacks above, so it keeps its own start timestamp). */
void egui_cr_wd_produce_begin(void) {
    if (g_wd_enabled < 0) egui_cr_wd_setup();
    atomic_store(&g_wd_produce_start_ns, egui_cr_wd_now_ns());
}

void egui_cr_wd_produce_end(void) {
    atomic_store(&g_wd_produce_start_ns, 0);
}
#else
static void egui_cr_wd_on_frame_begin(void) { }
static void egui_cr_wd_on_frame_end(void)   { }
void egui_cr_wd_produce_begin(void) { }
void egui_cr_wd_produce_end(void)   { }
long long egui_cr_wd_sleep_ns(void) { return 0; }
#endif

#if defined(SH_IOS)
// Detached-aware event emit (defined after the event ring, next to
// sh_mac_pinch): legacy single-thread loop → Crystal's callback; the
// detached loop → the ring + a doorbell wake for A's worker.
static void sh_ios_emit(int type, float mx, float my, float sx, float sy,
                        unsigned mods);
#endif

#if defined(SH_IOS)
// ---- Interface rotation (sokol's UIKit backend is portrait-fixed) ---
// sokol derives the window/framebuffer dims from UIScreen.bounds, which
// NEVER rotates on iOS (native portrait on iPhone) — after a device
// rotation the view (and its GLKView drawable) go landscape while _sapp
// keeps reporting portrait, and everything renders sideways. The scene
// rotation itself is requested from the device-orientation observer
// (egui_cr_ios_orientation_watch below); this re-syncs the live dims
// from the VIEW at the top of every frame, before any paint —
// sapp_width/height then answer landscape, the viewport/projection
// follow, and the driver relayouts. Touches need no transform:
// locationInView: already reports in the view's rotated space.
// _sapp_ios_update_dimensions runs BEFORE the frame cb and resets the
// dims to the fixed screen bounds every frame — undo that here, then
// react to actual changes against a shadow (comparing against _sapp
// would fire every frame).
static void sh_ios_sync_dims(void) {
    if (nil == _sapp.ios.view) return;
    const CGRect b = _sapp.ios.view.bounds;
    const int w = _sapp_roundf_gzero(b.size.width);
    const int h = _sapp_roundf_gzero(b.size.height);
    if (w <= 0 || h <= 0) return;
    _sapp.window_width = w;
    _sapp.window_height = h;
#if defined(SOKOL_METAL)
    // The drawable lives on the CAMetalLayer: its drawableSize is the
    // pixel truth once bound (vendor's _sapp_ios_update_dimensions keeps
    // it at the view bounds — the egui-cr patch there reads them too, so
    // both sides agree and the swapchain does not thrash on rotation).
    const CGSize ds = _sapp.mtl.layer.drawableSize;
    int fw = _sapp_roundf_gzero(ds.width);
    int fh = _sapp_roundf_gzero(ds.height);
#else
    int fw = _sapp.ios.view.drawableWidth;
    int fh = _sapp.ios.view.drawableHeight;
#endif
    if (fw <= 0 || fh <= 0) { // drawable not (re)bound yet — project it
        fw = _sapp_roundf_gzero(w * _sapp.dpi_scale);
        fh = _sapp_roundf_gzero(h * _sapp.dpi_scale);
    }
    _sapp.framebuffer_width = fw;
    _sapp.framebuffer_height = fh;
    static int last_w = 0, last_h = 0;
    if (w == last_w && h == last_h) return;
    NSLog(@"[egui] dims: %dx%d -> %dx%d", last_w, last_h, w, h);
    last_w = w;
    last_h = h;
    // Mark the frame non-idle and surface :window_resized — the same
    // tuple sh_event_cb emits for sokol's own RESIZED (the driver
    // ignores the event's coordinate fields and reads the live dims).
    // Detached: into the ring (this runs on the UIKit main thread, A's
    // worker drains it) — see sh_ios_emit.
    sh_ios_emit((int)SAPP_EVENTTYPE_RESIZED, 0.0f, 0.0f, 0.0f, 0.0f, 0u);
}
#endif

static void sh_frame_cb(void) {
#if defined(SH_IOS)
    sh_ios_sync_dims(); // before anything paints — see the comment there
#endif
#if defined(__ANDROID__)
    // FULL_DETACHED phase 2: the R role — replay the last FramePacket
    // (or the backdrop clear) and ack A with a present doorbell. The
    // legacy branch below (g_frame → Crystal) is the single-thread loop.
    if (sh_detached()) {
        sh_rt_frame_cb();
        return;
    }
#endif
    egui_cr_wd_on_frame_begin();
    g_frame();
    egui_cr_wd_on_frame_end();
#if defined(_SAPP_LINUX)
    // After g_frame the pass for THIS frame is committed (sg_commit in
    // egui_cr_end_pass); sokol swaps right after we return — the frame
    // at the current size is on its way out, so the pending resize can
    // be released (see sh_x11_sync_request_confirm).
    sh_x11_sync_request_confirm(sapp_width(), sapp_height());
#endif
}
static void sh_cleanup_cb(void){
#if defined(__ANDROID__)
    // FULL_DETACHED phase 2: the R role — GL teardown only. The Crystal
    // cleanup never runs on this thread (the A worker owns it; the
    // Android exit path is the hard _exit(0) in _sapp_android_frame /
    // ANativeActivity_on_destroy anyway).
    if (sh_detached()) {
        sgl_shutdown();
        sg_shutdown();
        g_sg_down = 1;
        return;
    }
#endif
    g_cleanup();
    // legacy loop: the same Vulkan/GL object teardown as the render
    // thread's sh_rt_cleanup_cb (see the note there)
    sgl_shutdown();
    sg_shutdown();
    g_sg_down = 1;
}
#if defined(__ANDROID__) || defined(__APPLE__)
// Two-finger pinch → zoom: the distance ratio between the touches is
// re-emitted as a custom event type (outside sapp_event_type's 0..26
// range) with mx/my = centroid in framebuffer pixels and sx = the
// multiplicative zoom factor (dimensionless, so no ppp conversion —
// the ratio cancels the unit). src/egui/driver/sokol.cr turns it into
// Egui::Event.zoom → InputState#zoom_delta, the touch twin of a
// ctrl+wheel zoom.
#define SH_EVENT_PINCH 100
// Touch-synthesized pointer events carry SH_EVENT_TOUCH_BASE added to
// the event type (same out-of-range trick): src/egui/driver/sokol.cr strips it
// and marks the Event as finger-sourced, so gesture routing (tap slop,
// drag-vs-select in text fields) can follow Android semantics while
// the desktop mouse path stays bit-identical.
#define SH_EVENT_TOUCH_BASE 200
// The MOUSE_UP the shims synthesize when a SECOND finger lands and the
// pinch takes the gesture over (the pointer is "released" by the
// multitouch takeover, not by the user lifting the finger) carries this
// mods bit. src/egui/driver/sokol.cr turns it into Event#cancelled; the
// interaction layer then ends the drag WITHOUT the release commit (no
// swipe flick, no click) — otherwise the finger velocity at the
// takeover moment committed a page flip while the user was only
// starting a zoom.
#define SH_MOD_TOUCH_CANCEL 0x1000u
#endif

#if defined(__ANDROID__) || defined(SH_IOS)
#include <math.h>

static float sh_pinch_dist(const sapp_touchpoint* a, const sapp_touchpoint* b) {
    float dx = a->pos_x - b->pos_x, dy = a->pos_y - b->pos_y;
    return sqrtf(dx * dx + dy * dy);
}
#endif

#if defined(__APPLE__) && !defined(SH_IOS)
// ---- macOS trackpad pinch → zoom ------------------------------------------
// sokol's macOS backend handles only scrollWheel: NSEventTypeMagnify
// (the trackpad pinch gesture) is dropped — a category on its view
// class adds the responder. NSEvent.magnification is the per-event
// delta (~±0.1 per tick) → the multiplicative factor 1 + it, emitted
// as SH_EVENT_PINCH at the last mouse position (fb px, cached from
// sh_event_cb below — the same position contract as every other
// event, so Crystal's fb-px→points division applies).
static float g_mac_mx, g_mac_my; // last mouse pos (fb px)

// Detached-aware emit (defined with the doorbell/ring section below):
// legacy — straight into Crystal; the detached loop — into the event
// ring (this responder runs on the AppKit main thread, A's worker
// drains the ring).
static void sh_mac_pinch(float factor);

@implementation _sapp_macos_view (ShPinch)
- (void)magnifyWithEvent:(NSEvent*)event {
    sh_mac_pinch(1.0f + (float)event.magnification);
}
@end
#endif

#if defined(__ANDROID__)
// Android twin of sh_ios_emit (defined next to it, with the event ring —
// declared here because the touch synthesis below precedes the ring):
// legacy single-thread loop → Crystal's callback; the detached loop →
// the event ring + a doorbell wake for A's worker.
static void sh_android_emit(int type, float mx, float my, float sx, float sy,
                            unsigned mods);
#endif

#if defined(__ANDROID__)
// ---- Touch → pointer/scroll mapping (phase 5, ANDROID_SUPPORT_PLAN.md) --
// sokol delivers TOUCHES_* with positions in framebuffer pixels and no
// synthesized mouse events. We re-emit them through the same flattened
// callback the desktop mouse path uses, so egui.cr sees plain pointer
// events and full click/drag interaction works unmodified:
//   1 finger  → pointer down/move/up (click + drag)
//   2 fingers → pan: centroid delta re-emitted as MOUSE_SCROLL, in
//               points (fb px / ppp, like desktop wheel ticks), plus
//               pinch: distance ratio re-emitted as SH_EVENT_PINCH.
//               A second finger landing mid-drag releases the pointer
//               first (same behaviour as upstream egui mobile); when a
//               pan/pinch finger lifts, the remaining finger re-presses
//               on its next move.
static float     g_tch_x, g_tch_y;        // last first-finger pos (fb px)
static uintptr_t g_tch_id = (uintptr_t)-1;
static bool      g_tch_down = false;
static bool      g_tch_pan = false;
static float     g_tch_pan_x, g_tch_pan_y; // last 2-finger centroid (fb px)
static float     g_tch_dist = 0.0f;        // last 2-finger distance (fb px)

static void sh_tch_pointer(int type, float x, float y, unsigned mods) {
    sh_android_emit(type + SH_EVENT_TOUCH_BASE, x, y, 0.0f, 0.0f, mods);
}
static void sh_tch_scroll(float dx_px, float dy_px) {
    sh_android_emit(SAPP_EVENTTYPE_MOUSE_SCROLL, 0.0f, 0.0f,
                     dx_px / g_android_ppp, dy_px / g_android_ppp, 0u);
}

static void sh_handle_touch(const sapp_event* ev) {
    const int n = ev->num_touches;
    switch (ev->type) {
    case SAPP_EVENTTYPE_TOUCHES_BEGAN:
        if (n == 1) {
            g_tch_id = ev->touches[0].identifier;
            g_tch_x = ev->touches[0].pos_x;
            g_tch_y = ev->touches[0].pos_y;
            g_tch_down = true;
            sh_tch_pointer(SAPP_EVENTTYPE_MOUSE_DOWN, g_tch_x, g_tch_y, 0u);
        } else {
            // second finger: release the pointer, pan takes over — the
            // CANCELLED release (SH_MOD_TOUCH_CANCEL): a takeover, not
            // a lift; no swipe commit may ride the finger's velocity
            if (g_tch_down) {
                sh_tch_pointer(SAPP_EVENTTYPE_MOUSE_UP, g_tch_x, g_tch_y,
                               SH_MOD_TOUCH_CANCEL);
                g_tch_down = false;
                g_tch_id = (uintptr_t)-1;
            }
            if (n >= 2) {
                g_tch_pan = true;
                g_tch_pan_x = (ev->touches[0].pos_x + ev->touches[1].pos_x) * 0.5f;
                g_tch_pan_y = (ev->touches[0].pos_y + ev->touches[1].pos_y) * 0.5f;
                g_tch_dist = sh_pinch_dist(&ev->touches[0], &ev->touches[1]);
            }
        }
        break;
    case SAPP_EVENTTYPE_TOUCHES_MOVED:
        if (n >= 2) {
            if (g_tch_pan) {
                float cx = (ev->touches[0].pos_x + ev->touches[1].pos_x) * 0.5f;
                float cy = (ev->touches[0].pos_y + ev->touches[1].pos_y) * 0.5f;
                // scroll convention: positive = content moves down/left
                sh_tch_scroll(g_tch_pan_x - cx, g_tch_pan_y - cy);
                g_tch_pan_x = cx; g_tch_pan_y = cy;
                // pinch: spread ratio → zoom factor around the centroid
                float d = sh_pinch_dist(&ev->touches[0], &ev->touches[1]);
                if (g_tch_dist > 1.0f) {
                    sh_android_emit(SH_EVENT_PINCH, cx, cy, d / g_tch_dist,
                                    0.0f, 0u);
                }
                g_tch_dist = d;
            }
        } else if (n == 1) {
            // continue the drag, or restart one after the pan finger
            // lifted while a finger is still on screen
            if (!g_tch_down && !g_tch_pan) {
                g_tch_id = ev->touches[0].identifier;
                g_tch_down = true;
                sh_tch_pointer(SAPP_EVENTTYPE_MOUSE_DOWN,
                               ev->touches[0].pos_x, ev->touches[0].pos_y, 0u);
            }
            if (g_tch_down && ev->touches[0].identifier == g_tch_id) {
                g_tch_x = ev->touches[0].pos_x;
                g_tch_y = ev->touches[0].pos_y;
                sh_tch_pointer(SAPP_EVENTTYPE_MOUSE_MOVE, g_tch_x, g_tch_y, 0u);
            }
        }
        break;
    case SAPP_EVENTTYPE_TOUCHES_ENDED:
    case SAPP_EVENTTYPE_TOUCHES_CANCELLED: {
        // touches[] still includes the lifting finger(s)
        int remain = (ev->type == SAPP_EVENTTYPE_TOUCHES_CANCELLED)
                         ? 0 : n - 1;
        if (remain <= 0) {
            if (g_tch_down) {
                sh_tch_pointer(SAPP_EVENTTYPE_MOUSE_UP, g_tch_x, g_tch_y, 0u);
                g_tch_down = false;
            }
            g_tch_id = (uintptr_t)-1;
            g_tch_pan = false;
            g_tch_dist = 0.0f;
        } else {
            // pinch/pan over; a fresh single-finger move re-presses
            g_tch_pan = false;
        }
        break;
    }
    default:
        break;
    }
}
#endif

#if defined(SH_IOS)
// ---- Touch → pointer/pinch mapping (the iOS twin of the Android block) --
// iOS reports touches as TOUCHES_* only (sokol_app's UIKit backend does
// no mouse synthesis), while the Crystal event path speaks MOUSE_*.
// Same state machine as the Android one above:
//   1 finger  → the mouse triplet (hover-sync move + press / move /
//               release), so tap + drag work unmodified
//   2 fingers → pinch: distance ratio re-emitted as SH_EVENT_PINCH
//               zoom events (centroid in fb px, like the Android path;
//               Crystal divides by sapp_dpi_scale).
static uintptr_t g_ios_id = (uintptr_t)-1;
static float     g_ios_x, g_ios_y;        // last first-finger pos (fb px)
static bool      g_ios_down = false;
static bool      g_ios_pinch = false;
static float     g_ios_dist = 0.0f;       // last 2-finger distance (fb px)

static void sh_ios_pointer(int type, float x, float y, unsigned mods) {
    sh_ios_emit(type + SH_EVENT_TOUCH_BASE, x, y, 0.0f, 0.0f, mods);
}

static void sh_ios_handle_touch(const sapp_event* ev) {
    const int n = ev->num_touches;
    switch (ev->type) {
    case SAPP_EVENTTYPE_TOUCHES_BEGAN:
        if (n >= 2) {
            // second finger: release the pointer, pinch takes over — the
            // CANCELLED release (SH_MOD_TOUCH_CANCEL): a takeover, not
            // a lift; no swipe commit may ride the finger's velocity
            if (g_ios_down) {
                sh_ios_pointer(SAPP_EVENTTYPE_MOUSE_UP, g_ios_x, g_ios_y,
                               SH_MOD_TOUCH_CANCEL);
                g_ios_down = false;
                g_ios_id = (uintptr_t)-1;
            }
            g_ios_pinch = true;
            g_ios_dist = sh_pinch_dist(&ev->touches[0], &ev->touches[1]);
        } else if (n == 1 && !g_ios_pinch) {
            g_ios_id = ev->touches[0].identifier;
            g_ios_x = ev->touches[0].pos_x;
            g_ios_y = ev->touches[0].pos_y;
            g_ios_down = true;
            // trailing hover-sync move first, like the desktop tap path
            sh_ios_pointer(SAPP_EVENTTYPE_MOUSE_MOVE, g_ios_x, g_ios_y, 0u);
            sh_ios_pointer(SAPP_EVENTTYPE_MOUSE_DOWN, g_ios_x, g_ios_y, 0u);
        }
        break;
    case SAPP_EVENTTYPE_TOUCHES_MOVED:
        if (g_ios_pinch && n >= 2) {
            float cx = (ev->touches[0].pos_x + ev->touches[1].pos_x) * 0.5f;
            float cy = (ev->touches[0].pos_y + ev->touches[1].pos_y) * 0.5f;
            float d = sh_pinch_dist(&ev->touches[0], &ev->touches[1]);
            if (g_ios_dist > 1.0f) {
                sh_ios_emit(SH_EVENT_PINCH, cx, cy, d / g_ios_dist, 0.0f, 0u);
            }
            g_ios_dist = d;
        } else if (n == 1 && !g_ios_pinch) {
            // continue the drag, or restart one after the pinch finger
            // lifted while a finger is still on screen
            if (!g_ios_down) {
                g_ios_id = ev->touches[0].identifier;
                g_ios_x = ev->touches[0].pos_x;
                g_ios_y = ev->touches[0].pos_y;
                g_ios_down = true;
                sh_ios_pointer(SAPP_EVENTTYPE_MOUSE_DOWN, g_ios_x, g_ios_y, 0u);
            } else if (ev->touches[0].identifier == g_ios_id) {
                g_ios_x = ev->touches[0].pos_x;
                g_ios_y = ev->touches[0].pos_y;
                sh_ios_pointer(SAPP_EVENTTYPE_MOUSE_MOVE, g_ios_x, g_ios_y, 0u);
            }
        }
        break;
    case SAPP_EVENTTYPE_TOUCHES_ENDED:
    case SAPP_EVENTTYPE_TOUCHES_CANCELLED: {
        // touches[] still includes the lifting finger(s)
        int remain = (ev->type == SAPP_EVENTTYPE_TOUCHES_CANCELLED)
                         ? 0 : n - 1;
        if (remain <= 0) {
            if (g_ios_down) {
                sh_ios_pointer(SAPP_EVENTTYPE_MOUSE_UP, g_ios_x, g_ios_y, 0u);
                g_ios_down = false;
            }
            g_ios_id = (uintptr_t)-1;
            g_ios_pinch = false;
            g_ios_dist = 0.0f;
        } else {
            // pinch over; a fresh single-finger move re-presses
            g_ios_pinch = false;
        }
        break;
    }
    default:
        break;
    }
}
#endif

// ---- Safe-area insets (Этап 4, plans/responsive-mobile.md) --------------
// Cross-platform detector: the notch/status-bar/home-indicator insets in
// LOGICAL POINTS, polled by the backend every frame into
// RawInput.safe_area (desktops: the zero no-op below — no insets there).
// The render thread cannot poll the detector itself (UIKit on iOS is
// main-thread-only, the Android refresh rides the UI-thread probe
// cache), so egui_cr_safe_area mirrors the top/right insets here for
// the C-side bench overlay (sh_bench_overlay) — the render thread only
// READS them; on desktops they stay 0.
static float sh_safe_top = 0.0f, sh_safe_right = 0.0f;
#if defined(SH_IOS)
static UIWindow* sh_ios_safe_window(void) {
    // sokol's own view controller first (the msgbox path rides it too);
    // fall back to scanning the connected scenes (scene-based UIKit).
    static UIWindow* cached = nil;
    if (cached == nil) {
        if (_sapp.ios.view_ctrl.view.window != nil) {
            cached = _sapp.ios.view_ctrl.view.window;
        } else {
            for (UIScene* scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                UIWindowScene* ws = (UIWindowScene*)scene;
                if (ws.windows.count > 0) { cached = ws.windows[0]; break; }
            }
        }
    }
    return cached;
}

// Detached-loop probe cache (FULL_DETACHED): egui_cr_safe_area /
// egui_cr_system_prefs are polled EVERY produce frame from the A worker,
// but UIKit state is main-thread-only. R refreshes this cache at the top
// of every display-link tick (sh_rt_frame_cb → sh_ios_probe_refresh,
// main thread); the worker reads the plain statics — the Android twin of
// the same contract (UI-thread pushes, render-side reads). The direct
// path below stays authoritative on the main thread / legacy loop.
static float sh_ios_safe_cache[4] = { 0, 0, 0, 0 }; // t r b l, points
static float sh_ios_font_cache = 1.0f;
static int sh_ios_rm_cache;
static float sh_ios_font_scale_of(NSString* cat); // system-prefs section below

static void sh_ios_probe_refresh(void) {
    UIWindow* win = sh_ios_safe_window();
    if (win) {
        UIEdgeInsets i = win.safeAreaInsets;
        sh_ios_safe_cache[0] = i.top;
        sh_ios_safe_cache[1] = i.right;
        sh_ios_safe_cache[2] = i.bottom;
        sh_ios_safe_cache[3] = i.left;
        sh_safe_top = i.top; sh_safe_right = i.right; // R-side bench mirror
    }
    sh_ios_rm_cache = UIAccessibilityIsReduceMotionEnabled() ? 1 : 0;
    sh_ios_font_cache = sh_ios_font_scale_of(
        [UIApplication sharedApplication].preferredContentSizeCategory);
}

void egui_cr_safe_area(float* top, float* right, float* bottom, float* left) {
    if (sh_detached() && ![NSThread isMainThread]) {
        *top = sh_ios_safe_cache[0]; *right = sh_ios_safe_cache[1];
        *bottom = sh_ios_safe_cache[2]; *left = sh_ios_safe_cache[3];
        return;
    }
    UIWindow* win = sh_ios_safe_window();
    if (win == nil) { *top = *right = *bottom = *left = 0.0f; return; }
    UIEdgeInsets i = win.safeAreaInsets;
    *top = i.top; *right = i.right; *bottom = i.bottom; *left = i.left;
    sh_safe_top = i.top; sh_safe_right = i.right; // render-thread mirror
}
#elif defined(__ANDROID__)
#include <jni.h>
float egui_cr_dpi_scale(void); // density probe, defined below in this file
// WindowInsets (statusBars|navigationBars|displayCutout — the IME is
// deliberately NOT part of the safe area: the canvas does not shrink
// under the keyboard) in px, pushed from the UI thread ~250 ms by
// EguiCrActivity.probeRefresh → shPushProbes; converted to points here
// with the density (egui_cr_dpi_scale below). The render thread never
// calls back into Java for these — see shPushProbes above.
static float sh_android_safe[4] = { 0, 0, 0, 0 }; // t r b l, points

void egui_cr_safe_area(float* top, float* right, float* bottom, float* left) {
    float density = egui_cr_dpi_scale();
    if (density <= 0.0f) density = 1.0f;
    sh_android_safe[0] = (float)sh_pv_t / density;
    sh_android_safe[1] = (float)sh_pv_r / density;
    sh_android_safe[2] = (float)sh_pv_b / density;
    sh_android_safe[3] = (float)sh_pv_l / density;
    *top = sh_android_safe[0]; *right = sh_android_safe[1];
    *bottom = sh_android_safe[2]; *left = sh_android_safe[3];
    sh_safe_top = sh_android_safe[0]; sh_safe_right = sh_android_safe[1];
}
#else
// Desktops have no notch — the architectural no-op.
void egui_cr_safe_area(float* top, float* right, float* bottom, float* left) {
    *top = *right = *bottom = *left = 0.0f;
}
#endif

// ---- System accessibility prefs (Этап 5/6, plans/responsive-mobile.md) --
// OS font scale (Dynamic Type / Configuration.fontScale) and the
// reduced-motion flag, polled by the backend into RawInput (desktops:
// the 1.0/false no-op below — Context keeps a manual value there).
#if defined(SH_IOS)
// Dynamic Type mapped to a multiplier of the Large baseline (Apple's
// published body sizes: Large body = 17pt). Acessibility tiers go up
// to ~3.1x; Context clamps to its own 0.5..4.0 range.
static float sh_ios_font_scale_of(NSString* cat);
void egui_cr_system_prefs(float* font_scale, int* reduced_motion) {
    // Detached loop: the A worker reads the R-side probe cache (see
    // sh_ios_probe_refresh) — preferredContentSizeCategory is
    // main-thread-only.
    if (sh_detached() && ![NSThread isMainThread]) {
        *font_scale = sh_ios_font_cache;
        *reduced_motion = sh_ios_rm_cache;
        return;
    }
    *font_scale = 1.0f;
    *reduced_motion = UIAccessibilityIsReduceMotionEnabled() ? 1 : 0;
    NSString* cat = [UIApplication sharedApplication].preferredContentSizeCategory;
    *font_scale = sh_ios_font_scale_of(cat);
}

static float sh_ios_font_scale_of(NSString* cat) {
    if (!cat) return 1.0f;
    if ([cat isEqualToString:UIContentSizeCategoryExtraSmall]) return 14.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategorySmall]) return 15.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryMedium]) return 16.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryExtraLarge]) return 19.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryExtraExtraLarge]) return 21.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryExtraExtraExtraLarge]) return 23.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryAccessibilityMedium]) return 28.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryAccessibilityLarge]) return 33.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryAccessibilityExtraLarge]) return 38.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryAccessibilityExtraExtraLarge]) return 44.0f / 17.0f;
    if ([cat isEqualToString:UIContentSizeCategoryAccessibilityExtraExtraExtraLarge]) return 53.0f / 17.0f;
    return 1.0f;
}
#elif defined(__ANDROID__)
#include <jni.h>
// Configuration.fontScale (Resources) + the "remove animations"
// accessibility setting read as Settings.Global.ANIMATOR_DURATION_SCALE
// == 0 — the standard proxy. Both move only on a configuration change
// (rotation/font setting); pushed from the UI thread by
// EguiCrActivity.probeRefresh → shPushProbes, read here as plain
// memory — no JNI from the render thread.
static float sh_android_font_scale = 1.0f;
static int sh_android_reduced_motion = 0;

void egui_cr_system_prefs(float* font_scale, int* reduced_motion) {
    *font_scale = sh_pv_font;
    *reduced_motion = sh_pv_rm;
    sh_android_font_scale = sh_pv_font;
    sh_android_reduced_motion = sh_pv_rm;
}
#else
// Desktops: no OS font scale / reduced-motion probe — the no-op keeps
// RawInput.font_scale/reduced_motion unset so a manual Context setter
// stays authoritative.
void egui_cr_system_prefs(float* font_scale, int* reduced_motion) {
    *font_scale = 1.0f;
    *reduced_motion = 0;
}
#endif

// ---- On-screen keyboard height (points; 0 = hidden) -----------------------
// The keyboard counterpart of the safe-area probe above: how much of the
// SCREEN the soft keyboard occludes. The canvas never resizes under the
// keyboard (iOS: keyboard_resizes_canvas is off; Android: the manifest
// runs adjustNothing), so this height is the single truth — apps carve
// their visible area out of it (modals cut to it, focused inputs scroll
// above it). iOS: the UIKeyboard notifications maintain _sapp.ios.
// kbd_height (UIKit points, no conversion). Android: the same JNI route
// as the safe area, but EVERY frame — the IME shows/hides without a
// framebuffer-size change, so the size-keyed cache does not apply; the
// method ids resolve once into global refs, keeping the hot path to a
// handful of calls. API 30+: WindowInsets.Type.ime() — exact. API 28/29:
// the platform has no ime() — the classic visible-display-frame diff
// (real display height minus the occluded bottom, nav-bar-corrected,
// thresholded so the hidden state reads 0).
#if defined(SH_IOS)
float egui_cr_keyboard_height(void) {
    return _sapp.ios.kbd_height;
}
#elif defined(__ANDROID__)
#include <jni.h>
float egui_cr_dpi_scale(void); // density probe, defined below in this file

// Keyboard/screen overlap in px: read of the UI-thread push
// (EguiCrActivity.probeRefresh → shPushProbes, ~250 ms cadence). The
// cache starts at 0 (hidden) and updates within ~250 ms of a change.
static float sh_android_kbd_px(void) {
    return (float)sh_pv_kbd;
}

float egui_cr_keyboard_height(void) {
    float density = egui_cr_dpi_scale();
    if (density <= 0.0f) density = 1.0f;
    return sh_android_kbd_px() / density;
}
#else
// Desktops have no soft keyboard — the architectural no-op.
float egui_cr_keyboard_height(void) {
    return 0.0f;
}
#endif

// ---- close-to-tray ------------------------------------------------------------
// While a tray icon is live (SystemPorts::Tray), the window-close
// request hides the window instead of quitting: the process and every
// piece of app state survive, the tray menu's Show entry brings the
// window back. The interception must live here in C: sapp_cancel_quit()
// only works SYNCHRONOUSLY inside the event callback, while
// QUIT_REQUESTED is being delivered — by the time Crystal's produce
// loop drains the event ring, windowShouldClose / WM_CLOSE / the X11
// quit pump have already ordered the teardown. The event still lands
// in the ring (type QUIT_REQUESTED); Crystal reads it as "the window
// was hidden by close" (its gate mirrors g_hide_on_close).
// The flag is written on the sokol loop thread only — the setter rides
// the A→R command mailbox on the detached loop, direct on the legacy
// single-thread loop — so the plain int needs no locking.
static int g_hide_on_close = 0;

// Refuse-quit policy flag (SystemPorts::BackgroundTasks.running?,
// synced by the driver each frame): 1 = the window-close request is
// CANCELLED instead of quitting — background job fibers must survive,
// and there is no tray surface to hide to (close-to-tray off/refused).
// Same threading contract as g_hide_on_close: written on the sokol
// loop thread only (the setter rides the A→R mailbox).
static int g_block_quit = 0;
void egui_cr_window_hide(void); // platform sections / stubs below

// Swallow the pending quit and hide the window; returns 1 when it did.
// Runs inside the sokol event callback — the loop thread — so the
// platform hide takes the direct path (AppKit included).
static int sh_intercept_close(const sapp_event* ev) {
    if (ev->type != SAPP_EVENTTYPE_QUIT_REQUESTED) return 0;
    if (g_hide_on_close) {
        sapp_cancel_quit();
        egui_cr_window_hide();
        return 1;
    }
    if (g_block_quit) {
        // Jobs are running and there is no tray to hide into: keep the
        // window and the process alive. The forwarded QUIT_REQUESTED
        // event reads as "quit was refused" in Crystal (its gate
        // mirrors g_block_quit) — the app toasts why the X did nothing.
        sapp_cancel_quit();
        return 1;
    }
    return 0;
}

static void sh_event_cb(const sapp_event* ev) {
#if defined(SH_IOS)
    if (ev->type >= SAPP_EVENTTYPE_TOUCHES_BEGAN &&
        ev->type <= SAPP_EVENTTYPE_TOUCHES_CANCELLED) {
        sh_ios_handle_touch(ev);
        return;
    }
    if (ev->type == SAPP_EVENTTYPE_RESIZED) {
        // sokol's UIKit backend emits RESIZED every frame once its
        // portrait-derived dims disagree with the rotated drawable
        // (UIScreen.bounds never rotates — see sh_ios_sync_dims); the
        // real change is emitted there, dedupe the rest.
        static int seen_w = -1, seen_h = -1;
        if ((int)ev->window_width == seen_w &&
            (int)ev->window_height == seen_h) {
            return;
        }
        seen_w = (int)ev->window_width;
        seen_h = (int)ev->window_height;
    }
#endif
#if defined(__ANDROID__)
    if (ev->type >= SAPP_EVENTTYPE_TOUCHES_BEGAN &&
        ev->type <= SAPP_EVENTTYPE_TOUCHES_CANCELLED) {
        sh_handle_touch(ev);
        return;
    }
    // FULL_DETACHED phase 2: the R role — every non-touch event lands in
    // the ring for A's worker (focus tracking, the resize stamp and the
    // QUIT/generic tail live in sh_rt_event_cb; the touch synthesis
    // above already routed through sh_android_emit).
    if (sh_detached()) {
        sh_rt_event_cb(ev);
        return;
    }
#endif
#if defined(__APPLE__) && !defined(SH_IOS)
    // mouse_x/y are always valid (except during mouse lock) — keep the
    // last position for the trackpad-pinch category above.
    g_mac_mx = ev->mouse_x;
    g_mac_my = ev->mouse_y;
#endif
    // Close-to-tray: swallow the pending quit (the tray is live) and
    // hide the window; the forwarded event then reads as "window was
    // hidden", not "the app is quitting".
    sh_intercept_close(ev);
    g_event((int)ev->type, ev->mouse_x, ev->mouse_y, ev->scroll_x, ev->scroll_y,
            ev->modifiers, (unsigned)ev->mouse_button,
            (unsigned)ev->key_code, ev->char_code);
}

// The desc built by egui_cr_sapp_run on desktop. Android never uses it:
// there sokol_main returns a static desc before the Crystal program has
// even run (see below).
static sapp_desc g_main_desc;

#if defined(__ANDROID__)
// Android MSAA boot preference (the debug settings' «MSAA 4×» toggle):
// EGL is configured here in sokol_main, before the Crystal runtime
// boots — the run(msaa:) parameter cannot reach this point, so the
// DebugPage's Prefs FILE is the channel: <data>/files/egui/msaa,
// "on"/"off" (written by the debug page, same flag family as the HUD
// toggles). The data dir comes from /proc/self/cmdline (the package
// name — the process already runs under the app uid at sokol_main
// time); both the /data/data and /data/user/0 spellings are tried.
// DEFAULT OFF: 4x multi-sample coverage resolves quad edges at
// quarter-pixels (vs whole-pixel stepping at sub-px-per-frame fling
// tails), but it did NOT fix the visible scroll judder on the test
// phone while it multiplies swapchain bandwidth — an opt-in debug
// experiment now (PERFECT_SCROLL 2026-12-17).
static bool sh_android_msaa_pref(void) {
    char pkg[128];
    FILE* cmd = fopen("/proc/self/cmdline", "r");
    if (!cmd) return false;
    size_t n = fread(pkg, 1, sizeof(pkg) - 1, cmd);
    fclose(cmd);
    if (n == 0) return false;
    pkg[n] = 0; // cmdline is NUL-separated: the first field is the name
    const char* dirs[] = { "/data/user/0/%s/files/egui/msaa",
                           "/data/data/%s/files/egui/msaa" };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        char path[256];
        snprintf(path, sizeof(path), dirs[i], pkg);
        FILE* f = fopen(path, "r");
        if (f) {
            char v[8] = {0};
            size_t got = fread(v, 1, sizeof(v) - 1, f);
            fclose(f);
            if (got > 0 && strncmp(v, "on", 2) == 0) return true;
            return false; // file exists and says off (or garbage)
        }
    }
    return false;
}

// sokol_app entry point on Android: called synchronously from its own
// ANativeActivity_onCreate. The Crystal runtime CANNOT boot here: it
// would land on the activity's main thread, while every callback
// (init/frame/event/cleanup) runs on sokol's event-loop thread — the
// scheduler's fiber TLS and the GC thread registration would be bound
// to the wrong thread. So sokol_main returns a static desc and the
// actual boot happens in sh_init_cb, the first code sokol runs on its
// own thread (same pattern as android-ndk.cr's android_main).
sapp_desc sokol_main(int argc, char* argv[]) {
    (void)argc; (void)argv;
    return (sapp_desc){
        .init_cb = sh_init_cb,
        .frame_cb = sh_frame_cb,
        .event_cb = sh_event_cb,
        .cleanup_cb = sh_cleanup_cb,
        .high_dpi = true,
        // MSAA: the debug settings' file decides (see sh_android_msaa_pref
        // above); the EGL fallback in _sapp_android_init_egl handles
        // drivers without multisample configs and syncs the desc to the
        // config's ACTUAL sample count.
        .sample_count = sh_android_msaa_pref() ? 4 : 1,
        // GLES 3.0 exactly — sokol's Android default asks for 3.1, which
        // older translators reject.
        .gl = { .major_version = 3, .minor_version = 0 },
        .logger.func = slog_func,
    };
}
#endif

// Declare the run-time native-titlebar mode (decorations: :native —
// applied in sh_init_cb, see g_native_titlebar). A plain global write,
// safe to call from the Crystal thread before the loop starts.
void egui_cr_run_native_titlebar(int on) {
    g_native_titlebar = on;
}

void egui_cr_sapp_run(cr_init_cb init, cr_frame_cb frame, cr_event_cb event,
                      cr_cleanup_cb cleanup, const char* title,
                      int width, int height, int borderless, int transparent,
                      int msaa, int swap_interval) {
    g_init = init; g_frame = frame; g_event = event; g_cleanup = cleanup;
    g_borderless = borderless;
    g_transparent = transparent;
    g_msaa = sh_msaa_resolve(msaa);
    /* Debug/env override: EGUI_NOVSYNC=1 untethers the loop from the
     * compositor's present feedback (bisects swap stalls under
     * XWayland). */
    if (getenv("EGUI_NOVSYNC")) swap_interval = 0;
#if defined(SOKOL_METAL)
    // Metal's frame driver divides the display-link rate by swap_interval
    // (sokol_app _sapp_macos_mtl_start_display_link / the iOS twin in
    // _sapp_ios_mtl_start_display_link) — 0 would divide by zero.
    // Uncapped on macOS goes through the layer's displaySyncEnabled
    // instead; iOS has no such layer knob, so vsync-off is simply not
    // honored there.
    g_mtl_no_vsync = (swap_interval == 0);
    if (swap_interval < 1) swap_interval = 1;
#endif
#if defined(_SAPP_MACOS) || defined(_SAPP_IOS)
    if (sh_detached()) {
        // Detached macOS/iOS loop (inverted threads): the main thread
        // plays the R role — sokol's display-link tick replays
        // FramePackets and presents (sh_rt_frame_cb), events land in the
        // ring for A's worker (sh_rt_event_cb, incl. the composited-scroll
        // wheel interception and iOS touch synthesis). Crystal runs its
        // produce loop on its worker thread and never touches sg/UIKit
        // directly. Same desc shape as the legacy main loop below — only
        // the callbacks differ.
        sh_on_render_thread = 1; // mailbox calls in R role take the direct path
        g_main_desc = (sapp_desc){
            .init_cb = sh_rt_init_cb,
            .frame_cb = sh_rt_frame_cb,
            .event_cb = sh_rt_event_cb,
            .cleanup_cb = sh_rt_cleanup_cb,
            .width = width,
            .height = height,
            .window_title = title,
            .high_dpi = true,
            .sample_count = (transparent || g_msaa <= 1) ? 1 : g_msaa,
            .depth_format = sh_depth_resolve(transparent),
            .swap_interval = swap_interval,
            #if defined(SOKOL_METAL)
            .metal.disable_display_sync = g_mtl_no_vsync,
            #endif
            .enable_clipboard = true,
            .enable_dragndrop = true,
            .max_dropped_files = 8,
            .max_dropped_file_path_length = 8192,
            .logger.func = slog_func,
        };
        sh_env_divisor();
        sapp_run(&g_main_desc);
        sh_ai_store(&g_app_dead, 1);
        sh_wake_a(SH_WAKE_QUIT);
        return;
    }
#endif
#if defined(_SAPP_LINUX)
    // XWayland DRI3 deadlock workaround. Under rapid input, sokol's X11
    // loop (Xlib XPending/XNextEvent on the app connection) races with
    // Mesa's DRI3, which waits for Present "special events" on the SAME
    // connection (xcb_wait_for_special_event inside sg_begin_pass's
    // loader_dri3_get_buffers). When the Xlib read wins, the Present
    // event is consumed as an unknown XEvent and dropped — the wait
    // then blocks forever and the window freezes (0% CPU, no repaints;
    // reproducible by wiggling the pointer over any egui-cr app for a
    // few seconds under mutter/XWayland). Keeping DRI3 off routes buffer
    // exchange through DRI2 — still hardware accelerated — and the
    // special-event wait never happens. Scoped to XWayland (a Wayland
    // session plus an X display) and never overrides an explicit
    // LIBGL_DRI3_DISABLE from the environment.
    if (getenv("WAYLAND_DISPLAY") && getenv("DISPLAY") &&
        !getenv("LIBGL_DRI3_DISABLE")) {
        setenv("LIBGL_DRI3_DISABLE", "1", 1);
    }
#endif
#if defined(__ANDROID__)
    // Android: registration only. The event loop already runs (sokol
    // called sh_init_cb on its thread, which booted the Crystal program
    // that got us here); the static desc from sokol_main drives it.
    (void)title; (void)width; (void)height; (void)swap_interval;
#else
    g_main_desc = (sapp_desc){
        .init_cb = sh_init_cb,
        .frame_cb = sh_frame_cb,
        .event_cb = sh_event_cb,
        .cleanup_cb = sh_cleanup_cb,
        .width = width,
        .height = height,
        .window_title = title,
        // Full-resolution framebuffer on HighDPI/retina displays: without
        // this the compositor upscales a 1x framebuffer (~2x on retina) and
        // every rasterized glyph edge goes soft — text quality is dominated
        // by this, not by the rasterizer.
        .high_dpi = true,
        // MSAA: smooth circle/arc/line edges — EXCEPT in a transparent
        // window: the depth-32 ARGB fbconfigs GLX offers are single
        // sample, so with MSAA the chooser falls back to a 24-bit visual
        // and the compositor cannot blend per pixel. Transparent windows
        // trade MSAA for the 32-bit visual (Win32/macOS unaffected).
        // msaa<=1 opts out everywhere: on HighDPI the 4x multisampled
        // framebuffer costs ~100 MB of graphics memory — a plain app
        // window may not want to pay that. Higher counts (EGUI_MSAA=8)
        // request that many samples; sokol falls back to what the
        // platform's fbconfig/visual offers.
        .sample_count = (transparent || g_msaa <= 1) ? 1 : g_msaa,
        // VSync (1 = on, 0 = off): off trades tear-free presentation
        // for uncapped frame rate — the perf-measuring demos want
        // that (an FPS meter reading vsync is measuring the monitor,
        // not the app).
        // Stencil for the rounded content clip (see egui_cr_clip_mask):
        // the mask/unmask raw draws REPLACE stencil values the content
        // pipelines then test (EQUAL 1). Skipped for transparent
        // windows — the ARGB fbconfigs GLX offers are scarce enough
        // without a stencil constraint (their rounded corners fall
        // back to the platform window shape + rect scissor).
        .depth_format = sh_depth_resolve(transparent),
        .swap_interval = swap_interval,
        #if defined(SOKOL_METAL)
        // VSync-off arrived as swap_interval=0 (EGUI_NOVSYNC or the vsync:
        // false run option) — Metal can't take 0 (display-link rate
        // division, see egui_cr_sapp_run), the layer knob carries it.
        .metal.disable_display_sync = g_mtl_no_vsync,
        #endif
        .enable_clipboard = true, // SystemPorts::Clipboard (sapp_set/get_clipboard_string)
        .enable_dragndrop = true, // Event.dropped_files (drop.enabled gates the FILES_DROPPED event)
        .max_dropped_files = 8,
        .max_dropped_file_path_length = 8192,
        .logger.func = slog_func,
    };
    // EGUI_FPS_DIVISOR=N: runtime divisor seeded before the loop starts
    // (floating_fps.md) — the first display-link / context setup reads it.
    sh_env_divisor();
    sapp_run(&g_main_desc);
#endif
}

// The sgl vertex cap, mirrored into the sgl_setup call below (and the
// tick sampler's overflow warning). Past the cap sokol_gl silently
// drops geometry — the "elements disappear" bug on tessellation-heavy
// frames (see sh_rt_frame_cb's overflow warning).
//
// The default is 4M vertices (~96 MB of vertex buffer): a
// very_long_scroll startup tick alone tessellates 2.1M verts, so the
// old 256k default dropped whole tiles — the cap now covers the heavy
// frames instead of losing their geometry. Crossing the old default
// (SH_SGL_VERTEX_CAP_STD, below) is still reported — as a heavy-frame
// note, not a drop warning.
//
// EGUI_SGL_VERTEX_CAP overrides the cap at init time (the sgl vertex
// buffer is one sg_buffer of cap*24 bytes, immutably sized at
// sgl_setup — sokol_gl cannot grow it mid-run). Clamped to [64k, 4M]:
// below 64k is sokol_gl's own default territory, above 4M frames that
// need it are a tessellation problem, not a cap problem.
#define SH_SGL_VERTEX_CAP_STD (1 << 18)
#define SH_SGL_VERTEX_CAP (1 << 22)
static int g_sgl_vertex_cap = SH_SGL_VERTEX_CAP;

static int sh_vertex_cap_resolve(void) {
    const char* env = getenv("EGUI_SGL_VERTEX_CAP");
    if (env && *env) {
        char* end = NULL;
        long v = strtol(env, &end, 10);
        if (end != env && v >= (1 << 16)) {
            if (v > (1 << 22)) v = 1 << 22;
            return (int)v;
        }
    }
    return SH_SGL_VERTEX_CAP;
}

void egui_cr_gfx_init(void) {
#if defined(__ANDROID__)
    // DBG (splash-лаг crash): sg_setup момент + поток
    __android_log_print(ANDROID_LOG_INFO, "egui_cr_io",
        "DBG gfx_init (sg_setup) tid=%d", (int)gettid());
#endif
    sg_setup(&(sg_desc){
        .environment = sglue_environment(),
        // Defaults are 128 images / 256 views — an icon-catalog frame
        // alone rasters hundreds of Svg textures (see Svg#paint), and
        // sg_make_image past the pool fails with IMAGE_POOL_EXHAUSTED
        // (icons silently fall back to the slow vector path). The
        // pools are preallocated slot arrays, and sokol returns a
        // destroyed slot only a few frames later — budget for the
        // working set PLUS that in-flight tail. The pools are
        // preallocated slot arrays — a few hundred KB.
        // Buffers: default is 128 slots, but the SDF instance ring alone
        // takes 64 (SH_SDF_RING) and doubles on heavy frames — the first
        // grow past 64 exhausts the default pool (BUFFER_POOL_EXHAUSTED,
        // then an invalid handle in sg_apply_bindings panics validation).
        // Budget like the image pool above: slots are cheap preallocated
        // array entries; the backing memory is only the ring's ~224 KB
        // per actually created buffer.
        .buffer_pool_size = 1024,
        .image_pool_size = 4096,
        .view_pool_size = 4096,
        // The default 64 was already near-exhaustion (each sgl pipeline
        // is ~5 sg pipelines across primitive types; the 2D set + SDF/
        // mask/kawase/video + one pipeline per context) — the GPU-scroll
        // twins tipped it over (PIPELINE_POOL_EXHAUSTED). Slots are cheap.
        .pipeline_pool_size = 256,
        .logger.func = slog_func,
    });
    sgl_setup(&(sgl_desc_t){
        // Past sokol_gl's 64k-vertex default, geometry is silently
        // dropped (_sgl_next_vertex error path). The working cap is
        // 4M verts (~96 MB) so tessellation-heavy frames (very_long_scroll:
        // a 2.1M-vert startup tick) render whole instead of losing
        // tiles; crossing the old 256k default is reported by the tick
        // sampler as a heavy-frame note. The SDF instanced path never
        // comes close. EGUI_SGL_VERTEX_CAP overrides the cap (see
        // sh_vertex_cap_resolve above).
        .max_vertices = g_sgl_vertex_cap = sh_vertex_cap_resolve(),
        .max_commands = 1 << 16,
        // Must match the swapchain sample count requested in
        // egui_cr_sapp_run, or sokol_gfx validation fails.
        .sample_count = sapp_sample_count(),
        // Color/depth formats from the actual environment (sokol_app
        // defaults the swapchain to a DEPTH attachment in this vendor
        // version). Without a depth format here, sokol_gl patches every
        // pipeline to depth-format NONE and disables depth writes — fine
        // for 2D, but the depth-tested 3D pipelines below would silently
        // render without depth. 2D pipelines stay unaffected: sg defaults
        // depth compare to ALWAYS with writes off, which the GL backend
        // reduces to a no-op.
        .color_format = sglue_environment().defaults.color_format,
        .depth_format = sglue_environment().defaults.depth_format,
        .logger.func = slog_func,
    });
}

FONScontext* egui_cr_sfons_create(int width, int height) {
    return sfons_create(&(sfons_desc_t){ .width = width, .height = height });
}

// Window clear color — defaults to the dark theme's base surface; the
// Crystal side pushes the active theme's panel fill each frame
// (egui_cr_set_clear_color), so a theme swap also swaps the backdrop.
static float g_clear[4] = { 0.075f, 0.075f, 0.08f, 1.0f };

#if defined(_SAPP_LINUX)
// forward: called from egui_cr_set_clear_color, defined below.
static void sh_x11_sync_window_background(float r, float g, float b);
#endif

void egui_cr_set_clear_color(float r, float g, float b, float a) {
    g_clear[0] = r;
    g_clear[1] = g;
    g_clear[2] = b;
    g_clear[3] = a;
#if defined(_SAPP_LINUX)
    if (!sh_run_direct()) { sh_post_clear_color(); return; }
    sh_x11_sync_window_background(r, g, b);
#endif
}

#if defined(_SAPP_LINUX)
// Resize-exposure backdrop: XCreateWindow passes no CWBackPixel, so the
// window background is None — when the WM grows the window ahead of the
// next glXSwapBuffers (X11 has no resize sync without the app-side
// _NET_WM_SYNC_REQUEST counter), the newly exposed strip is undefined
// content, which the compositor paints black. Keep the background pixel
// in sync with the clear color so the gap shows the theme's panel fill
// instead. The visual never changes, so its channel masks are cached
// after the first query; XSetWindowBackground itself is fire-and-forget.
static int sh_bg_cached = 0;
static int sh_bg_depth;
static unsigned long sh_bg_red_mask, sh_bg_green_mask, sh_bg_blue_mask;
static int sh_bg_set = 0;
static unsigned long sh_bg_pixel;

static unsigned long sh_x11_pack(unsigned long mask, int v8) {
    if (!mask) return 0;
    unsigned long m = mask;
    int shift = 0;
    while (!(m & 1)) { m >>= 1; shift++; }
    return (((unsigned long)v8 * m + 127) / 255) << shift; // m == 2^n - 1
}

static void sh_x11_sync_window_background(float r, float g, float b) {
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    if (!sh_bg_cached) {
        XWindowAttributes wa;
        if (!XGetWindowAttributes(dpy, win, &wa) || !wa.visual) return;
        sh_bg_red_mask = wa.visual->red_mask;
        sh_bg_green_mask = wa.visual->green_mask;
        sh_bg_blue_mask = wa.visual->blue_mask;
        sh_bg_depth = wa.depth;
        sh_bg_cached = 1;
    }
    // Masks cover RGB only; on a depth-32 ARGB visual (transparent
    // windows) the alpha bits stay 0, so the exposed strip is fully
    // transparent — exactly what the transparent clear color wants.
    unsigned long px =
        sh_x11_pack(sh_bg_red_mask,   (int)(r * 255.0f + 0.5f)) |
        sh_x11_pack(sh_bg_green_mask, (int)(g * 255.0f + 0.5f)) |
        sh_x11_pack(sh_bg_blue_mask,  (int)(b * 255.0f + 0.5f));
    if (!sh_bg_set || px != sh_bg_pixel) {
        XSetWindowBackground(dpy, win, px);
        sh_bg_pixel = px;
        sh_bg_set = 1;
    }
}

// --- _NET_WM_SYNC_REQUEST (EWMH resize synchronization) ---------------------
//
// Without it an X11 resize is unsynchronized with rendering: the WM
// grows the X window at its own pace while the client learns the new
// size one frame late — every step of an interactive resize leaves a
// composited frame where the newly exposed strip has no backing buffer
// (only the window background pixel, see sh_x11_sync_window_background
// — fully transparent for transparent windows, hence the resize
// flicker of bin/terminal and bin/splash). The EWMH protocol lets the
// client throttle the WM instead (classic, non-extended flavor — what
// mutter/kwin drive; see mutter's meta-sync-counter.c):
//
//   1. the client creates an XSync counter and publishes its xid in
//      the _NET_WM_SYNC_REQUEST_COUNTER property of the toplevel
//      window (ONE value: two values would select the "extended"
//      flavor with its odd/even frame-drawn bookkeeping);
//   2. during an interactive resize the WM applies the new size to the
//      X window and sends a WM_PROTOCOLS/_NET_WM_SYNC_REQUEST
//      ClientMessage carrying the serial the counter must reach;
//   3. after presenting a frame at the new size the client sets the
//      counter to that serial (XSyncSetCounter — no round trip);
//   4. the WM watches an XSyncAlarm on the counter and does not apply
//      the NEXT resize step until the serial is reached — the window
//      only ever grows once a frame of the current size exists.
//
// sokol owns the X event loop and drops the WM's ClientMessage, so the
// vendored sokol_app.h taps every raw XEvent through
// egui_cr_x11_event_hook (the same patch pattern as the pre-map hook);
// the hook only records the requested serial. WMs without sync support
// ignore the property and none of this ever fires.
#include <X11/extensions/sync.h>

static XSyncCounter sh_sync_counter = None;
static XSyncValue sh_sync_set;            // counter value we last wrote
static unsigned long long sh_sync_target; // serial the WM asked for
static int sh_sync_target_seen;
// sh_now() of the still-unconfirmed target (defined with the atomics
// below; forward-declared so this section can time the deadline).
static double sh_now(void);
static double sh_sync_target_at;

static void sh_x11_sync_request_init(void) {
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    Atom counter_atom = XInternAtom(dpy, "_NET_WM_SYNC_REQUEST_COUNTER", False);
    if (counter_atom == None) return;
    int major = 3, minor = 0; // 3.0: alarms; anything ≥3.1 also fine
    if (!XSyncInitialize(dpy, &major, &minor)) return;
    XSyncValue zero;
    XSyncIntToValue(&zero, 0);
    sh_sync_counter = XSyncCreateCounter(dpy, zero);
    if (sh_sync_counter == None) return;
    sh_sync_set = zero;
    long counter = (long)sh_sync_counter;
    XChangeProperty(dpy, win, counter_atom, XA_CARDINAL, 32,
                    PropModeReplace, (unsigned char*)&counter, 1);
}

// egui_cr_x11_event_hook (vendor/sokol/sokol_app.h patch): the WM's
// _NET_WM_SYNC_REQUEST notice arrives as a WM_PROTOCOLS ClientMessage
// on the toplevel window — record its serial for #confirm below.
void egui_cr_x11_event_hook(XEvent* event) {
    if (!sh_sync_counter || event->type != ClientMessage) return;
    XClientMessageEvent* cm = &event->xclient;
    Display* dpy = (Display*)sapp_x11_get_display();
    if (!dpy) return;
    static Atom protocols, sync_request;
    if (!protocols) {
        protocols = XInternAtom(dpy, "WM_PROTOCOLS", False);
        sync_request = XInternAtom(dpy, "_NET_WM_SYNC_REQUEST", False);
        if (!protocols || !sync_request) return;
    }
    if (cm->message_type != protocols ||
        (Atom)cm->data.l[0] != sync_request) return;
    sh_sync_target = (unsigned long long)(uint32_t)cm->data.l[2] |
                     ((unsigned long long)(uint32_t)cm->data.l[3] << 32);
    sh_sync_target_at = sh_now();
    sh_sync_target_seen = 1;
}

// End of frame_cb: this frame's pass is committed (egui_cr_end_pass →
// sg_commit) and sokol swaps right after — a frame at the CURRENT size
// is on its way out, so the pending resize can be released. XSync-
// SetCounter is fire-and-forget; skipped entirely when no request is
// outstanding (zero cost on idle frames).
//
// (presented_w, presented_h) is the size of the frame being swapped
// out — the packet's framebuffer on the detached path, the live window
// on the legacy one. The counter is released only when that frame
// matches the CURRENT window size: until then the WM must not grow the
// window past content that already exists, which is what keeps an
// expanding resize free of the unbacked strip (the engine leads, the
// window follows). A 100 ms deadline releases the hold anyway — a
// stalled frame producer must not freeze an interactive resize (the
// WM's own watchdog is far blunter: mutter waits a full second, then
// stops syncing the window altogether).
static void sh_x11_sync_request_confirm(int presented_w, int presented_h) {
    if (!sh_sync_counter || !sh_sync_target_seen) return;
    unsigned long long set = (unsigned long long)(uint32_t)XSyncValueLow32(sh_sync_set) |
                             ((unsigned long long)(uint32_t)XSyncValueHigh32(sh_sync_set) << 32);
    if (sh_sync_target == set) return;
    Display* dpy = (Display*)sapp_x11_get_display();
    if (!dpy) return;
    if (presented_w > 0 && presented_h > 0 &&
        (presented_w != sapp_width() || presented_h != sapp_height()) &&
        sh_now() - sh_sync_target_at < 0.1) {
        if (getenv("EGUI_FRAME_DEBUG"))
            fprintf(stderr, "[sync] hold resize: presented %dx%d, window %dx%d\n",
                    presented_w, presented_h, sapp_width(), sapp_height());
        return; // frame not at the WM's size yet — hold the resize step
    }
    if (getenv("EGUI_FRAME_DEBUG") && sh_sync_target_seen)
        fprintf(stderr, "[sync] release resize at %dx%d%s\n", presented_w,
                presented_h,
                sh_now() - sh_sync_target_at >= 0.1 ? " (deadline)" : "");
    XSyncValue value;
    XSyncIntsToValue(&value, (int)(uint32_t)sh_sync_target,
                     (int)(uint32_t)(sh_sync_target >> 32));
    XSyncSetCounter(dpy, sh_sync_counter, value);
    sh_sync_set = value;
}
#endif

// Legacy-path EGUI_SHOT capture (same PPM format as sh_shot): a few
// early end_pass frames, for A/B against the detached replay path.
// Win32: sokol's GL backend declares the GL entry points as its own
// static loader pointers but not the GL 1.1 enums — declare the few
// constants the capture helpers use. The GL3
// glBindFramebuffer(GL_READ_FRAMEBUFFER, …) is skipped there — the
// default framebuffer is the read target anyway.
// GL backends only: under SOKOL_VULKAN there are no GL entry points at
// all — capture is debug tooling, so it degrades to a no-op there.
#if defined(_SAPP_WIN32) && !defined(SOKOL_VULKAN)
#define GL_PACK_ALIGNMENT 0x0D05
#define GL_RGB            0x1907
#define GL_UNSIGNED_BYTE  0x1401
// glReadPixels is GL 1.1 (exported by opengl32.dll, which Crystal links)
// but sokol's private Win32 loader doesn't declare it — MSVC would take
// it as an implicit-declaration warning; declare it properly instead.
extern void glReadPixels(int x, int y, int w, int h, unsigned format,
                         unsigned type, void* data);
#endif

#if defined(SOKOL_METAL) && defined(__APPLE__) && !defined(SH_IOS)
// Metal frame readback for the capture paths (EGUI_SHOT PPM dumps, the
// one-shot --screenshot): there is no glReadPixels twin — the frame's
// drawable texture is read CPU-side instead. Two-phase: the first grab
// call RETAINS the just-committed frame's drawable (g_mtl_frame_drawable,
// stashed by egui_cr_begin_pass) and answers "not yet"; the actual
// getBytes happens on a later call (the next frame's hook), when that
// frame's command buffer has long completed — the blocking read never
// races in-flight GPU work. Sokol's layer is framebufferOnly=false
// (egui-cr patch in sokol_app.h) and BGRA8Unorm with a top-left origin,
// so the output is top-down RGBA8. A size/format mismatch releases the
// drawable and answers false (the caller retries with a fresh frame).
#include <Metal/Metal.h>
static id g_mtl_shot_drawable; // id<CAMetalDrawable>, retained between phases
// The frame's own drawable (see egui_cr_begin_pass, which stashes it).
static id g_mtl_frame_drawable; // id<CAMetalDrawable>
static bool sh_mtl_grab_rgba(int w, int h, unsigned char* topdown_rgba) {
    if (getenv("EGUI_SHOT_DEBUG"))
        fprintf(stderr, "[shot] grab phase: shot_dw=%p frame_dw=%p\n",
                (void*)g_mtl_shot_drawable, (void*)g_mtl_frame_drawable);
    if (g_mtl_shot_drawable == nil) {
        if (g_mtl_frame_drawable == nil) return false;
        g_mtl_shot_drawable = [g_mtl_frame_drawable retain];
        return false;
    }
    bool ok = false;
    id<MTLTexture> tex = [(id<CAMetalDrawable>)g_mtl_shot_drawable texture];
    if (tex != nil && (int)tex.width == w && (int)tex.height == h &&
        tex.pixelFormat == MTLPixelFormatBGRA8Unorm) {
        // Blit the drawable into a private texture through OUR command
        // buffer, then read the copy. A direct getBytes on the drawable
        // texture can block FOREVER (observed on arm64: the read races
        // the drawable's presentation/compositor usage — the blocking
        // sync inside getBytes never returns). Our own buffer gives
        // waitUntilCompleted a well-defined end; the blit itself runs
        // long after the frame's GPU work finished (phase 2 is a frame
        // later).
        id<MTLDevice> dev = tex.device;
        MTLTextureDescriptor* td = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
            width:(NSUInteger)w height:(NSUInteger)h mipmapped:NO];
        id<MTLTexture> copy = [dev newTextureWithDescriptor:td];
        id<MTLCommandQueue> q = dev ? [dev newCommandQueue] : nil;
        if (copy && q) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:tex toTexture:copy];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            MTLRegion region = MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h);
            [copy getBytes:topdown_rgba bytesPerRow:(NSUInteger)w * 4
                fromRegion:region mipmapLevel:0];
            ok = true;
        }
        [copy release];
        [q release];
        if (ok) {
            for (size_t i = 0; i < (size_t)w * h * 4; i += 4) { // BGRA → RGBA
                unsigned char b = topdown_rgba[i];
                topdown_rgba[i] = topdown_rgba[i + 2];
                topdown_rgba[i + 2] = b;
            }
        }
    }
    [g_mtl_shot_drawable release];
    g_mtl_shot_drawable = nil;
    return ok;
}
#endif // SOKOL_METAL mac readback helper

static void sh_shot_legacy(void) {
#if defined(SOKOL_VULKAN)
    return; // no GL entry points on the Vulkan backend (debug tool only)
#elif defined(SOKOL_METAL) && defined(SH_IOS)
    return; // iOS Metal: the layer is framebufferOnly — no CPU-readable
            // drawable, the capture paths stay off (EGUI_SHOT crashed on
            // the GLES3 path anyway; debug tooling, see METAL.md)
#elif defined(SOKOL_METAL) && defined(__APPLE__) && !defined(SH_IOS)
    static const char* dir;
    static int idx;
    static const int ticks[] = {15, 40, 80};
    if (!dir) { dir = getenv("EGUI_SHOT"); if (!dir) dir = (const char*)-1; }
    if ((intptr_t)dir == -1 || idx >= 3) return;
    static uint32_t count;
    count++;
    if (count < (uint32_t)ticks[idx]) return;
    int w = sapp_width(), h = sapp_height();
    if (w <= 0 || h <= 0) return;
    // First call only retains the drawable (sh_mtl_grab_rgba's two-phase
    // contract); the dump lands on the next frame's call.
    unsigned char* rgba = (unsigned char*)malloc((size_t)w * h * 4);
    if (!rgba) { idx++; return; }
    if (!sh_mtl_grab_rgba(w, h, rgba)) { free(rgba); return; }
    char path[512];
    snprintf(path, sizeof path, "%s/legacy_%d.ppm", dir, ticks[idx]);
    FILE* f = fopen(path, "wb");
    if (f) {
        fprintf(f, "P6\n%d %d\n255\n", w, h);
        for (int y = 0; y < h; y++) { // Metal origin is top-left: no flip
            for (int x = 0; x < w; x++)
                fwrite(rgba + ((size_t)y * w + x) * 4, 1, 3, f);
        }
        fclose(f);
    }
    free(rgba);
    idx++;
#else
    static const char* dir;
    static int idx;
    static const int ticks[] = {15, 40, 80};
    if (!dir) { dir = getenv("EGUI_SHOT"); if (!dir) dir = (const char*)-1; }
    if ((intptr_t)dir == -1 || idx >= 3) return;
    static uint32_t count;
    count++;
    if (count < (uint32_t)ticks[idx]) return;
    int w = sapp_width(), h = sapp_height();
    if (w <= 0 || h <= 0) return;
    char* px = (char*)malloc((size_t)w * h * 3);
    if (!px) { idx++; return; }
    #if !defined(_SAPP_WIN32)
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    #endif
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, w, h, GL_RGB, GL_UNSIGNED_BYTE, px);
    char path[512];
    snprintf(path, sizeof path, "%s/legacy_%d.ppm", dir, ticks[idx]);
    FILE* f = fopen(path, "wb");
    if (f) {
        fprintf(f, "P6\n%d %d\n255\n", w, h);
        for (int y = h - 1; y >= 0; y--)
            fwrite(px + (size_t)y * w * 3, 1, (size_t)w * 3, f);
        fclose(f);
    }
    free(px);
    idx++;
#endif // !SOKOL_VULKAN
}

// Framebuffer size of the pass in progress (both paths) — the mesh3d
// restore step needs it to re-establish the default pixel-space
// viewport after a 3D draw.
static int g_fb_w, g_fb_h;

#if defined(SOKOL_GLCORE) && defined(__APPLE__) && !defined(SH_IOS)
// macOS 26: AppKit's update-cycle thread can run drawRect (the whole
// frame) with the GL context not current — sokol_app's frame entry
// skips such frames, but the context can ALSO go nil MID-frame, while
// AppKit's launch/window activity owns it. The only safe response is
// to skip the GL work: stealing the context back (makeCurrentContext
// from under AppKit's feet) corrupted its state (objc autorelease-pool
// crashes). Dropping is benign — sokol_gl buffers geometry on the CPU,
// texture ids of 0 mean "retry next frame", and an abandoned sg pass
// is closed lazily by the next successful begin_pass (see g_pass_open).
// Metal (BACKEND=metal) has no shared-current-context concept — sokol's
// command buffers own the work — so the guard is GL-only.
static bool sh_gl_ok(void) {
    return [NSOpenGLContext currentContext] != nil;
}
#else
static bool sh_gl_ok(void) { return true; }
#endif

// Lazy sokol resource creation (samplers, white texture, pipelines)
// can run from TWO threads at once: AppKit's update-cycle thread may
// run a whole drawRect while the main loop is mid-frame (macOS 26 —
// see sh_gl_ok above). sokol's resource pools are not thread-safe —
// two racing sg_make_* calls hand out the same pool slot and assert
// (slot state != ALLOC, observed as a launch-time abort in the
// lottie demos). One mutex serializes the lazy creators; creation
// also requires a current GL context on the calling thread (defer
// otherwise — that frame's pass is dropped anyway). Other platforms
// run every frame callback on one thread: no lock needed.
#if defined(__APPLE__) && !defined(SH_IOS)
#include <pthread.h>
static pthread_mutex_t g_lazy_lock = PTHREAD_MUTEX_INITIALIZER;
#define SH_LAZY_LOCK()   pthread_mutex_lock(&g_lazy_lock)
#define SH_LAZY_UNLOCK() pthread_mutex_unlock(&g_lazy_lock)
#else
#define SH_LAZY_LOCK()   do {} while (0)
#define SH_LAZY_UNLOCK() do {} while (0)
#endif

// The backend's pixels_per_point source. Desktop: sokol's own dpi
// scale. Android: sapp_dpi_scale() is hardcoded to 1.0 there, so the
// AConfiguration density probe (sh_android_init_ppp) owns the value.
float egui_cr_dpi_scale(void) {
#if defined(__ANDROID__)
    return g_android_ppp;
#else
    return sapp_dpi_scale();
#endif
}

// True while an sg pass was begun but not ended (an abandoned frame —
// see sh_gl_ok). The next successful begin_pass closes it first: sokol
// asserts on beginning a pass while the previous is still open.
static bool g_pass_open;

// --logfps GPU sampling (bodies live in the bench section far below,
// next to the tick sampler they share): begin/end_pass on the DIRECT
// path wrap the app's own pass in a GL_TIME_ELAPSED query.
static int sh_bench_sampling(void);
static void sh_gpu_drain_direct(void);
static void sh_gpu_begin(void);
static void sh_gpu_end(void);

void egui_cr_begin_pass(int w, int h) {
    g_fb_w = w;
    g_fb_h = h;
    if (!sh_run_direct()) { egui_cr_pkt_begin(w, h); return; }
    // Frame dropped (nil context — see sh_gl_ok): no GL here. An
    // abandoned pass from an earlier frame stays open; close it when
    // drawing becomes possible again, not now.
    if (!sh_gl_ok()) return;
    if (g_pass_open) { sg_end_pass(); sg_commit(); sh_draw_note(); g_pass_open = false; }
    sh_new_frame_arm(1); // the direct frame carries the app's live output
    sh_sdf_reset(); // deferred SDF batches from the abandoned frame die
#if defined(SH_VIDEO_UPLOAD)
    // VideoToolbox plane upload / Metal zero-copy wrap — must run OUTSIDE
    // a pass (sokol rule), newest frame per tick (VALIDATE_UPDIMG_ONCE).
    // See sh_video_flush.
    sh_video_flush();
#endif
    // Direct path: nothing else keeps g_pkt_ppp fresh (egui_cr_set_ppp
    // is only called by the detached produce loop), yet the mesh3d
    // restore divides by it — a stale 0 turns the restored ortho into
    // NaN and silently drops every 2D draw after the first 3D mesh.
    // Refresh from the live dpi scale every frame.
    float d = egui_cr_dpi_scale();
    if (d > 0.0f) g_pkt_ppp = d;
    // --logfps silent sampling (direct path): retire finished GPU
    // queries into the ring, then open this frame's around the whole
    // pass (begin_pass → end_pass's commit). Same query machinery the
    // detached bench graph uses — the poll is non-blocking.
    if (sh_bench_sampling()) {
        sh_gpu_drain_direct();
        sh_gpu_begin();
    }
#if defined(SH_IOS) && !defined(SOKOL_METAL)
    // sgl_draw() leaves the scissor box at the frame's last clip rect,
    // and on the GLES3 backend the pass clear respects the scissor —
    // the backdrop then only clears inside that stale rect (black
    // background / "ghost" trails). _sg_gl_begin_pass resets the box
    // to the full pass itself, but only AFTER this point: pre-reset it
    // here too. NOTE: the GL_SCISSOR_TEST stays ENABLED — sokol only
    // enables it once at sg_setup (nothing re-enables it per pass), so
    // a glDisable here would silently kill scissoring for the ENTIRE
    // frame (the iOS "fills paint outside the clip" bug). Metal's pass
    // clear does not read the GL scissor — nothing to do there.
    glScissor(0, 0, w, h);
#endif
    sg_pass pass = {
        .swapchain = sglue_swapchain(),
        .action = {
            .colors[0] = {
                .load_action = SG_LOADACTION_CLEAR,
                .clear_value = { g_clear[0], g_clear[1], g_clear[2], g_clear[3] },
            },
        },
    };
#if defined(SOKOL_METAL) && defined(__APPLE__) && !defined(SH_IOS)
    if (pass.swapchain.metal.current_drawable) {
        [g_mtl_frame_drawable release];
        g_mtl_frame_drawable =
            [(id<CAMetalDrawable>)pass.swapchain.metal.current_drawable retain];
    }
#endif
    sg_begin_pass(&pass);
    g_pass_open = true;
}

void egui_cr_end_pass(void) {
    if (!sh_run_direct()) { egui_cr_pkt_publish(); return; }
    // Context gone nil mid-frame: abandon the frame WITHOUT GL — no
    // rebind-steal (that corrupted AppKit state), no sgl_draw/commit.
    // The pass stays open and is closed by the next begin_pass; the
    // sgl command buffer rewinds at the next real sgl_draw. (g_pass_open
    // also covers the frame whose begin_pass was skipped entirely.)
    if (!sh_gl_ok() || !g_pass_open) return;
    // SDF batches stashed mid-frame draw interleaved with the sgl
    // layers (sh_sdf_frame); plain sgl_draw() when none were.
    float d = g_pkt_ppp > 0.0f ? g_pkt_ppp : 1.0f;
    // Blur chains need NO pass open: suspend the frame pass for the
    // offscreen phase, then resume with LOAD. The legacy path's
    // GL/D3D11/GLES swapchains survive a suspend+resume (the default
    // framebuffer / swap views re-fetch identically); the Metal apps
    // all run DETACHED and never reach this code — on Metal a resumed
    // swapchain pass draws into a fresh nextDrawable (see
    // sh_blur_chain), which is why the detached path runs the chains
    // BEFORE the pass instead.
    if (sh_blur_pending()) {
        sg_end_pass();
        sh_blur_chains_run((float)g_fb_w / d, (float)g_fb_h / d);
        sg_begin_pass(&(sg_pass){
            .swapchain = sglue_swapchain(),
            .action = {
                .colors[0] = {.load_action = SG_LOADACTION_LOAD},
                .depth = {.load_action = SG_LOADACTION_LOAD},
                .stencil = {.load_action = SG_LOADACTION_LOAD},
            },
        });
    }
    sh_sdf_frame((float)g_fb_w / d, (float)g_fb_h / d);
    sg_end_pass();
    sg_commit();
    sh_draw_note();
    g_pass_open = false;
    // --logfps: close this frame's GPU timer query (opened in
    // begin_pass). Result retires on a later frame — sh_gpu_poll.
    if (sh_bench_sampling()) sh_gpu_end();
    sh_screenshot_try(g_fb_w, g_fb_h);
    sh_shot_legacy();
}

// A pass that only clears the framebuffer to g_clear — the backdrop the
// window should show from its very first presented tick, before Crystal
// has produced any draw ops (font parsing and the first app update +
// glyph bake are the visible part of a second on large apps).
static void sh_clear_pass(void) {
    sh_new_frame_arm(0); // backdrop clear — no app data yet, not a new frame
    sg_begin_pass(&(sg_pass){
        .swapchain = sglue_swapchain(),
        .action = {
            .colors[0] = {
                .load_action = SG_LOADACTION_CLEAR,
                .clear_value = { g_clear[0], g_clear[1], g_clear[2], g_clear[3] },
            },
        },
    });
    sg_end_pass();
    sg_commit();
    sh_draw_note();
}

// --- per-pixel window transparency -----------------------------------------
//
// The transparent-window platform setup (applied in init_cb when the
// egui_cr_sapp_run flag is set): the swapchain alpha becomes the window
// alpha, so pixels the app leaves at a=0 show the desktop through.
//
//   X11: nothing to do — with sample_count 1 the GLX chooser picks an
//     alpha-capable fbconfig backed by a depth-32 ARGB visual, and the
//     compositing manager blends the window per pixel.
//   Win32: DWM ignores a WGL swapchain's alpha unless blur-behind is
//     enabled with an EMPTY region (the classic per-pixel-alpha OpenGL
//     trick, same as winit). dwmapi is loaded dynamically so no link
//     dependency is added.
//   macOS: NSWindow opaque=NO + a clear background color.

#if defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#define SH_DWM_BB_ENABLE     0x1
#define SH_DWM_BB_BLURREGION 0x2
typedef struct {
    DWORD dwFlags;
    BOOL  fEnable;
    HRGN  hRgnBlur;
    BOOL  fTransitionOnMaximized;
} SH_DWM_BLURBEHIND;

void egui_cr_set_transparent(void) {
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    HMODULE dwm = LoadLibraryA("dwmapi.dll");
    if (!dwm) return;
    typedef HRESULT (WINAPI *PFN_DwmEnableBlurBehindWindow)(HWND, const SH_DWM_BLURBEHIND*);
    PFN_DwmEnableBlurBehindWindow f = (PFN_DwmEnableBlurBehindWindow)
        GetProcAddress(dwm, "DwmEnableBlurBehindWindow");
    if (!f) return;
    SH_DWM_BLURBEHIND bb;
    memset(&bb, 0, sizeof(bb));
    bb.dwFlags = SH_DWM_BB_ENABLE | SH_DWM_BB_BLURREGION;
    bb.fEnable = TRUE;
    bb.hRgnBlur = CreateRectRgn(0, 0, -1, -1); // empty = whole window
    f(hwnd, &bb);
    DeleteObject(bb.hRgnBlur);
}

#elif defined(__APPLE__)

#if defined(SH_IOS)
// iOS: no NSWindow; the GLKView composites its own alpha — nothing to do.
void egui_cr_set_transparent(void) {}
#else
void egui_cr_set_transparent(void) {
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return;
    win.opaque = NO;
    win.backgroundColor = [NSColor clearColor];
#if defined(SOKOL_METAL)
    // The Metal surface equivalent of the NSOpenGL surface-opacity knob:
    // a non-opaque CAMetalLayer makes the window server blend the
    // framebuffer alpha (premultiplied by the alpha pipelines) over the
    // desktop. Runtime-settable — sokol_app created it opaque from
    // composite_mode, which the shim doesn't control at desc-build time.
    CAMetalLayer* layer = (CAMetalLayer*)win.contentView.layer;
    if ([layer isKindOfClass:[CAMetalLayer class]]) layer.opaque = NO;
#else
    // The GL surface itself defaults to "opaque": the window server then
    // ignores the framebuffer alpha and pixels cleared to a=0 composite
    // black instead of showing the desktop. Opting the surface out is
    // what actually turns the swapchain alpha into the window alpha
    // (same call SDL/winit make for transparent GL windows).
    NSOpenGLView* view = (NSOpenGLView*)win.contentView;
    NSOpenGLContext* ctx = view.openGLContext;
    GLint surface_opacity = 0;
    [ctx setValues:&surface_opacity forParameter:NSOpenGLContextParameterSurfaceOpacity];
#endif
}
#endif

#else

// X11: handled by the visual choice alone (see above).
void egui_cr_set_transparent(void) {}

#endif

#if defined(__ANDROID__)
// drag&drop does not exist there, but under the detached loop the real
// egui_cr_drop_payload_free comes with the event ring (detached section);
// on the legacy Android loop the ring is compiled out only for
// non-detached platforms — Android always has it now, so no stub is
// needed here.
#endif

// Present the backdrop color once, right after gfx init and BEFORE the
// heavy startup work (font parsing, first app update + glyph bake).
// sokol swaps no earlier than the END of the first frame callback, so
// without this the freshly mapped window shows an uninitialized (black)
// framebuffer for the whole startup. Detached path: a no-op — the
// render thread clears every pre-packet tick instead (sh_rt_frame).
#if defined(_WIN32)

void egui_cr_present_clear(void) {
    if (!sh_run_direct()) return;
    sh_clear_pass();
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    // CS_OWNDC (sokol's window class): this IS the DC the WGL context
    // was created on, so swapping here presents the cleared buffer.
    HDC dc = GetDC(hwnd);
    if (dc) { SwapBuffers(dc); ReleaseDC(hwnd, dc); }
}

#elif defined(__APPLE__)

#if defined(SH_IOS)
// iOS: GLKViewController drives presents; the clear happens on the first
// display-link tick anyway.
void egui_cr_present_clear(void) {}
#else
void egui_cr_present_clear(void) {
    if (!sh_run_direct()) return;
    sh_clear_pass();
#if defined(SOKOL_METAL)
    // Metal: ending the default pass presents the drawable itself — no
    // context flush needed (the GL branch below works around NSOpenGL's
    // makeCurrent/flushBuffer contract).
#else
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    NSOpenGLView* view = win ? (NSOpenGLView*)win.contentView : NULL;
    NSOpenGLContext* ctx = view ? view.openGLContext : NULL;
    if (ctx) { [ctx makeCurrentContext]; [ctx flushBuffer]; }
#endif
}
#endif

#else

// X11: no mid-init swap — sokol presents through its own GLXWindow, and
// touching glXSwapBuffers from outside its loop is fragile. The pre-map
// hook (egui_cr_x11_pre_map_hook) sets the X window background pixel to
// the clear color instead: that is what the compositor shows from the
// first exposure until the first GL present.
void egui_cr_present_clear(void) {}

#endif

// UI-quad pipeline with blending: same geometry as the sokol_gl default
// pipeline, but blending so translucent fills (modal scrim, shadows)
// composite over what's below and the compositing manager of a
// transparent window receives a properly PREMULTIPLIED image
// (rgb: src*a + dst*(1-a), a: a + dst_a*(1-a)). Opaque quads are
// unaffected; anti-aliased edges and translucent fills come out correct
// instead of fringing.
static sgl_pipeline g_alpha_pip;
static sgl_pipeline g_replace_pip; // defined with its section below
static sgl_pipeline g_text_pip;
// Stencil-testing twins (the rounded content clip — see
// egui_cr_clip_mask): identical blend state, plus stencil EQUAL ref 1
// so content recorded inside a mask bracket only lands where the mask
// wrote 1. Loaded by the push entries whenever a mask is active.
static sgl_pipeline g_alpha_pip_st, g_replace_pip_st, g_text_pip_st;
// Rounded-clip bracket state (direct path + the A side of packets):
// set while commands of a masked group are being recorded, so the
// pipeline pushes pick the stencil-testing twins. The packet REPLAY
// keeps its own copy in a local (same op stream, render thread).
static int g_clip_on;

// Create the three replay pipelines if not yet present (idempotent;
// GL objects may only be made on the thread that owns the context —
// the render-thread init calls this, the push paths only load).
static void sh_ensure_pipelines(void);

// True when the rounded-clip bracket can actually work: the swapchain
// carries a stencil attachment AND the SDF mask pipelines exist (the
// mask draw is an SDF rounded rect — runtime-GLSL shaders, so Vulkan
// never has them; a GL backend whose shader compile failed neither).
// Without this the bracket would still flip content into the
// stencil-testing pipelines while the mask never writes stencil=1 —
// every bracketed draw (popup menu text, …) silently discards, with
// only the pre-bracket frames (appear animation) flashing through.
// Callers degrade to the plain rect scissor instead.
static int g_sdf_state; // defined with the SDF block below
static int g_mask_state; // the rounded-clip mask subset — see sh_sdf_ensure
static bool sh_stencil_ok(void) {
    return sapp_depth_format() == SAPP_PIXELFORMAT_DEPTH_STENCIL &&
           g_mask_state == 1;
}

// The stencil-test block shared by every content pipeline variant.
static sg_stencil_state sh_clip_stencil(void) {
    return (sg_stencil_state){
        .enabled = true,
        .front = { .compare = SG_COMPAREFUNC_EQUAL,
                   .fail_op = SG_STENCILOP_KEEP,
                   .depth_fail_op = SG_STENCILOP_KEEP,
                   .pass_op = SG_STENCILOP_KEEP },
        .back = { .compare = SG_COMPAREFUNC_EQUAL,
                  .fail_op = SG_STENCILOP_KEEP,
                  .depth_fail_op = SG_STENCILOP_KEEP,
                  .pass_op = SG_STENCILOP_KEEP },
        .read_mask = 0xFF, .write_mask = 0xFF, .ref = 1,
    };
}

// True when the glyph atlas uploads as a single-channel (R8) coverage
// texture: the text pipelines need a fragment shader that samples the
// RED channel, which is only possible where sokol can compile GLSL at
// runtime (GLCORE/GLES3 — everything but the optional Vulkan/Metal
// backends, whose sgl shaders are embedded SPIR-V/AIR). The SDF batch
// shader (GL-only) follows the same flag. Memoized; only queried after
// sg_setup.
static int g_atlas_r8 = -1;
static bool sh_atlas_r8(void) {
    if (g_atlas_r8 < 0) {
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3)
        sg_pixelformat_info info = sg_query_pixelformat(SG_PIXELFORMAT_R8);
        g_atlas_r8 = (info.sample && info.filter) ? 1 : 0;
#else
        g_atlas_r8 = 0;
#endif
    }
    return g_atlas_r8 != 0;
}

// The upload payload for a glyph atlas: the coverage bytes as-is on R8
// backends, or expanded into a reusable white-RGBA scratch otherwise
// (the RGBA path's pipelines sample texel.a). *size receives the byte
// count; NULL return = out of memory (upload skipped).
static void* sh_atlas_pixels(int w, int h, const void* cov, size_t* size) {
    size_t n = (size_t)w * h;
    if (sh_atlas_r8()) {
        *size = n;
        return (void*)cov;
    }
    static uint8_t* buf;
    static size_t cap;
    if (cap < n * 4) {
        uint8_t* grown = (uint8_t*)realloc(buf, n * 4);
        if (!grown) { *size = 0; return NULL; }
        buf = grown;
        cap = n * 4;
    }
    const uint8_t* src = (const uint8_t*)cov;
    for (size_t i = 0; i < n; i++) {
        buf[i * 4 + 0] = 255;
        buf[i * 4 + 1] = 255;
        buf[i * 4 + 2] = 255;
        buf[i * 4 + 3] = src[i];
    }
    *size = n * 4;
    return buf;
}

// The R8 twin of sgl's embedded text shader: sgl's own vertex source
// (verbatim — the vertex layout is sgl's fixed one) with a fragment
// stage that reads the coverage RED channel instead of a white-RGBA
// texel. Returns a zero id on backends that ship bytecode-only
// shaders (callers then keep sgl's embedded shader + RGBA atlases).
static sg_shader sh_text_r8_shader(void) {
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3)
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    // Attribute/uniform/pair layout mirrors sgl's own shader desc
    // (sokol_gl.h _sgl_setup_common).
    sd.attrs[0].glsl_name = "position";
    sd.attrs[1].glsl_name = "texcoord0";
    sd.attrs[2].glsl_name = "color0";
    sd.attrs[3].glsl_name = "psize";
    sd.attrs[0].base_type = SG_SHADERATTRBASETYPE_FLOAT;
    sd.attrs[1].base_type = SG_SHADERATTRBASETYPE_FLOAT;
    sd.attrs[2].base_type = SG_SHADERATTRBASETYPE_FLOAT;
    sd.attrs[3].base_type = SG_SHADERATTRBASETYPE_FLOAT;
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = sizeof(_sgl_uniform_t);
    sd.uniform_blocks[0].glsl_uniforms[0].glsl_name = "vs_params";
    sd.uniform_blocks[0].glsl_uniforms[0].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[0].glsl_uniforms[0].array_count = 8;
    sd.views[0].texture.stage = SG_SHADERSTAGE_FRAGMENT;
    sd.views[0].texture.image_type = SG_IMAGETYPE_2D;
    sd.views[0].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
    sd.samplers[0].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.samplers[0].sampler_type = SG_SAMPLERTYPE_FILTERING;
    sd.texture_sampler_pairs[0].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.texture_sampler_pairs[0].view_slot = 0;
    sd.texture_sampler_pairs[0].sampler_slot = 0;
    sd.texture_sampler_pairs[0].glsl_name = "tex_smp";
    #if defined(SOKOL_GLCORE)
    sd.vertex_func.source = (const char*)_sgl_shd_vs_source_glsl410;
    sd.fragment_func.source =
        "#version 410\n"
        "uniform sampler2D tex_smp;\n"
        "layout(location = 0) out vec4 frag_color;\n"
        "layout(location = 0) in vec4 uv;\n"
        "layout(location = 1) in vec4 color;\n"
        "void main() {\n"
        "    frag_color = vec4(color.rgb, color.a * texture(tex_smp, uv.xy).r);\n"
        "}\n";
    #else // SOKOL_GLES3
    sd.vertex_func.source = (const char*)_sgl_shd_vs_source_glsl300es;
    sd.fragment_func.source =
        "#version 300 es\n"
        "precision mediump float;\n"
        "precision highp int;\n"
        "uniform highp sampler2D tex_smp;\n"
        "layout(location = 0) out highp vec4 frag_color;\n"
        "in highp vec4 uv;\n"
        "in highp vec4 color;\n"
        "void main() {\n"
        "    frag_color = vec4(color.rgb, color.a * texture(tex_smp, uv.xy).r);\n"
        "}\n";
    #endif
    sd.label = "egui-cr-text-r8-shader";
    return sg_make_shader(&sd);
#else
    return (sg_shader){0};
#endif
}

// The text pipelines' shader: the R8 twin when the atlas is R8, sgl's
// embedded default otherwise (id 0 = "not set", sgl patches its own).
static sg_shader sh_text_pipeline_shader(void) {
    static sg_shader cached;
    static int resolved;
    if (!resolved) {
        resolved = 1;
        if (sh_atlas_r8()) cached = sh_text_r8_shader();
    }
    return cached;
}

static sgl_pipeline sh_make_blend_pip(const char* label) {
    return sgl_make_pipeline(&(sg_pipeline_desc){
        .colors[0] = {
            // RGBA write mask: sgl's implicit default is RGB-only,
            // which would keep the alpha at the clear value.
            .write_mask = SG_COLORMASK_RGBA,
            .blend = {
                .enabled = true,
                .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
                .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                .src_factor_alpha = SG_BLENDFACTOR_ONE,
                .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            },
        },
        .label = label,
    });
}

// Depth-tested 3D pipelines (Viewport3D meshes; see egui_cr_mesh3d):
//   g_pip_3d       — depth test + write, no blending (opaque triangles).
//   g_pip_3d_blend — depth test, NO write, alpha blending (translucent
//                    surfaces, drawn after the opaque pass).
// Both inherit the context's sample_count / pixel formats via
// sgl_make_pipeline. 2D UI drawn later is never z-fought away: the 2D
// pipelines have depth compare ALWAYS + writes off (a GL no-op), so
// painter's order still decides the UI stack.
static sgl_pipeline g_pip_3d;
static sgl_pipeline g_pip_3d_blend;

static void sh_ensure_pipelines(void) {
    if (g_alpha_pip.id && g_text_pip.id && g_pip_3d.id && g_pip_3d_blend.id &&
        g_alpha_pip_st.id) return;
    SH_LAZY_LOCK();
    if (g_alpha_pip.id && g_text_pip.id && g_pip_3d.id && g_pip_3d_blend.id &&
        g_alpha_pip_st.id) {
        SH_LAZY_UNLOCK();
        return;
    }
    if (!sh_gl_ok()) { SH_LAZY_UNLOCK(); return; }
    if (!g_alpha_pip.id)   g_alpha_pip = sh_make_blend_pip("egui-cr-alpha-pip");
    if (!g_text_pip.id) {
        // The text pipelines sample the R8 atlas through the custom
        // shader when it's in play (see sh_text_pipeline_shader); on
        // RGBA fallbacks the id stays 0 and sgl patches its own.
        sg_pipeline_desc d = {
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = {
                    .enabled = true,
                    .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
                    .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                    .src_factor_alpha = SG_BLENDFACTOR_ONE,
                    .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                },
            },
            .shader = sh_text_pipeline_shader(),
            .label = "egui-cr-text-pip",
        };
        g_text_pip = sgl_make_pipeline(&d);
    }
    if (!g_alpha_pip_st.id) {
        sg_pipeline_desc d = {
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = {
                    .enabled = true,
                    .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
                    .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                    .src_factor_alpha = SG_BLENDFACTOR_ONE,
                    .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                },
            },
            .stencil = sh_clip_stencil(),
            .label = "egui-cr-alpha-pip-st",
        };
        g_alpha_pip_st = sgl_make_pipeline(&d);
        d.shader = sh_text_pipeline_shader();
        d.label = "egui-cr-text-pip-st";
        g_text_pip_st = sgl_make_pipeline(&d);
        d.colors[0].blend.enabled = false; // replace twin: overwrite dst
        d.label = "egui-cr-replace-pip-st";
        g_replace_pip_st = sgl_make_pipeline(&d);
    }
    // Without a swapchain depth attachment (EGUI_DEPTH=none) the
    // LESS_EQUAL compare fails sokol validation — build the
    // painter's-order 3D variants instead (apps that need depth keep
    // the default DEPTH_STENCIL format).
    const bool depth_ok = sapp_depth_format() != SAPP_PIXELFORMAT_NONE;
    if (!g_pip_3d.id) {
        g_pip_3d = sgl_make_pipeline(&(sg_pipeline_desc){
            .depth = {
                .compare = depth_ok ? SG_COMPAREFUNC_LESS_EQUAL : SG_COMPAREFUNC_ALWAYS,
                .write_enabled = depth_ok,
            },
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = { .enabled = false },
            },
            .label = "egui-cr-3d-pip",
        });
    }
    if (!g_pip_3d_blend.id) {
        g_pip_3d_blend = sgl_make_pipeline(&(sg_pipeline_desc){
            .depth = { .compare = depth_ok ? SG_COMPAREFUNC_LESS_EQUAL : SG_COMPAREFUNC_ALWAYS },
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = {
                    .enabled = true,
                    .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
                    .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                    .src_factor_alpha = SG_BLENDFACTOR_ONE,
                    .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                },
            },
            .label = "egui-cr-3d-blend-pip",
        });
    }
    if (!g_replace_pip.id) {
        g_replace_pip = sgl_make_pipeline(&(sg_pipeline_desc){
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = { .enabled = false },
            },
            .label = "egui-cr-replace-pip",
        });
    }
    SH_LAZY_UNLOCK();
}

void egui_cr_alpha_pipeline_push(void) {
    if (!sh_run_direct()) { egui_cr_pkt_pipe(0); return; }
    sh_ensure_pipelines();
    sgl_push_pipeline();
    sgl_load_pipeline(g_clip_on && sh_stencil_ok() ? g_alpha_pip_st
                                                   : g_alpha_pip);
}

void egui_cr_alpha_pipeline_pop(void) {
    if (!sh_run_direct()) { egui_cr_pkt_pipe_pop(); return; }
    sgl_pop_pipeline();
}

// Blend-OFF pipeline for replace rects (Painter#rect_replace): the quad
// overwrites dst rgb AND alpha — how a widget punches per-pixel
// transparency into an opaque UI (the terminal grid) without anything
// having to blend behind it.

void egui_cr_replace_pipeline_push(void) {
    if (!sh_run_direct()) { egui_cr_pkt_pipe(1); return; }
    sh_ensure_pipelines();
    sgl_push_pipeline();
    sgl_load_pipeline(g_clip_on && sh_stencil_ok() ? g_replace_pip_st
                                                    : g_replace_pip);
}

void egui_cr_replace_pipeline_pop(void) {
    if (!sh_run_direct()) { egui_cr_pkt_pipe_pop(); return; }
    sgl_pop_pipeline();
}

// --- 3D meshes (Viewport3D) -----------------------------------------------------

// Draw one batched 3D mesh through a depth-tested pipeline, then restore
// the default 2D state. `verts` is packed SoA: `count` vertices of 16
// bytes each (x,y,z float32 + r,g,b,a uint8). `prim`: 0 = triangles,
// 1 = lines. The restore step is mandatory: every subsequent 2D quad op
// assumes the full-framebuffer viewport and the pixel-space ortho
// projection, so a mesh drawn with a 3D projection leaves that state
// exactly as it found it (the replay also resets matrices every frame,
// so nothing leaks across frames either way).
static void sh_draw_mesh3d(const float* mvp, int blend, int prim,
                           int x, int y, int w, int h,
                           int count, const unsigned char* verts,
                           int fb_w, int fb_h, float ppp) {
    if (w <= 0 || h <= 0 || count <= 0) return;
    if (ppp <= 0.0f) ppp = 1.0f; // never divide by a stale zero below
    sh_ensure_pipelines();
    sgl_push_pipeline();
    sgl_load_pipeline(blend ? g_pip_3d_blend : g_pip_3d);
    sgl_viewport(x, y, w, h, true);
    sgl_matrix_mode_projection();
    sgl_load_matrix(mvp);
    sgl_matrix_mode_modelview();
    sgl_load_identity();
    if (prim) sgl_begin_lines(); else sgl_begin_triangles();
    const unsigned char* v = verts;
    for (int i = 0; i < count; i++, v += 16) {
        float px, py, pz;
        memcpy(&px, v, 4);
        memcpy(&py, v + 4, 4);
        memcpy(&pz, v + 8, 4);
        sgl_v3f_c4b(px, py, pz, v[12], v[13], v[14], v[15]);
    }
    sgl_end();
    sgl_pop_pipeline();
    sgl_viewport(0, 0, fb_w, fb_h, true);
    sgl_matrix_mode_projection();
    sgl_load_identity();
    sgl_ortho(0.0f, (float)fb_w / ppp, (float)fb_h / ppp, 0.0f,
              -1.0f, 1.0f);
    sgl_matrix_mode_modelview();
    sgl_load_identity();
}

// --- SDF rounded rects (EGUI_SDF=1) ---------------------------------------
//
// Analytic signed-distance rounded rects: one instanced quad per RectCmd
// instead of tessellation, so the anti-aliased edge is evaluated per
// PIXEL and stays stable under sub-pixel movement (the tessellated rim
// re-approximates it every frame and shimmers on slow animations).
// sd_round_box + the fill/border math below are a port of Raven's
// ui.frag (tmp/Raven, Apache-2.0).
//
// sokol_gl cannot carry per-instance attributes (fixed pos+color+uv
// vertex format), so this is a raw sokol_gfx pipeline: a static 6-vertex
// quad (buffer 0) + one PER_INSTANCE vec4×6 record (buffer 1), drawn
// with sg_draw(0, 6, count). It interleaves with sgl by flushing the
// accumulated sgl command buffer first (sgl_draw() can run any number
// of times inside one pass); sgl keeps recording afterwards.
//
// Instance layout (28 floats, screen POINTS for geometry — see
// egui_cr_sdf_batch):
//   [0..3]   center.x, center.y, quad_half_w, quad_half_h — the quad
//            covers the SHAPE plus its margin (blur falloff, stroke
//            overhang, AA); the shape itself is measured against the
//            separate shape half below
//   [4..7]   radii tl, tr, br, bl (pre-clamped onto the shape half by
//            the caller)
//   [8..11]  fill  r,g,b,a (0..1, straight alpha)
//   [12..15] fill2 r,g,b,a (== fill when there is no gradient)
//   [16..19] stroke r,g,b,a (alpha 0 = no border)
//   [20..23] shape_half_w, shape_half_h, kind, blur (points)
//            kind 0 = rounded rect (a circle is half == radius with
//            full radii — capsule edge case), kind 1 = outset
//            box-shadow: gaussian-like alpha falloff from the shape
//            silhouette outward over `blur`, fill carries the shadow
//            color
//   [24..27] stroke_w (points), ppp (pixels per point), diag flag
//            (1 = fill→fill2 runs along the TL→BR diagonal, CSS
//            linear-gradient(135deg)), 0
// The shader converts the signed distance to PIXELS via ppp, so the
// ~1 px AA band stays one physical pixel at any dpi scale.

#define SH_SDF_MAX_INST 2048
// 48 floats: the original 28 (see the layout comment above) plus
// [28..31] clip x0,y0(bottom-up),x1,y1 in FRAMEBUFFER pixels (the
// per-instance scissor — what lets batches merge across clip groups)
// and [32..35] the atlas uv rect (kind 2 glyph quads), [36..43] the
// analytic gradient (GRADIENT_SHADERS.md: [36] kind 0/1/2, [37] the
// ramp-texture row v, [38..40] linear kx/ky/off or [38..41] radial
// cx/cy/inv_rx/inv_ry), [44..47] spare.
#define SH_SDF_INST_BYTES (48 * 4)
#define SH_SDF_INST_FLOATS 48
// Initial size of the instance-append ring: sg_append_buffer allows
// MANY writes into one buffer per frame, so batches share ring slots
// and the ring only grows when a frame's instance data genuinely
// exceeds its capacity (sh_sdf_ring_grow, from sh_draw_sdf). 16 may
// look generous, but the GL-side matters: sokol keeps 2 internal GL
// buffer objects per slot, and rewriting one the GPU still reads
// (glBufferSubData) stalls the frame — the deeper the ring, the more
// frames of slack (16 ≈ 270 ms at 60 fps, matching the old
// one-slot-per-batch ring's safety without its pool exhaustion).
#define SH_SDF_RING 16

static sg_shader g_sdf_shd;
// Non-instanced shader for the mask/unmask pipelines (shape via uniforms)
static sg_shader g_sdf_mask_shd;
static sg_pipeline g_sdf_pip;
// Rounded-clip twins (see egui_cr_clip_mask): g_sdf_pip_st tests
// stencil EQUAL 1 for batches recorded inside a mask bracket;
// g_sdf_mask_pip / g_sdf_unmask_pip WRITE the bracket itself — the
// same SDF rounded-rect shape, color mask off, stencil REPLACE 1
// (mask) / REPLACE 0 (unmask, square bbox).
static sg_pipeline g_sdf_pip_st, g_sdf_mask_pip, g_sdf_unmask_pip;
// MSAA hard-edge mode: the batch FS replaces its smoothstep AA with an
// analytic 4-sample average over the driver's real MSAA sample positions
// (baked into the shader — see sh_sdf_ensure), matching the tessellated
// quads' MSAA coverage for pixel parity with EGUI_SDF=0. 0 on
// single-sample swapchains, non-4x MSAA and GLES3.
static int g_sdf_hard;
#if defined(SOKOL_GLCORE)
#ifndef GL_SAMPLE_SHADING
#define GL_SAMPLE_SHADING 0x8C36
#endif
#if defined(_SAPP_WIN32)
// opengl32.lib stops at GL 1.1 — sample shading (GL 3.2) is resolved
// from the live context at first use, like the #if !_SAPP_WIN32 GL
// calls elsewhere in this file that simply don't run on Windows.
static void (APIENTRY* sh_glMinSampleShading)(float);
static void sh_min_sample_shading(float v) {
    if (!sh_glMinSampleShading)
        sh_glMinSampleShading = (void (APIENTRY*)(float))
            (void*)wglGetProcAddress("glMinSampleShading");
    if (sh_glMinSampleShading) sh_glMinSampleShading(v);
}
#define glMinSampleShading(v) sh_min_sample_shading(v)
#else
extern void glMinSampleShading(float);
#endif
#endif
static sg_buffer g_sdf_quad; // static corner quad (-1..1), 6 × vec2
static sg_buffer* g_sdf_ring; // growable (sh_sdf_ring_grow), SH_SDF_RING to start
static int g_sdf_ring_cap;
// Ring slot the next append goes to; advanced per frame (sh_sdf_reset)
// so consecutive frames start on fresh buffers while the GPU may still
// read the previous frame's appends.
static int g_sdf_ring_next;
// 0 = not tried, 1 = ready, -1 = unsupported/failed on this backend.
// g_mask_state tracks the MASK subset alone (quad buffer + mask shader +
// mask/unmask pipelines): Vulkan builds it from SPIR-V while the full
// batch path stays unavailable there — sh_stencil_ok() keys on this, so
// the rounded-clip bracket works on Metal/Vulkan while EGUI_SDF falls
// back on Vulkan (Metal has full MSL twins — see SH_SDF_VS_MTL).
static int g_sdf_state;
static int g_mask_state;
#if defined(SOKOL_VULKAN)
// SPIR-V twins of the rounded-clip mask shader (`rake shaders`) — the
// GL backends compile the same interface from the GLSL strings below.
#include "sdf_mask_spv.h"
#endif
#if defined(SOKOL_METAL)
// Metal: runtime-compiled MSL twins of the same rounded-clip mask —
// the interface mirrors the Vulkan SPIR-V twin (src/c_extensions/shaders/
// sdf_mask.*): VS block 0 = mvp, block 1 = {rect, radii, mparam}; the
// FS evaluates the SDF rounded-rect coverage and the pipelines write
// stencil only (color mask off). Entry "_main" — sokol's Metal default
// (see _sg_shader_desc_defaults), same as the video MSL twins.
static const char SH_SDF_MASK_VS_MTL[] =
    "#include <metal_stdlib>\n"
    "#include <simd/simd.h>\n"
    "using namespace metal;\n"
    "struct mask_vs_mvp_t { float4x4 mvp; };\n"
    "struct mask_vs_shape_t {\n"
    "    float4 rect;   // center.xy, half.xy (points)\n"
    "    float4 radii;  // tl, tr, br, bl (points)\n"
    "    float4 mparam; // shape half xy, -, ppp\n"
    "};\n"
    "struct vs_in { float2 corner [[attribute(0)]]; };\n"
    "struct vs_out { float4 pos [[position]];\n"
    "                float2 v_p;    // corner * half (points)\n"
    "                float2 v_half; // uniform per draw — interpolation-neutral\n"
    "                float4 v_radii;\n"
    "                float v_ppp; };\n"
    "vertex vs_out _main(vs_in in [[stage_in]],\n"
    "                    constant mask_vs_mvp_t& um [[buffer(0)]],\n"
    "                    constant mask_vs_shape_t& us [[buffer(1)]]) {\n"
    "    vs_out o;\n"
    "    o.v_p = in.corner * us.rect.zw;\n"
    "    o.v_half = us.mparam.xy;\n"
    "    o.v_radii = us.radii;\n"
    "    o.v_ppp = us.mparam.w;\n"
    "    o.pos = um.mvp * float4(us.rect.xy + o.v_p, 0.0, 1.0);\n"
    "    return o;\n"
    "}\n";

static const char SH_SDF_MASK_FS_MTL[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct fs_in { float4 pos [[position]];\n"
    "               float2 v_p;\n"
    "               float2 v_half;\n"
    "               float4 v_radii;\n"
    "               float v_ppp; };\n"
    "static float sd_round_box(float2 p, float2 half_size, float4 radii) {\n"
    "    float r = p.x < 0.0 ? (p.y < 0.0 ? radii.x : radii.w)\n"
    "                        : (p.y < 0.0 ? radii.y : radii.z);\n"
    "    r = min(r, min(half_size.x, half_size.y));\n"
    "    float2 q = abs(p) - half_size + r;\n"
    "    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;\n"
    "}\n"
    "fragment float4 _main(fs_in in [[stage_in]]) {\n"
    "    float ppp = max(in.v_ppp, 1.0);\n"
    "    float d = sd_round_box(in.v_p, in.v_half, in.v_radii) * ppp;\n"
    // Hard pixel-center edge (the GL SDF_MASK_EDGE): the smoothstep band
    // would extend the stencil write ~1px OUTSIDE the shape — content
    // drawn inside the bracket then fattens every rounded corner by a
    // pixel ring (the sdftest corner diffs). The stencil is binary; the
    // visible edge keeps its AA from the content itself.
    "    float cov = d > 0.0 ? 0.0 : 1.0;\n"
    "    if (cov <= 0.0) discard_fragment();\n"
    "    return float4(1.0);\n"
    "}\n";

// Instanced batch twins of SH_SDF_VS/SH_SDF_FS (the FULL EGUI_SDF=1
// path on Metal — sokol's vertex descriptor maps the pipeline layout
// attrs onto [[attribute(n)]], per-instance step included).
//
// The FS can't run per SAMPLE (no sample shading on Metal), so it runs
// per PIXEL and integrates the shape over the swapchain's fixed MSAA
// sample pattern analytically: the coverage fraction k/N times the
// straight alpha blends to exactly the resolved per-sample mean of the
// tessellated leg — blending is linear, the pattern is centrally
// symmetric (odd interpolation terms cancel in the resolve average),
// and the quad covers every pattern sample that can see the shape
// (samples outside the quad get alpha 0, the same no-op the uncovered
// tessellated sample produces). Glyph quads (kind 2) stay per-pixel —
// the atlas is one texel per framebuffer pixel, so the resolve of the
// tessellated text leg averages four fetches of the same texel (same
// reasoning as the GL hard-mode branch).
//
// Two orientation differences from GL, both folded here: [[position]]
// is y-DOWN (gl_FragCoord is bottom-up), and the per-instance clip
// rides bottom-up — every y converts through fb_h, which the Crystal
// side writes into the spare ext float (v_ext.w). Sample offsets use
// the same y-down texel space as [[position]].
static const char SH_SDF_VS_MTL[] =
    "#include <metal_stdlib>\n"
    "#include <simd/simd.h>\n"
    "using namespace metal;\n"
    "struct sdf_vs_t { float4x4 mvp; };\n"
    "struct vs_in {\n"
    "    float2 corner [[attribute(0)]];\n"
    "    float4 i_rect [[attribute(1)]];\n"
    "    float4 i_radii [[attribute(2)]];\n"
    "    float4 i_fill [[attribute(3)]];\n"
    "    float4 i_fill2 [[attribute(4)]];\n"
    "    float4 i_stroke [[attribute(5)]];\n"
    "    float4 i_params [[attribute(6)]];\n"
    "    float4 i_ext [[attribute(7)]];\n"
    "    float4 i_clip [[attribute(8)]];\n"
    "    float4 i_uv [[attribute(9)]];\n"
    "    float4 i_grad0 [[attribute(10)]];\n"
    "    float4 i_grad1 [[attribute(11)]];\n"
    "};\n"
    "struct vs_out {\n"
    "    float4 pos [[position]];\n"
    "    float2 v_p;\n"
    "    float2 v_uv01;\n"
    "    float2 v_half [[flat]];\n"
    "    float4 v_radii [[flat]];\n"
    "    float4 v_fill [[flat]];\n"
    "    float4 v_fill2 [[flat]];\n"
    "    float4 v_stroke [[flat]];\n"
    "    float4 v_params [[flat]];\n"
    "    float4 v_ext [[flat]];\n"
    "    float4 v_clip [[flat]];\n"
    "    float4 v_uv [[flat]];\n"
    "    float4 v_grad0 [[flat]];\n"
    "    float4 v_grad1 [[flat]];\n"
    "};\n"
    "vertex vs_out _main(vs_in in [[stage_in]],\n"
    "                    constant sdf_vs_t& u [[buffer(0)]]) {\n"
    "    vs_out o;\n"
    "    o.v_p = in.corner * in.i_rect.zw;\n"
    "    o.v_uv01 = in.corner * 0.5 + 0.5;\n"
    "    o.v_half = in.i_params.xy;\n"
    "    o.v_radii = in.i_radii;\n"
    "    o.v_fill = in.i_fill;\n"
    "    o.v_fill2 = in.i_fill2;\n"
    "    o.v_stroke = in.i_stroke;\n"
    "    o.v_params = in.i_params;\n"
    "    o.v_ext = in.i_ext;\n"
    "    o.v_clip = in.i_clip;\n"
    "    o.v_uv = in.i_uv;\n"
    "    o.v_grad0 = in.i_grad0;\n"
    "    o.v_grad1 = in.i_grad1;\n"
    "    o.pos = u.mvp * float4(in.i_rect.xy + o.v_p, 0.0, 1.0);\n"
    "    return o;\n"
    "}\n";

// SDF_SAMPLES is injected by sh_sdf_ensure: 4 under MSAA (the pattern
// below), 1 on a single-sample swapchain (the plain pixel-center test).
static const char SH_SDF_FS_MTL[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "#if SDF_SAMPLES == 4\n"
    "// Metal's fixed 4x MSAA sample positions, measured off the\n"
    "// tessellated leg empirically (tmp/sdf_sample_probe.cr — per-axis\n"
    "// stripes, tmp/sdf_pair_probe.cr — corner coverage matrix; the\n"
    "// classic rotated grid, y-down like [[position]] here).\n"
    "constant float2 sdf_smp[4] = {\n"
    "    {0.125, 0.625}, {0.375, 0.125}, {0.625, 0.875}, {0.875, 0.375}\n"
    "};\n"
    "#else\n"
    "constant float2 sdf_smp[1] = {{0.5, 0.5}};\n"
    "#endif\n"
    "struct fs_in { float4 pos [[position]];\n"
    "               float2 v_p;\n"
    "               float2 v_uv01;\n"
    "               float2 v_half [[flat]];\n"
    "               float4 v_radii [[flat]];\n"
    "               float4 v_fill [[flat]];\n"
    "               float4 v_fill2 [[flat]];\n"
    "               float4 v_stroke [[flat]];\n"
    "               float4 v_params [[flat]];\n"
    "               float4 v_ext [[flat]];\n"
    "               float4 v_clip [[flat]];\n"
    "               float4 v_uv [[flat]];\n"
    "               float4 v_grad0 [[flat]];\n"
    "               float4 v_grad1 [[flat]]; };\n"
    "static float sd_round_box(float2 p, float2 half_size, float4 radii) {\n"
    "    float r = p.x < 0.0 ? (p.y < 0.0 ? radii.x : radii.w)\n"
    "                        : (p.y < 0.0 ? radii.y : radii.z);\n"
    "    r = min(r, min(half_size.x, half_size.y));\n"
    "    float2 q = abs(p) - half_size + r;\n"
    "    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;\n"
    "}\n"
    "fragment float4 _main(fs_in in [[stage_in]],\n"
    "    texture2d<float> atlas_tex [[texture(0)]],\n"
    "    sampler atlas_smp [[sampler(0)]]) {\n"
    "    float ppp = max(in.v_ext.y, 1.0);\n"
    "    float fb_h = in.v_ext.w;\n"
    "    float2 pc = floor(in.pos.xy) + 0.5;\n"
    "    float ty_c = fb_h - pc.y;\n"
    "    float cmc = step(in.v_clip.x, pc.x) * step(pc.x, in.v_clip.z)\n"
    "              * step(in.v_clip.y, ty_c) * step(ty_c, in.v_clip.w);\n"
    "    if (in.v_params.z > 1.5) {\n"
    "        float4 t = atlas_tex.sample(atlas_smp,\n"
    "            mix(in.v_uv.xy, in.v_uv.zw, in.v_uv01));\n"
    "        float a = t.a * t.r * in.v_fill.a * cmc;\n"
    "        if (a <= 0.0) discard_fragment();\n"
    "        return float4(in.v_fill.rgb, a);\n"
    "    }\n"
    "    float acc_a = 0.0;\n"
    "    float3 acc_rgb = float3(0.0);\n"
    "    float sw = in.v_ext.x * ppp;\n"
    "    float has_stroke = (in.v_stroke.a > 0.0 && in.v_ext.x > 0.0) ? 1.0 : 0.0;\n"
    "    for (int i = 0; i < SDF_SAMPLES; i++) {\n"
    "        float2 p_i = in.v_p + (sdf_smp[i] - 0.5) / ppp;\n"
    "        float2 fp_i = pc + sdf_smp[i];\n"
    "        float ty_i = fb_h - fp_i.y;\n"
    "        float cm = step(in.v_clip.x, fp_i.x) * step(fp_i.x, in.v_clip.z)\n"
    "                 * step(in.v_clip.y, ty_i) * step(ty_i, in.v_clip.w);\n"
    "        float d = sd_round_box(p_i, in.v_half, in.v_radii) * ppp;\n"
    "        float4 col;\n"
    "        float cov;\n"
    "        if (in.v_params.z > 0.5) {\n"
    "            float blur = max(in.v_params.w * ppp, 1.0);\n"
    "            float t = d / (blur * 1.5);\n"
    "            if (t >= 1.0) continue;\n"
    "            float g = (exp(-2.0 * t * t) - 0.135335) * 1.156818;\n"
    "            cov = (t <= 0.0 ? 1.0 - 0.5 * g : 0.5 * g) * cm;\n"
    "            col = in.v_fill;\n"
    "        } else {\n"
    "            cov = (d <= 0.0 ? 1.0 : 0.0) * cm;\n"
    "            float t = in.v_ext.z > 0.5\n"
    "                ? clamp((p_i.x / max(2.0 * in.v_half.x, 1e-4)\n"
    "                       + p_i.y / max(2.0 * in.v_half.y, 1e-4) + 1.0) * 0.5,\n"
    "                       0.0, 1.0)\n"
    "                : clamp(p_i.y / max(2.0 * in.v_half.y, 1e-4) + 0.5, 0.0, 1.0);\n"
    // Analytic gradient (GRADIENT_SHADERS.md): t from the per-sample
    // position, the stop colors ride the shared ramp texture (one
    // fetch). kind 1 linear t = dot(p, (kx,ky)) + off; kind 2 radial
    // t = length((p - c) * (1/rx, 1/ry)).
    "            float4 fill = in.v_grad0.x > 0.5\n"
    "                ? atlas_tex.sample(atlas_smp, float2(\n"
    "                      in.v_grad0.x < 1.5\n"
    "                          ? clamp(p_i.x * in.v_grad0.z + p_i.y * in.v_grad0.w + in.v_grad1.x, 0.0, 1.0)\n"
    "                          : clamp(length((p_i - in.v_grad0.zw) * in.v_grad1.xy), 0.0, 1.0),\n"
    "                      in.v_grad0.y))\n"
    "                : mix(in.v_fill, in.v_fill2, t);\n"
    "            col = has_stroke > 0.5\n"
    "                ? mix(in.v_stroke, fill, (d + sw) > 0.0 ? 0.0 : 1.0)\n"
    "                : fill;\n"
    "        }\n"
    "        acc_a += cov * col.a;\n"
    "        acc_rgb += cov * col.a * col.rgb;\n"
    "    }\n"
    "    float inv = 1.0 / float(SDF_SAMPLES);\n"
    "    float a_out = acc_a * inv;\n"
    "    if (a_out <= 0.0) discard_fragment();\n"
    "    return float4(acc_rgb * inv / a_out, a_out);\n"
    "}\n";
#endif
static int g_sdf_drawn; // draws this frame (EGUI_DRAW_STATS)

#if defined(SOKOL_GLCORE)
static const char SH_SDF_VS[] =
    "#version 410 core\n"
    "layout(location = 0) in vec2 corner;\n"
    "layout(location = 1) in vec4 i_rect;\n"
    "layout(location = 2) in vec4 i_radii;\n"
    "layout(location = 3) in vec4 i_fill;\n"
    "layout(location = 4) in vec4 i_fill2;\n"
    "layout(location = 5) in vec4 i_stroke;\n"
    "layout(location = 6) in vec4 i_params;\n"
    "layout(location = 7) in vec4 i_ext;\n"
    "layout(location = 8) in vec4 i_clip;\n"
    "layout(location = 9) in vec4 i_uv;\n"
    "layout(location = 10) in vec4 i_grad0;\n"
    "layout(location = 11) in vec4 i_grad1;\n"
    "uniform mat4 u_mvp;\n"
    "out vec2 v_p;\n"
    "out vec2 v_uv01;\n"
    "flat out vec2 v_half;\n"
    "flat out vec4 v_radii;\n"
    "flat out vec4 v_fill;\n"
    "flat out vec4 v_fill2;\n"
    "flat out vec4 v_stroke;\n"
    "flat out vec4 v_params;\n"
    "flat out vec4 v_ext;\n"
    "flat out vec4 v_clip;\n"
    "flat out vec4 v_uv;\n"
    "flat out vec4 v_grad0;\n"
    "flat out vec4 v_grad1;\n"
    "void main() {\n"
    "    v_p = corner * i_rect.zw;\n"
    "    v_uv01 = corner * 0.5 + 0.5;\n"
    "    v_half = i_params.xy;\n"
    "    v_radii = i_radii;\n"
    "    v_fill = i_fill;\n"
    "    v_fill2 = i_fill2;\n"
    "    v_stroke = i_stroke;\n"
    "    v_params = i_params;\n"
    "    v_ext = i_ext;\n"
    "    v_clip = i_clip;\n"
    "    v_uv = i_uv;\n"
    "    v_grad0 = i_grad0;\n"
    "    v_grad1 = i_grad1;\n"
    "    gl_Position = u_mvp * vec4(i_rect.xy + v_p, 0.0, 1.0);\n"
    "}\n";
// Non-instanced twin for the rounded-clip mask/unmask draws: the shape
// rides uniforms (apply-uniforms is unlimited per frame) instead of an
// instance buffer — CSS pages stash dozens of bracket edges per frame,
// and one sg_update_buffer per buffer per frame would exhaust any ring
// (BUFFER_POOL_EXHAUSTED, then VALIDATE_UPDATEBUF_ONCE). Feeds the very
// same SH_SDF_FS: the unused fill/stroke varyings are parked, and
// v_params.z stays 0 so the FS takes the plain coverage path.
static const char SH_SDF_MASK_VS[] =
    "#version 410 core\n"
    "layout(location = 0) in vec2 corner;\n"
    "uniform mat4 u_mvp;\n"
    "uniform vec4 u_rect;  // center.xy, half.xy (points)\n"
    "uniform vec4 u_radii;\n"
    "uniform vec4 u_mparam; // shape half xy, -, ppp\n"
    "out vec2 v_p;\n"
    "flat out vec2 v_half;\n"
    "flat out vec4 v_radii;\n"
    "flat out vec4 v_fill;\n"
    "flat out vec4 v_fill2;\n"
    "flat out vec4 v_stroke;\n"
    "flat out vec4 v_params;\n"
    "flat out vec4 v_ext;\n"
    "flat out vec4 v_clip;\n"
    "flat out vec4 v_uv;\n"
    "flat out vec4 v_grad0;\n"
    "flat out vec4 v_grad1;\n"
    "out vec2 v_uv01;\n"
    "void main() {\n"
    "    v_p = corner * u_rect.zw;\n"
    "    v_uv01 = corner * 0.5 + 0.5;\n"
    "    v_clip = vec4(-1e9, -1e9, 1e9, 1e9);\n"
    "    v_uv = vec4(0.0);\n"
    "    v_grad0 = vec4(0.0);\n"
    "    v_grad1 = vec4(0.0);\n"
    "    v_half = u_mparam.xy;\n"
    "    v_radii = u_radii;\n"
    "    v_fill = vec4(1.0);\n"
    "    v_fill2 = vec4(1.0);\n"
    "    v_stroke = vec4(0.0);\n"
    "    v_params = vec4(0.0);\n"
    "    v_ext = vec4(0.0, u_mparam.w, 0.0, 0.0);\n"
    "    gl_Position = u_mvp * vec4(u_rect.xy + v_p, 0.0, 1.0);\n"
    "}\n";
static const char SH_SDF_FS[] =
    "#version 410 core\n"
    "in vec2 v_p;\n"
    "flat in vec2 v_half;\n"
    "flat in vec4 v_radii;\n"
    "flat in vec4 v_fill;\n"
    "flat in vec4 v_fill2;\n"
    "flat in vec4 v_stroke;\n"
    "flat in vec4 v_params;\n"
    "flat in vec4 v_ext;\n"
    "flat in vec4 v_clip;\n"
    "flat in vec4 v_uv;\n"
    "flat in vec4 v_grad0;\n"
    "flat in vec4 v_grad1;\n"
    "in vec2 v_uv01;\n"
    "uniform sampler2D atlas_smp;\n"
    "out vec4 frag_color;\n"
    "float sd_round_box(vec2 p, vec2 half_size, vec4 radii) {\n"
    "    float r = p.x < 0.0 ? (p.y < 0.0 ? radii.x : radii.w)\n"
    "                        : (p.y < 0.0 ? radii.y : radii.z);\n"
    "    r = min(r, min(half_size.x, half_size.y));\n"
    "    vec2 q = abs(p) - half_size + r;\n"
    "    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;\n"
    "}\n"
    "void main() {\n"
    "#ifdef SDF_SS_TEST\n"
    "    frag_color = vec4(float(gl_SampleID) * 0.25, 0.0, 0.0, 1.0);\n"
    "    return;\n"
    "#endif\n"
    // Per-instance scissor: the clip rect rides the instance in FB
    // pixels, Y ALREADY BOTTOM-UP (the caller flips — gl_FragCoord is
    // bottom-up). Under hard mode the FS runs per sample (enabled in
    // sh_draw_sdf), so gl_FragCoord is the SAMPLE position — this step
    // then matches the sample-accurate hardware scissor exactly.
    "    vec2 fp = gl_FragCoord.xy;\n"
    "    float cm = step(v_clip.x, fp.x) * step(fp.x, v_clip.z)\n"
    "             * step(v_clip.y, fp.y) * step(fp.y, v_clip.w);\n"
    "    if (cm <= 0.0) discard;\n"
    "    float ppp = max(v_ext.y, 1.0);\n"
    "    float d = sd_round_box(v_p, v_half, v_radii) * ppp;\n"
    "    if (v_params.z > 0.5) {\n"
    // Outset box-shadow, CSS/Skia semantics: the gaussian (sigma =
    // blur/2) is CENTERED on the caster silhouette, so the coverage
    // ramps on BOTH sides — half the color alpha at the edge, 0 at
    // ~1.5*blur outside and full at ~1.5*blur inside (1 - 0.5*g; a
    // solid interior read as an extra hard-edged shadow on the
    // offset/spread strip). exp(-2t^2)
    // is the gaussian's tail; renormalized to hit exactly 0 at the
    // quad rim (t = 1.5) so the rim never cuts the curve.
    "    if (v_params.z > 1.5) {\n"
    // Textured glyph quad: the atlas texel carries the coverage in its
    // alpha, the instance color is the text color — same math the sgl
    // text path did (tex * color under the shared alpha blend). Under
    // hard mode the FS runs per sample, but EVERYTHING here evaluates
    // at the PIXEL CENTER (pc): the per-sample outputs then coincide,
    // the resolve keeps the per-pixel sgl text look — per-sample UVs
    // would fetch 4 subpixel-shifted texels and per-sample clip steps
    // would soften every glyph edge (the twinshot html text diffs).
    "#if !SDF_EDGE_AA\n"
    "        vec2 pc = floor(gl_FragCoord.xy) + vec2(0.5);\n"
    "        vec2 vpc = v_p - (gl_FragCoord.xy - pc) / ppp;\n"
    "        vec2 uv01 = vpc / max(2.0 * v_half, 1e-4) + 0.5;\n"
    "        float cmc = step(v_clip.x, pc.x) * step(pc.x, v_clip.z)\n"
    "                  * step(v_clip.y, pc.y) * step(pc.y, v_clip.w);\n"
    "#else\n"
    "#define uv01 v_uv01\n"
    "#define cmc cm\n"
    "#endif\n"
    "        vec4 t = texture(atlas_smp, mix(v_uv.xy, v_uv.zw, uv01));\n"
    "#ifdef SDF_TEX_TEST\n"
    "        frag_color = vec4(t.a * t.r, t.a * t.r, t.a * t.r, 1.0);\n"
    "        return;\n"
    "#endif\n"
    "#ifdef SDF_UV_TEST\n"
    // the ACTUAL fetched uv — a geometry offset shows up directly
    // against the Crystal-side glyph dump ([sdf-glyph] uv=…).
    "        frag_color = vec4(mix(v_uv.x, v_uv.z, uv01.x), mix(v_uv.y, v_uv.w, uv01.y), 0.0, 1.0);\n"
    "        return;\n"
    "#endif\n"
    // coverage = a*r: the R8 atlas samples as (cov,0,0,1), the RGBA
    // fallback as (1,1,1,cov) — the product is cov either way.
    "        float a = t.a * t.r * v_fill.a * cmc;\n"
    "        if (a <= 0.0) discard;\n"
    "        frag_color = vec4(v_fill.rgb, a);\n"
    "        return;\n"
    "    }\n"
    "        float blur = max(v_params.w * ppp, 1.0);\n"
    "        float t = d / (blur * 1.5);\n"
    "        if (t >= 1.0) discard;\n"
    "        float g = (exp(-2.0 * t * t) - 0.135335) * 1.156818;\n"
    "        float cov = t <= 0.0 ? 1.0 - 0.5 * g : 0.5 * g;\n"
    "        if (cov <= 0.0) discard;\n"
    "        frag_color = vec4(v_fill.rgb, v_fill.a * cov * cm);\n"
    "        return;\n"
    "    }\n"
    "    float aa = 1.0;\n"
    "    float cov;\n"
    "#if defined(SDF_MASK_EDGE)\n"
    // Stencil-mask twin (the rounded-clip bracket): write STRICTLY
    // inside the shape — the pixel-center hard edge. The smoothstep
    // band would extend the write ~1px OUTSIDE the rounded rect: at
    // large radii an invisible 1px overshoot, at CSS-small radii
    // (2pt on a 4pt-tall track) the band covers the whole corner arc
    // and the rounded clip degenerates to a sharp rect. The visible
    // cut edge keeps its AA from the content's own rendering; the
    // stencil itself is binary, so a band buys nothing here.
    "    cov = d > 0.0 ? 0.0 : 1.0;\n"
    "#elif SDF_EDGE_AA\n"
    "    cov = 1.0 - smoothstep(-aa, aa, d);\n"
    "#else\n"
    // Hard edges under MSAA: the FS runs PER SAMPLE (sample shading is
    // enabled around the batch draws in sh_draw_sdf), so this in/out
    // test on the interpolated d lands per sample — exactly the
    // coverage the tessellated quads get from MSAA rasterization, and
    // per-sample BLENDING matches them too (an analytic per-pixel alpha
    // average cannot reproduce stacked-edge blending). The smoothstep
    // would double-antialias.
    "    cov = d > 0.0 ? 0.0 : 1.0;\n"
    "#endif\n"
    "#ifdef SDF_COV_TEST\n"
    "    frag_color = vec4(cov, cm, 0.0, 1.0);\n"
    "    return;\n"
    "#endif\n"
    "    if (cov <= 0.0) discard;\n"
    // Fill color: analytic gradient (GRADIENT_SHADERS.md) or the
    // fill/fill2 Gouraud pair. kind 1 linear: t = dot(p, (kx,ky)) + off
    // (the CPU precomputed axis projection); kind 2 radial:
    // t = length((p - c) * (1/rx, 1/ry)). The stop colors ride the
    // shared ramp texture — one fetch, v_grad0.y is the row v.
    "    vec4 fill = v_grad0.x > 0.5\n"
    "        ? texture(atlas_smp, vec2(\n"
    "              v_grad0.x < 1.5\n"
    "                  ? clamp(v_p.x * v_grad0.z + v_p.y * v_grad0.w + v_grad1.x, 0.0, 1.0)\n"
    "                  : clamp(length((v_p - v_grad0.zw) * v_grad1.xy), 0.0, 1.0),\n"
    "              v_grad0.y))\n"
    "        : mix(v_fill, v_fill2,\n"
    "              v_ext.z > 0.5\n"
    "                  ? clamp((v_p.x / max(2.0 * v_half.x, 1e-4)\n"
    "                          + v_p.y / max(2.0 * v_half.y, 1e-4) + 1.0) * 0.5,\n"
    "                         0.0, 1.0)\n"
    "                  : clamp(v_p.y / max(2.0 * v_half.y, 1e-4) + 0.5, 0.0, 1.0));\n"
    "    vec4 color = fill;\n"
    "    if (v_stroke.a > 0.0 && v_ext.x > 0.0) {\n"
    "        float sw = v_ext.x * ppp;\n"
    "#if SDF_EDGE_AA\n"
    "        float inside = 1.0 - smoothstep(-aa, aa, d + sw);\n"
    "#else\n"
    "        float inside = (d + sw) > 0.0 ? 0.0 : 1.0;\n"
    "#endif\n"
    "        color = mix(v_stroke, fill, inside);\n"
    "    }\n"
    "    frag_color = vec4(color.rgb, color.a * cov * cm);\n"
    "}\n";
#elif defined(SOKOL_GLES3)
// Same shader for GLES3 (Android/iOS direct path). layout(location) is
// ES 3.00-legal on VERTEX INPUTS and fragment outputs ONLY — never on
// varyings (strict compilers like Kirin's Maleoon reject it with
// "Qualifier 'location' is not allowed"; Adreno merely tolerates it).
static const char SH_SDF_VS[] =
    "#version 300 es\n"
    "layout(location = 0) in vec2 corner;\n"
    "layout(location = 1) in vec4 i_rect;\n"
    "layout(location = 2) in vec4 i_radii;\n"
    "layout(location = 3) in vec4 i_fill;\n"
    "layout(location = 4) in vec4 i_fill2;\n"
    "layout(location = 5) in vec4 i_stroke;\n"
    "layout(location = 6) in vec4 i_params;\n"
    "layout(location = 7) in vec4 i_ext;\n"
    "layout(location = 8) in vec4 i_clip;\n"
    "layout(location = 9) in vec4 i_uv;\n"
    "layout(location = 10) in vec4 i_grad0;\n"
    "layout(location = 11) in vec4 i_grad1;\n"
    "uniform mat4 u_mvp;\n"
    "out vec2 v_p;\n"
    "out vec2 v_uv01;\n"
    "flat out vec2 v_half;\n"
    "flat out vec4 v_radii;\n"
    "flat out vec4 v_fill;\n"
    "flat out vec4 v_fill2;\n"
    "flat out vec4 v_stroke;\n"
    "flat out vec4 v_params;\n"
    "flat out vec4 v_ext;\n"
    "flat out vec4 v_clip;\n"
    "flat out vec4 v_uv;\n"
    "flat out vec4 v_grad0;\n"
    "flat out vec4 v_grad1;\n"
    "void main() {\n"
    "    v_p = corner * i_rect.zw;\n"
    "    v_uv01 = corner * 0.5 + 0.5;\n"
    "    v_half = i_params.xy;\n"
    "    v_radii = i_radii;\n"
    "    v_fill = i_fill;\n"
    "    v_fill2 = i_fill2;\n"
    "    v_stroke = i_stroke;\n"
    "    v_params = i_params;\n"
    "    v_ext = i_ext;\n"
    "    v_clip = i_clip;\n"
    "    v_uv = i_uv;\n"
    "    v_grad0 = i_grad0;\n"
    "    v_grad1 = i_grad1;\n"
    "    gl_Position = u_mvp * vec4(i_rect.xy + v_p, 0.0, 1.0);\n"
    "}\n";
// Non-instanced mask/unmask twin — see the GLCORE comment above.
static const char SH_SDF_MASK_VS[] =
    "#version 300 es\n"
    "layout(location = 0) in vec2 corner;\n"
    "uniform mat4 u_mvp;\n"
    "uniform vec4 u_rect;  // center.xy, half.xy (points)\n"
    "uniform vec4 u_radii;\n"
    "uniform vec4 u_mparam; // shape half xy, -, ppp\n"
    "out vec2 v_p;\n"
    "flat out vec2 v_half;\n"
    "flat out vec4 v_radii;\n"
    "flat out vec4 v_fill;\n"
    "flat out vec4 v_fill2;\n"
    "flat out vec4 v_stroke;\n"
    "flat out vec4 v_params;\n"
    "flat out vec4 v_ext;\n"
    "flat out vec4 v_clip;\n"
    "flat out vec4 v_uv;\n"
    "flat out vec4 v_grad0;\n"
    "flat out vec4 v_grad1;\n"
    "out vec2 v_uv01;\n"
    "void main() {\n"
    "    v_p = corner * u_rect.zw;\n"
    "    v_uv01 = corner * 0.5 + 0.5;\n"
    "    v_clip = vec4(-1e9, -1e9, 1e9, 1e9);\n"
    "    v_uv = vec4(0.0);\n"
    "    v_grad0 = vec4(0.0);\n"
    "    v_grad1 = vec4(0.0);\n"
    "    v_half = u_mparam.xy;\n"
    "    v_radii = u_radii;\n"
    "    v_fill = vec4(1.0);\n"
    "    v_fill2 = vec4(1.0);\n"
    "    v_stroke = vec4(0.0);\n"
    "    v_params = vec4(0.0);\n"
    "    v_ext = vec4(0.0, u_mparam.w, 0.0, 0.0);\n"
    "    gl_Position = u_mvp * vec4(u_rect.xy + v_p, 0.0, 1.0);\n"
    "}\n";
static const char SH_SDF_FS[] =
    "#version 300 es\n"
    "precision mediump float;\n"
    "in vec2 v_p;\n"
    "flat in vec2 v_half;\n"
    "flat in vec4 v_radii;\n"
    "flat in vec4 v_fill;\n"
    "flat in vec4 v_fill2;\n"
    "flat in vec4 v_stroke;\n"
    "flat in vec4 v_params;\n"
    "flat in vec4 v_ext;\n"
    "flat in vec4 v_clip;\n"
    "flat in vec4 v_uv;\n"
    "flat in vec4 v_grad0;\n"
    "flat in vec4 v_grad1;\n"
    "in vec2 v_uv01;\n"
    "uniform sampler2D atlas_smp;\n"
    "out vec4 frag_color;\n"
    "float sd_round_box(vec2 p, vec2 half_size, vec4 radii) {\n"
    "    float r = p.x < 0.0 ? (p.y < 0.0 ? radii.x : radii.w)\n"
    "                        : (p.y < 0.0 ? radii.y : radii.z);\n"
    "    r = min(r, min(half_size.x, half_size.y));\n"
    "    vec2 q = abs(p) - half_size + r;\n"
    "    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;\n"
    "}\n"
    "void main() {\n"
    "#ifdef SDF_SS_TEST\n"
    "    frag_color = vec4(float(gl_SampleID) * 0.25, 0.0, 0.0, 1.0);\n"
    "    return;\n"
    "#endif\n"
    // Per-instance scissor: the clip rect rides the instance in FB
    // pixels, Y ALREADY BOTTOM-UP (the caller flips — gl_FragCoord is
    // bottom-up). Under hard mode the FS runs per sample (enabled in
    // sh_draw_sdf), so gl_FragCoord is the SAMPLE position — this step
    // then matches the sample-accurate hardware scissor exactly.
    "    vec2 fp = gl_FragCoord.xy;\n"
    "    float cm = step(v_clip.x, fp.x) * step(fp.x, v_clip.z)\n"
    "             * step(v_clip.y, fp.y) * step(fp.y, v_clip.w);\n"
    "    if (cm <= 0.0) discard;\n"
    "    float ppp = max(v_ext.y, 1.0);\n"
    "    float d = sd_round_box(v_p, v_half, v_radii) * ppp;\n"
    "    if (v_params.z > 0.5) {\n"
    // Outset box-shadow, CSS/Skia semantics: the gaussian (sigma =
    // blur/2) is CENTERED on the caster silhouette, so the coverage
    // ramps on BOTH sides — half the color alpha at the edge, 0 at
    // ~1.5*blur outside and full at ~1.5*blur inside (1 - 0.5*g; a
    // solid interior read as an extra hard-edged shadow on the
    // offset/spread strip). exp(-2t^2)
    // is the gaussian's tail; renormalized to hit exactly 0 at the
    // quad rim (t = 1.5) so the rim never cuts the curve.
    "    if (v_params.z > 1.5) {\n"
    // Textured glyph quad: the atlas texel carries the coverage in its
    // alpha, the instance color is the text color — same math the sgl
    // text path did (tex * color under the shared alpha blend). Under
    // hard mode the FS runs per sample, but EVERYTHING here evaluates
    // at the PIXEL CENTER (pc): the per-sample outputs then coincide,
    // the resolve keeps the per-pixel sgl text look — per-sample UVs
    // would fetch 4 subpixel-shifted texels and per-sample clip steps
    // would soften every glyph edge (the twinshot html text diffs).
    "#if !SDF_EDGE_AA\n"
    "        vec2 pc = floor(gl_FragCoord.xy) + vec2(0.5);\n"
    "        vec2 vpc = v_p - (gl_FragCoord.xy - pc) / ppp;\n"
    "        vec2 uv01 = vpc / max(2.0 * v_half, 1e-4) + 0.5;\n"
    "        float cmc = step(v_clip.x, pc.x) * step(pc.x, v_clip.z)\n"
    "                  * step(v_clip.y, pc.y) * step(pc.y, v_clip.w);\n"
    "#else\n"
    "#define uv01 v_uv01\n"
    "#define cmc cm\n"
    "#endif\n"
    "        vec4 t = texture(atlas_smp, mix(v_uv.xy, v_uv.zw, uv01));\n"
    "#ifdef SDF_TEX_TEST\n"
    "        frag_color = vec4(t.a * t.r, t.a * t.r, t.a * t.r, 1.0);\n"
    "        return;\n"
    "#endif\n"
    "#ifdef SDF_UV_TEST\n"
    // the ACTUAL fetched uv — a geometry offset shows up directly
    // against the Crystal-side glyph dump ([sdf-glyph] uv=…).
    "        frag_color = vec4(mix(v_uv.x, v_uv.z, uv01.x), mix(v_uv.y, v_uv.w, uv01.y), 0.0, 1.0);\n"
    "        return;\n"
    "#endif\n"
    // coverage = a*r: the R8 atlas samples as (cov,0,0,1), the RGBA
    // fallback as (1,1,1,cov) — the product is cov either way.
    "        float a = t.a * t.r * v_fill.a * cmc;\n"
    "        if (a <= 0.0) discard;\n"
    "        frag_color = vec4(v_fill.rgb, a);\n"
    "        return;\n"
    "    }\n"
    "        float blur = max(v_params.w * ppp, 1.0);\n"
    "        float t = d / (blur * 1.5);\n"
    "        if (t >= 1.0) discard;\n"
    "        float g = (exp(-2.0 * t * t) - 0.135335) * 1.156818;\n"
    "        float cov = t <= 0.0 ? 1.0 - 0.5 * g : 0.5 * g;\n"
    "        if (cov <= 0.0) discard;\n"
    "        frag_color = vec4(v_fill.rgb, v_fill.a * cov * cm);\n"
    "        return;\n"
    "    }\n"
    "    float aa = 1.0;\n"
    "    float cov;\n"
    "#if defined(SDF_MASK_EDGE)\n"
    // Stencil-mask twin (the rounded-clip bracket): write STRICTLY
    // inside the shape — the pixel-center hard edge. The smoothstep
    // band would extend the write ~1px OUTSIDE the rounded rect: at
    // large radii an invisible 1px overshoot, at CSS-small radii
    // (2pt on a 4pt-tall track) the band covers the whole corner arc
    // and the rounded clip degenerates to a sharp rect. The visible
    // cut edge keeps its AA from the content's own rendering; the
    // stencil itself is binary, so a band buys nothing here.
    "    cov = d > 0.0 ? 0.0 : 1.0;\n"
    "#elif SDF_EDGE_AA\n"
    "    cov = 1.0 - smoothstep(-aa, aa, d);\n"
    "#else\n"
    // Hard edges under MSAA: the FS runs PER SAMPLE (sample shading is
    // enabled around the batch draws in sh_draw_sdf), so this in/out
    // test on the interpolated d lands per sample — exactly the
    // coverage the tessellated quads get from MSAA rasterization, and
    // per-sample BLENDING matches them too (an analytic per-pixel alpha
    // average cannot reproduce stacked-edge blending). The smoothstep
    // would double-antialias.
    "    cov = d > 0.0 ? 0.0 : 1.0;\n"
    "#endif\n"
    "#ifdef SDF_COV_TEST\n"
    "    frag_color = vec4(cov, cm, 0.0, 1.0);\n"
    "    return;\n"
    "#endif\n"
    "    if (cov <= 0.0) discard;\n"
    // Fill color: analytic gradient (GRADIENT_SHADERS.md) or the
    // fill/fill2 Gouraud pair. kind 1 linear: t = dot(p, (kx,ky)) + off
    // (the CPU precomputed axis projection); kind 2 radial:
    // t = length((p - c) * (1/rx, 1/ry)). The stop colors ride the
    // shared ramp texture — one fetch, v_grad0.y is the row v.
    "    vec4 fill = v_grad0.x > 0.5\n"
    "        ? texture(atlas_smp, vec2(\n"
    "              v_grad0.x < 1.5\n"
    "                  ? clamp(v_p.x * v_grad0.z + v_p.y * v_grad0.w + v_grad1.x, 0.0, 1.0)\n"
    "                  : clamp(length((v_p - v_grad0.zw) * v_grad1.xy), 0.0, 1.0),\n"
    "              v_grad0.y))\n"
    "        : mix(v_fill, v_fill2,\n"
    "              v_ext.z > 0.5\n"
    "                  ? clamp((v_p.x / max(2.0 * v_half.x, 1e-4)\n"
    "                          + v_p.y / max(2.0 * v_half.y, 1e-4) + 1.0) * 0.5,\n"
    "                         0.0, 1.0)\n"
    "                  : clamp(v_p.y / max(2.0 * v_half.y, 1e-4) + 0.5, 0.0, 1.0));\n"
    "    vec4 color = fill;\n"
    "    if (v_stroke.a > 0.0 && v_ext.x > 0.0) {\n"
    "        float sw = v_ext.x * ppp;\n"
    "#if SDF_EDGE_AA\n"
    "        float inside = 1.0 - smoothstep(-aa, aa, d + sw);\n"
    "#else\n"
    "        float inside = (d + sw) > 0.0 ? 0.0 : 1.0;\n"
    "#endif\n"
    "        color = mix(v_stroke, fill, inside);\n"
    "    }\n"
    "    frag_color = vec4(color.rgb, color.a * cov * cm);\n"
    "}\n";
#endif

// Lazy resource creation, same locking/defer rules as sh_ensure_pipelines.
static void sh_sdf_ensure(void) {
    if (g_sdf_state && g_mask_state) return;
    SH_LAZY_LOCK();
    if (g_sdf_state && g_mask_state) { SH_LAZY_UNLOCK(); return; }
    if (!sh_gl_ok()) { SH_LAZY_UNLOCK(); return; } // retry next frame
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3)
    // Assemble the batch FS with SDF_EDGE_AA injected after the #version
    // line: 1 keeps the shader's own smoothstep AA (single-sample), 0
    // takes hard edges under MSAA (sample coverage does the AA — the
    // smoothstep would double-antialias every edge; g_sdf_hard). The
    // mask/unmask twin below always gets 1: it draws in BOTH render
    // modes (the rounded-clip bracket), so it must not change behavior.
    char fs_src[8192];
    const char* fs = SH_SDF_FS;
    const char* nl = strchr(fs, '\n');
    g_sdf_hard = 0;
    char prelude[64] = "";
#if defined(SOKOL_GLCORE)
    sg_swapchain sc_seen = sglue_swapchain();
    // Hard-edge mode needs the FS per sample (sample shading, see
    // sh_draw_sdf) — any multisampled swapchain qualifies.
    if (sc_seen.sample_count > 1) g_sdf_hard = 1;
    // EGUI_SDF_DEBUG=2: sample-shading probe — gl_SampleID into red.
    // A resolved red ≈ 95 (255·0.375) means the FS runs per sample; a
    // flat 0 means pixel broadcast. DEBUG=3: SDF_TEX_TEST — the glyph
    // branch dumps the fetched atlas alpha instead of blending it.
    if (getenv("EGUI_SDF_DEBUG")) {
        char v = getenv("EGUI_SDF_DEBUG")[0];
        if (v == '2') snprintf(prelude, sizeof prelude, "#define SDF_SS_TEST 1\n");
        if (v == '3') snprintf(prelude, sizeof prelude, "#define SDF_TEX_TEST 1\n");
        if (v == '4') snprintf(prelude, sizeof prelude, "#define SDF_UV_TEST 1\n");
        if (v == '5') snprintf(prelude, sizeof prelude, "#define SDF_COV_TEST 1\n");
    }
    if (getenv("EGUI_SDF_DEBUG"))
        fprintf(stderr, "[sdf] hard=%d (swapchain samples=%d)\n",
                g_sdf_hard, sc_seen.sample_count);
#endif
    snprintf(fs_src, sizeof fs_src, "%.*s\n#define SDF_EDGE_AA %d\n%s%s",
             (int)(nl - fs), fs, g_sdf_hard ? 0 : 1, prelude, nl + 1);
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    sd.vertex_func.source = SH_SDF_VS;
    sd.fragment_func.source = fs_src;
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].glsl_uniforms[0].glsl_name = "u_mvp";
    sd.uniform_blocks[0].glsl_uniforms[0].type = SG_UNIFORMTYPE_MAT4;
    sd.views[0].texture.stage = SG_SHADERSTAGE_FRAGMENT;
    sd.views[0].texture.image_type = SG_IMAGETYPE_2D;
    sd.views[0].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
    sd.samplers[0].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.samplers[0].sampler_type = SG_SAMPLERTYPE_FILTERING;
    sd.texture_sampler_pairs[0].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.texture_sampler_pairs[0].view_slot = 0;
    sd.texture_sampler_pairs[0].sampler_slot = 0;
    sd.texture_sampler_pairs[0].glsl_name = "atlas_smp";
    sd.label = "egui-cr-sdf-shader";
    g_sdf_shd = sg_make_shader(&sd);
    if (g_sdf_shd.id == 0) {
        g_sdf_state = g_mask_state = -1;
        SH_LAZY_UNLOCK();
        return;
    }
    // Mask/unmask twin: same FS, a VS fed by uniforms — no instance
    // buffer, so bracket edges never touch the update-once ring. Always
    // SDF_EDGE_AA 1 (its own smoothstep AA): the bracket draws in BOTH
    // render modes, so its look must not depend on the SDF mode.
    // SDF_MASK_EDGE hardens that AA into a pixel-center edge: the
    // stencil write must not spill past the shape (see the FS).
    snprintf(fs_src, sizeof fs_src,
             "%.*s\n#define SDF_EDGE_AA 1\n#define SDF_MASK_EDGE 1\n%s",
             (int)(nl - fs), fs, nl + 1);
    memset(&sd, 0, sizeof sd);
    sd.vertex_func.source = SH_SDF_MASK_VS;
    sd.fragment_func.source = fs_src;
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].glsl_uniforms[0].glsl_name = "u_mvp";
    sd.uniform_blocks[0].glsl_uniforms[0].type = SG_UNIFORMTYPE_MAT4;
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[1].size = 48;
    sd.uniform_blocks[1].glsl_uniforms[0].glsl_name = "u_rect";
    sd.uniform_blocks[1].glsl_uniforms[0].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[1].glsl_uniforms[1].glsl_name = "u_radii";
    sd.uniform_blocks[1].glsl_uniforms[1].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[1].glsl_uniforms[2].glsl_name = "u_mparam";
    sd.uniform_blocks[1].glsl_uniforms[2].type = SG_UNIFORMTYPE_FLOAT4;
    sd.label = "egui-cr-sdf-mask-shader";
    g_sdf_mask_shd = sg_make_shader(&sd);
    if (g_sdf_mask_shd.id == 0) {
        g_sdf_state = g_mask_state = -1;
        SH_LAZY_UNLOCK();
        return;
    }
    static const float quad[12] = {
        -1.0f, -1.0f,  1.0f, -1.0f,  1.0f,  1.0f,
        -1.0f, -1.0f,  1.0f,  1.0f, -1.0f,  1.0f,
    };
    g_sdf_quad = sg_make_buffer(&(sg_buffer_desc){
        .size = sizeof quad,
        .usage = {.vertex_buffer = true, .immutable = true},
        .data = {.ptr = quad, .size = sizeof quad},
        .label = "egui-cr-sdf-quad",
    });
    g_sdf_ring = (sg_buffer*)calloc((size_t)SH_SDF_RING, sizeof(sg_buffer));
    if (!g_sdf_ring) {
        g_sdf_state = g_mask_state = -1;
        SH_LAZY_UNLOCK();
        return;
    }
    g_sdf_ring_cap = SH_SDF_RING;
    for (int i = 0; i < g_sdf_ring_cap; i++) {
        g_sdf_ring[i] = sg_make_buffer(&(sg_buffer_desc){
            .size = (size_t)SH_SDF_MAX_INST * SH_SDF_INST_BYTES,
            .usage = {.vertex_buffer = true, .dynamic_update = true},
            .label = "egui-cr-sdf-inst",
        });
    }
    // Inherit the swapchain's formats/sample count the same way
    // _sgl_init_pipeline takes them from the sgl context (a raw
    // sg_pipeline_desc alone would fall back to generic defaults).
    sg_swapchain sc = sglue_swapchain();
    sg_pipeline_desc pd;
    memset(&pd, 0, sizeof pd);
    pd.shader = g_sdf_shd;
    pd.index_type = SG_INDEXTYPE_NONE;
    pd.sample_count = sc.sample_count;
    pd.depth.pixel_format = sc.depth_format;
    pd.colors[0].pixel_format = sc.color_format;
    pd.colors[0].write_mask = SG_COLORMASK_RGBA;
    pd.colors[0].blend = (sg_blend_state){
        .enabled = true, // same blend as the alpha pipeline (g_alpha_pip)
        .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
        .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
        .src_factor_alpha = SG_BLENDFACTOR_ONE,
        .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
    };
    pd.layout.buffers[0].stride = 8; // static quad: 2 floats
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2;
    pd.layout.buffers[1].stride = SH_SDF_INST_BYTES; // PER_INSTANCE vec4×11
    pd.layout.buffers[1].step_func = SG_VERTEXSTEP_PER_INSTANCE;
    for (int i = 0; i < 11; i++)
        pd.layout.attrs[1 + i] = (sg_vertex_attr_state){
            .buffer_index = 1, .offset = (uint16_t)(i * 16),
            .format = SG_VERTEXFORMAT_FLOAT4,
        };
    pd.label = "egui-cr-sdf-pip";
    g_sdf_pip = sg_make_pipeline(&pd);
    // The rounded-clip set: content twin first (same blend, + stencil
    // test), then the writers (color off, stencil REPLACE ref 1/0).
    pd.stencil = sh_clip_stencil();
    pd.label = "egui-cr-sdf-pip-st";
    g_sdf_pip_st = sg_make_pipeline(&pd);
    pd.stencil = (sg_stencil_state){
        .enabled = true,
        .front = { .compare = SG_COMPAREFUNC_ALWAYS,
                   .fail_op = SG_STENCILOP_KEEP,
                   .depth_fail_op = SG_STENCILOP_KEEP,
                   .pass_op = SG_STENCILOP_REPLACE },
        .back = { .compare = SG_COMPAREFUNC_ALWAYS,
                  .fail_op = SG_STENCILOP_KEEP,
                  .depth_fail_op = SG_STENCILOP_KEEP,
                  .pass_op = SG_STENCILOP_REPLACE },
        .read_mask = 0xFF, .write_mask = 0xFF, .ref = 1,
    };
    // The writers drop the instance buffer: their shader is the
    // uniform-fed twin (no attrs past slot 0, no per-instance step).
    pd.shader = g_sdf_mask_shd;
    pd.layout.buffers[1].stride = 0;
    pd.layout.buffers[1].step_func = SG_VERTEXSTEP_PER_VERTEX;
    for (int i = 0; i < 11; i++)
        pd.layout.attrs[1 + i] = (sg_vertex_attr_state){0};
    pd.colors[0].write_mask = SG_COLORMASK_NONE;
    pd.colors[0].blend.enabled = false;
    pd.label = "egui-cr-sdf-mask-pip";
    g_sdf_mask_pip = sg_make_pipeline(&pd);
    pd.stencil.ref = 0;
    pd.label = "egui-cr-sdf-unmask-pip";
    g_sdf_unmask_pip = sg_make_pipeline(&pd);
    pd.stencil = (sg_stencil_state){0};
    pd.colors[0].write_mask = SG_COLORMASK_RGBA;
    pd.colors[0].blend.enabled = true;
    bool ok = g_sdf_pip.id != 0 && g_sdf_quad.id != 0 &&
              g_sdf_pip_st.id != 0 && g_sdf_mask_pip.id != 0 &&
              g_sdf_mask_shd.id != 0;
    for (int i = 0; i < g_sdf_ring_cap; i++) ok = ok && g_sdf_ring[i].id != 0;
    g_sdf_state = ok ? 1 : -1;
    g_mask_state = ok ? 1 : -1; // the mask set is part of the same build
#elif defined(SOKOL_VULKAN)
    // No runtime GLSL on Vulkan — the instanced BATCH shader stays
    // unavailable (EGUI_SDF keeps its tessellated fallback), but the
    // rounded-clip mask has SPIR-V twins (`rake shaders`, src/c_extensions/
    // shaders/sdf_mask_spv.h): the stencil bracket works here too, so
    // overflow:hidden corners round on this backend like on GL.
    static const float quad[12] = {
        -1.0f, -1.0f,  1.0f, -1.0f,  1.0f,  1.0f,
        -1.0f, -1.0f,  1.0f,  1.0f, -1.0f,  1.0f,
    };
    g_sdf_quad = sg_make_buffer(&(sg_buffer_desc){
        .size = sizeof quad,
        .usage = {.vertex_buffer = true, .immutable = true},
        .data = {.ptr = quad, .size = sizeof quad},
        .label = "egui-cr-sdf-quad",
    });
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    sd.vertex_func.bytecode.ptr = sh_sdf_mask_vs_spv;
    sd.vertex_func.bytecode.size = sh_sdf_mask_vs_spv_len;
    sd.fragment_func.bytecode.ptr = sh_sdf_mask_fs_spv;
    sd.fragment_func.bytecode.size = sh_sdf_mask_fs_spv_len;
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].spirv_set0_binding_n = 0;
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[1].size = 48;
    sd.uniform_blocks[1].spirv_set0_binding_n = 1;
    sd.label = "egui-cr-sdf-mask-shader";
    g_sdf_mask_shd = sg_make_shader(&sd);
    // NOT sglue_swapchain(): it rides sapp_acquire_swapchain(), and the
    // frame already holds the acquire (the pass setup) — a second one
    // asserts under Vulkan (swapchain_acquired). sglue_environment()
    // carries the same three values through the proper sapp→sg pixel
    // format conversion, with no swapchain side effects.
    sg_environment env = sglue_environment();
    sg_pipeline_desc pd;
    memset(&pd, 0, sizeof pd);
    pd.shader = g_sdf_mask_shd;
    pd.index_type = SG_INDEXTYPE_NONE;
    pd.sample_count = env.defaults.sample_count;
    pd.depth.pixel_format = env.defaults.depth_format;
    pd.colors[0].pixel_format = env.defaults.color_format;
    pd.colors[0].write_mask = SG_COLORMASK_NONE;
    pd.colors[0].blend.enabled = false;
    pd.layout.buffers[0].stride = 8; // static quad: 2 floats, no instances
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2;
    pd.stencil = (sg_stencil_state){
        .enabled = true,
        .front = { .compare = SG_COMPAREFUNC_ALWAYS,
                   .fail_op = SG_STENCILOP_KEEP,
                   .depth_fail_op = SG_STENCILOP_KEEP,
                   .pass_op = SG_STENCILOP_REPLACE },
        .back = { .compare = SG_COMPAREFUNC_ALWAYS,
                  .fail_op = SG_STENCILOP_KEEP,
                  .depth_fail_op = SG_STENCILOP_KEEP,
                  .pass_op = SG_STENCILOP_REPLACE },
        .read_mask = 0xFF, .write_mask = 0xFF, .ref = 1,
    };
    pd.label = "egui-cr-sdf-mask-pip";
    g_sdf_mask_pip = sg_make_pipeline(&pd);
    pd.stencil.ref = 0;
    pd.label = "egui-cr-sdf-unmask-pip";
    g_sdf_unmask_pip = sg_make_pipeline(&pd);
    g_sdf_state = -1;
    g_mask_state = (g_sdf_quad.id && g_sdf_mask_shd.id &&
                    g_sdf_mask_pip.id && g_sdf_unmask_pip.id) ? 1 : -1;
#elif defined(SOKOL_METAL)
    // Runtime-compiled MSL (the video pipeline's route — see
    // SH_VIDEO_VS_MTL): the FULL batch path via the instanced MSL twins
    // (SH_SDF_VS_MTL/SH_SDF_FS_MTL — the FS integrates over the MSAA
    // sample pattern; no per-sample shading exists on Metal), plus the
    // rounded-clip MASK subset as before — sh_stencil_ok() lights up
    // and the bracket works like on GL/Vulkan.
    static const float quad[12] = {
        -1.0f, -1.0f,  1.0f, -1.0f,  1.0f,  1.0f,
        -1.0f, -1.0f,  1.0f,  1.0f, -1.0f,  1.0f,
    };
    g_sdf_quad = sg_make_buffer(&(sg_buffer_desc){
        .size = sizeof quad,
        .usage = {.vertex_buffer = true, .immutable = true},
        .data = {.ptr = quad, .size = sizeof quad},
        .label = "egui-cr-sdf-quad",
    });
    // Instance-append ring (same as the GL branch — sg_append_buffer
    // allows many appends per frame, batches share slots).
    g_sdf_ring = (sg_buffer*)calloc((size_t)SH_SDF_RING, sizeof(sg_buffer));
    g_sdf_ring_cap = g_sdf_ring ? SH_SDF_RING : 0;
    for (int i = 0; g_sdf_ring && i < g_sdf_ring_cap; i++) {
        g_sdf_ring[i] = sg_make_buffer(&(sg_buffer_desc){
            .size = (size_t)SH_SDF_MAX_INST * SH_SDF_INST_BYTES,
            .usage = {.vertex_buffer = true, .dynamic_update = true},
            .label = "egui-cr-sdf-inst",
        });
    }
    // NOT sglue_swapchain(): the Vulkan comment — a second acquire on a
    // frame that already holds one asserts. sglue_environment() carries
    // the same formats/sample count with no swapchain side effects.
    sg_environment env = sglue_environment();
    sg_pipeline_desc pd;
    sg_shader_desc sd;
    if (g_sdf_ring) {
        // Batch shader: instanced MSL twins — VS mvp at buffer(0), FS
        // atlas at texture(0)/sampler(0). SDF_SAMPLES follows the
        // swapchain sample count (4 → pattern loop, 1 → center test).
        char fs_src[8192];
        snprintf(fs_src, sizeof fs_src, "#define SDF_SAMPLES %d\n%s",
                 env.defaults.sample_count > 1 ? 4 : 1, SH_SDF_FS_MTL);
        memset(&sd, 0, sizeof sd);
        sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
        sd.uniform_blocks[0].size = 64;
        sd.uniform_blocks[0].msl_buffer_n = 0;
        sd.views[0].texture.stage = SG_SHADERSTAGE_FRAGMENT;
        sd.views[0].texture.image_type = SG_IMAGETYPE_2D;
        sd.views[0].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
        sd.views[0].texture.msl_texture_n = 0;
        sd.samplers[0].stage = SG_SHADERSTAGE_FRAGMENT;
        sd.samplers[0].sampler_type = SG_SAMPLERTYPE_FILTERING;
        sd.samplers[0].msl_sampler_n = 0;
        sd.texture_sampler_pairs[0].stage = SG_SHADERSTAGE_FRAGMENT;
        sd.texture_sampler_pairs[0].view_slot = 0;
        sd.texture_sampler_pairs[0].sampler_slot = 0;
        sd.vertex_func.source = SH_SDF_VS_MTL;
        sd.fragment_func.source = fs_src;
        sd.label = "egui-cr-sdf-shader";
        g_sdf_shd = sg_make_shader(&sd);
        // Inherit the environment's formats/sample count (the GL branch
        // takes them from the swapchain view).
        memset(&pd, 0, sizeof pd);
        pd.shader = g_sdf_shd;
        pd.index_type = SG_INDEXTYPE_NONE;
        pd.sample_count = env.defaults.sample_count;
        pd.depth.pixel_format = env.defaults.depth_format;
        pd.colors[0].pixel_format = env.defaults.color_format;
        pd.colors[0].write_mask = SG_COLORMASK_RGBA;
        pd.colors[0].blend = (sg_blend_state){
            .enabled = true, // same blend as the alpha pipeline
            .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
            .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .src_factor_alpha = SG_BLENDFACTOR_ONE,
            .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
        };
        pd.layout.buffers[0].stride = 8; // static quad: 2 floats
        pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2;
        pd.layout.buffers[1].stride = SH_SDF_INST_BYTES; // PER_INSTANCE vec4×11
        pd.layout.buffers[1].step_func = SG_VERTEXSTEP_PER_INSTANCE;
        for (int i = 0; i < 11; i++)
            pd.layout.attrs[1 + i] = (sg_vertex_attr_state){
                .buffer_index = 1, .offset = (uint16_t)(i * 16),
                .format = SG_VERTEXFORMAT_FLOAT4,
            };
        pd.label = "egui-cr-sdf-pip";
        g_sdf_pip = sg_make_pipeline(&pd);
        // Rounded-clip content twin (same setup as the GL branch).
        pd.stencil = sh_clip_stencil();
        pd.label = "egui-cr-sdf-pip-st";
        g_sdf_pip_st = sg_make_pipeline(&pd);
    }
    memset(&sd, 0, sizeof sd);
    // MSL bind slots (see SH_SDF_MASK_VS_MTL): VS mvp at buffer(0), the
    // shape block at buffer(1) — mirrors sh_draw_seg_mask's
    // sg_apply_uniforms(0/1) calls.
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].msl_buffer_n = 0;
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[1].size = 48;
    sd.uniform_blocks[1].msl_buffer_n = 1;
    sd.vertex_func.source = SH_SDF_MASK_VS_MTL;
    sd.fragment_func.source = SH_SDF_MASK_FS_MTL;
    sd.label = "egui-cr-sdf-mask-shader";
    g_sdf_mask_shd = sg_make_shader(&sd);
    memset(&pd, 0, sizeof pd);
    pd.shader = g_sdf_mask_shd;
    pd.index_type = SG_INDEXTYPE_NONE;
    pd.sample_count = env.defaults.sample_count;
    pd.depth.pixel_format = env.defaults.depth_format;
    pd.colors[0].pixel_format = env.defaults.color_format;
    pd.colors[0].write_mask = SG_COLORMASK_NONE;
    pd.colors[0].blend.enabled = false;
    pd.layout.buffers[0].stride = 8; // static quad: 2 floats, no instances
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2;
    pd.stencil = (sg_stencil_state){
        .enabled = true,
        .front = { .compare = SG_COMPAREFUNC_ALWAYS,
                   .fail_op = SG_STENCILOP_KEEP,
                   .depth_fail_op = SG_STENCILOP_KEEP,
                   .pass_op = SG_STENCILOP_REPLACE },
        .back = { .compare = SG_COMPAREFUNC_ALWAYS,
                  .fail_op = SG_STENCILOP_KEEP,
                  .depth_fail_op = SG_STENCILOP_KEEP,
                  .pass_op = SG_STENCILOP_REPLACE },
        .read_mask = 0xFF, .write_mask = 0xFF, .ref = 1,
    };
    pd.label = "egui-cr-sdf-mask-pip";
    g_sdf_mask_pip = sg_make_pipeline(&pd);
    pd.stencil.ref = 0;
    pd.label = "egui-cr-sdf-unmask-pip";
    g_sdf_unmask_pip = sg_make_pipeline(&pd);
    bool batch_ok = g_sdf_shd.id && g_sdf_pip.id && g_sdf_pip_st.id &&
                    g_sdf_quad.id;
    for (int i = 0; batch_ok && i < g_sdf_ring_cap; i++)
        batch_ok = g_sdf_ring[i].id != 0;
    g_sdf_state = batch_ok ? 1 : -1;
    g_mask_state = (g_sdf_quad.id && g_sdf_mask_shd.id &&
                    g_sdf_mask_pip.id && g_sdf_unmask_pip.id) ? 1 : -1;
#else // D3D11/WGPU: no source path — SDF unavailable
    g_sdf_state = g_mask_state = -1;
#endif
    SH_LAZY_UNLOCK();
}

// ---- zero-copy video quad pipeline -----------------------------------------
//
// The totem-style path: decoded VASurface → dmabuf → two plane images
// (Y: R16/R8, UV: GR32/GR88) → this pipeline draws the quad and does
// YUV→RGB with uniform-driven colorimetry (matrix + range resolved on
// the CPU from stream metadata — bt709/bt601 × full/limited × 8/10-bit;
// see src/c_extensions/shaders/video_quad.frag for the math). The dmabuf import
// (sg image creation over external memory) lands next; this section
// owns the shader + pipeline so it is testable independent of import.
//
// Vulkan: SPIR-V blobs from `rake shaders` (src/c_extensions/shaders/
// video_quad_spv.h — no runtime GLSL under Vulkan). GL backends: the
// same shader as runtime-compiled source (uniform NAMES needed there,
// SPIR-V reflects by binding).

#if defined(SOKOL_VULKAN)
#include "video_quad_spv.h"
#endif

static sg_pipeline g_video_pip;
static sg_shader g_video_shd;
static int g_video_state; // 0 not tried, 1 ready, -1 failed

#if defined(SH_VIDEO_MTL)
// Metal: runtime-compiled MSL (sokol compiles source with the default
// "_main" entry on Metal — see _sg_shader_desc_defaults). Buffer and
// texture/sampler slots mirror the msl_*_n fields set in
// sh_video_pipeline_ensure: VS mvp at buffer(0), FS colors at buffer(1),
// Y at texture(0)/sampler(0), UV at texture(1)/sampler(1). The FS block
// is four float4s — byte-identical to the CPU payload {cmat[12], range[4]}.
static const char SH_VIDEO_VS_MTL[] =
    "#include <metal_stdlib>\n"
    "#include <simd/simd.h>\n"
    "using namespace metal;\n"
    "struct video_vs_t { float4x4 mvp; };\n"
    "struct vs_in { float2 pos [[attribute(0)]];\n"
    "              float2 uv [[attribute(1)]]; };\n"
    "struct vs_out { float4 pos [[position]]; float2 uv; };\n"
    "vertex vs_out _main(vs_in in [[stage_in]],\n"
    "                    constant video_vs_t& vu [[buffer(0)]]) {\n"
    "    vs_out o;\n"
    "    o.uv = in.uv;\n"
    "    o.pos = vu.mvp * float4(in.pos, 0.0, 1.0);\n"
    "    return o;\n"
    "}\n";

static const char SH_VIDEO_FS_MTL[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct video_fs_t { float4 c0; float4 c1; float4 c2; float4 range; };\n"
    "struct fs_in { float4 pos [[position]]; float2 uv; };\n"
    "fragment float4 _main(fs_in in [[stage_in]],\n"
    "    texture2d<float> y_tex [[texture(0)]], sampler y_smp [[sampler(0)]],\n"
    "    texture2d<float> uv_tex [[texture(1)]], sampler uv_smp [[sampler(1)]],\n"
    "    constant video_fs_t& fu [[buffer(1)]]) {\n"
    "    float y = y_tex.sample(y_smp, in.uv).r * fu.range.x + fu.range.y;\n"
    "    float2 uv = uv_tex.sample(uv_smp, in.uv).rg * fu.range.z + fu.range.w;\n"
    "    float3x3 cmat = float3x3(fu.c0.xyz, fu.c1.xyz, fu.c2.xyz);\n"
    "    float3 rgb = cmat * float3(y, uv.x, uv.y);\n"
    "    return float4(clamp(rgb, 0.0, 1.0), 1.0);\n"
    "}\n";
#elif !defined(SOKOL_VULKAN)
static const char SH_VIDEO_VS[] =
#if defined(SOKOL_GLCORE)
    "#version 410\n"
#else
    "#version 300 es\n"
    "precision highp float;\n"
#endif
    // PLAIN uniforms, not a std140 block: sokol's GL backend feeds
    // members by name through glUniform*, which cannot reach inside a
    // named uniform block (the SDF shaders do the same)
    "uniform mat4 mvp;\n"
    "layout(location = 0) in vec2 pos;\n"
    "layout(location = 1) in vec2 uv0;\n"
    "out vec2 v_uv;\n"
    "void main() { v_uv = uv0; gl_Position = mvp * vec4(pos, 0.0, 1.0); }\n";
static const char SH_VIDEO_FS[] =
#if defined(SOKOL_GLCORE)
    "#version 410\n"
#else
    "#version 300 es\n"
    "precision highp float;\n"
#endif
    // plain uniforms (see SH_VIDEO_VS) — the mat3 rides as 3 vec4
    // columns: sokol's uniform types have no MAT3, and GL binds
    // per-member anyway (same byte layout the Vulkan block reflects)
    "uniform vec4 cmat0;\n"
    "uniform vec4 cmat1;\n"
    "uniform vec4 cmat2;\n"
    "uniform vec4 range;\n"
    "uniform sampler2D y_smp;\n"
    "uniform sampler2D uv_smp;\n"
    "in vec2 v_uv;\n"
    "layout(location = 0) out vec4 frag_color;\n"
    "void main() {\n"
    "    float y = texture(y_smp, v_uv).r * range.x + range.y;\n"
    "    vec2 uv = texture(uv_smp, v_uv).rg * range.z + range.w;\n"
    "    mat3 cmat = mat3(cmat0.xyz, cmat1.xyz, cmat2.xyz);\n"
    "    vec3 rgb = cmat * vec3(y, uv.x, uv.y);\n"
    "    frag_color = vec4(clamp(rgb, 0.0, 1.0), 1.0);\n"
    "}\n";
#if defined(SH_VIDEO_DXZC)
// Windows zero-copy twin: the D3D11 VideoProcessor already did
// NV12/P010→RGB (colorimetry + range inside VideoProcessorSetOutput
// ColorSpace1), so the FS is a plain fetch of the shared RGBA texture.
static const char SH_VIDEO_FS_RGB[] =
    "#version 410\n"
    "uniform sampler2D rgb_smp;\n"
    "in vec2 v_uv;\n"
    "layout(location = 0) out vec4 frag_color;\n"
    "void main() { frag_color = texture(rgb_smp, v_uv); }\n";
#endif
#endif // !SOKOL_VULKAN

// Create shader + pipeline. Thread-safe via the SDF lazy lock (same
// render-thread ownership: called from the packet replay path).
static void sh_video_pipeline_ensure(void) {
    if (g_video_state) return;
    SH_LAZY_LOCK();
    if (g_video_state) { SH_LAZY_UNLOCK(); return; }
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    // block 0 (VS): mvp; block 1 (FS): cmat (mat3) + range (vec4)
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].spirv_set0_binding_n = 0;
    sd.uniform_blocks[0].glsl_uniforms[0].glsl_name = "mvp";
    sd.uniform_blocks[0].glsl_uniforms[0].type = SG_UNIFORMTYPE_MAT4;
#if defined(SH_VIDEO_DXZC)
    // RGB fetch — no colorimetry block, one texture/sampler pair
    int n_views = 1;
#else
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.uniform_blocks[1].size = 64; // mat3 48 + vec4 16, std140 layout
    sd.uniform_blocks[1].spirv_set0_binding_n = 1;
    // GL binds the std140 mat3 column-wise: 3 FLOAT4 members (this
    // sokol has no MAT3 uniform type) — same byte layout the Vulkan
    // block reflects as a real mat3
    sd.uniform_blocks[1].glsl_uniforms[0].glsl_name = "cmat0";
    sd.uniform_blocks[1].glsl_uniforms[0].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[1].glsl_uniforms[1].glsl_name = "cmat1";
    sd.uniform_blocks[1].glsl_uniforms[1].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[1].glsl_uniforms[2].glsl_name = "cmat2";
    sd.uniform_blocks[1].glsl_uniforms[2].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[1].glsl_uniforms[3].glsl_name = "range";
    sd.uniform_blocks[1].glsl_uniforms[3].type = SG_UNIFORMTYPE_FLOAT4;
    int n_views = 2;
#endif
    for (int i = 0; i < n_views; i++) {
        sd.views[i].texture.stage = SG_SHADERSTAGE_FRAGMENT;
        sd.views[i].texture.image_type = SG_IMAGETYPE_2D;
        sd.views[i].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
        sd.views[i].texture.spirv_set1_binding_n = (uint8_t)i;
        sd.views[i].texture.msl_texture_n = (uint8_t)i;
        sd.samplers[i].stage = SG_SHADERSTAGE_FRAGMENT;
        sd.samplers[i].sampler_type = SG_SAMPLERTYPE_FILTERING;
        sd.samplers[i].spirv_set1_binding_n = (uint8_t)(32 + i);
        sd.samplers[i].msl_sampler_n = (uint8_t)i;
        sd.texture_sampler_pairs[i].stage = SG_SHADERSTAGE_FRAGMENT;
        sd.texture_sampler_pairs[i].view_slot = i;
        sd.texture_sampler_pairs[i].sampler_slot = i;
        sd.texture_sampler_pairs[i].glsl_name =
            i == 0 ? (n_views == 1 ? "rgb_smp" : "y_smp") : "uv_smp";
    }
#if defined(SH_VIDEO_MTL)
    // MSL bind slots (see SH_VIDEO_VS_MTL/FS_MTL): VS block at buffer(0),
    // FS block at buffer(1); the texture/sampler slots are set above.
    sd.uniform_blocks[0].msl_buffer_n = 0;
    sd.uniform_blocks[1].msl_buffer_n = 1;
#endif
#if defined(SOKOL_VULKAN)
    sd.vertex_func.bytecode.ptr = sh_video_vs_spv;
    sd.vertex_func.bytecode.size = sh_video_vs_spv_len;
    sd.fragment_func.bytecode.ptr = sh_video_fs_spv;
    sd.fragment_func.bytecode.size = sh_video_fs_spv_len;
#elif defined(SH_VIDEO_MTL)
    sd.vertex_func.source = SH_VIDEO_VS_MTL;
    sd.fragment_func.source = SH_VIDEO_FS_MTL;
#elif defined(SH_VIDEO_DXZC)
    sd.vertex_func.source = SH_VIDEO_VS;
    sd.fragment_func.source = SH_VIDEO_FS_RGB;
#else
    sd.vertex_func.source = SH_VIDEO_VS;
    sd.fragment_func.source = SH_VIDEO_FS;
#endif
    sd.label = "egui-cr-video-shader";
    g_video_shd = sg_make_shader(&sd);
    if (g_video_shd.id == 0) {
        g_video_state = -1;
        SH_LAZY_UNLOCK();
        return;
    }
    sg_pipeline_desc pd;
    memset(&pd, 0, sizeof pd);
    pd.shader = g_video_shd;
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2; // pos
    pd.layout.attrs[1].format = SG_VERTEXFORMAT_FLOAT2; // uv0
    pd.colors[0].write_mask = SG_COLORMASK_RGBA;
    pd.colors[0].blend.enabled = true; // over the UI background
    pd.colors[0].blend.src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA;
    pd.colors[0].blend.dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.colors[0].blend.src_factor_alpha = SG_BLENDFACTOR_SRC_ALPHA;
    pd.colors[0].blend.dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.label = "egui-cr-video-pip";
    g_video_pip = sg_make_pipeline(&pd);
    g_video_state = g_video_pip.id ? 1 : -1;
    SH_LAZY_UNLOCK();
}

// ---- texture blur pipeline (ImageCmd blur, CSS filter: blur) ---------
//
// Dual Kawase blur (Kawase, GDC'03 — the "dual filter"): the source
// texture blurs through a down/up RESOLUTION pyramid, 8 taps per
// level, cost O(1) per pixel whatever the radius. It replaces the
// old single-pass 9×9 grid, whose radius/4 tap spacing aliased
// poster detail into mottle (comb replicas) and whose radius was
// counted in TEXELS though handed in framebuffer px — the chain here
// is anchored in FRAMEBUFFER px throughout: σ = radius (CSS filter:
// blur(R) — R IS the standard deviation; the σ = R/2 halving belongs
// to box-shadow; radius = blur·ppp), n = ceil(log2 σ) levels (each
// level doubles the effective blur), the fractional remainder rides a
// kernel offset scale f = σ/2ⁿ. The texture's own resolution plays
// no role — the uv window bakes the object-fit crop into RT_0.
//
// Chain: RT_i at quad/2^(i+1). Down passes source→RT_0→…→RT_{n-1}
// (the 5-tap kernel), up passes back with the 8-tap tent, then the
// composite quad draws RT_0 over the framebuffer (alpha blend + the
// rounded-clip stencil twin, a 1-LSB interleaved-gradient dither
// against 8-bit gradient banding). The chains run in a PRE-PASS phase
// (sh_blur_chains_run, before the frame's swapchain pass opens — the
// replay only RECORDS sgl commands, so nothing has drawn yet); the
// composite rides the frame's pass with the layer walk. The swapchain
// pass is never suspended: on Metal a resume cannot restore it
// (nextDrawable() hands out a NEW drawable per fetch and the MSAA
// store action discards the resolve source — see sh_blur_chain).
// NOT backdrop-filter: the framebuffer
// is never read back; callers blur the source they own (the
// spaces_arena hover poster). kind-4 sgl-layer segment (the video
// draw's pattern). Vulkan: no blur pipeline (no runtime shader
// compile) — the op records and the draw no-ops.
//
// FS uniforms (std140, 32 B): vec4 u_uv (uv window: xy=min, zw=max),
// vec4 u_taps (xy: kernel offsets in sampled-texture uv, z: mode —
// 0 plain sample, 1 downsample, 2 upsample —, w: dither flag).
#if !defined(SOKOL_VULKAN)
#define SH_BLUR_MAX_LEVELS 6
#define SH_BLUR_MAX_CHAINS 8
static sg_pipeline g_kawase_pip, g_kawase_final_pip, g_kawase_final_pip_st;
static sg_shader g_blur_shd;
static int g_blur_state; // 0 not tried, 1 ready, -1 failed
static sg_buffer g_blur_vbuf;
// CLAMP_TO_EDGE twin of g_linear_sampler: the blur kernels sample
// past the quad's/RT's edges, and sokol's default wrap is REPEAT —
// taps at the borders pulled pixels from the OPPOSITE side (the
// light/dark spots near the frames). Clamp smears the edge texels
// outward instead, the standard blurred-photo edge look.
static sg_sampler g_blur_sampler;
static void sh_blur_sampler_ensure(void) {
    if (g_blur_sampler.id) return;
    SH_LAZY_LOCK();
    if (!g_blur_sampler.id && sh_gl_ok()) {
        g_blur_sampler = sg_make_sampler(&(sg_sampler_desc){
            .min_filter = SG_FILTER_LINEAR, .mag_filter = SG_FILTER_LINEAR,
            .wrap_u = SG_WRAP_CLAMP_TO_EDGE,
            .wrap_v = SG_WRAP_CLAMP_TO_EDGE});
    }
    SH_LAZY_UNLOCK();
}

#if defined(SOKOL_METAL)
static const char SH_BLUR_VS_MTL[] =
    "#include <metal_stdlib>\n"
    "#include <simd/simd.h>\n"
    "using namespace metal;\n"
    "struct blur_vs_t { float4x4 mvp; };\n"
    "struct vs_in { float2 pos [[attribute(0)]];\n"
    "              float2 uv [[attribute(1)]]; };\n"
    "struct vs_out { float4 pos [[position]]; float2 uv; };\n"
    "vertex vs_out _main(vs_in in [[stage_in]],\n"
    "                    constant blur_vs_t& vu [[buffer(0)]]) {\n"
    "    vs_out o;\n"
    "    o.uv = in.uv;\n"
    "    o.pos = vu.mvp * float4(in.pos, 0.0, 1.0);\n"
    "    return o;\n"
    "}\n";
static const char SH_BLUR_FS_MTL[] =
    "#include <metal_stdlib>\n"
    "#include <simd/simd.h>\n"
    "using namespace metal;\n"
    "struct blur_fs_t { float4 uv; float4 taps; };\n"
    "struct fs_in { float4 pos [[position]]; float2 uv; };\n"
    "fragment float4 _main(fs_in in [[stage_in]],\n"
    "    texture2d<float> tex [[texture(0)]], sampler smp [[sampler(0)]],\n"
    "    constant blur_fs_t& fu [[buffer(1)]]) {\n"
    "    float2 base = fu.uv.xy + in.uv * (fu.uv.zw - fu.uv.xy);\n"
    "    float2 h = fu.taps.xy;\n"
    "    int mode = (int)(fu.taps.z + 0.5);\n"
    "    float4 c = float4(0.0);\n"
    "    if (mode == 1) {\n"
    "        c = tex.sample(smp, base) * 4.0;\n"
    "        c += tex.sample(smp, base + h);\n"
    "        c += tex.sample(smp, base - h);\n"
    "        c += tex.sample(smp, base + float2(h.x, -h.y));\n"
    "        c += tex.sample(smp, base - float2(h.x, -h.y));\n"
    "        c /= 8.0;\n"
    "    } else if (mode == 2) {\n"
    "        c =  tex.sample(smp, base + float2(-2.0 * h.x, 0.0));\n"
    "        c += tex.sample(smp, base + float2(-h.x,  h.y));\n"
    "        c += tex.sample(smp, base + float2( 0.0,  2.0 * h.y));\n"
    "        c += tex.sample(smp, base + float2( h.x,  h.y));\n"
    "        c += tex.sample(smp, base + float2( 2.0 * h.x, 0.0));\n"
    "        c += tex.sample(smp, base + float2( h.x, -h.y));\n"
    "        c += tex.sample(smp, base + float2( 0.0, -2.0 * h.y));\n"
    "        c += tex.sample(smp, base + float2(-h.x, -h.y));\n"
    "        c /= 8.0;\n"
    "    } else {\n"
    "        c = tex.sample(smp, base);\n"
    "    }\n"
    "    if (fu.taps.w > 0.5) {\n"
    "        float n = fract(52.9829189 * fract(dot(in.pos.xy,\n"
    "                           float2(0.06711056, 0.00583715))));\n"
    "        c.rgb += float3((n - 0.5) / 255.0);\n"
    "    }\n"
    "    return c;\n"
    "}\n";
#else
static const char SH_BLUR_VS[] =
#if defined(SOKOL_GLCORE)
    "#version 410\n"
#else
    "#version 300 es\n"
    "precision highp float;\n"
#endif
    "uniform mat4 mvp;\n"
    "layout(location = 0) in vec2 pos;\n"
    "layout(location = 1) in vec2 uv0;\n"
    "out vec2 v_uv;\n"
    "void main() { v_uv = uv0; gl_Position = mvp * vec4(pos, 0.0, 1.0); }\n";
static const char SH_BLUR_FS[] =
#if defined(SOKOL_GLCORE)
    "#version 410\n"
#else
    "#version 300 es\n"
    "precision highp float;\n"
#endif
    // plain uniforms (sokol's GL backend binds per-member by name —
    // the same convention SH_VIDEO_VS/FS use)
    "uniform vec4 u_uv;\n"   // window: xy=min, zw=max
    "uniform vec4 u_taps;\n" // xy: kernel offsets (uv), z: mode, w: dither
    "uniform sampler2D tex_smp;\n"
    "in vec2 v_uv;\n"
    "layout(location = 0) out vec4 frag_color;\n"
    "void main() {\n"
    "    vec2 base = u_uv.xy + v_uv * (u_uv.zw - u_uv.xy);\n"
    "    vec2 h = u_taps.xy;\n"
    "    int mode = int(u_taps.z + 0.5);\n"
    "    vec4 c = vec4(0.0);\n"
    "    if (mode == 1) {\n"
    "        c = texture(tex_smp, base) * 4.0;\n"
    "        c += texture(tex_smp, base + h);\n"
    "        c += texture(tex_smp, base - h);\n"
    "        c += texture(tex_smp, base + vec2(h.x, -h.y));\n"
    "        c += texture(tex_smp, base - vec2(h.x, -h.y));\n"
    "        c /= 8.0;\n"
    "    } else if (mode == 2) {\n"
    "        c =  texture(tex_smp, base + vec2(-2.0 * h.x, 0.0));\n"
    "        c += texture(tex_smp, base + vec2(-h.x,  h.y));\n"
    "        c += texture(tex_smp, base + vec2( 0.0,  2.0 * h.y));\n"
    "        c += texture(tex_smp, base + vec2( h.x,  h.y));\n"
    "        c += texture(tex_smp, base + vec2( 2.0 * h.x, 0.0));\n"
    "        c += texture(tex_smp, base + vec2( h.x, -h.y));\n"
    "        c += texture(tex_smp, base + vec2( 0.0, -2.0 * h.y));\n"
    "        c += texture(tex_smp, base + vec2(-h.x, -h.y));\n"
    "        c /= 8.0;\n"
    "    } else {\n"
    "        c = texture(tex_smp, base);\n"
    "    }\n"
    "    if (u_taps.w > 0.5) {\n"
    "        float n = fract(52.9829189 * fract(dot(gl_FragCoord.xy,\n"
    "                           vec2(0.06711056, 0.00583715))));\n"
    "        c.rgb += vec3((n - 0.5) / 255.0);\n"
    "    }\n"
    "    frag_color = c;\n"
    "}\n";
#endif // SOKOL_METAL

static void sh_blur_pipeline_ensure(void) {
    if (g_blur_state) return;
    SH_LAZY_LOCK();
    if (g_blur_state) { SH_LAZY_UNLOCK(); return; }
    if (!sh_gl_ok()) { SH_LAZY_UNLOCK(); return; }
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].glsl_uniforms[0].glsl_name = "mvp";
    sd.uniform_blocks[0].glsl_uniforms[0].type = SG_UNIFORMTYPE_MAT4;
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.uniform_blocks[1].size = 32; // two vec4, std140-padded
    sd.uniform_blocks[1].glsl_uniforms[0].glsl_name = "u_uv";
    sd.uniform_blocks[1].glsl_uniforms[0].type = SG_UNIFORMTYPE_FLOAT4;
    sd.uniform_blocks[1].glsl_uniforms[1].glsl_name = "u_taps";
    sd.uniform_blocks[1].glsl_uniforms[1].type = SG_UNIFORMTYPE_FLOAT4;
    sd.views[0].texture.stage = SG_SHADERSTAGE_FRAGMENT;
    sd.views[0].texture.image_type = SG_IMAGETYPE_2D;
    sd.views[0].texture.sample_type = SG_IMAGESAMPLETYPE_FLOAT;
    sd.samplers[0].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.samplers[0].sampler_type = SG_SAMPLERTYPE_FILTERING;
    sd.texture_sampler_pairs[0].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.texture_sampler_pairs[0].view_slot = 0;
    sd.texture_sampler_pairs[0].sampler_slot = 0;
    sd.texture_sampler_pairs[0].glsl_name = "tex_smp";
#if defined(SOKOL_METAL)
    sd.uniform_blocks[0].msl_buffer_n = 0;
    sd.uniform_blocks[1].msl_buffer_n = 1;
    sd.views[0].texture.msl_texture_n = 0;
    sd.samplers[0].msl_sampler_n = 0;
    sd.vertex_func.source = SH_BLUR_VS_MTL;
    sd.fragment_func.source = SH_BLUR_FS_MTL;
#else
    sd.vertex_func.source = SH_BLUR_VS;
    sd.fragment_func.source = SH_BLUR_FS;
#endif
    sd.label = "egui-cr-blur-shader";
    g_blur_shd = sg_make_shader(&sd);
    if (g_blur_shd.id == 0) {
        g_blur_state = -1;
        SH_LAZY_UNLOCK();
        return;
    }
    sg_environment env = sglue_environment();
    sg_pipeline_desc pd;
    memset(&pd, 0, sizeof pd);
    pd.shader = g_blur_shd;
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2; // pos
    pd.layout.attrs[1].format = SG_VERTEXFORMAT_FLOAT2; // uv0
    pd.colors[0].write_mask = SG_COLORMASK_RGBA;
    // the offscreen kernel passes: RGBA8, 1×, no blend, NO depth —
    // every field EXPLICIT: sokol's pipeline-desc defaults fill unset
    // sample_count/depth.pixel_format from the ENVIRONMENT (the 4×
    // MSAA swapchain and ITS depth format), and sg_apply_pipeline
    // then aborts against the 1× no-depth blur RTs (VALIDATE_APIP_...)
    pd.colors[0].pixel_format = SG_PIXELFORMAT_RGBA8;
    pd.sample_count = 1;
    pd.depth.pixel_format = SG_PIXELFORMAT_NONE;
    pd.label = "egui-cr-kawase-pip";
    g_kawase_pip = sg_make_pipeline(&pd);
    // the composite quad: the swapchain's format/samples, alpha blend
    // over the sharp picture below
    pd.colors[0].pixel_format = env.defaults.color_format;
    pd.sample_count = env.defaults.sample_count;
    pd.depth.pixel_format = env.defaults.depth_format;
    pd.colors[0].blend.enabled = true;
    pd.colors[0].blend.src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA;
    pd.colors[0].blend.dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.colors[0].blend.src_factor_alpha = SG_BLENDFACTOR_SRC_ALPHA;
    pd.colors[0].blend.dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.label = "egui-cr-blur-pip";
    g_kawase_final_pip = sg_make_pipeline(&pd);
    // stencil twin: the rounded-clip bracket (a card's r10) must cut
    // the blur quad's corners too — same state the alpha twins carry
    pd.stencil = sh_clip_stencil();
    pd.label = "egui-cr-blur-pip-st";
    g_kawase_final_pip_st = sg_make_pipeline(&pd);
    g_blur_state = (g_kawase_pip.id && g_kawase_final_pip.id &&
                    g_kawase_final_pip_st.id) ? 1 : -1;
    SH_LAZY_UNLOCK();
}

// The unit quad (pos 0..1, uv mirrored) every kawase pass and the
// composite draw — immutable, bound at offset 0 in every pass.
static void sh_blur_vbuf_ensure(void) {
    if (g_blur_vbuf.id) return;
    static const struct { float pos[2], uv[2]; } verts[6] = {
        {{0.0f, 0.0f}, {0.0f, 0.0f}},
        {{1.0f, 0.0f}, {1.0f, 0.0f}},
        {{0.0f, 1.0f}, {0.0f, 1.0f}},
        {{0.0f, 1.0f}, {0.0f, 1.0f}},
        {{1.0f, 1.0f}, {1.0f, 1.0f}},
        {{1.0f, 0.0f}, {1.0f, 0.0f}},
    };
    g_blur_vbuf = sg_make_buffer(&(sg_buffer_desc){
        .size = sizeof verts,
        .usage = {.vertex_buffer = true, .immutable = true},
        .data = {.ptr = verts, .size = sizeof verts},
        .label = "egui-cr-blur-quad"});
}

#endif // !SOKOL_VULKAN

// ---- fast video textures ---------------------------------------------------
//
// Vulkan (Linux): zero-copy — the A thread decodes (VAAPI) and maps the
// surface to a dmabuf descriptor (see examples/video/player.cr); the
// descriptor rides the packet as an SH_TEX_VIDEOFRAME op; the RENDER
// thread imports it here: one VkDeviceMemory per dmabuf, two VkImages
// bound at the plane offsets, each wrapped into an sg image via the
// vendored-sokol `.vk_image` injection. The draw (SH_OP_VIDEO → an
// sgl-layer segment, kind 3) samples both planes through the video
// pipeline with the frame's colorimetry uniforms.
//
// macOS (GL): VideoToolbox copy-back — the A thread decodes through
// ffmpeg's videotoolbox hwcontext and transfers the frame back to CPU
// NV12/P010 (mpv's --hwdec=videotoolbox-copy); the planes ride
// egui_cr_video_frame_nv12 into a pending slot and flush here as two GL
// stream images (Y: R8/R16, UV: RG8/RG16). The same video pipeline does
// YUV→RGB on the GPU — no sws_scale RGBA conversion, no per-pixel CPU
// work. macOS renders DIRECT (no packet mailbox), so the flush runs in
// begin_pass (outside the sg pass, one sg_update_image per plane per
// frame) and egui_cr_pkt_video stashes the quad directly — the paint
// call IS the render thread there.
//
// Other GL builds: no path — egui_cr_video_supported() answers 0 and
// the player keeps the copy-back pipeline.
// (The SH_VIDEO_ZC / SH_VIDEO_NV12 / SH_VIDEO backend macros live at
// the top of the file — first use is in egui_cr_begin_pass, far above.)

#define SH_VIDEO_MAX 8

#if defined(SH_VIDEO_UPLOAD)
// Pending-frame header; the packed planes (Y then UV) follow in the
// same malloc. Newest wins — the flush picks up whatever the A side
// pushed last (the mailbox coalescing of the detached path).
typedef struct {
    int w, h, tenbit;
    float cmat[12];
    float range[4];
} sh_video_nv12_t;
#endif

#if defined(SH_VIDEO_ZC)
// imported plane-set cache: the VA decode pool cycles a fixed set of
// surfaces (pool_size 20 + extra_hw_frames 8 on the player side), so
// the SAME dma-buf object (same inode — export dups get a fresh fd
// number each time) keeps coming back. Import once per buffer, reuse
// forever — no per-frame device memory churn.
// 32 slots: the cache must cover the WHOLE surface working set. A
// 3-slot round-robin against a 28-surface pool never sees an inode
// twice — every frame paid vkAllocateMemory + 2 VkImages + the
// eviction frees (the per-frame GPU churn behind the "plays fine, then
// lags" mode). Pinning is safe with the fixed pool: the decoder
// recycles a surface by rewriting the SAME GEM object in place, which
// is exactly what the cached VkImage then samples.
#define SH_VIDEO_CACHE 32
typedef struct {
    uint64_t ino;             // dmabuf identity (fstat), 0 = empty slot
    VkImage y, uv;            // ours (created via sh_video_plane)
    VkDeviceMemory mem;
    sg_image y_sg, uv_sg;     // sg wrappers (injected)
} sh_video_import_t;
#endif

#if defined(SH_VIDEO_MTL)
// import-once-per-surface cache (the VideoToolbox twin of the dmabuf
// inode cache): the decoder cycles a small pool of CVPixelBuffers, so
// the SAME buffer pointer keeps coming back. First sight wraps its two
// IOSurface planes through CVMetalTextureCache into MTLTextures
// (NO copy — the texture points at the decoder's IOSurface memory);
// later frames reuse the wrap. The CVMetalTextureRef pins both the
// MTLTexture and the IOSurface; the CFRetain on the buffer keeps the
// decoder from recycling the surface under the sampler (the Linux
// tearing lesson). 32 slots cover the whole surface working set.
#define SH_VIDEO_CACHE 32
typedef struct {
    const void* cvb;              // CVPixelBufferRef identity, 0 = empty
    CVMetalTextureRef y_cv, uv_cv;
    sg_image y_sg, uv_sg;         // sg wrappers (mtl_textures injected)
} sh_video_import_t;
#endif

#if defined(SH_VIDEO_DXZC)
// Windows zero-copy plumbing (the VideoToolbox/Metal and the Linux
// Vulkan dmabuf twins, D3D11 edition):
// - ONE ID3D11Device, created on the render thread next to the GL
//   context; WGL_NV_DX_interop2 (sh_dxi_ensure) opens the interop
//   against it. ffmpeg's D3D11VA (video_pool.c) decodes on the SAME
//   device (ID3D11Multithread-protected, lock/unlock callbacks below)
//   — no cross-device sharing, no keyed mutexes.
// - The A side runs an ID3D11VideoProcessor NV12/P010→RGBA pass per
//   frame (colorimetry + downscale ≤2560 in hardware), fences it with
//   an EVENT query (the vaSyncSurface twin), and ships the OUTPUT
//   texture's pointer over the opstream.
// - The R side registers each ring texture ONCE (wglDXRegisterObjectNV
//   → GL texture name → injected sg_image) and draws it through an RGB
//   video quad. wglDXLockObjectsNV/UnlockObjectsNV bracket every
//   sampling draw.
// Fallback: any failure sets g_video_fail and the player relatches to
// the sws copy-back pipeline (see player.cr #zc_disable).
#include <initguid.h> // IID_* definitions land in this TU (no uuid.lib)
#include <d3d11.h>
#include <d3d11_1.h>

// WGL_NV_DX_interop2 — no standard header; loaded via wglGetProcAddress.
typedef HANDLE (WINAPI *sh_dxi_open_t)(void* dx_device);
typedef BOOL (WINAPI *sh_dxi_close_t)(HANDLE h);
typedef HANDLE (WINAPI *sh_dxi_register_t)(HANDLE h, void* dx_resource,
                                           unsigned name, unsigned type,
                                           unsigned access);
typedef BOOL (WINAPI *sh_dxi_unregister_t)(HANDLE h, HANDLE object);
// wglDXLockObjectsNV/UnlockObjectsNV lock a registered object (array form)
typedef BOOL (WINAPI *sh_dxi_lock_t)(HANDLE h, int count, void** objects);
static sh_dxi_open_t sh_wgl_dx_open;
static sh_dxi_close_t sh_wgl_dx_close;
static sh_dxi_register_t sh_wgl_dx_register;
static sh_dxi_unregister_t sh_wgl_dx_unregister;
static sh_dxi_lock_t sh_wgl_dx_lock, sh_wgl_dx_unlock;
#define SH_DX_GL_TEXTURE_2D 0x0DE1
#define SH_DX_ACCESS_READ_ONLY 0x0000 // WGL_ACCESS_READ_ONLY_NV

// The shared device + interop handle (R thread owns the lifetime).
static ID3D11Device* g_dx_dev;
static ID3D11DeviceContext* g_dx_ctx;
static ID3D11VideoDevice* g_dx_vdev;
static ID3D11VideoContext* g_dx_vctx;
static HANDLE g_dx_hdx;
// Serializes ffmpeg's decoder/transfer calls (its lock/unlock callbacks)
// against the A-side VideoProcessor work — D3D11's SetMultithreadProtected
// handles the raw API concurrency, this CS the ffmpeg-internal ordering.
static CRITICAL_SECTION g_dx_mx;
// Probe state: 0 = pending (R thread has not run yet), 1 = ok, -1 = dead.
// The A side waits (bounded) on 0 before asking for the device.
static SH_ATOMIC_INT g_dx_probe;
// The probe runs LAZILY: the A side raises this when it actually wants
// the device (dx_device_create for a video open), and the R thread
// services it on the next frame. A D3D11 device created unconditionally
// in every window (hello, notepad…) proved fatal — the mere existence of
// the interop handle kills non-video apps on this driver.
static SH_ATOMIC_INT g_dx_probe_req;

// Registered VP-output ring entry: the D3D texture is the A-side slot's
// identity (the ring cycles the same ~6 pointers), obj is the interop
// handle the GL name rides on. Registration is cached per pointer.
#define SH_DX_CACHE 8
typedef struct {
    void* tex;      // ID3D11Texture2D*, 0 = empty slot
    HANDLE obj;     // interop object handle (unregister key)
    unsigned name;  // GL texture name (our alloc, deleted at destroy)
    sg_image sg;    // injected wrapper — sokol keeps the name, not owns it
} sh_dx_wrap_t;
#endif // SH_VIDEO_DXZC

#ifdef SH_VIDEO
typedef struct {
    uint32_t id;
    int w, h;
    #if defined(SH_VIDEO_ZC)
    sh_video_import_t cur;    // what the draw samples right now
    sh_video_import_t cache[SH_VIDEO_CACHE];
    int cache_next;           // round-robin eviction
    #elif defined(SH_VIDEO_MTL)
    CVMetalTextureCacheRef cv_cache; // one per device, lazy
    sh_video_import_t cur;    // what the draw samples right now
    sh_video_import_t cache[SH_VIDEO_CACHE];
    int cache_next;           // round-robin eviction
    const void* pend_cvb;     // newest pending CVPixelBuffer (CFRetain'd)
    float pend_cmat[12];      // its colorimetry (applied on wrap)
    float pend_range[4];
    // NV12-upload fallback (see #vt_frame): same fields as the GL path
    sg_image y, uv;           // CPU-uploaded planes (R8/RG8, R16/RG16)
    int tenbit;
    sh_video_nv12_t* pend;    // newest not-yet-uploaded frame
    #elif defined(SH_VIDEO_DXZC)
    sh_dx_wrap_t cache[SH_DX_CACHE]; // registered VP ring textures
    sh_dx_wrap_t cur;         // what the draw samples right now
    #else
    sg_image y, uv;           // CPU-uploaded planes (R8/RG8, R16/RG16)
    int tenbit;
    sh_video_nv12_t* pend;    // newest not-yet-uploaded frame
    #endif
    float cmat[12];           // std140 mat3 layout (3 padded columns)
    float range[4];
} sh_video_t;
static sh_video_t g_video_tab[SH_VIDEO_MAX];
static SH_ATOMIC_INT g_video_fail; // 1 after any import failure → fallback

static sh_video_t* sh_video_find(uint32_t id) {
    for (int i = 0; i < SH_VIDEO_MAX; i++)
        if (g_video_tab[i].id == id) return &g_video_tab[i];
    return NULL;
}

// shared vertex ring for the video quads (see sh_video_vbuf_ensure)
static sg_buffer g_video_vbuf;
static void sh_video_vbuf_ensure(void);
#endif // SH_VIDEO

#if defined(SH_VIDEO_DXZC)
// Render-thread probe: WGL_NV_DX_interop2 + the shared D3D11 device.
// Runs once from sh_init_cb with the GL context current; the A side
// waits on the probe state (bounded — a dead render thread must not
// hang an open() forever). On failure everything partial is released
// and the state lands at -1: the player keeps the sws copy-back path.
static void sh_dxi_fail(const char* what) {
    if (getenv("EGUI_VIDEO_DEBUG"))
        fprintf(stderr, "[dxzc] probe failed at %s (err %lu)\n", what,
                GetLastError());
    if (g_dx_hdx) { sh_wgl_dx_close(g_dx_hdx); g_dx_hdx = NULL; }
    if (g_dx_vctx) { g_dx_vctx->lpVtbl->Release(g_dx_vctx); g_dx_vctx = NULL; }
    if (g_dx_vdev) { g_dx_vdev->lpVtbl->Release(g_dx_vdev); g_dx_vdev = NULL; }
    if (g_dx_ctx) { g_dx_ctx->lpVtbl->Release(g_dx_ctx); g_dx_ctx = NULL; }
    if (g_dx_dev) { g_dx_dev->lpVtbl->Release(g_dx_dev); g_dx_dev = NULL; }
    g_dx_probe = -1; // volatile write — visible to the A side's wait
}

static void sh_dxi_ensure(void) {
    if ((int)g_dx_probe != 0) return; // done (ok or dead)
    typedef const char* (WINAPI *sh_wgl_extstr_t)(HDC);
    typedef HRESULT (WINAPI *sh_d3d11_create_t)(IDXGIAdapter*, D3D_DRIVER_TYPE,
        HMODULE, UINT, const D3D_FEATURE_LEVEL*, UINT, UINT,
        ID3D11Device**, D3D_FEATURE_LEVEL*, ID3D11DeviceContext**);
    // ARB takes an HDC; some drivers only ship the EXT form (no arg).
    sh_wgl_extstr_t extarb = (sh_wgl_extstr_t)(void*)
        wglGetProcAddress("wglGetExtensionsStringARB");
    const char* (WINAPI *extext)(void) = (const char* (WINAPI*)(void))
        wglGetProcAddress("wglGetExtensionsStringEXT");
    const char* exts = extarb ? extarb(wglGetCurrentDC())
                              : (extext ? extext() : NULL);
    if (getenv("EGUI_VIDEO_DEBUG") && exts)
        fprintf(stderr, "[dxzc] WGL exts: %s\n", exts);
    if (!exts || !strstr(exts, "WGL_NV_DX_interop2")) {
        if (getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[dxzc] no WGL_NV_DX_interop2 in the "
                    "extension string\n");
        sh_dxi_fail("WGL_NV_DX_interop2");
        return;
    }
    // NOTE: no glGetString here — calling it in this spot crashes on this
    // machine (driver-dependent no-current-context behavior); the dx:*
    // results below are the signal we actually need.
    sh_wgl_dx_open = (sh_dxi_open_t)(void*)wglGetProcAddress("wglDXOpenDeviceNV");
    sh_wgl_dx_close = (sh_dxi_close_t)(void*)wglGetProcAddress("wglDXCloseDeviceNV");
    sh_wgl_dx_register = (sh_dxi_register_t)(void*)
        wglGetProcAddress("wglDXRegisterObjectNV");
    sh_wgl_dx_unregister = (sh_dxi_unregister_t)(void*)
        wglGetProcAddress("wglDXUnregisterObjectNV");
    sh_wgl_dx_lock = (sh_dxi_lock_t)(void*)wglGetProcAddress("wglDXLockObjectsNV");
    sh_wgl_dx_unlock = (sh_dxi_lock_t)(void*)wglGetProcAddress("wglDXUnlockObjectsNV");
    if (getenv("EGUI_VIDEO_DEBUG")) {
        fprintf(stderr,
            "[dxzc] dx: open=%d close=%d reg=%d unreg=%d lock=%d unlock=%d\n",
            !!sh_wgl_dx_open, !!sh_wgl_dx_close, !!sh_wgl_dx_register,
            !!sh_wgl_dx_unregister, !!sh_wgl_dx_lock, !!sh_wgl_dx_unlock);
        fflush(stderr);
    }
    if (!sh_wgl_dx_open || !sh_wgl_dx_close || !sh_wgl_dx_register ||
        !sh_wgl_dx_unregister || !sh_wgl_dx_lock || !sh_wgl_dx_unlock) {
        sh_dxi_fail("wglDX* entry points");
        return;
    }
    HMODULE d3d = LoadLibraryW(L"d3d11.dll");
    if (!d3d) { sh_dxi_fail("d3d11.dll"); return; }
    sh_d3d11_create_t create = (sh_d3d11_create_t)(void*)
        GetProcAddress(d3d, "D3D11CreateDevice");
    if (!create) { sh_dxi_fail("D3D11CreateDevice"); return; }
    // VIDEO_SUPPORT: VP + decode; BGRA_SUPPORT: the RGBA8 output ring;
    // the default feature levels include 11_0 — enough for VP + D3D11VA.
    HRESULT hr = create(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL,
        D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        NULL, 0, D3D11_SDK_VERSION, &g_dx_dev, NULL, &g_dx_ctx);
    if (FAILED(hr)) { sh_dxi_fail("D3D11CreateDevice call"); return; }
    hr = g_dx_dev->lpVtbl->QueryInterface(g_dx_dev,
        &IID_ID3D11VideoDevice, (void**)&g_dx_vdev);
    if (FAILED(hr)) { sh_dxi_fail("QueryInterface VideoDevice"); return; }
    hr = g_dx_ctx->lpVtbl->QueryInterface(g_dx_ctx,
        &IID_ID3D11VideoContext, (void**)&g_dx_vctx);
    if (FAILED(hr)) { sh_dxi_fail("QueryInterface VideoContext"); return; }
    // The device works from TWO threads (A: ffmpeg decode + VP; R: the
    // interop driver layer) — this is what makes that legal. NOTE: the
    // d3d11.h that lands in this TU has no ID3D11Multithread; the D3D10
    // alias interface (same vtable shape, its own IID) is what ffmpeg's
    // d3d11va context setup uses too.
    ID3D10Multithread* mt = NULL;
    hr = g_dx_ctx->lpVtbl->QueryInterface(g_dx_ctx,
        &IID_ID3D10Multithread, (void**)&mt);
    // SetMultithreadProtected returns FALSE while the device lock is
    // momentarily held (seen on this Intel box with no other user at
    // all); ffmpeg's d3d11va ignores the return value too. Retry
    // briefly, and a persistent FALSE is non-fatal — the A/R mutual
    // exclusion is otherwise covered (g_dx_mx + the interop object
    // lock around the sampling draw).
    int mt_ok = 0, mt_get = 0;
    if (SUCCEEDED(hr) && mt) {
        for (int i = 0; i < 50 && !mt_ok; i++) {
            mt_ok = mt->lpVtbl->SetMultithreadProtected(mt, TRUE);
            if (!mt_ok) Sleep(2);
        }
        mt_get = mt->lpVtbl->GetMultithreadProtected(mt); // did it stick?
        if (getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[dxzc] MT: set=%d get=%d\n", mt_ok, mt_get);
    }
    if (mt) mt->lpVtbl->Release(mt);
    if (FAILED(hr) || !mt) { sh_dxi_fail("MT QueryInterface"); return; }
    // a spurious set=FALSE with get=TRUE is seen on this Intel driver —
    // Get decides; when the flag did NOT stick, every device user is
    // still serialized below (g_dx_mx) so we keep going either way
    (void)mt_ok;
    g_dx_hdx = sh_wgl_dx_open(g_dx_dev);
    if (!g_dx_hdx) { sh_dxi_fail("wglDXOpenDeviceNV"); return; }
    InitializeCriticalSection(&g_dx_mx);
    g_dx_probe = 1;
    if (getenv("EGUI_VIDEO_DEBUG"))
        fprintf(stderr, "[dxzc] interop ready (shared D3D11 device)\n");
}

// A-side bounded wait for the render-thread probe. Returns 1 = ok.
static int sh_dxi_wait_probe(void) {
    for (int i = 0; i < 1000; i++) { // ~2 s cap
        int st = (int)g_dx_probe;
        if (st != 0) return st == 1;
        Sleep(2);
    }
    return 0;
}

// Device accessors for src/c_extensions/video_pool.c (the ffmpeg D3D11VA side).
// Each one first raises the lazy-probe request (the R thread services it
// on its next frame), then waits (bounded ~2 s): an open() racing the
// render thread's probe must see the real answer, not a not-yet-created
// device (which would lock the session into software decode).
void* egui_cr_dx_device(void) {
    g_dx_probe_req = 1;
    return sh_dxi_wait_probe() ? g_dx_dev : NULL;
}
void* egui_cr_dx_context(void) {
    g_dx_probe_req = 1;
    return sh_dxi_wait_probe() ? g_dx_ctx : NULL;
}
void* egui_cr_dx_video_device(void) {
    g_dx_probe_req = 1;
    return sh_dxi_wait_probe() ? g_dx_vdev : NULL;
}
void* egui_cr_dx_video_context(void) {
    g_dx_probe_req = 1;
    return sh_dxi_wait_probe() ? g_dx_vctx : NULL;
}
void egui_cr_dx_lock(void* ctx) {
    (void)ctx; // ffmpeg's AVD3D11VADeviceContext.lock signature
    EnterCriticalSection(&g_dx_mx);
}
void egui_cr_dx_unlock(void* ctx) {
    (void)ctx;
    LeaveCriticalSection(&g_dx_mx);
}

// Register one VP-output ring texture for GL sampling (R thread, texop
// run): GL name + injected sg image, cached by the texture pointer (the
// ring cycles the same ~6 slots — six registrations per session).
static sh_dx_wrap_t* sh_dx_wrap(sh_video_t* v, void* tex, int w, int h) {
    for (int i = 0; i < SH_DX_CACHE; i++)
        if (v->cache[i].tex == tex) return &v->cache[i];
    unsigned name = 0;
    glGenTextures(1, &name);
    if (!name) return NULL;
    HANDLE obj = sh_wgl_dx_register(g_dx_hdx, tex, name,
        SH_DX_GL_TEXTURE_2D, SH_DX_ACCESS_READ_ONLY);
    if (!obj) {
        if (getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[dxzc] wglDXRegisterObjectNV failed\n");
        glDeleteTextures(1, &name);
        return NULL;
    }
    // injected-image wrapper: sokol binds the name, ownership (the
    // interop handle + the delete) stays ours — see entry destroy
    sg_image_desc d;
    memset(&d, 0, sizeof d);
    d.width = w;
    d.height = h;
    d.pixel_format = SG_PIXELFORMAT_RGBA8;
    d.gl_textures[0] = name;
    d.label = "egui-cr-video-dx";
    sg_image img = sg_make_image(&d);
    if (!img.id) {
        if (getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[dxzc] sg inject failed %dx%d\n", w, h);
        sh_wgl_dx_unregister(g_dx_hdx, obj);
        glDeleteTextures(1, &name);
        return NULL;
    }
    // slot: first free, else round-robin — never the sampled one
    sh_dx_wrap_t* slot = NULL;
    for (int i = 0; i < SH_DX_CACHE; i++) {
        if (!v->cache[i].tex) { slot = &v->cache[i]; break; }
    }
    while (!slot) {
        sh_dx_wrap_t* cand = &v->cache[g_sdf_ring_next % SH_DX_CACHE];
        g_sdf_ring_next++;
        if (!cand->tex) { slot = cand; break; }
        if (cand->tex == v->cur.tex) continue; // live on screen
        if (cand->sg.id) sg_destroy_image(cand->sg);
        sh_wgl_dx_unregister(g_dx_hdx, cand->obj);
        glDeleteTextures(1, &cand->name);
        memset(cand, 0, sizeof *cand);
        slot = cand;
        break;
    }
    slot->tex = tex;
    slot->obj = obj;
    slot->name = name;
    slot->sg = img;
    return slot;
}

// Teardown (R thread, SH_TEX_DESTROY op): unregister + delete the GL
// names. Registration holds the D3D resource alive while GL reads it —
// an A-side close (VP ring Release) that races this cannot fault.
static void sh_video_entry_destroy(sh_video_t* v) {
    for (int i = 0; i < SH_DX_CACHE; i++) {
        sh_dx_wrap_t* c = &v->cache[i];
        if (!c->tex) continue;
        if (c->sg.id) sg_destroy_image(c->sg);
        if (sh_wgl_dx_unregister) sh_wgl_dx_unregister(g_dx_hdx, c->obj);
        glDeleteTextures(1, &c->name);
        memset(c, 0, sizeof *c);
    }
    memset(&v->cur, 0, sizeof v->cur);
    v->id = 0;
}
#endif // SH_VIDEO_DXZC

#if defined(SOKOL_VULKAN)

#define DRM_FORMAT_MOD_LINEAR 0ULL
#include <sys/types.h>
#include <sys/stat.h>
#include <dirent.h>
#include <errno.h>

// Extension function: fetched per device (the loader exports only core)
typedef VkResult (VKAPI_PTR *PFN_vkGetMemoryFdPropertiesKHR_t)(
    VkDevice, VkExternalMemoryHandleTypeFlagBits, int, VkMemoryFdPropertiesKHR*);
static PFN_vkGetMemoryFdPropertiesKHR_t sh_vk_get_fd_props;

// fd bookkeeping (diagnostics): dups by the A side vs closes/eats
static int g_zc_fd_dup, g_zc_fd_close, g_zc_fd_eaten;
static int g_zc_last_dup, g_zc_last_eaten;
// live dups (ops in flight) — the janitor must never close these
#define SH_ZC_LIVE 64
static int g_zc_live[SH_ZC_LIVE];
static int g_zc_live_n;
static void sh_zc_live_add(int fd) {
    if (g_zc_live_n < SH_ZC_LIVE) g_zc_live[g_zc_live_n++] = fd;
}
static void sh_zc_live_del(int fd) {
    for (int i = 0; i < g_zc_live_n; i++)
        if (g_zc_live[i] == fd) {
            g_zc_live[i] = g_zc_live[--g_zc_live_n];
            return;
        }
}

// ffmpeg 7.1's VA→DRM export path leaks one dmabuf fd per map (two
// PRIME_HANDLE_TO_FD per frame, one never closed — userspace dups are
// fully accounted). Collect the orphans: close every dmabuf fd that is
// not a live dup of ours. The kernel dmabuf refcount drops with the fd,
// so pinned decode buffers actually recycle.
static void sh_zc_janitor(void) {
    DIR* d = opendir("/proc/self/fd");
    if (!d) return;
    struct dirent* e;
    int closed_n = 0;
    while ((e = readdir(d))) {
        int fd = atoi(e->d_name);
        if (fd <= 2) continue;
        char path[64], target[256];
        snprintf(path, sizeof path, "/proc/self/fd/%d", fd);
        ssize_t n = readlink(path, target, sizeof target - 1);
        if (n <= 0) continue;
        target[n] = 0;
        if (!strstr(target, "dmabuf")) continue;
        int live = 0;
        for (int i = 0; i < g_zc_live_n; i++)
            if (g_zc_live[i] == fd) { live = 1; break; }
        if (live) continue;
        close(fd);
        closed_n++;
    }
    closedir(d);
    if (getenv("EGUI_VIDEO_DEBUG") && closed_n)
        fprintf(stderr, "[zc] janitor closed %d orphan dmabuf fds\n",
                closed_n);
}

// The SH_TEX_VIDEOFRAME payload (op data, malloc'd; fd OWNED — the
// importer closes it, splice-drops close it too via sh_texop_free).
typedef struct {
    int fd;
    int size, w, h;
    int pitch_y, pitch_uv, off_y, off_uv;
    uint64_t modifier;
    uint32_t fc_y, fc_uv;     // drm fourcc per plane (R16/GR32/R8/GR88)
    float cmat[12]; // std140 mat3: 3 vec4-padded columns (see the shader)
    float range[4];
} sh_video_frame_t;

static VkFormat sh_video_vk_format(uint32_t fourcc) {
    switch (fourcc) {
    case 0x20363152u: return VK_FORMAT_R16_UNORM;      // 'R16 '
    case 0x32335247u: return VK_FORMAT_R16G16_UNORM;   // 'GR32'
    case 0x20203852u: return VK_FORMAT_R8_UNORM;       // 'R8  '
    case 0x38385247u: return VK_FORMAT_R8G8_UNORM;     // 'GR88'
    default: return VK_FORMAT_UNDEFINED;
    }
}
static sg_pixel_format sh_video_sg_format(uint32_t fourcc) {
    switch (fourcc) {
    case 0x20363152u: return SG_PIXELFORMAT_R16;
    case 0x32335247u: return SG_PIXELFORMAT_RG16;
    case 0x20203852u: return SG_PIXELFORMAT_R8;
    case 0x38385247u: return SG_PIXELFORMAT_RG8;
    default: return SG_PIXELFORMAT_RGBA8;
    }
}

// One plane → VkImage over the imported memory at `offset`, wrapped in
// an sg image (desc.vk_image injection — sokol owns the view, not the
// image). Returns 0 on failure.
static sg_image sh_video_plane(VkDeviceMemory mem, VkDeviceSize offset,
                               uint32_t fourcc, int w, int h,
                               uint64_t modifier, VkImage* raw) {
    VkFormat fmt = sh_video_vk_format(fourcc);
    if (fmt == VK_FORMAT_UNDEFINED || w <= 0 || h <= 0) return (sg_image){0};
    _SG_STRUCT(VkExternalMemoryImageCreateInfo, ext);
    ext.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO;
    ext.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
    _SG_STRUCT(VkImageDrmFormatModifierListCreateInfoEXT, mods);
    mods.sType =
        VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT;
    mods.drmFormatModifierCount = 1;
    mods.pDrmFormatModifiers = &modifier;

    _SG_STRUCT(VkImageCreateInfo, ci);
    ci.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ci.imageType = VK_IMAGE_TYPE_2D;
    ci.format = fmt;
    ci.extent.width = (uint32_t)w;
    ci.extent.height = (uint32_t)h;
    ci.extent.depth = 1;
    ci.mipLevels = 1;
    ci.arrayLayers = 1;
    ci.samples = VK_SAMPLE_COUNT_1_BIT;
    ci.tiling = modifier == DRM_FORMAT_MOD_LINEAR
        ? VK_IMAGE_TILING_LINEAR : VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT;
    ci.usage = VK_IMAGE_USAGE_SAMPLED_BIT;
    ci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ci.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    ci.pNext = &ext;
    if (ci.tiling == VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT)
        ext.pNext = &mods; // modifier list rides the externals chain

    VkImage img;
    if (vkCreateImage(_sg.vk.dev, &ci, 0, &img) != VK_SUCCESS)
        return (sg_image){0};
    _SG_STRUCT(VkMemoryRequirements, req);
    vkGetImageMemoryRequirements(_sg.vk.dev, img, &req);
    if (req.memoryTypeBits == 0 || // dma-buf memory type mismatch
        offset + req.size > req.alignment * (1 + req.size / req.alignment)) {
        // (rough containment check; the bind below is the real one)
    }
    _SG_STRUCT(VkBindImageMemoryInfo, bi);
    bi.sType = VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO;
    bi.image = img;
    bi.memory = mem;
    bi.memoryOffset = offset;
    // Plain bind: the modifier is baked into the image at CREATION
    // (VkImageDrmFormatModifierListCreateInfoEXT above); there is no
    // bind-side modifier struct (the earlier one here was invented —
    // the validation layer called the bluff with an unknown-sType).
    if (vkBindImageMemory2(_sg.vk.dev, 1, &bi) != VK_SUCCESS) {
        vkDestroyImage(_sg.vk.dev, img, 0);
        return (sg_image){0};
    }
    sg_image_desc d;
    memset(&d, 0, sizeof d);
    d.width = w;
    d.height = h;
    d.pixel_format = sh_video_sg_format(fourcc);
    // not immutable: injected images carry no init data (the immutable
    // path would validate a data-size match we cannot provide)
    d.usage.dynamic_update = true;
    d.label = "egui-cr-video-plane";
    d.vk_image = img;
    sg_image sgimg = sg_make_image(&d);
    if (sgimg.id == 0) {
        vkDestroyImage(_sg.vk.dev, img, 0);
        return (sg_image){0};
    }
    // The injected image starts in UNDEFINED layout; sokol cannot
    // transition it inside a pass (its bind path asserts TEXTURE
    // access). Transition here — sh_video_import runs in the packet
    // pre-pass, OUTSIDE any render pass — then mark the access state.
    if (_sg.vk.frame.cmd_buf) {
        _SG_STRUCT(VkImageMemoryBarrier, bar);
        bar.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        bar.srcAccessMask = 0;
        bar.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
        bar.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        bar.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        bar.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bar.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bar.image = img;
        bar.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        bar.subresourceRange.levelCount = 1;
        bar.subresourceRange.layerCount = 1;
        vkCmdPipelineBarrier(_sg.vk.frame.cmd_buf,
            VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
            VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
            0, 0, 0, 0, 1, &bar);
    }
    _sg_image_t* si = _sg_lookup_image(sgimg.id);
    if (si)
        si->vk.cur_access = _SG_VK_ACCESS_TEXTURE;
    *raw = img;
    return sgimg;
}

// Import one frame into entry `v` (render thread, texop run). The old
// planes retire into the ring; the deepest ring slot dies.
// Import one frame into entry `v` (render thread, texop run). The
// dmabuf's identity is its inode (VA exports get a fresh fd NUMBER per
// export, but the underlying GEM object cycles through a small pool) —
// so imports are cached per inode and only the FIRST frame per surface
// pays vkAllocateMemory + VkImage creation.
static void sh_video_import(sh_video_t* v, sh_video_frame_t* f) {
    struct stat st;
    if (f->fd < 0 || fstat(f->fd, &st) != 0) {
        if (getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[zc] fstat failed fd=%d errno=%d ino_was=%lu\n",
                    f->fd, errno, (unsigned long)st.st_ino);
        g_video_fail = 1;
        return;
    }
    uint64_t ino = (uint64_t)st.st_ino;
    sh_video_import_t* hit = NULL;
    if (ino) {
        for (int i = 0; i < SH_VIDEO_CACHE; i++) {
            if (v->cache[i].ino == ino) { hit = &v->cache[i]; break; }
        }
    }

    if (!hit) {
        // fresh import: memory props → allocate (consumes the fd) → planes
        if (!sh_vk_get_fd_props)
            sh_vk_get_fd_props = (PFN_vkGetMemoryFdPropertiesKHR_t)
                vkGetDeviceProcAddr(_sg.vk.dev, "vkGetMemoryFdPropertiesKHR");
        if (!sh_vk_get_fd_props) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[zc] no GetMemoryFdPropertiesKHR\n");
            g_video_fail = 1; return;
        }
        _SG_STRUCT(VkMemoryFdPropertiesKHR, fdp);
        fdp.sType = VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR;
        if (sh_vk_get_fd_props(_sg.vk.dev,
                VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, f->fd,
                &fdp) != VK_SUCCESS) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[zc] fd props failed fd=%d\n", f->fd);
            g_video_fail = 1;
            return;
        }
        uint32_t type = 0xFFFFFFFF;
        _SG_STRUCT(VkPhysicalDeviceMemoryProperties, mp);
        vkGetPhysicalDeviceMemoryProperties(_sg.vk.phys_dev, &mp);
        for (uint32_t pass = 0; pass < 2 && type == 0xFFFFFFFF; pass++)
            for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
                if (!(fdp.memoryTypeBits & (1u << i))) continue;
                int local = mp.memoryTypes[i].propertyFlags &
                    VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
                if ((pass == 0) == (local != 0)) { type = i; break; }
            }
        if (type == 0xFFFFFFFF) {
            if (getenv("EGUI_VIDEO_DEBUG")) fprintf(stderr, "[zc] no memory type\n");
            g_video_fail = 1; return;
        }
        _SG_STRUCT(VkImportMemoryFdInfoKHR, imp);
        imp.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR;
        imp.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
        imp.fd = f->fd; // ownership passes on success
        _SG_STRUCT(VkMemoryAllocateInfo, ai);
        ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        ai.allocationSize = (VkDeviceSize)f->size;
        ai.memoryTypeIndex = type;
        ai.pNext = &imp;
        VkDeviceMemory mem;
        if (vkAllocateMemory(_sg.vk.dev, &ai, 0, &mem) != VK_SUCCESS) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[zc] vkAllocateMemory failed size=%d type=%u\n",
                        f->size, type);
            g_video_fail = 1;
            return;
        }
        g_zc_fd_eaten++;
        g_zc_last_eaten = f->fd;
        sh_zc_live_del(f->fd);
        f->fd = -1; // consumed by the successful import

        VkImage yraw = 0, uvraw = 0;
        sg_image y_sg = sh_video_plane(mem, (VkDeviceSize)f->off_y, f->fc_y,
                                       f->w, f->h, f->modifier, &yraw);
        sg_image uv_sg = sh_video_plane(mem, (VkDeviceSize)f->off_uv,
                                        f->fc_uv, f->w / 2, f->h / 2,
                                        f->modifier, &uvraw);
        if (!y_sg.id || !uv_sg.id) {
            if (y_sg.id) sg_destroy_image(y_sg);
            if (uv_sg.id) sg_destroy_image(uv_sg);
            if (yraw) vkDestroyImage(_sg.vk.dev, yraw, 0);
            if (uvraw) vkDestroyImage(_sg.vk.dev, uvraw, 0);
            vkFreeMemory(_sg.vk.dev, mem, 0);
            g_video_fail = 1;
            return;
        }

        // slot: first empty, else round-robin (never the current one)
        sh_video_import_t* slot = NULL;
        for (int i = 0; i < SH_VIDEO_CACHE; i++) {
            if (v->cache[i].ino == 0) { slot = &v->cache[i]; break; }
        }
        while (!slot) {
            sh_video_import_t* cand = &v->cache[v->cache_next %
                                                SH_VIDEO_CACHE];
            v->cache_next++;
            if (cand->ino == 0) { slot = cand; break; }
            if (cand->ino == v->cur.ino) continue; // live on screen
            sg_destroy_image(cand->y_sg);
            sg_destroy_image(cand->uv_sg);
            vkDestroyImage(_sg.vk.dev, cand->y, 0);
            vkDestroyImage(_sg.vk.dev, cand->uv, 0);
            vkFreeMemory(_sg.vk.dev, cand->mem, 0);
            slot = cand;
            break;
        }
        if (!slot) { // cache fully pinned (pathological) — drop the import
            sg_destroy_image(y_sg);
            sg_destroy_image(uv_sg);
            vkDestroyImage(_sg.vk.dev, yraw, 0);
            vkDestroyImage(_sg.vk.dev, uvraw, 0);
            vkFreeMemory(_sg.vk.dev, mem, 0);
            g_video_fail = 1;
            return;
        }
        slot->ino = ino;
        slot->y = yraw;
        slot->uv = uvraw;
        slot->mem = mem;
        slot->y_sg = y_sg;
        slot->uv_sg = uv_sg;
        hit = slot;
    }

    v->cur = *hit; // struct copy — the draw samples these
    v->w = f->w;
    v->h = f->h;
    memcpy(v->cmat, f->cmat, sizeof v->cmat);
    memcpy(v->range, f->range, sizeof v->range);
}

static void sh_video_entry_destroy(sh_video_t* v) {
    for (int i = 0; i < SH_VIDEO_CACHE; i++) {
        sh_video_import_t* c = &v->cache[i];
        if (c->ino == 0) continue;
        sg_destroy_image(c->y_sg);
        sg_destroy_image(c->uv_sg);
        vkDestroyImage(_sg.vk.dev, c->y, 0);
        vkDestroyImage(_sg.vk.dev, c->uv, 0);
        vkFreeMemory(_sg.vk.dev, c->mem, 0);
        c->ino = 0;
    }
    memset(&v->cur, 0, sizeof v->cur);
    v->id = 0;
}

#endif // SOKOL_VULKAN

#if defined(SH_VIDEO_UPLOAD)
// GL/Metal entry teardown: destroy the plane images, drop the pending
// frame; on Metal also the zero-copy wraps (their CFRetains pin decoder
// surfaces — see sh_video_flush_mtl).
static void sh_video_entry_destroy(sh_video_t* v) {
#if defined(SH_VIDEO_MTL)
    for (int i = 0; i < SH_VIDEO_CACHE; i++) {
        sh_video_import_t* c = &v->cache[i];
        if (!c->cvb) continue;
        sg_destroy_image(c->y_sg); // deferred release = the pool's ONLY
        sg_destroy_image(c->uv_sg); // ref (see the retain note in flush)
        CFRelease(c->y_cv); // pins the IOSurface planes
        CFRelease(c->uv_cv);
        CFRelease(c->cvb);  // unpins the decoder surface
        c->cvb = NULL;
    }
    memset(&v->cur, 0, sizeof v->cur);
    if (v->cv_cache) {
        CVMetalTextureCacheFlush(v->cv_cache, 0);
        CFRelease(v->cv_cache);
        v->cv_cache = NULL;
    }
    if (v->pend_cvb) {
        CFRelease(v->pend_cvb);
        v->pend_cvb = NULL;
    }
#endif
    if (v->y.id) sg_destroy_image(v->y);
    if (v->uv.id) sg_destroy_image(v->uv);
    v->y = (sg_image){0};
    v->uv = (sg_image){0};
    free(__atomic_exchange_n(&v->pend, NULL, __ATOMIC_ACQ_REL));
    v->w = v->h = v->tenbit = 0;
    v->id = 0;
}

#if defined(SH_VIDEO_MTL)
// Zero-copy flush of the newest pending CVPixelBuffer: wrap both planes
// through the shared CVMetalTextureCache — the MTLTextures point at the
// decoder's IOSurface, no pixel copy. Wraps are cached per buffer
// pointer (the decoder cycles a fixed surface pool), so only the first
// frame per surface pays; every other frame is two pointer compares.
static void sh_video_flush_mtl(sh_video_t* v) {
    if (!v->pend_cvb) return;
    CVPixelBufferRef cvb = (CVPixelBufferRef)v->pend_cvb;
    v->pend_cvb = NULL;

    sh_video_import_t* hit = NULL;
    for (int i = 0; i < SH_VIDEO_CACHE; i++)
        if (v->cache[i].cvb == cvb) { hit = &v->cache[i]; break; }

    if (!hit) {
        int w = (int)CVPixelBufferGetWidth(cvb);
        int h = (int)CVPixelBufferGetHeight(cvb);
        // 'P010' vs '420v'/'420f' — the pixel format picks the plane
        // texture formats (and the R8/RG8 vs R16/RG16 sg wrappers).
        // Both 10-bit biplanar tags exist: 'x420' (video range) and
        // 'xf20' (FULL range — Sony/etc cameras, color_range=pc); the
        // byte layout is identical (10 bits in the high half of each
        // 16-bit sample), only the luma ladder differs (CPU side).
        OSType cvfmt = CVPixelBufferGetPixelFormatType(cvb);
        if (getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[mtl] cvb fourcc='%c%c%c%c' %dx%d\n",
                    (char)(cvfmt >> 24), (char)(cvfmt >> 16),
                    (char)(cvfmt >> 8), (char)cvfmt, w, h);
        int tenbit = cvfmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                     cvfmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
        if (!v->cv_cache &&
            CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL,
                                      _sg.mtl.device, NULL,
                                      &v->cv_cache) != kCVReturnSuccess) {
            v->cv_cache = NULL;
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[video] CVMetalTextureCacheCreate failed\n");
            g_video_fail = 1;
            CFRelease(cvb);
            return;
        }
        CVMetalTextureRef y_cv = NULL, uv_cv = NULL;
        CVReturn rc = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, v->cv_cache, cvb, NULL,
            tenbit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm,
            w, h, 0, &y_cv);
        if (rc == kCVReturnSuccess)
            rc = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, v->cv_cache, cvb, NULL,
                tenbit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm,
                (w + 1) / 2, (h + 1) / 2, 1, &uv_cv);
        id<MTLTexture> y_tex = y_cv ? CVMetalTextureGetTexture(y_cv) : nil;
        id<MTLTexture> uv_tex = uv_cv ? CVMetalTextureGetTexture(uv_cv) : nil;
        if (rc != kCVReturnSuccess || !y_tex || !uv_tex) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[video] cv wrap failed rc=%d\n", (int)rc);
            if (y_cv) CFRelease(y_cv);
            if (uv_cv) CFRelease(uv_cv);
            g_video_fail = 1;
            CFRelease(cvb);
            return;
        }
        // MRC ownership: retain once and treat that +1 as TRANSFERRED to
        // sg — its injected-image path is pool-assign(+1) then
        // release(-1), so our retain is exactly the reference the pool
        // ends up owning (the GetTexture return alone owns nothing).
        // sg_destroy_image's deferred release is then the ONLY release:
        // keeping a second pin of our own over-releases at eviction
        // (the wrap-43 crash). y_cv/uv_cv stay for the IOSurface pin.
        [y_tex retain];
        [uv_tex retain];
        // sg wrappers inject the SAME MTLTexture into every inflight slot
        // — an immutable external wrap, no dynamic_update, no data. The
        // texture outlives the wrapper only while y_cv/uv_cv pin it (the
        // pool's retain is its ONLY reference — see _sg_mtl_create_image).
        sg_image_desc idesc;
        memset(&idesc, 0, sizeof idesc);
        idesc.width = w;
        idesc.height = h;
        idesc.pixel_format = tenbit ? SG_PIXELFORMAT_R16
                                    : SG_PIXELFORMAT_R8;
        idesc.label = "egui-cr-video-y";
        for (int s = 0; s < SG_NUM_INFLIGHT_FRAMES; s++)
            idesc.mtl_textures[s] = (__bridge const void*)y_tex;
        sg_image y_sg = sg_make_image(&idesc);
        idesc.width = (w + 1) / 2;
        idesc.height = (h + 1) / 2;
        idesc.pixel_format = tenbit ? SG_PIXELFORMAT_RG16
                                    : SG_PIXELFORMAT_RG8;
        idesc.label = "egui-cr-video-uv";
        for (int s = 0; s < SG_NUM_INFLIGHT_FRAMES; s++)
            idesc.mtl_textures[s] = (__bridge const void*)uv_tex;
        sg_image uv_sg = sg_make_image(&idesc);
        if (!y_sg.id || !uv_sg.id) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[video] sg wrap failed %dx%d\n", w, h);
            if (y_sg.id) sg_destroy_image(y_sg);
            if (uv_sg.id) sg_destroy_image(uv_sg);
            CFRelease(y_cv);
            CFRelease(uv_cv);
            g_video_fail = 1;
            CFRelease(cvb);
            return;
        }

        // slot: first empty, else round-robin (never the current one)
        sh_video_import_t* slot = NULL;
        for (int i = 0; i < SH_VIDEO_CACHE; i++) {
            if (v->cache[i].cvb == NULL) { slot = &v->cache[i]; break; }
        }
        while (!slot) {
            sh_video_import_t* cand = &v->cache[v->cache_next %
                                                SH_VIDEO_CACHE];
            v->cache_next++;
            if (cand->cvb == NULL) { slot = cand; break; }
            if (cand->cvb == v->cur.cvb) continue; // live on screen
            sg_destroy_image(cand->y_sg); // deferred release = the pool's
            sg_destroy_image(cand->uv_sg); // ONLY ref (see retain note)
            CFRelease(cand->y_cv);
            CFRelease(cand->uv_cv);
            CFRelease(cand->cvb);
            slot = cand;
            break;
        }
        if (!slot) { // cache fully pinned (pathological) — drop the wrap
            sg_destroy_image(y_sg);
            sg_destroy_image(uv_sg);
            CFRelease(y_cv);
            CFRelease(uv_cv);
            g_video_fail = 1;
            CFRelease(cvb);
            return;
        }
        // the pending CFRetain transfers into the slot (identity key)
        slot->cvb = cvb;
        slot->y_cv = y_cv;
        slot->uv_cv = uv_cv;
        slot->y_sg = y_sg;
        slot->uv_sg = uv_sg;
        hit = slot;
        v->w = w;
        v->h = h;
    } else {
        // already wrapped — the cache slot holds its own retain
        CFRelease(cvb);
    }

    v->cur = *hit; // struct copy — the draw samples these
    memcpy(v->cmat, v->pend_cmat, sizeof v->cmat);
    memcpy(v->range, v->pend_range, sizeof v->range);
}
#endif // SH_VIDEO_MTL

// Plane-upload cost accumulator (diagnostics): the two sg_update_image
// calls of the last flushes, summed; egui_cr_video_plane_upload_ms reads
// and resets it. Lives in begin_pass — outside the player's advance
// timing, so the app needs its own window into it.
#if !defined(_WIN32)
#include <time.h>
#endif
static double g_video_plane_up_ms;
static double sh_video_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1.0e6;
}

// Flush the newest pending NV12/P010 frame into the plane images (the
// Metal upload FALLBACK — see sh_video_flush_mtl for the fast path).
static void sh_video_flush_upload(sh_video_t* v) {
    // take ownership of the pending frame (see egui_cr_video_frame_nv12)
    sh_video_nv12_t* f = __atomic_exchange_n(&v->pend, NULL, __ATOMIC_ACQ_REL);
    if (!f) return;
#if defined(SH_VIDEO_MTL)
    // Fallback won: stop sampling the stale zero-copy wrap and drop the
    // whole import cache — its CFRetains would pin the decoder's surface
    // pool against recycling for as long as the entry lives.
    memset(&v->cur, 0, sizeof v->cur);
    for (int i = 0; i < SH_VIDEO_CACHE; i++) {
        sh_video_import_t* c = &v->cache[i];
        if (!c->cvb) continue;
        sg_destroy_image(c->y_sg);
        sg_destroy_image(c->uv_sg);
        CFRelease(c->y_cv);
        CFRelease(c->uv_cv);
        CFRelease(c->cvb);
        c->cvb = NULL;
    }
#endif
    int bpp = f->tenbit ? 2 : 1;
    int uvh = (f->h + 1) / 2;
    if (v->y.id == 0 || v->w != f->w || v->h != f->h ||
        v->tenbit != f->tenbit) {
        if (v->y.id) sg_destroy_image(v->y);
        if (v->uv.id) sg_destroy_image(v->uv);
        v->y = sg_make_image(&(sg_image_desc){
            .width = f->w, .height = f->h,
            .pixel_format = f->tenbit ? SG_PIXELFORMAT_R16
                                      : SG_PIXELFORMAT_R8,
            .usage = {.dynamic_update = true},
            .label = "egui-cr-video-y"});
        v->uv = sg_make_image(&(sg_image_desc){
            .width = (f->w + 1) / 2, .height = uvh,
            .pixel_format = f->tenbit ? SG_PIXELFORMAT_RG16
                                      : SG_PIXELFORMAT_RG8,
            .usage = {.dynamic_update = true},
            .label = "egui-cr-video-uv"});
        if (!v->y.id || !v->uv.id) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr,
                        "[video] plane image creation failed %dx%d\n",
                        f->w, f->h);
            g_video_fail = 1;
            free(f);
            return;
        }
        v->w = f->w;
        v->h = f->h;
        v->tenbit = f->tenbit;
    }
    const unsigned char* ypx = (const unsigned char*)(f + 1);
    const unsigned char* uvpx = ypx + (size_t)f->w * f->h * bpp;
    sg_image_data d;
    memset(&d, 0, sizeof d);
    d.mip_levels[0].ptr = ypx;
    d.mip_levels[0].size = (size_t)f->w * f->h * bpp;
    double up_t0 = sh_video_now_ms();
    sg_update_image(v->y, &d);
    d.mip_levels[0].ptr = uvpx;
    d.mip_levels[0].size =
        (size_t)((f->w + 1) / 2) * uvh * 2 * bpp; // RG8/RG16: 2 B/sample
    sg_update_image(v->uv, &d);
    g_video_plane_up_ms += sh_video_now_ms() - up_t0;
    // _sg_gl_update_image rebinds textures behind the state cache's
    // back (see sh_tex_upload) — reset it or the next draw samples a
    // stale slot. (Harmless no-op-ish on Metal.)
    sg_reset_state_cache();
    memcpy(v->cmat, f->cmat, sizeof v->cmat);
    memcpy(v->range, f->range, sizeof v->range);
    free(f);
}

// Runs in egui_cr_begin_pass BEFORE the sg pass opens (sokol allows
// sg_update_image only between passes, at most once per image and
// frame — the pending slots are the coalescing that guarantees both on
// the direct path). Metal tries the zero-copy wrap first, then the CPU
// upload fallback; GL uploads directly.
static void sh_video_flush(void) {
    for (int i = 0; i < SH_VIDEO_MAX; i++) {
        sh_video_t* v = &g_video_tab[i];
#if defined(SH_VIDEO_MTL)
        sh_video_flush_mtl(v);
#endif
        sh_video_flush_upload(v);
    }
}
#endif // SH_VIDEO_UPLOAD
// Extend the instance-append ring to exactly `cap` slots, creating only
// the new buffers; `g_sdf_ring_next` stays put. Called from sh_draw_sdf
// when every existing slot is full for this frame, after sh_sdf_ensure,
// so the ring exists. Failed sg_make_buffer calls (pool exhausted) leave
// .id == 0 slots — the draw path skips those instead of binding an
// invalid handle (the pre-append-era crash).
static void sh_sdf_ring_grow(int cap) {
    if (cap <= g_sdf_ring_cap) return;
    sg_buffer* nr = (sg_buffer*)realloc(g_sdf_ring,
                                        (size_t)cap * sizeof(sg_buffer));
    if (!nr) return; // OOM: keep the old ring; the caller drops the batch
    for (int i = g_sdf_ring_cap; i < cap; i++) {
        nr[i] = sg_make_buffer(&(sg_buffer_desc){
            .size = (size_t)SH_SDF_MAX_INST * SH_SDF_INST_BYTES,
            .usage = {.vertex_buffer = true, .dynamic_update = true},
            .label = "egui-cr-sdf-inst",
        });
    }
    g_sdf_ring = nr;
    g_sdf_ring_cap = cap;
}

// Raw draw of one SDF batch. `inst` is count × 28 floats (see the
// section comment). `w_pts`/`h_pts` span the SAME point-space ortho the
// frame (direct) or the replay pass (detached) established for sgl; the
// current GL viewport — possibly magnified by a resize-bridge strip
// pass — maps it to pixels, so the viewport is deliberately left alone.
// `apply_clip`: 0 keeps the pass's own scissor (the replay's strip
// passes ignore packet clips by design), 1 applies the given scissor
// (framebuffer pixels, already scaled by the caller on the replay path).
//
// Never called with sgl content pending: the caller drives the
// sgl-layer interleaving (see sh_sdf_frame below) — sokol_gl uploads
// its CPU vertex buffer only ONCE per frame (first _sgl_draw), so a
// mid-frame sgl_draw() would leave the later chunks' vertices stale in
// the GPU buffer.
//
// Instances ride sg_append_buffer: sokol allows MANY appends per frame
// into one buffer (unlike sg_update_buffer's once-a-frame rule), so the
// batches of a frame share ring slots and the ring rotates only when a
// buffer is genuinely full — one frame drawing three packet replays'
// worth of batches no longer costs a slot per batch. The append offset
// comes back from the call and rides the binding.
static sg_view sh_view_of(uint32_t id);
static void sh_sampler_ensure(void);
static sg_sampler g_linear_sampler; // tentative (init'd in its def below)
static sg_sampler g_nearest_sampler; // tentative (see its def below)

static void sh_draw_sdf(int apply_clip, float cx, float cy, float cw,
                        float ch, const float* inst, int count,
                        float w_pts, float h_pts, int stencil,
                        uint32_t view) {
    if (!inst || count <= 0) return;
    if (count > SH_SDF_MAX_INST) count = SH_SDF_MAX_INST;
    sh_sdf_ensure();
    if (g_sdf_state <= 0) return; // unsupported backend / failed init
    if (getenv("EGUI_SDF_DEBUG"))
        fprintf(stderr, "[sdf] batch n=%d clip=%g,%g %gx%g pts=%gx%g\n",
                count, cx, cy, cw, ch, w_pts, h_pts);
    if (w_pts <= 0.0f || h_pts <= 0.0f) return;
    if (apply_clip) {
        // The seg clip may be the full-frame sentinel (Crystal's
        // #sdf_flush passes FLT_MAX) or an out-of-range rect — the
        // float→int casts inside sg_apply_scissor_rectf are UB for
        // those and glScissor rejects them with GL_INVALID_VALUE, which
        // then trips sokol's error check at the next apply_pipeline
        // (the EGUI_SDF=1 startup crash). NaN-safe clamp to the pass.
        if (!(cw >= 0.0f && ch >= 0.0f &&
              cw <= (float)g_fb_w && ch <= (float)g_fb_h)) {
            cx = 0.0f; cy = 0.0f;
            cw = (float)g_fb_w; ch = (float)g_fb_h;
        }
        sg_apply_scissor_rectf(cx, cy, cw, ch, true);
    }
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3)
    if (getenv("EGUI_SDF_DEBUG")) {
        int glerr = glGetError();
        if (glerr)
            fprintf(stderr, "[sdf] pending GL error 0x%04x before "
                    "apply_pipeline (clip=%d)\n", glerr, apply_clip);
    }
#endif
    sg_apply_pipeline(stencil ? g_sdf_pip_st : g_sdf_pip);
    // sgl_ortho(0, w, h, 0, -1, 1) as a column-major mat4 (y-down).
    float mvp[16];
    memset(mvp, 0, sizeof mvp);
    mvp[0] = 2.0f / w_pts;
    mvp[5] = -2.0f / h_pts;
    mvp[10] = -1.0f;
    mvp[12] = -1.0f;
    mvp[13] = 1.0f;
    mvp[15] = 1.0f;
    sg_range ur = {.ptr = mvp, .size = sizeof mvp};
    sg_apply_uniforms(0, &ur);
    // Current append buffer, rotated only when it cannot fit this batch.
    // sg_query_buffer_will_overflow accounts for sokol's per-frame
    // append_pos rewind, so a buffer filled LAST frame reads as empty.
    size_t need = (size_t)count * SH_SDF_INST_BYTES;
    sg_buffer buf = g_sdf_ring[g_sdf_ring_next];
    if (buf.id == 0 || sg_query_buffer_will_overflow(buf, need)) {
        int idx = -1;
        for (int i = 1; i <= g_sdf_ring_cap; i++) {
            int j = (g_sdf_ring_next + i) % g_sdf_ring_cap;
            if (g_sdf_ring[j].id != 0 &&
                !sg_query_buffer_will_overflow(g_sdf_ring[j], need)) {
                idx = j;
                break;
            }
        }
        if (idx < 0) {
            // Every slot full this frame: extend the ring by one buffer.
            idx = g_sdf_ring_cap;
            sh_sdf_ring_grow(idx + 1);
            if (g_sdf_ring_cap <= idx || g_sdf_ring[idx].id == 0)
                return; // OOM / pool exhausted: drop the batch, keep drawing
        }
        g_sdf_ring_next = idx;
        buf = g_sdf_ring[idx];
    }
    sg_range data = {.ptr = inst, .size = need};
    int off = sg_append_buffer(buf, &data);
    if (off < 0) return; // nothing written: drawing would read stale bytes
    sg_bindings b;
    memset(&b, 0, sizeof b);
    b.vertex_buffers[0] = g_sdf_quad;
    b.vertex_buffers[1] = buf;
    b.vertex_buffer_offsets[1] = off;
    if (!g_linear_sampler.id) sh_sampler_ensure();
    b.views[0] = sh_view_of(view);
    b.samplers[0] = g_linear_sampler;
#if defined(SOKOL_GLCORE)
    // Hard-edge mode: fill batches (no texture view) run the FS per
    // SAMPLE — the shape/clip/stroke in-out tests land per sample,
    // exactly the AA and per-sample BLENDING the tessellated quads get
    // from MSAA (pixel parity with EGUI_SDF=0, the twinshot html
    // group). Glyph batches (an atlas view bound — Crystal's #sdf_slot
    // keeps batches homogeneous) stay per-PIXEL: the alpha is already
    // antialiased in the atlas texels and per-sample execution on
    // Mesa/Xe softens every glyph edge. A per-pixel fill test would
    // drop whole edge pixels; an analytic alpha average cannot
    // reproduce stacked-edge blending.
    int ss = g_sdf_hard && !view;
    if (ss) {
        glEnable(GL_SAMPLE_SHADING);
        glMinSampleShading(1.0f);
    }
#endif
    sg_apply_bindings(&b);
    sg_draw(0, 6, count);
#if defined(SOKOL_GLCORE)
    if (ss) glDisable(GL_SAMPLE_SHADING);
    // Reset the VALUE too: a stuck glMinSampleShading(1.0) broke every
    // LATER sgl draw in the same pass on Mesa/Xe (the tessellated
    // gradient fallbacks silently vanished — only the sample-shading
    // cap itself is disabled above, the fraction stays set).
    if (ss) glMinSampleShading(0.0f);
#endif
}

// --- deferred SDF interleaving (order without mid-frame sgl_draw) --------
//
// Raw sg draws cannot flush sokol_gl mid-frame (see sh_draw_sdf), yet a
// batch must land between the sgl content recorded before and after it.
// The way out is sgl LAYERS: while RECORDING, each flush point tags the
// following sgl commands with a new sgl_layer() id and stashes the
// batch; once everything is recorded, the draw phase walks the layers
// in order — sgl_draw_layer(L) (the first call uploads the whole vertex
// buffer, every later one only draws) then the raw batch stashed at L.
// One batch per layer, so paint order is preserved exactly.

// The scissor sgl currently holds: the last rect the shim queued
// (every sgl_scissor_rectf in this file goes through sh_sgl_scissor).
// sgl applies scissor rects only as COMMANDS and keeps no queryable
// state, so a stashed segment that sets its own scissor for a raw draw
// (video/blur/SDF/csh — sg_apply_scissor_rectf is immediate) must put
// THIS rect back afterwards; otherwise every sgl draw after the segment
// inherits its clip until the next scissor command. That is how the
// gallery's video page lost its control bar: the video quad clipped to
// the picture area, the controls painted below it — outside that clip
// — and sgl never re-issued the page clip (it had not changed).
// Framebuffer px, top-left origin (what sgl_draw_layer applies).
static struct { float x, y, w, h; bool top_left; } g_sgl_sc = {
    0.0f, 0.0f, 0.0f, 0.0f, true};
static void sh_sgl_scissor(float x, float y, float w, float h,
                           bool origin_top_left) {
    g_sgl_sc.x = x; g_sgl_sc.y = y; g_sgl_sc.w = w; g_sgl_sc.h = h;
    g_sgl_sc.top_left = origin_top_left;
    sgl_scissor_rectf(x, y, w, h, origin_top_left);
}

#define SH_SDF_MAX_SEGS 4096
typedef struct {
    int layer;       // sgl segment drawn BEFORE this batch
    int apply_clip;  // 0 in the replay's strip passes
    float cx, cy, cw, ch; // framebuffer px (replay: already sx/sy-scaled)
    const float* inst;    // op stream (replay) / frame arena (direct)
    int count;
    int stencil;     // 1 = drawn with the stencil-testing twin
    // kind 1/2 = rounded-clip bracket edge (egui_cr_clip_mask): the
    // segment is a single-instance mask draw, not an SDF batch.
    int kind;        // 0 batch, 1 mask (REPLACE 1), 2 unmask (REPLACE 0)
    float rtl, rtr, rbr, rbl; // mask corner radii (POINTS)
    float ppp;       // px/point the mask geometry converts with
    uint32_t view;   // texture id for kind-0 batches (0 = white 1×1)
    int rot;         // kind 3 (video): quarter-turns of the content, 0..3
    float buv[4];    // kind 4 (blur): uv window u0,v0,u1,v1
    float blur_radius; // kind 4 (blur): radius, framebuffer px
    sg_view blur_out; // kind 4 (blur): the chain's RT_0 (pre-pass phase)
    // the sgl scissor current at stash time (g_sgl_sc) — restored after
    // the segment's raw draw, see sh_sgl_scissor
    float scx, scy, scw, sch;
    bool sc_top_left;
} sh_sdf_seg_t;

// Snapshot the current sgl scissor into a fresh segment (every stash
// site calls this right after its memset).
static void sh_seg_save_scissor(sh_sdf_seg_t* s) {
    s->scx = g_sgl_sc.x; s->scy = g_sgl_sc.y;
    s->scw = g_sgl_sc.w; s->sch = g_sgl_sc.h;
    s->sc_top_left = g_sgl_sc.top_left;
}

// Undo a segment's own scissor (set when it drew with apply_clip): put
// sgl's rect back so the sgl layers drawn after it keep their clip. A
// never-commanded rect (0×0 — a stash before any sgl scissor of the
// frame) is left alone: the GPU then still holds the pass default.
static void sh_seg_restore_scissor(const sh_sdf_seg_t* s) {
    if (!s->apply_clip) return;
    if (getenv("EGUI_CLIP_DEBUG") && s->kind == 3)
        fprintf(stderr, "[restore] seg saved=(%.0f,%.0f %.0fx%.0f) fb=%dx%d\n",
                s->scx, s->scy, s->scw, s->sch, g_fb_w, g_fb_h);
    if (!(s->scw > 0.0f && s->sch > 0.0f)) return;
    if (getenv("EGUI_SCISSOR_FULL")) {
        sg_apply_scissor_rectf(0.0f, 0.0f, (float)g_fb_w, (float)g_fb_h, true);
        return;
    }
    sg_apply_scissor_rectf(s->scx, s->scy, s->scw, s->sch, s->sc_top_left);
}
static sh_sdf_seg_t g_sdf_segs[SH_SDF_MAX_SEGS];
static int g_sdf_segs_n;
static int g_sdf_layer; // layer of the sgl segment being recorded

// Direct-path instance stash: Crystal reuses its batch buffer, so the
// deferred draw needs a copy that lives until end_pass. Grow-only.
static float* g_sdf_arena;
static int g_sdf_arena_n, g_sdf_arena_cap;

// Custom runtime-GLSL shader quads (full section after the video
// pipeline): the state must be visible HERE — sh_sdf_reset drains
// destroy requests on the render thread's frame start.
#define SH_CSH_MAX 16
#define SH_CSH_UFLOATS 36 // 9 vec4s: res+time plus 8 app vec4s
typedef struct {
    char* body;      // owned GLSL source (immutable after create)
    sg_shader shd;   // render thread, lazily materialized
    sg_pipeline pip;
    int state;       // 0 pending, 1 ready, -1 failed
    int usize;       // fs uniform block bytes actually declared
} sh_csh_t;
static sh_csh_t g_csh[SH_CSH_MAX];
static uint32_t g_csh_dead[SH_CSH_MAX]; // destroy requests (dedup by id)
static int g_csh_dead_n;
static float* g_csh_arena; // uniform copies, direct path (grow-only)
static int g_csh_arena_n, g_csh_arena_cap;
static sg_buffer g_csh_quad; // unit quad, pos+uv interleaved (shared)

static sh_csh_t* sh_csh_get(uint32_t id) {
    if (id == 0 || id > SH_CSH_MAX) return NULL;
    sh_csh_t* c = &g_csh[id - 1];
    return c->body ? c : NULL;
}

static char* sh_csh_strdup(const char* s) {
    size_t n = strlen(s) + 1;
    char* d = (char*)malloc(n);
    if (d) memcpy(d, s, n);
    return d;
}

// Rounded-clip bracket state — declared with the pipeline twins above.

// Swap the CURRENT base pipeline when a bracket opens/closes. The
// frame's alpha pipeline is loaded once at frame start (before any
// mask exists), and plain fills (rects/lines/circles) never re-push
// anything — they ride that base pipeline. Without this reload their
// quads keep the non-stencil pipeline and bleed straight through the
// mask (text/images push per command and picked the twins up already).
// Called between commands only, so the sgl push/pop stack is at its
// base — a bare load is safe and invisible to it.
static void sh_clip_base_pip(int on) {
    sh_ensure_pipelines();
    sgl_load_pipeline(on && sh_stencil_ok() ? g_alpha_pip_st : g_alpha_pip);
}

static void sh_sdf_reset(void) {
    g_sdf_segs_n = 0;
    g_sdf_layer = 0;
    g_sdf_arena_n = 0;
    g_clip_on = 0;
    // Custom-shader destroy requests drain here (render thread, frame
    // start): the slot's pipeline is dead before any new quad can be
    // stashed, and every frame that still drew it has presented.
    g_csh_arena_n = 0;
    for (int i = 0; i < g_csh_dead_n; i++) {
        sh_csh_t* c = sh_csh_get(g_csh_dead[i]);
        if (!c) continue;
        if (c->pip.id) sg_destroy_pipeline(c->pip);
        if (c->shd.id) sg_destroy_shader(c->shd);
        free(c->body);
        memset(c, 0, sizeof *c);
    }
    g_csh_dead_n = 0;
    // Start each frame on a fresh ring slot: sokol rewinds append_pos
    // per frame per buffer, but the GPU may still be reading the
    // previous frame's appends — rotation keeps the frames apart.
    if (g_sdf_ring_cap > 0)
        g_sdf_ring_next = (g_sdf_ring_next + 1) % g_sdf_ring_cap;
}

// Record a flush point: the batch draws after the sgl segment currently
// being recorded (layer g_sdf_layer), and the NEXT sgl commands go to a
// fresh layer. `inst` rides the packet op stream on the detached path
// (copy=0, R draws within the packet's lifetime) or is copied into the
// frame arena on the direct path (copy=1).
static void sh_sdf_stash(int apply_clip, float cx, float cy, float cw,
                         float ch, const float* inst, int count,
                         int copy, int stencil, uint32_t view) {
    if (count <= 0 || !inst) return;
    if (g_sdf_segs_n >= SH_SDF_MAX_SEGS) return; // drop, keep drawing
    const float* src = inst;
    if (copy) {
        int need = g_sdf_arena_n + count * SH_SDF_INST_FLOATS;
        if (need > g_sdf_arena_cap) {
            int ncap = g_sdf_arena_cap ? g_sdf_arena_cap : 4096;
            while (ncap < need) ncap *= 2;
            float* na = (float*)realloc(g_sdf_arena,
                                        (size_t)ncap * sizeof(float));
            if (!na) return;
            g_sdf_arena = na;
            g_sdf_arena_cap = ncap;
        }
        src = g_sdf_arena + g_sdf_arena_n;
        memcpy((void*)src, inst, (size_t)count * SH_SDF_INST_BYTES);
        g_sdf_arena_n += count * SH_SDF_INST_FLOATS;
    }
    sh_sdf_seg_t* s = &g_sdf_segs[g_sdf_segs_n++];
    memset(s, 0, sizeof *s);
    sh_seg_save_scissor(s);
    s->layer = g_sdf_layer;
    s->apply_clip = apply_clip;
    s->cx = cx; s->cy = cy; s->cw = cw; s->ch = ch;
    s->inst = src;
    s->count = count;
    s->stencil = stencil;
    s->view = view;
    sgl_layer(++g_sdf_layer);
}

// Record a rounded-clip bracket edge (mask or unmask). `x..h` is the
// clip's bounding box in FRAMEBUFFER px, the radii are POINTS (converted
// with `ppp` at draw time). Bumps the sgl layer like a batch flush, so
// the bracket edge interleaves with the content around it.
static void sh_clip_stash(int kind, int apply_clip, float x, float y,
                          float w, float h, float rtl, float rtr,
                          float rbr, float rbl, float ppp) {
    if (g_sdf_segs_n >= SH_SDF_MAX_SEGS) return; // drop, keep drawing
    sh_sdf_seg_t* s = &g_sdf_segs[g_sdf_segs_n++];
    memset(s, 0, sizeof *s);
    sh_seg_save_scissor(s);
    s->layer = g_sdf_layer;
    s->apply_clip = apply_clip;
    s->kind = kind;
    s->cx = x; s->cy = y; s->cw = w; s->ch = h;
    s->rtl = rtl; s->rtr = rtr; s->rbr = rbr; s->rbl = rbl;
    s->ppp = ppp > 0.0f ? ppp : 1.0f;
    sgl_layer(++g_sdf_layer);
}

#if !defined(SOKOL_VULKAN)
// --- the kawase RT chain -----------------------------------------------
//
// One chain of offscreen targets per level-0 footprint (quad/2 in fb
// px). Chains persist across frames — the hover posters recur at the
// same size every frame; beyond SH_BLUR_MAX_CHAINS the least recently
// used chain recycles. All creation/destruction happens OUTSIDE any
// pass (sokol rule), at chain-get time in the frame's pre-pass chain
// phase (sh_blur_chains_run — no pass is open there).
typedef struct {
    sg_image img;
    sg_view att;  // color-attachment view (the pass target)
    sg_view tex;  // texture view (the next pass samples it)
} sh_blur_lvl_t;
typedef struct {
    int w, h;      // level-0 footprint, fb px
    int nlvls;     // levels created (grown on demand)
    uint64_t tick; // LRU stamp
    sh_blur_lvl_t lv[SH_BLUR_MAX_LEVELS];
} sh_blur_chain_t;
static sh_blur_chain_t g_blur_chains[SH_BLUR_MAX_CHAINS];
static uint64_t g_blur_tick;

static int sh_blur_lvl(int v, int i) { return (v + (1 << i) - 1) >> i; }

static void sh_blur_chain_free(sh_blur_chain_t* c) {
    for (int i = 0; i < c->nlvls; i++) {
        if (c->lv[i].att.id) sg_destroy_view(c->lv[i].att);
        if (c->lv[i].tex.id) sg_destroy_view(c->lv[i].tex);
        if (c->lv[i].img.id) sg_destroy_image(c->lv[i].img);
    }
    c->nlvls = 0;
    c->w = c->h = 0;
}

// The chain for a (w,h) level-0 footprint, grown to `nlvls` levels.
// NULL when the driver refused an allocation (the caller degrades to
// the sharp source). Free slots carry tick 0, so the plain min-tick
// LRU pick naturally prefers them.
static sh_blur_chain_t* sh_blur_chain_get(int w, int h, int nlvls) {
    sh_blur_chain_t* c = NULL;
    for (int i = 0; i < SH_BLUR_MAX_CHAINS; i++) {
        if (g_blur_chains[i].w == w && g_blur_chains[i].h == h &&
            g_blur_chains[i].nlvls) {
            c = &g_blur_chains[i];
            break;
        }
    }
    if (!c) {
        int slot = 0;
        for (int i = 1; i < SH_BLUR_MAX_CHAINS; i++)
            if (g_blur_chains[i].tick < g_blur_chains[slot].tick) slot = i;
        c = &g_blur_chains[slot];
        sh_blur_chain_free(c);
        c->w = w;
        c->h = h;
    }
    c->tick = ++g_blur_tick;
    for (int i = c->nlvls; i < nlvls; i++) {
        sg_image img = sg_make_image(&(sg_image_desc){
            .usage = {.color_attachment = true},
            .width = sh_blur_lvl(w, i),
            .height = sh_blur_lvl(h, i),
            .pixel_format = SG_PIXELFORMAT_RGBA8,
            .sample_count = 1,
            .label = "egui-cr-blur-rt"});
        if (img.id == 0) return NULL;
        c->lv[i].img = img;
        c->lv[i].att = sg_make_view(&(sg_view_desc){
            .color_attachment = {.image = img},
            .label = "egui-cr-blur-att"});
        c->lv[i].tex = sg_make_view(&(sg_view_desc){
            .texture = {.image = img},
            .label = "egui-cr-blur-tex"});
        if (!c->lv[i].att.id || !c->lv[i].tex.id) return NULL;
        c->nlvls = i + 1;
    }
    return c;
}

// One kawase pass: the unit quad → `att`, sampling `src` through the
// kernel `taps` (offsets/mode/dither packed) over the uv `window`
// (the source pass's object-fit crop; 0..1 for the RT-to-RT passes).
// mvp maps [0,1]→NDC fullscreen. Runs with NO pass open (the pre-pass
// chain phase) — it opens and closes its own offscreen pass.
static void sh_kawase_pass(sg_view att, sg_view src, const float uv[4],
                           const float taps[4]) {
    if (!att.id || !src.id) return;
    sh_blur_vbuf_ensure();
    if (!g_blur_vbuf.id) return;
    sg_begin_pass(&(sg_pass){
        .attachments = {.colors[0] = att},
        .action = {.colors[0] = {.load_action = SG_LOADACTION_CLEAR,
                                 .clear_value = {0.0f, 0.0f, 0.0f, 0.0f}}},
    });
    float mvp[16];
    memset(mvp, 0, sizeof mvp);
    mvp[0] = 2.0f;
    mvp[5] = -2.0f;
    mvp[10] = -1.0f;
    mvp[12] = -1.0f;
    mvp[13] = 1.0f;
    mvp[15] = 1.0f;
    struct { float uv[4]; float taps[4]; } fsu;
    memcpy(fsu.uv, uv, sizeof fsu.uv);
    memcpy(fsu.taps, taps, sizeof fsu.taps);
    sg_range u0 = {.ptr = mvp, .size = sizeof mvp};
    sg_range u1 = {.ptr = &fsu, .size = sizeof fsu};
    sg_bindings b;
    memset(&b, 0, sizeof b);
    b.vertex_buffers[0] = g_blur_vbuf;
    b.views[0] = src;
    sh_blur_sampler_ensure();
    b.samplers[0] = g_blur_sampler;
    sg_apply_pipeline(g_kawase_pip);
    sg_apply_uniforms(0, &u0);
    sg_apply_uniforms(1, &u1);
    sg_apply_bindings(&b);
    sg_draw(0, 6, 1);
    sg_end_pass();
}

// Draw one stashed blur segment (sgl-layer walk, kind 4). Geometry in
// POINTS — the same ortho the replay pass loads; rect in s->rtl..rbl
// (x, y, w, h), uv window + radius in s->buv/s->blur_radius, texture
// view in s->view, clip in s->cx..ch. TWO phases, both pass-safe:
// sh_blur_chains_run runs the kawase pyramid BEFORE the frame's
// swapchain pass opens (offscreen passes need no pass open — a
// swapchain pass may NOT be suspended on Metal: nextDrawable() hands
// out a NEW drawable per fetch and the MSAA store action discards the
// resolve source, so a resume drew into garbage — the constant
// flicker), and sh_draw_blur (below) composites RT_0 inside the pass.
static void sh_blur_chain(sh_sdf_seg_t* s, float w_pts, float h_pts) {
    sh_blur_pipeline_ensure();
    if (g_blur_state != 1) return;
    if (w_pts <= 0.0f || h_pts <= 0.0f) return;
    if (!s->view) return;
    sg_view src = sh_view_of(s->view);
    if (!src.id) return;
    float ppp = (float)g_fb_w / w_pts;
    if (ppp <= 0.0f) ppp = 1.0f;

    // The σ level count: CSS filter: blur(R) — R IS the gaussian's σ
    // (the σ = R/2 halving is box-shadow's convention; the radius
    // already arrives in fb px). One doubling per level, f carries the
    // remainder.
    int qw = (int)(s->rbr * ppp + 0.5f); // quad size, fb px
    int qh = (int)(s->rbl * ppp + 0.5f);
    if (qw < 2 || qh < 2) return;
    float sigma = s->blur_radius;
    if (sigma < 0.5f) sigma = 0.5f;
    int l0w = (qw + 1) / 2, l0h = (qh + 1) / 2;
    int n = (int)ceilf(log2f(sigma));
    if (n < 1) n = 1;
    // keep the deepest level drawable (≥ 4 px a side)
    while (n > 1 &&
           (sh_blur_lvl(l0w, n) < 4 || sh_blur_lvl(l0h, n) < 4)) n--;
    if (n > SH_BLUR_MAX_LEVELS) n = SH_BLUR_MAX_LEVELS;
    float f = sigma / (float)(1 << n); // fine-scale, (0.5, 1]
    if (f > 1.0f) f = 1.0f;

    sh_blur_chain_t* c = sh_blur_chain_get(l0w, l0h, n);
    if (c && c->nlvls >= n) {
        float uw = s->buv[2] - s->buv[0], vh = s->buv[3] - s->buv[1];
        if (uw <= 0.0f || vh <= 0.0f) { uw = 1.0f; vh = 1.0f; }
        float full[4] = {0.0f, 0.0f, 1.0f, 1.0f};
        // down 0: source → RT_0 — the uv window bakes the object-fit
        // crop, so the whole chain is screen-anchored from here on
        float uv0[4] = {s->buv[0], s->buv[1], s->buv[2], s->buv[3]};
        float tp0[4] = {0.5f * f * uw / (float)c->w,
                        0.5f * f * vh / (float)c->h, 1.0f, 0.0f};
        sh_kawase_pass(c->lv[0].att, src, uv0, tp0);
        // down 1..n-1: half-texel offsets of the DEST footprint
        for (int i = 1; i < n; i++) {
            int dw = sh_blur_lvl(c->w, i), dh = sh_blur_lvl(c->h, i);
            float tp[4] = {0.5f * f / (float)dw, 0.5f * f / (float)dh,
                           1.0f, 0.0f};
            sh_kawase_pass(c->lv[i].att, c->lv[i - 1].tex, full, tp);
        }
        // up n-1..1: the 8-tap tent, offsets in SOURCE texels
        for (int i = n - 1; i > 0; i--) {
            int sw = sh_blur_lvl(c->w, i), sh_ = sh_blur_lvl(c->h, i);
            float tp[4] = {0.5f * f / (float)sw, 0.5f * f / (float)sh_,
                           2.0f, 0.0f};
            sh_kawase_pass(c->lv[i - 1].att, c->lv[i].tex, full, tp);
        }
        s->blur_out = c->lv[0].tex;
    }
}

// The frame's pre-pass blur phase: run every stashed chain while NO
// pass is open (called from sh_replay / egui_cr_end_pass before the
// swapchain pass begins — see the comment on sh_blur_chain).
static void sh_blur_chains_run(float w_pts, float h_pts) {
    for (int i = 0; i < g_sdf_segs_n; i++) {
        sh_sdf_seg_t* s = &g_sdf_segs[i];
        if (s->kind == 4) sh_blur_chain(s, w_pts, h_pts);
    }
}

// Any stashed blur segment this frame? (egui_cr_end_pass gates its
// suspend/chains/resume window on it — frames without blur keep the
// legacy flow untouched.)
static int sh_blur_pending(void) {
    for (int i = 0; i < g_sdf_segs_n; i++) {
        if (g_sdf_segs[i].kind == 4) return 1;
    }
    return 0;
}

// The composite: RT_0 (or the sharp source when the chain failed)
// over the framebuffer quad, alpha-blended inside the frame's pass.
static void sh_draw_blur(const sh_sdf_seg_t* s, float w_pts, float h_pts) {
    sh_blur_pipeline_ensure();
    if (g_blur_state != 1) return;
    if (w_pts <= 0.0f || h_pts <= 0.0f) return;
    if (!s->view) return;
    sg_view src = sh_view_of(s->view);
    if (!src.id) return;
    float ppp = (float)g_fb_w / w_pts;
    if (ppp <= 0.0f) ppp = 1.0f;

    // Chain failed (or this seg never ran one) → the sharp source
    // through the same pipeline (graceful degradation).
    float uv[4], taps[4] = {0.0f, 0.0f, 0.0f, 1.0f}; // plain + dither
    sg_view texv = s->blur_out;
    if (texv.id) {
        uv[0] = 0.0f; uv[1] = 0.0f; uv[2] = 1.0f; uv[3] = 1.0f;
    } else {
        texv = src;
        uv[0] = s->buv[0]; uv[1] = s->buv[1];
        uv[2] = s->buv[2]; uv[3] = s->buv[3];
    }
    if (s->apply_clip) {
        float cx = s->cx * ppp, cy = s->cy * ppp;
        float cw = s->cw * ppp, ch = s->ch * ppp;
        if (!(cw >= 0.0f && ch >= 0.0f &&
              cw <= (float)g_fb_w && ch <= (float)g_fb_h)) {
            cx = 0.0f; cy = 0.0f;
            cw = (float)g_fb_w; ch = (float)g_fb_h;
        }
        sg_apply_scissor_rectf(cx, cy, cw, ch, true);
    }
    float x = s->rtl, y = s->rtr, rw = s->rbr, rh = s->rbl;
    float mvp[16];
    memset(mvp, 0, sizeof mvp);
    mvp[0] = 2.0f * rw / w_pts;
    mvp[5] = -2.0f * rh / h_pts;
    mvp[10] = -1.0f;
    mvp[12] = 2.0f * x / w_pts - 1.0f;
    mvp[13] = 1.0f - 2.0f * y / h_pts;
    mvp[15] = 1.0f;
    struct { float uv[4]; float taps[4]; } fsu;
    memcpy(fsu.uv, uv, sizeof fsu.uv);
    memcpy(fsu.taps, taps, sizeof fsu.taps);
    sh_blur_vbuf_ensure();
    if (!g_blur_vbuf.id || !texv.id) return;
    sg_range u0 = {.ptr = mvp, .size = sizeof mvp};
    sg_range u1 = {.ptr = &fsu, .size = sizeof fsu};
    sg_bindings b;
    memset(&b, 0, sizeof b);
    b.vertex_buffers[0] = g_blur_vbuf;
    b.views[0] = texv;
    sh_blur_sampler_ensure();
    b.samplers[0] = g_blur_sampler;
    sg_apply_pipeline(s->stencil && sh_stencil_ok()
                          ? g_kawase_final_pip_st
                          : g_kawase_final_pip);
    sg_apply_uniforms(0, &u0);
    sg_apply_uniforms(1, &u1);
    sg_apply_bindings(&b);
    sg_draw(0, 6, 1);
}
#endif // !SOKOL_VULKAN

// Stash a blur segment at the current sgl layer (the video pattern):
// rect/clip in POINTS, uv window + radius carried on the segment.
// `stencil` is the CALLER's rounded-clip bracket state — the emission
// thread's g_clip_on on the direct path, the replay's local clip_on on
// the detached path (reading the global there races with the next
// packet's emission and, worse, reads its END state — every bracket
// closed — so the composite always dropped the stencil twin; the
// text/SDF ops carry the same flag in their op streams for exactly
// this reason). sh_stencil_ok is still ANDed here: the pipelines must
// exist on the drawing thread.
static void sh_blur_stash(int apply_clip, float x, float y, float w,
                          float h, float cx, float cy, float cw, float ch,
                          uint32_t view, float u0, float v0, float u1,
                          float v1, float radius, int stencil) {
    if (g_sdf_segs_n >= SH_SDF_MAX_SEGS) return; // drop, keep drawing
    sh_sdf_seg_t* s = &g_sdf_segs[g_sdf_segs_n++];
    memset(s, 0, sizeof *s);
    sh_seg_save_scissor(s);
    s->layer = g_sdf_layer;
    s->apply_clip = apply_clip;
    s->kind = 4;
    s->cx = cx; s->cy = cy; s->cw = cw; s->ch = ch;
    s->rtl = x; s->rtr = y; s->rbr = w; s->rbl = h;
    s->view = view;
    s->buv[0] = u0; s->buv[1] = v0; s->buv[2] = u1; s->buv[3] = v1;
    s->blur_radius = radius;
    s->stencil = stencil && sh_stencil_ok();
    sgl_layer(++g_sdf_layer);
}
#if defined(SH_VIDEO)
// Draw one stashed video segment (sgl-layer walk, kind 3). Geometry in
// POINTS — the same ortho the replay pass loads (sgl_ortho(0,w,h,0));
// rect in s->rtl..rbl, clip in s->cx..ch, video id in s->view.
static void sh_draw_video(const sh_sdf_seg_t* s, float w_pts, float h_pts) {
    sh_video_pipeline_ensure();
    if (g_video_state != 1) return;
    sh_video_t* v = sh_video_find(s->view);
#if defined(SH_VIDEO_ZC)
    if (!v || !v->cur.y_sg.id || !v->cur.uv_sg.id) return;
#elif defined(SH_VIDEO_MTL)
    // zero-copy wraps while live; after a fallback the cleared cur hands
    // the draw to the upload planes (see the bindings below)
    if (!v) return;
    if (!v->cur.y_sg.id && (!v->y.id || !v->uv.id)) return;
#elif defined(SH_VIDEO_DXZC)
    if (!v || !v->cur.sg.id) return;
#else
    if (!v || !v->y.id || !v->uv.id) return;
#endif
    if (w_pts <= 0.0f || h_pts <= 0.0f) return;
    float ppp = (float)g_fb_w / w_pts;
    if (s->apply_clip) {
        float cx = s->cx * ppp, cy = s->cy * ppp;
        float cw = s->cw * ppp, ch = s->ch * ppp;
        if (!(cw >= 0.0f && ch >= 0.0f &&
              cw <= (float)g_fb_w && ch <= (float)g_fb_h)) {
            cx = 0.0f; cy = 0.0f;
            cw = (float)g_fb_w; ch = (float)g_fb_h;
        }
        sg_apply_scissor_rectf(cx, cy, cw, ch, true);
    }
    // quad: unit corners (buffer), placed by the mvp: points→clip ortho
    // scaled onto the rect (x=s->rtl, y=s->rtr, w=s->rbr, h=s->rbl)
    float x = s->rtl, y = s->rtr, rw = s->rbr, rh = s->rbl;
    float mvp[16];
    memset(mvp, 0, sizeof mvp);
    mvp[0] = 2.0f * rw / w_pts;
    mvp[5] = -2.0f * rh / h_pts;
    mvp[10] = -1.0f;
    mvp[12] = 2.0f * x / w_pts - 1.0f;
    mvp[13] = 1.0f - 2.0f * y / h_pts;
    mvp[15] = 1.0f;
    sh_video_vbuf_ensure();
    if (!g_video_vbuf.id) return;
    if (getenv("EGUI_CLIP_DEBUG"))
        fprintf(stderr, "[video seg] rect=(%.0f,%.0f %.0fx%.0f) clip=(%.0f,%.0f %.0fx%.0f) apply=%d saved=(%.0f,%.0f %.0fx%.0f) layer=%d\n",
                s->rtl, s->rtr, s->rbr, s->rbl, s->cx, s->cy, s->cw, s->ch,
                s->apply_clip, s->scx, s->scy, s->scw, s->sch, s->layer);
    // unit quad, two CCW triangles over the unit square; uv mirrors
    // pos — the full frame samples [0,1]² (v-flip happens in the mvp's
    // y scale, not here)
    struct { float pos[2], uv[2]; } verts[6] = {
        {{0.0f, 0.0f}, {0.0f, 0.0f}},
        {{1.0f, 0.0f}, {1.0f, 0.0f}},
        {{0.0f, 1.0f}, {0.0f, 1.0f}},
        {{0.0f, 1.0f}, {0.0f, 1.0f}},
        {{1.0f, 1.0f}, {1.0f, 1.0f}},
        {{1.0f, 0.0f}, {1.0f, 0.0f}},
    };
    // rot: quarter-turns of the CONTENT clockwise. The quad stays the
    // axis-aligned rect (the caller aspect-fits swapped dims for 90/270);
    // only the uv corners rotate. uv mirrors pos at rot 0, so per turn:
    // (u,v) → (v, 1-u).
    for (int turn = 0; turn < s->rot; turn++) {
        for (int i = 0; i < 6; i++) {
            float u = verts[i].uv[0], v = verts[i].uv[1];
            verts[i].uv[0] = v;
            verts[i].uv[1] = 1.0f - u;
        }
    }
    sg_range vd = {.ptr = verts, .size = sizeof verts};
    int off = sg_append_buffer(g_video_vbuf, &vd);
    if (off < 0) return;
    sg_range u0 = {.ptr = mvp, .size = sizeof mvp};
#if !defined(SH_VIDEO_DXZC)
    // std140: mat3 = 3 columns × vec4 (48 B), range at offset 48
    struct { float cmat[12]; float range[4]; } fsu;
    memset(&fsu, 0, sizeof fsu);
    memcpy(fsu.cmat, v->cmat, sizeof fsu.cmat);
    memcpy(fsu.range, v->range, sizeof fsu.range);
    sg_range u1 = {.ptr = &fsu, .size = sizeof fsu};
#endif
    sg_bindings b;
    memset(&b, 0, sizeof b);
    b.vertex_buffers[0] = g_video_vbuf;
    b.vertex_buffer_offsets[0] = off;
    if (!g_linear_sampler.id) sh_sampler_ensure();
#if defined(SH_VIDEO_ZC)
    b.views[0] = sg_make_view(&(sg_view_desc){
        .texture = {.image = v->cur.y_sg}, .label = "egui-cr-video-y-view"});
    b.views[1] = sg_make_view(&(sg_view_desc){
        .texture = {.image = v->cur.uv_sg}, .label = "egui-cr-video-uv-view"});
#elif defined(SH_VIDEO_MTL)
    // zero-copy wrap while live; the upload fallback clears cur (see
    // sh_video_flush_upload) and samples the CPU planes instead
    if (v->cur.y_sg.id) {
        b.views[0] = sg_make_view(&(sg_view_desc){
            .texture = {.image = v->cur.y_sg}, .label = "egui-cr-video-y-view"});
        b.views[1] = sg_make_view(&(sg_view_desc){
            .texture = {.image = v->cur.uv_sg}, .label = "egui-cr-video-uv-view"});
    } else {
        b.views[0] = sg_make_view(&(sg_view_desc){
            .texture = {.image = v->y}, .label = "egui-cr-video-y-view"});
        b.views[1] = sg_make_view(&(sg_view_desc){
            .texture = {.image = v->uv}, .label = "egui-cr-video-uv-view"});
    }
#elif defined(SH_VIDEO_DXZC)
    // the first VIDEODX texop lags the first draw by one tick — until
    // the R side registers the ring texture there is nothing to sample
    if (!v || !v->cur.sg.id) return;
    b.views[0] = sg_make_view(&(sg_view_desc){
        .texture = {.image = v->cur.sg}, .label = "egui-cr-video-rgb-view"});
    b.samplers[0] = g_linear_sampler;
    // the GL-vs-D3D mutual exclusion the interop spec asks for: hold
    // the lock while the registered resource is sampled, release after.
    // LockObjectsNV fails while D3D is mid-access to the resource —
    // retry briefly, and SKIP the draw on persistent failure (sampling
    // an unlocked interop object is undefined and crashes the driver).
    int locked = 0;
    if (g_dx_hdx && sh_wgl_dx_lock && v->cur.obj) {
        for (int i = 0; i < 8 && !locked; i++)
            locked = sh_wgl_dx_lock(g_dx_hdx, 1, (void**)&v->cur.obj);
    }
    if (locked) {
        sg_apply_pipeline(g_video_pip);
        sg_apply_uniforms(0, &u0);
        sg_apply_bindings(&b);
        sg_draw(0, 6, 1);
        if (sh_wgl_dx_unlock)
            sh_wgl_dx_unlock(g_dx_hdx, 1, (void**)&v->cur.obj);
    }
    sg_destroy_view(b.views[0]); // views are per-draw; images persist
    return;
#else
    b.views[0] = sg_make_view(&(sg_view_desc){
        .texture = {.image = v->y}, .label = "egui-cr-video-y-view"});
    b.views[1] = sg_make_view(&(sg_view_desc){
        .texture = {.image = v->uv}, .label = "egui-cr-video-uv-view"});
#endif
    b.samplers[0] = g_linear_sampler;
    b.samplers[1] = g_linear_sampler;
    sg_apply_pipeline(g_video_pip);
    sg_apply_uniforms(0, &u0);
#if !defined(SH_VIDEO_DXZC) // no colorimetry block in the RGB fetch
    sg_apply_uniforms(1, &u1);
#endif
    sg_apply_bindings(&b);
    sg_draw(0, 6, 1);
    sg_destroy_view(b.views[0]); // views are per-draw; images persist
    sg_destroy_view(b.views[1]);
}

static void sh_video_vbuf_ensure(void) {
    if (g_video_vbuf.id) return;
    g_video_vbuf = sg_make_buffer(&(sg_buffer_desc){
        .size = 6 * 16 * 64, // 64 quads of append headroom
        .usage = {.vertex_buffer = true, .dynamic_update = true},
        .label = "egui-cr-video-verts"});
}

// Stash a video segment at the current sgl layer (see sh_clip_stash).
// Geometry/clip in POINTS; bumps the layer like every raw draw.
static void sh_video_stash(int apply_clip, float x, float y, float w,
                           float h, float cx, float cy, float cw,
                           float ch, uint32_t vid, int rot) {
    if (g_sdf_segs_n >= SH_SDF_MAX_SEGS) return;
    sh_sdf_seg_t* s = &g_sdf_segs[g_sdf_segs_n++];
    memset(s, 0, sizeof *s);
    sh_seg_save_scissor(s);
    s->layer = g_sdf_layer;
    s->apply_clip = apply_clip;
    s->kind = 3;
    s->cx = cx; s->cy = cy; s->cw = cw; s->ch = ch;
    s->rtl = x; s->rtr = y; s->rbr = w; s->rbl = h;
    s->view = vid;
    s->rot = rot & 3;
    sgl_layer(++g_sdf_layer);
}
#endif // SH_VIDEO

// A-side API. Unsupported builds degrade (supported() = 0, frames/ops
// dropped) and the player keeps its copy-back pipeline.
int egui_cr_video_supported(void) {
#if defined(SH_VIDEO_ZC)
    // llvmpipe (xvfb/CI, software rasterizers) cannot import dmabufs:
    // the failed vkAllocateMemory cascade-kills the VA decode context
    // (ffmpeg dies inside its error path). Zero-copy is for real GPUs.
    static int cached = -1;
    if (cached < 0) {
        _SG_STRUCT(VkPhysicalDeviceProperties, props);
        vkGetPhysicalDeviceProperties(_sg.vk.phys_dev, &props);
        cached = strstr(props.deviceName, "llvmpipe") ||
                 strstr(props.deviceName, "swiftshader") ||
                 strstr(props.deviceName, "lavapipe") ? 0 : 1;
    }
    return cached;
#elif defined(SH_VIDEO_MTL)
    return 1; // CVMetalTextureCache wrap works wherever Metal does
#elif defined(SH_VIDEO_NV12)
    return 1; // plane upload works everywhere GL does
#elif defined(SH_VIDEO_DXZC)
    // the render-thread probe (sh_init_cb) decides: interop + D3D11
    // device alive, or the sws copy-back path stays. Bounded wait — an
    // open() racing the first frame must not misread "not probed yet"
    // and lock the session into software decode.
    return sh_dxi_wait_probe();
#else
    return 0;
#endif
}

// Video texture ids: 0x40000000+ so they never collide with packet
// texture ids — the texop coalescing is keyed by id.
uint32_t egui_cr_video_create(void) {
#if defined(SH_VIDEO)
    // 0x40000000+ so video ids never collide with packet texture ids
    #if defined(_MSC_VER) && !defined(__clang__)
    static volatile long next_id = 0x40000001;
    return (uint32_t)InterlockedIncrement(&next_id);
    #else
    static _Atomic uint32_t next_id = 0x40000001;
    return next_id++;
    #endif
#else
    return 0;
#endif
}

// Queue one decoded frame (A thread; the dmabuf fd passes OWNED — the
// op's free/import consumes it). The fd is a standalone dup off the
// A side's per-surface export cache, so it already outlives any
// AVFrame — no second dup here (the old one leaked fd_orig per frame).
void egui_cr_video_frame(uint32_t id, int fd, int size, int w, int h,
                         int pitch_y, int pitch_uv, int off_y, int off_uv,
                         uint64_t modifier, uint32_t fc_y, uint32_t fc_uv,
                         const float* cmat, const float* range) {
#if defined(SOKOL_VULKAN)
    // Diagnostic kill-switch: keep the A-side (pool + exports + sync)
    // but drop the frame before the R-side import — isolates whether
    // the Vulkan dmabuf import is what stops VA from recycling the
    // surface (Xe KMD experimental suspicion)
    if (getenv("EGUI_VIDEO_NOIMPORT") && fd >= 0) {
        close(fd);
        return;
    }
    if (!sh_run_direct() && fd >= 0) {
        g_zc_fd_dup++; // fds received from the A side (diagnostics)
        sh_zc_live_add(fd);
        if (getenv("EGUI_VIDEO_DEBUG") && (g_zc_fd_dup % 30 == 0))
            fprintf(stderr, "[fd] frame#%d fd=%d\n", g_zc_fd_dup, fd);
        if (g_zc_fd_dup % 100 == 0 && getenv("EGUI_VIDEO_DEBUG"))
            fprintf(stderr, "[zc] fds recv=%d close=%d eaten=%d\n",
                    g_zc_fd_dup, g_zc_fd_close, g_zc_fd_eaten);
        sh_video_frame_t f;
        memset(&f, 0, sizeof f);
        f.fd = fd; f.size = size; f.w = w; f.h = h;
        f.pitch_y = pitch_y; f.pitch_uv = pitch_uv;
        f.off_y = off_y; f.off_uv = off_uv;
        f.modifier = modifier; f.fc_y = fc_y; f.fc_uv = fc_uv;
        memcpy(f.cmat, cmat, sizeof f.cmat);
        memcpy(f.range, range, sizeof f.range);
        sh_texop_queue(SH_TEX_VIDEOFRAME, id, w, h, 0, &f, sizeof f, 0);
        return; // the queue malloc'd its own copy; our fd is that copy's
    }
#endif
    if (fd >= 0) {
#if defined(_WIN32)
        _close(fd); // unsupported / direct: hand the fd back
#else
        close(fd);
#endif
    }
}

int egui_cr_video_last_fd(void) {
#if defined(SOKOL_VULKAN)
    return g_zc_last_eaten ? g_zc_last_eaten : -1;
#else
    return -1;
#endif
}

int egui_cr_video_failed(void) {
#if defined(SH_VIDEO)
    return (int)g_video_fail;
#else
    return 0;
#endif
}

// Diagnostics: plane-upload (sg_update_image Y/UV) milliseconds
// accumulated since the previous call; resets the accumulator.
double egui_cr_video_plane_upload_ms(void) {
#if defined(SH_VIDEO_UPLOAD)
    double s = g_video_plane_up_ms;
    g_video_plane_up_ms = 0.0;
    return s;
#else
    return 0.0;
#endif
}

// Queue one decoded Windows zero-copy frame (A thread): `tex` is the
// VP OUTPUT ring slot's ID3D11Texture2D (the A side fences its content
// BEFORE calling — the op only carries the pointer), w/h the blit's
// output size. The R side registers the texture once and samples it as
// a plain RGB GL texture (see sh_dx_wrap).
typedef struct {
    const void* tex;
    int w, h;
} sh_dx_frame_t;
void egui_cr_video_frame_dx(uint32_t id, const void* tex, int w, int h) {
#if defined(SH_VIDEO_DXZC)
    if (!tex || w <= 0 || h <= 0) return;
    if (!sh_run_direct()) {
        sh_dx_frame_t f = {tex, w, h};
        sh_texop_queue(SH_TEX_VIDEODX, id, w, h, 0, &f, sizeof f, 0);
        return;
    }
#else
    (void)id;
#endif
    (void)tex; (void)w; (void)h;
}

// Destroy a video texture (frame release/close). Detached: sg image
// teardown is only legal on the render thread, and the replay may
// still be drawing a packet whose ops reference this quad — the
// destroy rides the packet as a POST op (sh_tex_run's SH_TEX_DESTROY
// falls through to the video registry) and runs on R when the next
// packet swaps in. Direct (macOS legacy): the paint list no longer
// references the id and the previous frame is fully presented — tear
// down immediately.
void egui_cr_video_destroy(uint32_t id) {
#if defined(SH_VIDEO_ZC) || defined(SH_VIDEO_DXZC)
    if (!sh_run_direct())
        sh_texop_queue(SH_TEX_DESTROY, id, 0, 0, 0, NULL, 0, 0);
#elif defined(SH_VIDEO_UPLOAD)
    if (!sh_run_direct()) {
        sh_texop_queue(SH_TEX_DESTROY, id, 0, 0, 0, NULL, 0, 0);
        return;
    }
    sh_video_t* v = sh_video_find(id);
    if (v) sh_video_entry_destroy(v);
#endif
}

// Queue one decoded VideoToolbox frame (macOS direct path): pack the
// two NV12/P010 planes (row-memcpy — VideoToolbox rows are padded past
// width) into the entry's pending slot; the flush at the next
// begin_pass turns them into plane-image updates. Newest frame wins.
void egui_cr_video_frame_nv12(uint32_t id, int w, int h,
                              const void* y, int y_stride,
                              const void* uv, int uv_stride,
                              int tenbit, const float* cmat,
                              const float* range) {
#if defined(SH_VIDEO_UPLOAD)
    if (w <= 0 || h <= 0 || !y || !uv || y_stride <= 0 || uv_stride <= 0)
        return;
    sh_video_t* v = sh_video_find(id);
    if (!v) {
        for (int i = 0; i < SH_VIDEO_MAX; i++) {
            if (g_video_tab[i].id == 0) { v = &g_video_tab[i]; break; }
        }
        if (!v) return;
        memset(v, 0, sizeof *v);
        v->id = id;
    }
    int bpp = tenbit ? 2 : 1;
    // Y: R8/R16 (bpp bytes/sample); UV: RG8/RG16 (2 bpp bytes/sample
    // — one U+V pair), so a UV row is (w/2)*2*bpp bytes
    size_t ysz = (size_t)w * h * bpp;
    size_t uvsz = (size_t)((w + 1) / 2) * ((h + 1) / 2) * 2 * bpp;
    sh_video_nv12_t* f =
        (sh_video_nv12_t*)malloc(sizeof *f + ysz + uvsz);
    if (!f) return;
    f->w = w;
    f->h = h;
    f->tenbit = tenbit ? 1 : 0;
    memcpy(f->cmat, cmat, sizeof f->cmat);
    memcpy(f->range, range, sizeof f->range);
    unsigned char* dy = (unsigned char*)(f + 1);
    const unsigned char* sy = (const unsigned char*)y;
    size_t row = (size_t)w * bpp;
    for (int r = 0; r < h; r++)
        memcpy(dy + (size_t)r * row, sy + (size_t)r * y_stride, row);
    unsigned char* duv = dy + ysz;
    const unsigned char* suv = (const unsigned char*)uv;
    size_t urow = (size_t)((w + 1) / 2) * 2 * bpp;
    for (int r = 0; r < (h + 1) / 2; r++)
        memcpy(duv + (size_t)r * urow, suv + (size_t)r * uv_stride, urow);
    /* Superseded pending — newest wins. ATOMIC exchange: the pending
       slot is a cross-thread mailbox (the producer runs the player's
       decode thread, the flush runs on the render thread) — a plain
       read/free on both sides double-freed the superseded frame
       (Scudo: corrupted chunk header, sh_video_flush). Exactly one
       owner per frame now: whoever swaps the pointer frees it. */
    free(__atomic_exchange_n(&v->pend, f, __ATOMIC_ACQ_REL));
#else
    (void)id; (void)w; (void)h; (void)y; (void)y_stride;
    (void)uv; (void)uv_stride; (void)tenbit; (void)cmat; (void)range;
#endif
}

// Metal zero-copy availability: 1 when frames can ride as CVPixelBuffers
// (egui_cr_video_frame_cvpixelbuffer). video_supported() alone cannot
// tell the player WHICH fast path to pick on macOS.
int egui_cr_video_zc_supported(void) {
#if defined(SH_VIDEO_MTL)
    return 1;
#else
    return 0;
#endif
}

// Clear the failure latch after a controlled downgrade (Metal: zc →
// plane upload) so the fallback path starts with a clean slate. A real
// failure on the fallback re-sets it and the player drops to sws.
void egui_cr_video_clear_fail(void) {
#if defined(SH_VIDEO)
    g_video_fail = 0;
#endif
}

// Queue one decoded VideoToolbox frame for the Metal zero-copy path
// (macOS direct): retain the CVPixelBuffer into the entry's pending
// slot; the flush at the next begin_pass wraps its IOSurface planes as
// MTLTextures. w/h/tenbit are advisory only — the flush derives them
// from the buffer itself (its pixel format is authoritative for P010).
// Newest frame wins; the flush's import cache keeps one retain per
// surface, so the decoder never recycles a buffer the sampler reads.
void egui_cr_video_frame_cvpixelbuffer(uint32_t id, const void* cvb,
                                       int w, int h, int tenbit,
                                       const float* cmat,
                                       const float* range) {
#if defined(SH_VIDEO_MTL)
    (void)w; (void)h; (void)tenbit; // derived from the buffer in flush
    if (!cvb || !cmat || !range) return;
    sh_video_t* v = sh_video_find(id);
    if (!v) {
        for (int i = 0; i < SH_VIDEO_MAX; i++) {
            if (g_video_tab[i].id == 0) { v = &g_video_tab[i]; break; }
        }
        if (!v) return;
        memset(v, 0, sizeof *v);
        v->id = id;
    }
    if (v->pend_cvb) CFRelease(v->pend_cvb); // superseded — newest wins
    v->pend_cvb = cvb; // transfers the caller's retain semantics: add one
    CFRetain(v->pend_cvb);
    memcpy(v->pend_cmat, cmat, sizeof v->pend_cmat);
    memcpy(v->pend_range, range, sizeof v->pend_range);
#else
    (void)id; (void)cvb; (void)w; (void)h; (void)tenbit;
    (void)cmat; (void)range;
#endif
}

// ---- custom runtime-GLSL shader quads --------------------------------------
//
// App-authored fragment shaders painted as UI quads: the GLSL source is
// registered up front (egui_cr_shader_create — the body rides a slot,
// the pipeline is materialized lazily on the RENDER thread, where sg_*
// is legal), then painted per frame (egui_cr_shader_quad) like an
// ImageCmd — the rect/clip ride the same deferred sgl-layer interleave
// as the SDF batches and the video quads, so z-order with the
// surrounding UI is exact. GL backends compile the body as runtime
// GLSL; Metal translates the documented dialect to MSL at materialize
// time and runtime-compiles that (the SDF/video twins' route — see
// sh_csh_glsl_to_msl); the Vulkan backend answers 0 on create (it
// ships SPIR-V only — a custom shader would need a baked blob per
// shader, see `rake shaders`).
//
// The fragment source is a complete GLSL unit written ON TOP of a fixed
// prelude (define main() and helpers as usual):
//   in vec2 v_uv;              // 0..1 across the quad
//   uniform vec4 u_p0..u_p8;   // u_p0 = (res.x, res.y, time, -), rest app
//   #define u_res u_p0.xy  /  #define u_time u_p0.z   (aliases provided)
//   out vec4 frag_color;       // straight alpha; the pipeline blends
//                              // SRC_ALPHA / ONE_MINUS_SRC_ALPHA
// The app's main() is renamed to sh_main() and called from a wrapper
// whose never-taken branch sums u_p0..u_p8: GL drivers strip unused
// uniforms and sokol logs GL_UNIFORMBLOCK_NAME_NOT_FOUND for every
// registered-but-missing name — the keep-alive read keeps all nine
// live no matter which the shader uses.
// (Slot state/globals live with the deferred-SDF declarations above —
// sh_sdf_reset drains destroys at frame start.)

#if defined(SOKOL_METAL)
// ── Metal twin: the app GLSL body is TRANSLATED to MSL and runtime-
// compiled (the SDF/video twins' route — sg_make_shader with MSL
// sources, entry "_main"). No GLSL→MSL compiler exists on-device, so
// the seam translates the DOCUMENTED DIALECT itself:
//   vecN/matN  → floatN/floatNxN            (token rename)
//   atan(y, x) → atan2(y, x)                (two-arg occurrences only,
//                                             found by paren matching)
//   mod        → struct method (GLSL's positive mod; MSL has fmod)
// GLSL file-scope uniforms have no MSL equivalent, so the translated
// body is wrapped in a struct (csh_body): helper functions become
// METHODS, the prelude names (u_p0..u_p8, v_uv, frag_color) become
// members/macros over the members and stay visible inside every
// helper — the exact visibility model the GL body was written against.
// Dialect limits (bodies must not use): textures/samplers, gl_*,
// discard, ivec/uvec/bvec, matrix constructors, function-scope const
// arrays with initializers.
static char* sh_csh_glsl_to_msl(const char* body) {
    // pass 1: find two-arg atan( occurrences in the ORIGINAL text —
    // the identifier start offsets, so pass 2 can emit atan2 for them
    // (args may nest calls; matching parens, top-level comma count)
    #define SH_CSH_ATAN_MAX 64
    int atan2_off[SH_CSH_ATAN_MAX];
    int atan2_n = 0;
    for (const char* p = body; *p; p++) {
        if (!(p == body || !isalnum((unsigned char)p[-1]) && p[-1] != '_'))
            continue;
        if (strncmp(p, "atan", 4) != 0) continue;
        if (p[4] && (isalnum((unsigned char)p[4]) || p[4] == '_')) continue;
        const char* q = p + 4;
        while (*q == ' ' || *q == '\t' || *q == '\n' || *q == '\r') q++;
        if (*q != '(') continue; // atan used as an identifier, not a call
        int depth = 0, commas = 0;
        for (; *q && *q != '\n'; q++) { // one line, like the GL dialect
            if (*q == '(') depth++;
            else if (*q == ')') {
                depth--;
                if (depth == 0) break;
            } else if (*q == ',' && depth == 1) commas++;
        }
        if (commas == 1 && atan2_n < SH_CSH_ATAN_MAX)
            atan2_off[atan2_n++] = (int)(p - body);
    }
    // pass 2: emit prelude + token-translated body + entry wrapper
    size_t cap = 4096 + strlen(body) * 2 + 512;
    char* out = (char*)malloc(cap);
    if (!out) return NULL;
    char* w = out;
    #define SH_EMIT(...) do { \
        w += snprintf(w, (size_t)(out + cap - w), __VA_ARGS__); \
    } while (0)
    SH_EMIT(
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "\n"
        "struct csh_uniforms_t {\n"
        "    float4 u_p0; float4 u_p1; float4 u_p2; float4 u_p3;\n"
        "    float4 u_p4; float4 u_p5; float4 u_p6; float4 u_p7;\n"
        "    float4 u_p8;\n"
        "};\n"
        "// mirrors SH_CSH_VS_MTL's declaration (separate MTLLibraries)\n"
        "struct csh_vs_out {\n"
        "    float4 pos [[position]];\n"
        "    float2 v_uv;\n"
        "};\n"
        "struct csh_fs_out { float4 frag_color [[color(0)]]; };\n"
        "\n"
        "// body scope: GLSL helpers become METHODS, prelude names become\n"
        "// members/macros — visible inside every helper like GLSL globals\n"
        "#define u_p0 (u->u_p0)\n"
        "#define u_p1 (u->u_p1)\n"
        "#define u_p2 (u->u_p2)\n"
        "#define u_p3 (u->u_p3)\n"
        "#define u_p4 (u->u_p4)\n"
        "#define u_p5 (u->u_p5)\n"
        "#define u_p6 (u->u_p6)\n"
        "#define u_p7 (u->u_p7)\n"
        "#define u_p8 (u->u_p8)\n"
        "#define u_res  u_p0.xy\n"
        "#define u_time u_p0.z\n"
        "struct csh_body {\n"
        "    constant csh_uniforms_t* u;\n"
        "    float2 v_uv;\n"
        "    float4 frag_color;\n"
        "    // GLSL mod (positive), MSL has only fmod\n"
        "    float mod(float x, float y) { return x - y * floor(x / y); }\n"
        "    float2 mod(float2 x, float y) { return x - y * floor(x / y); }\n"
        "    float3 mod(float3 x, float y) { return x - y * floor(x / y); }\n"
        "#define main sh_main\n");
    const char* p = body;
    while (*p) {
        if (isalpha((unsigned char)*p) || *p == '_') {
            const char* id = p;
            while (isalnum((unsigned char)*p) || *p == '_') p++;
            size_t len = (size_t)(p - id);
            // u_p0..u_p8 are macros already — leave untouched
            if (len == 2 && id[0] == 'u' && id[1] == '_') { SH_EMIT("%.*s", (int)len, id); continue; }
            if (len == 4 && !strncmp(id, "vec2", 4)) { SH_EMIT("float2"); continue; }
            if (len == 4 && !strncmp(id, "vec3", 4)) { SH_EMIT("float3"); continue; }
            if (len == 4 && !strncmp(id, "vec4", 4)) { SH_EMIT("float4"); continue; }
            if (len == 4 && !strncmp(id, "mat2", 4)) { SH_EMIT("float2x2"); continue; }
            if (len == 4 && !strncmp(id, "mat3", 4)) { SH_EMIT("float3x3"); continue; }
            if (len == 4 && !strncmp(id, "mat4", 4)) { SH_EMIT("float4x4"); continue; }
            if (len == 4 && !strncmp(id, "atan", 4)) {
                int two = 0;
                for (int i = 0; i < atan2_n; i++)
                    if (atan2_off[i] == (int)(id - body)) two = 1;
                SH_EMIT("%s", two ? "atan2" : "atan");
                continue;
            }
            SH_EMIT("%.*s", (int)len, id);
            continue;
        }
        if (w - out >= (ptrdiff_t)(cap - 8)) { // never trip on sane input
            free(out);
            return NULL;
        }
        *w++ = *p++;
    }
    SH_EMIT(
        "\n#undef main\n"
        "};\n"
        "fragment csh_fs_out _main(csh_vs_out in [[stage_in]],\n"
        "                          constant csh_uniforms_t& ub [[buffer(1)]]) {\n"
        "    csh_body b;\n"
        "    b.u = &ub;\n"
        "    b.v_uv = in.v_uv;\n"
        "    b.frag_color = float4(0.0);\n"
        "    b.sh_main();\n"
        "    csh_fs_out o;\n"
        "    o.frag_color = b.frag_color;\n"
        "    return o;\n"
        "}\n");
    #undef SH_EMIT
    #undef SH_CSH_ATAN_MAX
    return out;
}
#endif // Metal translation

#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3)
// Prelude the app source is compiled on top of — plain named uniforms
// (sokol's GL backend locates them per glsl_uniforms entry, exactly
// like the sdf-mask shader's u_rect/u_radii/u_mparam).
static char* sh_csh_build_fs(const char* body) {
    static const char* pre =
#if defined(SOKOL_GLCORE)
        "#version 410 core\n"
#else
        "#version 300 es\n"
        "precision highp float;\n"
#endif
        "uniform vec4 u_p0;\n"
        "uniform vec4 u_p1;\n"
        "uniform vec4 u_p2;\n"
        "uniform vec4 u_p3;\n"
        "uniform vec4 u_p4;\n"
        "uniform vec4 u_p5;\n"
        "uniform vec4 u_p6;\n"
        "uniform vec4 u_p7;\n"
        "uniform vec4 u_p8;\n"
        "#define u_res u_p0.xy\n"
        "#define u_time u_p0.z\n"
        "in vec2 v_uv;\n"
        "layout(location = 0) out vec4 frag_color;\n"
        "#define main sh_main\n"; // wrapper main() comes after the body
    static const char* post =
        "\n#undef main\n" // newline first: the body may not end with one
        "void main() {\n"
        "    sh_main();\n"
        // varyings are unknowable at compile time — no driver can fold
        // this branch away, unlike a condition on frag_color's alpha
        "    if (v_uv.x < -1.0) frag_color = frag_color + u_p0 +\n"
        "        u_p1 + u_p2 + u_p3 + u_p4 + u_p5 + u_p6 + u_p7 + u_p8;\n"
        "}\n";
    size_t n = strlen(pre) + strlen(body) + strlen(post) + 2;
    char* src = (char*)malloc(n);
    if (!src) return NULL;
    snprintf(src, n, "%s%s%s", pre, body, post);
    return src;
}

// Render thread: compile + create the pipeline for a slot (once).
static void sh_csh_materialize(sh_csh_t* c) {
    if (c->state) return;
    if (!sh_gl_ok()) return; // retry next frame
    char* fs = sh_csh_build_fs(c->body);
    if (!fs) { c->state = -1; return; }
    if (getenv("SH_CSH_DEBUG")) {
        fprintf(stderr, "[csh] fs source (%d bytes):\n%s\n",
                (int)strlen(fs), fs);
    }
    static const char* vs =
#if defined(SOKOL_GLCORE)
        "#version 410 core\n"
#else
        "#version 300 es\n"
        "precision highp float;\n"
#endif
        "layout(location = 0) in vec2 position;\n"
        "layout(location = 1) in vec2 texcoord0;\n"
        "uniform mat4 u_mvp;\n"
        "out vec2 v_uv;\n"
        "void main() {\n"
        "    v_uv = texcoord0;\n"
        "    gl_Position = u_mvp * vec4(position, 0.0, 1.0);\n"
        "}\n";
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    sd.attrs[0].glsl_name = "position";
    sd.attrs[0].base_type = SG_SHADERATTRBASETYPE_FLOAT;
    sd.attrs[1].glsl_name = "texcoord0";
    sd.attrs[1].base_type = SG_SHADERATTRBASETYPE_FLOAT;
    sd.vertex_func.source = vs;
    sd.fragment_func.source = fs;
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].glsl_uniforms[0].glsl_name = "u_mvp";
    sd.uniform_blocks[0].glsl_uniforms[0].type = SG_UNIFORMTYPE_MAT4;
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_FRAGMENT;
    // Dense registration of all 9 vec4s (offsets 0..144): sokol's GL
    // backend walks glsl_uniforms[] until the first INVALID entry, so
    // holes would silently truncate the block — and array_count has no
    // default. Unused-name warnings don't exist anyway: sh_csh_build_fs
    // wraps main() with a keep-alive read of u_p0..u_p8, so the GLSL
    // compiler never strips any of them.
    sd.uniform_blocks[1].size = SH_CSH_UFLOATS * 4;
    for (int i = 0; i < 9; i++) {
        char name[8];
        snprintf(name, sizeof name, "u_p%d", i);
        sd.uniform_blocks[1].glsl_uniforms[i].glsl_name =
            sh_csh_strdup(name); // lives as long as the shader
        sd.uniform_blocks[1].glsl_uniforms[i].type = SG_UNIFORMTYPE_FLOAT4;
        sd.uniform_blocks[1].glsl_uniforms[i].array_count = 1;
    }
    c->usize = SH_CSH_UFLOATS * 4;
    sd.label = "egui-cr-csh-shader";
    c->shd = sg_make_shader(&sd);
    free(fs);
    if (c->shd.id == 0) { c->state = -1; return; }
    sg_swapchain sc = sglue_swapchain();
    sg_pipeline_desc pd;
    memset(&pd, 0, sizeof pd);
    pd.shader = c->shd;
    pd.layout.buffers[0].stride = 16;
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2;
    pd.layout.attrs[1].format = SG_VERTEXFORMAT_FLOAT2;
    pd.layout.attrs[1].offset = 8;
    pd.index_type = SG_INDEXTYPE_NONE;
    pd.sample_count = sc.sample_count;
    pd.depth.pixel_format = sc.depth_format;
    pd.colors[0].pixel_format = sc.color_format;
    pd.colors[0].blend.enabled = true;
    pd.colors[0].blend.src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA;
    pd.colors[0].blend.dst_factor_rgb =
        SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.colors[0].blend.src_factor_alpha = SG_BLENDFACTOR_ONE;
    pd.colors[0].blend.dst_factor_alpha =
        SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.label = "egui-cr-csh-pipeline";
    c->pip = sg_make_pipeline(&pd);
    c->state = c->pip.id ? 1 : -1;
}
#endif // GL runtime shaders

// Fixed MSL vertex twin of the GL csh vertex shader: the unit quad
// placed by the same ortho mvp the video quads use. Entry "_main" —
// sokol's Metal default (see _sg_shader_desc_defaults), same as the
// SDF/video MSL twins.
#if defined(SOKOL_METAL)
static const char SH_CSH_VS_MTL[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct csh_vs_t { float4x4 u_mvp; };\n"
    "struct csh_vs_in {\n"
    "    float2 position  [[attribute(0)]];\n"
    "    float2 texcoord0 [[attribute(1)]];\n"
    "};\n"
    "struct csh_vs_out {\n"
    "    float4 pos [[position]];\n"
    "    float2 v_uv;\n"
    "};\n"
    "vertex csh_vs_out _main(csh_vs_in in [[stage_in]],\n"
    "                        constant csh_vs_t& um [[buffer(0)]]) {\n"
    "    csh_vs_out o;\n"
    "    o.v_uv = in.texcoord0;\n"
    "    o.pos = um.u_mvp * float4(in.position, 0.0, 1.0);\n"
    "    return o;\n"
    "}\n";

// Render thread (Metal): translate + runtime-compile the slot, the
// SDF twins' route. Formats come from sglue_environment() — NOT
// sglue_swapchain(): this runs mid-frame, a second swapchain acquire
// asserts (see the SDF section). The bind layout mirrors the GL twin's
// sg_apply_uniforms(0/1) pair in sh_draw_csh: VS mvp at buffer(0), the
// FS uniform block at buffer(1).
static void sh_csh_materialize(sh_csh_t* c) {
    if (c->state) return;
    char* fs = sh_csh_glsl_to_msl(c->body);
    if (!fs) { c->state = -1; return; }
    if (getenv("SH_CSH_DEBUG")) {
        fprintf(stderr, "[csh] MSL source (%d bytes):\n%s\n",
                (int)strlen(fs), fs);
    }
    sg_shader_desc sd;
    memset(&sd, 0, sizeof sd);
    sd.uniform_blocks[0].stage = SG_SHADERSTAGE_VERTEX;
    sd.uniform_blocks[0].size = 64;
    sd.uniform_blocks[0].msl_buffer_n = 0;
    sd.uniform_blocks[1].stage = SG_SHADERSTAGE_FRAGMENT;
    sd.uniform_blocks[1].size = SH_CSH_UFLOATS * 4;
    sd.uniform_blocks[1].msl_buffer_n = 1;
    sd.vertex_func.source = SH_CSH_VS_MTL;
    sd.fragment_func.source = fs;
    sd.label = "egui-cr-csh-shader";
    c->shd = sg_make_shader(&sd);
    free(fs);
    if (c->shd.id == 0) { c->state = -1; return; }
    c->usize = SH_CSH_UFLOATS * 4;
    sg_environment env = sglue_environment();
    sg_pipeline_desc pd;
    memset(&pd, 0, sizeof pd);
    pd.shader = c->shd;
    pd.layout.buffers[0].stride = 16;
    pd.layout.attrs[0].format = SG_VERTEXFORMAT_FLOAT2;
    pd.layout.attrs[1].format = SG_VERTEXFORMAT_FLOAT2;
    pd.layout.attrs[1].offset = 8;
    pd.index_type = SG_INDEXTYPE_NONE;
    pd.sample_count = env.defaults.sample_count;
    pd.depth.pixel_format = env.defaults.depth_format;
    pd.colors[0].pixel_format = env.defaults.color_format;
    pd.colors[0].blend.enabled = true;
    pd.colors[0].blend.src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA;
    pd.colors[0].blend.dst_factor_rgb =
        SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.colors[0].blend.src_factor_alpha = SG_BLENDFACTOR_ONE;
    pd.colors[0].blend.dst_factor_alpha =
        SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    pd.label = "egui-cr-csh-pipeline";
    c->pip = sg_make_pipeline(&pd);
    c->state = c->pip.id ? 1 : -1;
}
#endif // Metal materialize

// Vulkan and friends: no runtime shader compilation — create answers
// 0, so nothing is ever stashed or drawn; the stub keeps the seam's
// common draw path compilable (GL/Metal define their own above).
#if !defined(SOKOL_GLCORE) && !defined(SOKOL_GLES3) && !defined(SOKOL_METAL)
static void sh_csh_materialize(sh_csh_t* c) { (void)c; }
#endif

static void sh_csh_quad_ensure(void) {
    if (g_csh_quad.id) return;
    // unit quad, two CCW triangles over the unit square; uv mirrors pos
    // (the rect placement happens in the mvp, not here)
    struct { float pos[2], uv[2]; } q[6] = {
        {{0.0f, 0.0f}, {0.0f, 0.0f}},
        {{1.0f, 0.0f}, {1.0f, 0.0f}},
        {{0.0f, 1.0f}, {0.0f, 1.0f}},
        {{0.0f, 1.0f}, {0.0f, 1.0f}},
        {{1.0f, 1.0f}, {1.0f, 1.0f}},
        {{1.0f, 0.0f}, {1.0f, 0.0f}},
    };
    g_csh_quad = sg_make_buffer(&(sg_buffer_desc){
        .size = sizeof q,
        .usage = {.vertex_buffer = true, .immutable = true},
        .data = {.ptr = q, .size = sizeof q},
        .label = "egui-cr-csh-quad",
    });
}

// Stash one custom-shader quad at the current sgl layer (see
// sh_clip_stash). Geometry/clip in POINTS; uniforms are 36 floats —
// copied into the frame arena on the direct path (`copy`), or ride the
// packet op stream until the replay's draw phase (copy=0).
static void sh_csh_stash(int apply_clip, float x, float y, float w,
                         float h, float cx, float cy, float cw,
                         float ch, uint32_t id, const float* u,
                         int copy) {
    if (!sh_csh_get(id)) return;
    if (g_sdf_segs_n >= SH_SDF_MAX_SEGS) return; // drop, keep drawing
    const float* src = u;
    if (copy) {
        int need = g_csh_arena_n + SH_CSH_UFLOATS;
        if (need > g_csh_arena_cap) {
            int ncap = g_csh_arena_cap ? g_csh_arena_cap : 256;
            while (ncap < need) ncap *= 2;
            float* na = (float*)realloc(g_csh_arena,
                                        (size_t)ncap * sizeof(float));
            if (!na) return;
            g_csh_arena = na;
            g_csh_arena_cap = ncap;
        }
        src = g_csh_arena + g_csh_arena_n;
        memcpy((void*)src, u, SH_CSH_UFLOATS * sizeof(float));
        g_csh_arena_n += SH_CSH_UFLOATS;
    }
    sh_sdf_seg_t* s = &g_sdf_segs[g_sdf_segs_n++];
    memset(s, 0, sizeof *s);
    sh_seg_save_scissor(s);
    s->layer = g_sdf_layer;
    s->apply_clip = apply_clip;
    s->kind = 5; // custom shader quad
    s->cx = cx; s->cy = cy; s->cw = cw; s->ch = ch;
    s->rtl = x; s->rtr = y; s->rbr = w; s->rbl = h;
    s->view = id;
    s->inst = src;
    sgl_layer(++g_sdf_layer);
}

// Draw one stashed custom-shader quad (draw phase, render thread).
// Geometry in POINTS — the same ortho the video quad places itself
// with. Backend-common: materialize compiles per backend (GL runtime
// GLSL / Metal runtime MSL — the translation twin above).
static void sh_draw_csh(const sh_sdf_seg_t* s, float w_pts, float h_pts) {
    sh_csh_t* c = sh_csh_get(s->view);
    if (!c) return;
    if (w_pts <= 0.0f || h_pts <= 0.0f) return;
    sh_csh_materialize(c);
    sh_csh_quad_ensure();
    if (c->state != 1 || !g_csh_quad.id) return;
    float ppp = (float)g_fb_w / w_pts;
    if (s->apply_clip) {
        float cx = s->cx * ppp, cy = s->cy * ppp;
        float cw = s->cw * ppp, ch = s->ch * ppp;
        if (!(cw >= 0.0f && ch >= 0.0f &&
              cw <= (float)g_fb_w && ch <= (float)g_fb_h)) {
            cx = 0.0f; cy = 0.0f;
            cw = (float)g_fb_w; ch = (float)g_fb_h;
        }
        sg_apply_scissor_rectf(cx, cy, cw, ch, true);
    }
    // quad: unit corners (buffer), placed by the mvp: points→clip ortho
    // scaled onto the rect — the video quad's exact math
    float x = s->rtl, y = s->rtr, rw = s->rbr, rh = s->rbl;
    float mvp[16];
    memset(mvp, 0, sizeof mvp);
    mvp[0] = 2.0f * rw / w_pts;
    mvp[5] = -2.0f * rh / h_pts;
    mvp[10] = -1.0f;
    mvp[12] = 2.0f * x / w_pts - 1.0f;
    mvp[13] = 1.0f - 2.0f * y / h_pts;
    mvp[15] = 1.0f;
    sg_range u0 = {.ptr = mvp, .size = sizeof mvp};
    sg_range u1 = {.ptr = (void*)s->inst,
                   .size = (size_t)(c->usize > 0 ? c->usize
                                                 : SH_CSH_UFLOATS * 4)};
    sg_bindings b;
    memset(&b, 0, sizeof b);
    b.vertex_buffers[0] = g_csh_quad;
    sg_apply_pipeline(c->pip);
    sg_apply_uniforms(0, &u0);
    sg_apply_uniforms(1, &u1);
    sg_apply_bindings(&b);
    sg_draw(0, 6, 1);
}

// Register a custom fragment shader (A thread). `body` is a complete
// GLSL unit on top of the prelude (see the section comment). Returns a
// shader id (0 = failure / unsupported backend).
uint32_t egui_cr_shader_create(const char* body) {
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3) || defined(SOKOL_METAL)
    if (!body || !*body) return 0;
    SH_LAZY_LOCK();
    uint32_t id = 0;
    for (int i = 0; i < SH_CSH_MAX; i++) {
        if (!g_csh[i].body) {
            g_csh[i].body = sh_csh_strdup(body);
            if (g_csh[i].body) {
                g_csh[i].state = 0;
                id = (uint32_t)(i + 1);
            }
            break;
        }
    }
    SH_LAZY_UNLOCK();
    return id;
#else
    (void)body;
    return 0;
#endif
}

// Release a shader (post-pass like video destroy): the slot is drained
// on the render thread's next frame start (sh_sdf_reset), after any
// frame still drawing it has presented.
void egui_cr_shader_destroy(uint32_t id) {
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3) || defined(SOKOL_METAL)
    SH_LAZY_LOCK();
    if (sh_csh_get(id)) {
        int seen = 0;
        for (int i = 0; i < g_csh_dead_n; i++)
            if (g_csh_dead[i] == id) seen = 1;
        if (!seen && g_csh_dead_n < SH_CSH_MAX) g_csh_dead[g_csh_dead_n++] = id;
    }
    SH_LAZY_UNLOCK();
#endif
}

// Paint one quad of a registered shader (A thread; points, like every
// painter op). Rect/clip semantics match the video quad: 0×0 clip =
// ambient (full pass).
void egui_cr_shader_quad(uint32_t id, float x, float y, float w, float h,
                         float cx, float cy, float cw, float ch,
                         const float* u, int ucount) {
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3) || defined(SOKOL_METAL)
    if (!sh_csh_get(id)) return;
    float u36[SH_CSH_UFLOATS];
    memset(u36, 0, sizeof u36);
    if (u && ucount > 0) {
        int n = ucount < SH_CSH_UFLOATS ? ucount : SH_CSH_UFLOATS;
        memcpy(u36, u, (size_t)n * sizeof(float));
    }
    if (!sh_run_direct()) {
        egui_cr_pkt_shader(id, x, y, w, h, cx, cy, cw, ch, u36, ucount);
        return;
    }
    sh_csh_stash(1, x, y, w, h, cx, cy, cw, ch, id, u36, 1);
#endif
}


// Draw one mask/unmask instance: the SDF rounded-rect quad with the
// color mask off and stencil REPLACE — the bracket the content
// pipelines test against. The unmask (radii 0) clears the whole bbox.
// The shape rides uniforms (sg_apply_uniforms has no per-frame limit),
// so unlike sh_draw_sdf this consumes no instance-buffer ring slot —
// a CSS frame can bracket dozens of rounded clips.
static void sh_draw_seg_mask(const sh_sdf_seg_t* s, float w_pts,
                             float h_pts) {
    sh_sdf_ensure();
    if (g_mask_state <= 0) return;
    if (w_pts <= 0.0f || h_pts <= 0.0f) return;
    if (s->cw <= 0.0f || s->ch <= 0.0f) return;
    float ppp = s->ppp;
    struct {
        float rect[4];   // center.xy, half.xy (points)
        float radii[4];  // corner radii (points)
        float mparam[4]; // shape half xy, -, ppp
    } u;
    u.rect[0] = (s->cx + s->cw / 2.0f) / ppp;
    u.rect[1] = (s->cy + s->ch / 2.0f) / ppp;
    u.rect[2] = s->cw / 2.0f / ppp;
    u.rect[3] = s->ch / 2.0f / ppp;
    u.radii[0] = s->rtl; u.radii[1] = s->rtr;
    u.radii[2] = s->rbr; u.radii[3] = s->rbl;
    u.mparam[0] = u.rect[2]; // shape half == quad half (no margin wanted)
    u.mparam[1] = u.rect[3];
    u.mparam[2] = 0.0f;
    u.mparam[3] = ppp;       // ext: ppp for the AA band
    if (s->apply_clip)
        sg_apply_scissor_rectf(s->cx, s->cy, s->cw, s->ch, true);
    sg_apply_pipeline(s->kind == 1 ? g_sdf_mask_pip : g_sdf_unmask_pip);
    float mvp[16];
    memset(mvp, 0, sizeof mvp);
    mvp[0] = 2.0f / w_pts;
    mvp[5] = -2.0f / h_pts;
    mvp[10] = -1.0f;
    mvp[12] = -1.0f;
    mvp[13] = 1.0f;
    mvp[15] = 1.0f;
    sg_range ur = {.ptr = mvp, .size = sizeof mvp};
    sg_apply_uniforms(0, &ur);
    sg_range ur1 = {.ptr = &u, .size = sizeof u};
    sg_apply_uniforms(1, &ur1);
    sg_bindings b;
    memset(&b, 0, sizeof b);
    b.vertex_buffers[0] = g_sdf_quad;
    sg_apply_bindings(&b);
    sg_draw(0, 6, 1);
}

// EGUI_DRAW_STATS=1: draw calls per frame, averaged over a second —
// the number to compare with Raven's benchmark ("N draw call(s)").
// sgl_num_commands() counts the sgl buffer's draw commands (a state
// change closes one command and opens the next — the count IS the
// draw-call count); stashed SDF batches are one instanced draw each.
static void sh_draw_stats(int sdf_draws) {
    static int on = -1, frames, acc, acc_sdf;
    if (on < 0) on = getenv("EGUI_DRAW_STATS") ? 1 : 0;
    if (!on) return;
    acc += sgl_num_commands();
    acc_sdf += sdf_draws;
    if (++frames == 60) {
        fprintf(stderr, "[draws] sgl=%d/frame sdf=%d/frame total=%d\n",
                acc / 60, acc_sdf / 60, (acc + acc_sdf) / 60);
        frames = acc = acc_sdf = 0;
    }
}

// Draw phase: walk the layers in order, interleaving the stashed raw
// batches. Replaces the frame's final sgl_draw() whenever any batch was
// recorded (plain sgl_draw() would only draw layer 0).
static void sh_sdf_frame(float w_pts, float h_pts) {
    // Resolve the SDF state on EVERY frame, even ones with nothing
    // stashed: sh_stencil_ok() gates the rounded-clip bracket on it,
    // and the render thread is the only place the pipelines can be
    // created — without this a first frame without segments would
    // leave g_sdf_state at 0 forever and GL would never clip.
    sh_sdf_ensure();
    if (getenv("EGUI_CLIP_DEBUG")) {
        static int frames_seen = 0;
        // print the first 5 frames: frame 1 is pre-resolve, later ones
        // must show mask_state=1 (the ensure above just ran)
        if (frames_seen < 5) {
            fprintf(stderr,
                    "[clip/frame %d] stencil_ok=%d mask_state=%d sdf_state=%d segs=%d\n",
                    frames_seen, (int)sh_stencil_ok(), (int)g_mask_state,
                    (int)g_sdf_state, g_sdf_segs_n);
        }
        frames_seen++;
    }
    // g_sdf_layer > 0 without stashed batches = the bench overlay's
    // layer (sh_bench_overlay) — the layer walk below must still run,
    // plain sgl_draw() would only draw layer 0.
    if (g_sdf_segs_n == 0 && g_sdf_layer == 0) {
        sgl_draw();
        sh_draw_stats(0);
        return;
    }
    sh_sdf_ensure();
    g_sdf_drawn = 0;
    if (getenv("EGUI_CLIP_DEBUG")) {
        static int vframes = 0;
        int has_video = 0;
        for (int i = 0; i < g_sdf_segs_n; i++)
            if (g_sdf_segs[i].kind == 3) has_video = 1;
        if (has_video && vframes < 3) {
            vframes++;
            fprintf(stderr, "[walk] layers=%d segs=%d w=%.0f h=%.0f\n",
                    g_sdf_layer, g_sdf_segs_n, w_pts, h_pts);
            for (int i = 0; i < g_sdf_segs_n; i++) {
                const sh_sdf_seg_t* s = &g_sdf_segs[i];
                fprintf(stderr, "  seg%d layer=%d kind=%d clip=(%.0f,%.0f %.0fx%.0f) apply=%d count=%d\n",
                        i, s->layer, s->kind, s->cx, s->cy, s->cw, s->ch,
                        s->apply_clip, s->count);
            }
        }
    }
    // Only kind-0 batches consume append capacity (mask edges ride
    // uniforms); the ring grows lazily in sh_draw_sdf when every slot
    // is full — no per-frame precount needed under sg_append_buffer.
    for (int l = 0; l <= g_sdf_layer; l++) {
        sgl_draw_layer(l);
        for (int i = 0; i < g_sdf_segs_n; i++) {
            const sh_sdf_seg_t* s = &g_sdf_segs[i];
            if (s->layer != l) continue;
#if defined(SH_VIDEO)
            if (s->kind == 3) {
                sh_draw_video(s, w_pts, h_pts);
                sh_seg_restore_scissor(s);
                continue;
            }
#endif
#if !defined(SOKOL_VULKAN)
            if (s->kind == 4) {
                sh_draw_blur(s, w_pts, h_pts);
                sh_seg_restore_scissor(s);
                continue;
            }
#endif
            if (s->kind == 5) {
                sh_draw_csh(s, w_pts, h_pts);
                sh_seg_restore_scissor(s);
                continue;
            }
            if (s->kind) {
                sh_draw_seg_mask(s, w_pts, h_pts);
            } else {
                sh_draw_sdf(s->apply_clip, s->cx, s->cy, s->cw, s->ch,
                            s->inst, s->count, w_pts, h_pts, s->stencil,
                            s->view);
                g_sdf_drawn++;
            }
            sh_seg_restore_scissor(s);
        }
    }
    g_sdf_segs_n = 0; // the arena rides until the next reset
    sh_draw_stats(g_sdf_drawn);
}

// --- rounded content clip (border-radius bracket) ------------------------
//
// Engine-level rounded clipping: a subtree under a rounded clip draws
// with stencil-testing pipelines, bracketed by a mask (the SDF rounded
// rect writing stencil=1) and an unmask (bbox, stencil=0). Called by
// the Sokol driver at rounded-clip group boundaries in the command
// stream. POINTS geometry: x..h in framebuffer px, radii in points,
// `ppp` px/point. Without a stencil attachment (transparent window) or
// SDF mask pipelines (Vulkan: no runtime GLSL for the mask shader) the
// calls are no-ops and content falls back to the plain rect scissor
// (sh_stencil_ok gates both sides — A-side emission and replay).

void egui_cr_clip_mask(float x, float y, float w, float h,
                       float rtl, float rtr, float rbr, float rbl,
                       float ppp) {
    static int dbg = -1;
    if (dbg < 0) {
        dbg = getenv("EGUI_CLIP_DEBUG") ? 1 : 0;
        if (dbg) {
            // No glGetIntegerv here: the first bracket may open on a
            // fiber without the GL context current (the packet-emission
            // thread) — a contextless GL query segfaults. sh_stencil_ok
            // and the swapchain format are plain sokol state, safe from
            // any thread; the mask pipeline state tells the story.
            fprintf(stderr, "[clip] stencil_ok=%d depth_fmt=%d mask_state=%d\n",
                    (int)sh_stencil_ok(), (int)sapp_depth_format(),
                    (int)g_mask_state);
        }
    }
    if (w <= 0.0f || h <= 0.0f) return;
    if (!sh_run_direct()) {
        // Emit UNCONDITIONALLY: the packet REPLAY gates each op on its
        // own sh_stencil_ok() (render thread, which resolves the SDF
        // pipelines every frame — see sh_sdf_frame). Gating HERE baked
        // the FIRST packet before the render thread had compiled the
        // mask (g_sdf_state still 0): the op never entered the stream,
        // and idle replays of that packet showed the rect-scissor
        // fallback until input minted a fresh, masked packet.
        egui_cr_pkt_clip_mask(x, y, w, h, rtl, rtr, rbr, rbl, ppp);
        g_clip_on = 1; // A-side: picks the sdf batch twin below
        return;
    }
    // Direct path: resolve the lazy SDF state NOW so the very first
    // frame clips too (nothing else may have ensured it yet).
    sh_sdf_ensure();
    if (!sh_stencil_ok()) return;
    sh_clip_stash(1, 1, x, y, w, h, rtl, rtr, rbr, rbl, ppp);
    g_clip_on = 1;
    sh_clip_base_pip(1);
}

void egui_cr_clip_unmask(float x, float y, float w, float h, float ppp) {
    // debug: state at bracket END — by now the mask pipelines had every
    // chance to resolve (direct path ensured them in clip_mask; the
    // render thread resolves per frame on the packet path)
    if (getenv("EGUI_CLIP_DEBUG")) {
        static int once = 0;
        if (!once) {
            once = 1;
            fprintf(stderr, "[clip/unmask] stencil_ok=%d depth_fmt=%d mask_state=%d direct=%d\n",
                    (int)sh_stencil_ok(), (int)sapp_depth_format(),
                    (int)g_mask_state, (int)sh_run_direct());
        }
    }
    if (w <= 0.0f || h <= 0.0f) return;
    if (!sh_run_direct()) {
        // Same unconditional emit — a gated unmask would leave a
        // bracket stuck open in the replay's local clip_on.
        egui_cr_pkt_clip_unmask(x, y, w, h, ppp);
        g_clip_on = 0;
        return;
    }
    sh_clip_stash(2, 1, x, y, w, h, 0.0f, 0.0f, 0.0f, 0.0f, ppp);
    g_clip_on = 0;
    sh_clip_base_pip(0);
}

// --- textures -------------------------------------------------------------

static sg_sampler g_linear_sampler;
static void sh_sampler_ensure(void) {
    if (g_linear_sampler.id) return;
    SH_LAZY_LOCK();
    if (!g_linear_sampler.id && sh_gl_ok()) {
        g_linear_sampler = sg_make_sampler(&(sg_sampler_desc){
            .min_filter = SG_FILTER_LINEAR, .mag_filter = SG_FILTER_LINEAR });
    }
    SH_LAZY_UNLOCK();
}
// Point-sampled twin for pixel-art surfaces (the Paint canvas): created
// lazily by egui_cr_sgl_texture_nearest.
static sg_sampler g_nearest_sampler;

// view-id → image registry for textures that outlive their upload:
// immutable (make_texture) so they can be destroyed, and stream
// (make_stream_texture) so they can be updated in place. Fixed-size is
// fine — apps hold a handful of textures (a video surface, a photo),
// not thousands.
#define EGUI_CR_MAX_TEXTURES 256
static struct {
    uint32_t view_id;
    sg_image img;
    bool stream;
} g_textures[EGUI_CR_MAX_TEXTURES];
static int g_texture_count = 0;

static int sh_texture_slot(uint32_t view_id) {
    for (int i = 0; i < g_texture_count; i++) {
        if (g_textures[i].view_id == view_id) return i;
    }
    return -1;
}

// Upload immutable RGBA8 data as a 2D texture; returns a texture id
// (0 on failure) — an sg_view id on the legacy path, a shim id on the
// detached path (resolved through the render thread's texture table).
// The sampler is created once and shared.
uint32_t egui_cr_make_texture(int w, int h, const void* rgba8) {
    if (g_sg_down) return 0;

    if (!sh_run_direct()) return sh_tex_make_detached(w, h, rgba8, 0, 0);
    if (!sh_gl_ok()) return 0; // nil-context mid-frame — see sh_gl_ok
    if (!g_linear_sampler.id) {
        g_linear_sampler = sg_make_sampler(&(sg_sampler_desc){
            .min_filter = SG_FILTER_LINEAR,
            .mag_filter = SG_FILTER_LINEAR,
        });
    }
    sg_image img = sg_make_image(&(sg_image_desc){
        .type = SG_IMAGETYPE_2D,
        .width = w,
        .height = h,
        .usage = {.immutable = true},
        .data = {.mip_levels[0] = {.ptr = rgba8, .size = (size_t)w * h * 4}},
    });
    if (img.id == 0) return 0;
    sg_view view = sg_make_view(&(sg_view_desc){
        .texture = {.image = img},
    });
    if (view.id == 0) return 0;
    if (g_texture_count < EGUI_CR_MAX_TEXTURES) {
        g_textures[g_texture_count].view_id = (uint32_t)view.id;
        g_textures[g_texture_count].img = img;
        g_textures[g_texture_count].stream = false;
        g_texture_count++;
    }
    return view.id;
}

// Create an EMPTY updatable RGBA8 texture (SG_USAGE_STREAM) for pixels
// that change every frame — decoded video, camera frames. Stream images
// cannot be created with initial data (sokol validation:
// WRITABLE_NO_DATA), so create empty and upload via update_texture.
uint32_t egui_cr_make_stream_texture(int w, int h) {
    if (g_sg_down) return 0;

    if (w <= 0 || h <= 0) return 0;
    if (!sh_run_direct()) return sh_tex_make_detached(w, h, NULL, 1, 0);
    if (!sh_gl_ok()) return 0; // nil-context mid-frame — see sh_gl_ok
    if (g_texture_count >= EGUI_CR_MAX_TEXTURES) return 0;
    sg_image img = sg_make_image(&(sg_image_desc){
        .type = SG_IMAGETYPE_2D,
        .width = w,
        .height = h,
        .pixel_format = SG_PIXELFORMAT_RGBA8,
        .usage = {.dynamic_update = true},
        .label = "egui-cr-stream-texture",
    });
    if (img.id == 0) return 0;
    sg_view view = sg_make_view(&(sg_view_desc){
        .texture = {.image = img},
        .label = "egui-cr-stream-texture-view",
    });
    if (view.id == 0) return 0;
    g_textures[g_texture_count].view_id = (uint32_t)view.id;
    g_textures[g_texture_count].img = img;
    g_textures[g_texture_count].stream = true;
    g_texture_count++;
    return (uint32_t)view.id;
}

// Push fresh RGBA8 pixels into a stream texture (same size as created).
void egui_cr_update_texture(uint32_t view_id, int w, int h, const void* rgba8) {
    if (g_sg_down) return;

    if (!sh_run_direct()) {
        // stream=1: a stream feed repaints the SAME image every frame —
        // it must never park in the defer FIFO (sh_rt_frame), where it
        // would double-update against the next packet's op and trip
        // sokol's VALIDATE_UPDIMG_ONCE abort. Deferring it is pointless
        // anyway: the next frame's pixels supersede it.
        if (view_id) sh_texop_queue(SH_TEX_UPDATE, view_id, w, h, 1, rgba8,
                                    (size_t)w * h * 4, 0);
        return;
    }
    if (!sh_gl_ok()) return; // nil-context mid-frame — see sh_gl_ok
    int slot = sh_texture_slot(view_id);
    if (slot < 0 || !g_textures[slot].stream) return;
    sg_image_data data;
    memset(&data, 0, sizeof(data));
    data.mip_levels[0].ptr = rgba8;
    data.mip_levels[0].size = (size_t)w * h * 4;
    sg_update_image(g_textures[slot].img, &data);
    // Same GL state-cache caveat as the glyph-atlas update path: the
    // sokol GL backend rebinds textures behind the cache's back while
    // uploading, so reset it or the next draw samples a stale slot.
    // Unlike atlases this runs every video frame, but sg_reset_state_cache
    // only clears the cache (the next apply_bindings re-sets GL state),
    // which is cheap next to a full-frame upload.
    sg_reset_state_cache();
}

// Destroy a texture created by make_texture or make_stream_texture.
void egui_cr_destroy_texture(uint32_t view_id) {
    if (g_sg_down) return;

    if (!sh_run_direct()) {
        if (view_id) sh_texop_queue(SH_TEX_DESTROY, view_id, 0, 0, 0, NULL, 0, 0);
        return;
    }
    int slot = sh_texture_slot(view_id);
    if (slot < 0) return;
    sg_destroy_view((sg_view){.id = view_id});
    sg_destroy_image(g_textures[slot].img);
    g_textures[slot] = g_textures[g_texture_count - 1];
    g_texture_count--;
}

// Bind a texture for the following begin/end block (must be called
// OUTSIDE begin/end — sokol_gl asserts !ctx->in_begin). Texturing must
// then be enabled separately; disable it afterwards so later untextured
// geometry falls back to the internal white texture.
void egui_cr_sgl_texture(uint32_t view_id) {
    if (!sh_run_direct()) { egui_cr_pkt_tex(view_id, 0); return; }
    if (!g_linear_sampler.id) sh_sampler_ensure();
    sg_view view = {.id = view_id};
    sgl_texture(view, g_linear_sampler);
}

// Same bind, point sampling — for canvases whose texels must stay crisp
// under non-integer scaling.
void egui_cr_sgl_texture_nearest(uint32_t view_id) {
    if (!sh_run_direct()) { egui_cr_pkt_tex(view_id, 1); return; }
    if (!g_nearest_sampler.id) {
        SH_LAZY_LOCK();
        if (!g_nearest_sampler.id && sh_gl_ok()) {
            g_nearest_sampler = sg_make_sampler(&(sg_sampler_desc){
                .min_filter = SG_FILTER_NEAREST,
                .mag_filter = SG_FILTER_NEAREST,
            });
        }
        SH_LAZY_UNLOCK();
    }
    sg_view view = {.id = view_id};
    sgl_texture(view, g_nearest_sampler);
}

void egui_cr_sgl_enable_texture(void) {
    if (!sh_run_direct()) { egui_cr_pkt_tex_on(); return; }
    sgl_enable_texture();
}
void egui_cr_sgl_disable_texture(void) {
    if (!sh_run_direct()) { egui_cr_pkt_tex_off(); return; }
    sgl_disable_texture();
}

// --- sgl call wrappers ---------------------------------------------------------
//
// Crystal binds these instead of the raw sokol_gl symbols: on the
// detached path the per-frame setup (viewport/ortho/matrices) is done by
// the replay and everything else becomes packet ops; on the legacy path
// they are pass-throughs.
#if defined(_SAPP_LINUX) || defined(_SAPP_WIN32) || defined(_SAPP_MACOS) || \
    defined(_SAPP_IOS) || defined(_SAPP_ANDROID)
void egui_cr_sgl_viewport(int x, int y, int w, int h, bool origin_top_left) {
    if (!sh_run_direct()) return; // set by the replay
    sgl_viewport(x, y, w, h, origin_top_left);
}
void egui_cr_sgl_matrix_mode_projection(void) {
    if (!sh_run_direct()) return;
    sgl_matrix_mode_projection();
}
void egui_cr_sgl_matrix_mode_modelview(void) {
    if (!sh_run_direct()) return;
    sgl_matrix_mode_modelview();
}
void egui_cr_sgl_load_identity(void) {
    if (!sh_run_direct()) return;
    sgl_load_identity();
}
void egui_cr_sgl_ortho(float l, float r, float b, float t, float n, float f) {
    if (!sh_run_direct()) return;
    sgl_ortho(l, r, b, t, n, f);
}
void egui_cr_sgl_scissor_rectf(float x, float y, float w, float h,
                               bool origin_top_left) {
    if (!sh_run_direct()) { egui_cr_pkt_scissor(x, y, w, h); return; }
    sh_sgl_scissor(x, y, w, h, origin_top_left);
}
void egui_cr_sgl_begin_quads(void) {
    if (!sh_run_direct()) { egui_cr_pkt_begin_quads(); return; }
    sgl_begin_quads();
}
void egui_cr_sgl_end(void) {
    if (!sh_run_direct()) { egui_cr_pkt_end_quads(); return; }
    sgl_end();
}
void egui_cr_sgl_v2f_c4b(float x, float y, unsigned char r, unsigned char g,
                         unsigned char b, unsigned char a) {
    if (!sh_run_direct()) { egui_cr_pkt_v(x, y, r, g, b, a); return; }
    sgl_v2f_c4b(x, y, r, g, b, a);
}
void egui_cr_sgl_v2f_t2f_c4b(float x, float y, float u, float v,
                             unsigned char r, unsigned char g,
                             unsigned char b, unsigned char a) {
    if (!sh_run_direct()) { egui_cr_pkt_vt(x, y, u, v, r, g, b, a); return; }
    sgl_v2f_t2f_c4b(x, y, u, v, r, g, b, a);
}
void egui_cr_mesh3d(const float* mvp, bool blend, int prim,
                    int x, int y, int w, int h, int count,
                    const unsigned char* verts) {
    if (!sh_run_direct()) {
        egui_cr_pkt_mesh3d(mvp, blend ? 1 : 0, prim, x, y, w, h, count, verts);
        return;
    }
    sh_draw_mesh3d(mvp, blend ? 1 : 0, prim, x, y, w, h, count, verts,
                   g_fb_w, g_fb_h, g_pkt_ppp);
}
// A 2D affine bracket (see egui_cr_pkt_xform): on the detached path it
// becomes the packet op; directly it pushes sgl's matrix stack and
// loads the modelview.
void egui_cr_xform_push(const float* m) {
    if (!sh_run_direct()) { egui_cr_pkt_xform(m); return; }
    sgl_push_matrix();
    sgl_matrix_mode_modelview();
    sgl_load_matrix(m);
}
void egui_cr_xform_pop(void) {
    if (!sh_run_direct()) { egui_cr_pkt_xform_pop(); return; }
    sgl_pop_matrix();
}
// One SDF rounded-rect batch (EGUI_SDF=1) — see the SDF section above
// for the instance layout. `clip4` is x,y,w,h in FRAMEBUFFER pixels
// (Crystal scales points by ppp); on the replay path it is scaled by
// sx/sy like SH_OP_SCISSOR/SH_OP_MESH3D do.
void egui_cr_sdf_batch(uint32_t view, const float* clip4,
                       const float* instances, int count) {
    if (!sh_run_direct()) {
        egui_cr_pkt_sdf(view, clip4, instances, count, g_clip_on);
        return;
    }
    // Direct path: stash (instance copy into the frame arena) — the
    // batch draws interleaved at end_pass (see sh_sdf_frame). The clip
    // rides each instance now — the seg scissor stays off.
    sh_sdf_stash(0, clip4[0], clip4[1], clip4[2], clip4[3], instances,
                 count, 1, g_clip_on, view);
}

// One text run (paint_text on the Crystal side): the glyph quads ride a
// float slice instead of ~5 wrapper FFI calls per glyph — the render
// side draws them as one sgl bracket (sh_text_run).
void egui_cr_text_quads(uint32_t view_id, const float* v, int count) {
    if (!sh_run_direct()) {
        egui_cr_pkt_text(view_id, v, count, g_clip_on);
        return;
    }
    sh_text_run(view_id, v, count, g_clip_on && sh_stencil_ok());
}

// One tessellated quad bracket (rounded-rect fills, gradient rings,
// strokes): nverts vertices of 6 floats each (x, y, r, g, b, a — the
// color channels float-cast u8) cross the FFI once, instead of one
// wrapper call per vertex (the same trick egui_cr_text_quads applies
// to glyphs; on the packet path it records as one begin/verts/end
// span).
void egui_cr_quad_fan(const float* v, int nverts) {
    if (!sh_run_direct()) {
        egui_cr_pkt_begin_quads();
        for (int i = 0; i < nverts; i++) {
            const float* q = v + i * 6;
            egui_cr_pkt_v(q[0], q[1], (unsigned char)q[2],
                          (unsigned char)q[3], (unsigned char)q[4],
                          (unsigned char)q[5]);
        }
        egui_cr_pkt_end_quads();
        return;
    }
    sgl_begin_quads();
    for (int i = 0; i < nverts; i++) {
        const float* q = v + i * 6;
        sgl_v2f_c4b(q[0], q[1], (unsigned char)q[2], (unsigned char)q[3],
                    (unsigned char)q[4], (unsigned char)q[5]);
    }
    sgl_end();
}
#else /* not a detached platform (macOS): straight pass-throughs */
void egui_cr_sgl_viewport(int x, int y, int w, int h, bool origin_top_left) {
    sgl_viewport(x, y, w, h, origin_top_left);
}
void egui_cr_sgl_matrix_mode_projection(void) { sgl_matrix_mode_projection(); }
void egui_cr_sgl_matrix_mode_modelview(void) { sgl_matrix_mode_modelview(); }
void egui_cr_sgl_load_identity(void) { sgl_load_identity(); }
void egui_cr_sgl_ortho(float l, float r, float b, float t, float n, float f) {
    sgl_ortho(l, r, b, t, n, f);
}
void egui_cr_sgl_scissor_rectf(float x, float y, float w, float h,
                               bool origin_top_left) {
    sh_sgl_scissor(x, y, w, h, origin_top_left);
}
void egui_cr_sgl_begin_quads(void) { sgl_begin_quads(); }
void egui_cr_sgl_end(void) { sgl_end(); }
void egui_cr_sgl_v2f_c4b(float x, float y, unsigned char r, unsigned char g,
                         unsigned char b, unsigned char a) {
    sgl_v2f_c4b(x, y, r, g, b, a);
}
void egui_cr_sgl_v2f_t2f_c4b(float x, float y, float u, float v,
                             unsigned char r, unsigned char g,
                             unsigned char b, unsigned char a) {
    sgl_v2f_t2f_c4b(x, y, u, v, r, g, b, a);
}
void egui_cr_mesh3d(const float* mvp, bool blend, int prim,
                    int x, int y, int w, int h, int count,
                    const unsigned char* verts) {
    sh_draw_mesh3d(mvp, blend ? 1 : 0, prim, x, y, w, h, count, verts,
                   g_fb_w, g_fb_h, g_pkt_ppp);
}
// macOS pass-through: no packet path — the matrix stack is local.
void egui_cr_xform_push(const float* m) {
    sgl_push_matrix();
    sgl_matrix_mode_modelview();
    sgl_load_matrix(m);
}
void egui_cr_xform_pop(void) {
    sgl_pop_matrix();
}
// macOS pass-through: no packet path — stash for the end_pass interleave.
void egui_cr_sdf_batch(uint32_t view, const float* clip4,
                       const float* instances, int count) {
    sh_sdf_stash(0, clip4[0], clip4[1], clip4[2], clip4[3], instances,
                 count, 1, g_clip_on, view);
}

// macOS pass-through: same direct emitter (no packet path exists).
void egui_cr_text_quads(uint32_t view_id, const float* v, int count) {
    sh_text_run(view_id, v, count, g_clip_on && sh_stencil_ok());
}

// macOS pass-through: one direct sgl bracket (see the detached twin
// above for the vertex layout).
void egui_cr_quad_fan(const float* v, int nverts) {
    sgl_begin_quads();
    for (int i = 0; i < nverts; i++) {
        const float* q = v + i * 6;
        sgl_v2f_c4b(q[0], q[1], (unsigned char)q[2], (unsigned char)q[3],
                    (unsigned char)q[4], (unsigned char)q[5]);
    }
    sgl_end();
}

// Pass-through twin of the image-quad bracket (no packet path here).
void egui_cr_image_quad(uint32_t view_id, float x0, float y0, float x1,
                        float y1, float u0, float v0, float u1, float v1,
                        unsigned char r, unsigned char g, unsigned char b,
                        unsigned char a, int nearest) {
    if (nearest) egui_cr_sgl_texture_nearest(view_id);
    else egui_cr_sgl_texture(view_id);
    sgl_enable_texture();
    egui_cr_alpha_pipeline_push();
    sgl_begin_quads();
    sgl_v2f_t2f_c4b(x0, y0, u0, v0, r, g, b, a);
    sgl_v2f_t2f_c4b(x1, y0, u1, v0, r, g, b, a);
    sgl_v2f_t2f_c4b(x1, y1, u1, v1, r, g, b, a);
    sgl_v2f_t2f_c4b(x0, y1, u0, v1, r, g, b, a);
    sgl_end();
    egui_cr_alpha_pipeline_pop();
    sgl_disable_texture();
}
#endif

// Whether this build's backend can run the instanced SDF batch shader:
// GLCore/GLES3 compile runtime GLSL (see sh_sdf_ensure), Metal uses the
// MSL twins (SH_SDF_VS_MTL/SH_SDF_FS_MTL); Vulkan/D3D11/WGPU only get
// the rounded-clip MASK subset. The Crystal emit path keys #sdf_live?
// on this: without it EGUI_SDF=1 on a non-batching backend feeds
// batches sh_draw_sdf drops at draw time (g_sdf_state -1) — the whole
// frame rendered blank. Compile-time answer, no context touched, safe
// from any thread.
int egui_cr_sdf_supported(void) {
#if defined(SOKOL_GLCORE) || defined(SOKOL_GLES3) || defined(SOKOL_METAL)
    return 1;
#else
    return 0;
#endif
}

// In-memory image decode, the C side of the Egui::ImageCodec seam
// (the caller — the Crystal core — owns file/network IO and sniffs
// magic bytes; only the decoding itself lives here). These are the
// ONLY stb_image entry points: nothing decodes from a path anymore.

// Decode an in-memory image (PNG/JPEG/...) into a CPU-side
// straight-alpha RGBA8 buffer — the source for GPU textures
// (via egui_cr_make_texture) and for CustomCursorImage (a GPU texture
// can't be read back). malloc'd, exactly w*h*4 bytes; free with
// egui_cr_mem_free. NULL on failure.
unsigned char* egui_cr_decode_rgba_mem(const unsigned char* bytes, int len, int* w, int* h) {
    int n;
    return stbi_load_from_memory(bytes, len, w, h, &n, 4);
}

// Header-only probe (stbi_info_from_memory): pixel dimensions without
// decoding the pixels — layout-side sizing before/without a decode.
// Returns 1 on success and fills w/h, 0 on failure.
int egui_cr_image_info_mem(const unsigned char* bytes, int len, int* w, int* h) {
    int n;
    return stbi_info_from_memory(bytes, len, w, h, &n);
}

// --- Crystal text stack GPU bits ---------------------------------------------
//
// The sokol_gl default pipeline has NO blending (write mask RGB only), so
// the text quads need their own pipeline — same setup the fontstash backend
// used (sfons): straight alpha blend, swapchain sample count.
// (g_text_pip / g_text_pip_st live with the pipeline block above.)

void egui_cr_atlas_update(uint32_t view_id, int w, int h, const void* rgba8);

void egui_cr_text_pipeline_init(void) {
    sh_ensure_pipelines();
}

// sokol_gl pipeline stack wrappers: sgl_pipeline is a struct, easier to
// keep the struct marshalling here than bind it in Crystal.
void egui_cr_text_pipeline_push(void) {
    if (!sh_run_direct()) { egui_cr_pkt_pipe(2); return; }
    sh_ensure_pipelines();
    sgl_push_pipeline();
    sgl_load_pipeline(g_clip_on && sh_stencil_ok() ? g_text_pip_st
                                                   : g_text_pip);
}

void egui_cr_text_pipeline_pop(void) {
    if (!sh_run_direct()) { egui_cr_pkt_pipe_pop(); return; }
    sgl_pop_pipeline();
}

// Glyph atlas textures: RGBA8, stream-updated whenever Crystal rasterizes
// new glyphs. Per-instance (see below) — one per font backend.

// --- glyph atlases: per-instance --------------------------------------------
//
// Multiple font backends coexist (fontpreview switches the FreeType C /
// Crystal backends live): each atlas_create returns its OWN image+view pair,
// and atlas_update addresses them by view id through a small registry.
// Atlases are destroyed through egui_cr_atlas_destroy (the growing
// atlas re-creates its texture on growth).

#define EGUI_CR_MAX_ATLASES 16
static struct {
    uint32_t view_id;
    sg_image img;
} g_atlases[EGUI_CR_MAX_ATLASES];
static int g_atlas_count = 0;

uint32_t egui_cr_atlas_create(int w, int h, const void* cov) {
    if (g_sg_down) return 0;
#if defined(__ANDROID__)
    // DBG (splash-лаг crash): кто и когда создаёт атлас до/после sg_setup
    __android_log_print(ANDROID_LOG_INFO, "egui_cr_io",
        "DBG atlas_create %dx%d tid=%d ra1=%p", w, h, (int)gettid(),
        __builtin_return_address(1));
#endif

    if (!sh_run_direct()) return sh_tex_make_detached(w, h, cov, 0, 1);
    if (!sh_gl_ok()) return 0; // nil-context mid-frame — see sh_gl_ok
    if (g_atlas_count >= EGUI_CR_MAX_ATLASES) return 0;
    // stream images cannot be created with initial data (sokol validation:
    // WRITABLE_NO_DATA) — create empty, then upload via sg_update_image.
    // Single-channel coverage on R8 backends, white-RGBA elsewhere (see
    // sh_atlas_r8).
    sg_image img = sg_make_image(&(sg_image_desc){
        .width = w,
        .height = h,
        .pixel_format = sh_atlas_r8() ? SG_PIXELFORMAT_R8
                                      : SG_PIXELFORMAT_RGBA8,
        .usage = {.dynamic_update = true},
        .label = "egui-cr-glyph-atlas",
    });
    if (img.id == 0) return 0;
    sg_view view = sg_make_view(&(sg_view_desc){
        .texture = {.image = img},
        .label = "egui-cr-glyph-atlas-view",
    });
    if (view.id == 0) return 0;
    g_atlases[g_atlas_count].view_id = (uint32_t)view.id;
    g_atlases[g_atlas_count].img = img;
    g_atlas_count++;
    egui_cr_atlas_update((uint32_t)view.id, w, h, cov);
    return (uint32_t)view.id;
}

void egui_cr_atlas_update(uint32_t view_id, int w, int h, const void* cov) {
    if (g_sg_down) return;

    if (!sh_run_direct()) {
        if (getenv("EGUI_FRAME_DEBUG"))
            fprintf(stderr, "[tex] A queues atlas update id=%u\n", view_id);
        // the op carries the R8 coverage; the R side expands if this
        // backend runs the RGBA fallback
        sh_texop_queue(SH_TEX_UPDATE, view_id, w, h, 0, cov, (size_t)w * h,
                       1);
        return;
    }
    size_t size;
    void* px = sh_atlas_pixels(w, h, cov, &size);
    if (!px) return;
    if (!sh_gl_ok()) return; // nil-context mid-frame — see sh_gl_ok
    for (int i = 0; i < g_atlas_count; i++) {
        if (g_atlases[i].view_id == view_id) {
            sg_image_data data;
            memset(&data, 0, sizeof(data));
            data.mip_levels[0].ptr = px;
            data.mip_levels[0].size = size;
            sg_update_image(g_atlases[i].img, &data);
            // _sg_gl_update_image rebinds textures on GL unit 0 behind
            // the state cache's back (bind-new → upload → restore-old),
            // which can leave the cache claiming a texture is bound
            // that GL actually swapped — the next apply_bindings then
            // skips the rebind and samples a stale slot, so glyphs
            // rasterized after startup never showed up. The official
            // "we touched GL state ourselves" escape hatch is a full
            // state-cache reset; atlas updates are rare (new glyphs
            // only), so the cost is negligible.
            sg_reset_state_cache();
            return;
        }
    }
}

// Free a glyph atlas (the growing atlas re-creates its texture at the
// new size — without this the 16-slot registry would fill up). Mirrors
// egui_cr_destroy_texture: queued on the render thread unless direct.
void egui_cr_atlas_destroy(uint32_t view_id) {
    if (g_sg_down) return;

    if (!sh_run_direct()) {
        if (view_id) sh_texop_queue(SH_TEX_DESTROY, view_id, 0, 0, 0, NULL, 0, 0);
        return;
    }
    for (int i = 0; i < g_atlas_count; i++) {
        if (g_atlases[i].view_id != view_id) continue;
        sg_destroy_view((sg_view){.id = view_id});
        sg_destroy_image(g_atlases[i].img);
        g_atlases[i] = g_atlases[g_atlas_count - 1];
        g_atlas_count--;
        return;
    }
}

// --- cursor -----------------------------------------------------------------
//
// Port of eframe/winit cursor handling: egui hands the integration a
// CSS `cursor` keyword ("pointer", "ew-resize", …) each frame; the
// integration maps it to the platform cursor.
//
//   X11/Xlib+Xcursor (Linux): theme cursor by CSS name — XDG cursor
//     themes use the CSS keywords — with a core cursor-font fallback
//     table for names the theme is missing.
//   Win32: IDC_* stock cursors (LoadCursor/SetCursor). WM_SETCURSOR is
//     answered by a subclassed WndProc — a plain SetCursor from the
//     frame callback is reverted by sokol's own WM_SETCURSOR handler
//     (it re-applies sapp_set_mouse_cursor's cursor, which knows
//     nothing about our IDC_* table) on every mouse move.
//   macOS: NSCursor class methods (the shim is compiled as ObjC there);
//     diagonal resize cursors exist only as private NSCursor methods,
//     resolved at runtime with a public fallback.

// --- cursor: custom bitmap --------------------------------------------------
//
// egui `PlatformOutput::cursor_image` (the CSS `cursor: url(…)`
// equivalent): a straight-alpha RGBA bitmap + hotspot uploaded to the
// OS as a real cursor. Same platform mapping winit uses:
//
//   X11: XcursorImage → XRender cursor (packed straight ARGB — what
//     winit's CustomCursor::new feeds XcursorImageLoadCursor).
//   Win32: CreateIconIndirect over a 32-bpp ARGB DIB section + an
//     all-zero AND mask; the subclassed WndProc re-applies it on
//     WM_SETCURSOR exactly like the IDC_* handles.
//   macOS: NSCursor initWithImage:hotspot: over an NSBitmapImageRep
//     (the winit cursor_from_image recipe — no hotspot y-flip).

// Fast-path dedupe shared by the branches: the Crystal side already
// dedupes by buffer identity, but an app rebuilding `CustomCursorImage`
// per frame would otherwise churn an XID / HCURSOR per frame — compare
// the bytes too, and forget the cache whenever a named cursor is
// applied (else the bitmap would be skipped while the window shows the
// named cursor).
static unsigned char* g_custom_prev;
static int g_custom_prev_w, g_custom_prev_h, g_custom_prev_hx, g_custom_prev_hy;

static int sh_custom_same(const unsigned char* rgba, int w, int h, int hx, int hy) {
    if (!g_custom_prev || g_custom_prev_w != w || g_custom_prev_h != h ||
        g_custom_prev_hx != hx || g_custom_prev_hy != hy)
        return 0;
    return memcmp(rgba, g_custom_prev, (size_t)w * (size_t)h * 4) == 0;
}

static void sh_custom_remember(const unsigned char* rgba, int w, int h, int hx, int hy) {
    size_t size = (size_t)w * (size_t)h * 4;
    unsigned char* copy = (unsigned char*)malloc(size);
    if (!copy) { free(g_custom_prev); g_custom_prev = NULL; return; }
    memcpy(copy, rgba, size);
    free(g_custom_prev);
    g_custom_prev = copy;
    g_custom_prev_w = w; g_custom_prev_h = h;
    g_custom_prev_hx = hx; g_custom_prev_hy = hy;
}

static void sh_custom_forget(void) {
    free(g_custom_prev);
    g_custom_prev = NULL;
}

#if defined(_SAPP_LINUX) // X11 backend (this sokol version gates it with _SAPP_LINUX, not _SAPP_X11)

static Cursor g_none_cursor; // 1x1 transparent cursor for CSS `none`
static Cursor g_current_cursor;

// Fallback shapes from the core X cursor font (cursorfont.h) for CSS
// names the theme doesn't ship — approximations, used only when
// XcursorLibraryLoadCursor fails.
typedef struct { const char* css; unsigned int shape; } cursor_fallback_t;
static const cursor_fallback_t g_cursor_fallbacks[] = {
    {"default", XC_left_ptr},      {"context-menu", XC_left_ptr},
    {"help", XC_question_arrow},   {"pointer", XC_hand2},
    {"progress", XC_watch},        {"wait", XC_watch},
    {"cell", XC_plus},             {"crosshair", XC_cross},
    {"text", XC_xterm},            {"vertical-text", XC_xterm},
    {"alias", XC_exchange},        {"copy", XC_exchange},
    {"move", XC_fleur},            {"no-drop", XC_pirate},
    {"not-allowed", XC_X_cursor},  {"grab", XC_hand1},
    {"grabbing", XC_hand2},        {"all-scroll", XC_fleur},
    {"ew-resize", XC_sb_h_double_arrow}, {"col-resize", XC_sb_h_double_arrow},
    {"ns-resize", XC_sb_v_double_arrow}, {"row-resize", XC_sb_v_double_arrow},
    {"nesw-resize", XC_top_right_corner}, {"nwse-resize", XC_bottom_right_corner},
    {"e-resize", XC_right_side},   {"w-resize", XC_left_side},
    {"n-resize", XC_top_side},     {"s-resize", XC_bottom_side},
    {"ne-resize", XC_top_right_corner},  {"sw-resize", XC_bottom_left_corner},
    {"nw-resize", XC_top_left_corner},   {"se-resize", XC_bottom_right_corner},
    {"zoom-in", XC_plus},          {"zoom-out", XC_plus},
};

void egui_cr_set_cursor(const char* css_name) {
    if (!sh_run_direct()) { sh_post_cursor(css_name); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    Cursor cursor;
    if (strcmp(css_name, "none") == 0) {
        if (!g_none_cursor) {
            Pixmap pm = XCreateBitmapFromData(dpy, win, "\0", 1, 1);
            XColor black = {0};
            g_none_cursor = XCreatePixmapCursor(dpy, pm, pm, &black, &black, 0, 0);
            XFreePixmap(dpy, pm);
        }
        cursor = g_none_cursor;
    } else {
        cursor = XcursorLibraryLoadCursor(dpy, css_name);
        if (!cursor) {
            for (size_t i = 0; i < sizeof(g_cursor_fallbacks)/sizeof(g_cursor_fallbacks[0]); i++) {
                if (strcmp(css_name, g_cursor_fallbacks[i].css) == 0) {
                    cursor = XCreateFontCursor(dpy, g_cursor_fallbacks[i].shape);
                    break;
                }
            }
        }
        if (!cursor) return; // unknown name — keep the current cursor
    }
    if (cursor != g_current_cursor) {
        XDefineCursor(dpy, win, cursor);
        XFlush(dpy);
        g_current_cursor = cursor;
        sh_custom_forget(); // a named cursor replaced the bitmap
    }
}

// The last bitmap-uploaded X cursor — freed when replaced, so per-frame
// re-creation can't leak XIDs (themed/library cursors are server
// resources shared with other clients; only ours are freed).
static Cursor g_custom_x_cursor;

void egui_cr_set_cursor_image(const unsigned char* rgba, int w, int h, int hx, int hy) {
    if (!sh_run_direct()) { sh_post_cursor_image(rgba, w, h, hx, hy); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win || !rgba || w <= 0 || h <= 0) return;
    if (sh_custom_same(rgba, w, h, hx, hy)) return;
    XcursorImage* image = XcursorImageCreate(w, h);
    if (!image) return;
    image->xhot = (unsigned int)hx;
    image->yhot = (unsigned int)hy;
    for (size_t i = 0; i < (size_t)w * (size_t)h; i++) {
        const unsigned char* p = rgba + i * 4;
        image->pixels[i] = ((unsigned int)p[3] << 24) |
                           ((unsigned int)p[0] << 16) |
                           ((unsigned int)p[1] << 8) |
                           (unsigned int)p[2];
    }
    Cursor cursor = XcursorImageLoadCursor(dpy, image);
    XcursorImageDestroy(image);
    if (!cursor) return;
    if (cursor != g_current_cursor) {
        XDefineCursor(dpy, win, cursor);
        XFlush(dpy);
        if (g_custom_x_cursor && g_custom_x_cursor != cursor)
            XFreeCursor(dpy, g_custom_x_cursor);
        g_custom_x_cursor = cursor;
        g_current_cursor = cursor;
    }
    sh_custom_remember(rgba, w, h, hx, hy);
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

static HCURSOR g_win_current;

// Win32 resets the cursor on every WM_SETCURSOR (i.e. every mouse move),
// and sokol's WndProc answers that message with the cursor from
// sapp_set_mouse_cursor — which knows nothing about our IDC_* table —
// instantly reverting a plain SetCursor to the class arrow. Subclass
// the window proc and answer WM_SETCURSOR ourselves with the current
// handle (the eframe/winit approach: winit owns WM_SETCURSOR too).
static WNDPROC g_win_prev_proc;
static LRESULT CALLBACK sh_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_SETCURSOR && LOWORD(lp) == HTCLIENT && g_win_current) {
        SetCursor(g_win_current);
        return TRUE;
    }
    return CallWindowProc(g_win_prev_proc, hwnd, msg, wp, lp);
}

// Called from egui_cr_set_cursor (inside the frame callback), so the
// window exists and we are on its own thread — the only safe place to
// swap the WndProc.
static void sh_win_install_cursor_proc(void) {
    if (g_win_prev_proc) return;
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (hwnd) {
        g_win_prev_proc = (WNDPROC)SetWindowLongPtrW(hwnd, GWLP_WNDPROC,
                                                    (LONG_PTR)sh_wndproc);
    }
}

// 1x1 fully transparent cursor for CSS `none` (AND mask all ones = every
// pixel transparent). Mask scan lines are DWORD-aligned, so 1 px still
// takes 4 bytes per plane. Created once, lives for the process.
static HCURSOR sh_win_none_cursor(void) {
    static HCURSOR none;
    if (!none) {
        static const BYTE and_mask[4] = {0xFF, 0xFF, 0xFF, 0xFF};
        static const BYTE xor_mask[4] = {0x00, 0x00, 0x00, 0x00};
        none = CreateCursor(NULL, 0, 0, 1, 1, and_mask, xor_mask);
    }
    return none;
}


// winuser.h cursor resource ids (IDC_* are MAKEINTRESOURCE macros — plain
// pointers, not compile-time integers — so the numbers are spelled out,
// exactly like sokol_app's own LoadCursorW(MAKEINTRESOURCEW(32512)) table).
typedef struct { const char* css; WORD idc; } win_cursor_t;
static const win_cursor_t g_win_cursors[] = {
    {"default", 32512},        {"context-menu", 32512},   // IDC_ARROW
    {"help", 32651},           {"pointer", 32649},        // IDC_HELP / IDC_HAND
    {"progress", 32650},       {"wait", 32514},           // IDC_APPSTARTING / IDC_WAIT
    {"cell", 32515},           {"crosshair", 32515},      // IDC_CROSS
    {"text", 32513},           {"vertical-text", 32513},  // IDC_IBEAM
    {"alias", 32512},          {"copy", 32512},           // IDC_ARROW
    {"move", 32646},           {"no-drop", 32648},        // IDC_SIZEALL / IDC_NO
    {"not-allowed", 32648},    {"grab", 32646},           // IDC_NO / IDC_SIZEALL
    {"grabbing", 32646},       {"all-scroll", 32646},     // IDC_SIZEALL
    {"ew-resize", 32644},      {"col-resize", 32644},     // IDC_SIZEWE
    {"ns-resize", 32645},      {"row-resize", 32645},     // IDC_SIZENS
    {"nesw-resize", 32643},    {"nwse-resize", 32642},    // IDC_SIZENESW / IDC_SIZENWSE
    {"e-resize", 32644},       {"w-resize", 32644},       // IDC_SIZEWE
    {"n-resize", 32645},       {"s-resize", 32645},       // IDC_SIZENS
    {"ne-resize", 32643},      {"sw-resize", 32643},      // IDC_SIZENESW
    {"nw-resize", 32642},      {"se-resize", 32642},      // IDC_SIZENWSE
    {"zoom-in", 32515},        {"zoom-out", 32515},       // IDC_CROSS
};

void egui_cr_set_cursor(const char* css_name) {
    if (!sh_run_direct()) { sh_post_cursor(css_name); return; }
    // The subclass must be in place BEFORE the first SetCursor, or the
    // first mouse move resets it to the class arrow.
    sh_win_install_cursor_proc();
    HCURSOR c = NULL;
    if (strcmp(css_name, "none") == 0) {
        c = sh_win_none_cursor();
    } else {
        for (size_t i = 0; i < sizeof(g_win_cursors)/sizeof(g_win_cursors[0]); i++) {
            if (strcmp(css_name, g_win_cursors[i].css) == 0) {
                c = LoadCursorW(NULL, MAKEINTRESOURCEW(g_win_cursors[i].idc));
                break;
            }
        }
    }
    if (c && c != g_win_current) {
        SetCursor(c);
        g_win_current = c;
        sh_custom_forget(); // a named cursor replaced the bitmap
    }
}

// The last bitmap-uploaded HCURSOR — destroyed when replaced, so
// per-frame re-creation can't leak icon handles.
static HCURSOR g_win_custom;

void egui_cr_set_cursor_image(const unsigned char* rgba, int w, int h, int hx, int hy) {
    if (!sh_run_direct()) { sh_post_cursor_image(rgba, w, h, hx, hy); return; }
    // The subclass must be in place BEFORE the first SetCursor, or the
    // first mouse move resets it to the class arrow.
    sh_win_install_cursor_proc();
    if (!rgba || w <= 0 || h <= 0) return;
    if (sh_custom_same(rgba, w, h, hx, hy)) return;

    // 32-bpp ARGB DIB section, top-down so rows copy in source order.
    // BI_BITFIELDS + bV5AlphaMask is what makes CreateIconIndirect use
    // the alpha channel instead of the AND mask for transparency.
    BITMAPV5HEADER bi;
    ZeroMemory(&bi, sizeof(bi));
    bi.bV5Size = sizeof(bi);
    bi.bV5Width = w;
    bi.bV5Height = -h; // top-down
    bi.bV5Planes = 1;
    bi.bV5BitCount = 32;
    bi.bV5Compression = BI_BITFIELDS;
    bi.bV5RedMask = 0x00FF0000;
    bi.bV5GreenMask = 0x0000FF00;
    bi.bV5BlueMask = 0x000000FF;
    bi.bV5AlphaMask = 0xFF000000;

    void* bits = NULL;
    HDC hdc = GetDC(NULL);
    HBITMAP color = CreateDIBSection(hdc, (BITMAPINFO*)&bi, DIB_RGB_COLORS,
                                     &bits, NULL, 0);
    ReleaseDC(NULL, hdc);
    if (!color) return;
    unsigned char* dst = (unsigned char*)bits;
    for (size_t i = 0; i < (size_t)w * (size_t)h; i++) {
        const unsigned char* p = rgba + i * 4; // RGBA → BGRA
        dst[i * 4 + 0] = p[2];
        dst[i * 4 + 1] = p[1];
        dst[i * 4 + 2] = p[0];
        dst[i * 4 + 3] = p[3];
    }
    // All-zero AND mask: every pixel's transparency comes from alpha.
    HBITMAP mask = CreateBitmap(w, h, 1, 1, NULL);
    if (!mask) { DeleteObject(color); return; }

    ICONINFO ii;
    ZeroMemory(&ii, sizeof(ii));
    ii.fIcon = FALSE;
    ii.xHotspot = (DWORD)(hx < 0 ? 0 : hx);
    ii.yHotspot = (DWORD)(hy < 0 ? 0 : hy);
    ii.hbmColor = color;
    ii.hbmMask = mask;
    HCURSOR c = CreateIconIndirect(&ii);
    DeleteObject(color);
    DeleteObject(mask);
    if (!c) return;
    if (c != g_win_current) {
        SetCursor(c);
        if (g_win_custom && g_win_custom != c) DestroyCursor(g_win_custom);
        g_win_custom = c;
        g_win_current = c;
    } else {
        DestroyCursor(c);
    }
    sh_custom_remember(rgba, w, h, hx, hy);
}

#elif defined(__APPLE__) && !defined(SH_IOS)

// macOS: NSCursor mapping. The frame callback runs on the main thread (as
// NSCursor requires). CSS `none` hides the cursor until the mouse moves,
// matching how egui hides it during drags.

static char g_mac_cursor[32];

// Diagonal resize cursors are private NSCursor class methods (winit uses
// them too) — look them up at runtime, fall back when absent.
static NSCursor* sh_mac_private_cursor(const char* sel_name) {
    SEL sel = sel_getUid(sel_name);
    if ([NSCursor respondsToSelector:sel])
        return [NSCursor performSelector:sel];
    return nil;
}

static NSCursor* sh_mac_private_or(const char* sel_name, NSCursor* fallback) {
    NSCursor* c = sh_mac_private_cursor(sel_name);
    return c ? c : fallback;
}

static NSCursor* sh_mac_cursor(const char* css) {
    if (strcmp(css, "pointer") == 0)       return [NSCursor pointingHandCursor];
    if (strcmp(css, "grab") == 0)          return [NSCursor openHandCursor];
    if (strcmp(css, "grabbing") == 0 ||    // closed hand doubles as move/
        strcmp(css, "move") == 0 ||        // all-scroll: macOS has no
        strcmp(css, "all-scroll") == 0)    // dedicated four-way cursor
        return [NSCursor closedHandCursor];
    if (strcmp(css, "text") == 0)          return [NSCursor IBeamCursor];
    if (strcmp(css, "vertical-text") == 0) { // not in the public headers
        NSCursor* c = sh_mac_private_cursor("IBeamCursorForVerticalLayoutCursor");
        return c ? c : [NSCursor IBeamCursor];
    }
    if (strcmp(css, "crosshair") == 0 ||
        strcmp(css, "cell") == 0 ||
        strcmp(css, "zoom-in") == 0 ||     // macOS has no zoom cursors
        strcmp(css, "zoom-out") == 0)
        return [NSCursor crosshairCursor];
    if (strcmp(css, "not-allowed") == 0 ||
        strcmp(css, "no-drop") == 0)       return [NSCursor operationNotAllowedCursor];
    if (strcmp(css, "progress") == 0 ||    // macOS has no watch cursor —
        strcmp(css, "wait") == 0) {        // busy spinner (private header),
        NSCursor* c = sh_mac_private_cursor("busyButClickableCursor"); // closest
        return c ? c : [NSCursor arrowCursor];
    }
    if (strcmp(css, "alias") == 0)         return [NSCursor dragLinkCursor];
    if (strcmp(css, "copy") == 0)          return [NSCursor dragCopyCursor];
    if (strcmp(css, "ew-resize") == 0 ||
        strcmp(css, "col-resize") == 0)    return [NSCursor resizeLeftRightCursor];
    if (strcmp(css, "ns-resize") == 0 ||
        strcmp(css, "row-resize") == 0)    return [NSCursor resizeUpDownCursor];
    if (strcmp(css, "e-resize") == 0)      return [NSCursor resizeRightCursor];
    if (strcmp(css, "w-resize") == 0)      return [NSCursor resizeLeftCursor];
    if (strcmp(css, "n-resize") == 0)      return [NSCursor resizeUpCursor];
    if (strcmp(css, "s-resize") == 0)      return [NSCursor resizeDownCursor];
    if (strcmp(css, "nesw-resize") == 0)
        return sh_mac_private_or("_windowResizeNorthEastSouthWestCursor",
                                 [NSCursor resizeUpDownCursor]);
    if (strcmp(css, "nwse-resize") == 0)
        return sh_mac_private_or("_windowResizeNorthWestSouthEastCursor",
                                 [NSCursor resizeUpDownCursor]);
    if (strcmp(css, "ne-resize") == 0)
        return sh_mac_private_or("_windowResizeNorthEastCursor", [NSCursor arrowCursor]);
    if (strcmp(css, "sw-resize") == 0)
        return sh_mac_private_or("_windowResizeSouthWestCursor", [NSCursor arrowCursor]);
    if (strcmp(css, "nw-resize") == 0)
        return sh_mac_private_or("_windowResizeNorthWestCursor", [NSCursor arrowCursor]);
    if (strcmp(css, "se-resize") == 0)
        return sh_mac_private_or("_windowResizeSouthEastCursor", [NSCursor arrowCursor]);
    // default / context-menu / help and unknown names: arrow (macOS has
    // no help or context-menu cursor)
    return [NSCursor arrowCursor];
}

void egui_cr_set_cursor(const char* css_name) {
    if (strlen(css_name) >= sizeof(g_mac_cursor)) return;
    if (strcmp(g_mac_cursor, css_name) == 0) return; // dedupe per-frame calls
    strcpy(g_mac_cursor, css_name);
    sh_custom_forget(); // a named cursor replaced the bitmap
    if (strcmp(css_name, "none") == 0) {
        [NSCursor setHiddenUntilMouseMoves:YES];
        return;
    }
    [sh_mac_cursor(css_name) set];
}

// The winit cursor_from_image recipe: NSBitmapImageRep over the raw
// RGBA bytes (straight alpha), NSCursor initWithImage:hotspot: with the
// hotspot passed through unflipped. The name cache is cleared so the
// next named request re-applies instead of dedupe-skipping.
void egui_cr_set_cursor_image(const unsigned char* rgba, int w, int h, int hx, int hy) {
    if (!rgba || w <= 0 || h <= 0) return;
    if (sh_custom_same(rgba, w, h, hx, hy)) return;
    NSBitmapImageRep* rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                     pixelsWide:w
                     pixelsHigh:h
                  bitsPerSample:8
                samplesPerPixel:4
                       hasAlpha:YES
                       isPlanar:NO
                 colorSpaceName:NSDeviceRGBColorSpace
                    bytesPerRow:w * 4
                     bitsPerPixel:32];
    if (!rep) return;
    memcpy([rep bitmapData], rgba, (size_t)w * (size_t)h * 4);
    NSImage* image = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
    [image addRepresentation:rep];
    NSCursor* cursor = [[NSCursor alloc] initWithImage:image
                                                hotSpot:NSMakePoint(hx, hy)];
    [cursor set];
    g_mac_cursor[0] = '\0'; // force the named path to re-apply
    sh_custom_remember(rgba, w, h, hx, hy);
}

#else

// Other backends: cursor switching not wired. The calls are no-ops.
void egui_cr_set_cursor(const char* css_name) { (void)css_name; }
void egui_cr_set_cursor_image(const unsigned char* rgba, int w, int h, int hx, int hy) {
    (void)rgba; (void)w; (void)h; (void)hx; (void)hy;
}

#endif

// --- window management -------------------------------------------------------
//
// System ports that sokol_app does not expose itself: resize, move,
// minimize/maximize/restore and the primary screen size. Title, fullscreen
// and clipboard go straight to sokol_app from Crystal (its exported
// functions are linked from this static lib); on iOS/Android the fullscreen
// toggle hides/shows the system bars — sokol_app's branches call back into
// this shim (egui_cr_android_apply_fullscreen below / the UIKit hop).
//
//   X11: core protocol calls + _NET_WM_STATE client messages (EWMH).
//   Win32: SetWindowPos / ShowWindow / GetSystemMetrics.
//   macOS: NSWindow/NSScreen through AppKit (the shim compiles as
//   ObjC there; the calls arrive on the main thread from the frame
//   callback, as AppKit requires).

#if defined(_SAPP_LINUX)

// vendor/sokol GLX patch hook (declared at the top, called from
// _sapp_glx_choosefbconfig in sokol_app.h): transparent windows need a
// depth-32 ARGB visual so the compositor can blend the window per
// pixel — without this the chooser happily returns a depth-24 visual
// with an alpha-capable GL framebuffer, whose alpha never reaches the
// screen.
int egui_cr_glx_want_argb(void) { return g_transparent; }

// The _MOTIF_WM_HINTS property shared by the runtime decoration toggle
// and the pre-map hook below.
static void sh_x11_set_motif_hints(Display* dpy, Window win, int decorated) {
    struct {
        unsigned long flags;        // MWM_HINTS_DECORATIONS
        unsigned long functions;
        unsigned long decorations;
        unsigned long input_mode;
        unsigned long status;
    } hints;
    memset(&hints, 0, sizeof(hints));
    hints.flags = 2; // MWM_HINTS_DECORATIONS
    hints.decorations = decorated ? 1 : 0;
    Atom prop = XInternAtom(dpy, "_MOTIF_WM_HINTS", False);
    XChangeProperty(dpy, win, prop, prop, 32, PropModeReplace,
                    (unsigned char*)&hints, 5);
}

// vendor/sokol patch hook (called from _sapp_x11_show_window): strip
// decorations BEFORE the window is mapped. Stripping them from a
// mapped window makes mutter keep the old frame's bookkeeping —
// _NET_FRAME_EXTENTS stays 37px and the client gets resized to
// accommodate a title bar it no longer has.
void egui_cr_x11_pre_map_hook(Display* dpy, Window win) {
    if (!dpy || !win) return;
    // The backdrop the compositor shows from the very first exposure:
    // sokol swaps no earlier than the end of the first frame callback,
    // and the young window's undefined content reads as black. Keep the
    // X background pixel in sync with the current clear color (set
    // before the window exists — see Sokol#run's early set_clear_color).
    sh_x11_sync_window_background(g_clear[0], g_clear[1], g_clear[2]);
    if (g_borderless) sh_x11_set_motif_hints(dpy, win, 0);
    XFlush(dpy);
}

static void sh_net_wm_state(Display* dpy, Window win, long action,
                            const char* state_a, const char* state_b) {
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xclient.type = ClientMessage;
    ev.xclient.window = win;
    ev.xclient.message_type = XInternAtom(dpy, "_NET_WM_STATE", False);
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = action; // 0 = unset, 1 = set, 2 = toggle
    ev.xclient.data.l[1] = (long)XInternAtom(dpy, state_a, False);
    ev.xclient.data.l[2] = state_b ? (long)XInternAtom(dpy, state_b, False) : 0;
    XSendEvent(dpy, RootWindow(dpy, DefaultScreen(dpy)), False,
               SubstructureRedirectMask | SubstructureNotifyMask, &ev);
}

void egui_cr_set_window_size(int w, int h) {
    if (!sh_run_direct()) { sh_post_window_size(w, h); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    XResizeWindow(dpy, win, w, h);
    XFlush(dpy);
}

// Center the window on the primary screen (keeps its size).
void egui_cr_window_center(void) {
    if (!sh_run_direct()) { sh_post_window_center(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    Window root;
    int x, y;
    unsigned int w, h, bw, depth;
    if (!XGetGeometry(dpy, win, &root, &x, &y, &w, &h, &bw, &depth))
        return;
    int scr_w = XDisplayWidth(dpy, DefaultScreen(dpy));
    int scr_h = XDisplayHeight(dpy, DefaultScreen(dpy));
    XMoveWindow(dpy, win, (scr_w - (int)w) / 2, (scr_h - (int)h) / 2);
    XFlush(dpy);
}

void egui_cr_set_window_position(int x, int y) {
    if (!sh_run_direct()) { sh_post_window_position(x, y); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    XMoveWindow(dpy, win, x, y);
    XFlush(dpy);
}

void egui_cr_window_minimize(void) {
    if (!sh_run_direct()) { sh_post_window_minimize(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    XIconifyWindow(dpy, win, DefaultScreen(dpy));
    XFlush(dpy);
}

void egui_cr_window_maximize(void) {
    if (!sh_run_direct()) { sh_post_window_maximize(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    sh_net_wm_state(dpy, win, 1, "_NET_WM_STATE_MAXIMIZED_VERT",
                    "_NET_WM_STATE_MAXIMIZED_HORZ");
}

void egui_cr_window_restore(void) {
    if (!sh_run_direct()) { sh_post_window_restore(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    sh_net_wm_state(dpy, win, 0, "_NET_WM_STATE_MAXIMIZED_VERT",
                    "_NET_WM_STATE_MAXIMIZED_HORZ");
}

// Raise + focus (single-instance second launch). EWMH first
// (_NET_ACTIVE_WINDOW asks the WM to activate), core-protocol
// fallback second: XMapWindow de-iconifies, XMapRaised raises.
static void sh_net_active_window(Display* dpy, Window win) {
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xclient.type = ClientMessage;
    ev.xclient.window = win;
    ev.xclient.message_type = XInternAtom(dpy, "_NET_ACTIVE_WINDOW", False);
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = 1; // source indication: application
    ev.xclient.data.l[1] = 0; // timestamp (CurrentTime stands in)
    ev.xclient.data.l[2] = 0; // requestor's active window (none)
    XSendEvent(dpy, RootWindow(dpy, DefaultScreen(dpy)), False,
               SubstructureRedirectMask | SubstructureNotifyMask, &ev);
}

void egui_cr_window_focus(void) {
    if (!sh_run_direct()) { sh_post_window_focus(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    XMapWindow(dpy, win); // no-op when mapped; de-iconifies when not
    sh_net_active_window(dpy, win);
    XMapRaised(dpy, win);
    XFlush(dpy);
}

// Close-to-tray pair: hide = unmap (drops the taskbar entry; the WM
// keeps the window and all its state), show = remap + activate (the
// same footsteps as focus above).
void egui_cr_window_hide(void) {
    if (!sh_run_direct()) { sh_post_window_hide(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    XUnmapWindow(dpy, win);
    XFlush(dpy);
}

void egui_cr_window_show(void) {
    if (!sh_run_direct()) { sh_post_window_show(); return; }
    egui_cr_window_focus();
}

void egui_cr_screen_size(int* w, int* h) {
    if (!sh_run_direct()) { sh_post_screen_size(w, h); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    if (!dpy) { *w = 0; *h = 0; return; }
    *w = XDisplayWidth(dpy, DefaultScreen(dpy));
    *h = XDisplayHeight(dpy, DefaultScreen(dpy));
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

void egui_cr_set_window_size(int w, int h) {
    if (!sh_run_direct()) { sh_post_window_size(w, h); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    SetWindowPos(hwnd, NULL, 0, 0, w, h, SWP_NOMOVE | SWP_NOZORDER);
}

// Center the window in its monitor's work area (keeps its size).
void egui_cr_window_center(void) {
    if (!sh_run_direct()) { sh_post_window_center(); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi;
    memset(&mi, 0, sizeof mi);
    mi.cbSize = sizeof mi;
    RECT wr;
    if (!GetWindowRect(hwnd, &wr) || !GetMonitorInfo(mon, &mi)) return;
    int w = wr.right - wr.left, h = wr.bottom - wr.top;
    SetWindowPos(hwnd, NULL,
                 mi.rcWork.left +
                     (mi.rcWork.right - mi.rcWork.left - w) / 2,
                 mi.rcWork.top +
                     (mi.rcWork.bottom - mi.rcWork.top - h) / 2,
                 0, 0, SWP_NOSIZE | SWP_NOZORDER);
}

void egui_cr_set_window_position(int x, int y) {
    if (!sh_run_direct()) { sh_post_window_position(x, y); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    SetWindowPos(hwnd, NULL, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER);
}

void egui_cr_window_minimize(void) {
    if (!sh_run_direct()) { sh_post_window_minimize(); return; }
    ShowWindow((HWND)sapp_win32_get_hwnd(), SW_MINIMIZE);
}
void egui_cr_window_maximize(void) {
    if (!sh_run_direct()) { sh_post_window_maximize(); return; }
    ShowWindow((HWND)sapp_win32_get_hwnd(), SW_MAXIMIZE);
}
void egui_cr_window_restore(void) {
    if (!sh_run_direct()) { sh_post_window_restore(); return; }
    ShowWindow((HWND)sapp_win32_get_hwnd(), SW_RESTORE);
}

// Raise + focus (single-instance second launch). The topmost hop is
// the classic foreground-lock workaround: a background process's
// plain SetForegroundWindow only flashes the taskbar, while a window
// that just left HWND_TOPMOST may take the foreground for itself.
void egui_cr_window_focus(void) {
    if (!sh_run_direct()) { sh_post_window_focus(); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
    if (!IsWindowVisible(hwnd)) ShowWindow(hwnd, SW_SHOW);
    SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE);
    SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE);
    SetForegroundWindow(hwnd);
    SetFocus(hwnd);
}

// Close-to-tray pair: SW_HIDE removes the taskbar entry and keeps the
// window (and its message pump) alive; SW_SHOW + foreground restores.
void egui_cr_window_hide(void) {
    if (!sh_run_direct()) { sh_post_window_hide(); return; }
    ShowWindow((HWND)sapp_win32_get_hwnd(), SW_HIDE);
}
void egui_cr_window_show(void) {
    if (!sh_run_direct()) { sh_post_window_show(); return; }
    egui_cr_window_focus();
}

void egui_cr_screen_size(int* w, int* h) {
    if (!sh_run_direct()) { sh_post_screen_size(w, h); return; }
    *w = GetSystemMetrics(SM_CXSCREEN);
    *h = GetSystemMetrics(SM_CYSCREEN);
}

#elif defined(__APPLE__) && !defined(SH_IOS)

// macOS: the sokol_app NSWindow, driven through AppKit. Zoom stands in
// for maximize (it toggles between the user frame and a frame filling
// the screen's visibleFrame), which matches the maximize/restore pair
// the X11 backend expresses with _NET_WM_STATE.
// Every entry point routes through the command mailbox when called off
// the render thread (the detached inverted-threads loop: AppKit keeps
// the main thread, Crystal logic runs on the worker) — NSWindow calls
// are main-thread-only, AppKit's guard crashes the process otherwise
// ("Must only be used from the main thread").

static NSWindow* sh_mac_window(void) {
    return (NSWindow*)sapp_macos_get_window();
}

void egui_cr_set_window_size(int w, int h) {
    // The macOS inversion runs A on a worker: AppKit calls must ride
    // the R mailbox to the main thread (the X11/Win32 prologue shape;
    // "macOS always direct" predates the detached inversion).
    if (!sh_run_direct()) { sh_post_window_size(w, h); return; }
    NSWindow* win = sh_mac_window();
    if (!win) return;
    NSRect f = [win frame];
    f.origin.y += f.size.height - (CGFloat)h; // keep the top-left corner
    f.size.width = (CGFloat)w;
    f.size.height = (CGFloat)h;
    [win setFrame:f display:YES animate:NO];
}

// Center the window in its screen's visible frame (keeps its size) —
// the resize keeps the top-left corner, so a mode that grew/shrunk
// must re-align, not hang off the edge it started at.
void egui_cr_window_center(void) {
    if (!sh_run_direct()) { sh_post_window_center(); return; }
    NSWindow* win = sh_mac_window();
    if (!win) return;
    NSScreen* scr = [win screen];
    if (!scr) scr = [NSScreen mainScreen];
    if (!scr) return;
    NSRect vf = [scr visibleFrame];
    NSRect f = [win frame];
    NSPoint tl; // AppKit y is bottom-up
    tl.x = vf.origin.x + (vf.size.width - f.size.width) / 2.0;
    tl.y = vf.origin.y + (vf.size.height - f.size.height) / 2.0;
    [win setFrameOrigin:tl];
}

void egui_cr_set_window_position(int x, int y) {
    if (!sh_run_direct()) { sh_post_window_position(x, y); return; }
    NSWindow* win = sh_mac_window();
    if (!win) return;
    NSScreen* scr = [win screen];
    if (!scr) scr = [NSScreen mainScreen];
    if (!scr) return;
    NSRect vf = [scr visibleFrame];
    NSPoint tl; // y is bottom-up in AppKit; the port speaks top-left
    tl.x = vf.origin.x + (CGFloat)x;
    tl.y = vf.origin.y + vf.size.height - (CGFloat)y;
    [win setFrameTopLeftPoint:tl];
}

void egui_cr_window_minimize(void) {
    if (!sh_run_direct()) { sh_post_window_minimize(); return; }
    NSWindow* win = sh_mac_window();
    if (win) [win miniaturize:nil];
}

void egui_cr_window_maximize(void) {
    if (!sh_run_direct()) { sh_post_window_maximize(); return; }
    NSWindow* win = sh_mac_window();
    if (win && ![win isZoomed]) [win zoom:nil];
}

void egui_cr_window_restore(void) {
    if (!sh_run_direct()) { sh_post_window_restore(); return; }
    NSWindow* win = sh_mac_window();
    if (win && [win isZoomed]) [win zoom:nil];
}

// Raise + focus (single-instance second launch). The NSApp activation
// is the key half: without it a non-frontmost app's makeKeyAndOrder-
// Front re-orders its window behind the CURRENT app's.
void egui_cr_window_focus(void) {
    if (!sh_run_direct()) { sh_post_window_focus(); return; }
    NSWindow* win = sh_mac_window();
    if (!win) return;
    // The app may sit close-to-tray-hidden (NSApp hide): unhide first,
    // a hidden app's window cannot come forward.
    if ([NSApp isHidden]) [NSApp unhide:nil];
    if ([win isMiniaturized]) [win deminiaturize:nil];
    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

// Close-to-tray pair. Hide is NSApp-level, not orderOut: a hidden app
// comes back from a DOCK CLICK (sokol has no applicationShouldHandle-
// Reopen, an ordered-out window would stay invisible forever), and the
// status item stays interactive — the whole point of the tray. Show =
// unhide + key window front.
void egui_cr_window_hide(void) {
    if (!sh_run_direct()) { sh_post_window_hide(); return; }
    [NSApp hide:nil];
}
void egui_cr_window_show(void) {
    if (!sh_run_direct()) { sh_post_window_show(); return; }
    NSWindow* win = sh_mac_window();
    [NSApp unhide:nil];
    if (win) [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

void egui_cr_screen_size(int* w, int* h) {
    if (!sh_run_direct()) { sh_post_screen_size(w, h); return; }
    NSScreen* scr = [NSScreen mainScreen];
    if (!scr) { *w = 0; *h = 0; return; }
    NSRect f = [scr frame]; // points, like sokol on macOS (high_dpi)
    *w = (int)f.size.width;
    *h = (int)f.size.height;
}

#else

// Other backends: not wired yet. The calls are no-ops.
void egui_cr_set_window_size(int w, int h) { (void)w; (void)h; }
void egui_cr_window_center(void) {}
void egui_cr_set_window_position(int x, int y) { (void)x; (void)y; }
void egui_cr_window_minimize(void) {}
void egui_cr_window_maximize(void) {}
void egui_cr_window_restore(void) {}
void egui_cr_window_focus(void) {}
void egui_cr_window_hide(void) {}
void egui_cr_window_show(void) {}
void egui_cr_screen_size(int* w, int* h) { *w = 0; *h = 0; }

#endif

// --- decorations / borderless ----------------------------------------------
//
// Custom chrome support (eframe `decorations: false`): strip the system
// title bar and borders — either at window creation (the borderless
// flag of egui_cr_sapp_run, applied in init_cb) or at runtime through
// SystemPorts::Window. The app then draws its own title bar and drives
// close/minimize/move/resize through the other window-management ports
// above.
//
//   X11: _MOTIF_WM_HINTS decorations=0 (honoured by all EWMH WMs).
//   Win32: clear WS_CAPTION|WS_THICKFRAME|... + SWP_FRAMECHANGED.
//   macOS: clear the NSWindowStyleMaskTitled bit (the resizable bit
//     stays on, so edge resizing keeps working).

#if defined(_SAPP_LINUX)

void egui_cr_set_decorations(int decorated) {
    if (!sh_run_direct()) { sh_post_decorations(decorated); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    sh_x11_set_motif_hints(dpy, win, decorated);
    XFlush(dpy);
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

void egui_cr_set_decorations(int decorated) {
    if (!sh_run_direct()) { sh_post_decorations(decorated); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    const LONG_PTR chrome = WS_CAPTION | WS_THICKFRAME | WS_SYSMENU |
                            WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
    LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
    style = decorated ? (style | chrome) : (style & ~chrome);
    SetWindowLongPtrW(hwnd, GWL_STYLE, style);
    // Re-fit the OUTER rect to the NEW styles while keeping the client
    // size. A bare SWP_FRAMECHANGED style strip leaves the DWM redirect
    // surface at the old decorated outer size (832x678 for an 816x639
    // client): presents then map the surface's bottom GL rows into the
    // client — the whole frame rides ~39px up (the exact caption height)
    // and the caption itself lands off-window (invisible chrome, clicks
    // offset by the same amount). An explicit FRAMECHANGED resize forces
    // the surface to re-allocate at the client size. Skipped while
    // zoomed: SetWindowPos sizing on a maximized window breaks the
    // maximize state, and a maximized window owns its size anyway.
    if (!IsZoomed(hwnd)) {
        RECT wr;
        GetClientRect(hwnd, &wr); // client size to preserve
        AdjustWindowRectEx(&wr, (DWORD)style, FALSE,
                           (DWORD)GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
        SetWindowPos(hwnd, NULL, 0, 0,
                     wr.right - wr.left, wr.bottom - wr.top,
                     SWP_NOMOVE | SWP_NOZORDER | SWP_FRAMECHANGED);
    } else {
        SetWindowPos(hwnd, NULL, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_FRAMECHANGED);
    }
}

#elif defined(__APPLE__) && !defined(SH_IOS)

void egui_cr_set_decorations(int decorated) {
    if (!sh_run_direct()) { sh_post_decorations(decorated); return; }
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return;
    if (decorated == 2) {
        // The "authored app" chrome (Xcode/Notes recipe): keep the
        // title-bar machinery — real traffic lights, native edge
        // resize, native drag — but make the bar itself invisible
        // and let the content cover the whole window
        // (NSFullSizeContentView + transparent titlebar + hidden
        // title). Requested via egui_cr_run_native_titlebar /
        // egui_cr_sapp_run's decorations mode 2.
        win.styleMask = win.styleMask | NSWindowStyleMaskTitled |
                        NSWindowStyleMaskFullSizeContentView;
        win.titlebarAppearsTransparent = YES;
        win.titleVisibility = NSWindowTitleHidden;
    } else if (decorated) {
        win.styleMask = win.styleMask | NSWindowStyleMaskTitled;
        win.titlebarAppearsTransparent = NO;
        win.titleVisibility = NSWindowTitleVisible;
    } else {
        win.styleMask = win.styleMask & ~NSWindowStyleMaskTitled;
        win.titlebarAppearsTransparent = NO;
        win.titleVisibility = NSWindowTitleVisible;
    }
}

#else

void egui_cr_set_decorations(int decorated) { (void)decorated; }

#endif

// --- whole-window opacity ----------------------------------------------------
//
// Uniform runtime opacity for the WHOLE window (chrome + content), the
// terminal-emulator idiom (alacritty/Windows Terminal "window opacity").
// The GL swapchain's framebuffer alpha never survives to the compositor
// on several X11 stacks (see egui_cr_set_window_shape), so this goes
// through the platform's own window-opacity channel instead:
//
//   X11:    _NET_WM_WINDOW_OPACITY cardinal property (EWMH — needs a
//           running compositor, otherwise the WM ignores it).
//   Win32:  WS_EX_LAYERED + SetLayeredWindowAttributes(LWA_ALPHA);
//           the style bit is dropped again at full opacity.
//   macOS:  NSWindow.alphaValue.

#if defined(_SAPP_LINUX)

void egui_cr_set_window_opacity(float opacity) {
    if (!sh_run_direct()) { sh_post_window_opacity(opacity); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    // Sanitize FIRST (NaN fails both bound checks, so it lands here too
    // instead of hitting the cast below as undefined behavior).
    if (!(opacity >= 0.0f && opacity <= 1.0f)) opacity = 1.0f;
    // Compute in double: 0xFFFFFFFF is NOT representable as float (it
    // rounds up to 0x100000000), so a float multiply at opacity 1.0
    // produced 2^32 — whose low 32 bits (what the 32-bit property
    // carries) are ZERO, making the window fully transparent at full
    // opacity. Double + clamp keeps 1.0 at 0xFFFFFFFF.
    double scaled = (double)opacity * 4294967295.0 + 0.5;
    unsigned long value =
        (scaled < 4294967295.0) ? (unsigned long)scaled : 0xFFFFFFFFUL;
    Atom prop = XInternAtom(dpy, "_NET_WM_WINDOW_OPACITY", False);
    XChangeProperty(dpy, win, prop, XA_CARDINAL, 32, PropModeReplace,
                    (unsigned char*)&value, 1);
    XFlush(dpy);
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

void egui_cr_set_window_opacity(float opacity) {
    if (!sh_run_direct()) { sh_post_window_opacity(opacity); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    if (!(opacity >= 0.0f && opacity <= 1.0f)) opacity = 1.0f; // NaN too
    LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if (opacity >= 1.0f) {
        // Fully opaque: drop the layered style (a layered window costs
        // the DWM an extra redirection surface).
        if (ex & WS_EX_LAYERED)
            SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex & ~WS_EX_LAYERED);
        return;
    }
    if (!(ex & WS_EX_LAYERED))
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex | WS_EX_LAYERED);
    BYTE alpha = (BYTE)(opacity * 255.0f + 0.5f);
    SetLayeredWindowAttributes(hwnd, 0, alpha, LWA_ALPHA);
}

#elif defined(__APPLE__) && !defined(SH_IOS)

void egui_cr_set_window_opacity(float opacity) {
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return;
    if (!(opacity >= 0.0f && opacity <= 1.0f)) opacity = 1.0f; // NaN too
    win.alphaValue = opacity;
}

#else

void egui_cr_set_window_opacity(float opacity) { (void)opacity; }

#endif

// Top-left corner of the window in screen coordinates, physical pixels
// (matches what egui_cr_set_window_position expects). Returns 1 on
// success, 0 when the platform or window is unavailable.
#if defined(_SAPP_LINUX)

int egui_cr_window_position(int* x, int* y) {
    if (!sh_run_direct()) return sh_post_window_position_get(x, y);
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    *x = 0; *y = 0;
    if (!dpy || !win) return 0;
    Window root = DefaultRootWindow(dpy), child;
    int rx, ry;
    unsigned int mask;
    if (!XTranslateCoordinates(dpy, win, root, 0, 0, &rx, &ry, &child))
        return 0;
    *x = rx; *y = ry;
    return 1;
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

int egui_cr_window_position(int* x, int* y) {
    *x = 0; *y = 0;
    if (!sh_run_direct()) return sh_post_window_position_get(x, y);
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return 0;
    RECT r;
    if (!GetWindowRect(hwnd, &r)) return 0;
    *x = r.left; *y = r.top;
    return 1;
}

#elif defined(__APPLE__) && !defined(SH_IOS)

int egui_cr_window_position(int* x, int* y) {
    *x = 0; *y = 0;
    if (!sh_run_direct()) return sh_post_window_position_get(x, y);
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return 0;
    NSScreen* scr = [win screen];
    if (!scr) scr = [NSScreen mainScreen];
    if (!scr) return 0;
    NSRect f = [win frame];
    // AppKit y is bottom-up; the port speaks top-left (see
    // egui_cr_set_window_position).
    *x = (int)f.origin.x;
    *y = (int)(scr.frame.size.height - (f.origin.y + f.size.height));
    return 1;
}

#else

int egui_cr_window_position(int* x, int* y) { (void)x; (void)y; return 0; }

#endif

// Current window size in the units egui_cr_set_window_size expects
// (frame: X11 window size, Win32 GetWindowRect, macOS NSWindow frame —
// NOT the sokol content area, which excludes the title bar). Returns 1
// on success, 0 when the platform or window is unavailable.
#if defined(_SAPP_LINUX)

int egui_cr_window_size(int* w, int* h) {
    if (!sh_run_direct()) return sh_post_window_size_get(w, h);
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    *w = 0; *h = 0;
    if (!dpy || !win) return 0;
    Window root;
    int x, y;
    unsigned int uw, uh, bw, depth;
    if (!XGetGeometry(dpy, win, &root, &x, &y, &uw, &uh, &bw, &depth))
        return 0;
    *w = (int)uw; *h = (int)uh;
    return 1;
}

#elif defined(_WIN32)

int egui_cr_window_size(int* w, int* h) {
    *w = 0; *h = 0;
    if (!sh_run_direct()) return sh_post_window_size_get(w, h);
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return 0;
    RECT r;
    if (!GetWindowRect(hwnd, &r)) return 0;
    *w = r.right - r.left; *h = r.bottom - r.top;
    return 1;
}

#elif defined(__APPLE__) && !defined(SH_IOS)

int egui_cr_window_size(int* w, int* h) {
    *w = 0; *h = 0;
    if (!sh_run_direct()) return sh_post_window_size_get(w, h);
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return 0;
    NSRect f = [win frame];
    *w = (int)f.size.width; *h = (int)f.size.height;
    return 1;
}

#else

int egui_cr_window_size(int* w, int* h) { (void)w; (void)h; return 0; }

#endif

// --- native move/resize drag --------------------------------------------------
//
// Hand a title-bar/edge drag to the platform's own window-move loop.
// The compositor tracks the pointer, so the window follows exactly; a
// client-side move loop instead oscillates: it measures the pointer in
// window-local coordinates, and every XMoveWindow/SetWindowPos shifts
// those coordinates, feeding the next frame's delta with the window's
// own movement (async, a frame late) — visible as jitter. The eframe/
// winit `ViewportCommand::StartDrag` equivalent; GTK CSD headerbars
// use the same X11 path.
//
//   X11: _NET_WM_MOVERESIZE ClientMessage after ungrabbing the pointer
//     (the implicit grab from the press would block the WM's grab).
//     Direction: 8 = move, 0..7 = top-left/top/top-right/right/
//     bottom-right/bottom/bottom-left/left resizes.
//   Win32: ReleaseCapture + WM_NCLBUTTONDOWN with HTCAPTION / the HT*
//     edge constant — the native modal move/resize loop.
//   macOS: NSWindow perform[WindowDrag|WindowResize]WithEvent: with the
//     current NSEvent (called from the frame callback, i.e. on the main
//     thread, during a mouse-down — as AppKit requires).

#if defined(_SAPP_LINUX)

static void sh_net_wm_moveresize(Display* dpy, Window win, long direction) {
    Window root = DefaultRootWindow(dpy), child;
    int rx, ry, wx, wy;
    unsigned int mask;
    if (!XQueryPointer(dpy, win, &root, &child, &rx, &ry, &wx, &wy, &mask))
        return;
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xclient.type = ClientMessage;
    ev.xclient.window = win;
    ev.xclient.message_type = XInternAtom(dpy, "_NET_WM_MOVERESIZE", False);
    ev.xclient.format = 32;
    ev.xclient.data.l[0] = rx;
    ev.xclient.data.l[1] = ry;
    ev.xclient.data.l[2] = direction;
    ev.xclient.data.l[3] = 1; // button 1
    ev.xclient.data.l[4] = 1; // source: application
    XUngrabPointer(dpy, CurrentTime);
    XSendEvent(dpy, root, False,
               SubstructureRedirectMask | SubstructureNotifyMask, &ev);
    XFlush(dpy);
}

void egui_cr_window_drag_start(void) {
    if (!sh_run_direct()) { sh_post_drag_start(); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win) return;
    sh_net_wm_moveresize(dpy, win, 8); // _NET_WM_MOVERESIZE_MOVE
}

void egui_cr_window_resize_start(int direction) {
    if (!sh_run_direct()) { sh_post_resize_start(direction); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win || direction < 0 || direction > 7) return;
    sh_net_wm_moveresize(dpy, win, direction);
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

// X11 _NET_WM_MOVERESIZE direction codes -> Win32 HT* hit-test constants.
static const WPARAM sh_win_ht[8] = {
    HTTOPLEFT, HTTOP, HTTOPRIGHT, HTRIGHT,
    HTBOTTOMRIGHT, HTBOTTOM, HTBOTTOMLEFT, HTLEFT,
};

void egui_cr_window_drag_start(void) {
    if (!sh_run_direct()) { sh_post_drag_start(); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return;
    ReleaseCapture();
    SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
}

void egui_cr_window_resize_start(int direction) {
    if (!sh_run_direct()) { sh_post_resize_start(direction); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd || direction < 0 || direction > 7) return;
    ReleaseCapture();
    SendMessageW(hwnd, WM_NCLBUTTONDOWN, sh_win_ht[direction], 0);
}

#elif defined(__APPLE__) && !defined(SH_IOS)

// performWindowResizeWithEvent: exists at runtime but is not in the public
// AppKit headers; declare the signature so -Wobjc-method-access stays quiet.
@interface NSWindow (EguiCrPrivateResize)
- (void)performWindowResizeWithEvent:(NSEvent *)event;
@end

void egui_cr_window_drag_start(void) {
    if (!sh_run_direct()) { sh_post_drag_start(); return; }
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return;
    NSEvent* ev = [NSApp currentEvent];
    if (ev) [win performWindowDragWithEvent:ev];
}

void egui_cr_window_resize_start(int direction) {
    if (!sh_run_direct()) { sh_post_resize_start(direction); return; }
    // NOTE: performWindowResizeWithEvent: needs the LIVE mouse-down
    // NSEvent, but this arrives through the mailbox (or frames) after
    // the press was consumed — AppKit gets a stale event and zooms a
    // borderless window to its remembered user frame instead of
    // tracking the pointer. The egui side no longer calls this on
    // macOS: window_frame.cr runs a client-side resize session
    // (set_position/set_size per frame). Kept for the port API.
    // The edge comes from the tracked event, not a direction code; the
    // borderless window keeps its resizable style bit.
    (void)direction;
    NSWindow* win = (NSWindow*)sapp_macos_get_window();
    if (!win) return;
    NSEvent* ev = [NSApp currentEvent];
    if (ev) [win performWindowResizeWithEvent:ev];
}

#else

void egui_cr_window_drag_start(void) {}
void egui_cr_window_resize_start(int direction) { (void)direction; }

#endif

// --- window shape (XShape / SetWindowRgn) -----------------------------------
//
// Binary per-pixel window shape from an 8-bit alpha mask (threshold
// 127): the cross-platform splash-screen primitive ("окно с картинкой
// разной формы"). Per-pixel translucency cannot rely on the GL swap
// chain — several X11 stacks (Mesa Xe + mutter among them) zero the
// framebuffer alpha before the compositor ever sees it — while a
// server-side shape clips output AND input deterministically, with or
// without a compositor. macOS keeps its native per-pixel alpha (the
// non-opaque NSWindow composites the GL alpha directly), so the shape
// is a no-op there.

unsigned char* egui_cr_image_alpha_mask(const char* path, int* w, int* h) {
    int n;
    unsigned char* data = stbi_load(path, w, h, &n, 4);
    if (!data) { *w = 0; *h = 0; return NULL; }
    size_t count = (size_t)(*w) * (size_t)(*h);
    unsigned char* mask = (unsigned char*)malloc(count);
    if (!mask) { stbi_image_free(data); *w = 0; *h = 0; return NULL; }
    for (size_t i = 0; i < count; i++) {
        mask[i] = data[i * 4 + 3] > 127 ? 255 : 0;
    }
    stbi_image_free(data);
    return mask;
}

void egui_cr_mem_free(void* p) { free(p); }

#if defined(_SAPP_LINUX)

#include <X11/extensions/shape.h>

void egui_cr_set_window_shape(const unsigned char* mask, int w, int h) {
    if (!sh_run_direct()) { sh_post_window_shape(mask, w, h); return; }
    Display* dpy = (Display*)sapp_x11_get_display();
    Window win = (Window)sapp_x11_get_window();
    if (!dpy || !win || !mask || w <= 0 || h <= 0) return;
    // Scanline runs of opaque pixels → YXBanded rectangles.
    int max_rects = 0;
    for (int y = 0; y < h; y++) {
        int x = 0;
        while (x < w) {
            if (mask[(size_t)y * w + x]) {
                int x0 = x;
                while (x < w && mask[(size_t)y * w + x]) x++;
                max_rects++;
                (void)x0;
            } else {
                x++;
            }
        }
    }
    XRectangle* rects = (XRectangle*)malloc(sizeof(XRectangle) * (size_t)(max_rects ? max_rects : 1));
    if (!rects) return;
    int n = 0;
    for (int y = 0; y < h; y++) {
        int x = 0;
        while (x < w) {
            if (mask[(size_t)y * w + x]) {
                int x0 = x;
                while (x < w && mask[(size_t)y * w + x]) x++;
                rects[n].x = (short)x0;
                rects[n].y = (short)y;
                rects[n].width = (short)(x - x0);
                rects[n].height = 1;
                n++;
            } else {
                x++;
            }
        }
    }
    XShapeCombineRectangles(dpy, win, ShapeBounding, 0, 0, rects, n,
                            ShapeSet, YXBanded);
    XShapeCombineRectangles(dpy, win, ShapeInput, 0, 0, rects, n,
                            ShapeSet, YXBanded);
    XFlush(dpy);
    free(rects);
}

#elif defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

void egui_cr_set_window_shape(const unsigned char* mask, int w, int h) {
    if (!sh_run_direct()) { sh_post_window_shape(mask, w, h); return; }
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd || !mask || w <= 0 || h <= 0) return;
    // count scanline runs first, then build an RGNDATA of RECTs
    DWORD count = 0;
    for (int y = 0; y < h; y++) {
        int x = 0;
        while (x < w) {
            if (mask[(size_t)y * w + x]) {
                while (x < w && mask[(size_t)y * w + x]) x++;
                count++;
            } else {
                x++;
            }
        }
    }
    DWORD size = sizeof(RGNDATAHEADER) + count * sizeof(RECT);
    RGNDATA* rd = (RGNDATA*)malloc(size);
    if (!rd) return;
    memset(rd, 0, size);
    rd->rdh.dwSize = sizeof(RGNDATAHEADER);
    rd->rdh.iType = RDH_RECTANGLES;
    rd->rdh.nCount = count;
    rd->rdh.nRgnSize = count * sizeof(RECT);
    rd->rdh.rcBound.right = (LONG)w;
    rd->rdh.rcBound.bottom = (LONG)h;
    RECT* r = (RECT*)rd->Buffer;
    DWORD n = 0;
    for (int y = 0; y < h; y++) {
        int x = 0;
        while (x < w) {
            if (mask[(size_t)y * w + x]) {
                int x0 = x;
                while (x < w && mask[(size_t)y * w + x]) x++;
                r[n].left = (LONG)x0;
                r[n].top = (LONG)y;
                r[n].right = (LONG)x;
                r[n].bottom = (LONG)y + 1;
                n++;
            } else {
                x++;
            }
        }
    }
    HRGN rgn = ExtCreateRegion(NULL, size, rd);
    free(rd);
    if (rgn) {
        // The region is owned by the window after this call.
        SetWindowRgn(hwnd, rgn, TRUE);
    }
}

#else

// macOS (and others): the window's own per-pixel alpha composites
// natively — no server-side shape needed.
void egui_cr_set_window_shape(const unsigned char* mask, int w, int h) {
    (void)mask; (void)w; (void)h;
}

#endif

// --- native file dialogs + window icon ---------------------------------------
//
// Win32 only; every other platform gets no-op stubs (the Crystal system
// ports fall back to their subprocess backends).
//
// File dialogs: the Vista IFileDialog (COM) — the Explorer-native picker,
// instant, no PowerShell/.NET startup cost. Show() blocks its thread, so
// the whole COM dance runs on a dedicated thread with its own STA; the
// Crystal side polls the done flag from the AsyncDialogs worker fiber
// (sleep-poll: the fiber yields, the frame loop keeps rendering).
//
// GUIDs are spelled out so the final link needs no uuid.lib.
#if defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <objbase.h>
#if defined(__MINGW32__)
#include <shobjidl.h> // mingw-w64 ships the pre-split umbrella header
#else
#include <shobjidl_core.h>
#endif
#include <stdlib.h>
#include <string.h>

static const CLSID sh_CLSID_FileOpenDialog =
    {0xDC1C5A9C,0xE88A,0x4dde,{0xA5,0xA1,0x60,0xF8,0x2A,0x20,0xAE,0xF7}};
static const CLSID sh_CLSID_FileSaveDialog =
    {0xC0B4E2F3,0xBA21,0x4773,{0x8D,0xBA,0x33,0x5E,0xC9,0x46,0xEB,0x8B}};
static const IID sh_IID_IFileDialog =
    {0x42f85136,0xdb7e,0x439c,{0x85,0xf1,0xe4,0x07,0x5d,0x13,0x5f,0xc8}};
static const IID sh_IID_IFileOpenDialog =
    {0xd57c7288,0xd4ad,0x4768,{0xbe,0x02,0x9d,0x96,0x95,0x32,0xd9,0x60}};
// sh_IID_IShellItem lives in the media-thumbnail section above — the
// earliest Windows COM section, so the IID is defined once for both
static const IID sh_IID_IShellItemArray =
    {0xb63ea76d,0x1f85,0x456f,{0xa1,0x9c,0x31,0x04,0xd0,0x10,0xa6,0xf2}};

typedef struct {
    int save;
    int multiple;            // multi-select open; ignored for save
    wchar_t title[512];
    wchar_t filter[2048];  // "name\0pattern\0name\0pattern\0\0" (utf-16)
    wchar_t directory[1024];
    wchar_t file_name[512]; // default file name (save dialog)
    wchar_t result[8192];   // picked path (newline-joined when multiple);
                            // empty on cancel/failure
    volatile LONG done;     // 0 running, 1 finished
    HANDLE thread;
} sh_file_dialog_t;

static void sh_run_com_dialog(sh_file_dialog_t* r) {
    r->result[0] = 0;
    HRESULT hr_init = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(hr_init) && hr_init != RPC_E_CHANGED_MODE) return;
    IFileDialog* dlg = NULL;
    const CLSID* clsid = r->save ? &sh_CLSID_FileSaveDialog : &sh_CLSID_FileOpenDialog;
    if (SUCCEEDED(CoCreateInstance(clsid, NULL, CLSCTX_INPROC_SERVER,
                                   &sh_IID_IFileDialog, (void**)&dlg))) {
        DWORD opts = 0;
        dlg->lpVtbl->GetOptions(dlg, &opts);
        opts |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST;
        if (r->save) opts |= FOS_OVERWRITEPROMPT;
        if (r->multiple && !r->save) opts |= FOS_ALLOWMULTISELECT;
        dlg->lpVtbl->SetOptions(dlg, opts);
        if (r->title[0]) dlg->lpVtbl->SetTitle(dlg, r->title);
        if (r->filter[0]) {
            // "name\0pattern\0" pairs → COMDLG_FILTERSPEC array
            COMDLG_FILTERSPEC specs[32];
            int n = 0;
            const wchar_t* p = r->filter;
            while (*p && n < 32) {
                specs[n].pszName = p;
                while (*p) p++;
                p++;
                if (!*p) break;
                specs[n].pszSpec = p;
                while (*p) p++;
                p++;
                n++;
            }
            if (n) dlg->lpVtbl->SetFileTypes(dlg, (UINT)n, specs);
        }
        if (r->directory[0]) {
            IShellItem* si = NULL;
            if (SUCCEEDED(SHCreateItemFromParsingName(r->directory, NULL,
                                                      &sh_IID_IShellItem, (void**)&si))) {
                dlg->lpVtbl->SetDefaultFolder(dlg, si);
                si->lpVtbl->Release(si);
            }
        }
        if (r->file_name[0]) dlg->lpVtbl->SetFileName(dlg, r->file_name);
        // Owner must live on the dialog thread for real modality — pass
        // NULL; the frame loop keeps running anyway (see AsyncDialogs).
        if (SUCCEEDED(dlg->lpVtbl->Show(dlg, NULL))) {
            if (r->multiple && !r->save) {
                // Multi-select: IFileOpenDialog::GetResults walks the
                // IShellItemArray, each SIGDN_FILESYSPATH joined into
                // the result with newlines (the multi wire format).
                IFileOpenDialog* fod = NULL;
                if (SUCCEEDED(dlg->lpVtbl->QueryInterface(
                        dlg, &sh_IID_IFileOpenDialog, (void**)&fod)) && fod) {
                    IShellItemArray* items = NULL;
                    if (SUCCEEDED(fod->lpVtbl->GetResults(fod, &items)) && items) {
                        DWORD count = 0;
                        size_t cap = sizeof(r->result) / sizeof(r->result[0]);
                        size_t off = 0;
                        r->result[0] = 0;
                        items->lpVtbl->GetCount(items, &count);
                        for (DWORD i = 0; i < count; i++) {
                            IShellItem* it = NULL;
                            if (SUCCEEDED(items->lpVtbl->GetItemAt(items, i, &it)) && it) {
                                PWSTR path = NULL;
                                if (SUCCEEDED(it->lpVtbl->GetDisplayName(
                                        it, SIGDN_FILESYSPATH, &path)) && path) {
                                    size_t len = wcslen(path);
                                    if (off + len + 1 < cap) {
                                        if (off) r->result[off++] = L'\n';
                                        wmemcpy(r->result + off, path, len);
                                        off += len;
                                        r->result[off] = 0;
                                    }
                                    CoTaskMemFree(path);
                                }
                                it->lpVtbl->Release(it);
                            }
                        }
                        items->lpVtbl->Release(items);
                    }
                    fod->lpVtbl->Release(fod);
                }
            } else {
                IShellItem* res = NULL;
                if (SUCCEEDED(dlg->lpVtbl->GetResult(dlg, &res))) {
                    PWSTR path = NULL;
                    if (SUCCEEDED(res->lpVtbl->GetDisplayName(res, SIGDN_FILESYSPATH,
                                                              &path)) && path) {
                        wcsncpy(r->result, path, 1023);
                        r->result[1023] = 0;
                        CoTaskMemFree(path);
                    }
                    res->lpVtbl->Release(res);
                }
            }
        }
        dlg->lpVtbl->Release(dlg);
    }
    if (SUCCEEDED(hr_init)) CoUninitialize();
}

static DWORD WINAPI sh_dialog_thread(LPVOID param) {
    sh_file_dialog_t* r = (sh_file_dialog_t*)param;
    sh_run_com_dialog(r);
    InterlockedExchange(&r->done, 1);
    return 0;
}

static void sh_wcsncpy(wchar_t* dst, const wchar_t* src, size_t cap) {
    if (!src) { dst[0] = 0; return; }
    wcsncpy(dst, src, cap - 1);
    dst[cap - 1] = 0;
}

void* egui_cr_file_dialog_start(int save, int multiple, const wchar_t* title,
                                const wchar_t* filter, const wchar_t* directory,
                                const wchar_t* file_name) {
    sh_file_dialog_t* r = (sh_file_dialog_t*)malloc(sizeof(sh_file_dialog_t));
    if (!r) return NULL;
    memset(r, 0, sizeof(*r));
    r->save = save;
    r->multiple = multiple;
    sh_wcsncpy(r->title, title, 512);
    sh_wcsncpy(r->filter, filter, 2048);
    sh_wcsncpy(r->directory, directory, 1024);
    sh_wcsncpy(r->file_name, file_name, 512);
    r->thread = CreateThread(NULL, 0, sh_dialog_thread, r, 0, NULL);
    if (!r->thread) { free(r); return NULL; }
    return r;
}

int egui_cr_file_dialog_done(void* handle) {
    if (!handle) return 1;
    return ((sh_file_dialog_t*)handle)->done;
}

const wchar_t* egui_cr_file_dialog_result(void* handle) {
    if (!handle) return L"";
    return ((sh_file_dialog_t*)handle)->result;
}

void egui_cr_file_dialog_free(void* handle) {
    if (!handle) return;
    sh_file_dialog_t* r = (sh_file_dialog_t*)handle;
    if (r->thread) {
        WaitForSingleObject(r->thread, INFINITE);
        CloseHandle(r->thread);
    }
    free(r);
}

void egui_cr_set_window_icon(const unsigned char* rgba, int w, int h) {
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd || !rgba || w <= 0 || h <= 0) return;
    BITMAPV5HEADER bi;
    memset(&bi, 0, sizeof(bi));
    bi.bV5Size = sizeof(bi);
    bi.bV5Width = w;
    bi.bV5Height = -h; // top-down rows
    bi.bV5Planes = 1;
    bi.bV5BitCount = 32;
    bi.bV5Compression = BI_BITFIELDS;
    bi.bV5RedMask = 0x00FF0000;
    bi.bV5GreenMask = 0x0000FF00;
    bi.bV5BlueMask = 0x000000FF;
    bi.bV5AlphaMask = 0xFF000000;
    void* bits = NULL;
    HDC dc = GetDC(NULL);
    HBITMAP color = CreateDIBSection(dc, (BITMAPINFO*)&bi, DIB_RGB_COLORS,
                                     &bits, NULL, 0);
    ReleaseDC(NULL, dc);
    if (!color) return;
    unsigned char* dst = (unsigned char*)bits;
    for (int i = 0; i < w * h; i++) { // RGBA → BGRA premultiplied-less
        dst[i*4+0] = rgba[i*4+2];
        dst[i*4+1] = rgba[i*4+1];
        dst[i*4+2] = rgba[i*4+0];
        dst[i*4+3] = rgba[i*4+3];
    }
    HBITMAP mask = CreateBitmap(w, h, 1, 1, NULL);
    ICONINFO ii;
    memset(&ii, 0, sizeof(ii));
    ii.fIcon = TRUE;
    ii.hbmColor = color;
    ii.hbmMask = mask;
    HICON icon = CreateIconIndirect(&ii);
    if (icon) {
        static HICON prev; // WM_SETICON takes ownership — track & free
        SendMessageW(hwnd, WM_SETICON, ICON_SMALL, (LPARAM)icon);
        SendMessageW(hwnd, WM_SETICON, ICON_BIG, (LPARAM)icon);
        if (prev) DestroyIcon(prev);
        prev = icon;
    }
    DeleteObject(color);
    DeleteObject(mask);
}

#else // !defined(_WIN32)

void* egui_cr_file_dialog_start(int save, int multiple, const wchar_t* title,
                                const wchar_t* filter, const wchar_t* directory,
                                const wchar_t* file_name) {
    (void)save; (void)multiple; (void)title; (void)filter; (void)directory;
    (void)file_name;
    return NULL; // no native backend — the ports use their subprocess path
}
int egui_cr_file_dialog_done(void* handle) { (void)handle; return 1; }
const wchar_t* egui_cr_file_dialog_result(void* handle) { (void)handle; return L""; }
void egui_cr_file_dialog_free(void* handle) { (void)handle; }
void egui_cr_set_window_icon(const unsigned char* rgba, int w, int h) {
    (void)rgba; (void)w; (void)h;
}

#endif

// --- detached render loop (loop_redesign.md) ---------------------------------
//
// Two threads, strict ownership (the alacritty/kitty split):
//
//   main thread (A) — ALL Crystal (GC, scheduler, app.update, PTY
//     fibers, tessellation). Never touches the window system or GL.
//   render thread (R) — a C thread in this shim owning the window, the
//     GL context and the swap (X connection + GLX on Linux; the window's
//     message thread + WGL on Win32). Runs sokol's own loop with C-only
//     callbacks: window events are flattened into a ring buffer (plus a
//     doorbell byte for A's scheduler); frames come from a latest-wins
//     FramePacket mailbox that A fills by tessellating the paint command
//     list into a flat op stream; R replays the packet through sokol_gl
//     and swaps.
//
// Effect: a blocking glXSwapBuffers (XWayland/mutter can stall ~1 s)
// degrades from "the whole app is frozen" to "a frame is late" — input
// accumulates in the ring, PTY fibers keep running, app.update keeps
// producing packets, and R presents the freshest one when the
// compositor lets go.
//
// Window-management calls from A (title, cursor, clipboard, move/resize,
// …) go through a small command mailbox executed on R's thread (the X
// connection on Linux / the window's message thread on Win32); clipboard
// get / position queries are synchronous (condvar reply). Texture
// creation/updates become delta ops INSIDE the packet (GL work happens
// only on R). Legacy single-thread mode (macOS, or EGUI_RENDER_THREAD=0
// on Linux/Win32) keeps the direct paths: every routed function checks
// sh_detached() and falls through to the original body.
#if defined(_SAPP_LINUX) || defined(_SAPP_WIN32) || defined(_SAPP_MACOS) || \
    defined(_SAPP_IOS) || defined(_SAPP_ANDROID) // detached section (primitives / doorbell / ring)

// --- portable primitives (thread / sync / atomics / doorbell) -----------------
//
// The loop needs: a thread for R, a mutex + condvar with a timed wait
// (the sync-mailbox roundtrips), relaxed atomics, and a one-byte doorbell
// R→A that A's Crystal scheduler can block on (evented). Linux maps those
// onto pthread + pipe. Win32: SRWLOCK + CONDITION_VARIABLE + CreateThread;
// the atomics onto Interlocked intrinsics (MSVC's C11 <stdatomic.h> needs
// /experimental:c11atomics); the doorbell onto a TCP loopback socket pair
// — anonymous pipes don't do overlapped IO, and Crystal's win32 scheduler
// (IOCP) adopts existing sockets only when they were created with
// WSA_FLAG_OVERLAPPED (see Socket's fd-constructor note in stdlib).
#if defined(_SAPP_LINUX) || defined(_SAPP_MACOS) || defined(_SAPP_IOS) || \
    defined(_SAPP_ANDROID)

#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <errno.h>
#include <time.h>
#include <limits.h>

#define SH_THREAD_LOCAL __thread
#define SH_MUTEX_STATIC_INIT PTHREAD_MUTEX_INITIALIZER
typedef _Atomic int sh_atom_i;
static int sh_ai_load(sh_atom_i* v) {
    return atomic_load_explicit(v, memory_order_relaxed);
}
static int sh_ai_xchg(sh_atom_i* v, int x) {
    return atomic_exchange(v, x);
}
static int sh_ai_xadd(sh_atom_i* v, int x) {
    return atomic_fetch_add(v, x);
}
static void sh_ai_store(sh_atom_i* v, int x) {
    atomic_store_explicit(v, x, memory_order_relaxed);
}
typedef pthread_mutex_t sh_mutex;
typedef pthread_cond_t sh_cond;
static void sh_mx_lock(sh_mutex* m)   { pthread_mutex_lock(m); }
static void sh_mx_unlock(sh_mutex* m) { pthread_mutex_unlock(m); }
static void sh_mx_init(sh_mutex* m)   { pthread_mutex_init(m, NULL); }
static void sh_mx_destroy(sh_mutex* m) { pthread_mutex_destroy(m); }
static void sh_cv_init(sh_cond* c)    { pthread_cond_init(c, NULL); }
static void sh_cv_signal(sh_cond* c)  { pthread_cond_signal(c); }
static void sh_cv_destroy(sh_cond* c) { pthread_cond_destroy(c); }
static double sh_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}
// Wait on c (m held) until the monotonic *deadline*; 0 = signalled,
// -1 = timeout. pthread wants an absolute CLOCK_REALTIME abstime, so the
// remaining time is converted onto that clock first.
static int sh_cv_wait_until(sh_cond* c, sh_mutex* m, double deadline) {
    double left = deadline - sh_now();
    if (left <= 0.0) return -1;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    double at = (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9 + left;
    ts.tv_sec = (time_t)at;
    ts.tv_nsec = (long)((at - (double)ts.tv_sec) * 1e9);
    return pthread_cond_timedwait(c, m, &ts) == 0 ? 0 : -1;
}
typedef pthread_t sh_thread;
static int sh_thread_create(sh_thread* t, void* (*fn)(void*)) {
    return pthread_create(t, NULL, fn, NULL) == 0 ? 0 : -1;
}
static void sh_thread_join(sh_thread t) { pthread_join(t, NULL); }

#else // _SAPP_WIN32

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#define SH_THREAD_LOCAL __declspec(thread)
#define SH_MUTEX_STATIC_INIT SRWLOCK_INIT
typedef long sh_atom_i; // Interlocked* intrinsics: aligned 32-bit longs
static int sh_ai_load(sh_atom_i* v) {
    return (int)*v; // relaxed load: plain read of an aligned 32-bit value
}
static int sh_ai_xchg(sh_atom_i* v, int x) {
    return (int)_InterlockedExchange(v, (long)x);
}
static int sh_ai_xadd(sh_atom_i* v, int x) {
    return (int)_InterlockedExchangeAdd(v, (long)x);
}
static void sh_ai_store(sh_atom_i* v, int x) { (void)sh_ai_xchg(v, x); }
typedef SRWLOCK sh_mutex;
typedef CONDITION_VARIABLE sh_cond;
static void sh_mx_lock(sh_mutex* m)   { AcquireSRWLockExclusive(m); }
static void sh_mx_unlock(sh_mutex* m) { ReleaseSRWLockExclusive(m); }
static void sh_mx_init(sh_mutex* m)   { InitializeSRWLock(m); }
static void sh_mx_destroy(sh_mutex* m) { (void)m; }
static void sh_cv_init(sh_cond* c)    { InitializeConditionVariable(c); }
static void sh_cv_signal(sh_cond* c)  { WakeConditionVariable(c); }
static void sh_cv_destroy(sh_cond* c) { (void)c; }
static double sh_now(void) {
    LARGE_INTEGER f, c;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart / (double)f.QuadPart;
}
static int sh_cv_wait_until(sh_cond* c, sh_mutex* m, double deadline) {
    double left = deadline - sh_now();
    if (left <= 0.0) return -1;
    DWORD ms = (DWORD)(left * 1000.0 + 0.5);
    return SleepConditionVariableSRW(c, m, ms, 0) ? 0 : -1;
}
typedef HANDLE sh_thread;
static void* (*sh_thread_fn)(void*); // the one thread spawned: R
static DWORD WINAPI sh_thread_trampoline(LPVOID param) {
    sh_thread_fn(param);
    return 0;
}
static int sh_thread_create(sh_thread* t, void* (*fn)(void*)) {
    sh_thread_fn = fn;
    *t = CreateThread(NULL, 0, sh_thread_trampoline, NULL, 0, NULL);
    return *t ? 0 : -1;
}
static void sh_thread_join(sh_thread t) {
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
}

#endif // platform primitives

static sh_atom_i g_detached = 0;      // 1 once egui_cr_start spawned R
static sh_atom_i g_app_dead = 0;      // 1 once R's sokol loop ended
// True on the render thread (used to keep mailbox-executed calls on the
// direct path instead of re-posting into the mailbox).
static SH_THREAD_LOCAL int sh_on_render_thread = 0;

static int sh_detached(void) {
    return sh_ai_load(&g_detached) != 0;
}
static int sh_run_direct(void) {
    return !sh_detached() || sh_on_render_thread;
}

// EGUI_SHOT capture for the legacy (single-thread) path — same PPM
// output as the render-thread sh_shot, driven from egui_cr_end_pass.
static void sh_shot_legacy(void);

// ---- wake doorbell (R → A for Crystal's scheduler) --------------------------
// One byte per signal; tags distinguish init/quit from plain event
// doorbells (SH_WAKE_* — defined near the top of the file). Non-blocking
// writes: a full pipe/socket just means A is behind and will drain
// everything in one read anyway.

#if defined(_SAPP_LINUX) || defined(_SAPP_MACOS) || defined(_SAPP_IOS) || \
    defined(_SAPP_ANDROID)
static int g_a_pipe[2] = {-1, -1}; // [0] = A's read end, [1] = R's write
static void sh_wake_a(unsigned char tag) {
    if (g_a_pipe[1] < 0) return;
    char c = (char)tag;
    ssize_t n = write(g_a_pipe[1], &c, 1);
    (void)n;
}
// Called from any Crystal fiber (Context#request_repaint wake hook): the
// main loop must leave its blocking doorbell read and produce a frame.
void egui_cr_wake_main(void) { sh_wake_a(SH_WAKE_EVENTS); }

// Open the doorbell. Returns A's end (a nonblocking pipe fd), -1 on
// failure. R's write end lands in g_a_pipe[1].
static intptr_t sh_doorbell_open(void) {
#if defined(__APPLE__)
    // macOS has no pipe2 — pipe() + the two flags by hand.
    if (pipe(g_a_pipe) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(g_a_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(g_a_pipe[i], F_SETFL, fl | O_NONBLOCK);
        fcntl(g_a_pipe[i], F_SETFD, FD_CLOEXEC);
    }
#else
    if (pipe2(g_a_pipe, O_NONBLOCK | O_CLOEXEC) != 0) return -1;
#endif
    return g_a_pipe[0];
}
static void sh_doorbell_close_a(intptr_t a_end) {
    if (a_end >= 0) close((int)a_end);
    if (g_a_pipe[1] >= 0) close(g_a_pipe[1]);
    g_a_pipe[0] = g_a_pipe[1] = -1;
}
// Non-blocking drain of A's end: up to cap bytes into buf, returns the
// total drained (0 when nothing is pending).
static int sh_doorbell_drain(intptr_t a_end, unsigned char* buf, int cap) {
    int total = 0;
    while (total < cap) {
        ssize_t n = read((int)a_end, buf + total, (size_t)(cap - total));
        if (n <= 0) break;
        total += (int)n;
    }
    return total;
}
#else // _SAPP_WIN32: TCP loopback pair

static SOCKET g_r_sock = INVALID_SOCKET; // R's write end
// Set when A (Crystal) provided R's write end itself: Crystal's IOCP
// scheduler never wakes an evented read on a foreign socket, so on
// Win32 the pair is created Crystal-side and the peer fd is handed
// over here before egui_cr_start.
static int g_doorbell_peer = 0;
void egui_cr_doorbell_set_peer(intptr_t fd) {
    g_r_sock = (SOCKET)fd;
    g_doorbell_peer = 1;
}
static void sh_wake_a(unsigned char tag) {
    if (g_r_sock == INVALID_SOCKET) return;
    char c = (char)tag;
    int n = send(g_r_sock, &c, 1, 0);
    (void)n;
}
// Called from any Crystal fiber (Context#request_repaint wake hook): the
// main loop must leave its blocking doorbell read and produce a frame.
void egui_cr_wake_main(void) { sh_wake_a(SH_WAKE_EVENTS); }

// A loopback TCP pair for the C-owned path (Linux keeps its pipe; this
// is the Win32 fallback when no peer was provided). NOTE: Crystal's
// IOCP scheduler will not wake an evented read on this foreign socket —
// on Win32 the pair must come from Crystal (egui_cr_doorbell_set_peer).
static intptr_t sh_doorbell_open(void) {
    if (g_doorbell_peer) return 0; // pair owned by Crystal; A keeps its end
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return -1;
    SOCKET srv = WSASocketW(AF_INET, SOCK_STREAM, 0, NULL, 0, WSA_FLAG_OVERLAPPED);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    int one = 1;
    if (srv == INVALID_SOCKET ||
        setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, (const char*)&one, sizeof one) != 0 ||
        bind(srv, (struct sockaddr*)&addr, sizeof addr) != 0 ||
        listen(srv, 1) != 0) {
        if (srv != INVALID_SOCKET) closesocket(srv);
        return -1;
    }
    struct sockaddr_in bound;
    int bound_len = (int)sizeof bound;
    if (getsockname(srv, (struct sockaddr*)&bound, &bound_len) != 0) {
        closesocket(srv);
        return -1;
    }
    SOCKET a = WSASocketW(AF_INET, SOCK_STREAM, 0, NULL, 0, WSA_FLAG_OVERLAPPED);
    if (a == INVALID_SOCKET ||
        connect(a, (struct sockaddr*)&bound, sizeof bound) != 0) {
        if (a != INVALID_SOCKET) closesocket(a);
        closesocket(srv);
        return -1;
    }
    // R's end may be a plain socket: only A's end goes through Crystal's
    // IOCP event loop (blocking mode set by Socket's fd constructor).
    SOCKET r = accept(srv, NULL, NULL);
    closesocket(srv);
    if (r == INVALID_SOCKET) {
        closesocket(a);
        return -1;
    }
    g_r_sock = r;
    return (intptr_t)a;
}
static void sh_doorbell_close_a(intptr_t a_end) {
    if (a_end >= 0) closesocket((SOCKET)a_end);
    if (g_r_sock != INVALID_SOCKET) { closesocket(g_r_sock); g_r_sock = INVALID_SOCKET; }
}
// The socket stays in blocking mode for A's evented reads; peek the
// pending byte count (FIONREAD) and recv exactly that — a blocking recv
// of known-available bytes returns immediately, which is the nonblocking
// drain this needs.
static int sh_doorbell_drain(intptr_t a_end, unsigned char* buf, int cap) {
    int total = 0;
    while (total < cap) {
        u_long avail = 0;
        if (ioctlsocket((SOCKET)a_end, FIONREAD, &avail) != 0 || avail == 0) break;
        int want = (int)avail;
        if (want > cap - total) want = cap - total;
        int n = recv((SOCKET)a_end, (char*)buf + total, want, 0);
        if (n <= 0) break;
        total += n;
    }
    return total;
}
#endif // doorbell platform

// ---- input event ring --------------------------------------------------------
// The 9-field flat tuple sh_event_cb already produces, plus an optional
// malloc'd payload (FILES_DROPPED path list). Overflow drops the OLDEST
// record — latest pointer positions matter, and a 1 s swap stall
// produces at most a few hundred events.
typedef struct {
    int type;
    float mx, my, sx, sy;
    unsigned mods, mouse_button, key_code, char_code;
    void* payload;
} sh_event_rec_t;

typedef struct {
    int count;
    char* paths[8]; // max_dropped_files in the sapp_desc
} sh_drop_payload_t;

#define SH_RING_CAP 8192
static sh_event_rec_t g_ring[SH_RING_CAP];
static size_t g_ring_head = 0, g_ring_tail = 0; // head=write, tail=read
static sh_mutex g_ring_mx = SH_MUTEX_STATIC_INIT;

static void sh_drop_payload_free(sh_drop_payload_t* p) {
    if (!p) return;
    for (int i = 0; i < p->count; i++) free(p->paths[i]);
    free(p);
}

static void sh_ring_push(const sh_event_rec_t* rec) {
    sh_mx_lock(&g_ring_mx);
    size_t next = (g_ring_head + 1) % SH_RING_CAP;
    if (next == g_ring_tail) { // full — drop the oldest
        sh_drop_payload_free((sh_drop_payload_t*)g_ring[g_ring_tail].payload);
        g_ring[g_ring_tail].payload = NULL;
        g_ring_tail = (g_ring_tail + 1) % SH_RING_CAP;
        next = (g_ring_head + 1) % SH_RING_CAP;
    }
    g_ring[g_ring_head] = *rec;
    g_ring_head = next;
    sh_mx_unlock(&g_ring_mx);
}

// A-side: pop up to `cap` records into `out` (payloads become the
// caller's — free each with egui_cr_drop_payload_free).
int egui_cr_events_pop(sh_event_rec_t* out, int cap) {
    int n = 0;
    sh_mx_lock(&g_ring_mx);
    while (n < cap && g_ring_tail != g_ring_head) {
        out[n++] = g_ring[g_ring_tail];
        g_ring[g_ring_tail].payload = NULL;
        g_ring_tail = (g_ring_tail + 1) % SH_RING_CAP;
    }
    sh_mx_unlock(&g_ring_mx);
    return n;
}

void egui_cr_drop_payload_free(void* payload) {
    sh_drop_payload_free((sh_drop_payload_t*)payload);
}

#if defined(__APPLE__) && !defined(SH_IOS)
// The ShPinch category (top of file) emits the trackpad pinch here:
// legacy — straight into Crystal's callback; detached — into the ring
// (this runs on the AppKit main thread, A's worker drains the ring).
static void sh_mac_pinch(float factor) {
    if (sh_detached()) {
        sh_event_rec_t rec;
        memset(&rec, 0, sizeof rec);
        rec.type = SH_EVENT_PINCH;
        rec.mx = g_mac_mx;
        rec.my = g_mac_my;
        rec.sx = factor;
        sh_ring_push(&rec);
        sh_wake_a(SH_WAKE_EVENTS);
        return;
    }
    g_event(SH_EVENT_PINCH, g_mac_mx, g_mac_my, factor, 0.0f, 0, 0, 0, 0);
}
#endif

#if defined(SH_IOS)
// The iOS twin of sh_mac_pinch's routing: every synthesized touch /
// pointer / pinch / resize event goes straight to Crystal's callback on
// the legacy single-thread loop, into the event ring (plus a doorbell
// wake) when detached — this runs on the UIKit main thread either way,
// A's worker drains the ring.
static void sh_ios_emit(int type, float mx, float my, float sx, float sy,
                        unsigned mods) {
    if (sh_detached()) {
        sh_event_rec_t rec;
        memset(&rec, 0, sizeof rec);
        rec.type = type;
        rec.mx = mx;
        rec.my = my;
        rec.sx = sx;
        rec.sy = sy;
        rec.mods = mods;
        sh_ring_push(&rec);
        sh_wake_a(SH_WAKE_EVENTS);
        return;
    }
    if (g_event) g_event(type, mx, my, sx, sy, mods, 0, 0, 0);
}
#endif

#if defined(__ANDROID__)
// The definition of the touch-synthesis router declared above (the twin
// of sh_ios_emit): legacy — straight into Crystal's callback; the
// detached loop — into the event ring (this runs on sokol's C loop
// thread, A's worker drains the ring).
static void sh_android_emit(int type, float mx, float my, float sx, float sy,
                            unsigned mods) {
    if (sh_detached()) {
        sh_event_rec_t rec;
        memset(&rec, 0, sizeof rec);
        rec.type = type;
        rec.mx = mx;
        rec.my = my;
        rec.sx = sx;
        rec.sy = sy;
        rec.mods = mods;
        sh_ring_push(&rec);
        sh_wake_a(SH_WAKE_EVENTS);
        return;
    }
    if (g_event) g_event(type, mx, my, sx, sy, mods, 0, 0, 0);
}
#endif

// Time of the last RESIZED event (R thread only — event_cb and
// frame_cb both run there). While fresh, sh_rt_frame waits a few ms
// for A's real-size packet instead of presenting a stale-size frame.
static double g_rsz_at = -1e9;

// IDLE_NOT_FOCUSED.md: window focus/minimize state (R thread —
// event_cb and frame_cb both run there). An unfocused or minimized
// window replays its last packet at most once per second instead of
// every vsync tick — ten idle windows must not fight for the GPU.
static int g_win_focused = 1;   // optimistic default until the first event
static int g_win_iconified = 0;
static double g_rt_last_draw = -1e9;
// Swapchain refresh budget: a double-buffered swap alternates buffers,
// so after a content change lands in ONE buffer the no-damage presents
// of the other keep showing the PREVIOUS frame for a tick — visible as
// old/new ghosting on an unfocused window (no replays in between). A
// fresh packet buys one extra replay on the following tick, drawing the
// second buffer too; both then hold the current content and the
// no-damage presents are truly damage-free again.
static int g_pkt_refresh = 0;

// Composited scroll (defined with the packet section below — needs
// g_pkt_last): try to serve a wheel event on the render thread, and
// advance live flings once per tick before the replay presents them.
static int sh_scroll_consume(const sapp_event* ev);
static void sh_scroll_fling_tick(void);

#if defined(SH_IOS)
// iOS detached helpers (defined with the iOS sysports section below):
// the any-thread display-link unpause, and its public wake entry.
static void sh_ios_unpause(void);
void egui_cr_ios_wake(void);
#endif

static void sh_rt_event_cb(const sapp_event* ev) {
#if defined(SH_IOS)
    // iOS twin of sh_event_cb's pre-pass: touch synthesis (the synthesized
    // pointer/pinch events route through sh_ios_emit into the ring) and
    // the RESIZED dedupe (sokol's UIKit backend repeats RESIZED while its
    // portrait-derived dims disagree with the rotated drawable — the real
    // change is emitted by sh_ios_sync_dims). Any event also un-pauses the
    // display link: A is about to produce a frame for it, and a paused R
    // would never present that frame.
    if (ev->type >= SAPP_EVENTTYPE_TOUCHES_BEGAN &&
        ev->type <= SAPP_EVENTTYPE_TOUCHES_CANCELLED) {
        sh_ios_handle_touch(ev);
        sh_ios_unpause();
        return;
    }
    if (ev->type == SAPP_EVENTTYPE_RESIZED) {
        static int seen_w = -1, seen_h = -1;
        if ((int)ev->window_width == seen_w &&
            (int)ev->window_height == seen_h) {
            return;
        }
        seen_w = (int)ev->window_width;
        seen_h = (int)ev->window_height;
    }
    sh_ios_unpause();
#endif
    // Composited scroll: a wheel over a scroll layer is consumed HERE
    // — the replay translates by the applied offset and A gets a wake
    // (not the event) for its catch-up frame. Ctrl+wheel, blockers
    // (textareas, …) and misses fall through to the ring as always.
    if (sh_scroll_consume(ev)) {
        sh_wake_a(SH_WAKE_EVENTS);
        return;
    }
    // Close-to-tray (see sh_intercept_close): must run HERE, in the
    // callback, while sapp_cancel_quit can still act — draining the
    // ring later would find the window already gone.
    sh_intercept_close(ev);
    // Stamp interactive resizes (R thread): frame_cb runs after event
    // processing in the same tick, and sh_rt_frame uses the stamp to
    // wait for A's real-size packet — see the resize draw-sync there.
    if (ev->type == SAPP_EVENTTYPE_RESIZED) g_rsz_at = sh_now();
    // Focus/minimize tracking for the 1 fps unfocused gate (see
    // sh_rt_frame): sokol delivers these on all desktops — X11 core
    // FocusIn/Out + _NET_WM_STATE, Win32 WM_ACTIVATE/WM_SIZE, macOS
    // key-window + miniaturize notifications.
    switch (ev->type) {
        case SAPP_EVENTTYPE_FOCUSED:   g_win_focused = 1;   break;
        case SAPP_EVENTTYPE_UNFOCUSED: g_win_focused = 0;   break;
        case SAPP_EVENTTYPE_ICONIFIED: g_win_iconified = 1; break;
        case SAPP_EVENTTYPE_RESTORED:  g_win_iconified = 0; break;
#if defined(__ANDROID__)
        // Android has no ICONIFIED/RESTORED: the background/suspend pair
        // is SUSPENDED/RESUMED. While suspended the choreographer stops
        // anyway (should_update false); mapping them keeps the unfocused
        // gate honest for the suspended-but-still-ticking window edge.
        case SAPP_EVENTTYPE_SUSPENDED: g_win_iconified = 1; break;
        case SAPP_EVENTTYPE_RESUMED:   g_win_iconified = 0; break;
#endif
        default: break;
    }
#if defined(__APPLE__) && !defined(SH_IOS)
    // Last mouse position for the trackpad-pinch category (see the
    // ShPinch block at the top of the file) — same contract as the
    // legacy sh_event_cb.
    g_mac_mx = ev->mouse_x;
    g_mac_my = ev->mouse_y;
#endif
    sh_event_rec_t rec;
    memset(&rec, 0, sizeof rec);
    rec.type = (int)ev->type;
    rec.mx = ev->mouse_x;
    rec.my = ev->mouse_y;
    rec.sx = ev->scroll_x;
    rec.sy = ev->scroll_y;
    rec.mods = ev->modifiers;
    rec.mouse_button = (unsigned)ev->mouse_button;
    rec.key_code = (unsigned)ev->key_code;
    rec.char_code = ev->char_code;
    if (ev->type == SAPP_EVENTTYPE_FILES_DROPPED) {
        int count = sapp_get_num_dropped_files();
        if (count > 8) count = 8;
        sh_drop_payload_t* p =
            (sh_drop_payload_t*)calloc(1, sizeof(sh_drop_payload_t));
        if (p) {
            for (int i = 0; i < count; i++) {
                const char* path = sapp_get_dropped_file_path(i);
                p->paths[i] = path ? strdup(path) : NULL;
            }
            p->count = count;
            rec.payload = p;
        }
    }
    sh_ring_push(&rec);
    sh_wake_a(SH_WAKE_EVENTS);
}

// ---- A → R window command mailbox -------------------------------------------
// Every X-touching entry point on A posts a command instead; R executes
// the queue at the top of each render tick (before the pass, on its own
// connection). Synchronous queries (clipboard get, window position)
// wait on a per-command condvar for R's reply.
typedef enum {
    SH_CMD_WINDOW_SIZE, SH_CMD_WINDOW_POS, SH_CMD_DECOR, SH_CMD_OPACITY,
    SH_CMD_MINIMIZE, SH_CMD_MAXIMIZE, SH_CMD_RESTORE, SH_CMD_TOGGLE_FS,
    SH_CMD_DRAG, SH_CMD_RESIZE, SH_CMD_SHAPE, SH_CMD_CURSOR,
    SH_CMD_CURSOR_IMG, SH_CMD_TITLE, SH_CMD_CLIP_SET, SH_CMD_CLEAR_COLOR,
    SH_CMD_QUIT, SH_CMD_CENTER, SH_CMD_FOCUS, SH_CMD_HIDE, SH_CMD_SHOW,
    // close-to-tray policy flag (see g_hide_on_close)
    SH_CMD_HIDE_ON_CLOSE,
    // refuse-quit policy flag (see g_block_quit)
    SH_CMD_BLOCK_QUIT,
    // synchronous (condvar reply)
    SH_CMD_CLIP_GET, SH_CMD_WIN_POS_GET, SH_CMD_SCREEN_SIZE,
    SH_CMD_WIN_SIZE_GET,
    SH_CMD_IS_FULLSCREEN,
} sh_cmd_kind;

typedef struct {
    sh_cmd_kind kind;
    int a, b, c, d;
    float f;
    void* ptr;      // malloc'd copy (string / rgba / mask), owned by the cmd
    size_t size;
    // sync reply (filled by R)
    int sync;
    int done;
    // waiter handoff handshake (all under c->mx — see sh_cmd_roundtrip):
    // handoff = the waiter is done with the cmd (success or timeout);
    // r_checked = R's drain already looked, so the waiter frees instead.
    int handoff;
    int r_checked;
    int r_int, r_a, r_b;
    char* r_str;    // strdup'd; the caller frees with egui_cr_mem_free
    sh_mutex mx;
    sh_cond cv;
} sh_cmd_t;

#define SH_CMD_CAP 128
// The queue stores POINTERS to heap commands: a sync waiter parks on the
// cmd's own mx/cv, so R's reply must signal THAT object. (The old by-
// value queue copied the struct — the reply woke a copy's condvar and
// the waiter's uninitialized-by-Darwin zeroed mutex made the wait fail
// outright on macOS: every egui_cr_fullscreen_q roundtrip returned 0,
// so the engine never learned the window went fullscreen.)
static sh_cmd_t* g_cmds[SH_CMD_CAP];
static int g_cmd_n = 0;
static sh_mutex g_cmd_mx = SH_MUTEX_STATIC_INIT;

static void sh_cmd_free(sh_cmd_t* c) {
    free(c->ptr);
    c->ptr = NULL;
}

// Post an async command; takes ownership of `ptr`.
static void sh_cmd_post_async(sh_cmd_kind kind, int a, int b, int c, int d,
                              float f, void* ptr, size_t size) {
    sh_cmd_t* cmd = (sh_cmd_t*)calloc(1, sizeof *cmd);
    if (!cmd) { free(ptr); return; } // OOM: drop the request
    cmd->kind = kind; cmd->a = a; cmd->b = b; cmd->c = c; cmd->d = d;
    cmd->f = f; cmd->ptr = ptr; cmd->size = size;
    sh_mx_lock(&g_cmd_mx);
    if (g_cmd_n >= SH_CMD_CAP) { // queue full: drop the request
        sh_cmd_free(cmd);
        free(cmd);
    } else {
        g_cmds[g_cmd_n++] = cmd;
    }
    sh_mx_unlock(&g_cmd_mx);
}

static char* sh_strdup_n(const char* s) { return s ? strdup(s) : NULL; }

// Sync command round trip. Returns 0 on success, -1 on timeout / dead R
// (the reply stays zeroed — callers treat that as failure). The caller's
// struct is copied into a HEAP cmd (sync cmds carry no `ptr` payload —
// only r_* results, copied back on success); the queue holds the
// pointer, so R's #sh_cmd_reply signals the very mx/cv the waiter below
// parks on.
//
// Ownership handoff (all decisions under c->mx, so exactly one side
// frees): the waiter sets `handoff` when it is done with the cmd —
// success or timeout — and frees it itself only if R already ran its
// post-exec check (`r_checked`); otherwise R's drain sees `handoff` and
// frees. Dead R (process going down): leaks with the queue.
static int sh_cmd_roundtrip(sh_cmd_t* cmd) {
    sh_cmd_t* c = (sh_cmd_t*)calloc(1, sizeof *c);
    if (!c) return -1;
    *c = *cmd;
    c->sync = 1;
    sh_mx_init(&c->mx);
    sh_cv_init(&c->cv);
    sh_mx_lock(&g_cmd_mx);
    if (g_cmd_n >= SH_CMD_CAP) {
        sh_mx_unlock(&g_cmd_mx);
        sh_cv_destroy(&c->cv);
        sh_mx_destroy(&c->mx);
        free(c);
        return -1;
    }
    g_cmds[g_cmd_n++] = c;
    sh_mx_unlock(&g_cmd_mx);

    double deadline = sh_now() + 2.0; // a healthy tick is ~16 ms; 2 s covers a stall
    int ok = -1;
    int free_self = 0;
    sh_mx_lock(&c->mx);
    while (!c->done && sh_ai_load(&g_app_dead) == 0) {
        if (sh_cv_wait_until(&c->cv, &c->mx, deadline) != 0) break;
    }
    if (c->done) {
        ok = 0;
        // results back to the caller before giving up ownership
        cmd->r_int = c->r_int;
        cmd->r_a = c->r_a;
        cmd->r_b = c->r_b;
        cmd->r_str = c->r_str;
        c->r_str = NULL;
    }
    c->handoff = 1;
    free_self = c->r_checked;
    sh_mx_unlock(&c->mx);
    if (free_self) {
        sh_cv_destroy(&c->cv);
        sh_mx_destroy(&c->mx);
        free(c);
    }
    return ok;
}

static void sh_cmd_reply(sh_cmd_t* c) {
    sh_mx_lock(&c->mx);
    c->done = 1;
    sh_cv_signal(&c->cv);
    sh_mx_unlock(&c->mx);
}

static void sh_cmd_exec(sh_cmd_t* c) {
    switch (c->kind) {
    case SH_CMD_WINDOW_SIZE:  egui_cr_set_window_size(c->a, c->b); break;
    case SH_CMD_WINDOW_POS:   egui_cr_set_window_position(c->a, c->b); break;
    case SH_CMD_DECOR:        egui_cr_set_decorations(c->a); break;
    case SH_CMD_OPACITY:      egui_cr_set_window_opacity(c->f); break;
    case SH_CMD_MINIMIZE:     egui_cr_window_minimize(); break;
    case SH_CMD_MAXIMIZE:     egui_cr_window_maximize(); break;
    case SH_CMD_RESTORE:      egui_cr_window_restore(); break;
    case SH_CMD_FOCUS:        egui_cr_window_focus(); break;
    case SH_CMD_HIDE:         egui_cr_window_hide(); break;
    case SH_CMD_SHOW:         egui_cr_window_show(); break;
    case SH_CMD_HIDE_ON_CLOSE: g_hide_on_close = c->a; break;
    case SH_CMD_BLOCK_QUIT:   g_block_quit = c->a; break;
    case SH_CMD_TOGGLE_FS:    sapp_toggle_fullscreen(); break;
    case SH_CMD_DRAG:         egui_cr_window_drag_start(); break;
    case SH_CMD_RESIZE:       egui_cr_window_resize_start(c->a); break;
    case SH_CMD_SHAPE:        egui_cr_set_window_shape(c->ptr, c->a, c->b); break;
    case SH_CMD_CURSOR:       egui_cr_set_cursor((const char*)c->ptr); break;
    case SH_CMD_CURSOR_IMG:   egui_cr_set_cursor_image(c->ptr, c->a, c->b,
                                                       c->c, c->d); break;
    case SH_CMD_TITLE:        sapp_set_window_title((const char*)c->ptr); break;
    case SH_CMD_CLIP_SET:     sapp_set_clipboard_string((const char*)c->ptr); break;
    case SH_CMD_CLEAR_COLOR: {
        float* rgba = (float*)c->ptr; // r,g,b,a — alpha unused by the X sync
        #if defined(_SAPP_LINUX)
        sh_x11_sync_window_background(rgba[0], rgba[1], rgba[2]);
        #else
        (void)rgba; // no server-side window background on Win32
        #endif
        break;
    }
    case SH_CMD_QUIT:         sapp_quit(); break;
    case SH_CMD_CENTER:       egui_cr_window_center(); break;
    case SH_CMD_CLIP_GET: {
        const char* s = sapp_get_clipboard_string();
        if (getenv("EGUI_CLIP_DEBUG"))
            fprintf(stderr, "[clip] R exec get: '%s'\n", s ? s : "(null)");
        c->r_str = sh_strdup_n(s && s[0] ? s : NULL);
        sh_cmd_reply(c);
        return; // sync: reply instead of free
    }
    case SH_CMD_WIN_POS_GET: {
        int x = 0, y = 0;
        c->r_int = egui_cr_window_position(&x, &y);
        c->r_a = x; c->r_b = y;
        sh_cmd_reply(c);
        return;
    }
    case SH_CMD_WIN_SIZE_GET: {
        int w = 0, h = 0;
        c->r_int = egui_cr_window_size(&w, &h);
        c->r_a = w; c->r_b = h;
        sh_cmd_reply(c);
        return;
    }
    case SH_CMD_SCREEN_SIZE: {
        int w = 0, h = 0;
        egui_cr_screen_size(&w, &h);
        c->r_a = w; c->r_b = h;
        sh_cmd_reply(c);
        return;
    }
    case SH_CMD_IS_FULLSCREEN:
        c->r_int = sapp_is_fullscreen();
        sh_cmd_reply(c);
        return;
    }
    sh_cmd_free(c); // async payload: freed here, the struct by the drain
    if (c->sync) sh_cmd_reply(c); // unreachable for the async set
}

// R's queue drain: exec each HEAP cmd in order. Sync cmds are replied
// inside exec; ownership is settled under c->mx (see sh_cmd_roundtrip) —
// freed here once the waiter handed off, marked r_checked otherwise so
// the waiter frees itself. Async cmds are freed here.
static void sh_cmds_run(void) {
    sh_cmd_t* batch[SH_CMD_CAP];
    int n;
    sh_mx_lock(&g_cmd_mx);
    n = g_cmd_n;
    memcpy(batch, g_cmds, sizeof(sh_cmd_t*) * (size_t)n);
    g_cmd_n = 0;
    sh_mx_unlock(&g_cmd_mx);
    for (int i = 0; i < n; i++) {
        sh_cmd_t* c = batch[i];
        sh_cmd_exec(c);
        if (!c->sync) {
            free(c);
            continue;
        }
        // sync: free only when the waiter already handed off; else the
        // waiter frees itself (r_checked) once it wakes / times out
        int drop = 0;
        sh_mx_lock(&c->mx);
        if (c->handoff) drop = 1;
        else c->r_checked = 1;
        sh_mx_unlock(&c->mx);
        if (drop) {
            sh_cv_destroy(&c->cv);
            sh_mx_destroy(&c->mx);
            sh_cmd_free(c);
            free(c);
        }
    }
}

// ---- FramePacket: flat draw list + texture deltas ----------------------------
//
// A tessellates the paint command list into a flat opcode stream (the
// same sgl calls the single-threaded path made, serialized) plus two
// ordered texture-delta lists (pre-pass: create/update; post-pass:
// destroy — a texture drawn by this packet dies only after the NEXT
// packet's draws, never before its own). Latest-wins mailbox: A may
// publish freely; R takes the freshest packet each tick and drops stale
// ones (their pre-ops are superseded; their destroy-ops are spliced
// forward so evictions never get lost).
typedef struct {
    sh_texop_kind kind;
    uint32_t id;
    int w, h;
    int stream;  // CREATE: SG_USAGE stream (video surfaces)
    void* data;  // CREATE/UPDATE: malloc'd copy (CREATE may be NULL)
    size_t size;
    int r8;      // glyph-atlas coverage (R8); RGBA user textures leave 0
} sh_texop_t;

#if defined(SOKOL_VULKAN)
// Free one texop: VIDEOFRAME carries an OWNED fd in its payload — the
// dma-buf kernel ref drops with it (the mapped AVFrame holds another).
static void sh_texop_free(sh_texop_t* op) {
    if (op->kind == SH_TEX_VIDEOFRAME && op->data) {
        int fd = ((sh_video_frame_t*)op->data)->fd;
        if (fd >= 0) { close(fd); g_zc_fd_close++; sh_zc_live_del(fd); }
    }
    free(op->data);
}
#else
#define sh_texop_free(op) free((op)->data)
#endif

enum {
    SH_OP_SCISSOR, SH_OP_PIPE, SH_OP_PIPE_POP, SH_OP_TEX, SH_OP_TEX_ON,
    SH_OP_TEX_OFF, SH_OP_BEGIN, SH_OP_END, SH_OP_V, SH_OP_VT,
    SH_OP_MESH3D, SH_OP_SDF, SH_OP_CLIP_MASK, SH_OP_CLIP_UNMASK,
    SH_OP_XFORM, SH_OP_XFORM_POP, SH_OP_TEXT,
    SH_OP_SCROLL_BEGIN, SH_OP_SCROLL_END, SH_OP_VIDEO, SH_OP_BLUR,
    SH_OP_SHADER, SH_OP_SCROLL_TEX,
};

// One composited scroll layer: rides the packet, indexed by
// SH_OP_SCROLL_BEGIN. Points space throughout; `ppp` of the packet
// converts to device pixels. `w*` is the fixed present-time window
// (viewport ∩ ambient clip at record), `o*` the offset the recorded
// geometry bakes in, `m*` the scroll range, `band_*` the overscan
// margin the content stays rasterized for (the applied offset may
// not leave [o - band, o + m + band]).
// GPU scroll (`texture`): `c*` is the FULL content size (points) and
// `gen` its version — the render thread rasterizes the bracket's ops
// ONCE into a persistent offscreen texture and presents a single
// quad whose uv window follows the live offset (see sh_scrtex_*).
typedef struct {
    uint64_t id;
    float wx, wy, ww, wh;
    float ox, oy;
    float mx, my;
    float band_x, band_y;
    float speed;
    float z;               // paint layer at record — hit-test priority
    int vertical, horizontal;
    int blocker;           // 1 = non-composited sink (textarea, …):
                           // never scrolled on R, only hit-tested so
                           // the wheel forwards to A instead
    float cw, ch;          // content extent, points (texture mode)
    unsigned gen;          // content version: rasterize on change
    int texture;           // 1 = GPU-scroll texture mode requested
} sh_scroll_t;

typedef struct {
    int fb_w, fb_h;
    float ppp;
    float clear[4];
    uint32_t* ops; int ops_len, ops_cap;
    sh_texop_t* pre;  int pre_n,  pre_cap;   // before the pass
    sh_texop_t* post; int post_n, post_cap;  // after the next pass
    sh_scroll_t* scrolls; int scrolls_n, scrolls_cap; // scroll-layer descriptors
    double stamp;         // A-side marker (EGUI_PRESENT_LOG) — see
                          // g_pkt_stamp; rides the mailbox with the packet
} sh_packet_t;

static sh_packet_t* g_build;    // A-side builder (between publishes)
static sh_packet_t* g_pkt;      // mailbox slot: latest, maybe unconsumed
static sh_packet_t* g_pkt_last; // R-owned: replay source
// PERFECT_SCROLL (produce-window margin): A is inside produce_frame
// right now (set around the a_loop's produce block). R's packet take
// waits on the mailbox cv up to 2 ms when this is set: the produce
// window — ack (tick end) to the next tick entry, ≈6.3 ms at 120 Hz —
// is marginal against a 5-6 ms produce, and a packet published a hair
// late otherwise misses its tick (a frozen refresh + a doubled step:
// the depth-growing scroll jerks). Plain relaxed atomics: R only
// polls "likely producing", never counts on it.
static sh_atom_i g_a_producing = 0;

void egui_cr_a_producing(int on) {
    sh_ai_store(&g_a_producing, on ? 1 : 0);
}
static sh_mutex g_pkt_mx = SH_MUTEX_STATIC_INIT;
static sh_cond g_pkt_cv;        // signalled on publish: R's resize wait
static int g_pkt_cv_ready;      // lazy init under g_pkt_mx (no static
                                // CONDITION_VARIABLE initializer on Win32)
static float g_pkt_ppp = 1.0f;  // ppp for the packet being built (A)

static void sh_packet_free(sh_packet_t* p) {
    if (!p) return;
    for (int i = 0; i < p->pre_n; i++) sh_texop_free(&p->pre[i]);
    for (int i = 0; i < p->post_n; i++) sh_texop_free(&p->post[i]);
    free(p->ops); free(p->pre); free(p->post); free(p->scrolls);
    free(p);
}



static void sh_build_ensure(void) {
    if (!g_build) g_build = (sh_packet_t*)calloc(1, sizeof(sh_packet_t));
}

static void sh_grow(void** arr, int* cap, int need, size_t elem) {
    if (*cap >= need) return;
    int ncap = *cap ? *cap : 64;
    while (ncap < need) ncap *= 2;
    *arr = realloc(*arr, (size_t)ncap * elem);
    *cap = ncap;
}

static uint32_t sh_f2u(float f) { union { float f; uint32_t u; } c; c.f = f; return c.u; }
static float sh_u2f(uint32_t u) { union { float f; uint32_t u; } c; c.u = u; return c.f; }

// EGUI_FRAME_DEBUG: how much of the A-side emit span is C work —
// sh_push_words is the funnel every packet op passes through, and
// these accumulators (reset at pkt_begin, printed at publish) split
// "C work" from the FFI marshaling around it. The flag is resolved
// once: the two sh_now() calls must NEVER run unconditionally — at
// ~13k pushes per heavy frame they cost ~1ms of pure observer effect
// (they once masqueraded as a "Metal CPU regression").
static double sh_push_ns;
static int sh_push_dbg = -1;
static int sh_push_dbg_on(void) {
    if (sh_push_dbg < 0)
        sh_push_dbg = (getenv("EGUI_FRAME_DEBUG") != NULL) ? 1 : 0;
    return sh_push_dbg;
}
static void sh_push_words(const uint32_t* w, int n) {
    double t0 = sh_push_dbg_on() ? sh_now() : 0.0;
    sh_build_ensure();
    sh_grow((void**)&g_build->ops, &g_build->ops_cap, g_build->ops_len + n,
            sizeof(uint32_t));
    memcpy(g_build->ops + g_build->ops_len, w, sizeof(uint32_t) * (size_t)n);
    g_build->ops_len += n;
    if (t0) sh_push_ns += sh_now() - t0;
}

// Custom-shader quad op: [tag, id, x, y, w, h, cx, cy, cw, ch] + 36
// uniform float words riding the stream (draw phase consumes them).
static void egui_cr_pkt_shader(uint32_t id, float x, float y, float w,
                               float h, float cx, float cy, float cw,
                               float ch, const float* u, int ucount) {
    float u36[SH_CSH_UFLOATS];
    memset(u36, 0, sizeof u36);
    if (u && ucount > 0) {
        int n = ucount < SH_CSH_UFLOATS ? ucount : SH_CSH_UFLOATS;
        memcpy(u36, u, (size_t)n * sizeof(float));
    }
    uint32_t o[10 + SH_CSH_UFLOATS];
    o[0] = SH_OP_SHADER;
    o[1] = id;
    o[2] = sh_f2u(x); o[3] = sh_f2u(y); o[4] = sh_f2u(w); o[5] = sh_f2u(h);
    o[6] = sh_f2u(cx); o[7] = sh_f2u(cy); o[8] = sh_f2u(cw); o[9] = sh_f2u(ch);
    for (int i = 0; i < SH_CSH_UFLOATS; i++)
        o[10 + i] = sh_f2u(u36[i]);
    sh_push_words(o, 10 + SH_CSH_UFLOATS);
}

// Queue a texture delta into the current build (allocating it if no
// frame is open — ops ride the next publish). Pre-ops coalesce per id:
// sokol allows ONE sg_update_image per image per frame, and two updates
// of the same texture can land in ONE build (a stream feed blitted
// between produce frames — a dialog-callback open — and again inside
// the next produce frame). Latest data wins, exactly like the
// superseded-packet dedupe in sh_texops_splice; rendering both would
// trip sokol's VALIDATE_UPDIMG_ONCE panic and abort the process.
static void sh_texop_queue(sh_texop_kind kind, uint32_t id, int w, int h,
                           int stream, const void* data, size_t size,
                           int r8) {
    sh_build_ensure();
    sh_texop_t op;
    memset(&op, 0, sizeof op);
    op.kind = kind; op.id = id; op.w = w; op.h = h; op.stream = stream;
    op.size = size; op.r8 = r8;
    if (data && size) {
        op.data = malloc(size);
        if (op.data) memcpy(op.data, data, size);
    }
    if (kind == SH_TEX_DESTROY) {
        sh_grow((void**)&g_build->post, &g_build->post_cap, g_build->post_n + 1,
                sizeof(sh_texop_t));
        g_build->post[g_build->post_n++] = op;
    } else {
        for (int i = 0; i < g_build->pre_n; i++) {
            if (g_build->pre[i].id == id) {
                // keep the older op's CREATE identity (kind/stream), the
                // newer payload — a CREATE followed by its first UPDATE
                // still creates the image, with the newest pixels in it
                if (g_build->pre[i].kind == SH_TEX_CREATE &&
                    op.kind != SH_TEX_VIDEOFRAME) {
                    op.kind = SH_TEX_CREATE;
                    op.stream = g_build->pre[i].stream;
                }
                sh_texop_free(&g_build->pre[i]);
                g_build->pre[i] = op;
                return;
            }
        }
        sh_grow((void**)&g_build->pre, &g_build->pre_cap, g_build->pre_n + 1,
                sizeof(sh_texop_t));
        g_build->pre[g_build->pre_n++] = op;
    }
}

// Detached make_texture: allocate a shim-side id and queue the upload.
// r8 payload sizes are w*h (glyph-atlas coverage), RGBA ones w*h*4.
static uint32_t sh_tex_make_detached(int w, int h, const void* rgba8,
                                     int stream, int r8) {
    if (w <= 0 || h <= 0) return 0;
    static sh_atom_i next_id;
    static int next_init;
    if (!next_init) { sh_ai_store(&next_id, 1); next_init = 1; }
    uint32_t id = (uint32_t)sh_ai_xadd(&next_id, 1);
    sh_texop_queue(SH_TEX_CREATE, id, w, h, stream, rgba8,
                   rgba8 ? (size_t)w * h * (r8 ? 1 : 4) : 0, r8);
    return id;
}

// --- packet builder API (A-side; called from Crystal paint code) --------------

static void egui_cr_pkt_begin(int fb_w, int fb_h) {
    sh_build_ensure();
    free(g_build->ops); // draw ops never carry past a publish; a fresh
    g_build->ops = NULL; // frame resets them (texture ops accumulate)
    g_build->ops_len = 0;
    g_build->scrolls_n = 0; // descriptor indexes are per-packet too
    g_build->fb_w = fb_w;
    g_build->fb_h = fb_h;
    g_build->ppp = g_pkt_ppp > 0.0f ? g_pkt_ppp : 1.0f;
    g_build->clear[0] = g_clear[0];
    g_build->clear[1] = g_clear[1];
    g_build->clear[2] = g_clear[2];
    g_build->clear[3] = g_clear[3];
    sh_push_ns = 0.0; // EGUI_FRAME_DEBUG accumulator (see sh_push_words)
}

// Merge a superseded packet's texture ops (`src`, OLDER) into the
// packet being published (`dst`, NEWER), keeping only one op per
// texture id: a create/update must survive the drop (no later UPDATE
// may come — the atlas can stay clean), but stale pixel copies must
// not pile up while R is stalled (each atlas upload is a full coverage
// buffer). On an id collision the NEWER dst op wins — the src one is
// superseded data.
static void sh_texops_splice(sh_texop_t** dst, int* dst_n, int* dst_cap,
                             sh_texop_t* src, int src_n) {
    for (int i = 0; i < src_n; i++) {
        int at = -1;
        for (int j = 0; j < *dst_n; j++)
            if ((*dst)[j].id == src[i].id) { at = j; break; }
        if (at < 0) {
            sh_grow((void**)dst, dst_cap, *dst_n + 1, sizeof(sh_texop_t));
            (*dst)[(*dst_n)++] = src[i];
        } else {
            sh_texop_free(&src[i]); // older copy — the newer dst op stays
        }
    }
    free(src);
}

static void egui_cr_pkt_publish(void) {
    if (!g_build) return;
    sh_packet_t* p = g_build;
    g_build = NULL;
    p->stamp = g_pkt_stamp;
    if (getenv("EGUI_FRAME_DEBUG"))
        fprintf(stderr, "[pkt] publish ops=%d pre=%d post=%d fb=%dx%d"
                " push=%.3fms\n",
                p->ops_len, p->pre_n, p->post_n, p->fb_w, p->fb_h,
                sh_push_ns * 1000.0);
    sh_mx_lock(&g_pkt_mx);
    if (g_pkt) { // superseded unconsumed packet: keep its texture ops —
        // creates/updates (pre) and evictions (post) must outlive the
        // drop, deduped to the newest op per id
        sh_texop_t* pre = g_pkt->pre; int pre_n = g_pkt->pre_n;
        sh_texop_t* post = g_pkt->post; int post_n = g_pkt->post_n;
        g_pkt->pre = NULL; g_pkt->pre_n = 0;
        g_pkt->post = NULL; g_pkt->post_n = 0;
        sh_packet_free(g_pkt);
        sh_texops_splice(&p->pre, &p->pre_n, &p->pre_cap, pre, pre_n);
        sh_texops_splice(&p->post, &p->post_n, &p->post_cap, post, post_n);
    }
    g_pkt = p;
    if (!g_pkt_cv_ready) { sh_cv_init(&g_pkt_cv); g_pkt_cv_ready = 1; }
    sh_cv_signal(&g_pkt_cv);
    sh_mx_unlock(&g_pkt_mx);
    if (getenv("EGUI_FRAME_DEBUG") && p->pre_n)
        fprintf(stderr, "[pkt] publish+splice pre=%d (first kind=%d id=%u)\n",
                p->pre_n, p->pre_n ? p->pre[0].kind : -1,
                p->pre_n ? p->pre[0].id : 0);
}

void egui_cr_set_ppp(float ppp) { g_pkt_ppp = ppp; }
#endif // _SAPP_LINUX || _SAPP_WIN32

// One glyph quad = 12 floats (x0,y0,x1,y1, u0,v0,u1,v1, r,g,b,a) — the
// layout of both the pkt builder below (detached) and sh_text_run
// (direct path) — hence the common spot outside the platform guards.
#define SH_TEXT_FLOATS 12

// Video quad op: rect + ambient clip (POINTS), id from
// egui_cr_video_create. Vulkan rides the opstream to the render
// thread; macOS legacy renders DIRECT (no mailbox) — the paint call IS
// the render thread, so the quad stashes right here (kind-3 segment,
// drawn at end_pass like the SDF batches). macOS inverted (detached)
// loop: the paint call is the A worker — stashing here would mutate
// R-owned sgl/SDF state from another thread while the replay walks it
// (the reset at sh_replay's top dropped every stash and the layer
// counter raced — the video never drew and the window flickered), so
// the quad rides the opstream like Vulkan and sh_replay_pass stashes
// it on R. Other builds record nothing — the player never emits it
// there (video_supported() = 0).
void egui_cr_pkt_video(float x, float y, float w, float h,
                       float cx, float cy, float cw, float ch,
                       uint32_t vid, int rot) {
#if defined(SH_VIDEO_ZC) || defined(SH_VIDEO_DXZC)
    uint32_t o[11] = { SH_OP_VIDEO, sh_f2u(x), sh_f2u(y), sh_f2u(w),
                       sh_f2u(h), sh_f2u(cx), sh_f2u(cy), sh_f2u(cw),
                       sh_f2u(ch), vid, (uint32_t)rot };
    sh_push_words(o, 11);
#elif defined(SH_VIDEO_NV12) || defined(SH_VIDEO_MTL)
    if (sh_run_direct()) {
        sh_video_stash(cw > 0.0f && ch > 0.0f, x, y, w, h, cx, cy, cw, ch,
                       vid, rot);
    } else {
        uint32_t o[11] = { SH_OP_VIDEO, sh_f2u(x), sh_f2u(y), sh_f2u(w),
                           sh_f2u(h), sh_f2u(cx), sh_f2u(cy), sh_f2u(cw),
                           sh_f2u(ch), vid, (uint32_t)rot };
        sh_push_words(o, 11);
    }
#else
    (void)x; (void)y; (void)w; (void)h;
    (void)cx; (void)cy; (void)cw; (void)ch; (void)vid; (void)rot;
#endif
}
// Blur quad op (ImageCmd blur>0): rect + ambient clip in POINTS, the
// texture view id, the uv window and the blur radius (framebuffer px —
// callers convert with the frame's ppp). Direct path: the paint call
// IS the render thread, stash right here; detached: ride the opstream
// and sh_replay stashes on R (the video op's protocol). On Vulkan the
// blur pipeline does not exist — the op records and the replay no-ops.
void egui_cr_pkt_blur(float x, float y, float w, float h,
                      float cx, float cy, float cw, float ch,
                      uint32_t view, float u0, float v0, float u1,
                      float v1, float radius) {
#if !defined(SOKOL_VULKAN)
    if (sh_run_direct()) {
        sh_blur_stash(cw > 0.0f && ch > 0.0f, x, y, w, h,
                      cx, cy, cw, ch, view, u0, v0, u1, v1, radius,
                      g_clip_on);
    } else
#endif
    {
        uint32_t o[15] = { SH_OP_BLUR, sh_f2u(x), sh_f2u(y), sh_f2u(w),
                           sh_f2u(h), sh_f2u(cx), sh_f2u(cy), sh_f2u(cw),
                           sh_f2u(ch), view, sh_f2u(u0), sh_f2u(v0),
                           sh_f2u(u1), sh_f2u(v1), sh_f2u(radius) };
        sh_push_words(o, 15);
    }
}

#if defined(_SAPP_LINUX) || defined(_SAPP_WIN32) || defined(_SAPP_MACOS) || \
    defined(_SAPP_IOS) || defined(_SAPP_ANDROID) // pkt builder continues

static void egui_cr_pkt_scissor(float x, float y, float w, float h) {
    uint32_t o[5] = { SH_OP_SCISSOR, sh_f2u(x), sh_f2u(y), sh_f2u(w), sh_f2u(h) };
    sh_push_words(o, 5);
}
static void egui_cr_pkt_pipe(int kind) { // 0 alpha, 1 replace, 2 text
    uint32_t o[2] = { SH_OP_PIPE, (uint32_t)kind };
    sh_push_words(o, 2);
}
static void egui_cr_pkt_pipe_pop(void) {
    uint32_t o[1] = { SH_OP_PIPE_POP };
    sh_push_words(o, 1);
}
static void egui_cr_pkt_tex(uint32_t id, int nearest) {
    uint32_t o[3] = { SH_OP_TEX, id, (uint32_t)(nearest ? 1 : 0) };
    sh_push_words(o, 3);
}
static void egui_cr_pkt_tex_on(void)  { uint32_t o[1] = { SH_OP_TEX_ON }; sh_push_words(o, 1); }
static void egui_cr_pkt_tex_off(void) { uint32_t o[1] = { SH_OP_TEX_OFF }; sh_push_words(o, 1); }
static void egui_cr_pkt_begin_quads(void) { uint32_t o[1] = { SH_OP_BEGIN }; sh_push_words(o, 1); }
static void egui_cr_pkt_end_quads(void)    { uint32_t o[1] = { SH_OP_END }; sh_push_words(o, 1); }

static void egui_cr_pkt_v(float x, float y, unsigned r, unsigned g, unsigned b,
                   unsigned a) {
    uint32_t o[4] = { SH_OP_V, sh_f2u(x), sh_f2u(y),
                      (r & 255u) | ((g & 255u) << 8) | ((b & 255u) << 16) |
                      ((a & 255u) << 24) };
    sh_push_words(o, 4);
}
static void egui_cr_pkt_vt(float x, float y, float u, float v, unsigned r, unsigned g,
                    unsigned b, unsigned a) {
    uint32_t o[6] = { SH_OP_VT, sh_f2u(x), sh_f2u(y), sh_f2u(u), sh_f2u(v),
                      (r & 255u) | ((g & 255u) << 8) | ((b & 255u) << 16) |
                      ((a & 255u) << 24) };
    sh_push_words(o, 6);
}

// One image quad (paint_image on the Crystal side): the whole
// per-image bracket — texture bind, alpha pipeline, begin/4 textured
// verts/end, texture off — crosses the FFI once. The call sequence it
// replaces was ~11 wrapper FFI calls per ImageCmd, the last
// per-vertex emit path after text (egui_cr_text_quads) and quad fans
// (egui_cr_quad_fan) went bulk; icon/gallery grids pay it per icon.
// Vertex order matches the old sequence: (x0,y0) (x1,y0) (x1,y1)
// (x0,y1) with the u/v corners in step. Lives here, after the packet
// vertex encoders it shares, so SH_OP_VT/sh_f2u/sh_push_words are in
// scope (the sgl wrappers it calls on the direct path sit above).
void egui_cr_image_quad(uint32_t view_id, float x0, float y0, float x1,
                        float y1, float u0, float v0, float u1, float v1,
                        unsigned char r, unsigned char g, unsigned char b,
                        unsigned char a, int nearest) {
    if (!sh_run_direct()) {
        egui_cr_pkt_tex(view_id, nearest ? 1 : 0);
        egui_cr_pkt_tex_on();
        egui_cr_pkt_pipe(0); // alpha pipeline (stencil twin resolved on R)
        egui_cr_pkt_begin_quads();
        uint32_t col = (uint32_t)r | ((uint32_t)g << 8) |
                       ((uint32_t)b << 16) | ((uint32_t)a << 24);
        uint32_t o[6] = { SH_OP_VT, sh_f2u(x0), sh_f2u(y0), sh_f2u(u0),
                          sh_f2u(v0), col };
        sh_push_words(o, 6);
        o[1] = sh_f2u(x1); o[2] = sh_f2u(y0); o[3] = sh_f2u(u1);
        o[4] = sh_f2u(v0);
        sh_push_words(o, 6);
        o[1] = sh_f2u(x1); o[2] = sh_f2u(y1); o[3] = sh_f2u(u1);
        o[4] = sh_f2u(v1);
        sh_push_words(o, 6);
        o[1] = sh_f2u(x0); o[2] = sh_f2u(y1); o[3] = sh_f2u(u0);
        o[4] = sh_f2u(v1);
        sh_push_words(o, 6);
        egui_cr_pkt_end_quads();
        egui_cr_pkt_pipe_pop();
        egui_cr_pkt_tex_off();
        return;
    }
    if (nearest) egui_cr_sgl_texture_nearest(view_id);
    else egui_cr_sgl_texture(view_id);
    sgl_enable_texture();
    egui_cr_alpha_pipeline_push();
    sgl_begin_quads();
    sgl_v2f_t2f_c4b(x0, y0, u0, v0, r, g, b, a);
    sgl_v2f_t2f_c4b(x1, y0, u1, v0, r, g, b, a);
    sgl_v2f_t2f_c4b(x1, y1, u1, v1, r, g, b, a);
    sgl_v2f_t2f_c4b(x0, y1, u0, v1, r, g, b, a);
    sgl_end();
    egui_cr_alpha_pipeline_pop();
    sgl_disable_texture();
}

// One 3D mesh per op — mvp (16 words) + flags + viewport + count, then
// the raw packed vertex bytes riding the word stream (4 words per
// 16-byte vertex). Precedent: texture pixel deltas already travel
// inside packets, so streamed geometry shares the cost model.
static void egui_cr_pkt_mesh3d(const float* mvp, int blend, int prim,
                               int x, int y, int w, int h, int count,
                               const unsigned char* verts) {
    uint32_t head[23];
    head[0] = SH_OP_MESH3D;
    for (int i = 0; i < 16; i++) head[1 + i] = sh_f2u(mvp[i]);
    head[17] = (uint32_t)((blend ? 1 : 0) | (prim ? 2 : 0));
    head[18] = (uint32_t)x;
    head[19] = (uint32_t)y;
    head[20] = (uint32_t)w;
    head[21] = (uint32_t)h;
    head[22] = (uint32_t)count;
    sh_push_words(head, 23);
    int words = count * 4;
    sh_build_ensure();
    sh_grow((void**)&g_build->ops, &g_build->ops_cap,
            g_build->ops_len + words, sizeof(uint32_t));
    if (verts) memcpy(g_build->ops + g_build->ops_len, verts,
                      (size_t)words * 4);
    g_build->ops_len += words;
}

// One SDF rounded-rect batch (EGUI_SDF=1): [op, clip x/y/w/h (f32
// bits), count, stencil], then count×28 instance floats riding the
// word stream as raw bits — same cost model as MESH3D vertices. The
// One text run (egui_cr_text_quads): [op, atlas texture id, glyph
// count, stencil], then count×12 floats riding the word stream as raw
// bits — the same cost model as SDF instances. Per glyph (points and
// 0..255 straight alpha): x0,y0,x1,y1, u0,v0,u1,v1, r,g,b,a. One op
// replaces ~5 sgl wrapper calls per GLYPH the per-vertex path made —
// the whole run draws as a single sgl quads bracket on the render side.
static void egui_cr_pkt_text(uint32_t view_id, const float* v,
                             int count, int stencil) {
    if (count <= 0 || !v) return;
    uint32_t head[4] = { SH_OP_TEXT, view_id, (uint32_t)count,
                         (uint32_t)(stencil ? 1 : 0) };
    sh_push_words(head, 4);
    int words = count * SH_TEXT_FLOATS;
    sh_build_ensure();
    sh_grow((void**)&g_build->ops, &g_build->ops_cap,
            g_build->ops_len + words, sizeof(uint32_t));
    memcpy(g_build->ops + g_build->ops_len, v, (size_t)words * 4);
    g_build->ops_len += words;
}

// One SDF rounded-rect batch (EGUI_SDF=1): [op, clip x/y/w/h (f32
// bits), count, stencil], then count×28 instance floats riding the
// word stream as raw bits — same cost model as MESH3D vertices. The
// clip is in PACKET pixels; the replay scales it by sx/sy like
// SH_OP_SCISSOR. `stencil` = recorded inside a rounded-clip bracket.
static void egui_cr_pkt_sdf(uint32_t view, const float* clip4,
                            const float* instances, int count,
                            int stencil) {
    if (count <= 0 || !instances) return;
    if (count > SH_SDF_MAX_INST) count = SH_SDF_MAX_INST;
    uint32_t head[8] = {
        SH_OP_SDF, sh_f2u(clip4[0]), sh_f2u(clip4[1]),
        sh_f2u(clip4[2]), sh_f2u(clip4[3]), (uint32_t)count,
        (uint32_t)(stencil ? 1 : 0), view,
    };
    sh_push_words(head, 8);
    int words = count * SH_SDF_INST_FLOATS;
    sh_build_ensure();
    sh_grow((void**)&g_build->ops, &g_build->ops_cap,
            g_build->ops_len + words, sizeof(uint32_t));
    memcpy(g_build->ops + g_build->ops_len, instances,
           (size_t)words * 4);
    g_build->ops_len += words;
}

// A 2D affine stamped on a command (Egui::Affine2): the command's
// geometry draws under a modelview matrix instead of moving on the
// CPU (rotated text stays one rigid run, GPU-side). Push/pop nest via
// sgl's matrix stack; the replay resets modelview per pass, so a
// dangling pop cannot leak across frames.
static void egui_cr_pkt_xform(const float* m) {
    uint32_t o[17];
    o[0] = SH_OP_XFORM;
    for (int i = 0; i < 16; i++) o[1 + i] = sh_f2u(m[i]);
    sh_push_words(o, 17);
}

static void egui_cr_pkt_xform_pop(void) {
    uint32_t o[1] = { SH_OP_XFORM_POP };
    sh_push_words(o, 1);
}

// Rounded-clip bracket edge (see egui_cr_clip_mask): bbox in PACKET
// pixels (replay scales by sx/sy), radii + ppp in points/px-per-point
// captured at build time. The replay re-stashes it as a mask segment.
static void egui_cr_pkt_clip_mask(float x, float y, float w, float h,
                                  float rtl, float rtr, float rbr,
                                  float rbl, float ppp) {
    uint32_t o[10] = { SH_OP_CLIP_MASK, sh_f2u(x), sh_f2u(y), sh_f2u(w),
                       sh_f2u(h), sh_f2u(rtl), sh_f2u(rtr), sh_f2u(rbr),
                       sh_f2u(rbl), sh_f2u(ppp) };
    sh_push_words(o, 10);
}

static void egui_cr_pkt_clip_unmask(float x, float y, float w, float h,
                                    float ppp) {
    uint32_t o[6] = { SH_OP_CLIP_UNMASK, sh_f2u(x), sh_f2u(y), sh_f2u(w),
                      sh_f2u(h), sh_f2u(ppp) };
    sh_push_words(o, 6);
}

// ---- composited scroll: R-side applied offsets -------------------------------
// The render thread's authoritative scroll offsets for the live scroll
// layers. Wheel ticks over a scroll-layer descriptor (see
// sh_scroll_consume) move `ox/oy` here — the replay translates by
// (applied - recorded) and the catch-up frame on A adopts the value
// back (egui_cr_scroll_offsets). Gesture authority: while fresh wheel
// input keeps `last_wheel` within SH_SCROLL_GESTURE_S, R's value
// wins; after that each new packet's recorded offset leads again
// (programmatic scrolls, thumb drags). `vx/vy` carry the fling
// (KineticScroller's feel: half-life 0.12 s, stop 15 px/s, clamp
// 1500 px/s) advanced once per presented tick in sh_scroll_fling_tick.
#define SH_APPLIED_MAX 128
#define SH_SCROLL_GESTURE_S 0.15
#define SH_SCROLL_STOP_V 15.0
#define SH_SCROLL_MAX_V 1500.0
#define SH_SCROLL_HALF_LIFE 0.12
typedef struct {
    uint64_t id;
    double ox, oy;     // applied offset (points)
    double vx, vy;     // fling velocity (points/s)
    double last_wheel; // sh_now() of the last consumed wheel tick
    double last_tick;  // sh_now() of the last fling advance
    long long used;    // generation stamp: last packet that carried the id
} sh_applied_t;
static sh_applied_t g_applied[SH_APPLIED_MAX];
static int g_applied_n;
static sh_mutex g_applied_mx = SH_MUTEX_STATIC_INIT;
static long long g_pkt_gen; // bumped on every taken packet
// Set whenever R applied a delta A has not adopted; clear-on-read
// through egui_cr_scroll_dirty (the A loop produces a catch-up frame).
static sh_atom_i g_scroll_dirty;

static sh_applied_t* sh_applied_find(uint64_t id) {
    for (int i = 0; i < g_applied_n; i++)
        if (g_applied[i].id == id) return &g_applied[i];
    return NULL;
}

static int sh_applied_live(sh_applied_t* a) {
    return sh_now() - a->last_wheel < SH_SCROLL_GESTURE_S;
}

// The presentable offset range for `s`: the rasterized band around
// the recorded offset, clamped to the scroll range. Outside it the
// compositor would present unrasterized content (the browser's
// checkerboard edge) — stop at the band instead.
static void sh_scroll_bounds(sh_scroll_t* s, int vertical,
                             float* lo, float* hi) {
    if (vertical) {
        float band = s->band_y > 0.0f ? s->band_y : 0.0f;
        *lo = s->ox - band;
        *hi = s->ox + band;
        if (s->my > 0.0f || *hi > s->my) {
            // max is known (>= 0): cap by it
            *lo = *lo < 0.0f ? 0.0f : *lo;
            if (*hi > s->my) *hi = s->my;
        }
        if (*lo < 0.0f) *lo = 0.0f;
        if (*hi < *lo) *hi = *lo;
    } else {
        float band = s->band_x > 0.0f ? s->band_x : 0.0f;
        *lo = s->ox - band;
        *hi = s->ox + band;
        if (s->mx > 0.0f || *hi > s->mx) {
            *lo = *lo < 0.0f ? 0.0f : *lo;
            if (*hi > s->mx) *hi = s->mx;
        }
        if (*lo < 0.0f) *lo = 0.0f;
        if (*hi < *lo) *hi = *lo;
    }
}

// The delta a replay applies for `s` (points). ROUNDED to whole
// framebuffer pixels — recorded glyph quads are snapped to the device
// grid on A, a fractional translate would wobble text against chrome
// (the same reason ScrollArea rounds its draw offset).
static void sh_scroll_delta(sh_scroll_t* s, float ppp, float* dx,
                            float* dy) {
    sh_applied_t* a = sh_applied_find(s->id);
    double ax = s->ox, ay = s->oy;
    if (a && sh_applied_live(a)) {
        ax = a->ox;
        ay = a->oy;
    } else if (a) {
        // No live gesture: A's recorded offset leads (programmatic
        // scrolls, thumb drags) — adopt and cache it.
        a->ox = ax;
        a->oy = ay;
        a->vx = a->vy = 0.0;
    }
    float fx = (float)(ax - (double)s->ox);
    float fy = (float)(ay - (double)s->oy);
    if (ppp > 0.0f) {
        fx = floorf(fx * ppp + 0.5f) / ppp;
        fy = floorf(fy * ppp + 0.5f) / ppp;
    }
    *dx = fx;
    *dy = fy;
}

// A-side fling handoff (touch): KineticScroller hands its release
// velocity to R — the tail advances per presented tick in
// sh_scroll_fling_tick and the replay translates the last packet,
// instead of a full A frame per tick (Android touch: deltas reach A
// as pointer events, nothing else writes g_applied there). Seeds the
// applied entry with the CURRENT local offsets (the release point) so
// the first translated replay lands exactly where A left off. The
// gesture goes live immediately (last_wheel = now); the decay and the
// stale-handback contract are the wheel path's own.
void egui_cr_scroll_fling(unsigned long long id, double ox, double oy,
                          double vx, double vy) {
    sh_mx_lock(&g_applied_mx);
    sh_applied_t* a = sh_applied_find(id);
    if (!a && g_applied_n < SH_APPLIED_MAX) {
        a = &g_applied[g_applied_n++];
        memset(a, 0, sizeof *a);
        a->id = id;
    }
    if (a) {
        a->ox = ox;
        a->oy = oy;
        a->vx = vx;
        a->vy = vy;
        a->last_wheel = sh_now();
        a->last_tick = sh_now();
        sh_ai_store(&g_scroll_dirty, 1);
    }
    sh_mx_unlock(&g_applied_mx);
}

// A-side read-back: per-index fill, NAN in both components when the
// id has no live gesture. `offs` is 2 doubles per id (x, y).
int egui_cr_scroll_offsets(const uint64_t* ids, double* offs, int n) {
    sh_mx_lock(&g_applied_mx);
    int live = 0;
    for (int i = 0; i < n; i++) {
        offs[i * 2 + 0] = NAN;
        offs[i * 2 + 1] = NAN;
        sh_applied_t* a = sh_applied_find(ids[i]);
        if (a && sh_applied_live(a)) {
            offs[i * 2 + 0] = a->ox;
            offs[i * 2 + 1] = a->oy;
            live++;
        }
    }
    sh_mx_unlock(&g_applied_mx);
    return live;
}

int egui_cr_scroll_dirty(void) {
    return sh_ai_xchg(&g_scroll_dirty, 0);
}

// Feed one wheel tick into the applied entry: clamped move, velocity
// estimate from the inter-tick gap (the discrete-tick twin of
// KineticScroller's History), edge hits kill the fling (content
// cannot compress). Returns the amount actually applied (for
// chaining the leftover to the sink under this one).
static double sh_scroll_feed(sh_scroll_t* s, int vertical, double delta,
                             double now) {
    sh_applied_t* a = sh_applied_find(s->id);
    if (!a) return 0.0;
    float lo, hi;
    sh_scroll_bounds(s, vertical, &lo, &hi);
    double before = vertical ? a->oy : a->ox;
    double target = before + delta;
    if (target < lo) target = lo;
    if (target > hi) target = hi;
    double applied = target - before;
    if (vertical) a->oy = target; else a->ox = target;
    double dt = now - a->last_wheel;
    if (a->last_wheel <= 0.0 || dt < 0.001 || dt > 0.2) dt = 0.05;
    double v = applied / dt;
    if (v > SH_SCROLL_MAX_V) v = SH_SCROLL_MAX_V;
    if (v < -SH_SCROLL_MAX_V) v = -SH_SCROLL_MAX_V;
    if (vertical) a->vy = v; else a->vx = v;
    if ((applied < 0.0 && target <= lo) || (applied > 0.0 && target >= hi))
        if (vertical) a->vy = 0.0; else a->vx = 0.0; // edge: no fling
    a->last_wheel = now;
    a->last_tick = now;
    return applied;
}

// Wheel interception (the compositor path proper): try to serve
// SAPP_EVENTTYPE_MOUSE_SCROLL from the live packet's scroll layers.
// Returns 1 when consumed — the event never reaches A's ring, the
// replay translates instead. Ctrl+wheel (zoom semantics) and wheels
// over blockers (textareas, terminals — sinks A owns) always forward.
static int sh_scroll_consume(const sapp_event* ev) {
    if (ev->type != SAPP_EVENTTYPE_MOUSE_SCROLL) return 0;
    if (ev->modifiers & SAPP_MODIFIER_CTRL) return 0;
    sh_packet_t* p = g_pkt_last;
    if (!p || p->scrolls_n <= 0) return 0;
    float ppp = p->ppp > 0.0f ? p->ppp : 1.0f;
    float x = ev->mouse_x / ppp;
    float y = ev->mouse_y / ppp;
    // Sign conventions mirror translate_event + ScrollArea: sapp
    // scroll_y > 0 = wheel-UP; egui.cr's input.scroll.y is the
    // NEGATION (positive = content scrolls down = offset grows);
    // scroll_x > 0 = view-LEFT → the offset's view-right direction
    // negates it. Shift+wheel drives the horizontal axis.
    int shift = (ev->modifiers & SAPP_MODIFIER_SHIFT) != 0;
    double dvy = -(double)ev->scroll_y;
    double dvx = -(double)ev->scroll_x;
    if (ev->scroll_x == 0.0f && shift && ev->scroll_y != 0.0f) {
        dvx = dvy; // shift+wheel-up = view-left family → same direction
        dvy = 0.0;
    }
    double now = sh_now();
    int consumed = 0;
    // Candidates topmost-first: highest z containing the pointer wins,
    // ties broken by later registration (paint order — the same rule
    // as Memory#topmost_scroll_at). Chaining: a saturated sink passes
    // its leftover to the sink under it. `skip` is per-EVENT — the
    // packet's descriptors must not be mutated (later wheels re-ask).
    unsigned char skip[SH_APPLIED_MAX];
    memset(skip, 0, sizeof skip);
    for (int round = 0; round < 4; round++) {
        int best = -1;
        float best_z = -1e30f;
        for (int i = 0; i < p->scrolls_n && i < SH_APPLIED_MAX; i++) {
            sh_scroll_t* s = &p->scrolls[i];
            if (skip[i]) continue;
            if (x < s->wx || x >= s->wx + s->ww ||
                y < s->wy || y >= s->wy + s->wh) continue;
            if (s->z < best_z) continue;
            best = i;
            best_z = s->z;
        }
        if (best < 0) break;
        sh_scroll_t* s = &p->scrolls[best];
        if (s->blocker) break;               // A owns this wheel
        skip[best] = 1;
        int want_v = dvy != 0.0 && s->vertical;
        int want_h = dvx != 0.0 && s->horizontal;
        if (!want_v && !want_h) break;       // cannot serve: forward
        double speed = s->speed > 0.0f ? (double)s->speed : 40.0;
        double applied = 0.0;
        if (want_v) {
            applied = sh_scroll_feed(s, 1, dvy * speed, now);
            if (applied != 0.0) dvy = 0.0;   // served; only a fully
        } else if (want_h) {                 // saturated sink chains
            applied = sh_scroll_feed(s, 0, dvx * speed, now);
            if (applied != 0.0) dvx = 0.0;
        }
        if (applied != 0.0) {
            consumed = 1;
            sh_ai_store(&g_scroll_dirty, 1);
        }
        if (dvy == 0.0 && dvx == 0.0) break;
    }
    return consumed;
}

// Fling advance, once per presented tick (before the replay so the
// tick presents the advanced offsets — the compositor-thread twin of
// KineticScroller#glide). A live fling keeps R authoritatively dirty:
// A keeps getting catch-up wakeups, the screen keeps moving at vsync
// even while A is starved.
static void sh_scroll_fling_tick(void) {
    sh_packet_t* p = g_pkt_last;
    if (!p) return;
    double now = sh_now();
    int moved = 0;
    for (int i = 0; i < g_applied_n; i++) {
        sh_applied_t* a = &g_applied[i];
        double v = a->vy;
        int vertical = 1;
        if (a->vy == 0.0 && a->vx != 0.0) { v = a->vx; vertical = 0; }
        if (v == 0.0) continue;
        if (!sh_applied_live(a)) continue; // gesture over: A leads
        // find this id's descriptor in the live packet
        sh_scroll_t* s = NULL;
        for (int k = 0; k < p->scrolls_n; k++)
            if (!p->scrolls[k].blocker && p->scrolls[k].id == a->id) {
                s = &p->scrolls[k];
                break;
            }
        if (!s) { a->vx = a->vy = 0.0; continue; }
        double dt = now - a->last_tick;
        if (dt < 0.001) continue;
        if (dt > 0.2) dt = 0.2;
        a->last_tick = now;
        float lo, hi;
        sh_scroll_bounds(s, vertical, &lo, &hi);
        double before = vertical ? a->oy : a->ox;
        double target = before + v * dt;
        int hit_edge = 0;
        if (target < lo) { target = lo; hit_edge = 1; }
        if (target > hi) { target = hi; hit_edge = 1; }
        if (vertical) a->oy = target; else a->ox = target;
        v *= pow(0.5, dt / SH_SCROLL_HALF_LIFE);
        if (hit_edge || fabs(v) < SH_SCROLL_STOP_V) v = 0.0;
        if (vertical) a->vy = v; else a->vx = v;
        if (target != before || v != 0.0) moved = 1;
    }
    if (moved) {
        sh_ai_store(&g_scroll_dirty, 1);
        // Wake A: the catch-up frame adopts the advanced offset and
        // refreshes the packet (new band around the new offset), the
        // same contract as wheel consumption (sh_scroll_consume →
        // sh_wake_a). Without the wake A sits in its pipe wait — the
        // fling hits the recorded band's edge and freezes (observed on
        // Android, where R presents only when A hands it a packet).
        sh_wake_a(SH_WAKE_EVENTS);
    }
}


void egui_cr_pkt_scroll_begin(uint64_t id, float wx, float wy,
                             float ww, float wh, float ox, float oy,
                             float mx, float my, float band_x,
                             float band_y, float speed, float z,
                             int vertical, int horizontal,
                             float cw, float ch, unsigned gen,
                             int texture) {
    sh_build_ensure();
    sh_grow((void**)&g_build->scrolls, &g_build->scrolls_cap,
            g_build->scrolls_n + 1, sizeof(sh_scroll_t));
    sh_scroll_t* s = &g_build->scrolls[g_build->scrolls_n++];
    memset(s, 0, sizeof *s);
    s->id = id;
    s->wx = wx; s->wy = wy; s->ww = ww; s->wh = wh;
    s->ox = ox; s->oy = oy;
    s->mx = mx; s->my = my;
    s->band_x = band_x; s->band_y = band_y;
    s->speed = speed;
    s->z = z;
    s->vertical = vertical;
    s->horizontal = horizontal;
    s->cw = cw; s->ch = ch;
    s->gen = gen;
    s->texture = texture;
    uint32_t o[2] = { SH_OP_SCROLL_BEGIN,
                      (uint32_t)(g_build->scrolls_n - 1) };
    sh_push_words(o, 2);
}

void egui_cr_pkt_scroll_end(void) {
    uint32_t o[1] = { SH_OP_SCROLL_END };
    sh_push_words(o, 1);
}

void egui_cr_pkt_blocker(float x, float y, float w, float h, float z,
                         int can_v, int can_h) {
    sh_build_ensure();
    sh_grow((void**)&g_build->scrolls, &g_build->scrolls_cap,
            g_build->scrolls_n + 1, sizeof(sh_scroll_t));
    sh_scroll_t* s = &g_build->scrolls[g_build->scrolls_n++];
    memset(s, 0, sizeof *s);
    s->id = 0;
    s->wx = x; s->wy = y; s->ww = w; s->wh = h;
    s->z = z;
    s->vertical = can_v;
    s->horizontal = can_h;
    s->blocker = 1;
}
#endif // _SAPP_LINUX || _SAPP_WIN32

// ---- GPU scroll: offscreen-texture scroll layers -----------------------------
// (plans/completed/GPU_SCROLL.md). A texture-mode scroll bracket's content
// ops are rasterized ONCE into a persistent offscreen render target sized
// to the FULL content, then spliced out of the packet — every later tick
// presents ONE textured quad whose uv window follows the live applied
// offset. Scrolling costs no op replay and no A frame: a uv shift on the
// GPU, the browser compositor's layer model. The wheel/fling/adoption
// protocol is the composited-scroll one (sh_scroll_t/g_applied) unchanged;
// the band is the whole content, so the clamp range IS [0, max].
//
// Fallbacks keep the existing translate path (bracket ops stay inline):
// unbakeable content (Mesh3D/SDF/rounded-clip/video/blur/custom shaders/
// transforms/nested scrolls), MSAA != 1 (the stock 2D sgl pipelines were
// created under the swapchain's sample count), an RT past the device's
// max image size, or EGUI_GPU_SCROLL=0.
#define SH_SCRTEX_MAX 16
typedef struct {
    uint64_t id;
    unsigned gen;   // content version at bake time
    int w, h;       // RT size, px
    float ppp;      // packet ppp at bake time
    sg_image img;
    sg_view att;    // color-attachment view (the rasterize pass target)
    sg_view tex;    // texture view (the present-time quad samples it)
    uint64_t tick;  // LRU stamp
} sh_scrtex_t;
static sh_scrtex_t g_scrtex[SH_SCRTEX_MAX];
static uint64_t g_scrtex_tick;
static sgl_context g_scrtex_ctx;
static int g_scrtex_ctx_ok;
// 1 while a rasterization replay runs: the PIPE ops and sh_text_run pick
// the depth-less scrtex pipeline twins (the stock 2D pipelines declare the
// swapchain's depth format — an offscreen pass without a depth attachment
// would fail Metal validation).
static int g_scrtex_pip_on;
static sgl_pipeline g_scrtex_alpha_pip, g_scrtex_text_pip,
                    g_scrtex_replace_pip;
static int g_scrtex_env = -1; // EGUI_GPU_SCROLL gate (default on)

static int sh_scrtex_on(void) {
    if (g_scrtex_env < 0) {
        const char* e = getenv("EGUI_GPU_SCROLL");
        g_scrtex_env = (!e || strcmp(e, "0") != 0) ? 1 : 0;
    }
    return g_scrtex_env; // MSAA checked by the caller (needs sapp state)
}

static sg_pixel_format sh_scrtex_fmt(void) {
    sg_pixel_format f = sglue_environment().defaults.color_format;
    return f != SG_PIXELFORMAT_NONE ? f : SG_PIXELFORMAT_RGBA8;
}

static sh_scrtex_t* sh_scrtex_find(uint64_t id) {
    for (int i = 0; i < SH_SCRTEX_MAX; i++)
        if (g_scrtex[i].id == id && g_scrtex[i].img.id) return &g_scrtex[i];
    return NULL;
}

static void sh_scrtex_free(sh_scrtex_t* L) {
    if (L->att.id) sg_destroy_view(L->att);
    if (L->tex.id) sg_destroy_view(L->tex);
    if (L->img.id) sg_destroy_image(L->img);
    memset(L, 0, sizeof *L);
}

// The layer slot for `id` — the existing one, or the least-recently-used
// recycled one (free slots carry tick 0, so the plain min-tick pick
// prefers them).
static sh_scrtex_t* sh_scrtex_slot(uint64_t id) {
    sh_scrtex_t* L = sh_scrtex_find(id);
    if (L) { L->tick = ++g_scrtex_tick; return L; }
    int slot = 0;
    for (int i = 1; i < SH_SCRTEX_MAX; i++)
        if (g_scrtex[i].tick < g_scrtex[slot].tick) slot = i;
    sh_scrtex_free(&g_scrtex[slot]);
    L = &g_scrtex[slot];
    L->id = id;
    L->tick = ++g_scrtex_tick;
    return L;
}

// The raster sgl context + its pipeline twins. The context isolates the
// rasterization's recorded commands from the default context's pending
// frame (its buffers would otherwise interleave with the replay's), and
// its depth-less desc is what the twins are created under.
static int sh_scrtex_ctx_ensure(void) {
    if (g_scrtex_ctx_ok) return g_scrtex_ctx.id != 0;
    g_scrtex_ctx_ok = 1;
    if (!sh_gl_ok()) return 0;
    g_scrtex_ctx = sgl_make_context(&(sgl_context_desc_t){
        .max_vertices = g_sgl_vertex_cap, // same budget as the default ctx
        .max_commands = 1 << 16,
        .color_format = sh_scrtex_fmt(),  // == the RT's pixel format
        .depth_format = SG_PIXELFORMAT_NONE,
        .sample_count = 1,
    });
    if (!g_scrtex_ctx.id) return 0;
    sgl_set_context(g_scrtex_ctx);
    if (!g_scrtex_alpha_pip.id) {
        g_scrtex_alpha_pip = sgl_make_pipeline(&(sg_pipeline_desc){
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = {
                    .enabled = true,
                    .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
                    .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                    .src_factor_alpha = SG_BLENDFACTOR_ONE,
                    .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                },
            },
            .label = "egui-cr-scrtex-alpha-pip",
        });
    }
    if (!g_scrtex_text_pip.id) {
        g_scrtex_text_pip = sgl_make_pipeline(&(sg_pipeline_desc){
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = {
                    .enabled = true,
                    .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA,
                    .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                    .src_factor_alpha = SG_BLENDFACTOR_ONE,
                    .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                },
            },
            .shader = sh_text_pipeline_shader(),
            .label = "egui-cr-scrtex-text-pip",
        });
    }
    if (!g_scrtex_replace_pip.id) {
        g_scrtex_replace_pip = sgl_make_pipeline(&(sg_pipeline_desc){
            .colors[0] = {
                .write_mask = SG_COLORMASK_RGBA,
                .blend = { .enabled = false },
            },
            .label = "egui-cr-scrtex-replace-pip",
        });
    }
    sgl_set_context(sgl_default_context());
    return g_scrtex_alpha_pip.id && g_scrtex_text_pip.id &&
           g_scrtex_replace_pip.id;
}

// ---- R-side texture table -----------------------------------------------------
// id → (sg_image, sg_view). Ids are allocated on A (atomic counter) and
// created lazily here as packet pre-ops arrive; an UPDATE for a missing
// id self-heals into a CREATE (a dropped packet must not kill an atlas).
#define SH_MAX_TEX 4096
typedef struct {
    uint32_t id;
    sg_image img;
    sg_view view;
    int w, h;
    int r8; // created as a coverage (R8) atlas texture
} sh_tex_t;
static sh_tex_t g_tex_tab[SH_MAX_TEX];
static int g_tex_tab_n = 0;
static sh_tex_t g_white_tex; // fallback for ids that failed to create

static sh_tex_t* sh_tex_find(uint32_t id) {
    for (int i = 0; i < g_tex_tab_n; i++)
        if (g_tex_tab[i].id == id) return &g_tex_tab[i];
    return NULL;
}

static void sh_white_tex_ensure(void) {
    if (g_white_tex.img.id) return;
    SH_LAZY_LOCK();
    if (!g_white_tex.img.id && sh_gl_ok()) {
        unsigned char px[4] = { 255, 255, 255, 255 };
        g_white_tex.img = sg_make_image(&(sg_image_desc){
            .width = 1, .height = 1, .usage = {.immutable = true},
            .data = {.mip_levels[0] = {.ptr = px, .size = 4}},
        });
        g_white_tex.view = sg_make_view(&(sg_view_desc){
            .texture = {.image = g_white_tex.img} });
        g_white_tex.id = 0xFFFFFFFF;
    }
    SH_LAZY_UNLOCK();
}

// Texture id (packet table id, or raw sg view id on the direct path)
// → the sg_view to bind; 0/unknown falls back to the white 1×1.
static sg_view sh_view_of(uint32_t id) {
    if (id) {
        sh_tex_t* t = sh_tex_find(id);
        if (t) return t->view;
        if (sh_run_direct()) return (sg_view){.id = id};
    }
    sh_white_tex_ensure();
    return g_white_tex.view;
}

// The shared glyph-quad emitter: both the direct egui_cr_text_quads
// call and the SH_OP_TEXT replay land here — one sgl quads bracket for
// a whole text run (see egui_cr_pkt_text for the float layout).
static void sh_text_run(uint32_t view_id, const float* v, int count,
                        int stencil) {
    if (count <= 0 || !v) return;
    if (!g_linear_sampler.id) sh_sampler_ensure();
    sgl_texture(sh_view_of(view_id), g_linear_sampler);
    sgl_enable_texture();
    sh_ensure_pipelines();
    sgl_push_pipeline();
    sgl_load_pipeline(g_scrtex_pip_on ? g_scrtex_text_pip
                    : (stencil && sh_stencil_ok() ? g_text_pip_st
                                                  : g_text_pip));
    sgl_begin_quads();
    for (int i = 0; i < count; i++) {
        const float* g = v + i * SH_TEXT_FLOATS;
        unsigned r = (unsigned)g[8], gr = (unsigned)g[9],
                 b = (unsigned)g[10], a = (unsigned)g[11];
        sgl_v2f_t2f_c4b(g[0], g[1], g[4], g[5], r, gr, b, a);
        sgl_v2f_t2f_c4b(g[2], g[1], g[6], g[5], r, gr, b, a);
        sgl_v2f_t2f_c4b(g[2], g[3], g[6], g[7], r, gr, b, a);
        sgl_v2f_t2f_c4b(g[0], g[3], g[4], g[7], r, gr, b, a);
    }
    sgl_end();
    sgl_pop_pipeline();
    sgl_disable_texture();
}
#if defined(_SAPP_LINUX) || defined(_SAPP_WIN32) || defined(_SAPP_MACOS) || \
    defined(_SAPP_IOS) || defined(_SAPP_ANDROID) // pkt replay continues

static void sh_tex_upload(sh_tex_t* t, const void* data, size_t size) {
    sg_image_data d;
    memset(&d, 0, sizeof d);
    d.mip_levels[0].ptr = data;
    d.mip_levels[0].size = size;
    sg_update_image(t->img, &d);
    // _sg_gl_update_image rebinds textures behind the state cache's back
    // (see egui_cr_atlas_update) — reset it or the next draw samples a
    // stale slot.
    sg_reset_state_cache();
}

// Returns 0 on failure (pool exhausted / GL object creation failed).
static int sh_tex_create(uint32_t id, int w, int h, void* data, size_t size,
                         int r8) {
    sh_tex_t* t = sh_tex_find(id);
    if (t) { // already created — treat as an update
        if (data) sh_tex_upload(t, data, size);
        return 1;
    }
    if (g_tex_tab_n >= SH_MAX_TEX) return 0;
    // dynamic_update: atlases and stream surfaces are updated in place;
    // immutable make_texture uploads are folded into the first update.
    sg_image img = sg_make_image(&(sg_image_desc){
        .width = w, .height = h,
        .pixel_format = (r8 && sh_atlas_r8()) ? SG_PIXELFORMAT_R8
                                              : SG_PIXELFORMAT_RGBA8,
        .usage = {.dynamic_update = true},
        .label = "egui-cr-packet-texture",
    });
    if (img.id == 0) return 0;
    sg_view view = sg_make_view(&(sg_view_desc){
        .texture = {.image = img}, .label = "egui-cr-packet-texture-view" });
    if (view.id == 0) { sg_destroy_image(img); return 0; }
    t = &g_tex_tab[g_tex_tab_n++];
    t->id = id; t->img = img; t->view = view; t->w = w; t->h = h;
    t->r8 = r8 ? 1 : 0;
    if (data) sh_tex_upload(t, data, size);
    return 1;
}

static void sh_tex_run(const sh_texop_t* op) {
    sh_tex_t* t = sh_tex_find(op->id);
    if (getenv("EGUI_FRAME_DEBUG"))
        fprintf(stderr, "[tex] run kind=%d id=%u %dx%d%s%s\n", op->kind, op->id,
                op->w, op->h, op->data ? " data" : "",
                t ? " (exists)" : " (new)");
    // An R8 atlas on an RGBA-fallback backend: expand the coverage into
    // the white-RGBA scratch for the upload (the image itself is RGBA).
    void* data = op->data;
    size_t size = op->size;
    if (op->r8 && data && !sh_atlas_r8()) {
        data = sh_atlas_pixels(op->w, op->h, data, &size);
        if (!data) return;
    }
    switch (op->kind) {
    case SH_TEX_CREATE:
        if (t && data) sh_tex_upload(t, data, size);
        else sh_tex_create(op->id, op->w, op->h, data, size, op->r8);
        break;
    case SH_TEX_UPDATE:
        if (!t) sh_tex_create(op->id, op->w, op->h, data, size, op->r8);
        else if (data) sh_tex_upload(t, data, size);
        break;
    case SH_TEX_DESTROY:
#if defined(SH_VIDEO)
        // A video texture id (0x40000000+)? its objects live in the
        // video registry, not the tex table — Vulkan/DXZC always ride
        // destroys as post-ops, the macOS detached loop queues them
        // since egui_cr_video_destroy (both flavors of the same
        // routing — see there)
        if (!t) {
            sh_video_t* v = sh_video_find(op->id);
            if (v) sh_video_entry_destroy(v);
            break;
        }
#endif
        if (t) {
            sg_destroy_view(t->view);
            sg_destroy_image(t->img);
            *t = g_tex_tab[g_tex_tab_n - 1];
            g_tex_tab_n--;
        }
        break;
#if defined(SOKOL_VULKAN)
    case SH_TEX_VIDEOFRAME: {
        sh_video_t* v = sh_video_find(op->id);
        if (!v) {
            for (int i = 0; i < SH_VIDEO_MAX; i++) {
                if (g_video_tab[i].id == 0) { v = &g_video_tab[i]; break; }
            }
            if (!v) { g_video_fail = 1; break; }
            memset(v, 0, sizeof *v);
            v->id = op->id;
        }
        sh_video_import(v, (sh_video_frame_t*)op->data);
        break;
    }
#endif
#if defined(SH_VIDEO_DXZC)
    case SH_TEX_VIDEODX: {
        sh_video_t* v = sh_video_find(op->id);
        if (!v) {
            for (int i = 0; i < SH_VIDEO_MAX; i++) {
                if (g_video_tab[i].id == 0) { v = &g_video_tab[i]; break; }
            }
            if (!v) { g_video_fail = 1; break; }
            memset(v, 0, sizeof *v);
            v->id = op->id;
        }
        sh_dx_frame_t* f = (sh_dx_frame_t*)op->data;
        // registration touches the D3D resource through the interop —
        // hold the same CS the A side's decode/VP work holds (the MT
        // protection flag is not guaranteed to have stuck, see the probe)
        EnterCriticalSection(&g_dx_mx);
        sh_dx_wrap_t* wr = sh_dx_wrap(v, (void*)f->tex, f->w, f->h);
        LeaveCriticalSection(&g_dx_mx);
        if (!wr) {
            if (getenv("EGUI_VIDEO_DEBUG"))
                fprintf(stderr, "[dxzc] VIDEODX wrap FAIL\n");
            g_video_fail = 1; break;
        }
        v->cur = *wr; // struct copy — the draw samples these
        v->w = f->w;
        v->h = f->h;
        break;
    }
#endif
    }
}

// ---- EGUI_BENCH_GRAPH: sokol-side frame-time overlay (render thread, C) --
//
// The render-thread half of the live bench — the STACKED BAR GRAPH,
// with its OWN flag: EGUI_BENCH_GRAPH (any non-"0"), independent of
// EGUI_BENCH (the Crystal-side HUD — apps showing just an fps readout
// don't pay for this sampling and the GPU timer queries). The Crystal
// half is the egui HUD in src/egui/driver/sokol.cr, module FrameBench
// (its runtime graph= forwards here as egui_cr_bench_set). While
// EGUI_BENCH_GRAPH is set, every vsync tick samples four numbers:
//   gap  — entry→entry time: the WHOLE tick (vsync wait + swap stall
//          included; the swap runs after the callback returns)
//   tick — time spent inside the frame callback
//   tex  — texture deltas (creates/updates/destroys → sg_update_image)
//   rep  — the packet replay (sgl emission + sg_commit)
// and sh_bench_overlay paints the history as stacked bars over the
// replayed frame: green replay / yellow tex / blue wait+swap (gap−tick)
// / purple gpu (the sokol_gfx frame's GPU execution time — a
// GL_TIME_ELAPSED query around the replay pass, harvested 1–3 ticks
// after submission, so it OVERLAPS the CPU segments rather than adding
// to the tick; "did the GPU itself choke on this frame") / red line =
// 16.7 ms budget; a magenta top edge warns the newest tick replayed
// past 75% of the sgl vertex cap (SH_SGL_VERTEX_CAP — geometry past
// the cap is silently dropped, see sgl_setup).
#define SH_BN 240
static int sh_b_on = -1;
// Runtime toggle request from the A thread (egui_cr_bench_set →
// FrameBench.graph= on the Crystal side): -1 = no request yet. The render
// thread applies it at its next tick boundary — see sh_rt_frame_cb.
static int sh_b_req = -1;
static double sh_b_gap[SH_BN], sh_b_tick[SH_BN], sh_b_tex[SH_BN],
              sh_b_rep[SH_BN], sh_b_gpu[SH_BN];
static int sh_b_verts[SH_BN];
static int sh_b_n, sh_b_head;
static double sh_b_last_entry, sh_b_tex_acc, sh_b_rep_acc, sh_b_gpu_acc;
static int sh_b_verts_acc;
// Rising-edge latches for the vertex-cap watch (see sh_rt_frame_cb):
// one stderr line per episode — DROPPED (past the working cap) and
// heavy-frame (past the old 256k default, nothing dropped).
static int sh_b_ovf_warned;
static int sh_b_heavy_warned;

// --logfps's SILENT sampling (FrameBench.logfps_enable →
// egui_cr_bench_sample): the tick sampler above only runs on the
// DETACHED path (sh_rt_frame_cb), but --logfps must work everywhere.
// On the DIRECT path (the macOS legacy loop) it drives the same GL
// timer query around the app's own pass (egui_cr_begin/end_pass) and
// keeps this ring of per-frame GPU times. No overlay, no graph — the
// numbers leave through egui_cr_bench_gpu into the Crystal-side
// report file.
static int sh_b_sample = 0;
static double sh_dgpu[SH_BN];
static int sh_dgpu_n, sh_dgpu_head;

static int sh_bench_sampling(void) {
    return sh_b_on > 0 || sh_b_sample > 0;
}

// Runtime switch from the A thread (logfps on/off). Called before the
// loop starts — begin/end_pass read it on the render/main thread.
void egui_cr_bench_sample(int on) {
    sh_b_sample = on ? 1 : 0;
    sh_dgpu_n = 0;
    sh_dgpu_head = 0;
    if (getenv("EGUI_LOGFPS_DEBUG"))
        fprintf(stderr, "[logfps] bench_sample=%d\n", sh_b_sample);
}

// Per-frame GPU times (SECONDS, oldest→newest) for the --logfps
// report: the direct-path ring, or — on the detached path, where the
// tick sampler already harvests the queries — its per-tick gpu ring.
// Returns the sample count written (≤ max). Diagnostic-grade locking:
// on the detached path this reads the render thread's ring without a
// lock (rare torn doubles are acceptable for a report; on the direct
// path both sides run on the same thread).
int egui_cr_bench_gpu(double* out, int max) {
    if (sh_dgpu_n > 0) {
        int n = sh_dgpu_n < max ? sh_dgpu_n : max;
        int start = (sh_dgpu_head - n + SH_BN) % SH_BN;
        for (int i = 0; i < n; i++)
            out[i] = sh_dgpu[(start + i) % SH_BN];
        return n;
    }
    if (sh_b_n > 0) {
        int n = sh_b_n < max ? sh_b_n : max;
        int start = (sh_b_head - n + SH_BN) % SH_BN;
        for (int i = 0; i < n; i++)
            out[i] = sh_b_gpu[(start + i) % SH_BN];
        return n;
    }
    return 0;
}

static int sh_gpu_supported(void); // GL timer queries (section below)

static int sh_bench_on(void) {
    if (sh_b_on < 0) {
        const char* e = getenv("EGUI_BENCH_GRAPH");
        sh_b_on = (e && *e && strcmp(e, "0") != 0) ? 1 : 0;
        if (sh_b_on)
            fprintf(stderr, "[bench] sokol-side overlay on (render thread): "
                    "one bar per vsync tick — green replay / yellow tex / "
                    "blue wait+swap / purple gpu (sokol_gfx pass) / "
                    "red line 16.7ms / "
                    "magenta edge = sgl vertex overflow%s\n",
                    sh_gpu_supported() ? "" :
                    " [gpu bars off: GL timer queries unsupported here]");
    }
    return sh_b_on;
}

// Runtime toggle of the GRAPH (FrameBench.graph= on the Crystal side):
// the A thread only records the request here (an int store — relaxed
// cross-thread); the render thread applies it at the tick boundary in
// sh_rt_frame_cb, before the sampling block and before sh_replay's
// pass, so a flip never lands mid-pass (it would orphan a GL timer
// query: sh_gpu_begin without its end). Flipping resets the history so
// the bar graph starts clean instead of splicing onto pre-toggle
// samples. EGUI_BENCH_GRAPH at boot stays the opt-in default; this is
// the on-the-fly override, and it wins over the env either way. The
// EGUI_BENCH env (the Crystal-side HUD) never routes here — the graph
// is its own flag.
void egui_cr_bench_set(int on) {
    sh_b_req = on ? 1 : 0;
}

// FRAME_OVERLAY: the REAL screen frame counter — frames the compositor
// actually took, not loop ticks. On Android that's the presented-frame
// counter (egui_cr_present_note: one increment per accepted
// eglSwapBuffers; swap-interval 1 paces each to a display vsync; the
// idle path's skipped swaps don't advance it). Elsewhere every loop
// tick presents, so sapp_frame_count (one increment per _sapp_frame)
// already equals the presented count. uint64 → Int64; a trivial global
// read, no locking (sokol keeps it in plain static memory).
long long egui_cr_frame_count(void) {
#if defined(__ANDROID__)
    return (long long)g_present_count;
#else
    return (long long)sapp_frame_count();
#endif
}

// FRAME_OVERLAY's big number: frames sokol drew with NEW data (see
// sh_draw_note / g_new_count) — a fresh packet on the detached path, a
// live app paint on the direct path. The buffer-refresh replay, the
// 1 s unfocused-cadence replay and the boot clear passes draw the same
// content and don't advance it: the number is the content frame rate,
// not the sg-commit rate.
long long egui_cr_new_frame_count(void) {
    return (long long)g_new_count;
}

// Poll a file descriptor for readability with a millisecond deadline
// (POLLIN), return: 1 readable, 0 timeout, -1 error. The A loop's
// doorbell wait used to be a blocking read with read_timeout — the
// timeout path RAISES IO::TimeoutError, and an exception (with its
// captured backtrace) per busy frame was pure garbage on the frame
// path. poll+read-when-ready keeps the wait exception-free. Plain
// POSIX; the win32 build never calls it (its doorbell is a socket
// handled on the Crystal side).
int egui_cr_poll_fd(long long fd, int timeout_ms) {
#if defined(_WIN32)
    (void)fd; (void)timeout_ms;
    return -1;
#else
    struct pollfd pfd;
    pfd.fd = (int)fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    if (timeout_ms < 0) timeout_ms = 0;
    int r = poll(&pfd, 1, timeout_ms);
    if (r < 0) return -1;
    return (pfd.revents & POLLIN) ? 1 : 0;
#endif
}

// Boost the CALLING thread to USER_INTERACTIVE QoS. The detached A
// worker (Crystal's Concurrent EC thread) inherits whatever QoS the
// creating context had — under the Metal loop that lands it on
// efficiency cores, tripling the whole Crystal-side frame cost (the
// GL binary's A thread happens to stay on P-cores). a_loop calls this
// once at startup: the UI producer is interactive by definition.
// No-op off Apple (returns -1).
int egui_cr_thread_qos_boost(void) {
#if defined(__APPLE__)
    return (int)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#else
    return -1;
#endif
}

static void sh_bench_quad(float x, float y, float w, float h,
                          unsigned char r, unsigned char g, unsigned char b,
                          unsigned char a) {
    sgl_begin_quads();
    sgl_v2f_c4b(x, y, r, g, b, a);
    sgl_v2f_c4b(x + w, y, r, g, b, a);
    sgl_v2f_c4b(x + w, y + h, r, g, b, a);
    sgl_v2f_c4b(x, y + h, r, g, b, a);
    sgl_end();
}

// --- baked bench font (legend labels) ---------------------------------------
// A real TTF baked offline into src/c_extensions/bench_font.h (regenerate with
// `python3 scripts/make_bench_font.py`): ASCII glyphs with coverage
// antialiasing + metrics. The alpha plane is expanded once into an
// RGBA8 atlas (RGB=255, A=coverage — sgl's FS multiplies texture*
// color, so coverage rides the alpha channel) and drawn as one
// textured quad per glyph through the same g_alpha_pip blend pipeline
// the plain-color bars use.
#include "bench_font.h"

static sg_view g_bench_font_view; // 0 until the atlas is up
static unsigned char g_bench_font_rgba[BENCH_FONT_W * BENCH_FONT_H * 4];

// Lazily create the atlas texture — OUTSIDE a pass (called from
// sh_replay next to sh_white_tex_ensure, so GL objects exist on the
// render thread before the first overlay records).
static void sh_bench_font_ensure(void) {
    if (g_bench_font_view.id || !sh_gl_ok()) return;
    for (int i = 0; i < BENCH_FONT_W * BENCH_FONT_H; i++) {
        g_bench_font_rgba[i * 4 + 0] = 255;
        g_bench_font_rgba[i * 4 + 1] = 255;
        g_bench_font_rgba[i * 4 + 2] = 255;
        g_bench_font_rgba[i * 4 + 3] = bench_font_a[i];
    }
    sg_image img = sg_make_image(&(sg_image_desc){
        .width = BENCH_FONT_W, .height = BENCH_FONT_H,
        .usage = {.immutable = true},
        .label = "egui-cr-bench-font",
        .data = {.mip_levels[0] = {.ptr = g_bench_font_rgba,
                                  .size = sizeof g_bench_font_rgba}},
    });
    if (!img.id) return;
    g_bench_font_view = sg_make_view(&(sg_view_desc){
        .texture = {.image = img}, .label = "egui-cr-bench-font-view" });
}

static const bench_glyph_t* sh_bench_glyph(char c) {
    unsigned u = (unsigned char)c;
    if (u < BENCH_FONT_FIRST || u >= BENCH_FONT_FIRST + BENCH_FONT_N)
        return NULL;
    return &bench_font_g[u - BENCH_FONT_FIRST];
}

// Draw `s` at (x, y) — y is the ASCENDER line of the text (PIL "la"
// anchor; glyph pixels go at y + y0, so most caps start ~y+3). One
// sgl layer's vertex stream, textured quads. Returns the x just past
// the text. Unknown chars advance a blank cell.
static float sh_bench_text(float x, float y, const char* s,
                           unsigned char r, unsigned char g, unsigned char b,
                           unsigned char a) {
    if (!g_bench_font_view.id) return x; // atlas not up: draw nothing
    float u_step = 1.0f / (float)BENCH_FONT_W;
    float v_step = 1.0f / (float)BENCH_FONT_H;
    sgl_enable_texture();
    sgl_texture(g_bench_font_view, g_linear_sampler);
    sgl_begin_quads();
    for (; *s; s++) {
        const bench_glyph_t* gl = sh_bench_glyph(*s);
        if (gl && gl->w > 0 && gl->h > 0) {
            float gx = x + (float)gl->x0, gy = y + (float)gl->y0;
            float gw = (float)gl->w, gh = (float)gl->h;
            float u0 = (float)gl->x * u_step, v0 = (float)gl->y * v_step;
            float u1 = (float)(gl->x + gl->w) * u_step;
            float v1 = (float)(gl->y + gl->h) * v_step;
            sgl_v2f_t2f_c4b(gx, gy, u0, v0, r, g, b, a);
            sgl_v2f_t2f_c4b(gx + gw, gy, u1, v0, r, g, b, a);
            sgl_v2f_t2f_c4b(gx + gw, gy + gh, u1, v1, r, g, b, a);
            sgl_v2f_t2f_c4b(gx, gy + gh, u0, v1, r, g, b, a);
        }
        x += gl ? (float)gl->adv4 * 0.25f : 5.0f;
    }
    sgl_end();
    sgl_disable_texture();
    return x;
}

static float sh_bench_text_w(const char* s) {
    float w = 0.0f;
    for (; *s; s++) {
        const bench_glyph_t* gl = sh_bench_glyph(*s);
        w += gl ? (float)gl->adv4 * 0.25f : 5.0f;
    }
    return w;
}

// --- GPU frame time (GL timer queries) -------------------------------------
//
// The bars above answer "where did the CPU tick go"; this answers "how
// long did the GPU take to EXECUTE the frame's sokol_gfx work". One
// GL_TIME_ELAPSED query wraps sh_replay's whole pass (begin_pass →
// commit); the result is polled non-blocking on later ticks (queries
// complete 1–3 frames after submission) and accumulated into
// sh_b_gpu_acc, which the tick sampler attributes to the harvesting
// tick. When the GPU is the bottleneck every tick harvests ~one full
// frame's worth of ns, so the purple bar reads as the real GPU frame
// time; harvested sums can briefly spike when several queries retire on
// the same tick.
//
// GL_TIME_ELAPSED is core since GL 3.3 (every SOKOL_GLCORE desktop
// context sokol_app creates); GLES3 would need the disjoint-timer
// extension and Windows GLCORE resolves symbols through sokol's own
// loader, so both stay off — sh_gpu_supported() reports 0 there and the
// overlay simply has no purple segment.
#if defined(SOKOL_GLCORE) && !defined(_WIN32)
#define SH_GPU_QN 8 // queries in flight (≈ ticks of readback latency)
static unsigned int sh_gpu_q[SH_GPU_QN];
static int sh_gpu_q_pending[SH_GPU_QN];
static int sh_gpu_q_init = 0;
static int sh_gpu_next = 0;
static int sh_gpu_active = 0; // a query is open (begin without end)

static int sh_gpu_supported(void) { return 1; }

// Issue this tick's query — call right before sg_begin_pass.
static void sh_gpu_begin(void) {
    if (!sh_gpu_q_init) {
        glGenQueries(SH_GPU_QN, sh_gpu_q);
        for (int i = 0; i < SH_GPU_QN; i++) sh_gpu_q_pending[i] = 0;
        sh_gpu_q_init = 1;
    }
    // skip if one is already open, or the ring slot we'd use still has
    // an unresolved query (GPU more than SH_GPU_QN ticks behind)
    if (sh_gpu_active || sh_gpu_q_pending[sh_gpu_next]) return;
    glBeginQuery(GL_TIME_ELAPSED, sh_gpu_q[sh_gpu_next]);
    sh_gpu_active = 1;
}

// Close the query — call right after sg_commit.
static void sh_gpu_end(void) {
    if (!sh_gpu_active) return;
    glEndQuery(GL_TIME_ELAPSED);
    sh_gpu_active = 0;
    sh_gpu_q_pending[sh_gpu_next] = 1;
    sh_gpu_next = (sh_gpu_next + 1) % SH_GPU_QN;
}

// Retire whatever queries the GPU has finished; their ns go into this
// tick's sh_b_gpu_acc. Non-blocking by design — a blocking
// GL_QUERY_RESULT read would stall the render thread on the very work
// being measured.
static void sh_gpu_poll(void) {
    if (!sh_gpu_q_init) return;
    for (int i = 0; i < SH_GPU_QN; i++) {
        if (!sh_gpu_q_pending[i]) continue;
        int done = 0;
        glGetQueryObjectiv(sh_gpu_q[i], GL_QUERY_RESULT_AVAILABLE, &done);
        if (!done) continue;
        unsigned int ns = 0;
        glGetQueryObjectuiv(sh_gpu_q[i], GL_QUERY_RESULT, &ns);
        if (getenv("EGUI_LOGFPS_DEBUG"))
            fprintf(stderr, "[logfps] gpu query retired: %u ns\n", ns);
        sh_b_gpu_acc += (double)ns * 1e-9;
        sh_gpu_q_pending[i] = 0;
    }
}
#else // no GPU timing on this backend — no-op stubs keep call sites uniform
static int sh_gpu_supported(void) { return 0; }
static void sh_gpu_begin(void) { }
static void sh_gpu_end(void) { }
static void sh_gpu_poll(void) { }
#endif

// Direct-path --logfps tick: retire finished GPU queries and fold the
// harvested seconds into the sh_dgpu ring — one slot per frame. (A
// harvested sum can briefly spike when several queries retire on the
// same frame — same caveat as the graph's purple bar.) Defined here,
// after the query section, so sh_gpu_poll is in scope.
static void sh_gpu_drain_direct(void) {
    sh_gpu_poll();
    if (sh_b_gpu_acc > 0.0) {
        sh_dgpu[sh_dgpu_head] = sh_b_gpu_acc;
        sh_dgpu_head = (sh_dgpu_head + 1) % SH_BN;
        if (sh_dgpu_n < SH_BN) sh_dgpu_n++;
        sh_b_gpu_acc = 0.0;
    }
}

// Record the overlay as one fresh sgl layer AFTER every replay pass —
// sh_sdf_frame's layer walk then draws it last, over the frame. Called
// from sh_replay, before the draw phase (sokol_gl uploads its vertex
// buffer once per frame, so this must be recorded, not drawn).
static void sh_bench_overlay(sh_packet_t* p) {
    if (sh_b_on <= 0 || sh_b_n < 2) return;
    float w = (float)p->fb_w / p->ppp, h = (float)p->fb_h / p->ppp;
    if (w < 160.0f || h < 140.0f) return;
    const float bw = 4.0f, gp = 2.0f, gh = 100.0f, margin = 12.0f;
    // Bar count: history depth, capped by ~45% of the frame width so
    // the graph never reaches over the Crystal-side HUD on the left.
    int n_max = (int)(0.45f * w / (bw + gp));
    if (n_max > 132) n_max = 132;
    const int N = sh_b_n < n_max ? sh_b_n : n_max;
    if (N < 2) return;
    const float graph_w = (float)N * (bw + gp);
    // Clear the status bar / notch: the fb is the FULL canvas (the
    // app carves the insets out itself via VisibleScreen), so this
    // top-right anchor must add them — sh_safe_* are mirrored by
    // egui_cr_safe_area for this render thread; 0 on desktops.
    const float x0 = w - margin - graph_w - sh_safe_right,
                y0 = margin + sh_safe_top;

    // Autoscale to the tallest visible tick (floor 20 ms so a quiet
    // trace doesn't magnify noise into full-height bars). The purple
    // GPU segment stacks ABOVE the blue one, so the scale has to cover
    // gap+gpu per tick.
    double max_s = 0.020;
    for (int i = 0; i < N; i++) {
        int idx0 = (sh_b_head + SH_BN - 1 - i) % SH_BN;
        double g = sh_b_gap[idx0] + sh_b_gpu[idx0];
        if (g > max_s) max_s = g;
    }
    const float scale = gh / (float)max_s;

    sgl_layer(++g_sdf_layer); // above every replay-pass layer
    sgl_viewport(0, 0, p->fb_w, p->fb_h, true);
    sh_sgl_scissor(0.0f, 0.0f, (float)p->fb_w, (float)p->fb_h, true);
    // The ortho of the (last) replay pass still maps points 1:1 — the
    // bars below are in point space.
    sgl_push_pipeline();
    sgl_load_pipeline(g_alpha_pip);

    // Legend strip under the bars (baked Noto Sans atlas, see
    // bench_font.h / scripts/make_bench_font.py). Text y is the
    // ascender line: caps span roughly ly+3 .. ly+12, so the 5pt color
    // swatches sit mid-x-height at ly+2. The entries WRAP inside the
    // panel width — a portrait frame's graph is ~half the screen and
    // one row never fits, so the strip flows onto as many leg_h rows
    // as needed (a phone typically gets two: the phase colors, then
    // the budget lines). Budget lines carry their frame rate next to
    // the ms: 60/90/200 fps.
    const float leg_h = 18.0f;
    const float gap = 10.0f;
    char gpu_v[16] = "";
    if (sh_gpu_supported())
        snprintf(gpu_v, sizeof gpu_v, "%.1f ms",
                 sh_b_gpu[(sh_b_head + SH_BN - 1) % SH_BN] * 1e3);
    struct leg_ent { const char* label; float r, g, b, sw_h;
                     const char* value; };
    const struct leg_ent ents[] = {
        {"replay",        90, 220, 120, 5.0f, NULL},
        {"tex",          235, 200,  60, 5.0f, NULL},
        {"wait+swap",     90, 140, 235, 5.0f, NULL},
        {"60fps 16.7ms", 235,  80,  80, 1.0f, NULL},
        {"90fps 11.1ms", 255, 150,  50, 1.0f, NULL},
        {"200fps 5.0ms",  60, 220, 235, 1.0f, NULL},
        {"gpu",          170, 120, 255, 5.0f, gpu_v},
    };
    const int n_ents = (int)(sizeof ents / sizeof ents[0]);
    // entry advance: 5pt swatch + 2pt gap + label (+ live value) + gap
    #define SH_LEG_W(e) (7.0f + sh_bench_text_w((e)->label) + \
                         ((e)->value ? 4.0f + sh_bench_text_w((e)->value) \
                                     : 0.0f) + gap)
    // wrap pass: count rows against the panel's inner right edge
    const float panel_w = graph_w + 8.0f;
    const float panel_r = x0 - 4.0f + panel_w - 6.0f;
    int rows = 1;
    float lx = x0;
    for (int i = 0; i < n_ents; i++) {
        float w = SH_LEG_W(&ents[i]);
        if (lx > x0 && lx + w - gap > panel_r) { rows++; lx = x0; }
        lx += w;
    }
    sh_bench_quad(x0 - 4.0f, y0 - 4.0f, panel_w,
                  gh + 8.0f + (float)rows * leg_h + 4.0f, 16, 16, 24, 200);
    // draw pass: same wrap arithmetic, entries flow left to right
    lx = x0;
    float ly = y0 + gh + 6.0f;
    for (int i = 0; i < n_ents; i++) {
        const struct leg_ent* e = &ents[i];
        float w = SH_LEG_W(e);
        if (lx > x0 && lx + w - gap > panel_r) { ly += leg_h; lx = x0; }
        // line-style swatches (1pt) sit on the x-height, boxes mid
        sh_bench_quad(lx, ly + (e->sw_h > 1.0f ? 2.0f : 5.0f), 5.0f,
                      e->sw_h, (unsigned char)e->r, (unsigned char)e->g,
                      (unsigned char)e->b, 255);
        float lx2 = sh_bench_text(lx + 7.0f, ly, e->label, 220, 220, 230, 255);
        if (e->value)
            sh_bench_text(lx2 + 4.0f, ly, e->value, 220, 220, 230, 255);
        lx += w;
    }
    #undef SH_LEG_W
    // Bars oldest → newest. Vertex y grows down: replay (green) at the
    // bottom, tex (yellow) above it, wait+swap (blue) on top, and the
    // GPU time (purple) above that — it overlaps CPU time (the GPU
    // executes while the thread waits), so the bar reads bottom-up as
    // "CPU work, then idle, and separately the GPU churned this long".
    for (int i = N - 1; i >= 0; i--) {
        int idx = (sh_b_head + SH_BN - 1 - i) % SH_BN;
        float rh = (float)(sh_b_rep[idx] * (double)scale);
        float th = (float)(sh_b_tex[idx] * (double)scale);
        double out = sh_b_gap[idx] - sh_b_tick[idx];
        if (out < 0.0) out = 0.0;
        float oh = (float)(out * (double)scale);
        float guh = (float)(sh_b_gpu[idx] * (double)scale);
        float bx = x0 + (float)(N - 1 - i) * (bw + gp);
        float yb = y0 + gh; // graph bottom (gh: const graph height)
        if (rh > 0.0f) sh_bench_quad(bx, yb - rh, bw, rh, 90, 220, 120, 230);
        if (th > 0.0f) sh_bench_quad(bx, yb - rh - th, bw, th, 235, 200, 60, 230);
        if (oh > 0.0f) sh_bench_quad(bx, yb - rh - th - oh, bw, oh,
                                     90, 140, 235, 230);
        if (guh > 0.0f) sh_bench_quad(bx, yb - rh - th - oh - guh, bw, guh,
                                     170, 120, 255, 230);
    }
    // 16.7 ms budget line (the 60 Hz frame)…
    sh_bench_quad(x0 - 4.0f, y0 + gh - 0.0167f * scale, graph_w + 8.0f,
                  1.0f, 235, 80, 80, 255);
    // …and 11.1 ms (the 90 Hz frame)…
    sh_bench_quad(x0 - 4.0f, y0 + gh - 0.0111f * scale, graph_w + 8.0f,
                  1.0f, 255, 150, 50, 255);
    // …and 5.0 ms (the 200 Hz frame).
    sh_bench_quad(x0 - 4.0f, y0 + gh - 0.005f * scale, graph_w + 8.0f,
                  1.0f, 60, 220, 235, 255);
    // sgl vertex-cap warning on the newest tick (>75% of the cap).
    if (sh_b_verts[(sh_b_head + SH_BN - 1) % SH_BN] >
        g_sgl_vertex_cap / 4 * 3)
        sh_bench_quad(x0 - 4.0f, y0 - 4.0f, graph_w + 8.0f, 2.0f,
                      255, 60, 255, 255);
    sgl_pop_pipeline();
}

// ---- R-side replay ------------------------------------------------------------

static void sh_ensure_pipelines(void);
static void sh_resize_dbg_check(sh_packet_t* pkt); // EGUI_RESIZE_DBG=1

// One replay pass of the packet's op stream. `vp_w/vp_h` is the GL
// viewport (window px); the ortho always spans the packet's POINT space,
// so a viewport larger than the packet magnifies the content — that
// mapping is what the edge-fill passes use, clipped to the exposed
// strip. `strip` (0 none, 1 right, 2 bottom) forces a scissor to the
// exposed region and ignores the packet's own scissors (their scaled
// rects would un-clip the pass).
static void sh_replay_pass(sh_packet_t* p, int vp_w, int vp_h, int strip) {
    float sx = (float)vp_w / (float)p->fb_w;
    float sy = (float)vp_h / (float)p->fb_h;
    float w = (float)p->fb_w / p->ppp;
    float h = (float)p->fb_h / p->ppp;
    // Replay-side rounded-clip state (the pkt twin of g_clip_on):
    // SH_OP_CLIP_MASK/UNMASK flip it, SH_OP_PIPE/SDF consume it — one
    // op stream, one thread, no cross-thread state.
    int clip_on = 0;
    // Open scroll brackets (composited scroll — SH_OP_SCROLL_*): each
    // frame carries its own delta (own + enclosing, points) and its
    // EFFECTIVE window — the recorded window shifted by the deltas of
    // the ENCLOSING brackets only. Geometry under an open bracket
    // rides the modelview translate; scissors and stencil masks are
    // translated by the cumulative delta and intersected with every
    // enclosing window (the window is the fixed present-time clip).
    struct { float dx, dy, ex, ey, ew, eh; } scr[8];
    int scr_n = 0;
    float scr_dx = 0.0f, scr_dy = 0.0f; // cumulative of all open brackets
    // A fresh sgl layer per pass keeps a stashed SDF batch of a LATER
    // pass from drawing after this pass's head commands (one batch per
    // layer — see sh_sdf_frame). Layer 0 on the first pass.
    if (g_sdf_layer > 0 || g_sdf_segs_n > 0) {
        g_sdf_layer += 1;
        sgl_layer(g_sdf_layer);
    }
    sgl_viewport(0, 0, vp_w, vp_h, true);
    sgl_matrix_mode_projection();
    sgl_load_identity();
    sgl_ortho(0.0f, w, h, 0.0f, -1.0f, 1.0f);
    sgl_matrix_mode_modelview();
    sgl_load_identity();
    if (strip == 1) { // right: window px right of the packet's edge
        sh_sgl_scissor((float)p->fb_w, 0.0f,
                          (float)vp_w - (float)p->fb_w, (float)vp_h, true);
    } else if (strip == 2) { // bottom: full width below the packet's edge
        sh_sgl_scissor(0.0f, (float)p->fb_h,
                          (float)vp_w, (float)vp_h - (float)p->fb_h, true);
    }

    const uint32_t* op = p->ops;
    const uint32_t* end = p->ops + p->ops_len;
    while (op < end) {
        switch (*op++) {
        case SH_OP_SCISSOR: {
            float x = sh_u2f(op[0]), y = sh_u2f(op[1]);
            float sw = sh_u2f(op[2]), sh = sh_u2f(op[3]);
            if (!strip && scr_n > 0) {
                // Inside a scroll bracket: the recorded rect is
                // content-relative — move with the cumulative delta,
                // then bound it by every enclosing effective window
                // (screen-fixed). A fully-scissored-away rect clamps
                // to empty and draws nothing, like the A-side culling.
                //
                // UNIT MISMATCH: the scissor op is framebuffer pixels
                // (the emitter scales the point-space clip by ppp —
                // see scissor_rect in the Crystal driver), while the
                // bracket window/deltas are points (the descriptor
                // contract). Intersecting them raw clamps the content
                // to the top-left ppp²- shrunken quarter of the
                // window — invisible on ppp=1 (Linux X11), broken on
                // every HiDPI backend (macOS Metal, ppp=2). Convert
                // the bracket side to device pixels first.
                float q = p->ppp > 0.0f ? p->ppp : 1.0f;
                x -= scr_dx * q;
                y -= scr_dy * q;
                for (int i = 0; i < scr_n; i++) {
                    float x0 = scr[i].ex * q;
                    float y0 = scr[i].ey * q;
                    float x1 = x0 + scr[i].ew * q;
                    float y1 = y0 + scr[i].eh * q;
                    if (x < x0) { sw -= x0 - x; x = x0; }
                    if (y < y0) { sh -= y0 - y; y = y0; }
                    if (x + sw > x1) sw = x1 - x;
                    if (y + sh > y1) sh = y1 - y;
                }
                if (sw < 0.0f) sw = 0.0f;
                if (sh < 0.0f) sh = 0.0f;
            }
            if (!strip) {
                sh_sgl_scissor(x * sx, y * sy, sw * sx, sh * sy, true);
            }
            op += 4;
            break;
        }
        case SH_OP_PIPE: {
            int st = clip_on && sh_stencil_ok();
            sgl_pipeline pip;
            if (g_scrtex_pip_on) {
                // Rasterizing into the GPU-scroll RT: the depth-less twins
                // (see sh_scrtex_ctx_ensure). Rounded clips never run here
                // (CLIP_MASK ops make a bracket fall back to the translate
                // path), so the stencil variants are never picked.
                pip = op[0] == 1 ? g_scrtex_replace_pip
                     : op[0] == 2 ? g_scrtex_text_pip
                                  : g_scrtex_alpha_pip;
            } else {
                pip = op[0] == 1 ? (st ? g_replace_pip_st : g_replace_pip)
                     : op[0] == 2 ? (st ? g_text_pip_st : g_text_pip)
                                  : (st ? g_alpha_pip_st : g_alpha_pip);
            }
            sgl_push_pipeline();
            sgl_load_pipeline(pip);
            op += 1;
            break;
        }
        case SH_OP_PIPE_POP: sgl_pop_pipeline(); break;
        case SH_OP_TEX: {
            sh_tex_t* t = sh_tex_find(op[0]);
            sg_view view = t ? t->view : g_white_tex.view;
            if (!t) {
                sh_white_tex_ensure();
                if (getenv("EGUI_FRAME_DEBUG"))
                    fprintf(stderr, "[tex] OP_TEX unknown id=%u -> white\n", op[0]);
            }
            sgl_texture(view, op[1] ? g_nearest_sampler : g_linear_sampler);
            op += 2;
            break;
        }
        case SH_OP_TEX_ON:  sgl_enable_texture(); break;
        case SH_OP_TEX_OFF: sgl_disable_texture(); break;
        case SH_OP_BEGIN:   sgl_begin_quads(); break;
        case SH_OP_END:     sgl_end(); break;
        case SH_OP_V: {
            uint32_t c = op[2];
            if (!strip) sh_b_verts_acc++;
            sgl_v2f_c4b(sh_u2f(op[0]), sh_u2f(op[1]),
                        c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF,
                        (c >> 24) & 0xFF);
            op += 3;
            break;
        }
        case SH_OP_VT: {
            uint32_t c = op[4];
            if (!strip) sh_b_verts_acc++;
            sgl_v2f_t2f_c4b(sh_u2f(op[0]), sh_u2f(op[1]), sh_u2f(op[2]),
                            sh_u2f(op[3]), c & 0xFF, (c >> 8) & 0xFF,
                            (c >> 16) & 0xFF, (c >> 24) & 0xFF);
            op += 5;
            break;
        }
        case SH_OP_MESH3D: {
            float mvp[16];
            for (int i = 0; i < 16; i++) mvp[i] = sh_u2f(op[i]);
            int flags = (int)op[16];
            int vx = (int)op[17], vy = (int)op[18];
            int vw = (int)op[19], vh = (int)op[20];
            int count = (int)op[21];
            op += 22;
            sh_draw_mesh3d(mvp, flags & 1, (flags >> 1) & 1,
                           (int)(vx * sx), (int)(vy * sy),
                           (int)(vw * sx), (int)(vh * sy), count,
                           (const unsigned char*)op, vp_w, vp_h, p->ppp);
            op += (size_t)count * 4;
            break;
        }
        case SH_OP_SDF: {
            float cx = sh_u2f(op[0]), cy = sh_u2f(op[1]);
            float cw = sh_u2f(op[2]), ch = sh_u2f(op[3]);
            int count = (int)op[4];
            int stencil = (int)op[5];
            uint32_t view = op[6];
            op += 7;
            // Not drawn here: the batch is stashed and drawn between
            // the sgl layers at the end of sh_replay (sh_sdf_frame) —
            // the instance floats ride the op stream until then. The
            // per-instance clips ride the instances; no seg scissor
            // (strip passes still skip whole batches via !strip).
            sh_sdf_stash(!strip, cx * sx, cy * sy, cw * sx, ch * sy,
                         (const float*)op, count, 0, stencil, view);
            op += (size_t)count * SH_SDF_INST_FLOATS;
            break;
        }
        case SH_OP_TEXT: {
            // One text run: [atlas id, glyph count, stencil] + the
            // count×12 glyph floats. Drawn INLINE (sgl quads bracket in
            // sh_text_run), unlike SDF's end-of-pass stash — text
            // interleaves with the layers around it by issue order.
            uint32_t view_id = op[0];
            int count = (int)op[1];
            int stencil = (int)op[2];
            op += 3;
            if (getenv("EGUI_TEXT_DEBUG") && !strip) {
                const float* g = (const float*)op;
                fprintf(stderr, "[text] view=%u n=%d st=%d "
                        "xy=(%.1f,%.1f)-(%.1f,%.1f) uv=(%.3f,%.3f) rgba=%u,%u,%u,%u\n",
                        view_id, count, stencil,
                        count > 0 ? g[0] : -1.0f, count > 0 ? g[1] : -1.0f,
                        count > 0 ? g[2] : -1.0f, count > 0 ? g[3] : -1.0f,
                        count > 0 ? g[4] : -1.0f, count > 0 ? g[5] : -1.0f,
                        count > 0 ? (unsigned)g[8] : 0u,
                        count > 0 ? (unsigned)g[9] : 0u,
                        count > 0 ? (unsigned)g[10] : 0u,
                        count > 0 ? (unsigned)g[11] : 0u);
            }
            if (!strip)
                sh_text_run(view_id, (const float*)op, count, stencil);
            op += (size_t)count * SH_TEXT_FLOATS;
            break;
        }
        case SH_OP_CLIP_MASK: {
            // Rounded-clip bracket (pkt twins of egui_cr_clip_mask):
            // bbox in packet px → replay px via sx/sy; the geometry
            // ppp magnifies with the same sx. Strip passes skip masks
            // like they skip scissors (their content is unmasked).
            // The mask draws through its own uniform-fed pipeline —
            // the bracket's modelview does NOT reach it, so inside a
            // scroll bracket the bbox is translated by hand.
            if (getenv("EGUI_CLIP_DEBUG")) {
                static int rp_once = 0;
                if (!rp_once) {
                    rp_once = 1;
                    fprintf(stderr,
                            "[clip/replay] stencil_ok=%d depth_fmt=%d mask_state=%d sdf_state=%d\n",
                            (int)sh_stencil_ok(), (int)sapp_depth_format(),
                            (int)g_mask_state, (int)g_sdf_state);
                }
            }
            float x = sh_u2f(op[0]), y = sh_u2f(op[1]);
            float w = sh_u2f(op[2]), h = sh_u2f(op[3]);
            float rtl = sh_u2f(op[4]), rtr = sh_u2f(op[5]);
            float rbr = sh_u2f(op[6]), rbl = sh_u2f(op[7]);
            float ppp = sh_u2f(op[8]);
            op += 9;
            if (!strip && sh_stencil_ok()) {
                x -= scr_dx * sx;
                y -= scr_dy * sy;
                sh_clip_stash(1, 1, x * sx, y * sy, w * sx, h * sy,
                              rtl, rtr, rbr, rbl, ppp * ((sx + sy) * 0.5f));
                clip_on = 1;
                sh_clip_base_pip(1);
            }
            break;
        }
        case SH_OP_CLIP_UNMASK: {
            float x = sh_u2f(op[0]), y = sh_u2f(op[1]);
            float w = sh_u2f(op[2]), h = sh_u2f(op[3]);
            float ppp = sh_u2f(op[4]);
            op += 5;
            if (!strip && sh_stencil_ok()) {
                x -= scr_dx * sx;
                y -= scr_dy * sy;
                sh_clip_stash(2, 1, x * sx, y * sy, w * sx, h * sy,
                              0.0f, 0.0f, 0.0f, 0.0f,
                              ppp * ((sx + sy) * 0.5f));
                clip_on = 0;
                sh_clip_base_pip(0);
            }
            break;
        }
        case SH_OP_XFORM: {
            // 2D affine bracket: push the matrix stack and load the
            // modelview — everything until the matching POP draws
            // under it (geometry only; scissors/stencils unaffected).
            float m[16];
            for (int i = 0; i < 16; i++) m[i] = sh_u2f(op[i]);
            op += 16;
            sgl_push_matrix();
            sgl_matrix_mode_modelview();
            sgl_load_matrix(m);
            break;
        }
        case SH_OP_XFORM_POP: sgl_pop_matrix(); break;
        case SH_OP_VIDEO: {
            float vx = sh_u2f(op[0]), vy = sh_u2f(op[1]);
            float vw2 = sh_u2f(op[2]), vh2 = sh_u2f(op[3]);
            float cx = sh_u2f(op[4]), cy = sh_u2f(op[5]);
            float cw = sh_u2f(op[6]), ch = sh_u2f(op[7]);
            uint32_t vid = op[8];
            int rot = (int)op[9];
            op += 10;
            if (scr_n > 0) { // composited scroll: translate like geometry
                vx -= scr_dx; vy -= scr_dy;
                cx -= scr_dx; cy -= scr_dy;
            }
            // clip semantics: 0×0 = ambient (full pass)
            int apply_clip = cw > 0.0f && ch > 0.0f;
#if defined(SH_VIDEO)
            // ZC (Vulkan/DXZC) and the macOS detached loop both ride the
            // quad in the opstream — stash it on the replay thread. The
            // macOS legacy loop never emits the op (it stashes at paint
            // time, on this very thread — see egui_cr_pkt_video).
            sh_video_stash(apply_clip, vx, vy, vw2, vh2,
                           cx, cy, cw, ch, vid, rot);
#else
            (void)vid; (void)apply_clip; (void)rot;
#endif
            break;
        }
        case SH_OP_BLUR: {
            float bx = sh_u2f(op[0]), by = sh_u2f(op[1]);
            float bw = sh_u2f(op[2]), bh = sh_u2f(op[3]);
            float cx = sh_u2f(op[4]), cy = sh_u2f(op[5]);
            float cw = sh_u2f(op[6]), ch = sh_u2f(op[7]);
            uint32_t view = op[8];
            float u0 = sh_u2f(op[9]), v0 = sh_u2f(op[10]);
            float u1 = sh_u2f(op[11]), v1 = sh_u2f(op[12]);
            float radius = sh_u2f(op[13]);
            op += 14;
            if (scr_n > 0) { // composited scroll: translate like geometry
                bx -= scr_dx; by -= scr_dy;
                cx -= scr_dx; cy -= scr_dy;
            }
            int apply_clip = cw > 0.0f && ch > 0.0f;
#if !defined(SOKOL_VULKAN)
            // clip_on is THIS walk's bracket state (the mask op before
            // this one opened it, the unmask after will close it) — the
            // emission thread's g_clip_on is already end-of-frame there.
            sh_blur_stash(apply_clip, bx, by, bw, bh,
                          cx, cy, cw, ch, view, u0, v0, u1, v1, radius,
                          clip_on);
#else
            (void)view; (void)u0; (void)v0; (void)u1; (void)v1;
            (void)radius; (void)apply_clip; (void)bx; (void)by;
            (void)bw; (void)bh;
#endif
            break;
        }
        case SH_OP_SHADER: {
            uint32_t id = op[0];
            float vx = sh_u2f(op[1]), vy = sh_u2f(op[2]);
            float vw2 = sh_u2f(op[3]), vh2 = sh_u2f(op[4]);
            float cx = sh_u2f(op[5]), cy = sh_u2f(op[6]);
            float cw = sh_u2f(op[7]), ch = sh_u2f(op[8]);
            op += 9;
            if (scr_n > 0) { // composited scroll: translate like geometry
                vx -= scr_dx; vy -= scr_dy;
                cx -= scr_dx; cy -= scr_dy;
            }
            int apply_clip = cw > 0.0f && ch > 0.0f;
            sh_csh_stash(apply_clip, vx, vy, vw2, vh2,
                         cx, cy, cw, ch, id, (const float*)op, 0);
            op += SH_CSH_UFLOATS;
            break;
        }
        case SH_OP_SCROLL_BEGIN: {
            uint32_t idx = op[0];
            op += 1;
            if (scr_n < 8 && idx < (uint32_t)p->scrolls_n) {
                sh_scroll_t* s = &p->scrolls[idx];
                float dx, dy;
                sh_scroll_delta(s, p->ppp, &dx, &dy);
                // Register in the applied table (stage 2 gesture state
                // reads it; the stamp prunes churned ids).
                sh_applied_t* a = sh_applied_find(s->id);
                if (!a && g_applied_n < SH_APPLIED_MAX) {
                    a = &g_applied[g_applied_n++];
                    a->id = s->id;
                    a->ox = s->ox;
                    a->oy = s->oy;
                    a->last_wheel = -1e9;
                }
                if (a) a->used = g_pkt_gen;
                scr[scr_n].dx = scr_dx + dx;
                scr[scr_n].dy = scr_dy + dy;
                scr[scr_n].ex = s->wx - scr_dx; // enclosing-only shift
                scr[scr_n].ey = s->wy - scr_dy;
                scr[scr_n].ew = s->ww;
                scr[scr_n].eh = s->wh;
                scr_dx = scr[scr_n].dx;
                scr_dy = scr[scr_n].dy;
                scr_n++;
                sgl_push_matrix();
                sgl_matrix_mode_modelview();
                sgl_translate(-dx, -dy, 0.0f);
            }
            break;
        }
        case SH_OP_SCROLL_END:
            if (scr_n > 0) {
                scr_n--;
                scr_dx = scr_n ? scr[scr_n - 1].dx : 0.0f;
                scr_dy = scr_n ? scr[scr_n - 1].dy : 0.0f;
                sgl_pop_matrix();
            }
            break;
        case SH_OP_SCROLL_TEX: {
            // GPU scroll present (plans/completed/GPU_SCROLL.md): ONE
            // textured quad from the bracket's offscreen texture — the
            // uv window follows the live applied offset, the scissor is
            // the bracket window clipped by the enclosing brackets. The
            // recorded ops are gone from this stream (spliced at intake,
            // rasterized once per content generation).
            uint32_t idx = op[0];
            op += 1;
            if (strip) break; // strip passes re-present 1:1 content only
            if (idx >= (uint32_t)p->scrolls_n) break;
            sh_scroll_t* s = &p->scrolls[idx];
            sh_scrtex_t* L = sh_scrtex_find(s->id);
            if (!L || !L->tex.id || s->cw <= 0.0f || s->ch <= 0.0f) break;
            // Offset authority — the same rules as sh_scroll_delta: the
            // applied table while the gesture is live, else the packet's
            // recorded offset (A leads: programmatic scrolls, thumbs).
            double ax = s->ox, ay = s->oy;
            sh_applied_t* a = sh_applied_find(s->id);
            if (a && sh_applied_live(a)) {
                ax = a->ox; ay = a->oy;
            } else if (a) {
                a->ox = ax; a->oy = ay;
                a->vx = a->vy = 0.0;
            }
            float ppp = p->ppp > 0.0f ? p->ppp : 1.0f;
            // Whole-device-pixel rounding: the baked glyph quads are
            // device-grid-snapped — a fractional uv would shimmer text
            // (the same reason sh_scroll_delta rounds its translate).
            ax = floor(ax * ppp + 0.5) / ppp;
            ay = floor(ay * ppp + 0.5) / ppp;
            // Effective window: ours shifted by the ENCLOSING brackets'
            // cumulative delta and clipped by their windows — the recipe
            // of a content scissor (see SH_OP_SCISSOR).
            float q = ppp;
            float x = (s->wx - scr_dx) * q, y = (s->wy - scr_dy) * q;
            float w2 = s->ww * q, h2 = s->wh * q;
            for (int k = 0; k < scr_n; k++) {
                float kx0 = scr[k].ex * q, ky0 = scr[k].ey * q;
                float kx1 = kx0 + scr[k].ew * q, ky1 = ky0 + scr[k].eh * q;
                if (x < kx0) { w2 -= kx0 - x; x = kx0; }
                if (y < ky0) { h2 -= ky0 - y; y = ky0; }
                if (x + w2 > kx1) w2 = kx1 - x;
                if (y + h2 > ky1) h2 = ky1 - y;
            }
            if (w2 < 0.0f) w2 = 0.0f;
            if (h2 < 0.0f) h2 = 0.0f;
            sh_sgl_scissor(x * sx, y * sy, w2 * sx, h2 * sy, true);
            // uv: the RT covers the WHOLE content in content-local coords
            // (independent of the baked offset); the window's top-left
            // shows local (ax, ay).
            float u0 = (float)(ax / (double)s->cw);
            float u1 = (float)((ax + s->ww) / (double)s->cw);
            float v0 = (float)(ay / (double)s->ch);
            float v1 = (float)((ay + s->wh) / (double)s->ch);
            u0 = fmaxf(0.0f, fminf(1.0f, u0));
            u1 = fmaxf(0.0f, fminf(1.0f, u1));
            v0 = fmaxf(0.0f, fminf(1.0f, v0));
            v1 = fmaxf(0.0f, fminf(1.0f, v1));
            if (!g_linear_sampler.id) sh_sampler_ensure();
            sgl_push_pipeline();
            sgl_load_pipeline(clip_on && sh_stencil_ok() ? g_alpha_pip_st
                                                         : g_alpha_pip);
            sgl_texture(L->tex, g_linear_sampler);
            sgl_enable_texture();
            sgl_begin_quads();
            float wx0 = s->wx, wy0 = s->wy;
            float wx1 = s->wx + s->ww, wy1 = s->wy + s->wh;
            // tl, tr, br, bl — the quad vertex order of every other path
            sgl_v2f_t2f_c4b(wx0, wy0, u0, v0, 255, 255, 255, 255);
            sgl_v2f_t2f_c4b(wx1, wy0, u1, v0, 255, 255, 255, 255);
            sgl_v2f_t2f_c4b(wx1, wy1, u1, v1, 255, 255, 255, 255);
            sgl_v2f_t2f_c4b(wx0, wy1, u0, v1, 255, 255, 255, 255);
            sgl_end();
            sgl_disable_texture();
            sgl_pop_pipeline();
            // leave clean state for the ops that follow
            sh_sgl_scissor(0.0f, 0.0f, (float)vp_w, (float)vp_h, true);
            break;
        }
        default: // corrupted stream — drop the rest of the frame
            op = end;
            break;
        }
    }
}

// ---- GPU scroll: bake, splice, prune ------------------------------------------
// (the sh_scrtex_t table lives with the applied-offset section above)

// Total word size of one op (opcode included) — the walk the replay switch
// performs implicitly, made explicit so the intake splice can find brackets.
// 0 = unknown/corrupted. MUST stay in sync with sh_replay_pass's switch.
static int sh_op_words(const uint32_t* op) {
    switch (op[0]) {
    case SH_OP_SCISSOR: return 5;
    case SH_OP_PIPE: return 2;
    case SH_OP_PIPE_POP: case SH_OP_TEX_ON: case SH_OP_TEX_OFF:
    case SH_OP_BEGIN: case SH_OP_END: case SH_OP_XFORM_POP:
    case SH_OP_SCROLL_END:
        return 1;
    case SH_OP_TEX: return 3;
    case SH_OP_V: return 4;
    case SH_OP_VT: return 6;
    case SH_OP_XFORM: return 17;
    case SH_OP_TEXT: {
        int count = (int)op[2];
        return 4 + count * SH_TEXT_FLOATS;
    }
    case SH_OP_SCROLL_BEGIN: return 2;
    case SH_OP_SCROLL_TEX: return 2;
    case SH_OP_MESH3D: {
        int count = (int)op[22];
        return 23 + count * 4;
    }
    case SH_OP_SDF: {
        int count = (int)op[5];
        return 8 + count * SH_SDF_INST_FLOATS;
    }
    case SH_OP_CLIP_MASK: return 10;
    case SH_OP_CLIP_UNMASK: return 6;
    case SH_OP_VIDEO: return 11;
    case SH_OP_BLUR: return 15;
    case SH_OP_SHADER: return 10 + SH_CSH_UFLOATS;
    default: return 0;
    }
}

// Can this op be baked into a GPU-scroll texture? The rasterization replays
// the op stream through the plain sgl 2D path; everything that draws through
// its own pipeline/state machinery (Mesh3D, SDF instances, rounded-clip
// stencils, video quads, kawase blur, custom shaders), absolute-matrix
// XFORMs (they would discard the content-origin translate) and NESTED
// scroll brackets (their live offsets would freeze into the texture)
// cannot — those brackets keep the translate path.
static int sh_scrtex_op_ok(const uint32_t* op) {
    switch (op[0]) {
    case SH_OP_SCISSOR: case SH_OP_PIPE: case SH_OP_PIPE_POP:
    case SH_OP_TEX: case SH_OP_TEX_ON: case SH_OP_TEX_OFF:
    case SH_OP_BEGIN: case SH_OP_END: case SH_OP_V: case SH_OP_VT:
    case SH_OP_TEXT:
        return 1;
    default:
        return 0;
    }
}

// Bake `ops[0..ops_n)` (the bracket's content ops, screen-point space with
// the recorded offset baked in) into L's offscreen texture. Returns 1 when
// the layer is presentable. Runs at packet intake on R: no pass is open
// (image create/destroy is legal), the pre-ops (glyph atlas textures)
// already ran, and the raster sgl context isolates the recorded commands
// from the default context.
//
// The bake re-plays the ops through sh_replay_pass itself on a FAKE packet
// whose framebuffer IS the RT: the pass's own ortho/viewport setup maps
// content-local points onto RT pixels, a synthetic XFORM head supplies the
// content-origin translate, and the captured SCISSOR ops are rewritten to
// RT-local pixels (the bracket-window intersection, precomputed).
static int sh_scrtex_bake(sh_packet_t* p, sh_scroll_t* s, sh_scrtex_t* L,
                          const uint32_t* ops, int ops_n) {
    float ppp = p->ppp > 0.0f ? p->ppp : 1.0f;
    int w = (int)ceilf(s->cw * ppp);
    int h = (int)ceilf(s->ch * ppp);
    if (w < 1 || h < 1) return 0;
    sg_limits lim = sg_query_limits();
    if (w > lim.max_image_size_2d || h > lim.max_image_size_2d) {
        if (getenv("EGUI_FRAME_DEBUG"))
            fprintf(stderr, "[scrtex] fallback id=%llu rt=%dx%d > limit\n",
                    (unsigned long long)s->id, w, h);
        return 0;
    }
    // fresh? (same content generation, same RT geometry)
    if (L->img.id && L->tex.id && L->att.id && L->gen == s->gen &&
        L->w == w && L->h == h && L->ppp == ppp)
        return 1;
    if (!sh_scrtex_ctx_ensure()) return 0;
    if (L->w != w || L->h != h || !L->img.id) {
        // (re)create the RT — persistent like the kawase chains, but the
        // GPU-scroll layer covers the WHOLE content, no band
        if (L->img.id) { // size change: destroy outside any pass
            if (L->att.id) sg_destroy_view(L->att);
            if (L->tex.id) sg_destroy_view(L->tex);
            if (L->img.id) sg_destroy_image(L->img);
            memset(L, 0, sizeof *L);
            L->id = s->id;
            L->tick = ++g_scrtex_tick;
        }
        L->img = sg_make_image(&(sg_image_desc){
            .usage = {.color_attachment = true},
            .width = w, .height = h,
            .pixel_format = sh_scrtex_fmt(),
            .sample_count = 1,
            .label = "egui-cr-scrtex"});
        if (!L->img.id) return 0;
        L->att = sg_make_view(&(sg_view_desc){
            .color_attachment = {.image = L->img},
            .label = "egui-cr-scrtex-att"});
        L->tex = sg_make_view(&(sg_view_desc){
            .texture = {.image = L->img},
            .label = "egui-cr-scrtex-tex"});
        if (!L->att.id || !L->tex.id) {
            sh_scrtex_free(L);
            return 0;
        }
        L->w = w; L->h = h;
    }
    // capture: [XFORM translate(-x0,-y0)] + content (scissors rewritten
    // to RT-local px) + [XFORM_POP]
    float x0 = s->wx - s->ox, y0 = s->wy - s->oy;
    uint32_t* buf = (uint32_t*)malloc(
        (size_t)(ops_n + 18) * sizeof(uint32_t));
    if (!buf) return 0;
    int n = 0;
    buf[n++] = SH_OP_XFORM;
    {
        float m[16];
        memset(m, 0, sizeof m);
        m[0] = 1.0f; m[5] = 1.0f; m[10] = 1.0f; m[15] = 1.0f;
        m[12] = -x0; m[13] = -y0;
        for (int i = 0; i < 16; i++) buf[n++] = sh_f2u(m[i]);
    }
    memcpy(buf + n, ops, (size_t)ops_n * sizeof(uint32_t));
    // rewrite the content scissors into RT-local px (packet-fb px minus
    // the content origin, clamped to the RT — what the bracket window
    // intersection would clip away)
    {
        int i = n;
        while (i < n + ops_n) {
            if (buf[i] == SH_OP_SCISSOR) {
                float x = sh_u2f(buf[i + 1]), y = sh_u2f(buf[i + 2]);
                float sw = sh_u2f(buf[i + 3]), shh = sh_u2f(buf[i + 4]);
                x -= x0 * ppp;
                y -= y0 * ppp;
                if (x < 0.0f) { sw += x; x = 0.0f; }
                if (y < 0.0f) { shh += y; y = 0.0f; }
                if (x + sw > (float)w) sw = (float)w - x;
                if (y + shh > (float)h) shh = (float)h - y;
                if (sw < 0.0f) sw = 0.0f;
                if (shh < 0.0f) shh = 0.0f;
                buf[i + 1] = sh_f2u(x);
                buf[i + 2] = sh_f2u(y);
                buf[i + 3] = sh_f2u(sw);
                buf[i + 4] = sh_f2u(shh);
                i += 5;
            } else {
                i += sh_op_words(&buf[i]);
            }
        }
    }
    n += ops_n;
    buf[n++] = SH_OP_XFORM_POP;
    // rasterize: the offscreen pass, the raster sgl context, the fake
    // packet (fb == RT → the pass's own scale/ortho setup maps
    // content-local points onto RT px)
    sg_begin_pass(&(sg_pass){
        .attachments = {.colors[0] = L->att},
        .action = {.colors[0] = {.load_action = SG_LOADACTION_CLEAR,
                                 .clear_value = {0.0f, 0.0f, 0.0f, 0.0f}}},
    });
    sgl_set_context(g_scrtex_ctx);
    g_scrtex_pip_on = 1;
    sh_packet_t fake;
    memset(&fake, 0, sizeof fake);
    fake.fb_w = w;
    fake.fb_h = h;
    fake.ppp = ppp;
    fake.ops = buf;
    fake.ops_len = n;
    sh_replay_pass(&fake, w, h, 0);
    // draw every layer the pass setup may have bumped (plain sgl_draw
    // covers layer 0 only — see sh_sdf_frame)
    for (int l = 0; l <= g_sdf_layer; l++) sgl_draw_layer(l);
    g_scrtex_pip_on = 0;
    sgl_set_context(sgl_default_context());
    sg_end_pass();
    free(buf);
    L->gen = s->gen;
    L->ppp = ppp;
    if (getenv("EGUI_FRAME_DEBUG"))
        fprintf(stderr, "[scrtex] rasterize id=%llu gen=%u %dx%d ops=%d\n",
                (unsigned long long)s->id, s->gen, w, h, ops_n);
    return 1;
}

// GPU-scroll intake: walk the fresh packet's opstream, bake every
// texture-mode bracket into its offscreen layer and SPLICE the bracket's
// ops out of the stream (replaced by SH_OP_SCROLL_TEX — the replay then
// presents one quad). Brackets with unbakeable content keep their ops
// inline: the existing translate path, unchanged semantics. Also mirrors
// the SH_OP_SCROLL_BEGIN replay handler's applied-entry registration
// (that handler no longer runs for spliced brackets).
static void sh_scrtex_splice(sh_packet_t* p) {
    if (!p || p->ops_len <= 0 || p->scrolls_n <= 0) return;
    if (!sh_scrtex_on()) return;
    // NOTE: no MSAA gate — the rasterization runs entirely on the scrtex
    // twins (sample 1, depth NONE) into a sample-1 RT; the present-time
    // quad draws on the DEFAULT context/pipelines (whatever the swapchain
    // sample count is), sampling the resolved texture. MSAA and non-MSAA
    // never meet in one pass.
    uint32_t* ops = p->ops;
    int n = p->ops_len;
    int i = 0;
    while (i < n) {
        int sz = sh_op_words(&ops[i]);
        if (sz <= 0) return; // corrupted: leave the rest unspliced
        if (ops[i] != SH_OP_SCROLL_BEGIN) { i += sz; continue; }
        uint32_t idx = ops[i + 1];
        if (idx >= (uint32_t)p->scrolls_n) return;
        sh_scroll_t* s = &p->scrolls[idx];
        // applied-entry registration (the BEGIN replay handler's job)
        sh_applied_t* a = sh_applied_find(s->id);
        if (!a && g_applied_n < SH_APPLIED_MAX) {
            a = &g_applied[g_applied_n++];
            a->id = s->id;
            a->ox = s->ox;
            a->oy = s->oy;
            a->last_wheel = -1e9;
        }
        if (!s->texture || s->cw <= 0.0f || s->ch <= 0.0f) { i += sz; continue; }
        // find the matching END; any nested scroll or unbakeable op inside
        // → this bracket keeps the translate path
        int j = i + sz;
        int ok = 1;
        while (j < n && ops[j] != SH_OP_SCROLL_END) {
            int sz2 = sh_op_words(&ops[j]);
            if (sz2 <= 0 || !sh_scrtex_op_ok(&ops[j])) { ok = 0; break; }
            j += sz2;
        }
        if (!ok || j >= n) {
            if (getenv("EGUI_FRAME_DEBUG"))
                fprintf(stderr, "[scrtex] fallback id=%llu unbakeable ops\n",
                        (unsigned long long)s->id);
            i += sz;
            continue;
        }
        sh_scrtex_t* L = sh_scrtex_slot(s->id);
        if (!sh_scrtex_bake(p, s, L, &ops[i + 2], j - (i + 2))) {
            i += sz;
            continue;
        }
        // splice: [BEGIN idx][content…][END] → [SCROLL_TEX idx]
        ops[i] = SH_OP_SCROLL_TEX;
        ops[i + 1] = idx;
        int range = j + 1 - i;
        if (range > 2) {
            memmove(&ops[i + 2], &ops[j + 1],
                    (size_t)(n - j - 1) * sizeof(uint32_t));
            n = p->ops_len = n - (range - 2);
        }
        i += 2;
    }
}

// Layer lifetime follows the applied table: an id the fresh packet no
// longer carries is dead (its SH_OP_SCROLL_TEX op went with it). Runs at
// intake — no pass open, image destruction is legal.
static void sh_scrtex_prune(sh_packet_t* fresh) {
    for (int i = 0; i < SH_SCRTEX_MAX; i++) {
        if (!g_scrtex[i].img.id) continue;
        int keep = 0;
        if (fresh)
            for (int k = 0; k < fresh->scrolls_n; k++)
                if (fresh->scrolls[k].id == g_scrtex[i].id) { keep = 1; break; }
        if (!keep) sh_scrtex_free(&g_scrtex[i]);
    }
}

static void sh_replay(sh_packet_t* p) {
    sh_ensure_pipelines();
    sh_sampler_ensure();
    sh_white_tex_ensure();
    sh_sdf_reset(); // stashed batches never survive a tick
#if defined(SH_VIDEO_UPLOAD)
    // VideoToolbox plane upload / Metal zero-copy wrap — between passes,
    // newest pending frame per tick (VALIDATE_UPDIMG_ONCE). On the
    // DIRECT path this flush runs from egui_cr_begin_pass (the paint
    // call IS the render thread there); on the DETACHED path begin_pass
    // early-returns into the packet builder on the A thread, so nothing
    // ever ran it: the pending NV12/CVPixelBuffer frames piled up, the
    // Y/UV images never materialized, and sh_draw_video bailed every
    // tick — audio and decode ran but the window showed no picture
    // (the inverted-macOS-loop regression). Drain here instead, same
    // coalescing contract, on the thread that owns the GL/Metal
    // context.
    sh_video_flush();
#endif
    // EGUI_BENCH_GRAPH / --logfps: time the whole sokol_gfx frame on
    // the GPU (query result retires on a later tick — see sh_gpu_poll).
    // The legend's baked font atlas only exists for the overlay.
    if (sh_bench_sampling()) sh_gpu_begin();
    if (sh_b_on > 0) sh_bench_font_ensure();
    // RECORD phase first: the replay only records sgl commands and
    // stashes segments — no pass needs to be open for any of it.
    // Base pass: the packet 1:1 at its own size (GL clips it to the
    // window when the window shrank).
    sh_replay_pass(p, p->fb_w, p->fb_h, 0);
    // Resize bridge (window grew past the packet — A's real-size frame is
    // still a doorbell roundtrip away; sh_rt_frame's draw-sync wait
    // usually closes that gap, this covers the misses): re-render the
    // packet magnified over the full window, SCISSORED to the exposed
    // strips. The content itself stays 1:1 — only its outermost slice
    // smears into the new region, so there is no whole-frame dolly zoom
    // (the v2 full-stretch read as one) and no unbacked strip for the
    // compositor to paint black. Shrink needs no fill: the 1:1 pass
    // already covers the window.
    int cw = sapp_width(), ch = sapp_height();
    if (cw > 0 && ch > 0 && (cw > p->fb_w || ch > p->fb_h)) {
        if (cw > p->fb_w) sh_replay_pass(p, cw, ch, 1);
        if (ch > p->fb_h) sh_replay_pass(p, cw, ch, 2);
    }
    sh_resize_dbg_check(p);
    sh_bench_overlay(p); // EGUI_BENCH_GRAPH: bar history, top layer (see above)
    // Blur chains: the offscreen kawase passes — MUST run with no pass
    // open, i.e. before the frame's swapchain pass begins (a swapchain
    // pass cannot be suspended and resumed on Metal — see
    // sh_blur_chain).
    sh_blur_chains_run((float)p->fb_w / p->ppp, (float)p->fb_h / p->ppp);
    sg_pass pass = {
        .swapchain = sglue_swapchain(),
        .action = {
            .colors[0] = {
                .load_action = SG_LOADACTION_CLEAR,
                .clear_value = { p->clear[0], p->clear[1], p->clear[2], p->clear[3] },
            },
        },
    };
#if defined(SOKOL_METAL) && defined(__APPLE__) && !defined(SH_IOS)
    // The replay-path twin of egui_cr_begin_pass's stash: the capture
    // paths (--screenshot, EGUI_SHOT) read the frame's drawable CPU-side
    // (sh_mtl_grab_rgba); without this the detached loop never fills
    // g_mtl_frame_drawable and the two-phase grab waits forever.
    if (pass.swapchain.metal.current_drawable) {
        [g_mtl_frame_drawable release];
        g_mtl_frame_drawable =
            [(id<CAMetalDrawable>)pass.swapchain.metal.current_drawable retain];
    }
#endif
    // DRAW phase: the frame's ONE swapchain pass, opened after the blur
    // chains. sgl layers interleaved with the stashed SDF batches
    // (plain sgl_draw() when the frame has none — sh_sdf_frame).
    sg_begin_pass(&pass);
    sh_sdf_frame((float)p->fb_w / p->ppp, (float)p->fb_h / p->ppp);
    sg_end_pass();
    sg_commit();
    sh_draw_note();
    if (sh_bench_sampling()) sh_gpu_end();
    sh_resize_dbg_check(p);
}

// --- resize diagnostics (EGUI_RESIZE_DBG=1) -----------------------------
// Prints the live sokol window size vs the presented packet's size every
// tick, and when they disagree paints the unbacked strip (the pixels a
// compositor would otherwise flash black) RED on top of the frame — the
// exact mismatch frame is then visible, not inferred. Called at the end
// of sh_replay (the detached path, where replay-vs-window mismatches
// exist; the legacy path draws and swaps at one size by construction).
static int sh_rsz_dbg = -1;
static void sh_resize_dbg_check(sh_packet_t* pkt) {
    if (sh_rsz_dbg < 0) sh_rsz_dbg = getenv("EGUI_RESIZE_DBG") ? 1 : 0;
    if (!sh_rsz_dbg) return;
    int cw = sapp_width(), ch = sapp_height();
    if (pkt->fb_w == cw && pkt->fb_h == ch) {
        fprintf(stderr, "[rsz] window %dx%d  packet %dx%d\n", cw, ch,
                pkt->fb_w, pkt->fb_h);
        return;
    }
    fprintf(stderr, "[rsz] window %dx%d  packet %dx%d  MISMATCH\n", cw, ch,
            pkt->fb_w, pkt->fb_h);
    // Runs INSIDE sh_replay's pass (before sgl_draw): re-map to the
    // full-stretch space (viewport = window, ortho = packet points) and
    // accumulate red quads over the exposed strips; the frame's own
    // sgl_draw() submits them with everything else.
    float pw = (float)pkt->fb_w / pkt->ppp, ph = (float)pkt->fb_h / pkt->ppp;
    float ww = (float)cw / pkt->ppp, wh = (float)ch / pkt->ppp;
    sgl_viewport(0, 0, cw, ch, true);
    sgl_matrix_mode_projection();
    sgl_load_identity();
    sgl_ortho(0.0f, pw, ph, 0.0f, -1.0f, 1.0f);
    sgl_matrix_mode_modelview();
    sgl_load_identity();
    sh_sgl_scissor(0.0f, 0.0f, (float)cw, (float)ch, true);
    sgl_disable_texture();
    sgl_begin_quads();
    if (ww > pw) { // right strip: tl, tr, br, bl (same order as #quad)
        sgl_v2f_c4b(pw, 0, 255, 0, 0, 255);
        sgl_v2f_c4b(ww, 0, 255, 0, 0, 255);
        sgl_v2f_c4b(ww, wh, 255, 0, 0, 255);
        sgl_v2f_c4b(pw, wh, 255, 0, 0, 255);
    }
    if (wh > ph) { // bottom strip
        sgl_v2f_c4b(0, ph, 255, 0, 0, 255);
        sgl_v2f_c4b(ww, ph, 255, 0, 0, 255);
        sgl_v2f_c4b(ww, wh, 255, 0, 0, 255);
        sgl_v2f_c4b(0, wh, 255, 0, 0, 255);
    }
    sgl_end();
}

// ---- R render tick (called from sokol's frame callback) ------------------------

// Debug frame capture (EGUI_SHOT=dir): glReadPixels of the back buffer
// right after a replay, written as PPM for the first few PRESENTED
// frames — visual verification of the packet/replay path without a
// screen grabber (XWayland windows can't be XGetImage'd). Thresholds
// are present counts, not vsync ticks: an occluded XWayland window can
// present as rarely as once a second.
#if defined(SOKOL_VULKAN) || defined(SOKOL_METAL)
// no GL entry points on the Vulkan/Metal backends — capture is debug tooling
#else
static int sh_shot_ticks[] = {3, 8, 20};
#endif
static void sh_shot(sh_packet_t* p) {
#if defined(SOKOL_VULKAN) || defined(SOKOL_METAL)
    (void)p; // no GL entry points on the Vulkan/Metal backends (debug tool only)
    return;
#else
    static const char* dir;
    static int idx;
    if (!dir) { dir = getenv("EGUI_SHOT"); if (!dir) dir = (const char*)-1; }
    // Strip mode (EGUI_SHOT_STRIP=1): capture EVERY presented frame (up
    // to EGUI_SHOT_N, default 400), writing only a vertical strip
    // (EGUI_SHOT_X0..EGUI_SHOT_X1, packet pixels) — enough to watch one
    // widget column across frames at full present rate without a
    // screen grabber. Bumps the {3,8,20} default mode entirely.
    static int strip_mode = -1, strip_max, strip_x0, strip_x1;
    static uint32_t strip_n;
    if (strip_mode < 0) {
        const char* v;
        strip_mode = getenv("EGUI_SHOT_STRIP") ? 1 : 0;
        strip_max = 400;
        if ((v = getenv("EGUI_SHOT_N")) != NULL) strip_max = atoi(v);
        strip_x0 = 500; strip_x1 = 600;
        if ((v = getenv("EGUI_SHOT_X0")) != NULL) strip_x0 = atoi(v);
        if ((v = getenv("EGUI_SHOT_X1")) != NULL) strip_x1 = atoi(v);
    }
    if ((intptr_t)dir == -1) return;
    if (strip_mode) {
        if ((int)strip_n >= strip_max) return;
        char* px = (char*)malloc((size_t)p->fb_w * p->fb_h * 3);
        if (!px) return;
        #if !defined(_SAPP_WIN32)
        glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
        #endif
        glPixelStorei(GL_PACK_ALIGNMENT, 1);
        glReadPixels(0, 0, p->fb_w, p->fb_h, GL_RGB, GL_UNSIGNED_BYTE, px);
        int x0 = strip_x0 < 0 ? 0 : strip_x0;
        int x1 = strip_x1 > p->fb_w ? p->fb_w : strip_x1;
        if (x1 > x0) {
            char path[512];
            snprintf(path, sizeof path, "%s/strip_%06u.ppm", dir, strip_n);
            FILE* f = fopen(path, "wb");
            if (f) {
                fprintf(f, "P6\n%d %d\n255\n", x1 - x0, p->fb_h);
                for (int y = p->fb_h - 1; y >= 0; y--)
                    fwrite(px + (size_t)y * p->fb_w * 3 + (size_t)x0 * 3,
                           1, (size_t)(x1 - x0) * 3, f);
                fclose(f);
            }
        }
        free(px);
        strip_n++;
        return;
    }
    if (idx >= 3) return;
    int tick = sh_shot_ticks[idx];
    static uint32_t replay_count;
    replay_count++;
    if (replay_count < (uint32_t)tick) return;
    char* px = (char*)malloc((size_t)p->fb_w * p->fb_h * 3);
    if (!px) { idx++; return; }
    #if !defined(_SAPP_WIN32)
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    #endif
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, p->fb_w, p->fb_h, GL_RGB, GL_UNSIGNED_BYTE, px);
    char path[512];
    snprintf(path, sizeof path, "%s/frame_%d.ppm", dir, tick);
    FILE* f = fopen(path, "wb");
    if (f) {
        fprintf(f, "P6\n%d %d\n255\n", p->fb_w, p->fb_h);
        // flip vertically: GL origin is bottom-left
        for (int y = p->fb_h - 1; y >= 0; y--)
            fwrite(px + (size_t)y * p->fb_w * 3, 1, (size_t)p->fb_w * 3, f);
        fclose(f);
    }
    free(px);
    idx++;
#endif // !SOKOL_VULKAN
}

static sh_texop_t* g_post_pending;
static int g_post_pending_n;
#endif // _SAPP_LINUX || _SAPP_WIN32

// The screenshot path is shared by every backend (Crystal calls
// egui_cr_screenshot_request unconditionally), so it lives outside the
// detached-mailbox guard. Platforms without the detached section (iOS,
// Android) — single-threaded direct rendering — need no real atomics:
// plain loads/stores replace the ones above.
#if !defined(_SAPP_LINUX) && !defined(_SAPP_WIN32) && !defined(_SAPP_MACOS) && \
    !defined(_SAPP_IOS) && !defined(_SAPP_ANDROID)
#include <time.h>
typedef int sh_atom_i;
static int sh_ai_load(sh_atom_i* v) { return *v; }
static void sh_ai_store(sh_atom_i* v, int x) { *v = x; }
static double sh_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}
#endif

// ---- one-shot app screenshot (--screenshot <path>) -----------------------
//
// Egui.run parses the flag and calls egui_cr_screenshot_request before
// the loop starts. After SH_SHOT_AT seconds of runtime (default 1.0 —
// fonts baked, the first presented frames down; EGUI_SCREENSHOT_AT
// overrides), the first committed frame is read back RGBA from the back
// buffer and stashed; Crystal polls it on its next frame, PNG-encodes
// (Capybara::PNG), writes the file and quits. Both render paths hook in
// right after sg_commit (direct end_pass / detached replay tick).
// iOS Metal: no CPU-readable drawable (the layer is framebufferOnly) —
// the request functions degrade to no-op stubs there, like Vulkan.
#if !defined(SOKOL_VULKAN) && !(defined(SOKOL_METAL) && defined(SH_IOS))
#define SH_SHOT_AT_DEFAULT 1.0
static char* g_shot_path;
static sh_atom_i sh_shot_state; // 0 idle, 1 requested, 2 ready, 3 taken
static double sh_shot_t0 = -1.0;
// 1 = the review inspector's capture request: skip the SH_SHOT_AT
// warm-up delay (the app is already up, the frame is clean by contract)
// and re-arm after every free (the one-shot CLI flag path keeps 0).
static sh_atom_i sh_shot_now;
static unsigned char* g_shot_px; // RGBA, top-down (rows flipped)
static int sh_shot_w, sh_shot_h;

void egui_cr_screenshot_request(const char* path) {
    if (!path || !*path) return;
    if (sh_ai_load(&sh_shot_state) != 0) return; // one-shot
    char* dup = strdup(path);
    if (!dup) return;
    g_shot_path = dup;
    sh_shot_t0 = sh_now();
    sh_ai_store(&sh_shot_now, 0);
    sh_ai_store(&sh_shot_state, 1);
}

// Review inspector: a repeatable, delay-free capture request riding
// the same readback machine (state 1 → the next committed frame is
// stashed → poll takes it). free() re-arms the state to 0 so the
// next capture can request again — unlike the CLI one-shot.
void egui_cr_screenshot_capture(void) {
    if (sh_ai_load(&sh_shot_state) != 0) return; // busy: a capture is in flight
    sh_shot_t0 = sh_now();
    sh_ai_store(&sh_shot_now, 1);
    sh_ai_store(&sh_shot_state, 1);
}

unsigned char* egui_cr_screenshot_poll(int* w, int* h) {
    if (sh_ai_load(&sh_shot_state) != 2) return NULL;
    sh_ai_store(&sh_shot_state, 3);
    *w = sh_shot_w;
    *h = sh_shot_h;
    return g_shot_px; // freed by egui_cr_screenshot_free after encoding
}

void egui_cr_screenshot_free(void) {
    free(g_shot_px);
    g_shot_px = NULL;
    // Re-arm for the review inspector's next capture (the CLI
    // one-shot quits right after, so the reset is invisible there).
    sh_ai_store(&sh_shot_now, 0);
    sh_ai_store(&sh_shot_state, 0);
}

static void sh_screenshot_try(int w, int h) {
    if (sh_ai_load(&sh_shot_state) != 1) return;
    if (w <= 0 || h <= 0) return;
    static double at = -1.0;
    if (at < 0.0) {
        const char* v;
        at = SH_SHOT_AT_DEFAULT;
        if ((v = getenv("EGUI_SCREENSHOT_AT")) != NULL) {
            double d = atof(v);
            if (d >= 0.0) at = d;
        }
    }
    if (getenv("EGUI_SHOT_DEBUG"))
        fprintf(stderr, "[shot] try w=%d h=%d dt=%.2f at=%.2f\n",
                w, h, sh_now() - sh_shot_t0, at);
    if (!sh_ai_load(&sh_shot_now) && sh_now() - sh_shot_t0 < at) return;
#if defined(SOKOL_METAL) && defined(__APPLE__) && !defined(SH_IOS)
    // First call only retains the drawable (sh_mtl_grab_rgba's two-phase
    // contract) — the pixels land on the next frame's poll.
    unsigned char* flip = (unsigned char*)malloc((size_t)w * h * 4);
    if (!flip) return;
    if (!sh_mtl_grab_rgba(w, h, flip)) { free(flip); return; }
#else
    unsigned char* raw = (unsigned char*)malloc((size_t)w * h * 4);
    unsigned char* flip = (unsigned char*)malloc((size_t)w * h * 4);
    if (!raw || !flip) { free(raw); free(flip); return; }
    #if !defined(_SAPP_WIN32)
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    #endif
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, raw);
    for (int y = 0; y < h; y++) // GL origin is bottom-left
        memcpy(flip + (size_t)y * w * 4, raw + (size_t)(h - 1 - y) * w * 4,
               (size_t)w * 4);
    free(raw);
#endif
    free(g_shot_px); // a late resize could stash twice; keep the last
    g_shot_px = flip;
    sh_shot_w = w;
    sh_shot_h = h;
    sh_ai_store(&sh_shot_state, 2);
}
#else // Vulkan: no GL entry points — the request stays pending forever
void egui_cr_screenshot_request(const char* path) { (void)path; }
void egui_cr_screenshot_capture(void) {}
unsigned char* egui_cr_screenshot_poll(int* w, int* h) { (void)w; (void)h; return NULL; }
void egui_cr_screenshot_free(void) {}
static void sh_screenshot_try(int w, int h) { (void)w; (void)h; }
#endif

#if defined(_SAPP_LINUX) || defined(_SAPP_WIN32) || defined(_SAPP_MACOS) || \
    defined(_SAPP_IOS) || defined(_SAPP_ANDROID) // detached mailbox continues
// Window position cache: R refreshes it every few ticks (on its own
// connection / window thread) so A reads a slightly stale position
// instead of a condvar roundtrip. Without the cache a per-frame position
// query (the borderless example's status label) serialized A to R's tick
// — and when presents stall (an occluded XWayland window) A froze for
// the full roundtrip timeout, 2 s per frame.
static sh_atom_i sh_pos_x, sh_pos_y;
static sh_atom_i sh_pos_valid;
// Fullscreen cache for A, same contract: Window.fullscreen? is polled
// per frame by the video player (status chrome), and its sync
// roundtrip (SH_CMD_IS_FULLSCREEN) never wakes the waiter —
// sh_cmds_run replies to its memcpy'd batch copy, not to the poster's
// condvar — so every query burned the full 2 s deadline (two per
// frame = ~4 s stalls, 0.5 fps). Even with the heap-cmd queue fixed,
// the roundtrip parks A until R's NEXT drain (~a vsync tick) —
// sync_fullscreen plus the app's fullscreen? polls made that three
// roundtrips per frame, capping the produce loop at ~18 fps.
static sh_atom_i sh_fs_valid;
static sh_atom_i sh_fs_state;

// DIAG PERFECT_SCROLL (рывки при движении): крошки тика R — тик длиннее
// 9 мс (бюджет 8.33 на 120 Гц) с разбивкой tex (аплоады sg_update_image
// в sh_rt_frame ниже), и пропуск рефреша >12 мс (sh_rr_tick). Логкат,
// тег egui_cr; не чаще строки в 100 мс. Отладочные: включаются env-флагом
// EGUI_R_DIAG (любое непустое значение), по умолчанию ВЫКЛЮЧЕНЫ.
static double g_dbg_tex = 0.0;
static double g_dbg_tick_log_at = 0.0;
static int g_dbg_r_on = -1; // кэш EGUI_R_DIAG (-1 = ещё не прочитан)

// Включены ли крошки тика R (R gap/R tick): getenv один раз, дальше кэш.
static int sh_dbg_r_on(void) {
    if (g_dbg_r_on < 0) {
        const char* v = getenv("EGUI_R_DIAG");
        g_dbg_r_on = (v && v[0]) ? 1 : 0;
    }
    return g_dbg_r_on;
}

// PERFECT_SCROLL (2026-12-17, «рывки растут с глубиной скролла»):
// бюджет аплоадов текстур на тик. Замер: бёрст плиточных
// sg_update_image на входе новых рядов съедал тик ЦЕЛИКОМ (R tick
// 49.2 мс, tex 48.8 мс) → Choreographer пропускал рефреш → видимый
// рывок; глубже скролл — больше новых плиток — рывки «в середине и
// дальше везде». Отложенные аплоады паркуются в FIFO и доезжают
// следующими тиками; плитка до аплоада рисуется белым фолбэком
// (SH_OP_TEX unknown-id — контракт асинхронного лоадера). Только
// пиксельные create/update юзерских текстур: глиф-атлас (r8),
// видео-кадры (fd) и стриминговые поверхности не паркуются.
//
// БЕЛАЯ ВСПЫШКА (2026-12-17, Huawei): белый фолбэк — ок для плитки,
// въезжающей при скролле, но НЕ ок для подмены уже видимой текстуры
// (лестница просмотрщика: бокс 12-13 МБ приземлился, poll подменил
// слот и снёс старую текстуру — а аплоад новой в бюджет 3 мс не
// влезает, паркуется → кадр рисует белым, доезжает через 1-3 тика;
// полный кадр 93 МБ белел бы ~полсекунды). Крупные аплоады (>2 МБ)
// редки — по одному на ступень качества: их НЕ паркуем, они едут в
// тике целиком (один пропущенный vsync вместо вспышки). Бёрсты
// мелких плиток паркуются по-прежнему — их и лечил PERFECT_SCROLL.
#define SH_TEX_BUDGET_S 0.003
#define SH_TEX_DEFER_MIN_BYTES (2 * 1024 * 1024)
#define SH_TEX_DEFER_MAX 64
static sh_texop_t g_defer[SH_TEX_DEFER_MAX];
static int g_defer_n = 0;

static void sh_rt_frame(void) {
    sh_cmds_run(); // A→R window commands, on R's connection

    // Fullscreen cache refresh: cheap sapp read, every tick.
    sh_ai_store(&sh_fs_state, sapp_is_fullscreen());
    sh_ai_store(&sh_fs_valid, 1);

    // Position cache for A: refresh every ~15 ticks (~250 ms at 60 Hz)
    // — a single roundtrip, amortized. First success flips sh_pos_valid
    // and A stops blocking on WIN_POS_GET roundtrips entirely.
    static uint32_t pos_tick;
    if ((pos_tick++ % 15) == 0) {
        int x = 0, y = 0;
        if (egui_cr_window_position(&x, &y)) {
            sh_ai_store(&sh_pos_x, x);
            sh_ai_store(&sh_pos_y, y);
            sh_ai_store(&sh_pos_valid, 1);
        } else if (getenv("EGUI_FRAME_DEBUG")) {
            fprintf(stderr, "[pos] cache refresh failed on R\n");
        }
    }

    // Resize draw-sync: the WM applied a new size this tick (event_cb
    // stamped g_rsz_at; A was doorbelled the same moment) and the last
    // packet is stale. Wait for a packet AT THE CURRENT WINDOW SIZE —
    // not just any packet: A is usually mid-produce of an old-size
    // frame when the resize lands, and that stale publish would end the
    // wait early and present a mismatched frame (the whole-frame-stretch
    // era's permanent dolly zoom). Deadline keeps the present cadence;
    // on a miss sh_replay's edge-fill covers the exposed strip.
    if (g_pkt_last && sh_now() - g_rsz_at < 0.2 &&
        (g_pkt_last->fb_w != sapp_width() || g_pkt_last->fb_h != sapp_height())) {
        double budget = 0.012; // ms — fits the vsync frame with margin
        const char* wms = getenv("EGUI_RESIZE_WAIT_MS");
        if (wms) {
            double v = atof(wms);
            if (v >= 0.0 && v <= 50.0) budget = v / 1000.0;
        }
        if (budget > 0.0) {
            double deadline = sh_now() + budget;
            sh_mx_lock(&g_pkt_mx);
            for (;;) {
                if (g_pkt && g_pkt->fb_w == sapp_width() &&
                    g_pkt->fb_h == sapp_height()) break;
                if (sh_cv_wait_until(&g_pkt_cv, &g_pkt_mx, deadline) != 0)
                    break; // timeout (or spurious) — present what we have
            }
            sh_mx_unlock(&g_pkt_mx);
        }
    }

    sh_mx_lock(&g_pkt_mx);
    // PERFECT_SCROLL (produce-window margin): bounded wait for an
    // in-flight produce — see g_a_producing above. 2 ms cap keeps the
    // tick inside its budget even if A stalls (GC): we present what we
    // have, same as today.
    if (!g_pkt && sh_ai_load(&g_a_producing)) {
        double deadline = sh_now() + 0.002;
        while (!g_pkt && sh_now() < deadline)
            sh_cv_wait_until(&g_pkt_cv, &g_pkt_mx, deadline);
    }
    sh_packet_t* fresh = g_pkt;
    g_pkt = NULL;
    sh_mx_unlock(&g_pkt_mx);

    // VALIDATE_UPDIMG_ONCE (sokol panic → abort): a parked upload and a
    // NEWER op for the same id in the fresh packet would BOTH run in
    // this tick — two sg_update_image on one image in one frame. The
    // fresh op carries the newer pixels; drop the parked one.
    if (fresh) {
        for (int i = 0; i < g_defer_n; i++) {
            int drop = 0;
            for (int j = 0; j < fresh->pre_n; j++) {
                if (fresh->pre[j].id == g_defer[i].id) { drop = 1; break; }
            }
            if (drop) {
                sh_texop_free(&g_defer[i]);
                memmove(&g_defer[i], &g_defer[i + 1],
                        (size_t)(g_defer_n - i - 1) * sizeof(sh_texop_t));
                g_defer_n--;
                i--;
            }
        }
    }

    // ── upload budget (PERFECT_SCROLL): отложенные аплоады доезжают
    // первыми — порядок тот же, ОДНО общее окно бюджета с pre-ops ниже
    // (два отдельных окна дали 3+3=6 мс tex на тик — хуже рывков, чем
    // сам бёрст).
    double tex_bt = sh_now();
    {
        while (g_defer_n > 0 && sh_now() - tex_bt <= SH_TEX_BUDGET_S) {
            sh_texop_t* op = &g_defer[0];
            double t0 = sh_now();
            sh_tex_run(op);
            double op_ms = (sh_now() - t0) * 1000.0;
#if defined(__ANDROID__)
            if (op_ms > 3.0) // DIAG: кто медленный?
                __android_log_print(3, "egui_cr",
                    "texop(defer) kind=%d id=%u %dx%d r8=%d %.1fms",
                    (int)op->kind, op->id, op->w, op->h, op->r8, op_ms);
#endif
            sh_texop_free(op);
            memmove(&g_defer[0], &g_defer[1],
                    (size_t)(g_defer_n - 1) * sizeof(sh_texop_t));
            g_defer_n--;
        }
    }
    g_dbg_tex += sh_now() - tex_bt; // DIAG

    if (fresh) {
        if (getenv("EGUI_FRAME_DEBUG"))
            fprintf(stderr, "[pkt] render thread took packet ops=%d pre=%d\n",
                    fresh->ops_len, fresh->pre_n);
        // destroys deferred from the previous packet — its draws are done
        if (g_post_pending_n > 0) {
            double bt = sh_now();
            for (int i = 0; i < g_post_pending_n; i++) {
                sh_tex_run(&g_post_pending[i]);
                sh_texop_free(&g_post_pending[i]);
            }
            free(g_post_pending);
            g_post_pending = NULL;
            g_post_pending_n = 0;
            if (sh_b_on > 0) sh_b_tex_acc += sh_now() - bt;
            g_dbg_tex += sh_now() - bt; // DIAG: always, not just bench
        }
        double bt = sh_now();
        for (int i = 0; i < fresh->pre_n; i++) {
            sh_texop_t* op = &fresh->pre[i];
            // бюджет исчерпан и это пиксельный аплоад юзерской текстуры —
            // паркуем в FIFO (владение данными переезжает с пакетом
            // очереди; слот пакета зануляем, чтобы free не двойной)
            if (op->data && !op->r8 && !op->stream &&
                (op->kind == SH_TEX_CREATE || op->kind == SH_TEX_UPDATE) &&
                (size_t)op->w * op->h * 4 <= SH_TEX_DEFER_MIN_BYTES &&
                sh_now() - tex_bt > SH_TEX_BUDGET_S &&
                g_defer_n < SH_TEX_DEFER_MAX) {
                g_defer[g_defer_n++] = *op;
                op->data = NULL;
                continue;
            }
            double t0 = sh_now();
            sh_tex_run(op);
            double op_ms = (sh_now() - t0) * 1000.0;
#if defined(__ANDROID__)
            if (op_ms > 3.0) // DIAG: кто медленный?
                __android_log_print(3, "egui_cr",
                    "texop kind=%d id=%u %dx%d r8=%d %.1fms",
                    (int)op->kind, op->id, op->w, op->h, op->r8, op_ms);
#endif
            sh_texop_free(op);
            op->data = NULL;
        }
        if (sh_b_on > 0) sh_b_tex_acc += sh_now() - bt;
        g_dbg_tex += sh_now() - bt; // DIAG: always
        // GPU scroll: bake the texture brackets BEFORE the packet becomes
        // the replay source — the pre-ops (textures) already ran, no pass
        // is open (image create/destroy legal), and the spliced stream is
        // what every later tick replays.
        sh_scrtex_splice(fresh);
        sh_packet_free(g_pkt_last); // replaced content
        g_pkt_last = fresh;
        // Composited scroll: a new generation of descriptors — prune
        // applied-offset entries whose id the packet no longer carries
        // (virtual-list id churn must not grow the table).
        g_pkt_gen++;
        {
            int n = 0;
            for (int i = 0; i < g_applied_n; i++) {
                int keep = 0;
                for (int k = 0; k < fresh->scrolls_n; k++)
                    if (fresh->scrolls[k].id == g_applied[i].id) { keep = 1; break; }
                if (keep || sh_now() - g_applied[i].last_wheel < 1.0)
                    g_applied[n++] = g_applied[i];
            }
            g_applied_n = n;
        }
        // GPU-scroll layers: same lifetime rule (an id the packet no
        // longer carries is dead)
        sh_scrtex_prune(fresh);
        // this packet's destroys run before the NEXT packet's draws
        g_post_pending = fresh->post;
        g_post_pending_n = fresh->post_n;
        fresh->post = NULL;
        fresh->post_n = 0;
    }
    if (g_pkt_last) {
        // IDLE_NOT_FOCUSED.md: an unfocused or minimized window replays
        // its last packet at most once per second. Draw immediately when
        // a fresh packet arrives (event-driven catch-up frames — A
        // throttles itself to the same 1 Hz cadence when unfocused, so
        // an animating hidden window still lands on ~1 fps) or when
        // composited scroll is live (wheels/flings set g_scroll_dirty on
        // this thread — hover-scrolling an unfocused window keeps its
        // smooth motion). Otherwise wait out the 1 s cadence: sokol
        // swaps after this callback regardless, re-presenting the
        // unchanged previous frame — a no-damage present, no render work.
        double now = sh_now();
        int unfocused = !g_win_focused || g_win_iconified;
        int draw_now = !unfocused || fresh != NULL ||
                       sh_ai_load(&g_scroll_dirty) != 0 ||
                       g_pkt_refresh > 0 ||
                       (now - g_rt_last_draw) >= 1.0;
        if (draw_now) {
            double bt = sh_now();
            sh_new_frame_arm(fresh != NULL); // count only frames with new data —
            // the buffer-refresh and 1 s-cadence replays redraw the same packet
            sh_replay(g_pkt_last); // replay every tick: sokol swaps after us
            if (sh_b_on > 0) sh_b_rep_acc += sh_now() - bt;
            g_rt_last_draw = now;
            // A fresh packet bought this draw; the OTHER swapchain
            // buffer still shows the previous frame — draw it next
            // tick, or the no-damage presents alternate old/new (the
            // unfocused ghosting).
            if (fresh != NULL) {
                g_pkt_refresh = 1;
            } else if (g_pkt_refresh > 0) {
                g_pkt_refresh = 0;
            }
            sh_screenshot_try(g_pkt_last->fb_w, g_pkt_last->fb_h);
            sh_shot(g_pkt_last);
        } else {
#if defined(__ANDROID__)
            // Idle-swap skip (the MiTV full-rate flicker — the legacy
            // loop's egui_cr_android_skip_swap_set contract, now set C-side
            // by the R role): nothing was drawn this tick, so sokol's
            // eglSwapBuffers would present the stale back buffer. Skip it;
            // the compositor keeps the last latched buffer.
            egui_cr_android_skip_swap_set(1);
#endif
        }
    } else {
        // No packet yet (before the first Crystal frame): present the
        // backdrop color each tick — the young window must not sit on an
        // uninitialized (black) framebuffer while fonts load.
        sh_clear_pass();
    }
}

static void sh_rt_init_cb(void) {
    sh_on_render_thread = 1;
    if (g_borderless) egui_cr_set_decorations(0);
    if (g_transparent) egui_cr_set_transparent();
#if defined(_SAPP_LINUX)
    // EWMH resize sync on the detached path too (see the section above):
    // without the counter the WM never throttles itself to the engine's
    // present rate, and an interactive resize runs ahead of the frames —
    // the expanding-window black band. Legacy wires this in sh_init_cb.
    sh_x11_sync_request_init();
#endif
    egui_cr_gfx_init();     // sg_setup + sgl_setup — GL objects on R
    egui_cr_text_pipeline_init();
    sh_ensure_pipelines();
#if defined(SH_IOS)
    // Seed the safe-area / system-prefs probe cache before A wakes on
    // the INIT doorbell — its first produce frame already polls them
    // from the worker thread (see sh_ios_probe_refresh).
    sh_ios_probe_refresh();
#endif
    sh_wake_a(SH_WAKE_INIT);
}

// EGUI_PRESENT_LOG=<path> (measurement builds): one line per present
// tick — "t_tick took_fresh stamp". The stamp is the A-side marker
// riding the packet (egui_cr_pkt_stamp_set; the scroll offset under
// measurement), so the file IS the visible staircase as the screen
// shows it: freezes (a stamp repeated over ticks), double-steps and
// stale replays all visible. Line-flushed; instrumentation only.
static void sh_present_log_tick(sh_packet_t* before) {
    static FILE* f = NULL;
    static int tried = 0;
    if (!tried) {
        tried = 1;
        const char* path = getenv("EGUI_PRESENT_LOG");
        if (path && path[0]) f = fopen(path, "w");
    }
    if (!f) return;
    fprintf(f, "%.6f %d %.4f\n", sh_now(),
            (before != g_pkt_last) ? 1 : 0,
            g_pkt_last ? g_pkt_last->stamp : 0.0);
    fflush(f);
}

// Android refresh-rate sampler (see egui_cr_refresh_rate): the ring of
// the last SH_RR_N tick intervals, fed at every sh_rt_frame_cb entry.
// Every 8th sample R re-sorts a copy (insertion sort, 33 doubles) and
// publishes the median as integer Hz — the atomic A reads above.
// R-only state: no locks, no torn values cross threads (the Hz int
// is the only shared word).
#define SH_RR_N 33
static double sh_rr_iv[SH_RR_N];
static double sh_rr_last;
static int sh_rr_n, sh_rr_i, sh_rr_cnt;

// DIAG: g_dbg_tex/g_dbg_tick_log_at объявлены у sh_rt_frame (выше).
static void sh_rr_tick(void) {
    double now = sh_now();
    if (sh_rr_last > 0.0) {
        double iv = now - sh_rr_last;
        if (sh_dbg_r_on() && iv > 0.012 && iv < 0.05) { // skipped refresh, not a pause
#if defined(__ANDROID__)
            __android_log_print(3, "egui_cr", "R gap %.1fms", iv * 1000.0);
#else
            fprintf(stderr, "egui_cr: R gap %.1fms\n", iv * 1000.0);
#endif
        }
        if (iv > 0.0 && iv < 0.05) { // pause/resume gaps excluded
            sh_rr_iv[sh_rr_i] = iv;
            sh_rr_i = (sh_rr_i + 1) % SH_RR_N;
            if (sh_rr_n < SH_RR_N) sh_rr_n++;
            if ((++sh_rr_cnt & 7) == 0 && sh_rr_n >= 16) {
                double tmp[SH_RR_N];
                memcpy(tmp, sh_rr_iv, (size_t)sh_rr_n * sizeof(double));
                for (int a = 1; a < sh_rr_n; a++) { // insertion sort
                    double v = tmp[a];
                    int b = a - 1;
                    while (b >= 0 && tmp[b] > v) { tmp[b + 1] = tmp[b]; b--; }
                    tmp[b + 1] = v;
                }
                double med = tmp[sh_rr_n / 2];
                int hz = (int)(1.0 / med + 0.5);
                atomic_store(&sh_rr_hz, hz);
            }
        }
    }
    sh_rr_last = now;
}

static void sh_rt_frame_cb(void) {
    // refresh-rate sampling BEFORE everything (Android grid clock —
    // see egui_cr_refresh_rate): runs on every tick, bench or not.
#if defined(__ANDROID__)
    sh_rr_tick();
    g_dbg_tex = 0.0; // DIAG: tex-время этого тика (см. sh_rt_frame)
    double dbg_enter = sh_now();
#endif
#if defined(SH_IOS)
    // Before anything paints/replays: re-sync the live dims from the VIEW
    // (rotation — see the legacy twin in sh_frame_cb) and refresh the
    // safe-area / system-prefs cache A's per-frame polls read (they run
    // on the worker thread now; UIKit state is main-thread-only).
    sh_ios_sync_dims();
    sh_ios_probe_refresh();
#endif
#if defined(SH_VIDEO_DXZC)
    // DX interop probe on the first frame that WANTS it: the A side
    // raises g_dx_probe_req when a video open asks for the device, and
    // the next tick services it (the GL context is current here, and
    // on_init is long done — a probe in init_cb crashed the GC's first
    // stop-world collection; an unconditional probe killed non-video
    // apps on this driver). sh_dxi_ensure self-guards to once; the A
    // side's sh_dxi_wait_probe (bounded ~2 s) covers the one-vsync
    // latency.
    if (g_dx_probe_req) sh_dxi_ensure();
#endif
    // EGUI_BENCH_GRAPH runtime toggle (egui_cr_bench_set): apply the
    // pending request HERE — at the tick boundary, before the sampling
    // block below and before sh_replay's pass (a mid-pass flip would
    // orphan a GL timer query). sh_bench_on() also resolves the env var
    // first, so the request overrides EGUI_BENCH_GRAPH either way.
    sh_bench_on();
    if (sh_b_req >= 0 && sh_b_req != sh_b_on) {
        sh_b_on = sh_b_req;
        sh_b_n = 0;
        sh_b_head = 0;
        sh_b_last_entry = 0.0; // no slot this tick: gap would be stale
        sh_b_tex_acc = sh_b_rep_acc = sh_b_gpu_acc = 0.0;
        sh_b_verts_acc = 0;
        fprintf(stderr, "[bench] sokol-side overlay %s (runtime toggle)\n",
                sh_b_on ? "on" : "off");
    }
    // EGUI_BENCH_GRAPH / --logfps sampling: open this tick's slot (gap
    // vs the previous entry, last tick's accumulated tex/rep samples);
    // the in-callback time lands in the same slot after the work
    // below. Graph mode (sh_b_on) paints the overlay on top; --logfps
    // (sh_b_sample) collects silently for its report file.
    int slot = -1;
    double enter = 0.0;
    if (sh_bench_sampling()) {
        enter = sh_now();
        sh_gpu_poll(); // retire finished GPU queries into sh_b_gpu_acc
        if (sh_b_last_entry > 0.0) {
            slot = sh_b_head;
            sh_b_gap[slot] = enter - sh_b_last_entry;
            sh_b_tick[slot] = 0.0;
            sh_b_tex[slot] = sh_b_tex_acc;
            sh_b_rep[slot] = sh_b_rep_acc;
            sh_b_gpu[slot] = sh_b_gpu_acc;
            sh_b_verts[slot] = sh_b_verts_acc;
            sh_b_head = (slot + 1) % SH_BN;
            if (sh_b_n < SH_BN) sh_b_n++;
        }
        sh_b_last_entry = enter;
        sh_b_tex_acc = sh_b_rep_acc = sh_b_gpu_acc = 0.0;
        // sh_b_verts_acc is NOT reset here: the replay below accumulates
        // into it and the post-replay block (right after sh_rt_frame)
        // warns + resets — it must fire even with the overlay off, so a
        // vertex-cap overflow is never a silent one again.
    }
    egui_cr_wd_on_frame_begin();
    sh_scroll_fling_tick(); // advance live flings BEFORE the replay —
                            // this tick presents the moved content
    sh_packet_t* pl_before = g_pkt_last;
    sh_rt_frame();
    // sgl vertex-cap watch, two levels (the "elements disappear" bug):
    // the replay just counted every emitted vertex into sh_b_verts_acc.
    //   > g_sgl_vertex_cap      — sokol_gl dropped the tail of the
    //                             geometry: DROPPED warning (a real bug,
    //                             missing elements are this, not layout);
    //   > SH_SGL_VERTEX_CAP_STD — nothing dropped (the working cap is
    //                             4M verts), but the frame is a heavy
    //                             tessellation: heavy-frame note.
    // Both fire on the rising edge (once per episode, not per tick).
    if (sh_b_verts_acc > g_sgl_vertex_cap) {
        if (!sh_b_ovf_warned) {
            fprintf(stderr,
                    "[sgl] vertex cap exceeded: %d verts this tick, "
                    "geometry past %d was DROPPED (tessellation too "
                    "heavy — missing elements are this, not layout; "
                    "EGUI_SGL_VERTEX_CAP raises the cap)\n",
                    sh_b_verts_acc, g_sgl_vertex_cap);
            sh_b_ovf_warned = 1;
        }
        sh_b_heavy_warned = 0;
    } else if (sh_b_verts_acc > SH_SGL_VERTEX_CAP_STD) {
        if (!sh_b_heavy_warned) {
            fprintf(stderr,
                    "[sgl] heavy frame: %d verts this tick (past the "
                    "%d-vert default cap — nothing dropped, the "
                    "tessellation is just heavy)\n",
                    sh_b_verts_acc, SH_SGL_VERTEX_CAP_STD);
            sh_b_heavy_warned = 1;
        }
        sh_b_ovf_warned = 0;
    } else {
        sh_b_ovf_warned = 0;
        // Hysteresis: only a genuinely light tick (< half the std cap)
        // re-arms the heavy note — scrolling ticks alternate above and
        // below 256k, without it the note flaps once per tick.
        if (sh_b_verts_acc < SH_SGL_VERTEX_CAP_STD / 2)
            sh_b_heavy_warned = 0;
    }
    sh_b_verts_acc = 0;
    sh_present_log_tick(pl_before);
    egui_cr_wd_on_frame_end();
#if defined(_SAPP_LINUX)
    // EWMH resize sync, detached flavor: the replay is STRETCHED over
    // the live window (see sh_replay's resize bridge), so the frame
    // being swapped out is always complete and window-sized — release
    // the pending resize step on every present (classic GTK semantics:
    // the WM may apply the next step; content catches up stretched for
    // a frame or two). No packet yet → 0x0 skips the size check and
    // releases unconditionally (the young window's clear pass is
    // full-size anyway).
    sh_x11_sync_request_confirm(
        g_pkt_last ? sapp_width() : 0, g_pkt_last ? sapp_height() : 0);
#endif
    if (slot >= 0) sh_b_tick[slot] = sh_now() - enter;
#if defined(__ANDROID__)
    // DIAG PERFECT_SCROLL: тик R перерасходовал бюджет (8.33 на 120 Гц)
    // — вероятный источник рывка; tex = время sg_update_image.
    // Только при EGUI_R_DIAG (по умолчанию выключено).
    if (sh_dbg_r_on()) {
        double tick = sh_now() - dbg_enter;
        if (tick > 0.009 && sh_now() - g_dbg_tick_log_at > 0.1) {
            g_dbg_tick_log_at = sh_now();
            __android_log_print(3, "egui_cr",
                "R tick %.1fms tex %.1fms", tick * 1000.0, g_dbg_tex * 1000.0);
        }
    }
#endif
    // Present-ack: sokol swaps right after this callback returns, so
    // this byte lands ~one present later. It paces A's frame
    // production to the actual present rate (the display's vsync) —
    // the detached equivalent of the legacy loop being ticked by its
    // own swap. During a swap stall the acks stop, and A's fallback
    // timeout keeps logic running at a reduced rate instead.
    sh_wake_a(SH_WAKE_PRESENT);
}

// The detached render thread's exit: sokol_gfx/sokol_gl own the Vulkan
// objects (staging/cmd buffers, shared uniform/stream buffers, frame
// pools) — without sg_shutdown they leak into vkDestroyDevice, which
// the validation layer reports as undestroyed objects (VULKAN.md's
// known limitation, now fixed). Crystal finalizers may still call the
// texture entry points afterwards — g_sg_down guards them.
static void sh_rt_cleanup_cb(void) {
#if defined(SOKOL_VULKAN)
    // quit-time video cleanup: a pending SH_TEX_DESTROY post-op may
    // never run (no further packets) — release the imported planes here,
    // before sg_shutdown tears the pools down
    for (int i = 0; i < SH_VIDEO_MAX; i++) {
        if (g_video_tab[i].id) sh_video_entry_destroy(&g_video_tab[i]);
    }
#endif
    sgl_shutdown();
    sg_shutdown();
    g_sg_down = 1;
}

// ---- render thread entry / lifecycle -------------------------------------------

#if !defined(_SAPP_MACOS)
static char* g_rt_title;
static sh_thread g_render_thread;
static int g_rt_w, g_rt_h, g_rt_swap;

static void* sh_render_thread(void* unused) {
    (void)unused;
    sh_on_render_thread = 1;
    sapp_desc desc = {
        .init_cb = sh_rt_init_cb,
        .frame_cb = sh_rt_frame_cb,
        .event_cb = sh_rt_event_cb,
        .cleanup_cb = sh_rt_cleanup_cb,
        .width = g_rt_w,
        .height = g_rt_h,
        .window_title = g_rt_title,
        .high_dpi = true,
        .sample_count = (g_transparent || g_msaa <= 1) ? 1 : g_msaa,
        // Stencil for the rounded content clip (egui_cr_clip_mask) —
        // same request as the legacy desc in egui_cr_sapp_run. Without
        // it the detached swapchain (the DEFAULT on Linux/Win32) has no
        // stencil attachment and every mask is a no-op: content falls
        // back to the plain rect scissor. Transparent windows keep the
        // depth-only format (their scarce ARGB fbconfigs must not gain
        // a stencil constraint).
        .depth_format = sh_depth_resolve(g_transparent),
        .swap_interval = g_rt_swap,
        .enable_clipboard = true,
        .enable_dragndrop = true,
        .max_dropped_files = 8,
        .max_dropped_file_path_length = 8192,
        .logger.func = slog_func,
    };
    sapp_run(&desc); // on Win32 this owns the window's message thread
    sh_ai_store(&g_app_dead, 1);
    sh_wake_a(SH_WAKE_QUIT);
    return NULL;
}
#endif // !_SAPP_MACOS

// Spawn the render thread; returns A's doorbell end (-1 on failure).
// Crystal registers it with its scheduler (an evented read blocks the
// main fiber only, letting PTY/dialog fibers run).
intptr_t egui_cr_start(const char* title, int width, int height, int borderless,
                       int transparent, int msaa, int swap_interval) {
    intptr_t a_end = sh_doorbell_open();
    if (a_end < 0) return -1;
    g_borderless = borderless;
    g_transparent = transparent;
    g_msaa = sh_msaa_resolve(msaa);
#if defined(_SAPP_MACOS) || defined(_SAPP_IOS) || defined(_SAPP_ANDROID)
    // macOS/iOS/Android inversion: the OS UI framework (AppKit/UIKit) —
    // or, on Android, the already-running ANativeActivity loop — owns
    // the C event loop, so there is no render thread to spawn. macOS/iOS:
    // Crystal calls egui_cr_sapp_run itself on the main thread (the
    // detached branch installs the R callbacks — sapp_run descends into
    // AppKit / UIApplicationMain) and runs the A loop on its worker
    // thread. Android: the doorbell opens in sh_init_cb BEFORE the boot
    // thread starts, so egui_cr_start is never called there — this
    // branch only keeps the render-thread spawn below out of the build.
    (void)title; (void)width; (void)height; (void)swap_interval;
    sh_ai_store(&g_app_dead, 0);
    sh_ai_store(&g_detached, 1);
    return a_end;
#else
    g_rt_w = width;
    g_rt_h = height;
    g_rt_swap = getenv("EGUI_NOVSYNC") ? 0 : swap_interval;
    sh_env_divisor(); // EGUI_FPS_DIVISOR=N (floating_fps.md) — GLX/D3D11 pick it up at init
    g_rt_title = title ? strdup(title) : strdup("egui-cr");
#if defined(_SAPP_LINUX)
    // Same XWayland DRI3 workaround as the legacy path below.
    if (getenv("WAYLAND_DISPLAY") && getenv("DISPLAY") &&
        !getenv("LIBGL_DRI3_DISABLE")) {
        setenv("LIBGL_DRI3_DISABLE", "1", 1);
    }
#endif
    sh_ai_store(&g_app_dead, 0);
    sh_ai_store(&g_detached, 1);
    // g_pkt_cv must exist BEFORE the render thread can wait on it: the
    // publish path's lazy init would otherwise InitializeConditionVariable
    // while R is parked inside the in-flight produce wait (bb5c05b) — on
    // Win32 that orphans the waiter for good (no signal, no timeout ever
    // reaches it: the hello startup hang / black window).
    if (!g_pkt_cv_ready) { sh_cv_init(&g_pkt_cv); g_pkt_cv_ready = 1; }
    if (sh_thread_create(&g_render_thread, sh_render_thread) != 0) {
        sh_ai_store(&g_detached, 0);
        sh_doorbell_close_a(a_end);
        return -1;
    }
    return a_end;
#endif // _SAPP_MACOS
}

void egui_cr_join(void) {
    if (sh_ai_xchg(&g_detached, 0) != 0) {
#if !defined(_SAPP_MACOS) && !defined(_SAPP_IOS) && !defined(_SAPP_ANDROID)
        sh_thread_join(g_render_thread);
#endif
        sh_doorbell_close_a(-1); // close R's end; A's end is Crystal's IO
    }
}

#if defined(__ANDROID__)
// ---- Android detached boot (FULL_DETACHED.md phase 2) ----------------------
//
// The thread owning the OS C loop (sokol's _sapp_android_loop, spawned by
// ANativeActivity_onCreate) must never execute Crystal code: the runtime
// hijacks whatever thread runs __crystal_main as a DEFAULT-context
// worker, and a fiber blocking in a syscall there detaches the thread —
// the scheduler hands it to the pool and the whole C loop (ALooper,
// input queue, choreographer — all thread-local) migrates with it. That
// is the ANR class FULL_DETACHED.md documents. So sh_init_cb — the first
// code the loop thread runs — calls THIS instead of egui_cr_android_boot
// directly: a dedicated raw pthread boots Crystal there (the boot thread
// is the DEFAULT worker for the app's lifetime; its root fiber parks in
// Sokol.run's quit.receive), while the loop thread stays pure C (the R
// role: packet replay + ring/doorbell + sg).
//
// The desc cannot be swapped after the fact (sokol_main's static desc is
// already installed), so the mode is this flag: sh_frame_cb/sh_event_cb
// branch "legacy: call g_frame/g_event" vs "detached: replay / ring".
//
// No boot handshake: the doorbell is opened and g_detached flipped BEFORE
// the boot thread starts (pthread_create is the barrier), the R-side GL
// init needs nothing from Crystal, and the INIT doorbell byte waits
// durably in the pipe until A's worker reads it — the looper keeps
// servicing messages through the whole Crystal boot.
static int g_android_detached;   // mode flag, queried by Crystal (run)
static intptr_t g_android_a_fd;  // A's doorbell end (opened C-side)

int      egui_cr_android_detached(void) { return g_android_detached; }
intptr_t egui_cr_android_doorbell(void) { return g_android_a_fd; }

static void* sh_android_boot_thread(void* unused) {
    (void)unused;
    // egui_cr_android_boot (GC.init + init_runtime + __crystal_main) —
    // GC.init HERE makes the boot thread Boehm's main thread, the same
    // registration-by-construction the legacy boot had on the sokol
    // pthread. 16 MB stack set by the spawner (deep Crystal/JNI chains).
    egui_cr_android_boot();
    return NULL; // reached only at app quit — the process exits then
}

static int sh_android_detached_boot(void) {
    const char* rt = getenv("EGUI_RENDER_THREAD");
    if (rt && strcmp(rt, "0") == 0) return 0; // legacy single-thread loop
    intptr_t a = sh_doorbell_open();
    if (a < 0) return 0;
    g_android_a_fd = a;
    // Flip the mode BEFORE the boot thread can read it (Sokol.run queries
    // egui_cr_android_detached to pick its loop shape); reset on failure.
    g_android_detached = 1;
    sh_ai_store(&g_app_dead, 0);
    sh_ai_store(&g_detached, 1);
    pthread_t t;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    // 16 MB virtual (lazy pages) — the same size ANativeActivity's loop
    // thread gets: deep Crystal call chains entering Java via JNI
    // overflow bionic's ~1 MB default.
    pthread_attr_setstacksize(&attr, 16 * 1024 * 1024);
    int ok = pthread_create(&t, &attr, sh_android_boot_thread, NULL) == 0;
    pthread_attr_destroy(&attr);
    if (!ok) {
        __android_log_print(ANDROID_LOG_WARN, "egui_cr_io",
            "detached boot failed (pthread_create) — legacy loop");
        g_android_detached = 0;
        sh_ai_store(&g_detached, 0);
        sh_doorbell_close_a(a);
        g_android_a_fd = -1;
        return 0;
    }
    // R-side init (the sh_rt_init_cb contract): GL belongs to R — the A
    // worker's on_init_detached skips all of this. The EGL display,
    // context and surface are live already (MSG_CREATE /
    // SET_NATIVE_WINDOW ran before the first frame).
    sh_on_render_thread = 1;
    egui_cr_gfx_init();
    egui_cr_text_pipeline_init();
    sh_ensure_pipelines();
    sh_wake_a(SH_WAKE_INIT);
    __android_log_print(ANDROID_LOG_INFO, "egui_cr_io",
        "ANDROID_DETACHED_BOOT a_fd=%d (loop thread = pure C)",
        (int)a);
    return 1;
}
#endif // __ANDROID__

// A-side non-blocking doorbell drain (see sh_doorbell_drain): up to cap
// bytes into buf, returns the total drained. Exposed so the same Crystal
// loop works over the pipe (Linux) and socket (Win32) doorbell.
int egui_cr_doorbell_drain(intptr_t a_end, unsigned char* buf, int cap) {
    return sh_doorbell_drain(a_end, buf, cap);
}

// ---- A-side routed wrappers (sokol functions Crystal used to call raw) --------

// window-management forwarding bodies (declared with the routing block
// at the top of this file, called from the prologues above)
static void* sh_copy(const void* p, size_t n) {
    void* c = malloc(n);
    if (c && p) memcpy(c, p, n);
    return c;
}

void sh_post_window_size(int w, int h) {
    sh_cmd_post_async(SH_CMD_WINDOW_SIZE, w, h, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_center(void) {
    sh_cmd_post_async(SH_CMD_CENTER, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_position(int x, int y) {
    sh_cmd_post_async(SH_CMD_WINDOW_POS, x, y, 0, 0, 0.f, NULL, 0);
}
void sh_post_decorations(int decorated) {
    sh_cmd_post_async(SH_CMD_DECOR, decorated, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_opacity(float opacity) {
    sh_cmd_post_async(SH_CMD_OPACITY, 0, 0, 0, 0, opacity, NULL, 0);
}
void sh_post_window_minimize(void) {
    sh_cmd_post_async(SH_CMD_MINIMIZE, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_maximize(void) {
    sh_cmd_post_async(SH_CMD_MAXIMIZE, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_restore(void) {
    sh_cmd_post_async(SH_CMD_RESTORE, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_focus(void) {
    sh_cmd_post_async(SH_CMD_FOCUS, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_hide(void) {
    sh_cmd_post_async(SH_CMD_HIDE, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_show(void) {
    sh_cmd_post_async(SH_CMD_SHOW, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_screen_size(int* w, int* h) {
    sh_cmd_t cmd;
    memset(&cmd, 0, sizeof cmd);
    cmd.kind = SH_CMD_SCREEN_SIZE;
    if (sh_cmd_roundtrip(&cmd) != 0) { *w = 0; *h = 0; return; }
    *w = cmd.r_a; *h = cmd.r_b;
}
int sh_post_window_position_get(int* x, int* y) {
    if (sh_ai_load(&sh_pos_valid)) {
        *x = sh_ai_load(&sh_pos_x);
        *y = sh_ai_load(&sh_pos_y);
        return 1;
    }
    // no sample yet (before R's first refresh): one blocking fetch
    sh_cmd_t cmd;
    memset(&cmd, 0, sizeof cmd);
    cmd.kind = SH_CMD_WIN_POS_GET;
    if (sh_cmd_roundtrip(&cmd) != 0) { *x = 0; *y = 0; return 0; }
    *x = cmd.r_a; *y = cmd.r_b;
    return cmd.r_int;
}
int sh_post_window_size_get(int* w, int* h) {
    sh_cmd_t cmd;
    memset(&cmd, 0, sizeof cmd);
    cmd.kind = SH_CMD_WIN_SIZE_GET;
    if (sh_cmd_roundtrip(&cmd) != 0) { *w = 0; *h = 0; return 0; }
    *w = cmd.r_a; *h = cmd.r_b;
    return cmd.r_int;
}
void sh_post_drag_start(void) {
    sh_cmd_post_async(SH_CMD_DRAG, 0, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_resize_start(int dir) {
    sh_cmd_post_async(SH_CMD_RESIZE, dir, 0, 0, 0, 0.f, NULL, 0);
}
void sh_post_window_shape(const unsigned char* mask, int w, int h) {
    if (!mask || w <= 0 || h <= 0) return;
    sh_cmd_post_async(SH_CMD_SHAPE, w, h, 0, 0, 0.f,
                      sh_copy(mask, (size_t)w * h), (size_t)w * h);
}
void sh_post_cursor(const char* name) {
    if (!name) return;
    sh_cmd_post_async(SH_CMD_CURSOR, 0, 0, 0, 0, 0.f, sh_strdup_n(name), 0);
}
void sh_post_cursor_image(const unsigned char* rgba, int w, int h, int hx,
                          int hy) {
    if (!rgba || w <= 0 || h <= 0) return;
    sh_cmd_post_async(SH_CMD_CURSOR_IMG, w, h, hx, hy, 0.f,
                      sh_copy(rgba, (size_t)w * h * 4), (size_t)w * h * 4);
}
void sh_post_clear_color(void) {
    // g_clear was already stored by the caller — the R side only needs
    // the X window-background sync.
    float* rgba = (float*)malloc(4 * sizeof(float));
    if (!rgba) return;
    rgba[0] = g_clear[0]; rgba[1] = g_clear[1];
    rgba[2] = g_clear[2]; rgba[3] = g_clear[3];
    sh_cmd_post_async(SH_CMD_CLEAR_COLOR, 0, 0, 0, 0, 0.f, rgba,
                      4 * sizeof(float));
}

// iOS keeps its own (simpler, UIKit-marshaled) versions of these in the
// sysports section below — the mailbox roundtrips are desktop plumbing.
#if !defined(SH_IOS)
void egui_cr_set_window_title(const char* title) {
    if (sh_run_direct()) { sapp_set_window_title(title); return; }
    sh_cmd_post_async(SH_CMD_TITLE, 0, 0, 0, 0, 0.f, sh_strdup_n(title), 0);
}

void egui_cr_clipboard_set(const char* text) {
    if (sh_run_direct()) { sapp_set_clipboard_string(text); return; }
    sh_cmd_post_async(SH_CMD_CLIP_SET, 0, 0, 0, 0, 0.f, sh_strdup_n(text), 0);
}
#endif // !SH_IOS

#if defined(_SAPP_LINUX)
// Clipboard READ on the caller's (A's) thread through a private X
// connection — the same XConvertSelection dance sokol runs on its own
// connection. The sync roundtrip below could stall behind a ~1 s
// glXSwapBuffers wait (mutter stops sending frame events to occluded
// or freshly-mapped windows; loop_redesign.md §1): a paste must not
// depend on R's tick health. The connection + request window are
// thread-local and created once.
static SH_THREAD_LOCAL Display* sh_clip_d = NULL;
static SH_THREAD_LOCAL Window sh_clip_w = None;

static void sh_clip_conn_init(void) {
    if (sh_clip_d) return;
    sh_clip_d = XOpenDisplay(NULL);
    if (!sh_clip_d) return;
    sh_clip_w = XCreateSimpleWindow(sh_clip_d,
                                    DefaultRootWindow(sh_clip_d),
                                    0, 0, 1, 1, 0, 0, 0);
}

// malloc'd copy (free with egui_cr_mem_free); NULL when empty/failed.
static char* sh_clipboard_get_x11(void) {
    sh_clip_conn_init();
    if (!sh_clip_d || sh_clip_w == None) return NULL;
    Display* d = sh_clip_d;
    Atom utf8 = XInternAtom(d, "UTF8_STRING", False);
    Atom clip = XInternAtom(d, "CLIPBOARD", False);
    Atom prop = XInternAtom(d, "EGUI_CR_SELECTION", False);
    XConvertSelection(d, clip, utf8, prop, sh_clip_w, CurrentTime);
    XFlush(d);
    XEvent ev;
    const double deadline = sh_now() + 0.5; // generous vs sokol's 0.1
    for (;;) {
        if (XCheckTypedWindowEvent(d, sh_clip_w, SelectionNotify, &ev)) break;
        const double left = deadline - sh_now();
        if (left <= 0.0) return NULL;
        struct pollfd fd = { ConnectionNumber(d), POLLIN, 0 };
        poll(&fd, 1, (int)(left * 1000.0));
    }
    if (ev.xselection.property == None) return NULL;
    Atom actual;
    int fmt;
    unsigned long items, after;
    unsigned char* data = NULL;
    char* out = NULL;
    if (XGetWindowProperty(d, ev.xselection.requestor,
                           ev.xselection.property, 0, LONG_MAX, True, utf8,
                           &actual, &fmt, &items, &after,
                           &data) == Success && data) {
        out = sh_strdup_n((const char*)data);
        XFree(data);
    }
    return out;
}
#endif // _SAPP_LINUX

// malloc'd strdup (free with egui_cr_mem_free); NULL when empty/failed.
// iOS keeps the sokol pass-through (the sysports section below provides
// the UIPasteboard-backed egui_cr_ios_clipboard_* pair the driver binds)
// — desktop-only mailbox plumbing stays out.
#if !defined(SH_IOS)
char* egui_cr_clipboard_get(void) {
#if defined(_SAPP_LINUX)
    // Detached A thread: read through the private connection above.
    // (R keeps the mailbox path; the legacy path runs the sokol call
    // directly on the one and only thread.)
    if (sh_detached() && !sh_on_render_thread) {
        char* s = sh_clipboard_get_x11();
        if (getenv("EGUI_CLIP_DEBUG"))
            fprintf(stderr, "[clip] get x11: '%s'\n", s ? s : "(null)");
        return s;
    }
#endif
    if (sh_run_direct()) {
        const char* s = sapp_get_clipboard_string();
        if (getenv("EGUI_CLIP_DEBUG"))
            fprintf(stderr, "[clip] get direct: '%s'\n", s ? s : "(null)");
        return sh_strdup_n(s && s[0] ? s : NULL);
    }
    sh_cmd_t cmd;
    memset(&cmd, 0, sizeof cmd);
    cmd.kind = SH_CMD_CLIP_GET;
    int rc = sh_cmd_roundtrip(&cmd);
    char* s = cmd.r_str;
    cmd.r_str = NULL;
    if (getenv("EGUI_CLIP_DEBUG"))
        fprintf(stderr, "[clip] get roundtrip rc=%d: '%s'\n", rc,
                s ? s : "(null)");
    if (rc != 0) return NULL;
    return s;
}
#endif // !SH_IOS

#if !defined(SH_IOS)
void egui_cr_toggle_fullscreen(void) {
    if (sh_run_direct()) { sapp_toggle_fullscreen(); return; }
    sh_cmd_post_async(SH_CMD_TOGGLE_FS, 0, 0, 0, 0, 0.f, NULL, 0);
}

int egui_cr_fullscreen_q(void) {
    if (sh_run_direct()) return sapp_is_fullscreen();
    // R publishes the live mode into these atoms every tick (sh_rt_frame)
    // — the sync roundtrip below is dead weight: its reply goes to
    // sh_cmds_run's batch, and even with the heap-cmd queue working it
    // parks A until R's NEXT drain (~a vsync tick). One tick of
    // staleness is the same freshness the roundtrip had. The mode only
    // changes through a toggle command, which R applies on its own
    // thread before the next store.
    if (sh_ai_load(&sh_fs_valid)) return (int)sh_ai_load(&sh_fs_state);
    return 0; // pre-first-tick default: windowed
}

// R-local fullscreen read: sapp state is valid on the render thread.
// sync_fullscreen polls this EVERY frame from inside the frame callback,
// where a roundtrip self-deadlocks — the command queue drains at the
// START of the NEXT frame (sh_rt_frame), so the reply would only arrive
// after the full 2 s deadline, stalling every frame by that much (the
// video player ran at ~0.5 fps with 4-5 s frames because of this).
int egui_cr_fullscreen_q_rt(void) {
    return sapp_is_fullscreen();
}

void egui_cr_request_quit(void) {
    if (sh_run_direct()) { sapp_quit(); return; }
    sh_cmd_post_async(SH_CMD_QUIT, 0, 0, 0, 0, 0.f, NULL, 0);
}

// Close-to-tray policy flag (SystemPorts::Tray.hide_on_close, synced by
// the driver each frame): 1 = the window-close request hides the window
// instead of quitting. Rides the mailbox on the detached loop so the
// flag is written on the sokol loop thread — the only thread that reads
// it (the event callbacks' quit interception, see g_hide_on_close).
void egui_cr_set_hide_on_close(int flag) {
    if (sh_run_direct()) { g_hide_on_close = flag; return; }
    sh_cmd_post_async(SH_CMD_HIDE_ON_CLOSE, flag, 0, 0, 0, 0.f, NULL, 0);
}

// Refuse-quit policy flag (SystemPorts::BackgroundTasks.running?,
// synced by the driver each frame): 1 = the window-close request is
// cancelled — background jobs keep the process alive. Same mailbox
// contract as egui_cr_set_hide_on_close.
void egui_cr_set_block_quit(int flag) {
    if (sh_run_direct()) { g_block_quit = flag; return; }
    sh_cmd_post_async(SH_CMD_BLOCK_QUIT, flag, 0, 0, 0, 0.f, NULL, 0);
}
#endif // !SH_IOS

#endif // _SAPP_LINUX || _SAPP_WIN32 || _SAPP_MACOS || _SAPP_IOS

#if !defined(_SAPP_LINUX) && !defined(_SAPP_WIN32) && !defined(_SAPP_MACOS) && \
    !defined(_SAPP_ANDROID)
// Legacy-path entry points that the detached section above defines for
// Linux/Win32/macOS: on iOS everything runs on the one thread, so they
// are plain sapp pass-throughs. (Android is excluded too: the detached
// section provides the mailbox-routed versions since FULL_DETACHED
// phase 2 — the plain pass-throughs there would be a duplicate
// definition.)
#if defined(SH_IOS)
#include <stdlib.h>
#include <dispatch/dispatch.h> // main-queue hops (detached A worker calls)
#endif
void egui_cr_set_window_title(const char* title) { sapp_set_window_title(title); }
void egui_cr_clipboard_set(const char* text) { sapp_set_clipboard_string(text); }
char* egui_cr_clipboard_get(void) {
    const char* s = sapp_get_clipboard_string();
    return (s && s[0]) ? strdup(s) : NULL;
}
void egui_cr_toggle_fullscreen(void) { sapp_toggle_fullscreen(); }
int egui_cr_fullscreen_q(void) { return sapp_is_fullscreen(); }
// The R-local variant the detached section defines for Linux/Win32 —
// iOS/Android run everything on the ONE thread, so the same read is
// both cheap and authoritative (sync_fullscreen polls it every frame).
int egui_cr_fullscreen_q_rt(void) { return sapp_is_fullscreen(); }

// On-screen keyboard (iOS/Android; no-op elsewhere): the backend calls
// this when a text widget gains/loses focus (Focus#wants_text_input?).
// sokol_app drives a hidden UITextField — becoming first responder
// raises the system keyboard, and its delegate maps input to CHAR /
// KEY_DOWN(Enter, Space, Backspace) events.
void egui_cr_show_keyboard(int shown) {
#if defined(SH_IOS)
    // Detached loop: the caller (focus tracking) runs on the A worker —
    // the hidden textfield's first-responder dance is main-thread-only.
    fprintf(stderr, "[kb] egui_cr_show_keyboard(%d) main=%d\n", shown,
            (int)[NSThread isMainThread]);
    if ([NSThread isMainThread]) { sapp_show_keyboard(shown != 0); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        sapp_show_keyboard(shown != 0);
    });
#else
    sapp_show_keyboard(shown != 0);
#endif
}

#if defined(SH_IOS)
#include <dispatch/dispatch.h> // main-queue hops (detached A worker calls)
// ---------------------------------------------------------------------------
// Soft-keyboard profile (Egui::TextInputKind / TextInputAction, mirror
// of the Android IME bridge): applied to sokol's hidden textfield at
// creation (vendor patch in _sapp_ios_show_keyboard) and whenever the
// focused widget's profile changes, so the keyboard layout (default /
// number pad / secure) and the return key (Done/Go/Search/Send/Next)
// match the widget before the first show.
static int sh_kb_kind = 0;   // Egui::TextInputKind (0 = Plain)
static int sh_kb_action = 1; // Egui::TextInputAction (1 = Done)

void sh_ios_kb_apply(UITextField* tf) {
    if (nil == tf) return;
    switch (sh_kb_kind) {
        case 1: // Password: default layout, masked entry
            tf.keyboardType = UIKeyboardTypeDefault;
            tf.secureTextEntry = YES;
            break;
        case 3: // Number: digits+punctuation keeps a return key (the
                // pure pads have none, leaving no way to defocus)
            tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
            tf.secureTextEntry = NO;
            break;
        default: // Plain / Multiline
            tf.keyboardType = UIKeyboardTypeDefault;
            tf.secureTextEntry = NO;
            break;
    }
    switch (sh_kb_action) {
        case 1: tf.returnKeyType = UIReturnKeyDone; break;
        case 2: tf.returnKeyType = UIReturnKeyGo; break;
        case 3: tf.returnKeyType = UIReturnKeySearch; break;
        case 4: tf.returnKeyType = UIReturnKeySend; break;
        case 5: tf.returnKeyType = UIReturnKeyNext; break;
        default: tf.returnKeyType = UIReturnKeyDefault; break;
    }
}

// Called by the backend BEFORE showing the keyboard for a newly focused
// widget (and on every profile change); before the textfield exists the
// values are stored and applied at its creation.
void egui_cr_ios_kb_profile(int kind, int action) {
    sh_kb_kind = kind;
    sh_kb_action = action;
    // Detached loop: the caller is the A worker — UIKit state (the
    // hidden textfield) is main-thread-only, apply on the main queue.
    if ([NSThread isMainThread]) { sh_ios_kb_apply(_sapp.ios.textfield); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        sh_ios_kb_apply(_sapp.ios.textfield);
    });
}

// ---------------------------------------------------------------------------
// Local notification via UNUserNotificationCenter (the iOS counterpart
// of the desktop notification tools). The first call also requests
// authorization — iOS shows the permission alert once — and fires the
// notification only once granted (firing in the same runloop turn as
// the request would silently drop it). While the app is FOREGROUND iOS
// suppresses banners unless a UNUserNotificationCenterDelegate opts in
// from willPresent — sh_notif_delegate does exactly that, so the demo
// shows notifications the way Android's heads-up does.
// Fire-and-forget: returns 1 when scheduled.
#import <UserNotifications/UserNotifications.h>

@interface sh_notif_delegate : NSObject <UNUserNotificationCenterDelegate>
@end

static sh_notif_delegate* sh_notif_dlg = nil;

@implementation sh_notif_delegate
- (void)userNotificationCenter:(UNUserNotificationCenter*)center
       willPresentNotification:(UNNotification*)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))handler {
    (void)center; (void)notification;
    // iOS 14+: .banner (the old name is .alert)
    handler(UNNotificationPresentationOptionBanner |
            UNNotificationPresentationOptionSound);
}
@end

static void sh_fire_note(UNUserNotificationCenter* center,
                         const char* title, const char* body) {
    UNMutableNotificationContent* content = [[UNMutableNotificationContent alloc] init];
    content.title = [NSString stringWithUTF8String:(title && title[0]) ? title : "egui.cr"];
    content.body = [NSString stringWithUTF8String:(body && body[0]) ? body : ""];
    static int seq = 0;
    UNNotificationRequest* req = [UNNotificationRequest
        requestWithIdentifier:[NSString stringWithFormat:@"egui-cr-%d", ++seq]
                       content:content
                       trigger:nil];
    [center addNotificationRequest:req withCompletionHandler:nil];
}

int egui_cr_notify(const char* title, const char* body) {
    UNUserNotificationCenter* center = [UNUserNotificationCenter currentNotificationCenter];
    if (nil == sh_notif_dlg) {
        sh_notif_dlg = [[sh_notif_delegate alloc] init];
        [center setDelegate:sh_notif_dlg];
    }
    static BOOL auth_requested = NO;
    if (!auth_requested) {
        auth_requested = YES;
        [center requestAuthorizationWithOptions:
            (UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
            completionHandler:^(BOOL granted, NSError* _Null_unspecified err) {
                (void)err;
                // The completion runs on a background queue; firing from
                // there is fine (addNotificationRequest is thread-safe).
                if (granted) sh_fire_note(center, title, body);
            }];
        return 1; // scheduled on grant
    }
    sh_fire_note(center, title, body);
    return 1;
}

// Haptics (SystemPorts::Haptics): style 0 light / 1 medium / 2 heavy /
// 3 selection → UIFeedbackGenerator presets.
void egui_cr_ios_haptic(int style) {
    if (style == 3) {
        UISelectionFeedbackGenerator* g =
            [[UISelectionFeedbackGenerator alloc] init];
        [g prepare];
        [g selectionChanged];
        return;
    }
    UIImpactFeedbackStyle st = UIImpactFeedbackStyleLight;
    if (style == 1) st = UIImpactFeedbackStyleMedium;
    if (style == 2) st = UIImpactFeedbackStyleHeavy;
    UIImpactFeedbackGenerator* g = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:st];
    [g prepare];
    [g impactOccurred];
}

// Share (SystemPorts::Share): UIActivityViewController over sokol's
// view controller. Runs on the next run-loop tick — presenting during
// a frame would race UIKit's layout pass.
int egui_cr_ios_share(const char* subject, const char* text) {
    if (nil == _sapp.ios.view_ctrl) return 0;
    NSMutableString* mtext = [NSMutableString string];
    if (subject && subject[0]) {
        [mtext appendString:[NSString stringWithUTF8String:subject]];
        [mtext appendString:@"\n\n"];
    }
    [mtext appendString:[NSString stringWithUTF8String:text ? text : ""]];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIActivityViewController* av = [[UIActivityViewController alloc]
            initWithActivityItems:@[mtext] applicationActivities:nil];
        [_sapp.ios.view_ctrl presentViewController:av animated:YES
                                       completion:nil];
    });
    return 1;
}

// WakeLock (SystemPorts::WakeLock): kill the auto-lock while on.
void egui_cr_ios_idle_timer(int on) {
    // UIApplication state is main-thread-only; the detached loop calls
    // this from the A worker.
    void (^set)(void) = ^{
        [UIApplication sharedApplication].idleTimerDisabled = on ? YES : NO;
    };
    if ([NSThread isMainThread]) { set(); return; }
    dispatch_async(dispatch_get_main_queue(), set);
}

// Badge (SystemPorts::Badge): the home-screen icon's number.
void egui_cr_ios_badge_set(int count) {
    void (^set)(void) = ^{
        [UIApplication sharedApplication].applicationIconBadgeNumber = count;
    };
    if ([NSThread isMainThread]) { set(); return; }
    dispatch_async(dispatch_get_main_queue(), set);
}
#endif // SH_IOS

void egui_cr_request_quit(void) {
#if defined(SH_IOS)
    /* sokol_app's UIKit backend never checks quit_requested (the frame
       loop is CADisplayLink-driven and has no quit path), so sapp_quit()
       is a no-op there. Apple forbids programmatic exit in App Store
       builds, but for the dev/simulator port an immediate exit(0) is
       the expected "Quit" behavior. */
    exit(0);
#else
    sapp_quit();
#endif
}

// No tray surface on the mobile backends — the close-to-tray policy
// flag is a no-op there (the QUIT_REQUESTED event never fires either).
void egui_cr_set_hide_on_close(int flag) { (void)flag; }
void egui_cr_set_block_quit(int flag) { (void)flag; }

#if defined(SH_IOS)
// ---------------------------------------------------------------------------
// UIDocumentPickerViewController — the system Files browser behind the
// OpenFileDialog port. Presented modally over sokol's view controller;
// asCopy:YES makes the system copy the pick into the app sandbox, so the
// returned path stays readable with no security-scope bookkeeping. No
// Info.plist permission entries needed — the pick itself is the grant.
// Delegate callbacks land between frames on UIKit's run loop, while the
// Crystal picker fiber sleep-polls egui_cr_docpick_done (the produce
// loop keeps rendering meanwhile); under the detached loop the present
// call hops to the main queue (see egui_cr_docpick_start).
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface sh_docpick_delegate : NSObject <UIDocumentPickerDelegate>
@end

static sh_docpick_delegate* sh_docpick_dlg = nil;
static char* sh_docpick_path = NULL; // strdup'd pick; NULL on cancel
static int sh_docpick_state = 0;     // 0 idle, 1 picking, 2 done

@implementation sh_docpick_delegate
- (void)documentPicker:(UIDocumentPickerViewController*)picker
didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    (void)picker;
    sh_docpick_path = NULL;
    // Every pick on its own line: single-pick callers get one path,
    // multi-select (mode 3) callers get the newline-joined wire format.
    if (urls.count > 0) {
        size_t cap = 0;
        for (NSURL* u in urls) cap += strlen(u.fileSystemRepresentation) + 1;
        char* joined = (char*)malloc(cap + 1);
        if (joined) {
            joined[0] = 0;
            char* p = joined;
            for (NSURL* u in urls) {
                const char* rep = u.fileSystemRepresentation;
                size_t len = strlen(rep);
                if (p != joined) *p++ = '\n';
                memcpy(p, rep, len);
                p += len;
            }
            *p = 0;
            if (joined[0]) sh_docpick_path = joined;
            else free(joined);
        }
    }
    sh_docpick_state = 2;
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController*)picker {
    (void)picker;
    sh_docpick_path = NULL;
    sh_docpick_state = 2;
}
@end

// Present the Files picker. mode: 0 = open (asCopy — the pick lands in
// the sandbox, no security scope needed), 1 = save (the export picker:
// an empty temp file named default_name is MOVED to the chosen
// destination — the returned path is where the app should treat as
// saved; later writes to it may need security scope), 2 = pick folder
// (a folder URL, access needs a security-scoped bookmark), 3 = open
// with multiple selection (allowsMultipleSelection — the picks come
// back newline-joined). comma_exts is a comma-separated extension list
// ("png,jpg") or NULL/"" for any file (open modes only). 0 = presented,
// -1 = busy or no view controller yet (too early in app lifecycle).
int egui_cr_docpick_start(int mode, const char* comma_exts,
                          const char* default_name) {
    if (sh_docpick_state == 1) return -1;
    if (nil == _sapp.ios.view_ctrl) return -1;
    if (nil == sh_docpick_dlg) sh_docpick_dlg = [[sh_docpick_delegate alloc] init];
    free(sh_docpick_path);
    sh_docpick_path = NULL;
    sh_docpick_state = 1;
    UIDocumentPickerViewController* picker = nil;
    if (mode == 1) { // save: export an empty temp file under default_name
        NSString* name = [NSString stringWithUTF8String:
            (default_name && default_name[0]) ? default_name : "untitled.txt"];
        NSString* tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        [[NSFileManager defaultManager] createFileAtPath:tmp
            contents:[NSData data] attributes:nil];
        picker = [[UIDocumentPickerViewController alloc]
            initForExportingURLs:@[[NSURL fileURLWithPath:tmp]] asCopy:NO];
    } else if (mode == 2) { // pick folder
        // NOT [UTType folder]: that class property crashes in the
        // simulator runtime when its declaration isn't visible to this
        // translation unit (header-only category in UTCoreTypes.h);
        // the explicit identifier lookup is equivalent and robust.
        UTType* ft = [UTType typeWithIdentifier:@"public.folder"];
        if (nil == ft) { sh_docpick_state = 0; return -1; }
        picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[ft] asCopy:NO];
    } else { // open
        NSMutableArray<UTType*>* types = [NSMutableArray array];
        if (comma_exts && comma_exts[0]) {
            char* dup = strdup(comma_exts);
            for (char* tok = strtok(dup, ","); tok; tok = strtok(NULL, ",")) {
                UTType* t = [UTType typeWithFilenameExtension:
                                    [NSString stringWithUTF8String:tok]];
                if (t) [types addObject:t];
            }
            free(dup);
        }
        if (types.count == 0) {
            [types addObject:[UTType typeWithIdentifier:@"public.data"]];
        }
        picker = [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:types asCopy:YES];
        if (mode == 3) picker.allowsMultipleSelection = YES;
    }
    picker.delegate = sh_docpick_dlg;
    // Presenting is main-thread-only; the detached loop calls this from
    // the A worker (the dialog port's picker fiber).
    UIViewController* ctrl = _sapp.ios.view_ctrl;
    void (^present)(void) = ^{ [ctrl presentViewController:picker
                                                 animated:YES completion:nil]; };
    if ([NSThread isMainThread]) present();
    else dispatch_async(dispatch_get_main_queue(), present);
    return 0;
}

int egui_cr_docpick_done(void) { return sh_docpick_state == 2; }

// The picked path (caller owns; free with egui_cr_docpick_free) or NULL
// on cancel. Only meaningful once egui_cr_docpick_done != 0; resets the
// picker state.
char* egui_cr_docpick_take(void) {
    if (sh_docpick_state != 2) return NULL;
    char* r = sh_docpick_path;
    sh_docpick_path = NULL;
    sh_docpick_state = 0;
    return r;
}

void egui_cr_docpick_free(char* s) { free(s); }

// ---------------------------------------------------------------------------
// iOS system ports (the UIKit counterpart of the Android sysport section
// above): clipboard (sokol_app has none on iOS), MessageBox via
// UIAlertController, OpenUrl via UIApplication. UIKit delegate callbacks
// land between frames on the main run loop, so results travel through
// plain statics polled by the produce loop (SystemPorts::Ios.pump), no
// mutex ring needed; entry points that touch UIKit state hop to the main
// queue when called off-main (the detached A worker).
int egui_cr_ios_clipboard_set(const char* utf8) {
    [UIPasteboard generalPasteboard].string =
        [NSString stringWithUTF8String:utf8 ? utf8 : ""];
    return 1;
}

char* egui_cr_ios_clipboard_get(void) {
    NSString* s = [UIPasteboard generalPasteboard].string;
    if (nil == s || s.length == 0) return NULL;
    const char* utf8 = s.UTF8String;
    return utf8 ? strdup(utf8) : NULL;
}

int egui_cr_ios_open_url(const char* url) {
    NSURL* u = [NSURL URLWithString:[NSString stringWithUTF8String:url ? url : ""]];
    if (nil == u) return 0;
    // No canOpenURL: it needs LSApplicationQueriesSchemes entries; the
    // system itself reports "cannot open" when no handler exists.
    // openURL: is main-thread-only — hop when called from the A worker.
    if ([NSThread isMainThread]) {
        [[UIApplication sharedApplication] openURL:u options:@{}
                                 completionHandler:nil];
        return 1;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[UIApplication sharedApplication] openURL:u options:@{}
                                 completionHandler:nil];
    });
    return 1;
}

// --- Idle display-link pause --------------------------------------------
// Stops the frame train entirely while idle. GLES3: GLKViewController.
// paused halts the drawRect ticks. Metal: the CADisplayLink itself is
// paused (sokol runs it on the main run loop, target _sapp.ios.view).
// Without the pause every idle tick still presents — in the SIMULATOR
// that path was software, so a static screen pinned a whole core.
// Pausing only stops the drawing: the layer keeps the last presented
// frame on screen, touches keep arriving (UIKit delivers them
// independent of the display link — the Crystal event callback
// unpauses), and egui_cr_ios_wake is the any-thread doorbell for
// completions landing outside the frame loop (msgbox answers,
// orientation reports, repaint requests).
#include <dispatch/dispatch.h> // dispatch_async wake (main queue)

// Direct unpause — MAIN THREAD ONLY (the display link / view controller
// are main-thread state). sh_rt_event_cb calls it synchronously; the
// public egui_cr_ios_wake hops from any thread.
static void sh_ios_unpause(void) {
#if defined(SOKOL_METAL)
    if (nil != _sapp.mtl.display_link) _sapp.mtl.display_link.paused = NO;
#else
    if (nil != _sapp.ios.view_ctrl) _sapp.ios.view_ctrl.paused = NO;
#endif
}

static void sh_ios_pause_impl(int v) {
#if defined(SOKOL_METAL)
    if (nil == _sapp.mtl.display_link) return;
    _sapp.mtl.display_link.paused = (v != 0);
#else
    if (nil == _sapp.ios.view_ctrl) return;
    _sapp.ios.view_ctrl.paused = (v != 0);
#endif
}

// Detached loop: called from the A worker (produce-side idle gating) —
// hop to the main queue; on the legacy loop the caller is main already.
void egui_cr_ios_pause(int v) {
    if ([NSThread isMainThread]) { sh_ios_pause_impl(v); return; }
    dispatch_async(dispatch_get_main_queue(), ^{ sh_ios_pause_impl(v); });
}

// Any-thread wake: un-pause the display link AND ring A's doorbell —
// under the detached loop a paused R also stops the present-acks, so
// the produce side must be woken explicitly (it re-checks its pending
// flags and produces when the completion demands a frame).
void egui_cr_ios_wake(void) {
    if (sh_detached()) sh_wake_a(SH_WAKE_EVENTS);
    if ([NSThread isMainThread]) { sh_ios_unpause(); return; }
    dispatch_async(dispatch_get_main_queue(), ^{ sh_ios_unpause(); });
}

static int sh_msgbox_answer = 0; // 0 none yet, 1 OK, 2 Cancel

// Present an alert over sokol's view controller. With confirm the box
// carries OK + Cancel and the pressed button lands in sh_msgbox_answer
// (drained via egui_cr_ios_msgbox_take between frames); without it a
// single OK button, fire-and-forget.
void egui_cr_ios_msgbox(const char* title, const char* msg, int confirm) {
    if (nil == _sapp.ios.view_ctrl) return;
    sh_msgbox_answer = 0;
    UIAlertController* alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithUTF8String:title ? title : ""]
                         message:[NSString stringWithUTF8String:msg ? msg : ""]
                  preferredStyle:UIAlertControllerStyleAlert];
    void (^ok)(UIAlertAction*) = ^(UIAlertAction* _unused) {
        (void)_unused; sh_msgbox_answer = 1;
        egui_cr_ios_wake(); // deliver on the next frame, not the next touch
    };
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:ok]];
    if (confirm) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction* _unused) {
                                                    (void)_unused; sh_msgbox_answer = 2;
                                                    egui_cr_ios_wake();
                                                }]];
    }
    // Presenting is main-thread-only; the detached loop calls this from
    // the A worker (SystemPorts::Ios.pump runs in the produce loop).
    UIViewController* ctrl = _sapp.ios.view_ctrl;
    void (^present)(void) = ^{ [ctrl presentViewController:alert
                                                 animated:YES completion:nil]; };
    if ([NSThread isMainThread]) { present(); return; }
    dispatch_async(dispatch_get_main_queue(), present);
}

int egui_cr_ios_msgbox_take(void) {
    int a = sh_msgbox_answer;
    if (a) sh_msgbox_answer = 0;
    return a;
}

// --- Screen orientation ------------------------------------------------
// UIDeviceOrientationDidChangeNotification fires on the main run loop —
// the same thread sokol's frame callback runs on. The observer only
// records the new value in a static; egui_cr_ios_orientation_take
// drains it between frames (same mailbox contract as sh_msgbox_answer)
// and the Crystal side turns it into SystemPorts::Events::RotationChanged.
static volatile int sh_orientation_new = 0; // 0 none, 1 portrait, 2 landscape

#include <dispatch/dispatch.h> // dispatch_async below (deferred request)

// Legacy geometry-request signature (NSError** out-param) — declared so
// the fallback send below compiles. The runtime pick below matters:
// the iOS 26.5 simulator's UIKitCore implements ONLY the errorHandler:
// (block) variant, and calling the legacy error: selector there throws
// NSInvalidArgumentException ('unrecognized selector' — the crash from
// the 2026-11-28 report); the check picks whichever variant answers.
@interface UIWindowScene (ShLegacyGeometryRequest)
- (void)requestGeometryUpdateWithPreferences:(UIWindowSceneGeometryPreferences*)preferences
                                       error:(NSError**)error;
@end

void egui_cr_ios_orientation_watch(void) {
    // Registration is called once from the produce loop — under the
    // detached loop that is the A worker; hop to main (the observer
    // block runs on the posting thread = main either way).
    dispatch_async(dispatch_get_main_queue(), ^{
    UIDevice* device = [UIDevice currentDevice];
    [device beginGeneratingDeviceOrientationNotifications];
    id token = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIDeviceOrientationDidChangeNotification
                    object:nil queue:nil
        usingBlock:^(NSNotification* _unused) {
            (void)_unused;
            // The full device face (portrait / upside-down / landscape
            // left/right) drives the geometry request below; the value
            // recorded for Crystal stays 2-axis — UIKit rotates the
            // surface, the layout only ever sees the new sizes.
            const UIDeviceOrientation o = device.orientation;
            switch (o) {
                case UIDeviceOrientationPortrait:
                case UIDeviceOrientationPortraitUpsideDown:
                    sh_orientation_new = 1;
                    break;
                case UIDeviceOrientationLandscapeLeft:
                case UIDeviceOrientationLandscapeRight:
                    sh_orientation_new = 2;
                    break;
                default:
                    return; // FaceUp/Down/Unknown — keep the last value
            }
            NSLog(@"[egui] rot: device face %ld", (long)o);
            // Wake the (possibly paused) frame loop: the recorded
            // orientation only reaches Crystal through Ios.pump, which
            // runs in a frame.
            egui_cr_ios_wake();
            // Ask the scene to follow the device. DEFERRED out of the
            // callout: UIKit delivers this notification from INSIDE its
            // animated scene-settings diff (-[UIDevice setOrientation:
            // animated:] posts synchronously — a re-entrant request
            // from there crashes). Skipping when the scene already
            // shows the wanted face kills the echo (the applied
            // rotation reposts the notification) and lets the automatic
            // device-follow do the work unaided. The view/drawable
            // resize the flip triggers is picked up by
            // sh_ios_sync_dims on the next frame.
            UIWindowScene* scene = _sapp.ios.window.windowScene;
            if (scene) {
                // UIDeviceOrientation and UIInterfaceOrientation enum
                // values are deliberately aligned (LandscapeLeft == 3
                // == LandscapeRight), so the cast yields the UPRIGHT
                // interface for the device face.
                const UIInterfaceOrientation want = (UIInterfaceOrientation)o;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (scene.interfaceOrientation == want) return;
                    UIWindowSceneGeometryPreferencesIOS* prefs =
                        [[UIWindowSceneGeometryPreferencesIOS alloc]
                            initWithInterfaceOrientations:
                                (UIInterfaceOrientationMask)(1 << (int)o)];
                    if ([scene respondsToSelector:
                             @selector(requestGeometryUpdateWithPreferences:
                                       errorHandler:)]) {
                        [scene requestGeometryUpdateWithPreferences:prefs
                                                       errorHandler:nil];
                    } else {
                        [scene requestGeometryUpdateWithPreferences:prefs
                                                              error:nil];
                    }
                });
            }
        }];
    (void)token; // app lifetime; never removed
    }); // main-queue hop (see the comment at the top)
}

int egui_cr_ios_orientation_take(void) {
    int v = sh_orientation_new;
    if (v) sh_orientation_new = 0;
    return v;
}
#endif // SH_IOS
#endif

// ===========================================================================
// Camera capture (src/egui/camera.cr — the Camera seam). One C API for
// every platform with a native stack: AVFoundation on macOS AND iOS
// (device = the phone's cameras; simulator = the virtual camera of e.g.
// dautovri/SimulatorCamera injected via DYLD_INSERT_LIBRARIES — plain
// AVFoundation either way), camera2 NDK on Android, V4L2 on Linux,
// Media Foundation on Windows.
// Frames arrive on the capture stack's OWN threads into a locked
// latest-frame slot; egui_cr_cam_frame runs on sokol's frame thread,
// converts to RGBA in place and hands Crystal a buffer owned by the
// session (valid until the next frame/close call). It returns 1 only
// when a NEW frame arrived since the previous call — no new frame, no
// texture update (sokol: one sg_update_image per image and frame).
#if defined(__APPLE__)
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <dispatch/dispatch.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char sh_cam_err[256] = "";

typedef struct {
    AVCaptureSession* session;
    AVCaptureVideoDataOutput* output;
    id delegate;
    dispatch_queue_t queue;
    pthread_mutex_t lock;
    CVPixelBufferRef latest; // retained until the next frame converts it
    uint8_t* rgba;           // w*h*4, written by egui_cr_cam_frame
    int w, h;
    // User rotation on top of the (already upright) AVFoundation frame,
    // set from the UI (the demo's Rotate button) in 90° steps.
    int urot;
} sh_cam_s;

// The delegate holds a plain back-pointer (never owns the session); the
// session owns it (manual retain — this file compiles non-ARC).
@interface sh_cam_delegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
{
@public
    void* sess;
}
@end

@implementation sh_cam_delegate
- (void)captureOutput:(AVCaptureOutput*)captureOutput
  didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
         fromConnection:(AVCaptureConnection*)connection {
    (void)captureOutput; (void)connection;
    sh_cam_s* s = (sh_cam_s*)self->sess;
    if (!s || !sampleBuffer) return;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;
    CVPixelBufferRetain(pb);
    pthread_mutex_lock(&s->lock);
    if (s->latest) CVPixelBufferRelease(s->latest);
    s->latest = pb;
    pthread_mutex_unlock(&s->lock);
}
@end

// 1 granted / 0 not determined yet / -1 denied (macOS TCC).
int egui_cr_cam_perm(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]) {
        case AVAuthorizationStatusAuthorized: return 1;
        case AVAuthorizationStatusNotDetermined: return 0;
        default: return -1;
    }
}

// requestAccess from a bare (non-bundle) executable makes TCC abort the
// whole process: the "responsible process" (the terminal) carries no
// NSCameraUsageDescription, and macOS kills the app at the XPC reply.
// Only executables launched through a .app bundle get the dialog —
// detect that and fail with a message instead of dying. The path check
// matters: an embedded __TEXT __info_plist satisfies NSBundle even in a
// bare binary, but TCC ignores it there and aborts anyway.
static int sh_cam_bundled(void) {
    NSBundle* b = [NSBundle mainBundle];
    return [[b bundlePath] hasSuffix:@".app"] &&
           [b objectForInfoDictionaryKey:@"NSCameraUsageDescription"] != nil;
}

void egui_cr_cam_perm_request(void) {
    sh_cam_err[0] = 0;
    if (!sh_cam_bundled()) {
        snprintf(sh_cam_err, sizeof sh_cam_err,
                 "no .app bundle: macOS shows the camera dialog only for "
                 "bundled apps (scripts/make_camera_app.sh)");
        return;
    }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
        completionHandler:^(BOOL granted) { (void)granted; }];
}

// egui_cr_mic_perm / sh_mic_bundled / egui_cr_mic_perm_request для macOS
// НЕ живут здесь: их определяет платформенный блок mic-permissions ниже
// (дубль здесь ломал macOS-сборку redefinition'ом).

// Device list: static slots refreshed by egui_cr_cam_devices (read right
// after it; the pointers stay valid until the next refresh).
#define SH_CAM_MAX 8
static char sh_cam_ids[SH_CAM_MAX][64];
static char sh_cam_names[SH_CAM_MAX][96];
static int sh_cam_facing[SH_CAM_MAX];

// External webcams: the constant was renamed in macOS 14 / iOS 17 — the
// old name still works but warns; pick by SDK.
#if defined(__MAC_14_0) || defined(__IPHONE_17_0)
#define SH_CAM_EXTERNAL AVCaptureDeviceTypeExternal
#else
#define SH_CAM_EXTERNAL AVCaptureDeviceTypeExternalUnknown
#endif

static NSArray<AVCaptureDevice*>* sh_cam_discover(void) {
    return [AVCaptureDeviceDiscoverySession
        discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera,
                                           SH_CAM_EXTERNAL]
                              mediaType:AVMediaTypeVideo
                               position:AVCaptureDevicePositionUnspecified].devices;
}

int egui_cr_cam_devices(void) {
    int n = 0;
    for (AVCaptureDevice* d in sh_cam_discover()) {
        if (n >= SH_CAM_MAX) break;
        strncpy(sh_cam_ids[n], d.uniqueID.UTF8String, 63);
        strncpy(sh_cam_names[n], d.localizedName.UTF8String, 95);
        sh_cam_facing[n] = 0; // desktop webcams have no facing
        n++;
    }
    // SimulatorCamera's injected virtual camera answers
    // AVCaptureDevice.default(for:) but may leave discovery sessions empty
    // (Xcode 26/27 simulators list no native cameras at all) — fall back to
    // the default device so the device picker still shows something.
    if (n == 0) {
        AVCaptureDevice* d = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        if (d) {
            strncpy(sh_cam_ids[0], d.uniqueID.UTF8String, 63);
            strncpy(sh_cam_names[0], d.localizedName.UTF8String, 95);
            sh_cam_facing[0] = 0;
            n = 1;
        }
    }
    return n;
}
const char* egui_cr_cam_dev_id(int i) { return sh_cam_ids[i]; }
const char* egui_cr_cam_dev_name(int i) { return sh_cam_names[i]; }
int egui_cr_cam_dev_facing(int i) { return sh_cam_facing[i]; }

void* egui_cr_cam_open(const char* devid, int w, int h) {
    sh_cam_err[0] = 0;
    // Opening without TCC authorization crashes the process on macOS —
    // gate on it instead: NotDetermined pops the system dialog (the
    // retry after a grant succeeds), Denied says where to fix it.
    int perm = egui_cr_cam_perm();
    if (perm != 1) {
        if (perm == 0) {
            // Safe under the bundle guard inside (bare executables get
            // the explanatory error instead of the TCC abort).
            egui_cr_cam_perm_request();
            if (!sh_cam_err[0])
                snprintf(sh_cam_err, sizeof sh_cam_err,
                         "camera permission requested — allow it, then Start again");
        } else {
            snprintf(sh_cam_err, sizeof sh_cam_err,
                     "camera permission denied (System Settings > Privacy & Security > Camera)");
        }
        return NULL;
    }
    AVCaptureDevice* dev = nil;
    if (devid && devid[0])
        dev = [AVCaptureDevice deviceWithUniqueID:
               [NSString stringWithUTF8String:devid]];
    if (nil == dev) dev = sh_cam_discover().firstObject;
    if (nil == dev) // same discovery-vs-default fallback as egui_cr_cam_devices
        dev = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (nil == dev) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "no camera device");
        return NULL;
    }
    NSError* err = nil;
    AVCaptureDeviceInput* input = [AVCaptureDeviceInput deviceInputWithDevice:dev error:&err];
    if (nil == input) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "device input: %s",
                 err.localizedDescription.UTF8String ? err.localizedDescription.UTF8String : "?");
        return NULL;
    }
    sh_cam_s* s = (sh_cam_s*)calloc(1, sizeof(sh_cam_s));
    pthread_mutex_init(&s->lock, NULL);
    s->session = [[AVCaptureSession alloc] init];
    NSString* preset = (w <= 640 || h <= 480) ? AVCaptureSessionPreset640x480
                   : ((w <= 1280 || h <= 720) ? AVCaptureSessionPreset1280x720
                                              : AVCaptureSessionPresetHigh);
    if ([s->session canSetSessionPreset:preset]) s->session.sessionPreset = preset;
    [s->session addInput:input]; // the session retains the input
    s->output = [[AVCaptureVideoDataOutput alloc] init];
    s->output.videoSettings =
        @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    s->output.alwaysDiscardsLateVideoFrames = YES;
    s->queue = dispatch_queue_create("egui_cr_cam", DISPATCH_QUEUE_SERIAL);
    sh_cam_delegate* dlg = [[sh_cam_delegate alloc] init];
    dlg->sess = s;
    s->delegate = [dlg retain];
    [s->session addOutput:s->output];
    [s->output setSampleBufferDelegate:dlg queue:s->queue];
    // startRunning blocks (configuration + HW spin-up) — keep it off the
    // frame thread; polls simply report "no frame yet" until it's up.
    dispatch_async(s->queue, ^{ [s->session startRunning]; });
    return s;
}

int egui_cr_cam_frame(void* sp, const uint8_t** out, int* w, int* h) {
    sh_cam_s* s = (sh_cam_s*)sp;
    int got = 0;
    pthread_mutex_lock(&s->lock);
    CVPixelBufferRef pb = s->latest;
    if (pb) {
        s->latest = NULL; // one poll per frame
        int cw = (int)CVPixelBufferGetWidth(pb), ch = (int)CVPixelBufferGetHeight(pb);
        int rot = ((s->urot % 360) + 360) % 360;
        int ow = (rot == 90 || rot == 270) ? ch : cw;
        int oh = (rot == 90 || rot == 270) ? cw : ch;
        if (cw > 0 && ch > 0) {
            if (ow != s->w || oh != s->h) {
                free(s->rgba);
                s->rgba = (uint8_t*)malloc((size_t)ow * oh * 4);
                s->w = ow; s->h = oh;
            }
            if (s->rgba) {
                CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                const uint8_t* src = (const uint8_t*)CVPixelBufferGetBaseAddress(pb);
                size_t bpr = CVPixelBufferGetBytesPerRow(pb);
                for (int y = 0; y < ch; y++) {
                    const uint8_t* in = src + (size_t)y * bpr;
                    for (int x = 0; x < cw; x++) {
                        int ox, oy; // where (x,y) lands after the rotation
                        switch (rot) {
                            case 90:  ox = ch - 1 - y; oy = x;          break;
                            case 180: ox = cw - 1 - x; oy = ch - 1 - y; break;
                            case 270: ox = y;          oy = cw - 1 - x; break;
                            default:  ox = x;          oy = y;          break;
                        }
                        uint8_t* o = s->rgba + ((size_t)oy * ow + ox) * 4;
                        o[0] = in[2]; o[1] = in[1]; o[2] = in[0]; o[3] = 255; // BGRA → RGBA
                        in += 4;
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                *out = s->rgba; *w = ow; *h = oh;
                got = 1;
            }
        }
        CVPixelBufferRelease(pb);
    }
    pthread_mutex_unlock(&s->lock);
    return got;
}

// UI rotation on top of the platform's own orientation fix, 90° steps.
void egui_cr_cam_set_rotation(void* sp, int deg) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    int d = deg % 360;
    if (d < 0) d += 360;
    s->urot = d;
}

// Photo/Video mode is an Android camera2 concept (capture template +
// FPS range + EIS); webcams have no such switch — a no-op here so the
// uniform C API links.
void egui_cr_cam_set_mode(void* sp, int video) {
    (void)sp; (void)video;
}

void egui_cr_cam_close(void* sp) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    [s->session stopRunning];
    [s->output setSampleBufferDelegate:nil queue:nil];
    [s->delegate release];
    [s->output release];
    [s->session release];
    dispatch_release(s->queue);
    if (s->latest) CVPixelBufferRelease(s->latest);
    pthread_mutex_destroy(&s->lock);
    free(s->rgba);
    free(s);
}

const char* egui_cr_cam_last_error(void) { return sh_cam_err; }

#elif defined(__ANDROID__)
// camera2 through the NDK (NativeActivity — no Java for capture itself):
// an AImageReader surface is the preview target; frames are pulled with
// acquireLatestImage on sokol's frame thread and converted YUV_420_888
// → RGBA in place (BT.601 limited range, planar and semi-planar via the
// per-plane strides). Runtime permission goes over JNI to the activity's
// static helpers (tmp/android/java/…/EguiCrActivity.java): the dialog is
// async, the shim just keeps polling the granted flag between frames.
#include <camera/NdkCameraManager.h>
#include <camera/NdkCameraDevice.h>
#include <camera/NdkCameraMetadata.h>
#include <media/NdkImageReader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char sh_cam_err[256] = "";
static ACameraManager* sh_cam_mgr = NULL; // process-wide, created on demand

#define SH_CAM_MAX 8
static char sh_cam_ids[SH_CAM_MAX][64];
static char sh_cam_names[SH_CAM_MAX][96];
static int sh_cam_facing[SH_CAM_MAX];

void egui_cr_cam_close(void* sp);

// 1 granted / 0 not granted (the JNI helper only answers the binary
// question — not-asked and denied look the same, requesting again is a
// no-op once permanently denied). Runs on the JNI worker (sh_jni_run):
// the Crystal camera port polls it from MVC fibers.
typedef struct { int which; int r; } sh_perm_t;

static void sh_perm_run(JNIEnv* env, void* ctx) {
    sh_perm_t* j = (sh_perm_t*)ctx;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    const char* name = j->which == 0 ? "hasCameraPermission" : "hasMicPermission";
    jmethodID m = (*env)->GetStaticMethodID(env, cls, name, "()Z");
    if (!m) return;
    j->r = (*env)->CallStaticBooleanMethod(env, cls, m) ? 1 : 0;
}

int egui_cr_cam_perm(void) {
    sh_perm_t j = { 0, -1 };
    sh_jni_run(sh_perm_run, &j);
    return j.r;
}

typedef struct { int which; } sh_perm_req_t;

static void sh_perm_req_run(JNIEnv* env, void* ctx) {
    int which = ((sh_perm_req_t*)ctx)->which;
    jclass cls = sh_act_class(env);
    if (!cls) return;
    const char* name = which == 0 ? "requestCameraPermission" : "requestMicPermission";
    jmethodID m = (*env)->GetStaticMethodID(env, cls, name, "()V");
    if (!m) return;
    (*env)->CallStaticVoidMethod(env, cls, m);
}

void egui_cr_cam_perm_request(void) {
    sh_perm_req_t j = { 0 };
    sh_jni_run(sh_perm_req_run, &j);
}

// egui_cr_mic_perm / egui_cr_mic_perm_request для Android живут ниже,
// в платформенном блоке mic-permissions (иначе — redefinition).

int egui_cr_cam_devices(void) {
    if (!sh_cam_mgr) sh_cam_mgr = ACameraManager_create();
    if (!sh_cam_mgr) return 0;
    ACameraIdList* ids = NULL;
    if (ACameraManager_getCameraIdList(sh_cam_mgr, &ids) != ACAMERA_OK || !ids)
        return 0;
    int n = 0;
    for (int i = 0; i < ids->numCameras && n < SH_CAM_MAX; i++) {
        const char* id = ids->cameraIds[i];
        int facing = 0; // 0 unknown/external / 1 front / 2 back
        ACameraMetadata* chars = NULL;
        if (ACameraManager_getCameraCharacteristics(sh_cam_mgr, id, &chars) == ACAMERA_OK && chars) {
            ACameraMetadata_const_entry e;
            if (ACameraMetadata_getConstEntry(chars, ACAMERA_LENS_FACING, &e) == ACAMERA_OK &&
                e.count > 0)
                facing = e.data.u8[0] == ACAMERA_LENS_FACING_FRONT ? 1
                       : (e.data.u8[0] == ACAMERA_LENS_FACING_BACK ? 2 : 0);
            ACameraMetadata_free(chars);
        }
        strncpy(sh_cam_ids[n], id, 63);
        snprintf(sh_cam_names[n], sizeof sh_cam_names[n], "Camera %s (%s)", id,
                 facing == 1 ? "front" : (facing == 2 ? "back" : "external"));
        sh_cam_facing[n] = facing;
        n++;
    }
    ACameraManager_deleteCameraIdList(ids);
    return n;
}
const char* egui_cr_cam_dev_id(int i) { return sh_cam_ids[i]; }
const char* egui_cr_cam_dev_name(int i) { return sh_cam_names[i]; }
int egui_cr_cam_dev_facing(int i) { return sh_cam_facing[i]; }

typedef struct {
    ACameraDevice* dev;
    ACaptureSessionOutputContainer* outputs;
    ACaptureSessionOutput* soutput;
    ACameraOutputTarget* target;
    ACaptureRequest* req;
    ACameraCaptureSession* session;
    AImageReader* reader;
    ANativeWindow* win;
    uint8_t* rgba;
    int w, h;
    // ACAMERA_SENSOR_ORIENTATION (0/90/180/270, clockwise) applied during
    // the YUV→RGBA convert — a phone's sensor is landscape while the
    // device's natural orientation is portrait, so an unrotated frame
    // comes out sideways. Front cameras additionally get mirrored (the
    // conventional preview behavior). urot is the USER rotation on top
    // (the demo's Rotate button); the convert uses rot + urot.
    int rot;
    int urot;
    int mirror;
    int frames; // frame counter for the periodic logcat heartbeat
    char devid[64]; // for re-querying characteristics on mode switches
    int video_mode; // 0 photo (PREVIEW) / 1 video (RECORD + 60fps + EIS)
} sh_cam_s;

static void sh_cam_on_disconnect(void* ctx, ACameraDevice* dev) {
    (void)ctx;
    ACameraDevice_close(dev);
}

static void sh_cam_on_error(void* ctx, ACameraDevice* dev, int code) {
    (void)dev;
    sh_cam_s* s = (sh_cam_s*)ctx;
    if (s) snprintf(sh_cam_err, sizeof sh_cam_err, "camera error %d", code);
}

void* egui_cr_cam_open(const char* devid, int w, int h) {
    sh_cam_err[0] = 0;
    if (!sh_cam_mgr) sh_cam_mgr = ACameraManager_create();
    if (!sh_cam_mgr) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "no camera manager");
        return NULL;
    }
    // default: the first BACK-facing camera (the natural phone choice)
    const char* id = (devid && devid[0]) ? devid : NULL;
    if (!id) {
        int n = egui_cr_cam_devices();
        for (int i = 0; i < n; i++)
            if (sh_cam_facing[i] == 2 || i == n - 1) { id = sh_cam_ids[i]; break; }
    }
    if (!id) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "no camera device");
        return NULL;
    }

    sh_cam_s* s = (sh_cam_s*)calloc(1, sizeof(sh_cam_s));
    // Sensor orientation + facing: how the YUV→RGBA convert must rotate
    // (and mirror) each frame to come out upright in portrait.
    ACameraMetadata* chars = NULL;
    if (ACameraManager_getCameraCharacteristics(sh_cam_mgr, id, &chars) == ACAMERA_OK && chars) {
        ACameraMetadata_const_entry e;
        if (ACameraMetadata_getConstEntry(chars, ACAMERA_SENSOR_ORIENTATION, &e) == ACAMERA_OK &&
            e.count > 0) {
            int r = e.data.i32[0] % 360;
            if (r < 0) r += 360;
            s->rot = (r / 90) * 90; // 0 / 90 / 180 / 270
        }
        if (ACameraMetadata_getConstEntry(chars, ACAMERA_LENS_FACING, &e) == ACAMERA_OK &&
            e.count > 0)
            s->mirror = (e.data.u8[0] == ACAMERA_LENS_FACING_FRONT);
        ACameraMetadata_free(chars);
    }
    strncpy(s->devid, id, 63);
    ACameraDevice_StateCallbacks dev_cbs;
    memset(&dev_cbs, 0, sizeof dev_cbs);
    dev_cbs.context = s;
    dev_cbs.onDisconnected = sh_cam_on_disconnect;
    dev_cbs.onError = sh_cam_on_error;
    camera_status_t st = ACameraManager_openCamera(sh_cam_mgr, id, &dev_cbs, &s->dev);
    if (st != ACAMERA_OK) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "openCamera(%s) = %d", id, (int)st);
        free(s);
        return NULL;
    }
    if (AImageReader_new(w > 0 ? w : 1280, h > 0 ? h : 720,
                         AIMAGE_FORMAT_YUV_420_888, 3, &s->reader) != AMEDIA_OK ||
        !s->reader ||
        AImageReader_getWindow(s->reader, &s->win) != AMEDIA_OK || !s->win) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "image reader failed");
        egui_cr_cam_close(s);
        return NULL;
    }
    ANativeWindow_acquire(s->win);
    ACameraCaptureSession_stateCallbacks sess_cbs;
    memset(&sess_cbs, 0, sizeof sess_cbs);
    // Chained ||: each step runs until one fails (ACAMERA_OK == 0).
    int rc = ACaptureSessionOutputContainer_create(&s->outputs)
          || ACaptureSessionOutput_create(s->win, &s->soutput)
          || ACaptureSessionOutputContainer_add(s->outputs, s->soutput)
          || ACameraDevice_createCaptureSession(s->dev, s->outputs, &sess_cbs, &s->session)
          || ACameraDevice_createCaptureRequest(s->dev, TEMPLATE_PREVIEW, &s->req)
          || ACameraOutputTarget_create(s->win, &s->target)
          || ACaptureRequest_addTarget(s->req, s->target);
    if (rc != 0) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "capture session setup = %d", rc);
        egui_cr_cam_close(s);
        return NULL;
    }
    if (ACameraCaptureSession_setRepeatingRequest(s->session, NULL, 1, &s->req, NULL) != ACAMERA_OK) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "repeating request failed");
        egui_cr_cam_close(s);
        return NULL;
    }
    return s;
}

static int sh_cam_clip(int v) { return v < 0 ? 0 : (v > 255 ? 255 : v); }

int egui_cr_cam_frame(void* sp, const uint8_t** out, int* w, int* h) {
    sh_cam_s* s = (sh_cam_s*)sp;
    AImage* img = NULL;
    if (!s || !s->reader) return 0;
    if (AImageReader_acquireLatestImage(s->reader, &img) != AMEDIA_OK || !img)
        return 0;
    int32_t cw = 0, ch = 0;
    AImage_getWidth(img, &cw);
    AImage_getHeight(img, &ch);
    // Effective rotation: sensor fix + user rotation.
    const int rot = ((s->rot + s->urot) % 360 + 360) % 360;
    // Output dims after the rotation (90/270 swap the sides).
    const int ow = (rot == 90 || rot == 270) ? ch : cw;
    const int oh = (rot == 90 || rot == 270) ? cw : ch;
    int got = 0;
    if (cw > 0 && ch > 0) {
        if (ow != s->w || oh != s->h) {
            free(s->rgba);
            s->rgba = (uint8_t*)malloc((size_t)ow * oh * 4);
            s->w = ow; s->h = oh;
        }
        uint8_t *py = NULL, *pu = NULL, *pv = NULL;
        int32_t rs0 = 0, rs1 = 0, ps0 = 1, ps1 = 1;
        int ly = 0, lu = 0, lv = 0;
        // Plane 2 shares plane 1's stride layout (guaranteed for the
        // interleaved semi-planar case, true of every planar device).
        if (s->rgba &&
            AImage_getPlaneData(img, 0, &py, &ly) == AMEDIA_OK &&
            AImage_getPlaneData(img, 1, &pu, &lu) == AMEDIA_OK &&
            AImage_getPlaneData(img, 2, &pv, &lv) == AMEDIA_OK &&
            AImage_getPlaneRowStride(img, 0, &rs0) == AMEDIA_OK &&
            AImage_getPlaneRowStride(img, 1, &rs1) == AMEDIA_OK &&
            AImage_getPlanePixelStride(img, 0, &ps0) == AMEDIA_OK &&
            AImage_getPlanePixelStride(img, 1, &ps1) == AMEDIA_OK) {
            for (int y = 0; y < ch; y++) {
                const uint8_t* yr = py + (size_t)y * rs0;
                const uint8_t* ur = pu + (size_t)(y >> 1) * rs1;
                const uint8_t* vr = pv + (size_t)(y >> 1) * rs1;
                for (int x = 0; x < cw; x++) {
                    int Y = (yr[x * ps0] - 16) * 298;
                    int U = ur[(x >> 1) * ps1] - 128;
                    int V = vr[(x >> 1) * ps1] - 128;
                    // Where this source pixel lands after the clockwise
                    // rotation (sensor + user).
                    int ox, oy;
                    switch (rot) {
                        case 90:  ox = ch - 1 - y; oy = x;          break;
                        case 180: ox = cw - 1 - x; oy = ch - 1 - y; break;
                        case 270: ox = y;          oy = cw - 1 - x; break;
                        default:  ox = x;          oy = y;          break;
                    }
                    if (s->mirror) ox = ow - 1 - ox;
                    uint8_t* o = s->rgba + ((size_t)oy * ow + ox) * 4;
                    o[0] = (uint8_t)sh_cam_clip((Y + 409 * V + 128) >> 8);
                    o[1] = (uint8_t)sh_cam_clip((Y - 100 * U - 208 * V + 128) >> 8);
                    o[2] = (uint8_t)sh_cam_clip((Y + 516 * U + 128) >> 8);
                    o[3] = 255;
                }
            }
            *out = s->rgba; *w = ow; *h = oh;
            got = 1;
        }
    }
    AImage_delete(img);
    if (got && ++s->frames % 30 == 1)
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "camera: frame %d rot=%d %dx%d",
                            s->frames, rot, ow, oh);
    return got;
}

// UI rotation on top of the sensor fix, 90° steps.
void egui_cr_cam_set_rotation(void* sp, int deg) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    int d = deg % 360;
    if (d < 0) d += 360;
    s->urot = d;
    __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                        "camera: set_rotation=%d (sensor %d)", d, s->rot);
}

// Photo/Video mode: the same live session re-armed with the other
// capture template. Photo = TEMPLATE_PREVIEW (the camera's conservative
// default: ~30fps, stabilization off). Video = TEMPLATE_RECORD plus a
// fixed high FPS range and EIS/OIS — what the system camera app runs in
// its video mode (60fps where the HAL supports it, else the best fixed
// range; a fixed range keeps the AE from bouncing between frame rates).
void egui_cr_cam_set_mode(void* sp, int video) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s || !s->dev || !s->session) return;
    video = video ? 1 : 0;
    if (video == s->video_mode) return;

    ACaptureRequest* req = NULL;
    camera_status_t st = ACameraDevice_createCaptureRequest(
        s->dev, video ? TEMPLATE_RECORD : TEMPLATE_PREVIEW, &req);
    if (st != ACAMERA_OK || !req) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "camera: set_mode template = %d", (int)st);
        return;
    }
    ACaptureRequest_addTarget(req, s->target);

    int fps_min = 0, fps_max = 0, eis = 0, ois = 0;
    ACameraMetadata* chars = NULL;
    if (video && ACameraManager_getCameraCharacteristics(sh_cam_mgr, s->devid, &chars) == ACAMERA_OK && chars) {
        ACameraMetadata_const_entry e;
        // Best FIXED fps range: prefer [60,60], else the fixed range with
        // the highest max, else the highest-max range at all.
        if (ACameraMetadata_getConstEntry(chars, ACAMERA_CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES, &e) == ACAMERA_OK) {
            int best_fixed_max = 0, best_any_max = 0;
            for (int i = 0; i + 1 < e.count; i += 2) {
                int lo = e.data.i32[i], hi = e.data.i32[i + 1];
                if (lo == hi && hi > best_fixed_max) { best_fixed_max = hi; fps_min = fps_max = hi; }
                if (hi > best_any_max) best_any_max = hi;
            }
            if (!fps_max && best_any_max > 0) {
                // no fixed range: take the widest range reaching the max
                for (int i = 0; i + 1 < e.count; i += 2)
                    if (e.data.i32[i + 1] == best_any_max) { fps_min = e.data.i32[i]; fps_max = best_any_max; break; }
            }
        }
        if (fps_max) {
            int32_t range[2] = { fps_min, fps_max };
            ACaptureRequest_setEntry_i32(req, ACAMERA_CONTROL_AE_TARGET_FPS_RANGE, 2, range);
        }
        // EIS first (the handheld-judder fixer); OIS only when the device
        // has no EIS — on some HALs the two are mutually exclusive.
        if (ACameraMetadata_getConstEntry(chars, ACAMERA_CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES, &e) == ACAMERA_OK) {
            for (int i = 0; i < e.count; i++)
                if (e.data.u8[i] == ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE_ON) { eis = 1; break; }
        }
        if (!eis && ACameraMetadata_getConstEntry(chars, ACAMERA_LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION, &e) == ACAMERA_OK) {
            for (int i = 0; i < e.count; i++)
                if (e.data.u8[i] == ACAMERA_LENS_OPTICAL_STABILIZATION_MODE_ON) { ois = 1; break; }
        }
        if (eis) {
            uint8_t on = ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE_ON;
            ACaptureRequest_setEntry_u8(req, ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE, 1, &on);
        } else if (ois) {
            uint8_t on = ACAMERA_LENS_OPTICAL_STABILIZATION_MODE_ON;
            ACaptureRequest_setEntry_u8(req, ACAMERA_LENS_OPTICAL_STABILIZATION_MODE, 1, &on);
        }
        ACameraMetadata_free(chars);
    }

    ACameraCaptureSession_stopRepeating(s->session);
    st = ACameraCaptureSession_setRepeatingRequest(s->session, NULL, 1, &req, NULL);
    if (st != ACAMERA_OK) {
        __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                            "camera: set_mode repeating = %d", (int)st);
        ACaptureRequest_free(req);
        return;
    }
    ACaptureRequest_free(s->req);
    s->req = req;
    s->video_mode = video;
    __android_log_print(ANDROID_LOG_INFO, "egui_cr",
                        "camera: mode=%s fps=[%d,%d] eis=%d ois=%d",
                        video ? "video" : "photo", fps_min, fps_max, eis, ois);
}

void egui_cr_cam_close(void* sp) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    if (s->session) {
        ACameraCaptureSession_stopRepeating(s->session);
        ACameraCaptureSession_close(s->session);
    }
    if (s->req) ACaptureRequest_free(s->req);
    if (s->target) ACameraOutputTarget_free(s->target);
    if (s->soutput) ACaptureSessionOutput_free(s->soutput);
    if (s->outputs) ACaptureSessionOutputContainer_free(s->outputs);
    if (s->dev) ACameraDevice_close(s->dev);
    if (s->win) ANativeWindow_release(s->win);
    if (s->reader) AImageReader_delete(s->reader);
    free(s->rgba);
    free(s);
}

const char* egui_cr_cam_last_error(void) { return sh_cam_err; }

#elif defined(__linux__)
// V4L2 webcams (raw ioctls, no libv4l): MMAP buffers drained on a
// capture thread into a locked latest-frame slot — the same shape as the
// AVFoundation section above — while egui_cr_cam_frame converts YUYV /
// RGB24 -> RGBA in place on sokol's frame thread. Webcams deliver upright
// frames (no sensor orientation like phones), so only the USER rotation
// applies. No runtime permission prompt on Linux: the device node's own
// group/ACL gates access and open() reports EACCES otherwise.
#include <errno.h>
#include <fcntl.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

static char sh_cam_err[256] = "";

// No permission broker on Linux — capture is gated by the device node.
int egui_cr_cam_perm(void) { return 1; }
void egui_cr_cam_perm_request(void) {}

// Device list: static slots refreshed by egui_cr_cam_devices (read right
// after it; the pointers stay valid until the next refresh).
#define SH_CAM_MAX 8
static char sh_cam_ids[SH_CAM_MAX][64];
static char sh_cam_names[SH_CAM_MAX][96];
static int sh_cam_facing[SH_CAM_MAX];

// Capture-capable nodes only: modern webcams also expose /dev/videoN
// metadata/output siblings that would fill the list with dead entries.
static int sh_cam_is_capture(int fd) {
    struct v4l2_capability c;
    if (ioctl(fd, VIDIOC_QUERYCAP, &c) < 0) return 0;
    uint32_t caps = c.capabilities;
    if (caps & V4L2_CAP_DEVICE_CAPS) caps = c.device_caps;
    return (caps & V4L2_CAP_VIDEO_CAPTURE) != 0;
}

int egui_cr_cam_devices(void) {
    int n = 0;
    for (int i = 0; i < 64 && n < SH_CAM_MAX; i++) {
        char path[24];
        snprintf(path, sizeof path, "/dev/video%d", i);
        int fd = open(path, O_RDWR | O_NONBLOCK);
        if (fd < 0) continue; // ENOENT gaps in the numbering are normal
        if (sh_cam_is_capture(fd)) {
            struct v4l2_capability c;
            if (ioctl(fd, VIDIOC_QUERYCAP, &c) == 0) {
                strncpy(sh_cam_ids[n], path, 63);
                strncpy(sh_cam_names[n], (const char*)c.card, 95);
                sh_cam_names[n][95] = 0;
                sh_cam_facing[n] = 0; // desktop webcams have no facing
                n++;
            }
        }
        close(fd);
    }
    return n;
}
const char* egui_cr_cam_dev_id(int i) { return sh_cam_ids[i]; }
const char* egui_cr_cam_dev_name(int i) { return sh_cam_names[i]; }
int egui_cr_cam_dev_facing(int i) { return sh_cam_facing[i]; }

typedef struct {
    int fd;
    pthread_t th;
    volatile int running;
    pthread_mutex_t lock;
    void* map[4];      // MMAP'd buffers queued to the driver
    size_t map_len[4];
    int nbufs;
    uint32_t fourcc;   // negotiated capture format
    int cap_w, cap_h, stride, raw_len;
    uint8_t* raw;      // latest frame copied out of its MMAP buffer
    volatile int fresh;
    uint8_t* rgba;     // w*h*4, written by egui_cr_cam_frame
    int w, h;
    int urot;          // user rotation (the demo's Rotate button)
} sh_cam_s;

void egui_cr_cam_close(void* sp);

// The decodable formats in preference order (MJPEG needs a JPEG decoder
// and stays out for now; most webcams offer YUYV at some size).
static const uint32_t sh_cam_fmts[] = {
    V4L2_PIX_FMT_YUYV, V4L2_PIX_FMT_RGB24, V4L2_PIX_FMT_BGR24,
};

// Closest decodable format/size to the request: score every discrete
// frame size of every format we can convert by area distance; a format
// that hits the asked size exactly beats one that only comes close
// (strict < keeps the earlier, preferred fourcc on ties).
static uint32_t sh_cam_pick(int fd, int want_w, int want_h,
                            int* set_w, int* set_h) {
    long want = (long)want_w * want_h;
    uint32_t best_fmt = 0;
    int best_w = 0, best_h = 0;
    long best_d = 0;
    for (size_t f = 0; f < sizeof sh_cam_fmts / sizeof *sh_cam_fmts; f++) {
        int have = 0;
        for (int i = 0; ; i++) {
            struct v4l2_fmtdesc d;
            memset(&d, 0, sizeof d);
            d.index = i;
            d.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
            if (ioctl(fd, VIDIOC_ENUM_FMT, &d) < 0) break;
            if (d.pixelformat == sh_cam_fmts[f]) { have = 1; break; }
        }
        if (!have) continue;
        struct v4l2_frmsizeenum fs;
        memset(&fs, 0, sizeof fs);
        fs.pixel_format = sh_cam_fmts[f];
        fs.index = 0;
        if (ioctl(fd, VIDIOC_ENUM_FRAMESIZES, &fs) < 0) continue;
        if (fs.type != V4L2_FRMSIZE_TYPE_DISCRETE) {
            // stepwise/continuous: S_FMT lands on the nearest supported —
            // ask exactly what was requested
            if (!best_fmt) {
                best_fmt = sh_cam_fmts[f]; best_w = want_w; best_h = want_h;
            }
            break;
        }
        for (int i = 0; ; i++) {
            memset(&fs, 0, sizeof fs);
            fs.pixel_format = sh_cam_fmts[f];
            fs.index = i;
            if (ioctl(fd, VIDIOC_ENUM_FRAMESIZES, &fs) < 0) break;
            long d = labs((long)fs.discrete.width * fs.discrete.height - want);
            if (!best_fmt || d < best_d) {
                best_fmt = sh_cam_fmts[f];
                best_w = fs.discrete.width; best_h = fs.discrete.height;
                best_d = d;
            }
        }
    }
    *set_w = best_w; *set_h = best_h;
    return best_fmt;
}

// Capture thread: poll (the fd is O_NONBLOCK, DQBUF alone would spin),
// copy the newest frame into the locked slot, requeue the buffer. Exits
// on close (running = 0 + poll timeout) or an unrecoverable ioctl error.
static void* sh_cam_thread(void* arg) {
    sh_cam_s* s = (sh_cam_s*)arg;
    while (s->running) {
        struct pollfd p = { s->fd, POLLIN, 0 };
        if (poll(&p, 1, 200) <= 0) continue;
        struct v4l2_buffer b;
        memset(&b, 0, sizeof b);
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = V4L2_MEMORY_MMAP;
        if (ioctl(s->fd, VIDIOC_DQBUF, &b) < 0) {
            if (errno == EAGAIN) continue;
            break; // device unplugged: frame polls simply go quiet
        }
        if ((int)b.index < s->nbufs && b.bytesused >= (unsigned)s->raw_len) {
            pthread_mutex_lock(&s->lock);
            memcpy(s->raw, s->map[b.index], (size_t)s->raw_len);
            s->fresh = 1;
            pthread_mutex_unlock(&s->lock);
        }
        if (ioctl(s->fd, VIDIOC_QBUF, &b) < 0) break;
    }
    return NULL;
}

void* egui_cr_cam_open(const char* devid, int w, int h) {
    sh_cam_err[0] = 0;
    char path[64];
    if (devid && devid[0]) {
        strncpy(path, devid, sizeof path - 1);
        path[sizeof path - 1] = 0;
    } else {
        int n = egui_cr_cam_devices();
        if (n == 0) {
            snprintf(sh_cam_err, sizeof sh_cam_err, "no camera device");
            return NULL;
        }
        strncpy(path, sh_cam_ids[0], sizeof path - 1);
        path[sizeof path - 1] = 0;
    }
    int fd = open(path, O_RDWR | O_NONBLOCK);
    if (fd < 0) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "open %s: %s%s", path,
                 strerror(errno),
                 errno == EACCES ? " (video group / ACL needed)" : "");
        return NULL;
    }
    if (!sh_cam_is_capture(fd)) {
        snprintf(sh_cam_err, sizeof sh_cam_err,
                 "%s is not a capture device", path);
        close(fd);
        return NULL;
    }
    int fw = 0, fh = 0;
    uint32_t fourcc = sh_cam_pick(fd, w > 0 ? w : 1280, h > 0 ? h : 720,
                                  &fw, &fh);
    if (!fourcc) {
        snprintf(sh_cam_err, sizeof sh_cam_err,
                 "%s: no YUYV/RGB capture format", path);
        close(fd);
        return NULL;
    }
    struct v4l2_format fmt;
    memset(&fmt, 0, sizeof fmt);
    fmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    fmt.fmt.pix.width = fw;
    fmt.fmt.pix.height = fh;
    fmt.fmt.pix.pixelformat = fourcc;
    fmt.fmt.pix.field = V4L2_FIELD_ANY;
    if (ioctl(fd, VIDIOC_S_FMT, &fmt) < 0) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "S_FMT %s: %s", path,
                 strerror(errno));
        close(fd);
        return NULL;
    }
    sh_cam_s* s = (sh_cam_s*)calloc(1, sizeof *s);
    s->fd = fd;
    pthread_mutex_init(&s->lock, NULL); // before anything below can fail
    s->fourcc = fmt.fmt.pix.pixelformat;
    s->cap_w = fmt.fmt.pix.width;
    s->cap_h = fmt.fmt.pix.height;
    s->stride = fmt.fmt.pix.bytesperline;
    s->raw_len = fmt.fmt.pix.sizeimage;
    struct v4l2_requestbuffers rb;
    memset(&rb, 0, sizeof rb);
    rb.count = 4;
    rb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    rb.memory = V4L2_MEMORY_MMAP;
    if (ioctl(fd, VIDIOC_REQBUFS, &rb) < 0 || rb.count < 1 || rb.count > 4) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "REQBUFS %s: %s", path,
                 strerror(errno));
        egui_cr_cam_close(s);
        return NULL;
    }
    s->nbufs = rb.count;
    for (int i = 0; i < s->nbufs; i++) {
        struct v4l2_buffer b;
        memset(&b, 0, sizeof b);
        b.index = i;
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = V4L2_MEMORY_MMAP;
        if (ioctl(fd, VIDIOC_QUERYBUF, &b) < 0 ||
            (s->map[i] = mmap(NULL, b.length, PROT_READ, MAP_SHARED,
                              fd, b.m.offset)) == MAP_FAILED) {
            s->map[i] = NULL;
            snprintf(sh_cam_err, sizeof sh_cam_err, "MMAP %s: %s", path,
                     strerror(errno));
            egui_cr_cam_close(s);
            return NULL;
        }
        s->map_len[i] = b.length;
        if (ioctl(fd, VIDIOC_QBUF, &b) < 0) {
            snprintf(sh_cam_err, sizeof sh_cam_err, "QBUF %s: %s", path,
                     strerror(errno));
            egui_cr_cam_close(s);
            return NULL;
        }
    }
    int type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    if (ioctl(fd, VIDIOC_STREAMON, &type) < 0) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "STREAMON %s: %s", path,
                 strerror(errno));
        egui_cr_cam_close(s);
        return NULL;
    }
    s->raw = (uint8_t*)malloc(s->raw_len ? (size_t)s->raw_len : 1);
    if (!s->raw) {
        egui_cr_cam_close(s);
        return NULL;
    }
    s->running = 1;
    if (pthread_create(&s->th, NULL, sh_cam_thread, s) != 0) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "capture thread failed");
        egui_cr_cam_close(s);
        return NULL;
    }
    return s;
}

static int sh_cam_clip(int v) { return v < 0 ? 0 : (v > 255 ? 255 : v); }

int egui_cr_cam_frame(void* sp, const uint8_t** out, int* w, int* h) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s || !s->raw) return 0;
    int got = 0;
    pthread_mutex_lock(&s->lock);
    if (s->fresh) {
        s->fresh = 0; // one poll per frame
        const int cw = s->cap_w, ch = s->cap_h;
        const int rot = ((s->urot % 360) + 360) % 360;
        const int ow = (rot == 90 || rot == 270) ? ch : cw;
        const int oh = (rot == 90 || rot == 270) ? cw : ch;
        if (cw > 0 && ch > 0 &&
            (size_t)s->stride * ch <= (size_t)s->raw_len) {
            if (ow != s->w || oh != s->h) {
                free(s->rgba);
                s->rgba = (uint8_t*)malloc((size_t)ow * oh * 4);
                s->w = ow; s->h = oh;
            }
            if (s->rgba) {
                for (int y = 0; y < ch; y++) {
                    const uint8_t* row = s->raw + (size_t)y * s->stride;
                    for (int x = 0; x < cw; x++) {
                        uint8_t px[4];
                        if (s->fourcc == V4L2_PIX_FMT_YUYV) {
                            // packed Y0 U Y1 V; chroma shared per pair
                            int Y = (row[x * 2] - 16) * 298;
                            int U = row[(x & ~1) * 2 + 1] - 128;
                            int V = row[(x & ~1) * 2 + 3] - 128;
                            px[0] = (uint8_t)sh_cam_clip((Y + 409 * V + 128) >> 8);
                            px[1] = (uint8_t)sh_cam_clip((Y - 100 * U - 208 * V + 128) >> 8);
                            px[2] = (uint8_t)sh_cam_clip((Y + 516 * U + 128) >> 8);
                        } else { // RGB24 / BGR24
                            const uint8_t* p = row + x * 3;
                            px[0] = s->fourcc == V4L2_PIX_FMT_RGB24 ? p[0] : p[2];
                            px[1] = p[1];
                            px[2] = s->fourcc == V4L2_PIX_FMT_RGB24 ? p[2] : p[0];
                        }
                        px[3] = 255;
                        int ox, oy; // where (x,y) lands after the rotation
                        switch (rot) {
                            case 90:  ox = ch - 1 - y; oy = x;          break;
                            case 180: ox = cw - 1 - x; oy = ch - 1 - y; break;
                            case 270: ox = y;          oy = cw - 1 - x; break;
                            default:  ox = x;          oy = y;          break;
                        }
                        uint8_t* o = s->rgba + ((size_t)oy * ow + ox) * 4;
                        o[0] = px[0]; o[1] = px[1]; o[2] = px[2]; o[3] = px[3];
                    }
                }
                *out = s->rgba; *w = ow; *h = oh;
                got = 1;
            }
        }
    }
    pthread_mutex_unlock(&s->lock);
    return got;
}

// UI rotation on top of the (already upright) webcam frame, 90° steps.
void egui_cr_cam_set_rotation(void* sp, int deg) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    int d = deg % 360;
    if (d < 0) d += 360;
    s->urot = d;
}

// Photo/Video mode is an Android camera2 concept; webcams have no such
// switch — a no-op so the uniform C API links.
void egui_cr_cam_set_mode(void* sp, int video) {
    (void)sp; (void)video;
}

void egui_cr_cam_close(void* sp) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    if (s->running) {
        s->running = 0;
        pthread_join(s->th, NULL); // poll's 200ms timeout bounds the wait
    }
    if (s->fd >= 0) {
        int type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        ioctl(s->fd, VIDIOC_STREAMOFF, &type);
        close(s->fd);
    }
    for (int i = 0; i < 4; i++)
        if (s->map[i]) munmap(s->map[i], s->map_len[i]);
    pthread_mutex_destroy(&s->lock);
    free(s->raw);
    free(s->rgba);
    free(s);
}

const char* egui_cr_cam_last_error(void) { return sh_cam_err; }

#elif defined(_WIN32)
// Media Foundation webcams (the same frame-server stack every Windows
// capture app uses, via the sync IMFSourceReader): device enumeration
// through MFEnumDeviceSources, capture by a background thread pumping
// ReadSample calls into a locked latest-frame slot — the shape of the
// V4L2/AVFoundation sections above — while egui_cr_cam_frame converts
// BGRA -> RGBA in place. The frame SIZE comes from the closest native
// media type; the pixel format is always negotiated to RGB32 (the
// reader's converter chain turns NV12/YUY2/MJPEG into it). Webcams
// deliver upright frames, so only the USER rotation applies.
//
// MF loads at RUNTIME (LoadLibrary): this shim is linked into every egui
// app on Windows, and mfplat.dll is absent on N editions — an import-lib
// reference would kill all of them at process start, LoadLibrary keeps
// the camera an opt-in, honestly-reported failure instead. Same for the
// GUIDs: the SDK headers only declare them (mfuuid.lib carries the
// definitions), so the handful needed here are pinned by value.
// No runtime permission prompt: classic Win32 apps are not gated by the
// camera privacy toggle (a packaged/UWP-app concept) — like Linux.
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// windows.h may have been pulled in LEAN_AND_MEAN (no objbase.h).
#ifndef COINIT_MULTITHREADED
#define COINIT_MULTITHREADED 0x0
#endif

static char sh_cam_err[256] = "";

int egui_cr_cam_perm(void) { return 1; }
void egui_cr_cam_perm_request(void) {}

typedef HRESULT (WINAPI *PFN_CoInitializeEx)(void*, DWORD);
typedef void (WINAPI *PFN_CoUninitialize)(void);
typedef void (WINAPI *PFN_CoTaskMemFree)(void*);
typedef HRESULT (WINAPI *PFN_MFStartup)(ULONG, DWORD);
typedef HRESULT (WINAPI *PFN_MFShutdown)(void);
typedef HRESULT (WINAPI *PFN_MFCreateAttributes)(IMFAttributes**, UINT32);
typedef HRESULT (WINAPI *PFN_MFCreateMediaType)(IMFMediaType**);
typedef HRESULT (WINAPI *PFN_MFEnumDeviceSources)(IMFAttributes*,
                                                  IMFActivate***, UINT32*);
typedef HRESULT (WINAPI *PFN_MFCreateDeviceSource)(IMFAttributes*,
                                                   IMFMediaSource**);
typedef HRESULT (WINAPI *PFN_MFCreateSourceReaderFromMediaSource)(
    IMFMediaSource*, IMFAttributes*, IMFSourceReader**);

static PFN_CoInitializeEx pCoInitializeEx;
static PFN_CoUninitialize pCoUninitialize;
static PFN_CoTaskMemFree pCoTaskMemFree;
static PFN_MFStartup pMFStartup;
static PFN_MFShutdown pMFShutdown;
static PFN_MFCreateAttributes pMFCreateAttributes;
static PFN_MFCreateMediaType pMFCreateMediaType;
static PFN_MFEnumDeviceSources pMFEnumDeviceSources;
static PFN_MFCreateDeviceSource pMFCreateDeviceSource;
static PFN_MFCreateSourceReaderFromMediaSource pMFCreateSourceReader;

// GUID values pinned from the SDK headers (mfapi.h / mfidl.h).
static const GUID sh_guid_src_type =  // MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE
    {0xc60ac5fe, 0x252a, 0x478f, {0xa0, 0xef, 0xbc, 0x8f, 0xa5, 0xf7, 0xca, 0xd3}};
static const GUID sh_guid_vidcap =  // ..._SOURCE_TYPE_VIDCAP_GUID
    {0x8ac3587a, 0x4ae7, 0x42d8, {0x99, 0xe0, 0x0a, 0x60, 0x13, 0xee, 0xf9, 0x0f}};
static const GUID sh_guid_friendly =  // MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME
    {0x60d0e559, 0x52f8, 0x4fa2, {0xbb, 0xce, 0xac, 0xdb, 0x34, 0xa8, 0xec, 0x01}};
static const GUID sh_guid_symlink =  // ..._VIDCAP_SYMBOLIC_LINK (the device id)
    {0x58f0aad8, 0x22bf, 0x4f8a, {0xbb, 0x3d, 0xd2, 0xc4, 0x97, 0x8c, 0x6e, 0x2f}};
static const GUID sh_guid_frame_size =  // MF_MT_FRAME_SIZE
    {0x1652c33d, 0xd6b2, 0x4012, {0xb8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xa3, 0x7d}};
static const GUID sh_guid_subtype =  // MF_MT_SUBTYPE
    {0xf7e34c9a, 0x42e8, 0x4714, {0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5}};
static const GUID sh_guid_interlace =  // MF_MT_INTERLACE_MODE
    {0xe2724bb8, 0xe676, 0x4806, {0xb4, 0xb2, 0xa8, 0xd6, 0xef, 0xb4, 0x4c, 0xcd}};
static const GUID sh_guid_stride =  // MF_MT_DEFAULT_STRIDE
    {0x644b4e48, 0x1e02, 0x4516, {0xb0, 0xeb, 0xc0, 0x1c, 0xa9, 0xd4, 0x9a, 0xc6}};
static const GUID sh_guid_rgb32 =  // MFVideoFormat_RGB32 (D3DFMT_X8R8G8B8)
    {0x00000016, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID sh_guid_hw_xforms =  // MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS
    {0xa634a91c, 0x822b, 0x41b9, {0xa4, 0x94, 0x4d, 0xe4, 0x64, 0x36, 0x12, 0xb0}};
static const GUID sh_guid_adv_vp =  // MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSOR
    {0x0f81da2c, 0xb537, 0x4672, {0xa8, 0xb2, 0xa6, 0x81, 0xb1, 0x73, 0x07, 0xa3}};

static int sh_cam_mf_state = -1;  // -1 unprobed / 0 unavailable / 1 ready

// One-time probe: resolve every entry point or record the honest reason.
// Loaded modules stay for the process lifetime (a session's MFStartup /
// CoInitialize state may reference them; system DLLs anyway).
static int sh_cam_mf(void) {
    if (sh_cam_mf_state >= 0) return sh_cam_mf_state;
    HMODULE ole32 = LoadLibraryA("ole32.dll");
    HMODULE mfplat = ole32 ? LoadLibraryA("mfplat.dll") : NULL;
    HMODULE mf = mfplat ? LoadLibraryA("mf.dll") : NULL;
    HMODULE mfread = mfplat ? LoadLibraryA("mfreadwrite.dll") : NULL;
    if (ole32 && mfplat && mf && mfread) {
#define SH_CAM_SYM(mod, pfn, name) \
    ((*(void**)&(pfn) = (void*)GetProcAddress(mod, name)) != NULL)
        int ok =
            SH_CAM_SYM(ole32,  pCoInitializeEx,     "CoInitializeEx") &&
            SH_CAM_SYM(ole32,  pCoUninitialize,     "CoUninitialize") &&
            SH_CAM_SYM(ole32,  pCoTaskMemFree,      "CoTaskMemFree") &&
            SH_CAM_SYM(mfplat, pMFStartup,          "MFStartup") &&
            SH_CAM_SYM(mfplat, pMFShutdown,         "MFShutdown") &&
            SH_CAM_SYM(mfplat, pMFCreateAttributes, "MFCreateAttributes") &&
            SH_CAM_SYM(mfplat, pMFCreateMediaType,  "MFCreateMediaType") &&
            SH_CAM_SYM(mf,     pMFEnumDeviceSources, "MFEnumDeviceSources") &&
            SH_CAM_SYM(mf,     pMFCreateDeviceSource, "MFCreateDeviceSource") &&
            SH_CAM_SYM(mfread, pMFCreateSourceReader,
                       "MFCreateSourceReaderFromMediaSource");
#undef SH_CAM_SYM
        sh_cam_mf_state = ok;
        if (!ok)
            snprintf(sh_cam_err, sizeof sh_cam_err,
                     "Media Foundation entry points are missing");
    } else {
        sh_cam_mf_state = 0;
        snprintf(sh_cam_err, sizeof sh_cam_err,
                 "Media Foundation is not available "
                 "(Windows N — install the Media Feature Pack?)");
    }
    return sh_cam_mf_state;
}

// The availability probe behind NativeCam#available? on Windows (the
// other platforms' capture stacks are link-time facts and hardcode true).
int egui_cr_cam_available(void) { return sh_cam_mf(); }

// Device list: static slots refreshed by egui_cr_cam_devices (read right
// after it; the pointers stay valid until the next refresh). The
// symbolic-link ids run longer than POSIX paths — a wider slot.
#define SH_CAM_MAX 8
static char sh_cam_ids[SH_CAM_MAX][256];
static char sh_cam_names[SH_CAM_MAX][128];
static int sh_cam_facing[SH_CAM_MAX];

static int sh_cam_w2utf8(const wchar_t* w, char* out, int cap) {
    out[0] = 0;
    if (!w) return 0;
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, out, cap, NULL, NULL);
    if (n <= 0) { out[0] = 0; return 0; }
    out[cap - 1] = 0;
    return n - 1;
}

// COM init is per-thread: MTA, and SUCCEEDED covers S_OK/S_FALSE;
// RPC_E_CHANGED_MODE means the apartment belongs to someone else —
// proceed, but do not pair a CoUninitialize for it.
static int sh_cam_co_init(void) {
    return SUCCEEDED(pCoInitializeEx(NULL, COINIT_MULTITHREADED));
}

int egui_cr_cam_devices(void) {
    sh_cam_err[0] = 0;
    if (!sh_cam_mf()) return 0;
    int co_here = sh_cam_co_init();
    int n = 0;
    if (FAILED(pMFStartup(MF_VERSION, MFSTARTUP_NOSOCKET))) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "MFStartup failed");
        if (co_here) pCoUninitialize();
        return 0;
    }
    IMFAttributes* attrs = NULL;
    if (SUCCEEDED(pMFCreateAttributes(&attrs, 1)) && attrs) {
        attrs->lpVtbl->SetGUID(attrs, &sh_guid_src_type, &sh_guid_vidcap);
        IMFActivate** acts = NULL;
        UINT32 count = 0;
        if (SUCCEEDED(pMFEnumDeviceSources(attrs, &acts, &count)) &&
            acts && count) {
            for (UINT32 i = 0; i < count && n < SH_CAM_MAX; i++) {
                wchar_t wname[128] = L"";
                wchar_t wlink[256] = L"";
                UINT32 len = 0;
                if (FAILED(acts[i]->lpVtbl->GetString(acts[i],
                        &sh_guid_friendly, wname, 128, &len)))
                    wname[0] = 0;
                if (FAILED(acts[i]->lpVtbl->GetString(acts[i],
                        &sh_guid_symlink, wlink, 256, &len)))
                    wlink[0] = 0;
                sh_cam_w2utf8(wlink, sh_cam_ids[n], 256);
                sh_cam_w2utf8(wname, sh_cam_names[n], 128);
                sh_cam_facing[n] = 0; // desktop webcams have no facing
                n++;
            }
            for (UINT32 i = 0; i < count; i++)
                acts[i]->lpVtbl->Release(acts[i]);
            pCoTaskMemFree(acts);
        }
        attrs->lpVtbl->Release(attrs);
    } else {
        snprintf(sh_cam_err, sizeof sh_cam_err, "MFCreateAttributes failed");
    }
    pMFShutdown();
    if (co_here) pCoUninitialize();
    return n;
}
const char* egui_cr_cam_dev_id(int i) { return sh_cam_ids[i]; }
const char* egui_cr_cam_dev_name(int i) { return sh_cam_names[i]; }
int egui_cr_cam_dev_facing(int i) { return sh_cam_facing[i]; }

typedef struct {
    CRITICAL_SECTION lock;
    HANDLE th;
    volatile int running;
    int co_here;       // whether close() owes a CoUninitialize
    IMFMediaSource* source;
    IMFSourceReader* reader;
    int cap_w, cap_h, stride; // RGB32 row bytes; sign = top-down/bottom-up
    uint8_t* raw;             // latest frame copied out of its MF sample
    int raw_len;
    volatile int fresh;
    uint8_t* rgba;            // w*h*4, written by egui_cr_cam_frame
    int w, h;
    int urot;                 // user rotation (the demo's Rotate button)
} sh_cam_s;

// Capture thread: sync ReadSample blocks until the next frame (webcam
// cadence, ~16-33ms), copy it into the locked slot; exits on close
// (running = 0 + source shutdown fails the in-flight call) or an error
// (device unplugged: frame polls simply go quiet).
static DWORD WINAPI sh_cam_thread(void* arg) {
    sh_cam_s* s = (sh_cam_s*)arg;
    int co_here = sh_cam_co_init();
    while (s->running) {
        IMFSample* sample = NULL;
        DWORD stream = 0, flags = 0;
        if (FAILED(s->reader->lpVtbl->ReadSample(
                s->reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0,
                &stream, &flags, NULL, &sample)) ||
            (flags & MF_SOURCE_READERF_ERROR))
            break;
        if (sample) {
            IMFMediaBuffer* buf = NULL;
            if (SUCCEEDED(sample->lpVtbl->ConvertToContiguousBuffer(
                    sample, &buf))) {
                BYTE* p = NULL;
                DWORD len = 0;
                if (SUCCEEDED(buf->lpVtbl->Lock(buf, &p, NULL, &len)) &&
                    p && len) {
                    EnterCriticalSection(&s->lock);
                    if ((int)len > s->raw_len) {
                        uint8_t* grown = (uint8_t*)realloc(s->raw, len);
                        if (grown) { s->raw = grown; s->raw_len = (int)len; }
                    }
                    if (s->raw && (int)len <= s->raw_len) {
                        memcpy(s->raw, p, len);
                        s->fresh = 1;
                    }
                    LeaveCriticalSection(&s->lock);
                    buf->lpVtbl->Unlock(buf);
                }
                buf->lpVtbl->Release(buf);
            }
            sample->lpVtbl->Release(sample);
        }
    }
    if (co_here) pCoUninitialize();
    return 0;
}

// Subtype classifier for the format preference: video format GUIDs carry
// the FOURCC (or D3DFMT) in Data1 (DEFINE_MEDIATYPE_GUID), so the family
// is recognizable without pinning every value. Decodable = the subtypes
// the stock source-reader converter chain turns into RGB32 with no
// decoder MFT in the middle.
static int sh_cam_sub_kind(const GUID* g) {
    switch (g->Data1) {
        case 0x3231564E: return 0;  // NV12
        case 0x32595559: return 0;  // YUY2
        case 0x30323449: return 0;  // I420
        case 0x32315659: return 0;  // YV12
        case 0x00000016: return 0;  // RGB32
        case 0x00000014: return 0;  // RGB24
        case 0x47504A4D: return 1;  // MJPG (needs a decoder MFT)
        default:         return 99; // unknown — never picked
    }
}

// Closest native format to the request: among the types we can convert
// (decodable subtypes first, MJPG last — its decoder may not load in the
// default reader), score by area distance (strict < keeps the first on
// ties); then ask the reader's converter chain for RGB32 while KEEPING
// the native frame size.
static HRESULT sh_cam_pick(IMFSourceReader* reader, int want_w, int want_h) {
    IMFMediaType* best = NULL;
    long best_d = 0;
    int best_rank = 99;
    for (DWORD i = 0; i < 64; i++) {
        IMFMediaType* t = NULL;
        if (FAILED(reader->lpVtbl->GetNativeMediaType(
                reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, i, &t)))
            break; // MF_E_NO_MORE_TYPES
        GUID sub = {0};
        UINT64 fs = 0;
        int w = 0, h = 0;
        int kind = 99;
        if (SUCCEEDED(t->lpVtbl->GetGUID(t, &sh_guid_subtype, &sub)))
            kind = sh_cam_sub_kind(&sub);
        if (SUCCEEDED(t->lpVtbl->GetUINT64(t, &sh_guid_frame_size, &fs))) {
            w = (int)(fs >> 32);
            h = (int)(fs & 0xffffffffu);
        }
        if (w <= 0 || h <= 0 || kind == 99) {
            t->lpVtbl->Release(t);
            continue;
        }
        int rank = kind; // 0 decodable / 1 MJPG
        long d = labs((long)w * h - (long)want_w * want_h);
        if (!best || rank < best_rank || (rank == best_rank && d < best_d)) {
            if (best) best->lpVtbl->Release(best);
            best = t; // reference kept (released below / on the next match)
            best_rank = rank;
            best_d = d;
        } else {
            t->lpVtbl->Release(t);
        }
    }
    if (!best) return E_FAIL;
    HRESULT hr;
    IMFMediaType* mt = NULL;
    if (FAILED(hr = pMFCreateMediaType(&mt)) || !mt) {
        best->lpVtbl->Release(best);
        return hr;
    }
    if (SUCCEEDED(hr = best->lpVtbl->CopyAllItems(best, (IMFAttributes*)mt)) &&
        SUCCEEDED(hr = mt->lpVtbl->SetGUID(mt, &sh_guid_subtype, &sh_guid_rgb32)) &&
        SUCCEEDED(hr = mt->lpVtbl->SetUINT32(mt, &sh_guid_interlace,
                                             MFVideoInterlace_Progressive)))
        hr = reader->lpVtbl->SetCurrentMediaType(
            reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, NULL, mt);
    best->lpVtbl->Release(best);
    mt->lpVtbl->Release(mt);
    return hr;
}

void* egui_cr_cam_open(const char* devid, int w, int h) {
    sh_cam_err[0] = 0;
    if (!sh_cam_mf()) return NULL;
    char sym[256];
    if (devid && devid[0]) {
        strncpy(sym, devid, sizeof sym - 1);
        sym[sizeof sym - 1] = 0;
    } else {
        int n = egui_cr_cam_devices();
        if (n == 0) {
            if (!sh_cam_err[0])
                snprintf(sh_cam_err, sizeof sh_cam_err, "no camera device");
            return NULL;
        }
        strncpy(sym, sh_cam_ids[0], sizeof sym - 1);
        sym[sizeof sym - 1] = 0;
    }
    if (w <= 0) w = 1280;
    if (h <= 0) h = 720;
    wchar_t wsym[256];
    if (MultiByteToWideChar(CP_UTF8, 0, sym, -1, wsym, 256) <= 0) {
        snprintf(sh_cam_err, sizeof sh_cam_err, "bad device id");
        return NULL;
    }

    int co_here = sh_cam_co_init();
    void* result = NULL;
    IMFAttributes* attrs = NULL;
    IMFMediaSource* source = NULL;
    IMFSourceReader* reader = NULL;
    do {
        if (FAILED(pMFStartup(MF_VERSION, MFSTARTUP_NOSOCKET))) {
            snprintf(sh_cam_err, sizeof sh_cam_err, "MFStartup failed");
            break;
        }
        if (FAILED(pMFCreateAttributes(&attrs, 2)) || !attrs ||
            FAILED(attrs->lpVtbl->SetGUID(attrs, &sh_guid_src_type,
                                          &sh_guid_vidcap)) ||
            FAILED(attrs->lpVtbl->SetString(attrs, &sh_guid_symlink, wsym)) ||
            FAILED(pMFCreateDeviceSource(attrs, &source)) || !source) {
            snprintf(sh_cam_err, sizeof sh_cam_err,
                     "open %s: MFCreateDeviceSource failed", sym);
            break;
        }
        // Reader attributes: hardware transforms let async/hardware decoder
        // MFTs (MJPEG among them) join the chain, advanced video processing
        // allows the full YUV->RGB negotiation below.
        IMFAttributes* rattrs = NULL;
        if (FAILED(pMFCreateAttributes(&rattrs, 2)) || !rattrs ||
            FAILED(rattrs->lpVtbl->SetUINT32(rattrs, &sh_guid_hw_xforms, 1)) ||
            FAILED(rattrs->lpVtbl->SetUINT32(rattrs, &sh_guid_adv_vp, 1)) ||
            FAILED(pMFCreateSourceReader(source, rattrs, &reader)) || !reader) {
            snprintf(sh_cam_err, sizeof sh_cam_err,
                     "create source reader failed");
            if (rattrs) rattrs->lpVtbl->Release(rattrs);
            break;
        }
        rattrs->lpVtbl->Release(rattrs);
        HRESULT phr = sh_cam_pick(reader, w, h);
        if (FAILED(phr)) {
            snprintf(sh_cam_err, sizeof sh_cam_err,
                     "%s: RGB32 negotiation failed (hr=0x%08lX)", sym,
                     (unsigned long)phr);
            break;
        }
        sh_cam_s* s = (sh_cam_s*)calloc(1, sizeof *s);
        if (!s) break;
        InitializeCriticalSection(&s->lock); // before anything below can fail
        s->co_here = co_here;
        s->source = source;
        s->reader = reader;
        s->cap_w = w;
        s->cap_h = h;
        s->stride = w * 4;
        // The actual negotiation result: frame size (the native pick wins
        // over the hint) and the converter's row stride.
        IMFMediaType* cur = NULL;
        if (SUCCEEDED(reader->lpVtbl->GetCurrentMediaType(
                reader, MF_SOURCE_READER_FIRST_VIDEO_STREAM, &cur)) && cur) {
            UINT64 fs = 0;
            UINT32 stride = 0;
            if (SUCCEEDED(cur->lpVtbl->GetUINT64(cur, &sh_guid_frame_size,
                                                 &fs))) {
                s->cap_w = (int)(fs >> 32);
                s->cap_h = (int)(fs & 0xffffffffu);
            }
            if (SUCCEEDED(cur->lpVtbl->GetUINT32(cur, &sh_guid_stride,
                                                 &stride)))
                s->stride = (int)stride; // may be negative (bottom-up)
            cur->lpVtbl->Release(cur);
        }
        int stride_abs = s->stride < 0 ? -s->stride : s->stride;
        s->raw = (uint8_t*)malloc((size_t)stride_abs * (size_t)s->cap_h);
        if (!s->raw) {
            snprintf(sh_cam_err, sizeof sh_cam_err, "out of memory");
            DeleteCriticalSection(&s->lock);
            free(s);
            break;
        }
        s->running = 1;
        s->th = CreateThread(NULL, 0, sh_cam_thread, s, 0, NULL);
        if (!s->th) {
            snprintf(sh_cam_err, sizeof sh_cam_err, "capture thread failed");
            free(s->raw);
            DeleteCriticalSection(&s->lock);
            free(s);
            break;
        }
        result = s; // source/reader/COM+MF pairing now owned by the session
    } while (0);
    if (attrs) attrs->lpVtbl->Release(attrs);
    if (!result) {
        if (reader) reader->lpVtbl->Release(reader);
        if (source) {
            source->lpVtbl->Shutdown(source);
            source->lpVtbl->Release(source);
        }
        pMFShutdown();
        if (co_here) pCoUninitialize();
    }
    return result;
}

static int sh_cam_clip(int v) { return v < 0 ? 0 : (v > 255 ? 255 : v); }

int egui_cr_cam_frame(void* sp, const uint8_t** out, int* w, int* h) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s || !s->raw) return 0;
    int got = 0;
    EnterCriticalSection(&s->lock);
    if (s->fresh) {
        s->fresh = 0; // one poll per frame
        const int cw = s->cap_w, ch = s->cap_h;
        const int st = s->stride < 0 ? -s->stride : s->stride;
        const int rot = ((s->urot % 360) + 360) % 360;
        const int ow = (rot == 90 || rot == 270) ? ch : cw;
        const int oh = (rot == 90 || rot == 270) ? cw : ch;
        if (cw > 0 && ch > 0 && (size_t)st * ch <= (size_t)s->raw_len) {
            if (ow != s->w || oh != s->h) {
                free(s->rgba);
                s->rgba = (uint8_t*)malloc((size_t)ow * oh * 4);
                s->w = ow; s->h = oh;
            }
            if (s->rgba) {
                for (int y = 0; y < ch; y++) {
                    // bottom-up RGB rows arrive flipped in memory
                    const int sy = s->stride < 0 ? ch - 1 - y : y;
                    const uint8_t* row = s->raw + (size_t)sy * st;
                    for (int x = 0; x < cw; x++) {
                        const uint8_t* p = row + (size_t)x * 4;
                        uint8_t px[4]; // BGRA -> RGBA
                        px[0] = p[2]; px[1] = p[1]; px[2] = p[0];
                        px[3] = 255;
                        int ox, oy; // where (x,y) lands after the rotation
                        switch (rot) {
                            case 90:  ox = ch - 1 - y; oy = x;          break;
                            case 180: ox = cw - 1 - x; oy = ch - 1 - y; break;
                            case 270: ox = y;          oy = cw - 1 - x; break;
                            default:  ox = x;          oy = y;          break;
                        }
                        uint8_t* o = s->rgba + ((size_t)oy * ow + ox) * 4;
                        o[0] = px[0]; o[1] = px[1]; o[2] = px[2]; o[3] = px[3];
                    }
                }
                *out = s->rgba; *w = ow; *h = oh;
                got = 1;
            }
        }
    }
    LeaveCriticalSection(&s->lock);
    return got;
}

// UI rotation on top of the (already upright) webcam frame, 90° steps.
void egui_cr_cam_set_rotation(void* sp, int deg) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    int d = deg % 360;
    if (d < 0) d += 360;
    s->urot = d;
}

// Photo/Video mode is an Android camera2 concept; webcams have no such
// switch — a no-op so the uniform C API links.
void egui_cr_cam_set_mode(void* sp, int video) {
    (void)sp; (void)video;
}

void egui_cr_cam_close(void* sp) {
    sh_cam_s* s = (sh_cam_s*)sp;
    if (!s) return;
    s->running = 0;
    // Healthy stop: the loop exits at the next frame boundary (~16-33ms).
    // NEVER call IMFMediaSource::Shutdown while the capture thread may be
    // inside ReadSample — Shutdown tears the event generator out from
    // under the in-flight call, the sync ReadSample then never returns,
    // and the UI thread hangs forever in the join below.
    if (s->th && WaitForSingleObject(s->th, 1000) == WAIT_OBJECT_0) {
        CloseHandle(s->th);
        s->th = NULL;
    }
    if (s->th) {
        // Wedged inside ReadSample (device stopped delivering): Flush is
        // the documented way to cancel a pending synchronous call.
        s->reader->lpVtbl->Flush(s->reader, MF_SOURCE_READER_ALL_STREAMS);
        if (WaitForSingleObject(s->th, 1000) == WAIT_OBJECT_0) {
            CloseHandle(s->th);
            s->th = NULL;
        }
    }
    if (s->th) {
        // Still stuck: abandon the session (objects, thread, COM and MF
        // state stay alive) rather than hang the UI thread — a bounded
        // leak on a wedged device beats a frozen window.
        snprintf(sh_cam_err, sizeof sh_cam_err,
                 "camera stop timed out — session abandoned");
        return;
    }
    s->reader->lpVtbl->Release(s->reader);
    s->source->lpVtbl->Shutdown(s->source);
    s->source->lpVtbl->Release(s->source);
    DeleteCriticalSection(&s->lock);
    free(s->raw);
    free(s->rgba);
    pMFShutdown();
    if (s->co_here) pCoUninitialize();
    free(s);
}

const char* egui_cr_cam_last_error(void) { return sh_cam_err; }
#endif // camera capture

// ===========================================================================
// Microphone permission (src/egui/voice_recorder.cr — the VoiceRecorder
// seam's permission gate; capture itself is miniaudio's job, so this is
// all the shim contributes). Same shape as the camera section: TCC on
// macOS, JNI to the activity's static helpers on Android, and "granted"
// stubs where desktop sound stacks ask no question.
#if defined(__APPLE__) && !defined(SH_IOS)
#import <AVFoundation/AVFoundation.h>
#include <stdio.h>

// Same TCC story as the camera: a bare executable is never asked, the
// OS just refuses — the prompt (and NSMicrophoneUsageDescription) only
// exists for .app bundles.
static int sh_mic_bundled(void) {
    NSBundle* b = [NSBundle mainBundle];
    return [[b bundlePath] hasSuffix:@".app"] &&
           [b objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"] != nil;
}

// 1 granted / 0 not determined yet / -1 denied (macOS TCC).
int egui_cr_mic_perm(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusAuthorized: return 1;
        case AVAuthorizationStatusNotDetermined: return 0;
        default: return -1;
    }
}

void egui_cr_mic_perm_request(void) {
    if (!sh_mic_bundled()) {
        fprintf(stderr, "egui_cr: no .app bundle: macOS shows the mic "
                        "dialog only for bundled apps (scripts/make_voice_app.sh)\n");
        return;
    }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
        completionHandler:^(BOOL granted) { (void)granted; }];
}

#elif defined(__ANDROID__)
// 1 granted / 0 not granted (the JNI helper only answers the binary
// question — not-asked and denied look the same, see the camera note).
int egui_cr_mic_perm(void) {
    // Runs on the JNI worker — see egui_cr_cam_perm above.
    sh_perm_t j = { 1, -1 };
    sh_jni_run(sh_perm_run, &j);
    return j.r;
}

void egui_cr_mic_perm_request(void) {
    // Runs on the JNI worker — see egui_cr_cam_perm_request above.
    sh_perm_req_t j = { 1 };
    sh_jni_run(sh_perm_req_run, &j);
}

#else
// Linux/Windows/BSD: ALSA/Pulse/WASAPI capture needs no runtime prompt.
// iOS falls through here too, but its backend is not compiled in (the
// core's default "not implemented" implementation is the answer there).
int egui_cr_mic_perm(void) { return 1; }
void egui_cr_mic_perm_request(void) {}
#endif // mic permission

// ===========================================================================
// Desktop system ports: WakeLock (keep the display on) + Badge (dock
// badge count) — the system_ports/{wake_lock,badge}.cr native side.
// Android/iOS implement theirs through the JNI/ObjC sections above.
#if defined(__APPLE__) && !defined(SH_IOS)
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/IOReturn.h>

static IOPMAssertionID sh_pm_assertion = 0;

// A display-sleep prevention assertion named with the app's reason;
// idempotent — a second acquire while held just returns true.
int egui_cr_wakelock_acquire(const char* reason) {
    if (sh_pm_assertion) return 1;
    IOPMAssertionID id = 0;
    CFStringRef cf_reason = CFStringCreateWithCString(
        NULL, reason ? reason : "egui-cr app",
        kCFStringEncodingUTF8);
    IOReturn r = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep,
        kIOPMAssertionLevelOn, cf_reason, &id);
    if (cf_reason) CFRelease(cf_reason);
    if (r != kIOReturnSuccess) return 0;
    sh_pm_assertion = id;
    return 1;
}

void egui_cr_wakelock_release(void) {
    if (!sh_pm_assertion) return;
    IOPMAssertionRelease(sh_pm_assertion);
    sh_pm_assertion = 0;
}

// Dock tile badge: count > 0 shows the number, 0 clears the label.
void egui_cr_badge_set(int count) {
    NSDockTile* tile = [[NSApplication sharedApplication] dockTile];
    if (count > 0) {
        NSString* label = [NSString stringWithFormat:@"%d", count];
        [tile setBadgeLabel:label];
    } else {
        [tile setBadgeLabel:nil];
    }
}

int egui_cr_badge_supported(void) { return 1; }

#elif defined(_WIN32)

// COM + the taskbar umbrella for the badge below (LEAN_AND_MEAN keeps
// them out of windows.h; mingw ships the pre-split shobjidl.h, MSVC
// the _core one — same pair as the file-dialog section).
#ifndef __MINGW32__
#include <shobjidl_core.h>
#else
#include <shobjidl.h>
#endif
#include <objbase.h>

// ES_CONTINUOUS must be set both to arm and to clear the state.
int egui_cr_wakelock_acquire(const char* reason) {
    (void)reason;
    EXECUTION_STATE s = SetThreadExecutionState(
        ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);
    return s != 0;
}

void egui_cr_wakelock_release(void) {
    SetThreadExecutionState(ES_CONTINUOUS);
}

// Badge: the taskbar button overlay (ITaskbarList3::SetOverlayIcon,
// Win7+). Windows draws whatever HICON it is handed — the count is
// rendered onto a small icon here: a red disc with white digits, GDI
// on a 32-bpp DIB. GDI cannot write the alpha byte, so the badge
// palette deliberately avoids pure black: untouched pixels (the
// background fill) stay alpha 0, everything GDI painted goes opaque
// in the scan below. GUIDs pinned by value (uuid.lib is not on the
// linker line — same as the file-dialog section above).
static const CLSID sh_CLSID_TaskbarList =
    {0x56FDF344,0xFD6D,0x11d0,{0x95,0x8A,0x00,0x60,0x97,0xC9,0xA0,0x90}};
static const IID sh_IID_ITaskbarList3 =
    {0xEA1AFB91,0x9E28,0x4B86,{0x90,0xE9,0x9E,0x9F,0x8A,0x5E,0xEF,0xAF}};

static HICON sh_badge_hicon = NULL; // retained — SetOverlayIcon reads it
static int sh_badge_count = -1;     // last applied count, -1 = none yet

static HICON sh_badge_render(int count) {
    int w = GetSystemMetrics(SM_CXSMICON);
    int h = GetSystemMetrics(SM_CYSMICON);
    if (w < 8) w = 16;
    if (h < 8) h = 16;
    BITMAPINFO bi;
    memset(&bi, 0, sizeof(bi));
    bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth = w;
    bi.bmiHeader.biHeight = -h; // top-down rows
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;
    void* bits = NULL;
    HDC sdc = GetDC(NULL);
    HBITMAP color = CreateDIBSection(sdc, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
    HDC dc = color ? CreateCompatibleDC(sdc) : NULL;
    ReleaseDC(NULL, sdc);
    if (!dc) { if (color) DeleteObject(color); return NULL; }
    HGDIOBJ old_bmp = SelectObject(dc, color);
    RECT rc = {0, 0, w, h};
    FillRect(dc, &rc, (HBRUSH)GetStockObject(BLACK_BRUSH));
    // Disc over the full square; NULL_PEN so no outline eats the pixels.
    HBRUSH disc = CreateSolidBrush(RGB(196, 43, 28)); // the Win11 badge red
    HGDIOBJ old_brush = SelectObject(dc, disc);
    HGDIOBJ old_pen = SelectObject(dc, GetStockObject(NULL_PEN));
    Ellipse(dc, 0, 0, w + 1, h + 1);
    wchar_t txt[8];
    wsprintfW(txt, count > 99 ? L"99+" : L"%d", count);
    int fh = -(h * (lstrlenW(txt) > 2 ? 5 : 8) / 12); // shrink for 3 glyphs
    HFONT font = CreateFontW(fh, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
                             DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                             CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
                             DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
    HGDIOBJ old_font = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    DrawTextW(dc, txt, -1, &rc,
              DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    SelectObject(dc, old_font);
    SelectObject(dc, old_brush);
    SelectObject(dc, old_pen);
    SelectObject(dc, old_bmp);
    DeleteObject(font);
    DeleteObject(disc);
    DeleteDC(dc);
    // Alpha pass: pure black = untouched background → transparent.
    DWORD* px = (DWORD*)bits;
    for (int i = 0; i < w * h; i++)
        if (px[i] & 0x00FFFFFF) px[i] |= 0xFF000000;
    HBITMAP mask = CreateBitmap(w, h, 1, 1, NULL);
    ICONINFO ii;
    memset(&ii, 0, sizeof(ii));
    ii.fIcon = TRUE;
    ii.hbmColor = color;
    ii.hbmMask = mask;
    HICON icon = CreateIconIndirect(&ii);
    DeleteObject(color);
    DeleteObject(mask);
    return icon;
}

void egui_cr_badge_set(int count) {
    if (count == sh_badge_count) return; // idempotent like the macOS port
    HWND hwnd = (HWND)sapp_win32_get_hwnd();
    if (!hwnd) return; // no window yet — nothing to overlay onto
    HRESULT hr_init = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(hr_init) && hr_init != RPC_E_CHANGED_MODE) return;
    ITaskbarList3* tbl = NULL;
    if (FAILED(CoCreateInstance(&sh_CLSID_TaskbarList, NULL,
                                CLSCTX_INPROC_SERVER, &sh_IID_ITaskbarList3,
                                (void**)&tbl)) || !tbl)
        return;
    HICON icon = NULL;
    if (count > 0) {
        icon = sh_badge_render(count);
        if (!icon) { tbl->lpVtbl->Release(tbl); return; }
    }
    tbl->lpVtbl->SetOverlayIcon(tbl, hwnd, icon,
                                count > 0 ? L"Notifications" : L"");
    tbl->lpVtbl->Release(tbl);
    if (sh_badge_hicon) DestroyIcon(sh_badge_hicon);
    sh_badge_hicon = icon; // stay alive — explorer may re-read the handle
    sh_badge_count = count <= 0 ? 0 : count;
}

int egui_cr_badge_supported(void) { return 1; }

#else

// Linux/BSD: WakeLock falls back to a session-bus call from Crystal
// (WakeLock port); the shim side is a no-op.
int egui_cr_wakelock_acquire(const char* reason) { (void)reason; return 0; }
void egui_cr_wakelock_release(void) {}
void egui_cr_badge_set(int count) { (void)count; }
int egui_cr_badge_supported(void) { return 0; }

#endif // desktop system ports
