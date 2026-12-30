import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// Locations shared with `call` and `process-call.sh`. build.sh writes the repo folder into
/// Info.plist (CallRecorderRepo), so the clone can live anywhere.
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var calls: URL { Settings.callsDir() }  // chosen in the settings window
    static var current: URL { calls.appendingPathComponent(".current") }
    static var building: URL { calls.appendingPathComponent(".building") }  // build.sh, see isBuilding
    static let repo = (Bundle.main.object(forInfoDictionaryKey: "CallRecorderRepo") as? String)
        .map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)  // a swiftc check build
    static let pipeline = repo.appendingPathComponent("process-call.sh")
    /// Installed with Homebrew: its stable prefix (build.sh writes ShepitHomebrew, e.g. /opt/homebrew/opt/shepit),
    /// whose Shepit.app is the newest build and whose libexec is the repo. Nil for a git clone.
    static let homebrew = (Bundle.main.object(forInfoDictionaryKey: "ShepitHomebrew") as? String).map { URL(fileURLWithPath: $0) }
    static var models: URL { models(homebrew: homebrew != nil, repo: repo) }

    /// Downloaded models: in the clone for a git install; for Homebrew outside its versioned folders,
    /// so an upgrade or a reinstall downloads nothing again.
    static func models(homebrew: Bool, repo: URL, home: URL = home) -> URL {
        homebrew ? home.appendingPathComponent("Library/Application Support/Shepit/models") : repo.appendingPathComponent("models")
    }
}

/// A call name from a URL made safe for a folder name: lowercase letters (any script), digits
/// and single dashes, at most 40 characters. Dots and slashes become dashes, so "../x" can
/// never leave ~/Calls. Returns nil when nothing usable is left.
func sanitizeName(_ raw: String) -> String? {
    var out = ""
    for ch in raw.lowercased() {
        if ch.isLetter || ch.isNumber {
            out.append(ch)
        } else if !out.isEmpty && !out.hasSuffix("-") {
            out.append("-")
        }
    }
    let name = String(out.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return name.isEmpty ? nil : name
}

/// Creates <base>/YYYY-MM-DD-HHMM[-name], adding -2, -3, ... while that folder exists.
func makeCallFolder(in base: URL, now: Date, name: String?) throws -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmm"
    let stem = formatter.string(from: now) + (name.map { "-" + $0 } ?? "")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    var index = 1
    while true {
        let url = base.appendingPathComponent(index == 1 ? stem : "\(stem)-\(index)")
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        index += 1
    }
}

/// Appends "[HH:mm:ss] message" to <folder>/log.txt, the file `call` follows.
func appendLog(_ folder: URL, _ message: String) {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    let data = Data("[\(formatter.string(from: Date()))] \(message)\n".utf8)
    let url = folder.appendingPathComponent("log.txt")
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    } else {
        try? data.write(to: url)
    }
}

/// Answers `call`: line 1 is the folder, line 2 the request id it sent (empty from the menu).
func writeCurrent(_ folder: URL, request: String) {
    try? FileManager.default.createDirectory(at: Paths.calls, withIntermediateDirectories: true)
    try? "\(folder.path)\n\(request)\n".write(to: Paths.current, atomically: true, encoding: .utf8)
}

/// build.sh is about to quit this app for a new build: it creates `<calls>/.building` before its
/// last recording check and deletes it once the old app is gone. A recording started then would be
/// killed, so none starts. Older than a minute, the file is a leftover of a killed build.
func isBuilding(_ marker: URL = Paths.building, now: Date = Date()) -> Bool {
    guard let made = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date
    else { return false }
    return now.timeIntervalSince(made) < 60
}

/// Peak meter fed from an audio thread and read by the UI timer once a second.
final class Meter {
    private let lock = NSLock()
    private var secondPeak: Float = 0
    private var sessionPeak: Float = 0

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let interleaved = buffer.format.isInterleaved
        let channels = interleaved ? 1 : Int(buffer.format.channelCount)
        let samples = Int(buffer.frameLength) * (interleaved ? Int(buffer.format.channelCount) : 1)
        var peak: Float = 0
        for c in 0..<channels {
            for i in 0..<samples { peak = max(peak, abs(data[c][i])) }
        }
        lock.lock()
        secondPeak = max(secondPeak, peak)
        sessionPeak = max(sessionPeak, peak)
        lock.unlock()
    }

    /// Peak since the previous call, 0...1.
    func takeSecondPeak() -> Float {
        lock.lock()
        defer { lock.unlock() }
        let peak = secondPeak
        secondPeak = 0
        return peak
    }

    /// Highest peak since this meter was created.
    var session: Float {
        lock.lock()
        defer { lock.unlock() }
        return sessionPeak
    }
}

/// The once-a-second UI timer, in the common modes: a scheduledTimer runs in the default mode
/// only, so the levels row, the status file and the auto-stop froze while the menu was open.
func everySecond(_ block: @escaping () -> Void) -> Timer {
    let timer = Timer(timeInterval: 1, repeats: true) { _ in block() }
    RunLoop.main.add(timer, forMode: .common)
    return timer
}

/// The System Audio Recording permission: 0 on, 1 off, 2 not asked yet; nil when macOS does not say.
/// It has no public API (the mic has one), so this asks the private TCCAccessPreflight; it never prompts.
func systemAudioPermission() -> Int? {
    guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW),
          let symbol = dlsym(tcc, "TCCAccessPreflight") else { return nil }
    let preflight = unsafeBitCast(symbol, to: (@convention(c) (CFString, CFDictionary?) -> Int32).self)
    return Int(preflight("kTCCServiceAudioCapture" as CFString, nil))
}

/// Channels still at digital zero: a missing macOS permission records zeros instead of failing
/// (the system-audio tap, the mic). Checked once, 30 s into a recording. The call channel is also
/// exact zeros until someone speaks, so with its permission on (0) it is not reported.
func silentChannels(mic: Float, call: Float, callPermission: Int?) -> [String] {
    (mic <= 0 ? [String(localized: "the mic")] : [])
        + (call <= 0 && callPermission != 0 ? [String(localized: "the call audio")] : [])
}

func dbfs(_ peak: Float) -> Float { peak > 0 ? 20 * log10(peak) : -.infinity }

/// Says when a call has gone quiet: the call channel was heard (≥ 60 loud seconds in all, so an
/// in-person lecture on the mic alone never qualifies) and fewer than 20 of the last 15 minutes
/// were loud. In past calls the others were never silent for more than 5 min. A 1–2 s
/// notification ping does not keep a forgotten recording alive.
struct QuietCall {
    /// Set in the settings window (Розширене); 15 min by default.
    static var window: TimeInterval {
        let minutes = UserDefaults.standard.integer(forKey: "quietMinutes")
        return TimeInterval(minutes > 0 ? minutes : 15) * 60
    }
    private var loud: [TimeInterval] = []
    private var total = 0
    /// The last second the call channel was loud: after an auto-stop the pipeline keeps the
    /// recording up to here + 30 s and drops the quiet tail.
    private(set) var lastLoud: TimeInterval = 0

    /// One call per second: the call channel's peak and the seconds since the recording started.
    mutating func feed(_ peak: Float, at t: TimeInterval) -> Bool {
        if dbfs(peak) > -40 {
            loud.append(t)
            total += 1
            lastLoud = t
        }
        loud.removeAll { t - $0 >= Self.window }
        return total >= 60 && loud.count < 20
    }
}

/// Keeps a captured stream continuous. When a buffer starts later than the previous one ended
/// (the system dropped audio), the gap goes into the file as silence, so the mic and call
/// tracks stay aligned in time instead of drifting apart by 0.2–0.3 s per dropout.
struct GapFill {
    private var next: Float64?
    private(set) var gaps = 0
    private(set) var filled = 0

    /// Frames of silence to write before a buffer of `frames` frames that starts at `sampleTime`.
    mutating func silence(before sampleTime: Float64, frames: Int, rate: Double) -> Int {
        defer { next = sampleTime + Float64(frames) }
        guard let next else { return 0 }
        let gap = sampleTime - next
        // under 5 ms is clock jitter; over 4 h is a clock reset, not lost audio
        guard gap >= rate * 0.005, gap <= rate * 4 * 3600 else { return 0 }
        gaps += 1
        filled += Int(gap.rounded())
        return Int(gap.rounded())
    }

    func report(_ name: String, rate: Double) -> String {
        "\(name): \(gaps) gaps filled, \(Int(Double(filled) / rate * 1000)) ms"
    }
}

/// Writes `frames` frames of silence in `format`, one second at a time.
func writeSilence(_ file: AVAudioFile, format: AVAudioFormat, frames: Int) {
    let chunk = AVAudioFrameCount(format.sampleRate)
    guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
    let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    var left = frames
    while left > 0 {
        buffer.frameLength = min(chunk, AVAudioFrameCount(left))
        for b in list { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
        try? file.write(from: buffer)
        left -= Int(buffer.frameLength)
    }
}

/// Apps whose microphone use means a call. Browsers count because Meet runs in one; the audio
/// runs in a helper process (com.google.Chrome.helper), hence prefixes.
let callAppPrefixes = [
    "com.google.Chrome", "com.apple.WebKit.GPU", "us.zoom.xos", "com.microsoft.teams",
    "com.tinyspeck.slackmacgap", "com.apple.FaceTime", "com.tdesktop.Telegram", "ru.keepcoder.Telegram",
    "net.whatsapp.WhatsApp", "com.hnc.Discord", "com.cisco.webexmeetingsapp", "com.microsoft.edgemac",
]

/// A mic in a browser is a call only with a call open in a tab: ChatGPT voice, dictation and the
/// like take the mic too. `prefix`: the process on the mic (Chrome's audio runs in
/// com.google.Chrome.helper, Safari's in WebKit.GPU); `bundle`: the browser asked for its tabs;
/// `tab` and `url`: the Apple Event codes of a tab and its URL in that browser's scripting dictionary.
/// In the order of the settings window.
typealias Browser = (prefix: String, name: String, bundle: String, tab: String, url: String)
let browsers: [Browser] = [
    (prefix: "com.google.Chrome", name: "Google Chrome", bundle: "com.google.Chrome", tab: "CrTb", url: "URL "),
    (prefix: "com.microsoft.edgemac", name: "Microsoft Edge", bundle: "com.microsoft.edgemac", tab: "CrTb", url: "URL "),
    (prefix: "com.apple.WebKit.GPU", name: "Safari", bundle: "com.apple.Safari", tab: "bTab", url: "pURL"),
]

func browser(onMic bundle: String) -> Browser? { browsers.first { bundle.hasPrefix($0.prefix) } }

/// May Shepit send Apple Events to this app: 0 yes, -1743 denied, -1744 not asked yet, -600 not running.
/// `askUser` shows macOS's dialog when not asked yet and waits for the answer, so never on the main
/// thread; the timer never asks (a dialog inside a 2-s tab check closed by itself and came back every 5 s).
func automationPermission(_ bundle: String, askUser: Bool = false) -> Int {
    let target = NSAppleEventDescriptor(bundleIdentifier: bundle)
    return withExtendedLifetime(target) {
        Int(AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, askUser))
    }
}

/// What a tab check does with a browser on the mic. `off`: the browsers unticked in the settings
/// (UserDefaults browsersOff); the others are read once macOS lets Shepit control them.
/// `hint`: tell the user once that it needs the permission (not when they turned it off).
func browserCheck(_ bundle: String, off: [String], permission: Int) -> (ask: Bool, hint: Bool) {
    let on = !off.contains(bundle)
    return (on && permission == 0, on && (permission == -1743 || permission == -1744))
}

/// The browsers unticked in the settings (UserDefaults browsersOff). Only those are stored, so a
/// browser that is not running keeps its tick.
func browsersOff(_ defaults: UserDefaults = .standard) -> [String] { defaults.stringArray(forKey: "browsersOff") ?? [] }

func setBrowser(_ bundle: String, on: Bool, in defaults: UserDefaults = .standard) {
    var off = Set(browsersOff(defaults))
    if on { off.remove(bundle) } else { off.insert(bundle) }
    defaults.set(off.sorted(), forKey: "browsersOff")
}

/// A tab check of one browser process: when it was last asked, when the last check that got an answer
/// was asked (`at`), and the call tab in that answer.
typealias TabCheck = (asked: Date, at: Date, site: String?)

/// No answer (a busy browser) keeps the one before with its age: one missed check in the middle of a
/// call must not look like its end, or a recording stopped by hand would start again.
func tabCheck(after known: TabCheck?, asked: Date, urls: [String]?) -> TabCheck {
    urls == nil ? (asked, known?.at ?? .distantPast, known?.site) : (asked, asked, callHost(urls))
}

/// Whether a browser on the mic may be in a call Shepit does not see yet: its tabs are being read, or the
/// last check got no answer. Not for one turned off in the settings.
func tabsUnknown(_ bundle: String, off: [String], checking: Bool, last: TabCheck?) -> Bool {
    !off.contains(bundle) && (checking || last.map { $0.at != $0.asked } ?? true)
}

/// The call site of a browser on the mic from its last tab check: "" when unticked (at once, whatever
/// a check found before), when not checked in the last 15 s (renewed every 5 s, plus a slow check: a
/// morning Meet must not make afternoon dictation a call) or with no call tab.
func cachedSite(_ bundle: String, off: [String], last: TabCheck?, now: Date) -> String {
    guard !off.contains(bundle), let last, now.timeIntervalSince(last.at) < 15 else { return "" }
    return last.site ?? ""
}

/// The host of the first call tab, nil for none.
func callHost(_ urls: [String]?) -> String? {
    urls?.first(where: isCallURL).flatMap { URLComponents(string: $0)?.host }
}

/// The call apps of one tick that are in a call; `site` is nil for an app that is not a browser,
/// "" for a browser with no call tab (or not asked), which is dropped.
func appsInCall(_ holders: [MicHolder], site: (MicHolder) -> String?) -> [(bundle: String, site: String?)] {
    holders.compactMap { holder in
        let s = site(holder)
        return s == "" ? nil : (holder.bundle, s)
    }
}

/// The app whose mic release stops this recording: an app in a call, kept while it is on the mic or no
/// other app is in a call (Zoom ends, a Meet starts: the recording goes on with the Meet). "" for a
/// recording started by hand until an app in a call shows up: a browser without a call tab is never
/// followed, or dictation in it would end a lecture. The price: a call Shepit does not see (another site,
/// a browser not allowed), recorded by hand, ends by the long silence (QuietCall).
func recordingApp(_ current: String, calls: [(bundle: String, site: String?)], holders: [MicHolder]) -> String {
    if !current.isEmpty, calls.isEmpty || holders.contains(where: { $0.bundle == current }) { return current }
    return calls.first?.bundle ?? current
}

/// A Meet meeting (not its start page), Teams on the web, Zoom's web client.
func isCallURL(_ string: String) -> Bool {
    guard let url = URLComponents(string: string), let host = url.host?.lowercased() else { return false }
    switch host {
    case "meet.google.com": return url.path.range(of: #"^/[a-z]{3}-[a-z]{4}-[a-z]{3}"#, options: .regularExpression) != nil
    case "teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com": return true
    default: return (host == "zoom.us" || host.hasSuffix(".zoom.us")) && url.path.contains("/wc/")
    }
}

/// A call app on the microphone: its bundle id and the process that takes the input.
struct MicHolder: Equatable {
    let bundle: String
    let pid: pid_t
}

/// The browser instances to ask for tabs: the one that owns the process on the mic (Chrome's audio
/// helper is a child of its browser), else all of them (Safari's WebKit.GPU belongs to launchd).
/// A call tab in another instance does not make dictation in this one a call.
func instancesToAsk(_ instances: [pid_t], micProcess: pid_t?, parent: (pid_t) -> pid_t?) -> [pid_t] {
    var pid = micProcess
    for _ in 0..<4 {
        guard let current = pid else { break }
        if instances.contains(current) { return [current] }
        pid = parent(current)
    }
    return instances
}

/// The answers of the instances asked, joined: every URL of those that answered; nil with an error
/// number, -1743 (not allowed) before any other, when one did not and the rest show no call (it may
/// be in the one that is silent); nil and 0 when none is running.
func joinTabURLs(_ answers: [(urls: [String]?, error: Int)]) -> (urls: [String]?, error: Int) {
    let answered = answers.compactMap(\.urls)
    let errors = answers.map(\.error).filter { $0 != 0 }
    let urls = answered.flatMap { $0 }
    if answered.isEmpty || (!errors.isEmpty && callHost(urls) == nil) { return (nil, errors.contains(-1743) ? -1743 : errors.last ?? 0) }
    return (urls, 0)
}

/// The texts in an Apple Event reply: one text, or those in nested lists (tabs within windows).
func eventStrings(_ d: NSAppleEventDescriptor) -> [String] {
    if d.descriptorType == typeAEList { return (0..<d.numberOfItems).flatMap { d.atIndex($0 + 1).map(eventStrings) ?? [] } }
    return d.descriptorType == typeUnicodeText || d.descriptorType == typeUTF8Text ? [d.stringValue].compactMap { $0 } : []
}

func parentPID(_ pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_eproc.e_ppid > 1 else { return nil }
    return info.kp_eproc.e_ppid
}

/// "URL of every tab of every window" in the browser's terms, the object of the get-data event.
func tabURLsSpecifier(_ browser: Browser) -> NSAppleEventDescriptor {
    func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
    func specifier(_ kind: String, form: Int, _ data: NSAppleEventDescriptor,
                   _ container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(kind)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return record.coerce(toDescriptorType: typeObjectSpecifier)!
    }
    func every(_ kind: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        var all = code("all ")
        return specifier(kind, form: formAbsolutePosition,
                         NSAppleEventDescriptor(descriptorType: typeAbsoluteOrdinal, bytes: &all, length: 4)!, container)
    }
    return specifier("prop", form: formPropertyID, NSAppleEventDescriptor(typeCode: code(browser.url)),
                     every(browser.tab, of: every("cwin", of: .null())))
}

/// URLs of the open tabs of a browser, from the instance that holds the mic (see instancesToAsk).
/// Each instance gets its own Apple Event, addressed by process id: a script that names the app
/// reaches one instance only (JXA's Application(pid) too), and a second Chrome (Playwright's, with
/// no windows) hid the call tab in the first one. Waits up to 2 s per instance: off the main thread.
/// Ask automationPermission first; should the grant be gone by now, the event fails instead of
/// showing macOS's dialog (kAEDoNotPromptForUserConsent).
func browserTabURLs(_ browser: Browser, micProcess: pid_t?) -> (urls: [String]?, error: Int) {
    let urls = tabURLsSpecifier(browser)
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundle).map(\.processIdentifier)
    return joinTabURLs(instancesToAsk(instances, micProcess: micProcess, parent: parentPID).map { pid in
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                           targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(urls, forKeyword: keyDirectObject)
        do {
            let noDialog = NSAppleEventDescriptor.SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))
            let reply = try event.sendEvent(options: [.waitForReply, noDialog], timeout: 2)
            let failed = Int(reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0)
            return failed != 0 ? (nil, failed) : (reply.paramDescriptor(forKeyword: keyDirectObject).map(eventStrings) ?? [], 0)
        } catch {
            return (nil, (error as NSError).code)
        }
    })
}

/// Every call app taking microphone input right now. Core Audio's process list (macOS 14+) needs
/// no permission.
func callAppsUsingMic() -> [MicHolder] {
    func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
    let system = AudioObjectID(kAudioObjectSystemObject)
    var list = address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &ids) == noErr else { return [] }
    var apps: [MicHolder] = []
    for id in ids {
        var running = address(kAudioProcessPropertyIsRunningInput)
        var value: UInt32 = 0
        var valueSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &running, 0, nil, &valueSize, &value) == noErr, value != 0 else { continue }
        var bundle = address(kAudioProcessPropertyBundleID)
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &bundle, 0, nil, &nameSize, &name) == noErr,
              let bundleID = name?.takeRetainedValue() as String?,
              callAppPrefixes.contains(where: { bundleID.hasPrefix($0) }) else { continue }
        var pidAddress = address(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var pidSize = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(id, &pidAddress, 0, nil, &pidSize, &pid) == noErr else { continue }
        apps.append(MicHolder(bundle: bundleID, pid: pid))
    }
    return apps
}

/// Decides, once a second, when a call app's microphone use starts or ends a recording.
/// Start: a call app has held the mic for 5 s in a row (a quick mic check does not count).
/// Stop: the call app that was seen during this recording has let the mic go for 30 s AND the
/// call channel was silent all that time, so a muted mic in a live call never stops anything.
/// After a manual stop mid-call, no new start until the call app lets the mic go; `pending` (a browser
/// on the mic whose tabs are not known, see tabsUnknown) is not that yet.
struct CallWatch {
    static let startAfter = 5, stopAfter = 30
    private var holding = 0
    private var released = 0
    private var seenInRecording = false
    private var waitForRelease = false

    enum Action: Equatable { case none, start, stop }

    mutating func feed(callAppOnMic: Bool, callLoud: Bool, recording: Bool, pending: Bool = false) -> Action {
        holding = callAppOnMic ? holding + 1 : 0
        if !callAppOnMic && !pending { waitForRelease = false }
        if recording {
            if callAppOnMic { seenInRecording = true }
            released = callAppOnMic || callLoud ? 0 : released + 1
            return seenInRecording && released >= Self.stopAfter ? .stop : .none
        }
        return !waitForRelease && holding >= Self.startAfter ? .start : .none
    }

    /// The call app has let go of the mic during this recording: the auto-stop is armed.
    var micReleased: Bool { seenInRecording && holding == 0 }
    /// Seconds left before the auto-stop; nil while the mic is held or the call is still heard.
    var stopsIn: Int? { micReleased && released > 0 ? Self.stopAfter - released : nil }

    /// A new recording begins (by hand or automatically).
    mutating func started() {
        seenInRecording = false
        released = 0
    }

    /// The recording ended: wait for a free mic, which the next tick may see. Not after the auto-stop, that
    /// call is over. Not by `holding`: it is of the recording's app only, another's tabs may be unknown.
    mutating func stopped() {
        waitForRelease = !(seenInRecording && released >= Self.stopAfter)
        holding = 0
        released = 0  // a declined question comes here too, with no recording before it
    }
}

/// One character per level: "·" for digital silence, then ▁…█ across -60…0 dBFS.
func bar(_ peak: Float) -> String {
    guard peak > 0 else { return "·" }
    let bars = Array("▁▂▃▄▅▆▇█")
    let position = (dbfs(peak) + 60) / 60 * Float(bars.count - 1)
    return String(bars[min(max(Int(position.rounded()), 0), bars.count - 1)])
}

/// A 16-bit PCM file (type from the extension, .caf here) that accepts float buffers in `format`.
func makeWriter(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: format.sampleRate,
        AVNumberOfChannelsKey: format.channelCount,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                           interleaved: format.isInterleaved)
}

struct AudioError: Error, CustomStringConvertible {
    let description: String
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw AudioError(description: "\(what): OSStatus \(status)") }
}

/// An input device for the settings picker; the UID survives reconnects, the numeric id does not.
struct InputDevice: Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// Devices with input channels: built-in mic, AirPods, USB mics, aggregate devices.
func inputDevices() -> [InputDevice] {
    func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
    var a = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
        var streams = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0,
              let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
        return InputDevice(id: id, uid: uid, name: name)
    }
}
