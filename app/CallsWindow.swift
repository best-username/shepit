import AppKit
import AVFoundation
import SwiftUI

// The Calls window (menu → Calls…): every call on the left; on the right its transcript (a click on
// a time plays the call from there) and its summary, written again or for the first time on request
// (a call processed with no summary writer, or whose summary failed).

/// One transcript line: "[hh:mm:ss] Speaker: text".
struct TranscriptLine: Identifiable, Equatable {
    let id: Int
    let time: String
    let seconds: Double
    let speaker: String
    let text: String

    static func parse(_ transcript: String) -> [TranscriptLine] {
        transcript.split(separator: "\n").enumerated().compactMap { i, raw in
            let line = String(raw)
            guard line.count > 11, line.hasPrefix("["), line.dropFirst(9).hasPrefix("] "),
                  let colon = line.dropFirst(11).range(of: ": ") else { return nil }
            let time = String(line.dropFirst(1).prefix(8))
            let parts = time.split(separator: ":").compactMap { Double($0) }
            guard parts.count == 3 else { return nil }
            return TranscriptLine(id: i, time: time, seconds: parts[0] * 3600 + parts[1] * 60 + parts[2],
                                  speaker: String(line[line.index(line.startIndex, offsetBy: 11)..<colon.lowerBound]),
                                  text: String(line[colon.upperBound...]))
        }
    }
}

/// A summary.md as blocks to show: its front matter dropped, headings and bullets told apart.
enum SummaryBlock: Equatable {
    case title(String), heading(String), bullet(String), text(String)

    static func parse(_ markdown: String) -> [SummaryBlock] {
        var lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") { lines.removeSubrange(0...end) }
        return lines.compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return nil }
            if t.hasPrefix("# ") { return .title(String(t.dropFirst(2))) }
            if t.hasPrefix("## ") { return .heading(String(t.dropFirst(3))) }
            if t.hasPrefix("- ") || t.hasPrefix("* ") { return .bullet(String(t.dropFirst(2))) }
            return .text(t)
        }
    }
}

/// Plays a call's audio.m4a from a transcript time.
final class CallPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing = false
    private var player: AVAudioPlayer?
    private var url: URL?

    /// The same file again (the list reloaded after another call was processed) keeps playing.
    func load(_ url: URL?) {
        if url == self.url, player != nil { return }
        stop()
        self.url = url
        player = url.flatMap { try? AVAudioPlayer(contentsOf: $0) }
        player?.delegate = self
    }

    /// From a second before the line: its first word is not cut.
    func play(from seconds: Double) {
        guard let player else { return }
        player.currentTime = max(0, seconds - 1)
        player.play()
        playing = true
    }

    func toggle() {
        guard let player else { return }
        if player.isPlaying { player.pause() } else { player.play() }
        playing = player.isPlaying
    }

    func stop() {
        player?.stop()
        playing = false
    }

    var available: Bool { player != nil }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { playing = false }
}

final class CallsModel: ObservableObject {
    @Published var calls: [CallEntry] = []
    @Published var selected: URL? { didSet { if selected != oldValue { load() } } }
    @Published var view = "transcript"
    @Published var query = ""
    @Published private(set) var lines: [TranscriptLine] = []
    @Published private(set) var summary: String?
    /// Folders the pipeline is working on right now, after a call or on request: a second run on the
    /// same folder would trip over the first one's files and its rename. Paths: a folder's URL may
    /// or may not end in a slash.
    @Published var processing: Set<String> = []
    /// Why the last requested summary was not written (the log's last error lines), per folder.
    @Published private(set) var failures: [URL: String] = [:]
    let player = CallPlayer()
    /// Runs the pipeline with the summary on and calls back when it has finished.
    private let summarize: (URL, @escaping () -> Void) -> Void

    init(summarize: @escaping (URL, @escaping () -> Void) -> Void) {
        self.summarize = summarize
    }

    var current: CallEntry? { calls.first { $0.folder == selected } }

    var shownLines: [TranscriptLine] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? lines : lines.filter { $0.text.localizedCaseInsensitiveContains(q) || $0.speaker.localizedCaseInsensitiveContains(q) }
    }

    /// The selection survives its folder being renamed by the summary's slug: a rename keeps the
    /// folder's file number.
    func reload() {
        let id = selected.flatMap(fileNumber)
        calls = loadCalls(in: Paths.calls)
        if let selected, calls.contains(where: { $0.folder == selected }) {
            load()
        } else {
            selected = (id.flatMap(call(numbered:)) ?? calls.first)?.folder
        }
    }

    private func call(numbered id: Int) -> CallEntry? { calls.first { fileNumber($0.folder) == id } }

    func load() {
        guard let folder = selected else { lines = []; summary = nil; player.load(nil); return }
        lines = TranscriptLine.parse((try? String(contentsOf: folder.appendingPathComponent("transcript.txt"), encoding: .utf8)) ?? "")
        summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        let audio = folder.appendingPathComponent("audio.m4a")
        player.load(FileManager.default.fileExists(atPath: audio.path) ? audio : nil)
    }

    /// Writes the summary of the selected call; `again` puts the one there aside, back again if no
    /// new one comes. An unnamed call is renamed by the summary's slug, so the selection follows the folder.
    func makeSummary(again: Bool = false) {
        guard let folder = selected, !processing.contains(folder.path) else { return }
        let fm = FileManager.default
        let id = fileNumber(folder)
        if again {
            try? fm.removeItem(at: folder.appendingPathComponent("summary-prev.md"))
            try? fm.moveItem(at: folder.appendingPathComponent("summary.md"), to: folder.appendingPathComponent("summary-prev.md"))
        }
        failures[folder] = nil
        summarize(folder) { [weak self] in
            guard let self else { return }
            self.calls = loadCalls(in: Paths.calls)
            let now = self.calls.first { $0.folder == folder } ?? id.flatMap(self.call(numbered:))
            let prev = (now?.folder ?? folder).appendingPathComponent("summary-prev.md")
            if let now, now.hasSummary {
                try? fm.removeItem(at: prev)
                if self.selected == folder || self.selected == now.folder {
                    self.view = "summary"
                    if self.selected == now.folder { self.load() } else { self.selected = now.folder }
                }
            } else {
                try? fm.moveItem(at: prev, to: prev.deletingLastPathComponent().appendingPathComponent("summary.md"))
                self.calls = loadCalls(in: Paths.calls)
                let log = (try? String(contentsOf: folder.appendingPathComponent("log.txt"), encoding: .utf8)) ?? ""
                let reasons = log.split(separator: "\n").suffix(30).filter { $0.contains("summary") || $0.contains("error") }
                self.failures[folder] = reasons.suffix(2).joined(separator: "\n")
                if self.selected == folder { self.load() }
            }
        }
    }
}

/// The folder's file number: a rename keeps it, so it finds a call renamed by its summary's slug.
func fileNumber(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int
}

/// Date · length · state of a call, for the lists.
func callCaption(_ call: CallEntry) -> String {
    [call.date?.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(uiLocale)),
     call.minutes.map { $0 < 1 ? String(localized: "<1 min") : String(localized: "\($0) min") },
     call.failed ? String(localized: "processing failed")
         : !call.hasTranscript ? String(localized: "processing, or not processed") : nil]
        .compactMap { $0 }.joined(separator: " · ")
}

struct CallsView: View {
    @ObservedObject var model: CallsModel

    var body: some View {
        NavigationSplitView {
            List(model.calls, selection: $model.selected) { call in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: call.title).lineLimit(2)
                    HStack(spacing: 4) {
                        Text(verbatim: callCaption(call)).font(.caption).foregroundStyle(call.failed ? .red : .secondary)
                        if call.hasSummary { Image(systemName: "text.quote").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .padding(.vertical, 2)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if let call = model.current {
                CallDetail(model: model, player: model.player, call: call)
            } else {
                Text("No recordings yet").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { model.reload() }
    }
}

private struct CallDetail: View {
    @ObservedObject var model: CallsModel
    @ObservedObject var player: CallPlayer
    let call: CallEntry
    /// Who writes a summary on request, from Settings → Summary; observed, so a writer chosen there
    /// shows here at once.
    @AppStorage("summary") private var writerSetting: String?
    private var writer: String { writerSetting ?? Settings.defaultSummary() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Picker("View", selection: $model.view) {
                    Text("Transcript").tag("transcript")
                    Text("Summary").tag("summary")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                if model.view == "transcript" {
                    TextField("Search", text: $model.query).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                }
                Spacer()
                if player.available {
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill") }
                        .help("Play or pause the call")
                }
                Button { NSWorkspace.shared.open(call.folder) } label: { Image(systemName: "folder") }
                    .help("Open the folder")
            }
            .padding(10)
            Divider()
            if model.view == "summary" { summary } else { transcript }
        }
        .navigationTitle(call.title)
    }

    @ViewBuilder private var transcript: some View {
        if model.lines.isEmpty {
            placeholder(call.failed ? String(localized: "processing failed")
                        : call.hasTranscript ? String(localized: "Nobody spoke") : String(localized: "processing, or not processed"))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(model.shownLines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Button(line.time) { player.play(from: line.seconds) }
                                .buttonStyle(.link).font(.caption.monospacedDigit())
                                .help("Play from here")
                            (Text(verbatim: line.speaker + ": ").bold().foregroundColor(color(line.speaker))
                                + Text(verbatim: line.text))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding()
            }
        }
    }

    @ViewBuilder private var summary: some View {
        if let text = model.summary {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(SummaryBlock.parse(text).enumerated()), id: \.offset) { _, block in
                        switch block {
                        case .title(let s): Text(markdown(s)).font(.title2.bold()).padding(.bottom, 4)
                        case .heading(let s): Text(markdown(s)).font(.headline).padding(.top, 8)
                        case .bullet(let s): HStack(alignment: .firstTextBaseline, spacing: 6) { Text(verbatim: "•"); Text(markdown(s)) }
                        case .text(let s): Text(markdown(s))
                        }
                    }
                    HStack {
                        Spacer()
                        writeButton(again: true)
                    }
                    .padding(.top, 16)
                    failure
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        } else {
            VStack(spacing: 12) {
                Text("No summary yet").font(.title3)
                if !call.hasTranscript {
                    Text("The summary is written from the transcript; there is none yet.").foregroundStyle(.secondary)
                } else {
                    writeButton(again: false)
                    failure
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Why the last summary asked for here was not written.
    @ViewBuilder private var failure: some View {
        if let failure = model.failures[call.folder], !failure.isEmpty {
            Text(verbatim: failure).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled)
        }
    }

    @ViewBuilder private func writeButton(again: Bool) -> some View {
        if model.processing.contains(call.folder.path) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Writing the summary: about 1.5 min per 30 min of a call").foregroundStyle(.secondary)
            }
        } else if writer == "none" {
            Text("Choose who writes the summary in Settings → Summary.").foregroundStyle(.secondary)
        } else {
            VStack(spacing: 4) {
                Button(again ? String(localized: "Write again") : String(localized: "Make summary")) { model.makeSummary(again: again) }
                    .controlSize(again ? .small : .large)
                if !again {
                    Text(String(localized: "By \(writerName(writer)).")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }

    private func writerName(_ writer: String) -> String {
        switch writer { case "claude": return "Claude Code"; case "codex": return "Codex"; default: return "API" }
    }

    /// Me in the accent color, each other speaker in a color of their own.
    private func color(_ speaker: String) -> Color {
        if speaker == "Я" || speaker == "Me" { return .accentColor }
        let palette: [Color] = [.orange, .green, .purple, .pink, .teal, .brown, .indigo, .red]
        let n = Int(speaker.filter(\.isNumber)) ?? 0
        return palette[n % palette.count]
    }
}
