<h1 align="center">Shepit</h1>

<p align="center"><b>Your calls, transcribed on your Mac. The audio never leaves it.</b><br>
No bot joins the call, no cloud recorder, no new subscription.</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS%2015+-Apple%20Silicon-2563EB" alt="macOS 15+ on Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/best-username/shepit?color=555" alt="MIT license"></a>
  <a href="https://github.com/best-username/shepit/tags"><img src="https://img.shields.io/github/v/tag/best-username/shepit?label=version&color=E4703E" alt="Latest version"></a>
</p>

<p align="center"><b><a href="#install">Install</a></b> · <a href="#use">Use</a> · <a href="#settings">Settings</a> · <a href="#what-is-in-a-call-folder">Privacy</a> · <a href="#known-limits">Limits</a><br>
English · <a href="README.uk.md">українська</a></p>

*Shepit* ("whisper" in Ukrainian) notices a call in Zoom, Meet, Teams, Slack or Telegram and records
both sides: your microphone and the call audio, headphones included. Whisper transcribes it on the
Mac. The summary is written by the Claude Code or Codex you already have (or any OpenAI-compatible
API, a local one included): decisions, who does what, open questions, each with the time to listen
to it again.

<p align="center">
  <img src="docs/assets/menu.png" width="300" alt="The Shepit menu in the menu bar">
  <img src="docs/assets/settings.png" width="480" alt="Shepit settings, General tab">
</p>

| Record | Clean | Transcribe | Summarize |
| --- | --- | --- | --- |
| Starts by itself when a call app takes the microphone, stops when the call goes quiet. Menu bar or `call` in the terminal. | Removes the echo of your speakers from the microphone ([LocalVQE](https://github.com/localai-org/LocalVQE)), so you and the others are told apart. | Whisper large-v3 on the Mac, with your glossary of names and terms. `[hh:mm:ss] Me / Others`. | Fixes misheard names in the transcript, then writes `summary.md`. Without a writer the transcript is the result and nothing leaves the Mac. |

Each call ends up in `~/Calls/<date-time>-<topic>/`: `audio.m4a`, `transcript.txt`, `summary.md`.
A summary looks like this (a made-up call):

```markdown
# Mobile release 4.2

## Summary
The release moves from Thursday to Monday: the payment screen still crashes on iOS 17. QA gets the
fix build on Friday; if the crash is gone, Monday's release stands.

## Decisions
- Release 4.2 moves to Monday [00:04:12]

## Action items
- I — build with the payment fix for QA (Friday) [00:06:40]
- Olena — regression of payments on iOS 17 [00:07:15]

## Open questions
- Do we tell support about the delay before Monday?

## Not recognized
- "pay wall a" — probably "Paywall A", the experiment branch
```

## Recording consent

Shepit records the other people on the call, and by default it starts by itself when a call app
takes the microphone. In many places recording a call needs everyone's consent (for example, some
US states, Germany, the EU under GDPR). Tell people you are recording, or have Shepit ask first:
menu → "When a call starts" → "Ask first" (or "Do nothing"). Following the law where you and the others are is on you.

## Install

A Mac with Apple Silicon, macOS 15+, [Homebrew](https://brew.sh). Two ways, the same app.

**With Homebrew** (builds the app on your Mac from source; no Apple Developer signature is needed):

```
brew install best-username/tap/shepit
shepit-setup
call --test
```

`brew install` builds Shepit and LocalVQE and installs `whisper.cpp`, `uv` and `jq`. Homebrew cannot
write into your home folder, so `shepit-setup` finishes the job: it downloads the models once (~900 MB,
checked by sha256) into `~/Library/Application Support/Shepit/models`, puts the app into
`~/Applications`, and, coming from a git install, takes its models over instead of downloading them
again (the permissions carry over too: the same app id and place). Shepit checks once a day for a new
version and tells you; update with `brew upgrade best-username/tap/shepit`:
Shepit switches to the new version when it next starts, or with About → Update, never during a
recording. `brew uninstall shepit` keeps your calls, the models and the settings; on its next start
Shepit offers to move itself to the Trash.

**From git**:

```
git clone -b stable https://github.com/best-username/shepit.git && cd shepit && ./install.sh
call --test
```

`install.sh` installs `whisper.cpp`, `uv`, `jq` and Python 3.12 with numpy, downloads the models
(~900 MB, checked by sha256), builds LocalVQE and the app into `~/Applications`, and puts `call` into
`~/.local/bin`. A second run skips what is done. `call --test`: allow the microphone and system audio,
repeat until `test: PASS`. For calls in a browser, open it and press Allow next to it in Settings → General
("not allowed" there: turn Shepit on in System Settings → Privacy & Security → Automation): until
then they are not recorded by themselves. If `call` is not found, add `~/.local/bin` to PATH (`install.sh` prints the
line for `~/.zshrc` at the end) or run `~/.local/bin/call --test`. The glossary is not in git: copy
`~/Calls/glossary.md` from another Mac, otherwise Whisper does not know your names and terms.
The app adds itself to the login items (off in the menu) and opens its settings on the first launch.
Until you pick, the summary is written by what is installed: [Claude Code](https://claude.com/claude-code),
else Codex (including the one inside the ChatGPT app), else nobody: the transcript only; see Settings.

Updates of a git install: Shepit checks once a day; when there is something new, the menu shows "Shepit update
available…" → "Update" (`git pull` + `./install.sh`). By hand: `git pull && ./install.sh`. Not during
a recording: `build.sh` refuses.

## Use

- `call` or `call weekly-sync` starts; Ctrl+C stops, then the processing and the summary show. A
  second Ctrl+C leaves `call`, and the processing goes on in the background.
- Menu bar: "Start recording" / "Stop recording". A notification comes when the summary is ready.
- Calls window (menu → Calls…, or `open -g callrec://calls`): every call on the left; on the
  right its transcript (search, a click on a time plays the call from there) and its summary
  (Make summary for a call without one, Write again).
- Auto-recording: when Zoom, Teams, Slack, Telegram, FaceTime and the like hold the microphone for
  5 s, recording starts by itself (with a notification). Chrome, Safari and Edge only when a tab has a
  call open (Meet, Teams, Zoom on the web); without one, ChatGPT voice or dictation is not recorded. Shepit sees
  only the address, so any Teams tab, or a Meet tab left open after the call, counts as a call. Which
  browsers: Settings → General → "Browsers you call from", which also shows whether macOS lets
  Shepit read their tabs; macOS asks once, when you press Allow or tick a browser it has not asked
  about (Privacy & Security → Automation). All are ticked until you untick one, and a ticked one
  counts once macOS allows it. Other browsers do not auto-start. When the call app has let
  go of the microphone and the call channel has been silent for 30 s, recording stops. A muted
  microphone in a live call does not stop it: while the others are heard, it records. Dictation in a
  browser without a call tab does not stop a recording either, unless
  the recording already follows a call in that browser; so a call Shepit does not see (another site, a
  browser not allowed), recorded by hand, ends by the 15 min of silence below. Menu → "When a
  call starts": "Record automatically" (the default), "Ask first" ("Record this call?"; nothing is
  recorded before Record, and the question goes away by itself after 2 min or when the call ends),
  or "Do nothing".
- Without a name, the folder is named from the content of the call.
- `call` run during a recording attaches to it.
- A forgotten recording stops by itself when the call channel has been quiet for 15 min (under 20
  loud seconds in 15 min) and is processed as usual: a notification + `warning: автостоп` in the
  log. It applies only after the call channel has sounded for ≥ 1 min, so a live lecture
  (microphone only) is not stopped. The quiet tail is cut: up to the last call sound + 30 s.
- The backstop limit is 3 h (it stops the same way); 15 min and 3 h are changed in Advanced.
- From a script, stop with `open -g "callrec://stop"`: a background `call` gets no Ctrl+C.

## Settings

Menu → "Settings…" (⌘,) or `open -g callrec://settings`. Tabs: General (microphone, auto-recording,
login item, folder, language), History (every call: open the summary or the transcript, process again
what failed), Models (Whisper large-v3 turbo by default, or the full large-v3: ~2.5 times slower,
downloaded when you turn it on; downloads checked by sha256), Summary, Advanced (auto-stop after silence, hour limit, glossary), About
Shepit (version and updates in one button: `git pull` + `install.sh`; with Homebrew, first `brew upgrade best-username/tap/shepit` in Terminal). The main ones:

- **Folder** for calls (`~/Calls` by default). Old calls stay where they were; `glossary.md` is
  copied into the new folder.
- **Call language** (by default detected automatically): Ukrainian, English, Polish, German,
  French, Spanish, Italian, Portuguese or "Detect automatically" (Whisper detects the language
  separately for you and for the others from the first 30 s; with speakers told apart, for every
  turn). Whisper knows ~100 languages; for others:
  `defaults write local.callrecorder language <code>`. The summary is written in this language.
- **Tell the speakers apart by voice** (off by default): the others become Speaker 1, 2, … instead
  of one "Others", counted from their voices (locally, with [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)).
  With "Detect automatically" every turn gets its own language, so people speaking different
  languages, or one person switching, are each recognized in theirs. When the count is off, redo
  the transcript with the number of people, you included:
  `echo 4 > <folder>/speakers; rm -f <folder>/transcript.txt <folder>/summary.md; CALLREC_DIARIZE=on <repo>/process-call.sh <folder>`
  (or, after the `rm`, «Process again» in History).
- **Who writes the summary**: nobody (transcript only), Claude Code, Codex (inside the ChatGPT app for
  Mac, or `brew install codex` and `codex login` with your ChatGPT account; the model comes from
  Codex's settings or is entered here), or any OpenAI-compatible API: OpenAI, Claude
  (`https://api.anthropic.com/v1`), OpenRouter, Ollama or LM Studio locally. The key is kept in
  the Keychain.
- **Write a summary after every call** (on by default). Off: after a call only the transcript is
  made (without the fix of names and terms either) and no tokens are spent; a summary is written when you ask for it in the Calls window.

`process-call.sh` run by hand does not see the settings: it uses `~/Calls`, language detection and
Claude Code unless you set `CALLS_DIR`, `CALLREC_LANG`, `CALLREC_SUMMARY` (`none` / `claude` / `codex`
+ `CALLREC_CODEX_MODEL` / `api` + `CALLREC_API_URL`, `CALLREC_API_MODEL`, `CALLREC_API_KEY`).
Speakers: `CALLREC_DIARIZE=on`, `CALLREC_SPEAKERS` (people on the call, you included),
`CALLREC_SPEAKER_THRESHOLD` (default 1.0; smaller = more speakers).

## What is in a call folder

| File | What |
|---|---|
| `audio.m4a` | the call, echo removed |
| `audio-raw.m4a` | stereo as recorded: you on the left, the others on the right |
| `transcript.txt` | `[hh:mm:ss] Me/Others: text` (`Me/Speaker 1/Speaker 2…` with speakers told apart), names and terms fixed by the summary writer with the glossary |
| `transcript-raw.txt` | the transcript as Whisper wrote it (only when the fix was applied) |
| `summary.md` | the summary; slug in the front matter |
| `log.txt` | what happened |

Shepit keeps no other copies on the Mac: `claude -p` and `codex exec` leave no sessions, so deleting
the folder deletes the call here. The transcript and glossary sent for the summary are kept by that
service (Anthropic, OpenAI or your API provider) under its own terms; with a local model (Ollama, LM
Studio) nothing leaves the Mac.

## Glossary

`~/Calls/glossary.md`: people and terms. The lower an entry, the more it matters to Whisper (its
prompt holds ~224 tokens). The whole file goes to the summary writer, which first fixes misheard names and terms in
the transcript (a fix that loses a line is thrown away), then writes the summary. The summary's "Not
recognized" section suggests what to add.

## When something goes wrong

- `test: FAIL`: System Settings → Privacy & Security → Microphone and Screen & System Audio
  Recording → "System Audio Recording Only": Shepit must be on. If macOS asks again after a
  rebuild or silently records silence: `tccutil reset All local.callrecorder` and `call --test`.
- Notification "Not recording the call audio / the microphone": 30 s into a recording the channel
  still gives flat zeros, which is how macOS records without permission. Check the permissions
  (above) and `call --test`; what was recorded is processed. With the permission on there is no
  notification about the call audio: nobody may have spoken yet. If the others do speak and the call
  level in the menu does not move, run `call --test` after the call; `log.txt` has the permission.
- Notification "Recording interrupted": after an audio device change (AirPods and the like) the
  recording did not recover in three tries. What was recorded before is processed; run `call` again.
- Processing failed: `<repo>/process-call.sh <folder>` resumes where it failed.
- The app crashed mid-recording: the same command reads the unclosed `*.caf` files.
- Redo a summary: delete `summary.md` and run the same command. The summary is written by Sonnet
  at effort high, ~1.5 min per 30 min of call. More detail, but ~11 min:
  `CALLREC_SUMMARY_EFFORT=max process-call.sh <folder>`; on Opus: `CALLREC_SUMMARY_MODEL=opus`.
- "Update" says files were changed by hand in the Shepit folder: run `git stash` there (or
  `git diff` first, to see what changed), then Update.

## UI language

English or Ukrainian, as in macOS: the first of them among your preferred languages, else English.
For Shepit only: System Settings → General → Language & Region → Applications → Shepit. It also sets
the transcript labels («Я / Інші» or "Me / Others"); the summary follows the call language.

## Development

How it works, how to build and test, where the logs and the traps are: [AGENTS.md](AGENTS.md) (for
coding agents: Claude Code reads it through `CLAUDE.md`, Codex directly). Changes go through pull requests into `main`: [CONTRIBUTING.md](CONTRIBUTING.md);
installs track `stable`, and a release moves it: `git push origin main:stable` plus a tag `vX.Y`; the tag
also publishes `homebrew/shepit.rb` to the tap (`.github/workflows/homebrew.yml`). The README is in English (`README.md`) and Ukrainian (`README.uk.md`):
change both.

## Checks

`tests/test_pipeline.sh`, `tests/test_call.sh`, `tests/test_install.sh`, `python3 tests/test_l10n.py`,
`uv run --no-project --python 3.12 --with numpy python merge.py --selftest`,
`uv run --no-project --python 3.12 --with numpy python clean.py --selftest`,
`~/Applications/Shepit.app/Contents/MacOS/Shepit --selftest`. The Homebrew formula, with real Homebrew
(install, upgrade, uninstall, reinstall; ~5 min, by hand): `tests/test_homebrew.sh`.

## Known limits

- LocalVQE removes the echo from the speakers; when people talk at once, bits of the others'
  phrases sometimes leak into "Me".
- Without "Tell the speakers apart by voice" the labels are only "Me / Others". With it the others
  are told apart, not named: "Speaker 1" is whoever spoke first, and Speaker 2 today is not
  necessarily Speaker 2 tomorrow. Short turns and similar voices are sometimes given to the wrong
  speaker; two people at one laptop are one voice, and people in the room with you are all "Me".
- Shepit records the microphone from its settings (the system one by default), not the one picked
  in Meet: if Meet uses another, pick it in Shepit too.
- The microphone records everything around, not only the call.
- Recognition uses one language for the whole call (per turn only with speakers told apart). A call in another language
  mostly stays in that language, but Whisper often writes English terms in the middle of
  Ukrainian speech in Cyrillic, and sometimes translates a short English phrase. The summary spells
  the terms right and lists what it could not make out under "Not recognized".

## Third-party

- [LocalVQE](https://github.com/localai-org/LocalVQE) (Apache-2.0): echo removal. `localvqe.sh` builds
  it from source at a pinned commit with `localvqe.patch`, which adds `localvqe_set_prealign`.
- [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT) with the
  [Whisper](https://github.com/openai/whisper) large-v3 models (MIT).
- [Silero VAD](https://github.com/snakers4/silero-vad) (MIT).
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) (Apache-2.0) with the
  [pyannote segmentation 3.0](https://huggingface.co/pyannote/segmentation-3.0) (MIT) and
  [WeSpeaker](https://github.com/wenet-e2e/wespeaker) ResNet34 (Apache-2.0) models: telling the speakers apart.
