// The Keyboard tab: how each keyboard is connected, and where macOS puts screenshots.
import IOKit
import SwiftUI

struct Keyboard: Hashable {
    let name: String
    let connection: String

    // macOS shows this list to every app. Only listening to the keys would need a permission.
    static func connected() -> [Keyboard] {
        let wanted = ["IOProviderClass": "IOHIDDevice", "IOPropertyMatch": ["PrimaryUsagePage": 1, "PrimaryUsage": 6]] as CFDictionary
        var services: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, wanted, &services) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(services) }
        var found: [Keyboard] = []
        while case let service = IOIteratorNext(services), service != 0 {
            defer { IOObjectRelease(service) }
            func value(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            let name = (value("Product") as? String ?? "-").trimmingCharacters(in: .whitespaces)
            let builtIn = value("Built-In") as? Bool ?? false
            let keyboard = Keyboard(name: name, connection: builtIn ? "Built in" : words(value("Transport") as? String))
            // On a cable one keyboard can show up as several.
            if !found.contains(keyboard) {
                found.append(keyboard)
            }
        }
        return found.sorted { $0.name < $1.name }
    }

    private static func words(_ transport: String?) -> String {
        guard let transport else { return "-" }
        return transport.hasPrefix("Bluetooth") ? "Bluetooth" : transport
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
    @Published private(set) var keyboards = Keyboard.connected()
    @Published private(set) var screenshotsAreCopied = Screenshots.areCopied
    @Published private(set) var refused = false

    func refresh() {
        keyboards = Keyboard.connected()
        screenshotsAreCopied = Screenshots.areCopied
    }

    func copyScreenshots(_ on: Bool) {
        Screenshots.copy(on)
        refresh()
        refused = screenshotsAreCopied != on
    }
}

struct KeyboardView: View {
    @StateObject private var state = KeyboardState()

    var body: some View {
        Form {
            Section("Keyboards") {
                if state.keyboards.isEmpty {
                    Text("Nothing connected")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.keyboards, id: \.self) { keyboard in
                    LabeledContent(keyboard.name, value: keyboard.connection)
                }
            }
            Section {
                Toggle(isOn: Binding { state.screenshotsAreCopied } set: { state.copyScreenshots($0) }) {
                    Text("Copy Screenshots to the Clipboard")
                    Text("The screenshot key and Shift-Command-4 copy the part you select, ready to paste. No file is saved.")
                }
                if state.refused {
                    Label("macOS did not take the change.", systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            } footer: {
                Text("Works on every keyboard, by Bluetooth or USB. It is macOS’s own choice under Shift-Command-5 > Options, so it stays after you quit.")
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
