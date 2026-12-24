import SwiftUI
import AppKit

/// Graceful quit: tracking is stopped cleanly (offline published, owned Find My quit) before
/// the process exits; bounded so quitting can never hang.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?

    private var replied = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = appState, state.needsGracefulQuit else { return .terminateNow }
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
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appState)
                .onAppear { appDelegate.appState = appState }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) { }   // hide File > New Window
        }
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        MainWindow()
    }
}
