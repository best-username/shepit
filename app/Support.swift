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

/// Channels still at digital zero: a missing macOS permission records zeros instead of failing
/// (the system-audio tap, the mic). Checked once, 30 s into a recording; a real call channel is
/// near-zero noise, not exact zeros, once anyone has spoken.
func silentChannels(mic: Float, call: Float) -> [String] {
    (mic <= 0 ? [String(localized: "the mic")] : []) + (call <= 0 ? [String(localized: "the call audio")] : [])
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
    "net.whatsapp.WhatsApp", "com.hnc.Discord", "com.cisco.webexmeetingsapp",
]

/// A mic in a browser is a call only with a call open in a tab: ChatGPT voice, dictation and the
/// like take the mic too. Prefix of the process on the mic → the browser to ask for its tabs.
let browsers = [
    "com.google.Chrome": (name: "Google Chrome", bundle: "com.google.Chrome"),
    "com.apple.WebKit.GPU": (name: "Safari", bundle: "com.apple.Safari"),
]

/// A Meet meeting (not its start page), Teams on the web, Zoom's web client.
func isCallURL(_ string: String) -> Bool {
    guard let url = URLComponents(string: string), let host = url.host?.lowercased() else { return false }
    switch host {
    case "meet.google.com": return url.path.range(of: #"^/[a-z]{3}-[a-z]{4}-[a-z]{3}"#, options: .regularExpression) != nil
    case "teams.microsoft.com", "teams.live.com": return true
    default: return (host == "zoom.us" || host.hasSuffix(".zoom.us")) && url.path.contains("/wc/")
    }
}

/// URLs of a running browser's open tabs; nil with the AppleScript error number when it refuses
/// (-1743: Shepit is not allowed to control it, System Settings → Privacy & Security → Automation).
func browserTabURLs(_ name: String) -> (urls: [String]?, error: Int) {
    let source = """
        tell application "\(name)"
            set out to {}
            repeat with w in windows
                repeat with t in tabs of w
                    try
                        set end of out to (URL of t as text)
                    end try
                end repeat
            end repeat
            return out
        end tell
        """
    var error: NSDictionary?
    guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil else {
        return (nil, error?[NSAppleScript.errorNumber] as? Int ?? 0)
    }
    return ((0..<result.numberOfItems).compactMap { result.atIndex($0 + 1)?.stringValue }, 0)
}

/// Bundle id of a call app that is taking microphone input right now, or nil.
func callAppUsingMic() -> String? { callAppsUsingMic().first }

/// Bundle ids of every call app taking microphone input right now. Core Audio's process list
/// (macOS 14+) needs no permission.
func callAppsUsingMic() -> [String] {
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
    var apps: [String] = []
    for id in ids {
        var running = address(kAudioProcessPropertyIsRunningInput)
        var value: UInt32 = 0
        var valueSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &running, 0, nil, &valueSize, &value) == noErr, value != 0 else { continue }
        var bundle = address(kAudioProcessPropertyBundleID)
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &bundle, 0, nil, &nameSize, &name) == noErr,
              let id = name?.takeRetainedValue() as String? else { continue }
        if callAppPrefixes.contains(where: { id.hasPrefix($0) }) { apps.append(id) }
    }
    return apps
}

/// Decides, once a second, when a call app's microphone use starts or ends a recording.
/// Start: a call app has held the mic for 5 s in a row (a quick mic check does not count).
/// Stop: the call app that was seen during this recording has let the mic go for 30 s AND the
/// call channel was silent all that time, so a muted mic in a live call never stops anything.
/// After a manual stop mid-call, no new start until the call app lets the mic go.
struct CallWatch {
    static let startAfter = 5, stopAfter = 30
    private var holding = 0
    private var released = 0
    private var seenInRecording = false
    private var waitForRelease = false

    enum Action: Equatable { case none, start, stop }

    mutating func feed(callAppOnMic: Bool, callLoud: Bool, recording: Bool) -> Action {
        holding = callAppOnMic ? holding + 1 : 0
        if !callAppOnMic { waitForRelease = false }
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

    /// The recording ended; if the call app still holds the mic, wait for it to let go.
    mutating func stopped() {
        waitForRelease = holding > 0
        holding = 0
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
