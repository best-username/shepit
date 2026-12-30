# Shepit: notes for coding agents

Shepit is a personal macOS menu-bar call recorder. It records the mic and the system audio (the
call), transcribes them locally with Whisper, and has a summary written by Claude Code, Codex or
any OpenAI-compatible API. Users read README.md (English) or README.uk.md (Ukrainian), keep both in step; this file is for
agents (Claude Code reads it through CLAUDE.md, Codex reads it directly). Talk to the user in their language.

## Install and run

Needs: Apple Silicon, macOS 15+, Homebrew, Xcode Command Line Tools (no Xcode needed).

| What | Command |
|---|---|
| First install, or anything changed | `./install.sh` (idempotent: brew `whisper.cpp uv jq`, Python 3.12 + numpy via uv, models with sha256 (turbo; the app downloads large-v3 when it is turned on), LocalVQE, app, `~/.local/bin/call`) |
| Install with Homebrew instead | `brew install best-username/tap/shepit && shepit-setup` (below: "Homebrew") |
| Rebuild and relaunch the app only | `./build.sh` (refuses during a recording; `FORCE=1` overrides) |
| Check permissions and both channels | `call --test` → must end in `test: PASS` |
| Record by hand | `call [name]`, Ctrl+C stops; the processing log follows |
| Stop / open settings or calls from a script | `open -g "callrec://stop"`, `open -g "callrec://settings"`, `open -g "callrec://calls"` |
| Re-run processing of a call | `./process-call.sh <call folder>` (resumes at the failed step) |

Never run `build.sh`/`install.sh` or `pkill Shepit` while a recording is in progress: it kills the
recording. A recording is in progress when `<calls>/<folder>/status` changed in the last 10 s.

## Tests (run all before committing)

```
tests/test_pipeline.sh     # ~3 min; process-call.sh end to end with fake whisper/claude/curl
tests/test_call.sh         # the `call` script against a fake app
tests/test_install.sh      # how install.sh ends (no CLI is not an error, a failed step is) and shepit-setup
tests/test_homebrew.sh     # by hand, ~5 min: the formula with real Homebrew (install, upgrade, uninstall, reinstall)
python3 tests/test_l10n.py   # every UI string has a Ukrainian translation, none is stale
uv run --no-project --python 3.12 --with numpy python merge.py --selftest
uv run --no-project --python 3.12 --with numpy python clean.py --selftest
uv run --no-project --python 3.12 --with numpy --with sherpa-onnx==2.0.3 python diarize.py --selftest
~/Applications/Shepit.app/Contents/MacOS/Shepit --selftest    # after build.sh; prints "selftest: OK"
```

To check the Swift code without touching the installed app, compile into a temp dir:
`swiftc -O -target arm64-apple-macosx15.0 -o /tmp/shepit-check app/*.swift && /tmp/shepit-check --selftest`.
A new behaviour gets a scenario in `tests/test_pipeline.sh` (shell) or a check in `app/Selftest.swift`.

## Layout

| Path | Role |
|---|---|
| `app/main.swift` | `AppDelegate`: menu, `callrec://` URLs (start, test, stop, settings, calls), auto-start/auto-stop tick (record mode auto / ask: "Record this call?" in `askToRecord` / off), update check timer |
| `app/Recorder.swift` | one recording = segments `system-N.caf` + `mic-N.caf`; a new segment on any audio device change |
| `app/MicCapture.swift` | mic via AVAudioEngine, device chosen in settings (`micDevice` UID) or system default |
| `app/SystemAudioCapture.swift` | system audio via a Core Audio process tap + private aggregate device |
| `app/Support.swift` | `Paths`, `CallWatch` (which app holds the mic, auto-stop countdown), `QuietCall`, `systemAudioPermission` (private `TCCAccessPreflight`: there is no public API), browser tab check (an Apple Event to the instance on the mic, by pid: a script by app name reaches only one; never prompts, the settings ask for the permission), its decisions as pure functions for the selftest, input device list |
| `app/Settings.swift` | `Settings` (UserDefaults → pipeline env), `Keychain`, `WhisperModel`/`ModelStore`, History, `Updater`, the SwiftUI settings window, `BrowserAccess` (browsers to read tabs in, their Automation permission) |
| `app/CallsWindow.swift` | the Calls window (menu → Calls…): `CallsModel` (list, transcript lines, summary on request through `runPipeline`, `processing`: the folders a pipeline runs on, none started twice; follows the slug rename by the folder's file number; "Write again" keeps the old summary as `summary-prev.md` until a new one comes), `CallPlayer` (play from a transcript time), `TranscriptLine` / `SummaryBlock` parsers, `callCaption` |
| `app/Selftest.swift` | `Shepit --selftest` |
| `app/Info.plist` | bundle name Shepit, usage strings (mic, system audio, Apple Events), localizations en + uk |
| `app/uk.lproj/`, `app/en.lproj/` | UI translations; `build.sh` copies them into the bundle |
| `build.sh` | `swiftc` → ad-hoc codesign → `~/Applications/Shepit.app`, writes repo path + commit into Info.plist; `--bundle DIR` only builds (the formula), `--install APP` only installs (`shepit-setup`) |
| `install.sh` | one-step setup on a new Mac; also what the in-app updater runs after `git pull --ff-only`; with `SHEPIT_HOMEBREW` set it is Homebrew's `shepit-setup`; its numbered steps (`== 3/8 …`) are the updater's progress bar in both modes |
| `homebrew/shepit.rb` | the Homebrew formula; a release tag copies it into `best-username/homebrew-tap` (`.github/workflows/homebrew.yml`) |
| `call` | CLI front: sends `callrec://` URLs, waits for `<calls>/.current`, tails the call's `log.txt` |
| `process-call.sh` | the pipeline (below) |
| `merge.py`, `clean.py` | segment merge to stereo; echo cancel (LocalVQE) and levelling |
| `diarize.py` | sherpa-onnx diarization of a channel + Whisper `-dl` language per turn (settled per speaker: short or unsure guesses take the speaker's main language) → one speech-only track per language with a `.turns` file (call start, end, speaker, offset in the track, number in the channel) |
| `localvqe.sh`, `localvqe.patch` | build LocalVQE at a pinned commit into `models/` |
| `fix-prompt.md` | system prompt of the transcript fix (step `fix`) |
| `summary-prompt.md` | system prompt of the summary, English (front matter with `slug`); `process-call.sh` appends the summary language |
| `models/`, `.build/` | downloads and build output, git-ignored, recreated by `install.sh` |

## Pipeline (`process-call.sh <folder>`)

Steps, each skipped when its output exists, so a re-run resumes: `migrate` (old v1 folders) →
`audio` (CAF segments → `raw16k.wav` → `audio-raw.m4a`, stereo: left = me, right = others; CAFs are
deleted only after the encode's duration is verified) → `clean` (`clean.py` → `audio.m4a`, `me16k.wav`,
`others16k.wav`) → `transcript` (whisper-cli with VAD and a glossary prompt, two passes merged by
time into `[hh:mm:ss] Я/Інші: …`, `Me/Others` with an English UI; with `CALLREC_DIARIZE=on`
(setting `diarize`, off by default) `diarize.py` splits the others by voice — the count from the
voices (1.0 threshold, clusters under 15 s or 1.5% of the speech merged into the nearest voice;
`<folder>/speakers` or `CALLREC_SPEAKERS`, people incl. me, forces it for a redo) — and, when the
language is auto, the mic into turns, with Whisper's language per turn; Whisper runs once per
language track (speech only), words mapped back to call time and speaker through `.turns` (a change
of turn snaps to a near sentence start) and glued into phrases per track (up to a sentence end, a new
speaker, a turn on another language's track or a 1.5 s pause; without a full stop, to a comma past 20 words or to 40 words); phrases
sorted by time make lines, so one channel never cuts a phrase of the other: a new line on a new
speaker, a pause over 3 s, or for the phrase after 40 words; labels `Співрозмовник N` / `Speaker N`
(`Інші` with one voice); a failed `diarize.py` gives one track per channel) → `fix` (the summary writer with
`fix-prompt.md` and the whole glossary corrects misheard names and terms; Whisper's text stays as
`transcript-raw.txt`; a fix that changes the line count, a time or a speaker, or drops over 10% of
the words is thrown away with a `warning: fix:` line; a failed fix is not fatal; skipped once
`summary.md` exists) → `summary` → `name` (folder renamed `<date-time>-<slug>`) → `done`.
A failure logs `error: <step>` (the History tab shows it as failed) and notifies; the EXIT trap
removes half-written files.

Environment (the app sets it from its settings; by hand the defaults apply):
`CALLS_DIR` (~/Calls), `CALLREC_MODELS` (the downloaded models: `<repo>/models`, Homebrew
`~/Library/Application Support/Shepit/models`; LocalVQE stays in `<repo>/models`), `CALLREC_LANG` (a Whisper code or auto; the app's default is auto, not the
system language; the summary is written in it), `CALLREC_UI_LANG` (uk | en, the transcript labels; default as the UI), `CALLREC_MODEL` (Whisper model path),
`CALLREC_SUMMARY` (claude | codex | api | none), `CALLREC_DIARIZE` (off | on), `CALLREC_SPEAKERS`,
`CALLREC_SPEAKER_THRESHOLD`, `CALLREC_SUMMARY_MODEL` / `_EFFORT` (Claude Code:
sonnet / high), `CALLREC_CODEX_MODEL` (unset = Codex's default), `CALLREC_API_URL` / `_MODEL` / `_KEY`,
test hooks `WHISPER_BIN`, `CLAUDE_BIN`, `CODEX_BIN`, `CALLREC_NO_NOTIFY`.

Writers (summary and fix, `write_with`): `claude -p` (no tools, `--no-session-persistence`), `codex exec` (`--ephemeral`,
read-only sandbox, `-o` file; its stderr echoes the transcript, so it never goes to `log.txt`), or
`curl` to `/chat/completions`. The app finds the CLIs (`Settings.cliPath`: `~/.local/bin`,
`/opt/homebrew/bin`, `/usr/local/bin`, then for codex any executable `codex` under
`ChatGPT.app`/`Codex.app` `Contents/Resources`, whose layout changes between ChatGPT versions)
and passes them as `CLAUDE_BIN` / `CODEX_BIN`; by hand the pipeline uses PATH. Until the user picks,
the summary goes to Claude Code, else Codex, else none (`Settings.defaultSummary`). With
`summaryAuto` off (on by default) the app passes `CALLREC_SUMMARY=none` after a call, so no tokens
are spent; the Calls window asks for one with `pipelineEnvironment(summarize: true)`. A failed writer
logs its reason and fails the step. The settings window opens once on the first launch (`welcomed`).

## State and logs

- Call folders: `<calls>/<yyyy-MM-dd-HHmm>[-slug]/` with `audio.m4a`, `audio-raw.m4a`, `transcript.txt`, `transcript-raw.txt`,
  `summary.md`, `log.txt` (recording + processing log, the first place to look).
- `<calls>/.current`: `<folder>\n<request id>` of the latest recording (the app ↔ `call` handshake).
- `<calls>/glossary.md`: names and terms; not in git, copied by hand between Macs.
- Settings: `defaults read local.callrecorder` (keys: callsDir, language, summary, summaryModel,
  summaryEffort, codexModel, welcomed, apiURL, apiModel, recordMode (auto | ask | off; unset: autoStart false → off, else auto), diarize, loginItem, quietMinutes, maxHours, whisperModel,
  micDevice, settingsTab, summaryAuto, browsersOff (bundle ids of the browsers unticked in General)). API key: Keychain service `local.callrecorder`, account `summary-api-key`.
- Updater log: `~/Library/Logs/Shepit-update.log` (git), `~/Library/Logs/Shepit-install.log` (install.sh). App errors: `log show --predicate 'process == "Shepit"' --last 10m`
  (use `/usr/bin/log` in zsh).

## Homebrew

`brew install best-username/tap/shepit` builds from the release tarball on the user's Mac (no bottle,
no Developer ID: a local build is not quarantined, so Gatekeeper has nothing to check) and keeps the
pipeline in `$(brew --prefix)/opt/shepit/libexec`, the stable path the app's `CallRecorderRepo`
points at; the app also carries `ShepitHomebrew` (the opt prefix), which switches it to Homebrew mode.
The build sandbox has no network and no home folder: LocalVQE, ggml and its model are formula
resources; the Whisper and diarization models, `uv`'s Python and the copy of the app in
`~/Applications` come from `shepit-setup` (`install.sh` with `SHEPIT_HOMEBREW`), which also takes the
models over from a git install (APFS clones) and removes its `~/.local/bin/call` link.

- Updates: `brew upgrade shepit` replaces the keg, not the running copy in `~/Applications`, so a
  recording goes on. The app compares its executable with the keg's (`Updater.brewHasNewer`): at
  launch it runs `shepit-setup` when they differ (build.sh refuses during a recording), later it
  offers Update. A pipeline started from a keg runs from a copy of it (`process-call.sh`, the
  `Cellar` check), since `brew cleanup` deletes the old keg under a running pipeline.
- Until `brew upgrade` runs, the daily check reads the version from the tap's formula on
  raw.githubusercontent.com (`Updater.checkRelease`; not the GitHub API, whose 60 requests an hour per
  IP a shared VPN address uses up) and shows `brew upgrade best-username/tap/shepit` with Copy (the full name:
  for `shepit` alone brew refreshes the tap only once a day). A failed check keeps the release found before.
  After `brew upgrade`, opening the menu or coming back to the app offers Update at once (`recheckKeg`; not after a failed check).
  The app never runs brew: it would upgrade the dependencies too.
- `brew uninstall` has no hook: the app finds its pipeline gone at launch and offers the Trash.
  Calls, models, settings and the Keychain item are never touched.
- Test the formula with real Homebrew: `tests/test_homebrew.sh` (a local tap from the working tree;
  install, `brew test`, upgrade, uninstall, reinstall; never runs `shepit-setup`). It builds from
  `git stash create`, which leaves untracked files out: `git add` new files first.
  `SHEPIT_TEST_SKIP_DEPS="uv whisper.cpp"` when brew would otherwise upgrade them (and their
  dependents) on this Mac. `brew test` cannot run `Shepit --selftest`: no window server in its sandbox.

## UI languages

English is the source language, Ukrainian the one translation (`app/uk.lproj/Localizable.strings`,
`InfoPlist.strings` for the permission prompts). macOS picks the first of en/uk among the user's
preferred languages (per app: System Settings → General → Language & Region → Applications), else
English. A new UI string: write it in English in a SwiftUI literal (`Text("…")`, `Button("…")`,
`note("…")`) or `String(localized: "…")`, add `"English" = "Українська";` to the table, run
`tests/test_l10n.py`; an interpolation becomes `%@` (String) or `%lld` (Int) in the key. A string
already localized goes to `Text(verbatim:)`. Log lines (`log.txt`) are not UI and stay as they are.
The shell scripts (`install.sh`, `call`, notifications in `process-call.sh`) pick the language by
the same rule and print with `t "українською" "in English"`. A new language: `<code>.lproj` with
the same keys, add it to `CFBundleLocalizations`, and teach `t` in the scripts.

## Rules and traps

- Build with Command Line Tools only. SwiftUI `@State` does not compile here (its macro plugin
  ships with Xcode): use `@AppStorage`, `ObservableObject` + `@Published`, or a manual `Binding`.
- Keep the bundle id and signature identifier `local.callrecorder` (`build.sh`): macOS privacy
  permissions (TCC) are tied to it and survive rebuilds only because of
  `designated => identifier "local.callrecorder"`. Renaming it makes every Mac ask again.
- The display name is Shepit; internal ids (`local.callrecorder`, `callrec://`, `CALLREC_*`,
  `CallRecorderRepo`) keep the old name on purpose.
- Secrets: the API key goes to curl on stdin (`-K -`), never in argv or logs. Never print it.
- Only text leaves the Mac (transcript + glossary to the summary writer); `claude -p` and
  `codex exec` keep no session files, so deleting a call folder deletes the call on the Mac (the
  summary service keeps what it was sent under its own terms).
- Changes go through pull requests: one branch and one PR per feature or fix, squash-merged into
  `main`. Work in a worktree (`git worktree add .worktrees/<name> -b <branch> origin/main`) and
  keep the main clone on `main`: the installed app runs `process-call.sh` from the folder it was
  built in (`build.sh` writes it into Info.plist), so a branch checked out there is what records
  the next call. `./build.sh` in a worktree points the app at that worktree; that is fine for
  testing an app change, but `models/` is not in git: link the main clone's
  (`ln -s ../../models models` in the worktree) before processing a recording there. After the
  merge, in the main clone: `git pull --ff-only`, then `./build.sh` again.
- Plans and ideas are GitHub issues; a PR that closes one says `Closes #N`.
- Which version a release gets, and how a release is made: CONTRIBUTING.md → Versions and releases.
- Releases: installs track `stable` (cloned with `-b stable`; daily check `git rev-list HEAD..@{u}`).
  A release (from a `main` pulled after the merge) is `git push origin main:stable` plus a tag `vX.Y` (match
  `CFBundleShortVersionString` in `app/Info.plist`), so run the tests before it. The tag also runs
  `.github/workflows/homebrew.yml`: `tests/test_homebrew.sh` on a macOS runner, then the formula with
  the tag's tarball url and sha256 goes to `best-username/homebrew-tap` (secret `TAP_TOKEN`). A merge into
  `main` alone reaches no one but clones still on `main`.
- Ask the user before pushing; commits end with a `Co-Authored-By` line only.
- Update counts from the commit the app was built from (`ShepitCommit` in its Info.plist, `+` =
  local edits) to the upstream, not from the clone: an app older than its clone (a pull whose
  install failed) still gets the update; a build commit gone from the history counts as 1. On the
  Mac the work is done on, the installed app is built from this very clone, so after a push Update
  offers the new commits (it runs `install.sh`, nothing to pull) and refuses while the clone has
  uncommitted changes. After a commit that touches `app/` or `build.sh`, run `./build.sh` there,
  not during a recording. The pipeline and prompts need no rebuild: the app runs `process-call.sh`
  from the clone.
- On a Mac that only runs Shepit (installed from `origin/stable`), do not edit tracked files to get
  the install working: the in-app Update refuses to pull over local changes and names them. Report
  the problem, or fix it in a PR and release it.
