// Window, menu bar icon and app life cycle. engine.m and sound.m do the work.
import SwiftUI

@main
enum Main {
    static let request = Notification.Name("\(Bundle.main.bundleIdentifier ?? appName).request")
    @MainActor static var ready = false

    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "selfcheck":
            exit(DMEngine.selfcheck())
        case "light", "update":
            // For testing: the running app pretends this much room light until "light off", or installs the newest version.
            DistributedNotificationCenter.default().postNotificationName(
                request, object: arguments.joined(separator: " "), userInfo: nil, deliverImmediately: true)
        default:
            openLog()
            ready = DMEngine.shared.load()
            MoniVoxApp.main()
        }
    }

    // At login launchd gives the app this log file. Opened by hand it has none.
    private static func openLog() {
        var mine = stat(), nowhere = stat()
        if fstat(STDERR_FILENO, &mine) == 0, stat("/dev/null", &nowhere) == 0, mine.st_rdev == nowhere.st_rdev {
            freopen(NSHomeDirectory() + "/Library/Logs/\(appName).log", "a", stderr)
        }
    }
}

let helpPage = URL(string: "https://github.com/rupesh-biswas/monivox#readme")!

struct MoniVoxApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(menuBarIconKey) private var menuBarIcon = true
    @Environment(\.openWindow) private var openWindow
    // Not observed here: every change would rebuild the scenes and the main menu.
    private let model = Model(forWindow: true)
    private let menuModel = Model()

    var body: some Scene {
        let _ = delegate.showWindow = { openWindow(id: "main") }
        Window(appName, id: "main") {
            MainView()
                .environmentObject(model)
                .onAppear { delegate.windowOpened() }
                .onDisappear { NSApp.setActivationPolicy(.accessory) }
        }
        .defaultLaunchBehavior(CommandLine.arguments.contains("--background") ? .suppressed : .presented)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 520, height: 760)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { openTab("general") }
                    .keyboardShortcut(",")
            }
            CommandGroup(before: .toolbar) {
                ForEach(Array(tabs.enumerated()), id: \.offset) { place, tab in
                    Button(tab.1) { openTab(tab.0) }
                        .keyboardShortcut(KeyEquivalent(Character(String(place + 1))))
                }
                Divider()
            }
            CommandGroup(replacing: .help) {
                Button("\(appName) Help") { NSWorkspace.shared.open(helpPage) }
            }
            CommandGroup(after: .appInfo) { Button("Check for Updates…") { Updates.shared.check() } }
        }

        MenuBarExtra(appName, systemImage: "display.2", isInserted: $menuBarIcon) {
            MenuContent()
                .environmentObject(menuModel)
        }
    }

    private func openTab(_ tab: String) {
        UserDefaults.standard.set(tab, forKey: tabKey)
        openWindow(id: "main")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var showWindow: () -> Void = {}
    private let engine = DMEngine.shared
    private var stopRequest: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would fight over the screens, so a second one leaves.
        guard engine.claimScreens() else {
            exit(0)
        }
        guard Main.ready else {
            let alert = NSAlert()
            alert.messageText = "\(appName) can’t control screens on this version of macOS."
            alert.informativeText = "It uses parts of macOS that Apple can change in an update. Nothing was changed."
            alert.runModal()
            exit(0)
        }
        engine.start()
        Helper.volumeKeys.start(asking: true)
        Helper.mouseButtons.start(asking: true)
        Updates.shared.start()

        // An open alert would refuse to let the app end.
        NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { _ in
            DispatchQueue.main.async {
                NSApp.windows.forEach { $0.preventsApplicationTerminationWhenModal = false }
            }
        }

        signal(SIGTERM, SIG_IGN)
        stopRequest = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Quitting inside the handler would block the main queue that the last monitor changes need.
        stopRequest?.setEventHandler {
            RunLoop.main.perform {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        }
        stopRequest?.resume()

        DistributedNotificationCenter.default().addObserver(forName: Main.request, object: nil, queue: .main) { note in
            let words = (note.object as? String ?? "").split(separator: " ")
            MainActor.assumeIsolated {
                if words.first == "update" {
                    Updates.shared.install()
                } else {
                    DMEngine.shared.pretendLux(Double(words.last ?? "") ?? -1)
                }
            }
        }
    }

    func windowOpened() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        engine.readMonitors()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Helper.volumeKeys.stop()
        Helper.mouseButtons.stop()
        // The next version takes the screens over as they are, so they do not change twice.
        if Updates.shared.handOver() {
            return .terminateNow
        }
        Updates.shared.cancel()
        engine.stop { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
