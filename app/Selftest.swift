import AppKit
import AVFoundation

/// `Shepit --selftest`: checks the helpers, the UI timer and the restart path without touching audio.
func runSelftest() {
    precondition(sanitizeName("SLA sync") == "sla-sync")
    precondition(sanitizeName("../../etc") == "etc")
    precondition(sanitizeName("a/b") == "a-b")
    precondition(sanitizeName("say \"hi\"; rm") == "say-hi-rm")
    precondition(sanitizeName("Дзвінок з Тарасом") == "дзвінок-з-тарасом")
    precondition(sanitizeName("///") == nil)
    precondition(sanitizeName(String(repeating: "x", count: 100))?.count == 40)

    let base = FileManager.default.temporaryDirectory.appendingPathComponent("callrec-selftest-\(getpid())")
    defer { try? FileManager.default.removeItem(at: base) }
    let now = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 15, hour: 14, minute: 32))!
    precondition(try! makeCallFolder(in: base, now: now, name: nil).lastPathComponent == "2026-10-15-1432")
    precondition(try! makeCallFolder(in: base, now: now, name: nil).lastPathComponent == "2026-10-15-1432-2")
    precondition(try! makeCallFolder(in: base, now: now, name: "sla").lastPathComponent == "2026-10-15-1432-sla")

    precondition(bar(0) == "·")
    precondition(bar(1) == "█")
    precondition(bar(0.000_01) == "▁")

    // A call heard for a minute, then only a ping every 3 min: stops about 15 min later.
    var call = QuietCall()
    var stoppedAt: Int?
    for t in 0..<3000 where stoppedAt == nil {
        let peak: Float = t < 60 || t % 180 == 0 ? 0.5 : 0
        if call.feed(peak, at: Double(t)) { stoppedAt = t }
    }
    precondition((900...1000).contains(stoppedAt ?? -1), "quiet call stopped at \(stoppedAt ?? -1) s")
    // A lecture on the mic alone (only pings on the call channel) never stops this way.
    var lecture = QuietCall()
    for t in 0..<4 * 3600 { precondition(!lecture.feed(t % 300 == 0 ? 0.5 : 0, at: Double(t)), "lecture stopped at \(t) s") }
    // A call with the others silent for 5 min straight keeps recording.
    var pause = QuietCall()
    for t in 0..<1800 {
        let talking = t < 600 || t >= 900
        precondition(!pause.feed(talking ? 0.5 : 0, at: Double(t)), "5-min pause stopped at \(t) s")
    }

    precondition(call.lastLoud == Double(stoppedAt! / 180 * 180), "lastLoud \(call.lastLoud)")

    // Gaps: 48 kHz buffers of 480 frames; one dropout of 0.25 s comes back as silence, jitter does not.
    var gaps = GapFill()
    precondition(gaps.silence(before: 1000, frames: 480, rate: 48000) == 0)       // first buffer
    precondition(gaps.silence(before: 1480, frames: 480, rate: 48000) == 0)       // continuous
    precondition(gaps.silence(before: 1960 + 100, frames: 480, rate: 48000) == 0) // 2 ms: jitter
    precondition(gaps.silence(before: 2540 + 12000, frames: 480, rate: 48000) == 12000)
    precondition(gaps.silence(before: 0, frames: 480, rate: 48000) == 0)          // clock went back
    precondition(gaps.gaps == 1 && gaps.report("system", rate: 48000) == "system: 1 gaps filled, 250 ms")
    // writeSilence writes exactly that many frames.
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    let silenceURL = base.appendingPathComponent("silence.caf")
    try! FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let silenceFile = try! makeWriter(silenceURL, format: format)
    writeSilence(silenceFile, format: format, frames: 100_000)
    silenceFile.close()
    precondition(try! AVAudioFile(forReading: silenceURL).length == 100_000)

    // Call app on the mic: start after 5 s; a 3-s mic check does not start anything.
    var watch = CallWatch()
    func run(_ w: inout CallWatch, _ seconds: Int, mic: Bool, loud: Bool = false, recording: Bool) -> [CallWatch.Action] {
        (0..<seconds).map { _ in w.feed(callAppOnMic: mic, callLoud: loud, recording: recording) }
    }
    precondition(!run(&watch, 3, mic: true, recording: false).contains(.start))
    precondition(run(&watch, 1, mic: false, recording: false) == [.none])
    precondition(run(&watch, 5, mic: true, recording: false).last == .start)
    watch.started()
    // In the call: muted (mic released) while the others talk never stops it.
    precondition(!run(&watch, 600, mic: true, loud: true, recording: true).contains(.stop))
    precondition(!run(&watch, 600, mic: false, loud: true, recording: true).contains(.stop))
    // Mic released but the others still heard: armed, no countdown yet.
    precondition(watch.micReleased && watch.stopsIn == nil)
    // Call over: mic released and the call channel silent for 30 s → stop, counting down.
    _ = run(&watch, 10, mic: false, recording: true)
    precondition(watch.stopsIn == 20)
    _ = run(&watch, 1, mic: true, recording: true)
    precondition(!watch.micReleased && watch.stopsIn == nil)
    precondition(run(&watch, 30, mic: false, recording: true).firstIndex(of: .stop) == 29)
    watch.stopped()
    // A manual stop mid-call: no restart until the app lets the mic go and takes it again.
    var manual = CallWatch()
    _ = run(&manual, 5, mic: true, recording: false)
    manual.started()
    _ = run(&manual, 60, mic: true, loud: true, recording: true)
    manual.stopped()
    precondition(!run(&manual, 60, mic: true, recording: false).contains(.start))
    precondition(run(&manual, 1, mic: false, recording: false) == [.none])
    precondition(run(&manual, 5, mic: true, recording: false).last == .start)
    // A recording started by hand with no call app (lecture): mic-release never stops it.
    var lectureWatch = CallWatch()
    lectureWatch.started()
    precondition(!run(&lectureWatch, 3600, mic: false, recording: true).contains(.stop))

    // Digital zero after 30 s: on the mic a missing permission; on the call channel only when macOS
    // does not say the permission is on (0), else nobody has spoken yet. nil: macOS gave no answer.
    let (micName, callName) = (String(localized: "the mic"), String(localized: "the call audio"))
    precondition(silentChannels(mic: 0.01, call: 0.2, callPermission: 2).isEmpty)
    precondition(silentChannels(mic: 0.01, call: 0, callPermission: 0).isEmpty)
    precondition(silentChannels(mic: 0, call: 0, callPermission: 0) == [micName])
    for permission in [1, 2, nil] {
        precondition(silentChannels(mic: 0, call: 0, callPermission: permission) == [micName, callName])
        precondition(silentChannels(mic: 0.01, call: 0, callPermission: permission) == [callName])
    }
    precondition(systemAudioPermission() != nil, "TCCAccessPreflight is gone from this macOS")

    // Settings → pipeline environment: defaults when unset; the Keychain is read only for the API.
    let suite = "callrec-selftest-\(getpid())"
    let settings = UserDefaults(suiteName: suite)!
    defer { settings.removePersistentDomain(forName: suite) }
    var keyReads = 0
    let key = { () -> String? in keyReads += 1; return "sk-test" }
    var env = Settings.pipelineEnvironment([:], settings, apiKey: key)
    precondition(env["CALLS_DIR"] == Paths.home.appendingPathComponent("Calls").path && env["CALLREC_LANG"] == Settings.defaultLanguage && Settings.defaultLanguage == "auto")
    precondition(env["CALLREC_DIARIZE"] == "off")  // speakers by voice: off until turned on
    settings.set(true, forKey: "diarize")
    precondition(Settings.pipelineEnvironment([:], settings, apiKey: key)["CALLREC_DIARIZE"] == "on")
    precondition(env["CALLREC_SUMMARY"] == Settings.defaultSummary() && env["CALLREC_API_KEY"] == nil && keyReads == 0)
    // The Codex CLI inside ChatGPT.app, in its newest layout; a folder named codex does not count.
    let apps = base.appendingPathComponent("Applications")
    let res = apps.appendingPathComponent("ChatGPT.app/Contents/Resources")
    let cli = res.appendingPathComponent("codex-cli/CodexCLI.app/Contents/MacOS/codex")
    try! FileManager.default.createDirectory(at: res.appendingPathComponent("a/codex"), withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
    precondition(Settings.findCodex(in: [apps.path]) == nil)
    FileManager.default.createFile(atPath: cli.path, contents: Data(), attributes: [.posixPermissions: 0o755])
    // /var is a link to /private/var, and the enumerator reports the resolved path
    precondition(Settings.findCodex(in: [apps.path]).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        == cli.resolvingSymlinksInPath())

    // A failed update names the files changed by hand, else git's error, not its closing "Aborting".
    precondition(Updater.failure("local changes: install.sh build.sh \n").contains("install.sh build.sh"))
    // Update progress: the last numbered install.sh step; git output and plain lines are not steps.
    precondition(Updater.lastStep("Already up to date.\n") == nil)
    precondition(Updater.lastStep("\n== 1/8 Homebrew: jq\nok\n\n== 6/8 The app\nbuild: x\n")
                 == Updater.Step(n: 6, total: 8, title: "The app"))
    precondition(Updater.failure("error: Your local changes would be overwritten:\n\tx\nAborting\n")
        == "error: Your local changes would be overwritten:")
    precondition(Updater.failure("something\nlast words\n") == "last words")
    let failed = Updater.failure("== 6/8 The app\ninstall.sh failed:\nx.swift:3: error: nope\nlinker command failed\n")
    precondition(failed.hasPrefix("x.swift:3: error: nope\nlinker command failed\n") && failed.contains("Shepit-install.log"))
    // Homebrew: a release is a higher version in the tap's formula; a failed check says why and keeps a known release.
    precondition(Updater.isNewer("0.7", than: "0.6") && Updater.isNewer("0.10", than: "0.9") && Updater.isNewer("0.6.1", than: "0.6"))
    precondition(!Updater.isNewer("0.6", than: "0.6") && !Updater.isNewer("0.5", than: "0.6") && !Updater.isNewer("0.7", than: ""))
    precondition(Updater.formulaVersion("class Shepit < Formula\n  desc \"x\"\n  url \"https://github.com/best-username/shepit/archive/refs/tags/v0.6.1.tar.gz\"\n    url \"https://x/refs/tags/v9.tar.gz\"\n") == "0.6.1")
    precondition(Updater.formulaVersion("404: Not Found") == nil)
    precondition(Updater.formulaVersion("  url \"https://x/a.tar.gz/refs/tags/v0.7\"\n") == nil)  // no crash on a reversed range
    precondition(Updater.noVersion(status: 429) == "HTTP 429" && !Updater.noVersion(status: 200).contains("HTTP"))
    precondition(Updater.afterFailure("offline", release: "0.7") == (.released("0.7"), "offline"))
    precondition(Updater.afterFailure("offline", release: nil) == (.failed("offline"), nil))
    let released = Updater()
    released.state = .released("0.7")
    precondition(released.hasNew)
    // An update is notified once per version on origin, not on every daily check.
    precondition(Updater.isNew(behind: 2, upstream: "abc", notified: nil))
    precondition(!Updater.isNew(behind: 2, upstream: "abc", notified: "abc"))
    precondition(Updater.isNew(behind: 3, upstream: "def", notified: "abc"))
    precondition(!Updater.isNew(behind: 0, upstream: "abc", notified: nil))
    precondition(!Updater.isNew(behind: 2, upstream: "", notified: nil))
    // The app counts from the commit it was built from, not from the clone: a pull whose install
    // failed, or a clone moved by hand, still offers the update. A build commit gone from the
    // history (rewritten) cannot be counted: one update is offered.
    precondition(Updater.behind(head: 0, sinceBuild: 3) == 3)
    precondition(Updater.behind(head: 2, sinceBuild: 2) == 2)
    precondition(Updater.behind(head: 0, sinceBuild: 0) == 0)
    precondition(Updater.behind(head: 0, sinceBuild: nil) == 1)
    precondition(Updater.behind(head: 4, sinceBuild: nil) == 4)
    // Homebrew: the models live outside the versioned keg; a git clone keeps them in models/.
    let repo = URL(fileURLWithPath: "/r"), home = URL(fileURLWithPath: "/h")
    precondition(Paths.models(homebrew: false, repo: repo, home: home).path == "/r/models")
    precondition(Paths.models(homebrew: true, repo: repo, home: home).path == "/h/Library/Application Support/Shepit/models")
    // Homebrew has a newer build when its executable differs from this one; none at all is no update.
    let builds = base.appendingPathComponent("builds")
    try! FileManager.default.createDirectory(at: builds, withIntermediateDirectories: true)
    let (mine, same, other) = (builds.appendingPathComponent("a"), builds.appendingPathComponent("b"), builds.appendingPathComponent("c"))
    try! Data("v1".utf8).write(to: mine); try! Data("v1".utf8).write(to: same); try! Data("v2".utf8).write(to: other)
    precondition(!Updater.brewHasNewer(own: mine, brew: same))
    precondition(Updater.brewHasNewer(own: mine, brew: other))
    precondition(!Updater.brewHasNewer(own: mine, brew: builds.appendingPathComponent("gone")))

    // What a call starts: the old autoStart switch carries over until a mode is chosen.
    let modes = UserDefaults(suiteName: "shepit-selftest-mode")!
    modes.removePersistentDomain(forName: "shepit-selftest-mode")
    precondition(Settings.recordMode(modes) == "auto")
    modes.set(false, forKey: "autoStart"); precondition(Settings.recordMode(modes) == "off")
    modes.set("ask", forKey: "recordMode"); precondition(Settings.recordMode(modes) == "ask")
    modes.set("bogus", forKey: "recordMode"); precondition(Settings.recordMode(modes) == "off")
    modes.removePersistentDomain(forName: "shepit-selftest-mode")

    // Unset, the summary goes to what is installed: Claude Code, else Codex, else nobody.
    precondition(Settings.defaultSummary { _ in "/x" } == "claude")
    precondition(Settings.defaultSummary { $0 == "codex" ? "/x" : nil } == "codex")
    precondition(Settings.defaultSummary { _ in nil } == "none")
    settings.set("/tmp/x", forKey: "callsDir"); settings.set("auto", forKey: "language")
    settings.set("api", forKey: "summary"); settings.set("llama3", forKey: "apiModel")
    // Summary only on request: none after a call, the Keychain untouched; the Calls window asks anyway.
    settings.set(false, forKey: "summaryAuto")
    precondition(Settings.pipelineEnvironment([:], settings, apiKey: key)["CALLREC_SUMMARY"] == "none" && keyReads == 0)
    precondition(Settings.pipelineEnvironment([:], settings, summarize: true, apiKey: key)["CALLREC_SUMMARY"] == "api")
    settings.removeObject(forKey: "summaryAuto")
    env = Settings.pipelineEnvironment([:], settings, apiKey: key)
    precondition(env["CALLS_DIR"] == "/tmp/x" && env["CALLREC_LANG"] == "auto" && env["CALLREC_API_KEY"] == "sk-test")
    precondition(env["CALLREC_API_URL"] == Settings.defaultAPIURL && env["CALLREC_API_MODEL"] == "llama3")
    settings.set("codex", forKey: "summary")
    precondition(Settings.pipelineEnvironment([:], settings, apiKey: key)["CALLREC_CODEX_MODEL"] == nil)
    settings.set("gpt-5", forKey: "codexModel")
    env = Settings.pipelineEnvironment([:], settings, apiKey: key)
    precondition(env["CALLREC_SUMMARY"] == "codex" && env["CALLREC_CODEX_MODEL"] == "gpt-5" && env["CALLREC_API_KEY"] == nil)

    // Models: a chosen model that is not downloaded falls back to the default; SHA-256 of a file.
    settings.set("ggml-no-such-model.bin", forKey: "whisperModel")
    precondition(WhisperModel.selected(settings).file == WhisperModel.selected(nil).file)
    let turbo = WhisperModel.all[0].file, large = WhisperModel.all[1].file
    let chosen = { (file: String?, here: [String]) in WhisperModel.selected(file, installed: { here.contains($0.file) }).file }
    precondition(chosen(large, [turbo, large]) == large && chosen(turbo, [turbo, large]) == turbo && chosen(nil, [turbo, large]) == turbo)
    precondition(chosen(large, [turbo]) == turbo && chosen(turbo, [large]) == large && chosen(nil, [large]) == large && chosen(large, []) == turbo)
    precondition(Settings.pipelineEnvironment([:], settings, apiKey: key)["CALLREC_MODEL"]?.hasSuffix("models/\(WhisperModel.selected(nil).file)") == true)
    precondition(WhisperModel.all[0].file == "ggml-large-v3-turbo-q8_0.bin")  // the default, the same as install.sh and process-call.sh
    let abc = base.appendingPathComponent("abc.txt")
    try! "abc".write(to: abc, atomically: true, encoding: .utf8)
    precondition(sha256(of: abc) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

    // The Calls window: transcript lines with their time and speaker (a speaker with a number, a
    // text with a colon), anything else skipped; a summary without its front matter.
    let lines = TranscriptLine.parse("[00:01:05] Співрозмовник 2: Час: 10:30, гаразд\nnot a line\n[01:00:00] Я: так")
    precondition(lines.count == 2 && lines[0].seconds == 65 && lines[0].speaker == "Співрозмовник 2"
        && lines[0].text == "Час: 10:30, гаразд" && lines[1].seconds == 3600 && lines[1].speaker == "Я")
    precondition(SummaryBlock.parse("---\nslug: x\n---\n# Тема\n\n## Рішення\n- одне\nтекст")
        == [.title("Тема"), .heading("Рішення"), .bullet("одне"), .text("текст")])
    // A call renamed by its summary's slug is found again by its folder's file number.
    let unnamed = base.appendingPathComponent("2026-10-15-1432")
    try! FileManager.default.createDirectory(at: unnamed, withIntermediateDirectories: true)
    let number = fileNumber(unnamed)
    let named = base.appendingPathComponent("2026-10-15-1432-alpha")
    try! FileManager.default.moveItem(at: unnamed, to: named)
    precondition(number != nil && fileNumber(named) == number)

    // Browsers: only a call open in a tab counts.
    for helper in ["com.google.Chrome.helper", "com.microsoft.edgemac.helper"] {
        precondition(callAppPrefixes.contains(where: { helper.hasPrefix($0) }), helper)
        precondition(browser(onMic: helper) != nil, helper)
    }
    for url in ["https://meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij?authuser=1",
                "https://teams.microsoft.com/v2/", "https://teams.cloud.microsoft/", "https://app.zoom.us/wc/123456789/join", "https://us05web.zoom.us/wc/1/start"] {
        precondition(isCallURL(url), url)
    }
    for url in ["https://chatgpt.com/c/123", "https://meet.google.com/landing", "https://meet.google.com/",
                "https://zoom.us/pricing", "https://notzoom.us/wc/1", "not a url"] {
        precondition(!isCallURL(url), url)
    }

    // Browser instances: each answers for itself; an empty one (Playwright's second Chrome) hides nothing.
    let meet = "https://meet.google.com/abc-defg-hij", denied = (urls: [String]?.none, error: -1743)
    let empty = (urls: [String]?.some([]), error: 0), withCall = (urls: [String]?.some(["about:blank", meet]), error: 0)
    for answers in [[withCall, empty], [empty, withCall], [denied, withCall], [withCall, denied]] {
        let joined = joinTabURLs(answers)
        precondition(joined.urls?.contains(meet) == true && joined.error == 0, "\(answers)")
    }
    precondition(joinTabURLs([denied, denied]).urls == nil && joinTabURLs([denied, denied]).error == -1743)
    let timedOut = (urls: [String]?.none, error: -1712)
    precondition(joinTabURLs([denied, timedOut]).error == -1743 && joinTabURLs([timedOut, denied]).error == -1743)
    precondition(joinTabURLs([empty]).urls == [] && joinTabURLs([]).urls == nil && joinTabURLs([]).error == 0)
    // No call in the instances that answered and one missed: not known, never "no call".
    let chat = (urls: [String]?.some(["https://chatgpt.com/c/1"]), error: 0)
    for answers in [[timedOut, empty], [empty, timedOut], [timedOut, chat], [chat, timedOut]] {
        let joined = joinTabURLs(answers)
        precondition(joined.urls == nil && joined.error == -1712, "\(answers)")
    }
    precondition(joinTabURLs([timedOut, withCall]).urls?.contains(meet) == true)
    // Only the instance that holds the mic is asked: Chrome's audio helper 30 → its browser 20 (not 10).
    let parents: [pid_t: pid_t] = [30: 20, 20: 1]
    precondition(instancesToAsk([10, 20], micProcess: 30, parent: { parents[$0] }) == [20])
    precondition(instancesToAsk([10, 20], micProcess: 99, parent: { parents[$0] }) == [10, 20])  // Safari's GPU process
    precondition(instancesToAsk([10, 20], micProcess: nil, parent: { parents[$0] }) == [10, 20])
    let reply = NSAppleEventDescriptor.list()
    let window = NSAppleEventDescriptor.list()
    window.insert(NSAppleEventDescriptor(string: meet), at: 1)
    window.insert(NSAppleEventDescriptor(typeCode: 0x6D73_6E67), at: 2)  // 'msng', a tab without a URL
    reply.insert(window, at: 1)
    reply.insert(NSAppleEventDescriptor.list(), at: 2)  // a window without tabs
    precondition(eventStrings(reply) == [meet])
    // The event asks for "URL of every tab of every window" in each browser's own codes (its sdef).
    func ascii(_ code: FourCharCode) -> String { String(bytes: withUnsafeBytes(of: code.bigEndian, Array.init), encoding: .ascii)! }
    func level(_ d: NSAppleEventDescriptor) -> (kind: String, key: String, container: NSAppleEventDescriptor) {
        let r = d.coerce(toDescriptorType: typeAERecord)!
        return (ascii(r.forKeyword(AEKeyword(keyAEDesiredClass))!.typeCodeValue),
                ascii(r.forKeyword(AEKeyword(keyAEKeyData))!.typeCodeValue), r.forKeyword(AEKeyword(keyAEContainer))!)
    }
    for (name, tab, url) in [("Google Chrome", "CrTb", "URL "), ("Microsoft Edge", "CrTb", "URL "), ("Safari", "bTab", "pURL")] {
        let property = level(tabURLsSpecifier(browsers.first { $0.name == name }!))
        let tabs = level(property.container), windows = level(tabs.container)
        precondition(property.kind == "prop" && property.key == url && tabs.kind == tab && windows.kind == "cwin"
                     && windows.container.descriptorType == typeNull, name)
    }
    // Which browsers are read: all but the unticked ones, once allowed. The timer never asks macOS
    // (no dialog), it only tells once about a missing permission, and not for one turned off.
    let edge = "com.microsoft.edgemac"
    precondition(browserCheck(edge, off: [], permission: 0) == (true, false))
    precondition(browserCheck(edge, off: [], permission: -1744) == (false, true))
    precondition(browserCheck(edge, off: [], permission: -1743) == (false, true))
    precondition(browserCheck(edge, off: [], permission: -600) == (false, false))
    precondition(browserCheck(edge, off: [edge], permission: 0) == (false, false))
    precondition(browserCheck(edge, off: [edge], permission: -1744) == (false, false))
    // Unticking is stored at once and only for that browser; an unticked or stale answer is no call.
    let offSuite = "shepit-selftest-browsers"
    let offDefaults = UserDefaults(suiteName: offSuite)!
    offDefaults.removePersistentDomain(forName: offSuite)
    setBrowser(edge, on: false, in: offDefaults)
    setBrowser("com.google.Chrome", on: true, in: offDefaults)
    precondition(browsersOff(offDefaults) == [edge])
    setBrowser(edge, on: true, in: offDefaults)
    precondition(browsersOff(offDefaults).isEmpty)
    offDefaults.removePersistentDomain(forName: offSuite)
    let checked = Date()
    precondition(cachedSite(edge, off: [], last: (checked, checked.addingTimeInterval(-6), "meet.google.com"), now: checked) == "meet.google.com")
    precondition(cachedSite(edge, off: [edge], last: (checked, checked, "meet.google.com"), now: checked) == "")
    precondition(cachedSite(edge, off: [], last: (checked, checked.addingTimeInterval(-20), "meet.google.com"), now: checked) == "")
    precondition(cachedSite(edge, off: [], last: (checked, checked, nil), now: checked) == "")
    precondition(cachedSite(edge, off: [], last: nil, now: checked) == "")
    // No answer keeps the one before and its age (15 s at most), and is no call when there was none.
    precondition(tabCheck(after: nil, asked: checked, urls: nil).site == nil)
    let kept = tabCheck(after: (checked, checked, "meet.google.com"), asked: checked.addingTimeInterval(5), urls: nil)
    precondition(kept.site == "meet.google.com" && kept.at == checked && kept.asked == checked.addingTimeInterval(5))
    precondition(cachedSite(edge, off: [], last: kept, now: checked.addingTimeInterval(16)) == "")
    // A Meet recording stopped by hand, then one check without an answer: the call goes on, no second start.
    var meetWatch = CallWatch(), lastCheck: TabCheck?, starts = 0
    for second in 0..<40 {
        let now = checked.addingTimeInterval(Double(second))
        if second % 5 == 0 { lastCheck = tabCheck(after: lastCheck, asked: now, urls: second == 10 ? nil : [meet]) }
        let inCall = cachedSite(edge, off: [], last: lastCheck, now: now) != ""
        if meetWatch.feed(callAppOnMic: inCall, callLoud: false, recording: false) == .start {
            starts += 1
            meetWatch.started()
            meetWatch.stopped()
        }
    }
    precondition(starts == 1, "\(starts) starts")
    // Recorded and stopped by hand before the first tab answer: the call it then shows is the same one,
    // no start until the mic is let go. An answer with no call lifts the ban, as does a free mic.
    func startsAfterStop(_ ticks: [(call: Bool, pending: Bool)]) -> Bool {
        var watch = CallWatch()
        watch.started()
        _ = watch.feed(callAppOnMic: true, callLoud: false, recording: true)
        watch.stopped()
        return ticks.map { watch.feed(callAppOnMic: $0.call, callLoud: false, recording: false, pending: $0.pending) }.contains(.start)
    }
    let inCall = [(call: Bool, pending: Bool)](repeating: (true, false), count: 10)
    precondition(!startsAfterStop([(false, true), (false, true)] + inCall))
    precondition(startsAfterStop([(false, true), (false, false)] + inCall))
    // Started and stopped between two ticks: nobody looked at the mic, so not known either.
    var quick = CallWatch()
    quick.started()
    quick.stopped()
    precondition(!([(false, true)] + inCall).map { quick.feed(callAppOnMic: $0.0, callLoud: false, recording: false, pending: $0.1) }.contains(.start))
    // Zoom let the mic go, a browser with unknown tabs holds it. Stopped by hand: its call is no start.
    // Stopped by the 30 s of silence: that call is over, the browser's is a new one; a question declined
    // after it still waits for a free mic.
    for (silence, starts) in [(3, false), (30, true)] {
        var zoom = CallWatch()
        zoom.started()
        _ = run(&zoom, 5, mic: true, recording: true)
        precondition(run(&zoom, silence, mic: false, recording: true).contains(.stop) == starts)
        zoom.stopped()
        let after = ([(false, true)] + inCall).map { zoom.feed(callAppOnMic: $0.0, callLoud: false, recording: false, pending: $0.1) }
        precondition(after.contains(.start) == starts)
        zoom.stopped()
        precondition(!run(&zoom, 10, mic: true, recording: false).contains(.start))
    }
    // Not known: a check on its way, or the last one without an answer (the first one too). Known: an
    // answer, a browser turned off.
    let missed = tabCheck(after: nil, asked: checked, urls: nil), noCall = tabCheck(after: nil, asked: checked, urls: [])
    precondition(tabsUnknown(edge, off: [], checking: true, last: noCall) && tabsUnknown(edge, off: [], checking: false, last: missed))
    precondition(tabsUnknown(edge, off: [], checking: false, last: kept))
    precondition(!tabsUnknown(edge, off: [], checking: false, last: noCall))
    precondition(!tabsUnknown(edge, off: [edge], checking: true, last: missed))
    precondition(callHost(["https://chatgpt.com/c/1"]) == nil)
    precondition(callHost(["https://chatgpt.com/c/1", meet]) == "meet.google.com")
    // Two Chromes on the mic: two helpers, one bundle id; each counts by its own tabs (looked up by pid).
    let helper = "com.google.Chrome.helper"
    let holders = [MicHolder(bundle: helper, pid: 1), MicHolder(bundle: helper, pid: 2), MicHolder(bundle: "us.zoom.xos", pid: 3)]
    let sites: [pid_t: String?] = [1: "", 2: "meet.google.com", 3: nil]
    precondition(appsInCall(holders, site: { sites[$0.pid]! }).map(\.site) == ["meet.google.com", nil])
    precondition(appsInCall([holders[0]], site: { sites[$0.pid]! }).isEmpty)  // dictation in Chrome: no call
    // A lecture recorded by hand, dictation in Chrome: not followed, so its end does not stop the lecture.
    // An app in a call is followed, and stays.
    let zoom = "us.zoom.xos"
    precondition(recordingApp("", calls: [], holders: [holders[0]]) == "")
    precondition(recordingApp("", calls: [(zoom, nil)], holders: holders) == zoom)
    precondition(recordingApp(zoom, calls: [], holders: [holders[0]]) == zoom)  // dictation after Zoom
    precondition(recordingApp(zoom, calls: [(zoom, nil), (helper, "meet.google.com")], holders: holders) == zoom)
    precondition(recordingApp(zoom, calls: [(helper, "meet.google.com")], holders: [holders[1]]) == helper)  // Zoom ends, Meet goes on
    precondition(recordingApp("", calls: [], holders: []) == "")

    // History: call folders only, newest first; title from the summary heading, else the name; a failed run.
    let calls = base.appendingPathComponent("history")
    for name in ["2026-10-15-1432-sla-sync", "2026-10-16-0900", "2026-10-17-1000-2", "glossary.md", ".current"] {
        try! FileManager.default.createDirectory(at: calls.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    try! "---\nslug: sla-sync\n---\n# SLA синк\n".write(to: calls.appendingPathComponent("2026-10-15-1432-sla-sync/summary.md"),
                                                     atomically: true, encoding: .utf8)
    try! "[09:00:00] recording\n[09:30:00] error: summary\n".write(to: calls.appendingPathComponent("2026-10-16-0900/log.txt"),
                                                              atomically: true, encoding: .utf8)
    let entries = loadCalls(in: calls)
    precondition(entries.map(\.title) == [String(localized: "Untitled"), String(localized: "Untitled"), "SLA синк"], "history: \(entries.map(\.title))")
    precondition(entries[1].failed && !entries[0].failed && entries[2].hasSummary && !entries[2].hasTranscript)

    // No recording starts while build.sh replaces the app; a marker over a minute old is a leftover.
    let marker = base.appendingPathComponent(".building")
    precondition(!isBuilding(marker), "building: no marker")
    try! "".write(to: marker, atomically: true, encoding: .utf8)
    precondition(isBuilding(marker), "building: fresh marker")
    precondition(!isBuilding(marker, now: Date().addingTimeInterval(120)), "building: stale marker")

    // The status timer keeps ticking while the menu is open (event-tracking run loop mode).
    _ = NSApplication.shared  // makes event tracking one of the common modes, as in the app
    var ticks = 0
    let timer = everySecond { ticks += 1 }
    let deadline = Date(timeIntervalSinceNow: 1.5)
    while Date() < deadline && RunLoop.main.run(mode: .eventTracking, before: deadline) {}
    timer.invalidate()
    precondition(ticks >= 1, "the timer does not fire while the menu is open")

    // A restart that keeps failing is retried, then reported lost instead of looking live.
    let failing = FailingRecorder(folder: base)
    failing.retryDelay = 0.05
    var lost: String?
    failing.onLost = { lost = $0 }
    failing.scheduleRestart()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
    precondition(failing.attempts == 3 && lost != nil, "restart: \(failing.attempts) attempts, lost: \(lost ?? "nil")")
    // stop() cancels a pending retry: no capture comes back after the recording was stopped.
    let stopped = FailingRecorder(folder: base)
    stopped.retryDelay = 1
    stopped.scheduleRestart()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.8))
    stopped.stop()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
    precondition(stopped.attempts == 1, "a retry ran after stop()")
    // In the built app: the Ukrainian table loads, and interpolated keys come out in the format the
    // table uses (%lld for an Int, %@ for a String). tests/test_l10n.py checks the keys, this the types.
    if let path = Bundle.main.path(forResource: "uk", ofType: "lproj"), let uk = Bundle(path: path) {
        precondition(String(localized: "Start recording", bundle: uk) == "Почати запис")
        precondition(String(localized: "Update available (\(3) new commits)", bundle: uk) == "Є оновлення (нових комітів: 3)")
        precondition(String(localized: "Found: \("x")", bundle: uk) == "Знайдено: x")
        precondition(String(localized: "Shepit \("0.7") is out…", bundle: uk) == "Вийшов Shepit 0.7…")
    } else {
        precondition(Bundle.main.bundleURL.pathExtension != "app", "the app has no uk.lproj")
    }
    print("selftest: OK")
}

/// A Recorder whose captures never start, for the restart path without touching audio.
private final class FailingRecorder: Recorder {
    var attempts = 0
    override func startSegment() throws {
        attempts += 1
        throw AudioError(description: "simulated")
    }
}
