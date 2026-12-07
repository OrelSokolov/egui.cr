// egui-cr alarm ring receiver (system_ports/alarm.cr SoundAlarm): the
// delivery endpoint of AlarmManager.setAlarmClock — fires in Doze with
// the CPU woken, so everything it does must be short and synchronous:
// grab a PARTIAL_WAKE_LOCK (the CPU must stay on while the ring FGS
// starts and the sound plays — an FGS alone keeps the process alive,
// not the CPU), start EguiCrAlarmService with the alarm id, done.
//
// The background startForegroundService is permitted here: the
// setAlarmClock delivery puts the app on the system's temporary
// allowlist (the same mechanism a notification tap uses).
//
// Requires the app to ship the octo.yml `alarm` capability
// (USE_EXACT_ALARM + WAKE_LOCK + USE_FULL_SCREEN_INTENT +
// FOREGROUND_SERVICE_MEDIA_PLAYBACK); the bridge refuses to arm
// without it, so this receiver never fires on a build that lacks the
// permissions.
package com.eguicr.ime;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.PowerManager;

public class EguiCrAlarmReceiver extends BroadcastReceiver {
    static final String ACTION_FIRE = "com.eguicr.ime.alarm.FIRE";
    // 10 minutes: enough for the longest ring; the lock self-releases
    // even if the app-side "complete" never arrives (a crash mid-ring).
    static final long WAKE_TIMEOUT_MS = 10 * 60 * 1000;

    private static PowerManager.WakeLock sWakeLock;

    // The CPU hold across the ring. Reference-counted off: acquire from
    // the receiver thread, release from the service teardown (or
    // onDestroy) — one logical hold, not per-start nesting.
    static synchronized void acquireWake(Context ctx) {
        if (sWakeLock != null && sWakeLock.isHeld()) return;
        PowerManager pm = (PowerManager) ctx.getApplicationContext()
            .getSystemService(Context.POWER_SERVICE);
        sWakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,
                                   "egui_cr:alarm");
        sWakeLock.setReferenceCounted(false);
        sWakeLock.acquire(WAKE_TIMEOUT_MS);
    }

    static synchronized void releaseWake() {
        if (sWakeLock != null && sWakeLock.isHeld()) sWakeLock.release();
    }

    @Override public void onReceive(Context ctx, Intent intent) {
        if (intent == null || !ACTION_FIRE.equals(intent.getAction())) return;
        String id = intent.getStringExtra("id");
        acquireWake(ctx);
        try {
            Intent svc = new Intent(ctx, EguiCrAlarmService.class);
            svc.putExtra("id", id == null ? "" : id);
            ctx.startForegroundService(svc);
        } catch (Exception e) {
            android.util.Log.i("egui_cr", "alarm service start failed: " + e);
            releaseWake();
        }
    }
}
