// Newer versions. The installer inside the app looks for them and installs them, so the network is used only there.
import SwiftUI

let automaticUpdatesKey = "automaticUpdates"

@MainActor
final class Updates: ObservableObject {
    static let shared = Updates()
    private static let lastTryKey = "lastUpdateTry"
    private static let earlierVersionKey = "earlierVersion"

    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
    @Published private(set) var busy = false
    @Published private(set) var newer: String?
    // Why the last automatic update failed.
    @Published private(set) var problem: String?
    @Published private(set) var answer = (title: "", text: "")
    @Published var showsAnswer = false
    // Until this ends, a request to stop comes from the installer.
    private(set) var installing = false
    private var installer: Process?

    func start() {
        let defaults = UserDefaults.standard
        if let earlier = defaults.string(forKey: Self.earlierVersionKey), earlier != version {
            show("\(appName) was updated.", "\(version) replaced \(earlier).")
        }
        defaults.removeObject(forKey: Self.earlierVersionKey)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Updates.shared.screensWentDark() }
        }
    }

    func check() {
        run("look") { worked, words in
            self.newer = worked && !words.isEmpty ? words : nil
            if let newer = self.newer {
                self.show("\(appName) \(newer) is available.", "You have \(self.version). To update, \(appName) restarts, which takes a few seconds.")
            } else if worked {
                self.show("\(appName) is up to date.", "\(self.version) is the newest version.")
            } else {
                self.show("\(appName) couldn’t look for updates.", words)
            }
        }
    }

    func install(quietly: Bool = false) {
        guard !busy else {
            return
        }
        installing = true
        // Only somebody who asked for it is told about it afterwards.
        UserDefaults.standard.set(quietly ? nil : version, forKey: Self.earlierVersionKey)
        run(quietly ? "update quietly" : "update") { worked, words in
            // Whoever gets here was not replaced.
            self.installing = false
            self.newer = nil
            self.problem = worked ? nil : words
            if !quietly {
                self.show(worked ? "\(appName) is up to date." : "\(appName) wasn’t updated.", words)
            }
        }
    }

    // Without this, an app that was quit during a download would come back by itself.
    func cancel() {
        installer?.terminate()
    }

    // A little less than a day, because on some evenings the screens go dark earlier.
    private var due: Bool {
        let defaults = UserDefaults.standard
        let sinceLastTry = abs(Date.now.timeIntervalSince1970 - defaults.double(forKey: Self.lastTryKey))
        return defaults.bool(forKey: automaticUpdatesKey) && sinceLastTry > 20 * 3600
    }

    // Nobody sees the app restart while the screens are off.
    private func screensWentDark() {
        guard due else {
            return
        }
        nonisolated(unsafe) let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Update")
        // Somebody may come right back.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { _ in
            MainActor.assumeIsolated {
                if self.due, DMEngine.shared.asleep {
                    UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: Self.lastTryKey)
                    self.install(quietly: true)
                }
                ProcessInfo.processInfo.endActivity(awake)
            }
        }
    }

    private func show(_ title: String, _ text: String) {
        answer = (title, text)
        showsAnswer = true
    }

    // The last line that the installer writes is its answer.
    private func run(_ task: String, then done: @escaping (_ worked: Bool, _ words: String) -> Void) {
        guard !busy else {
            return
        }
        busy = true
        let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Update")
        let finish = { (worked: Bool, words: String) in
            NSLog("installer, %@: %@", task, words)
            ProcessInfo.processInfo.endActivity(awake)
            self.installer = nil
            self.busy = false
            done(worked, words)
        }
        // A file, because the app ends in the middle of an update, and a pipe without a reader would end the installer too.
        let file = NSTemporaryDirectory() + "\(Bundle.main.bundleIdentifier ?? appName).txt"
        FileManager.default.createFile(atPath: file, contents: nil)
        let installer = Process()
        installer.executableURL = URL(filePath: "/bin/zsh")
        installer.arguments = ["-f", Bundle.main.bundlePath + "/Contents/Resources/install.sh"] + task.split(separator: " ").map(String.init)
        installer.standardOutput = FileHandle(forWritingAtPath: file)
        installer.standardError = installer.standardOutput
        installer.terminationHandler = { ended in
            let lines = (try? String(contentsOfFile: file, encoding: .utf8))?.split(separator: "\n") ?? []
            let words = String(lines.last ?? "")
            DispatchQueue.main.async { MainActor.assumeIsolated { finish(ended.terminationStatus == 0, words) } }
        }
        do {
            try installer.run()
            self.installer = installer
        } catch {
            finish(false, error.localizedDescription)
        }
    }
}

struct UpdateRows: View {
    @ObservedObject private var updates = Updates.shared
    @AppStorage(automaticUpdatesKey) private var automatic = false

    var body: some View {
        Toggle(isOn: $automatic) {
            Text("Update automatically")
            Text("Looks for a new version once a day and installs it while the screens are off.")
        }
        LabeledContent {
            if updates.busy {
                ProgressView().controlSize(.small)
            }
            Button(updates.newer == nil ? "Check for Updates…" : "Update Now") {
                if updates.newer == nil {
                    updates.check()
                } else {
                    updates.install()
                }
            }
            .disabled(updates.busy)
        } label: {
            Text("\(appName) \(updates.version)")
            if let newer = updates.newer {
                Text("\(newer) is available.")
            } else if let problem = updates.problem {
                Text("The last update failed. \(problem)")
            }
        }
    }
}

struct UpdateAnswer: ViewModifier {
    @ObservedObject private var updates = Updates.shared

    func body(content: Content) -> some View {
        content.alert(updates.answer.title, isPresented: $updates.showsAnswer) {
            if let newer = updates.newer {
                Button("Update Now") { updates.install() }
                Button("What’s New") { NSWorkspace.shared.open(URL(string: "https://github.com/rupesh-biswas/monivox/releases/tag/v\(newer)")!) }
                Button("Later", role: .cancel) {}
            }
        } message: {
            Text(updates.answer.text)
        }
    }
}
