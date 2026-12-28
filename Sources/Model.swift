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
    /// Programs shown in the mixer.
    @Published private(set) var apps: [AudioApp] = []
    /// Volume 0...2 per bundle identifier; apps not listed play at 100 %.
    @Published private(set) var volumes: [String: Double]
    @Published private(set) var muted: Set<String>
    /// Apps that skip the EQ and karaoke.
    @Published private(set) var direct: Set<String>
    /// Name of the output device whose EQ is showing.
    @Published private(set) var outputName = ""
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var level = 0.0
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    let engine = AudioEngine()
    private let defaults = UserDefaults.standard
    private var meter: Timer?
    private var appScan: Timer?
    private var heard: Set<String> = []                      // made sound since launch
    private var restartWork: DispatchWorkItem?
    private var outputKey: String?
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

        volumes = defaults.dictionary(forKey: "appVolumes") as? [String: Double] ?? [:]
        muted = Set(defaults.stringArray(forKey: "mutedApps") ?? [])
        direct = Set(defaults.stringArray(forKey: "directApps") ?? [])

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
        appScan = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshApps() }
        }
    }

    /// Lists the programs making sound, and rebuilds the taps when one that needs
    /// its own volume has a process the running taps don't cover.
    private func refreshApps() {
        let all = scanAudioApps()
        for app in all where app.playing { heard.insert(app.id) }
        let visible = all.filter { heard.contains($0.id) || needsOwnTap($0.id) }
        if visible != apps { apps = visible }
        guard running else { return }
        let uncovered = all.contains { app in
            needsOwnTap(app.id)
                && !Set(app.processes).isSubset(of: engine.tapped.first { $0.id == app.id }?.processes ?? [])
        }
        if uncovered { start() }
    }

    /// Apps left at 100 % with EQ stay in the common tap. One already tapped on its own
    /// stays so, to avoid a gap in the sound each time its slider passes 100 %.
    private func separateApps() -> [(id: String, processes: [AudioObjectID], gain: Float, direct: Bool)] {
        let keep = Set(engine.tapped.map(\.id))
        return scanAudioApps()
            .filter { needsOwnTap($0.id) || keep.contains($0.id) }
            .sorted { needsOwnTap($0.id) && !needsOwnTap($1.id) }
            .map { ($0.id, $0.processes, Float(gain(of: $0.id)), direct.contains($0.id)) }
    }

    private func needsOwnTap(_ id: String) -> Bool { gain(of: id) != 1 || direct.contains(id) }

    func volume(of id: String) -> Double { volumes[id] ?? 1 }
    private func gain(of id: String) -> Double { muted.contains(id) ? 0 : volume(of: id) }

    func setVolume(_ value: Double, of id: String) {
        // The slider catches at 100 %, so it is easy to get back to.
        volumes[id] = abs(value - 1) < 0.04 ? nil : min(max(value, 0), 2)
        muted.remove(id)
        applyVolume(of: id)
    }

    func toggleMute(_ id: String) {
        if muted.remove(id) == nil { muted.insert(id) }
        applyVolume(of: id)
    }

    func toggleEQ(_ id: String) {
        if direct.remove(id) == nil { direct.insert(id) }
        defaults.set(Array(direct), forKey: "directApps")
        engine.setDirect(direct.contains(id), app: id)
        refreshApps()
    }

    private func applyVolume(of id: String) {
        defaults.set(volumes, forKey: "appVolumes")
        defaults.set(Array(muted), forKey: "mutedApps")
        engine.setGain(Float(gain(of: id)), app: id)
        apply()                                              // boosting needs the limiter
        refreshApps()
    }

    /// Only for the installed copy, and only once, so turning it off later sticks.
    private func enableLaunchAtLoginOnFirstRun() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"),
              !defaults.bool(forKey: "loginItemConfigured") else { return }
        defaults.set(true, forKey: "loginItemConfigured")
        setLaunchAtLogin(true)
    }

    /// Each output device keeps its own bands and preamp. One seen for the first
    /// time starts from whatever is set now.
    private func loadDeviceProfile() {
        guard let output = AudioEngine.currentOutput() else { return }
        outputName = output.name
        guard output.key != outputKey else { return }
        outputKey = output.key
        if let saved = profiles[output.key], saved.count == bandCount + 1 {
            gains = Array(saved.prefix(bandCount))
            preamp = saved[bandCount]
        } else {
            save()
        }
    }

    private var profiles: [String: [Double]] {
        defaults.dictionary(forKey: "deviceProfiles") as? [String: [Double]] ?? [:]
    }

    func start() {
        loadDeviceProfile()
        do {
            engine.apps = separateApps()
            try engine.start()
            running = true
            status = "กำลังปรับเสียงที่ออกทาง \(engine.deviceName)"
            apply()
            watchDevice()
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
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.running { self.start() } else { self.loadDeviceProfile() }
            }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Watches the current device for a new sample rate, or headphones going into the jack.
    private func watchDevice() {
        var rate = Self.address(kAudioDevicePropertyNominalSampleRate)
        var source = Self.address(kAudioDevicePropertyDataSource)
        source.mScope = kAudioObjectPropertyScopeOutput
        if watchedDevice != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &rate, .main, deviceChanged)
            AudioObjectRemovePropertyListenerBlock(watchedDevice, &source, .main, deviceChanged)
        }
        watchedDevice = (try? AudioEngine.defaultOutputDevice()) ?? AudioObjectID(kAudioObjectUnknown)
        AudioObjectAddPropertyListenerBlock(watchedDevice, &rate, .main, deviceChanged)
        AudioObjectAddPropertyListenerBlock(watchedDevice, &source, .main, deviceChanged)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func apply() {
        engine.processor.update(gainsDB: gains, preampDB: preamp, enabled: !bypass,
                                sampleRate: engine.sampleRate, karaoke: karaoke ? vocalCut : 0,
                                keepDrums: keepDrums, boost: volumes.values.contains { $0 > 1 })
        save()
    }

    private func save() {
        defaults.set(gains, forKey: "gains")
        defaults.set(preamp, forKey: "preamp")
        if let outputKey {
            var all = profiles
            all[outputKey] = gains + [preamp]
            defaults.set(all, forKey: "deviceProfiles")
        }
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
