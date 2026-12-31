// The Keyboard tab: how each keyboard is connected, and where macOS puts screenshots.
import IOKit
import IOKit.ps
import SwiftUI

// A connected keyboard or mouse.
struct InputDevice: Hashable {
    enum Kind: Int { case mouse = 2, keyboard = 6 }

    let name: String
    let connection: String
    let battery: Battery?

    // macOS shows this list to every app. Only listening to the keys would need a permission.
    static func connected(_ kind: Kind) -> [InputDevice] {
        let wanted = ["IOProviderClass": "IOHIDDevice", "IOPropertyMatch": ["PrimaryUsagePage": 1, "PrimaryUsage": kind.rawValue]] as CFDictionary
        var services: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, wanted, &services) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(services) }
        struct Model: Hashable { let name: String, builtIn: Bool, numbers: [Int?] }
        // On its cable a Bluetooth keyboard shows up a second time, or even more often.
        var connections: [Model: Set<String>] = [:]
        while case let service = IOIteratorNext(services), service != 0 {
            defer { IOObjectRelease(service) }
            func value(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            let builtIn = value("Built-In") as? Bool ?? false
            let name = (value("Product") as? String ?? "-").trimmingCharacters(in: .whitespaces)
            let model = Model(name: builtIn ? "This Mac’s Keyboard" : name, builtIn: builtIn,
                              numbers: [value("VendorID") as? Int, value("ProductID") as? Int])
            connections[model, default: []].insert(builtIn ? "Built in" : words(value("Transport") as? String))
        }
        let batteries = Battery.all()
        return connections.map { model, connections in
            var battery = model.numbers.contains(nil) ? nil : batteries.first { $0.model == model.numbers }
            // macOS does not say that a keyboard charges, but it sees the cable.
            if let percent = battery?.percent, percent < 100, connections.contains(usb) {
                battery?.charging = true
            }
            return InputDevice(name: model.name, connection: connections.sorted().joined(separator: " and "), battery: battery)
        }
        .sorted { $0.name < $1.name }
    }

    static var withBattery: [InputDevice] {
        let keyboards = connected(.keyboard)
        // On its cable a keyboard can call itself a mouse too.
        let mice = connected(.mouse).filter { mouse in !keyboards.contains { $0.name == mouse.name } }
        return (mice + keyboards).filter { $0.battery != nil }
    }

    private static let usb = "USB"

    private static func words(_ transport: String?) -> String {
        guard let transport else { return "-" }
        return transport.hasPrefix("Bluetooth") ? "Bluetooth" : transport
    }
}

// What macOS knows about the batteries of accessories, as in its own battery menu.
struct Battery: Hashable {
    let model: [Int?]
    let percent: Int
    let low: Bool
    var charging: Bool

    var inWords: String {
        "\(percent)%" + (charging ? ", charging" : low ? ", low" : "")
    }

    private typealias CopySources = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private static let accessories: Int32 = 4
    // A private call, also behind `pmset -g accps`. Without it no battery is shown.
    private static let copySources = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPSCopyPowerSourcesByType")
        .map { unsafeBitCast($0, to: CopySources.self) }

    static func all() -> [Battery] {
        guard let sources = copySources?(accessories)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(sources)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        return list.compactMap { source in
            guard let facts = IOPSGetPowerSourceDescription(sources, source)?.takeUnretainedValue() as? [String: Any],
                  let vendor = facts["Vendor ID"] as? Int, let product = facts["Product ID"] as? Int,
                  let now = facts["Current Capacity"] as? Int, let full = facts["Max Capacity"] as? Int, full > 0 else { return nil }
            let percent = now * 100 / full
            return Battery(model: [vendor, product], percent: percent, low: percent <= facts["Low Warn Level"] as? Int ?? 20,
                           charging: facts["Is Charging"] as? Bool ?? false)
        }
    }
}

struct BatteryLevel: View {
    let percent: Int
    let charging: Bool

    var body: some View {
        HStack(spacing: 4) {
            if charging {
                Image(systemName: "bolt.fill")
                    .accessibilityHidden(true)
                Text("Charging,")
            }
            Text("\(percent)%")
            Image(systemName: "battery.\((percent + 12) / 25 * 25)percent")
                .accessibilityHidden(true)
        }
    }
}

// The same choice as Options > Save to in macOS's own screenshot bar.
enum Screenshots {
    private static let tool = "com.apple.screencapture" as CFString
    private static let earlierKey = "screenshotsEarlier"
    private static let clipboard = "clipboard"

    // macOS 27 keeps pictures and recordings apart.
    private static var key: CFString {
        if #available(macOS 27, *) { "target-screenshot" as CFString } else { "target" as CFString }
    }

    private static var target: String? {
        CFPreferencesAppSynchronize(tool)
        return CFPreferencesCopyAppValue(key, tool) as? String
    }

    static var areCopied: Bool { target == clipboard }

    static func copy(_ on: Bool) {
        if on {
            UserDefaults.standard.set(target, forKey: earlierKey)
        }
        let earlier = UserDefaults.standard.string(forKey: earlierKey) ?? "file"
        CFPreferencesSetAppValue(key, (on ? clipboard : earlier) as CFString, tool)
        CFPreferencesAppSynchronize(tool)
    }
}

@MainActor
final class KeyboardState: ObservableObject {
    @Published private(set) var keyboards = InputDevice.connected(.keyboard)
    @Published private(set) var screenshotsAreCopied = Screenshots.areCopied
    @Published private(set) var refused = false

    func refresh() {
        keyboards = InputDevice.connected(.keyboard)
        screenshotsAreCopied = Screenshots.areCopied
    }

    func copyScreenshots(_ on: Bool) {
        Screenshots.copy(on)
        refresh()
        refused = screenshotsAreCopied != on
    }
}

struct KeyboardRow: View {
    let keyboard: InputDevice

    var body: some View {
        LabeledContent {
            if let battery = keyboard.battery {
                BatteryLevel(percent: battery.percent, charging: battery.charging)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Battery \(battery.inWords)")
            } else if keyboard.connection == "Bluetooth" {
                Text("-")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Battery unknown")
            }
        } label: {
            Text(keyboard.name)
            Text(keyboard.connection)
            if let battery = keyboard.battery, battery.low && !battery.charging {
                Problem(text: "Battery low. Connect the charging cable.")
            }
        }
    }
}

struct KeyboardView: View {
    @StateObject private var state = KeyboardState()

    var body: some View {
        Form {
            Section("Keyboards") {
                if state.keyboards.isEmpty {
                    LabeledContent {
                    } label: {
                        Text("Nothing connected")
                        Text("Connect a keyboard by Bluetooth or USB.")
                    }
                }
                ForEach(state.keyboards, id: \.self) { keyboard in
                    KeyboardRow(keyboard: keyboard)
                }
            }
            Section {
                Toggle(isOn: Binding { state.screenshotsAreCopied } set: { state.copyScreenshots($0) }) {
                    Text("Copy screenshots to the clipboard")
                    Text("The screenshot key and Shift-Command-4 copy the area you select, ready to paste.")
                }
                if state.refused {
                    Problem(text: "macOS did not take the change. Try once more.")
                }
            } footer: {
                Text("Works the same with every keyboard, on Bluetooth or USB. This is macOS’s own setting, so it stays after you quit.")
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in refreshIfSeen() }
        .task {
            while !Task.isCancelled {
                refreshIfSeen()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // A cable, Bluetooth or macOS's screenshot bar can change this at any time.
    private func refreshIfSeen() {
        if windowSeen {
            state.refresh()
        }
    }
}
