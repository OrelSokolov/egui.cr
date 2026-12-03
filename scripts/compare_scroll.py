#!/usr/bin/env python3
"""Overlay native vs egui scroll-oracle recordings as HTML charts.

Usage:
    python3 scripts/compare_scroll.py                      # both defaults
    python3 scripts/compare_scroll.py a.json b.json out.html

Each recording (tmp/scroll_native.json, tmp/scroll_egui.json) holds the
touchpad event stream and offset samples on one monotonic clock. Time
is re-based to the first event of each capture so two separately taken
sessions overlay; the charts show where the offset curves diverge.

When the SECOND capture is a replay of the first (inj==1 events — the
scroll-oracle auto measurement), the two clocks are additionally
aligned EXACTLY 1:1: injected events are paired with the reference
schedule by index and the whole replay timeline (events and offsets) is
projected onto the reference clock through a piecewise-linear warp
anchored at those pairs. The reference's 120 Hz timer-sampled offsets
are reduced to the event-anchored ones (the samples its wheel handler
writes) plus the settle tail, so both staircases are drawn at the same
(event) resolution — a timer-dense reference line would otherwise look
2x finer than the replay's per-frame sampling while saying the same
thing. The event panel draws both streams on one shared axis, and a
jitter panel keeps the honest part visible: how much the actual
injection times deviated from the schedule.
Output is a dependency-free HTML file with inline SVG.
"""
import bisect
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = os.path.join(HERE, "..", "tmp")
DEFAULTS = [
    ("native", os.path.join(TMP, "scroll_native.json"), "#0072c4"),
    ("egui", os.path.join(TMP, "scroll_egui.json"), "#d4370f"),
]


def load(path):
    with open(path) as f:
        d = json.load(f)
    ev = d.get("events", [])
    off = d.get("offsets", [])
    injected = any(e.get("inj") for e in ev)
    if not ev and not off:
        return None
    # rebase + filter: an egui capture mixes injected (replay schedule)
    # and real touchpad events; only the injected stream aligns with
    # the native oracle, so keep inj==1 when the marker exists.
    if injected:
        ev = [e for e in ev if e.get("inj") == 1]
    if not ev and not off:
        return None
    # re-base to the FIRST EVENT (not the first offset sample): the
    # recording starts at Record/Play, but the gesture begins seconds
    # later — offset-anchored t=0 shifts the curves by that lead-in and
    # the overlay never lines up. Offset samples before the first
    # event are pre-roll and cropped.
    if ev:
        base = min(e["t"] for e in ev)
        off = [o for o in off if o["t"] >= base]
    else:
        base = min(o["t"] for o in off)
    return {
        "app": d.get("app", "?"),
        "injected": injected,
        "events": [{"t": e["t"] - base, "sy": e["sy"], "sx": e.get("sx", 0.0),
                    "momentum": e.get("momentum", 0)} for e in ev],
        "offsets": [{"t": o["t"] - base, "y": o["y"]} for o in off],
    }


def anchor_offsets_to_events(rec, window=0.005):
    """Reduce a timer-sampled offset series to event resolution.

    The native oracle samples documentVisibleRect on a 120 Hz timer AND
    right inside the wheel-event handler; between events the value never
    changes, so the timer samples only decorate plateaus and make the
    reference staircase look 2x denser than the replay's per-frame
    sampling. Keep one sample per event — the handler's own, the first
    within `window` after the event — plus the final sample (settle /
    elastic tail after the last event). Mutates and returns rec."""
    ev_t = [e["t"] for e in rec["events"]]
    offs = rec["offsets"]
    if not ev_t or not offs:
        return rec
    times = [o["t"] for o in offs]
    keep, last_i = [], -1
    for t in ev_t:
        i = bisect.bisect_left(times, t)
        if i < len(offs) and times[i] - t <= window and i != last_i:
            keep.append(offs[i])
            last_i = i
    if offs[-1]["t"] > (keep[-1]["t"] if keep else -1e18):
        keep.append(offs[-1])
    print(f"anchor: reference offsets {len(offs)} -> {len(keep)} "
          f"event-anchored samples")
    rec["offsets"] = keep
    return rec


def align_replay(ref, cap):
    """cap is a replay of ref: pair injected events to reference events
    by index (the schedule preserves order and completeness) and warp
    cap's clock onto the reference clock. Returns (warped_cap, jitter)
    — jitter[i] = actual fire time of pair i minus its schedule time."""
    ref_ev, cap_ev = ref["events"], cap["events"]
    n = min(len(ref_ev), len(cap_ev))
    if n < 2:
        return cap, None
    if len(ref_ev) != len(cap_ev):
        print(f"align: event count mismatch (ref {len(ref_ev)}, "
              f"replay {len(cap_ev)}) — pairing the first {n}")
    cs = [cap_ev[i]["t"] for i in range(n)]
    rs = [ref_ev[i]["t"] for i in range(n)]

    def warp(t):
        j = bisect.bisect_left(cs, t)
        if j <= 0:
            return t - cs[0] + rs[0]
        if j >= n:
            return t - cs[-1] + rs[-1]
        c0, c1, r0, r1 = cs[j - 1], cs[j], rs[j - 1], rs[j]
        f = (t - c0) / (c1 - c0) if c1 > c0 else 0.0
        return r0 + f * (r1 - r0)

    warped = {
        "app": cap["app"],
        "injected": True,
        "events": [{"t": warp(e["t"]), "sy": e["sy"], "sx": e.get("sx", 0.0),
                    "momentum": e.get("momentum", 0)} for e in cap_ev],
        "offsets": [{"t": warp(o["t"]), "y": o["y"]} for o in cap["offsets"]],
    }
    jitter = [cap_ev[i]["t"] - ref_ev[i]["t"] for i in range(n)]
    return warped, jitter


def time_labels(tmax, w, y_base, dy=12):
    """Bottom-axis time labels on a 100 ms grid, alternating between two
    rows (y_base / y_base + dy) so neighbours never overlap: at 100 ms
    cells a 960px axis is ~24px per tick — tighter than the '1000ms'
    text width."""
    out, t, i = [], 0.0, 0
    while t <= tmax:
        out.append(f'<text x="{t/tmax*w:.1f}" y="{y_base + (i % 2) * dy}" '
                   f'font-size="10" fill="#666" text-anchor="middle">'
                   f'{t*1000:.0f}ms</text>')
        t += 0.1
        i += 1
    return "".join(out)


def svg_path(points, w, h, color, ymin, ymax, tmax):
    if not points:
        return ""
    span = max(ymax - ymin, 1e-6)
    out = []
    for i in range(1, len(points)):
        x0 = points[i - 1][0] / tmax * w
        x1 = points[i][0] / tmax * w
        y0 = h - (points[i - 1][1] - ymin) / span * h
        y1 = h - (points[i][1] - ymin) / span * h
        out.append(f'<line x1="{x0:.1f}" y1="{y0:.1f}" x2="{x1:.1f}" '
                   f'y2="{y1:.1f}" stroke="{color}" stroke-width="1.5"/>')
    return "".join(out)


def bar_series(events, dt):
    """events/sec histogram + per-event deltas, aligned on one grid."""
    if not events:
        return [], []
    tmax = events[-1]["t"]
    n = max(int(tmax / dt) + 1, 1)
    rate = [0] * n
    for e in events:
        i = min(int(e["t"] / dt), n - 1)
        rate[i] += 1
    return rate, events


def chart_offset(recs, tmax=None, w=960, h=300):
    ys = [o["y"] for (r, _, _) in recs for o in r["offsets"]] or [0.0]
    if tmax is None:
        tmax = max([o["t"] for (r, _, _) in recs for o in r["offsets"]]
                   or [1.0]) * 1.02
    ymin, ymax = min(ys), max(ys)
    pad = max((ymax - ymin) * 0.05, 1.0)
    ymin, ymax = ymin - pad, ymax + pad
    body = "".join(
        svg_path([(o["t"], o["y"]) for o in r["offsets"]], w, h, c, ymin, ymax, tmax)
        for r, _, c in recs)
    # time cells: fixed 100 ms — the user's preferred lag measuring unit
    step = 0.1
    grid = []
    t = 0.0
    while t <= tmax:
        x = t / tmax * w
        grid.append(f'<line x1="{x:.1f}" y1="0" x2="{x:.1f}" y2="{h}" '
                    f'stroke="#e4e4e4"/>')
        t += step
    grid.append(time_labels(tmax, w, h + 14))
    # horizontal cells with px labels
    ystep = (ymax - ymin) / 6
    for i in range(7):
        y = h - (ymin + i * ystep - ymin) / (ymax - ymin) * h
        grid.append(f'<line x1="0" y1="{y:.1f}" x2="{w}" y2="{y:.1f}" '
                    f'stroke="#e4e4e4"/>')
        grid.append(f'<text x="4" y="{y-3:.1f}" font-size="10" fill="#666">'
                    f'{ymin + i * ystep:.0f}px</text>')
    return f'''<h2>Offset vs time (cells: {step*1000:.0f} ms × {ystep:.0f} px)</h2>
<svg width="100%" height="auto" viewBox="0 0 {w} {h+34}" style="border:1px solid #999;background:#fff;display:block">
{grid}{body}</svg>
<p>x cells: {step*1000:.0f} ms, y cells: {ystep:.0f} px, t range: 0 … {tmax:.2f} s</p>'''


def chart_diff(recs, tmax, w=960, h=160):
    """The divergence between the two offset curves of the panel above,
    as ONE signed curve on the same time axis: diff(t) = second capture
    (red) − first capture (blue), in px — positive = the red side has
    scrolled further, negative = it lags behind. Both sides are step
    functions, so the diff is sampled at the UNION of their step times:
    every edge of either staircase lands on the grid, nothing smooths
    away."""
    if len(recs) != 2:
        return ""
    if tmax <= 0:
        tmax = 1.0
    a, b = recs[0][0]["offsets"], recs[1][0]["offsets"]
    if not a or not b:
        return ""
    ta = [o["t"] for o in a]
    tb = [o["t"] for o in b]

    def step(times, offs, t):
        i = bisect.bisect_right(times, t) - 1
        return offs[i]["y"] if i >= 0 else 0.0

    ts = sorted(set(ta) | set(tb))
    pts = [(t, step(tb, b, t) - step(ta, a, t)) for t in ts]
    dmax = max(max(p[1] for p in pts), -min(p[1] for p in pts), 1.0)
    ymin, ymax = -dmax * 1.1, dmax * 1.1
    body = svg_path(pts, w, h, "#222", ymin, ymax, tmax)
    zero = h - (0.0 - ymin) / (ymax - ymin) * h
    grid = [f'<line x1="0" y1="{zero:.1f}" x2="{w}" y2="{zero:.1f}" '
            f'stroke="#888" stroke-dasharray="3 3"/>']
    t = 0.0
    while t <= tmax:
        x = t / tmax * w
        grid.append(f'<line x1="{x:.1f}" y1="0" x2="{x:.1f}" y2="{h}" '
                    f'stroke="#e8e8e8"/>')
        t += 0.1
    grid.append(time_labels(tmax, w, h - 15))
    hi = max(pts, key=lambda p: p[1])
    lo = min(pts, key=lambda p: p[1])
    stats = (f'difference (red − blue): max +{hi[1]:.1f}px @ {hi[0]*1000:.0f}ms, '
             f'max {lo[1]:.1f}px @ {lo[0]*1000:.0f}ms')
    return (f'<h2>Offset difference — {recs[1][1]} − {recs[0][1]} '
            f'(px, cells: 100 ms)</h2>'
            f'<svg width="100%" height="auto" viewBox="0 0 {w} {h}" '
            f'style="border:1px solid #999;background:#fff;display:block">'
            f'{"".join(grid)}{body}</svg>'
            f'<p>{stats}</p>')


def chart_events(recs, tmax, w=960, h=220):
    """Both event streams on ONE axis (the same x mapping as the offset
    chart above): reference ticks in the top band, replay ticks in the
    bottom band — the 1:1 pairing is directly visible."""
    if tmax <= 0:
        tmax = 1.0
    bands = len(recs)
    bh = h / bands
    body, labels = [], []
    for bi, (r, name, c) in enumerate(recs):
        y0 = bi * bh
        body.append("".join(
            f'<line x1="{e["t"]/tmax*w:.1f}" y1="{y0:.1f}" '
            f'x2="{e["t"]/tmax*w:.1f}" y2="{y0+bh-4:.1f}" stroke="{c}" '
            f'stroke-opacity="0.65"/>'
            for e in r["events"]))
        labels.append(f'<text x="4" y="{y0+13:.0f}" font-size="11" '
                      f'fill="{c}">{r["app"] if r["app"] != "?" else name}: '
                      f'{len(r["events"])} events</text>')
        if bi > 0:
            body.append(f'<line x1="0" y1="{y0:.1f}" x2="{w}" y2="{y0:.1f}" '
                        f'stroke="#bbb" stroke-dasharray="4 3"/>')
    grid = []
    t = 0.0
    while t <= tmax:
        x = t / tmax * w
        grid.append(f'<line x1="{x:.1f}" y1="0" x2="{x:.1f}" y2="{h}" '
                    f'stroke="#e8e8e8"/>')
        t += 0.1
    grid.append(time_labels(tmax, w, h + 13))
    return ('<h2>Event ticks — shared axis (cells: 100 ms)</h2>'
            f'<svg width="100%" height="auto" viewBox="0 0 {w} {h+32}" '
            f'style="border:1px solid #999;background:#fafafa;display:block">'
            f'{"".join(grid)}{"".join(body)}{"".join(labels)}</svg>')


def chart_jitter(jitter, sched_t, tmax, w=960, h=120):
    """Honesty panel: the event/offset panels above project the replay
    onto the reference (schedule) clock — this one keeps the ACTUAL
    delivery quality visible: how far each injection drifted from its
    scheduled time. X = the event's SCHEDULE time (the same shared axis
    as the panels above), not its index — an index-spread X silently
    compresses idle gaps and misplaces bursts."""
    if not jitter or not sched_t:
        return ""
    if tmax <= 0:
        tmax = 1.0
    jmax = max(max(jitter), -min(jitter), 1e-3)
    body = []
    for j, t in zip(jitter, sched_t):
        x = t / tmax * w
        y = h / 2 - (j / jmax) * (h / 2 - 8)
        body.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="1.6" '
                    f'fill="#d4370f"/>')
    zero = h / 2
    grid = [f'<line x1="0" y1="{zero:.1f}" x2="{w}" y2="{zero:.1f}" '
            f'stroke="#888" stroke-dasharray="3 3"/>']
    t = 0.0
    while t <= tmax:
        x = t / tmax * w
        grid.append(f'<line x1="{x:.1f}" y1="0" x2="{x:.1f}" y2="{h}" '
                    f'stroke="#e8e8e8"/>')
        t += 0.1
    grid.append(time_labels(tmax, w, h - 15))
    stats = (f'injection jitter: max +{max(jitter)*1000:.1f} / '
             f'−{-min(jitter)*1000:.1f} ms')
    return ('<h2>Injection jitter (actual fire time − schedule time, '
            'x = schedule time)</h2>'
            f'<svg width="100%" height="auto" viewBox="0 0 {w} {h}" '
            f'style="border:1px solid #999;background:#fff;display:block">'
            f'{"".join(grid)}{"".join(body)}</svg>'
            f'<p>{stats}</p>')


def main():
    args = sys.argv[1:]
    out = os.path.join(TMP, "scroll_compare.html")
    if len(args) >= 3:
        pairs = [("a", args[0], "#0072c4"), ("b", args[1], "#d4370f")]
        out = args[2]
    else:
        pairs = DEFAULTS
    recs = []
    for name, path, color in pairs:
        if os.path.exists(path):
            d = load(path)
            if d:
                d["app"] = name if d["app"] == "?" else d["app"]
                recs.append((d, name, color))
            else:
                print(f"{path}: empty capture, skipped")
        else:
            print(f"{path}: not found, skipped")
    if not recs:
        print("nothing to compare — record both sessions first")
        return 1
    # Exact 1:1 time alignment when the SECOND capture is a replay of
    # the first: project the replay timeline onto the reference
    # (schedule) clock through the paired events. Live-vs-live pairs
    # keep the plain first-event rebasing.
    jitter = None
    sched_t = []
    if (len(recs) == 2 and recs[1][0].get("injected")
            and not recs[0][0].get("injected")):
        anchor_offsets_to_events(recs[0][0])
        warped, jitter = align_replay(recs[0][0], recs[1][0])
        recs[1] = (warped, recs[1][1], recs[1][2])
        # the jitter panel's X: each pair's SCHEDULE (reference) time —
        # the same shared axis the offset/event panels draw on
        if jitter:
            sched_t = [e["t"] for e in recs[0][0]["events"][:len(jitter)]]
    tmax = max([o["t"] for (r, _, _) in recs for o in r["offsets"]]
               or [1.0]) * 1.02
    html = (f'<!doctype html><meta charset="utf-8">'
            f'<title>scroll oracle compare</title>'
            f'<body style="font-family:sans-serif;margin:16px">'
            + chart_offset(recs, tmax=tmax)
            + chart_diff(recs, tmax)
            + chart_events(recs, tmax)
            + chart_jitter(jitter, sched_t, tmax)
            + "</body>")
    with open(out, "w") as f:
        f.write(html)
    print(f"written {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
