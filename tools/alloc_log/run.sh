#!/bin/bash
# tools/alloc_log/run.sh — dumb allocation logger for egui.cr apps.
#
#   tools/alloc_log/run.sh <example> [run_seconds] [out_log]
#
# 1. builds examples/<example>.cr against the hooked-GC stdlib shadow
#    (tools/alloc_log/shadow — CRYSTAL_PATH override, no compiler
#    changes; binary lands in bin/<class>/<example> as usual),
# 2. runs it with EGUI_ALLOC_LOG=1 for <run_seconds> (default 2),
#    every GC.malloc/malloc_atomic/realloc printing one stdout line:
#      <kind> <bytes> <symbol+off> <symbol+off> …
# 3. aggregates the log into a "who allocates, how much" table
#    (tools/alloc_log/resolve.py).
#
# Afterwards rebuild the binary WITHOUT the shadow to restore the
# stock (Boehm) build: rake build:dev[<example>]
set -eu

NAME=${1:?usage: run.sh <example> [run_seconds] [out_log]}
RUN=${2:-2}
LOG=${3:-tmp/alloc_log_${NAME}.txt}
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
export PATH="/opt/homebrew/bin:$PATH"

STDLIB=$(crystal env CRYSTAL_PATH | tr ':' '\n' | grep '/src$' | head -1)
if [ -z "$STDLIB" ]; then
  echo "crystal stdlib not found in CRYSTAL_PATH" >&2
  exit 1
fi
# $PWD/lib = the project's shards (default CRYSTAL_PATH carries it too)
export CRYSTAL_PATH="$ROOT/lib:$ROOT/tools/alloc_log/shadow:$STDLIB"

rake "build:dev[$NAME]"

BIN=""
for d in apps html clones dbg; do
  [ -x "bin/$d/$NAME" ] && BIN="bin/$d/$NAME"
done
[ -n "$BIN" ] || { echo "no binary for $NAME (rake build failed?)" >&2; exit 1; }

EGUI_ALLOC_LOG=1 "$BIN" >"$LOG" 2>"$LOG.err" &
PID=$!
sleep "$RUN"
kill -9 "$PID" 2>/dev/null || true
# the app may outlive its parent shell — match the binary path exactly
pkill -9 -f "$BIN\$" 2>/dev/null || true
wait "$PID" 2>/dev/null || true

echo "== raw log: $LOG ($(grep -c '^[mar] ' "$LOG") allocations)"
python3 tools/alloc_log/resolve.py "$LOG" ${4:+"--top" "$4"}
