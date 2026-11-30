package com.eguicr.inputsoracle;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ValueAnimator;
import android.app.Activity;
import android.os.Bundle;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.VelocityTracker;
import android.view.View;
import android.view.ViewGroup;
import android.view.animation.DecelerateInterpolator;
import android.view.animation.OvershootInterpolator;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

/**
 * Native-Android oracle for "many inputs": 50 plain EditTexts in a
 * ScrollView, and a bottom button that opens a Material-3-style MODAL
 * BOTTOM SHEET (slides up from the bottom edge over a dimmed scrim,
 * 28dp rounded top, drag handle; closes on scrim tap or by dragging/
 * flinging the handle down — spring snaps it back on a short tug).
 *
 * Everything is stock platform widgets + hand-rolled sheet (no AndroidX
 * in this repo's no-Gradle pipeline); the point is a behavioral
 * reference for the egui.cr BottomSheet — focus/IME resize, scroll,
 * sheet gestures. Companion for the egui.cr inputs work; see oracle/.
 */
public class MainActivity extends Activity {
    private static final int SHEET_RADIUS_DP = 28;
    private static final int SCRIM = 0x61000000; // 38% black, M3 scrim

    private int dp(float v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }

    // Overlay state (null = closed).
    private FrameLayout overlay;
    private LinearLayout sheet;
    private View scrim;
    private boolean dismissing = false;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        FrameLayout root = new FrameLayout(this);

        // --- content: scrollable list of 50 inputs + bottom button ----
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);

        LinearLayout list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(16);
        list.setPadding(pad, pad, pad, dp(96));

        for (int i = 1; i <= 50; i++) {
            EditText et = new EditText(this);
            et.setHint("Input " + i);
            et.setSingleLine(true);
            et.setImeOptions(EditorInfo.IME_ACTION_NEXT);
            list.addView(et, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT));
        }

        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.addView(list, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));
        content.addView(scroll, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        Button open = new Button(this);
        open.setText("Open modal with input");
        open.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { openSheet(); }
        });
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        bp.setMargins(pad, 0, pad, pad);
        content.addView(open, bp);

        root.addView(content, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT));

        setContentView(root);
    }

    // --- modal bottom sheet ------------------------------------------

    private void openSheet() {
        if (overlay != null) return; // already open (or animating out)

        overlay = new FrameLayout(this);

        scrim = new View(this);
        scrim.setBackgroundColor(SCRIM);
        scrim.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { closeSheet(); }
        });
        overlay.addView(scrim, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT));

        sheet = buildSheet();
        FrameLayout.LayoutParams sp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM);
        overlay.addView(sheet, sp);

        // Slide up + fade in (M3: eased decelerate).
        sheet.post(new Runnable() {
            @Override public void run() { animateOpen(); }
        });

        ((FrameLayout) getWindow().getDecorView()
                .findViewById(android.R.id.content)).addView(overlay,
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.MATCH_PARENT));
    }

    private LinearLayout buildSheet() {
        LinearLayout s = new LinearLayout(this);
        s.setOrientation(LinearLayout.VERTICAL);
        s.setBackgroundResource(R.drawable.sheet_bg);
        int pad = dp(24);
        s.setPadding(pad, dp(8), pad, pad);

        // Drag handle (32×4dp pill, M3).
        View handle = new View(this);
        handle.setBackgroundResource(R.drawable.handle_bg);
        LinearLayout.LayoutParams hp = new LinearLayout.LayoutParams(
                dp(32), dp(4));
        hp.gravity = Gravity.CENTER_HORIZONTAL;
        hp.topMargin = dp(8);
        hp.bottomMargin = dp(16);
        s.addView(handle, hp);

        TextView title = new TextView(this);
        title.setText("Modal");
        title.setTextSize(22);
        title.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams tp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        tp.bottomMargin = dp(12);
        s.addView(title, tp);

        final EditText input = new EditText(this);
        input.setHint("Modal input");
        input.setSingleLine(true);
        s.addView(input, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT));

        // OK / Cancel row.
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.END);

        Button cancel = new Button(this, null, 0);
        cancel.setText("Cancel");
        cancel.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) { closeSheet(); }
        });
        row.addView(cancel);

        Button ok = new Button(this, null, 0);
        ok.setText("OK");
        ok.setOnClickListener(new View.OnClickListener() {
            @Override public void onClick(View v) {
                Toast.makeText(MainActivity.this,
                        "entered: " + input.getText(), Toast.LENGTH_SHORT).show();
                closeSheet();
            }
        });
        row.addView(ok);

        LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        rp.topMargin = dp(16);
        s.addView(row, rp);

        attachDragGestures(s, handle, title);
        return s;
    }

    // Drag/fling-to-dismiss over the handle+title area; a short tug
    // springs back (the native BottomSheetBehavior feel).
    private void attachDragGestures(final LinearLayout s, View... grab) {
        for (View g : grab) {
            g.setOnTouchListener(new View.OnTouchListener() {
                float downY, dy;
                VelocityTracker vt;

                @Override public boolean onTouch(View v, MotionEvent e) {
                    switch (e.getActionMasked()) {
                        case MotionEvent.ACTION_DOWN:
                            if (dismissing) return false;
                            dy = 0;
                            downY = e.getRawY();
                            vt = VelocityTracker.obtain();
                            vt.addMovement(e);
                            return true;
                        case MotionEvent.ACTION_MOVE:
                            vt.addMovement(e);
                            dy = Math.max(0f, e.getRawY() - downY);
                            s.setTranslationY(dy);
                            scrim.setAlpha(1f - 0.5f * dy / s.getHeight());
                            return true;
                        case MotionEvent.ACTION_UP:
                        case MotionEvent.ACTION_CANCEL:
                            vt.addMovement(e);
                            vt.computeCurrentVelocity(1000);
                            float vy = vt.getYVelocity();
                            vt.recycle();
                            // M3 hide-on-fling ballpark (px/s, upward drag).
                            boolean fling = vy > dp(2200);
                            if (fling || dy > s.getHeight() * 0.4f) {
                                closeSheet();
                            } else {
                                snapBack(s, dy);
                            }
                            return true;
                    }
                    return false;
                }
            });
        }
    }

    private void snapBack(final LinearLayout s, float from) {
        ValueAnimator a = ValueAnimator.ofFloat(from, 0f);
        a.setInterpolator(new OvershootInterpolator(0.9f));
        a.setDuration(200);
        a.addUpdateListener(new ValueAnimator.AnimatorUpdateListener() {
            @Override public void onAnimationUpdate(ValueAnimator an) {
                float d = (Float) an.getAnimatedValue();
                s.setTranslationY(d);
                scrim.setAlpha(1f - 0.5f * d / s.getHeight());
            }
        });
        a.start();
    }

    private void animateOpen() {
        float full = sheet.getHeight();
        sheet.setTranslationY(full);
        scrim.setAlpha(0f);
        ValueAnimator a = ValueAnimator.ofFloat(1f, 0f);
        a.setInterpolator(new DecelerateInterpolator(1.1f));
        a.setDuration(320);
        a.addUpdateListener(new ValueAnimator.AnimatorUpdateListener() {
            @Override public void onAnimationUpdate(ValueAnimator an) {
                float t = (Float) an.getAnimatedValue();
                sheet.setTranslationY(t * full);
                scrim.setAlpha(1f - t);
            }
        });
        a.start();
    }

    private void closeSheet() {
        if (overlay == null || dismissing) return;
        dismissing = true;
        final float full = sheet.getHeight();
        ValueAnimator a = ValueAnimator.ofFloat(
                sheet.getTranslationY(), full);
        a.setDuration(280);
        a.addUpdateListener(new ValueAnimator.AnimatorUpdateListener() {
            @Override public void onAnimationUpdate(ValueAnimator an) {
                float t = (Float) an.getAnimatedValue();
                sheet.setTranslationY(t);
                scrim.setAlpha(1f - t / full);
            }
        });
        a.addListener(new AnimatorListenerAdapter() {
            @Override public void onAnimationEnd(Animator an) {
                ((FrameLayout) overlay.getParent()).removeView(overlay);
                overlay = null;
                sheet = null;
                scrim = null;
                dismissing = false;
            }
        });
        a.start();
    }
}
