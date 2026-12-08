import CoreAudio
import Foundation

/// One recording into one call folder as segments: system-N.caf + mic-N.caf. A new segment
/// starts whenever the default input or output device changes (AirPods connected, ...), so
/// both files of a segment start together and the pipeline can line them up.
class Recorder {
    let folder: URL
    let started = Date()
    let system = SystemAudioCapture()
    let mic = MicCapture()
    private(set) var segment = 0
    private var pendingRestart: DispatchWorkItem?
    private var listeners: [(selector: AudioObjectPropertySelector, block: AudioObjectPropertyListenerBlock)] = []
    /// Called on the main queue when the capture does not come back after a device switch.
    var onLost: ((String) -> Void)?
    /// Seconds between restart attempts after a failed one; the selftest shortens it.
    var retryDelay: TimeInterval = 2

    init(folder: URL) {
        self.folder = folder
    }

    func start() throws {
        try startSegment()
        mic.onDeviceChange = { [weak self] in self?.scheduleRestart() }
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = Self.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRestart() }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr {
                listeners.append((selector, block))
            }
        }
    }

    func stop() {
        pendingRestart?.cancel()
        for listener in listeners {
            var address = Self.address(listener.selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener.block)
        }
        listeners = []
        stopCaptures()
    }

    /// Stops both captures and logs how much lost audio each segment got back as silence.
    private func stopCaptures() {
        mic.stop()
        system.stop()
        let reports = [system.report, mic.report].filter { !$0.isEmpty }
        if !reports.isEmpty { appendLog(folder, "segment \(segment): " + reports.joined(separator: "; ")) }
    }

    func startSegment() throws {
        segment += 1
        do {
            try system.start(writingTo: folder.appendingPathComponent("system-\(segment).caf"))
        } catch {
            system.stop()
            throw error
        }
        let micURL = folder.appendingPathComponent("mic-\(segment).caf")
        do {
            try mic.start(writingTo: micURL)
        } catch {
            mic.stop()
            try? FileManager.default.removeItem(at: micURL)
            appendLog(folder, "warning: mic: \(error)")
        }
        appendLog(folder, "segment \(segment): started, mic: \(mic.deviceName)")
    }

    /// A device switch fires several notifications in a row; restart once they settle. A failed
    /// restart is tried twice more, then reported through onLost: left alone, the app would show
    /// a live recording that captures nothing.
    func scheduleRestart(attempt: Int = 1) {
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stopCaptures()
            do {
                try self.startSegment()
            } catch {
                appendLog(self.folder, "warning: segment \(self.segment) did not start: \(error)")
                if attempt < 3 { self.scheduleRestart(attempt: attempt + 1) } else { self.onLost?("\(error)") }
            }
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 1 ? 0.5 : retryDelay), execute: work)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
