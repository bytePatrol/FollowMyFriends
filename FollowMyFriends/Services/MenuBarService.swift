import AppKit

@MainActor
final class MenuBarService: NSObject, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var trackingMenuItem: NSMenuItem?
    private var statusMenuItem: NSMenuItem?
    private var durationMenuItem: NSMenuItem?
    private var durationTimer: Timer?
    private var trackingStartTime: Date?
    private weak var mainWindow: NSWindow?

    var onToggleTracking: (() -> Void)?
    var onQuit: (() -> Void)?

    func setup() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "location", accessibilityDescription: "FollowMyFriends")
            button.image?.size = NSSize(width: 16, height: 16)
        }
        item.menu = buildMenu()
        statusItem = item

        DispatchQueue.main.async { [weak self] in
            self?.hookMainWindow()
        }
    }

    private func hookMainWindow() {
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.hookMainWindow()
            }
            return
        }
        mainWindow = window
        window.delegate = self
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { @MainActor in
            sender.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
        }
        return false
    }

    func showWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let window = mainWindow {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func updateStatus(isTracking: Bool, mqttStatus: String) {
        let iconName = isTracking ? "location.fill" : "location"
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "FollowMyFriends")
            button.image?.size = NSSize(width: 16, height: 16)
        }

        trackingMenuItem?.title = isTracking ? "Stop Tracking" : "Start Tracking"
        trackingMenuItem?.image = NSImage(systemSymbolName: isTracking ? "stop.fill" : "play.fill", accessibilityDescription: nil)
        statusMenuItem?.title = mqttStatus

        if isTracking && trackingStartTime == nil {
            trackingStartTime = Date()
            startDurationTimer()
        } else if !isTracking {
            trackingStartTime = nil
            stopDurationTimer()
            durationMenuItem?.title = "Inactive"
        }
    }

    private func startDurationTimer() {
        stopDurationTimer()
        updateDurationLabel()
        durationTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateDurationLabel()
            }
        }
    }

    private func stopDurationTimer() {
        durationTimer?.invalidate()
        durationTimer = nil
    }

    private func updateDurationLabel() {
        guard let start = trackingStartTime else { return }
        let elapsed = Int(-start.timeIntervalSinceNow)
        let hours = elapsed / 3600
        let minutes = (elapsed % 3600) / 60
        if hours > 0 {
            durationMenuItem?.title = "Active since \(hours)h \(minutes)m"
        } else {
            durationMenuItem?.title = "Active since \(minutes)m"
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let status = NSMenuItem(title: "MQTT: Disconnected", action: nil, keyEquivalent: "")
        status.isEnabled = false
        statusMenuItem = status
        menu.addItem(status)

        let duration = NSMenuItem(title: "Inactive", action: nil, keyEquivalent: "")
        duration.isEnabled = false
        durationMenuItem = duration
        menu.addItem(duration)

        menu.addItem(.separator())

        let tracking = NSMenuItem(title: "Start Tracking", action: #selector(toggleTracking), keyEquivalent: "t")
        tracking.target = self
        tracking.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        trackingMenuItem = tracking
        menu.addItem(tracking)

        let show = NSMenuItem(title: "Show Window", action: #selector(showWindowAction), keyEquivalent: "o")
        show.target = self
        show.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        menu.addItem(show)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit FollowMyFriends", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        return menu
    }

    @objc private func toggleTracking() {
        onToggleTracking?()
    }

    @objc private func showWindowAction() {
        showWindow()
    }

    @objc private func quitApp() {
        onQuit?()
    }
}
