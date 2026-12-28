import SwiftUI

/// Brings the EQ window to the front at launch and when the app is opened again.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI creates the window just after this call.
        DispatchQueue.main.async { self.showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    private func showWindow() {
        guard let window = NSApp.windows.first(where: { $0.title == "MacEQ" }) else { return }
        window.collectionBehavior.insert(.moveToActiveSpace)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

@main
struct MacEQApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = Model()

    var body: some Scene {
        Window("MacEQ", id: "main") {
            ContentView(model: model)
        }
        .windowResizability(.contentSize)

        MenuBarExtra("MacEQ", systemImage: "slider.vertical.3") {
            MenuContent(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The panel under the menu bar icon. A panel rather than a menu, so it can hold sliders.
struct MenuContent: View {
    @ObservedObject var model: Model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("เปิดใช้งาน", isOn: Binding(get: { model.running }, set: { model.setRunning($0) }))
                .toggleStyle(.switch)
            Toggle("Bypass (ฟังเสียงเดิม)", isOn: $model.bypass)
            Toggle("คาราโอเกะ (ตัดเสียงร้อง)", isOn: $model.karaoke)
            Picker("Preset", selection: Binding(
                get: { model.currentPresetName },
                set: { name in model.presets.first { $0.name == name }.map(model.select) })) {
                if !model.presets.contains(where: { $0.gains == model.gains }) {
                    Text(model.currentPresetName).tag(model.currentPresetName)
                }
                ForEach(model.presets) { Text($0.name).tag($0.name) }
            }
            Divider()
            AppMixerView(model: model, nameWidth: 110)
            Divider()
            HStack {
                Button("เปิดหน้าต่าง EQ") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("ออกจาก MacEQ") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 400)
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                Toggle("เปิดใช้งาน", isOn: Binding(get: { model.running }, set: { model.setRunning($0) }))
                    .toggleStyle(.switch)
                Toggle("Bypass", isOn: $model.bypass)
                Spacer()
                Menu(model.currentPresetName) {
                    ForEach(model.presets) { preset in
                        Button(preset.name) { model.select(preset) }
                    }
                    Divider()
                    Button("บันทึกเป็น preset…") { newName = ""; naming = true }
                    Button("ลบ preset นี้") { model.deleteCurrentPreset() }
                        .disabled(!model.customPresets.contains { $0.gains == model.gains })
                }
                .frame(width: 180)
            }

            HStack(spacing: 10) {
                Toggle("คาราโอเกะ (ตัดเสียงร้อง)", isOn: $model.karaoke)
                    .toggleStyle(.switch)
                Slider(value: $model.vocalCut, in: 0...1.5)
                    .disabled(!model.karaoke)
                    .accessibilityLabel("ความแรงการตัดเสียงร้อง")
                Text("\(Int(model.vocalCut * 100))%")
                    .font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
                Toggle("เก็บเสียงกลอง", isOn: $model.keepDrums)
                    .disabled(!model.karaoke)
            }

            Text("EQ ของ \(model.outputName) — จำแยกตามอุปกรณ์เสียง")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            ResponseCurve(model: model)
                .frame(height: 130)

            HStack(alignment: .top, spacing: 6) {
                BandSlider(title: "Pre", value: $model.preamp)
                Divider().frame(height: 220)
                ForEach(0..<bandCount, id: \.self) { i in
                    BandSlider(title: label(bandFrequencies[i]), value: $model.gains[i])
                }
            }

            Divider()
            AppMixerView(model: model)
            Divider()

            HStack {
                ProgressView(value: min(model.level, 1))
                    .frame(width: 110)
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Toggle("เปิดตอน login", isOn: Binding(get: { model.launchAtLogin },
                                                     set: { model.setLaunchAtLogin($0) }))
                    .font(.caption)
            }

            HStack {
                Text("ถ้าเปิดเพลงแล้วเงียบ / แถบระดับเสียงไม่ขยับ ให้อนุญาต MacEQ ใน Privacy & Security › Screen & System Audio Recording")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("เปิด Settings") {
                    NSWorkspace.shared.open(URL(string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
                .controlSize(.small)
            }
        }
        .padding(18)
        .frame(width: 640)
        .alert("ตั้งชื่อ preset", isPresented: $naming) {
            TextField("ชื่อ", text: $newName)
            Button("บันทึก") { model.saveCurrent(as: newName) }
            Button("ยกเลิก", role: .cancel) {}
        }
    }

    private func label(_ hz: Double) -> String {
        hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
    }
}

/// One volume slider for each program that makes sound.
struct AppMixerView: View {
    @ObservedObject var model: Model
    var nameWidth: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("ความดังของแต่ละโปรแกรม").font(.headline)
            if model.apps.isEmpty {
                Text("ยังไม่มีโปรแกรมที่ส่งเสียง")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.apps.count <= 5 {
                rows
            } else {
                ScrollView { rows }.frame(height: 150)
            }
            if !model.running {
                Text("ปิดใช้งานอยู่ ทุกโปรแกรมจึงดังตามปกติ")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rows: some View {
        VStack(spacing: 6) {
            ForEach(model.apps) { app in
                let muted = model.muted.contains(app.id)
                HStack(spacing: 8) {
                    if let icon = app.icon {
                        Image(nsImage: icon).resizable().frame(width: 20, height: 20)
                    }
                    Text(app.name).lineLimit(1)
                        .foregroundStyle(app.playing ? .primary : .secondary)
                        .frame(width: nameWidth, alignment: .leading)
                    Button { model.toggleMute(app.id) } label: {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 20)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(muted ? "เปิดเสียง \(app.name)" : "ปิดเสียง \(app.name)")
                    Slider(value: Binding(get: { model.volume(of: app.id) },
                                          set: { model.setVolume($0, of: app.id) }), in: 0...2)
                        .accessibilityLabel("ความดังของ \(app.name)")
                    Text(muted ? "ปิด" : "\(Int((model.volume(of: app.id) * 100).rounded()))%")
                        .font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
                    Toggle("EQ", isOn: Binding(get: { !model.direct.contains(app.id) },
                                               set: { _ in model.toggleEQ(app.id) }))
                        .toggleStyle(.button).controlSize(.small)
                        .help("ให้ \(app.name) ผ่าน EQ และคาราโอเกะ")
                        .accessibilityLabel("\(app.name) ผ่าน EQ และคาราโอเกะ")
                }
                .disabled(!model.running)
            }
        }
    }
}

struct BandSlider: View {
    let title: String
    @Binding var value: Double
    private let range = -12.0...12.0

    var body: some View {
        VStack(spacing: 4) {
            Text(String(format: "%+.1f", value)).font(.caption2.monospacedDigit())
            GeometryReader { geo in
                let height = geo.size.height - 16
                let y = 8 + height * (1 - (value - range.lowerBound) / 24)
                ZStack {
                    Capsule().fill(.quaternary).frame(width: 4)
                    Path { p in
                        p.move(to: CGPoint(x: geo.size.width / 2, y: geo.size.height / 2))
                        p.addLine(to: CGPoint(x: geo.size.width / 2, y: y))
                    }
                    .stroke(Color.accentColor, lineWidth: 4)
                    Circle().fill(.white).shadow(radius: 2)
                        .frame(width: 16, height: 16)
                        .position(x: geo.size.width / 2, y: y)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let fraction = Double(1 - (drag.location.y - 8) / height)
                    let raw = range.lowerBound + 24 * min(max(fraction, 0), 1)
                    value = (raw * 2).rounded() / 2
                })
                .simultaneousGesture(TapGesture(count: 2).onEnded { value = 0 })
            }
            .frame(height: 180)
            Text(title).font(.caption)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityValue("\(value) dB")
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.5 : -0.5
            value = min(max(value + step, range.lowerBound), range.upperBound)
        }
    }
}

struct ResponseCurve: View {
    @ObservedObject var model: Model

    var body: some View {
        Canvas { context, size in
            let sampleRate = model.engine.sampleRate
            let filters = (0..<bandCount).map {
                Biquad.peaking(frequency: bandFrequencies[$0], gainDB: model.gains[$0],
                               q: bandQ, sampleRate: sampleRate)
            }
            func y(_ db: Double) -> Double { size.height * (0.5 - min(max(db, -18), 18) / 36) }

            var zero = Path()
            zero.move(to: CGPoint(x: 0, y: y(0)))
            zero.addLine(to: CGPoint(x: size.width, y: y(0)))
            context.stroke(zero, with: .color(.secondary.opacity(0.4)), lineWidth: 1)

            var curve = Path()
            for x in stride(from: 0.0, through: size.width, by: 2) {
                let hz = 20 * pow(1000, x / size.width)          // 20 Hz ... 20 kHz, log scale
                let db = model.preamp + filters.reduce(0) { $0 + $1.magnitudeDB(at: hz, sampleRate: sampleRate) }
                let point = CGPoint(x: x, y: y(db))
                x == 0 ? curve.move(to: point) : curve.addLine(to: point)
            }
            context.stroke(curve, with: .color(model.bypass ? .gray : .accentColor), lineWidth: 2)
        }
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("กราฟการตอบสนองความถี่")
    }
}
