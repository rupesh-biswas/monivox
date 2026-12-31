// What people see: the main window, the menu bar menu and the test cards.
import SwiftUI

let appName = "MoniVox"
let menuBarIconKey = "menuBarIcon"
let displaySettings = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!

extension DMScreen: Identifiable {
    public var id: UInt32 { displayID }
}

// A window that is closed or covered needs no work.
@MainActor var windowSeen: Bool {
    NSApp.windows.contains { $0.canBecomeMain && $0.occlusionState.contains(.visible) }
}

@MainActor
final class Model: ObservableObject {
    let engine = DMEngine.shared
    // Monitors whose settings are unfolded.
    @Published var unfolded: Set<String> = []
    @Published var moveRefused = false

    // The menu must always be ready to open. While it is open nothing may change in it, or macOS shuts its submenus.
    init(forWindow: Bool = false) {
        var menuOpen = false
        for change in [DMEngine.changed, NSWindow.didChangeOcclusionStateNotification,
                       NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            NotificationCenter.default.addObserver(forName: change, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    if change == NSMenu.didBeginTrackingNotification {
                        menuOpen = true
                    }
                    if change == NSMenu.didEndTrackingNotification {
                        menuOpen = false
                    }
                    if !menuOpen && (!forWindow || windowSeen) {
                        self?.objectWillChange.send()
                    }
                }
            }
        }
        if !forWindow {
            // Batteries report no change here, and an old level must not stay in the menu.
            let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    if !menuOpen {
                        self?.objectWillChange.send()
                    }
                }
            }
            timer.tolerance = 60
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    var auto: Binding<Bool> {
        Binding { self.engine.autoOn } set: { self.engine.autoOn = $0 }
    }

    var pace: Binding<Double> {
        Binding { self.engine.pace } set: { self.engine.pace = $0 }
    }

    // Eyes judge light in ratios, so the slider moves in doublings.
    var light: Binding<Double> {
        Binding { log2(self.engine.nits) } set: { self.engine.setAllNits(exp2($0)) }
    }

    var lightRange: ClosedRange<Double> {
        log2(engine.lowestNits)...log2(engine.highestNits)
    }

    var lightPercent: Double {
        let range = lightRange
        return 100 * (log2(engine.nits) - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    var room: String {
        let lux = engine.lux
        if lux < 0 {
            return "No reading"
        }
        let word = lux < 10 ? "Dark" : lux < 100 ? "Dim" : lux < 500 ? "Normal" : "Bright"
        return "\(word), \(Int(lux.rounded())) lux"
    }

    var status: String {
        if engine.mode == .default {
            return "\(appName) leaves your screens alone. Sound and volume keys still work."
        }
        if !engine.matching {
            return "This Mac is using its own settings. Matching starts when you connect a monitor."
        }
        if engine.mode == .match && !engine.autoOn {
            return "Brightness stays where you set it."
        }
        if engine.lux < 0 {
            let lidOpen = engine.screens.contains { $0.builtIn }
            return (lidOpen ? "The light sensor gives no reading." : "The light sensor is in the closed lid.") + " Brightness stays where it is."
        }
        if engine.fading {
            return "Adjusting slowly to the new light."
        }
        if engine.waiting {
            return "The light changed. Waiting to see if it lasts."
        }
        if engine.mode == .best {
            return "Every screen is at its best for this room."
        }
        if let name = engine.limitingScreen {
            return "Matched to the room. \(name) is at its brightest, so the others stop there too."
        }
        return "Matched to the room."
    }

    // Choosing the mode that is on already starts it afresh.
    func mode(_ mode: DMMode) -> Binding<Bool> {
        Binding { self.engine.mode == mode } set: { _ in
            if self.engine.mode != mode {
                self.engine.mode = mode
            } else if mode != .default {
                self.engine.setAllAutomatically()
            }
        }
    }

    // Without a monitor the Mac has its own settings anyway, but Default can always be left.
    var canChoose: Bool {
        engine.matching || engine.mode == .default
    }

    var modeInWords: String {
        switch engine.mode {
        case .best: "Each screen on its own: as bright as it can be in this room, in its own colors. Choose Best View again to undo changes made by hand."
        case .default: "Every screen has the settings from before \(appName). Your match and your changes are kept for later."
        default: "All screens are equally bright and follow the light in the room. Choose Auto Set again to undo changes made by hand."
        }
    }

    func summary(_ screens: [DMScreen]) -> String {
        if screens.contains(where: \.busy) {
            return "Detecting…"
        }
        let monitors = screens.filter { !$0.builtIn }
        if monitors.isEmpty {
            return "Only this Mac found."
        }
        let mac = screens.count > monitors.count ? "this Mac and " : ""
        let count = monitors.count == 1 ? "1 monitor" : "\(monitors.count) monitors"
        let backlights = screens.filter { !$0.softwareOnly && $0.setting != nil }.count
        return "Found \(mac)\(count). Backlight control works on \(backlights) of \(screens.count) screens."
    }
}

let tabKey = "tab"
let tabs = [("screens", "Screens"), ("sound", "Sound"), ("mouse", "Mouse"), ("keyboard", "Keyboard"), ("general", "General")]

struct MainView: View {
    @AppStorage(tabKey) private var tab = "screens"

    var body: some View {
        TabView(selection: $tab) {
            Tab("Screens", systemImage: "display", value: "screens") { ScreensView() }
            Tab("Sound", systemImage: "speaker.wave.2", value: "sound") { SoundView() }
            Tab("Mouse", systemImage: "computermouse", value: "mouse") { MouseView() }
            Tab("Keyboard", systemImage: "keyboard", value: "keyboard") { KeyboardView() }
            Tab("General", systemImage: "gearshape", value: "general") { GeneralView() }
        }
        .frame(minWidth: 520, minHeight: 360)
        .modifier(UpdateAnswer())
    }
}

// What is about the app itself, not about one kind of device.
struct GeneralView: View {
    @AppStorage(menuBarIconKey) private var menuBarIcon = true

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $menuBarIcon) {
                    Text("Show in menu bar")
                    Text("Without it, open \(appName) from Spotlight.")
                }
            }
            Section("Updates") { UpdateRows() }
        }
        .formStyle(.grouped)
    }
}

struct Problem: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
    }
}

struct ScreensView: View {
    @EnvironmentObject private var model: Model

    var body: some View {
        let screens = model.engine.screens
        let busy = screens.contains(where: \.busy)
        Form {
            Section {
                VStack(spacing: 8) {
                    HStack {
                        ModeButton(mode: .match, title: "Auto Set", purpose: "Easy on the eyes", spoken: "Auto Set All Screens", symbol: "wand.and.stars")
                            .disabled(busy)
                        ModeButton(mode: .best, title: "Best View", purpose: "Each at its best", spoken: "Best View for All Screens", symbol: "sparkles.tv")
                            .disabled(busy)
                        ModeButton(mode: .default, title: "Default", purpose: "As before \(appName)", spoken: "Reset All to Default", symbol: "arrow.uturn.backward")
                    }
                    Text(model.modeInWords)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.vertical, 4)
            } footer: {
                Text(model.status)
            }
            Section {
                if model.engine.mode == .match {
                    Toggle(isOn: model.auto) {
                        Text("Auto Brightness")
                        Text("Keeps every screen matched to the light in the room, and learns from your changes.")
                    }
                }
                LabeledContent("Room light", value: model.room)
                if model.engine.matching {
                    if model.engine.mode == .match {
                        LightSlider(title: "All screens", owner: nil, value: model.light, range: model.lightRange, percent: model.lightPercent)
                    }
                    Picker("Follow light changes", selection: model.pace) {
                        Text("Slowly").tag(2.0)
                        Text("Normally").tag(1.0)
                        Text("Quickly").tag(0.5)
                    }
                    .disabled(model.engine.mode == .match && !model.engine.autoOn)
                }
            }
            Section("Detected Screens") {
                Arrangement(screens: screens)
                LabeledContent {
                } label: {
                    Text(model.summary(screens))
                    if screens.count > 1 {
                        Text("Drag a screen to where it stands on your desk.")
                    }
                }
            }
            ForEach(screens) { screen in
                ScreenSection(screen: screen, matching: model.engine.matching)
            }
            Section {
                LabeledContent {
                    Button("Show Test Cards") { TestCards.toggle() }
                } label: {
                    Text("Compare by eye")
                    Text("Puts the same white page on every screen. Click a page to close them.")
                }
                LabeledContent {
                    Button("Open Display Settings…") { NSWorkspace.shared.open(displaySettings) }
                } label: {
                    Text("More in macOS")
                    Text("Resolution, refresh rate, arrangement, color profile and Night Shift.")
                }
            } footer: {
                Text("Quitting puts every screen back to its earlier brightness and color. Monitor Settings stay as they are.")
            }
        }
        .formStyle(.grouped)
    }
}

// Every screen has the same controls, so VoiceOver also needs to hear whose they are.
func spoken(_ title: String, _ owner: String?) -> String {
    owner.map { "\(title), \($0)" } ?? title
}

struct ModeButton: View {
    @EnvironmentObject private var model: Model
    let mode: DMMode
    let title: String
    let purpose: String
    let spoken: String
    let symbol: String

    var body: some View {
        Toggle(isOn: model.mode(mode)) {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.title2).frame(height: 26)
                Text(title).font(.headline)
                Text(purpose).font(.caption)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
        .toggleStyle(.button)
        .disabled(!model.canChoose)
        .accessibilityLabel(spoken)
        .accessibilityHint(purpose)
    }
}

struct LightSlider: View {
    let title: String
    let owner: String?
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let percent: Double

    var body: some View {
        Slider(value: value, in: range) {
            Text(title)
        } minimumValueLabel: {
            Image(systemName: "sun.min").accessibilityLabel("Dimmer")
        } maximumValueLabel: {
            Image(systemName: "sun.max").accessibilityLabel("Brighter")
        }
        .accessibilityLabel(spoken(title, owner))
        .accessibilityValue("\(Int(percent.rounded()))%")
    }
}

// The screens as they stand on the desk, each with its current setting. Dragging one moves it in macOS too.
struct Arrangement: View {
    @EnvironmentObject private var model: Model
    let screens: [DMScreen]
    @GestureState private var dragged: (id: UInt32, by: CGSize)?

    var body: some View {
        let desk = screens.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        GeometryReader { space in
            // The room around the screens lets one be dragged past the others.
            let scale = min(space.size.width / desk.width, space.size.height / desk.height) * (screens.count > 1 ? 0.8 : 1)
            let left = (space.size.width - desk.width * scale) / 2
            let top = (space.size.height - desk.height * scale) / 2
            ForEach(screens) { screen in
                let moving = dragged?.id == screen.id
                VStack(spacing: 2) {
                    Text(screen.name).font(.caption)
                    Text(screen.setting ?? "-").font(.headline)
                    Text(screen.connection).font(.caption2).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(4)
                .frame(width: screen.frame.width * scale - 4, height: screen.frame.height * scale - 4)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(moving ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary)) }
                .contentShape(Rectangle())
                .pointerStyle(screens.count > 1 ? .grabIdle : nil)
                .offset(moving ? dragged!.by : .zero)
                .gesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .global)
                        .updating($dragged) { drag, state, _ in state = (screen.id, drag.translation) }
                        .onEnded { drag in
                            let distance = CGSize(width: drag.translation.width / scale, height: -drag.translation.height / scale)
                            model.moveRefused = !model.engine.moveScreen(screen.id, by: distance)
                        },
                    including: screens.count > 1 ? .all : .none
                )
                .position(x: left + (screen.frame.midX - desk.minX) * scale, y: top + (desk.maxY - screen.frame.midY) * scale)
                .zIndex(moving ? 1 : 0)
            }
        }
        .frame(height: 140)
        .accessibilityHidden(true)
        .alert("macOS didn’t move the screen.", isPresented: $model.moveRefused) {} message: {
            Text("It can refuse while another app is in full screen. Leave full screen there and try again.")
        }
    }
}

struct ScreenSection: View {
    @EnvironmentObject private var model: Model
    let screen: DMScreen
    let matching: Bool
    private let engine = DMEngine.shared

    var body: some View {
        Section {
            LabeledContent {
                if screen.busy {
                    ProgressView().controlSize(.small)
                }
                let title = engine.mode == .best ? "Best View" : "Auto Set"
                Button(title) { engine.setAutomatically(screen.name) }
                    .disabled(!matching || screen.busy)
                    .accessibilityLabel(spoken(title, screen.name))
                    .help(engine.mode == .best ? "Detect this screen again and set it to its best" : "Detect this screen again and set it to match the others")
            } label: {
                Label {
                    Text(screen.name)
                    Text("\(screen.connection), \(screen.picture)")
                    Text(control)
                } icon: {
                    Image(systemName: screen.builtIn ? "laptopcomputer" : "display")
                }
            }
            if let problem = screen.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
            LabeledContent("Highest resolution", value: screen.highest ?? "-")
            if matching {
                LabeledContent("Set to", value: setting)
                LightSlider(title: "Brightness", owner: screen.name, value: brightness, range: min(screen.lowestPercent, screen.percent)...100, percent: screen.percent)
                warmthSlider
                    .accessibilityLabel(spoken("Warmth", screen.name))
                    .accessibilityValue("\(screen.warmth)")
                if screen.builtIn {
                    Toggle(isOn: trueTone) {
                        Text("True Tone")
                        Text("Shifts this Mac’s white with the light in the room. The other screens can’t follow that.")
                    }
                } else if !screen.softwareOnly {
                    DisclosureGroup(isExpanded: unfolded) {
                    } label: {
                        // SwiftUI gives this group no press action, so VoiceOver could not open it.
                        Text("Monitor Settings")
                            .accessibilityLabel(spoken("Monitor Settings", screen.name))
                            .accessibilityAction { unfolded.wrappedValue.toggle() }
                            .onTapGesture { unfolded.wrappedValue.toggle() }
                    }
                    // Inside the group the form would draw these rows without lines and clip the first one.
                    if unfolded.wrappedValue {
                        MonitorSettings(screen: screen)
                    }
                }
            }
        }
    }

    private var control: String {
        if screen.builtIn {
            return matching
                ? "Backlight control works. macOS auto-brightness is off meanwhile."
                : "Backlight control works"
        }
        if screen.busy {
            return "Checking backlight control…"
        }
        if screen.softwareOnly {
            return matching ? "No backlight control, so this Mac dims its picture" : "No backlight control"
        }
        return "Backlight control works"
    }

    private var setting: String {
        guard let now = screen.setting else {
            return "-"
        }
        let how = screen.adjusted ? "by hand" : "automatically"
        guard let before = screen.before else {
            return "\(now) \(how)"
        }
        return "\(now) \(how), was \(before)"
    }

    private var brightness: Binding<Double> {
        Binding { screen.percent } set: { engine.setPercent($0, forScreen: screen.name) }
    }

    private var warmth: Binding<Double> {
        Binding { Double(screen.warmth) } set: { engine.setWarmth(Int($0.rounded()), forScreen: screen.name) }
    }

    private var unfolded: Binding<Bool> {
        Binding { model.unfolded.contains(screen.name) } set: { unfold in
            if unfold {
                model.unfolded.insert(screen.name)
            } else {
                model.unfolded.remove(screen.name)
            }
        }
    }

    private var trueTone: Binding<Bool> {
        Binding { screen.trueTone } set: { engine.setTrueTone($0) }
    }

    private var warmthSlider: some View {
        Slider(value: warmth, in: -15...15, neutralValue: 0) {
            Text("Warmth")
        } minimumValueLabel: {
            Text("Cooler")
        } maximumValueLabel: {
            Text("Warmer")
        }
    }
}

// What the monitor lists and answers itself. Read when the group opens, because that takes a few seconds.
struct MonitorSettings: View {
    let screen: DMScreen
    private let engine = DMEngine.shared

    var body: some View {
        if let options = screen.options {
            ForEach(options, id: \.code) { option in
                if let choices = option.choices {
                    Picker(selection: number(option)) {
                        ForEach(choices, id: \.self) { Text(option.name(of: $0)).tag($0.doubleValue) }
                    } label: {
                        title(option)
                    }
                    .accessibilityLabel(spoken(option.title, screen.name))
                } else {
                    LabeledContent {
                        slider(option)
                            .accessibilityLabel(spoken(option.title, screen.name))
                            .accessibilityValue("\(option.value)")
                        Text("\(option.value)")
                            .monospacedDigit()
                            .frame(minWidth: 28, alignment: .trailing)
                            .accessibilityHidden(true)
                    } label: {
                        title(option)
                    }
                }
            }
            if options.isEmpty {
                Text("This monitor gave no answer. Close this group and open it again to retry.")
            }
        } else {
            LabeledContent("Reading the monitor’s settings…") {
                ProgressView().controlSize(.small)
            }
        }
        Text("The monitor stores these itself, so they stay after you quit. Auto Set and Default put them back.")
            .foregroundStyle(.secondary)
            .onAppear { engine.readOptions(screen.name) }
    }

    @ViewBuilder private func title(_ option: DMOption) -> some View {
        Text(option.title)
        if let before = option.before {
            Text("was \(option.name(of: before))")
        }
    }

    @ViewBuilder private func slider(_ option: DMOption) -> some View {
        let range = 0...Double(option.most)
        if option.step > 0 {
            Slider(value: number(option), in: range, step: Double(option.step))
        } else {
            Slider(value: number(option), in: range)
        }
    }

    private func number(_ option: DMOption) -> Binding<Double> {
        Binding { Double(option.value) } set: { engine.setOption(option.code, to: Int($0.rounded()), forScreen: screen.name) }
    }
}

struct MenuContent: View {
    @EnvironmentObject private var model: Model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("Room Light: \(model.room)")
        Toggle("Auto Brightness", isOn: model.auto)
            .disabled(model.engine.mode != .match)
        Divider()
        Toggle("Auto Set All Screens", isOn: model.mode(.match)).disabled(!model.canChoose)
        Toggle("Best View for All Screens", isOn: model.mode(.best)).disabled(!model.canChoose)
        Toggle("Reset All to Default", isOn: model.mode(.default)).disabled(!model.canChoose)
        Divider()
        DevicePicker(title: "Speakers", sound: .speakers, inMenu: true)
        DevicePicker(title: "Microphone", sound: .microphones, inMenu: true)
        let charged = (InputDevice.connected(.mouse) + InputDevice.connected(.keyboard)).filter { $0.battery != nil }
        if charged.isEmpty {
            Divider()
        } else {
            // A section brings its own lines.
            Section("Batteries") {
                ForEach(charged, id: \.self) { device in
                    Text("\(device.name): \(device.battery!.percent)%" + (device.battery!.low ? ", low" : ""))
                }
            }
        }
        Button("Open \(appName)") { open() }
        Button("Check for Updates…") {
            open()
            Updates.shared.check()
        }
        Divider()
        Button("Quit \(appName)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func open() {
        openWindow(id: "main")
        NSApp.activate()
    }
}

// The same white page on every screen, to judge the match by eye.
@MainActor
enum TestCards {
    private static var windows: [NSWindow] = []

    static func toggle() {
        if !windows.isEmpty {
            windows.forEach { $0.close() }
            windows = []
            return
        }
        for screen in NSScreen.screens {
            let area = screen.visibleFrame
            let card = area.insetBy(dx: area.width * 0.3, dy: area.height * 0.2)
            let window = NSWindow(contentRect: card, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: TestCard())
            window.orderFront(nil)
            windows.append(window)
        }
    }
}

struct TestCard: View {
    var body: some View {
        Text("The quick brown fox jumps over the lazy dog.")
            .font(.title)
            .multilineTextAlignment(.center)
            .foregroundStyle(.black)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.white)
            .contentShape(Rectangle())
            .onTapGesture { TestCards.toggle() }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Closes the test cards")
    }
}
