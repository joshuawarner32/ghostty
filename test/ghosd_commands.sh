#!/bin/sh
# Test ghosd new --detached, send-keys, capture-pane.
# Run from repo root. Ensure zig-out/bin/ghosd exists (zig build).
# Uses a unique XDG_RUNTIME_DIR so the test daemon does not conflict with a running ghosd.
set -e

cd "$(dirname "$0")/.." || exit 1
GHOSD="${GHOSD:-./zig-out/bin/ghosd}"
if [ ! -x "$GHOSD" ]; then
    GHOSD=ghosd
fi
export PATH="$(pwd)/zig-out/bin:${PATH:-}"

# Isolate test daemon via its own runtime dir (socket = $XDG_RUNTIME_DIR/ghosd/socket)
TEST_RUNDIR="/tmp/ghosd-test-$$"
mkdir -p "$TEST_RUNDIR/ghosd"
export XDG_RUNTIME_DIR="$TEST_RUNDIR"
trap 'rm -rf "$TEST_RUNDIR"' EXIT

SESSION="ghosd-test-$$"
LOG="$HOME/.ghosd.log"

echo "=== start ghosd daemon (port 12346 to avoid conflict) ==="
"$GHOSD" start --port=12346 &
DAEMON_PID=$!
trap 'kill $DAEMON_PID 2>/dev/null; rm -rf "$TEST_RUNDIR"' EXIT
sleep 2

echo "=== ghosd new $SESSION --detached ==="
"$GHOSD" new "$SESSION" --detached

echo "=== ghosd send-keys $SESSION 'echo hello' ==="
"$GHOSD" send-keys "$SESSION" "echo hello"

echo "=== wait for shell output ==="
sleep 1

echo "=== ghosd capture-pane $SESSION ==="
"$GHOSD" capture-pane "$SESSION"

echo "=== ghosd send-keys $SESSION 'whoami' ==="
"$GHOSD" send-keys "$SESSION" "whoami"
sleep 0.5

echo "=== ghosd capture-pane $SESSION (again) ==="
"$GHOSD" capture-pane "$SESSION"

echo "=== Lifecycle log (last 30 lines) ==="
if [ -f "$LOG" ]; then
    tail -30 "$LOG"
else
    echo "(no $LOG)"
fi

echo "=== done ==="
