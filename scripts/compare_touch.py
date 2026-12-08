#!/usr/bin/env python3
"""Overlay native vs egui SCROLL-ORACLE touch recordings in a custom
Vue.js viewer (own canvas renderer with zoom — no chart library).

Android twin of scripts/compare_scroll.py (the mac wheel pipeline). The
native oracle (egui.cr/oracle/android/scroll-oracle) records MotionEvents
(finger x/y, action 0=down 1=move 2=up 3=cancel) plus a per-frame
scrollY sample; the egui twin (ScrollRecorder touch mode) replays the
same schedule as injected pointer events and records its per-frame
offset. Both files share the "kind":"touch" JSON envelope:
  {"app": ..., "events": [{"t","x","y","action","inj"}...],
   "offsets": [{"t","y"}...]}

Usage:
    python3 scripts/compare_touch.py                      # both defaults
    python3 scripts/compare_touch.py a.json b.json out.html
    python3 scripts/compare_touch.py a.json out.html      # solo capture

Defaults: tmp/scroll_native.json (blue, reference) vs
tmp/scroll_egui.json (red). A single-path call renders ONE capture
(solo inspection). Each capture is re-based to its first event; idle
tails are cropped to the gesture window (+1.5 s). When the SECOND
capture is a replay of the first (inj==1 events), the timelines are
additionally aligned EXACTLY 1:1 (piecewise-linear warp through the
paired events); a jitter panel keeps the honest part visible.

Viewer: Vue 3 (vendor, inlined — the file stands alone) + a hand-rolled
canvas renderer. Per panel INDEPENDENT view: wheel zooms X around the
cursor, drag pans, double-click (or ⟲) resets; Y auto-fits the visible
range. Hover shows a crosshair with exact values. The frames panel
colors each interval by severity and lists the worst gaps — the
non-smooth moments, found for you before you hunt.
"""
import bisect
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = os.path.join(HERE, "..", "tmp")
VENDOR_VUE = os.path.join(HERE, "vendor", "vue.global.prod.js")
VUE_CDN = "https://cdn.jsdelivr.net/npm/vue@3.4.38/dist/vue.global.prod.js"
DEFAULTS = [
    ("native", os.path.join(TMP, "scroll_native.json"), "#0072c4"),
    ("egui", os.path.join(TMP, "scroll_egui.json"), "#d4370f"),
]
MOVE = 1
VS_MS = 1000.0 / 60.0
GREEN, ORANGE, RED = "#2e8540", "#e39d3c", "#d4370f"


def load(path, scale=1.0):
    with open(path) as f:
        d = json.load(f)
    ev = d.get("events", [])
    off = d.get("offsets", [])
    if d.get("kind") != "touch":
        print(f"{path}: not a touch recording (kind={d.get('kind')!r}) — "
              f"use compare_scroll.py for mac wheel captures")
        return None
    injected = any(e.get("inj") for e in ev)
    if not ev and not off:
        return None
    if injected:
        ev = [e for e in ev if e.get("inj") == 1]
    if not ev and not off:
        return None
    # Re-base to the FIRST EVENT; crop idle tails beyond +1.5 s (a late
    # Save or a missed settle stop flattens the chart into a plateau).
    if ev:
        base = min(e["t"] for e in ev)
        last = max(e["t"] for e in ev)
        off = [o for o in off if base <= o["t"] <= last + 1.5]
    else:
        base = min(o["t"] for o in off)
    return {
        "app": d.get("app", "?"),
        "injected": injected,
        "events": [[round(e["t"] - base, 1), e.get("action", MOVE)]
                   for e in ev],
        "offsets": [[round(o["t"] - base, 1), round(o["y"] * scale, 1)]
                    for o in off],
    }


def moving_frames(offsets):
    """[[t_end_ms, dt_ms]] while the offset actually moves (±0.5px) plus
    the worst gaps."""
    if len(offsets) < 3:
        return [], []
    moving = [offsets[0]]
    for o in offsets[1:]:
        if abs(o[1] - moving[-1][1]) > 0.5:
            moving.append(o)
        else:
            moving[-1] = o
    moving = moving[1:-1] if len(moving) > 2 else []
    iv = [[round(o[0] * 1000, 1),
           round((o[0] - p[0]) * 1000, 1)]
          for p, o in zip(moving, moving[1:])]
    worst = sorted(iv, key=lambda p: -p[1])[:3]
    return iv, worst


def diff_series(a, b):
    """replay − reference sampled at the union of both staircases' edges."""
    ta = [o[0] for o in a]
    tb = [o[0] for o in b]

    def step(times, offs, t):
        i = bisect.bisect_right(times, t) - 1
        return offs[i][1] if i >= 0 else 0.0

    ts = sorted(set(ta) | set(tb))
    return [[round(t * 1000, 1), round(step(tb, b, t) - step(ta, a, t), 1)]
            for t in ts]


def align_replay(ref, cap):
    """Warp cap's clock onto ref through the paired events (1:1)."""
    ref_ev, cap_ev = ref["events"], cap["events"]
    n = min(len(ref_ev), len(cap_ev))
    if n < 2:
        return cap, None
    if len(ref_ev) != len(cap_ev):
        print(f"align: event count mismatch (ref {len(ref_ev)}, "
              f"replay {len(cap_ev)}) — pairing the first {n}")
    cs = [cap_ev[i][0] for i in range(n)]
    rs = [ref_ev[i][0] for i in range(n)]

    def warp(t):
        j = bisect.bisect_left(cs, t)
        if j <= 0:
            return t - cs[0] + rs[0]
        if j >= n:
            return t - cs[-1] + rs[-1]
        c0, c1, r0, r1 = cs[j - 1], cs[j], rs[j - 1], rs[j]
        f = (t - c0) / (c1 - c0) if c1 > c0 else 0.0
        return r0 + f * (r1 - r0)

    warped = dict(cap)
    warped["events"] = [[round(warp(t), 1), a] for t, a in cap["events"]]
    warped["offsets"] = [[round(warp(t), 1), y]
                         for t, y in cap["offsets"]]
    jitter = [[round(rs[i] * 1000, 1), round((cs[i] - rs[i]) * 1000, 1)]
              for i in range(n)]
    return warped, jitter


APP_JS = r"""
const {createApp, reactive, onMounted, computed} = Vue;
const D = __DATA__;
const ACT = {0: 'down', 1: 'move', 2: 'up', 3: 'cancel'};

function sev(d) { return d <= 21.7 ? '#2e8540' : (d <= 40 ? '#e39d3c' : '#d4370f'); }

// ----- panels --------------------------------------------------------
const panels = reactive([
  {id: 'offset', title: 'Offset, px', h: 360, kind: 'lines',
   layers: D.files.map(f => ({label: f.app, color: f.color, pts: f.offsets}))},
  {id: 'diff', title: 'Diff: egui − native, px', h: 180, kind: 'lines',
   layers: D.diff ? [{label: 'diff', color: '#222', pts: D.diff}] : []},
  {id: 'events', title: 'Touch events', h: 140, kind: 'bands',
   layers: D.files.map(f => {
     const moves = [], keys = [];
     for (const [t, a] of f.events) (a === 1 ? moves : keys).push([t, a]);
     return {label: f.app, color: f.color, moves, keys};
   })},
  {id: 'frames', title: 'Frame intervals, ms', h: 260, kind: 'frames',
   layers: D.frames.map(f => ({
     label: f.app, color: f.color, iv: f.iv, worst: f.worst}))},
  ...(D.jitter ? [{id: 'jitter', title: 'Injection jitter, ms', h: 140,
   kind: 'lines', layers: [{label: 'drift', color: '#d4370f',
                            pts: D.jitter}]}] : []),
]);

// hover readout per panel (set by the renderer)
const hover = reactive({});

createApp({
  setup() {
    onMounted(() => { initPanels(); });
    return {panels, hover, title: D.title};
  }
}).mount('#app');

function initPanels() {
  for (const p of panels) {
    const cv = document.getElementById('cv-' + p.id);
    p.cv = cv; p.ctx = cv.getContext('2d');
    p.tmax = Math.max(...p.layers.map(l =>
      l.pts ? l.pts[l.pts.length - 1][0] :
      l.iv ? (l.iv.length ? l.iv[l.iv.length - 1][0] : 0) : 0), 1);
    p.view = {t0: 0, t1: p.tmax};
    sizeCanvas(p); bind(p); draw(p);
  }
}

function sizeCanvas(p) {
  const W = Math.min(1080, window.innerWidth - 40), H = p.h;
  const dpr = window.devicePixelRatio || 1;
  p.cv.width = W * dpr; p.cv.height = H * dpr;
  p.cv.style.width = W + 'px'; p.cv.style.height = H + 'px';
  p.W = W; p.H = H; p.dpr = dpr;
}

function visibleRange(p) {
  // y range from visible points, 8% headroom; bands/frames panels fixed
  if (p.kind === 'bands') return [0, 1];
  if (p.kind === 'frames') {
    let m = 0;
    for (const l of p.layers) for (const [t, d] of l.iv)
      if (t >= p.view.t0 && t <= p.view.t1) m = Math.max(m, d);
    return [0, Math.max(m * 1.1, 25)];
  }
  let lo = Infinity, hi = -Infinity, any = false;
  for (const l of p.layers) for (const [t, v] of l.pts)
    if (t >= p.view.t0 && t <= p.view.t1) {
      any = true; lo = Math.min(lo, v); hi = Math.max(hi, v);
    }
  if (!any) return [0, 1];
  const pad = Math.max((hi - lo) * 0.08, 1);
  return [lo - pad, hi + pad];
}

function X(p, t) { return (t - p.view.t0) / (p.view.t1 - p.view.t0) * p.W; }

function draw(p) {
  const ctx = p.ctx, [y0, y1] = visibleRange(p);
  const H = p.H, W = p.W, dpr = p.dpr;
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, W, H);
  const Y = v => H - (v - y0) / (y1 - y0) * H;
  p.Y = Y; p.yr = [y0, y1];

  // 100 ms grid: 1-2-5 ladder so labels never go fractional
  const span = p.view.t1 - p.view.t0;
  let step = 100;
  while (step > 1 && span / step < 6) step /= step % 5 === 0 ? 2.5 : 2;
  while (span / step > 16) step *= step % 5 === 0 ? 2 : 2.5;
  const fmtT = t => t >= 1000
    ? (t / 1000).toFixed(t >= 10000 ? 1 : 2) + 's'
    : Math.round(t) + 'ms';
  ctx.font = '10px sans-serif';
  for (let t = Math.ceil(p.view.t0 / step) * step; t <= p.view.t1; t += step) {
    const x = X(p, t);
    ctx.strokeStyle = '#eee'; ctx.beginPath();
    ctx.moveTo(x, 0); ctx.lineTo(x, H); ctx.stroke();
    ctx.fillStyle = '#888'; ctx.fillText(fmtT(t), x + 2, H - 2);
  }
  // 60 Hz line on the frames panel
  if (p.kind === 'frames') {
    const y = Y(1000 / 60);
    ctx.strokeStyle = '#999'; ctx.setLineDash([5, 4]); ctx.beginPath();
    ctx.moveTo(0, y); ctx.lineTo(W, y); ctx.stroke(); ctx.setLineDash([]);
    ctx.fillStyle = '#999'; ctx.fillText('60 Hz', 4, y - 3);
  }
  // series
  for (const l of p.layers) {
    ctx.strokeStyle = l.color; ctx.fillStyle = l.color;
    if (p.kind === 'lines' && l.pts) {
      // honest staircase: horizontal to the sample's time, then
      // vertical to its value (offset changes once per frame — the
      // diagonal join of sparse samples would fake interpolation)
      ctx.lineWidth = 1.5; ctx.beginPath();
      let started = false, py = 0;
      for (const [t, v] of l.pts) {
        if (t < p.view.t0 || t > p.view.t1) continue;
        const x = X(p, t), y = Y(v);
        if (!started) { ctx.moveTo(x, y); started = true; }
        else { ctx.lineTo(x, py); ctx.lineTo(x, y); }
        py = y;
      }
      ctx.stroke();
    }
    if (p.kind === 'bands') {
      for (const [t, a] of l.moves) {
        const t0 = t, t1 = t;
        if (t1 < p.view.t0 || t0 > p.view.t1) continue;
        const y = H * 0.72;
        ctx.globalAlpha = 0.55;
        ctx.beginPath(); ctx.arc(X(p, t0), y, 3, 0, 7); ctx.fill();
        ctx.globalAlpha = 1;
      }
      for (const [t, a] of l.keys) {
        if (t < p.view.t0 || t > p.view.t1) continue;
        const y = H * 0.72;
        ctx.beginPath(); ctx.arc(X(p, t), y, 6, 0, 7); ctx.fill();
      }
    }
    if (p.kind === 'frames') {
      for (const [t, d] of l.iv) {
        if (t < p.view.t0 || t > p.view.t1) continue;
        ctx.fillStyle = sev(d);
        ctx.beginPath(); ctx.arc(X(p, t), Y(d), 3, 0, 7); ctx.fill();
      }
    }
  }
  drawHover(p);
}

function drawHover(p) {
  if (!p.hv) return;
  const ctx = p.ctx, t = p.hv.t;
  if (t < p.view.t0 || t > p.view.t1) return;
  const x = X(p, t);
  ctx.strokeStyle = '#d4370f'; ctx.setLineDash([3, 3]); ctx.beginPath();
  ctx.moveTo(x, 0); ctx.lineTo(x, p.H); ctx.stroke(); ctx.setLineDash([]);
  const parts = ['t=' + Math.round(t) + 'ms'];
  for (const l of p.layers) {
    const pts = l.pts || (l.iv && l.iv.map(([t2, v]) => [t2, v]));
    if (!pts || !pts.length) continue;
    let best = null, bd = Infinity;
    for (const [t2, v] of pts) {
      const d = Math.abs(t2 - t);
      if (d < bd) { bd = d; best = [t2, v]; }
    }
    if (best && bd < (p.view.t1 - p.view.t0) * 0.05) {
      parts.push(l.label + '=' + Math.round(best[1]));
      const y = p.Y(best[1]);
      ctx.fillStyle = l.color;
      ctx.beginPath(); ctx.arc(x, y, 4, 0, 7); ctx.fill();
    }
  }
  hover[p.id] = parts.join('   ');
}

function bind(p) {
  const cv = p.cv;
  let dragging = null;
  cv.addEventListener('wheel', e => {
    e.preventDefault();
    const rect = cv.getBoundingClientRect();
    const t = p.view.t0 + (e.clientX - rect.left) / p.W * (p.view.t1 - p.view.t0);
    const f = e.deltaY > 0 ? 1.25 : 1 / 1.25;
    p.view.t0 = Math.max(0, t - (t - p.view.t0) * f);
    p.view.t1 = Math.min(p.tmax, t + (p.view.t1 - t) * f);
    if (p.view.t1 - p.view.t0 < 5) { // keep at least 5 ms of window
      const c = t;
      p.view.t0 = Math.max(0, c - 2.5); p.view.t1 = Math.min(p.tmax, c + 2.5);
    }
    draw(p);
  }, {passive: false});
  cv.addEventListener('mousedown', e => {
    dragging = {x: e.clientX, t0: p.view.t0, t1: p.view.t1};
  });
  window.addEventListener('mousemove', e => {
    const rect = cv.getBoundingClientRect();
    if (dragging) {
      const dt = (e.clientX - dragging.x) / p.W * (dragging.t1 - dragging.t0);
      let t0 = dragging.t0 - dt, t1 = dragging.t1 - dt;
      const span = t1 - t0;
      if (t0 < 0) { t0 = 0; t1 = span; }
      if (t1 > p.tmax) { t1 = p.tmax; t0 = t1 - span; }
      p.view.t0 = t0; p.view.t1 = t1;
      draw(p);
    } else if (e.target === cv) {
      p.hv = {t: p.view.t0 + (e.clientX - rect.left) / p.W *
              (p.view.t1 - p.view.t0)};
      draw(p);
    }
  });
  window.addEventListener('mouseup', () => { dragging = null; });
  cv.addEventListener('mouseleave', () => { p.hv = null; draw(p); });
  cv.addEventListener('dblclick', () => { reset(p); });
}

function reset(p) { p.view = {t0: 0, t1: p.tmax}; draw(p); }

window.resetPanel = function(id) {
  const p = panels.find(x => x.id === id); if (p) reset(p);
};
window.addEventListener('resize', () => {
  for (const p of panels) { sizeCanvas(p); draw(p); }
});
"""

HTML = r"""<!doctype html><meta charset="utf-8">
<title>scroll oracle compare (touch)</title>
<body style="font-family:sans-serif;margin:12px;max-width:1120px">
<div id="app">
<h2 style="margin:4px 0;font-size:18px">Scroll oracle — {{ title }}</h2>
<p style="color:#555;margin:2px 0 8px">Каждая панель независима:
<b>колесо — зум</b> вокруг курсора, <b>drag — панорама</b>,
<b>double click / ⟲ — сброс</b>; Y подстраивается под видимое;
hover — перекрестие с точными значениями.</p>
<template v-for="p in panels" :key="p.id">
  <h3 style="margin:10px 0 2px;font-size:13px">{{ p.title }}
    <span style="font-weight:400;color:#666">{{ hover[p.id] }}</span>
    <button @click="resetPanel(p.id)"
      style="font-size:11px;margin-left:8px">⟲ сброс</button>
  </h3>
  <div v-if="p.kind==='frames'">
    <div v-for="l in p.layers" :key="l.label"
         style="font-size:12px;color:#444;margin:1px 0">
      <b :style="{color: l.color}">{{ l.label }}</b> худшие провалы:
      <span v-if="!l.worst.length">—</span>
      <span v-for="w in l.worst" :key="w[0]"
        :style="{color: w[1] > 40 ? '#d4370f' : '#e39d3c', marginRight: '10px'}">
        {{ w[1] }} ms @ {{ (w[0]/1000).toFixed(2) }} s</span>
    </div>
  </div>
  <canvas :id="'cv-' + p.id"></canvas>
</template>
</div>
<script>__VUE__</script>
<script>__APP__</script>
</body>"""


def render(doc, names, out):
    try:
        with open(VENDOR_VUE) as f:
            vue_js = f.read()
        # The template wraps the placeholder in <script>…</script> — the
        # inline content must come WITHOUT its own wrapper, or the HTML
        # parser executes the opening `<script>` of the nested tag as
        # JS ("Unexpected token '<'") and Vue never loads.
        vue_tag = vue_js
    except FileNotFoundError:
        vue_tag = f'document.write(\'<script src="{VUE_CDN}"></script>\')'
    # DATA must be substituted INTO APP_JS before the script is
    # inserted — the app script itself carries the placeholder
    # (`const D = __DATA__`), and a literal __DATA__ in the output is
    # a ReferenceError that keeps Vue from ever mounting.
    app_js = APP_JS.replace("__DATA__", json.dumps(doc))
    html = (HTML.replace("__VUE__", vue_tag)
                .replace("__APP__", app_js))
    with open(out, "w") as f:
        f.write(html)
    print(f"written {out} ({os.path.getsize(out) // 1024} KB)")


def main():
    args = sys.argv[1:]
    out = os.path.join(TMP, "scroll_touch_compare.html")
    scale = float(os.environ.get("SCROLL_EGUI_SCALE", "1") or 1)
    if len(args) >= 3:
        pairs = [("native", args[0], "#0072c4"), ("egui", args[1], "#d4370f")]
        out = args[2]
    elif len(args) == 2:
        pairs = [("egui", args[0], "#d4370f")]
        out = args[1]
    else:
        pairs = DEFAULTS
    recs = []
    for name, path, color in pairs:
        if not os.path.exists(path):
            print(f"{path}: not found, skipped")
            continue
        d = load(path, scale if name == "egui" else 1.0)
        if d:
            d["app"] = name if d["app"] == "?" else d["app"]
            d["color"] = color
            recs.append(d)
        else:
            print(f"{path}: empty capture, skipped")
    if not recs:
        print("nothing to compare — record both sessions first")
        return 1
    # Exact 1:1 alignment when the SECOND capture is a replay of the
    # first; live-vs-live keeps plain first-event rebasing.
    jitter = None
    if (len(recs) == 2 and recs[1]["injected"] and not recs[0]["injected"]):
        recs[1], jitter = align_replay(recs[0], recs[1])
    diff = diff_series(recs[0]["offsets"], recs[1]["offsets"]) \
        if len(recs) == 2 else None
    frames = []
    for r in recs:
        iv, worst = moving_frames(r["offsets"])
        frames.append({"app": r["app"], "iv": iv, "worst": worst})
    title = " vs ".join(r["app"] for r in recs)
    doc = {"scale": scale, "title": title, "files": recs, "diff": diff,
           "frames": frames, "jitter": jitter}
    render(doc, [title], out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
