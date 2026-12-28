#!/bin/bash
# process-call.sh <call-folder>
# Turns a Shepit call folder into audio-raw.m4a (stereo as recorded: mic left, call right),
# audio.m4a (mono mix, echo removed by clean.py), transcript.txt (Whisper's, with misheard names and
# terms fixed by the summary writer; Whisper's own in transcript-raw.txt) and summary.md. A v1 folder
# (stereo audio.m4a) is migrated first: its old transcript and summary are kept as *-v1.
# Each step is skipped when its output already exists, so a re-run resumes where the last one failed.
# Runs one at a time (lockf): two Whisper runs at once would need 6+ GB.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CALLS="${CALLS_DIR:-$HOME/Calls}"
if [ -z "${CALLREC_LOCKED:-}" ]; then
  mkdir -p "$CALLS"
  CALLREC_LOCKED=1 exec /usr/bin/lockf -k "$CALLS/.pipeline.lock" "$0" "$@"
fi
# Installed with Homebrew (the files are in a Cellar keg): run from a copy, since `brew upgrade`
# deletes the old version's files, which would pull them from under a run in progress.
if [ -z "${CALLREC_SNAPSHOT:-}" ] && case "$(cd -P "$HERE" && pwd)" in */Cellar/*) true ;; *) false ;; esac; then
  SNAP="$(mktemp -d "${TMPDIR:-/tmp}/shepit-pipeline.XXXXXX")"
  cp -cR "$HERE/" "$SNAP/" 2>/dev/null || cp -R "$HERE/" "$SNAP/"
  CALLREC_SNAPSHOT="$SNAP" exec "$SNAP/process-call.sh" "$@"
fi

DIR="$(cd "${1:?usage: process-call.sh <call-folder>}" && pwd)"
GLOSSARY="${GLOSSARY:-$CALLS/glossary.md}"
WHISPER_BIN="${WHISPER_BIN:-whisper-cli}"
LANGUAGE="${CALLREC_LANG:-auto}"          # a Whisper language code or auto, from the settings window
SUMMARY="${CALLREC_SUMMARY:-claude}"      # claude | codex | api | none, from the settings window
# Optional: without Claude Code the transcript is the result and the folder keeps its time name.
CLAUDE_BIN="${CLAUDE_BIN:-$(command -v claude || echo "$HOME/.local/bin/claude")}"
CODEX_BIN="${CODEX_BIN:-$(command -v codex || echo /opt/homebrew/bin/codex)}"
# A 30-min call on sonnet: high ~1.5 min and ~$0.1; medium 16 s but half the detail; max ~11 min.
# Redo a summary: rm <folder>/summary.md; CALLREC_SUMMARY_EFFORT=max (or CALLREC_SUMMARY_MODEL=opus) process-call.sh <folder>
SUMMARY_MODEL="${CALLREC_SUMMARY_MODEL:-sonnet}"
SUMMARY_EFFORT="${CALLREC_SUMMARY_EFFORT:-high}"
# Downloaded models: <repo>/models for a git install; the app passes ~/Library/Application Support/Shepit/models
# for Homebrew, where <repo>/models holds only LocalVQE (clean.py), built with the formula.
export CALLREC_MODELS="${CALLREC_MODELS:-$HERE/models}"
MODEL="${CALLREC_MODEL:-$CALLREC_MODELS/ggml-large-v3-turbo-q8_0.bin}"   # chosen in the settings (Моделі)
# by hand, on a Mac that has only large-v3 (install.sh does not bring turbo back)
[ -n "${CALLREC_MODEL:-}" ] || [ -f "$MODEL" ] || [ ! -f "$CALLREC_MODELS/ggml-large-v3-q5_0.bin" ] \
  || MODEL="$CALLREC_MODELS/ggml-large-v3-q5_0.bin"
VAD_MODEL="$CALLREC_MODELS/ggml-silero-v5.1.2.bin"
DIARIZE="${CALLREC_DIARIZE:-off}"           # on: the others told apart by voice, a language per turn; off: one track per channel
SHERPA_ONNX=2.0.3                           # diarize.py's sherpa-onnx, pinned (install.sh fetches the same)
STEP=start

# Run by hand from a terminal: keep the output in the folder's log as well.
if [ -t 1 ]; then exec > >(tee -a "$DIR/log.txt") 2>&1; fi

# Notifications and speaker labels in the language of Shepit's UI (same rule as install.sh and call);
# CALLREC_UI_LANG (uk | en) overrides it, for the tests.
UK="$({ if [ -n "${CALLREC_UI_LANG:-}" ]; then echo "$CALLREC_UI_LANG"; else
  defaults read local.callrecorder AppleLanguages 2>/dev/null || defaults read -g AppleLanguages 2>/dev/null; fi; } \
  | tr -d ' "(),' | grep -m1 -E '^(uk|en)' | grep '^uk' || true)"
t() { if [ -n "$UK" ]; then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi; }
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
notify() {
  [ -n "${CALLREC_NO_NOTIFY:-}" ] && return 0
  osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
    -e 'end run' "Shepit" "$1" >/dev/null 2>&1 || true
}
# An EXIT trap, not ERR: /bin/bash 3.2 runs ERR only after a failed *simple* command, so a
# failing pipeline or subshell (the summary step) would exit through `set -e` silently.
on_exit() {
  local rc=$?
  [ -z "${CALLREC_SNAPSHOT:-}" ] || rm -rf "$CALLREC_SNAPSHOT"
  [ "$rc" -eq 0 ] && return 0
  rm -rf "$DIR/transcript.tmp" "$DIR/transcript.fixed" "$DIR/summary.tmp" "$DIR/.tmp" "$DIR"/*.part
  log "error: $STEP"
  notify "$(t "Не вдалося: $STEP — $(basename "$DIR")" "Failed: $STEP — $(basename "$DIR")")"
}
trap on_exit EXIT

duration() { afinfo "$1" | awk -F': ' '/estimated duration/ { print $2 }'; }
channels() { afinfo "$1" | awk '/^Data format:/ { print $3; exit }'; }
# encode <wav> <m4a> <bitrate>: via .tmp, so a killed encode never leaves a finished-looking file
encode() {
  mkdir -p "$DIR/.tmp"
  afconvert -f m4af -d aac -b "$3" "$1" "$DIR/.tmp/encode.m4a"
  awk -v a="$(duration "$1")" -v b="$(duration "$DIR/.tmp/encode.m4a")" \
    'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d <= 1) }' \
    || { log "$(basename "$2") and $(basename "$1") durations differ"; false; }
  mv "$DIR/.tmp/encode.m4a" "$2"
}
clean() { uv run --quiet --no-project --python 3.12 --with numpy python "$HERE/clean.py" "$@"; }
# tracks <wav> <me|others> [diarize.py options]: "<file> TAB <language>" per Whisper track. diarize.py
# splits the channel into turns by voice (the others; the mic is one speaker) and glues each
# language's turns into one speech-only track, with <file>.turns to map words back to their call
# time and speaker. CALLREC_DIARIZE=off, or diarize.py failing, gives the whole channel as one track
# in the language of the settings, as before.
tracks() {
  local wav="$1" who="$2"; shift 2
  if [ "$DIARIZE" != off ] && CALLREC_MODEL="$MODEL" WHISPER_BIN="$WHISPER_BIN" uv run --quiet --no-project --python 3.12 --with numpy --with "sherpa-onnx==$SHERPA_ONNX" \
      python "$HERE/diarize.py" "$wav" "$DIR/.tmp" "$who" --language "$LANGUAGE" "$@" > "$DIR/.tmp/$who.tracks"; then
    cat "$DIR/.tmp/$who.tracks"
  else
    [ "$DIARIZE" = off ] || log "warning: diarize $who failed: one track, no speakers told apart" >&2
    printf '%s\t%s\n' "$wav" "$LANGUAGE"
  fi
}
TAB="$(printf '\t')"  # BSD sed takes no \t in a replacement
# One word per line (<start> TAB <end> TAB <word>): with the glossary prompt Whisper glues replies
# minutes apart into one segment stamped with the first one's time; words keep their own.
# transcribe <wav> [language]: the language of this track, else the setting.
transcribe() {
  "$WHISPER_BIN" -m "$MODEL" -l "${2:-$LANGUAGE}" -np --prompt "$(glossary_prompt)" --carry-initial-prompt \
    --vad -vm "$VAD_MODEL" -ml 1 -sow -f "$1" \
    | sed -nE "s/^\[([0-9:]+\.[0-9]+) --> ([0-9:]+\.[0-9]+)\] +([^ ].*)\$/\1${TAB}\2${TAB}\3/p"
}
# place <track.wav> <me|others> <n>: Whisper's words of a track → phrases at their call time: <start>
# TAB <speaker> TAB <last word's start> TAB <text>. <track>.turns (start, end, speaker, offset in the
# track, number in the channel per turn) says whose a word is: the last turn starting in the track at
# or before the word's middle (at most 0.5 s in: Whisper stretches the end of a word over the silence
# after it; 0.3 s, the gap between turns, gives more words to the wrong speaker); its time is clamped
# into that turn. Whisper's times drift, so a change of turn within 3 words and 1.5 s of a sentence
# start moves there, unless a whole short reply would go to the other speaker or the turn already
# starts with a capital letter (a reply to a cut-off sentence) or one speaker goes on after somebody
# else. No turns file: the track is the whole channel, times stay, one speaker.
# A phrase ends with a sentence, a turn's speaker, a turn on another language's track (a skipped
# number) or a pause (1.5 s from word to word), so the other channel never cuts into it; Whisper can
# go a minute without a full stop, so past 20 words it also ends at a comma, at 40 anywhere.
# Labels: Я / Інші (one voice among the others) / Співрозмовник N, in English Me / Others / Speaker N.
place() {
  LC_ALL=C awk -F "$TAB" -v OFS="$TAB" -v tf="${1%.wav}.turns" -v who="$2" -v n="$3" \
      -v me="$(t Я Me)" -v one="$(t Інші Others)" -v pre="$(t "Співрозмовник " "Speaker ")" '
    function sec(x,  p) { split(x, p, ":"); return p[1] * 3600 + p[2] * 60 + p[3] }
    function stamp(x) { return sprintf("%02d:%02d:%06.3f", int(x / 3600), int(x / 60) % 60, x - int(x / 60) * 60) }
    function abs(x) { return x < 0 ? -x : x }
    function call(x, c,  d) {   # track time → call time, inside turn c
      if (!m) return x
      d = x - o[c]; if (d < 0) d = 0; if (d > e[c] - s[c]) d = e[c] - s[c]; return s[c] + d
    }
    # LC_ALL=C: awk sees bytes, so capitals past A-Z are listed, not a range
    function capital(x) { return x ~ /^([A-Z]|А|Б|В|Г|Ґ|Д|Е|Ё|Є|Ж|З|И|І|Ї|Й|К|Л|М|Н|О|П|Р|С|Т|У|Ф|Х|Ц|Ч|Ш|Щ|Ы|Э|Ю|Я|Ą|Ć|Ę|Ł|Ń|Ó|Ś|Ź|Ż|Ä|Ö|Ü|À|Â|Æ|Ç|È|É|Ê|Ë|Î|Ï|Ô|Œ|Ù|Û|Á|Í|Ñ|Ú|Ã|Õ|Ì|Ò|¿|¡)/ }
    function all(from, to, run,  x) { for (x = from; x <= to; x++) if (r[turn[x]] != run) return 0; return 1 }
    function flush() { if (text != "") print stamp(from), (who == "me" ? me : n <= 1 ? one : pre spk), stamp(last), text; text = "" }
    BEGIN { while ((getline line < tf) > 0) { split(line, f, "\t"); m++; s[m] = f[1]; e[m] = f[2]; k[m] = f[3]; o[m] = f[4]; q[m] = f[5]
      # r: turns of one speaker with nobody between them, on this track or another, are one run
      r[m] = r[m - 1] + (m == 1 || k[m] != k[m - 1] || q[m] - q[m - 1] > 1) } }
    { a[NR] = sec($1); mid = (sec($2) - a[NR]) / 2; mid = a[NR] + (mid < 0 ? 0 : mid > 0.5 ? 0.5 : mid); w[NR] = $3
      first[NR] = NR == 1 || w[NR - 1] ~ /([.?!]|…)$/
      c = 1; for (i = 2; i <= m && o[i] <= mid; i++) c = i; turn[NR] = c
      # a long word that overlaps this one can have a later middle: it still comes no later than this one
      for (i = NR - 1; i && turn[i] > c && a[i] <= a[NR]; i--) turn[i] = c }
    END {
      for (j = 2; j <= NR; j++) if (turn[j] != turn[j - 1] && !first[j])
        for (d = 1; d <= 3; d++) {
          i = first[j - d] ? j - d : first[j + d] && !capital(w[j]) ? j + d : 0
          # the words that move are of one run, and at least one word of it stays when they leave it; the turns are the
          # ones after earlier moves, so they never go back in time
          stay = r[turn[j]] != r[turn[j - 1]]
          if (stay && k[turn[j]] == k[turn[j - 1]]) break   # one speaker, somebody between: a move only breaks the order
          if (i && abs(a[i] - a[j]) <= 1.5 && (i < j ? all(i - stay, j - 1, r[turn[j - 1]]) : all(j, i - 1 + stay, r[turn[j]]))) {
            for (x = i; x < j; x++) turn[x] = turn[j]
            for (x = j; x < i; x++) turn[x] = turn[j - 1]
            break
          }
        }
      for (j = 1; j <= NR; j++) {
        c = turn[j]; at = call(a[j], c)
        if (first[j] || (m && r[c] != run) || at - last > 1.5 || size >= (w[j - 1] ~ /,$/ ? 20 : 40)) {
          flush(); from = at; spk = m ? k[c] : 1; run = r[c]; size = 0
        }
        text = text (text == "" ? "" : " ") w[j]; last = at; size++
      }
      flush()
    }'
}
# Phrases sorted by time → lines: a new line on a new speaker, a pause over 3 s, or for the
# phrase after 40 words.
# LC_ALL=C: macOS awk compares strings by collation, where «Я» and «Інші» come out equal.
lines() {
  LC_ALL=C awk -F "$TAB" '
    function sec(x,  p) { split(x, p, ":"); return p[1] * 3600 + p[2] * 60 + p[3] }
    $2 != who || sec($1) - last > 3 || n >= 40 {
      if (line != "") print line
      line = "[" substr($1, 1, 8) "] " $2 ":"; who = $2; n = 0
    }
    { line = line " " $4; last = sec($3); n += split($4, words, " ") }
    END { if (line != "") print line }'
}

# Canonical spellings from the glossary ("- SLA (кажуть …) — …" -> "SLA"), in file order:
# whisper.cpp keeps the end of an over-long prompt, so the most important entries go last.
# Any OpenAI-compatible chat API (OpenAI, Claude, OpenRouter, Ollama): system prompt as $1, the
# user message on stdin, the answer on stdout. The key goes to curl through stdin (-K -), never on its
# command line, where `ps` shows it.
summary_api() {
  [ -n "${CALLREC_API_MODEL:-}" ] || { log "$STEP: no API model in the settings" >&2; return 1; }
  jq -n --arg system "$1" --rawfile user /dev/stdin --arg model "$CALLREC_API_MODEL" \
    '{model: $model, messages: [{role: "system", content: $system}, {role: "user", content: $user}]}' \
    > "$DIR/.tmp/request.json"
  { [ -z "${CALLREC_API_KEY:-}" ] || printf 'header = "Authorization: Bearer %s"\n' "$CALLREC_API_KEY"; } \
    | curl -sS --fail-with-body --max-time 900 -K - -H 'Content-Type: application/json' \
        --data-binary @"$DIR/.tmp/request.json" "${CALLREC_API_URL:-https://api.openai.com/v1}/chat/completions" \
        > "$DIR/.tmp/response.json" \
    || { log "$STEP API: $(head -c 500 "$DIR/.tmp/response.json")" >&2; return 1; }
  jq -r '.choices[0].message.content // empty' "$DIR/.tmp/response.json"
}

# The writer chosen in the settings (the summary's, also used by the fix step) is there.
writer_ready() {
  case "$SUMMARY" in none) return 1 ;; claude) [ -x "$CLAUDE_BIN" ] ;; codex) [ -x "$CODEX_BIN" ] ;; *) return 0 ;; esac
}
# What the writer reads: the whole glossary, then the transcript.
with_glossary() { cat "$GLOSSARY" 2>/dev/null || true; printf '\n# Transcript\n\n'; cat "$DIR/transcript.txt"; }
# write_with <prompt> <out>: stdin to the writer, its answer into <out>; a failure is logged with its reason.
# No session file and no auto-memory folder: nothing about the call is left in ~/.claude/projects
# (kept cleanupPeriodDays, 365 here), so deleting the call folder deletes the call.
# CLAUDE_CODE_EFFORT_LEVEL beats --effort, and a Claude Code session exports the user's own level
# (max) to everything it starts, this app included: the first real daily got max and took 11 min.
# Codex: read-only sandbox, no session files; the input arrives as a <stdin> block after the prompt.
# Its stderr echoes the transcript, so it stays out of log.txt and only its tail is logged on a failure.
write_with() {
  mkdir -p "$DIR/.tmp"
  case "$SUMMARY" in
    codex)
      "$CODEX_BIN" exec --ephemeral --skip-git-repo-check --sandbox read-only -C "$DIR" \
          -c model_reasoning_effort=high ${CALLREC_CODEX_MODEL:+-m "$CALLREC_CODEX_MODEL"} \
          -o "$2" "$1" > /dev/null 2> "$DIR/.tmp/codex.log" \
        || { log "$STEP: Codex failed: $(tail -c 300 "$DIR/.tmp/codex.log" | tr '\n' ' ')(logged out? run codex login, then process again)"; return 1; } ;;
    api) summary_api "$1" > "$2" ;;
    *)
      (cd "$DIR" && CLAUDE_CODE_DISABLE_AUTO_MEMORY=1 CLAUDE_CODE_EFFORT_LEVEL="$SUMMARY_EFFORT" \
         "$CLAUDE_BIN" -p "$1" --model "$SUMMARY_MODEL" --effort "$SUMMARY_EFFORT" \
         --setting-sources project,local --tools "" --disable-slash-commands --strict-mcp-config \
         --no-session-persistence) > "$2" \
        || { log "$STEP: Claude Code failed: $(head -c 300 "$2" | tr '\n' ' ')(logged out? run claude once, then process again)"; return 1; } ;;
  esac
}
# fix_kept <whisper's> <fixed>: the fix kept every line, its time and speaker, and at least 90% of the words.
fix_kept() {
  local a b
  a="$(awk 'END { print NR }' "$1")"; b="$(awk 'END { print NR }' "$2")"
  [ "$a" = "$b" ] || { log "fix: $b lines instead of $a"; return 1; }
  [ "$(sed -E 's/^(\[[0-9:]+\] [^:]*):.*/\1/' "$1")" = "$(sed -E 's/^(\[[0-9:]+\] [^:]*):.*/\1/' "$2")" ] \
    || { log "fix: a time or a speaker changed"; return 1; }
  a="$(wc -w < "$1")"; b="$(wc -w < "$2")"
  [ $((b * 10)) -ge $((a * 9)) ] || { log "fix: $((b)) words instead of $((a))"; return 1; }
}

glossary_prompt() {
  [ -f "$GLOSSARY" ] || return 0
  awk '/^- / { s = substr($0, 3); sub(/ \(.*/, "", s); sub(/ —.*/, "", s); printf "%s%s", (n++ ? ", " : ""), s }' "$GLOSSARY"
}

STEP=migrate
if [ -f "$DIR/audio.m4a" ] && [ ! -f "$DIR/audio-raw.m4a" ] && [ "$(channels "$DIR/audio.m4a")" = 2 ]; then
  log "step: migrate"
  [ ! -f "$DIR/summary.md" ] || mv "$DIR/summary.md" "$DIR/summary-v1.md"
  [ ! -f "$DIR/transcript.txt" ] || mv "$DIR/transcript.txt" "$DIR/transcript-v1.txt"
  mv "$DIR/audio.m4a" "$DIR/audio-raw.m4a"  # last: until it has moved, a re-run carries on migrating
fi

STEP=audio
if ls "$DIR"/*.caf >/dev/null 2>&1 && [ ! -f "$DIR/audio-raw.m4a" ]; then
  log "step: audio"
  rm -rf "$DIR/.tmp"
  mkdir "$DIR/.tmp"
  for f in "$DIR"/*.caf; do
    afconvert -f WAVE -d LEI16@16000 -c 1 "$f" "$DIR/.tmp/$(basename "${f%.caf}").wav"
  done
  keep="$(tr -dc 0-9 2>/dev/null < "$DIR/keep-seconds" || true)"  # written by a quiet-call auto-stop
  uv run --quiet --no-project --python 3.12 --with numpy python "$HERE/merge.py" "$DIR/.tmp" "$DIR/raw16k.wav" ${keep:+--keep "$keep"}
  encode "$DIR/raw16k.wav" "$DIR/audio-raw.m4a" 64000
  rm -rf "$DIR"/*.caf "$DIR/.tmp" "$DIR/keep-seconds"  # raw16k.wav stays for the clean step
fi

STEP=clean
if [ ! -f "$DIR/audio.m4a" ]; then
  log "step: clean"
  if [ ! -f "$DIR/raw16k.wav" ]; then
    mkdir -p "$DIR/.tmp"
    afconvert -f WAVE -d LEI16@16000 "$DIR/audio-raw.m4a" "$DIR/.tmp/raw16k.wav"
    mv "$DIR/.tmp/raw16k.wav" "$DIR/raw16k.wav"
  fi
  clean "$DIR/raw16k.wav" "$DIR"
  encode "$DIR/mix16k.wav" "$DIR/audio.m4a" 48000
  rm -rf "$DIR/raw16k.wav" "$DIR/mix16k.wav" "$DIR/.tmp"
fi

STEP=transcript
if [ ! -f "$DIR/transcript.txt" ]; then
  log "step: transcript"
  mkdir -p "$DIR/.tmp"
  # a transcript redo: the stems come back from audio-raw.m4a, audio.m4a is left as it is
  if [ ! -f "$DIR/me16k.wav" ] || [ ! -f "$DIR/others16k.wav" ]; then
    afconvert -f WAVE -d LEI16@16000 "$DIR/audio-raw.m4a" "$DIR/.tmp/raw16k.wav"
    clean "$DIR/.tmp/raw16k.wav" "$DIR"
    rm -f "$DIR/mix16k.wav"
  fi
  # the number of people, when known (to redo a call whose voices were miscounted): <folder>/speakers
  # or CALLREC_SPEAKERS; it counts everyone on the call, me included
  people="$(tr -dc 0-9 2>/dev/null < "$DIR/speakers" || true)"; people="${people:-${CALLREC_SPEAKERS:-}}"
  others=""; [ -z "$people" ] || [ "$people" -lt 2 ] || others=$((people - 1))
  tracks "$DIR/others16k.wav" others ${others:+--speakers "$others"} \
    ${CALLREC_SPEAKER_THRESHOLD:+--threshold "$CALLREC_SPEAKER_THRESHOLD"} > "$DIR/.tmp/others.list"
  # the mic is one speaker: diarize.py only to guess the language of each turn
  if [ "$LANGUAGE" = auto ]; then tracks "$DIR/me16k.wav" me --speakers 1; else printf '%s\t%s\n' "$DIR/me16k.wav" "$LANGUAGE"; fi > "$DIR/.tmp/me.list"
  n="$(cut -f1 "$DIR/.tmp/others.list" | while IFS= read -r f; do [ ! -f "${f%.wav}.turns" ] || cut -f3 "${f%.wav}.turns"; done \
    | sort -u | awk 'END { print NR ? NR : 1 }')"
  log "whisper: $(basename "$MODEL" .bin), language $LANGUAGE"
  log "transcript: $n speaker(s) among the others; languages: $(cut -f2 "$DIR/.tmp/others.list" "$DIR/.tmp/me.list" | sort -u | tr '\n' ' ')"
  : > "$DIR/.tmp/words.txt"
  # the others first: at the same time they come first in the stable sort below
  while IFS="$TAB" read -r f lang; do
    transcribe "$f" "$lang" | place "$f" others "$n" >> "$DIR/.tmp/words.txt"
  done < "$DIR/.tmp/others.list"
  while IFS="$TAB" read -r f lang; do
    transcribe "$f" "$lang" | place "$f" me "$n" >> "$DIR/.tmp/words.txt"
  done < "$DIR/.tmp/me.list"
  LC_ALL=C sort -s -t "$TAB" -k1,1 "$DIR/.tmp/words.txt" | lines > "$DIR/transcript.tmp"
  mv "$DIR/transcript.tmp" "$DIR/transcript.txt"
  rm -rf "$DIR/me16k.wav" "$DIR/others16k.wav" "$DIR/.tmp" "$DIR/transcript-raw.txt"
fi

# Whisper hears names and English terms wrong even with the glossary prompt (it keeps only the
# prompt's last ~224 tokens). The summary writer gets the whole glossary and fixes the transcript
# before the summary; Whisper's own stays as transcript-raw.txt. A fix that loses a line, a time, a
# speaker or over a tenth of the words is thrown away, and a failed fix is not fatal: the summary
# step reports a broken writer. Not redone once the summary exists.
STEP=fix
if [ ! -f "$DIR/summary.md" ] && [ ! -f "$DIR/transcript-raw.txt" ] && grep -q '[^[:space:]]' "$DIR/transcript.txt" && writer_ready; then
  log "step: fix"
  if with_glossary | write_with "$(cat "$HERE/fix-prompt.md")" "$DIR/transcript.fixed" \
    && fix_kept "$DIR/transcript.txt" "$DIR/transcript.fixed"; then
    cp "$DIR/transcript.txt" "$DIR/transcript-raw.txt"
    awk 1 "$DIR/transcript.fixed" > "$DIR/transcript.tmp"   # awk 1: a last line without a newline gets one
    mv "$DIR/transcript.tmp" "$DIR/transcript.txt"
  else
    log "warning: fix: not applied, the transcript stays as Whisper wrote it"
  fi
  rm -f "$DIR/transcript.fixed"
fi

# The prompt is English; the summary is written in the language set for the call.
case "$LANGUAGE" in
  uk) SUMMARY_LANG=Ukrainian ;; en) SUMMARY_LANG=English ;; pl) SUMMARY_LANG=Polish ;; de) SUMMARY_LANG=German ;;
  fr) SUMMARY_LANG=French ;; es) SUMMARY_LANG=Spanish ;; it) SUMMARY_LANG=Italian ;; pt) SUMMARY_LANG=Portuguese ;;
  *) SUMMARY_LANG="the main language of the call" ;;
esac
PROMPT="$(cat "$HERE/summary-prompt.md")

Summary language: $SUMMARY_LANG."

STEP=summary
if [ -f "$DIR/summary.md" ]; then
  :
elif ! grep -q '[^[:space:]]' "$DIR/transcript.txt"; then
  log "summary: skipped, nobody spoke"
elif [ "$SUMMARY" = none ]; then
  log "summary: off in the settings; the transcript is the result"
elif [ "$SUMMARY" = claude ] && [ ! -x "$CLAUDE_BIN" ]; then
  log "summary: skipped, no Claude Code CLI (claude); the transcript is the result"
elif [ "$SUMMARY" = codex ] && [ ! -x "$CODEX_BIN" ]; then
  log "summary: skipped, no Codex CLI (codex); the transcript is the result"
else
  case "$SUMMARY" in
    codex) log "step: summary (Codex${CALLREC_CODEX_MODEL:+, $CALLREC_CODEX_MODEL})" ;;
    api) log "step: summary (API, ${CALLREC_API_MODEL:-no model})" ;;
    *) log "step: summary" ;;
  esac
  with_glossary | write_with "$PROMPT" "$DIR/summary.tmp"
fi
if [ -f "$DIR/summary.tmp" ]; then
  [ "$(head -1 "$DIR/summary.tmp")" = "---" ] || { log "summary has no front matter"; false; }
  mv "$DIR/summary.tmp" "$DIR/summary.md"
fi

STEP=name
if [ -f "$DIR/summary.md" ] && [[ $(basename "$DIR") =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}(-[0-9]+)?$ ]]; then
  slug="$(awk 'NR == 1 && $0 != "---" { exit } NR > 1 && $0 == "---" { exit } /^slug: / { print $2; exit }' "$DIR/summary.md")"
  if [[ $slug =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] && [ ${#slug} -le 60 ]; then
    new="$DIR-$slug"
    if [ -e "$new" ]; then new="$new-$(date +%H%M%S)"; fi
    mv "$DIR" "$new"
    if [ -f "$CALLS/.current" ] && [ "$(sed -n 1p "$CALLS/.current")" = "$DIR" ]; then
      { echo "$new"; sed -n 2p "$CALLS/.current"; } > "$CALLS/.current.tmp"
      mv "$CALLS/.current.tmp" "$CALLS/.current"
    fi
    DIR="$new"
  else
    log "warning: no usable slug in summary.md, keeping $(basename "$DIR")"
  fi
fi

# Every output exists by now: drop work files a skipped or interrupted step left behind.
rm -rf "$DIR/.tmp" "$DIR"/*.part "$DIR"/{raw,mix,me,others}16k.wav
STEP=done
log "done: $DIR"
if [ -f "$DIR/summary.md" ]; then notify "$(t "Саммарі готове" "Summary ready"): $(basename "$DIR")"
else notify "$(t "Транскрипт готовий" "Transcript ready"): $(basename "$DIR")"; fi
