#!/usr/bin/env python3
"""Aggregate an egui.cr alloc log (stdout of an EGUI_ALLOC_LOG=1 run).

Line format (tools/alloc_log/shadow/gc/boehm.cr):
  # alloc_log load=0x<addr> slide=0x<slide>
  <kind> <bytes> <hex-ip> <hex-ip> ...
  kind: m malloc · a malloc_atomic · r realloc

Frames are raw backtrace() addresses; this script symbolizes them
offline with `atos -o <binary> -l <load>` (in-process dladdr
deadlocks against dyld's lazy loading — see the shadow's comments),
drops the leading GC wrapper frames by symbol name, groups
allocations by call-site signature (kind + first 4 surviving
frames) and prints them sorted by total bytes.

Usage:
  python3 tools/alloc_log/resolve.py <log> <binary> [--top N]
"""

import re
import subprocess
import sys
from collections import defaultdict

WRAPPER_RE = re.compile(
    r"^(\*?\s*)?(GC::(AllocLog::record|malloc|malloc_atomic|realloc)"
    r"|__crystal_(malloc|realloc|malloc64|malloc_atomic64|realloc64))\b"
)


def parse(log_path):
    load = None
    entries = []  # (kind, size, [ips])
    with open(log_path, "r", errors="replace") as f:
        for line in f:
            line = line.strip()
            if line.startswith("# alloc_log"):
                for kv in line.split()[2:]:
                    if kv.startswith("load="):
                        load = int(kv[5:], 16)
                continue
            parts = line.split()
            if not parts or parts[0] not in ("m", "a", "r"):
                continue  # the app's own stdout
            entries.append((parts[0], int(parts[1]), parts[2:]))
    return load, entries


def symbolize(binary, load, addrs):
    """addr -> symbol (batched atos)."""
    names = {}
    ordered = list(addrs)
    for i in range(0, len(ordered), 500):
        chunk = ordered[i : i + 500]
        try:
            out = subprocess.run(
                ["atos", "-o", binary, "-l", hex(load)] + chunk,
                capture_output=True, text=True, timeout=180,
            ).stdout
        except Exception:
            out = ""
        lines = out.strip().split("\n")
        if len(lines) != len(chunk):
            lines = chunk  # unresolved fallback: raw addresses
        for addr, line in zip(chunk, lines):
            line = line.strip()
            if not line or line == addr:
                line = "<unresolved>"
            line = line.split(" (in ")[0].strip()
            names[addr] = line
    return names


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(1)
    log_path, binary = sys.argv[1], sys.argv[2]
    top = 40
    if "--top" in sys.argv:
        top = int(sys.argv[sys.argv.index("--top") + 1])

    load, entries = parse(log_path)
    if not entries:
        print("no alloc entries in the log (run with EGUI_ALLOC_LOG=1?)")
        sys.exit(0)

    # collect unique addresses, symbolize once
    uniq, seen = [], set()
    for _, _, ips in entries:
        for ip in ips:
            if ip not in seen:
                seen.add(ip)
                uniq.append(ip)
    names = symbolize(binary, load, uniq) if load else {}
    if load is None:
        print("warning: no load header — names unavailable, grouping on raw ips")

    def drop_wrapper(ips):
        out = []
        for ip in ips:
            if WRAPPER_RE.match(names.get(ip, "")):
                continue
            out.append(ip)
        return out

    groups = defaultdict(lambda: [0, 0])  # sig -> [count, bytes]
    for kind, size, ips in entries:
        sig = (kind, tuple(drop_wrapper(ips)[:8]))
        groups[sig][0] += 1
        groups[sig][1] += size
    total_count = sum(g[0] for g in groups.values())
    total_bytes = sum(g[1] for g in groups.values())
    print(f"{total_count:,} allocations · {total_bytes:,} bytes · "
          f"{len(groups)} unique call sites · {len(uniq)} unique frames\n")

    KINDS = {"m": "malloc", "a": "atomic", "r": "realloc"}
    rows = sorted(groups.items(), key=lambda kv: -kv[1][1])[:top]
    print(f"{'count':>10}  {'bytes':>13}  {'B/alloc':>8}  kind     call chain")
    print("-" * 110)
    for (kind, sig_ips), (count, nbytes) in rows:
        chain = " <- ".join(
            names.get(ip, ip).replace("Egui::", "") for ip in sig_ips
        ) or "<wrapper-only>"
        b = nbytes // max(count, 1)
        print(f"{count:>10,}  {nbytes:>13,}  {b:>8,}  "
              f"{KINDS.get(kind, kind):8} {chain[:170]}")


if __name__ == "__main__":
    main()
