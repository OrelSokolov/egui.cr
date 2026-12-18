// egui-cr MobileTray service (system_ports/mobile_tray.cr): the tray's
// mobile twin — a persistent block in the notification area backed by
// this foreground service (the FGS is what keeps the process alive
// against the background freeze/kill while an app timer runs).
//
// The whole visible state travels as ONE bundle from Crystal (the
// sysport JNI surface → EguiCrActivity.mobileTrayStart/Update): title,
// text, and the actions as "id:title" lines. Every update re-posts the
// notification from the fresh bundle — no incremental diffing here.
//
// Interaction contract:
//   * tap on the block body → open the app (content intent, built-in,
//     never a click in the port);
//   * tap on an action button → this service (PendingIntent.getService,
//     the notification touch puts the process on the system's temporary
//     allowlist, so the background startService is permitted) →
//     EguiCrActivity.nativeTrayClick(id) → sys ring → drained by
//     Android.pump between frames. Exception: id 0 is the reserved
//     "open the app" action — its slot carries the content intent and
//     produces no click at all.
//
// Requires the app to ship the FOREGROUND_SERVICE (+ _SPECIAL_USE on
// API 34+) permissions — octo.yml `foreground_service`; the static
// bridge pre-checks them and reports false (a refusal, not a crash)
// when they are missing.
package com.eguicr.ime;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.IBinder;
import android.view.View;
import android.widget.RemoteViews;

public class EguiCrTrayService extends Service {
    static final String CHANNEL_ID = "egui_cr_tray";
    static final String ACTION_ITEM = "com.eguicr.ime.tray.ITEM";
    static final String ACTION_REFRESH = "com.eguicr.ime.tray.REFRESH";
    static final int NOTIFICATION_ID = 1001;

    // Lock-screen visibility (Notification.VISIBILITY_*, raw values):
    // settable through the static bridge before or while the service
    // runs. Default PUBLIC — the block carries an app timer countdown,
    // the thing a user glances at without unlocking. Channels are
    // immutable once created, so a change rebuilds the channel (see
    // buildNotification).
    static int sLockVisibility = Notification.VISIBILITY_PUBLIC;

    // True while the service is running (onCreate/onDestroy) — gates the
    // live-update path below: before the first start the statics are
    // merely stored, never an FGS start of their own (that would post an
    // empty block).
    private static boolean sLive = false;

    // The running service instance (onCreate/onDestroy) — the static
    // bridge's live-update path needs it to re-post its notification.
    private static EguiCrTrayService sInstance = null;

    private String mTitle = "";
    private String mText = "";
    private String mActions = "";

    // ── static bridge surface (JNI, sokol loop thread) ──────────────

    public static void setLockVisibility(int visibility) {
        sLockVisibility = visibility;
        if (!sLive) return;
        // Live: re-post directly (notify, NOT startForegroundService —
        // that re-arms the FGS obligation, see update()).
        EguiCrTrayService s = sInstance;
        if (s == null) return;
        try {
            NotificationManager nm = (NotificationManager)
                s.getSystemService(NOTIFICATION_SERVICE);
            nm.notify(NOTIFICATION_ID, s.buildNotification());
        } catch (Exception e) {
            android.util.Log.i("egui_cr",
                "mobileTrayLockVisibility re-post failed: " + e);
        }
    }

    public static boolean start(String title, String text, String actions) {
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return false;
        if (!fgsPermissionsOk(a)) return false;
        // API 33+: the block is silently hidden until POST_NOTIFICATIONS
        // is granted — ask now (the service runs regardless; the block
        // appears once the user grants, on the next update).
        if (Build.VERSION.SDK_INT >= 33
                && a.checkSelfPermission(
                       android.Manifest.permission.POST_NOTIFICATIONS)
                   != PackageManager.PERMISSION_GRANTED) {
            a.requestPermissions(
                new String[]{android.Manifest.permission.POST_NOTIFICATIONS},
                1003);
        }
        try {
            a.startForegroundService(trayIntent(a, title, text, actions, 0));
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "mobileTrayStart failed: " + e);
            return false;
        }
    }

    public static boolean update(String title, String text, String actions) {
        // LIVE service: re-post the notification DIRECTLY. Going through
        // startForegroundService here would RE-ARM the must-call-
        // startForeground obligation on EVERY content change (the port
        // pushes at ~0.5 s intervals; job scans re-post every few
        // seconds) — in a backgrounded, cgroup-throttled process the
        // service start lags past the 5-s deadline and the system kills
        // the process with ForegroundServiceDidNotStartInTimeException
        // (the observed background crash). NotificationManager.notify on
        // the FGS's own id updates the standing block with no FGS
        // contract at all.
        EguiCrTrayService s = sInstance;
        if (s != null) {
            try {
                s.mTitle = title;
                s.mText = text;
                s.mActions = actions;
                NotificationManager nm = (NotificationManager)
                    s.getSystemService(NOTIFICATION_SERVICE);
                nm.notify(NOTIFICATION_ID, s.buildNotification());
                return true;
            } catch (Exception e) {
                android.util.Log.i("egui_cr", "mobileTrayUpdate failed: " + e);
                return false;
            }
        }
        // Not live: the cold path — a real service start.
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return false;
        try {
            a.startForegroundService(trayIntent(a, title, text, actions, 0));
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "mobileTrayUpdate failed: " + e);
            return false;
        }
    }

    public static boolean stop() {
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return false;
        a.stopService(new Intent(a, EguiCrTrayService.class));
        return true;
    }

    private static Intent trayIntent(EguiCrActivity a, String title,
                                     String text, String actions, int id) {
        Intent i = new Intent(a, EguiCrTrayService.class);
        i.putExtra("title", title);
        i.putExtra("text", text);
        i.putExtra("actions", actions);
        return i;
    }

    // The start is refused before it can violate the startForeground
    // contract: without the permissions Android would raise inside
    // onStartCommand and the watchdog crash ("did not then call
    // startForeground") would take the whole process down.
    private static boolean fgsPermissionsOk(EguiCrActivity a) {
        return a.checkSelfPermission("android.permission.FOREGROUND_SERVICE")
                   == PackageManager.PERMISSION_GRANTED
            && (Build.VERSION.SDK_INT < 34
                || a.checkSelfPermission(
                       "android.permission.FOREGROUND_SERVICE_SPECIAL_USE")
                       == PackageManager.PERMISSION_GRANTED);
    }

    // ── service ─────────────────────────────────────────────────────

    @Override public void onCreate() {
        super.onCreate();
        sLive = true;
        sInstance = this;
        // Satisfy the FGS obligation at the EARLIEST possible moment.
        // When the system re-delivers a start into a fresh process (the
        // previous one died with the service started — crash, engine
        // clean-exit, install-over-live-app), the must-call-startForeground
        // deadline may already be expired: CreateService and the timeout
        // exception race on the main thread. onStartCommand's startForeground
        // is one message too late in that race; one straight from onCreate
        // gets the binder call out first. The empty-state block lives
        // milliseconds — the real bundle re-posts from onStartCommand.
        try {
            startForeground(NOTIFICATION_ID, buildNotification());
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "onCreate startForeground: " + e);
        }
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        sLive = true;
        if (intent != null && ACTION_ITEM.equals(intent.getAction())) {
            int id = intent.getIntExtra("id", 0);
            android.util.Log.i("egui_cr", "mobile tray click: " + id);
            EguiCrActivity.nativeTrayClick(id);
            // NOT_STICKY (both returns): a sticky restart would re-create
            // the service in a cold-starting process with the bundle state
            // lost (an empty block), and the restart still owes the system
            // a prompt startForeground — a slow cold start then trips the
            // "did not then call Service.startForeground()" watchdog and
            // kills the process again, a crash loop after a native crash.
            // The app rebuilds its whole tray/BGT surface at boot anyway.
            return START_NOT_STICKY;
        }
        if (intent != null) {
            String t = intent.getStringExtra("title");
            if (t != null) mTitle = t;
            String x = intent.getStringExtra("text");
            if (x != null) mText = x;
            String ac = intent.getStringExtra("actions");
            if (ac != null) mActions = ac;
        }
        try {
            startForeground(NOTIFICATION_ID, buildNotification());
        } catch (Exception e) {
            // Type not declared / policy refusal — remove the service
            // quietly; the port already reported the refusal upstream.
            android.util.Log.i("egui_cr", "startForeground failed: " + e);
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    private Notification buildNotification() {
        NotificationManager nm = (NotificationManager)
            getSystemService(NOTIFICATION_SERVICE);
        // IMPORTANCE_LOW: a standing status block — no sound, no
        // heads-up, no lock-screen peek; it lives quietly in the shade.
        // Lock-screen visibility lives on the channel (plus the
        // notification's own, matching). Channels are immutable once
        // created, and the system forbids deleting a channel the
        // running FGS still posts on (SecurityException) — so each
        // visibility gets its own channel id (raw VISIBILITY_* in the
        // name, three values max); a change just posts on the new one.
        String channelId = CHANNEL_ID + "_v" + sLockVisibility;
        if (nm.getNotificationChannel(channelId) == null) {
            NotificationChannel ch = new NotificationChannel(
                channelId, "App tray", NotificationManager.IMPORTANCE_LOW);
            ch.setLockscreenVisibility(sLockVisibility);
            nm.createNotificationChannel(ch);
        }

        Intent open = new Intent(this, EguiCrActivity.class);
        open.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                      | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        PendingIntent openPi = PendingIntent.getActivity(this, 0, open,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        // The action slots are our own RemoteViews, NOT Notification
        //.addAction: several shells (vivo's among them) fold stock
        // non-media actions behind the expand chevron, which buries
        // the whole point of the tray — the action tap must be there
        // in the COLLAPSED block. Up to three slots (Android's cap).
        Notification.Builder b = new Notification.Builder(this, channelId)
            .setSmallIcon(getApplicationInfo().icon)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setVisibility(sLockVisibility)
            .setContentIntent(openPi)
            .setContentTitle(mTitle)
            .setContentText(mText);

        RemoteViews rv = new RemoteViews(getPackageName(),
            resId("layout", "egui_tray_notification"));
        rv.setTextViewText(resId("id", "egui_tray_title"), mTitle);
        rv.setTextViewText(resId("id", "egui_tray_text"), mText);
        int[] slots = {resId("id", "egui_tray_action1"),
                       resId("id", "egui_tray_action2"),
                       resId("id", "egui_tray_action3")};
        for (int slot : slots) rv.setViewVisibility(slot, View.GONE);
        int shown = 0;
        if (mActions != null && !mActions.isEmpty()) {
            for (String line : mActions.split("\n")) {
                if (shown >= slots.length) break;
                int colon = line.indexOf(':');
                if (colon <= 0) continue;
                int id;
                try {
                    id = Integer.parseInt(line.substring(0, colon));
                } catch (NumberFormatException e) {
                    continue;
                }
                String title = line.substring(colon + 1);
                if (title.isEmpty()) continue;
                // id 0 is the reserved "open the app" action: the slot
                // gets the content intent (tap opens the activity) and
                // NO click is forwarded through the port — the launch
                // itself is the response, so there is nothing to drain.
                PendingIntent pi;
                if (id == 0) {
                    pi = openPi;
                } else {
                    Intent i = new Intent(this, EguiCrTrayService.class)
                        .setAction(ACTION_ITEM).putExtra("id", id);
                    // requestCode = id keeps one PendingIntent per action.
                    pi = PendingIntent.getService(this, id, i,
                        PendingIntent.FLAG_UPDATE_CURRENT
                        | PendingIntent.FLAG_IMMUTABLE);
                }
                rv.setTextViewText(slots[shown], title);
                rv.setOnClickPendingIntent(slots[shown], pi);
                rv.setViewVisibility(slots[shown], View.VISIBLE);
                shown++;
            }
        }
        b.setCustomContentView(rv)
         .setCustomBigContentView(rv)
         .setStyle(new Notification.DecoratedCustomViewStyle());
        return b.build();
    }

    // The build does not generate an R class (aapt -F packaging), so
    // resources are looked up by name; all names are framework-owned.
    private int resId(String type, String name) {
        int id = getResources().getIdentifier(name, type, getPackageName());
        if (id == 0) {
            throw new IllegalStateException(
                "missing egui tray resource: " + type + "/" + name);
        }
        return id;
    }

    @Override public void onDestroy() {
        sLive = false;
        sInstance = null;
        // stopService path: drop the block from the shade too.
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }

    @Override public IBinder onBind(Intent intent) {
        return null;
    }
}
