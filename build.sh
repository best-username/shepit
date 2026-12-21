#!/bin/bash
# Build Shepit.app (ad-hoc signed) into ~/Applications and register its callrec:// scheme.
# The signature's designated requirement is the bundle id alone, not the binary's hash, so macOS
# can keep the microphone and system-audio permissions across rebuilds.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/.build/Shepit.app"
DEST="$HOME/Applications/Shepit.app"
CALLS="$(defaults read local.callrecorder callsDir 2>/dev/null || echo "$HOME/Calls")"

# The install below quits the app: a recording in progress would stop mid-call. Checked again
# right before the quit, since an auto-record can start while swiftc runs.
no_recording() {
  if [ -n "$(find "$CALLS" -maxdepth 2 -name status -mtime -10s 2>/dev/null)" ] && [ -z "${FORCE:-}" ]; then
    echo "build: a recording is in progress; run again after it stops (or FORCE=1 ./build.sh)" >&2
    exit 1
  fi
}
no_recording

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
swiftc -O -target arm64-apple-macosx15.0 -o "$OUT/Contents/MacOS/Shepit" "$HERE"/app/*.swift
cp "$HERE/app/Info.plist" "$OUT/Contents/Info.plist"
mkdir -p "$OUT/Contents/Resources"
cp -R "$HERE"/app/*.lproj "$OUT/Contents/Resources/"   # UI translations
/usr/libexec/PlistBuddy -c "Add :CallRecorderRepo string $HERE" "$OUT/Contents/Info.plist"
COMMIT="$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo dev)$(git -C "$HERE" diff --quiet HEAD 2>/dev/null || echo +)"
/usr/libexec/PlistBuddy -c "Add :ShepitCommit string $COMMIT" "$OUT/Contents/Info.plist"
codesign --force --sign - --identifier local.callrecorder \
  -r='designated => identifier "local.callrecorder"' "$OUT"

# From here until the old app is gone the app starts no recording (app/Support.swift isBuilding).
# One status tick (1 s) later, a recording started just before the marker shows in no_recording.
MARK="$CALLS/.building"
mkdir -p "$CALLS" && touch "$MARK"
trap 'rm -f "$MARK"' EXIT
sleep 2
no_recording
# -a: the in-app update runs this script as the app's child, and pkill skips its own ancestors
# without -a, so the old app would stay up and `open` below would only bring it to the front.
pkill -a -x Shepit 2>/dev/null || true
pkill -x CallRecorder 2>/dev/null || true  # the app before the rename
mkdir -p "$HOME/Applications"
rm -rf "$DEST" "$HOME/Applications/CallRecorder.app"
cp -R "$OUT" "$DEST"
rm -f "$MARK"  # before open: the new build may start recording at once
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
open -g "$DEST"
echo "built: $DEST"
