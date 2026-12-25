import SwiftUI
import AppKit

/// Status and controls that stay available when the window is closed.
struct MenuBarMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(MenuBarStatus.tracking(isTracking: appState.isTracking,
                                    people: appState.trackedPeople.filter(\.isActive).count))
        Text(MenuBarStatus.mqtt(appState.mqttConnectionState, isConfigured: appState.mqttService.isConfigured))
        if isBlocked { Text("Refreshes blocked: quit Find My") }

        Divider()

        Button(appState.isTracking ? "Stop Tracking" : "Start Tracking") {
            if appState.isTracking { appState.stopTracking() } else { appState.startTracking() }
        }
        .disabled(!appState.isTracking && !appState.keyIsValid)
        Button("Refresh Now") { appState.manualRefresh() }
            .disabled(!appState.isTracking)

        Divider()

        Button("Open FollowMyFriends") {
            openWindow(id: MainWindow.id)
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit FollowMyFriends") { NSApp.terminate(nil) }
    }

    private var isBlocked: Bool { appState.isTracking && appState.pollPipeline.isRefreshBlocked }
}

struct MenuBarIcon: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Image(systemName: MenuBarStatus.symbol(isTracking: appState.isTracking,
                                               isBlocked: appState.pollPipeline.isRefreshBlocked))
            .accessibilityLabel(appState.isTracking ? "FollowMyFriends, tracking" : "FollowMyFriends, not tracking")
    }
}
