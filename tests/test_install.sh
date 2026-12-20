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
printf '#!/bin/sh\nexit "${FAKE_BUILD_RC:-0}"\n' > "$R/build.sh"
printf '#!/bin/sh\nexit "${FAKE_BREW_RC:-0}"\n' > "$T/bin/brew"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/uv"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/shasum"   # models count as downloaded
chmod +x "$R/build.sh" "$T/bin/"*

exe() { mkdir -p "$(dirname "$1")"; printf '#!/bin/sh\n' > "$1"; chmod +x "$1"; }

# run_install [path of a fake CLI]...: a fresh HOME and CLI folders, then install.sh. Sets rc.
run_install() {
  rm -rf "$T/home" "$HB" "$UL" "$APPS"; mkdir -p "$T/home" "$HB" "$UL" "$APPS"
  for f in "$@"; do exe "$f"; done
  rc=0
  HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$R/install.sh" > "$T/out" 2>&1 || rc=$?
}
done_shown() { grep -qE '^== [0-9]+/[0-9]+ (Done|Готово)$' "$T/out"; }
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

FAKE_BUILD_RC=1 run_install "$T/home/.local/bin/claude"
[ "$rc" != 0 ] || fail "failed build: exit 0"
! done_shown || fail "failed build: Done shown"

FAKE_BREW_RC=1 run_install "$T/home/.local/bin/claude"
[ "$rc" != 0 ] || fail "failed brew install: exit 0"
! done_shown || fail "failed brew install: Done shown"

echo "test_install: PASS"
