import SwiftUI
import AppKit

/// Graceful quit: tracking is stopped cleanly (offline published, owned Find My quit) before
/// the process exits; bounded so quitting can never hang.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Static, because SwiftUI may create the delegate it installs after the app's init has run.
    static weak var appState: AppState?

    private var replied = false

    func applicationWillFinishLaunching(_ notification: Notification) { applyDockSetting() }

    /// macOS restores the Dock icon when the running app is opened again, so reapply the setting.
    func applicationDidBecomeActive(_ notification: Notification) { applyDockSetting() }

    private func applyDockSetting() {
        if let state = Self.appState { DockPresence.apply(showInDock: state.settings.showInDock) }
    }

    /// Closing the window leaves tracking running; the menu bar item brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = Self.appState, state.needsGracefulQuit else { return .terminateNow }
        replied = false
        // Cleanup and a hard deadline race; whichever finishes first replies, exactly once.
        Task { @MainActor [weak self] in
            await state.prepareForQuit()
            self?.reply(sender)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            self?.reply(sender)
        }
        return .terminateLater
    }

    private func reply(_ sender: NSApplication) {
        guard !replied else { return }
        replied = true
        sender.reply(toApplicationShouldTerminate: true)
    }
}

@main
struct FollowMyFriendsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState: AppState

    init() {
        let state = AppState()
        _appState = State(initialValue: state)
        AppDelegate.appState = state        // set here, not by the window: it may never open
    }

    var body: some Scene {
        Window("FollowMyFriends", id: MainWindow.id) {
            ContentView()
                .environment(appState)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) { }   // hide File > New Window
        }

        MenuBarExtra {
            MenuBarMenu()
                .environment(appState)
        } label: {
            MenuBarIcon()
                .environment(appState)
        }
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        MainWindow()
    }
}
