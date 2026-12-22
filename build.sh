#!/bin/bash
# Build Shepit.app (ad-hoc signed) into ~/Applications and register its callrec:// scheme.
# The signature's designated requirement is the bundle id alone, not the binary's hash, so macOS
# can keep the microphone and system-audio permissions across rebuilds.
#   ./build.sh                 build from app/*.swift and install it
#   ./build.sh --bundle DIR    only build DIR/Shepit.app, touching nothing else (the Homebrew formula,
#                              with SHEPIT_HOMEBREW=<its opt prefix> and SHEPIT_COMMIT=<label>)
#   ./build.sh --install APP   install a Shepit.app built before (shepit-setup: Homebrew's build)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/.build/Shepit.app"
DEST="$HOME/Applications/Shepit.app"
MODE="${1:-}"

# Writes Shepit.app into $OUT. Homebrew: the app runs the pipeline from <prefix>/libexec (a stable
# path, unlike the versioned Cellar folder) and knows it is a Homebrew install by ShepitHomebrew.
build() {
  rm -rf "$OUT"
  mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
  # The module cache goes to TMPDIR: Homebrew's build sandbox lets swiftc write nowhere else.
  swiftc -O -target arm64-apple-macosx15.0 -module-cache-path "${TMPDIR:-/tmp}/shepit-module-cache" \
    -o "$OUT/Contents/MacOS/Shepit" "$HERE"/app/*.swift
  cp "$HERE/app/Info.plist" "$OUT/Contents/Info.plist"
  cp -R "$HERE"/app/*.lproj "$OUT/Contents/Resources/"   # UI translations
  local plist="$OUT/Contents/Info.plist" commit repo="$HERE"
  [ -z "${SHEPIT_HOMEBREW:-}" ] || repo="$SHEPIT_HOMEBREW/libexec"
  /usr/libexec/PlistBuddy -c "Add :CallRecorderRepo string $repo" "$plist"
  [ -z "${SHEPIT_HOMEBREW:-}" ] || /usr/libexec/PlistBuddy -c "Add :ShepitHomebrew string $SHEPIT_HOMEBREW" "$plist"
  commit="${SHEPIT_COMMIT:-$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || echo dev)$(git -C "$HERE" diff --quiet HEAD 2>/dev/null || echo +)}"
  /usr/libexec/PlistBuddy -c "Add :ShepitCommit string $commit" "$plist"
  codesign --force --sign - --identifier local.callrecorder \
    -r='designated => identifier "local.callrecorder"' "$OUT"
}

if [ "$MODE" = --bundle ]; then
  OUT="${2:?usage: build.sh --bundle DIR}/Shepit.app"
  build
  echo "built: $OUT"
  exit 0
fi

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

if [ "$MODE" = --install ]; then
  OUT="${2:?usage: build.sh --install APP}"
  [ -x "$OUT/Contents/MacOS/Shepit" ] || { echo "build: no Shepit.app at $OUT" >&2; exit 1; }
  # The install deletes $DEST first: a source inside it would be gone before the copy.
  if [ -d "$DEST" ]; then
    case "$(cd -P "$OUT" && pwd)/" in "$(cd -P "$DEST" && pwd)/"*)
      echo "build: $OUT is the installed app itself" >&2; exit 1 ;; esac
  fi
else
  OUT="$HERE/.build/Shepit.app"
  build
fi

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
cp -R "$OUT/" "$DEST"
rm -f "$MARK"  # before open: the new build may start recording at once
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
open -g "$DEST"
echo "built: $DEST"
