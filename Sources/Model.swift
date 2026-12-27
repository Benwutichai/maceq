import AppKit
import CoreAudio
import ServiceManagement

struct Preset: Codable, Identifiable, Equatable {
    var name: String
    var gains: [Double]
    var id: String { name }
}

let builtInPresets: [Preset] = [
    Preset(name: "Flat",         gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    Preset(name: "คมชัด",        gains: [0, 0, -1, -2.5, -1, 0, 2, 4, 4, 3]),
    Preset(name: "Bass Boost",   gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
    Preset(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
    Preset(name: "Vocal / พูด",  gains: [-3, -2, -1, 1, 3, 4, 4, 2, 0, -1]),
    Preset(name: "Rock",         gains: [4, 3, 2, 0, -1, -1, 1, 3, 4, 4]),
    Preset(name: "Pop",          gains: [-1, 0, 1, 3, 4, 3, 1, 0, -1, -1]),
    Preset(name: "Jazz",         gains: [3, 2, 1, 2, -1, -1, 0, 1, 2, 3]),
    Preset(name: "Loudness",     gains: [5, 4, 1, 0, -1, 0, 0, 1, 4, 3]),
]

@MainActor
final class Model: ObservableObject {
    @Published var gains: [Double] { didSet { apply() } }
    @Published var preamp: Double { didSet { apply() } }
    @Published var bypass = false { didSet { apply() } }
    // Not saved: the app always starts with vocals on.
    @Published var karaoke = false { didSet { apply() } }
    @Published var vocalCut = 1.3 { didSet { apply() } }
    @Published var keepDrums = true { didSet { apply() } }
    @Published var customPresets: [Preset] { didSet { save() } }
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var level = 0.0
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    let engine = AudioEngine()
    private let defaults = UserDefaults.standard
    private var meter: Timer?
    private var restartWork: DispatchWorkItem?
    private var watchedDevice = AudioObjectID(kAudioObjectUnknown)
    private lazy var deviceChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        Task { @MainActor in self?.scheduleRestart() }
    }

    init() {
        let saved = defaults.array(forKey: "gains") as? [Double]
        gains = saved?.count == bandCount ? saved! : builtInPresets[0].gains
        preamp = defaults.double(forKey: "preamp")
        customPresets = defaults.data(forKey: "presets")
            .flatMap { try? JSONDecoder().decode([Preset].self, from: $0) } ?? []

        var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, deviceChanged)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleRestart() }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.stop() }
        }
        enableLaunchAtLoginOnFirstRun()
        start()
    }

    /// Only for the installed copy, and only once, so turning it off later sticks.
    private func enableLaunchAtLoginOnFirstRun() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"),
              !defaults.bool(forKey: "loginItemConfigured") else { return }
        defaults.set(true, forKey: "loginItemConfigured")
        setLaunchAtLogin(true)
    }

    func start() {
        do {
            try engine.start()
            running = true
            status = "กำลังปรับเสียงที่ออกทาง \(engine.deviceName)"
            apply()
            watchSampleRate()
            meter?.invalidate()
            meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let peak = Double(self.engine.peak.pointee)
                    self.engine.peak.pointee = 0
                    self.level = max(peak, self.level * 0.8)
                }
            }
        } catch {
            running = false
            status = error.localizedDescription
        }
    }

    func stop() {
        restartWork?.cancel()
        meter?.invalidate()
        engine.stop()
        running = false
        level = 0
        status = "ปิดอยู่ — เสียงออกตามปกติ"
    }

    func setRunning(_ on: Bool) { on ? start() : stop() }

    /// Device switches fire several notifications, so restart once after they settle.
    private func scheduleRestart() {
        guard running else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.start() } }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func watchSampleRate() {
        var addr = Self.address(kAudioDevicePropertyNominalSampleRate)
        if watchedDevice != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &addr, .main, deviceChanged)
        }
        watchedDevice = (try? AudioEngine.defaultOutputDevice()) ?? AudioObjectID(kAudioObjectUnknown)
        AudioObjectAddPropertyListenerBlock(watchedDevice, &addr, .main, deviceChanged)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func apply() {
        engine.processor.update(gainsDB: gains, preampDB: preamp, enabled: !bypass,
                                sampleRate: engine.sampleRate, karaoke: karaoke ? vocalCut : 0,
                                keepDrums: keepDrums)
        save()
    }

    private func save() {
        defaults.set(gains, forKey: "gains")
        defaults.set(preamp, forKey: "preamp")
        defaults.set(try? JSONEncoder().encode(customPresets), forKey: "presets")
    }

    var presets: [Preset] { builtInPresets + customPresets }
    var currentPresetName: String { presets.first { $0.gains == gains }?.name ?? "กำหนดเอง" }

    func select(_ preset: Preset) { gains = preset.gains }

    func saveCurrent(as name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !builtInPresets.contains(where: { $0.name == name }) else { return }
        customPresets.removeAll { $0.name == name }
        customPresets.append(Preset(name: name, gains: gains))
    }

    func deleteCurrentPreset() { customPresets.removeAll { $0.gains == gains } }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            status = "ตั้งเปิดตอน login ไม่ได้: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
