import AppKit
import CoreAudio

/// A program known to Core Audio, with all the processes that play sound for it.
struct AudioApp: Identifiable, Equatable {
    let id: String                       // bundle identifier
    let name: String
    let icon: NSImage?
    var processes: [AudioObjectID]
    var playing: Bool

    static func == (a: AudioApp, b: AudioApp) -> Bool {
        a.id == b.id && a.processes == b.processes && a.playing == b.playing
    }
}

/// Browsers play sound from helper processes; this finds the app a helper works for.
/// Uses a system function that is not in the public headers, so fall back to the pid itself.
private let responsiblePID: (pid_t) -> pid_t = {
    typealias Function = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),        // RTLD_DEFAULT
                             "responsibility_get_pid_responsible_for_pid") else { return { $0 } }
    let function = unsafeBitCast(symbol, to: Function.self)
    return { pid in
        let owner = function(pid)
        return owner > 0 ? owner : pid
    }
}()

private func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    _ = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0) }
    return value
}

private func processObjects() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &objects) == noErr else { return [] }
    return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

/// Every app with an audio process, except this one. Background services are left out.
func scanAudioApps() -> [AudioApp] {
    var apps: [String: AudioApp] = [:]
    for object in processObjects() {
        let pid = property(object, kAudioProcessPropertyPID, pid_t(-1))
        guard pid > 0, pid != getpid(),
              let app = NSRunningApplication(processIdentifier: responsiblePID(pid))
                  ?? NSRunningApplication(processIdentifier: pid),
              let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier else { continue }
        let playing = property(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0
        if apps[id] == nil {
            apps[id] = AudioApp(id: id, name: app.localizedName ?? id, icon: app.icon,
                                processes: [], playing: false)
        }
        apps[id]!.processes.append(object)
        apps[id]!.playing = apps[id]!.playing || playing
    }
    return apps.values.map { app in
        var app = app
        app.processes.sort()
        return app
    }
    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}
