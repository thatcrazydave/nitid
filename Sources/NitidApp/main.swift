// Nitid: upscale and clean up photos and videos on the Mac's own Neural Engine and media engine.
import AppKit
import NitidUI
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    private var early: [URL] = []

    /// Files dropped on the Dock icon can arrive before the window exists, so they wait for it.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let model { Task { @MainActor in model.add(urls) } } else { early += urls }
    }

    @MainActor func attach(_ model: AppModel) {
        self.model = model
        if !early.isEmpty { model.add(early) }
        early = []
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct NitidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Nitid", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 600)
                .onAppear { delegate.attach(model) }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files…") { model.pickFiles() }.keyboardShortcut("o")
            }
            CommandMenu("Queue") {
                Button("Start") { model.start() }.keyboardShortcut(.return, modifiers: .command).disabled(model.startBlocker != nil)
                Button("Stop") { model.stop() }.keyboardShortcut(".", modifiers: .command).disabled(!model.running)
                Divider()
                Button("Clear Finished") { model.clearFinished() }
            }
        }
    }
}

NitidApp.main()
