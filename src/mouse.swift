// The Mouse tab: a Logitech MX Master 3S, its settings and its thumb button. mouse.m talks to the mouse.
import SwiftUI

let inputMonitoringSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!

// What the mouse answered. nil means that it gave no answer, never zero.
struct MouseState: Decodable, Equatable {
    var name: String?
    var battery: Int?
    var charging: Bool?
    var computer: Int?
    var computers: Int?
    var firmware: String?
    var speed: Int?
    var speedDefault: Int?
    var speedLowest: Int?
    var speedHighest: Int?
    var speedStep: Int?
    var wheel: String?
    var wheelReversed: Bool?
    var thumbWheelReversed: Bool?
}

@MainActor
final class Mouse: ObservableObject {
    static let shared = Mouse()
    private static let noPermission: Int32 = 75
    private static let noMouse: Int32 = 76

    enum Answer: Equatable {
        case none, notAllowed, notFound, failed
        case found(MouseState)
    }

    @Published private(set) var answer = Answer.none
    @Published private(set) var refused = false
    // The slider while it moves. nil shows what the mouse says.
    @Published var draggedSpeed: Double?
    // One question at a time, in order, so two changes cannot cross.
    private let queue = DispatchQueue(label: "mouse")

    func read(asking: Bool = false) {
        run(["--read"] + (asking ? ["--ask"] : []))
    }

    func set(_ name: String, to value: String) {
        run(["--set", name, value])
    }

    private func run(_ arguments: [String]) {
        guard let program = Bundle.main.url(forAuxiliaryExecutable: "mouse") else {
            return
        }
        queue.async {
            let process = Process()
            let output = Pipe()
            process.executableURL = program
            process.arguments = arguments
            process.standardOutput = output
            var data = Data()
            var status: Int32 = 1
            do {
                try process.run()
                data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                status = process.terminationStatus
            } catch {
                NSLog("FAILED: cannot start mouse: %@", error.localizedDescription)
            }
            let state = try? JSONDecoder().decode(MouseState.self, from: data)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.show(state, status: status, changing: arguments.first == "--set") } }
        }
    }

    private func show(_ state: MouseState?, status: Int32, changing: Bool) {
        refused = changing && status != 0
        draggedSpeed = nil
        switch status {
        case Self.noPermission: answer = .notAllowed
        case Self.noMouse: answer = .notFound
        default: answer = state.map { .found($0) } ?? .failed
        }
    }
}

struct MouseView: View {
    @ObservedObject private var mouse = Mouse.shared

    var body: some View {
        Form {
            switch mouse.answer {
            case .none:
                Section { LabeledContent("Looking for the mouse") { ProgressView().controlSize(.small) } }
            case .notAllowed:
                Section {
                    LabeledContent {
                        Button("Allow…") {
                            mouse.read(asking: true)
                            NSWorkspace.shared.open(inputMonitoringSettings)
                        }
                    } label: {
                        Text("Read the mouse")
                        Text("Allow \(appName) in Input Monitoring settings. It talks only to the mouse, not to the keyboard.")
                    }
                }
            case .notFound:
                Section { Text("No MX Master 3S found on Bluetooth. Move the mouse to wake it up.").foregroundStyle(.secondary) }
            case .failed:
                Section { Text("The mouse did not answer.").foregroundStyle(.secondary) }
            case .found(let state):
                MouseSections(state: state)
            }
            if mouse.refused {
                Section { Text("The mouse did not take the change.").foregroundStyle(.secondary) }
            }
            ThumbSections()
        }
        .formStyle(.grouped)
        // macOS says that the window is seen only a moment after it opens.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in look() }
        .onAppear { look() }
    }

    private func look() {
        if windowSeen {
            mouse.read()
        }
    }
}

struct MouseSections: View {
    let state: MouseState

    var body: some View {
        Section("Detected Mouse") {
            LabeledContent("Name", value: state.name ?? "-")
            LabeledContent("Battery", value: battery)
            LabeledContent("Paired computer in use", value: computer)
            LabeledContent("Firmware", value: state.firmware ?? "-")
        }
        Section {
            if let speed = state.speed, let lowest = state.speedLowest, let highest = state.speedHighest, let step = state.speedStep {
                SpeedRow(speed: speed, range: lowest...highest, step: step, usual: state.speedDefault)
            }
            if let wheel = state.wheel {
                Picker("Main wheel", selection: choice("wheel", wheel)) {
                    Text("Automatic").tag("automatic")
                    Text("Always clicks").tag("clicks")
                    Text("Always spins freely").tag("free")
                }
            }
            if let reversed = state.wheelReversed {
                Toggle("Reverse the main wheel", isOn: flag("wheelReversed", reversed))
            }
            if let reversed = state.thumbWheelReversed {
                Toggle("Reverse the thumb wheel", isOn: flag("thumbWheelReversed", reversed))
            }
        } header: {
            Text("Settings in the Mouse")
        } footer: {
            Text("Automatic clicks line by line and spins freely when you scroll fast.")
        }
    }

    private var battery: String {
        guard let percent = state.battery else {
            return "-"
        }
        return state.charging == true ? "\(percent)%, charging" : "\(percent)%"
    }

    private var computer: String {
        guard let computer = state.computer, let computers = state.computers else {
            return "-"
        }
        return "\(computer) of \(computers)"
    }

    private func choice(_ name: String, _ value: String) -> Binding<String> {
        Binding { value } set: { Mouse.shared.set(name, to: $0) }
    }

    private func flag(_ name: String, _ value: Bool) -> Binding<Bool> {
        Binding { value } set: { Mouse.shared.set(name, to: $0 ? "1" : "0") }
    }
}

// The mouse gets the new speed when the slider is let go, not at every step.
struct SpeedRow: View {
    let speed: Int
    let range: ClosedRange<Int>
    let step: Int
    let usual: Int?
    @ObservedObject private var mouse = Mouse.shared

    var body: some View {
        let shown = Int(mouse.draggedSpeed ?? Double(speed)) / step * step
        LabeledContent {
            Slider(value: Binding { mouse.draggedSpeed ?? Double(speed) } set: { mouse.draggedSpeed = $0 },
                   in: Double(range.lowerBound)...Double(range.upperBound)) { editing in
                if !editing && mouse.draggedSpeed != nil {
                    mouse.set("speed", to: String(shown))
                }
            }
            .accessibilityLabel("Pointer speed")
            .accessibilityValue("\(shown) DPI")
        } label: {
            Text("Pointer speed")
            Text("\(shown) DPI" + (usual.map { ", normally \($0)" } ?? ""))
        }
    }
}

struct ThumbSections: View {
    @ObservedObject private var thumb = Helper.thumbButton
    @AppStorage(thumbDesktopsKey) private var desktops = false

    var body: some View {
        Section {
            Toggle(isOn: $thumb.on) {
                Text("Thumb Button")
                Text("Click it, or hold it and move the mouse. Works without Logi Options+.")
            }
            if thumb.needsPermission {
                LabeledContent {
                    Button("Open Input Monitoring…") { NSWorkspace.shared.open(inputMonitoringSettings) }
                } label: {
                    Label("Allow \(appName) in Input Monitoring settings, so it can read this button.", systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            }
            GestureRow(symbol: "computermouse", gesture: "Click", action: "Mission Control")
            GestureRow(symbol: "arrow.up", gesture: "Hold and move up", action: "Mission Control")
            GestureRow(symbol: "arrow.down", gesture: "Hold and move down", action: "App Exposé")
            GestureRow(symbol: "arrow.left.and.right", gesture: "Hold and move left or right", action: desktops ? "Next desktop" : "Off")
        } footer: {
            Text("Quit Logi Options+ first, because it uses the same button.")
        }
        Section {
            Toggle(isOn: $desktops) {
                Text("Switch Desktops with the Thumb Button")
                Text("Only this needs \(appName) in Accessibility settings, because it presses Control and an arrow key for you.")
            }
            .disabled(!thumb.on)
            .onChange(of: desktops) { thumb.restart() }
            if desktops {
                Button("Open Accessibility Settings…") { NSWorkspace.shared.open(accessibilitySettings) }
            }
        }
    }
}

struct GestureRow: View {
    let symbol: String
    let gesture: String
    let action: String

    var body: some View {
        LabeledContent {
            Text(action)
        } label: {
            Label(gesture, systemImage: symbol)
        }
    }
}
