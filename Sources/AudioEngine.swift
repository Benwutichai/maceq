import AudioToolbox
import CoreAudio
import Foundation

struct AudioError: LocalizedError {
    let step: String
    let status: OSStatus
    var errorDescription: String? { "\(step) ไม่สำเร็จ (OSStatus \(status))" }
}

private func check(_ status: OSStatus, _ step: String) throws {
    if status != noErr { throw AudioError(step: step, status: status) }
}

private func address(_ selector: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                     _ initial: T) throws -> T {
    var addr = address(selector)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
    }
    try check(status, "อ่านค่าอุปกรณ์เสียง")
    return value
}

private func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
    let value: Unmanaged<CFString>? = try read(object, selector, nil)
    return (value?.takeRetainedValue() as String?) ?? ""
}

private func ownProcessObject() -> AudioObjectID {
    var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var pid = getpid()
    var object = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                               UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
    return object
}

/// Taps all system audio, mutes the original, and replays it through the EQ
/// on the current default output device. Apps with their own volume get their own tap.
final class AudioEngine {
    let processor = EQProcessor()
    private(set) var sampleRate = 48000.0
    private(set) var deviceName = ""
    /// Peak of the tapped signal since the UI last read it.
    let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)

    let mixer = TapMixer()
    /// Apps to tap separately; read by `start`.
    var apps: [(id: String, processes: [AudioObjectID], gain: Float, direct: Bool)] = []
    /// What the running taps were built with.
    private(set) var tapped: [(id: String, processes: Set<AudioObjectID>)] = []

    private var tapIDs: [AudioObjectID] = []
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "maceq.audio", qos: .userInteractive)

    init() { peak.initialize(to: 0) }

    static func defaultOutputDevice() throws -> AudioObjectID {
        try read(AudioObjectID(kAudioObjectSystemObject),
                 kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown))
    }

    /// Identifies what is being listened on. Some Macs keep one device for the speakers and
    /// the headphone jack and only change its data source, so that is part of the key.
    static func currentOutput() -> (key: String, name: String)? {
        guard let device = try? defaultOutputDevice(),
              let uid = try? readString(device, kAudioDevicePropertyDeviceUID),
              let name = try? readString(device, kAudioObjectPropertyName) else { return nil }
        var addr = address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let found = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &source) == noErr
        return (found ? "\(uid)/\(source)" : uid, name)
    }

    func start() throws {
        stop()
        do { try startThrowing() } catch { stop(); throw error }
    }

    private func startThrowing() throws {
        let output = try Self.defaultOutputDevice()
        let outputUID = try readString(output, kAudioDevicePropertyDeviceUID)
        deviceName = try readString(output, kAudioObjectPropertyName)

        // Our own output must be excluded from the tap, otherwise it would be muted and fed back.
        let me = ownProcessObject()
        guard me != kAudioObjectUnknown else { throw AudioError(step: "ระบุตัวแอปใน Core Audio", status: -1) }

        let separate = Array(apps.prefix(TapMixer.maxTaps - 1))
        // Tap 0 is everything else; then one tap per app, in the same order as `separate`.
        var descriptions = [CATapDescription(stereoGlobalTapButExcludeProcesses:
                                [me] + separate.flatMap(\.processes))]
        descriptions += separate.map { CATapDescription(stereoMixdownOfProcesses: $0.processes) }
        for description in descriptions {
            description.name = "MacEQ Tap"
            description.uuid = UUID()
            description.isPrivate = true
            description.muteBehavior = .mutedWhenTapped
            var tapID = AudioObjectID(kAudioObjectUnknown)
            try check(AudioHardwareCreateProcessTap(description, &tapID), "สร้างตัวดักเสียงระบบ")
            tapIDs.append(tapID)
        }
        mixer.reset(1, direct: false, tap: 0)
        for (i, app) in separate.enumerated() { mixer.reset(app.gain, direct: app.direct, tap: i + 1) }
        tapped = separate.map { ($0.id, Set($0.processes)) }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacEQ",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: descriptions.map { description -> [String: Any] in [
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ] },
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "สร้างอุปกรณ์เสียงรวม")

        sampleRate = try read(aggregateID, kAudioDevicePropertyNominalSampleRate, Float64(48000))
        processor.reset()

        let processor = self.processor
        let peak = self.peak
        let mixer = self.mixer
        let taps = descriptions.count
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            _, inputData, _, outputData, _ in
            render(inputData, outputData, taps, mixer, processor, peak)
        }, "สร้างตัวประมวลผลเสียง")

        useOnlyTapInputs(taps)
        try check(AudioDeviceStart(aggregateID, procID), "เริ่มเล่นเสียง")
    }

    /// Volume of one app that already has its own tap.
    func setGain(_ gain: Float, app id: String) {
        guard let i = tapped.firstIndex(where: { $0.id == id }) else { return }
        mixer.setGain(gain, tap: i + 1)
    }

    func setDirect(_ direct: Bool, app id: String) {
        guard let i = tapped.firstIndex(where: { $0.id == id }) else { return }
        mixer.setDirect(direct, tap: i + 1)
    }

    /// Turns off the output device's own microphone streams (USB / Bluetooth headsets),
    /// leaving only the taps, which are always the last input streams.
    private func useOnlyTapInputs(_ taps: Int) {
        guard let procID else { return }
        var addr = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr, size >= 16 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr else { return }
        let count = Int(raw.load(fromByteOffset: 8, as: UInt32.self))
        guard count > taps else { return }
        for i in 0..<count {
            raw.storeBytes(of: UInt32(i >= count - taps ? 1 : 0), toByteOffset: 12 + i * 4, as: UInt32.self)
        }
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, size, raw)
    }

    /// Destroying the tap restores the normal system audio path.
    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        for tapID in tapIDs { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapIDs = []
        tapped = []
        peak.pointee = 0
    }
}

/// Audio-thread callback body: no allocation, no locks that can block.
private func render(_ inputData: UnsafePointer<AudioBufferList>,
                    _ outputData: UnsafeMutablePointer<AudioBufferList>,
                    _ taps: Int,
                    _ mixer: TapMixer,
                    _ processor: EQProcessor,
                    _ peak: UnsafeMutablePointer<Float>) {
    let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
    let output = UnsafeMutableAudioBufferListPointer(outputData)
    for buffer in output {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    guard let last = input.last else { return }
    let lastChannels = max(Int(last.mNumberChannels), 1)
    let frames = min(Int(last.mDataByteSize) / (MemoryLayout<Float>.size * lastChannels), TapMixer.capacity)
    mixer.clear(frames: frames)

    // Each tap is one interleaved stereo buffer at the end of the list, in tap order.
    if lastChannels >= 2 {
        let first = input.count - taps
        guard first >= 0 else { return }
        for tap in 0..<taps {
            let buffer = input[first + tap]
            let n = Int(buffer.mNumberChannels)
            guard n >= 2, let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            mixer.add(tap: tap, left: data, right: data + 1, stride: n,
                      frames: min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * n)))
        }
    } else {
        // Or two mono buffers per tap.
        let channels = input.count >= taps * 2 ? 2 : 1
        let first = input.count - taps * channels
        guard first >= 0 else { return }
        for tap in 0..<taps {
            guard let l = input[first + tap * channels].mData?.assumingMemoryBound(to: Float.self),
                  let r = input[first + tap * channels + channels - 1].mData?.assumingMemoryBound(to: Float.self)
            else { continue }
            mixer.add(tap: tap, left: l, right: r, stride: 1, frames: frames)
        }
    }

    var outputChannels = 0
    for buffer in output { outputChannels += Int(buffer.mNumberChannels) }

    processor.refresh()
    var loudest = peak.pointee
    for frame in 0..<frames {
        let dryL = mixer.left[frame]
        let dryR = mixer.right[frame]
        let directL = mixer.directLeft[frame]
        let directR = mixer.directRight[frame]
        loudest = max(loudest, abs(dryL), abs(dryR), abs(directL), abs(directR))
        let (voiceL, voiceR) = processor.removeVocal(dryL, dryR)
        let (l, r) = processor.limit(processor.process(voiceL, channel: 0) + directL,
                                     processor.process(voiceR, channel: 1) + directR)

        var channel = 0
        for buffer in output {
            let n = Int(buffer.mNumberChannels)
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self), n > 0,
                  frame < Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * n) else {
                channel += n
                continue
            }
            for c in 0..<n {
                if outputChannels == 1 { data[frame * n + c] = (l + r) * 0.5 }
                else if channel == 0 { data[frame * n + c] = l }
                else if channel == 1 { data[frame * n + c] = r }
                channel += 1
            }
        }
    }
    peak.pointee = loudest
}
