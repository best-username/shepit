#!/bin/bash
# Checks process-call.sh end to end with fake whisper and claude: merge, stereo audio-raw.m4a +
# clean step + mono audio.m4a, transcript format, glossary prompt, summary + slug rename, .current
# update, idempotent re-run, resume after a failed summary, a bad slug, a silent call channel, flat
# merge and clean memory on a long call, v1 folder migration (also interrupted), resume after a
# crash inside clean, two-pass Я/Інші (Me/Others in English) transcript and its redo from audio-raw.m4a, no work files after an audio redo,
# no Claude CLI, an empty transcript, the quiet tail cut after an auto-stop, summary off, API summary
# and its failure, the language setting, Codex summary and its failure, English speaker labels, the LLM
# fix of the transcript and its fallback, speakers told apart by voice with a language per turn
# (off by default).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export CALLS_DIR="$T/Calls" GLOSSARY="$T/glossary.md" CALLREC_LANG=uk CALLREC_UI_LANG=uk CALLREC_NO_NOTIFY=1
# The scenarios below fake Whisper by file name: one track per channel, diarization off (the
# default). Scenario 23 turns it on and runs diarize.py for real.
export WHISPER_BIN="$T/fake-whisper" CLAUDE_BIN="$T/fake-claude"
export FAKE_PROMPT_OUT="$T/prompt.txt" FAKE_CLAUDE_IN="$T/claude-in.txt"
export CLAUDE_CODE_EFFORT_LEVEL=max   # what the app inherits when a Claude Code session started it
mkdir -p "$CALLS_DIR"

cat > "$WHISPER_BIN" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do
  case "$1" in
    --prompt) printf '%s' "$2" > "$FAKE_PROMPT_OUT" ;;
    -f) f="$(basename "$2")" ;;
    -ml) ml="$2" ;;
    -sow) sow=1 ;;
  esac
  shift
done
[ "${ml:-}" = 1 ] && [ -n "${sow:-}" ] || exit 0   # one word per line, or no transcript at all
[ -z "${FAKE_SILENT:-}" ] || exit 0                 # nobody spoke
if [ "$f" = me16k.wav ]; then
  printf '[00:00:%s --> 00:00:03.000]   %s\n' 01.000 Я 01.300 кажу. 02.000 Так. 09.200 Угу.
else
  printf '[00:00:%s --> 00:00:09.500]   %s\n' 00.000 Привіт, 00.400 обговорюємо 00.800 SLA. 02.100 Другий 02.500 рядок.
  echo "[00:00:03.000 --> 00:00:03.000]   "
  echo "[00:00:09.000 --> 00:00:09.500]   Пізніше."
  echo "[00:00:09.600 --> 00:00:09.900]   Ще."
fi
EOF
cat > "$CLAUDE_BIN" <<'EOF'
#!/bin/bash
# The fix step: the transcript after "# Transcript" comes back with one word changed, or a line short.
if [[ "$*" == *"speech-to-text transcript"* ]]; then
  echo "$@ auto-memory-off=${CLAUDE_CODE_DISABLE_AUTO_MEMORY:-}" > "$FAKE_CLAUDE_IN.fix-args"
  t="$(sed '1,/^# Transcript$/d' | sed '1{/^$/d;}')"
  case "${FAKE_FIX:-}" in
    drop) printf '%s\n' "$t" | sed 1d ;;
    fail) echo "Not logged in · Please run /login"; exit 1 ;;
    *) printf '%s\n' "$t" | sed 's/Привіт,/Вітаю,/' ;;
  esac
  exit 0
fi
echo "$@ auto-memory-off=${CLAUDE_CODE_DISABLE_AUTO_MEMORY:-} effort-env=${CLAUDE_CODE_EFFORT_LEVEL:-}" > "$FAKE_CLAUDE_IN.args"
cat > "$FAKE_CLAUDE_IN"
printf -- '---\nslug: %s\n---\n# Тест\n\n## Коротко\nТест.\n' "${FAKE_SLUG:-sla-test-call}"
EOF
chmod +x "$WHISPER_BIN" "$CLAUDE_BIN"

printf '# Глосарій\n\n## Терміни\n- ISO 9001 — стандарт якості\n- SLA (кажуть «есельей») — угода про рівень сервісу\n\n## Люди\n- Тарас Коваль (Тарік) — PO\n' > "$GLOSSARY"

say -o "$T/voice.aiff" "testing one two three"
uv run --quiet --no-project --python 3.12 python -c "
import wave
with wave.open('$T/silence.wav', 'wb') as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(48000); w.writeframes(bytes(2 * 48000 * 2))
"

# make_call <name> [system source]: segment 1 = voice on both channels (system from the
# second argument when given), segment 2 = mic only at another rate, as after an AirPods switch.
make_call() {
  local d="$CALLS_DIR/$1"
  mkdir -p "$d"
  afconvert -f caff -d LEI16@48000 "$T/voice.aiff" "$d/mic-1.caf"
  afconvert -f caff -d LEI16@48000 "${2:-$T/voice.aiff}" "$d/system-1.caf"
  afconvert -f caff -d LEI16@24000 "$T/voice.aiff" "$d/mic-2.caf"
  echo "$d"
}

# 1. Full run on a folder without a user-given name.
D="$(make_call 2026-10-15-1432)"
printf '%s\nreq-1\n' "$D" > "$CALLS_DIR/.current"
CALLREC_MODELS="$T/no-models" "$HERE/process-call.sh" "$D" > "$T/run1.log" 2>&1 || { cat "$T/run1.log"; fail "first run"; }
N="$D-sla-test-call"
[ -d "$N" ] || fail "folder not renamed to the slug"
[ "$(cat "$CALLS_DIR/.current")" = "$(printf '%s\nreq-1' "$N")" ] || fail ".current not updated: $(cat "$CALLS_DIR/.current")"
[ -f "$N/audio.m4a" ] || fail "no audio.m4a"
afinfo "$N/audio.m4a" | grep -q '1 ch' || fail "audio.m4a is not mono"
afinfo "$N/audio-raw.m4a" | grep -q '2 ch' || fail "audio-raw.m4a is not stereo"
grep -q 'clean: echo' "$T/run1.log" || fail "no clean line"
! ls "$N"/*.caf >/dev/null 2>&1 || fail "CAF files left behind"
for f in raw16k.wav mix16k.wav .tmp; do [ ! -e "$N/$f" ] || fail "$f left behind"; done
! ls "$N"/*.part >/dev/null 2>&1 || fail ".part files left behind"
[ "$(cat "$N/transcript.txt")" = "$(printf '%s\n' '[00:00:00] Інші: Вітаю, обговорюємо SLA.' '[00:00:01] Я: Я кажу. Так.' \
  '[00:00:02] Інші: Другий рядок.' '[00:00:09] Інші: Пізніше.' '[00:00:09] Я: Угу.' '[00:00:09] Інші: Ще.')" ] || fail "transcript: $(cat "$N/transcript.txt")"
for f in me16k.wav others16k.wav; do [ ! -e "$N/$f" ] || fail "$f left behind"; done
head -1 "$N/transcript-raw.txt" | grep -q 'Інші: Привіт, обговорюємо' || fail "Whisper's transcript not kept as transcript-raw.txt"
grep -q 'Вітаю, обговорюємо' "$FAKE_CLAUDE_IN" || fail "summary did not get the fixed transcript"
grep -q -- '--no-session-persistence .*auto-memory-off=1$' "$FAKE_CLAUDE_IN.fix-args" || fail "fix leaves the call in ~/.claude/projects"
grep -q 'author of the recording' "$FAKE_CLAUDE_IN.args" || fail "summary prompt does not explain the speaker labels"
[ "$(cat "$FAKE_PROMPT_OUT")" = "ISO 9001, SLA, Тарас Коваль" ] || fail "glossary prompt: $(cat "$FAKE_PROMPT_OUT")"
grep -q 'Тарас Коваль (Тарік)' "$FAKE_CLAUDE_IN" && grep -q '^# Transcript' "$FAKE_CLAUDE_IN" && grep -q 'Summary language: Ukrainian' "$FAKE_CLAUDE_IN.args" \
  || fail "claude did not get glossary + transcript"
grep -q -- '--no-session-persistence .*auto-memory-off=1 ' "$FAKE_CLAUDE_IN.args" \
  || fail "claude leaves the call in ~/.claude/projects: $(cat "$FAKE_CLAUDE_IN.args")"
grep -q -- '--effort high .*effort-env=high$' "$FAKE_CLAUDE_IN.args" \
  || fail "summary effort not pinned to high: $(cat "$FAKE_CLAUDE_IN.args")"
grep -q 'whisper: ggml-large-v3-turbo-q8_0, language uk$' "$T/run1.log" || fail "the model and the language are not in the log"
head -1 "$N/summary.md" | grep -qx -- '---' || fail "summary.md lost its front matter"
grep -q "done: $N" "$T/run1.log" || fail "no done line"

# 2. A re-run does nothing.
"$HERE/process-call.sh" "$N" > "$T/run2.log" 2>&1 || fail "re-run"
! grep -q 'step:' "$T/run2.log" || fail "re-run repeated a step: $(grep step: "$T/run2.log")"

# 3. The summary fails (Claude Code logged out): its reason and an error line, no half-written summary, transcript kept; a re-run resumes there.
D="$(make_call 2026-10-15-1500-sla)"
printf '#!/bin/bash\ncat >/dev/null; echo "Not logged in · Please run /login"; exit 1\n' > "$T/logged-out-claude"
chmod +x "$T/logged-out-claude"
if CLAUDE_BIN="$T/logged-out-claude" "$HERE/process-call.sh" "$D" > "$T/run3.log" 2>&1; then fail "failed summary not reported"; fi
grep -q 'error: summary' "$T/run3.log" || fail "no 'error: summary' line"
grep -q 'Claude Code failed: Not logged in' "$T/run3.log" || { cat "$T/run3.log"; fail "claude's reason not in the log"; }
[ -f "$D/transcript.txt" ] && [ ! -e "$D/summary.md" ] && [ ! -e "$D/summary.tmp" ] || fail "state after a failed summary"
"$HERE/process-call.sh" "$D" > "$T/run4.log" 2>&1 || fail "resume"
grep -q 'step: summary' "$T/run4.log" && ! grep -q 'step: transcript' "$T/run4.log" || fail "resume did not start at summary"
[ -d "$D" ] || fail "a user-named folder was renamed"

# 4. A slug Claude got wrong keeps the date name.
D="$(make_call 2026-10-15-1600)"
FAKE_SLUG='Bad Slug!' "$HERE/process-call.sh" "$D" > "$T/run5.log" 2>&1 || fail "bad-slug run"
[ -d "$D" ] && grep -q 'warning: no usable slug' "$T/run5.log" || fail "bad slug handling"

# 5. A silent call channel is reported, not fatal.
D="$(make_call 2026-10-15-1700-silent "$T/silence.wav")"
"$HERE/process-call.sh" "$D" > "$T/run6.log" 2>&1 || fail "silent-channel run"
grep -q 'warning: канал дзвінка порожній' "$T/run6.log" || fail "no warning for a silent call channel"
grep -q 'clean: echo no' "$T/run6.log" || fail "silent call channel: AEC should be off"

# 6. merge.py memory stays flat on a 1-hour segment.
mkdir "$T/long"
uv run --quiet --no-project --python 3.12 python -c "
import wave
for name in ('mic-1.wav', 'system-1.wav'):
    with wave.open('$T/long/' + name, 'wb') as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
        for _ in range(60): w.writeframes(b'\x10\x00' * 16000 * 60)
"
out="$(uv run --quiet --no-project --python 3.12 --with numpy python "$HERE/merge.py" "$T/long" "$T/long.wav")"
rss="$(echo "$out" | sed -nE 's/.*rss_mb=([0-9]+).*/\1/p')"
[ -n "$rss" ] && [ "$rss" -lt 150 ] || fail "merge.py memory is not flat: $out"

# 7. clean.py memory stays flat: an hour needs at most 50 MB more than two minutes.
uv run --quiet --no-project --python 3.12 --with numpy python -c "
import sys, wave
sys.path.insert(0, '$HERE')
import clean
block = clean.synth(60).tobytes()
for name, minutes in (('short', 2), ('long', 60)):
    with wave.open('$T/' + name + '.wav', 'wb') as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(16000)
        for _ in range(minutes): w.writeframes(block)
"
clean_rss() {
  mkdir -p "$T/$1"
  uv run --quiet --no-project --python 3.12 --with numpy python "$HERE/clean.py" "$T/$1.wav" "$T/$1" \
    | sed -nE 's/.*rss_mb=([0-9]+).*/\1/p'
}
short="$(clean_rss short)"; long="$(clean_rss long)"
[ -n "$short" ] && [ -n "$long" ] && [ "$long" -le $((short + 50)) ] \
  || fail "clean.py memory grows with the call: 2 min ${short} MB, 1 h ${long} MB"

# v1 folder: stereo audio.m4a with transcript and summary, as v1 left it.
make_v1() {
  local d="$CALLS_DIR/$1"
  mkdir -p "$d"
  cp "$N/audio-raw.m4a" "$d/audio.m4a"
  echo "old transcript" > "$d/transcript.txt"
  printf -- '---\nslug: old\n---\nold summary\n' > "$d/summary.md"
  echo "$d"
}

# 8. A v1 folder is migrated: old files kept as -v1, the stereo becomes audio-raw.m4a, audio.m4a is remade mono.
D="$(make_v1 2026-10-14-1000-old)"
cp "$D/audio.m4a" "$T/v1-audio.m4a"
"$HERE/process-call.sh" "$D" > "$T/run8.log" 2>&1 || { cat "$T/run8.log"; fail "v1 folder"; }
cmp -s "$D/audio-raw.m4a" "$T/v1-audio.m4a" || fail "audio-raw.m4a is not the v1 audio"
[ "$(cat "$D/transcript-v1.txt")" = "old transcript" ] && grep -q 'old summary' "$D/summary-v1.md" || fail "v1 files"
afinfo "$D/audio.m4a" | grep -q '1 ch' && [ -f "$D/transcript.txt" ] && [ -f "$D/summary.md" ] || fail "v1 folder not remade"
"$HERE/process-call.sh" "$D" > "$T/run8b.log" 2>&1 || fail "re-run on a migrated folder"
! grep -q 'step:' "$T/run8b.log" && grep -q 'old summary' "$D/summary-v1.md" || fail "migrated folder processed twice"
D8="$D"

# 9. Migration interrupted after the first move: a re-run finishes it and keeps the moved file.
D="$(make_v1 2026-10-14-1100-half)"
mv "$D/summary.md" "$D/summary-v1.md"
"$HERE/process-call.sh" "$D" > "$T/run9.log" 2>&1 || fail "interrupted migration"
[ "$(cat "$D/transcript-v1.txt")" = "old transcript" ] && grep -q 'old summary' "$D/summary-v1.md" \
  && afinfo "$D/audio-raw.m4a" | grep -q '2 ch' || fail "interrupted migration state"

# 10. A crash inside clean left only audio-raw.m4a and a stale .part: a re-run finishes from audio-raw.m4a.
D="$CALLS_DIR/2026-10-14-1200-crash"; mkdir -p "$D"
cp "$N/audio-raw.m4a" "$D/"; : > "$D/mix16k.wav.part"
"$HERE/process-call.sh" "$D" > "$T/run10.log" 2>&1 || fail "resume after a crash in clean"
afinfo "$D/audio.m4a" | grep -q '1 ch' && [ ! -e "$D/raw16k.wav" ] && ! ls "$D"/*.part >/dev/null 2>&1 \
  || fail "state after resuming clean"

# 11. Redo the transcript of a migrated folder: the stems come back from audio-raw.m4a, audio.m4a stays.
cp "$D8/audio.m4a" "$T/v2-audio.m4a"
rm "$D8/transcript.txt" "$D8/summary.md"
"$HERE/process-call.sh" "$D8" > "$T/run11.log" 2>&1 || fail "redo transcript"
grep -q 'clean: echo' "$T/run11.log" && cmp -s "$D8/audio.m4a" "$T/v2-audio.m4a" || fail "audio.m4a changed on a transcript redo"
grep -q '\] Я: ' "$D8/transcript.txt" && grep -q 'old summary' "$D8/summary-v1.md" || fail "redo result"
for f in me16k.wav others16k.wav mix16k.wav; do [ ! -e "$D8/$f" ] || fail "$f left behind on redo"; done

# 12. Redo only the audio (rm audio.m4a): the clean step's stems must not stay when the transcript step is skipped.
rm "$D8/audio.m4a"
"$HERE/process-call.sh" "$D8" > "$T/run12.log" 2>&1 || fail "redo audio"
afinfo "$D8/audio.m4a" | grep -q '1 ch' || fail "audio.m4a not remade"
for f in raw16k.wav mix16k.wav me16k.wav others16k.wav .tmp; do [ ! -e "$D8/$f" ] || fail "$f left behind on an audio redo"; done

# 13. No Claude Code CLI: the transcript is the result, no error, the folder keeps its time name.
D="$(make_call 2026-10-15-1800)"
CLAUDE_BIN="$T/no-such-claude" "$HERE/process-call.sh" "$D" > "$T/run13.log" 2>&1 || { cat "$T/run13.log"; fail "run without claude"; }
grep -q 'summary: skipped, no Claude Code CLI' "$T/run13.log" && grep -q "done: $D" "$T/run13.log" \
  && [ -s "$D/transcript.txt" ] && [ ! -e "$D/summary.md" ] || fail "no-claude result"

# 14. Nobody spoke (a few seconds started by accident): no summary call, no error.
D="$(make_call 2026-10-15-1900)"
rm -f "$FAKE_CLAUDE_IN"
FAKE_SILENT=1 "$HERE/process-call.sh" "$D" > "$T/run14.log" 2>&1 || { cat "$T/run14.log"; fail "empty transcript"; }
grep -q 'summary: skipped, nobody spoke' "$T/run14.log" && [ ! -e "$FAKE_CLAUDE_IN" ] && [ ! -e "$D/summary.md" ] \
  || fail "empty transcript went to claude"

# 15. After a quiet-call auto-stop the app leaves keep-seconds: the audio is cut there.
D="$(make_call 2026-10-15-2000)"
echo 1 > "$D/keep-seconds"
"$HERE/process-call.sh" "$D" > "$T/run15.log" 2>&1 || { cat "$T/run15.log"; fail "keep-seconds run"; }
N15="$(ls -d "$D"* | head -1)"
awk -v d="$(afinfo "$N15/audio-raw.m4a" | awk -F': ' '/estimated duration/ { print $2 }')" 'BEGIN { exit !(d > 0.9 && d < 1.2) }' \
  || fail "audio not cut to 1 s: $(afinfo "$N15/audio-raw.m4a" | grep duration)"
[ ! -e "$N15/keep-seconds" ] && grep -q 'kept the first 1 s' "$T/run15.log" || fail "keep-seconds state"

# 16. Summary off in the settings: Claude is not called, the transcript is the result.
D="$(make_call 2026-10-15-2100)"
rm -f "$FAKE_CLAUDE_IN"
CALLREC_SUMMARY=none "$HERE/process-call.sh" "$D" > "$T/run16.log" 2>&1 || { cat "$T/run16.log"; fail "summary off"; }
grep -q 'summary: off in the settings' "$T/run16.log" && [ ! -e "$FAKE_CLAUDE_IN" ] && [ ! -e "$D/summary.md" ] \
  || fail "summary off still summarised"

# 17. Summary through an OpenAI-compatible API (fake curl), language from the settings: the key
# reaches curl only on stdin, the request carries the prompt, the transcript and the model.
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'EOF2'
#!/bin/bash
echo "$@" > "$FAKE_CURL.args"
cat > "$FAKE_CURL.config"   # -K -: the config arrives on stdin
while [ $# -gt 0 ]; do case "$1" in --data-binary) cp "${2#@}" "$FAKE_CURL.body" ;; esac; shift; done
jq -n '{choices: [{message: {content: "---\nslug: api-call\n---\n# API\n"}}]}'
EOF2
chmod +x "$T/bin/curl"
cat > "$T/lang-whisper" <<'EOF2'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = -l ] && echo "$2" >> "$FAKE_LANG"; shift; done
printf '[00:00:01.000 --> 00:00:02.000]   Hello\n'
EOF2
chmod +x "$T/lang-whisper"
D="$(make_call 2026-10-15-2200)"
FAKE_CURL="$T/curl" FAKE_LANG="$T/lang" PATH="$T/bin:$PATH" WHISPER_BIN="$T/lang-whisper" CALLREC_LANG=auto \
  CALLREC_SUMMARY=api CALLREC_API_URL=http://api.test/v1 CALLREC_API_MODEL=test-model CALLREC_API_KEY=sk-secret \
  "$HERE/process-call.sh" "$D" > "$T/run17.log" 2>&1 || { cat "$T/run17.log"; fail "api summary"; }
[ -d "$D-api-call" ] && grep -q '^# API' "$D-api-call/summary.md" || fail "api summary not written"
grep -q 'Authorization: Bearer sk-secret' "$T/curl.config" && ! grep -q sk-secret "$T/curl.args" || fail "api key handling"
grep -q 'http://api.test/v1/chat/completions' "$T/curl.args" || fail "api url: $(cat "$T/curl.args")"
jq -e '.model == "test-model" and (.messages[0].content | contains("Summary language: the main language of the call")) and (.messages[1].content | contains("Hello"))' \
  "$T/curl.body" > /dev/null || fail "api request body"
[ "$(sort -u "$T/lang")" = auto ] || fail "language not passed: $(cat "$T/lang")"

# 18. The API fails: the error body is in the log, the step fails and a re-run resumes.
cat > "$T/bin/curl" <<'EOF2'
#!/bin/bash
cat > /dev/null; echo '{"error": "invalid api key"}'; exit 22
EOF2
D="$(make_call 2026-10-15-2300)"
if PATH="$T/bin:$PATH" CALLREC_SUMMARY=api CALLREC_API_MODEL=m "$HERE/process-call.sh" "$D" > "$T/run18.log" 2>&1; then
  fail "api failure not reported"
fi
grep -q 'summary API: .*invalid api key' "$T/run18.log" && grep -q 'error: summary' "$T/run18.log" \
  && [ -s "$D/transcript.txt" ] && [ ! -e "$D/summary.tmp" ] || { cat "$T/run18.log"; fail "api failure state"; }

# 19. Summary by Codex: prompt as the argument, glossary + transcript on stdin, the answer from -o,
# read-only and ephemeral; its stderr (which echoes the transcript) stays out of the log.
cat > "$T/fake-codex" <<'EOF2'
#!/bin/bash
echo "$@" > "$FAKE_CODEX.args"
cat > "$FAKE_CODEX.in"
echo "user instructions: $(head -c 20 "$FAKE_CODEX.in")" >&2
[ -z "${FAKE_CODEX_FAIL:-}" ] || { echo "Not logged in. Run codex login" >&2; exit 1; }
while [ $# -gt 0 ]; do [ "$1" = -o ] && printf -- '---\nslug: codex-call\n---\n# Codex\n' > "$2"; shift; done
echo "final message on stdout"
EOF2
chmod +x "$T/fake-codex"
D="$(make_call 2026-10-16-0100)"
FAKE_CODEX="$T/codex" CODEX_BIN="$T/fake-codex" CALLREC_SUMMARY=codex CALLREC_CODEX_MODEL=gpt-test \
  "$HERE/process-call.sh" "$D" > "$T/run19.log" 2>&1 || { cat "$T/run19.log"; fail "codex summary"; }
[ -d "$D-codex-call" ] && grep -q '^# Codex' "$D-codex-call/summary.md" || fail "codex summary not written"
for a in exec --ephemeral --skip-git-repo-check '--sandbox read-only' '-m gpt-test' 'model_reasoning_effort=high' slug; do
  grep -q -- "$a" "$T/codex.args" || fail "codex args lack $a: $(cat "$T/codex.args")"
done
grep -q 'ISO 9001' "$T/codex.in" && grep -q 'Привіт' "$T/codex.in" || fail "codex did not get glossary + transcript"
! grep -q 'user instructions\|final message' "$T/run19.log" "$D-codex-call/log.txt" 2>/dev/null || fail "codex output in the log"

# 20. Codex fails (logged out): its reason in the log, the step fails and can be re-run.
D="$(make_call 2026-10-16-0200)"
if FAKE_CODEX="$T/codex" FAKE_CODEX_FAIL=1 CODEX_BIN="$T/fake-codex" CALLREC_SUMMARY=codex \
  "$HERE/process-call.sh" "$D" > "$T/run20.log" 2>&1; then fail "codex failure not reported"; fi
grep -q 'Codex failed: .*Not logged in' "$T/run20.log" && grep -q 'error: summary' "$T/run20.log" \
  && [ -s "$D/transcript.txt" ] && [ ! -e "$D/summary.tmp" ] || { cat "$T/run20.log"; fail "codex failure state"; }
! grep -q -- '-m ' "$T/codex.args" || fail "codex got a model without one in the settings"

# 21. An English UI: the speaker labels are Me and Others.
D="$(make_call 2026-10-16-0300)"
CALLREC_UI_LANG=en CALLREC_SUMMARY=none "$HERE/process-call.sh" "$D" > "$T/run21.log" 2>&1 || { cat "$T/run21.log"; fail "english labels run"; }
grep -q '^\[00:00:00\] Others: ' "$D/transcript.txt" && grep -q '\] Me: ' "$D/transcript.txt" || fail "english labels: $(cat "$D/transcript.txt")"

# 22. A fix that loses a line is thrown away, and a failed fix is not fatal: the transcript stays as
# Whisper wrote it, without transcript-raw.txt, and the summary is still written.
for mode in drop fail; do
  D="$(make_call 2026-10-16-0400-fix-$mode)"
  FAKE_FIX=$mode "$HERE/process-call.sh" "$D" > "$T/run22-$mode.log" 2>&1 || { cat "$T/run22-$mode.log"; fail "fix $mode run"; }
  grep -q 'warning: fix: .*transcript stays as Whisper wrote it' "$T/run22-$mode.log" || { cat "$T/run22-$mode.log"; fail "fix $mode: no warning"; }
  grep -q 'Інші: Привіт, обговорюємо' "$D/transcript.txt" && [ ! -e "$D/transcript-raw.txt" ] && [ ! -e "$D/transcript.fixed" ] \
    && [ -f "$D/summary.md" ] || fail "fix $mode: state"
done

# 23. Two voices on the call channel: diarize.py tells them apart (the number of people from the
# folder's speakers file: 3 = me + 2), glues the speech of each language detected per turn into one
# track, and the words come back at their call times with labels Співрозмовник 1 / 2. Real models;
# Whisper fake: -dl answers "en"; a transcription says "w<speaker>" 0.2 s into every turn of its
# track (read from the track's .turns), so the mapping back to call time and speaker is checked.
cat > "$T/diar-whisper" <<'EOF2'
#!/bin/bash
dl=""; files=(); lang=""
while [ $# -gt 0 ]; do case "$1" in -dl) dl=1 ;; -f) files+=("$2") ;; -l) lang="$2" ;; esac; shift; done
if [ -n "$dl" ]; then
  for f in "${files[@]}"; do echo "main: processing '$f' (1 samples)" >&2; echo "whisper_full_with_state: auto-detected language: en (p = 0.99)" >&2; done
  exit 0
fi
echo "$lang $(basename "${files[0]}")" >> "$FAKE_TRACKS"
turns="${files[0]%.wav}.turns"
[ -f "$turns" ] || exit 0
cut -f5 "$turns" >> "$FAKE_TRACKS.numbers"
awk -F '\t' '{ t = $4 + 0.2; printf "[%02d:%02d:%06.3f --> 00:00:00.000]   w%s\n", int(t / 3600), int(t / 60) % 60, t - int(t / 60) * 60, $3 }' "$turns"
EOF2
chmod +x "$T/diar-whisper"
say -v Fred -o "$T/fred.aiff" "Good morning, the build is green and the release can go out today."
say -v Samantha -o "$T/samantha.aiff" "Thank you. Then I will tell the customers and update the release notes."
for v in fred samantha; do afconvert -f WAVE -d LEI16@16000 -c 1 "$T/$v.aiff" "$T/$v.wav"; done
uv run --quiet --no-project --python 3.12 python -c "
import wave
parts = [wave.open('$T/' + v + '.wav').readframes(10**9) for v in ('fred', 'samantha', 'fred', 'samantha')]
gap = bytes(2 * 16000)
call = gap + gap.join(parts) + gap
for name, data in (('two', call), ('quiet', bytes(len(call)))):
    with wave.open('$T/' + name + '.wav', 'wb') as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(data)
"
D="$CALLS_DIR/2026-10-16-0500"
mkdir -p "$D"
afconvert -f caff -d LEI16@48000 "$T/quiet.wav" "$D/mic-1.caf"
afconvert -f caff -d LEI16@48000 "$T/two.wav" "$D/system-1.caf"
echo 3 > "$D/speakers"
FAKE_TRACKS="$T/tracks" WHISPER_BIN="$T/diar-whisper" CALLREC_DIARIZE=on CALLREC_LANG=auto CALLREC_SUMMARY=none \
  "$HERE/process-call.sh" "$D" > "$T/run23.log" 2>&1 || { cat "$T/run23.log"; fail "diarization run"; }
grep -q 'transcript: 2 speaker(s) among the others; languages: en' "$T/run23.log" || { cat "$T/run23.log"; fail "diarization: speakers"; }
[ "$(sort "$T/tracks")" = "en others-en.wav" ] || fail "diarization: tracks $(cat "$T/tracks")"
[ "$(tr '\n' ' ' < "$T/tracks.numbers")" = "0 1 2 3 " ] || fail "diarization: turn numbers $(cat "$T/tracks.numbers")"
# the voices alternate: w1, w2, w1, w2, each at its own turn's call time (the first after 1 s of silence)
[ "$(sed -E 's/^\[[0-9:]+\] //' "$D/transcript.txt" | tr '\n' ' ')" = "Співрозмовник 1: w1 Співрозмовник 2: w2 Співрозмовник 1: w1 Співрозмовник 2: w2 " ] \
  || fail "diarization: transcript $(cat "$D/transcript.txt")"
grep -q '^\[00:00:01\] Співрозмовник 1: w1' "$D/transcript.txt" || fail "diarization: call times $(cat "$D/transcript.txt")"
[ ! -e "$D/.tmp" ] || fail "diarization: .tmp left behind"
! ls "$D"/*.wav >/dev/null 2>&1 || fail "diarization: wav files left behind"

# 23a. Whisper stamps the first words of a turn a little early, inside the turn before: they go with
# their sentence, not on the end of the other speaker's line. A reply inside a sentence of the other
# channel does not cut that sentence.
(
  TAB="$(printf '\t')"; t() { printf '%s\n' "$2"; }
  eval "$(sed -n -e '/^place() {/,/^}/p' -e '/^lines() {/,/^}/p' "$HERE/process-call.sh")"
  printf '%s\t%s\t%s\t%s\n' 10.0 13.0 1 0.0 20.0 23.0 2 3.3 > "$T/snap.turns"
  { printf '00:00:0%s\t00:00:0%s\t%s\n' 0.100 0.500 Is 0.500 1.000 it 1.000 1.500 ready? 2.500 2.700 Not 2.700 2.900 yet, \
      3.400 3.800 almost 3.800 4.200 done. | place "$T/snap.wav" others 2
    printf '00:00:%s\t00:00:%s\t%s\n' 20.300 20.400 Fine. | place "$T/none.wav" me 2; } \
    | LC_ALL=C sort -s -t "$TAB" -k1,1 | lines > "$T/snap.txt"
)
[ "$(cat "$T/snap.txt")" = "$(printf '%s\n' '[00:00:10] Speaker 1: Is it ready?' '[00:00:20] Speaker 2: Not yet, almost done.' '[00:00:20] Me: Fine.')" ] \
  || fail "phrases: $(cat "$T/snap.txt")"

# 23b. Replies shorter than the snap keep their speakers: one before a sentence start, two in a row after one,
# one with a snap at both of its ends.
(
  TAB="$(printf '\t')"; t() { printf '%s\n' "$2"; }
  eval "$(sed -n -e '/^place() {/,/^}/p' -e '/^lines() {/,/^}/p' "$HERE/process-call.sh")"
  printf '%s\t%s\t%s\t%s\n' 10.0 12.0 1 0.0 12.0 12.6 2 2.0 13.0 15.0 1 2.6 > "$T/short.turns"
  printf '00:00:0%s\t00:00:0%s\t%s\n' 0.100 0.500 Is 0.500 1.000 it 1.000 1.900 ready 2.050 2.500 yes. 2.700 3.000 Good. \
    | place "$T/short.wav" others 2 | lines > "$T/short.txt"
  printf '%s\t%s\t%s\t%s\n' 10 10.3 1 0 11 11.3 2 0.6 12 12.3 1 1.2 13 14 3 1.8 > "$T/row.turns"
  printf '00:00:0%s\t00:00:0%s\t%s\n' 0.050 0.250 Ready. 0.650 0.850 Yes 1.250 1.450 okay 1.850 2.050 "let's" 2.200 2.400 begin. \
    | place "$T/row.wav" others 3 | lines > "$T/row.txt"
  printf '%s\t%s\t%s\t%s\n' 10 11.2 1 0 11.5 12.7 2 1.2 13 14 1 2.4 > "$T/both.turns"
  printf '00:00:0%s\t00:00:0%s\t%s\n' 0.000 0.200 So 0.300 0.500 this 0.600 0.800 is 1.250 1.400 right. 1.600 1.800 Yes \
      2.000 2.200 sure 2.500 2.700 then 2.800 3.000 we 3.100 3.300 go. \
    | place "$T/both.wav" others 2 | lines > "$T/both.txt"
)
[ "$(cat "$T/short.txt")" = "$(printf '%s\n' '[00:00:10] Speaker 1: Is it ready' '[00:00:12] Speaker 2: yes.' '[00:00:13] Speaker 1: Good.')" ] \
  || fail "short reply: $(cat "$T/short.txt")"
[ "$(cat "$T/row.txt")" = "$(printf '%s\n' '[00:00:10] Speaker 1: Ready.' '[00:00:11] Speaker 2: Yes' '[00:00:12] Speaker 1: okay' "[00:00:13] Speaker 3: let's begin.")" ] \
  || fail "short replies in a row: $(cat "$T/row.txt")"
[ "$(cut -d' ' -f2- "$T/both.txt")" = "$(printf '%s\n' 'Speaker 1: So this is right.' 'Speaker 2: Yes sure' 'Speaker 1: then we go.')" ] \
  || fail "a reply snapped at both ends: $(cat "$T/both.txt")"

# 23c. A phrase with no sentence end is cut (at a comma past 20 words, else at 40), so a reply inside it
# is not shown minutes later. A turn that starts with a capital letter keeps its first word after a
# sentence that was cut off. Snaps one after another keep the order of the words. A turn on another
# language's track (the fifth column skips a number) ends a phrase, and the same speaker's words do not
# jump over it; words that overlap keep their order.
# A word stretched over the silence after it stays with its speaker.
(
  TAB="$(printf '\t')"; t() { printf '%s\n' "$2"; }
  eval "$(sed -n -e '/^place() {/,/^}/p' -e '/^lines() {/,/^}/p' "$HERE/process-call.sh")"
  words() { awk -v comma="$1" 'BEGIN { for (i = 0; i < 100; i++) printf "00:%02d:%06.3f\t00:%02d:%06.3f\tw%d%s\n", i / 120, (i / 2) % 60, i / 120, (i / 2) % 60 + 0.4, i, (i == comma ? "," : "") }'; }
  for comma in 24 none; do
    { words $comma | place "$T/none.wav" others 1
      printf '00:00:%s\t00:00:%s\t%s\n' 02.100 02.300 Yes. | place "$T/none.wav" me 1; } \
      | LC_ALL=C sort -s -t "$TAB" -k1,1 | lines | awk '{ printf "%s%d ", $2, NF - 2 }'; echo
  done > "$T/long.txt"
  printf '%s\t%s\t%s\t%s\n' 10 11 1 0 12 14 2 1.3 > "$T/cut.turns"
  for no in No. Ні. Świetnie. Évidemment.; do
    printf '00:00:0%s\t00:00:0%s\t%s\n' 0.100 0.300 and 0.400 0.600 then 0.700 0.900 we 1.350 1.600 $no 1.800 2.000 That \
        2.100 2.300 is 2.400 2.700 wrong. | place "$T/cut.wav" others 2 | lines
  done > "$T/cut.txt"
  printf '%s\t%s\t%s\t%s\n' 10 10.3 1 0 20 20.3 2 0.6 30 30.3 2 1.2 40 40.3 2 1.8 50 50.3 2 2.4 60 60.3 3 3 > "$T/order.turns"
  printf '00:00:0%s\t00:00:0%s\t%s\n' 0.050 0.150 Start 0.650 0.750 Well 1.480 1.580 we 1.850 1.950 agree. 2.450 2.550 Okay. 2.900 3.100 Done. \
    | place "$T/order.wav" others 3 | LC_ALL=C sort -s -t "$TAB" -k1,1 | lines | cut -d' ' -f4- | tr '\n' ' ' > "$T/order.txt"
  printf '%s\t%s\t%s\t%s\t%s\n' 10 10.4 1 0 0 11.2 11.6 1 0.7 2 > "$T/uk.turns"
  printf '%s\t%s\t%s\t%s\t%s\n' 10.6 11 2 0 1 > "$T/en.turns"
  for uk in '0.050 0.250 Почнемо' '0.050 0.150 Готово. 0.350 0.390 Почнемо' '0.300 1.200 Ви 0.350 0.450 готові' '0.020 0.090 Ми 0.100 0.190 маємо 0.200 0.290 почати 0.300 0.390 зараз'; do
    { printf '00:00:0%s\t00:00:0%s\t%s\n' $uk 0.750 0.950 далі. | place "$T/uk.wav" others 2
      printf '00:00:0%s\t00:00:0%s\t%s\n' 0.050 0.250 Yes. | place "$T/en.wav" others 2; } \
      | LC_ALL=C sort -s -t "$TAB" -k1,1 | lines | tr '\n' ' '; echo
  done > "$T/languages.txt"
  printf '%s\t%s\t%s\t%s\n' 10 12 1 0 13 15 2 2.3 > "$T/stretched.turns"
  printf '00:00:0%s\t00:00:0%s\t%s\n' 0.100 0.400 are 0.500 0.900 you 1.500 3.700 ready 2.500 2.700 yes 2.800 3.000 sure. \
    | place "$T/stretched.wav" others 2 | lines | cut -d' ' -f2- > "$T/stretched.txt"
)
[ "$(cat "$T/long.txt")" = "$(printf '%s\n' 'Others:25 Me:1 Others:40 Others:35 ' 'Others:40 Me:1 Others:40 Others:20 ')" ] \
  || fail "a phrase without a sentence end: $(cat "$T/long.txt")"
[ "$(cut -d' ' -f2- "$T/cut.txt")" = "$(printf '%s\n' 'Speaker 1: and then we' 'Speaker 2: No. That is wrong.' 'Speaker 1: and then we' 'Speaker 2: Ні. That is wrong.' \
    'Speaker 1: and then we' 'Speaker 2: Świetnie. That is wrong.' 'Speaker 1: and then we' 'Speaker 2: Évidemment. That is wrong.')" ] \
  || fail "a reply to a cut-off sentence: $(cat "$T/cut.txt")"
[ "$(cat "$T/order.txt")" = "Start Well we agree. Okay. Done. " ] || fail "word order after two snaps: $(cat "$T/order.txt")"
[ "$(cat "$T/languages.txt")" = "$(printf '[00:00:10] Speaker 1: %s [00:00:10] Speaker 2: Yes. [00:00:11] Speaker 1: далі. \n' \
    'Почнемо' 'Готово. Почнемо' 'Ви готові' 'Ми маємо почати зараз')" ] \
  || fail "a turn in another language: $(cat "$T/languages.txt")"
[ "$(cat "$T/stretched.txt")" = "$(printf '%s\n' 'Speaker 1: are you ready' 'Speaker 2: yes sure.')" ] || fail "a stretched word: $(cat "$T/stretched.txt")"

# 23d. By hand with only large-v3 on the Mac (turbo deleted, install.sh does not bring it back): large-v3.
mkdir -p "$T/large-only" && touch "$T/large-only/ggml-large-v3-q5_0.bin"
m="$(unset CALLREC_MODEL; CALLREC_MODELS="$T/large-only"; eval "$(sed -n '/^MODEL=/,/^VAD_MODEL=/p' "$HERE/process-call.sh")"; echo "$MODEL")"
[ "$m" = "$T/large-only/ggml-large-v3-q5_0.bin" ] || fail "only large-v3 on the Mac: $m"

# 24. Installed with Homebrew: process-call.sh runs from a copy of its keg, so a `brew upgrade` that
# deletes the old keg mid-run (here: Whisper deletes it) does not break the steps after it (the
# summary reads summary-prompt.md); the downloaded models come from CALLREC_MODELS; the copy goes.
KEG="$T/Cellar/shepit/0.5"
mkdir -p "$KEG/libexec/models" "$T/opt" "$T/brew-tmp"
cp "$HERE"/{process-call.sh,merge.py,clean.py,diarize.py,fix-prompt.md,summary-prompt.md} "$KEG/libexec/"
cp "$HERE"/models/{liblocalvqe.dylib,localvqe-v1.4-aec-200K-f32.gguf} "$KEG/libexec/models/"
ln -s ../Cellar/shepit/0.5 "$T/opt/shepit"
printf '#!/bin/bash\necho "$*" >> "%s/whisper-args"\nrm -rf "%s"\nexec "%s" "$@"\n' "$T" "$KEG" "$WHISPER_BIN" > "$T/upgrading-whisper"
chmod +x "$T/upgrading-whisper"
make_call 2026-10-17-0600
D="$CALLS_DIR/2026-10-17-0600"
TMPDIR="$T/brew-tmp" WHISPER_BIN="$T/upgrading-whisper" CALLREC_MODELS="$T/user-models" \
  "$T/opt/shepit/libexec/process-call.sh" "$D" > "$T/run24.log" 2>&1 || { cat "$T/run24.log"; fail "homebrew run"; }
[ ! -e "$KEG" ] || fail "homebrew: the fake upgrade did not delete the keg"
ls -d "$CALLS_DIR"/2026-10-17-0600-sla-test-call >/dev/null 2>&1 || { cat "$T/run24.log"; fail "homebrew: no summary after the keg went"; }
grep -q -- "$T/user-models/ggml-large-v3-turbo-q8_0.bin" "$T/whisper-args" || fail "homebrew: Whisper model not from CALLREC_MODELS"
grep -q -- "$T/user-models/ggml-silero-v5.1.2.bin" "$T/whisper-args" || fail "homebrew: VAD model not from CALLREC_MODELS"
[ -z "$(ls -A "$T/brew-tmp")" ] || fail "homebrew: pipeline copy left in TMPDIR: $(ls "$T/brew-tmp")"

echo "test_pipeline: OK"
