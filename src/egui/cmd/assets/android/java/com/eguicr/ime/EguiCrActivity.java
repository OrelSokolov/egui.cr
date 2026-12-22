// egui-cr Android IME bridge (ANDROID_SUPPORT_PLAN.md, phase 5).
//
// NativeActivity has no InputConnection, so the system keyboard falls back
// to "raw key events" — no autocorrect, no composing preview, no non-Latin
// layouts. This activity subclass attaches a zero-size editor view whose
// InputConnection forwards IME text ops to the native shim (SDL's approach):
//
//   commitText / setComposingText / deleteSurroundingText / performEditorAction
//     → Java_..._native* (src/c_extensions/sokol_shim.c, mutex-queued — the callbacks
//       arrive on the Java UI thread and must not touch Crystal) → drained
//       by Sokol#on_frame on sokol's loop thread → Egui::Event.
//
// The activity still loads the pure-native .so via the standard
// android.app.lib_name meta-data; sokol's ANativeActivity_onCreate is
// inherited untouched. Built to classes.dex with javac+d8 (see
// tmp/android/build_apk.sh).
package com.eguicr.ime;

import android.app.AlertDialog;
import android.app.DownloadManager;
import android.app.NativeActivity;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.database.Cursor;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.net.wifi.WifiManager;
import android.provider.DocumentsContract;
import android.os.Build;
import android.content.res.Configuration;
import android.graphics.Insets;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.VibrationEffect;
import android.os.Vibrator;
import android.os.VibratorManager;
import android.text.InputType;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;
import android.widget.Toast;
import android.provider.OpenableColumns;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

public class EguiCrActivity extends NativeActivity {
    static EguiCrActivity instance;
    private DummyEdit edit;

    // Editor-state mirror: the focused egui-cr field's text + selection,
    // pushed from native (egui_cr_android_ime_set_editor) whenever it
    // changes. Native editors keep the IME informed this way
    // (imm.updateSelection + real getText*Cursor answers) — Gboard's
    // hold-to-delete stalls without it. Offsets are UTF-16 (Java string
    // indexes). Volatile: written from the native thread, read from the
    // UI thread.
    static volatile String editorText = "";
    static volatile int editorSelStart = 0, editorSelEnd = 0;

    // Haptics (SystemPorts::Haptics): style 0 light / 1 medium /
    // 2 heavy / 3 selection; ms > 0 = a plain timed buzz. minSdk 28:
    // API 29+ uses the vendor-calibrated predefined effects (weak
    // hand-rolled one-shots don't register on many OEM actuators —
    // "only heavy vibrates"); the API 28 fallback carries strong
    // amplitudes for the same reason. VIBRATE is a normal permission.
    public static void vibrate(int style, int ms) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        try {
            Vibrator v;
            if (Build.VERSION.SDK_INT >= 31) {
                VibratorManager vm = (VibratorManager)
                    a.getSystemService(Context.VIBRATOR_MANAGER_SERVICE);
                v = vm == null ? null : vm.getDefaultVibrator();
            } else {
                v = (Vibrator) a.getSystemService(Context.VIBRATOR_SERVICE);
            }
            if (v == null) { android.util.Log.i("egui_cr", "vibrate: no vibrator service"); return; }
            if (!v.hasVibrator()) { android.util.Log.i("egui_cr", "vibrate: device has no vibrator"); return; }
            if (ms > 0) {
                v.vibrate(VibrationEffect.createOneShot(ms,
                    VibrationEffect.DEFAULT_AMPLITUDE));
                android.util.Log.i("egui_cr", "vibrate: one-shot " + ms + "ms");
                return;
            }
            if (Build.VERSION.SDK_INT >= 29) {
                // Vendor-tuned presets: reliably distinct intensities.
                final int[] effects = {
                    VibrationEffect.EFFECT_CLICK,        // light
                    VibrationEffect.EFFECT_HEAVY_CLICK,  // medium (no calibrated middle preset)
                    VibrationEffect.EFFECT_HEAVY_CLICK,  // heavy
                    VibrationEffect.EFFECT_TICK,         // selection
                };
                int e = effects[Math.max(0, Math.min(3, style))];
                v.vibrate(VibrationEffect.createPredefined(e));
                android.util.Log.i("egui_cr", "vibrate: predefined effect=" + e + " style=" + style);
                return;
            }
            // API 28 fallback: strong amplitudes — weak ones (<~100)
            // are dropped or imperceptible on coin-motor devices.
            final int[][] presets = {
                {16, 130},   // light
                {26, 190},   // medium
                {36, 255},   // heavy
                {10, 100},   // selection
            };
            int[] p = presets[Math.max(0, Math.min(3, style))];
            v.vibrate(VibrationEffect.createOneShot(p[0], p[1]));
            android.util.Log.i("egui_cr", "vibrate: one-shot " + p[0] + "ms amp=" + p[1]);
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "vibrate failed: " + e);
        }
    }

    // BACK-exit hint (the driver's double-press-to-exit arbitration):
    // a plain system toast with the "press back again to exit" text.
    // duration: 0 short / 1 long. Toast needs a looper thread, hence
    // the hop to the UI thread like the notification port.
    public static void toast(final String text, final int duration) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    Toast.makeText(a, text,
                        duration != 0 ? Toast.LENGTH_LONG : Toast.LENGTH_SHORT
                    ).show();
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "toast failed: " + e);
                }
            }
        });
    }

    // Audio route diagnostics (SystemPorts::Audio): the "play() said
    // true but nothing audible" case is almost always a zeroed media
    // stream or a silent/DND ringer state — this surfaces both.
    public static String audioDiag() {
        EguiCrActivity a = instance;
        if (a == null) return null;
        try {
            android.media.AudioManager am = (android.media.AudioManager)
                a.getSystemService(Context.AUDIO_SERVICE);
            int vol = am.getStreamVolume(android.media.AudioManager.STREAM_MUSIC);
            int max = am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC);
            int ring = am.getRingerMode();
            String rm = ring == 0 ? "SILENT" : (ring == 1 ? "VIBRATE" : "NORMAL");
            return "music=" + vol + "/" + max + " ringer=" + rm;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "audioDiag failed: " + e);
            return null;
        }
    }

    // Share (SystemPorts::Share): ACTION_SEND text/plain chooser.
    public static boolean shareText(final String subject, final String text) {
        final EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            Intent i = new Intent(Intent.ACTION_SEND);
            i.setType("text/plain");
            i.putExtra(Intent.EXTRA_SUBJECT, subject == null ? "" : subject);
            i.putExtra(Intent.EXTRA_TEXT, text == null ? "" : text);
            Intent chooser = Intent.createChooser(i, null);
            chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            a.startActivity(chooser);
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "shareText failed: " + e);
            return false;
        }
    }

    // WakeLock (SystemPorts::WakeLock): FLAG_KEEP_SCREEN_ON — the
    // cheapest screen-keep mechanism, no permission required.
    public static void keepScreenOn(final boolean on) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    android.view.Window w = a.getWindow();
                    if (w == null) return;
                    if (on) w.addFlags(android.view.WindowManager.LayoutParams
                            .FLAG_KEEP_SCREEN_ON);
                    else w.clearFlags(android.view.WindowManager.LayoutParams
                            .FLAG_KEEP_SCREEN_ON);
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "keepScreenOn failed: " + e);
                }
            }
        });
    }

    // Called from native when the focused field's state changed.
    public static void editorStateChanged(final String text, final int selStart,
                                          final int selEnd) {
        editorText = text;
        editorSelStart = selStart;
        editorSelEnd = selEnd;
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                if (a.edit == null) return;
                InputMethodManager imm = (InputMethodManager)
                    a.getSystemService(Context.INPUT_METHOD_SERVICE);
                // -1/-1: no composing region reported (we compose in the
                // widget, the IME's own span is transient bookkeeping).
                imm.updateSelection(a.edit, selStart, selEnd, -1, -1);
            }
        });
    }

    // Register the .so with the VM: NativeActivity dlopens it directly,
    // bypassing the VM's native-library table — without this the VM can't
    // resolve the native* methods below (UnsatisfiedLinkError). The
    // subsequent dlopen in NativeActivity just bumps the refcount.
    static {
        System.loadLibrary("egui_cr_android");
    }

    // Field kinds mirrored from Egui::TextInputKind (src/egui/memory.cr).
    static final int KIND_PLAIN = 0, KIND_PASSWORD = 1, KIND_MULTILINE = 2, KIND_NUMBER = 3;
    // Enter-key actions mirrored from Egui::TextInputAction.
    static final int ACTION_NONE = 0, ACTION_DONE = 1, ACTION_GO = 2, ACTION_SEARCH = 3,
                     ACTION_SEND = 4, ACTION_NEXT = 5;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        instance = this;
        // Alarm ring over the lockscreen: ONLY the alarm service's
        // full-screen intent (the egui_cr_alarm_ring extra) may show
        // over the keyguard and light the display — the ring UI (the
        // dismiss slider) must be visible the moment the alarm fires,
        // like AOSP DeskClock's AlarmActivity. Unconditional flags leak
        // to every app on this shared activity: after locking, the app
        // stays on over the keyguard (HOME lands on an already-locked
        // desktop) and EMUI disables the notification shade over the
        // occluded keyguard — the launcher launch gets no flags.
        if (getIntent().getBooleanExtra("egui_cr_alarm_ring", false)) {
            setShowWhenLocked(true);
            setTurnScreenOn(true);
        }
        // System-ports bridge: mirror the system clipboard into native
        // (the only thread allowed to read it is this one). Our own sets
        // fire the listener too — the native cache is idempotent.
        try {
            final ClipboardManager cm = (ClipboardManager)
                getSystemService(Context.CLIPBOARD_SERVICE);
            cm.addPrimaryClipChangedListener(new ClipboardManager.OnPrimaryClipChangedListener() {
                @Override public void onPrimaryClipChanged() {
                    try {
                        ClipData d = cm.getPrimaryClip();
                        if (d == null || d.getItemCount() == 0) {
                            nativeClipboardChanged(null);
                            return;
                        }
                        CharSequence t = d.getItemAt(0).coerceToText(EguiCrActivity.this);
                        nativeClipboardChanged(t == null ? null : t.toString());
                    } catch (Exception e) { /* clipboard went away */ }
                }
            });
        } catch (Exception e) { /* no clipboard service */ }

        // Render-thread probes: refresh on the UI thread. getRootWindow
        // Insets()/getResources()/getDecorView() are UI-thread APIs; the
        // sokol render thread used to call them directly (per frame for the
        // keyboard height) and raced the UI thread's layout passes — a
        // SIGSEGV in framework code on a nulled ViewRootImpl member. The
        // native probes now only READ these cached statics.
        probeHandler.post(probeRefresh);
    }

    // The alarm's full-screen intent is SINGLE_TOP: a ring landing on
    // the already-running activity comes here, not onCreate — apply the
    // same over-keyguard gating. A plain launcher relaunch (no extra)
    // must also CLEAR the flags, or an activity reused after a ring
    // keeps showing over the lockscreen forever.
    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        try {
            if (intent.getBooleanExtra("egui_cr_alarm_ring", false)) {
                setShowWhenLocked(true);
                setTurnScreenOn(true);
            } else {
                setShowWhenLocked(false);
                setTurnScreenOn(false);
            }
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "onNewIntent flags failed: " + e);
        }
    }

    // ---- Native probe cache (written on the UI thread only) -----------
    static volatile int pSafeT, pSafeR, pSafeB, pSafeL; // px, t r b l
    static volatile int pKbdPx;                          // px
    static volatile float pFontScale = 1.0f;
    static volatile int pReducedMotion;
    static volatile int pSysGesture; // 1 = OS gesture nav owns the side edges

    // Deliver the cache to the native side as plain memory. The sokol
    // render thread (and the MVC fibers the scheduler runs on it) must
    // not call into Java: per-frame JNI attached that thread to ART,
    // and ART's concurrent GC then walked its stack through JNI
    // transition frames — a call made from a fiber stack lives outside
    // the thread's registered native stack, the walk corrupted and the
    // process died. Everything below is computed on THIS (UI) thread.
    private static native void shPushProbes(int l, int t, int r, int b,
            int kbdPx, int fontPct, int net, int reducedMotion,
            int sysGesture);

    // index 0..3 → top/right/bottom/left inset, px.
    public static int probeInset(int i) {
        switch (i) {
            case 0: return pSafeT;
            case 1: return pSafeR;
            case 2: return pSafeB;
            default: return pSafeL;
        }
    }
    public static int probeKbdPx() { return pKbdPx; }
    public static int probeFontScalePct() { return Math.round(pFontScale * 100f); }
    public static int probeReducedMotion() { return pReducedMotion; }

    private final Handler probeHandler = new Handler(Looper.getMainLooper());
    private final Runnable probeRefresh = new Runnable() {
        @Override public void run() {
            try {
                View decor = getWindow() != null ? getWindow().getDecorView() : null;
                if (decor != null && decor.isAttachedToWindow()) {
                    android.view.WindowInsets wi = decor.getRootWindowInsets();
                    if (wi != null) {
                        if (android.os.Build.VERSION.SDK_INT >= 29) {
                            int m = android.view.WindowInsets.Type.statusBars()
                                    | android.view.WindowInsets.Type.navigationBars()
                                    | android.view.WindowInsets.Type.displayCutout();
                            Insets ins = wi.getInsets(m);
                            pSafeT = ins.top; pSafeR = ins.right;
                            pSafeB = ins.bottom; pSafeL = ins.left;
                            // Gesture navigation: side system-gesture
                            // insets > 0 mean the OS owns the edges — its
                            // back/forward gesture intercepts edge pans
                            // there (3-button nav reports 0 on the sides).
                            Insets sg = wi.getInsets(
                                    android.view.WindowInsets.Type.systemGestures());
                            pSysGesture = (sg.left > 0 || sg.right > 0) ? 1 : 0;
                            if (android.os.Build.VERSION.SDK_INT >= 30) {
                                pKbdPx = wi.getInsets(android.view.WindowInsets.Type.ime()).bottom;
                            } else {
                                Rect r = new Rect();
                                decor.getWindowVisibleDisplayFrame(r);
                                android.util.DisplayMetrics dm = new android.util.DisplayMetrics();
                                getWindowManager().getDefaultDisplay().getRealMetrics(dm);
                                pKbdPx = Math.max(0, dm.heightPixels - r.bottom);
                            }
                        } else {
                            Rect r = new Rect();
                            decor.getWindowVisibleDisplayFrame(r);
                            pSafeB = Math.max(0, getResources().getDisplayMetrics().heightPixels
                                    - r.bottom);
                        }
                    }
                }
                Configuration cfg = getResources().getConfiguration();
                if (cfg != null && cfg.fontScale > 0f) pFontScale = cfg.fontScale;
                pReducedMotion = android.provider.Settings.Global.getFloat(
                        getContentResolver(),
                        android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
                        ? 1 : 0;
            } catch (Throwable t) {
                android.util.Log.i("egui_cr", "probe refresh failed: " + t);
            }
            try {
                shPushProbes(pSafeL, pSafeT, pSafeR, pSafeB, pKbdPx,
                        Math.round(pFontScale * 100f), netState(),
                        pReducedMotion, pSysGesture);
            } catch (Throwable t) {
                // UnsatifiedLinkError only — native side predates the
                // export; the getters below still work as before.
                android.util.Log.i("egui_cr", "probe push failed: " + t);
            }
            probeHandler.postDelayed(this, 250);
        }
    };

    // Screen rotation: with android:configChanges="orientation|screenSize"
    // (AndroidManifest.xml) the system reports flips here INSTEAD of
    // recreating the activity. Fires on this (UI) thread — push the value
    // into the native ring (type 3), Sokol#on_frame turns it into
    // SystemPorts::Events::RotationChanged. 1 portrait / 2 landscape
    // (mirrors EGUI_SYS_ORIENT below).
    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        nativeOrientationChanged(newConfig.orientation ==
            Configuration.ORIENTATION_LANDSCAPE ? 2 : 1);
    }

    // ---- System ports (ANDROID_SUPPORT_PLAN.md, phase 7) ------------------
    // Static helpers called from src/c_extensions/sokol_shim.c over JNI; results
    // that only the OS can deliver asynchronously come back through the
    // native* methods at the bottom (UI thread → mutex ring → sokol loop
    // thread drain).

    // OpenUrl: ACTION_VIEW with the default handler. Runs synchronously —
    // startActivity is binder IPC, valid from any attached thread.
    public static boolean openUrl(String url) {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            a.startActivity(i);
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "openUrl failed: " + e);
            return false;
        }
    }

    // RevealInFolder: ACTION_VIEW WITH the directory MIME type — the
    // system DocumentsUI ("Files") has an intent filter for
    // vnd.android.document/directory and opens the folder itself.
    // The data-only openUrl form does NOT reach it: resolution without
    // a type wanders into whatever wildcard handler likes the uri.
    // Tree-scoped document uris from the folder picker work as-is; the
    // grant is already ours, no FileProvider needed.
    public static boolean viewDir(String uri) {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            Intent i = new Intent(Intent.ACTION_VIEW);
            i.setDataAndType(Uri.parse(uri),
                    DocumentsContract.Document.MIME_TYPE_DIR);
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            a.startActivity(i);
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "viewDir failed: " + e);
            return false;
        }
    }

    // FileOpen: ACTION_VIEW with the MIME type the ContentResolver
    // reports for the document — the default app for that type opens
    // it (the double-click behavior). The uri must be content:// (a
    // SAF pick): file:// URIs throw FileUriExposedException and
    // app-private real paths are unreadable to other apps anyway.
    // FLAG_GRANT_READ_URI_PERMISSION forwards our read grant to the
    // viewer, the same thing a share/open intent does.
    public static boolean viewFile(String uri) {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            Uri u = Uri.parse(uri);
            String mime = a.getContentResolver().getType(u);
            Intent i = new Intent(Intent.ACTION_VIEW);
            if (mime != null) i.setDataAndType(u, mime); else i.setData(u);
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                    | Intent.FLAG_GRANT_READ_URI_PERMISSION);
            a.startActivity(i);
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "viewFile failed: " + e);
            return false;
        }
    }

    // The system "Downloads" screen (DownloadManager UI): the closest
    // system surface for a "downloads folder" that lives in an
    // app-private dir the file manager cannot see (Android/data is
    // closed to it since Android 11).
    public static boolean viewDownloads() {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            Intent i = new Intent(DownloadManager.ACTION_VIEW_DOWNLOADS);
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            a.startActivity(i);
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "viewDownloads failed: " + e);
            return false;
        }
    }

    // Notification: channel + notify; on API 33+ asks for
    // POST_NOTIFICATIONS first — until granted the system silently drops
    // the notification (the app keeps running either way).
    public static void showNotification(final String title, final String body) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    NotificationManager nm = (NotificationManager)
                        a.getSystemService(Context.NOTIFICATION_SERVICE);
                    if (Build.VERSION.SDK_INT >= 33) {
                        if (a.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)
                                != PackageManager.PERMISSION_GRANTED) {
                            a.requestPermissions(
                                new String[]{android.Manifest.permission.POST_NOTIFICATIONS}, 1002);
                            return; // this one is dropped; the next shows once granted
                        }
                        if (!nm.areNotificationsEnabled()) return;
                    }
                    NotificationChannel ch = new NotificationChannel(
                        "egui_cr", "egui-cr", NotificationManager.IMPORTANCE_DEFAULT);
                    nm.createNotificationChannel(ch);
                    Notification n = new Notification.Builder(a, "egui_cr")
                        .setSmallIcon(android.R.drawable.ic_dialog_info)
                        .setContentTitle(title)
                        .setContentText(body)
                        .setAutoCancel(true)
                        .build();
                    nm.notify(1, n);
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "notify failed: " + e);
                }
            }
        });
    }

    // MessageBox: level 0 info / 1 warning / 2 error / 3 question. With
    // confirm=1 the yes/no answer goes to nativeMsgboxResult; otherwise
    // a plain OK box (no callback).
    public static void showMessageBox(final int level, final String title,
                                      final String msg, final boolean confirm) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    AlertDialog.Builder b = new AlertDialog.Builder(a);
                    b.setTitle(title).setMessage(msg).setCancelable(true);
                    if (confirm) {
                        b.setPositiveButton(android.R.string.yes,
                            new DialogInterface.OnClickListener() {
                                @Override public void onClick(DialogInterface d, int w) {
                                    nativeMsgboxResult(1);
                                }
                            });
                        b.setNegativeButton(android.R.string.no,
                            new DialogInterface.OnClickListener() {
                                @Override public void onClick(DialogInterface d, int w) {
                                    nativeMsgboxResult(0);
                                }
                            });
                    } else {
                        b.setPositiveButton(android.R.string.ok, null);
                    }
                    b.show();
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "msgbox failed: " + e);
                }
            }
        });
    }

    // Clipboard set (get is pull + listener — see pullClipboardText and
    // the listener in onCreate).
    public static void setClipboardText(final String text) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    ClipboardManager cm = (ClipboardManager)
                        a.getSystemService(Context.CLIPBOARD_SERVICE);
                    cm.setPrimaryClip(ClipData.newPlainText("egui_cr", text));
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "setClipboard failed: " + e);
                }
            }
        });
    }

    // Clipboard get, synchronous with a bounded wait: the caller (the
    // native sokol thread) blocks at most `capMs` while this hops to the
    // UI thread — the only one allowed to read the system clipboard.
    // The listener in onCreate keeps the native cache fresh on stock
    // Android, but OEM builds (Huawei EMUI &c.) don't reliably fire
    // OnPrimaryClipChangedListener, so every get pulls fresh text and
    // the cache is only the fallback.
    public static String pullClipboardText() {
        final EguiCrActivity a = instance;
        if (a == null) return null;
        final String[] out = new String[1];
        final CountDownLatch done = new CountDownLatch(1);
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    ClipboardManager cm = (ClipboardManager)
                        a.getSystemService(Context.CLIPBOARD_SERVICE);
                    ClipData d = cm.getPrimaryClip();
                    if (d != null && d.getItemCount() > 0) {
                        CharSequence t = d.getItemAt(0).coerceToText(a);
                        out[0] = t == null ? null : t.toString();
                    }
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "pullClipboard failed: " + e);
                } finally {
                    done.countDown();
                }
            }
        });
        try {
            done.await(200, TimeUnit.MILLISECONDS);
        } catch (InterruptedException e) { /* fall through: cache */ }
        return out[0];
    }

    // UserDirs: which 0 files / 1 cache / 2 home / 3 documents /
    // 4 downloads / 5 pictures / 6 music / 7 videos. Null when the
    // storage is unavailable (e.g. no external volume).
    public static String sysDir(int which) {
        EguiCrActivity a = instance;
        if (a == null) {
            android.util.Log.i("egui_cr", "sysDir(" + which + "): instance null");
            return null;
        }
        try {
            switch (which) {
                case 0: return a.getFilesDir().getAbsolutePath();
                case 1: return a.getCacheDir().getAbsolutePath();
                case 2: return a.getFilesDir().getParentFile().getAbsolutePath();
                case 3: return extDir(a, Environment.DIRECTORY_DOCUMENTS);
                case 4: return extDir(a, Environment.DIRECTORY_DOWNLOADS);
                case 5: return extDir(a, Environment.DIRECTORY_PICTURES);
                case 6: return extDir(a, Environment.DIRECTORY_MUSIC);
                case 7: return extDir(a, Environment.DIRECTORY_MOVIES);
            }
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "sysDir(" + which + ") failed: " + e);
            return null;
        }
        return null;
    }

    private static String extDir(EguiCrActivity a, String type) {
        File f = a.getExternalFilesDir(type);
        return f == null ? null : f.getAbsolutePath();
    }

    // SystemPorts::Network: connectivity as flags — 1 = connected via
    // Wi-Fi, 2 = Wi-Fi radio on, 4 = online (any network). Pull-only
    // and cheap (ConnectivityManager + WifiManager reads). Needs the
    // ACCESS_NETWORK_STATE + ACCESS_WIFI_STATE permissions (octo
    // "network_state"). NetworkCapabilities, not the deprecated
    // getActiveNetworkInfo — the modern API since 21, the old one is
    // slated for removal; isWifiEnabled has no replacement, stays.
    public static int netState() {
        int flags = 0;
        EguiCrActivity a = instance;
        if (a == null) return 0;
        // Both ConnectivityManager and WifiManager need ACCESS_NETWORK_STATE
        // (the octo `network_state` permission). Without it every call throws
        // SecurityException — caught below, but a stack trace + a log line
        // four times a second for an app that never asked for the flag
        // (probeRefresh runs in every egui-cr app). Answer 0 quietly instead.
        if (a.checkCallingOrSelfPermission(android.Manifest.permission.ACCESS_NETWORK_STATE)
                != android.content.pm.PackageManager.PERMISSION_GRANTED) return 0;
        try {
            ConnectivityManager cm = (ConnectivityManager)
                a.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm != null) {
                Network nw = cm.getActiveNetwork();
                if (nw != null) {
                    NetworkCapabilities caps = cm.getNetworkCapabilities(nw);
                    if (caps != null) {
                        if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET))
                            flags |= 4;
                        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI))
                            flags |= 1;
                    }
                }
            }
            WifiManager wm = (WifiManager) a.getApplicationContext()
                .getSystemService(Context.WIFI_SERVICE);
            if (wm != null && wm.isWifiEnabled()) flags |= 2;
        } catch (Throwable t) {
            android.util.Log.i("egui_cr", "netState failed: " + t);
        }
        return flags;
    }

    // SAF pickers (the file dialogs): kind 1 ACTION_OPEN_DOCUMENT /
    // 2 ACTION_CREATE_DOCUMENT / 3 ACTION_OPEN_DOCUMENT_TREE /
    // 4 ACTION_OPEN_DOCUMENT + EXTRA_ALLOW_MULTIPLE (the picks arrive
    // newline-joined in one nativeSafResult). The result (or cancel)
    // arrives in onActivityResult → nativeSafResult, keyed by
    // requestCode = 1000 + seq. `defaultName` pre-fills the save
    // dialog's suggested name (EXTRA_TITLE).
    //
    // Open picks (kinds 1/4) are translated to LOCAL file paths: the
    // picks copy into the cache dir on a background thread and the
    // callback receives a plain path — the cross-platform dialog
    // contract ("a path you can open") that desktop keeps natively.
    // Save/tree picks deliver the document/tree URI as-is: that URI IS
    // the writable handle the tree VFS works through.
    static final Map<Integer, Integer> s_safKind = new ConcurrentHashMap<Integer, Integer>();

    public static void safStart(final int seq, final int kind, final String title,
                                final String mime, final String defaultName) {
        s_safKind.put(seq, kind);
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    Intent i;
                    if (kind == 2)       i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
                    else if (kind == 3)  i = new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE);
                    else                 i = new Intent(Intent.ACTION_OPEN_DOCUMENT);
                    if (kind != 3) i.addCategory(Intent.CATEGORY_OPENABLE);
                    if (kind == 4) i.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
                    // MIME only for the document pickers — OEM
                    // DocumentsUI builds (Huawei &c.) reject a typed
                    // tree request with an empty picker or nothing at
                    // all; tree mode ignores MIME anyway.
                    if (kind != 3)
                        i.setType(mime == null || mime.length() == 0 ? "*/*" : mime);
                    if (kind == 2 && defaultName != null && defaultName.length() > 0)
                        i.putExtra(Intent.EXTRA_TITLE, defaultName);
                    a.startActivityForResult(i, 1000 + seq);
                } catch (Exception e) {
                    android.util.Log.i("egui_cr", "safStart failed: " + e);
                    nativeSafResult(seq, 0, null);
                }
            }
        });
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        int seq = requestCode - 1000;
        if (seq < 0 || seq > 1000000) return; // not ours
        Integer k = s_safKind.remove(seq);
        int kind = k == null ? 1 : k;
        if (resultCode != RESULT_OK || data == null) {
            nativeSafResult(seq, 0, null);
            return;
        }
        // The picks: EXTRA_ALLOW_MULTIPLE delivers clip items, single
        // picks the data URI.
        List<Uri> picks = new ArrayList<Uri>();
        ClipData clip = data.getClipData();
        if (clip != null) {
            for (int i = 0; i < clip.getItemCount(); i++) {
                Uri u = clip.getItemAt(i).getUri();
                if (u != null) picks.add(u);
            }
        } else if (data.getData() != null) {
            picks.add(data.getData());
            // Storage proxy: persist the grant for save/tree picks so the
            // content URI stays usable after a process restart (open picks
            // don't need it — they land in our cache dir as plain files;
            // clip-item picks stay transient — the persistable-grant slots
            // are limited and multi-open reads happen right away).
            if (kind == 2 || kind == 3) {
                try {
                    getContentResolver().takePersistableUriPermission(
                            picks.get(0),
                            Intent.FLAG_GRANT_READ_URI_PERMISSION
                                    | Intent.FLAG_GRANT_WRITE_URI_PERMISSION);
                } catch (Exception e) {
                    // best effort: some providers refuse — but a lost grant
                    // kills the tree after a restart, so leave a trail.
                    android.util.Log.i("egui_cr", "persistable grant failed: " + e);
                }
            }
        }
        if (picks.isEmpty()) {
            nativeSafResult(seq, 0, null);
            return;
        }
        if (kind == 1 || kind == 4) {
            // Open picks → local paths. The copy runs OFF the UI thread (a
            // movie is hundreds of MB) and off the native loop thread (the
            // frame must keep rendering); nativeSafResult is mutex-queued,
            // so any thread may push. The dialog completes only when the
            // copy finishes.
            final int fseq = seq;
            final List<Uri> furis = picks;
            final EguiCrActivity a = this;
            new Thread(new Runnable() {
                @Override public void run() {
                    StringBuilder sb = new StringBuilder();
                    for (Uri u : furis) {
                        String p = a.copyUriToCache(u);
                        if (p == null) p = u.toString(); // copy failed: uri as-is
                        if (sb.length() > 0) sb.append('\n');
                        sb.append(p);
                    }
                    nativeSafResult(fseq, 1, sb.toString());
                }
            }).start();
        } else {
            // save/tree: the URI is the handle (tree_write &c) — pass through
            StringBuilder sb = new StringBuilder();
            for (Uri u : picks) {
                if (sb.length() > 0) sb.append('\n');
                sb.append(u.toString());
            }
            nativeSafResult(seq, 1, sb.toString());
        }
    }

    // Stream a picked document into the cache dir; the LOCAL path on
    // success, null when the resolver refuses (the caller then falls back
    // to the content:// URI). Scoped storage gives apps no readable POSIX
    // path for picked documents, and native code (FFmpeg, minaudio, …)
    // wants exactly that — this is the open-pickers' half of the
    // cross-platform "the dialog returns a path" contract.
    private String copyUriToCache(Uri u) {
        String name = null;
        try {
            Cursor c = getContentResolver().query(u, null, null, null, null);
            if (c != null) {
                try {
                    int ci = c.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                    if (ci >= 0 && c.moveToFirst() && !c.isNull(ci))
                        name = c.getString(ci);
                } finally {
                    c.close();
                }
            }
        } catch (Exception e) {
            // display name is best-effort — query may not be supported
        }
        if (name == null || name.length() == 0) name = "pick";
        name = name.replace('/', '_').replace('\\', '_');
        File f = new File(getCacheDir(), name);
        // uniquify: name.ext → name-1.ext, name-2.ext …
        String base = name, ext = "";
        int dot = name.lastIndexOf('.');
        if (dot > 0) { base = name.substring(0, dot); ext = name.substring(dot); }
        for (int i = 1; f.exists(); i++)
            f = new File(getCacheDir(), base + "-" + i + ext);
        try {
            InputStream in = getContentResolver().openInputStream(u);
            if (in == null) return null;
            try {
                OutputStream out = new FileOutputStream(f);
                try {
                    byte[] buf = new byte[65536];
                    int n;
                    while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                } finally {
                    out.close();
                }
            } finally {
                in.close();
            }
            android.util.Log.i("egui_cr", "saf pick cached: " + f.getAbsolutePath()
                    + " (" + f.length() + " bytes)");
            return f.getAbsolutePath();
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "copyUriToCache failed: " + e);
            f.delete();
            return null;
        }
    }

    // Read up to 64 KB of a content:// document — or a local file path
    // (open-pick results are local paths since the cache-copy landing)
    // — as UTF-8 text. Null when the resolver/filesystem refuses.
    public static String readUriText(String uri) {
        EguiCrActivity a = instance;
        if (a == null) return null;
        try {
            InputStream in = uri != null && uri.startsWith("content://")
                    ? a.getContentResolver().openInputStream(Uri.parse(uri))
                    : new FileInputStream(uri);
            if (in == null) return null;
            ByteArrayOutputStream bo = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int total = 0, n;
            while (total < 65536 && (n = in.read(buf)) > 0) {
                bo.write(buf, 0, n);
                total += n;
            }
            in.close();
            return new String(bo.toByteArray(), 0, total, StandardCharsets.UTF_8);
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "readUriText failed: " + e);
            return null;
        }
    }

    // SAF tree VFS (SystemPorts::Storage) — the proxy behind PickFolderDialog
    // results. Scoped storage gives an app no writable POSIX paths outside
    // its own dirs, so every access to a picked folder goes through these
    // ContentResolver/DocumentsContract operations on document URIs. Wire
    // formats are tab/newline joined, parsed on the Crystal side:
    //
    //   treeRoot(treeUri)              root DOCUMENT uri of a tree pick
    //   treeList(dirUri)  → "name\tD|F\tsize\tmtime\turi" per line
    //                       ("" = empty dir, null = query failed)
    //   treeStat(uri)     → "D|F\tsize\tmtime", or null
    //   treeRead(uri, offset, len) → byte[]; zero-length = EOF, null = error
    //   treeWrite(uri, bytes, append) → boolean
    //   treeCreate(parentUri, name, mime) → new document uri, or null
    //   treeDelete(uri)   → boolean
    //   treeRename(uri, newDisplayName) → new uri, or null (unsupported)
    //
    // Most uri arguments are tree-scoped DOCUMENT uris (treeRoot converts
    // the picker's tree uri once); docIdOf tolerates a raw tree uri, whose
    // last path segment is the tree's root document id. Exceptions, taking
    // a PLAIN document uri (a file-picker result, no /tree/ segment):
    // treeStat queries it as-is, treeRead/treeWrite already open streams
    // on the raw uri — buildDocumentUriUsingTree throws "Invalid URI" on
    // those, so they must not be routed through docUriOf.
    private static String docIdOf(Uri u) {
        java.util.List<String> seg = u.getPathSegments();
        return seg.isEmpty() ? null : seg.get(seg.size() - 1);
    }

    private static Uri docUriOf(Uri u) {
        String docId = docIdOf(u);
        return docId == null ? null : DocumentsContract.buildDocumentUriUsingTree(u, docId);
    }

    public static String treeRoot(String treeUri) {
        try {
            Uri doc = docUriOf(Uri.parse(treeUri));
            return doc == null ? null : doc.toString();
        } catch (Exception e) { return null; }
    }

    public static String treeStat(String uri) {
        EguiCrActivity a = instance;
        if (a == null) {
            android.util.Log.i("egui_cr", "treeStat: instance null");
            return null;
        }
        try {
            Uri u = Uri.parse(uri);
            // tree-scoped → document uri; plain document uri (file picker)
            // queries as-is
            Uri doc = DocumentsContract.isTreeUri(u) ? docUriOf(u) : u;
            if (doc == null) {
                android.util.Log.i("egui_cr", "treeStat: no doc id in " + uri);
                return null;
            }
            Cursor c = a.getContentResolver().query(doc, new String[]{
                    DocumentsContract.Document.COLUMN_MIME_TYPE,
                    DocumentsContract.Document.COLUMN_SIZE,
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME},
                    null, null, null);
            if (c == null) {
                android.util.Log.i("egui_cr", "treeStat: null cursor for " + uri);
                return null;
            }
            try {
                if (!c.moveToFirst()) {
                    android.util.Log.i("egui_cr", "treeStat: no row for " + uri);
                    return null;
                }
                boolean dir = DocumentsContract.Document.MIME_TYPE_DIR
                        .equals(c.getString(0));
                return (dir ? "D" : "F") + "\t" + c.getLong(1) + "\t"
                        + (c.getLong(2) / 1000L)
                        + "\t" + (c.isNull(3) ? "" : c.getString(3));
            } finally { c.close(); }
        } catch (Exception e) {
            // MediaStore (media content uris, SystemPorts::Storage.media_images)
            // rejects the documents column set ("Invalid column
            // last_modified"): retry without the timestamp — mime/_size/
            // _display_name are valid there; mtime falls back to 0 (the
            // decode path needs dir+size; the gallery's names/sizes come
            // from the MediaStore listing itself).
            try {
                Uri u = Uri.parse(uri);
                Uri doc = DocumentsContract.isTreeUri(u) ? docUriOf(u) : u;
                if (doc == null) return null;
                // Media content uris: MediaStore also serves date_modified —
                // the very column the mediaImages listing writes (seconds).
                // stat's mtime MUST agree with the listing's: QuickSync keys
                // its hash cache by ПУТЬ+ДАТА+РАЗМЕР, and a 0-mtime from
                // here never validated against the listing's DATE_MODIFIED,
                // so every other pass re-read and re-hashed cached files.
                boolean media = uri.startsWith("content://media/");
                Cursor c = a.getContentResolver().query(doc, media
                        ? new String[]{
                                DocumentsContract.Document.COLUMN_MIME_TYPE,
                                DocumentsContract.Document.COLUMN_SIZE,
                                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                                android.provider.MediaStore.MediaColumns.DATE_MODIFIED}
                        : new String[]{
                                DocumentsContract.Document.COLUMN_MIME_TYPE,
                                DocumentsContract.Document.COLUMN_SIZE,
                                DocumentsContract.Document.COLUMN_DISPLAY_NAME},
                        null, null, null);
                if (c == null) return null;
                try {
                    if (!c.moveToFirst()) return null;
                    boolean dir = DocumentsContract.Document.MIME_TYPE_DIR
                            .equals(c.getString(0));
                    long mtime = media ? (c.isNull(3) ? 0L : c.getLong(3)) : 0L;
                    return (dir ? "D" : "F") + "\t" + c.getLong(1) + "\t" + mtime
                            + "\t" + (c.isNull(2) ? "" : c.getString(2));
                } finally { c.close(); }
            } catch (Exception e2) {
                android.util.Log.i("egui_cr",
                        "treeStat failed: " + e + " / " + e2);
                return null;
            }
        }
    }

    public static String treeList(String dirUri) {
        EguiCrActivity a = instance;
        if (a == null) {
            android.util.Log.i("egui_cr", "treeList: instance null");
            return null;
        }
        try {
            Uri u = Uri.parse(dirUri);
            if (docIdOf(u) == null) {
                android.util.Log.i("egui_cr", "treeList: no doc id in " + dirUri);
                return null;
            }
            Uri children = DocumentsContract
                    .buildChildDocumentsUriUsingTree(u, docIdOf(u));
            Cursor c = a.getContentResolver().query(children, new String[]{
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE,
                    DocumentsContract.Document.COLUMN_SIZE,
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID},
                    null, null, null);
            if (c == null) {
                android.util.Log.i("egui_cr", "treeList: null cursor for " + dirUri);
                return null;
            }
            StringBuilder sb = new StringBuilder();
            try {
                while (c.moveToNext()) {
                    String name = c.getString(0);
                    String docId = c.getString(4);
                    if (name == null || docId == null) continue;
                    boolean dir = DocumentsContract.Document.MIME_TYPE_DIR
                            .equals(c.getString(1));
                    Uri doc = DocumentsContract.buildDocumentUriUsingTree(u, docId);
                    if (sb.length() > 0) sb.append('\n');
                    sb.append(name.replace('\t', ' ').replace('\n', ' '))
                      .append('\t').append(dir ? 'D' : 'F')
                      .append('\t').append(c.getLong(2))
                      .append('\t').append(c.getLong(3) / 1000L)
                      .append('\t').append(doc.toString());
                }
            } finally { c.close(); }
            if (sb.length() == 0)
                android.util.Log.i("egui_cr", "treeList: 0 children for " + dirUri);
            return sb.toString();
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "treeList failed: " + e);
            return null;
        }
    }

    // --- SAF read-stream cache -------------------------------------------
    // treeRead callers read SEQUENTIALLY in chunks (SystemPorts read_bytes_
    // into / each_chunk: 64 KB–50 MB pieces per call). Reopening the
    // provider stream and skipping to `offset` on EVERY call made a
    // chunked read O(n²) — a 3 MB photo cost ~48 reopens + ~72 MB of
    // skipping through SAF IPC. The cache keeps the LAST stream per uri
    // (cap RD_STREAM_CAP entries, arbitrary eviction): a call whose
    // offset equals the stream position continues it; anything else
    // falls back to reopen+skip. treeWrite/treeDelete/treeRename close
    // the affected entries so a stale stream never outlives its file.
    // All sys-port JNI calls are serialized on the one JNI worker
    // thread (sh_jni_run), so the statics need no locking.
    private static final int RD_STREAM_CAP = 8;
    private static final java.util.HashMap<String, java.io.InputStream>
            s_rdStreams = new java.util.HashMap<>();
    private static final java.util.HashMap<String, Long> s_rdPos
            = new java.util.HashMap<>();

    private static void rdStreamDrop(String uri) {
        java.io.InputStream s = s_rdStreams.remove(uri);
        s_rdPos.remove(uri);
        if (s != null) {
            try { s.close(); } catch (Exception ignored) {}
        }
    }

    public static byte[] treeRead(String uri, long offset, int len) {
        EguiCrActivity a = instance;
        if (a == null || len <= 0) return null;
        try {
            java.io.InputStream in = s_rdStreams.get(uri);
            if (in != null && s_rdPos.get(uri) == null) {
                rdStreamDrop(uri); // torn entry — never happens, be safe
                in = null;
            }
            if (in != null && s_rdPos.get(uri).longValue() != offset) {
                // non-sequential offset: reopen and skip (the old way)
                rdStreamDrop(uri);
                in = null;
            }
            if (in == null) {
                in = a.getContentResolver().openInputStream(Uri.parse(uri));
                if (in == null) return null;
                long skipped = 0;
                while (skipped < offset) {
                    long n = in.skip(offset - skipped);
                    if (n <= 0) break;
                    skipped += n;
                }
                if (skipped < offset) {
                    in.close();
                    return new byte[0]; // EOF before offset
                }
                if (s_rdStreams.size() >= RD_STREAM_CAP && !s_rdStreams.containsKey(uri)) {
                    String victim = s_rdStreams.keySet().iterator().next();
                    rdStreamDrop(victim);
                }
                s_rdStreams.put(uri, in);
                s_rdPos.put(uri, offset);
            }
            java.io.ByteArrayOutputStream bo = new java.io.ByteArrayOutputStream(
                    Math.min(len, 64 * 1024));
            byte[] buf = new byte[Math.min(len, 64 * 1024)];
            int total = 0, n;
            while (total < len && (n = in.read(buf, 0,
                    Math.min(buf.length, len - total))) > 0) {
                bo.write(buf, 0, n);
                total += n;
            }
            s_rdPos.put(uri, offset + total);
            if (total < len) rdStreamDrop(uri); // EOF — the stream is spent
            return bo.toByteArray();
        } catch (Exception e) {
            rdStreamDrop(uri);
            android.util.Log.i("egui_cr", "treeRead failed: " + e);
            return null;
        }
    }

    public static boolean treeWrite(String uri, byte[] data, boolean append) {
        EguiCrActivity a = instance;
        if (a == null) return false;
        rdStreamDrop(uri); // content may change under a cached stream
        try {
            OutputStream out = a.getContentResolver().openOutputStream(
                    Uri.parse(uri), append ? "wa" : "w");
            if (out == null) return false;
            try {
                out.write(data);
                out.flush();
                return true;
            } finally { out.close(); }
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "treeWrite failed: " + e);
            return false;
        }
    }

    public static String treeCreate(String parentUri, String name, String mime) {
        EguiCrActivity a = instance;
        if (a == null) return null;
        try {
            Uri parent = docUriOf(Uri.parse(parentUri));
            if (parent == null) return null;
            Uri doc = DocumentsContract.createDocument(
                    a.getContentResolver(), parent, mime, name);
            return doc == null ? null : doc.toString();
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "treeCreate failed: " + e);
            return null;
        }
    }

    public static boolean treeDelete(String uri) {
        EguiCrActivity a = instance;
        if (a == null) return false;
        rdStreamDrop(uri); // the cached stream must not outlive the file
        try {
            return DocumentsContract.deleteDocument(
                    a.getContentResolver(), docUriOf(Uri.parse(uri)));
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "treeDelete failed: " + e);
            return false;
        }
    }

    public static String treeRename(String uri, String name) {
        EguiCrActivity a = instance;
        if (a == null) return null;
        rdStreamDrop(uri); // the document uri changes — drop the cache
        try {
            Uri doc = DocumentsContract.renameDocument(
                    a.getContentResolver(), docUriOf(Uri.parse(uri)), name);
            return doc == null ? null : doc.toString();
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "treeRename failed: " + e);
            return null;
        }
    }

    // Camera capture (src/egui/camera.cr): the permission gate for the
    // camera2-NDK stack in the shim. requestPermissions shows the system
    // dialog on the UI thread; the answer is observed by the shim polling
    // hasCameraPermission between frames (no native callback needed).
    public static boolean hasCameraPermission() {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            return a.checkSelfPermission(android.Manifest.permission.CAMERA)
                    == PackageManager.PERMISSION_GRANTED;
        } catch (Exception e) { return false; }
    }

    public static void requestCameraPermission() {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    if (!hasCameraPermission())
                        a.requestPermissions(
                            new String[]{android.Manifest.permission.CAMERA}, 1003);
                } catch (Exception e) { /* activity not attached */ }
            }
        });
    }

    // Microphone capture (SystemPorts::Microphone via src/egui/driver/audio.cr):
    // the same poll-request pattern as the camera gate. The native mic
    // runner calls egui_cr_mic_perm / egui_cr_mic_perm_request, which
    // bind to these two.
    public static boolean hasMicPermission() {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            return a.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)
                    == PackageManager.PERMISSION_GRANTED;
        } catch (Exception e) { return false; }
    }

    public static void requestMicPermission() {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    if (!hasMicPermission())
                        a.requestPermissions(
                            new String[]{android.Manifest.permission.RECORD_AUDIO}, 1004);
                } catch (Exception e) { /* activity not attached */ }
            }
        });
    }

    // MediaStore list (SystemPorts::Android.media_images): the indexed
    // media library — ALL device images AND videos, newest first, ONE
    // query. The SAF alternative (treeList) walks the tree with one
    // children query per folder, and the ExternalStorageProvider stats
    // every file through FUSE — seconds on a real photo library. Needs
    // READ_MEDIA_IMAGES (Android 13+) / READ_EXTERNAL_STORAGE (older),
    // declared via octo.yml "media_images" and granted at runtime —
    // the same poll-request pattern as the camera/mic gates. Videos
    // additionally need READ_MEDIA_VIDEO ("media_video", API 33+):
    // without it MediaProvider filters the video rows out and an
    // images-only app gets the old images-only list.
    private static String mediaImagesPermission() {
        return android.os.Build.VERSION.SDK_INT >= 33
                ? android.Manifest.permission.READ_MEDIA_IMAGES
                : android.Manifest.permission.READ_EXTERNAL_STORAGE;
    }

    // READ_MEDIA_VIDEO splits off READ_MEDIA_IMAGES on API 33; older
    // devices cover video by the same READ_EXTERNAL_STORAGE.
    private static String mediaVideoPermission() {
        return android.os.Build.VERSION.SDK_INT >= 33
                ? android.Manifest.permission.READ_MEDIA_VIDEO
                : mediaImagesPermission();
    }

    public static boolean hasMediaImagesPermission() {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            return a.checkSelfPermission(mediaImagesPermission())
                    == PackageManager.PERMISSION_GRANTED;
        } catch (Exception e) { return false; }
    }

    public static boolean hasMediaVideoPermission() {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            return a.checkSelfPermission(mediaVideoPermission())
                    == PackageManager.PERMISSION_GRANTED;
        } catch (Exception e) { return false; }
    }

    public static void requestMediaImagesPermission() {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    if (!hasMediaImagesPermission())
                        a.requestPermissions(
                            new String[]{mediaImagesPermission()}, 1005);
                } catch (Exception e) { /* activity not attached */ }
            }
        });
    }

    public static void requestMediaVideoPermission() {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() {
                try {
                    if (!hasMediaVideoPermission())
                        a.requestPermissions(
                            new String[]{mediaVideoPermission()}, 1006);
                } catch (Exception e) { /* activity not attached */ }
            }
        });
    }

    // Отбор медиа индекса — общий для mediaImages (страницы) и mediaCount
    // (знаменатель «показано X/Y»): расходиться не должны.
    private static final String MEDIA_SELECTION =
            android.provider.MediaStore.Files.FileColumns.MEDIA_TYPE + " IN ("
                    + android.provider.MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE + ","
                    + android.provider.MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO + ")";

    // mediaImages(limit, sort) → "name\tsize\tmtime\turi\ttaken" per line —
    // images AND videos (media_type 1/3) through the Files collection,
    // `sort` (SystemPorts::Storage::MediaSort value: 0 newest, 1 largest,
    // 2 smallest) picks the ORDER BY — the sort is the index's, so pages
    // by offset are globally ordered, not per page. _ID is the
    // tie-break: equal keys must not drift between offset pages. taken —
    // unix ms of WHEN THE MEDIA WAS SHOT (0 = unknown), the same key
    // "newest" orders by: DATE_TAKEN is what MediaProvider read out of
    // EXIF; media it has no shot date for falls back to DATE_ADDED, then
    // DATE_MODIFIED (both stored in seconds → ×1000). The cursor is
    // ordered by that coalesced key written out in the sortOrder, and the
    // wire value is coalesced in Java by the same rule (the projection
    // takes plain columns only — see below). DATE_MODIFIED alone
    // misplaces a library: a photo restored from a backup or saved by a
    // messenger is "modified" today and would jump to the top. uri —
    // the typed media uri (content://media/external/
    // {images,video}/media/<id>): treeStat/treeRead/openMediaFd accept
    // plain content uris, loadThumbnail keys on the typed form, so the
    // app's decode path keeps working. null = no permission / query
    // failed.
    // NOTE: no "LIMIT n" suffix in the sortOrder — MIUI's MediaProvider
    // rejects it ("Invalid token LIMIT"); the limit is applied by
    // stopping the cursor early (rows stream lazily anyway).
    public static String mediaImages(int limit, int sort) {
        EguiCrActivity a = instance;
        if (a == null) return null;
        long t0 = android.os.SystemClock.elapsedRealtime();
        try {
            if (!hasMediaImagesPermission()) {
                android.util.Log.i("egui_cr", "mediaImages: no permission");
                return null;
            }
            Uri images = android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI;
            Uri videos = android.provider.MediaStore.Video.Media.EXTERNAL_CONTENT_URI;
            String size = android.provider.MediaStore.Files.FileColumns.SIZE;
            String id = android.provider.MediaStore.Files.FileColumns._ID;
            String dateTaken = android.provider.MediaStore.MediaColumns.DATE_TAKEN;
            String dateAdded = android.provider.MediaStore.Files.FileColumns.DATE_ADDED;
            // The gallery's "newest" is the SHOT date (see the method
            // comment). MediaProvider validates projection columns
            // against its own list — an expression there is rejected
            // ("Invalid column COALESCE(...)", Android 14) — while the
            // sortOrder takes any SQL. So the ORDER BY carries the
            // coalesced key, and the wire's `taken` is coalesced in Java
            // by the same rule (below).
            String sortKey = "COALESCE(" + dateTaken + ", " + dateAdded
                    + "*1000, " + android.provider.MediaStore.Files.FileColumns.DATE_MODIFIED
                    + "*1000)";
            String order;
            if (sort == 1) {
                order = size + " DESC, " + id + " DESC";
            } else if (sort == 2) {
                order = size + " ASC, " + id + " ASC";
            } else {
                order = sortKey + " DESC, " + id + " DESC";
            }
            android.database.Cursor c = a.getContentResolver().query(
                    android.provider.MediaStore.Files.getContentUri("external"),
                    new String[]{
                            id,
                            android.provider.MediaStore.Files.FileColumns.MEDIA_TYPE,
                            android.provider.MediaStore.Files.FileColumns.DISPLAY_NAME,
                            size,
                            android.provider.MediaStore.Files.FileColumns.DATE_MODIFIED,
                            dateTaken,
                            dateAdded},
                    MEDIA_SELECTION,
                    null,
                    order);
            if (c == null) return null;
            StringBuilder sb = new StringBuilder();
            int n = 0;
            try {
                while (c.moveToNext() && n < limit) {
                    String name = c.getString(2);
                    if (name == null) continue;
                    Uri base = c.getInt(1) == android.provider.MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                            ? videos : images;
                    Uri uri = android.content.ContentUris.withAppendedId(base, c.getLong(0));
                    if (sb.length() > 0) sb.append('\n');
                    // taken — the ORDER BY key in ms, coalesced by the
                    // same rule as `sortKey` (DATE_ADDED/DATE_MODIFIED are
                    // stored in seconds)
                    long taken = !c.isNull(5) ? c.getLong(5)
                            : (!c.isNull(6) ? c.getLong(6) * 1000L : c.getLong(4) * 1000L);
                    sb.append(name.replace('\t', ' ').replace('\n', ' '))
                      .append('\t').append(c.getLong(3))
                      .append('\t').append(c.getLong(4))
                      .append('\t').append(uri.toString())
                      .append('\t').append(taken);
                    n++;
                }
            } finally { c.close(); }
            android.util.Log.i("egui_cr", "mediaImages: " + n + " rows in "
                    + (android.os.SystemClock.elapsedRealtime() - t0) + "ms");
            return sb.toString();
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "mediaImages failed: " + e);
            return null;
        }
    }

    // mediaCount() → rows in the media index (MEDIA_SELECTION, no sort, one
    // column): the gallery's "shown X of Y". The count comes with the bulk
    // cursor the provider fills on query — no row is read here. -1 = no
    // permission / query failed.
    public static int mediaCount() {
        EguiCrActivity a = instance;
        if (a == null) return -1;
        try {
            if (!hasMediaImagesPermission()) return -1;
            android.database.Cursor c = a.getContentResolver().query(
                    android.provider.MediaStore.Files.getContentUri("external"),
                    new String[]{android.provider.MediaStore.Files.FileColumns._ID},
                    MEDIA_SELECTION,
                    null,
                    null);
            if (c == null) return -1;
            try { return c.getCount(); } finally { c.close(); }
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "mediaCount failed: " + e);
            return -1;
        }
    }

    // openMediaFd(uri) → a DETACHED read fd for a content uri (-1 =
    // refused / not a content uri). The caller owns the raw fd: a
    // file-path player (FFmpeg file: protocol) opens "/proc/self/fd/<n>"
    // — a path it can open and seek — while the fd stays open, and
    // closes it with close(2) when playback ends (Storage#
    // release_playback_path). detachFd: Java's PFD must not close it
    // under us on GC.
    public static int openMediaFd(String uri) {
        EguiCrActivity a = instance;
        if (a == null) return -1;
        try {
            android.os.ParcelFileDescriptor pfd = a.getContentResolver()
                    .openFileDescriptor(Uri.parse(uri), "r");
            if (pfd == null) return -1;
            return pfd.detachFd();
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "openMediaFd failed: " + e);
            return -1;
        }
    }

    // mediaThumbnail(uri, w, h) → JPEG bytes of the OS's cached
    // miniature for a media uri: ContentResolver.loadThumbnail — the
    // successor of the old DCIM/.thumbnails/.thumbdata (MediaProvider
    // keeps pregenerated minis; on a miss it generates and caches).
    // The app's image loader uses these instead of reading the FULL
    // photo through a SAF stream (megabytes over IPC) and decoding the
    // full frame. null = not available (not a media uri / refused) —
    // the caller falls back to the full read.
    public static byte[] mediaThumbnail(String uri, int w, int h) {
        EguiCrActivity a = instance;
        if (a == null) return null;
        long t0 = android.os.SystemClock.elapsedRealtime();
        try {
            android.graphics.Bitmap bmp = a.getContentResolver().loadThumbnail(
                    Uri.parse(uri), new android.util.Size(w, h), null);
            if (bmp == null) return null;
            try {
                java.io.ByteArrayOutputStream bo = new java.io.ByteArrayOutputStream(32 * 1024);
                bmp.compress(android.graphics.Bitmap.CompressFormat.JPEG, 90, bo);
                android.util.Log.i("egui_cr", "mediaThumbnail: " + bmp.getWidth() + "x"
                        + bmp.getHeight() + " in "
                        + (android.os.SystemClock.elapsedRealtime() - t0) + "ms");
                return bo.toByteArray();
            } finally {
                bmp.recycle();
            }
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "mediaThumbnail failed: " + e);
            return null;
        }
    }

    // Called from the native shim (sokol loop thread) via JNI.
    public static void showKeyboard(final int kind, final int action) {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() { a.showInternal(kind, action); }
        });
    }

    public static void hideKeyboard() {
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() { a.hideInternal(); }
        });
    }

    // ---- Fullscreen (SystemPorts::Window) ----------------------------------
    // egui_cr's sokol backend owns the mode state (_sapp.fullscreen, what
    // Window.fullscreen? reports); when it flips, the shim calls this via
    // the JNI worker. "Fullscreen" on a phone = immersive: system bars
    // hidden, content already edge-to-edge. The system CLEARS immersive on
    // dialogs/permission prompts — onWindowFocusChanged re-applies while
    // the mode is on (same pattern as the keyboard's keyboardWanted).
    // minSdk 28: WindowInsetsController is API 30+, the legacy
    // setSystemUiVisibility path covers 28-29.
    static volatile boolean fullscreenWanted = false;

    public static void setFullscreen(final int on) {
        fullscreenWanted = on != 0;
        android.util.Log.i("egui_cr", "fs: setFullscreen on=" + fullscreenWanted);
        final EguiCrActivity a = instance;
        if (a == null) return;
        a.runOnUiThread(new Runnable() {
            @Override public void run() { a.applyFullscreen(fullscreenWanted); }
        });
    }

    private void applyFullscreen(boolean on) {
        try {
            android.view.Window w = getWindow();
            if (w == null) return;
            if (Build.VERSION.SDK_INT >= 30) {
                android.view.WindowInsetsController c = w.getInsetsController();
                if (c == null) return;
                final int bars = android.view.WindowInsets.Type.statusBars()
                        | android.view.WindowInsets.Type.navigationBars();
                if (on) {
                    w.setDecorFitsSystemWindows(false);
                    c.hide(bars);
                    c.setSystemBarsBehavior(
                        android.view.WindowInsetsController
                            .BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
                } else {
                    c.show(bars);
                    w.setDecorFitsSystemWindows(true);
                }
            } else {
                android.view.View decor = w.getDecorView();
                if (on) {
                    decor.setSystemUiVisibility(
                        android.view.View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                        | android.view.View.SYSTEM_UI_FLAG_FULLSCREEN
                        | android.view.View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | android.view.View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                        | android.view.View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                        | android.view.View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
                } else {
                    decor.setSystemUiVisibility(0);
                }
            }
        } catch (Throwable t) {
            android.util.Log.i("egui_cr", "applyFullscreen failed: " + t);
        }
    }

    private boolean keyboardWanted = false; // last request was show
    private int showRetries = 0;
    private int pendingKind = KIND_PLAIN, pendingAction = ACTION_DONE;

    private void showInternal(int kind, int action) {
        // Compare BEFORE overwriting the pending profile: switching
        // fields while the editor view stays focused (the keyboard
        // never hid between the two fields) never re-queries
        // onCreateInputConnection, so the IME would keep serving the
        // previous field's input type (letters for a number field) —
        // restart the input on a profile change.
        boolean profileChanged = kind != pendingKind || action != pendingAction;
        pendingKind = kind;
        pendingAction = action;
        if (edit == null) {
            edit = new DummyEdit(this);
            // Zero-size and transparent: never visible, never hit-testable —
            // it only exists so the IMM has an editor to talk to.
            ViewGroup decor = (ViewGroup) getWindow().getDecorView();
            decor.addView(edit, new ViewGroup.LayoutParams(0, 0));
        }
        edit.setField(kind, action);
        keyboardWanted = true;
        showRetries = 0;
        if (profileChanged) {
            InputMethodManager imm = (InputMethodManager)
                getSystemService(Context.INPUT_METHOD_SERVICE);
            imm.restartInput(edit);
            android.util.Log.i("egui_cr", "ime: restartInput kind=" + kind
                + " action=" + action);
        }
        tryShow();
    }

    // showSoftInput silently fails while the IMM doesn't serve our view —
    // typically right after the window regains focus (returning from
    // HOME/another app): the request reaches the client but dies at
    // PHASE_CLIENT_VIEW_SERVED. Retry a few times; onWindowFocusChanged
    // below is the other recovery point.
    private void tryShow() {
        // hideInternal may have dropped the editor between the show
        // request and this (posted) retry — a stale retry must not NPE.
        if (edit == null) return;
        InputMethodManager imm =
            (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        boolean f = edit.requestFocus();
        if (!f) {
            // An editor that lost its view focus (hideInternal's
            // clearFocus) NEVER takes it back on this ROM: every
            // canTakeFocus() condition checks out yet requestFocus()
            // refuses — permanently, not transiently (logcat: every
            // post-hide show failed twice at 250ms and only the old
            // retry=2 view replacement succeeded). Replace the editor
            // IMMEDIATELY instead of burning two 250ms retries — that
            // dance was the visible ~0.5-1s tap→keyboard lag.
            ViewGroup decor = (ViewGroup) getWindow().getDecorView();
            decor.removeView(edit);
            edit = new DummyEdit(this);
            decor.addView(edit, new ViewGroup.LayoutParams(0, 0));
            edit.setField(pendingKind, pendingAction);
            f = edit.requestFocus();
        }
        boolean ok = f && imm.showSoftInput(edit, 0);
        android.util.Log.i("egui_cr", "ime: tryShow focus=" + f
            + " shown=" + ok + " retry=" + showRetries);
        if (!ok && showRetries < 8) {
            showRetries++;
            edit.postDelayed(new Runnable() {
                @Override public void run() {
                    if (keyboardWanted) tryShow();
                }
            }, 250);
        }
    }

    // The IMM re-evaluates the served view when the window regains
    // focus — a show request issued while unfocused never lands, so
    // repeat it here if the keyboard is still wanted.
    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && keyboardWanted && edit != null) {
            showRetries = 0;
            edit.post(new Runnable() {
                @Override public void run() { tryShow(); }
            });
        }
        // Immersive is cleared by system dialogs — re-apply the mode.
        if (hasFocus && fullscreenWanted) applyFullscreen(true);
    }

    private void hideInternal() {
        keyboardWanted = false;
        if (edit == null) return;
        InputMethodManager imm =
            (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        imm.hideSoftInputFromWindow(edit.getWindowToken(), 0);
        // Don't just clearFocus: an editor that lost view focus NEVER
        // takes it back on this ROM (every canTakeFocus() condition
        // checks out yet requestFocus() refuses — see the tryShow
        // replace-dance), so the NEXT show would burn ~0.5 s of 250 ms
        // retries. Drop the poisoned editor outright: the next
        // showInternal creates a fresh one, and a fresh editor takes
        // focus instantly (the first show after launch always does).
        ViewGroup decor = (ViewGroup) getWindow().getDecorView();
        decor.removeView(edit);
        edit = null;
    }

    // The editor the IMM binds to. A plain View (not TextView): all state
    // lives in the egui-cr widget, we only implement the transport.
    private static class DummyEdit extends View {
        private int inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_NORMAL;
        private int imeOptions = EditorInfo.IME_ACTION_DONE;

        DummyEdit(Context ctx) {
            super(ctx);
            setFocusable(true);
            setFocusableInTouchMode(true);
        }

        void setField(int kind, int action) {
            switch (kind) {
                case KIND_PASSWORD:
                    inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD;
                    break;
                case KIND_MULTILINE:
                    inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE;
                    break;
                case KIND_NUMBER:
                    inputType = InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_FLAG_DECIMAL;
                    break;
                default:
                    inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_NORMAL;
                    break;
            }
            switch (action) {
                case ACTION_NONE:   imeOptions = EditorInfo.IME_ACTION_NONE; break;
                case ACTION_GO:     imeOptions = EditorInfo.IME_ACTION_GO; break;
                case ACTION_SEARCH: imeOptions = EditorInfo.IME_ACTION_SEARCH; break;
                case ACTION_SEND:   imeOptions = EditorInfo.IME_ACTION_SEND; break;
                case ACTION_NEXT:   imeOptions = EditorInfo.IME_ACTION_NEXT; break;
                default:            imeOptions = EditorInfo.IME_ACTION_DONE; break;
            }
            // Native apps don't get the landscape full-screen extract editor;
            // adjustResize in the manifest keeps our own widgets visible.
            imeOptions |= EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN;
        }

        @Override
        public boolean onCheckIsTextEditor() {
            return true;
        }

        @Override
        public InputConnection onCreateInputConnection(EditorInfo outAttrs) {
            outAttrs.inputType = inputType;
            outAttrs.imeOptions = imeOptions;
            // The egui-cr widget owns the text; no initial selection/caps
            // hints for v1 (autocorrect still works per-tap).
            return new EguiCrInputConnection(this, true);
        }
    }

    // SDL-style composing bookkeeping: the IME rewrites the composing span
    // on every autocorrect step. We remember how many chars belong to the
    // current composing region; a new setComposingText first deletes them,
    // then commits the updated text — egui.cr just sees plain edits.
    private static class EguiCrInputConnection extends BaseInputConnection {
        private int composingLen = 0;

        EguiCrInputConnection(View target, boolean fullEditor) {
            super(target, fullEditor);
        }

        // Editor queries served from the native-pushed mirror — this is
        // what native editors do and what the IME's hold-delete /
        // word-delete / autocorrect logic reads.
        @Override
        public CharSequence getTextBeforeCursor(int n, int flags) {
            String t = editorText;
            int end = editorSelStart;
            int start = Math.max(0, end - n);
            if (end > t.length()) end = t.length();
            if (start > end) start = end;
            return t.substring(start, end);
        }

        @Override
        public CharSequence getTextAfterCursor(int n, int flags) {
            String t = editorText;
            int start = editorSelEnd;
            if (start > t.length()) start = t.length();
            int end = Math.min(t.length(), start + n);
            return t.substring(start, end);
        }

        @Override
        public CharSequence getSelectedText(int flags) {
            String t = editorText;
            int start = editorSelStart, end = editorSelEnd;
            if (start == end) return null;
            if (start > t.length() || end > t.length()) return null;
            return t.substring(start, end);
        }

        @Override
        public boolean commitText(CharSequence text, int newCursorPosition) {
            // A commit while composing flushes the preview as-is first —
            // the IME's final commit replaces the whole span.
            composingLen = 0;
            if (text != null && text.length() > 0) nativeCommitText(text.toString());
            return true;
        }

        @Override
        public boolean setComposingText(CharSequence text, int newCursorPosition) {
            for (int i = 0; i < composingLen; i++) nativeDeleteText(1);
            composingLen = 0;
            if (text != null && text.length() > 0) {
                nativeCommitText(text.toString());
                composingLen = text.length();
            }
            return true;
        }

        @Override
        public boolean deleteSurroundingText(int beforeLength, int afterLength) {
            // While composing, backspace shrinks the span (setComposingText
            // above); a deleteSurroundingText here targets committed text.
            composingLen = 0;
            for (int i = 0; i < beforeLength; i++) nativeDeleteText(1);
            // afterLength is meaningless for egui's caret-at-end semantics.
            return true;
        }

        @Override
        public boolean performEditorAction(int actionCode) {
            nativeEditorAction(actionCode);
            return true;
        }

        @Override
        public boolean finishComposingText() {
            // Composing accepted as typed — the span becomes plain text.
            composingLen = 0;
            return true;
        }
    }

    // Implemented in src/c_extensions/sokol_shim.c; queue records for the sokol
    // loop thread (never call Crystal from here — this is the UI thread).
    native static void nativeCommitText(String text);
    native static void nativeDeleteText(int count);
    native static void nativeEditorAction(int actionCode);

    // System-port results (same queue discipline as the IME methods).
    native static void nativeSafResult(int seq, int ok, String uri);
    native static void nativeMsgboxResult(int value);
    native static void nativeClipboardChanged(String text);
    native static void nativeOrientationChanged(int orientation);

    // MobileTray action click (EguiCrTrayService action button — the
    // JNI surface keeps static helpers HERE, so the service forwards).
    native static void nativeTrayClick(int id);

    // MobileTray static bridge (egui_cr_android_tray_start/update/stop
    // in src/c_extensions/sokol_shim.c) — forwarded to EguiCrTrayService.
    public static boolean mobileTrayStart(String title, String text,
                                          String actions) {
        return EguiCrTrayService.start(title, text, actions);
    }

    public static boolean mobileTrayUpdate(String title, String text,
                                           String actions) {
        return EguiCrTrayService.update(title, text, actions);
    }

    public static boolean mobileTrayStop() {
        return EguiCrTrayService.stop();
    }

    public static void mobileTrayLockVisibility(int visibility) {
        EguiCrTrayService.setLockVisibility(visibility);
    }

    // Alarm ring bridge (egui_cr_android_alarm_arm/cancel/status/
    // request/complete in src/c_extensions/sokol_shim.c) — forwarded to
    // EguiCrAlarmService, same static-helper pattern as the tray. The
    // fire direction is its own native: the delivery arrives on the
    // service's UI thread and queues into the sokol loop (never a
    // Crystal call from here).
    native static void nativeAlarmFire(String id);

    public static boolean alarmArm(String id, long atMs, boolean sound) {
        return EguiCrAlarmService.arm(id, atMs, sound);
    }

    public static boolean alarmCancel(String id) {
        return EguiCrAlarmService.cancel(id);
    }

    public static int alarmStatus() {
        return EguiCrAlarmService.status();
    }

    public static boolean alarmRequest() {
        return EguiCrAlarmService.request();
    }

    public static boolean alarmComplete() {
        return EguiCrAlarmService.complete();
    }

    // The ring sound rides the service's own MediaPlayer (USAGE_ALARM)
    // — see EguiCrAlarmService.playSound.
    public static boolean alarmPlaySound(String path) {
        return EguiCrAlarmService.playSound(path);
    }

    // Prime the ring sound the service plays at delivery: the app
    // publishes the file path at arm time (EguiCrAlarmService.onStartCommand
    // rings immediately; the app-side alarmPlaySound only watches or
    // restarts it).
    public static boolean alarmSetSoundPath(String path) {
        EguiCrAlarmService.setSoundPath(path);
        return true;
    }

    // Battery optimization exemption — a SOFT recommendation surface
    // for alarm apps (the dontkillmyapp guidance: OEM battery managers
    // kill the process the alarms were armed from). Never a gate: the
    // request may be unavailable on a given ROM and the app works
    // regardless. batteryIgnored reports the current state;
    // batteryRequest opens the system dialog where the ROM has one,
    // falling back to the optimization list page.
    public static int batteryIgnored() {
        EguiCrActivity a = instance;
        if (a == null) return 0;
        try {
            android.os.PowerManager pm = (android.os.PowerManager)
                a.getSystemService(Context.POWER_SERVICE);
            return pm != null && pm.isIgnoringBatteryOptimizations(
                a.getPackageName()) ? 1 : 0;
        } catch (Exception e) { return 0; }
    }

    public static boolean batteryRequest() {
        EguiCrActivity a = instance;
        if (a == null) return false;
        try {
            android.net.Uri pkg = android.net.Uri.fromParts("package",
                a.getPackageName(), null);
            a.startActivity(new Intent(
                android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                pkg));
            return true;
        } catch (Exception e) {
            // No dialog on this ROM (or the REQUEST permission is not
            // declared) — the optimization list is the stock fallback.
            try {
                a.startActivity(new Intent(
                    android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS));
                return true;
            } catch (Exception e2) {
                android.util.Log.i("egui_cr", "battery request failed: " + e2);
                return false;
            }
        }
    }

    public static boolean alarmStopSound() {
        return EguiCrAlarmService.stopSound();
    }

    public static int alarmSoundPlaying() {
        return EguiCrAlarmService.soundPlaying();
    }

    // Причина последнего отказа playSound (см. EguiCrAlarmService).
    public static String alarmLastError() {
        return EguiCrAlarmService.lastSoundError();
    }

    // ── Audio playback pool (SystemPorts::Audio, the Java backend) ──
    //
    // A platform MediaPlayer per sound: the same playback path every
    // regular app uses — nothing of AAudio/OpenSL in the loop, so the
    // vendor quirks of native-activity audio (Xiaomi silence, Vivo
    // background teardown) don't apply. The runner surface lives in
    // egui/driver/audio.cr (JavaAudioRunner); these statics are the
    // whole pool bookkeeping: id → player, looping, volume (applied
    // by the runner), completion → auto-release. Called on the JNI
    // worker (sokol_shim egui_cr_android_audio_*); MediaPlayer falls
    // back to the main looper for its event callbacks (the worker has
    // no looper of its own).
    private static final java.util.Map<Integer, android.media.MediaPlayer> sAudio =
        new java.util.HashMap<Integer, android.media.MediaPlayer>();
    // Explicitly paused ids: audioPlaying reports 0 for them even
    // though the player still lives in the pool.
    private static final java.util.Set<Integer> sAudioPaused =
        new java.util.HashSet<Integer>();
    private static final java.util.concurrent.atomic.AtomicInteger sAudioSeq =
        new java.util.concurrent.atomic.AtomicInteger(1);
    // Причина последнего отказа audioPlay (null — успех); читается
    // JNI-гетом egui_cr_android_audio_last_error.
    private static String sAudioLastError;

    // usage: 0 = USAGE_MEDIA (previews, ui sounds), 1 = USAGE_ALARM
    // (the SystemPorts::Audio.alarm_stream lane). Returns the pool id,
    // 0 = refused (reason in sAudioLastError).
    public static int audioPlay(String path, int loop, int usage) {
        try {
            android.media.MediaPlayer p = new android.media.MediaPlayer();
            android.media.AudioAttributes attrs =
                new android.media.AudioAttributes.Builder()
                .setUsage(usage == 1
                    ? android.media.AudioAttributes.USAGE_ALARM
                    : android.media.AudioAttributes.USAGE_MEDIA)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                .build();
            p.setAudioAttributes(attrs);
            p.setDataSource(path);
            p.setLooping(loop != 0);
            p.setOnCompletionListener(new android.media.MediaPlayer.OnCompletionListener() {
                @Override public void onCompletion(android.media.MediaPlayer mp) {
                    audioRelease(mp);
                }
            });
            p.setOnErrorListener(new android.media.MediaPlayer.OnErrorListener() {
                @Override public boolean onError(android.media.MediaPlayer mp,
                                                 int what, int extra) {
                    sAudioLastError = "media player error " + what + "/" + extra;
                    audioRelease(mp);
                    return true;
                }
            });
            // prepareAsync, not prepare: the caller is the app's frame
            // thread (via the blocking JNI worker) — a synchronous
            // prepare wedges the frame for the codec's setup time, in
            // the background long enough to trip the frame watchdog.
            // start rides onPrepared (main looper); the pool id is
            // known immediately, playback begins when the player is
            // ready (isPlaying reports false until then).
            p.setOnPreparedListener(new android.media.MediaPlayer.OnPreparedListener() {
                @Override public void onPrepared(android.media.MediaPlayer mp) {
                    try { mp.start(); } catch (Exception e) {
                        sAudioLastError = "start: " + e;
                        audioRelease(mp);
                    }
                }
            });
            p.prepareAsync();
            int id = sAudioSeq.getAndIncrement();
            synchronized (sAudio) { sAudio.put(id, p); }
            sAudioLastError = null;
            return id;
        } catch (Exception e) {
            sAudioLastError = e.toString();
            android.util.Log.i("egui_cr", "audioPlay failed: " + e);
            return 0;
        }
    }

    // Completion/error teardown: drop the player from the pool and
    // release it. The id stays known to the runner (its Crystal-side
    // record remains) — an absent player just reports "not playing".
    private static void audioRelease(android.media.MediaPlayer p) {
        synchronized (sAudio) {
            for (java.util.Iterator<java.util.Map.Entry<Integer,
                     android.media.MediaPlayer>> it = sAudio.entrySet().iterator();
                 it.hasNext(); ) {
                if (it.next().getValue() == p) it.remove();
            }
        }
        try { p.release(); } catch (Exception e) { }
    }

    public static void audioStop(int id) {
        android.media.MediaPlayer p;
        synchronized (sAudio) {
            p = sAudio.remove(id);
            sAudioPaused.remove(id);
        }
        if (p == null) return;
        try { p.stop(); } catch (Exception e) { }
        p.release();
    }

    public static void audioStopAll() {
        synchronized (sAudio) {
            for (android.media.MediaPlayer p : sAudio.values()) {
                try { p.stop(); } catch (Exception e) { }
                p.release();
            }
            sAudio.clear();
            sAudioPaused.clear();
        }
    }

    public static void audioSetVolume(int id, float v) {
        synchronized (sAudio) {
            android.media.MediaPlayer p = sAudio.get(id);
            if (p != null) {
                try { p.setVolume(v, v); } catch (Exception e) { }
            }
        }
    }

    public static void audioPause(int id) {
        synchronized (sAudio) {
            if (sAudio.containsKey(id)) sAudioPaused.add(id);
            android.media.MediaPlayer p = sAudio.get(id);
            if (p != null) {
                try { p.pause(); } catch (Exception e) { }
            }
        }
    }

    public static void audioResume(int id) {
        synchronized (sAudio) {
            sAudioPaused.remove(id);
            android.media.MediaPlayer p = sAudio.get(id);
            if (p != null) {
                try { p.start(); } catch (Exception e) { }
            }
        }
    }

    // "In flight" semantics, not literally isPlaying(): 1 while the
    // player lives in the pool and isn't explicitly paused — INCLUDING
    // the async-prepare window (prepareAsync's isPlaying() is false
    // there; the port contract needs play → playing? to hold from the
    // first frame, the app clears its preview state on the first
    // false). 0 after completion/error/stop (the player is gone) or
    // pause.
    public static int audioPlaying(int id) {
        synchronized (sAudio) {
            return (sAudio.containsKey(id) && !sAudioPaused.contains(id)) ? 1 : 0;
        }
    }

    // Позиция/длительность в мс; -1 = неизвестно (плеера нет или отказ).
    public static int audioCursor(int id) {
        synchronized (sAudio) {
            android.media.MediaPlayer p = sAudio.get(id);
            try { return p != null ? p.getCurrentPosition() : -1; }
            catch (Exception e) { return -1; }
        }
    }

    public static int audioLength(int id) {
        synchronized (sAudio) {
            android.media.MediaPlayer p = sAudio.get(id);
            try { return p != null ? p.getDuration() : -1; }
            catch (Exception e) { return -1; }
        }
    }

    public static String audioLastError() {
        return sAudioLastError;
    }
}
