#!/bin/bash
# One-step setup on a new Mac: ./install.sh in the cloned repo. Safe to run again; each step is
# skipped when already done. Needs Apple Silicon, macOS 15+, Homebrew; ~1 GB of models.
# Installed with Homebrew it runs as shepit-setup (SHEPIT_HOMEBREW = the formula's opt prefix): the
# formula has installed the tools and built the app, so it fetches the models into
# ~/Library/Application Support/Shepit, brings them over from a git install, and puts the app in place.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BREW="${SHEPIT_HOMEBREW:-}"
M="$HERE/models"
[ -z "$BREW" ] || M="$HOME/Library/Application Support/Shepit/models"
# Steps are numbered ("== 3/8 ..."): the in-app update shows them as its progress (Updater.lastStep).
# The count is per mode (tests/test_install.sh checks that Done is the last one in both).
STEPS=8 STEP=0
[ -z "$BREW" ] || STEPS=5
say() { STEP=$((STEP + 1)); printf '\n== %s/%s %s\n' "$STEP" "$STEPS" "$*"; }
# Messages in the language of Shepit's UI: the first of uk/en among the app's own, else the system's,
# preferred languages (what macOS picks for the app), else English.
UK="$({ defaults read local.callrecorder AppleLanguages 2>/dev/null || defaults read -g AppleLanguages 2>/dev/null; } \
  | tr -d ' "(),' | grep -m1 -E '^(uk|en)' | grep '^uk' || true)"
t() { if [ -n "$UK" ]; then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi; }

[ "$(uname -m)" = arm64 ] || { t "Потрібен Mac на Apple Silicon" "Shepit needs a Mac with Apple Silicon" >&2; exit 1; }
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ] || { t "Потрібна macOS 15 або новіша" "Shepit needs macOS 15 or later" >&2; exit 1; }
[ -n "$BREW" ] || xcode-select -p >/dev/null 2>&1 || { xcode-select --install || true; t "Встанови Command Line Tools і запусти ./install.sh ще раз" "Install the Command Line Tools, then run ./install.sh again" >&2; exit 1; }
[ -n "$BREW" ] || command -v brew >/dev/null || { t "Потрібен Homebrew: https://brew.sh" "Shepit needs Homebrew: https://brew.sh" >&2; exit 1; }

if [ -z "$BREW" ]; then
  say "Homebrew: whisper.cpp, uv, jq"
  for f in whisper.cpp uv jq; do brew list --formula "$f" >/dev/null 2>&1 || brew install "$f"; done
else
  # From a git install: the app names its clone; its models are cloned (APFS, no extra space), not
  # downloaded again. LocalVQE is the formula's own. The clone itself is left as it is.
  old="$(/usr/libexec/PlistBuddy -c "Print :CallRecorderRepo" "$HOME/Applications/Shepit.app/Contents/Info.plist" 2>/dev/null || true)"
  if [ -n "$old" ] && [ -d "$old/models" ] && [ "$old" != "$HERE" ] \
      && ! /usr/libexec/PlistBuddy -c "Print :ShepitHomebrew" "$HOME/Applications/Shepit.app/Contents/Info.plist" >/dev/null 2>&1; then
    t "Переношу моделі з $old" "Bringing the models over from $old"
    mkdir -p "$M"
    for f in "$old/models"/*; do
      [ -e "$f" ] || continue  # an empty models folder: the glob stays as it is
      n="$(basename "$f")"
      case "$n" in liblocalvqe.dylib|localvqe-*|*.part) continue ;; esac
      [ -e "$M/$n" ] || cp -cR "$f" "$M/$n" 2>/dev/null || cp -R "$f" "$M/$n"
    done
    # install.sh linked ~/.local/bin/call to the clone; Homebrew's call takes over.
    if [ "$(readlink "$HOME/.local/bin/call" 2>/dev/null)" = "$old/call" ]; then rm -f "$HOME/.local/bin/call"; fi
    migrated="$old"  # the clone is still the installed app's pipeline until the app below is in place
  fi
fi

say "$(t "Python для обробки (uv качає Python 3.12 і numpy один раз, тут, а не на першому дзвінку)" "Python for processing (uv fetches Python 3.12 and numpy once, here rather than on the first call)")"
uv run --quiet --no-project --python 3.12 --with numpy python -c 'import numpy'
uv run --quiet --no-project --python 3.12 --with numpy --with sherpa-onnx==2.0.3 python -c 'import sherpa_onnx'  # diarize.py; the same pin as process-call.sh

say "$(t "Моделі розпізнавання (~900 МБ, один раз)" "Speech recognition models (~900 MB, once)")"
mkdir -p "$M"
fetch() {  # fetch <file> <url> <sha256>; a broken download resumes on the next run
  echo "$3  $M/$1" | shasum -a 256 -c --status 2>/dev/null && return 0
  curl -fL -C - --progress-bar -o "$M/$1.part" "$2"
  echo "$3  $M/$1.part" | shasum -a 256 -c --status || { rm -f "$M/$1.part"; echo "$1: checksum mismatch" >&2; exit 1; }
  mv "$M/$1.part" "$M/$1"
}
# The default model, unless only the other one is here (switched to it, turbo deleted): each model is
# downloaded only when it is needed, large-v3 by the app when it is turned on.
if [ -f "$M/ggml-large-v3-turbo-q8_0.bin" ] || [ ! -f "$M/ggml-large-v3-q5_0.bin" ]; then
  fetch ggml-large-v3-turbo-q8_0.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q8_0.bin \
    317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1
fi
fetch ggml-silero-v5.1.2.bin https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin \
  29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf

say "$(t "Розрізнення співрозмовників за голосом (~30 МБ, один раз)" "Telling the speakers apart by voice (~30 MB, once)")"
fetch sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 \
  https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 \
  24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488
# unpacked aside and moved in whole, so a cut-off unpack is redone next time rather than kept
if [ ! -f "$M/sherpa-onnx-pyannote-segmentation-3-0/model.onnx" ]; then
  rm -rf "$M/.unpack" && mkdir -p "$M/.unpack"
  tar -xjf "$M/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2" -C "$M/.unpack"
  rm -rf "$M/sherpa-onnx-pyannote-segmentation-3-0"
  mv "$M/.unpack/sherpa-onnx-pyannote-segmentation-3-0" "$M/" && rm -rf "$M/.unpack"
fi
fetch wespeaker_en_voxceleb_resnet34_LM.onnx \
  https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/wespeaker_en_voxceleb_resnet34_LM.onnx \
  ce2c5db3fb2c438f1d58de35577c951bc27ea0d41ef74968de4a480a1a59e39b

if [ -z "$BREW" ]; then
  say "$(t "LocalVQE (прибирає луну з динаміків)" "LocalVQE (removes the speaker echo)")"
  [ -f "$M/liblocalvqe.dylib" ] && [ -f "$M/localvqe-v1.4-aec-200K-f32.gguf" ] || "$HERE/localvqe.sh"

  say "$(t "Застосунок" "The app")"
  "$HERE/build.sh"

  say "$(t "Команда call" "The call command")"
  mkdir -p "$HOME/.local/bin"
  ln -sf "$HERE/call" "$HOME/.local/bin/call"
else
  # The same bundle id and signature as a git install, at the same place: permissions, the login
  # item and callrec:// carry over. Refused during a recording, like build.sh.
  say "$(t "Застосунок у ~/Applications" "The app, in ~/Applications")"
  "$HERE/build.sh" --install "$BREW/Shepit.app"
  # Only this copy opens callrec:// links, not the build left in Homebrew's folder.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$(cd -P "$BREW/Shepit.app" && pwd)" 2>/dev/null || true
  [ -z "${migrated:-}" ] || t "Клон $migrated більше не потрібен Shepit: його можна видалити, коли захочеш." \
    "Shepit no longer needs the clone at $migrated: delete it whenever you like."
fi

say "$(t "Готово" "Done")"
# The same places the app looks in (Settings.cliPath) and then passes to process-call.sh. Prints the
# path, or nothing when not found; always exits 0, so a missing CLI does not end the script (set -e).
cli() { for c in "$HOME/.local/bin/$1" "/opt/homebrew/bin/$1" "/usr/local/bin/$1"; do [ -x "$c" ] && { echo "$c"; return 0; }; done; return 0; }
claude="$(cli claude)" codex="$(cli codex)"
# The ChatGPT/Codex desktop app carries its own codex CLI somewhere under Resources (Settings.findCodex).
[ -n "$codex" ] || codex="$(find /Applications/{ChatGPT,Codex}.app/Contents/Resources ~/Applications/{ChatGPT,Codex}.app/Contents/Resources \
  -name codex -type f -perm +111 2>/dev/null | head -1 || true)"
if [ -n "$codex" ]; then
  t "Codex знайдено ($codex): саммарі може писати він (Налаштування → Саммарі), якщо в Codex виконано вхід." \
    "Codex found ($codex): it can write the summaries (Settings → Summary) once you are signed in to Codex."
fi
if [ -n "$claude" ]; then
  t "Саммарі: Claude Code знайдено ($claude). Він має бути залогінений: запусти claude один раз." \
    "Summary: Claude Code found ($claude). It must be signed in: run claude once."
elif other="$(command -v claude)"; then
  t "Саммарі: claude є в $other, але Shepit шукає лише в ~/.local/bin, /opt/homebrew/bin, /usr/local/bin." \
    "Summary: claude is in $other, but Shepit looks only in ~/.local/bin, /opt/homebrew/bin, /usr/local/bin."
  t "  Зроби: ln -s \"$other\" ~/.local/bin/claude" "  Run: ln -s \"$other\" ~/.local/bin/claude"
else
  t "Саммарі: Claude Code не знайдено. Без нього результат — транскрипт; або встанови claude, або вибери Codex чи API в налаштуваннях." \
    "Summary: Claude Code not found. Without it you get a transcript; install claude, or pick Codex or an API in the settings."
fi
t "Глосарій (імена й терміни для розпізнавання): скопіюй ~/Calls/glossary.md з іншого Мака, якщо він є." \
  "Glossary (names and terms for recognition): copy ~/Calls/glossary.md from your other Mac, if you have one."
# Homebrew's call is on the PATH of the shell that ran shepit-setup.
case "${BREW:+brew}:$PATH:" in
  brew:*|*":$HOME/.local/bin:"*) t "Далі: call --test — дозволь мікрофон і системний звук, повтори до test: PASS." \
      "Next: call --test. Allow the microphone and system audio, repeat until test: PASS." ;;
  *) t "Далі: ~/.local/bin/call --test — дозволь мікрофон і системний звук, повтори до test: PASS." \
       "Next: ~/.local/bin/call --test. Allow the microphone and system audio, repeat until test: PASS."
     t "Щоб писати просто call: echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc і відкрий новий термінал." \
       "To type just call: echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc and open a new terminal." ;;
esac
