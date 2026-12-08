#!/bin/bash
# Checks `call` against a fake CallRecorder (a fake `open` first in PATH, HOME in a temp folder,
# so nothing is recorded): Ctrl+C stops the recording and `call` stays to print the summary,
# also when Ctrl+C comes while the app is still launching.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir "$T/bin"
# Answers callrec:// URLs like the app does, $FAKE_LAUNCH seconds late, and logs every URL.
cat > "$T/bin/open" <<'EOF'
#!/bin/bash
url="${*: -1}"
echo "$url" >> "$HOME/urls"
D="$HOME/Calls/2026-10-15-1432"
case "$url" in
  callrec://start*)
    req="${url#*req=}"; req="${req%%&*}"
    ( sleep "${FAKE_LAUNCH:-0}"; mkdir -p "$D"; echo "[14:32:00] recording: $D" >> "$D/log.txt"
      printf '%s\n%s\n' "$D" "$req" > "$HOME/Calls/.current" ) &
    ;;
  callrec://stop)
    ( until [ -f "$HOME/Calls/.current" ]; do sleep 0.1; done
      echo "[14:32:05] stopped" >> "$D/log.txt"
      printf -- '---\nslug: x\n---\n# Fake summary\n' > "$D/summary.md"
      echo "[14:32:06] done: $D" >> "$D/log.txt" ) &
    ;;
esac
EOF
chmod +x "$T/bin/open"
[ "$(PATH="$T/bin:$PATH" command -v open)" = "$T/bin/open" ] || fail "fake open is not first in PATH"

# run_call <launch delay> [Ctrl+C after]: `call` in its own process group, as in a terminal, and
# SIGINT to the whole group, as Ctrl+C sends it. Sets rc; a hung `call` is killed after 20 s.
set -m
run_call() {
  rm -rf "$T/home"
  mkdir -p "$T/home/Calls"
  CALLS_DIR="$T/home/Calls" FAKE_LAUNCH="$1" HOME="$T/home" PATH="$T/bin:$PATH" "$HERE/call" > "$T/out" 2>&1 &
  local pid=$!
  ( sleep 20; kill -9 -- "-$pid" ) 2>/dev/null &
  local watchdog=$!
  if [ -n "${2:-}" ]; then
    sleep "$2"
    kill -INT -- "-$pid"
  fi
  rc=0
  wait "$pid" || rc=$?
  { kill "$watchdog"; wait "$watchdog"; } 2>/dev/null || true
}

# 1. Ctrl+C mid-recording: one stop, then `call` waits for the processing and prints the summary.
run_call 0 1.5
[ "$rc" = 0 ] || fail "Ctrl+C mid-recording: exit $rc: $(cat "$T/out")"
grep -q 'Fake summary' "$T/out" || fail "no summary after Ctrl+C: $(cat "$T/out")"
[ "$(grep -c '^callrec://stop$' "$T/home/urls")" = 1 ] || fail "stop not sent exactly once: $(cat "$T/home/urls")"

# 2. Ctrl+C before the app answered: the recording it then starts is stopped as well.
run_call 1 0.3
grep -q '^callrec://stop$' "$T/home/urls" || fail "Ctrl+C during the launch left the recording running: $(cat "$T/out")"
[ "$rc" = 0 ] && grep -q 'Fake summary' "$T/out" || fail "Ctrl+C during the launch: exit $rc: $(cat "$T/out")"

# 3. The app answers after `call` gave up (it sat on a macOS permission prompt): `call` sends a
#    stop, so the recording that starts once the user clicks Allow ends at once.
run_call 11
[ "$rc" = 1 ] && grep -q -e 'не відповів' -e 'did not answer' "$T/out" || fail "give-up: exit $rc: $(cat "$T/out")"
grep -q '^callrec://stop$' "$T/home/urls" || fail "give-up did not send a stop"

echo "test_call: OK"
