import AVFoundation

/// Records the input chosen in the settings (UserDefaults micDevice, a device UID) into a 16-bit CAF;
/// the system default — the AirPods mic when they are connected — when none is chosen or it is gone.
final class MicCapture {
    let meter = Meter()
    var onDeviceChange: (() -> Void)?
    private var engine: AVAudioEngine?
    private var file: AVAudioFile?
    private var observer: NSObjectProtocol?
    private var gapFill: (() -> GapFill)?
    private var rate: Double = 0
    /// "mic: N gaps filled, M ms" for the segment that just stopped.
    private(set) var report = ""
    /// The device being recorded, for the log.
    private(set) var deviceName = ""

    func start(writingTo url: URL) throws {
        report = ""
        let engine = AVAudioEngine()
        let input = engine.inputNode
        deviceName = "за замовчуванням"
        if let uid = UserDefaults.standard.string(forKey: "micDevice"), !uid.isEmpty {
            if let device = inputDevices().first(where: { $0.uid == uid }), let unit = input.audioUnit,
               var id = Optional(device.id),
               AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                    &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr {
                deviceName = device.name
            } else {
                deviceName = "за замовчуванням (обраного \(uid) немає)"
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioError(description: "no input device")
        }
        let file = try makeWriter(url, format: format)
        let meter = self.meter
        var gapFill = GapFill()
        self.gapFill = { gapFill }
        rate = format.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
            if when.isSampleTimeValid {
                writeSilence(file, format: format, frames: gapFill.silence(
                    before: Float64(when.sampleTime), frames: Int(buffer.frameLength), rate: format.sampleRate))
            }
            meter.feed(buffer)
            try? file.write(from: buffer)
        }
        try engine.start()
        // Choosing a device fires one configuration change right after start, with the engine still
        // running in the same format: restarting on it would loop. A real switch stops the engine or
        // changes the format; a new default device is also caught by Recorder's CoreAudio listeners.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            guard let engine, !engine.isRunning || engine.inputNode.outputFormat(forBus: 0) != format else { return }
            self?.onDeviceChange?()
        }
        self.engine = engine
        self.file = file
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if let gaps = gapFill?() { report = gaps.report("mic", rate: rate) }
        }
        engine = nil
        gapFill = nil
        file?.close()
        file = nil
    }
}
