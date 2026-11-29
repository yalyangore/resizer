import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (e.g. `swift run`).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct ResizerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @StateObject private var updater = Updater()
    @StateObject private var accounts = FluxAccounts.shared

    init() {
        // Headless self-test used by CI: `Resizer --self-test`.
        if CommandLine.arguments.contains("--self-test") {
            exit(SelfTest.run() ? 0 : 1)
        }
        if LaMaGuide.shared.isAvailable { LaMaGuide.shared.warmUp() }
    }

    var body: some Scene {
        WindowGroup("Resizer") {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .environmentObject(accounts)
                .frame(minWidth: 860, minHeight: 560)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Відкрити…") { model.openPanel() }
                    .keyboardShortcut("o")
            }
            CommandGroup(after: .appInfo) {
                Button("Перевірити оновлення…") { updater.check() }
                    .disabled(updater.isBusy)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Зберегти…") { model.savePanel() }
                    .keyboardShortcut("s")
                    .disabled(model.selectedImage == nil)
            }
        }
        Settings {
            SettingsView()
                .environmentObject(accounts)
        }
    }
}
