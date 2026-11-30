// egui.cr webview shim — the WKWebView half of the OPT-IN WebView
// widget (src/egui/driver/webview.cr). Archived into its own
// libegui_cr_webview.a: apps that never require "egui/driver/webview"
// link no WebKit symbols at all (the egui_cr_pty split applied to a
// browser view).
//
// The widget owns an egui-side rect; every frame the driver converts
// it to window POINTS (top-left origin) and calls egui_cr_wv_place,
// which flips Y into AppKit's bottom-left contentView space and sets
// the WKWebView frame. The webview is a plain subview of the window's
// contentView — the OS composites it OVER everything egui draws, so
// nothing egui-side can cover it (the native-embedding z-order
// contract, see the widget header).
//
// THREADING: the macOS loop is inverted (run_detached_mac in
// driver/sokol.cr) — update code runs on a worker while main is
// parked in AppKit. Every entry point below therefore marshals onto
// the main queue (inline when already on main); AppKit objects are
// never touched off-main. The shared per-instance snapshot
// (url/title/loading/progress/back/forward + the desired placement)
// is a plain C struct under a pthread mutex: written by the frame
// thread, read on main; filled from KVO on main, polled from the
// frame thread by egui_cr_wv_state. KVO changes also ring the wake
// callback (egui_cr_wake_main, passed in as a function pointer by
// the Crystal driver — no sokol symbol is referenced here, so this
// archive has no link-order coupling with libegui_cr_sokol.a).
//
// The window comes from [NSApp mainWindow] and attachment is LAZY:
// before the window exists (app construction, headless runs) every
// call is remembered and the first call with a live window creates
// the WKWebView, applies the pending placement and loads nothing
// (the driver loads content after creation, so ordering is kept by
// the main queue's FIFO).

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// -- per-instance state --------------------------------------------------

#define EGUI_WV_URL_CAP 2048
#define EGUI_WV_TITLE_CAP 512

typedef struct {
    pthread_mutex_t mu;
    // KVO-fed snapshot (written on main, polled from the frame thread)
    int loading, can_back, can_forward;
    double progress;
    char url[EGUI_WV_URL_CAP];
    char title[EGUI_WV_TITLE_CAP];
    // Placement the frame thread WANTS (window points, top-left
    // origin). Written by egui_cr_wv_place (frame thread), applied on
    // main by wv_apply, which mirrors what it applied into a*.
    float px, py, pw, ph;
    int pvisible;
    // Placement main actually applied (main thread only; under mu so
    // the dedupe read/write never races the frame thread).
    float ax, ay, aw, ah;
    int avisible;
    // Set by destroy; every entry point bails out once dead.
    int dead;
} wv_state_t;

typedef struct {
    // Owned by its superview (contentView); the field is
    // __unsafe_unretained because ARC forbids strong object pointers
    // in C structs. Touched on main ONLY; nil-ed in destroy right
    // after removeFromSuperview.
    __unsafe_unretained WKWebView* wk;
    // The last loadHTMLString payload (strdup'd; main thread only) —
    // WKWebView's own -reload cannot replay a string load: the
    // navigation was "about:blank", so reload re-issues the BLANK
    // page and the content vanishes (WebKit's long-standing
    // loadHTMLString/reload bug). #egui_cr_wv_reload re-runs the
    // saved string instead.
    char* last_html;
    char* last_base;
    wv_state_t st;
} wv_t;

// Driver wake (egui_cr_wake_main via a Crystal proc — keeps this
// archive free of sokol symbols). Set once at driver require time.
static void (*g_wv_wake)(void) = NULL;

// Associated-object key for the observer (retained by the WKWebView).
static char g_wv_obs_key;

static void wv_copy_str(char* dst, size_t cap, NSString* s) {
    if (!s || ![s respondsToSelector:@selector(UTF8String)]) {
        dst[0] = 0;
        return;
    }
    const char* u = [s UTF8String];
    if (!u) {
        dst[0] = 0;
        return;
    }
    strncpy(dst, u, cap - 1);
    dst[cap - 1] = 0;
}

// -- KVO observer: WKWebView → the C snapshot ----------------------------
//
// WKWebView KVOs loading/estimatedProgress/title/URL/canGoBack/
// canGoForward on the main thread — exactly the state the widget
// polls per frame, without touching AppKit off-main.
@interface EguiWVObs : NSObject
@property (assign) wv_t* owner;
@end

@implementation EguiWVObs
- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)obj
                        change:(NSDictionary<NSKeyValueChangeKey, id>*)change
                       context:(void*)context {
    (void)obj;
    (void)context;
    wv_state_t* st = &self.owner->st;
    pthread_mutex_lock(&st->mu);
    if ([keyPath isEqualToString:@"loading"]) {
        st->loading = [change[NSKeyValueChangeNewKey] boolValue] ? 1 : 0;
    } else if ([keyPath isEqualToString:@"estimatedProgress"]) {
        st->progress = [change[NSKeyValueChangeNewKey] doubleValue];
    } else if ([keyPath isEqualToString:@"title"]) {
        wv_copy_str(st->title, sizeof st->title, change[NSKeyValueChangeNewKey]);
    } else if ([keyPath isEqualToString:@"URL"]) {
        wv_copy_str(st->url, sizeof st->url, change[NSKeyValueChangeNewKey]);
    } else if ([keyPath isEqualToString:@"canGoBack"]) {
        st->can_back = [change[NSKeyValueChangeNewKey] boolValue] ? 1 : 0;
    } else if ([keyPath isEqualToString:@"canGoForward"]) {
        st->can_forward = [change[NSKeyValueChangeNewKey] boolValue] ? 1 : 0;
    }
    pthread_mutex_unlock(&st->mu);
    // A finished load (or a title landing after it) must repaint on
    // its own — without this wake the new pixels sit invisible until
    // the next mouse move (the classic on-demand-repaint trap).
    if (g_wv_wake) g_wv_wake();
}
@end

// -- main-thread plumbing -------------------------------------------------

static void wv_on_main(dispatch_block_t blk) {
    if ([NSThread isMainThread]) {
        blk();
        return;
    }
    dispatch_async(dispatch_get_main_queue(), blk);
}

// Create the WKWebView (once, when a window exists) and add it to the
// window's contentView. The observer is retained by the webview via
// an associated object — its lifetime is the webview's.
static void wv_attach(wv_t* wv) {
    if (wv->wk) return;
    NSWindow* win = [NSApp mainWindow];
    if (!win || !win.contentView) return;
    WKWebView* wk = [[WKWebView alloc] initWithFrame:NSZeroRect];
    [wk setAllowsBackForwardNavigationGestures:YES];
    EguiWVObs* obs = [[EguiWVObs alloc] init];
    obs.owner = wv;
    objc_setAssociatedObject(wk, &g_wv_obs_key, obs,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (NSString* key in @[@"loading", @"estimatedProgress", @"title",
                            @"URL", @"canGoBack", @"canGoForward"]) {
        [wk addObserver:obs forKeyPath:key
                options:NSKeyValueObservingOptionNew context:NULL];
    }
    [win.contentView addSubview:wk];
    wv->wk = wk;
    // The just-created view sits at NSZeroRect hidden until the first
    // apply — never let a zero frame flash one frame early.
    [wk setHidden:YES];
}

// Apply the desired placement (px…, main only). Dedupes against the
// last APPLIED rect so an unchanged per-frame place() costs one
// mutex pass, no AppKit churn.
static void wv_apply(wv_t* wv) {
    WKWebView* wk = wv->wk;
    if (!wk) return;
    NSView* cv = [[NSApp mainWindow] contentView];
    if (!cv) return;
    // The window can change (app re-activation edge); keep the view
    // in the current content view.
    if (wk.superview != cv) [cv addSubview:wk];
    wv_state_t* st = &wv->st;
    pthread_mutex_lock(&st->mu);
    float x = st->px, y = st->py, w = st->pw, h = st->ph;
    int visible = st->pvisible;
    BOOL same = st->ax == x && st->ay == y && st->aw == w && st->ah == h &&
                st->avisible == visible;
    if (!same) {
        st->ax = x; st->ay = y; st->aw = w; st->ah = h;
        st->avisible = visible;
    }
    pthread_mutex_unlock(&st->mu);
    if (same) return;
    // egui is top-left origin, AppKit's contentView bottom-left.
    NSRect f = NSMakeRect(x, (float)cv.bounds.size.height - y - h, w, h);
    [wk setFrame:f];
    [wk setHidden:!visible];
}

// -- C ABI ----------------------------------------------------------------

void* egui_cr_wv_create(void) {
    wv_t* wv = (wv_t*)calloc(1, sizeof(wv_t));
    if (!wv) return NULL;
    pthread_mutex_init(&wv->st.mu, NULL);
    return wv;
}

void egui_cr_wv_set_wake(void (*fn)(void)) {
    g_wv_wake = fn;
}

void egui_cr_wv_place(void* h, float x, float y, float w, float hh,
                      int visible) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    pthread_mutex_lock(&st->mu);
    if (st->dead) {
        pthread_mutex_unlock(&st->mu);
        return;
    }
    st->px = x; st->py = y; st->pw = w; st->ph = hh;
    st->pvisible = visible ? 1 : 0;
    pthread_mutex_unlock(&st->mu);
    wv_on_main(^{
        if (st->dead) return;
        wv_attach(wv);
        wv_apply(wv);
    });
}

void egui_cr_wv_load_html(void* h, const char* html, const char* base_url) {
    wv_t* wv = (wv_t*)h;
    if (!wv || !html) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    // Remember the payload on main (FIFO with the load below) so a
    // later reload can replay it — WebKit's reload cannot.
    char* html_copy = strdup(html);
    char* base_copy = base_url ? strdup(base_url) : NULL;
    NSString* html_s = [NSString stringWithUTF8String:html];
    NSURL* base = base_url ? [NSURL URLWithString:
                                [NSString stringWithUTF8String:base_url]] : nil;
    wv_on_main(^{
        if (st->dead) {
            free(html_copy);
            free(base_copy);
            return;
        }
        free(wv->last_html);
        free(wv->last_base);
        wv->last_html = html_copy;
        wv->last_base = base_copy;
        wv_attach(wv);
        if (wv->wk) [wv->wk loadHTMLString:html_s baseURL:base];
    });
}

void egui_cr_wv_load_url(void* h, const char* url) {
    wv_t* wv = (wv_t*)h;
    if (!wv || !url) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    NSURL* u = [NSURL URLWithString:[NSString stringWithUTF8String:url]];
    if (!u) return;
    NSURLRequest* req = [NSURLRequest requestWithURL:u];
    wv_on_main(^{
        if (st->dead) return;
        // A URL navigation replaces the string page — its saved
        // payload must not hijack a later reload.
        free(wv->last_html);
        free(wv->last_base);
        wv->last_html = NULL;
        wv->last_base = NULL;
        wv_attach(wv);
        if (wv->wk) [wv->wk loadRequest:req];
    });
}

void egui_cr_wv_eval(void* h, const char* js) {
    wv_t* wv = (wv_t*)h;
    if (!wv || !js) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    NSString* js_s = [NSString stringWithUTF8String:js];
    wv_on_main(^{
        if (st->dead) return;
        if (wv->wk) {
            [wv->wk evaluateJavaScript:js_s completionHandler:nil];
        }
    });
}

// Reload. A page loaded by URL: the plain WebKit reload (in-page
// navigations land here too — the current URL is the real one). A
// page loaded from a STRING: WebKit's reload re-issues its blank
// about:blank navigation and wipes the content, so the saved payload
// is replayed instead. Clicking a link away from the string page
// leaves a real current URL — the branch picks WebKit's reload there.
void egui_cr_wv_reload(void* h) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    wv_on_main(^{
        if (st->dead) return;
        WKWebView* wk = wv->wk;
        if (!wk) return;
        NSURL* cur = [wk URL];
        BOOL blank = !cur || [[cur absoluteString] isEqualToString:@"about:blank"];
        if (wv->last_html && blank) {
            NSString* html = [NSString stringWithUTF8String:wv->last_html];
            NSURL* base = wv->last_base ? [NSURL URLWithString:
                [NSString stringWithUTF8String:wv->last_base]] : nil;
            [wk loadHTMLString:html baseURL:base];
        } else {
            [wk reload];
        }
    });
}

void egui_cr_wv_back(void* h) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    wv_on_main(^{
        if (st->dead) return;
        if (wv->wk) [wv->wk goBack];
    });
}

void egui_cr_wv_forward(void* h) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    wv_on_main(^{
        if (st->dead) return;
        if (wv->wk) [wv->wk goForward];
    });
}

// Hand the keyboard to the page: click-to-focus works natively (the
// webview is a real NSView in the responder chain), this is the
// programmatic path for apps that focus it from their own UI.
void egui_cr_wv_focus(void* h) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    if (st->dead) return;
    wv_on_main(^{
        if (st->dead) return;
        if (wv->wk) {
            NSWindow* win = [NSApp mainWindow];
            if (win) [win makeFirstResponder:wv->wk];
        }
    });
}

// Snapshot poll (frame thread). url/title buffers are caller-provided;
// caps are the buffer sizes. Always NUL-terminated.
void egui_cr_wv_state(void* h, int* loading, double* progress,
                      char* url, int url_cap, char* title, int title_cap,
                      int* can_back, int* can_forward) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    pthread_mutex_lock(&st->mu);
    *loading = st->loading;
    *progress = st->progress;
    *can_back = st->can_back;
    *can_forward = st->can_forward;
    if (url && url_cap > 0) {
        strncpy(url, st->url, (size_t)url_cap - 1);
        url[url_cap - 1] = 0;
    }
    if (title && title_cap > 0) {
        strncpy(title, st->title, (size_t)title_cap - 1);
        title[title_cap - 1] = 0;
    }
    pthread_mutex_unlock(&st->mu);
}

// Exactly-once teardown: marks dead (later entry points become no-ops),
// then on main removes the observer + the view and frees the instance.
// A concurrent state()/place() holding the mutex completes first; the
// destroy block re-checks dead under the mutex before free.
void egui_cr_wv_destroy(void* h) {
    wv_t* wv = (wv_t*)h;
    if (!wv) return;
    wv_state_t* st = &wv->st;
    pthread_mutex_lock(&st->mu);
    if (st->dead) {
        pthread_mutex_unlock(&st->mu);
        return;
    }
    st->dead = 1;
    pthread_mutex_unlock(&st->mu);
    wv_on_main(^{
        WKWebView* wk = wv->wk;
        if (wk) {
            EguiWVObs* obs = objc_getAssociatedObject(wk, &g_wv_obs_key);
            if (obs) {
                for (NSString* key in @[@"loading", @"estimatedProgress",
                                        @"title", @"URL", @"canGoBack",
                                        @"canGoForward"]) {
                    [wk removeObserver:obs forKeyPath:key context:NULL];
                }
            }
            [wk removeFromSuperview];
            wv->wk = nil;
        }
        free(wv->last_html);
        free(wv->last_base);
        pthread_mutex_lock(&st->mu);
        pthread_mutex_unlock(&st->mu); // barrier: in-flight pollers are out
        pthread_mutex_destroy(&st->mu);
        free(wv);
    });
}
