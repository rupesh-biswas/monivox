// Window, menu bar icon and app life cycle. engine.m and sound.m do the work.
import SwiftUI

@main
enum Main {
    static let lightNotice = Notification.Name("io.github.rupesh-biswas.monivox.light")
    @MainActor static var ready = false

    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "selfcheck":
            exit(DMEngine.selfcheck())
        case "light":
            // For testing: the running app pretends this much room light until "light off".
            DistributedNotificationCenter.default().postNotificationName(
                lightNotice, object: arguments.dropFirst().first, userInfo: nil, deliverImmediately: true)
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
        .commands { CommandGroup(replacing: .help) {} }

        MenuBarExtra(appName, systemImage: "display.2", isInserted: $menuBarIcon) {
            MenuContent()
                .environmentObject(menuModel)
        }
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
        VolumeKeys.shared.start(asking: true)

        signal(SIGTERM, SIG_IGN)
        stopRequest = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Quitting inside the handler would block the main queue that the last monitor changes need.
        stopRequest?.setEventHandler { RunLoop.main.perform { NSApp.terminate(nil) } }
        stopRequest?.resume()

        DistributedNotificationCenter.default().addObserver(forName: Main.lightNotice, object: nil, queue: .main) { note in
            let lux = Double(note.object as? String ?? "") ?? -1
            MainActor.assumeIsolated { DMEngine.shared.pretendLux(lux) }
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
        VolumeKeys.shared.stop()
        engine.stop { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
