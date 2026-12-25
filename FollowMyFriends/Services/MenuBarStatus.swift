import AppKit

/// Wording and symbols for the menu bar item.
enum MenuBarStatus {
    static func tracking(isTracking: Bool, people: Int) -> String {
        guard isTracking else { return "Not tracking" }
        return people == 1 ? "Tracking 1 person" : "Tracking \(people) people"
    }

    static func mqtt(_ state: MQTTConnectionState, isConfigured: Bool) -> String {
        guard isConfigured else { return "MQTT: Not configured" }
        switch state {
        case .connected:    return "MQTT: Connected"
        case .disconnected: return "MQTT: Disconnected"
        case .reconnecting: return "MQTT: Reconnecting…"
        }
    }

    static func symbol(isTracking: Bool, isBlocked: Bool) -> String {
        guard isTracking else { return "location" }
        return isBlocked ? "location.slash" : "location.fill"
    }
}

/// Applies "Show in Dock". Without a Dock icon the app is still reachable from the menu bar.
@MainActor
enum DockPresence {
    static func policy(showInDock: Bool) -> NSApplication.ActivationPolicy { showInDock ? .regular : .accessory }

    static func apply(showInDock: Bool) {
        let app = NSApplication.shared
        let wanted = policy(showInDock: showInDock)
        guard app.activationPolicy() != wanted else { return }
        let wasActive = app.isActive
        app.setActivationPolicy(wanted)
        if wasActive { app.activate(ignoringOtherApps: true) }   // the switch would push an open window behind others
    }
}
