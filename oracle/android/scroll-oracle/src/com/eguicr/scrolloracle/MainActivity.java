package com.eguicr.scrolloracle;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.view.Choreographer;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileWriter;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * Native-Android scroll oracle — the twin of egui.cr's ScrollOracle app
 * (octo project) and the android continuation of the mac pair
 * (examples/native_scroll.m + examples/egui_scroll.cr). The SAME striped
 * content (200 rows × 28dp) under a plain platform ScrollView; Record
 * captures every MotionEvent (finger x/y, monotonic seconds) plus a
 * per-frame scrollY sample (Choreographer) into a JSON file in the app's
 * external files dir — pull it with adb, feed it to the egui twin for
 * replay (ScrollRecorder touch mode), overlay the two offset curves with
 * scripts/compare_touch.py. Same strip rule as ScrollRecorder: on save
 * everything before the last >=1 s idle gap is dropped.
 */
public class MainActivity extends Activity {
    private static final int ROWS = 200;
    private static final float ROW_H_DP = 28f;
    private static final int BAR_H_DP = 44;
    private static final int STRIPE_A = 0xFFD9E6FF;
    private static final int STRIPE_B = 0xFFFFFFFF;
    private static final int TEXT_C = 0xFF1E1E1E;

    private ScrollView scroll;
    private TextView status;

    private boolean recording = false;
    private long t0 = 0; // System.nanoTime() epoch of this capture
    private JSONArray events = new JSONArray();
    private JSONArray offsets = new JSONArray();

    private float dp(float v) {
        return v * getResources().getDisplayMetrics().density;
    }

    private double now() {
        return (System.nanoTime() - t0) / 1e9;
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().setFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN,
                WindowManager.LayoutParams.FLAG_FULLSCREEN);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);

        // --- top bar: Record / Stop&Save + status (the egui twin has
        // the same 44pt bar above its ScrollArea) -----------------------
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);

        Button record = new Button(this, null, 0);
        record.setText("Record");
        record.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { startRecording(); }
        });
        bar.addView(record);

        Button stop = new Button(this, null, 0);
        stop.setText("Stop&Save");
        stop.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { stopAndSave(); }
        });
        bar.addView(stop);

        status = new TextView(this);
        status.setText("idle  ev:0  off:0");
        status.setTextColor(TEXT_C);
        status.setPadding((int) dp(8), 0, (int) dp(8), 0);
        bar.addView(status, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        root.addView(bar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, (int) dp(BAR_H_DP)));

        // --- content: the same striped list the egui twin paints -------
        // Full-height 28dp stripes — the egui twin paints the whole slot
        // (ROW_H, no gap), so there are no "border lines" on either side.
        LinearLayout list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        for (int i = 0; i < ROWS; i++) {
            TextView row = new TextView(this);
            row.setText("row " + i);
            row.setTextSize(13);
            row.setTextColor(TEXT_C);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding((int) dp(12), 0, 0, 0);
            row.setBackgroundColor(i % 2 == 0 ? STRIPE_A : STRIPE_B);
            list.addView(row, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, (int) dp(ROW_H_DP)));
        }

        scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.addView(list, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));
        root.addView(scroll, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        setContentView(root);

        // The finger stream: observe without consuming (false → the
        // ScrollView keeps its own drag/fling handling). Coordinates are
        // RAW screen px — the window is fullscreen immersive, so screen
        // space == the egui window's px space the replay divides by dpr.
        scroll.setOnTouchListener(new View.OnTouchListener() {
            @Override public boolean onTouch(View v, MotionEvent e) {
                if (recording) recordTouch(e);
                return false;
            }
        });
    }

    private void startRecording() {
        events = new JSONArray();
        offsets = new JSONArray();
        t0 = System.nanoTime();
        recording = true;
        Choreographer.getInstance().postFrameCallback(frameSampler);
        status.setText("recording…  ev:0  off:0");
    }

    private void stopAndSave() {
        recording = false;
        Choreographer.getInstance().removeFrameCallback(frameSampler);
        strip();
        File dir = getExternalFilesDir(null);
        File out = new File(dir, "scroll_native.json");
        String msg;
        try {
            JSONObject doc = new JSONObject();
            doc.put("app", "native");
            doc.put("t0", System.currentTimeMillis() / 1000.0);
            doc.put("kind", "touch");
            doc.put("events", events);
            doc.put("offsets", offsets);
            FileWriter w = new FileWriter(out);
            w.write(doc.toString());
            w.close();
            msg = "saved " + events.length() + " ev, " + offsets.length()
                    + " off → " + out.getPath();
        } catch (Exception ex) {
            msg = "save FAILED: " + ex;
        }
        status.setText(msg);
    }

    // Actions mirror ScrollRecorder: 0=down 1=move 2=up 3=cancel; other
    // masked actions (secondary-finger down/up) don't exist in a
    // single-finger oracle — dropped.
    private void recordTouch(MotionEvent e) {
        int action;
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:   action = 0; break;
            case MotionEvent.ACTION_MOVE:   action = 1; break;
            case MotionEvent.ACTION_UP:     action = 2; break;
            case MotionEvent.ACTION_CANCEL: action = 3; break;
            default: return;
        }
        try {
            JSONObject ev = new JSONObject();
            ev.put("t", now());
            ev.put("x", e.getRawX());
            ev.put("y", e.getRawY());
            ev.put("action", action);
            ev.put("inj", 0);
            events.put(ev);
            status.setText(String.format(Locale.US,
                    "recording…  ev:%d  off:%d",
                    events.length(), offsets.length()));
        } catch (Exception ignored) {
        }
    }

    // One offset sample per rendered frame — what was actually ON SCREEN
    // at each vsync (getScrollY), the honest staircase for the overlay.
    // The status label ticks here too: after the finger lifts a fling
    // produces NO touch events, and the counters must keep moving so the
    // capture looks alive.
    private final Choreographer.FrameCallback frameSampler =
            new Choreographer.FrameCallback() {
                @Override public void doFrame(long frameTimeNanos) {
                    if (!recording) return;
                    try {
                        JSONObject off = new JSONObject();
                        off.put("t", now());
                        off.put("y", scroll.getScrollY());
                        offsets.put(off);
                        status.setText(String.format(Locale.US,
                                "recording…  ev:%d  off:%d",
                                events.length(), offsets.length()));
                    } catch (Exception ignored) {
                    }
                    Choreographer.getInstance().postFrameCallback(this);
                }
            };

    // Strip: drop everything before the last >=1 s idle gap (the same
    // rule as ScrollRecorder/compare_scroll.py) — pre-record idle
    // history never pollutes the capture.
    private void strip() {
        List<double[]> marks = new ArrayList<>();
        for (int i = 0; i < events.length(); i++) {
            try {
                marks.add(new double[]{events.getJSONObject(i).getDouble("t"), 0});
            } catch (Exception ignored) {
            }
        }
        for (int i = 0; i < offsets.length(); i++) {
            try {
                marks.add(new double[]{offsets.getJSONObject(i).getDouble("t"), 1});
            } catch (Exception ignored) {
            }
        }
        if (marks.size() < 2) return;
        marks.sort((a, b) -> Double.compare(a[0], b[0]));
        double cut = -1.0;
        for (int i = 1; i < marks.size(); i++) {
            if (marks.get(i)[0] - marks.get(i - 1)[0] >= 1.0) {
                cut = marks.get(i - 1)[0];
            }
        }
        if (cut < 0.0) return;
        JSONArray ev2 = new JSONArray(), off2 = new JSONArray();
        try {
            for (int i = 0; i < events.length(); i++) {
                if (events.getJSONObject(i).getDouble("t") > cut) ev2.put(events.get(i));
            }
            for (int i = 0; i < offsets.length(); i++) {
                if (offsets.getJSONObject(i).getDouble("t") > cut) off2.put(offsets.get(i));
            }
        } catch (Exception ignored) {
        }
        events = ev2;
        offsets = off2;
    }
}
