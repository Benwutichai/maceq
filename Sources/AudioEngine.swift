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
/// on the current default output device.
final class AudioEngine {
    let processor = EQProcessor()
    private(set) var sampleRate = 48000.0
    private(set) var deviceName = ""
    /// Peak of the tapped signal since the UI last read it.
    let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "maceq.audio", qos: .userInteractive)

    init() { peak.initialize(to: 0) }

    static func defaultOutputDevice() throws -> AudioObjectID {
        try read(AudioObjectID(kAudioObjectSystemObject),
                 kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown))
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

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        description.name = "MacEQ Tap"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tapID), "สร้างตัวดักเสียงระบบ")

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacEQ",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "สร้างอุปกรณ์เสียงรวม")

        sampleRate = try read(aggregateID, kAudioDevicePropertyNominalSampleRate, Float64(48000))
        processor.reset()

        let processor = self.processor
        let peak = self.peak
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            _, inputData, _, outputData, _ in
            render(inputData, outputData, processor, peak)
        }, "สร้างตัวประมวลผลเสียง")

        useOnlyTapInput()
        try check(AudioDeviceStart(aggregateID, procID), "เริ่มเล่นเสียง")
    }

    /// Turns off the output device's own microphone streams (USB / Bluetooth headsets),
    /// leaving only the tap, which is always the last input stream.
    private func useOnlyTapInput() {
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
        guard count > 1 else { return }
        for i in 0..<count {
            raw.storeBytes(of: UInt32(i == count - 1 ? 1 : 0), toByteOffset: 12 + i * 4, as: UInt32.self)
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
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        peak.pointee = 0
    }
}

/// Audio-thread callback body: no allocation, no locks that can block.
private func render(_ inputData: UnsafePointer<AudioBufferList>,
                    _ outputData: UnsafeMutablePointer<AudioBufferList>,
                    _ processor: EQProcessor,
                    _ peak: UnsafeMutablePointer<Float>) {
    let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
    let output = UnsafeMutableAudioBufferListPointer(outputData)
    for buffer in output {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    guard let last = input.last, let lastData = last.mData?.assumingMemoryBound(to: Float.self) else { return }

    // The tap is interleaved stereo, or two mono buffers at the end of the list.
    var left = lastData, right = lastData
    var inStride = max(Int(last.mNumberChannels), 1)
    let frames = Int(last.mDataByteSize) / (MemoryLayout<Float>.size * inStride)
    if inStride >= 2 {
        right = lastData + 1
    } else if input.count >= 2, let other = input[input.count - 2].mData?.assumingMemoryBound(to: Float.self) {
        left = other
        inStride = 1
    }

    var outputChannels = 0
    for buffer in output { outputChannels += Int(buffer.mNumberChannels) }

    processor.refresh()
    var loudest = peak.pointee
    for frame in 0..<frames {
        let dryL = left[frame * inStride]
        let dryR = right[frame * inStride]
        loudest = max(loudest, abs(dryL), abs(dryR))
        let (voiceL, voiceR) = processor.removeVocal(dryL, dryR)
        let (l, r) = processor.limit(processor.process(voiceL, channel: 0),
                                     processor.process(voiceR, channel: 1))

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
