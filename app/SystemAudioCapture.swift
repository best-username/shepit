import AVFoundation
import CoreAudio

private let noObject = AudioObjectID(kAudioObjectUnknown)

/// Records everything the Mac plays — all processes, mixed to mono — through a Core Audio
/// process tap (macOS 14.2+). Without the System Audio Recording permission the tap delivers
/// silence instead of an error, which is why `call --test` exists.
final class SystemAudioCapture {
    let meter = Meter()
    /// "system: N gaps filled, M ms" for the segment that just stopped.
    private(set) var report = ""
    private var tapID = noObject
    private var aggregateID = noObject
    private var procID: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private var gapFill = GapFill()
    private let queue = DispatchQueue(label: "callrec.system-audio")

    func start(writingTo url: URL) throws {
        report = ""
        let tap = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        tap.uuid = UUID()
        tap.name = "Shepit"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "create process tap")

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &description), "read tap format")
        guard let format = AVAudioFormat(streamDescription: &description) else {
            throw AudioError(description: "unsupported tap format")
        }

        // An aggregate device whose only stream is the tap, so input buffer 0 is the call audio.
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Shepit",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "create aggregate device")

        let file = try makeWriter(url, format: format)
        self.file = file
        self.format = format
        gapFill = GapFill()
        let meter = self.meter
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [unowned self] _, input, time, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input,
                                                deallocator: nil) else { return }
            if time.pointee.mFlags.contains(.sampleTimeValid) {
                let gap = self.gapFill.silence(before: time.pointee.mSampleTime, frames: Int(buffer.frameLength),
                                               rate: format.sampleRate)
                writeSilence(file, format: format, frames: gap)
            }
            meter.feed(buffer)
            try? file.write(from: buffer)
        }, "create IO proc")
        try check(AudioDeviceStart(aggregateID, procID), "start aggregate device")
    }

    /// Safe to call on a half-started capture.
    func stop() {
        if aggregateID != noObject {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != noObject { AudioHardwareDestroyProcessTap(tapID) }
        queue.sync {}  // let an in-flight write finish before closing the file
        if file != nil, let format { report = gapFill.report("system", rate: format.sampleRate) }
        file?.close()
        file = nil
        procID = nil
        aggregateID = noObject
        tapID = noObject
    }
}
