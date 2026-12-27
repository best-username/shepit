#!/bin/bash
# Checks how install.sh ends: a missing Claude Code or Codex is not an install error (exit 0, the
# right hints), while a real failure (brew, build) still exits non-zero before "Done". Runs a copy of
# install.sh with fake brew/uv/shasum/build.sh, a temp HOME, and temp folders in place of
# /opt/homebrew/bin, /usr/local/bin and /Applications, so nothing real is installed or found.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; echo "--- output:" >&2; cat "$T/out" >&2; exit 1; }

R="$T/repo" HB="$T/homebrew-bin" UL="$T/usr-local-bin" APPS="$T/Applications"
mkdir -p "$R/models" "$T/bin"
sed -e "s#\"/opt/homebrew/bin/\$1\"#\"$HB/\$1\"#" -e "s#\"/usr/local/bin/\$1\"#\"$UL/\$1\"#" \
  -e "s# /Applications/# $APPS/#" "$HERE/install.sh" > "$R/install.sh"
for p in "$HB" "$UL" "$APPS"; do grep -q "$p" "$R/install.sh" || { echo "FAIL: $p not substituted" >&2; exit 1; }; done
chmod +x "$R/install.sh"
mkdir -p "$R/models/sherpa-onnx-pyannote-segmentation-3-0"
touch "$R/call" "$R/models/liblocalvqe.dylib" "$R/models/localvqe-v1.4-aec-200K-f32.gguf" \
  "$R/models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
printf '#!/bin/sh\necho "$*" >> "%s/build.args"\nexit "${FAKE_BUILD_RC:-0}"\n' "$T" > "$R/build.sh"
printf '#!/bin/sh\necho "$*" >> "%s/brew.calls"\nexit "${FAKE_BREW_RC:-0}"\n' "$T" > "$T/bin/brew"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/uv"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/shasum"   # models count as downloaded
chmod +x "$R/build.sh" "$T/bin/"*

exe() { mkdir -p "$(dirname "$1")"; printf '#!/bin/sh\n' > "$1"; chmod +x "$1"; }

# run_install [path of a fake CLI]...: a fresh HOME and CLI folders, then install.sh. Sets rc.
run_install() {
  rm -rf "$T/home" "$HB" "$UL" "$APPS" "$T/build.args" "$T/brew.calls"; mkdir -p "$T/home" "$HB" "$UL" "$APPS"
  for f in "$@"; do exe "$f"; done
  rc=0
  HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$R/install.sh" > "$T/out" 2>&1 || rc=$?
}
# Done is the last step (n of n): STEPS in install.sh matches the steps that ran, in either mode.
done_shown() { grep -qE '^== ([0-9]+)/\1 (Done|Готово)$' "$T/out"; }
no_claude() { grep -qE 'Claude Code (not found|не знайдено)' "$T/out"; }

run_install "$T/home/.local/bin/claude"
[ "$rc" = 0 ] || fail "Claude, no Codex: exit $rc"
grep -q "$T/home/.local/bin/claude" "$T/out" || fail "Claude, no Codex: Claude not reported"
! grep -qE 'Codex (found|знайдено)' "$T/out" || fail "Claude, no Codex: Codex reported"

run_install "$HB/codex"
[ "$rc" = 0 ] || fail "Codex, no Claude: exit $rc"
grep -q "$HB/codex" "$T/out" || fail "Codex, no Claude: Codex not reported"
no_claude || fail "Codex, no Claude: no Claude hint"

run_install "$APPS/ChatGPT.app/Contents/Resources/codex/codex"
[ "$rc" = 0 ] || fail "Codex inside ChatGPT.app: exit $rc"
grep -q "$APPS/ChatGPT.app/Contents/Resources/codex/codex" "$T/out" || fail "ChatGPT.app Codex not reported"

run_install
[ "$rc" = 0 ] || fail "no CLI: exit $rc"
no_claude || fail "no CLI: no Claude hint"
! grep -qE 'Codex (found|знайдено)' "$T/out" || fail "no CLI: Codex reported"
grep -qE '~/.local/bin/call --test' "$T/out" || fail "no CLI: did not reach the last hint"

# The Whisper model: a new Mac gets only turbo; with only large-v3 there, an update downloads none.
# Here shasum passes only for a file that is there, and curl "downloads" it.
cp "$T/bin/shasum" "$T/shasum.any"
printf '#!/bin/sh\nread -r _ f; [ -f "$f" ]\n' > "$T/bin/shasum"
printf '#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done; echo "$2" >> "%s/curl.files"; : > "$2"\n' "$T" > "$T/bin/curl"
chmod +x "$T/bin/curl"
run_install
[ "$rc" = 0 ] || fail "new Mac: exit $rc"
grep -q '/ggml-large-v3-turbo-q8_0.bin.part$' "$T/curl.files" || fail "new Mac: turbo not downloaded"
! grep -q large-v3-q5 "$T/curl.files" || fail "new Mac: large-v3 downloaded too"
rm "$R/models/ggml-large-v3-turbo-q8_0.bin" "$T/curl.files"; touch "$R/models/ggml-large-v3-q5_0.bin"
run_install
[ "$rc" = 0 ] || fail "update with large-v3: exit $rc"
[ ! -e "$T/curl.files" ] || fail "update with large-v3: downloaded $(cat "$T/curl.files")"
done_shown || fail "update with large-v3: Done not shown"
rm "$T/bin/curl" "$R/models/ggml-large-v3-q5_0.bin"; mv "$T/shasum.any" "$T/bin/shasum"

FAKE_BUILD_RC=1 run_install "$T/home/.local/bin/claude"
[ "$rc" != 0 ] || fail "failed build: exit 0"
! done_shown || fail "failed build: Done shown"

FAKE_BREW_RC=1 run_install "$T/home/.local/bin/claude"
[ "$rc" != 0 ] || fail "failed brew install: exit 0"
! done_shown || fail "failed brew install: Done shown"

# shepit-setup (Homebrew): no brew, no build, no LocalVQE; the models of a git install are brought
# over (not LocalVQE, not half-downloaded files), its ~/.local/bin/call link goes, the app is the
# formula's build. run_brew_setup <ShepitHomebrew of the installed app, or ""> <~/.local/bin/call target>
OLD="$T/old-clone" OPT="$T/opt/shepit" MS="$T/home/Library/Application Support/Shepit/models"
mkdir -p "$OLD/models/sherpa-onnx-pyannote-segmentation-3-0"
echo whisper > "$OLD/models/ggml-large-v3-turbo-q8_0.bin"
echo onnx > "$OLD/models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
touch "$OLD/models/liblocalvqe.dylib" "$OLD/models/ggml-large-v3-q5_0.bin.part" "$OLD/call"
run_brew_setup() {
  rm -rf "$T/home" "$T/build.args" "$T/brew.calls"
  mkdir -p "$T/home/Applications/Shepit.app/Contents" "$T/home/.local/bin"
  local plist="$T/home/Applications/Shepit.app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CallRecorderRepo string $OLD" "$plist" >/dev/null
  if [ -n "$1" ]; then  # set up before: the models are there
    /usr/libexec/PlistBuddy -c "Add :ShepitHomebrew string $1" "$plist" >/dev/null
    mkdir -p "$MS/sherpa-onnx-pyannote-segmentation-3-0" && touch "$MS/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
  fi
  ln -s "$2" "$T/home/.local/bin/call"
  rc=0
  HOME="$T/home" SHEPIT_HOMEBREW="$OPT" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$R/install.sh" > "$T/out" 2>&1 || rc=$?
}

run_brew_setup "" "$OLD/call"
[ "$rc" = 0 ] || fail "brew setup from git: exit $rc"
[ "$(cat "$MS/ggml-large-v3-turbo-q8_0.bin")" = whisper ] || fail "brew setup: Whisper model not brought over"
[ -f "$MS/sherpa-onnx-pyannote-segmentation-3-0/model.onnx" ] || fail "brew setup: diarization model not brought over"
[ ! -e "$MS/liblocalvqe.dylib" ] || fail "brew setup: LocalVQE copied (the formula has its own)"
[ ! -e "$MS/ggml-large-v3-q5_0.bin.part" ] || fail "brew setup: a half-downloaded file copied"
[ -f "$OLD/models/ggml-large-v3-turbo-q8_0.bin" ] || fail "brew setup: the old clone's model moved away"
[ ! -L "$T/home/.local/bin/call" ] || fail "brew setup: ~/.local/bin/call to the old clone kept"
[ "$(cat "$T/build.args")" = "--install $OPT/Shepit.app" ] || fail "brew setup: build.sh got '$(cat "$T/build.args" 2>/dev/null)'"
[ ! -e "$T/brew.calls" ] || fail "brew setup: called brew ($(cat "$T/brew.calls"))"
grep -qE '^(Next|Далі): call --test' "$T/out" || fail "brew setup: no call --test hint"
done_shown || fail "brew setup: Done not shown"
grep -qE 'no longer needs the clone|більше не потрібен' "$T/out" || fail "brew setup: no word that the clone can go"

run_brew_setup "$OPT" "$T/elsewhere/call"   # already Homebrew's (an upgrade); someone else's call link
[ "$rc" = 0 ] || fail "brew setup again: exit $rc"
! grep -qE 'Bringing the models over|Переношу моделі' "$T/out" || fail "brew setup again: migrated a second time"
[ -L "$T/home/.local/bin/call" ] || fail "brew setup: removed a call link that is not the clone's"
[ "$(cat "$T/build.args")" = "--install $OPT/Shepit.app" ] || fail "brew setup again: app not installed"

mv "$OLD/models" "$OLD/models.full" && mkdir "$OLD/models"   # a clone with no models yet
# so everything is downloaded; the fake tar "unpacks" the diarization model: tar -xjf FILE -C DIR
printf '#!/bin/sh\nmkdir -p "$4/sherpa-onnx-pyannote-segmentation-3-0" && touch "$4/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"\n' > "$T/bin/tar"
chmod +x "$T/bin/tar"
run_brew_setup "" "$OLD/call"
rm "$T/bin/tar"
[ "$rc" = 0 ] || fail "brew setup from a clone with no models: exit $rc"
done_shown || fail "brew setup from a clone with no models: Done not shown"
rmdir "$OLD/models" && mv "$OLD/models.full" "$OLD/models"

FAKE_BUILD_RC=1 run_brew_setup "" "$OLD/call"   # from git, the app refused (a recording): the clone is still needed
[ "$rc" != 0 ] || fail "brew setup from git, failed app install: exit 0"
! grep -qE 'no longer needs the clone|більше не потрібен' "$T/out" || fail "brew setup: told to delete the clone the app still runs from"

FAKE_BUILD_RC=1 run_brew_setup "$OPT" "$T/elsewhere/call"   # e.g. refused during a recording
[ "$rc" != 0 ] || fail "brew setup, failed app install: exit 0"
! done_shown || fail "brew setup, failed app install: Done shown"

echo "test_install: PASS"
