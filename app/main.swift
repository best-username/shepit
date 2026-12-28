import AppKit
import AVFoundation
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let toggleItem = NSMenuItem(title: String(localized: "Start recording"), action: #selector(AppDelegate.toggle), keyEquivalent: "")
    private let levelsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var recorder: Recorder?
    private var testing = false
    private var silenceChecked = false
    private var timer: Timer?
    private var quiet = QuietCall()
    private var watch = CallWatch()
    private var callApp = ""
    /// The last answer to "is a call open in this browser?", reused for 5 s: the check is an AppleScript.
    private var tabCheck: (bundle: String, at: Date, site: String?) = ("", .distantPast, nil)
    private var askedForAutomation = false
    private let loginItem = NSMenuItem(title: String(localized: "Open at login"), action: #selector(AppDelegate.toggleLogin), keyEquivalent: "")
    /// "When a call starts" and its three modes (Settings.recordMode), each item's representedObject.
    private let modeItem = NSMenuItem(title: String(localized: "When a call starts"), action: nil, keyEquivalent: "")
    private var settingsWindow: NSWindow?
    private var callsWindow: NSWindow?
    private lazy var callsModel = CallsModel { [weak self] folder, done in self?.runPipeline(folder, summarize: true, done: done) }
    private let updateItem = NSMenuItem(title: String(localized: "Shepit update available…"), action: #selector(AppDelegate.openUpdate), keyEquivalent: "")
    private var updateTimer: Timer?
    /// The "Record this call?" window is open: the tick does not ask again.
    private var asking = false
    private let updater = Updater()
    private let history = History()
    private let models = ModelStore()

    /// What a call app taking the mic does: record (the default), ask first, or nothing.
    /// `defaults write local.callrecorder recordMode ask` sets it, as do the menu and the settings.
    private var recordMode: String {
        get { Settings.recordMode() }
        set { UserDefaults.standard.set(newValue, forKey: "recordMode") }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Registered before launch finishes, so the URL that launched the app is not lost.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(AppDelegate.handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        let menu = NSMenu()
        menu.delegate = self
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(levelsItem)
        menu.addItem(.separator())
        let modes = NSMenu()
        for (mode, title) in [("auto", String(localized: "Record automatically")), ("ask", String(localized: "Ask first")),
                              ("off", String(localized: "Do nothing"))] {
            let item = NSMenuItem(title: title, action: #selector(AppDelegate.chooseRecordMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode
            modes.addItem(item)
        }
        modeItem.submenu = modes
        menu.addItem(modeItem)
        loginItem.target = self
        menu.addItem(loginItem)
        // On by default, so a new Mac needs no trip to System Settings; also re-registers a renamed app.
        if UserDefaults.standard.object(forKey: "loginItem") as? Bool ?? true, SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        // The call language is stored on the first launch. Installs from before it followed the
        // system (welcomed, no language) had Ukrainian as the default: they keep it.
        if UserDefaults.standard.string(forKey: "language") == nil {
            let welcomed = UserDefaults.standard.bool(forKey: "welcomed")
            UserDefaults.standard.set(welcomed ? "uk" : Settings.defaultLanguage, forKey: "language")
        }
        // First launch (right after install.sh): show the settings, so a new Mac is set up there.
        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            DispatchQueue.main.async { self.openSettings() }
        }
        let callsItem = NSMenuItem(title: String(localized: "Calls…"), action: #selector(AppDelegate.openCallsWindow), keyEquivalent: "l")
        callsItem.target = self
        menu.addItem(callsItem)
        let openItem = NSMenuItem(title: String(localized: "Open the calls folder"), action: #selector(AppDelegate.openCalls), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let settingsItem = NSMenuItem(title: String(localized: "Settings…"), action: #selector(AppDelegate.openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        updateItem.target = self
        menu.addItem(updateItem)
        menu.addItem(NSMenuItem(title: String(localized: "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = menu
        statusItem = item
        timer = everySecond { [weak self] in self?.tick() }
        // After an update (or any rebuild) say which version runs now: the restart itself shows nothing.
        let last = UserDefaults.standard.string(forKey: "lastVersion")
        UserDefaults.standard.set(Settings.version, forKey: "lastVersion")
        if let last, last != Settings.version {
            notify(String(localized: "Shepit updated: \(last) → \(Settings.version)"))
        }
        // Once a minute after launch (the network may not be up at login), then daily; a new version
        // shows in the menu and, once per version, as a notification.
        updater.onNewVersion = { [weak self] n in
            self?.notify(n == 0 ? String(localized: "Homebrew has installed a new Shepit: restart it from the menu")
                                : String(localized: "Shepit update available (\(n) new commits): see the menu"))
        }
        updater.onRelease = { [weak self] v in
            self?.notify(String(localized: "Shepit \(v) is out: run brew upgrade best-username/tap/shepit in Terminal"))
        }
        if Paths.homebrew != nil { startFromHomebrew() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.updater.check()
            self?.updateTimer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in self?.updater.check() }
        }
        refresh()
    }

    /// Installed with Homebrew. After `brew upgrade` this copy is the old version: nothing records
    /// yet, so the new build goes in place now (build.sh refuses if a recording has started). After
    /// `brew uninstall` the pipeline is gone: say so and offer to remove this copy; the calls, the
    /// models and the settings stay.
    private func startFromHomebrew() {
        if !FileManager.default.fileExists(atPath: Paths.pipeline.path) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Shepit was removed from Homebrew")
            alert.informativeText = String(localized: "Calls are recorded but no longer processed. Your calls, models and settings stay. To keep Shepit, run brew install best-username/tap/shepit and shepit-setup; to remove it, move it to the Trash.")
            alert.addButton(withTitle: String(localized: "Move to Trash"))
            alert.addButton(withTitle: String(localized: "Keep"))
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                try? SMAppService.mainApp.unregister()
                NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, _ in NSApp.terminate(nil) }
            }
            return
        }
        updater.check()
        if case .available = updater.state { updater.update() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stop()  // quitting mid-call still saves and processes the recording
    }

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URLComponents(string: string) else { return }
        var query: [String: String] = [:]
        for item in url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let request = query["req"] ?? ""
        switch url.host {
        case "start": start(name: query["name"].flatMap(sanitizeName), request: request, test: false)
        case "test": start(name: "callrec-test", request: request, test: true)
        case "stop": stop()
        case "settings": openSettings()
        case "calls": openCallsWindow()
        default: NSLog("Shepit: unknown URL \(string)")
        }
    }

    @objc func toggle() {
        if recorder == nil { start(name: nil, request: "", test: false) } else { stop() }
    }

    @objc func chooseRecordMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String { recordMode = mode }
        refresh()
    }

    @objc func toggleLogin() {
        Settings.setLoginItem(SMAppService.mainApp.status != .enabled)
        refresh()
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            let view = SettingsView(updater: updater, history: history, models: models) { [weak self] in self?.runPipeline($0) }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Shepit"
            window.styleMask.insert(.resizable)
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Calls with their transcripts and summaries.
    @objc func openCallsWindow() {
        if callsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: CallsView(model: callsModel)))
            window.title = String(localized: "Calls")
            window.styleMask.insert(.resizable)
            window.setContentSize(NSSize(width: 980, height: 640))
            window.setFrameAutosaveName("Calls")
            window.isReleasedWhenClosed = false
            window.center()
            callsWindow = window
        } else {
            callsModel.reload()
        }
        NSApp.activate()
        callsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func openCalls() {
        try? FileManager.default.createDirectory(at: Paths.calls, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Paths.calls)
    }

    /// auto: started by auto mode or after "Record this call?", which the new build does again by itself.
    private func start(name: String?, request: String, test: Bool, auto: Bool = false) {
        if let recorder {
            appendLog(recorder.folder, "ignored: already recording (req=\(request))")
            writeCurrent(recorder.folder, request: request)
            return
        }
        if isBuilding() {
            // Auto and ask modes need no word: the new build sees the call app on the mic and starts or asks.
            NSLog("Shepit: not recording, a new build is replacing this app (req=\(request))")
            if !auto { notify(String(localized: "Not recording: Shepit is restarting for an update. Start again in a few seconds")) }
            return
        }
        let base = test ? FileManager.default.temporaryDirectory : Paths.calls
        guard let folder = try? makeCallFolder(in: base, now: Date(), name: name) else {
            NSLog("Shepit: cannot create a folder in \(base.path)")
            return
        }
        appendLog(folder, test ? "testing: 5 s" : "recording: \(folder.path)")
        let recorder = Recorder(folder: folder)
        recorder.onLost = { [weak self, weak recorder] reason in
            guard let self, let recorder, self.recorder === recorder else { return }
            appendLog(recorder.folder, "error: запис перервано після зміни пристрою: \(reason)")
            self.notify(String(localized: "Recording interrupted. Start it again"))
            self.stop()  // what was recorded so far still gets processed
        }
        do {
            try recorder.start()
        } catch {
            appendLog(folder, "error: start: \(error)")
            writeCurrent(folder, request: request)
            return
        }
        self.recorder = recorder
        testing = test
        silenceChecked = false
        quiet = QuietCall()
        watch.started()
        writeCurrent(folder, request: request)
        if test {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = ["Shepit test"]
                try? say.run()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak recorder] in
                if let recorder, self?.recorder === recorder { self?.stop() }
            }
        }
        refresh()
    }

    private func stop() {
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        watch.stopped()
        try? FileManager.default.removeItem(at: recorder.folder.appendingPathComponent("status"))
        if testing {
            appendLog(recorder.folder, testVerdict(recorder))
        } else {
            appendLog(recorder.folder, "stopped")
            runPipeline(recorder.folder)
        }
        refresh()
    }

    /// PASS when the call channel heard the `say` phrase above -40 dBFS and the mic is not digital silence.
    private func testVerdict(_ recorder: Recorder) -> String {
        var problems: [String] = []
        let call = dbfs(recorder.system.meter.session)
        if call < -40 {
            problems.append(call.isFinite ? String(localized: "the call channel is quiet (\(Int(call)) dBFS)") : String(localized: "the call channel is all zeros"))
        }
        if recorder.mic.meter.session <= 0 { problems.append(String(localized: "the mic channel is all zeros")) }
        return problems.isEmpty
            ? "test: PASS"
            : "test: FAIL: " + String(localized: "\(problems.joined(separator: "; ")) — check the permission and the volume")
    }

    /// `summarize`: a summary asked for in the Calls window, written even when Settings → Summary
    /// writes none after a call. `done` runs on the main queue at the end; without it an open Calls
    /// window is reloaded.
    private func runPipeline(_ folder: URL, summarize: Bool = false, done: (() -> Void)? = nil) {
        let process = Process()
        process.executableURL = Paths.pipeline
        process.arguments = [folder.path]
        process.environment = Settings.pipelineEnvironment(ProcessInfo.processInfo.environment, summarize: summarize)
        let fd = Darwin.open(folder.appendingPathComponent("log.txt").path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        if fd >= 0 {
            let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            process.standardOutput = log
            process.standardError = log
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.callsModel.processing.remove(folder.path)
                self?.refresh()
                if let done { done() } else if self?.callsWindow?.isVisible == true { self?.callsModel.reload() }
            }
        }
        do {
            try process.run()
            callsModel.processing.insert(folder.path)
        } catch {
            appendLog(folder, "error: pipeline: \(error)")
            done?()
        }
        refresh()
    }

    /// A forgotten recording stops by itself and still gets processed. Default 3 h, about three
    /// times the longest call so far; change with `defaults write local.callrecorder maxHours 4`.
    private var maxHours: Double {
        let hours = UserDefaults.standard.double(forKey: "maxHours")
        return hours > 0 ? hours : 3
    }

    private func notify(_ text: String) {
        let osascript = Process()
        osascript.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osascript.arguments = ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"Shepit\"",
                               "-e", "end run", text]
        try? osascript.run()
    }

    private func tick() {
        let onMic = callAppUsingMic()
        if let onMic { callApp = onMic }
        guard let recorder else {
            let site = onMic.flatMap(callSite)
            if watch.feed(callAppOnMic: onMic != nil && site != "", callLoud: false, recording: false) == .start, !asking {
                switch recordMode {
                case "auto":
                    start(name: nil, request: "", test: false, auto: true)
                    if let recorder = self.recorder {
                        appendLog(recorder.folder, "auto-start: \(callApp) тримає мікрофон" + (site.map { ", вкладка \($0)" } ?? ""))
                        notify(String(localized: "Recording started: a call in \(appName(callApp)). Stop it from the menu"))
                    }
                case "ask":
                    // Asked after this tick returns: a modal inside the timer's callback would hold
                    // the timer, and with it the status line and auto-stop of a recording started meanwhile.
                    asking = true
                    let app = callApp
                    DispatchQueue.main.async { [weak self] in self?.askToRecord(app: app, site: site) }
                default: break
                }
            }
            return
        }
        let hours = maxHours
        if Date().timeIntervalSince(recorder.started) >= hours * 3600 {
            let text = String(localized: "auto-stop after \(String(format: "%g", hours)) h")
            appendLog(recorder.folder, "warning: \(text)")
            notify(String(localized: "Recording stopped: \(text)"))
            stop()
            return
        }
        let micPeak = recorder.mic.meter.takeSecondPeak()
        let callPeak = recorder.system.meter.takeSecondPeak()
        if !testing, !silenceChecked, Date().timeIntervalSince(recorder.started) >= 30 {
            silenceChecked = true
            let silent = silentChannels(mic: recorder.mic.meter.session, call: recorder.system.meter.session)
            if !silent.isEmpty {
                let what = silent.joined(separator: String(localized: " and "))
                appendLog(recorder.folder, "warning: \(what): лише нулі за перші 30 с, схоже, немає дозволу macOS")
                notify(String(localized: "Not recording \(what). If the call is on, check Shepit's permissions in Privacy & Security, then call --test"))
            }
        }
        if quiet.feed(callPeak, at: Date().timeIntervalSince(recorder.started)) {
            let text = String(localized: "the call is silent for \(Int(QuietCall.window / 60)) min")
            appendLog(recorder.folder, "warning: автостоп: \(text)")
            notify(String(localized: "Recording stopped: \(text)"))
            // the pipeline keeps the call up to the last sound + 30 s and drops the quiet tail
            try? "\(Int(quiet.lastLoud) + 30)\n".write(to: recorder.folder.appendingPathComponent("keep-seconds"),
                                                      atomically: true, encoding: .utf8)
            stop()
            return
        }
        let wasReleased = watch.micReleased
        if !testing, watch.feed(callAppOnMic: onMic != nil, callLoud: dbfs(callPeak) > -40, recording: true) == .stop {
            appendLog(recorder.folder, "auto-stop: \(CallWatch.stopAfter) с тиші після того, як \(callApp) відпустив мікрофон")
            notify(String(localized: "The call has ended. Recording stopped"))
            stop()
            return
        }
        if watch.micReleased != wasReleased {
            appendLog(recorder.folder, watch.micReleased
                ? "auto-stop: \(callApp) відпустив мікрофон; зупиню після \(CallWatch.stopAfter) с тиші"
                : "auto-stop: скасовано, \(callApp) знову тримає мікрофон")
        }
        let countdown = !watch.micReleased ? "" : watch.stopsIn.map { String(localized: " · stop in \($0) s") } ?? String(localized: " · waiting for silence to stop")
        let mic = bar(micPeak)
        let call = bar(callPeak)
        let s = Int(Date().timeIntervalSince(recorder.started))
        let clock = String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        levelsItem.title = String(localized: "mic \(mic) · call \(call)\(countdown)")
        try? String(localized: "● recording \(clock)   mic \(mic)   call \(call)\(countdown)")
            .write(to: recorder.folder.appendingPathComponent("status"), atomically: true, encoding: .utf8)
        refresh()
    }

    /// Record mode "ask": a call app holds the mic, "Record this call?". Nothing is recorded before
    /// Record. The window closes by itself after 2 min, when that app lets the mic go or when a
    /// recording starts from the menu; then, as after Don't record, there is no new question until
    /// the call app lets the mic go.
    private func askToRecord(app: String, site: String?) {
        defer { asking = false }
        let alert = NSAlert()
        alert.messageText = String(localized: "Record this call?")
        alert.informativeText = String(localized: "\(appName(app)) is using the microphone. Record the call?")
        alert.addButton(withTitle: String(localized: "Record"))
        alert.addButton(withTitle: String(localized: "Don't record"))
        alert.window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        let asked = Date()
        let giveUp = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            if self?.recorder != nil || !callAppsUsingMic().contains(app) || Date().timeIntervalSince(asked) > 120 {
                NSApp.abortModal()
            }
        }
        RunLoop.main.add(giveUp, forMode: .modalPanel)
        let answer = alert.runModal()
        giveUp.invalidate()
        if recorder != nil { return }
        guard answer == .alertFirstButtonReturn else {
            // closed because this app let the mic go: another call app still on it gets its own question
            guard callAppsUsingMic().contains(app) else { return }
            watch.stopped()  // holding the mic: wait for the call app to let it go before asking again
            return
        }
        start(name: nil, request: "", test: false, auto: true)
        guard let recorder else { return }
        appendLog(recorder.folder, "auto-start: \(app) тримає мікрофон" + (site.map { ", вкладка \($0)" } ?? "") + "; запис підтверджено")
    }

    /// For a browser on the mic: the host of an open call tab, or "" when there is none (ChatGPT voice
    /// and the like) or the browser cannot be asked. nil for a call app that is not a browser.
    private func callSite(_ bundleID: String) -> String? {
        guard let browser = browsers.first(where: { bundleID.hasPrefix($0.key) })?.value else { return nil }
        if tabCheck.bundle == bundleID, Date().timeIntervalSince(tabCheck.at) < 5 { return tabCheck.site ?? "" }
        var site: String?
        // "tell application" would launch a browser that is not running (WebKit.GPU is not only Safari's)
        if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == browser.bundle }) {
            let tabs = browserTabURLs(browser.name)
            site = tabs.urls?.first(where: isCallURL).flatMap { URLComponents(string: $0)?.host }
            if tabs.error == -1743, !askedForAutomation {
                askedForAutomation = true
                notify(String(localized: "Auto-record from \(browser.name) is off: allow Shepit to control \(browser.name) in System Settings → Privacy & Security → Automation"))
            }
        }
        tabCheck = (bundleID, Date(), site)
        return site ?? ""
    }

    /// "Google Chrome" for com.google.Chrome.helper: the app that owns the helper process.
    private func appName(_ bundleID: String) -> String {
        let id = bundleID.hasSuffix(".helper") ? String(bundleID.dropLast(7)) : bundleID
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    @objc func openUpdate() {
        UserDefaults.standard.set("about", forKey: "settingsTab")
        openSettings()
    }

    /// The settings window can change what the menu shows.
    func menuWillOpen(_ menu: NSMenu) {
        updater.recheckKeg()
        refresh()
    }

    /// The settings window, back from Terminal.
    func applicationDidBecomeActive(_ notification: Notification) { updater.recheckKeg() }

    private func refresh() {
        if updater.recording != (recorder != nil) { updater.recording = recorder != nil }
        if case .available(let n) = updater.state {
            updateItem.title = n == 0 ? String(localized: "Restart Shepit with the new version…")
                                      : String(localized: "Shepit update available (\(n) new commits)…")
            updateItem.isHidden = false
        } else if case .released(let v) = updater.state {
            updateItem.title = String(localized: "Shepit \(v) is out…")
            updateItem.isHidden = false
        } else {
            updateItem.isHidden = true
        }
        let mode = recordMode
        modeItem.submenu?.items.forEach { $0.state = $0.representedObject as? String == mode ? .on : .off }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        guard let button = statusItem?.button else { return }
        if let recorder {
            let s = Int(Date().timeIntervalSince(recorder.started))
            button.image = nil
            button.title = String(format: "● %d:%02d", s / 60, s % 60)
            toggleItem.title = String(localized: "Stop recording")
            levelsItem.isHidden = false
        } else {
            button.title = ""
            button.image = NSImage(systemSymbolName: !callsModel.processing.isEmpty ? "hourglass" : "mic",
                                   accessibilityDescription: "Shepit")
            toggleItem.title = String(localized: "Start recording")
            levelsItem.isHidden = true
        }
    }
}

if CommandLine.arguments.contains("--selftest") {
    runSelftest()
    exit(0)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
