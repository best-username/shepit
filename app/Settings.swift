import AppKit
import AVFoundation
import CryptoKit
import Security
import ServiceManagement
import SwiftUI

/// What the settings window stores (UserDefaults of local.callrecorder) and how the pipeline gets it.
enum Settings {
    static let defaultAPIURL = "https://api.openai.com/v1"

    static func callsDir(_ defaults: UserDefaults = .standard) -> URL {
        defaults.string(forKey: "callsDir").map { URL(fileURLWithPath: $0) }
            ?? Paths.home.appendingPathComponent("Calls")
    }

    /// When a call app takes the mic: "auto" records by itself, "ask" asks "Record this call?" first,
    /// "off" does nothing. Before this setting there was only the autoStart switch: off stays off.
    static func recordMode(_ defaults: UserDefaults = .standard) -> String {
        if let mode = defaults.string(forKey: "recordMode"), ["auto", "ask", "off"].contains(mode) { return mode }
        return defaults.object(forKey: "autoStart") as? Bool == false ? "off" : "auto"
    }

    /// Until the user picks, the call language is detected: the macOS language is the UI's, not
    /// the calls' (a Ukrainian call on an English Mac must not be forced to English).
    static let defaultLanguage = "auto"

    /// process-call.sh reads these; run by hand it falls back to ~/Calls, auto, Claude Code.
    /// After a call the summary is written unless `summaryAuto` is off (then only on request:
    /// `summarize`, from the Calls window, and no tokens are spent on the other calls).
    static func pipelineEnvironment(_ base: [String: String], _ defaults: UserDefaults = .standard,
                                    summarize: Bool = false,
                                    apiKey: () -> String? = Keychain.read) -> [String: String] {
        var env = base
        env["PATH"] = "/opt/homebrew/bin:\(Paths.home.path)/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["CALLS_DIR"] = callsDir(defaults).path
        env["CALLREC_LANG"] = defaults.string(forKey: "language") ?? defaultLanguage
        env["CALLREC_MODEL"] = WhisperModel.selected(defaults).path.path
        env["CALLREC_MODELS"] = Paths.models.path
        env["CALLREC_DIARIZE"] = defaults.bool(forKey: "diarize") ? "on" : "off"  // off by default
        let summary = defaults.string(forKey: "summary") ?? defaultSummary()
        // The settings find the CLIs (also inside the ChatGPT app); the pipeline uses the same ones.
        if let claude = cliPath("claude") { env["CLAUDE_BIN"] = claude }
        if let codex = cliPath("codex") { env["CODEX_BIN"] = codex }
        env["CALLREC_SUMMARY"] = summarize || defaults.object(forKey: "summaryAuto") as? Bool ?? true ? summary : "none"
        if summary == "claude" {
            env["CALLREC_SUMMARY_MODEL"] = defaults.string(forKey: "summaryModel") ?? "sonnet"
            env["CALLREC_SUMMARY_EFFORT"] = defaults.string(forKey: "summaryEffort") ?? "high"
        }
        if summary == "codex", let model = defaults.string(forKey: "codexModel"), !model.isEmpty {
            env["CALLREC_CODEX_MODEL"] = model  // unset: Codex's own default model
        }
        if summary == "api" && env["CALLREC_SUMMARY"] == "api" {  // the Keychain is touched only when the API is used
            env["CALLREC_API_URL"] = defaults.string(forKey: "apiURL") ?? defaultAPIURL
            env["CALLREC_API_MODEL"] = defaults.string(forKey: "apiModel") ?? ""
            if let key = apiKey(), !key.isEmpty { env["CALLREC_API_KEY"] = key }
        }
        return env
    }

    /// The Claude Code or Codex CLI (`claude`, `codex`); Codex also inside the ChatGPT or Codex app.
    static func cliPath(_ name: String) -> String? {
        ["\(Paths.home.path)/.local/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? (name == "codex" ? bundledCodex : nil)
    }

    /// The ChatGPT desktop app ships the Codex CLI in its bundle and has moved it between versions
    /// (Resources/codex, Resources/codex-cli/bin/codex, Resources/codex-cli/CodexCLI.app/…/codex),
    /// so any executable file named codex under Resources counts. Looked up once per launch.
    static let bundledCodex = findCodex(in: ["/Applications", "\(Paths.home.path)/Applications"])

    static func findCodex(in appDirs: [String]) -> String? {
        let fm = FileManager.default
        for resources in appDirs.flatMap({ dir in ["ChatGPT.app", "Codex.app"].map { "\(dir)/\($0)/Contents/Resources" } }) {
            guard let files = fm.enumerator(at: URL(fileURLWithPath: resources), includingPropertiesForKeys: [.isRegularFileKey])
            else { continue }
            for case let url as URL in files where url.lastPathComponent == "codex"
                && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && fm.isExecutableFile(atPath: url.path) {
                return url.path
            }
        }
        return nil
    }

    /// What writes the summary until the user picks: what is installed, Claude Code first.
    static func defaultSummary(find: (String) -> String? = cliPath) -> String {
        find("claude") != nil ? "claude" : find("codex") != nil ? "codex" : "none"
    }

    /// On by default; the choice is stored so a renamed or moved app registers itself again.
    static func setLoginItem(_ on: Bool) {
        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        UserDefaults.standard.set(on, forKey: "loginItem")
    }

    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        return (info["ShepitCommit"] as? String).map { "\(short) · \($0)" } ?? short
    }
}

/// The summary API key, in the login Keychain rather than in a plist.
enum Keychain {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: "local.callrecorder", kSecAttrAccount: "summary-api-key",
    ]

    static func read() -> String? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        SecItemDelete(query as CFDictionary)
        guard !key.isEmpty else { return }
        var q = query
        q[kSecValueData] = Data(key.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

// MARK: - Models

/// The Whisper models the app offers; files live in Paths.models, where install.sh puts them.
struct WhisperModel: Identifiable {
    let file: String
    let name: String
    let detail: String
    let bytes: Int64
    let sha256: String
    var id: String { file }
    var path: URL { Paths.models.appendingPathComponent(file) }
    var url: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(file)")! }
    var installed: Bool { FileManager.default.fileExists(atPath: path.path) }

    static let all = [
        WhisperModel(file: "ggml-large-v3-turbo-q8_0.bin", name: "Whisper large-v3 turbo",
                     detail: String(localized: "Fast: an hour of a call takes ~2 min. The default."), bytes: 874_188_075,
                     sha256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"),
        WhisperModel(file: "ggml-large-v3-q5_0.bin", name: "Whisper large-v3",
                     detail: String(localized: "The full model: ~2.5 times slower (an hour takes ~5 min), the text read better in a test."), bytes: 1_081_140_203,
                     sha256: "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1"),
    ]

    /// The chosen model when its file is there, else the default, else the other one if only that is there.
    static func selected(_ defaults: UserDefaults = .standard) -> WhisperModel {
        selected(defaults.string(forKey: "whisperModel"))
    }

    /// Views pass their @AppStorage value: SwiftUI redraws a view only for a setting its body reads.
    static func selected(_ file: String?, installed: (WhisperModel) -> Bool = \.installed) -> WhisperModel {
        all.first { $0.file == file && installed($0) } ?? all.first(where: installed) ?? all[0]
    }
}

/// Downloads a model into models/<file>.part, checks its SHA-256, only then renames it and turns it on:
/// a download that fails, or that the app's quit ends, leaves the setting at the model in use.
final class ModelStore: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: [String: Double] = [:]
    @Published var error: String?
    @Published var revision = 0  // bumped when a file appears or goes, so the list redraws
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    private var tasks: [Int: WhisperModel] = [:]
    private var wanted: String?  // the file to turn on when it is here

    /// Turns a model on, downloading it first when it is not on the Mac; a download of another one stops.
    func use(_ model: WhisperModel) {
        WhisperModel.all.filter { $0.file != model.file && progress[$0.file] != nil }.forEach(cancel)
        if model.installed {
            UserDefaults.standard.set(model.file, forKey: "whisperModel")
        } else {
            wanted = model.file
            if progress[model.file] == nil { download(model) }
        }
    }

    private func download(_ model: WhisperModel) {
        error = nil
        progress[model.file] = 0
        let task = session.downloadTask(with: model.url)
        tasks[task.taskIdentifier] = model
        task.resume()
    }

    func cancel(_ model: WhisperModel) {
        if wanted == model.file { wanted = nil }  // also when only the checksum is left
        session.getAllTasks { all in
            all.filter { self.tasks[$0.taskIdentifier]?.file == model.file }.forEach { $0.cancel() }
        }
    }

    func delete(_ model: WhisperModel) {
        try? FileManager.default.removeItem(at: model.path)
        revision += 1
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let model = tasks[downloadTask.taskIdentifier] else { return }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : model.bytes
        progress[model.file] = Double(totalBytesWritten) / Double(total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let model = tasks[downloadTask.taskIdentifier] else { return }
        // The temporary file is gone once this returns: move it now, check it off the main queue.
        let part = model.path.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        do {
            try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: part)
        } catch {
            finish(model, String(localized: "could not save: \(error.localizedDescription)"))
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let ok = sha256(of: part) == model.sha256
            DispatchQueue.main.async {
                var failure = ok ? nil : String(localized: "checksum mismatch, the file is deleted")
                if ok && self.wanted == model.file {  // else cancelled meanwhile: not kept
                    do {
                        try FileManager.default.moveItem(at: part, to: model.path)
                        UserDefaults.standard.set(model.file, forKey: "whisperModel")
                    } catch { failure = String(localized: "could not save: \(error.localizedDescription)") }
                }
                try? FileManager.default.removeItem(at: part)  // still there unless it became the model
                self.finish(model, failure)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let model = tasks[task.taskIdentifier] else { return }
        let cancelled = (error as NSError).code == NSURLErrorCancelled
        finish(model, cancelled ? nil : error.localizedDescription)
        if cancelled && wanted == model.file { download(model) }  // turned on again before the cancel came through
    }

    private func finish(_ model: WhisperModel, _ failure: String?) {
        progress[model.file] = nil
        if let failure { error = "\(model.name): \(failure)" }
        revision += 1
    }
}

/// SHA-256 of a file, read in 4 MB chunks so a 1 GB model does not land in memory.
func sha256(of url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty { hash.update(data: chunk) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: - History

/// Dates in the language the UI is shown in, not the region's.
let uiLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")

struct CallEntry: Identifiable, Equatable {
    let folder: URL
    let date: Date?
    let title: String
    let minutes: Int?
    let hasSummary: Bool
    let hasTranscript: Bool
    let failed: Bool
    var id: URL { folder }
}

/// Call folders (YYYY-MM-DD-HHMM[-name]) in `dir`, newest first. The title is the summary's
/// heading, else the name part of the folder.
func loadCalls(in dir: URL) -> [CallEntry] {
    let fm = FileManager.default
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = "yyyy-MM-dd-HHmm"
    let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.compactMap { name -> CallEntry? in
        guard name.count >= 15, let date = parser.date(from: String(name.prefix(15))) else { return nil }
        let folder = dir.appendingPathComponent(name)
        let summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        let heading = summary?.split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
        let rest = name.dropFirst(15).drop { $0 == "-" }
        let title = heading ?? (rest.isEmpty || rest.allSatisfy(\.isNumber) ? String(localized: "Untitled") : String(rest))
        let audio = ["audio.m4a", "audio-raw.m4a"].map(folder.appendingPathComponent)
            .first { fm.fileExists(atPath: $0.path) }
        let minutes = audio.flatMap { try? AVAudioFile(forReading: $0) }
            .map { Int((Double($0.length) / $0.fileFormat.sampleRate / 60).rounded()) }
        let log = (try? String(contentsOf: folder.appendingPathComponent("log.txt"), encoding: .utf8)) ?? ""
        let last = log.split(separator: "\n").last { $0.hasPrefix("[") } ?? ""
        return CallEntry(folder: folder, date: date, title: title, minutes: minutes,
                         hasSummary: summary != nil,
                         hasTranscript: fm.fileExists(atPath: folder.appendingPathComponent("transcript.txt").path),
                         failed: last.contains("] error:"))
    }
    .sorted { $0.folder.lastPathComponent > $1.folder.lastPathComponent }
}

/// The browsers auto-record reads tabs in (all but those in UserDefaults browsersOff) and whether
/// macOS lets Shepit read them, for the settings window.
final class BrowserAccess: ObservableObject {
    static let shared = BrowserAccess()
    /// automationPermission per installed browser: 0, -1743, -1744, -600 (not running).
    @Published var permission: [String: Int] = [:]
    private let queue = DispatchQueue(label: "local.callrecorder.browser-access")

    var installed: [Browser] { browsers.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundle) != nil } }

    func isOn(_ bundle: String) -> Bool { !browsersOff().contains(bundle) }

    /// Ticked again, a browser not asked yet gets macOS's question.
    func set(_ bundle: String, on: Bool) {
        setBrowser(bundle, on: on)
        objectWillChange.send()
        if on, permission[bundle] == -1744 { allow(bundle) }
    }

    func refresh() {
        let bundles = installed.map(\.bundle)
        queue.async {
            let states = Dictionary(uniqueKeysWithValues: bundles.map { ($0, automationPermission($0)) })
            DispatchQueue.main.async { self.permission = states }
        }
    }

    /// macOS's "Shepit wants to control …" dialog, waited for off the main thread.
    func allow(_ bundle: String) {
        queue.async {
            _ = automationPermission(bundle, askUser: true)
            self.refresh()
        }
    }
}

final class History: ObservableObject {
    @Published var calls: [CallEntry] = []
    func reload() { calls = loadCalls(in: Paths.calls) }
}

// MARK: - Updates

/// Installed from a git clone, an update is `git pull` + `install.sh`. Installed with Homebrew,
/// `brew upgrade shepit` builds the new version beside this copy; an update is `shepit-setup`,
/// which puts that build in place of this one (and downloads what the new version needs). Until
/// `brew upgrade` has run, the daily check finds a new version in the tap's formula (`released`).
final class Updater: ObservableObject {
    enum State: Equatable { case unknown, checking, upToDate, available(Int), released(String), updating, failed(String) }
    @Published var state = State.unknown
    /// The install.sh step running now, from its log; nil before the first one (git pull).
    @Published var step: Step?
    /// Set by the app: no update starts during a recording.
    @Published var recording = false
    struct Step: Equatable { let n: Int, total: Int, title: String }
    private var progress: Timer?
    static let log = Paths.home.appendingPathComponent("Library/Logs/Shepit-update.log")
    static let installLog = Paths.home.appendingPathComponent("Library/Logs/Shepit-install.log")
    /// Called once per new version on origin (not on every daily check) with the number of new commits.
    var onNewVersion: ((Int) -> Void)?
    /// Homebrew: called once per release newer than this app, with its version.
    var onRelease: ((String) -> Void)?
    /// What `brew upgrade` installs. Not the GitHub API: its 60 requests an hour are per IP, and a
    /// VPN's shared address runs out of them.
    static let formula = URL(string: "https://raw.githubusercontent.com/best-username/homebrew-tap/main/Formula/shepit.rb")!
    /// The full name: for a short one brew refreshes a third-party tap only once a day, and would answer
    /// "already installed" on the day of the release.
    static let brewUpgrade = "brew upgrade best-username/tap/shepit"
    /// The release found by an earlier check: a check that fails later must not hide it.
    private var release: String?
    /// The formula request sent last: an older one that fails late must not drop its answer.
    private var request = 0
    /// Why the last check failed, while `release` is still shown.
    @Published var checkError: String?
    /// The menu, the footer and About show an update: one to install, or one to get with brew.
    var hasNew: Bool {
        switch state { case .available, .released: true; default: false }
    }

    func check() {
        guard state != .updating else { return }  // the daily check would end the folder lock and the progress
        checkError = nil
        if let brew = Paths.homebrew {
            let keg = brew.appendingPathComponent("Shepit.app/Contents/MacOS/Shepit")
            let newer = Self.brewHasNewer(own: Bundle.main.executableURL, brew: keg)
            state = newer ? .available(0) : .upToDate
            // Once per Homebrew build: opt/shepit points into Cellar/shepit/<version>.
            let built = keg.resolvingSymlinksInPath().path
            if newer && UserDefaults.standard.string(forKey: "notifiedUpdate") != built {
                UserDefaults.standard.set(built, forKey: "notifiedUpdate")
                onNewVersion?(0)
            } else if !newer {
                UserDefaults.standard.removeObject(forKey: "notifiedUpdate")
            }
            // no keg: uninstalled with brew, nothing to upgrade
            if !newer, FileManager.default.fileExists(atPath: keg.path) { checkRelease() }
            return
        }
        state = .checking
        // The commit this app was built from (build.sh; "+" marks local edits). Unknown → "-".
        let build = ((Bundle.main.object(forInfoDictionaryKey: "ShepitCommit") as? String) ?? "").filter(\.isHexDigit)
        let sinceBuild = build.isEmpty ? "echo -" : "{ git rev-list --count \(build)..@{u} 2>/dev/null || echo -; }"
        run("git fetch -q && git rev-list --count HEAD..@{u} && \(sinceBuild) && git rev-parse @{u}") { ok, out in
            guard self.state != .updating else { return }  // an update started while this check ran
            let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let behind = Self.behind(head: lines.first.flatMap { Int($0) } ?? 0,
                                     sinceBuild: lines.count > 1 ? Int(lines[1]) : nil)
            let upstream = lines.count > 2 ? lines[2] : ""
            self.state = !ok ? .failed(String(localized: "could not check: \(String(out.suffix(200)))")) : behind > 0 ? .available(behind) : .upToDate
            let notified = UserDefaults.standard.string(forKey: "notifiedUpdate")
            if ok && Self.isNew(behind: behind, upstream: upstream, notified: notified) {
                UserDefaults.standard.set(upstream, forKey: "notifiedUpdate")
                self.onNewVersion?(behind)
            }
        }
    }

    /// Back from `brew upgrade` in Terminal: its build is there, so Update instead of the command. Back
    /// from `brew uninstall`: no command. Not from `.failed`: that may be an install's error, to be read.
    func recheckKeg() {
        guard kegChanged else { return }
        if case .released = state { check() } else if state == .upToDate { check() }
    }

    /// brew has built another version or removed the keg: neither needs the formula, check() says which.
    private var kegChanged: Bool {
        guard let keg = Paths.homebrew?.appendingPathComponent("Shepit.app/Contents/MacOS/Shepit") else { return false }
        return !FileManager.default.fileExists(atPath: keg.path) || Self.brewHasNewer(own: Bundle.main.executableURL, brew: keg)
    }

    /// Homebrew does not upgrade by itself, and the app does not run brew (it would upgrade the
    /// dependencies too, and build for minutes): a newer version in the tap is only shown, with the command.
    private func checkRelease() {
        state = .checking
        let own = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        request += 1
        let mine = request
        URLSession.shared.dataTask(with: URLRequest(url: Self.formula, timeoutInterval: 15)) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let version = status == 200 ? data.flatMap { Self.formulaVersion(String(decoding: $0, as: UTF8.self)) } : nil
            DispatchQueue.main.async {
                guard self.state == .checking, mine == self.request else { return }  // an update or a newer check started meanwhile
                if self.kegChanged { return self.check() }  // brew ran meanwhile: this answer is old, failed or not
                guard let version else {
                    let why = error?.localizedDescription ?? Self.noVersion(status: status)
                    (self.state, self.checkError) = Self.afterFailure(String(localized: "could not check: \(why)"), release: self.release)
                    return
                }
                self.release = Self.isNewer(version, than: own) ? version : nil
                guard self.release != nil else { self.state = .upToDate; return }
                self.state = .released(version)
                if UserDefaults.standard.string(forKey: "notifiedRelease") != version {
                    UserDefaults.standard.set(version, forKey: "notifiedRelease")
                    self.onRelease?(version)
                }
            }
        }.resume()
    }

    static func noVersion(status: Int) -> String {
        status == 200 ? String(localized: "no version in the Homebrew formula") : "HTTP \(status)"
    }

    /// A failed check keeps the release known before, with the error beside it.
    static func afterFailure(_ why: String, release: String?) -> (State, String?) {
        release.map { (.released($0), why) } ?? (.failed(why), nil)
    }

    /// The version in the formula's url line: `url ".../refs/tags/v0.6.tar.gz"` → "0.6".
    static func formulaVersion(_ formula: String) -> String? {
        guard let line = formula.split(separator: "\n").first(where: { $0.hasPrefix("  url ") }),
              let tag = line.range(of: "/refs/tags/v"),
              let end = line.range(of: ".tar.gz", range: tag.upperBound..<line.endIndex) else { return nil }
        return String(line[tag.upperBound..<end.lowerBound])
    }

    /// "0.10" is newer than "0.9", "0.6.1" than "0.6".
    static func isNewer(_ version: String, than own: String) -> Bool {
        !own.isEmpty && version.compare(own, options: .numeric) == .orderedDescending
    }

    /// Commits the app lacks: counted from its build commit, since the clone may be ahead of the
    /// app (a pull whose install failed). A build commit not in the history cannot be counted.
    static func behind(head: Int, sinceBuild: Int?) -> Int {
        guard let sinceBuild else { return max(head, 1) }  // ponytail: "1" is a guess, the count is unknowable
        return max(head, sinceBuild)
    }

    /// Notify about an update only when origin has a version not notified yet.
    static func isNew(behind: Int, upstream: String, notified: String?) -> Bool {
        behind > 0 && !upstream.isEmpty && upstream != notified
    }

    /// install.sh, not just build.sh: a new version may need a new brew package or model. It skips
    /// what is there, then build.sh quits this app and opens the new build; refused mid-recording.
    /// Local edits in the clone (an agent fixing the install, say) make `git pull` stop with
    /// "Aborting": checked first, so the window names the files instead.
    /// install.sh writes to its own log, not to this app's pipe: build.sh quits the app halfway
    /// through, and the rest of install.sh would die writing to the closed pipe (SIGPIPE).
    func update() {
        guard !recording else { return }
        state = .updating
        step = nil
        try? "".write(to: Self.installLog, atomically: true, encoding: .utf8)  // no steps of the last run
        progress = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.step = Self.lastStep((try? String(contentsOf: Self.installLog, encoding: .utf8)) ?? "")
        }
        // Homebrew: brew upgrade has built the new version already; shepit-setup ($1) is install.sh.
        let setup = Paths.homebrew?.appendingPathComponent("bin/shepit-setup").path
        let pull = setup != nil ? "" : """
            changed="$(git status --porcelain --untracked-files=no | cut -c4- | tr '\\n' ' ')"
            [ -z "$changed" ] || { echo "\(Self.localChanges) $changed"; exit 3; }
            git pull --ff-only -q || exit

            """
        let script = pull + """
            mkdir -p "\(Self.installLog.deletingLastPathComponent().path)"
            \(setup == nil ? "./install.sh" : "\"$1\"") > "\(Self.installLog.path)" 2>&1 || { echo "\(Self.installFailed)"; tr '\\r' '\\n' < "\(Self.installLog.path)" | tail -n 20; exit 1; }
            """
        run(script, args: setup.map { [$0] } ?? []) { ok, out in
            self.progress?.invalidate()
            self.step = nil
            // Success ends with build.sh quitting this app; still running means the restart did not happen.
            self.state = .failed(ok ? String(localized: "The new version is installed, but Shepit did not restart: quit it from the menu and open it again")
                                    : Self.failure(out))
        }
    }

    /// The last "== n/total title" line install.sh printed.
    static func lastStep(_ log: String) -> Step? {
        log.split(separator: "\n").reversed().lazy.compactMap { line -> Step? in
            guard line.hasPrefix("== ") else { return nil }
            let parts = line.dropFirst(3).split(separator: " ", maxSplits: 1)
            let nums = parts.first?.split(separator: "/").compactMap { Int($0) } ?? []
            guard nums.count == 2, parts.count == 2 else { return nil }
            return Step(n: nums[0], total: nums[1], title: String(parts[1]))
        }.first
    }

    static let localChanges = "local changes:"
    static let installFailed = "install.sh failed:"

    /// What to show for a failed update: the files changed in the clone, else git's own error
    /// line (the last line of a refused pull is a bare "Aborting"), else the last line. A failed
    /// install.sh shows its whole tail: the cause (a compiler error, say) comes before the last line.
    static func failure(_ out: String) -> String {
        let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if let files = lines.first(where: { $0.hasPrefix(localChanges) })?.dropFirst(localChanges.count) {
            let names = files.trimmingCharacters(in: .whitespaces)
            return String(localized: "Changed by hand in the Shepit folder: \(names). The update would overwrite it: run git stash there, then Update.")
        }
        if let i = lines.firstIndex(of: installFailed) {
            let tail = lines[(i + 1)...].filter { !$0.isEmpty }
            return (tail + [String(localized: "see \(installLog.path)")]).joined(separator: "\n")
        }
        return lines.first { $0.hasPrefix("error:") || $0.hasPrefix("fatal:") } ?? lines.last(where: { !$0.isEmpty })
            ?? String(localized: "see \(log.path)")
    }

    /// Homebrew built a Shepit other than this one (an upgrade or a reinstall): the files differ.
    /// Both are ad-hoc signed builds, so the bytes are the only version there is.
    static func brewHasNewer(own: URL?, brew: URL) -> Bool {
        guard let theirs = try? Data(contentsOf: brew, options: .mappedIfSafe) else { return false }
        return own.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) } != theirs
    }

    private func run(_ script: String, args: [String] = [], done: @escaping (Bool, String) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script, "shepit-update"] + args
        process.currentDirectoryURL = Paths.repo
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o ConnectTimeout=10"  // never hang on a prompt
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.terminationHandler = { p in
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            try? out.write(to: Self.log, atomically: true, encoding: .utf8)
            DispatchQueue.main.async { done(p.terminationStatus == 0, out) }
        }
        do { try process.run() } catch { state = .failed("\(error)") }
    }
}

// MARK: - Window

struct SettingsView: View {
    @ObservedObject var updater: Updater
    @ObservedObject var history: History
    @ObservedObject var models: ModelStore
    let reprocess: (URL) -> Void
    @AppStorage("settingsTab") private var tab = "general"
    @AppStorage("whisperModel") private var whisperModel = WhisperModel.all[0].file

    private static let tabs = [("general", String(localized: "General"), "gearshape"),
                               ("history", String(localized: "History"), "clock.arrow.circlepath"),
                               ("models", String(localized: "Models"), "cpu"), ("summary", String(localized: "Summary"), "text.quote"),
                               ("advanced", String(localized: "Advanced"), "slider.horizontal.3"),
                               ("about", String(localized: "About Shepit"), "info.circle")]

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<String?>(get: { tab }, set: { if let v = $0 { tab = v } })) {
                ForEach(Self.tabs, id: \.0) { Label($0.1, systemImage: $0.2).tag($0.0) }
            }
            .navigationSplitViewColumnWidth(180)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            switch tab {
            case "history": HistoryTab(history: history, reprocess: reprocess)
            case "models": ModelsTab(store: models)
            case "summary": SummaryTab()
            case "advanced": AdvancedTab()
            case "about": AboutTab(updater: updater)
            default: GeneralTab(updating: updater.state == .updating)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .frame(minWidth: 680, minHeight: 480)
        .onAppear { if updater.state == .unknown { updater.check() } }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Circle().fill(.green).frame(width: 7, height: 7)
                Button(WhisperModel.selected(whisperModel).name) { tab = "models" }.buttonStyle(.plain)
                Spacer()
                if updater.hasNew {
                    Button("Update available") { tab = "about" }.buttonStyle(.link).foregroundStyle(.pink)
                    Text("·")
                }
                Text(verbatim: "v\(Settings.version)")
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .background(.bar)
    }
}

private func note(_ text: LocalizedStringKey) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
}

/// For a String that is already localized (String(localized:)). Its own label: with two unlabelled
/// overloads Swift took this one for literals too, and every note stayed in English.
private func note(verbatim text: String) -> some View {
    Text(verbatim: text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
}

private struct GeneralTab: View {
    /// build.sh checks for recordings in the folder it read at start, and the app looks for its
    /// .building marker in the folder chosen now: the folder stays put until the update ends.
    let updating: Bool
    @AppStorage("recordMode") private var recordMode = Settings.recordMode()
    @AppStorage("loginItem") private var loginItem = true
    @AppStorage("callsDir") private var callsDir = Settings.callsDir().path
    @AppStorage("language") private var language = Settings.defaultLanguage
    @AppStorage("micDevice") private var micDevice = ""
    @AppStorage("diarize") private var diarize = false
    @ObservedObject private var access = BrowserAccess.shared

    var body: some View {
        Form {
            Section("Recording") {
                Picker("Microphone", selection: $micDevice) {
                    Text("System default").tag("")
                    ForEach(inputDevices(), id: \.uid) { Text($0.name).tag($0.uid) }
                    if !micDevice.isEmpty && !inputDevices().contains(where: { $0.uid == micDevice }) {
                        Text("The chosen one is not connected").tag(micDevice)
                    }
                }
                note("Unless you choose, the macOS default is recorded: the AirPods when they are connected. A chosen one that is missing is replaced by the default.")
                Picker("When a call starts", selection: $recordMode) {
                    Text("Record automatically").tag("auto")
                    Text("Ask first").tag("ask")
                    Text("Do nothing").tag("off")
                }
                note("A call starts when Meet, Zoom, Telegram and the like hold the mic for 5 s. Ask first: nothing is recorded until you answer \"Record this call?\". Stops after 30 s of silence once the call has released the mic.")
                Toggle("Open at login", isOn: $loginItem)
                    .onChange(of: loginItem) { Settings.setLoginItem(loginItem) }
            }
            Section("Browsers you call from") {
                ForEach(access.installed, id: \.bundle) { browser in
                    HStack {
                        Text(verbatim: browser.name)
                        Spacer()
                        browserState(browser.bundle)
                        // last and without its label: in a grouped form a labelled one lands mid-row
                        Toggle(isOn: Binding(get: { access.isOn(browser.bundle) }, set: { access.set(browser.bundle, on: $0) })) {
                            Text(verbatim: browser.name)
                        }
                        .labelsHidden()
                    }
                }
                note("Auto-record reads the tab addresses only in the browsers ticked here: a call is an open Meet meeting, a Zoom call or any Teams tab. Without one, ChatGPT voice or dictation is not recorded. macOS asks once whether Shepit may do it (Privacy & Security → Automation).")
            }
            Section("Calls") {
                LabeledContent("Folder") {
                    HStack {
                        Text((callsDir as NSString).abbreviatingWithTildeInPath).truncationMode(.middle).lineLimit(1)
                            .help(callsDir)
                        Button("Change…", action: chooseFolder).fixedSize().disabled(updating)
                    }
                }
                Picker("Call language", selection: $language) {
                    Text("Українська").tag("uk")
                    Text("English").tag("en")
                    Text("Polski").tag("pl")
                    Text("Deutsch").tag("de")
                    Text("Français").tag("fr")
                    Text("Español").tag("es")
                    Text("Italiano").tag("it")
                    Text("Português").tag("pt")
                    Text("Detect automatically").tag("auto")
                }
                Toggle("Tell the speakers apart by voice", isOn: $diarize)
                note("The others become Speaker 1, 2, … instead of one Others, each turn in its own language. Counted from the voices; when the count is wrong, put the number of people (you included) into a speakers file in the call's folder, delete its transcript.txt and summary.md and press «Process again» in History.")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loginItem = SMAppService.mainApp.status == .enabled
            access.refresh()
        }
        // back from System Settings, or a browser opened meanwhile
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in access.refresh() }
    }

    @ViewBuilder private func browserState(_ bundle: String) -> some View {
        switch access.permission[bundle] {
        case 0: Text("allowed").foregroundStyle(.green)
        case -1743:
            Text("not allowed").foregroundStyle(.red)
            Button("Open System Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
        case -1744:
            Text("not asked yet").foregroundStyle(.secondary)
            Button("Allow…") { access.allow(bundle) }
        case -600: Text("open it to see").foregroundStyle(.secondary)
        default: Text("checking…").foregroundStyle(.secondary)
        }
    }

    /// New calls go to the new folder; the old ones stay put, the glossary comes along.
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: callsDir)
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let glossary = URL(fileURLWithPath: callsDir).appendingPathComponent("glossary.md")
        try? FileManager.default.copyItem(at: glossary, to: url.appendingPathComponent("glossary.md"))
        callsDir = url.path
    }
}

private struct HistoryTab: View {
    @ObservedObject var history: History
    let reprocess: (URL) -> Void

    var body: some View {
        Group {
            if history.calls.isEmpty {
                Text("No recordings yet").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(history.calls) { row($0) }
            }
        }
        .onAppear { history.reload() }
    }

    private func row(_ call: CallEntry) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(call.title).lineLimit(2)
                Text(verbatim: callCaption(call))
                    .font(.caption).foregroundStyle(call.failed ? .red : .secondary)
            }
            Spacer()
            if call.failed || !call.hasTranscript {
                Button("Process again") { reprocess(call.folder); history.reload() }
            }
            if call.hasSummary { open(call, "summary.md", "Summary") }
            if call.hasTranscript { open(call, "transcript.txt", "Transcript") }
            Button { NSWorkspace.shared.open(call.folder) } label: { Image(systemName: "folder") }
                .help("Open the folder")
        }
        .padding(.vertical, 3)
    }

    private func open(_ call: CallEntry, _ file: String, _ title: LocalizedStringKey) -> some View {
        Button(title) { NSWorkspace.shared.open(call.folder.appendingPathComponent(file)) }
    }
}

private struct SummaryTab: View {
    @AppStorage("summary") private var summary = Settings.defaultSummary()
    @AppStorage("summaryAuto") private var summaryAuto = true
    @AppStorage("summaryModel") private var model = "sonnet"
    @AppStorage("summaryEffort") private var effort = "high"
    @AppStorage("apiURL") private var apiURL = Settings.defaultAPIURL
    @AppStorage("apiModel") private var apiModel = ""
    @AppStorage("codexModel") private var codexModel = ""

    var body: some View {
        Form {
            Section {
                Picker("Who writes the summary", selection: $summary) {
                    Text("Nobody — transcript only").tag("none")
                    Text("Claude Code").tag("claude")
                    Text("Codex").tag("codex")
                    Text("API (OpenAI-compatible)").tag("api")
                }
                Toggle("Write a summary after every call", isOn: $summaryAuto)
                note("Off: after a call only the transcript is made, without the fix of names and terms either, and no tokens are spent. A summary is written when you ask for it: menu → Calls…, Make summary.")
            }
            if summary == "claude" {
                Section("Claude Code") {
                    note(verbatim: Settings.cliPath("claude").map { String(localized: "Found: \($0)") }
                        ?? String(localized: "Claude Code not found: transcript only"))
                    Picker("Model", selection: $model) {
                        Text("Sonnet").tag("sonnet")
                        Text("Opus").tag("opus")
                        Text("Haiku").tag("haiku")
                    }
                    Picker("Depth", selection: $effort) {
                        Text("Medium").tag("medium")
                        Text("High").tag("high")
                        Text("Maximum").tag("max")
                    }
                    note("30 min of a call on Sonnet: high takes ~1.5 min, medium 16 s but half the detail, maximum ~11 min.")
                }
            }
            if summary == "codex" {
                Section("Codex") {
                    note(verbatim: Settings.cliPath("codex").map { String(localized: "Found: \($0). It must be signed in: codex login.") }
                        ?? String(localized: "Codex not found: install the ChatGPT app or brew install codex. Transcript only until then."))
                    TextField("Model", text: $codexModel, prompt: Text("Codex default"))
                    note("Empty: the model from the Codex settings. High depth.")
                }
            }
            if summary == "api" {
                Section("API") {
                    TextField("Address", text: $apiURL)
                    TextField("Model", text: $apiModel, prompt: Text("gpt-4.1-mini"))
                    // no @State: it is a macro, and Command Line Tools have no SwiftUI macro plugin
                    SecureField("Key", text: Binding(get: { Keychain.read() ?? "" }, set: { Keychain.save($0) }))
                    // verbatim: SwiftUI reads a localized literal as Markdown and makes links of the addresses
                    note(verbatim: String(localized: "OpenAI: https://api.openai.com/v1 · Claude: https://api.anthropic.com/v1 · Ollama: http://localhost:11434/v1 (no key). The key is kept in the Keychain."))
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct AdvancedTab: View {
    @AppStorage("quietMinutes") private var quietMinutes = 15
    @AppStorage("maxHours") private var maxHours = 3.0

    var body: some View {
        Form {
            Section("Auto-stop") {
                Picker("Stop when the call is silent for", selection: $quietMinutes) {
                    ForEach([5, 10, 15, 20, 30, 45, 60], id: \.self) { Text("\($0) min").tag($0) }
                }
                note("A fallback for when the call app does not release the mic. The silence at the end is cut.")
                Picker("Recording limit", selection: $maxHours) {
                    ForEach([1.0, 2, 3, 4, 6, 8], id: \.self) { Text("\(Int($0)) h").tag($0) }
                }
            }
            Section("Recognition") {
                LabeledContent("Glossary") {
                    Button("Open", action: openGlossary)
                }
                note("People and terms: the lower in the file, the more weight for Whisper. The whole file goes into the summary's context.")
            }
            Section("Code") {
                LabeledContent("Repository") {
                    HStack {
                        // a clone made by an agent can sit deep (~/Documents/Codex/…): one line, cut in the middle
                        Text((Paths.repo.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).help(Paths.repo.path)
                        Button("Show") { NSWorkspace.shared.open(Paths.repo) }.fixedSize()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func openGlossary() {
        let url = Paths.calls.appendingPathComponent("glossary.md")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: Paths.calls, withIntermediateDirectories: true)
            try? String(localized: "# Glossary\n\n## Terms\n- \n\n## People\n- \n").write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }
}

private struct AboutTab: View {
    @ObservedObject var updater: Updater

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Shepit").font(.title2.weight(.semibold))
                    Text("Shepit («whisper» in Ukrainian) records calls, transcribes them on the Mac and writes a summary.").foregroundStyle(.secondary)
                }
                LabeledContent("Version", value: Settings.version)
                LabeledContent("Recognition", value: "\(WhisperModel.selected().name) · VAD Silero · LocalVQE")
            }
            Section("Updates") {
                HStack {
                    if updater.state == .upToDate {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Text(status)
                    Spacer()
                    if case .available = updater.state {
                        Button("Update") { updater.update() }.disabled(updater.recording)
                    } else if case .released = updater.state {
                        Button("Copy command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(Updater.brewUpgrade, forType: .string)
                        }
                        // after brew upgrade, Check finds the new keg and offers Update
                        Button("Check") { updater.check() }
                    } else {
                        Button("Check") { updater.check() }
                            .disabled(updater.state == .checking || updater.state == .updating)
                    }
                }
                if let error = updater.checkError {
                    Text(verbatim: error).font(.caption).foregroundStyle(.secondary)
                }
                if updater.state == .updating {
                    VStack(alignment: .leading, spacing: 4) {
                        if let step = updater.step {
                            ProgressView(value: Double(step.n), total: Double(max(step.total, step.n)))
                            Text("Step \(step.n) of \(step.total): \(step.title)").font(.caption).foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                            Text("Downloading the update").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if updater.recording, case .available = updater.state {
                    Text("Update after the call: a recording is in progress").font(.caption).foregroundStyle(.secondary)
                }
                if Paths.homebrew != nil {
                    note("Installed with Homebrew: checks for a new release once a day; update it with brew upgrade best-username/tap/shepit in Terminal. Shepit then switches to the new version when it starts, or when you press Update. Never updates during a recording.")
                } else {
                    note("Installed from git: an update is git pull and ./install.sh (installs what is new and rebuilds). Checks by itself once a day. Never updates during a recording.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var status: String {
        switch updater.state {
        case .unknown: String(localized: "Not checked yet")
        case .checking: String(localized: "Checking…")
        case .upToDate: String(localized: "Latest version")
        case .available(0): String(localized: "Homebrew has installed a new version: Update restarts Shepit with it")
        case .available(let n): String(localized: "Update available (\(n) new commits)")
        case .released(let v): String(localized: "Shepit \(v) is out: run brew upgrade best-username/tap/shepit in Terminal")
        case .updating: String(localized: "Updating… the app will restart")
        case .failed(let why): why
        }
    }
}

private struct ModelsTab: View {
    @ObservedObject var store: ModelStore
    @AppStorage("whisperModel") private var selected = WhisperModel.all[0].file

    var body: some View {
        let _ = store.revision
        Form {
            Section {
                ForEach(WhisperModel.all) { row($0) }
            } footer: {
                if let error = store.error { Text(error).foregroundStyle(.red) }
            }
            Section {
                note("Models live in \((Paths.models.path as NSString).abbreviatingWithTildeInPath). A model applies from the next call; to redo an old one, delete its transcript.txt and press «Process again» in History.")
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ model: WhisperModel) -> some View {
        let inUse = WhisperModel.selected(selected).file == model.file
        let size = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
        return HStack {
            Image(systemName: inUse ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(model.installed ? Color.accentColor : .secondary)
                .onTapGesture { store.use(model) }
            VStack(alignment: .leading, spacing: 2) {
                if inUse { Text("\(model.name) — in use") } else { Text(verbatim: model.name) }
                Text(verbatim: "\(model.detail) \(size).").font(.caption).foregroundStyle(.secondary)
                if model.installed {
                    Label("Downloaded", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                } else if store.progress[model.file] == nil {
                    Label("Not downloaded: it downloads when you turn it on", systemImage: "icloud.and.arrow.down").font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("Downloading: it turns on when it is here", systemImage: "arrow.down.circle").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let p = store.progress[model.file] {
                ProgressView(value: p).frame(width: 110)
                Button("Cancel") { store.cancel(model) }
            } else if !inUse || !model.installed {
                Button("Use") { store.use(model) }
                if model.installed { Button("Delete") { store.delete(model) } }
            }
        }
        .padding(.vertical, 2)
    }
}
