// The Mouse tab: a Logitech MX Master 3S, its settings and its buttons. mouse.m talks to the mouse.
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
    private var measuredSpeed: Int?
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
        // The helper measures a swipe by the pointer speed it found when it started.
        if let speed = state?.speed {
            if let measured = measuredSpeed, measured != speed, Helper.mouseButtons.on {
                Helper.mouseButtons.restart()
            }
            measuredSpeed = speed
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
                Section { again("No MX Master 3S found on Bluetooth", "Move the mouse to wake it up.") }
            case .failed:
                Section { again("The mouse did not answer", "Move it to wake it up. If that does not help, switch it off and on.") }
            case .found(let state):
                MouseSections(state: state)
            }
            if mouse.refused {
                Section { Problem(text: "The mouse did not take the change. Try once more.") }
            }
            ButtonSections()
        }
        .formStyle(.grouped)
        // macOS says that the window is seen only a moment after it opens.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in look() }
        .onAppear { look() }
    }

    private func again(_ problem: String, _ advice: String) -> some View {
        LabeledContent {
            Button("Try Again") { mouse.read() }
        } label: {
            Text(problem)
            Text(advice)
        }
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
            LabeledContent("Battery") { battery }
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

    @ViewBuilder private var battery: some View {
        if let percent = state.battery {
            HStack {
                if state.charging == true {
                    Text("Charging")
                }
                BatteryLevel(percent: percent)
            }
        } else {
            Text("-")
        }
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
                   in: Double(range.lowerBound)...Double(range.upperBound)) {
                EmptyView()
            } minimumValueLabel: {
                Text("Slower").font(.caption)
            } maximumValueLabel: {
                Text("Faster").font(.caption)
            } onEditingChanged: { editing in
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

// What a button can do. The names are those of mouse.m.
struct ButtonActions {
    static let free = [("missionControl", "Mission Control"), ("appExpose", "App Exposé"), ("showDesktop", "Show Desktop"),
                       ("apps", "Apps"), ("wheel", "Wheel: Clicks or Spins Freely"), ("nothing", "Nothing")]
    static let keys: [(title: String, actions: [(String, String)])] = [
        ("Windows", [("desktopLeft", "Desktop on the Left"), ("desktopRight", "Desktop on the Right"), ("nextApp", "Last Used App"),
                     ("tabLeft", "Tab on the Left"), ("tabRight", "Tab on the Right"), ("pageBack", "Back"), ("pageForward", "Forward")]),
        ("Editing", [("copy", "Copy"), ("paste", "Paste"), ("cut", "Cut"), ("undo", "Undo"), ("redo", "Redo"), ("zoomIn", "Zoom In"), ("zoomOut", "Zoom Out"),
                     ("screenshot", "Screenshot to Clipboard")]),
        ("Sound", [("playPause", "Play or Pause"), ("nextTrack", "Next Track"), ("previousTrack", "Previous Track"),
                   ("volumeUp", "Volume Up"), ("volumeDown", "Volume Down"), ("mute", "Mute")]),
    ]

    static func needsKeys(_ action: String) -> Bool {
        keys.contains { $0.actions.contains { $0.0 == action } }
    }

    static func title(_ action: String) -> String {
        (free + keys.flatMap(\.actions)).first { $0.0 == action }?.1 ?? action
    }
}

// The choices stay in this app's settings on this Mac. Without one a thumb gesture has its default, and any other button does what macOS does with it.
@MainActor
final class ButtonChoices: ObservableObject {
    static let shared = ButtonChoices()
    private static let key = "mouseActions"
    // Left and right pull the screen along with the hand, as on a trackpad.
    static let defaults = ["thumbClick": "missionControl", "thumbUp": "missionControl", "thumbDown": "appExpose",
                           "thumbLeft": "desktopRight", "thumbRight": "desktopLeft"]

    @Published private var choices = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]

    private var inUse: [String: String] {
        Self.defaults.merging(choices) { _, chosen in chosen }
    }

    // What the helper is started with.
    var words: [String] {
        inUse.map { "\($0)=\($1)" }.sorted()
    }

    var needKeys: Bool {
        inUse.values.contains(where: ButtonActions.needsKeys)
    }

    func choice(_ button: String) -> Binding<String> {
        Binding { self.choices[button] ?? "" } set: { action in
            self.choices[button] = action.isEmpty ? nil : action
            UserDefaults.standard.set(self.choices, forKey: Self.key)
            Helper.mouseButtons.restart()
        }
    }
}

struct ButtonSections: View {
    @ObservedObject private var helper = Helper.mouseButtons
    @ObservedObject private var buttons = ButtonChoices.shared

    var body: some View {
        Section {
            Toggle(isOn: $helper.on) {
                Text("Mouse Buttons")
                Text("Gives the buttons of an MX Master 3S these actions. Your choices stay on this Mac.")
            }
            if helper.needsPermission {
                LabeledContent {
                    Button("Open Input Monitoring…") { NSWorkspace.shared.open(inputMonitoringSettings) }
                } label: {
                    Problem(text: "Allow \(appName) in Input Monitoring settings, so it can read the buttons.")
                }
            }
            if helper.on && buttons.needKeys && !CGPreflightPostEventAccess() {
                LabeledContent {
                    Button("Open Accessibility Settings…") { NSWorkspace.shared.open(accessibilitySettings) }
                } label: {
                    Text("Changing desktops and pressing keys")
                    Text("These actions need \(appName) in Accessibility settings. The others work without.")
                }
            }
        } footer: {
            Text("Quit Logi Options+ first, because it uses the same buttons.")
        }
        Section("Thumb Button") {
            ButtonRow(title: "Click", symbol: "computermouse", button: "thumbClick")
            ButtonRow(title: "Hold and move up", symbol: "arrow.up", button: "thumbUp")
            ButtonRow(title: "Hold and move down", symbol: "arrow.down", button: "thumbDown")
            ButtonRow(title: "Hold and move left", symbol: "arrow.left", button: "thumbLeft")
            ButtonRow(title: "Hold and move right", symbol: "arrow.right", button: "thumbRight")
        }
        .disabled(!helper.on)
        Section("Other Buttons") {
            ButtonRow(title: "Back button", symbol: "chevron.backward", button: "back")
            ButtonRow(title: "Forward button", symbol: "chevron.forward", button: "forward")
            ButtonRow(title: "Wheel click", symbol: "circle.circle", button: "middle")
            ButtonRow(title: "Button behind the wheel", symbol: "button.programmable", button: "wheelButton")
        }
        .disabled(!helper.on)
    }
}

struct ButtonRow: View {
    @ObservedObject private var buttons = ButtonChoices.shared
    let title: String
    let symbol: String
    let button: String

    var body: some View {
        let usual = ButtonChoices.defaults[button].map { "Default: " + ButtonActions.title($0) } ?? "As Usual"
        Picker(selection: buttons.choice(button)) {
            Text(usual).tag("")
            Divider()
            ForEach(ButtonActions.free, id: \.0) { Text($0.1).tag($0.0) }
            ForEach(ButtonActions.keys, id: \.title) { group in
                Section("\(group.title) (presses keys)") {
                    ForEach(group.actions, id: \.0) { Text($0.1).tag($0.0) }
                }
            }
        } label: {
            Label(title, systemImage: symbol)
        }
    }
}
