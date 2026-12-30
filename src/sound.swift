// The Sound tab, and the helpers behind the volume keys and the thumb button.
import SwiftUI

let soundSettings = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!
let thumbDesktopsKey = "thumbDesktops"
let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

struct SoundView: View {
    @ObservedObject private var keys = Helper.volumeKeys

    var body: some View {
        Form {
            SoundSection(title: "Speakers", sound: .speakers, quiet: "speaker.fill", loud: "speaker.wave.3.fill")
            SoundSection(title: "Microphone", sound: .microphones, quiet: "mic.fill", loud: "mic.fill")
            Section {
                Toggle(isOn: $keys.on) {
                    Text("Volume Keys for Monitors")
                    Text("macOS ignores the volume keys while a monitor plays the sound. This makes them work there too.")
                }
                if keys.needsPermission {
                    LabeledContent {
                        Button("Open Accessibility Settings…") { NSWorkspace.shared.open(accessibilitySettings) }
                    } label: {
                        Label("Allow \(appName) in Accessibility settings, so it can catch these keys.", systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
            }
            Section {
                LabeledContent {
                    Button("Open Sound Settings…") { NSWorkspace.shared.open(soundSettings) }
                } label: {
                    Text("More in macOS")
                    Text("Balance, alert sounds and the input level.")
                }
            } footer: {
                Text("Apps with their own sound settings, such as Zoom, keep the device chosen there.")
            }
        }
        .formStyle(.grouped)
        // macOS says that the window is seen only a moment after it opens.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in askForVolume() }
        .task {
            while !Task.isCancelled {
                askForVolume()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // A monitor's own buttons change its volume too, and only asking shows it.
    private func askForVolume() {
        if windowSeen {
            DMSound.speakers.refresh()
        }
    }
}

struct SoundSection: View {
    @EnvironmentObject private var model: Model
    let title: String
    let sound: DMSound
    let quiet: String
    let loud: String

    var body: some View {
        Section(title) {
            let count = sound.devices.count
            if count == 0 {
                Text("Nothing connected")
                    .foregroundStyle(.secondary)
            } else if count <= 5 {
                DevicePicker(title: title, sound: sound)
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
            } else {
                DevicePicker(title: title, sound: sound)
            }
            if sound.reading {
                LabeledContent("Volume") { ProgressView().controlSize(.small) }
            } else if sound.volume >= 0 {
                Slider(value: volume, in: 0...100) {
                    Text("Volume")
                } minimumValueLabel: {
                    Image(systemName: quiet).imageScale(.small).accessibilityLabel("Quieter")
                } maximumValueLabel: {
                    Image(systemName: loud).imageScale(.large).accessibilityLabel("Louder")
                }
                .accessibilityLabel(spoken("Volume", title))
                .accessibilityValue("\(Int(sound.volume.rounded()))%")
            }
            if sound.canMute {
                Toggle("Mute", isOn: muted)
                    .accessibilityLabel(spoken("Mute", title))
            }
            if let problem = sound.problem {
                Text(problem)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var volume: Binding<Double> {
        Binding { sound.volume } set: { sound.volume = $0 }
    }

    private var muted: Binding<Bool> {
        Binding { sound.muted } set: { sound.muted = $0 }
    }
}

// Buttons in the window, a submenu in the menu bar.
struct DevicePicker: View {
    @EnvironmentObject private var model: Model
    let title: String
    let sound: DMSound
    var inMenu = false

    var body: some View {
        let screens = model.engine.screens
        Picker(selection: chosen) {
            ForEach(sound.devices, id: \.deviceID) { device in
                // For macOS sound to a monitor on USB-C is DisplayPort. The window names the cable the same way everywhere.
                let screen = screens.first { $0.name == device.name && device.connection == "DisplayPort" }
                let connection = screen?.connection ?? device.connection
                // No colors: a menu paints them as they are, and gray cannot be read on a dark one.
                Text("\(device.name), \(connection)")
                    .tag(device.deviceID)
            }
        } label: {
            Text(title)
            // A second line, so the closed menu shows what is in use.
            if inMenu, let device = sound.devices.first(where: { $0.deviceID == sound.chosen }) {
                Text(device.name)
            }
        }
    }

    private var chosen: Binding<UInt32> {
        Binding { sound.chosen } set: { sound.chosen = $0 }
    }
}

// A helper is a process of its own, because macOS answers the permission question once per process.
@MainActor
final class Helper: ObservableObject {
    static let volumeKeys = Helper(program: "volume-keys", setting: "volumeKeys", arguments: { ["--keys"] })
    static let thumbButton = Helper(program: "mouse", setting: "thumbButton", arguments: { ["--thumb"] + (UserDefaults.standard.bool(forKey: thumbDesktopsKey) ? ["--desktops"] : []) })
    private static let noPermission: Int32 = 75
    @Published private(set) var needsPermission = false
    private var helper: Process?
    private let program: String
    private let setting: String
    private let arguments: () -> [String]

    @Published var on: Bool {
        didSet {
            UserDefaults.standard.set(on, forKey: setting)
            restart()
        }
    }

    private init(program: String, setting: String, arguments: @escaping () -> [String]) {
        self.program = program
        self.setting = setting
        self.arguments = arguments
        on = UserDefaults.standard.bool(forKey: setting)
    }

    func restart() {
        stop()
        start(asking: true)
    }

    func start(asking: Bool = false) {
        guard on, helper == nil else {
            return
        }
        let process = Process()
        process.executableURL = Bundle.main.url(forAuxiliaryExecutable: program)
        process.arguments = arguments() + (asking ? ["--ask"] : [])
        process.terminationHandler = { ended in
            DispatchQueue.main.async { MainActor.assumeIsolated { self.ended(ended) } }
        }
        do {
            try process.run()
        } catch {
            NSLog("FAILED: cannot start %@: %@", program, error.localizedDescription)
            return
        }
        helper = process
        // Without the permission it ends within a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if self.helper === process, process.isRunning {
                self.needsPermission = false
            }
        }
    }

    func stop() {
        needsPermission = false
        helper?.terminate()
        helper = nil
    }

    private func ended(_ process: Process) {
        guard helper === process else {
            return
        }
        needsPermission = process.terminationStatus == Self.noPermission
        // It stays `helper` until the next try, so switching off and on never leaves two tries waiting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if self.helper === process {
                self.helper = nil
                self.start()
            }
        }
    }
}
