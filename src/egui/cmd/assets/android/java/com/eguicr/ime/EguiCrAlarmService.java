// egui-cr alarm ring service (system_ports/alarm.cr SoundAlarm): the
// wake-and-ring FGS. The receiver (EguiCrAlarmReceiver) starts it on
// AlarmManager delivery; the service posts the alarm notification —
// IMPORTANCE_HIGH + a full-screen intent, so with the screen locked the
// app's ring surface comes up over the lockscreen — plays the ring
// sound ITSELF right away (the path is primed at arm time: a delivery
// can land while the app process is cold-booting or its loop parked —
// the ring must never wait for a frame), then fires the alarm id into
// Crystal (nativeAlarmFire → sys ring → Alarm.fire) so the app-side
// ring state and the ringing route wake up when the loop does, and
// stays foreground while the ring lives. The CPU hold lives on the
// receiver's static wakelock; teardown ("complete" from the app, or
// onDestroy) releases it.
//
// The FGS type is mediaPlayback (manifest template): the ring is sound
// playback by any OS definition, and the typed start is what keeps the
// session unthrottled on API 34+. Requires the octo.yml `alarm`
// capability — the static bridge reports false (a refusal, not a
// crash) when the permissions are missing.
package com.eguicr.ime;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.media.AudioAttributes;
import android.media.MediaPlayer;
import android.os.Build;
import android.os.IBinder;

public class EguiCrAlarmService extends Service {
    static final String CHANNEL_ID = "egui_cr_alarm";
    static final int NOTIFICATION_ID = 1002;

    // True while the service is running — complete() tears down only
    // then (a complete arriving after onDestroy is a no-op).
    private static boolean sLive = false;

    // Application context captured at onCreate: complete() may arrive
    // after the activity is gone (ring teardown from the pump thread
    // while the process keeps the FGS alive) — the tray bridge keys
    // everything off EguiCrActivity.instance, an alarm teardown cannot.
    private static Context sAppCtx;

    // The ring sound (MediaPlayer, USAGE_ALARM): the wake-and-ring
    // playback lives HERE, inside the FGS — platform MediaPlayer on
    // the alarm lane sidesteps the OpenSL/AAudio device-init refusals
    // some vendors (Vivo iManager &c) impose on native-activity apps
    // in the background, and it runs even if the app's frame loop is
    // parked (the service was started by the receiver regardless).
    private static MediaPlayer sPlayer;

    // Причина последнего отказа playSound (null — успех или ничего не
    // играли): без adb это единственная видимость сбоя MediaPlayer на
    // устройстве — читается JNI-гетом egui_cr_android_alarm_last_error.
    private static String sLastError;

    // The ring sound path primed by the app at arm time (alarm_arm →
    // EguiCrActivity.alarmSetSoundPath → here): onStartCommand plays it
    // immediately — the ring must not depend on the app's frame loop
    // being alive at delivery (cold-booted or parked process included).
    // Cleared never — a stale path only matters if the app re-primes it.
    private static volatile String sSoundPath;

    public static void setSoundPath(String path) {
        sSoundPath = path;
    }

    public static boolean playSound(String path) {
        stopSound();
        Context ctx = sAppCtx;
        if (ctx == null) {
            sLastError = "сервис будильника не жив (нет контекста)";
            return false;
        }
        try {
            MediaPlayer p = new MediaPlayer();
            p.setAudioAttributes(new android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_ALARM)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build());
            p.setDataSource(path);
            p.setLooping(true);
            p.prepare();
            p.start();
            sPlayer = p;
            sLastError = null;
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "alarm sound play failed: " + e);
            sLastError = e.toString();
            p_release();
            return false;
        }
    }

    public static String lastSoundError() {
        return sLastError;
    }

    public static boolean stopSound() {
        p_release();
        return true;
    }

    public static int soundPlaying() {
        MediaPlayer p = sPlayer;
        return (p != null && p.isPlaying()) ? 1 : 0;
    }

    private static void p_release() {
        MediaPlayer p = sPlayer;
        sPlayer = null;
        if (p != null) {
            try { p.stop(); } catch (Exception e) { }
            p.release();
        }
    }

    // ── static bridge surface (JNI, sokol loop thread → forwarded
    //    through EguiCrActivity like the tray bridge) ────────────────

    // Arm alarm `id` at the wall-clock ms `atMs`. sound=true →
    // setAlarmClock: Doze-proof by design, shows the system alarm icon,
    // and its delivery is what allows the background FGS start.
    // sound=false → setExactAndAllowWhileIdle(RTC_WAKEUP) for the plain
    // (silent) scheduling the port's non-sound surface uses. Returns
    // false when the platform refuses (missing permission).
    public static boolean arm(String id, long atMs, boolean sound) {
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return false;
        AlarmManager am = (AlarmManager)
            a.getSystemService(Context.ALARM_SERVICE);
        if (Build.VERSION.SDK_INT >= 31 && !am.canScheduleExactAlarms())
            return false;
        PendingIntent pi = firePending(a, id);
        try {
            if (sound) {
                // The full-screen intent is also the AlarmClockInfo
                // "show intent" — the tap target of the system clock
                // icon and the lockscreen bring-up of the ring UI.
                Intent show = new Intent(a, EguiCrActivity.class);
                show.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                              | Intent.FLAG_ACTIVITY_SINGLE_TOP);
                PendingIntent showPi = PendingIntent.getActivity(a, 0, show,
                    PendingIntent.FLAG_UPDATE_CURRENT
                    | PendingIntent.FLAG_IMMUTABLE);
                am.setAlarmClock(new AlarmManager.AlarmClockInfo(atMs,
                    showPi), pi);
            } else {
                am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMs,
                                             pi);
            }
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "alarm arm failed: " + e);
            return false;
        }
    }

    public static boolean cancel(String id) {
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return false;
        AlarmManager am = (AlarmManager)
            a.getSystemService(Context.ALARM_SERVICE);
        am.cancel(firePending(a, id));
        return true;
    }

    // Exact-alarm grant state for the bundle (0 not grantable now /
    // 1 granted; pre-12 exact alarms were always granted).
    public static int status() {
        if (Build.VERSION.SDK_INT < 31) return 1;
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return 0;
        AlarmManager am = (AlarmManager)
            a.getSystemService(Context.ALARM_SERVICE);
        return am.canScheduleExactAlarms() ? 1 : 0;
    }

    // The settings page for the exact-alarm grant (USE_EXACT_ALARM is
    // auto-granted to alarm apps; this path matters for fallback builds
    // carrying SCHEDULE_EXACT_ALARM instead).
    public static boolean request() {
        if (Build.VERSION.SDK_INT < 31) return false;
        EguiCrActivity a = EguiCrActivity.instance;
        if (a == null) return false;
        try {
            a.startActivity(new Intent(
                android.provider.Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                android.net.Uri.fromParts("package", a.getPackageName(),
                                          null)));
            return true;
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "alarm request failed: " + e);
            return false;
        }
    }

    // Ring teardown from the app (dismiss/stop): drop the block from
    // the shade, stop the FGS, release the CPU hold. Runs on whatever
    // app thread delivered the dismiss — NotificationManager and
    // stopService are thread-safe.
    public static boolean complete() {
        Context ctx = sAppCtx;
        if (ctx != null) {
            NotificationManager nm = (NotificationManager)
                ctx.getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm != null) nm.cancel(NOTIFICATION_ID);
        }
        EguiCrActivity a = EguiCrActivity.instance;
        if (a != null && sLive)
            a.stopService(new Intent(a, EguiCrAlarmService.class));
        sLive = false;
        EguiCrAlarmReceiver.releaseWake();
        return true;
    }

    // ── service ─────────────────────────────────────────────────────

    @Override public int onStartCommand(Intent intent, int flags,
                                       int startId) {
        sAppCtx = getApplicationContext();
        String id = intent != null ? intent.getStringExtra("id") : "";
        try {
            Notification n = buildNotification();
            if (Build.VERSION.SDK_INT >= 29)
                startForeground(NOTIFICATION_ID, n,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);
            else
                startForeground(NOTIFICATION_ID, n);
        } catch (Exception e) {
            // Type not declared / policy refusal — tear down quietly;
            // the port already reported the refusal upstream.
            android.util.Log.i("egui_cr", "alarm startForeground failed: "
                + e);
            sLive = false;
            EguiCrAlarmReceiver.releaseWake();
            stopSelf();
            return START_NOT_STICKY;
        }
        sLive = true;
        // Ring NOW: the service is the one component guaranteed alive at
        // delivery — the app process may be cold-booting (killed between
        // arm and fire) or its loop parked. playSound is idempotent, and
        // the app-side ring start skips its own alarm_play while this
        // player runs (the frame only watches/restarts it).
        String ring = sSoundPath;
        if (ring != null && !ring.isEmpty()) playSound(ring);
        // After startForeground: the fire lands in Crystal's sys ring
        // (and wakes the loop's doorbell) — the frame whose pump drains
        // it runs the port's job: ring state, the ringing route, the
        // dismiss slider. Never call Crystal from here directly (UI
        // thread discipline).
        EguiCrActivity.nativeAlarmFire(id == null ? "" : id);
        // One-shot delivery: a process restart must not re-ring a
        // fired alarm (the port owns re-arming after that).
        return START_NOT_STICKY;
    }

    private Notification buildNotification() {
        NotificationManager nm = (NotificationManager)
            getSystemService(NOTIFICATION_SERVICE);
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            // IMPORTANCE_HIGH: the ring is heads-up material, unlike
            // the tray's quiet standing block.
            NotificationChannel ch = new NotificationChannel(CHANNEL_ID,
                "Alarm", NotificationManager.IMPORTANCE_HIGH);
            ch.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
            nm.createNotificationChannel(ch);
        }

        // Full-screen intent: with the screen locked the activity comes
        // up over the lockscreen (granted for alarm apps by
        // USE_FULL_SCREEN_INTENT); unlocked, the notification heads-up
        // takes its place.
        Intent full = new Intent(this, EguiCrActivity.class);
        // The extra EguiCrActivity gates its show-when-locked/turn-
        // screen-on flags on: only this launch path may ring over the
        // keyguard (a plain launch of the same activity must not).
        full.putExtra("egui_cr_alarm_ring", true);
        full.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                      | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        PendingIntent fullPi = PendingIntent.getActivity(this, 0, full,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        // The build does not generate an R class (aapt -F packaging) —
        // resources by name, like the tray service.
        String label = (String) getApplicationInfo()
            .loadLabel(getPackageManager());

        return new Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(getApplicationInfo().icon)
            .setOngoing(true)
            .setOnlyAlertOnce(false)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_ALARM)
            .setContentTitle(label)
            .setContentIntent(fullPi)
            .setFullScreenIntent(fullPi, true)
            .build();
    }

    @Override public void onDestroy() {
        sLive = false;
        p_release();
        EguiCrAlarmReceiver.releaseWake();
        // The ring notification goes with the service (stopService via
        // complete already cancels it; the crash/teardown path here
        // must not leave a stale block in the shade).
        NotificationManager nm = (NotificationManager)
            getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) nm.cancel(NOTIFICATION_ID);
        super.onDestroy();
    }

    @Override public IBinder onBind(Intent intent) {
        return null;
    }

    // One PendingIntent per alarm id (requestCode = id hash) — the same
    // id re-arms in place, distinct ids coexist in AlarmManager.
    private static PendingIntent firePending(EguiCrActivity a, String id) {
        Intent i = new Intent(a, EguiCrAlarmReceiver.class)
            .setAction(EguiCrAlarmReceiver.ACTION_FIRE)
            .putExtra("id", id);
        return PendingIntent.getBroadcast(a, id.hashCode(), i,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }
}
