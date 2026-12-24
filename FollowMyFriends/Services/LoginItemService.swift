import Foundation
import ServiceManagement

/// Manages the macOS login-item registration via SMAppService (macOS 13+).
struct LoginItemService: Sendable {
    /// Registered with the system, including registered-but-awaiting-approval
    /// (`.requiresApproval`), so the toggle shows "on" and can unregister it.
    static var isRegistered: Bool {
        if #available(macOS 13.0, *) {
            let s = SMAppService.mainApp.status
            return s == .enabled || s == .requiresApproval
        }
        return false
    }

    /// Registered, but the owner must approve it in System Settings → General → Login Items.
    static var requiresApproval: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .requiresApproval }
        return false
    }

    @MainActor
    static func setEnabled(_ enabled: Bool) throws {
        if #available(macOS 13.0, *) {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
